import type { Ctx } from "../../shared/types.ts";
import { json, str } from "../../shared/helpers.ts";
import { chainFactor } from "../sales/auto_picklist.ts";

// Web procurement (owner decision 2026-12-13: the browser build does what a
// native till does). Suppliers and purchase orders go through the
// pos_web_* functions (migration 20270112), which hold the native
// repository rules in one transaction. Receipts and direct purchases build
// the same aggregate a native till pushes and call pos_apply_purchase_receipt
// / pos_apply_direct_purchase, the functions sync uses, so stock moves
// through the one server ledger writer. Messages mirror the native code.

const MAX_PAGE = 500;

function failure(message: string): Response {
  const m = String(message || "").trim();
  if (
    /not found|already exists|cannot|only draft|archived|no longer|exceeds|does not|identity_conflict|dependency_missing|requires an override|not permitted/i
      .test(m)
  ) {
    return json({ ok: false, error: m }, 409);
  }
  return json({ ok: false, error: m || "Request rejected." }, 400);
}

function page(body: any, fallback = 200): { limit: number; offset: number } {
  const limit = Math.min(Math.max(Number(body.limit) || fallback, 1), MAX_PAGE);
  const offset = Math.max(Number(body.offset) || 0, 0);
  return { limit, offset };
}

function drop(row: any, ...keys: string[]): any {
  const out = { ...(row ?? {}) };
  delete out.customer_id;
  for (const k of keys) delete out[k];
  return out;
}

/// cost_mm = round_half_up(unit_cost_minor * 1_000_000 / factor_milli),
/// BigInt internally — the same conversion as pos_core CostMath
/// .costMmFromBilled and SQL pos_cost_new_average's callers.
function costMmFromBilled(unitCostMinor: number, factorMilli: number): number {
  const n = BigInt(Math.trunc(unitCostMinor)) * 1000000n;
  const d = BigInt(Math.trunc(factorMilli));
  const num = n * 2n + d;
  const den = d * 2n;
  let q = num / den;
  if (num % den !== 0n && num < 0n) q -= 1n;
  return Number(q);
}

function parsePack(raw: unknown): { unit: string; factor: number }[] {
  if (typeof raw !== "string" || raw.trim() === "") return [];
  try {
    const decoded = JSON.parse(raw);
    if (!Array.isArray(decoded)) return [];
    return decoded.flatMap((e: any) => {
      const unit = typeof e?.unit === "string" ? e.unit.trim() : "";
      const factor = Number(e?.factor_milliunits);
      return unit && Number.isInteger(factor) && factor >= 1
        ? [{ unit, factor }]
        : [];
    });
  } catch {
    return [];
  }
}

// ------------------------------------------------------------ suppliers --

export async function listSuppliers(db: any, ctx: Ctx, body: any) {
  let q = db.from("suppliers").select("*").eq("customer_id", ctx.customerId);
  if (body.include_archived === false) q = q.is("archived_at", null);
  const query = str(body.query).replace(/[%_,()]/g, " ").trim();
  if (query) {
    q = q.or(
      `name.ilike.%${query}%,phone.ilike.%${query}%,contact_person.ilike.%${query}%`,
    );
  }
  const { data, error } = await q.order("name", { ascending: true });
  if (error) throw new Error(error.message);
  const rows = (data ?? []).map((r: any) => drop(r, "received_at"));
  rows.sort((a: any, b: any) =>
    String(a.name).toLowerCase().localeCompare(String(b.name).toLowerCase())
  );
  return json({ ok: true, suppliers: rows });
}

async function loadSupplier(db: any, ctx: Ctx, id: string) {
  const { data, error } = await db.from("suppliers").select("*")
    .eq("customer_id", ctx.customerId).eq("id", id).limit(1);
  if (error) throw new Error(error.message);
  const row = Array.isArray(data) && data.length ? data[0] : null;
  return row ? drop(row, "received_at") : null;
}

