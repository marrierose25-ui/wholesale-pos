// Wholesale POS — pos-api Edge Function (PWA cloud backend, M2)
//
// The single authentication + data authority for the web/PWA build. Browsers
// never hold a Supabase key: they POST here with an Edge-Function-signed
// session JWT, and this function reads/writes the tenant's rows with the
// service role. `customer_id` is ALWAYS carved from the verified JWT (or, at
// login, from the shop's activation code via the licensing `customers`
// table) — never from a request body — so a client can neither read nor write
// another shop's partition, mirroring the audited `sync` gateway posture.
//
// Deployment (same pattern as `sync` / `licensing`):
//   supabase functions deploy pos-api --no-verify-jwt
//   supabase secrets set POS_API_JWT_SECRET=<long-random-hex>
//   (SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY are provided automatically.)
//   The authoritative schema is backend/supabase/migrations/.
//   Existing customer projects must compare remote migration history before deployment.
//
// Transport (POST /functions/v1/pos-api):
//   * Unauthenticated: { action: 'login' | 'setup_owner' | 'has_users' | 'issue_actor_grant' | 'owner_void_session' | 'password_session', ... }
//   * Authenticated:   header `Authorization: Bearer <jwt>` + { action, ... }
//   * Every response is { ok: true, ... } or { ok: false, error }.
//
// Request path:
//   Incoming request -> shared request handling (CORS, JSON, JWT verify,
//   actor load, owner-only + feature gates in shared/authorization.ts)
//   -> ACTIONS dispatch table -> domain module handler (modules/*) ->
//   existing database behaviour (PostgREST tables + pos_* RPCs).
//
// Security model:
//   * Passwords: PBKDF2-HMAC-SHA256, 210k rounds, per-user random salt, stored
//     base64 — identical policy to the native client (UserRepository) so a
//     provisioned account's strength is the same on both surfaces.
//   * Sessions: stateless HMAC-SHA256 JWT {sub, cid, role, exp}. No server
//     session store; a logout just drops the token client-side.
//   * Authorization: owner-vs-cashier is enforced here per action, not by
//     hiding navigation. Reads are always `.eq('customer_id', cid)` filtered.

import { createClient } from "https://esm.sh/@supabase/supabase-js@2.39.0";
import { SERVICE_KEY, SUPABASE_URL } from "./shared/env.ts";
import {
  changePassword,
  hasUsers,
  issueActorGrant,
  login,
  ownerVoidSession,
  passwordSession,
  setupOwner,
  verifyJwt,
} from "./shared/auth.ts";
import { checkAuthorization, OWNER } from "./shared/authorization.ts";
import {
  ASK_ALLOWED,
  may,
  requiredActions,
  rightLabel,
} from "./shared/rights.ts";
import {
  bestEffortSourceAddress,
  CORS_HEADERS,
  json,
  readJsonBody,
  str,
} from "./shared/helpers.ts";
import { publicSourceAllowed } from "./shared/auth.ts";
import type { Ctx } from "./shared/types.ts";
import * as bulkOrders from "./modules/bulk_orders/bulk_order_actions.ts";
import * as bulkCustomers from "./modules/bulk_orders/bulk_customers.ts";
import * as catalog from "./modules/catalog/index.ts";
import * as credit from "./modules/credit/index.ts";
import * as inventory from "./modules/inventory/index.ts";
import * as licensing from "./modules/licensing/index.ts";
import * as procurement from "./modules/procurement/index.ts";
import * as register from "./modules/register/index.ts";
import * as reporting from "./modules/reporting/index.ts";
import * as sales from "./modules/sales/index.ts";
import * as pickups from "./modules/pickups/pickup_actions.ts";
import * as shopProfile from "./modules/settings/shop_profile_actions.ts";
import * as backup from "./modules/settings/backup.ts";
import * as users from "./modules/users/index.ts";
import * as warehouse from "./modules/warehouse/index.ts";
import * as requests from "./modules/requests/request_actions.ts";
import * as salesman from "./modules/salesman/salesman_actions.ts";

type Handler = (db: any, ctx: Ctx, body: any) => Promise<Response>;
type PublicHandler = (db: any, body: any) => Promise<Response>;

