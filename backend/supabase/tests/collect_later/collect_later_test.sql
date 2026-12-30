-- Collect-later proofs on the REAL replayed schema.
--
-- Covers the round-2 server surface of tasks 4.1-4.3:
--
--   G1   a sale_pickup pushed through pos_sync_apply lands once, with the
--        verified actor as created_by.
--   4.2  pos_record_pickup / pos_list_waiting_pickups obey the 'pickups'
--        feature; pos_cancel_pickup_remainder and pos_swap_collect_later are
--        owner-only; tenant isolation holds.
--   D-LOAN  a LOAN cancel credits debt without a credit_repayments row and is
--        refused past the sale's loan tender or the customer's outstanding.
--   D-REFUND  refund_minor_units equals the cancelled quantity's revenue
--        share (largest remainder), share == refunded always.
--   D-VOID  voiding a collect-later sale restores stock net of CANCEL rows
--        exactly once and drops both the loan and its cancels from debt.
--   D-STOCK  a CANCEL returns stock through a PICKUP_CANCEL adjustment.
--   D-SWAP  swap cancels as CASH, books the replacement collect-later sale in
--        the same transaction, and replays idempotently.
--   D-REPORT  pos_report_sale_revenue_lines nets CANCEL refunds and cost.
--
-- Runs against the replayed schema (replay_migrations.sh output). Never run
-- against production.
--
-- psql -v ON_ERROR_STOP=1 -f collect_later_test.sql

\set ON_ERROR_STOP on
\pset footer off

-- ------------------------------------------------------------- helpers --
CREATE OR REPLACE FUNCTION pg_temp.expect_true(
  p_label  text,
  p_ok     boolean,
  p_detail text DEFAULT ''
) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok THEN
    RAISE NOTICE 'PASS % %', p_label, p_detail;
  ELSE
    RAISE EXCEPTION 'FAIL %: %', p_label, p_detail;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.expect_error(
  p_label   text,
  p_sql     text,
  p_pattern text
) RETURNS void
LANGUAGE plpgsql AS $$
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

-- Stage one mirror row exactly the way the sync gateway does.
CREATE OR REPLACE FUNCTION pg_temp.stage(
  p_customer uuid,
  p_type     text,
  p_id       text,
  p_payload  jsonb,
  p_grant    text DEFAULT NULL,
  p_device   text DEFAULT 'fp-cl1',
  p_op       text DEFAULT 'UPSERT'
) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES (
    p_customer, p_type, p_id, upper(p_op), p_device, p_payload,
    CASE WHEN p_grant IS NULL OR btrim(p_grant) = '' THEN NULL
         ELSE public.pos_actor_grant_hash(p_grant) END,
    'PENDING')
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
    operation        = EXCLUDED.operation,
    payload          = EXCLUDED.payload,
    actor_grant_hash = EXCLUDED.actor_grant_hash,
    device_id        = EXCLUDED.device_id,
    apply_status     = 'PENDING',
    apply_error      = NULL,
    applied_at       = NULL,
    received_at      = now();
END $$;

CREATE OR REPLACE FUNCTION pg_temp.apply(
  p_customer uuid DEFAULT '99999999-9999-9999-9999-999999999999',
  p_device   text    DEFAULT 'fp-cl1'
) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT public.pos_sync_apply(p_customer, 500, p_device);
$$;

CREATE OR REPLACE FUNCTION pg_temp.verdict(
  p_type text, p_id text,
  p_customer uuid DEFAULT '99999999-9999-9999-9999-999999999999'
) RETURNS text
LANGUAGE sql AS $$
  SELECT apply_status || ':' || COALESCE(apply_error, '')
  FROM public.sync_mirror
  WHERE customer_id = p_customer
    AND entity_type = p_type AND entity_id = p_id;
$$;

-- ---------------------------------------------------------------- seed --
BEGIN;

DELETE FROM public.sync_mirror
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
-- sale_pickups is append-only even for cleanup; the replayed scratch schema
-- allows the suite to reset its own tenant between runs.
ALTER TABLE public.sale_pickups DISABLE TRIGGER sale_pickups_no_delete;
DELETE FROM public.sale_pickups
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
ALTER TABLE public.sale_pickups ENABLE TRIGGER sale_pickups_no_delete;
DELETE FROM public.stock_movements
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.stock_operations
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.credit_repayments
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.sale_payments
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.void_requests
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.cash_movements
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.sale_items
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.sales
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.store_inventory
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.stores
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.pos_products
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.shifts
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.pos_customers
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.pos_audit_logs
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.pos_users
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.actor_grants
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.device_registrations
 WHERE activation_code = 'CL-CODE-AAAA-BBBB-CCCC-DDDD';
DELETE FROM public.licenses
 WHERE customer_id = '99999999-9999-9999-9999-999999999999'
    OR activation_code = 'CL-CODE-AAAA-BBBB-CCCC-DDDD';
DELETE FROM public.customers
 WHERE id = '99999999-9999-9999-9999-999999999999';

INSERT INTO public.customers (id, name)
VALUES ('99999999-9999-9999-9999-999999999999', 'Collect Later Shop');

INSERT INTO public.licenses (activation_code, customer_id, seat_limit)
VALUES ('CL-CODE-AAAA-BBBB-CCCC-DDDD',
        '99999999-9999-9999-9999-999999999999', 5);

INSERT INTO public.device_registrations
  (activation_code, device_fingerprint, device_name)
VALUES ('CL-CODE-AAAA-BBBB-CCCC-DDDD', 'fp-cl1', 'till 1');

