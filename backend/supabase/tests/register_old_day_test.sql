-- Fix 8: an edit or a cash-movement void on a later day belongs to that day,
-- so a day that is already closed keeps its numbers.
\set ON_ERROR_STOP on
BEGIN;

DO $$
DECLARE
  t uuid := gen_random_uuid();
  v_from timestamptz := '2026-12-21 00:00'::timestamp AT TIME ZONE 'Africa/Addis_Ababa';
  v_day2 timestamptz := '2026-12-22 00:00'::timestamp AT TIME ZONE 'Africa/Addis_Ababa';
  d1 jsonb;
  d2 jsonb;
  edit_at timestamptz := '2026-12-22 10:00'::timestamp AT TIME ZONE 'Africa/Addis_Ababa';
  void_at timestamptz := '2026-12-22 11:00'::timestamp AT TIME ZONE 'Africa/Addis_Ababa';
BEGIN
  INSERT INTO public.customers (id, name) VALUES (t, 'Old day shop');
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('owner', t, 'owner', 'OWNER', '', '', true, '[]');
  INSERT INTO public.stores (id, customer_id, name, created_at, updated_at)
    VALUES ('st', t, 'Store', now(), now());
  INSERT INTO public.licenses (activation_code, customer_id, seat_limit)
    VALUES ('OLD-DAY-CODE', t, 5);
  INSERT INTO public.device_registrations
    (activation_code, device_fingerprint, device_name)
    VALUES ('OLD-DAY-CODE', 'fp-old-day', 'till');
  INSERT INTO public.shifts
    (id, customer_id, cashier_id, opening_cash_minor_units, status, opened_at)
    VALUES ('old-shift', t, 'owner', 0, 'OPEN', v_from);
  INSERT INTO public.pos_products
    (id, customer_id, name, code, unit, selling_price_minor_units, is_active,
     created_at, updated_at)
    VALUES ('pr', t, 'Sugar', 'sugar', 'Piece', 100, 1, now(), now());
  INSERT INTO public.sales
    (id, customer_id, shift_id, cashier_id, device_id, receipt_number, payment_method, status,
     subtotal_minor_units, discount_minor_units, total_minor_units,
     amount_paid_minor_units, change_minor_units, created_at)
    VALUES ('s1', t, 'old-shift', 'owner', 'fp-old-day', 'R-1', 'CASH', 'COMPLETED',
      50000, 0, 50000, 50000, 0, v_from + interval '10 hours');
  INSERT INTO public.sale_payments
    (id, customer_id, sale_id, method, amount_minor_units, created_at)
    VALUES ('pay1', t, 's1', 'CASH', 45000, v_from + interval '10 hours');
  INSERT INTO public.cash_movements
    (customer_id, id, shift_id, user_id, type, amount_minor_units, reason,
     created_at, void_status, voided_at, voided_by)
    VALUES (t, 'cm1', 'old-shift', 'owner', 'DEPOSIT', 20000, 'Cash in',
      v_from + interval '12 hours', 'APPROVED', void_at, 'owner');
  INSERT INTO public.sale_revisions
    (customer_id, id, sale_id, revision_no, edited_by, edited_at, kind,
     before_json, after_json)
    VALUES (t, 'rev1', 's1', 1, 'owner', edit_at, 'PAYMENTS', '{}'::jsonb, '{}'::jsonb);
  INSERT INTO public.sale_payment_changes
    (customer_id, id, sale_id, revision_id, method, delta_minor_units, created_at, user_id)
    VALUES (t, 'chg1', 's1', 'rev1', 'CASH', -5000, edit_at, 'owner');

  SELECT elem INTO d1 FROM jsonb_array_elements(
    public.pos_register_days(t, '2026-12-21'::date, '2026-12-22'::date)) elem
    WHERE elem->>'day' = '2026-12-21';
  SELECT elem INTO d2 FROM jsonb_array_elements(
    public.pos_register_days(t, '2026-12-21'::date, '2026-12-22'::date)) elem
    WHERE elem->>'day' = '2026-12-22';
  IF (d1->>'cash_sales')::bigint <> 50000
     OR (d1->>'credits_in')::bigint <> 20000
     OR (d1->>'drawer_end')::bigint <> 70000
     OR (d1->>'cash_payment_changes')::bigint <> 0 THEN
    RAISE EXCEPTION 'day 1 did not keep its closing: %', d1;
  END IF;
  IF (d2->>'cash_sales')::bigint <> 0
     OR (d2->>'cash_payment_changes')::bigint <> -25000
     OR (d2->>'drawer_end')::bigint <> 45000 THEN
    RAISE EXCEPTION 'day 2 did not get edit and void: %', d2;
  END IF;
  RAISE NOTICE 'PASS later edit and cash void stay on their own day';
  -- With the void gone, day 2 holds only the edit and names the sale's day.
  DELETE FROM public.cash_movements WHERE id = 'cm1';
  SELECT elem INTO d2 FROM jsonb_array_elements(
    public.pos_register_days(t, '2026-12-21'::date, '2026-12-22'::date)) elem
    WHERE elem->>'day' = '2026-12-22';
  IF d2->>'edited_sale_from' IS DISTINCT FROM '2026-12-21' THEN
    RAISE EXCEPTION 'a day with only an edit names no sale day: %', d2;
  END IF;
END $$;

ROLLBACK;
