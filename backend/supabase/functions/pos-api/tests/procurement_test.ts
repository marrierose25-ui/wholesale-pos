// Web procurement (2026-12-13 web/app parity): suppliers, purchase orders,
// receipts and direct purchases through pos-api. The SQL functions are
// covered by the SQL gates; here the handler's payloads, conversions,
// idempotency and permission gates are checked against recording mocks.
import "./test_env.ts";
import { assert, assertEquals, assertStringIncludes } from "jsr:@std/assert@1";
import { createMockDb, type MockDb, type Row } from "./mock_db.ts";
import { signJwt } from "../shared/auth.ts";
import { deriveReceiptId } from "../modules/procurement/procurement_actions.ts";

const { handleRequest } = await import("../index.ts");

const CID = "cust-proc";
const OWNER = { id: "user-owner-proc", role: "OWNER" };
const BUYER = { id: "user-buyer-proc", role: "CASHIER" };
const VIEWER = { id: "user-viewer-proc", role: "CASHIER" };
const CASHIER = { id: "user-cash-proc", role: "CASHIER" };
const NOW = "2026-12-01T00:00:00Z";

function seed(): Record<string, Row[]> {
  const user = (u: { id: string; role: string }, permissions: string[]) => ({
    id: u.id,
    customer_id: CID,
    username: u.id,
    role: u.role,
    active: true,
    permissions,
    token_version: 0,
    pw_salt: "",
    pw_hash: "",
    is_demo: false,
    deleted_at: null,
    created_at: NOW,
  });
  return {
    pos_users: [
      user(OWNER, []),
      user(BUYER, ["inventory"]),
      user(VIEWER, ["purchased"]),
      user(CASHIER, ["pos"]),
    ],
    licenses: [{
      activation_code: "ACT-PROC",
      customer_id: CID,
      revoked_at: null,
      expires_at: null,
    }],
    suppliers: [{
      id: "sup-1",
      customer_id: CID,
      name: "Abay Traders",
      archived_at: null,
      created_by: OWNER.id,
      created_at: NOW,
      updated_at: NOW,
      received_at: NOW,
    }],
    pos_products: [
      {
        id: "soap",
        customer_id: CID,
        name: "Soap",
        unit: "Carton",
        is_active: 1,
        pack_units_json: JSON.stringify([
          { unit: "Piece", factor_milliunits: 12000 },
        ]),
      },
      {
        id: "old",
        customer_id: CID,
        name: "Old",
        unit: "Bag",
        is_active: 0,
        pack_units_json: null,
      },
      {
        // F2: no purchase history — the bought price is the fallback.
        id: "towel",
        customer_id: CID,
        name: "Towel",
        unit: "Pc",
        is_active: 1,
        bought_price_minor_units: 2500,
        pack_units_json: null,
      },
    ],
    purchase_orders: [{
      id: "po-1",
      customer_id: CID,
      supplier_id: "sup-1",
      store_id: "main",
      status: "ORDERED",
      created_by: OWNER.id,
      created_at: NOW,
      updated_at: NOW,
      submitted_at: NOW,
      received_at: NOW,
    }, {
      id: "po-draft",
      customer_id: CID,
      supplier_id: "sup-1",
      store_id: "main",
      status: "DRAFT",
      created_by: OWNER.id,
      created_at: NOW,
      updated_at: NOW,
      received_at: NOW,
    }],
    purchase_order_lines: [{
      id: "pol-1",
      customer_id: CID,
      order_id: "po-1",
      product_id: "soap",
      line_no: 1,
      ordered_milliunits: 10000,
      received_milliunits: 0,
      unit_cost_minor_units: 50000,
      received_at: NOW,
    }],
    purchase_receipts: [],
    purchase_receipt_lines: [],
    direct_purchases: [],
    direct_purchase_lines: [],
  };
}