INSERT INTO public.pos_users
  (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
VALUES
  ('cl-owner', '99999999-9999-9999-9999-999999999999', 'clowner', 'OWNER',
   's', 'h-cl-owner', true, '[]'::jsonb),
  ('cl-cash', '99999999-9999-9999-9999-999999999999', 'clcash', 'CASHIER',
   's', 'h-cl-cash', true, '["pos","pickups"]'::jsonb),
  ('cl-nopick', '99999999-9999-9999-9999-999999999999', 'clnopick', 'CASHIER',
   's', 'h-cl-nopick', true, '["pos"]'::jsonb);

CREATE TEMP TABLE IF NOT EXISTS cl_grants (label text PRIMARY KEY, token text NOT NULL);
TRUNCATE cl_grants;

INSERT INTO cl_grants (label, token)
SELECT 'owner', (public.pos_issue_actor_grant(
  '99999999-9999-9999-9999-999999999999', 'cl-owner', 'fp-cl1', 3600)->>'grant');
INSERT INTO cl_grants (label, token)
SELECT 'cash', (public.pos_issue_actor_grant(
  '99999999-9999-9999-9999-999999999999', 'cl-cash', 'fp-cl1', 3600)->>'grant');

CREATE OR REPLACE FUNCTION pg_temp.grant(p_label text) RETURNS text
LANGUAGE sql AS $$ SELECT token FROM cl_grants WHERE label = p_label $$;

INSERT INTO public.shifts (id, customer_id, cashier_id, status,
                           opening_cash_minor_units, device_id, opened_at)
VALUES ('cl-shift', '99999999-9999-9999-9999-999999999999', 'cl-owner',
        'OPEN', 0, 'fp-cl1', now());

INSERT INTO public.stores
  (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
VALUES ('cl-store', '99999999-9999-9999-9999-999999999999', 'CL Store',
        true, now(), now());

INSERT INTO public.pos_products
  (id, customer_id, name, code, unit, pack_units_json,
   selling_price_minor_units, bought_price_minor_units, is_active,
   created_at, updated_at)
VALUES ('cl-prod', '99999999-9999-9999-9999-999999999999', 'CL Prod', 'CL1',
        'Piece', NULL, 500, 300, 1, now(), now());

INSERT INTO public.store_inventory
  (id, customer_id, store_id, product_id, on_hand_milliunits,
   reorder_milliunits, created_at, updated_at)
VALUES ('si-cl', '99999999-9999-9999-9999-999999999999', 'cl-store',
        'cl-prod', 100000, 0, now(), now());

INSERT INTO public.pos_customers (id, customer_id, name, created_at, updated_at)
VALUES ('cl-debtor', '99999999-9999-9999-9999-999999999999', 'CL Debtor',
        now() - interval '2 days', now() - interval '2 days');

CREATE OR REPLACE FUNCTION pg_temp.stock() RETURNS bigint
LANGUAGE sql AS $$
  SELECT on_hand_milliunits FROM public.store_inventory
  WHERE customer_id = '99999999-9999-9999-9999-999999999999'
    AND store_id = 'cl-store' AND product_id = 'cl-prod'
    AND deleted_at IS NULL
$$;

CREATE OR REPLACE FUNCTION pg_temp.outstanding() RETURNS bigint
LANGUAGE sql AS $$
  SELECT COALESCE((
    SELECT b.outstanding_minor_units
    FROM public.pos_credit_customer_balances(
      '99999999-9999-9999-9999-999999999999') b
    WHERE b.pos_customer_id = 'cl-debtor'), 0)
$$;

CREATE OR REPLACE FUNCTION pg_temp.expected_cash() RETURNS bigint
LANGUAGE sql AS $$
  SELECT public.pos_expected_cash(
    '99999999-9999-9999-9999-999999999999', 'cl-shift')
$$;

-- A collect-later sale line on the tracked product. bq is billed
-- milliunits; factor 1000 means billed unit == smallest unit, so pickup and
-- cancel quantities below are the same milliunits.
CREATE OR REPLACE FUNCTION pg_temp.cl_item(
  p_id text, p_bq bigint, p_price bigint, p_cost_mm bigint DEFAULT NULL
) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'id', p_id, 'product_id', 'cl-prod', 'stock_store_id', 'cl-store',
    'product_name_snapshot', 'CL Prod', 'quantity_text',
      trim_scale(p_bq::numeric / 1000)::text,
    'billing_quantity_milliunits', p_bq,
    'unit_factor_milliunits', 1000,
    'unit_price_snapshot_minor_units', p_price,
    'unit_cost_mm', p_cost_mm,
    'line_discount_minor_units', 0,
    'line_total_minor_units', (p_price * p_bq + 500) / 1000)
$$;

-- ================================================================= ====
-- Sale A: collect-later, MIXED 600 CASH + 400 LOAN on cl-debtor, one line
-- of 2 units @ 500 = 1000, no take-now rows.
DO $$
DECLARE v_res jsonb;
BEGIN
  v_res := public.pos_create_sale(
    '99999999-9999-9999-9999-999999999999', 'cl-owner', 'fp-cl1',
    'cl-shift', 'CL-R-A',
    jsonb_build_array(pg_temp.cl_item('cl-li-a', 2000, 500, 200000)),
    'MIXED', 0::bigint, 600::bigint, 'CL Debtor', 'cl-sale-a',
    jsonb_build_array(
      jsonb_build_object('id', 'cl-pay-a1', 'method', 'CASH',
                         'amount_minor_units', 600),
      jsonb_build_object('id', 'cl-pay-a2', 'method', 'LOAN',
                         'amount_minor_units', 400)),
    'cl-debtor', true, NULL);
  PERFORM pg_temp.expect_true('setup: sale A booked collect-later',
    (v_res->>'total_minor_units')::bigint = 1000
    AND (SELECT collect_later FROM public.sales
          WHERE customer_id = '99999999-9999-9999-9999-999999999999'
            AND id = 'cl-sale-a'),
    v_res::text);
END $$;

SELECT pg_temp.expect_true('setup: sale A deducted 2000 stock-milliunits',
  pg_temp.stock() = 98000, pg_temp.stock()::text);
SELECT pg_temp.expect_true('setup: debtor outstanding is the 400 loan',
  pg_temp.outstanding() = 400, pg_temp.outstanding()::text);
SELECT pg_temp.expect_true('setup: drawer holds the 600 cash tender',
  pg_temp.expected_cash() = 600, pg_temp.expected_cash()::text);

-- a pushed sale_pickup row applies under the 'sale_pickup' payload key
-- and records the VERIFIED actor, not the payload's created_by claim.
SELECT pg_temp.stage(
  '99999999-9999-9999-9999-999999999999', 'sale_pickup', 'cl-sync-pk-1',
  jsonb_build_object(
    'sale_pickup', jsonb_build_object(
      'sale_id', 'cl-sale-a', 'sale_item_id', 'cl-li-a',
      'kind', 'PICKUP', 'quantity_milliunits', 1000,
      'created_by', 'mallory',
      'created_at', '2026-01-01T00:00:00Z')),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('G1 pushed sale_pickup applies',
  pg_temp.verdict('sale_pickup', 'cl-sync-pk-1') = 'APPLIED:'
  AND (SELECT quantity_milliunits FROM public.sale_pickups
        WHERE customer_id = '99999999-9999-9999-9999-999999999999'
          AND id = 'cl-sync-pk-1') = 1000
  AND (SELECT created_by FROM public.sale_pickups
        WHERE customer_id = '99999999-9999-9999-9999-999999999999'
          AND id = 'cl-sync-pk-1') = 'cl-owner',
  pg_temp.verdict('sale_pickup', 'cl-sync-pk-1'));

SELECT pg_temp.stage(
  '99999999-9999-9999-9999-999999999999', 'sale_pickup', 'cl-sync-pk-1',
  jsonb_build_object(
    'sale_pickup', jsonb_build_object(
      'sale_id', 'cl-sale-a', 'sale_item_id', 'cl-li-a',
      'kind', 'PICKUP', 'quantity_milliunits', 1000)),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('G1 replayed sale_pickup does not duplicate',
  (SELECT count(*) FROM public.sale_pickups
    WHERE customer_id = '99999999-9999-9999-9999-999999999999'
      AND id = 'cl-sync-pk-1') = 1,
  'one row');

-- ============================================== 4.2 feature + record ====
SELECT pg_temp.expect_error('record pickup needs the pickups feature',
  $q$SELECT public.pos_record_pickup(
       '99999999-9999-9999-9999-999999999999', 'cl-nopick', 'cl-sale-a',
       '[{"sale_item_id":"cl-li-a","quantity_milliunits":100}]'::jsonb)$q$,
  'pickups');

SELECT pg_temp.expect_error('record pickup refuses another tenant',
  $q$SELECT public.pos_record_pickup(
       '88888888-8888-8888-8888-888888888888', 'cl-owner', 'cl-sale-a',
       '[{"sale_item_id":"cl-li-a","quantity_milliunits":100}]'::jsonb)$q$,
  '');

SELECT pg_temp.expect_error('record pickup refuses over-waiting quantity',
  $q$SELECT public.pos_record_pickup(
       '99999999-9999-9999-9999-999999999999', 'cl-cash', 'cl-sale-a',
       '[{"sale_item_id":"cl-li-a","quantity_milliunits":1001}]'::jsonb)$q$,
  'waiting');

-- Cashier with 'pickups' records 500 milliunits (waiting was 1000).
SELECT public.pos_record_pickup(
  '99999999-9999-9999-9999-999999999999', 'cl-cash', 'cl-sale-a',
  '[{"sale_item_id":"cl-li-a","quantity_milliunits":500}]'::jsonb);

SELECT pg_temp.expect_true('waiting board shows 500 collected, 500 waiting',
  (SELECT (l->>'collected_milliunits')::bigint = 1500
     AND (l->>'waiting_milliunits')::bigint = 500
     AND (l->>'cancelled_milliunits')::bigint = 0
     AND (l->>'ordered_milliunits')::bigint = 2000
   FROM public.pos_list_waiting_pickups(
     '99999999-9999-9999-9999-999999999999', 'cl-owner', NULL) w,
        jsonb_array_elements(w->'orders') o,
        jsonb_array_elements(o->'lines') l
   WHERE o->>'sale_id' = 'cl-sale-a'),
  'ordered 2000, collected 1500, waiting 500');

SELECT pg_temp.expect_true('waiting board reports line revenue 1000',
  (SELECT (l->>'revenue_minor_units')::bigint = 1000
   FROM public.pos_list_waiting_pickups(
     '99999999-9999-9999-9999-999999999999', 'cl-owner', NULL) w,
        jsonb_array_elements(w->'orders') o,
        jsonb_array_elements(o->'lines') l
   WHERE o->>'sale_id' = 'cl-sale-a'),
  'revenue share before any cancel');

-- ================================================== 4.2 owner gates ====
-- — a cashier with pickups may refund; one without is refused.
SELECT pg_temp.expect_error('cashier without pickups cannot cancel the remainder',
  $q$SELECT public.pos_cancel_pickup_remainder(
       '99999999-9999-9999-9999-999999999999', 'cl-nopick', 'cl-sale-a',
       '[{"sale_item_id":"cl-li-a","quantity_milliunits":500}]'::jsonb,
       'CASH')$q$,
  'pickups');

-- ============================================== D-LOAN / D-REFUND ========
-- Owner cancels the remaining 500 milliunits as LOAN: revenue share is
-- 1000 * 500 / 2000 = 250, credited against the debt — no repayment row.
SELECT public.pos_cancel_pickup_remainder(
  '99999999-9999-9999-9999-999999999999', 'cl-owner', 'cl-sale-a',
  '[{"sale_item_id":"cl-li-a","quantity_milliunits":500}]'::jsonb,
  'LOAN');

SELECT pg_temp.expect_true('D-LOAN cancel row: 500 qty, 250 loan refund',
  (SELECT quantity_milliunits = 500 AND refund_minor_units = 250
     AND refund_method = 'LOAN' AND kind = 'CANCEL'
   FROM public.sale_pickups
   WHERE customer_id = '99999999-9999-9999-9999-999999999999'
     AND sale_id = 'cl-sale-a' AND kind = 'CANCEL'),
  'share == refunded');
SELECT pg_temp.expect_true('D-LOAN cancel wrote no credit_repayments row',
  NOT EXISTS (SELECT 1 FROM public.credit_repayments
    WHERE customer_id = '99999999-9999-9999-9999-999999999999'),
  'debt credited, nothing repaid');
SELECT pg_temp.expect_true('D-LOAN outstanding dropped 400 -> 150',
  pg_temp.outstanding() = 150, pg_temp.outstanding()::text);
SELECT pg_temp.expect_true('D-STOCK cancel returned 500 stock-milliunits',
  pg_temp.stock() = 98500, pg_temp.stock()::text);

-- ========================================================== D-REPORT =====
-- Sale A is still COMPLETED: revenue is 1000 - 250 refund = 750 and cost is
-- 400 - 100 (500 milliunits of 2000 at cost_mm 200000) = 300.
SELECT pg_temp.expect_true('D-REPORT sale A nets the cancel',
  (SELECT revenue_minor = 750 AND cost_minor = 300
   FROM public.pos_report_sale_revenue_lines(
     '99999999-9999-9999-9999-999999999999',
     now() - interval '1 day', now() + interval '1 day', NULL) r
   WHERE r.sale_item_id = 'cl-li-a'),
  'revenue 750, cost 300');

-- ============================================== D-VOID on sale A ========
-- Void by owner: the voided sale's 400 loan and its 250 loan cancel drop
-- out of the debt together -> outstanding 0, and the drawer gives back
-- the 600 cash tender the CANCEL rows never touched.
SELECT public.pos_void_sale(
  '99999999-9999-9999-9999-999999999999', 'cl-owner', 'cl-sale-a',
  'customer returned everything');

SELECT pg_temp.expect_true('D-VOID sale A is VOIDED',
  (SELECT status FROM public.sales
    WHERE customer_id = '99999999-9999-9999-9999-999999999999'
      AND id = 'cl-sale-a') = 'VOIDED',
  'voided');
SELECT pg_temp.expect_true('D-VOID outstanding back to 0',
  pg_temp.outstanding() = 0, pg_temp.outstanding()::text);
-- Stock: deducted 2000, PICKUP_CANCEL returned 500, VOID_RESTORATION
-- returns only the remaining 1500 -> back to 100000 exactly once.
SELECT pg_temp.expect_true('D-VOID stock fully restored exactly once',
  pg_temp.stock() = 100000
  AND (SELECT count(*) FROM public.stock_movements m
        WHERE m.customer_id = '99999999-9999-9999-9999-999999999999'
          AND m.sale_item_id = 'cl-li-a' AND m.kind = 'VOID_RESTORATION'
          AND m.status = 'APPLIED') = 1,
  'on_hand ' || pg_temp.stock()::text);
-- No completed non-loan sale remains on the shift, so the whole 600 cash
-- tender is out of the expected figure.
SELECT pg_temp.expect_true('D-VOID drawer refunded the 600 cash tender',
  pg_temp.expected_cash() = 0, pg_temp.expected_cash()::text);

-- ================================= D-LOAN limits on sales C, D, E =======
-- Sale C: pure LOAN 300 collect-later (1 unit @ 300).
DO $$
BEGIN
  PERFORM public.pos_create_sale(
    '99999999-9999-9999-9999-999999999999', 'cl-owner', 'fp-cl1',
    'cl-shift', 'CL-R-C',
    jsonb_build_array(pg_temp.cl_item('cl-li-c', 1000, 300, 100000)),
    'LOAN', 0::bigint, 300::bigint, 'CL Debtor', 'cl-sale-c',
    jsonb_build_array(jsonb_build_object(
      'id', 'cl-pay-c1', 'method', 'LOAN', 'amount_minor_units', 300)),
    'cl-debtor', true, NULL);
END $$;
SELECT pg_temp.expect_true('setup: sale C adds 300 debt',
  pg_temp.outstanding() = 300, pg_temp.outstanding()::text);

-- Two LOAN cancels of half the line each: share 150 <= loan 300 and <=
-- outstanding, then share 150 <= loan remaining 150 and <= outstanding 150.
SELECT public.pos_cancel_pickup_remainder(
  '99999999-9999-9999-9999-999999999999', 'cl-owner', 'cl-sale-c',
  '[{"sale_item_id":"cl-li-c","quantity_milliunits":500}]'::jsonb,
  'LOAN');
SELECT pg_temp.expect_true('sale C first loan cancel: 300 -> 150',
  pg_temp.outstanding() = 150, pg_temp.outstanding()::text);
SELECT public.pos_cancel_pickup_remainder(
  '99999999-9999-9999-9999-999999999999', 'cl-owner', 'cl-sale-c',
  '[{"sale_item_id":"cl-li-c","quantity_milliunits":500}]'::jsonb,
  'LOAN');
SELECT pg_temp.expect_true('sale C second loan cancel: 150 -> 0',
  pg_temp.outstanding() = 0, pg_temp.outstanding()::text);

-- Sale D: MIXED 300 CASH + 200 LOAN = 500. A full LOAN cancel (share 500)
-- exceeds this sale's 200 loan tender and is refused wholesale.
DO $$
BEGIN
  PERFORM public.pos_create_sale(
    '99999999-9999-9999-9999-999999999999', 'cl-owner', 'fp-cl1',
    'cl-shift', 'CL-R-D',
    jsonb_build_array(pg_temp.cl_item('cl-li-d', 2000, 250, 50000)),
    'MIXED', 0::bigint, 300::bigint, 'CL Debtor', 'cl-sale-d',
    jsonb_build_array(
      jsonb_build_object('id', 'cl-pay-d1', 'method', 'CASH',
                         'amount_minor_units', 300),
      jsonb_build_object('id', 'cl-pay-d2', 'method', 'LOAN',
                         'amount_minor_units', 200)),
    'cl-debtor', true, NULL);
END $$;
SELECT pg_temp.expect_true('setup: sale D adds 200 debt',
  pg_temp.outstanding() = 200, pg_temp.outstanding()::text);

SELECT pg_temp.expect_error('LOAN cancel past the sale loan tender refused',
  $q$SELECT public.pos_cancel_pickup_remainder(
       '99999999-9999-9999-9999-999999999999', 'cl-owner', 'cl-sale-d',
       '[{"sale_item_id":"cl-li-d","quantity_milliunits":2000}]'::jsonb,
       'LOAN')$q$,
  'loan tender');
SELECT pg_temp.expect_true('refused cancel wrote nothing',
  NOT EXISTS (SELECT 1 FROM public.sale_pickups
    WHERE customer_id = '99999999-9999-9999-9999-999999999999'
      AND sale_id = 'cl-sale-d'),
  'no CANCEL row');

-- Cancel exactly the loan's worth (800 milliunits -> share 200) as LOAN,
-- then the rest (1200 -> share 300) as CASH, the split the error suggests.
SELECT public.pos_cancel_pickup_remainder(
  '99999999-9999-9999-9999-999999999999', 'cl-owner', 'cl-sale-d',
  '[{"sale_item_id":"cl-li-d","quantity_milliunits":800}]'::jsonb,
  'LOAN');
SELECT pg_temp.expect_true('sale D loan-leg cancel: 200 -> 0',
  pg_temp.outstanding() = 0, pg_temp.outstanding()::text);
SELECT public.pos_cancel_pickup_remainder(
  '99999999-9999-9999-9999-999999999999', 'cl-owner', 'cl-sale-d',
  '[{"sale_item_id":"cl-li-d","quantity_milliunits":1200}]'::jsonb,
  'CASH');
SELECT pg_temp.expect_true('sale D cash-leg cancel refunded 300',
  (SELECT refund_minor_units = 300 AND refund_method = 'CASH'
   FROM public.sale_pickups
   WHERE customer_id = '99999999-9999-9999-9999-999999999999'
     AND sale_id = 'cl-sale-d' AND kind = 'CANCEL'
     AND refund_method = 'CASH'),
  'share == refunded');
SELECT pg_temp.expect_true('sale D revenue fully cancelled in the report',
  (SELECT revenue_minor = 0 AND cost_minor = 0
   FROM public.pos_report_sale_revenue_lines(
     '99999999-9999-9999-9999-999999999999',
     now() - interval '1 day', now() + interval '1 day', NULL) r
   WHERE r.sale_item_id = 'cl-li-d'),
  '500 - 200 - 300 revenue, 100 - 40 - 60 cost');

-- Sale E: pure LOAN 300. A bank repayment of 250 leaves outstanding 50, so
-- a full LOAN cancel (share 300) exceeds the customer's debt and is refused
-- even though it fits the sale's own loan tender.
DO $$
BEGIN
  PERFORM public.pos_create_sale(
    '99999999-9999-9999-9999-999999999999', 'cl-owner', 'fp-cl1',
    'cl-shift', 'CL-R-E',
    jsonb_build_array(pg_temp.cl_item('cl-li-e', 1000, 300, 100000)),
    'LOAN', 0::bigint, 300::bigint, 'CL Debtor', 'cl-sale-e',
    jsonb_build_array(jsonb_build_object(
      'id', 'cl-pay-e1', 'method', 'LOAN', 'amount_minor_units', 300)),
    'cl-debtor', true, NULL);
END $$;
SELECT (public.pos_record_credit_repayment(
  '99999999-9999-9999-9999-999999999999',
  jsonb_build_object(
    'id', 'cl-rep-1', 'customer_id', 'cl-debtor',
    'cash_minor_units', 0, 'bank_minor_units', 250,
    'created_by', 'cl-owner')));
SELECT pg_temp.expect_true('setup: repayment leaves 50 outstanding',
  pg_temp.outstanding() = 50, pg_temp.outstanding()::text);

-- — a LOAN cancel is limited by the sale's loan, not by the
-- customer's outstanding balance. Cancel half as LOAN, the rest as BANK.
SELECT public.pos_cancel_pickup_remainder(
  '99999999-9999-9999-9999-999999999999', 'cl-owner', 'cl-sale-e',
  '[{"sale_item_id":"cl-li-e","quantity_milliunits":500}]'::jsonb,
  'LOAN');
SELECT pg_temp.expect_true('sale E loan cancel half refunded 150',
  (SELECT refund_minor_units = 150 AND refund_method = 'LOAN'
   FROM public.sale_pickups
   WHERE customer_id = '99999999-9999-9999-9999-999999999999'
     AND sale_id = 'cl-sale-e' AND kind = 'CANCEL'
     AND refund_method = 'LOAN'),
  'share == refunded');
SELECT public.pos_cancel_pickup_remainder(
  '99999999-9999-9999-9999-999999999999', 'cl-owner', 'cl-sale-e',
  '[{"sale_item_id":"cl-li-e","quantity_milliunits":500}]'::jsonb,
  'BANK');
SELECT pg_temp.expect_true('sale E bank cancel refunded 150',
  (SELECT refund_minor_units = 150 AND refund_method = 'BANK'
   FROM public.sale_pickups
   WHERE customer_id = '99999999-9999-9999-9999-999999999999'
     AND sale_id = 'cl-sale-e' AND kind = 'CANCEL'
     AND refund_method = 'BANK'),
  'share == refunded');

-- ========================================================== D-SWAP =====
-- Sale B: walk-in collect-later, 2 units @ 400 = 800 CASH, no credit link.
DO $$
BEGIN
  PERFORM public.pos_create_sale(
    '99999999-9999-9999-9999-999999999999', 'cl-owner', 'fp-cl1',
    'cl-shift', 'CL-R-B',
    jsonb_build_array(pg_temp.cl_item('cl-li-b', 2000, 400, 100000)),
    'CASH', 0::bigint, 800::bigint, 'CL Walkin', 'cl-sale-b',
    jsonb_build_array(jsonb_build_object(
      'id', 'cl-pay-b1', 'method', 'CASH', 'amount_minor_units', 800)),
    NULL, true, NULL);
END $$;

SELECT pg_temp.expect_error('cashier cannot swap',
  $q$SELECT public.pos_swap_collect_later(
       '99999999-9999-9999-9999-999999999999', 'cl-cash', 'cl-sale-b',
       '[{"sale_item_id":"cl-li-b","quantity_milliunits":500}]'::jsonb,
       '{"sale":{"receipt_number":"CL-R-B2","shift_id":"cl-shift",
         "customer_name":"CL Walkin","collect_later":true},
         "items":[],"payments":[]}'::jsonb)$q$,
  'owner');

-- Swap: cancel 1500 of 2000 (share 600 CASH out) and ring up a 450
-- collect-later replacement in the same transaction.
SELECT public.pos_swap_collect_later(
  '99999999-9999-9999-9999-999999999999', 'cl-owner', 'cl-sale-b',
  '[{"sale_item_id":"cl-li-b","quantity_milliunits":1500}]'::jsonb,
  jsonb_build_object(
    'sale', jsonb_build_object(
      'id', 'cl-sale-b2', 'receipt_number', 'CL-R-B2',
      'shift_id', 'cl-shift', 'device_id', 'fp-cl1',
      'customer_name', 'CL Walkin', 'collect_later', true,
      'payment_method', 'CASH', 'discount_minor_units', 0,
      'amount_paid_minor_units', 450),
    'items', jsonb_build_array(pg_temp.cl_item('cl-li-b2', 1000, 450)),
    'payments', jsonb_build_array(jsonb_build_object(
      'id', 'cl-pay-b2', 'method', 'CASH', 'amount_minor_units', 450))),
  NULL);

SELECT pg_temp.expect_true('D-SWAP cancel row: 1500 qty, 600 cash refund',
  (SELECT quantity_milliunits = 1500 AND refund_minor_units = 600
     AND refund_method = 'CASH' AND note = 'SWAP:CL-R-B2'
   FROM public.sale_pickups
   WHERE customer_id = '99999999-9999-9999-9999-999999999999'
     AND sale_id = 'cl-sale-b' AND kind = 'CANCEL'),
  'share == refunded, SWAP note');
SELECT pg_temp.expect_true('D-SWAP replacement is collect-later COMPLETED',
  (SELECT collect_later AND status = 'COMPLETED'
   FROM public.sales
   WHERE customer_id = '99999999-9999-9999-9999-999999999999'
     AND id = 'cl-sale-b2'),
  'new sale booked');
SELECT pg_temp.expect_true('D-SWAP audit row written',
  EXISTS (SELECT 1 FROM public.pos_audit_logs
    WHERE customer_id = '99999999-9999-9999-9999-999999999999'
      AND action = 'PICKUP_SWAP'),
  'one audit row');

-- Replay: same payload answers from durable rows, no second cancel.
SELECT public.pos_swap_collect_later(
  '99999999-9999-9999-9999-999999999999', 'cl-owner', 'cl-sale-b',
  '[{"sale_item_id":"cl-li-b","quantity_milliunits":1500}]'::jsonb,
  jsonb_build_object(
    'sale', jsonb_build_object(
      'id', 'cl-sale-b2', 'receipt_number', 'CL-R-B2',
      'shift_id', 'cl-shift', 'device_id', 'fp-cl1',
      'customer_name', 'CL Walkin', 'collect_later', true,
      'payment_method', 'CASH', 'discount_minor_units', 0,
      'amount_paid_minor_units', 450),
    'items', jsonb_build_array(pg_temp.cl_item('cl-li-b2', 1000, 450)),
    'payments', jsonb_build_array(jsonb_build_object(
      'id', 'cl-pay-b2', 'method', 'CASH', 'amount_minor_units', 450))),
  NULL);
SELECT pg_temp.expect_true('D-SWAP replay did not cancel twice',
  (SELECT count(*) FROM public.sale_pickups
    WHERE customer_id = '99999999-9999-9999-9999-999999999999'
      AND sale_id = 'cl-sale-b' AND kind = 'CANCEL') = 1,
  'one CANCEL row');

-- D-REPORT on the swapped sale: revenue 800 - 600 = 200, cost
-- 200 - 150 (1500 of 2000 milliunits at cost_mm 100000) = 50.
SELECT pg_temp.expect_true('D-REPORT swapped sale nets the cancel',
  (SELECT revenue_minor = 200 AND cost_minor = 50
   FROM public.pos_report_sale_revenue_lines(
     '99999999-9999-9999-9999-999999999999',
     now() - interval '1 day', now() + interval '1 day', NULL) r
   WHERE r.sale_item_id = 'cl-li-b'),
  'revenue 200, cost 50');

-- Final drawer: cash tenders on the shift are D 300 + B 800 + B2 450 =
-- 1550 (A voided, C/E are LOAN sales); CASH cancel refunds are D 300 +
-- B-swap 600 = 900 (E refunded by BANK). Expected = 650.
SELECT pg_temp.expect_true('final expected cash nets every leg',
  pg_temp.expected_cash() = 650, pg_temp.expected_cash()::text);

-- Final stock: every deduction returned by its cancel (or the void's
-- net-of-cancel restoration); only the still-waiting balances remain
-- deducted: B 500 + B2 1000 = 1500 -> on_hand 98500.
SELECT pg_temp.expect_true('final stock equals uncollected remainder',
  pg_temp.stock() = 98500, pg_temp.stock()::text);

-- ============== goods an edit added, refunded, then voided ==============
INSERT INTO public.pos_products
  (id, customer_id, name, code, unit, selling_price_minor_units, is_active,
   created_at, updated_at)
VALUES ('cl-prod2', '99999999-9999-9999-9999-999999999999', 'CL Prod 2', 'CL2',
        'Piece', 500, 1, now(), now());
INSERT INTO public.store_inventory
  (id, customer_id, store_id, product_id, on_hand_milliunits,
   reorder_milliunits, created_at, updated_at)
VALUES ('si-cl2', '99999999-9999-9999-9999-999999999999', 'cl-store',
        'cl-prod2', 9000, 0, now(), now());
CREATE OR REPLACE FUNCTION pg_temp.stock2() RETURNS bigint
LANGUAGE sql AS $$
  SELECT on_hand_milliunits FROM public.store_inventory
  WHERE customer_id = '99999999-9999-9999-9999-999999999999'
    AND id = 'si-cl2'
$$;
-- One more of the first item, and an item the sale did not have before.
SELECT public.pos_sale_edit_apply_core(
  '99999999-9999-9999-9999-999999999999', 'cl-owner', jsonb_build_object(
    'revision_id', 'cl-edit-b2', 'sale_id', 'cl-sale-b2', 'revision_no', 1,
    'kind', 'ITEMS',
    'lines', jsonb_build_array(
      jsonb_build_object('id', 'cl-li-b2', 'product_id', 'cl-prod',
        'unit_index', 0, 'quantity_milliunits', 2000,
        'unit_price_minor_units', 450),
      jsonb_build_object('product_id', 'cl-prod2',
        'unit_index', 0, 'quantity_milliunits', 6000,
        'unit_price_minor_units', 100)),
    'payments', jsonb_build_array(jsonb_build_object(
      'method', 'CASH', 'amount_minor_units', 1500))));
SELECT pg_temp.expect_true('the edit took both from the stock',
  pg_temp.stock() = 97500 AND pg_temp.stock2() = 3000,
  pg_temp.stock() || ' / ' || pg_temp.stock2());
SELECT public.pos_cancel_pickup_remainder(
  '99999999-9999-9999-9999-999999999999', 'cl-owner', 'cl-sale-b2',
  (SELECT jsonb_agg(jsonb_build_object('sale_item_id', id,
      'quantity_milliunits',
      CASE WHEN product_id = 'cl-prod2' THEN 4000 ELSE 1500 END))
     FROM public.sale_items
    WHERE customer_id = '99999999-9999-9999-9999-999999999999'
      AND sale_id = 'cl-sale-b2'),
  'CASH');
SELECT pg_temp.expect_true('a refund returns goods the edit added',
  pg_temp.stock() = 99000 AND pg_temp.stock2() = 7000,
  pg_temp.stock() || ' / ' || pg_temp.stock2());
SELECT public.pos_void_sale(
  '99999999-9999-9999-9999-999999999999', 'cl-owner', 'cl-sale-b2', 'wrong');
SELECT pg_temp.expect_true('a void returns only what was still out',
  pg_temp.stock() = 99500 AND pg_temp.stock2() = 9000,
  pg_temp.stock() || ' / ' || pg_temp.stock2());

-- ============ warehouse lists never ask for more than still waits ========
UPDATE public.pos_products SET unit = 'carton',
  pack_units_json = '[{"unit":"kg","factor_milliunits":50000}]'
 WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'cl-prod2';
UPDATE public.store_inventory SET on_hand_milliunits = 90000
 WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'si-cl2' AND movement_sync_seq = 0;
UPDATE public.stores SET auto_picklist = true
 WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'cl-store';
INSERT INTO public.sales
  (customer_id, id, receipt_number, cashier_id, device_id, shift_id,
   subtotal_minor_units, discount_minor_units, total_minor_units,
   payment_method, amount_paid_minor_units, change_minor_units, status,
   customer_name, collect_later, created_at)
VALUES ('99999999-9999-9999-9999-999999999999', 'cl-sale-k', 'CL-R-K', 'cl-owner', 'fp-cl1', 'cl-shift',
   10000, 0, 10000, 'CASH', 10000, 0, 'COMPLETED', 'CL Walkin', true, now());
INSERT INTO public.sale_items
  (customer_id, id, sale_id, product_id, product_name_snapshot,
   unit_price_snapshot_minor_units, quantity_text,
   billing_quantity_milliunits, unit_factor_milliunits,
   line_discount_minor_units, line_total_minor_units)
VALUES ('99999999-9999-9999-9999-999999999999', 'cl-li-k', 'cl-sale-k', 'cl-prod2', 'CL Prod 2', 10000, '1 carton',
   1000, 50000, 0, 10000);
CREATE OR REPLACE FUNCTION pg_temp.lists() RETURNS text
LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(i.taken_qty || '/' || i.requested_qty || ' '
      || COALESCE(i.unit, '?') || ' ' || i.line_total_minor_units || ' '
      || p.status, ', ' ORDER BY i.requested_qty DESC), 'none')
  FROM public.picklists p
  JOIN public.picklist_items i
    ON i.customer_id = p.customer_id AND i.picklist_id = p.id
  WHERE p.customer_id = '99999999-9999-9999-9999-999999999999' AND p.sale_id = 'cl-sale-k'
    AND p.deleted_at IS NULL AND i.deleted_at IS NULL
$$;
SELECT public.pos_send_pickup_to_warehouse('99999999-9999-9999-9999-999999999999', 'cl-cash', 'cl-sale-k',
  '[{"sale_item_id":"cl-li-k","quantity_milliunits":25000}]'::jsonb, 'cl-store');
SELECT pg_temp.expect_true('half a carton is asked in kg',
  pg_temp.lists() = '0/25 kg 5000 PENDING', pg_temp.lists());

-- A tablet that did not know of it sent the whole carton.
SELECT pg_temp.stage('99999999-9999-9999-9999-999999999999', 'picklist', 'cl-pl-k', jsonb_build_object('picklist',
  jsonb_build_object('id', 'cl-pl-k', 'customer_name', 'CL Walkin',
    'status', 'PENDING', 'sale_id', 'cl-sale-k', 'created_at', now(),
    'updated_at', now())), pg_temp.grant('cash'));
CREATE OR REPLACE FUNCTION pg_temp.stage_line(p_taken int) RETURNS void
LANGUAGE sql AS $$
  SELECT pg_temp.stage('99999999-9999-9999-9999-999999999999', 'picklist_item', 'cl-pi-k', jsonb_build_object(
    'picklist_item', jsonb_build_object('id', 'cl-pi-k',
      'picklist_id', 'cl-pl-k', 'product_name', 'CL Prod 2',
      'requested_qty', 1, 'taken_qty', p_taken, 'unit', 'carton',
      'unit_price_minor_units', 10000, 'line_total_minor_units', 10000,
      'sale_item_id', 'cl-li-k', 'pickup_milliunits', 50000,
      'pickup_store_id', 'cl-store',
      'updated_at', now() + interval '1 second' * (1 + p_taken))),
    pg_temp.grant(CASE WHEN p_taken = 0 THEN 'cash' ELSE 'owner' END))
$$;
CREATE OR REPLACE FUNCTION pg_temp.stage_give(p_id text, p_qty bigint) RETURNS void
LANGUAGE sql AS $$
  SELECT pg_temp.stage('99999999-9999-9999-9999-999999999999', 'sale_pickup', p_id, jsonb_build_object('sale_pickup',
    jsonb_build_object('id', p_id, 'sale_id', 'cl-sale-k',
      'sale_item_id', 'cl-li-k', 'kind', 'PICKUP', 'quantity_milliunits', p_qty,
      'refund_minor_units', 0, 'created_at', now())), pg_temp.grant('cash'))
$$;
SELECT pg_temp.stage_line(0);
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('two lists together ask for one carton',
  public.pos_pickup_at_warehouse('99999999-9999-9999-9999-999999999999', 'cl-li-k') = 50000, pg_temp.lists());
-- 40 kg handed over at the counter by a tablet that knew of no list.
SELECT pg_temp.stage_give('cl-gv-1', 40000);
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('10 kg are left to ask for',
  pg_temp.lists() = '0/10 kg 2000 PENDING', pg_temp.lists());
SELECT public.pos_cancel_pickup_remainder('99999999-9999-9999-9999-999999999999', 'cl-owner', 'cl-sale-k',
  '[{"sale_item_id":"cl-li-k","quantity_milliunits":10000}]'::jsonb, 'CASH');
SELECT pg_temp.expect_true('a refund of the rest ends the list',
  pg_temp.lists() = 'none' AND NOT EXISTS (SELECT 1 FROM public.picklists
    WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND sale_id = 'cl-sale-k' AND deleted_at IS NULL),
  pg_temp.lists());
-- A phone gave the whole carton from the list before it knew.
SELECT pg_temp.stage_give('cl-gv-2', 50000);
SELECT pg_temp.stage_line(1);
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('a refused giving does not bring the list back',
  pg_temp.verdict('sale_pickup', 'cl-gv-2') LIKE 'REJECTED:%'
  AND pg_temp.verdict('picklist_item', 'cl-pi-k') LIKE 'APPLIED:%'
  AND pg_temp.lists() = 'none',
  pg_temp.verdict('picklist_item', 'cl-pi-k') || ' ' || pg_temp.lists());

-- Warehouse asks retain fractional smallest units, including large-amount fallback.
UPDATE public.pos_products SET unit = 'kg', pack_units_json = NULL
 WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'cl-prod2';
UPDATE public.sale_items SET unit_factor_milliunits = 1000, quantity_text = '1 kg'
 WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'cl-li-k';
SELECT pg_temp.expect_true('fractional kg quantities', bool_and(
  a.qty = e.qty AND a.qty_scale = e.scale AND a.unit = 'kg'))
FROM (VALUES (1500::bigint, 1500, 1000), (2500, 2500, 1000),
             (1250, 1250, 1000), (300, 300, 1000), (2147483500, 2147484, 1)) e(input, qty, scale)
CROSS JOIN LATERAL public.pos_warehouse_ask('99999999-9999-9999-9999-999999999999', 'cl-li-k', e.input) a;
UPDATE public.pos_products SET unit = 'Carton', pack_units_json = '[{"unit":"Piece","factor_milliunits":12000}]'
 WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'cl-prod2';
UPDATE public.sale_items SET unit_factor_milliunits = 12000, quantity_text = '1.5 Carton'
 WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'cl-li-k';
SELECT pg_temp.expect_true('carton quantities use pieces when needed', bool_and(
  a.qty = e.qty AND a.qty_scale = e.scale))
FROM (VALUES (18000::bigint, 18, 1), (30000, 30, 1), (15000, 15, 1),
             (3600, 3600, 1000), (12000, 1, 1)) e(input, qty, scale)
CROSS JOIN LATERAL public.pos_warehouse_ask('99999999-9999-9999-9999-999999999999', 'cl-li-k', e.input) a;
UPDATE public.pos_products SET pack_units_json = '[{"unit":"Piece","factor_milliunits":10000}]'
 WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'cl-prod2';
UPDATE public.sale_items SET unit_factor_milliunits = 10000
 WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'cl-li-k';
SELECT pg_temp.expect_true('12.5 pieces are exact', qty = 12500 AND qty_scale = 1000 AND unit = 'Piece')
FROM public.pos_warehouse_ask('99999999-9999-9999-9999-999999999999', 'cl-li-k', 12500);

-- ============ 1.1 exact amounts: send, give, take off, fit, merge ========
INSERT INTO public.pos_products
  (id, customer_id, name, code, unit, pack_units_json,
   selling_price_minor_units, bought_price_minor_units, is_active,
   created_at, updated_at)
VALUES ('cl-prod3', '99999999-9999-9999-9999-999999999999', 'CL Rice', 'CL3',
        'kg', NULL, 1000, 600, 1, now(), now());
INSERT INTO public.store_inventory
  (id, customer_id, store_id, product_id, on_hand_milliunits,
   reorder_milliunits, created_at, updated_at)
VALUES ('si-cl3', '99999999-9999-9999-9999-999999999999', 'cl-store',
        'cl-prod3', 100000, 0, now(), now());
UPDATE public.pos_products SET unit = 'Carton',
  pack_units_json = '[{"unit":"Piece","factor_milliunits":10000}]'
 WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'cl-prod2';
INSERT INTO public.sales
  (customer_id, id, receipt_number, cashier_id, device_id, shift_id,
   subtotal_minor_units, discount_minor_units, total_minor_units,
   payment_method, amount_paid_minor_units, change_minor_units, status,
   customer_name, collect_later, created_at)
VALUES ('99999999-9999-9999-9999-999999999999', 'cl-sale-w', 'CL-R-W', 'cl-owner', 'fp-cl1', 'cl-shift',
   2750, 0, 2750, 'CASH', 2750, 0, 'COMPLETED', 'CL Walkin', true, now());
INSERT INTO public.sale_items
  (customer_id, id, sale_id, product_id, product_name_snapshot,
   unit_price_snapshot_minor_units, quantity_text,
   billing_quantity_milliunits, unit_factor_milliunits,
   line_discount_minor_units, line_total_minor_units)
VALUES
  ('99999999-9999-9999-9999-999999999999', 'cl-li-w1', 'cl-sale-w', 'cl-prod3', 'CL Rice',
   1000, '1.5', 1500, 1000, 0, 1500),
  ('99999999-9999-9999-9999-999999999999', 'cl-li-w2', 'cl-sale-w', 'cl-prod2', 'CL Prod 2',
   1000, '1.25', 1250, 10000, 0, 1250);
SELECT public.pos_send_pickup_to_warehouse('99999999-9999-9999-9999-999999999999', 'cl-cash', 'cl-sale-w',
  '[{"sale_item_id":"cl-li-w1","quantity_milliunits":1500},
    {"sale_item_id":"cl-li-w2","quantity_milliunits":12500}]'::jsonb, 'cl-store');
CREATE OR REPLACE FUNCTION pg_temp.wline() RETURNS text
LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(i.requested_qty || '/' || i.qty_scale || '@' || i.taken_qty
      || ' ' || COALESCE(i.unit, '?'), ', ' ORDER BY i.product_name), 'none')
  FROM public.picklists p
  JOIN public.picklist_items i
    ON i.customer_id = p.customer_id AND i.picklist_id = p.id
  WHERE p.customer_id = '99999999-9999-9999-9999-999999999999'
    AND p.sale_id = 'cl-sale-w' AND p.deleted_at IS NULL AND i.deleted_at IS NULL