// Actions reachable without a session. Everything else requires a verified
// JWT plus the owner-only / feature-tick gates in checkAuthorization.
const PUBLIC_ACTIONS: Record<string, PublicHandler> = {
  login,
  setup_owner: setupOwner,
  has_users: hasUsers,
  // Mint a delegated, device-bound sync credential after verifying the user's
  // password AND the signed device licence. See shared/auth.ts.
  issue_actor_grant: issueActorGrant,
  // Releases the voids an owner recorded on this device.
  owner_void_session: ownerVoidSession,
  // Changes a password from a phone or PC.
  password_session: passwordSession,
};

// pos-api bodies are small JSON action envelopes. 1 MB is far above any real
// request (the largest is a base64 proof photo, capped at 300 KB by the
// product) and stops a single call from buffering an arbitrary payload.
const MAX_BODY_BYTES = 1024 * 1024;

// The full authenticated action surface. Action names, parameters, response
// shapes, and error semantics are the production contract — do not rename or
// reinterpret keys here.
export const ACTIONS: Record<string, Handler> = {
  // Auth-adjacent
  change_password: changePassword,

  // Products / saved names
  list_products: catalog.listProducts,
  save_product: catalog.saveProduct,
  update_product: catalog.updateProduct,
  deactivate_product: (db, ctx, body) =>
    catalog.setProductActive(db, ctx, body, 0),
  reactivate_product: (db, ctx, body) =>
    catalog.setProductActive(db, ctx, body, 1),

  // Sales
  next_receipt_number: (db, ctx) => sales.nextReceiptNumber(db, ctx),
  insert_sale: sales.insertSale,
  get_sale: sales.getSale,
  search_sales: sales.searchSales,
  void_sale: sales.voidSale,
  void_refund_amount: sales.voidRefundAmount,
  request_void: sales.requestVoid,
  list_void_requests: sales.listVoidRequests,
  approve_void: (db, ctx, body) => sales.decideVoid(db, ctx, body, "APPROVED"),
  reject_void: (db, ctx, body) => sales.decideVoid(db, ctx, body, "REJECTED"),
  edit_sale: sales.editSale,
  get_sale_revisions: sales.getSaleRevisions,

  // Collect-later pickups
  list_waiting_pickups: pickups.listWaitingPickups,
  list_done_pickups: pickups.listDonePickups,
  record_pickup: pickups.recordPickup,
  undo_pickup: pickups.undoPickup,
  list_warehouse_stores: pickups.listWarehouseStores,
  send_pickup_to_warehouse: pickups.sendPickupToWarehouse,
  cancel_pickup_remainder: pickups.cancelPickupRemainder,
  pickup_history: pickups.pickupHistory,
  list_pickup_refunds: pickups.listPickupRefunds,
  list_faktur_refunds: pickups.listFakturRefunds,
  swap_collect_later: pickups.swapCollectLater,

  // Bulk orders
  list_bulk_orders: bulkOrders.listBulkOrders,
  get_bulk_order: bulkOrders.getBulkOrder,
  save_bulk_order: bulkOrders.saveBulkOrder,
  release_bulk_order: bulkOrders.releaseBulkOrder,
  archive_bulk_order: bulkOrders.archiveBulkOrder,
  set_bulk_order_rest_moved: bulkOrders.setBulkOrderRestMoved,
  unrelease_bulk_order: bulkOrders.unreleaseBulkOrder,
  take_bulk_order_line: bulkOrders.takeBulkOrderLine,
  untake_bulk_order_line: bulkOrders.untakeBulkOrderLine,
  faktur_pay: bulkOrders.fakturPay,
  faktur_undo_payment: bulkOrders.fakturUndoPayment,
  cancel_bulk_order_lines: bulkOrders.cancelBulkOrderLines,
  bulk_order_leave_for_pickup: bulkOrders.leaveBulkOrderForPickup,
  bulk_orders_report: bulkOrders.bulkOrdersReport,
  // The owner's bulk-order customer list and fixed prices.
  list_bulk_customers: bulkCustomers.listBulkCustomers,
  save_bulk_customer: bulkCustomers.saveBulkCustomer,
  remove_bulk_customer: bulkCustomers.removeBulkCustomer,
  list_faktur_cities: bulkCustomers.listFakturCities,
  save_faktur_city: bulkCustomers.saveFakturCity,
  delete_faktur_city: bulkCustomers.deleteFakturCity,
  move_bulk_customer: bulkCustomers.moveBulkCustomer,
  set_bulk_customer_discount: bulkCustomers.setBulkCustomerDiscount,

  // Salesman: loads sold outside the shop's own stock.
  salesman_book: salesman.salesmanBook,
  salesman_to_give: salesman.salesmanToGive,
  create_salesman_sale: salesman.salesmanWrite("create_salesman_sale"),
  give_salesman_sale: salesman.salesmanWrite("give_salesman_sale"),
  undo_give_salesman_sale: salesman.salesmanWrite("undo_give_salesman_sale"),
  save_salesman_item: salesman.salesmanWrite("save_salesman_item"),
  adjust_salesman_item: salesman.salesmanWrite("adjust_salesman_item"),
  edit_salesman_sale: salesman.salesmanWrite("edit_salesman_sale"),
  release_salesman_sale: salesman.salesmanWrite("release_salesman_sale"),
  pay_salesman_sale: salesman.salesmanWrite("pay_salesman_sale"),
  cancel_salesman_sale: salesman.salesmanWrite("cancel_salesman_sale"),
  undo_salesman_payment: salesman.salesmanWrite("undo_salesman_payment"),
  return_salesman_sale: salesman.salesmanWrite("return_salesman_sale"),
  approve_salesman_payment: salesman.salesmanWrite("approve_salesman_payment"),
  reject_salesman_payment: salesman.salesmanWrite("reject_salesman_payment"),

  // Shop profile (owner-only save; read for every signed-in user)
  get_shop_profile: shopProfile.getShopProfile,
  save_shop_profile: shopProfile.saveShopProfile,
  backup_pull: backup.backupPull,
  backup_audit_logs: backup.backupAuditLogs,
  backup_done: backup.backupDone,

  // Customer credit / receivables
  list_credit_customers: credit.listCreditCustomers,
  save_credit_customer: credit.saveCreditCustomer,
  delete_credit_customer: credit.deleteCreditCustomer,

  // Shifts + cash
  get_shift: register.getActiveShift,
  ensure_shift: (db, ctx) => register.ensureShift(db, ctx),
  register_snapshot: register.registerSnapshot,
  shift_history: register.shiftHistory,
  shift_summary: register.shiftSummary,
  open_shift: register.openShift,
  close_shift: register.closeShift,
  add_cash_movement: register.addCashMovement,
  list_cash_movements: register.listCashMovements,
  request_cash_void: register.requestCashMovementVoid,
  approve_cash_void: register.approveCashMovementVoid,
  reject_cash_void: register.rejectCashMovementVoid,
  register_day: register.registerDay,
  register_days: register.registerDays,
  get_workers_pay: register.getWorkersPay,
  pay_workers: register.payWorkers,

  // Requests that wait for a yes. `decide_request` is in handleRequest.
  ask_request: requests.askRequest,
  take_back_request: requests.takeBackRequest,
  list_requests: requests.listRequests,

  // Users
  me: users.me,
  list_users: users.listUsers,
  create_user: users.createUser,
  set_user_permissions: users.setUserPermissions,
  set_user_phone: users.setUserPhone,
  reset_password: users.resetPassword,
  set_user_active: users.setUserActive,
  delete_user: users.deleteUser,

  // Warehouse picklists
  list_picklists: warehouse.listPicklists,
  get_picklist_items: warehouse.getPicklistItems,
  create_picklist: warehouse.createPicklist,
  update_picklist_items: warehouse.updatePicklistItems,
  get_customers: warehouse.getCustomers,
  add_customer: warehouse.addCustomer,
  delete_picklist_item: warehouse.deletePicklistItem,
  delete_picklist: warehouse.deletePicklist,
  undo_give_picklist_item: warehouse.undoGivePicklistItem,

  // Inventory foundation: stores + per-store product stock.
  list_stores: inventory.listStores,
  list_sellable_stores: inventory.listSellableStores,
  search_pos_products: inventory.searchPosProducts,
  create_store: inventory.createStore,
  rename_store: inventory.renameStore,
  set_store_pos_deduction: inventory.setStorePosDeduction,
  set_store_auto_picklist: inventory.setStoreAutoPicklist,
  delete_store: inventory.deleteStore,
  list_inventory: inventory.listInventory,
  list_product_images: inventory.listProductImages,
  replace_product_images: inventory.replaceProductImages,
  create_inventory_product: inventory.createInventoryProduct,
  create_inventory_product_multi: inventory.createInventoryProductMulti,
  apply_stock_through_ledger: inventory.applyStockThroughLedger,
  reorder_inventory_stock: inventory.reorderInventoryStock,
  list_inventory_conflicts: inventory.listInventoryConflicts,
  resolve_inventory_conflict: inventory.resolveInventoryConflict,
  save_product_image: inventory.saveProductImage,
  // Web stock operations (2026-12-13 parity): same aggregate as a native
  // till, posted through pos_apply_stock_operation.
  stock_adjust: inventory.postStockAdjustment,
  stock_transfer: inventory.postStockTransfer,
  stocktake_start: inventory.startStocktake,
  stocktake_confirm: inventory.confirmStocktake,
  stocktake_cancel: inventory.cancelStocktake,
  list_stock_movements: inventory.listStockMovements,
  list_stock_operations: inventory.listStockOperations,
  list_low_stock: inventory.listLowStock,
  // Web procurement (2026-12-13 parity): suppliers, purchase orders,
  // receipts and direct purchases through the sync apply functions.
  list_suppliers: procurement.listSuppliers,
  get_supplier: procurement.getSupplier,
  save_supplier: procurement.saveSupplier,
  set_supplier_archived: procurement.setSupplierArchived,
  list_purchase_orders: procurement.listPurchaseOrders,
  get_purchase_order: procurement.getPurchaseOrder,
  save_purchase_order: procurement.savePurchaseOrder,
  submit_purchase_order: procurement.submitPurchaseOrder,
  cancel_purchase_order: procurement.cancelPurchaseOrder,
  post_purchase_receipt: procurement.postPurchaseReceipt,
  list_purchase_receipts: procurement.listPurchaseReceipts,
  create_direct_purchase: procurement.createDirectPurchase,
  list_direct_purchases: procurement.listDirectPurchases,
  get_direct_purchase: procurement.getDirectPurchase,
  last_purchase_cost: procurement.lastPurchaseCost,
  edit_purchase: procurement.editPurchase,
  purchase_void_check: procurement.purchaseVoidCheck,
  request_purchase_void: procurement.requestPurchaseVoid,
  void_purchase: procurement.voidPurchase,
  approve_purchase_void: procurement.approvePurchaseVoid,
  send_again: procurement.sendAgain,
  reject_purchase_void: procurement.rejectPurchaseVoid,
  list_purchase_revisions: procurement.listPurchaseRevisions,

  // Device management (owner-only; see OWNER_ONLY in authorization.ts)
  list_devices: licensing.listDevices,
  deactivate_device: licensing.deactivateDevice,
  reactivate_device: licensing.reactivateDevice,

  // Counters, reporting, audit
  dashboard_summary: reporting.dashboardSummary,
  revenue_trend: reporting.revenueTrend,
  report_summary: reporting.reportSummary,
  // Reporting: cost-aware profit, per day, per item, inventory
  // value and stock losses. Both `reports` and `cost_profit` are required
  // (COST_REPORTS in shared/authorization.ts).
  report_profit_summary: reporting.profitSummary,
  report_profit_by_day: reporting.profitByDay,
  report_item_profit: reporting.itemProfit,
  report_inventory_value: reporting.inventoryValue,
  report_stock_losses: reporting.stockLosses,
  check_numbers: reporting.checkNumbers,
  list_audit: reporting.listAudit,
};

