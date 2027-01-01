\set ON_ERROR_STOP on
BEGIN;
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'pos_products'
      AND column_name = 'discount_price_minor_units' AND data_type = 'bigint'
  ) THEN RAISE EXCEPTION 'Missing product discount column'; END IF;
  IF (SELECT count(*) FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'bulk_orders'
        AND column_name IN ('front_balance_minor_units','discount_on','archived_at',
          'archived_by','rest_moved_at','rest_moved_by')) <> 6 THEN
    RAISE EXCEPTION 'Missing faktur columns';
  END IF;
  IF (SELECT count(*) FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'direct_purchases'
        AND column_name IN ('void_status','void_request_id','void_reason',
          'void_requested_by','void_requested_at','void_decided_by','void_decided_at')) <> 7 THEN
    RAISE EXCEPTION 'Missing purchase void columns';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.customers c WHERE NOT EXISTS (
      SELECT 1 FROM public.pos_customers p
      WHERE p.customer_id = c.id AND p.id = 'giveaway'
        AND p.name = 'Home/Giveaway' AND p.deleted_at IS NULL
    )
  ) THEN RAISE EXCEPTION 'Missing fixed customer'; END IF;
END $$;
DO $$
DECLARE
  tenant uuid := gen_random_uuid();
  grant_hash text := public.pos_actor_grant_hash(gen_random_uuid()::text);
  payload jsonb;
BEGIN
  INSERT INTO public.customers (id, name) VALUES (tenant, 'Test shop');
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('owner', tenant, 'owner', 'OWNER', '', '', true, '[]');
  INSERT INTO public.actor_grants
    (grant_hash, customer_id, user_id, device_fingerprint, expires_at)
    VALUES (grant_hash, tenant, 'owner', 'test-device', now() + interval '1 hour');
  INSERT INTO public.stores (id, customer_id, name, created_at, updated_at)
    VALUES ('store', tenant, 'Store', now(), now());
  INSERT INTO public.pos_products
    (id, customer_id, name, code, unit, selling_price_minor_units, is_active,
     created_at, updated_at)
    VALUES ('product', tenant, 'Sugar', 'sugar', 'Piece', 100, 1, now(), now());
  INSERT INTO public.store_inventory
    (id, customer_id, store_id, product_id, on_hand_milliunits,
     reorder_milliunits, created_at, updated_at)
    VALUES ('stock', tenant, 'store', 'product', 100000, 0, now(), now());
  INSERT INTO public.pos_customers (id, customer_id, name, created_at, updated_at)
    VALUES ('customer', tenant, 'Customer', now(), now());
  INSERT INTO public.bulk_customers
    (id, customer_id, pos_customer_id, added_by, created_at, updated_at)
    VALUES ('bulk-customer', tenant, 'customer', 'owner', now(), now());
  payload := jsonb_build_object(
    'bulk_order', jsonb_build_object(
      'id', 'order', 'customer_id', 'customer', 'store_id', 'store',
      'status', 'OPEN', 'created_by', 'owner', 'created_at', now(), 'updated_at', now()),
    'lines', jsonb_build_array(jsonb_build_object(
      'id', 'line', 'order_id', 'order', 'line_no', 1, 'product_id', 'product',
      'product_name_snapshot', 'Sugar', 'unit_factor_milliunits', 1000,
      'quantity_milliunits', 1000, 'list_price_minor_units', 100,
      'unit_price_minor_units', 100, 'workers_price_minor_units', 0,
      'cancelled_milliunits', 0, 'created_at', now(), 'updated_at', now())));
  PERFORM public.pos_bulk_order_save_core(tenant, 'owner', payload, false);
  UPDATE public.bulk_orders SET rest_moved_at = now(), rest_moved_by = 'owner'
    WHERE customer_id = tenant AND id = 'order';
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
    VALUES (tenant, 'bulk_order', 'order', 'UPSERT', 'test-device', payload,
      grant_hash, 'PENDING');
  PERFORM public.pos_sync_apply(tenant, 500, 'test-device');
  IF NOT EXISTS (SELECT 1 FROM public.sync_mirror WHERE customer_id = tenant
      AND entity_type = 'bulk_order' AND apply_status = 'APPLIED')
    OR NOT EXISTS (SELECT 1 FROM public.bulk_orders WHERE customer_id = tenant
      AND id = 'order' AND rest_moved_at IS NOT NULL AND rest_moved_by = 'owner')
  THEN RAISE EXCEPTION 'Missing keys changed rest moved'; END IF;
  UPDATE public.sync_mirror m SET apply_status = 'PENDING',
    payload = jsonb_set(jsonb_set(m.payload, '{bulk_order,rest_moved_at}', 'null'),
      '{bulk_order,rest_moved_by}', 'null')
    WHERE customer_id = tenant AND entity_type = 'bulk_order';
  PERFORM public.pos_sync_apply(tenant, 500, 'test-device');
  IF NOT EXISTS (SELECT 1 FROM public.sync_mirror WHERE customer_id = tenant
      AND entity_type = 'bulk_order' AND apply_status = 'APPLIED')
    OR NOT EXISTS (SELECT 1 FROM public.bulk_orders WHERE customer_id = tenant
      AND id = 'order' AND rest_moved_at IS NULL AND rest_moved_by IS NULL)
  THEN RAISE EXCEPTION 'Explicit null did not clear rest moved'; END IF;
  -- An open faktur blocks customer deletion even when its balance is zero.
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES (tenant, 'pos_customer', 'customer', 'UPSERT', 'test-device',
    jsonb_build_object('customer', jsonb_build_object(
      'id', 'customer', 'name', 'Customer', 'created_at', now(),
      'updated_at', clock_timestamp() + interval '1 second',
      'deleted_at', clock_timestamp())),
    grant_hash, 'PENDING');
  PERFORM public.pos_sync_apply(tenant, 500, 'test-device');
  IF NOT EXISTS (SELECT 1 FROM public.sync_mirror WHERE customer_id = tenant
      AND entity_type = 'pos_customer' AND entity_id = 'customer'
      AND apply_status = 'REJECTED')
  THEN RAISE EXCEPTION 'Open faktur did not block deletion'; END IF;
  UPDATE public.bulk_orders SET archived_at = now()
    WHERE customer_id = tenant AND id = 'order';
  UPDATE public.sync_mirror SET apply_status = 'PENDING'
    WHERE customer_id = tenant AND entity_type = 'pos_customer'
      AND entity_id = 'customer';
  PERFORM public.pos_sync_apply(tenant, 500, 'test-device');
  IF NOT EXISTS (SELECT 1 FROM public.pos_customers WHERE customer_id = tenant
      AND id = 'customer' AND deleted_at IS NOT NULL)
  THEN RAISE EXCEPTION 'Archived faktur blocked deletion'; END IF;
END $$;

-- === cashier refund, loan headroom, swap still owner-only ===
DO $$
DECLARE
  tenant uuid := gen_random_uuid();
  v_code text := 'R6D5-' || substr(tenant::text, 1, 8);
  v_sale jsonb;
  v_refund bigint;
BEGIN
  INSERT INTO public.customers (id, name) VALUES (tenant, 'Test shop');
  INSERT INTO public.licenses (activation_code, customer_id, seat_limit)
    VALUES (v_code, tenant, 5);
  INSERT INTO public.device_registrations
    (activation_code, device_fingerprint, device_name)
    VALUES (v_code, 'fp-r6d5', 'till d5');
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES
      ('d5-owner', tenant, 'd5owner', 'OWNER', '', '', true, '[]'),
      ('d5-cash', tenant, 'd5cash', 'CASHIER', '', '', true, '["pickups"]'),
      ('d5-nopick', tenant, 'd5nopick', 'CASHIER', '', '', true, '["pos"]');
  INSERT INTO public.shifts
    (id, customer_id, cashier_id, status, opening_cash_minor_units, device_id, opened_at)
    VALUES ('d5-shift', tenant, 'd5-owner', 'OPEN', 0, 'fp-r6d5', now());
  INSERT INTO public.stores (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
    VALUES ('d5-store', tenant, 'D5 Store', true, now(), now());
  INSERT INTO public.pos_products
    (id, customer_id, name, code, unit, selling_price_minor_units, bought_price_minor_units,
     avg_cost_mm, is_active, created_at, updated_at)
    VALUES ('d5-prod', tenant, 'D5 Sugar', 'D5S', 'Piece', 10000, 5000,
            5000000, 1, now(), now());
  INSERT INTO public.store_inventory
    (id, customer_id, store_id, product_id, on_hand_milliunits, reorder_milliunits,
     created_at, updated_at)
    VALUES ('d5-stock', tenant, 'd5-store', 'd5-prod', 200000, 0, now(), now());
  INSERT INTO public.pos_customers (id, customer_id, name, created_at, updated_at)
    VALUES ('d5-cust', tenant, 'D5 Customer', now(), now());

  v_sale := public.pos_create_sale(
    tenant, 'd5-owner', 'fp-r6d5', 'd5-shift', 'R6D5-1',
    jsonb_build_array(jsonb_build_object(
      'id', 'd5-line-1', 'product_id', 'd5-prod', 'stock_store_id', 'd5-store',
      'product_name_snapshot', 'D5 Sugar', 'quantity_text', '2',
      'billing_quantity_milliunits', 2000, 'unit_factor_milliunits', 1000,
      'unit_price_snapshot_minor_units', 10000, 'unit_cost_mm', 5000000,
      'line_discount_minor_units', 0, 'line_total_minor_units', 20000)),
    'CASH', 0::bigint, 20000::bigint, 'D5 Customer', 'd5-sale-1',
    jsonb_build_array(jsonb_build_object(
      'id', 'd5-pay-1', 'method', 'CASH', 'amount_minor_units', 20000)),
    NULL, true, NULL);
  IF (v_sale->>'total_minor_units')::bigint <> 20000 THEN
    RAISE EXCEPTION 'D5 sale setup failed: %', v_sale;
  END IF;
  IF public.pos_expected_cash(tenant, 'd5-shift') <> 20000 THEN
    RAISE EXCEPTION 'D5 drawer before refund wrong';
  END IF;

  -- A cashier with pickups refunds 1 of 2 by cash.
  v_refund := (public.pos_cancel_pickup_remainder(
    tenant, 'd5-cash', 'd5-sale-1',
    '[{"sale_item_id":"d5-line-1","quantity_milliunits":1000}]'::jsonb,
    'CASH')->>'refund_minor')::bigint;
  IF v_refund <> 10000 THEN
    RAISE EXCEPTION 'D5 cashier cash refund wrong: %', v_refund;
  END IF;
  IF public.pos_expected_cash(tenant, 'd5-shift') <> 10000 THEN
    RAISE EXCEPTION 'D5 drawer did not go down: %',
      public.pos_expected_cash(tenant, 'd5-shift');
  END IF;
  IF (SELECT on_hand_milliunits FROM public.store_inventory
       WHERE customer_id = tenant AND id = 'd5-stock') <> 199000 THEN
    RAISE EXCEPTION 'D5 stock did not return';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.stock_movements
     WHERE customer_id = tenant AND product_id = 'd5-prod'
       AND kind = 'ADJUSTMENT_IN' AND quantity_milliunits = 1000
       AND unit_cost_mm IS NOT NULL
       AND unit_cost_mm = (SELECT unit_cost_mm FROM public.sale_items
                            WHERE customer_id = tenant AND id = 'd5-line-1'))
  THEN RAISE EXCEPTION 'D5 stock return cost wrong'; END IF;
  IF (SELECT (l->>'waiting_milliunits')::bigint
        FROM public.pos_list_waiting_pickups(tenant, 'd5-cash', NULL) w,
             jsonb_array_elements(w->'orders') o,
             jsonb_array_elements(o->'lines') l
       WHERE o->>'sale_id' = 'd5-sale-1') <> 1000 THEN
    RAISE EXCEPTION 'D5 waiting rest wrong';
  END IF;

  -- Sale 2: MIXED 6000 cash + 4000 loan. Off the loan above 4000 is refused.
  PERFORM public.pos_create_sale(
    tenant, 'd5-owner', 'fp-r6d5', 'd5-shift', 'R6D5-2',
    jsonb_build_array(jsonb_build_object(
      'id', 'd5-line-2', 'product_id', 'd5-prod', 'stock_store_id', 'd5-store',
      'product_name_snapshot', 'D5 Sugar', 'quantity_text', '1',
      'billing_quantity_milliunits', 1000, 'unit_factor_milliunits', 1000,
      'unit_price_snapshot_minor_units', 10000, 'unit_cost_mm', 5000000,
      'line_discount_minor_units', 0, 'line_total_minor_units', 10000)),
    'MIXED', 0::bigint, 6000::bigint, 'D5 Customer', 'd5-sale-2',
    jsonb_build_array(
      jsonb_build_object('id', 'd5-pay-2c', 'method', 'CASH', 'amount_minor_units', 6000),
      jsonb_build_object('id', 'd5-pay-2l', 'method', 'LOAN', 'amount_minor_units', 4000)),
    'd5-cust', true, NULL);
  BEGIN
    PERFORM public.pos_cancel_pickup_remainder(
      tenant, 'd5-cash', 'd5-sale-2',
      '[{"sale_item_id":"d5-line-2","quantity_milliunits":500}]'::jsonb,
      'LOAN');
    RAISE EXCEPTION 'D5 off-loan above headroom was accepted';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%loan tender%' THEN RAISE; END IF;
  END;
  IF (public.pos_cancel_pickup_remainder(
       tenant, 'd5-cash', 'd5-sale-2',
       '[{"sale_item_id":"d5-line-2","quantity_milliunits":300}]'::jsonb,
       'LOAN')->>'refund_minor')::bigint <> 3000 THEN
    RAISE EXCEPTION 'D5 off-loan within headroom failed';
  END IF;
  BEGIN
    PERFORM public.pos_cancel_pickup_remainder(
      tenant, 'd5-cash', 'd5-sale-2',
      '[{"sale_item_id":"d5-line-2","quantity_milliunits":200}]'::jsonb,
      'LOAN');
    RAISE EXCEPTION 'D5 second off-loan above headroom was accepted';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%loan tender%' THEN RAISE; END IF;
  END;
  IF NOT EXISTS (
    SELECT 1 FROM public.pos_list_waiting_pickups(tenant, 'd5-cash', NULL) w,
      jsonb_array_elements(w->'orders') o
     WHERE o->>'sale_id' = 'd5-sale-2'
       AND (o->>'loan_minor_units')::bigint = 4000
       AND (o->>'loan_available_minor_units')::bigint = 1000)
  THEN RAISE EXCEPTION 'D5 waiting loan fields wrong'; END IF;

  BEGIN
    PERFORM public.pos_swap_collect_later(
      tenant, 'd5-cash', 'd5-sale-2',
      '[{"sale_item_id":"d5-line-2","quantity_milliunits":100}]'::jsonb,
      '{"sale":{"receipt_number":"R6D5-3","shift_id":"d5-shift",
        "customer_name":"D5 Customer","collect_later":true},
        "items":[],"payments":[]}'::jsonb);
    RAISE EXCEPTION 'D5 cashier swap was accepted';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%owner%' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM public.pos_cancel_pickup_remainder(
      tenant, 'd5-nopick', 'd5-sale-2',
      '[{"sale_item_id":"d5-line-2","quantity_milliunits":100}]'::jsonb,
      'BANK');
    RAISE EXCEPTION 'D5 cashier without pickups was accepted';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%pickups%' THEN RAISE; END IF;
  END;
