import type { Ctx } from "../../shared/types.ts";
import { json, rpcFailure, str } from "../../shared/helpers.ts";

// F1 Task 4.2 (round 2): every pickup action is a thin RPC call. The money,
// quantity, stock and debt math lives in the SECURITY DEFINER functions in
// migration 20270116000000_collect_later.sql — one transaction per call,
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

export async function listWaitingPickups(db: any, ctx: Ctx, body: any) {
  const { data, error } = await db.rpc("pos_list_waiting_pickups", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_search: str(body?.search) || null,
  });
  if (error) return rpcFailure(error.message);
  const res = rpcJson(data);
  return json({ ok: true, orders: res.orders ?? [] });
}

export async function recordPickup(db: any, ctx: Ctx, body: any) {
  const saleId = str(body?.sale_id);
  const rows = lines(body);
  if (!saleId || rows.length === 0) {
    return json({ ok: false, error: "Incomplete pickup." }, 400);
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
      "id, sale_item_id, kind, quantity_milliunits, refund_minor_units, refund_method, created_by, created_at, note",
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
