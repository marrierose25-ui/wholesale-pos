\set ON_ERROR_STOP on
-- Salesman: the client's example on the server, web rules, device sync,
-- races between devices, tenant isolation and the secret bought price.
BEGIN;

CREATE FUNCTION pg_temp.eq(what text, got anyelement, want anyelement)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN
    RAISE EXCEPTION '%: got %, want %', what, got, want;
  END IF;
END; $$;

CREATE FUNCTION pg_temp.shop(t uuid) RETURNS void LANGUAGE plpgsql AS $$
DECLARE u text;
BEGIN
  INSERT INTO public.customers (id, name) VALUES (t, 'Salesman test');
  FOREACH u IN ARRAY ARRAY['owner', 'seller', 'store', 'other', 'training'] LOOP
    INSERT INTO public.pos_users (id, customer_id, username, role, pw_salt, pw_hash,
      active, permissions, is_demo)
    VALUES (u, t, u, CASE WHEN u = 'owner' THEN 'OWNER' ELSE 'CASHIER' END, '', '', true,
      CASE u WHEN 'seller' THEN '["salesman"]' WHEN 'training' THEN '["salesman"]'
        WHEN 'store' THEN '["warehouse","bulk_orders_take"]' ELSE '["pos"]' END::jsonb, u = 'training');
    INSERT INTO public.actor_grants
      (grant_hash, customer_id, user_id, device_fingerprint, expires_at)
    SELECT public.pos_actor_grant_hash(t || u || d), t, u, d, now() + interval '1 hour'
    FROM unnest(ARRAY['A', 'B']) d;
  END LOOP;
END; $$;

-- A web call as [who]; returns the answer or the refusal text.
CREATE FUNCTION pg_temp.web(t uuid, who text, action text, body jsonb)
RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  RETURN public.pos_salesman_write(t, who, action, body)->>'id';
EXCEPTION WHEN raise_exception OR insufficient_privilege THEN RETURN SQLERRM;
END; $$;

-- One device push of one row, staged the way the sync gateway stages it.
CREATE FUNCTION pg_temp.push(t uuid, dev text, who text, kind text, r jsonb)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE v text;
BEGIN
  INSERT INTO public.sync_mirror (customer_id, entity_type, entity_id, operation,
    device_id, payload, actor_grant_hash)
  VALUES (t, kind, r->>'id', 'UPSERT', dev,
    jsonb_build_object(kind, r, 'actor_id', who),
    public.pos_actor_grant_hash(t || who || dev))
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
    device_id = EXCLUDED.device_id, payload = EXCLUDED.payload,
    actor_grant_hash = EXCLUDED.actor_grant_hash, apply_status = 'PENDING',
    apply_error = NULL, applied_at = NULL
  WHERE kind IN ('salesman_item', 'salesman_item_cost', 'salesman_sale', 'salesman_payment', 'bulk_customer');
  PERFORM public.pos_sync_apply(t, 200, dev);
  SELECT apply_status || COALESCE(' ' || apply_error, '') INTO v FROM public.sync_mirror
  WHERE customer_id = t AND entity_type = kind AND entity_id = r->>'id';
  RETURN v;
END; $$;

CREATE FUNCTION pg_temp.item(id text, name text, at timestamptz, qty bigint DEFAULT 400000)
RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('id', id, 'base_name', name, 'batch_no', 1, 'name', name,
    'unit', 'carton', 'selling_price_minor_units', 100000, 'quantity_milliunits', qty,
    'came_at', at, 'created_by', 'owner', 'created_at', at, 'updated_at', at);
