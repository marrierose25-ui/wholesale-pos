import type { Ctx } from "./types.ts";
import { loadActiveUser, OWNER } from "./auth.ts";
export type { Actor } from "./auth.ts";

const FEATURE_KEYS = new Set([
  "dashboard",
  "pos",
  "register",
  "finance",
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
  // F1 collect-later ledger and Pickups screen.
  "pickups",
  // F2 bulk orders: entry/edit vs the worker take tick.
  "bulk_orders",
  "bulk_orders_take",
]);

// Permanently owner-only: a feature tick NEVER grants these. Money-integrity
// and account-admin mutations stay reserved for the all-access OWNER account,
// regardless of which tabs a staff account can see.
const OWNER_ONLY = new Set([
  // Voids: a cashier may request_void, only an owner may void/approve/reject.
  "void_sale",
  "approve_void",
  "reject_void",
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
  "deactivate_device",
  "reactivate_device",
  // F1: cancelling and swapping collect-later sales moves stock and money.
  "cancel_pickup_remainder",
  "swap_collect_later",
  // F2: check/release/paid/cancel move revenue, stock release and money.
  "check_bulk_order",
  "uncheck_bulk_order",
  "release_bulk_order",
  "unrelease_bulk_order",
  "untake_bulk_order_line",
  "pay_bulk_order",
  "cancel_bulk_order_lines",
  // F3: the shop print header is an owner setting.
  "save_shop_profile",
  // R3-B: only the owner decides cash-movement void requests.
  "approve_cash_void",
  "reject_cash_void",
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
  // R3-B: editing a finished sale is a POS action (no owner approval).
  edit_sale: ["pos"],
  // R3: the sale's own cashier or the owner (checked in the handler).
  get_sale_revisions: ["pos"],
  mark_bulk_order_paid_step: ["bulk_orders"],
  request_cash_void: ["register"],
  // R3: the Register screen reads these with the `register` tick, so it is
  // accepted alongside the dedicated Register History tick.
  register_day: ["register_history", "register"],
  register_days: ["register_history", "register"],
  // F1 collect-later ledger: cashiers with the Pickups tick may record what
  // a customer collected; cancellation/swap are owner-only above.
  list_waiting_pickups: ["pickups"],
  record_pickup: ["pickups"],
  list_warehouse_stores: ["pickups"],
  send_pickup_to_warehouse: ["pickups"],
  pickup_history: ["pickups"],
  // F2 bulk orders: readers see the list/detail with either tick; the entry
  // tick edits, the take tick only ticks released rows. The owner-only money
  // and lifecycle actions sit in OWNER_ONLY above.
  list_bulk_orders: ["bulk_orders", "bulk_orders_take"],
  get_bulk_order: ["bulk_orders", "bulk_orders_take"],
  save_bulk_order: ["bulk_orders"],
  take_bulk_order_line: ["bulk_orders_take"],
  bulk_orders_report: ["reports"],
  // F3 shop profile: readable by any signed-in user (printed on documents);
  // an empty feature list means "no feature tick needed". Saving is OWNER_ONLY.
  get_shop_profile: [],
  // Customer credit: the directory and the repayment ledger ride the same
  // till permission as the loan sales that create the debt.
  list_credit_customers: ["pos"],
  list_credit_customer_credits: ["pos"],
  credit_customer_balance: ["pos"],
  save_credit_customer: ["pos"],
  list_credit_repayments: ["pos"],
  record_credit_repayment: ["pos"],
  list_sellable_stores: ["pos"],
  search_pos_products: ["pos"],
  // Register / shifts
  get_shift: ["register"],
  ensure_shift: ["register"],
  register_snapshot: ["register"],
  open_shift: ["register"],
  close_shift: ["register"],
  add_cash_movement: ["register"],
  // The close-drawer dialog summarizes the shift the cashier is closing, which
  // is always the OPEN one; shiftSummary() refuses any other shift for a
  // non-owner so this tick cannot be used to browse past sessions.
  shift_summary: ["register"],
  // Money Tracking: one tickable feature, all of it. The native repository
  // checks the same tick inside every method (reads included), so a staff
  // account reaches this area only when the owner ticked it for that account —
  // and loses it the moment the tick is removed, because the sync pull applies
  // the permission change to the till's own user row.
  finance_categories: ["finance"],
  finance_deleted_categories: ["finance"],
  finance_summaries: ["finance"],
  finance_create_category: ["finance"],
  finance_rename_category: ["finance"],
  finance_delete_category: ["finance"],
  finance_restore_category: ["finance"],
  finance_permanently_delete_category: ["finance"],
  finance_add_entry: ["finance"],
  finance_update_entry: ["finance"],
  finance_mark_completed: ["finance"],
  finance_delete_entry: ["finance"],
  finance_search_entries: ["finance"],
  finance_person_totals: ["finance"],
  // Warehouse picklists: two separate ticks. `warehouse` is the shop worker
  // creating lists and customers; `warehouse_fill` is the picker reading the
  // queue and ticking items off. Both may read the queue and toggle taken
  // quantities, but only `warehouse` may create.
  list_picklists: ["warehouse", "warehouse_fill"],
  get_picklist_items: ["warehouse", "warehouse_fill"],
  create_picklist: ["warehouse"],
  update_picklist_items: ["warehouse"],
  // Correcting or removing a line is a warehouse-floor action: both ticks may
  // do it (the owner asked fill workers to fix a wrong entry without waiting
  // for the shop). Creating a list and its customer directory stay shop-only.
  update_picklist_item: ["warehouse", "warehouse_fill"],
  delete_picklist_item: ["warehouse", "warehouse_fill"],
  delete_picklist: ["warehouse", "warehouse_fill"],
  get_customers: ["warehouse"],
  add_customer: ["warehouse"],
  toggle_picklist_item: ["warehouse", "warehouse_fill"],
  // History. search_sales is also needed by the Register History day drill-down
  // (which sales brought cash in that day), so register_history unlocks it too.
  search_sales: ["history", "register_history"],
  // Requesting a void is a till action, not a history one: the cashier who rang
  // the sale asks for it from that sale's detail screen. Gating it on `history`
  // meant the default staff account (pos/register/reports) always got a 403.
  request_void: ["pos", "history", "register_history"],
  // Reports
  report_summary: ["reports"],
  // Users (read-only list; mutations are OWNER_ONLY above)
  list_users: ["users"],
  // Audit
  list_audit: ["audit"],
  // Register History (cross-shift ledger browsing)
  shift_history: ["register_history", "register"],
  list_cash_movements: ["register_history", "register"],
  list_stores: ["inventory"],
  create_store: ["inventory"],
  rename_store: ["inventory"],
  delete_store: ["inventory"],
  list_inventory: ["inventory"],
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
  list_purchase_receipts: ["inventory", "purchased"],
  create_direct_purchase: ["inventory"],
  list_direct_purchases: ["inventory", "purchased"],
  get_direct_purchase: ["inventory", "purchased"],
  last_purchase_cost: ["inventory", "purchased"],
};

async function checkAuthorization(
  db: any,
  session: { userId: string; customerId: string; tv: number } | null,
  action: string,
): Promise<{ ctx?: Ctx; error?: string; status?: number }> {
  if (!session) return { error: "Not signed in.", status: 401 };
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
