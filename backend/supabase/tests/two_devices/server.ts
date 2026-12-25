// Local stand-in for Supabase, for frontend/test/integration/
// two_devices_local_test.dart: the real `sync` function over a real PostgREST
// and the local throwaway PostgreSQL. Started by run.sh; loopback only, every
// key is made up at start and forgotten at exit.
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.39.0";
import { ed25519 } from "https://esm.sh/@noble/curves@1.4.0/ed25519";

const [restUrl, port, jwtSecret, info] = Deno.args;
if (new URL(restUrl).hostname !== "127.0.0.1") throw new Error("local only");
const restPort = Number(port) + 1;
const b64url = (b: Uint8Array) =>
  btoa(String.fromCharCode(...b)).replace(/\+/g, "-").replace(/\//g, "_")
    .replace(/=+$/, "");
const text = (s: string) => new TextEncoder().encode(s);
const hex = (b: Uint8Array) =>
  [...b].map((x) => x.toString(16).padStart(2, "0")).join("");

// supabase-js asks for <url>/rest/v1/...; PostgREST serves from the root.
Deno.serve({ hostname: "127.0.0.1", port: restPort, onListen() {} }, (req) => {
  const u = new URL(req.url);
  return fetch(
    restUrl + u.pathname.replace(/^\/rest\/v1/, "") + u.search,
    { method: req.method, headers: req.headers, body: req.body },
  );
});

const head = b64url(text(JSON.stringify({ alg: "HS256", typ: "JWT" })));
const claims = b64url(text(JSON.stringify({ role: "service_role" })));
const mac = await crypto.subtle.importKey(
  "raw",
  text(jwtSecret),
  { name: "HMAC", hash: "SHA-256" },
  false,
  ["sign"],
);
const signed = await crypto.subtle.sign("HMAC", mac, text(`${head}.${claims}`));
const serviceKey = `${head}.${claims}.${b64url(new Uint8Array(signed))}`;
const licenseKey = ed25519.utils.randomPrivateKey();

const url = `http://127.0.0.1:${restPort}`;
Deno.env.set("SUPABASE_URL", url);
Deno.env.set("SUPABASE_SERVICE_ROLE_KEY", serviceKey);
Deno.env.set(
  "SYNC_LICENSE_PUBLIC_KEY",
  hex(ed25519.getPublicKey(licenseKey)),
);

// A shop with one licence, two devices and three people.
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
      ["helper-1", "abel", "CASHIER", ["pickups", "warehouse"]],
    ].map(([id, username, role, permissions]) => ({
      id,
      username,
      role,
      permissions,
      customer_id: customer,
      pw_salt: "x",
      pw_hash: "x",
      active: true,
    })),
  ),
);
await must(
  db.from("licenses").insert({
    activation_code: code,
    customer_id: customer,
    seat_limit: 2,
    expires_at: expires,
  }),
);
const devices = [];
for (const name of ["device-a", "device-b"]) {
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

const { handleSyncRequest } = await import("../../functions/sync/index.ts");
Deno.serve(
  { hostname: "127.0.0.1", port: Number(port), onListen() {} },
  (req) => handleSyncRequest(req),
);
await Deno.writeTextFile(
  info,
  JSON.stringify({ url: `http://127.0.0.1:${port}`, devices }),
);
