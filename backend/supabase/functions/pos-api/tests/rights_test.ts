// The server's `may` gives the app's answers, and saving rights goes through
// the database's merge.
import { assertEquals, assertThrows } from "jsr:@std/assert@1";
import { may, normalizeRights } from "../shared/rights.ts";
import {
  createUser,
  setUserPermissions,
} from "../modules/users/user_actions.ts";
import { createMockDb } from "./mock_db.ts";
import { FEATURE_KEYS } from "../shared/authorization.ts";

const cases: [string[], string, string][] = JSON.parse(
  await Deno.readTextFile(
    new URL("../../../tests/rights_cases.json", import.meta.url),
  ),
);

Deno.test("may answers every shared case like the app", () => {
  for (const [permissions, action, want] of cases) {
    assertEquals(
      may({ role: "CASHIER", permissions }, action),
      want,
      `${action} ${permissions}`,
    );
  }
});

Deno.test("bad entries are refused", () => {
  for (const bad of ["sale_edit:ask", "foo:yes", "giveaway:maybe"]) {
    assertThrows(
      () => normalizeRights(["pos", bad], FEATURE_KEYS),
      Error,
      `Unknown right: ${bad}.`,
    );
  }
});

Deno.test("saving rights stores what the database's merge answers", async () => {
  const stored = ["pos", "sale_return:ask", "rights:2"];
  const db = createMockDb({
    pos_users: [{
      id: "w",
      customer_id: "c",
      role: "CASHIER",
      username: "0911",
      permissions: stored,
      deleted_at: null,
    }],
  }, { pos_merge_rights: () => ["register", "sale_return:ask", "rights:2"] });
  const ctx = { customerId: "c", userId: "o", role: "OWNER" } as any;
  const save = (permissions: unknown) =>
    setUserPermissions(db, ctx, { target_user_id: "w", permissions });
  assertEquals((await save(["register", "settings"])).status, 200);
  assertEquals(db.rpcCalls[0].params, {
    p_old: stored,
    p_new: ["register"],
    p_given: true,
  });
  assertEquals(db.table("pos_users")[0].permissions, [
    "register",
    "sale_return:ask",
    "rights:2",
  ]);
  const bad = await save(["foo:yes"]);
  assertEquals(bad.status, 400);
  assertEquals((await bad.json()).error, "Unknown right: foo:yes.");
  await save(undefined);
  assertEquals(db.rpcCalls.at(-1)!.params!.p_given, false);
  const made = await createUser(db, ctx, {
    username: "0922222222",
    role: "CASHIER",
    password: "password123",
    permissions: ["foo:yes"],
  });
  assertEquals(made.status, 400);
});
