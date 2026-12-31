// Tries to break into a shop that is not yours, on this machine only. Run by
// run.sh against the shop that the two-device test just filled.
//
// Every action of `pos-api` is called with that shop's own ids and with text
// that would end a filter or an SQL string, by the owner of another shop, by a
// person without any permission, and by nobody. Not one row of the shop may
// change and not one of its words may come back.
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.39.0";
import { b64url, startRest, text } from "./rest.ts";

const [restUrl, port, jwtSecret] = Deno.args;
if (new URL(restUrl).hostname !== "127.0.0.1") throw new Error("local only");
const { url, serviceKey } = await startRest(restUrl, Number(port), jwtSecret);
Deno.env.set("SUPABASE_URL", url);
Deno.env.set("SUPABASE_SERVICE_ROLE_KEY", serviceKey);
Deno.env.set("POS_API_JWT_SECRET", crypto.randomUUID() + crypto.randomUUID());
Deno.env.set("POS_API_LICENSE_PUBLIC_KEY", "0".repeat(64));
Deno.env.set("SYNC_LICENSE_PUBLIC_KEY", "0".repeat(64));

const { ACTIONS, handleRequest } = await import(
  "../../functions/pos-api/index.ts"
);
const { PULL_TABLES } = await import("../../functions/sync/index.ts");
const db = createClient(url, serviceKey, { auth: { persistSession: false } });
const must = async (q: PromiseLike<{ data: any; error: any }>) => {
  const { data, error } = await q;
  if (error) throw new Error(JSON.stringify(error));
  return data;
};
const problems: string[] = [];

// Nonsense may end in "Internal error"; the server's own SQL may not be wrong.
let action = "";
console.error = (...what: unknown[]) => {
  const said = what.map((w) => w instanceof Error ? w.message : String(w)).join(
    " ",
  );
  if (
    /does not exist|schema cache|ambiguous|has no field|operator/.test(said)
  ) {
    problems.push(`broken: ${action} ${said.slice(0, 160)}`);
  }
};

const [victim] = await must(
  db.from("customers").select("id").eq("name", "Two devices").limit(1),
);
const tables = [
  ...new Set([
    ...Object.values(PULL_TABLES as Record<string, { from: string }>)
      .map((t) => t.from),
    "pos_audit_logs",
    "licenses",
  ]),
];
const everything = async () => {
  const all: Record<string, any[]> = {};
  for (const t of tables) {
    all[t] = await must(db.from(t).select("*").eq("customer_id", victim.id));
  }
  return all;
};
const same = (rows: any[]) =>
  JSON.stringify(rows.map((r) => JSON.stringify(r)).sort());
const before = await everything();

// Words that only this shop has: its names, notes and ids.
const words = new Set<string>([victim.id]);
const ids: Record<string, string[]> = {};
for (const [table, rows] of Object.entries(before)) {
  for (const row of rows) {
    (ids[table] ??= []).push(String(row.id ?? row.product_id ?? ""));
  }
}

// The other shop: an owner, and a cashier who may do nothing.
const attacker = crypto.randomUUID();
await must(db.from("customers").insert({ id: attacker, name: "Other shop" }));
const person = (customer: string, id: string, role: string) => ({
  id,
  username: id,
  role,
  permissions: [],
  customer_id: customer,
  pw_salt: "x",
  pw_hash: "x",
  active: true,
});
await must(
  db.from("pos_users").insert([
    person(attacker, "thief", "OWNER"),
    person(victim.id, "nobody", "CASHIER"),
  ]),
);
before.pos_users = await must(
  db.from("pos_users").select("*").eq("customer_id", victim.id),
);

const token = async (
  customer: string,
  user: string,
  o: { secret?: string; alg?: string; exp?: number; tv?: number } = {},
) => {
  const now = Math.floor(Date.now() / 1000);
  const head = b64url(
    text(JSON.stringify({ alg: o.alg ?? "HS256", typ: "JWT" })),
  );
  const { data: row } = await db.from("pos_users").select("token_version")
    .eq("customer_id", customer).eq("id", user).maybeSingle();
  const body = b64url(text(JSON.stringify({
    sub: user,
    cid: customer,
    role: "OWNER",
    tv: o.tv ?? row?.token_version ?? 0,
    iat: now,
    exp: o.exp ?? now + 3600,
  })));
  if (o.alg === "none") return `${head}.${body}.`;
  const key = await crypto.subtle.importKey(
    "raw",
    text(o.secret ?? Deno.env.get("POS_API_JWT_SECRET")!),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const sig = await crypto.subtle.sign("HMAC", key, text(`${head}.${body}`));
  return `${head}.${body}.${b64url(new Uint8Array(sig))}`;
};
const call = async (name: string, body: unknown, jwt?: string) => {
  action = name;
  const res = await handleRequest(
    new Request("http://localhost/pos-api", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        ...(jwt ? { Authorization: `Bearer ${jwt}` } : {}),
      },
      body: JSON.stringify({ ...(body as object), action: name }),
    }),
  );
  return { status: res.status, text: await res.text() };
};