export async function getSupplier(db: any, ctx: Ctx, body: any) {
  const row = await loadSupplier(db, ctx, str(body.id));
  if (!row) return json({ ok: false, error: "Supplier not found." }, 404);
  return json({ ok: true, supplier: row });
}

export async function saveSupplier(db: any, ctx: Ctx, body: any) {
  const create = !str(body.id);
  const id = str(body.id) || crypto.randomUUID();
  const fields: Record<string, unknown> = {};
  for (
    const k of ["name", "contact_person", "phone", "email", "address", "notes"]
  ) {
    if (k in (body.supplier ?? {})) fields[k] = body.supplier[k];
  }
  if (create && !str(fields.name)) {
    return json({ ok: false, error: "Supplier name is required." }, 400);
  }
  const { error } = await db.rpc("pos_web_save_supplier", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_id: id,
    p_fields: fields,
    p_create: create,
  });
  if (error) return failure(error.message);
  return json({ ok: true, supplier: await loadSupplier(db, ctx, id) });
}

export async function setSupplierArchived(db: any, ctx: Ctx, body: any) {
  const { error } = await db.rpc("pos_web_set_supplier_archived", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_id: str(body.id),
    p_archived: body.archived === true,
  });
  if (error) return failure(error.message);
  return json({ ok: true });
}

// ------------------------------------------------------ purchase orders --

async function hydrateOrders(db: any, ctx: Ctx, orders: any[]) {
  if (orders.length === 0) return [];
  const ids = orders.map((o) => o.id);
  const { data, error } = await db.from("purchase_order_lines").select("*")
    .eq("customer_id", ctx.customerId).in("order_id", ids)
    .order("line_no", { ascending: true });
  if (error) throw new Error(error.message);
  const byOrder = new Map<string, any[]>();
  for (const l of data ?? []) {
    const list = byOrder.get(l.order_id) ?? [];
    list.push(drop(l, "received_at"));
    byOrder.set(l.order_id, list);
  }
  for (const list of byOrder.values()) {
    list.sort((a, b) => Number(a.line_no) - Number(b.line_no));
  }
  return orders.map((o) => ({
    ...drop(o, "received_at"),
    lines: byOrder.get(o.id) ?? [],
  }));
}

async function loadOrder(db: any, ctx: Ctx, id: string) {
  const { data, error } = await db.from("purchase_orders").select("*")
    .eq("customer_id", ctx.customerId).eq("id", id).limit(1);
  if (error) throw new Error(error.message);
  const rows = Array.isArray(data) ? data : [];
  return rows.length ? (await hydrateOrders(db, ctx, rows))[0] : null;
}

export async function listPurchaseOrders(db: any, ctx: Ctx, body: any) {
  const { limit, offset } = page(body);
  let q = db.from("purchase_orders").select("*")
    .eq("customer_id", ctx.customerId);
  if (str(body.supplier_id)) q = q.eq("supplier_id", str(body.supplier_id));
  if (str(body.status)) q = q.eq("status", str(body.status));
  const { data, error } = await q.order("created_at", { ascending: false });
  if (error) throw new Error(error.message);
  // Same order as the native list: newest submitted/created first.
  const rows = [...(data ?? [])].sort((a: any, b: any) => {
    const ka = String(a.submitted_at ?? a.created_at);
    const kb = String(b.submitted_at ?? b.created_at);
    return ka < kb ? 1 : ka > kb ? -1 : String(a.id).localeCompare(b.id);
  }).slice(offset, offset + limit);
  return json({ ok: true, orders: await hydrateOrders(db, ctx, rows) });
}

export async function getPurchaseOrder(db: any, ctx: Ctx, body: any) {
  const order = await loadOrder(db, ctx, str(body.id));
  if (!order) {
    return json({ ok: false, error: "Purchase order not found." }, 404);
  }
  return json({ ok: true, order });
}

