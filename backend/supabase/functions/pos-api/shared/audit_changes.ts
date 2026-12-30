import type { Ctx } from "./types.ts";

// Who changed it: read the row before and after, and let the database say what
// differs (pos_log_product / pos_log_customer). The person is the signed-in one.
export async function rowOf(db: any, ctx: Ctx, table: string, id: string) {
  const { data, error } = await db.from(table).select("*")
    .eq("customer_id", ctx.customerId).eq("id", id).maybeSingle();
  if (error) throw new Error(error.message);
  return data ?? null;
}

export async function logChange(
  db: any,
  ctx: Ctx,
  fn: "pos_log_product" | "pos_log_customer",
  before: unknown,
  after: unknown,
) {
  const { error } = await db.rpc(fn, {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_old: before,
    p_new: after,
  });
  if (error) throw new Error(error.message);
}