async function refusedRight(
  db: any,
  ctx: Ctx,
  action: string,
  body: any,
): Promise<Response | null> {
  const actor = { role: ctx.role, permissions: ctx.permissions ?? [] };
  if (actor.role === OWNER) return null;
  for (const key of await requiredActions(db, ctx, actor, action, body)) {
    const right = may(actor, key);
    if (right === "no") {
      return json(
        { ok: false, error: `You may not do this: ${rightLabel(key)}.` },
        403,
      );
    }
    if (right === "ask" && !ASK_ALLOWED.has(action)) {
      return json({
        ok: false,
        code: "ASK_FIRST",
        error: "This needs a yes from someone else.",
      }, 403);
    }
  }
  const own = OWN_REQUEST[action];
  if (own) {
    const [table, idColumn, byColumn, field] = own;
    const { data, error } = await db.from(table).select(byColumn)
      .eq("customer_id", ctx.customerId).eq(idColumn, body?.[field] ?? "")
      .maybeSingle();
    if (error) throw new Error(`own request: ${error.message}`);
    if (data?.[byColumn] === ctx.userId) {
      return json({
        ok: false,
        error: "Someone else has to say yes to your own request.",
      }, 403);
    }
  }
  return null;
}

// action -> where the request is and who asked for it. The main owner is
// skipped above, so only others are held back from their own request.
const OWN_REQUEST: Record<string, [string, string, string, string]> = {
  approve_void: ["void_requests", "id", "requested_by", "request_id"],
  approve_cash_void: [
    "cash_movements",
    "id",
    "void_requested_by",
    "movement_id",
  ],
  approve_purchase_void: [
    "direct_purchases",
    "void_request_id",
    "void_requested_by",
    "request_id",
  ],
  approve_salesman_payment: [
    "salesman_payments",
    "id",
    "created_by",
    "payment_id",
  ],
};

