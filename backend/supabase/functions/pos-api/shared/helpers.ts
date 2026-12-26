import type { Ctx } from "./types.ts";

export type AuditFn = (
  db: any,
  customerId: string,
  userId: string | null,
  action: string,
  details: string,
) => Promise<void>;

export const CORS_HEADERS: Record<string, string> = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Allow-Headers":
    "Content-Type, Authorization, apikey, x-client-info",
  "Access-Control-Max-Age": "600",
};

export function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", ...CORS_HEADERS },
  });
}

export function str(v: unknown): string {
  return typeof v === "string" ? v.trim() : "";
}

/// Read a JSON request body with a hard byte ceiling. `Content-Length` is a
/// cheap pre-check; the streamed count is the real bound because a chunked
/// request may omit or misstate it. Shared by every Edge entry point so a
/// single huge body cannot be buffered before an action ever runs.
export async function readJsonBody(
  req: Request,
  maxBytes: number,
): Promise<
  { ok: true; body: any } | { ok: false; status: number; error: string }
> {
  const declared = Number(req.headers.get("content-length") ?? "");
  if (Number.isFinite(declared) && declared > maxBytes) {
    return { ok: false, status: 413, error: "Request body too large." };
  }
  if (!req.body) return { ok: false, status: 400, error: "Invalid JSON" };
  const reader = req.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!value) continue;
      total += value.byteLength;
      if (total > maxBytes) {
        await reader.cancel().catch(() => {});
        return { ok: false, status: 413, error: "Request body too large." };
      }
      chunks.push(value);
    }
  } catch {
    return { ok: false, status: 400, error: "Invalid JSON" };
  }
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  try {
    return { ok: true, body: JSON.parse(new TextDecoder().decode(bytes)) };
  } catch {
    return { ok: false, status: 400, error: "Invalid JSON" };
  }
}

// Best-effort client-address HINT for rate limiting (Request 2 review).
//
// Honesty note: whether Supabase's hosted edge ingress rewrites, appends to,
// or passes through X-Forwarded-For is NOT authoritatively documented.
// Supabase's own examples read the header, but no published contract
// guarantees the value reaching this function is sanitized — a client may
// control the entire header, including the rightmost entry. We therefore
// treat the parsed address as a hint for ONE extra throttle bucket, never
// as a trusted identity. The security guarantee for the public endpoints is
// carried by the durable per-code and global limits, which do not depend on
// this value at all; this bucket only adds a bound against clients that do
// not forge forwarding headers.
//
// The rightmost IP-literal entry is parsed only because that is the shape a
// proxy-appended chain would have — it is NOT evidence the platform added
// it. Missing header or a non-IP literal yields null and the caller falls
// back to shared buckets — fail-safe, never fail-open.
const IP_LITERAL = /^[0-9a-fA-F:.%[\]]{3,45}$/;
export function bestEffortSourceAddress(req: Request): string | null {
  const xff = req.headers.get("x-forwarded-for");
  if (!xff) return null;
  const parts = xff.split(",").map((s) => s.trim()).filter((s) => s.length);
  const last = parts[parts.length - 1];
  if (!last || !IP_LITERAL.test(last)) return null;
  return last;
}

export function strip(rows: any[] | null): any[] {
  return (rows ?? []).map((r) => {
    const { customer_id: _c, received_at: _r, ...rest } = r;
    return rest;
  });
}

export function deSnake(row: any): any {
  return row;
}

export function tenantRow(
  ctx: Ctx,
  src: any,
  defaults: Record<string, unknown>,
): any {
  const { customer_id: _drop, ...rest } = src;
  return { ...rest, ...defaults, customer_id: ctx.customerId };
}

export function userStamp(
  patch: Record<string, unknown>,
): Record<string, unknown> {
  return { ...patch, received_at: new Date().toISOString() };
}

export async function audit(
  db: any,
  customerId: string,
  userId: string | null,
  action: string,
  details: string,
): Promise<void> {
  // Audit must never block a write, but a dropped audit row is itself a finding,
  // so a failure is logged instead of swallowed (audit #11). Mutation RPCs write
  // their audit row inside the same transaction and are the authoritative trail.
  try {
    const { error } = await db.from("pos_audit_logs").insert({
      id: crypto.randomUUID(),
      customer_id: customerId,
      user_id: userId,
      action,
      details,
      created_at: new Date().toISOString(),
    });
    if (error) {
      console.error("AUXILIARY audit insert failed:", action, error.message);
    }
  } catch (err) {
    console.error("audit insert threw:", action, err);
  }
}

