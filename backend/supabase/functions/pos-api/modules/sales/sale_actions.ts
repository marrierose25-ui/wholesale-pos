import type { Ctx } from "../../shared/types.ts";
import {
  audit,
  demoUserIds,
  excludeDemoRows,
  hydrateItems,
  json,
  MAX_PAGE,
  pageLimit,
  pendingSaleIds,
  rpcFailure,
  str,
  strip,
  usernamesById,
} from "../../shared/helpers.ts";

import {
  createAutoPicklistForSale,
  fitPicklistsToSale,
} from "./auto_picklist.ts";

export { shopDay } from "../../shared/helpers.ts";

export async function editSale(db: any, ctx: Ctx, body: any) {
  // The core recomputes every figure from lines + payments and never trusts
  // client totals, so the envelope only carries what the edit means: the
  // sale, the revision it was opened at, and the new lines and payments.
  const payments = Array.isArray(body?.payments) ? body.payments : [
    {
      method: "CASH",
      amount_minor_units: Number(body?.payments?.cash ?? 0),
    },
    {
      method: "BANK",
      amount_minor_units: Number(body?.payments?.bank ?? 0),
    },
    {
      method: "LOAN",
      amount_minor_units: Number(body?.payments?.loan ?? 0),
    },
  ];
  const payload = {
    sale_id: String(body?.sale_id ?? ""),
    expected_revision: Number(body?.expected_revision ?? 0),
    kind: String(body?.kind ?? "ITEMS"),
    note: body?.note ?? null,
    lines: Array.isArray(body?.lines) ? body.lines : [],
    payments,
    actor: ctx.userId,
    live: true,
  };
  const { error } = await db.rpc("pos_sale_edit_apply_core", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_payload: payload,
  });
  if (error) return rpcFailure(error.message);
  await fitPicklistsToSale(db, ctx, payload.sale_id);
  return json({ ok: true });
}

