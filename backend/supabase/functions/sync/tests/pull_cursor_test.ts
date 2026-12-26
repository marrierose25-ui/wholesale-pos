// Pull cursor tests (SYNC-01 / SYNC-02): per-table key columns, the
// {received_at, k:{...}} multi-key cursor, PostgREST quoting of every cursor
// value, and acceptance of every id shape the server itself mints.
//
// No network: the database is an in-memory recording mock; the license is a
// real Ed25519 signature over the same canonical payload the gateway verifies.

import { assert, assertEquals, assertStringIncludes } from "jsr:@std/assert@1";

const { ed25519 } = await import(
  "https://esm.sh/@noble/curves@1.4.0/ed25519"
);
const secretKey = ed25519.utils.randomPrivateKey();
const pubHex = Array.from(ed25519.getPublicKey(secretKey))
  .map((b) => b.toString(16).padStart(2, "0")).join("");
Deno.env.set("SUPABASE_URL", "http://127.0.0.1:54321");
Deno.env.set(
  "SUPABASE_SERVICE_ROLE_KEY",
  "test-service-role-key-0123456789abcdef",
);
Deno.env.set("SYNC_LICENSE_PUBLIC_KEY", pubHex);

const { handleSyncRequest, PULL_TABLES } = await import("../index.ts");

type Row = Record<string, unknown>;

// --- Recording PostgREST-style mock ----------------------------------------
// Captures the exact `.or(...)` / `.gte(...)` / `.order(...)` calls the pull
// path builds, so tests can assert the filter STRING, not just the outcome.
class RecordingDb {
  licenses: Row[] = [{
    customer_id: "cust-1",
    activation_code: "ACT-1234",
    revoked_at: null,
    expires_at: null,
  }];
  seats: Row[] = [{
    id: "seat-1",
    activation_code: "ACT-1234",
    device_fingerprint: "fp-1",
    revoked_at: null,
  }];
  /** table -> rows served for a select. */
  rows: Record<string, Row[]> = {};
  /** (table, method, args) call log for the last from() chain. */
  calls: { table: string; method: string; args: unknown[] }[] = [];

  /** What `pos_sync_changed` answers, and what it was asked. */
  changed: string[] = [];
  asked: Row[] = [];

  rpc(fn: string, params: Record<string, unknown>) {
    if (fn === "pos_sync_changed") {
      this.asked = params.p_pages as Row[];
      return Promise.resolve({ data: this.changed, error: null });
    }
    if (fn === "rate_limit_hit") {
      return Promise.resolve({
        data: { allowed: true, retry_after_seconds: 0 },
        error: null,
      });
    }
    return Promise.resolve({
      data: null,
      error: { message: `unexpected rpc ${fn}` },
    });
  }

  from(table: string) {
    const self = this;
    const filters: ((r: Row) => boolean)[] = [];
    const api: any = {
      select(_cols?: string, _opts?: unknown) {
        self.calls.push({ table, method: "select", args: [] });
        return api;
      },
      eq(col: string, val: unknown) {
        self.calls.push({ table, method: "eq", args: [col, val] });
        filters.push((r) => r[col] === val);
        return api;
      },
      is(col: string, val: unknown) {
        self.calls.push({ table, method: "is", args: [col, val] });
        filters.push((r) => (val === null ? r[col] == null : r[col] === val));
        return api;
      },
      in(col: string, vals: unknown[]) {
        filters.push((r) => vals.includes(r[col]));
        return api;
      },
      // gt/gte/or are RECORDED but not applied: the tests assert the filter
      // string itself, and applying it would need a real PostgREST parser.
      gt(col: string, val: unknown) {
        self.calls.push({ table, method: "gt", args: [col, val] });
        return api;
      },
      gte(col: string, val: unknown) {
        self.calls.push({ table, method: "gte", args: [col, val] });
        return api;
      },
      or(expr: string) {
        self.calls.push({ table, method: "or", args: [expr] });
        return api;
      },
      order(col: string, opts?: { ascending?: boolean }) {
        self.calls.push({
          table,
          method: "order",
          args: [col, opts?.ascending],
        });
        return api;
      },
      limit(_n: number) {
        return api;
      },
      maybeSingle() {
        return api._exec(true);
      },
      single() {
        return api._exec(true);
      },
      then(resolve: any, reject?: any) {
        return api._exec(false).then(resolve, reject);
      },
      _exec(single: boolean) {
        const source = table === "licenses"
          ? self.licenses
          : table === "device_registrations"
          ? self.seats
          : (self.rows[table] ?? []);
        const matched = source.filter((r) => filters.every((f) => f(r)));
        return Promise.resolve({
          data: single ? (matched[0] ?? null) : matched,
          error: null,
        });
      },
    };
    return api;
  }