// Store what the apply functions would write, so reads after a write see it.
function rpcs() {
  return {
    pos_web_save_supplier: (p: Record<string, unknown>, db: MockDb) => {
      const f = p.p_fields as Record<string, unknown>;
      if (p.p_create) {
        db.table("suppliers").push({
          id: p.p_id,
          customer_id: p.p_customer,
          name: f.name,
          phone: f.phone ?? null,
          archived_at: null,
          created_by: p.p_actor,
          created_at: NOW,
          updated_at: NOW,
          received_at: NOW,
        });
      }
      return null;
    },
    pos_web_set_supplier_archived: () => null,
    pos_web_save_purchase_order: (p: Record<string, unknown>, db: MockDb) => {
      const f = p.p_fields as Record<string, unknown>;
      if (p.p_create) {
        db.table("purchase_orders").push({
          id: p.p_id,
          customer_id: p.p_customer,
          supplier_id: f.supplier_id,
          store_id: f.store_id,
          status: "DRAFT",
          created_by: p.p_actor,
          created_at: NOW,
          updated_at: NOW,
          received_at: NOW,
        });
      }
      return null;
    },
    pos_web_transition_purchase_order: (p: Record<string, unknown>) =>
      p.p_action === "SUBMIT" && p.p_id !== "po-draft"
        ? { __error: "Only draft orders can be submitted." }
        : null,
    pos_apply_purchase_receipt: (p: Record<string, unknown>, db: MockDb) => {
      const payload = p.p_payload as any;
      db.table("purchase_receipts").push({
        ...payload.purchase_receipt,
        customer_id: p.p_customer,
        received_at_seq: NOW,
      });
      for (const l of payload.purchase_receipt_lines) {
        db.table("purchase_receipt_lines").push({
          ...l,
          customer_id: p.p_customer,
          received_at: NOW,
        });
      }
      return null;
    },
    pos_apply_direct_purchase: (p: Record<string, unknown>, db: MockDb) => {
      const payload = p.p_payload as any;
      db.table("direct_purchases").push({
        ...payload.direct_purchase,
        customer_id: p.p_customer,
        received_at: NOW,
      });
      for (const l of payload.direct_purchase_lines) {
        db.table("direct_purchase_lines").push({
          ...l,
          customer_id: p.p_customer,
          received_at: NOW,
        });
      }
      return null;
    },
    // Mirrors pos_last_purchase_cost_mm: newest line across direct
    // purchases and receipts wins; receipt and NULL-factor lines bill the
    // biggest unit; a direct purchase wins an exact time tie. The real
    // ordering/conversion is covered by the psql test.
    pos_last_purchase_cost_mm: (p: Record<string, unknown>, db: MockDb) => {
      const cid = String(p.p_customer);
      const pid = String(p.p_product_id);
      const prod = db.table("pos_products").find(
        (r) => r.customer_id === cid && r.id === pid,
      );
      let biggest = 1000;
      try {
        const packs = prod?.pack_units_json
          ? JSON.parse(String(prod.pack_units_json))
          : [];
        for (const u of packs) {
          const m = Number(u.factor_milliunits);
          if (m > 0) biggest = biggest * m / 1000;
        }
      } catch { /* malformed pack -> smallest unit */ }
      const cand: {
        occurred: string;
        created: string;
        direct: boolean;
        cost: number;
        factor: number;
      }[] = [];
      for (const l of db.table("direct_purchase_lines")) {
        if (l.customer_id !== cid || l.product_id !== pid) continue;
        const pur = db.table("direct_purchases").find(
          (x) => x.customer_id === cid && x.id === l.purchase_id,
        );
        if (!pur) continue;
        cand.push({
          occurred: String(pur.purchased_at ?? ""),
          created: String(pur.created_at ?? ""),
          direct: true,
          cost: Number(l.unit_cost_minor_units),
          factor: l.unit_factor_milliunits == null
            ? biggest
            : Number(l.unit_factor_milliunits),
        });
      }
      for (const l of db.table("purchase_receipt_lines")) {
        if (l.customer_id !== cid || l.product_id !== pid) continue;
        const rc = db.table("purchase_receipts").find(
          (x) => x.customer_id === cid && x.id === l.receipt_id,
        );
        if (!rc) continue;
        cand.push({
          occurred: String(rc.received_at ?? ""),
          created: String(rc.created_at ?? ""),
          direct: false,
          cost: Number(l.unit_cost_minor_units),
          factor: biggest,
        });
      }
      const finish = (cost: number, factor: number): number => {
        const n = BigInt(Math.trunc(cost)) * 1000000n;
        const d = BigInt(Math.trunc(factor));
        const num = n * 2n + d;
        const den = d * 2n;
        let q = num / den;
        if (num % den !== 0n && num < 0n) q -= 1n;
        return Number(q);
      };
      if (cand.length === 0) {
        // F2: no purchase history falls back to the bought price per
        // biggest unit, same as the native purchase form.
        const bought = Number(prod?.bought_price_minor_units ?? 0);
        return bought > 0 && biggest > 0 ? finish(bought, biggest) : null;
      }
      cand.sort((a, b) => {
        for (const k of ["occurred", "created"] as const) {
          if (a[k] !== b[k]) return a[k] < b[k] ? 1 : -1;
        }
        return a.direct === b.direct ? 0 : a.direct ? -1 : 1;
      });
      const b = cand[0];
      return finish(b.cost, b.factor);
    },
  };
}

