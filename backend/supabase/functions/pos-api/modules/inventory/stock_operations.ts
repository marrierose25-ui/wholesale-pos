import type { Ctx } from "../../shared/types.ts";
import {
  allRows,
  audit,
  json,
  str,
  stripCostFields,
} from "../../shared/helpers.ts";

// Web stock operations (owner decision 2026-12-13: the browser build does
// what a native till does). Each write builds the same aggregate the native
// SqfliteStockOperationsRepository pushes — operation header, stocktake
// lines, movements with ids `<op>:mv:<seq>` — and posts it through
// pos_apply_stock_operation, the single server ledger writer, in one
// statement. Confirming a stocktake goes through pos_confirm_stocktake
// so the stale-count guard holds the stock rows while
// the movements post. Rules and messages mirror the native repository.

const MAX_MOVEMENTS = 500;
const MAX_OPERATIONS = 200;

function nowIso(): string {
  return new Date().toISOString();
}

function failure(message: string): Response {
  const m = String(message || "").trim();
  if (
    /insufficient|not found|no longer|not stocked|changed after the count|cannot be confirmed|only a|already|identity_conflict|dependency_missing|destination|invalid/i
      .test(m)
  ) {
    return json({ ok: false, error: m }, 409);
  }
  return json({ ok: false, error: m || "Stock operation rejected." }, 400);
}

async function requireLiveStore(
  db: any,
  ctx: Ctx,
  storeId: string,
): Promise<string | null> {
  const { data, error } = await db.from("stores").select("id")
    .eq("customer_id", ctx.customerId).eq("id", storeId)
    .is("deleted_at", null).limit(1);
  if (error) throw new Error(error.message);
  return Array.isArray(data) && data.length > 0
    ? null
    : "The selected store no longer exists.";
}

async function stockRow(
  db: any,
  ctx: Ctx,
  storeId: string,
  productId: string,
): Promise<any | null> {
  const { data, error } = await db.from("store_inventory").select("*")
    .eq("customer_id", ctx.customerId).eq("store_id", storeId)
    .eq("product_id", productId).is("deleted_at", null).limit(1);
  if (error) throw new Error(error.message);
  return Array.isArray(data) && data.length > 0 ? data[0] : null;
}

async function loadOperation(
  db: any,
  ctx: Ctx,
  id: string,
): Promise<any | null> {
  const { data: ops, error } = await db.from("stock_operations").select("*")
    .eq("customer_id", ctx.customerId).eq("id", id).limit(1);
  if (error) throw new Error(error.message);
  const op = Array.isArray(ops) && ops.length > 0 ? ops[0] : null;
  if (!op) return null;
  const [lines, moves] = await Promise.all([
    db.from("stocktake_lines").select("*")
      .eq("customer_id", ctx.customerId).eq("operation_id", id),
    db.from("stock_movements").select("*")
      .eq("customer_id", ctx.customerId).eq("operation_id", id)
      .order("id", { ascending: true }),
  ]);
  if (lines.error) throw new Error(lines.error.message);
  if (moves.error) throw new Error(moves.error.message);
  return {
    stock_operation: clean(op),
    stocktake_lines: (lines.data ?? []).map(clean),
    stock_movements: (moves.data ?? []).map((m: any) => cleanForCtx(m, ctx)),
  };
}

function clean(row: any): any {
  const { customer_id: _c, received_at: _r, ...rest } = row ?? {};
  return rest;
}

// unit_cost_mm on movements and avg_cost_mm on products are
// cost_profit-gated; strip them for actors without the tick.
function cleanForCtx(row: any, ctx: Ctx): any {
  const r = clean(row);
  if (!ctx.canSeeCosts) stripCostFields(r);
  return r;
}

async function post(
  db: any,
  ctx: Ctx,
  opId: string,
  payload: unknown,
): Promise<Response | null> {
  const { error } = await db.rpc("pos_apply_stock_operation", {
    p_customer: ctx.customerId,
    p_entity_id: opId,
    p_payload: payload,
    p_actor_id: ctx.userId,
  });
  return error ? failure(error.message) : null;
}

