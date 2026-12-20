import type { Ctx } from "../../shared/types.ts";
import { json, rpcFailure, str } from "../../shared/helpers.ts";

// Round 4 I1: the owner's bulk-order customer list and their fixed prices.
// Owner-only writes (authorization.ts gates the actions) and every row is
// scoped to the tenant from the verified JWT. Rows written here reach the
// tills through the sync pull tables, same as every other master row.

function nowIso(): string {
  return new Date().toISOString();
}

export async function listBulkCustomers(
  db: any,
  ctx: Ctx,
  _body: any,
): Promise<Response> {
  const { data: links, error: lErr } = await db
    .from("bulk_customers").select("*")
    .eq("customer_id", ctx.customerId)
    .is("deleted_at", null);
  if (lErr) return rpcFailure(lErr.message);
  const { data: customers, error: cErr } = await db
    .from("pos_customers").select("*")
    .eq("customer_id", ctx.customerId)
    .is("deleted_at", null);
  if (cErr) return rpcFailure(cErr.message);
  const { data: prices, error: pErr } = await db
    .from("bulk_customer_prices").select("*")
    .eq("customer_id", ctx.customerId)
    .is("deleted_at", null);
  if (pErr) return rpcFailure(pErr.message);
  const { data: orders, error: oErr } = await db
    .from("bulk_orders")
    .select("id, pos_customer_id, status, cancelled_at")
    .eq("customer_id", ctx.customerId);
  if (oErr) return rpcFailure(oErr.message);
  const { data: balances, error: bErr } = await db.rpc(
    "pos_credit_customer_balances",
    { p_customer: ctx.customerId },
  );
  if (bErr) return rpcFailure(bErr.message);

  const customerById = new Map<string, any>(
    (customers ?? []).map((c: any) => [c.id, c]),
  );
  const openByCustomer = new Map<string, number>();
  for (const o of orders ?? []) {
    if (o.status !== "OPEN" || o.cancelled_at != null) continue;
    openByCustomer.set(
      o.pos_customer_id,
      (openByCustomer.get(o.pos_customer_id) ?? 0) + 1,
    );
  }
  const owedByCustomer = new Map<string, number>();
  for (const b of balances ?? []) {
    const value = Number(b.outstanding_minor_units ?? 0);
    owedByCustomer.set(b.pos_customer_id, value > 0 ? value : 0);
  }
  const pricesByCustomer = new Map<string, Record<string, number>>();
  for (const p of prices ?? []) {
    const map = pricesByCustomer.get(p.pos_customer_id) ?? {};
    map[p.product_id] = Number(p.price_minor_units ?? 0);
    pricesByCustomer.set(p.pos_customer_id, map);
  }

  const rows = [];
  for (const link of links ?? []) {
    const c = customerById.get(link.pos_customer_id);
    if (!c) continue;
    rows.push({
      id: c.id,
      name: c.name,
      phone: c.phone ?? null,
      notes: c.notes ?? null,
      customer_no: c.customer_no == null ? null : Number(c.customer_no),
      created_at: c.created_at,
      updated_at: c.updated_at ?? null,
      deleted_at: c.deleted_at ?? null,
      open_orders: openByCustomer.get(c.id) ?? 0,
      owed: owedByCustomer.get(c.id) ?? 0,
      prices: pricesByCustomer.get(c.id) ?? {},
    });
  }
  rows.sort((a, b) =>
    String(a.name).toLowerCase().localeCompare(String(b.name).toLowerCase())
  );
  return json({ ok: true, customers: rows });
}

