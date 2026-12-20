import type { Ctx } from "../../shared/types.ts";
import { deSnake, json, rpcFailure } from "../../shared/helpers.ts";

// Round 4 H1: the workers' pay ledger. Workers earn when purchases land
// and when they load bulk orders; the owner pays from the register. The
// balance is SUM(amount_minor_units) over the whole ledger.

export async function getWorkersPay(db: any, ctx: Ctx, body: any) {
  let q = db.from("workers_pay_entries").select("*").eq(
    "customer_id",
    ctx.customerId,
  ).order("created_at", { ascending: false });
  if (body.period_start) q = q.gte("created_at", body.period_start);
  if (body.period_end) q = q.lt("created_at", body.period_end);
  const { data, error } = await q;
  if (error) throw new Error(error.message);
  const entries = (data ?? []).map(deSnake);
  const balance = entries.reduce(
    (sum: number, e: any) => sum + Number(e.amount_minor_units ?? 0),
    0,
  );
  // Hydrate actor names for the register dialog (directory lookup).
  const userIds = [
    ...new Set(entries.map((e: any) => e.created_by).filter(Boolean)),
  ];
  const names: Record<string, string> = {};
  if (userIds.length > 0) {
    const { data: users } = await db.from("users").select("id, username")
      .eq("customer_id", ctx.customerId).in("id", userIds);
    for (const u of users ?? []) names[u.id] = u.username;
  }
  for (const e of entries) {
    if (e.created_by && names[e.created_by]) e.actor_name = names[e.created_by];
  }
  return json({ ok: true, balance, entries });
}

export async function payWorkers(db: any, ctx: Ctx, body: any) {
  const amount = Number(body.amount_minor_units ?? 0);
  if (!Number.isFinite(amount) || amount <= 0) {
    return json({ ok: false, error: "Amount must be positive." }, 400);
  }
  const movementId = String(body.movement_id ?? "");
  if (!movementId) {
    return json({ ok: false, error: "A payout id is required." }, 400);
  }
  const { data, error } = await db.rpc("pos_pay_workers", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_amount: amount,
    p_note: body.note ?? null,
    p_movement_id: movementId,
  });
  if (error) return rpcFailure(error.message);
  const result = typeof data === "string" ? JSON.parse(data) : (data ?? {});
  return json({
    ok: true,
    id: String(result.id ?? movementId),
  });
}
