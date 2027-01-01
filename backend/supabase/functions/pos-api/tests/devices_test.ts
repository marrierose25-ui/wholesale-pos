// Device-management authorization tests.
//
// Proves the pos-api list_devices / deactivate_device actions are
// owner-only, tenant-scoped, fingerprint-masked, and self-deactivation
// protected by a SERVER-VERIFIED signed device license — not by any
// client-supplied fingerprint field. The license is a bearer document
// (no device-held key / challenge-response): a copied license_code from
// another active device verifies identically — see the dedicated test
// below and docs/LICENSING.md "Limitations".

import { LICENSE_SECRET_KEY } from "./test_env.ts";
import {
  assert,
  assertEquals,
} from "https://deno.land/std@0.224.0/assert/mod.ts";
import { ed25519 } from "https://esm.sh/@noble/curves@1.4.0/ed25519";
import { createMockDb, resetMockRateLimits, type Row } from "./mock_db.ts";
import { handleRequest } from "../index.ts";
import { signJwt } from "../shared/auth.ts";

const CUST = "11111111-1111-1111-1111-111111111111";
const OTHER_CUST = "22222222-2222-2222-2222-222222222222";
const OWNER_ID = "owner-1";
const CASHIER_ID = "cash-1";
const CODE = "MERCA-7Q2F-9K3X-4D8M-BN";
const FP_SELF = "fp-self-64chars-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const FP_OTHER = "fp-other-64chars-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

function seedDb(rpc?: Record<string, any>) {
  return createMockDb({
    pos_users: [
      {
        id: OWNER_ID,
        customer_id: CUST,
        username: "owner",
        role: "OWNER",
        active: true,
        deleted_at: null,
        token_version: 0,
        permissions: [],
      },
      {
        id: CASHIER_ID,
        customer_id: CUST,
        username: "cash",
        role: "CASHIER",
        active: true,
        deleted_at: null,
        token_version: 0,
        permissions: ["pos"],
      },
      {
        id: "owner-2",
        customer_id: OTHER_CUST,
        username: "other",
        role: "OWNER",
        active: true,
        deleted_at: null,
        token_version: 0,
        permissions: [],
      },
    ] as unknown as Row[],
    licenses: [
      {
        activation_code: CODE,
        customer_id: CUST,
        seat_limit: 3,
        expires_at: null,
        revoked_at: null,
      },
      {
        activation_code: "OTHER-CODE-XXXX-XXXX-XXXX-XXXX",
        customer_id: OTHER_CUST,
        seat_limit: 3,
        expires_at: null,
        revoked_at: null,
      },
    ] as unknown as Row[],
    device_registrations: [
      {
        id: "reg-self",
        activation_code: CODE,
        device_fingerprint: FP_SELF,
        device_name: "This PC",
        first_seen: "2026-01-01T00:00:00Z",
        last_heartbeat: "2026-01-02T00:00:00Z",
        revoked_at: null,
      },
      {
        id: "reg-other",
        activation_code: CODE,
        device_fingerprint: FP_OTHER,
        device_name: "Lost phone",
        first_seen: "2026-01-01T00:00:00Z",
        last_heartbeat: "2026-01-02T00:00:00Z",
        revoked_at: null,
      },
      {
        id: "reg-foreign",
        activation_code: "OTHER-CODE-XXXX-XXXX-XXXX-XXXX",
        device_fingerprint: "fp-foreign",
        device_name: "Foreign device",
        first_seen: "2026-01-01T00:00:00Z",
        last_heartbeat: null,
        revoked_at: null,
      },
    ] as unknown as Row[],
    license_audit: [] as unknown as Row[],
    pos_audit_logs: [] as unknown as Row[],
  }, rpc);
}