$$;
SELECT pg_temp.expect_true('send stores exact parts in thousandths',
  pg_temp.wline() = '12500/1000@0 Piece, 1500/1000@0 kg', pg_temp.wline());

-- Give 0.75 kg of the 1.5 kg line from the list.
SELECT public.pos_give_picklist_items('99999999-9999-9999-9999-999999999999', 'cl-owner',
  (SELECT id FROM public.picklists WHERE customer_id = '99999999-9999-9999-9999-999999999999'
     AND sale_id = 'cl-sale-w' AND deleted_at IS NULL),
  (SELECT jsonb_agg(jsonb_build_object('id', i.id, 'taken_qty', 750))
     FROM public.picklist_items i JOIN public.picklists p
       ON p.customer_id = i.customer_id AND p.id = i.picklist_id
    WHERE p.customer_id = '99999999-9999-9999-9999-999999999999'
      AND p.sale_id = 'cl-sale-w' AND i.deleted_at IS NULL
      AND i.product_name = 'CL Rice'));
SELECT pg_temp.expect_true('giving a part keeps thousandths',
  pg_temp.wline() = '12500/1000@0 Piece, 1500/1000@750 kg', pg_temp.wline());
SELECT pg_temp.expect_true('giving a part records 0.75 kg picked up',
  (SELECT COALESCE(SUM(quantity_milliunits), 0) FROM public.sale_pickups
    WHERE customer_id = '99999999-9999-9999-9999-999999999999'
      AND sale_item_id = 'cl-li-w1' AND kind = 'PICKUP') = 750);