// Task 1.3: cost fields are owner/cost_profit-only. Hiding them in the UI
// is not enough — every read path strips them here when the actor lacks
// the tick. avg_cost_mm lives on product rows, unit_cost_mm on sale items
// and stock movements.
export function stripCostFields<T>(row: T): T {
  if (row && typeof row === "object") {
    const r = row as Record<string, unknown>;
    delete r.avg_cost_mm;
    delete r.unit_cost_mm;
  }
  return row;
}

// One answer of the database holds at most 1000 rows and does not say that
// more were left out, so long lists are read page by page.
export async function allRows(
  makeQuery: () => any,
  uniqueColumn = "id",
): Promise<any[]> {
  const rows: any[] = [];
  for (let start = 0;; start += 1000) {
    const { data, error } = await makeQuery().order(uniqueColumn)
      .range(start, start + 999);
    if (error) throw new Error(error.message);
    rows.push(...(data ?? []));
    if ((data ?? []).length < 1000) return rows;
  }
}

export async function hydrateItems(db: any, ctx: Ctx, sales: any[]) {
  if (!sales.length) return;
  const ids = sales.map((s) => s.id);
  const bySale: Record<string, any[]> = {};
  const byPayments: Record<string, any[]> = {};
  const CHUNK = 500;
  for (let i = 0; i < ids.length; i += CHUNK) {
    const chunk = ids.slice(i, i + CHUNK);
    // ctid: the lines as they were written, like the receipt.
    const items = await allRows(
      () =>
        db.from("sale_items").select("*")
          .eq("customer_id", ctx.customerId).in("sale_id", chunk),
      "ctid",
    );
    for (const it of strip(items)) {
      if (!ctx.canSeeCosts) stripCostFields(it);
      (bySale[it.sale_id] ??= []).push(it);
    }
    const itemById = new Map<string, any>();
    for (const id of chunk) {
      for (const item of bySale[id] ?? []) itemById.set(item.id, item);
    }
    const cancels = await allRows(() =>
      db.from("sale_pickups")
        .select("id, sale_item_id, quantity_milliunits, refund_minor_units")
        .eq("customer_id", ctx.customerId).eq("kind", "CANCEL")
        .in("sale_id", chunk)
    );
    for (const cancel of cancels) {
      const item = itemById.get(cancel.sale_item_id);
      if (!item) continue;
      item.cancelled_quantity_milliunits =
        (item.cancelled_quantity_milliunits ?? 0) +
        Number(cancel.quantity_milliunits ?? 0);
      item.refund_minor_units = (item.refund_minor_units ?? 0) +
        Number(cancel.refund_minor_units ?? 0);
    }
    // Mixed-payment tenders ride along so the client can show the cash /
    // bank / loan split. Sales without rows keep the legacy header shape.
    const payments = await allRows(() =>
      db.from("sale_payments").select("*")
        .eq("customer_id", ctx.customerId).in("sale_id", chunk)
    );
    for (const p of strip(payments)) {
      (byPayments[p.sale_id] ??= []).push(p);
    }
  }
  for (const s of sales) {
    s.items = bySale[s.id] ?? [];
    s.payments = byPayments[s.id] ?? [];
  }
}

export async function usernamesById(
  db: any,
  ctx: Ctx,
  ids: (string | null)[],
): Promise<Record<string, string>> {
  const unique = [...new Set(ids.filter((x): x is string => !!x))];
  if (!unique.length) return {};
  const { data } = await db.from("pos_users").select("id, username")
    .eq("customer_id", ctx.customerId).in("id", unique);
  const map: Record<string, string> = {};
  for (const u of data ?? []) map[u.id] = u.username;
  return map;
}

export async function pendingSaleIds(
  db: any,
  ctx: Ctx,
  saleIds: string[],
): Promise<Set<string>> {
  const unique = [...new Set(saleIds.filter(Boolean))];
  if (!unique.length) return new Set();
  const { data } = await db.from("void_requests").select("sale_id")
    .eq("customer_id", ctx.customerId).eq("status", "PENDING").in(
      "sale_id",
      unique,
    );
  return new Set((data ?? []).map((r: any) => r.sale_id));
}

