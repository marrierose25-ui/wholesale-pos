// Router-level regression tests for the modular pos-api entry point.
// Exercises the real handleRequest() path: CORS/JSON guards, JWT verification,
// actor load + token_version revocation, OWNER_ONLY and feature gates, tenant
// scoping, dispatch, response shapes, pagination, and audit writes — all
// against the in-memory MockDb (no network, no production credentials).

import { RIGHTS_GATED } from "../shared/rights.ts";
import "./test_env.ts";
import { assert, assertEquals, assertStringIncludes } from "jsr:@std/assert@1";
import {
  createMockDb,
  type MockDb,
  resetMockRateLimits,
  type Row,
} from "./mock_db.ts";
import { hashPassword, signJwt } from "../shared/auth.ts";
import {
  ACTION_FEATURES,
  COST_REPORTS,
  OWNER_ONLY,
} from "../shared/authorization.ts";

const { handleRequest, ACTIONS } = await import("../index.ts");

const CID = "cust-1";
const OTHER = "cust-2";
const OWNER_ID = "user-owner-1";
const CASHIER_ID = "user-cashier-1";

function userRow(over: Row = {}): Row {
  return {
    id: OWNER_ID,
    customer_id: CID,
    username: "0911111111",
    role: "OWNER",
    active: true,
    permissions: [],
    token_version: 0,
    pw_salt: "",
    pw_hash: "",
    is_demo: false,
    deleted_at: null,
    created_at: "2026-01-01T00:00:00Z",
    ...over,
  };
}

function baseSeed(): Record<string, Row[]> {
  return {
    pos_users: [userRow()],
    licenses: [{
      activation_code: "ACT-CODE",
      customer_id: CID,
      revoked_at: null,
      expires_at: null,
    }],
  };
}

async function tokenFor(
  sub: string,
  cid: string,
  role: string,
  tv = 0,
): Promise<string> {
  return await signJwt({ sub, cid, role, tv });
}

async function call(
  db: MockDb,
  action: string,
  body: Record<string, unknown> = {},
  opts: {
    token?: string | null;
    raw?: string;
    headers?: Record<string, string>;
  } = {},
): Promise<
  { status: number; json: Record<string, unknown>; headers: Headers }
> {
  const headers: Record<string, string> = {
    "content-type": "application/json",
    ...opts.headers,
  };
  if (opts.token) headers["authorization"] = `Bearer ${opts.token}`;
  const payload = opts.raw ?? JSON.stringify({ action, ...body });
  const req = new Request("http://localhost/pos-api", {
    method: "POST",
    headers,
    body: payload,
  });
  const res = await handleRequest(req, db);
  let json: Record<string, unknown> = {};
  try {
    json = await res.json();
  } catch { /* empty body */ }
  return { status: res.status, json, headers: res.headers };
}

async function ownerCall(
  db: MockDb,
  action: string,
  body: Record<string, unknown> = {},
): Promise<{ status: number; json: Record<string, unknown> }> {
  const token = await tokenFor(OWNER_ID, CID, "OWNER", 0);
  const r = await call(db, action, body, { token });
  return { status: r.status, json: r.json };
}

// ---------------------------------------------------------------------------
// Transport guards
// ---------------------------------------------------------------------------

Deno.test("OPTIONS preflight returns 204 with CORS headers", async () => {
  const db = createMockDb();
  const req = new Request("http://localhost/pos-api", { method: "OPTIONS" });
  const res = await handleRequest(req, db);
  assertEquals(res.status, 204);
  assertEquals(res.headers.get("access-control-allow-origin"), "*");
});

Deno.test("non-POST returns 405", async () => {
  const db = createMockDb();
  const req = new Request("http://localhost/pos-api", { method: "GET" });
  const res = await handleRequest(req, db);
  assertEquals(res.status, 405);
  const j = await res.json();
  assertEquals(j, { ok: false, error: "POST required" });
});

Deno.test("invalid JSON returns 400", async () => {
  const db = createMockDb();
  const r = await call(db, "list_products", {}, { raw: "{not json" });
  assertEquals(r.status, 400);
  assertEquals(r.json, { ok: false, error: "Invalid JSON" });
});

// ---------------------------------------------------------------------------
// Unauthenticated actions
// ---------------------------------------------------------------------------

Deno.test("login rejects missing fields", async () => {
  const db = createMockDb(baseSeed());
  const r = await call(db, "login", {});
  assertEquals(r.status, 400);
  assertEquals(r.json.error, "Missing fields");
});

Deno.test("login rejects unknown activation code", async () => {
  const db = createMockDb(baseSeed());
  const r = await call(db, "login", {
    activation_code: "NOPE",
    username: "0911111111",
    password: "whatever-password",
  });
  assertEquals(r.status, 403);
  assertEquals(r.json.error, "Invalid activation code.");
});

Deno.test("has_users reports tenant user presence", async () => {
  const db = createMockDb(baseSeed());
  const r = await call(db, "has_users", { activation_code: "ACT-CODE" });
  assertEquals(r.status, 200);
  assertEquals(r.json, { ok: true, has_users: true });

  const empty = createMockDb({
    licenses: baseSeed().licenses,
    pos_users: [],
  });
  const r2 = await call(empty, "has_users", { activation_code: "ACT-CODE" });
  assertEquals(r2.json.has_users, false);
});

// The public source bucket is keyed on a best-effort XFF hint — the hosted
// ingress contract is unverified, so these tests pin PARSING behaviour and
// the fail-safe fallback, not a trusted client identity. The security
// guarantee is the durable global + per-code limits.
Deno.test("public source hint: rotating rightmost XFF evades the bucket", async () => {
  resetMockRateLimits();
  const db = createMockDb(baseSeed());
  // PUBLIC_SOURCE_LIMIT is 240/min. A client controlling the whole header
  // mints a fresh bucket per request: 245 requests with distinct rightmost
  // entries and distinct codes are ALL served (403 = past the throttles,
  // rejected only by the unknown-code check). If the source bucket were a
  // real boundary this would 429 — it is not, by design.
  for (let i = 0; i < 245; i++) {
    const r = await call(db, "has_users", {
      activation_code: `PROBE-${i}-XXXX-XXXX-XXXX`,
    }, {
      headers: {
        "x-forwarded-for": `198.51.${Math.floor(i / 256)}.${i % 256}`,
      },
    });
    assertEquals(r.status, 403, `request ${i} must pass the throttles`);
  }
});

