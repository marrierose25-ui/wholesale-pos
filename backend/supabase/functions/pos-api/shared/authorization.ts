import type { Ctx } from "./types.ts";
import { loadActiveUser, OWNER } from "./auth.ts";
import type { Session } from "./auth.ts";
export type { Actor } from "./auth.ts";

const FEATURE_KEYS = new Set([
  "dashboard",
  "pos",
  "register",
  "warehouse",
  "warehouse_fill",
  "history",
  "reports",
  "users",
  "audit",
  "register_history",
  "inventory",
  "purchased",
  // Cost/profit visibility inside inventory surfaces — a data-visibility
  // tick, never an action gate and never a nav destination.
  "cost_profit",
  // Collect-later ledger and Pickups screen.
  "pickups",
  // Bulk orders: entry/edit vs the worker take tick.
  "bulk_orders",
  "bulk_orders_take",
  // Loads sold outside the shop's own stock.
  "salesman",
]);

// Permanently owner-only: a feature tick NEVER grants these. Money-integrity
// and account-admin mutations stay reserved for the all-access OWNER account,
// regardless of which tabs a staff account can see.
/// All a grant-made session may call: the six void decisions, the three reads
/// that check whether they still apply, and asking for the row once more.
const VOID_RELEASE_ACTIONS = new Set([
  "void_sale",
  "approve_void",
  "reject_void",
  "void_purchase",
  "approve_purchase_void",
  "reject_purchase_void",
  "search_sales",
  "list_void_requests",
  "get_direct_purchase",
  "send_again",
]);

const OWNER_ONLY = new Set([
  // Voids: a cashier may request_void, only an owner may void/approve/reject.
  "void_sale",
  "undo_give_picklist_item",
  "undo_pickup",
  "undo_give_salesman_sale",
  "void_refund_amount",
  "approve_void",
  "reject_void",
  "void_purchase",
  "send_again",
  "approve_purchase_void",
  "reject_purchase_void",
  // Reviewing the pending-void queue hydrates the whole sale behind every
  // request (items, totals, customer). That is an owner surface: a cashier
  // could otherwise read every other operator's sales from the Register tab.
  "list_void_requests",
  // Inventory conflicts expose sale, store, product, and reconciliation data.
  "list_inventory_conflicts",
  "resolve_inventory_conflict",
  "set_store_pos_deduction",
  "set_store_auto_picklist",
  // Account administration + credential/status mutations.
  "reset_password",
  "set_user_active",
  "create_user",
  "set_user_permissions",
  "set_user_phone",
  "delete_user",
  // Removing a credit customer hides the person who owes the shop money.
  // A cashier must not be able to erase a debtor from the receivables list,
  // so this stays with the owner whatever `pos` is ticked.
  "delete_credit_customer",
  // Device / license administration: an owner session is required — a bare
  // activation code or device fingerprint is NOT proof of ownership.
  "list_devices",
  "backup_pull",
  "backup_audit_logs",
  "backup_done",
  "deactivate_device",
  "reactivate_device",
  "swap_collect_later",
  // Check/release/paid/cancel move revenue, stock release and money.
  "unrelease_bulk_order",
  "set_bulk_order_rest_moved",
  "untake_bulk_order_line",
  "faktur_pay",
  "faktur_undo_payment",
  // Only the owner edits the bulk-order customer list/prices.
  "save_bulk_customer",
  "remove_bulk_customer",
  // Faktur cities and faktur payments are owner-only.
  "save_faktur_city",
  "delete_faktur_city",
  "move_bulk_customer",
  "set_bulk_customer_discount",
  // The shop print header is an owner setting.
  "save_shop_profile",
  // Only the owner decides cash-movement void requests.
  "approve_cash_void",
  "reject_cash_void",
  // Salesman: a seller adds and releases sales and asks for a
  // payment; the SQL repeats every check.
  "save_salesman_item",
  "adjust_salesman_item",
  "edit_salesman_sale",
  "cancel_salesman_sale",
  "undo_salesman_payment",
  "return_salesman_sale",
  "approve_salesman_payment",
  "reject_salesman_payment",
]);

// The cost_profit reports need BOTH ticks, which no OTHER entry can express:
// `ACTION_FEATURES` unlocks on ANY listed feature. `reports` reaches the
// screen; `cost_profit` is the money-visibility tick. A caller holding only
// one of them is refused, and the SQL functions repeat the same check.
const COST_REPORTS = new Set([
  "report_profit_summary",
  "report_profit_by_day",
  "report_item_profit",
  "report_inventory_value",
  "report_stock_losses",
]);

