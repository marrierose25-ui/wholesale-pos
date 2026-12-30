import type { Ctx } from "../../shared/types.ts";
import { allRows, json, rpcFailure, str } from "../../shared/helpers.ts";

// Every pickup action is a thin RPC call. The money,
// quantity, stock and debt math lives in the SECURITY DEFINER functions in
// the server schema — one transaction per call,
// integer/NUMERIC math mirroring CollectLaterMath and DiscountAllocation,
// with the owner and feature gates repeated inside the function. These
// handlers only check the envelope shape and forward the verified tenant
// and actor; they never compute a quantity or a refund themselves.

function rpcJson(data: any): any {
  return typeof data === "string" ? JSON.parse(data) : (data ?? {});
}

function lines(
  body: any,
): Array<{ sale_item_id: string; quantity_milliunits: number }> {
  const raw = Array.isArray(body?.lines) ? body.lines : [];
  return raw
    .filter((line: any) => line != null && typeof line === "object")
    .map((line: any) => ({
      sale_item_id: str(line.sale_item_id),
      quantity_milliunits: Number(line.quantity_milliunits),
    }))
    .filter((line: { sale_item_id: string; quantity_milliunits: number }) =>
      line.sale_item_id && Number.isFinite(line.quantity_milliunits) &&
      line.quantity_milliunits > 0
    );
}

function cancelLines(
  body: any,
): Array<{ sale_item_id: string; quantity_milliunits: number }> {
  const raw = Array.isArray(body?.cancel_lines) ? body.cancel_lines : [];
  return raw
    .filter((line: any) => line != null && typeof line === "object")
    .map((line: any) => ({
      sale_item_id: str(line.sale_item_id),
      quantity_milliunits: Number(line.quantity_milliunits),
    }))
    .filter((line: { sale_item_id: string; quantity_milliunits: number }) =>
      line.sale_item_id && Number.isFinite(line.quantity_milliunits) &&
      line.quantity_milliunits > 0
    );
}

// A sale's stock store (first non-null stock_store_id across its
// lines) decides the detail screen's default action. Warehouse stores
// (auto_picklist) get "Send to warehouse" first; sellable stores keep
// "Hand over". A read-only lookup — no money or quantity math here — so it
// stays a plain scoped select instead of touching the waiting-pickups RPC.
async function withStoreKind(db: any, ctx: Ctx, orders: any[]) {
  const saleIds = [
    ...new Set(orders.map((o: any) => str(o.sale_id)).filter(Boolean)),
  ];
  if (saleIds.length === 0) return;
  const items = await allRows(() =>
    db.from("sale_items").select("sale_id, stock_store_id")
      .eq("customer_id", ctx.customerId).in("sale_id", saleIds)
  );
  const storeBySale = new Map<string, string>();
  for (const i of items) {
    const saleId = str(i.sale_id);
    const store = str(i.stock_store_id);
    if (store && !storeBySale.has(saleId)) storeBySale.set(saleId, store);
  }
  const warehouse = new Set<string>();
  const storeIds = [...new Set(storeBySale.values())];
  if (storeIds.length > 0) {
    const { data: stores } = await db.from("stores")
      .select("id, auto_picklist")
      .eq("customer_id", ctx.customerId)
      .in("id", storeIds);
    for (const s of stores ?? []) {
      if (s.auto_picklist === true) warehouse.add(str(s.id));
    }
  }
  for (const o of orders) {
    const storeId = storeBySale.get(str(o.sale_id)) ?? null;
    o.sale_store_id = storeId;
    o.from_warehouse_store = storeId != null && warehouse.has(storeId);
  }
}

