-- ROUND 4 DATA (schema v51 server side). One file, every Round 4 server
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


-- ===========================================================================
-- A10: the item detail screen filters P&L by product. Old signatures are
-- dropped first: Postgres cannot add a parameter in place.
-- ===========================================================================
DROP FUNCTION IF EXISTS public.pos_report_profit_by_day(
  uuid, text, timestamp with time zone, timestamp with time zone);
DROP FUNCTION IF EXISTS public.pos_report_item_profit(
  uuid, text, timestamp with time zone, timestamp with time zone, integer, text);

CREATE OR REPLACE FUNCTION public.pos_report_profit_by_day(
  p_customer uuid,
  p_user     text,
  p_start    timestamp with time zone,
  p_end      timestamp with time zone,
  p_product_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_started timestamp with time zone;
  v_out     jsonb;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_user, 'reports');
  PERFORM public.pos_require_feature(p_customer, p_user, 'cost_profit');

  SELECT started_at INTO v_started FROM public.pos_cost_tracking LIMIT 1;

  WITH revenue AS (
    SELECT ((r.occurred_at AT TIME ZONE 'Africa/Addis_Ababa')::date)::text
             AS day,
           r.sale_id,
           r.revenue_minor,
           r.cost_minor,
           r.has_cost,
           r.tracked
    FROM public.pos_report_sale_revenue_lines(
           p_customer, p_start, p_end, p_product_id) r
  ),
  revenue_day AS (
    SELECT day,
           count(DISTINCT sale_id) AS sales_count,
           COALESCE(SUM(revenue_minor), 0) AS revenue,
           COALESCE(SUM(cost_minor) FILTER (WHERE tracked AND has_cost),
                    0) AS cost,
           COALESCE(SUM(CASE WHEN tracked AND has_cost
                             THEN revenue_minor - cost_minor ELSE 0 END),
                    0) AS gross,
           COALESCE(SUM(CASE WHEN tracked AND has_cost
                             THEN revenue_minor ELSE 0 END), 0) AS costed
    FROM revenue
    GROUP BY day
  ),
  loss_day AS (
    SELECT l.day, COALESCE(SUM(l.loss_minor), 0) AS loss
    FROM public.pos_report_stock_loss_totals(
           p_customer, p_start, p_end, p_product_id) l
    GROUP BY l.day
  ),
  days AS (
    SELECT day FROM revenue_day
    UNION
    SELECT day FROM loss_day
  )
  SELECT jsonb_agg(
           jsonb_build_object(
             'day', d.day,
             'revenue_minor', COALESCE(rd.revenue, 0),
             'cost_minor',
               CASE WHEN day_tracked THEN to_jsonb(COALESCE(rd.cost, 0)) END,
             'gross_profit_minor',
               CASE WHEN day_tracked THEN to_jsonb(COALESCE(rd.gross, 0)) END,
             'stock_loss_minor', COALESCE(ld.loss, 0),
             'net_profit_minor',
               CASE WHEN day_tracked
                    THEN to_jsonb(COALESCE(rd.gross, 0)
                                  - COALESCE(ld.loss, 0)) END,
             'margin_basis_points',
               CASE WHEN day_tracked AND COALESCE(rd.costed, 0) > 0
                    THEN to_jsonb(round(COALESCE(rd.gross, 0)::numeric * 10000
                                        / rd.costed)::bigint) END,
             'sales_count', COALESCE(rd.sales_count, 0)
           )
           ORDER BY d.day
         )
    INTO v_out
    FROM days d
    LEFT JOIN revenue_day rd ON rd.day = d.day
    LEFT JOIN loss_day ld ON ld.day = d.day
    CROSS JOIN LATERAL (
      SELECT v_started IS NOT NULL
             AND ((d.day::date + 1)::timestamp
                  AT TIME ZONE 'Africa/Addis_Ababa') > v_started
             AS day_tracked
    ) t;

  RETURN COALESCE(v_out, '[]'::jsonb);
END;
$$;

REVOKE ALL ON FUNCTION public.pos_report_profit_by_day(
  uuid, text, timestamp with time zone, timestamp with time zone, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_report_profit_by_day(
  uuid, text, timestamp with time zone, timestamp with time zone, text)
  TO "service_role", "postgres";

CREATE OR REPLACE FUNCTION public.pos_report_item_profit(
  p_customer uuid,
  p_user     text,
  p_start    timestamp with time zone,
  p_end      timestamp with time zone,
  p_limit    integer DEFAULT 50,
  p_sort     text DEFAULT 'revenue',
  p_product_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_out jsonb;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_user, 'reports');
  PERFORM public.pos_require_feature(p_customer, p_user, 'cost_profit');

  WITH revenue AS (
    SELECT r.product_id,
           r.product_name,
           r.occurred_at,
           r.qty_milli,
           r.revenue_minor,
           r.cost_minor,
           r.has_cost,
           r.tracked
    FROM public.pos_report_sale_revenue_lines(
           p_customer, p_start, p_end, p_product_id) r
  ),
  items AS (
    SELECT product_id,
           (array_agg(product_name ORDER BY occurred_at DESC))[1]
             AS product_name,
           COALESCE(SUM(qty_milli), 0) AS qty_milliunits,
           COALESCE(SUM(revenue_minor), 0) AS revenue,
           COALESCE(SUM(cost_minor) FILTER (WHERE tracked AND has_cost),
                    0) AS cost,
           COALESCE(SUM(CASE WHEN tracked AND has_cost
                             THEN revenue_minor - cost_minor ELSE 0 END),
                    0) AS profit,
           COALESCE(SUM(CASE WHEN tracked AND has_cost
                             THEN revenue_minor ELSE 0 END), 0) AS costed,
           COUNT(*) FILTER (WHERE tracked AND has_cost) AS costed_lines
    FROM revenue
    GROUP BY product_id
  )
  SELECT COALESCE(jsonb_agg(item), '[]'::jsonb)
    INTO v_out
  FROM (
    SELECT jsonb_build_object(
             'product_id', i.product_id,
             'product_name', i.product_name,
             'qty_milliunits', i.qty_milliunits,
             'revenue_minor', i.revenue,
             'cost_minor', CASE WHEN i.costed_lines > 0
                                THEN to_jsonb(i.cost) END,
             'profit_minor', CASE WHEN i.costed_lines > 0
                                  THEN to_jsonb(i.profit) END,
             'margin_basis_points', CASE WHEN i.costed_lines > 0
                                          AND i.costed > 0
                                         THEN to_jsonb(round(i.profit::numeric
                                                * 10000 / i.costed)::bigint) END
           ) AS item,
           i.product_id,
           i.qty_milliunits,
           i.revenue,
           i.profit,
           i.product_name
    FROM items i
    ORDER BY
      CASE WHEN p_sort = 'name' THEN lower(i.product_name) END ASC NULLS LAST,
      CASE WHEN p_sort = 'quantity' THEN i.qty_milliunits END DESC NULLS LAST,
      CASE WHEN p_sort = 'profit' THEN i.profit END DESC NULLS LAST,
      CASE WHEN p_sort IS NULL OR p_sort NOT IN ('name', 'quantity', 'profit')
           THEN i.revenue END DESC NULLS LAST,
      i.product_id ASC
    LIMIT GREATEST(COALESCE(p_limit, 50), 0)
  ) ordered;

  RETURN COALESCE(v_out, '[]'::jsonb);
END;
$$;

REVOKE ALL ON FUNCTION public.pos_report_item_profit(
  uuid, text, timestamp with time zone, timestamp with time zone, integer, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_report_item_profit(
  uuid, text, timestamp with time zone, timestamp with time zone, integer, text, text)
  TO "service_role", "postgres";


-- ===========================================================================
-- A11: revenue counts on the sale day INCLUDING credit, and checked bulk
-- orders in the range are revenue and sales too (items total only; the
-- workers' price is not revenue). Same signatures (CREATE OR REPLACE).
-- ===========================================================================

CREATE OR REPLACE FUNCTION public.pos_sales_totals (
  p_customer uuid,
  p_start    timestamp with time zone,
  p_end      timestamp with time zone
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
DECLARE res jsonb;
  v_bulk_revenue bigint := 0;
  v_bulk_count   bigint := 0;
BEGIN
  SELECT jsonb_build_object(
    -- A11: the header total is the revenue, whatever tender mix it
    -- carries (credit included).
    'revenue', COALESCE(sum(CASE WHEN status = 'COMPLETED'
      THEN total_minor_units ELSE 0 END), 0),
    'sales_count', COALESCE(count(*) FILTER (WHERE status = 'COMPLETED'), 0),
    'cash_revenue', COALESCE(sum(CASE WHEN status = 'COMPLETED' THEN
      COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'CASH'),
        CASE WHEN payment_method = 'CASH'
             THEN total_minor_units ELSE 0 END)
      ELSE 0 END), 0),
    'bank_revenue', COALESCE(sum(CASE WHEN status = 'COMPLETED' THEN
      COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'BANK'),
        CASE WHEN payment_method = 'BANK'
             THEN total_minor_units ELSE 0 END)
      ELSE 0 END), 0),
    'void_count', COALESCE(count(*) FILTER (WHERE status = 'VOIDED'), 0),
    'pending_void_requests', (
      SELECT count(*) FROM public.void_requests vr
        JOIN public.sales s2 ON s2.customer_id = vr.customer_id AND s2.id = vr.sale_id
        WHERE vr.customer_id = p_customer AND vr.status = 'PENDING'
          AND NOT public.pos_is_demo(p_customer, s2.cashier_id)
          AND (p_start IS NULL OR s2.created_at >= p_start)
          AND (p_end IS NULL OR s2.created_at < p_end)
    )
  ) INTO res
  FROM public.sales
  WHERE customer_id = p_customer AND status IN ('COMPLETED', 'VOIDED')
    AND NOT public.pos_is_demo(p_customer, cashier_id)
    AND (p_start IS NULL OR created_at >= p_start)
    AND (p_end IS NULL OR created_at < p_end);
  -- A11: checked bulk orders in the range add their items total to the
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
$function$;
CREATE OR REPLACE FUNCTION public.pos_revenue_trend (
  p_customer uuid,
  p_start    timestamp with time zone,
  p_end      timestamp with time zone
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
DECLARE res jsonb;
BEGIN
  SELECT COALESCE(jsonb_agg(t ORDER BY t.day), '[]'::jsonb) INTO res FROM (
    SELECT ((s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date)::text AS day,
           count(*)::int AS count,
           COALESCE(sum(s.total_minor_units), 0)::bigint AS total
    FROM public.sales s
    WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'
      AND NOT public.pos_is_demo(p_customer, s.cashier_id)
      AND (p_start IS NULL OR s.created_at >= p_start)
      AND (p_end IS NULL OR s.created_at < p_end)
    GROUP BY 1
  ) t;
  RETURN res;
END;
$function$;

REVOKE ALL ON FUNCTION public.pos_sales_totals(uuid, timestamp with time zone, timestamp with time zone) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_sales_totals(uuid, timestamp with time zone, timestamp with time zone) TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_revenue_trend(uuid, timestamp with time zone, timestamp with time zone) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_revenue_trend(uuid, timestamp with time zone, timestamp with time zone) TO "service_role", "postgres";


-- ===========================================================================
-- B2: a checked bulk order's unpaid balance (items + workers' price) is the
-- customer's credit debt, and payments subtract the FULL amount_minor_units
-- instead of the items part. Copy of 20270118 lines 2447-2540.
-- ===========================================================================

CREATE OR REPLACE FUNCTION public.pos_credit_customer_balances(
  p_customer uuid
)
RETURNS TABLE (
  pos_customer_id          text,
  debt_minor_units         bigint,
  repaid_minor_units       bigint,
  outstanding_minor_units  bigint
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  WITH debt AS (
    SELECT s.credit_customer_id AS pos_customer_id,
           SUM(COALESCE(
             (SELECT SUM(sp.amount_minor_units)
              FROM public.sale_payments sp
              WHERE sp.customer_id = s.customer_id
                AND sp.sale_id = s.id
                AND sp.method = 'LOAN'),
             CASE WHEN s.payment_method = 'LOAN'
                  THEN s.total_minor_units ELSE 0 END)
           ) AS debt
    FROM public.sales s
    WHERE s.customer_id = p_customer
      AND s.credit_customer_id IS NOT NULL
      AND s.status = 'COMPLETED'
    GROUP BY s.credit_customer_id
  ),
  credited AS (
    SELECT s.credit_customer_id AS pos_customer_id,
           SUM(pk.refund_minor_units)::bigint AS credited
    FROM public.sale_pickups pk
    JOIN public.sales s
      ON s.customer_id = pk.customer_id AND s.id = pk.sale_id
    WHERE pk.customer_id = p_customer
      AND pk.kind = 'CANCEL' AND pk.refund_method = 'LOAN'
      AND s.status = 'COMPLETED'
    GROUP BY s.credit_customer_id
  ),
  repaid AS (
    SELECT r.pos_customer_id,
           SUM(CASE WHEN public.pos_is_demo(p_customer, r.created_by) THEN 0
                    ELSE r.cash_minor_units + r.bank_minor_units END) AS repaid
    FROM public.credit_repayments r
    WHERE r.customer_id = p_customer
    GROUP BY r.pos_customer_id
  ),
  -- B2/Round 4: a CHECKED bulk order's unpaid balance (items + workers'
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
           ) AS debt
    FROM public.bulk_orders o
    WHERE o.customer_id = p_customer AND o.checked_at IS NOT NULL
    GROUP BY o.pos_customer_id
  ),
  keys AS (
    SELECT pos_customer_id FROM debt
    UNION SELECT pos_customer_id FROM credited
    UNION SELECT pos_customer_id FROM repaid
    UNION SELECT pos_customer_id FROM bulk
  )
  SELECT k.pos_customer_id AS pos_customer_id,
         COALESCE(d.debt, 0) - COALESCE(c.credited, 0)
           + COALESCE(b.debt, 0) AS debt_minor_units,
         COALESCE(r.repaid, 0) AS repaid_minor_units,
         COALESCE(d.debt, 0) - COALESCE(c.credited, 0)
           + COALESCE(b.debt, 0)
           - COALESCE(r.repaid, 0) AS outstanding_minor_units
  FROM keys k
  LEFT JOIN debt d ON d.pos_customer_id = k.pos_customer_id
  LEFT JOIN credited c ON c.pos_customer_id = k.pos_customer_id
  LEFT JOIN repaid r ON r.pos_customer_id = k.pos_customer_id
  LEFT JOIN bulk b ON b.pos_customer_id = k.pos_customer_id;
$$;

REVOKE ALL ON FUNCTION public.pos_credit_customer_balances(uuid)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_credit_customer_balances(uuid)
  TO "service_role", "postgres";

-- ===========================================================================
-- E2. Remove Money tracking (finance) COMPLETELY: app, sync, local database
-- and server — "as if the feature never existed".
-- ===========================================================================


-- --- E2 step 2: purge the money-tracking data -------------------------------
DELETE FROM public.sync_mirror
 WHERE entity_type IN ('finance_category', 'finance_entry');
DELETE FROM public.pos_audit_logs WHERE action LIKE 'FINANCE%';
UPDATE public.pos_users
   SET permissions = permissions - 'finance'
 WHERE permissions ? 'finance';
-- actor_grants has no permissions column (grants resolve live permissions
-- from pos_users), so guard the strip for schemas that do carry one.
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
     WHERE table_schema = 'public' AND table_name = 'actor_grants'
       AND column_name = 'permissions'
  ) THEN
    UPDATE public.actor_grants
       SET permissions = permissions - 'finance'
     WHERE permissions ? 'finance';
  END IF;
END $$;


-- --- E2 step 3c: demo-ledger functions without the finance link -------------
-- Copy of 20261030 lines 1226-1344 / 881-947; the three-line
-- source_finance_entry_id condition is deleted from each.

CREATE OR REPLACE FUNCTION public.pos_purge_demo_ledger()
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
DECLARE
  r          RECORD;
  c          uuid;
  v_tenants  bigint := 0;
  v_items    bigint := 0;
  v_voids    bigint := 0;
  v_sales    bigint := 0;
  v_moves    bigint := 0;
  v_shifts   bigint := 0;
  n          bigint := 0;
  kept       bigint := 0;
  t_items    bigint := 0;
  t_voids    bigint := 0;
  t_sales    bigint := 0;
  t_moves    bigint := 0;
  t_shifts   bigint := 0;
  t_kept     bigint := 0;
BEGIN
  FOR r IN SELECT DISTINCT customer_id FROM public.pos_users WHERE is_demo LOOP
    c := r.customer_id;
    v_tenants := v_tenants + 1;
    t_items := 0; t_voids := 0; t_sales := 0;
    t_moves := 0; t_shifts := 0; t_kept := 0;

    INSERT INTO public.demo_purge_rows (purge_customer, entity, row_id, data)
    SELECT c, 'sale_items', i.id, to_jsonb(i) FROM public.sale_items i
    WHERE i.customer_id = c
      AND EXISTS (SELECT 1 FROM public.sales s
                  WHERE s.customer_id = i.customer_id AND s.id = i.sale_id
                    AND public.pos_is_demo(c, s.cashier_id));

    DELETE FROM public.sale_items i
    WHERE i.customer_id = c
      AND EXISTS (SELECT 1 FROM public.demo_purge_rows p
                  WHERE p.purge_customer = c AND p.entity = 'sale_items'
                    AND p.row_id = i.id);
    GET DIAGNOSTICS n = ROW_COUNT; t_items := n; v_items := v_items + n;

    INSERT INTO public.demo_purge_rows (purge_customer, entity, row_id, data)
    SELECT c, 'void_request', vr.id, to_jsonb(vr) FROM public.void_requests vr
    WHERE vr.customer_id = c AND public.pos_is_demo(c, vr.requested_by);

    DELETE FROM public.void_requests vr
    WHERE vr.customer_id = c
      AND EXISTS (SELECT 1 FROM public.demo_purge_rows p
                  WHERE p.purge_customer = c AND p.entity = 'void_request'
                    AND p.row_id = vr.id);
    GET DIAGNOSTICS n = ROW_COUNT; t_voids := n; v_voids := v_voids + n;

    INSERT INTO public.demo_purge_rows (purge_customer, entity, row_id, data)
    SELECT c, 'cash_movement', m.id, to_jsonb(m) FROM public.cash_movements m
    WHERE m.customer_id = c AND public.pos_is_demo(c, m.user_id)
      -- A deposit that pays a real person's collection stays in the ledger even
      -- though a demo hand rang it in: removing it would break the pair.
      AND m.purpose IS NULL;

    DELETE FROM public.cash_movements m
    WHERE m.customer_id = c
      AND EXISTS (SELECT 1 FROM public.demo_purge_rows p
                  WHERE p.purge_customer = c AND p.entity = 'cash_movement'
                    AND p.row_id = m.id);
    GET DIAGNOSTICS n = ROW_COUNT; t_moves := n; v_moves := v_moves + n;

    SELECT count(*) INTO n FROM public.cash_movements m
    WHERE m.customer_id = c AND public.pos_is_demo(c, m.user_id);
    t_kept := n; kept := kept + n;

    INSERT INTO public.demo_purge_rows (purge_customer, entity, row_id, data)
    SELECT c, 'sale', s.id, to_jsonb(s) FROM public.sales s
    WHERE s.customer_id = c AND public.pos_is_demo(c, s.cashier_id);

    DELETE FROM public.sales s
    WHERE s.customer_id = c
      AND EXISTS (SELECT 1 FROM public.demo_purge_rows p
                  WHERE p.purge_customer = c AND p.entity = 'sale'
                    AND p.row_id = s.id);
    GET DIAGNOSTICS n = ROW_COUNT; t_sales := n; v_sales := v_sales + n;

    INSERT INTO public.demo_purge_rows (purge_customer, entity, row_id, data)
    SELECT c, 'shift', h.id, to_jsonb(h) FROM public.shifts h
    WHERE h.customer_id = c AND public.pos_is_demo(c, h.cashier_id);

    DELETE FROM public.shifts h
    WHERE h.customer_id = c
      AND EXISTS (SELECT 1 FROM public.demo_purge_rows p
                  WHERE p.purge_customer = c AND p.entity = 'shift'
                    AND p.row_id = h.id);
    GET DIAGNOSTICS n = ROW_COUNT; t_shifts := n; v_shifts := v_shifts + n;

    INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
    VALUES (gen_random_uuid(), c, NULL, 'DEMO_LEDGER_PURGED',
      'Removed ' || t_sales || ' training sales, ' || t_items || ' line items, '
      || t_moves || ' cash movements, ' || t_shifts || ' shifts, ' || t_voids
      || ' void requests; ' || t_kept || ' demo movements kept on purpose.', now());
  END LOOP;

  RETURN jsonb_build_object(
    'tenants', v_tenants, 'sales', v_sales, 'sale_items', v_items,
    'void_requests', v_voids, 'cash_movements', v_moves,
    'shifts', v_shifts, 'kept_demo_movements', kept);
END;
$function$;

GRANT EXECUTE ON FUNCTION "public"."pos_purge_demo_ledger"() TO "service_role";