END $$;

-- === 20,000 sale, 4,000 refund nets every SQL total ===
DO $$
DECLARE
  tenant uuid := gen_random_uuid();
  v_code text := 'R6D6-' || substr(tenant::text, 1, 8);
  v_totals jsonb;
  v_trend bigint;
  v_products bigint;
  v_cashiers jsonb;
  v_waiting jsonb;
BEGIN
  INSERT INTO public.customers (id, name) VALUES (tenant, 'Test shop');
  INSERT INTO public.licenses (activation_code, customer_id, seat_limit)
    VALUES (v_code, tenant, 5);
  INSERT INTO public.device_registrations
    (activation_code, device_fingerprint, device_name)
    VALUES (v_code, 'fp-r6d6', 'till d6');
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES
      ('d6-owner', tenant, 'd6owner', 'OWNER', '', '', true, '[]'),
      ('d6-cash', tenant, 'd6cash', 'CASHIER', '', '', true, '["pickups"]');
  INSERT INTO public.shifts
    (id, customer_id, cashier_id, status, opening_cash_minor_units, device_id, opened_at)
    VALUES ('d6-shift', tenant, 'd6-owner', 'OPEN', 0, 'fp-r6d6', now());
  INSERT INTO public.stores (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
    VALUES ('d6-store', tenant, 'D6 Store', true, now(), now());
  INSERT INTO public.pos_products
    (id, customer_id, name, code, unit, selling_price_minor_units, bought_price_minor_units,
     avg_cost_mm, is_active, created_at, updated_at)
    VALUES ('d6-prod', tenant, 'D6 Sugar', 'D6S', 'Piece', 10000, 5000,
            5000000, 1, now(), now());
  INSERT INTO public.store_inventory
    (id, customer_id, store_id, product_id, on_hand_milliunits, reorder_milliunits,
     created_at, updated_at)
    VALUES ('d6-stock', tenant, 'd6-store', 'd6-prod', 200000, 0, now(), now());
  INSERT INTO public.pos_customers (id, customer_id, name, created_at, updated_at)
    VALUES ('d6-cust', tenant, 'D6 Customer', now(), now());

  -- Loan sale 20,000, refund 4,000 off the loan.
  PERFORM public.pos_create_sale(
    tenant, 'd6-owner', 'fp-r6d6', 'd6-shift', 'R6D6-1',
    jsonb_build_array(jsonb_build_object(
      'id', 'd6-line-1', 'product_id', 'd6-prod', 'stock_store_id', 'd6-store',
      'product_name_snapshot', 'D6 Sugar', 'quantity_text', '2',
      'billing_quantity_milliunits', 2000, 'unit_factor_milliunits', 1000,
      'unit_price_snapshot_minor_units', 10000, 'unit_cost_mm', 5000000,
      'line_discount_minor_units', 0, 'line_total_minor_units', 20000)),
    'LOAN', 0::bigint, 20000::bigint, 'D6 Customer', 'd6-sale-1',
    jsonb_build_array(jsonb_build_object(
      'id', 'd6-pay-1', 'method', 'LOAN', 'amount_minor_units', 20000)),
    'd6-cust', true, NULL);
  PERFORM public.pos_cancel_pickup_remainder(
    tenant, 'd6-cash', 'd6-sale-1',
    '[{"sale_item_id":"d6-line-1","quantity_milliunits":400}]'::jsonb,
    'LOAN');
  -- Cash sale 20,000, refund 4,000 by cash.
  PERFORM public.pos_create_sale(
    tenant, 'd6-owner', 'fp-r6d6', 'd6-shift', 'R6D6-2',
    jsonb_build_array(jsonb_build_object(
      'id', 'd6-line-2', 'product_id', 'd6-prod', 'stock_store_id', 'd6-store',
      'product_name_snapshot', 'D6 Sugar', 'quantity_text', '2',
      'billing_quantity_milliunits', 2000, 'unit_factor_milliunits', 1000,
      'unit_price_snapshot_minor_units', 10000, 'unit_cost_mm', 5000000,
      'line_discount_minor_units', 0, 'line_total_minor_units', 20000)),
    'CASH', 0::bigint, 20000::bigint, 'D6 Customer', 'd6-sale-2',
    jsonb_build_array(jsonb_build_object(
      'id', 'd6-pay-2', 'method', 'CASH', 'amount_minor_units', 20000)),
    NULL, true, NULL);
  PERFORM public.pos_cancel_pickup_remainder(
    tenant, 'd6-cash', 'd6-sale-2',
    '[{"sale_item_id":"d6-line-2","quantity_milliunits":400}]'::jsonb,
    'CASH');

  v_totals := public.pos_sales_totals(tenant, NULL, NULL);
  IF (v_totals->>'revenue')::bigint <> 32000
     OR (v_totals->>'cash_revenue')::bigint <> 16000
     OR (v_totals->>'bank_revenue')::bigint <> 0
     OR (v_totals->>'sales_count')::bigint <> 2 THEN
    RAISE EXCEPTION 'D6 sales totals wrong: %', v_totals;
  END IF;
  SELECT COALESCE(sum((t->>'total')::bigint), 0) INTO v_trend
    FROM jsonb_array_elements(
      public.pos_revenue_trend(tenant, NULL, NULL)) t;
  IF v_trend <> 32000 THEN
    RAISE EXCEPTION 'D6 revenue trend wrong: %', v_trend;
  END IF;
  SELECT COALESCE(sum((t->>'revenue')::bigint), 0) INTO v_products
    FROM jsonb_array_elements(
      public.pos_product_summary(tenant, NULL, NULL)) t;
  IF v_products <> 32000 THEN
    RAISE EXCEPTION 'D6 product summary wrong: %', v_products;
  END IF;
  -- E-fix11: cancelled goods leave the quantity as well as the money.
  IF (SELECT array_agg(r.qty_milli || '/' || r.revenue_minor ORDER BY r.sale_id)
      FROM public.pos_report_sale_revenue_lines(tenant, now() - interval '1 day',
        now() + interval '1 day') r)
     IS DISTINCT FROM ARRAY['1600/16000', '1600/16000'] THEN
    RAISE EXCEPTION 'E-fix11 item quantity wrong: %', (SELECT jsonb_agg(r)
      FROM public.pos_report_sale_revenue_lines(tenant, now() - interval '1 day',
        now() + interval '1 day') r);
  END IF;
  v_cashiers := public.pos_cashier_performance(tenant, NULL, NULL);
  IF NOT EXISTS (
    SELECT 1 FROM jsonb_array_elements(v_cashiers) c
     WHERE c->>'cashier_id' = 'd6-owner'
       AND (c->>'total_revenue')::bigint = 32000)
  THEN RAISE EXCEPTION 'D6 cashier performance wrong: %', v_cashiers; END IF;

  -- Loan sale waiting row carries loan 20,000, 16,000 left after 4,000 off.
  SELECT o INTO v_waiting
    FROM public.pos_list_waiting_pickups(tenant, 'd6-cash', NULL) w,
         jsonb_array_elements(w->'orders') o
   WHERE o->>'sale_id' = 'd6-sale-1';
  IF v_waiting IS NULL
     OR (v_waiting->>'loan_minor_units')::bigint <> 20000
     OR (v_waiting->>'loan_available_minor_units')::bigint <> 16000 THEN
    RAISE EXCEPTION 'D6 waiting loan fields wrong: %', v_waiting;
  END IF;
END $$;


-- === final orders precede their historical takes and payments ===
DO $$
DECLARE
  t uuid := gen_random_uuid();
  owner_grant text := public.pos_actor_grant_hash(gen_random_uuid()::text);
  cashier_grant text := public.pos_actor_grant_hash(gen_random_uuid()::text);
  base jsonb;
  payload jsonb;
  n text;
  totals jsonb;
BEGIN
  INSERT INTO public.customers(id,name) VALUES(t,'Test shop');
  INSERT INTO public.pos_users(id,customer_id,username,role,pw_salt,pw_hash,active,permissions)
    VALUES ('e-owner',t,'eowner','OWNER','','',true,'[]'),
      ('e-cashier',t,'ecashier','CASHIER','','',true,'["bulk_orders"]');
  INSERT INTO public.actor_grants(grant_hash,customer_id,user_id,device_fingerprint,expires_at)
    VALUES(owner_grant,t,'e-owner','e-device',now()+interval '1 hour'),
      (cashier_grant,t,'e-cashier','e-device',now()+interval '1 hour');
  INSERT INTO public.shifts(id,customer_id,cashier_id,status,opening_cash_minor_units,device_id,opened_at)
    VALUES('e-shift',t,'e-owner','OPEN',0,'e-device',now());
  INSERT INTO public.stores(id,customer_id,name,created_at,updated_at)
    VALUES('e-store',t,'Store',now(),now());
  INSERT INTO public.pos_products(id,customer_id,name,code,unit,selling_price_minor_units,is_active,created_at,updated_at)
    VALUES('e-product',t,'Sugar','sugar','Piece',100,1,now(),now());
  INSERT INTO public.pos_customers(id,customer_id,name,created_at,updated_at)
    VALUES('e-customer',t,'Customer',now(),now());
  INSERT INTO public.bulk_customers(id,customer_id,pos_customer_id,added_by,created_at,updated_at)
    VALUES('e-bulk',t,'e-customer','e-owner',now(),now());
  FOREACH n IN ARRAY ARRAY['a','b','c','d'] LOOP
    base := jsonb_build_object('id','e-'||n,'customer_id','e-customer','store_id','e-store',
      'status','OPEN','created_at',now(),'updated_at',now(),
      'released_at',now(),'released_by',CASE WHEN n='d' THEN 'e-cashier' ELSE 'e-owner' END,
      'archived_at',CASE WHEN n='d' THEN now() END,
      'rest_moved_at',CASE WHEN n='b' THEN now() END);
    payload := jsonb_build_object('bulk_order',base,'lines',jsonb_build_array(
      jsonb_build_object('id','e-line-'||n,'order_id','e-'||n,'line_no',1,
        'product_id','e-product','product_name_snapshot','Sugar','unit_factor_milliunits',1000,
        'quantity_milliunits',100000,'list_price_minor_units',100,'unit_price_minor_units',100,
        'workers_price_minor_units',0,'cancelled_milliunits',CASE WHEN n IN ('a','c') THEN 4000 ELSE 0 END)));
    INSERT INTO public.sync_mirror(customer_id,entity_type,entity_id,operation,device_id,payload,actor_grant_hash,apply_status)
      VALUES(t,'bulk_order','e-'||n,'UPSERT','e-device',payload,
        CASE WHEN n='d' THEN cashier_grant ELSE owner_grant END,'PENDING');
  END LOOP;
  INSERT INTO public.sync_mirror(customer_id,entity_type,entity_id,operation,device_id,payload,actor_grant_hash,apply_status)
    SELECT t,'bulk_order_payment',id,'UPSERT','e-device',
      jsonb_build_object('bulk_order_payment',jsonb_build_object('id',id,'order_id',ord,
        'kind',kind,'method',method,'amount_minor_units',amount,'items_part_minor_units',amount,
        'workers_part_minor_units',0,'created_at',now())),
      owner_grant,'PENDING'
    FROM (VALUES ('e-pa','e-a','PAYMENT','BANK',10000::bigint),
      ('e-ra','e-a','REFUND','CASH',400::bigint),('e-pb','e-b','PAYMENT','BANK',3000::bigint)) x(id,ord,kind,method,amount);
  INSERT INTO public.sync_mirror(customer_id,entity_type,entity_id,operation,device_id,payload,actor_grant_hash,apply_status)
    VALUES(t,'bulk_order_take','e-take','UPSERT','e-device',
      jsonb_build_object('bulk_order_take',jsonb_build_object('id','e-take','order_id','e-c',
        'line_id','e-line-c','kind','LATER','quantity_milliunits',100000,'created_at',now())),
      owner_grant,'PENDING');
  PERFORM public.pos_sync_apply(t,500,'e-device');
  IF EXISTS(SELECT 1 FROM public.sync_mirror WHERE customer_id=t AND apply_status <> 'APPLIED') THEN
    RAISE EXCEPTION 'E9 rows were not applied: %', (SELECT jsonb_agg(jsonb_build_array(entity_type,entity_id,apply_status,apply_error)) FROM public.sync_mirror WHERE customer_id=t AND apply_status <> 'APPLIED');
  END IF;
  totals := public.pos_bulk_order_totals(t,'e-a');
  IF (totals->>'balance')::bigint <> 0 OR (totals->>'paid')::bigint <> 9600 THEN
    RAISE EXCEPTION 'E9 refund balance wrong: %',totals;
  END IF;
  totals := public.pos_bulk_order_totals(t,'e-b');
  IF (totals->>'balance')::bigint <> 0 OR (totals->>'paid')::bigint <> 3000 THEN
    RAISE EXCEPTION 'E9 moved balance wrong: %',totals;
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.bulk_order_takes WHERE customer_id=t AND id='e-take' AND quantity_milliunits=100000)
    OR NOT EXISTS(SELECT 1 FROM public.bulk_orders WHERE customer_id=t AND id='e-d' AND archived_at IS NOT NULL)
    THEN RAISE EXCEPTION 'E9 take or archive missing'; END IF;

  -- the activity log has one line per action, from sync and from the web.
  PERFORM public.pos_bulk_order_pay_core(t,'e-owner',
    (SELECT m.payload FROM public.sync_mirror m WHERE m.customer_id=t AND m.entity_id='e-pb'),true);
  IF (SELECT array_agg(a.action||'|'||a.details ORDER BY a.action,a.details) FROM public.pos_audit_logs a
      WHERE a.customer_id=t AND a.action LIKE 'FAKTUR%') IS DISTINCT FROM (
      SELECT array_agg(x ORDER BY x) FROM (
        SELECT 'FAKTUR_ARCHIVED|Saved faktur '||public.pos_faktur_sentence(t,'e-d')||' to history.' AS x
        UNION ALL SELECT 'FAKTUR_PAYMENT|Paid 100 Br on faktur '||public.pos_faktur_sentence(t,'e-a')||'.'
        UNION ALL SELECT 'FAKTUR_PAYMENT|Paid 30 Br on faktur '||public.pos_faktur_sentence(t,'e-b')||'.'
        UNION ALL SELECT 'FAKTUR_REST_MOVED|Moved rest on faktur '||public.pos_faktur_sentence(t,'e-b')||'.') y)
  THEN RAISE EXCEPTION 'C9 sync lines wrong: %', (SELECT jsonb_agg(a.action||'|'||a.details) FROM public.pos_audit_logs a WHERE a.customer_id=t); END IF;
  IF public.pos_faktur_sentence(t,'e-b') !~ '^F-[0-9]{5} for Customer$' THEN
    RAISE EXCEPTION 'C9 sentence wrong: %', public.pos_faktur_sentence(t,'e-b'); END IF;
  DELETE FROM public.pos_audit_logs WHERE customer_id=t;
  PERFORM public.pos_bulk_order_set_rest_moved(t,'e-owner','e-b',false);
  PERFORM public.pos_bulk_order_set_rest_moved(t,'e-owner','e-b',true);
  PERFORM public.pos_bulk_order_set_rest_moved(t,'e-owner','e-b',true);
  PERFORM public.pos_bulk_order_set_rest_moved(t,'e-owner','e-b',false);
  INSERT INTO public.bulk_order_takes(customer_id,id,order_id,line_id,kind,quantity_milliunits,created_by,created_at)
    VALUES(t,'e-web-take','e-b','e-line-b','TAKE',100000,'e-owner',now());
  PERFORM public.pos_bulk_order_archive(t,'e-owner','e-b');
  -- Money left on a faktur in history is only a note: nothing is paid on it.
  BEGIN
    PERFORM public.pos_faktur_pay(t,'e-owner','e-b',2000,0,false,'e-web-part');
    RAISE EXCEPTION 'paid in history';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE '%only a note%' THEN RAISE; END IF;
  END;
  IF (public.pos_report_bulk_orders(t, now() - interval '1 day', now() + interval '1 day')->>'unpaid_balance_minor_units')::bigint
     <> (SELECT COALESCE(SUM((f.totals->>'balance')::bigint),0) FROM public.pos_bulk_orders_full f
           WHERE f.customer_id=t AND f.body->>'archived_at' IS NULL AND f.checked_at >= now() - interval '1 day')
    THEN RAISE EXCEPTION 'history money counted as owed'; END IF;
  IF (SELECT array_agg(a.action||split_part(a.details,'for Customer',2) ORDER BY a.action,a.details)
      FROM public.pos_audit_logs a WHERE a.customer_id=t AND a.action LIKE 'FAKTUR%') IS DISTINCT FROM ARRAY[
      'FAKTUR_ARCHIVED to history.','FAKTUR_REST_MOVED: 70 Br.',
      'FAKTUR_REST_UNDONE: 70 Br.','FAKTUR_REST_UNDONE: 70 Br.']
  THEN RAISE EXCEPTION 'C9 web lines wrong: %', (SELECT jsonb_agg(a.action||'|'||a.details) FROM public.pos_audit_logs a WHERE a.customer_id=t); END IF;
  IF public.pos_format_br(-123456705) <> '-1,234,567.05 Br' OR public.pos_format_br(50) <> '0.50 Br' THEN
    RAISE EXCEPTION 'C9 money text wrong'; END IF;
  BEGIN
    UPDATE public.bulk_orders SET discount_on = NOT discount_on WHERE customer_id=t AND id='e-b';
    RAISE EXCEPTION 'discount switched on a faktur in history';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE '%prices stay%' THEN RAISE; END IF;
  END;

  SELECT m.payload INTO payload FROM public.sync_mirror m
    WHERE m.customer_id=t AND m.entity_type='bulk_order' AND m.entity_id='e-c';
  BEGIN
    PERFORM public.pos_bulk_order_save_core(t,'e-cashier',jsonb_set(payload,'{lines,0,unit_price_minor_units}','101'),true);
    RAISE EXCEPTION 'Cashier changed a released price';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM NOT LIKE '%owner%' THEN RAISE; END IF; END;
  BEGIN
    PERFORM public.pos_bulk_order_save_core(t,'e-cashier',jsonb_set(payload,'{bulk_order,rest_moved_at}',to_jsonb(now())),true);
    RAISE EXCEPTION 'Cashier moved the rest';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM NOT LIKE '%owner%' THEN RAISE; END IF; END;
  BEGIN
    PERFORM public.pos_bulk_order_set_rest_moved(t,'e-cashier','e-c',true);
    RAISE EXCEPTION 'Cashier moved the rest on the web';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM NOT LIKE '%owner%' THEN RAISE; END IF; END;
  UPDATE public.bulk_order_lines SET quantity_milliunits=1000,cancelled_milliunits=0,
    unit_price_minor_units=910000,workers_price_minor_units=2600 WHERE customer_id=t AND id='e-line-c';
  UPDATE public.bulk_orders SET front_balance_minor_units=20600 WHERE customer_id=t AND id='e-c';
  INSERT INTO public.bulk_order_payments(customer_id,id,order_id,kind,method,amount_minor_units,
      items_part_minor_units,workers_part_minor_units,created_by,created_at)
    VALUES(t,'e-math-1','e-c','PAYMENT','BANK',900000,900000,0,'e-owner',now());
  totals := public.pos_bulk_order_totals(t,'e-c');
  IF (totals->>'grand_total')::bigint <> 933200 OR (totals->>'balance')::bigint <> 33200
    OR (totals->>'items_paid')::bigint <> 900000 OR (totals->>'workers_paid')::bigint <> 0
    OR (totals->>'front_paid')::bigint <> 0 THEN RAISE EXCEPTION 'E1 first: %',totals; END IF;
  INSERT INTO public.bulk_order_payments(customer_id,id,order_id,kind,method,amount_minor_units,
      items_part_minor_units,workers_part_minor_units,created_by,created_at)
    VALUES(t,'e-math-2','e-c','PAYMENT','BANK',20000,17400,2600,'e-owner',now());
  totals := public.pos_bulk_order_totals(t,'e-c');
  IF (totals->>'items_paid')::bigint <> 910000 OR (totals->>'workers_paid')::bigint <> 2600
    OR (totals->>'front_paid')::bigint <> 7400 THEN RAISE EXCEPTION 'E1 second: %',totals; END IF;
  UPDATE public.bulk_orders SET rest_moved_at=now() WHERE customer_id=t AND id='e-c';
  IF (public.pos_bulk_order_totals(t,'e-c')->>'balance')::bigint <> 0 THEN RAISE EXCEPTION 'E1 moved'; END IF;
  UPDATE public.bulk_orders SET status='CANCELLED' WHERE customer_id=t AND id='e-c';
  IF (public.pos_bulk_order_totals(t,'e-c')->>'front_total')::bigint <> 0 THEN RAISE EXCEPTION 'E1 cancelled'; END IF;
