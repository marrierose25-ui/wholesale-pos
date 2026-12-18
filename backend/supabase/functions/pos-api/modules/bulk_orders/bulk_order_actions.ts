import type { Ctx } from "../../shared/types.ts";
import { json, rpcFailure, str } from "../../shared/helpers.ts";

// F2 bulk orders: every action is a thin RPC call. The money, quantity,
// stock, allocation and refund math lives in the SECURITY DEFINER functions
// in migration 20270118000000_bulk_orders.sql — one transaction per call,
// with the owner and feature gates repeated inside the function. These
// handlers only check the envelope shape and forward the verified tenant
// and actor; they never compute a total or an allocation themselves.

function rpcJson(data: any): any {
  return typeof data === "string" ? JSON.parse(data) : (data ?? {});
}

// take/untake arrive as (line_id, quantity). pos-api resolves the order id
// and hands take_core a payload in exactly the shape sync delivers, minus
// the stock operation — take_core builds and posts it in the same
// transaction, so a web take still moves stock exactly once.
async function postTake(
  db: any,
  ctx: Ctx,
  body: any,
  kind: "TAKE" | "RETURN",
) {
  const lineId = str(body?.line_id);
  const qty = Number(body?.quantity_milliunits);
  if (!lineId || !Number.isFinite(qty) || qty <= 0) {
    return json({ ok: false, error: "Incomplete take." }, 400);
  }
  const { data: line, error } = await db
    .from("bulk_order_lines")
    .select("id, order_id")
    .eq("customer_id", ctx.customerId)
    .eq("id", lineId)
    .maybeSingle();
  if (error) return rpcFailure(error.message);
  if (!line) {
    return json({ ok: false, error: "Bulk order line not found." }, 404);
  }
  const takeId = crypto.randomUUID();
  const { error: rpcError } = await db.rpc("pos_bulk_order_take_core", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_payload: {
      bulk_order_take: {
        id: takeId,
        order_id: line.order_id,
        line_id: lineId,
        kind,
        quantity_milliunits: qty,
        stock_operation_id: crypto.randomUUID(),
        created_by: ctx.userId,
        created_at: new Date().toISOString(),
      },
    },
  });
  if (rpcError) return rpcFailure(rpcError.message);
  return json({ ok: true });
}

export async function listBulkOrders(db: any, ctx: Ctx, body: any) {
  const { data, error } = await db.rpc("pos_list_bulk_orders", {
    p_customer: ctx.customerId,
    p_status: str(body?.status) || null,
    p_search: str(body?.search) || null,
  });
  if (error) return rpcFailure(error.message);
  const res = rpcJson(data);
  return json({ ok: true, orders: res.orders ?? [] });
}

export async function getBulkOrder(db: any, ctx: Ctx, body: any) {
  const orderId = str(body?.order_id);
  if (!orderId) return json({ ok: false, error: "Order id required." }, 400);
  const { data, error } = await db.rpc("pos_get_bulk_order", {
    p_customer: ctx.customerId,
    p_order_id: orderId,
  });
  if (error) return rpcFailure(error.message);
  const res = rpcJson(data);
  return json({ ok: true, order: res.order ?? null });
}

export async function saveBulkOrder(db: any, ctx: Ctx, body: any) {
  const order = body?.bulk_order;
  const lines = Array.isArray(body?.lines) ? body.lines : null;
  if (order == null || typeof order !== "object" || lines == null) {
    return json({ ok: false, error: "Incomplete bulk order." }, 400);
  }
  const payload: any = { bulk_order: order, lines };
  const refundMethod = str(body?.refund_method).toUpperCase();
  if (refundMethod) payload.refund_method = refundMethod;
  const { error } = await db.rpc("pos_bulk_order_save_core", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_payload: payload,
    p_from_sync: false,
  });
  if (error) return rpcFailure(error.message);
  return json({ ok: true });
}

export async function checkBulkOrder(db: any, ctx: Ctx, body: any) {
  const orderId = str(body?.order_id);
  if (!orderId) return json({ ok: false, error: "Order id required." }, 400);
  const { error } = await db.rpc("pos_bulk_order_check", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_order_id: orderId,
  });
  if (error) return rpcFailure(error.message);
  return json({ ok: true });
}

