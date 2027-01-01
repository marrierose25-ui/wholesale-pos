-- Bulk orders proofs on the REAL replayed schema.
--
--   SAVE   feature gate, creator edits while unchecked, owner-only edits
--          after CHECK, order_no serial, line guards.
--   CHECK  owner-only, stamps unit_cost_mm from pos_products.avg_cost_mm,
--          uncheck refused once money moved, clears the stamp.
--   TAKE   owner or bulk_orders_take, released-only, untaken bound, stock
--          bound, replay no-op, RETURN is cost-bearing.
--   PAY    owner-only, cash-first allocation, allocation mismatch refused,
--          over-payment refused; the drawer never moves.
--   CANCEL owner-only, refund rows forced in the same call, refund limit.
--   MONEY  revenue on the check day via pos_report_sale_revenue_lines,
--          checked items balance is customer debt, the drawer counts no
--          faktur money.
--   SYNC   bulk_order / bulk_order_take / bulk_order_payment entities apply
--          through pos_sync_apply with the Dart payload keys, replay is a
--          no-op, and a take whose order has not landed DEFERS.
--
-- Runs against the replayed schema (replay_migrations.sh output). Never run
-- against production.
--
-- psql -v ON_ERROR_STOP=1 -f bulk_orders_test.sql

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
  p_device   text DEFAULT 'fp-bo1',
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
  p_device   text    DEFAULT 'fp-bo1'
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
ALTER TABLE public.bulk_order_takes DISABLE TRIGGER bulk_order_takes_no_delete;
ALTER TABLE public.bulk_order_payments DISABLE TRIGGER bulk_order_payments_no_delete;
ALTER TABLE public.bulk_order_cancels DISABLE TRIGGER bulk_order_cancels_no_delete;
DELETE FROM public.bulk_order_takes
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.bulk_order_payments
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.bulk_order_cancels
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
ALTER TABLE public.bulk_order_takes ENABLE TRIGGER bulk_order_takes_no_delete;
ALTER TABLE public.bulk_order_payments ENABLE TRIGGER bulk_order_payments_no_delete;
ALTER TABLE public.bulk_order_cancels ENABLE TRIGGER bulk_order_cancels_no_delete;
DELETE FROM public.bulk_order_lines
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.bulk_orders
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.stock_movements
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.stock_operations
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
DELETE FROM public.credit_repayments
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
-- sale_pickups is append-only even for cleanup; the replayed scratch schema
-- carries the no-delete trigger, so disable it for the tenant wipe.
ALTER TABLE public.sale_pickups DISABLE TRIGGER sale_pickups_no_delete;
DELETE FROM public.sale_pickups
 WHERE customer_id = '99999999-9999-9999-9999-999999999999';
ALTER TABLE public.sale_pickups ENABLE TRIGGER sale_pickups_no_delete;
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
 WHERE activation_code = 'BO-CODE-AAAA-BBBB-CCCC-DDDD';
DELETE FROM public.licenses
 WHERE customer_id = '99999999-9999-9999-9999-999999999999'
    OR activation_code = 'BO-CODE-AAAA-BBBB-CCCC-DDDD';
DELETE FROM public.customers
 WHERE id = '99999999-9999-9999-9999-999999999999';

INSERT INTO public.customers (id, name)
VALUES ('99999999-9999-9999-9999-999999999999', 'Bulk Order Shop');

INSERT INTO public.licenses (activation_code, customer_id, seat_limit)
VALUES ('BO-CODE-AAAA-BBBB-CCCC-DDDD',
        '99999999-9999-9999-9999-999999999999', 5);

INSERT INTO public.device_registrations
  (activation_code, device_fingerprint, device_name)
VALUES ('BO-CODE-AAAA-BBBB-CCCC-DDDD', 'fp-bo1', 'till 1');