export async function postStockAdjustment(db: any, ctx: Ctx, body: any) {
  const storeId = str(body.store_id);
  const productId = str(body.product_id);
  const delta = Number(body.delta_milliunits);
  if (!storeId || !productId) {
    return json({ ok: false, error: "Store and product are required." }, 400);
  }
  if (!Number.isSafeInteger(delta) || delta === 0) {
    return json(
      { ok: false, error: "Adjustment quantity cannot be zero." },
      400,
    );
  }
  const stock = await stockRow(db, ctx, storeId, productId);
  if (!stock) {
    return json({
      ok: false,
      error: "Product is not stocked in the selected store.",
    }, 409);
  }
  const opId = ctx.operationId ?? crypto.randomUUID();
  if (ctx.operationId) {
    const before = await db.from("stock_operations").select("*")
      .eq("customer_id", ctx.customerId).eq("id", opId).maybeSingle();
    if (before.error) throw new Error(before.error.message);
    if (before.data) return json({ ok: true, operation: before.data });
  }
  const now = nowIso();
  const failed = await post(db, ctx, opId, {
    stock_operation: {
      id: opId,
      kind: "ADJUSTMENT",
      status: "POSTED",
      store_id: storeId,
      to_store_id: null,
      notes: str(body.reason) || null,
      created_by: ctx.userId,
      created_at: now,
      posted_at: now,
    },
    stock_movements: [{
      id: `${opId}:mv:0`,
      operation_id: opId,
      kind: delta > 0 ? "ADJUSTMENT_IN" : "ADJUSTMENT_OUT",
      store_id: storeId,
      product_id: productId,
      quantity_milliunits: Math.abs(delta),
      occurred_at: now,
      created_at: now,
    }],
    stocktake_lines: [],
  });
  if (failed) return failed;
  await audit(
    db,
    ctx.customerId,
    ctx.userId,
    "STOCK_ADJUSTMENT",
    `${productId} @ ${storeId} delta=${delta}`,
  );
  return json({ ok: true, operation: await loadOperation(db, ctx, opId) });
}

export async function postStockTransfer(db: any, ctx: Ctx, body: any) {
  const from = str(body.from_store_id);
  const to = str(body.to_store_id);
  const productId = str(body.product_id);
  const qty = Number(body.quantity_milliunits);
  if (!from || !to || !productId) {
    return json({
      ok: false,
      error: "Source, destination and product are required.",
    }, 400);
  }
  if (!Number.isSafeInteger(qty) || qty <= 0) {
    return json(
      { ok: false, error: "Transfer quantity must be positive." },
      400,
    );
  }
  if (from === to) {
    return json({
      ok: false,
      error: "Source and destination stores must differ.",
    }, 400);
  }
  for (const s of [from, to]) {
    const missing = await requireLiveStore(db, ctx, s);
    if (missing) return json({ ok: false, error: missing }, 409);
  }
  if (!(await stockRow(db, ctx, from, productId))) {
    return json({
      ok: false,
      error: "Product is not stocked in the selected store.",
    }, 409);
  }
  const opId = crypto.randomUUID();
  const now = nowIso();
  const move = (seq: number, kind: string, store: string) => ({
    id: `${opId}:mv:${seq}`,
    operation_id: opId,
    kind,
    store_id: store,
    product_id: productId,
    quantity_milliunits: qty,
    occurred_at: now,
    created_at: now,
  });
  const failed = await post(db, ctx, opId, {
    stock_operation: {
      id: opId,
      kind: "TRANSFER",
      status: "POSTED",
      store_id: from,
      to_store_id: to,
      notes: str(body.reason) || null,
      created_by: ctx.userId,
      created_at: now,
      posted_at: now,
    },
    stock_movements: [
      move(0, "TRANSFER_OUT", from),
      move(1, "TRANSFER_IN", to),
    ],
    stocktake_lines: [],
  });
  if (failed) return failed;
  await audit(
    db,
    ctx.customerId,
    ctx.userId,
    "STOCK_TRANSFER",
    `${productId} ${from}->${to} qty=${qty}`,
  );
  return json({ ok: true, operation: await loadOperation(db, ctx, opId) });
}