export async function insertSale(db: any, ctx: Ctx, body: any) {
  const sale = body.sale ?? {};
  const items = Array.isArray(body.items) ? body.items : [];
  if (items.length === 0) {
    return json({ ok: false, error: "Incomplete sale." }, 400);
  }
  const receipt = str(sale.receipt_number);
  if (!receipt) {
    return json({ ok: false, error: "Sale requires a receipt number." }, 400);
  }
  const payment = str(sale.payment_method).toUpperCase();
  if (!["CASH", "BANK", "LOAN", "MIXED"].includes(payment)) {
    return json({ ok: false, error: "Invalid payment method." }, 400);
  }
  // Mixed-payment tenders: [{id, sale_id, method, amount_minor_units,
  // created_at}]. The RPC validates them against the recomputed total; the
  // API only checks the envelope shape so a malformed body fails fast.
  const payments = Array.isArray(body.payments) ? body.payments : null;
  if (payments !== null) {
    for (const p of payments) {
      if (
        p == null || typeof p !== "object" ||
        !["CASH", "BANK", "LOAN"].includes(str(p.method).toUpperCase()) ||
        !Number.isFinite(Number(p.amount_minor_units)) ||
        Number(p.amount_minor_units) <= 0
      ) {
        return json({ ok: false, error: "Invalid payment allocation." }, 400);
      }
    }
  }
  // F1 collect-later checkout. The RPC recomputes and validates every line;
  // the API only checks the envelope shape, as it does for payments.
  const collectLater = sale.collect_later === true || sale.collect_later === 1;
  if (sale.customer_id === "giveaway") {
    if (
      collectLater || Number(sale.total_minor_units ?? 0) !== 0 ||
      Number(sale.amount_paid_minor_units ?? 0) !== 0 ||
      (payments?.length ?? 0) > 0 ||
      items.some((i: any) =>
        Number(
          i.unit_price_minor_units ??
            i.unit_price_snapshot_minor_units ?? 0,
        ) !== 0
      ) ||
      !str(items[0]?.notes).trim()
    ) {
      return json({
        ok: false,
        error:
          "Home/Giveaway needs zero prices, no payment or ቀሪ እቃ, and a reason.",
      }, 400);
    }
  } else if (
    items.some((i: any) =>
      Number(
        i.unit_price_minor_units ?? i.unit_price_snapshot_minor_units ?? 0,
      ) === 0
    )
  ) {
    return json({
      ok: false,
      error: "Only Home/Giveaway can have a zero price.",
    }, 400);
  }
  const initialPickups = collectLater && Array.isArray(body.initial_pickups)
    ? body.initial_pickups
    : [];
  for (const pickup of initialPickups) {
    if (
      pickup == null || typeof pickup !== "object" ||
      !str(pickup.sale_item_id) ||
      !Number.isFinite(Number(pickup.quantity_milliunits)) ||
      Number(pickup.quantity_milliunits) <= 0
    ) {
      return json({ ok: false, error: "Invalid initial ቀሪ እቃ quantity." }, 400);
    }
  }
  // Round 5 B1: Berari (walk-in) pays in full; never on credit.
  const customerId = sale.customer_id == null ? "" : str(sale.customer_id);
  let loanMinor = 0;
  if (payments !== null && payments.length > 0) {
    for (const p of payments) {
      if (str(p.method).toUpperCase() === "LOAN") {
        loanMinor += Number(p.amount_minor_units ?? 0);
      }
    }
  } else if (payment === "LOAN") {
    loanMinor = Number(sale.total_minor_units ?? 0);
  }
  if (
    loanMinor > 0 && (customerId === "walk-in" || customerId === "giveaway")
  ) {
    return json({
      ok: false,
      error:
        "Berari pays in full. Pick a saved customer to leave money on loan.",
    }, 400);
  }
  const { data, error } = await db.rpc("pos_create_sale", {
    p_customer: ctx.customerId,
    p_cashier: ctx.userId,
    p_device: str(sale.device_id) || ctx.deviceId || "",
    p_shift_id: str(sale.shift_id),
    p_receipt: receipt,
    p_items: items,
    p_payment: payment,
    p_discount: Number(sale.discount_minor_units ?? 0),
    p_amount_paid: Number(sale.amount_paid_minor_units ?? 0),
    p_customer_name: sale.customer_name == null
      ? null
      : str(sale.customer_name) || null,
    p_sale_id: str(sale.id) || null,
    p_payments: payments,
    p_credit_customer_id: sale.customer_id == null
      ? null
      : str(sale.customer_id) || null,
    p_collect_later: collectLater,
    p_initial_pickups: collectLater ? initialPickups : null,
  });
  if (error) return rpcFailure(error.message);
  const res = typeof data === "string" ? JSON.parse(data) : (data ?? {});
  // The sale is committed (even a preserved CONFLICT one), so the warehouse
  // gets its pick list the same way a native till makes one.
  await createAutoPicklistForSale(db, ctx, str(res.id));
  const inventoryStatus = String(res.inventory_status ?? "MANUAL");
  if (
    inventoryStatus === "CONFLICT" || inventoryStatus === "UNRECONCILED"
  ) {
    return json({
      ok: false,
      error: inventoryStatus === "CONFLICT"
        ? "The sale was preserved, but its inventory deduction is conflicted."
        : "The sale was preserved, but its inventory synchronization is incomplete.",
      id: res.id,
      inventory_status: inventoryStatus,
      conflict_ids: res.conflict_ids ?? [],
    }, 409);
  }
  return json({
    ok: true,
    id: res.id,
    receipt_number: res.receipt_number,
    subtotal_minor_units: res.subtotal_minor_units,
    total_minor_units: res.total_minor_units,
    amount_paid_minor_units: res.amount_paid_minor_units,
    change_minor_units: res.change_minor_units,
    duplicate: res.duplicate === true,
    inventory_status: inventoryStatus,
    conflict_ids: res.conflict_ids ?? [],
  });
}

/**
 * WEB-01: after a timed-out insert_sale the till cannot tell whether the
 * server committed. It asks once by the sale id it sent; the answer says only
 * whether that sale exists (id, receipt, status), so a till with just the
 * `pos` tick learns nothing beyond the sale it just tried to record.
 */
