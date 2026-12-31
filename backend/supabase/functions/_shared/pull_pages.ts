// Reads the shop's rows page by page, for `sync` (devices) and for the backup
// of `pos-api` (browser).

// Operational tables a pull may read, keyed by the name the client uses. A
// push cannot touch them: it only appends to `sync_mirror` and lets
// pos_sync_apply decide.
//
// `users` is `pos_users` behind an EXPLICIT column list. Sign-in is verified
// offline against the local PBKDF2 hash, so the salt/hash have to travel or a
// till that never created the account can never sign it in. The row is only
// released to a device holding a valid signed license for the same tenant —
// the same trust boundary the till's own SQLite file already sits behind — and
// `token_version` (nor any column added later) does not leak with it.
export const PULL_TABLES: Record<
  string,
  { from: string; select: string; keys?: string[]; ownerOnly?: boolean }
> = {
  users: {
    from: "pos_users",
    select:
      "id, username, role, active, pw_salt, pw_hash, permissions, is_demo, deleted_at, created_at, updated_at, received_at",
  },
  // Saved names are read off the till's own screen, so the browser's edits have
  // to reach it. `updated_at` is what the device compares to decide which of
  // its copy and the cloud's is stale. `bought_price_minor_units` is the
  // inventory-foundation cost column; without it a pulled product would lose
  // its cost price on every device.
  products: {
    from: "pos_products",
    select:
      "id, name, code, category, unit, pack_units_json, selling_price_minor_units, discount_price_minor_units, bought_price_minor_units, workers_price_minor_units, avg_cost_mm, is_active, created_at, updated_at, received_at",
  },
  // Inventory foundation: stores and per-store stock. Both are mutable
  // master data, read straight through like the picklist tables.
  stores: { from: "stores", select: "*" },
  store_inventory: { from: "store_inventory", select: "*" },
  // Product photos: one row per (customer, product), base64 JPEG in
  // image_data. Pulled like any other mutable master row so a photo taken on
  // one device reaches the rest of the shop's catalogue.
  product_images: {
    from: "product_images",
    select: "*",
    // No `id` column: the row is keyed by (product_id, image_id).
    keys: ["product_id", "image_id"],
  },
  // Product categories: mutable master data the shop edits after creating
  // (rename/archive). Pulled like the other master rows so a category created
  // on one device reaches the rest of the shop's catalogue.
  product_categories: { from: "product_categories", select: "*" },
  shifts: { from: "shifts", select: "*" },
  sales: { from: "sales", select: "*" },
  sale_items: { from: "sale_items", select: "*" },
  // Mixed-payment tenders (cash/bank collected, loan outstanding). Children
  // of the sale aggregate; pushed inside the sale payload, pulled as rows.
  sale_payments: { from: "sale_payments", select: "*" },
  // Collect-later ledger: append-only PICKUP/CANCEL rows against a sale
  // line. CANCEL rows carry the refund that actually left (cash/bank) or the
  // debt credit (loan); they are never updated or deleted.
  sale_pickups: { from: "sale_pickups", select: "*" },
  // Bulk orders: the mutable order header, its lines (children of the
  // order aggregate, pulled so consumers see the same shape), and the
  // append-only take/payment ledgers.
  bulk_orders: {
    from: "bulk_orders",
    select:
      "customer_id, id, pos_customer_id, order_no, store_id, status, note, created_by, created_at, updated_at, checked_at, checked_by, released_at, released_by, cancelled_at, cancelled_by, received_at, paid_step_at, paid_step_by, front_balance_minor_units, discount_on, archived_at, archived_by, rest_moved_at, rest_moved_by",
  },
  bulk_order_lines: { from: "bulk_order_lines", select: "*" },
  bulk_order_takes: { from: "bulk_order_takes", select: "*" },
  bulk_order_payments: { from: "bulk_order_payments", select: "*" },
  bulk_order_cancels: { from: "bulk_order_cancels", select: "*" },
  // Shop print header: one mutable row per tenant.
  shop_profile: { from: "shop_profile", select: "*" },
  // Applied movements are the authoritative cross-device stock feed. Rejected
  // deductions stay in the owner conflict queue and never move a balance.
  stock_movements: {
    from: "stock_movements",
    select:
      "id, sale_id, sale_item_id, operation_id, kind, store_id, product_id, quantity_milliunits, unit_cost_mm, occurred_at, created_at, created_by, cloud_seq, status, received_at",
  },
  // Non-sale stock operations (adjustments, transfers, stocktakes) and the
  // count lines a stocktake captured. Operation headers are mutable across
  // the DRAFT -> POSTED/CANCELLED lifecycle; lines and movements are ledger.
  stock_operations: { from: "stock_operations", select: "*" },
  stocktake_lines: {
    from: "stocktake_lines",
    select: "*",
    // No `id` column: the row is keyed by (operation_id, product_id).
    keys: ["operation_id", "product_id"],
  },
  // Procurement: supplier directory, orders with their lines, and posted
  // receipts. Receipt lines ride the receipt aggregate on upload but are
  // also exposed so pull consumers see the same shape.
  suppliers: { from: "suppliers", select: "*" },
  purchase_orders: { from: "purchase_orders", select: "*" },
  purchase_order_lines: { from: "purchase_order_lines", select: "*" },
  purchase_receipts: { from: "purchase_receipts", select: "*" },
  purchase_receipt_lines: { from: "purchase_receipt_lines", select: "*" },
  // Direct purchases: posted buy-and-stock transactions with no order.
  // Lines ride the purchase aggregate on upload and are also exposed for
  // pull consumers, same shape as receipts.
  direct_purchases: { from: "direct_purchases", select: "*" },
  direct_purchase_lines: { from: "direct_purchase_lines", select: "*" },
  inventory_sync_conflicts: {
    from: "inventory_sync_conflicts",
    select:
      "id, movement_id, sale_id, sale_item_id, kind, store_id, product_id, requested_milliunits, available_milliunits, reason_code, details, status, resolution_note, resolved_by, resolved_at, counted_on_hand_milliunits, created_at, received_at",
  },
  inventory_stock_adjustments: {
    from: "inventory_stock_adjustments",
    select:
      "id, conflict_id, movement_id, sale_id, sale_item_id, store_id, product_id, previous_on_hand_milliunits, counted_on_hand_milliunits, adjustment_seq, resolution_note, created_by, created_at, received_at",
  },
  cash_movements: { from: "cash_movements", select: "*" },
  void_requests: { from: "void_requests", select: "*" },
  // Without `wanted` and `base`: a purchase has costs in it.
  action_requests: {
    from: "action_requests",
    select:
      "id, action, target_type, target_id, line, asked_by, asked_at, status, decided_by, decided_at, note, created_at, updated_at, received_at",
  },
  // Warehouse Picklists (Digital Fulfillment): independent of the ledger, so
  // their own mirror tables read straight through with no column masking.
  picklists: { from: "picklists", select: "*" },
  picklist_items: { from: "picklist_items", select: "*" },
  // Customer credit: the receivables directory (mutable) and the
  // append-only repayment ledger.
  pos_customers: { from: "pos_customers", select: "*" },
  credit_repayments: { from: "credit_repayments", select: "*" },
  // sale-edit ledger: the immutable revisions and the signed
  // payment deltas, so every till keeps the old sale version viewable.
  sale_revisions: { from: "sale_revisions", select: "*" },
  sale_payment_changes: { from: "sale_payment_changes", select: "*" },
  // Purchase-edit revisions and the workers' pay ledger pull
  // as plain rows, same shape as sale_revisions / credit_repayments.
  purchase_revisions: { from: "purchase_revisions", select: "*" },
  workers_pay_entries: { from: "workers_pay_entries", select: "*" },
  // The owner's bulk-order customer list and fixed prices pull
  // as plain rows like pos_customers.
  bulk_customers: { from: "bulk_customers", select: "*" },
  // The app stopped asking for it in Dec 2026. A device that is updated later
  // still does, and one refused table ends its whole pull: never remove a
  // table from this list.
  bulk_customer_prices: { from: "bulk_customer_prices", select: "*" },
  faktur_cities: { from: "faktur_cities", select: "*" },
  // Salesman. The bought price is the owner's secret: a licence alone never
  // gets it, only a device where an owner is signed in (see pull).
  salesman_item_costs: {
    from: "salesman_item_costs",
    select: "id, bought_price_minor_units, updated_by, updated_at, received_at",
    ownerOnly: true,
  },
  salesman_items: { from: "salesman_items", select: "*" },
  salesman_customers: { from: "salesman_customers", select: "*" },
  salesman_sales: { from: "salesman_sales", select: "*" },
  salesman_payments: { from: "salesman_payments", select: "*" },
  salesman_returns: { from: "salesman_returns", select: "*" },
  salesman_adjustments: { from: "salesman_adjustments", select: "*" },
};