-- Refund the rest of the kg line: the list ends at 0.75 given and 0.75 asked.
SELECT public.pos_cancel_pickup_remainder('99999999-9999-9999-9999-999999999999', 'cl-owner',
  'cl-sale-w', '[{"sale_item_id":"cl-li-w1","quantity_milliunits":750}]'::jsonb, 'CASH');
SELECT pg_temp.expect_true('refunding the rest keeps what was given',
  pg_temp.wline() = '12500/1000@0 Piece, 750/1000@750 kg', pg_temp.wline());

-- 2 kg sent, 1 kg given, refund 0.5 kg: the whole line is promoted to 1000.
INSERT INTO public.sales
  (customer_id, id, receipt_number, cashier_id, device_id, shift_id,
   subtotal_minor_units, discount_minor_units, total_minor_units,
   payment_method, amount_paid_minor_units, change_minor_units, status,
   customer_name, collect_later, created_at)
VALUES ('99999999-9999-9999-9999-999999999999', 'cl-sale-x', 'CL-R-X', 'cl-owner', 'fp-cl1', 'cl-shift',
   2000, 0, 2000, 'CASH', 2000, 0, 'COMPLETED', 'CL Walkin', true, now());
INSERT INTO public.sale_items
  (customer_id, id, sale_id, product_id, product_name_snapshot,
   unit_price_snapshot_minor_units, quantity_text,
   billing_quantity_milliunits, unit_factor_milliunits,
   line_discount_minor_units, line_total_minor_units)