END $$;

-- === new shop gets giveaway customer once via trigger ===
DO $$
DECLARE
  t uuid := gen_random_uuid();
  cnt int;
BEGIN
  INSERT INTO public.customers(id, name) VALUES (t, 'Test shop');
  SELECT count(*) INTO cnt FROM public.pos_customers
    WHERE customer_id = t AND id = 'giveaway' AND name = 'Home/Giveaway' AND deleted_at IS NULL;
  IF cnt <> 1 THEN
    RAISE EXCEPTION 'R8 expected 1 giveaway customer for new shop, got %', cnt;
  END IF;
END $$;

-- === product sync discount_price_minor_units ===
DO $$
DECLARE
  t uuid := gen_random_uuid();
  grant_hash text := public.pos_actor_grant_hash(gen_random_uuid()::text);
  v_disc bigint;
BEGIN
  INSERT INTO public.customers(id, name) VALUES (t, 'Test shop');
  INSERT INTO public.pos_users(id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('ef1-owner', t, 'ef1owner', 'OWNER', '', '', true, '[]');
  INSERT INTO public.actor_grants(grant_hash, customer_id, user_id, device_fingerprint, expires_at)
    VALUES (grant_hash, t, 'ef1-owner', 'ef1-dev', now() + interval '1 hour');
  -- 1) Create product with discount_price_minor_units = 4500
  INSERT INTO public.sync_mirror(customer_id, entity_type, entity_id, operation, device_id, payload, actor_grant_hash, apply_status)
    VALUES (t, 'product', 'ef1-p1', 'UPSERT', 'ef1-dev',
      jsonb_build_object('product', jsonb_build_object(
        'id', 'ef1-p1', 'name', 'Tea', 'code', 'TEA1', 'unit', 'Carton',
        'selling_price_minor_units', 5000, 'discount_price_minor_units', 4500,
        'bought_price_minor_units', 3000, 'is_active', 1,
        'created_at', now(), 'updated_at', now())),
      grant_hash, 'PENDING');
  PERFORM public.pos_sync_apply(t, 500, 'ef1-dev');
  SELECT discount_price_minor_units INTO v_disc FROM public.pos_products WHERE customer_id = t AND id = 'ef1-p1';
  IF v_disc IS DISTINCT FROM 4500 THEN
    RAISE EXCEPTION 'E-fix1 create discount wrong: %', v_disc;
  END IF;
  -- 2) Edit product updating discount_price_minor_units to 4200
  UPDATE public.sync_mirror SET apply_status = 'PENDING',
    payload = jsonb_build_object('product', jsonb_build_object(
      'id', 'ef1-p1', 'name', 'Tea', 'code', 'TEA1', 'unit', 'Carton',
      'selling_price_minor_units', 5000, 'discount_price_minor_units', 4200,
      'bought_price_minor_units', 3000, 'is_active', 1,
      'created_at', now(), 'updated_at', clock_timestamp() + interval '1 second'))
    WHERE customer_id = t AND entity_type = 'product' AND entity_id = 'ef1-p1';
  PERFORM public.pos_sync_apply(t, 500, 'ef1-dev');
  SELECT discount_price_minor_units INTO v_disc FROM public.pos_products WHERE customer_id = t AND id = 'ef1-p1';
  IF v_disc IS DISTINCT FROM 4200 THEN
    RAISE EXCEPTION 'E-fix1 edit discount wrong: %', v_disc;
  END IF;
  -- 3) Edit product WITHOUT discount_price_minor_units key: must keep 4200
  UPDATE public.sync_mirror SET apply_status = 'PENDING',
    payload = jsonb_build_object('product', jsonb_build_object(
      'id', 'ef1-p1', 'name', 'Tea Edited', 'code', 'TEA1', 'unit', 'Carton',
      'selling_price_minor_units', 5000,
      'bought_price_minor_units', 3000, 'is_active', 1,
      'created_at', now(), 'updated_at', clock_timestamp() + interval '2 seconds'))
    WHERE customer_id = t AND entity_type = 'product' AND entity_id = 'ef1-p1';
  PERFORM public.pos_sync_apply(t, 500, 'ef1-dev');
  SELECT discount_price_minor_units INTO v_disc FROM public.pos_products WHERE customer_id = t AND id = 'ef1-p1';
  IF v_disc IS DISTINCT FROM 4200 THEN
    RAISE EXCEPTION 'E-fix1 missing key wiped discount: %', v_disc;
  END IF;
  IF EXISTS (SELECT 1 FROM public.sync_mirror WHERE customer_id = t AND apply_status <> 'APPLIED') THEN
    RAISE EXCEPTION 'E-fix1 had non-APPLIED rows: %', (SELECT jsonb_agg(jsonb_build_array(entity_id, apply_status, apply_error)) FROM public.sync_mirror WHERE customer_id = t AND apply_status <> 'APPLIED');
  END IF;
