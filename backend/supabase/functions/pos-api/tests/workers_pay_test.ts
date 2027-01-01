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
  entries.push({
    id: "load",
    kind: "BULK_LOAD",
    source_id: "t1",
    amount_minor_units: 50,
    customer_id: "shop",
    created_at: "2026-01-02",
  });
  // Recorded when the faktur was finished: its source is the faktur line.
  entries.push({
    id: "wp:faktur:fl1:0",
    kind: "BULK_LOAD",
    source_id: "fl1",
    amount_minor_units: 50,
    customer_id: "shop",
    created_at: "2026-01-02",
  });
  const lines = entries.map((e, i) => ({
    id: `l${i}`,
    purchase_id: e.source_id,
    customer_id: "shop",
  }));
  const tables: Record<string, any[]> = {
    workers_pay_entries: entries,
    direct_purchase_lines: lines,
    purchase_revisions: [],
    bulk_order_takes: [{
      id: "t1",
      customer_id: "shop",
      bulk_order_lines: { product_name_snapshot: "sugar" },
      bulk_orders: { order_no: 1, pos_customer_id: "c1" },
    }],
    bulk_order_lines: [{
      id: "fl1",
      customer_id: "shop",
      product_name_snapshot: "flour",
      cancelled_milliunits: 0,
      bulk_orders: { order_no: 2, pos_customer_id: "c1" },
    }],
    pos_customers: [
      { id: "c1", name: "Other shop", customer_id: "other" },
      { id: "c1", name: "Aymen", customer_id: "shop" },
    ],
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
    result.balance !== 120100 || result.entries.length !== 1202 ||
    result.purchase_lines.length !== 1200 ||
    result.takes[0].buyer_id !== "c1" ||
    result.takes[0].buyer_name !== "Aymen" ||
    result.takes[1].id !== "fl1" || result.takes[1].order_no !== 2 ||
    result.takes[1].product_name_snapshot !== "flour" ||
    result.takes[1].cancelled_milliunits !== 0 ||
    result.takes[1].buyer_name !== "Aymen"
  ) throw Error("Incomplete ledger");
});