// Feature-gated actions: allowed when the actor is an OWNER or holds ANY of the
// listed features. This replaces the old blanket OWNER_ONLY gate for the
// readable/navigable actions so per-account ticks actually take effect. Keys
// are action names; values are the feature keys that unlock them.
// A page a tick opens must get the lists that page reads: the apps read them
// from the device, so a browser that refuses them shows zeros instead.
const ACTION_FEATURES: Record<string, string[]> = {
  // Dashboard
  dashboard_summary: ["dashboard"],
  revenue_trend: ["dashboard"],
  // POS / products
  list_products: ["pos"],
  save_product: ["inventory"],
  update_product: ["inventory"],
  deactivate_product: ["inventory"],
  reactivate_product: ["inventory"],
  next_receipt_number: ["pos"],
  insert_sale: ["pos"],
  get_sale: ["pos"],
  // Editing a finished sale is a POS action (no owner approval).
  edit_sale: ["pos"],
  // The sale's own cashier or the owner (checked in the handler).
  get_sale_revisions: ["pos"],
  request_cash_void: ["register"],
  // The Register screen reads these with the `register` tick, so it is
  // accepted alongside the dedicated Register History tick.
  register_day: ["register_history", "register"],
  register_days: ["register_history", "register"],
  // Collect-later ledger: the Pickups tick can record collection and refunds.
  list_waiting_pickups: ["pickups", "dashboard", "reports"],
  list_done_pickups: ["pickups"],
  record_pickup: ["pickups"],
  list_warehouse_stores: ["pickups"],
  cancel_pickup_remainder: ["pickups"],
  send_pickup_to_warehouse: ["pickups"],
  pickup_history: ["pickups"],
  list_pickup_refunds: ["pickups"],
  list_faktur_refunds: ["pickups"],
  // Bulk orders: readers see the list/detail with either tick; the entry
  // tick edits, the take tick only ticks released rows. The owner-only money
  // and lifecycle actions sit in OWNER_ONLY above.
  list_bulk_orders: [
    "bulk_orders",
    "bulk_orders_take",
    "pickups",
    "warehouse",
    "warehouse_fill",
    "dashboard",
    "history",
    "register_history",
  ],
  get_bulk_order: [
    "bulk_orders",
    "bulk_orders_take",
    "pickups",
    "warehouse",
    "warehouse_fill",
    "dashboard",
    "history",
    "register_history",
  ],
  save_bulk_order: ["bulk_orders"],
  release_bulk_order: ["bulk_orders"],
  cancel_bulk_order_lines: ["bulk_orders", "pickups"],
  archive_bulk_order: ["bulk_orders"],
  take_bulk_order_line: ["bulk_orders_take", "pickups"],
  bulk_order_leave_for_pickup: ["bulk_orders", "bulk_orders_take"],
  bulk_orders_report: ["reports"],
  list_bulk_customers: [
    "bulk_orders",
    "bulk_orders_take",
    "pickups",
    "warehouse",
    "warehouse_fill",
    "dashboard",
  ],
  list_faktur_cities: [
    "bulk_orders",
    "bulk_orders_take",
    "pickups",
    "warehouse",
    "warehouse_fill",
    "dashboard",
  ],
  // Shop profile: readable by any signed-in user (printed on documents);
  // an empty feature list means "no feature tick needed". Saving is OWNER_ONLY.
  get_shop_profile: [],
  // Customer credit: the directory and the repayment ledger ride the same
  // till permission as the loan sales that create the debt.
  list_credit_customers: [
    "pos",
    "bulk_orders",
    "bulk_orders_take",
    "warehouse",
    "warehouse_fill",
    "dashboard",
    "history",
    "register_history",
  ],
  save_credit_customer: ["pos"],
  list_sellable_stores: [
    "pos",
    "bulk_orders",
    "bulk_orders_take",
    "pickups",
    "warehouse",
    "warehouse_fill",
  ],
  search_pos_products: ["pos", "bulk_orders", "bulk_orders_take"],
  // Register / shifts
  get_shift: ["register", "pos"],
  ensure_shift: ["register", "pos"],
  register_snapshot: ["register"],
  open_shift: ["register"],
  close_shift: ["register"],
  add_cash_movement: ["register"],
  // The workers' pay pill is visible to register users; paying is
  // owner-only, enforced inside pos_pay_workers itself.
  get_workers_pay: ["register"],
  pay_workers: ["register"],
  // The close-drawer dialog summarizes the shift the cashier is closing, which
  // is always the OPEN one; shiftSummary() refuses any other shift for a
  // non-owner so this tick cannot be used to browse past sessions.
  shift_summary: ["register"],
  // Warehouse picklists: two separate ticks. `warehouse` is the shop worker
  // creating lists and customers; `warehouse_fill` is the picker reading the
  // queue and ticking items off. Both may read the queue and toggle taken
  // quantities, but only `warehouse` may create.
  list_picklists: ["warehouse", "warehouse_fill", "bulk_orders_take"],
  get_picklist_items: ["warehouse", "warehouse_fill", "bulk_orders_take"],
  create_picklist: ["warehouse"],
  update_picklist_items: ["warehouse"],
  // Correcting or removing a line is a warehouse-floor action: both ticks may
  // do it (the owner asked fill workers to fix a wrong entry without waiting
  // for the shop). Creating a list and its customer directory stay shop-only.
  delete_picklist_item: ["warehouse", "warehouse_fill"],
  delete_picklist: ["warehouse", "warehouse_fill"],
  get_customers: ["warehouse", "warehouse_fill", "bulk_orders_take"],
  add_customer: ["warehouse"],
  // History. search_sales is also needed by the Register History day drill-down
  // (which sales brought cash in that day), so register_history unlocks it too.
  search_sales: ["history", "register_history", "dashboard", "reports"],
  // Requesting a void is a till action, not a history one: the cashier who rang
  // the sale asks for it from that sale's detail screen. Gating it on `history`
  // meant the default staff account (pos/register/reports) always got a 403.
  request_void: ["pos", "history", "register_history"],
  // Reports
  report_summary: ["reports", "dashboard"],
  // Any signed-in account may read itself.
  me: [],
  // Users (read-only list; mutations are OWNER_ONLY above)
  list_users: ["users"],
  // Audit
  list_audit: ["audit"],
  // Register History (cross-shift ledger browsing)
  shift_history: ["register_history", "register"],
  list_cash_movements: ["register_history", "register", "reports"],
  list_stores: ["inventory", "purchased"],
  create_store: ["inventory"],
  rename_store: ["inventory"],
  delete_store: ["inventory"],
  list_inventory: ["inventory", "reports"],
  list_product_images: ["inventory"],
  replace_product_images: ["inventory"],
  create_inventory_product: ["inventory"],
  create_inventory_product_multi: ["inventory"],
  apply_stock_through_ledger: ["inventory"],
  reorder_inventory_stock: ["inventory"],
  save_product_image: ["inventory"],
  stock_adjust: ["inventory"],
  stock_transfer: ["inventory"],
  stocktake_start: ["inventory"],
  stocktake_confirm: ["inventory"],
  stocktake_cancel: ["inventory"],
  list_stock_movements: ["inventory"],
  list_stock_operations: ["inventory"],
  list_low_stock: ["inventory"],
  list_suppliers: ["inventory", "purchased"],
  get_supplier: ["inventory", "purchased"],
  save_supplier: ["inventory"],
  set_supplier_archived: ["inventory"],
  list_purchase_orders: ["inventory", "purchased"],
  get_purchase_order: ["inventory", "purchased"],
  save_purchase_order: ["inventory"],
  submit_purchase_order: ["inventory"],
  cancel_purchase_order: ["inventory"],
  post_purchase_receipt: ["inventory"],
  list_purchase_receipts: ["inventory", "purchased", "reports"],
  create_direct_purchase: ["inventory"],
  list_direct_purchases: ["inventory", "purchased", "reports"],
  get_direct_purchase: ["inventory", "purchased"],
  last_purchase_cost: ["inventory", "purchased"],
  edit_purchase: ["inventory"],
  purchase_void_check: ["inventory"],
  request_purchase_void: ["inventory"],
  list_purchase_revisions: ["inventory", "purchased"],
  // Salesman: the book carries bought prices for an owner only (SQL).
  salesman_book: ["salesman"],
  create_salesman_sale: ["salesman"],
  release_salesman_sale: ["salesman"],
  pay_salesman_sale: ["salesman"],
  salesman_to_give: ["warehouse", "warehouse_fill", "bulk_orders_take"],
  give_salesman_sale: ["warehouse", "warehouse_fill", "bulk_orders_take"],
};

