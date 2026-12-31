// The same `may` as pos_core's rights.dart.
import { RIGHT_RULES } from "./rights_table.ts";
import type { Ctx } from "./types.ts";

export type Right = "yes" | "ask" | "no";
export const RIGHTS_MARKER = "rights:2";
const WAREHOUSE_TICKS = ["warehouse", "warehouse_fill", "bulk_orders_take"];
const RULES = new Map(RIGHT_RULES.map((r) => [r[0], r]));

export type RightsUser = {
  role: string;
  active?: boolean;
  permissions: readonly string[];
};

export function isValidRightEntry(entry: string): boolean {
  if (entry === RIGHTS_MARKER) return true;
  const [key, value, ...rest] = entry.split(":");
  const rule = RULES.get(key);
  if (!rule || rest.length || WAREHOUSE_TICKS.includes(key)) return false;
  return value === "yes" || value === "no" || (value === "ask" && rule[5]);
}

export function may(user: RightsUser, action: string): Right {
  const rule = RULES.get(action);
  if (!rule) throw new Error(`Unknown action: ${action}`);
  const [, page, , today, todayTicks, canAsk] = rule;
  if (user.role === "OWNER") return "yes";
  if (user.active === false) return "no";
  const held = user.permissions;
  if (WAREHOUSE_TICKS.includes(action)) {
    return held.includes(action) ? "yes" : "no";
  }
  if (
    page === "customers" && action !== "customers" &&
    may(user, "customers") !== "yes"
  ) return "no";
  for (const value of ["yes", "ask", "no"] as const) {
    if (!held.includes(`${action}:${value}`)) continue;
    if (value === "ask" && !canAsk) continue;
    const pageOn = page === "customers" || page === "settings" ||
      (page === "warehouse"
        ? WAREHOUSE_TICKS.some((t) => held.includes(t))
        : held.includes(page));
    return pageOn ? value : "no";
  }
  return todayTicks.some((t) => held.includes(t)) ? today : "no";
}

export const mayAddCustomer = (user: RightsUser): boolean =>
  user.permissions.includes("pos") || user.role === "OWNER" ||
  may(user, "customer_save") === "yes";

/** The ticks in `ticks` plus each action's first entry. Throws on a bad one. */
export function normalizeRights(
  raw: readonly string[],
  ticks: ReadonlySet<string>,
): string[] {
  const kept = new Map<string, string>();
  for (const item of raw) {
    if (item.includes(":")) {
      if (!isValidRightEntry(item)) throw new Error(`Unknown right: ${item}.`);
      const key = item.split(":")[0];
      if (!kept.has(key)) kept.set(key, item);
    } else if (ticks.has(item)) {
      kept.set(item, item);
    }
  }
  return [...kept.values()];
}

const PAGE_LABELS: Record<string, string> = {
  pos: "POS",
  customers: "Customers",
  history: "Sales history",
  register: "Register",
  bulk_orders: "Faktur",
  salesman: "Salesman",
  cost_profit: "Cost prices and profit",
  reports: "Reports",
  dashboard: "Dashboard",
  register_history: "Register history",
  audit: "Audit log",
  users: "Users",
  warehouse: "Warehouse",
  pickups: "ቀሪ እቃ",
  inventory: "Inventory",
  purchased: "Purchased",
};

const pageOn = (user: RightsUser, page: string): boolean =>
  page === "customers"
    ? may(user, "customers") !== "no"
    : (page === "warehouse" ? WAREHOUSE_TICKS : [page]).some((t) =>
      user.permissions.includes(t)
    );

/** What the audit log says about a save. Empty: nothing changed. */
export function rightsChanges(before: RightsUser, after: RightsUser): string[] {
  const word = (r: Right) => r[0].toUpperCase() + r.slice(1);
  const switched = Object.keys(PAGE_LABELS).filter((page) =>
    pageOn(before, page) !== pageOn(after, page)
  );
  const out = switched.map((page) =>
    `${PAGE_LABELS[page]} page ${
      pageOn(before, page) ? "on to off" : "off to on"
    }`
  );
  for (const [key, rule] of RULES) {
    const was = may(before, key), now = may(after, key);
    if (key !== "customers" && !switched.includes(rule[1]) && was !== now) {
      out.push(`${rule[2]} ${word(was)} to ${word(now)}`);
    }
  }
  return out;
}

export const rightLabel = (key: string): string => RULES.get(key)![2];