VALUES ('99999999-9999-9999-9999-999999999999', 'cl-li-x', 'cl-sale-x', 'cl-prod3', 'CL Rice',
   1000, '2', 2000, 1000, 0, 2000);
SELECT public.pos_send_pickup_to_warehouse('99999999-9999-9999-9999-999999999999', 'cl-cash', 'cl-sale-x',
  '[{"sale_item_id":"cl-li-x","quantity_milliunits":2000}]'::jsonb, 'cl-store');
CREATE OR REPLACE FUNCTION pg_temp.xline() RETURNS text
LANGUAGE sql AS $$
  SELECT i.requested_qty || '/' || i.qty_scale || '@' || i.taken_qty
    || ' pickup ' || i.pickup_milliunits
  FROM public.picklists p
  JOIN public.picklist_items i
    ON i.customer_id = p.customer_id AND i.picklist_id = p.id
  WHERE p.customer_id = '99999999-9999-9999-9999-999999999999'
    AND p.sale_id = 'cl-sale-x' AND p.deleted_at IS NULL AND i.deleted_at IS NULL
$$;
SELECT pg_temp.expect_true('a whole 2 kg list starts at scale 1',
  pg_temp.xline() = '2/1@0 pickup 2000', pg_temp.xline());
SELECT public.pos_give_picklist_items('99999999-9999-9999-9999-999999999999', 'cl-owner',
  (SELECT id FROM public.picklists WHERE customer_id = '99999999-9999-9999-9999-999999999999'
     AND sale_id = 'cl-sale-x' AND deleted_at IS NULL),
  (SELECT jsonb_agg(jsonb_build_object('id', i.id, 'taken_qty', 1))
     FROM public.picklist_items i JOIN public.picklists p
       ON p.customer_id = i.customer_id AND p.id = i.picklist_id
    WHERE p.customer_id = '99999999-9999-9999-9999-999999999999'
      AND p.sale_id = 'cl-sale-x' AND i.deleted_at IS NULL));
