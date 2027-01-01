-- Data tests, on the REAL replayed schema.
--
--   A4   purchase edit verifies only its own stock delta (drift tolerated)
--   A14  pos_sales_totals = sales + faktur once, plus cash payments
--   B1   Berari loan refused; delete refused; name fixed (sync)
--   C3   faktur cities sync, duplicate refused, delete refused while in use
--   C4   faktur create reserves stock, short create refused, reserve_core
--        replay no-op, take moves no stock, cancel returns stock
--   C5   create stamps checked_at/cost, unreleased edit allowed
--   C6   release does not need the Paid step
--   C7   pos_faktur_pay splits oldest-first, refuses overpay / wrong full
--   C10  pos_credit_customer_balances ignores fakturs; delete owing refused
--   EDIT edited sales: added, dropped, replaced and resized lines, then void;
--        price-only purchase edits; pack-unit prices
--   I2   the app's reconcile day gives the same faktur numbers here
--
-- Never run against production.
-- psql -v ON_ERROR_STOP=1 -f faktur_test.sql

\set ON_ERROR_STOP on
\pset footer off

CREATE OR REPLACE FUNCTION pg_temp.expect_true(
  p_label  text, p_ok boolean, p_detail text DEFAULT ''
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok THEN RAISE NOTICE 'PASS % %', p_label, p_detail;
  ELSE RAISE EXCEPTION 'FAIL %: %', p_label, p_detail; END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.expect_error(
  p_label text, p_sql text, p_pattern text
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    IF p_pattern = '' OR SQLERRM LIKE '%' || p_pattern || '%' THEN
      RAISE NOTICE 'PASS % (expected error: %)', p_label, SQLERRM;
      RETURN;
    END IF;
    RAISE EXCEPTION 'FAIL %: expected error /%/ got: %', p_label, p_pattern, SQLERRM;
  END;
  RAISE EXCEPTION 'FAIL %: expected error /%/ but statement succeeded',
    p_label, p_pattern;
END $$;

-- ================================================================== SEED ==
-- Tenant A: faktur / purchase / credit rules. Tenant B: reporting totals.
INSERT INTO public.customers (id, name)
VALUES
  ('5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'Test Shop A'),
  ('5c5c5c5c-5c5c-4c5c-8c5c-5c5c5c5c5c5c', 'Test Shop B');

INSERT INTO public.licenses (activation_code, customer_id, seat_limit)
VALUES
  ('R5-CODE-AAAA-BBBB-CCCC-DDDD', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 5),
  ('R5-CODE-EEEE-FFFF-1111-2222', '5c5c5c5c-5c5c-4c5c-8c5c-5c5c5c5c5c5c', 5);

INSERT INTO public.device_registrations
  (activation_code, device_fingerprint, device_name)
VALUES
  ('R5-CODE-AAAA-BBBB-CCCC-DDDD', 'fp-r5a', 'till A'),
  ('R5-CODE-EEEE-FFFF-1111-2222', 'fp-r5b', 'till B');

INSERT INTO public.pos_users
  (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
VALUES
  ('r5-owner', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5owner', 'OWNER',
   's', 'h-r5-owner', true, '[]'::jsonb),
  ('r5-cash', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5cash', 'CASHIER',
   's', 'h-r5-cash', true, '["pos","bulk_orders","bulk_orders_take","inventory"]'::jsonb),
  ('r5r-owner', '5c5c5c5c-5c5c-4c5c-8c5c-5c5c5c5c5c5c', 'r5rowner', 'OWNER',
   's', 'h-r5r-owner', true, '[]'::jsonb);

INSERT INTO public.shifts (id, customer_id, cashier_id, status,
                           opening_cash_minor_units, device_id, opened_at)
VALUES
  ('r5-shift', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
   'OPEN', 0, 'fp-r5a', now()),
  ('r5r-shift', '5c5c5c5c-5c5c-4c5c-8c5c-5c5c5c5c5c5c', 'r5r-owner',
   'OPEN', 0, 'fp-r5b', now());

INSERT INTO public.stores
  (id, customer_id, name, pos_direct_deduction, auto_picklist,
   created_at, updated_at)
VALUES
  ('r5-store', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'R5 Store',
   true, true, now(), now()),
  ('r5r-store', '5c5c5c5c-5c5c-4c5c-8c5c-5c5c5c5c5c5c', 'R5R Store',
   true, true, now(), now());

INSERT INTO public.pos_products
  (id, customer_id, name, code, unit, pack_units_json,
   selling_price_minor_units, bought_price_minor_units, is_active,
   created_at, updated_at, workers_price_minor_units)
VALUES
  ('r5-prod', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'R5 Prod',
   'R5P1', 'Piece', NULL, 5000, 300, 1, now(), now(), 1000),
  ('r5-dp-prod', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'R5 DP Prod',
   'R5P2', 'Piece', NULL, 1000, 300, 1, now(), now(), 0),
  ('r5r-prod', '5c5c5c5c-5c5c-4c5c-8c5c-5c5c5c5c5c5c', 'R5R Prod',
   'R5RP1', 'Piece', NULL, 1000, 300, 1, now(), now(), 0),
  ('r5r-prod2', '5c5c5c5c-5c5c-4c5c-8c5c-5c5c5c5c5c5c', 'R5R Prod2',
   'R5RP2', 'Piece', NULL, 5000, 300, 1, now(), now(), 200);

UPDATE public.pos_products SET avg_cost_mm = 300000
 WHERE customer_id IN ('5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b',
                       '5c5c5c5c-5c5c-4c5c-8c5c-5c5c5c5c5c5c');

INSERT INTO public.store_inventory
  (id, customer_id, store_id, product_id, on_hand_milliunits,
   reorder_milliunits, created_at, updated_at)
VALUES
  ('si-r5-prod', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-store',
   'r5-prod', 124500, 0, now(), now()),
  ('si-r5-dp', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-store',
   'r5-dp-prod', 0, 0, now(), now()),
  ('si-r5r-1', '5c5c5c5c-5c5c-4c5c-8c5c-5c5c5c5c5c5c', 'r5r-store',
   'r5r-prod', 100000, 0, now(), now()),
  ('si-r5r-2', '5c5c5c5c-5c5c-4c5c-8c5c-5c5c5c5c5c5c', 'r5r-store',
   'r5r-prod2', 100000, 0, now(), now());

INSERT INTO public.pos_customers (id, customer_id, name, created_at, updated_at)
VALUES
  ('r5-cust', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'R5 Customer',
   now(), now()),
  ('r5-credit', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'R5 Credit',
   now(), now()),
  ('r5-pay-cust', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'R5 Pay Customer',
   now(), now()),
  ('walk-in', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'Berari',
   now(), now()),
  ('r5r-cust', '5c5c5c5c-5c5c-4c5c-8c5c-5c5c5c5c5c5c', 'R5R Customer',
   now(), now());

INSERT INTO public.bulk_customers
  (id, customer_id, pos_customer_id, added_by, created_at, updated_at)
VALUES
  ('bc-r5-cust', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-cust',
   'r5-owner', now(), now()),
  ('bc-r5-credit', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-credit',
   'r5-owner', now(), now()),
  ('bc-r5-pay-cust', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-pay-cust',
   'r5-owner', now(), now()),
  ('bc-r5r-cust', '5c5c5c5c-5c5c-4c5c-8c5c-5c5c5c5c5c5c', 'r5r-cust',
   'r5r-owner', now(), now());

CREATE OR REPLACE FUNCTION pg_temp.stock5(
  p_customer uuid, p_store text, p_product text
) RETURNS bigint LANGUAGE sql AS $$
  SELECT on_hand_milliunits FROM public.store_inventory
  WHERE customer_id = p_customer AND store_id = p_store
    AND product_id = p_product AND deleted_at IS NULL
$$;

CREATE OR REPLACE FUNCTION pg_temp.bo_payload5(
  p_id text, p_cust text, p_store text, p_created timestamptz,
  p_lines jsonb
) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'bulk_order', jsonb_build_object(
      'id', p_id, 'customer_id', p_cust, 'store_id', p_store,
      'status', 'OPEN', 'note', NULL, 'created_by', 'r5-owner',
      'created_at', p_created, 'updated_at', p_created,
      'checked_at', NULL, 'checked_by', NULL,
      'paid_step_at', NULL, 'paid_step_by', NULL,
      'released_at', NULL, 'released_by', NULL,
      'cancelled_at', NULL, 'cancelled_by', NULL),
    'lines', p_lines)
$$;

CREATE OR REPLACE FUNCTION pg_temp.bo_line5(
  p_id text, p_order text, p_no int, p_product text, p_name text,
  p_qty bigint, p_price bigint, p_workers bigint
) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'id', p_id, 'order_id', p_order, 'line_no', p_no,
    'product_id', p_product, 'product_name_snapshot', p_name,
    'unit_label', NULL, 'unit_factor_milliunits', 1000,
    'quantity_milliunits', p_qty,
    'list_price_minor_units', p_price,
    'unit_price_minor_units', p_price,
    'workers_price_minor_units', p_workers,
    'cancelled_milliunits', 0,
    'created_at', '2027-02-01T08:00:00Z',
    'updated_at', '2027-02-01T08:00:00Z',
    'deleted_at', NULL)
$$;

-- ============================================================ PURCHASE ==
SELECT public.pos_apply_direct_purchase(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-dp-1',
  jsonb_build_object(
    'direct_purchase', jsonb_build_object(
      'id', 'r5-dp-1', 'store_id', 'r5-store', 'payment_method', 'CASH',
      'notes', null, 'purchased_by', 'r5-owner',
      'purchased_at', '2027-01-10T00:00:00Z',
      'created_at', '2027-01-10T00:00:00Z'),
    'direct_purchase_lines', jsonb_build_array(jsonb_build_object(
      'id', 'r5-dl-1', 'line_no', 1, 'product_id', 'r5-dp-prod',
      'product_name', 'R5 DP Prod', 'unit', 'Piece',
      'quantity_milliunits', 10000,
      'unit_cost_minor_units', 300,
      'unit_factor_milliunits', 1000,
      'workers_price_minor_units', 0)),
    'stock_operation', jsonb_build_object(
      'id', 'dp-r5-dp-1', 'kind', 'PURCHASE_RECEIPT', 'status', 'POSTED',
      'store_id', 'r5-store', 'to_store_id', null, 'notes', null,
      'source_kind', 'DIRECT_PURCHASE', 'source_id', 'r5-dp-1',
      'created_by', 'r5-owner',
      'created_at', '2027-01-10T00:00:00Z',
      'posted_at', '2027-01-10T00:00:00Z'),
    'stock_movements', jsonb_build_array(jsonb_build_object(
      'id', 'dp-r5-dp-1:0', 'operation_id', 'dp-r5-dp-1',
      'kind', 'PURCHASE_RECEIPT', 'store_id', 'r5-store',
      'product_id', 'r5-dp-prod', 'quantity_milliunits', 10000,
      'unit_cost_mm', 300000,
      'occurred_at', '2027-01-10T00:00:00Z',
      'created_at', '2027-01-10T00:00:00Z'))),
  'r5-owner');

SELECT pg_temp.expect_true('A4 setup: purchase stock 10000',
  pg_temp.stock5('5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-store',
                 'r5-dp-prod') = 10000);

-- Drift: on-hand no longer equals the sum of movements (add 777).
ALTER TABLE public.store_inventory DISABLE TRIGGER store_inventory_movement_guard;
UPDATE public.store_inventory SET on_hand_milliunits = 10777
 WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
   AND store_id = 'r5-store' AND product_id = 'r5-dp-prod';
ALTER TABLE public.store_inventory ENABLE TRIGGER store_inventory_movement_guard;

SELECT public.pos_purchase_edit_core(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
  jsonb_build_object(
    'revision_id', 'r5-rev-1', 'purchase_id', 'r5-dp-1',
    'revision_no', 1, 'store_id', 'r5-store',
    'created_at', '2027-01-11T00:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object(
      'id', 'r5-dl-1', 'line_no', 1, 'product_id', 'r5-dp-prod',
      'unit', 'Piece', 'quantity_milliunits', 15000,
      'unit_cost_minor_units', 300, 'workers_price_minor_units', 0))));

