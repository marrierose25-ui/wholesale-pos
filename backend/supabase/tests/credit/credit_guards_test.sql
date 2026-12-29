-- Credit/multi-unit guards, on the REAL replayed schema.
--
-- Covers the server halves of tasks 3.3, 3.5, 3.6 and 3.7:
--
--   3.3  a customer who owes money cannot be removed — not through pos-api
--        (tested in the Deno router suite) and not through a replayed
--        pos_customer payload from a device.
--   3.5  pos_create_sale_unchecked refuses a MIXED sale with no allocations
--        and a LOAN part with no live credit customer.
--   3.6  pos_record_credit_repayment locks the customer row before reading
--        the balance, and the credit_repayment sync branch records the
--        RESOLVED actor as created_by rather than a payload claim.
--   3.7 a void that would drive a credit customer's balance negative
--        refunds the excess instead of being refused (it used to be refused
--        by pos_void_sale and by the void_request sync branch).
--   3.4  debt collected at the till lands in the drawer: pos_expected_cash,
--        pos_shift_summary, pos_shift_counters and pos_close_shift_unchecked
--        all count the collection legs, matching the native engine.
--   3.2  the pos_customer sync branch keeps the newest payload and refuses an
--        actor without the "pos" feature.
--
-- Runs against the replayed schema (replay_migrations.sh output). Never run
-- against production.
--
-- psql -v ON_ERROR_STOP=1 -f credit_guards_test.sql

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
    IF SQLERRM LIKE '%' || p_pattern || '%' THEN
      RAISE NOTICE 'PASS % (expected error: %)', p_label, SQLERRM;
      RETURN;
    END IF;
    RAISE EXCEPTION 'FAIL %: expected error matching /%/ but got: %',
      p_label, p_pattern, SQLERRM;
  END;
  RAISE EXCEPTION 'FAIL %: expected error matching /%/ but statement succeeded',
    p_label, p_pattern;
END $$;

-- Stage one mirror row exactly the way the sync gateway does: device_id is
-- the VERIFIED fingerprint and actor_grant_hash is the SHA-256 of the raw
-- token (never the token itself).
CREATE OR REPLACE FUNCTION pg_temp.stage(
  p_customer uuid,
  p_type     text,
  p_id       text,
  p_payload  jsonb,
  p_grant    text DEFAULT NULL,
  p_device   text DEFAULT 'fp-cg1',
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
  p_customer uuid DEFAULT '66666666-6666-6666-6666-666666666666',
  p_device   text    DEFAULT 'fp-cg1'
) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT public.pos_sync_apply(p_customer, 500, p_device);
$$;

CREATE OR REPLACE FUNCTION pg_temp.verdict(
  p_type text, p_id text,
  p_customer uuid DEFAULT '66666666-6666-6666-6666-666666666666'
) RETURNS text
LANGUAGE sql AS $$
  SELECT apply_status || ':' || COALESCE(apply_error, '')
  FROM public.sync_mirror
  WHERE customer_id = p_customer
    AND entity_type = p_type AND entity_id = p_id;
$$;

-- ---------------------------------------------------------------- seed --
-- One transaction for the whole file: a mid-file failure rolls back cleanly
-- instead of leaving half-seeded state for the next run. The seed is scoped to
-- this tenant so a rerun starts from the same place.
BEGIN;

DELETE FROM actor_grants
 WHERE customer_id = '66666666-6666-6666-6666-666666666666';
DELETE FROM sync_mirror
 WHERE customer_id = '66666666-6666-6666-6666-666666666666';
DELETE FROM credit_repayments
 WHERE customer_id = '66666666-6666-6666-6666-666666666666';
DELETE FROM sale_payments
 WHERE customer_id = '66666666-6666-6666-6666-666666666666';
DELETE FROM void_requests
 WHERE customer_id = '66666666-6666-6666-6666-666666666666';
DELETE FROM cash_movements
 WHERE customer_id = '66666666-6666-6666-6666-666666666666';
DELETE FROM sale_items
 WHERE customer_id = '66666666-6666-6666-6666-666666666666';
DELETE FROM sales
 WHERE customer_id = '66666666-6666-6666-6666-666666666666';
DELETE FROM shifts
 WHERE customer_id = '66666666-6666-6666-6666-666666666666';
DELETE FROM pos_customers
 WHERE customer_id = '66666666-6666-6666-6666-666666666666';
DELETE FROM pos_audit_logs
 WHERE customer_id = '66666666-6666-6666-6666-666666666666';
DELETE FROM pos_users
 WHERE customer_id = '66666666-6666-6666-6666-666666666666';
DELETE FROM device_registrations
 WHERE activation_code = 'CG-CODE-AAAA-BBBB-CCCC-DDDD';
DELETE FROM licenses
 WHERE customer_id = '66666666-6666-6666-6666-666666666666';
DELETE FROM customers
 WHERE id = '66666666-6666-6666-6666-666666666666';

INSERT INTO customers (id, name)
VALUES ('66666666-6666-6666-6666-666666666666', 'Credit Guards Shop');

INSERT INTO licenses (activation_code, customer_id, seat_limit)
VALUES ('CG-CODE-AAAA-BBBB-CCCC-DDDD',
        '66666666-6666-6666-6666-666666666666', 2);

INSERT INTO device_registrations
  (activation_code, device_fingerprint, device_name)
VALUES ('CG-CODE-AAAA-BBBB-CCCC-DDDD', 'fp-cg1', 'till 1'),
       ('CG-CODE-AAAA-BBBB-CCCC-DDDD', 'fp-cg2', 'till 2');