export async function startStocktake(db: any, ctx: Ctx, body: any) {
  const storeId = str(body.store_id);
  const counted = body.counted_milliunits;
  if (!storeId) {
    return json({ ok: false, error: "Store is required." }, 400);
  }
  if (
    counted == null || typeof counted !== "object" || Array.isArray(counted) ||
    Object.keys(counted).length === 0
  ) {
    return json({
      ok: false,
      error: "A stocktake needs at least one counted product.",
    }, 400);
  }
  for (const v of Object.values(counted)) {
    const n = Number(v);
    if (!Number.isSafeInteger(n) || n < 0) {
      return json({
        ok: false,
        error: "Counted quantities cannot be negative.",
      }, 400);
    }
  }
  const missing = await requireLiveStore(db, ctx, storeId);
  if (missing) return json({ ok: false, error: missing }, 409);
  const lines: any[] = [];
  for (const [productId, qty] of Object.entries(counted)) {
    const stock = await stockRow(db, ctx, storeId, productId);
    if (!stock) {
      return json({
        ok: false,
        error: "Product is not stocked in the selected store.",
      }, 409);
    }
    lines.push({
      product_id: productId,
      counted_milliunits: Number(qty),
      system_milliunits: Number(stock.on_hand_milliunits ?? 0),
    });
  }
  const opId = crypto.randomUUID();
  const failed = await post(db, ctx, opId, {
    stock_operation: {
      id: opId,
      kind: "STOCKTAKE",
      status: "DRAFT",
      store_id: storeId,
      to_store_id: null,
      notes: str(body.notes) || null,
      created_by: ctx.userId,
      created_at: nowIso(),
      posted_at: null,
    },
    stock_movements: [],
    stocktake_lines: lines,
  });
  if (failed) return failed;
  return json({ ok: true, operation: await loadOperation(db, ctx, opId) });
}

export async function confirmStocktake(db: any, ctx: Ctx, body: any) {
  const opId = str(body.operation_id);
  if (!opId) {
    return json({ ok: false, error: "Stocktake id is required." }, 400);
  }
  const { error } = await db.rpc("pos_confirm_stocktake", {
    p_customer: ctx.customerId,
    p_actor: ctx.userId,
    p_operation_id: opId,
  });
  if (error) return failure(error.message);
  return json({ ok: true, operation: await loadOperation(db, ctx, opId) });
}

export async function cancelStocktake(db: any, ctx: Ctx, body: any) {
  const opId = str(body.operation_id);
  if (!opId) {
    return json({ ok: false, error: "Stocktake id is required." }, 400);
  }
  const current = await loadOperation(db, ctx, opId);
  if (!current) {
    return json({ ok: false, error: "Stock operation not found." }, 409);
  }
  const op = current.stock_operation;
  if (op.kind !== "STOCKTAKE") {
    return json({
      ok: false,
      error: "Only a stocktake can be cancelled this way.",
    }, 409);
  }
  if (op.status !== "DRAFT") {
    return json({
      ok: false,
      error: "Only a draft stocktake can be cancelled.",
    }, 409);
  }
  const failed = await post(db, ctx, opId, {
    stock_operation: { ...op, status: "CANCELLED" },
    stock_movements: [],
    stocktake_lines: [],
  });
  if (failed) return failed;
  await audit(
    db,
    ctx.customerId,
    ctx.userId,
    "STOCKTAKE_CANCELLED",
    `stocktake ${opId}`,
  );
  return json({ ok: true });
}

export async function listStockMovements(db: any, ctx: Ctx, body: any) {
  const limit = Math.min(
    Math.max(Number(body.limit) || 200, 1),
    MAX_MOVEMENTS,
  );
  const offset = Math.max(Number(body.offset) || 0, 0);
  let q = db.from("stock_movements").select("*")
    .eq("customer_id", ctx.customerId);
  if (str(body.store_id)) q = q.eq("store_id", str(body.store_id));
  if (str(body.product_id)) q = q.eq("product_id", str(body.product_id));
  if (str(body.kind)) q = q.eq("kind", str(body.kind));
  if (str(body.from)) q = q.gte("occurred_at", str(body.from));
  if (str(body.to)) q = q.lt("occurred_at", str(body.to));
  const { data, error } = await q
    .order("occurred_at", { ascending: false })
    .order("cloud_seq", { ascending: false })
    .range(offset, offset + limit - 1);
  if (error) throw new Error(error.message);
  const rows = (data ?? []).map((m: any) => cleanForCtx(m, ctx));
  const operationIds = [
    ...new Set(rows.map((r: any) => r.operation_id).filter(Boolean)),
  ];
  if (operationIds.length) {
    const ops = await db.from("stock_operations")
      .select("id,source_kind,source_id")
      .eq("customer_id", ctx.customerId).in("id", operationIds);
    if (ops.error) throw new Error(ops.error.message);
    const kinds = new Map(
      (ops.data ?? []).map((o: any) => [o.id, o.source_kind]),
    );
    for (const row of rows) row.source_kind = kinds.get(row.operation_id);
    await hydrateFakturContext(db, ctx, rows, ops.data ?? []);
  }
  await hydrateSaleContext(db, ctx, rows);
  const users = await db.from("pos_users").select("id, username")
    .eq("customer_id", ctx.customerId)
    .in("id", [...new Set(rows.map((r: any) => r.created_by).filter(Boolean))]);
  const userNames = new Map(
    (users.data ?? []).map((u: any) => [u.id, u.username]),
  );
  for (const r of rows) r.created_by_name = userNames.get(r.created_by) ?? null;
  return json({ ok: true, movements: rows });
}

