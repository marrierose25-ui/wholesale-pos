// Web stock operations (2026-12-13 web/app parity): adjust, transfer,
// stocktake start/confirm/cancel and the ledger reads. The rpc mock applies
// movements the way pos_apply_stock_operation does, so balances are checked
// end to end through the handler.
import "./test_env.ts";
import { assert, assertEquals, assertStringIncludes } from "jsr:@std/assert@1";
import { createMockDb, type MockDb, type Row } from "./mock_db.ts";
import { signJwt } from "../shared/auth.ts";

const { handleRequest } = await import("../index.ts");
const { withStockUnits } = await import(
  "../modules/pickups/pickup_actions.ts"
);

const CID = "cust-stock";
const OTHER_CID = "cust-stock-other";
const OWNER_ID = "user-owner-stock";
const POS_ONLY_ID = "user-pos-stock";
const NOW = "2026-12-01T00:00:00Z";

function seed(): Record<string, Row[]> {
  const user = (id: string, role: string, permissions: string[]) => ({
    id,
    customer_id: CID,
    username: id,
    role,
    active: true,
    permissions,
    token_version: 0,
    pw_salt: "",
    pw_hash: "",
    is_demo: false,
    deleted_at: null,
    created_at: NOW,
  });
  const store = (id: string, customer = CID) => ({
    id,
    customer_id: customer,
    name: id.toUpperCase(),
    deleted_at: null,
    created_at: NOW,
    updated_at: NOW,
  });
  return {
    pos_users: [
      user(OWNER_ID, "OWNER", []),
      user(POS_ONLY_ID, "CASHIER", ["pos"]),
    ],
    licenses: [{
      activation_code: "ACT-STOCK",
      customer_id: CID,
      revoked_at: null,
      expires_at: null,
    }],
    stores: [store("main"), store("back"), store("theirs", OTHER_CID)],
    pos_products: [{
      id: "soap",
      customer_id: CID,
      name: "Soap",
      unit: "Carton",
      is_active: 1,
      selling_price_minor_units: 1000,
    }],
    store_inventory: [
      {
        id: "si-main-soap",
        customer_id: CID,
        store_id: "main",
        product_id: "soap",
        on_hand_milliunits: 10000,
        reorder_milliunits: 12000,
        deleted_at: null,
      },
      {
        id: "si-theirs-soap",
        customer_id: OTHER_CID,
        store_id: "theirs",
        product_id: "soap",
        on_hand_milliunits: 99000,
        reorder_milliunits: 0,
        deleted_at: null,
      },
    ],
    stock_operations: [],
    stock_movements: [],
    stocktake_lines: [],
  };
}

const OUT = new Set(["ADJUSTMENT_OUT", "TRANSFER_OUT", "STOCKTAKE_OUT"]);

// Minimal pos_apply_stock_operation: upsert the header (POSTED/CANCELLED
// stick), add lines, and when POSTED apply each new movement with the
// negative-balance guard, creating a transfer destination row.
function applyOp(p: Record<string, unknown>, db: MockDb) {
  const payload = p.p_payload as any;
  const so = payload.stock_operation;
  const ops = db.table("stock_operations");
  let op = ops.find((o) =>
    o.customer_id === p.p_customer && o.id === p.p_entity_id
  );
  if (op && (op.status === "POSTED" || op.status === "CANCELLED")) {
    return null;
  }
  // Check balances first so a refused operation changes nothing.
  if (so.status === "POSTED") {
    const pending = new Map<string, number>();
    for (const m of payload.stock_movements ?? []) {
      const key = `${m.store_id}|${m.product_id}`;
      const row = db.table("store_inventory").find((r) =>
        r.customer_id === p.p_customer && r.store_id === m.store_id &&
        r.product_id === m.product_id
      );
      const base = pending.get(key) ?? Number(row?.on_hand_milliunits ?? 0);
      const next = base +
        (OUT.has(m.kind) ? -m.quantity_milliunits : m.quantity_milliunits);
      if (next < 0) {
        return { __error: `Insufficient stock for stock operation ${so.id}.` };
      }
      pending.set(key, next);
    }
  }
  if (!op) {
    const created: Row = { ...so, customer_id: p.p_customer };
    ops.push(created);
  } else {
    op.status = so.status;
  }
  for (const l of payload.stocktake_lines ?? []) {
    db.table("stocktake_lines").push({
      ...l,
      customer_id: p.p_customer,
      operation_id: so.id,
    });
  }
  if (so.status !== "POSTED") return null;
  for (const m of payload.stock_movements ?? []) {
    let row = db.table("store_inventory").find((r) =>
      r.customer_id === p.p_customer && r.store_id === m.store_id &&
      r.product_id === m.product_id
    );
    if (!row) {
      row = {
        id: `si-sync-${so.id}-${m.product_id}`,
        customer_id: p.p_customer,
        store_id: m.store_id,
        product_id: m.product_id,
        on_hand_milliunits: 0,
        reorder_milliunits: 0,
        deleted_at: null,
      };
      db.table("store_inventory").push(row);
    }
    row.on_hand_milliunits = Number(row.on_hand_milliunits) +
      (OUT.has(m.kind) ? -m.quantity_milliunits : m.quantity_milliunits);
    db.table("stock_movements").push({
      ...m,
      customer_id: p.p_customer,
      created_by: p.p_actor_id,
      status: "APPLIED",
    });
  }
  return null;
}