export async function uncheckBulkOrder(db: any, ctx: Ctx, body: any) {
  const orderId = str(body?.order_id);
  if (!orderId) return json({ ok: false, error: "Order id required." }, 400);
  const { error } = await db.rpc("pos_bulk_order_uncheck", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_order_id: orderId,
  });
  if (error) return rpcFailure(error.message);
  return json({ ok: true });
}

export async function releaseBulkOrder(db: any, ctx: Ctx, body: any) {
  const orderId = str(body?.order_id);
  if (!orderId) return json({ ok: false, error: "Order id required." }, 400);
  const { error } = await db.rpc("pos_bulk_order_release", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_order_id: orderId,
  });
  if (error) return rpcFailure(error.message);
  return json({ ok: true });
}

export async function unreleaseBulkOrder(db: any, ctx: Ctx, body: any) {
  const orderId = str(body?.order_id);
  if (!orderId) return json({ ok: false, error: "Order id required." }, 400);
  const { error } = await db.rpc("pos_bulk_order_unrelease", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_order_id: orderId,
  });
  if (error) return rpcFailure(error.message);
  return json({ ok: true });
}

export function takeBulkOrderLine(db: any, ctx: Ctx, body: any) {
  return postTake(db, ctx, body, "TAKE");
}

export function untakeBulkOrderLine(db: any, ctx: Ctx, body: any) {
  return postTake(db, ctx, body, "RETURN");
}

export async function payBulkOrder(db: any, ctx: Ctx, body: any) {
  const orderId = str(body?.order_id);
  const cash = Number(body?.cash_minor_units);
  const bank = Number(body?.bank_minor_units);
  if (!orderId || !Number.isFinite(cash) || !Number.isFinite(bank)) {
    return json({ ok: false, error: "Incomplete payment." }, 400);
  }
  const { error } = await db.rpc("pos_bulk_order_pay", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_order_id: orderId,
    p_cash: cash,
    p_bank: bank,
    p_shift_id: null,
  });
  if (error) return rpcFailure(error.message);
  return json({ ok: true });
}

export async function markBulkOrderPaidStep(db: any, ctx: Ctx, body: any) {
  const orderId = str(body?.order_id);
  if (!orderId) return json({ ok: false, error: "Order id required." }, 400);
  const { error } = await db.rpc("pos_bulk_order_mark_paid_step", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_order_id: orderId,
  });
  if (error) return rpcFailure(error.message);
  return json({ ok: true });
}

export async function cancelBulkOrderLines(db: any, ctx: Ctx, body: any) {
  const orderId = str(body?.order_id);
  if (!orderId) {
    return json({ ok: false, error: "Order id required." }, 400);
  }
  const raw = Array.isArray(body?.lines) ? body.lines : null;
  const lines = raw == null ? null : raw
    .filter((line: any) => line != null && typeof line === "object")
    .map((line: any) => ({
      line_id: str(line.line_id),
      quantity_milliunits: Number(line.quantity_milliunits),
    }))
    .filter((line: { line_id: string; quantity_milliunits: number }) =>
      line.line_id && Number.isFinite(line.quantity_milliunits) &&
      line.quantity_milliunits > 0
    );
  const refundMethod = str(body?.refund_method).toUpperCase();
  const { error } = await db.rpc("pos_bulk_order_cancel_lines", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_order_id: orderId,
    p_lines: lines == null || lines.length === 0 ? null : lines,
    p_refund_method: refundMethod || null,
  });
  if (error) return rpcFailure(error.message);
  return json({ ok: true });
}

export async function bulkOrdersReport(db: any, ctx: Ctx, body: any) {
  const { data, error } = await db.rpc("pos_report_bulk_orders", {
    p_customer: ctx.customerId,
    p_start: str(body?.period_start) || null,
    p_end: str(body?.period_end) || null,
  });
  if (error) return rpcFailure(error.message);
  const res = rpcJson(data);
  return json({ ok: true, ...res });
}