REVOKE ALL ON FUNCTION "public"."pos_purge_demo_ledger"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."pos_purge_demo_ledger"() TO "postgres";

REVOKE ALL ON FUNCTION "public"."pos_purge_demo_ledger"() FROM PUBLIC, "anon", "authenticated";
CREATE OR REPLACE FUNCTION public.pos_demo_ledger_report()
  RETURNS TABLE (
    tenant  text,
    what    text,
    n_rows  bigint,
    n_units bigint
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
DECLARE
  r RECORD;
  c uuid;
BEGIN
  FOR r IN SELECT DISTINCT customer_id FROM public.pos_users WHERE is_demo LOOP
    c := r.customer_id;
    tenant := left(c::text, 8);

    what := 'sales';
    SELECT count(*), COALESCE(sum(total_minor_units), 0) INTO n_rows, n_units
    FROM public.sales s
    WHERE s.customer_id = c AND public.pos_is_demo(c, s.cashier_id);
    RETURN NEXT;

    what := 'sale_items';
    SELECT count(*) INTO n_rows FROM public.sale_items i
    WHERE i.customer_id = c
      AND EXISTS (SELECT 1 FROM public.sales s
                  WHERE s.customer_id = i.customer_id AND s.id = i.sale_id
                    AND public.pos_is_demo(c, s.cashier_id));
    n_units := 0;
    RETURN NEXT;

    what := 'void_requests';
    SELECT count(*) INTO n_rows FROM public.void_requests vr
    WHERE vr.customer_id = c AND public.pos_is_demo(c, vr.requested_by);
    n_units := 0;
    RETURN NEXT;

    what := 'cash_movements';
    SELECT count(*), COALESCE(sum(amount_minor_units), 0) INTO n_rows, n_units
    FROM public.cash_movements m
    WHERE m.customer_id = c AND public.pos_is_demo(c, m.user_id);
    RETURN NEXT;

    what := 'shifts';
    SELECT count(*) INTO n_rows FROM public.shifts h
    WHERE h.customer_id = c AND public.pos_is_demo(c, h.cashier_id);
    n_units := 0;
    RETURN NEXT;
  END LOOP;
END;
$function$;

GRANT EXECUTE ON FUNCTION "public"."pos_demo_ledger_report"() TO "service_role";

REVOKE ALL ON FUNCTION "public"."pos_demo_ledger_report"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."pos_demo_ledger_report"() TO "postgres";

REVOKE ALL ON FUNCTION "public"."pos_demo_ledger_report"() FROM PUBLIC, "anon", "authenticated";

-- --- E2 step 3b: cash movements — p_source_finance_entry_id becomes
-- --- p_purpose ('WORKERS_PAY' for workers' pay payouts, H1).
-- ===========================================================================
DROP FUNCTION public.pos_add_cash_movement(uuid, text, text, text, bigint, text, text, text, text);
DROP FUNCTION public.pos_add_cash_movement_unchecked(uuid, text, text, text, bigint, text, text, text, text);

CREATE OR REPLACE FUNCTION public.pos_add_cash_movement(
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
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_user, 'register');
  RETURN public.pos_add_cash_movement_unchecked(
    p_customer, p_user, p_shift_id, p_type, p_amount, p_reason, p_photo,
    p_movement_id, p_purpose);
END;
$function$;
GRANT EXECUTE ON FUNCTION public.pos_add_cash_movement(
  uuid, text, text, text, bigint, text, text, text, text)
  TO "service_role";
REVOKE ALL ON FUNCTION public.pos_add_cash_movement(
  uuid, text, text, text, bigint, text, text, text, text)
  FROM PUBLIC, "anon", "authenticated";
REVOKE ALL ON FUNCTION public.pos_add_cash_movement(
  uuid, text, text, text, bigint, text, text, text, text)
  FROM "postgres";
GRANT EXECUTE ON FUNCTION public.pos_add_cash_movement(
  uuid, text, text, text, bigint, text, text, text, text)
  TO "postgres";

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


-- --- E2 step 4: DROP the finance and legacy-reversal functions --------------
DROP FUNCTION IF EXISTS public.pos_complete_finance(uuid, text, text);
DROP FUNCTION IF EXISTS public.pos_complete_finance_unchecked(uuid, text, text);
DROP FUNCTION IF EXISTS public.pos_delete_finance_category(uuid, text, text);
DROP FUNCTION IF EXISTS public.pos_delete_finance_category_unchecked(uuid, text, text);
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

CREATE OR REPLACE FUNCTION public.pos_sync_apply_inventory_base(
  p_customer            uuid,
  p_limit               integer,
  p_device_fingerprint  text
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
DECLARE
  rec              record;
  applied          int := 0;
  rejected         int := 0;
  deferred         int := 0;
  retryable        int := 0;
  left_over        int := 0;
  s                jsonb;
  sp               jsonb;
  c                jsonb;
  r                jsonb;
  items            jsonb;
  shift_id         text;
  device           text;
  mv               jsonb;
  vr               jsonb;
  us               jsonb;
  pr               jsonb;
  fc               jsonb;
  fe               jsonb;
  pk               jsonb;
  pi               jsonb;
  pc               jsonb;
  bo               jsonb;
  bt               jsonb;
  bp               jsonb;
  bc               jsonb;
  bcp              jsonb;
  wp               jsonb;
  sale_row         record;
  cat_row          record;
  user_row         record;
  pl_row           text;
  perms            jsonb;
  skipped          int := 0;
  v_actor_id       text;
  v_actor_role     text;
  v_actor_perms    jsonb;
  v_actor_can_costs boolean;
  v_existing_role  text;
  v_entry_status   text;
  v_new_active     bool;
  v_new_deleted    timestamptz;
  v_defer_reason   text;
  v_product_updated_at timestamptz;
  v_created_id     text;
  v_created_role   text;
  v_created_perms  jsonb;
  v_completer_id   text;
  v_completer_role text;
  v_completer_perms jsonb;
  v_deleter_id     text;
  v_deleter_role   text;
  v_deleter_perms  jsonb;
  v_req_status     text;
  v_want_complete  boolean;
  v_want_delete    boolean;
  v_legacy_count   int;
  st               jsonb;
  si               jsonb;
  pimg             jsonb;
  so               jsonb;
  sup              jsonb;
  po               jsonb;
  pol              jsonb;
  rc               jsonb;
  dp               jsonb;
  v_ord_status     text;
  v_row_count      int;
  v_sale_result    jsonb;
  v_move_result    jsonb;
  v_business_at    timestamptz;
BEGIN
  FOR rec IN
    SELECT entity_type, entity_id, operation, device_id, payload,
           actor_grant_hash, actor_grant_hashes
    FROM public.sync_mirror
    WHERE customer_id = p_customer AND apply_status = 'PENDING'
    -- Parents before children, whatever order they arrived in.
    ORDER BY CASE entity_type
        WHEN 'user'              THEN 0
        WHEN 'product'           THEN 1
        WHEN 'product_category'  THEN 1
        WHEN 'shop_profile'      THEN 2
        WHEN 'store'             THEN 2
        WHEN 'product_image'     THEN 3
        WHEN 'store_inventory'   THEN 4
        WHEN 'pos_customer'       THEN 4
        WHEN 'supplier'          THEN 4
        WHEN 'purchase_order'    THEN 5
        WHEN 'stock_operation'   THEN 5
        WHEN 'bulk_customer'    THEN 4
        WHEN 'purchase_receipt'  THEN 6
        WHEN 'direct_purchase'   THEN 6
        WHEN 'shift'             THEN 7
        WHEN 'sale'              THEN 8
        WHEN 'sale_edit'         THEN 9
        WHEN 'sale_pickup'       THEN 9
        WHEN 'bulk_order'        THEN 9
        WHEN 'bulk_order_take'   THEN 10
        WHEN 'bulk_order_payment' THEN 10
        WHEN 'cash_movement'     THEN 9
        WHEN 'credit_repayment'   THEN 9
        WHEN 'void_request'      THEN 10
        WHEN 'bulk_customer_price' THEN 5
        WHEN 'purchase_edit'       THEN 7
        WHEN 'workers_pay_entry'   THEN 11
        WHEN 'picklist'          THEN 12
        WHEN 'picklist_item'     THEN 13
        ELSE 14
      END, received_at, entity_id
    LIMIT COALESCE(NULLIF(p_limit, 0), 200)
    FOR UPDATE SKIP LOCKED
  LOOP
    BEGIN
      v_defer_reason := NULL;
      v_actor_id := NULL;
      v_actor_role := NULL;
      v_actor_perms := '[]'::jsonb;

      -- ---------------------------------------------------------------
      -- Resolve the human actor. A licence authenticates the DEVICE, not a
      -- person; only a server-issued grant names the user. The grant must
      -- belong to this tenant, this device, and be live.
      -- ---------------------------------------------------------------
      IF p_device_fingerprint IS NULL
         OR btrim(p_device_fingerprint) = ''
         OR rec.device_id IS DISTINCT FROM p_device_fingerprint THEN
        v_defer_reason :=
          'ACTOR_AUTH_REQUIRED: device identity is not the licensed device.';
      ELSIF rec.actor_grant_hash IS NULL
            OR btrim(rec.actor_grant_hash) = '' THEN
        v_defer_reason :=
          'ACTOR_AUTH_REQUIRED: no actor grant was presented for this entry.';
      ELSE
        SELECT g.user_id, g.role, g.permissions
          INTO v_actor_id, v_actor_role, v_actor_perms
        FROM public.pos_resolve_actor_grant(
          p_customer, rec.actor_grant_hash, p_device_fingerprint) g;
        IF v_actor_id IS NULL THEN
          v_defer_reason :=
            'ACTOR_AUTH_REQUIRED: actor grant is expired, revoked, or invalid.';
        END IF;
      END IF;

      IF v_defer_reason IS NOT NULL THEN
        -- Leave the row PENDING so the client keeps its outbox entry and can
        -- retry after acquiring a grant. Moving received_at to now() keeps a
        -- large deferred backlog from starving later rows.
        UPDATE public.sync_mirror
        SET apply_error = v_defer_reason,
            applied_at = NULL,
            received_at = now()
        WHERE customer_id = p_customer
          AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
        deferred := deferred + 1;
        CONTINUE;
      END IF;

      -- A device may only delete master data it owns the lifecycle of. Ledger
      -- rows are immutable money and are refused below as they always were.
      IF upper(rec.operation) = 'DELETE' THEN
        RAISE EXCEPTION 'A device cannot delete a cloud record.';
      END IF;

      -- A training account's money stays on the till that rang it up. The
      -- actor is now the resolved grant user, never a payload claim.
      IF rec.entity_type IN (
           'sale', 'sale_edit', 'shift', 'cash_movement', 'void_request') THEN
        IF public.pos_is_demo(p_customer, v_actor_id) THEN
          skipped := skipped + 1;
          UPDATE public.sync_mirror
          SET apply_status = 'APPLIED', applied_at = now(),
              apply_error = 'Training-account data stays on the till that made it.'
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          CONTINUE;
        END IF;
      END IF;

      IF rec.entity_type = 'sale' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'pos');
        s := rec.payload->'sale';
        items := rec.payload->'items';
        IF s IS NULL OR jsonb_typeof(s) <> 'object' THEN
          RAISE EXCEPTION 'Sale payload is missing its header.';
        END IF;
        IF items IS NULL OR jsonb_typeof(items) <> 'array'
           OR jsonb_array_length(items) = 0 THEN
          RAISE EXCEPTION 'Sale payload has no line items.';
        END IF;
        device  := COALESCE(NULLIF(s->>'device_id', ''),
                            NULLIF(rec.device_id, ''), 'sync');
        -- The till owns the drawer: land the device's sale on the tenant's
        -- current open shift. pos_create_sale recomputes every figure.
        shift_id := public.pos_ensure_shift(p_customer, v_actor_id, NULL);
        v_sale_result := public.pos_create_sale(
          p_customer,
          v_actor_id,
          device,
          shift_id,
          s->>'receipt_number',
          items,
          upper(COALESCE(s->>'payment_method', 'CASH')),
          COALESCE((s->>'discount_minor_units')::bigint, 0),
          COALESCE((s->>'amount_paid_minor_units')::bigint, 0),
          NULLIF(s->>'customer_name', ''),
          rec.entity_id,
          rec.payload->'payments',
          NULLIF(s->>'customer_id', ''),
          COALESCE((s->>'collect_later')::boolean, false),
          rec.payload->'pickups');
        -- BIZ-01: a sale rung up offline belongs to the day the till made
        -- it, not the day it reached the cloud. Keep the device's time,
        -- clamped to [received - 7 days, received + 10 minutes] so a wrong
        -- clock cannot move money far into the past or the future. Only a
        -- newly booked sale is restamped; a replay leaves the first booking.
        IF NOT COALESCE((v_sale_result->>'duplicate')::boolean, false) THEN
          v_business_at := public.pos_clamp_business_time(s->>'created_at');
          IF v_business_at IS NOT NULL THEN
            UPDATE public.sales SET created_at = v_business_at
            WHERE customer_id = p_customer AND id = v_sale_result->>'id';
            UPDATE public.sale_payments SET created_at = v_business_at
            WHERE customer_id = p_customer AND sale_id = v_sale_result->>'id';
          END IF;
        END IF;


      ELSIF rec.entity_type = 'sale_edit' THEN
        -- R3-B: a finished-sale edit needs no approval. The resolved grant
        -- user is recorded as edited_by data only; the edit itself
        -- recomputes every figure in pos_sale_edit_apply_core, and a
        -- refused edit is a per-entry rejection via the loop's handler.
        PERFORM public.pos_require_any_feature(
          p_customer, v_actor_id, ARRAY['pos', 'history']);
        PERFORM public.pos_sale_edit_apply_core(p_customer, v_actor_id, rec.payload);
      ELSIF rec.entity_type = 'sale_pickup' THEN
        -- F1 append-only collect-later rows. The parent sale and line must
        -- already be local; a replay is a no-op, never an update.
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'pickups');
        sp := rec.payload->'sale_pickup';
        IF sp IS NULL OR jsonb_typeof(sp) <> 'object' THEN
          RAISE EXCEPTION 'Sale pickup payload is missing.';
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.sales
          WHERE customer_id = p_customer AND id = sp->>'sale_id') THEN
          RAISE EXCEPTION 'Sale pickup parent sale has not landed.';
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.sale_items
          WHERE customer_id = p_customer AND id = sp->>'sale_item_id') THEN
          RAISE EXCEPTION 'Sale pickup parent line has not landed.';
        END IF;
        INSERT INTO public.sale_pickups
          (customer_id, id, sale_id, sale_item_id, kind, quantity_milliunits,
           refund_minor_units, refund_method, shift_id, created_by,
           created_at, note, received_at)
        VALUES (
          p_customer,
          rec.entity_id,
          sp->>'sale_id',
          sp->>'sale_item_id',
          upper(sp->>'kind'),
          (sp->>'quantity_milliunits')::bigint,
          COALESCE((sp->>'refund_minor_units')::bigint, 0),
          NULLIF(sp->>'refund_method', ''),
          NULLIF(sp->>'shift_id', ''),
          -- The verified pusher owns the row server-side; the payload's own
          -- created_by is device metadata, not authority.
          v_actor_id,
          COALESCE(NULLIF(sp->>'created_at', '')::timestamptz, now()),
          NULLIF(sp->>'note', ''),
          COALESCE(NULLIF(rec.payload->>'received_at', '')::timestamptz, now()))
        ON CONFLICT (customer_id, id) DO NOTHING;

      ELSIF rec.entity_type = 'bulk_order' THEN
        -- F2 mutable order + lines. Parents (pos customer, store) must have
        -- landed; the core function re-checks every business rule.
        bo := rec.payload->'bulk_order';
        IF bo IS NULL OR jsonb_typeof(bo) <> 'object' THEN
          RAISE EXCEPTION 'Bulk order payload is missing.';
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.pos_customers pc
          WHERE pc.customer_id = p_customer
            AND pc.id = bo->>'customer_id'
            AND pc.deleted_at IS NULL
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: bulk order customer has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.stores st
          WHERE st.customer_id = p_customer
            AND st.id = bo->>'store_id'
            AND st.deleted_at IS NULL
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: bulk order store has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        PERFORM public.pos_bulk_order_save_core(
          p_customer, v_actor_id, rec.payload, true);

      ELSIF rec.entity_type = 'bulk_order_take' THEN
        -- F2 take/return carrying its stock operation inline. Order, line,
        -- product and store parents must all have landed.
        bt := rec.payload->'bulk_order_take';
        IF bt IS NULL OR jsonb_typeof(bt) <> 'object' THEN
          RAISE EXCEPTION 'Bulk order take payload is missing.';
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.bulk_orders o
          WHERE o.customer_id = p_customer AND o.id = bt->>'order_id'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: bulk order has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.bulk_order_lines l
          WHERE l.customer_id = p_customer AND l.id = bt->>'line_id'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: bulk order line has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NOT EXISTS (
          SELECT 1
          FROM public.bulk_order_lines l
          JOIN public.pos_products pp
            ON pp.customer_id = l.customer_id AND pp.id = l.product_id
          WHERE l.customer_id = p_customer AND l.id = bt->>'line_id'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: bulk order product has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NOT EXISTS (
          SELECT 1
          FROM public.bulk_order_lines l
          JOIN public.bulk_orders o
            ON o.customer_id = l.customer_id AND o.id = l.order_id
          JOIN public.stores st
            ON st.customer_id = o.customer_id AND st.id = o.store_id
          WHERE l.customer_id = p_customer AND l.id = bt->>'line_id'
            AND st.deleted_at IS NULL
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: bulk order store has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        PERFORM public.pos_bulk_order_take_core(
          p_customer, v_actor_id, rec.payload);

      ELSIF rec.entity_type = 'bulk_order_payment' THEN
        -- F2 payment/refund row. The order (and its shift, for CASH) must
        -- have landed; pay_core recomputes the allocation server-side.
        bp := rec.payload->'bulk_order_payment';
        IF bp IS NULL OR jsonb_typeof(bp) <> 'object' THEN
          RAISE EXCEPTION 'Bulk order payment payload is missing.';
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.bulk_orders o
          WHERE o.customer_id = p_customer AND o.id = bp->>'order_id'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: bulk order has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NULLIF(bp->>'shift_id', '') IS NOT NULL AND NOT EXISTS (
          SELECT 1 FROM public.shifts sh
          WHERE sh.customer_id = p_customer AND sh.id = bp->>'shift_id'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: bulk order shift has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        PERFORM public.pos_bulk_order_pay_core(
          p_customer, v_actor_id, rec.payload);

      ELSIF rec.entity_type = 'shop_profile' THEN
        -- F3 shop print header: mutable, owner-only, newest-wins by updated_at.
        IF v_actor_role IS DISTINCT FROM 'OWNER' THEN
          UPDATE public.sync_mirror
          SET apply_status = 'REJECTED',
              apply_error = 'OWNER_AUTH_REQUIRED: only an owner may change shop details.',
              applied_at = NULL,
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          rejected := rejected + 1;
          CONTINUE;
        END IF;
        sp := rec.payload->'shop_profile';
        IF sp IS NULL OR jsonb_typeof(sp) <> 'object' THEN
          RAISE EXCEPTION 'Shop profile payload is missing.';
        END IF;
        INSERT INTO public.shop_profile
          (customer_id, id, name, phone, address, tin, footer_note,
           logo_base64, updated_at, updated_by, received_at)
        VALUES (
          p_customer, 'shop',
          NULLIF(btrim(COALESCE(sp->>'name', '')), ''),
          NULLIF(btrim(COALESCE(sp->>'phone', '')), ''),
          NULLIF(btrim(COALESCE(sp->>'address', '')), ''),
          NULLIF(btrim(COALESCE(sp->>'tin', '')), ''),
          NULLIF(btrim(COALESCE(sp->>'footer_note', '')), ''),
          NULLIF(btrim(COALESCE(sp->>'logo_base64', '')), ''),
          COALESCE(NULLIF(sp->>'updated_at', '')::timestamptz, now()),
          v_actor_id,
          now())
        ON CONFLICT (customer_id, id) DO UPDATE SET
          name = EXCLUDED.name,
          phone = EXCLUDED.phone,
          address = EXCLUDED.address,
          tin = EXCLUDED.tin,
          footer_note = EXCLUDED.footer_note,
          logo_base64 = EXCLUDED.logo_base64,
          updated_at = EXCLUDED.updated_at,
          updated_by = EXCLUDED.updated_by,
          received_at = EXCLUDED.received_at
        WHERE EXCLUDED.updated_at >= public.shop_profile.updated_at;

      ELSIF rec.entity_type = 'pos_customer' THEN
        -- CR-03: a customer is mutable master data, so the newest payload wins
        -- -- but only when it is genuinely newer, and only for an actor allowed
        -- to use the POS. A replayed older push must never overwrite a newer
        -- edit made on another device; a tie keeps the stored row.
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'pos');
        c := rec.payload->'customer';
        IF c IS NULL OR jsonb_typeof(c) <> 'object' THEN
          RAISE EXCEPTION 'Customer payload is missing.';
        END IF;
        -- CR-04: removing a customer is an owner act, and never allowed while
        -- the customer still owes money — otherwise the debtor vanishes from
        -- the directory while their debt stays on the books. The tombstone is
        -- judged against the same derived balance pos-api uses, read under a
        -- lock so a concurrent repayment cannot slip between check and write.
        IF NULLIF(c->>'deleted_at', '') IS NOT NULL THEN
          IF v_actor_role IS DISTINCT FROM 'OWNER' THEN
            RAISE EXCEPTION 'Only an owner can remove a customer.';
          END IF;
          PERFORM 1 FROM public.pos_customers pc
          WHERE pc.customer_id = p_customer AND pc.id = rec.entity_id
          FOR UPDATE;
          IF EXISTS (
            SELECT 1 FROM public.pos_credit_customer_balances(p_customer) b
            WHERE b.pos_customer_id = rec.entity_id
              AND b.outstanding_minor_units <> 0
          ) THEN
            RAISE EXCEPTION
              'This customer still owes money. Settle the balance first.';
          END IF;
        END IF;
        INSERT INTO public.pos_customers
          (customer_id, id, name, phone, notes, created_at, updated_at, deleted_at)
        VALUES (
          p_customer,
          rec.entity_id,
          NULLIF(c->>'name', ''),
          NULLIF(c->>'phone', ''),
          NULLIF(c->>'notes', ''),
          COALESCE(NULLIF(c->>'created_at', '')::timestamptz, now()),
          COALESCE(NULLIF(c->>'updated_at', '')::timestamptz, now()),
          NULLIF(c->>'deleted_at', '')::timestamptz)
        ON CONFLICT (customer_id, id) DO UPDATE SET
          name = EXCLUDED.name,
          phone = EXCLUDED.phone,
          notes = EXCLUDED.notes,
          updated_at = EXCLUDED.updated_at,
          deleted_at = EXCLUDED.deleted_at
        WHERE public.pos_customers.updated_at IS NULL
           OR EXCLUDED.updated_at > public.pos_customers.updated_at;

      ELSIF rec.entity_type = 'credit_repayment' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'pos');
        r := rec.payload->'repayment';
        IF r IS NULL OR jsonb_typeof(r) <> 'object' THEN
          RAISE EXCEPTION 'Repayment payload is missing.';
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.pos_customers pc
          WHERE pc.customer_id = p_customer
            AND pc.id = r->>'customer_id'
            AND pc.deleted_at IS NULL
        ) THEN
          RAISE EXCEPTION 'Repayment names an unknown credit customer.';
        END IF;
        -- CR-10: the cash leg of a collection lands in the drawer, so it must
        -- belong to a shift that is open on the cloud. Re-home the row onto
        -- the server's open shift the way sales and cash movements already
        -- are: the device's shift id is only a hint and is often a shift the
        -- cloud has since closed. A bank-only collection has no drawer leg
        -- and needs no shift at all.
        IF COALESCE((r->>'cash_minor_units')::bigint, 0) < 0
           OR COALESCE((r->>'bank_minor_units')::bigint, 0) < 0
           OR rec.entity_id LIKE 'refund:%' THEN
          RAISE EXCEPTION
            'Refunds are recorded by the void itself and cannot be pushed.';
        END IF;
        IF COALESCE((r->>'cash_minor_units')::bigint, 0) <> 0 THEN
          shift_id := public.pos_ensure_shift(p_customer, v_actor_id, NULL);
        ELSE
          shift_id := NULL;
        END IF;
        -- Append-only ledger: a replayed push is a no-op, never a second
        -- collection. created_by is the RESOLVED actor, never a payload claim:
        -- a device cannot attribute a collection to somebody else.
        INSERT INTO public.credit_repayments
          (customer_id, id, pos_customer_id, cash_minor_units,
           bank_minor_units, note, shift_id, created_by, created_at)
        VALUES (
          p_customer,
          rec.entity_id,
          r->>'customer_id',
          COALESCE((r->>'cash_minor_units')::bigint, 0),
          COALESCE((r->>'bank_minor_units')::bigint, 0),
          NULLIF(r->>'note', ''),
          shift_id,
          v_actor_id,
          COALESCE(NULLIF(r->>'created_at', '')::timestamptz, now()))
        ON CONFLICT (customer_id, id) DO NOTHING;

      ELSIF rec.entity_type = 'cash_movement' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'register');
        mv := rec.payload->'cash_movement';
        IF mv IS NULL OR jsonb_typeof(mv) <> 'object' THEN
          RAISE EXCEPTION 'Cash movement payload is missing.';
        END IF;
        shift_id := public.pos_ensure_shift(
          p_customer, v_actor_id, NULL);
        v_move_result := public.pos_add_cash_movement(
          p_customer,
          v_actor_id,
          shift_id,
          upper(COALESCE(mv->>'type', '')),
          abs(COALESCE((mv->>'amount_minor_units')::bigint, 0)),
          mv->>'reason',
          NULLIF(mv->>'photo', ''),
          rec.entity_id,
          NULLIF(mv->>'purpose', ''));
        -- BIZ-01: same business-time rule as sales.
        IF NOT COALESCE((v_move_result->>'duplicate')::boolean, false) THEN
          v_business_at := public.pos_clamp_business_time(mv->>'created_at');
          IF v_business_at IS NOT NULL THEN
            UPDATE public.cash_movements SET created_at = v_business_at
            WHERE customer_id = p_customer AND id = v_move_result->>'id';
          END IF;
        END IF;


        -- R3-B: a pushed cash_movement may carry a PENDING void request as
        -- data, but never a decision: APPROVED/REJECTED and the voided_by/
        -- voided_at stamps only arrive through the pos-api JWT actions.
        IF upper(COALESCE(mv->>'void_status', '')) = 'PENDING' THEN
          UPDATE public.cash_movements
             SET void_status = 'PENDING',
                 void_reason = NULLIF(mv->>'void_reason', ''),
                 void_requested_by = NULLIF(mv->>'void_requested_by', ''),
                 void_requested_at = COALESCE(
                   (mv->>'void_requested_at')::timestamptz, now())
           WHERE customer_id = p_customer AND id = v_move_result->>'id'
             AND void_status IS NULL;
        END IF;
      ELSIF rec.entity_type = 'void_request' THEN
        PERFORM public.pos_require_any_feature(
          p_customer, v_actor_id,
          ARRAY['pos', 'history', 'register_history']);
        vr := rec.payload->'void_request';
        IF vr IS NULL OR jsonb_typeof(vr) <> 'object' THEN
          RAISE EXCEPTION 'Void request payload is missing.';
        END IF;
        SELECT id, status INTO sale_row FROM public.sales
        WHERE customer_id = p_customer AND id = vr->>'sale_id';
        IF NOT FOUND THEN
          RAISE EXCEPTION 'The sale this void request names is not in the cloud.';
        END IF;
        IF sale_row.status <> 'COMPLETED' THEN
          RAISE EXCEPTION 'Sale % is not voidable.', sale_row.id;
        END IF;
        -- Owner decision 2026-12-13: a void of a part-repaid credit sale is
        -- allowed; the owner confirms a refund when approving (20270109).
        INSERT INTO public.void_requests (id, customer_id, sale_id, requested_by,
          reason, status, created_at, received_at)
        VALUES (rec.entity_id, p_customer, sale_row.id, v_actor_id,
          COALESCE(vr->>'reason', ''), 'PENDING',
          COALESCE((vr->>'created_at')::timestamptz, now()), now())
        ON CONFLICT (customer_id, id) DO NOTHING;

      ELSIF rec.entity_type = 'shift' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'register');
        us := rec.payload->'shift';
        IF us IS NULL OR jsonb_typeof(us) <> 'object' THEN
          RAISE EXCEPTION 'Shift payload is missing.';
        END IF;
        IF upper(COALESCE(us->>'status', 'OPEN')) = 'OPEN' THEN
          PERFORM public.pos_ensure_shift(
            p_customer, v_actor_id,
            COALESCE(NULLIF(us->>'device_id', ''),
                     NULLIF(rec.device_id, ''), 'sync'));
        END IF;

      -- =====================================================================
      -- Master data
      -- =====================================================================

      ELSIF rec.entity_type = 'user' THEN
        -- Account provisioning is an OWNER action. A device may create a
        -- CASHIER (offline provisioning) and edit non-credential fields of an
        -- existing CASHIER, but it may never create/promote an OWNER, touch an
        -- OWNER row, change the demo account, or replace an existing
        -- credential. Credential changes go through live pos-api only.
        IF v_actor_role IS DISTINCT FROM 'OWNER' THEN
          RAISE EXCEPTION 'Only an owner can provision or change accounts.';
        END IF;
        us := rec.payload->'user';
        IF us IS NULL OR jsonb_typeof(us) <> 'object' THEN
          RAISE EXCEPTION 'User payload is missing.';
        END IF;
        IF NULLIF(us->>'username', '') IS NULL THEN
          RAISE EXCEPTION 'Account payload has no login name.';
        END IF;
        IF upper(COALESCE(us->>'role', 'CASHIER')) = 'OWNER' THEN
          RAISE EXCEPTION 'A device cannot create or promote an owner account.';
        END IF;
        SELECT role INTO v_existing_role FROM public.pos_users
        WHERE customer_id = p_customer AND id = rec.entity_id;
        IF FOUND AND v_existing_role = 'OWNER' THEN
          RAISE EXCEPTION 'Owner accounts cannot be changed by a device.';
        END IF;
        IF EXISTS (
          SELECT 1 FROM public.pos_users
          WHERE customer_id = p_customer AND id = rec.entity_id AND is_demo
        ) THEN
          RAISE EXCEPTION 'The demo account is managed by the server.';
        END IF;
        SELECT id INTO user_row FROM public.pos_users
        WHERE customer_id = p_customer
          AND lower(username) = lower(us->>'username')
          AND id <> rec.entity_id
        LIMIT 1;
        IF FOUND THEN
          RAISE EXCEPTION 'That login is already in use by another account.';
        END IF;
        perms := CASE
          WHEN btrim(COALESCE(us->>'permissions', '')) = '' THEN '[]'::jsonb
          WHEN left(btrim(us->>'permissions'), 1) IN ('[', '{')
            THEN btrim(us->>'permissions')::jsonb
          ELSE '[]'::jsonb
        END;
        v_new_active := COALESCE((us->>'is_active')::int, 1) = 1;
        v_new_deleted := NULLIF(us->>'deleted_at', '')::timestamptz;

        IF v_existing_role IS NOT NULL THEN
          -- Existing CASHIER: apply owner-editable state, never role,
          -- credentials, or is_demo.
          UPDATE public.pos_users
          SET username    = us->>'username',
              permissions = perms,
              active      = v_new_active,
              deleted_at  = v_new_deleted,
              updated_at  = COALESCE((us->>'updated_at')::timestamptz, now())
          WHERE customer_id = p_customer AND id = rec.entity_id
            AND role <> 'OWNER'
            AND (updated_at IS NULL
                 OR updated_at < COALESCE((us->>'updated_at')::timestamptz,
                                          updated_at + interval '1 second'));
        ELSE
          -- New CASHIER only. Credentials are provisioning material and are
          -- accepted here; the role is forced, never taken from the device.
          INSERT INTO public.pos_users (
            id, customer_id, username, role, pw_salt, pw_hash, active,
            permissions, is_demo, deleted_at, created_at, updated_at)
          VALUES (
            rec.entity_id, p_customer, us->>'username', 'CASHIER',
            COALESCE(NULLIF(us->>'pw_salt', ''), gen_random_uuid()::text),
            COALESCE(NULLIF(us->>'pw_hash', ''),
                     md5(random()::text || clock_timestamp()::text)),
            v_new_active,
            perms,
            false,
            NULL,
            COALESCE((us->>'created_at')::timestamptz, now()),
            COALESCE((us->>'updated_at')::timestamptz, now()));
        END IF;

      ELSIF rec.entity_type = 'product' THEN
        pr := rec.payload->'product';
        IF pr IS NULL OR jsonb_typeof(pr) <> 'object' THEN
          RAISE EXCEPTION 'Product payload is missing.';
        END IF;
        -- F1: bought_price_minor_units is a cost field. An actor without
        -- cost_profit cannot change it: inserts store 0 and updates keep
        -- the stored value.
        v_actor_can_costs := public.pos_user_has_feature(
          p_customer, v_actor_id, 'cost_profit');
        SELECT p.updated_at INTO v_product_updated_at
        FROM public.pos_products p
        WHERE p.customer_id = p_customer AND p.id = rec.entity_id;
        -- Product sync stays POS-authorized for updates. The inventory
        -- feature may land a product the tenant does not have, and may
        -- replay a payload that cannot update the existing row (lost-ack
        -- retry or stale copy); a payload that can move updated_at forward
        -- is catalogue editing and still requires 'pos'.
        IF NOT FOUND
           OR (v_product_updated_at IS NOT NULL
               AND v_product_updated_at >= COALESCE(
                 (pr->>'updated_at')::timestamptz, now())) THEN
          PERFORM public.pos_require_any_feature(
            p_customer, v_actor_id, ARRAY['pos', 'inventory']);
        ELSE
          PERFORM public.pos_require_feature(p_customer, v_actor_id, 'pos');
        END IF;
        IF NULLIF(btrim(pr->>'name'), '') IS NULL THEN
          RAISE EXCEPTION 'A saved name needs a name.';
        END IF;
        -- Owner decision 2026-12-13: unit sizes may change on a stocked
        -- product. The device that changed them rescaled its stock through
        -- the ledger and pushes those ADJUSTMENT operations next to this
        -- product row, so nothing is refused or rescaled here.
        -- Use the same tenant/name advisory key as
        -- pos_create_inventory_product. The lock spans the check + upsert,
        -- so concurrent offline devices cannot create the same saved name.
        PERFORM pg_catalog.pg_advisory_xact_lock(
          pg_catalog.hashtextextended(
            p_customer::text || ':' || lower(btrim(pr->>'name')),
            0
          )
        );
        IF EXISTS (
          SELECT 1 FROM public.pos_products
          WHERE customer_id = p_customer
            AND lower(btrim(name)) = lower(btrim(pr->>'name'))
            AND id <> rec.entity_id
        ) THEN
          RAISE EXCEPTION 'A saved name "%" already exists.', btrim(pr->>'name');
        END IF;
        INSERT INTO public.pos_products (
          id, customer_id, name, code, category, unit,
          selling_price_minor_units, bought_price_minor_units,
          workers_price_minor_units,
          weight_text, description_text, image_id, pack_units_json,
          is_active, created_at, updated_at)
        VALUES (
          rec.entity_id, p_customer, btrim(pr->>'name'), pr->>'code', pr->>'category',
          pr->>'unit', COALESCE((pr->>'selling_price_minor_units')::bigint, 0),
          CASE WHEN v_actor_can_costs
               THEN COALESCE((pr->>'bought_price_minor_units')::bigint, 0)
               ELSE 0 END,
          COALESCE((pr->>'workers_price_minor_units')::bigint, 0),
          NULLIF(pr->>'weight_text', ''), NULLIF(pr->>'description_text', ''),
          NULLIF(pr->>'image_id', ''),
          NULLIF(pr->>'pack_units_json', ''),
          COALESCE((pr->>'is_active')::int, 1),
          COALESCE((pr->>'created_at')::timestamptz, now()),
          COALESCE((pr->>'updated_at')::timestamptz, now()))
        ON CONFLICT (customer_id, id) DO UPDATE SET
          name                     = EXCLUDED.name,
          code                     = EXCLUDED.code,
          category                 = EXCLUDED.category,
          unit                     = EXCLUDED.unit,
          selling_price_minor_units = EXCLUDED.selling_price_minor_units,
          bought_price_minor_units  = CASE WHEN v_actor_can_costs
            THEN COALESCE(
              (pr->>'bought_price_minor_units')::bigint,
              public.pos_products.bought_price_minor_units)
            ELSE public.pos_products.bought_price_minor_units END,
          workers_price_minor_units = COALESCE(
            (pr->>'workers_price_minor_units')::bigint,
            public.pos_products.workers_price_minor_units),
          weight_text              = EXCLUDED.weight_text,
          description_text         = EXCLUDED.description_text,
          image_id                 = EXCLUDED.image_id,
          -- Older clients never send the key; only overwrite when present so
          -- a stale payload cannot wipe pack units edited elsewhere.
          pack_units_json          = CASE WHEN pr ? 'pack_units_json'
                                    THEN NULLIF(pr->>'pack_units_json', '')
                                    ELSE public.pos_products.pack_units_json END,
          is_active                = EXCLUDED.is_active,
          updated_at               = EXCLUDED.updated_at
        WHERE public.pos_products.updated_at IS NULL
           OR public.pos_products.updated_at < EXCLUDED.updated_at;

      ELSIF rec.entity_type = 'product_category' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        pc := rec.payload->'product_category';
        IF pc IS NULL OR jsonb_typeof(pc) <> 'object' THEN
          RAISE EXCEPTION 'Product category payload is missing.';
        END IF;
        IF NULLIF(btrim(pc->>'name'), '') IS NULL THEN
          RAISE EXCEPTION 'A category needs a name.';
        END IF;
        -- Mutable master data: newest payload wins, archive state rides
        -- along so a later unarchive/archive converges on every device.
        INSERT INTO public.product_categories (
          customer_id, id, name, archived,
          created_at, updated_at, received_at)
        VALUES (
          p_customer, rec.entity_id, btrim(pc->>'name'),
          COALESCE((pc->>'archived')::int, 0),
          COALESCE((pc->>'created_at')::timestamptz, now()),
          COALESCE((pc->>'updated_at')::timestamptz, now()), now())
        ON CONFLICT (customer_id, id) DO UPDATE SET
          name       = EXCLUDED.name,
          archived   = EXCLUDED.archived,
          updated_at = EXCLUDED.updated_at
        WHERE public.product_categories.updated_at IS NULL
           OR public.product_categories.updated_at < EXCLUDED.updated_at;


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
        IF EXISTS (
          SELECT 1 FROM public.bulk_customers
          WHERE customer_id = p_customer
            AND pos_customer_id = bc->>'customer_id'
            AND deleted_at IS NULL
            AND id <> rec.entity_id) THEN
          NULL;
        ELSE
        INSERT INTO public.bulk_customers (
          customer_id, id, pos_customer_id, added_by, created_at, updated_at,
          deleted_at)
        VALUES (
          p_customer, rec.entity_id, bc->>'customer_id', v_actor_id,
          COALESCE((bc->>'created_at')::timestamptz, now()),
          COALESCE((bc->>'updated_at')::timestamptz, now()),
          NULLIF(bc->>'deleted_at', '')::timestamptz)
        ON CONFLICT (customer_id, id) DO UPDATE SET
          added_by = EXCLUDED.added_by,
          deleted_at = EXCLUDED.deleted_at,
          updated_at = EXCLUDED.updated_at
        WHERE public.bulk_customers.updated_at < EXCLUDED.updated_at;
        END IF;

      ELSIF rec.entity_type = 'bulk_customer_price' THEN
        IF v_actor_role IS DISTINCT FROM 'OWNER' THEN
          RAISE EXCEPTION 'Only the owner can change the bulk-order list.';
        END IF;
        bcp := rec.payload->'bulk_customer_price';
        IF bcp IS NULL OR jsonb_typeof(bcp) <> 'object' THEN
          RAISE EXCEPTION 'Bulk customer price payload is missing.';
        END IF;
        IF EXISTS (
          SELECT 1 FROM public.bulk_customer_prices
          WHERE customer_id = p_customer
            AND pos_customer_id = bcp->>'customer_id'
            AND product_id = bcp->>'product_id'
            AND deleted_at IS NULL
            AND id <> rec.entity_id) THEN
          NULL;
        ELSE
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
        END IF;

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

      ELSIF rec.entity_type = 'picklist' THEN
        pk := rec.payload->'picklist';
        IF pk IS NULL OR jsonb_typeof(pk) <> 'object' THEN
          PERFORM public.pos_require_any_feature(
            p_customer, v_actor_id, ARRAY['warehouse', 'warehouse_fill']);
          RAISE EXCEPTION 'Picklist payload is missing.';
        END IF;
        -- PK-03: the auto-picklist a sale generates is written by the
        -- cashier who rang the sale, who usually holds only "pos". Such an
        -- actor may land exactly that: a sale-linked, PENDING, live header
        -- whose sale exists in this tenant, and never change an existing
        -- header's status or link. Everything else (manual lists, progress,
        -- completion, deletion) still needs warehouse or warehouse_fill.
        IF NOT public.pos_user_has_any_feature(
             p_customer, v_actor_id, ARRAY['warehouse', 'warehouse_fill']) THEN
          IF NOT public.pos_user_has_feature(p_customer, v_actor_id, 'pos')
             OR NULLIF(pk->>'sale_id', '') IS NULL
             OR upper(COALESCE(NULLIF(pk->>'status', ''), 'PENDING')) <> 'PENDING'
             OR NULLIF(pk->>'deleted_at', '') IS NOT NULL
             OR EXISTS (
               SELECT 1 FROM public.picklists x
               WHERE x.customer_id = p_customer AND x.id = rec.entity_id
                 AND (x.status <> 'PENDING' OR x.deleted_at IS NOT NULL
                      OR x.sale_id IS DISTINCT FROM NULLIF(pk->>'sale_id', '')))
          THEN
            PERFORM public.pos_require_any_feature(
              p_customer, v_actor_id, ARRAY['warehouse', 'warehouse_fill']);
          END IF;
          IF NOT EXISTS (
            SELECT 1 FROM public.sales sx
            WHERE sx.customer_id = p_customer AND sx.id = pk->>'sale_id'
          ) THEN
            -- The sale rides the same push and normally lands first; if it
            -- has not, retry on the next pass instead of rejecting.
            UPDATE public.sync_mirror
            SET apply_error = 'DEFERRED: picklist sale has not landed yet.',
                received_at = now()
            WHERE customer_id = p_customer
              AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
            deferred := deferred + 1;
            CONTINUE;
          END IF;
        END IF;
        IF NULLIF(pk->>'customer_name', '') IS NULL THEN
          RAISE EXCEPTION 'A picklist needs a customer name.';
        END IF;
        INSERT INTO public.picklists (
          id, customer_id, customer_name, status, created_by,
          sale_id, created_at, updated_at, deleted_at, received_at)
        VALUES (
          rec.entity_id, p_customer, pk->>'customer_name',
          upper(COALESCE(NULLIF(pk->>'status', ''), 'PENDING')),
          v_actor_id,
          NULLIF(pk->>'sale_id', ''),
          COALESCE((pk->>'created_at')::timestamptz, now()),
          COALESCE((pk->>'updated_at')::timestamptz, now()),
          NULLIF(pk->>'deleted_at', '')::timestamptz,
          now())
        ON CONFLICT (customer_id, id) DO UPDATE SET
          customer_name = EXCLUDED.customer_name,
          status        = EXCLUDED.status,
          sale_id       = EXCLUDED.sale_id,
          updated_at    = EXCLUDED.updated_at,
          deleted_at    = COALESCE(EXCLUDED.deleted_at, public.picklists.deleted_at)
        WHERE public.picklists.updated_at IS NULL
           OR public.picklists.updated_at < EXCLUDED.updated_at;

      ELSIF rec.entity_type = 'picklist_item' THEN
        -- PK-03: a pos-only actor may add untouched lines to a sale-linked
        -- PENDING list (checked once the header is known, below).
        IF NOT public.pos_user_has_any_feature(
             p_customer, v_actor_id, ARRAY['warehouse', 'warehouse_fill'])
           AND NOT public.pos_user_has_feature(p_customer, v_actor_id, 'pos') THEN
          PERFORM public.pos_require_any_feature(
            p_customer, v_actor_id, ARRAY['warehouse', 'warehouse_fill']);
        END IF;
        pi := rec.payload->'picklist_item';
        IF pi IS NULL OR jsonb_typeof(pi) <> 'object' THEN
          RAISE EXCEPTION 'Picklist item payload is missing.';
        END IF;
        SELECT id INTO pl_row FROM public.picklists
        WHERE customer_id = p_customer AND id = COALESCE(pi->>'picklist_id', '');
        IF pl_row IS NULL THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: picklist header has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NOT public.pos_user_has_any_feature(
             p_customer, v_actor_id, ARRAY['warehouse', 'warehouse_fill'])
           AND (
             NOT EXISTS (
               SELECT 1 FROM public.picklists x
               WHERE x.customer_id = p_customer AND x.id = pl_row
                 AND x.sale_id IS NOT NULL AND x.status = 'PENDING'
                 AND x.deleted_at IS NULL)
             OR COALESCE((pi->>'taken_qty')::int, 0) <> 0
             OR NULLIF(pi->>'deleted_at', '') IS NOT NULL
             OR EXISTS (
               SELECT 1 FROM public.picklist_items y
               WHERE y.customer_id = p_customer AND y.id = rec.entity_id
                 AND (y.taken_qty <> 0 OR y.deleted_at IS NOT NULL))) THEN
          PERFORM public.pos_require_any_feature(
            p_customer, v_actor_id, ARRAY['warehouse', 'warehouse_fill']);
        END IF;
        INSERT INTO public.picklist_items (
          id, customer_id, picklist_id, product_name, requested_qty,
          taken_qty, unit, unit_price_minor_units, line_total_minor_units,
          sale_item_id, pickup_milliunits, pickup_store_id,
          updated_at, deleted_at, received_at)
        VALUES (
          rec.entity_id, p_customer, pl_row,
          COALESCE(pi->>'product_name', ''),
          COALESCE((pi->>'requested_qty')::int, 0),
          COALESCE((pi->>'taken_qty')::int, 0),
          COALESCE(pi->>'unit', ''),
          COALESCE((pi->>'unit_price_minor_units')::int, 0),
          COALESCE((pi->>'line_total_minor_units')::int, 0),
          NULLIF(pi->>'sale_item_id', ''),
          (pi->>'pickup_milliunits')::bigint,
          NULLIF(pi->>'pickup_store_id', ''),
          COALESCE((pi->>'updated_at')::timestamptz, now()),
          NULLIF(pi->>'deleted_at', '')::timestamptz,
          now())
        ON CONFLICT (customer_id, id) DO UPDATE SET
          product_name  = EXCLUDED.product_name,
          requested_qty = EXCLUDED.requested_qty,
          taken_qty     = EXCLUDED.taken_qty,
          unit = EXCLUDED.unit,
          unit_price_minor_units = EXCLUDED.unit_price_minor_units,
          line_total_minor_units = EXCLUDED.line_total_minor_units,
          sale_item_id = EXCLUDED.sale_item_id,
          pickup_milliunits = EXCLUDED.pickup_milliunits,
          pickup_store_id = EXCLUDED.pickup_store_id,
          updated_at    = EXCLUDED.updated_at,
          deleted_at    = COALESCE(EXCLUDED.deleted_at, public.picklist_items.deleted_at)
        WHERE public.picklist_items.updated_at IS NULL
           OR public.picklist_items.updated_at < EXCLUDED.updated_at;

      -- =====================================================================
      -- Inventory foundation: stores, per-store stock, product images
      -- =====================================================================

      ELSIF rec.entity_type = 'store' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        st := rec.payload->'store';
        IF st IS NULL OR jsonb_typeof(st) <> 'object' THEN
          RAISE EXCEPTION 'Store payload is missing.';
        END IF;
        IF NULLIF(btrim(COALESCE(st->>'name', '')), '') IS NULL THEN
          RAISE EXCEPTION 'A store needs a name.';
        END IF;
        -- A store tombstone must not be acknowledged while live per-store
        -- stock still references it: deleting now would orphan live
        -- inventory. Lock the store row FIRST — the same lock
        -- pos_delete_store and the store_inventory writer take — so a
        -- concurrent stock write cannot slip between this check and the
        -- tombstone. Lock order is store-then-inventory everywhere.
        IF NULLIF(st->>'deleted_at', '') IS NOT NULL THEN
          PERFORM 1 FROM public.stores
          WHERE customer_id = p_customer AND id = rec.entity_id
          FOR UPDATE;
          IF FOUND AND EXISTS (
            SELECT 1 FROM public.store_inventory
            WHERE customer_id = p_customer
              AND store_id = rec.entity_id
              AND deleted_at IS NULL
          ) THEN
            UPDATE public.sync_mirror
            SET apply_error = 'DEFERRED: store still has live inventory.',
                received_at = now()
            WHERE customer_id = p_customer
              AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
            deferred := deferred + 1;
            CONTINUE;
          END IF;
        END IF;

        INSERT INTO public.stores (
          id, customer_id, name, code, created_at, updated_at, deleted_at, received_at)
        VALUES (
          rec.entity_id, p_customer, btrim(st->>'name'),
          NULLIF(st->>'code', ''),
          COALESCE((st->>'created_at')::timestamptz, now()),
          COALESCE((st->>'updated_at')::timestamptz, now()),
          NULLIF(st->>'deleted_at', '')::timestamptz,
          now())
        ON CONFLICT (id) DO UPDATE SET
          name       = EXCLUDED.name,
          code       = EXCLUDED.code,
          updated_at = EXCLUDED.updated_at,
          deleted_at = COALESCE(EXCLUDED.deleted_at, public.stores.deleted_at)
        WHERE public.stores.customer_id = p_customer
          AND (public.stores.updated_at IS NULL
               OR public.stores.updated_at < EXCLUDED.updated_at);
        GET DIAGNOSTICS v_row_count = ROW_COUNT;
        -- A same-id row under another tenant can never be overwritten: the
        -- conflict target is the global `id` primary key, so the tenant guard
        -- above skips the update. Refuse loudly instead of acking a no-op.
        IF v_row_count = 0 AND EXISTS (
          SELECT 1 FROM public.stores
          WHERE id = rec.entity_id AND customer_id <> p_customer
        ) THEN
          RAISE EXCEPTION 'Store % belongs to another tenant.', rec.entity_id;
        END IF;

      ELSIF rec.entity_type = 'store_inventory' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        si := rec.payload->'store_inventory';
        IF si IS NULL OR jsonb_typeof(si) <> 'object' THEN
          RAISE EXCEPTION 'Store inventory payload is missing.';
        END IF;
        -- Both parents are foreign keys. A missing store or product leaves
        -- the row PENDING for the next pass — deferral, never data loss.
        PERFORM 1 FROM public.stores
        WHERE customer_id = p_customer
          AND id = COALESCE(si->>'store_id', '')
          AND deleted_at IS NULL
        FOR UPDATE;
        GET DIAGNOSTICS v_row_count = ROW_COUNT;
        IF v_row_count = 0 THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: store has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.pos_products
          WHERE customer_id = p_customer
            AND id = COALESCE(si->>'product_id', '')
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: product has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        INSERT INTO public.store_inventory (
          id, customer_id, store_id, product_id,
          on_hand_milliunits, reorder_milliunits,
          created_at, updated_at, deleted_at, received_at)
        VALUES (
          rec.entity_id, p_customer,
          si->>'store_id', si->>'product_id',
          COALESCE((si->>'on_hand_milliunits')::bigint, 0),
          COALESCE((si->>'reorder_milliunits')::bigint, 0),
          COALESCE((si->>'created_at')::timestamptz, now()),
          COALESCE((si->>'updated_at')::timestamptz, now()),
          NULLIF(si->>'deleted_at', '')::timestamptz,
          now())
        ON CONFLICT (id) DO UPDATE SET
          store_id            = EXCLUDED.store_id,
          product_id          = EXCLUDED.product_id,
          on_hand_milliunits  = EXCLUDED.on_hand_milliunits,
          reorder_milliunits  = EXCLUDED.reorder_milliunits,
          updated_at          = EXCLUDED.updated_at,
          deleted_at          = COALESCE(EXCLUDED.deleted_at, public.store_inventory.deleted_at)
        WHERE public.store_inventory.customer_id = p_customer
          AND (public.store_inventory.updated_at IS NULL
               OR public.store_inventory.updated_at < EXCLUDED.updated_at);
        GET DIAGNOSTICS v_row_count = ROW_COUNT;
        IF v_row_count = 0 AND EXISTS (
          SELECT 1 FROM public.store_inventory
          WHERE id = rec.entity_id AND customer_id <> p_customer
        ) THEN
          RAISE EXCEPTION 'Store inventory % belongs to another tenant.', rec.entity_id;
        END IF;

      ELSIF rec.entity_type = 'product_image' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        pimg := rec.payload->'product_image';
        IF pimg IS NULL OR jsonb_typeof(pimg) <> 'object' THEN
          RAISE EXCEPTION 'Product image payload is missing.';
        END IF;
        IF NULLIF(pimg->>'product_id', '') IS NULL THEN
          RAISE EXCEPTION 'A product image needs a product.';
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.pos_products
          WHERE customer_id = p_customer AND id = pimg->>'product_id'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: product has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        -- Same budget the proof-photo pipeline guarantees (~190 KB base64);
        -- 400k chars leaves headroom while still refusing blob-sized abuse.
        -- A tombstone (deleted_at, no bytes) skips the payload checks.
        IF NULLIF(pimg->>'image_data', '') IS NOT NULL THEN
          IF length(pimg->>'image_data') > 400000
             OR (length(pimg->>'image_data') % 4) <> 0
             OR pimg->>'image_data' !~ '^[A-Za-z0-9+/]+={0,2}$' THEN
            RAISE EXCEPTION 'Product image is not valid base64 image data.';
          END IF;
        END IF;
        -- image_id falls back to 'primary' — the backfilled constant — so a
        -- legacy payload (no image_id) upserts the existing row instead of
        -- forking a duplicate under the new 3-column key.
        INSERT INTO public.product_images (
          customer_id, product_id, image_id, sort_order, image_data,
          created_at, updated_at, deleted_at, received_at)
        VALUES (
          p_customer, pimg->>'product_id',
          COALESCE(NULLIF(pimg->>'image_id', ''), 'primary'),
          COALESCE((pimg->>'sort_order')::int, 0),
          NULLIF(pimg->>'image_data', ''),
          COALESCE((pimg->>'created_at')::timestamptz, now()),
          COALESCE((pimg->>'updated_at')::timestamptz, now()),
          NULLIF(pimg->>'deleted_at', '')::timestamptz,
          now())
        ON CONFLICT (customer_id, product_id, image_id) DO UPDATE SET
          image_data = EXCLUDED.image_data,
          sort_order = EXCLUDED.sort_order,
          updated_at = EXCLUDED.updated_at,
          deleted_at = EXCLUDED.deleted_at
        WHERE public.product_images.updated_at IS NULL
           OR public.product_images.updated_at < EXCLUDED.updated_at;

      ELSIF rec.entity_type = 'stock_operation' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        so := rec.payload->'stock_operation';
        IF so IS NULL OR jsonb_typeof(so) <> 'object' THEN
          RAISE EXCEPTION 'Stock operation payload is missing.';
        END IF;
        IF COALESCE(so->>'kind', '') NOT IN
             ('ADJUSTMENT', 'TRANSFER', 'STOCKTAKE', 'PURCHASE_RECEIPT')
           OR COALESCE(so->>'status', '') NOT IN ('DRAFT', 'POSTED', 'CANCELLED') THEN
          RAISE EXCEPTION 'Stock operation has an invalid kind or status.';
        END IF;
        -- Every referenced store and stock row must have landed first;
        -- deferral keeps the entry PENDING for the next pass, never a
        -- permanent rejection for ordinary replication lag.
        IF NOT EXISTS (
          SELECT 1 FROM public.stores
          WHERE customer_id = p_customer AND id = so->>'store_id'
            AND deleted_at IS NULL
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: store has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NULLIF(so->>'to_store_id', '') IS NOT NULL AND NOT EXISTS (
          SELECT 1 FROM public.stores
          WHERE customer_id = p_customer AND id = so->>'to_store_id'
            AND deleted_at IS NULL
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: destination store has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF EXISTS (
          SELECT 1
          FROM pg_catalog.jsonb_array_elements(
            COALESCE(rec.payload->'stock_movements', '[]'::jsonb)) AS mv(value)
          WHERE jsonb_typeof(mv.value) = 'object'
            -- TRANSFER_IN and PURCHASE_RECEIPT legitimately have no stock
            -- row yet: the apply helper creates the destination row, so
            -- they must not defer.
            AND upper(COALESCE(mv.value->>'kind', '')) <> 'TRANSFER_IN'
            AND upper(COALESCE(mv.value->>'kind', '')) <> 'PURCHASE_RECEIPT'
            AND NOT EXISTS (
              SELECT 1 FROM public.store_inventory si
              WHERE si.customer_id = p_customer
                AND si.store_id = mv.value->>'store_id'
                AND si.product_id = mv.value->>'product_id'
                AND si.deleted_at IS NULL
            )
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: stock row has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF EXISTS (
          SELECT 1
          FROM pg_catalog.jsonb_array_elements(
            COALESCE(rec.payload->'stocktake_lines', '[]'::jsonb)) AS ln(value)
          WHERE jsonb_typeof(ln.value) = 'object'
            AND NOT EXISTS (
              SELECT 1 FROM public.pos_products pp
              WHERE pp.customer_id = p_customer
                AND pp.id = ln.value->>'product_id'
            )
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: product has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        PERFORM public.pos_apply_stock_operation(
          p_customer, rec.entity_id, rec.payload, v_actor_id);

      ELSIF rec.entity_type = 'supplier' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        sup := rec.payload->'supplier';
        IF sup IS NULL OR jsonb_typeof(sup) <> 'object'
           OR NULLIF(btrim(COALESCE(sup->>'name', '')), '') IS NULL THEN
          RAISE EXCEPTION 'Supplier payload is missing or unnamed.';
        END IF;
        -- Mutable master data: newest payload wins, archive state rides
        -- along so a later unarchive/archive converges on every device.
        INSERT INTO public.suppliers (
          customer_id, id, name, contact_person, phone, email, address,
          notes, archived_at, created_by, created_at, updated_at,
          received_at)
        VALUES (
          p_customer, rec.entity_id, btrim(sup->>'name'),
          sup->>'contact_person', sup->>'phone', sup->>'email',
          sup->>'address', sup->>'notes',
          NULLIF(sup->>'archived_at', '')::timestamptz,
          COALESCE(NULLIF(sup->>'created_by', ''), v_actor_id),
          COALESCE((sup->>'created_at')::timestamptz, now()),
          COALESCE((sup->>'updated_at')::timestamptz, now()), now())
        ON CONFLICT (customer_id, id) DO UPDATE SET
          name = EXCLUDED.name,
          contact_person = EXCLUDED.contact_person,
          phone = EXCLUDED.phone,
          email = EXCLUDED.email,
          address = EXCLUDED.address,
          notes = EXCLUDED.notes,
          archived_at = EXCLUDED.archived_at,
          updated_at = EXCLUDED.updated_at,
          received_at = now();

      ELSIF rec.entity_type = 'purchase_order' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        po := rec.payload->'purchase_order';
        IF po IS NULL OR jsonb_typeof(po) <> 'object'
           OR NULLIF(po->>'supplier_id', '') IS NULL
           OR NULLIF(po->>'store_id', '') IS NULL
           OR COALESCE(po->>'status', '') NOT IN
              ('DRAFT', 'ORDERED', 'PARTIALLY_RECEIVED', 'FULLY_RECEIVED',
               'CANCELLED') THEN
          RAISE EXCEPTION 'Purchase order payload is missing or invalid.';
        END IF;
        -- Parent dependencies must have landed; deferral keeps the entry
        -- PENDING for the next pass rather than rejecting valid offline work.
        IF NOT EXISTS (
          SELECT 1 FROM public.suppliers
          WHERE customer_id = p_customer AND id = po->>'supplier_id'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: supplier has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.stores
          WHERE customer_id = p_customer AND id = po->>'store_id'
            AND deleted_at IS NULL
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: store has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        -- An archived supplier may still own historical orders; only NEW
        -- order creation is blocked locally, so the server mirrors rows
        -- as sent and lets the receipt path enforce receive eligibility.
        INSERT INTO public.purchase_orders (
          customer_id, id, supplier_id, store_id, status, notes,
          created_by, created_at, updated_at, submitted_at, cancelled_at,
          completed_at, received_at)
        VALUES (
          p_customer, rec.entity_id, po->>'supplier_id', po->>'store_id',
          po->>'status', po->>'notes',
          COALESCE(NULLIF(po->>'created_by', ''), v_actor_id),
          COALESCE((po->>'created_at')::timestamptz, now()),
          COALESCE((po->>'updated_at')::timestamptz, now()),
          NULLIF(po->>'submitted_at', '')::timestamptz,
          NULLIF(po->>'cancelled_at', '')::timestamptz,
          NULLIF(po->>'completed_at', '')::timestamptz, now())
        ON CONFLICT (customer_id, id) DO UPDATE SET
          supplier_id = EXCLUDED.supplier_id,
          store_id = EXCLUDED.store_id,
          status = EXCLUDED.status,
          notes = EXCLUDED.notes,
          submitted_at = COALESCE(
            public.purchase_orders.submitted_at, EXCLUDED.submitted_at),
          cancelled_at = COALESCE(
            public.purchase_orders.cancelled_at, EXCLUDED.cancelled_at),
          completed_at = COALESCE(
            public.purchase_orders.completed_at, EXCLUDED.completed_at),
          updated_at = EXCLUDED.updated_at,
          received_at = now();
        SELECT status INTO v_ord_status FROM public.purchase_orders
         WHERE customer_id = p_customer AND id = rec.entity_id;
        -- A draft push carries the order's whole line set. Lines the device
        -- no longer has are dropped first, so a re-added product (new line
        -- id, same product) does not trip the one-line-per-product key.
        IF v_ord_status = 'DRAFT'
           AND jsonb_typeof(rec.payload->'purchase_order_lines') = 'array'
           AND jsonb_array_length(rec.payload->'purchase_order_lines') > 0 THEN
          DELETE FROM public.purchase_order_lines ol
          WHERE ol.customer_id = p_customer AND ol.order_id = rec.entity_id
            AND ol.received_milliunits = 0
            AND NOT EXISTS (
              SELECT 1 FROM pg_catalog.jsonb_array_elements(
                rec.payload->'purchase_order_lines') AS l(value)
              WHERE l.value->>'id' = ol.id);
        END IF;
        -- Lines: identity fields are immutable once the order leaves DRAFT;
        -- received_milliunits is server-authoritative and never taken
        -- from the client payload.
        FOR pol IN
          SELECT value FROM pg_catalog.jsonb_array_elements(
            COALESCE(rec.payload->'purchase_order_lines', '[]'::jsonb))
            AS l(value)
          WHERE jsonb_typeof(l.value) = 'object'
        LOOP
          IF NULLIF(pol->>'product_id', '') IS NULL
             OR (pol->>'ordered_milliunits')::bigint IS NULL
             OR (pol->>'ordered_milliunits')::bigint <= 0
             OR (pol->>'unit_cost_minor_units')::bigint IS NULL
             OR (pol->>'unit_cost_minor_units')::bigint < 0 THEN
            RAISE EXCEPTION 'Purchase order line payload is invalid.';
          END IF;
          IF NOT EXISTS (
            SELECT 1 FROM public.pos_products pp
            WHERE pp.customer_id = p_customer
              AND pp.id = pol->>'product_id'
          ) THEN
            UPDATE public.sync_mirror
            SET apply_error = 'DEFERRED: product has not landed yet.',
                received_at = now()
            WHERE customer_id = p_customer
              AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
            deferred := deferred + 1;
            CONTINUE;
          END IF;
          IF v_ord_status = 'DRAFT' THEN
            -- Editable draft: header fields and lines may be restated.
            -- received_milliunits stays server-owned (always 0 on a draft).
            INSERT INTO public.purchase_order_lines (
              customer_id, id, order_id, product_id, line_no, description,
              ordered_milliunits, received_milliunits,
              unit_cost_minor_units, received_at)
            VALUES (
              p_customer, pol->>'id', rec.entity_id,
              pol->>'product_id',
              COALESCE((pol->>'line_no')::int, 0) + 1,
              pol->>'description',
              (pol->>'ordered_milliunits')::bigint, 0,
              (pol->>'unit_cost_minor_units')::bigint, now())
            ON CONFLICT (customer_id, id) DO UPDATE SET
              ordered_milliunits = EXCLUDED.ordered_milliunits,
              unit_cost_minor_units = EXCLUDED.unit_cost_minor_units,
              description = EXCLUDED.description,
              line_no = EXCLUDED.line_no,
              received_at = now();
          ELSE
            -- Ordered and beyond: lines are immutable identity. A replayed
            -- payload can only restate the same line, never rewrite it;
            -- received projections are owned by the receipt apply path.
            INSERT INTO public.purchase_order_lines (
              customer_id, id, order_id, product_id, line_no, description,
              ordered_milliunits, received_milliunits,
              unit_cost_minor_units, received_at)
            VALUES (
              p_customer, pol->>'id', rec.entity_id,
              pol->>'product_id',
              COALESCE((pol->>'line_no')::int, 0) + 1,
              pol->>'description',
              (pol->>'ordered_milliunits')::bigint, 0,
              (pol->>'unit_cost_minor_units')::bigint, now())
            ON CONFLICT (customer_id, id) DO NOTHING;
          END IF;
        END LOOP;

      ELSIF rec.entity_type = 'purchase_receipt' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        rc := rec.payload->'purchase_receipt';
        IF rc IS NULL OR jsonb_typeof(rc) <> 'object'
           OR NULLIF(rc->>'order_id', '') IS NULL
           OR NULLIF(rc->>'store_id', '') IS NULL THEN
          RAISE EXCEPTION 'Purchase receipt payload is missing.';
        END IF;
        -- Defer until every parent reference has landed: order, store and
        -- each line's product. Missing deps keep the entry PENDING.
        IF NOT EXISTS (
          SELECT 1 FROM public.purchase_orders po
          WHERE po.customer_id = p_customer AND po.id = rc->>'order_id'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: purchase order has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.stores
          WHERE customer_id = p_customer AND id = rc->>'store_id'
            AND deleted_at IS NULL
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: store has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF EXISTS (
          SELECT 1
          FROM pg_catalog.jsonb_array_elements(
            COALESCE(rec.payload->'purchase_receipt_lines', '[]'::jsonb))
            AS rl(value)
          WHERE jsonb_typeof(rl.value) = 'object'
            AND NOT EXISTS (
              SELECT 1 FROM public.pos_products pp
              WHERE pp.customer_id = p_customer
                AND pp.id = rl.value->>'product_id'
            )
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: product has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        PERFORM public.pos_apply_purchase_receipt(
          p_customer, rec.entity_id, rec.payload, v_actor_id);

      ELSIF rec.entity_type = 'direct_purchase' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        dp := rec.payload->'direct_purchase';
        IF dp IS NULL OR jsonb_typeof(dp) <> 'object'
           OR NULLIF(dp->>'store_id', '') IS NULL
           OR upper(COALESCE(dp->>'payment_method', '')) NOT IN
              ('CASH', 'BANK', 'LOAN') THEN
          RAISE EXCEPTION 'Direct purchase payload is missing or invalid.';
        END IF;
        -- Defer until every parent reference has landed: store and each
        -- line's product. Missing deps keep the entry PENDING.
        IF NOT EXISTS (
          SELECT 1 FROM public.stores
          WHERE customer_id = p_customer AND id = dp->>'store_id'
            AND deleted_at IS NULL
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: store has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF EXISTS (
          SELECT 1
          FROM pg_catalog.jsonb_array_elements(
            COALESCE(rec.payload->'direct_purchase_lines', '[]'::jsonb))
            AS dl(value)
          WHERE jsonb_typeof(dl.value) = 'object'
            AND NOT EXISTS (
              SELECT 1 FROM public.pos_products pp
              WHERE pp.customer_id = p_customer
                AND pp.id = dl.value->>'product_id'
            )
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: product has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        PERFORM public.pos_apply_direct_purchase(
          p_customer, rec.entity_id, rec.payload, v_actor_id);

      ELSE
        RAISE EXCEPTION 'Unknown entity type: %', rec.entity_type;
      END IF;

      UPDATE public.sync_mirror
      SET apply_status = 'APPLIED', applied_at = now(), apply_error = NULL
      WHERE customer_id = p_customer
        AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
      applied := applied + 1;

    EXCEPTION WHEN OTHERS THEN
      -- An ambiguity discovered after the pre-check (a concurrent link or
      -- delete) is still not a permanent refusal: leave the row PENDING so
      -- the operator can resolve it and the client keeps the outbox entry.
      IF SQLERRM LIKE 'LEGACY_REVERSAL_AMBIGUOUS:%' THEN
        UPDATE public.sync_mirror
        SET apply_error = SQLERRM,
            applied_at = NULL,
            received_at = now()
        WHERE customer_id = p_customer
          AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
        deferred := deferred + 1;
      ELSIF public.pos_sync_error_retryable(SQLSTATE) THEN
        -- Transient infrastructure/transaction failures must NOT become
        -- permanent rejections: a deadlock, serialization failure, lock timeout,
        -- cancelled query, dropped connection, or server shutdown says nothing
        -- about the record's validity. Leave the row PENDING with a RETRYABLE
        -- marker so the next apply pass (or the client's next push) tries again.
        -- Everything else — validation, authorization, FK/check violations,
        -- our own RAISE EXCEPTION business refusals (P0001) — is a permanent
        -- REJECTED the client quarantines for the operator.
        UPDATE public.sync_mirror
        SET apply_error = 'RETRYABLE: ' || SQLERRM,
            applied_at = NULL,
            received_at = now()
        WHERE customer_id = p_customer
          AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
        retryable := retryable + 1;
      ELSE
        UPDATE public.sync_mirror
        SET apply_status = 'REJECTED', applied_at = now(), apply_error = SQLERRM
        WHERE customer_id = p_customer
          AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
        rejected := rejected + 1;
      END IF;
    END;
  END LOOP;

  SELECT count(*) INTO left_over FROM public.sync_mirror
  WHERE customer_id = p_customer AND apply_status = 'PENDING';

  RETURN jsonb_build_object(
    'applied', applied, 'rejected', rejected, 'pending', left_over,
    'deferred', deferred, 'retryable', retryable);
END;
$function$;

REVOKE ALL ON FUNCTION public.pos_sync_apply_inventory_base(uuid, integer, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_sync_apply_inventory_base(uuid, integer, text)
  TO "service_role", "postgres";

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
  v_old_norm    jsonb := '[]'::jsonb;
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
  v_mv_sum      bigint;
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

  -- Old lines carry their own factor, but a NULL one was billed in the
  -- product's BIGGEST unit: resolve it from the product's current chain so
  -- every smallest-unit conversion below is exact (never assume 1000).
  v_old_norm := '[]'::jsonb;
  FOR v_line IN
    SELECT value FROM pg_catalog.jsonb_array_elements(v_old_lines)
    WHERE jsonb_typeof(value) = 'object'
  LOOP
    v_factor := COALESCE((v_line->>'unit_factor_milliunits')::bigint, 0);
    IF v_factor <= 0 THEN
      v_factors := public.pos_product_unit_factors(
        p_customer, v_line->>'product_id');
      v_factor := CASE
        WHEN v_factors IS NULL
             OR array_length(v_factors, 1) IS NULL THEN 1000
        ELSE v_factors[array_length(v_factors, 1)]
      END;
    END IF;
    v_old_norm := v_old_norm
      || (v_line || jsonb_build_object('unit_factor_milliunits', v_factor));
  END LOOP;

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

  -- Step 1: per product+store delta in smallest-unit milliunits, computed
  -- as new - old (the convention every consumer below uses). Same store:
  -- new - old nets out. Store change: -old at the old store, +new at the
  -- new store. Factors are never NULL here (v_old_norm resolved them).
  FOR v_touch IN
    WITH moves AS (
      SELECT o.value->>'product_id' AS product_id,
             v_old_store AS store_id,
             -((o.value->>'quantity_milliunits')::bigint
               * (o.value->>'unit_factor_milliunits')::bigint / 1000)
               AS smallest
      FROM pg_catalog.jsonb_array_elements(v_old_norm) AS o(value)
      WHERE jsonb_typeof(o.value) = 'object'
      UNION ALL
      SELECT n.value->>'product_id',
             v_new_store,
             (n.value->>'quantity_milliunits')::bigint
               * (n.value->>'unit_factor_milliunits')::bigint / 1000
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

  -- H-e: stock self-check. Every touched product+store's on-hand must
  -- equal the signed movement sum; any drift raises and the whole edit
  -- (this function runs inside the caller's transaction) rolls back.
  FOR v_a_row IN SELECT * FROM pg_catalog.jsonb_array_elements(v_touched)
  LOOP
    SELECT COALESCE(si.on_hand_milliunits, 0)
      INTO v_onhand
      FROM public.store_inventory si
     WHERE si.customer_id = p_customer
       AND si.store_id = v_a_row->>'store_id'
       AND si.product_id = v_a_row->>'product_id'
       AND si.deleted_at IS NULL;
    v_onhand := COALESCE(v_onhand, 0);
    SELECT COALESCE(SUM(
             CASE WHEN sm.kind IN ('SALE_DEDUCTION', 'ADJUSTMENT_OUT',
                                   'TRANSFER_OUT', 'STOCKTAKE_OUT')
                  THEN -sm.quantity_milliunits
                  ELSE sm.quantity_milliunits
             END), 0)
      INTO v_mv_sum
      FROM public.stock_movements sm
     WHERE sm.customer_id = p_customer
       AND sm.store_id = v_a_row->>'store_id'
       AND sm.product_id = v_a_row->>'product_id';
    IF v_onhand IS DISTINCT FROM COALESCE(v_mv_sum, 0) THEN
      RAISE EXCEPTION 'Stock check failed; nothing was changed.';
    END IF;
  END LOOP;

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
      SELECT value FROM pg_catalog.jsonb_array_elements(v_old_norm)
      WHERE (value)->>'product_id' = v_a_row->>'product_id'
    LOOP
      v_old_q := v_old_q + (v_line->>'quantity_milliunits')::bigint
                 * (v_line->>'unit_factor_milliunits')::bigint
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
     SET edited_at = v_created_at, edit_count = v_rev_no,
         store_id = v_new_store,
         notes = CASE WHEN p_payload ? 'notes'
                      THEN NULLIF(btrim(p_payload->>'notes'), '')
                      ELSE notes END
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

REVOKE ALL ON FUNCTION public.pos_biggest_unit_factor(text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_biggest_unit_factor(text)
  TO "service_role", "postgres";

CREATE OR REPLACE FUNCTION public.pos_apply_direct_purchase(
  p_customer uuid,
  p_entity_id text,
  p_payload jsonb,
  p_actor_id text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  dp        jsonb := p_payload->'direct_purchase';
  v_store_id text := dp->>'store_id';
  v_method  text := upper(COALESCE(dp->>'payment_method', ''));
  v_notes   text := dp->>'notes';
  v_status  text := upper(COALESCE(dp->>'status', 'POSTED'));
  -- The purchaser IS the verified actor resolved from the staged grant —
  -- the payload's purchased_by is never trusted. A same-tenant id in the
  -- payload cannot re-attribute the purchase, and a deferred row whose
  -- grant was refreshed by a later pusher still attributes to whoever the
  -- gateway authenticated, so legitimate offline purchases always apply.
  v_purchased_by text := p_actor_id;
  v_purchased_at timestamptz := COALESCE((dp->>'purchased_at')::timestamptz, now());
  v_created_at   timestamptz := COALESCE((dp->>'created_at')::timestamptz, now());
  v_op_id    text := 'dp-' || p_entity_id;
  v_existing record;
  v_line     jsonb;
  v_qty      bigint;
  v_cost     bigint;
  v_factor   bigint;
  v_factors  bigint[];
  v_seen     int;
  v_now      timestamptz := now();
BEGIN
  IF p_customer IS NULL OR p_entity_id IS NULL OR p_actor_id IS NULL THEN
    RAISE EXCEPTION 'Direct purchase requires tenant, id, and actor.';
  END IF;
  IF dp IS NULL OR jsonb_typeof(dp) <> 'object'
     OR v_store_id IS NULL THEN
    RAISE EXCEPTION 'Direct purchase payload is missing.';
  END IF;
  IF v_method NOT IN ('CASH', 'BANK', 'LOAN') THEN
    RAISE EXCEPTION 'Direct purchase has an invalid payment method.';
  END IF;
  IF v_status <> 'POSTED' THEN
    RAISE EXCEPTION 'Direct purchases only exist POSTED.';
  END IF;
  IF jsonb_array_length(COALESCE(p_payload->'direct_purchase_lines', '[]'::jsonb)) = 0 THEN
    RAISE EXCEPTION 'Direct purchase needs at least one line.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.pos_users
    WHERE customer_id = p_customer AND id = v_purchased_by) THEN
    RAISE EXCEPTION 'Purchase actor is not a tenant user.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.stores
    WHERE customer_id = p_customer AND id = v_store_id AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: store has not landed yet.';
  END IF;

  -- Idempotent replay: same id + same content returns quietly; same id +
  -- different content is an idempotency conflict, never silent success.
  -- Purchase identity is the complete request: header (store, method,
  -- normalized notes, purchaser, purchase timestamp) plus EVERY line in
  -- persisted order (line_no is business identity, so position matters)
  -- compared on product, name/unit snapshots, quantity, unit cost and —
  -- only when the stored row carries one — the billed-unit factor. Rows
  -- written before multi-unit purchasing have a NULL factor and were
  -- always billed in the biggest unit, so the factor is not part of
  -- their recorded identity (mirrors the local repository rule).
  SELECT * INTO v_existing
    FROM public.direct_purchases
    WHERE customer_id = p_customer AND id = p_entity_id;
  IF v_existing.id IS NOT NULL THEN
    IF v_existing.store_id <> v_store_id
       OR v_existing.payment_method <> v_method
       OR v_existing.purchased_by <> v_purchased_by
       OR v_existing.purchased_at <> v_purchased_at
       OR NULLIF(BTRIM(COALESCE(v_existing.notes, '')), '')
          IS DISTINCT FROM
          NULLIF(BTRIM(COALESCE(v_notes, '')), '')
       OR (SELECT count(*) FROM public.direct_purchase_lines dl
           WHERE dl.customer_id = p_customer AND dl.purchase_id = p_entity_id)
          <> jsonb_array_length(
               COALESCE(p_payload->'direct_purchase_lines', '[]'::jsonb))
       OR EXISTS (
         SELECT 1
         FROM (
           SELECT dl.product_id, dl.product_name, dl.unit,
                  dl.quantity_milliunits, dl.unit_cost_minor_units,
                  dl.unit_factor_milliunits,
                  dl.line_no,
                  row_number() OVER (ORDER BY dl.line_no) AS ord
           FROM public.direct_purchase_lines dl
           WHERE dl.customer_id = p_customer
             AND dl.purchase_id = p_entity_id
         ) s
         FULL OUTER JOIN (
           SELECT l.value->>'product_id' AS product_id,
                  btrim(l.value->>'product_name') AS product_name,
                  btrim(l.value->>'unit') AS unit,
                  (l.value->>'quantity_milliunits')::bigint
                    AS quantity_milliunits,
                  (l.value->>'unit_cost_minor_units')::bigint
                    AS unit_cost_minor_units,
                  CASE WHEN jsonb_typeof(l.value->'unit_factor_milliunits')
                            = 'number'
                       THEN (l.value->>'unit_factor_milliunits')::bigint
                       ELSE NULL END AS unit_factor_milliunits,
                  COALESCE((l.value->>'line_no')::int, -1) AS line_no,
                  l.ord
           FROM pg_catalog.jsonb_array_elements(
             COALESCE(p_payload->'direct_purchase_lines', '[]'::jsonb))
             WITH ORDINALITY AS l(value, ord)
           WHERE jsonb_typeof(l.value) = 'object'
         ) p ON p.ord = s.ord
         WHERE s.ord IS NULL OR p.ord IS NULL
            OR s.product_id IS DISTINCT FROM p.product_id
            OR s.product_name IS DISTINCT FROM p.product_name
            OR s.unit IS DISTINCT FROM p.unit
            OR s.quantity_milliunits IS DISTINCT FROM p.quantity_milliunits
            OR s.unit_cost_minor_units IS DISTINCT FROM p.unit_cost_minor_units
            OR (s.unit_factor_milliunits IS NOT NULL
                AND s.unit_factor_milliunits
                    IS DISTINCT FROM p.unit_factor_milliunits)
            OR s.line_no IS DISTINCT FROM p.line_no) THEN
      RAISE EXCEPTION 'DIRECT_PURCHASE_IDENTITY_CONFLICT: purchase data differs.';
    END IF;
    RETURN;
  END IF;

  -- Validate every line BEFORE writing anything: positive quantity,
  -- non-negative price, existing product, non-empty name/unit snapshots.
  FOR v_line IN
    SELECT value FROM pg_catalog.jsonb_array_elements(
      p_payload->'direct_purchase_lines') AS l(value)
    WHERE jsonb_typeof(l.value) = 'object'
  LOOP
    v_qty  := (v_line->>'quantity_milliunits')::bigint;
    v_cost := (v_line->>'unit_cost_minor_units')::bigint;
    IF NULLIF(v_line->>'product_id', '') IS NULL
       OR v_qty IS NULL OR v_qty <= 0
       OR v_cost IS NULL OR v_cost < 0
       OR NULLIF(btrim(COALESCE(v_line->>'product_name', '')), '') IS NULL
       OR NULLIF(btrim(COALESCE(v_line->>'unit', '')), '') IS NULL THEN
      RAISE EXCEPTION 'Direct purchase line payload is invalid.';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.pos_products pp
      WHERE pp.customer_id = p_customer AND pp.id = v_line->>'product_id'
    ) THEN
      RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: product has not landed yet.';
    END IF;
    -- The billed-unit factor is a snapshot, but it must still be one of
    -- the product's configured chain factors — never a client-invented
    -- number. NULL (pre-multi-unit rows, always billed in the biggest
    -- unit) skips the check; a product that has not landed is already
    -- rejected above.
    IF jsonb_typeof(v_line->'unit_factor_milliunits') = 'number' THEN
      v_factor := (v_line->>'unit_factor_milliunits')::bigint;
      v_factors := public.pos_product_unit_factors(
        p_customer, v_line->>'product_id');
      IF v_factors IS NOT NULL AND NOT (v_factor = ANY(v_factors)) THEN
        RAISE EXCEPTION
          'Direct purchase line bills a unit the product is not configured for.';
      END IF;
    END IF;
  END LOOP;

  INSERT INTO public.direct_purchases (
    customer_id, id, store_id, payment_method, notes, status,
    purchased_by, purchased_at, created_at, received_at)
  VALUES (
    p_customer, p_entity_id, v_store_id, v_method, v_notes, 'POSTED',
    v_purchased_by, v_purchased_at, v_created_at, v_now);

  INSERT INTO public.direct_purchase_lines (
    customer_id, id, purchase_id, line_no, product_id, product_name, unit,
    quantity_milliunits, unit_cost_minor_units, unit_factor_milliunits,
    workers_price_minor_units, received_at)
  SELECT p_customer, l.value->>'id', p_entity_id,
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
                            public.pos_biggest_unit_factor(pp.pack_units_json)) * 2
                        + COALESCE(public.pos_biggest_unit_factor(pp.pack_units_json), 1000))
                        / (COALESCE(public.pos_biggest_unit_factor(pp.pack_units_json), 1000) * 2)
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
  ON CONFLICT (customer_id, id) DO NOTHING;

  -- Stock effect: delegate to the single authoritative stock-operation
  -- path. The purchase payload carries the deterministic operation header
  -- ('dp-<purchaseId>') and its PURCHASE_RECEIPT movements.
  PERFORM public.pos_apply_stock_operation(
    p_customer, v_op_id,
    jsonb_build_object(
      'stock_operation', p_payload->'stock_operation',
      'stock_movements', p_payload->'stock_movements'),
    v_purchased_by);
END;
$$;

REVOKE ALL ON FUNCTION public.pos_apply_direct_purchase(uuid, text, jsonb, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_apply_direct_purchase(uuid, text, jsonb, text)
  TO "service_role";
GRANT EXECUTE ON FUNCTION public.pos_apply_direct_purchase(uuid, text, jsonb, text)
  TO "postgres";

CREATE OR REPLACE FUNCTION public.pos_bulk_order_take_core(
  p_customer uuid,
  p_actor    text,
  p_payload  jsonb
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_take      jsonb := p_payload->'bulk_order_take';
  v_id        text;
  v_order_id  text;
  v_line_id   text;
  v_kind      text;
  v_qty       bigint;
  v_op_id     text;
  v_created_at timestamptz;
  v_order     public.bulk_orders%ROWTYPE;
  v_line      public.bulk_order_lines%ROWTYPE;
  v_taken     bigint;
  v_active    bigint;
  v_untaken   bigint;
  v_owner     boolean;
  v_so        jsonb;
  v_apply     jsonb;
  v_src_kind  text;
  v_mv_kind   text;
  v_smallest  bigint;
  v_inserted  int;
  v_mv        jsonb;
  v_mv_count  int := 0;
BEGIN
  IF v_take IS NULL OR jsonb_typeof(v_take) <> 'object' THEN
    RAISE EXCEPTION 'Bulk order take payload is missing.';
  END IF;
  v_id := v_take->>'id';
  v_order_id := v_take->>'order_id';
  v_line_id := v_take->>'line_id';
  v_kind := upper(COALESCE(v_take->>'kind', ''));
  v_qty := COALESCE((v_take->>'quantity_milliunits')::bigint, 0);
  IF v_id IS NULL OR v_order_id IS NULL OR v_line_id IS NULL
     OR v_qty <= 0 THEN
    RAISE EXCEPTION 'Bulk order take payload is incomplete.';
  END IF;
  IF v_kind NOT IN ('TAKE', 'RETURN') THEN
    RAISE EXCEPTION 'Bulk order take kind is invalid.';
  END IF;
  v_created_at := COALESCE(
    NULLIF(v_take->>'created_at', '')::timestamptz, now());
  v_owner := public.pos_bulk_order_is_owner(p_customer, p_actor);

  SELECT * INTO v_order
    FROM public.bulk_orders
    WHERE customer_id = p_customer AND id = v_order_id
    FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Bulk order has not landed.';
  END IF;
  SELECT * INTO v_line
    FROM public.bulk_order_lines
    WHERE customer_id = p_customer AND id = v_line_id
    FOR UPDATE;
  IF NOT FOUND OR v_line.order_id IS DISTINCT FROM v_order_id THEN
    RAISE EXCEPTION 'Bulk order line has not landed.';
  END IF;
  IF v_order.status <> 'OPEN' THEN
    RAISE EXCEPTION 'Bulk order is not open.';
  END IF;

  v_active := v_line.quantity_milliunits - v_line.cancelled_milliunits;
  v_taken := public.pos_bulk_order_line_taken(p_customer, v_line_id);
  v_untaken := v_active - v_taken;

  IF v_kind = 'TAKE' THEN
    IF NOT v_owner THEN
      PERFORM public.pos_require_feature(
        p_customer, p_actor, 'bulk_orders_take');
    END IF;
    IF v_order.released_at IS NULL THEN
      RAISE EXCEPTION 'Bulk order is not released.';
    END IF;
    IF v_qty > v_untaken THEN
      RAISE EXCEPTION 'Take exceeds the untaken quantity.';
    END IF;
  ELSE
    IF NOT v_owner THEN
      RAISE EXCEPTION 'Only an active owner can return bulk order goods.';
    END IF;
    IF v_qty > v_taken THEN
      RAISE EXCEPTION 'Return exceeds the taken quantity.';
    END IF;
  END IF;

  v_src_kind := CASE WHEN v_kind = 'TAKE'
    THEN 'BULK_ORDER_TAKE' ELSE 'BULK_ORDER_RETURN' END;
  v_mv_kind := CASE WHEN v_kind = 'TAKE'
    THEN 'ADJUSTMENT_OUT' ELSE 'ADJUSTMENT_IN' END;
  v_smallest := public.pos_billed_to_smallest(
    v_qty, v_line.unit_factor_milliunits);

  v_so := p_payload->'stock_operation';
  IF v_so IS NOT NULL AND jsonb_typeof(v_so) = 'object' THEN
    -- Sync path: the client built the operation; verify its identity and
    -- its single movement, then replay it through the stock engine.
    v_op_id := COALESCE(NULLIF(v_so->>'id', ''), v_take->>'stock_operation_id');
    IF upper(COALESCE(v_so->>'kind', '')) <> 'ADJUSTMENT'
       OR upper(COALESCE(v_so->>'status', '')) <> 'POSTED'
       OR v_so->>'source_kind' IS DISTINCT FROM v_src_kind
       OR v_so->>'source_id' IS DISTINCT FROM v_id
       OR v_so->>'store_id' IS DISTINCT FROM v_order.store_id THEN
      RAISE EXCEPTION 'Bulk order take stock operation is invalid.';
    END IF;
    FOR v_mv IN
      SELECT value FROM pg_catalog.jsonb_array_elements(
        COALESCE(p_payload->'stock_movements', '[]'::jsonb)) AS m(value)
      WHERE jsonb_typeof(m.value) = 'object'
    LOOP
      v_mv_count := v_mv_count + 1;
      IF v_mv->>'product_id' IS DISTINCT FROM v_line.product_id
         OR upper(COALESCE(v_mv->>'kind', '')) <> v_mv_kind
         OR (v_mv->>'quantity_milliunits')::bigint <> v_smallest THEN
        RAISE EXCEPTION 'Bulk order take movement does not match the line.';
      END IF;
    END LOOP;
    IF v_mv_count <> 1 THEN
      RAISE EXCEPTION 'Bulk order take needs exactly one stock movement.';
    END IF;
    v_apply := jsonb_build_object(
      'stock_operation', v_so,
      'stocktake_lines', COALESCE(p_payload->'stocktake_lines', '[]'::jsonb),
      'stock_movements', COALESCE(p_payload->'stock_movements', '[]'::jsonb));
  ELSE
    -- Web path: build the operation here so pos-api stays a thin wrapper.
    v_op_id := COALESCE(
      NULLIF(v_take->>'stock_operation_id', ''),
      gen_random_uuid()::text);
    v_apply := jsonb_build_object(
      'stock_operation', jsonb_build_object(
        'id', v_op_id,
        'kind', 'ADJUSTMENT',
        'status', 'POSTED',
        'store_id', v_order.store_id,
        'notes', 'BULK_ORDER_TAKE',
        'source_kind', v_src_kind,
        'source_id', v_id,
        'created_by', p_actor,
        'created_at', v_created_at,
        'posted_at', now()),
      'stocktake_lines', '[]'::jsonb,
      'stock_movements', jsonb_build_array(jsonb_build_object(
        'id', v_op_id || ':0',
        'operation_id', v_op_id,
        'kind', v_mv_kind,
        'store_id', v_order.store_id,
        'product_id', v_line.product_id,
        'quantity_milliunits', v_smallest,
        'unit_cost_mm', CASE WHEN v_kind = 'RETURN' THEN COALESCE(
          v_line.unit_cost_mm,
          (SELECT pp.avg_cost_mm FROM public.pos_products pp
           WHERE pp.customer_id = p_customer AND pp.id = v_line.product_id))
        ELSE NULL END,
        'occurred_at', v_created_at,
        'created_at', v_created_at)));
  END IF;

  -- Replay guard: the take row is the idempotency key. A second delivery
  -- inserts nothing and never touches stock again.
  INSERT INTO public.bulk_order_takes (
    customer_id, id, order_id, line_id, kind, quantity_milliunits,
    stock_operation_id, created_by, created_at, received_at)
  VALUES (
    p_customer, v_id, v_order_id, v_line_id, v_kind, v_qty,
    v_op_id, p_actor, v_created_at, now())
  ON CONFLICT (customer_id, id) DO NOTHING;
  GET DIAGNOSTICS v_inserted = ROW_COUNT;
  IF v_inserted = 0 THEN
    RETURN;
  END IF;

  -- Stock last: a refusal (negative on-hand, missing stock row) rolls the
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
$function$;

REVOKE ALL ON FUNCTION public.pos_bulk_order_take_core(uuid, text, jsonb)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_take_core(uuid, text, jsonb)
  TO "service_role", "postgres";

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


-- ===========================================================================
-- H2: bulk-order CASH payments count IN FULL (items part + workers part) in
-- every drawer figure, and register-day debits exclude WORKERS_PAY payouts
-- (the drawer total still subtracts every withdrawal). One CREATE per
-- function — never copied twice.
-- ===========================================================================

CREATE OR REPLACE FUNCTION public.pos_register_drawer_at(
  p_customer uuid,
  p_bound timestamptz
)
RETURNS bigint
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT COALESCE(
    (SELECT opening_cash_minor_units FROM public.shifts
      WHERE customer_id = p_customer
      ORDER BY opened_at NULLS LAST, id
      LIMIT 1), 0)
  + COALESCE((
      SELECT SUM(
        COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
             AND sp.method = 'CASH'),
          CASE WHEN sales.payment_method = 'CASH'
               THEN sales.total_minor_units ELSE 0 END))
      FROM public.sales
      WHERE customer_id = p_customer AND status = 'COMPLETED'
        AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
        AND sales.created_at < p_bound), 0)
  + COALESCE((
      SELECT SUM(cr.cash_minor_units) FROM public.credit_repayments cr
      WHERE cr.customer_id = p_customer
        AND NOT public.pos_is_demo(p_customer, cr.created_by)
        AND cr.created_at < p_bound), 0)
  + COALESCE((
      SELECT SUM(CASE WHEN bp.kind = 'PAYMENT' THEN bp.amount_minor_units
                 ELSE -bp.amount_minor_units END)
      FROM public.bulk_order_payments bp
      WHERE bp.customer_id = p_customer AND bp.method = 'CASH'
        AND bp.created_at < p_bound), 0)
  + COALESCE((
      SELECT SUM(pc.delta_minor_units) FROM public.sale_payment_changes pc
      WHERE pc.customer_id = p_customer AND pc.method = 'CASH'
        AND pc.created_at < p_bound), 0)
  - COALESCE((
      SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
      JOIN public.sales cs
        ON cs.customer_id = pk.customer_id AND cs.id = pk.sale_id
      WHERE pk.customer_id = p_customer AND pk.kind = 'CANCEL'
        AND pk.refund_method = 'CASH' AND cs.status = 'COMPLETED'
        AND pk.created_at < p_bound), 0)
  + COALESCE((
      SELECT SUM(CASE WHEN cm.type = 'DEPOSIT' THEN cm.amount_minor_units ELSE 0 END)
           - SUM(CASE WHEN cm.type IN ('WITHDRAWAL', 'EXPENSE')
                 THEN cm.amount_minor_units ELSE 0 END)
      FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at < p_bound), 0)
  - COALESCE((
      SELECT SUM(GREATEST(x.tender - x.cancels, 0)) FROM (
        SELECT COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
             AND sp.method = 'CASH'),
          CASE WHEN sales.payment_method = 'CASH'
               THEN sales.total_minor_units ELSE 0 END) AS tender,
          COALESCE((
            SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
            WHERE pk.customer_id = sales.customer_id AND pk.sale_id = sales.id
              AND pk.kind = 'CANCEL' AND pk.refund_method = 'CASH'), 0) AS cancels
        FROM public.sales
        WHERE customer_id = p_customer AND status = 'VOIDED'
          AND sales.payment_method <> 'LOAN'
          AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
          AND sales.voided_at < p_bound) x), 0)
$function$;
CREATE OR REPLACE FUNCTION public.pos_register_day(
  p_customer uuid,
  p_day date
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_start timestamptz := p_day::timestamp AT TIME ZONE 'Africa/Addis_Ababa';
  v_end timestamptz := v_start + interval '1 day';
  v_result jsonb;
BEGIN
  SELECT jsonb_build_object(
    'day', p_day,
    'drawer_start', public.pos_register_drawer_at(p_customer, v_start),
    'cash_sales', COALESCE((
      SELECT SUM(
        COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
             AND sp.method = 'CASH'),
          CASE WHEN sales.payment_method = 'CASH'
               THEN sales.total_minor_units ELSE 0 END))
      FROM public.sales
      WHERE customer_id = p_customer AND status = 'COMPLETED'
        AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
        AND sales.created_at >= v_start AND sales.created_at < v_end), 0),
    'bank_sales', COALESCE((
      SELECT SUM(
        COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
             AND sp.method = 'BANK'),
          CASE WHEN sales.payment_method = 'BANK'
               THEN sales.total_minor_units ELSE 0 END))
      FROM public.sales
      WHERE customer_id = p_customer AND status = 'COMPLETED'
        AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
        AND sales.created_at >= v_start AND sales.created_at < v_end), 0),
    -- A5/Round 4: refund rows of voided sales are not repayments; they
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
        AND cm.created_at >= v_start AND cm.created_at < v_end), 0),
    'credits_in', COALESCE((
      SELECT SUM(CASE WHEN cm.type = 'DEPOSIT' THEN cm.amount_minor_units ELSE 0 END)
      FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at >= v_start AND cm.created_at < v_end), 0),
    -- H2: the workers' pay payout is shown separately, not as an expense.
    'debits_out', COALESCE((
      SELECT SUM(CASE WHEN cm.type IN ('WITHDRAWAL', 'EXPENSE')
                 THEN cm.amount_minor_units ELSE 0 END)
      FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer
        AND (cm.purpose IS NULL OR cm.purpose <> 'WORKERS_PAY')
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at >= v_start AND cm.created_at < v_end), 0),
    'cash_refunds', COALESCE((
      SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
      JOIN public.sales cs
        ON cs.customer_id = pk.customer_id AND cs.id = pk.sale_id
      WHERE pk.customer_id = p_customer AND pk.kind = 'CANCEL'
        AND pk.refund_method = 'CASH' AND cs.status = 'COMPLETED'
        AND pk.created_at >= v_start AND pk.created_at < v_end), 0)
    + COALESCE((
      SELECT SUM(GREATEST(x.tender - x.cancels, 0)) FROM (
        SELECT COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
             AND sp.method = 'CASH'),
          CASE WHEN sales.payment_method = 'CASH'
               THEN sales.total_minor_units ELSE 0 END) AS tender,
          COALESCE((
            SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
            WHERE pk.customer_id = sales.customer_id AND pk.sale_id = sales.id
              AND pk.kind = 'CANCEL' AND pk.refund_method = 'CASH'), 0) AS cancels
        FROM public.sales
        WHERE customer_id = p_customer AND status = 'VOIDED'
          AND sales.payment_method <> 'LOAN'
          AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
          AND sales.voided_at >= v_start AND sales.voided_at < v_end) x), 0),
    'cash_payment_changes', COALESCE((
      SELECT SUM(pc.delta_minor_units) FROM public.sale_payment_changes pc
      WHERE pc.customer_id = p_customer AND pc.method = 'CASH'
        AND pc.created_at >= v_start AND pc.created_at < v_end), 0),
    'drawer_end', public.pos_register_drawer_at(p_customer, v_end),
    'sales_count', (
      SELECT COUNT(*) FROM public.sales
      WHERE customer_id = p_customer AND status = 'COMPLETED'
        AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
        AND sales.created_at >= v_start AND sales.created_at < v_end),
    'credits_count', (
      SELECT COUNT(*) FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer AND cm.type = 'DEPOSIT'
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at >= v_start AND cm.created_at < v_end),
    'debits_count', (
      SELECT COUNT(*) FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer
        AND cm.type IN ('WITHDRAWAL', 'EXPENSE')
        AND (cm.purpose IS NULL OR cm.purpose <> 'WORKERS_PAY')
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at >= v_start AND cm.created_at < v_end),
    'voided_count', (
      SELECT COUNT(*) FROM public.sales
      WHERE customer_id = p_customer AND status = 'VOIDED'
        AND sales.voided_at >= v_start AND sales.voided_at < v_end)
  ) INTO v_result;
  RETURN COALESCE(v_result, '{}'::jsonb);
END;
$function$;
CREATE OR REPLACE FUNCTION public.pos_register_days(
  p_customer uuid,
  p_start date,
  p_end date
)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT COALESCE(jsonb_agg(r ORDER BY r.day), '[]'::jsonb)
  FROM (
    WITH bounds AS (
      SELECT gs::date AS day,
             gs::timestamp AT TIME ZONE 'Africa/Addis_Ababa' AS day_start,
             gs::timestamp AT TIME ZONE 'Africa/Addis_Ababa'
               + interval '1 day' AS day_end
      FROM generate_series(p_start, p_end, interval '1 day') gs
    )
    SELECT b.day,
      public.pos_register_drawer_at(p_customer, b.day_start) AS drawer_start,
      public.pos_register_drawer_at(p_customer, b.day_end) AS drawer_end,
      COALESCE((
        SELECT SUM(COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = s.customer_id AND sp.sale_id = s.id
             AND sp.method = 'CASH'),
          CASE WHEN s.payment_method = 'CASH' THEN s.total_minor_units ELSE 0 END))
        FROM public.sales s
        WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'
          AND s.payment_method <> 'LOAN'
          AND NOT public.pos_is_demo(p_customer, s.cashier_id)
          AND s.created_at >= b.day_start AND s.created_at < b.day_end), 0) AS cash_sales,
      COALESCE((
        SELECT SUM(COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = s.customer_id AND sp.sale_id = s.id
             AND sp.method = 'BANK'),
          CASE WHEN s.payment_method = 'BANK' THEN s.total_minor_units ELSE 0 END))
        FROM public.sales s
        WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'
          AND s.payment_method <> 'LOAN'
          AND NOT public.pos_is_demo(p_customer, s.cashier_id)
          AND s.created_at >= b.day_start AND s.created_at < b.day_end), 0) AS bank_sales,
      COALESCE((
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
          AND cm.created_at >= b.day_start AND cm.created_at < b.day_end), 0) AS workers_paid,
      COALESCE((
        SELECT SUM(CASE WHEN cm.type = 'DEPOSIT' THEN cm.amount_minor_units ELSE 0 END)
        FROM public.cash_movements cm
        WHERE cm.customer_id = p_customer
          AND cm.void_status IS DISTINCT FROM 'APPROVED'
          AND NOT public.pos_is_demo(p_customer, cm.user_id)
          AND cm.created_at >= b.day_start AND cm.created_at < b.day_end), 0) AS credits_in,
      COALESCE((
        SELECT SUM(CASE WHEN cm.type IN ('WITHDRAWAL', 'EXPENSE')
                   THEN cm.amount_minor_units ELSE 0 END)
        FROM public.cash_movements cm
        WHERE cm.customer_id = p_customer
          AND (cm.purpose IS NULL OR cm.purpose <> 'WORKERS_PAY')
          AND cm.void_status IS DISTINCT FROM 'APPROVED'
          AND NOT public.pos_is_demo(p_customer, cm.user_id)
          AND cm.created_at >= b.day_start AND cm.created_at < b.day_end), 0) AS debits_out,
      COALESCE((
        SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
        JOIN public.sales cs
          ON cs.customer_id = pk.customer_id AND cs.id = pk.sale_id
        WHERE pk.customer_id = p_customer AND pk.kind = 'CANCEL'
          AND pk.refund_method = 'CASH' AND cs.status = 'COMPLETED'
          AND pk.created_at >= b.day_start AND pk.created_at < b.day_end), 0)
      + COALESCE((
        SELECT SUM(GREATEST(x.tender - x.cancels, 0)) FROM (
          SELECT COALESCE(
            (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
             WHERE sp.customer_id = s2.customer_id AND sp.sale_id = s2.id
               AND sp.method = 'CASH'),
            CASE WHEN s2.payment_method = 'CASH' THEN s2.total_minor_units ELSE 0 END) AS tender,
            COALESCE((
              SELECT SUM(pk2.refund_minor_units) FROM public.sale_pickups pk2
              WHERE pk2.customer_id = s2.customer_id AND pk2.sale_id = s2.id
                AND pk2.kind = 'CANCEL' AND pk2.refund_method = 'CASH'), 0) AS cancels
          FROM public.sales s2
          WHERE s2.customer_id = p_customer AND s2.status = 'VOIDED'
            AND s2.payment_method <> 'LOAN'
            AND NOT public.pos_is_demo(p_customer, s2.cashier_id)
            AND s2.voided_at >= b.day_start AND s2.voided_at < b.day_end) x), 0) AS cash_refunds,
      COALESCE((
        SELECT SUM(pc.delta_minor_units) FROM public.sale_payment_changes pc
        WHERE pc.customer_id = p_customer AND pc.method = 'CASH'
          AND pc.created_at >= b.day_start AND pc.created_at < b.day_end), 0) AS cash_payment_changes,
      (
        SELECT COUNT(*) FROM public.sales s
        WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'
          AND s.payment_method <> 'LOAN'
          AND NOT public.pos_is_demo(p_customer, s.cashier_id)
          AND s.created_at >= b.day_start AND s.created_at < b.day_end) AS sales_count,
      (
        SELECT COUNT(*) FROM public.cash_movements cm
        WHERE cm.customer_id = p_customer AND cm.type = 'DEPOSIT'
          AND cm.void_status IS DISTINCT FROM 'APPROVED'
          AND NOT public.pos_is_demo(p_customer, cm.user_id)
          AND cm.created_at >= b.day_start AND cm.created_at < b.day_end) AS credits_count,
      (
        SELECT COUNT(*) FROM public.cash_movements cm
        WHERE cm.customer_id = p_customer
          AND cm.type IN ('WITHDRAWAL', 'EXPENSE')
          AND (cm.purpose IS NULL OR cm.purpose <> 'WORKERS_PAY')
          AND cm.void_status IS DISTINCT FROM 'APPROVED'
          AND NOT public.pos_is_demo(p_customer, cm.user_id)
          AND cm.created_at >= b.day_start AND cm.created_at < b.day_end) AS debits_count,
      (
        SELECT COUNT(*) FROM public.sales s
        WHERE s.customer_id = p_customer AND s.status = 'VOIDED'
          AND s.voided_at >= b.day_start AND s.voided_at < b.day_end) AS voided_count
    FROM bounds b
  ) r;
