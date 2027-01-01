// The database answers at most 1000 rows at once and does not say that more
// were left out (mock_db.ts does the same). After a few years these lists are
// longer than that.
import "./test_env.ts";
import { assertEquals } from "jsr:@std/assert@1";
import { createMockDb } from "./mock_db.ts";
import { listProducts } from "../modules/catalog/list_products.ts";
import { searchPosProducts } from "../modules/inventory/inventory_actions.ts";
import { listBulkCustomers } from "../modules/bulk_orders/bulk_customers.ts";
import { searchSales } from "../modules/sales/sale_actions.ts";

const customer_id = "cust-long";
const n = 1200;
const many = (row: (i: number) => Record<string, unknown>) =>
  Array.from({ length: n }, (_, i) => ({
    id: String(i).padStart(5, "0"),
    customer_id,
    deleted_at: null,
    ...row(i),
  }));
const ctx: any = { customerId: customer_id, role: "OWNER", canSeeCosts: true };

Deno.test("lists longer than 1000 rows are complete", async () => {
  const db = createMockDb({
    pos_products: many((i) => ({ name: `Item ${n - i}`, is_active: 1 })),
    stores: [{
      id: "s",
      customer_id,
      name: "S",
      pos_direct_deduction: true,
      deleted_at: null,
    }],
    store_inventory: many((i) => ({
      store_id: "s",
      product_id: String(i).padStart(5, "0"),
      on_hand_milliunits: i,
    })),
    pos_customers: many((i) => ({ name: `C${i}` })),
    bulk_customers: many((i) => ({
      pos_customer_id: String(i).padStart(5, "0"),
    })),
    bulk_orders: many((i) => ({
      pos_customer_id: "00007",
      status: "OPEN",
      archived_at: i === 0 ? "2026-01-01" : null,
    })),
  });
  const products = await (await listProducts(db, ctx, {})).json();
  assertEquals(products.products.length, n);

  // The item written last is found in the POS too.
  const found = await (await searchPosProducts(db, ctx, {
    store_id: "s",
    query: "Item 1",
    limit: 1,
  })).json();
  assertEquals(found.matches[0].product.id, "01199");
  assertEquals(found.matches[0].on_hand_milliunits, 1199);

  const customers = await (await listBulkCustomers(db, ctx, {})).json();
  assertEquals(customers.customers.length, n);
  assertEquals(
    customers.customers.find((c: any) => c.id === "00007").open_orders,
    n - 1,
  );
});

Deno.test("sales keep all their lines, and the next page follows", async () => {
  const db = createMockDb({
    pos_users: [],
    void_requests: [],
    sales: many((i) => ({
      created_at: `2026-01-01T${i}`,
      status: "COMPLETED",
    })),
    sale_items: many(() => ({})).flatMap((s) =>
      [1, 2, 3].map((k) => ({ ...s, id: `${s.id}-${k}`, sale_id: s.id }))
    ),
    sale_payments: many(() => ({})).map((s) => ({ ...s, sale_id: s.id })),
    sale_pickups: [],
  });
  const first = await (await searchSales(db, ctx, {})).json();
  const next = await (await searchSales(db, ctx, { offset: 1000 })).json();
  const sales = [...first.sales, ...next.sales];
  assertEquals(first.truncated, true);
  assertEquals(new Set(sales.map((s) => s.id)).size, n);
  for (const s of sales) {
    assertEquals([s.items.length, s.payments.length], [3, 1]);
  }
});

Deno.test("fakturs: one who only sells there reads the discount price, not the cost", async () => {
  let columns = "";
  const db = createMockDb({ pos_products: [] });
  const from = db.from.bind(db);
  db.from = (table: string) => {
    const q = from(table);
    const select = q.select.bind(q);
    q.select = (...a: any[]) => {
      columns = a[0];
      return select(...a);
    };
    return q;
  };
  await listProducts(db, { ...ctx, role: "CASHIER", canSeeCosts: false }, {});
  assertEquals(columns.includes("discount_price_minor_units"), true);
  assertEquals(columns.includes("purchase_price"), false);
});
