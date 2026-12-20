#!/usr/bin/env python3
"""Assemble 20270121000000_round4.sql (Round 4, schema v51 server side).

Every verbatim copy is taken from an older migration by ORIGINAL line number
(the numbers quoted in docs/tasks/ROUND4-SPEC.md), with the Round 4 edits
applied. Hand-written sections live in the literals below. Run:

    python backend/supabase/scripts/round4/assemble_round4.py

and the result is written to backend/supabase/migrations/20270121000000_round4.sql.
"""
import pathlib

ROOT = pathlib.Path(__file__).parent.parent.parent / "migrations"
OUT = ROOT / "20270121000000_round4.sql"


def load(name: str):
    return (ROOT / name).read_text().splitlines()


def chunk(lines, a, b):
    """1-based inclusive line range."""
    return lines[a - 1 : b]


def edit(lines, lineno, new_text):
    """Replace 1-based line `lineno` with `new_text` (a string or a list)."""
    if isinstance(new_text, str):
        lines[lineno - 1] = new_text
    else:
        lines[lineno - 1 : lineno] = list(new_text)
    return lines


def replace_all(lines, old, new):
    text = "\n".join(lines)
    if old not in text:
        raise SystemExit(f"pattern not found:\n{old}")
    return text.replace(old, new).split("\n")


def expect(lines, lineno, needle):
    if needle not in lines[lineno - 1]:
        raise SystemExit(
            f"line {lineno} does not contain {needle!r}:\n{lines[lineno - 1]!r}"
        )


R3 = load("20270120000000_round3.sql")
B18 = load("20270118000000_bulk_orders.sql")
B15 = load("20270115000000_reporting_pnl.sql")
D27 = load("20261227000000_sale_payments.sql")
D30 = load("20261230000000_purchase_unit_factor_and_sale_factor_check.sql")
D01 = load("20261201000000_actor_authorization.sql")
O30 = load("20261030000000_production_baseline.sql")

out = []

# ===========================================================================
# Header
# ===========================================================================
out.append("""-- ROUND 4 DATA (schema v51 server side). One file, every Round 4 server
-- object. Sections in spec order: A7, A10, A11, B2, E2, G1, H1, H2, I1, I2.
--
-- APPLYING 20270121 DELETES ALL MONEY TRACKING DATA ON THE SERVER IT RUNS ON.
-- (E2 removes the finance feature completely: tables, functions, sync
-- entities, permissions and audit rows.)
--
-- Sources (original line numbers per docs/tasks/ROUND4-SPEC.md):
--   20270117000000_review_fixes.sql        pos_toggle_picklist_pickup_item -> A7
--   20270115000000_reporting_pnl.sql       profit functions               -> A10
--   20261227000000_sale_payments.sql       sales totals / revenue trend   -> A11
--   20270118000000_bulk_orders.sql         credit balances, take core,    ->
--                                          release                        -> B2/H1/I2
--   20270120000000_round3.sql              sync apply base, register      ->
--                                          family, save_core              -> E2/H2/I2
--   20261201000000_actor_authorization.sql pos_add_cash_movement          -> E2 3b
--   20261030000000_production_baseline.sql demo ledger functions          -> E2 3c
--   20261230000000_purchase_unit_factor..  pos_apply_direct_purchase      -> H1
""")

# ===========================================================================
# A7 — pos_take_picklist_pickup_item
# ===========================================================================
out.append("""
-- ===========================================================================
-- A7: the warehouse "Give" screen sends the absolute taken quantity instead
-- of a boolean toggle. The pickup delta follows the same part() rule as the
-- native client (full pickup when taken >= requested, proportional
-- otherwise). pos_toggle_picklist_pickup_item stays in the database but
-- nothing calls it anymore.
-- ===========================================================================
CREATE OR REPLACE FUNCTION public.pos_take_picklist_pickup_item(
  p_customer    uuid,
  p_user        text,
  p_picklist_id text,
  p_item_id     text,
  p_new_taken   integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_item      record;
  v_header    record;
  v_si        record;
  v_total     bigint;
  v_requested bigint;
  v_part_new  bigint;
  v_delta     bigint;
  v_ordered   bigint;
  v_used      bigint;
  v_waiting   bigint;
  v_at_wh     bigint;
  v_other     bigint;
  v_status    text;
  v_op        text;
BEGIN
  IF NOT public.pos_user_has_any_feature(
       p_customer, p_user, ARRAY['warehouse', 'warehouse_fill']) THEN
    PERFORM public.pos_require_feature(p_customer, p_user, 'pickups');
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));

  SELECT * INTO v_header FROM public.picklists p
  WHERE p.customer_id = p_customer AND p.id = p_picklist_id
    AND p.deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Picklist not found.';
  END IF;
  SELECT * INTO v_item FROM public.picklist_items pi
  WHERE pi.customer_id = p_customer AND pi.picklist_id = p_picklist_id
    AND pi.id = p_item_id AND pi.deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Item not found.';
  END IF;
  IF v_item.pickup_milliunits IS NULL OR v_item.sale_item_id IS NULL THEN
    IF v_header.status = 'COMPLETED' THEN
      RAISE EXCEPTION 'A completed picklist can no longer be edited.';
    END IF;
    RETURN jsonb_build_object('ok', true, 'handled', false);
  END IF;
  IF v_header.status = 'COMPLETED' THEN
    RAISE EXCEPTION 'A completed picklist can no longer be edited.';
  END IF;

  SELECT * INTO v_si FROM public.sale_items si
  WHERE si.customer_id = p_customer AND si.id = v_item.sale_item_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sale line not found.';
  END IF;

  -- A7 delta rule: the part of the pickup given at taken_qty = p_new_taken
  -- minus the part that was already given at the old taken_qty.
  v_total := v_item.pickup_milliunits;
  v_requested := v_item.requested_qty;
  v_part_new := CASE WHEN p_new_taken >= v_requested THEN v_total
                     ELSE v_total * p_new_taken / v_requested END;
  v_delta := v_part_new
           - CASE WHEN v_item.taken_qty >= v_requested THEN v_total
                  ELSE v_total * v_item.taken_qty / v_requested END;
  IF v_delta < 0 THEN
    RAISE EXCEPTION 'This quantity was already given; record a cancellation in Pickups instead.';
  END IF;
  IF v_delta = 0 THEN
    RETURN jsonb_build_object('ok', true, 'handled', true);
  END IF;

  v_ordered := public.pos_billed_to_smallest(
    v_si.billing_quantity_milliunits, v_si.unit_factor_milliunits);
  SELECT COALESCE(SUM(pk.quantity_milliunits)
                  FILTER (WHERE pk.kind = 'PICKUP'), 0)
       + COALESCE(SUM(pk.quantity_milliunits)
                  FILTER (WHERE pk.kind = 'CANCEL'), 0)
    INTO v_used
  FROM public.sale_pickups pk
  WHERE pk.customer_id = p_customer AND pk.sale_item_id = v_item.sale_item_id;
  v_waiting := GREATEST(v_ordered - v_used, 0);
  v_at_wh := public.pos_pickup_at_warehouse(p_customer, v_item.sale_item_id);
  -- After this update the line still holds (total - part_new) untaken
  -- pickup milliunits at the warehouse; only the delta leaves it.
  v_other := GREATEST(v_at_wh - (v_total - v_part_new), 0);
  IF v_delta > GREATEST(v_waiting - v_other, 0) THEN
    RAISE EXCEPTION 'Pickup exceeds the waiting quantity.';
  END IF;

  IF v_item.pickup_store_id IS NOT NULL
     AND v_si.stock_store_id IS NOT NULL
     AND v_item.pickup_store_id <> v_si.stock_store_id THEN
    -- Post the warehouse -> counter transfer through the shared ledger
    -- helper so balances move only with matching TRANSFER_OUT/TRANSFER_IN
    -- movements.
    -- Unique per call: two takes of the same item with the same delta are
    -- two real transfers. Replays are safe anyway — a repeated p_new_taken
    -- yields delta 0 and returns before reaching this block.
    v_op := 'pickup_to_warehouse:' || v_item.id || ':'
            || gen_random_uuid()::text;
    PERFORM public.pos_apply_stock_operation(
      p_customer, v_op,
      jsonb_build_object(
        'stock_operation', jsonb_build_object(
          'kind', 'TRANSFER', 'status', 'POSTED',
          'store_id', v_item.pickup_store_id,
          'to_store_id', v_si.stock_store_id,
          'notes', 'PICKUP_TO_WAREHOUSE',
          'source_kind', 'PICKUP_TO_WAREHOUSE',
          'source_id', v_item.id,
          'created_by', p_user,
          'created_at', now(), 'posted_at', now()),
        'stock_movements', jsonb_build_array(
          jsonb_build_object(
            'id', v_op || ':0', 'operation_id', v_op,
            'kind', 'TRANSFER_OUT',
            'store_id', v_item.pickup_store_id,
            'product_id', v_si.product_id,
            'quantity_milliunits', v_delta,
            'occurred_at', now(), 'created_at', now()),
          jsonb_build_object(
            'id', v_op || ':1', 'operation_id', v_op,
            'kind', 'TRANSFER_IN',
            'store_id', v_si.stock_store_id,
            'product_id', v_si.product_id,
            'quantity_milliunits', v_delta,
            'occurred_at', now(), 'created_at', now()))),
      p_user);
  END IF;

  INSERT INTO public.sale_pickups
    (customer_id, id, sale_id, sale_item_id, kind, quantity_milliunits,
     refund_minor_units, created_by, created_at, received_at)
  VALUES (
    p_customer, gen_random_uuid()::text, v_si.sale_id,
    v_si.id, 'PICKUP', v_delta, 0, p_user, now(), now());
  UPDATE public.picklist_items
  SET taken_qty = p_new_taken, updated_at = now()
  WHERE customer_id = p_customer AND id = p_item_id;

  SELECT CASE
    WHEN bool_and(taken_qty >= requested_qty) THEN 'COMPLETED'
    WHEN bool_and(taken_qty <= 0) THEN 'PENDING'
    ELSE 'PARTIAL' END
    INTO v_status
  FROM public.picklist_items
  WHERE customer_id = p_customer AND picklist_id = p_picklist_id
    AND deleted_at IS NULL;
  UPDATE public.picklists
  SET status = COALESCE(v_status, 'PENDING'), updated_at = now()
  WHERE customer_id = p_customer AND id = p_picklist_id;

  RETURN jsonb_build_object('ok', true, 'handled', true, 'status', v_status);
END;
$$;

REVOKE ALL ON FUNCTION public.pos_take_picklist_pickup_item(uuid, text, text, text, integer)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_take_picklist_pickup_item(uuid, text, text, text, integer)
  TO "service_role", "postgres";
""")

# ===========================================================================
# A10 — profit reports gain a p_product_id filter.
# ===========================================================================
out.append("""
-- ===========================================================================
-- A10: the item detail screen filters P&L by product. Old signatures are
-- dropped first: Postgres cannot add a parameter in place.
-- ===========================================================================
DROP FUNCTION IF EXISTS public.pos_report_profit_by_day(
  uuid, text, timestamp with time zone, timestamp with time zone);
DROP FUNCTION IF EXISTS public.pos_report_item_profit(
  uuid, text, timestamp with time zone, timestamp with time zone, integer, text);
""")

# profit_by_day: 20270115 lines 361-452, edits at signature and inner calls.
pbd = chunk(B15, 361, 452)
expect(pbd, 5, "p_end      timestamp with time zone")
pbd = edit(pbd, 5, [
    "  p_end      timestamp with time zone,",
    "  p_product_id text DEFAULT NULL",
])
pbd = replace_all(
    pbd,
    "    FROM public.pos_report_sale_revenue_lines(\n           p_customer, p_start, p_end, NULL) r",
    "    FROM public.pos_report_sale_revenue_lines(\n           p_customer, p_start, p_end, NULL, p_product_id) r",
)
pbd = replace_all(
    pbd,
    "    FROM public.pos_report_stock_loss_totals(\n           p_customer, p_start, p_end, NULL) l",
    "    FROM public.pos_report_stock_loss_totals(\n           p_customer, p_start, p_end, NULL, p_product_id) l",
)
out.append("\n".join(pbd))
out.append("""
REVOKE ALL ON FUNCTION public.pos_report_profit_by_day(
  uuid, text, timestamp with time zone, timestamp with time zone, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_report_profit_by_day(
  uuid, text, timestamp with time zone, timestamp with time zone, text)
  TO "service_role", "postgres";
""")

