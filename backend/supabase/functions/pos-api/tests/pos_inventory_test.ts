import "./test_env.ts";
import { assert, assertEquals } from "jsr:@std/assert@1";
import { createMockDb, type MockDb, type Row } from "./mock_db.ts";
import { signJwt } from "../shared/auth.ts";

const { handleRequest } = await import("../index.ts");

const CID = "cust-pos";
const OTHER_CID = "cust-other";
const CASHIER_ID = "user-cashier-pos";
const OWNER_ID = "user-owner-pos";
const NOW = "2026-11-28T00:00:00Z";

function baseSeed(): Record<string, Row[]> {
  return {
    pos_users: [
      {
        id: OWNER_ID,
        customer_id: CID,
        username: "0900000000",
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
      {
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
      },
      {
        id: "user-inventory-only",
        customer_id: CID,
        username: "0922222222",
        role: "CASHIER",
        active: true,
        permissions: ["inventory"],
        token_version: 0,
        pw_salt: "",
        pw_hash: "",
        is_demo: false,
        deleted_at: null,
        created_at: NOW,
      },
    ],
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
        auto_picklist: true,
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

async function call(
  db: MockDb,
  action: string,
  body: Record<string, unknown> = {},
) {
  return await callAs(db, action, body, { id: CASHIER_ID, role: "CASHIER" });
}

async function ownerCall(
  db: MockDb,
  action: string,
  body: Record<string, unknown> = {},
) {
  return await callAs(db, action, body, { id: OWNER_ID, role: "OWNER" });
}

Deno.test("POS-only user can list explicitly sellable stores", async () => {
  const db = createMockDb(baseSeed());
  const result = await call(db, "list_sellable_stores");
  assertEquals(result.status, 200);
  assertEquals(result.json.stores, [{ id: "direct", name: "Direct Store" }]);
});

Deno.test("legacy POS product list hides purchase price", async () => {
  const db = createMockDb(baseSeed());
  const cashier = await call(db, "list_products");
  assertEquals(cashier.status, 200);
  assertEquals(cashier.json.products.length, 2);
  for (const product of cashier.json.products) {
    assertEquals("bought_price_minor_units" in product, false);
  }

  const owner = await ownerCall(db, "list_products");
  assertEquals(owner.status, 200);
  assertEquals(owner.json.products.length, 2);
  const sugar = owner.json.products.find((product: Row) =>
    product.id === "sugar"
  );
  assertEquals(sugar.bought_price_minor_units, 8000);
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
      "set_store_auto_picklist",
      "delete_store",
      "list_inventory",
      "create_inventory_product",
      "save_product",
      "update_product",
      "deactivate_product",
      "reactivate_product",
      "list_stores",
      "list_inventory_conflicts",
      "resolve_inventory_conflict",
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

Deno.test("only the cloud owner can classify a store for POS deduction", async () => {
  const db = createMockDb(baseSeed());

  const inventoryUser = await callAs(
    db,
    "set_store_pos_deduction",
    { id: "direct", enabled: false },
    { id: "user-inventory-only", role: "CASHIER" },
  );
  assertEquals(inventoryUser.status, 403);

  const owner = await ownerCall(db, "set_store_pos_deduction", {
    id: "direct",
    enabled: false,
  });
  assertEquals(owner.status, 200);
  assertEquals(
    db.table("stores").find((row) => row.id === "direct")?.pos_direct_deduction,
    false,
  );
});

Deno.test("only the cloud owner can toggle warehouse auto-picklist", async () => {
  const db = createMockDb(baseSeed());

  const cashier = await callAs(
    db,
    "set_store_auto_picklist",
    { id: "direct", enabled: false },
    { id: "user-inventory-only", role: "CASHIER" },
  );
  assertEquals(cashier.status, 403);

  const owner = await ownerCall(db, "set_store_auto_picklist", {
    id: "direct",
    enabled: false,
  });
  assertEquals(owner.status, 200);
  assertEquals(
    db.table("stores").find((row) => row.id === "direct")?.auto_picklist,
    false,
  );
});

Deno.test("inventory sale response reports applied stock and preserves store", async () => {
  const db = createMockDb(baseSeed());
  const item = {
    id: "sale-line-1",
    product_id: "sugar",
    stock_store_id: "direct",
    product_name_snapshot: "Sugar",
    quantity_text: "2",
    billing_quantity_milliunits: 2000,
    unit_price_snapshot_minor_units: 10500,
    line_total_minor_units: 21000,
  };
  const result = await call(db, "insert_sale", {
    sale: {
      id: "sale-inventory-1",
      receipt_number: "REC-INV-1",
      payment_method: "CASH",
      shift_id: "shift-1",
    },
    items: [item],
    device_id: "dev-pos",
  });
  assertEquals(result.status, 200);
  assertEquals(result.json.inventory_status, "APPLIED");
  assertEquals(result.json.conflict_ids, []);
  const rpc = db.rpcCalls.find((c) => c.name === "pos_create_sale");
  assert(rpc);
  assertEquals((rpc.params.p_items as Row[])[0].product_id, "sugar");
  assertEquals((rpc.params.p_items as Row[])[0].stock_store_id, "direct");
});

Deno.test("preserved sale with rejected stock returns an explicit conflict", async () => {
  const db = createMockDb(baseSeed(), {
    pos_create_sale: () => ({
      id: "sale-conflict-1",
      receipt_number: "REC-CONFLICT-1",
      inventory_status: "CONFLICT",
      conflict_ids: ["stock:sale-line-conflict:deduct"],
    }),
  });
  const result = await call(db, "insert_sale", {
    sale: {
      id: "sale-conflict-1",
      receipt_number: "REC-CONFLICT-1",
      payment_method: "CASH",
      shift_id: "shift-1",
    },
    items: [{
      id: "sale-line-conflict",
      product_id: "sugar",
      stock_store_id: "direct",
    }],
  });
  assertEquals(result.status, 409);
  assertEquals(result.json.ok, false);
  assertEquals(result.json.id, "sale-conflict-1");
  assertEquals(result.json.inventory_status, "CONFLICT");
  assertEquals(result.json.conflict_ids, ["stock:sale-line-conflict:deduct"]);
});

Deno.test("unreconciled preserved sale is not reported as synchronized", async () => {
  const db = createMockDb(baseSeed(), {
    pos_create_sale: () => ({
      id: "sale-unreconciled-1",
      receipt_number: "REC-UNRECONCILED-1",
      inventory_status: "UNRECONCILED",
      conflict_ids: [],
    }),
  });
  const result = await call(db, "insert_sale", {
    sale: {
      id: "sale-unreconciled-1",
      receipt_number: "REC-UNRECONCILED-1",
      payment_method: "CASH",
      shift_id: "shift-1",
    },
    items: [{
      id: "sale-line-unreconciled",
      product_id: "sugar",
      stock_store_id: "direct",
    }],
  });
  assertEquals(result.status, 409);
  assertEquals(result.json.ok, false);
  assertEquals(result.json.id, "sale-unreconciled-1");
  assertEquals(result.json.inventory_status, "UNRECONCILED");
});

Deno.test("owner can list persisted inventory conflicts", async () => {
  const conflicts = [{ id: "conflict-1", status: "OPEN" }];
  let captured: Record<string, unknown> = {};
  const db = createMockDb(baseSeed(), {
    pos_list_inventory_conflicts: (params) => {
      captured = params;
      return conflicts;
    },
  });
  const result = await ownerCall(db, "list_inventory_conflicts");
  assertEquals(result.status, 200);
  assertEquals(result.json.conflicts, conflicts);
  assertEquals(captured.p_customer, CID);
  assertEquals(captured.p_user, OWNER_ID);
  assertEquals(captured.p_status, "OPEN");
  assertEquals(captured.p_limit, 100);
});

Deno.test("owner conflict resolution requires a valid physical stock count", async () => {
  const db = createMockDb(baseSeed());
  const missing = await ownerCall(db, "resolve_inventory_conflict", {
    conflict_id: "conflict-1",
    note: "Physical count not supplied",
  });
  assertEquals(missing.status, 400);

  const negative = await ownerCall(db, "resolve_inventory_conflict", {
    conflict_id: "conflict-1",
    counted_on_hand_milliunits: -1,
    note: "Negative count must be rejected",
  });
  assertEquals(negative.status, 400);
});

Deno.test("owner conflict resolution is tenant-scoped and audited", async () => {
  let captured: Record<string, unknown> = {};
  const db = createMockDb(baseSeed(), {
    pos_resolve_inventory_conflict: (params) => {
      captured = params;
      return { id: "conflict-1", status: "RESOLVED", duplicate: false };
    },
  });
  const result = await ownerCall(db, "resolve_inventory_conflict", {
    conflict_id: "conflict-1",
    counted_on_hand_milliunits: 2750,
    note: "Physical stock counted and corrected by owner",
  });
  assertEquals(result.status, 200);
  assertEquals(result.json.status, "RESOLVED");
  assertEquals(captured.p_customer, CID);
  assertEquals(captured.p_user, OWNER_ID);
  assertEquals(captured.p_conflict_id, "conflict-1");
  assertEquals(captured.p_counted_on_hand_milliunits, 2750);
  const audit = db.table("pos_audit_logs").find((row) =>
    row.action === "INVENTORY_CONFLICT_RESOLVED"
  );
  assert(audit);
  assertEquals(audit.customer_id, CID);
  assertEquals(audit.user_id, OWNER_ID);
});
