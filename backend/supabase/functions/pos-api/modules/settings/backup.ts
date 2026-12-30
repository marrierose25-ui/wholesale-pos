import type { Ctx } from "../../shared/types.ts";
import { audit, json } from "../../shared/helpers.ts";
import {
  isValidCursor,
  pagesError,
  pgrstQuote,
  pullPages,
} from "../../../_shared/pull_pages.ts";

// The backup a browser saves. All three are OWNER_ONLY.

/// Body and answer like `pull_many` of `sync`, without any password.
export async function backupPull(db: any, ctx: Ctx, body: any) {
  const pages: any[] = Array.isArray(body.pages) ? body.pages : [];
  const wrong = pagesError(pages);
  if (wrong) return json({ ok: false, error: wrong }, 400);
  const answer = await pullPages(db, {
    customerId: ctx.customerId,
    pages,
    limit: body.limit,
    owner: true,
    // Their photos are big.
    smaller: { product_images: 50, cash_movements: 50 },
  });
  for (const page of answer.pages) {
    if (page.table !== "users") continue;
    page.rows = page.rows.map((
      { pw_salt: _salt, pw_hash: _hash, ...row }: any,
    ) => row);
  }
  return json({ ok: true, ...answer });
}

/// 1000 rows of the audit log after `{created_at, id}`, oldest first.
export async function backupAuditLogs(db: any, ctx: Ctx, body: any) {
  const after = body.after;
  let q = db.from("pos_audit_logs")
    .select("id, user_id, action, details, created_at")
    .eq("customer_id", ctx.customerId);
  if (after != null) {
    if (!isValidCursor({ received_at: after.created_at, id: after.id })) {
      return json({ ok: false, error: "Invalid cursor." }, 400);
    }
    const at = pgrstQuote(String(after.created_at));
    q = q.or(
      `created_at.gt.${at},and(created_at.eq.${at},id.gt.${
        pgrstQuote(after.id)
      })`,
    );
  }
  const { data, error } = await q.order("created_at", { ascending: true })
    .order("id", { ascending: true }).limit(1000);
  if (error) throw new Error(`backup audit log: ${error.message}`);
  return json({ ok: true, rows: data ?? [] });
}

export async function backupDone(db: any, ctx: Ctx) {
  await audit(
    db,
    ctx.customerId,
    ctx.userId,
    "BACKUP_EXPORTED",
    "Backup saved in a browser",
  );
  return json({ ok: true });
}