# item_profit: 20270115 lines 467-551.
ipf = chunk(B15, 467, 551)
expect(ipf, 7, "p_sort     text DEFAULT 'revenue'")
ipf = edit(ipf, 7, [
    "  p_sort     text DEFAULT 'revenue',",
    "  p_product_id text DEFAULT NULL",
])
ipf = replace_all(
    ipf,
    "    FROM public.pos_report_sale_revenue_lines(\n           p_customer, p_start, p_end, NULL) r",
    "    FROM public.pos_report_sale_revenue_lines(\n           p_customer, p_start, p_end, NULL, p_product_id) r",
)
out.append("\n".join(ipf))
out.append("""
REVOKE ALL ON FUNCTION public.pos_report_item_profit(
  uuid, text, timestamp with time zone, timestamp with time zone, integer, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_report_item_profit(
  uuid, text, timestamp with time zone, timestamp with time zone, integer, text, text)
  TO "service_role", "postgres";
""")

# ===========================================================================
# A11 — revenue includes credit + checked bulk orders.
# ===========================================================================
out.append("""
-- ===========================================================================
-- A11: revenue counts on the sale day INCLUDING credit, and checked bulk
-- orders in the range are revenue and sales too (items total only; the
-- workers' price is not revenue). Same signatures (CREATE OR REPLACE).
-- ===========================================================================
""")

stot = chunk(D27, 1925, 1980)
stot = replace_all(
    stot,
    """    'revenue', COALESCE(sum(CASE WHEN status = 'COMPLETED' THEN
      COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method IN ('CASH', 'BANK')),
        CASE WHEN payment_method IN ('CASH', 'BANK')
             THEN total_minor_units ELSE 0 END)
      ELSE 0 END), 0),""",
    """    -- A11: the header total is the revenue, whatever tender mix it
    -- carries (credit included).
    'revenue', COALESCE(sum(CASE WHEN status = 'COMPLETED'
      THEN total_minor_units ELSE 0 END), 0),""",
)
stot = replace_all(
    stot,
    "DECLARE res jsonb;",
    "DECLARE res jsonb;\n  v_bulk_revenue bigint := 0;\n  v_bulk_count   bigint := 0;",
)
stot = replace_all(
    stot,
    """  RETURN COALESCE(res, '{}'::jsonb);
END;
$function$;""",
    """  -- A11: checked bulk orders in the range add their items total to the
  -- revenue and one sale per order to the count, exactly like the native
  -- dashboard query. The workers' price is not revenue.
  SELECT (res->>'revenue')::bigint
           + COALESCE(SUM(
               ((l.quantity_milliunits - l.cancelled_milliunits)
                * l.unit_price_minor_units + 500) / 1000), 0),
         (res->>'sales_count')::bigint + COUNT(DISTINCT o.id)
    INTO v_bulk_revenue, v_bulk_count
  FROM public.bulk_orders o
  JOIN public.bulk_order_lines l
    ON l.customer_id = o.customer_id AND l.order_id = o.id
   AND l.deleted_at IS NULL
   AND l.quantity_milliunits > l.cancelled_milliunits
  WHERE o.customer_id = p_customer AND o.checked_at IS NOT NULL
    AND NOT public.pos_is_demo(p_customer, o.created_by)
    AND (p_start IS NULL OR o.checked_at >= p_start)
    AND (p_end IS NULL OR o.checked_at < p_end);
  res := jsonb_set(jsonb_set(res, '{revenue}',
           to_jsonb((res->>'revenue')::bigint + v_bulk_revenue)),
         '{sales_count}',
           to_jsonb((res->>'sales_count')::bigint + v_bulk_count));
  RETURN res;
END;
$function$;""",
)
out.append("\n".join(stot))

trend = chunk(D27, 1982, 2014)
trend = replace_all(
    trend,
    """           COALESCE(sum(
             COALESCE(
               (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
                WHERE sp.customer_id = s.customer_id AND sp.sale_id = s.id
                  AND sp.method IN ('CASH', 'BANK')),
               CASE WHEN s.payment_method IN ('CASH', 'BANK')
                    THEN s.total_minor_units ELSE 0 END)), 0)::bigint AS total
    FROM public.sales s
    WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'
      AND s.payment_method IN ('CASH', 'BANK', 'MIXED')""",
    """           COALESCE(sum(s.total_minor_units), 0)::bigint AS total
    FROM public.sales s
    WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'""",
)
out.append("\n".join(trend))
out.append("""
REVOKE ALL ON FUNCTION public.pos_sales_totals(uuid, timestamp with time zone, timestamp with time zone) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_sales_totals(uuid, timestamp with time zone, timestamp with time zone) TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_revenue_trend(uuid, timestamp with time zone, timestamp with time zone) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_revenue_trend(uuid, timestamp with time zone, timestamp with time zone) TO "service_role", "postgres";
""")

# ===========================================================================
# B2 — credit balances include the workers' price; payments in full.
# ===========================================================================
out.append("""
-- ===========================================================================
-- B2: a checked bulk order's unpaid balance (items + workers' price) is the
-- customer's credit debt, and payments subtract the FULL amount_minor_units
-- instead of the items part. Copy of 20270118 lines 2447-2540.
-- ===========================================================================
""")
b2 = chunk(B18, 2447, 2541)  # 2541 closes the GRANT continuation line
b2 = replace_all(
    b2,
    """  -- F2: a CHECKED bulk order's unpaid items balance is the customer's
  -- debt. The workers' price is never debt.
  bulk AS (
    SELECT o.pos_customer_id,
           SUM(
             COALESCE((SELECT SUM(
               ((l.quantity_milliunits - l.cancelled_milliunits)
                * l.unit_price_minor_units + 500) / 1000)
              FROM public.bulk_order_lines l
              WHERE l.customer_id = o.customer_id AND l.order_id = o.id
                AND l.deleted_at IS NULL), 0)
             - COALESCE((SELECT SUM(
               CASE WHEN bp.kind = 'PAYMENT' THEN bp.items_part_minor_units
                    ELSE -bp.items_part_minor_units END)
              FROM public.bulk_order_payments bp
              WHERE bp.customer_id = o.customer_id AND bp.order_id = o.id), 0)
           ) AS debt""",
    """  -- B2/Round 4: a CHECKED bulk order's unpaid balance (items + workers'
  -- price) is the customer's debt; payments subtract the FULL amount.
  bulk AS (
    SELECT o.pos_customer_id,
           SUM(
             COALESCE((SELECT SUM(
               ((l.quantity_milliunits - l.cancelled_milliunits)
                * l.unit_price_minor_units + 500) / 1000)
              FROM public.bulk_order_lines l
              WHERE l.customer_id = o.customer_id AND l.order_id = o.id
                AND l.deleted_at IS NULL), 0)
             + COALESCE((SELECT SUM(
               ((l.quantity_milliunits - l.cancelled_milliunits)
                * l.workers_price_minor_units + 500) / 1000)
              FROM public.bulk_order_lines l
              WHERE l.customer_id = o.customer_id AND l.order_id = o.id
                AND l.deleted_at IS NULL), 0)
             - COALESCE((SELECT SUM(
               CASE WHEN bp.kind = 'PAYMENT' THEN bp.amount_minor_units
                    ELSE -bp.amount_minor_units END)
              FROM public.bulk_order_payments bp
              WHERE bp.customer_id = o.customer_id AND bp.order_id = o.id), 0)
           ) AS debt""",
)
out.append("\n".join(b2))

# ===========================================================================
# E2 — remove Money tracking completely.
# ===========================================================================
out.append("""
-- ===========================================================================
-- E2. Remove Money tracking (finance) COMPLETELY: app, sync, local database
-- and server — "as if the feature never existed".
-- ===========================================================================
""")

# --- step 2: data -----------------------------------------------------------
out.append("""
-- --- E2 step 2: purge the money-tracking data -------------------------------
DELETE FROM public.sync_mirror
 WHERE entity_type IN ('finance_category', 'finance_entry');
DELETE FROM public.pos_audit_logs WHERE action LIKE 'FINANCE%';
UPDATE public.pos_users
   SET permissions = permissions - 'finance'
 WHERE permissions ? 'finance';
UPDATE public.actor_grants
   SET permissions = permissions - 'finance'
 WHERE permissions ? 'finance';
""")

# --- step 3c: demo ledger functions -----------------------------------------
out.append("""
-- --- E2 step 3c: demo-ledger functions without the finance link -------------
-- Copy of 20261030 lines 1226-1344 / 881-947; the three-line
-- source_finance_entry_id condition is deleted from each.
""")
purge = [ln for i, ln in enumerate(chunk(O30, 1226, 1344), start=1226)
         if not (1286 <= i <= 1289)]
out.append("\n".join(purge))
report = [ln for i, ln in enumerate(chunk(O30, 881, 947), start=881)
          if not (926 <= i <= 929)]
out.append("\n".join(report))

# --- step 3b: cash movement functions ---------------------------------------
out.append("""
-- --- E2 step 3b: cash movements — p_source_finance_entry_id becomes
-- --- p_purpose ('WORKERS_PAY' for workers' pay payouts, H1).
-- ===========================================================================
DROP FUNCTION public.pos_add_cash_movement(uuid, text, text, text, bigint, text, text, text, text);
DROP FUNCTION public.pos_add_cash_movement_unchecked(uuid, text, text, text, bigint, text, text, text, text);
""")
acm = chunk(D01, 448, 470)
acm = replace_all(
    acm,
    """  p_movement_id             text   DEFAULT NULL::text,
  p_source_finance_entry_id text   DEFAULT NULL::text
)""",
    """  p_movement_id             text   DEFAULT NULL::text,
  p_purpose                 text   DEFAULT NULL::text
)""",
)
acm = replace_all(
    acm,
    """    p_customer, p_user, p_shift_id, p_type, p_amount, p_reason, p_photo,
    p_movement_id, p_source_finance_entry_id);""",
    """    p_customer, p_user, p_shift_id, p_type, p_amount, p_reason, p_photo,
    p_movement_id, p_purpose);""",
)
out.append("\n".join(acm))
out.append("\n".join(chunk(D01, 606, 617)))

out.append("""
CREATE OR REPLACE FUNCTION public.pos_add_cash_movement_unchecked (
  p_customer                uuid,
  p_user                    text,
  p_shift_id                text,
  p_type                    text,
  p_amount                  bigint,
  p_reason                  text,
  p_photo                   text,
  p_movement_id             text   DEFAULT NULL::text,
  p_purpose                 text   DEFAULT NULL::text
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
DECLARE
  mv_id    text;
  existing text;
  inserted boolean;
  v_reason text;
BEGIN
  IF public.pos_is_demo(p_customer, p_user) THEN
    RAISE EXCEPTION 'Training-account data stays on the till that made it.';
  END IF;
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'Amount must be positive.';
  END IF;
  IF p_type NOT IN ('WITHDRAWAL', 'DEPOSIT', 'EXPENSE') THEN
    RAISE EXCEPTION 'Invalid movement type.';
  END IF;
  IF p_reason IS NULL OR btrim(p_reason) = '' THEN
    RAISE EXCEPTION 'A reason is required.';
  END IF;
  IF p_photo IS NOT NULL AND length(p_photo) > 5000000 THEN
    RAISE EXCEPTION 'Photo too large (max 5MB).';
  END IF;
  IF p_purpose IS NOT NULL AND p_purpose NOT IN ('WORKERS_PAY') THEN
    RAISE EXCEPTION 'Invalid movement purpose.';
  END IF;

  v_reason := btrim(p_reason);

  -- The same movement, arriving twice (a device retrying a push it never got
  -- an ack for). Answer with the row that exists instead of writing a second.
  IF p_movement_id IS NOT NULL THEN
    SELECT id INTO existing FROM public.cash_movements
    WHERE customer_id = p_customer AND id = p_movement_id;
    IF FOUND THEN
      RETURN jsonb_build_object('id', existing, 'duplicate', true);
    END IF;
  END IF;

  -- Checked after the replays on purpose: a movement re-sent after its shift
  -- closed is still the same money already in the drawer, not a failure.
  PERFORM 1 FROM public.shifts
    WHERE customer_id = p_customer AND id = p_shift_id AND status = 'OPEN'
    FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Movement requires an open shift.';
  END IF;

  mv_id := COALESCE(p_movement_id, gen_random_uuid()::text);
  INSERT INTO public.cash_movements (id, customer_id, shift_id, user_id, type,
    amount_minor_units, reason, photo, created_at, purpose)
  VALUES (mv_id, p_customer, p_shift_id, p_user, p_type, p_amount,
    v_reason, NULLIF(p_photo, ''), now(),
    NULLIF(btrim(COALESCE(p_purpose, '')), ''))
  -- No conflict target: the primary key AND the one-leg replay guards lose
  -- to a concurrent twin here instead of raising.
  ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS inserted = ROW_COUNT;
  IF NOT inserted THEN
    SELECT id INTO existing FROM public.cash_movements
    WHERE customer_id = p_customer AND id = mv_id;
    RETURN jsonb_build_object('id', COALESCE(existing, mv_id), 'duplicate', true);
  END IF;

  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid(), p_customer, p_user, 'CASH_MOVEMENT_ADDED',
    p_type || ' ' || p_amount, now());

  RETURN jsonb_build_object('id', mv_id);
END;
$function$;

REVOKE ALL ON FUNCTION public.pos_add_cash_movement_unchecked(uuid, text, text, text, bigint, text, text, text, text)
  FROM PUBLIC, "anon", "authenticated", "service_role";
""")

