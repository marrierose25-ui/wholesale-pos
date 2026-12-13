-- 20270103000000_drawer_repayments.sql
--
-- Credit across devices, part 2 (CR-09): debt collections at the till are
-- money in the drawer.
--
-- The native engine has always counted them — sqflite_shift_repository adds
-- SUM(credit_repayments.cash_minor_units) for the shift to cash takings and
-- SUM(bank_minor_units) to bank takings, and folds the cash leg into expected
-- cash. The cloud functions did not, so the same shop closing the same shift
-- from a browser and from a till produced two different expected-cash figures.
-- A cashier who collected 5,000 of debt saw the cloud drawer short by 5,000.
--
-- This file brings the four cloud drawer functions to parity:
--
--   pos_shift_summary      cash_sales / bank_sales gain the collection legs
--   pos_expected_cash      the cash leg is added to expected cash
--   pos_shift_counters     the interval counters gain the same legs
--   pos_close_shift_unchecked  the expected cash it stores on close matches
--
-- It also closes the demo leak on the balance: a collection taken by a
-- training account is practice money, so it must not pay down a real debt
-- (pos_credit_customer_balances) any more than it must not enter the real
-- drawer (the four functions above, which already excluded it).
--
-- Every definition is CREATE OR REPLACE from its latest version, changing only
-- the credit-repayment contribution. Grants are untouched.

-- ---------------------------------------------------------------------------
-- 0. pos_credit_customer_balances: practice money settles no real debt.
-- ---------------------------------------------------------------------------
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
  repaid AS (
    SELECT r.pos_customer_id,
           SUM(CASE WHEN public.pos_is_demo(p_customer, r.created_by) THEN 0
                    ELSE r.cash_minor_units + r.bank_minor_units END) AS repaid
    FROM public.credit_repayments r
    WHERE r.customer_id = p_customer
    GROUP BY r.pos_customer_id
  )
  SELECT COALESCE(d.pos_customer_id, r.pos_customer_id) AS pos_customer_id,
         COALESCE(d.debt, 0) AS debt_minor_units,
         COALESCE(r.repaid, 0) AS repaid_minor_units,
         COALESCE(d.debt, 0) - COALESCE(r.repaid, 0) AS outstanding_minor_units
  FROM debt d
  FULL OUTER JOIN repaid r ON r.pos_customer_id = d.pos_customer_id;
$$;

-- ---------------------------------------------------------------------------
-- 1. pos_shift_summary: credit collections join cash and bank takings.
-- ---------------------------------------------------------------------------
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
BEGIN
  -- CR-09: a debt collection is a tender. The cash portion is money in the
  -- drawer, the bank portion is money in the account, and both belong in the
  -- shift's takings exactly like a sale would.
  SELECT COALESCE(sum(cash_minor_units), 0), COALESCE(sum(bank_minor_units), 0)
    INTO v_credit_cash, v_credit_bank
  FROM public.credit_repayments
  WHERE customer_id = p_customer AND shift_id = p_shift_id
    AND NOT public.pos_is_demo(p_customer, created_by);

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
      + v_credit_cash,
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
      + v_credit_bank,
    'voids', (SELECT COALESCE(sum(total_minor_units), 0) FROM public.sales
        WHERE customer_id = p_customer AND status = 'VOIDED'
          AND NOT public.pos_is_demo(p_customer, cashier_id)
          AND (voided_shift_id = p_shift_id
               OR (shift_id = p_shift_id AND voided_shift_id IS NULL))),
    'deposits', (SELECT COALESCE(sum(amount_minor_units), 0) FROM public.cash_movements
        WHERE customer_id = p_customer AND shift_id = p_shift_id AND type = 'DEPOSIT'
          AND NOT public.pos_is_demo(p_customer, user_id)),
    'withdrawals', (SELECT COALESCE(sum(amount_minor_units), 0) FROM public.cash_movements
        WHERE customer_id = p_customer AND shift_id = p_shift_id
          AND type IN ('WITHDRAWAL', 'EXPENSE')
          AND NOT public.pos_is_demo(p_customer, user_id)),
    'cash_refunds', (SELECT COALESCE(sum(
      COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'CASH'),
        CASE WHEN sales.payment_method = 'CASH'
             THEN sales.total_minor_units ELSE 0 END)), 0)
      FROM public.sales
      WHERE customer_id = p_customer AND status = 'VOIDED'
        AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
        AND voided_shift_id = p_shift_id AND shift_id <> p_shift_id),
    -- The collection legs are reported separately too, so a manager can see
    -- how much of the drawer is new sales and how much is recovered debt.
    'credit_cash', v_credit_cash,
    'credit_bank', v_credit_bank,
    'expected_cash', public.pos_expected_cash(p_customer, p_shift_id)
  ) INTO res;
  RETURN COALESCE(res, '{}'::jsonb);
END;
$function$;