// Same read-time decoration as the native repository: a sale-linked
// movement carries the counterparty name, billed quantity and line pricing.
async function hydrateSaleContext(db: any, ctx: Ctx, rows: any[]) {
  const saleIds = [
    ...new Set(rows.filter((r) => r.sale_id).map((r) => r.sale_id)),
  ];
  if (saleIds.length === 0) return;
  const itemIds = [
    ...new Set(rows.filter((r) => r.sale_item_id).map((r) => r.sale_item_id)),
  ];
  const [sales, items] = await Promise.all([
    db.from("sales").select("id, customer_name, credit_customer_id")
      .eq("customer_id", ctx.customerId).in("id", saleIds),
    itemIds.length
      ? db.from("sale_items")
        .select(
          "id, quantity_text, unit_price_snapshot_minor_units, line_total_minor_units",
        )
        .eq("customer_id", ctx.customerId).in("id", itemIds)
      : Promise.resolve({ data: [], error: null }),
  ]);
  if (sales.error || items.error) return;
  const creditIds = [
    ...new Set(
      (sales.data ?? []).map((s: any) => s.credit_customer_id).filter(Boolean),
    ),
  ];
  const names = new Map<string, string>();
  if (creditIds.length) {
    const pc = await db.from("pos_customers").select("id, name")
      .eq("customer_id", ctx.customerId).in("id", creditIds);
    for (const c of pc.data ?? []) names.set(c.id, c.name);
  }
  const saleById = new Map<string, any>(
    (sales.data ?? []).map((s: any) => [s.id, s]),
  );
  const itemById = new Map<string, any>(
    (items.data ?? []).map((i: any) => [i.id, i]),
  );
  for (const r of rows) {
    const sale = r.sale_id ? saleById.get(r.sale_id) : null;
    if (!sale) continue;
    r.partner_name = (sale.credit_customer_id &&
      names.get(sale.credit_customer_id)) || sale.customer_name || null;
    const item = r.sale_item_id ? itemById.get(r.sale_item_id) : null;
    if (item) {
      r.quantity_text = item.quantity_text ?? null;
      r.unit_price_minor_units = item.unit_price_snapshot_minor_units ?? null;
      r.line_total_minor_units = item.line_total_minor_units ?? null;
    }
  }
}

// The same for a faktur: its customer, and the item's price when the faktur
// has one price for it.
async function hydrateFakturContext(
  db: any,
  ctx: Ctx,
  rows: any[],
  ops: any[],
) {
  const orderOf = new Map<string, string>(
    ops.filter((o) => o.source_kind === "BULK_ORDER_RESERVE" && o.source_id)
      .map((o) => [o.id, o.source_id]),
  );
  if (!orderOf.size) return;
  const orderIds = [...new Set(orderOf.values())];
  const [orders, lines] = await Promise.all([
    db.from("bulk_orders").select("id, pos_customer_id")
      .eq("customer_id", ctx.customerId).in("id", orderIds),
    db.from("bulk_order_lines").select(
      "order_id, product_id, unit_price_minor_units, unit_factor_milliunits",
    ).eq("customer_id", ctx.customerId).in("order_id", orderIds)
      .is("deleted_at", null),
  ]);
  if (orders.error || lines.error) return;
  const buyers = (orders.data ?? []).map((o: any) => o.pos_customer_id);
  const pc = await db.from("pos_customers").select("id, name")
    .eq("customer_id", ctx.customerId).in("id", [...new Set(buyers)]);
  const names = new Map<string, string>(
    (pc.data ?? []).map((c: any) => [c.id, c.name]),
  );
  const buyerOf = new Map<string, string>(
    (orders.data ?? []).map((o: any) => [o.id, o.pos_customer_id]),
  );
  for (const r of rows) {
    const order = orderOf.get(r.operation_id);
    if (!order) continue;
    r.partner_name = names.get(buyerOf.get(order) ?? "") ?? null;
    const own = (lines.data ?? []).filter((l: any) =>
      l.order_id === order && l.product_id === r.product_id
    );
    const [price, factor] = [
      Number(own[0]?.unit_price_minor_units),
      Number(own[0]?.unit_factor_milliunits),
    ];
    if (
      !own.length ||
      own.some((l: any) =>
        Number(l.unit_price_minor_units) !== price ||
        Number(l.unit_factor_milliunits) !== factor
      )
    ) continue;
    r.unit_price_minor_units = price;
    r.line_total_minor_units = Math.round(
      price * Number(r.quantity_milliunits) / factor,
    );
  }
}