# --- step 4: drop the finance + legacy-reversal functions --------------------
out.append("""
-- --- E2 step 4: DROP the finance and legacy-reversal functions --------------
DROP FUNCTION IF EXISTS public.pos_complete_finance(uuid, text, text);
DROP FUNCTION IF EXISTS public.pos_complete_finance_unchecked(uuid, text, text);
DROP FUNCTION IF EXISTS public.pos_delete_finance_category(uuid, text, text);
DROP FUNCTION IF EXISTS public.pos_delete_finance_entry(uuid, text, text);
DROP FUNCTION IF EXISTS public.pos_delete_finance_entry_unchecked(uuid, text, text);
DROP FUNCTION IF EXISTS public.pos_finance_person_totals(uuid, text);
DROP FUNCTION IF EXISTS public.pos_legacy_linked_reversal_candidates(uuid, bigint, text, text);
DROP FUNCTION IF EXISTS public.pos_legacy_linked_reversal_candidates_weak(uuid, bigint, text);
DROP FUNCTION IF EXISTS public.pos_legacy_reversal_candidates(uuid, text, text);
DROP FUNCTION IF EXISTS public.pos_legacy_reversal_entry_candidates(uuid, bigint, text, text);
DROP FUNCTION IF EXISTS public.pos_legacy_reversal_entry_candidates_weak(uuid, bigint, text);
DROP FUNCTION IF EXISTS public.pos_link_legacy_reversal(uuid, text, text, text, text);
DROP FUNCTION IF EXISTS public.pos_mark_movement_unrelated(uuid, text, text, text, text);
DROP FUNCTION IF EXISTS public.pos_revoke_unrelated_verdict(uuid, text, text, text, text);
DROP FUNCTION IF EXISTS public.pos_legacy_actor_ok(text, text, text, text);
""")

# --- step 5: tables / indexes / columns --------------------------------------
out.append("""
-- --- E2 step 5: tables, indexes and columns ---------------------------------
-- No CASCADE: if a DROP fails here, a dependent object was missing from the
-- step 3/4 lists and must be added there (and noted in the report).
DROP TABLE IF EXISTS public.cash_movement_reconciliations;
DROP INDEX IF EXISTS public.cash_movements_one_per_finance_leg;
DROP INDEX IF EXISTS public.cash_movements_one_per_finance_entry;
ALTER TABLE public.cash_movements DROP COLUMN IF EXISTS source_finance_entry_id;
ALTER TABLE public.cash_movements
  ADD COLUMN IF NOT EXISTS purpose text
  CHECK (purpose IS NULL OR purpose IN ('WORKERS_PAY'));
DROP TABLE IF EXISTS public.pos_finance_entries;
DROP TABLE IF EXISTS public.pos_finance_categories;
DROP TABLE IF EXISTS public.finance_entries;
DROP TABLE IF EXISTS public.finance_categories;
""")

# --- step 3a: the sync apply copy --------------------------------------------
sa = chunk(R3, 2341, 4180)
# The quoted range ends at the first line of the NEXT function
# (public.pos_sync_apply, round3 line 4180); drop it and any trailing blanks
# so the copy ends cleanly after the inventory_base grants.
while sa and (sa[-1].strip() == ""
              or sa[-1].startswith("CREATE OR REPLACE FUNCTION public.pos_sync_apply(")):
    sa.pop()

# priority CASE: the finance WHENs become the new Round 4 entities
# (bulk_customer 4, bulk_customer_price 5, purchase_edit 7, workers_pay_entry 11).
expect(sa, 99, "WHEN 'finance_category'  THEN 5")   # orig 2439
sa = edit(sa, 99, "        WHEN 'bulk_customer'    THEN 4")
expect(sa, 112, "WHEN 'finance_entry'     THEN 11")  # orig 2452
sa = edit(sa, 112, [
    "        WHEN 'bulk_customer_price' THEN 5",
    "        WHEN 'purchase_edit'       THEN 7",
    "        WHEN 'workers_pay_entry'   THEN 11",
])

# DELETE refusal: no finance_category exception anymore (orig 2507-2510).
sa = replace_all(
    sa,
    """      IF upper(rec.operation) = 'DELETE'
         AND rec.entity_type <> 'finance_category' THEN
        RAISE EXCEPTION 'A device cannot delete a cloud record.';
      END IF;""",
    """      IF upper(rec.operation) = 'DELETE' THEN
        RAISE EXCEPTION 'A device cannot delete a cloud record.';
      END IF;""",
)

# demo IN list: drop 'finance_entry' (orig 2514-2516).
sa = replace_all(
    sa,
    """      IF rec.entity_type IN (
           'sale', 'sale_edit', 'shift', 'cash_movement', 'void_request',
           'finance_entry') THEN""",
    """      IF rec.entity_type IN (
           'sale', 'sale_edit', 'shift', 'cash_movement', 'void_request') THEN""",
)

# cash movement push: source_finance_entry_id -> purpose (orig 2923).
sa = replace_all(
    sa,
    "          NULLIF(mv->>'source_finance_entry_id', ''));",
    "          NULLIF(mv->>'purpose', ''));",
)

# DECLARE additions for the new branches.
sa = replace_all(
    sa,
    "  bp               jsonb;",
    "  bp               jsonb;\n  bc               jsonb;\n  bcp              jsonb;\n  wp               jsonb;",
)

# Drop the whole finance_category / finance_entry branch pair (orig
# 3192-3411) and insert the Round 4 branches before the picklist branch.
# Located dynamically: earlier content edits shifted the line numbering.
def find_line(lines, needle):
    for i, ln in enumerate(lines):
        if needle in ln:
            return i
    raise SystemExit(f"not found: {needle!r}")


fc_idx = find_line(sa, "ELSIF rec.entity_type = 'finance_category' THEN")
pk_idx = find_line(sa, "ELSIF rec.entity_type = 'picklist' THEN")
if not (0 < pk_idx - fc_idx <= 230):
    raise SystemExit(f"unexpected finance branch span: {fc_idx}..{pk_idx}")
NEW_BRANCHES = """
      -- =====================================================================
      -- Round 4 (I1): the bulk-order customer list and its price list.
      -- Owner-only, in the same style as the pos_customer branch.
      -- =====================================================================

      ELSIF rec.entity_type = 'bulk_customer' THEN
        IF v_actor_role IS DISTINCT FROM 'OWNER' THEN
          RAISE EXCEPTION 'Only the owner can change the bulk-order list.';
        END IF;
        bc := rec.payload->'bulk_customer';
        IF bc IS NULL OR jsonb_typeof(bc) <> 'object' THEN
          RAISE EXCEPTION 'Bulk customer payload is missing.';
        END IF;
        INSERT INTO public.bulk_customers (
          customer_id, id, pos_customer_id, added_by, created_at, updated_at,
          deleted_at)
        VALUES (
          p_customer, rec.entity_id, bc->>'customer_id', v_actor_id,
          COALESCE((bc->>'created_at')::timestamptz, now()),
          COALESCE((bc->>'updated_at')::timestamptz, now()),
          NULLIF(bc->>'deleted_at', '')::timestamptz)
        ON CONFLICT (customer_id, id) DO UPDATE SET
          deleted_at = EXCLUDED.deleted_at,
          updated_at = EXCLUDED.updated_at
        WHERE public.bulk_customers.updated_at < EXCLUDED.updated_at;

      ELSIF rec.entity_type = 'bulk_customer_price' THEN
        IF v_actor_role IS DISTINCT FROM 'OWNER' THEN
          RAISE EXCEPTION 'Only the owner can change the bulk-order list.';
        END IF;
        bcp := rec.payload->'bulk_customer_price';
        IF bcp IS NULL OR jsonb_typeof(bcp) <> 'object' THEN
          RAISE EXCEPTION 'Bulk customer price payload is missing.';
        END IF;
        INSERT INTO public.bulk_customer_prices (
          customer_id, id, pos_customer_id, product_id, price_minor_units,
          updated_by, created_at, updated_at, deleted_at)
        VALUES (
          p_customer, rec.entity_id, bcp->>'customer_id',
          bcp->>'product_id',
          COALESCE((bcp->>'price_minor_units')::bigint, 0),
          v_actor_id,
          COALESCE((bcp->>'created_at')::timestamptz, now()),
          COALESCE((bcp->>'updated_at')::timestamptz, now()),
          NULLIF(bcp->>'deleted_at', '')::timestamptz)
        ON CONFLICT (customer_id, id) DO UPDATE SET
          price_minor_units = EXCLUDED.price_minor_units,
          deleted_at = EXCLUDED.deleted_at,
          updated_at = EXCLUDED.updated_at,
          updated_by = EXCLUDED.updated_by
        WHERE public.bulk_customer_prices.updated_at < EXCLUDED.updated_at;

      -- =====================================================================
      -- Round 4 (G1): purchase edit. The core owns validation, locking,
      -- the stock movements, the average cost, the revision and the
      -- workers' pay adjustment; the payload is the device outbox's.
      -- =====================================================================

      ELSIF rec.entity_type = 'purchase_edit' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        PERFORM public.pos_purchase_edit_core(p_customer, v_actor_id, rec.payload);

      -- =====================================================================
      -- Round 4 (H1): the workers' pay ledger. PURCHASE / PURCHASE_EDIT /
      -- BULK_LOAD / BULK_RETURN rows are written by the server cores with
      -- the same deterministic ids, so a device copy of those is ignored;
      -- only the owner's PAYOUT / PAYOUT_VOID rows are applied here.
      -- =====================================================================

      ELSIF rec.entity_type = 'workers_pay_entry' THEN
        wp := rec.payload->'workers_pay_entry';
        IF wp IS NULL OR jsonb_typeof(wp) <> 'object' THEN
          RAISE EXCEPTION 'Workers pay payload is missing.';
        END IF;
        IF wp->>'kind' IN ('PAYOUT', 'PAYOUT_VOID')
           AND v_actor_role IS DISTINCT FROM 'OWNER' THEN
          RAISE EXCEPTION 'Only the owner can pay workers.';
        END IF;
        IF wp->>'kind' IN ('PURCHASE', 'PURCHASE_EDIT', 'BULK_LOAD',
                           'BULK_RETURN') THEN
          NULL;  -- the server writes these itself inside the purchase /
                 -- edit / take cores with the same id; the device copy is
                 -- ignored
        ELSE
          INSERT INTO public.workers_pay_entries (
            customer_id, id, kind, source_id, amount_minor_units, note,
            created_by, created_at)
          VALUES (
            p_customer, rec.entity_id, wp->>'kind', wp->>'source_id',
            (wp->>'amount_minor_units')::bigint, wp->>'note', v_actor_id,
            COALESCE((wp->>'created_at')::timestamptz, now()))
          ON CONFLICT (customer_id, id) DO NOTHING;
        END IF;
"""
sa[fc_idx:pk_idx] = NEW_BRANCHES.split("\n")
out.append("\n".join(sa))

