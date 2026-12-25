import { getWorkersPay } from "../modules/register/workers_pay.ts";

Deno.test("workers pay pages entries and limits source reads to their ids", async () => {
  const entries = Array.from({ length: 1200 }, (_, i) => ({
    id: `e${i}`,
    kind: "PURCHASE",
    source_id: `p${i}`,
    amount_minor_units: 100,
    customer_id: "shop",
    created_at: "2026-01-01",
  }));
  const lines = entries.map((e, i) => ({
    id: `l${i}`,
    purchase_id: e.source_id,
    customer_id: "shop",
  }));
  const tables: Record<string, any[]> = {
    workers_pay_entries: entries,
    direct_purchase_lines: lines,
    purchase_revisions: [],
    bulk_order_takes: [],
  };
  const db = {
    from(table: string) {
      let rows = [...tables[table]];
      const q = {
        select(_s: string) {
          return q;
        },
        eq(k: string, v: string) {
          rows = rows.filter((r) => r[k] === v);
          return q;
        },
        in(k: string, ids: string[]) {
          if (ids.length > 100) throw Error("Too many ids");
          rows = rows.filter((r) => ids.includes(r[k]));
          return q;
        },
        order(_k: string, _o?: unknown) {
          return q;
        },
        range(a: number, b: number) {
          return {
            data: rows.slice(a, Math.min(b + 1, a + 1000)),
            error: null,
          };
        },
      };
      return q;
    },
  };
  const response = await getWorkersPay(db, { customerId: "shop" } as any, {});
  const result = await response.json();
  if (
    result.balance !== 120000 || result.entries.length !== 1200 ||
    result.purchase_lines.length !== 1200
  ) throw Error("Incomplete ledger");
});
