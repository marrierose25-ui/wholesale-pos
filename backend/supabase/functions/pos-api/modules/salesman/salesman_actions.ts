import type { Ctx } from "../../shared/types.ts";
import { json, rpcFailure } from "../../shared/helpers.ts";

// Salesman: loads sold outside the shop's own stock. Every rule lives in the
// SQL functions; tenant and actor come from the verified session only.

export async function salesmanBook(
  db: any,
  ctx: Ctx,
  _body: any,
): Promise<Response> {
  const { data, error } = await db.rpc("pos_salesman_book", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
  });
  if (error) return rpcFailure(error.message);
  return json({ ok: true, ...data });
}

export async function salesmanToGive(
  db: any,
  ctx: Ctx,
  _body: any,
): Promise<Response> {
  const { data, error } = await db.rpc("pos_salesman_to_give", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
  });
  if (error) return rpcFailure(error.message);
  return json({ ok: true, ...data });
}

export const salesmanWrite = (action: string) =>
async (
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> => {
  const { data, error } = await db.rpc("pos_salesman_write", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_action: action,
    p_body: body ?? {},
  });
  if (error) return rpcFailure(error.message);
  return json({ ok: true, ...data });
};
