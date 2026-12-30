import type { Ctx } from "../../shared/types.ts";
import { json, tenantRow } from "../../shared/helpers.ts";
import { logChange, rowOf } from "../../shared/audit_changes.ts";

export async function ensureCategory(db: any, ctx: Ctx, category: unknown) {
  const name = String(category ?? "").trim();
  if (!name) return;
  const { data, error } = await db.from("product_categories").select("id,name")
    .eq("customer_id", ctx.customerId);
  if (error) throw new Error(error.message);
  if (
    (data ?? []).some((r: any) => r.name.toLowerCase() === name.toLowerCase())
  ) return;
  const now = new Date().toISOString();
  const result = await db.from("product_categories").upsert({
    customer_id: ctx.customerId,
    id: `category:${name.toLowerCase()}`,
    name,
    archived: 0,
    created_at: now,
    updated_at: now,
  }, { onConflict: "customer_id,id" });
  if (result.error) throw new Error(result.error.message);
}

export async function saveProduct(db: any, ctx: Ctx, body: any) {
  const p = body.product ?? {};
  const invalid = validateProduct(p);
  if (invalid) return json({ ok: false, error: invalid }, 400);
  const pack = parsePackUnits(p);
  if (pack.error) return json({ ok: false, error: pack.error }, 400);
  if (await duplicateName(db, ctx, String(p.name ?? ""), null)) {
    return json({ ok: false, error: "A saved name already exists." }, 409);
  }
  const row = tenantRow(ctx, p, {
    ...(pack.present ? { pack_units_json: pack.value } : {}),
    id: p.id ?? crypto.randomUUID(),
    workers_price_minor_units: p.workers_price_minor_units ?? 0,
    is_active: 1,
    created_at: p.created_at ?? new Date().toISOString(),
  });
  // Bought price is a cost field — without cost_profit the caller's
  // value is ignored and the column default (0) is stored.
  if (!ctx.canSeeCosts) delete row.bought_price_minor_units;
  await ensureCategory(db, ctx, p.category);
  const ins = await db.from("pos_products").insert(row);
  if (ins.error) {
    if (/duplicate key|unique/i.test(ins.error.message)) {
      return json({ ok: false, error: "A saved name already exists." }, 409);
    }
    throw new Error(ins.error.message);
  }
  await logChange(db, ctx, "pos_log_product", null, row);
  return json({
    ok: true,
    id: row.id,
    workers_price_minor_units: Number(row.workers_price_minor_units ?? 0),
  });
}

export async function updateProduct(db: any, ctx: Ctx, body: any) {
  const p = body.product ?? {};
  if (!p.id) return json({ ok: false, error: "Missing product id." }, 400);
  const invalid = validateProduct(p);
  if (invalid) return json({ ok: false, error: invalid }, 400);
  if (await duplicateName(db, ctx, String(p.name ?? ""), String(p.id))) {
    return json({ ok: false, error: "A saved name already exists." }, 409);
  }
  const pack = parsePackUnits(p);
  if (pack.error) return json({ ok: false, error: pack.error }, 400);
  const before = await rowOf(db, ctx, "pos_products", String(p.id));
  // Only touch pack units when the caller sent the key. An older
  // cached web bundle (or any caller) that omits it must not wipe them.
  const patch: Record<string, unknown> = {
    name: p.name,
    code: p.code ?? null,
    category: p.category ?? null,
    unit: p.unit ?? null,
    selling_price_minor_units: p.selling_price_minor_units ?? 0,
    ...(Object.hasOwn(p, "discount_price_minor_units")
      ? { discount_price_minor_units: p.discount_price_minor_units }
      : {}),
    workers_price_minor_units: p.workers_price_minor_units ?? 0,
    is_active: p.is_active ?? 1,
    updated_at: new Date().toISOString(),
  };
  // The unit-size RPC runs FIRST: when it refuses (open stocktake, unknown
  // product) nothing else was saved, so the edit is all-or-nothing.
  let adjustedStores: number | null = null;
  if (pack.present) {
    // Owner decision 2026-12-13 (replaces an older lock): unit sizes may
    // change on a stocked product. The RPC stores the new units and, when
    // the biggest unit's size changed, keeps the biggest-unit count by
    // posting ledger adjustments, in one transaction.
    const { data, error } = await db.rpc("pos_update_product_unit_chain", {
      p_customer: ctx.customerId,
      p_actor: ctx.userId,
      p_product_id: String(p.id),
      p_pack_units_json: pack.value,
    });
    if (error) {
      const msg = String(error.message ?? "");
      if (/open stocktake|not found/i.test(msg)) {
        return json({ ok: false, error: msg }, 409);
      }
      throw new Error(msg || "Could not change unit sizes.");
    }
    const res = typeof data === "string" ? JSON.parse(data) : (data ?? {});
    adjustedStores = Number(res.adjusted_stores ?? 0);
  }
  await ensureCategory(db, ctx, p.category);
  const up = await db.from("pos_products").update(patch)
    .eq("customer_id", ctx.customerId).eq("id", p.id);
  if (up.error) {
    if (/duplicate key|unique/i.test(up.error.message)) {
      return json({ ok: false, error: "A saved name already exists." }, 409);
    }
    throw new Error(up.error.message);
  }
  const after = await rowOf(db, ctx, "pos_products", String(p.id));
  await logChange(db, ctx, "pos_log_product", before, after);
  const workersPrice = Number(p.workers_price_minor_units ?? 0);
  if (adjustedStores !== null) {
    return json({
      ok: true,
      adjusted_stores: adjustedStores,
      workers_price_minor_units: workersPrice,
    });
  }
  return json({ ok: true, workers_price_minor_units: workersPrice });
}

