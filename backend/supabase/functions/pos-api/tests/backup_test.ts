// The backup a browser saves: nothing left out, no password, owner only.
//
// Run: deno test --allow-env backend/supabase/functions/pos-api/tests
import { assertEquals } from "jsr:@std/assert@1";
import {
  backupAuditLogs,
  backupDone,
  backupPull,
} from "../modules/settings/backup.ts";

const CTX = { customerId: "shop-1", userId: "owner-1" } as any;

/// One table whose rows are read by their id, and what was asked of it.
function fakeDb(rows: any[]) {
  const seen = { eq: [] as unknown[][], limits: [] as number[] };
  const inserted: any[] = [];
  const db = {
    rpc: (_: string, p: any) =>
      Promise.resolve({
        data: p.p_pages.map((x: any) => x.table),
        error: null,
      }),
    from: () => {
      let after = "";
      const q: any = {
        select: () => q,
        gt: () => q,
        order: () => q,
        eq: (...a: unknown[]) => (seen.eq.push(a), q),
        or: (s: string) => {
          after = /id\.gt\."([^"]+)"/.exec(s)![1];
          return q;
        },
        insert: (row: any) => {
          inserted.push(row);
          return Promise.resolve({ error: null });
        },
        limit: (n: number) => {
          seen.limits.push(n);
          return Promise.resolve({
            data: rows.filter((r) => r.id > after).slice(0, n),
            error: null,
          });
        },
      };
      return q;
    },
  };
  return { db, seen, inserted };
}

const rows = (n: number, extra = {}) =>
  Array.from({ length: n }, (_, i) => ({
    id: `r${String(i).padStart(4, "0")}`,
    received_at: "2026-12-01T00:00:00+00:00",
    created_at: "2026-12-01T00:00:00+00:00",
    ...extra,
  }));

Deno.test("backup_pull: 130 cash movements arrive in pages of 50, none lost", async () => {
  const { db, seen } = fakeDb(rows(130));
  const got: string[] = [];
  let cursor: any = null;
  for (let more = true; more;) {
    const res = await backupPull(db, CTX, {
      pages: [{ table: "cash_movements", cursor }],
      customer_id: "shop-2",
    });
    const page = (await res.json()).pages[0];
    got.push(...page.rows.map((r: any) => r.id));
    cursor = page.next_cursor;
    more = page.has_more;
  }
  assertEquals(got, rows(130).map((r) => r.id));
  assertEquals(seen.limits, [50, 50, 50]);
  assertEquals(new Set(seen.eq.map((a) => a[1])), new Set(["shop-1"]));
});

Deno.test("backup_pull: no password, no unknown table, no made-up cursor", async () => {
  const { db } = fakeDb(rows(2, { pw_hash: "h", pw_salt: "s", role: "OWNER" }));
  const res = await backupPull(db, CTX, { pages: [{ table: "users" }] });
  const text = await res.text();
  assertEquals(JSON.parse(text).pages[0].rows.length, 2);
  assertEquals(/pw_hash|pw_salt/.test(text), false);
  for (
    const pages of [[], [{ table: "nope" }], [{
      table: "users",
      cursor: { received_at: "x),or(", id: "a" },
    }]]
  ) assertEquals((await backupPull(db, CTX, { pages })).status, 400);
});

Deno.test("backup_audit_logs: goes on after the last row, bad cursor refused", async () => {
  const { db } = fakeDb(rows(1500));
  const first = (await (await backupAuditLogs(db, CTX, {})).json()).rows;
  const { created_at, id } = first.at(-1);
  const after = { created_at, id };
  const second = await (await backupAuditLogs(db, CTX, { after })).json();
  assertEquals([first.length, second.rows.length], [1000, 500]);
  const bad = { created_at: "2026-12-01,customer_id.neq.x", id };
  assertEquals((await backupAuditLogs(db, CTX, { after: bad })).status, 400);
});

Deno.test("backup_done writes one complete audit row", async () => {
  const { db, inserted } = fakeDb([]);
  await backupDone(db, CTX);
  assertEquals(inserted.length, 1);
  assertEquals(typeof inserted[0].id, "string");
  assertEquals(inserted[0].action, "BACKUP_EXPORTED");
});