// --- Signed device-license proofs -----------------------------------------
// deactivate_device requires the caller's Ed25519-signed license so the
// server — not a request field — knows which hardware is calling.
function b64u(bytes: Uint8Array): string {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}
function canonicalJson(v: any): string {
  if (Array.isArray(v)) return "[" + v.map(canonicalJson).join(",") + "]";
  if (v && typeof v === "object") {
    return "{" + Object.keys(v).sort()
      .map((k) => JSON.stringify(k) + ":" + canonicalJson(v[k])).join(",") +
      "}";
  }
  return JSON.stringify(v);
}
async function makeLicense(
  overrides: Record<string, unknown> = {},
  secretKey: Uint8Array = LICENSE_SECRET_KEY,
): Promise<string> {
  const payload = {
    format: "wholesale-pos-license",
    version: 2,
    product: "wholesale_pos",
    entitlements: ["pos"],
    activation_code: CODE,
    customer_id: CUST,
    device_fingerprint: FP_SELF,
    issued_at: new Date(Date.now() - 86400000).toISOString().replace(
      /\.\d{3}Z$/,
      "Z",
    ),
    expires_at: new Date(Date.now() + 86400000 * 300).toISOString().replace(
      /\.\d{3}Z$/,
      "Z",
    ),
    ...overrides,
  };
  const bytes = new TextEncoder().encode(canonicalJson(payload));
  const sig = ed25519.sign(bytes, secretKey);
  return `${b64u(bytes)}.${b64u(sig)}`;
}

async function authed(
  db: any,
  action: string,
  body: Record<string, unknown>,
  opts: { userId?: string; customerId?: string; role?: string; tv?: number } =
    {},
) {
  const token = await signJwt({
    sub: opts.userId ?? OWNER_ID,
    cid: opts.customerId ?? CUST,
    role: opts.role ?? "OWNER",
    tv: opts.tv ?? 0,
  });
  return handleRequest(
    new Request("http://localhost/pos-api", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: `Bearer ${token}`,
      },
      body: JSON.stringify({ action, ...body }),
    }),
    db,
  );
}

Deno.test("list_devices: missing JWT rejected", async () => {
  resetMockRateLimits();
  const db = seedDb();
  const res = await handleRequest(
    new Request("http://localhost/pos-api", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ action: "list_devices" }),
    }),
    db,
  );
  assertEquals(res.status, 401);
});

Deno.test("list_devices: cashier JWT rejected (owner-only)", async () => {
  resetMockRateLimits();
  const db = seedDb();
  const res = await authed(db, "list_devices", {}, {
    userId: CASHIER_ID,
    role: "CASHIER",
  });
  assertEquals(res.status, 403);
});

Deno.test("list_devices: owner gets masked fingerprints + registration ids", async () => {
  resetMockRateLimits();
  const db = seedDb();
  const res = await authed(db, "list_devices", {
    device_fingerprint: FP_SELF,
  });
  assertEquals(res.status, 200);
  const body = await res.json();
  assertEquals(body.ok, true);
  assertEquals(body.active_devices, 2);
  const self = body.devices.find((d: any) => d.id === "reg-self");
  const other = body.devices.find((d: any) => d.id === "reg-other");
  assert(self && other);
  assertEquals(self.is_self, true);
  assertEquals(other.is_self, false);
  // No full fingerprint anywhere in the payload.
  const raw = JSON.stringify(body);
  assert(!raw.includes(FP_SELF), "full self fingerprint leaked");
  assert(!raw.includes(FP_OTHER), "full other fingerprint leaked");
  assert(other.fingerprint_masked.length < FP_OTHER.length);
});

Deno.test("list_devices: verified license overrides a forged fingerprint hint", async () => {
  resetMockRateLimits();
  const db = seedDb();
  const res = await authed(db, "list_devices", {
    device_fingerprint: FP_OTHER, // forged hint
    license: await makeLicense(), // proves FP_SELF
  });
  assertEquals(res.status, 200);
  const body = await res.json();
  const self = body.devices.find((d: any) => d.id === "reg-self");
  const other = body.devices.find((d: any) => d.id === "reg-other");
  assertEquals(self.is_self, true);
  assertEquals(other.is_self, false);
});