async function checkAuthorization(
  db: any,
  session: Session | null,
  action: string,
): Promise<{ ctx?: Ctx; error?: string; status?: number }> {
  if (!session) return { error: "Not signed in.", status: 401 };
  if (session.voidsOnly && !VOID_RELEASE_ACTIONS.has(action)) {
    return { error: "Sign in to do this.", status: 403 };
  }
  const actor = await loadActiveUser(db, session.customerId, session.userId);
  if (!actor) return { error: "Session no longer valid.", status: 403 };
  if (session.tv !== actor.tokenVersion) {
    return { error: "Session no longer valid.", status: 403 };
  }
  if (OWNER_ONLY.has(action) && actor.role !== OWNER) {
    return { error: "Owner access required.", status: 403 };
  }
  if (
    COST_REPORTS.has(action) && actor.role !== OWNER &&
    !(actor.permissions.includes("reports") &&
      actor.permissions.includes("cost_profit"))
  ) {
    return { error: "Not permitted for this account.", status: 403 };
  }
  const gated = ACTION_FEATURES[action];
  if (
    gated && gated.length > 0 && actor.role !== OWNER &&
    !gated.some((f) => actor.permissions.includes(f))
  ) {
    return { error: "Not permitted for this account.", status: 403 };
  }
  return {
    ctx: {
      customerId: session.customerId,
      userId: session.userId,
      role: actor.role,
      canSeePicklistMoney: actor.role === OWNER ||
        actor.permissions.includes("warehouse") ||
        actor.permissions.includes("warehouse_fill"),
      canSeePurchasePrice: actor.role === OWNER ||
        actor.permissions.includes("inventory"),
      canSeeCosts: actor.role === OWNER ||
        actor.permissions.includes("cost_profit"),
      deviceId: null, // set by caller
    },
  };
}

export {
  ACTION_FEATURES,
  checkAuthorization,
  COST_REPORTS,
  FEATURE_KEYS,
  loadActiveUser,
  OWNER,
  OWNER_ONLY,
};