# ===========================================================================
# G1 — purchase edit (server)
# ===========================================================================
out.append("""
-- ===========================================================================
-- G1: edit a purchase that was entered wrong. The revision ledger is
-- tenant-scoped exactly like sale_revisions (20270120 lines 29-60), adapted
-- for purchases: no kind column, FK to direct_purchases, UNIQUE
-- (customer_id, purchase_id, revision_no).
-- ===========================================================================
CREATE TABLE IF NOT EXISTS public.purchase_revisions (
  id text NOT NULL,
  customer_id uuid NOT NULL,
  purchase_id text NOT NULL,
  revision_no integer NOT NULL,
  old_lines_json jsonb NOT NULL,
  new_lines_json jsonb NOT NULL,
  old_store_id text,
  new_store_id text,
  edited_by text NOT NULL,
  created_at timestamptz NOT NULL,
  received_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT purchase_revisions_pkey PRIMARY KEY (customer_id, id),
  CONSTRAINT purchase_revisions_customer_id_fkey FOREIGN KEY (customer_id)
    REFERENCES public.customers(id),
  CONSTRAINT purchase_revisions_purchase_fkey
    FOREIGN KEY (customer_id, purchase_id)
    REFERENCES public.direct_purchases(customer_id, id) ON DELETE CASCADE,
  CONSTRAINT purchase_revisions_purchase_rev_unique
    UNIQUE (customer_id, purchase_id, revision_no)
);

ALTER TABLE public.purchase_revisions ENABLE ROW LEVEL SECURITY;

CREATE INDEX IF NOT EXISTS purchase_revisions_customer_purchase
  ON public.purchase_revisions USING btree (customer_id, purchase_id);

CREATE TRIGGER touch_received_at
  BEFORE UPDATE ON public.purchase_revisions
  FOR EACH ROW
  EXECUTE FUNCTION public.pos_touch_received_at();

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE "public"."purchase_revisions" TO "service_role";
REVOKE ALL ON TABLE "public"."purchase_revisions" FROM "postgres";
GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE "public"."purchase_revisions" TO "postgres";
REVOKE ALL ON TABLE "public"."purchase_revisions" FROM "anon", "authenticated";

ALTER TABLE public.direct_purchases
  ADD COLUMN IF NOT EXISTS edited_at timestamptz;
ALTER TABLE public.direct_purchases
  ADD COLUMN IF NOT EXISTS edit_count integer NOT NULL DEFAULT 0;
ALTER TABLE public.direct_purchase_lines
  ADD COLUMN IF NOT EXISTS workers_price_minor_units bigint;
""")

# pos_purchase_edit_core — hand-written per G1 steps 1-6 + hardening H-a..H-f.
out.append("""
CREATE OR REPLACE FUNCTION public.pos_purchase_edit_core(
  p_customer uuid,
  p_user     text,
  p_payload  jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_rev_id      text;
  v_purchase_id text;
  v_rev_no      integer;
  v_new_store   text;
  v_lines       jsonb;
  v_norm        jsonb := '[]'::jsonb;
  v_purchase    public.direct_purchases%ROWTYPE;
  v_line        jsonb;
  v_old_lines   jsonb;
  v_factors     bigint[];
  v_factor      bigint;
  v_unit_label  text;
  v_pack_raw    text;
  v_packs       jsonb;
  v_n_packs     int := 0;
  v_qty         bigint;
  v_cost        bigint;
  v_old_total   bigint := 0;
  v_new_total   bigint := 0;
  v_old_store   text;
  v_touch       record;
  v_touched     jsonb := '[]'::jsonb;
  v_movements   jsonb := '[]'::jsonb;
  v_mv_index    int := 0;
  v_onhand      bigint;
  v_prod_name   text;
  v_a           jsonb := '[]'::jsonb;  -- per-product {product_id, avg_a, total_h}
  v_avg_a       bigint;
  v_total_h     bigint;
  v_a_row       jsonb;
  v_old_q       bigint;
  v_old_val     bigint;
  v_new_q       bigint := 0;
  v_new_val     bigint := 0;
  v_h2          bigint;
  v_new_avg     bigint;
  v_new_c_mm    bigint;
  v_workers_old bigint := 0;
  v_workers_new bigint := 0;
  v_wp_total    bigint;
  v_created_at  timestamptz;
  v_seen        text[] := '{}';
  v_lid         text;
  v_product     text;
  v_ord         int;
BEGIN
  IF p_payload IS NULL OR jsonb_typeof(p_payload) <> 'object' THEN
    RAISE EXCEPTION 'Purchase edit payload is missing.';
  END IF;
  v_rev_id := NULLIF(p_payload->>'revision_id', '');
  v_purchase_id := NULLIF(p_payload->>'purchase_id', '');
  v_rev_no := COALESCE((p_payload->>'revision_no')::integer, 0);
  v_new_store := NULLIF(p_payload->>'store_id', '');
  v_lines := COALESCE(p_payload->'lines', '[]'::jsonb);
  v_created_at := COALESCE(
    NULLIF(p_payload->>'created_at', '')::timestamptz, now());
  IF v_rev_id IS NULL OR v_purchase_id IS NULL THEN
    RAISE EXCEPTION 'Purchase edit payload is incomplete.';
  END IF;
  PERFORM public.pos_require_feature(p_customer, p_user, 'inventory');

  -- H-a: lock the purchase row first; stock rows are locked below ordered
  -- by product id (no deadlocks).
  SELECT * INTO v_purchase FROM public.direct_purchases
  WHERE customer_id = p_customer AND id = v_purchase_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Purchase not found.';
  END IF;
  IF v_purchase.status IS DISTINCT FROM 'POSTED' THEN
    RAISE EXCEPTION 'A purchase that is not posted cannot be edited.';
  END IF;
  v_old_store := v_purchase.store_id;
  v_old_lines := COALESCE(
    (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.line_no)
     FROM public.direct_purchase_lines l
     WHERE l.customer_id = p_customer AND l.purchase_id = v_purchase_id),
    '[]'::jsonb);

  -- H-b: idempotent replay — the revision id is the idempotency key, so a
  -- retried sync never applies an edit twice.
  IF EXISTS (
    SELECT 1 FROM public.purchase_revisions
    WHERE customer_id = p_customer AND id = v_rev_id
  ) THEN
    RETURN jsonb_build_object('ok', true, 'revision_id', v_rev_id,
                              'replay', true);
  END IF;

  -- H-a: stale edit guard. The device sends the revision it computed
  -- (edit_count + 1); anything else means another device edited first.
  IF v_rev_no <> COALESCE(v_purchase.edit_count, 0) + 1 THEN
    RAISE EXCEPTION 'This purchase was changed on another device. Close it and open it again.';
  END IF;
  IF jsonb_array_length(v_lines) = 0 THEN
    RAISE EXCEPTION 'A purchase needs at least one line.';
  END IF;
  IF v_new_store IS NULL THEN
    v_new_store := v_old_store;
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.stores st
    WHERE st.customer_id = p_customer AND st.id = v_new_store
      AND st.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: store has not landed yet.';
  END IF;

  -- H-c: input checks, device AND server. Every line qty > 0, cost >= 0,
  -- product exists and is active; the unit factor is RECOMPUTED from the
  -- product's unit chain at edit time (never trusted from the client).
  v_ord := 0;
  FOR v_line IN
    SELECT value FROM pg_catalog.jsonb_array_elements(v_lines) AS l(value)
    WHERE jsonb_typeof(l.value) = 'object'
  LOOP
    v_ord := v_ord + 1;
    v_lid := NULLIF(v_line->>'id', '');
    v_product := NULLIF(v_line->>'product_id', '');
    v_qty := (v_line->>'quantity_milliunits')::bigint;
    v_cost := (v_line->>'unit_cost_minor_units')::bigint;
    IF v_lid IS NULL OR v_product IS NULL
       OR v_qty IS NULL OR v_qty <= 0
       OR v_cost IS NULL OR v_cost < 0
       OR NULLIF(btrim(COALESCE(v_line->>'unit', '')), '') IS NULL THEN
      RAISE EXCEPTION 'Purchase edit line payload is invalid.';
    END IF;
    IF v_lid = ANY(v_seen) THEN
      RAISE EXCEPTION 'Purchase edit repeats line id %.', v_lid;
    END IF;
    v_seen := v_seen || v_lid;

    SELECT pp.pack_units_json, pp.unit, pp.name
      INTO v_pack_raw, v_unit_label, v_prod_name
      FROM public.pos_products pp
     WHERE pp.customer_id = p_customer AND pp.id = v_product
       AND pp.is_active = 1;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: product has not landed yet.';
    END IF;
    v_factors := public.pos_product_unit_factors(p_customer, v_product);
    v_packs := NULLIF(v_pack_raw, '')::jsonb;
    v_n_packs := CASE WHEN jsonb_typeof(v_packs) = 'array'
                      THEN jsonb_array_length(v_packs) ELSE 0 END;
    IF v_line->>'unit' IS NOT DISTINCT FROM v_unit_label THEN
      -- The biggest unit: the LAST chain element (Dart At(0)).
      v_factor := v_factors[COALESCE(array_length(v_factors, 1), 1)];
    ELSE
      v_factor := NULL;
      FOR v_wp IN 0 .. v_n_packs - 1 LOOP
        IF v_packs->v_wp->>'label' = v_line->>'unit' THEN
          -- Pack index v_wp (0-based, biggest first) is Dart unit index
          -- v_wp + 1 = SQL chain element (v_n_packs + 1 - v_wp).
          v_factor := v_factors[v_n_packs + 1 - v_wp];
        END IF;
      END LOOP;
    END IF;
    IF v_factor IS NULL OR v_factor <= 0 THEN
      RAISE EXCEPTION 'Purchase edit line bills a unit the product is not configured for.';
    END IF;
    v_norm := v_norm || jsonb_build_object(
      'id', v_lid,
      'product_id', v_product,
      'product_name', v_prod_name,
      'unit', v_line->>'unit',
      'unit_factor_milliunits', v_factor,
      'quantity_milliunits', v_qty,
      'unit_cost_minor_units', v_cost,
      'workers_price_minor_units',
        COALESCE((v_line->>'workers_price_minor_units')::bigint, 0),
      'line_no', v_ord);
    v_new_total := v_new_total + (v_qty * v_cost + 500) / 1000;
    v_new_val := v_new_val + v_qty * v_cost;
    v_new_q := v_new_q + v_qty * v_factor / 1000;
    v_workers_new := v_workers_new
      + (COALESCE((v_line->>'workers_price_minor_units')::bigint, 0)
         * v_qty + 500) / 1000;
  END LOOP;

  -- Step 1: per product+store delta in smallest-unit milliunits. Same
  -- store: new - old. Store change: -old at the old store, +new at the new
  -- store. Old line factors may be NULL (billed in the biggest unit).
  FOR v_touch IN
    WITH moves AS (
      SELECT o.value->>'product_id' AS product_id,
             v_old_store AS store_id,
             (o.value->>'quantity_milliunits')::bigint
               * COALESCE(
                   (o.value->>'unit_factor_milliunits')::bigint, 1000) / 1000
               AS smallest
      FROM pg_catalog.jsonb_array_elements(v_old_lines) AS o(value)
      WHERE jsonb_typeof(o.value) = 'object'
      UNION ALL
      SELECT n.value->>'product_id',
             v_new_store,
             -((n.value->>'quantity_milliunits')::bigint
               * (n.value->>'unit_factor_milliunits')::bigint) / 1000
      FROM pg_catalog.jsonb_array_elements(v_norm) AS n(value)
      WHERE jsonb_typeof(n.value) = 'object'
    )
    SELECT product_id, store_id, SUM(smallest)::bigint AS delta
    FROM moves
    GROUP BY product_id, store_id
    HAVING SUM(smallest) <> 0
    ORDER BY product_id, store_id
  LOOP
    -- Step 2: an edit that would make stock negative is BLOCKED.
    IF v_touch.delta < 0 THEN
      SELECT COALESCE(si.on_hand_milliunits, 0), pp.name
        INTO v_onhand, v_prod_name
      FROM public.pos_products pp
      LEFT JOIN public.store_inventory si
        ON si.customer_id = pp.customer_id AND si.product_id = pp.id
       AND si.store_id = v_touch.store_id AND si.deleted_at IS NULL
      WHERE pp.customer_id = p_customer AND pp.id = v_touch.product_id;
      IF v_onhand + v_touch.delta < 0 THEN
        RAISE EXCEPTION '%: only % left in %; this edit would make stock negative.',
          v_prod_name,
          to_char(v_onhand::numeric / 1000, 'FM999999990.###'),
          v_touch.store_id;
      END IF;
    END IF;
    -- H-a: lock the touched stock row (ordered by product id above).
    PERFORM 1 FROM public.store_inventory si
      WHERE si.customer_id = p_customer
        AND si.store_id = v_touch.store_id
        AND si.product_id = v_touch.product_id
        AND si.deleted_at IS NULL
      FOR UPDATE;
    -- Capture the pre-edit average (A) and total on-hand (H) for step 4.
    SELECT pp.avg_cost_mm,
           COALESCE((SELECT SUM(si.on_hand_milliunits)
                     FROM public.store_inventory si
                     WHERE si.customer_id = p_customer
                       AND si.product_id = v_touch.product_id
                       AND si.deleted_at IS NULL), 0)
      INTO v_avg_a, v_total_h
    FROM public.pos_products pp
    WHERE pp.customer_id = p_customer AND pp.id = v_touch.product_id;
    v_a := v_a || jsonb_build_object(
      'product_id', v_touch.product_id,
      'avg_a', COALESCE(v_avg_a, 0),
      'total_h', v_total_h,
      'has_avg', v_avg_a IS NOT NULL);
    -- Step 3: one movement per touched product+store; the deltas apply
    -- through the shared poster with source_kind 'PURCHASE_EDIT', which is
    -- NOT cost-bearing (the average is recomputed explicitly in step 4).
    v_mv_index := v_mv_index + 1;
    v_movements := v_movements || jsonb_build_object(
      'id', v_rev_id || ':' || v_mv_index,
      'operation_id', v_rev_id,
      'kind', CASE WHEN v_touch.delta > 0
                   THEN 'ADJUSTMENT_IN' ELSE 'ADJUSTMENT_OUT' END,
      'store_id', v_touch.store_id,
      'product_id', v_touch.product_id,
      'quantity_milliunits', abs(v_touch.delta),
      'occurred_at', v_created_at,
      'created_at', v_created_at);
    v_touched := v_touched || jsonb_build_object(
      'product_id', v_touch.product_id,
      'store_id', v_touch.store_id);
  END LOOP;

  -- Old-line aggregates for the average formula, the old total and the
  -- workers' pay sum.
  SELECT COALESCE(SUM(l.quantity_milliunits
                      * COALESCE(l.unit_factor_milliunits, 1000) / 1000), 0),
         COALESCE(SUM(l.quantity_milliunits * l.unit_cost_minor_units), 0),
         COALESCE(SUM((l.quantity_milliunits * l.unit_cost_minor_units
                       + 500) / 1000), 0),
         COALESCE(SUM((COALESCE(l.workers_price_minor_units, 0)
                       * l.quantity_milliunits + 500) / 1000), 0)
    INTO v_old_q, v_old_val, v_old_total, v_workers_old
  FROM public.direct_purchase_lines l
  WHERE l.customer_id = p_customer AND l.purchase_id = v_purchase_id;
  -- v_new_val / v_new_q / v_workers_new were accumulated per line above.

  -- Step 3: apply the deltas through the single authoritative stock path
  -- (same call shape as pos_sale_edit_apply_core).
  PERFORM public.pos_apply_stock_operation(
    p_customer, v_rev_id,
    jsonb_build_object(
      'stock_operation', jsonb_build_object(
        'kind', 'ADJUSTMENT',
        'status', 'POSTED',
        'store_id', v_new_store,
        'source_kind', 'PURCHASE_EDIT',
        'source_id', v_rev_id,
        'created_by', p_user,
        'created_at', v_created_at,
        'posted_at', now(),
        'notes', 'Purchase edit ' || v_purchase_id),
      'stocktake_lines', '[]'::jsonb,
      'stock_movements', v_movements),
    p_user);

  -- Step 4: the average cost, explicitly, after the deltas. For each
  -- touched product, with A = the average before the edit (NULL -> skip),
  -- H = total on-hand in ALL stores before the edit, oldQ/oldVal and
  -- newVal = the old/new lines' billed quantity and value:
  --   H2 = H - oldQ + newQ; when H2 > 0
  --   newAvg = round_half_up((A*H - oldVal + newVal) / H2); newAvg <= 0
  --   keeps A. The edit's movements are stamped newC (ADJUSTMENT_IN) / A
  -- (ADJUSTMENT_OUT).
  FOR v_a_row IN SELECT * FROM pg_catalog.jsonb_array_elements(v_a) AS a(value)
  LOOP
    IF NOT (v_a_row->>'has_avg')::boolean THEN
      CONTINUE;
    END IF;
    v_avg_a := (v_a_row->>'avg_a')::bigint;
    v_total_h := (v_a_row->>'total_h')::bigint;
    -- Per-product new-line aggregates (the loop totals above are global).
    SELECT COALESCE(SUM((n.value->>'quantity_milliunits')::bigint
                        * (n.value->>'unit_cost_minor_units')::bigint), 0),
           COALESCE(SUM((n.value->>'quantity_milliunits')::bigint
                        * (n.value->>'unit_factor_milliunits')::bigint / 1000), 0)
      INTO v_new_val, v_new_q
    FROM pg_catalog.jsonb_array_elements(v_norm) AS n(value)
    WHERE n.value->>'product_id' = v_a_row->>'product_id';
    v_old_val := 0;
    v_old_q := 0;
    FOR v_line IN
      SELECT value FROM pg_catalog.jsonb_array_elements(v_old_lines)
      WHERE (value)->>'product_id' = v_a_row->>'product_id'
    LOOP
      v_old_q := v_old_q + (v_line->>'quantity_milliunits')::bigint
                 * COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000)
                 / 1000;
      v_old_val := v_old_val + (v_line->>'quantity_milliunits')::bigint
                   * (v_line->>'unit_cost_minor_units')::bigint;
    END LOOP;
    v_h2 := v_total_h - v_old_q + v_new_q;
    v_new_avg := v_avg_a;
    IF v_h2 > 0 THEN
      v_new_avg := FLOOR(
        ((v_avg_a::numeric * v_total_h - v_old_val + v_new_val) / v_h2)
        + 0.5)::bigint;
      IF v_new_avg <= 0 THEN
        v_new_avg := v_avg_a;
      END IF;
    END IF;
    UPDATE public.pos_products
       SET avg_cost_mm = v_new_avg, received_at = now()
     WHERE customer_id = p_customer AND id = v_a_row->>'product_id';
    -- Stamp the edit's movements: newC (per-smallest-unit cost of the new
    -- lines) on inbound rows, A on outbound rows.
    v_new_c_mm := NULL;
    IF v_new_q > 0 THEN
      v_new_c_mm := FLOOR(v_new_val::numeric / v_new_q + 0.5)::bigint;
    END IF;
    UPDATE public.stock_movements
       SET unit_cost_mm = CASE WHEN kind = 'ADJUSTMENT_IN'
                               THEN COALESCE(v_new_c_mm, v_avg_a)
                               ELSE v_avg_a END
     WHERE customer_id = p_customer AND operation_id = v_rev_id
       AND product_id = v_a_row->>'product_id';
  END LOOP;

  -- Step 5: replace the lines. Verified: no table has a foreign key to
  -- direct_purchase_lines.id (only purchase_id is used), so
  -- delete-and-reinsert is safe. The payload's line ids are used exactly.
  DELETE FROM public.direct_purchase_lines
   WHERE customer_id = p_customer AND purchase_id = v_purchase_id;
  INSERT INTO public.direct_purchase_lines (
    customer_id, id, purchase_id, line_no, product_id, product_name, unit,
    unit_factor_milliunits, quantity_milliunits, unit_cost_minor_units,
    workers_price_minor_units, received_at)
  SELECT p_customer, n.value->>'id', v_purchase_id,
         COALESCE((n.value->>'line_no')::integer, 0),
         n.value->>'product_id', n.value->>'product_name',
         n.value->>'unit',
         (n.value->>'unit_factor_milliunits')::bigint,
         (n.value->>'quantity_milliunits')::bigint,
         (n.value->>'unit_cost_minor_units')::bigint,
         (n.value->>'workers_price_minor_units')::bigint,
         now()
  FROM pg_catalog.jsonb_array_elements(v_norm) AS n(value)
  WHERE jsonb_typeof(n.value) = 'object';

  -- Step 6: the revision, the header stamps, the workers' pay adjustment
  -- (H1) and the audit row — the caller (sync apply / pos-api) commits the
  -- outbox entry in the same transaction.
  INSERT INTO public.purchase_revisions (
    id, customer_id, purchase_id, revision_no, old_lines_json,
    new_lines_json, old_store_id, new_store_id, edited_by, created_at)
  VALUES (
    v_rev_id, p_customer, v_purchase_id, v_rev_no, v_old_lines, v_norm,
    v_old_store, v_new_store, p_user, v_created_at)
  ON CONFLICT (customer_id, id) DO NOTHING;
  UPDATE public.direct_purchases
     SET edited_at = v_created_at, edit_count = v_rev_no
   WHERE customer_id = p_customer AND id = v_purchase_id;

  -- H1: entry 'PURCHASE_EDIT', amount = newSum - oldSum (none if 0).
  v_wp_total := v_workers_new - v_workers_old;
  IF v_wp_total <> 0 THEN
    INSERT INTO public.workers_pay_entries (
      customer_id, id, kind, source_id, amount_minor_units, note,
      created_by, created_at)
    VALUES (
      p_customer, 'wp:pedit:' || v_rev_id, 'PURCHASE_EDIT', v_rev_id,
      v_wp_total, 'Purchase edit ' || v_purchase_id, p_user, v_created_at)
    ON CONFLICT (customer_id, id) DO NOTHING;
  END IF;

  -- H-f: the edit shows in the audit log (who, when, old -> new total).
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid(), p_customer, p_user, 'PURCHASE_EDITED',
    'Purchase edited: total ' || v_old_total || ' -> ' || v_new_total, now());

  RETURN jsonb_build_object('ok', true, 'revision_id', v_rev_id,
                            'edit_count', v_rev_no);
END;
$function$;

REVOKE ALL ON FUNCTION public.pos_purchase_edit_core(uuid, text, jsonb)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_purchase_edit_core(uuid, text, jsonb)
  TO "service_role", "postgres";
""")