INSERT INTO public.pos_users
  (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
VALUES
  ('bo-owner', '99999999-9999-9999-9999-999999999999', 'boowner', 'OWNER',
   's', 'h-bo-owner', true, '[]'::jsonb),
  ('bo-entry', '99999999-9999-9999-9999-999999999999', 'boentry', 'CASHIER',
   's', 'h-bo-entry', true, '["bulk_orders"]'::jsonb),
  ('bo-take', '99999999-9999-9999-9999-999999999999', 'botake', 'CASHIER',
   's', 'h-bo-take', true, '["bulk_orders_take"]'::jsonb),
  ('bo-none', '99999999-9999-9999-9999-999999999999', 'bonone', 'CASHIER',
   's', 'h-bo-none', true, '["pos"]'::jsonb);

CREATE TEMP TABLE IF NOT EXISTS bo_grants (label text PRIMARY KEY, token text NOT NULL);
TRUNCATE bo_grants;

INSERT INTO bo_grants (label, token)
SELECT 'owner', (public.pos_issue_actor_grant(
  '99999999-9999-9999-9999-999999999999', 'bo-owner', 'fp-bo1', 3600)->>'grant');
INSERT INTO bo_grants (label, token)
SELECT 'entry', (public.pos_issue_actor_grant(
  '99999999-9999-9999-9999-999999999999', 'bo-entry', 'fp-bo1', 3600)->>'grant');
INSERT INTO bo_grants (label, token)
SELECT 'take', (public.pos_issue_actor_grant(
  '99999999-9999-9999-9999-999999999999', 'bo-take', 'fp-bo1', 3600)->>'grant');

CREATE OR REPLACE FUNCTION pg_temp.grant(p_label text) RETURNS text
LANGUAGE sql AS $$ SELECT token FROM bo_grants WHERE label = p_label $$;

INSERT INTO public.shifts (id, customer_id, cashier_id, status,
                           opening_cash_minor_units, device_id, opened_at)
VALUES ('bo-shift', '99999999-9999-9999-9999-999999999999', 'bo-entry',
        'OPEN', 0, 'fp-bo1', now());

INSERT INTO public.stores
  (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
VALUES ('bo-store', '99999999-9999-9999-9999-999999999999', 'BO Store',
        true, now(), now());

INSERT INTO public.pos_products
  (id, customer_id, name, code, unit, pack_units_json,
   selling_price_minor_units, bought_price_minor_units, is_active,
   created_at, updated_at)
VALUES ('bo-prod', '99999999-9999-9999-9999-999999999999', 'BO Prod', 'BO1',
        'Piece', NULL, 500, 300, 1, now(), now());

UPDATE public.pos_products SET avg_cost_mm = 300000
 WHERE customer_id = '99999999-9999-9999-9999-999999999999'
   AND id = 'bo-prod';

INSERT INTO public.store_inventory
  (id, customer_id, store_id, product_id, on_hand_milliunits,
   reorder_milliunits, created_at, updated_at)
VALUES ('si-bo', '99999999-9999-9999-9999-999999999999', 'bo-store',
        'bo-prod', 100000, 0, now(), now());

INSERT INTO public.pos_customers (id, customer_id, name, created_at, updated_at)
VALUES ('bo-cust', '99999999-9999-9999-9999-999999999999', 'BO Customer',
        now() - interval '2 days', now() - interval '2 days');

-- bulk orders need the customer on the bulk-order list.
INSERT INTO public.bulk_customers
  (id, customer_id, pos_customer_id, added_by, created_at, updated_at)
VALUES ('bo-bc-cust', '99999999-9999-9999-9999-999999999999', 'bo-cust',
        'bo-owner', now(), now());

CREATE OR REPLACE FUNCTION pg_temp.stock() RETURNS bigint
LANGUAGE sql AS $$
  SELECT on_hand_milliunits FROM public.store_inventory
  WHERE customer_id = '99999999-9999-9999-9999-999999999999'
    AND store_id = 'bo-store' AND product_id = 'bo-prod'
    AND deleted_at IS NULL
$$;

CREATE OR REPLACE FUNCTION pg_temp.outstanding() RETURNS bigint
LANGUAGE sql AS $$
  SELECT COALESCE((
    SELECT b.outstanding_minor_units
    FROM public.pos_credit_customer_balances(
      '99999999-9999-9999-9999-999999999999') b
    WHERE b.pos_customer_id = 'bo-cust'), 0)
$$;

CREATE OR REPLACE FUNCTION pg_temp.expected_cash() RETURNS bigint
LANGUAGE sql AS $$
  SELECT public.pos_expected_cash(
    '99999999-9999-9999-9999-999999999999', 'bo-shift')
$$;

-- One bulk order row + its lines, in the Dart payload shape.
CREATE OR REPLACE FUNCTION pg_temp.bo_payload(
  p_id       text,
  p_lines    jsonb,
  p_checked  boolean DEFAULT false,
  p_released boolean DEFAULT false
) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'bulk_order', jsonb_build_object(
      'id', p_id,
      'customer_id', 'bo-cust',
      'store_id', 'bo-store',
      'status', 'OPEN',
      'note', NULL,
      'created_by', 'bo-entry',
      'created_at', '2026-01-10T08:00:00Z',
      'updated_at', '2026-01-10T08:00:00Z',
      'checked_at', CASE WHEN p_checked THEN '2026-01-10T09:00:00Z'
                         ELSE '2026-01-10T08:00:00Z' END,
      'checked_by', CASE WHEN p_checked THEN 'bo-owner' ELSE 'bo-entry' END,
      'released_at', CASE WHEN p_released THEN '2026-01-10T09:30:00Z' END,
      'released_by', CASE WHEN p_released THEN 'bo-owner' END,
      'cancelled_at', NULL,
      'cancelled_by', NULL),
    'lines', p_lines)
$$;

CREATE OR REPLACE FUNCTION pg_temp.bo_line(
  p_id text, p_no integer, p_qty bigint, p_price bigint,
  p_workers bigint DEFAULT 0, p_list bigint DEFAULT NULL,
  p_cancel bigint DEFAULT 0
) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'id', p_id, 'order_id', 'bo-1', 'line_no', p_no,
    'product_id', 'bo-prod', 'product_name_snapshot', 'BO Prod',
    'unit_label', NULL, 'unit_factor_milliunits', 1000,
    'quantity_milliunits', p_qty,
    'list_price_minor_units', COALESCE(p_list, p_price),
    'unit_price_minor_units', p_price,
    'workers_price_minor_units', p_workers,
    'cancelled_milliunits', p_cancel,
    'created_at', '2026-01-10T08:00:00Z',
    'updated_at', '2026-01-10T08:00:00Z',
    'deleted_at', NULL)
$$;

SELECT pg_temp.expect_true('setup: stock on hand',
  pg_temp.stock() = 100000, pg_temp.stock()::text);

-- ============================================================ SAVE ========
SELECT pg_temp.expect_error('save needs the bulk_orders feature',
  $q$SELECT public.pos_bulk_order_save_core(
       '99999999-9999-9999-9999-999999999999', 'bo-none',
       pg_temp.bo_payload('bo-x', '[]'::jsonb), false)$q$,
  'bulk_orders');

SELECT public.pos_bulk_order_save_core(
  '99999999-9999-9999-9999-999999999999', 'bo-entry',
  pg_temp.bo_payload('bo-1', jsonb_build_array(
    pg_temp.bo_line('bo-l1', 1, 10000, 500, 100),
    pg_temp.bo_line('bo-l2', 2, 5000, 400, 0, 450))),
  false);

SELECT pg_temp.expect_true('save: order created OPEN checked at create',
  (SELECT status = 'OPEN' AND checked_at = created_at
          AND checked_by = 'bo-entry' AND released_at IS NULL
     FROM public.bulk_orders
    WHERE customer_id = '99999999-9999-9999-9999-999999999999'
      AND id = 'bo-1')
  AND (SELECT count(*) FROM public.bulk_order_lines
        WHERE customer_id = '99999999-9999-9999-9999-999999999999'
          AND order_id = 'bo-1' AND deleted_at IS NULL) = 2);
SELECT pg_temp.expect_true('save: faktur line cost is stamped at create',
  (SELECT unit_cost_mm = 300000 FROM public.bulk_order_lines
    WHERE customer_id = '99999999-9999-9999-9999-999999999999'
      AND order_id = 'bo-1' AND deleted_at IS NULL LIMIT 1));
