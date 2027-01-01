// Regression tests for the sync gateway.
//
// Proves that a valid licensed device can NO LONGER turn a pushed payload
// into an owner-authorized transition: pos_void_sale / pos_approve_void /
// pos_reject_void must never be reachable from `push`, no matter what
// `voided_by` / `decided_by` the payload claims.

import { assertEquals } from "jsr:@std/assert@1";

// Env before module import (requireEnv runs at load time).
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

const { handleSyncRequest } = await import("../index.ts");

// The clean-up after a push runs by chance; keep it out of these tests.
Math.random = () => 1;

// --- Minimal PostgREST-style mock -----------------------------------------
type Row = Record<string, unknown>;
class MockDb {
  rpcCalls: { fn: string; params: Record<string, unknown> }[] = [];
  upserts: Row[] = [];
  mirrorRows: Row[] = [];
  licenses: Row[] = [];
  seats: Row[] = [];
  movementRows: Row[] = [];
  applyVerdicts = new Map<string, { status: string; error: string }>();
  applyResult: unknown = { applied: 1, rejected: 0, pending: 0 };
  applyError: string | null = null;

  rpc(fn: string, params: Record<string, unknown>) {
    this.rpcCalls.push({ fn, params });
    if (fn === "pos_sync_apply") {
      if (this.applyError) {
        return Promise.resolve({
          data: null,
          error: { message: this.applyError },
        });
      }
      // Mark staged rows APPLIED unless this test supplies the durable
      // server verdict for a specific entity (for example an inventory conflict).
      for (const r of this.mirrorRows) {
        const verdict = this.applyVerdicts.get(String(r.entity_id));
        r.apply_status = verdict?.status ?? "APPLIED";
        r.apply_error = verdict?.error ?? null;
      }
      return Promise.resolve({ data: this.applyResult, error: null });
    }
    if (fn === "rate_limit_hit") {
      // The durable limiter is covered by its own suite; here it must simply
      // allow so the push path under test is reached.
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
    let op: "select" | "upsert" | "update" | "insert" | null = null;
    let payload: Row | Row[] | null = null;
    let head = false;
    let selectedCols = "*";
    let limitN: number | null = null;
    const orders: { col: string; ascending: boolean }[] = [];
    const api: any = {
      select(cols?: string, opts?: { count?: string; head?: boolean }) {
        op = "select";
        selectedCols = cols ?? "*";
        head = opts?.head === true;
        return api;
      },
      update(row: Row) {
        op = "update";
        payload = row;
        return api;
      },
      upsert(row: Row, _opts?: unknown) {
        op = "upsert";
        payload = row;
        // Mirror upsert semantics: insert or merge on (customer_id,entity_type,entity_id).
        const existing = self.mirrorRows.find((r) =>
          r.customer_id === row.customer_id &&
          r.entity_type === row.entity_type &&
          r.entity_id === row.entity_id
        );
        if (existing && row.apply_status === undefined) {
          // ignoreDuplicates for ledger entities: keep first payload.
        } else if (existing) {
          Object.assign(existing, row);
        } else {
          const stored = {
            ...row,
            apply_status: row.apply_status ?? "PENDING",
            apply_error: null,
          };
          self.mirrorRows.push(stored);
        }
        return Promise.resolve({ data: null, error: null });
      },
      eq(col: string, val: unknown) {
        filters.push((r) => r[col] === val);
        return api;
      },
      gt(col: string, val: unknown) {
        filters.push((r) => Number(r[col]) > Number(val));
        return api;
      },
      order(col: string, opts?: { ascending?: boolean }) {
        orders.push({ col, ascending: opts?.ascending !== false });
        return api;
      },
      limit(n: number) {
        limitN = n;
        return api;
      },
      is(col: string, val: unknown) {
        filters.push((r) => (val === null ? r[col] == null : r[col] === val));
        return api;
      },
      in(col: string, vals: unknown[]) {
        filters.push((r) => vals.includes(r[col]));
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
        if (op === "upsert" || op === "update") {
          if (op === "update" && payload && !Array.isArray(payload)) {
            const matched = self.mirrorRows.filter((r) =>
              filters.every((f) => f(r))
            );
            for (const r of matched) Object.assign(r, payload);
          }
          return Promise.resolve({ data: null, error: null });
        }
        let rows: Row[] = [];
        if (table === "licenses") rows = self.licenses;
        else if (table === "device_registrations") rows = self.seats;
        else if (table === "sync_mirror") rows = self.mirrorRows;
        else if (table === "stock_movements") rows = self.movementRows;
        let matched = rows.filter((r) => filters.every((f) => f(r)));
        for (const order of orders) {
          matched = [...matched].sort((a, b) => {
            const av = a[order.col];
            const bv = b[order.col];
            const numeric = typeof av === "number" && typeof bv === "number";
            const cmp = numeric
              ? Number(av) - Number(bv)
              : String(av ?? "").localeCompare(String(bv ?? ""));
            return order.ascending ? cmp : -cmp;
          });
        }
        if (limitN != null) matched = matched.slice(0, limitN);
        if (op === "select" && selectedCols !== "*") {
          const cols = selectedCols.split(",").map((c) => c.trim());
          matched = matched.map((r) =>
            Object.fromEntries(cols.map((c) => [c, r[c]]))
          );
        }
        if (head) {
          return Promise.resolve({
            data: null,
            error: null,
            count: matched.length,
          });
        }
        const data = single ? (matched[0] ?? null) : matched;
        return Promise.resolve({ data, error: null });
      },
    };
    return api;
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

async function makeLicense(overrides: Record<string, unknown> = {}) {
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
    ...overrides,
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

function seededDb() {
  const db = new MockDb();
  db.licenses = [{
    customer_id: "cust-1",
    activation_code: "ACT-1234",
    revoked_at: null,
    expires_at: null,
  }];
  db.seats = [{
    id: "seat-1",
    activation_code: "ACT-1234",
    device_fingerprint: "fp-1",
    revoked_at: null,
  }];
  return db;
}

Deno.test("push: forged VOIDED sale never reaches pos_void_sale", async () => {
  const db = seededDb();
  const license = await makeLicense();
  const res = await handleSyncRequest(
    post({
      action: "push",
      license,
      entries: [{
        entryId: "e1",
        entityType: "sale",
        entityId: "sale-1",
        operation: "upsert",
        payload: {
          sale: {
            id: "sale-1",
            status: "VOIDED",
            voided_by: "owner-user-id",
            cashier_id: "cashier-1",
            receipt_number: "REC-1",
            payment_method: "CASH",
            device_id: "dev-1",
            shift_id: "sh-1",
            subtotal_minor_units: 1000,
            discount_minor_units: 0,
            total_minor_units: 1000,
            amount_paid_minor_units: 1000,
            change_minor_units: 0,
            created_at: "2026-01-01T00:00:00Z",
          },
          items: [{ id: "i1", line_total_minor_units: 1000 }],
        },
      }],
    }),
    db,
  );
  const body = await res.json();
  if (!body.ok) throw new Error(`push failed: ${JSON.stringify(body)}`);
  const privileged = db.rpcCalls.filter((c) =>
    ["pos_void_sale", "pos_approve_void", "pos_reject_void"].includes(c.fn)
  );
  if (privileged.length !== 0) {
    throw new Error(`privileged RPC called: ${JSON.stringify(privileged)}`);
  }
  // The entry is still staged/applied as DATA — nothing is silently lost.
  if (db.mirrorRows.length !== 1) {
    throw new Error("sale was not staged");
  }
});

Deno.test("push: forged APPROVED/REJECTED void_request never reaches decide RPCs", async () => {
  const db = seededDb();
  const license = await makeLicense();
  for (const [i, status] of ["APPROVED", "REJECTED"].entries()) {
    const res = await handleSyncRequest(
      post({
        action: "push",
        license,
        entries: [{
          entryId: `e${i}`,
          entityType: "void_request",
          entityId: `vr-${i}`,
          operation: "upsert",
          payload: {
            void_request: {
              id: `vr-${i}`,
              sale_id: "sale-1",
              status,
              decided_by: "owner-user-id",
              requested_by: "cashier-1",
              reason: "forged",
              created_at: "2026-01-01T00:00:00Z",
            },
          },
        }],
      }),
      db,
    );
    const body = await res.json();
    if (!body.ok) throw new Error(`push failed: ${JSON.stringify(body)}`);
  }
  const privileged = db.rpcCalls.filter((c) =>
    ["pos_void_sale", "pos_approve_void", "pos_reject_void"].includes(c.fn)
  );
  if (privileged.length !== 0) {
    throw new Error(`privileged RPC called: ${JSON.stringify(privileged)}`);
  }
  // Only pos_sync_apply may write — the data path. rate_limit_hit is the
  // abuse bound that guards every push and is expected to run first.
  const other = db.rpcCalls.filter((c) =>
    c.fn !== "pos_sync_apply" && c.fn !== "rate_limit_hit"
  );
  if (other.length !== 0) {
    throw new Error(`unexpected rpc: ${JSON.stringify(other)}`);
  }
});

Deno.test("push: ordinary sale creation still flows through pos_sync_apply", async () => {
  const db = seededDb();
  const license = await makeLicense();
  const res = await handleSyncRequest(
    post({
      action: "push",
      license,
      entries: [{
        entryId: "e1",
        entityType: "sale",
        entityId: "sale-9",
        operation: "upsert",
        payload: {
          sale: {
            id: "sale-9",
            status: "COMPLETED",
            cashier_id: "cashier-1",
            receipt_number: "REC-9",
            payment_method: "CASH",
            device_id: "dev-1",
            shift_id: "sh-1",
            subtotal_minor_units: 500,
            discount_minor_units: 0,
            total_minor_units: 500,
            amount_paid_minor_units: 500,
            change_minor_units: 0,
            created_at: "2026-01-01T00:00:00Z",
          },
          items: [{ id: "i1", line_total_minor_units: 500 }],
        },
      }],
    }),
    db,
  );
  const body = await res.json();
  if (!body.ok) throw new Error(`push failed: ${JSON.stringify(body)}`);
  if (!db.rpcCalls.some((c) => c.fn === "pos_sync_apply")) {
    throw new Error("pos_sync_apply was not invoked");
  }
});

Deno.test("push: a decided entry sent again brings the cloud's rows again", async () => {
  const db = seededDb();
  const row = (id: string, status: string) => ({
    customer_id: "cust-1",
    entity_type: "purchase_edit",
    entity_id: id,
    device_id: "fp-1",
    apply_status: status,
    apply_error: status === "REJECTED" ? "changed" : null,
    received_at: "2026-01-01T00:00:00Z",
  });
  db.mirrorRows = [
    row("no", "REJECTED"),
    row("yes", "APPLIED"),
    row("other", "APPLIED"),
  ];
  const res = await handleSyncRequest(
    post({
      action: "push",
      license: await makeLicense(),
      entries: ["no", "yes"].map((id) => ({
        entryId: id,
        entityType: "purchase_edit",
        entityId: id,
        operation: "upsert",
        payload: {},
      })),
    }),
    db,
  );
  await res.json();
  // A new received_at is what sends the rows again.
  const old = db.mirrorRows.filter((r: any) =>
    r.received_at === "2026-01-01T00:00:00Z"
  ).map((r: any) => r.entity_id);
  if (old.join() !== "other") throw new Error(JSON.stringify(db.mirrorRows));
});

Deno.test("push: a request taken back after it was sent is applied again", async () => {
  const db = seededDb();
  const license = await makeLicense();
  for (const status of ["PENDING", "TAKEN_BACK"]) {
    const res = await handleSyncRequest(
      post({
        action: "push",
        license,
        entries: [{
          entryId: status,
          entityType: "action_request",
          entityId: "ask-1",
          operation: "upsert",
          payload: { action_request: { id: "ask-1", status } },
        }],
      }),
      db,
    );
    await res.json();
  }
  const stored: any = db.mirrorRows[0];
  assertEquals(stored.payload.action_request.status, "TAKEN_BACK");
  assertEquals(db.rpcCalls.filter((c) => c.fn === "pos_sync_apply").length, 2);
});

Deno.test("push: a change from a phone whose clock is ahead counts from now", async () => {
  const db = seededDb();
  const sent = async (updated_at: string, sentAt?: string) => {
    await handleSyncRequest(
      post({
        action: "push",
        sentAt,
        license: await makeLicense(),
        entries: [{
          entryId: "e1",
          entityType: "product",
          entityId: "p-1",
          operation: "upsert",
          payload: { product: { name: "Sugar", updated_at } },
        }],
      }),
      db,
    );
    return (db.mirrorRows[0].payload as any).product.updated_at;
  };
  const at = (minutes: number) =>
    new Date(Date.now() + minutes * 60_000).toISOString();
  for (const fine of [at(-60), at(5)]) {
    if (await sent(fine) !== fine) throw new Error("a good time was changed");
  }
  const kept = Date.parse(await sent(at(120)));
  if (!(Math.abs(kept - Date.now()) <= 60_000)) {
    throw new Error("a time two hours ahead was kept");
  }
  // Made half an hour ago by a clock two hours ahead: sent again later it is
  // still half an hour old, and does not win from what came in between.
  const made = Date.parse(await sent(at(90), at(120)));
  if (!(Math.abs(made - Date.parse(at(-30))) <= 60_000)) {
    throw new Error("the time it was really made was lost");
  }
});

Deno.test("push: inventory conflict remains deferred, never applied", async () => {
  const db = seededDb();
  db.applyVerdicts.set("sale-conflict", {
    status: "PENDING",
    error: "INVENTORY_CONFLICT: stock:item-conflict:deduct",
  });
  const res = await handleSyncRequest(
    post({
      action: "push",
      license: await makeLicense(),
      entries: [{
        entryId: "conflict-entry",
        entityType: "sale",
        entityId: "sale-conflict",
        operation: "upsert",
        payload: {
          sale: { id: "sale-conflict", status: "COMPLETED" },
          items: [{ id: "item-conflict", stock_store_id: "store-direct" }],
        },
      }],
    }),
    db,
  );
  const body = await res.json();
  assertEquals(body.ok, true);
  assertEquals(body.deferred, 1);
  assertEquals(body.results[0].status, "deferred");
  assertEquals(
    body.results[0].error,
    "INVENTORY_CONFLICT: stock:item-conflict:deduct",
  );
  assertEquals(db.mirrorRows[0].apply_status, "PENDING");
});

Deno.test("pull: stock feed pages only applied tenant movements by sequence", async () => {
  const db = seededDb();
  const base = {
    sale_id: "sale-1",
    sale_item_id: "item-1",
    kind: "SALE_DEDUCTION",
    store_id: "store-direct",
    product_id: "product-1",
    quantity_milliunits: 1000,
    occurred_at: "2026-11-28T00:00:00Z",
    created_at: "2026-11-28T00:00:00Z",
    created_by: "cashier-1",
    received_at: "2026-11-28T00:00:00Z",
    internal_note: "must not be selected",
  };
  db.movementRows = [
    {
      ...base,
      id: "m1",
      customer_id: "cust-1",
      cloud_seq: 1,
      status: "APPLIED",
    },
    {
      ...base,
      id: "m2",
      customer_id: "cust-1",
      cloud_seq: 2,
      status: "REJECTED",
    },
    {
      ...base,
      id: "m3",
      customer_id: "cust-1",
      cloud_seq: 3,
      status: "APPLIED",
    },
    {
      ...base,
      id: "m4",
      customer_id: "cust-other",
      cloud_seq: 4,
      status: "APPLIED",
    },
    {
      ...base,
      id: "m5",
      customer_id: "cust-1",
      cloud_seq: 5,
      status: "APPLIED",
    },
  ];
  const first = await handleSyncRequest(
    post({
      action: "pull",
      license: await makeLicense(),
      tables: ["stock_movements"],
      limit: 2,
    }),
    db,
  );
  const firstBody = await first.json();
  assertEquals(first.status, 200);
  assertEquals(firstBody.has_more, true);
  assertEquals(firstBody.next_cursor, { seq: "3" });
  assertEquals(firstBody.changes.stock_movements.map((r: Row) => r.id), [
    "m1",
    "m3",
  ]);
  assertEquals(firstBody.changes.stock_movements[0].status, "APPLIED");
  assertEquals("customer_id" in firstBody.changes.stock_movements[0], false);
  assertEquals("internal_note" in firstBody.changes.stock_movements[0], false);

  const second = await handleSyncRequest(
    post({
      action: "pull",
      license: await makeLicense(),
      tables: ["stock_movements"],
      cursor: firstBody.next_cursor,
      limit: 2,
    }),
    db,
  );
  const secondBody = await second.json();
  assertEquals(second.status, 200);
  assertEquals(secondBody.has_more, false);
  assertEquals(secondBody.next_cursor, { seq: "5" });
  assertEquals(secondBody.changes.stock_movements.map((r: Row) => r.id), [
    "m5",
  ]);
});

Deno.test("pull: malformed movement sequence cursor is rejected", async () => {
  const db = seededDb();
  const res = await handleSyncRequest(
    post({
      action: "pull",
      license: await makeLicense(),
      tables: ["stock_movements"],
      cursor: { seq: "1,status.eq.REJECTED" },
    }),
    db,
  );
  assertEquals(res.status, 400);
  assertEquals((await res.json()).error, "Invalid cursor.");
});

Deno.test("push: invalid license is rejected before any staging", async () => {
  const db = seededDb();
  const res = await handleSyncRequest(
    post({
      action: "push",
      license: "forged.license",
      entries: [{
        entryId: "e",
        entityType: "sale",
        entityId: "s",
        operation: "upsert",
        payload: {},
      }],
    }),
    db,
  );
  if (res.status !== 401) throw new Error(`expected 401, got ${res.status}`);
  if (db.mirrorRows.length !== 0) throw new Error("rows staged without auth");
});

// A database failure during apply is logged server-side; the device
// receives a generic code, never the raw Postgres text.
Deno.test("push: raw database errors are never returned to the device", async () => {
  const db = seededDb();
  db.applyError =
    'duplicate key value violates unique constraint "sales_pkey" DETAIL: Key (id)=(sale-9)';
  const license = await makeLicense();
  const originalError = console.error;
  console.error = () => {};
  let text: string;
  try {
    const res = await handleSyncRequest(
      post({
        action: "push",
        license,
        entries: [{
          entryId: "e1",
          entityType: "cash_movement",
          entityId: "cm-1",
          operation: "upsert",
          payload: {
            cash_movement: {
              id: "cm-1",
              type: "DEPOSIT",
              amount_minor_units: 1,
            },
          },
        }],
      }),
      db,
    );
    text = await res.text();
  } finally {
    console.error = originalError;
  }
  const body = JSON.parse(text);
  if (text.includes("sales_pkey") || text.includes("duplicate key")) {
    throw new Error(`raw database text leaked: ${text}`);
  }
  if (body.results?.[0]?.status !== "failed") {
    throw new Error(`expected a retryable failure: ${text}`);
  }
  if (body.ok !== true || body.failed !== 1) {
    throw new Error(
      `a valid request answers ok:true with per-entry results: ${text}`,
    );
  }
  if (body.results?.[0]?.error !== "APPLY_FAILED") {
    throw new Error(`expected APPLY_FAILED: ${text}`);
  }
});