# ===========================================================================
# H1 — workers' pay ledger (server)
# ===========================================================================
out.append("""
-- ===========================================================================
-- H1: the workers' pay ledger. Earned = positive, paid = negative; balance
-- = SUM(amount_minor_units). Entry ids are DETERMINISTIC so the device row
-- and the server row are the same row; server cores insert with ON CONFLICT
-- (customer_id, id) DO NOTHING.
-- ===========================================================================
CREATE TABLE IF NOT EXISTS public.workers_pay_entries (
  id                 text                     NOT NULL,
  customer_id        uuid                     NOT NULL,
  kind               text                     NOT NULL CHECK (kind IN (
                       'PURCHASE', 'PURCHASE_EDIT', 'BULK_LOAD',
                       'BULK_RETURN', 'PAYOUT', 'PAYOUT_VOID')),
  source_id          text,
  amount_minor_units bigint                   NOT NULL,
  note               text,
  created_by         text                     NOT NULL,
  created_at         timestamp with time zone NOT NULL,
  received_at        timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT workers_pay_entries_pkey PRIMARY KEY (customer_id, id),
  CONSTRAINT workers_pay_entries_customer_fkey FOREIGN KEY (customer_id)
    REFERENCES public.customers(id),
  CONSTRAINT workers_pay_entries_actor_fkey
    FOREIGN KEY (customer_id, created_by)
    REFERENCES public.pos_users(customer_id, id) ON DELETE RESTRICT
);

ALTER TABLE public.workers_pay_entries ENABLE ROW LEVEL SECURITY;

CREATE INDEX IF NOT EXISTS workers_pay_entries_created
  ON public.workers_pay_entries USING btree (customer_id, created_at);

CREATE TRIGGER touch_received_at
  BEFORE UPDATE ON public.workers_pay_entries
  FOR EACH ROW
  EXECUTE FUNCTION public.pos_touch_received_at();

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE "public"."workers_pay_entries" TO "service_role";
REVOKE ALL ON TABLE "public"."workers_pay_entries" FROM "postgres";
GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE "public"."workers_pay_entries" TO "postgres";
REVOKE ALL ON TABLE "public"."workers_pay_entries" FROM "anon", "authenticated";
""")

