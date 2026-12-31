\set ON_ERROR_STOP on
-- Offline work: a sale or cash movement that happened is kept and noted, other
-- changes without the right are refused.
BEGIN;

CREATE FUNCTION pg_temp.stage(t uuid, p_type text, p_id text, p_payload jsonb, p_grant text)
RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.sync_mirror (customer_id, entity_type, entity_id, operation, device_id,
    payload, actor_grant_hash, apply_status)
  VALUES (t, p_type, p_id, 'UPSERT', 'fp', p_payload, public.pos_actor_grant_hash(p_grant), 'PENDING')
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE
    SET payload = EXCLUDED.payload, apply_status = 'PENDING', apply_error = NULL
$$;

CREATE FUNCTION pg_temp.check_true(label text, ok boolean) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF ok IS NOT TRUE THEN RAISE EXCEPTION 'FAIL %', label; END IF; END $$;

DO $$
DECLARE
  t uuid := gen_random_uuid();
  g text;
  sale jsonb;
  status text;
BEGIN
  INSERT INTO public.customers (id, name) VALUES (t, 'Sync rights');
  INSERT INTO public.licenses (activation_code, customer_id, seat_limit) VALUES ('SR-CODE', t, 1);
  INSERT INTO public.device_registrations (activation_code, device_fingerprint, device_name)
  VALUES ('SR-CODE', 'fp', 'till');
  INSERT INTO public.pos_users (id, customer_id, username, role, pw_salt, pw_hash, permissions) VALUES
    ('o', t, 'owner', 'OWNER', 's', 'h', '[]'),
    ('d', t, 'Dawit', 'CASHIER', 's', 'h', '["pos","register","price_change:no","cash_out:no",
      "customers:no","customer_save:no","sale_lower:no","rights:2"]');
  INSERT INTO public.pos_products (id, customer_id, name, code, category, unit,
    selling_price_minor_units, is_active, created_at, updated_at, received_at)
  VALUES ('sugar', t, 'Sugar', 'S', 'c', 'Piece', 120000, 1, now(), now(), now());
  INSERT INTO public.shifts (id, customer_id, cashier_id, status, opening_cash_minor_units, device_id, opened_at)
  VALUES ('sh', t, 'o', 'OPEN', 0, 'fp', now());
  g := public.pos_issue_actor_grant(t, 'd', 'fp', 3600)->>'grant';

  sale := jsonb_build_object(
    'sale', jsonb_build_object('id', 's1', 'receipt_number', '00123', 'device_id', 'fp',
      'payment_method', 'CASH', 'amount_paid_minor_units', 110000, 'created_at', now()),
    'items', jsonb_build_array(jsonb_build_object('id', 's1-l', 'product_id', 'sugar',
      'product_name_snapshot', 'Sugar', 'quantity_text', '1', 'unit_price_snapshot_minor_units', 110000,
      'line_total_minor_units', 110000)),
    'payments', jsonb_build_array(jsonb_build_object('id', 's1-p', 'method', 'CASH',
      'amount_minor_units', 110000)));
  FOR i IN 1..2 LOOP
    PERFORM pg_temp.stage(t, 'sale', 's1', sale, g);
    PERFORM pg_temp.stage(t, 'cash_movement', 'm1', jsonb_build_object('cash_movement', jsonb_build_object(
      'id', 'm1', 'type', 'WITHDRAWAL', 'amount_minor_units', 50000, 'reason', 'x', 'created_at', now())), g);
    PERFORM pg_temp.stage(t, 'pos_customer', 'c1', jsonb_build_object('customer', jsonb_build_object(
      'id', 'c1', 'name', 'Hana', 'created_at', '2026-12-30T08:00:00Z', 'updated_at', '2026-12-30T08:00:00Z')), g);
    PERFORM public.pos_sync_apply(t, 200, 'fp');
  END LOOP;
  PERFORM pg_temp.check_true('all applied: ' || COALESCE((SELECT string_agg(entity_id || ' ' || apply_status || ' ' || COALESCE(apply_error, ''), '; ')
    FROM public.sync_mirror WHERE customer_id = t), ''), NOT EXISTS (SELECT 1 FROM public.sync_mirror
    WHERE customer_id = t AND apply_status <> 'APPLIED'));
  PERFORM pg_temp.check_true('one sale', (SELECT count(*) = 1 FROM public.sales WHERE customer_id = t));
  PERFORM pg_temp.check_true('price row', (SELECT count(*) = 1 FROM public.pos_audit_logs
    WHERE customer_id = t AND action = 'SALE_WITHOUT_RIGHT'
      AND details = 'Dawit sold Sugar below the price: 1,100.00 instead of 1,200.00 Br (receipt 00123)'));
  PERFORM pg_temp.check_true('cash row', (SELECT count(*) = 1 FROM public.pos_audit_logs
    WHERE customer_id = t AND action = 'CASH_WITHOUT_RIGHT' AND details = 'Dawit took cash out: 500.00 Br'));

  -- Changing that customer and making the sale smaller are refused.
  PERFORM pg_temp.stage(t, 'pos_customer', 'c1', jsonb_build_object('customer', jsonb_build_object(
    'id', 'c1', 'name', 'Other', 'created_at', '2026-12-30T08:00:00Z', 'updated_at', now())), g);
  PERFORM pg_temp.stage(t, 'sale_edit', 'e1', jsonb_build_object('revision_id', 'e1', 'sale_id', 's1',
    'after_json', jsonb_build_object('lines', jsonb_build_array(jsonb_build_object('product_id', 'sugar',
      'billing_quantity_milliunits', 500, 'unit_price_snapshot_minor_units', 110000)),
      'payments', jsonb_build_array(jsonb_build_object('method', 'CASH', 'amount_minor_units', 55000)))), g);
  PERFORM public.pos_sync_apply(t, 200, 'fp');
  PERFORM pg_temp.check_true('customer refused', (SELECT apply_status = 'REJECTED'
    AND apply_error LIKE '%You may not do this: Add and edit customers.%' FROM public.sync_mirror
    WHERE customer_id = t AND entity_id = 'c1'));
  PERFORM pg_temp.check_true('edit refused: ' || (SELECT apply_status || ' ' || COALESCE(apply_error, '')
    FROM public.sync_mirror WHERE customer_id = t AND entity_id = 'e1'), (SELECT apply_status = 'REJECTED'
    AND apply_error LIKE '%You may not do this: Make a finished sale smaller.%' FROM public.sync_mirror
    WHERE customer_id = t AND entity_id = 'e1'));
  PERFORM pg_temp.check_true('sale unchanged', (SELECT total_minor_units = 110000 FROM public.sales WHERE customer_id = t)
    AND (SELECT name = 'Hana' FROM public.pos_customers WHERE customer_id = t AND id = 'c1'));
END $$;

ROLLBACK;