// Quantities are in the item's smallest unit; its name goes along with them.
export async function withStockUnits(db: any, ctx: Ctx, orders: any[]) {
  const saleIds = orders.map((o: any) => str(o.sale_id)).filter(Boolean);
  if (!saleIds.length) return;
  const items = await allRows(() =>
    db.from("sale_items").select("id, product_id")
      .eq("customer_id", ctx.customerId).in("sale_id", saleIds)
  );
  const productOf = new Map<string, string>(
    items.map((i: any) => [str(i.id), str(i.product_id)]),
  );
  const { data: products } = await db.from("pos_products")
    .select("id, unit, pack_units_json").eq("customer_id", ctx.customerId)
    .in("id", [...new Set(productOf.values())]);
  const unitOf = new Map<string, string>();
  for (const p of products ?? []) {
    let packs: any[] = [];
    try {
      packs = JSON.parse(p.pack_units_json ?? "[]");
    } catch { /* an old row: its own unit is the only one */ }
    unitOf.set(str(p.id), str(packs?.at?.(-1)?.unit) || str(p.unit));
  }
  for (const line of orders.flatMap((o: any) => o.lines ?? [])) {
    line.stock_unit = unitOf.get(productOf.get(str(line.sale_item_id)) ?? "") ??
      "";
  }
}

export async function listWaitingPickups(db: any, ctx: Ctx, body: any) {
  const { data, error } = await db.rpc("pos_list_waiting_pickups", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_search: str(body?.search) || null,
  });
  if (error) return rpcFailure(error.message);
  const res = rpcJson(data);
  const orders = res.orders ?? [];
  await withStoreKind(db, ctx, orders);
  await withStockUnits(db, ctx, orders);
  return json({ ok: true, orders });
}

// "Done" pill: collect-later sales with nothing left waiting in
// the last 30 days. Read-only display aggregation — the same lineOut /
// waiting formulas CollectLaterMath and pos_list_waiting_pickups use, with
// no money math (the read-only detail never computes a refund).
function lineOutMilli(
  billing: number | null,
  factor: number | null,
): number {
  if (billing == null) return 0;
  const f = factor ?? 1000;
  if (f === 0 || f === 1000) return billing;
  return Math.floor((billing * f + 500) / 1000);
}

export async function listDonePickups(db: any, ctx: Ctx, body: any) {
  const requested = typeof body?.from === "string" ? new Date(body.from) : null;
  const cutoff = requested && !Number.isNaN(requested.getTime())
    ? requested.toISOString()
    : new Date(Date.now() - 30 * 24 * 60 * 60 * 1000).toISOString();
  const { data: sales, error } = await db.from("sales")
    .select(
      "id, receipt_number, customer_id, customer_name, created_at",
    )
    .eq("customer_id", ctx.customerId)
    .eq("collect_later", true)
    .eq("status", "COMPLETED")
    .gte("created_at", cutoff)
    .order("created_at", { ascending: false });
  if (error) return rpcFailure(error.message);
  const rows = sales ?? [];
  if (rows.length === 0) return json({ ok: true, orders: [] });

  const phones = new Map<string, string>();
  const customerIds = [
    ...new Set(rows.map((s: any) => str(s.customer_id)).filter(Boolean)),
  ];
  if (customerIds.length > 0) {
    const { data: customers } = await db.from("pos_customers")
      .select("id, phone")
      .eq("customer_id", ctx.customerId)
      .in("id", customerIds);
    for (const c of customers ?? []) {
      const phone = str(c.phone);
      if (phone) phones.set(c.id, phone);
    }
  }

  const saleIds = rows.map((s: any) => s.id as string);
  const items = await allRows(() =>
    db.from("sale_items")
      .select(
        "id, sale_id, product_name_snapshot, billing_quantity_milliunits, unit_factor_milliunits",
      )
      .eq("customer_id", ctx.customerId).in("sale_id", saleIds)
  );
  const pickups = await allRows(() =>
    db.from("sale_pickups")
      .select("sale_item_id, kind, quantity_milliunits")
      .eq("customer_id", ctx.customerId).in("sale_id", saleIds)
  );
  const usedByItem = new Map<string, { pickup: number; cancel: number }>();
  for (const p of pickups) {
    const slot = usedByItem.get(str(p.sale_item_id)) ??
      { pickup: 0, cancel: 0 };
    if (p.kind === "PICKUP") slot.pickup += Number(p.quantity_milliunits);
    if (p.kind === "UNDO_PICKUP") slot.pickup -= Number(p.quantity_milliunits);
    if (p.kind === "CANCEL") slot.cancel += Number(p.quantity_milliunits);
    usedByItem.set(str(p.sale_item_id), slot);
  }

  const orders: any[] = [];
  for (const sale of rows) {
    const lines = items.filter(
      (i: any) => i.sale_id === sale.id,
    );
    if (lines.length === 0) continue;
    let waitingCount = 0;
    const outLines = lines.map((i: any) => {
      const ordered = lineOutMilli(
        i.billing_quantity_milliunits == null
          ? null
          : Number(i.billing_quantity_milliunits),
        i.unit_factor_milliunits == null
          ? null
          : Number(i.unit_factor_milliunits),
      );
      const used = usedByItem.get(str(i.id)) ?? { pickup: 0, cancel: 0 };
      const waiting = Math.max(
        0,
        ordered - used.pickup - used.cancel,
      );
      if (waiting > 0) waitingCount++;
      return {
        sale_item_id: i.id,
        product_name: i.product_name_snapshot,
        ordered_milliunits: ordered,
        collected_milliunits: used.pickup,
        cancelled_milliunits: used.cancel,
        waiting_milliunits: waiting,
        at_warehouse_milliunits: 0,
        unit_factor_milliunits: i.unit_factor_milliunits ?? null,
        revenue_minor_units: 0,
      };
    });
    // Done = nothing left waiting on the sale.
    if (waitingCount > 0) continue;
    const phone = str(sale.customer_id)
      ? phones.get(str(sale.customer_id))
      : null;
    orders.push({
      sale_id: sale.id,
      receipt_number: sale.receipt_number,
      customer_id: sale.customer_id ?? null,
      customer_name: sale.customer_name ?? null,
      customer_phone: phone ?? null,
      sale_date: sale.created_at,
      waiting_item_count: 0,
      lines: outLines,
    });
  }
  await withStoreKind(db, ctx, orders);
  await withStockUnits(db, ctx, orders);
  return json({ ok: true, orders });
}

