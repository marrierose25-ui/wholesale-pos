\set ON_ERROR_STOP on
-- Price: a faktur price changes only with the right; a piece sold at its own
-- piece price is not "below the price" of its carton.
BEGIN;
CREATE FUNCTION pg_temp.check_true(label text, ok boolean) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF ok IS NOT TRUE THEN RAISE EXCEPTION 'FAIL %', label; END IF; END $$;

DO $$
DECLARE
  t uuid := gen_random_uuid();
  g text;
  r text;
  order_json jsonb;
  k text;
BEGIN
  INSERT INTO public.customers (id, name) VALUES (t, 'Price');
  INSERT INTO public.licenses (activation_code, customer_id, seat_limit) VALUES ('PR-CODE', t, 1);
  INSERT INTO public.device_registrations (activation_code, device_fingerprint, device_name)
  VALUES ('PR-CODE', 'fp', 'till');
  INSERT INTO public.pos_users (id, customer_id, username, role, pw_salt, pw_hash, permissions) VALUES
    ('o', t, 'owner', 'OWNER', 's', 'h', '[]'),
    ('d', t, 'Dawit', 'CASHIER', 's', 'h', '["pos","register","bulk_orders","price_change:no","rights:2"]');
  INSERT INTO public.stores (id, customer_id, name, code, created_at, updated_at, received_at)
  VALUES ('pr-st', t, 'Store', 'S', now(), now(), now());
  INSERT INTO public.pos_products (id, customer_id, name, code, category, unit,
    selling_price_minor_units, pack_units_json, is_active, created_at, updated_at, received_at)
  VALUES ('pr-soap', t, 'Soap', 'P', 'c', 'Carton', 100000,
    '[{"unit":"Piece","factor_milliunits":12000,"price_minor_units":10000}]', 1, now(), now(), now());
  INSERT INTO public.store_inventory (id, customer_id, store_id, product_id, on_hand_milliunits,
    reorder_milliunits, created_at, updated_at, received_at)
  VALUES ('pr-si', t, 'pr-st', 'pr-soap', 1000000, 0, now(), now(), now());
  INSERT INTO public.pos_customers (id, customer_id, name, created_at, updated_at)
  VALUES ('pr-c', t, 'Hana', now(), now());
  INSERT INTO public.bulk_customers (id, customer_id, pos_customer_id, added_by, created_at, updated_at)
  VALUES ('pr-bc', t, 'pr-c', 'o', now(), now());
  INSERT INTO public.shifts (id, customer_id, cashier_id, status, opening_cash_minor_units, device_id, opened_at)
  VALUES ('pr-sh', t, 'o', 'OPEN', 0, 'fp', now());
  g := public.pos_issue_actor_grant(t, 'd', 'fp', 3600)->>'grant';

  -- A piece at the piece price is not below the price; a cheaper piece is.
  FOR k, r IN VALUES ('10000', 'ok'), ('8000', 'low') LOOP
    INSERT INTO public.sync_mirror (customer_id, entity_type, entity_id, operation, device_id,
      payload, actor_grant_hash, apply_status)
    VALUES (t, 'sale', 'pr-' || r, 'UPSERT', 'fp', jsonb_build_object(
      'sale', jsonb_build_object('id', 'pr-' || r, 'receipt_number', r, 'device_id', 'fp',
        'payment_method', 'CASH', 'amount_paid_minor_units', k::bigint, 'created_at', now()),
      'items', jsonb_build_array(jsonb_build_object('id', 'pr-' || r || '-l', 'product_id', 'pr-soap',
        'product_name_snapshot', 'Soap', 'quantity_text', '1', 'unit_factor_milliunits', 1000,
        'billing_quantity_milliunits', 1000, 'unit_price_snapshot_minor_units', k::bigint,
        'line_total_minor_units', k::bigint)),
      'payments', jsonb_build_array(jsonb_build_object('id', 'pr-' || r || '-p', 'method', 'CASH',
        'amount_minor_units', k::bigint))), public.pos_actor_grant_hash(g), 'PENDING');
    PERFORM public.pos_sync_apply(t, 200, 'fp');
  END LOOP;
  PERFORM pg_temp.check_true('both sales: ' || (SELECT string_agg(entity_id || ' ' || apply_status || ' ' || COALESCE(apply_error, ''), '; ')
    FROM public.sync_mirror WHERE customer_id = t), (SELECT count(*) = 2 FROM public.sales WHERE customer_id = t));
  PERFORM pg_temp.check_true('one note, for the cheap piece: ' || COALESCE((SELECT string_agg(details, '; ')
    FROM public.pos_audit_logs WHERE customer_id = t AND action = 'SALE_WITHOUT_RIGHT'), 'none'),
    (SELECT array_agg(details) = ARRAY['Dawit sold Soap below the price: 80.00 instead of 100.00 Br (receipt low)']
     FROM public.pos_audit_logs WHERE customer_id = t AND action = 'SALE_WITHOUT_RIGHT'));

  -- Faktur: the price a person types is kept only with faktur_price.
  order_json := jsonb_build_object('bulk_order', jsonb_build_object('id', 'pr-bo', 'customer_id', 'pr-c',
      'store_id', 'pr-st', 'status', 'OPEN'),
    'lines', jsonb_build_array(jsonb_build_object('id', 'pr-bl', 'product_id', 'pr-soap', 'unit_label', 'Carton',
      'unit_factor_milliunits', 12000, 'quantity_milliunits', 1000, 'list_price_minor_units', 100000,
      'unit_price_minor_units', 1, 'workers_price_minor_units', 0)));
  UPDATE public.pos_users SET permissions = '["bulk_orders","rights:2"]' WHERE customer_id = t AND id = 'd';
  PERFORM public.pos_bulk_order_save_core(t, 'd', order_json, false);
  PERFORM pg_temp.check_true('normal price at create', (SELECT unit_price_minor_units = 100000
    FROM public.bulk_order_lines WHERE customer_id = t AND id = 'pr-bl'));
  order_json := jsonb_set(order_json, '{lines,0,unit_price_minor_units}', '90000');
  PERFORM public.pos_bulk_order_save_core(t, 'd', order_json, false);
  PERFORM pg_temp.check_true('typed price dropped without the right', (SELECT unit_price_minor_units = 100000
    FROM public.bulk_order_lines WHERE customer_id = t AND id = 'pr-bl'));
  UPDATE public.pos_users SET permissions = '["bulk_orders","faktur_price:yes","rights:2"]'
    WHERE customer_id = t AND id = 'd';
  PERFORM public.pos_bulk_order_save_core(t, 'd', order_json, false);
  PERFORM pg_temp.check_true('typed price kept with the right', (SELECT unit_price_minor_units = 90000
    FROM public.bulk_order_lines WHERE customer_id = t AND id = 'pr-bl'));
END $$;
ROLLBACK;