END $$;

-- === TAKE/RETURN/LATER on CANCELLED faktur from sync ===
DO $$
DECLARE
  t uuid := gen_random_uuid();
  grant_hash text := public.pos_actor_grant_hash(gen_random_uuid()::text);
  v_order jsonb;
BEGIN
  INSERT INTO public.customers(id, name) VALUES (t, 'Test shop');
  INSERT INTO public.pos_users(id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('ef2-owner', t, 'ef2owner', 'OWNER', '', '', true, '[]');
  INSERT INTO public.actor_grants(grant_hash, customer_id, user_id, device_fingerprint, expires_at)
    VALUES (grant_hash, t, 'ef2-owner', 'ef2-dev', now() + interval '1 hour');
  INSERT INTO public.stores(id, customer_id, name, created_at, updated_at)
    VALUES ('ef2-store', t, 'Store', now(), now());
  INSERT INTO public.pos_products(id, customer_id, name, code, unit, selling_price_minor_units, is_active, created_at, updated_at)
    VALUES ('ef2-prod', t, 'Sugar', 'EF2S', 'Piece', 100, 1, now(), now());
  INSERT INTO public.pos_customers(id, customer_id, name, created_at, updated_at)
    VALUES ('ef2-cust', t, 'Customer', now(), now());
  INSERT INTO public.bulk_customers(id, customer_id, pos_customer_id, added_by, created_at, updated_at)
    VALUES ('ef2-bc', t, 'ef2-cust', 'ef2-owner', now(), now());
  v_order := jsonb_build_object(
    'bulk_order', jsonb_build_object(
      'id', 'ef2-ord', 'customer_id', 'ef2-cust', 'store_id', 'ef2-store',
      'status', 'CANCELLED', 'created_by', 'ef2-owner', 'created_at', now(), 'updated_at', now(),
      'released_at', now(), 'released_by', 'ef2-owner'),
    'lines', jsonb_build_array(jsonb_build_object(
      'id', 'ef2-line', 'order_id', 'ef2-ord', 'line_no', 1, 'product_id', 'ef2-prod',
      'product_name_snapshot', 'Sugar', 'unit_factor_milliunits', 1000,
      'quantity_milliunits', 10000, 'list_price_minor_units', 100,
      'unit_price_minor_units', 100, 'workers_price_minor_units', 0,
      'cancelled_milliunits', 10000, 'created_at', now(), 'updated_at', now())));
  INSERT INTO public.sync_mirror(customer_id, entity_type, entity_id, operation, device_id, payload, actor_grant_hash, apply_status)
    VALUES (t, 'bulk_order', 'ef2-ord', 'UPSERT', 'ef2-dev', v_order, grant_hash, 'PENDING'),
      (t, 'bulk_order_take', 'ef2-t1', 'UPSERT', 'ef2-dev',
        jsonb_build_object('bulk_order_take', jsonb_build_object('id', 'ef2-t1', 'order_id', 'ef2-ord',
          'line_id', 'ef2-line', 'kind', 'TAKE', 'quantity_milliunits', 5000, 'created_at', now())),
        grant_hash, 'PENDING'),
      (t, 'bulk_order_take', 'ef2-t2', 'UPSERT', 'ef2-dev',
        jsonb_build_object('bulk_order_take', jsonb_build_object('id', 'ef2-t2', 'order_id', 'ef2-ord',
          'line_id', 'ef2-line', 'kind', 'RETURN', 'quantity_milliunits', 5000, 'created_at', now())),
        grant_hash, 'PENDING');
  PERFORM public.pos_sync_apply(t, 500, 'ef2-dev');
  IF EXISTS (SELECT 1 FROM public.sync_mirror WHERE customer_id = t AND apply_status <> 'APPLIED') THEN
    RAISE EXCEPTION 'E-fix2b sync rows rejected: %', (SELECT jsonb_agg(jsonb_build_array(entity_type, entity_id, apply_status, apply_error)) FROM public.sync_mirror WHERE customer_id = t AND apply_status <> 'APPLIED');
  END IF;
  -- Web call (p_from_sync = false) must still refuse TAKE on a CANCELLED faktur.
  BEGIN
    PERFORM public.pos_bulk_order_take_core(t, 'ef2-owner',
      jsonb_build_object('bulk_order_take', jsonb_build_object('id', 'ef2-t3', 'order_id', 'ef2-ord',
        'line_id', 'ef2-line', 'kind', 'TAKE', 'quantity_milliunits', 1000, 'created_at', now())),
      false);
    RAISE EXCEPTION 'E-fix2b web call accepted TAKE on CANCELLED faktur';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%not open%' THEN RAISE; END IF;
  END;
END $$;

-- === a giveaway may be paid something on top, only a loan is refused ===
DO $$
DECLARE
  t uuid := gen_random_uuid();
  v_code text := 'R6R5-' || substr(t::text, 1, 8);
  grant_hash text := public.pos_actor_grant_hash(gen_random_uuid()::text);
BEGIN
  INSERT INTO public.customers(id, name) VALUES (t, 'Test shop');
  INSERT INTO public.licenses(activation_code, customer_id, seat_limit) VALUES (v_code, t, 5);
  INSERT INTO public.device_registrations(activation_code, device_fingerprint, device_name) VALUES (v_code, 'fp-r6r5', 'till r6r5');
  INSERT INTO public.pos_users(id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('r6r5-owner', t, 'r6r5owner', 'OWNER', '', '', true, '[]');
  INSERT INTO public.actor_grants(grant_hash, customer_id, user_id, device_fingerprint, expires_at)
    VALUES (grant_hash, t, 'r6r5-owner', 'fp-r6r5', now() + interval '1 hour');
  INSERT INTO public.shifts(id, customer_id, cashier_id, status, opening_cash_minor_units, device_id, opened_at)
    VALUES ('r6r5-shift', t, 'r6r5-owner', 'OPEN', 0, 'fp-r6r5', now());
  INSERT INTO public.stores(id, customer_id, name, pos_direct_deduction, created_at, updated_at)
    VALUES ('r6r5-store', t, 'Store', true, now(), now());
  INSERT INTO public.pos_products(id, customer_id, name, code, unit, selling_price_minor_units, is_active, created_at, updated_at)
    VALUES ('r6r5-prod', t, 'Sugar', 'R6R5S', 'Piece', 1000, 1, now(), now());
  INSERT INTO public.store_inventory(id, customer_id, store_id, product_id, on_hand_milliunits, reorder_milliunits, created_at, updated_at)
    VALUES ('r6r5-stock', t, 'r6r5-store', 'r6r5-prod', 10000, 0, now(), now());
  -- 1) A loan on a giveaway must be rejected with the giveaway message
  INSERT INTO public.sync_mirror(customer_id, entity_type, entity_id, operation, device_id, payload, actor_grant_hash, apply_status)
    VALUES (t, 'sale', 'r6r5-s1', 'UPSERT', 'fp-r6r5',
      jsonb_build_object(
        'sale', jsonb_build_object('id', 'r6r5-s1', 'receipt_number', 'R6R5-1', 'customer_id', 'giveaway',
          'total_minor_units', 500, 'amount_paid_minor_units', 0, 'payment_method', 'LOAN', 'collect_later', false),
        'items', jsonb_build_array(jsonb_build_object('id', 'r6r5-i1', 'product_id', 'r6r5-prod',
          'stock_store_id', 'r6r5-store', 'product_name_snapshot', 'Sugar', 'quantity_text', '1',
          'billing_quantity_milliunits', 1000, 'unit_factor_milliunits', 1000,
          'unit_price_snapshot_minor_units', 500, 'line_total_minor_units', 500, 'notes', 'family')),
        'payments', jsonb_build_array(jsonb_build_object('id', 'r6r5-p1', 'method', 'LOAN', 'amount_minor_units', 500))),
      grant_hash, 'PENDING');
  -- 2) 700 paid into a bank for 1 sugar whose shelf price is 1000 is taken
  INSERT INTO public.sync_mirror(customer_id, entity_type, entity_id, operation, device_id, payload, actor_grant_hash, apply_status)
    VALUES (t, 'sale', 'r6r5-s2', 'UPSERT', 'fp-r6r5',
      jsonb_build_object(
        'sale', jsonb_build_object('id', 'r6r5-s2', 'receipt_number', 'R6R5-2', 'customer_id', 'giveaway',
          'total_minor_units', 700, 'amount_paid_minor_units', 700, 'payment_method', 'BANK', 'collect_later', false),
        'items', jsonb_build_array(jsonb_build_object('id', 'r6r5-i2', 'product_id', 'r6r5-prod',
          'stock_store_id', 'r6r5-store', 'product_name_snapshot', 'Sugar', 'quantity_text', '1',
          'billing_quantity_milliunits', 1000, 'unit_factor_milliunits', 1000,
          'unit_price_snapshot_minor_units', 700, 'line_total_minor_units', 700, 'notes', 'family')),
        'payments', jsonb_build_array(jsonb_build_object('id', 'r6r5-p2', 'method', 'BANK', 'amount_minor_units', 700, 'bank_name', ' CBE '))),
      grant_hash, 'PENDING');
  PERFORM public.pos_sync_apply(t, 500, 'fp-r6r5');
  IF NOT EXISTS (SELECT 1 FROM public.sync_mirror WHERE customer_id = t AND entity_id = 'r6r5-s1'
      AND apply_status = 'REJECTED' AND apply_error LIKE '%Home/Giveaway%') THEN
    RAISE EXCEPTION 'R5 a giveaway loan was not rejected with giveaway message';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.sales s JOIN public.sale_payments p
      ON p.customer_id = s.customer_id AND p.sale_id = s.id
      WHERE s.customer_id = t AND s.id = 'r6r5-s2' AND s.total_minor_units = 700
        AND p.method = 'BANK' AND p.amount_minor_units = 700 AND p.bank_name = 'CBE') THEN
    RAISE EXCEPTION 'R5 a paid giveaway was not taken: %', (SELECT apply_error FROM public.sync_mirror
      WHERE customer_id = t AND entity_id = 'r6r5-s2');
  END IF;
END $$;

-- === web new item discount (single & multi create) ===
DO $$
DECLARE
  t uuid := gen_random_uuid();
  v_disc bigint;