export async function setProductActive(
  db: any,
  ctx: Ctx,
  body: any,
  active: number,
) {
  const id = String(body.id ?? "");
  const before = await rowOf(db, ctx, "pos_products", id);
  const up = await db.from("pos_products").update({
    is_active: active,
    updated_at: new Date().toISOString(),
  }).eq("customer_id", ctx.customerId).eq("id", id);
  if (up.error) throw new Error(up.error.message);
  const after = await rowOf(db, ctx, "pos_products", id);
  await logChange(db, ctx, "pos_log_product", before, after);
  return json({ ok: true });
}

function validateProduct(p: any): string | null {
  const name = String(p.name ?? "").trim();
  if (!name) return "Product name is required.";
  if (name.length > 200) return "Product name is too long.";
  const price = p.selling_price_minor_units;
  if (price != null) {
    const n = Number(price);
    if (!Number.isFinite(n) || !Number.isInteger(n) || n < 0) {
      return "Selling price must be a non-negative whole number.";
    }
  }
  const discount = p.discount_price_minor_units;
  if (
    discount != null &&
    (!Number.isSafeInteger(Number(discount)) || Number(discount) < 0)
  ) return "Discount price must be a non-negative whole number.";
  if (discount != null && Number(discount) > Number(price ?? 0)) {
    return "The discount price is above the selling price.";
  }
  const workers = p.workers_price_minor_units;
  if (workers != null) {
    const n = Number(workers);
    if (!Number.isFinite(n) || !Number.isInteger(n) || n < 0) {
      return "Workers' price must be a non-negative whole number.";
    }
  }
  return null;
}

async function duplicateName(
  db: any,
  ctx: Ctx,
  name: string,
  excludeId: string | null,
): Promise<boolean> {
  const trimmed = name.trim().toLowerCase().replace(/[%_]/g, "");
  if (!trimmed) return false;
  let q = db.from("pos_products").select("id")
    .eq("customer_id", ctx.customerId).eq("is_active", 1).ilike(
      "name",
      trimmed,
    );
  if (excludeId) q = q.neq("id", excludeId);
  const { data, error } = await q.maybeSingle();
  if (error) throw new Error(`duplicate name check: ${error.message}`);
  return !!data;
}

/// Validates `pack_units_json` when the key is present. Accepts null, a JSON
/// array, or a JSON string of an array (what the Dart client sends), of
/// objects shaped like ProductPackUnit.toMap: unit (non-empty string),
/// factor_milliunits (integer >= 1), optional price_minor_units (integer
/// >= 0). The stored value is the canonical JSON string, or null.
export function parsePackUnits(
  p: Record<string, unknown>,
): { present: boolean; value: string | null; error?: string } {
  if (!("pack_units_json" in p)) return { present: false, value: null };
  const raw = p.pack_units_json;
  if (raw == null || raw === "") return { present: true, value: null };
  let parsed: unknown = raw;
  if (typeof raw === "string") {
    try {
      parsed = JSON.parse(raw);
    } catch {
      return { present: true, value: null, error: INVALID_PACK };
    }
  }
  if (parsed == null) return { present: true, value: null };
  if (!Array.isArray(parsed)) {
    return { present: true, value: null, error: INVALID_PACK };
  }
  const clean: Record<string, unknown>[] = [];
  for (const entry of parsed) {
    if (entry == null || typeof entry !== "object" || Array.isArray(entry)) {
      return { present: true, value: null, error: INVALID_PACK };
    }
    const e = entry as Record<string, unknown>;
    const unit = typeof e.unit === "string" ? e.unit.trim() : "";
    const factor = e.factor_milliunits;
    const price = e.price_minor_units;
    if (
      !unit || typeof factor !== "number" || !Number.isInteger(factor) ||
      factor < 1 ||
      (price != null &&
        (typeof price !== "number" || !Number.isInteger(price) || price < 0))
    ) {
      return { present: true, value: null, error: INVALID_PACK };
    }
    clean.push({
      unit,
      factor_milliunits: factor,
      ...(price != null ? { price_minor_units: price } : {}),
    });
  }
  return {
    present: true,
    value: clean.length === 0 ? null : JSON.stringify(clean),
  };
}

const INVALID_PACK =
  "Pack units must be a list of {unit, factor_milliunits >= 1, optional price_minor_units >= 0}.";