export async function getSale(db: any, ctx: Ctx, body: any) {
  const saleId = str(body.sale_id);
  if (!saleId) {
    return json({ ok: false, error: "Sale id required." }, 400);
  }
  const { data, error } = await db.from("sales")
    .select("id, receipt_number, status")
    .eq("customer_id", ctx.customerId)
    .eq("id", saleId)
    .limit(1);
  if (error) return rpcFailure(error.message);
  const row = Array.isArray(data) ? data[0] : null;
  if (!row) return json({ ok: true, found: false });
  const { data: refundRows, error: refundError } = await db.from("sale_pickups")
    .select("refund_method, refund_minor_units")
    .eq("customer_id", ctx.customerId).eq("sale_id", saleId).eq(
      "kind",
      "CANCEL",
    );
  if (refundError) return rpcFailure(refundError.message);
  const pickup_refunds: Record<string, number> = {};
  for (const refund of refundRows ?? []) {
    pickup_refunds[refund.refund_method ?? "CASH"] =
      (pickup_refunds[refund.refund_method ?? "CASH"] ?? 0) +
      Number(refund.refund_minor_units ?? 0);
  }
  return json({
    ok: true,
    found: true,
    id: row.id,
    receipt_number: row.receipt_number,
    status: row.status,
    pickup_refunds,
  });
}

/**
 * R3: the immutable edit history of one sale for the Changes tab. Only the
 * owner or the sale's own cashier may read it; the tenant always comes from
 * the JWT. `edited_by_name` mirrors the local query's join on users.username.
 */
export async function getSaleRevisions(db: any, ctx: Ctx, body: any) {
  const saleId = str(body.sale_id);
  if (!saleId) return json({ ok: false, error: "Sale id required." }, 400);
  const { data: saleRows, error: saleErr } = await db.from("sales")
    .select("id, cashier_id")
    .eq("customer_id", ctx.customerId)
    .eq("id", saleId)
    .limit(1);
  if (saleErr) return rpcFailure(saleErr.message);
  const sale = Array.isArray(saleRows) ? saleRows[0] : null;
  if (!sale) return json({ ok: false, error: "Sale not found." }, 404);
  if (ctx.role !== "OWNER" && sale.cashier_id !== ctx.userId) {
    return json({ ok: false, error: "Owner access required." }, 403);
  }
  const { data, error } = await db.from("sale_revisions")
    .select("*")
    .eq("customer_id", ctx.customerId)
    .eq("sale_id", saleId)
    .order("revision_no", { ascending: true });
  if (error) return rpcFailure(error.message);
  const rows = strip(data);
  const names = await usernamesById(db, ctx, rows.map((r: any) => r.edited_by));
  const revisions = rows.map((r: any) => ({
    ...r,
    edited_by_name: names[r.edited_by] ?? null,
  }));
  return json({ ok: true, revisions });
}

export async function searchSales(db: any, ctx: Ctx, body: any) {
  let q = db.from("sales").select("*")
    .eq("customer_id", ctx.customerId).order("created_at", {
      ascending: false,
    });
  if (body.status && body.status !== "ALL") q = q.eq("status", body.status);
  // Exact-id lookup for the sync reconciler's authoritative-state checks
  // (Stage 4.1.1): tenant-scoped like every other read here.
  const saleId = str(body.sale_id);
  if (saleId) q = q.eq("id", saleId);
  if (body.period_start) q = q.gte("created_at", body.period_start);
  if (body.period_end) q = q.lt("created_at", body.period_end);
  const query = str(body.search_query);
  let matchedIdsHitCap = false;
  if (query) {
    const esc = query.replace(/[%_,()]/g, " ");
    const { data: itemRows, error: itemErr } = await db.from("sale_items")
      .select("sale_id")
      .eq("customer_id", ctx.customerId)
      .or(
        `product_name_snapshot.ilike.%${esc}%,quantity_text.ilike.%${esc}%,notes.ilike.%${esc}%`,
      )
      .limit(1000);
    if (itemErr) throw new Error(itemErr.message);
    const { data: userRows, error: userErr } = await db.from("pos_users")
      .select("id")
      .eq("customer_id", ctx.customerId).ilike("username", `%${esc}%`)
      .limit(1000);
    if (userErr) throw new Error(userErr.message);
    const userIds = strip(userRows).map((r: any) => r.id);
    let cashierSaleIds: string[] = [];
    if (userIds.length) {
      const { data: cs, error: csErr } = await db.from("sales").select("id")
        .eq("customer_id", ctx.customerId).in("cashier_id", userIds);
      if (csErr) throw new Error(csErr.message);
      cashierSaleIds = strip(cs).map((r: any) => r.id);
    }
    const matchedIds = Array.from(
      new Set<string>([
        ...strip(itemRows).map((r: any) => r.sale_id),
        ...cashierSaleIds,
      ]),
    );
    const orParts = [
      `customer_name.ilike.%${esc}%`,
      `void_reason.ilike.%${esc}%`,
    ];
    if (matchedIds.length) {
      const CAPPED = matchedIds.slice(0, 200);
      orParts.push(`id.in.(${CAPPED.map((id) => `"${id}"`).join(",")})`);
    }
    q = q.or(orParts.join(","));
    matchedIdsHitCap = (itemRows?.length ?? 0) >= 1000 ||
      (userRows?.length ?? 0) >= 1000;
  }
  q = excludeDemoRows(q, await demoUserIds(db, ctx), "cashier_id");
  const limit = pageLimit(body);
  q = q.limit(limit);
  const { data, error } = await q;
  if (error) throw new Error(error.message);
  const sales = strip(data);
  await hydrateItems(db, ctx, sales);
  const names = await usernamesById(
    db,
    ctx,
    sales.map((s: any) => s.cashier_id),
  );
  for (let start = 0; start < sales.length; start += 100) {
    const batch = sales.slice(start, start + 100);
    let offset = 0;
    while (true) {
      const { data: refunds, error: refundError } = await db.from(
        "sale_pickups",
      )
        .select("sale_id, refund_method, refund_minor_units, id")
        .eq("customer_id", ctx.customerId).eq("kind", "CANCEL")
        .in("sale_id", batch.map((sale: any) => sale.id))
        .order("id", { ascending: true }).range(offset, offset + 999);
      if (refundError) throw new Error(refundError.message);
      for (const refund of refunds ?? []) {
        const sale = batch.find((candidate: any) =>
          candidate.id === refund.sale_id
        );
        if (!sale) continue;
        const method = refund.refund_method ?? "CASH";
        const values = sale.pickup_refunds ?? (sale.pickup_refunds = {});
        values[method] = (values[method] ?? 0) +
          Number(refund.refund_minor_units ?? 0);
      }
      if ((refunds?.length ?? 0) < 1000) break;
      offset += 1000;
    }
  }
  const pending = await pendingSaleIds(db, ctx, sales.map((s: any) => s.id));
  for (const s of sales) {
    s.cashier_name = names[s.cashier_id] ?? null;
    s.has_pending_void_request = pending.has(s.id);
  }
  return json({
    ok: true,
    sales,
    truncated: sales.length >= limit || matchedIdsHitCap,
  });
}