$function$;
CREATE OR REPLACE FUNCTION public.pos_shift_summary (
  p_customer uuid,
  p_shift_id text
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
DECLARE
  res jsonb;
  v_credit_cash bigint := 0;
  v_credit_bank bigint := 0;
  v_pickup_cash bigint := 0;
  v_pickup_bank bigint := 0;
  v_bulk_cash bigint := 0;
  v_bulk_bank bigint := 0;
BEGIN
  -- CR-09: a debt collection is a tender. The cash portion is money in the
  -- drawer, the bank portion is money in the account, and both belong in the
  -- shift's takings exactly like a sale would.
  SELECT COALESCE(sum(cash_minor_units), 0), COALESCE(sum(bank_minor_units), 0)
    INTO v_credit_cash, v_credit_bank
  FROM public.credit_repayments
  WHERE customer_id = p_customer AND shift_id = p_shift_id
    AND NOT public.pos_is_demo(p_customer, created_by);

  -- F1: collect-later cancel refunds taken on this shift come out of the
  -- same takings the tenders went into. Rows of a since-voided sale no
  -- longer subtract — the void already took the whole tender back out.
  SELECT COALESCE(sum(CASE WHEN pk.refund_method = 'CASH'
                      THEN pk.refund_minor_units ELSE 0 END), 0),
         COALESCE(sum(CASE WHEN pk.refund_method = 'BANK'
                      THEN pk.refund_minor_units ELSE 0 END), 0)
    INTO v_pickup_cash, v_pickup_bank
  FROM public.sale_pickups pk
  JOIN public.sales cs
    ON cs.customer_id = pk.customer_id AND cs.id = pk.sale_id
  WHERE pk.customer_id = p_customer AND pk.kind = 'CANCEL'
    AND pk.shift_id = p_shift_id
    AND cs.status = 'COMPLETED'
    AND NOT public.pos_is_demo(p_customer, pk.created_by);

  -- H2: bulk-order money on this shift counts IN FULL (items + workers).
  SELECT COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.amount_minor_units
                      ELSE -bp.amount_minor_units END)
             FILTER (WHERE bp.method = 'CASH'), 0),
         COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.amount_minor_units
                      ELSE -bp.amount_minor_units END)
             FILTER (WHERE bp.method = 'BANK'), 0)
    INTO v_bulk_cash, v_bulk_bank
  FROM public.bulk_order_payments bp
  WHERE bp.customer_id = p_customer AND bp.shift_id = p_shift_id
    AND NOT public.pos_is_demo(p_customer, bp.created_by);

  SELECT jsonb_build_object(
    'cash_sales', (SELECT COALESCE(sum(
      COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'CASH'),
        CASE WHEN sales.payment_method = 'CASH'
             THEN sales.total_minor_units ELSE 0 END)), 0)
      FROM public.sales
      WHERE customer_id = p_customer AND shift_id = p_shift_id
        AND status = 'COMPLETED' AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id))
      + v_credit_cash - v_pickup_cash + v_bulk_cash,
    'bank_sales', (SELECT COALESCE(sum(
      COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'BANK'),
        CASE WHEN sales.payment_method = 'BANK'
             THEN sales.total_minor_units ELSE 0 END)), 0)
      FROM public.sales
      WHERE customer_id = p_customer AND shift_id = p_shift_id
        AND status = 'COMPLETED' AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id))
      + v_credit_bank - v_pickup_bank + v_bulk_bank,
    'voids', (SELECT COALESCE(sum(total_minor_units), 0) FROM public.sales
        WHERE customer_id = p_customer AND status = 'VOIDED'
          AND NOT public.pos_is_demo(p_customer, cashier_id)
          AND (voided_shift_id = p_shift_id
               OR (shift_id = p_shift_id AND voided_shift_id IS NULL))),
    'deposits', (SELECT COALESCE(sum(amount_minor_units), 0) FROM public.cash_movements
        WHERE customer_id = p_customer AND shift_id = p_shift_id AND type = 'DEPOSIT'
          AND NOT public.pos_is_demo(p_customer, user_id)
      AND void_status IS DISTINCT FROM 'APPROVED'),
    'withdrawals', (SELECT COALESCE(sum(amount_minor_units), 0) FROM public.cash_movements
        WHERE customer_id = p_customer AND shift_id = p_shift_id
          AND type IN ('WITHDRAWAL', 'EXPENSE')
          AND NOT public.pos_is_demo(p_customer, user_id)
      AND void_status IS DISTINCT FROM 'APPROVED'),
    'cash_refunds', (SELECT COALESCE(sum(GREATEST(x.tender - x.cancels, 0)), 0)
      FROM (
        SELECT COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
             AND sp.method = 'CASH'),
          CASE WHEN sales.payment_method = 'CASH'
               THEN sales.total_minor_units ELSE 0 END) AS tender,
          COALESCE((
            SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
            WHERE pk.customer_id = sales.customer_id AND pk.sale_id = sales.id
              AND pk.kind = 'CANCEL' AND pk.refund_method = 'CASH'), 0) AS cancels
        FROM public.sales
        WHERE customer_id = p_customer AND status = 'VOIDED'
          AND sales.payment_method <> 'LOAN'
          AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
          AND voided_shift_id = p_shift_id AND shift_id <> p_shift_id
      ) x),
    -- The collection legs are reported separately too, so a manager can see
    -- how much of the drawer is new sales and how much is recovered debt.
    'credit_cash', v_credit_cash,
    'credit_bank', v_credit_bank,
    'expected_cash', public.pos_expected_cash(p_customer, p_shift_id)
  ) INTO res;
  RETURN COALESCE(res, '{}'::jsonb);
