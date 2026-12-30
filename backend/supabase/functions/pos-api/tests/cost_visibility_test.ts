// Cost fields (avg_cost_mm, unit_cost_mm) are owner/cost_profit
// only. pos-api strips them server-side for every actor without the tick —
// UI hiding is not the control.

import "./test_env.ts";
import { assert, assertEquals } from "jsr:@std/assert@1";
import { createMockDb, type MockDb, type Row } from "./mock_db.ts";
import { signJwt } from "../shared/auth.ts";

const { handleRequest } = await import("../index.ts");

const CID = "cust-cost";
const OWNER_ID = "user-owner-cost";
const INV_ID = "user-inventory-cost"; // pos+inventory ticks, NO cost_profit
const COST_ID = "user-cost-cost"; // pos+inventory+cost_profit
const HIST_ID = "user-history-cost"; // history tick, NO cost_profit
const HIST_COST_ID = "user-history-cost-cost"; // history + cost_profit
const NOW = "2026-12-01T00:00:00Z";

function user(id: string, permissions: string[]): Row {
  return {
    id,
    customer_id: CID,
    username: id,
    role: "CASHIER",
    active: true,
    permissions,
    token_version: 0,
    pw_salt: "",
    pw_hash: "",
    is_demo: false,
    deleted_at: null,
    created_at: NOW,
  };
}

function baseSeed(): Record<string, Row[]> {
  return {
    pos_users: [
      {
        id: OWNER_ID,
        customer_id: CID,
        username: "owner",
        role: "OWNER",
        active: true,
        permissions: [],
        token_version: 0,
        pw_salt: "",
        pw_hash: "",
        is_demo: false,
        deleted_at: null,
        created_at: NOW,
      },
      user(INV_ID, ["pos", "inventory"]),
      user(COST_ID, ["pos", "inventory", "cost_profit"]),
      user(HIST_ID, ["history"]),
      user(HIST_COST_ID, ["history", "cost_profit"]),
    ],
    licenses: [{
      activation_code: "ACT-COST",
      customer_id: CID,
      revoked_at: null,
      expires_at: null,
    }],
    pos_products: [{
      id: "p-1",
      customer_id: CID,
      name: "Sugar",
      code: "SUGAR",
      category: null,
      unit: "Kg",
      pack_units_json: null,
      selling_price_minor_units: 11000,
      bought_price_minor_units: 8000,
      avg_cost_mm: 8000000,
      is_active: 1,
      created_at: NOW,
      updated_at: NOW,
    }],
    sales: [{
      id: "sale-1",
      customer_id: CID,
      receipt_number: "R-1",
      status: "COMPLETED",
      cashier_id: HIST_ID,
      customer_name: null,
      total_minor_units: 11000,
      created_at: NOW,
    }],
    sale_items: [{
      id: "si-1",
      customer_id: CID,
      sale_id: "sale-1",
      product_id: "p-1",
      product_name_snapshot: "Sugar",
      quantity_milliunits: 1000,
      quantity_text: "1 Kg",
      unit_price_snapshot_minor_units: 11000,
      line_total_minor_units: 11000,
      unit_cost_mm: 8000000,
      created_at: NOW,
    }],
    stock_movements: [{
      id: "mv-1",
      customer_id: CID,
      operation_id: null,
      kind: "ADJUSTMENT_IN",
      store_id: "store-1",
      product_id: "p-1",
      quantity_milliunits: 1000,
      unit_cost_mm: 8000000,
      occurred_at: NOW,
      created_at: NOW,
      cloud_seq: 1,
    }],
  };
}

