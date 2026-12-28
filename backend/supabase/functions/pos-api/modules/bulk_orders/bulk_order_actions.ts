import type { Ctx } from "../../shared/types.ts";
import { json, rpcFailure, str } from "../../shared/helpers.ts";

// Bulk orders: every action is a thin RPC call. The money, quantity,
// stock, allocation and refund math lives in the SECURITY DEFINER functions
// in the server schema — one transaction per call,
// with the owner and feature gates repeated inside the function. These
// handlers only check the envelope shape and forward the verified tenant
// and actor; they never compute a total or an allocation themselves.

function rpcJson(data: any): any {
  return typeof data === "string" ? JSON.parse(data) : (data ?? {});
}

async function pickupOnly(db: any, ctx: Ctx): Promise<boolean> {
  if (ctx.role === "OWNER") return false;
  const whole = [
    "bulk_orders",
    "bulk_orders_take",
    "warehouse",
    "warehouse_fill",
    "dashboard",
    "history",
    "register_history",
  ];
  const checks = await Promise.all(whole.map(
    (feature) =>
      db.rpc("pos_user_has_feature", {
        p_customer: ctx.customerId,
        p_user: ctx.userId,
        p_feature: feature,
      }),
  ));
  if (checks.some((c) => c.error)) {
    throw new Error("Could not check faktur access.");
  }
  return !checks.some((c) => c.data === true);
}

async function pickupOrderIds(db: any, ctx: Ctx): Promise<Set<string>> {
  const ids = new Set<string>();
  for (let offset = 0;; offset += 500) {
    const { data, error } = await db.from("bulk_order_takes").select("order_id")
      .eq("customer_id", ctx.customerId).eq("kind", "LATER")
      .order("id").range(offset, offset + 499);
    if (error) throw new Error(error.message);
    for (const row of data ?? []) ids.add(row.order_id);
    if ((data?.length ?? 0) < 500) return ids;
  }
}

// take/untake arrive as (line_id, quantity). Takes move no
// stock — stock left at create through the reserve operation — so pos-api
// hands take_core a payload with no stock operation.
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
    return json({ ok: false, error: "Faktur line not found." }, 404);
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
        stock_operation_id: null,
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
  const orders = res.orders ?? [];
  if (await pickupOnly(db, ctx)) {
    const ids = await pickupOrderIds(db, ctx);
    return json({ ok: true, orders: orders.filter((o: any) => ids.has(o.id)) });
  }
  return json({ ok: true, orders });
}

export async function getBulkOrder(db: any, ctx: Ctx, body: any) {
  const orderId = str(body?.order_id);
  if (!orderId) return json({ ok: false, error: "Order id required." }, 400);
  if (
    await pickupOnly(db, ctx) && !(await pickupOrderIds(db, ctx)).has(orderId)
  ) {
    return json({ ok: false, error: "Faktur not found." }, 404);
  }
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
  if (refundMethod) {
    payload.refund_method = refundMethod;
    payload.bank_name = str(body?.bank_name) || null;
    payload.refund_cash_minor =
      Math.trunc(Number(body?.refund_cash_minor ?? 0)) || 0;
  }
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

export async function fakturPay(db: any, ctx: Ctx, body: any) {
  const orderId = str(body?.order_id);
  const cash = Number(body?.cash_minor);
  const bank = Number(body?.bank_minor);
  if (
    !orderId || !Number.isSafeInteger(cash) || !Number.isSafeInteger(bank) ||
    cash < 0 || bank < 0
  ) {
    return json({ ok: false, error: "Incomplete payment." }, 400);
  }
  const { data, error } = await db.rpc("pos_faktur_pay", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_order_id: orderId,
    p_cash: cash,
    p_bank: bank,
    p_full: Boolean(body?.full),
    p_group_id: crypto.randomUUID(),
    p_bank_name: str(body?.bank_name) || null,
  });
  if (error) return rpcFailure(error.message);
  return json({ ok: true, group_id: data });
}

export async function fakturUndoPayment(db: any, ctx: Ctx, body: any) {
  const paymentId = str(body?.payment_id);
  if (!paymentId) {
    return json({ ok: false, error: "Payment id required." }, 400);
  }
  const { error } = await db.rpc("pos_faktur_undo_pay", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_payment_id: paymentId,
  });
  return error ? rpcFailure(error.message) : json({ ok: true });
}

