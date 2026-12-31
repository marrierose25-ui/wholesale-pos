\set ON_ERROR_STOP on
-- Requests that wait for a yes: asking changes nothing, one open request for
-- each thing, and no yes for one's own or for a thing that changed.
BEGIN;

CREATE FUNCTION pg_temp.check_true(label text, ok boolean) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF ok IS NOT TRUE THEN RAISE EXCEPTION 'FAIL %', label; END IF; END $$;

CREATE FUNCTION pg_temp.refused(sql text, message text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE sql;
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM <> message THEN RAISE EXCEPTION 'FAIL % got %', message, SQLERRM; END IF;
    RETURN;
  END;
  RAISE EXCEPTION 'FAIL not refused: %', message;
END $$;

DO $$
DECLARE
  t uuid := gen_random_uuid();
  g text;
  ask jsonb;
  stock jsonb;
  taken jsonb;
BEGIN
  INSERT INTO public.customers (id, name) VALUES (t, 'Ask');
  INSERT INTO public.licenses (activation_code, customer_id, seat_limit) VALUES ('AK-CODE', t, 1);
  INSERT INTO public.device_registrations (activation_code, device_fingerprint, device_name)
  VALUES ('AK-CODE', 'fp', 'till');
  INSERT INTO public.pos_users (id, customer_id, username, role, pw_salt, pw_hash, permissions) VALUES
    ('o', t, 'owner', 'OWNER', 's', 'h', '[]'),
    ('d', t, 'Dawit', 'CASHIER', 's', 'h', '["pos","history","inventory","sale_lower:ask","stock_lower:ask","rights:2"]'),
    ('h', t, 'Hana', 'CASHIER', 's', 'h', '["pos","history","inventory","approve_requests:yes","sale_lower:yes","stock_lower:yes","rights:2"]'),
    ('n', t, 'Nahom', 'CASHIER', 's', 'h', '["pos","sale_lower:no","rights:2"]');
  INSERT INTO public.pos_products (id, customer_id, name, code, category, unit, pack_units_json,
    selling_price_minor_units, is_active, created_at, updated_at, received_at)
  VALUES ('sugar', t, 'Sugar', 'S', 'c', 'Carton', '', 120000, 1, now(), now(), now());
  INSERT INTO public.stores (id, customer_id, name, code, created_at, updated_at, received_at)
  VALUES ('st', t, 'Main store', 'M', now(), now(), now());
  INSERT INTO public.store_inventory (id, customer_id, store_id, product_id, on_hand_milliunits,
    reorder_milliunits, created_at, updated_at, received_at)
  VALUES ('si', t, 'st', 'sugar', 10000, 0, now(), now(), now());
  INSERT INTO public.shifts (id, customer_id, cashier_id, status, opening_cash_minor_units, device_id, opened_at)
  VALUES ('sh', t, 'o', 'OPEN', 0, 'fp', now());
  g := public.pos_issue_actor_grant(t, 'o', 'fp', 3600)->>'grant';
  INSERT INTO public.sync_mirror (customer_id, entity_type, entity_id, operation, device_id, payload,
    actor_grant_hash, apply_status)
  VALUES (t, 'sale', 's1', 'UPSERT', 'fp', jsonb_build_object(
    'sale', jsonb_build_object('id', 's1', 'receipt_number', '00123', 'device_id', 'fp',
      'payment_method', 'CASH', 'amount_paid_minor_units', 1200000, 'created_at', now()),
    'items', jsonb_build_array(jsonb_build_object('id', 's1-l', 'product_id', 'sugar',
      'product_name_snapshot', 'Sugar', 'quantity_text', '10', 'billing_quantity_milliunits', 10000, 'unit_price_snapshot_minor_units', 120000,
      'line_total_minor_units', 1200000)),
    'payments', jsonb_build_array(jsonb_build_object('id', 's1-p', 'method', 'CASH',
      'amount_minor_units', 1200000))), public.pos_actor_grant_hash(g), 'PENDING');
  PERFORM public.pos_sync_apply(t, 200, 'fp');

  ask := '{"id":"r1","action":"sale_lower","target_id":"s1","wanted":{"sale_id":"s1","lines":[
    {"product_id":"sugar","unit_index":0,"quantity_milliunits":8000,"unit_price_minor_units":120000}]}}';
  PERFORM public.pos_ask_add(t, 'd', ask);
  PERFORM public.pos_ask_add(t, 'd', ask);
  PERFORM pg_temp.check_true('line: ' || (SELECT line FROM public.action_requests WHERE customer_id = t),
    (SELECT line = 'Sale 00123: 10 to 8 Carton of Sugar, 2,400.00 Br less' AND status = 'PENDING'
     FROM public.action_requests WHERE customer_id = t));
  PERFORM pg_temp.check_true('sale same', (SELECT total_minor_units = 1200000 AND edit_count = 0
    FROM public.sales WHERE customer_id = t AND id = 's1'));
  PERFORM pg_temp.refused(format('SELECT public.pos_ask_add(%L, ''d'', %L)', t, ask || '{"id":"r2"}'),
    'There is a request for this already. Wait for the answer or take it back.');
  PERFORM pg_temp.refused(format('SELECT public.pos_ask_add(%L, ''n'', %L)', t, ask || '{"id":"r3"}'),
    'You may not ask for this.');
  PERFORM pg_temp.refused(format('SELECT public.pos_ask_take(%L, ''d'', ''r1'')', t),
    'You may not answer this request.');

  taken := public.pos_ask_take(t, 'h', 'r1');
  PERFORM pg_temp.check_true('taken', taken->>'action' = 'sale_lower' AND taken->>'asked_by' = 'd');
  PERFORM pg_temp.refused(format('SELECT public.pos_ask_take(%L, ''o'', ''r1'')', t),
    'This request was answered already.');
  UPDATE public.action_requests SET updated_at = now() - interval '4 minutes' WHERE customer_id = t;
  PERFORM public.pos_ask_take(t, 'o', 'r1');
  PERFORM public.pos_ask_finish(t, 'o', 'r1', false, 'Not enough in the Register.');
  PERFORM pg_temp.check_true('back to pending', (SELECT status = 'PENDING' AND note = 'Not enough in the Register.'
    FROM public.action_requests WHERE customer_id = t AND id = 'r1'));
  UPDATE public.sales SET edit_count = 1 WHERE customer_id = t AND id = 's1';
  PERFORM pg_temp.refused(format('SELECT public.pos_ask_take(%L, ''h'', ''r1'')', t),
    'This changed after the request. Ask for a new one.');
  PERFORM public.pos_ask_take_back(t, 'h', 'r1');
  PERFORM pg_temp.check_true('only the asker takes back',
    (SELECT status = 'PENDING' FROM public.action_requests WHERE customer_id = t AND id = 'r1'));
  PERFORM public.pos_ask_refuse(t, 'h', 'r1', 'No');
  PERFORM public.pos_ask_add(t, 'd', ask || '{"id":"r4"}');
  PERFORM public.pos_ask_take_back(t, 'd', 'r4');

  stock := '{"id":"k1","action":"stock_lower","target_id":"sugar","wanted":{"store_id":"st",
    "product_id":"sugar","delta_milliunits":-3000,"reason":"broken"}}';
  -- Offline: sent twice, one request. A second one comes back refused.
  PERFORM public.pos_ask_sync(t, 'd', stock);
  PERFORM public.pos_ask_sync(t, 'd', stock);
  PERFORM public.pos_ask_sync(t, 'd', stock || '{"id":"k2","target_type":"product"}');
  PERFORM pg_temp.check_true('stock line', (SELECT line =
    'Main store: 3 Carton of Sugar less, 10 to 7. Reason: broken' FROM public.action_requests
    WHERE customer_id = t AND id = 'k1'));
  PERFORM pg_temp.check_true('second refused', (SELECT status = 'REJECTED' AND note LIKE 'There is a request%'
    FROM public.action_requests WHERE customer_id = t AND id = 'k2'));
  -- Own request: not even with a yes for it; the main owner may.
  UPDATE public.pos_users SET permissions = '["pos","history","inventory","approve_requests:yes","stock_lower:yes","rights:2"]'
  WHERE customer_id = t AND id = 'd';
  PERFORM pg_temp.refused(format('SELECT public.pos_ask_take(%L, ''d'', ''k1'')', t),
    'Someone else has to say yes to your own request.');
  PERFORM public.pos_ask_take(t, 'h', 'k1');
  PERFORM public.pos_ask_finish(t, 'h', 'k1', true, NULL);
  PERFORM pg_temp.check_true('audit', (SELECT count(*) = 1 FROM public.pos_audit_logs WHERE customer_id = t
    AND action = 'REQUEST_APPROVED' AND details LIKE '%broken (asked by Dawit)'));

  PERFORM pg_temp.check_true('pickup line', public.pos_ask_describe(t, 'pickup_refund', 's1',
    '{"sale_id":"s1","refund_method":"BANK","lines":[{"sale_item_id":"s1-l","quantity_milliunits":3000}]}')->>'line'
    = 'Sale 00123: refund 3 Carton of Sugar that wait, 3,600.00 Br by bank');
  -- The line says everything a yes would change, and only about its own sale.
  INSERT INTO public.pos_products (id, customer_id, name, code, category, unit, pack_units_json,
    selling_price_minor_units, is_active, created_at, updated_at, received_at)
  VALUES ('rice', t, 'Rice', 'R', 'c', 'Bag', '', 5000, 1, now(), now(), now());
  PERFORM pg_temp.check_true('mixed line', public.pos_ask_describe(t, 'sale_lower', 's1',
    '{"sale_id":"s1","kind":"ITEMS","lines":[
      {"product_id":"sugar","unit_index":0,"quantity_milliunits":8000,"unit_price_minor_units":110000},
      {"product_id":"rice","unit_index":0,"quantity_milliunits":2000,"unit_price_minor_units":5000}],
      "payments":{"cash":500000,"bank":390000,"loan":0}}')->>'line'
    = 'Sale 00123: 0 to 2 Bag of Rice at 50.00 Br, 10 to 8 Carton of Sugar at 1,100.00 Br instead of 1,200.00, '
      || '3,100.00 Br less. Paid then: 3,900.00 by bank, 5,000.00 cash');
  PERFORM pg_temp.check_true('price only', public.pos_ask_describe(t, 'sale_lower', 's1',
    '{"sale_id":"s1","lines":[{"product_id":"sugar","unit_index":0,"quantity_milliunits":10000,"unit_price_minor_units":110000}],
      "payments":{"cash":1100000}}')->>'line'
    = 'Sale 00123: Sugar at 1,100.00 Br instead of 1,200.00, 1,000.00 Br less');
  PERFORM pg_temp.refused(format('SELECT public.pos_ask_describe(%L, ''sale_lower'', ''s1'', %L)', t,
    '{"sale_id":"other","lines":[{"product_id":"sugar","quantity_milliunits":8000,"unit_price_minor_units":120000}]}'),
    'This sale is not there any more.');
  PERFORM pg_temp.refused(format('SELECT public.pos_ask_describe(%L, ''pickup_refund'', ''s1'', %L)', t,
    '{"sale_id":"other","lines":[{"sale_item_id":"s1-l","quantity_milliunits":3000}]}'),
    'This sale is not there any more.');
  PERFORM pg_temp.refused(format('SELECT public.pos_ask_describe(%L, ''sale_lower'', ''s1'', %L)', t,
    '{"sale_id":"s1","lines":[{"product_id":"sugar","quantity_milliunits":9000,"billing_quantity_milliunits":1000,"unit_price_minor_units":120000}]}'),
    'This cannot be asked for.');
  PERFORM pg_temp.refused(format('SELECT public.pos_ask_describe(%L, ''sale_return'', ''s1'', %L)', t,
    '{"sale_id":"s1","kind":"RETURN","lines":[{"product_id":"sugar","quantity_milliunits":8000,"unit_price_minor_units":120000},
      {"product_id":"rice","quantity_milliunits":1000,"unit_price_minor_units":5000}]}'),
    'A return only takes goods back.');
  -- A yes that stopped half way: after 3 minutes it can be taken back or refused.
  PERFORM public.pos_ask_add(t, 'd', stock || '{"id":"half"}');
  UPDATE public.action_requests SET status = 'APPROVING' WHERE customer_id = t AND id = 'half';
  UPDATE public.pos_users SET permissions = '["inventory","approve_requests:yes","stock_lower:yes","rights:2"]'
  WHERE customer_id = t AND id = 'h';
  PERFORM pg_temp.refused(format('SELECT public.pos_ask_refuse(%L, ''h'', ''half'', ''No'')', t),
    'This request was answered already.');
  PERFORM public.pos_ask_take_back(t, 'd', 'half');
  PERFORM pg_temp.check_true('still being answered', (SELECT status = 'APPROVING' FROM public.action_requests
    WHERE customer_id = t AND id = 'half'));
  UPDATE public.action_requests SET updated_at = now() - interval '4 minutes' WHERE customer_id = t AND id = 'half';
  PERFORM public.pos_ask_refuse(t, 'h', 'half', 'No');
  PERFORM pg_temp.check_true('refused', (SELECT status = 'REJECTED' FROM public.action_requests
    WHERE customer_id = t AND id = 'half'));
  INSERT INTO public.direct_purchases (id, customer_id, store_id, payment_method, status, purchased_by,
    purchased_at, created_at, edit_count)
  VALUES ('p1', t, 'st', 'CASH', 'POSTED', 'o', '2026-12-30T09:00:00Z', now(), 0);
  INSERT INTO public.direct_purchase_lines (customer_id, id, purchase_id, line_no, product_id, product_name,
    unit, quantity_milliunits, unit_cost_minor_units)
  VALUES (t, 'p1-l', 'p1', 1, 'sugar', 'Sugar', 'Carton', 10000, 100000);
  PERFORM pg_temp.check_true('purchase line', public.pos_ask_describe(t, 'purchase_lower', 'p1',
    '{"purchase_id":"p1","store_id":"st","lines":[{"product_id":"sugar","quantity_milliunits":8000,"unit_cost_minor_units":100000}]}')->>'line'
    = 'Purchase of 30 Dec: 10 to 8 Carton of Sugar');
  PERFORM pg_temp.check_true('purchase mixed line', public.pos_ask_describe(t, 'purchase_lower', 'p1',
    '{"purchase_id":"p1","lines":[{"product_id":"sugar","quantity_milliunits":8000,"unit_cost_minor_units":90000},
      {"product_id":"rice","quantity_milliunits":1000,"unit_cost_minor_units":100}]}')->>'line'
    = 'Purchase of 30 Dec: 0 to 1 Bag of Rice, 10 to 8 Carton of Sugar at another price');

  -- Changed meanwhile, for the things the other three actions look at.
  UPDATE public.pos_users SET permissions = '["pos","history","inventory","pickups","purchased","sale_return:ask","pickup_refund:ask","stock_lower:ask","purchase_lower:ask","rights:2"]'
  WHERE customer_id = t AND id = 'd';
  PERFORM public.pos_ask_add(t, 'd', '{"id":"c1","action":"sale_return","target_id":"s1","wanted":{"sale_id":"s1",
    "kind":"RETURN","lines":[{"product_id":"sugar","unit_index":0,"quantity_milliunits":8000,"unit_price_minor_units":120000}]}}');
  UPDATE public.sales SET edit_count = 2 WHERE customer_id = t AND id = 's1';
  PERFORM pg_temp.refused(format('SELECT public.pos_ask_take(%L, ''o'', ''c1'')', t),
    'This changed after the request. Ask for a new one.');
  PERFORM public.pos_ask_add(t, 'd', '{"id":"c2","action":"purchase_lower","target_id":"p1","wanted":{"purchase_id":"p1",
    "lines":[{"product_id":"sugar","unit":"Carton","quantity_milliunits":8000}]}}');
  UPDATE public.direct_purchases SET edit_count = 1 WHERE customer_id = t AND id = 'p1';
  PERFORM pg_temp.refused(format('SELECT public.pos_ask_take(%L, ''o'', ''c2'')', t),
    'This changed after the request. Ask for a new one.');
  PERFORM public.pos_ask_add(t, 'd', stock || '{"id":"c3"}');
  UPDATE public.pos_products SET pack_units_json = '[{"name":"Dozen","factor_milliunits":12000}]'
  WHERE customer_id = t AND id = 'sugar';
  PERFORM pg_temp.refused(format('SELECT public.pos_ask_take(%L, ''o'', ''c3'')', t),
    'This changed after the request. Ask for a new one.');
  PERFORM pg_temp.check_true('still waiting', (SELECT count(*) = 3 FROM public.action_requests
    WHERE customer_id = t AND id IN ('c1','c2','c3') AND status = 'PENDING'));
END $$;
ROLLBACK;
