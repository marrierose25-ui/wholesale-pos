-- Money, stock and undo fixes. A change of an earlier day counts on the day it is
-- made, cash cannot leave an empty drawer, and the owner can take back a "given",
-- a Salesman payment and Salesman goods. Older apps keep working against this.

-- Salesman: how the money of a cancelled sale went back (NULL: an older app
-- cancelled it), payments that were undone, and goods that came back.
ALTER TABLE public.salesman_sales
  ADD COLUMN refund_cash_minor_units bigint CHECK (refund_cash_minor_units >= 0),
  ADD COLUMN refund_bank_minor_units bigint CHECK (refund_bank_minor_units >= 0),
  ADD COLUMN refund_bank_name text;
ALTER TABLE public.salesman_payments
  ADD COLUMN undone_at timestamptz,
  ADD COLUMN undone_by text;
COMMENT ON COLUMN public.salesman_payments.undone_at IS
  'Undone by the owner. The status is REJECTED then, so an older app drops it too.';
CREATE TABLE public.salesman_returns (
  customer_id uuid NOT NULL,
  id text NOT NULL,
  sale_id text NOT NULL,
  quantity_milliunits bigint NOT NULL CHECK (quantity_milliunits > 0),
  cash_minor_units bigint NOT NULL DEFAULT 0 CHECK (cash_minor_units >= 0),
  bank_minor_units bigint NOT NULL DEFAULT 0 CHECK (bank_minor_units >= 0),
  bank_name text,
  reason text NOT NULL CHECK (btrim(reason) <> ''),
  created_by text NOT NULL,
  created_at timestamptz NOT NULL,
  received_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (customer_id, id),
  FOREIGN KEY (customer_id, sale_id) REFERENCES public.salesman_sales (customer_id, id)
);
CREATE INDEX salesman_returns_sale ON public.salesman_returns (customer_id, sale_id);
CREATE INDEX salesman_returns_received ON public.salesman_returns (customer_id, received_at, id);
ALTER TABLE public.salesman_returns ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.salesman_returns FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.salesman_returns TO service_role;
CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.salesman_returns
  FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE FUNCTION public.pos_addis_day(p_at timestamptz) RETURNS date
    LANGUAGE sql IMMUTABLE SET search_path TO ''
    AS $$ SELECT (p_at AT TIME ZONE 'Africa/Addis_Ababa')::date $$;

-- The drawer that was open at that time.
CREATE FUNCTION public.pos_shift_at(p_customer uuid, p_at timestamptz, p_else text) RETURNS text
    LANGUAGE sql STABLE SET search_path TO ''
    AS $$
  SELECT COALESCE((SELECT sh.id FROM public.shifts sh
    WHERE sh.customer_id = p_customer AND sh.opened_at <= p_at
    ORDER BY sh.opened_at DESC, sh.id LIMIT 1), p_else)
$$;

CREATE OR REPLACE VIEW public.pos_drawer_moves WITH (security_invoker='true') AS
 SELECT s.customer_id, s.shift_id, s.created_at, 'SALE'::text AS kind,
        (COALESCE((SELECT sum(sp.amount_minor_units) FROM public.sale_payments sp
             WHERE sp.customer_id = s.customer_id AND sp.sale_id = s.id AND sp.method = 'CASH'),
           CASE WHEN s.payment_method = 'CASH' THEN s.total_minor_units ELSE 0 END)
         - COALESCE((SELECT sum(c.delta_minor_units) FROM public.sale_payment_changes c
             JOIN public.sale_revisions r
               ON r.customer_id = c.customer_id AND r.id = c.revision_id
               AND (r.kind = 'RETURN' OR public.pos_addis_day(r.edited_at) > public.pos_addis_day(s.created_at))
             WHERE c.customer_id = s.customer_id AND c.sale_id = s.id AND c.method = 'CASH'), 0))::bigint AS cash,
        (COALESCE((SELECT sum(sp.amount_minor_units) FROM public.sale_payments sp
             WHERE sp.customer_id = s.customer_id AND sp.sale_id = s.id AND sp.method = 'BANK'),
           CASE WHEN s.payment_method = 'BANK' THEN s.total_minor_units ELSE 0 END)
         - COALESCE((SELECT sum(c.delta_minor_units) FROM public.sale_payment_changes c
             JOIN public.sale_revisions r
               ON r.customer_id = c.customer_id AND r.id = c.revision_id
               AND (r.kind = 'RETURN' OR public.pos_addis_day(r.edited_at) > public.pos_addis_day(s.created_at))
             WHERE c.customer_id = s.customer_id AND c.sale_id = s.id AND c.method = 'BANK'), 0))::bigint AS bank
   FROM public.sales s
  WHERE s.status IN ('COMPLETED', 'VOIDED')
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = s.customer_id AND u.id = s.cashier_id AND u.is_demo)
UNION ALL
 -- An edit on a later day is money of that day: a day that is over keeps its numbers.
 SELECT r.customer_id, public.pos_shift_at(r.customer_id, r.edited_at, s.shift_id), r.edited_at, 'EDIT',
        COALESCE((SELECT sum(c.delta_minor_units) FROM public.sale_payment_changes c
          WHERE c.customer_id = r.customer_id AND c.sale_id = s.id AND c.revision_id = r.id
            AND c.method = 'CASH'), 0)::bigint,
        COALESCE((SELECT sum(c.delta_minor_units) FROM public.sale_payment_changes c
          WHERE c.customer_id = r.customer_id AND c.sale_id = s.id AND c.revision_id = r.id
            AND c.method = 'BANK'), 0)::bigint
   FROM public.sale_revisions r
   JOIN public.sales s ON s.customer_id = r.customer_id AND s.id = r.sale_id
  WHERE r.kind <> 'RETURN' AND s.status IN ('COMPLETED', 'VOIDED')
    AND public.pos_addis_day(r.edited_at) > public.pos_addis_day(s.created_at)
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = s.customer_id AND u.id = s.cashier_id AND u.is_demo)
UNION ALL
 SELECT s.customer_id, COALESCE(s.voided_shift_id, s.shift_id), s.voided_at, 'VOID',
        -s.refund_cash_minor_units, -s.refund_bank_minor_units
   FROM public.sales s
  WHERE s.status = 'VOIDED'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = s.customer_id AND u.id = s.cashier_id AND u.is_demo)