SELECT pg_temp.expect_true('A4 drift tolerated: edit applied +5000',
  pg_temp.stock5('5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-store',
                 'r5-dp-prod') = 15777
  AND (SELECT count(*) FROM public.purchase_revisions
        WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
          AND purchase_id = 'r5-dp-1') = 1);

-- Negative refused: set on-hand 5000, then edit 15000 -> 1000 (-14000).
ALTER TABLE public.store_inventory DISABLE TRIGGER store_inventory_movement_guard;
UPDATE public.store_inventory SET on_hand_milliunits = 5000
 WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
   AND store_id = 'r5-store' AND product_id = 'r5-dp-prod';
ALTER TABLE public.store_inventory ENABLE TRIGGER store_inventory_movement_guard;

SELECT pg_temp.expect_error('A4 negative edit refused',
  $q$SELECT public.pos_purchase_edit_core(
       '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
       jsonb_build_object(
         'revision_id', 'r5-rev-bad', 'purchase_id', 'r5-dp-1',
         'revision_no', 2, 'store_id', 'r5-store',
         'created_at', '2027-01-12T00:00:00Z',
         'lines', jsonb_build_array(jsonb_build_object(
           'id', 'r5-dl-1', 'line_no', 1, 'product_id', 'r5-dp-prod',
           'unit', 'Piece', 'quantity_milliunits', 1000,
           'unit_cost_minor_units', 300,
           'workers_price_minor_units', 0))))$q$,
  'negative');

SELECT pg_temp.expect_true('A4 refused edit kept stock and wrote no revision',
  pg_temp.stock5('5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-store',
                 'r5-dp-prod') = 5000
  AND (SELECT count(*) FROM public.purchase_revisions
        WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
          AND purchase_id = 'r5-dp-1') = 1);

-- ============================================================== CITIES ==
DO $$
DECLARE
  tenant uuid := '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b';
  owner_grant text;
  cash_grant text;
  v_now timestamptz := '2027-02-01T10:00:00Z';
BEGIN
  owner_grant := public.pos_issue_actor_grant(tenant, 'r5-owner', 'fp-r5a', 3600)->>'grant';
  cash_grant := public.pos_issue_actor_grant(tenant, 'r5-cash', 'fp-r5a', 3600)->>'grant';
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES (tenant, 'faktur_city', 'r5-city-1', 'UPSERT', 'fp-r5a',
    jsonb_build_object('faktur_city', jsonb_build_object(
      'id', 'r5-city-1', 'name', 'Jigjiga', 'created_by', 'r5-owner',
      'created_at', v_now, 'updated_at', v_now, 'deleted_at', null)),
    public.pos_actor_grant_hash(owner_grant), 'PENDING')
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
    operation = EXCLUDED.operation, device_id = EXCLUDED.device_id,
    payload = EXCLUDED.payload, actor_grant_hash = EXCLUDED.actor_grant_hash,
    apply_status = 'PENDING', apply_error = NULL, applied_at = NULL,
    received_at = now();
  PERFORM public.pos_sync_apply(tenant, 500, 'fp-r5a');
  PERFORM pg_temp.expect_true('C3 city sync applies',
    (SELECT apply_status = 'APPLIED' FROM public.sync_mirror
      WHERE customer_id = tenant AND entity_type = 'faktur_city'
        AND entity_id = 'r5-city-1')
    AND (SELECT count(*) = 1 FROM public.faktur_cities
          WHERE customer_id = tenant AND id = 'r5-city-1'
            AND name = 'Jigjiga' AND deleted_at IS NULL));

  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES (tenant, 'faktur_city', 'r5-city-dup', 'UPSERT', 'fp-r5a',
    jsonb_build_object('faktur_city', jsonb_build_object(
      'id', 'r5-city-dup', 'name', 'jigjiga', 'created_by', 'r5-owner',
      'created_at', v_now, 'updated_at', v_now, 'deleted_at', null)),
    public.pos_actor_grant_hash(owner_grant), 'PENDING')
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
    operation = EXCLUDED.operation, device_id = EXCLUDED.device_id,
    payload = EXCLUDED.payload, actor_grant_hash = EXCLUDED.actor_grant_hash,
    apply_status = 'PENDING', apply_error = NULL, applied_at = NULL,
    received_at = now();
  PERFORM public.pos_sync_apply(tenant, 500, 'fp-r5a');
  PERFORM pg_temp.expect_true('C3 duplicate city name rejected',
    (SELECT apply_status = 'REJECTED' AND apply_error LIKE '%already exists%'
       FROM public.sync_mirror
      WHERE customer_id = tenant AND entity_type = 'faktur_city'
        AND entity_id = 'r5-city-dup'));

  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES (tenant, 'faktur_city', 'r5-city-cash', 'UPSERT', 'fp-r5a',
    jsonb_build_object('faktur_city', jsonb_build_object(
      'id', 'r5-city-cash', 'name', 'Harar', 'created_by', 'r5-cash',
      'created_at', v_now, 'updated_at', v_now, 'deleted_at', null)),
    public.pos_actor_grant_hash(cash_grant), 'PENDING')
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
    operation = EXCLUDED.operation, device_id = EXCLUDED.device_id,
    payload = EXCLUDED.payload, actor_grant_hash = EXCLUDED.actor_grant_hash,
    apply_status = 'PENDING', apply_error = NULL, applied_at = NULL,
    received_at = now();
  PERFORM public.pos_sync_apply(tenant, 500, 'fp-r5a');
  PERFORM pg_temp.expect_true('C3 cashier city change rejected',
    (SELECT apply_status = 'REJECTED' FROM public.sync_mirror
      WHERE customer_id = tenant AND entity_type = 'faktur_city'
        AND entity_id = 'r5-city-cash'));

  UPDATE public.bulk_customers SET city_id = 'r5-city-1'
   WHERE customer_id = tenant AND id = 'bc-r5-cust';
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES (tenant, 'faktur_city', 'r5-city-1', 'UPSERT', 'fp-r5a',
    jsonb_build_object('faktur_city', jsonb_build_object(
      'id', 'r5-city-1', 'name', 'Jigjiga', 'created_by', 'r5-owner',
      'created_at', v_now, 'updated_at', v_now + interval '1 hour',
      'deleted_at', v_now + interval '1 hour')),
    public.pos_actor_grant_hash(owner_grant), 'PENDING')
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
    operation = EXCLUDED.operation, device_id = EXCLUDED.device_id,
    payload = EXCLUDED.payload, actor_grant_hash = EXCLUDED.actor_grant_hash,
    apply_status = 'PENDING', apply_error = NULL, applied_at = NULL,
    received_at = now();
  PERFORM public.pos_sync_apply(tenant, 500, 'fp-r5a');
  PERFORM pg_temp.expect_true('C3 city delete refused while customer uses it',
    (SELECT apply_status = 'REJECTED' AND apply_error LIKE '%Move this city%'
       FROM public.sync_mirror
      WHERE customer_id = tenant AND entity_type = 'faktur_city'
        AND entity_id = 'r5-city-1'));

  UPDATE public.bulk_customers SET city_id = NULL
   WHERE customer_id = tenant AND id = 'bc-r5-cust';
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES (tenant, 'faktur_city', 'r5-city-1', 'UPSERT', 'fp-r5a',
    jsonb_build_object('faktur_city', jsonb_build_object(
      'id', 'r5-city-1', 'name', 'Jigjiga', 'created_by', 'r5-owner',
      'created_at', v_now, 'updated_at', v_now + interval '2 hours',
      'deleted_at', v_now + interval '2 hours')),
    public.pos_actor_grant_hash(owner_grant), 'PENDING')
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
    operation = EXCLUDED.operation, device_id = EXCLUDED.device_id,
    payload = EXCLUDED.payload, actor_grant_hash = EXCLUDED.actor_grant_hash,
    apply_status = 'PENDING', apply_error = NULL, applied_at = NULL,
    received_at = now();
  PERFORM public.pos_sync_apply(tenant, 500, 'fp-r5a');
  PERFORM pg_temp.expect_true('C3 city delete works after customers moved',
    (SELECT apply_status = 'APPLIED' FROM public.sync_mirror
      WHERE customer_id = tenant AND entity_type = 'faktur_city'
        AND entity_id = 'r5-city-1')
    AND (SELECT deleted_at IS NOT NULL FROM public.faktur_cities
          WHERE customer_id = tenant AND id = 'r5-city-1'));

  -- A deleted customer still on the list does not hold the city.
  INSERT INTO public.pos_customers (customer_id, id, name, deleted_at)
  VALUES (tenant, 'r5-gone', 'R5 Gone', v_now);
  INSERT INTO public.faktur_cities
    (customer_id, id, name, created_by, created_at, updated_at)
  VALUES (tenant, 'r5-city-gone', 'Goneville', 'r5-owner', v_now, v_now);
  INSERT INTO public.bulk_customers
    (customer_id, id, pos_customer_id, added_by, city_id,
     created_at, updated_at)
  VALUES (tenant, 'bc-r5-gone', 'r5-gone', 'r5-owner', 'r5-city-gone',
    v_now, v_now);
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES (tenant, 'faktur_city', 'r5-city-gone', 'UPSERT', 'fp-r5a',
    jsonb_build_object('faktur_city', jsonb_build_object(
      'id', 'r5-city-gone', 'name', 'Goneville', 'created_by', 'r5-owner',
      'created_at', v_now, 'updated_at', v_now + interval '1 hour',
      'deleted_at', v_now + interval '1 hour')),
    public.pos_actor_grant_hash(owner_grant), 'PENDING');
  PERFORM public.pos_sync_apply(tenant, 500, 'fp-r5a');
  PERFORM pg_temp.expect_true('C3 city of a deleted customer can go',
    (SELECT deleted_at IS NOT NULL FROM public.faktur_cities
      WHERE customer_id = tenant AND id = 'r5-city-gone'));
