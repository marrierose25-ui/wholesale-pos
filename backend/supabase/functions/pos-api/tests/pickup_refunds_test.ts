import "./test_env.ts";
import { assertEquals } from "jsr:@std/assert@1";
import { createMockDb } from "./mock_db.ts";
import {
  listFakturRefunds,
  listPickupRefunds,
} from "../modules/pickups/pickup_actions.ts";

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

Deno.test("list_faktur_refunds groups a faktur refund by group_id", async () => {
  const db = dbWith({
    bulk_order_cancels: [
      {
        id: "bc1",
        customer_id: CID,
        order_id: "bo1",
        line_id: "bl1",
        group_id: "g1",
        quantity_milliunits: 2000,
        was_pickup: 1,
        refund_method: "BOTH",
        created_by: "u1",
        created_at: "2026-12-30T10:00:00+00:00",
      },
      {
        id: "bc2",
        customer_id: CID,
        order_id: "bo1",
        line_id: "bl2",
        group_id: "g1",
        quantity_milliunits: 1000,
        was_pickup: 1,
        refund_method: "BOTH",
        created_by: "u1",
        created_at: "2026-12-30T10:00:00+00:00",
      },
      {
        id: "bc3",
        customer_id: CID,
        order_id: "bo1",
        line_id: "bl3",
        group_id: "g1",
        quantity_milliunits: 500,
        was_pickup: 0,
        refund_method: "BOTH",
        created_by: "u1",
        created_at: "2026-12-30T10:00:00+00:00",
      },
      {
        id: "bc4",
        customer_id: CID,
        order_id: "bo1",
        line_id: "bl1",
        group_id: "g2",
        quantity_milliunits: 500,
        was_pickup: 1,
        refund_method: "REST",
        created_by: "u1",
        created_at: "2026-12-30T11:00:00+00:00",
      },
    ],
    bulk_order_payments: [
      {
        id: "bp1",
        customer_id: CID,
        order_id: "bo1",
        kind: "REFUND",
        method: "CASH",
        amount_minor_units: 4000,
        group_id: "g1",
        bank_name: null,
        created_by: "u1",
        created_at: "2026-12-30T10:00:00+00:00",
      },
      {
        id: "bp2",
        customer_id: CID,
        order_id: "bo1",
        kind: "REFUND",
        method: "BANK",
        amount_minor_units: 6000,
        group_id: "g1",
        bank_name: "CBE",
        created_by: "u1",
        created_at: "2026-12-30T10:00:00+00:00",
      },
      {
        id: "bp3",
        customer_id: CID,
        order_id: "bo2",
        kind: "REFUND",
        method: "CASH",
        amount_minor_units: 2500,
        group_id: null,
        bank_name: null,
        created_by: "u1",
        created_at: "2026-12-30T12:00:00+00:00",
      },
    ],
    bulk_orders: [
      {
        id: "bo1",
        customer_id: CID,
        pos_customer_id: "c-1",
        order_no: 12,
        created_at: "2026-12-20T08:00:00+00:00",
      },
      {
        id: "bo2",
        customer_id: CID,
        pos_customer_id: "c-1",
        order_no: 13,
        created_at: "2026-12-20T08:00:00+00:00",
      },
    ],
    bulk_order_lines: [
      {
        id: "bl1",
        customer_id: CID,
        product_name_snapshot: "Flour",
        product_id: "p1",
      },
      {
        id: "bl2",
        customer_id: CID,
        product_name_snapshot: "Rice",
        product_id: "p1",
      },
      {
        id: "bl3",
        customer_id: CID,
        product_name_snapshot: "Sugar",
        product_id: "p1",
      },
    ],
    bulk_order_takes: [
      {
        id: "bt1",
        customer_id: CID,
        order_id: "bo2",
        line_id: "bl1",
        kind: "LATER",
        quantity_milliunits: 1000,
      },
    ],
    pos_customers: [{ id: "c-1", customer_id: CID, name: "Abebe" }],
    pos_products: [{
      id: "p1",
      customer_id: CID,
      unit: "kg",
      pack_units_json: null,
    }],
    pos_users: [{ id: "u1", customer_id: CID, username: "Dawit" }],
  });
  db.projectColumns = true;
  const res = await listFakturRefunds(
    db as any,
    { customerId: CID, userId: "u1" } as any,
    { from: "2026-12-29T00:00:00Z", to: "2026-12-31T00:00:00Z" },
  );
  const body = await res.json();
  assertEquals(body.ok, true);
  assertEquals(body.refunds.length, 3);
  const rest = body.refunds.find((r: any) => r.id === "faktur:g2");
  assertEquals(rest.note, "Taken off the unpaid rest");
  assertEquals(rest.refund_minor_units, 0);
  assertEquals(rest.lines.length, 1);
  const old = body.refunds.find((r: any) => r.id === "faktur-old:bp3");
  assertEquals(old.note, "Items were not recorded then");
  assertEquals(old.lines.length, 0);
  assertEquals(old.refund_minor_units, 2500);
  assertEquals(old.receipt_number, "F-00013");
  assertEquals(old.customer_name, "Abebe");
  assertEquals(old.customer_id, "c-1");
  assertEquals(old.actor_name, "Dawit");
  const both = body.refunds.find((r: any) => r.id === "faktur:g1");
  assertEquals(both.receipt_number, "F-00012");
  assertEquals(both.customer_name, "Abebe");
  assertEquals(both.actor_name, "Dawit");
  assertEquals(both.parts, [
    { method: "CASH", bank_name: null, amount_minor_units: 4000 },
    { method: "BANK", bank_name: "CBE", amount_minor_units: 6000 },
  ]);
  assertEquals(both.lines.length, 2);
  assertEquals(both.lines.map((l: any) => l.quantity_milliunits), [2000, 1000]);
  assertEquals(both.refund_minor_units, 10000);
  const filtered = await listFakturRefunds(
    db as any,
    { customerId: CID, userId: "u1" } as any,
    {
      from: "2026-12-29T00:00:00Z",
      to: "2026-12-31T00:00:00Z",
      order_id: "bo2",
    },
  );
  assertEquals((await filtered.json()).refunds.map((r: any) => r.id), [
    "faktur-old:bp3",
  ]);
});

