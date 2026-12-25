import type { Ctx } from "../../shared/types.ts";
import { deSnake, json, rpcFailure } from "../../shared/helpers.ts";

// Round 4 H1: the workers' pay ledger. Workers earn when purchases land
// and when they load bulk orders; the owner pays from the register. The
// balance is SUM(amount_minor_units) over the whole ledger.

async function pages(makeQuery: () => any) {
  const rows: any[] = [];
  for (let start = 0;; start += 1000) {
    const { data, error } = await makeQuery().range(start, start + 999);
    if (error) throw new Error(error.message);
    rows.push(...(data ?? []));
    if ((data ?? []).length < 1000) return rows;
  }
}

async function byIds(
  db: any,
  ctx: Ctx,
  table: string,
  columns: string,
  key: string,
  ids: string[],
  order: string,
) {
  const rows: any[] = [];
  for (let i = 0; i < ids.length; i += 100) {
    rows.push(
      ...await pages(() =>
        db.from(table).select(columns)
          .eq("customer_id", ctx.customerId).in(key, ids.slice(i, i + 100))
          .order(order).order("id")
      ),
    );
  }
  return rows;
}

export async function getWorkersPay(db: any, ctx: Ctx, body: any) {
  const raw = await pages(() => {
    let q = db.from("workers_pay_entries").select("*")
      .eq("customer_id", ctx.customerId)
      .order("created_at", { ascending: false }).order("id", {
        ascending: false,
      });
    if (body.period_start) q = q.gte("created_at", body.period_start);
    if (body.period_end) q = q.lt("created_at", body.period_end);
    return q;
  });
  const entries = raw.map(deSnake);
  const balance = entries.reduce(
    (sum: number, e: any) => sum + Number(e.amount_minor_units ?? 0),
    0,
  );
  const ids = (kinds: string[]) => [
    ...new Set<string>(
      raw
        .filter((e: any) => kinds.includes(e.kind) && e.source_id)
        .map((e: any) => e.source_id),
    ),
  ];
  const revisions = await byIds(
    db,
    ctx,
    "purchase_revisions",
    "id,purchase_id",
    "id",
    ids(["PURCHASE_EDIT"]),
    "id",
  );
  const purchaseIds = [
    ...new Set([
      ...ids(["PURCHASE"]),
      ...revisions.map((r: any) => r.purchase_id),
    ]),
  ];
  const [lines, takeRows] = await Promise.all([
    byIds(
      db,
      ctx,
      "direct_purchase_lines",
      "id,purchase_id,product_name,unit,quantity_milliunits,workers_price_minor_units",
      "purchase_id",
      purchaseIds,
      "line_no",
    ),
    byIds(
      db,
      ctx,
      "bulk_order_takes",
      "id,order_id,quantity_milliunits,bulk_order_lines(product_name_snapshot,unit_label,workers_price_minor_units),bulk_orders(order_no,pos_customer_id)",
      "id",
      ids(["BULK_LOAD", "BULK_RETURN"]),
      "id",
    ),
  ]);
  const buyers = await byIds(
    db,
    ctx,
    "pos_customers",
    "id,name",
    "id",
    [
      ...new Set<string>(
        takeRows.map((t: any) => t.bulk_orders?.pos_customer_id)
          .filter(Boolean),
      ),
    ],
    "id",
  );
  const buyerNames = new Map(buyers.map((b: any) => [b.id, b.name]));
  const takes = takeRows.map((t: any) => ({
    id: t.id,
    quantity_milliunits: t.quantity_milliunits,
    ...t.bulk_order_lines,
    order_no: t.bulk_orders?.order_no,
    buyer_id: t.bulk_orders?.pos_customer_id,
    buyer_name: buyerNames.get(t.bulk_orders?.pos_customer_id),
  }));
  return json({
    ok: true,
    balance,
    entries,
    purchase_lines: lines,
    revisions,
    takes,
  });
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