END;
$function$;
CREATE OR REPLACE FUNCTION public.pos_expected_cash (
  p_customer uuid,
  p_shift_id text
)
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
DECLARE
  opening bigint := 0; cash bigint := 0; dep bigint := 0;
  wdr bigint := 0; refund bigint := 0; credit bigint := 0;
  pickup bigint := 0; bulk bigint := 0;
BEGIN
  SELECT COALESCE(opening_cash_minor_units, 0) INTO opening
    FROM public.shifts WHERE customer_id = p_customer AND id = p_shift_id;
  SELECT COALESCE(sum(
    COALESCE(
      (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
       WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
         AND sp.method = 'CASH'),
      CASE WHEN sales.payment_method = 'CASH'
           THEN sales.total_minor_units ELSE 0 END)), 0) INTO cash
    FROM public.sales
    WHERE customer_id = p_customer AND shift_id = p_shift_id
      AND status = 'COMPLETED' AND sales.payment_method <> 'LOAN'
      AND NOT public.pos_is_demo(p_customer, sales.cashier_id);
  SELECT
    COALESCE(sum(CASE WHEN type = 'DEPOSIT' THEN amount_minor_units ELSE 0 END), 0),
    COALESCE(sum(CASE WHEN type IN ('WITHDRAWAL', 'EXPENSE') THEN amount_minor_units ELSE 0 END), 0)
  INTO dep, wdr FROM public.cash_movements
    WHERE customer_id = p_customer AND shift_id = p_shift_id
      AND NOT public.pos_is_demo(p_customer, user_id)
      AND void_status IS DISTINCT FROM 'APPROVED';
  SELECT COALESCE(sum(GREATEST(x.tender - x.cancels, 0)), 0) INTO refund
    FROM (
      SELECT COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'CASH'),
        CASE WHEN sales.payment_method = 'CASH'
             THEN sales.total_minor_units ELSE 0 END) AS tender,
        COALESCE((
          SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
          WHERE pk.customer_id = sales.customer_id AND pk.sale_id = sales.id
            AND pk.kind = 'CANCEL' AND pk.refund_method = 'CASH'), 0) AS cancels
      FROM public.sales
      WHERE customer_id = p_customer AND status = 'VOIDED'
        AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
        AND voided_shift_id = p_shift_id AND shift_id <> p_shift_id
    ) x;
  -- CR-09: a cash debt collection is money the cashier physically put in the
  -- drawer, so it must be in the figure they are counted against.
  SELECT COALESCE(sum(cash_minor_units), 0) INTO credit
    FROM public.credit_repayments
    WHERE customer_id = p_customer AND shift_id = p_shift_id
      AND NOT public.pos_is_demo(p_customer, created_by);
  -- F1: CASH cancel refunds taken on this shift already left the drawer.
  SELECT COALESCE(sum(pk.refund_minor_units), 0) INTO pickup
    FROM public.sale_pickups pk
    JOIN public.sales cs
      ON cs.customer_id = pk.customer_id AND cs.id = pk.sale_id
    WHERE pk.customer_id = p_customer AND pk.kind = 'CANCEL'
      AND pk.refund_method = 'CASH' AND pk.shift_id = p_shift_id
      AND cs.status = 'COMPLETED'
      AND NOT public.pos_is_demo(p_customer, pk.created_by);
  -- H2: bulk-order CASH payments on this shift count IN FULL.
  SELECT COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.amount_minor_units
                      ELSE -bp.amount_minor_units END), 0) INTO bulk
    FROM public.bulk_order_payments bp
    WHERE bp.customer_id = p_customer AND bp.shift_id = p_shift_id
      AND bp.method = 'CASH'
      AND NOT public.pos_is_demo(p_customer, bp.created_by);
  RETURN opening + cash + credit + dep - wdr - refund - pickup + bulk;
