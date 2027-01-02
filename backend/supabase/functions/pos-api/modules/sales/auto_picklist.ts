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
 * SqfliteSaleRepository._pickQuantityFor (PK-01): a whole
 * number of billed units keeps the billed unit's label; a fraction is turned
 * into the smallest unit with the stock deduction's half-up rounding, then
 * rounded up so the picker never under-picks. `small` asks in the smallest
 * unit anyway.
 */
export function pickQuantityFor(
  billed: number,
  unitFactor: number | null,
  product: { unit: unknown; pack_units_json: unknown } | null,
  small = false,
): { qty: number; scale: number; unit: string | null } {
  const label = (raw: unknown) =>
    typeof raw === "string" && raw.trim() !== "" ? raw : null;
  const factor = unitFactor ?? 1000;
  const smallest = (base: number, unit: string | null) => {
    if (base % 1000 === 0) return { qty: base / 1000, scale: 1, unit };
    if (base > 2147483000) {
      return { qty: Math.ceil(base / 1000), scale: 1, unit };
    }
    return { qty: base, scale: 1000, unit };
  };
  if (!product) {
    return smallest(Math.floor((billed * factor + 500) / 1000), null);
  }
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
  if (!small && billed % 1000 === 0 && billedIndex !== null) {
    return { qty: billed / 1000, scale: 1, unit: labelAt(billedIndex) };
  }
  const base = Math.floor((billed * factor + 500) / 1000);
  return smallest(base, labelAt(count - 1));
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

/**
 * After an edit or a return the warehouse gives out exactly what the sale
 * still holds, the same rule as SqfliteSaleRepository._fitWarehouseListToSale.
 * Goods already given stay given. The edit itself is committed by now, so a
 * failure is logged and the edit stands.
 */
export async function fitPicklistsToSale(
  db: any,
  ctx: Ctx,
  saleId: string,
): Promise<void> {
  try {
    await fitPicklists(db, ctx, saleId);
  } catch (e) {
    console.error(
      "picklist fit failed",
      saleId,
      e instanceof Error ? e.message : String(e),
    );
  }
}

async function fitPicklists(db: any, ctx: Ctx, saleId: string) {
  const read = async (query: any): Promise<any[]> => {
    const { data, error } = await query;
    if (error) throw new Error(error.message);
    return Array.isArray(data) ? data : [];
  };
  const mine = (table: string, columns: string) =>
    db.from(table).select(columns).eq("customer_id", ctx.customerId);
  const [sale] = await read(
    mine("sales", "id, collect_later").eq("id", saleId).limit(1),
  );
  // A collect-later sale keeps its goods in ቀሪ እቃ and guards them there.
  if (
    !sale || sale.collect_later === true || Number(sale.collect_later) === 1
  ) {
    return;
  }
  const lists = await read(
    mine("picklists", "id, status").eq("sale_id", saleId)
      .is("deleted_at", null),
  );
  if (lists.length === 0) return;
  const statusOf = new Map(lists.map((l) => [l.id, l.status]));
  const rows = await read(
    mine("picklist_items", "*").in("picklist_id", [...statusOf.keys()])
      .is("deleted_at", null),
  );
  const items = await read(mine("sale_items", "*").eq("sale_id", saleId));
  const products = new Map(
    (await read(
      mine("pos_products", "id, unit, pack_units_json")
        .in("id", [...new Set(items.map((i) => i.product_id))]),
    )).map((p) => [p.id, p]),
  );
  // A list made here carries the sale line only in its own id.
  const lineOf = (r: any) => r.sale_item_id ?? r.id.replace(/^auto:/, "");
  const byLine = new Map(items.map((i) => [i.id, i]));
  const now = new Date().toISOString();
  const touched = new Set<string>();
  const missing = new Map<string, Missing>();
  for (const lineId of new Set([...rows.map(lineOf), ...byLine.keys()])) {
    const item = byLine.get(lineId);
    const onLists = rows.filter((r) => lineOf(r) === lineId);
    const billed = Number(item?.billing_quantity_milliunits ?? 0);
    const ask = (small: boolean, quantity = billed) =>
      pickQuantityFor(
        quantity,
        item.unit_factor_milliunits == null
          ? null
          : Number(item.unit_factor_milliunits),
        products.get(item.product_id) ?? null,
        small,
      );
    const givenIn = onLists.filter((r) => r.taken_qty > 0)
      .map((r) => r.unit || null);
    let pick = item ? ask(false) : { qty: 0, scale: 1, unit: null };
    // Part of it was given in the smallest unit: go on in that one.
    if (item && givenIn.some((u) => u !== pick.unit)) pick = ask(true);
    if (onLists.length === 0) {
      missing.set(lineId, { billing_quantity_milliunits: billed });
      continue;
    }
    // Whole cartons were given and now a part of one is asked too.
    let factor = 1000;
    if (item && givenIn.some((u) => u !== pick.unit)) {
      const whole = ask(false, 1000).unit;
      // Given in a unit the sale does not know: the picker decides.
      if (givenIn.some((u) => u !== whole && u !== pick.unit)) continue;
      factor = Number(item.unit_factor_milliunits ?? 1000);
    }
    const otherGiven = (r: any) =>
      item && r.taken_qty > 0 && (r.unit || null) !== pick.unit;
    const given = onLists.reduce((sum, r) => {
      const milli = Number(r.taken_qty) * (1000 / Number(r.qty_scale ?? 1));
      return sum +
        (otherGiven(r) ? Math.floor(milli * factor / 1000) : milli);
    }, 0);
    const asked = pick.qty * (1000 / pick.scale);
    let left = Math.max(asked - given, 0);
    const opens = onLists.filter((r) =>
      statusOf.get(r.picklist_id) !== "COMPLETED"
    );
    const open = opens.find((r) => !otherGiven(r)) ?? opens[0];
    const keepsUnit = open && otherGiven(open);
    if (left > 0 && (!open || keepsUnit)) {
      // The part the lists before have not covered, in the unit of `pick`.
      missing.set(lineId, {
        billing_quantity_milliunits: left,
        ...(asked === billed ? {} : { unit_factor_milliunits: 1000 }),
      });
      left = 0;
    }
    if (!open) continue;
    const oldScale = Number(open.qty_scale ?? 1);
    const takenMilli = Number(open.taken_qty) * (1000 / oldScale);
    const requestedMilli = takenMilli + left;
    const scale = oldScale === 1000 || requestedMilli % 1000 !== 0 ? 1000 : 1;
    const requested = requestedMilli / (1000 / scale);
    if (
      requested === Number(open.requested_qty) && scale === oldScale &&
      (!item || keepsUnit || (open.unit || null) === pick.unit)
    ) continue;
    touched.add(open.picklist_id);
    const { error } = await db.from("picklist_items").update(
      requested === 0 ? { deleted_at: now, updated_at: now } : {
        requested_qty: requested,
        taken_qty: takenMilli / (1000 / scale),
        qty_scale: scale,
        ...(item
          ? {
            unit: keepsUnit ? open.unit : pick.unit,
            unit_price_minor_units: cap(item.unit_price_snapshot_minor_units),
            line_total_minor_units: cap(item.line_total_minor_units),
          }
          : {}),
        updated_at: now,
      },
    ).eq("customer_id", ctx.customerId).eq("id", open.id);
    if (error) throw new Error(error.message);
  }
  for (const listId of touched) {
    const left = await read(
      mine("picklist_items", "requested_qty, taken_qty")
        .eq("picklist_id", listId).is("deleted_at", null),
    );
    const { error } = await db.from("picklists").update({
      updated_at: now,
      ...(left.length === 0 ? { deleted_at: now } : {
        status: left.every((i) => i.taken_qty >= i.requested_qty)
          ? "COMPLETED"
          : left.some((i) => i.taken_qty > 0)
          ? "PARTIAL"
          : "PENDING",
      }),
    }).eq("customer_id", ctx.customerId).eq("id", listId);
    if (error) throw new Error(error.message);
  }
  if (missing.size > 0) {
    await createAutoPicklist(db, ctx, saleId, {
      key: `edit:${crypto.randomUUID()}`,
      lines: missing,
    });
  }
}

const cap = (v: unknown) =>
  Math.min(
    Math.max(Math.trunc(Number(v ?? 0)) || 0, 0),
    PICKLIST_MAX_MINOR_UNITS,
  );

type Missing = {
  billing_quantity_milliunits: number;
  unit_factor_milliunits?: number;
};

/** `extra` = only these sale lines with these quantities, on a second list. */
async function createAutoPicklist(
  db: any,
  ctx: Ctx,
  saleId: string,
  extra?: { key: string; lines: Map<string, Missing> },
) {
  if (!saleId) return;
  const key = extra?.key ?? "auto";
  const picklistId = `${key}:${saleId}`;
  if (!extra) {
    const { data: existing, error: existErr } = await db.from("picklists")
      .select("id")
      .eq("customer_id", ctx.customerId)
      .eq("sale_id", saleId)
      .limit(1);
    if (existErr) throw new Error(existErr.message);
    if (Array.isArray(existing) && existing.length > 0) return;
  }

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
  const lines = (Array.isArray(items) ? items : []).map((i: any) =>
    !extra
      ? i
      : extra.lines.has(i.id)
      ? { ...i, ...extra.lines.get(i.id) }
      : { ...i, billing_quantity_milliunits: 0 }
  ).filter((i: any) =>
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
      id: `${key}:${line.id}`,
      customer_id: ctx.customerId,
      picklist_id: picklistId,
      product_name: line.product_name_snapshot,
      requested_qty: pick.qty,
      qty_scale: pick.scale,
      taken_qty: 0,
      unit: pick.unit,
      unit_price_minor_units: cap(line.unit_price_snapshot_minor_units),
      line_total_minor_units: cap(line.line_total_minor_units),
      sale_item_id: collectLater || extra ? line.id : null,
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
    created_at: extra ? now : sale.created_at ?? now,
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