// Asking is what these do, so `ask` passes too.
export const ASK_ALLOWED = new Set([
  "request_void",
  "request_cash_void",
  "request_purchase_void",
  "purchase_void_check",
  "pay_salesman_sale",
]);

export const ONE_TO_ONE: Record<string, string> = {
  void_sale: "sale_void",
  void_refund_amount: "sale_void",
  request_void: "sale_void",
  request_cash_void: "cash_void",
  pay_workers: "pay_workers",
  delete_credit_customer: "customer_delete",
  release_bulk_order: "faktur_release",
  archive_bulk_order: "faktur_archive",
  unrelease_bulk_order: "faktur_unrelease",
  faktur_pay: "faktur_paid",
  faktur_undo_payment: "faktur_undo_paid",
  set_bulk_order_rest_moved: "faktur_rest_moved",
  save_faktur_city: "faktur_customers",
  delete_faktur_city: "faktur_customers",
  move_bulk_customer: "faktur_customers",
  set_bulk_customer_discount: "faktur_customers",
  save_bulk_customer: "faktur_customers",
  remove_bulk_customer: "faktur_customers",
  create_salesman_sale: "salesman_sell",
  release_salesman_sale: "salesman_sell",
  pay_salesman_sale: "salesman_paid",
  edit_salesman_sale: "salesman_edit",
  cancel_salesman_sale: "salesman_cancel",
  undo_salesman_payment: "salesman_undo",
  return_salesman_sale: "salesman_undo",
  save_salesman_item: "salesman_items",
  adjust_salesman_item: "salesman_items",
  delete_picklist: "list_delete",
  delete_picklist_item: "list_delete",
  undo_give_picklist_item: "give_undo",
  undo_pickup: "give_undo",
  untake_bulk_order_line: "give_undo",
  undo_give_salesman_sale: "give_undo",
  record_pickup: "pickup_give",
  send_pickup_to_warehouse: "pickup_send",
  cancel_pickup_remainder: "pickup_refund",
  swap_collect_later: "pickup_swap",
  create_inventory_product: "item_add",
  create_inventory_product_multi: "item_add",
  replace_product_images: "item_edit",
  save_product_image: "item_edit",
  deactivate_product: "item_delete",
  reactivate_product: "item_delete",
  stock_transfer: "stock_move",
  stocktake_start: "stocktake",
  stocktake_confirm: "stocktake",
  stocktake_cancel: "stocktake",
  create_store: "store_edit",
  rename_store: "store_edit",
  delete_store: "store_edit",
  set_store_pos_deduction: "store_switches",
  set_store_auto_picklist: "store_switches",
  list_inventory_conflicts: "conflicts",
  resolve_inventory_conflict: "conflicts",
  create_direct_purchase: "purchase_add",
  request_purchase_void: "purchase_void",
  purchase_void_check: "purchase_void",
  void_purchase: "purchase_void",
  list_void_requests: "approve_requests",
  backup_pull: "backup",
  backup_audit_logs: "backup",
  backup_done: "backup",
};

const DECIDES: Record<string, string> = {
  approve_void: "sale_void",
  reject_void: "sale_void",
  approve_cash_void: "cash_void",
  reject_cash_void: "cash_void",
  approve_purchase_void: "purchase_void",
  reject_purchase_void: "purchase_void",
  approve_salesman_payment: "salesman_paid",
  reject_salesman_payment: "salesman_paid",
};

/** Actions whose only gate is (or includes) requiredActions. */
export const RIGHTS_GATED = new Set([
  ...Object.keys(ONE_TO_ONE),
  ...Object.keys(DECIDES),
  "send_again",
  "edit_sale",
  "add_cash_movement",
  "save_credit_customer",
  "apply_stock_through_ledger",
  "reorder_inventory_stock",
  "stock_adjust",
  "edit_purchase",
  "save_shop_profile",
]);

const num = (v: unknown) => Number(v ?? 0) || 0;
const text = (v: unknown) => String(v ?? "").trim();
const milli = (qty: number, per: number) => Math.round(qty * per / 1000);
const add = (m: Map<string, number>, k: string, v: number) =>
  m.set(k, (m.get(k) ?? 0) + v);

async function rows(
  db: any,
  ctx: Ctx,
  table: string,
  column: string,
  value: unknown,
): Promise<any[]> {
  const { data, error } = await db.from(table).select("*")
    .eq("customer_id", ctx.customerId).eq(column, String(value ?? ""));
  if (error) throw new Error(error.message);
  return data ?? [];
}