// Owner decision 2026-12-13 (migration 20270109): voiding a credit sale the
// customer already partly repaid refunds the excess. The server refunds only
// after the caller confirmed: without `refund_confirmed: true` it answers 409
// REFUND_REQUIRED with the amount, so the UI can ask the owner first.
async function refundNeedsConfirmation(
  db: any,
  ctx: Ctx,
  saleId: string,
  body: any,
): Promise<Response | null> {
  if (body?.refund_confirmed === true) return null;
  const { data, error } = await db.rpc("pos_void_refund_amount", {
    p_customer: ctx.customerId,
    p_sale_id: saleId,
  });
  if (error) throw new Error(error.message);
  const amount = Number(data ?? 0);
  if (!Number.isFinite(amount) || amount <= 0) return null;
  return json({
    ok: false,
    code: "REFUND_REQUIRED",
    refund_minor_units: amount,
    error:
      "The customer already repaid part of this sale. Confirm the refund to void it.",
  }, 409);
}

export async function voidSale(db: any, ctx: Ctx, body: any) {
  const reason = str(body.reason);
  if (!reason || reason.length > 240) {
    return json({ ok: false, error: "Void reason required." }, 400);
  }
  const saleId = String(body.sale_id ?? "");
  if (!saleId) return json({ ok: false, error: "Sale not found." }, 404);
  const needsRefund = await refundNeedsConfirmation(db, ctx, saleId, body);
  if (needsRefund) return needsRefund;
  const { error } = await db.rpc("pos_void_sale", {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_sale_id: saleId,
    p_reason: reason,
  });
  if (error) return rpcFailure(error.message);
  return json({ ok: true });
}