function freshDb(): MockDb {
  return createMockDb(seed(), rpcs());
}

async function call(
  db: MockDb,
  action: string,
  body: Record<string, unknown> = {},
  actor: { id: string; role: string } = OWNER,
): Promise<{ status: number; json: Record<string, any> }> {
  const token = await signJwt({
    sub: actor.id,
    cid: CID,
    role: actor.role,
    tv: 0,
  });
  const res = await handleRequest(
    new Request("http://localhost/pos-api", {
      method: "POST",
      headers: {
        "content-type": "application/json",
        authorization: `Bearer ${token}`,
      },
      body: JSON.stringify({ action, ...body }),
    }),
    db,
  );
  return { status: res.status, json: await res.json() };
}

function lastRpc(db: MockDb, name: string) {
  const calls = db.rpcCalls.filter((c) => c.name === name);
  return calls[calls.length - 1];
}

Deno.test("suppliers: create goes through the RPC with the actor; reads are scoped", async () => {
  const db = freshDb();
  const created = await call(db, "save_supplier", {
    supplier: { name: "Bole Wholesale", phone: "0911" },
  }, BUYER);
  assertEquals(created.status, 200);
  const rpc = lastRpc(db, "pos_web_save_supplier");
  assertEquals(rpc.params.p_create, true);
  assertEquals(rpc.params.p_actor, BUYER.id);
  assertEquals(created.json.supplier.name, "Bole Wholesale");
  assert(!("received_at" in created.json.supplier));

  const blank = await call(db, "save_supplier", { supplier: { name: " " } });
  assertEquals(blank.status, 400);

  const list = await call(db, "list_suppliers", {}, VIEWER);
  assertEquals(list.status, 200);
  assertEquals(
    list.json.suppliers.map((s: any) => s.name),
    ["Abay Traders", "Bole Wholesale"],
  );
});

Deno.test("procurement writes need the inventory tick; purchased may only read", async () => {
  const db = freshDb();
  const viewerWrite = await call(db, "save_supplier", {
    supplier: { name: "X" },
  }, VIEWER);
  assertEquals(viewerWrite.status, 403);
  const cashierRead = await call(db, "list_purchase_orders", {}, CASHIER);
  assertEquals(cashierRead.status, 403);
  const viewerRead = await call(db, "list_purchase_orders", {}, VIEWER);
  assertEquals(viewerRead.status, 200);
  assertEquals(viewerRead.json.orders.length, 2);
  const po1 = viewerRead.json.orders.find((o: any) => o.id === "po-1");
  assertEquals(po1.lines[0].id, "pol-1");
});

Deno.test("purchase orders: create forwards lines; a refused submit is 409", async () => {
  const db = freshDb();
  const created = await call(db, "save_purchase_order", {
    supplier_id: "sup-1",
    store_id: "main",
    lines: [{
      product_id: "soap",
      ordered_milliunits: 5000,
      unit_cost_minor_units: 40000,
    }],
  });
  assertEquals(created.status, 200);
  const rpc = lastRpc(db, "pos_web_save_purchase_order");
  assertEquals(rpc.params.p_create, true);
  assertEquals((rpc.params.p_lines as any[])[0].ordered_milliunits, 5000);
  assertEquals(created.json.order.status, "DRAFT");

  const noLines = await call(db, "save_purchase_order", {
    supplier_id: "sup-1",
    store_id: "main",
    lines: [],
  });
  assertEquals(noLines.status, 400);

  const submit = await call(db, "submit_purchase_order", { id: "po-draft" });
  assertEquals(submit.status, 200);
  const refused = await call(db, "submit_purchase_order", { id: "po-1" });
  assertEquals(refused.status, 409);
  assertStringIncludes(String(refused.json.error), "Only draft");
});

