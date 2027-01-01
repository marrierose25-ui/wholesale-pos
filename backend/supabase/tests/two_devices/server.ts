// Local stand-in for Supabase, for frontend/test/integration/
// two_devices_local_test.dart: the real `sync` function over a real PostgREST
// and the local throwaway PostgreSQL. Started by run.sh; loopback only, every
// key is made up at start and forgotten at exit.
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.39.0";
import { b64url, startRest, text } from "./rest.ts";
import { ed25519 } from "https://esm.sh/@noble/curves@1.4.0/ed25519";

const [restUrl, port, jwtSecret, info, count = "2"] = Deno.args;
if (new URL(restUrl).hostname !== "127.0.0.1") throw new Error("local only");
const hex = (b: Uint8Array) =>
  [...b].map((x) => x.toString(16).padStart(2, "0")).join("");

const { url, serviceKey } = await startRest(
  restUrl,
  Number(port) + 1,
  jwtSecret,
);
const licenseKey = ed25519.utils.randomPrivateKey();

Deno.env.set("SUPABASE_URL", url);
Deno.env.set("SUPABASE_SERVICE_ROLE_KEY", serviceKey);
Deno.env.set(
  "SYNC_LICENSE_PUBLIC_KEY",
  hex(ed25519.getPublicKey(licenseKey)),
);

Deno.env.set("POS_API_JWT_SECRET", crypto.randomUUID() + crypto.randomUUID());
Deno.env.set(
  "POS_API_LICENSE_PUBLIC_KEY",
  Deno.env.get("SYNC_LICENSE_PUBLIC_KEY")!,
);
const { hashPassword } = await import(
  "../../functions/pos-api/shared/auth.ts"
);
const password = crypto.randomUUID();
const { salt, hash } = await hashPassword(password);

// A shop with one licence, its devices and three people.
const db = createClient(url, serviceKey, { auth: { persistSession: false } });
const must = async (q: PromiseLike<{ data: any; error: any }>) => {
  const { data, error } = await q;
  if (error) throw new Error(JSON.stringify(error));
  return data;
};
const customer = crypto.randomUUID();
const code = `LOCAL-${customer.slice(0, 8)}`;
const expires = new Date(Date.now() + 86400000).toISOString();
await must(db.from("customers").insert({ id: customer, name: "Two devices" }));
await must(
  db.from("pos_users").insert(
    [
      ["owner-1", "owner", "OWNER", []],
      ["seller-1", "sara", "CASHIER", [
        "pos",
        "bulk_orders",
        "bulk_orders_take",
        "inventory",
        "purchased",
        "picklist",
        "salesman",
      ]],
      ["helper-1", "abel", "CASHIER", ["pickups", "warehouse", "bulk_orders_take"]],
    ].map(([id, username, role, permissions]) => ({
      id,
      username,
      role,
      permissions,
      customer_id: customer,
      pw_salt: salt,
      pw_hash: hash,
      active: true,
    })),
  ),
);
await must(
  db.from("licenses").insert({
    activation_code: code,
    customer_id: customer,
    seat_limit: Number(count),
    expires_at: expires,
  }),
);
const devices = [];
for (let i = 1; i <= Number(count); i++) {
  const name = `device-${i}`;
  await must(
    db.from("device_registrations").insert({
      activation_code: code,
      device_fingerprint: name,
      device_name: name,
    }),
  );
  const payload = text(JSON.stringify({
    format: "wholesale-pos-license",
    version: 2,
    activation_code: code,
    device_fingerprint: name,
    customer_id: customer,
    expires_at: expires,
  }));
  const grants: Record<string, string> = {};
  for (const user of ["owner-1", "seller-1", "helper-1"]) {
    const g = await must(db.rpc("pos_issue_actor_grant", {
      p_customer: customer,
      p_user: user,
      p_device_fingerprint: name,
    }));
    grants[user] = g.grant;
  }
  devices.push({
    license: `${b64url(payload)}.${b64url(ed25519.sign(payload, licenseKey))}`,
    grants,
  });
}

const { handleSyncRequest, SETTLE } = await import(
  "../../functions/sync/index.ts"
);
// Rows of the last seconds are sent twice in real life, and in the busy shops
// with an even number. Elsewhere not, or a row the cloud forgets to send again
// would look fine in a short test.
if (Number(Deno.env.get("SEED") || 1) % 2) SETTLE.ms = 0;
const { handleRequest } = await import("../../functions/pos-api/index.ts");
Deno.serve(
  { hostname: "127.0.0.1", port: Number(port), onListen() {} },
  (req) =>
    new URL(req.url).pathname === "/pos-api"
      ? handleRequest(req)
      : handleSyncRequest(req),
);
await Deno.writeTextFile(
  info,
  JSON.stringify({ url: `http://127.0.0.1:${port}`, code, password, devices }),
);