  /** The `.or(...)` expression captured for [table], or null. */
  orExpr(table: string): string | null {
    const hit = this.calls.find((c) => c.table === table && c.method === "or");
    return hit ? String(hit.args[0]) : null;
  }

  orders(table: string): string[] {
    return this.calls.filter((c) => c.table === table && c.method === "order")
      .map((c) => String(c.args[0]));
  }
}

function b64u(bytes: Uint8Array): string {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}
function canonicalJson(v: any): string {
  if (Array.isArray(v)) return "[" + v.map(canonicalJson).join(",") + "]";
  if (v && typeof v === "object") {
    return "{" + Object.keys(v).sort()
      .map((k) => JSON.stringify(k) + ":" + canonicalJson(v[k])).join(",") +
      "}";
  }
  return JSON.stringify(v);
}

async function makeLicense() {
  const payload = {
    format: "wholesale-pos-license",
    version: 2,
    product: "wholesale_pos",
    entitlements: ["pos"],
    activation_code: "ACT-1234",
    customer_id: "cust-1",
    device_fingerprint: "fp-1",
    issued_at: new Date(Date.now() - 86400000).toISOString().replace(
      /\.\d{3}Z$/,
      "Z",
    ),
    expires_at: new Date(Date.now() + 86400000 * 300).toISOString().replace(
      /\.\d{3}Z$/,
      "Z",
    ),
  };
  const bytes = new TextEncoder().encode(canonicalJson(payload));
  const sig = ed25519.sign(bytes, secretKey);
  return `${b64u(bytes)}.${b64u(sig)}`;
}

