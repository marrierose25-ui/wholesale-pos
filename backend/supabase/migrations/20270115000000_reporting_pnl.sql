-- 20270115000000_reporting_pnl.sql
--
-- Task 2.1 (F4 core reporting): cost-aware profit, per-day profit, per-item
-- profit, inventory value and stock losses, computed server-side so the web
-- reports the same numbers the native engine does.
--
-- Definitions (identical to pos_core + SqfliteReportingRepository):
--   * Revenue of a line = line_total_minor_units minus that line's share of
--     the sale's header discount. The share is proportional to the line
--     totals with largest-remainder rounding, so the shares sum to exactly
--     the header discount. A remainder that ties goes to the lower
--     sale_item_id — the same order the Dart DiscountAllocation uses.
--   * Only COMPLETED sales, and never the training (demo) account's sales.
--     Voided sales are excluded entirely.
--   * Cost of a line = round_half_up(smallest_qty_milliunits * unit_cost_mm /
--     1,000,000) where smallest_qty = billing_quantity_milliunits *
--     unit_factor_milliunits / 1000 (NULL factor or 1000 means the billed
--     quantity already is the smallest-unit quantity).
--   * A line with a NULL unit_cost_mm counts in revenue, counts as a
--     missing-cost line, contributes no cost and is left out of profit.
--   * Profit exists only from the shop's tracking start onwards (the
--     pos_cost_tracking row, stamped with the moment this migration ran). A
--     period or day that ends before it carries NULL cost/profit/margin.
--   * Margin is gross profit over the revenue it was computed from, in basis
--     points.
--   * Stock loss = value of ADJUSTMENT_OUT and STOCKTAKE_OUT movements whose
--     operation has no source_kind, by movement occurred_at. A transfer is
--     never a loss; a rejected movement never happened.
--   * Net profit = gross profit - stock loss. Money Tracking is never part of
--     any figure here.
--
-- Phase 4/5 extend these by adding another revenue source next to
-- pos_report_sale_revenue_lines rather than by rewriting the aggregates.

-- ===========================================================================
-- 1. Profit tracking start (one row, stamped when this migration ran)
-- ===========================================================================

CREATE TABLE IF NOT EXISTS public.pos_cost_tracking (
  id         boolean                  NOT NULL DEFAULT true,
  started_at timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT pos_cost_tracking_pkey PRIMARY KEY (id),
  CONSTRAINT pos_cost_tracking_single CHECK (id)
);

ALTER TABLE public.pos_cost_tracking ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.pos_cost_tracking FROM PUBLIC, "anon", "authenticated";
REVOKE ALL ON TABLE public.pos_cost_tracking FROM "postgres";
GRANT SELECT, INSERT, UPDATE ON TABLE public.pos_cost_tracking
  TO "service_role";
GRANT SELECT, INSERT, UPDATE ON TABLE public.pos_cost_tracking TO "postgres";

INSERT INTO public.pos_cost_tracking (id, started_at)
SELECT true, now()
WHERE NOT EXISTS (SELECT 1 FROM public.pos_cost_tracking);

-- ===========================================================================
-- 2. pos_cost_value_minor — numeric mirror of pos_core CostMath.valueMinor
-- ===========================================================================
-- round_half_up(qty * cost_mm / 1,000,000). Every input is non-negative, so
-- numeric round() (half away from zero) is the half-up the Dart code uses.

CREATE OR REPLACE FUNCTION public.pos_cost_value_minor(
  p_qty_milli bigint,
  p_cost_mm   bigint
)
RETURNS bigint
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN p_qty_milli IS NULL OR p_cost_mm IS NULL THEN 0
    ELSE round(p_qty_milli::numeric * p_cost_mm::numeric / 1000000)::bigint
  END;
$$;

REVOKE ALL ON FUNCTION public.pos_cost_value_minor(bigint, bigint)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_cost_value_minor(bigint, bigint)
  TO "service_role", "postgres";

-- ===========================================================================
-- 3. pos_report_sale_revenue_lines — the POS revenue source
-- ===========================================================================
-- One row per completed sale line in the period, with the header discount
-- already split. Every revenue figure in this migration reads this function
-- and nothing else, so a later phase adds a second source beside it.