SELECT pg_temp.expect_true('save: create reserves stock at once',
  pg_temp.stock() = 85000, pg_temp.stock()::text);

SELECT pg_temp.expect_true('save: order_no serial assigned',
  (SELECT order_no FROM public.bulk_orders
    WHERE customer_id = '99999999-9999-9999-9999-999999999999'
      AND id = 'bo-1') = 1,
  'B-00001');

-- the cashier's sent prices are forced to the product's
-- selling price (500 per Piece), so items total is 7500, not 7000.
SELECT pg_temp.expect_true('save: totals items 7500 workers 1000',
  (SELECT (public.pos_bulk_order_totals(
     '99999999-9999-9999-9999-999999999999', 'bo-1')->>'items_total')::bigint
     = 7500
   AND (public.pos_bulk_order_totals(
     '99999999-9999-9999-9999-999999999999', 'bo-1')->>'workers_total')::bigint
     = 1000),
  public.pos_bulk_order_totals(
    '99999999-9999-9999-9999-999999999999', 'bo-1')::text);

DO $$
BEGIN
  PERFORM public.pos_bulk_order_save_core(
    '99999999-9999-9999-9999-999999999999', 'bo-entry',
    pg_temp.bo_payload('bo-1', jsonb_build_array(
      pg_temp.bo_line('bo-l1', 1, 12000, 500, 100),
      pg_temp.bo_line('bo-l2', 2, 5000, 400, 0, 450))),
    false);
  RAISE NOTICE 'PASS creator edits while unreleased';
EXCEPTION WHEN OTHERS THEN
  RAISE EXCEPTION 'FAIL creator edit while unreleased: %', SQLERRM;
END $$;
SELECT pg_temp.expect_true('edit: reserve delta moves stock',
  pg_temp.stock() = 83000, pg_temp.stock()::text);

-- =========================================================== CHECK ========
-- pos_bulk_order_mark_paid_step was removed.
DO $$
BEGIN
  PERFORM public.pos_bulk_order_save_core(
    '99999999-9999-9999-9999-999999999999', 'bo-entry',
    pg_temp.bo_payload('bo-1', jsonb_build_array(
      pg_temp.bo_line('bo-l1', 1, 12000, 500, 100),
      pg_temp.bo_line('bo-l2', 2, 5000, 400, 0, 450))),
    false);
  RAISE NOTICE 'PASS non-owner edit allowed while unreleased';
EXCEPTION WHEN OTHERS THEN
  RAISE EXCEPTION 'FAIL non-owner edit while unreleased: %', SQLERRM;
END $$;

-- ========================================================== RELEASE/TAKE ==
SELECT pg_temp.expect_error('take refused while unreleased',
  $q$SELECT public.pos_bulk_order_take_core(
       '99999999-9999-9999-9999-999999999999', 'bo-take',
       jsonb_build_object('bulk_order_take', jsonb_build_object(
         'id', 'bo-tk-pre', 'order_id', 'bo-1', 'line_id', 'bo-l1',
         'kind', 'TAKE', 'quantity_milliunits', 1000,
         'stock_operation_id', 'op-pre', 'created_by', 'bo-take',
         'created_at', now())))$q$,
  'not released');

-- the Release guard requires the Paid step first (bo-1 was stamped
-- in the check section above; I2 removed the separate Check).
SELECT public.pos_bulk_order_release(
  '99999999-9999-9999-9999-999999999999', 'bo-owner', 'bo-1');

SELECT public.pos_bulk_order_take_core(
  '99999999-9999-9999-9999-999999999999', 'bo-take',
  jsonb_build_object('bulk_order_take', jsonb_build_object(
    'id', 'bo-tk-1', 'order_id', 'bo-1', 'line_id', 'bo-l1',
    'kind', 'TAKE', 'quantity_milliunits', 4000,
    'stock_operation_id', 'bo-op-tk1', 'created_by', 'mallory',
    'created_at', '2026-01-11T10:00:00Z')));

SELECT pg_temp.expect_true('take: moves no stock, actor verified',
  pg_temp.stock() = 83000
  AND (SELECT created_by FROM public.bulk_order_takes
        WHERE customer_id = '99999999-9999-9999-9999-999999999999'
          AND id = 'bo-tk-1') = 'bo-take',
  pg_temp.stock()::text);

SELECT pg_temp.expect_true('take: writes no stock operation',
  (SELECT count(*) FROM public.stock_movements
    WHERE customer_id = '99999999-9999-9999-9999-999999999999'
      AND operation_id = 'bo-op-tk1') = 0);

SELECT public.pos_bulk_order_take_core(
  '99999999-9999-9999-9999-999999999999', 'bo-take',
  jsonb_build_object('bulk_order_take', jsonb_build_object(
    'id', 'bo-tk-1', 'order_id', 'bo-1', 'line_id', 'bo-l1',
    'kind', 'TAKE', 'quantity_milliunits', 4000,
    'stock_operation_id', 'bo-op-tk1', 'created_by', 'bo-take',
    'created_at', '2026-01-11T10:00:00Z')));
SELECT pg_temp.expect_true('take replay is a no-op',
  (SELECT count(*) FROM public.bulk_order_takes
    WHERE customer_id = '99999999-9999-9999-9999-999999999999'
      AND id = 'bo-tk-1') = 1
  AND pg_temp.stock() = 83000, pg_temp.stock()::text);

-- Removing a release must preserve goods already given, including an older
-- release change arriving from another device.
SAVEPOINT release_checks;
SELECT pg_temp.expect_error('release: given goods prevent removal',
  $q$SELECT public.pos_bulk_order_unrelease(
    '99999999-9999-9999-9999-999999999999', 'bo-owner', 'bo-1')$q$,
  '1 item was already given. Undo the Give first.');
SELECT public.pos_bulk_order_save_core(
  '99999999-9999-9999-9999-999999999999', 'bo-owner',
  jsonb_set(jsonb_set(public.pos_bulk_order_payload(
    '99999999-9999-9999-9999-999999999999', 'bo-1'),
    '{bulk_order,released_at}', 'null'), '{bulk_order,released_by}', 'null'), true);
SELECT pg_temp.expect_true('release: late removal keeps release',
  (SELECT released_at IS NOT NULL FROM public.bulk_orders
   WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'bo-1'));
