import type { Ctx } from "../../shared/types.ts";
import { allRows, json, rpcFailure, str } from "../../shared/helpers.ts";

// The owner's bulk-order customer list and their fixed prices.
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
  const links = await allRows(() =>
    db.from("bulk_customers").select("*")
      .eq("customer_id", ctx.customerId).is("deleted_at", null)
  );
  const customers = await allRows(() =>
    db.from("pos_customers").select("*")
      .eq("customer_id", ctx.customerId).is("deleted_at", null)
  );
  const orders = await allRows(() =>
    db.from("bulk_orders").select("id, pos_customer_id")
      .eq("customer_id", ctx.customerId).eq("status", "OPEN")
      .is("archived_at", null)
  );

  const customerById = new Map<string, any>(
    customers.map((c: any) => [c.id, c]),
  );
  const openByCustomer = new Map<string, number>();
  for (const o of orders) {
    const cid = String(o.pos_customer_id ?? "");
    openByCustomer.set(cid, (openByCustomer.get(cid) ?? 0) + 1);
  }

  const rows = [];
  for (const link of links) {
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
      discount_on: link.discount_on === true,
      open_orders: openByCustomer.get(c.id) ?? 0,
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
  if (customerId === "walk-in" || customerId === "giveaway") {
    return json(
      {
        ok: false,
        error: "Berari and Home/Giveaway cannot be on the faktur list.",
      },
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
    .is("archived_at", null)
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

// Faktur cities (owner adds, renames and deletes; one city per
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
    .from("bulk_customers").select("pos_customer_id")
    .eq("customer_id", ctx.customerId)
    .eq("city_id", cityId)
    .is("deleted_at", null);
  if (uErr) return rpcFailure(uErr.message);
  // A deleted customer keeps its place on the list, but nobody can move it.
  const { data: live, error: lErr } = await db
    .from("pos_customers").select("id")
    .eq("customer_id", ctx.customerId)
    .in("id", (used ?? []).map((b: any) => b.pos_customer_id))
    .is("deleted_at", null)
    .limit(1);
  if (lErr) return rpcFailure(lErr.message);
  if ((live ?? []).length > 0) {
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

export async function setBulkCustomerDiscount(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const customerId = str(body?.customer_id);
  if (!customerId || typeof body?.on !== "boolean") {
    return json({ ok: false, error: "Customer required." }, 400);
  }
  const { data, error } = await db.from("bulk_customers")
    .update({ discount_on: body.on, updated_at: nowIso() })
    .eq("customer_id", ctx.customerId)
    .eq("pos_customer_id", customerId)
    .is("deleted_at", null)
    .select("id");
  if (error) return rpcFailure(error.message);
  if ((data ?? []).length === 0) {
    return json({
      ok: false,
      error: "This customer is not on the faktur list.",
    }, 400);
  }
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