Deno.test("list_devices: wrong-tenant owner sees no foreign devices", async () => {
  resetMockRateLimits();
  const db = seedDb();
  const res = await authed(db, "list_devices", {}, {
    userId: "owner-2",
    customerId: OTHER_CUST,
  });
  assertEquals(res.status, 200);
  const body = await res.json();
  assertEquals(body.active_devices, 1);
  assertEquals(body.devices[0].id, "reg-foreign");
});

Deno.test("deactivate_device: owner deactivates another device, audited", async () => {
  resetMockRateLimits();
  const db = seedDb();
  const res = await authed(db, "deactivate_device", {
    registration_id: "reg-other",
    license: await makeLicense(), // device-bound to FP_SELF
  });
  assertEquals(res.status, 200);
  const body = await res.json();
  assertEquals(body.ok, true);
  const reg = db.table("device_registrations").find((r) =>
    r.id === "reg-other"
  );
  assert(reg && reg.revoked_at != null);
  const auditRows = db.table("license_audit");
  assert(auditRows.some((r) => r.event === "deactivate"));
});

Deno.test("deactivate_device: self-deactivation refused via verified proof", async () => {
  resetMockRateLimits();
  const db = seedDb();
  // License proves the caller IS reg-self's device; deactivating it must 409
  // even though no fingerprint field is sent at all.
  const res = await authed(db, "deactivate_device", {
    registration_id: "reg-self",
    license: await makeLicense(),
  });
  assertEquals(res.status, 409);
  const reg = db.table("device_registrations").find((r) => r.id === "reg-self");
  assert(reg && reg.revoked_at == null, "self row must stay active");
});

Deno.test("deactivate_device: forged body fingerprint cannot spoof self", async () => {
  resetMockRateLimits();
  const db = seedDb();
  // Attacker-controlled field claims to be FP_OTHER while the verified
  // license proves FP_SELF: the request field is ignored entirely, so
  // deactivating reg-other still succeeds and reg-self is untouched.
  const res = await authed(db, "deactivate_device", {
    registration_id: "reg-other",
    device_fingerprint: FP_OTHER, // forged hint — must not be trusted
    license: await makeLicense(),
  });
  assertEquals(res.status, 200);
});

Deno.test("deactivate_device: owner session without license stops a device", async () => {
  resetMockRateLimits();
  const db = seedDb();
  const res = await authed(db, "deactivate_device", {
    registration_id: "reg-other",
    device_fingerprint: FP_SELF,
  });
  assertEquals(res.status, 200);
  const reg = db.table("device_registrations").find((r) =>
    r.id === "reg-other"
  );
  assert(reg && reg.revoked_at != null, "owner without license stops device");
});

Deno.test("deactivate_device and the backup: a cashier gets 403, nothing changes", async () => {
  resetMockRateLimits();
  const db = seedDb();
  for (
    const action of [
      "deactivate_device",
      "backup_pull",
      "backup_audit_logs",
      "backup_done",
    ]
  ) {
    const res = await authed(db, action, {
      registration_id: "reg-other",
      pages: [{ table: "users" }],
    }, { userId: CASHIER_ID, role: "CASHIER" });
    assertEquals(res.status, 403, action);
  }
  const reg = db.table("device_registrations").find((r) =>
    r.id === "reg-other"
  );
  assertEquals(reg?.revoked_at ?? null, null);
});

Deno.test("deactivate_device: forged license signature rejected", async () => {
  resetMockRateLimits();
  const db = seedDb();
  const wrongKey = ed25519.utils.randomPrivateKey();
  const res = await authed(db, "deactivate_device", {
    registration_id: "reg-other",
    license: await makeLicense({}, wrongKey),
  });
  assertEquals(res.status, 403);
});

