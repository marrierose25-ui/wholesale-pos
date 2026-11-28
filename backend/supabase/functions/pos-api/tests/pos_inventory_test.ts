import "./test_env.ts";
import { assertEquals } from "jsr:@std/assert@1";
import { createMockDb, type MockDb, type Row } from "./mock_db.ts";
import { signJwt } from "../shared/auth.ts";

const { handleRequest } = await import("../index.ts");

const CID = "cust-pos";
const OTHER_CID = "cust-other";
const CASHIER_ID = "user-cashier-pos";
const NOW = "2026-11-28T00:00:00Z";

function baseSeed(): Record<string, Row[]> {
  return {
    pos_users: [{
      id: CASHIER_ID,
      customer_id: CID,
      username: "0911111111",
      role: "CASHIER",
      active: true,
      permissions: ["pos"],
      token_version: 0,
      pw_salt: "",
      pw_hash: "",
      is_demo: false,
      deleted_at: null,
      created_at: NOW,
    }],
    licenses: [{
      activation_code: "ACT-POS",
      customer_id: CID,
      revoked_at: null,
      expires_at: null,
    }],
    stores: [
      {
        id: "direct",
        customer_id: CID,
        name: "Direct Store",
        pos_direct_deduction: true,
        deleted_at: null,
        created_at: NOW,
        updated_at: NOW,
      },
      {
        id: "warehouse",
        customer_id: CID,
        name: "Warehouse Store",
        pos_direct_deduction: false,
        deleted_at: null,
        created_at: NOW,
        updated_at: NOW,
      },
      {
        id: "other",
        customer_id: OTHER_CID,
        name: "Other Tenant",
        pos_direct_deduction: true,
        deleted_at: null,
        created_at: NOW,
        updated_at: NOW,
      },
    ],
    store_inventory: [
      {
        id: "si-direct-sugar",
        customer_id: CID,
        store_id: "direct",
        product_id: "sugar",
        on_hand_milliunits: 12500,
        reorder_milliunits: 1000,
        deleted_at: null,
        created_at: NOW,
        updated_at: NOW,
      },
      {
        id: "si-direct-inactive",
        customer_id: CID,
        store_id: "direct",
        product_id: "inactive",
        on_hand_milliunits: 5000,
        reorder_milliunits: 0,
        deleted_at: null,
        created_at: NOW,
        updated_at: NOW,
      },
      {
        id: "si-warehouse-rice",
        customer_id: CID,
        store_id: "warehouse",
        product_id: "rice",
        on_hand_milliunits: 9000,
        reorder_milliunits: 0,
        deleted_at: null,
        created_at: NOW,
        updated_at: NOW,
      },
    ],
    pos_products: [
      {
        id: "sugar",
        customer_id: CID,
        name: "Sugar",
        code: "SUGAR",
        category: null,
        unit: "Kg",
        selling_price_minor_units: 11000,
        bought_price_minor_units: 8000,
        is_active: 1,
        created_at: NOW,
        updated_at: NOW,
      },
      {
        id: "inactive",
        customer_id: CID,
        name: "Inactive Sugar",
        code: "OLD",
        category: null,
        unit: "Kg",
        selling_price_minor_units: 9000,
        bought_price_minor_units: 7000,
        is_active: 0,
        created_at: NOW,
        updated_at: NOW,
      },
      {
        id: "rice",
        customer_id: CID,
        name: "Rice",
        code: "RICE",
        category: null,
        unit: "Kg",
        selling_price_minor_units: 15000,
        bought_price_minor_units: 10000,
        is_active: 1,
        created_at: NOW,
        updated_at: NOW,
      },
    ],
    product_images: [],
  };
}

async function call(
  db: MockDb,
  action: string,
  body: Record<string, unknown> = {},
): Promise<{ status: number; json: Record<string, any> }> {
  const token = await signJwt({
    sub: CASHIER_ID,
    cid: CID,
    role: "CASHIER",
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

Deno.test("POS-only user can list explicitly sellable stores", async () => {
  const db = createMockDb(baseSeed());
  const result = await call(db, "list_sellable_stores");
  assertEquals(result.status, 200);
  assertEquals(result.json.stores, [{ id: "direct", name: "Direct Store" }]);
});

Deno.test("POS-only lookup is store-scoped and hides purchase price", async () => {
  const db = createMockDb(baseSeed());
  const result = await call(db, "search_pos_products", {
    store_id: "direct",
    query: "sug",
  });
  assertEquals(result.status, 200);
  assertEquals(result.json.matches.length, 1);
  const match = result.json.matches[0];
  assertEquals(match.product.id, "sugar");
  assertEquals(match.store_id, "direct");
  assertEquals(match.store_name, "Direct Store");
  assertEquals(match.on_hand_milliunits, 12500);
  assertEquals("bought_price_minor_units" in match.product, false);
});

Deno.test("POS lookup refuses warehouse and other-tenant stores", async () => {
  const db = createMockDb(baseSeed());
  for (const storeId of ["warehouse", "other", "missing"]) {
    const result = await call(db, "search_pos_products", {
      store_id: storeId,
      query: "",
    });
    assertEquals(result.status, 404);
  }
});

Deno.test("POS-only user cannot manage stores or inventory", async () => {
  const db = createMockDb(baseSeed());
  for (
    const action of [
      "create_store",
      "set_store_pos_deduction",
      "delete_store",
      "list_inventory",
      "create_inventory_product",
    ]
  ) {
    const result = await call(db, action, {
      id: "direct",
      name: "New Store",
      enabled: true,
    });
    assertEquals(result.status, 403);
  }
});