export async function recordPickup(db: any, ctx: Ctx, body: any) {
  const saleId = str(body?.sale_id);
  const rows = lines(body);
  if (!saleId || rows.length === 0) {
    return json({ ok: false, error: "Nothing to hand over." }, 400);
  }
  const { data, error } = await db.rpc("pos_record_pickup", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_sale_id: saleId,
    p_lines: rows,
  });
  if (error) return rpcFailure(error.message);
  const res = rpcJson(data);
  return json({ ok: true, rows: res.rows ?? rows.length });
}

export async function listWarehouseStores(db: any, ctx: Ctx, _body: any) {
  const { data, error } = await db.from("stores")
    .select("id, name")
    .eq("customer_id", ctx.customerId).is("deleted_at", null)
    .eq("pos_direct_deduction", true).eq("auto_picklist", true)
    .order("name", { ascending: true });
  if (error) return rpcFailure(error.message);
  return json({ ok: true, stores: data ?? [] });
}

export async function sendPickupToWarehouse(
  db: any,
  ctx: Ctx,
  body: any,
) {
  const saleId = str(body?.sale_id);
  const storeId = str(body?.warehouse_store_id);
  const rows = lines(body);
  if (!saleId || !storeId || rows.length === 0) {
    return json({ ok: false, error: "Incomplete warehouse send." }, 400);
  }
  const { data, error } = await db.rpc("pos_send_pickup_to_warehouse", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_sale_id: saleId,
    p_lines: rows,
    p_warehouse_store: storeId,
  });
  if (error) return rpcFailure(error.message);
  const res = rpcJson(data);
  return json({ ok: true, picklist_id: res.picklist_id ?? null });
}