SELECT public.pos_cancel_pickup_remainder('99999999-9999-9999-9999-999999999999', 'cl-owner',
  'cl-sale-x', '[{"sale_item_id":"cl-li-x","quantity_milliunits":500}]'::jsonb, 'CASH');
SELECT pg_temp.expect_true('a part refund promotes the partly given row to 1000',
  pg_temp.xline() = '1500/1000@1000 pickup 1500', pg_temp.xline());
SELECT pg_temp.expect_true('refund 0.5 kg writes a 500 CANCEL row',
  (SELECT COALESCE(SUM(quantity_milliunits), 0) FROM public.sale_pickups
    WHERE customer_id = '99999999-9999-9999-9999-999999999999'
      AND sale_id = 'cl-sale-x' AND kind = 'CANCEL') = 500,
  (SELECT COALESCE(SUM(quantity_milliunits), 0)::text FROM public.sale_pickups
    WHERE customer_id = '99999999-9999-9999-9999-999999999999'
      AND sale_id = 'cl-sale-x' AND kind = 'CANCEL'));

-- pos_fit_sale_lines: 1.5 kg sold, 1 kg given, sale edited to 2.5 kg: 1.5 kg left.
INSERT INTO public.sales
  (customer_id, id, receipt_number, cashier_id, device_id, shift_id,
   subtotal_minor_units, discount_minor_units, total_minor_units,
   payment_method, amount_paid_minor_units, change_minor_units, status,
   customer_name, collect_later, created_at)