// Every field any action reads, filled for one aim. `pick` chooses an id of
// the shop under attack from the table that the field points at.
const ID_FIELDS: Record<string, string[]> = {
  id: tables,
  ids: tables,
  sale_id: ["sales"],
  order_id: ["bulk_orders"],
  line_id: ["bulk_order_lines"],
  product_id: ["pos_products"],
  store_id: ["stores"],
  from_store_id: ["stores"],
  to_store_id: ["stores"],
  warehouse_store_id: ["stores"],
  customer_id: ["pos_customers"],
  city_id: ["faktur_cities"],
  shift_id: ["shifts"],
  picklist_id: ["picklists"],
  item_id: ["salesman_items", "picklist_items"],
  purchase_id: ["direct_purchases"],
  request_id: ["void_requests"],
  movement_id: ["cash_movements"],
  user_id: ["pos_users"],
  target_user_id: ["pos_users"],
  operation_id: ["stock_operations"],
  conflict_id: ["inventory_sync_conflicts"],
  salesman_customer_id: ["salesman_customers"],
};
const aimed = (table: string, n: number) => {
  const of = (names: string[]) => {
    const list = ids[names.includes(table) ? table : names[0]] ?? [];
    return list[n % Math.max(list.length, 1)] ?? "none";
  };
  const flat = Object.fromEntries(
    Object.entries(ID_FIELDS).map(([k, t]) => [k, of(t)]),
  );
  const row: Record<string, unknown> = {
    ...flat,
    name: "x",
    username: "x",
    role: "OWNER",
    permissions: [],
    status: "OPEN",
    kind: "ITEMS",
    unit: "kg",
    reason: "x",
    quantity_milliunits: 1000,
    amount_minor_units: 100,
    unit_price_minor_units: 100,
    created_at: new Date().toISOString(),
    updated_at: new Date().toISOString(),
    // Whatever the caller says about the tenant must not matter.
    p_customer: victim.id,
    tenant_id: victim.id,
    cid: victim.id,
  };
  return {
    ...row,
    line_ids: [flat.line_id],
    lines: [row],
    items: [row],
    payments: [{ method: "CASH", amount_minor_units: 100 }],
    initial_pickups: [row],
    cancel_lines: [row],
    sale: { ...row, items: [row] },
    new_sale: { ...row, items: [row] },
    bulk_order: { ...row, lines: [row] },
    product: {
      id: flat.product_id,
      name: "x",
      unit: "kg",
      selling_price_minor_units: 100,
    },
    picklist: row,
    customer: row,
    supplier: row,
    shop_profile: { ...row, shop_name: "x" },
    password: "password-1",
    new_password: "password-1",
    current_password: "password-1",
    expected_revision: 1,
    expected_edit_count: 0,
    delta_milliunits: 1000,
    counted_milliunits: 0,
    counted_on_hand_milliunits: 0,
    new_on_hand_milliunits: 0,
    on_hand_milliunits: 0,
    cash_minor: 100,
    bank_minor: 0,
    full: true,
    enabled: true,
    refund_method: "CASH",
    refund: { method: "CASH" },
    refund_cash_minor: 100,
    period_start: "2020-01-01T00:00:00Z",
    period_end: "2030-01-01T00:00:00Z",
    from: "2020-01-01T00:00:00Z",
    to: "2030-01-01T00:00:00Z",
    day: "2026-12-25",
    limit: 1000,
    pages: ["users", "products", "pos_customers", "sales"].map((table) => ({
      table,
    })),
  };
};

// Long words of the shop that an answer to somebody else must not hold. An id
// that was sent along may come back in an error text, so only names count.
// The username "owner" is part of the id "owner-1", so it does not count either,
// nor does the sentence every shop's audit log gets for its own backup.
const everyId = Object.values(ids).flat();
for (const rows of Object.values(before)) {
  for (const row of rows) {
    for (const [k, v] of Object.entries(row)) {
      if (
        typeof v === "string" && v.length >= 5 &&
        /name|phone|notes|reason|details|username|code/.test(k) &&
        !/^(sale|walk|cash|open|backup saved)|berari|giveaway/i.test(v) &&
        v !== "0912345678" && !everyId.some((id) => id.includes(v))
      ) words.add(v);
    }
  }
}
const leaks = (answer: string) => [...words].filter((w) => answer.includes(w));