export async function cancelPickupRemainder(db: any, ctx: Ctx, body: any) {
  const saleId = str(body?.sale_id);
  const method = str(body?.refund_method).toUpperCase();
  const rows = lines(body);
  if (!saleId || rows.length === 0 || !method) {
    return json({ ok: false, error: "Incomplete cancellation." }, 400);
  }
  const { data, error } = await db.rpc("pos_cancel_pickup_remainder", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_sale_id: saleId,
    p_lines: rows,
    p_refund_method: method,
    p_note: str(body?.note) || null,
    p_refund_bank: str(body?.bank_name) || null,
    p_refund_cash: Math.trunc(Number(body?.refund_cash_minor ?? 0)) || 0,
  });
  if (error) return rpcFailure(error.message);
  const res = rpcJson(data);
  return json({ ok: true, refund_minor: res.refund_minor ?? 0 });
}

export async function pickupHistory(db: any, ctx: Ctx, body: any) {
  const saleId = str(body?.sale_id);
  if (!saleId) return json({ ok: false, error: "Sale id required." }, 400);
  // Read-only history: no money or quantity math, so a plain scoped select
  // stays — the same rows pos_record/cancel wrote in their transactions.
  const { data, error } = await db.from("sale_pickups")
    .select(
      "id, sale_item_id, kind, quantity_milliunits, refund_minor_units, refund_method, bank_name, created_by, created_at, note",
    )
    .eq("customer_id", ctx.customerId).eq("sale_id", saleId)
    .order("created_at", { ascending: true });
  if (error) return rpcFailure(error.message);
  const rows = data ?? [];
  // Display names for the "who" column — a read-only lookup, no money math.
  const actorIds = [
    ...new Set(rows.map((r: any) => str(r.created_by)).filter(Boolean)),
  ];
  const names = new Map<string, string>();
  if (actorIds.length > 0) {
    const { data: users } = await db.from("pos_users")
      .select("id, username")
      .eq("customer_id", ctx.customerId)
      .in("id", actorIds);
    for (const u of users ?? []) names.set(u.id, u.username);
  }
  return json({
    ok: true,
    rows: rows.map((r: any) => ({
      ...r,
      actor_name: names.get(r.created_by) ?? null,
    })),
  });
}

/** The smallest unit of a product: the last unit in its pack chain. */
function smallestUnitLabel(unit: unknown, packUnitsJson: unknown): string {
  let packs: any[] = [];
  if (Array.isArray(packUnitsJson)) packs = packUnitsJson;
  else if (typeof packUnitsJson === "string" && packUnitsJson.trim() !== "") {
    try {
      const parsed = JSON.parse(packUnitsJson);
      if (Array.isArray(parsed)) packs = parsed;
    } catch {
      packs = [];
    }
  }
  const last = packs.length > 0 ? packs[packs.length - 1] : null;
  const label = last && typeof last.unit === "string" && last.unit.trim() !== ""
    ? last.unit
    : typeof unit === "string"
    ? unit
    : "";
  return label;
}

/**
 * Every refund of collect-later goods between two instants, read by the day
 * of the refund itself. Rows that belong to one refund (a refund paid both
 * ways is two rows, the second without goods) are shown as one.
 */