INSERT INTO pos_users
  (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
VALUES
  ('cg-owner', '66666666-6666-6666-6666-666666666666', 'cgowner', 'OWNER',
   's', 'h-cg-owner', true, '[]'::jsonb),
  ('cg-cash', '66666666-6666-6666-6666-666666666666', 'cgcash', 'CASHIER',
   's', 'h-cg-cash', true, '["pos","register","history"]'::jsonb);

CREATE TEMP TABLE IF NOT EXISTS cg_grants (label text PRIMARY KEY, token text NOT NULL);
TRUNCATE cg_grants;

INSERT INTO cg_grants (label, token)
SELECT 'owner', (public.pos_issue_actor_grant(
  '66666666-6666-6666-6666-666666666666', 'cg-owner', 'fp-cg1', 3600)->>'grant');
INSERT INTO cg_grants (label, token)
SELECT 'cash', (public.pos_issue_actor_grant(
  '66666666-6666-6666-6666-666666666666', 'cg-cash', 'fp-cg1', 3600)->>'grant');

CREATE OR REPLACE FUNCTION pg_temp.grant(p_label text) RETURNS text
LANGUAGE sql AS $$ SELECT token FROM cg_grants WHERE label = p_label $$;

-- An open shift so sales and cash repayments have a home.
INSERT INTO shifts (id, customer_id, cashier_id, status, opening_cash_minor_units,
                    device_id, opened_at)
VALUES ('cg-shift', '66666666-6666-6666-6666-666666666666', 'cg-owner',
        'OPEN', 0, 'fp-cg1', now())
ON CONFLICT (customer_id, id) DO UPDATE SET
  status = 'OPEN', closed_at = NULL, opening_cash_minor_units = 0;

-- Two customers: one who will owe money, one who stays settled.
INSERT INTO pos_customers (id, customer_id, name, created_at, updated_at)
VALUES ('cg-debtor', '66666666-6666-6666-6666-666666666666', 'Debtor',
        now() - interval '2 days', now() - interval '2 days'),
       ('cg-settled', '66666666-6666-6666-6666-666666666666', 'Settled',
        now() - interval '2 days', now() - interval '2 days')
ON CONFLICT (customer_id, id) DO UPDATE SET
  name = EXCLUDED.name, deleted_at = NULL, updated_at = EXCLUDED.updated_at;

-- ================================================================= 3.3 ====
-- A device may not soft-delete a customer who owes money, and may not
-- soft-delete at all unless the resolved actor is an owner.

-- Put 5000 of debt on the debtor through the real sale RPC.
DO $$
DECLARE v_res jsonb;
BEGIN
  v_res := public.pos_create_sale(
    '66666666-6666-6666-6666-666666666666', 'cg-owner', 'fp-cg1',
    'cg-shift', 'CG-R-1',
    jsonb_build_array(jsonb_build_object(
      'id', 'cg-li-1', 'product_id', 'MANUAL', 'product_name_snapshot', 'Rice',
      'quantity_text', '1', 'unit_price_snapshot_minor_units', 5000,
      'line_total_minor_units', 5000)),
    'LOAN', 0, 0, 'Debtor', 'cg-sale-1',
    jsonb_build_array(jsonb_build_object(
      'id', 'cg-pay-1', 'method', 'LOAN', 'amount_minor_units', 5000)),
    'cg-debtor');
  PERFORM pg_temp.expect_true('3.3 setup: loan sale booked',
    v_res->>'total_minor_units' = '5000', v_res::text);
END $$;

SELECT pg_temp.expect_true('3.3 setup: debtor outstanding is 5000',
  (SELECT outstanding_minor_units FROM public.pos_credit_customer_balances(
     '66666666-6666-6666-6666-666666666666')
    WHERE pos_customer_id = 'cg-debtor') = 5000,
  'derived balance');

-- 3.3a: a CASHIER grant tries to tombstone the debtor.
SELECT pg_temp.stage(
  '66666666-6666-6666-6666-666666666666', 'pos_customer', 'cg-debtor',
  jsonb_build_object('customer', jsonb_build_object(
    'id', 'cg-debtor', 'name', 'Debtor',
    'updated_at', (now() + interval '1 hour')::text,
    'deleted_at', (now() + interval '1 hour')::text)),
  pg_temp.grant('cash'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('3.3a cashier cannot delete a customer',
  pg_temp.verdict('pos_customer', 'cg-debtor') LIKE 'REJECTED:%'
  AND (SELECT deleted_at FROM public.pos_customers
        WHERE customer_id = '66666666-6666-6666-6666-666666666666'
          AND id = 'cg-debtor') IS NULL,
  pg_temp.verdict('pos_customer', 'cg-debtor'));

-- 3.3b: an OWNER grant tries to tombstone the debtor.
SELECT pg_temp.stage(
  '66666666-6666-6666-6666-666666666666', 'pos_customer', 'cg-debtor',
  jsonb_build_object('customer', jsonb_build_object(
    'id', 'cg-debtor', 'name', 'Debtor',
    'updated_at', (now() + interval '2 hours')::text,
    'deleted_at', (now() + interval '2 hours')::text)),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
-- — a loan no longer blocks deletion; only an open faktur does.
SELECT pg_temp.expect_true('3.3b owner may delete a debtor with no open faktur',
  pg_temp.verdict('pos_customer', 'cg-debtor') = 'APPLIED:'
  AND (SELECT deleted_at FROM public.pos_customers
        WHERE customer_id = '66666666-6666-6666-6666-666666666666'
          AND id = 'cg-debtor') IS NOT NULL,
  pg_temp.verdict('pos_customer', 'cg-debtor'));
-- Keep the fixture live for the repayment checks below.
UPDATE public.pos_customers SET deleted_at = NULL
 WHERE customer_id = '66666666-6666-6666-6666-666666666666' AND id = 'cg-debtor';

-- 3.3c: the owner may tombstone a settled customer.
SELECT pg_temp.stage(
  '66666666-6666-6666-6666-666666666666', 'pos_customer', 'cg-settled',
  jsonb_build_object('customer', jsonb_build_object(
    'id', 'cg-settled', 'name', 'Settled',
    'updated_at', (now() + interval '3 hours')::text,
    'deleted_at', (now() + interval '3 hours')::text)),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('3.3c owner deletes a settled customer',
  pg_temp.verdict('pos_customer', 'cg-settled') = 'APPLIED:'
  AND (SELECT deleted_at FROM public.pos_customers
        WHERE customer_id = '66666666-6666-6666-6666-666666666666'
          AND id = 'cg-settled') IS NOT NULL,
  pg_temp.verdict('pos_customer', 'cg-settled'));

-- ================================================================= 3.5 ====
-- MIXED needs allocations; a LOAN part needs a live credit customer.

-- 3.5a: MIXED with no payment rows at all.
SELECT pg_temp.expect_error('3.5a MIXED without allocations',
  $q$SELECT public.pos_create_sale(
       '66666666-6666-6666-6666-666666666666', 'cg-owner', 'fp-cg1',
       'cg-shift', 'CG-R-2',
       jsonb_build_array(jsonb_build_object(
         'id', 'cg-li-2', 'product_id', 'MANUAL', 'product_name_snapshot', 'Sugar',
         'quantity_text', '1', 'unit_price_snapshot_minor_units', 1000,
         'line_total_minor_units', 1000)),
       'MIXED', 0, 1000, NULL, 'cg-sale-2', NULL, NULL)$q$,
  'Mixed sale requires payment allocations');

-- 3.5b: MIXED with an empty allocation array.
SELECT pg_temp.expect_error('3.5b MIXED with empty allocations',
  $q$SELECT public.pos_create_sale(
       '66666666-6666-6666-6666-666666666666', 'cg-owner', 'fp-cg1',
       'cg-shift', 'CG-R-3',
       jsonb_build_array(jsonb_build_object(
         'id', 'cg-li-3', 'product_id', 'MANUAL', 'product_name_snapshot', 'Salt',
         'quantity_text', '1', 'unit_price_snapshot_minor_units', 1000,
         'line_total_minor_units', 1000)),
       'MIXED', 0, 1000, NULL, 'cg-sale-3', '[]'::jsonb, NULL)$q$,
  'Mixed sale requires payment allocations');

-- 3.5c: a LOAN part with no credit customer attached.
SELECT pg_temp.expect_error('3.5c LOAN part without a credit customer',
  $q$SELECT public.pos_create_sale(
       '66666666-6666-6666-6666-666666666666', 'cg-owner', 'fp-cg1',
       'cg-shift', 'CG-R-4',
       jsonb_build_array(jsonb_build_object(
         'id', 'cg-li-4', 'product_id', 'MANUAL', 'product_name_snapshot', 'Oil',
         'quantity_text', '1', 'unit_price_snapshot_minor_units', 3000,
         'line_total_minor_units', 3000)),
       'MIXED', 0, 2000, NULL, 'cg-sale-4',
       jsonb_build_array(
         jsonb_build_object('id', 'cg-pay-4a', 'method', 'CASH',
                            'amount_minor_units', 2000),
         jsonb_build_object('id', 'cg-pay-4b', 'method', 'LOAN',
                            'amount_minor_units', 1000)),
       NULL)$q$,
  'Loan part requires a credit customer');

-- 3.5d: a LOAN part naming a customer who has been deleted.
SELECT pg_temp.expect_error('3.5d LOAN part naming a deleted customer',
  $q$SELECT public.pos_create_sale(
       '66666666-6666-6666-6666-666666666666', 'cg-owner', 'fp-cg1',
       'cg-shift', 'CG-R-5',
       jsonb_build_array(jsonb_build_object(
         'id', 'cg-li-5', 'product_id', 'MANUAL', 'product_name_snapshot', 'Tea',
         'quantity_text', '1', 'unit_price_snapshot_minor_units', 3000,
         'line_total_minor_units', 3000)),
       'MIXED', 0, 2000, NULL, 'cg-sale-5',
       jsonb_build_array(
         jsonb_build_object('id', 'cg-pay-5a', 'method', 'CASH',
                            'amount_minor_units', 2000),
         jsonb_build_object('id', 'cg-pay-5b', 'method', 'LOAN',
                            'amount_minor_units', 1000)),
       'cg-settled')$q$,
  'Loan part requires a credit customer');

-- 3.5e: the well-formed MIXED sale still books.
SELECT pg_temp.expect_true('3.5e valid MIXED sale books',
  (public.pos_create_sale(
     '66666666-6666-6666-6666-666666666666', 'cg-owner', 'fp-cg1',
     'cg-shift', 'CG-R-6',
     jsonb_build_array(jsonb_build_object(
       'id', 'cg-li-6', 'product_id', 'MANUAL', 'product_name_snapshot', 'Beans',
       'quantity_text', '1', 'unit_price_snapshot_minor_units', 3000,
       'line_total_minor_units', 3000)),
     'MIXED', 0, 2000, NULL, 'cg-sale-6',
     jsonb_build_array(
       jsonb_build_object('id', 'cg-pay-6a', 'method', 'CASH',
                          'amount_minor_units', 2000),
       jsonb_build_object('id', 'cg-pay-6b', 'method', 'LOAN',
                          'amount_minor_units', 1000)),
     'cg-debtor'))->>'total_minor_units' = '3000',
  'cash+bank+loan allocation accepted');

-- ================================================================= 3.6 ====
-- created_by comes from the resolved actor, never from the payload.

SELECT pg_temp.stage(
  '66666666-6666-6666-6666-666666666666', 'credit_repayment', 'cg-rep-1',
  jsonb_build_object('repayment', jsonb_build_object(
    'id', 'cg-rep-1', 'customer_id', 'cg-debtor',
    'cash_minor_units', 1000, 'bank_minor_units', 0,
    'note', 'first instalment', 'shift_id', 'cg-shift',
    'created_by', 'cg-owner',
    'created_at', now()::text)),
  pg_temp.grant('cash'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('3.6 created_by is the resolved actor',
  pg_temp.verdict('credit_repayment', 'cg-rep-1') = 'APPLIED:'
  AND (SELECT created_by FROM public.credit_repayments
        WHERE customer_id = '66666666-6666-6666-6666-666666666666'
          AND id = 'cg-rep-1') = 'cg-cash',
  COALESCE((SELECT created_by FROM public.credit_repayments
             WHERE customer_id = '66666666-6666-6666-6666-666666666666'
               AND id = 'cg-rep-1'), 'missing'));

-- 3.6b: the repayment is re-homed onto the server's open shift, so the
-- drawer sees the collection even when the device named another shift.
SELECT pg_temp.expect_true('3.6b repayment rides the server shift',
  (SELECT shift_id FROM public.credit_repayments
    WHERE customer_id = '66666666-6666-6666-6666-666666666666'
      AND id = 'cg-rep-1') = 'cg-shift',
  COALESCE((SELECT shift_id FROM public.credit_repayments
             WHERE customer_id = '66666666-6666-6666-6666-666666666666'
               AND id = 'cg-rep-1'), 'missing'));

-- 3.6c: a cash repayment with no open shift opens one (the same rule a cash
-- sale follows) and lands on it, rather than writing a drawer leg nobody owns.
-- The RPC is called in its own statement: SQL does not promise to evaluate the
-- assertions below after the function call if they share one SELECT.
UPDATE public.shifts SET status = 'CLOSED', closed_at = now()
 WHERE customer_id = '66666666-6666-6666-6666-666666666666' AND id = 'cg-shift';
SELECT (public.pos_record_credit_repayment(
     '66666666-6666-6666-6666-666666666666',
     jsonb_build_object(
       'id', 'cg-rep-noshift', 'customer_id', 'cg-debtor',
       'cash_minor_units', 100, 'bank_minor_units', 0,
       'created_by', 'cg-owner'))->>'duplicate')::boolean = false AS c_ok \gset
SELECT pg_temp.expect_true('3.6c cash repayment opens a shift when none is open',
  :'c_ok'::boolean
  AND (SELECT count(*) FROM public.shifts
        WHERE customer_id = '66666666-6666-6666-6666-666666666666'
          AND status = 'OPEN') = 1
  AND (SELECT shift_id FROM public.credit_repayments
        WHERE customer_id = '66666666-6666-6666-6666-666666666666'
          AND id = 'cg-rep-noshift') IS NOT NULL,
  'exactly one open shift, and the collection points at it');

-- 3.6d: a bank-only repayment still works with no shift at all.
UPDATE public.shifts SET status = 'CLOSED', closed_at = now()
 WHERE customer_id = '66666666-6666-6666-6666-666666666666' AND status = 'OPEN';
SELECT (public.pos_record_credit_repayment(
     '66666666-6666-6666-6666-666666666666',
     jsonb_build_object(
       'id', 'cg-rep-bank', 'customer_id', 'cg-debtor',
       'cash_minor_units', 0, 'bank_minor_units', 200,
       'created_by', 'cg-owner'))->>'duplicate')::boolean = false AS d_ok \gset
SELECT pg_temp.expect_true('3.6d bank-only repayment needs no shift',
  :'d_ok'::boolean
  AND (SELECT shift_id FROM public.credit_repayments
        WHERE customer_id = '66666666-6666-6666-6666-666666666666'
          AND id = 'cg-rep-bank') IS NULL
  AND (SELECT count(*) FROM public.shifts
        WHERE customer_id = '66666666-6666-6666-6666-666666666666'
          AND status = 'OPEN') = 0,
  'bank transfer has no drawer leg and opens nothing');

INSERT INTO shifts (id, customer_id, cashier_id, status, opening_cash_minor_units,
                    device_id, opened_at)
VALUES ('cg-shift-2', '66666666-6666-6666-6666-666666666666', 'cg-owner',
        'OPEN', 0, 'fp-cg1', now());

-- ================================================================= 3.7 ====
-- A void must never leave a credit customer owing less than zero.

-- Debtor now owes 5000 (sale 1) + 1000 (sale 6's loan part) = 6000 in debt,
-- against 1000 + 100 + 200 = 1300 collected, so 4700 outstanding.
SELECT pg_temp.expect_true('3.7 setup: debtor outstanding is 4700',
  (SELECT outstanding_minor_units FROM public.pos_credit_customer_balances(
     '66666666-6666-6666-6666-666666666666')
    WHERE pos_customer_id = 'cg-debtor') = 4700,
  'derived balance');

-- 3.7a (owner decision 2026-12-13): voiding the loan
-- sale is no longer refused; it would refund what was repaid beyond the
-- surviving debt. Surviving debt = 1000 (sale 6), repaid = 1300 -> 300.
SELECT pg_temp.expect_true('3.7a refund amount is quoted before the void',
  public.pos_void_refund_amount(
    '66666666-6666-6666-6666-666666666666', 'cg-sale-1') = 300
  AND public.pos_void_refund_amount(
    '66666666-6666-6666-6666-666666666666', 'no-such-sale') = 0,
  'refund quote');

-- 3.7b: a staged void_request for the same sale is accepted; the refund is
-- settled when the owner approves it.
SELECT pg_temp.stage(
  '66666666-6666-6666-6666-666666666666', 'void_request', 'cg-vr-1',
  jsonb_build_object('void_request', jsonb_build_object(
    'sale_id', 'cg-sale-1', 'reason', 'customer returned goods',
    'created_at', now()::text)),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('3.7b sync accepts the void request',
  pg_temp.verdict('void_request', 'cg-vr-1') LIKE 'APPLIED%'
  AND EXISTS (SELECT 1 FROM public.void_requests
    WHERE customer_id = '66666666-6666-6666-6666-666666666666'
      AND id = 'cg-vr-1' AND status = 'PENDING'),
  pg_temp.verdict('void_request', 'cg-vr-1'));

-- 3.7b2: a device can never push a refund (negative) repayment itself.
SELECT pg_temp.stage(
  '66666666-6666-6666-6666-666666666666', 'credit_repayment', 'refund:forged',
  jsonb_build_object('repayment', jsonb_build_object(
    'id', 'refund:forged', 'customer_id', 'cg-debtor',
    'cash_minor_units', -500, 'bank_minor_units', 0,
    'created_at', now()::text)),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('3.7b2 sync refuses a pushed refund',
  pg_temp.verdict('credit_repayment', 'refund:forged') LIKE 'REJECTED:%'
  AND NOT EXISTS (SELECT 1 FROM public.credit_repayments
    WHERE customer_id = '66666666-6666-6666-6666-666666666666'
      AND id = 'refund:forged'),
  pg_temp.verdict('credit_repayment', 'refund:forged'));

-- 3.7c: a sale with no loan part is unaffected. cg-sale-6 is MIXED with a
-- 1000 loan part, so it is itself protected; book a pure cash sale and void it.
SELECT public.pos_create_sale(
  '66666666-6666-6666-6666-666666666666', 'cg-owner', 'fp-cg1',
  (SELECT id FROM public.shifts
    WHERE customer_id = '66666666-6666-6666-6666-666666666666'
      AND status = 'OPEN' LIMIT 1),
  'CG-R-7',
  jsonb_build_array(jsonb_build_object(
    'id', 'cg-li-7', 'product_id', 'MANUAL', 'product_name_snapshot', 'Soap',
    'quantity_text', '1', 'unit_price_snapshot_minor_units', 700,
    'line_total_minor_units', 700)),
  'CASH', 0, 700, NULL, 'cg-sale-7') AS cash_sale_ok \gset
SELECT public.pos_void_sale(
  '66666666-6666-6666-6666-666666666666', 'cg-owner', 'cg-sale-7',
  'till error');
SELECT pg_temp.expect_true('3.7c cash sale still voids',
  :'cash_sale_ok'::jsonb->>'total_minor_units' = '700'
  AND (SELECT status FROM public.sales
        WHERE customer_id = '66666666-6666-6666-6666-666666666666'
          AND id = 'cg-sale-7') = 'VOIDED',
  'cash sale voided');

-- 3.7d: a MIXED sale with a loan part may still be voided while the customer
-- stays in debt — the guard is about the balance going negative, not about the
-- sale having a loan leg.
SELECT public.pos_void_sale(
  '66666666-6666-6666-6666-666666666666', 'cg-owner', 'cg-sale-6',
  'customer returned goods');
SELECT pg_temp.expect_true('3.7d mixed sale voids while debt remains',
  (SELECT status FROM public.sales
    WHERE customer_id = '66666666-6666-6666-6666-666666666666'
      AND id = 'cg-sale-6') = 'VOIDED'
  AND (SELECT outstanding_minor_units FROM public.pos_credit_customer_balances(
        '66666666-6666-6666-6666-666666666666')
        WHERE pos_customer_id = 'cg-debtor') = 3700,
  'debt dropped from 4700 to 3700, still positive');

-- 3.7e: now that sale 6 is gone, sale 1's 5000 loan is the only debt, and
-- 1300 has been repaid, so voiding it is still allowed (1300 <= 0 is false
-- only when repayments exceed surviving debt — here surviving debt is 0).
-- Repay the rest first, then the void must be refused.
SELECT public.pos_record_credit_repayment(
  '66666666-6666-6666-6666-666666666666',
  jsonb_build_object(
    'id', 'cg-rep-settle', 'customer_id', 'cg-debtor',
    'cash_minor_units', 0, 'bank_minor_units', 3700,
    'created_by', 'cg-owner'));
SELECT pg_temp.expect_true('3.7e setup: debtor is settled',
  (SELECT outstanding_minor_units FROM public.pos_credit_customer_balances(
     '66666666-6666-6666-6666-666666666666')
    WHERE pos_customer_id = 'cg-debtor') = 0,
  'zero outstanding');

-- 3.7e: voiding the settled sale refunds everything the customer paid
-- (5000: surviving debt is 0), on the owner's open shift, and the balance
-- returns to zero instead of going negative.
SELECT pg_temp.expect_error('3.7e the owner has to say how it goes back',
  $q$SELECT public.pos_void_sale(
       '66666666-6666-6666-6666-666666666666', 'cg-owner', 'cg-sale-1',
       'wrong entry')$q$,
  'REFUND_REQUIRED: 5000');
SELECT pg_temp.expect_error('cash back needs cash in the Register',
  $q$SELECT public.pos_void_sale(
       '66666666-6666-6666-6666-666666666666', 'cg-owner', 'cg-sale-1',
       'wrong entry', '{"method":"CASH"}')$q$,
  'Not enough cash in the Register. It holds 11 Br.');
SELECT public.pos_add_cash_movement('66666666-6666-6666-6666-666666666666', 'cg-owner',
  'cg-shift-2', 'DEPOSIT', 5000, 'change', NULL, 'cg-mv-in');
SELECT public.pos_void_sale(
  '66666666-6666-6666-6666-666666666666', 'cg-owner', 'cg-sale-1',
  'wrong entry', '{"method":"CASH"}');
SELECT pg_temp.expect_true('3.7e void refunds what was repaid',
  (SELECT status FROM public.sales
    WHERE customer_id = '66666666-6666-6666-6666-666666666666'
      AND id = 'cg-sale-1') = 'VOIDED'
  AND (SELECT cash_minor_units FROM public.credit_repayments
        WHERE customer_id = '66666666-6666-6666-6666-666666666666'
          AND id = 'refund:cg-sale-1') = -5000
  AND (SELECT shift_id FROM public.credit_repayments
        WHERE customer_id = '66666666-6666-6666-6666-666666666666'
          AND id = 'refund:cg-sale-1') = 'cg-shift-2'
  AND (SELECT outstanding_minor_units FROM public.pos_credit_customer_balances(
        '66666666-6666-6666-6666-666666666666')
        WHERE pos_customer_id = 'cg-debtor') = 0,
  'refund row -5000 on the open shift, balance back to 0');

SELECT pg_temp.expect_error('3.7e a second void cannot refund twice',
  $q$SELECT public.pos_void_sale(
       '66666666-6666-6666-6666-666666666666', 'cg-owner', 'cg-sale-1',
       'again')$q$,
  '');
SELECT pg_temp.expect_true('3.7e still exactly one refund',
  (SELECT count(*) FROM public.credit_repayments
    WHERE customer_id = '66666666-6666-6666-6666-666666666666'
      AND id LIKE 'refund:%') = 1,
  'one refund row');

-- ================================================================= 3.4 ====
-- Debt collected at the till is money in the drawer. A shift that took a
-- cash collection and a bank collection must report them in its takings and
-- in its expected cash, exactly as the native engine already does
-- (sqflite_shift_repository: expected = opening + cash + credit_cash
--  + deposits - withdrawals - refunds).

-- The debtor is settled at this point (3.7e), so start a fresh customer for
-- the drawer test to keep the arithmetic independent of the void section.
INSERT INTO pos_customers (id, customer_id, name, created_at, updated_at)
VALUES ('cg-drawer', '66666666-6666-6666-6666-666666666666', 'Drawer',
        now() - interval '1 day', now() - interval '1 day')
ON CONFLICT (customer_id, id) DO UPDATE SET
  name = EXCLUDED.name, deleted_at = NULL, updated_at = EXCLUDED.updated_at;

-- A dedicated shift with a non-zero float, so the opening term is exercised.
UPDATE public.shifts SET status = 'CLOSED', closed_at = now()
 WHERE customer_id = '66666666-6666-6666-6666-666666666666' AND status = 'OPEN';
INSERT INTO shifts (id, customer_id, cashier_id, status, opening_cash_minor_units,
                    device_id, opened_at)
VALUES ('cg-shift-drawer', '66666666-6666-6666-6666-666666666666', 'cg-owner',
        'OPEN', 1000, 'fp-cg1', now())
ON CONFLICT (customer_id, id) DO UPDATE SET
  status = 'OPEN', closed_at = NULL, closing_cash_minor_units = NULL,
  expected_cash_minor_units = NULL, opening_cash_minor_units = 1000;

-- One sale on that shift: 1500 cash + 500 bank + 1200 loan = 3200 MIXED, so
-- the takings baseline is known before any collection is added. The loan part
-- is what the collections below repay: 700 here, leaving 500 for 3.4e.
SELECT public.pos_create_sale(
  '66666666-6666-6666-6666-666666666666', 'cg-owner', 'fp-cg1',
  'cg-shift-drawer', 'CG-R-8',
  jsonb_build_array(jsonb_build_object(
    'id', 'cg-li-8', 'product_id', 'MANUAL', 'product_name_snapshot', 'Flour',
    'quantity_text', '1', 'unit_price_snapshot_minor_units', 3200,
    'line_total_minor_units', 3200)),
  'MIXED', 0, 2000, NULL, 'cg-sale-8',
  jsonb_build_array(
    jsonb_build_object('id', 'cg-pay-8a', 'method', 'CASH',
                       'amount_minor_units', 1500),
    jsonb_build_object('id', 'cg-pay-8b', 'method', 'BANK',
                       'amount_minor_units', 500),
    jsonb_build_object('id', 'cg-pay-8c', 'method', 'LOAN',
                       'amount_minor_units', 1200)),
  'cg-drawer') AS drawer_sale_ok \gset

-- Then a collection on the same shift: 400 cash, 300 bank.
SELECT (public.pos_record_credit_repayment(
     '66666666-6666-6666-6666-666666666666',
     jsonb_build_object(
       'id', 'cg-rep-drawer', 'customer_id', 'cg-drawer',
       'cash_minor_units', 400, 'bank_minor_units', 300,
       'created_by', 'cg-owner'))->>'duplicate')::boolean = false AS drawer_rep_ok \gset

SELECT pg_temp.expect_true('3.4 setup: sale and collection are on one shift',
  :'drawer_sale_ok'::jsonb->>'total_minor_units' = '3200'
  AND :'drawer_rep_ok'::boolean
  AND (SELECT shift_id FROM public.credit_repayments
        WHERE customer_id = '66666666-6666-6666-6666-666666666666'
          AND id = 'cg-rep-drawer') = 'cg-shift-drawer',
  'both rows point at cg-shift-drawer');

-- 3.4a: expected cash = 1000 float + 1500 sale cash + 400 collected cash.
SELECT pg_temp.expect_true('3.4a expected cash includes the collection',
  public.pos_expected_cash(
    '66666666-6666-6666-6666-666666666666', 'cg-shift-drawer') = 2900,
  'got ' || public.pos_expected_cash(
    '66666666-6666-6666-6666-666666666666', 'cg-shift-drawer') || ', want 2900');

-- 3.4b: the summary reports both collection legs, and folds them into takings.
SELECT (public.pos_shift_summary(
    '66666666-6666-6666-6666-666666666666', 'cg-shift-drawer')) AS drawer_summary \gset
SELECT pg_temp.expect_true('3.4b summary cash_sales includes collected cash',
  (:'drawer_summary'::jsonb->>'cash_sales')::bigint = 1900,
  'cash_sales=' || (:'drawer_summary'::jsonb->>'cash_sales') || ', want 1900');
SELECT pg_temp.expect_true('3.4b summary bank_sales includes collected bank',
  (:'drawer_summary'::jsonb->>'bank_sales')::bigint = 800,
  'bank_sales=' || (:'drawer_summary'::jsonb->>'bank_sales') || ', want 800');
SELECT pg_temp.expect_true('3.4b summary reports the collection legs separately',
  (:'drawer_summary'::jsonb->>'credit_cash')::bigint = 400
  AND (:'drawer_summary'::jsonb->>'credit_bank')::bigint = 300,
  'credit_cash=' || COALESCE(:'drawer_summary'::jsonb->>'credit_cash', 'null')
  || ' credit_bank=' || COALESCE(:'drawer_summary'::jsonb->>'credit_bank', 'null'));
SELECT pg_temp.expect_true('3.4b summary expected_cash matches pos_expected_cash',
  (:'drawer_summary'::jsonb->>'expected_cash')::bigint = 2900,
  'expected_cash=' || COALESCE(:'drawer_summary'::jsonb->>'expected_cash', 'null'));

-- 3.4c: the interval counters agree with the summary for a window that covers
-- the whole shift.
SELECT (public.pos_shift_counters(
    '66666666-6666-6666-6666-666666666666', 'cg-shift-drawer',
    now() - interval '1 hour', now() + interval '1 hour')) AS drawer_counters \gset
SELECT pg_temp.expect_true('3.4c counters match the summary takings',
  (:'drawer_counters'::jsonb->>'cash_sales')::bigint
    = (:'drawer_summary'::jsonb->>'cash_sales')::bigint
  AND (:'drawer_counters'::jsonb->>'bank_sales')::bigint
    = (:'drawer_summary'::jsonb->>'bank_sales')::bigint,
  'counters=' || :'drawer_counters'::text);

-- 3.4d: closing the shift stores the same expected figure it reported.
SELECT public.pos_close_shift_unchecked(
  '66666666-6666-6666-6666-666666666666', 'cg-owner', 'cg-shift-drawer',
  2900) AS drawer_close_expected \gset
SELECT pg_temp.expect_true('3.4d close stores the drawer expected cash',
  :'drawer_close_expected'::bigint = 2900
  AND (SELECT expected_cash_minor_units FROM public.shifts
        WHERE customer_id = '66666666-6666-6666-6666-666666666666'
          AND id = 'cg-shift-drawer') = 2900
  AND (SELECT status FROM public.shifts
        WHERE customer_id = '66666666-6666-6666-6666-666666666666'
          AND id = 'cg-shift-drawer') = 'CLOSED',
  'stored expected=' || COALESCE((SELECT expected_cash_minor_units::text
    FROM public.shifts
    WHERE customer_id = '66666666-6666-6666-6666-666666666666'
      AND id = 'cg-shift-drawer'), 'null') || ', want 2900');

-- 3.4e: a collection on another shift stays there. The customer owed 1200 and
-- 700 of it was collected here, so 500 is left; collect 400 of it elsewhere so
-- 100 remains for the demo case below.
INSERT INTO shifts (id, customer_id, cashier_id, status, opening_cash_minor_units,
                    device_id, opened_at)
VALUES ('cg-shift-other', '66666666-6666-6666-6666-666666666666', 'cg-owner',
        'OPEN', 0, 'fp-cg1', now())
ON CONFLICT (customer_id, id) DO UPDATE SET
  status = 'OPEN', closed_at = NULL, opening_cash_minor_units = 0;
SELECT (public.pos_record_credit_repayment(
     '66666666-6666-6666-6666-666666666666',
     jsonb_build_object(
       'id', 'cg-rep-other', 'customer_id', 'cg-drawer',
       'cash_minor_units', 400, 'bank_minor_units', 0,
       'created_by', 'cg-owner'))->>'duplicate')::boolean = false AS other_rep_ok \gset
SELECT pg_temp.expect_true('3.4e a collection on another shift stays there',
  :'other_rep_ok'::boolean
  AND public.pos_expected_cash(
        '66666666-6666-6666-6666-666666666666', 'cg-shift-drawer') = 2900
  AND public.pos_expected_cash(
        '66666666-6666-6666-6666-666666666666', 'cg-shift-other') = 400,
  'closed shift unchanged at 2900, other shift at '
  || public.pos_expected_cash(
       '66666666-6666-6666-6666-666666666666', 'cg-shift-other'));

-- ================================================================= 3.2 ====
-- A customer is mutable master data, so the newest payload wins — but
-- only when it is genuinely newer. A replayed older push must not undo a newer
-- edit, and the actor must hold the "pos" feature.

INSERT INTO pos_customers (id, customer_id, name, phone, created_at, updated_at)
VALUES ('cg-stale', '66666666-6666-6666-6666-666666666666', 'Original name',
        '000', now() - interval '3 days', now() - interval '1 day')
ON CONFLICT (customer_id, id) DO UPDATE SET
  name = 'Original name', phone = '000', deleted_at = NULL,
  updated_at = now() - interval '1 day';

-- 3.2a: an OLDER payload is ignored — neither the name nor updated_at moves.
SELECT pg_temp.stage(
  '66666666-6666-6666-6666-666666666666', 'pos_customer', 'cg-stale',
  jsonb_build_object('customer', jsonb_build_object(
    'id', 'cg-stale', 'name', 'Stale edit', 'phone', '111',
    'updated_at', (now() - interval '2 days')::text)),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('3.2a an older customer payload is ignored',
  (SELECT name FROM public.pos_customers
    WHERE customer_id = '66666666-6666-6666-6666-666666666666'
      AND id = 'cg-stale') = 'Original name',
  'name=' || COALESCE((SELECT name FROM public.pos_customers
    WHERE customer_id = '66666666-6666-6666-6666-666666666666'
      AND id = 'cg-stale'), 'missing'));

-- 3.2b: a NEWER payload is applied.
SELECT pg_temp.stage(
  '66666666-6666-6666-6666-666666666666', 'pos_customer', 'cg-stale',
  jsonb_build_object('customer', jsonb_build_object(
    'id', 'cg-stale', 'name', 'Newer edit', 'phone', '222',
    'updated_at', (now() + interval '1 hour')::text)),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('3.2b a newer customer payload is applied',
  pg_temp.verdict('pos_customer', 'cg-stale') = 'APPLIED:'
  AND (SELECT name FROM public.pos_customers
        WHERE customer_id = '66666666-6666-6666-6666-666666666666'
          AND id = 'cg-stale') = 'Newer edit'
  AND (SELECT phone FROM public.pos_customers
        WHERE customer_id = '66666666-6666-6666-6666-666666666666'
          AND id = 'cg-stale') = '222',
  pg_temp.verdict('pos_customer', 'cg-stale'));

-- 3.2c: an actor without the "pos" feature is refused, whatever the payload
-- says. A grant is minted for a user whose permissions exclude "pos".
INSERT INTO pos_users
  (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
VALUES ('cg-nopos', '66666666-6666-6666-6666-666666666666', 'cgnopos',
        'CASHIER', 's', 'h-cg-nopos', true, '["history"]'::jsonb)
ON CONFLICT (customer_id, id) DO UPDATE SET
  active = true, permissions = '["history"]'::jsonb;
INSERT INTO cg_grants (label, token)
SELECT 'nopos', (public.pos_issue_actor_grant(
  '66666666-6666-6666-6666-666666666666', 'cg-nopos', 'fp-cg1', 3600)->>'grant')
ON CONFLICT (label) DO UPDATE SET token = EXCLUDED.token;

SELECT pg_temp.stage(
  '66666666-6666-6666-6666-666666666666', 'pos_customer', 'cg-stale',
  jsonb_build_object('customer', jsonb_build_object(
    'id', 'cg-stale', 'name', 'Unauthorised edit', 'phone', '333',
    'updated_at', (now() + interval '2 hours')::text)),
  pg_temp.grant('nopos'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('3.2c an actor without pos cannot edit a customer',
  pg_temp.verdict('pos_customer', 'cg-stale') LIKE 'REJECTED:%'
  AND (SELECT name FROM public.pos_customers
        WHERE customer_id = '66666666-6666-6666-6666-666666666666'
          AND id = 'cg-stale') = 'Newer edit',
  pg_temp.verdict('pos_customer', 'cg-stale'));

-- 3.2d: a tie keeps the stored row (strictly-newer rule, not "at least as new").
SELECT pg_temp.stage(
  '66666666-6666-6666-6666-666666666666', 'pos_customer', 'cg-stale',
  jsonb_build_object('customer', jsonb_build_object(
    'id', 'cg-stale', 'name', 'Tie edit', 'phone', '444',
    'updated_at', (SELECT updated_at::text FROM public.pos_customers
                    WHERE customer_id = '66666666-6666-6666-6666-666666666666'
                      AND id = 'cg-stale'))),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('3.2d a same-instant payload keeps the stored row',
  (SELECT name FROM public.pos_customers
    WHERE customer_id = '66666666-6666-6666-6666-666666666666'
      AND id = 'cg-stale') = 'Newer edit',
  'name=' || COALESCE((SELECT name FROM public.pos_customers
    WHERE customer_id = '66666666-6666-6666-6666-666666666666'
      AND id = 'cg-stale'), 'missing'));

-- 3.4f: a collection taken by the training account is practice money. It must
-- not enter the real drawer and must not pay down a real debt. cg-drawer owed
-- 1200, 700 + 400 is really collected, so 100 is genuinely outstanding.
INSERT INTO pos_users
  (id, customer_id, username, role, pw_salt, pw_hash, active, permissions,
   is_demo)
VALUES ('cg-demo', '66666666-6666-6666-6666-666666666666', 'cgdemo', 'CASHIER',
        's', 'h-cg-demo', true, '{"pos": true, "register": true}'::jsonb, true)
ON CONFLICT (customer_id, id) DO UPDATE SET
  active = true, is_demo = true,
  permissions = '{"pos": true, "register": true}'::jsonb;

-- The demo collection goes on the open second shift, so it is visible to the
-- drawer query and would be counted if the exclusion were missing.
SELECT (public.pos_record_credit_repayment(
     '66666666-6666-6666-6666-666666666666',
     jsonb_build_object(
       'id', 'cg-rep-demo', 'customer_id', 'cg-drawer',
       'cash_minor_units', 60, 'bank_minor_units', 40,
       'created_by', 'cg-demo'))->>'duplicate')::boolean = false AS demo_rep_ok \gset
SELECT pg_temp.expect_true('3.4f a demo collection is not in the drawer',
  :'demo_rep_ok'::boolean
  AND (SELECT shift_id FROM public.credit_repayments
        WHERE customer_id = '66666666-6666-6666-6666-666666666666'
          AND id = 'cg-rep-demo') IS NOT NULL
  AND public.pos_expected_cash(
        '66666666-6666-6666-6666-666666666666', 'cg-shift-other') = 400,
  'shift still expects 400, not 460: '
  || public.pos_expected_cash(
       '66666666-6666-6666-6666-666666666666', 'cg-shift-other'));

SELECT pg_temp.expect_true('3.4f a demo collection settles no real debt',
  (SELECT outstanding_minor_units FROM public.pos_credit_customer_balances(
     '66666666-6666-6666-6666-666666666666')
    WHERE pos_customer_id = 'cg-drawer') = 100,
  'outstanding still 100 after the 400 real collection; the demo 100 is ignored');

SELECT pg_temp.expect_true('3.4f a demo collection is not in bank takings',
  (public.pos_shift_summary(
     '66666666-6666-6666-6666-666666666666', 'cg-shift-other')
   ->>'credit_bank')::bigint = 0,
  'credit_bank=' || (public.pos_shift_summary(
     '66666666-6666-6666-6666-666666666666', 'cg-shift-other')
   ->>'credit_bank'));

-- --------------------------------------------------------------- clean --
-- ROLLBACK, not COMMIT: the older gates in this directory delete customers
-- wholesale and would trip over our fixture rows. Everything this file needs
-- is seeded above, inside the transaction, so nothing has to survive it.
ROLLBACK;