BEGIN
  INSERT INTO public.customers(id, name) VALUES (t, 'Test shop');
  INSERT INTO public.pos_users(id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('ef5-owner', t, 'ef5owner', 'OWNER', '', '', true, '[]');
  INSERT INTO public.stores(id, customer_id, name, created_at, updated_at)
    VALUES ('ef5-store', t, 'Store', now(), now());

  -- 1) pos_create_inventory_product: discount stored
  PERFORM public.pos_create_inventory_product(t, 'ef5-owner',
    jsonb_build_object('id', 'ef5-p1', 'name', 'Oil', 'unit', 'Carton',
      'selling_price_minor_units', 5000, 'discount_price_minor_units', 4500,
      'bought_price_minor_units', 3000),
    'ef5-store', 10000, 0);
  SELECT discount_price_minor_units INTO v_disc FROM public.pos_products WHERE customer_id = t AND id = 'ef5-p1';
  IF v_disc IS DISTINCT FROM 4500 THEN
    RAISE EXCEPTION 'E-fix5 single create discount wrong: %', v_disc;
  END IF;

  -- 2) pos_create_inventory_product: omitted stays NULL
  PERFORM public.pos_create_inventory_product(t, 'ef5-owner',
    jsonb_build_object('id', 'ef5-p2', 'name', 'Salt', 'unit', 'Carton',
      'selling_price_minor_units', 2000, 'bought_price_minor_units', 1000),
    'ef5-store', 10000, 0);
  SELECT discount_price_minor_units INTO v_disc FROM public.pos_products WHERE customer_id = t AND id = 'ef5-p2';
  IF v_disc IS NOT NULL THEN
    RAISE EXCEPTION 'E-fix5 single create omitted discount not NULL: %', v_disc;
  END IF;

  -- 3) pos_create_inventory_product: above selling price refused
  BEGIN
    PERFORM public.pos_create_inventory_product(t, 'ef5-owner',
      jsonb_build_object('id', 'ef5-p3', 'name', 'Bad', 'unit', 'Carton',
        'selling_price_minor_units', 2000, 'discount_price_minor_units', 2500,
        'bought_price_minor_units', 1000),
      'ef5-store', 10000, 0);
    RAISE EXCEPTION 'E-fix5 single create accepted discount above selling price';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%Discount cannot be above%' THEN RAISE; END IF;
  END;

  -- 4) pos_create_inventory_product_multi: discount stored
  PERFORM public.pos_create_inventory_product_multi(t, 'ef5-owner',
    jsonb_build_object('id', 'ef5-p4', 'name', 'Rice', 'unit', 'Carton',
      'selling_price_minor_units', 6000, 'discount_price_minor_units', 5400,
      'bought_price_minor_units', 4000),
    jsonb_build_array(jsonb_build_object('store_id', 'ef5-store', 'on_hand_milliunits', 5000, 'reorder_milliunits', 0)));
  SELECT discount_price_minor_units INTO v_disc FROM public.pos_products WHERE customer_id = t AND id = 'ef5-p4';
  IF v_disc IS DISTINCT FROM 5400 THEN
    RAISE EXCEPTION 'E-fix5 multi create discount wrong: %', v_disc;
  END IF;

  -- 5) pos_create_inventory_product_multi: omitted stays NULL
  PERFORM public.pos_create_inventory_product_multi(t, 'ef5-owner',
    jsonb_build_object('id', 'ef5-p5', 'name', 'Flour', 'unit', 'Carton',
      'selling_price_minor_units', 3000, 'bought_price_minor_units', 2000),
    jsonb_build_array(jsonb_build_object('store_id', 'ef5-store', 'on_hand_milliunits', 5000, 'reorder_milliunits', 0)));
  SELECT discount_price_minor_units INTO v_disc FROM public.pos_products WHERE customer_id = t AND id = 'ef5-p5';
  IF v_disc IS NOT NULL THEN
    RAISE EXCEPTION 'E-fix5 multi create omitted discount not NULL: %', v_disc;
  END IF;

  -- 6) pos_create_inventory_product_multi: above selling price refused
  BEGIN
    PERFORM public.pos_create_inventory_product_multi(t, 'ef5-owner',
      jsonb_build_object('id', 'ef5-p6', 'name', 'BadMulti', 'unit', 'Carton',
        'selling_price_minor_units', 3000, 'discount_price_minor_units', 3500,
        'bought_price_minor_units', 2000),
      jsonb_build_array(jsonb_build_object('store_id', 'ef5-store', 'on_hand_milliunits', 5000, 'reorder_milliunits', 0)));
    RAISE EXCEPTION 'E-fix5 multi create accepted discount above selling price';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%Discount cannot be above%' THEN RAISE; END IF;
  END;
END $$;

-- === Home/Giveaway guards on every server path ===
DO $$
DECLARE
  t uuid := gen_random_uuid();
  g text := public.pos_actor_grant_hash(gen_random_uuid()::text);
  r text;