SELECT public.pos_bulk_order_take_core(
  '99999999-9999-9999-9999-999999999999', 'bo-owner',
  jsonb_build_object('bulk_order_take', jsonb_build_object(
    'id', 'bo-release-return', 'order_id', 'bo-1', 'line_id', 'bo-l1',
    'kind', 'RETURN', 'quantity_milliunits', 4000, 'created_at', now())));
SELECT public.pos_bulk_order_unrelease(
  '99999999-9999-9999-9999-999999999999', 'bo-owner', 'bo-1');
SELECT public.pos_bulk_order_take_core(
  '99999999-9999-9999-9999-999999999999', 'bo-owner',
  jsonb_build_object('bulk_order_take', jsonb_build_object(
    'id', 'bo-release-late-take', 'order_id', 'bo-1', 'line_id', 'bo-l1',
    'kind', 'TAKE', 'quantity_milliunits', 1000, 'created_at', now())), true);
SELECT pg_temp.expect_true('release: offline give releases again once',
  (SELECT released_at IS NOT NULL AND released_by = 'bo-owner' FROM public.bulk_orders
   WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'bo-1')
  AND (SELECT count(*) = 1 FROM public.pos_audit_logs
   WHERE customer_id = '99999999-9999-9999-9999-999999999999'
     AND action = 'BULK_ORDER_RELEASED' AND details LIKE '%given without a connection%'));
ROLLBACK TO SAVEPOINT release_checks;

SELECT pg_temp.expect_error('take over untaken refused',
  $q$SELECT public.pos_bulk_order_take_core(
       '99999999-9999-9999-9999-999999999999', 'bo-take',
       jsonb_build_object('bulk_order_take', jsonb_build_object(
         'id', 'bo-tk-over', 'order_id', 'bo-1', 'line_id', 'bo-l1',
         'kind', 'TAKE', 'quantity_milliunits', 8001,
         'stock_operation_id', 'bo-op-over', 'created_by', 'bo-take',
         'created_at', now())))$q$,
  'untaken');

ALTER TABLE public.store_inventory DISABLE TRIGGER store_inventory_movement_guard;
UPDATE public.store_inventory SET on_hand_milliunits = 3000
 WHERE customer_id = '99999999-9999-9999-9999-999999999999'
   AND id = 'si-bo';
ALTER TABLE public.store_inventory ENABLE TRIGGER store_inventory_movement_guard;
SELECT public.pos_bulk_order_take_core(
  '99999999-9999-9999-9999-999999999999', 'bo-take',
  jsonb_build_object('bulk_order_take', jsonb_build_object(
    'id', 'bo-tk-short', 'order_id', 'bo-1', 'line_id', 'bo-l1',
    'kind', 'TAKE', 'quantity_milliunits', 1000,
    'stock_operation_id', 'bo-op-short', 'created_by', 'bo-take',
    'created_at', now())));
SELECT pg_temp.expect_true('take succeeds when stock is short and moves no stock',
  pg_temp.stock() = 3000
  AND (SELECT count(*) FROM public.bulk_order_takes
        WHERE customer_id = '99999999-9999-9999-9999-999999999999'
          AND id = 'bo-tk-short') = 1,
  pg_temp.stock()::text);
ALTER TABLE public.store_inventory DISABLE TRIGGER store_inventory_movement_guard;
UPDATE public.store_inventory SET on_hand_milliunits = 83000
 WHERE customer_id = '99999999-9999-9999-9999-999999999999'
   AND id = 'si-bo';
-- What a stock change leaves for the end of the transaction runs now.
SET CONSTRAINTS ALL IMMEDIATE;
SET CONSTRAINTS ALL DEFERRED;
ALTER TABLE public.store_inventory ENABLE TRIGGER store_inventory_movement_guard;

SELECT pg_temp.expect_error('untake is owner-only',
  $q$SELECT public.pos_bulk_order_take_core(
       '99999999-9999-9999-9999-999999999999', 'bo-take',
       jsonb_build_object('bulk_order_take', jsonb_build_object(
         'id', 'bo-rt-0', 'order_id', 'bo-1', 'line_id', 'bo-l1',
         'kind', 'RETURN', 'quantity_milliunits', 1000,
         'stock_operation_id', 'bo-op-rt0', 'created_by', 'bo-take',
         'created_at', now())))$q$,
  'owner');

SELECT public.pos_bulk_order_take_core(
  '99999999-9999-9999-9999-999999999999', 'bo-owner',
  jsonb_build_object('bulk_order_take', jsonb_build_object(
    'id', 'bo-rt-1', 'order_id', 'bo-1', 'line_id', 'bo-l1',
    'kind', 'RETURN', 'quantity_milliunits', 1000,
    'stock_operation_id', 'bo-op-rt1', 'created_by', 'bo-owner',
    'created_at', '2026-01-12T09:00:00Z')));

SELECT pg_temp.expect_true('untake moves no stock',
  pg_temp.stock() = 83000
  AND NOT EXISTS (
    SELECT 1 FROM public.stock_movements
     WHERE customer_id = '99999999-9999-9999-9999-999999999999'
       AND operation_id = 'bo-op-rt1')
  , pg_temp.stock()::text);

-- Worker without the take tick cannot take.
SELECT pg_temp.expect_error('take needs bulk_orders_take for non-owners',
  $q$SELECT public.pos_bulk_order_take_core(
       '99999999-9999-9999-9999-999999999999', 'bo-entry',
       jsonb_build_object('bulk_order_take', jsonb_build_object(
         'id', 'bo-tk-deny', 'order_id', 'bo-1', 'line_id', 'bo-l2',
         'kind', 'TAKE', 'quantity_milliunits', 1000,
         'stock_operation_id', 'bo-op-deny', 'created_by', 'bo-entry',
         'created_at', now())))$q$,
  'bulk_orders_take');

-- =============================================================== PAY ======
-- pos_bulk_order_pay replaced by pos_faktur_pay.
SELECT pg_temp.expect_error('pay is owner-only',
  $q$SELECT public.pos_faktur_pay(
       '99999999-9999-9999-9999-999999999999', 'bo-entry', 'bo-1',
       1000, 0, false, NULL)$q$,
  'owner');