async function callAs(
  db: MockDb,
  action: string,
  body: Record<string, unknown>,
  actor: { id: string; role: string },
): Promise<{ status: number; json: Record<string, any> }> {
  const token = await signJwt({
    sub: actor.id,
    cid: CID,
    role: actor.role,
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

const asInv = (db: MockDb, action: string, body = {}) =>
  callAs(db, action, body, { id: INV_ID, role: "CASHIER" });
const asCost = (db: MockDb, action: string, body = {}) =>
  callAs(db, action, body, { id: COST_ID, role: "CASHIER" });
const asHist = (db: MockDb, action: string, body = {}) =>
  callAs(db, action, body, { id: HIST_ID, role: "CASHIER" });
const asHistCost = (db: MockDb, action: string, body = {}) =>
  callAs(db, action, body, { id: HIST_COST_ID, role: "CASHIER" });
const asOwner = (db: MockDb, action: string, body = {}) =>
  callAs(db, action, body, { id: OWNER_ID, role: "OWNER" });

Deno.test("list_products strips avg_cost_mm without cost_profit", async () => {
  const db = createMockDb(baseSeed());

  const inv = await asInv(db, "list_products");
  assertEquals(inv.status, 200);
  const invProduct = inv.json.products.find((p: Row) => p.id === "p-1");
  // Purchase price stays visible (inventory tick) but the average cost
  // does not.
  assertEquals(invProduct.bought_price_minor_units, 8000);
  assertEquals("avg_cost_mm" in invProduct, false);

  const cost = await asCost(db, "list_products");
  const costProduct = cost.json.products.find((p: Row) => p.id === "p-1");
  assertEquals(costProduct.avg_cost_mm, 8000000);

  const owner = await asOwner(db, "list_products");
  const ownerProduct = owner.json.products.find((p: Row) => p.id === "p-1");
  assertEquals(ownerProduct.avg_cost_mm, 8000000);
});

Deno.test("list_inventory strips avg_cost_mm without cost_profit", async () => {
  const pageItems = [{
    product: {
      id: "p-1",
      customer_id: CID,
      name: "Sugar",
      bought_price_minor_units: 8000,
      avg_cost_mm: 8000000,
      is_active: 1,
    },
    stocks: [],
  }];
  const db = createMockDb(baseSeed(), {
    // Fresh copies per call: the handler strips cost fields in place.
    pos_list_inventory_page: () => ({
      items: JSON.parse(JSON.stringify(pageItems)),
      next_cursor: null,
    }),
  });

  const inv = await asInv(db, "list_inventory");
  assertEquals(inv.status, 200);
  const product = inv.json.items[0].product;
  assertEquals("avg_cost_mm" in product, false);
  assertEquals(product.bought_price_minor_units, 8000);

  const cost = await asCost(db, "list_inventory");
  assertEquals(cost.json.items[0].product.avg_cost_mm, 8000000);
});

Deno.test("search_sales strips unit_cost_mm from items without cost_profit", async () => {
  const db = createMockDb(baseSeed());

  const hist = await asHist(db, "search_sales", { limit: 10 });
  assertEquals(hist.status, 200);
  assertEquals(hist.json.sales.length, 1);
  const item = hist.json.sales[0].items[0];
  assert(item, "expected a hydrated sale item");
  assertEquals("unit_cost_mm" in item, false);
  assertEquals(item.unit_price_snapshot_minor_units, 11000);

  const histCost = await asHistCost(db, "search_sales", { limit: 10 });
  const costItem = histCost.json.sales[0].items[0];
  assertEquals(costItem.unit_cost_mm, 8000000);
});

Deno.test("list_stock_movements strips unit_cost_mm without cost_profit", async () => {
  const db = createMockDb(baseSeed());

  const inv = await asInv(db, "list_stock_movements");
  assertEquals(inv.status, 200);
  assertEquals(inv.json.movements.length, 1);
  assertEquals("unit_cost_mm" in inv.json.movements[0], false);

  const cost = await asCost(db, "list_stock_movements");
  assertEquals(cost.json.movements[0].unit_cost_mm, 8000000);
});

// Bought_price_minor_units is a cost field. A caller without
// cost_profit can neither set it on create nor change it on update —
// the stored value is never lost.
Deno.test("save_product ignores bought price without cost_profit", async () => {
  const db = createMockDb(baseSeed());

  const inv = await asInv(db, "save_product", {
    product: {
      name: "Salt",
      unit: "Kg",
      selling_price_minor_units: 5000,
      bought_price_minor_units: 12345,
    },
  });
  assertEquals(inv.status, 200);
  const created = db.table("pos_products").find((p: Row) => p.name === "Salt");
  assert(created, "expected the product row to be inserted");
  assertEquals("bought_price_minor_units" in created, false);

  const cost = await asCost(db, "save_product", {
    product: {
      name: "Pepper",
      unit: "Kg",
      selling_price_minor_units: 9000,
      bought_price_minor_units: 12345,
    },
  });
  assertEquals(cost.status, 200);
  const costCreated = db.table("pos_products").find((p: Row) =>
    p.name === "Pepper"
  );
  assert(costCreated, "expected the cost-visible product row");
  assertEquals(costCreated.bought_price_minor_units, 12345);
});

Deno.test("update_product keeps the stored bought price without cost_profit", async () => {
  const db = createMockDb(baseSeed());

  const inv = await asInv(db, "update_product", {
    product: {
      id: "p-1",
      name: "Sugar renamed",
      selling_price_minor_units: 12000,
      bought_price_minor_units: 1,
    },
  });
  assertEquals(inv.status, 200);
  const row = db.table("pos_products").find((p: Row) => p.id === "p-1");
  assert(row, "expected product p-1");
  assertEquals(row.name, "Sugar renamed");
  assertEquals(row.bought_price_minor_units, 8000);
});

Deno.test("a web change is logged under the signed-in person", async () => {
  const db = createMockDb(baseSeed());
  const res = await asCost(db, "update_product", {
    user_id: OWNER_ID,
    product: { id: "p-1", name: "Sugar", selling_price_minor_units: 12500 },
  });
  assertEquals(res.status, 200);
  const log = db.rpcCalls.find((c) => c.name === "pos_log_product")!.params!;
  assertEquals(log.p_actor, COST_ID);
  assertEquals((log.p_old as Row).selling_price_minor_units, 11000);
  assertEquals((log.p_new as Row).selling_price_minor_units, 12500);
});

Deno.test("a bought price change is hidden without cost_profit", async () => {
  const seed = baseSeed();
  seed.pos_users.push(user("auditor", ["audit"]));
  seed.pos_audit_logs = ["PRODUCT_COST_CHANGED", "PRODUCT_UPDATED"].map(
    (action, i) => ({
      id: `a-${i}`,
      customer_id: CID,
      user_id: OWNER_ID,
      action,
      details: "",
      created_at: NOW,
    }),
  );
  const db = createMockDb(seed);
  const seen = async (actor: { id: string; role: string }) =>
    (await callAs(db, "list_audit", {}, actor)).json.audit_logs.map((
      l: Row,
    ) => l.action);
  assertEquals(await seen({ id: "auditor", role: "CASHIER" }), [
    "PRODUCT_UPDATED",
  ]);
  assertEquals((await seen({ id: OWNER_ID, role: "OWNER" })).length, 2);
});