export function isValidCursor(cursor: Record<string, any>): boolean {
  // The cursor is interpolated into a PostgREST `.or(...)` expression, which
  // parses commas, parentheses and dots — every value is quoted by
  // pgrstQuote before it touches the query string, and BOTH halves are
  // validated against their real shapes first, so a crafted cursor cannot
  // inject extra filter terms (or escape the tenant filter). Ids are NOT
  // restricted to the old [A-Za-z0-9_-] shape: the server itself mints ids
  // like 'inventory-conflict:<movement>' and 'si-sync-<uuid>-<uuid>' (81
  // chars), so the bound is length + no control characters instead.
  const cSeq = String(cursor.seq ?? "");
  const cAt = String(cursor.received_at ?? "");
  const sequenceCursor = cSeq !== "" && cAt === "" && cursor.id == null &&
    cursor.k == null;
  if (sequenceCursor) {
    if (!/^[0-9]{1,18}$/.test(cSeq)) {
      return false;
    }
  } else {
    const kObj = cursor.k;
    const kValid = kObj != null && typeof kObj === "object" &&
      Object.values(kObj as Record<string, unknown>).every(isCursorValue);
    if (
      !/^[0-9T:.+\-]{10,40}Z?$/.test(cAt) ||
      Number.isNaN(Date.parse(cAt)) ||
      (!isCursorValue(cursor.id) && !kValid)
    ) {
      return false;
    }
  }
  return true;
}

