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
  // Round 5 C10 (M5): owed and openOrders come from fakturs, never from
  // Customers credit. Compute per-order balance and Finished status from the
  // hydrated order json (same math as BulkOrderMath on the native tills).
  const { data: orderData, error: oErr } = await db.rpc(
    "pos_list_bulk_orders",
    { p_customer: ctx.customerId, p_status: null, p_search: null },
  );
  if (oErr) return rpcFailure(oErr.message);
  const orders: any[] =
    (typeof orderData === "string" ? JSON.parse(orderData) : (orderData ?? {}))
      .orders ?? [];

  const customerById = new Map<string, any>(
    (customers ?? []).map((c: any) => [c.id, c]),
  );
  const openByCustomer = new Map<string, number>();
  const owedByCustomer = new Map<string, number>();
  const scale = (qty: number, price: number) =>
    Math.floor((qty * price + 500) / 1000);
  for (const o of orders) {
    if (o.status !== "OPEN" || o.cancelled_at != null) continue;
    const cid = String(o.customer_id ?? "");
    const lines: any[] = Array.isArray(o.lines) ? o.lines : [];
    const takes: any[] = Array.isArray(o.takes) ? o.takes : [];
    const payments: any[] = Array.isArray(o.payments) ? o.payments : [];
    var itemsTotal = 0;
    var workersTotal = 0;
    var itemsPaid = 0;
    var workersPaid = 0;
    var any = false;
    var allFulfilled = true;
    for (const l of lines) {
      if (l.deleted_at != null) continue;
      const qty = Number(l.quantity_milliunits ?? 0) -
        Number(l.cancelled_milliunits ?? 0);
      itemsTotal += scale(qty, Number(l.unit_price_minor_units ?? 0));
      workersTotal += scale(qty, Number(l.workers_price_minor_units ?? 0));
      const lineTakes = takes.filter((t: any) =>
        String(t.line_id) === String(l.id)
      );
      var taken = 0;
      var hasLater = false;
      for (const t of lineTakes) {
        if (t.kind === "TAKE") taken += Number(t.quantity_milliunits ?? 0);
        else if (t.kind === "RETURN") {
          taken -= Number(t.quantity_milliunits ?? 0);
        } else if (t.kind === "LATER") hasLater = true;
      }
      const untaken = qty - taken;
      if (untaken > 0 && !hasLater) {
        any = true;
        allFulfilled = false;
      } else if (qty > 0) {
        any = true;
      }
    }
    for (const p of payments) {
      const sign = p.kind === "PAYMENT" ? 1 : -1;
      itemsPaid += sign * Number(p.items_part_minor_units ?? 0);
      workersPaid += sign * Number(p.workers_part_minor_units ?? 0);
    }
    const balance = (itemsTotal - itemsPaid) + (workersTotal - workersPaid);
    owedByCustomer.set(
      cid,
      (owedByCustomer.get(cid) ?? 0) + Math.max(balance, 0),
    );
    const finished = o.released_at != null && lines.length > 0 && any &&
      allFulfilled;
    if (!finished) {
      openByCustomer.set(cid, (openByCustomer.get(cid) ?? 0) + 1);
    }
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
      city_id: link.city_id ?? null,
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
  const cityId = str(body?.city_id);
  if (customerId === "walk-in") {
    return json(
      { ok: false, error: "Berari cannot be on the faktur list." },
      400,
    );
  }
  if (!cityId) return json({ ok: false, error: "Choose a city." }, 400);
  const { data: city, error: cityErr } = await db
    .from("faktur_cities").select("id")
    .eq("customer_id", ctx.customerId)
    .eq("id", cityId)
    .is("deleted_at", null)
    .maybeSingle();
  if (cityErr) return rpcFailure(cityErr.message);
  if (!city) return json({ ok: false, error: "Choose a city." }, 400);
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
    city_id: cityId,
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

// Round 5 C3: faktur cities (owner adds, renames and deletes; one city per
// faktur customer).
export async function listFakturCities(
  db: any,
  ctx: Ctx,
  _body: any,
): Promise<Response> {
  const { data, error } = await db
    .from("faktur_cities").select("*")
    .eq("customer_id", ctx.customerId)
    .is("deleted_at", null)
    .order("name", { ascending: true });
  if (error) return rpcFailure(error.message);
  return json({ ok: true, cities: data ?? [] });
}

export async function saveFakturCity(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const name = str(body?.name).trim();
  if (!name) return json({ ok: false, error: "Enter a city name." }, 400);
  const id = str(body?.id) || crypto.randomUUID();
  const { data: dup, error: dErr } = await db
    .from("faktur_cities").select("id")
    .eq("customer_id", ctx.customerId)
    .ilike("name", name)
    .is("deleted_at", null)
    .neq("id", id)
    .maybeSingle();
  if (dErr) return rpcFailure(dErr.message);
  if (dup) {
    return json(
      { ok: false, error: "A city with this name already exists." },
      400,
    );
  }
  const now = nowIso();
  const { data: existing, error: eErr } = await db
    .from("faktur_cities").select("id")
    .eq("customer_id", ctx.customerId)
    .eq("id", id)
    .maybeSingle();
  if (eErr) return rpcFailure(eErr.message);
  const { data, error } = await db.from("faktur_cities").upsert({
    customer_id: ctx.customerId,
    id,
    name,
    created_by: ctx.userId,
    created_at: existing?.created_at ?? now,
    updated_at: now,
    deleted_at: null,
  }, { onConflict: "customer_id,id" }).select().single();
  if (error) return rpcFailure(error.message);
  return json({ ok: true, city: data });
}

export async function deleteFakturCity(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const cityId = str(body?.city_id);
  if (!cityId) return json({ ok: false, error: "City id required." }, 400);
  const { data: used, error: uErr } = await db
    .from("bulk_customers").select("id")
    .eq("customer_id", ctx.customerId)
    .eq("city_id", cityId)
    .is("deleted_at", null)
    .limit(1);
  if (uErr) return rpcFailure(uErr.message);
  if ((used ?? []).length > 0) {
    return json({ ok: false, error: "Move this city's customers first." }, 400);
  }
  const now = nowIso();
  const { error } = await db.from("faktur_cities")
    .update({ deleted_at: now, updated_at: now })
    .eq("customer_id", ctx.customerId)
    .eq("id", cityId);
  if (error) return rpcFailure(error.message);
  return json({ ok: true });
}

export async function moveBulkCustomer(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const customerId = str(body?.customer_id);
  const cityId = str(body?.city_id);
  if (!customerId || !cityId) {
    return json({ ok: false, error: "Customer and city required." }, 400);
  }
  const { data: city, error: cErr } = await db
    .from("faktur_cities").select("id")
    .eq("customer_id", ctx.customerId)
    .eq("id", cityId)
    .is("deleted_at", null)
    .maybeSingle();
  if (cErr) return rpcFailure(cErr.message);
  if (!city) return json({ ok: false, error: "Choose a city." }, 400);
  const { error } = await db.from("bulk_customers")
    .update({ city_id: cityId, updated_at: nowIso() })
    .eq("customer_id", ctx.customerId)
    .eq("pos_customer_id", customerId)
    .is("deleted_at", null);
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