UNION ALL
 SELECT r.customer_id, COALESCE(r.refund_shift_id, s.shift_id), r.edited_at, 'RETURN',
        -r.refund_cash_minor_units, -r.refund_bank_minor_units
   FROM public.sale_revisions r
   JOIN public.sales s ON s.customer_id = r.customer_id AND s.id = r.sale_id
  WHERE r.kind = 'RETURN'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = s.customer_id AND u.id = s.cashier_id AND u.is_demo)
UNION ALL
 SELECT pk.customer_id, COALESCE(pk.shift_id, s.shift_id), pk.created_at, 'CANCEL',
        CASE WHEN pk.refund_method = 'CASH' THEN -pk.refund_minor_units ELSE 0 END,
        CASE WHEN pk.refund_method = 'BANK' THEN -pk.refund_minor_units ELSE 0 END
   FROM public.sale_pickups pk
   JOIN public.sales s ON s.customer_id = pk.customer_id AND s.id = pk.sale_id
  WHERE pk.kind = 'CANCEL'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = s.customer_id AND u.id = s.cashier_id AND u.is_demo)
UNION ALL
 SELECT bp.customer_id, bp.shift_id, bp.created_at, 'FAKTUR',
        CASE WHEN bp.method = 'CASH' THEN -bp.amount_minor_units ELSE 0 END,
        CASE WHEN bp.method = 'BANK' THEN -bp.amount_minor_units ELSE 0 END
   FROM public.bulk_order_payments bp
  WHERE bp.kind = 'REFUND'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = bp.customer_id AND u.id = bp.created_by AND u.is_demo)
UNION ALL
 -- A 'refund:' row only puts the customer's account right; its money is in the
 -- VOID or RETURN above.
 SELECT cr.customer_id, cr.shift_id, cr.created_at, 'REPAID',
        cr.cash_minor_units, cr.bank_minor_units
   FROM public.credit_repayments cr
  WHERE cr.id NOT LIKE 'refund:%'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = cr.customer_id AND u.id = cr.created_by AND u.is_demo)
UNION ALL
 SELECT cm.customer_id, cm.shift_id, cm.created_at,
        CASE WHEN cm.type = 'DEPOSIT' THEN 'DEPOSIT'
             WHEN cm.type = 'WITHDRAWAL' AND cm.purpose = 'WORKERS_PAY' THEN 'WORKERS'
             ELSE 'OUT' END,
        CASE WHEN cm.type = 'DEPOSIT' THEN cm.amount_minor_units
             ELSE -cm.amount_minor_units END, 0
   FROM public.cash_movements cm
  WHERE cm.type IN ('DEPOSIT', 'WITHDRAWAL', 'EXPENSE')
    AND (cm.void_status IS DISTINCT FROM 'APPROVED'
      OR public.pos_addis_day(cm.voided_at) > public.pos_addis_day(cm.created_at))
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = cm.customer_id AND u.id = cm.user_id AND u.is_demo)
UNION ALL
 -- Voided on a later day: it goes back on that day.
 SELECT cm.customer_id, public.pos_shift_at(cm.customer_id, cm.voided_at, cm.shift_id), cm.voided_at,
        CASE WHEN cm.type = 'DEPOSIT' THEN 'DEPOSIT_VOID' ELSE 'OUT_VOID' END,
        CASE WHEN cm.type = 'DEPOSIT' THEN -cm.amount_minor_units
             ELSE cm.amount_minor_units END, 0
   FROM public.cash_movements cm
  WHERE cm.type IN ('DEPOSIT', 'WITHDRAWAL', 'EXPENSE')
    AND cm.void_status = 'APPROVED'
    AND public.pos_addis_day(cm.voided_at) > public.pos_addis_day(cm.created_at)
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = cm.customer_id AND u.id = cm.user_id AND u.is_demo)
UNION ALL
 -- Salesman bank money stays out of the Register. An undone payment keeps its
 -- day; the cash leaves on the day of the undo.
 SELECT sp.customer_id, sp.shift_id, COALESCE(sp.decided_at, sp.created_at), 'SALESMAN',
        sp.amount_minor_units, 0
   FROM public.salesman_payments sp
  WHERE sp.method = 'CASH' AND sp.shift_id IS NOT NULL
    AND (COALESCE(sp.status, 'APPROVED') = 'APPROVED' OR sp.undone_at IS NOT NULL)
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = sp.customer_id AND u.id = sp.created_by AND u.is_demo)
UNION ALL
 SELECT sp.customer_id, public.pos_shift_at(sp.customer_id, sp.undone_at, sp.shift_id), sp.undone_at,
        'SALESMAN', -sp.amount_minor_units, 0
   FROM public.salesman_payments sp
  WHERE sp.method = 'CASH' AND sp.shift_id IS NOT NULL AND sp.undone_at IS NOT NULL
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = sp.customer_id AND u.id = sp.created_by AND u.is_demo)
UNION ALL
 -- Cancelled by an older app, which does not say how the money went back.
 SELECT sp.customer_id, sp.shift_id, ss.cancelled_at, 'SALESMAN',
        -sp.amount_minor_units, 0
   FROM public.salesman_payments sp
   JOIN public.salesman_sales ss ON ss.customer_id = sp.customer_id AND ss.id = sp.sale_id
  WHERE ss.cancelled_at IS NOT NULL AND ss.refund_cash_minor_units IS NULL
    AND sp.method = 'CASH' AND sp.shift_id IS NOT NULL
    AND COALESCE(sp.status, 'APPROVED') = 'APPROVED'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = sp.customer_id AND u.id = sp.created_by AND u.is_demo)