CREATE OR REPLACE FUNCTION public.pos_report_sale_revenue_lines(
  p_customer   uuid,
  p_start      timestamp with time zone,
  p_end        timestamp with time zone,
  p_product_id text DEFAULT NULL
)
RETURNS TABLE (
  sale_id       text,
  sale_item_id  text,
  product_id    text,
  product_name  text,
  occurred_at   timestamp with time zone,
  qty_milli     bigint,
  revenue_minor bigint,
  cost_minor    bigint,
  has_cost      boolean,
  tracked       boolean
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  WITH source_lines AS (
    SELECT s.id                            AS sale_id,
           si.id                           AS sale_item_id,
           si.product_id                   AS product_id,
           si.product_name_snapshot        AS product_name,
           s.created_at                    AS occurred_at,
           s.discount_minor_units          AS header_discount,
           si.line_total_minor_units       AS line_total,
           CASE
             WHEN si.billing_quantity_milliunits IS NULL THEN 0
             WHEN COALESCE(si.unit_factor_milliunits, 1000) IN (0, 1000)
               THEN si.billing_quantity_milliunits
             ELSE (si.billing_quantity_milliunits
                   * si.unit_factor_milliunits + 500) / 1000
           END                             AS qty_milli,
           si.unit_cost_mm                 AS unit_cost_mm
    FROM public.sales s
    JOIN public.sale_items si
      ON si.customer_id = s.customer_id AND si.sale_id = s.id
    WHERE s.customer_id = p_customer
      AND s.status = 'COMPLETED'
      AND s.created_at >= p_start
      AND s.created_at < p_end
      AND NOT EXISTS (
        SELECT 1 FROM public.pos_users d
        WHERE d.customer_id = s.customer_id
          AND d.id = s.cashier_id
          AND d.is_demo
      )
  ),
  sale_totals AS (
    SELECT l.sale_id, SUM(l.line_total) AS sale_total
    FROM source_lines l
    GROUP BY l.sale_id
  ),
  shares AS (
    SELECT l.sale_id,
           l.sale_item_id,
           l.product_id,
           l.product_name,
           l.occurred_at,
           l.qty_milli,
           l.unit_cost_mm,
           l.line_total,
           l.header_discount,
           t.sale_total,
           CASE WHEN t.sale_total > 0
             THEN floor(l.line_total::numeric * l.header_discount
                        / t.sale_total)::bigint
             ELSE 0 END AS base_share,
           CASE WHEN t.sale_total > 0
             THEN (l.line_total::numeric * l.header_discount)
                  - floor(l.line_total::numeric * l.header_discount
                          / t.sale_total) * t.sale_total
             ELSE 0 END AS remainder
    FROM source_lines l
    JOIN sale_totals t ON t.sale_id = l.sale_id
  ),
  ranked AS (
    SELECT s.*,
           row_number() OVER (
             PARTITION BY s.sale_id
             ORDER BY s.remainder DESC, s.sale_item_id ASC
           ) AS line_rank,
           s.header_discount
             - SUM(s.base_share) OVER (PARTITION BY s.sale_id) AS leftover
    FROM shares s
  ),
  allocated AS (
    SELECT r.sale_id,
           r.sale_item_id,
           r.product_id,
           r.product_name,
           r.occurred_at,
           r.qty_milli,
           r.unit_cost_mm,
           r.line_total,
           CASE WHEN r.sale_total > 0
             THEN r.base_share
                  + CASE WHEN r.line_rank <= r.leftover THEN 1 ELSE 0 END
             ELSE CASE WHEN r.line_rank = 1 THEN r.header_discount ELSE 0 END
           END AS discount_share
    FROM ranked r
  )
  SELECT a.sale_id,
         a.sale_item_id,
         a.product_id,
         a.product_name,
         a.occurred_at,
         a.qty_milli,
         a.line_total - a.discount_share AS revenue_minor,
         CASE WHEN a.unit_cost_mm IS NULL THEN 0
              ELSE public.pos_cost_value_minor(a.qty_milli, a.unit_cost_mm) END
           AS cost_minor,
         a.unit_cost_mm IS NOT NULL AS has_cost,
         COALESCE(tk.started_at, 'infinity'::timestamp with time zone)
           <= a.occurred_at AS tracked
  FROM allocated a
  CROSS JOIN LATERAL (
    SELECT started_at FROM public.pos_cost_tracking LIMIT 1
  ) tk
  WHERE p_product_id IS NULL OR a.product_id = p_product_id;
$$;

REVOKE ALL ON FUNCTION public.pos_report_sale_revenue_lines(
  uuid, timestamp with time zone, timestamp with time zone, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_report_sale_revenue_lines(
  uuid, timestamp with time zone, timestamp with time zone, text)
  TO "service_role", "postgres";

-- ===========================================================================
-- 4. pos_report_stock_loss_totals — the stock-loss source
-- ===========================================================================
-- Adjustment and stocktake write-offs per business day and product. The
-- profit summary, the daily rows and the product rows all read this one
-- function.

CREATE OR REPLACE FUNCTION public.pos_report_stock_loss_totals(
  p_customer   uuid,
  p_start      timestamp with time zone,
  p_end        timestamp with time zone,
  p_product_id text DEFAULT NULL
)
RETURNS TABLE (
  day            text,
  product_id     text,
  product_name   text,
  qty_milliunits bigint,
  loss_minor     bigint,
  movement_count bigint
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT ((m.occurred_at AT TIME ZONE 'Africa/Addis_Ababa')::date)::text AS day,
         m.product_id,
         COALESCE(p.name, m.product_id) AS product_name,
         SUM(m.quantity_milliunits)::bigint AS qty_milliunits,
         SUM(public.pos_cost_value_minor(m.quantity_milliunits,
                                         m.unit_cost_mm))::bigint
           AS loss_minor,
         COUNT(*)::bigint AS movement_count
  FROM public.stock_movements m
  JOIN public.stock_operations o
    ON o.customer_id = m.customer_id AND o.id = m.operation_id
  LEFT JOIN public.pos_products p
    ON p.customer_id = m.customer_id AND p.id = m.product_id
  WHERE m.customer_id = p_customer
    AND m.kind IN ('ADJUSTMENT_OUT', 'STOCKTAKE_OUT')
    AND m.status <> 'REJECTED'
    AND o.source_kind IS NULL
    AND m.occurred_at >= p_start
    AND m.occurred_at < p_end
    AND (p_product_id IS NULL OR m.product_id = p_product_id)
  GROUP BY day, m.product_id, p.name;
$$;

REVOKE ALL ON FUNCTION public.pos_report_stock_loss_totals(
  uuid, timestamp with time zone, timestamp with time zone, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_report_stock_loss_totals(
  uuid, timestamp with time zone, timestamp with time zone, text)
  TO "service_role", "postgres";

-- ===========================================================================
-- 5. pos_report_profit_summary
-- ===========================================================================

CREATE OR REPLACE FUNCTION public.pos_report_profit_summary(
  p_customer   uuid,
  p_user       text,
  p_start      timestamp with time zone,
  p_end        timestamp with time zone,
  p_product_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_started  timestamp with time zone;
  v_tracked  boolean;
  v_sales    bigint := 0;
  v_revenue  bigint := 0;
  v_cost     bigint := 0;
  v_gross    bigint := 0;
  v_costed   bigint := 0;
  v_missing  bigint := 0;
  v_loss     bigint := 0;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_user, 'reports');
  PERFORM public.pos_require_feature(p_customer, p_user, 'cost_profit');

  SELECT started_at INTO v_started FROM public.pos_cost_tracking LIMIT 1;
  v_tracked := v_started IS NOT NULL AND p_end > v_started;

  SELECT count(DISTINCT r.sale_id),
         COALESCE(SUM(r.revenue_minor), 0),
         COALESCE(SUM(r.cost_minor) FILTER (WHERE r.tracked AND r.has_cost), 0),
         COALESCE(SUM(CASE WHEN r.tracked AND r.has_cost
                           THEN r.revenue_minor - r.cost_minor ELSE 0 END), 0),
         COALESCE(SUM(CASE WHEN r.tracked AND r.has_cost
                           THEN r.revenue_minor ELSE 0 END), 0),
         COALESCE(COUNT(*) FILTER (WHERE r.tracked AND NOT r.has_cost), 0)
    INTO v_sales, v_revenue, v_cost, v_gross, v_costed, v_missing
    FROM public.pos_report_sale_revenue_lines(
           p_customer, p_start, p_end, p_product_id) r;

  SELECT COALESCE(SUM(l.loss_minor), 0) INTO v_loss
    FROM public.pos_report_stock_loss_totals(
           p_customer, p_start, p_end, p_product_id) l;

  RETURN jsonb_build_object(
    'revenue_minor', v_revenue,
    'cost_minor', CASE WHEN v_tracked THEN to_jsonb(v_cost) END,
    'gross_profit_minor', CASE WHEN v_tracked THEN to_jsonb(v_gross) END,
    'stock_loss_minor', v_loss,
    'net_profit_minor',
      CASE WHEN v_tracked THEN to_jsonb(v_gross - v_loss) END,
    'margin_basis_points',
      CASE WHEN v_tracked AND v_costed > 0
           THEN to_jsonb(round(v_gross::numeric * 10000 / v_costed)::bigint)
      END,
    'sales_count', v_sales,
    'missing_cost_lines', CASE WHEN v_tracked THEN v_missing ELSE 0 END,
    'tracking_started_at', to_jsonb(v_started)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.pos_report_profit_summary(
  uuid, text, timestamp with time zone, timestamp with time zone, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_report_profit_summary(
  uuid, text, timestamp with time zone, timestamp with time zone, text)
  TO "service_role", "postgres";

-- ===========================================================================
-- 6. pos_report_profit_by_day
-- ===========================================================================
-- One row per local business day that saw a sale or a write-off, oldest
-- first. A day that ends before tracking began carries NULL profit fields.

CREATE OR REPLACE FUNCTION public.pos_report_profit_by_day(
  p_customer uuid,
  p_user     text,
  p_start    timestamp with time zone,
  p_end      timestamp with time zone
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
           p_customer, p_start, p_end, NULL) r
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
           p_customer, p_start, p_end, NULL) l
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
  uuid, text, timestamp with time zone, timestamp with time zone)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_report_profit_by_day(
  uuid, text, timestamp with time zone, timestamp with time zone)
  TO "service_role", "postgres";

-- ===========================================================================
-- 7. pos_report_item_profit
-- ===========================================================================
-- Quantities are smallest-unit milliunits. An item whose lines all lack a
-- cost snapshot reports no cost and no profit.

CREATE OR REPLACE FUNCTION public.pos_report_item_profit(
  p_customer uuid,
  p_user     text,
  p_start    timestamp with time zone,
  p_end      timestamp with time zone,
  p_limit    integer DEFAULT 50,
  p_sort     text DEFAULT 'revenue'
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
           p_customer, p_start, p_end, NULL) r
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
  uuid, text, timestamp with time zone, timestamp with time zone, integer, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_report_item_profit(
  uuid, text, timestamp with time zone, timestamp with time zone, integer, text)
  TO "service_role", "postgres";

-- ===========================================================================
-- 8. pos_report_inventory_value
-- ===========================================================================
-- Live stock rows valued at the maintained average cost. A product without a
-- known average adds no value and is counted as a missing-cost item.

CREATE OR REPLACE FUNCTION public.pos_report_inventory_value(
  p_customer uuid,
  p_user     text,
  p_store_id text DEFAULT NULL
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

  SELECT jsonb_build_object(
           'total_value_minor',
             COALESCE(SUM(
               CASE WHEN pp.avg_cost_mm IS NULL THEN 0
                    ELSE public.pos_cost_value_minor(
                           si.on_hand_milliunits, pp.avg_cost_mm) END), 0),
           'item_count', COUNT(*),
           'missing_cost_items',
             COUNT(*) FILTER (WHERE pp.avg_cost_mm IS NULL)
         )
    INTO v_out
    FROM public.store_inventory si
    JOIN public.pos_products pp
      ON pp.customer_id = si.customer_id AND pp.id = si.product_id
    WHERE si.customer_id = p_customer
      AND si.deleted_at IS NULL
      AND (p_store_id IS NULL OR si.store_id = p_store_id);

  RETURN COALESCE(v_out, jsonb_build_object(
    'total_value_minor', 0, 'item_count', 0, 'missing_cost_items', 0));
END;
$$;

REVOKE ALL ON FUNCTION public.pos_report_inventory_value(uuid, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_report_inventory_value(uuid, text, text)
  TO "service_role", "postgres";

-- ===========================================================================
-- 9. pos_report_stock_losses
-- ===========================================================================

CREATE OR REPLACE FUNCTION public.pos_report_stock_losses(
  p_customer uuid,
  p_user     text,
  p_start    timestamp with time zone,
  p_end      timestamp with time zone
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

  SELECT COALESCE(jsonb_agg(item), '[]'::jsonb)
    INTO v_out
  FROM (
    SELECT jsonb_build_object(
             'product_id', l.product_id,
             'product_name', max(l.product_name),
             'qty_milliunits', SUM(l.qty_milliunits),
             'loss_minor', SUM(l.loss_minor),
             'movement_count', SUM(l.movement_count)
           ) AS item,
           SUM(l.loss_minor) AS loss,
           l.product_id
    FROM public.pos_report_stock_loss_totals(
           p_customer, p_start, p_end, NULL) l
    GROUP BY l.product_id
    ORDER BY SUM(l.loss_minor) DESC, l.product_id ASC
  ) ordered;

  RETURN COALESCE(v_out, '[]'::jsonb);
END;
$$;

REVOKE ALL ON FUNCTION public.pos_report_stock_losses(
  uuid, text, timestamp with time zone, timestamp with time zone)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_report_stock_losses(
  uuid, text, timestamp with time zone, timestamp with time zone)
  TO "service_role", "postgres";