END;
$function$;
CREATE OR REPLACE FUNCTION public.pos_shift_counters (
  p_customer uuid,
  p_shift_id text,
  p_start    timestamp with time zone,
  p_end      timestamp with time zone
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
DECLARE
  res jsonb;
  v_credit_cash bigint := 0;
  v_credit_bank bigint := 0;
  v_pickup_cash bigint := 0;
  v_pickup_bank bigint := 0;
  v_bulk_cash bigint := 0;
  v_bulk_bank bigint := 0;
BEGIN
  SELECT COALESCE(sum(cash_minor_units), 0), COALESCE(sum(bank_minor_units), 0)
    INTO v_credit_cash, v_credit_bank
  FROM public.credit_repayments
  WHERE customer_id = p_customer AND shift_id = p_shift_id
    AND NOT public.pos_is_demo(p_customer, created_by)
    AND (p_start IS NULL OR created_at >= p_start)
    AND (p_end IS NULL OR created_at < p_end);

  -- F1: the interval view nets collect-later cancel refunds exactly like
  -- getShiftSummary does — the refund's own created_at decides the window.
  SELECT COALESCE(sum(CASE WHEN pk.refund_method = 'CASH'
                      THEN pk.refund_minor_units ELSE 0 END), 0),
         COALESCE(sum(CASE WHEN pk.refund_method = 'BANK'
                      THEN pk.refund_minor_units ELSE 0 END), 0)
    INTO v_pickup_cash, v_pickup_bank
  FROM public.sale_pickups pk
  JOIN public.sales cs
    ON cs.customer_id = pk.customer_id AND cs.id = pk.sale_id
  WHERE pk.customer_id = p_customer AND pk.kind = 'CANCEL'
    AND pk.shift_id = p_shift_id
    AND cs.status = 'COMPLETED'
    AND NOT public.pos_is_demo(p_customer, pk.created_by)
    AND (p_start IS NULL OR pk.created_at >= p_start)
    AND (p_end IS NULL OR pk.created_at < p_end);

  -- H2: the interval view nets bulk-order payments IN FULL, exactly like
  -- pos_shift_summary — the payment's own created_at decides the window.
  SELECT COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.amount_minor_units
                      ELSE -bp.amount_minor_units END)
             FILTER (WHERE bp.method = 'CASH'), 0),
         COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.amount_minor_units
                      ELSE -bp.amount_minor_units END)
             FILTER (WHERE bp.method = 'BANK'), 0)
    INTO v_bulk_cash, v_bulk_bank
  FROM public.bulk_order_payments bp
  WHERE bp.customer_id = p_customer AND bp.shift_id = p_shift_id
    AND NOT public.pos_is_demo(p_customer, bp.created_by)
    AND (p_start IS NULL OR bp.created_at >= p_start)
    AND (p_end IS NULL OR bp.created_at < p_end);

  SELECT jsonb_build_object(
    'cash_sales', COALESCE(sum(CASE WHEN status = 'COMPLETED' THEN
      COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'CASH'),
        CASE WHEN payment_method = 'CASH'
             THEN total_minor_units ELSE 0 END)
      ELSE 0 END), 0) + v_credit_cash - v_pickup_cash + v_bulk_cash,
    'bank_sales', COALESCE(sum(CASE WHEN status = 'COMPLETED' THEN
      COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'BANK'),
        CASE WHEN payment_method = 'BANK'
             THEN total_minor_units ELSE 0 END)
      ELSE 0 END), 0) + v_credit_bank - v_pickup_bank + v_bulk_bank,
    'deposits', (SELECT COALESCE(sum(amount_minor_units), 0) FROM public.cash_movements
        WHERE customer_id = p_customer AND shift_id = p_shift_id AND type = 'DEPOSIT'
          AND NOT public.pos_is_demo(p_customer, user_id)
      AND void_status IS DISTINCT FROM 'APPROVED'
          AND (p_start IS NULL OR created_at >= p_start)
          AND (p_end IS NULL OR created_at < p_end)),
    'withdrawals', (SELECT COALESCE(sum(amount_minor_units), 0) FROM public.cash_movements
        WHERE customer_id = p_customer AND shift_id = p_shift_id
          AND type IN ('WITHDRAWAL', 'EXPENSE')
          AND NOT public.pos_is_demo(p_customer, user_id)
      AND void_status IS DISTINCT FROM 'APPROVED'
          AND (p_start IS NULL OR created_at >= p_start)
          AND (p_end IS NULL OR created_at < p_end))
  ) INTO res
  FROM public.sales
  WHERE customer_id = p_customer AND shift_id = p_shift_id
    AND NOT public.pos_is_demo(p_customer, cashier_id)
    AND (p_start IS NULL OR created_at >= p_start)
    AND (p_end IS NULL OR created_at < p_end);
  RETURN COALESCE(res, '{}'::jsonb);