Deno.test("faktur refund history pages and combines cash and bank parts", async () => {
  const at = "2026-12-30T10:00:00Z";
  const cancels = Array.from({ length: 1001 }, (_, i) => ({
    id: `c${i}`,
    customer_id: CID,
    order_id: "o",
    line_id: "l1",
    group_id: `g${i}`,
    quantity_milliunits: 1000,
    was_pickup: 1,
    refund_method: "CASH",
    created_by: "u",
    created_at: at,
  }));
  cancels.push({ ...cancels[0], id: "extra", line_id: "l2" });
  const payments = [
    {
      customer_id: CID,
      order_id: "o",
      kind: "REFUND",
      group_id: "g0",
      method: "CASH",
      amount_minor_units: 200,
    },
    {
      customer_id: CID,
      order_id: "o",
      kind: "REFUND",
      group_id: "g0",
      method: "CASH",
      amount_minor_units: 300,
    },
    {
      customer_id: CID,
      order_id: "o",
      kind: "REFUND",
      group_id: "g1",
      method: "BANK",
      bank_name: "A",
      amount_minor_units: 200,
    },
    {
      customer_id: CID,
      order_id: "o",
      kind: "REFUND",
      group_id: "g1",
      method: "BANK",
      bank_name: "B",
      amount_minor_units: 300,
    },
  ];
  const db = dbWith({
    bulk_order_cancels: cancels,
    bulk_order_payments: payments,
    bulk_orders: [{
      id: "o",
      customer_id: CID,
      pos_customer_id: "c",
      order_no: 1,
    }],
    bulk_order_lines: ["l1", "l2"].map((id) => ({
      id,
      customer_id: CID,
      product_name_snapshot: id,
    })),
    pos_customers: [{ id: "c", customer_id: CID, name: "Customer" }],
    pos_users: [{ id: "u", customer_id: CID, username: "User" }],
  });
  db.projectColumns = true;
  const response = await listFakturRefunds(
    db,
    { customerId: CID, userId: "u" } as any,
    { from: "2026-12-29T00:00:00Z", to: "2026-12-31T00:00:00Z" },
  );
  const rows = (await response.json()).refunds;
  assertEquals(rows.length, 1001);
  const cash = rows.find((r: any) => r.id === "faktur:g0");
  assertEquals(cash.lines.length, 2);
  assertEquals(cash.parts, [{
    method: "CASH",
    bank_name: null,
    amount_minor_units: 500,
  }]);
  assertEquals(rows.find((r: any) => r.id === "faktur:g1").parts.length, 2);
});
