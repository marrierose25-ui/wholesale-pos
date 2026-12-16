import type { Ctx } from "../../shared/types.ts";

// Picklist money columns are Postgres `int` (32-bit). A sale line can carry a
// bigger total than that, so the auto-picklist display copy is capped instead
// of failing the write (same limit as modules/warehouse/picklist_items.ts).
const PICKLIST_MAX_MINOR_UNITS = 2147483647;

interface PackUnit {
  unit: string;
  factor: number;
}

function parsePackUnits(raw: unknown): PackUnit[] {
  if (typeof raw !== "string" || raw.trim() === "") return [];
  try {
    const decoded = JSON.parse(raw);
    if (!Array.isArray(decoded)) return [];
    const out: PackUnit[] = [];
    for (const e of decoded) {
      const unit = typeof e?.unit === "string" ? e.unit.trim() : "";
      const factor = Number(e?.factor_milliunits);
      if (!unit || !Number.isInteger(factor) || factor < 1) continue;
      out.push({ unit, factor });
    }
    return out;
  } catch {
    return [];
  }
}

/** Mirrors Product.unitFactorMilliunitsForChain in pos_core. */
export function chainFactor(index: number, packUnits: PackUnit[]): number {
  const count = packUnits.length + 1;
  if (count <= 1) return 1000;
  const clamped = Math.min(Math.max(index, 0), count - 1);
  let factor = 1000;
  for (let k = count - 1; k > clamped; k--) {
    factor = Math.floor((factor * packUnits[k - 1].factor + 500) / 1000);
    if (factor < 1) factor = 1;
  }
  return factor;
}

/**
 * What the warehouse picks for one sale line, the same rule as the native
 * SqfliteSaleRepository._pickQuantityFor (PK-01, assumption A5): a whole
 * number of billed units keeps the billed unit's label; a fraction is turned
 * into the smallest unit with the stock deduction's half-up rounding, then
 * rounded up so the picker never under-picks.
 */
export function pickQuantityFor(
  billed: number,
  unitFactor: number | null,
  product: { unit: unknown; pack_units_json: unknown } | null,
): { qty: number; unit: string | null } {
  const label = (raw: unknown) =>
    typeof raw === "string" && raw.trim() !== "" ? raw : null;
  const factor = unitFactor ?? 1000;
  if (!product) return { qty: Math.ceil(billed / 1000), unit: null };
  const packUnits = parsePackUnits(product.pack_units_json);
  const count = packUnits.length + 1;
  const labelAt = (i: number) =>
    label(i <= 0 ? product.unit : packUnits[i - 1].unit);
  let billedIndex: number | null = null;
  for (let i = 0; i < count; i++) {
    if (chainFactor(i, packUnits) === factor) {
      billedIndex = i;
      break;
    }
  }
  if (billed % 1000 === 0 && billedIndex !== null) {
    return { qty: billed / 1000, unit: labelAt(billedIndex) };
  }
  const base = Math.floor((billed * factor + 500) / 1000);
  return { qty: Math.ceil(base / 1000), unit: labelAt(count - 1) };
}

/**
 * Web/app parity (owner decision 2026-12-13): a sale recorded through pos-api
 * gets the same automatic picklist a native till writes when a line deducts
 * from a store with `auto_picklist` on. Ids are derived from the sale
 * (`auto:<sale id>`, items `auto:<sale item id>`) so a retried insert_sale
 * never makes a second list. Native sales are not touched: they arrive
 * through the sync gateway with the list the till already made.
 *
 * A failure here never undoes the sale; it is logged and the sale stands.
 */
export async function createAutoPicklistForSale(
  db: any,
  ctx: Ctx,
  saleId: string,
): Promise<void> {
  try {
    await createAutoPicklist(db, ctx, saleId);
  } catch (e) {
    console.error(
      "auto picklist failed",
      saleId,
      e instanceof Error ? e.message : String(e),
    );
  }
}