// The unit of a line and the item's own price for it (the POS price).
async function lineUnit(db: any, ctx: Ctx, line: any) {
  const id = text(line.product_id);
  const [product] = await rows(db, ctx, "pos_products", "id", id);
  if (!product) return null;
  const factors = await db.rpc("pos_product_unit_factors", {
    p_customer: ctx.customerId,
    p_product_id: id,
  });
  if (factors.error) throw new Error(factors.error.message);
  const chain: number[] = (factors.data ?? [1000]).map(Number);
  let factor = num(line.unit_factor_milliunits);
  if (!factor) factor = chain[chain.length - 1 - num(line.unit_index)];
  const index = Math.max(chain.length - 1 - chain.indexOf(factor), 0);
  const packs = JSON.parse(product.pack_units_json || "[]");
  const price = await db.rpc("pos_bulk_line_price", {
    p_customer: ctx.customerId,
    p_product: id,
    p_unit_label: index === 0 ? product.unit : packs[index - 1]?.unit,
    p_unit_factor: factor,
    p_discount: false,
  });
  if (price.error) throw new Error(price.error.message);
  return { id, factor, price: price.data == null ? null : Number(price.data) };
}

const linePrice = (l: any) =>
  num(l.unit_price_minor_units ?? l.unit_price_snapshot_minor_units);

function loanOf(payments: any, sale: any): number {
  if (Array.isArray(payments) && payments.length > 0) {
    return payments.filter((p) => text(p?.method).toUpperCase() === "LOAN")
      .reduce((a, p) => a + num(p.amount_minor_units), 0);
  }
  if (payments && !Array.isArray(payments)) return num(payments.loan);
  return text(sale?.payment_method).toUpperCase() === "LOAN"
    ? num(sale.total_minor_units)
    : 0;
}

async function saleKeys(db: any, ctx: Ctx, body: any): Promise<string[]> {
  const sale = body.sale ?? {};
  if (sale.customer_id === "giveaway") return ["giveaway"];
  const keys: string[] = [];
  if (loanOf(body.payments, sale) > 0) keys.push("sell_loan");
  for (const item of Array.isArray(body.items) ? body.items : []) {
    const unit = await lineUnit(db, ctx, item ?? {});
    if (unit?.price != null && linePrice(item) !== unit.price) {
      keys.push("price_change");
      break;
    }
  }
  return keys;
}

function moneyByMethod(payments: any[]) {
  const sum = new Map<string, number>();
  for (const p of payments) {
    if (!num(p.amount_minor_units)) continue;
    const method = text(p.method).toUpperCase();
    add(
      sum,
      method === "BANK" ? `BANK ${text(p.bank_name)}` : method,
      num(p.amount_minor_units),
    );
  }
  return sum;
}