Deno.test("deactivate_device: license for another tenant rejected", async () => {
  resetMockRateLimits();
  const db = seedDb();
  const res = await authed(db, "deactivate_device", {
    registration_id: "reg-other",
    license: await makeLicense({ customer_id: OTHER_CUST }),
  });
  assertEquals(res.status, 403);
});

Deno.test("deactivate_device: web owner session without license stops a device", async () => {
  resetMockRateLimits();
  const db = seedDb();
  const res = await authed(db, "deactivate_device", {
    registration_id: "reg-other",
  });
  assertEquals(res.status, 200);
});

Deno.test("deactivate_device: license whose device was revoked is not proof", async () => {
  resetMockRateLimits();
  const db = seedDb();
  // Revoke the caller's own registration, then try to manage devices with
  // its still-unexpired license: the active-seat check must refuse.
  const self = db.table("device_registrations").find((r) =>
    r.id === "reg-self"
  );
  assert(self);
  self.revoked_at = new Date().toISOString();
  const res = await authed(db, "deactivate_device", {
    registration_id: "reg-other",
    license: await makeLicense(),
  });
  assertEquals(res.status, 403);
});

Deno.test("deactivate_device: copied license is bearer proof, not hardware-bound", async () => {
  resetMockRateLimits();
  const db = seedDb();
  // The signed license is a bearer DOCUMENT: there is no device-held
  // private key and no challenge-response, so a license_code copied from
  // another still-active device (FP_OTHER's, minted below exactly as
  // activation would have issued it) verifies identically. Self-protection
  // therefore follows the LICENSE's fingerprint, not proven hardware:
  // presenting FP_OTHER's license while targeting reg-self (FP_SELF)
  // deactivates the caller's own device — the check sees "device FP_OTHER
  // is acting", which is not the target. This pins the documented
  // limitation; it is NOT a claim
  // that hardware-bound proof-of-possession exists.
  const res = await authed(db, "deactivate_device", {
    registration_id: "reg-self",
    license: await makeLicense({ device_fingerprint: FP_OTHER }),
  });
  assertEquals(res.status, 200);
  const reg = db.table("device_registrations").find((r) => r.id === "reg-self");
  assert(reg && reg.revoked_at != null);
});

Deno.test("deactivate_device: wrong-tenant registration id is 404", async () => {
  resetMockRateLimits();
  const db = seedDb();
  const res = await authed(db, "deactivate_device", {
    registration_id: "reg-foreign",
    license: await makeLicense(),
  });
  assertEquals(res.status, 404);
  const reg = db.table("device_registrations").find((r) =>
    r.id === "reg-foreign"
  );
  assert(reg && reg.revoked_at == null);
});

Deno.test("deactivate_device: cashier rejected before any lookup", async () => {
  resetMockRateLimits();
  const db = seedDb();
  const res = await authed(db, "deactivate_device", {
    registration_id: "reg-other",
  }, { userId: CASHIER_ID, role: "CASHIER" });
  assertEquals(res.status, 403);
});

Deno.test("durable rate limit: login failures throttle across instances", async () => {
  resetMockRateLimits();
  const db = seedDb();
  // No such user -> each attempt records a failure under the identity key.
  let saw429 = false;
  for (let i = 0; i < 15 && !saw429; i++) {
    const res = await handleRequest(
      new Request("http://localhost/pos-api", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          action: "login",
          activation_code: CODE,
          username: "ghost",
          password: "wrong-password-1",
        }),
      }),
      db,
    );
    if (res.status === 429) saw429 = true;
  }
  assert(saw429, "expected login throttle 429");
  // And it persists for a "new instance" (fresh MockDb).
  const db2 = seedDb();
  const res2 = await handleRequest(
    new Request("http://localhost/pos-api", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        action: "login",
        activation_code: CODE,
        username: "ghost",
        password: "wrong-password-1",
      }),
    }),
    db2,
  );
  assertEquals(res2.status, 429);
});

// --- Sticky revocation, owner reactivation ---------------------