export async function savePurchaseOrder(db: any, ctx: Ctx, body: any) {
  const create = !str(body.id);
  const id = str(body.id) || crypto.randomUUID();
  const fields: Record<string, unknown> = {};
  for (const k of ["supplier_id", "store_id", "notes"]) {
    if (k in body && body[k] != null) fields[k] = body[k];
  }
  const lines = Array.isArray(body.lines) ? body.lines : null;
  if (create && (!lines || lines.length === 0)) {
    return json({
      ok: false,
      error: "A purchase order needs at least one line.",
    }, 400);
  }
  const { error } = await db.rpc("pos_web_save_purchase_order", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_id: id,
    p_fields: fields,
    p_lines: lines,
    p_create: create,
  });
  if (error) return failure(error.message);
  return json({ ok: true, order: await loadOrder(db, ctx, id) });
}

async function transition(
  db: any,
  ctx: Ctx,
  body: any,
  action: "SUBMIT" | "CANCEL",
) {
  const id = str(body.id);
  const { error } = await db.rpc("pos_web_transition_purchase_order", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_id: id,
    p_action: action,
    p_reason: str(body.reason) || null,
  });
  if (error) return failure(error.message);
  return json({ ok: true, order: await loadOrder(db, ctx, id) });
}

export const submitPurchaseOrder = (db: any, ctx: Ctx, body: any) =>
  transition(db, ctx, body, "SUBMIT");
export const cancelPurchaseOrder = (db: any, ctx: Ctx, body: any) =>
  transition(db, ctx, body, "CANCEL");

// ------------------------------------------------------------- receipts --

/// Same idempotency key as SqflitePurchaseReceiptRepository._deriveReceiptId
/// (FNV-1a 64 over order id + lines), so posting identical lines twice
/// without an explicit id returns the first receipt.
export function deriveReceiptId(
  orderId: string,
  lines: { order_line_id: string; quantity_milliunits: number }[],
): string {
  let text = orderId;
  for (const l of lines) text += `|${l.order_line_id}:${l.quantity_milliunits}`;
  let hash = 0xcbf29ce484222325n;
  const mask = 0xffffffffffffffffn;
  for (let i = 0; i < text.length; i++) {
    hash ^= BigInt(text.charCodeAt(i));
    hash = (hash * 0x100000001b3n) & mask;
  }
  return `rcpt-${hash.toString(16)}`;
}

async function hydrateReceipts(db: any, ctx: Ctx, receipts: any[]) {
  if (receipts.length === 0) return [];
  const { data, error } = await db.from("purchase_receipt_lines").select("*")
    .eq("customer_id", ctx.customerId)
    .in("receipt_id", receipts.map((r) => r.id));
  if (error) throw new Error(error.message);
  const byReceipt = new Map<string, any[]>();
  for (const l of data ?? []) {
    const list = byReceipt.get(l.receipt_id) ?? [];
    list.push(drop(l, "received_at"));
    byReceipt.set(l.receipt_id, list);
  }
  // purchase_receipts.received_at is the business time; the sync cursor is
  // received_at_seq.
  return receipts.map((r) => ({
    ...drop(r, "received_at_seq"),
    lines: byReceipt.get(r.id) ?? [],
  }));
}

async function loadReceipt(db: any, ctx: Ctx, id: string) {
  const { data, error } = await db.from("purchase_receipts").select("*")
    .eq("customer_id", ctx.customerId).eq("id", id).limit(1);
  if (error) throw new Error(error.message);
  const rows = Array.isArray(data) ? data : [];
  return rows.length ? (await hydrateReceipts(db, ctx, rows))[0] : null;
}