-- ---------------------------------------------------------------------------
-- 2. pos_expected_cash: the cash collection is in the drawer.
-- ---------------------------------------------------------------------------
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
      AND NOT public.pos_is_demo(p_customer, user_id);
  SELECT COALESCE(sum(
    COALESCE(
      (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
       WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
         AND sp.method = 'CASH'),
      CASE WHEN sales.payment_method = 'CASH'
           THEN sales.total_minor_units ELSE 0 END)), 0) INTO refund
    FROM public.sales
    WHERE customer_id = p_customer AND status = 'VOIDED'
      AND sales.payment_method <> 'LOAN'
      AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
      AND voided_shift_id = p_shift_id AND shift_id <> p_shift_id;
  -- CR-09: a cash debt collection is money the cashier physically put in the
  -- drawer, so it must be in the figure they are counted against.
  SELECT COALESCE(sum(cash_minor_units), 0) INTO credit
    FROM public.credit_repayments
    WHERE customer_id = p_customer AND shift_id = p_shift_id
      AND NOT public.pos_is_demo(p_customer, created_by);
  RETURN opening + cash + credit + dep - wdr - refund;
END;
$function$;

-- ---------------------------------------------------------------------------
-- 3. pos_shift_counters: the interval view gains the same legs.
-- ---------------------------------------------------------------------------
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
BEGIN
  SELECT COALESCE(sum(cash_minor_units), 0), COALESCE(sum(bank_minor_units), 0)
    INTO v_credit_cash, v_credit_bank
  FROM public.credit_repayments
  WHERE customer_id = p_customer AND shift_id = p_shift_id
    AND NOT public.pos_is_demo(p_customer, created_by)
    AND (p_start IS NULL OR created_at >= p_start)
    AND (p_end IS NULL OR created_at < p_end);

  SELECT jsonb_build_object(
    'cash_sales', COALESCE(sum(CASE WHEN status = 'COMPLETED' THEN
      COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'CASH'),
        CASE WHEN payment_method = 'CASH'
             THEN total_minor_units ELSE 0 END)
      ELSE 0 END), 0) + v_credit_cash,
    'bank_sales', COALESCE(sum(CASE WHEN status = 'COMPLETED' THEN
      COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'BANK'),
        CASE WHEN payment_method = 'BANK'
             THEN total_minor_units ELSE 0 END)
      ELSE 0 END), 0) + v_credit_bank,
    'deposits', (SELECT COALESCE(sum(amount_minor_units), 0) FROM public.cash_movements
        WHERE customer_id = p_customer AND shift_id = p_shift_id AND type = 'DEPOSIT'
          AND NOT public.pos_is_demo(p_customer, user_id)
          AND (p_start IS NULL OR created_at >= p_start)
          AND (p_end IS NULL OR created_at < p_end)),
    'withdrawals', (SELECT COALESCE(sum(amount_minor_units), 0) FROM public.cash_movements
        WHERE customer_id = p_customer AND shift_id = p_shift_id
          AND type IN ('WITHDRAWAL', 'EXPENSE')
          AND NOT public.pos_is_demo(p_customer, user_id)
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

-- ---------------------------------------------------------------------------
-- 4. pos_close_shift_unchecked: store the same expected cash the drawer shows.
-- ---------------------------------------------------------------------------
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
    AND NOT public.pos_is_demo(p_customer, user_id);

  SELECT COALESCE(sum(
    COALESCE(
      (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
       WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
         AND sp.method = 'CASH'),
      CASE WHEN sales.payment_method = 'CASH'
           THEN sales.total_minor_units ELSE 0 END)), 0) INTO refund
  FROM public.sales
  WHERE customer_id = p_customer AND status = 'VOIDED'
    AND sales.payment_method <> 'LOAN'
    AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
    AND voided_shift_id = p_shift_id AND shift_id <> p_shift_id;

  -- CR-09: the collection leg, so the stored expected figure matches what the
  -- cashier counted against.
  SELECT COALESCE(sum(cash_minor_units), 0) INTO credit
    FROM public.credit_repayments
    WHERE customer_id = p_customer AND shift_id = p_shift_id
      AND NOT public.pos_is_demo(p_customer, created_by);

  expected := shift_row.opening_cash_minor_units + cash_total + credit
              + dep - wdr - refund;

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

-- Grants restated for every re-created function (CREATE OR REPLACE preserves
-- them; this keeps the file self-describing like the baseline).
REVOKE ALL ON FUNCTION public.pos_shift_counters(uuid, text, timestamp with time zone, timestamp with time zone) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_shift_counters(uuid, text, timestamp with time zone, timestamp with time zone) TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_shift_summary(uuid, text) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_shift_summary(uuid, text) TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_expected_cash(uuid, text) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_expected_cash(uuid, text) TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_close_shift_unchecked(uuid, text, text, bigint) FROM PUBLIC, "anon", "authenticated", "service_role";
-- Request 3 boundary: unchecked RPCs are never reachable by service_role.
GRANT EXECUTE ON FUNCTION public.pos_close_shift_unchecked(uuid, text, text, bigint) TO "postgres";
REVOKE ALL ON FUNCTION public.pos_credit_customer_balances(uuid) FROM PUBLIC, "anon", "authenticated", "postgres";
GRANT EXECUTE ON FUNCTION public.pos_credit_customer_balances(uuid) TO "service_role", "postgres";
