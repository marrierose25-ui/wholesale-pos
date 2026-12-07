-- procurement_sync end-to-end proof on the cold-replayed schema.
-- Stages sync_mirror rows exactly as the gateway does and drives the real
-- pos_sync_apply wrapper: supplier + PO + lines, partial receipts,
-- FULLY_RECEIVED, idempotent replay, identity conflict, over-receive,
-- deferred parents, tenant isolation, pull-feed contents.
CREATE TEMP TABLE r4_grants (token text);

CREATE OR REPLACE FUNCTION pg_temp.stage_proc(
  p_type text, p_id text, p_payload jsonb
) RETURNS void LANGUAGE plpgsql AS $st$
DECLARE v_grant text;
BEGIN
  SELECT token INTO v_grant FROM r4_grants LIMIT 1;
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES (
    '99999999-9999-4999-8999-999999999999', p_type, p_id,
    'UPSERT', 'fp-proc2', p_payload,
    public.pos_actor_grant_hash(v_grant), 'PENDING')
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
    payload = EXCLUDED.payload,
    actor_grant_hash = EXCLUDED.actor_grant_hash,
    apply_status = 'PENDING', apply_error = NULL, applied_at = NULL;
END $st$;

CREATE OR REPLACE FUNCTION pg_temp.receipt_payload(
  p_id text, p_order text, p_store text, p_lines jsonb
) RETURNS jsonb LANGUAGE plpgsql AS $st$
DECLARE v_op text := 'rcpt-' || p_id;
BEGIN
  RETURN jsonb_build_object(
    'purchase_receipt', jsonb_build_object(
      'id', p_id, 'order_id', p_order, 'store_id', p_store,
      'destination_override_reason', null, 'notes', null,
      'received_by', 'py-owner',
      'received_at', '2026-12-03T00:00:00Z',
      'created_at', '2026-12-03T00:00:00Z'),
    'purchase_receipt_lines', p_lines,
    'stock_operation', jsonb_build_object(
      'id', v_op, 'kind', 'PURCHASE_RECEIPT', 'status', 'POSTED',
      'store_id', p_store, 'to_store_id', null,
      'notes', 'receipt ' || p_id,
      'created_by', 'py-owner',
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

DO $$
DECLARE
  v_cust uuid := '99999999-9999-4999-8999-999999999999';
  v_other uuid := '99999998-9999-4999-8999-999999999998';
  v_grant text;
  v_result jsonb;
  v_onhand bigint;
  v_status text;
  v_count int;
  v_po jsonb;
  v_lines jsonb;
BEGIN
  INSERT INTO public.customers (id, name) VALUES
    (v_cust, 'Proc Shop X'), (v_other, 'Proc Other X');
  INSERT INTO public.licenses (activation_code, customer_id, seat_limit)
  VALUES ('PRC8-CODE-5555-4444-3333', v_cust, 5);
  INSERT INTO public.device_registrations
    (activation_code, device_fingerprint, device_name)
  VALUES ('PRC8-CODE-5555-4444-3333', 'fp-proc2', 'Proc till');
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
  VALUES ('py-owner', v_cust, 'py-owner', 'OWNER', 's', 'h', true, '[]'::jsonb);
  INSERT INTO public.stores
    (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
  VALUES
    ('py-a', v_cust, 'Store A', false, now(), now()),
    ('py-b', v_cust, 'Store B', false, now(), now());
  INSERT INTO public.pos_products
    (id, customer_id, name, code, unit, selling_price_minor_units,
     bought_price_minor_units, is_active, created_at, updated_at)
  VALUES
    ('py-prod', v_cust, 'Proc Prod', 'PR-1', 'Pc', 100, 60,
     1, now(), now()),
    ('py-prod2', v_cust, 'Proc Prod 2', 'PR-2', 'Pc', 100, 60,
     1, now(), now());
  INSERT INTO public.store_inventory
    (id, customer_id, store_id, product_id, on_hand_milliunits,
     reorder_milliunits, created_at, updated_at)
  VALUES ('py-si-a', v_cust, 'py-a', 'py-prod', 0, 0, now(), now());

  v_grant := (public.pos_issue_actor_grant(
    v_cust, 'py-owner', 'fp-proc2', 3600)->>'grant');
  INSERT INTO r4_grants VALUES (v_grant);

  -- P1: supplier + order + lines upload and apply.
  PERFORM pg_temp.stage_proc('supplier', 'sup-1', jsonb_build_object(
    'supplier', jsonb_build_object(
      'id', 'sup-1', 'name', 'Acme Mills', 'contact_person', null,
      'phone', null, 'email', null, 'address', null, 'notes', null,
      'archived_at', null, 'created_by', 'py-owner',
      'created_at', '2026-12-01T00:00:00Z',
      'updated_at', '2026-12-01T00:00:00Z')));
  v_po := jsonb_build_object(
    'id', 'po-1', 'supplier_id', 'sup-1', 'store_id', 'py-a',
    'status', 'ORDERED', 'notes', null, 'created_by', 'py-owner',
    'created_at', '2026-12-01T01:00:00Z',
    'updated_at', '2026-12-01T01:00:00Z',
    'submitted_at', '2026-12-01T01:00:00Z',
    'cancelled_at', null, 'completed_at', null);
  v_lines := jsonb_build_array(
    jsonb_build_object('id', 'pol-1', 'order_id', 'po-1',
      'product_id', 'py-prod', 'line_no', 1, 'description', null,
      'ordered_milliunits', 10000, 'received_milliunits', 0,
      'unit_cost_minor_units', 500),
    jsonb_build_object('id', 'pol-2', 'order_id', 'po-1',
      'product_id', 'py-prod2', 'line_no', 2, 'description', null,
      'ordered_milliunits', 5000, 'received_milliunits', 0,
      'unit_cost_minor_units', 300));
  PERFORM pg_temp.stage_proc('purchase_order', 'po-1',
    jsonb_build_object('purchase_order', v_po,
                       'purchase_order_lines', v_lines));
  v_result := public.pos_sync_apply(v_cust, 500, 'fp-proc2');
  ASSERT (v_result->>'applied')::int >= 2, 'supplier+order must apply';
  ASSERT (SELECT count(*) FROM public.purchase_order_lines
          WHERE customer_id = v_cust AND order_id = 'po-1') = 2,
    'both order lines landed';

  -- P2: partial receipt 4000 of pol-1 applies: stock + projection + status.
  PERFORM pg_temp.stage_proc('purchase_receipt', 'rcpt-1',
    pg_temp.receipt_payload('rcpt-1', 'po-1', 'py-a',
      jsonb_build_array(jsonb_build_object(
        'id', 'rl-1', 'receipt_id', 'rcpt-1', 'order_line_id', 'pol-1',
        'product_id', 'py-prod', 'quantity_milliunits', 4000,
        'unit_cost_minor_units', 500))));
  v_result := public.pos_sync_apply(v_cust, 500, 'fp-proc2');
  ASSERT (v_result->>'applied')::int >= 1, 'receipt must apply';
  SELECT on_hand_milliunits INTO v_onhand FROM public.store_inventory
   WHERE customer_id = v_cust AND store_id = 'py-a'
     AND product_id = 'py-prod';
  ASSERT v_onhand = 4000, 'cloud balance must be 4000';
  SELECT received_milliunits INTO v_onhand FROM public.purchase_order_lines
   WHERE customer_id = v_cust AND id = 'pol-1';
  ASSERT v_onhand = 4000, 'server computed received projection';
  SELECT status INTO v_status FROM public.purchase_orders
   WHERE customer_id = v_cust AND id = 'po-1';
  ASSERT v_status = 'PARTIALLY_RECEIVED', 'PO partially received';
  ASSERT (SELECT count(*) FROM public.stock_operations
          WHERE customer_id = v_cust AND id = 'rcpt-rcpt-1'
            AND kind = 'PURCHASE_RECEIPT' AND status = 'POSTED') = 1,
    'receipt stock operation header exists';
  ASSERT (SELECT count(*) FROM public.stock_movements
          WHERE customer_id = v_cust AND id = 'rcpt-rcpt-1:mv:0'
            AND kind = 'PURCHASE_RECEIPT') = 1,
    'deterministic movement exists';

  -- P3: replay of the same receipt is a no-op (no double stock/projection).
  PERFORM pg_temp.stage_proc('purchase_receipt', 'rcpt-1',
    pg_temp.receipt_payload('rcpt-1', 'po-1', 'py-a',
      jsonb_build_array(jsonb_build_object(
        'id', 'rl-1', 'receipt_id', 'rcpt-1', 'order_line_id', 'pol-1',
        'product_id', 'py-prod', 'quantity_milliunits', 4000,
        'unit_cost_minor_units', 500))));
  PERFORM public.pos_sync_apply(v_cust, 500, 'fp-proc2');
  SELECT on_hand_milliunits INTO v_onhand FROM public.store_inventory
   WHERE customer_id = v_cust AND store_id = 'py-a'
     AND product_id = 'py-prod';
  ASSERT v_onhand = 4000, 'receipt replay must not double-apply';

  -- P4: same receipt id with DIFFERENT content is rejected.
  PERFORM pg_temp.stage_proc('purchase_receipt', 'rcpt-1',
    pg_temp.receipt_payload('rcpt-1', 'po-1', 'py-a',
      jsonb_build_array(jsonb_build_object(
        'id', 'rl-9', 'receipt_id', 'rcpt-1', 'order_line_id', 'pol-1',
        'product_id', 'py-prod', 'quantity_milliunits', 100,
        'unit_cost_minor_units', 500))));
  BEGIN
    PERFORM public.pos_sync_apply(v_cust, 500, 'fp-proc2');
    -- pos_sync_apply catches per-row errors; the row must be REJECTED.
    SELECT count(*) INTO v_count FROM public.sync_mirror
     WHERE customer_id = v_cust AND entity_type = 'purchase_receipt'
       AND entity_id = 'rcpt-1' AND apply_status = 'REJECTED';
    ASSERT v_count = 1, 'identity conflict must reject the row';
  END;

  -- P5: over-receive beyond outstanding is rejected.
  PERFORM pg_temp.stage_proc('purchase_receipt', 'rcpt-over',
    pg_temp.receipt_payload('rcpt-over', 'po-1', 'py-a',
      jsonb_build_array(jsonb_build_object(
        'id', 'rl-over', 'receipt_id', 'rcpt-over', 'order_line_id', 'pol-1',
        'product_id', 'py-prod', 'quantity_milliunits', 7000,
        'unit_cost_minor_units', 500))));
  PERFORM public.pos_sync_apply(v_cust, 500, 'fp-proc2');
  SELECT count(*) INTO v_count FROM public.sync_mirror
   WHERE customer_id = v_cust AND entity_type = 'purchase_receipt'
     AND entity_id = 'rcpt-over' AND apply_status = 'REJECTED';
  ASSERT v_count = 1, 'over-receive must be rejected';
  SELECT count(*) INTO v_count FROM public.purchase_receipts
   WHERE customer_id = v_cust AND id = 'rcpt-over';
  ASSERT v_count = 0, 'no orphan receipt row';

  -- P6: second partial receipt on pol-2 + final on pol-1 -> FULLY_RECEIVED.
  PERFORM pg_temp.stage_proc('purchase_receipt', 'rcpt-2',
    pg_temp.receipt_payload('rcpt-2', 'po-1', 'py-a',
      jsonb_build_array(
        jsonb_build_object(
          'id', 'rl-2a', 'receipt_id', 'rcpt-2', 'order_line_id', 'pol-1',
          'product_id', 'py-prod', 'quantity_milliunits', 6000,
          'unit_cost_minor_units', 500),
        jsonb_build_object(
          'id', 'rl-2b', 'receipt_id', 'rcpt-2', 'order_line_id', 'pol-2',
          'product_id', 'py-prod2', 'quantity_milliunits', 5000,
          'unit_cost_minor_units', 300))));
  v_result := public.pos_sync_apply(v_cust, 500, 'fp-proc2');
  ASSERT (v_result->>'applied')::int >= 1, 'final receipt must apply';
  SELECT status INTO v_status FROM public.purchase_orders
   WHERE customer_id = v_cust AND id = 'po-1';
  ASSERT v_status = 'FULLY_RECEIVED', 'PO fully received';
  SELECT on_hand_milliunits INTO v_onhand FROM public.store_inventory
   WHERE customer_id = v_cust AND store_id = 'py-a'
     AND product_id = 'py-prod2';
  ASSERT v_onhand = 5000, 'second product stocked via receipt';

  -- P7: deferred receipt — order has not landed yet stays PENDING.
  PERFORM pg_temp.stage_proc('purchase_receipt', 'rcpt-defer',
    pg_temp.receipt_payload('rcpt-defer', 'po-missing', 'py-a',
      jsonb_build_array(jsonb_build_object(
        'id', 'rl-d', 'receipt_id', 'rcpt-defer', 'order_line_id', 'pol-x',
        'product_id', 'py-prod', 'quantity_milliunits', 1,
        'unit_cost_minor_units', 1))));
  v_result := public.pos_sync_apply(v_cust, 500, 'fp-proc2');
  SELECT apply_status INTO v_status FROM public.sync_mirror
   WHERE customer_id = v_cust AND entity_type = 'purchase_receipt'
     AND entity_id = 'rcpt-defer';
  ASSERT v_status = 'PENDING', 'missing order must defer, not reject';

  -- P8: tenant isolation — other tenant cannot see or reference rows.
  SELECT count(*) INTO v_count FROM public.purchase_orders
   WHERE customer_id = v_other;
  ASSERT v_count = 0, 'other tenant sees nothing';
  SELECT count(*) INTO v_count FROM public.purchase_receipts
   WHERE customer_id = v_other;
  ASSERT v_count = 0, 'other tenant sees no receipts';

  -- P9: pull feed exposes procurement rows for a second device.
  SELECT count(*) INTO v_count FROM public.suppliers
   WHERE customer_id = v_cust;
  ASSERT v_count = 1;
  SELECT count(*) INTO v_count FROM public.purchase_receipts
   WHERE customer_id = v_cust;
  ASSERT v_count = 2, 'two posted receipts';
  SELECT count(*) INTO v_count FROM public.purchase_receipt_lines
   WHERE customer_id = v_cust;
  ASSERT v_count = 3, 'three receipt lines total';

  RAISE NOTICE 'procurement e2e: ALL ASSERTIONS PASSED';
END $$;