END;
$function$;
CREATE OR REPLACE FUNCTION public.pos_close_shift_unchecked (
  p_customer uuid,
  p_user     text,
  p_shift_id text,
  p_closing  bigint
)
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
DECLARE
  shift_row   public.shifts%ROWTYPE;
  cash_total  bigint := 0;
  dep         bigint := 0;
  wdr         bigint := 0;
  refund      bigint := 0;
  credit      bigint := 0;
  pickup      bigint := 0;
  bulk        bigint := 0;
  expected    bigint;
  updated     int;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext(p_customer::text));
  IF p_closing < 0 THEN
    RAISE EXCEPTION 'Closing cash cannot be negative.';
  END IF;

  SELECT * INTO shift_row FROM public.shifts
  WHERE customer_id = p_customer AND id = p_shift_id AND status = 'OPEN'
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Shift is no longer open.';
  END IF;

  SELECT COALESCE(sum(
    COALESCE(
      (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
       WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
         AND sp.method = 'CASH'),
      CASE WHEN sales.payment_method = 'CASH'
           THEN sales.total_minor_units ELSE 0 END)), 0) INTO cash_total
  FROM public.sales
  WHERE customer_id = p_customer AND shift_id = p_shift_id
    AND status = 'COMPLETED' AND sales.payment_method <> 'LOAN'
    AND NOT public.pos_is_demo(p_customer, sales.cashier_id);

  SELECT COALESCE(sum(CASE WHEN type = 'DEPOSIT' THEN amount_minor_units ELSE 0 END), 0),
         COALESCE(sum(CASE WHEN type IN ('WITHDRAWAL', 'EXPENSE') THEN amount_minor_units ELSE 0 END), 0)
  INTO dep, wdr FROM public.cash_movements
  WHERE customer_id = p_customer AND shift_id = p_shift_id
    AND NOT public.pos_is_demo(p_customer, user_id)
      AND void_status IS DISTINCT FROM 'APPROVED';

  SELECT COALESCE(sum(GREATEST(x.tender - x.cancels, 0)), 0) INTO refund
    FROM (
      SELECT COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'CASH'),
        CASE WHEN sales.payment_method = 'CASH'
             THEN sales.total_minor_units ELSE 0 END) AS tender,
        COALESCE((
          SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
          WHERE pk.customer_id = sales.customer_id AND pk.sale_id = sales.id
            AND pk.kind = 'CANCEL' AND pk.refund_method = 'CASH'), 0) AS cancels
      FROM public.sales
      WHERE customer_id = p_customer AND status = 'VOIDED'
        AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
        AND voided_shift_id = p_shift_id AND shift_id <> p_shift_id
    ) x;

  -- CR-09: the collection leg, so the stored expected figure matches what the
  -- cashier counted against.
  SELECT COALESCE(sum(cash_minor_units), 0) INTO credit
    FROM public.credit_repayments
    WHERE customer_id = p_customer AND shift_id = p_shift_id
      AND NOT public.pos_is_demo(p_customer, created_by);

  -- F1: CASH cancel refunds taken on this shift already left the drawer —
  -- the same netting pos_expected_cash applies (D-SWAP/D-VOID).
  SELECT COALESCE(sum(pk.refund_minor_units), 0) INTO pickup
    FROM public.sale_pickups pk
    JOIN public.sales cs
      ON cs.customer_id = pk.customer_id AND cs.id = pk.sale_id
    WHERE pk.customer_id = p_customer AND pk.kind = 'CANCEL'
      AND pk.refund_method = 'CASH' AND pk.shift_id = p_shift_id
      AND cs.status = 'COMPLETED'
      AND NOT public.pos_is_demo(p_customer, pk.created_by);

  -- H2: bulk-order CASH payments on this shift count IN FULL — the same
  -- netting pos_expected_cash applies.
  SELECT COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.amount_minor_units
                      ELSE -bp.amount_minor_units END), 0) INTO bulk
    FROM public.bulk_order_payments bp
    WHERE bp.customer_id = p_customer AND bp.shift_id = p_shift_id
      AND bp.method = 'CASH'
      AND NOT public.pos_is_demo(p_customer, bp.created_by);

  expected := shift_row.opening_cash_minor_units + cash_total + credit
              + dep - wdr - refund - pickup + bulk;

  UPDATE public.shifts
  SET closing_cash_minor_units = p_closing, expected_cash_minor_units = expected,
      status = 'CLOSED', closed_at = now()
  WHERE customer_id = p_customer AND id = p_shift_id AND status = 'OPEN';
  GET DIAGNOSTICS updated = ROW_COUNT;
  IF updated = 0 THEN
    RAISE EXCEPTION 'Shift is no longer open.';
  END IF;

  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid(), p_customer, p_user, 'SHIFT_CLOSED',
    'Expected ' || expected || ', Counted ' || p_closing ||
    ', Difference ' || (p_closing - expected), now());
  RETURN expected;