# pos_apply_direct_purchase: 20261230 lines 98-313 + the H1 PURCHASE entry.
adp = chunk(D30, 98, 313)
adp = replace_all(
    adp,
    """  INSERT INTO public.direct_purchase_lines (
    customer_id, id, purchase_id, line_no, product_id, product_name, unit,
    quantity_milliunits, unit_cost_minor_units, unit_factor_milliunits,
    received_at)""",
    """  INSERT INTO public.direct_purchase_lines (
    customer_id, id, purchase_id, line_no, product_id, product_name, unit,
    quantity_milliunits, unit_cost_minor_units, unit_factor_milliunits,
    workers_price_minor_units, received_at)""",
)
adp = replace_all(
    adp,
    """  SELECT p_customer, l.value->>'id', p_entity_id,
         COALESCE((l.value->>'line_no')::int, 0),
         l.value->>'product_id', btrim(l.value->>'product_name'),
         btrim(l.value->>'unit'),
         (l.value->>'quantity_milliunits')::bigint,
         (l.value->>'unit_cost_minor_units')::bigint,
         CASE WHEN jsonb_typeof(l.value->'unit_factor_milliunits') = 'number'
              THEN (l.value->>'unit_factor_milliunits')::bigint
              ELSE NULL END,
         v_now
  FROM pg_catalog.jsonb_array_elements(
    p_payload->'direct_purchase_lines') AS l(value)
  WHERE jsonb_typeof(l.value) = 'object';""",
    """  SELECT p_customer, l.value->>'id', p_entity_id,
         COALESCE((l.value->>'line_no')::int, 0),
         l.value->>'product_id', btrim(l.value->>'product_name'),
         btrim(l.value->>'unit'),
         (l.value->>'quantity_milliunits')::bigint,
         (l.value->>'unit_cost_minor_units')::bigint,
         CASE WHEN jsonb_typeof(l.value->'unit_factor_milliunits') = 'number'
              THEN (l.value->>'unit_factor_milliunits')::bigint
              ELSE NULL END,
         -- H1: the workers' price snapshot per BILLED unit of this line,
         -- scaled from the product's biggest-unit price (round half up).
         CASE WHEN (l.value->>'quantity_milliunits')::bigint IS NOT NULL
              THEN COALESCE((
                SELECT (pp.workers_price_minor_units
                        * COALESCE(
                            (l.value->>'unit_factor_milliunits')::bigint,
                            v_biggest_of(pp.pack_units_json)) * 2
                        + COALESCE(v_biggest_of(pp.pack_units_json), 1000))
                        / (COALESCE(v_biggest_of(pp.pack_units_json), 1000) * 2)
                FROM public.pos_products pp
                WHERE pp.customer_id = p_customer
                  AND pp.id = l.value->>'product_id'), 0)
              ELSE 0 END,
         v_now
  FROM pg_catalog.jsonb_array_elements(
    p_payload->'direct_purchase_lines') AS l(value)
  WHERE jsonb_typeof(l.value) = 'object';

  -- H1: one PURCHASE entry per purchase, deterministic id, in the same
  -- transaction as the lines. Amount = SUM(line workers' snapshot * qty),
  -- half up; no entry when the sum is 0.
  INSERT INTO public.workers_pay_entries (
    customer_id, id, kind, source_id, amount_minor_units, note,
    created_by, created_at)
  SELECT p_customer, 'wp:purchase:' || p_entity_id, 'PURCHASE', p_entity_id,
         COALESCE(SUM((COALESCE(dl.workers_price_minor_units, 0)
                       * dl.quantity_milliunits + 500) / 1000), 0),
         'Purchase ' || p_entity_id, v_purchased_by, v_created_at
  FROM public.direct_purchase_lines dl
  WHERE dl.customer_id = p_customer AND dl.purchase_id = p_entity_id
  HAVING COALESCE(SUM((COALESCE(dl.workers_price_minor_units, 0)
                       * dl.quantity_milliunits + 500) / 1000), 0) > 0
  ON CONFLICT (customer_id, id) DO NOTHING;""",
)
# helper used by the snapshot expression
out.append("""
-- H1 helper: the biggest-unit factor (Dart unitFactorMilliunitsAt(0)) of a
-- product's pack_units_json — the LAST element of the unit chain.
CREATE OR REPLACE FUNCTION public.pos_biggest_unit_factor(p_pack_units_json text)
RETURNS bigint
LANGUAGE plpgsql
IMMUTABLE
SET search_path = ''
AS $function$
DECLARE
  v_factors bigint[];
BEGIN
  v_factors := CASE WHEN p_pack_units_json IS NULL OR btrim(p_pack_units_json) = ''
                    THEN NULL
                    ELSE NULL END;
  RETURN NULL;  -- replaced below by the real implementation
END;
$function$;
""")

# The inline helper above is intentionally a stub; replace it with a real
# chain walk delegating to pos_product_unit_factors per product.
out[-1] = """
-- H1 helper: the biggest-unit factor (Dart unitFactorMilliunitsAt(0)) of a
-- product's pack_units_json chain — the LAST element of
-- pos_product_unit_factors for that product.
CREATE OR REPLACE FUNCTION public.pos_biggest_unit_factor(p_pack_units_json text)
RETURNS bigint
LANGUAGE plpgsql
IMMUTABLE
SET search_path = ''
AS $function$
DECLARE
  v_factors bigint[];
  v_packs   jsonb;
  v_acc     bigint := 1000;
  v_packs_n int;
  i         int;
BEGIN
  v_packs := NULLIF(p_pack_units_json, '')::jsonb;
  IF v_packs IS NULL OR jsonb_typeof(v_packs) IS DISTINCT FROM 'array' THEN
    RETURN 1000;
  END IF;
  v_packs_n := jsonb_array_length(v_packs);
  -- Same walk as pos_product_unit_factors: from the smallest unit upward,
  -- half up at every step.
  FOR i IN REVERSE (v_packs_n - 1) .. 0 LOOP
    v_acc := (v_acc
              * CASE WHEN jsonb_typeof(v_packs->i->'factor_milliunits')
                          = 'number'
                     THEN (v_packs->i->>'factor_milliunits')::bigint
                     ELSE 0 END
              + 500) / 1000;
  END LOOP;
  RETURN v_acc;
END;
$function$;
"""

adp = replace_all(
    adp,
    "v_biggest_of(pp.pack_units_json)",
    "public.pos_biggest_unit_factor(pp.pack_units_json)",
)
out.append("\n".join(adp))

# pos_bulk_order_take_core: 20270118 lines 855-1046 + BULK_LOAD/RETURN entry.
btk = chunk(B18, 855, 1046)
btk = replace_all(
    btk,
    """  -- Stock last: a refusal (negative on-hand, missing stock row) rolls the
  -- take row back with it.
  PERFORM public.pos_apply_stock_operation(
    p_customer, v_op_id, v_apply, p_actor);
END;
$function$;""",
    """  -- Stock last: a refusal (negative on-hand, missing stock row) rolls the
  -- take row back with it.
  PERFORM public.pos_apply_stock_operation(
    p_customer, v_op_id, v_apply, p_actor);

  -- H1: one BULK_LOAD / BULK_RETURN entry per take, deterministic id, in
  -- the same transaction. Amount = the workers' price of the taken
  -- quantity (round half up); negative on a return.
  INSERT INTO public.workers_pay_entries (
    customer_id, id, kind, source_id, amount_minor_units, note,
    created_by, created_at)
  VALUES (
    p_customer,
    CASE WHEN v_kind = 'TAKE' THEN 'wp:load:' || v_id
         ELSE 'wp:return:' || v_id END,
    CASE WHEN v_kind = 'TAKE' THEN 'BULK_LOAD' ELSE 'BULK_RETURN' END,
    v_id,
    CASE WHEN v_kind = 'TAKE' THEN 1 ELSE -1 END
      * ((v_line.workers_price_minor_units * v_qty + 500) / 1000),
    CASE WHEN v_kind = 'TAKE' THEN 'Bulk order ' || v_order_id
         ELSE 'Bulk order return ' || v_order_id END,
    p_actor, v_created_at)
  ON CONFLICT (customer_id, id) DO NOTHING;
END;
$function$;""",
)
out.append("\n".join(btk))

# pos_pay_workers — hand-written.
out.append("""
CREATE OR REPLACE FUNCTION public.pos_pay_workers(
  p_customer    uuid,
  p_user        text,
  p_amount      bigint,
  p_note        text,
  p_movement_id text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_balance bigint;
  v_role    text;
  v_result  jsonb;
BEGIN
  SELECT role INTO v_role FROM public.pos_users
  WHERE customer_id = p_customer AND id = p_user;
  IF v_role IS DISTINCT FROM 'OWNER' THEN
    RAISE EXCEPTION 'Only the owner can pay workers.';
  END IF;
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'Amount must be positive.';
  END IF;
  SELECT COALESCE(SUM(amount_minor_units), 0) INTO v_balance
  FROM public.workers_pay_entries
  WHERE customer_id = p_customer;
  IF p_amount > v_balance THEN
    RAISE EXCEPTION 'Amount is more than the workers have earned.';
  END IF;
  v_result := public.pos_add_cash_movement(
    p_customer, p_user,
    public.pos_ensure_shift(p_customer, p_user, NULL),
    'WITHDRAWAL', p_amount,
    COALESCE(NULLIF(p_note, ''), 'Workers'' pay'),
    NULL, p_movement_id, 'WORKERS_PAY');
  INSERT INTO public.workers_pay_entries (
    customer_id, id, kind, source_id, amount_minor_units, note,
    created_by, created_at)
  VALUES (
    p_customer, 'wp:pay:' || (v_result->>'id'), 'PAYOUT',
    v_result->>'id', -p_amount,
    COALESCE(NULLIF(p_note, ''), 'Workers'' pay'), p_user, now())
  ON CONFLICT (customer_id, id) DO NOTHING;
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid(), p_customer, p_user, 'WORKERS_PAID',
    'Paid workers '
      || to_char(p_amount::numeric / 100, 'FM999999990.00') || ' Br', now());
  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.pos_pay_workers(uuid, text, bigint, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_pay_workers(uuid, text, bigint, text, text)
  TO "service_role", "postgres";

-- H1: voiding a workers' pay payout through the owner-approved cash-void
-- flow gives the money back to the ledger (PAYOUT_VOID, positive) and
-- writes the WORKERS_PAY_VOIDED audit row, in the same transaction.
CREATE OR REPLACE FUNCTION public.pos_cash_movement_void_approve(
  p_customer uuid,
  p_actor text,
  p_movement_id text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_payout record;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.pos_users
     WHERE customer_id = p_customer AND id = p_actor AND role = 'OWNER'
  ) THEN
    RAISE EXCEPTION 'Only the owner can do this.';
  END IF;
  UPDATE public.cash_movements
     SET void_status = 'APPROVED', voided_by = p_actor, voided_at = now()
   WHERE customer_id = p_customer AND id = p_movement_id
     AND void_status = 'PENDING';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'This void request is no longer pending.';
  END IF;
  SELECT * INTO v_payout FROM public.cash_movements
   WHERE customer_id = p_customer AND id = p_movement_id
     AND purpose = 'WORKERS_PAY' AND type = 'WITHDRAWAL';
  IF FOUND THEN
    INSERT INTO public.workers_pay_entries (
      customer_id, id, kind, source_id, amount_minor_units, note,
      created_by, created_at)
    VALUES (
      p_customer, 'wp:payvoid:' || p_movement_id, 'PAYOUT_VOID',
      p_movement_id, v_payout.amount_minor_units, v_payout.reason,
      p_actor, now())
    ON CONFLICT (customer_id, id) DO NOTHING;
    INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
    VALUES (gen_random_uuid(), p_customer, p_actor, 'WORKERS_PAY_VOIDED',
      'Workers'' pay payout voided '
        || to_char(v_payout.amount_minor_units::numeric / 100,
                   'FM999999990.00') || ' Br', now());
  END IF;
END;
$function$;
""")

# ===========================================================================
# H2 — the register family (drawer + days + shift sums) with bulk payments
# in full, purpose-aware debits, void_refunds_cash, bulk_order_cash and
# workers_paid.
# ===========================================================================
out.append("""
-- ===========================================================================
-- H2: bulk-order CASH payments count IN FULL (items part + workers part) in
-- every drawer figure, and register-day debits exclude WORKERS_PAY payouts
-- (the drawer total still subtracts every withdrawal). One CREATE per
-- function — never copied twice.
-- ===========================================================================
""")

# drawer_at: 20270120 774-850; only the bulk cash sum changes.
drw = chunk(R3, 774, 850)
drw = replace_all(
    drw,
    """      SELECT SUM(CASE WHEN bp.kind = 'PAYMENT' THEN bp.items_part_minor_units
                 ELSE -bp.items_part_minor_units END)""",
    """      SELECT SUM(CASE WHEN bp.kind = 'PAYMENT' THEN bp.amount_minor_units
                 ELSE -bp.amount_minor_units END)""",
)
out.append("\n".join(drw))