export async function postPurchaseReceipt(db: any, ctx: Ctx, body: any) {
  const orderId = str(body.order_id);
  const storeId = str(body.store_id);
  const input = Array.isArray(body.lines) ? body.lines : [];
  if (!orderId || !storeId) {
    return json({ ok: false, error: "Order and store are required." }, 400);
  }
  if (input.length === 0) {
    return json(
      { ok: false, error: "A receipt needs at least one line." },
      400,
    );
  }
  const lines = input.map((l: any) => ({
    order_line_id: str(l?.order_line_id),
    quantity_milliunits: Number(l?.quantity_milliunits),
  }));
  const seen = new Set<string>();
  for (const l of lines) {
    if (
      !Number.isSafeInteger(l.quantity_milliunits) ||
      l.quantity_milliunits <= 0
    ) {
      return json({
        ok: false,
        error: "Receipt quantities must be positive.",
      }, 400);
    }
    if (seen.has(l.order_line_id)) {
      return json({
        ok: false,
        error: "Duplicate order line in receipt.",
      }, 400);
    }
    seen.add(l.order_line_id);
  }
  const receiptId = str(body.receipt_id) || deriveReceiptId(orderId, lines);
  const existing = await loadReceipt(db, ctx, receiptId);
  if (existing) {
    if (existing.order_id !== orderId) {
      return json({
        ok: false,
        error: "Receipt id belongs to a different order.",
      }, 409);
    }
    return json({ ok: true, receipt: existing });
  }

  const order = await loadOrder(db, ctx, orderId);
  if (!order) {
    return json({ ok: false, error: "Purchase order not found." }, 409);
  }
  if (order.status === "DRAFT" || order.status === "CANCELLED") {
    return json({
      ok: false,
      error: "This order cannot receive stock.",
    }, 409);
  }
  if (order.status === "FULLY_RECEIVED") {
    return json({
      ok: false,
      error: "This order is already fully received.",
    }, 409);
  }
  const override = str(body.destination_override_reason);
  if (storeId !== order.store_id && !override) {
    return json({
      ok: false,
      error: "Receiving into a different store requires an override reason.",
    }, 409);
  }
  const byId = new Map<string, any>(order.lines.map((l: any) => [l.id, l]));
  for (const l of lines) {
    if (!byId.has(l.order_line_id)) {
      return json({
        ok: false,
        error: "Order line does not belong to this order.",
      }, 409);
    }
  }
  // Order quantities are in each product's biggest unit; stock is stored in
  // smallest-unit milliunits, converted through the pack chain.
  const productIds = [
    ...new Set(lines.map((l: any) => byId.get(l.order_line_id).product_id)),
  ];
  const { data: products, error: prodErr } = await db.from("pos_products")
    .select("id, pack_units_json").eq("customer_id", ctx.customerId)
    .in("id", productIds);
  if (prodErr) throw new Error(prodErr.message);
  const totalFactor = new Map<string, number>(
    (products ?? []).map((p: any) => [
      p.id,
      chainFactor(0, parsePack(p.pack_units_json)),
    ]),
  );

  const now = new Date().toISOString();
  const opId = `rcpt-${receiptId}`;
  const receiptLines = lines.map((l: any) => {
    const ol = byId.get(l.order_line_id);
    return {
      id: crypto.randomUUID(),
      receipt_id: receiptId,
      order_line_id: ol.id,
      product_id: ol.product_id,
      quantity_milliunits: l.quantity_milliunits,
      unit_cost_minor_units: Number(ol.unit_cost_minor_units),
    };
  });
  const movements = receiptLines.map((l: any, seq: number) => {
    const factor = totalFactor.get(l.product_id) ?? 1000;
    const stockQty = Math.floor(
      (l.quantity_milliunits * factor + 500) / 1000,
    );
    return {
      id: `${opId}:mv:${seq}`,
      operation_id: opId,
      kind: "PURCHASE_RECEIPT",
      store_id: storeId,
      product_id: l.product_id,
      quantity_milliunits: stockQty,
      // Receipt lines bill the biggest unit, so the movement's per-
      // smallest-unit cost feeds pos_apply_stock_operation's average.
      unit_cost_mm: costMmFromBilled(l.unit_cost_minor_units, factor),
      occurred_at: now,
      created_at: now,
    };
  });
  const { error } = await db.rpc("pos_apply_purchase_receipt", {
    p_customer: ctx.customerId,
    p_entity_id: receiptId,
    p_actor_id: ctx.userId,
    p_payload: {
      purchase_receipt: {
        id: receiptId,
        order_id: orderId,
        store_id: storeId,
        destination_override_reason: storeId !== order.store_id
          ? override
          : null,
        notes: str(body.notes) || null,
        received_by: ctx.userId,
        received_at: now,
        created_at: now,
      },
      purchase_receipt_lines: receiptLines,
      stock_operation: {
        id: opId,
        kind: "PURCHASE_RECEIPT",
        status: "POSTED",
        store_id: storeId,
        to_store_id: null,
        notes: `receipt ${receiptId} for order ${orderId}`,
        created_by: ctx.userId,
        created_at: now,
        posted_at: now,
      },
      stock_movements: movements,
    },
  });
  if (error) return failure(error.message);
  return json({ ok: true, receipt: await loadReceipt(db, ctx, receiptId) });
}