/// A row is stamped when its transaction STARTS but appears when it commits, so
/// a slow writer can surface a row older than one already handed out. The last
/// page therefore never moves the cursor past the newest [SETTLE]: those
/// rows are simply sent again (every applier is idempotent) until they settle.
export const SETTLE = { ms: 15_000 };

export async function pullPage(
  db: any,
  customerId: string,
  t: string,
  cursor: Record<string, any> | null,
  since: string,
  pageLimit: number,
): Promise<
  {
    rows: any[];
    next_cursor: Record<string, unknown> | null;
    has_more: boolean;
  }
> {
  const spec = PULL_TABLES[t];
  const keys = spec.keys ?? ["id"];
  let q = db.from(spec.from).select(spec.select).eq(
    "customer_id",
    customerId,
  );
  if (t === "stock_movements") {
    const cSeq = String(cursor?.seq ?? "0");
    q = q.eq("status", "APPLIED").gt("cloud_seq", cSeq);
  } else if (cursor) {
    const cAt = String(cursor.received_at ?? "");
    const kObj = cursor.k;
    const kValues = kObj != null && typeof kObj === "object"
      ? kObj as Record<string, unknown>
      : null;
    const hasKeyset = kValues != null &&
      keys.every((key) => isCursorValue(kValues[key]));
    if (hasKeyset) {
      // {received_at, k:{<key>: value}} — the multi-key cursor this table
      // itself emitted on its last page.
      q = q.or(keysetFilter(cAt, keys, (key) => String(kValues![key])));
    } else if (keys.length === 1 && isCursorValue(cursor[keys[0]])) {
      // {received_at, id} — the shape single-key tables have always used.
      q = q.or(
        keysetFilter(cAt, keys, (key) => String(cursor[keys[0]])),
      );
    } else {
      // Shape mismatch — e.g. an old {received_at,id} cursor handed to a
      // multi-key table, or an id-less cursor. Restart at that
      // received_at with >= semantics: pages may repeat rows, but every
      // applier is an upsert, so duplicates converge and no row is lost.
      q = q.gte("received_at", cAt);
    }
  } else {
    q = q.gt("received_at", since);
  }
  const query = t === "stock_movements"
    ? q.order("cloud_seq", { ascending: true })
    : ["received_at", ...keys].reduce(
      (qq: any, col: string) => qq.order(col, { ascending: true }),
      q,
    );
  const { data, error } = await query.limit(pageLimit);
  if (error) throw new Error(`pull ${t}: ${error.message}`);
  const rows = data ?? [];
  const hasMore = rows.length === pageLimit;
  if (t === "stock_movements") {
    // cloud_seq is handed out under the tenant lock: already in commit order.
    const last = rows[rows.length - 1];
    return {
      rows,
      next_cursor: last ? { seq: String(last.cloud_seq) } : null,
      has_more: hasMore,
    };
  }
  const settled = Date.now() - SETTLE.ms;
  const last = hasMore
    ? rows[rows.length - 1]
    : rows.findLast((r: any) => !(Date.parse(r.received_at) > settled));
  return {
    rows,
    next_cursor: !last ? null : keys.length === 1
      ? {
        received_at: String(last.received_at),
        [keys[0]]: String(last[keys[0]]),
      }
      : {
        received_at: String(last.received_at),
        k: Object.fromEntries(keys.map((key) => [key, String(last[key])])),
      },
    has_more: hasMore,
  };
}