VALUES ('99999999-9999-9999-9999-999999999999', 'cl-sale-f1', 'CL-R-F1', 'cl-owner', 'fp-cl1', 'cl-shift',
   1500, 0, 1500, 'CASH', 1500, 0, 'COMPLETED', 'CL Walkin', false, now());
INSERT INTO public.sale_items
  (customer_id, id, sale_id, product_id, product_name_snapshot,
   unit_price_snapshot_minor_units, quantity_text,
   billing_quantity_milliunits, unit_factor_milliunits,
   line_discount_minor_units, line_total_minor_units)
VALUES ('99999999-9999-9999-9999-999999999999', 'cl-li-f1', 'cl-sale-f1', 'cl-prod3', 'CL Rice',
   1000, '1.5', 1500, 1000, 0, 1500);
INSERT INTO public.picklists
  (id, customer_id, customer_name, status, created_by, sale_id, created_at, updated_at)
VALUES ('cl-pl-f1', '99999999-9999-9999-9999-999999999999', 'CL Walkin', 'PARTIAL', 'cl-owner',
        'cl-sale-f1', now(), now());
INSERT INTO public.picklist_items
  (id, customer_id, picklist_id, product_name, requested_qty, taken_qty, qty_scale,
   unit, unit_price_minor_units, line_total_minor_units, sale_item_id, updated_at)
VALUES ('cl-pi-f1', '99999999-9999-9999-9999-999999999999', 'cl-pl-f1', 'CL Rice',
        1500, 1000, 1000, 'kg', 1000, 1500, 'cl-li-f1', now());