async function saleEditKeys(db: any, ctx: Ctx, body: any): Promise<string[]> {
  const [sale] = await rows(db, ctx, "sales", "id", body.sale_id);
  // No stored sale: the SQL refuses it.
  if (!sale) return ["sale_edit"];
  const old = await rows(db, ctx, "sale_items", "sale_id", body.sale_id);
  const oldQty = new Map<string, number>();
  const oldPrices = new Set<string>();
  for (const i of old) {
    const factor = num(i.unit_factor_milliunits) || 1000;
    add(
      oldQty,
      i.product_id,
      milli(num(i.billing_quantity_milliunits), factor),
    );
    oldPrices.add(`${i.product_id} ${num(i.unit_price_snapshot_minor_units)}`);
  }
  const keys = new Set<string>();
  const newQty = new Map<string, number>();
  let total = 0;
  for (const line of Array.isArray(body.lines) ? body.lines : []) {
    const qty = num(
      line.billing_quantity_milliunits ?? line.quantity_milliunits,
    );
    const price = linePrice(line);
    total += milli(qty, price);
    const unit = await lineUnit(db, ctx, line ?? {});
    if (!unit) continue;
    add(newQty, unit.id, milli(qty, unit.factor));
    if (!oldPrices.has(`${unit.id} ${price}`)) {
      // Another price than the sale had for this item.
      if (oldQty.has(unit.id)) keys.add("sale_edit");
      if (unit.price != null && price !== unit.price) keys.add("price_change");
    }
  }
  const lowered = body.kind === "RETURN" ? "sale_return" : "sale_lower";
  for (const [id, qty] of oldQty) {
    if ((newQty.get(id) ?? 0) < qty) keys.add(lowered);
  }
  for (const [id, qty] of newQty) {
    if (qty > (oldQty.get(id) ?? 0)) keys.add("sale_edit");
  }
  if (total < num(sale.total_minor_units)) keys.add(lowered);

  const paid = await rows(db, ctx, "sale_payments", "sale_id", body.sale_id);
  const before = moneyByMethod(
    paid.length ? paid : [{
      method: sale.payment_method,
      amount_minor_units: sale.total_minor_units,
    }],
  );
  const given = Array.isArray(body.payments)
    ? body.payments
    : ["cash", "bank", "loan"].map((m) => ({
      method: m,
      amount_minor_units: body.payments?.[m],
      bank_name: body.payments?.bank_name,
    }));
  const after = moneyByMethod(given);
  const sameTotal = total === num(sale.total_minor_units);
  for (const method of new Set([...before.keys(), ...after.keys()])) {
    const was = before.get(method) ?? 0;
    const is = after.get(method) ?? 0;
    if (is > was || (sameTotal && is !== was)) {
      if (body.kind !== "RETURN") keys.add("sale_edit");
    }
  }
  const loanWas = [...before].filter(([m]) => m === "LOAN")
    .reduce((a, [, v]) => a + v, 0);
  if (loanOf(given, sale) > loanWas) keys.add("sell_loan");
  return keys.size ? [...keys] : ["sale_edit"];
}

// Selling, discount, workers', bought and pack prices.
function priceChanged(stored: any, p: any): boolean {
  const moved = (field: string) =>
    Object.hasOwn(p, field) && num(p[field]) !== num(stored[field]);
  if (
    moved("selling_price_minor_units") || moved("discount_price_minor_units") ||
    moved("workers_price_minor_units")
  ) return true;
  return Object.hasOwn(p, "pack_units_json") &&
    packs(p.pack_units_json, true) !== packs(stored.pack_units_json, true);
}

function packs(raw: unknown, prices: boolean): string {
  const list = typeof raw === "string" ? JSON.parse(raw || "[]") : raw ?? [];
  return JSON.stringify(
    (list as any[]).map((u) =>
      prices
        ? num(u?.price_minor_units)
        : [text(u?.unit), num(u?.per_previous ?? u?.factor), u?.quantity]
    ),
  );
}

async function productKeys(db: any, ctx: Ctx, p: any): Promise<string[]> {
  const [stored] = p.id ? await rows(db, ctx, "pos_products", "id", p.id) : [];
  if (!stored) return ["item_add"];
  const keys: string[] = [];
  if (priceChanged(stored, p)) keys.push("item_price");
  if (
    ["name", "code", "category", "unit"].some((f) =>
      text(p[f]) !== text(stored[f])
    ) ||
    (Object.hasOwn(p, "pack_units_json") &&
      packs(p.pack_units_json, false) !== packs(stored.pack_units_json, false))
  ) keys.push("item_edit");
  if (num(p.is_active ?? 1) !== num(stored.is_active ?? 1)) {
    keys.push("item_delete");
  }
  return keys;
}

async function stockKeys(
  db: any,
  ctx: Ctx,
  action: string,
  body: any,
): Promise<string[]> {
  let delta = num(body.delta_milliunits);
  if (action === "reorder_inventory_stock") {
    const stock =
      (await rows(db, ctx, "store_inventory", "store_id", body.store_id))
        .find((s) => s.product_id === body.product_id && !s.deleted_at);
    delta = num(body.new_on_hand_milliunits) - num(stock?.on_hand_milliunits);
  }
  return delta > 0 ? ["stock_raise"] : delta < 0 ? ["stock_lower"] : [];
}