/// In-memory pos_reactivate_device mirroring the server schema.
function reactivateRpc() {
  return {
    pos_reactivate_device: (p: any, d: any) => {
      const reg = d.table("device_registrations").find((r: any) =>
        r.id === p.p_registration_id
      );
      if (!reg) return { status: "not_found" };
      const lic = d.table("licenses").find((l: any) =>
        l.activation_code === reg.activation_code
      );
      if (!lic || lic.customer_id !== p.p_customer_id) {
        return { status: "not_found" };
      }
      const same = d.table("device_registrations").filter((r: any) =>
        r.activation_code === reg.activation_code &&
        r.device_fingerprint === reg.device_fingerprint
      );
      if (same.some((r: any) => r.revoked_at == null)) {
        return { status: "already_active" };
      }
      const target =
        same.sort((a: any, b: any) =>
          String(b.revoked_at).localeCompare(String(a.revoked_at))
        )[0];
      target.revoked_at = null;
      return { status: "reactivated", registration_id: target.id };
    },
  };
}

Deno.test("list_devices: deactivated tills are listed once each for the owner", async () => {
  resetMockRateLimits();
  const db = seedDb();
  db.table("device_registrations").find((r: any) => r.id === "reg-other")!
    .revoked_at = "2026-02-01T00:00:00Z";
  db.table("device_registrations").push(
    {
      id: "reg-other-old",
      activation_code: CODE,
      device_fingerprint: FP_OTHER,
      device_name: "Lost phone (old)",
      first_seen: "2025-01-01T00:00:00Z",
      last_heartbeat: null,
      revoked_at: "2025-06-01T00:00:00Z",
    } as unknown as Row,
    {
      id: "reg-foreign-old",
      activation_code: "OTHER-CODE-XXXX-XXXX-XXXX-XXXX",
      device_fingerprint: "fp-foreign-old",
      device_name: "Foreign old",
      first_seen: "2025-01-01T00:00:00Z",
      last_heartbeat: null,
      revoked_at: "2025-06-01T00:00:00Z",
    } as unknown as Row,
  );
  const res = await authed(db, "list_devices", {});
  const body = await res.json();
  assertEquals(body.active_devices, 1);
  assertEquals(body.deactivated_devices.length, 1);
  assertEquals(body.deactivated_devices[0].id, "reg-other");
  assert(!JSON.stringify(body).includes(FP_OTHER), "full fingerprint leaked");
});

Deno.test("reactivate_device: owner brings a deactivated till back", async () => {
  resetMockRateLimits();
  const db = seedDb(reactivateRpc());
  const reg = db.table("device_registrations").find((r: any) =>
    r.id === "reg-other"
  )!;
  reg.revoked_at = "2026-02-01T00:00:00Z";
  const res = await authed(db, "reactivate_device", {
    registration_id: "reg-other",
  });
  assertEquals(res.status, 200);
  assertEquals((await res.json()).ok, true);
  assertEquals(reg.revoked_at, null);
  assert(
    db.table("pos_audit_logs").some((a: any) =>
      a.action === "DEVICE_REACTIVATED"
    ),
  );
  const again = await authed(db, "reactivate_device", {
    registration_id: "reg-other",
  });
  assertEquals(again.status, 409);
});

Deno.test("reactivate_device: cashier refused, foreign device not found", async () => {
  resetMockRateLimits();
  const db = seedDb(reactivateRpc());
  db.table("device_registrations").find((r: any) => r.id === "reg-foreign")!
    .revoked_at = "2026-02-01T00:00:00Z";
  const cashier = await authed(db, "reactivate_device", {
    registration_id: "reg-other",
  }, { userId: CASHIER_ID, role: "CASHIER" });
  assertEquals(cashier.status, 403);
  const foreign = await authed(db, "reactivate_device", {
    registration_id: "reg-foreign",
  });
  assertEquals(foreign.status, 404);
  assert(
    db.table("device_registrations").find((r: any) => r.id === "reg-foreign")!
      .revoked_at != null,
  );
});