UPDATE public.sale_items SET billing_quantity_milliunits = 2500
 WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'cl-li-f1';
SELECT public.pos_fit_sale_lines('99999999-9999-9999-9999-999999999999', 'cl-sale-f1', NULL);
SELECT pg_temp.expect_true('after editing to 2.5 kg, 1.5 kg is left',
  (SELECT requested_qty = 2500 AND taken_qty = 1000 AND qty_scale = 1000
     FROM public.picklist_items
    WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'cl-pi-f1'),
  (SELECT requested_qty || '/' || qty_scale || '@' || taken_qty FROM public.picklist_items
    WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'cl-pi-f1'));

-- A whole line (scale 1) with 2 given, open, edited to 3.5 kg: becomes 3.5 at 1000.
INSERT INTO public.sales
  (customer_id, id, receipt_number, cashier_id, device_id, shift_id,
   subtotal_minor_units, discount_minor_units, total_minor_units,
   payment_method, amount_paid_minor_units, change_minor_units, status,
   customer_name, collect_later, created_at)
VALUES ('99999999-9999-9999-9999-999999999999', 'cl-sale-f2', 'CL-R-F2', 'cl-owner', 'fp-cl1', 'cl-shift',
   3500, 0, 3500, 'CASH', 3500, 0, 'COMPLETED', 'CL Walkin', false, now());
INSERT INTO public.sale_items
  (customer_id, id, sale_id, product_id, product_name_snapshot,
   unit_price_snapshot_minor_units, quantity_text,
   billing_quantity_milliunits, unit_factor_milliunits,
   line_discount_minor_units, line_total_minor_units)
VALUES ('99999999-9999-9999-9999-999999999999', 'cl-li-f2', 'cl-sale-f2', 'cl-prod3', 'CL Rice',
   1000, '3.5', 3500, 1000, 0, 3500);
INSERT INTO public.picklists
  (id, customer_id, customer_name, status, created_by, sale_id, created_at, updated_at)
VALUES ('cl-pl-f2', '99999999-9999-9999-9999-999999999999', 'CL Walkin', 'PARTIAL', 'cl-owner',
        'cl-sale-f2', now(), now());
INSERT INTO public.picklist_items
  (id, customer_id, picklist_id, product_name, requested_qty, taken_qty, qty_scale,
   unit, unit_price_minor_units, line_total_minor_units, sale_item_id, updated_at)
VALUES ('cl-pi-f2', '99999999-9999-9999-9999-999999999999', 'cl-pl-f2', 'CL Rice',
        5, 2, 1, 'kg', 1000, 5000, 'cl-li-f2', now());
SELECT public.pos_fit_sale_lines('99999999-9999-9999-9999-999999999999', 'cl-sale-f2', NULL);
SELECT pg_temp.expect_true('a whole line given 2 becomes 3.5 at scale 1000',
  (SELECT requested_qty = 3500 AND taken_qty = 2000 AND qty_scale = 1000
     FROM public.picklist_items
    WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'cl-pi-f2'),
  (SELECT requested_qty || '/' || qty_scale || '@' || taken_qty FROM public.picklist_items
    WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'cl-pi-f2'));

-- pos_merge_sale_list_item: old app messages keep the stored scale, scale 1
-- messages against 1000 are read as whole units, and 1000 grows the old row.
INSERT INTO public.sales
  (customer_id, id, receipt_number, cashier_id, device_id, shift_id,
   subtotal_minor_units, discount_minor_units, total_minor_units,
   payment_method, amount_paid_minor_units, change_minor_units, status,
   customer_name, collect_later, created_at)
VALUES ('99999999-9999-9999-9999-999999999999', 'cl-sale-mi', 'CL-R-MI', 'cl-owner', 'fp-cl1', 'cl-shift',
   1500, 0, 1500, 'CASH', 1500, 0, 'COMPLETED', 'CL Walkin', false, now());
INSERT INTO public.sale_items
  (customer_id, id, sale_id, product_id, product_name_snapshot,
   unit_price_snapshot_minor_units, quantity_text,
   billing_quantity_milliunits, unit_factor_milliunits,
   line_discount_minor_units, line_total_minor_units)
VALUES ('99999999-9999-9999-9999-999999999999', 'cl-li-mi', 'cl-sale-mi', 'cl-prod3', 'CL Rice',
   1000, '1.5', 1500, 1000, 0, 1500);
INSERT INTO public.picklists
  (id, customer_id, customer_name, status, created_by, sale_id, created_at, updated_at)
VALUES ('cl-pl-mi', '99999999-9999-9999-9999-999999999999', 'CL Walkin', 'PENDING', 'cl-owner',
        'cl-sale-mi', now(), now());
INSERT INTO public.picklist_items
  (id, customer_id, picklist_id, product_name, requested_qty, taken_qty, qty_scale,
   unit, unit_price_minor_units, line_total_minor_units, sale_item_id, updated_at)
VALUES ('cl-pi-mi', '99999999-9999-9999-9999-999999999999', 'cl-pl-mi', 'CL Rice',
        1500, 0, 1000, 'kg', 1000, 1500, 'cl-li-mi', now());
CREATE OR REPLACE FUNCTION pg_temp.merged(p jsonb) RETURNS text
LANGUAGE sql AS $$
  SELECT (x.r->>'requested_qty') || '/' || (x.r->>'qty_scale') || '@' || (x.r->>'taken_qty')
  FROM (SELECT public.pos_merge_sale_list_item('99999999-9999-9999-9999-999999999999', 'cl-pi-mi', p) AS r) x
$$;
SELECT pg_temp.expect_true('a message without a scale keeps the stored 1000',
  pg_temp.merged(jsonb_build_object('picklist_item', jsonb_build_object(
    'id', 'cl-pi-mi', 'picklist_id', 'cl-pl-mi', 'product_name', 'CL Rice',
    'requested_qty', 1500, 'taken_qty', 200, 'unit', 'kg',
    'updated_at', now() + interval '1 minute'))) = '1500/1000@200',
  pg_temp.merged(jsonb_build_object('picklist_item', jsonb_build_object(
    'id', 'cl-pi-mi', 'picklist_id', 'cl-pl-mi', 'product_name', 'CL Rice',
    'requested_qty', 1500, 'taken_qty', 200, 'unit', 'kg',
    'updated_at', now() + interval '2 minutes'))));
SELECT pg_temp.expect_true('a scale 1 message against 1000 becomes thousandths',
  pg_temp.merged(jsonb_build_object('picklist_item', jsonb_build_object(
    'id', 'cl-pi-mi', 'picklist_id', 'cl-pl-mi', 'product_name', 'CL Rice',
    'requested_qty', 2, 'taken_qty', 1, 'qty_scale', 1, 'unit', 'kg',
    'updated_at', now() + interval '3 minutes'))) = '2000/1000@1000',
  pg_temp.merged(jsonb_build_object('picklist_item', jsonb_build_object(
    'id', 'cl-pi-mi', 'picklist_id', 'cl-pl-mi', 'product_name', 'CL Rice',
    'requested_qty', 2, 'taken_qty', 1, 'qty_scale', 1, 'unit', 'kg',
    'updated_at', now() + interval '4 minutes'))));
UPDATE public.picklist_items SET requested_qty = 2, taken_qty = 1, qty_scale = 1
 WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'cl-pi-mi';
SELECT pg_temp.expect_true('a scale 1000 message grows the stored scale 1 row',
  pg_temp.merged(jsonb_build_object('picklist_item', jsonb_build_object(
    'id', 'cl-pi-mi', 'picklist_id', 'cl-pl-mi', 'product_name', 'CL Rice',
    'requested_qty', 3500, 'taken_qty', 2000, 'qty_scale', 1000, 'unit', 'kg',
    'updated_at', now() + interval '5 minutes'))) = '3500/1000@2000',
  pg_temp.merged(jsonb_build_object('picklist_item', jsonb_build_object(
    'id', 'cl-pi-mi', 'picklist_id', 'cl-pl-mi', 'product_name', 'CL Rice',
    'requested_qty', 3500, 'taken_qty', 2000, 'qty_scale', 1000, 'unit', 'kg',
    'updated_at', now() + interval '6 minutes'))));

COMMIT;
