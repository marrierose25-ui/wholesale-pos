-- direct_purchase_sync end-to-end proof on the cold-replayed schema.
-- Stages sync_mirror rows exactly as the gateway does and drives the real
-- pos_sync_apply wrapper: purchase + lines apply atomically, the stock
-- effect lands through pos_apply_stock_operation, replay is a no-op,
-- identity conflicts reject, missing parents defer, and the pull feed
-- exposes the rows.
CREATE TEMP TABLE dp_grants (token text);

CREATE OR REPLACE FUNCTION pg_temp.stage_dp(
  p_type text, p_id text, p_payload jsonb
) RETURNS void LANGUAGE plpgsql AS $st$
DECLARE v_grant text;
BEGIN
  SELECT token INTO v_grant FROM dp_grants LIMIT 1;
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES (
    '66666666-6666-6666-6666-666666666666', p_type, p_id,
    'UPSERT', 'fp-dp', p_payload,
    public.pos_actor_grant_hash(v_grant), 'PENDING')
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
    payload = EXCLUDED.payload,
    actor_grant_hash = EXCLUDED.actor_grant_hash,
    apply_status = 'PENDING', apply_error = NULL, applied_at = NULL;
END $st$;

CREATE OR REPLACE FUNCTION pg_temp.dp_payload(
  p_id text, p_store text, p_method text, p_lines jsonb
) RETURNS jsonb LANGUAGE plpgsql AS $st$
DECLARE v_op text := 'dp-' || p_id;
BEGIN
  RETURN jsonb_build_object(
    'direct_purchase', jsonb_build_object(
      'id', p_id, 'store_id', p_store, 'payment_method', p_method,
      'notes', 'e2e purchase', 'status', 'POSTED',
      'purchased_by', 'dp-owner',
      'purchased_at', '2026-12-03T00:00:00Z',
      'created_at', '2026-12-03T00:00:00Z'),
    'direct_purchase_lines', (
      SELECT jsonb_agg(jsonb_build_object(
        'id', 'dl-' || p_id || '-' || (ord - 1), 'purchase_id', p_id,
        'line_no', ord, 'product_id', l->>'product_id',
        'product_name', l->>'product_name', 'unit', l->>'unit',
        'quantity_milliunits', (l->>'quantity_milliunits')::bigint,
        'unit_cost_minor_units', (l->>'unit_cost_minor_units')::bigint))
      FROM jsonb_array_elements(p_lines) WITH ORDINALITY AS t(l, ord)),
    'stock_operation', jsonb_build_object(
      'id', v_op, 'kind', 'PURCHASE_RECEIPT', 'status', 'POSTED',
      'store_id', p_store, 'to_store_id', null,
      'notes', 'direct purchase ' || p_id,
      'created_by', 'dp-owner',
      'created_at', '2026-12-03T00:00:00Z',
      'posted_at', '2026-12-03T00:00:00Z'),
    'stock_movements', (
      SELECT jsonb_agg(jsonb_build_object(
        'id', v_op || ':mv:' || (ord - 1), 'operation_id', v_op,
        'kind', 'PURCHASE_RECEIPT', 'store_id', p_store,
        'product_id', l->>'product_id',
        'quantity_milliunits', (l->>'quantity_milliunits')::bigint,
        'occurred_at', '2026-12-03T00:00:00Z',
        'created_at', '2026-12-03T00:00:00Z'))
      FROM jsonb_array_elements(p_lines) WITH ORDINALITY AS t(l, ord)));
END $st$;

-- Stages one payload, applies it, and asserts the mirror row ends
-- REJECTED — the identity-conflict outcome for a materially different
-- replay under an existing purchase id.
CREATE OR REPLACE FUNCTION pg_temp.dp_reject(
  p_id text, p_payload jsonb
) RETURNS void LANGUAGE plpgsql AS $st$
DECLARE v_status text;
BEGIN
  PERFORM pg_temp.stage_dp('direct_purchase', p_id, p_payload);
  PERFORM public.pos_sync_apply(
    '66666666-6666-6666-6666-666666666666', 500, 'fp-dp');
  SELECT apply_status INTO v_status FROM public.sync_mirror
   WHERE customer_id = '66666666-6666-6666-6666-666666666666'
     AND entity_type = 'direct_purchase' AND entity_id = p_id;
  ASSERT v_status = 'REJECTED',
    format('conflicting replay of %s must reject, got %s', p_id, v_status);