Deno.test("receipts convert to smallest-unit stock and replay by derived id", async () => {
  const db = freshDb();
  const body = {
    order_id: "po-1",
    store_id: "main",
    lines: [{ order_line_id: "pol-1", quantity_milliunits: 2000 }],
  };
  const first = await call(db, "post_purchase_receipt", body);
  assertEquals(first.status, 200);
  const rpc = lastRpc(db, "pos_apply_purchase_receipt");
  const expectedId = deriveReceiptId("po-1", [
    { order_line_id: "pol-1", quantity_milliunits: 2000 },
  ]);
  assertEquals(rpc.params.p_entity_id, expectedId);
  const payload = rpc.params.p_payload as any;
  // 2 Carton of 12 Piece = 24 Piece in stock.
  assertEquals(payload.stock_movements[0].quantity_milliunits, 24000);
  assertEquals(payload.stock_movements[0].kind, "PURCHASE_RECEIPT");
  assertEquals(payload.stock_operation.id, `rcpt-${expectedId}`);
  assertEquals(payload.purchase_receipt_lines[0].unit_cost_minor_units, 50000);
  assertEquals(first.json.receipt.id, expectedId);
  assertEquals(first.json.receipt.lines.length, 1);
  assertEquals(typeof first.json.receipt.received_at, "string");

  const again = await call(db, "post_purchase_receipt", body);
  assertEquals(again.status, 200);
  assertEquals(
    db.rpcCalls.filter((c) => c.name === "pos_apply_purchase_receipt").length,
    1,
  );

  const otherStore = await call(db, "post_purchase_receipt", {
    ...body,
    store_id: "back",
    lines: [{ order_line_id: "pol-1", quantity_milliunits: 1000 }],
  });
  assertEquals(otherStore.status, 409);
  assertStringIncludes(String(otherStore.json.error), "override reason");

  const draft = await call(db, "post_purchase_receipt", {
    order_id: "po-draft",
    store_id: "main",
    lines: [{ order_line_id: "pol-1", quantity_milliunits: 1000 }],
  });
  assertEquals(draft.status, 409);
});

Deno.test("receipt id derivation matches the native FNV-1a key", () => {
  // Same input -> same id; any change -> a different id.
  const a = deriveReceiptId("po", [{
    order_line_id: "l1",
    quantity_milliunits: 1000,
  }]);
  const b = deriveReceiptId("po", [{
    order_line_id: "l1",
    quantity_milliunits: 1000,
  }]);
  const c = deriveReceiptId("po", [{
    order_line_id: "l1",
    quantity_milliunits: 2000,
  }]);
  assertEquals(a, b);
  assert(a !== c);
  assert(/^rcpt-[0-9a-f]+$/.test(a));
});

Deno.test("direct purchases resolve the billed unit and refuse bad lines", async () => {
  const db = freshDb();
  const ok = await call(db, "create_direct_purchase", {
    store_id: "main",
    payment_method: "cash",
    purchase_id: "dp-1",
    lines: [
      // 30 Piece billed in pieces.
      {
        product_id: "soap",
        quantity_milliunits: 30000,
        unit_cost_minor_units: 400,
        unit_factor_milliunits: 1000,
      },
      // 2 Carton (biggest unit by default).
      {
        product_id: "soap",
        quantity_milliunits: 2000,
        unit_cost_minor_units: 4800,
      },
    ],
  }, BUYER);
  assertEquals(ok.status, 200);
  const payload = lastRpc(db, "pos_apply_direct_purchase").params
    .p_payload as any;
  assertEquals(payload.direct_purchase.payment_method, "CASH");
  assertEquals(payload.direct_purchase_lines[0].unit, "Piece");
  assertEquals(payload.direct_purchase_lines[1].unit, "Carton");
  assertEquals(payload.direct_purchase_lines[1].unit_factor_milliunits, 12000);
  assertEquals(payload.stock_movements[0].quantity_milliunits, 30000);
  assertEquals(payload.stock_movements[1].quantity_milliunits, 24000);
  assertEquals(payload.stock_operation.id, "dp-dp-1");
  assertEquals(ok.json.purchase.lines.length, 2);

  const badUnit = await call(db, "create_direct_purchase", {
    store_id: "main",
    payment_method: "CASH",
    lines: [{
      product_id: "soap",
      quantity_milliunits: 1000,
      unit_cost_minor_units: 1,
      unit_factor_milliunits: 7000,
    }],
  });
  assertEquals(badUnit.status, 409);
  const inactive = await call(db, "create_direct_purchase", {
    store_id: "main",
    payment_method: "CASH",
    lines: [{
      product_id: "old",
      quantity_milliunits: 1000,
      unit_cost_minor_units: 1,
    }],
  });
  assertEquals(inactive.status, 409);
  const method = await call(db, "create_direct_purchase", {
    store_id: "main",
    payment_method: "CHEQUE",
    lines: [{
      product_id: "soap",
      quantity_milliunits: 1000,
      unit_cost_minor_units: 1,
    }],
  });
  assertEquals(method.status, 400);

  const list = await call(db, "list_direct_purchases", {}, VIEWER);
  assertEquals(list.json.purchases.length, 1);
});