UNION ALL
 SELECT ss.customer_id, public.pos_shift_at(ss.customer_id, ss.cancelled_at, NULL), ss.cancelled_at,
        'SALESMAN', -ss.refund_cash_minor_units, 0
   FROM public.salesman_sales ss
  WHERE ss.cancelled_at IS NOT NULL AND ss.refund_cash_minor_units > 0
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = ss.customer_id AND u.id = ss.cancelled_by AND u.is_demo)
UNION ALL
 SELECT sr.customer_id, public.pos_shift_at(sr.customer_id, sr.created_at, NULL), sr.created_at,
        'SALESMAN', -sr.cash_minor_units, 0
   FROM public.salesman_returns sr
  WHERE sr.cash_minor_units > 0
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = sr.customer_id AND u.id = sr.created_by AND u.is_demo);

CREATE OR REPLACE FUNCTION public.pos_register_days(p_customer uuid, p_start date, p_end date) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_from timestamptz := p_start::timestamp AT TIME ZONE 'Africa/Addis_Ababa';
  v_to timestamptz := (p_end + 1)::timestamp AT TIME ZONE 'Africa/Addis_Ababa';
  v_opening bigint := public.pos_register_drawer_at(p_customer, v_from);
BEGIN
  RETURN (WITH days AS (
    SELECT gs::date AS day
    FROM generate_series(p_start, p_end, interval '1 day') gs
  ), moves AS (
    SELECT (m.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date AS day,
      SUM(m.cash) AS moved,
      SUM(m.cash) FILTER (WHERE m.kind = 'SALE') AS cash_sales,
      SUM(m.bank) FILTER (WHERE m.kind IN ('SALE', 'EDIT')) AS bank_sales,
      SUM(m.cash) FILTER (WHERE m.kind IN ('EDIT', 'DEPOSIT_VOID', 'OUT_VOID')) AS changes,
      SUM(m.cash) FILTER (WHERE m.kind = 'REPAID') AS repaid,
      -SUM(m.cash) FILTER (WHERE m.kind IN ('VOID', 'RETURN')) AS void_refunds,
      -SUM(m.cash) FILTER (WHERE m.kind IN ('CANCEL', 'FAKTUR')) AS cash_refunds,
      -SUM(m.bank) FILTER (WHERE m.kind IN ('VOID', 'RETURN', 'CANCEL', 'FAKTUR')) AS bank_refunds,
      -SUM(m.cash) FILTER (WHERE m.kind = 'WORKERS') AS workers,
      SUM(m.cash) FILTER (WHERE m.kind = 'DEPOSIT') AS credits,
      COUNT(*) FILTER (WHERE m.kind = 'DEPOSIT') AS credits_n,
      -SUM(m.cash) FILTER (WHERE m.kind = 'OUT') AS debits,
      COUNT(*) FILTER (WHERE m.kind = 'OUT') AS debits_n,
      COUNT(*) FILTER (WHERE m.kind = 'VOID') AS voided_n,
      SUM(m.cash) FILTER (WHERE m.kind = 'SALESMAN') AS salesman
    FROM public.pos_drawer_moves m
    WHERE m.customer_id = p_customer
      AND m.created_at >= v_from AND m.created_at < v_to
    GROUP BY 1
  ), sold AS (
    SELECT (s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date AS day,
      COUNT(*) AS n
    FROM public.sales s
    WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'
      AND s.payment_method <> 'LOAN'
      AND NOT EXISTS (SELECT 1 FROM public.pos_users u
        WHERE u.customer_id = s.customer_id AND u.id = s.cashier_id AND u.is_demo)
      AND s.created_at >= v_from AND s.created_at < v_to
    GROUP BY 1
  ), balance AS (
    SELECT d.day, COALESCE(m.moved, 0) AS moved,
      v_opening + SUM(COALESCE(m.moved, 0)) OVER (ORDER BY d.day) AS drawer_end
    FROM days d LEFT JOIN moves m USING (day)
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'day', x.day,
    'drawer_start', x.drawer_end - x.moved,
    'drawer_end', x.drawer_end,
    'cash_sales', COALESCE(m.cash_sales, 0),
    'bank_sales', COALESCE(m.bank_sales, 0),
    'credit_repayments_cash', COALESCE(m.repaid, 0),
    -- Voided sales and returned items.
    'void_refunds_cash', COALESCE(m.void_refunds, 0),
    'workers_paid', COALESCE(m.workers, 0),
    'credits_in', COALESCE(m.credits, 0),
    'debits_out', COALESCE(m.debits, 0),
    -- Goods still to pick up and fakturs.
    'cash_refunds', COALESCE(m.cash_refunds, 0),
    -- Every refund by bank; it does not touch the drawer.
    'bank_refunds', COALESCE(m.bank_refunds, 0),
    -- Sales and cash of an earlier day that were edited or voided on this one.
    'cash_payment_changes', COALESCE(m.changes, 0),
    'salesman_cash', COALESCE(m.salesman, 0),
    'sales_count', COALESCE(sold.n, 0),
    'credits_count', COALESCE(m.credits_n, 0),
    'debits_count', COALESCE(m.debits_n, 0),
    'voided_count', COALESCE(m.voided_n, 0)) ORDER BY x.day), '[]'::jsonb)
  FROM balance x
  LEFT JOIN sold USING (day) LEFT JOIN moves m USING (day));
END;
$$;

