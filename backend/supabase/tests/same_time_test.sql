-- Two people at once, or one press sent twice: what each did is kept.
\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE
  t uuid := gen_random_uuid();
  hash text[];
  line text := '11111111111111111111111111111111';
  faktur jsonb;
  n int;
BEGIN
  INSERT INTO public.customers(id, name) VALUES (t, 'Same time');
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('own', t, 'own', 'OWNER', '', '', true, '[]');
  INSERT INTO public.shifts
    (id, customer_id, cashier_id, status, opening_cash_minor_units, device_id, opened_at)
    VALUES ('sh', t, 'own', 'OPEN', 0, 'd1', now());
  INSERT INTO public.stores(id, customer_id, name, pos_direct_deduction, created_at, updated_at)
    VALUES ('st', t, 'Store', true, now(), now());
  INSERT INTO public.licenses (activation_code, customer_id, seat_limit)
    VALUES ('SAME-TIME', t, 2);
  INSERT INTO public.device_registrations (activation_code, device_fingerprint, device_name)
    VALUES ('SAME-TIME', 'd1', 'one'), ('SAME-TIME', 'd2', 'two');
  SELECT array_agg(public.pos_actor_grant_hash(
      public.pos_issue_actor_grant(t, 'own', d, 3600)->>'grant') ORDER BY d)
    INTO hash FROM unnest(ARRAY['d1', 'd2']) d;

  CREATE FUNCTION pg_temp.push(c uuid, h text, dev text, ty text, i text, p jsonb)
  RETURNS text LANGUAGE plpgsql AS $f$
  BEGIN
    INSERT INTO public.sync_mirror(customer_id, entity_type, entity_id, operation,
      device_id, payload, actor_grant_hash, apply_status)
    VALUES (c, ty, i, 'UPSERT', dev,
      p || '{"actor":{"id":"own"},"actor_id":"own"}', h, 'PENDING')
    ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
      payload = EXCLUDED.payload, device_id = EXCLUDED.device_id,
      actor_grant_hash = EXCLUDED.actor_grant_hash, apply_status = 'PENDING';
    PERFORM public.pos_sync_apply(c, 500, dev);
    RETURN (SELECT apply_status || COALESCE(' ' || apply_error, '') FROM public.sync_mirror
      WHERE customer_id = c AND entity_type = ty AND entity_id = i);
  END $f$;

  -- A new item from the browser keeps its workers price.
  PERFORM public.pos_create_inventory_product(t, 'own',
    '{"id":"rice","name":"Rice","unit":"Kg","selling_price_minor_units":10000,"workers_price_minor_units":250}',
    'st', 100000, 0);
  PERFORM public.pos_create_inventory_product_multi(t, 'own',
    '{"id":"oil","name":"Oil","unit":"Kg","selling_price_minor_units":10000,"workers_price_minor_units":300}',
    '[{"store_id":"st","on_hand_milliunits":1000,"reorder_milliunits":0}]');
  ASSERT (SELECT array_agg(workers_price_minor_units ORDER BY id) FROM public.pos_products
    WHERE customer_id = t) = ARRAY[300, 250]::bigint[], 'workers price of a new item';

  -- Two phones add the same item and barcode: both land, with what hangs on them.
  ASSERT pg_temp.push(t, hash[1], 'd1', 'product', 'A',
    '{"product":{"name":"Sugar","code":"77","unit":"Kg","updated_at":"2027-01-01T01:00:00Z"}}') = 'APPLIED', 'A';
  ASSERT pg_temp.push(t, hash[2], 'd2', 'product', 'B',
    '{"product":{"name":" sugar","code":"77","unit":"Kg","updated_at":"2027-01-01T02:00:00Z"}}') = 'APPLIED', 'B';
  ASSERT (SELECT name || code FROM public.pos_products WHERE customer_id = t AND id = 'B')
    = 'sugar (2)B', 'the second one is told apart';
  -- It changed the price before it heard of the new name.
  ASSERT pg_temp.push(t, hash[2], 'd2', 'product', 'B',
    '{"product":{"name":"sugar","code":"B","unit":"Kg","selling_price_minor_units":900,"updated_at":"2027-01-01T03:00:00Z"}}') = 'APPLIED', 'B again';
  ASSERT (SELECT name = 'sugar (2)' AND selling_price_minor_units = 900
    FROM public.pos_products WHERE customer_id = t AND id = 'B'), 'the price is taken, the name stays';

  -- A plain list, given from two browsers that both saw 0.
  INSERT INTO public.picklists(id, customer_id, customer_name, created_by)
    VALUES ('L', t, 'x', 'own');
  INSERT INTO public.picklist_items(id, customer_id, picklist_id, product_name, requested_qty)
    VALUES ('I', t, 'L', 'Rice', 10);
  PERFORM public.pos_give_picklist_items(t, 'own', 'L', '[{"id":"I","taken_qty":3,"was":0,"qty_scale":1}]');
  PERFORM public.pos_give_picklist_items(t, 'own', 'L', '[{"id":"I","taken_qty":4,"was":0,"qty_scale":1}]');
  ASSERT (SELECT taken_qty FROM public.picklist_items WHERE customer_id = t AND id = 'I') = 7, '3 and 4 are 7';
  BEGIN
    PERFORM public.pos_give_picklist_items(t, 'own', 'L', '[{"id":"I","taken_qty":10,"was":0,"qty_scale":1}]');
    ASSERT false, 'more than the list has';
  EXCEPTION WHEN raise_exception THEN
    ASSERT SQLERRM LIKE 'More than%', SQLERRM;
  END;
  -- An old web app still sets the total.
  PERFORM public.pos_give_picklist_items(t, 'own', 'L', '[{"id":"I","taken_qty":5}]');
  ASSERT (SELECT taken_qty FROM public.picklist_items WHERE customer_id = t AND id = 'I') = 5, 'old web app';

  -- Then from two phones that both saw 5, one of them slow, one message twice.
  ASSERT pg_temp.push(t, hash[1], 'd1', 'picklist_item', 'I', jsonb_build_object(
    'picklist_item', jsonb_build_object('picklist_id', 'L', 'product_name', 'Rice',
      'requested_qty', 10, 'taken_qty', 7, 'undone_qty', 0, 'qty_scale', 1, 'updated_at', now() + interval '1 minute'),
    'give', '{"id":"g1","qty":2,"undone":0}'::jsonb)) = 'APPLIED', 'g1';
  FOR n IN 1..2 LOOP
    ASSERT pg_temp.push(t, hash[2], 'd2', 'picklist_item', 'I', jsonb_build_object(
      'picklist_item', jsonb_build_object('picklist_id', 'L', 'product_name', 'Rice',
        'requested_qty', 10000, 'taken_qty', 6500, 'undone_qty', 0, 'qty_scale', 1000, 'updated_at', now() - interval '1 day'),
      'give', '{"id":"g2","qty":1500,"undone":0}'::jsonb)) = 'APPLIED', 'g2';
    ASSERT (SELECT taken_qty * (1000 / qty_scale) FROM public.picklist_items
      WHERE customer_id = t AND id = 'I') = 8500, '5 and 2 and 1.5 are 8.5';
  END LOOP;
  -- One undoes 1 from a screen that saw less.
  ASSERT pg_temp.push(t, hash[1], 'd1', 'picklist_item', 'I', jsonb_build_object(
    'picklist_item', jsonb_build_object('picklist_id', 'L', 'product_name', 'Rice',
      'requested_qty', 10, 'taken_qty', 6, 'undone_qty', 1, 'qty_scale', 1, 'updated_at', now()),
    'give', '{"id":"g3","qty":-1,"undone":1}'::jsonb)) = 'APPLIED', 'g3';
  ASSERT (SELECT taken_qty = 7500 AND undone_qty = 1000 FROM public.picklist_items
    WHERE customer_id = t AND id = 'I'), 'undo takes off one';
  -- One who may not give sends what the list already says, and a give beside it.
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('see', t, 'see', 'CASHIER', '', '', true, '["warehouse","warehouse_fill:no","rights:2"]');
  faktur := '{"picklist_item":{"picklist_id":"L","product_name":"Rice","requested_qty":10000,"taken_qty":7500,"undone_qty":1000,"qty_scale":1000}}';
  FOR n IN 1..3 LOOP
    BEGIN
      PERFORM public.pos_sync_require(t, 'see', 'picklist_item', 'I', CASE n
        WHEN 1 THEN faktur || '{"give":{"id":"x","qty":1000,"undone":0}}'
        WHEN 2 THEN faktur || '{"give":{"id":"x","qty":1000,"undone":-1000}}'
        ELSE jsonb_set(faktur, '{picklist_item,pickup_milliunits}', '1') || '{"give":{"id":"x","qty":1000,"undone":0}}' END);
      ASSERT false, 'gave without the right to';
    EXCEPTION WHEN raise_exception OR insufficient_privilege THEN
      ASSERT SQLERRM LIKE 'You may not do this%', SQLERRM;
    END;
  END LOOP;
  PERFORM public.pos_sync_require(t, 'see', 'picklist_item', 'I', faktur || '{"give":{"id":"g2","qty":1500,"undone":0}}');
  PERFORM public.pos_sync_require(t, 'see', 'picklist_item', 'I', faktur || '{"give":{"id":"x","qty":-1000,"undone":1000}}');
  PERFORM public.pos_sync_require(t, 'own', 'picklist_item', 'I', faktur || '{"give":{"id":"x","qty":1000,"undone":0}}');

  -- ቀሪ እቃ: two phones that both saw nothing given hand over 3 and 4 of 10.
  PERFORM public.pos_create_sale(t, 'own', 'd1', 'sh', 'R1',
    jsonb_build_array(jsonb_build_object('id', 'sl', 'product_id', 'rice', 'stock_store_id', 'st',
      'product_name_snapshot', 'Rice', 'quantity_text', '10 Kg', 'billing_quantity_milliunits', 10000,
      'unit_factor_milliunits', 1000, 'unit_price_snapshot_minor_units', 10000,
      'line_discount_minor_units', 0, 'line_total_minor_units', 100000)),
    'CASH', 0::bigint, 100000::bigint, 'Abebe', 's1',
    '[{"id":"sp","method":"CASH","amount_minor_units":100000}]', NULL, true, NULL);
  INSERT INTO public.picklists(id, customer_id, customer_name, created_by, sale_id)
    VALUES ('LL', t, 'Abebe', 'own', 's1');
  INSERT INTO public.picklist_items(id, customer_id, picklist_id, product_name, requested_qty,
      sale_item_id, pickup_milliunits, pickup_store_id)
    VALUES ('LI', t, 'LL', 'Rice', 10, 'sl', 10000, 'st');
  FOR n IN 3..4 LOOP
    ASSERT pg_temp.push(t, hash[n - 2], 'd' || (n - 2), 'sale_pickup', 'k' || n,
      jsonb_build_object('sale_pickup', jsonb_build_object('sale_id', 's1', 'sale_item_id', 'sl',
        'kind', 'PICKUP', 'quantity_milliunits', n * 1000, 'created_at', now()))) = 'APPLIED', 'pickup';
    ASSERT pg_temp.push(t, hash[n - 2], 'd' || (n - 2), 'picklist_item', 'LI', jsonb_build_object(
      'picklist_item', jsonb_build_object('picklist_id', 'LL', 'product_name', 'Rice',
        'requested_qty', 10, 'taken_qty', n, 'undone_qty', 0, 'qty_scale', 1, 'sale_item_id', 'sl',
        'pickup_milliunits', 10000, 'pickup_store_id', 'st', 'updated_at', now() - interval '1 hour'),
      'give', jsonb_build_object('id', 'lg' || n, 'qty', n, 'undone', 0))) = 'APPLIED', 'later give';
  END LOOP;
  ASSERT (SELECT taken_qty FROM public.picklist_items WHERE customer_id = t AND id = 'LI') = 7
    AND public.pos_pickup_used(t, 'sl') = 7000, 'the list says what was handed over';

  -- The second phone, that heard only of its own 4, takes 2 off the sale.
  ASSERT pg_temp.push(t, hash[2], 'd2', 'sale_pickup', 'kc',
    jsonb_build_object('sale_pickup', jsonb_build_object('sale_id', 's1', 'sale_item_id', 'sl',
      'kind', 'CANCEL', 'quantity_milliunits', 2000, 'created_at', now()))) = 'APPLIED', 'take off';
  ASSERT pg_temp.push(t, hash[2], 'd2', 'picklist_item', 'LI', jsonb_build_object(
    'picklist_item', jsonb_build_object('picklist_id', 'LL', 'product_name', 'Rice',
      'requested_qty', 8, 'taken_qty', 4, 'undone_qty', 0, 'qty_scale', 1, 'sale_item_id', 'sl',
      'pickup_milliunits', 8000, 'pickup_store_id', 'st', 'updated_at', now() + interval '1 minute'))) = 'APPLIED', 'smaller list';
  ASSERT (SELECT (taken_qty * 1000 / qty_scale, requested_qty * 1000 / qty_scale, pickup_milliunits) = (7000, 8000, 8000)
    FROM public.picklist_items WHERE customer_id = t AND id = 'LI'), '7 of 8 are given';

  -- A faktur two browsers opened together.
  INSERT INTO public.pos_customers(id, customer_id, name) VALUES ('cu', t, 'Abebe');

  -- Deleted on one phone, changed later on another that did not know.
  ASSERT pg_temp.push(t, hash[1], 'd1', 'pos_customer', 'gone',
    '{"customer":{"name":"Gone","updated_at":"2027-01-01T01:00:00Z"}}') = 'APPLIED', 'new customer';
  ASSERT pg_temp.push(t, hash[1], 'd1', 'pos_customer', 'gone',
    '{"customer":{"name":"Gone","updated_at":"2027-01-01T02:00:00Z","deleted_at":"2027-01-01T02:00:00Z"}}') = 'APPLIED', 'deleted';
  ASSERT pg_temp.push(t, hash[2], 'd2', 'pos_customer', 'gone',
    '{"customer":{"name":"Gone","phone":"0911","updated_at":"2027-01-01T03:00:00Z"}}') = 'APPLIED', 'changed';
  ASSERT (SELECT deleted_at IS NOT NULL AND phone = '0911' FROM public.pos_customers
    WHERE customer_id = t AND id = 'gone'), 'stays deleted';
  INSERT INTO public.bulk_customers(id, customer_id, pos_customer_id, added_by, created_at, updated_at)
    VALUES ('bc', t, 'cu', 'own', now(), now());
  faktur := jsonb_build_object(
    'bulk_order', '{"id":"F","customer_id":"cu","store_id":"st","status":"OPEN","created_at":"2027-01-01T08:00:00Z","checked_at":"2027-01-01T08:00:00Z","checked_by":"own","updated_at":"2027-01-01T08:00:00.123456Z"}'::jsonb,
    'lines', jsonb_build_array(jsonb_build_object('id', line, 'order_id', 'F', 'line_no', 1,
      'product_id', 'rice', 'product_name_snapshot', 'Rice', 'unit_label', 'Kg', 'unit_factor_milliunits', 1000,
      'quantity_milliunits', 5000, 'list_price_minor_units', 10000, 'unit_price_minor_units', 10000,
      'workers_price_minor_units', 0)));
  PERFORM public.pos_bulk_order_save_core(t, 'own', faktur, false);
  faktur := jsonb_set(jsonb_set(faktur, '{bulk_order,based_on}', '"2027-01-01T08:00:00.123Z"'),
    '{bulk_order,updated_at}', '"2027-01-01T09:00:00.000Z"');
  PERFORM public.pos_bulk_order_save_core(t, 'own', jsonb_set(faktur, '{lines,0,quantity_milliunits}', '6000'), false);
  PERFORM public.pos_bulk_order_save_core(t, 'own', jsonb_set(faktur, '{lines,0,quantity_milliunits}', '6000'), false);
  BEGIN
    PERFORM public.pos_bulk_order_save_core(t, 'own',
      jsonb_set(faktur, '{bulk_order,updated_at}', '"2027-01-01T09:01:00.000Z"'), false);
    ASSERT false, 'the second browser undid the first';
  EXCEPTION WHEN raise_exception THEN
    ASSERT SQLERRM LIKE 'Someone else changed%', SQLERRM;
  END;
  ASSERT (SELECT quantity_milliunits FROM public.bulk_order_lines WHERE customer_id = t AND id = line) = 6000, 'first stays';
  -- An old web app says nothing of what it started from, and may still save.
  PERFORM public.pos_bulk_order_save_core(t, 'own', faktur #- '{bulk_order,based_on}', false);

  -- Left for later: every item, or none when one is refused.
  UPDATE public.bulk_orders SET released_at = now(), released_by = 'own' WHERE customer_id = t AND id = 'F';
  BEGIN
    PERFORM public.pos_bulk_order_take_all(t, 'own', jsonb_build_array(
      jsonb_build_object('id', 'T1', 'order_id', 'F', 'line_id', line, 'kind', 'LATER', 'quantity_milliunits', 5000),
      jsonb_build_object('id', 'T2', 'order_id', 'F', 'line_id', 'none', 'kind', 'LATER', 'quantity_milliunits', 1000)));
    ASSERT false, 'an unknown line';
  EXCEPTION WHEN raise_exception THEN
    ASSERT SQLERRM = 'Faktur line has not landed.', SQLERRM;
  END;
  ASSERT NOT EXISTS (SELECT 1 FROM public.bulk_order_takes WHERE customer_id = t), 'none';
  PERFORM public.pos_bulk_order_take_all(t, 'own', jsonb_build_array(
    jsonb_build_object('id', 'T1', 'order_id', 'F', 'line_id', line, 'kind', 'LATER', 'quantity_milliunits', 5000)));
  ASSERT EXISTS (SELECT 1 FROM public.bulk_order_takes WHERE customer_id = t AND id = 'T1'), 'all';

  -- A cancelled one stays cancelled and takes no payment.
  UPDATE public.bulk_orders SET status = 'CANCELLED', cancelled_at = now() WHERE customer_id = t AND id = 'F';
  FOR n IN 1..2 LOOP
    BEGIN
      IF n = 1 THEN
        PERFORM public.pos_bulk_order_save_core(t, 'own', faktur #- '{bulk_order,based_on}', false);
      ELSE
        PERFORM public.pos_bulk_order_pay_core(t, 'own', '{"bulk_order_payment":{"id":"P","order_id":"F","kind":"PAYMENT","method":"CASH","amount_minor_units":100,"items_part_minor_units":100}}', false);
      END IF;
      ASSERT false, 'a cancelled faktur was changed';
    EXCEPTION WHEN raise_exception THEN
      ASSERT SQLERRM = 'This faktur was cancelled.', SQLERRM;
    END;
  END LOOP;

  -- A refund on a faktur is refused, sent again and accepted: the goods that
  -- went with it come back into the stock too.
  line := '22222222222222222222222222222222';
  faktur := jsonb_build_object(
    'bulk_order', '{"id":"G","customer_id":"cu","store_id":"st","status":"OPEN","created_at":"2027-01-01T08:00:00Z","checked_at":"2027-01-01T08:00:00Z","checked_by":"own","updated_at":"2027-01-01T08:00:00Z"}'::jsonb,
    'lines', jsonb_build_array(jsonb_build_object('id', line, 'order_id', 'G', 'line_no', 1,
      'product_id', 'rice', 'product_name_snapshot', 'Rice', 'unit_label', 'Kg', 'unit_factor_milliunits', 1000,
      'quantity_milliunits', 5000, 'list_price_minor_units', 100, 'unit_price_minor_units', 100,
      'created_at', '2027-01-01T08:00:00Z', 'updated_at', '2027-01-01T08:00:00Z')));
  PERFORM public.pos_bulk_order_save_core(t, 'own', faktur, false);
  SELECT on_hand_milliunits INTO n FROM public.store_inventory WHERE customer_id = t AND product_id = 'rice';
  faktur := jsonb_set(faktur, '{bulk_order,updated_at}', '"2027-01-01T09:00:00Z"');
  ASSERT pg_temp.push(t, hash[1], 'd1', 'bulk_order', 'G',
    jsonb_set(faktur, '{lines,0,quantity_milliunits}', '-1')) LIKE 'REJECTED%', 'refused';
  ASSERT pg_temp.push(t, hash[1], 'd1', 'bulk_order_cancel', 'G-c', jsonb_build_object('bulk_order_cancel',
    jsonb_build_object('order_id', 'G', 'line_id', line, 'group_id', 'g', 'quantity_milliunits', 2000,
      'refund_method', 'REST', 'created_at', '2027-01-01T09:00:00Z'))) LIKE 'REJECTED%', 'its goods';
  ASSERT pg_temp.push(t, hash[1], 'd1', 'bulk_order_reserve', 'G-r', jsonb_build_object('order_id', 'G',
    'stock_operation', '{"id":"G-r","kind":"ADJUSTMENT","status":"POSTED","store_id":"st","source_kind":"BULK_ORDER_RESERVE","source_id":"G","notes":"FAKTUR_RESERVE","created_at":"2027-01-01T09:00:00.01Z","posted_at":"2027-01-01T09:00:00.01Z"}'::jsonb,
    'stock_movements', '[{"id":"G-r:mv:0","operation_id":"G-r","kind":"ADJUSTMENT_IN","store_id":"st","product_id":"rice","quantity_milliunits":2000,"occurred_at":"2027-01-01T09:00:00.01Z"}]'::jsonb))
    LIKE 'REJECTED%', 'its stock';
  ASSERT pg_temp.push(t, hash[1], 'd1', 'bulk_order', 'G',
    jsonb_set(faktur, '{lines,0,cancelled_milliunits}', '2000')) = 'APPLIED', 'accepted';
  PERFORM public.pos_sync_apply(t, 500, 'd1');
  ASSERT (SELECT count(*) FROM public.sync_mirror WHERE customer_id = t
    AND entity_id IN ('G-c', 'G-r') AND apply_status = 'APPLIED') = 2, (SELECT string_agg(
      concat_ws(' ', entity_id, apply_status, apply_error), '; ') FROM public.sync_mirror
      WHERE customer_id = t AND entity_id IN ('G-c', 'G-r'));
  ASSERT (SELECT on_hand_milliunits - n FROM public.store_inventory
    WHERE customer_id = t AND product_id = 'rice') = 2000, 'the goods are back in stock';
  RAISE NOTICE 'PASS two people at once';
END $$;
ROLLBACK;