END;
$function$;
REVOKE ALL ON FUNCTION public.pos_shift_summary(uuid, text) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_shift_summary(uuid, text) TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_expected_cash(uuid, text) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_expected_cash(uuid, text) TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_shift_counters(uuid, text, timestamp with time zone, timestamp with time zone) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_shift_counters(uuid, text, timestamp with time zone, timestamp with time zone) TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_close_shift_unchecked(uuid, text, text, bigint) FROM PUBLIC, "anon", "authenticated", "service_role";
-- Request 3 boundary: unchecked RPCs are never reachable by service_role.
GRANT EXECUTE ON FUNCTION public.pos_close_shift_unchecked(uuid, text, text, bigint) TO "postgres";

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

INSERT INTO public.bulk_customers (customer_id, id, pos_customer_id, added_by, created_at, updated_at)
SELECT bo.customer_id, 'bc:' || bo.pos_customer_id, bo.pos_customer_id,
       min(bo.created_by), min(bo.created_at), max(bo.updated_at)
FROM public.bulk_orders bo
JOIN public.pos_customers pc
  ON pc.customer_id = bo.customer_id AND pc.id = bo.pos_customer_id
WHERE bo.pos_customer_id <> 'walk-in'
  AND NOT EXISTS (
    SELECT 1 FROM public.bulk_customers x
    WHERE x.customer_id = bo.customer_id
      AND x.pos_customer_id = bo.pos_customer_id
      AND x.deleted_at IS NULL)