END $$;

-- ========================================================== CREATE/STOCK ==
SELECT public.pos_bulk_order_save_core(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
  pg_temp.bo_payload5('r5-bo-1', 'r5-cust', 'r5-store',
    '2027-02-01T08:00:00Z',
    jsonb_build_array(pg_temp.bo_line5('r5-l1', 'r5-bo-1', 1,
      'r5-prod', 'R5 Prod', 50000, 1, 1000))),
  false);

SELECT pg_temp.expect_true('C4 create deducts stock and stamps sale',
  pg_temp.stock5('5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-store',
                 'r5-prod') = 74500
  AND (SELECT checked_at = created_at AND checked_by = 'r5-owner'
              AND order_no = 1
         FROM public.bulk_orders
        WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
          AND id = 'r5-bo-1')
  AND (SELECT unit_cost_mm = 300000 AND unit_price_minor_units = 5000
         FROM public.bulk_order_lines
        WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
          AND id = 'r5-l1')
  AND (SELECT count(*) FROM public.stock_operations
        WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
          AND source_kind = 'BULK_ORDER_RESERVE' AND source_id = 'r5-bo-1'
          AND notes = 'FAKTUR_RESERVE' AND kind = 'ADJUSTMENT'
          AND status = 'POSTED') = 1
  AND (SELECT count(*) FROM public.stock_movements
        WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
          AND product_id = 'r5-prod' AND kind = 'ADJUSTMENT_OUT'
          AND quantity_milliunits = 50000) = 1);

SELECT pg_temp.expect_error('C4 short create refused',
  $q$SELECT public.pos_bulk_order_save_core(
       '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
       pg_temp.bo_payload5('r5-bo-short', 'r5-cust', 'r5-store',
         '2027-02-01T09:00:00Z',
         jsonb_build_array(pg_temp.bo_line5('r5-l-short', 'r5-bo-short', 1,
           'r5-prod', 'R5 Prod', 200000, 1, 1000))),
       false)$q$,
  'nsufficient stock');

SELECT pg_temp.expect_true('C4 refused create wrote nothing',
  pg_temp.stock5('5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-store',
                 'r5-prod') = 74500
  AND NOT EXISTS (SELECT 1 FROM public.bulk_orders
                   WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
                     AND id = 'r5-bo-short'));

-- reserve_core applies once (replay no-op).
DO $$
DECLARE
  tenant uuid := '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b';
  v_payload jsonb := jsonb_build_object(
    'order_id', 'r5-bo-1',
    'stock_operation', jsonb_build_object(
      'id', 'r5-res-core-1', 'kind', 'ADJUSTMENT', 'status', 'POSTED',
      'store_id', 'r5-store', 'to_store_id', null,
      'notes', 'FAKTUR_RESERVE', 'source_kind', 'BULK_ORDER_RESERVE',
      'source_id', 'r5-bo-1', 'created_by', 'r5-owner',
      'created_at', now(), 'posted_at', now()),
    'stock_movements', jsonb_build_array(jsonb_build_object(
      'id', 'r5-res-core-1:0', 'operation_id', 'r5-res-core-1',
      'kind', 'ADJUSTMENT_OUT', 'store_id', 'r5-store',
      'product_id', 'r5-prod', 'quantity_milliunits', 1000,
      'unit_cost_mm', null, 'occurred_at', now(), 'created_at', now())));
BEGIN
  PERFORM public.pos_bulk_order_reserve_core(tenant, 'r5-owner', v_payload);
  PERFORM public.pos_bulk_order_reserve_core(tenant, 'r5-owner', v_payload);
  PERFORM pg_temp.expect_true('C4 reserve_core replay applies once',
    pg_temp.stock5(tenant, 'r5-store', 'r5-prod') = 73500
    AND (SELECT count(*) FROM public.stock_operations
          WHERE customer_id = tenant AND id = 'r5-res-core-1') = 1
    AND (SELECT count(*) FROM public.stock_movements
          WHERE customer_id = tenant AND operation_id = 'r5-res-core-1') = 1);
END $$;