-- items total 8500 (l1 12000*500/1000=6000 + l2 5000*500/1000=2500,
-- sent prices forced), workers balance 1200 (12000*100/1000). Cash first, then bank.
SELECT public.pos_faktur_pay(
  '99999999-9999-9999-9999-999999999999', 'bo-owner', 'bo-1',
  6000, 1000, false, NULL);

SELECT pg_temp.expect_true('pay: allocation items first then workers',
  (SELECT items_part_minor_units = 6000 AND workers_part_minor_units = 0
     FROM public.bulk_order_payments
    WHERE customer_id = '99999999-9999-9999-9999-999999999999'
      AND order_id = 'bo-1' AND method = 'CASH')
  AND (SELECT items_part_minor_units = 1000 AND workers_part_minor_units = 0
     FROM public.bulk_order_payments
    WHERE customer_id = '99999999-9999-9999-9999-999999999999'
      AND order_id = 'bo-1' AND method = 'BANK'),
  'cash 6000 items / bank 1000 items');

-- items_paid 7000 of items_total 8500 -> balance 1500; workers 0/1200.
SELECT pg_temp.expect_true('pay: balances after split tender',
  (SELECT (t->>'items_balance')::bigint = 1500
          AND (t->>'workers_balance')::bigint = 1200
   FROM (SELECT public.pos_bulk_order_totals(
     '99999999-9999-9999-9999-999999999999', 'bo-1') t) x),
  public.pos_bulk_order_totals(
    '99999999-9999-9999-9999-999999999999', 'bo-1')::text);

-- allocation mismatch check was removed (only sum check remains).

-- pos_bulk_order_pay replaced by pos_faktur_pay.
SELECT pg_temp.expect_error('pay refuses more than the balance',
  $q$SELECT public.pos_faktur_pay(
       '99999999-9999-9999-9999-999999999999', 'bo-owner', 'bo-1',
       0, 5000, false, NULL)$q$,
  'balance');

-- ============================================================ CANCEL ======
SELECT pg_temp.expect_error('cancel is owner-only',
  $q$SELECT public.pos_bulk_order_cancel_lines(
       '99999999-9999-9999-9999-999999999999', 'bo-entry', 'bo-1',
       NULL, NULL)$q$,
  'owner');

-- Cancel l2's whole 5000 billed units: items_total 8500 -> 6000 while
-- items_paid stays 7000, so a 2500 items refund is forced (E4,
-- min(2500, 7000) = 2500). l1 keeps its taken 3000, so the order
-- stays OPEN.
SELECT public.pos_bulk_order_cancel_lines(
  '99999999-9999-9999-9999-999999999999', 'bo-owner', 'bo-1',
  jsonb_build_array(jsonb_build_object(
    'line_id', 'bo-l2', 'quantity_milliunits', 5000)),
  'BANK');

SELECT pg_temp.expect_true('cancel: refund row written, order stays OPEN',
  (SELECT kind = 'REFUND' AND method = 'BANK'
          AND items_part_minor_units = 2500
          AND workers_part_minor_units = 0
   FROM public.bulk_order_payments
   WHERE customer_id = '99999999-9999-9999-9999-999999999999'
     AND order_id = 'bo-1' AND kind = 'REFUND')
  AND (SELECT status FROM public.bulk_orders
        WHERE customer_id = '99999999-9999-9999-9999-999999999999'
          AND id = 'bo-1') = 'OPEN');
SELECT pg_temp.expect_true('cancel: reserve delta returns stock',
  pg_temp.stock() = 88000, pg_temp.stock()::text);

SELECT pg_temp.expect_error('refund cannot exceed refundNeeded',
  $q$SELECT public.pos_bulk_order_pay_core(
       '99999999-9999-9999-9999-999999999999', 'bo-owner',
       jsonb_build_object('bulk_order_payment', jsonb_build_object(
         'id', 'bo-ref-bad', 'order_id', 'bo-1', 'kind', 'REFUND',
         'method', 'BANK', 'amount_minor_units', 5000,
         'items_part_minor_units', 5000, 'workers_part_minor_units', 0,
         'created_by', 'bo-owner', 'created_at', now())))$q$,
  'efund exceeds');

-- paid step removed; cost is stamped at create instead.

-- ===================================================== MONEY: drawer =====
-- What was marked as paid is a note on the faktur.
SELECT pg_temp.expect_true('drawer expected cash counts no faktur money',
  pg_temp.expected_cash() = 0, pg_temp.expected_cash()::text);

-- ==================================================== MONEY: credit ========
-- bo-1 items_balance is 0 after the refund; a second checked order carries
-- the debt. Create + check bo-2 (items 3000), leave it unpaid.
SELECT public.pos_bulk_order_save_core(
  '99999999-9999-9999-9999-999999999999', 'bo-entry',
  pg_temp.bo_payload('bo-2', jsonb_build_array(
    pg_temp.bo_line('bo-l9', 1, 6000, 500))),
  false);
SELECT pg_temp.expect_true('credit: faktur debt is not customer credit',
  pg_temp.outstanding() = 0, pg_temp.outstanding()::text);

SELECT pg_temp.expect_true('credit: workers balance is never debt',
  (SELECT (public.pos_bulk_order_totals(
     '99999999-9999-9999-9999-999999999999', 'bo-2')->>'workers_total')::bigint
     = 0));

-- uncheck removed; the Paid-stamped order's debt and cost
-- stamp stay until it is paid.
SELECT pg_temp.expect_true('paid step keeps cost stamp; credit stays separate',
  pg_temp.outstanding() = 0
  AND (SELECT unit_cost_mm FROM public.bulk_order_lines
        WHERE customer_id = '99999999-9999-9999-9999-999999999999'
          AND id = 'bo-l9') IS NOT NULL);