// pos_confirm_stocktake: stale-count guard, then STOCKTAKE movements.
function confirm(p: Record<string, unknown>, db: MockDb) {
  const op = db.table("stock_operations").find((o) =>
    o.customer_id === p.p_customer && o.id === p.p_operation_id
  );
  if (!op) return { __error: "Stock operation not found." };
  if (op.status === "POSTED") return null;
  if (op.status !== "DRAFT") {
    return { __error: `This stocktake is cancelled and cannot be confirmed.` };
  }
  const lines = db.table("stocktake_lines").filter((l) =>
    l.customer_id === p.p_customer && l.operation_id === op.id
  );
  const stale: string[] = [];
  const moves: any[] = [];
  for (const l of lines) {
    const row = db.table("store_inventory").find((r) =>
      r.customer_id === p.p_customer && r.store_id === op.store_id &&
      r.product_id === l.product_id
    );
    if (Number(row?.on_hand_milliunits ?? 0) !== l.system_milliunits) {
      stale.push(String(l.product_id));
      continue;
    }
    const delta = Number(l.counted_milliunits) - Number(l.system_milliunits);
    if (delta !== 0) {
      moves.push({
        id: `${op.id}:mv:${moves.length}`,
        operation_id: op.id,
        kind: delta > 0 ? "STOCKTAKE_IN" : "STOCKTAKE_OUT",
        store_id: op.store_id,
        product_id: l.product_id,
        quantity_milliunits: Math.abs(delta),
      });
    }
  }
  if (stale.length) {
    return {
      __error: `Stock changed after the count for: ${
        stale.join(", ")
      }. Recount before confirming.`,
    };
  }
  return applyOp({
    p_customer: p.p_customer,
    p_entity_id: op.id,
    p_actor_id: p.p_actor,
    p_payload: {
      stock_operation: { ...op, status: "POSTED" },
      stock_movements: moves,
      stocktake_lines: [],
    },
  }, db);
}

function freshDb(): MockDb {
  return createMockDb(seed(), {
    pos_apply_stock_operation: applyOp,
    pos_confirm_stocktake: confirm,
  });
}