Deno.test("public source hint: missing XFF shares 'unknown' and is bounded", async () => {
  resetMockRateLimits();
  const db = createMockDb(baseSeed());
  // No header -> every request shares the "unknown" source bucket, still
  // capped at PUBLIC_SOURCE_LIMIT (240). Request 241+ must 429 even though
  // each uses a distinct activation code.
  let saw429 = false;
  for (let i = 0; i < 245 && !saw429; i++) {
    const r = await call(db, "has_users", {
      activation_code: `NOHDR-${i}-XXXX-XXXX-XXXX`,
    });
    if (r.status === 429) saw429 = true;
  }
  assert(saw429, "expected the shared 'unknown' bucket to throttle");
  // Leave no exhausted shared bucket behind for later tests in this process.
  resetMockRateLimits();
});

// ---------------------------------------------------------------------------
// Authentication + session revocation
// ---------------------------------------------------------------------------

Deno.test("authenticated action without token returns 401", async () => {
  const db = createMockDb(baseSeed());
  const r = await call(db, "list_products");
  assertEquals(r.status, 401);
  assertEquals(r.json.error, "Not signed in.");
});

Deno.test("forged/garbage token returns 401", async () => {
  const db = createMockDb(baseSeed());
  const r = await call(db, "list_products", {}, { token: "aaa.bbb.ccc" });
  assertEquals(r.status, 401);
});

Deno.test("valid JWT for deactivated/missing user returns 403", async () => {
  const db = createMockDb(baseSeed()); // no pos_users row for CASHIER_ID
  const token = await tokenFor(CASHIER_ID, CID, "CASHIER", 0);
  const r = await call(db, "list_products", {}, { token });
  assertEquals(r.status, 403);
  assertEquals(r.json.error, "Session no longer valid.");
});

Deno.test("token_version mismatch revokes session", async () => {
  const db = createMockDb(baseSeed()); // owner has token_version 0
  const token = await tokenFor(OWNER_ID, CID, "OWNER", 7);
  const r = await call(db, "list_products", {}, { token });
  assertEquals(r.status, 403);
  assertEquals(r.json.error, "Session no longer valid.");
});