async function purchaseEditKeys(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<string[]> {
  const [stored] = await rows(
    db,
    ctx,
    "direct_purchases",
    "id",
    body.purchase_id,
  );
  if (!stored) return ["purchase_edit"];
  const old = await rows(
    db,
    ctx,
    "direct_purchase_lines",
    "purchase_id",
    body.purchase_id,
  );
  const oldQty = new Map<string, number>();
  let oldTotal = 0;
  for (const l of old) {
    const factor = num(l.unit_factor_milliunits) || 1000;
    add(oldQty, l.product_id, milli(num(l.quantity_milliunits), factor));
    oldTotal += milli(num(l.quantity_milliunits), num(l.unit_cost_minor_units));
  }
  const newQty = new Map<string, number>();
  let total = 0;
  for (const l of Array.isArray(body.lines) ? body.lines : []) {
    const unit = await lineUnit(db, ctx, l ?? {});
    add(
      newQty,
      text(l?.product_id),
      milli(num(l?.quantity_milliunits), unit?.factor ?? 1000),
    );
    total += milli(num(l?.quantity_milliunits), num(l?.unit_cost_minor_units));
  }
  const lower = total < oldTotal ||
    [...oldQty].some(([id, qty]) => (newQty.get(id) ?? 0) < qty);
  const edit = !lower || total > oldTotal ||
    [...newQty].some(([id, qty]) => qty > (oldQty.get(id) ?? 0)) ||
    (body.store_id != null && body.store_id !== stored.store_id) ||
    (body.notes != null && text(body.notes) !== text(stored.notes));
  return [
    ...(lower ? ["purchase_lower"] : []),
    ...(edit ? ["purchase_edit"] : []),
  ];
}

/** Which rights this request holds, read from the stored rows. */
export async function requiredActions(
  db: any,
  ctx: Ctx,
  actor: RightsUser,
  action: string,
  body: any,
): Promise<string[]> {
  const one = ONE_TO_ONE[action];
  if (one) return [one];
  const decides = DECIDES[action];
  if (decides) return ["approve_requests", decides];
  switch (action) {
    case "insert_sale":
      return await saleKeys(db, ctx, body);
    case "edit_sale":
      return await saleEditKeys(db, ctx, body);
    case "add_cash_movement":
      return [
        text(body.type).toUpperCase() === "DEPOSIT" ? "cash_in" : "cash_out",
      ];
    case "save_credit_customer": {
      const c = body.customer ?? {};
      const [stored] = text(c.id)
        ? await rows(db, ctx, "pos_customers", "id", text(c.id))
        : [];
      if (!stored) {
        return actor.permissions.includes("pos") ? [] : ["customer_save"];
      }
      const same = !stored.deleted_at &&
        ["name", "phone", "notes"].every((f) => text(c[f]) === text(stored[f]));
      return same ? [] : ["customer_save"];
    }
    case "save_product":
    case "update_product":
      return await productKeys(db, ctx, body.product ?? {});
    case "apply_stock_through_ledger":
    case "reorder_inventory_stock":
    case "stock_adjust": {
      const keys = await stockKeys(db, ctx, action, body);
      return keys.length || actor.permissions.includes("inventory")
        ? keys
        : ["stock_raise"];
    }
    case "edit_purchase":
      return await purchaseEditKeys(db, ctx, body);
    case "save_shop_profile": {
      const p = body.shop_profile ?? {};
      const [stored] = await rows(db, ctx, "shop_profile", "id", "shop");
      const differs = (f: string) => text(p[f]) !== text(stored?.[f]);
      const keys = [
        ...(differs("banks") ? ["banks"] : []),
        ...([
            "name",
            "phone",
            "address",
            "tin",
            "footer_note",
            "logo_base64",
          ].some(differs)
          ? ["shop_details"]
          : []),
      ];
      return keys.length ? keys : ["shop_details"];
    }
    case "save_bulk_order": {
      const [stored] = await rows(
        db,
        ctx,
        "bulk_orders",
        "id",
        body.bulk_order?.id,
      );
      return stored?.released_at ? ["faktur_edit_released"] : [];
    }
    case "cancel_bulk_order_lines": {
      if (!Array.isArray(body.lines)) return ["faktur_cancel"];
      const takes = await rows(
        db,
        ctx,
        "bulk_order_takes",
        "order_id",
        body.order_id,
      );
      const later = new Set(
        takes.filter((t) => t.kind === "LATER").map((t) => t.line_id),
      );
      if (body.lines.some((l: any) => !later.has(text(l?.line_id)))) {
        return ["faktur_cancel"];
      }
      // Faktur goods left for later stay with the Faktur tick too.
      const ownEntry = actor.permissions.some((p) =>
        p.startsWith("pickup_refund:")
      );
      return !ownEntry && actor.permissions.includes("bulk_orders")
        ? []
        : ["pickup_refund"];
    }
    default:
      return [];
  }
}
