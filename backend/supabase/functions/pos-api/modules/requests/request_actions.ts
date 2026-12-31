// A request waits until someone says yes. The SQL (pos_ask_*) owns the rules.
import { json, str } from "../../shared/helpers.ts";
import { may } from "../../shared/rights.ts";
import type { Ctx } from "../../shared/types.ts";

/** The normal action that carries out each request. */
export const REQUEST_HANDLERS: Record<string, string> = {
  sale_lower: "edit_sale",
  sale_return: "edit_sale",
  pickup_refund: "cancel_pickup_remainder",
  stock_lower: "stock_adjust",
  purchase_lower: "edit_purchase",
};

// Never `wanted`: a purchase has costs in it.
const COLUMNS =
  "id, action, target_type, target_id, line, asked_by, asked_at, status, decided_by, decided_at, note";

async function call(db: any, name: string, args: any) {
  const { data, error } = await db.rpc(name, args);
  return error
    ? { refused: json({ ok: false, error: error.message }, 409), data: null }
    : { refused: null, data };
}

export async function askRequest(db: any, ctx: Ctx, body: any) {
  const res = await call(db, "pos_ask_add", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_row: {
      id: str(body.id),
      action: str(body.request_action),
      target_id: str(body.target_id),
      wanted: body.wanted,
    },
  });
  return res.refused ?? json({ ok: true });
}

export async function takeBackRequest(db: any, ctx: Ctx, body: any) {
  const res = await call(db, "pos_ask_take_back", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_id: str(body.id),
  });
  return res.refused ?? json({ ok: true });
}

/** One's own requests, and the open ones for whoever may answer. */
export async function listRequests(db: any, ctx: Ctx) {
  const actor = { role: ctx.role, permissions: ctx.permissions ?? [] };
  let query = db.from("action_requests").select(COLUMNS)
    .eq("customer_id", ctx.customerId);
  query = may(actor, "approve_requests") === "yes"
    ? query.or(`status.in.(PENDING,APPROVING),asked_by.eq.${ctx.userId}`)
    : query.eq("asked_by", ctx.userId);
  const { data, error } = await query.order("asked_at", { ascending: false })
    .limit(200);
  if (error) throw new Error(error.message);
  const users = await db.from("pos_users").select("id, username")
    .eq("customer_id", ctx.customerId);
  if (users.error) throw new Error(users.error.message);
  const names = new Map(
    (users.data ?? []).map((u: any) => [u.id, u.username]),
  );
  return json({
    ok: true,
    // Only what this person may answer, and their own.
    requests: (data ?? []).filter((r: any) =>
      r.asked_by === ctx.userId || may(actor, r.action) === "yes"
    ).map((r: any) => ({
      ...r,
      asked_by_name: names.get(r.asked_by) ?? null,
      decided_by_name: names.get(r.decided_by) ?? null,
    })),
  });
}

/**
 * Yes or no. `run` puts the normal action through every check a press of the
 * approver would get. The key `ask:<id>` under the asker's name hands a second
 * approver the stored answer.
 */
export async function decideRequest(
  db: any,
  ctx: Ctx,
  body: any,
  run: (action: string, ctx: Ctx, wanted: any) => Promise<Response>,
) {
  const id = str(body.id);
  const mine = { p_customer: ctx.customerId, p_actor: ctx.userId, p_id: id };
  if (body.yes !== true) {
    const res = await call(db, "pos_ask_refuse", {
      ...mine,
      p_note: str(body.note),
    });
    return res.refused ?? json({ ok: true });
  }
  const found = await db.from("action_requests").select("asked_by")
    .eq("customer_id", ctx.customerId).eq("id", id).maybeSingle();
  if (found.error) throw new Error(found.error.message);
  if (!found.data) return json({ ok: false, error: "Request not found." }, 409);
  const key = { p_customer: ctx.customerId, p_key: `ask:${id}` };
  const finish = (ok: boolean, note: string | null) =>
    call(db, "pos_ask_finish", { ...mine, p_ok: ok, p_note: note });

  const claim = await call(db, "pos_request_claim", {
    ...key,
    p_user: found.data.asked_by,
  });
  if (claim.refused) return claim.refused;
  if (claim.data?.busy) {
    return json({ ok: false, error: "Still saving. Try again shortly." }, 425);
  }
  if (claim.data) {
    // Done before; only the last step may be missing.
    await finish(true, null);
    return json(claim.data);
  }
  const drop = () => call(db, "pos_request_done", { ...key, p_answer: null });
  const take = await call(db, "pos_ask_take", mine);
  if (take.refused) {
    await drop();
    return take.refused;
  }
  const { action, wanted } = take.data;
  const operationId = `ask:${id}`;
  const res = await run(
    REQUEST_HANDLERS[action],
    { ...ctx, operationId },
    action === "purchase_lower"
      ? { ...wanted, revision_id: operationId }
      : wanted,
  );
  const answer = await res.clone().json();
  if (!res.ok || answer.ok === false) {
    await drop();
    await finish(false, str(answer.error));
    return res;
  }
  await call(db, "pos_request_done", { ...key, p_answer: answer });
  await finish(true, null);
  return res;
}