export async function listPurchaseReceipts(db: any, ctx: Ctx, body: any) {
  const { limit, offset } = page(body);
  let q = db.from("purchase_receipts").select("*")
    .eq("customer_id", ctx.customerId);
  if (str(body.id)) q = q.eq("id", str(body.id));
  if (str(body.order_id)) q = q.eq("order_id", str(body.order_id));
  if (str(body.store_id)) q = q.eq("store_id", str(body.store_id));
  const { data, error } = await q
    .order("received_at", { ascending: false })
    .range(offset, offset + limit - 1);
  if (error) throw new Error(error.message);
  return json({
    ok: true,
    receipts: await hydrateReceipts(db, ctx, data ?? []),
  });
}

// ----------------------------------------------------- direct purchases --

async function hydratePurchases(db: any, ctx: Ctx, purchases: any[]) {
  if (purchases.length === 0) return [];
  const { data, error } = await db.from("direct_purchase_lines").select("*")
    .eq("customer_id", ctx.customerId)
    .in("purchase_id", purchases.map((p) => p.id))
    .order("line_no", { ascending: true });
  if (error) throw new Error(error.message);
  const byPurchase = new Map<string, any[]>();
  for (const l of data ?? []) {
    const list = byPurchase.get(l.purchase_id) ?? [];
    list.push(drop(l, "received_at"));
    byPurchase.set(l.purchase_id, list);
  }
  for (const list of byPurchase.values()) {
    list.sort((a, b) => Number(a.line_no) - Number(b.line_no));
  }
  const actors = ["purchased_by", "void_requested_by", "void_decided_by"];
  const { data: users, error: userErr } = await db.from("pos_users")
    .select("id, username").eq("customer_id", ctx.customerId)
    .in(
      "id",
      [
        ...new Set(purchases.flatMap((p) => actors.map((a) => p[a]))),
      ].filter(Boolean),
    );
  if (userErr) throw new Error(userErr.message);
  const names = new Map<string, string>(
    (users ?? []).map((u: any) => [u.id, u.username]),
  );
  return purchases.map((p) => ({
    ...drop(p, "received_at"),
    ...Object.fromEntries(
      actors.map((a) => [`${a}_name`, names.get(p[a]) ?? null]),
    ),
    lines: byPurchase.get(p.id) ?? [],
  }));
}

async function loadPurchase(db: any, ctx: Ctx, id: string) {
  const { data, error } = await db.from("direct_purchases").select("*")
    .eq("customer_id", ctx.customerId).eq("id", id).limit(1);
  if (error) throw new Error(error.message);
  const rows = Array.isArray(data) ? data : [];
  return rows.length ? (await hydratePurchases(db, ctx, rows))[0] : null;
}