export async function saveBulkCustomer(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const customerId = str(body?.customer_id);
  if (!customerId) {
    return json({ ok: false, error: "Customer id required." }, 400);
  }
  const { data: customer, error: cErr } = await db
    .from("pos_customers").select("id")
    .eq("customer_id", ctx.customerId)
    .eq("id", customerId)
    .is("deleted_at", null)
    .maybeSingle();
  if (cErr) return rpcFailure(cErr.message);
  if (!customer) return json({ ok: false, error: "Customer not found." }, 404);
  const { data: existing, error: eErr } = await db
    .from("bulk_customers").select("id")
    .eq("customer_id", ctx.customerId)
    .eq("pos_customer_id", customerId)
    .is("deleted_at", null)
    .maybeSingle();
  if (eErr) return rpcFailure(eErr.message);
  if (existing) return json({ ok: true });
  const now = nowIso();
  const { error } = await db.from("bulk_customers").upsert({
    id: `bc:${customerId}`,
    customer_id: ctx.customerId,
    pos_customer_id: customerId,
    added_by: ctx.userId,
    created_at: now,
    updated_at: now,
    deleted_at: null,
  }, { onConflict: "customer_id,id" });
  if (error) return rpcFailure(error.message);
  return json({ ok: true });
}

export async function removeBulkCustomer(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const customerId = str(body?.customer_id);
  if (!customerId) {
    return json({ ok: false, error: "Customer id required." }, 400);
  }
  const { data: existing, error: eErr } = await db
    .from("bulk_customers").select("id")
    .eq("customer_id", ctx.customerId)
    .eq("pos_customer_id", customerId)
    .is("deleted_at", null)
    .maybeSingle();
  if (eErr) return rpcFailure(eErr.message);
  if (!existing) return json({ ok: true });
  const { data: openOrders, error: oErr } = await db
    .from("bulk_orders").select("id")
    .eq("customer_id", ctx.customerId)
    .eq("pos_customer_id", customerId)
    .eq("status", "OPEN")
    .is("cancelled_at", null)
    .limit(1);
  if (oErr) return rpcFailure(oErr.message);
  if ((openOrders ?? []).length > 0) {
    return json({ ok: false, error: "This customer has open orders." }, 400);
  }
  const now = nowIso();
  const { error } = await db.from("bulk_customers").update({
    deleted_at: now,
    updated_at: now,
  }).eq("customer_id", ctx.customerId).eq("id", existing.id);
  if (error) return rpcFailure(error.message);
  return json({ ok: true });
}

export async function saveBulkCustomerPrices(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const customerId = str(body?.customer_id);
  if (!customerId) {
    return json({ ok: false, error: "Customer id required." }, 400);
  }
  const raw = body?.prices;
  const prices: Record<string, number> = {};
  if (raw != null && typeof raw === "object" && !Array.isArray(raw)) {
    for (const [productId, value] of Object.entries(raw)) {
      const price = Number(value);
      if (!Number.isFinite(price) || price < 0) continue;
      prices[productId] = Math.round(price);
    }
  }
  const { data: live, error: lErr } = await db
    .from("bulk_customer_prices").select("*")
    .eq("customer_id", ctx.customerId)
    .eq("pos_customer_id", customerId)
    .is("deleted_at", null);
  if (lErr) return rpcFailure(lErr.message);
  const liveByProduct = new Map<string, any>(
    (live ?? []).map((r: any) => [r.product_id, r]),
  );
  const now = nowIso();
  for (const [productId, price] of Object.entries(prices)) {
    const existing = liveByProduct.get(productId);
    if (existing) {
      liveByProduct.delete(productId);
      const { error } = await db.from("bulk_customer_prices").update({
        price_minor_units: price,
        updated_by: ctx.userId,
        updated_at: now,
      }).eq("customer_id", ctx.customerId).eq("id", existing.id);
      if (error) return rpcFailure(error.message);
    } else {
      const { error } = await db.from("bulk_customer_prices").upsert({
        id: `bcp:${customerId}:${productId}`,
        customer_id: ctx.customerId,
        pos_customer_id: customerId,
        product_id: productId,
        price_minor_units: price,
        updated_by: ctx.userId,
        created_at: now,
        updated_at: now,
        deleted_at: null,
      }, { onConflict: "customer_id,id" });
      if (error) return rpcFailure(error.message);
    }
  }
  for (const removed of liveByProduct.values()) {
    const { error } = await db.from("bulk_customer_prices").update({
      deleted_at: now,
      updated_at: now,
      updated_by: ctx.userId,
    }).eq("customer_id", ctx.customerId).eq("id", removed.id);
    if (error) return rpcFailure(error.message);
  }
  return json({ ok: true });
}
