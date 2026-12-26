// Pos-api action tests: the finished-sale edit envelope and the
// register-day date parameters.
//
// The SQL behaviour itself (lines rewritten, totals recomputed, stock diff,
// tenant isolation) is asserted by backend/supabase/tests/edits_and_voids_test.sql
// against the replayed migration; here we prove the pos-api envelope carries
// exactly what the core functions expect and that the register-day actions
// hand over Addis calendar dates, not timestamps.

import "./test_env.ts";
import { assertEquals } from "jsr:@std/assert@1";
import { createMockDb, type MockDb, type Row } from "./mock_db.ts";
import { signJwt } from "../shared/auth.ts";

const { handleRequest } = await import("../index.ts");

const CID = "cust-edit";
const OWNER_ID = "user-owner-edit";
const CASHIER_ID = "user-cashier-edit";
const NOW = "2026-12-17T00:00:00Z";

function baseSeed(): Record<string, Row[]> {
  return {
    pos_users: [
      {
        id: OWNER_ID,
        customer_id: CID,
        username: "0900000000",
        role: "OWNER",
        active: true,
        permissions: [],
        token_version: 0,
        pw_salt: "",
        pw_hash: "",
        is_demo: false,
        deleted_at: null,
        created_at: NOW,
      },
      {
        id: CASHIER_ID,
        customer_id: CID,
        username: "0911111111",
        role: "CASHIER",
        active: true,
        permissions: ["pos", "register_history"],
        token_version: 0,
        pw_salt: "",
        pw_hash: "",
        is_demo: false,
        deleted_at: null,
        created_at: NOW,
      },
    ],
    licenses: [{
      activation_code: "ACT-EDIT",
      customer_id: CID,
      revoked_at: null,
      expires_at: null,
    }],
  };
}

async function callAs(
  db: MockDb,
  action: string,
  body: Record<string, unknown>,
  actor: { id: string; role: string; perms?: string[] },
): Promise<{ status: number; json: Record<string, any> }> {
  const seed = db.table("pos_users").find((u) => u.id === actor.id);
  if (seed && actor.perms) seed.permissions = actor.perms;
  const token = await signJwt({
    sub: actor.id,
    cid: CID,
    role: actor.role,
    tv: 0,
  });
  const req = new Request("http://localhost/pos-api", {
    method: "POST",
    headers: {
      "content-type": "application/json",
      authorization: `Bearer ${token}`,
    },
    body: JSON.stringify({ action, ...body }),
  });
  const res = await handleRequest(req, db);
  return { status: res.status, json: await res.json() };
}

Deno.test("edit_sale forwards lines, normalised payments and the actor", async () => {
  const captured: Record<string, unknown>[] = [];
  const db = createMockDb(baseSeed(), {
    pos_sale_edit_apply_core: (params) => {
      captured.push(params);
      return { ok: true, revision_id: "rev-1" };
    },
  });
  const res = await callAs(db, "edit_sale", {
    sale_id: "sale-1",
    expected_revision: 2,
    kind: "ITEMS",
    note: "wrong qty",
    lines: [
      {
        product_id: "p1",
        quantity_milliunits: 2000,
        unit_price_minor_units: 5000,
      },
    ],
    payments: { cash: 10000, bank: 0, loan: 0, bank_name: "CBE" },
  }, { id: OWNER_ID, role: "OWNER" });

  assertEquals(res.status, 200);
  assertEquals(res.json, { ok: true });
  assertEquals(captured.length, 1);
  const params = captured[0] as Record<string, any>;
  assertEquals(params.p_customer, CID);
  assertEquals(params.p_user, OWNER_ID);
  const payload = params.p_payload as Record<string, any>;
  assertEquals(payload.sale_id, "sale-1");
  assertEquals(payload.expected_revision, 2);
  // The {cash, bank, loan} envelope becomes the method/amount rows the SQL
  // core sums per method.
  assertEquals(payload.payments, [
    { method: "CASH", amount_minor_units: 10000 },
    { method: "BANK", amount_minor_units: 0, bank_name: "CBE" },
    { method: "LOAN", amount_minor_units: 0 },
  ]);
  assertEquals(payload.lines.length, 1);
  assertEquals(payload.lines[0].product_id, "p1");
});