CREATE OR REPLACE FUNCTION public.pos_shift_counters(p_customer uuid, p_shift_id text, p_start timestamptz, p_end timestamptz) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT jsonb_build_object(
    'cash_sales', COALESCE(SUM(m.cash) FILTER (WHERE m.kind IN ('SALE', 'EDIT', 'REPAID')), 0),
    'bank_sales', COALESCE(SUM(m.bank) FILTER (WHERE m.kind IN ('SALE', 'EDIT', 'REPAID')), 0),
    'deposits', COALESCE(SUM(m.cash) FILTER (WHERE m.kind IN ('DEPOSIT', 'DEPOSIT_VOID')), 0),
    'withdrawals', COALESCE(-SUM(m.cash) FILTER (WHERE m.kind IN ('OUT', 'OUT_VOID', 'WORKERS')), 0))
  FROM public.pos_drawer_moves m
  WHERE m.customer_id = p_customer AND m.shift_id = p_shift_id
    AND (p_start IS NULL OR m.created_at >= p_start)
    AND (p_end IS NULL OR m.created_at < p_end);
$$;

-- What the drawer holds now. The lock makes two tills that take cash wait for
-- each other until [pos_keep_drawer] has looked.
CREATE FUNCTION public.pos_drawer_now(p_customer uuid) RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  IF current_setting('pos.inventory_sync', true) = 'on' THEN RETURN NULL; END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));
  RETURN public.pos_register_drawer_at(p_customer, 'infinity');
END $$;

-- Refuses a change that takes cash the drawer does not have. A device that syncs
-- is never refused: that cash has already left the shop's drawer.
CREATE FUNCTION public.pos_keep_drawer(p_customer uuid, p_before bigint) RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_after bigint;
BEGIN
  IF current_setting('pos.inventory_sync', true) = 'on' THEN RETURN; END IF;
  v_after := public.pos_register_drawer_at(p_customer, 'infinity');
  IF v_after < 0 AND v_after < p_before THEN
    RAISE EXCEPTION 'Not enough cash in the Register. It holds %. Do Cash in first, or use the bank.',
      public.pos_format_br(GREATEST(p_before, 0));
  END IF;
