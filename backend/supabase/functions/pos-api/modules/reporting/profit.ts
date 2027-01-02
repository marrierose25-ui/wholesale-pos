// Core reporting: the `cost_profit` reports.
//
// Every handler calls one SECURITY DEFINER function whose tenant comes from
// the verified session, never from the request body, and whose permission
// check requires BOTH `reports` and `cost_profit` (see COST_REPORTS in
// shared/authorization.ts — the router refuses first, the SQL function
// refuses again for any other caller).
import type { Ctx } from "../../shared/types.ts";
import { json } from "../../shared/helpers.ts";

function parse(data: unknown): any {
  return typeof data === "string" ? JSON.parse(data) : (data ?? null);
}

export async function profitSummary(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const { data, error } = await db.rpc("pos_report_profit_summary", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_start: body.period_start ?? null,
    p_end: body.period_end ?? null,
    p_product_id: body.product_id ?? null,
  });
  if (error) throw new Error(error.message);
  return json({ ok: true, summary: parse(data) ?? {} });
}

export async function profitByDay(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const { data, error } = await db.rpc("pos_report_profit_by_day", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_start: body.period_start ?? null,
    p_end: body.period_end ?? null,
    p_product_id: body.product_id ?? null,
  });
  if (error) throw new Error(error.message);
  return json({ ok: true, days: parse(data) ?? [] });
}

export async function itemProfit(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const limit = Number.isFinite(Number(body.limit)) ? Number(body.limit) : 50;
  const sort = typeof body.sort === "string" ? body.sort : "revenue";
  const { data, error } = await db.rpc("pos_report_item_profit", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_start: body.period_start ?? null,
    p_end: body.period_end ?? null,
    p_limit: limit,
    p_sort: sort,
    p_product_id: body.product_id ?? null,
  });
  if (error) throw new Error(error.message);
  return json({ ok: true, items: parse(data) ?? [] });
}

export async function inventoryValue(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const { data, error } = await db.rpc("pos_report_inventory_value", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_store_id: body.store_id ?? null,
  });
  if (error) throw new Error(error.message);
  return json({
    ok: true,
    value: parse(data) ??
      { total_value_minor: 0, item_count: 0, missing_cost_items: 0 },
  });
}

/// The owner's "Check the numbers".
export async function checkNumbers(db: any, ctx: Ctx): Promise<Response> {
  const { data, error } = await db.rpc("pos_wrong_numbers", {
    p_customer: ctx.customerId,
  });
  if (error) throw new Error(error.message);
  return json({ ok: true, wrong: parse(data) ?? [] });
}

export async function stockLosses(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const { data, error } = await db.rpc("pos_report_stock_losses", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_start: body.period_start ?? null,
    p_end: body.period_end ?? null,
  });
  if (error) throw new Error(error.message);
  return json({ ok: true, losses: parse(data) ?? [] });
}
