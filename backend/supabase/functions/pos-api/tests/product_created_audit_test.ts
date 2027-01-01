// Creating a product from the browser logs one pos_log_product change with the
// old row null and the new row, and writes no old PRODUCT_CREATED_MULTI row.

import "./test_env.ts";
import { assertEquals } from "jsr:@std/assert@1";
import { createMockDb, type MockDb, type Row } from "./mock_db.ts";
import { signJwt } from "../shared/auth.ts";

const { handleRequest } = await import("../index.ts");

const CID = "cust-1";
const OWNER_ID = "user-owner-1";
const NEW_ROW: Row = {
  id: "p-new",
  customer_id: CID,
  name: "Flour",
  unit: "pcs",
  selling_price_minor_units: 5000,
  bought_price_minor_units: 4000,
  is_active: 1,
};

function seed(): Record<string, Row[]> {
  return {
    pos_users: [{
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
    }],
    licenses: [{
      activation_code: "ACT-CODE",
      customer_id: CID,
      revoked_at: null,
      expires_at: null,
    }],
    pos_products: [{ ...NEW_ROW }],
  };
}

async function call(
  db: MockDb,
  action: string,
  body: Record<string, unknown>,
): Promise<{ status: number; json: Record<string, unknown> }> {
  const token = await signJwt({
    sub: OWNER_ID,
    cid: CID,
    role: "OWNER",
    tv: 0,
  });
  const req = new Request("http://localhost/pos-api", {
    method: "POST",
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${token}`,
    },
    body: JSON.stringify({ action, ...body }),
  });
  const res = await handleRequest(req, db);
  return { status: res.status, json: await res.json() };
}

const product = {
  id: "p-new",
  name: "Flour",
  unit: "pcs",
  selling_price_minor_units: 5000,
  bought_price_minor_units: 4000,
  workers_price_minor_units: 700,
};

function assertLogged(db: MockDb) {
  const logged = db.rpcCalls.filter((c) => c.name === "pos_log_product");
  assertEquals(logged.length, 1);
  assertEquals(logged[0].params.p_old, null);
  assertEquals(logged[0].params.p_new, NEW_ROW);
  const old = db.table("pos_audit_logs").filter((r) =>
    String(r.action).startsWith("PRODUCT_CREATED")
  );
  assertEquals(old, []);
  const made = db.rpcCalls.find((c) =>
    c.name.startsWith("pos_create_inventory_product")
  )!;
  const sent = made.params.p_product as Record<string, unknown>;
  assertEquals(sent.workers_price_minor_units, 700);
}

Deno.test("create_inventory_product logs the new row once", async () => {
  const db = createMockDb(seed(), {
    pos_create_inventory_product: () => ({ product_id: "p-new" }),
  });
  const r = await call(db, "create_inventory_product", {
    product,
    store_id: "s-1",
    on_hand_milliunits: 1000,
    reorder_milliunits: 100,
  });
  assertEquals(r.status, 200);
  assertLogged(db);
});

Deno.test("create_inventory_product_multi logs the new row once", async () => {
  const db = createMockDb(seed(), {
    pos_create_inventory_product_multi: () => ({ product_id: "p-new" }),
  });
  const r = await call(db, "create_inventory_product_multi", {
    product,
    store_stocks: [{
      store_id: "s-1",
      on_hand_milliunits: 1000,
      reorder_milliunits: 100,
    }],
  });
  assertEquals(r.status, 200);
  assertLogged(db);
});

Deno.test("a missing new row is an error, not an old audit row", async () => {
  const db = createMockDb({ ...seed(), pos_products: [] }, {
    pos_create_inventory_product: () => ({ product_id: "p-missing" }),
  });
  const r = await call(db, "create_inventory_product", {
    product,
    store_id: "s-1",
    on_hand_milliunits: 1000,
    reorder_milliunits: 100,
  });
  assertEquals(r.status, 500);
  assertEquals(r.json.ok, false);
  assertEquals(db.rpcCalls.filter((c) => c.name === "pos_log_product"), []);
});
