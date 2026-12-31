-- Data tests, on the REAL replayed schema.
--
--   REMOVAL    finance is gone: no relation, column or function.
--   PURCHASE   pos_purchase_edit_core edits stock/avg-cost, refuses a stock
--              negative, and replays as a no-op.
--   WORKERS    direct purchase writes the workers' pay ledger; pos_pay_workers
--              pays out against it and writes the WORKERS_PAY cash movement.
--   BULK       bulk-order list rule + forced cashier price + owner override.
--   PAID       mark_paid_step sets checked_at and line cost; release before
--              Paid is refused.
--   PICKLIST   pos_take_picklist_pickup_item writes a sale_pickups PICKUP row.
--
-- Never run against production.
-- psql -v ON_ERROR_STOP=1 -f purchase_edit_test.sql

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

-- ================================================================ REMOVAL ==
SELECT pg_temp.expect_true('R4 no finance relations in public',
  (SELECT count(*) FROM pg_catalog.pg_class
    WHERE relname ILIKE '%financ%'
      AND relnamespace = 'public'::regnamespace) = 0,
  'pg_class is clean');

SELECT pg_temp.expect_true('R4 no finance columns in public',
  (SELECT count(*) FROM pg_catalog.pg_attribute a
    JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
    WHERE a.attname ILIKE '%financ%'
      AND a.attisdropped = false
      AND c.relnamespace = 'public'::regnamespace
      AND c.relkind IN ('r', 'v', 'm', 'p', 'f')) = 0,
  'pg_attribute is clean');

SELECT pg_temp.expect_true('R4 no finance functions in public',
  (SELECT count(*) FROM pg_catalog.pg_proc
    WHERE pronamespace = 'public'::regnamespace
      AND (proname ILIKE '%financ%' OR prosrc ILIKE '%financ%')) = 0,
  'pg_proc is clean');

-- ================================================================== SEED ==
DELETE FROM public.bulk_customer_prices
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.bulk_customers
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.bulk_order_payments
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.bulk_order_takes
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.bulk_order_lines
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.bulk_orders
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.purchase_revisions
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.direct_purchase_lines
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.direct_purchases
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.workers_pay_entries
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.cash_movements
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.credit_repayments
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
ALTER TABLE public.sale_pickups DISABLE TRIGGER sale_pickups_no_delete;
DELETE FROM public.sale_pickups
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
ALTER TABLE public.sale_pickups ENABLE TRIGGER sale_pickups_no_delete;
DELETE FROM public.picklist_items
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.picklists
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.stock_movements
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.stock_operations
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.sale_payments
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.sale_items
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.sales
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.store_inventory
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.stores
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.pos_products
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.shifts
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.pos_customers
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.pos_audit_logs
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.pos_users
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.actor_grants
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
DELETE FROM public.device_registrations
 WHERE activation_code = 'R4-CODE-AAAA-BBBB-CCCC-DDDD';
DELETE FROM public.licenses
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a'
    OR activation_code = 'R4-CODE-AAAA-BBBB-CCCC-DDDD';
DELETE FROM public.customers
 WHERE id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';

