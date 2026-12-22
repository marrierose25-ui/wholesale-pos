import type { Ctx } from "../../shared/types.ts";
import {
  audit,
  json,
  pageLimit,
  rpcFailure,
  str,
  strip,
} from "../../shared/helpers.ts";

// Customer credit / receivables: the POS-side directory of parties who owe
// money on loan sales, plus the append-only repayment ledger. Balances are
// derived server-side by pos_credit_customer_balances — the same
// loan-tender-minus-repayment rule the tills compute locally.

function customerMap(row: any) {
  return {
    id: row.id,
    name: row.name,
    phone: row.phone ?? null,
    notes: row.notes ?? null,
    customer_no: row.customer_no == null ? null : Number(row.customer_no),
    created_at: row.created_at,
    updated_at: row.updated_at ?? null,
    deleted_at: row.deleted_at ?? null,
  };
}

function repaymentMap(row: any) {
  return {
    id: row.id,
    customer_id: row.pos_customer_id,
    cash_minor_units: Number(row.cash_minor_units ?? 0),
    bank_minor_units: Number(row.bank_minor_units ?? 0),
    note: row.note ?? null,
    shift_id: row.shift_id ?? null,
    created_by: row.created_by ?? "",
    created_at: row.created_at,
  };
}

export async function listCreditCustomers(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const { data, error } = await db.from("pos_customers").select("*")
    .eq("customer_id", ctx.customerId)
    .is("deleted_at", null)
    .order("name", { ascending: true, nullsFirst: false })
    .order("id", { ascending: true })
    .limit(pageLimit(body));
  if (error) throw new Error(error.message);
  return json({ ok: true, customers: strip(data).map(customerMap) });
}

export async function listCreditCustomerCredits(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const { data: customers, error: cErr } = await db
    .from("pos_customers").select("*")
    .eq("customer_id", ctx.customerId)
    .is("deleted_at", null)
    .order("name")
    .limit(pageLimit(body));
  if (cErr) throw new Error(cErr.message);

  const { data: balances, error: bErr } = await db.rpc(
    "pos_credit_customer_balances",
    { p_customer: ctx.customerId },
  );
  if (bErr) throw new Error(bErr.message);
  const byId = new Map<string, any>(
    (balances ?? []).map((b: any) => [b.pos_customer_id, b]),
  );

  const credits = (customers ?? []).map((c: any) => {
    const b = byId.get(c.id);
    return {
      customer: customerMap(c),
      debt_minor_units: Number(b?.debt_minor_units ?? 0),
      repaid_minor_units: Number(b?.repaid_minor_units ?? 0),
      outstanding_minor_units: Number(b?.outstanding_minor_units ?? 0),
    };
  });
  credits.sort((a: any, b: any) =>
    b.outstanding_minor_units - a.outstanding_minor_units
  );
  return json({ ok: true, credits });
}

export async function creditCustomerBalance(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const customerId = str(body.customer_id);
  if (!customerId) {
    return json({ ok: false, error: "customer_id is required." }, 400);
  }
  const { data, error } = await db.rpc("pos_credit_customer_balances", {
    p_customer: ctx.customerId,
  });
  if (error) throw new Error(error.message);
  const row = (data ?? []).find((b: any) => b.pos_customer_id === customerId);
  return json({
    ok: true,
    debt_minor_units: Number(row?.debt_minor_units ?? 0),
    repaid_minor_units: Number(row?.repaid_minor_units ?? 0),
    outstanding_minor_units: Number(row?.outstanding_minor_units ?? 0),
  });
}

export async function saveCreditCustomer(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const c = body.customer ?? {};
  const id = str(c.id) || crypto.randomUUID();
  const name = str(c.name);
  if (!name) {
    return json({ ok: false, error: "A customer name is required." }, 400);
  }
  // Round 5 B1: Berari has a fixed name and never carries a phone number.
  if (id === "walk-in" && name !== "Berari") {
    return json({ ok: false, error: "Berari cannot be renamed." }, 400);
  }
  const phone = id === "walk-in" ? null : str(c.phone) || null;
  let warning: string | null = null;
  if (phone) {
    const { data: duplicate, error: dupErr } = await db.from("pos_customers")
      .select("customer_no, name").eq("customer_id", ctx.customerId)
      .is("deleted_at", null).eq("phone", phone).neq("id", id)
      .limit(1).maybeSingle();
    if (dupErr) throw new Error(dupErr.message);
    if (duplicate) {
      const no = duplicate.customer_no == null
        ? "New"
        : `C-${String(duplicate.customer_no).padStart(4, "0")}`;
      warning = `Phone already belongs to customer ${no} (${duplicate.name}).`;
    }
  }
  const now = new Date().toISOString();
  const values = {
    id,
    customer_id: ctx.customerId,
    name,
    phone,
    notes: str(c.notes) || null,
    updated_at: now,
    // Deleting goes through delete_credit_customer (owner-only, refuses a
    // balance). A client-sent deleted_at is ignored here, and omitting the
    // column keeps an existing row's value on upsert.
  };
  const { error } = await db.from("pos_customers").upsert(values, {
    onConflict: "customer_id,id",
  });
  if (error) throw new Error(error.message);
  return json({ ok: true, id, ...(warning ? { warning } : {}) });
}