export async function cancelBulkOrderLines(db: any, ctx: Ctx, body: any) {
  const orderId = str(body?.order_id);
  if (!orderId) {
    return json({ ok: false, error: "Order id required." }, 400);
  }
  // No list cancels the whole order, so a list that is empty or holds a bad
  // line must be refused, never passed on as "no list".
  let lines: { line_id: string; quantity_milliunits: number }[] | null = null;
  if (body?.lines != null) {
    const raw: any[] = Array.isArray(body.lines) ? body.lines : [];
    const all = raw.map((line: any) => ({
      line_id: str(line?.line_id),
      quantity_milliunits: Number(line?.quantity_milliunits),
    }));
    lines = all.filter((line) => line.quantity_milliunits > 0);
    if (
      lines.length === 0 ||
      all.some((line) => !line.line_id || !(line.quantity_milliunits >= 0))
    ) {
      return json(
        { ok: false, error: "Choose the items and quantities to cancel." },
        400,
      );
    }
  }
  const refundMethod = str(body?.refund_method).toUpperCase();
  const { error } = await db.rpc("pos_bulk_order_cancel_lines", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_order_id: orderId,
    p_lines: lines,
    p_refund_method: refundMethod || null,
    p_refund_bank: str(body?.bank_name) || null,
    p_refund_cash: Math.trunc(Number(body?.refund_cash_minor ?? 0)) || 0,
  });
  if (error) return rpcFailure(error.message);
  return json({ ok: true });
}

// "Customer takes the rest later" writes one LATER take row
// per chosen live line with its untaken quantity. take_core owns the released
// and permission gates, inserts the row and writes no stock or workers' pay.
export async function leaveBulkOrderForPickup(
  db: any,
  ctx: Ctx,
  body: any,
) {
  const orderId = str(body?.order_id);
  if (!orderId) return json({ ok: false, error: "Order id required." }, 400);
  const { data: orderData, error: orderError } = await db.rpc(
    "pos_get_bulk_order",
    { p_customer: ctx.customerId, p_order_id: orderId },
  );
  if (orderError) return rpcFailure(orderError.message);
  const order = rpcJson(orderData).order;
  if (!order || order.status !== "OPEN" || !order.released_at) {
    return json(
      {
        ok: false,
        error: "Release the order before sending items to ቀሪ እቃ.",
      },
      400,
    );
  }
  const chosen = Array.isArray(body?.line_ids)
    ? new Set<string>(body.line_ids.map((v: any) => str(v)).filter(Boolean))
    : null;
  const lines: any[] = Array.isArray(order.lines) ? order.lines : [];
  const takes: any[] = Array.isArray(order.takes) ? order.takes : [];
  const now = new Date().toISOString();
  var written = 0;
  for (const line of lines) {
    if (line.deleted_at) continue;
    if (chosen && !chosen.has(str(line.id))) continue;
    const lineTakes = takes.filter((t: any) => str(t.line_id) === str(line.id));
    if (lineTakes.some((t: any) => str(t.kind) === "LATER")) continue;
    const active = Number(line.quantity_milliunits ?? 0) -
      Number(line.cancelled_milliunits ?? 0);
    var taken = 0;
    for (const t of lineTakes) {
      if (t.kind === "TAKE") taken += Number(t.quantity_milliunits ?? 0);
      else if (t.kind === "RETURN") taken -= Number(t.quantity_milliunits ?? 0);
    }
    const untaken = active - taken;
    if (untaken <= 0) continue;
    const { error } = await db.rpc("pos_bulk_order_take_core", {
      p_customer: ctx.customerId,
      p_actor: ctx.userId,
      p_payload: {
        bulk_order_take: {
          id: crypto.randomUUID(),
          order_id: orderId,
          line_id: line.id,
          kind: "LATER",
          quantity_milliunits: untaken,
          created_by: ctx.userId,
          created_at: now,
        },
      },
    });
    if (error) return rpcFailure(error.message);
    written++;
  }
  if (written === 0) {
    return json({ ok: false, error: "Nothing is left to give." }, 400);
  }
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

export async function archiveBulkOrder(db: any, ctx: Ctx, body: any) {
  const { error } = await db.rpc("pos_bulk_order_archive", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_order_id: str(body?.order_id),
  });
  return error ? rpcFailure(error.message) : json({ ok: true });
}
export async function setBulkOrderRestMoved(db: any, ctx: Ctx, body: any) {
  const { error } = await db.rpc("pos_bulk_order_set_rest_moved", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_order_id: str(body?.order_id),
    p_moved: body?.moved === true,
  });
  return error ? rpcFailure(error.message) : json({ ok: true });
}