BEGIN
  INSERT INTO public.customers(id, name) VALUES (t, 'Test shop');
  INSERT INTO public.pos_users(id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('c8-owner', t, 'c8owner', 'OWNER', '', '', true, '[]');
  INSERT INTO public.actor_grants(grant_hash, customer_id, user_id, device_fingerprint, expires_at)
    VALUES (g, t, 'c8-owner', 'c8-device', now() + interval '1 hour');
  INSERT INTO public.shifts(id, customer_id, cashier_id, status, opening_cash_minor_units, device_id, opened_at)
    VALUES ('c8-shift', t, 'c8-owner', 'OPEN', 0, 'c8-device', now());
  INSERT INTO public.stores(id, customer_id, name, pos_direct_deduction, created_at, updated_at)
    VALUES ('c8-store', t, 'Store', true, now(), now());
  INSERT INTO public.pos_products(id, customer_id, name, code, unit, selling_price_minor_units, is_active, created_at, updated_at)
    VALUES ('c8-prod', t, 'Zeyt', 'C8Z', 'Carton', 1000, 1, now(), now());
  INSERT INTO public.store_inventory(id, customer_id, store_id, product_id, on_hand_milliunits, reorder_milliunits, created_at, updated_at)
    VALUES ('c8-stock', t, 'c8-store', 'c8-prod', 100000, 0, now(), now());
  PERFORM public.pos_create_sale(t, 'c8-owner', 'c8-device', 'c8-shift', 'C8-1',
    jsonb_build_array(jsonb_build_object('id', 'c8-li-1', 'product_id', 'c8-prod', 'stock_store_id', 'c8-store',
      'product_name_snapshot', 'Zeyt', 'unit_price_snapshot_minor_units', 1000, 'quantity_text', '2',
      'billing_quantity_milliunits', 2000, 'unit_factor_milliunits', 1000, 'line_total_minor_units', 2000)),
    'CASH', 0::bigint, 2000::bigint, 'X', 'c8-sale',
    jsonb_build_array(jsonb_build_object('id', 'c8-p', 'method', 'CASH', 'amount_minor_units', 2000)), NULL, true, NULL);
  PERFORM public.pos_create_sale(t, 'c8-owner', 'c8-device', 'c8-shift', 'C8-2',
    jsonb_build_array(jsonb_build_object('id', 'c8-li-2', 'product_id', 'c8-prod', 'stock_store_id', 'c8-store',
      'product_name_snapshot', 'Zeyt', 'unit_price_snapshot_minor_units', 0, 'quantity_text', '2',
      'billing_quantity_milliunits', 2000, 'unit_factor_milliunits', 1000, 'line_total_minor_units', 0, 'notes', 'home')),
    'CASH', 0::bigint, 0::bigint, 'Home/Giveaway', 'c8-gift', '[]'::jsonb, 'giveaway', false, NULL);
  -- Web and sync edits both go through pos_sale_edit_apply_core.
  FOREACH r IN ARRAY ARRAY[
    '{"sale_id":"c8-gift","revision_id":"c8-r1","revision_no":1,"lines":[{"product_id":"c8-prod","quantity_milliunits":2000,"unit_price_minor_units":1000}],"payments":[{"method":"LOAN","amount_minor_units":2000}]}',
    '{"sale_id":"c8-gift","revision_id":"c8-r2","revision_no":1,"lines":[{"product_id":"c8-prod","quantity_milliunits":2000,"unit_price_minor_units":1000}],"payments":[{"method":"CASH","amount_minor_units":2000}]}',
    '{"sale_id":"c8-sale","revision_id":"c8-r3","revision_no":1,"lines":[{"product_id":"c8-prod","quantity_milliunits":2000,"unit_price_minor_units":0}],"payments":[]}']
  LOOP
    BEGIN
      PERFORM public.pos_sale_edit_apply_core(t, 'c8-owner', r::jsonb);
      RAISE EXCEPTION 'C8 edit accepted: %', r;
    EXCEPTION WHEN OTHERS THEN IF SQLERRM NOT LIKE '%Home/Giveaway%' THEN RAISE; END IF; END;
    INSERT INTO public.sync_mirror(customer_id, entity_type, entity_id, operation, device_id, payload, actor_grant_hash, apply_status)
      VALUES (t, 'sale_edit', r::jsonb->>'revision_id', 'UPSERT', 'c8-device', r::jsonb, g, 'PENDING');
  END LOOP;
  -- The faktur list refuses both fixed customers from sync.
  INSERT INTO public.sync_mirror(customer_id, entity_type, entity_id, operation, device_id, payload, actor_grant_hash, apply_status)
    SELECT t, 'bulk_customer', 'c8-' || c, 'UPSERT', 'c8-device', jsonb_build_object('bulk_customer',
      jsonb_build_object('id', 'c8-' || c, 'customer_id', c, 'created_at', now(), 'updated_at', now())), g, 'PENDING'
    FROM unnest(ARRAY['walk-in', 'giveaway']) c;
  PERFORM public.pos_sync_apply(t, 500, 'c8-device');
  IF (SELECT count(*) FROM public.sync_mirror WHERE customer_id = t AND apply_status = 'REJECTED'
        AND apply_error LIKE '%Home/Giveaway%') <> 5 THEN
    RAISE EXCEPTION 'C8 sync paths: %', (SELECT jsonb_agg(jsonb_build_array(entity_id, apply_status, apply_error))
      FROM public.sync_mirror WHERE customer_id = t);
  END IF;
  -- A swap may not create a free line.
  BEGIN
    PERFORM public.pos_swap_collect_later(t, 'c8-owner', 'c8-sale',
      '[{"sale_item_id":"c8-li-1","quantity_milliunits":1000}]'::jsonb,
      '{"sale":{"id":"c8-new","receipt_number":"C8-3","shift_id":"c8-shift","customer_name":"X","collect_later":true},"items":[{"id":"c8-li-3","product_id":"c8-prod","unit_price_snapshot_minor_units":0,"billing_quantity_milliunits":1000}],"payments":[]}'::jsonb, NULL);
    RAISE EXCEPTION 'C8 swap accepted a free line';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM NOT LIKE '%Only Home/Giveaway%' THEN RAISE; END IF; END;
  IF EXISTS (SELECT 1 FROM public.sale_pickups WHERE customer_id = t AND kind = 'CANCEL')
     OR (SELECT sum(edit_count) FROM public.sales WHERE customer_id = t) <> 0 THEN
    RAISE EXCEPTION 'C8 a refused change left something behind';
  END IF;
  -- A normal price edit still works.
  PERFORM public.pos_sale_edit_apply_core(t, 'c8-owner',
    '{"sale_id":"c8-sale","revision_id":"c8-ok","revision_no":1,"lines":[{"id":"c8-li-1","product_id":"c8-prod","quantity_milliunits":2000,"unit_price_minor_units":900}],"payments":[{"method":"CASH","amount_minor_units":1800}]}'::jsonb);
END $$;

-- === H: M13 purchase void ===
DO $test$
DECLARE
  t uuid := gen_random_uuid();
  g text := public.pos_actor_grant_hash(gen_random_uuid()::text);
  r jsonb;
  ok boolean;
BEGIN
  INSERT INTO public.customers (id, name) VALUES (t, 'Test shop');
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('h-owner', t, 'howner', 'OWNER', '', '', true, '[]'),
           ('h-sara', t, 'hsara', 'CASHIER', '', '', true, '["inventory"]'),
           ('h-till', t, 'htill', 'CASHIER', '', '', true, '["pos"]');
  INSERT INTO public.stores (id, customer_id, name, created_at, updated_at)
    VALUES ('h-store', t, 'Main', now(), now());
  INSERT INTO public.pos_products
    (id, customer_id, name, code, unit, selling_price_minor_units,
     workers_price_minor_units, avg_cost_mm, is_active, created_at, updated_at)
    VALUES ('h-prod', t, 'Sugar', 'HS', 'Kg', 200, 10, 50000, 1, now(), now());
  INSERT INTO public.store_inventory
    (id, customer_id, store_id, product_id, on_hand_milliunits,
     reorder_milliunits, created_at, updated_at)
    VALUES ('h-stock', t, 'h-store', 'h-prod', 20000, 0, now(), now());

  -- Old 20 at 0.50, buy 80 at 1.00.
  PERFORM public.pos_apply_direct_purchase(t, 'h-buy', jsonb_build_object(
    'direct_purchase', jsonb_build_object('store_id', 'h-store',
      'payment_method', 'CASH', 'status', 'POSTED',
      'purchased_at', now() - interval '1 hour', 'created_at', now() - interval '1 hour'),
    'direct_purchase_lines', jsonb_build_array(jsonb_build_object(
      'id', 'h-line', 'line_no', 1, 'product_id', 'h-prod',
      'product_name', 'Sugar', 'unit', 'Kg', 'quantity_milliunits', 80000,
      'unit_cost_minor_units', 100, 'unit_factor_milliunits', 1000)),
    'stock_operation', jsonb_build_object('id', 'dp-h-buy',
      'kind', 'PURCHASE_RECEIPT', 'status', 'POSTED', 'store_id', 'h-store',
      'created_at', now(), 'posted_at', now()),
    'stock_movements', jsonb_build_array(jsonb_build_object(
      'id', 'dp-h-buy:mv:0', 'operation_id', 'dp-h-buy',
      'kind', 'PURCHASE_RECEIPT', 'store_id', 'h-store', 'product_id', 'h-prod',
      'quantity_milliunits', 80000, 'unit_cost_mm', 100000,
      'occurred_at', now(), 'created_at', now()))), 'h-sara');
  IF (SELECT avg_cost_mm FROM public.pos_products WHERE customer_id = t) <> 90000
     OR (SELECT SUM(amount_minor_units) FROM public.workers_pay_entries WHERE customer_id = t) <> 800
     OR public.pos_last_purchase_cost_mm(t, 'h-prod') <> 100000 THEN
    RAISE EXCEPTION 'H: the purchase did not set the starting numbers';
  END IF;

  -- The sync branch: deferred until the purchase is there, then PENDING only.
  INSERT INTO public.actor_grants (grant_hash, customer_id, user_id, device_fingerprint, expires_at)
    VALUES (g, t, 'h-sara', 'h-dev', now() + interval '1 hour');
  INSERT INTO public.sync_mirror (customer_id, entity_type, entity_id, operation,
      device_id, payload, actor_grant_hash, apply_status)
    VALUES (t, 'purchase_void_request', 'h-req0', 'UPSERT', 'h-dev',
      '{"purchase_void_request":{"purchase_id":"not-yet","reason":"x"}}', g, 'PENDING'),
     (t, 'purchase_void_request', 'h-req1', 'UPSERT', 'h-dev', jsonb_build_object(
      'purchase_void_request', jsonb_build_object('purchase_id', 'h-buy',
        'reason', 'entered twice', 'requested_by', 'h-owner',
        'void_status', 'APPROVED', 'requested_at', now() - interval '10 minutes')), g, 'PENDING');
  PERFORM public.pos_sync_apply(t, 500, 'h-dev');
  IF (SELECT apply_status || COALESCE(apply_error, '') FROM public.sync_mirror
      WHERE customer_id = t AND entity_id = 'h-req0') NOT LIKE 'PENDINGDEFERRED%' THEN
    RAISE EXCEPTION 'H: a request before its purchase must wait';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.direct_purchases WHERE customer_id = t
      AND id = 'h-buy' AND status = 'POSTED' AND void_status = 'PENDING'
      AND void_request_id = 'h-req1' AND void_requested_by = 'h-sara') THEN
    RAISE EXCEPTION 'H: the pushed request must only wait, as its real sender (%)',
      (SELECT apply_error FROM public.sync_mirror WHERE customer_id = t AND entity_id = 'h-req1');
  END IF;

  -- While it waits: no edit, no cashier decision.
  ok := false;
  BEGIN PERFORM public.pos_purchase_edit_core(t, 'h-owner',
    '{"revision_id":"h-rev","purchase_id":"h-buy","revision_no":1,"lines":[]}');
  EXCEPTION WHEN OTHERS THEN ok := SQLERRM LIKE 'A void is waiting%'; END;
  IF NOT ok THEN RAISE EXCEPTION 'H: an edit must wait for the void'; END IF;
  ok := false;
  BEGIN PERFORM public.pos_purchase_void_decide(t, 'h-sara', 'h-req1', true);
  EXCEPTION WHEN OTHERS THEN ok := SQLERRM LIKE 'Only an active owner%'; END;
  IF NOT ok THEN RAISE EXCEPTION 'H: a cashier cannot approve'; END IF;

  -- Reject keeps every number; an old copy of the request cannot reopen it.
  PERFORM public.pos_purchase_void_decide(t, 'h-owner', 'h-req1', false);
  PERFORM public.pos_purchase_void_request(t, 'h-sara', 'h-req1', 'h-buy', 'entered twice', now());
  -- A device that asked too late skipped the row while it waited to ask, and
  -- again while it waited for a lost answer: it gets the row both times.
  INSERT INTO public.sync_mirror (customer_id, entity_type, entity_id, operation,
      device_id, payload, actor_grant_hash, apply_status)
    VALUES (t, 'purchase_void_request', 'h-req2', 'UPSERT', 'h-dev', jsonb_build_object(
      'purchase_void_request', jsonb_build_object('purchase_id', 'h-buy',
        'reason', 'twice', 'requested_by', 'h-owner', 'void_status', 'PENDING',
        'requested_at', now() - interval '20 minutes')), g, 'PENDING');
  FOR i IN 1..2 LOOP
    SET LOCAL session_replication_role = replica;
    UPDATE public.direct_purchases SET received_at = '2020-01-01' WHERE customer_id = t;
    SET LOCAL session_replication_role = origin;
    IF i = 1 THEN
      PERFORM public.pos_sync_apply(t, 500, 'h-dev');
    ELSE
      UPDATE public.sync_mirror SET received_at = now() + interval '1 second'
        WHERE customer_id = t AND entity_id = 'h-req2';
    END IF;
    IF (SELECT received_at FROM public.direct_purchases WHERE customer_id = t
        AND id = 'h-buy') <> now() THEN
      RAISE EXCEPTION 'H: a late request must send the purchase again (%)', i;
    END IF;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM public.direct_purchases WHERE customer_id = t
      AND id = 'h-buy' AND status = 'POSTED' AND void_status = 'REJECTED')
     OR (SELECT on_hand_milliunits FROM public.store_inventory WHERE customer_id = t) <> 100000
     OR (SELECT avg_cost_mm FROM public.pos_products WHERE customer_id = t) <> 90000 THEN
    RAISE EXCEPTION 'H: reject changed something';
  END IF;

  -- 90 sold: blocked, and the sale is named.
  INSERT INTO public.shifts (id, customer_id, cashier_id, status,
      opening_cash_minor_units, device_id, opened_at)
    VALUES ('h-shift', t, 'h-owner', 'OPEN', 0, 'h-dev', now());
  INSERT INTO public.sales (id, customer_id, receipt_number, cashier_id, device_id, shift_id, status,
      payment_method, subtotal_minor_units, discount_minor_units,
      total_minor_units, amount_paid_minor_units, change_minor_units, created_at)
    VALUES ('h-sale', t, 'H-1', 'h-owner', 'h-dev', 'h-shift', 'COMPLETED',
      'CASH', 18000, 0, 18000, 18000, 0, now());
  INSERT INTO public.sale_items (id, customer_id, sale_id, product_id, stock_store_id,
      product_name_snapshot, unit_price_snapshot_minor_units, quantity_text,
      billing_quantity_milliunits, unit_factor_milliunits, line_total_minor_units)
    VALUES ('h-item', t, 'h-sale', 'h-prod', 'h-store', 'Sugar', 200, '90 Kg',
      90000, 1000, 18000);
  PERFORM public.pos_apply_stock_operation(t, 'h-out', jsonb_build_object(
    'stock_operation', jsonb_build_object('kind', 'ADJUSTMENT', 'status', 'POSTED',
      'store_id', 'h-store', 'created_at', now(), 'posted_at', now()),
    'stocktake_lines', '[]'::jsonb,
    'stock_movements', jsonb_build_array(jsonb_build_object('id', 'h-out:mv:1',
      'operation_id', 'h-out', 'kind', 'ADJUSTMENT_OUT', 'store_id', 'h-store',
      'product_id', 'h-prod', 'quantity_milliunits', 90000,
      'occurred_at', now(), 'created_at', now()))), 'h-owner');
  r := public.pos_purchase_void_check(t, 'h-buy');
  IF r->'takers'->0->>'id' <> 'h-sale'
     OR (r->'takers'->0->>'quantity_milliunits')::bigint <> 90000
     OR jsonb_array_length(r->'takers') <> 1 THEN
    RAISE EXCEPTION 'H: the sale in the way is not named: %', r;
  END IF;
  ok := false;
  BEGIN PERFORM public.pos_purchase_void_core(t, 'h-owner', 'h-buy', 'wrong store');
  EXCEPTION WHEN OTHERS THEN ok := SQLERRM LIKE '%Some of its Sugar is already sold.'; END;
  IF NOT ok THEN RAISE EXCEPTION 'H: a short purchase must be blocked'; END IF;

  -- The sale is voided: allowed, once.
  UPDATE public.sales SET status = 'VOIDED' WHERE customer_id = t AND id = 'h-sale';
  PERFORM public.pos_apply_stock_operation(t, 'h-in', jsonb_build_object(
    'stock_operation', jsonb_build_object('kind', 'ADJUSTMENT', 'status', 'POSTED',
      'store_id', 'h-store', 'created_at', now(), 'posted_at', now()),
    'stocktake_lines', '[]'::jsonb,
    'stock_movements', jsonb_build_array(jsonb_build_object('id', 'h-in:mv:1',
      'operation_id', 'h-in', 'kind', 'ADJUSTMENT_IN', 'store_id', 'h-store',
      'product_id', 'h-prod', 'quantity_milliunits', 90000,
      'occurred_at', now(), 'created_at', now()))), 'h-owner');
  ok := false;
  BEGIN PERFORM public.pos_purchase_void_core(t, 'h-owner', 'h-buy', 'wrong store', 3);
  EXCEPTION WHEN OTHERS THEN ok := SQLERRM LIKE 'This purchase was changed%'; END;
  IF NOT ok THEN RAISE EXCEPTION 'H: a stale edit count must be refused'; END IF;
  PERFORM public.pos_purchase_void_core(t, 'h-owner', 'h-buy', 'wrong store', 0);
  r := public.pos_purchase_void_core(t, 'h-owner', 'h-buy', 'wrong store', 0);
  IF NOT (r->>'replay')::boolean
     OR (SELECT on_hand_milliunits FROM public.store_inventory WHERE customer_id = t) <> 20000
     OR (SELECT avg_cost_mm FROM public.pos_products WHERE customer_id = t) <> 50000
     OR (SELECT SUM(amount_minor_units) FROM public.workers_pay_entries WHERE customer_id = t) <> 0
     OR NOT EXISTS (SELECT 1 FROM public.workers_pay_entries WHERE customer_id = t
          AND id = 'wp:pvoid:h-buy' AND amount_minor_units = -800)
     OR (SELECT count(*) FROM public.stock_movements WHERE customer_id = t
          AND id = 'pv-h-buy:mv:1' AND kind = 'ADJUSTMENT_OUT'
          AND quantity_milliunits = 80000 AND unit_cost_mm = 90000) <> 1
     OR (SELECT count(*) FROM public.pos_audit_logs WHERE customer_id = t
          AND action = 'PURCHASE_VOIDED') <> 1 THEN
    RAISE EXCEPTION 'H: the void left wrong numbers';
  END IF;
  -- No history is left for the hint, and the fallback has no bought price.
  IF public.pos_last_purchase_cost_mm(t, 'h-prod') IS NOT NULL THEN
    RAISE EXCEPTION 'H: the last-cost hint still reads the voided purchase';
  END IF;
  ok := false;
  BEGIN PERFORM public.pos_purchase_edit_core(t, 'h-owner',
    '{"revision_id":"h-rev","purchase_id":"h-buy","revision_no":1,"lines":[]}');
  EXCEPTION WHEN OTHERS THEN ok := SQLERRM LIKE '%voided and cannot be edited%'; END;
  IF NOT ok THEN RAISE EXCEPTION 'H: a voided purchase cannot be edited'; END IF;
  RAISE NOTICE 'H purchase void ok';
END $test$;

-- the outbox of the scripted day in shop_day_reconcile_test.dart (written by
-- UPDATE_SHOP_DAY=1), pushed in one go after the register was closed. The
-- server must take every row and end with the same numbers as the tablet.
\set day `cat backend/supabase/tests/shop_day.json`
CREATE TEMP TABLE r6_day ON COMMIT DROP AS
  SELECT e.value AS entry, e.ordinality AS n
  FROM jsonb_array_elements(:'day'::jsonb) WITH ORDINALITY e;
DO $test$
DECLARE
  t uuid := gen_random_uuid();
  g jsonb;
  e record;
  tot jsonb;
  pnl jsonb;
  a timestamptz;
  z timestamptz;
  round int;