export async function deleteCreditCustomer(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const id = str(body.id);
  if (!id) return json({ ok: false, error: "id is required." }, 400);
  if (id === "walk-in") {
    return json({ ok: false, error: "Berari cannot be removed." }, 400);
  }
  // CR-04: deleting a debtor would hide the person who owes the shop money
  // while the debt stays on the books. The balance comes from the same RPC
  // the receivables list uses, so the directory and this check cannot drift.
  const { data: balances, error: bErr } = await db.rpc(
    "pos_credit_customer_balances",
    { p_customer: ctx.customerId },
  );
  if (bErr) throw new Error(bErr.message);
  const row = (balances ?? []).find((b: any) => b.pos_customer_id === id);
  const outstanding = Number(row?.outstanding_minor_units ?? 0);
  if (outstanding !== 0) {
    return json({
      ok: false,
      error: "This customer still owes money. Settle the balance first.",
    }, 409);
  }
  // Round 5 C10 (M5): faktur debt lives only in Faktur, so an unpaid faktur
  // also blocks deleting the customer.
  const { data: orderData, error: oErr } = await db.rpc(
    "pos_list_bulk_orders",
    { p_customer: ctx.customerId, p_status: null, p_search: null },
  );
  if (oErr) throw new Error(oErr.message);
  const orders: any[] =
    (typeof orderData === "string" ? JSON.parse(orderData) : (orderData ?? {}))
      .orders ?? [];
  const scale = (qty: number, price: number) =>
    Math.floor((qty * price + 500) / 1000);
  for (const o of orders) {
    if (
      o.status !== "OPEN" || o.cancelled_at != null ||
      String(o.customer_id ?? "") !== id
    ) continue;
    const lines: any[] = Array.isArray(o.lines) ? o.lines : [];
    const payments: any[] = Array.isArray(o.payments) ? o.payments : [];
    var itemsTotal = 0;
    var workersTotal = 0;
    var itemsPaid = 0;
    var workersPaid = 0;
    for (const l of lines) {
      if (l.deleted_at != null) continue;
      const qty = Number(l.quantity_milliunits ?? 0) -
        Number(l.cancelled_milliunits ?? 0);
      itemsTotal += scale(qty, Number(l.unit_price_minor_units ?? 0));
      workersTotal += scale(qty, Number(l.workers_price_minor_units ?? 0));
    }
    for (const p of payments) {
      const sign = p.kind === "PAYMENT" ? 1 : -1;
      itemsPaid += sign * Number(p.items_part_minor_units ?? 0);
      workersPaid += sign * Number(p.workers_part_minor_units ?? 0);
    }
    const balance = (itemsTotal - itemsPaid) + (workersTotal - workersPaid);
    if (balance > 0) {
      return json({
        ok: false,
        error: "This customer still owes on faktur. Settle it first.",
      }, 409);
    }
  }
  const { error } = await db.from("pos_customers").update({
    deleted_at: new Date().toISOString(),
    updated_at: new Date().toISOString(),
  }).eq("customer_id", ctx.customerId).eq("id", id);
  if (error) throw new Error(error.message);
  return json({ ok: true });
}

// Round 5 A6: LOAN collect-later cancel credits per sale for one customer,
// so the customer page can show each credit sale's true remainder.
export async function loanCancelCredits(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const customerId = str(body.customer_id);
  if (!customerId) {
    return json({ ok: false, error: "customer_id is required." }, 400);
  }
  const { data, error } = await db.from("sale_pickups")
    .select("sale_id, refund_minor_units, sales!inner(credit_customer_id)")
    .eq("customer_id", ctx.customerId)
    .eq("kind", "CANCEL")
    .eq("refund_method", "LOAN")
    .eq("sales.credit_customer_id", customerId);
  if (error) throw new Error(error.message);
  const credits: Record<string, number> = {};
  for (const row of data ?? []) {
    const saleId = str(row.sale_id);
    if (!saleId) continue;
    credits[saleId] = (credits[saleId] ?? 0) +
      Number(row.refund_minor_units ?? 0);
  }
  return json({ ok: true, credits });
}

export async function listCreditRepayments(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  let q = db.from("credit_repayments").select("*")
    .eq("customer_id", ctx.customerId)
    .order("created_at", { ascending: false })
    .limit(pageLimit(body));
  const customerId = str(body.customer_id);
  if (customerId) q = q.eq("pos_customer_id", customerId);
  const { data, error } = await q;
  if (error) throw new Error(error.message);
  return json({ ok: true, repayments: strip(data).map(repaymentMap) });
}

export async function recordCreditRepayment(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const r = body.repayment ?? {};
  const { data, error } = await db.rpc("pos_record_credit_repayment", {
    p_customer: ctx.customerId,
    p_repayment: {
      id: str(r.id) || crypto.randomUUID(),
      customer_id: str(r.customer_id),
      cash_minor_units: Number(r.cash_minor_units ?? 0),
      bank_minor_units: Number(r.bank_minor_units ?? 0),
      note: str(r.note) || null,
      shift_id: str(r.shift_id) || null,
      created_by: ctx.userId,
      created_at: str(r.created_at) || new Date().toISOString(),
    },
  });
  if (error) return rpcFailure(error.message);
  const res = typeof data === "string" ? JSON.parse(data) : (data ?? {});
  if (res.duplicate !== true) {
    await audit(
      db,
      ctx.customerId,
      ctx.userId,
      "CREDIT_REPAYMENT",
      `Customer: ${str(r.customer_id)}, Amount: ${
        Number(r.cash_minor_units ?? 0) + Number(r.bank_minor_units ?? 0)
      }`,
    );
  }
  return json({ ok: true, repayment: res.repayment ?? null });
}