Deno.test("edit_sale surfaces a refused edit as a failure, not a 500", async () => {
  const db = createMockDb(baseSeed(), {
    pos_sale_edit_apply_core: () => ({
      __error: "This sale was changed on another device. Open it again.",
    }),
  });
  const res = await callAs(db, "edit_sale", {
    sale_id: "sale-1",
    expected_revision: 1,
    lines: [{ product_id: "p1", quantity_milliunits: 1000 }],
    payments: { cash: 5000 },
  }, { id: OWNER_ID, role: "OWNER" });
  // rpcFailure classifies this as a client-error rejection.
  assertEquals(res.status, 400);
  assertEquals(
    (res.json as Record<string, unknown>).error,
    "This sale was changed on another device. Open it again.",
  );
});

Deno.test("register_day hands over an Addis calendar date", async () => {
  const captured: Record<string, unknown>[] = [];
  const day = {
    day: "2026-12-17",
    drawer_start: 100,
    cash_sales: 250,
    drawer_end: 350,
  };
  const db = createMockDb(baseSeed(), {
    pos_register_day: (params) => {
      captured.push(params);
      return day;
    },
  });
  const res = await callAs(db, "register_day", {
    // The browser sends the shop's midnight, which is 21:00 the evening
    // before in UTC. Cutting off the date gave the shop yesterday's register.
    day: "2026-12-16T21:00:00.000Z",
  }, { id: CASHIER_ID, role: "CASHIER" });

  assertEquals(res.status, 200);
  assertEquals(res.json, { ok: true, day });
  assertEquals(captured.length, 1);
  assertEquals((captured[0] as Record<string, any>).p_day, "2026-12-17");
});

Deno.test("register_days hands over calendar date bounds", async () => {
  const captured: Record<string, unknown>[] = [];
  const days = [{ day: "2026-12-16" }, { day: "2026-12-17" }];
  const db = createMockDb(baseSeed(), {
    pos_register_days: (params) => {
      captured.push(params);
      return days;
    },
  });
  const res = await callAs(db, "register_days", {
    period_start: "2026-12-16T00:00:00.000Z",
    period_end: "2026-12-17T20:59:59.000Z",
  }, { id: CASHIER_ID, role: "CASHIER" });

  assertEquals(res.status, 200);
  assertEquals(res.json, { ok: true, days });
  const params = captured[0] as Record<string, any>;
  assertEquals(params.p_start, "2026-12-16");
  assertEquals(params.p_end, "2026-12-17");
});

Deno.test("get_sale_revisions returns the sale's revisions with editor names for its cashier", async () => {
  const db = createMockDb({
    ...baseSeed(),
    sales: [{
      id: "sale-1",
      customer_id: CID,
      cashier_id: CASHIER_ID,
      receipt_number: "REC-1",
      status: "COMPLETED",
    }],
    sale_revisions: [
      {
        id: "rev-2",
        customer_id: CID,
        sale_id: "sale-1",
        revision_no: 2,
        edited_by: CASHIER_ID,
        edited_at: "2026-12-17T10:00:00Z",
        kind: "ITEMS",
        before_json: { lines: [], payments: [], totals: { total: 0 } },
        after_json: { lines: [], payments: [], totals: { total: 0 } },
        note: "qty up",
      },
      {
        id: "rev-1",
        customer_id: CID,
        sale_id: "sale-1",
        revision_no: 1,
        edited_by: OWNER_ID,
        edited_at: "2026-12-17T09:00:00Z",
        kind: "ITEMS",
        before_json: { lines: [], payments: [], totals: { total: 0 } },
        after_json: { lines: [], payments: [], totals: { total: 0 } },
        note: null,
      },
      {
        id: "rev-other",
        customer_id: "cust-other",
        sale_id: "sale-1",
        revision_no: 1,
        edited_by: OWNER_ID,
        edited_at: "2026-12-17T09:00:00Z",
        kind: "ITEMS",
        before_json: {},
        after_json: {},
        note: null,
      },
    ],
  });
  const res = await callAs(db, "get_sale_revisions", { sale_id: "sale-1" }, {
    id: CASHIER_ID,
    role: "CASHIER",
    perms: ["pos", "register"],
  });
  assertEquals(res.status, 200);
  const revisions = res.json.revisions as Record<string, any>[];
  assertEquals(revisions.map((r) => r.revision_no), [1, 2]);
  assertEquals(revisions[0].edited_by_name, "0900000000");
  assertEquals(revisions[1].edited_by_name, "0911111111");
  // Tenant isolation: the other tenant's revision never leaks in.
  assertEquals(revisions.some((r) => r.id === "rev-other"), false);
});

