import type { Ctx } from "../../shared/types.ts";
import {
  allRows,
  audit,
  json,
  pageLimit,
  rpcFailure,
  str,
  strip,
} from "../../shared/helpers.ts";
import { logChange, rowOf } from "../../shared/audit_changes.ts";

// POS customer directory. Loan history remains in the sales and repayment tables.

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

export async function listCreditCustomers(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const all = await allRows(() =>
    db.from("pos_customers").select("*")
      .eq("customer_id", ctx.customerId)
      .is("deleted_at", null)
      .order("name", { ascending: true, nullsFirst: false })
  );
  const data = all.slice(0, pageLimit(body, all.length));
  return json({ ok: true, customers: strip(data).map(customerMap) });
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
  // Berari has a fixed name and never carries a phone number.
  if (
    (id === "walk-in" && name !== "Berari") ||
    (id === "giveaway" && name !== "Home/Giveaway")
  ) {
    return json({
      ok: false,
      error: id === "walk-in"
        ? "Berari cannot be renamed."
        : "Home/Giveaway cannot be renamed.",
    }, 400);
  }
  const phone = id === "walk-in" || id === "giveaway"
    ? null
    : str(c.phone) || null;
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
  const before = await rowOf(db, ctx, "pos_customers", id);
  const { error } = await db.from("pos_customers").upsert(values, {
    onConflict: "customer_id,id",
  });
  if (error) throw new Error(error.message);
  const after = await rowOf(db, ctx, "pos_customers", id);
  await logChange(db, ctx, "pos_log_customer", before, after);
  return json({ ok: true, id, ...(warning ? { warning } : {}) });
}

export async function deleteCreditCustomer(
  db: any,
  ctx: Ctx,
  body: any,
): Promise<Response> {
  const id = str(body.id);
  if (!id) return json({ ok: false, error: "id is required." }, 400);
  if (id === "walk-in" || id === "giveaway") {
    return json({
      ok: false,
      error: id === "walk-in"
        ? "Berari cannot be removed."
        : "Home/Giveaway cannot be removed.",
    }, 400);
  }
  const { data: open, error: openError } = await db.from("bulk_orders")
    .select("id").eq("customer_id", ctx.customerId).eq("pos_customer_id", id)
    .is("archived_at", null).is("cancelled_at", null).limit(1);
  if (openError) throw new Error(openError.message);
  if (open?.length) {
    return json(
      { ok: false, error: "This customer still has an open faktur." },
      409,
    );
  }
  const before = await rowOf(db, ctx, "pos_customers", id);
  const { error } = await db.from("pos_customers").update({
    deleted_at: new Date().toISOString(),
    updated_at: new Date().toISOString(),
  }).eq("customer_id", ctx.customerId).eq("id", id);
  if (error) throw new Error(error.message);
  const after = await rowOf(db, ctx, "pos_customers", id);
  await logChange(db, ctx, "pos_log_customer", before, after);
  return json({ ok: true });
}

// LOAN collect-later cancel credits per sale for one customer,
// so the customer page can show each credit sale's true remainder.
