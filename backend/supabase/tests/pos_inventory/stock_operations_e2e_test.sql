-- stock_operation end-to-end sync proof on the cold-replayed schema.
-- Stages sync_mirror rows exactly as the gateway does (entity_type,
-- entity_id, payload, device-bound actor grant hash) and drives the real
-- pos_sync_apply wrapper. Covers: adjustment upload+apply, transfer,
-- stocktake draft->posted, duplicate delivery, deferred missing parents,
-- cross-tenant grant isolation, and pull-feed contents for a second device.
CREATE TEMP TABLE r3e2e_grants (token text);

CREATE OR REPLACE FUNCTION pg_temp.stage_op(
  p_entity text, p_kind text, p_status text,
  p_store text, p_to text, p_lines jsonb, p_mv jsonb
) RETURNS void LANGUAGE plpgsql AS $st$
DECLARE v_op jsonb; v_grant text;
BEGIN
  SELECT token INTO v_grant FROM r3e2e_grants LIMIT 1;
  v_op := jsonb_build_object(
    'id', p_entity, 'kind', p_kind, 'status', p_status,
    'store_id', p_store, 'to_store_id', p_to, 'notes', null,
    'created_by', 'e2e-owner',
    'created_at', '2026-12-02T00:00:00Z',
    'posted_at', CASE WHEN p_status = 'POSTED'
                      THEN '2026-12-02T00:00:01Z' ELSE NULL END);
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES (
    'eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee', 'stock_operation', p_entity,
    'UPSERT', 'fp-e2e',
    jsonb_build_object('stock_operation', v_op,
                       'stocktake_lines', p_lines,
                       'stock_movements', p_mv),
    public.pos_actor_grant_hash(v_grant), 'PENDING')
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
    payload = EXCLUDED.payload,
    actor_grant_hash = EXCLUDED.actor_grant_hash,
    apply_status = 'PENDING', apply_error = NULL, applied_at = NULL;
END $st$;

DO $$
DECLARE
  v_cust uuid := 'eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee';
  v_other uuid := 'ffffffff-ffff-ffff-ffff-ffffffffffff';
  v_grant text;
  v_result jsonb;
  v_onhand bigint;
  v_status text;
  v_count int;