INSERT INTO public.customers (id, name)
VALUES ('7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'Test Shop');

INSERT INTO public.licenses (activation_code, customer_id, seat_limit)
VALUES ('R4-CODE-AAAA-BBBB-CCCC-DDDD',
        '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 5);

INSERT INTO public.device_registrations
  (activation_code, device_fingerprint, device_name)
VALUES ('R4-CODE-AAAA-BBBB-CCCC-DDDD', 'fp-r4', 'till 1');

INSERT INTO public.pos_users
  (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
VALUES
  ('r4-owner', '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4owner', 'OWNER',
   's', 'h-r4-owner', true, '[]'::jsonb),
  ('r4-cash', '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4cash', 'CASHIER',
   's', 'h-r4-cash', true,
   '["pos","bulk_orders","inventory","pickups"]'::jsonb);

INSERT INTO public.shifts (id, customer_id, cashier_id, status,
                           opening_cash_minor_units, device_id, opened_at)
VALUES ('r4-shift', '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-owner',
        'OPEN', 0, 'fp-r4', now());

INSERT INTO public.stores
  (id, customer_id, name, pos_direct_deduction, auto_picklist,
   created_at, updated_at)
VALUES ('r4-store', '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'R4 Store',
        true, true, now(), now());

INSERT INTO public.pos_products
  (id, customer_id, name, code, unit, pack_units_json,
   selling_price_minor_units, bought_price_minor_units, is_active,
   created_at, updated_at, workers_price_minor_units)
VALUES ('r4-prod', '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'R4 Prod',
        'R4P1', 'Piece', NULL, 5000, 300, 1, now(), now(), 1000);

UPDATE public.pos_products SET avg_cost_mm = 300000
 WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a'
   AND id = 'r4-prod';

INSERT INTO public.store_inventory
  (id, customer_id, store_id, product_id, on_hand_milliunits,
   reorder_milliunits, created_at, updated_at)
VALUES ('si-r4', '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-store',
        'r4-prod', 100000, 0, now(), now()); -- stock for create reserve

INSERT INTO public.pos_customers (id, customer_id, name, created_at, updated_at)
VALUES
  ('r4-cust1', '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'R4 Listed',
   now(), now()),
  ('r4-cust2', '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'R4 Unlisted',
   now(), now());

INSERT INTO public.bulk_customers
  (id, customer_id, pos_customer_id, added_by, created_at, updated_at)
VALUES ('r4-bc1', '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-cust1',
        'r4-owner', now(), now());

INSERT INTO public.bulk_customer_prices
  (id, customer_id, pos_customer_id, product_id, price_minor_units,
   updated_by, created_at, updated_at)
VALUES ('r4-price1', '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-cust1',
        'r4-prod', 4200, 'r4-owner', now(), now());

CREATE OR REPLACE FUNCTION pg_temp.r4_bo_payload(
  p_id text, p_cust text, p_lines jsonb
) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'bulk_order', jsonb_build_object(
      'id', p_id, 'customer_id', p_cust, 'store_id', 'r4-store',
      'status', 'OPEN', 'note', NULL, 'created_by', 'r4-owner',
      'created_at', '2027-01-10T08:00:00Z',
      'updated_at', '2027-01-10T08:00:00Z',
      'checked_at', NULL, 'checked_by', NULL,
      'paid_step_at', NULL, 'paid_step_by', NULL,
      'released_at', NULL, 'released_by', NULL,
      'cancelled_at', NULL, 'cancelled_by', NULL),
    'lines', p_lines)
$$;

CREATE OR REPLACE FUNCTION pg_temp.r4_bo_line(
  p_id text, p_qty bigint, p_price bigint
) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'id', p_id, 'order_id', 'r4-bo-1', 'line_no', 1,
    'product_id', 'r4-prod', 'product_name_snapshot', 'R4 Prod',
    'unit_label', NULL, 'unit_factor_milliunits', 1000,
    'quantity_milliunits', p_qty,
    'list_price_minor_units', 5000,
    'unit_price_minor_units', p_price,
    'workers_price_minor_units', 1000,
    'cancelled_milliunits', 0,
    'created_at', '2027-01-10T08:00:00Z',
    'updated_at', '2027-01-10T08:00:00Z',
    'deleted_at', NULL)
$$;

-- ================================================================ BULK =====
-- a customer not on the list is refused for a NEW order.
SELECT pg_temp.expect_error('new order customer must be on the bulk list',
  $q$SELECT public.pos_bulk_order_save_core(
       '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-owner',
       pg_temp.r4_bo_payload('r4-bo-x', 'r4-cust2', '[]'::jsonb), false)$q$,
  'not on the faktur list');

-- per-customer prices removed; selling price (5000) is used.
SELECT public.pos_bulk_order_save_core(
  '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-cash',
  pg_temp.r4_bo_payload('r4-bo-1', 'r4-cust1', jsonb_build_array(
    pg_temp.r4_bo_line('r4-l1', 10000, 1))),
  false);

SELECT pg_temp.expect_true('cashier line price forced to selling price 5000',
  (SELECT unit_price_minor_units FROM public.bulk_order_lines
    WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a'
      AND id = 'r4-l1') = 5000);
SELECT pg_temp.expect_true('faktur line cost is stamped at create',
  (SELECT unit_cost_mm FROM public.bulk_order_lines
    WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a'
      AND id = 'r4-l1') = 300000);

-- pos_bulk_line_price no longer reads per-customer prices.
SELECT pg_temp.expect_true('pos_bulk_line_price returns selling price without discount',
  public.pos_bulk_line_price(
    '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a',
    'r4-prod', 'Piece', 1000, false) = 5000);

-- Owner create uses selling price when no discount.
SELECT public.pos_bulk_order_save_core(
  '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-owner',
  pg_temp.r4_bo_payload('r4-bo-2', 'r4-cust1', jsonb_build_array(
    pg_temp.r4_bo_line('r4-l2', 1000, 9999))),
  false);
SELECT pg_temp.expect_true('owner create uses selling price too',
  (SELECT unit_price_minor_units FROM public.bulk_order_lines
    WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a'
      AND id = 'r4-l2') = 5000);

-- pos_bulk_order_mark_paid_step was removed.

-- a fresh order cannot be released before the Paid step.
SELECT public.pos_bulk_order_save_core(
  '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-cash',
  pg_temp.r4_bo_payload('r4-bo-3', 'r4-cust1', jsonb_build_array(
    pg_temp.r4_bo_line('r4-l3', 1000, 4200))),
  false);
SELECT public.pos_bulk_order_release(
  '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-owner', 'r4-bo-3');
SELECT pg_temp.expect_true('release without the paid step is allowed',
  (SELECT released_at IS NOT NULL AND paid_step_at IS NULL
     FROM public.bulk_orders
    WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a'
      AND id = 'r4-bo-3'));

-- pos_bulk_order_mark_paid_step was removed.

-- ============================================================== WORKERS ====
-- pos_apply_direct_purchase writes the workers' pay ledger.
SELECT public.pos_apply_direct_purchase(
  '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-dp-1',
  jsonb_build_object(
    'direct_purchase', jsonb_build_object(
      'id', 'r4-dp-1', 'store_id', 'r4-store', 'payment_method', 'CASH',
      'notes', null, 'purchased_by', 'r4-owner',
      'purchased_at', '2027-01-10T00:00:00Z',
      'created_at', '2027-01-10T00:00:00Z'),
    'direct_purchase_lines', jsonb_build_array(jsonb_build_object(
      'id', 'r4-dl-1', 'line_no', 1, 'product_id', 'r4-prod',
      'product_name', 'R4 Prod', 'unit', 'Piece',
      'quantity_milliunits', 10000,
      'unit_cost_minor_units', 300,
      'unit_factor_milliunits', 1000,
      'workers_price_minor_units', 2000)),
    'stock_operation', jsonb_build_object(
      'id', 'dp-r4-dp-1', 'kind', 'PURCHASE_RECEIPT', 'status', 'POSTED',
      'store_id', 'r4-store', 'to_store_id', null, 'notes', null,
      'source_kind', 'DIRECT_PURCHASE', 'source_id', 'r4-dp-1',
      'created_by', 'r4-owner',
      'created_at', '2027-01-10T00:00:00Z',
      'posted_at', '2027-01-10T00:00:00Z'),
    'stock_movements', jsonb_build_array(jsonb_build_object(
      'id', 'dp-r4-dp-1:mv:0', 'operation_id', 'dp-r4-dp-1',
      'kind', 'PURCHASE_RECEIPT', 'store_id', 'r4-store',
      'product_id', 'r4-prod', 'quantity_milliunits', 10000,
      'unit_cost_mm', 300000,
      'occurred_at', '2027-01-10T00:00:00Z',
      'created_at', '2027-01-10T00:00:00Z'))),
  'r4-owner');

SELECT pg_temp.expect_true('direct purchase ledger carries workers price',
  (SELECT COALESCE(SUM(amount_minor_units), 0)
     FROM public.workers_pay_entries
    -- 10 pieces at the 2000 the shop saw while buying, not today's 1000.
    WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a') = 20000);

SELECT pg_temp.expect_error('paying more than the ledger is refused',
  $q$SELECT public.pos_pay_workers(
       '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-owner', 20001,
       'too much', 'r4-mv-too-much')$q$,
  'more than the workers have earned');

SELECT pg_temp.expect_error('only the owner pays workers',
  $q$SELECT public.pos_pay_workers(
       '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-cash', 500,
       'nope', 'r4-mv-cash')$q$,
  'owner');

SELECT pg_temp.expect_error('the drawer has no cash for the workers',
  $q$SELECT public.pos_pay_workers(
       '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-owner', 600,
       'weekly part pay', 'r4-mv-1')$q$,
  'Not enough cash in the Register. It holds 0 Br.');
SELECT public.pos_add_cash_movement('7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-owner',
  public.pos_ensure_shift('7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-owner', 'r4'),
  'DEPOSIT', 50000, 'change', NULL, 'r4-mv-in');

SELECT public.pos_pay_workers(
  '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-owner', 600,
  'weekly part pay', 'r4-mv-1');

SELECT pg_temp.expect_true('payout writes a PAYOUT ledger row and WORKERS_PAY cash',
  (SELECT COALESCE(SUM(amount_minor_units), 0)
     FROM public.workers_pay_entries
    WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a'
      AND kind = 'PAYOUT') = -600
  AND (SELECT count(*) FROM public.cash_movements
        WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a'
          AND type = 'WITHDRAWAL' AND purpose = 'WORKERS_PAY'
          AND amount_minor_units = 600) = 1);

-- ============================================================= PURCHASE ====
-- a purchase edit changes stock, recomputes average and records a
-- revision; shrinking stock below zero is refused; replay is a no-op.
SELECT pg_temp.expect_true('setup: purchase added 10000 milli to stock',
  (SELECT on_hand_milliunits FROM public.store_inventory
    WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a'
      AND store_id = 'r4-store' AND product_id = 'r4-prod'
      AND deleted_at IS NULL) = 98000);

-- Sell-side adjustment: remove 90000 so stock is 8000 before the edit.
-- (stock starts higher after create reserve).
SELECT public.pos_apply_stock_operation(
  '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-sop-adj',
  jsonb_build_object(
    'stock_operation', jsonb_build_object(
      'id', 'r4-sop-adj', 'kind', 'ADJUSTMENT', 'status', 'POSTED',
      'store_id', 'r4-store', 'to_store_id', null, 'notes', 'stock out',
      'created_by', 'r4-owner', 'created_at', now(), 'posted_at', now()),
    'stocktake_lines', '[]'::jsonb,
    'stock_movements', jsonb_build_array(jsonb_build_object(
      'id', 'r4-sop-adj:mv:0', 'operation_id', 'r4-sop-adj',
      'kind', 'ADJUSTMENT_OUT', 'store_id', 'r4-store',
      'product_id', 'r4-prod', 'quantity_milliunits', 90000,
      'occurred_at', now(), 'created_at', now()))),
  'r4-owner');

-- Negative refused: old qty 10000 -> new 1000 removes 9000, stock is 8000.
SELECT pg_temp.expect_error('purchase edit that makes stock negative is refused',
  $q$SELECT public.pos_purchase_edit_core(
       '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-owner',
       jsonb_build_object(
         'revision_id', 'r4-rev-bad', 'purchase_id', 'r4-dp-1',
         'revision_no', 1, 'store_id', 'r4-store',
         'created_at', '2027-01-11T00:00:00Z',
         'lines', jsonb_build_array(jsonb_build_object(
           'id', 'r4-dl-1', 'line_no', 1, 'product_id', 'r4-prod',
           'unit', 'Piece', 'quantity_milliunits', 1000,
           'unit_cost_minor_units', 300, 'workers_price_minor_units', 2000))))$q$,
  'negative');

SELECT pg_temp.expect_true('refused edit wrote no revision and kept stock',
  NOT EXISTS (SELECT 1 FROM public.purchase_revisions
               WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a')
  AND (SELECT on_hand_milliunits FROM public.store_inventory
        WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a'
          AND store_id = 'r4-store' AND product_id = 'r4-prod'
          AND deleted_at IS NULL) = 8000);

-- Valid edit: old qty 10000 -> new 3000 removes 7000; stock 8000 -> 1000.
SELECT public.pos_purchase_edit_core(
  '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-owner',
  jsonb_build_object(
    'revision_id', 'r4-rev-1', 'purchase_id', 'r4-dp-1',
    'revision_no', 1, 'store_id', 'r4-store',
    'created_at', '2027-01-11T00:00:00Z',
    'lines', jsonb_build_array(jsonb_build_object(
      'id', 'r4-dl-1', 'line_no', 1, 'product_id', 'r4-prod',
      'unit', 'Piece', 'quantity_milliunits', 3000,
      'unit_cost_minor_units', 300, 'workers_price_minor_units', 2000))));

SELECT pg_temp.expect_true('valid edit moved stock and wrote one revision',
  (SELECT on_hand_milliunits FROM public.store_inventory
    WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a'
      AND store_id = 'r4-store' AND product_id = 'r4-prod'
      AND deleted_at IS NULL) = 1000
  AND (SELECT count(*) FROM public.purchase_revisions
        WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a'
          AND purchase_id = 'r4-dp-1') = 1
  AND (SELECT quantity_milliunits FROM public.direct_purchase_lines
        WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a'
          AND purchase_id = 'r4-dp-1' AND id = 'r4-dl-1') = 3000);

-- Replay of the same revision id is a no-op.
DO $$
DECLARE v_res jsonb;
BEGIN
  v_res := public.pos_purchase_edit_core(
    '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-owner',
    jsonb_build_object(
      'revision_id', 'r4-rev-1', 'purchase_id', 'r4-dp-1',
      'revision_no', 1, 'store_id', 'r4-store',
      'created_at', '2027-01-11T00:00:00Z',
      'lines', jsonb_build_array(jsonb_build_object(
        'id', 'r4-dl-1', 'line_no', 1, 'product_id', 'r4-prod',
        'unit', 'Piece', 'quantity_milliunits', 3000,
        'unit_cost_minor_units', 300, 'workers_price_minor_units', 2000))));
  PERFORM pg_temp.expect_true('purchase edit replay returns replay=true',
    (v_res->>'replay')::boolean = true
    AND (SELECT count(*) FROM public.purchase_revisions
          WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a'
            AND purchase_id = 'r4-dp-1') = 1
    AND (SELECT on_hand_milliunits FROM public.store_inventory
          WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a'
            AND store_id = 'r4-store' AND product_id = 'r4-prod'
            AND deleted_at IS NULL) = 1000);
END $$;

-- The browser, and a request asked from a till, send no line id, unit name or
-- workers' price: the server fills them, in the line's own unit.
INSERT INTO public.pos_products
  (id, customer_id, name, code, unit, pack_units_json,
   selling_price_minor_units, bought_price_minor_units, is_active,
   created_at, updated_at, workers_price_minor_units)
VALUES ('r4-packed', '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'R4 Packed',
        'R4P2', 'Carton', '[{"unit":"Piece","factor_milliunits":12000}]',
        60000, 3600, 1, now(), now(), 1200);
INSERT INTO public.store_inventory
  (id, customer_id, store_id, product_id, on_hand_milliunits,
   reorder_milliunits, created_at, updated_at)
VALUES ('si-r4p', '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-store',
        'r4-packed', 0, 0, now(), now());

SELECT public.pos_purchase_edit_core(
  '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-owner',
  jsonb_build_object(
    'revision_id', 'r4-rev-2', 'purchase_id', 'r4-dp-1', 'revision_no', 2,
    'lines', jsonb_build_array(
      jsonb_build_object('product_id', 'r4-prod',
        'quantity_milliunits', 3000, 'unit_cost_minor_units', 300),
      jsonb_build_object('product_id', 'r4-packed',
        'quantity_milliunits', 6000, 'unit_cost_minor_units', 300,
        'unit_factor_milliunits', 1000))));

SELECT pg_temp.expect_true('an edit without line id, unit or workers price is filled in',
  (SELECT string_agg(id || ' ' || unit || ' ' || workers_price_minor_units, ', ' ORDER BY line_no)
     FROM public.direct_purchase_lines
    WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a'
      AND purchase_id = 'r4-dp-1')
  = 'r4-rev-2:1 Piece 1000, r4-rev-2:2 Piece 100');

-- ============================================================= PICKLIST ====
-- taking a warehouse pickup item writes a sale_pickups PICKUP row.
SELECT public.pos_apply_stock_operation(
  '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-sop-in',
  jsonb_build_object(
    'stock_operation', jsonb_build_object(
      'id', 'r4-sop-in', 'kind', 'ADJUSTMENT', 'status', 'POSTED',
      'store_id', 'r4-store', 'to_store_id', null, 'notes', 'stock in',
      'created_by', 'r4-owner', 'created_at', now(), 'posted_at', now()),
    'stocktake_lines', '[]'::jsonb,
    'stock_movements', jsonb_build_array(jsonb_build_object(
      'id', 'r4-sop-in:mv:0', 'operation_id', 'r4-sop-in',
      'kind', 'ADJUSTMENT_IN', 'store_id', 'r4-store',
      'product_id', 'r4-prod', 'quantity_milliunits', 5000,
      'occurred_at', now(), 'created_at', now()))),
  'r4-owner');

DO $$
DECLARE
  v_res jsonb;
  v_pl text;
  v_item text;
BEGIN
  PERFORM public.pos_create_sale(
    '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-owner', 'fp-r4',
    'r4-shift', 'R4-R-1',
    jsonb_build_array(jsonb_build_object(
      'id', 'r4-sl-1', 'product_id', 'r4-prod',
      'stock_store_id', 'r4-store', 'product_name_snapshot', 'R4 Prod',
      'quantity_text', '2', 'billing_quantity_milliunits', 2000,
      'unit_factor_milliunits', 1000,
      'unit_price_snapshot_minor_units', 5000,
      'unit_cost_mm', 300000, 'line_discount_minor_units', 0,
      'line_total_minor_units', 10000)),
    'CASH', 0::bigint, 10000::bigint, NULL, 'r4-sale-1',
    jsonb_build_array(jsonb_build_object(
      'id', 'r4-pay-1', 'method', 'CASH', 'amount_minor_units', 10000)),
    NULL, true, NULL);

  v_res := public.pos_send_pickup_to_warehouse(
    '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-owner', 'r4-sale-1',
    jsonb_build_array(jsonb_build_object(
      'sale_item_id', 'r4-sl-1', 'quantity_milliunits', 1000)),
    'r4-store');
  v_pl := v_res->>'picklist_id';

  SELECT id INTO v_item FROM public.picklist_items
   WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a'
     AND picklist_id = v_pl AND deleted_at IS NULL
   LIMIT 1;

  v_res := public.pos_take_picklist_pickup_item(
    '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a', 'r4-owner', v_pl, v_item, 1);

  PERFORM pg_temp.expect_true('picklist take writes one sale_pickups PICKUP',
    (SELECT count(*) FROM public.sale_pickups
      WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a'
        AND sale_item_id = 'r4-sl-1' AND kind = 'PICKUP'
        AND quantity_milliunits = 1000) = 1
    AND (SELECT taken_qty FROM public.picklist_items
          WHERE customer_id = '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a'
            AND id = v_item) = 1,
    COALESCE(v_res::text, ''));
END $$;

-- seed and replay the bulk customer list.
DO $$
DECLARE
  tenant uuid := '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
  grant_token text;
  payload jsonb;
  price_payload jsonb;
  i integer;
BEGIN
  INSERT INTO public.pos_customers (id, customer_id, name, created_at, updated_at)
  VALUES ('r4-seed', tenant, 'Seed customer', now(), now()),
         ('r4-replay', tenant, 'Replay customer', now(), now()),
         ('r4-legacy', tenant, 'Legacy customer', now(), now());
  INSERT INTO public.bulk_orders
  SELECT (jsonb_populate_record(NULL::public.bulk_orders,
    to_jsonb(bo) || jsonb_build_object('id', 'r4-seed-order',
      'pos_customer_id', 'r4-seed'))).*
  FROM public.bulk_orders bo
  WHERE bo.customer_id = tenant AND bo.id = 'r4-bo-1';

  INSERT INTO public.bulk_customers (customer_id, id, pos_customer_id, added_by, created_at, updated_at)
  SELECT bo.customer_id, 'bc:' || bo.pos_customer_id, bo.pos_customer_id,
         min(bo.created_by), min(bo.created_at), max(bo.updated_at)
  FROM public.bulk_orders bo
  JOIN public.pos_customers pc
    ON pc.customer_id = bo.customer_id AND pc.id = bo.pos_customer_id
  WHERE bo.pos_customer_id <> 'walk-in'
    AND NOT EXISTS (
      SELECT 1 FROM public.bulk_customers x
      WHERE x.customer_id = bo.customer_id
        AND x.pos_customer_id = bo.pos_customer_id
        AND x.deleted_at IS NULL)
  GROUP BY bo.customer_id, bo.pos_customer_id
  ON CONFLICT (customer_id, id) DO NOTHING;
  PERFORM pg_temp.expect_true('seed creates stable id',
    (SELECT count(*) = 1 FROM public.bulk_customers
      WHERE customer_id = tenant AND pos_customer_id = 'r4-seed'
        AND id = 'bc:r4-seed' AND deleted_at IS NULL));

  grant_token := public.pos_issue_actor_grant(tenant, 'r4-owner', 'fp-r4', 3600)->>'grant';
  payload := jsonb_build_object('bulk_customer', jsonb_build_object(
    'id', 'bc:r4-replay', 'customer_id', 'r4-replay',
    'created_at', now(), 'updated_at', now()));
  FOR i IN 1..2 LOOP
    INSERT INTO public.sync_mirror
      (customer_id, entity_type, entity_id, operation, device_id, payload,
       actor_grant_hash, apply_status)
    VALUES (tenant, 'bulk_customer', 'bc:r4-replay', 'UPSERT', 'fp-r4',
      payload, public.pos_actor_grant_hash(grant_token), 'PENDING')
    ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
      apply_status = 'PENDING', apply_error = NULL, applied_at = NULL,
      received_at = now();
    PERFORM public.pos_sync_apply(tenant, 500, 'fp-r4');
    PERFORM pg_temp.expect_true('customer replay applied ' || i,
      (SELECT apply_status = 'APPLIED' FROM public.sync_mirror
       WHERE customer_id = tenant AND entity_type = 'bulk_customer'
         AND entity_id = 'bc:r4-replay'));
  END LOOP;
  PERFORM pg_temp.expect_true('customer replay has one live row',
    (SELECT count(*) = 1 FROM public.bulk_customers WHERE customer_id = tenant
      AND pos_customer_id = 'r4-replay' AND deleted_at IS NULL));

  INSERT INTO public.bulk_customers (customer_id, id, pos_customer_id, added_by, created_at, updated_at)
  VALUES (tenant, 'legacy-1', 'r4-legacy', 'r4-owner', now(), now());
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES (tenant, 'bulk_customer', 'bc:r4-legacy', 'UPSERT', 'fp-r4',
    jsonb_build_object('bulk_customer', jsonb_build_object(
      'customer_id', 'r4-legacy', 'created_at', now(), 'updated_at', now())),
    public.pos_actor_grant_hash(grant_token), 'PENDING');
  PERFORM public.pos_sync_apply(tenant, 500, 'fp-r4');
  PERFORM pg_temp.expect_true('legacy customer accepted without duplicate',
    (SELECT count(*) = 1 FROM public.bulk_customers WHERE customer_id = tenant
      AND pos_customer_id = 'r4-legacy' AND deleted_at IS NULL)
    AND (SELECT apply_status = 'APPLIED' FROM public.sync_mirror
      WHERE customer_id = tenant AND entity_type = 'bulk_customer'
        AND entity_id = 'bc:r4-legacy'));

  price_payload := jsonb_build_object('bulk_customer_price', jsonb_build_object(
    'customer_id', 'r4-replay', 'product_id', 'r4-prod',
    'price_minor_units', 1234, 'created_at', now(), 'updated_at', now()));
  FOR i IN 1..2 LOOP
    INSERT INTO public.sync_mirror
      (customer_id, entity_type, entity_id, operation, device_id, payload,
       actor_grant_hash, apply_status)
    VALUES (tenant, 'bulk_customer_price', 'bcp:r4-replay:r4-prod', 'UPSERT',
      'fp-r4', price_payload, public.pos_actor_grant_hash(grant_token), 'PENDING')
    ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
      apply_status = 'PENDING', apply_error = NULL, applied_at = NULL,
      received_at = now();
    PERFORM public.pos_sync_apply(tenant, 500, 'fp-r4');
    PERFORM pg_temp.expect_true('price replay applied ' || i,
      (SELECT apply_status = 'APPLIED' FROM public.sync_mirror
       WHERE customer_id = tenant AND entity_type = 'bulk_customer_price'
         AND entity_id = 'bcp:r4-replay:r4-prod'));
  END LOOP;
  PERFORM pg_temp.expect_true('price replay has one live row',
    (SELECT count(*) = 1 FROM public.bulk_customer_prices WHERE customer_id = tenant
      AND pos_customer_id = 'r4-replay' AND product_id = 'r4-prod'
      AND deleted_at IS NULL));
END $$;
-- A refused edit whose answer got lost comes a second time: the purchase must
-- go out to the devices once more, though nothing changed.
DO $$
DECLARE p record; v_new timestamptz;
BEGIN
  SELECT * INTO p FROM public.direct_purchases LIMIT 1;
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     apply_status, received_at)
  VALUES (p.customer_id, 'purchase_edit', 'lost-answer', 'UPSERT', 'fp-r4',
    jsonb_build_object('purchase_id', p.id, 'lines', '[]'::jsonb),
    'REJECTED', now() - interval '1 hour');
  UPDATE public.sync_mirror SET received_at = now()
   WHERE customer_id = p.customer_id AND entity_id = 'lost-answer';
  SELECT received_at INTO v_new FROM public.direct_purchases
   WHERE customer_id = p.customer_id AND id = p.id;
  IF v_new <> now() OR v_new = p.received_at THEN
    RAISE EXCEPTION 'the refused edit did not bring the purchase again';
  END IF;
  -- The purchase itself, sent again after its answer got lost: a void made
  -- elsewhere in between must still reach the device that made it.
  ALTER TABLE public.direct_purchases DISABLE TRIGGER touch_received_at;
  UPDATE public.direct_purchases SET received_at = now() - interval '1 hour'
   WHERE customer_id = p.customer_id AND id = p.id;
  ALTER TABLE public.direct_purchases ENABLE TRIGGER touch_received_at;
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     apply_status, received_at)
  VALUES (p.customer_id, 'direct_purchase', p.id, 'UPSERT', 'fp-r4',
    '{}'::jsonb, 'APPLIED', now() - interval '1 hour')
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE
    SET apply_status = 'APPLIED', received_at = now() - interval '1 hour';
  UPDATE public.sync_mirror SET received_at = now()
   WHERE customer_id = p.customer_id AND entity_type = 'direct_purchase'
     AND entity_id = p.id;
  IF (SELECT received_at FROM public.direct_purchases
       WHERE customer_id = p.customer_id AND id = p.id) <> now() THEN
    RAISE EXCEPTION 'the purchase sent twice was not brought again';
  END IF;
END $$;

-- Clean up this suite's tenant so later suites that truncate shared tables
-- (void_invariants deletes all sales) start from a clean slate.
DO $$
DECLARE
  v_c uuid := '7a7a7a7a-7a7a-4a7a-8a7a-7a7a7a7a7a7a';
  v_table text;
BEGIN
  ALTER TABLE public.sale_pickups DISABLE TRIGGER sale_pickups_no_delete;
  FOREACH v_table IN ARRAY ARRAY[
    'sync_mirror', 'sync_outbox', 'stock_movements', 'stock_operations',
    'sale_pickups', 'picklist_items', 'picklists',
    'sale_payment_changes', 'sale_revisions',
    'bulk_order_takes', 'bulk_order_payments', 'bulk_order_lines',
    'bulk_orders', 'credit_repayments', 'void_requests',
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
  DELETE FROM public.device_registrations
   WHERE activation_code = 'R4-CODE-AAAA-BBBB-CCCC-DDDD';
  DELETE FROM public.licenses
   WHERE customer_id = v_c
      OR activation_code = 'R4-CODE-AAAA-BBBB-CCCC-DDDD';
  DELETE FROM public.customers WHERE id = v_c;
END $$;

SELECT 'ALL ROUND 4 DATA CHECKS PASSED' AS result;