export async function listPickupRefunds(db: any, ctx: Ctx, body: any) {
  const from = str(body?.from);
  const to = str(body?.to);
  if (!from || !to) {
    return json({ ok: false, error: "From and to are required." }, 400);
  }
  const rows: any[] = await allRows(() =>
    db.from("sale_pickups")
      .select(
        "id, sale_id, sale_item_id, quantity_milliunits, refund_minor_units, refund_method, bank_name, created_by, created_at, note",
      )
      .eq("customer_id", ctx.customerId).eq("kind", "CANCEL")
      .gte("created_at", from).lt("created_at", to)
  );
  rows.sort((a, b) =>
    str(b.created_at).localeCompare(str(a.created_at)) ||
    str(b.id).localeCompare(str(a.id))
  );
  if (rows.length === 0) return json({ ok: true, refunds: [] });
  const saleIds = [...new Set(rows.map((r) => str(r.sale_id)).filter(Boolean))];
  const itemIds = [
    ...new Set(rows.map((r) => str(r.sale_item_id)).filter(Boolean)),
  ];
  const actorIds = [
    ...new Set(rows.map((r) => str(r.created_by)).filter(Boolean)),
  ];
  const sales = new Map<string, any>();
  for (let i = 0; i < saleIds.length; i += 500) {
    const ids = saleIds.slice(i, i + 500);
    const saleRows = await allRows(() =>
      db.from("sales")
        .select("id, receipt_number, customer_name, customer_id, created_at")
        .eq("customer_id", ctx.customerId).in("id", ids)
    );
    for (const s of saleRows) sales.set(s.id, s);
  }
  const items = new Map<string, any>();
  for (let i = 0; i < itemIds.length; i += 500) {
    const ids = itemIds.slice(i, i + 500);
    const itemRows = await allRows(() =>
      db.from("sale_items")
        .select("id, product_name_snapshot, product_id")
        .eq("customer_id", ctx.customerId).in("id", ids)
    );
    for (const item of itemRows) items.set(item.id, item);
  }
  const productIds = [
    ...new Set(
      [...items.values()].map((i) => str(i.product_id)).filter(Boolean),
    ),
  ];
  const products = new Map<string, any>();
  for (let i = 0; i < productIds.length; i += 500) {
    const ids = productIds.slice(i, i + 500);
    const productRows = await allRows(() =>
      db.from("pos_products")
        .select("id, unit, pack_units_json")
        .eq("customer_id", ctx.customerId).in("id", ids)
    );
    for (const product of productRows) products.set(product.id, product);
  }
  const names = new Map<string, string>();
  for (let i = 0; i < actorIds.length; i += 500) {
    const ids = actorIds.slice(i, i + 500);
    const users = await allRows(() =>
      db.from("pos_users")
        .select("id, username")
        .eq("customer_id", ctx.customerId).in("id", ids)
    );
    for (const user of users) names.set(user.id, user.username);
  }
  const groups = new Map<string, any[]>();
  for (const row of rows) {
    const key = `${row.sale_id}|${row.created_at}|${row.created_by}`;
    const group = groups.get(key) ?? [];
    group.push(row);
    groups.set(key, group);
  }
  const refunds: any[] = [];
  for (const group of groups.values()) {
    const first = group[0];
    const sale = sales.get(first.sale_id) ?? {};
    const parts: any[] = [];
    const itemTotals = new Map<string, { quantity: number; amount: number }>();
    let total = 0;
    for (const row of group) {
      const amount = Number(row.refund_minor_units ?? 0);
      total += amount;
      if (amount > 0) {
        const method = row.refund_method ?? "CASH";
        const bank = row.bank_name ?? null;
        const prior = parts.find((part) =>
          part.method === method && part.bank_name === bank
        );
        if (prior) prior.amount_minor_units += amount;
        else {parts.push({
            method,
            bank_name: bank,
            amount_minor_units: amount,
          });}
      }
      const qty = Number(row.quantity_milliunits ?? 0);
      const itemTotal = itemTotals.get(row.sale_item_id) ??
        { quantity: 0, amount: 0 };
      itemTotal.quantity += qty;
      itemTotal.amount += amount;
      itemTotals.set(row.sale_item_id, itemTotal);
    }
    const refundLines: any[] = [];
    for (const [itemId, totalForItem] of itemTotals) {
      if (totalForItem.quantity <= 0) continue;
      const item = items.get(itemId) ?? {};
      const product = products.get(item.product_id) ?? null;
      refundLines.push({
        sale_item_id: itemId,
        product_name: item.product_name_snapshot ?? "",
        stock_unit: product
          ? smallestUnitLabel(product.unit, product.pack_units_json)
          : "",
        quantity_milliunits: totalForItem.quantity,
        amount_minor_units: totalForItem.amount,
      });
    }
    // One order of the parts for every device: cash, bank, loan.
    const rank = (m: string) => (m === "CASH" ? 0 : m === "BANK" ? 1 : 2);
    parts.sort((a, b) =>
      rank(a.method) - rank(b.method) ||
      str(a.bank_name).localeCompare(str(b.bank_name))
    );
    const customer = str(sale.customer_name).trim();
    refunds.push({
      id: first.id,
      sale_id: first.sale_id,
      receipt_number: sale.receipt_number ?? "",
      customer_name: customer === "" ? "Walk-in customer" : customer,
      customer_id: sale.customer_id ?? null,
      sale_date: sale.created_at ?? first.created_at,
      created_at: first.created_at,
      created_by: first.created_by,
      actor_name: names.get(first.created_by) ?? null,
      note: first.note ?? null,
      refund_minor_units: total,
      parts,
      lines: refundLines,
    });
  }
  return json({ ok: true, refunds });
}