export async function createDirectPurchase(db: any, ctx: Ctx, body: any) {
  const storeId = str(body.store_id);
  const method = str(body.payment_method).toUpperCase();
  const input = Array.isArray(body.lines) ? body.lines : [];
  if (!storeId) return json({ ok: false, error: "Store is required." }, 400);
  if (input.length === 0) {
    return json({
      ok: false,
      error: "A purchase needs at least one line.",
    }, 400);
  }
  if (!["CASH", "BANK", "LOAN"].includes(method)) {
    return json({ ok: false, error: "Unknown payment method." }, 400);
  }
  const purchaseId = str(body.purchase_id) || crypto.randomUUID();
  const existing = await loadPurchase(db, ctx, purchaseId);
  if (existing) {
    // A retry of a purchase that already posted (lost response) returns the
    // stored purchase; it never posts stock twice.
    return json({ ok: true, purchase: existing });
  }
  const productIds = [...new Set(input.map((l: any) => str(l?.product_id)))];
  const { data: products, error: prodErr } = await db.from("pos_products")
    .select("id, name, unit, pack_units_json, is_active")
    .eq("customer_id", ctx.customerId).in("id", productIds);
  if (prodErr) throw new Error(prodErr.message);
  const productById = new Map<string, any>(
    (products ?? []).map((p: any) => [p.id, p]),
  );
  const now = new Date().toISOString();
  const opId = `dp-${purchaseId}`;
  const lines: any[] = [];
  const movements: any[] = [];
  for (let i = 0; i < input.length; i++) {
    const raw = input[i] ?? {};
    const qty = Number(raw.quantity_milliunits);
    const cost = Number(raw.unit_cost_minor_units);
    if (!Number.isSafeInteger(qty) || qty <= 0) {
      return json({
        ok: false,
        error: "Purchase quantities must be positive.",
      }, 400);
    }
    if (!Number.isSafeInteger(cost) || cost < 0) {
      return json({
        ok: false,
        error: "Purchase prices cannot be negative.",
      }, 400);
    }
    const product = productById.get(str(raw.product_id));
    if (!product || Number(product.is_active ?? 1) !== 1) {
      return json({
        ok: false,
        error: `Product not found or inactive: ${str(raw.product_id)}`,
      }, 409);
    }
    // Billed unit: the biggest unit unless a chain factor is named, the same
    // resolution as the native _resolveBilledUnit.
    const packs = parsePack(product.pack_units_json);
    let factor = chainFactor(0, packs);
    let unit = String(product.unit ?? "");
    if (raw.unit_factor_milliunits != null) {
      const wanted = Number(raw.unit_factor_milliunits);
      let found = false;
      for (let k = packs.length; k >= 0; k--) {
        if (chainFactor(k, packs) === wanted) {
          factor = wanted;
          unit = k === 0 ? String(product.unit ?? "") : packs[k - 1].unit;
          found = true;
          break;
        }
      }
      if (!found) {
        return json({
          ok: false,
          error: `Unknown unit for product: ${product.id}`,
        }, 409);
      }
    }
    lines.push({
      id: crypto.randomUUID(),
      purchase_id: purchaseId,
      line_no: i + 1,
      product_id: product.id,
      product_name: product.name,
      unit,
      quantity_milliunits: qty,
      unit_cost_minor_units: cost,
      unit_factor_milliunits: factor,
    });
    movements.push({
      id: `${opId}:mv:${i}`,
      operation_id: opId,
      kind: "PURCHASE_RECEIPT",
      store_id: storeId,
      product_id: product.id,
      quantity_milliunits: Math.floor((qty * factor + 500) / 1000),
      // Per-smallest-unit cost of THIS billed unit — feeds the server's
      // weighted average in pos_apply_stock_operation.
      unit_cost_mm: costMmFromBilled(cost, factor),
      occurred_at: now,
      created_at: now,
    });
  }
  const { error } = await db.rpc("pos_apply_direct_purchase", {
    p_customer: ctx.customerId,
    p_entity_id: purchaseId,
    p_actor_id: ctx.userId,
    p_payload: {
      direct_purchase: {
        id: purchaseId,
        store_id: storeId,
        payment_method: method,
        notes: str(body.notes) || null,
        status: "POSTED",
        purchased_by: ctx.userId,
        purchased_at: now,
        created_at: now,
      },
      direct_purchase_lines: lines,
      stock_operation: {
        id: opId,
        kind: "PURCHASE_RECEIPT",
        status: "POSTED",
        store_id: storeId,
        to_store_id: null,
        notes: `direct purchase ${purchaseId}`,
        created_by: ctx.userId,
        created_at: now,
        posted_at: now,
      },
      stock_movements: movements,
    },
  });
  if (error) return failure(error.message);
  return json({ ok: true, purchase: await loadPurchase(db, ctx, purchaseId) });
}