$$;
CREATE FUNCTION pg_temp.buyer(id text, name text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('id', id, 'name', name, 'phone', null, 'created_by', 'seller',
    'created_at', now(), 'updated_at', now());
$$;
CREATE FUNCTION pg_temp.sale(id text, item text, buyer text, qty bigint, at timestamptz)
RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('id', id, 'sale_no', 1, 'item_id', item, 'customer_id', buyer,
    'quantity_milliunits', qty, 'unit_price_minor_units', 100000, 'released_at', null,
    'given_at', null, 'cancelled_at', null, 'created_by', 'seller',
    'created_at', at, 'updated_at', at);
$$;

-- 1. The client's example through the web actions.
DO $$
DECLARE
  t uuid := gen_random_uuid();
  b jsonb;
  v_cost bigint;
BEGIN
  PERFORM pg_temp.shop(t);
  PERFORM pg_temp.eq('add', pg_temp.web(t, 'owner', 'save_salesman_item',
    '{"id":"sosi","name":"Sosi","unit":"carton","quantity_milliunits":400000,"price_minor_units":100000,"bought_price_minor_units":90000}'), 'sosi');
  PERFORM pg_temp.eq('sell', pg_temp.web(t, 'seller', 'create_salesman_sale',
    '{"id":"s1","item_id":"sosi","customer_name":"Omer","quantity_milliunits":50000,"price_minor_units":100000}'), 's1');
  PERFORM pg_temp.eq('sell again is one sale', pg_temp.web(t, 'seller', 'create_salesman_sale',
    '{"id":"s1","item_id":"sosi","customer_name":"Omer","quantity_milliunits":50000,"price_minor_units":100000}'), 's1');
  PERFORM pg_temp.eq('left', public.pos_salesman_left(t, 'sosi', NULL), 350000::bigint);
  PERFORM pg_temp.eq('nothing to give', jsonb_array_length(public.pos_salesman_to_give(t, 'store')->'sales'), 0);
  PERFORM pg_temp.eq('others cannot release', pg_temp.web(t, 'store', 'release_salesman_sale', '{"id":"s1"}')
    LIKE 'Not authorized%', true);
  PERFORM pg_temp.eq('release', pg_temp.web(t, 'seller', 'release_salesman_sale', '{"id":"s1"}'), 's1');
  PERFORM pg_temp.eq('one to give', jsonb_array_length(public.pos_salesman_to_give(t, 'store')->'sales'), 1);
  PERFORM pg_temp.eq('cancel', pg_temp.web(t, 'owner', 'cancel_salesman_sale', '{"id":"s1"}'), 's1');
  PERFORM pg_temp.eq('back', public.pos_salesman_left(t, 'sosi', NULL), 400000::bigint);
  PERFORM pg_temp.eq('gone from the store', jsonb_array_length(public.pos_salesman_to_give(t, 'store')->'sales'), 0);

  PERFORM pg_temp.web(t, 'seller', 'create_salesman_sale',
    '{"id":"s2","item_id":"sosi","customer_name":" omer ","quantity_milliunits":50000,"price_minor_units":100000}');
  PERFORM pg_temp.eq('not released', pg_temp.web(t, 'store', 'give_salesman_sale', '{"id":"s2"}'), 'This sale is not released.');
  PERFORM pg_temp.web(t, 'owner', 'release_salesman_sale', '{"id":"s2"}');
  UPDATE public.pos_users SET permissions = '["warehouse"]' WHERE customer_id = t AND id = 'store';
  PERFORM pg_temp.eq('Make lists alone cannot give', pg_temp.web(t, 'store', 'give_salesman_sale', '{"id":"s2"}'),
    'Not authorized: bulk_orders_take permission required.');
  UPDATE public.pos_users SET permissions = '["warehouse","bulk_orders_take"]' WHERE customer_id = t AND id = 'store';
  PERFORM pg_temp.eq('give', pg_temp.web(t, 'store', 'give_salesman_sale', '{"id":"s2"}'), 's2');
  PERFORM pg_temp.eq('cancel after give', pg_temp.web(t, 'owner', 'cancel_salesman_sale', '{"id":"s2"}'), 'The goods are already given.');
  PERFORM pg_temp.eq('pay', pg_temp.web(t, 'owner', 'pay_salesman_sale', '{"id":"s2","payment_id":"p1","cash_minor_units":2000000}'), 's2');
  PERFORM pg_temp.eq('pay again is one payment', pg_temp.web(t, 'owner', 'pay_salesman_sale', '{"id":"s2","payment_id":"p1","cash_minor_units":2000000}'), 's2');
  PERFORM pg_temp.eq('too much', pg_temp.web(t, 'owner', 'pay_salesman_sale', '{"id":"s2","payment_id":"p2","bank_minor_units":3000001}'), 'Only 30,000 Br is not paid.');
  PERFORM pg_temp.web(t, 'owner', 'pay_salesman_sale', '{"id":"s2","payment_id":"p3","bank_minor_units":3000000}');

  PERFORM pg_temp.web(t, 'owner', 'save_salesman_item',
    '{"id":"sosi2","name":"sosi","unit":"carton","quantity_milliunits":400000,"price_minor_units":105000,"bought_price_minor_units":92000}');
  PERFORM pg_temp.web(t, 'owner', 'adjust_salesman_item', '{"id":"a1","item_id":"sosi2","quantity_milliunits":-20000,"reason":"megazen"}');
  PERFORM pg_temp.eq('left 380', public.pos_salesman_left(t, 'sosi2', NULL), 380000::bigint);
  PERFORM pg_temp.web(t, 'seller', 'create_salesman_sale',
    '{"id":"s3","item_id":"sosi2","customer_name":"Omer","quantity_milliunits":20000,"price_minor_units":105000}');
  PERFORM pg_temp.web(t, 'owner', 'pay_salesman_sale', '{"id":"s3","payment_id":"p4","cash_minor_units":1100000}');
  PERFORM pg_temp.eq('total below paid', pg_temp.web(t, 'owner', 'edit_salesman_sale',
    '{"id":"s3","customer_name":"Omer","quantity_milliunits":10000,"price_minor_units":105000}'),
    '11,000 Br is already paid. The total cannot be less.');
  PERFORM pg_temp.eq('more than left', pg_temp.web(t, 'owner', 'edit_salesman_sale',
    '{"id":"s3","customer_name":"Omer","quantity_milliunits":381000,"price_minor_units":105000}'),
    'Only 380 carton left.');

  b := public.pos_salesman_book(t, 'owner');
  PERFORM pg_temp.eq('one buyer', jsonb_array_length(b->'customers'), 1);
  PERFORM pg_temp.eq('names', (SELECT string_agg(i->>'name', ',' ORDER BY i->>'id') FROM jsonb_array_elements(b->'items') i), 'Sosi,Sosi 2');
  PERFORM pg_temp.eq('numbers', (SELECT string_agg(s->>'sale_no', ',' ORDER BY s->>'id') FROM jsonb_array_elements(b->'sales') s), '1,2,3');
  PERFORM pg_temp.eq('buyer id', b->'sales'->0->>'customer_id', b->'customers'->0->>'id');
  PERFORM pg_temp.eq('costs', jsonb_array_length(b->'costs'), 2);
  PERFORM pg_temp.eq('profit', (SELECT SUM(public.pos_salesman_amount((s->>'quantity_milliunits')::bigint, (s->>'unit_price_minor_units')::bigint)
      - public.pos_salesman_amount((s->>'quantity_milliunits')::bigint, k.bought_price_minor_units))::bigint
    FROM jsonb_array_elements(b->'sales') s JOIN public.salesman_item_costs k ON k.customer_id = t AND k.id = s->>'item_id'
    WHERE s->>'cancelled_at' IS NULL), 760000::bigint);
  -- The seller's answer has no trace of a bought price.
  b := public.pos_salesman_book(t, 'seller');
  PERFORM pg_temp.eq('seller sees no cost', b ? 'costs' OR b::text ~* 'bought|cost|90000|92000', false);
  PERFORM pg_temp.eq('log has no cost', EXISTS (SELECT 1 FROM public.pos_audit_logs
    WHERE customer_id = t AND details ~ '900 Br|920 Br'), false);
  PERFORM pg_temp.eq('log', (SELECT count(*) FROM public.pos_audit_logs
    WHERE customer_id = t AND action = 'SALESMAN_SALE_ADDED'
      AND details = 'Added S-00003 for Omer: 20 carton of Sosi 2, total 21,000 Br.'), 1::bigint);
  -- Nothing outside Salesman was touched.
  PERFORM pg_temp.eq('no sale', (SELECT count(*) FROM public.sales WHERE customer_id = t), 0::bigint);
  PERFORM pg_temp.eq('no stock', (SELECT count(*) FROM public.stock_movements WHERE customer_id = t), 0::bigint);
  PERFORM pg_temp.eq('no cash', (SELECT count(*) FROM public.cash_movements WHERE customer_id = t), 0::bigint);
END; $$;

-- 2. Two devices, and two shops with the same ids.
DO $$
DECLARE
  t uuid := gen_random_uuid();
  o uuid := gen_random_uuid();
  t0 timestamptz := now() - interval '1 hour';
  s jsonb;
  v record;
BEGIN
  PERFORM pg_temp.shop(t);
  PERFORM pg_temp.shop(o);
  -- Children first: they wait for their parents.
  PERFORM pg_temp.eq('cost waits', pg_temp.push(t, 'A', 'owner', 'salesman_item_cost',
    jsonb_build_object('id', 'i1', 'bought_price_minor_units', 90000, 'updated_by', 'owner', 'updated_at', t0)),
    'PENDING DEFERRED: the Salesman item has not landed yet.');
  PERFORM pg_temp.eq('sale waits', pg_temp.push(t, 'A', 'seller', 'salesman_sale',
    pg_temp.sale('s1', 'i1', 'c1', 50000, t0)), 'PENDING DEFERRED: the item or the customer has not landed yet.');
  PERFORM pg_temp.eq('buyer', pg_temp.push(t, 'A', 'seller', 'salesman_customer', pg_temp.buyer('c1', 'Omer')), 'APPLIED');
  PERFORM pg_temp.eq('item', pg_temp.push(t, 'A', 'owner', 'salesman_item', pg_temp.item('i1', 'Sosi', t0)), 'APPLIED');
  PERFORM pg_temp.eq('nothing waits', (SELECT count(*) FROM public.sync_mirror WHERE customer_id = t AND apply_status <> 'APPLIED'), 0::bigint);
  PERFORM pg_temp.eq('item by seller', pg_temp.push(t, 'A', 'seller', 'salesman_item', pg_temp.item('i9', 'X', t0)),
    'REJECTED Only the owner can do this.');
  PERFORM pg_temp.eq('sale by other', pg_temp.push(t, 'A', 'other', 'salesman_sale', pg_temp.sale('s9', 'i1', 'c1', 1000, t0))
    LIKE 'REJECTED Not authorized%', true);

  -- Device B named its load Sosi as well, offline.
  PERFORM pg_temp.push(t, 'B', 'owner', 'salesman_item', pg_temp.item('i2', 'sosi', t0));
  PERFORM pg_temp.eq('second load', (SELECT name || batch_no FROM public.salesman_items WHERE customer_id = t AND id = 'i2'), 'Sosi 22');
  -- B changes the price before it learned the new name: the name stays.
  PERFORM pg_temp.push(t, 'B', 'owner', 'salesman_item',
    pg_temp.item('i2', 'sosi', t0 + interval '1 minute') || '{"selling_price_minor_units":105000}');
  PERFORM pg_temp.eq('price, name', (SELECT name || selling_price_minor_units FROM public.salesman_items WHERE customer_id = t AND id = 'i2'), 'Sosi 2105000');
  -- An older copy changes nothing.
  PERFORM pg_temp.push(t, 'A', 'owner', 'salesman_item', pg_temp.item('i2', 'Old', t0));
  PERFORM pg_temp.eq('older copy', (SELECT name || selling_price_minor_units FROM public.salesman_items WHERE customer_id = t AND id = 'i2'), 'Sosi 2105000');

  -- Both devices sold more than there is while offline. Both sales are real.
  PERFORM pg_temp.eq('oversold', pg_temp.push(t, 'B', 'seller', 'salesman_sale', pg_temp.sale('s2', 'i1', 'c1', 390000, t0)), 'APPLIED');
  PERFORM pg_temp.eq('own number', (SELECT sale_no FROM public.salesman_sales WHERE customer_id = t AND id = 's2'), 2::bigint);
  PERFORM pg_temp.eq('left below zero', public.pos_salesman_left(t, 'i1', NULL), -40000::bigint);

  -- A seller's row cannot price or cancel an existing sale.
  s := pg_temp.sale('s1', 'i1', 'c1', 1000, now()) || jsonb_build_object('cancelled_at', now());
  PERFORM pg_temp.push(t, 'A', 'seller', 'salesman_sale', s);
  SELECT * INTO v FROM public.salesman_sales WHERE customer_id = t AND id = 's1';
  PERFORM pg_temp.eq('seller changes nothing', v.quantity_milliunits = 50000 AND v.released_at IS NULL AND v.cancelled_at IS NULL, true);

  -- The seller releases on A, storekeeper gives on B, owner cancels on A offline.
  s := pg_temp.sale('s1', 'i1', 'c1', 50000, t0) || jsonb_build_object('released_at', now(), 'updated_at', now());
  PERFORM pg_temp.eq('release', pg_temp.push(t, 'A', 'seller', 'salesman_sale', s), 'APPLIED');
  PERFORM pg_temp.eq('give', pg_temp.push(t, 'B', 'store', 'salesman_sale',
    s || jsonb_build_object('given_at', now(), 'updated_at', now() + interval '1 second', 'quantity_milliunits', 1)), 'APPLIED');
  PERFORM pg_temp.eq('late cancel', pg_temp.push(t, 'A', 'owner', 'salesman_sale',
    s || jsonb_build_object('cancelled_at', now(), 'updated_at', now() + interval '2 seconds')), 'REJECTED The goods are already given.');
  SELECT * INTO v FROM public.salesman_sales WHERE customer_id = t AND id = 's1';
  PERFORM pg_temp.eq('given stays, quantity stays', v.given_at IS NOT NULL AND v.cancelled_at IS NULL AND v.quantity_milliunits = 50000, true);
  PERFORM pg_temp.eq('the device will take it back', v.updated_at, now() + interval '2 seconds');
  PERFORM pg_temp.eq('given by', v.given_by, 'store');
  -- A device that did not know "given" cannot take it back.
  PERFORM pg_temp.push(t, 'A', 'owner', 'salesman_sale', s || jsonb_build_object('updated_at', now() + interval '3 seconds', 'quantity_milliunits', 60000));
  SELECT * INTO v FROM public.salesman_sales WHERE customer_id = t AND id = 's1';
  PERFORM pg_temp.eq('no way back', v.given_at IS NOT NULL AND v.quantity_milliunits = 50000, true);

  -- The other way round: cancelled first, given later.
  s := pg_temp.sale('s2', 'i1', 'c1', 390000, t0) || jsonb_build_object('released_at', now(), 'updated_at', now());
  PERFORM pg_temp.push(t, 'A', 'owner', 'salesman_sale', s || jsonb_build_object('cancelled_at', now()));
  PERFORM pg_temp.eq('late give', pg_temp.push(t, 'B', 'store', 'salesman_sale',
    s || jsonb_build_object('given_at', now(), 'updated_at', now() + interval '1 second')), 'REJECTED This sale is cancelled.');
  PERFORM pg_temp.eq('goods are back', public.pos_salesman_left(t, 'i1', NULL), 350000::bigint);

  -- A sale made and finished offline by the owner arrives in one row.
  PERFORM pg_temp.eq('all steps at once', pg_temp.push(t, 'A', 'owner', 'salesman_sale', pg_temp.sale('s3', 'i2', 'c1', 1000, t0)
    || jsonb_build_object('released_at', now(), 'given_at', now(), 'updated_at', now())), 'APPLIED');
  SELECT * INTO v FROM public.salesman_sales WHERE customer_id = t AND id = 's3';
  PERFORM pg_temp.eq('steps', v.released_at IS NOT NULL AND v.given_at IS NOT NULL AND v.created_by = 'seller', true);

  -- Payments: replay is one payment, others cannot pay.
  s := jsonb_build_object('id', 'p1', 'sale_id', 's1', 'method', 'CASH', 'amount_minor_units', 500, 'created_by', 'owner', 'created_at', now());
  PERFORM pg_temp.eq('pay', pg_temp.push(t, 'A', 'owner', 'salesman_payment', s), 'APPLIED');
  PERFORM pg_temp.push(t, 'A', 'owner', 'salesman_payment', s);
  PERFORM pg_temp.eq('one payment', (SELECT count(*) FROM public.salesman_payments WHERE customer_id = t), 1::bigint);
  PERFORM pg_temp.eq('other pays', pg_temp.push(t, 'A', 'other', 'salesman_payment', s || '{"id":"p2"}')
    LIKE 'REJECTED Not authorized%', true);
  PERFORM pg_temp.eq('training stays home', pg_temp.push(t, 'A', 'training', 'salesman_sale', pg_temp.sale('s8', 'i1', 'c1', 1000, t0))
    LIKE 'APPLIED Training%', true);
  PERFORM pg_temp.eq('no training sale', (SELECT count(*) FROM public.salesman_sales WHERE customer_id = t AND id = 's8'), 0::bigint);

  -- The other shop has the same ids and sees nothing of this one.
  PERFORM pg_temp.eq('other shop is empty', public.pos_salesman_book(o, 'owner'),
    '{"items":[],"customers":[],"sales":[],"payments":[],"returns":[],"adjustments":[],"costs":[]}'::jsonb);
  PERFORM pg_temp.eq('other shop cannot pay', pg_temp.web(o, 'owner', 'pay_salesman_sale', '{"id":"s1","payment_id":"x","cash_minor_units":1}'),
    'That sale could not be found.');
  PERFORM pg_temp.push(o, 'A', 'owner', 'salesman_item', pg_temp.item('i1', 'Sosi', t0));
  PERFORM pg_temp.push(o, 'A', 'seller', 'salesman_customer', pg_temp.buyer('c1', 'Ali'));
  PERFORM pg_temp.push(o, 'A', 'seller', 'salesman_sale', pg_temp.sale('s1', 'i1', 'c1', 1000, t0));
  PERFORM pg_temp.eq('numbers per shop', (SELECT sale_no FROM public.salesman_sales WHERE customer_id = o AND id = 's1'), 1::bigint);
  PERFORM pg_temp.eq('first shop unchanged', (SELECT quantity_milliunits FROM public.salesman_sales WHERE customer_id = t AND id = 's1'), 50000::bigint);
END; $$;

-- 2b. A cashier's payment waits for the owner; only then its cash is in the drawer.
CREATE FUNCTION pg_temp.drawer(t uuid) RETURNS text LANGUAGE sql AS $$
  SELECT (d->>'salesman_cash') || '/' || (d->>'drawer_end') || '/' || (d->>'bank_sales')
  FROM jsonb_array_elements(public.pos_register_days(t,
    (now() AT TIME ZONE 'Africa/Addis_Ababa')::date, (now() AT TIME ZONE 'Africa/Addis_Ababa')::date)) d;
$$;
CREATE FUNCTION pg_temp.pay(id text, method text, amount bigint, more jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('id', id, 'sale_id', 's1', 'method', method, 'amount_minor_units', amount,
    'bank_name', CASE method WHEN 'BANK' THEN 'CBE' END, 'status', null, 'decided_by', null,
    'decided_at', null, 'shift_id', null, 'created_by', 'seller', 'created_at', now()) || more;
$$;
DO $$
DECLARE
  t uuid := gen_random_uuid();
  yes jsonb := jsonb_build_object('status', 'APPROVED', 'decided_at', now(), 'shift_id', 'device-shift');
BEGIN
  PERFORM pg_temp.shop(t);
  PERFORM pg_temp.web(t, 'owner', 'save_salesman_item',
    '{"id":"i1","name":"Sosi","unit":"carton","quantity_milliunits":400000,"price_minor_units":100000,"bought_price_minor_units":90000}');
  PERFORM pg_temp.web(t, 'seller', 'create_salesman_sale',
    '{"id":"s1","item_id":"i1","customer_name":"Omer","quantity_milliunits":10000,"price_minor_units":100000}');
  -- Web: asked, then decided once.
  PERFORM pg_temp.eq('ask', pg_temp.web(t, 'seller', 'pay_salesman_sale',
    '{"id":"s1","payment_id":"p1","cash_minor_units":300000,"bank_minor_units":200000,"bank_name":"CBE"}'), 's1');
  PERFORM pg_temp.eq('waits', pg_temp.drawer(t), '0/0/0');
  PERFORM pg_temp.eq('a waiting payment takes its place', pg_temp.web(t, 'seller', 'pay_salesman_sale',
    '{"id":"s1","payment_id":"p9","cash_minor_units":500001}'), 'Only 5,000 Br is not paid.');
  PERFORM pg_temp.eq('seller cannot approve', pg_temp.web(t, 'seller', 'approve_salesman_payment',
    '{"id":"s1","payment_id":"p1:CASH"}'), 'Only the owner can do this.');
  PERFORM pg_temp.eq('approve', pg_temp.web(t, 'owner', 'approve_salesman_payment', '{"id":"s1","payment_id":"p1:CASH"}'), 's1');
  PERFORM pg_temp.eq('approve twice', pg_temp.web(t, 'owner', 'approve_salesman_payment', '{"id":"s1","payment_id":"p1:CASH"}'), 's1');
  PERFORM pg_temp.eq('no way back', pg_temp.web(t, 'owner', 'reject_salesman_payment', '{"id":"s1","payment_id":"p1:CASH"}'),
    'This payment is already decided.');
  PERFORM pg_temp.eq('bank stays out', pg_temp.web(t, 'owner', 'approve_salesman_payment', '{"id":"s1","payment_id":"p1:BANK"}'), 's1');
  PERFORM pg_temp.eq('cash in', pg_temp.drawer(t), '300000/300000/0');

  -- Devices: a seller cannot say "approved"; the owner on B can, once.
  PERFORM pg_temp.eq('seller row', pg_temp.push(t, 'A', 'seller', 'salesman_payment', pg_temp.pay('p2', 'CASH', 100000, yes)), 'APPLIED');
  PERFORM pg_temp.eq('still waits', pg_temp.drawer(t), '300000/300000/0');
  PERFORM pg_temp.eq('owner row', pg_temp.push(t, 'B', 'owner', 'salesman_payment', pg_temp.pay('p2', 'CASH', 100000, yes)), 'APPLIED');
  PERFORM pg_temp.push(t, 'A', 'owner', 'salesman_payment', pg_temp.pay('p2', 'CASH', 100000, yes || '{"status":"REJECTED"}'));
  PERFORM pg_temp.push(t, 'A', 'seller', 'salesman_payment', pg_temp.pay('p2', 'CASH', 100000));
  PERFORM pg_temp.eq('first decision stays', pg_temp.drawer(t), '400000/400000/0');
  -- The owner's own cash counts at once; an older app's (no shift) stays out.
  PERFORM pg_temp.push(t, 'A', 'owner', 'salesman_payment', pg_temp.pay('p3', 'CASH', 50000, '{"shift_id":"device-shift"}'));
  PERFORM pg_temp.push(t, 'A', 'owner', 'salesman_payment', pg_temp.pay('p4', 'CASH', 7000));
  PERFORM pg_temp.eq('own cash', pg_temp.drawer(t), '450000/450000/0');
  PERFORM pg_temp.eq('one drawer', (SELECT count(*) FROM public.shifts WHERE customer_id = t), 1::bigint);
  PERFORM pg_temp.eq('log', (SELECT string_agg(action, ',' ORDER BY action) FROM public.pos_audit_logs
    WHERE customer_id = t AND action LIKE 'SALESMAN_PAYMENT%'),
    'SALESMAN_PAYMENT_APPROVED,SALESMAN_PAYMENT_APPROVED,SALESMAN_PAYMENT_APPROVED,SALESMAN_PAYMENT_ASKED,SALESMAN_PAYMENT_ASKED');
  -- A cancelled sale gives the cash back.
  PERFORM pg_temp.eq('cancel', pg_temp.web(t, 'owner', 'cancel_salesman_sale', '{"id":"s1"}'), 's1');
  PERFORM pg_temp.eq('cash out', pg_temp.drawer(t), '0/0/0');
END; $$;

-- 2b2. Undo of a payment, goods that come back, and how a cancel gives the money back.
DO $$
DECLARE
  t uuid := gen_random_uuid();
  o uuid := gen_random_uuid();
  r jsonb;
BEGIN
  PERFORM pg_temp.shop(t);
  PERFORM pg_temp.web(t, 'owner', 'save_salesman_item',
    '{"id":"i1","name":"Sosi","unit":"carton","quantity_milliunits":400000,"price_minor_units":100000,"bought_price_minor_units":90000}');
  PERFORM pg_temp.web(t, 'owner', 'create_salesman_sale',
    '{"id":"s1","item_id":"i1","customer_name":"Omer","quantity_milliunits":10000,"price_minor_units":100000}');
  PERFORM pg_temp.web(t, 'owner', 'pay_salesman_sale',
    '{"id":"s1","payment_id":"p1","cash_minor_units":300000,"bank_minor_units":700000,"bank_name":"CBE"}');
  PERFORM pg_temp.eq('undo is the owner''s', pg_temp.web(t, 'seller', 'undo_salesman_payment',
    '{"id":"s1","payment_id":"p1:CASH"}'), 'Only the owner can do this.');
  PERFORM pg_temp.eq('undo', pg_temp.web(t, 'owner', 'undo_salesman_payment', '{"id":"s1","payment_id":"p1:CASH"}'), 's1');
  PERFORM pg_temp.eq('undo twice', pg_temp.web(t, 'owner', 'undo_salesman_payment', '{"id":"s1","payment_id":"p1:CASH"}'), 's1');
  PERFORM pg_temp.eq('cash left', pg_temp.drawer(t), '0/0/0');
  PERFORM pg_temp.eq('owes again', public.pos_salesman_owed(t, 's1', true), 300000::bigint);
  PERFORM pg_temp.web(t, 'owner', 'pay_salesman_sale', '{"id":"s1","payment_id":"p2","cash_minor_units":300000}');

  PERFORM pg_temp.eq('return before give', pg_temp.web(t, 'owner', 'return_salesman_sale',
    '{"id":"s1","return_id":"r1","quantity_milliunits":4000,"reason":"broken","refund":{"method":"CASH"}}'), 'The goods are not given yet.');
  PERFORM pg_temp.web(t, 'owner', 'release_salesman_sale', '{"id":"s1"}');
  PERFORM pg_temp.web(t, 'owner', 'give_salesman_sale', '{"id":"s1"}');
  PERFORM pg_temp.eq('say how', pg_temp.web(t, 'owner', 'return_salesman_sale',
    '{"id":"s1","return_id":"r1","quantity_milliunits":4000,"reason":"broken"}'), 'Choose how to give the money back.');
  PERFORM pg_temp.eq('drawer is short', pg_temp.web(t, 'owner', 'return_salesman_sale',
    '{"id":"s1","return_id":"r1","quantity_milliunits":4000,"reason":"broken","refund":{"method":"CASH"}}'),
    'Not enough cash in the Register. It holds 3,000 Br. Do Cash in first, or use the bank.');
  PERFORM pg_temp.eq('return', pg_temp.web(t, 'owner', 'return_salesman_sale',
    '{"id":"s1","return_id":"r1","quantity_milliunits":4000,"reason":"broken","refund":{"method":"BOTH","cash_minor_units":100000,"bank_name":"CBE"}}'), 's1');
  PERFORM pg_temp.eq('return twice', pg_temp.web(t, 'owner', 'return_salesman_sale',
    '{"id":"s1","return_id":"r1","quantity_milliunits":4000,"reason":"broken","refund":{"method":"CASH"}}'), 's1');
  PERFORM pg_temp.eq('drawer', pg_temp.drawer(t), '200000/200000/0');
  PERFORM pg_temp.eq('nothing owed', public.pos_salesman_owed(t, 's1', true), 0::bigint);
  PERFORM pg_temp.eq('on the load again', public.pos_salesman_left(t, 'i1', NULL), 394000::bigint);
  PERFORM pg_temp.eq('more than they have', pg_temp.web(t, 'owner', 'return_salesman_sale',
    '{"id":"s1","return_id":"r2","quantity_milliunits":7000,"reason":"x","refund":{"method":"BANK"}}'), 'The customer has only 6 carton.');
  PERFORM pg_temp.eq('undo after money back', pg_temp.web(t, 'owner', 'undo_salesman_payment',
    '{"id":"s1","payment_id":"p1:BANK"}'), 'Money was already given back on this sale.');

  -- Cancelled: cash that came in goes back by bank when the owner says so.
  PERFORM pg_temp.web(t, 'owner', 'create_salesman_sale',
    '{"id":"s2","item_id":"i1","customer_name":"Omer","quantity_milliunits":1000,"price_minor_units":100000}');
  PERFORM pg_temp.web(t, 'owner', 'pay_salesman_sale', '{"id":"s2","payment_id":"p3","cash_minor_units":100000}');
  PERFORM pg_temp.eq('cancel', pg_temp.web(t, 'owner', 'cancel_salesman_sale',
    '{"id":"s2","refund":{"method":"BANK","bank_name":"CBE"}}'), 's2');
  PERFORM pg_temp.eq('cash stays', pg_temp.drawer(t), '300000/300000/0');
  PERFORM pg_temp.eq('says bank', (SELECT refund_cash_minor_units || '/' || refund_bank_minor_units || '/' || refund_bank_name
    FROM public.salesman_sales WHERE customer_id = t AND id = 's2'), '0/100000/CBE');

  -- The same from devices.
  PERFORM pg_temp.shop(o);
  PERFORM pg_temp.push(o, 'A', 'owner', 'salesman_item', pg_temp.item('i1', 'Sosi', now()));
  PERFORM pg_temp.push(o, 'A', 'owner', 'salesman_customer', pg_temp.buyer('c1', 'Omer'));
  r := jsonb_build_object('id', 'r1', 'sale_id', 's1', 'quantity_milliunits', 4000,
    'cash_minor_units', 100000, 'bank_minor_units', 0, 'bank_name', null, 'reason', 'broken',
    'created_by', 'owner', 'created_at', now());
  PERFORM pg_temp.eq('return waits', pg_temp.push(o, 'A', 'owner', 'salesman_return', r),
    'PENDING DEFERRED: the Salesman sale has not landed yet.');
  PERFORM pg_temp.push(o, 'A', 'owner', 'salesman_sale', pg_temp.sale('s1', 'i1', 'c1', 5000, now())
    || jsonb_build_object('released_at', now(), 'given_at', now()));
  PERFORM pg_temp.push(o, 'A', 'owner', 'salesman_payment', pg_temp.pay('p1', 'CASH', 400000, '{"shift_id":"d"}'));
  PERFORM pg_temp.eq('landed', pg_temp.drawer(o), '300000/300000/0');
  PERFORM pg_temp.eq('seller cannot return', pg_temp.push(o, 'A', 'seller', 'salesman_return', r || '{"id":"r2"}'),
    'REJECTED Only the owner can do this.');
  PERFORM pg_temp.eq('twice, from two devices', pg_temp.push(o, 'B', 'owner', 'salesman_return', r || '{"id":"r3"}'),
    'REJECTED These goods were already taken back.');
  r := pg_temp.pay('p1', 'CASH', 400000, jsonb_build_object('shift_id', 'd', 'status', 'REJECTED', 'undone_at', now()));
  PERFORM pg_temp.push(o, 'A', 'seller', 'salesman_payment', r);
  PERFORM pg_temp.eq('seller undoes nothing', pg_temp.drawer(o), '300000/300000/0');
  PERFORM pg_temp.eq('undone', pg_temp.push(o, 'A', 'owner', 'salesman_payment', r), 'APPLIED');
  PERFORM pg_temp.push(o, 'B', 'owner', 'salesman_payment', r);
  PERFORM pg_temp.eq('one undo', pg_temp.drawer(o), '-100000/-100000/0');
  -- Paid and undone while offline arrives as one row, and changes nothing.
  PERFORM pg_temp.push(o, 'A', 'owner', 'salesman_payment', r || '{"id":"p2"}');
  PERFORM pg_temp.eq('in and out', pg_temp.drawer(o), '-100000/-100000/0');

  -- Undo giving. The money stays, an old device's "given" does not count, and
  -- it can be given again. Goods that came back already stop it.
  PERFORM pg_temp.eq('undo after a return', pg_temp.push(o, 'A', 'owner', 'salesman_sale',
    pg_temp.sale('s1', 'i1', 'c1', 5000, now()) || jsonb_build_object('give_undone_at', now() + interval '1 second')),
    'REJECTED Some of these goods came back already.');
  r := pg_temp.sale('s8', 'i1', 'c1', 1000, now() - interval '1 hour')
    || jsonb_build_object('released_at', now() - interval '50 minutes', 'given_at', now() - interval '40 minutes');
  PERFORM pg_temp.push(o, 'A', 'owner', 'salesman_sale', r);
  PERFORM pg_temp.eq('a worker undoes nothing', pg_temp.push(o, 'A', 'seller', 'salesman_sale',
    r || jsonb_build_object('given_at', null, 'give_undone_at', now() - interval '30 minutes')), 'APPLIED');
  PERFORM pg_temp.eq('still given', (SELECT given_at IS NOT NULL FROM public.salesman_sales
    WHERE customer_id = o AND id = 's8'), true);
  PERFORM pg_temp.push(o, 'A', 'owner', 'salesman_sale',
    r || jsonb_build_object('given_at', null, 'give_undone_at', now() - interval '30 minutes', 'updated_at', now() - interval '30 minutes'));
  PERFORM pg_temp.eq('not given', (SELECT given_at IS NULL AND give_undone_by = 'owner'
    FROM public.salesman_sales WHERE customer_id = o AND id = 's8'), true);
  PERFORM pg_temp.push(o, 'B', 'owner', 'salesman_sale', r || jsonb_build_object('updated_at', now()));
  PERFORM pg_temp.eq('the old given does not count', (SELECT given_at IS NULL
    FROM public.salesman_sales WHERE customer_id = o AND id = 's8'), true);
  PERFORM pg_temp.eq('given on the web', pg_temp.web(o, 'owner', 'give_salesman_sale', '{"id":"s8"}'), 's8');
  PERFORM pg_temp.eq('undone on the web', pg_temp.web(o, 'owner', 'undo_give_salesman_sale', '{"id":"s8"}'), 's8');
  PERFORM pg_temp.eq('twice', pg_temp.web(o, 'owner', 'undo_give_salesman_sale', '{"id":"s8"}'), 'The goods are not given yet.');
  PERFORM pg_temp.eq('a seller', pg_temp.web(o, 'seller', 'undo_give_salesman_sale', '{"id":"s8"}'), 'Only the owner can do this.');
  PERFORM pg_temp.eq('a return', pg_temp.web(o, 'owner', 'undo_give_salesman_sale', '{"id":"s1"}'), 'Some of these goods came back already.');
  -- Undone and given again without internet arrives as one row.
  PERFORM pg_temp.web(o, 'owner', 'give_salesman_sale', '{"id":"s8"}');
  PERFORM pg_temp.push(o, 'A', 'owner', 'salesman_sale', r || jsonb_build_object('updated_at', now() + interval '3 minutes',
    'give_undone_at', now() + interval '1 minute', 'given_at', now() + interval '2 minutes'));
  PERFORM pg_temp.eq('given again', (SELECT given_at = now() + interval '2 minutes' AND give_undone_at = now() + interval '1 minute'
    FROM public.salesman_sales WHERE customer_id = o AND id = 's8'), true);

  -- Cancelled with 600 Br back on A. The later undo on B must not take it again.
  r := pg_temp.sale('s9', 'i1', 'c1', 1000, now() - interval '1 hour');
  PERFORM pg_temp.push(o, 'A', 'owner', 'salesman_sale', r);
  PERFORM pg_temp.push(o, 'A', 'owner', 'salesman_payment', pg_temp.pay('p9', 'CASH', 60000, '{"shift_id":"d","sale_id":"s9"}'));
  PERFORM pg_temp.eq('paid', pg_temp.drawer(o), '-40000/-40000/0');
  PERFORM pg_temp.push(o, 'A', 'owner', 'salesman_sale', r || jsonb_build_object('updated_at', now(),
    'cancelled_at', now() - interval '10 minutes', 'refund_cash_minor_units', 60000, 'refund_bank_minor_units', 0));
  PERFORM pg_temp.eq('given back', pg_temp.drawer(o), '-100000/-100000/0');
  PERFORM pg_temp.eq('undo after a cancel', pg_temp.push(o, 'B', 'owner', 'salesman_payment',
    pg_temp.pay('p9', 'CASH', 60000, jsonb_build_object('shift_id', 'd', 'sale_id', 's9', 'status', 'REJECTED', 'undone_at', now()))),
    'REJECTED This sale is cancelled.');
  PERFORM pg_temp.eq('once', pg_temp.drawer(o), '-100000/-100000/0');
END; $$;

-- 2c. The discount switch of a faktur customer syncs; an older app leaves it alone.
DO $$
DECLARE
  t uuid := gen_random_uuid();
  r jsonb := jsonb_build_object('id', 'bc:c', 'customer_id', 'c', 'added_by', 'owner', 'city_id', 'x',
    'created_at', now(), 'updated_at', now(), 'deleted_at', null);
BEGIN
  PERFORM pg_temp.shop(t);
  INSERT INTO public.pos_customers (customer_id, id, name, created_at, updated_at)
  VALUES (t, 'c', 'Omer', now(), now());
  PERFORM pg_temp.eq('on', pg_temp.push(t, 'A', 'owner', 'bulk_customer', r || '{"discount_on":1}'), 'APPLIED');
  PERFORM pg_temp.eq('stays on', pg_temp.push(t, 'B', 'owner', 'bulk_customer',
    r || jsonb_build_object('updated_at', now() + interval '1 second')), 'APPLIED');
  PERFORM pg_temp.eq('is on', (SELECT discount_on FROM public.bulk_customers WHERE customer_id = t), true);
  PERFORM pg_temp.push(t, 'B', 'owner', 'bulk_customer',
    r || jsonb_build_object('updated_at', now() + interval '2 seconds', 'discount_on', 0));
  PERFORM pg_temp.eq('is off', (SELECT discount_on FROM public.bulk_customers WHERE customer_id = t), false);
END; $$;

-- 3. Nobody but the server reaches the tables or the functions.
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT c.oid, c.relname, c.relrowsecurity FROM pg_class c
    WHERE c.relnamespace = 'public'::regnamespace AND c.relkind = 'r' AND c.relname LIKE 'salesman\_%' LOOP
    IF NOT r.relrowsecurity OR has_table_privilege('anon', r.oid, 'SELECT')
       OR has_table_privilege('authenticated', r.oid, 'SELECT') THEN
      RAISE EXCEPTION '% is open', r.relname;
    END IF;
  END LOOP;
  FOR r IN SELECT p.oid, p.proname FROM pg_proc p
    WHERE p.pronamespace = 'public'::regnamespace AND p.proname LIKE '%salesman%' LOOP
    IF has_function_privilege('anon', r.oid, 'EXECUTE')
       OR has_function_privilege('authenticated', r.oid, 'EXECUTE') THEN
      RAISE EXCEPTION '% is open', r.proname;
    END IF;
  END LOOP;
END; $$;

-- The same press twice (pos-api request_key): one run, one answer.
DO $$
DECLARE
  t uuid := gen_random_uuid();
  got text;
BEGIN
  INSERT INTO public.customers (id, name) VALUES (t, 'Pressed twice');
  got := concat_ws(' | ',
    COALESCE(public.pos_request_claim(t, 'u', 'k')::text, 'go'),
    COALESCE(public.pos_request_claim(t, 'u', 'k')::text, 'go'));
  PERFORM public.pos_request_done(t, 'k', '{"ok": true}');
  got := concat_ws(' | ', got, public.pos_request_claim(t, 'u', 'k')::text,
    COALESCE(public.pos_request_claim(t, 'u', 'refused')::text, 'go'));
  PERFORM public.pos_request_done(t, 'refused', NULL);
  got := concat_ws(' | ', got, COALESCE(public.pos_request_claim(t, 'u', 'refused')::text, 'go'));
  IF got <> 'go | {"busy": true} | {"ok": true} | go | go' THEN
    RAISE EXCEPTION 'pressed twice: %', got;
  END IF;
  IF has_table_privilege('anon', 'public.api_requests', 'SELECT')
     OR has_function_privilege('authenticated', 'public.pos_request_claim(uuid, text, text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'api_requests is open';
  END IF;
END; $$;

-- 4. pos_sync_changed: the tables with rows past a device's cursors.
DO $$
DECLARE
  t uuid := gen_random_uuid();
  got text[];
BEGIN
  INSERT INTO public.customers (id, name) VALUES (t, 'Sync test');
  INSERT INTO public.faktur_cities (customer_id, id, name, created_by, created_at, updated_at)
    VALUES (t, 'b', 'Adama', 'o', now(), now());
  SELECT array_agg(x) INTO got FROM unnest(ARRAY[
    public.pos_sync_changed(t, '[{"table":"c","from":"faktur_cities"},{"table":"s","from":"sales"}]') = '{c}',
    public.pos_sync_changed(gen_random_uuid(), '[{"table":"c","from":"faktur_cities"}]') = '{}',
    public.pos_sync_changed(t, jsonb_build_array(jsonb_build_object('table', 'c', 'from', 'faktur_cities',
      'at', (SELECT received_at FROM public.faktur_cities WHERE customer_id = t), 'keys', '["id"]'::jsonb, 'values', '["a"]'::jsonb))) = '{c}',
    public.pos_sync_changed(t, jsonb_build_array(jsonb_build_object('table', 'c', 'from', 'faktur_cities',
      'at', (SELECT received_at FROM public.faktur_cities WHERE customer_id = t), 'keys', '["id"]'::jsonb, 'values', '["b"]'::jsonb))) = '{}',
    public.pos_sync_changed(t, jsonb_build_array(jsonb_build_object('table', 'c', 'from', 'faktur_cities',
      'at', (SELECT received_at FROM public.faktur_cities WHERE customer_id = t)))) = '{c}',
    public.pos_sync_changed(t, '[{"table":"m","from":"stock_movements","seq":"0"},{"table":"i","from":"product_images","at":"2026-01-01T00:00:00Z","keys":["product_id","image_id"],"values":["x'') OR true --","y"]}]') = '{}'
  ]) x;
  IF got <> '{true,true,true,true,true,true}' THEN RAISE EXCEPTION 'pos_sync_changed %', got; END IF;
  IF has_function_privilege('anon', 'public.pos_sync_changed(uuid, jsonb)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.pos_sync_changed(uuid, jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'pos_sync_changed is open';
  END IF;
END; $$;

-- 5. Editing a sale keeps what its goods cost, also beside one of unknown cost.
DO $$
DECLARE
  t uuid := gen_random_uuid();
  lines jsonb := jsonb_build_array(
    jsonb_build_object('id', 'k-li-1', 'product_id', 'k-a', 'stock_store_id', 'k-store',
      'product_name_snapshot', 'A', 'unit_price_snapshot_minor_units', 1000, 'quantity_text', '2',
      'billing_quantity_milliunits', 2000, 'unit_factor_milliunits', 1000, 'line_total_minor_units', 2000),
    jsonb_build_object('id', 'k-li-2', 'product_id', 'k-b', 'stock_store_id', 'k-store',
      'product_name_snapshot', 'B', 'unit_price_snapshot_minor_units', 1000, 'quantity_text', '1',
      'billing_quantity_milliunits', 1000, 'unit_factor_milliunits', 1000, 'line_total_minor_units', 1000));
BEGIN
  INSERT INTO public.customers (id, name) VALUES (t, 'Costs');
  INSERT INTO public.pos_users (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('k-owner', t, 'kowner', 'OWNER', '', '', true, '[]');
  INSERT INTO public.shifts (id, customer_id, cashier_id, status, opening_cash_minor_units, device_id, opened_at)
    VALUES ('k-shift', t, 'k-owner', 'OPEN', 0, 'k-device', now());
  INSERT INTO public.stores (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
    VALUES ('k-store', t, 'Store', true, now(), now());
  INSERT INTO public.pos_products (id, customer_id, name, code, unit, selling_price_minor_units, is_active, avg_cost_mm, created_at, updated_at)
    VALUES ('k-a', t, 'A', 'KA', 'Carton', 1000, 1, 500000, now(), now()),
           ('k-b', t, 'B', 'KB', 'Carton', 1000, 1, NULL, now(), now());
  INSERT INTO public.store_inventory (id, customer_id, store_id, product_id, on_hand_milliunits, reorder_milliunits, created_at, updated_at)
    VALUES ('k-s1', t, 'k-store', 'k-a', 100000, 0, now(), now()),
           ('k-s2', t, 'k-store', 'k-b', 100000, 0, now(), now());
  PERFORM public.pos_create_sale(t, 'k-owner', 'k-device', 'k-shift', 'K-1', lines, 'CASH', 0::bigint, 3000::bigint,
    'X', 'k-sale', '[{"id":"k-p","method":"CASH","amount_minor_units":3000}]'::jsonb, NULL, false, NULL);
  IF (SELECT unit_cost_mm FROM public.sale_items WHERE customer_id = t AND id = 'k-li-1') IS DISTINCT FROM 500000 THEN
    RAISE EXCEPTION 'the sale has no cost to lose';
  END IF;
  PERFORM public.pos_sale_edit_apply_core(t, 'k-owner', jsonb_build_object('sale_id', 'k-sale',
    'revision_id', 'k-r1', 'revision_no', 1, 'payments', '[{"method":"CASH","amount_minor_units":3000}]'::jsonb,
    'lines', lines));
  IF (SELECT unit_cost_mm FROM public.sale_items WHERE customer_id = t AND id = 'k-li-1') IS DISTINCT FROM 500000 THEN
    RAISE EXCEPTION 'the edit lost the cost of the other goods';
  END IF;
END; $$;

-- 6. One sale paid into two banks.
DO $$
DECLARE t uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.customers (id, name) VALUES (t, 'Banks');
  INSERT INTO public.pos_users (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('o', t, 'o', 'OWNER', '', '', true, '[]');
  INSERT INTO public.shifts (id, customer_id, cashier_id, status, opening_cash_minor_units, device_id, opened_at)
    VALUES ('sh', t, 'o', 'OPEN', 0, 'd', now());
  INSERT INTO public.stores (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
    VALUES ('st', t, 'Store', true, now(), now());
  INSERT INTO public.pos_products (id, customer_id, name, code, unit, selling_price_minor_units, is_active, created_at, updated_at)
    VALUES ('a', t, 'A', 'KA', 'Carton', 1000, 1, now(), now());
  INSERT INTO public.store_inventory (id, customer_id, store_id, product_id, on_hand_milliunits, reorder_milliunits, created_at, updated_at)
    VALUES ('s1', t, 'st', 'a', 100000, 0, now(), now());
  PERFORM public.pos_create_sale(t, 'o', 'd', 'sh', 'K-1', '[{"id":"l1","product_id":"a","stock_store_id":"st","product_name_snapshot":"A","unit_price_snapshot_minor_units":1000,"quantity_text":"3","billing_quantity_milliunits":3000,"unit_factor_milliunits":1000,"line_total_minor_units":3000}]',
    'BANK', 0::bigint, 3000::bigint, 'X', 'sale', '[{"id":"b1","method":"BANK","amount_minor_units":1000,"bank_name":"CBE"},{"id":"b2","method":"BANK","amount_minor_units":2000,"bank_name":"Awash"}]'::jsonb, NULL, false, NULL);
  PERFORM pg_temp.eq('two banks', (SELECT string_agg(bank_name || amount_minor_units, ',' ORDER BY id)
    FROM public.sale_payments WHERE customer_id = t), 'CBE1000,Awash2000');
  -- Half of one comes back: the money leaves the bank it was given back from.
  PERFORM public.pos_sale_edit_apply_core(t, 'o', '{"sale_id":"sale","revision_id":"r1","revision_no":1,"kind":"RETURN","payments":[],
    "shift_id":"sh","refund":{"method":"BANK","bank_name":"CBE"},
    "lines":[{"id":"l1","product_id":"a","quantity_milliunits":2500,"unit_price_minor_units":1000}]}'::jsonb);
  PERFORM pg_temp.eq('after a return', (SELECT string_agg(bank_name || amount_minor_units, ',' ORDER BY bank_name)
    FROM public.sale_payments WHERE customer_id = t), 'Awash2000,CBE500');
END; $$;
ROLLBACK;