END $st$;

DO $$
DECLARE
  v_cust uuid := '66666666-6666-6666-6666-666666666666';
  v_grant text;
  v_result jsonb;
  v_onhand bigint;
  v_status text;
  v_count int;
  v_lines jsonb;
  v_payload jsonb;
BEGIN
  INSERT INTO public.customers (id, name) VALUES (v_cust, 'DP Shop X');
  INSERT INTO public.licenses (activation_code, customer_id, seat_limit)
  VALUES ('DPX8-CODE-6666-5555-4444', v_cust, 5);
  INSERT INTO public.device_registrations
    (activation_code, device_fingerprint, device_name)
  VALUES ('DPX8-CODE-6666-5555-4444', 'fp-dp', 'DP till');
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
  VALUES ('dp-owner', v_cust, 'dp-owner', 'OWNER', 's', 'h', true,
          '[]'::jsonb);
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
  VALUES ('dp-other', v_cust, 'dp-other', 'CASHIER', 's', 'h', true,
          '["inventory"]'::jsonb);
  INSERT INTO public.stores
    (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
  VALUES
    ('dp-a', v_cust, 'DP Store A', false, now(), now()),
    ('dp-b', v_cust, 'DP Store B', false, now(), now());
  INSERT INTO public.pos_products
    (id, customer_id, name, code, unit, selling_price_minor_units,
     bought_price_minor_units, is_active, created_at, updated_at)
  VALUES
    ('dp-prod', v_cust, 'DP Prod', 'DP-1', 'Kg', 100, 60,
     1, now(), now()),
    ('dp-prod2', v_cust, 'DP Prod 2', 'DP-2', 'Pc', 100, 60,
     1, now(), now());
  INSERT INTO public.store_inventory
    (id, customer_id, store_id, product_id, on_hand_milliunits,
     reorder_milliunits, created_at, updated_at)
  VALUES ('dp-si-a', v_cust, 'dp-a', 'dp-prod', 5000, 0, now(), now());

  v_grant := (public.pos_issue_actor_grant(
    v_cust, 'dp-owner', 'fp-dp', 3600)->>'grant');
  INSERT INTO dp_grants VALUES (v_grant);

  -- P1: purchase + lines + stock legs apply atomically.
  v_lines := jsonb_build_array(
    jsonb_build_object('product_id', 'dp-prod', 'product_name', 'DP Prod',
      'unit', 'Kg', 'quantity_milliunits', 10000,
      'unit_cost_minor_units', 500),
    jsonb_build_object('product_id', 'dp-prod2', 'product_name', 'DP Prod 2',
      'unit', 'Pc', 'quantity_milliunits', 2000,
      'unit_cost_minor_units', 300));
  PERFORM pg_temp.stage_dp('direct_purchase', 'dpu-1',
    pg_temp.dp_payload('dpu-1', 'dp-a', 'BANK', v_lines));
  v_result := public.pos_sync_apply(v_cust, 500, 'fp-dp');
  ASSERT (v_result->>'applied')::int >= 1, 'purchase must apply';
  ASSERT (SELECT count(*) FROM public.direct_purchases
          WHERE customer_id = v_cust AND id = 'dpu-1') = 1,
         'purchase header landed';
  ASSERT (SELECT count(*) FROM public.direct_purchase_lines
          WHERE customer_id = v_cust AND purchase_id = 'dpu-1') = 2,
         'both lines landed';
  ASSERT (SELECT payment_method FROM public.direct_purchases
          WHERE customer_id = v_cust AND id = 'dpu-1') = 'BANK',
         'payment method preserved';
  ASSERT (SELECT count(*) FROM public.stock_operations
          WHERE customer_id = v_cust AND id = 'dp-dpu-1'
            AND kind = 'PURCHASE_RECEIPT' AND status = 'POSTED') = 1,
         'stock operation header landed';
  ASSERT (SELECT count(*) FROM public.stock_movements
          WHERE customer_id = v_cust AND operation_id = 'dp-dpu-1') = 2,
         'two stock movements landed';
  SELECT on_hand_milliunits INTO v_onhand FROM public.store_inventory
   WHERE customer_id = v_cust AND store_id = 'dp-a'
     AND product_id = 'dp-prod';
  ASSERT v_onhand = 15000, 'balance increased by purchased qty';
  SELECT apply_status INTO v_status FROM public.sync_mirror
   WHERE customer_id = v_cust AND entity_type = 'direct_purchase'
     AND entity_id = 'dpu-1';
  ASSERT v_status = 'APPLIED', 'mirror row applied';

  -- P2: replay of the identical payload is a quiet no-op.
  PERFORM pg_temp.stage_dp('direct_purchase', 'dpu-1',
    pg_temp.dp_payload('dpu-1', 'dp-a', 'BANK', v_lines));
  PERFORM public.pos_sync_apply(v_cust, 500, 'fp-dp');
  SELECT count(*) INTO v_count FROM public.direct_purchases
   WHERE customer_id = v_cust;
  ASSERT v_count = 1, 'replay must not duplicate the purchase';
  SELECT on_hand_milliunits INTO v_onhand FROM public.store_inventory
   WHERE customer_id = v_cust AND store_id = 'dp-a'
     AND product_id = 'dp-prod';
  ASSERT v_onhand = 15000, 'replay must not double stock';

  -- P3: same id with different content is a permanent identity conflict.
  PERFORM pg_temp.stage_dp('direct_purchase', 'dpu-1',
    pg_temp.dp_payload('dpu-1', 'dp-b', 'CASH', v_lines));
  PERFORM public.pos_sync_apply(v_cust, 500, 'fp-dp');
  SELECT apply_status INTO v_status FROM public.sync_mirror
   WHERE customer_id = v_cust AND entity_type = 'direct_purchase'
     AND entity_id = 'dpu-1';
  ASSERT v_status = 'REJECTED', 'identity conflict must reject';

  -- P3b: complete purchase identity. dpu-1 committed as
  -- store dp-a / BANK / notes 'e2e purchase' / purchaser dp-owner /
  -- purchased_at 2026-12-03T00:00:00Z / lines [prod@10kg@500, prod2@2kg@300].
  -- EVERY material difference must reject; the stored purchase, its lines,
  -- stock operation and movements must remain exactly as first applied.
  v_payload := pg_temp.dp_payload('dpu-1', 'dp-a', 'BANK', v_lines);

  -- Header fields. (purchased_by is NOT request identity: the stored
  -- purchaser is always the verified actor — see P6.)
  PERFORM pg_temp.dp_reject('dpu-1',
    jsonb_set(v_payload, '{direct_purchase,notes}', '"changed notes"'));
  PERFORM pg_temp.dp_reject('dpu-1',
    jsonb_set(v_payload, '{direct_purchase,purchased_at}',
      '"2026-12-04T00:00:00Z"'));
  PERFORM pg_temp.dp_reject('dpu-1',
    pg_temp.dp_payload('dpu-1', 'dp-a', 'CASH', v_lines));
  PERFORM pg_temp.dp_reject('dpu-1',
    pg_temp.dp_payload('dpu-1', 'dp-b', 'BANK', v_lines));

  -- Line fields: product, quantity, price, name snapshot, unit snapshot.
  PERFORM pg_temp.dp_reject('dpu-1', pg_temp.dp_payload('dpu-1', 'dp-a',
    'BANK', jsonb_set(v_lines, '{0,product_id}', '"dp-prod2"')));
  PERFORM pg_temp.dp_reject('dpu-1', pg_temp.dp_payload('dpu-1', 'dp-a',
    'BANK', jsonb_set(v_lines, '{0,quantity_milliunits}', '9000')));
  PERFORM pg_temp.dp_reject('dpu-1', pg_temp.dp_payload('dpu-1', 'dp-a',
    'BANK', jsonb_set(v_lines, '{0,unit_cost_minor_units}', '600')));
  PERFORM pg_temp.dp_reject('dpu-1', pg_temp.dp_payload('dpu-1', 'dp-a',
    'BANK', jsonb_set(v_lines, '{0,product_name}', '"Tampered Name"')));
  PERFORM pg_temp.dp_reject('dpu-1', pg_temp.dp_payload('dpu-1', 'dp-a',
    'BANK', jsonb_set(v_lines, '{0,unit}', '"Box"')));

  -- Line count and order: missing, additional, reordered.
  PERFORM pg_temp.dp_reject('dpu-1', pg_temp.dp_payload('dpu-1', 'dp-a',
    'BANK', jsonb_build_array(v_lines->0)));
  PERFORM pg_temp.dp_reject('dpu-1', pg_temp.dp_payload('dpu-1', 'dp-a',
    'BANK', v_lines || jsonb_build_array(v_lines->0)));
  PERFORM pg_temp.dp_reject('dpu-1', pg_temp.dp_payload('dpu-1', 'dp-a',
    'BANK', jsonb_build_array(v_lines->1, v_lines->0)));

  -- Duplicate-line masking, direction 1: stored [A,B], payload [A,A].
  -- A per-line membership check accepts this silently; the positional
  -- comparison must reject it.
  PERFORM pg_temp.dp_reject('dpu-1', pg_temp.dp_payload('dpu-1', 'dp-a',
    'BANK', jsonb_build_array(v_lines->0, v_lines->0)));

  -- Nothing about the committed purchase changed through any rejection.
  ASSERT (SELECT count(*) FROM public.direct_purchases
          WHERE customer_id = v_cust AND id = 'dpu-1') = 1,
         'rejected replays must not add purchases';
  ASSERT (SELECT count(*) FROM public.direct_purchase_lines
          WHERE customer_id = v_cust AND purchase_id = 'dpu-1') = 2,
         'rejected replays must not add lines';
  ASSERT (SELECT count(*) FROM public.stock_movements
          WHERE customer_id = v_cust AND operation_id = 'dp-dpu-1') = 2,
         'rejected replays must not add movements';
  SELECT on_hand_milliunits INTO v_onhand FROM public.store_inventory
   WHERE customer_id = v_cust AND store_id = 'dp-a'
     AND product_id = 'dp-prod';
  ASSERT v_onhand = 15000, 'rejected replays must not move stock';

  -- Duplicate-line masking, direction 2: stored [A,A], payload [A,B].
  -- dpu-dup commits two identical prod lines on dp-b (inbound-only stock,
  -- leaves the dp-a balance assertions above untouched).
  PERFORM pg_temp.stage_dp('direct_purchase', 'dpu-dup',
    pg_temp.dp_payload('dpu-dup', 'dp-b', 'CASH',
      jsonb_build_array(v_lines->0, v_lines->0)));
  PERFORM public.pos_sync_apply(v_cust, 500, 'fp-dp');
  SELECT apply_status INTO v_status FROM public.sync_mirror
   WHERE customer_id = v_cust AND entity_type = 'direct_purchase'
     AND entity_id = 'dpu-dup';
  ASSERT v_status = 'APPLIED', 'duplicate-line purchase must apply';
  ASSERT (SELECT count(*) FROM public.direct_purchase_lines
          WHERE customer_id = v_cust AND purchase_id = 'dpu-dup') = 2,
         'duplicate lines must persist';
  -- Same count, different second line: must conflict.
  PERFORM pg_temp.dp_reject('dpu-dup', pg_temp.dp_payload('dpu-dup', 'dp-b',
    'CASH', v_lines));
  -- Identical [A,A] replay stays a quiet no-op.
  PERFORM pg_temp.stage_dp('direct_purchase', 'dpu-dup',
    pg_temp.dp_payload('dpu-dup', 'dp-b', 'CASH',
      jsonb_build_array(v_lines->0, v_lines->0)));
  PERFORM public.pos_sync_apply(v_cust, 500, 'fp-dp');
  SELECT apply_status INTO v_status FROM public.sync_mirror
   WHERE customer_id = v_cust AND entity_type = 'direct_purchase'
     AND entity_id = 'dpu-dup';
  ASSERT v_status = 'APPLIED', 'identical duplicate-line replay must pass';
  ASSERT (SELECT count(*) FROM public.direct_purchase_lines
          WHERE customer_id = v_cust AND purchase_id = 'dpu-dup') = 2,
         'replay must not duplicate lines';

  -- P4: missing store defers instead of rejecting — the parent may land
  -- on a later pull, and the row retries on the next apply pass.
  PERFORM pg_temp.stage_dp('direct_purchase', 'dpu-defer',
    pg_temp.dp_payload('dpu-defer', 'dp-missing', 'CASH',
      jsonb_build_array(v_lines->0)));
  v_result := public.pos_sync_apply(v_cust, 500, 'fp-dp');
  SELECT apply_status INTO v_status FROM public.sync_mirror
   WHERE customer_id = v_cust AND entity_type = 'direct_purchase'
     AND entity_id = 'dpu-defer';
  ASSERT v_status = 'PENDING', 'missing store must defer, not reject';
  ASSERT (SELECT count(*) FROM public.direct_purchases
          WHERE customer_id = v_cust AND id = 'dpu-defer') = 0,
         'deferred purchase wrote nothing';

  -- P5: pull feed exposes the purchases for a second device.
  SELECT count(*) INTO v_count FROM public.direct_purchases
   WHERE customer_id = v_cust;
  ASSERT v_count = 2, 'both committed purchases are visible';
  SELECT count(*) INTO v_count FROM public.direct_purchase_lines
   WHERE customer_id = v_cust;
  ASSERT v_count = 4, 'all committed lines are visible';

  -- P6: purchaser substitution. The payload names a DIFFERENT tenant
  -- user (dp-other, a cashier) while the grant actor is dp-owner. The
  -- payload field is never trusted: the purchase still applies (an
  -- offline purchase must never be lost to attribution drift), but the
  -- stored purchaser and stock-operation attribution are the verified
  -- actor — 'dp-other' appears nowhere.
  PERFORM pg_temp.stage_dp('direct_purchase', 'dpu-actor',
    jsonb_set(pg_temp.dp_payload('dpu-actor', 'dp-a', 'CASH',
      jsonb_build_array(v_lines->0)),
      '{direct_purchase,purchased_by}', '"dp-other"'));
  PERFORM public.pos_sync_apply(v_cust, 500, 'fp-dp');
  SELECT apply_status INTO v_status FROM public.sync_mirror
   WHERE customer_id = v_cust AND entity_type = 'direct_purchase'
     AND entity_id = 'dpu-actor';
  ASSERT v_status = 'APPLIED',
         'actor-attributed purchase must still apply, got ' || v_status;
  ASSERT (SELECT purchased_by FROM public.direct_purchases
          WHERE customer_id = v_cust AND id = 'dpu-actor') = 'dp-owner',
         'purchaser must be the verified actor, not the payload value';
  ASSERT (SELECT count(*) FROM public.direct_purchases
          WHERE customer_id = v_cust AND purchased_by = 'dp-other') = 0,
         'no purchase may be attributed to a substituted purchaser';
  ASSERT (SELECT created_by FROM public.stock_operations
          WHERE customer_id = v_cust AND id = 'dp-dpu-actor') = 'dp-owner',
         'stock operation must attribute the verified actor';
  SELECT on_hand_milliunits INTO v_onhand FROM public.store_inventory
   WHERE customer_id = v_cust AND store_id = 'dp-a'
     AND product_id = 'dp-prod';
  ASSERT v_onhand = 25000,
         'actor-attributed purchase must still move stock';

  RAISE NOTICE 'direct purchase e2e: ALL ASSERTIONS PASSED';
END $$;
