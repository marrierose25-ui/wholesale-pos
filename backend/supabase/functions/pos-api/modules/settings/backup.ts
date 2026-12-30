import type { Ctx } from "../../shared/types.ts";
import { json } from "../../shared/helpers.ts";
import { pullPages } from "../../../_shared/pull_pages.ts";

export async function backupPull(db: any, ctx: Ctx, body: any) {
  const pages = Array.isArray(body?.pages) ? body.pages : [];
  const limit = body?.limit;
  const result = await pullPages(db, {
    customerId: ctx.customerId,
    pages,
    limit,
    owner: true,
  });
  // Remove pw_salt/pw_hash from users rows.
  for (const p of result.pages) {
    if (p.table === "users") {
      for (const r of p.rows ?? []) {
        delete r.pw_salt;
        delete r.pw_hash;
      }
    }
    // product_images and cash_movements at most 50 rows a page
    if (p.table === "product_images" || p.table === "cash_movements") {
      if (Array.isArray(p.rows) && p.rows.length > 50) {
        p.rows = p.rows.slice(0, 50);
        p.has_more = true;
      }
    } else {
      if (Array.isArray(p.rows) && p.rows.length > 1000) {
        p.rows = p.rows.slice(0, 1000);
        p.has_more = true;
      }
    }
  }
  return json(result);
}

export async function backupAuditLogs(db: any, ctx: Ctx, body: any) {
  const after = body?.after ?? null;
  let q = db
    .from("pos_audit_logs")
    .select("*")
    .eq("customer_id", ctx.customerId)
    .order("created_at", { ascending: true })
    .order("id", { ascending: true })
    .limit(1000);
  if (after && after.created_at) {
    // keyset: created_at > after.created_at OR (created_at == and id >)
    q = q.or(
      `created_at.gt.${after.created_at},and(created_at.eq.${after.created_at},id.gt.${after.id})`,
    );
  }
  const { data, error } = await q;
  if (error) throw new Error(error.message);
  return json({ ok: true, rows: data ?? [] });
}

export async function backupDone(db: any, ctx: Ctx, _body: any) {
  // write audit row BACKUP_EXPORTED
  const now = new Date().toISOString();
  await db.from("pos_audit_logs").insert({
    customer_id: ctx.customerId,
    user_id: ctx.userId,
    action: "BACKUP_EXPORTED",
    details: "Backup saved in a browser",
    created_at: now,
  });
  return json({ ok: true });
}
