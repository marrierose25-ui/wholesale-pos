import "./test_env.ts";
import { assertEquals } from "jsr:@std/assert@1";
import { createMockDb } from "./mock_db.ts";
import { listPickupRefunds } from "../modules/pickups/pickup_actions.ts";

const CID = "cust-1";

function dbWith(rows: Record<string, unknown[]>) {
  return createMockDb({
    sale_pickups: [],
    sales: [],
    sale_items: [],
    pos_products: [],
    pos_users: [],
    ...rows,
  });
}

Deno.test("list_pickup_refunds groups the two rows of a both-ways refund", async () => {
  const db = dbWith({
    sale_pickups: [
      {
        id: "c1",
        customer_id: CID,
        sale_id: "s1",
        sale_item_id: "l1",
        kind: "CANCEL",
        quantity_milliunits: 500,
        refund_minor_units: 300,
        refund_method: "CASH",
        bank_name: null,
        created_by: "u1",
        created_at: "2026-12-30T10:00:00+00:00",
        note: null,
      },
      {
        id: "c2",
        customer_id: CID,
        sale_id: "s1",
        sale_item_id: "l1",
        kind: "CANCEL",
        quantity_milliunits: 0,
        refund_minor_units: 200,
        refund_method: "BANK",
        bank_name: "CBE",
        created_by: "u1",
        created_at: "2026-12-30T10:00:00+00:00",
        note: null,
      },
      {
        id: "old",
        customer_id: CID,
        sale_id: "s1",
        sale_item_id: "l1",
        kind: "CANCEL",
        quantity_milliunits: 100,
        refund_minor_units: 100,
        refund_method: "CASH",
        bank_name: null,
        created_by: "u1",
        created_at: "2026-12-01T10:00:00+00:00",
        note: null,
      },
      {
        id: "other-shop",
        customer_id: "cust-2",
        sale_id: "s9",
        sale_item_id: "l9",
        kind: "CANCEL",
        quantity_milliunits: 100,
        refund_minor_units: 100,
        refund_method: "CASH",
        created_by: "u1",
        created_at: "2026-12-30T10:00:00+00:00",
      },
    ],
    sales: [
      {
        id: "s1",
        customer_id: CID,
        receipt_number: "R-1",
        customer_name: "Abebe",
        customer_id_owner: CID,
        created_at: "2026-12-20T08:00:00+00:00",
      },
    ],
    sale_items: [
      {
        id: "l1",
        customer_id: CID,
        product_name_snapshot: "Rice",
        product_id: "p1",
      },
    ],
    pos_products: [
      {
        id: "p1",
        customer_id: CID,
        unit: "kg",
        pack_units_json: null,
      },
    ],
    pos_users: [{ id: "u1", customer_id: CID, username: "Dawit" }],
  });
  const res = await listPickupRefunds(
    db as any,
    { customerId: CID, userId: "u1" } as any,
    { from: "2026-12-29T00:00:00Z", to: "2026-12-31T00:00:00Z" },
  );
  const body = await res.json();
  assertEquals(body.ok, true);
  assertEquals(body.refunds.length, 1);
  const refund = body.refunds[0];
  assertEquals(refund.id, "c2");
  assertEquals(refund.refund_minor_units, 500);
  assertEquals(refund.receipt_number, "R-1");
  assertEquals(refund.customer_name, "Abebe");
  assertEquals(refund.actor_name, "Dawit");
  assertEquals(refund.parts, [
    { method: "CASH", bank_name: null, amount_minor_units: 300 },
    { method: "BANK", bank_name: "CBE", amount_minor_units: 200 },
  ]);
  assertEquals(refund.lines, [
    {
      sale_item_id: "l1",
      product_name: "Rice",
      stock_unit: "kg",
      quantity_milliunits: 500,
      amount_minor_units: 500,
    },
  ]);
});