export async function listStockOperations(db: any, ctx: Ctx, body: any) {
  const limit = Math.min(
    Math.max(Number(body.limit) || 100, 1),
    MAX_OPERATIONS,
  );
  const { data, error } = await db.from("stock_operations").select("*")
    .eq("customer_id", ctx.customerId)
    .order("created_at", { ascending: false })
    .limit(limit);
  if (error) throw new Error(error.message);
  const ops = data ?? [];
  const ids = ops.map((o: any) => o.id);
  const [lines, moves] = ids.length
    ? await Promise.all([
      allRows(
        () =>
          db.from("stocktake_lines").select("*")
            .eq("customer_id", ctx.customerId).in("operation_id", ids)
            .order("operation_id"),
        "product_id",
      ),
      allRows(() =>
        db.from("stock_movements").select("*")
          .eq("customer_id", ctx.customerId).in("operation_id", ids)
      ),
    ])
    : [[], []];
  const group = (rows: any[]) => {
    const m = new Map<string, any[]>();
    for (const r of rows) {
      const list = m.get(r.operation_id) ?? [];
      list.push(cleanForCtx(r, ctx));
      m.set(r.operation_id, list);
    }
    return m;
  };
  const linesBy = group(lines);
  const movesBy = group(moves);
  return json({
    ok: true,
    operations: ops.map((o: any) => ({
      stock_operation: clean(o),
      stocktake_lines: linesBy.get(o.id) ?? [],
      stock_movements: movesBy.get(o.id) ?? [],
    })),
  });
}

export async function listLowStock(db: any, ctx: Ctx, body: any) {
  const data = await allRows(() => {
    const q = db.from("store_inventory")
      .select("store_id, product_id, on_hand_milliunits, reorder_milliunits")
      .eq("customer_id", ctx.customerId).is("deleted_at", null);
    return str(body.store_id) ? q.eq("store_id", str(body.store_id)) : q;
  });
  const low = data.filter((r: any) =>
    Number(r.on_hand_milliunits) <= Number(r.reorder_milliunits)
  ).sort((a: any, b: any) =>
    (Number(a.on_hand_milliunits) - Number(a.reorder_milliunits)) -
    (Number(b.on_hand_milliunits) - Number(b.reorder_milliunits))
  );
  if (low.length === 0) return json({ ok: true, items: [] });
  const storeIds = [...new Set(low.map((r: any) => r.store_id))];
  const [stores, products] = await Promise.all([
    db.from("stores").select("id, name").eq("customer_id", ctx.customerId)
      .in("id", storeIds).is("deleted_at", null),
    allRows(() =>
      db.from("pos_products").select("*").eq("customer_id", ctx.customerId)
    ),
  ]);
  if (stores.error) throw new Error(stores.error.message);
  const storeName = new Map<string, string>(
    (stores.data ?? []).map((s: any) => [s.id, s.name]),
  );
  const productById = new Map<string, any>(
    products.map((p: any) => [
      p.id,
      clean(ctx.canSeeCosts ? p : stripCostFields({ ...p })),
    ]),
  );
  const byProduct = new Map<string, any>();
  for (const r of low) {
    if (!storeName.has(r.store_id)) continue;
    const product = productById.get(r.product_id);
    if (!product) continue;
    const entry = byProduct.get(r.product_id) ??
      { product, stocks: [] as any[] };
    entry.stocks.push({
      store_id: r.store_id,
      store_name: storeName.get(r.store_id),
      on_hand_milliunits: Number(r.on_hand_milliunits),
      reorder_milliunits: Number(r.reorder_milliunits),
    });
    byProduct.set(r.product_id, entry);
  }
  return json({ ok: true, items: [...byProduct.values()] });
}