/**
 * Every refund of a faktur's ቀሪ እቃ goods between two instants, read by the
 * day of the refund itself. One entry per group_id, with only its was_pickup
 * lines and the REFUND payments that carry the same group_id.
 */
export async function listFakturRefunds(db: any, ctx: Ctx, body: any) {
  const from = str(body?.from);
  const to = str(body?.to);
  const orderId = str(body?.order_id);
  const forOrder = (query: any) =>
    orderId ? query.eq("order_id", orderId) : query;
  if (!from || !to) {
    return json({ ok: false, error: "From and to are required." }, 400);
  }
  // Old REFUND payments without a group_id on a faktur with a LATER take.
  const oldRows: any[] = await allRows(() =>
    forOrder(
      db.from("bulk_order_payments")
        .select(
          "id, order_id, method, bank_name, amount_minor_units, created_by, created_at",
        )
        .eq("customer_id", ctx.customerId).eq("kind", "REFUND")
        .gte("created_at", from).lt("created_at", to)
        .is("group_id", null),
    )
  );
  const cancelRows: any[] = await allRows(() =>
    forOrder(
      db.from("bulk_order_cancels")
        .select(
          "id, order_id, line_id, group_id, quantity_milliunits, was_pickup, refund_method, created_by, created_at",
        )
        .eq("customer_id", ctx.customerId)
        .gte("created_at", from).lt("created_at", to),
    )
  );
  cancelRows.sort((a, b) =>
    str(b.created_at).localeCompare(str(a.created_at)) ||
    str(b.id).localeCompare(str(a.id))
  );
  const groups = new Map<string, any[]>();
  for (const row of cancelRows) {
    const group = groups.get(str(row.group_id)) ?? [];
    group.push(row);
    groups.set(str(row.group_id), group);
  }
  const orderIds = [
    ...new Set(
      [...cancelRows, ...oldRows].map((r) => str(r.order_id)).filter(Boolean),
    ),
  ];
  const lineIds = [
    ...new Set(cancelRows.map((r) => str(r.line_id)).filter(Boolean)),
  ];
  const actorIds = [
    ...new Set(
      [...cancelRows, ...oldRows].map((r) => str(r.created_by)).filter(Boolean),
    ),
  ];
  const orders = new Map<string, any>();
  for (let i = 0; i < orderIds.length; i += 500) {
    const ids = orderIds.slice(i, i + 500);
    for (
      const o of await allRows(() =>
        db.from("bulk_orders")
          .select("id, order_no, pos_customer_id, created_at")
          .eq("customer_id", ctx.customerId).in("id", ids)
      )
    ) orders.set(o.id, o);
  }
  const lines = new Map<string, any>();
  for (let i = 0; i < lineIds.length; i += 500) {
    const ids = lineIds.slice(i, i + 500);
    for (
      const l of await allRows(() =>
        db.from("bulk_order_lines")
          .select("id, product_name_snapshot, product_id")
          .eq("customer_id", ctx.customerId).in("id", ids)
      )
    ) lines.set(l.id, l);
  }
  const productIds = [
    ...new Set(
      [...lines.values()].map((l) => str(l.product_id)).filter(Boolean),
    ),
  ];
  const products = new Map<string, any>();
  for (let i = 0; i < productIds.length; i += 500) {
    const ids = productIds.slice(i, i + 500);
    for (
      const p of await allRows(() =>
        db.from("pos_products")
          .select("id, unit, pack_units_json")
          .eq("customer_id", ctx.customerId).in("id", ids)
      )
    ) products.set(p.id, p);
  }
  const names = new Map<string, string>();
  for (let i = 0; i < actorIds.length; i += 500) {
    const ids = actorIds.slice(i, i + 500);
    for (
      const u of await allRows(() =>
        db.from("pos_users")
          .select("id, username")
          .eq("customer_id", ctx.customerId).in("id", ids)
      )
    ) names.set(u.id, u.username);
  }
  const customerIds = [
    ...new Set(
      [...orders.values()].map((o) => str(o.pos_customer_id)).filter(Boolean),
    ),
  ];
  const customerNames = new Map<string, string>();
  for (let i = 0; i < customerIds.length; i += 500) {
    const ids = customerIds.slice(i, i + 500);
    for (
      const c of await allRows(() =>
        db.from("pos_customers")
          .select("id, name")
          .eq("customer_id", ctx.customerId).in("id", ids)
      )
    ) customerNames.set(c.id, c.name);
  }
  const payments = new Map<string, any[]>();
  const groupIds = [...groups.keys()];
  for (let i = 0; i < groupIds.length; i += 500) {
    const ids = groupIds.slice(i, i + 500);
    for (
      const pay of await allRows(() =>
        db.from("bulk_order_payments")
          .select("group_id, method, bank_name, amount_minor_units")
          .eq("customer_id", ctx.customerId).eq("kind", "REFUND").in(
            "group_id",
            ids,
          )
      )
    ) {
      const group = payments.get(str(pay.group_id)) ?? [];
      group.push(pay);
      payments.set(str(pay.group_id), group);
    }
  }
  const refunds: any[] = [];
  for (const [groupId, group] of groups) {
    const pickupRows = group.filter((r) => Number(r.was_pickup) === 1);
    if (pickupRows.length === 0) continue;
    const first = pickupRows[0];
    const order = orders.get(str(first.order_id)) ?? {};
    const payRows = payments.get(groupId) ?? [];
    const parts: any[] = [];
    let total = 0;
    for (const pay of payRows) {
      const amount = Number(pay.amount_minor_units ?? 0);
      if (amount <= 0) continue;
      total += amount;
      const method = pay.method ?? "CASH";
      const bank = pay.bank_name ?? null;
      const prior = parts.find((p) =>
        p.method === method && p.bank_name === bank
      );
      if (prior) prior.amount_minor_units += amount;
      else parts.push({ method, bank_name: bank, amount_minor_units: amount });
    }
    const rank = (m: string) => (m === "CASH" ? 0 : m === "BANK" ? 1 : 2);
    parts.sort((a, b) =>
      rank(a.method) - rank(b.method) ||
      str(a.bank_name).localeCompare(str(b.bank_name))
    );
    pickupRows.sort((a, b) => str(a.line_id).localeCompare(str(b.line_id)));
    const refundLines: any[] = [];
    for (const row of pickupRows) {
      const line = lines.get(str(row.line_id)) ?? {};
      const product = products.get(str(line.product_id)) ?? null;
      refundLines.push({
        sale_item_id: str(row.line_id),
        product_name: line.product_name_snapshot ?? "",
        stock_unit: product
          ? smallestUnitLabel(product.unit, product.pack_units_json)
          : "",
        quantity_milliunits: Number(row.quantity_milliunits ?? 0),
        amount_minor_units: 0,
      });
    }
    const chosen = str(first.refund_method);
    const note = total > 0
      ? null
      : (chosen === "REST" ? "Taken off the unpaid rest" : "No money back");
    const no = order.order_no != null ? Number(order.order_no) : null;
    refunds.push({
      id: `faktur:${groupId}`,
      sale_id: str(first.order_id),
      receipt_number: no != null ? `F-${String(no).padStart(5, "0")}` : "",
      customer_name:
        str(customerNames.get(str(order.pos_customer_id)) ?? "").trim() ||
        "Walk-in customer",
      customer_id: order.pos_customer_id ?? null,
      sale_date: first.created_at,
      created_at: first.created_at,
      created_by: first.created_by,
      actor_name: names.get(str(first.created_by)) ?? null,
      note,
      refund_minor_units: total,
      parts,
      lines: refundLines,
    });
  }
  if (oldRows.length > 0) {
    const oldOrderIds = [
      ...new Set(oldRows.map((r) => str(r.order_id)).filter(Boolean)),
    ];
    const laterOrders = new Set<string>();
    for (let i = 0; i < oldOrderIds.length; i += 500) {
      const ids = oldOrderIds.slice(i, i + 500);
      for (
        const t of await allRows(() =>
          db.from("bulk_order_takes")
            .select("order_id")
            .eq("customer_id", ctx.customerId).eq("kind", "LATER").in(
              "order_id",
              ids,
            )
        )
      ) {
        laterOrders.add(str(t.order_id));
      }
    }
    for (const row of oldRows) {
      if (!laterOrders.has(str(row.order_id))) continue;
      const amount = Number(row.amount_minor_units ?? 0);
      if (amount <= 0) continue;
      const order = orders.get(str(row.order_id)) ?? {};
      const no = order.order_no != null ? Number(order.order_no) : null;
      refunds.push({
        id: `faktur-old:${str(row.id)}`,
        sale_id: str(row.order_id),
        receipt_number: no != null ? `F-${String(no).padStart(5, "0")}` : "",
        customer_name:
          str(customerNames.get(str(order.pos_customer_id)) ?? "").trim() ||
          "Walk-in customer",
        customer_id: order.pos_customer_id ?? null,
        sale_date: row.created_at,
        created_at: row.created_at,
        created_by: row.created_by,
        actor_name: names.get(str(row.created_by)) ?? null,
        note: "Items were not recorded then",
        refund_minor_units: amount,
        parts: [{
          method: row.method ?? "CASH",
          bank_name: row.bank_name ?? null,
          amount_minor_units: amount,
        }],
        lines: [],
      });
    }
  }
  refunds.sort((a, b) =>
    str(b.created_at).localeCompare(str(a.created_at)) ||
    str(b.id).localeCompare(str(a.id))
  );
  return json({ ok: true, refunds });
}