async function createAutoPicklist(db: any, ctx: Ctx, saleId: string) {
  if (!saleId) return;
  const picklistId = `auto:${saleId}`;
  const { data: existing, error: existErr } = await db.from("picklists")
    .select("id")
    .eq("customer_id", ctx.customerId)
    .eq("sale_id", saleId)
    .limit(1);
  if (existErr) throw new Error(existErr.message);
  if (Array.isArray(existing) && existing.length > 0) return;

  const { data: saleRows, error: saleErr } = await db.from("sales")
    .select("id, cashier_id, customer_name, created_at, status, collect_later")
    .eq("customer_id", ctx.customerId)
    .eq("id", saleId)
    .limit(1);
  if (saleErr) throw new Error(saleErr.message);
  const sale = Array.isArray(saleRows) ? saleRows[0] : null;
  if (!sale || String(sale.status ?? "") === "VOIDED") return;

  const { data: items, error: itemsErr } = await db.from("sale_items")
    .select("*")
    .eq("customer_id", ctx.customerId)
    .eq("sale_id", saleId);
  if (itemsErr) throw new Error(itemsErr.message);
  const lines = (Array.isArray(items) ? items : []).filter((i: any) =>
    typeof i.stock_store_id === "string" && i.stock_store_id !== "" &&
    Number(i.billing_quantity_milliunits ?? 0) > 0
  );
  if (lines.length === 0) return;

  const storeIds = [...new Set(lines.map((i: any) => i.stock_store_id))];
  const { data: stores, error: storeErr } = await db.from("stores")
    .select("id")
    .eq("customer_id", ctx.customerId)
    .in("id", storeIds)
    .is("deleted_at", null)
    .eq("pos_direct_deduction", true)
    .eq("auto_picklist", true);
  if (storeErr) throw new Error(storeErr.message);
  const autoStores = new Set(
    (Array.isArray(stores) ? stores : []).map((s: any) => s.id),
  );
  const picked = lines.filter((i: any) => autoStores.has(i.stock_store_id));
  if (picked.length === 0) return;

  const productIds = [...new Set(picked.map((i: any) => i.product_id))];
  const { data: products, error: prodErr } = await db.from("pos_products")
    .select("id, unit, pack_units_json")
    .eq("customer_id", ctx.customerId)
    .in("id", productIds);
  if (prodErr) throw new Error(prodErr.message);
  const productById = new Map<string, any>(
    (Array.isArray(products) ? products : []).map((p: any) => [p.id, p]),
  );

  const now = new Date().toISOString();
  const cap = (v: unknown) =>
    Math.min(
      Math.max(Math.trunc(Number(v ?? 0)) || 0, 0),
      PICKLIST_MAX_MINOR_UNITS,
    );
  const collectLater = sale.collect_later === true ||
    sale.collect_later === 1 || sale.collect_later === "1";
  const itemRows: any[] = [];
  for (const line of picked) {
    const unitFactor = line.unit_factor_milliunits == null
      ? null
      : Number(line.unit_factor_milliunits);
    // Collect-later lists only carry what the customer takes now; the rest
    // stays waiting and is sent to a warehouse later from Pickups.
    const qtyMilli = collectLater
      ? Math.max(Number(line.take_now_billing_milliunits ?? 0), 0)
      : Number(line.billing_quantity_milliunits);
    if (collectLater && qtyMilli <= 0) continue;
    const pick = pickQuantityFor(
      qtyMilli,
      unitFactor,
      productById.get(line.product_id) ?? null,
    );
    if (pick.qty <= 0 || pick.qty > PICKLIST_MAX_MINOR_UNITS) continue;
    const pickupMilli = collectLater
      ? Math.max(Math.trunc(qtyMilli * (unitFactor ?? 1000) / 1000), 1)
      : null;
    itemRows.push({
      id: `auto:${line.id}`,
      customer_id: ctx.customerId,
      picklist_id: picklistId,
      product_name: line.product_name_snapshot,
      requested_qty: pick.qty,
      taken_qty: 0,
      unit: pick.unit,
      unit_price_minor_units: cap(line.unit_price_snapshot_minor_units),
      line_total_minor_units: cap(line.line_total_minor_units),
      sale_item_id: collectLater ? line.id : null,
      pickup_milliunits: pickupMilli,
      pickup_store_id: collectLater ? line.stock_store_id : null,
      updated_at: now,
    });
  }
  if (itemRows.length === 0) return;

  const customerName = typeof sale.customer_name === "string" &&
      sale.customer_name.trim() !== ""
    ? sale.customer_name.trim()
    : "Walk-in customer";
  const { error: headErr } = await db.from("picklists").insert({
    id: picklistId,
    customer_id: ctx.customerId,
    customer_name: customerName,
    status: "PENDING",
    created_by: String(sale.cashier_id ?? ctx.userId),
    sale_id: saleId,
    created_at: sale.created_at ?? now,
    updated_at: now,
  });
  if (headErr) throw new Error(headErr.message);
  // One batch insert is one statement (all lines or none). If it fails the
  // header goes too, so no empty list is left for the warehouse.
  const { error: lineErr } = await db.from("picklist_items").insert(itemRows);
  if (lineErr) {
    await db.from("picklists").delete().eq("customer_id", ctx.customerId)
      .eq("id", picklistId);
    throw new Error(lineErr.message);
  }
}