BEGIN
  SELECT min((entry->'payload'->'sale'->>'created_at')::timestamptz) - interval '1 day',
         min((entry->'payload'->'sale'->>'created_at')::timestamptz) + interval '1 day'
    INTO a, z FROM r6_day;
  UPDATE public.pos_cost_tracking SET started_at = a;
  INSERT INTO public.customers (id, name) VALUES (t, 'Test shop');
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions) VALUES
    ('owner-1', t, 'owner', 'OWNER', '', '', true, '[]'),
    ('cashier-1', t, 'sara', 'CASHIER', '', '', true,
     '["pos","bulk_orders","bulk_orders_take","pickups"]');
  g := jsonb_build_object(
    'owner-1', public.pos_actor_grant_hash(gen_random_uuid()::text),
    'cashier-1', public.pos_actor_grant_hash(gen_random_uuid()::text));
  INSERT INTO public.actor_grants
    (grant_hash, customer_id, user_id, device_fingerprint, expires_at)
    SELECT value, t, key, 'day-device', now() + interval '1 hour'
    FROM jsonb_each_text(g);
  INSERT INTO public.stores (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
    VALUES ('store-1', t, 'Main', true, a, a);
  INSERT INTO public.pos_products
    (id, customer_id, name, code, unit, selling_price_minor_units,
     bought_price_minor_units, workers_price_minor_units, discount_price_minor_units,
     avg_cost_mm, is_active, created_at, updated_at)
    SELECT id, t, id, upper(id), unit, price, price / 2, workers, discount,
           price * 500, 1, a, a
    FROM (VALUES ('sugar', 'kuntal', 850000::bigint, 3000, 800000),
                 ('duket', 'kuntal', 1500000, 3000, NULL),
                 ('zeyt', 'carton', 210000, 500, NULL)) p(id, unit, price, workers, discount);
  INSERT INTO public.store_inventory
    (id, customer_id, store_id, product_id, on_hand_milliunits, reorder_milliunits,
     created_at, updated_at)
    SELECT 'stock-' || id, t, 'store-1', id, 1000000, 0, a, a
    FROM public.pos_products WHERE customer_id = t;
  INSERT INTO public.pos_customers (id, customer_id, name, created_at, updated_at)
    VALUES ('aymen-2', t, 'aymen 2', a, a), ('aymen-tahir', t, 'Aymen Tahir', a, a);

  -- The shop's one open drawer on the cloud was started by the cashier.
  PERFORM public.pos_ensure_shift(t, 'cashier-1', 'web');

  -- Staged as the gateway does it: the newest version of a changing row wins.
  FOR e IN SELECT entry FROM r6_day ORDER BY n LOOP
    INSERT INTO public.sync_mirror
      (customer_id, entity_type, entity_id, operation, device_id, payload,
       actor_grant_hash, actor_grant_hashes, apply_status)
      VALUES (t, e.entry->>'type', e.entry->>'id', 'UPSERT', 'day-device',
        e.entry->'payload', g->>(e.entry->>'actor'), g, 'PENDING')
      ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE
        SET payload = EXCLUDED.payload,
            actor_grant_hash = EXCLUDED.actor_grant_hash;
  END LOOP;
  -- The second pass proves that a replay changes nothing.
  FOR round IN 1..2 LOOP
    PERFORM public.pos_sync_apply(t, 500, 'day-device');
    IF EXISTS (SELECT 1 FROM public.sync_mirror
               WHERE customer_id = t AND apply_status <> 'APPLIED') THEN
      RAISE EXCEPTION 'I3: rows not taken: %', (
        SELECT jsonb_agg(jsonb_build_array(entity_type, entity_id, apply_status, apply_error))
        FROM public.sync_mirror WHERE customer_id = t AND apply_status <> 'APPLIED');
    END IF;
    tot := public.pos_sales_totals(t, a, z);
    IF (tot->>'revenue')::bigint <> 126960000 OR (tot->>'sales_count')::int <> 6
       OR (tot->>'cash_revenue')::bigint <> 16200000
       OR (tot->>'bank_revenue')::bigint <> 0 THEN
      RAISE EXCEPTION 'I3: sales totals %', tot;
    END IF;
    pnl := public.pos_report_profit_summary(t, 'owner-1', a, z);
    IF (pnl->>'revenue_minor')::bigint <> 126960000
       OR (pnl->>'cost_minor')::bigint <> 67720000
       OR (pnl->>'giveaway_cost_minor')::bigint <> 315000
       OR (pnl->>'net_profit_minor')::bigint <> 58925000 THEN
      RAISE EXCEPTION 'I3: profit %', pnl;
    END IF;
    IF (SELECT jsonb_object_agg(product_id, 1000 - on_hand_milliunits / 1000)
        FROM public.store_inventory WHERE customer_id = t)
       <> '{"sugar":86,"duket":27,"zeyt":107}'::jsonb THEN
      RAISE EXCEPTION 'I3: stock %', (SELECT jsonb_object_agg(product_id, on_hand_milliunits)
        FROM public.store_inventory WHERE customer_id = t);
    END IF;
    IF (SELECT SUM(amount_minor_units) FROM public.workers_pay_entries
        WHERE customer_id = t) <> 108000 THEN
      RAISE EXCEPTION 'I3: workers pay %', (SELECT SUM(amount_minor_units)
        FROM public.workers_pay_entries WHERE customer_id = t);
    END IF;
    IF (public.pos_bulk_order_totals(t, 'f1')->>'balance')::bigint <> 0
       OR (public.pos_bulk_order_totals(t, 'f2')->>'balance')::bigint <> 0
       OR (SELECT archived_at IS NULL OR rest_moved_at IS NOT NULL
           FROM public.bulk_orders WHERE customer_id = t AND id = 'f2')
       OR (SELECT archived_at IS NOT NULL OR rest_moved_at IS NULL
           FROM public.bulk_orders WHERE customer_id = t AND id = 'f1') THEN
      RAISE EXCEPTION 'I3: fakturs % %', public.pos_bulk_order_totals(t, 'f1'),
        public.pos_bulk_order_totals(t, 'f2');
    END IF;
    -- Closing a register stays on the tablet; the cloud keeps its
    -- own shift open and must expect the same cash in it.
    IF (SELECT array_agg(public.pos_expected_cash(t, id)) FROM public.shifts
        WHERE customer_id = t) <> ARRAY[16050000]::bigint[] THEN
      RAISE EXCEPTION 'I3: drawer %', (SELECT jsonb_agg(jsonb_build_array(cashier_id, status,
        public.pos_expected_cash(t, id))) FROM public.shifts WHERE customer_id = t);
    END IF;
    UPDATE public.sync_mirror SET apply_status = 'PENDING' WHERE customer_id = t;
  END LOOP;
  RAISE NOTICE 'I3 day replay ok';
END $test$;

-- the offline week of offline_week_test.dart (written by
-- UPDATE_OFFLINE_WEEK=1). Every kind of record, and fakturs that were taken,
-- returned, cancelled and refunded before the first push.
\set week `cat backend/supabase/tests/offline_week.json`
CREATE TEMP TABLE r6_week ON COMMIT DROP AS SELECT :'week'::jsonb AS doc;
DO $test$
DECLARE
  t uuid := gen_random_uuid();
  g jsonb;
  e jsonb;
  want jsonb;
  got jsonb;
  round int;
BEGIN
  SELECT doc->'expected' INTO want FROM r6_week;
  INSERT INTO public.customers (id, name) VALUES (t, 'Test shop');
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions) VALUES
    ('owner-1', t, 'owner', 'OWNER', '', '', true, '[]'),
    ('seller-1', t, 'sara', 'CASHIER', '', '', true,
     '["pos","bulk_orders","bulk_orders_take","inventory","purchased","picklist","salesman"]'),
    ('helper-1', t, 'abel', 'CASHIER', '', '', true, '["pickups","warehouse","bulk_orders_take"]');
  SELECT jsonb_object_agg(id, public.pos_actor_grant_hash(gen_random_uuid()::text))
    INTO g FROM public.pos_users WHERE customer_id = t;
  INSERT INTO public.actor_grants
    (grant_hash, customer_id, user_id, device_fingerprint, expires_at)
    SELECT value, t, key, 'week-device', now() + interval '1 hour'
    FROM jsonb_each_text(g);
  FOR e IN SELECT x FROM r6_week, jsonb_array_elements(doc->'entries') x LOOP
    -- The tablet ends a push before a second version by another person.
    IF EXISTS (SELECT 1 FROM public.sync_mirror WHERE customer_id = t
        AND entity_type = e->>'type' AND entity_id = e->>'id'
        AND apply_status = 'PENDING'
        AND actor_grant_hash <> g->>(e->>'actor')) THEN
      PERFORM public.pos_sync_apply(t, 500, 'week-device');
    END IF;
    INSERT INTO public.sync_mirror
      (customer_id, entity_type, entity_id, operation, device_id, payload,
       actor_grant_hash, actor_grant_hashes, apply_status, received_at)
      -- The gateway stages one row per request, so each has its own time.
      VALUES (t, e->>'type', e->>'id', e->>'op', 'week-device', e->'payload',
        g->>(e->>'actor'), g, 'PENDING', clock_timestamp())
      ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE
        SET received_at = EXCLUDED.received_at, payload = EXCLUDED.payload, operation = EXCLUDED.operation,
            apply_status = 'PENDING',
            actor_grant_hash = EXCLUDED.actor_grant_hash;
  END LOOP;
  FOR round IN 1..2 LOOP
    PERFORM public.pos_sync_apply(t, 500, 'week-device');
    PERFORM public.pos_sync_apply(t, 500, 'week-device'); -- deferred rows
    IF EXISTS (SELECT 1 FROM public.sync_mirror
               WHERE customer_id = t AND apply_status <> 'APPLIED') THEN
      RAISE EXCEPTION 'week: rows not taken: %', (
        SELECT jsonb_agg(jsonb_build_array(entity_type, entity_id, apply_status, apply_error))
        FROM public.sync_mirror WHERE customer_id = t AND apply_status <> 'APPLIED');
    END IF;
    got := jsonb_build_object(
      'balances', (SELECT jsonb_object_agg(id,
          (public.pos_bulk_order_totals(t, id)->>'balance')::bigint)
        FROM public.bulk_orders WHERE customer_id = t),
      'banks', (SELECT jsonb_object_agg(bank_name, amount) FROM (
        SELECT bank_name, SUM(amount) AS amount FROM (
          SELECT bank_name, amount_minor_units AS amount
            FROM public.sale_payments WHERE customer_id = t
          UNION ALL SELECT bank_name, amount_minor_units
            FROM public.salesman_payments WHERE customer_id = t
          UNION ALL SELECT bank_name, CASE kind WHEN 'REFUND' THEN -1 ELSE 1 END * amount_minor_units
            FROM public.bulk_order_payments WHERE customer_id = t) p
        WHERE bank_name IS NOT NULL GROUP BY bank_name) b),
      'stock', (SELECT jsonb_object_agg(i.product_id || '/' || s.name, i.on_hand_milliunits)
        FROM public.store_inventory i
        JOIN public.stores s ON s.customer_id = t AND s.id = i.store_id
        WHERE i.customer_id = t),
      'workers', (SELECT SUM(amount_minor_units) FROM public.workers_pay_entries
        WHERE customer_id = t),
      'drawer', (SELECT SUM(public.pos_expected_cash(t, id)) FROM public.shifts
        WHERE customer_id = t),
      'avg_cost', (SELECT jsonb_object_agg(id, avg_cost_mm) FROM public.pos_products
        WHERE customer_id = t),
      'salesman', (SELECT jsonb_build_object(
          'left', (SELECT SUM(public.pos_salesman_left(t, id, NULL)) FROM public.salesman_items WHERE customer_id = t),
          'profit', SUM(public.pos_salesman_amount(s.quantity_milliunits - r.n, s.unit_price_minor_units)
            - public.pos_salesman_amount(s.quantity_milliunits - r.n, k.bought_price_minor_units)),
          'cash', (SELECT SUM(amount_minor_units) FROM public.salesman_payments WHERE customer_id = t AND method = 'CASH'),
          'bank', (SELECT SUM(amount_minor_units) FROM public.salesman_payments WHERE customer_id = t AND method = 'BANK'),
          'done', COUNT(*) FILTER (WHERE s.given_at IS NOT NULL
            AND public.pos_salesman_amount(s.quantity_milliunits - r.n, s.unit_price_minor_units) =
              (SELECT COALESCE(SUM(amount_minor_units), 0) FROM public.salesman_payments WHERE customer_id = t AND sale_id = s.id)))
        FROM public.salesman_sales s JOIN public.salesman_item_costs k
          ON k.customer_id = t AND k.id = s.item_id
        CROSS JOIN LATERAL (SELECT COALESCE(SUM(quantity_milliunits), 0)::bigint AS n
          FROM public.salesman_returns WHERE customer_id = t AND sale_id = s.id) r
        WHERE s.customer_id = t AND s.cancelled_at IS NULL));
    -- The server books the week's purchases before its fakturs, the tablet in
    -- the order they happened: the last rounding of an average cost (a
    -- thousandth of a santim) may differ by one.
    IF EXISTS (SELECT 1 FROM jsonb_each_text(got->'avg_cost') a
        WHERE abs(a.value::bigint - (want->'avg_cost'->>a.key)::bigint) > 1) THEN
      RAISE EXCEPTION 'week: average cost, server % tablet %', got, want;
    END IF;
    got := got || jsonb_build_object('avg_cost', want->'avg_cost');
    IF got <> want THEN
      RAISE EXCEPTION 'week: server % tablet %', got, want;
    END IF;
    -- The gateway never re-stages an applied purchase, so it is not replayed.
    UPDATE public.sync_mirror SET apply_status = 'PENDING'
      WHERE customer_id = t AND entity_type <> 'direct_purchase';
  END LOOP;
  -- In the browser: faktur D is not marked as paid and waits in ቀሪ እቃ. Its
  -- goods give back their full value, and the cash leaves the drawer.
  INSERT INTO public.bulk_order_takes
    (customer_id, id, order_id, line_id, kind, quantity_milliunits, created_by, created_at)
    VALUES (t, 'fd-later', 'fd', 'fd-l', 'LATER', 10000, 'owner-1', now());
  BEGIN
    PERFORM public.pos_bulk_order_cancel_lines(t, 'helper-1', 'fd',
      '[{"line_id":"fd-l","quantity_milliunits":2000}]');
    RAISE EXCEPTION 'week: a refund without a way was taken';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'Choose how%' THEN RAISE; END IF;
  END;
  PERFORM public.pos_bulk_order_cancel_lines(t, 'helper-1', 'fd',
    '[{"line_id":"fd-l","quantity_milliunits":2000}]', 'CASH');
  PERFORM public.pos_bulk_order_cancel_lines(t, 'helper-1', 'fd',
    '[{"line_id":"fd-l","quantity_milliunits":1000}]', 'REST');
  IF (SELECT array_agg(amount_minor_units) FROM public.bulk_order_payments
      WHERE customer_id = t AND order_id = 'fd') <> ARRAY[202000]::bigint[]
     OR (public.pos_bulk_order_totals(t, 'fd')->>'paid')::bigint <> 0
     OR (public.pos_bulk_order_totals(t, 'fd')->>'balance')::bigint <> 707000
     OR (SELECT SUM(public.pos_expected_cash(t, id)) FROM public.shifts
         WHERE customer_id = t) <> (want->>'drawer')::bigint - 202000 THEN
    RAISE EXCEPTION 'week: unpaid refund %', public.pos_bulk_order_totals(t, 'fd');
  END IF;
  RAISE NOTICE 'week replay ok';