export async function swapCollectLater(db: any, ctx: Ctx, body: any) {
  const saleId = str(body?.sale_id);
  const rows = cancelLines(body);
  const newSale = body?.new_sale;
  if (
    !saleId || rows.length === 0 || newSale == null ||
    typeof newSale !== "object" || newSale.sale == null ||
    typeof newSale.sale !== "object"
  ) {
    return json({ ok: false, error: "Incomplete swap." }, 400);
  }
  const initialPickups = Array.isArray(body?.initial_pickups)
    ? body.initial_pickups
    : [];
  const { data, error } = await db.rpc("pos_swap_collect_later", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_sale_id: saleId,
    p_cancel_lines: rows,
    p_new_sale: newSale,
    p_initial_pickups: initialPickups,
  });
  if (error) return rpcFailure(error.message);
  const res = rpcJson(data);
  return json({
    ok: true,
    refund_minor: res.refund_minor ?? 0,
    new_sale_id: res.new_sale_id,
    new_receipt_number: res.new_receipt_number,
    duplicate: res.duplicate === true,
  });
}

export async function undoPickup(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const saleId = str(body?.sale_id);
  const saleItemId = str(body?.sale_item_id);
  const qty = Number(body?.quantity_milliunits ?? 0);
  if (!saleId || !saleItemId || !Number.isInteger(qty) || qty <= 0) {
    return json({ ok: false, error: "Enter a quantity above zero." }, 400);
  }
  const { data, error } = await db.rpc("pos_undo_pickup", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_sale_id: saleId,
    p_sale_item_id: saleItemId,
    p_qty: qty,
  });
  if (error) return rpcFailure(error.message);
  return json({ ok: true, pickup: data });
}