# register_day: 20270120 852-970 with A5 + H2 edits.
rday = chunk(R3, 852, 970)
rday = replace_all(
    rday,
    """    'credit_repayments_cash', COALESCE((
      SELECT SUM(cr.cash_minor_units) FROM public.credit_repayments cr
      WHERE cr.customer_id = p_customer
        AND NOT public.pos_is_demo(p_customer, cr.created_by)
        AND cr.created_at >= v_start AND cr.created_at < v_end), 0),""",
    """    -- A5/Round 4: refund rows of voided sales are not repayments; they
    -- are reported separately (negative).
    'credit_repayments_cash', COALESCE((
      SELECT SUM(cr.cash_minor_units) FROM public.credit_repayments cr
      WHERE cr.customer_id = p_customer
        AND cr.id NOT LIKE 'refund:%'
        AND NOT public.pos_is_demo(p_customer, cr.created_by)
        AND cr.created_at >= v_start AND cr.created_at < v_end), 0),
    'void_refunds_cash', COALESCE((
      SELECT -SUM(cr.cash_minor_units) FROM public.credit_repayments cr
      WHERE cr.customer_id = p_customer
        AND cr.id LIKE 'refund:%'
        AND NOT public.pos_is_demo(p_customer, cr.created_by)
        AND cr.created_at >= v_start AND cr.created_at < v_end), 0),
    -- H2/A5: bulk-order CASH payments count in full (items + workers).
    'bulk_order_cash', COALESCE((
      SELECT SUM(CASE WHEN bp.kind = 'PAYMENT' THEN bp.amount_minor_units
                 ELSE -bp.amount_minor_units END)
      FROM public.bulk_order_payments bp
      WHERE bp.customer_id = p_customer AND bp.method = 'CASH'
        AND bp.created_at >= v_start AND bp.created_at < v_end), 0),
    -- H2: non-voided WORKERS_PAY withdrawals are the day's workers' pay.
    'workers_paid', COALESCE((
      SELECT SUM(cm.amount_minor_units) FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer AND cm.type = 'WITHDRAWAL'
        AND cm.purpose = 'WORKERS_PAY'
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at >= v_start AND cm.created_at < v_end), 0),""",
)
rday = replace_all(
    rday,
    """    'debits_out', COALESCE((
      SELECT SUM(CASE WHEN cm.type IN ('WITHDRAWAL', 'EXPENSE')
                 THEN cm.amount_minor_units ELSE 0 END)
      FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at >= v_start AND cm.created_at < v_end), 0),""",
    """    -- H2: the workers' pay payout is shown separately, not as an expense.
    'debits_out', COALESCE((
      SELECT SUM(CASE WHEN cm.type IN ('WITHDRAWAL', 'EXPENSE')
                 THEN cm.amount_minor_units ELSE 0 END)
      FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer
        AND (cm.purpose IS NULL OR cm.purpose <> 'WORKERS_PAY')
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at >= v_start AND cm.created_at < v_end), 0),""",
)
rday = replace_all(
    rday,
    """    'debits_count', (
      SELECT COUNT(*) FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer
        AND cm.type IN ('WITHDRAWAL', 'EXPENSE')
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at >= v_start AND cm.created_at < v_end),""",
    """    'debits_count', (
      SELECT COUNT(*) FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer
        AND cm.type IN ('WITHDRAWAL', 'EXPENSE')
        AND (cm.purpose IS NULL OR cm.purpose <> 'WORKERS_PAY')
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at >= v_start AND cm.created_at < v_end),""",
)
out.append("\n".join(rday))

# register_days: 20270120 972-1089 with the same A5 + H2 edits.
rdays = chunk(R3, 972, 1089)
rdays = replace_all(
    rdays,
    """      COALESCE((
        SELECT SUM(cr.cash_minor_units) FROM public.credit_repayments cr
        WHERE cr.customer_id = p_customer
          AND NOT public.pos_is_demo(p_customer, cr.created_by)
          AND cr.created_at >= b.day_start AND cr.created_at < b.day_end), 0) AS credit_repayments_cash,""",
    """      COALESCE((
        SELECT SUM(cr.cash_minor_units) FROM public.credit_repayments cr
        WHERE cr.customer_id = p_customer
          AND cr.id NOT LIKE 'refund:%'
          AND NOT public.pos_is_demo(p_customer, cr.created_by)
          AND cr.created_at >= b.day_start AND cr.created_at < b.day_end), 0) AS credit_repayments_cash,
      COALESCE((
        SELECT -SUM(cr.cash_minor_units) FROM public.credit_repayments cr
        WHERE cr.customer_id = p_customer
          AND cr.id LIKE 'refund:%'
          AND NOT public.pos_is_demo(p_customer, cr.created_by)
          AND cr.created_at >= b.day_start AND cr.created_at < b.day_end), 0) AS void_refunds_cash,
      COALESCE((
        SELECT SUM(CASE WHEN bp.kind = 'PAYMENT' THEN bp.amount_minor_units
                   ELSE -bp.amount_minor_units END)
        FROM public.bulk_order_payments bp
        WHERE bp.customer_id = p_customer AND bp.method = 'CASH'
          AND bp.created_at >= b.day_start AND bp.created_at < b.day_end), 0) AS bulk_order_cash,
      COALESCE((
        SELECT SUM(cm.amount_minor_units) FROM public.cash_movements cm
        WHERE cm.customer_id = p_customer AND cm.type = 'WITHDRAWAL'
          AND cm.purpose = 'WORKERS_PAY'
          AND cm.void_status IS DISTINCT FROM 'APPROVED'
          AND NOT public.pos_is_demo(p_customer, cm.user_id)
          AND cm.created_at >= b.day_start AND cm.created_at < b.day_end), 0) AS workers_paid,""",
)
rdays = replace_all(
    rdays,
    """      COALESCE((
        SELECT SUM(CASE WHEN cm.type IN ('WITHDRAWAL', 'EXPENSE')
                   THEN cm.amount_minor_units ELSE 0 END)
        FROM public.cash_movements cm
        WHERE cm.customer_id = p_customer
          AND cm.void_status IS DISTINCT FROM 'APPROVED'
          AND NOT public.pos_is_demo(p_customer, cm.user_id)
          AND cm.created_at >= b.day_start AND cm.created_at < b.day_end), 0) AS debits_out,""",
    """      COALESCE((
        SELECT SUM(CASE WHEN cm.type IN ('WITHDRAWAL', 'EXPENSE')
                   THEN cm.amount_minor_units ELSE 0 END)
        FROM public.cash_movements cm
        WHERE cm.customer_id = p_customer
          AND (cm.purpose IS NULL OR cm.purpose <> 'WORKERS_PAY')
          AND cm.void_status IS DISTINCT FROM 'APPROVED'
          AND NOT public.pos_is_demo(p_customer, cm.user_id)
          AND cm.created_at >= b.day_start AND cm.created_at < b.day_end), 0) AS debits_out,""",
)
rdays = replace_all(
    rdays,
    """      (
        SELECT COUNT(*) FROM public.cash_movements cm
        WHERE cm.customer_id = p_customer
          AND cm.type IN ('WITHDRAWAL', 'EXPENSE')
          AND cm.void_status IS DISTINCT FROM 'APPROVED'
          AND NOT public.pos_is_demo(p_customer, cm.user_id)
          AND cm.created_at >= b.day_start AND cm.created_at < b.day_end) AS debits_count,""",
    """      (
        SELECT COUNT(*) FROM public.cash_movements cm
        WHERE cm.customer_id = p_customer
          AND cm.type IN ('WITHDRAWAL', 'EXPENSE')
          AND (cm.purpose IS NULL OR cm.purpose <> 'WORKERS_PAY')
          AND cm.void_status IS DISTINCT FROM 'APPROVED'
          AND NOT public.pos_is_demo(p_customer, cm.user_id)
          AND cm.created_at >= b.day_start AND cm.created_at < b.day_end) AS debits_count,""",
)
out.append("\n".join(rdays))

# shift_summary: 20270120 1901-2024; bulk sums in full.
ssh = chunk(R3, 1901, 2024)
ssh = replace_all(
    ssh,
    """  -- F2: bulk-order money on this shift moves the drawer by its ITEMS part
  -- only — the workers' price is collected outside the app.
  SELECT COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.items_part_minor_units
                      ELSE -bp.items_part_minor_units END)
             FILTER (WHERE bp.method = 'CASH'), 0),
         COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.items_part_minor_units
                      ELSE -bp.items_part_minor_units END)
             FILTER (WHERE bp.method = 'BANK'), 0)""",
    """  -- H2: bulk-order money on this shift counts IN FULL (items + workers).
  SELECT COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.amount_minor_units
                      ELSE -bp.amount_minor_units END)
             FILTER (WHERE bp.method = 'CASH'), 0),
         COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.amount_minor_units
                      ELSE -bp.amount_minor_units END)
             FILTER (WHERE bp.method = 'BANK'), 0)""",
)
out.append("\n".join(ssh))

# expected_cash: 20270120 2026-2104.
sec = chunk(R3, 2026, 2104)
sec = replace_all(
    sec,
    """  -- F2: bulk-order items parts on this shift, CASH side only — workers'
  -- price never touches the drawer.
  SELECT COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.items_part_minor_units
                      ELSE -bp.items_part_minor_units END), 0) INTO bulk""",
    """  -- H2: bulk-order CASH payments on this shift count IN FULL.
  SELECT COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.amount_minor_units
                      ELSE -bp.amount_minor_units END), 0) INTO bulk""",
)
out.append("\n".join(sec))

# shift_counters: 20270120 2106-2206.
sct = chunk(R3, 2106, 2206)
sct = replace_all(
    sct,
    """  -- F2: the interval view nets bulk-order items parts exactly like
  -- pos_shift_summary — the payment's own created_at decides the window.
  SELECT COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.items_part_minor_units
                      ELSE -bp.items_part_minor_units END)
             FILTER (WHERE bp.method = 'CASH'), 0),
         COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.items_part_minor_units
                      ELSE -bp.items_part_minor_units END)
             FILTER (WHERE bp.method = 'BANK'), 0)""",
    """  -- H2: the interval view nets bulk-order payments IN FULL, exactly like
  -- pos_shift_summary — the payment's own created_at decides the window.
  SELECT COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.amount_minor_units
                      ELSE -bp.amount_minor_units END)
             FILTER (WHERE bp.method = 'CASH'), 0),
         COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.amount_minor_units
                      ELSE -bp.amount_minor_units END)
             FILTER (WHERE bp.method = 'BANK'), 0)""",
)
out.append("\n".join(sct))

# close_shift_unchecked: 20270120 2208-2327.
scs = chunk(R3, 2208, 2327)
scs = replace_all(
    scs,
    """  -- F2: bulk-order CASH items parts on this shift — the same netting
  -- pos_expected_cash applies.
  SELECT COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.items_part_minor_units
                      ELSE -bp.items_part_minor_units END), 0) INTO bulk""",
    """  -- H2: bulk-order CASH payments on this shift count IN FULL — the same
  -- netting pos_expected_cash applies.
  SELECT COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.amount_minor_units
                      ELSE -bp.amount_minor_units END), 0) INTO bulk""",
)
out.append("\n".join(scs))

# grants of the shift family (20270120 2331-2339).
out.append("\n".join(chunk(R3, 2331, 2339)))