END $test$;


-- Item 3: the Register can't go below zero (pos_keep_drawer).
DO $drawer$
DECLARE
  t uuid := gen_random_uuid();
  gh text := public.pos_actor_grant_hash(gen_random_uuid()::text);
  shift_id text := 'df-shift';
  v_err text;
  v_drawer bigint;
BEGIN
  INSERT INTO public.customers (id, name) VALUES (t, 'Drawer floor shop');
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('owner', t, 'owner', 'OWNER', '', '', true, '[]');
  INSERT INTO public.actor_grants
    (grant_hash, customer_id, user_id, device_fingerprint, expires_at)
    VALUES (gh, t, 'owner', 'test-device', now() + interval '1 hour');
  INSERT INTO public.stores (id, customer_id, name, created_at, updated_at)
    VALUES ('df-store', t, 'Store', now(), now());
  INSERT INTO public.pos_products
    (id, customer_id, name, code, unit, selling_price_minor_units, is_active,
     created_at, updated_at)
    VALUES ('df-product', t, 'Sugar', 'df-sugar', 'Piece', 100, 1, now(), now());
  INSERT INTO public.store_inventory
    (id, customer_id, store_id, product_id, on_hand_milliunits,
     reorder_milliunits, created_at, updated_at)
    VALUES ('df-stock', t, 'df-store', 'df-product', 100000, 0, now(), now());
  INSERT INTO public.pos_customers (id, customer_id, name, created_at, updated_at)
    VALUES ('df-customer', t, 'Customer', now(), now());
  INSERT INTO public.bulk_customers
    (id, customer_id, pos_customer_id, added_by, created_at, updated_at)
    VALUES ('df-bulk-customer', t, 'df-customer', 'owner', now(), now());
  INSERT INTO public.shifts
    (id, customer_id, cashier_id, opening_cash_minor_units, status, opened_at)
    VALUES (shift_id, t, 'owner', 10100, 'OPEN', now());

  -- Cash out of 150 Br from a 100 Br drawer is refused with the exact message.
  BEGIN
    PERFORM public.pos_add_cash_movement(t, 'owner', shift_id, 'WITHDRAWAL',
      15000, 'Too much', NULL, NULL, NULL);
    RAISE EXCEPTION 'drawer: 150 Br withdrawal was allowed';
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
    IF v_err <> 'Not enough cash in the Register. It holds 101 Br. Do Cash in first, or use the bank.'
    THEN RAISE EXCEPTION 'drawer: wrong message %', v_err; END IF;
  END;
  IF (SELECT count(*) FROM public.cash_movements WHERE customer_id = t) <> 0
  THEN RAISE EXCEPTION 'drawer: refused withdrawal left a row'; END IF;
  IF public.pos_drawer_now(t) <> 10100 THEN
    RAISE EXCEPTION 'drawer: refused withdrawal changed the drawer'; END IF;

  -- A bank refund does not touch the drawer and goes through.
  PERFORM public.pos_bulk_order_save_core(t, 'owner', jsonb_build_object(
    'bulk_order', jsonb_build_object(
      'id', 'df-order', 'customer_id', 'df-customer', 'store_id', 'df-store',
      'status', 'OPEN', 'created_by', 'owner', 'created_at', now(), 'updated_at', now()),
    'lines', jsonb_build_array(jsonb_build_object(
      'id', 'df-line', 'order_id', 'df-order', 'line_no', 1, 'product_id', 'df-product',
      'product_name_snapshot', 'Sugar', 'unit_factor_milliunits', 1000,
      'quantity_milliunits', 1000, 'list_price_minor_units', 100,
      'unit_price_minor_units', 100, 'workers_price_minor_units', 0,
      'cancelled_milliunits', 0, 'created_at', now(), 'updated_at', now()))), false);
  PERFORM public.pos_bulk_order_pay_core(t, 'owner', jsonb_build_object(
    'bulk_order_payment', jsonb_build_object(
      'id', 'df-pay', 'order_id', 'df-order', 'kind', 'PAYMENT', 'method', 'CASH',
      'amount_minor_units', 100, 'items_part_minor_units', 100,
      'workers_part_minor_units', 0, 'created_at', now(), 'created_by', 'owner')), false);
  -- Now the drawer holds 200 Br; a cash refund of 150 Br goes through.
  PERFORM public.pos_bulk_order_cancel_lines(t, 'owner', 'df-order',
    '[{"line_id":"df-line","quantity_milliunits":1000}]', 'CASH');

  IF public.pos_drawer_now(t) <> 10000 THEN
    RAISE EXCEPTION 'drawer: cash refund did not leave the drawer: %', public.pos_drawer_now(t); END IF;

  -- A synced cash out can bring the drawer below zero; then Cash in 20 Br
  -- is allowed and brings it to -30 Br.
  INSERT INTO public.cash_movements
    (customer_id, id, shift_id, user_id, type, amount_minor_units, reason, created_at)
    VALUES (t, 'df-sync-out', shift_id, 'owner', 'WITHDRAWAL', 15000, 'Offline', now());
  IF public.pos_drawer_now(t) <> -5000 THEN
    RAISE EXCEPTION 'drawer: synced cash out did not land'; END IF;
  PERFORM public.pos_add_cash_movement(t, 'owner', shift_id, 'DEPOSIT',
    2000, 'Cash in', NULL, NULL, NULL);
  IF public.pos_drawer_now(t) <> -3000 THEN
    RAISE EXCEPTION 'drawer: Cash in did not put right a negative drawer'; END IF;
  RAISE NOTICE 'PASS drawer floor: 101 Br, take 150 refused; bank/cash refund; -50 + 20 = -30';
END $drawer$;
-- Item 3: every other way of taking cash out is refused on an empty Register.
DO $empty$
DECLARE
  t uuid := gen_random_uuid();
  v_items jsonb;
  v_q text;
  v_before text;
BEGIN
  INSERT INTO public.customers (id, name) VALUES (t, 'Empty drawer shop');
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('ed-owner', t, 'owner', 'OWNER', '', '', true, '[]'),
      ('ed-cashier', t, 'cashier', 'CASHIER', '', '', true, '["register"]');
  INSERT INTO public.stores
    (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
    VALUES ('ed-store', t, 'Store', true, now(), now());
  INSERT INTO public.pos_products
    (id, customer_id, name, code, unit, selling_price_minor_units, is_active,
     created_at, updated_at)
    VALUES ('ed-product', t, 'Sugar', 'ed-sugar', 'Piece', 5000, 1, now(), now());
  INSERT INTO public.store_inventory
    (id, customer_id, store_id, product_id, on_hand_milliunits,
     reorder_milliunits, created_at, updated_at)
    VALUES ('ed-stock', t, 'ed-store', 'ed-product', 100000, 0, now(), now());
  INSERT INTO public.shifts
    (id, customer_id, cashier_id, opening_cash_minor_units, status, opened_at)
    VALUES ('ed-shift', t, 'ed-owner', 0, 'OPEN', now());
  v_items := '[{"product_id":"ed-product","product_name_snapshot":"Sugar",
    "unit_price_snapshot_minor_units":5000,"quantity_text":"2",
    "billing_quantity_milliunits":2000,"unit_factor_milliunits":1000,
    "line_discount_minor_units":0,"line_total_minor_units":10000,
    "stock_store_id":"ed-store"}]';
  PERFORM public.pos_create_sale(t, 'ed-owner', 'd', 'ed-shift', 'ED-1',
    jsonb_set(v_items, '{0,id}', '"ed-i1"'), 'CASH', 0, 10000, NULL, 'ed-sale',
    NULL, NULL, false, NULL);
  PERFORM public.pos_create_sale(t, 'ed-owner', 'd', 'ed-shift', 'ED-2',
    jsonb_set(v_items, '{0,id}', '"ed-i2"'), 'CASH', 0, 10000, 'Abebe',
    'ed-later', NULL, NULL, true, NULL);
  PERFORM public.pos_add_cash_movement(t, 'ed-owner', 'ed-shift', 'DEPOSIT',
    5000, 'Cash in', NULL, 'ed-in', NULL);
  INSERT INTO public.workers_pay_entries
    (customer_id, id, kind, source_id, amount_minor_units, created_by, created_at)
    VALUES (t, 'ed-wp', 'PURCHASE', 'ed-p', 5000, 'ed-owner', now());
  PERFORM public.pos_cash_movement_void_request(t, 'ed-cashier', 'ed-in', 'wrong');
  -- A cash out made without internet empties the drawer.
  INSERT INTO public.cash_movements
    (customer_id, id, shift_id, user_id, type, amount_minor_units, reason, created_at)
    VALUES (t, 'ed-out', 'ed-shift', 'ed-owner', 'WITHDRAWAL',
      public.pos_drawer_now(t), 'Offline', now());
  SELECT concat_ws('/', public.pos_drawer_now(t),
      (SELECT on_hand_milliunits FROM public.store_inventory WHERE customer_id = t),
      (SELECT count(*) FROM public.sales WHERE customer_id = t AND status = 'COMPLETED'),
      (SELECT count(*) FROM public.sale_pickups WHERE customer_id = t))
    INTO v_before;

  FOREACH v_q IN ARRAY ARRAY[
    $q$SELECT public.pos_void_sale($1, 'ed-owner', 'ed-sale', 'wrong', NULL)$q$,
    $q$SELECT public.pos_sale_edit_apply_core($1, 'ed-owner', '{"sale_id":"ed-sale",
      "revision_id":"ed-rev","revision_no":1,"kind":"ITEMS",
      "lines":[{"product_id":"ed-product","quantity_milliunits":1000,"unit_price_minor_units":5000}],
      "payments":[{"method":"CASH","amount_minor_units":5000}]}')$q$,
    $q$SELECT public.pos_cancel_pickup_remainder($1, 'ed-owner', 'ed-later',
      '[{"sale_item_id":"ed-i2","quantity_milliunits":2000}]', 'CASH', 'x')$q$,
    $q$SELECT public.pos_swap_collect_later($1, 'ed-owner', 'ed-later',
      '[{"sale_item_id":"ed-i2","quantity_milliunits":2000}]',
      '{"sale":{"id":"ed-new","receipt_number":"ED-3","shift_id":"ed-shift",
        "customer_name":"Abebe","collect_later":true,"payment_method":"CASH",
        "amount_paid_minor_units":5000},
        "items":[{"id":"ed-i3","product_id":"ed-product","product_name_snapshot":"Sugar",
          "unit_price_snapshot_minor_units":5000,"quantity_text":"1",
          "billing_quantity_milliunits":1000,"unit_factor_milliunits":1000,
          "line_discount_minor_units":0,"line_total_minor_units":5000,
          "stock_store_id":"ed-store"}]}')$q$,
    $q$SELECT public.pos_cash_movement_void_approve($1, 'ed-owner', 'ed-in')$q$,
    $q$SELECT public.pos_pay_workers($1, 'ed-owner', 5000, 'pay', 'ed-pay')$q$
  ] LOOP
    BEGIN
      EXECUTE v_q USING t;
      RAISE EXCEPTION 'allowed';
    EXCEPTION WHEN OTHERS THEN
      IF SQLERRM NOT LIKE 'Not enough cash in the Register. It holds 0 Br.%' THEN
        RAISE EXCEPTION 'empty drawer: % -> %', left(v_q, 60), SQLERRM;
      END IF;
    END;
  END LOOP;

  IF v_before IS DISTINCT FROM (SELECT concat_ws('/', public.pos_drawer_now(t),
      (SELECT on_hand_milliunits FROM public.store_inventory WHERE customer_id = t),
      (SELECT count(*) FROM public.sales WHERE customer_id = t AND status = 'COMPLETED'),
      (SELECT count(*) FROM public.sale_pickups WHERE customer_id = t))) THEN
    RAISE EXCEPTION 'empty drawer: something changed, was %', v_before;
  END IF;
  RAISE NOTICE 'PASS empty drawer: void, edit, refund, swap, Cash in void, pay refused';
END $empty$;
ROLLBACK;