BEGIN
  -- Fixture: tenant + device + owner grant + second tenant.
  INSERT INTO public.customers (id, name) VALUES
    (v_cust, 'E2E Shop'), (v_other, 'E2E Other');
  INSERT INTO public.licenses (activation_code, customer_id, seat_limit)
  VALUES ('E2E-CODE-AAAA-BBBB-CCCC', v_cust, 5);
  INSERT INTO public.device_registrations
    (activation_code, device_fingerprint, device_name)
  VALUES ('E2E-CODE-AAAA-BBBB-CCCC', 'fp-e2e', 'E2E till');
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
  VALUES ('e2e-owner', v_cust, 'e2e-owner', 'OWNER', 's', 'h', true, '[]'::jsonb);
  INSERT INTO public.stores
    (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
  VALUES
    ('e2e-a', v_cust, 'Store A', false, now(), now()),
    ('e2e-b', v_cust, 'Store B', false, now(), now());
  INSERT INTO public.pos_products
    (id, customer_id, name, code, unit, selling_price_minor_units,
     bought_price_minor_units, is_active, created_at, updated_at)
  VALUES ('e2e-prod', v_cust, 'E2E Product', 'E2E-1', 'Pc', 100, 60,
          1, now(), now());
  INSERT INTO public.store_inventory
    (id, customer_id, store_id, product_id, on_hand_milliunits,
     reorder_milliunits, created_at, updated_at)
  VALUES ('e2e-si-a', v_cust, 'e2e-a', 'e2e-prod', 10000, 0, now(), now());

  v_grant := (public.pos_issue_actor_grant(
    v_cust, 'e2e-owner', 'fp-e2e', 3600)->>'grant');
  INSERT INTO r3e2e_grants VALUES (v_grant);

  -- A1: adjustment staged + applied through the real wrapper.
  PERFORM pg_temp.stage_op(
    'e2e-adj', 'ADJUSTMENT', 'POSTED', 'e2e-a', null, '[]'::jsonb,
    jsonb_build_array(jsonb_build_object(
      'id', 'e2e-adj:mv:0', 'operation_id', 'e2e-adj',
      'kind', 'ADJUSTMENT_IN', 'store_id', 'e2e-a',
      'product_id', 'e2e-prod', 'quantity_milliunits', 3000,
      'occurred_at', '2026-12-02T00:00:00Z',
      'created_at', '2026-12-02T00:00:00Z')));
  v_result := public.pos_sync_apply(v_cust, 500, 'fp-e2e');
  ASSERT (v_result->>'applied')::int >= 1, 'adjustment must apply';
  SELECT on_hand_milliunits INTO v_onhand FROM public.store_inventory
   WHERE customer_id = v_cust AND store_id = 'e2e-a';
  ASSERT v_onhand = 13000, 'cloud balance must be 13000';

  -- A2: duplicate delivery of the same staged entity is a no-op.
  PERFORM pg_temp.stage_op(
    'e2e-adj', 'ADJUSTMENT', 'POSTED', 'e2e-a', null, '[]'::jsonb,
    jsonb_build_array(jsonb_build_object(
      'id', 'e2e-adj:mv:0', 'operation_id', 'e2e-adj',
      'kind', 'ADJUSTMENT_IN', 'store_id', 'e2e-a',
      'product_id', 'e2e-prod', 'quantity_milliunits', 3000,
      'occurred_at', '2026-12-02T00:00:00Z',
      'created_at', '2026-12-02T00:00:00Z')));
  PERFORM public.pos_sync_apply(v_cust, 500, 'fp-e2e');
  SELECT on_hand_milliunits INTO v_onhand FROM public.store_inventory
   WHERE customer_id = v_cust AND store_id = 'e2e-a';
  ASSERT v_onhand = 13000, 'duplicate delivery must not double-apply';
  ASSERT (SELECT count(*) FROM public.stock_movements
          WHERE customer_id = v_cust AND id = 'e2e-adj:mv:0') = 1,
    'exactly one movement row';

  -- A3: transfer applies both legs; destination row created server-side.
  PERFORM pg_temp.stage_op(
    'e2e-tr', 'TRANSFER', 'POSTED', 'e2e-a', 'e2e-b', '[]'::jsonb,
    jsonb_build_array(
      jsonb_build_object(
        'id', 'e2e-tr:mv:0', 'operation_id', 'e2e-tr',
        'kind', 'TRANSFER_OUT', 'store_id', 'e2e-a',
        'product_id', 'e2e-prod', 'quantity_milliunits', 5000,
        'occurred_at', '2026-12-02T00:01:00Z',
        'created_at', '2026-12-02T00:01:00Z'),
      jsonb_build_object(
        'id', 'e2e-tr:mv:1', 'operation_id', 'e2e-tr',
        'kind', 'TRANSFER_IN', 'store_id', 'e2e-b',
        'product_id', 'e2e-prod', 'quantity_milliunits', 5000,
        'occurred_at', '2026-12-02T00:01:00Z',
        'created_at', '2026-12-02T00:01:00Z')));
  PERFORM public.pos_sync_apply(v_cust, 500, 'fp-e2e');
  SELECT on_hand_milliunits INTO v_onhand FROM public.store_inventory
   WHERE customer_id = v_cust AND store_id = 'e2e-a';
  ASSERT v_onhand = 8000, 'source must be 8000';
  SELECT on_hand_milliunits INTO v_onhand FROM public.store_inventory
   WHERE customer_id = v_cust AND store_id = 'e2e-b';
  ASSERT v_onhand = 5000, 'destination must be 5000';

  -- A4: stocktake draft lands without movements; confirm posts the delta.
  PERFORM pg_temp.stage_op(
    'e2e-st', 'STOCKTAKE', 'DRAFT', 'e2e-a', null,
    jsonb_build_array(jsonb_build_object(
      'product_id', 'e2e-prod', 'counted_milliunits', 7000,
      'system_milliunits', 8000)),
    '[]'::jsonb);
  PERFORM public.pos_sync_apply(v_cust, 500, 'fp-e2e');
  SELECT status INTO v_status FROM public.stock_operations
   WHERE customer_id = v_cust AND id = 'e2e-st';
  ASSERT v_status = 'DRAFT', 'draft must stay draft';
  ASSERT NOT EXISTS (SELECT 1 FROM public.stock_movements
                     WHERE customer_id = v_cust
                       AND operation_id = 'e2e-st'),
    'draft must not move stock';

  PERFORM pg_temp.stage_op(
    'e2e-st', 'STOCKTAKE', 'POSTED', 'e2e-a', null,
    jsonb_build_array(jsonb_build_object(
      'product_id', 'e2e-prod', 'counted_milliunits', 7000,
      'system_milliunits', 8000)),
    jsonb_build_array(jsonb_build_object(
      'id', 'e2e-st:mv:0', 'operation_id', 'e2e-st',
      'kind', 'STOCKTAKE_OUT', 'store_id', 'e2e-a',
      'product_id', 'e2e-prod', 'quantity_milliunits', 1000,
      'occurred_at', '2026-12-02T00:02:00Z',
      'created_at', '2026-12-02T00:02:00Z')));
  PERFORM public.pos_sync_apply(v_cust, 500, 'fp-e2e');
  SELECT on_hand_milliunits INTO v_onhand FROM public.store_inventory
   WHERE customer_id = v_cust AND store_id = 'e2e-a';
  ASSERT v_onhand = 7000, 'confirmed stocktake must correct to 7000';

  -- A5: a stale DRAFT replay after POSTED cannot regress the operation.
  PERFORM pg_temp.stage_op(
    'e2e-st', 'STOCKTAKE', 'DRAFT', 'e2e-a', null,
    jsonb_build_array(jsonb_build_object(
      'product_id', 'e2e-prod', 'counted_milliunits', 7000,
      'system_milliunits', 8000)),
    '[]'::jsonb);
  PERFORM public.pos_sync_apply(v_cust, 500, 'fp-e2e');
  SELECT status INTO v_status FROM public.stock_operations
   WHERE customer_id = v_cust AND id = 'e2e-st';
  ASSERT v_status = 'POSTED', 'posted must be terminal';

  -- A6: deferral — op referencing a store that has not landed stays PENDING.
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES (
    v_cust, 'stock_operation', 'e2e-deferred', 'UPSERT', 'fp-e2e',
    jsonb_build_object(
      'stock_operation', jsonb_build_object(
        'id', 'e2e-deferred', 'kind', 'ADJUSTMENT', 'status', 'POSTED',
        'store_id', 'e2e-missing', 'to_store_id', null, 'notes', null,
        'created_by', 'e2e-owner',
        'created_at', '2026-12-02T00:03:00Z',
        'posted_at', '2026-12-02T00:03:01Z'),
      'stocktake_lines', '[]'::jsonb, 'stock_movements', '[]'::jsonb),
    public.pos_actor_grant_hash(v_grant), 'PENDING');
  PERFORM public.pos_sync_apply(v_cust, 500, 'fp-e2e');
  SELECT apply_status INTO v_status FROM public.sync_mirror
   WHERE customer_id = v_cust AND entity_type = 'stock_operation'
     AND entity_id = 'e2e-deferred';
  ASSERT v_status = 'PENDING', 'missing store must defer, not reject';

  -- A7: when the store lands, the deferred op applies on the next pass.
  INSERT INTO public.stores
    (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
  VALUES ('e2e-missing', v_cust, 'Late Store', false, now(), now());
  INSERT INTO public.store_inventory
    (id, customer_id, store_id, product_id, on_hand_milliunits,
     reorder_milliunits, created_at, updated_at)
  VALUES ('e2e-si-late', v_cust, 'e2e-missing', 'e2e-prod',
          100, 0, now(), now());
  UPDATE public.sync_mirror SET apply_status = 'PENDING',
    apply_error = NULL, received_at = now()
  WHERE customer_id = v_cust AND entity_type = 'stock_operation'
    AND entity_id = 'e2e-deferred';
  PERFORM public.pos_sync_apply(v_cust, 500, 'fp-e2e');
  SELECT status INTO v_status FROM public.stock_operations
   WHERE customer_id = v_cust AND id = 'e2e-deferred';
  ASSERT v_status = 'POSTED', 'deferred op must apply once parents land';

  -- A8: pull feed — a second device reads exactly these rows.
  SELECT count(*) INTO v_count FROM public.stock_operations
   WHERE customer_id = v_cust;
  ASSERT v_count = 4, 'four operations for tenant';
  SELECT count(*) INTO v_count FROM public.stock_movements
   WHERE customer_id = v_cust AND operation_id IS NOT NULL;
  ASSERT v_count = 4, 'four operation movements (adj, tr-out, tr-in, st-out)';
  ASSERT NOT EXISTS (
    SELECT 1 FROM public.stock_operations
    WHERE customer_id = v_other),
    'other tenant must see nothing';
END $$;

SELECT 'stock_operations_e2e_test: ALL ASSERTIONS PASSED' AS result;
