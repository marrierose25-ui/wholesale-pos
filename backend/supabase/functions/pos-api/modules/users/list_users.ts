import type { Ctx } from "../../shared/types.ts";
import { json, pageLimit, strip } from "../../shared/helpers.ts";

export async function listUsers(db: any, ctx: Ctx, _body: any) {
  const limit = pageLimit(_body, 1000);
  const { data, error } = await db.from("pos_users")
    .select("id, username, role, active, created_at, permissions, is_demo").eq(
      "customer_id",
      ctx.customerId,
    )
    .is("deleted_at", null)
    .order("username")
    .limit(limit);
  if (error) throw new Error(error.message);
  return json({ ok: true, users: strip(data) });
}

/// The signed-in account itself. Every account may read this, so a browser
/// that reopens knows who it is without the Users right.
export async function me(db: any, ctx: Ctx, _body: any) {
  const { data, error } = await db.from("pos_users")
    .select("id, username, role, active, created_at, permissions, is_demo")
    .eq("customer_id", ctx.customerId)
    .eq("id", ctx.userId)
    .is("deleted_at", null)
    .maybeSingle();
  if (error) throw new Error(error.message);
  return json({ ok: true, user: data ? strip([data])[0] : null });
}
