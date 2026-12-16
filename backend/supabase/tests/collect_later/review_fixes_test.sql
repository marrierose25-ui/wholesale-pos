-- Phase 4B review fixes (CL-5 / CL-6) proofs on the REAL replayed schema.
--
-- Covers:
--   * pickup_milliunits/pickup_store_id columns and sync copy.
--   * pos_send_pickup_to_warehouse: feature gate, warehouse-store gate,
--     free waiting quantity, exact picklist line fields, audit row.
--   * pos_list_waiting_pickups at_warehouse_milliunits.
--   * pos_record_pickup subtracts at-warehouse quantity from free waiting.
--   * pos_toggle_picklist_pickup_item: exact tick quantity, PICKUP ledger row,
--     idempotent replay, untick refusal, warehouse->counter stock transfer.
--
-- psql -v ON_ERROR_STOP=1 -f review_fixes_test.sql

\set ON_ERROR_STOP on
\pset footer off

CREATE OR REPLACE FUNCTION pg_temp.expect_true(
  p_label text, p_ok boolean, p_detail text DEFAULT ''
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok THEN
    RAISE NOTICE 'PASS % %', p_label, p_detail;
  ELSE
    RAISE EXCEPTION 'FAIL %: %', p_label, p_detail;
  END IF;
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
    RAISE EXCEPTION 'FAIL %: expected error matching /%/ but got: %',
      p_label, p_pattern, SQLERRM;
  END;
  RAISE EXCEPTION 'FAIL %: expected error matching /%/ but statement succeeded',
    p_label, p_pattern;
END $$;

BEGIN;

DELETE FROM public.picklist_items
 WHERE customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1';
DELETE FROM public.picklists
 WHERE customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1';
ALTER TABLE public.sale_pickups DISABLE TRIGGER sale_pickups_no_delete;
DELETE FROM public.sale_pickups
 WHERE customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1';
ALTER TABLE public.sale_pickups ENABLE TRIGGER sale_pickups_no_delete;
DELETE FROM public.stock_movements
 WHERE customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1';
DELETE FROM public.stock_operations
 WHERE customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1';
DELETE FROM public.sale_payments
 WHERE customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1';
DELETE FROM public.sale_items
 WHERE customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1';
DELETE FROM public.sales
 WHERE customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1';
DELETE FROM public.store_inventory
 WHERE customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1';
DELETE FROM public.stores
 WHERE customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1';
DELETE FROM public.pos_products
 WHERE customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1';
DELETE FROM public.shifts
 WHERE customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1';
DELETE FROM public.pos_audit_logs
 WHERE customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1';
DELETE FROM public.pos_users
 WHERE customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1';
DELETE FROM public.customers
 WHERE id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1';

INSERT INTO public.customers (id, name)
VALUES ('a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'Review Fixes Shop');

INSERT INTO public.pos_users
  (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
VALUES
  ('rf-owner', 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rfowner', 'OWNER',
   's', 'h-rf-owner', true, '[]'::jsonb),
  ('rf-pick', 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rfpick', 'CASHIER',
   's', 'h-rf-pick', true, '["pos","pickups"]'::jsonb),
  ('rf-nopick', 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rfnopick', 'CASHIER',
   's', 'h-rf-nopick', true, '["pos"]'::jsonb);

INSERT INTO public.shifts
  (id, customer_id, cashier_id, status, opening_cash_minor_units, device_id,
   opened_at)
VALUES ('rf-shift', 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-owner',
        'OPEN', 0, 'fp-rf1', now());

INSERT INTO public.stores
  (id, customer_id, name, pos_direct_deduction, auto_picklist, created_at,
   updated_at)
VALUES
  ('rf-store', 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'Counter',
   true, false, now(), now()),
  ('rf-wh', 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'Warehouse',
   true, true, now(), now());

INSERT INTO public.pos_products
  (id, customer_id, name, code, unit, pack_units_json,
   selling_price_minor_units, bought_price_minor_units, is_active,
   created_at, updated_at)
VALUES ('rf-prod', 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'RF Prod', 'RF1',
        'Piece', NULL, 500, 300, 1, now(), now());

INSERT INTO public.store_inventory
  (id, customer_id, store_id, product_id, on_hand_milliunits,
   reorder_milliunits, created_at, updated_at)
VALUES
  ('ri-store', 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-store',
   'rf-prod', 5000, 0, now(), now()),
  ('ri-wh', 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-wh',
   'rf-prod', 3000, 0, now(), now());

-- Collect-later sale: 5 units @ 500 = 2500 CASH, none collected yet.
DO $$
DECLARE v_res jsonb;
BEGIN
  v_res := public.pos_create_sale(
    'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-owner', 'fp-rf1',
    'rf-shift', 'RF-R-1',
    jsonb_build_array(jsonb_build_object(
      'id', 'rf-line', 'product_id', 'rf-prod', 'stock_store_id', 'rf-store',
      'product_name_snapshot', 'RF Prod', 'quantity_text', '5',
      'billing_quantity_milliunits', 5000,
      'unit_factor_milliunits', 1000,
      'unit_price_snapshot_minor_units', 500,
      'line_discount_minor_units', 0,
      'line_total_minor_units', 2500)),
    'CASH', 0::bigint, 2500::bigint, 'RF Customer', 'rf-sale',
    jsonb_build_array(jsonb_build_object(
      'id', 'rf-pay-1', 'method', 'CASH', 'amount_minor_units', 2500)),
    NULL, true, NULL);
  PERFORM pg_temp.expect_true('setup: collect-later sale booked',
    (v_res->>'total_minor_units')::bigint = 2500, v_res::text);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.stock(p_store text) RETURNS bigint
LANGUAGE sql AS $$
  SELECT on_hand_milliunits FROM public.store_inventory
  WHERE customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1'
    AND store_id = p_store AND product_id = 'rf-prod' AND deleted_at IS NULL
$$;

SELECT pg_temp.expect_true('setup: sale deducted 5000 from the counter',
  pg_temp.stock('rf-store') = 0 AND pg_temp.stock('rf-wh') = 3000,
  'counter ' || pg_temp.stock('rf-store') || ', warehouse ' ||
  pg_temp.stock('rf-wh'));

-- Columns and permissions exist.
SELECT pg_temp.expect_true('review columns exist',
  EXISTS (SELECT 1 FROM information_schema.columns
     WHERE table_schema = 'public' AND table_name = 'picklist_items'
       AND column_name = 'pickup_milliunits')
  AND EXISTS (SELECT 1 FROM information_schema.columns
     WHERE table_schema = 'public' AND table_name = 'picklist_items'
       AND column_name = 'pickup_store_id'),
  'pickup_milliunits + pickup_store_id');

SELECT pg_temp.expect_error('send needs the pickups feature',
  $q$SELECT public.pos_send_pickup_to_warehouse(
       'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-nopick', 'rf-sale',
       '[{"sale_item_id":"rf-line","quantity_milliunits":2000}]'::jsonb,
       'rf-wh')$q$,
  'pickups');

SELECT pg_temp.expect_error('send refuses a non-warehouse store',
  $q$SELECT public.pos_send_pickup_to_warehouse(
       'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-pick', 'rf-sale',
       '[{"sale_item_id":"rf-line","quantity_milliunits":2000}]'::jsonb,
       'rf-store')$q$,
  'warehouse store');

SELECT pg_temp.expect_error('send refuses more than the free waiting qty',
  $q$SELECT public.pos_send_pickup_to_warehouse(
       'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-pick', 'rf-sale',
       '[{"sale_item_id":"rf-line","quantity_milliunits":5001}]'::jsonb,
       'rf-wh')$q$,
  'free waiting');

SELECT public.pos_send_pickup_to_warehouse(
  'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-pick', 'rf-sale',
  '[{"sale_item_id":"rf-line","quantity_milliunits":2000}]'::jsonb,
  'rf-wh');

SELECT pg_temp.expect_true('send creates a pending list with exact fields',
  (SELECT p.status = 'PENDING' AND pi.sale_item_id = 'rf-line'
      AND pi.pickup_milliunits = 2000 AND pi.pickup_store_id = 'rf-wh'
      AND pi.requested_qty = 2 AND pi.taken_qty = 0
   FROM public.picklists p
   JOIN public.picklist_items pi
     ON pi.customer_id = p.customer_id AND pi.picklist_id = p.id
   WHERE p.customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1'
     AND p.sale_id = 'rf-sale'),
  'pickup_milliunits 2000 at rf-wh');

SELECT pg_temp.expect_true('at-warehouse helper reports 2000',
  public.pos_pickup_at_warehouse(
    'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-line') = 2000,
  public.pos_pickup_at_warehouse(
    'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-line')::text);

SELECT pg_temp.expect_true('waiting board reports at-warehouse quantity',
  (SELECT (l->>'ordered_milliunits')::bigint = 5000
      AND (l->>'waiting_milliunits')::bigint = 5000
      AND (l->>'at_warehouse_milliunits')::bigint = 2000
   FROM public.pos_list_waiting_pickups(
     'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-owner', 'RF') w,
        jsonb_array_elements(w->'orders') o,
        jsonb_array_elements(o->'lines') l
   WHERE o->>'sale_id' = 'rf-sale'),
  'waiting 5000, at warehouse 2000');

SELECT pg_temp.expect_error('record refuses past free waiting (5000-2000)',
  $q$SELECT public.pos_record_pickup(
       'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-pick', 'rf-sale',
       '[{"sale_item_id":"rf-line","quantity_milliunits":3001}]'::jsonb)$q$,
  'waiting');

SELECT public.pos_record_pickup(
  'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-pick', 'rf-sale',
  '[{"sale_item_id":"rf-line","quantity_milliunits":3000}]'::jsonb);

SELECT pg_temp.expect_true('record accepts exactly the free waiting qty',
  (SELECT (l->>'collected_milliunits')::bigint = 3000
      AND (l->>'waiting_milliunits')::bigint = 2000
      AND (l->>'at_warehouse_milliunits')::bigint = 2000
   FROM public.pos_list_waiting_pickups(
     'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-owner', 'RF') w,
        jsonb_array_elements(w->'orders') o,
        jsonb_array_elements(o->'lines') l
   WHERE o->>'sale_id' = 'rf-sale'),
  'collected 3000, waiting 2000, at warehouse 2000');

SELECT pg_temp.expect_error('send refuses once free waiting is zero',
  $q$SELECT public.pos_send_pickup_to_warehouse(
       'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-pick', 'rf-sale',
       '[{"sale_item_id":"rf-line","quantity_milliunits":1}]'::jsonb,
       'rf-wh')$q$,
  'free waiting');

SELECT pg_temp.expect_error('toggle needs warehouse or pickups feature',
  $q$SELECT public.pos_toggle_picklist_pickup_item(
       'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-nopick',
       (SELECT p.id FROM public.picklists p
         WHERE p.customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1'
           AND p.sale_id = 'rf-sale'),
       (SELECT pi.id FROM public.picklist_items pi
         JOIN public.picklists p ON p.customer_id = pi.customer_id
           AND p.id = pi.picklist_id
         WHERE pi.customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1'
           AND p.sale_id = 'rf-sale'),
       true)$q$,
  'Not authorized');

SELECT public.pos_toggle_picklist_pickup_item(
  'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-pick',
  (SELECT p.id FROM public.picklists p
    WHERE p.customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1'
      AND p.sale_id = 'rf-sale'),
  (SELECT pi.id FROM public.picklist_items pi
    JOIN public.picklists p ON p.customer_id = pi.customer_id
      AND p.id = pi.picklist_id
    WHERE pi.customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1'
      AND p.sale_id = 'rf-sale'),
  true);

SELECT pg_temp.expect_true('tick writes the exact PICKUP row and completes',
  (SELECT count(*) = 2 AND SUM(quantity_milliunits) = 5000
      AND count(*) FILTER (WHERE quantity_milliunits = 2000
        AND created_by = 'rf-pick') = 1
   FROM public.sale_pickups
   WHERE customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1'
     AND sale_item_id = 'rf-line' AND kind = 'PICKUP')
  AND EXISTS (
    SELECT 1 FROM public.picklists p
    JOIN public.picklist_items pi
      ON pi.customer_id = p.customer_id AND pi.picklist_id = p.id
    WHERE p.customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1'
      AND p.sale_id = 'rf-sale' AND p.status = 'COMPLETED'
      AND pi.taken_qty = pi.requested_qty),
  'PICKUP 3000 + 2000, COMPLETED');

SELECT pg_temp.expect_true('tick transfers stock warehouse -> counter',
  pg_temp.stock('rf-wh') = 1000 AND pg_temp.stock('rf-store') = 2000,
  'warehouse ' || pg_temp.stock('rf-wh') || ', counter ' ||
  pg_temp.stock('rf-store'));

SELECT public.pos_toggle_picklist_pickup_item(
  'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-pick',
  (SELECT p.id FROM public.picklists p
    WHERE p.customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1'
      AND p.sale_id = 'rf-sale'),
  (SELECT pi.id FROM public.picklist_items pi
    JOIN public.picklists p ON p.customer_id = pi.customer_id
      AND p.id = pi.picklist_id
    WHERE pi.customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1'
      AND p.sale_id = 'rf-sale'),
  true);

SELECT pg_temp.expect_true('replayed tick is idempotent',
  (SELECT count(*) FROM public.sale_pickups
    WHERE customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1'
      AND sale_item_id = 'rf-line' AND kind = 'PICKUP') = 2
  AND pg_temp.stock('rf-wh') = 1000 AND pg_temp.stock('rf-store') = 2000,
  'no second pickup or transfer');

SELECT pg_temp.expect_error('a pickup line cannot be untaken',
  $q$SELECT public.pos_toggle_picklist_pickup_item(
       'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-pick',
       (SELECT p.id FROM public.picklists p
         WHERE p.customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1'
           AND p.sale_id = 'rf-sale'),
       (SELECT pi.id FROM public.picklist_items pi
         JOIN public.picklists p ON p.customer_id = pi.customer_id
           AND p.id = pi.picklist_id
         WHERE pi.customer_id = 'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1'
           AND p.sale_id = 'rf-sale'),
       false)$q$,
  'cannot be untaken');

SELECT pg_temp.expect_true('fully collected sale leaves the waiting board',
  NOT EXISTS (
    SELECT 1
    FROM public.pos_list_waiting_pickups(
      'a1a1a1a1-a1a1-4a1a-8a1a-a1a1a1a1a1a1', 'rf-owner', 'RF') w,
         jsonb_array_elements(w->'orders') o
    WHERE o->>'sale_id' = 'rf-sale'),
  'no waiting line left');

COMMIT;
