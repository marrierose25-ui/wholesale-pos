-- Store deletion and restoration on a locally replayed schema.
\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE
  tenant uuid := gen_random_uuid();
  refused boolean := false;
BEGIN
  INSERT INTO public.customers(id, name) VALUES (tenant, 'Store test');
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('store-owner', tenant, 'storeowner', 'OWNER', '', '', true, '[]');
  INSERT INTO public.licenses (activation_code, customer_id, seat_limit)
    VALUES ('STORE-TEST-CODE', tenant, 10);
  INSERT INTO public.device_registrations
    (activation_code, device_fingerprint, device_name)
    VALUES ('STORE-TEST-CODE', 'store-device', 'Store test till');
  INSERT INTO public.shifts
    (id, customer_id, cashier_id, status, opening_cash_minor_units, device_id, opened_at)
    VALUES ('store-shift', tenant, 'store-owner', 'OPEN', 0, 'store-device', now());
  INSERT INTO public.stores(id, customer_id, name, pos_direct_deduction, created_at, updated_at)
    VALUES ('store-a', tenant, 'Shop', true, now(), now()),
           ('store-empty', tenant, 'Empty', true, now(), now());
  INSERT INTO public.pos_products
    (id, customer_id, name, code, unit, selling_price_minor_units, bought_price_minor_units,
     avg_cost_mm, is_active, created_at, updated_at)
    VALUES ('store-prod', tenant, 'Sugar', 'S', 'Piece', 10000, 5000, 5000000, 1, now(), now());
  INSERT INTO public.store_inventory
    (id, customer_id, store_id, product_id, on_hand_milliunits, reorder_milliunits,
     created_at, updated_at)
    VALUES ('store-stock', tenant, 'store-a', 'store-prod', 2000, 0, now(), now());
  INSERT INTO public.pos_customers(id, customer_id, name, created_at, updated_at)
    VALUES ('store-cust', tenant, 'Customer', now(), now());

  PERFORM public.pos_create_sale(
    tenant, 'store-owner', 'store-device', 'store-shift', 'ST-1',
    jsonb_build_array(jsonb_build_object(
      'id', 'store-line', 'product_id', 'store-prod', 'stock_store_id', 'store-a',
      'product_name_snapshot', 'Sugar', 'quantity_text', '2 Piece',
      'billing_quantity_milliunits', 2000, 'unit_factor_milliunits', 1000,
      'unit_price_snapshot_minor_units', 10000, 'unit_cost_mm', 5000000,
      'line_discount_minor_units', 0, 'line_total_minor_units', 20000)),
    'CASH', 0::bigint, 20000::bigint, 'Customer', 'store-sale',
    jsonb_build_array(jsonb_build_object('id', 'store-pay', 'method', 'CASH',
      'amount_minor_units', 20000)), 'store-cust', true, NULL);
  BEGIN
    PERFORM public.pos_delete_store(tenant, 'store-a');
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> '1 customer still has ቀሪ እቃ from this store.' THEN RAISE; END IF;
    refused := true;
  END;
  IF NOT refused THEN RAISE EXCEPTION 'Waiting store was deleted'; END IF;

  INSERT INTO public.pos_customers(id, customer_id, name, created_at, updated_at)
    VALUES ('store-cust-2', tenant, 'Customer 2', now(), now());
  INSERT INTO public.bulk_orders
    (customer_id, id, pos_customer_id, store_id, created_by, created_at, updated_at)
    VALUES (tenant, 'store-order-1', 'store-cust', 'store-empty', 'store-owner', now(), now()),
           (tenant, 'store-order-2', 'store-cust-2', 'store-empty', 'store-owner', now(), now());
  INSERT INTO public.bulk_order_lines
    (customer_id, id, order_id, line_no, product_id, product_name_snapshot,
     unit_factor_milliunits, quantity_milliunits, list_price_minor_units,
     unit_price_minor_units, created_at, updated_at)
    VALUES (tenant, 'store-bl-1', 'store-order-1', 1, 'store-prod', 'Sugar',
      1000, 1000, 10000, 10000, now(), now()),
      (tenant, 'store-bl-2', 'store-order-2', 1, 'store-prod', 'Sugar',
      1000, 1000, 10000, 10000, now(), now());
  refused := false;
  BEGIN
    PERFORM public.pos_delete_store(tenant, 'store-empty');
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> '2 fakturs that are not finished use this store.' THEN RAISE; END IF;
    refused := true;
  END;
  IF NOT refused THEN RAISE EXCEPTION 'Faktur store was deleted'; END IF;
  UPDATE public.bulk_orders SET archived_at = now()
    WHERE customer_id = tenant AND store_id = 'store-empty';
  INSERT INTO public.bulk_order_takes
    (customer_id, id, order_id, line_id, kind, quantity_milliunits, created_by, created_at)
    VALUES (tenant, 'store-later-1', 'store-order-1', 'store-bl-1', 'LATER', 1000, 'store-owner', now()),
      (tenant, 'store-later-2', 'store-order-2', 'store-bl-2', 'LATER', 1000, 'store-owner', now());
  refused := false;
  BEGIN
    PERFORM public.pos_delete_store(tenant, 'store-empty');
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> '2 customers still have ቀሪ እቃ from this store.' THEN RAISE; END IF;
    refused := true;
  END;
  IF NOT refused THEN RAISE EXCEPTION 'Leftover goods store was deleted'; END IF;
  UPDATE public.bulk_orders SET status = 'CANCELLED'
    WHERE customer_id = tenant AND store_id = 'store-empty';
  INSERT INTO public.bulk_order_takes
    (customer_id, id, order_id, line_id, kind, quantity_milliunits, created_by, created_at)
    VALUES (tenant, 'store-take-1', 'store-order-1', 'store-bl-1', 'TAKE', 1000, 'store-owner', now()),
      (tenant, 'store-take-2', 'store-order-2', 'store-bl-2', 'TAKE', 1000, 'store-owner', now());
  INSERT INTO public.picklists(id, customer_id, customer_name, created_by)
    VALUES ('store-list', tenant, 'Customer', 'store-owner');
  INSERT INTO public.picklist_items
    (id, customer_id, picklist_id, product_name, requested_qty, pickup_store_id)
    VALUES ('store-list-line', tenant, 'store-list', 'Sugar', 1, 'store-empty');
  refused := false;
  BEGIN
    PERFORM public.pos_delete_store(tenant, 'store-empty');
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'A Warehouse list still has goods to give from this store.' THEN RAISE; END IF;
    refused := true;
  END;
  IF NOT refused THEN RAISE EXCEPTION 'Warehouse store was deleted'; END IF;
  UPDATE public.picklist_items SET taken_qty = 1
    WHERE customer_id = tenant AND id = 'store-list-line';
  PERFORM public.pos_delete_store(tenant, 'store-empty');
  IF NOT EXISTS (SELECT 1 FROM public.stores WHERE customer_id = tenant
      AND id = 'store-empty' AND deleted_at IS NOT NULL) THEN
    RAISE EXCEPTION 'Empty store was not deleted';
  END IF;
  RAISE NOTICE 'PASS store waiting counts and empty deletion';

  PERFORM public.pos_cancel_pickup_remainder(tenant, 'store-owner', 'store-sale',
    '[{"sale_item_id":"store-line","quantity_milliunits":2000}]', 'CASH');
  PERFORM public.pos_create_sale(
    tenant, 'store-owner', 'store-device', 'store-shift', 'ST-2',
    jsonb_build_array(jsonb_build_object(
      'id', 'store-line-2', 'product_id', 'store-prod', 'stock_store_id', 'store-a',
      'product_name_snapshot', 'Sugar', 'quantity_text', '2 Piece',
      'billing_quantity_milliunits', 2000, 'unit_factor_milliunits', 1000,
      'unit_price_snapshot_minor_units', 10000, 'unit_cost_mm', 5000000,
      'line_discount_minor_units', 0, 'line_total_minor_units', 20000)),
    'CASH', 0::bigint, 20000::bigint, 'Customer', 'store-sale-2',
    jsonb_build_array(jsonb_build_object('id', 'store-pay-2', 'method', 'CASH',
      'amount_minor_units', 20000)), NULL, false, NULL);
  PERFORM public.pos_delete_store(tenant, 'store-a');
  INSERT INTO public.stores(id, customer_id, name, pos_direct_deduction, created_at, updated_at)
    VALUES ('store-new', tenant, 'Shop', true, now(), now());
  PERFORM public.pos_void_sale(tenant, 'store-owner', 'store-sale-2', 'Test void');
  IF NOT EXISTS (SELECT 1 FROM public.stores WHERE customer_id = tenant
      AND id = 'store-a' AND deleted_at IS NULL AND name = 'Shop stor')
    OR NOT EXISTS (SELECT 1 FROM public.store_inventory WHERE customer_id = tenant
      AND store_id = 'store-a' AND product_id = 'store-prod'
      AND deleted_at IS NULL AND on_hand_milliunits = 2000) THEN
    RAISE EXCEPTION 'Void did not restore the original store and stock';
  END IF;
  RAISE NOTICE 'PASS void restores deleted store with name collision';

  -- An approved void request brings a deleted store back, like a direct void.
  PERFORM public.pos_create_sale(
    tenant, 'store-owner', 'store-device', 'store-shift', 'ST-3',
    jsonb_build_array(jsonb_build_object(
      'id', 'store-line-3', 'product_id', 'store-prod', 'stock_store_id', 'store-a',
      'product_name_snapshot', 'Sugar', 'quantity_text', '2 Piece',
      'billing_quantity_milliunits', 2000, 'unit_factor_milliunits', 1000,
      'unit_price_snapshot_minor_units', 10000, 'unit_cost_mm', 5000000,
      'line_discount_minor_units', 0, 'line_total_minor_units', 20000)),
    'CASH', 0::bigint, 20000::bigint, 'Customer', 'store-sale-3',
    jsonb_build_array(jsonb_build_object('id', 'store-pay-3', 'method', 'CASH',
      'amount_minor_units', 20000)), NULL, false, NULL);
  PERFORM public.pos_delete_store(tenant, 'store-a');
  IF NOT EXISTS (SELECT 1 FROM public.stores WHERE customer_id = tenant
      AND id = 'store-a' AND deleted_at IS NOT NULL) THEN
    RAISE EXCEPTION 'Store was not deleted for the approved-void test';
  END IF;
  INSERT INTO public.void_requests(id, customer_id, sale_id, requested_by, reason, created_at)
    VALUES ('store-request', tenant, 'store-sale-3', 'store-owner', 'Test request', now());
  PERFORM public.pos_approve_void(tenant, 'store-owner', 'store-request');
  IF NOT EXISTS (SELECT 1 FROM public.stores WHERE customer_id = tenant
      AND id = 'store-a' AND deleted_at IS NULL)
    OR NOT EXISTS (SELECT 1 FROM public.store_inventory WHERE customer_id = tenant
      AND store_id = 'store-a' AND product_id = 'store-prod'
      AND deleted_at IS NULL AND on_hand_milliunits = 2000) THEN
    RAISE EXCEPTION 'Approved void did not restore the deleted store and stock';
  END IF;
  RAISE NOTICE 'PASS approved void restores deleted store';

  -- A store made and deleted without internet lands already deleted.
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES (tenant, 'store', 'store-ghost', 'UPSERT', 'store-device',
    jsonb_build_object('store', jsonb_build_object(
      'id', 'store-ghost', 'name', 'Ghost', 'pos_direct_deduction', true,
      'created_at', now(), 'updated_at', now(), 'deleted_at', now())),
    public.pos_actor_grant_hash(
      (public.pos_issue_actor_grant(tenant, 'store-owner', 'store-device', 3600)->>'grant')),
    'PENDING');
  PERFORM public.pos_sync_apply_inventory_base(tenant, 500, 'store-device');
  IF NOT EXISTS (SELECT 1 FROM public.sync_mirror WHERE customer_id = tenant
      AND entity_type = 'store' AND entity_id = 'store-ghost'
      AND apply_status = 'APPLIED')
    OR NOT EXISTS (SELECT 1 FROM public.stores WHERE customer_id = tenant
      AND id = 'store-ghost' AND deleted_at IS NOT NULL) THEN
    RAISE EXCEPTION 'Never-seen deleted store was not applied as deleted';
  END IF;
  RAISE NOTICE 'PASS never-seen store lands deleted';

  -- A store whose customers still wait for goods can not be deleted by sync.
  INSERT INTO public.stores(id, customer_id, name, pos_direct_deduction, created_at, updated_at)
    VALUES ('store-wait', tenant, 'Wait', true, now(), now());
  INSERT INTO public.store_inventory
    (id, customer_id, store_id, product_id, on_hand_milliunits, reorder_milliunits,
     created_at, updated_at)
    VALUES ('store-wait-stock', tenant, 'store-wait', 'store-prod', 2000, 0, now(), now());
  PERFORM public.pos_create_sale(
    tenant, 'store-owner', 'store-device', 'store-shift', 'ST-4',
    jsonb_build_array(jsonb_build_object(
      'id', 'store-line-4', 'product_id', 'store-prod', 'stock_store_id', 'store-wait',
      'product_name_snapshot', 'Sugar', 'quantity_text', '2 Piece',
      'billing_quantity_milliunits', 2000, 'unit_factor_milliunits', 1000,
      'unit_price_snapshot_minor_units', 10000, 'unit_cost_mm', 5000000,
      'line_discount_minor_units', 0, 'line_total_minor_units', 20000)),
    'CASH', 0::bigint, 20000::bigint, 'Customer', 'store-sale-4',
    jsonb_build_array(jsonb_build_object('id', 'store-pay-4', 'method', 'CASH',
      'amount_minor_units', 20000)), 'store-cust', true, NULL);
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES (tenant, 'store', 'store-wait', 'UPSERT', 'store-device',
    jsonb_build_object('store', jsonb_build_object(
      'id', 'store-wait', 'name', 'Wait', 'pos_direct_deduction', true,
      'created_at', now(), 'updated_at', now(), 'deleted_at', now())),
    public.pos_actor_grant_hash(
      (public.pos_issue_actor_grant(tenant, 'store-owner', 'store-device', 3600)->>'grant')),
    'PENDING');
  PERFORM public.pos_sync_apply_inventory_base(tenant, 500, 'store-device');
  IF NOT EXISTS (SELECT 1 FROM public.sync_mirror WHERE customer_id = tenant
      AND entity_type = 'store' AND entity_id = 'store-wait'
      AND apply_status = 'REJECTED'
      AND apply_error LIKE '%ቀሪ እቃ%') THEN
    RAISE EXCEPTION 'Store with waiting goods was not refused: %',
      (SELECT apply_status || ':' || COALESCE(apply_error, '') FROM public.sync_mirror
       WHERE customer_id = tenant AND entity_type = 'store' AND entity_id = 'store-wait');
  END IF;
  RAISE NOTICE 'PASS store with waiting goods refused';
END $$;
ROLLBACK;