export async function requestVoid(db: any, ctx: Ctx, body: any) {
  const reason = str(body.reason);
  if (!reason || reason.length > 240) {
    return json({ ok: false, error: "Void reason required." }, 400);
  }
  const { data: sale, error: saleErr } = await db.from("sales").select("status")
    .eq("customer_id", ctx.customerId).eq("id", String(body.sale_id ?? ""))
    .maybeSingle();
  if (saleErr) throw new Error(saleErr.message);
  if (!sale || sale.status !== "COMPLETED") {
    return json({ ok: false, error: "Sale not voidable." }, 400);
  }
  const { data: existingReq } = await db.from("void_requests").select("id")
    .eq("customer_id", ctx.customerId).eq("sale_id", String(body.sale_id ?? ""))
    .eq("status", "PENDING").maybeSingle();
  if (existingReq) {
    return json({
      ok: false,
      error: "A void request is already pending for this sale.",
    }, 409);
  }
  // The id a till without a connection would give the same question.
  const { data: asked, error: askedErr } = await db.from("void_requests")
    .select("id").eq("customer_id", ctx.customerId)
    .eq("sale_id", String(body.sale_id ?? ""));
  if (askedErr) throw new Error(askedErr.message);
  const id = `vr:${body.sale_id}:${(asked ?? []).length}`;
  const ins = await db.from("void_requests").insert({
    id,
    customer_id: ctx.customerId,
    sale_id: body.sale_id,
    requested_by: ctx.userId,
    reason,
    status: "PENDING",
    created_at: new Date().toISOString(),
  });
  if (ins.error) throw new Error(ins.error.message);
  await audit(
    db,
    ctx.customerId,
    ctx.userId,
    "VOID_REQUESTED",
    `Void requested for ${body.sale_id}.`,
  );
  return json({ ok: true, id });
}

export async function listVoidRequests(db: any, ctx: Ctx, body: any) {
  const limit = pageLimit(body, MAX_PAGE);
  // Stage 4.1.1: the sync reconciler verifies authoritative decisions, so a
  // decided request must be readable too. Defaults to PENDING — the approval
  // queue contract is unchanged for existing callers.
  const status = str(body.status).toUpperCase() || "PENDING";
  let q = db.from("void_requests").select("*")
    .eq("customer_id", ctx.customerId).eq("status", status)
    .order("created_at", { ascending: false });
  // Stage 4.1.2: exact-id lookup for reconciliation verdicts. Bypasses the
  // page limit because it is a single-row probe, not a list — and it is
  // still tenant-scoped by the customer_id filter above, so a request id can
  // never select another shop's row.
  const requestId = str(body.request_id);
  if (requestId) q = q.eq("id", requestId).limit(1);
  q = excludeDemoRows(q, await demoUserIds(db, ctx), "requested_by");
  const { data, error } = await q.limit(limit);
  if (error) throw new Error(error.message);
  const reqs = strip(data);
  const names = await usernamesById(
    db,
    ctx,
    reqs.map((r: any) => r.requested_by),
  );
  for (const r of reqs) r.requester_name = names[r.requested_by] ?? null;
  const saleIds = [...new Set(reqs.map((r: any) => r.sale_id))];
  if (saleIds.length) {
    const { data: sales } = await db.from("sales").select("*")
      .eq("customer_id", ctx.customerId).in("id", saleIds);
    const hydrated = strip(sales);
    await hydrateItems(db, ctx, hydrated);
    const cashierNames = await usernamesById(
      db,
      ctx,
      hydrated.map((s: any) => s.cashier_id),
    );
    for (const s of hydrated) {
      s.cashier_name = cashierNames[s.cashier_id] ?? null;
    }
    const byId: Record<string, any> = {};
    for (const s of hydrated) byId[s.id] = s;
    for (const r of reqs) r.sale = byId[r.sale_id] ?? null;
  }
  return json({ ok: true, void_requests: reqs });
}

export async function decideVoid(
  db: any,
  ctx: Ctx,
  body: any,
  decision: string,
) {
  const requestId = String(body.request_id ?? "");
  if (!requestId) return json({ ok: false, error: "Request not found." }, 404);
  if (decision === "APPROVED") {
    const { data: req, error: reqErr } = await db.from("void_requests")
      .select("sale_id").eq("customer_id", ctx.customerId)
      .eq("id", requestId).maybeSingle();
    if (reqErr) throw new Error(reqErr.message);
    if (req?.sale_id) {
      const needsRefund = await refundNeedsConfirmation(
        db,
        ctx,
        String(req.sale_id),
        body,
      );
      if (needsRefund) return needsRefund;
    }
  }
  const fn = decision === "APPROVED" ? "pos_approve_void" : "pos_reject_void";
  const { error } = await db.rpc(fn, {
    p_customer: ctx.customerId,
    p_user: ctx.userId,
    p_request_id: requestId,
  });
  if (error) return rpcFailure(error.message);
  return json({ ok: true });
}
