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
END $$;
ROLLBACK;