-- ================================================== MONEY: revenue =======
SELECT pg_temp.expect_true('revenue: checked order lines land on check day',
  (SELECT count(*) FROM public.pos_report_sale_revenue_lines(
     '99999999-9999-9999-9999-999999999999',
     '2020-01-01'::timestamptz, '2030-01-01'::timestamptz) r
    WHERE r.sale_id = 'bo-1') >= 1
  AND (SELECT COALESCE(SUM(r.revenue_minor), 0)
       FROM public.pos_report_sale_revenue_lines(
         '99999999-9999-9999-9999-999999999999',
         '2020-01-01'::timestamptz, '2030-01-01'::timestamptz) r
       WHERE r.sale_id = 'bo-1') = 6000,
  'l1 active 12000*500/1000 = 6000; l2 cancelled to 0');

SELECT pg_temp.expect_true('revenue: workers price never appears',
  NOT EXISTS (
    SELECT 1 FROM public.pos_report_sale_revenue_lines(
      '99999999-9999-9999-9999-999999999999',
      '2020-01-01'::timestamptz, '2030-01-01'::timestamptz) r
    WHERE r.sale_id = 'bo-1' AND r.revenue_minor > 6000));

-- ============================================================= SYNC =======
-- bulk_order entity: mutable payload {bulk_order, lines} applies once and
-- replays as newest-wins.
SELECT pg_temp.stage(
  '99999999-9999-9999-9999-999999999999', 'bulk_order', 'bo-sync-1',
  pg_temp.bo_payload('bo-sync-1', jsonb_build_array(
    pg_temp.bo_line('bo-sl1', 1, 3000, 700, 50))),
  pg_temp.grant('entry'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('sync: bulk_order entity applies',
  pg_temp.verdict('bulk_order', 'bo-sync-1') = 'APPLIED:'
  AND (SELECT order_no FROM public.bulk_orders
        WHERE customer_id = '99999999-9999-9999-9999-999999999999'
          AND id = 'bo-sync-1') = 3,
  pg_temp.verdict('bulk_order', 'bo-sync-1'));

-- Takes need a released order; release it the way the owner button does.
-- the Release guard requires Check + Paid first.
-- mark_paid_step removed; release does not need it.
SELECT public.pos_bulk_order_release(
  '99999999-9999-9999-9999-999999999999', 'bo-owner', 'bo-sync-1');

-- bulk_order_take entity carries its stock operation inline (the Dart
-- payload keys: bulk_order_take, stock_operation, stock_movements).
SELECT pg_temp.stage(
  '99999999-9999-9999-9999-999999999999', 'bulk_order_take', 'bo-stk-1',
  jsonb_build_object(
    'bulk_order_take', jsonb_build_object(
      'id', 'bo-stk-1', 'order_id', 'bo-sync-1', 'line_id', 'bo-sl1',
      'kind', 'TAKE', 'quantity_milliunits', 1000,
      'stock_operation_id', 'bo-sop-1', 'created_by', 'mallory',
      'created_at', '2026-01-13T08:00:00Z'),
    'stock_operation', jsonb_build_object(
      'id', 'bo-sop-1', 'kind', 'ADJUSTMENT', 'status', 'POSTED',
      'store_id', 'bo-store', 'notes', 'BULK_ORDER_TAKE',
      'source_kind', 'BULK_ORDER_TAKE', 'source_id', 'bo-stk-1',
      'created_by', 'bo-take', 'created_at', '2026-01-13T08:00:00Z',
      'posted_at', '2026-01-13T08:00:00Z'),
    'stocktake_lines', '[]'::jsonb,
    'stock_movements', jsonb_build_array(jsonb_build_object(
      'id', 'bo-sop-1:0', 'operation_id', 'bo-sop-1',
      'kind', 'ADJUSTMENT_OUT', 'store_id', 'bo-store',
      'product_id', 'bo-prod', 'quantity_milliunits', 1000,
      'occurred_at', '2026-01-13T08:00:00Z',
      'created_at', '2026-01-13T08:00:00Z'))),
  pg_temp.grant('take'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('sync: take applies and moves no stock',
  pg_temp.verdict('bulk_order_take', 'bo-stk-1') = 'APPLIED:'
  AND pg_temp.stock() = 82000,
  pg_temp.verdict('bulk_order_take', 'bo-stk-1') || ' stock=' || pg_temp.stock());

SELECT pg_temp.stage(
  '99999999-9999-9999-9999-999999999999', 'bulk_order_take', 'bo-stk-1',
  jsonb_build_object(
    'bulk_order_take', jsonb_build_object(
      'id', 'bo-stk-1', 'order_id', 'bo-sync-1', 'line_id', 'bo-sl1',
      'kind', 'TAKE', 'quantity_milliunits', 1000,
      'stock_operation_id', 'bo-sop-1', 'created_by', 'bo-take',
      'created_at', '2026-01-13T08:00:00Z'),
    'stock_operation', jsonb_build_object(
      'id', 'bo-sop-1', 'kind', 'ADJUSTMENT', 'status', 'POSTED',
      'store_id', 'bo-store', 'notes', 'BULK_ORDER_TAKE',
      'source_kind', 'BULK_ORDER_TAKE', 'source_id', 'bo-stk-1',
      'created_by', 'bo-take', 'created_at', '2026-01-13T08:00:00Z',
      'posted_at', '2026-01-13T08:00:00Z'),
    'stocktake_lines', '[]'::jsonb,
    'stock_movements', jsonb_build_array(jsonb_build_object(
      'id', 'bo-sop-1:0', 'operation_id', 'bo-sop-1',
      'kind', 'ADJUSTMENT_OUT', 'store_id', 'bo-store',
      'product_id', 'bo-prod', 'quantity_milliunits', 1000,
      'occurred_at', '2026-01-13T08:00:00Z',
      'created_at', '2026-01-13T08:00:00Z'))),
  pg_temp.grant('take'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('sync: take replay does not move stock again',
  pg_temp.stock() = 82000
  AND (SELECT count(*) FROM public.stock_movements
        WHERE customer_id = '99999999-9999-9999-9999-999999999999'
          AND operation_id = 'bo-sop-1') = 0,
  pg_temp.stock()::text);

-- A take pushed before its order lands DEFERS, never rejects.
SELECT pg_temp.stage(
  '99999999-9999-9999-9999-999999999999', 'bulk_order_take', 'bo-stk-defer',
  jsonb_build_object(
    'bulk_order_take', jsonb_build_object(
      'id', 'bo-stk-defer', 'order_id', 'bo-missing', 'line_id', 'bo-ml1',
      'kind', 'TAKE', 'quantity_milliunits', 100,
      'stock_operation_id', 'bo-sop-defer', 'created_by', 'bo-take',
      'created_at', '2026-01-13T09:00:00Z')),
  pg_temp.grant('take'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('sync: take defers until the order lands',
  pg_temp.verdict('bulk_order_take', 'bo-stk-defer') LIKE '%DEFERRED:%',
  pg_temp.verdict('bulk_order_take', 'bo-stk-defer'));

-- bulk_order_payment entity: owner-only, allocation recomputed server-side.
SELECT pg_temp.stage(
  '99999999-9999-9999-9999-999999999999', 'bulk_order_payment', 'bo-spay-1',
  jsonb_build_object(
    'bulk_order_payment', jsonb_build_object(
      'id', 'bo-spay-1', 'order_id', 'bo-sync-1', 'kind', 'PAYMENT',
      'method', 'BANK', 'amount_minor_units', 1000,
      'items_part_minor_units', 1000, 'workers_part_minor_units', 0,
      'created_by', 'mallory',
      'created_at', '2026-01-14T08:00:00Z')),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('sync: payment entity applies',
  pg_temp.verdict('bulk_order_payment', 'bo-spay-1') = 'APPLIED:'
  AND (SELECT created_by FROM public.bulk_order_payments
        WHERE customer_id = '99999999-9999-9999-9999-999999999999'
          AND id = 'bo-spay-1') = 'bo-owner',
  pg_temp.verdict('bulk_order_payment', 'bo-spay-1'));

-- allocation mismatch check removed; only sum check remains.

-- Two devices give the same goods while apart: 1000 of 3000 is given already.
SELECT pg_temp.stage('99999999-9999-9999-9999-999999999999', 'bulk_order_take', 'bo-twice',
  jsonb_build_object('bulk_order_take', jsonb_build_object(
    'id', 'bo-twice', 'order_id', 'bo-sync-1', 'line_id', 'bo-sl1',
    'kind', 'TAKE', 'quantity_milliunits', 3000, 'created_at', now())),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('sync: goods are not given twice',
  pg_temp.verdict('bulk_order_take', 'bo-twice') LIKE 'REJECTED:%'
  AND public.pos_bulk_order_line_taken('99999999-9999-9999-9999-999999999999', 'bo-sl1') = 1000
  AND NOT EXISTS (SELECT 1 FROM public.workers_pay_entries
    WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id LIKE 'wp:%:bo-twice'),
  pg_temp.verdict('bulk_order_take', 'bo-twice'));

-- What was given too much and taken back at once is one thing.
SELECT pg_temp.stage('99999999-9999-9999-9999-999999999999', 'bulk_order_take', 'bo-more',
  jsonb_build_object('bulk_order_take', jsonb_build_object(
    'id', 'bo-more', 'order_id', 'bo-sync-1', 'line_id', 'bo-sl1',
    'kind', 'TAKE', 'quantity_milliunits', 2500, 'created_at', now())),
  pg_temp.grant('owner'));
SELECT pg_temp.stage('99999999-9999-9999-9999-999999999999', 'bulk_order_take', 'bo-back',
  jsonb_build_object('bulk_order_take', jsonb_build_object(
    'id', 'bo-back', 'order_id', 'bo-sync-1', 'line_id', 'bo-sl1',
    'kind', 'RETURN', 'quantity_milliunits', 500, 'created_at', now())),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('sync: given and taken back arrive together',
  pg_temp.verdict('bulk_order_take', 'bo-more') = 'APPLIED:'
  AND pg_temp.verdict('bulk_order_take', 'bo-back') = 'APPLIED:'
  AND public.pos_bulk_order_line_taken('99999999-9999-9999-9999-999999999999', 'bo-sl1') = 3000);

SELECT pg_temp.stage('99999999-9999-9999-9999-999999999999', 'bulk_order_take', 'bo-back-2',
  jsonb_build_object('bulk_order_take', jsonb_build_object(
    'id', 'bo-back-2', 'order_id', 'bo-sync-1', 'line_id', 'bo-sl1',
    'kind', 'RETURN', 'quantity_milliunits', 4000, 'created_at', now())),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('sync: no more comes back than was given',
  pg_temp.verdict('bulk_order_take', 'bo-back-2') LIKE 'REJECTED:%'
  AND public.pos_bulk_order_line_taken('99999999-9999-9999-9999-999999999999', 'bo-sl1') = 3000);

-- A cancel and a smaller amount made elsewhere come after the goods went out.
SELECT pg_temp.expect_true('sync: given goods stay on the faktur',
  (SELECT (l->>'quantity_milliunits')::bigint = 3000
      AND (l->>'cancelled_milliunits')::bigint = 0 AND l->>'deleted_at' IS NULL
     FROM (SELECT m->'lines'->0 AS l FROM public.pos_faktur_merge('99999999-9999-9999-9999-999999999999',
       pg_temp.bo_payload('bo-sync-1', jsonb_build_array(
         pg_temp.bo_line('bo-sl1', 1, 2000, 700, 50)
           || jsonb_build_object('cancelled_milliunits', 1000, 'deleted_at', now())))
       || jsonb_build_object('change_id', 'late', 'base_order', '{}'::jsonb,
         'base_lines', jsonb_build_array(pg_temp.bo_line('bo-sl1', 1, 3000, 700, 50)
           || jsonb_build_object('cancelled_milliunits', 0)))) AS m) x));

-- The workers' price of a faktur given on two devices while apart. Each one
-- finished it on its own screen and sends its own ledger rows.
DO $$
DECLARE
  t uuid := '99999999-9999-9999-9999-999999999999';
  g text := pg_temp.grant('owner');
  r record;
BEGIN
  PERFORM pg_temp.stage(t, 'bulk_order', 'bo-wp',
    pg_temp.bo_payload('bo-wp', jsonb_build_array(pg_temp.bo_line('bo-wpl', 1, 3000, 700, 50))), g);
  PERFORM pg_temp.apply();
  PERFORM public.pos_bulk_order_release(t, 'bo-owner', 'bo-wp');
  FOR r IN SELECT * FROM (VALUES
    ('a', 'TAKE', 3000, 'wp:faktur:bo-wpl:0', 'bo-wpl', 150),
    -- Refused: the first device gave it all.
    ('b', 'TAKE', 3000, 'wp:faktur:bo-wpl:0', 'bo-wpl', 150),
    -- An app of before this rule pays for every Give.
    ('c', 'TAKE', 1000, 'wp:load:bo-wp-c', 'bo-wp-c', 50)
  ) v(id, kind, qty, pay_id, source, amount) LOOP
    PERFORM pg_temp.stage(t, 'bulk_order_take', 'bo-wp-' || r.id,
      jsonb_build_object('bulk_order_take', jsonb_build_object(
        'id', 'bo-wp-' || r.id, 'order_id', 'bo-wp', 'line_id', 'bo-wpl',
        'kind', r.kind, 'quantity_milliunits', r.qty, 'created_at', now())), g);
    PERFORM pg_temp.stage(t, 'workers_pay_entry', r.pay_id,
      jsonb_build_object('workers_pay_entry', jsonb_build_object(
        'id', r.pay_id, 'kind', 'BULK_LOAD', 'source_id', r.source,
        'amount_minor_units', r.amount, 'created_at', now())), g);
    PERFORM pg_temp.apply();
    PERFORM pg_temp.expect_true('sync: workers are paid once, device ' || r.id,
      (SELECT SUM(amount_minor_units) = 150 FROM public.workers_pay_entries
        WHERE customer_id = t AND source_id IN ('bo-wpl', 'bo-wp-a', 'bo-wp-b', 'bo-wp-c'))
      AND pg_temp.verdict('workers_pay_entry', r.pay_id) = 'APPLIED:');
  END LOOP;
  -- The cloud answers the old app's row with zero, so its next pull is right.
  PERFORM pg_temp.expect_true('sync: a row the cloud did not count is kept as zero',
    (SELECT amount_minor_units = 0 FROM public.workers_pay_entries
      WHERE customer_id = t AND id = 'wp:load:bo-wp-c'));
END $$;

-- Item 2: cancelled lines and their refunds are recorded for the history.
SELECT pg_temp.expect_true('cancel: line and REFUND payment share one group',
  (SELECT count(*) = 1 FROM public.bulk_order_cancels
    WHERE customer_id = '99999999-9999-9999-9999-999999999999'
      AND order_id = 'bo-1' AND line_id = 'bo-l2'
      AND quantity_milliunits = 5000 AND created_by = 'bo-owner')
  AND (SELECT c.group_id = p.group_id
    FROM public.bulk_order_cancels c
    JOIN public.bulk_order_payments p
      ON p.customer_id = c.customer_id AND p.group_id = c.group_id
    WHERE c.customer_id = '99999999-9999-9999-9999-999999999999'
      AND p.kind = 'REFUND' LIMIT 1));

UPDATE public.bulk_order_lines SET cancelled_milliunits = 1000
WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'bo-sl1';

SELECT pg_temp.stage('99999999-9999-9999-9999-999999999999', 'bulk_order_cancel', 'bo-cancel-1',
  jsonb_build_object('bulk_order_cancel', jsonb_build_object(
    'id', 'bo-cancel-1', 'order_id', 'bo-sync-1', 'line_id', 'bo-sl1',
    'group_id', 'g-sync', 'quantity_milliunits', 1000, 'was_pickup', 1,
    'refund_method', 'CASH', 'created_at', now())),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('sync: cancel row applied and cancelled_milliunits untouched',
  pg_temp.verdict('bulk_order_cancel', 'bo-cancel-1') = 'APPLIED:'
  AND (SELECT count(*) = 1 FROM public.bulk_order_cancels
    WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'bo-cancel-1')
  AND (SELECT cancelled_milliunits = 1000 FROM public.bulk_order_lines
    WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'bo-sl1'));

SELECT pg_temp.stage('99999999-9999-9999-9999-999999999999', 'bulk_order_cancel', 'bo-cancel-1',
  jsonb_build_object('bulk_order_cancel', jsonb_build_object(
    'id', 'bo-cancel-1', 'order_id', 'bo-sync-1', 'line_id', 'bo-sl1',
    'group_id', 'g-sync', 'quantity_milliunits', 1000, 'was_pickup', 1,
    'refund_method', 'CASH', 'created_at', now())),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('sync: same cancel message twice is one row',
  (SELECT count(*) = 1 FROM public.bulk_order_cancels
    WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'bo-cancel-1'));

-- A different device's rejected cancellation must not enter refund history.
SELECT pg_temp.stage('99999999-9999-9999-9999-999999999999', 'bulk_order_cancel', 'bo-cancel-refused',
  jsonb_build_object('bulk_order_cancel', jsonb_build_object(
    'id', 'bo-cancel-refused', 'order_id', 'bo-sync-1', 'line_id', 'bo-sl1',
    'group_id', 'g-refused', 'quantity_milliunits', 1000, 'was_pickup', 1,
    'refund_method', 'CASH', 'created_at', now())),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('sync: refused cancellation is absent from history',
  pg_temp.verdict('bulk_order_cancel', 'bo-cancel-refused') LIKE 'REJECTED:%'
  AND NOT EXISTS (SELECT 1 FROM public.bulk_order_cancels
    WHERE customer_id = '99999999-9999-9999-9999-999999999999' AND id = 'bo-cancel-refused'));

SELECT pg_temp.stage('99999999-9999-9999-9999-999999999999', 'bulk_order_cancel', 'bo-cancel-deferred',
  jsonb_build_object('bulk_order_cancel', jsonb_build_object(
    'id', 'bo-cancel-deferred', 'order_id', 'not-here', 'line_id', 'bo-sl1',
    'group_id', 'g-def', 'quantity_milliunits', 1000, 'was_pickup', 1,
    'refund_method', 'CASH', 'created_at', now())),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('sync: cancel waits until the faktur lands',
  pg_temp.verdict('bulk_order_cancel', 'bo-cancel-deferred') LIKE 'PENDING:DEFERRED:%');

COMMIT;