Deno.test("expired JWT returns 401", async () => {
  const db = createMockDb(baseSeed());
  // Hand-craft an expired token signed with the test secret.
  const enc = new TextEncoder();
  const b64u = (s: string) =>
    btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  const head = b64u(JSON.stringify({ alg: "HS256", typ: "JWT" }));
  const body = b64u(
    JSON.stringify({
      sub: OWNER_ID,
      cid: CID,
      role: "OWNER",
      tv: 0,
      iat: 1000,
      exp: 1001, // 1970
    }),
  );
  const key = await crypto.subtle.importKey(
    "raw",
    enc.encode("test-jwt-secret-0123456789abcdef0123"),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const sigBuf = await crypto.subtle.sign(
    "HMAC",
    key,
    enc.encode(`${head}.${body}`),
  );
  const sig = btoa(String.fromCharCode(...new Uint8Array(sigBuf)))
    .replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  const r = await call(db, "list_products", {}, {
    token: `${head}.${body}.${sig}`,
  });
  assertEquals(r.status, 401);
});

// ---------------------------------------------------------------------------
// Authorization gates
// ---------------------------------------------------------------------------

function cashierDb(perms: string[]): MockDb {
  return createMockDb({
    ...baseSeed(),
    pos_users: [
      userRow(),
      userRow({
        id: CASHIER_ID,
        username: "0922222222",
        role: "CASHIER",
        permissions: perms,
      }),
    ],
  });
}

async function cashierCall(
  db: MockDb,
  action: string,
  body: Record<string, unknown> = {},
) {
  const token = await tokenFor(CASHIER_ID, CID, "CASHIER", 0);
  return await call(db, action, body, { token });
}

Deno.test("OWNER_ONLY action rejects cashier with 403", async () => {
  const db = await cashierDb(["users", "pos", "register", "reports"]);
  const r = await cashierCall(db, "create_user", {
    username: "0933333333",
    role: "CASHIER",
    password: "password123",
  });
  assertEquals(r.status, 403);
  assertEquals(r.json.error, "Owner access required.");
});

Deno.test("feature gate rejects cashier missing the tick", async () => {
  const db = await cashierDb(["pos"]);
  const r = await cashierCall(db, "list_picklists");
  assertEquals(r.status, 403);
  assertEquals(r.json.error, "Not permitted for this account.");
});

Deno.test("feature gate allows cashier holding the tick", async () => {
  const db = await cashierDb(["warehouse"]);
  const r = await cashierCall(db, "list_picklists");
  assertEquals(r.status, 200);
  assertEquals(r.json.ok, true);
});

// Reporting: the five profit reports are the ONE place where a
// single tick is not enough — `reports` reaches the screen and `cost_profit`
// unlocks cost, so a cashier holding only one of them must be refused.
Deno.test("profit reports need reports AND cost_profit", async () => {
  for (const action of COST_REPORTS) {
    const onlyReports = await cashierCall(
      await cashierDb(["reports"]),
      action,
      {},
    );
    assertEquals(
      onlyReports.status,
      403,
      `${action} must refuse a caller without cost_profit`,
    );
    assertEquals(onlyReports.json.error, "Not permitted for this account.");

    const onlyCosts = await cashierCall(
      await cashierDb(["cost_profit"]),
      action,
      {},
    );
    assertEquals(
      onlyCosts.status,
      403,
      `${action} must refuse a caller without reports`,
    );
  }
});

// The mock only needs to answer the two report RPCs these tests reach.
const REPORT_RPCS = {
  pos_report_profit_summary: () => ({}),
  pos_report_profit_by_day: () => [],
  pos_report_item_profit: () => [],
  pos_report_inventory_value: () => ({}),
  pos_report_stock_losses: () => [],
};

Deno.test("profit reports allow a cashier holding both ticks", async () => {
  const db = createMockDb({
    ...baseSeed(),
    pos_users: [
      userRow(),
      userRow({
        id: CASHIER_ID,
        username: "0922222222",
        role: "CASHIER",
        permissions: ["reports", "cost_profit"],
      }),
    ],
  }, REPORT_RPCS);
  const r = await cashierCall(db, "report_profit_summary", {});
  assertEquals(r.status, 200);
  assertEquals(r.json.ok, true);
});

Deno.test("an owner reaches the profit reports without ticks", async () => {
  const db = createMockDb(baseSeed(), REPORT_RPCS);
  const r = await ownerCall(db, "report_profit_by_day", {});
  assertEquals(r.status, 200);
  assertEquals(r.json.ok, true);
});

Deno.test("a worker reads itself with me, and nobody else", async () => {
  const db = cashierDb(["pos"]);
  const r = await cashierCall(db, "me", { id: OWNER_ID });
  assertEquals(r.status, 200);
  const user = r.json.user as Row;
  assertEquals(user.id, CASHIER_ID);
  assertEquals(user.permissions, ["pos"]);
  assertEquals((await cashierCall(db, "list_users")).status, 403);
});
Deno.test("OWNER bypasses feature gates", async () => {
  const db = createMockDb(baseSeed());
  const r = await ownerCall(db, "list_picklists");
  assertEquals(r.status, 200);
  assertEquals(r.json.ok, true);
});

// ---------------------------------------------------------------------------
// Tenant isolation + catalog behaviour
// ---------------------------------------------------------------------------

Deno.test("list_products returns only the caller's tenant rows", async () => {
  const db = createMockDb({
    ...baseSeed(),
    pos_products: [
      {
        id: "p1",
        customer_id: CID,
        name: "Own Product",
        is_active: 1,
        selling_price_minor_units: 100,
      },
      {
        id: "p2",
        customer_id: OTHER,
        name: "Other Tenant Product",
        is_active: 1,
        selling_price_minor_units: 200,
      },
    ],
  });
  const r = await ownerCall(db, "list_products");
  assertEquals(r.status, 200);
  assertEquals((r.json.products as unknown[]).length, 1);
  assertEquals(
    (r.json.products as Record<string, unknown>[])[0].name,
    "Own Product",
  );
  // strip() removes customer_id/received_at from the wire shape.
  assertEquals(
    "customer_id" in (r.json.products as Record<string, unknown>[])[0],
    false,
  );
});

Deno.test("save_product validates and rejects duplicate names", async () => {
  const db = createMockDb({
    ...baseSeed(),
    pos_products: [{
      id: "p1",
      customer_id: CID,
      name: "Flour 50kg",
      is_active: 1,
      selling_price_minor_units: 1000,
    }],
  });
  const bad = await ownerCall(db, "save_product", {
    product: { name: "", selling_price_minor_units: 5 },
  });
  assertEquals(bad.status, 400);
  assertEquals(bad.json.error, "Product name is required.");

  const dup = await ownerCall(db, "save_product", {
    product: { name: "flour 50KG", selling_price_minor_units: 5 },
  });
  assertEquals(dup.status, 409);
  assertEquals(dup.json.error, "A saved name already exists.");

  const ok = await ownerCall(db, "save_product", {
    product: { name: "Sugar 25kg", selling_price_minor_units: 700 },
  });
  assertEquals(ok.status, 200);
  assertEquals(ok.json.ok, true);
  assert(typeof ok.json.id === "string");
});

// An update that omits pack_units_json keeps the stored units; a
// malformed value is refused; a valid array is stored canonically.
Deno.test("update_product only touches pack units when sent", async () => {
  const stored = JSON.stringify([{ unit: "Piece", factor_milliunits: 12000 }]);
  const db = createMockDb({
    ...baseSeed(),
    pos_products: [{
      id: "p1",
      customer_id: CID,
      name: "Soap",
      unit: "Carton",
      is_active: 1,
      selling_price_minor_units: 1000,
      pack_units_json: stored,
    }],
  });
  const keep = await ownerCall(db, "update_product", {
    product: { id: "p1", name: "Soap", selling_price_minor_units: 1100 },
  });
  assertEquals(keep.status, 200);
  assertEquals(db.table("pos_products")[0].pack_units_json, stored);

  const bad = await ownerCall(db, "update_product", {
    product: { id: "p1", name: "Soap", pack_units_json: "{not json" },
  });
  assertEquals(bad.status, 400);
  const zero = await ownerCall(db, "update_product", {
    product: {
      id: "p1",
      name: "Soap",
      pack_units_json: [{ unit: "Piece", factor_milliunits: 0 }],
    },
  });
  assertEquals(zero.status, 400);

  const relabel = await ownerCall(db, "update_product", {
    product: {
      id: "p1",
      name: "Soap",
      pack_units_json: [{ unit: "Pcs", factor_milliunits: 12000 }],
    },
  });
  assertEquals(relabel.status, 200);
  assertEquals(
    db.table("pos_products")[0].pack_units_json,
    JSON.stringify([{ unit: "Pcs", factor_milliunits: 12000 }]),
  );
});

// Owner decision 2026-12-13: a unit-size change on a stocked product goes
// through the rescaling RPC with the signed-in actor (not refused).
Deno.test("update_product sends unit-size changes to the rescale RPC", async () => {
  const db = createMockDb({
    ...baseSeed(),
    pos_products: [{
      id: "p1",
      customer_id: CID,
      name: "Soap",
      unit: "Carton",
      is_active: 1,
      selling_price_minor_units: 1000,
      pack_units_json: JSON.stringify([
        { unit: "Piece", factor_milliunits: 12000 },
      ]),
    }],
    store_inventory: [{
      id: "si1",
      customer_id: CID,
      store_id: "s1",
      product_id: "p1",
      on_hand_milliunits: 24000,
    }],
  });
  const r = await ownerCall(db, "update_product", {
    product: {
      id: "p1",
      name: "Soap",
      pack_units_json: JSON.stringify([
        { unit: "Piece", factor_milliunits: 24000 },
      ]),
    },
  });
  assertEquals(r.status, 200);
  const call = db.rpcCalls.find((c) =>
    c.name === "pos_update_product_unit_chain"
  );
  assert(call);
  assertEquals(call.params.p_customer, CID);
  assertEquals(call.params.p_product_id, "p1");
  assertEquals(typeof call.params.p_actor, "string");
  assertEquals(
    JSON.parse(String(db.table("pos_products")[0].pack_units_json))[0]
      .factor_milliunits,
    24000,
  );
});

Deno.test("update_product maps an open stocktake to 409", async () => {
  const db = createMockDb({
    ...baseSeed(),
    pos_products: [{
      id: "p1",
      customer_id: CID,
      name: "Soap",
      unit: "Carton",
      is_active: 1,
      selling_price_minor_units: 1000,
      pack_units_json: null,
    }],
  }, {
    pos_update_product_unit_chain: () => ({
      __error:
        "Finish or cancel the open stocktake for this product before changing its unit sizes.",
    }),
  });
  const r = await ownerCall(db, "update_product", {
    product: {
      id: "p1",
      name: "Soap",
      pack_units_json: [{ unit: "Piece", factor_milliunits: 6000 }],
    },
  });
  assertEquals(r.status, 409);
  assertStringIncludes(String(r.json.error), "open stocktake");
  // All-or-nothing: the refused edit must not have saved the other fields.
  assertEquals(db.table("pos_products")[0].name, "Soap");
  assertEquals(db.table("pos_products")[0].selling_price_minor_units, 1000);
});

Deno.test("update_product leaves other fields untouched when the unit change is refused", async () => {
  const db = createMockDb({
    ...baseSeed(),
    pos_products: [{
      id: "p1",
      customer_id: CID,
      name: "Soap",
      unit: "Carton",
      is_active: 1,
      selling_price_minor_units: 1000,
      pack_units_json: null,
    }],
  }, {
    pos_update_product_unit_chain: () => ({
      __error: "Finish or cancel the open stocktake for this product.",
    }),
  });
  const r = await ownerCall(db, "update_product", {
    product: {
      id: "p1",
      name: "Soap Deluxe",
      selling_price_minor_units: 2500,
      pack_units_json: [{ unit: "Piece", factor_milliunits: 6000 }],
    },
  });
  assertEquals(r.status, 409);
  assertEquals(db.table("pos_products")[0].name, "Soap");
  assertEquals(db.table("pos_products")[0].selling_price_minor_units, 1000);
});

Deno.test("save_credit_customer ignores a client-sent deleted_at", async () => {
  const db = creditDb(5000);
  const r = await cashierCall(db, "save_credit_customer", {
    customer: {
      id: "c1",
      name: "Kebede",
      deleted_at: "2026-02-01T00:00:00Z",
    },
  });
  assertEquals(r.status, 200);
  const live = db.table("pos_customers").filter((c) => c.deleted_at === null);
  assertEquals(
    live.length,
    1,
    "a debtor must not be hidden by the save action",
  );
});

// ---------------------------------------------------------------------------
// Sales
// ---------------------------------------------------------------------------

Deno.test("insert_sale validates items and payment method", async () => {
  const db = createMockDb(baseSeed());
  const noItems = await ownerCall(db, "insert_sale", {
    sale: { receipt_number: "R-1", payment_method: "CASH" },
    items: [],
  });
  assertEquals(noItems.status, 400);
  assertEquals(noItems.json.error, "Incomplete sale.");

  const badPay = await ownerCall(db, "insert_sale", {
    sale: { receipt_number: "R-1", payment_method: "CRYPTO" },
    items: [{ product_name: "X" }],
  });
  assertEquals(badPay.status, 400);
  assertEquals(badPay.json.error, "Invalid payment method.");

  const ok = await ownerCall(db, "insert_sale", {
    sale: {
      id: "sale-1",
      receipt_number: "R-1",
      payment_method: "cash",
      shift_id: "shift-1",
    },
    // Only Home/Giveaway may have no price.
    items: [{
      product_name: "Flour",
      quantity: 2,
      unit_price_minor_units: 100,
    }],
    device_id: "dev-9",
  });
  assertEquals(ok.status, 200);
  assertEquals(ok.json.receipt_number, "R-1");
  const rpc = db.rpcCalls.find((c) => c.name === "pos_create_sale");
  assert(rpc);
  assertEquals(rpc!.params.p_customer, CID);
  assertEquals(rpc!.params.p_cashier, OWNER_ID);
  assertEquals(rpc!.params.p_device, "dev-9");
  assertEquals(rpc!.params.p_payment, "CASH");
});

// ---------------------------------------------------------------------------
// Credit: deleting a debtor
// ---------------------------------------------------------------------------

// pos_credit_customer_balances has no default handler: the shape mirrors the
// RPC's real output, so the guard reads outstanding_minor_units exactly as it
// does in production.
function creditDb(
  outstanding: number,
  orders: Record<string, unknown>[] = [],
): MockDb {
  return createMockDb(
    {
      ...baseSeed(),
      bulk_orders: orders.map((o) => ({
        ...o,
        customer_id: CID,
        pos_customer_id: "c1",
        archived_at: null,
      })),
      pos_customers: [{
        id: "c1",
        customer_id: CID,
        name: "Kebede",
        deleted_at: null,
        updated_at: "2026-01-01T00:00:00Z",
      }],
      pos_users: [
        userRow(),
        userRow({
          id: CASHIER_ID,
          username: "0922222222",
          role: "CASHIER",
          permissions: ["pos"],
        }),
      ],
    },
    {
      pos_credit_customer_balances: () => [{
        pos_customer_id: "c1",
        outstanding_minor_units: outstanding,
      }],
      // Deleting also checks the customer's open fakturs.
      pos_list_bulk_orders: () => ({ orders }),
    },
  );
}

Deno.test("bulk order money actions are owner-only", async () => {
  const db = await cashierDb(["pos", "bulk_orders", "bulk_orders_take"]);
  for (
    const [action, label] of [
      ["faktur_pay", "Mark a faktur paid"],
      ["faktur_undo_payment", "Undo a faktur payment"],
      ["set_bulk_order_rest_moved", "Mark the rest moved"],
      ["unrelease_bulk_order", "Take back a release"],
      ["untake_bulk_order_line", "Undo a Give"],
      ["save_bulk_customer", "Cities, customers and discounts"],
      ["remove_bulk_customer", "Cities, customers and discounts"],
    ]
  ) {
    const r = await cashierCall(db, action, { order_id: "bo-1" });
    assertEquals(r.status, 403, `${action} must refuse a cashier`);
    assertEquals(r.json.error, `You may not do this: ${label}.`);
  }
});

Deno.test("bulk order feature gates", async () => {
  // A plain cashier holds neither bulk tick.
  const db = await cashierDb(["pos"]);
  for (
    const action of [
      "list_bulk_orders",
      "get_bulk_order",
      "save_bulk_order",
      "take_bulk_order_line",
      "bulk_orders_report",
      "list_bulk_customers",
    ]
  ) {
    const r = await cashierCall(db, action, {});
    assertEquals(r.status, 403, `${action} must refuse a plain cashier`);
    assertEquals(r.json.error, "Not permitted for this account.");
  }
  // The take tick alone unlocks take + reads, never save/report.
  const taker = await cashierDb(["bulk_orders_take"]);
  const takeRes = await call(taker, "take_bulk_order_line", {
    line_id: "l1",
    quantity_milliunits: 1,
  }, { token: await tokenFor(CASHIER_ID, CID, "CASHIER", 0) });
  assert(takeRes.status !== 403, "bulk_orders_take must reach the handler");
  const saveRes = await call(taker, "save_bulk_order", {}, {
    token: await tokenFor(CASHIER_ID, CID, "CASHIER", 0),
  });
  assertEquals(saveRes.status, 403);
});

Deno.test("save_shop_profile is owner-only; get_shop_profile allows any signed-in user", async () => {
  const db = await cashierDb(["pos"]);
  const saveRes = await cashierCall(db, "save_shop_profile", {
    shop_profile: { name: "Nope" },
  });
  assertEquals(saveRes.status, 403);
  assertEquals(saveRes.json.error, "You may not do this: Shop details.");
  const getRes = await cashierCall(db, "get_shop_profile", {});
  assert(
    getRes.status !== 403,
    "get_shop_profile must reach the handler for a cashier",
  );
});

Deno.test("delete_credit_customer is owner-only", async () => {
  const db = creditDb(0);
  const r = await cashierCall(db, "delete_credit_customer", { id: "c1" });
  assertEquals(r.status, 403);
  assertEquals(r.json.error, "You may not do this: Delete a customer.");
  // The row must survive a rejected delete.
  const live = db.table("pos_customers").filter((c) => c.deleted_at === null);
  assertEquals(live.length, 1);
});

Deno.test("a loan does not block deleting a customer", async () => {
  const db = creditDb(5000);
  const r = await ownerCall(db, "delete_credit_customer", { id: "c1" });
  assertEquals(r.status, 200);
});

Deno.test("an open faktur blocks deletion even when paid", async () => {
  const db = creditDb(0, [{ id: "f1" }]);
  const r = await ownerCall(db, "delete_credit_customer", { id: "c1" });
  assertEquals(r.status, 409);
  assertEquals(r.json.error, "This customer still has an open faktur.");
});

Deno.test("fixed customers cannot be renamed or removed", async () => {
  // The walk-in customer is fixed, for the owner too.
  const db = creditDb(0);
  const removed = await ownerCall(db, "delete_credit_customer", {
    id: "walk-in",
  });
  assertEquals(removed.status, 400);
  assertEquals(removed.json.error, "Berari cannot be removed.");
  const removedGiveaway = await ownerCall(db, "delete_credit_customer", {
    id: "giveaway",
  });
  assertEquals(removedGiveaway.status, 400);
  assertEquals(removedGiveaway.json.error, "Home/Giveaway cannot be removed.");
  const renamed = await ownerCall(db, "save_credit_customer", {
    customer: { id: "walk-in", name: "Someone" },
  });
  assertEquals(renamed.status, 400);
  assertEquals(renamed.json.error, "Berari cannot be renamed.");
  const renamedGiveaway = await ownerCall(db, "save_credit_customer", {
    customer: { id: "giveaway", name: "Someone" },
  });
  assertEquals(renamedGiveaway.status, 400);
  assertEquals(renamedGiveaway.json.error, "Home/Giveaway cannot be renamed.");
});

Deno.test("D7 bulk_orders_take reads faktur cities and customers but not save", async () => {
  const db = createMockDb({
    ...baseSeed(),
    pos_users: [
      userRow(),
      userRow({
        id: CASHIER_ID,
        username: "0922222222",
        role: "CASHIER",
        permissions: ["bulk_orders_take"],
      }),
    ],
    faktur_cities: [{
      id: "city-1",
      customer_id: CID,
      name: "Adama",
      created_at: "2026-01-01T00:00:00Z",
      updated_at: "2026-01-01T00:00:00Z",
      deleted_at: null,
    }],
  }, {
    pos_list_bulk_orders: () => ({ orders: [] }),
  });
  const cities = await cashierCall(db, "list_faktur_cities");
  assertEquals(cities.status, 200);
  assertEquals(cities.json.ok, true);
  const customers = await cashierCall(db, "list_bulk_customers");
  assertEquals(customers.status, 200);
  assertEquals(customers.json.ok, true);
  assertEquals(
    (await cashierCall(db, "save_faktur_city", { name: "Moyale" })).status,
    403,
  );

  for (
    const action of [
      "list_faktur_cities",
      "list_bulk_customers",
      "save_faktur_city",
    ]
  ) {
    const refused = await cashierCall(cashierDb(["pos"]), action, {
      name: "Moyale",
    });
    assertEquals(
      refused.status,
      403,
      `${action} must refuse a pos-only cashier`,
    );
  }
});

Deno.test("next_receipt_number returns string receipt", async () => {
  const db = createMockDb(baseSeed());
  const r = await ownerCall(db, "next_receipt_number");
  assertEquals(r.status, 200);
  assertEquals(r.json, { ok: true, receipt_number: "0001" });
});

// ---------------------------------------------------------------------------
// Pagination + audit
// ---------------------------------------------------------------------------

Deno.test("shift_history paginates and reports truncated", async () => {
  const db = createMockDb({
    ...baseSeed(),
    shifts: [1, 2, 3].map((i) => ({
      id: `s${i}`,
      customer_id: CID,
      cashier_id: OWNER_ID,
      status: "CLOSED",
      opened_at: `2026-01-0${i}T00:00:00Z`,
    })),
  });
  const r = await ownerCall(db, "shift_history", { limit: 2 });
  assertEquals(r.status, 200);
  assertEquals((r.json.shifts as unknown[]).length, 2);
  assertEquals(r.json.truncated, true);
});

Deno.test("create_picklist writes an audit record", async () => {
  const db = createMockDb(baseSeed());
  const r = await ownerCall(db, "create_picklist", {
    picklist: { id: "pl-1", customer_name: "Kebede" },
    items: [{
      product_name: "Flour",
      requested_qty: 5,
      unit_price_minor_units: 100,
    }],
  });
  assertEquals(r.status, 200);
  const audits = db.table("pos_audit_logs");
  const hit = audits.find((a) => a.action === "PICKLIST_CREATED");
  assert(hit, "expected PICKLIST_CREATED audit row");
  assertEquals(hit!.customer_id, CID);
  assertEquals(hit!.user_id, OWNER_ID);
});

// ---------------------------------------------------------------------------
// Action registration parity
// ---------------------------------------------------------------------------

const EXPECTED_AUTHENTICATED_ACTIONS = [
  "change_password",
  "list_products",
  "save_product",
  "update_product",
  "deactivate_product",
  "reactivate_product",
  "next_receipt_number",
  "insert_sale",
  "get_sale",
  "list_credit_customers",
  "save_credit_customer",
  "delete_credit_customer",
  "search_sales",
  "void_sale",
  "void_refund_amount",
  "request_void",
  "list_void_requests",
  "approve_void",
  "reject_void",
  "get_shift",
  "ensure_shift",
  "register_snapshot",
  "shift_history",
  "shift_summary",
  "open_shift",
  "close_shift",
  "add_cash_movement",
  "list_cash_movements",
  "me",
  "list_users",
  "create_user",
  "set_user_permissions",
  "set_user_phone",
  "reset_password",
  "set_user_active",
  "delete_user",
  "list_picklists",
  "get_picklist_items",
  "create_picklist",
  "update_picklist_items",
  "get_customers",
  "add_customer",
  "delete_picklist_item",
  "delete_picklist",
  "undo_give_picklist_item",
  "list_stores",
  "list_sellable_stores",
  "search_pos_products",
  "create_store",
  "set_store_pos_deduction",
  "set_store_auto_picklist",
  "delete_store",
  "list_inventory",
  "list_product_images",
  "list_inventory_conflicts",
  "resolve_inventory_conflict",
  "create_inventory_product",
  "create_inventory_product_multi",
  "apply_stock_through_ledger",
  "reorder_inventory_stock",
  "replace_product_images",
  "save_product_image",
  "stock_adjust",
  "stock_transfer",
  "stocktake_start",
  "stocktake_confirm",
  "stocktake_cancel",
  "list_stock_movements",
  "list_stock_operations",
  "list_low_stock",
  "list_suppliers",
  "get_supplier",
  "save_supplier",
  "set_supplier_archived",
  "list_purchase_orders",
  "get_purchase_order",
  "save_purchase_order",
  "submit_purchase_order",
  "cancel_purchase_order",
  "post_purchase_receipt",
  "list_purchase_receipts",
  "create_direct_purchase",
  "list_direct_purchases",
  "get_direct_purchase",
  "last_purchase_cost",
  "edit_purchase",
  "list_purchase_revisions",
  "purchase_void_check",
  "request_purchase_void",
  "void_purchase",
  "approve_purchase_void",
  "send_again",
  "reject_purchase_void",
  "dashboard_summary",
  "revenue_trend",
  "report_summary",
  // Reporting: profit, per-day, per-item, inventory value and
  // stock losses — the `cost_profit` reports.
  "report_profit_summary",
  "report_profit_by_day",
  "report_item_profit",
  "report_inventory_value",
  "report_stock_losses",
  "check_numbers",
  "list_audit",
  "list_devices",
  "deactivate_device",
  "reactivate_device",
  "backup_pull",
  "backup_audit_logs",
  "backup_done",
  // Collect later: pickups board, record, owner cancel,
  // swap and per-line history.
  "list_waiting_pickups",
  "list_done_pickups",
  "record_pickup",
  "undo_pickup",
  "undo_give_salesman_sale",
  "list_warehouse_stores",
  "send_pickup_to_warehouse",
  "cancel_pickup_remainder",
  "swap_collect_later",
  "pickup_history",
  "list_pickup_refunds",
  "list_faktur_refunds",
  // Bulk orders: entry/edit, worker take tick, owner money actions.
  "list_bulk_orders",
  "get_bulk_order",
  "save_bulk_order",
  "release_bulk_order",
  "archive_bulk_order",
  "set_bulk_order_rest_moved",
  "unrelease_bulk_order",
  "take_bulk_order_line",
  "untake_bulk_order_line",
  "cancel_bulk_order_lines",
  "bulk_orders_report",
  // Bulk-order customer list and fixed prices.
  "list_bulk_customers",
  "save_bulk_customer",
  "remove_bulk_customer",
  "set_bulk_customer_discount",
  "approve_salesman_payment",
  "reject_salesman_payment",
  // Faktur cities, oldest-first payment, left for pickup, and the
  // cancel credits behind the customer tiles.
  "list_faktur_cities",
  "save_faktur_city",
  "delete_faktur_city",
  "move_bulk_customer",
  "faktur_pay",
  "faktur_undo_payment",
  "bulk_order_leave_for_pickup",
  // Shop profile
  "get_shop_profile",
  "save_shop_profile",
  // Sale edits, cash voids and register days.
  "edit_sale",
  "request_cash_void",
  "approve_cash_void",
  "reject_cash_void",
  "register_day",
  "register_days",
  // The workers' pay ledger (pill + owner payout).
  "get_workers_pay",
  "pay_workers",
  // Registered monolith actions from earlier rounds that were missing from
  // this parity list (sale edit revision history and store rename).
  "get_sale_revisions",
  "rename_store",
  // Salesman.
  "salesman_book",
  "salesman_to_give",
  "create_salesman_sale",
  "give_salesman_sale",
  "save_salesman_item",
  "adjust_salesman_item",
  "edit_salesman_sale",
  "release_salesman_sale",
  "pay_salesman_sale",
  "cancel_salesman_sale",
  "undo_salesman_payment",
  "return_salesman_sale",
  "ask_request",
  "take_back_request",
  "list_requests",
];

Deno.test(
  "every authenticated action has an explicit owner or feature policy",
  () => {
    // Password change is intentionally the sole self-service exception: any
    // authenticated active user may change their own credentials.
    // The requests are gated by their SQL: whose, and which right.
    const selfService = new Set([
      "change_password",
      "ask_request",
      "take_back_request",
      "list_requests",
    ]);
    const unclassified = Object.keys(ACTIONS).filter((action) =>
      !OWNER_ONLY.has(action) &&
      !Object.hasOwn(ACTION_FEATURES, action) &&
      !COST_REPORTS.has(action) &&
      !RIGHTS_GATED.has(action) &&
      !selfService.has(action)
    );
    assertEquals(unclassified, []);
  },
);

Deno.test("every monolith action is registered in the dispatch table", () => {
  assertEquals(
    Object.keys(ACTIONS).sort(),
    EXPECTED_AUTHENTICATED_ACTIONS.sort(),
  );
});

Deno.test("every registered action is reachable (never 'Unknown action')", async () => {
  const db = createMockDb(baseSeed());
  const token = await tokenFor(OWNER_ID, CID, "OWNER", 0);
  for (const action of EXPECTED_AUTHENTICATED_ACTIONS) {
    const r = await call(db, action, {}, { token });
    const isUnknown = r.status === 400 &&
      typeof r.json?.error === "string" &&
      (r.json.error as string).startsWith("Unknown action");
    assert(!isUnknown, `action ${action} fell through to Unknown action`);
  }
});

// Guessing the current password in change_password is charged to the
// same failure bucket as login, so it is throttled the same way.
Deno.test("change_password wrong guesses share the login throttle", async () => {
  resetMockRateLimits();
  const { salt, hash } = await hashPassword("correct-horse-battery");
  const db = createMockDb({
    ...baseSeed(),
    pos_users: [userRow({ pw_salt: salt, pw_hash: hash })],
  });
  // Same arithmetic as login: the bucket admits a guess while its failure
  // count is at most LOGIN_MAX_ATTEMPTS (10), so guess 12 is the first 429.
  let last = 0;
  for (let i = 0; i < 12; i++) {
    const r = await ownerCall(db, "change_password", {
      current_password: `wrong-${i}`,
      new_password: "another-long-password",
    });
    last = r.status;
    if (i < 11) assertEquals(r.status, 401);
  }
  assertEquals(last, 429);
});

Deno.test("get_sale answers whether a timed-out sale was recorded", async () => {
  const db = createMockDb({
    ...baseSeed(),
    sales: [{
      id: "sale-web-1",
      customer_id: CID,
      receipt_number: "R-9",
      status: "COMPLETED",
      total_minor_units: 100,
    }, {
      id: "sale-other-tenant",
      customer_id: "00000000-0000-0000-0000-00000000ffff",
      receipt_number: "R-1",
      status: "COMPLETED",
    }],
  });
  const found = await ownerCall(db, "get_sale", { sale_id: "sale-web-1" });
  assertEquals(found.status, 200);
  assertEquals(found.json.found, true);
  assertEquals(found.json.receipt_number, "R-9");
  assertEquals(found.json.total_minor_units, undefined);

  const missing = await ownerCall(db, "get_sale", { sale_id: "nope" });
  assertEquals(missing.json.found, false);

  const foreign = await ownerCall(db, "get_sale", {
    sale_id: "sale-other-tenant",
  });
  assertEquals(foreign.json.found, false);

  const noId = await ownerCall(db, "get_sale", {});
  assertEquals(noId.status, 400);
});

// ---------------------------------------------------------------------------
// Voids of part-repaid credit sales (owner decision 2026-12-13)
// ---------------------------------------------------------------------------

function refundDb(refund: number) {
  const calls: string[] = [];
  // As the SQL: money that was repaid needs the owner to say how it goes back.
  const settle = (name: string) => (p: any) => {
    if (p.p_refund == null && refund > 0) {
      return { __error: `REFUND_REQUIRED: ${refund}` };
    }
    calls.push(name);
    return null;
  };
  const db = createMockDb(
    {
      ...baseSeed(),
      void_requests: [{
        id: "vr-1",
        customer_id: CID,
        sale_id: "s-1",
        status: "PENDING",
      }],
    },
    {
      pos_void_refund_amount: () => refund,
      pos_void_sale: settle("void"),
      pos_approve_void: settle("approve"),
    },
  );
  return { db, calls };
}

Deno.test("void_sale asks for refund confirmation before voiding", async () => {
  const { db, calls } = refundDb(2500);
  const first = await ownerCall(db, "void_sale", {
    sale_id: "s-1",
    reason: "wrong goods",
  });
  assertEquals(first.status, 409);
  assertEquals(first.json.code, "REFUND_REQUIRED");
  assertEquals(first.json.refund_minor_units, 2500);
  assertEquals(calls, []);

  const confirmed = await ownerCall(db, "void_sale", {
    sale_id: "s-1",
    reason: "wrong goods",
    refund: { method: "both", cash_minor_units: 1000, bank_name: " CBE " },
    voided_at: "2026-12-27T08:00:00Z",
  });
  assertEquals(confirmed.status, 200);
  assertEquals(calls, ["void"]);
  assertEquals(db.rpcCalls.at(-1)?.params.p_refund, {
    method: "BOTH",
    cash_minor_units: 1000,
    bank_name: "CBE",
    voided_at: "2026-12-27T08:00:00Z",
  });
});

Deno.test("approve_void asks for refund confirmation too", async () => {
  const { db, calls } = refundDb(900);
  const first = await ownerCall(db, "approve_void", { request_id: "vr-1" });
  assertEquals(first.status, 409);
  assertEquals(first.json.code, "REFUND_REQUIRED");
  assertEquals(calls, []);
  const ok = await ownerCall(db, "approve_void", {
    request_id: "vr-1",
    refund: { method: "CASH" },
  });
  assertEquals(ok.status, 200);
  assertEquals(calls, ["approve"]);
  for (const id of ["vr-1", "s-1"]) {
    const amount = await ownerCall(db, "void_refund_amount", { id });
    assertEquals(amount.json.refund_minor_units, 900);
    assertEquals(db.rpcCalls.at(-1)?.params.p_sale_id, "s-1");
  }
});

Deno.test("void_sale with nothing to refund needs no confirmation", async () => {
  const { db, calls } = refundDb(0);
  const r = await ownerCall(db, "void_sale", {
    sale_id: "s-1",
    reason: "till error",
  });
  assertEquals(r.status, 200);
  assertEquals(calls, ["void"]);
});

Deno.test("a page opened by one tick gets every list that page reads", () => {
  const pages: Record<string, string[]> = {
    dashboard: [
      "report_summary",
      "search_sales",
      "list_bulk_customers",
      "list_faktur_cities",
    ],
    reports: [
      "search_sales",
      "list_direct_purchases",
      "list_purchase_receipts",
      "list_inventory",
      "list_cash_movements",
    ],
    pickups: ["list_faktur_cities", "list_bulk_customers"],
    warehouse: ["list_bulk_orders", "get_bulk_order", "list_faktur_cities"],
    warehouse_fill: ["list_bulk_orders", "get_bulk_order", "get_customers"],
    bulk_orders: ["list_credit_customers", "list_sellable_stores"],
    bulk_orders_take: ["list_picklists", "get_picklist_items", "get_customers"],
    // Editing works from these pages without POS or Inventory.
    history: [
      "get_sale",
      "get_sale_revisions",
      "search_pos_products",
      "list_sellable_stores",
    ],
    purchased: ["list_products", "list_stores", "list_inventory"],
  };
  for (const [tick, actions] of Object.entries(pages)) {
    for (const action of actions) {
      assert(ACTION_FEATURES[action].includes(tick), `${tick}: ${action}`);
    }
  }
});

Deno.test("the owner can give a worker every right there is", async () => {
  const source = await Deno.readTextFile(
    new URL(
      "../../../../dart/pos_contracts/lib/src/repositories/feature_gate.dart",
      import.meta.url,
    ),
  );
  const list = source.match(/kFeatureOrder = \[([\s\S]*?)\];/)![1];
  const all = [...list.matchAll(/^\s*'(\w+)',/gm)].map((m) => m[1]);
  assert(all.length > 10);
  const seed = baseSeed();
  seed.pos_users.push(userRow({ id: CASHIER_ID, role: "CASHIER" }));
  const db = createMockDb(seed);
  const r = await ownerCall(db, "set_user_permissions", {
    target_user_id: CASHIER_ID,
    permissions: all,
  });
  assertEquals(r.status, 200);
  assertEquals(db.table("pos_users")[1].permissions, all);
});

Deno.test("a city goes when its only customer is deleted", async () => {
  const seed = baseSeed();
  seed.pos_customers = [{ id: "c-1", customer_id: CID, deleted_at: null }];
  seed.faktur_cities = [{ id: "ct", customer_id: CID, deleted_at: null }];
  seed.bulk_customers = [{
    id: "b",
    customer_id: CID,
    pos_customer_id: "c-1",
    city_id: "ct",
    deleted_at: null,
  }];
  const db = createMockDb(seed);
  const held = await ownerCall(db, "delete_faktur_city", { city_id: "ct" });
  assertEquals(held.status, 400);
  db.table("pos_customers")[0].deleted_at = "2026-12-26T00:00:00Z";
  const gone = await ownerCall(db, "delete_faktur_city", { city_id: "ct" });
  assertEquals(gone.status, 200);
  assert(db.table("faktur_cities")[0].deleted_at);
});

Deno.test("a press sent again after a lost answer runs once", async () => {
  let answer: unknown = null;
  let runs = 0;
  const db = createMockDb(baseSeed(), {
    pos_request_claim: () => answer,
    pos_request_done: (p) => {
      answer = p.p_answer;
      return null;
    },
    pos_add_cash_movement: () => {
      runs++;
      return { ok: true };
    },
  });
  const press = () =>
    ownerCall(db, "add_cash_movement", {
      shift_id: "s1",
      type: "DEPOSIT",
      amount_minor_units: 100,
      reason: "tea",
      request_key: "k1",
    });
  const first = await press();
  assertEquals(first.status, 200);
  assertEquals(await press(), first);
  assertEquals(runs, 1);
  answer = { busy: true };
  assertEquals((await press()).status, 425);
});

// A yes runs the normal action once; the second approver gets the same answer.
Deno.test("decide_request carries a request out once", async () => {
  let answer: unknown = null;
  let claimed = false;
  const seen: string[] = [];
  const ok = (data: unknown) => () => data;
  const db = createMockDb({
    ...baseSeed(),
    action_requests: [{ id: "r1", customer_id: CID, asked_by: "d" }],
  }, {
    pos_request_claim: () => {
      const data = claimed ? answer : null;
      claimed = true;
      return data;
    },
    pos_request_done: (p: Row) => {
      answer = p.p_answer;
      return null;
    },
    pos_ask_take: ok({
      action: "pickup_refund",
      wanted: {
        sale_id: "s1",
        refund_method: "CASH",
        lines: [{ sale_item_id: "i1", quantity_milliunits: 1000 }],
      },
    }),
    pos_ask_finish: (p: Row) => {
      seen.push(`finish ${p.p_ok}`);
      return null;
    },
    pos_cancel_pickup_remainder: () => {
      seen.push("refund");
      return { refund_minor: 500 };
    },
  });
  const token = await tokenFor(OWNER_ID, CID, "OWNER", 0);
  for (let i = 0; i < 2; i++) {
    const r = await call(db, "decide_request", { id: "r1", yes: true }, {
      token,
    });
    assertEquals(
      [r.status, r.json?.refund_minor],
      [200, 500],
      JSON.stringify(r.json),
    );
  }
  assertEquals(seen, ["refund", "finish true", "finish true"]);
});
