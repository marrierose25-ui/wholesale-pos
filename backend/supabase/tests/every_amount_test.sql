-- The same numbers as frontend/test/core/every_amount_test.dart: every
-- thousandth from 0.001 to 20 of a unit, in the server's own functions.
\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE
  t uuid := gen_random_uuid();
  v_wrong text;
BEGIN
  SELECT string_agg(concat_ws(' of ', q, size), ', ') INTO v_wrong FROM (
    SELECT q, size FROM generate_series(1, 20000) q, unnest(ARRAY[1000, 333, 1500,
      2000, 6000, 7000, 12000, 24000, 25000, 48000, 50000, 84000, 100000, 144000,
      999999]) size
    WHERE public.pos_billed_to_smallest(q, size)
        IS DISTINCT FROM round(q::numeric * size / 1000)
      OR public.pos_rescale_milliunits(q, 1000, size)
        IS DISTINCT FROM round(q::numeric * size / 1000) LIMIT 5) w;
  IF v_wrong IS NOT NULL THEN RAISE EXCEPTION 'Wrong amount: %', v_wrong; END IF;

  SELECT string_agg(concat_ws(' at ', q, price), ', ') INTO v_wrong FROM (
    SELECT q, price FROM generate_series(1, 20000) q, unnest(ARRAY[0, 1, 99, 100, 333,
      12345, 100000, 7654321, 99999999]::bigint[]) price
    WHERE public.pos_salesman_amount(q, price)
      IS DISTINCT FROM round(q::numeric * price / 1000) LIMIT 5) w;
  IF v_wrong IS NOT NULL THEN RAISE EXCEPTION 'Wrong price: %', v_wrong; END IF;

  -- The warehouse list the server writes itself, for a carton of 12.
  INSERT INTO public.customers (id, name) VALUES (t, 'Amounts');
  INSERT INTO public.pos_users (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('ea-owner', t, 'owner', 'OWNER', '', '', true, '[]');
  INSERT INTO public.shifts (id, customer_id, cashier_id, opening_cash_minor_units, status, opened_at)
    VALUES ('ea-shift', t, 'ea-owner', 0, 'OPEN', now());
  INSERT INTO public.pos_products (id, customer_id, name, code, unit, pack_units_json,
      selling_price_minor_units, is_active, created_at, updated_at)
    VALUES ('ea-product', t, 'Soap', 'ea', 'Carton',
      '[{"unit":"Piece","factor_milliunits":12000}]', 5000, 1, now(), now());
  INSERT INTO public.sales (id, customer_id, receipt_number, cashier_id, device_id, shift_id,
      subtotal_minor_units, discount_minor_units, total_minor_units, amount_paid_minor_units, change_minor_units,
      payment_method, status, created_at)
    VALUES ('ea-sale', t, 'EA-1', 'ea-owner', 'ea-device', 'ea-shift', 0, 0, 0, 0, 0, 'CASH', 'COMPLETED', now());
  INSERT INTO public.sale_items (id, customer_id, sale_id, product_id, product_name_snapshot,
      unit_price_snapshot_minor_units, quantity_text, billing_quantity_milliunits,
      unit_factor_milliunits, line_total_minor_units)
    SELECT 'ea-' || q, t, 'ea-sale', 'ea-product', 'Soap', 5000,
      q / 1000.0 || ' Carton', q, 12000, 0 FROM generate_series(1, 5000) q;
  SELECT string_agg(concat_ws(' ', q, a.qty, a.unit, a.qty_scale), ', ') INTO v_wrong
    FROM generate_series(1, 5000) q,
      LATERAL public.pos_warehouse_ask(t, 'ea-' || q, q * 12) a
    WHERE a.qty::bigint * (1000 / a.qty_scale)
      * CASE a.unit WHEN 'Carton' THEN 12 ELSE 1 END <> q * 12;
  IF v_wrong IS NOT NULL THEN RAISE EXCEPTION 'Wrong warehouse amount: %', v_wrong; END IF;
  RAISE NOTICE 'PASS every amount from 0.001 to 20';
END $$;
ROLLBACK;
