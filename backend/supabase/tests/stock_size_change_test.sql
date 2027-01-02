-- Quantities stay in the billed unit while returned stock uses today's size.
\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE
  t uuid := gen_random_uuid();
  movement_qty bigint;
  movement_cost bigint;
BEGIN
  INSERT INTO public.customers(id, name) VALUES (t, 'Size test');
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('size-owner', t, 'sizeowner', 'OWNER', '', '', true, '[]');
  INSERT INTO public.shifts
    (id, customer_id, cashier_id, status, opening_cash_minor_units, device_id, opened_at)
    VALUES ('size-shift', t, 'size-owner', 'OPEN', 0, 'size-device', now());
  INSERT INTO public.stores(id, customer_id, name, pos_direct_deduction, created_at, updated_at)
    VALUES ('size-store', t, 'Store', true, now(), now());
  INSERT INTO public.pos_products
    (id, customer_id, name, unit, pack_units_json, selling_price_minor_units,
     bought_price_minor_units, avg_cost_mm, is_active, created_at, updated_at)
    VALUES ('size-product', t, 'Sugar', 'Carton', '[{"unit":"Piece","factor_milliunits":12000}]',
      120000, 120000, 10000000, 1, now(), now());
  INSERT INTO public.store_inventory
    (id, customer_id, store_id, product_id, on_hand_milliunits, reorder_milliunits,
     created_at, updated_at)
    VALUES ('size-stock', t, 'size-store', 'size-product', 120000, 0, now(), now());
  PERFORM public.pos_create_sale(
    t, 'size-owner', 'size-device', 'size-shift', 'SIZE-1',
    jsonb_build_array(jsonb_build_object(
      'id', 'size-line', 'product_id', 'size-product', 'stock_store_id', 'size-store',
      'product_name_snapshot', 'Sugar', 'quantity_text', '10 Carton',
      'billing_quantity_milliunits', 10000, 'unit_factor_milliunits', 12000,
      'unit_price_snapshot_minor_units', 120000, 'unit_cost_mm', 10000000,
      'line_discount_minor_units', 0, 'line_total_minor_units', 1200000)),
    'CASH', 0::bigint, 1200000::bigint, 'Customer', 'size-sale',
    jsonb_build_array(jsonb_build_object('id', 'size-pay', 'method', 'CASH',
      'amount_minor_units', 1200000)), NULL, true, NULL);
  IF NOT EXISTS (
    SELECT 1 FROM jsonb_array_elements(public.pos_list_waiting_pickups(t, 'size-owner', NULL)->'orders') o,
      jsonb_array_elements(o->'lines') l
    WHERE l->>'sale_item_id' = 'size-line' AND l->>'product_id' = 'size-product'
  ) THEN
    RAISE EXCEPTION 'Waiting line is missing its product';
  END IF;
  BEGIN
    PERFORM public.pos_void_sale(t, 'size-owner', 'size-sale', 'Unchanged size');
    IF (SELECT on_hand_milliunits FROM public.store_inventory WHERE customer_id = t
        AND id = 'size-stock') <> 120000 THEN
      RAISE EXCEPTION 'Unchanged size did not restore 120 pieces';
    END IF;
    RAISE SQLSTATE 'ZX001';
  EXCEPTION WHEN SQLSTATE 'ZX001' THEN NULL;
  END;
  BEGIN
    UPDATE public.pos_products SET unit = 'Box' WHERE customer_id = t AND id = 'size-product';
    PERFORM public.pos_void_sale(t, 'size-owner', 'size-sale', 'Removed unit');
    IF (SELECT on_hand_milliunits FROM public.store_inventory WHERE customer_id = t
        AND id = 'size-stock') <> 120000 THEN
      RAISE EXCEPTION 'Removed unit did not retain the original size';
    END IF;
    RAISE SQLSTATE 'ZX001';
  EXCEPTION WHEN SQLSTATE 'ZX001' THEN NULL;
  END;
  RAISE NOTICE 'PASS unchanged and removed units restore original quantities';
  UPDATE public.pos_products SET pack_units_json = '[{"unit":"Piece","factor_milliunits":10000}]'
    WHERE customer_id = t AND id = 'size-product';
  IF public.pos_stock_qty_now(t, 'size-product', '2 Carton', 12000, 24000) <> 20000
    OR public.pos_stock_qty_now(t, 'size-product', '2 Removed', 12000, 24000) <> 24000 THEN
    RAISE EXCEPTION 'Wrong current or fallback unit factor';
  END IF;
  BEGIN
    INSERT INTO public.void_requests(id, customer_id, sale_id, requested_by, reason, created_at)
      VALUES ('size-request', t, 'size-sale', 'size-owner', 'Test request', now());
    PERFORM public.pos_approve_void(t, 'size-owner', 'size-request');
    IF (SELECT on_hand_milliunits FROM public.store_inventory WHERE customer_id = t
        AND id = 'size-stock') <> 100000 THEN
      RAISE EXCEPTION 'Approved void did not return 100 pieces';
    END IF;
    RAISE NOTICE 'PASS changed carton size approved void';
    RAISE SQLSTATE 'ZX001';
  EXCEPTION WHEN SQLSTATE 'ZX001' THEN NULL;
  END;
  BEGIN
    PERFORM public.pos_sale_edit_apply_core(t, 'size-owner', jsonb_build_object(
      'sale_id', 'size-sale', 'revision_id', 'size-revision', 'revision_no', 1, 'kind', 'ITEMS',
      'lines', jsonb_build_array(jsonb_build_object('id', 'size-line', 'product_id', 'size-product',
        'quantity_milliunits', 7000, 'unit_factor_milliunits', 12000, 'stock_store_id', 'size-store',
        'unit_price_minor_units', 120000)),
      'payments', '[{"method":"CASH","amount_minor_units":840000}]'::jsonb));
    IF (SELECT on_hand_milliunits FROM public.store_inventory WHERE customer_id = t
        AND id = 'size-stock') <> 30000 THEN
      RAISE EXCEPTION 'Edit did not return 30 pieces';
    END IF;
    IF (SELECT unit_factor_milliunits FROM public.sale_items WHERE customer_id = t
        AND id = 'size-line') <> 12000 THEN
      RAISE EXCEPTION 'Edit changed the billed factor';
    END IF;
    IF (SELECT avg_cost_mm FROM public.pos_products WHERE customer_id = t
        AND id = 'size-product') <> 12000000 THEN
      RAISE EXCEPTION 'Edit did not cost the returned stock at the new size';
    END IF;
    IF (SELECT m.unit_cost_mm FROM public.stock_movements m
        JOIN public.stock_operations o
          ON o.customer_id = m.customer_id AND o.id = m.operation_id
        WHERE m.customer_id = t AND o.source_kind = 'SALE_EDIT'
          AND m.kind = 'ADJUSTMENT_IN' AND m.product_id = 'size-product')
        IS DISTINCT FROM 12000000 THEN
      RAISE EXCEPTION 'Edit movement kept the old unit cost';
    END IF;
    PERFORM public.pos_void_sale(t, 'size-owner', 'size-sale', 'Test edited void');
    IF (SELECT on_hand_milliunits FROM public.store_inventory WHERE customer_id = t
        AND id = 'size-stock') <> 100000 THEN
      RAISE EXCEPTION 'Edited void did not return 70 more pieces';
    END IF;
    RAISE NOTICE 'PASS changed carton size edit and void: 30 plus 70 pieces';
    RAISE SQLSTATE 'ZX001';
  EXCEPTION WHEN SQLSTATE 'ZX001' THEN NULL;
  END;
  PERFORM public.pos_cancel_pickup_remainder(t, 'size-owner', 'size-sale',
    '[{"sale_item_id":"size-line","quantity_milliunits":24000}]', 'CASH');
  SELECT COALESCE(sum(m.quantity_milliunits), 0), min(m.unit_cost_mm)
    INTO movement_qty, movement_cost FROM public.stock_movements m
    JOIN public.stock_operations o ON o.customer_id = m.customer_id AND o.id = m.operation_id
    WHERE m.customer_id = t AND o.source_kind = 'PICKUP_CANCEL' AND m.kind = 'ADJUSTMENT_IN';
  IF movement_qty <> 20000 OR movement_cost <> 12000000 THEN
    RAISE EXCEPTION 'Wrong returned stock or cost: % / %', movement_qty, movement_cost;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.sale_pickups WHERE customer_id = t
      AND sale_item_id = 'size-line' AND kind = 'CANCEL' AND quantity_milliunits = 24000) THEN
    RAISE EXCEPTION 'Cancellation lost its original quantity';
  END IF;
  RAISE NOTICE 'PASS changed carton size: 20 pieces, original cancellation preserved';
  -- A device that did not hear of the new size sends 24 old pieces.
  IF (SELECT string_agg(concat_ws('@', m->>'quantity_milliunits', m->>'unit_cost_mm'), ' ')
      FROM jsonb_array_elements(public.pos_returned_in_size_now(t, jsonb_build_object(
        'stock_operation', jsonb_build_object('source_id', (SELECT id FROM public.sale_pickups
          WHERE customer_id = t AND kind = 'CANCEL')),
        'stock_movements', '[{"id":"o:mv:1","product_id":"size-product",
            "quantity_milliunits":8000,"unit_cost_mm":10000000},
          {"id":"o:mv:2","product_id":"size-product","quantity_milliunits":16000},
          {"id":"o:mv:3","product_id":"other","quantity_milliunits":5}]'::jsonb))
        ->'stock_movements') m) IS DISTINCT FROM '6667@12000000 13333 5' THEN
    RAISE EXCEPTION 'A synced cancellation did not return 20 pieces';
  END IF;
  RAISE NOTICE 'PASS synced cancellation of the old size: 20 pieces in two parts';
  PERFORM public.pos_void_sale(t, 'size-owner', 'size-sale', 'Test size void');
  IF (SELECT on_hand_milliunits FROM public.store_inventory WHERE customer_id = t
      AND store_id = 'size-store' AND product_id = 'size-product' AND deleted_at IS NULL) <> 100000
    OR (SELECT avg_cost_mm FROM public.pos_products WHERE customer_id = t
      AND id = 'size-product') <> 12000000 THEN
    RAISE EXCEPTION 'Void did not restore 100 pieces worth the original cost';
  END IF;
  RAISE NOTICE 'PASS changed carton size void: 20 plus 80 pieces at scaled cost';
END $$;
ROLLBACK;