export async function handleRequest(
  req: Request,
  db?: any,
): Promise<Response> {
  // Answer the browser's CORS preflight before the POST-only guard, otherwise
  // OPTIONS falls into the 405 branch with no allow-origin and the fetch aborts.
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: CORS_HEADERS });
  }
  if (req.method !== "POST") {
    return json({ ok: false, error: "POST required" }, 405);
  }
  let body: any;
  const read = await readJsonBody(req, MAX_BODY_BYTES);
  if (!read.ok) return json({ ok: false, error: read.error }, read.status);
  body = read.body;

  const client = db ??
    createClient(SUPABASE_URL, SERVICE_KEY, {
      auth: { persistSession: false },
    });
  const action = String(body.action ?? "");

  try {
    // --- Unauthenticated actions ---------------------------------------
    const publicHandler = PUBLIC_ACTIONS[action];
    if (publicHandler) {
      // Best-effort source + global throttle BEFORE any license/credential
      // work: bounds activation-code and username probing from a single
      // address even when every attempt uses a different candidate code.
      // The source value is an unverified XFF hint (see
      // bestEffortSourceAddress) — the durable global + per-code limits are
      // the actual guarantee.
      const blocked = await publicSourceAllowed(
        client,
        bestEffortSourceAddress(req),
      );
      if (blocked) return blocked;
      return await publicHandler(client, body);
    }

    // --- Authenticated actions -----------------------------------------
    const cid = req.headers.get("authorization")?.replace(/^Bearer\s+/i, "") ??
      body.token;
    const session = cid ? await verifyJwt(String(cid)) : null;
    const auth = await checkAuthorization(client, session, action);
    if (auth.error) {
      return json({ ok: false, error: auth.error }, auth.status ?? 403);
    }
    // Per-device identity for shift/receipt operations. Optional:
    // empty -> NULL so the shared perpetual shift still matches.
    const ctx: Ctx = {
      ...auth.ctx!,
      deviceId: str(body.device_id) || null,
    };

    const handler = action === "decide_request"
      ? (db: any, ctx: Ctx, body: any) =>
        requests.decideRequest(db, ctx, body, async (name, asCtx, wanted) => {
          // The same page and right checks as a press of this person.
          const gate = await checkAuthorization(
            db,
            { ...session!, voidsOnly: false },
            name,
          );
          if (gate.error) {
            return json({ ok: false, error: gate.error }, gate.status ?? 403);
          }
          return await refusedRight(db, asCtx, name, wanted) ??
            await ACTIONS[name](db, asCtx, wanted);
        })
      : ACTIONS[action];
    if (!handler) {
      return json({ ok: false, error: `Unknown action: ${action}` }, 400);
    }
    const refused = await refusedRight(client, ctx, action, body);
    if (refused) return refused;
    const key = str(body.request_key).slice(0, 64);
    if (!key) return await handler(client, ctx, body);

    // The same press again, because its answer got lost on the way.
    const claim = await client.rpc("pos_request_claim", {
      p_customer: ctx.customerId,
      p_user: ctx.userId,
      p_key: key,
    });
    if (claim.error) throw new Error(claim.error.message);
    if (claim.data?.busy) {
      return json(
        { ok: false, error: "Still saving. Try again shortly." },
        425,
      );
    }
    if (claim.data) return json(claim.data);
    const res = await handler(client, ctx, body);
    const done = await client.rpc("pos_request_done", {
      p_customer: ctx.customerId,
      p_key: key,
      p_answer: res.ok ? await res.clone().json() : null,
    });
    if (done.error) console.error("pos-api request key:", done.error);
    return res;
  } catch (err) {
    console.error("pos-api error:", err);
    return json({ ok: false, error: "Internal error." }, 500);
  }
}

// Guarded so tests can import handleRequest without binding a port; the Edge
// Runtime loads this file as the main module, so the server still starts in
// production.
if (import.meta.main) {
  Deno.serve((req) => handleRequest(req));
}