Deno.test("get_sale_revisions refuses another cashier's sale", async () => {
  const db = createMockDb({
    ...baseSeed(),
    pos_users: [
      ...baseSeed().pos_users,
      {
        id: "user-cashier-2",
        customer_id: CID,
        username: "0922222222",
        role: "CASHIER",
        active: true,
        permissions: ["pos"],
        token_version: 0,
        pw_salt: "",
        pw_hash: "",
        is_demo: false,
        deleted_at: null,
        created_at: NOW,
      },
    ],
    sales: [{
      id: "sale-1",
      customer_id: CID,
      cashier_id: CASHIER_ID,
      receipt_number: "REC-1",
      status: "COMPLETED",
    }],
    sale_revisions: [],
  });
  const res = await callAs(db, "get_sale_revisions", { sale_id: "sale-1" }, {
    id: "user-cashier-2",
    role: "CASHIER",
    perms: ["pos"],
  });
  assertEquals(res.status, 403);
  assertEquals(res.json.ok, false);
});

Deno.test("register reads accept the plain register tick as an alias", async () => {
  const db = createMockDb(baseSeed(), {
    pos_register_day: () => ({ day: "2026-12-17" }),
  });
  const res = await callAs(db, "register_day", { day: "2026-12-17" }, {
    id: CASHIER_ID,
    role: "CASHIER",
    perms: ["register"],
  });
  assertEquals(res.status, 200);
  assertEquals(res.json.ok, true);
});

Deno.test("cancel_bulk_order_lines never turns a bad line list into cancel-all", async () => {
  const captured: Record<string, unknown>[] = [];
  const db = createMockDb(baseSeed(), {
    pos_bulk_order_cancel_lines: (params) => {
      captured.push(params);
      return null;
    },
  });
  const cancel = (lines?: unknown[]) =>
    callAs(db, "cancel_bulk_order_lines", { order_id: "bo-1", lines }, {
      id: OWNER_ID,
      role: "OWNER",
    });

  for (
    const bad of [
      [],
      [null],
      [{ line_id: "l1", quantity_milliunits: "oops" }],
      [{ line_id: "", quantity_milliunits: 1000 }],
      [{ line_id: "l1", quantity_milliunits: 0 }],
      [
        { line_id: "l1", quantity_milliunits: 1000 },
        { line_id: "l2", quantity_milliunits: -1 },
      ],
    ]
  ) {
    assertEquals((await cancel(bad)).status, 400);
  }
  assertEquals(captured.length, 0);

  assertEquals(
    (await cancel([
      { line_id: "l1", quantity_milliunits: 1000 },
      { line_id: "l2", quantity_milliunits: 0 },
    ])).status,
    200,
  );
  assertEquals(captured[0].p_lines, [
    { line_id: "l1", quantity_milliunits: 1000 },
  ]);
  // No list at all is the whole-order cancel.
  assertEquals((await cancel()).status, 200);
  assertEquals(captured[1].p_lines, null);
});
