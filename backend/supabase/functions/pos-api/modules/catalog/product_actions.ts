import type { Ctx } from "../../shared/types.ts";
import { json, tenantRow } from "../../shared/helpers.ts";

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
    is_active: 1,
    created_at: p.created_at ?? new Date().toISOString(),
  });
  const ins = await db.from("pos_products").insert(row);
  if (ins.error) {
    if (/duplicate key|unique/i.test(ins.error.message)) {
      return json({ ok: false, error: "A saved name already exists." }, 409);
    }
    throw new Error(ins.error.message);
  }
  return json({ ok: true, id: row.id });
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
  // MU-01: only touch pack units when the caller sent the key. An older
  // cached web bundle (or any caller) that omits it must not wipe them.
  // MU-02: once the product has stock or movement history the factor chain
  // is locked, because stored quantities are smallest-unit milliunits.
  if (pack.present) {
    const locked = await unitChainLocked(db, ctx, String(p.id), pack.value);
    if (locked) {
      return json({ ok: false, error: UNIT_CHAIN_LOCKED }, 409);
    }
  }
  const patch: Record<string, unknown> = {
    name: p.name,
    code: p.code ?? null,
    category: p.category ?? null,
    unit: p.unit ?? null,
    selling_price_minor_units: p.selling_price_minor_units ?? 0,
    is_active: p.is_active ?? 1,
    updated_at: new Date().toISOString(),
  };
  if (pack.present) patch.pack_units_json = pack.value;
  const up = await db.from("pos_products").update(patch)
    .eq("customer_id", ctx.customerId).eq("id", p.id);
  if (up.error) {
    if (/duplicate key|unique/i.test(up.error.message)) {
      return json({ ok: false, error: "A saved name already exists." }, 409);
    }
    throw new Error(up.error.message);
  }
  return json({ ok: true });
}

export async function setProductActive(
  db: any,
  ctx: Ctx,
  body: any,
  active: number,
) {
  const up = await db.from("pos_products").update({
    is_active: active,
    updated_at: new Date().toISOString(),
  }).eq("customer_id", ctx.customerId).eq("id", String(body.id ?? ""));
  if (up.error) throw new Error(up.error.message);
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

export const UNIT_CHAIN_LOCKED =
  "This product already has stock or transaction history, so its unit sizes cannot be changed.";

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

function factorChain(raw: unknown): string {
  if (raw == null || raw === "") return "";
  try {
    const parsed = typeof raw === "string" ? JSON.parse(raw) : raw;
    if (!Array.isArray(parsed)) return "";
    return parsed.map((e) => String(e?.factor_milliunits ?? "")).join(",");
  } catch {
    return "";
  }
}

/// True when [next] changes the product's factor chain AND the product has
/// stock on hand or any stock movement in this tenant. Relabelling a unit
/// without changing a factor stays allowed (same rule as the native wizard
/// and repository).
async function unitChainLocked(
  db: any,
  ctx: Ctx,
  productId: string,
  next: string | null,
): Promise<boolean> {
  const cur = await db.from("pos_products").select("pack_units_json")
    .eq("customer_id", ctx.customerId).eq("id", productId).maybeSingle();
  if (cur.error) throw new Error(`unit chain check: ${cur.error.message}`);
  if (!cur.data) return false;
  if (factorChain(cur.data.pack_units_json) === factorChain(next)) {
    return false;
  }
  const stock = await db.from("store_inventory").select("id")
    .eq("customer_id", ctx.customerId).eq("product_id", productId)
    .neq("on_hand_milliunits", 0).limit(1);
  if (stock.error) throw new Error(`unit chain check: ${stock.error.message}`);
  if ((stock.data ?? []).length > 0) return true;
  const moves = await db.from("stock_movements").select("id")
    .eq("customer_id", ctx.customerId).eq("product_id", productId).limit(1);
  if (moves.error) throw new Error(`unit chain check: ${moves.error.message}`);
  return (moves.data ?? []).length > 0;
}