function post(body: unknown) {
  return new Request("http://localhost/sync", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
}

async function pull(
  db: RecordingDb,
  table: string,
  extra: Record<string, unknown> = {},
) {
  const res = await handleSyncRequest(
    post({
      action: "pull",
      license: await makeLicense(),
      tables: [table],
      ...extra,
    }),
    db,
  );
  return { status: res.status, body: await res.json() };
}

const MIGRATIONS_DIR = new URL("../../../migrations/", import.meta.url);

/// Column names declared by the LAST `CREATE TABLE` for [table] across the
/// migration chain (later files win, same rule as the replay).
async function tableColumns(table: string): Promise<Set<string>> {
  const files = [];
  for await (const entry of Deno.readDir(MIGRATIONS_DIR)) {
    if (entry.isFile && entry.name.endsWith(".sql")) files.push(entry.name);
  }
  files.sort();
  let found: string | null = null;
  for (const name of files) {
    const sql = await Deno.readTextFile(
      new URL(name, MIGRATIONS_DIR),
    );
    const re = new RegExp(
      `CREATE TABLE(?: IF NOT EXISTS)? (?:"?public"?\\.)?"?${table}"?\\s*\\(([\\s\\S]*?)\\n\\);`,
      "g",
    );
    let m: RegExpExecArray | null;
    while ((m = re.exec(sql)) !== null) found = m[1];
  }
  assert(found !== null, `no CREATE TABLE found for ${table}`);
  const cols = new Set<string>();
  for (const line of found!.split("\n")) {
    const cm = line.match(/^\s*"?([a-zA-Z_][a-zA-Z0-9_]*)"?\s/);
    if (cm) cols.add(cm[1]);
  }
  // Columns can also arrive later via ALTER TABLE ... ADD COLUMN — the same
  // chain order applies, so scan every file for additions to this table.
  const alterRe = new RegExp(
    `ALTER TABLE (?:"?public"?\\.)?"?${table}"?\\s+([^;]+);`,
    "g",
  );
  const addRe = /ADD COLUMN(?: IF NOT EXISTS)?\s+"?([a-zA-Z_][a-zA-Z0-9_]*)"?/g;
  for (const name of files) {
    const sql = await Deno.readTextFile(new URL(name, MIGRATIONS_DIR));
    let am: RegExpExecArray | null;
    while ((am = alterRe.exec(sql)) !== null) {
      let cm: RegExpExecArray | null;
      addRe.lastIndex = 0;
      while ((cm = addRe.exec(am[1])) !== null) cols.add(cm[1]);
    }
  }
  return cols;
}

// ---------------------------------------------------------------------------
// SYNC-01 (a): every order/key column a pull uses must exist in the schema.
// ---------------------------------------------------------------------------
Deno.test("pull: every PULL_TABLES order/key column exists in the migrations", async () => {
  for (const [name, spec] of Object.entries(PULL_TABLES)) {
    const cols = await tableColumns(spec.from);
    if (name === "stock_movements") {
      // The movement feed pages by cloud_seq, not the keyset cursor.
      assert(cols.has("cloud_seq"), `${spec.from} lacks cloud_seq`);
      continue;
    }
    assert(
      cols.has("received_at"),
      `${spec.from} lacks received_at (pull orders/filters by it)`,
    );
    for (const key of spec.keys ?? ["id"]) {
      assert(
        cols.has(key),
        `${spec.from} lacks cursor key column '${key}'`,
      );
    }
  }
});

Deno.test("pull: an app that is not updated yet still gets every table it asks for", () => {
  // CloudSyncPuller.tableOrder of the app the shop used before (Dec 23 2026).
  // It asks one by one and stops at the first refusal.
  const asked =
    `users products product_images product_categories stores store_inventory
    stock_operations stocktake_lines picklists picklist_items shifts
    pos_customers sales sale_items sale_pickups sale_payments
    sale_revisions sale_payment_changes bulk_orders bulk_order_lines
    bulk_order_takes bulk_order_payments faktur_cities bulk_customers
    bulk_customer_prices direct_purchases direct_purchase_lines
    stock_movements inventory_sync_conflicts inventory_stock_adjustments
    cash_movements credit_repayments void_requests shop_profile`.split(/\s+/);
  assertEquals(asked.filter((t) => !(t in PULL_TABLES)), []);
});

// ---------------------------------------------------------------------------
// SYNC-01 (b): multi-key cursor -> the expected PostgREST or() string.
// ---------------------------------------------------------------------------
Deno.test("pull: product_images pages by (received_at, product_id, image_id)", async () => {
  const db = new RecordingDb();
  db.rows.product_images = [{
    customer_id: "cust-1",
    product_id: "p-1",
    image_id: "primary",
    image_data: "aGk=",
    received_at: "2026-12-01T00:00:00Z",
  }];
  const { status, body } = await pull(db, "product_images", {
    cursor: {
      received_at: "2026-12-01T00:00:00Z",
      k: { product_id: "p-0", image_id: "img-9" },
    },
  });
  assertEquals(status, 200);
  assertEquals(
    db.orExpr("product_images"),
    'received_at.gt."2026-12-01T00:00:00Z",' +
      'and(received_at.eq."2026-12-01T00:00:00Z",product_id.gt."p-0"),' +
      'and(received_at.eq."2026-12-01T00:00:00Z",product_id.eq."p-0",' +
      'image_id.gt."img-9")',
  );
  assertEquals(db.orders("product_images"), [
    "received_at",
    "product_id",
    "image_id",
  ]);
  // The emitted cursor carries the k map, not a flat id.
  assertEquals(body.next_cursor, {
    received_at: "2026-12-01T00:00:00Z",
    k: { product_id: "p-1", image_id: "primary" },
  });
});

Deno.test("pull: stocktake_lines pages by (received_at, operation_id, product_id)", async () => {
  const db = new RecordingDb();
  const { status } = await pull(db, "stocktake_lines", {
    cursor: {
      received_at: "2026-12-02T10:00:00+00:00",
      k: { operation_id: "op-1", product_id: "prod-7" },
    },
  });
  assertEquals(status, 200);
  assertEquals(
    db.orExpr("stocktake_lines"),
    'received_at.gt."2026-12-02T10:00:00+00:00",' +
      'and(received_at.eq."2026-12-02T10:00:00+00:00",operation_id.gt."op-1"),' +
      'and(received_at.eq."2026-12-02T10:00:00+00:00",operation_id.eq."op-1",' +
      'product_id.gt."prod-7")',
  );
  assertEquals(db.orders("stocktake_lines"), [
    "received_at",
    "operation_id",
    "product_id",
  ]);
});

Deno.test("pull: old {received_at,id} cursor on a multi-key table restarts with >=", async () => {
  const db = new RecordingDb();
  const { status } = await pull(db, "product_images", {
    cursor: { received_at: "2026-12-01T00:00:00Z", id: "whatever" },
  });
  assertEquals(status, 200);
  assertEquals(db.orExpr("product_images"), null);
  const gte = db.calls.find((c) =>
    c.table === "product_images" && c.method === "gte"
  );
  assert(gte !== undefined, "expected a received_at >= fallback");
  assertEquals(gte!.args, ["received_at", "2026-12-01T00:00:00Z"]);
});

// ---------------------------------------------------------------------------
// SYNC-01 (c): the old-shape cursor still works for an id table.
// ---------------------------------------------------------------------------
Deno.test("pull: {received_at,id} cursor still accepted for an id table", async () => {
  const db = new RecordingDb();
  const { status, body } = await pull(db, "users", {
    cursor: { received_at: "2026-11-01T00:00:00Z", id: "user-9" },
  });
  assertEquals(status, 200);
  assertEquals(
    db.orExpr("pos_users"),
    'received_at.gt."2026-11-01T00:00:00Z",' +
      'and(received_at.eq."2026-11-01T00:00:00Z",id.gt."user-9")',
  );
  assertEquals(body.ok, true);
});

// ---------------------------------------------------------------------------
// SYNC-02: every id shape the server mints survives quoting; injection does
// not. Values are asserted as the exact quoted PostgREST string.
// ---------------------------------------------------------------------------
const SERVER_MINTED_IDS = [
  "inventory-conflict:stock:3f6b2c1e-aaaa-bbbb-cccc-0123456789ab:deduct",
  "reconcile:3f6b2c1e-aaaa-bbbb-cccc-0123456789ab",
  "si-sync-3f6b2c1e-aaaa-bbbb-cccc-0123456789ab-0f1e2d3c4b5a6978",
];

for (const id of SERVER_MINTED_IDS) {
  Deno.test(`pull: server-minted id '${id.slice(0, 24)}…' is accepted`, async () => {
    const db = new RecordingDb();
    const { status } = await pull(db, "users", {
      cursor: { received_at: "2026-11-01T00:00:00Z", id },
    });
    assertEquals(status, 200);
    assertEquals(
      db.orExpr("pos_users"),
      `received_at.gt."2026-11-01T00:00:00Z",` +
        `and(received_at.eq."2026-11-01T00:00:00Z",id.gt."${id}")`,
    );
  });
}

Deno.test("pull: injection-shaped id is quoted, never interpreted", async () => {
  const db = new RecordingDb();
  const hostile = "x),customer_id.neq.(y";
  const { status } = await pull(db, "users", {
    cursor: { received_at: "2026-11-01T00:00:00Z", id: hostile },
  });
  assertEquals(status, 200);
  // The whole hostile string sits inside ONE quoted value: the or() grammar
  // sees data, not a second filter term.
  assertEquals(
    db.orExpr("pos_users"),
    'received_at.gt."2026-11-01T00:00:00Z",' +
      `and(received_at.eq."2026-11-01T00:00:00Z",id.gt."${hostile}")`,
  );
});

Deno.test("pull: quote and backslash inside an id are escaped exactly", async () => {
  const db = new RecordingDb();
  const { status } = await pull(db, "users", {
    cursor: { received_at: "2026-11-01T00:00:00Z", id: 'a"b\\c' },
  });
  assertEquals(status, 200);
  assertEquals(
    db.orExpr("pos_users"),
    'received_at.gt."2026-11-01T00:00:00Z",' +
      'and(received_at.eq."2026-11-01T00:00:00Z",id.gt."a\\"b\\\\c")',
  );
});

Deno.test("pull: 201-char id and control characters are rejected", async () => {
  for (const id of ["x".repeat(201), "has\u0007bell", "line\nbreak"]) {
    const { status, body } = await pull(new RecordingDb(), "users", {
      cursor: { received_at: "2026-11-01T00:00:00Z", id },
    });
    assertEquals(status, 400, `id ${JSON.stringify(id)} must be refused`);
    assertEquals(body.error, "Invalid cursor.");
  }
});

Deno.test("pull: missing id and k is still rejected", async () => {
  const { status, body } = await pull(new RecordingDb(), "users", {
    cursor: { received_at: "2026-11-01T00:00:00Z" },
  });
  assertEquals(status, 400);
  assertEquals(body.error, "Invalid cursor.");
});

// ---------------------------------------------------------------------------
// Salesman: the bought price needs an owner's live grant, not just a licence.
// ---------------------------------------------------------------------------
Deno.test("pull: salesman_item_costs only for a signed-in owner", async () => {
  for (
    const [role, grant, expected] of [
      ["OWNER", "g", 1],
      ["CASHIER", "g", 0],
      [null, "g", 0],
      ["OWNER", undefined, 0],
    ] as const
  ) {
    const db = new RecordingDb();
    db.rows.salesman_item_costs = [{
      customer_id: "cust-1",
      id: "i1",
      bought_price_minor_units: 90000,
      received_at: "2026-12-25T00:00:00Z",
    }];
    const rpc = db.rpc.bind(db);
    db.rpc = (fn: string, p: Record<string, unknown>) =>
      fn === "pos_resolve_actor_grant"
        ? Promise.resolve({ data: role ? [{ role }] : [], error: null }) as any
        : rpc(fn, p);
    const { status, body } = await pull(db, "salesman_item_costs", {
      actorGrant: grant,
    });
    assertEquals(status, 200);
    assertEquals(body.changes.salesman_item_costs.length, expected);
  }
  // No other table carries a bought price of the Salesman.
  for (const t of Object.keys(PULL_TABLES).filter((t) => /^salesman/.test(t))) {
    if (t === "salesman_item_costs") continue;
    for (const c of await tableColumns(t)) assert(!/bought|cost/.test(c), t);
  }
});

// ---------------------------------------------------------------------------
// pull_many: one request per round.
// ---------------------------------------------------------------------------
async function pullMany(db: RecordingDb, extra: Record<string, unknown>) {
  const res = await handleSyncRequest(
    post({ action: "pull_many", license: await makeLicense(), ...extra }),
    db,
  );
  return { status: res.status, body: await res.json() };
}
const row = (id: string, at = "2026-12-01T00:00:00Z") => ({
  customer_id: "cust-1",
  id,
  received_at: at,
});

Deno.test("pull_many: a quiet round reads no table at all", async () => {
  const db = new RecordingDb();
  db.rows.sales = [row("s-1")];
  const { body } = await pullMany(db, {
    pages: [
      {
        table: "sales",
        cursor: { received_at: "2026-12-01T00:00:00Z", id: "s-1" },
      },
      { table: "stock_movements", cursor: { seq: "7" } },
      { table: "salesman_item_costs" },
    ],
  });
  assertEquals(body, { ok: true, pages: [], next: null });
  assertEquals(db.calls.filter((c) => c.table === "sales"), []);
  // The bought prices are not even asked about without an owner's grant.
  assertEquals(db.asked, [
    {
      table: "sales",
      from: "sales",
      seq: null,
      at: "2026-12-01T00:00:00Z",
      keys: ["id"],
      values: ["s-1"],
    },
    { table: "stock_movements", from: "stock_movements", seq: "7", at: null },
  ]);
});

Deno.test("pull_many: a table with more pages holds back its children", async () => {
  const db = new RecordingDb();
  db.rows.sales = [row("s-1"), row("s-2")];
  db.rows.sale_items = [row("i-1")];
  db.rows.users = [row("u-1")];
  db.changed = ["pos_users", "users", "sales", "sale_items"];
  const { body } = await pullMany(db, {
    limit: 2,
    pages: [{ table: "shifts" }, { table: "sales" }, { table: "sale_items" }],
  });
  assertEquals(body.pages.length, 1);
  assertEquals(body.pages[0].table, "sales");
  assertEquals(body.pages[0].has_more, true);
  assertEquals(body.next, "sale_items");
});

Deno.test("pull_many: refuses unknown and repeated tables and bad cursors", async () => {
  for (
    const pages of [
      undefined,
      [],
      [{ table: "licenses" }],
      [{ table: "sales" }, { table: "sales" }],
      [{ table: "sales", cursor: { received_at: "x", id: "1" } }],
      [{ table: "sales", cursor: "1" }],
      [null],
    ]
  ) {
    const { status } = await pullMany(new RecordingDb(), { pages });
    assertEquals(status, 400, JSON.stringify(pages));
  }
});

Deno.test("pull: the cursor waits for slow writers before passing new rows", async () => {
  const db = new RecordingDb();
  const now = new Date().toISOString();
  db.rows.sales = [row("s-1"), row("s-2", now)];
  let { body } = await pull(db, "sales");
  assertEquals(body.changes.sales.length, 2);
  assertEquals(body.next_cursor.id, "s-1");
  db.rows.sales = [row("s-2", now)];
  body = (await pull(db, "sales")).body;
  assertEquals(body.next_cursor, null);
});