-- release without Paid step; C4 take moves no stock.
SELECT public.pos_bulk_order_release(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner', 'r5-bo-1');
SELECT pg_temp.expect_true('C6 release does not need the paid step',
  (SELECT released_at IS NOT NULL AND paid_step_at IS NULL
     FROM public.bulk_orders
    WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
      AND id = 'r5-bo-1')
  AND pg_temp.stock5('5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-store',
                     'r5-prod') = 73500);

SELECT public.pos_bulk_order_take_core(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
  jsonb_build_object('bulk_order_take', jsonb_build_object(
    'id', 'r5-tk-1', 'order_id', 'r5-bo-1', 'line_id', 'r5-l1',
    'kind', 'TAKE', 'quantity_milliunits', 20000,
    'stock_operation_id', null, 'created_by', 'mallory',
    'created_at', '2027-02-02T10:00:00Z')));

SELECT pg_temp.expect_true('C4 take moves no stock and pays no worker yet',
  pg_temp.stock5('5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-store',
                 'r5-prod') = 73500
  AND (SELECT stock_operation_id IS NULL AND created_by = 'r5-owner'
         FROM public.bulk_order_takes
        WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
          AND id = 'r5-tk-1')
  AND NOT EXISTS (SELECT 1 FROM public.workers_pay_entries
        WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'));

-- cancel 10 untaken -> stock +10, sale total down.
SELECT public.pos_bulk_order_cancel_lines(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner', 'r5-bo-1',
  jsonb_build_array(jsonb_build_object(
    'line_id', 'r5-l1', 'quantity_milliunits', 10000)),
  NULL);

SELECT pg_temp.expect_true('C4 cancel returns stock and lowers total',
  pg_temp.stock5('5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-store',
                 'r5-prod') = 83500
  AND (SELECT cancelled_milliunits = 10000 FROM public.bulk_order_lines
        WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
          AND id = 'r5-l1')
  AND (SELECT (public.pos_bulk_order_totals(
        '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-bo-1')->>'items_total')::bigint
        = 200000)
  -- 20 are still to be given, so nothing is recorded for the workers.
  AND NOT EXISTS (SELECT 1 FROM public.workers_pay_entries
        WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'));

-- cancel whole order with nothing taken -> stock back, status CANCELLED.
SELECT public.pos_bulk_order_save_core(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
  pg_temp.bo_payload5('r5-bo-2', 'r5-cust', 'r5-store',
    '2027-02-03T08:00:00Z',
    jsonb_build_array(pg_temp.bo_line5('r5-l2', 'r5-bo-2', 1,
      'r5-prod', 'R5 Prod', 10000, 1, 0))),
  false);
SELECT pg_temp.expect_true('C4 second create deducts stock',
  pg_temp.stock5('5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-store',
                 'r5-prod') = 73500);

SELECT public.pos_bulk_order_cancel_lines(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner', 'r5-bo-2',
  NULL, NULL);

SELECT pg_temp.expect_true('C4 cancel whole order returns stock',
  pg_temp.stock5('5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-store',
                 'r5-prod') = 83500
  AND (SELECT status = 'CANCELLED' AND cancelled_at IS NOT NULL
         FROM public.bulk_orders
        WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
          AND id = 'r5-bo-2'));

-- ------------------------------------------- the workers' price of a faktur --
-- Recorded once, in full, when the faktur is finished. Amounts that do not
-- divide evenly, refunds in parts, and a faktur half given under the old rule.
DO $$
DECLARE
  t uuid := '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b';
BEGIN
  CREATE FUNCTION pg_temp.wp_give(p_order text, p_line text, p_kind text, p_qty bigint)
  RETURNS void LANGUAGE sql AS $f$
    SELECT public.pos_bulk_order_take_core(
      '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
      jsonb_build_object('bulk_order_take', jsonb_build_object(
        'id', gen_random_uuid(), 'order_id', p_order, 'line_id', p_line,
        'kind', p_kind, 'quantity_milliunits', p_qty, 'created_at', clock_timestamp())));
  $f$;
  CREATE FUNCTION pg_temp.wp_refund(p_order text, p_line text, p_qty bigint)
  RETURNS void LANGUAGE sql AS $f$
    SELECT public.pos_bulk_order_cancel_lines(
      '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner', p_order,
      jsonb_build_array(jsonb_build_object(
        'line_id', p_line, 'quantity_milliunits', p_qty)), 'REST');
  $f$;
  -- What the ledger holds for a line, as 'amount+amount-amount'.
  CREATE FUNCTION pg_temp.wp(p_line text) RETURNS text LANGUAGE sql AS $f$
    SELECT COALESCE(string_agg(to_char(amount_minor_units, 'SGFM999999'), '' ORDER BY id), '')
      FROM public.workers_pay_entries
     WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
       AND (source_id = p_line OR source_id IN (
         SELECT id FROM public.bulk_order_takes WHERE line_id = p_line));
  $f$;

  PERFORM public.pos_bulk_order_save_core(t, 'r5-owner',
    pg_temp.bo_payload5('wp-1', 'r5-cust', 'r5-store', '2027-02-05T08:00:00Z',
      jsonb_build_array(
        pg_temp.bo_line5('wp-a', 'wp-1', 1, 'r5-prod', 'R5 Prod', 2500, 1, 1001),
        pg_temp.bo_line5('wp-b', 'wp-1', 2, 'r5-dp-prod', 'R5 DP Prod', 1333, 1, 777))),
    false);
  PERFORM public.pos_bulk_order_release(t, 'r5-owner', 'wp-1');
  PERFORM pg_temp.wp_give('wp-1', 'wp-a', 'TAKE', 1000);
  PERFORM pg_temp.wp_give('wp-1', 'wp-a', 'LATER', 1500);
  PERFORM pg_temp.expect_true('WP nothing while it is being given',
    pg_temp.wp('wp-a') = '' AND pg_temp.wp('wp-b') = '');
  PERFORM pg_temp.wp_give('wp-1', 'wp-b', 'LATER', 1333);
  PERFORM pg_temp.expect_true('WP finished: recorded in full',
    pg_temp.wp('wp-a') = '+2503' AND pg_temp.wp('wp-b') = '+1036',
    pg_temp.wp('wp-a') || ' ' || pg_temp.wp('wp-b'));
  PERFORM pg_temp.wp_give('wp-1', 'wp-a', 'TAKE', 700);
  PERFORM pg_temp.wp_give('wp-1', 'wp-a', 'TAKE', 800);
  PERFORM pg_temp.expect_true('WP giving the rest later adds nothing',
    pg_temp.wp('wp-a') = '+2503');
  PERFORM pg_temp.wp_refund('wp-1', 'wp-b', 333);
  PERFORM pg_temp.wp_refund('wp-1', 'wp-b', 500);
  PERFORM pg_temp.wp_refund('wp-1', 'wp-b', 500);
  PERFORM pg_temp.expect_true('WP refunds in parts add up to all of it',
    pg_temp.wp('wp-b') = '+1036-259-388-389' AND pg_temp.wp('wp-a') = '+2503',
    pg_temp.wp('wp-b'));
  PERFORM pg_temp.wp_give('wp-1', 'wp-a', 'RETURN', 500);
  PERFORM pg_temp.expect_true('WP goods brought back deduct nothing',
    pg_temp.wp('wp-a') = '+2503');

  -- Half given under the old rule, which paid for every Give.
  PERFORM public.pos_bulk_order_save_core(t, 'r5-owner',
    pg_temp.bo_payload5('wp-2', 'r5-cust', 'r5-store', '2027-02-06T08:00:00Z',
      jsonb_build_array(
        pg_temp.bo_line5('wp-c', 'wp-2', 1, 'r5-prod', 'R5 Prod', 3000, 1, 1001))),
    false);
  PERFORM public.pos_bulk_order_release(t, 'r5-owner', 'wp-2');
  PERFORM pg_temp.wp_give('wp-2', 'wp-c', 'TAKE', 1000);
  INSERT INTO public.workers_pay_entries
    (customer_id, id, kind, source_id, amount_minor_units, created_by, created_at)
    SELECT t, 'wp:load:' || id, 'BULK_LOAD', id, 1001, 'r5-owner', now()
      FROM public.bulk_order_takes WHERE customer_id = t AND line_id = 'wp-c';
  PERFORM pg_temp.wp_give('wp-2', 'wp-c', 'LATER', 2000);
  PERFORM pg_temp.expect_true('WP old rows count, only the rest is added',
    (SELECT SUM(amount_minor_units) = 3003 AND COUNT(*) = 2
       FROM public.workers_pay_entries w WHERE customer_id = t AND (source_id = 'wp-c'
         OR source_id IN (SELECT id FROM public.bulk_order_takes WHERE line_id = 'wp-c'))),
    pg_temp.wp('wp-c'));
  -- Cancelling the whole faktur refunds only the 2 that were not taken.
  PERFORM public.pos_bulk_order_cancel_lines(t, 'r5-owner', 'wp-2', NULL, 'REST');
  PERFORM pg_temp.expect_true('WP cancelling the rest keeps what was taken',
    (SELECT SUM(amount_minor_units) = 1001
       FROM public.workers_pay_entries w WHERE customer_id = t AND (source_id = 'wp-c'
         OR source_id IN (SELECT id FROM public.bulk_order_takes WHERE line_id = 'wp-c'))),
    pg_temp.wp('wp-c'));

  -- Goods brought back and then refunded count as never taken. This also
  -- leaves the stock as it was for the checks below.
  PERFORM pg_temp.wp_give('wp-1', 'wp-a', 'RETURN', 2000);
  PERFORM pg_temp.wp_refund('wp-1', 'wp-a', 2500);
  PERFORM pg_temp.wp_give('wp-2', 'wp-c', 'RETURN', 1000);
  PERFORM pg_temp.wp_refund('wp-2', 'wp-c', 1000);
  PERFORM pg_temp.expect_true('WP brought back and refunded: deducted',
    pg_temp.wp('wp-a') = '+2503-2503', pg_temp.wp('wp-a'));
END $$;

-- an edit removes a line (soft-deleted) and its sync reserve IN must
-- still apply for that product.
SELECT public.pos_bulk_order_save_core(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
  pg_temp.bo_payload5('r5-bo-edit', 'r5-cust', 'r5-store',
    '2027-02-04T08:00:00Z',
    jsonb_build_array(pg_temp.bo_line5('r5-edit-l1', 'r5-bo-edit', 1,
      'r5-prod', 'R5 Prod', 5000, 1, 0))),
  false);
SELECT public.pos_bulk_order_save_core(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
  pg_temp.bo_payload5('r5-bo-edit', 'r5-cust', 'r5-store',
    '2027-02-04T08:00:00Z', '[]'::jsonb),
  true);
DO $$
DECLARE
  tenant uuid := '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b';
BEGIN
  PERFORM public.pos_bulk_order_reserve_core(
    tenant, 'r5-owner',
    jsonb_build_object(
      'order_id', 'r5-bo-edit',
      'stock_operation', jsonb_build_object(
        'id', 'r5-res-edit-1', 'kind', 'ADJUSTMENT', 'status', 'POSTED',
        'store_id', 'r5-store', 'to_store_id', null,
        'notes', 'FAKTUR_RESERVE', 'source_kind', 'BULK_ORDER_RESERVE',
        'source_id', 'r5-bo-edit', 'created_by', 'r5-owner',
        'created_at', now(), 'posted_at', now()),
      'stock_movements', jsonb_build_array(jsonb_build_object(
        'id', 'r5-res-edit-1:0', 'operation_id', 'r5-res-edit-1',
        'kind', 'ADJUSTMENT_IN', 'store_id', 'r5-store',
        'product_id', 'r5-prod', 'quantity_milliunits', 5000,
        'unit_cost_mm', 300000, 'occurred_at', now(), 'created_at', now()))));
  PERFORM pg_temp.expect_true('C-fix2 removed-line reserve IN applies',
    pg_temp.stock5(tenant, 'r5-store', 'r5-prod') = 83500
    AND (SELECT deleted_at IS NOT NULL FROM public.bulk_order_lines
          WHERE customer_id = tenant AND id = 'r5-edit-l1')
    AND (SELECT count(*) FROM public.stock_operations
          WHERE customer_id = tenant AND id = 'r5-res-edit-1') = 1);
END $$;

-- ========================================================= PAYMENTS =====
-- Top up stock for the payment orders.
SELECT public.pos_apply_stock_operation(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-topup-1',
  jsonb_build_object(
    'stock_operation', jsonb_build_object(
      'id', 'r5-topup-1', 'kind', 'ADJUSTMENT', 'status', 'POSTED',
      'store_id', 'r5-store', 'to_store_id', null, 'notes', 'top up',
      'created_by', 'r5-owner', 'created_at', now(), 'posted_at', now()),
    'stocktake_lines', '[]'::jsonb,
    'stock_movements', jsonb_build_array(jsonb_build_object(
      'id', 'r5-topup-1:0', 'operation_id', 'r5-topup-1',
      'kind', 'ADJUSTMENT_IN', 'store_id', 'r5-store',
      'product_id', 'r5-prod', 'quantity_milliunits', 500000,
      'occurred_at', now(), 'created_at', now()))),
  'r5-owner');

-- F-A total 439,600 (87920 * 5000 / 1000), workers 0.
SELECT public.pos_bulk_order_save_core(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
  pg_temp.bo_payload5('r5-pay-a', 'r5-pay-cust', 'r5-store',
    '2027-02-10T08:00:00Z',
    jsonb_build_array(pg_temp.bo_line5('r5-pa-l1', 'r5-pay-a', 1,
      'r5-prod', 'R5 Prod', 87920, 1, 0))),
  false);

-- F-A paid 400,000 before F-B exists.
SELECT public.pos_bulk_order_pay_core(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
  jsonb_build_object('bulk_order_payment', jsonb_build_object(
    'id', 'r5-pay-a1', 'order_id', 'r5-pay-a', 'kind', 'PAYMENT',
    'method', 'CASH', 'amount_minor_units', 400000,
    'items_part_minor_units', 400000, 'workers_part_minor_units', 0,
    'group_id', null,
    'created_by', 'r5-owner', 'created_at', now())));

-- F-B total 937,600 (187520 * 5000 / 1000), workers 0.
SELECT public.pos_bulk_order_save_core(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
  pg_temp.bo_payload5('r5-pay-b', 'r5-pay-cust', 'r5-store',
    '2027-02-11T08:00:00Z',
    jsonb_build_array(pg_temp.bo_line5('r5-pb-l1', 'r5-pay-b', 1,
      'r5-prod', 'R5 Prod', 187520, 1, 0))),
  false);

SELECT pg_temp.expect_true('C7 setup totals F-A 439600 F-B 937600',
  (SELECT (public.pos_bulk_order_totals(
     '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-pay-a')->>'items_total')::bigint
     = 439600)
  AND (SELECT (public.pos_bulk_order_totals(
     '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-pay-b')->>'items_total')::bigint
     = 937600));

DO $$
DECLARE
  tenant uuid := '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b';
  v_group text;
BEGIN
  v_group := public.pos_faktur_pay(
    tenant, 'r5-owner', 'r5-pay-b',
    300000, 600000, false, 'r5-group-1');
  PERFORM pg_temp.expect_true('C7 payFaktur returns the group id',
    v_group = 'r5-group-1');

  PERFORM pg_temp.expect_true('C7 per-faktur payment rows',
    (SELECT count(*) FROM public.bulk_order_payments
          WHERE customer_id = tenant AND group_id = 'r5-group-1') = 2
    AND (SELECT COALESCE(SUM(amount_minor_units), 0)
           FROM public.bulk_order_payments
          WHERE customer_id = tenant AND order_id = 'r5-pay-a'
            AND kind = 'PAYMENT') = 400000
    AND (SELECT COALESCE(SUM(CASE WHEN method = 'CASH'
                                    THEN amount_minor_units ELSE 0 END), 0)
           FROM public.bulk_order_payments
          WHERE customer_id = tenant AND order_id = 'r5-pay-b'
            AND group_id = 'r5-group-1') = 300000
    AND (SELECT COALESCE(SUM(CASE WHEN method = 'BANK'
                                    THEN amount_minor_units ELSE 0 END), 0)
           FROM public.bulk_order_payments
          WHERE customer_id = tenant AND order_id = 'r5-pay-b'
            AND group_id = 'r5-group-1') = 600000);

  PERFORM pg_temp.expect_true('C7 balances after pay',
    (SELECT (public.pos_bulk_order_totals(tenant, 'r5-pay-a')
             ->>'items_balance')::bigint = 39600)
    AND (SELECT (public.pos_bulk_order_totals(tenant, 'r5-pay-b')
                 ->>'items_balance')::bigint = 37600));
END $$;

-- A payment typed wrong is taken back once, however often it is pressed.
DO $$
DECLARE
  tenant uuid := '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b';
  v_pay text;
  v_paid bigint := (public.pos_bulk_order_totals(tenant, 'r5-pay-b')->>'paid')::bigint;
BEGIN
  SELECT id INTO v_pay FROM public.bulk_order_payments
   WHERE customer_id = tenant AND group_id = 'r5-group-1' AND method = 'CASH';
  PERFORM public.pos_faktur_undo_pay(tenant, 'r5-owner', v_pay);
  PERFORM public.pos_faktur_undo_pay(tenant, 'r5-owner', v_pay);
  PERFORM pg_temp.expect_true('C7 undo takes the payment back once',
    (public.pos_bulk_order_totals(tenant, 'r5-pay-b')->>'paid')::bigint = v_paid - 300000
    AND (SELECT count(*) FROM public.bulk_order_payments
          WHERE customer_id = tenant AND id = 'undo:' || v_pay AND shift_id IS NULL) = 1
    AND (SELECT count(*) FROM public.pos_audit_logs
          WHERE customer_id = tenant AND action = 'FAKTUR_PAYMENT_UNDONE') = 1);
  -- What a device sends as the amount does not matter.
  PERFORM public.pos_faktur_pay(tenant, 'r5-owner', 'r5-pay-b', 300000, 0, false, 'r5-group-2');
  SELECT id INTO v_pay FROM public.bulk_order_payments
   WHERE customer_id = tenant AND group_id = 'r5-group-2';
  PERFORM public.pos_bulk_order_pay_core(tenant, 'r5-owner', jsonb_build_object(
    'bulk_order_payment', jsonb_build_object('id', 'undo:' || v_pay, 'order_id', 'r5-pay-b',
      'kind', 'UNDO', 'method', 'BANK', 'amount_minor_units', 1,
      'items_part_minor_units', 1, 'workers_part_minor_units', 0)), true);
  PERFORM pg_temp.expect_true('C7 undo copies the payment itself',
    (public.pos_bulk_order_totals(tenant, 'r5-pay-b')->>'paid')::bigint = v_paid - 300000);
  PERFORM public.pos_faktur_pay(tenant, 'r5-owner', 'r5-pay-b', 300000, 0, false, 'r5-group-3');
END $$;

SELECT pg_temp.expect_error('C7 undo of nothing refused',
  $q$SELECT public.pos_faktur_undo_pay(
       '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner', 'none')$q$,
  'not found');

SELECT pg_temp.expect_error('C7 overpay refused',
  $q$SELECT public.pos_faktur_pay(
       '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
       'r5-pay-b', 100000, 0, false, 'r5-group-over')$q$,
  'balance');

SELECT pg_temp.expect_error('C7 full with wrong amount refused',
  $q$SELECT public.pos_faktur_pay(
       '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
       'r5-pay-b', 1000, 0, true, 'r5-group-wrong')$q$,
  'balance');

SELECT pg_temp.expect_true('C7 refused payments wrote no rows',
  NOT EXISTS (SELECT 1 FROM public.bulk_order_payments
               WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
                 AND group_id IN ('r5-group-over', 'r5-group-wrong')));

-- ============================================================ CREDIT ===
SELECT public.pos_create_sale(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner', 'fp-r5a',
  'r5-shift', 'R5-CS-1',
  jsonb_build_array(jsonb_build_object(
    'id', 'r5-cs-l1', 'product_id', 'r5-prod',
    'stock_store_id', 'r5-store', 'product_name_snapshot', 'R5 Prod',
    'quantity_text', '4', 'billing_quantity_milliunits', 4000,
    'unit_factor_milliunits', 1000,
    'unit_price_snapshot_minor_units', 5000,
    'unit_cost_mm', 300000, 'line_discount_minor_units', 0,
    'line_total_minor_units', 20000)),
  'LOAN', 0::bigint, 0::bigint, 'R5 Credit', 'r5-credit-sale',
  jsonb_build_array(jsonb_build_object(
    'id', 'r5-cs-pay', 'method', 'LOAN', 'amount_minor_units', 20000)),
  'r5-credit', false, NULL);

SELECT public.pos_bulk_order_save_core(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
  pg_temp.bo_payload5('r5-credit-bo', 'r5-credit', 'r5-store',
    '2027-02-12T08:00:00Z',
    jsonb_build_array(pg_temp.bo_line5('r5-cb-l1', 'r5-credit-bo', 1,
      'r5-prod', 'R5 Prod', 20000, 1, 0))),
  false);

SELECT pg_temp.expect_true('C10 balances ignore faktur debt',
  (SELECT debt_minor_units = 20000 AND outstanding_minor_units = 20000
     FROM public.pos_credit_customer_balances(
       '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b')
    WHERE pos_customer_id = 'r5-credit')
  AND (SELECT (public.pos_bulk_order_totals(
     '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-credit-bo')
     ->>'items_balance')::bigint = 100000));

INSERT INTO public.credit_repayments
  (id, customer_id, pos_customer_id, cash_minor_units, bank_minor_units,
   note, shift_id, created_by, created_at)
VALUES ('r5-repay-1', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-credit',
        20000, 0, NULL, 'r5-shift', 'r5-owner', now());

SELECT pg_temp.expect_true('C10 repayment clears credit, faktur still owed',
  (SELECT outstanding_minor_units = 0
     FROM public.pos_credit_customer_balances(
       '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b')
    WHERE pos_customer_id = 'r5-credit')
  AND (SELECT (public.pos_bulk_order_totals(
     '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-credit-bo')
     ->>'items_balance')::bigint = 100000));

-- ====================================================== BERARI + C10 ====
DO $$
DECLARE
  tenant uuid := '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b';
  owner_grant text;
  v_now timestamptz := now();
BEGIN
  owner_grant := public.pos_issue_actor_grant(tenant, 'r5-owner', 'fp-r5a', 3600)->>'grant';

  -- Berari credit sale via sync is refused.
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES (tenant, 'sale', 'r5-berari-sale', 'UPSERT', 'fp-r5a',
    jsonb_build_object(
      'sale', jsonb_build_object(
        'id', 'r5-berari-sale', 'receipt_number', 'R5-B1',
        'device_id', 'fp-r5a', 'customer_id', 'walk-in',
        'customer_name', 'Berari', 'payment_method', 'LOAN',
        'total_minor_units', 5000, 'discount_minor_units', 0,
        'amount_paid_minor_units', 0, 'created_at', v_now),
      'items', jsonb_build_array(jsonb_build_object(
        'id', 'r5-bi-l1', 'product_id', 'r5-prod',
        'stock_store_id', 'r5-store', 'product_name_snapshot', 'R5 Prod',
        'quantity_text', '1', 'billing_quantity_milliunits', 1000,
        'unit_factor_milliunits', 1000,
        'unit_price_snapshot_minor_units', 5000,
        'unit_cost_mm', 300000, 'line_discount_minor_units', 0,
        'line_total_minor_units', 5000)),
      'payments', jsonb_build_array(jsonb_build_object(
        'id', 'r5-bi-p1', 'method', 'LOAN', 'amount_minor_units', 5000))),
    public.pos_actor_grant_hash(owner_grant), 'PENDING')
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
    operation = EXCLUDED.operation, device_id = EXCLUDED.device_id,
    payload = EXCLUDED.payload, actor_grant_hash = EXCLUDED.actor_grant_hash,
    apply_status = 'PENDING', apply_error = NULL, applied_at = NULL,
    received_at = now();
  PERFORM public.pos_sync_apply(tenant, 500, 'fp-r5a');
  PERFORM pg_temp.expect_true('B1 Berari credit sale refused',
    (SELECT apply_status = 'REJECTED'
            AND apply_error LIKE '%Berari pays in full%'
       FROM public.sync_mirror
      WHERE customer_id = tenant AND entity_type = 'sale'
        AND entity_id = 'r5-berari-sale'));

  -- Berari delete via sync is refused.
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES (tenant, 'pos_customer', 'walk-in', 'UPSERT', 'fp-r5a',
    jsonb_build_object('customer', jsonb_build_object(
      'id', 'walk-in', 'name', 'Berari', 'phone', null,
      'created_at', v_now, 'updated_at', v_now, 'deleted_at', v_now)),
    public.pos_actor_grant_hash(owner_grant), 'PENDING')
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
    operation = EXCLUDED.operation, device_id = EXCLUDED.device_id,
    payload = EXCLUDED.payload, actor_grant_hash = EXCLUDED.actor_grant_hash,
    apply_status = 'PENDING', apply_error = NULL, applied_at = NULL,
    received_at = now();
  PERFORM public.pos_sync_apply(tenant, 500, 'fp-r5a');
  PERFORM pg_temp.expect_true('B1 Berari delete refused',
    (SELECT apply_status = 'REJECTED'
            AND apply_error LIKE '%Berari cannot be removed.%'
       FROM public.sync_mirror
      WHERE customer_id = tenant AND entity_type = 'pos_customer'
        AND entity_id = 'walk-in'));

  -- A rename of Berari from a device is applied without the new name.
  UPDATE public.sync_mirror SET
    payload = jsonb_build_object('customer', jsonb_build_object(
      'id', 'walk-in', 'name', 'Mama Shop', 'phone', '0911',
      'notes', 'r5-rename', 'created_at', v_now,
      'updated_at', v_now + interval '1 minute')),
    apply_status = 'PENDING', apply_error = NULL, applied_at = NULL,
    received_at = now()
  WHERE customer_id = tenant AND entity_type = 'pos_customer'
    AND entity_id = 'walk-in';
  PERFORM public.pos_sync_apply(tenant, 500, 'fp-r5a');
  PERFORM pg_temp.expect_true('B1 Berari name stays fixed',
    (SELECT name = 'Berari' AND phone IS NULL AND notes = 'r5-rename'
            AND deleted_at IS NULL
       FROM public.pos_customers
      WHERE customer_id = tenant AND id = 'walk-in'));

  -- customer with an owing faktur cannot be deleted.
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES (tenant, 'pos_customer', 'r5-credit', 'UPSERT', 'fp-r5a',
    jsonb_build_object('customer', jsonb_build_object(
      'id', 'r5-credit', 'name', 'R5 Credit', 'phone', null,
      'created_at', v_now, 'updated_at', v_now, 'deleted_at', v_now)),
    public.pos_actor_grant_hash(owner_grant), 'PENDING')
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
    operation = EXCLUDED.operation, device_id = EXCLUDED.device_id,
    payload = EXCLUDED.payload, actor_grant_hash = EXCLUDED.actor_grant_hash,
    apply_status = 'PENDING', apply_error = NULL, applied_at = NULL,
    received_at = now();
  PERFORM public.pos_sync_apply(tenant, 500, 'fp-r5a');
  PERFORM pg_temp.expect_true('C10 delete customer with open faktur refused',
    (SELECT apply_status = 'REJECTED'
            AND apply_error LIKE '%This customer still has an open faktur.%'
       FROM public.sync_mirror
      WHERE customer_id = tenant AND entity_type = 'pos_customer'
        AND entity_id = 'r5-credit'));
END $$;

-- ========================================================= REPORTING ====
-- Tenant B: one cash sale 1,000 + one faktur items 5,000 workers 200 paid
-- cash 5,200 -> revenue 6,000, count 2, cash_revenue 1,000 (the sale only).
SELECT public.pos_create_sale(
  '5c5c5c5c-5c5c-4c5c-8c5c-5c5c5c5c5c5c', 'r5r-owner', 'fp-r5b',
  'r5r-shift', 'R5R-R-1',
  jsonb_build_array(jsonb_build_object(
    'id', 'r5r-sl-1', 'product_id', 'r5r-prod',
    'stock_store_id', 'r5r-store', 'product_name_snapshot', 'R5R Prod',
    'quantity_text', '1', 'billing_quantity_milliunits', 1000,
    'unit_factor_milliunits', 1000,
    'unit_price_snapshot_minor_units', 1000,
    'unit_cost_mm', 300000, 'line_discount_minor_units', 0,
    'line_total_minor_units', 1000)),
  'CASH', 0::bigint, 1000::bigint, NULL, 'r5r-sale-1',
  jsonb_build_array(jsonb_build_object(
    'id', 'r5r-pay-1', 'method', 'CASH', 'amount_minor_units', 1000)),
  NULL, false, NULL);

SELECT public.pos_bulk_order_save_core(
  '5c5c5c5c-5c5c-4c5c-8c5c-5c5c5c5c5c5c', 'r5r-owner',
  pg_temp.bo_payload5('r5r-bo-1', 'r5r-cust', 'r5r-store',
    '2027-02-01T08:00:00Z',
    jsonb_build_array(pg_temp.bo_line5('r5r-l1', 'r5r-bo-1', 1,
      'r5r-prod2', 'R5R Prod2', 1000, 1, 200))),
  false);

SELECT public.pos_bulk_order_pay_core(
  '5c5c5c5c-5c5c-4c5c-8c5c-5c5c5c5c5c5c', 'r5r-owner',
  jsonb_build_object('bulk_order_payment', jsonb_build_object(
    'id', 'r5r-fp-1', 'order_id', 'r5r-bo-1', 'kind', 'PAYMENT',
    'method', 'CASH', 'amount_minor_units', 5200,
    'items_part_minor_units', 5000, 'workers_part_minor_units', 200,
    'group_id', null,
    'created_by', 'r5r-owner', 'created_at', now())));

SELECT pg_temp.expect_true('A14 sales totals add faktur exactly once',
  (SELECT (t->>'revenue')::bigint = 6000
          AND (t->>'sales_count')::bigint = 2
          AND (t->>'cash_revenue')::bigint = 1000
          AND (t->>'bank_revenue')::bigint = 0
     FROM (SELECT public.pos_sales_totals(
       '5c5c5c5c-5c5c-4c5c-8c5c-5c5c5c5c5c5c',
       '2020-01-01T00:00:00Z'::timestamptz,
       '2030-01-01T00:00:00Z'::timestamptz) t) x),
  public.pos_sales_totals(
    '5c5c5c5c-5c5c-4c5c-8c5c-5c5c5c5c5c5c',
    '2020-01-01T00:00:00Z'::timestamptz,
    '2030-01-01T00:00:00Z'::timestamptz)::text);

-- store fixed after create; cashier keeps owner's price.
INSERT INTO public.stores
  (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
VALUES ('r5-store-2', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'R5 Store 2',
        true, now(), now());

SELECT public.pos_bulk_order_save_core(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
  pg_temp.bo_payload5('r5-store-lock', 'r5-cust', 'r5-store',
    '2027-02-14T08:00:00Z',
    jsonb_build_array(pg_temp.bo_line5('r5-sl-l1', 'r5-store-lock', 1,
      'r5-prod', 'R5 Prod', 1000, 1, 0))),
  false);
SELECT pg_temp.expect_error('D-fix1 store cannot change after create',
  $q$SELECT public.pos_bulk_order_save_core(
       '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
       pg_temp.bo_payload5('r5-store-lock', 'r5-cust', 'r5-store-2',
         '2027-02-14T08:00:00Z',
         jsonb_build_array(pg_temp.bo_line5('r5-sl-l1', 'r5-store-lock', 1,
           'r5-prod', 'R5 Prod', 1000, 1, 0))),
       false)$q$,
  'The store cannot change after the faktur is created.');
SELECT pg_temp.expect_true('D-fix1 store and stock unchanged',
  (SELECT store_id = 'r5-store' FROM public.bulk_orders
    WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
      AND id = 'r5-store-lock')
  AND (SELECT COUNT(*) FROM public.stock_operations
        WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
          AND source_id = 'r5-store-lock') = 1);

SELECT public.pos_bulk_order_save_core(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
  pg_temp.bo_payload5('r5-price', 'r5-cust', 'r5-store',
    '2027-02-15T08:00:00Z',
    jsonb_build_array(pg_temp.bo_line5('r5-price-l1', 'r5-price', 1,
      'r5-prod', 'R5 Prod', 10000, 1, 0))),
  false);
SELECT public.pos_bulk_order_save_core(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
  pg_temp.bo_payload5('r5-price', 'r5-cust', 'r5-store',
    '2027-02-15T08:00:00Z',
    jsonb_build_array(pg_temp.bo_line5('r5-price-l1', 'r5-price', 1,
      'r5-prod', 'R5 Prod', 10000, 900, 0))),
  false);
DO $$
DECLARE
  tenant uuid := '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b';
  v_payload jsonb;
BEGIN
  v_payload := pg_temp.bo_payload5(
    'r5-price', 'r5-cust', 'r5-store', '2027-02-15T08:00:00Z',
    jsonb_build_array(pg_temp.bo_line5('r5-price-l1', 'r5-price', 1,
      'r5-prod', 'R5 Prod', 12000, 1, 0)));
  v_payload := jsonb_set(v_payload, '{bulk_order,checked_at}',
    '"2027-02-15T08:00:00Z"'::jsonb);
  v_payload := jsonb_set(v_payload, '{bulk_order,checked_by}',
    '"r5-owner"'::jsonb);
  PERFORM public.pos_bulk_order_save_core(tenant, 'r5-cash', v_payload, false);
  PERFORM pg_temp.expect_true('D-fix3 cashier keeps owner price 900',
    (SELECT unit_price_minor_units = 900 FROM public.bulk_order_lines
      WHERE customer_id = tenant AND id = 'r5-price-l1')
    AND (SELECT (public.pos_bulk_order_totals(tenant, 'r5-price')
                 ->>'items_total')::bigint = 10800));
END $$;

-- ============================================== NUMBERS LIKE THE APP ====
-- The faktur part of frontend/test/core/shop_day_reconcile_test.dart, in minor
-- units: both sides must give the same balances and revenue.
INSERT INTO public.customers (id, name) VALUES ('5d5d5d5d-5d5d-4d5d-8d5d-5d5d5d5d5d5d', 'Test Shop C');
INSERT INTO public.pos_users
  (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
VALUES ('r5i-owner', '5d5d5d5d-5d5d-4d5d-8d5d-5d5d5d5d5d5d', 'r5iowner', 'OWNER', 's', 'h-r5i-owner', true,
        '[]'::jsonb);
INSERT INTO public.shifts (id, customer_id, cashier_id, status,
                           opening_cash_minor_units, device_id, opened_at)
VALUES ('r5i-shift', '5d5d5d5d-5d5d-4d5d-8d5d-5d5d5d5d5d5d', 'r5i-owner', 'OPEN', 0, 'fp-r5i', now());
INSERT INTO public.stores
  (id, customer_id, name, pos_direct_deduction, auto_picklist,
   created_at, updated_at)
VALUES ('r5i-store', '5d5d5d5d-5d5d-4d5d-8d5d-5d5d5d5d5d5d', 'R5I Store', true, true, now(), now());
INSERT INTO public.pos_products
  (id, customer_id, name, code, unit, selling_price_minor_units,
   bought_price_minor_units, is_active, created_at, updated_at,
   workers_price_minor_units)
VALUES
  ('r5i-sugar', '5d5d5d5d-5d5d-4d5d-8d5d-5d5d5d5d5d5d', 'sugar', 'R5IS', 'kuntal', 850000, 1, 1, now(), now(), 3000),
  ('r5i-duket', '5d5d5d5d-5d5d-4d5d-8d5d-5d5d5d5d5d5d', 'duket', 'R5ID', 'kuntal', 1500000, 1, 1, now(), now(), 3000),
  ('r5i-zeyt', '5d5d5d5d-5d5d-4d5d-8d5d-5d5d5d5d5d5d', 'zeyt', 'R5IZ', 'carton', 210000, 1, 1, now(), now(), 500);
INSERT INTO public.store_inventory
  (id, customer_id, store_id, product_id, on_hand_milliunits,
   reorder_milliunits, created_at, updated_at)
SELECT 'si-' || id, '5d5d5d5d-5d5d-4d5d-8d5d-5d5d5d5d5d5d', 'r5i-store', id, 1000000, 0, now(), now()
  FROM public.pos_products WHERE customer_id = '5d5d5d5d-5d5d-4d5d-8d5d-5d5d5d5d5d5d';
INSERT INTO public.pos_customers (id, customer_id, name, created_at, updated_at)
VALUES ('r5i-cust', '5d5d5d5d-5d5d-4d5d-8d5d-5d5d5d5d5d5d', 'Aymen Tahir', now(), now());
INSERT INTO public.bulk_customers
  (id, customer_id, pos_customer_id, added_by, created_at, updated_at)
VALUES ('bc-r5i-cust', '5d5d5d5d-5d5d-4d5d-8d5d-5d5d5d5d5d5d', 'r5i-cust', 'r5i-owner', now(), now());

DO $$
DECLARE
  tenant uuid := '5d5d5d5d-5d5d-4d5d-8d5d-5d5d5d5d5d5d';
  v_f1 jsonb;
  v_f2 jsonb;
  v_totals jsonb;
BEGIN
  PERFORM public.pos_bulk_order_save_core(tenant, 'r5i-owner',
    pg_temp.bo_payload5('r5i-f1', 'r5i-cust', 'r5i-store',
      '2027-02-20T08:00:00Z', jsonb_build_array(
        pg_temp.bo_line5('r5i-f1-1', 'r5i-f1', 1, 'r5i-sugar', 'sugar',
          20000, 850000, 3000))), false);
  PERFORM public.pos_faktur_pay(tenant, 'r5i-owner', 'r5i-f1',
    15000000, 0, false, 'r5i-g1');
  PERFORM public.pos_bulk_order_save_core(tenant, 'r5i-owner',
    pg_temp.bo_payload5('r5i-f2', 'r5i-cust', 'r5i-store',
      '2027-02-20T09:00:00Z', jsonb_build_array(
        pg_temp.bo_line5('r5i-f2-1', 'r5i-f2', 1, 'r5i-sugar', 'sugar',
          50000, 850000, 3000),
        pg_temp.bo_line5('r5i-f2-2', 'r5i-f2', 2, 'r5i-duket', 'duket',
          20000, 1500000, 3000),
        pg_temp.bo_line5('r5i-f2-3', 'r5i-f2', 3, 'r5i-zeyt', 'zeyt',
          100000, 210000, 500))), false);
  PERFORM public.pos_faktur_pay(tenant, 'r5i-owner', 'r5i-f2',
    30000000, 60000000, false, 'r5i-g2');

  v_f1 := public.pos_bulk_order_totals(tenant, 'r5i-f1');
  v_f2 := public.pos_bulk_order_totals(tenant, 'r5i-f2');
  PERFORM pg_temp.expect_true('I2 F-1 total 170,600 balance 20,600',
    (v_f1->>'items_total')::bigint = 17000000
    AND (v_f1->>'workers_total')::bigint = 60000
    AND (v_f1->>'items_balance')::bigint = 2000000
    AND (v_f1->>'workers_balance')::bigint = 60000, v_f1::text);
  PERFORM pg_temp.expect_true('I2 F-2 total 937,600 balance 58,200',
    (v_f2->>'items_total')::bigint = 93500000
    AND (v_f2->>'workers_total')::bigint = 260000
    AND (v_f2->>'items_balance')::bigint
      + (v_f2->>'workers_balance')::bigint = 3760000, v_f2::text);

  v_totals := public.pos_sales_totals(tenant,
    '2020-01-01T00:00:00Z'::timestamptz, '2030-01-01T00:00:00Z'::timestamptz);
  PERFORM pg_temp.expect_true('I2 revenue 1,105,000, paid notes are not collected money',
    (v_totals->>'revenue')::bigint = 110500000
    AND (v_totals->>'sales_count')::bigint = 2
    AND (v_totals->>'cash_revenue')::bigint = 0
    AND (v_totals->>'bank_revenue')::bigint = 0, v_totals::text);
  PERFORM pg_temp.expect_true('I2 faktur debt is not customer credit',
    NOT EXISTS (SELECT 1 FROM public.pos_credit_customer_balances(tenant)
                 WHERE outstanding_minor_units <> 0));
  PERFORM pg_temp.expect_true('I2 stock left once',
    pg_temp.stock5(tenant, 'r5i-store', 'r5i-sugar') = 930000
    AND pg_temp.stock5(tenant, 'r5i-store', 'r5i-duket') = 980000
    AND pg_temp.stock5(tenant, 'r5i-store', 'r5i-zeyt') = 900000);
END $$;

-- ================================================ EDITED SALES AND STOCK ====
-- An edit may add, drop, replace or resize lines; stock follows the goods and
-- a void puts everything back exactly once. The web sends lines without ids
-- and only a unit index (0 = the biggest unit).
INSERT INTO public.pos_products
  (id, customer_id, name, code, unit, pack_units_json,
   selling_price_minor_units, bought_price_minor_units, is_active,
   created_at, updated_at, workers_price_minor_units)
VALUES
  ('r5e-a', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'R5E Sugar', 'R5E1',
   'Kuntal',
   '[{"unit":"Kilo","factor_milliunits":100000,"price_minor_units":120}]',
   10000, 8000, 1, now(), now(), 0),
  ('r5e-b', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'R5E Oil', 'R5E2',
   'Piece', NULL, 5000, 300, 1, now(), now(), 0),
  ('r5e-dp', '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'R5E Bought', 'R5E3',
   'Kuntal', '[{"unit":"Kilo","factor_milliunits":100000}]',
   10000, 8000, 1, now(), now(), 0);
UPDATE public.pos_products SET avg_cost_mm = 80000
 WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
   AND id IN ('r5e-a', 'r5e-b');
INSERT INTO public.store_inventory
  (id, customer_id, store_id, product_id, on_hand_milliunits,
   reorder_milliunits, created_at, updated_at)
SELECT 'si-' || p, '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-store', p, q,
       0, now(), now()
  FROM (VALUES ('r5e-a', 1000000), ('r5e-b', 100000), ('r5e-dp', 0)) v(p, q);

CREATE OR REPLACE FUNCTION pg_temp.sell5(
  p_sale text, p_items jsonb, p_total bigint,
  p_later boolean DEFAULT false, p_now jsonb DEFAULT NULL
) RETURNS void LANGUAGE sql AS $$
  SELECT public.pos_create_sale(
    '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner', 'fp-r5a', 'r5-shift',
    p_sale, p_items, 'CASH', 0, p_total, NULL, p_sale, NULL, NULL,
    p_later, p_now);
$$;

CREATE OR REPLACE FUNCTION pg_temp.item5(
  p_id text, p_product text, p_qty bigint, p_factor bigint, p_price bigint
) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'id', p_id, 'product_id', p_product, 'product_name_snapshot', p_product,
    'unit_price_snapshot_minor_units', p_price, 'quantity_text', 'x',
    'billing_quantity_milliunits', p_qty, 'unit_factor_milliunits', p_factor,
    'line_discount_minor_units', 0,
    'line_total_minor_units', p_qty * p_price / 1000,
    'stock_store_id', 'r5-store')
$$;

-- The shape the web sends: no ids, no factor.
CREATE OR REPLACE FUNCTION pg_temp.web5(
  p_product text, p_qty bigint, p_unit int, p_price bigint
) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'product_id', p_product, 'quantity_milliunits', p_qty,
    'unit_index', p_unit, 'unit_price_minor_units', p_price)
$$;

CREATE OR REPLACE FUNCTION pg_temp.edit5(
  p_sale text, p_no int, p_lines jsonb, p_total bigint
) RETURNS void LANGUAGE sql AS $$
  SELECT public.pos_sale_edit_apply_core(
    '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
    jsonb_build_object(
      'sale_id', p_sale, 'revision_id', p_sale || '-rev-' || p_no,
      'revision_no', p_no, 'kind', 'ITEMS', 'lines', p_lines,
      'payments', jsonb_build_array(jsonb_build_object(
        'method', 'CASH', 'amount_minor_units', p_total))));
$$;

CREATE OR REPLACE FUNCTION pg_temp.is5(
  p_label text, p_a bigint, p_b bigint
) RETURNS void LANGUAGE sql AS $$
  SELECT pg_temp.expect_true(p_label, a = p_a AND b = p_b,
    'sugar ' || a || ', oil ' || b)
    FROM (SELECT
      pg_temp.stock5('5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-store', 'r5e-a') a,
      pg_temp.stock5('5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-store', 'r5e-b') b) s;
$$;

CREATE OR REPLACE FUNCTION pg_temp.void5(p_sale text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.pos_void_sale(
    '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner', p_sale, 'test');
  PERFORM pg_temp.is5('void of ' || p_sale || ' puts all stock back',
                      1000000, 100000);
  PERFORM pg_temp.expect_true('void of ' || p_sale || ': ledger, cost, conflicts',
    (SELECT bool_and(si.on_hand_milliunits = o.q + COALESCE((
        SELECT SUM(CASE
            WHEN m.kind IN ('SALE_DEDUCTION', 'ADJUSTMENT_OUT', 'TRANSFER_OUT')
              THEN -m.quantity_milliunits ELSE m.quantity_milliunits END)
          FROM public.stock_movements m
         WHERE m.customer_id = si.customer_id AND m.store_id = si.store_id
           AND m.product_id = si.product_id AND m.status = 'APPLIED'), 0))
       FROM (VALUES ('r5e-a', 1000000), ('r5e-b', 100000)) o(p, q)
       JOIN public.store_inventory si
         ON si.customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
        AND si.store_id = 'r5-store' AND si.product_id = o.p)
    AND (SELECT bool_and(avg_cost_mm = 80000) FROM public.pos_products
          WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
            AND id IN ('r5e-a', 'r5e-b'))
    AND NOT EXISTS (SELECT 1 FROM public.inventory_sync_conflicts
          WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
            AND product_id IN ('r5e-a', 'r5e-b')));
END $$;

-- Resize, then void.
SELECT pg_temp.sell5('r5e-1',
  jsonb_build_array(pg_temp.item5('r5e-1a', 'r5e-b', 5000, 1000, 5000)), 25000);
SELECT pg_temp.edit5('r5e-1', 1,
  jsonb_build_array(pg_temp.web5('r5e-b', 3000, 0, 5000)), 15000);
SELECT pg_temp.is5('edit 5 to 3 returns 2', 1000000, 97000);
SELECT pg_temp.void5('r5e-1');

-- Drop a line, then void.
SELECT pg_temp.sell5('r5e-2', jsonb_build_array(
  pg_temp.item5('r5e-2a', 'r5e-a', 2000, 100000, 10000),
  pg_temp.item5('r5e-2b', 'r5e-b', 4000, 1000, 5000)), 40000);
SELECT pg_temp.is5('sold 2 kuntal and 4 pieces', 800000, 96000);
SELECT pg_temp.edit5('r5e-2', 1,
  jsonb_build_array(pg_temp.web5('r5e-a', 2000, 0, 10000)), 20000);
SELECT pg_temp.is5('dropped line is back in stock', 800000, 100000);
SELECT pg_temp.void5('r5e-2');

-- Replace the only line, change it again, then void.
SELECT pg_temp.sell5('r5e-3',
  jsonb_build_array(pg_temp.item5('r5e-3a', 'r5e-b', 4000, 1000, 5000)), 20000);
SELECT pg_temp.edit5('r5e-3', 1,
  jsonb_build_array(pg_temp.web5('r5e-a', 50000, 1, 120)), 6000);
SELECT pg_temp.is5('replaced by 50 kilo', 950000, 100000);
SELECT pg_temp.expect_true('web line keeps its unit',
  (SELECT quantity_text = '50 Kilo' AND unit_factor_milliunits = 1000
     FROM public.sale_items
    WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
      AND sale_id = 'r5e-3'));
SELECT pg_temp.edit5('r5e-3', 2,
  jsonb_build_array(pg_temp.web5('r5e-a', 1000, 0, 10000)), 10000);
SELECT pg_temp.is5('1 kuntal is 100 kilo', 900000, 100000);
SELECT pg_temp.void5('r5e-3');

-- Two units of one product stay two lines; a line is added.
SELECT pg_temp.sell5('r5e-4', jsonb_build_array(
  pg_temp.item5('r5e-4a', 'r5e-a', 1000, 100000, 10000),
  pg_temp.item5('r5e-4b', 'r5e-a', 20000, 1000, 120)), 12400);
SELECT pg_temp.edit5('r5e-4', 1, jsonb_build_array(
  pg_temp.web5('r5e-a', 30000, 1, 120),
  pg_temp.web5('r5e-a', 1000, 0, 10000),
  pg_temp.web5('r5e-b', 1000, 0, 5000)), 18600);
SELECT pg_temp.is5('kuntal and kilo lines both count', 870000, 99000);
SELECT pg_temp.expect_true('both old lines kept their identity',
  (SELECT count(*) FROM public.sale_items
    WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
      AND sale_id = 'r5e-4') = 3
  AND (SELECT billing_quantity_milliunits FROM public.sale_items
        WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
          AND id = 'r5e-4b') = 30000);
SELECT pg_temp.void5('r5e-4');

-- A till names its lines and sends factors.
SELECT pg_temp.sell5('r5e-5',
  jsonb_build_array(pg_temp.item5('r5e-5a', 'r5e-a', 1000, 100000, 10000)), 10000);
SELECT pg_temp.edit5('r5e-5', 1, jsonb_build_array(
  pg_temp.item5('r5e-5a', 'r5e-a', 2000, 100000, 10000),
  pg_temp.item5('r5e-5b', 'r5e-b', 3000, 1000, 5000)), 35000);
SELECT pg_temp.is5('till edit', 800000, 97000);
SELECT pg_temp.expect_true('the till''s line id is kept',
  EXISTS (SELECT 1 FROM public.sale_items
    WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
      AND sale_id = 'r5e-5' AND id = 'r5e-5b'));
SELECT pg_temp.void5('r5e-5');

-- Collect later: handed-over goods can not be edited away, and take-now rows
-- of one line are added up.
SELECT pg_temp.expect_error('take now is summed per line',
  $q$SELECT pg_temp.sell5('r5e-6x',
    jsonb_build_array(pg_temp.item5('r5e-6xa', 'r5e-b', 5000, 1000, 5000)),
    25000, true,
    '[{"sale_item_id":"r5e-6xa","quantity_milliunits":3000},
      {"sale_item_id":"r5e-6xa","quantity_milliunits":3000}]')$q$,
  'Take now exceeds');
SELECT pg_temp.sell5('r5e-6', jsonb_build_array(
  pg_temp.item5('r5e-6a', 'r5e-b', 5000, 1000, 5000),
  pg_temp.item5('r5e-6b', 'r5e-a', 1000, 100000, 10000)), 35000, true,
  '[{"sale_item_id":"r5e-6a","quantity_milliunits":2000}]');
SELECT pg_temp.expect_error('below the handed-over quantity',
  $q$SELECT pg_temp.edit5('r5e-6', 1, jsonb_build_array(
    pg_temp.web5('r5e-b', 1000, 0, 5000),
    pg_temp.web5('r5e-a', 1000, 0, 10000)), 15000)$q$,
  'R5E Oil: 2 already handed over');
SELECT pg_temp.expect_error('dropping a handed-over line',
  $q$SELECT pg_temp.edit5('r5e-6', 1, jsonb_build_array(
    pg_temp.web5('r5e-a', 1000, 0, 10000)), 10000)$q$,
  'already handed over');
SELECT pg_temp.is5('refused edits moved nothing', 900000, 95000);

-- Purchases: a price-only edit moves the average, and the smaller unit works.
SELECT public.pos_apply_direct_purchase(
  '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5e-dp-1',
  jsonb_build_object(
    'direct_purchase', jsonb_build_object(
      'id', 'r5e-dp-1', 'store_id', 'r5-store', 'payment_method', 'CASH',
      'notes', null, 'purchased_by', 'r5-owner',
      'purchased_at', '2027-01-10T00:00:00Z',
      'created_at', '2027-01-10T00:00:00Z'),
    'direct_purchase_lines', jsonb_build_array(jsonb_build_object(
      'id', 'r5e-dl-1', 'line_no', 1, 'product_id', 'r5e-dp',
      'product_name', 'R5E Bought', 'unit', 'Kilo',
      'quantity_milliunits', 50000, 'unit_cost_minor_units', 80,
      'unit_factor_milliunits', 1000, 'workers_price_minor_units', 0)),
    'stock_operation', jsonb_build_object(
      'id', 'dp-r5e-dp-1', 'kind', 'PURCHASE_RECEIPT', 'status', 'POSTED',
      'store_id', 'r5-store', 'to_store_id', null, 'notes', null,
      'source_kind', 'DIRECT_PURCHASE', 'source_id', 'r5e-dp-1',
      'created_by', 'r5-owner',
      'created_at', '2027-01-10T00:00:00Z',
      'posted_at', '2027-01-10T00:00:00Z'),
    'stock_movements', jsonb_build_array(jsonb_build_object(
      'id', 'dp-r5e-dp-1:0', 'operation_id', 'dp-r5e-dp-1',
      'kind', 'PURCHASE_RECEIPT', 'store_id', 'r5-store',
      'product_id', 'r5e-dp', 'quantity_milliunits', 50000,
      'unit_cost_mm', 80000,
      'occurred_at', '2027-01-10T00:00:00Z',
      'created_at', '2027-01-10T00:00:00Z'))),
  'r5-owner');
SELECT pg_temp.expect_true('purchase of 50 kilo at 80',
  (SELECT avg_cost_mm = 80000 FROM public.pos_products
    WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
      AND id = 'r5e-dp'));

CREATE OR REPLACE FUNCTION pg_temp.buy_edit5(
  p_no int, p_unit text, p_qty bigint, p_cost bigint
) RETURNS void LANGUAGE sql AS $$
  SELECT public.pos_purchase_edit_core(
    '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-owner',
    jsonb_build_object(
      'revision_id', 'r5e-dp-rev-' || p_no, 'purchase_id', 'r5e-dp-1',
      'revision_no', p_no, 'store_id', 'r5-store',
      'created_at', '2027-01-11T00:00:00Z',
      'lines', jsonb_build_array(jsonb_build_object(
        'id', 'r5e-dl-1', 'line_no', 1, 'product_id', 'r5e-dp',
        'unit', p_unit, 'quantity_milliunits', p_qty,
        'unit_cost_minor_units', p_cost, 'workers_price_minor_units', 0))));
$$;
SELECT pg_temp.buy_edit5(1, 'Kilo', 50000, 100);
SELECT pg_temp.expect_true('price-only edit moves the average, not the stock',
  (SELECT avg_cost_mm = 100000 FROM public.pos_products
    WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
      AND id = 'r5e-dp')
  AND pg_temp.stock5('5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-store',
                     'r5e-dp') = 50000);
SELECT pg_temp.buy_edit5(2, 'Kuntal', 1000, 9000);
SELECT pg_temp.expect_true('1 kuntal at 9000 is 100 kilo at 90',
  (SELECT avg_cost_mm = 90000 FROM public.pos_products
    WHERE customer_id = '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'
      AND id = 'r5e-dp')
  AND pg_temp.stock5('5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b', 'r5-store',
                     'r5e-dp') = 100000);

SELECT pg_temp.expect_true('faktur price: configured unit price, else its share',
  public.pos_bulk_line_price('5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b',
    'r5e-a', 'Kilo', 1000, false) = 120
  AND public.pos_bulk_line_price('5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b',
    'r5e-dp', 'Kilo', 1000, false) = 100
  AND public.pos_bulk_line_price('5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b',
    'r5e-a', 'Kuntal', 100000, false) = 10000);

-- =============================================================== CLEANUP ====
DO $$
DECLARE
  v_c uuid;
  v_table text;
BEGIN
  FOREACH v_c IN ARRAY ARRAY[
    '5b5b5b5b-5b5b-4b5b-8b5b-5b5b5b5b5b5b'::uuid,
    '5c5c5c5c-5c5c-4c5c-8c5c-5c5c5c5c5c5c'::uuid,
    '5d5d5d5d-5d5d-4d5d-8d5d-5d5d5d5d5d5d'::uuid
  ] LOOP
    ALTER TABLE public.sale_pickups DISABLE TRIGGER sale_pickups_no_delete;
    ALTER TABLE public.bulk_order_takes DISABLE TRIGGER bulk_order_takes_no_delete;
    ALTER TABLE public.bulk_order_payments DISABLE TRIGGER bulk_order_payments_no_delete;
    ALTER TABLE public.bulk_order_cancels DISABLE TRIGGER bulk_order_cancels_no_delete;
    FOREACH v_table IN ARRAY ARRAY[
      'sync_mirror', 'sync_outbox', 'stock_movements', 'stock_operations',
      'sale_pickups', 'picklist_items', 'picklists',
      'sale_payment_changes', 'sale_revisions',
      'bulk_order_cancels', 'bulk_order_takes', 'bulk_order_payments', 'bulk_order_lines',
      'bulk_orders', 'faktur_cities', 'credit_repayments', 'void_requests',
      'cash_movements', 'sale_payments', 'sale_items', 'sales',
      'workers_pay_entries', 'purchase_revisions',
      'direct_purchase_lines', 'direct_purchases',
      'bulk_customer_prices', 'bulk_customers',
      'store_inventory', 'stores', 'pos_products', 'shifts',
      'pos_customers', 'pos_audit_logs', 'pos_users', 'actor_grants'
    ] LOOP
      IF EXISTS (SELECT 1 FROM information_schema.columns
                  WHERE table_schema = 'public' AND table_name = v_table
                    AND column_name = 'customer_id') THEN
        EXECUTE format('DELETE FROM public.%I WHERE customer_id = $1', v_table)
          USING v_c;
      END IF;
    END LOOP;
    ALTER TABLE public.sale_pickups ENABLE TRIGGER sale_pickups_no_delete;
    ALTER TABLE public.bulk_order_takes ENABLE TRIGGER bulk_order_takes_no_delete;
    ALTER TABLE public.bulk_order_payments ENABLE TRIGGER bulk_order_payments_no_delete;
    ALTER TABLE public.bulk_order_cancels ENABLE TRIGGER bulk_order_cancels_no_delete;
    DELETE FROM public.device_registrations
     WHERE activation_code IN ('R5-CODE-AAAA-BBBB-CCCC-DDDD',
                               'R5-CODE-EEEE-FFFF-1111-2222');
    DELETE FROM public.licenses
     WHERE customer_id = v_c
        OR activation_code IN ('R5-CODE-AAAA-BBBB-CCCC-DDDD',
                               'R5-CODE-EEEE-FFFF-1111-2222');
    DELETE FROM public.customers WHERE id = v_c;
  END LOOP;
END $$;

SELECT 'ALL ROUND 5 DATA CHECKS PASSED' AS result;