# ===========================================================================
# I1 — bulk-order customer list + price list (server)
# ===========================================================================
out.append("""
-- ===========================================================================
-- I1: bulk orders are sold ONLY to customers the owner puts on the
-- bulk-order list; each list customer has a fixed price per item (per
-- BIGGEST unit). Tables are tenant-scoped like sale_revisions; partial
-- UNIQUE indexes keep one live row per customer (and per customer+product).
-- ===========================================================================
CREATE TABLE IF NOT EXISTS public.bulk_customers (
  id             text                     NOT NULL,
  customer_id    uuid                     NOT NULL,
  pos_customer_id text                    NOT NULL,
  added_by       text                     NOT NULL,
  created_at     timestamp with time zone NOT NULL,
  updated_at     timestamp with time zone NOT NULL,
  deleted_at     timestamp with time zone,
  received_at    timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT bulk_customers_pkey PRIMARY KEY (customer_id, id),
  CONSTRAINT bulk_customers_customer_id_fkey FOREIGN KEY (customer_id)
    REFERENCES public.customers(id),
  CONSTRAINT bulk_customers_pos_customer_fkey
    FOREIGN KEY (customer_id, pos_customer_id)
    REFERENCES public.pos_customers(customer_id, id) ON DELETE CASCADE
);

CREATE UNIQUE INDEX IF NOT EXISTS bulk_customers_live_customer
  ON public.bulk_customers (customer_id, pos_customer_id)
  WHERE deleted_at IS NULL;

CREATE TABLE IF NOT EXISTS public.bulk_customer_prices (
  id               text                     NOT NULL,
  customer_id      uuid                     NOT NULL,
  pos_customer_id  text                     NOT NULL,
  product_id       text                     NOT NULL,
  price_minor_units bigint                   NOT NULL
                   CHECK (price_minor_units >= 0),
  updated_by       text                     NOT NULL,
  created_at       timestamp with time zone NOT NULL,
  updated_at       timestamp with time zone NOT NULL,
  deleted_at       timestamp with time zone,
  received_at      timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT bulk_customer_prices_pkey PRIMARY KEY (customer_id, id),
  CONSTRAINT bulk_customer_prices_customer_id_fkey FOREIGN KEY (customer_id)
    REFERENCES public.customers(id),
  CONSTRAINT bulk_customer_prices_pos_customer_fkey
    FOREIGN KEY (customer_id, pos_customer_id)
    REFERENCES public.pos_customers(customer_id, id) ON DELETE CASCADE
);

CREATE UNIQUE INDEX IF NOT EXISTS bulk_customer_prices_live_pair
  ON public.bulk_customer_prices (customer_id, pos_customer_id, product_id)
  WHERE deleted_at IS NULL;

ALTER TABLE public.bulk_customers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bulk_customer_prices ENABLE ROW LEVEL SECURITY;

CREATE TRIGGER touch_received_at
  BEFORE UPDATE ON public.bulk_customers
  FOR EACH ROW
  EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at
  BEFORE UPDATE ON public.bulk_customer_prices
  FOR EACH ROW
  EXECUTE FUNCTION public.pos_touch_received_at();

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE "public"."bulk_customers" TO "service_role";
REVOKE ALL ON TABLE "public"."bulk_customers" FROM "postgres";
GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE "public"."bulk_customers" TO "postgres";
REVOKE ALL ON TABLE "public"."bulk_customers" FROM "anon", "authenticated";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE "public"."bulk_customer_prices" TO "service_role";
REVOKE ALL ON TABLE "public"."bulk_customer_prices" FROM "postgres";
GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE "public"."bulk_customer_prices" TO "postgres";
REVOKE ALL ON TABLE "public"."bulk_customer_prices" FROM "anon", "authenticated";
""")

# pos_bulk_line_price — hand-written per I1.
out.append("""
-- I1: the price a NON-owner's bulk line gets at save time. base = the
-- customer's fixed price per biggest unit when set, else the product's
-- selling price for the line's unit (the pack unit's configured price when
-- one exists, otherwise a proportional share of the biggest-unit price
-- through the unit chain, round half up).
CREATE OR REPLACE FUNCTION public.pos_bulk_line_price(
  p_customer     uuid,
  p_pos_customer text,
  p_product      text,
  p_unit_label   text,
  p_unit_factor  bigint
)
RETURNS bigint
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_product     public.pos_products%ROWTYPE;
  v_factors     bigint[];
  v_biggest     bigint;
  v_factor      bigint;
  v_cust_price  bigint;
  v_packs       jsonb;
  v_n_packs     int := 0;
  v_pack_price  bigint;
  i             int;
BEGIN
  SELECT * INTO v_product FROM public.pos_products
  WHERE customer_id = p_customer AND id = p_product;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: product has not landed yet.';
  END IF;
  v_factors := public.pos_product_unit_factors(p_customer, p_product);
  v_biggest := v_factors[COALESCE(array_length(v_factors, 1), 1)];
  v_factor := COALESCE(NULLIF(p_unit_factor, 0), v_biggest);

  SELECT price_minor_units INTO v_cust_price
  FROM public.bulk_customer_prices
  WHERE customer_id = p_customer AND pos_customer_id = p_pos_customer
    AND product_id = p_product AND deleted_at IS NULL;

  IF v_cust_price IS NOT NULL THEN
    -- The customer's fixed price is per BIGGEST unit; smaller units scale
    -- through the chain (round half up), the biggest unit is exact.
    IF v_factor = v_biggest THEN
      RETURN v_cust_price;
    END IF;
    RETURN FLOOR((v_cust_price::numeric * v_factor * 2 + v_biggest)
                 / (v_biggest * 2));
  END IF;

  v_packs := NULLIF(v_product.pack_units_json, '')::jsonb;
  IF v_packs IS NOT NULL AND jsonb_typeof(v_packs) = 'array' THEN
    v_n_packs := jsonb_array_length(v_packs);
  END IF;
  IF v_factor = v_biggest THEN
    RETURN v_product.selling_price_minor_units;
  END IF;
  -- The pack unit's configured price for this label, when one exists.
  FOR i IN 0 .. v_n_packs - 1 LOOP
    IF v_packs->i->>'label' = p_unit_label
       AND jsonb_typeof(v_packs->i->'price_minor_units') = 'number' THEN
      RETURN (v_packs->i->>'price_minor_units')::bigint;
    END IF;
  END LOOP;
  IF v_biggest <= 0 THEN
    RETURN 0;
  END IF;
  RETURN FLOOR((v_product.selling_price_minor_units::numeric * v_factor * 2
                + v_biggest) / (v_biggest * 2));
END;
$function$;

REVOKE ALL ON FUNCTION public.pos_bulk_line_price(uuid, text, text, text, bigint)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_line_price(uuid, text, text, text, bigint)
  TO "service_role", "postgres";
""")

# ===========================================================================
# I2 — remove the Check step (server)
# ===========================================================================
out.append("""
-- ===========================================================================
-- I2: the Check step is REMOVED. Created -> Paid -> Released -> Loading ->
-- Finished. mark_paid_step stamps checked_at and the line costs itself.
-- ===========================================================================
DROP FUNCTION public.pos_bulk_order_check(uuid, text, text);
DROP FUNCTION public.pos_bulk_order_uncheck(uuid, text, text);

CREATE OR REPLACE FUNCTION public.pos_bulk_order_mark_paid_step(
  p_customer uuid,
  p_actor text,
  p_order_id text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_payload jsonb;
BEGIN
  IF NOT public.pos_bulk_order_is_owner(p_customer, p_actor) THEN
    RAISE EXCEPTION 'Only an active owner can do this.';
  END IF;
  v_payload := public.pos_bulk_order_payload(p_customer, p_order_id);
  IF v_payload IS NULL THEN
    RAISE EXCEPTION 'Bulk order not found.';
  END IF;
  IF v_payload->'bulk_order'->>'paid_step_at' IS NOT NULL THEN
    RAISE EXCEPTION 'This order is already marked paid.';
  END IF;
  IF v_payload->'bulk_order'->>'checked_at' IS NULL THEN
    v_payload := jsonb_set(
      jsonb_set(v_payload, '{bulk_order,checked_at}', to_jsonb(now())),
      '{bulk_order,checked_by}', to_jsonb(p_actor));
  END IF;
  v_payload := jsonb_set(
    jsonb_set(v_payload, '{bulk_order,paid_step_at}', to_jsonb(now())),
    '{bulk_order,paid_step_by}', to_jsonb(p_actor));
  PERFORM public.pos_bulk_order_save_core(
    p_customer, p_actor, v_payload, false);
END;
$function$;

REVOKE ALL ON FUNCTION public.pos_bulk_order_mark_paid_step(uuid, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_mark_paid_step(uuid, text, text)
  TO "service_role", "postgres";
""")

# release: 20270118 1283-1312 + the "paid first" guard.
rel = chunk(B18, 1283, 1312)
rel = replace_all(
    rel,
    """  v_payload := public.pos_bulk_order_payload(p_customer, p_order_id);
  IF v_payload IS NULL THEN
    RAISE EXCEPTION 'Bulk order not found.';
  END IF;
  v_payload := jsonb_set(""",
    """  v_payload := public.pos_bulk_order_payload(p_customer, p_order_id);
  IF v_payload IS NULL THEN
    RAISE EXCEPTION 'Bulk order not found.';
  END IF;
  -- I2: Released requires the Paid step (Create -> Paid -> Released).
  IF v_payload->'bulk_order'->>'paid_step_at' IS NULL THEN
    RAISE EXCEPTION 'Mark the order paid first.';
  END IF;
  v_payload := jsonb_set(""",
)
out.append("\n".join(rel))

# save_core: 20270120 1227-1617 (1617 closes the GRANT continuation) with
# the I1/I2 edits.
sc = chunk(R3, 1227, 1617)

# (1) EDIT branch: release requires the Paid step (covers the sync path).
sc = replace_all(
    sc,
    """  UPDATE public.bulk_orders SET
    pos_customer_id = v_pos_customer,""",
    """  -- I2: an edit that releases requires the Paid step.
  IF v_existing.released_at IS NULL AND v_released_at IS NOT NULL
     AND COALESCE(v_existing.paid_step_at, v_paid_step_at) IS NULL THEN
    RAISE EXCEPTION 'Mark the order paid first.';
  END IF;

  UPDATE public.bulk_orders SET
    pos_customer_id = v_pos_customer,""",
)

# (2) CREATE branch: the customer must be on the bulk-order list.
sc = replace_all(
    sc,
    """    IF NOT EXISTS (
      SELECT 1 FROM public.pos_customers pc
      WHERE pc.customer_id = p_customer AND pc.id = v_pos_customer
        AND pc.deleted_at IS NULL) THEN
      RAISE EXCEPTION 'Bulk order customer has not landed.';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.stores st
      WHERE st.customer_id = p_customer AND st.id = v_store
        AND st.deleted_at IS NULL) THEN
      RAISE EXCEPTION 'Bulk order store has not landed.';
    END IF;""",
    """    IF NOT EXISTS (
      SELECT 1 FROM public.pos_customers pc
      WHERE pc.customer_id = p_customer AND pc.id = v_pos_customer
        AND pc.deleted_at IS NULL) THEN
      RAISE EXCEPTION 'Bulk order customer has not landed.';
    END IF;
    -- I1: bulk orders are sold only to customers on the bulk-order list.
    IF NOT EXISTS (
      SELECT 1 FROM public.bulk_customers bc
      WHERE bc.customer_id = p_customer
        AND bc.pos_customer_id = v_pos_customer
        AND bc.deleted_at IS NULL) THEN
      RAISE EXCEPTION 'This customer is not on the bulk-order list.';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.stores st
      WHERE st.customer_id = p_customer AND st.id = v_store
        AND st.deleted_at IS NULL) THEN
      RAISE EXCEPTION 'Bulk order store has not landed.';
    END IF;""",
)

# (3) the cashier price rule in the three payload price sites.
FORCED_PRICE_INSERT = """        CASE WHEN v_owner
             THEN COALESCE((v_line->>'unit_price_minor_units')::bigint, 0)
             ELSE public.pos_bulk_line_price(p_customer, v_pos_customer,
                  v_line->>'product_id', v_line->>'unit_label',
                  COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000))
        END,"""
sc = replace_all(
    sc,
    "        COALESCE((v_line->>'unit_price_minor_units')::bigint, 0),",
    FORCED_PRICE_INSERT,
)
sc = replace_all(
    sc,
    """      unit_price_minor_units = COALESCE(
        (v_line->>'unit_price_minor_units')::bigint,
        v_lrow.unit_price_minor_units),""",
    """      unit_price_minor_units = CASE WHEN v_owner
        THEN COALESCE((v_line->>'unit_price_minor_units')::bigint,
                      v_lrow.unit_price_minor_units)
        ELSE public.pos_bulk_line_price(p_customer, v_pos_customer,
             v_line->>'product_id', v_line->>'unit_label',
             COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000))
        END,""",
)
out.append("\n".join(sc))

# ===========================================================================
# footer
# ===========================================================================
out.append("""
-- ======================== end of 20270121 round 4 ==========================
""")

OUT.write_text("\n".join(out) + "\n", encoding="utf-8")
print(f"wrote {OUT} ({OUT.stat().st_size} bytes, "
      f"{len(OUT.read_text().splitlines())} lines)")