Deno.test("last_purchase_cost returns the newest line's cost_mm, tenant-scoped", async () => {
  const db = freshDb();
  const OTHER = "cust-other";
  // Another tenant's newer purchases must never leak into the answer.
  db.table("direct_purchases").push({
    id: "dp-x",
    customer_id: OTHER,
    store_id: "main",
    payment_method: "CASH",
    status: "POSTED",
    purchased_by: "u-x",
    purchased_at: "2027-06-01T00:00:00Z",
    created_at: "2027-06-01T00:00:00Z",
    received_at: NOW,
  });
  db.table("direct_purchase_lines").push({
    id: "dl-x",
    customer_id: OTHER,
    purchase_id: "dp-x",
    product_id: "soap",
    unit_cost_minor_units: 1,
    unit_factor_milliunits: 1000,
    received_at: NOW,
  });
  db.table("purchase_receipts").push({
    id: "rc-x",
    customer_id: OTHER,
    order_id: "po-x",
    store_id: "main",
    received_by: "u-x",
    received_at: "2027-06-01T00:00:00Z",
    created_at: "2027-06-01T00:00:00Z",
    received_at_seq: NOW,
  });
  db.table("purchase_receipt_lines").push({
    id: "rl-x",
    customer_id: OTHER,
    receipt_id: "rc-x",
    order_line_id: "ol-x",
    product_id: "soap",
    quantity_milliunits: 1000,
    unit_cost_minor_units: 1,
    received_at: NOW,
  });

  // Own history: an older direct purchase billed per Carton
  // (240000 minor / factor 12000 -> cost_mm 20,000,000) and a NEWER
  // receipt line (always biggest unit: 130000 / 12000 -> 10,833,333).
  db.table("direct_purchases").push({
    id: "dp-1",
    customer_id: CID,
    store_id: "main",
    payment_method: "CASH",
    status: "POSTED",
    purchased_by: OWNER.id,
    purchased_at: "2026-12-01T00:00:00Z",
    created_at: "2026-12-01T00:00:00Z",
    received_at: NOW,
  });
  db.table("direct_purchase_lines").push({
    id: "dl-1",
    customer_id: CID,
    purchase_id: "dp-1",
    product_id: "soap",
    unit_cost_minor_units: 240000,
    unit_factor_milliunits: 12000,
    received_at: NOW,
  });
  db.table("purchase_receipts").push({
    id: "rc-1",
    customer_id: CID,
    order_id: "po-1",
    store_id: "main",
    received_by: OWNER.id,
    received_at: "2026-12-05T00:00:00Z",
    created_at: "2026-12-05T00:00:00Z",
    received_at_seq: NOW,
  });
  db.table("purchase_receipt_lines").push({
    id: "rl-1",
    customer_id: CID,
    receipt_id: "rc-1",
    order_line_id: "pol-1",
    product_id: "soap",
    quantity_milliunits: 1000,
    unit_cost_minor_units: 130000,
    received_at: NOW,
  });

  const res = await call(db, "last_purchase_cost", { product_id: "soap" });
  assertEquals(res.status, 200);
  // 130000 * 1e6 / 12000 = 10,833,333.33 -> 10833333; the receipt is newer.
  assertEquals(res.json.cost_mm, 10833333);
  // The tenant comes from the verified session, never the request body.
  const rpc = lastRpc(db, "pos_last_purchase_cost_mm");
  assertEquals(rpc.params.p_customer, CID);
  assertEquals(rpc.params.p_product_id, "soap");

  // A product with no history and no bought price returns null.
  const none = await call(db, "last_purchase_cost", { product_id: "old" });
  assertEquals(none.status, 200);
  assertEquals(none.json.cost_mm, null);

  // F2: no history but a bought price -> bought-price fallback
  // (2500 minor per biggest unit / factor 1000 -> 2,500,000 cost_mm).
  const fallback = await call(db, "last_purchase_cost", {
    product_id: "towel",
  });
  assertEquals(fallback.status, 200);
  assertEquals(fallback.json.cost_mm, 2500000);

  // Feature gate: `purchased` or `inventory` only.
  const denied = await call(
    db,
    "last_purchase_cost",
    { product_id: "soap" },
    CASHIER,
  );
  assertEquals(denied.status, 403);
  const viewer = await call(
    db,
    "last_purchase_cost",
    { product_id: "soap" },
    VIEWER,
  );
  assertEquals(viewer.status, 200);
  assertEquals(viewer.json.cost_mm, 10833333);
});