export async function listDirectPurchases(db: any, ctx: Ctx, body: any) {
  const { limit, offset } = page(body);
  let q = db.from("direct_purchases").select("*")
    .eq("customer_id", ctx.customerId);
  if (str(body.store_id)) q = q.eq("store_id", str(body.store_id));
  if (body.void_pending === true) {
    q = q.eq("status", "POSTED").eq("void_status", "PENDING");
  }
  const { data, error } = await q
    .order("purchased_at", { ascending: false })
    .order("id", { ascending: true })
    .range(offset, offset + limit - 1);
  if (error) throw new Error(error.message);
  return json({
    ok: true,
    purchases: await hydratePurchases(db, ctx, data ?? []),
  });
}

export async function getDirectPurchase(db: any, ctx: Ctx, body: any) {
  const purchase = await loadPurchase(db, ctx, str(body.id));
  return json({ ok: true, purchase });
}

// ---------------------------------------------------- last purchase cost --

/// Newest purchase cost per smallest unit for one product, across direct
/// purchases and posted receipts. The SQL function
/// `pos_last_purchase_cost_mm` owns the ordering, the direct-purchase tie
/// rule and the CostMath-identical NUMERIC conversion; the tenant comes
/// from the verified session, never the request body.
export async function lastPurchaseCost(db: any, ctx: Ctx, body: any) {
  const productId = str(body.product_id);
  if (!productId) {
    return json({ ok: false, error: "product_id is required." }, 400);
  }
  const { data, error } = await db.rpc("pos_last_purchase_cost_mm", {
    p_customer: ctx.customerId,
    p_product_id: productId,
  });
  if (error) throw new Error(error.message);
  const costMm = typeof data === "number"
    ? data
    : data == null
    ? null
    : Number(data);
  return json({ ok: true, cost_mm: costMm });
}

// --------------------------------------------------------- purchase edit --

// Round 4 G1: correct a mis-entered purchase. The whole request body IS the
// device-computed payload (revision id generated on the device, the new
// lines with their new ids, the target store, the revision the device
// computed) and public.pos_purchase_edit_core owns every check and write —
// stale-edit guard, idempotent replay, stock deltas, average cost, line
// replacement, the workers' pay adjustment and the audit row. This handler
// only forwards the verified tenant and actor.
export async function editPurchase(db: any, ctx: Ctx, body: any) {
  const payload = body != null && typeof body === "object" ? body : {};
  if (!str(payload.revision_id) || !str(payload.purchase_id)) {
    return json({ ok: false, error: "Incomplete purchase edit." }, 400);
  }
  const { data, error } = await db.rpc("pos_purchase_edit_core", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_payload: payload,
  });
  if (error) return failure(error.message);
  const res = typeof data === "string" ? JSON.parse(data) : (data ?? {});
  return json({
    ok: true,
    revision_id: res.revision_id ?? null,
    replay: res.replay === true,
  });
}

// --------------------------------------------------------- purchase void --

// Round 6 M13. The SQL functions own every check, the stock, the average
// cost and the workers' pay; the owner comes from the verified session.
async function voidCheck(db: any, ctx: Ctx, purchaseId: string) {
  const { data, error } = await db.rpc("pos_purchase_void_check", {
    p_customer: ctx.customerId,
    p_purchase_id: purchaseId,
  });
  if (error) return { error: error.message as string };
  const lines = (data?.lines ?? []).map((l: any) => drop(l, "bought_value"));
  return { check: { lines, takers: data?.takers ?? [] } };
}