GROUP BY bo.customer_id, bo.pos_customer_id
ON CONFLICT (customer_id, id) DO NOTHING;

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

CREATE OR REPLACE FUNCTION public.pos_bulk_order_release(
  p_customer uuid, p_actor text, p_order_id text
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
  -- I2: Released requires the Paid step (Create -> Paid -> Released).
  IF v_payload->'bulk_order'->>'paid_step_at' IS NULL THEN
    RAISE EXCEPTION 'Mark the order paid first.';
  END IF;
  v_payload := jsonb_set(
    jsonb_set(v_payload, '{bulk_order,released_at}', to_jsonb(now())),
    '{bulk_order,released_by}', to_jsonb(p_actor));
  PERFORM public.pos_bulk_order_save_core(
    p_customer, p_actor, v_payload, false);
END;
$function$;

REVOKE ALL ON FUNCTION public.pos_bulk_order_release(uuid, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_release(uuid, text, text)
  TO "service_role", "postgres";
CREATE OR REPLACE FUNCTION public.pos_bulk_order_save_core(
  p_customer    uuid,
  p_actor       text,
  p_payload     jsonb,
  p_from_sync   boolean DEFAULT false
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_bo          jsonb := p_payload->'bulk_order';
  v_id          text;
  v_pos_customer text;
  v_store       text;
  v_status      text;
  v_note        text;
  v_created_at  timestamptz;
  v_updated_at  timestamptz;
  v_checked_at  timestamptz;
  v_checked_by  text;
  v_paid_step_at timestamptz;
  v_paid_step_by text;
  v_released_at timestamptz;
  v_released_by text;
  v_cancelled_at timestamptz;
  v_cancelled_by text;
  v_existing    public.bulk_orders%ROWTYPE;
  v_owner       boolean;
  v_state_change boolean;
  v_line        jsonb;
  v_lid         text;
  v_lrow        public.bulk_order_lines%ROWTYPE;
  v_taken       bigint;
  v_qty         bigint;
  v_cancel      bigint;
  v_deleted     timestamptz;
  v_seen        text[] := '{}';
  v_totals      jsonb;
  v_refund      bigint;
  v_refund_method text;
  v_shift_id    text;
BEGIN
  IF v_bo IS NULL OR jsonb_typeof(v_bo) <> 'object' THEN
    RAISE EXCEPTION 'Bulk order payload is missing.';
  END IF;
  v_id := v_bo->>'id';
  v_pos_customer := v_bo->>'customer_id';
  v_store := v_bo->>'store_id';
  IF v_id IS NULL OR v_id = ''
     OR v_pos_customer IS NULL OR v_pos_customer = ''
     OR v_store IS NULL OR v_store = '' THEN
    RAISE EXCEPTION 'Bulk order payload is incomplete.';
  END IF;
  v_status := upper(COALESCE(NULLIF(v_bo->>'status', ''), 'OPEN'));
  IF v_status NOT IN ('OPEN', 'CANCELLED') THEN
    RAISE EXCEPTION 'Bulk order status is invalid.';
  END IF;
  v_note := NULLIF(v_bo->>'note', '');
  v_created_at := COALESCE(NULLIF(v_bo->>'created_at', '')::timestamptz, now());
  v_updated_at := COALESCE(NULLIF(v_bo->>'updated_at', '')::timestamptz, now());
  v_checked_at := NULLIF(v_bo->>'checked_at', '')::timestamptz;
  v_checked_by := NULLIF(v_bo->>'checked_by', '');
  -- R3-B: the Paid step rides with the payload like every other state
  -- field. One-way: an existing stamp is never cleared by a re-save.
  v_paid_step_at := NULLIF(v_bo->>'paid_step_at', '')::timestamptz;
  v_paid_step_by := NULLIF(v_bo->>'paid_step_by', '');
  v_released_at := NULLIF(v_bo->>'released_at', '')::timestamptz;
  v_released_by := NULLIF(v_bo->>'released_by', '');
  v_cancelled_at := NULLIF(v_bo->>'cancelled_at', '')::timestamptz;
  v_cancelled_by := NULLIF(v_bo->>'cancelled_by', '');
  v_owner := public.pos_bulk_order_is_owner(p_customer, p_actor);

  SELECT * INTO v_existing
    FROM public.bulk_orders
    WHERE customer_id = p_customer AND id = v_id
    FOR UPDATE;

  IF NOT FOUND THEN
    -- CREATE: feature-gated; a new order is OPEN and unchecked unless the
    -- owner explicitly stamps otherwise.
    PERFORM public.pos_require_feature(p_customer, p_actor, 'bulk_orders');
    IF v_status <> 'OPEN' OR v_checked_at IS NOT NULL
       OR v_released_at IS NOT NULL OR v_cancelled_at IS NOT NULL THEN
      IF NOT v_owner THEN
        RAISE EXCEPTION 'Only the owner can create a checked, released or cancelled bulk order.';
      END IF;
    END IF;
    IF NOT EXISTS (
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
    END IF;
    INSERT INTO public.bulk_orders (
      customer_id, id, pos_customer_id, order_no, store_id, status, note,
      created_by, created_at, updated_at,
      checked_at, checked_by, released_at, released_by,
      paid_step_at, paid_step_by,
      cancelled_at, cancelled_by, received_at)
    VALUES (
      p_customer, v_id, v_pos_customer, NULL, v_store, v_status, v_note,
      p_actor, v_created_at, v_updated_at,
      v_checked_at, v_checked_by, v_released_at, v_released_by,
      v_paid_step_at, v_paid_step_by,
      v_cancelled_at, v_cancelled_by, now());

    FOR v_line IN
      SELECT value FROM pg_catalog.jsonb_array_elements(
        COALESCE(p_payload->'lines', '[]'::jsonb)) AS l(value)
      WHERE jsonb_typeof(l.value) = 'object'
    LOOP
      v_lid := v_line->>'id';
      IF v_lid IS NULL OR v_lid = '' THEN
        RAISE EXCEPTION 'Bulk order line is missing its id.';
      END IF;
      IF COALESCE((v_line->>'quantity_milliunits')::bigint, 0) <= 0 THEN
        RAISE EXCEPTION 'Bulk order line quantity must be positive.';
      END IF;
      INSERT INTO public.bulk_order_lines (
        customer_id, id, order_id, line_no, product_id,
        product_name_snapshot, unit_label, unit_factor_milliunits,
        quantity_milliunits, list_price_minor_units,
        unit_price_minor_units, workers_price_minor_units,
        unit_cost_mm, cancelled_milliunits,
        created_at, updated_at, deleted_at, received_at)
      VALUES (
        p_customer, v_lid, v_id,
        COALESCE((v_line->>'line_no')::integer, 0),
        v_line->>'product_id',
        COALESCE(v_line->>'product_name_snapshot', ''),
        NULLIF(v_line->>'unit_label', ''),
        COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000),
        (v_line->>'quantity_milliunits')::bigint,
        COALESCE((v_line->>'list_price_minor_units')::bigint, 0),
        CASE WHEN v_owner
             THEN COALESCE((v_line->>'unit_price_minor_units')::bigint, 0)
             ELSE public.pos_bulk_line_price(p_customer, v_pos_customer,
                  v_line->>'product_id', v_line->>'unit_label',
                  COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000))
        END,
        COALESCE((v_line->>'workers_price_minor_units')::bigint, 0),
        CASE WHEN v_checked_at IS NOT NULL THEN (
          SELECT pp.avg_cost_mm FROM public.pos_products pp
          WHERE pp.customer_id = p_customer
            AND pp.id = v_line->>'product_id')
        ELSE NULL END,
        COALESCE((v_line->>'cancelled_milliunits')::bigint, 0),
        COALESCE(NULLIF(v_line->>'created_at', '')::timestamptz, now()),
        COALESCE(NULLIF(v_line->>'updated_at', '')::timestamptz, now()),
        NULLIF(v_line->>'deleted_at', '')::timestamptz,
        now());
    END LOOP;
    RETURN;
  END IF;

  -- EDIT. State-field transitions and any change to a checked order are
  -- owner-only; an unchecked order belongs to its creator.
  v_state_change :=
    v_existing.checked_at IS DISTINCT FROM v_checked_at
    OR v_existing.checked_by IS DISTINCT FROM v_checked_by
    OR v_existing.released_at IS DISTINCT FROM v_released_at
    OR v_existing.released_by IS DISTINCT FROM v_released_by
    OR v_existing.cancelled_at IS DISTINCT FROM v_cancelled_at
    OR v_existing.cancelled_by IS DISTINCT FROM v_cancelled_by
    OR v_existing.status IS DISTINCT FROM v_status;

  IF NOT v_owner THEN
    IF v_state_change OR v_existing.checked_at IS NOT NULL THEN
      RAISE EXCEPTION 'Only the owner can change a checked bulk order.';
    END IF;
    IF v_existing.created_by IS DISTINCT FROM p_actor THEN
      RAISE EXCEPTION 'Only the creator can edit an unchecked bulk order.';
    END IF;
    PERFORM public.pos_require_feature(p_customer, p_actor, 'bulk_orders');
  END IF;

  -- A store move is only safe while nothing has been taken from the old
  -- one; taken goods already left that store's shelf.
  IF v_existing.store_id IS DISTINCT FROM v_store
     AND EXISTS (
       SELECT 1 FROM public.bulk_order_takes t
       JOIN public.bulk_order_lines l
         ON l.customer_id = t.customer_id AND l.id = t.line_id
       WHERE t.customer_id = p_customer AND l.order_id = v_id) THEN
    RAISE EXCEPTION 'The store cannot change after goods were taken.';
  END IF;

  -- I2: an edit that releases requires the Paid step.
  IF v_existing.released_at IS NULL AND v_released_at IS NOT NULL
     AND COALESCE(v_existing.paid_step_at, v_paid_step_at) IS NULL THEN
    RAISE EXCEPTION 'Mark the order paid first.';
  END IF;

  UPDATE public.bulk_orders SET
    pos_customer_id = v_pos_customer,
    store_id = v_store,
    status = v_status,
    note = v_note,
    updated_at = v_updated_at,
    checked_at = v_checked_at,
    checked_by = v_checked_by,
    released_at = v_released_at,
    released_by = v_released_by,
    paid_step_at = COALESCE(v_existing.paid_step_at, v_paid_step_at),
    paid_step_by = COALESCE(v_existing.paid_step_by, v_paid_step_by),
    cancelled_at = v_cancelled_at,
    cancelled_by = v_cancelled_by
  WHERE customer_id = p_customer AND id = v_id;

  -- Lines: upsert by id, then soft-delete live lines the payload dropped.
  FOR v_line IN
    SELECT value FROM pg_catalog.jsonb_array_elements(
      COALESCE(p_payload->'lines', '[]'::jsonb)) AS l(value)
    WHERE jsonb_typeof(l.value) = 'object'
  LOOP
    v_lid := v_line->>'id';
    IF v_lid IS NULL OR v_lid = '' THEN
      RAISE EXCEPTION 'Bulk order line is missing its id.';
    END IF;
    v_seen := v_seen || v_lid;
    v_qty := COALESCE((v_line->>'quantity_milliunits')::bigint, 0);
    v_cancel := COALESCE((v_line->>'cancelled_milliunits')::bigint, 0);
    v_deleted := NULLIF(v_line->>'deleted_at', '')::timestamptz;
    IF v_qty <= 0 THEN
      RAISE EXCEPTION 'Bulk order line quantity must be positive.';
    END IF;

    SELECT * INTO v_lrow
      FROM public.bulk_order_lines
      WHERE customer_id = p_customer AND id = v_lid
      FOR UPDATE;

    IF v_lrow.id IS NULL THEN
      -- New line on an existing order.
      INSERT INTO public.bulk_order_lines (
        customer_id, id, order_id, line_no, product_id,
        product_name_snapshot, unit_label, unit_factor_milliunits,
        quantity_milliunits, list_price_minor_units,
        unit_price_minor_units, workers_price_minor_units,
        unit_cost_mm, cancelled_milliunits,
        created_at, updated_at, deleted_at, received_at)
      VALUES (
        p_customer, v_lid, v_id,
        COALESCE((v_line->>'line_no')::integer, 0),
        v_line->>'product_id',
        COALESCE(v_line->>'product_name_snapshot', ''),
        NULLIF(v_line->>'unit_label', ''),
        COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000),
        v_qty,
        COALESCE((v_line->>'list_price_minor_units')::bigint, 0),
        CASE WHEN v_owner
             THEN COALESCE((v_line->>'unit_price_minor_units')::bigint, 0)
             ELSE public.pos_bulk_line_price(p_customer, v_pos_customer,
                  v_line->>'product_id', v_line->>'unit_label',
                  COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000))
        END,
        COALESCE((v_line->>'workers_price_minor_units')::bigint, 0),
        CASE WHEN v_checked_at IS NOT NULL THEN (
          SELECT pp.avg_cost_mm FROM public.pos_products pp
          WHERE pp.customer_id = p_customer
            AND pp.id = v_line->>'product_id')
        ELSE NULL END,
        v_cancel,
        COALESCE(NULLIF(v_line->>'created_at', '')::timestamptz, now()),
        COALESCE(NULLIF(v_line->>'updated_at', '')::timestamptz, now()),
        v_deleted,
        now());
      CONTINUE;
    END IF;

    v_taken := public.pos_bulk_order_line_taken(p_customer, v_lid);
    IF v_lrow.order_id IS DISTINCT FROM v_id THEN
      RAISE EXCEPTION 'Bulk order line belongs to another order.';
    END IF;
    IF v_qty < v_taken + v_cancel THEN
      RAISE EXCEPTION 'Line quantity cannot be below taken plus cancelled.';
    END IF;
    IF v_deleted IS NOT NULL AND v_taken <> 0 THEN
      RAISE EXCEPTION 'A line with taken goods cannot be deleted; cancel it instead.';
    END IF;
    IF NOT v_owner
       AND v_cancel < v_lrow.cancelled_milliunits THEN
      RAISE EXCEPTION 'Cancelled quantity can only grow for the owner.';
    END IF;

    UPDATE public.bulk_order_lines SET
      order_id = v_id,
      line_no = COALESCE((v_line->>'line_no')::integer, v_lrow.line_no),
      product_id = v_line->>'product_id',
      product_name_snapshot = COALESCE(
        v_line->>'product_name_snapshot', v_lrow.product_name_snapshot),
      unit_label = NULLIF(v_line->>'unit_label', ''),
      unit_factor_milliunits = COALESCE(
        (v_line->>'unit_factor_milliunits')::bigint,
        v_lrow.unit_factor_milliunits),
      quantity_milliunits = v_qty,
      list_price_minor_units = COALESCE(
        (v_line->>'list_price_minor_units')::bigint,
        v_lrow.list_price_minor_units),
      unit_price_minor_units = CASE WHEN v_owner
        THEN COALESCE((v_line->>'unit_price_minor_units')::bigint,
                      v_lrow.unit_price_minor_units)
        ELSE public.pos_bulk_line_price(p_customer, v_pos_customer,
             v_line->>'product_id', v_line->>'unit_label',
             COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000))
        END,
      workers_price_minor_units = COALESCE(
        (v_line->>'workers_price_minor_units')::bigint,
        v_lrow.workers_price_minor_units),
      cancelled_milliunits = v_cancel,
      updated_at = COALESCE(
        NULLIF(v_line->>'updated_at', '')::timestamptz, now()),
      deleted_at = v_deleted
    WHERE customer_id = p_customer AND id = v_lid;
    -- unit_cost_mm is never taken from the client: CHECK stamps it and
    -- uncheck clears it below.
  END LOOP;

  -- Live lines absent from the payload are deleted; taken ones refuse.
  FOR v_lrow IN
    SELECT * FROM public.bulk_order_lines
    WHERE customer_id = p_customer AND order_id = v_id
      AND deleted_at IS NULL
  LOOP
    IF NOT (v_lrow.id = ANY(v_seen)) THEN
      v_taken := public.pos_bulk_order_line_taken(p_customer, v_lrow.id);
      IF v_taken <> 0 THEN
        RAISE EXCEPTION 'A line with taken goods cannot be deleted; cancel it instead.';
      END IF;
      UPDATE public.bulk_order_lines
      SET deleted_at = now(), updated_at = now()
      WHERE customer_id = p_customer AND id = v_lrow.id;
    END IF;
  END LOOP;

  -- CHECK stamps every live line's cost from the product average (the
  -- client value is ignored); uncheck clears it — refused earlier when
  -- money is still out.
  IF v_existing.checked_at IS NULL AND v_checked_at IS NOT NULL THEN
    UPDATE public.bulk_order_lines l SET
      unit_cost_mm = (
        SELECT pp.avg_cost_mm FROM public.pos_products pp
        WHERE pp.customer_id = p_customer AND pp.id = l.product_id),
      updated_at = now()
    WHERE l.customer_id = p_customer AND l.order_id = v_id
      AND l.deleted_at IS NULL;
  ELSIF v_existing.checked_at IS NOT NULL AND v_checked_at IS NULL THEN
    -- Uncheck is allowed only while nothing is still owed back: any net
    -- payment (PAYMENT minus REFUND) refuses it.
    v_totals := public.pos_bulk_order_totals(p_customer, v_id);
    IF (v_totals->>'items_paid')::bigint <> 0
       OR (v_totals->>'workers_paid')::bigint <> 0 THEN
      RAISE EXCEPTION 'Refund the payments before unchecking.';
    END IF;
    UPDATE public.bulk_order_lines l SET
      unit_cost_mm = NULL, updated_at = now()
    WHERE l.customer_id = p_customer AND l.order_id = v_id
      AND l.deleted_at IS NULL;
  END IF;

  -- An edit that over-collects needs its refund in the same call (web) or
  -- as payment entities applied right after (sync).
  IF NOT p_from_sync THEN
    v_totals := public.pos_bulk_order_totals(p_customer, v_id);
    v_refund := (v_totals->>'items_refund')::bigint
              + (v_totals->>'workers_refund')::bigint;
    IF v_refund > 0 THEN
      v_refund_method := upper(COALESCE(p_payload->>'refund_method', ''));
      IF NOT v_owner THEN
        RAISE EXCEPTION 'Only the owner can refund a bulk order.';
      END IF;
      IF v_refund_method NOT IN ('CASH', 'BANK') THEN
        RAISE EXCEPTION 'Refund needed: %', v_refund;
      END IF;
      v_shift_id := NULL;
      IF v_refund_method = 'CASH' THEN
        SELECT sh.id INTO v_shift_id FROM public.shifts sh
        WHERE sh.customer_id = p_customer AND sh.cashier_id = p_actor
          AND sh.status = 'OPEN'
        LIMIT 1;
        IF v_shift_id IS NULL THEN
          RAISE EXCEPTION 'Open a shift first: the refund leaves the drawer.';
        END IF;
      END IF;
      INSERT INTO public.bulk_order_payments (
        customer_id, id, order_id, kind, method, amount_minor_units,
        items_part_minor_units, workers_part_minor_units, shift_id,
        created_by, created_at, received_at)
      VALUES (
        p_customer, gen_random_uuid()::text, v_id, 'REFUND', v_refund_method,
        v_refund,
        (v_totals->>'items_refund')::bigint,
        (v_totals->>'workers_refund')::bigint,
        v_shift_id, p_actor, now(), now());
    END IF;
  END IF;
END;
$function$;

REVOKE ALL ON FUNCTION public.pos_bulk_order_save_core(uuid, text, jsonb, boolean)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_save_core(uuid, text, jsonb, boolean)
  TO "service_role", "postgres";

-- ======================== end of 20270121 round 4 ==========================