/// A cursor key value: any string the server itself can mint — ids like
/// 'inventory-conflict:<movement_id>', 'reconcile:<id>' or the 81-char
/// 'si-sync-<uuid>-<uuid>' — bounded by length and free of control
/// characters, which is everything PostgREST quoting cannot express anyway.
export function isCursorValue(value: unknown): value is string {
  if (typeof value !== "string" || value.length < 1 || value.length > 200) {
    return false;
  }
  for (const ch of value) {
    if (ch.charCodeAt(0) < 0x20) return false;
  }
  return true;
}

/// Quotes one value for interpolation into a PostgREST `.or(...)`/`.and(...)`
/// filter expression: wrapped in double quotes, with backslash and
/// double-quote backslash-escaped, so commas, parentheses, dots and quotes
/// inside the value are data, never syntax.
export function pgrstQuote(value: string): string {
  return `"${value.replace(/\\/g, "\\\\").replace(/"/g, '\\"')}"`;
}

/// The lexicographic keyset filter for `received_at` plus [keys]:
///   received_at > cAt
///   OR (received_at = cAt AND k1 > v1)
///   OR (received_at = cAt AND k1 = v1 AND k2 > v2) ...
/// Every cursor value goes through [pgrstQuote]; the tenant filter stays a
/// separate `.eq`, never inside this string.
export function keysetFilter(
  cAt: string,
  keys: string[],
  value: (key: string) => string,
): string {
  const ors = keys.map((_, i) => {
    const ands = [`received_at.eq.${pgrstQuote(cAt)}`];
    for (let j = 0; j < i; j++) {
      ands.push(`${keys[j]}.eq.${pgrstQuote(value(keys[j]))}`);
    }
    ands.push(`${keys[i]}.gt.${pgrstQuote(value(keys[i]))}`);
    return `and(${ands.join(",")})`;
  });
  return [`received_at.gt.${pgrstQuote(cAt)}`, ...ors].join(",");
}

/// Why this list of pages can not be read, or null when it can.
export function pagesError(pages: any[]): string | null {
  const names = pages.map((p) => String(p?.table ?? ""));
  if (
    pages.length === 0 || new Set(names).size !== names.length ||
    !names.every((t) => Object.hasOwn(PULL_TABLES, t))
  ) {
    return `pages must name each table once: ${
      Object.keys(PULL_TABLES).join(", ")
    }`;
  }
  for (const p of pages) {
    if (p.cursor == null) continue;
    if (typeof p.cursor !== "object" || !isValidCursor(p.cursor)) {
      return "Invalid cursor.";
    }
  }
  return null;
}

const PULL_MANY_ROWS = 2000;

/// The tables with rows, in the order asked. It stops after a table with more
/// pages (its children must wait) or once the answer is large; `next` then
/// names the first table not looked at. Check [pages] with [pagesError] first.
/// [smaller] holds the tables with big rows: at most so many of them a page.
export async function pullPages(
  db: any,
  opts: {
    customerId: string;
    pages: any[];
    limit?: unknown;
    owner: boolean;
    smaller?: Record<string, number>;
  },
): Promise<{ pages: any[]; next: string | null }> {
  const pageLimit = Math.min(Math.max(Number(opts.limit) || 1000, 1), 1000);
  const asked = opts.pages.filter((p) =>
    opts.owner || !PULL_TABLES[p.table].ownerOnly
  );

  // One query finds the tables with news; on a quiet round that is all.
  const { data, error } = await db.rpc("pos_sync_changed", {
    p_customer: opts.customerId,
    p_pages: asked.map((p) => {
      const keys = PULL_TABLES[p.table].keys ?? ["id"];
      const c = p.cursor ?? {};
      const values = keys.map((key) => keys.length === 1 ? c[key] : c.k?.[key]);
      return {
        table: p.table,
        from: PULL_TABLES[p.table].from,
        seq: p.table === "stock_movements" ? String(c.seq ?? "0") : null,
        at: c.received_at ?? null,
        // A cursor of another shape restarts at its time, like pullPage does.
        ...(values.every(isCursorValue) ? { keys, values } : {}),
      };
    }),
  });
  if (error) throw new Error(`pull_many: ${error.message}`);
  const changed = new Set<string>(data ?? []);

  const out: any[] = [];
  let total = 0;
  let next: string | null = null;
  for (const [i, p] of asked.entries()) {
    if (!changed.has(p.table)) continue;
    const page = await pullPage(
      db,
      opts.customerId,
      p.table,
      p.cursor ?? null,
      "1970-01-01T00:00:00Z",
      Math.min(pageLimit, opts.smaller?.[p.table] ?? pageLimit),
    );
    out.push({ table: p.table, ...page });
    total += page.rows.length;
    if (page.has_more || total >= PULL_MANY_ROWS) {
      next = asked[i + 1]?.table ?? null;
      break;
    }
  }
  return { pages: out, next };
}