export async function purchaseVoidCheck(db: any, ctx: Ctx, body: any) {
  const res = await voidCheck(db, ctx, str(body.purchase_id));
  return res.error ? failure(res.error) : json({ ok: true, check: res.check });
}

export async function requestPurchaseVoid(db: any, ctx: Ctx, body: any) {
  const purchase = await loadPurchase(db, ctx, str(body.purchase_id));
  if (!purchase) return json({ ok: false, error: "Purchase not found." }, 409);
  const requestId = str(body.request_id);
  if (!requestId) {
    return json({ ok: false, error: "request_id is required." }, 400);
  }
  if (purchase.void_request_id === requestId) return json({ ok: true });
  if (purchase.status === "VOIDED") {
    return json({ ok: false, error: "This purchase is already voided." }, 409);
  }
  if (purchase.void_status === "PENDING") {
    return json({
      ok: false,
      error: "A void is already waiting for this purchase.",
    }, 409);
  }
  const res = await voidCheck(db, ctx, purchase.id);
  if (res.error) return failure(res.error);
  const short = res.check!.lines.find((l: any) =>
    Number(l.on_hand_milliunits) < Number(l.bought_milliunits)
  );
  if (short) {
    return json({
      ok: false,
      error:
        `This purchase can't be voided. Some of its ${short.product_name} is already sold.`,
    }, 409);
  }
  const { error } = await db.rpc("pos_purchase_void_request", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_request_id: requestId,
    p_purchase_id: purchase.id,
    p_reason: str(body.reason),
    p_requested_at: new Date().toISOString(),
  });
  return error ? failure(error.message) : json({ ok: true });
}

function editCount(body: any): number | null {
  return Number.isSafeInteger(body.expected_edit_count)
    ? body.expected_edit_count
    : null;
}

export async function voidPurchase(db: any, ctx: Ctx, body: any) {
  const { data, error } = await db.rpc("pos_purchase_void_core", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_purchase_id: str(body.purchase_id),
    p_reason: str(body.reason),
    p_expected_edit_count: editCount(body),
  });
  if (error) return failure(error.message);
  return json({ ok: true, replay: data?.replay === true });
}

// A till voided without a connection and the shop decided otherwise: the next
// pull brings that till the sale or purchase as it is here.
export async function sendAgain(db: any, ctx: Ctx, body: any) {
  const { error } = await db.rpc("pos_void_send_again", {
    p_customer: ctx.customerId,
    p_id: str(body.id),
  });
  if (error) return failure(error.message);
  return json({ ok: true });
}

async function decideVoid(db: any, ctx: Ctx, body: any, approve: boolean) {
  const { data, error } = await db.rpc("pos_purchase_void_decide", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_request_id: str(body.request_id),
    p_approve: approve,
    p_expected_edit_count: editCount(body),
  });
  if (error) return failure(error.message);
  return json({ ok: true, replay: data?.replay === true });
}

export const approvePurchaseVoid = (db: any, ctx: Ctx, body: any) =>
  decideVoid(db, ctx, body, true);
export const rejectPurchaseVoid = (db: any, ctx: Ctx, body: any) =>
  decideVoid(db, ctx, body, false);

// Round 4 G1 "Changes" tab: the purchase-edit revisions of one purchase,
// oldest first. Read-only display rows — a plain scoped select, no money
// or quantity math here.
export async function listPurchaseRevisions(db: any, ctx: Ctx, body: any) {
  const purchaseId = str(body.purchase_id);
  if (!purchaseId) {
    return json({ ok: false, error: "purchase_id is required." }, 400);
  }
  const { data, error } = await db.from("purchase_revisions")
    .select(
      "id, purchase_id, revision_no, old_lines_json, new_lines_json, " +
        "old_store_id, new_store_id, edited_by, created_at",
    )
    .eq("customer_id", ctx.customerId)
    .eq("purchase_id", purchaseId)
    .order("revision_no", { ascending: true });
  if (error) throw new Error(error.message);
  return json({ ok: true, revisions: data ?? [] });
}
