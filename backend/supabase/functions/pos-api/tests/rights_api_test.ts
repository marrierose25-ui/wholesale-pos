// Every right of the table through the real router: No is refused and nothing
// is written, Yes gets past the check.
import "./test_env.ts";
import { assert, assertEquals } from "jsr:@std/assert@1";
import { createMockDb, resetMockRateLimits, type Row } from "./mock_db.ts";
import { signJwt } from "../shared/auth.ts";
import { ASK_ALLOWED, may, ONE_TO_ONE, rightLabel } from "../shared/rights.ts";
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
SAMPLES.faktur_edit_released = ["save_bulk_order", {
  bulk_order: { id: "b1" },
}];
SAMPLES.faktur_cancel = ["cancel_bulk_order_lines", { order_id: "b1" }];
for (const [action, key] of Object.entries(ONE_TO_ONE)) {
  SAMPLES[key] ??= [action, {}];
}
// The rest: warehouse ticks (below), `faktur_price` puts the normal price
// (SQL), `refused_drop` is device only, `warehouse_fill` has no new check.
const TICK_SAMPLES: Record<string, readonly [string, string[]]> = {
  warehouse: ["create_picklist", []],
  bulk_orders_take: ["take_bulk_order_line", ["pickups"]],
};
const NO_SAMPLE = [
  "customers",
  "faktur_price",
  "warehouse_fill",
  "refused_drop",
];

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
    bulk_orders: [{
      id: "b1",
      customer_id: CID,
      released_at: "2026-12-31T08:00:00Z",
    }],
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

const dump = (db: ReturnType<typeof setup>) => db.dump();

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

Deno.test("every action of the table is tried", () => {
  const tried = [
    ...Object.keys(SAMPLES),
    ...Object.keys(TICK_SAMPLES),
    ...NO_SAMPLE,
  ];
  assertEquals(
    RIGHT_RULES.map((r) => r[0]).filter((k) => !tried.includes(k)),
    [],
  );
});

for (const [key, [action, others]] of Object.entries(TICK_SAMPLES)) {
  Deno.test(`${key}: without the tick it is refused (${action})`, async () => {
    const all = RIGHT_RULES.map((r) => r[1]).filter((p) =>
      p !== "warehouse" && !others.includes(p)
    );
    let db = setup([...new Set(all), "pos", "rights:2"]);
    const before = dump(db);
    const no = await send(db, action, {});
    assertEquals(no.status, 403, JSON.stringify(no.body));
    assertEquals(dump(db), before);
    db = setup([key, "rights:2"]);
    assert((await send(db, action, {})).status !== 403);
  });
}

// Someone nobody has set anything for: the ticks decide, as before.
for (const [key, [action, body]] of Object.entries(SAMPLES)) {
  Deno.test(`${key}: no entry is as before (${action})`, async () => {
    for (const held of [ticks, [ticks[0]], ["pos"]]) {
      const db = setup([...new Set(held)]);
      const before = dump(db);
      const res = await send(db, action, body);
      const want = may({ role: "CASHIER", permissions: [...held] }, key);
      if (want === "yes" || (want === "ask" && ASK_ALLOWED.has(action))) {
        assert(
          !String(res.body.error ?? "").startsWith("You may not do this") &&
            res.body.code !== "ASK_FIRST",
          `${held}: ${res.status} ${res.body.error}`,
        );
      } else {
        assertEquals(res.status, 403, `${held}: ${res.body.error}`);
        assertEquals(dump(db), before, `${held}`);
      }
    }
  });
}

const person = (...list: string[]) => [...list, "rights:2"];
const refused = async (
  db: ReturnType<typeof setup>,
  action: string,
  body: Record<string, unknown>,
) => {
  const before = dump(db);
  const r = await send(db, action, body);
  assertEquals(r.status, 403, `${action} ${JSON.stringify(r.body)}`);
  assertEquals(dump(db), before, action);
};
const passes = async (
  db: ReturnType<typeof setup>,
  action: string,
  body: Record<string, unknown>,
) => {
  const r = await send(db, action, body);
  assert(r.status !== 403, `${action} ${r.status} ${r.body.error}`);
};
const addCustomer = (id: string) =>
  ["save_credit_customer", { customer: { id, name: "Abebe" } }] as const;
const renameCustomer = [
  "save_credit_customer",
  { customer: { id: "c1", name: "Renamed" } },
] as const;
const sellTo = (id: string) => sell({ sale: { customer_id: id } });

Deno.test("Hana (customers only) lists and adds, and can't sell", async () => {
  const db = setup(
    person("customers:yes", "customer_save:yes", "customer_delete:yes"),
  );
  await passes(db, "list_credit_customers", {});
  await passes(db, ...addCustomer("c9"));
  await refused(db, ...sellTo("c1"));
});

for (const extra of [[], ["customer_save:no"]]) {
  Deno.test(`Dawit, Customers off ${extra}: sells and adds only`, async () => {
    const db = setup(person("pos", "customers:no", ...extra));
    await passes(db, "list_credit_customers", {});
    await passes(db, ...sellTo("c1"));
    await passes(db, ...addCustomer("c9"));
    await passes(db, ...sellTo("c9"));
    await refused(db, ...renameCustomer);
    await refused(db, "delete_credit_customer", { customer_id: "c1" });
  });
}

Deno.test("Musa (no POS) may not add a customer", async () => {
  await refused(setup(person("warehouse", "inventory")), ...addCustomer("c9"));
});

Deno.test("Dawit calls an action they don't have", async () => {
  await refused(setup(person("pos", "history")), "create_store", {
    name: "x",
  });
});

Deno.test("Sami, every yes, still can't do what is the owner's", async () => {
  const sami = [
    ...ticks,
    ...RIGHT_RULES.map((r) => `${r[0]}:yes`).filter((e) =>
      !e.startsWith("warehouse") && !e.startsWith("bulk_orders_take")
    ),
    "users",
    "rights:2",
  ];
  for (
    const action of [
      "create_user",
      "set_user_active",
      "delete_user",
      "set_user_permissions",
      "set_user_phone",
      "reset_password",
      "list_devices",
      "deactivate_device",
      "reactivate_device",
    ]
  ) {
    await refused(setup(sami), action, {
      target_user_id: ME,
      user_id: ME,
      permissions: ["pos"],
    });
  }
});
