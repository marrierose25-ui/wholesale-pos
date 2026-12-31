// Every right of the table through the real router: No is refused and nothing
// is written, Yes gets past the check.
import "./test_env.ts";
import { assert, assertEquals } from "jsr:@std/assert@1";
import { createMockDb, resetMockRateLimits, type Row } from "./mock_db.ts";
import { signJwt } from "../shared/auth.ts";
import { ONE_TO_ONE, rightLabel } from "../shared/rights.ts";
import { RIGHT_RULES } from "../shared/rights_table.ts";

const { handleRequest } = await import("../index.ts");
const CID = "cust-1";
const ME = "u1";

const product = {
  id: "p1",
  customer_id: CID,
  name: "Sugar",
  unit: "pc",
  code: "",
  category: "",
  pack_units_json: "[]",
  selling_price_minor_units: 1200,
  is_active: 1,
};
const sale = {
  id: "s1",
  customer_id: CID,
  total_minor_units: 1200,
  payment_method: "CASH",
};
const line = {
  customer_id: CID,
  sale_id: "s1",
  product_id: "p1",
  billing_quantity_milliunits: 1000,
  unit_factor_milliunits: 1000,
  unit_price_snapshot_minor_units: 1200,
};
const purchase = { id: "d1", customer_id: CID, store_id: "m" };
const bought = {
  customer_id: CID,
  purchase_id: "d1",
  product_id: "p1",
  quantity_milliunits: 2000,
  unit_factor_milliunits: 1000,
  unit_cost_minor_units: 100,
};

const newLine = (qty: number, price = 1200) => ({
  product_id: "p1",
  billing_quantity_milliunits: qty,
  unit_factor_milliunits: 1000,
  unit_price_minor_units: price,
});
const edit = (kind: string, qty: number, cash: number, price = 1200) =>
  [
    "edit_sale",
    {
      sale_id: "s1",
      kind,
      lines: [newLine(qty, price)],
      payments: [{ method: "CASH", amount_minor_units: cash }],
    },
  ] as const;
const sell = (over: Row, price = 1200) =>
  [
    "insert_sale",
    { sale: {}, items: [newLine(1000, price)], payments: [], ...over },
  ] as const;
const save = (over: Row) =>
  [
    "save_product",
    { product: { ...product, ...over } },
  ] as const;
const buy = (qty: number) =>
  [
    "edit_purchase",
    {
      purchase_id: "d1",
      lines: [{
        product_id: "p1",
        quantity_milliunits: qty,
        unit_factor_milliunits: 1000,
        unit_cost_minor_units: 100,
      }],
    },
  ] as const;

// Rights that are not one action each: a request that holds exactly that one.
const SAMPLES: Record<string, readonly [string, Record<string, unknown>]> = {
  price_change: sell({}, 1100),
  sell_loan: sell({ payments: [{ method: "LOAN", amount_minor_units: 1200 }] }),
  giveaway: sell({ sale: { customer_id: "giveaway" } }),
  customer_save: ["save_credit_customer", {
    customer: { id: "c1", name: "New name" },
  }],
  sale_edit: edit("EDIT", 2000, 2400),
  sale_lower: edit("EDIT", 500, 600),
  sale_return: edit("RETURN", 500, 600),
  cash_in: ["add_cash_movement", { type: "DEPOSIT" }],
  cash_out: ["add_cash_movement", { type: "WITHDRAWAL" }],
  item_price: save({ selling_price_minor_units: 1300 }),
  item_edit: save({ name: "Salt" }),
  stock_raise: ["stock_adjust", { delta_milliunits: 1000 }],
  stock_lower: ["stock_adjust", { delta_milliunits: -1000 }],
  purchase_edit: buy(3000),
  purchase_lower: buy(1000),
  shop_details: ["save_shop_profile", { shop_profile: { name: "Other" } }],
  banks: [
    "save_shop_profile",
    { shop_profile: { name: "Shop", banks: "[1]" } },
  ],
};
for (const [action, key] of Object.entries(ONE_TO_ONE)) {
  SAMPLES[key] ??= [action, {}];
}

function setup(permissions: string[]) {
  resetMockRateLimits();
  return createMockDb({
    pos_users: [{
      id: ME,
      customer_id: CID,
      username: "0911111111",
      role: "CASHIER",
      active: true,
      permissions,
      token_version: 0,
      is_demo: false,
      deleted_at: null,
    }],
    licenses: [{
      activation_code: "ACT",
      customer_id: CID,
      revoked_at: null,
      expires_at: null,
    }],
    pos_products: [product],
    sales: [sale],
    sale_items: [line],
    direct_purchases: [purchase],
    direct_purchase_lines: [bought],
    pos_customers: [{ id: "c1", customer_id: CID, name: "Old name" }],
    shop_profile: [{
      id: "shop",
      customer_id: CID,
      name: "Shop",
      banks: "[]",
    }],
  }, { pos_bulk_line_price: () => 1200 });
}

async function send(
  db: ReturnType<typeof setup>,
  action: string,
  body: Record<string, unknown>,
) {
  const token = await signJwt({ sub: ME, cid: CID, role: "CASHIER", tv: 0 });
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
  return { status: res.status, body: await res.json() };
}

const TABLES = [
  "pos_products",
  "sales",
  "sale_items",
  "direct_purchases",
  "pos_customers",
  "shop_profile",
  "pos_request_keys",
  "pos_audit_logs",
  "cash_movements",
];
const dump = (db: ReturnType<typeof setup>) =>
  JSON.stringify(TABLES.map((t) => db.table(t)));

const ticks = [...new Set(RIGHT_RULES.map((r) => r[1])), "pos", "cost_profit"];

for (const [key, [action, body]] of Object.entries(SAMPLES)) {
  Deno.test(`${key}: no is refused, yes passes (${action})`, async () => {
    const all = RIGHT_RULES.map((r) => `${r[0]}:yes`)
      .filter((e) => e !== `${key}:yes`);

    let db = setup([...ticks, ...all, `${key}:no`, "rights:2"]);
    const before = dump(db);
    const no = await send(db, action, body);
    assertEquals(no.status, 403, JSON.stringify(no.body));
    // A page gate may answer first; then the right is never reached.
    assert(
      no.body.error === `You may not do this: ${rightLabel(key)}.` ||
        /not allowed|permission|access/i.test(no.body.error),
      no.body.error,
    );
    assertEquals(dump(db), before);

    db = setup([...ticks, ...all, `${key}:yes`, "rights:2"]);
    const yes = await send(db, action, body);
    assert(
      !String(yes.body.error ?? "").startsWith("You may not do this") &&
        yes.body.code !== "ASK_FIRST",
      `${yes.status} ${yes.body.error}`,
    );
  });
}

Deno.test("nobody says yes to their own request", async () => {
  const db = setup([
    ...ticks,
    "approve_requests:yes",
    "sale_void:yes",
    "rights:2",
  ]);
  db.table("void_requests").push(
    { id: "r1", customer_id: CID, requested_by: ME },
  );
  const r = await send(db, "approve_void", { request_id: "r1" });
  assertEquals(
    r.body.error,
    "Someone else has to say yes to your own request.",
  );
});
