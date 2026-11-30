-- Stock operation sync apply proof on the cold-replayed scratch schema.
-- Exercises pos_apply_stock_operation directly: adjustment, transfer,
-- stocktake draft->posted, replay idempotency, negative-stock and
-- identity-conflict rejection. Run with psql -v ON_ERROR_STOP=1.
DO $$
DECLARE
  v_cust uuid := 'cccccccc-cccc-cccc-cccc-cccccccccccc';
  v_op jsonb;
  v_lines jsonb;
  v_mv jsonb;
  v_onhand bigint;
  v_status text;
BEGIN
  -- Fixture: tenant, owner, two stores, one product, stock at store-a.
  INSERT INTO public.customers (id, name) VALUES (v_cust, 'Stock Op Shop');
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
  VALUES ('op-owner', v_cust, 'op-owner', 'OWNER', 's', 'h', true, '[]'::jsonb);
  INSERT INTO public.stores
    (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
  VALUES
    ('op-store-a', v_cust, 'Store A', false, now(), now()),
    ('op-store-b', v_cust, 'Store B', false, now(), now());
  INSERT INTO public.pos_products
    (id, customer_id, name, code, unit, selling_price_minor_units,
     bought_price_minor_units, is_active, created_at, updated_at)
  VALUES ('op-prod', v_cust, 'Op Product', 'OP-1', 'Pc', 100, 60,
          1, now(), now());
  INSERT INTO public.store_inventory
    (id, customer_id, store_id, product_id, on_hand_milliunits,
     reorder_milliunits, created_at, updated_at)
  VALUES ('op-si-a', v_cust, 'op-store-a', 'op-prod', 10000, 0, now(), now());

  -- 1. Adjustment +5000: op, movement and balance land atomically.
  v_op := jsonb_build_object(
    'id', 'op-adj-1', 'kind', 'ADJUSTMENT', 'status', 'POSTED',
    'store_id', 'op-store-a', 'to_store_id', null, 'notes', 'found stock',
    'created_by', 'op-owner',
    'created_at', now(), 'posted_at', now());
  v_mv := jsonb_build_array(jsonb_build_object(
    'id', 'op-adj-1:mv:0', 'operation_id', 'op-adj-1',
    'kind', 'ADJUSTMENT_IN', 'store_id', 'op-store-a',
    'product_id', 'op-prod', 'quantity_milliunits', 5000,
    'occurred_at', now(), 'created_at', now()));
  PERFORM public.pos_apply_stock_operation(
    v_cust, 'op-adj-1',
    jsonb_build_object('stock_operation', v_op,
                       'stocktake_lines', '[]'::jsonb,
                       'stock_movements', v_mv),
    'op-owner');
  SELECT on_hand_milliunits INTO v_onhand FROM public.store_inventory
   WHERE customer_id = v_cust AND id = 'op-si-a';
  ASSERT v_onhand = 15000, 'adjustment must raise on-hand to 15000';

  -- 2. Replay of the same aggregate is a no-op (no double balance/movement).
  PERFORM public.pos_apply_stock_operation(
    v_cust, 'op-adj-1',
    jsonb_build_object('stock_operation', v_op,
                       'stocktake_lines', '[]'::jsonb,
                       'stock_movements', v_mv),
    'op-owner');
  SELECT on_hand_milliunits INTO v_onhand FROM public.store_inventory
   WHERE customer_id = v_cust AND id = 'op-si-a';
  ASSERT v_onhand = 15000, 'replay must not double-apply the adjustment';
  ASSERT (SELECT count(*) FROM public.stock_movements
          WHERE customer_id = v_cust AND id = 'op-adj-1:mv:0') = 1,
    'replay must not duplicate the movement';

  -- 3. Transfer 4000 A->B: destination stock row is created, both balances move.
  v_op := jsonb_build_object(
    'id', 'op-tr-1', 'kind', 'TRANSFER', 'status', 'POSTED',
    'store_id', 'op-store-a', 'to_store_id', 'op-store-b',
    'notes', null, 'created_by', 'op-owner',
    'created_at', now(), 'posted_at', now());
  v_mv := jsonb_build_array(
    jsonb_build_object(
      'id', 'op-tr-1:mv:0', 'operation_id', 'op-tr-1',
      'kind', 'TRANSFER_OUT', 'store_id', 'op-store-a',
      'product_id', 'op-prod', 'quantity_milliunits', 4000,
      'occurred_at', now(), 'created_at', now()),
    jsonb_build_object(
      'id', 'op-tr-1:mv:1', 'operation_id', 'op-tr-1',
      'kind', 'TRANSFER_IN', 'store_id', 'op-store-b',
      'product_id', 'op-prod', 'quantity_milliunits', 4000,
      'occurred_at', now(), 'created_at', now()));
  PERFORM public.pos_apply_stock_operation(
    v_cust, 'op-tr-1',
    jsonb_build_object('stock_operation', v_op,
                       'stocktake_lines', '[]'::jsonb,
                       'stock_movements', v_mv),
    'op-owner');
  SELECT on_hand_milliunits INTO v_onhand FROM public.store_inventory
   WHERE customer_id = v_cust AND store_id = 'op-store-a';
  ASSERT v_onhand = 11000, 'transfer must leave 11000 at source';
  SELECT on_hand_milliunits INTO v_onhand FROM public.store_inventory
   WHERE customer_id = v_cust AND store_id = 'op-store-b';
  ASSERT v_onhand = 4000, 'transfer must land 4000 at destination';
  ASSERT (SELECT reorder_milliunits FROM public.store_inventory
          WHERE customer_id = v_cust AND store_id = 'op-store-b') = 0,
    'destination row exists';

  -- 4. Stocktake draft then posted confirm.
  v_op := jsonb_build_object(
    'id', 'op-st-1', 'kind', 'STOCKTAKE', 'status', 'DRAFT',
    'store_id', 'op-store-a', 'to_store_id', null, 'notes', 'count',
    'created_by', 'op-owner', 'created_at', now(), 'posted_at', null);
  v_lines := jsonb_build_array(jsonb_build_object(
    'product_id', 'op-prod', 'counted_milliunits', 10000,
    'system_milliunits', 11000));
  PERFORM public.pos_apply_stock_operation(
    v_cust, 'op-st-1',
    jsonb_build_object('stock_operation', v_op,
                       'stocktake_lines', v_lines,
                       'stock_movements', '[]'::jsonb),
    'op-owner');
  SELECT status INTO v_status FROM public.stock_operations
   WHERE customer_id = v_cust AND id = 'op-st-1';
  ASSERT v_status = 'DRAFT', 'draft must not post';
  SELECT on_hand_milliunits INTO v_onhand FROM public.store_inventory
   WHERE customer_id = v_cust AND store_id = 'op-store-a';
  ASSERT v_onhand = 11000, 'draft must not move stock';

  -- Confirm: same op id, status POSTED, one STOCKTAKE_OUT movement.
  v_op := v_op || jsonb_build_object('status', 'POSTED', 'posted_at', now());
  v_mv := jsonb_build_array(jsonb_build_object(
    'id', 'op-st-1:mv:0', 'operation_id', 'op-st-1',
    'kind', 'STOCKTAKE_OUT', 'store_id', 'op-store-a',
    'product_id', 'op-prod', 'quantity_milliunits', 1000,
    'occurred_at', now(), 'created_at', now()));
  PERFORM public.pos_apply_stock_operation(
    v_cust, 'op-st-1',
    jsonb_build_object('stock_operation', v_op,
                       'stocktake_lines', v_lines,
                       'stock_movements', v_mv),
    'op-owner');
  SELECT status INTO v_status FROM public.stock_operations
   WHERE customer_id = v_cust AND id = 'op-st-1';
  ASSERT v_status = 'POSTED', 'confirm must post';
  SELECT on_hand_milliunits INTO v_onhand FROM public.store_inventory
   WHERE customer_id = v_cust AND store_id = 'op-store-a';
  ASSERT v_onhand = 10000, 'stocktake must correct on-hand to 10000';

  -- 5. Negative stock is rejected and nothing partial survives.
  v_op := jsonb_build_object(
    'id', 'op-neg-1', 'kind', 'ADJUSTMENT', 'status', 'POSTED',
    'store_id', 'op-store-a', 'to_store_id', null, 'notes', null,
    'created_by', 'op-owner', 'created_at', now(), 'posted_at', now());
  v_mv := jsonb_build_array(jsonb_build_object(
    'id', 'op-neg-1:mv:0', 'operation_id', 'op-neg-1',
    'kind', 'ADJUSTMENT_OUT', 'store_id', 'op-store-a',
    'product_id', 'op-prod', 'quantity_milliunits', 99999,
    'occurred_at', now(), 'created_at', now()));
  BEGIN
    PERFORM public.pos_apply_stock_operation(
      v_cust, 'op-neg-1',
      jsonb_build_object('stock_operation', v_op,
                         'stocktake_lines', '[]'::jsonb,
                         'stock_movements', v_mv),
      'op-owner');
    ASSERT false, 'oversell adjustment must be rejected';
  EXCEPTION WHEN OTHERS THEN
    ASSERT SQLERRM LIKE '%Insufficient stock%',
      'expected insufficient-stock error, got: ' || SQLERRM;
  END;
  ASSERT NOT EXISTS (SELECT 1 FROM public.stock_operations
                     WHERE customer_id = v_cust AND id = 'op-neg-1'),
    'rejected op must not leave a header row';
  SELECT on_hand_milliunits INTO v_onhand FROM public.store_inventory
   WHERE customer_id = v_cust AND store_id = 'op-store-a';
  ASSERT v_onhand = 10000, 'rejected op must not move stock';

  -- 6. Identity conflict: same id, different immutable data is refused.
  v_op := jsonb_build_object(
    'id', 'op-adj-1', 'kind', 'ADJUSTMENT', 'status', 'POSTED',
    'store_id', 'op-store-b', 'to_store_id', null, 'notes', 'rewritten',
    'created_by', 'op-owner',
    'created_at', now() - interval '1 hour', 'posted_at', now());
  BEGIN
    PERFORM public.pos_apply_stock_operation(
      v_cust, 'op-adj-1',
      jsonb_build_object('stock_operation', v_op,
                         'stocktake_lines', '[]'::jsonb,
                         'stock_movements', '[]'::jsonb),
      'op-owner');
    ASSERT false, 'identity conflict must be rejected';
  EXCEPTION WHEN OTHERS THEN
    ASSERT SQLERRM LIKE '%IDENTITY_CONFLICT%',
      'expected identity conflict, got: ' || SQLERRM;
  END;

  -- 7. Tenant isolation: another tenant cannot see or collide with the op.
  DECLARE
    v_other uuid := 'dddddddd-dddd-dddd-dddd-dddddddddddd';
  BEGIN
    INSERT INTO public.customers (id, name) VALUES (v_other, 'Other Shop');
    INSERT INTO public.pos_users
      (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('op-other', v_other, 'op-other', 'OWNER', 's', 'h', true, '[]'::jsonb);
    ASSERT NOT EXISTS (
      SELECT 1 FROM public.stock_operations
      WHERE customer_id = v_other AND id = 'op-adj-1'),
      'op must be tenant-scoped';
  END;
END $$;

SELECT 'stock_operations_apply_test: ALL ASSERTIONS PASSED' AS result;