// --- An owner's voids released with the device's own grant ------------------
const grants: Record<string, string> = {
  "g-owner": OWNER_ID,
  "g-cash": CASHIER_ID,
};
const grantRpc = {
  pos_actor_grant_hash: (p: any) => p.p_token,
  pos_resolve_actor_grant: (p: any) =>
    p.p_customer === CUST && p.p_device_fingerprint === FP_SELF &&
      grants[p.p_grant_hash]
      ? [{ user_id: grants[p.p_grant_hash] }]
      : [],
};
async function voidSession(
  grant: string,
  license?: string,
  action = "owner_void_session",
) {
  resetMockRateLimits();
  const db = seedDb(grantRpc);
  const res = await handleRequest(
    new Request("http://localhost/pos-api", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        action,
        license: license ?? await makeLicense(),
        grant,
      }),
    }),
    db,
  );
  return { db, status: res.status, json: await res.json() };
}

Deno.test("owner_void_session: only the owner's own grant on this device", async () => {
  assertEquals((await voidSession("g-owner")).status, 200);
  assertEquals((await voidSession("g-cash")).status, 403);
  assertEquals((await voidSession("made-up")).status, 401);
  // The grant of this device does not work with another device's license.
  const other = await makeLicense({ device_fingerprint: FP_OTHER });
  assertEquals((await voidSession("g-owner", other)).status, 401);
  assert((await voidSession("g-owner", "no.license")).status >= 400);
});

Deno.test("owner_void_session: its session voids and does nothing else", async () => {
  const { db, json } = await voidSession("g-owner");
  const call = (action: string) =>
    handleRequest(
      new Request("http://localhost/pos-api", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: `Bearer ${json.token}`,
        },
        body: JSON.stringify({ action }),
      }),
      db,
    );
  for (const action of ["list_users", "list_devices", "save_shop_profile"]) {
    assertEquals((await call(action)).status, 403, action);
  }
  assert((await call("list_void_requests")).status !== 403);
});

// Phones and PCs learn about a deleted worker from the row itself: without it
// the ones that were offline would keep letting that worker sign in.
Deno.test("delete_user keeps the row, also for a worker without history", async () => {
  const db = seedDb();
  await authed(db, "set_user_active", {
    target_user_id: CASHIER_ID,
    active: false,
  });
  const res = await authed(db, "delete_user", { target_user_id: CASHIER_ID });
  assertEquals(res.status, 200);
  const row = db.table("pos_users").find((u) => u.id === CASHIER_ID);
  assertEquals(row?.active, false);
  assert(row?.deleted_at);
});

Deno.test("password_session: changes a password and nothing else", async () => {
  const open = (grant: string) =>
    voidSession(grant, undefined, "password_session");
  assertEquals((await open("made-up")).status, 401);
  for (const grant of ["g-owner", "g-cash"]) {
    const { db, status, json } = await open(grant);
    assertEquals(status, 200);
    const call = async (action: string, body = {}) => {
      const res = await handleRequest(
        new Request("http://localhost/pos-api", {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            Authorization: `Bearer ${json.token}`,
          },
          body: JSON.stringify({ action, ...body }),
        }),
        db,
      );
      await res.body?.cancel();
      return res.status;
    };
    for (const action of ["list_users", "set_user_active", "decide_void"]) {
      assertEquals(await call(action), 403, `${grant} ${action}`);
    }
    // The phone knows the cashier under an id of its own.
    assertEquals(
      await call("reset_password", {
        target_user_id: "phone-id",
        target_username: "CASH",
        new_password: "new-password",
      }),
      grant === "g-owner" ? 200 : 403,
    );
    const cashier = db.table("pos_users").find((r: any) => r.id === CASHIER_ID);
    assertEquals(!!cashier!.pw_hash, grant === "g-owner");
  }
});