END $$;
REVOKE ALL ON FUNCTION public.pos_addis_day(timestamptz), public.pos_shift_at(uuid, timestamptz, text),
  public.pos_drawer_now(uuid), public.pos_keep_drawer(uuid, bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pos_addis_day(timestamptz), public.pos_shift_at(uuid, timestamptz, text)
  TO service_role;

-- What still has to be paid on a Salesman sale. [p_waiting]: a payment that waits
-- for the owner already takes its place.
CREATE FUNCTION public.pos_salesman_owed(p_customer uuid, p_sale text, p_waiting boolean) RETURNS bigint
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT public.pos_salesman_amount(s.quantity_milliunits - r.qty, s.unit_price_minor_units)
    + r.money
    - COALESCE((SELECT SUM(p.amount_minor_units) FROM public.salesman_payments p
        WHERE p.customer_id = s.customer_id AND p.sale_id = s.id
          AND (COALESCE(p.status, 'APPROVED') = 'APPROVED'
            OR (p_waiting AND p.status = 'PENDING'))), 0)::bigint
  FROM public.salesman_sales s
  CROSS JOIN LATERAL (
    SELECT COALESCE(SUM(b.quantity_milliunits), 0)::bigint AS qty,
      COALESCE(SUM(b.cash_minor_units + b.bank_minor_units), 0)::bigint AS money
    FROM public.salesman_returns b
    WHERE b.customer_id = s.customer_id AND b.sale_id = s.id) r
  WHERE s.customer_id = p_customer AND s.id = p_sale;
$$;

-- The cash part of [p_total] for {method, cash_minor_units, bank_name}.
CREATE FUNCTION public.pos_refund_cash(p_refund jsonb, p_total bigint) RETURNS bigint
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO ''
    AS $$
BEGIN
  RETURN CASE upper(COALESCE(p_refund->>'method', ''))
    WHEN 'CASH' THEN p_total
    WHEN 'BANK' THEN 0
    WHEN 'BOTH' THEN LEAST(GREATEST(COALESCE((p_refund->>'cash_minor_units')::bigint, 0), 0), p_total)
  END;
END $$;

CREATE OR REPLACE FUNCTION public.pos_salesman_left(p_customer uuid, p_item text, p_except text) RETURNS bigint
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT i.quantity_milliunits
    + COALESCE((SELECT SUM(a.delta_milliunits) FROM public.salesman_adjustments a
        WHERE a.customer_id = i.customer_id AND a.item_id = i.id), 0)::bigint
    - COALESCE((SELECT SUM(s.quantity_milliunits) FROM public.salesman_sales s
        WHERE s.customer_id = i.customer_id AND s.item_id = i.id
          AND s.cancelled_at IS NULL AND s.id IS DISTINCT FROM p_except), 0)::bigint
    + COALESCE((SELECT SUM(b.quantity_milliunits) FROM public.salesman_returns b
        JOIN public.salesman_sales s ON s.customer_id = b.customer_id AND s.id = b.sale_id
        WHERE s.customer_id = i.customer_id AND s.item_id = i.id
          AND s.cancelled_at IS NULL AND s.id IS DISTINCT FROM p_except), 0)::bigint
  FROM public.salesman_items i WHERE i.customer_id = p_customer AND i.id = p_item;
$$;

-- "Undid 500 Br on S-00012 for Abebe."
CREATE FUNCTION public.pos_salesman_log_on(p_customer uuid, p_actor text, p_action text, p_what text, p_sale text) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT public.pos_salesman_log(p_customer, p_actor, p_action, p_what || ' on S-'
    || lpad(s.sale_no::text, GREATEST(5, length(s.sale_no::text)), '0') || ' for ' || c.name || '.')
  FROM public.salesman_sales s
  JOIN public.salesman_customers c
    ON c.customer_id = s.customer_id AND c.id = s.salesman_customer_id
  WHERE s.customer_id = p_customer AND s.id = p_sale;
$$;

-- Goods of a given sale that came back. The money that is now too much goes back
-- the way the owner chose.
CREATE FUNCTION public.pos_salesman_return(
    p_customer uuid, p_actor text, p_sale text, p_id text, p_quantity bigint,
    p_reason text, p_refund jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  s public.salesman_sales%ROWTYPE;
  v_unit text;
  v_kept bigint;
  v_back bigint;
  v_cash bigint;
BEGIN
  IF p_id IS NULL THEN RAISE EXCEPTION 'Something is missing. Try again.'; END IF;
  IF EXISTS (SELECT 1 FROM public.salesman_returns
      WHERE customer_id = p_customer AND id = p_id) THEN RETURN; END IF;
  SELECT * INTO s FROM public.salesman_sales WHERE customer_id = p_customer AND id = p_sale;
  SELECT unit INTO v_unit FROM public.salesman_items
  WHERE customer_id = p_customer AND id = s.item_id;
  IF s.given_at IS NULL THEN RAISE EXCEPTION 'The goods are not given yet.'; END IF;
  IF COALESCE(p_quantity, 0) <= 0 THEN RAISE EXCEPTION 'Write the quantity.'; END IF;
  IF btrim(COALESCE(p_reason, '')) = '' THEN RAISE EXCEPTION 'Write the reason.'; END IF;
  v_kept := s.quantity_milliunits - (SELECT COALESCE(SUM(quantity_milliunits), 0)
    FROM public.salesman_returns WHERE customer_id = p_customer AND sale_id = p_sale);
  IF p_quantity > v_kept THEN
    RAISE EXCEPTION 'The customer has only % %.', public.pos_salesman_qty(v_kept), v_unit;
  END IF;
  v_back := GREATEST(public.pos_salesman_amount(v_kept, s.unit_price_minor_units)
    - public.pos_salesman_amount(v_kept - p_quantity, s.unit_price_minor_units)
    - public.pos_salesman_owed(p_customer, p_sale, false), 0);
  v_cash := public.pos_refund_cash(p_refund, v_back);
  IF v_back > 0 AND v_cash IS NULL THEN
    RAISE EXCEPTION 'Choose how to give the money back.';
  END IF;
  IF v_cash > 0 THEN PERFORM public.pos_ensure_shift(p_customer, p_actor, NULL); END IF;
  INSERT INTO public.salesman_returns (customer_id, id, sale_id, quantity_milliunits,
    cash_minor_units, bank_minor_units, bank_name, reason, created_by, created_at)
  VALUES (p_customer, p_id, p_sale, p_quantity, COALESCE(v_cash, 0), v_back - COALESCE(v_cash, 0),
    CASE WHEN v_back > COALESCE(v_cash, 0) THEN public.pos_bank_name('BANK', p_refund->>'bank_name') END,
    btrim(p_reason), p_actor, now());
  UPDATE public.salesman_sales SET updated_at = now()
  WHERE customer_id = p_customer AND id = p_sale;
  PERFORM public.pos_salesman_log_on(p_customer, p_actor, 'SALESMAN_GOODS_RETURNED',
    'Took back ' || public.pos_salesman_qty(p_quantity) || ' ' || v_unit
      || CASE WHEN v_back > 0 THEN ' and gave back ' || public.pos_format_br(v_back) ELSE '' END, p_sale);
END $$;

REVOKE ALL ON FUNCTION public.pos_salesman_owed(uuid, text, boolean),
  public.pos_refund_cash(jsonb, bigint), public.pos_salesman_log_on(uuid, text, text, text, text),
  public.pos_salesman_return(uuid, text, text, text, bigint, text, jsonb) FROM PUBLIC;

-- Small changes to big functions are made in place instead of repeating them.
CREATE FUNCTION public.pos_patch_function(p_name text, p_old text, p_new text) RETURNS void
    LANGUAGE plpgsql SET search_path TO ''
    AS $$
DECLARE
  v text := pg_catalog.pg_get_functiondef(p_name::regprocedure);
BEGIN
  IF length(v) - length(replace(v, p_old, '')) <> length(p_old) THEN
    RAISE EXCEPTION '% is not the expected version: %', p_name, p_old;
  END IF;
  EXECUTE replace(v, p_old, p_new);
END $$;
REVOKE ALL ON FUNCTION public.pos_patch_function(text, text, text) FROM PUBLIC;

-- Everything that can take cash out of the drawer looks before and after.
DO $do$
DECLARE
  f text;
BEGIN
  PERFORM public.pos_patch_function('public.pos_void_sale(uuid,text,text,text,jsonb)',
    E'AS $function$\nBEGIN\n', E'AS $function$\nDECLARE\n  v_drawer bigint := public.pos_drawer_now(p_customer);\nBEGIN\n');
  PERFORM public.pos_patch_function('public.pos_approve_void(uuid,text,text,jsonb)',
    E'\nDECLARE\n', E'\nDECLARE\n  v_drawer bigint := public.pos_drawer_now(p_customer);\n');
  FOREACH f IN ARRAY ARRAY[
    'public.pos_void_sale(uuid,text,text,text,jsonb)',
    'public.pos_approve_void(uuid,text,text,jsonb)'] LOOP
    PERFORM public.pos_patch_function(f, E'_id, p_user);\nEND;',
      E'_id, p_user);\n  PERFORM public.pos_keep_drawer(p_customer, v_drawer);\nEND;');
  END LOOP;
  PERFORM public.pos_patch_function('public.pos_cash_movement_void_approve(uuid,text,text)',
    E'\nDECLARE\n', E'\nDECLARE\n  v_drawer bigint := public.pos_drawer_now(p_customer);\n');
  PERFORM public.pos_patch_function('public.pos_cash_movement_void_approve(uuid,text,text)',
    E'RAISE EXCEPTION ''This void request is no longer pending.'';\n  END IF;',
    E'RAISE EXCEPTION ''This void request is no longer pending.'';\n  END IF;\n  PERFORM public.pos_keep_drawer(p_customer, v_drawer);');
  PERFORM public.pos_patch_function('public.pos_cancel_pickup_remainder(uuid,text,text,jsonb,text,text,text,bigint)',
    E'\nDECLARE\n', E'\nDECLARE\n  v_drawer bigint := public.pos_drawer_now(p_customer);\n');
  PERFORM public.pos_patch_function('public.pos_cancel_pickup_remainder(uuid,text,text,jsonb,text,text,text,bigint)',
    '  RETURN jsonb_build_object', E'  PERFORM public.pos_keep_drawer(p_customer, v_drawer);\n  RETURN jsonb_build_object');
  PERFORM public.pos_patch_function('public.pos_bulk_order_refund(uuid,text,text,bigint,bigint,text,bigint,text)',
    E'\nDECLARE\n', E'\nDECLARE\n  v_drawer bigint := public.pos_drawer_now(p_customer);\n');
  PERFORM public.pos_patch_function('public.pos_bulk_order_refund(uuid,text,text,bigint,bigint,text,bigint,text)',
    E'WHERE p.amount > 0;\n', E'WHERE p.amount > 0;\n  PERFORM public.pos_keep_drawer(p_customer, v_drawer);\n');
  -- These end with RETURN of an inner function.
  PERFORM public.pos_patch_function('public.pos_add_cash_movement(uuid,text,text,text,bigint,text,text,text,text)',
    E'AS $function$\nBEGIN', E'AS $function$\nDECLARE\n  v_drawer bigint := public.pos_drawer_now(p_customer);\n  v_out jsonb;\nBEGIN');
  PERFORM public.pos_patch_function('public.pos_add_cash_movement(uuid,text,text,text,bigint,text,text,text,text)',
    'RETURN public.pos_add_cash_movement_unchecked(', 'v_out := public.pos_add_cash_movement_unchecked(');
  PERFORM public.pos_patch_function('public.pos_add_cash_movement(uuid,text,text,text,bigint,text,text,text,text)',
    E'p_movement_id, p_purpose);\n', E'p_movement_id, p_purpose);\n  PERFORM public.pos_keep_drawer(p_customer, v_drawer);\n  RETURN v_out;\n');
  PERFORM public.pos_patch_function('public.pos_swap_collect_later(uuid,text,text,jsonb,jsonb,jsonb)',
    E'AS $function$\nBEGIN', E'AS $function$\nDECLARE\n  v_drawer bigint := public.pos_drawer_now(p_customer);\n  v_out jsonb;\nBEGIN');
  PERFORM public.pos_patch_function('public.pos_swap_collect_later(uuid,text,text,jsonb,jsonb,jsonb)',
    'RETURN public.pos_swap_collect_later_base(', 'v_out := public.pos_swap_collect_later_base(');
  PERFORM public.pos_patch_function('public.pos_swap_collect_later(uuid,text,text,jsonb,jsonb,jsonb)',
    E'p_new_sale, p_initial_pickups);\n', E'p_new_sale, p_initial_pickups);\n  PERFORM public.pos_keep_drawer(p_customer, v_drawer);\n  RETURN v_out;\n');
  PERFORM public.pos_patch_function('public.pos_sale_edit_apply_core(uuid,text,jsonb)',
    E'\nDECLARE\n', E'\nDECLARE\n  v_drawer bigint := public.pos_drawer_now(p_customer);\n  v_out jsonb;\n');
  PERFORM public.pos_patch_function('public.pos_sale_edit_apply_core(uuid,text,jsonb)',
    E'RETURN public.pos_sale_edit_apply_base(p_customer, p_user, p_payload);\n',
    E'v_out := public.pos_sale_edit_apply_base(p_customer, p_user, p_payload);\n  PERFORM public.pos_keep_drawer(p_customer, v_drawer);\n  RETURN v_out;\n');
END $do$;

-- Salesman: the owner's cancel says how the money goes back; undo of a payment
-- and return of goods are the owner's too (every action not named at the top is).
DO $do$
DECLARE
  w text := 'public.pos_salesman_write(uuid,text,text,jsonb)';
  r text := 'public.pos_salesman_sync_row(uuid,text,text,text,jsonb)';
  c text[];
BEGIN
  FOREACH c SLICE 1 IN ARRAY ARRAY[
    [w, E'\nDECLARE\n', E'\nDECLARE\n  v_drawer bigint := public.pos_drawer_now(p_customer);\n'],
    [w, $a$    IF s.cancelled_at IS NOT NULL THEN RAISE EXCEPTION 'This sale is cancelled.'; END IF;$a$,
$b$    IF p_action = 'undo_salesman_payment' THEN
      SELECT * INTO p FROM public.salesman_payments
      WHERE customer_id = p_customer AND sale_id = v_id AND id = v_payment;
      IF NOT FOUND THEN RAISE EXCEPTION 'That payment could not be found.'; END IF;
      IF p.undone_at IS NOT NULL THEN RETURN jsonb_build_object('id', v_id); END IF;
      IF COALESCE(p.status, 'APPROVED') <> 'APPROVED' THEN
        RAISE EXCEPTION 'Only a payment that counts can be undone.';
      END IF;
    ELSIF p_action = 'return_salesman_sale' AND EXISTS (SELECT 1 FROM public.salesman_returns
        WHERE customer_id = p_customer AND id = p_body->>'return_id') THEN
      RETURN jsonb_build_object('id', v_id);
    END IF;
    IF s.cancelled_at IS NOT NULL THEN RAISE EXCEPTION 'This sale is cancelled.'; END IF;$b$],
    [w, $a$    UPDATE public.salesman_sales SET cancelled_at = now(), cancelled_by = p_actor,
      updated_at = now() WHERE customer_id = p_customer AND id = v_id;$a$,
$b$    IF p_body->'refund' IS NOT NULL AND jsonb_typeof(p_body->'refund') = 'object' THEN
      SELECT COALESCE(SUM(amount_minor_units), 0) INTO v_paid FROM public.salesman_payments
      WHERE customer_id = p_customer AND sale_id = v_id
        AND COALESCE(status, 'APPROVED') = 'APPROVED';
      v_cash := public.pos_refund_cash(p_body->'refund', v_paid);
      IF v_cash IS NULL THEN RAISE EXCEPTION 'Choose how to give the money back.'; END IF;
      IF v_cash > 0 THEN PERFORM public.pos_ensure_shift(p_customer, p_actor, NULL); END IF;
      UPDATE public.salesman_sales SET refund_cash_minor_units = v_cash,
        refund_bank_minor_units = v_paid - v_cash,
        refund_bank_name = CASE WHEN v_paid > v_cash
          THEN public.pos_bank_name('BANK', p_body->'refund'->>'bank_name') END
      WHERE customer_id = p_customer AND id = v_id;
    END IF;
    UPDATE public.salesman_sales SET cancelled_at = now(), cancelled_by = p_actor,
      updated_at = now() WHERE customer_id = p_customer AND id = v_id;$b$],
    [w, $a$    v_left := public.pos_salesman_amount(s.quantity_milliunits, s.unit_price_minor_units) - v_paid;
$a$, $b$    v_left := public.pos_salesman_owed(p_customer, v_id, true);
$b$],
    [w, $a$RAISE EXCEPTION 'Only % is not paid.', public.pos_format_br(v_left);$a$,
     $b$RAISE EXCEPTION 'Only % is not paid.', public.pos_format_br(GREATEST(v_left, 0));$b$],
    [w, $a$    v_left := public.pos_salesman_amount(s.quantity_milliunits, s.unit_price_minor_units)
      - (SELECT COALESCE(SUM(amount_minor_units), 0) FROM public.salesman_payments
         WHERE customer_id = p_customer AND sale_id = v_id
           AND COALESCE(status, 'APPROVED') = 'APPROVED');
$a$, $b$    v_left := public.pos_salesman_owed(p_customer, v_id, false);
$b$],
    [w, $a$  ELSE
    RAISE EXCEPTION 'Unknown Salesman action.';
  END IF;
$a$, $b$  ELSIF p_action = 'undo_salesman_payment' THEN
    -- A return that already gave this money back needs it to stay.
    IF (SELECT COALESCE(SUM(cash_minor_units + bank_minor_units), 0) FROM public.salesman_returns
        WHERE customer_id = p_customer AND sale_id = v_id) > (
        SELECT COALESCE(SUM(amount_minor_units), 0) FROM public.salesman_payments
        WHERE customer_id = p_customer AND sale_id = v_id AND id <> p.id
          AND COALESCE(status, 'APPROVED') = 'APPROVED') THEN
      RAISE EXCEPTION 'Money was already given back on this sale.';
    END IF;
    UPDATE public.salesman_payments SET status = 'REJECTED', undone_at = now(), undone_by = p_actor
    WHERE customer_id = p_customer AND id = p.id;
    UPDATE public.salesman_sales SET updated_at = now()
    WHERE customer_id = p_customer AND id = v_id;
    PERFORM public.pos_salesman_log_on(p_customer, p_actor, 'SALESMAN_PAYMENT_UNDONE',
      'Undid ' || public.pos_format_br(p.amount_minor_units), v_id);

  ELSIF p_action = 'return_salesman_sale' THEN
    PERFORM public.pos_salesman_return(p_customer, p_actor, v_id,
      NULLIF(btrim(COALESCE(p_body->>'return_id', '')), ''), v_qty,
      p_body->>'reason', p_body->'refund');
  ELSE
    RAISE EXCEPTION 'Unknown Salesman action.';
  END IF;
  PERFORM public.pos_keep_drawer(p_customer, v_drawer);
$b$],

    [r, E'\nDECLARE\n', E'\nDECLARE\n  v_undone timestamptz;\n'],
    [r, $a$    AND id = CASE WHEN p_type = 'salesman_payment' THEN r->>'sale_id' ELSE p_id END;$a$,
     $b$    AND id = CASE WHEN p_type IN ('salesman_payment', 'salesman_return')
      THEN r->>'sale_id' ELSE p_id END;

  IF p_type = 'salesman_return' THEN
    IF NOT FOUND THEN RETURN 'DEFERRED: the Salesman sale has not landed yet.'; END IF;
    IF EXISTS (SELECT 1 FROM public.salesman_returns
        WHERE customer_id = p_customer AND id = p_id) THEN RETURN NULL; END IF;
    IF s.cancelled_at IS NOT NULL THEN RETURN 'REFUSED: This sale is cancelled.'; END IF;
    IF s.given_at IS NULL THEN RETURN 'DEFERRED: the goods are not given yet.'; END IF;
    -- Two devices took the same goods back.
    IF (r->>'quantity_milliunits')::bigint > s.quantity_milliunits
        - (SELECT COALESCE(SUM(quantity_milliunits), 0) FROM public.salesman_returns
           WHERE customer_id = p_customer AND sale_id = s.id) THEN
      RETURN 'REFUSED: These goods were already taken back.';
    END IF;
    INSERT INTO public.salesman_returns (customer_id, id, sale_id, quantity_milliunits,
      cash_minor_units, bank_minor_units, bank_name, reason, created_by, created_at)
    VALUES (p_customer, p_id, s.id, (r->>'quantity_milliunits')::bigint,
      COALESCE((r->>'cash_minor_units')::bigint, 0), COALESCE((r->>'bank_minor_units')::bigint, 0),
      public.pos_bank_name('BANK', r->>'bank_name'), btrim(r->>'reason'), v_creator, v_made);
    PERFORM public.pos_salesman_log_on(p_customer, p_actor, 'SALESMAN_GOODS_RETURNED',
      'Took back ' || public.pos_salesman_qty((r->>'quantity_milliunits')::bigint)
        || CASE WHEN COALESCE((r->>'cash_minor_units')::bigint, 0)
             + COALESCE((r->>'bank_minor_units')::bigint, 0) > 0
           THEN ' and gave back ' || public.pos_format_br(COALESCE((r->>'cash_minor_units')::bigint, 0)
             + COALESCE((r->>'bank_minor_units')::bigint, 0)) ELSE '' END, s.id);
    RETURN NULL;
  END IF;$b$],
    [r, $a$    v_status := CASE WHEN v_owner THEN r->>'status' ELSE 'PENDING' END;
    IF r->>'method' = 'CASH' AND r->>'shift_id' IS NOT NULL
       AND COALESCE(v_status, 'APPROVED') = 'APPROVED' THEN$a$,
     $b$    v_status := CASE WHEN v_owner THEN r->>'status' ELSE 'PENDING' END;
    v_undone := CASE WHEN v_owner THEN public.pos_clamp_business_time(r->>'undone_at') END;
    IF r->>'method' = 'CASH' AND r->>'shift_id' IS NOT NULL
       AND (COALESCE(v_status, 'APPROVED') = 'APPROVED' OR v_undone IS NOT NULL) THEN$b$],
    [r, $a$       status, decided_by, decided_at, shift_id)
    VALUES (p_customer, p_id, s.id,$a$, $b$       status, undone_at, undone_by, decided_by, decided_at, shift_id)
    VALUES (p_customer, p_id, s.id,$b$],
    [r, $a$      v_status, CASE WHEN v_status <> 'PENDING' THEN p_actor END,
      CASE WHEN v_status <> 'PENDING'
        THEN$a$, $b$      v_status, v_undone, CASE WHEN v_undone IS NOT NULL THEN p_actor END,
      CASE WHEN v_status <> 'PENDING' THEN p_actor END,
      -- The owner's own payment that was undone counts from when it was made.
      CASE WHEN v_status <> 'PENDING' AND (v_undone IS NULL OR r->>'decided_at' IS NOT NULL)
        THEN$b$],
    [r, $a$        shift_id = v_shift
      WHERE customer_id = p_customer AND id = p_id AND status = 'PENDING';
      GET DIAGNOSTICS v_rows = ROW_COUNT;
    END IF;$a$, $b$        shift_id = v_shift, undone_at = v_undone,
        undone_by = CASE WHEN v_undone IS NOT NULL THEN p_actor END
      WHERE customer_id = p_customer AND id = p_id AND status = 'PENDING';
      GET DIAGNOSTICS v_rows = ROW_COUNT;
    END IF;
    IF v_undone IS NOT NULL THEN
      IF v_rows = 0 THEN
        UPDATE public.salesman_payments SET status = 'REJECTED', undone_at = v_undone,
          undone_by = p_actor
        WHERE customer_id = p_customer AND id = p_id AND undone_at IS NULL
          AND COALESCE(status, 'APPROVED') = 'APPROVED';
        GET DIAGNOSTICS v_rows = ROW_COUNT;
      END IF;
      IF v_rows > 0 THEN
        PERFORM public.pos_salesman_log_on(p_customer, p_actor, 'SALESMAN_PAYMENT_UNDONE',
          'Undid ' || public.pos_format_br((r->>'amount_minor_units')::bigint), s.id);
      END IF;
      RETURN NULL;
    END IF;$b$],
    [r, $a$    n.cancelled_by := p_actor;
$a$, $b$    n.cancelled_by := p_actor;
    n.refund_cash_minor_units := (r->>'refund_cash_minor_units')::bigint;
    n.refund_bank_minor_units := (r->>'refund_bank_minor_units')::bigint;
    n.refund_bank_name := public.pos_bank_name('BANK', r->>'refund_bank_name');
$b$],
    [r, $a$    cancelled_at = n.cancelled_at, cancelled_by = n.cancelled_by,
$a$, $b$    cancelled_at = n.cancelled_at, cancelled_by = n.cancelled_by,
    refund_cash_minor_units = n.refund_cash_minor_units,
    refund_bank_minor_units = n.refund_bank_minor_units, refund_bank_name = n.refund_bank_name,
$b$],
    ['public.pos_salesman_sync_apply(uuid,integer,text,jsonb)',
     $a$        WHEN 'salesman_payment' THEN 3
$a$, $b$        WHEN 'salesman_payment' THEN 3
        WHEN 'salesman_return' THEN 4
$b$],
    ['public.pos_shift_summary(uuid,text)', $a$'cash_sales', COALESCE(SUM(m.cash) FILTER (WHERE m.kind IN ('SALE', 'REPAID'))$a$,
     $b$'cash_sales', COALESCE(SUM(m.cash) FILTER (WHERE m.kind IN ('SALE', 'EDIT', 'REPAID'))$b$],
    ['public.pos_shift_summary(uuid,text)', $a$'bank_sales', COALESCE(SUM(m.bank) FILTER (WHERE m.kind IN ('SALE', 'REPAID'))$a$,
     $b$'bank_sales', COALESCE(SUM(m.bank) FILTER (WHERE m.kind IN ('SALE', 'EDIT', 'REPAID'))$b$],
    ['public.pos_shift_summary(uuid,text)', $a$WHERE m.kind = 'DEPOSIT'$a$, $b$WHERE m.kind IN ('DEPOSIT', 'DEPOSIT_VOID')$b$],
    ['public.pos_shift_summary(uuid,text)', $a$('OUT', 'WORKERS')$a$, $b$('OUT', 'OUT_VOID', 'WORKERS')$b$],
    ['public.pos_send_again()', $a$    WHEN 'salesman_payment' THEN 'salesman_payments'
$a$, $b$    WHEN 'salesman_payment' THEN 'salesman_payments'
    WHEN 'salesman_return' THEN 'salesman_returns'
$b$],
    ['public.pos_salesman_book(uuid,text)', $a$    'adjustments', COALESCE(($a$,
     $b$    'returns', COALESCE((SELECT jsonb_agg(to_jsonb(b) - 'customer_id' ORDER BY b.created_at)
      FROM public.salesman_returns b WHERE b.customer_id = p_customer), '[]'::jsonb),
    'adjustments', COALESCE(($b$]
  ] LOOP
    PERFORM public.pos_patch_function(c[1], c[2], c[3]);
  END LOOP;
END $do$;

DROP FUNCTION public.pos_patch_function(text, text, text);