export function excludeDemoRows(q: any, ids: string[], column: string): any {
  if (!ids.length) return q;
  return q.not(column, "in", `(${ids.map((id) => `"${id}"`).join(",")})`);
}

export async function demoUserIds(db: any, ctx: Ctx): Promise<string[]> {
  const { data, error } = await db.from("pos_users").select("id")
    .eq("customer_id", ctx.customerId).eq("is_demo", true);
  if (error) throw new Error(error.message);
  return strip(data).map((r: any) => r.id) as string[];
}

export const MAX_PAGE = 1000;

// The lines of a page: `limit` rows from `offset` on, for clients that ask for
// the next page until one is not full.
export function pageRange(body: any): [number, number, number] {
  const limit = pageLimit(body);
  const from = Math.max(Math.floor(Number(body?.offset)) || 0, 0);
  return [from, from + limit - 1, limit];
}

export function pageLimit(body: any, fallback: number = MAX_PAGE): number {
  const n = Number(body?.limit);
  if (!Number.isFinite(n) || n <= 0) return fallback;
  return Math.min(Math.floor(n), MAX_PAGE);
}

export const SHOP_TIME_ZONE = "Africa/Addis_Ababa";

export function shopDay(d: Date = new Date()): string {
  const parts = new Intl.DateTimeFormat("en-US", {
    timeZone: SHOP_TIME_ZONE,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
  }).formatToParts(d);
  const get = (t: string) => parts.find((p) => p.type === t)?.value ?? "";
  return `${get("year")}${get("month")}${get("day")}`;
}

export function rpcFailure(message: string): Response {
  const m = String(message || "").trim();
  if (
    /not found|no longer|already voided|not voidable|not pending|already decided|already open|already exists|no longer open/i
      .test(m)
  ) {
    return json({ ok: false, error: m }, 409);
  }
  return json({ ok: false, error: m || "Operation rejected." }, 400);
}

// Picklist money columns are Postgres `int` (32-bit), so a price or line total
// above this would fail the write instead of landing as a value.
export const PICKLIST_MAX_MINOR_UNITS = 2147483647;

// Reconciliation shared by register_snapshot + shift_summary + dashboard.
// Delegates to the pos_expected_cash SQL aggregate (audit #9) so the drawer
// balance stays exact even when a shift has more than PostgREST's 1000-row
// fetch cap worth of sales/movements. Mirrors the native rule including the
// cross-shift cash refund netting (a sale rung up in another shift but refunded
// while this one was open is the only void that drains THIS drawer).
export async function computeExpectedCash(
  db: any,
  customerId: string,
  shift: any,
): Promise<number> {
  const { data, error } = await db.rpc("pos_expected_cash", {
    p_customer: customerId,
    p_shift_id: shift.id,
  });
  if (error) throw new Error(error.message);
  return Number(data ?? 0);
}

// Register balance (all-time expected cash) plus today's activity counters,
// date-filtered so the counters reset each calendar day. Mirrors
// ShiftRepository.getRegisterSnapshot. Zeros when no shift is open.
export function registerSnapshotHelper(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  return (async () => {
    const { data: shift } = await db.from("shifts").select("*")
      .eq("customer_id", ctx.customerId).eq("status", "OPEN").limit(1)
      .maybeSingle();
    if (!shift) {
      return json({
        ok: true,
        snapshot: {
          balance: 0,
          today_cash_sales: 0,
          today_bank_sales: 0,
          today_deposits: 0,
          today_withdrawals: 0,
        },
      });
    }
    const balance = await computeExpectedCash(db, ctx.customerId, shift);
    const { data: counters, error: cErr } = await db.rpc("pos_shift_counters", {
      p_customer: ctx.customerId,
      p_shift_id: shift.id,
      p_start: body.period_start ?? null,
      p_end: body.period_end ?? null,
    });
    if (cErr) throw new Error(cErr.message);
    const c = typeof counters === "string"
      ? JSON.parse(counters)
      : (counters ?? {});
    return json({
      ok: true,
      snapshot: {
        balance,
        today_cash_sales: Number(c.cash_sales ?? 0),
        today_bank_sales: Number(c.bank_sales ?? 0),
        today_deposits: Number(c.deposits ?? 0),
        today_withdrawals: Number(c.withdrawals ?? 0),
      },
    });
  })();
}