async function call(
  db: MockDb,
  action: string,
  body: Record<string, unknown> = {},
  actor: { id: string; role: string } = { id: OWNER_ID, role: "OWNER" },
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

function onHand(db: MockDb, store: string): number {
  const row = db.table("store_inventory").find((r) =>
    r.customer_id === CID && r.store_id === store && r.product_id === "soap"
  );
  return Number(row?.on_hand_milliunits ?? 0);
}

Deno.test("stock_adjust posts one ledger movement and returns the operation", async () => {
  const db = freshDb();
  const r = await call(db, "stock_adjust", {
    store_id: "main",
    product_id: "soap",
    delta_milliunits: -3000,
    reason: "Damaged",
  });
  assertEquals(r.status, 200);
  assertEquals(onHand(db, "main"), 7000);
  const op = r.json.operation;
  assertEquals(op.stock_operation.kind, "ADJUSTMENT");
  assertEquals(op.stock_operation.status, "POSTED");
  assertEquals(op.stock_operation.notes, "Damaged");
  assertEquals(op.stock_movements.length, 1);
  assertEquals(op.stock_movements[0].kind, "ADJUSTMENT_OUT");
  assertEquals(op.stock_movements[0].quantity_milliunits, 3000);
  assertEquals(op.stock_movements[0].id, `${op.stock_operation.id}:mv:0`);

  const zero = await call(db, "stock_adjust", {
    store_id: "main",
    product_id: "soap",
    delta_milliunits: 0,
  });
  assertEquals(zero.status, 400);
  const tooMuch = await call(db, "stock_adjust", {
    store_id: "main",
    product_id: "soap",
    delta_milliunits: -8000,
  });
  assertEquals(tooMuch.status, 409);
  assertEquals(onHand(db, "main"), 7000);
});

Deno.test("stock operations need the inventory tick", async () => {
  const db = freshDb();
  const r = await call(db, "stock_adjust", {
    store_id: "main",
    product_id: "soap",
    delta_milliunits: 1000,
  }, { id: POS_ONLY_ID, role: "CASHIER" });
  assertEquals(r.status, 403);
  assertEquals(onHand(db, "main"), 10000);
});

Deno.test("stock_transfer moves stock and creates the destination row", async () => {
  const db = freshDb();
  const r = await call(db, "stock_transfer", {
    from_store_id: "main",
    to_store_id: "back",
    product_id: "soap",
    quantity_milliunits: 4000,
  });
  assertEquals(r.status, 200);
  assertEquals(onHand(db, "main"), 6000);
  assertEquals(onHand(db, "back"), 4000);
  const kinds = r.json.operation.stock_movements.map((m: any) => m.kind);
  assertEquals(kinds, ["TRANSFER_OUT", "TRANSFER_IN"]);

  const same = await call(db, "stock_transfer", {
    from_store_id: "main",
    to_store_id: "main",
    product_id: "soap",
    quantity_milliunits: 1000,
  });
  assertEquals(same.status, 400);
  // Another tenant's store is not a live store here.
  const foreign = await call(db, "stock_transfer", {
    from_store_id: "main",
    to_store_id: "theirs",
    product_id: "soap",
    quantity_milliunits: 1000,
  });
  assertEquals(foreign.status, 409);
  assertEquals(onHand(db, "main"), 6000);
});

Deno.test("stocktake: start snapshots, confirm posts the difference", async () => {
  const db = freshDb();
  const started = await call(db, "stocktake_start", {
    store_id: "main",
    counted_milliunits: { soap: 12500 },
    notes: "Monthly count",
  });
  assertEquals(started.status, 200);
  const op = started.json.operation;
  assertEquals(op.stock_operation.status, "DRAFT");
  assertEquals(op.stocktake_lines[0].system_milliunits, 10000);
  assertEquals(onHand(db, "main"), 10000);

  const done = await call(db, "stocktake_confirm", {
    operation_id: op.stock_operation.id,
  });
  assertEquals(done.status, 200);
  assertEquals(done.json.operation.stock_operation.status, "POSTED");
  assertEquals(onHand(db, "main"), 12500);
  assertEquals(done.json.operation.stock_movements[0].kind, "STOCKTAKE_IN");

  // A retry is a no-op.
  const again = await call(db, "stocktake_confirm", {
    operation_id: op.stock_operation.id,
  });
  assertEquals(again.status, 200);
  assertEquals(onHand(db, "main"), 12500);
});

Deno.test("stocktake confirm refuses a stale count; cancel ends a draft", async () => {
  const db = freshDb();
  const started = await call(db, "stocktake_start", {
    store_id: "main",
    counted_milliunits: { soap: 9000 },
  });
  const id = started.json.operation.stock_operation.id;
  await call(db, "stock_adjust", {
    store_id: "main",
    product_id: "soap",
    delta_milliunits: 1000,
  });
  const stale = await call(db, "stocktake_confirm", { operation_id: id });
  assertEquals(stale.status, 409);
  assertStringIncludes(String(stale.json.error), "Recount");
  assertEquals(onHand(db, "main"), 11000);

  const cancelled = await call(db, "stocktake_cancel", { operation_id: id });
  assertEquals(cancelled.status, 200);
  const op = db.table("stock_operations").find((o) => o.id === id);
  assertEquals(op?.status, "CANCELLED");
  const twice = await call(db, "stocktake_cancel", { operation_id: id });
  assertEquals(twice.status, 409);
  const empty = await call(db, "stocktake_start", {
    store_id: "main",
    counted_milliunits: {},
  });
  assertEquals(empty.status, 400);
});

Deno.test("ledger reads are tenant scoped and low stock lists below reorder", async () => {
  const db = freshDb();
  await call(db, "stock_adjust", {
    store_id: "main",
    product_id: "soap",
    delta_milliunits: 500,
  });
  db.table("stock_movements").push({
    id: "foreign:mv:0",
    customer_id: OTHER_CID,
    kind: "ADJUSTMENT_IN",
    store_id: "theirs",
    product_id: "soap",
    quantity_milliunits: 1,
    occurred_at: NOW,
    created_at: NOW,
  });
  const moves = await call(db, "list_stock_movements", { product_id: "soap" });
  assertEquals(moves.status, 200);
  assertEquals(moves.json.movements.length, 1);
  assert(!("customer_id" in moves.json.movements[0]));

  const ops = await call(db, "list_stock_operations", {});
  assertEquals(ops.json.operations.length, 1);
  assertEquals(ops.json.operations[0].stock_movements.length, 1);

  const low = await call(db, "list_low_stock", {});
  assertEquals(low.status, 200);
  assertEquals(low.json.items.length, 1);
  assertEquals(low.json.items[0].product.id, "soap");
  assertEquals(low.json.items[0].stocks[0].store_name, "MAIN");
  assertEquals(low.json.items[0].stocks[0].on_hand_milliunits, 10500);
});

Deno.test("a faktur's stock movement names its customer and price", async () => {
  const db = freshDb();
  const own = { customer_id: CID };
  db.table("stock_operations").push({
    ...own,
    id: "op-f",
    source_kind: "BULK_ORDER_RESERVE",
    source_id: "f-1",
  });
  db.table("stock_movements").push({
    ...own,
    id: "op-f:mv:0",
    operation_id: "op-f",
    kind: "ADJUSTMENT_OUT",
    store_id: "main",
    product_id: "soap",
    quantity_milliunits: 24000,
    created_by: OWNER_ID,
    occurred_at: NOW,
    created_at: NOW,
  });
  db.table("bulk_orders").push(
    { ...own, id: "f-1", pos_customer_id: "c-1" },
    { customer_id: OTHER_CID, id: "f-1", pos_customer_id: "theirs" },
  );
  db.table("bulk_order_lines").push({
    ...own,
    id: "l-1",
    order_id: "f-1",
    product_id: "soap",
    unit_price_minor_units: 5000,
    unit_factor_milliunits: 12000,
    deleted_at: null,
  });
  db.table("pos_customers").push({ ...own, id: "c-1", name: "Aymen" });
  const { json } = await call(db, "list_stock_movements", {});
  assertEquals(json.movements[0].partner_name, "Aymen");
  assertEquals(json.movements[0].unit_price_minor_units, 5000);
  assertEquals(json.movements[0].line_total_minor_units, 10000);
  assertEquals(json.movements[0].created_by_name, OWNER_ID);
});

Deno.test("waiting goods carry the item's smallest unit", async () => {
  const db = freshDb();
  const own = { customer_id: CID };
  db.table("sale_items").push({
    ...own,
    id: "si-1",
    sale_id: "s-1",
    product_id: "soap",
  });
  Object.assign(db.table("pos_products")[0], {
    pack_units_json: '[{"unit":"Carton"},{"unit":"Pcs"}]',
  });
  const orders = [{ sale_id: "s-1", lines: [{ sale_item_id: "si-1" }] }];
  await withStockUnits(db, { customerId: CID } as never, orders);
  assertEquals(orders[0].lines[0], {
    sale_item_id: "si-1",
    stock_unit: "Pcs",
  } as never);
});