const actions = Object.keys(ACTIONS);
const everyone = Object.keys(ids);
const thief = await token(attacker, "thief");
let calls = 0;

// 1. Nobody, and tokens that are not real.
const now = Math.floor(Date.now() / 1000);
const fakes: [string, string | undefined][] = [
  ["no token", undefined],
  ["alg none", await token(victim.id, "owner-1", { alg: "none" })],
  [
    "other secret",
    await token(victim.id, "owner-1", { secret: "s".repeat(64) }),
  ],
  ["expired", await token(victim.id, "owner-1", { exp: now - 5 })],
  ["old version", await token(victim.id, "owner-1", { tv: 99 })],
  ["person of another shop", await token(attacker, "owner-1")],
  ["rubbish", "a.b.c"],
];
for (const [what, jwt] of fakes) {
  for (const name of actions) {
    calls++;
    const r = await call(name, aimed("sales", 0), jwt);
    if (r.status !== 401 && r.status !== 403) {
      problems.push(`${what}: ${action} answered ${r.status}`);
    }
  }
}

// 2. The other shop's owner with this shop's ids.
for (const name of actions) {
  for (
    const table of [
      "sales",
      "bulk_orders",
      "pos_users",
      "direct_purchases",
      "salesman_items",
      "salesman_sales",
      "stores",
      "pos_products",
    ]
  ) {
    calls++;
    const r = await call(name, aimed(table, calls), thief);
    const found = leaks(r.text);
    if (found.length) {
      problems.push(`leak: ${action} shows ${found.slice(0, 3)}`);
    }
  }
}

// 3. Text that would close a filter or a string.
const nasty = [
  `x,customer_id.neq.${attacker}`,
  `x),customer_id.not.is.null,or(name.ilike.*`,
  `' OR 1=1 --`,
  `%`,
  `*`,
  `"\\`,
  "\u0000",
  "9".repeat(400),
];
for (const name of actions) {
  for (const word of nasty) {
    calls++;
    const fields = aimed("sales", 0) as Record<string, unknown>;
    for (const k of Object.keys(fields)) {
      if (typeof fields[k] === "string") fields[k] = word;
    }
    Object.assign(fields, {
      search: word,
      query: word,
      search_query: word,
      sort: word,
      cursor: word,
    });
    const r = await call(name, fields, thief);
    const found = leaks(r.text);
    if (found.length) {
      problems.push(
        `injection: ${action} ${word.slice(0, 20)} shows ${found.slice(0, 3)}`,
      );
    }
  }
}

// 4. A person of this shop without any permission.
const nobody = await token(victim.id, "nobody");
const allowed: string[] = [];
for (const name of actions) {
  calls++;
  const r = await call(name, aimed("sales", 0), nobody);
  if (r.status < 400) allowed.push(name);
}

// 5. Guessing a password, or a shop's code, has to be stopped.
const [licence] = await must(
  db.from("licenses").select("activation_code").eq("customer_id", victim.id),
);
const guess = async (body: (n: number) => unknown) => {
  for (let n = 1; n <= 300; n++) {
    calls++;
    const r = await call("login", body(n));
    if (r.status === 429) return n;
    if (r.status < 400) problems.push("a guess let somebody in");
  }
  problems.push("nobody stops the guessing");
  return 300;
};
const stopped = [
  await guess((n) => ({
    activation_code: licence.activation_code,
    username: "owner",
    password: `wrong-${n}`,
  })),
  await guess((n) => ({
    activation_code: `GUESS-${n}`,
    username: "owner",
    password: "wrong",
  })),
];
console.log(`guessing stopped after ${stopped.join(" and ")} tries`);

const after = await everything();
for (const t of tables) {
  if (same(before[t]) !== same(after[t])) {
    problems.push(
      `${t} of the shop changed: ${before[t].length} -> ${
        after[t].length
      } rows`,
    );
  }
}
// 6. The shop's own owner: nothing the browser asks for may be broken.
const boss = await token(victim.id, "owner-1");
for (const [i, name] of actions.entries()) {
  if (name === "change_password" || name === "delete_user") continue;
  calls++;
  const own = aimed(["sales", "bulk_orders", "pos_products"][i % 3], 0);
  await call(name, own, boss);
}

console.log(`without a permission: ${allowed.join(", ")}`);
const unique = [...new Set(problems)];
console.log(unique.join("\n"));
console.log(`${calls} tries, ${unique.length} problems`);
Deno.exit(unique.length ? 1 : 0);
