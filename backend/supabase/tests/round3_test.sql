\set ON_ERROR_STOP on
\pset footer off

-- R3-B gates on the REAL replayed schema. Never run against production.
--
--   SCHEMA      v50 columns, ledger tables, ACL boundary.
--   RELEASE     the bulk-order Release guard: refused before the Paid step,
--               allowed when one save carries checked + paid + released
--               together (a native owner's offline path), and a sync push
--               that tries to release without a Paid step is a per-entry
--               rejection, never a jam.
--   PAID        zero-cash Paid confirmation is a one-way stamp.
--   EDIT        pos_sale_edit_apply_core performs the edit: lines and
--               payments rewritten, totals recomputed from lines (client
--               totals ignored), stock difference through the shared stock
--               poster under source_kind 'SALE_EDIT', payment deltas dated
--               now, idempotent replay, refusals (voided, below zero stock,
--               below collected quantity), cross-tenant isolation, RLS.
--   SYNC        the pushed 'sale_edit' entity applies through
--               pos_sync_apply; a refused edit is one rejected entry and the
--               rest of the batch still lands.
--   VOID        cash-movement voids: request → approve drops pos_expected_cash
--               and pos_register_day by the amount; reject keeps it; a
--               cashier cannot approve; a blank reason is refused.
--   REGISTER    Addis-day register: drawer_end(d) = drawer_start(d+1).
--
-- psql -v ON_ERROR_STOP=1 -f round3_test.sql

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
  p_device   text DEFAULT 'fp-r31',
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
  p_customer uuid DEFAULT '88888888-8888-8888-8888-888888888888',
  p_device   text    DEFAULT 'fp-r31'
) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT public.pos_sync_apply(p_customer, 500, p_device);
$$;

CREATE OR REPLACE FUNCTION pg_temp.verdict(
  p_type text, p_id text,
  p_customer uuid DEFAULT '88888888-8888-8888-8888-888888888888'
) RETURNS text
LANGUAGE sql AS $$
  SELECT apply_status || ':' || COALESCE(apply_error, '')
  FROM public.sync_mirror
  WHERE customer_id = p_customer
    AND entity_type = p_type AND entity_id = p_id;
$$;

CREATE OR REPLACE FUNCTION pg_temp.stock() RETURNS bigint
LANGUAGE sql AS $$
  SELECT on_hand_milliunits FROM public.store_inventory
  WHERE customer_id = '88888888-8888-8888-8888-888888888888'
    AND store_id = 'r3-store' AND product_id = 'r3-prod'
    AND deleted_at IS NULL
$$;

CREATE OR REPLACE FUNCTION pg_temp.expected_cash() RETURNS bigint
LANGUAGE sql AS $$
  SELECT public.pos_expected_cash(
    '88888888-8888-8888-8888-888888888888', 'r3-shift')
$$;

CREATE OR REPLACE FUNCTION pg_temp.cashmv(
  p_id     text,
  p_type   text,
  p_amount bigint,
  p_at     timestamptz DEFAULT now()
) RETURNS void
LANGUAGE sql AS $$
  INSERT INTO public.cash_movements
    (id, customer_id, shift_id, type, amount_minor_units, reason,
     created_at, user_id, received_at)
  VALUES (
    p_id, '88888888-8888-8888-8888-888888888888', 'r3-shift', p_type,
    p_amount, 'r3 ' || p_type, p_at, 'r3-cashier', now())
$$;

-- ---------------------------------------------------------------- seed --
BEGIN;

DELETE FROM public.sync_mirror
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
ALTER TABLE public.sale_pickups DISABLE TRIGGER sale_pickups_no_delete;
DELETE FROM public.sale_pickups
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
ALTER TABLE public.sale_pickups ENABLE TRIGGER sale_pickups_no_delete;
DELETE FROM public.picklist_items
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.picklists
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.sale_payment_changes
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.sale_revisions
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.stock_movements
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.stock_operations
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.credit_repayments
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.void_requests
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.cash_movements
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.sale_payments
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.sale_items
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.sales
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.bulk_order_takes
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.bulk_order_payments
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.bulk_order_lines
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.bulk_orders
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.store_inventory
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.stores
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.pos_products
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.shifts
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.pos_customers
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.pos_audit_logs
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.pos_users
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.actor_grants
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777');
DELETE FROM public.device_registrations
 WHERE activation_code = 'R3-CODE-AAAA-BBBB-CCCC-DDDD';
DELETE FROM public.licenses
 WHERE customer_id IN ('88888888-8888-8888-8888-888888888888',
                       '77777777-7777-7777-7777-777777777777')
    OR activation_code = 'R3-CODE-AAAA-BBBB-CCCC-DDDD';
DELETE FROM public.customers
 WHERE id IN ('88888888-8888-8888-8888-888888888888',
              '77777777-7777-7777-7777-777777777777');

INSERT INTO public.customers (id, name)
VALUES ('88888888-8888-8888-8888-888888888888', 'Round 3 Shop'),
       ('77777777-7777-7777-7777-777777777777', 'Round 3 Tenant B');

INSERT INTO public.licenses (activation_code, customer_id, seat_limit)
VALUES ('R3-CODE-AAAA-BBBB-CCCC-DDDD',
        '88888888-8888-8888-8888-888888888888', 5);

INSERT INTO public.device_registrations
  (activation_code, device_fingerprint, device_name)
VALUES ('R3-CODE-AAAA-BBBB-CCCC-DDDD', 'fp-r31', 'till 1');

INSERT INTO public.pos_users
  (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
VALUES
  ('r3-owner', '88888888-8888-8888-8888-888888888888', 'r3owner', 'OWNER',
   's', 'h-r3-owner', true, '[]'::jsonb),
  ('r3-cashier', '88888888-8888-8888-8888-888888888888', 'r3cashier',
   'CASHIER', 's', 'h-r3-cashier', true,
   '["pos","register","register_history","bulk_orders"]'::jsonb),
  ('r3-b-owner', '77777777-7777-7777-7777-777777777777', 'r3bowner', 'OWNER',
   's', 'h-r3-b-owner', true, '[]'::jsonb);

CREATE TEMP TABLE r3_grants (label text PRIMARY KEY, token text NOT NULL);
TRUNCATE r3_grants;
INSERT INTO r3_grants (label, token)
SELECT 'owner', (public.pos_issue_actor_grant(
  '88888888-8888-8888-8888-888888888888', 'r3-owner', 'fp-r31', 3600)->>'grant');
INSERT INTO r3_grants (label, token)
SELECT 'cashier', (public.pos_issue_actor_grant(
  '88888888-8888-8888-8888-888888888888', 'r3-cashier', 'fp-r31', 3600)->>'grant');

CREATE OR REPLACE FUNCTION pg_temp.grant(p_label text) RETURNS text
LANGUAGE sql AS $$ SELECT token FROM r3_grants WHERE label = p_label $$;

INSERT INTO public.shifts (id, customer_id, cashier_id, status,
                           opening_cash_minor_units, device_id, opened_at)
VALUES ('r3-shift', '88888888-8888-8888-8888-888888888888', 'r3-owner',
        'OPEN', 10000, 'fp-r31', now());

INSERT INTO public.stores
  (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
VALUES ('r3-store', '88888888-8888-8888-8888-888888888888', 'R3 Store',
        true, now(), now());

INSERT INTO public.pos_products
  (id, customer_id, name, code, unit, pack_units_json,
   selling_price_minor_units, bought_price_minor_units, is_active,
   created_at, updated_at, workers_price_minor_units)
VALUES ('r3-prod', '88888888-8888-8888-8888-888888888888', 'R3 Prod', 'R3P1',
        'Piece', NULL, 5000, 300, 1, now(), now(), 2000);

UPDATE public.pos_products SET avg_cost_mm = 300000
 WHERE customer_id = '88888888-8888-8888-8888-888888888888'
   AND id = 'r3-prod';

INSERT INTO public.store_inventory
  (id, customer_id, store_id, product_id, on_hand_milliunits,
   reorder_milliunits, created_at, updated_at)
VALUES ('si-r3', '88888888-8888-8888-8888-888888888888', 'r3-store',
        'r3-prod', 100000, 0, now(), now());

INSERT INTO public.pos_customers (id, customer_id, name, created_at, updated_at)
VALUES ('r3-debtor', '88888888-8888-8888-8888-888888888888', 'R3 Debtor',
        now(), now());

-- Round 4: I1 - bulk orders need the customer on the bulk-order list.
INSERT INTO public.bulk_customers
  (id, customer_id, pos_customer_id, added_by, created_at, updated_at)
VALUES ('r3-bc-debtor', '88888888-8888-8888-8888-888888888888', 'r3-debtor',
        'r3-owner', now(), now());

-- ======================================================== SCHEMA/ACL =====
DO $$
DECLARE
  v_customer uuid := '88888888-8888-8888-8888-888888888888';
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
     WHERE table_schema = 'public' AND table_name = 'pos_products'
       AND column_name = 'workers_price_minor_units'
  ) THEN
    RAISE EXCEPTION 'products.workers_price_minor_units missing';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
     WHERE table_schema = 'public' AND table_name = 'bulk_orders'
       AND column_name = 'paid_step_at'
  ) THEN
    RAISE EXCEPTION 'bulk_orders.paid_step_at missing';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
     WHERE table_schema = 'public' AND table_name = 'cash_movements'
       AND column_name = 'void_status'
  ) THEN
    RAISE EXCEPTION 'cash_movements.void_status missing';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
     WHERE table_schema = 'public' AND table_name = 'sales'
       AND column_name = 'edit_count'
  ) THEN
    RAISE EXCEPTION 'sales.edit_count missing';
  END IF;

  IF to_regclass('public.sale_revisions') IS NULL
     OR to_regclass('public.sale_payment_changes') IS NULL THEN
    RAISE EXCEPTION 'sale edit ledger tables missing';
  END IF;

  -- Tenant-scoped ledger: the PK mirrors sale_payments and lookups filter
  -- by customer.
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid = 'public.sale_revisions'::regclass
       AND contype = 'p' AND pg_get_constraintdef(oid) LIKE '%customer_id, id%'
  ) THEN
    RAISE EXCEPTION 'sale_revisions PK is not (customer_id, id)';
  END IF;

  INSERT INTO public.pos_products (
    id, customer_id, name, code, unit,
    selling_price_minor_units, workers_price_minor_units,
    created_at, updated_at
  ) VALUES (
    'r3-workers-price', v_customer, 'Round 3 Sugar', 'R3-SUG', 'Carton',
    10000, 4550, now(), now()
  ) ON CONFLICT (customer_id, id) DO UPDATE
    SET workers_price_minor_units = 4550;

  IF NOT EXISTS (
    SELECT 1 FROM public.pos_products
     WHERE customer_id = v_customer AND id = 'r3-workers-price'
       AND workers_price_minor_units = 4550
  ) THEN
    RAISE EXCEPTION 'workers price round trip failed';
  END IF;

  IF has_function_privilege('anon', 'public.pos_sale_edit_apply_core(uuid, text, jsonb)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.pos_sale_edit_apply_core(uuid, text, jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'sale edit core must not be callable by anon/authenticated';
  END IF;

  IF NOT has_function_privilege('service_role', 'public.pos_cash_movement_void_approve(uuid, text, text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'service_role cannot approve cash voids';
  END IF;

  IF EXISTS (
    SELECT 1 FROM pg_trigger
     WHERE tgname = 'pos_round3_bulk_release_guard'
       AND tgrelid = 'public.bulk_orders'::regclass
  ) THEN
    RAISE EXCEPTION 'bulk order release guard should be removed'; -- Round 5: C6
  END IF;
END $$;

SELECT pg_temp.expect_true('setup: stock on hand',
  pg_temp.stock() = 100000, pg_temp.stock()::text);

-- ======================================================== RELEASE ========
-- B2: the Release guard. save_core payload shapes, direct calls.

CREATE OR REPLACE FUNCTION pg_temp.r3_bo_payload(
  p_id       text,
  p_lines    jsonb,
  p_checked  boolean DEFAULT false,
  p_paid     boolean DEFAULT false,
  p_released boolean DEFAULT false
) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'bulk_order', jsonb_build_object(
      'id', p_id,
      'customer_id', 'r3-debtor',
      'store_id', 'r3-store',
      'status', 'OPEN',
      'note', NULL,
      'created_by', 'r3-cashier',
      'created_at', '2026-01-10T08:00:00Z',
      'updated_at', '2026-01-10T08:00:00Z',
      'checked_at', CASE WHEN p_checked THEN '2026-01-10T09:00:00Z' END,
      'checked_by', CASE WHEN p_checked THEN 'r3-owner' END,
      'paid_step_at', CASE WHEN p_paid THEN '2026-01-10T09:15:00Z' END,
      'paid_step_by', CASE WHEN p_paid THEN 'r3-owner' END,
      'released_at', CASE WHEN p_released THEN '2026-01-10T09:30:00Z' END,
      'released_by', CASE WHEN p_released THEN 'r3-owner' END,
      'cancelled_at', NULL,
      'cancelled_by', NULL),
    'lines', p_lines)
$$;

-- Create three open orders via the shared core.
SELECT public.pos_bulk_order_save_core(
  '88888888-8888-8888-8888-888888888888', 'r3-cashier',
  pg_temp.r3_bo_payload('r3-bo-1', '[]'::jsonb), false);
-- An owner can create the second one already checked, so the zero-cash
-- Paid confirmation below can stamp it.
SELECT public.pos_bulk_order_save_core(
  '88888888-8888-8888-8888-888888888888', 'r3-owner',
  pg_temp.r3_bo_payload('r3-bo-2', '[]'::jsonb, p_checked := true), false);
SELECT public.pos_bulk_order_save_core(
  '88888888-8888-8888-8888-888888888888', 'r3-cashier',
  pg_temp.r3_bo_payload('r3-bo-3', '[]'::jsonb), false);

-- Round 5: C6 - release no longer needs the Paid step (M8).
SELECT public.pos_bulk_order_save_core(
  '88888888-8888-8888-8888-888888888888', 'r3-owner',
  pg_temp.r3_bo_payload('r3-bo-3', '[]'::jsonb,
    p_checked := true, p_released := true), false);
SELECT pg_temp.expect_true('release without the paid step is allowed',
  EXISTS (
    SELECT 1 FROM public.bulk_orders
     WHERE customer_id = '88888888-8888-8888-8888-888888888888'
       AND id = 'r3-bo-3' AND released_at IS NOT NULL
       AND paid_step_at IS NULL)); -- Round 5: C6

-- Allowed: one save carries checked + paid + released together (the native
-- offline owner path — the same save stamps both, so the guard passes).
SELECT public.pos_bulk_order_save_core(
  '88888888-8888-8888-8888-888888888888', 'r3-owner',
  pg_temp.r3_bo_payload('r3-bo-1', '[]'::jsonb,
    p_checked := true, p_paid := true, p_released := true), false);
SELECT pg_temp.expect_true('one save can check, pay and release',
  EXISTS (
    SELECT 1 FROM public.bulk_orders
     WHERE customer_id = '88888888-8888-8888-8888-888888888888'
       AND id = 'r3-bo-1' AND released_at IS NOT NULL
       AND paid_step_at IS NOT NULL AND checked_at IS NOT NULL));

-- Zero-cash Paid confirmation is a one-way owner stamp.
SELECT public.pos_bulk_order_mark_paid_step(
  '88888888-8888-8888-8888-888888888888', 'r3-owner', 'r3-bo-2');
SELECT pg_temp.expect_true('zero-cash paid step stamped',
  EXISTS (
    SELECT 1 FROM public.bulk_orders
     WHERE customer_id = '88888888-8888-8888-8888-888888888888'
       AND id = 'r3-bo-2' AND paid_step_at IS NOT NULL
       AND paid_step_by = 'r3-owner'));
SELECT pg_temp.expect_error('paid step is one-way',
  $q$SELECT public.pos_bulk_order_mark_paid_step(
       '88888888-8888-8888-8888-888888888888', 'r3-owner', 'r3-bo-2')$q$,
  'already marked paid'); -- Round 4: I2

-- Sync: land the two open orders first, then push the release stamps — the
-- guard fires on the UPDATE path a native device takes.
SELECT pg_temp.stage(
  '88888888-8888-8888-8888-888888888888', 'bulk_order', 'r3-bo-sync-1',
  pg_temp.r3_bo_payload('r3-bo-sync-1', '[]'::jsonb), pg_temp.grant('cashier'));
SELECT pg_temp.stage(
  '88888888-8888-8888-8888-888888888888', 'bulk_order', 'r3-bo-sync-2',
  pg_temp.r3_bo_payload('r3-bo-sync-2', '[]'::jsonb), pg_temp.grant('cashier'));
SELECT pg_temp.apply();
SELECT pg_temp.stage(
  '88888888-8888-8888-8888-888888888888', 'bulk_order', 'r3-bo-sync-1',
  pg_temp.r3_bo_payload('r3-bo-sync-1', '[]'::jsonb,
    p_checked := true, p_paid := true, p_released := true),
  pg_temp.grant('owner'));
SELECT pg_temp.stage(
  '88888888-8888-8888-8888-888888888888', 'bulk_order', 'r3-bo-sync-2',
  pg_temp.r3_bo_payload('r3-bo-sync-2', '[]'::jsonb,
    p_checked := true, p_released := true),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('sync lands paid + released in one save',
  EXISTS (
    SELECT 1 FROM public.bulk_orders
     WHERE customer_id = '88888888-8888-8888-8888-888888888888'
       AND id = 'r3-bo-sync-1' AND released_at IS NOT NULL
       AND paid_step_at IS NOT NULL));
SELECT pg_temp.expect_true('sync lands a release without the paid step',
  pg_temp.verdict('bulk_order', 'r3-bo-sync-2') LIKE 'APPLIED%'
  AND EXISTS (
    SELECT 1 FROM public.bulk_orders
     WHERE customer_id = '88888888-8888-8888-8888-888888888888'
       AND id = 'r3-bo-sync-2' AND released_at IS NOT NULL
       AND paid_step_at IS NULL)); -- Round 5: C6

-- ============================================================ EDIT =======
-- B4: the edit is applied, not just recorded. A real sale first.

SELECT public.pos_create_sale(
  '88888888-8888-8888-8888-888888888888', 'r3-cashier', 'fp-r31',
  'r3-shift', 'R3-001',
  '[{"id":"r3-si-1","product_id":"r3-prod","product_name_snapshot":"R3 Prod",
     "unit_price_snapshot_minor_units":5000,"quantity_text":"2",
     "billing_quantity_milliunits":2000,"unit_factor_milliunits":1000,
     "line_discount_minor_units":0,"line_total_minor_units":10000,
     "stock_store_id":"r3-store"}]'::jsonb,
  'CASH', 0, 10000, NULL, 'r3-sale-1', NULL, NULL, false, NULL);

SELECT pg_temp.expect_true('sale created, stock deducted',
  pg_temp.stock() = 98000, pg_temp.stock()::text);
SELECT pg_temp.expect_true('sale edit count starts at zero',
  (SELECT edit_count FROM public.sales
    WHERE customer_id = '88888888-8888-8888-8888-888888888888'
      AND id = 'r3-sale-1') = 0);

-- Revision 1: one unit returned. The payload carries a deliberately wrong
-- totals object to prove the core recomputes from lines and payments.
SELECT public.pos_sale_edit_apply_core(
  '88888888-8888-8888-8888-888888888888', 'r3-cashier',
  jsonb_build_object(
    'sale_id', 'r3-sale-1',
    'revision_id', 'r3-rev-1',
    'revision_no', 1,
    'kind', 'ITEMS',
    'note', 'customer returned one',
    'lines', '[{"product_id":"r3-prod","quantity_milliunits":1000,
                "unit_price_minor_units":5000}]'::jsonb,
    'payments', '[{"method":"CASH","amount_minor_units":5000}]'::jsonb,
    'totals', '{"subtotal":99999,"total":99999}'::jsonb));

SELECT pg_temp.expect_true('lines rewritten from the payload',
  (SELECT count(*) FROM public.sale_items
    WHERE customer_id = '88888888-8888-8888-8888-888888888888'
      AND sale_id = 'r3-sale-1'
      AND billing_quantity_milliunits = 1000) = 1);
SELECT pg_temp.expect_true('R3-G3 edited quantity_text carries the billed unit',
  (SELECT quantity_text FROM public.sale_items
    WHERE customer_id = '88888888-8888-8888-8888-888888888888'
      AND sale_id = 'r3-sale-1'
      AND billing_quantity_milliunits = 1000) = '1 Piece');
SELECT pg_temp.expect_true('totals recomputed from lines, client totals ignored',
  (SELECT total_minor_units FROM public.sales
    WHERE customer_id = '88888888-8888-8888-8888-888888888888'
      AND id = 'r3-sale-1') = 5000);
SELECT pg_temp.expect_true('returned stock posted once through SALE_EDIT',
  pg_temp.stock() = 99000, pg_temp.stock()::text);
SELECT pg_temp.expect_true('stock operation carries the revision',
  EXISTS (
    SELECT 1 FROM public.stock_operations
     WHERE customer_id = '88888888-8888-8888-8888-888888888888'
       AND id = 'r3-rev-1' AND source_kind = 'SALE_EDIT'
       AND source_id = 'r3-rev-1'));
SELECT pg_temp.expect_true('payment delta dated now',
  EXISTS (
    SELECT 1 FROM public.sale_payment_changes
     WHERE customer_id = '88888888-8888-8888-8888-888888888888'
       AND sale_id = 'r3-sale-1' AND method = 'CASH'
       AND delta_minor_units = -5000
       AND revision_id = 'r3-rev-1'
       AND created_at IS NOT NULL));
SELECT pg_temp.expect_true('header edit metadata stamped',
  (SELECT edit_count FROM public.sales
    WHERE customer_id = '88888888-8888-8888-8888-888888888888'
      AND id = 'r3-sale-1') = 1
  AND EXISTS (
    SELECT 1 FROM public.sales
     WHERE customer_id = '88888888-8888-8888-8888-888888888888'
       AND id = 'r3-sale-1' AND edited_at IS NOT NULL));

-- Idempotent replay changes nothing.
SELECT pg_temp.expect_true('replay is a no-op',
  (public.pos_sale_edit_apply_core(
     '88888888-8888-8888-8888-888888888888', 'r3-cashier',
     jsonb_build_object(
       'sale_id', 'r3-sale-1', 'revision_id', 'r3-rev-1', 'revision_no', 1,
       'lines', '[{"product_id":"r3-prod","quantity_milliunits":1000,
                   "unit_price_minor_units":5000}]'::jsonb,
       'payments', '[{"method":"CASH","amount_minor_units":5000}]'::jsonb))
   ->>'replayed')::boolean);
SELECT pg_temp.expect_true('replay does not double the stock return',
  pg_temp.stock() = 99000, pg_temp.stock()::text);
SELECT pg_temp.expect_true('replay does not bump the revision count',
  (SELECT count(*) FROM public.sale_revisions
    WHERE customer_id = '88888888-8888-8888-8888-888888888888'
      AND sale_id = 'r3-sale-1') = 1);

-- Refused: an edit that would drive stock below zero.
SELECT pg_temp.expect_error('edit refused when stock would go below zero',
  $q$SELECT public.pos_sale_edit_apply_core(
       '88888888-8888-8888-8888-888888888888', 'r3-cashier',
       jsonb_build_object(
         'sale_id', 'r3-sale-1', 'revision_id', 'r3-rev-x',
         'revision_no', 2,
         'lines', '[{"product_id":"r3-prod","quantity_milliunits":150000,
                     "unit_price_minor_units":5000}]'::jsonb,
         'payments', '[{"method":"CASH","amount_minor_units":750000}]'::jsonb))$q$,
  'Insufficient stock');

-- Refused: below what was already handed over on a collect-later sale.
INSERT INTO public.sale_pickups
  (customer_id, id, sale_id, sale_item_id, kind, quantity_milliunits,
   refund_minor_units, shift_id, created_by)
VALUES ('88888888-8888-8888-8888-888888888888', 'r3-pk-1', 'r3-sale-1',
        (SELECT id FROM public.sale_items
          WHERE customer_id = '88888888-8888-8888-8888-888888888888'
            AND sale_id = 'r3-sale-1' LIMIT 1),
        'PICKUP', 500, 0, 'r3-shift', 'r3-cashier');
SELECT pg_temp.expect_error('edit refused below the collected quantity',
  $q$SELECT public.pos_sale_edit_apply_core(
       '88888888-8888-8888-8888-888888888888', 'r3-cashier',
       jsonb_build_object(
         'sale_id', 'r3-sale-1', 'revision_id', 'r3-rev-y',
         'revision_no', 2,
         'lines', '[{"product_id":"r3-prod","quantity_milliunits":300,
                     "unit_price_minor_units":5000}]'::jsonb,
         'payments', '[{"method":"CASH","amount_minor_units":1500}]'::jsonb))$q$,
  'already handed over');

-- Refused: a voided sale can never be edited.
UPDATE public.sales SET status = 'VOIDED'
 WHERE customer_id = '88888888-8888-8888-8888-888888888888'
   AND id = 'r3-sale-1';
SELECT pg_temp.expect_error('edit refused on a voided sale',
  $q$SELECT public.pos_sale_edit_apply_core(
       '88888888-8888-8888-8888-888888888888', 'r3-cashier',
       jsonb_build_object(
         'sale_id', 'r3-sale-1', 'revision_id', 'r3-rev-z',
         'revision_no', 2,
         'lines', '[{"product_id":"r3-prod","quantity_milliunits":1000,
                     "unit_price_minor_units":5000}]'::jsonb,
         'payments', '[{"method":"CASH","amount_minor_units":5000}]'::jsonb))$q$,
  'voided sale cannot be edited');
UPDATE public.sales SET status = 'COMPLETED'
 WHERE customer_id = '88888888-8888-8888-8888-888888888888'
   AND id = 'r3-sale-1';

-- Refused: a stale expected revision (another device edited first).
SELECT pg_temp.expect_error('stale revision refused',
  $q$SELECT public.pos_sale_edit_apply_core(
       '88888888-8888-8888-8888-888888888888', 'r3-cashier',
       jsonb_build_object(
         'sale_id', 'r3-sale-1', 'revision_id', 'r3-rev-s',
         'expected_revision', 0, 'revision_no', 1,
         'lines', '[{"product_id":"r3-prod","quantity_milliunits":1000,
                     "unit_price_minor_units":5000}]'::jsonb,
         'payments', '[{"method":"CASH","amount_minor_units":5000}]'::jsonb))$q$,
  'changed on another device');

-- Refused: loan needs a saved customer.
SELECT pg_temp.expect_error('loan refused without a saved customer',
  $q$SELECT public.pos_sale_edit_apply_core(
       '88888888-8888-8888-8888-888888888888', 'r3-cashier',
       jsonb_build_object(
         'sale_id', 'r3-sale-1', 'revision_id', 'r3-rev-l',
         'revision_no', 2,
         'lines', '[{"product_id":"r3-prod","quantity_milliunits":1000,
                     "unit_price_minor_units":5000}]'::jsonb,
         'payments', '[{"method":"LOAN","amount_minor_units":5000}]'::jsonb))$q$,
  'saved customer');

-- Cross-tenant: tenant B cannot replay or read tenant A's revision.
SELECT pg_temp.expect_error('cross-tenant replay refused',
  $q$SELECT public.pos_sale_edit_apply_core(
       '77777777-7777-7777-7777-777777777777', 'r3-b-owner',
       jsonb_build_object(
         'sale_id', 'r3-sale-1', 'revision_id', 'r3-rev-1',
         'revision_no', 1,
         'lines', '[{"product_id":"r3-prod","quantity_milliunits":1000,
                     "unit_price_minor_units":5000}]'::jsonb,
         'payments', '[{"method":"CASH","amount_minor_units":5000}]'::jsonb))$q$,
  'Sale not found');

-- RLS: the ledger is invisible to anon (no policies, exactly like
-- sale_payments — a denied SELECT or an empty one both mean hidden).
DO $$
DECLARE
  v_rows bigint;
BEGIN
  SET LOCAL ROLE anon;
  BEGIN
    SELECT count(*) INTO v_rows FROM public.sale_revisions;
  EXCEPTION WHEN insufficient_privilege THEN
    v_rows := 0;
  END;
  IF v_rows <> 0 THEN
    RAISE EXCEPTION 'anon can read another tenant''s sale revisions';
  END IF;
  BEGIN
    SELECT count(*) INTO v_rows FROM public.sale_payment_changes;
  EXCEPTION WHEN insufficient_privilege THEN
    v_rows := 0;
  END;
  IF v_rows <> 0 THEN
    RAISE EXCEPTION 'anon can read another tenant''s payment changes';
  END IF;
  RESET ROLE;
END $$;
SELECT pg_temp.expect_true('RLS hides the ledger from anon', true);

-- ============================================================ SYNC =======
-- The pushed 'sale_edit' entity applies through pos_sync_apply, and a
-- refused edit is one rejected entry — the rest of the batch still lands.

SELECT pg_temp.stage(
  '88888888-8888-8888-8888-888888888888', 'sale_edit', 'r3-rev-2',
  jsonb_build_object(
    'revision_id', 'r3-rev-2',
    'sale_id', 'r3-sale-1',
    'revision_no', 2,
    'kind', 'ITEMS',
    'lines', '[{"product_id":"r3-prod","quantity_milliunits":1500,
                "unit_price_minor_units":5000}]'::jsonb,
    'payments', '[{"method":"CASH","amount_minor_units":7500}]'::jsonb),
  pg_temp.grant('owner'));
SELECT pg_temp.stage(
  '88888888-8888-8888-8888-888888888888', 'sale_edit', 'r3-rev-bad',
  jsonb_build_object(
    'revision_id', 'r3-rev-bad',
    'sale_id', 'r3-sale-1',
    'revision_no', 9,
    'kind', 'ITEMS',
    'lines', '[{"product_id":"r3-prod","quantity_milliunits":100,
                "unit_price_minor_units":5000}]'::jsonb,
    'payments', '[{"method":"CASH","amount_minor_units":500}]'::jsonb),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('pushed sale_edit applies',
  pg_temp.verdict('sale_edit', 'r3-rev-2') = 'APPLIED:');
SELECT pg_temp.expect_true('pushed edit rewrote lines and totals',
  (SELECT total_minor_units FROM public.sales
    WHERE customer_id = '88888888-8888-8888-8888-888888888888'
      AND id = 'r3-sale-1') = 7500
  AND (SELECT edit_count FROM public.sales
    WHERE customer_id = '88888888-8888-8888-8888-888888888888'
      AND id = 'r3-sale-1') = 2
  AND pg_temp.stock() = 98500, pg_temp.stock()::text);
SELECT pg_temp.expect_true('refused edit is a per-entry rejection',
  pg_temp.verdict('sale_edit', 'r3-rev-bad') LIKE 'REJECTED%');

-- ============================================================ VOID =======
-- B3: cash-movement voids move the drawer only when approved.

-- A PENDING request alone leaves every figure alone; approval drops
-- pos_expected_cash and the Addis register day by the amount; rejection
-- keeps it; a cashier cannot approve; a blank reason is refused.

SELECT pg_temp.cashmv('r3-cm-1', 'DEPOSIT', 5000);
-- opening 10000 + sale cash 7500 + deposit 5000
SELECT pg_temp.expect_true('deposit counts before the void',
  pg_temp.expected_cash() = 22500, pg_temp.expected_cash()::text);

DO $$
BEGIN
  BEGIN
    PERFORM public.pos_cash_movement_void_request(
      '88888888-8888-8888-8888-888888888888', 'r3-cashier', 'r3-cm-1', '  ');
    RAISE EXCEPTION 'FAIL blank reason accepted';
  EXCEPTION
    WHEN OTHERS THEN
      IF SQLERRM NOT LIKE '%reason is required%' THEN
        RAISE EXCEPTION 'FAIL blank reason: unexpected error %', SQLERRM;
      END IF;
  END;
END $$;
SELECT pg_temp.expect_true('blank reason refused', true);

-- A cashier's request is PENDING and the money stays counted.
SELECT public.pos_cash_movement_void_request(
  '88888888-8888-8888-8888-888888888888', 'r3-cashier', 'r3-cm-1', 'wrong note');
SELECT pg_temp.expect_true('pending request leaves the drawer alone',
  pg_temp.expected_cash() = 22500, pg_temp.expected_cash()::text);
SELECT pg_temp.expect_error('cashier cannot approve a void',
  $q$SELECT public.pos_cash_movement_void_approve(
       '88888888-8888-8888-8888-888888888888', 'r3-cashier', 'r3-cm-1')$q$,
  'Only the owner');

SELECT public.pos_cash_movement_void_approve(
  '88888888-8888-8888-8888-888888888888', 'r3-owner', 'r3-cm-1');
SELECT pg_temp.expect_true('approval drops expected cash by the amount',
  pg_temp.expected_cash() = 17500, pg_temp.expected_cash()::text);

-- Reject keeps the money counted.
SELECT pg_temp.cashmv('r3-cm-2', 'DEPOSIT', 3000);
SELECT public.pos_cash_movement_void_request(
  '88888888-8888-8888-8888-888888888888', 'r3-cashier', 'r3-cm-2', 'mistake');
SELECT public.pos_cash_movement_void_reject(
  '88888888-8888-8888-8888-888888888888', 'r3-owner', 'r3-cm-2');
SELECT pg_temp.expect_true('rejected void keeps the money counted',
  pg_temp.expected_cash() = 20500, pg_temp.expected_cash()::text);

-- pos_shift_summary carries the same exclusion.
SELECT pg_temp.expect_true('shift summary excludes the approved void',
  ((public.pos_shift_summary(
      '88888888-8888-8888-8888-888888888888', 'r3-shift')->>'deposits')::bigint)
    = 3000);

-- A pushed cash_movement payload can carry a PENDING request as data but
-- never a decision: the apply path ignores APPROVED/REJECTED stamps.
SELECT pg_temp.stage(
  '88888888-8888-8888-8888-888888888888', 'cash_movement', 'r3-cm-push-1',
  jsonb_build_object(
    'cash_movement', jsonb_build_object(
      'type', 'DEPOSIT',
      'amount_minor_units', 1000,
      'reason', 'pushed deposit',
      'created_at', now(),
      'void_status', 'APPROVED',
      'voided_by', 'r3-cashier',
      'voided_at', now())),
  pg_temp.grant('cashier'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('pushed movement cannot self-approve its void',
  EXISTS (
    SELECT 1 FROM public.cash_movements
     WHERE customer_id = '88888888-8888-8888-8888-888888888888'
       AND id = 'r3-cm-push-1'
       AND (void_status IS NULL OR void_status <> 'APPROVED')));

-- ========================================================= REGISTER ======
-- B5: Addis-day register. drawer_end(d) = drawer_start(d+1) by construction.

WITH d AS (
  SELECT (now() AT TIME ZONE 'Africa/Addis_Ababa')::date AS day
), days AS (
  SELECT
    (SELECT (x->>'drawer_end')::bigint
       FROM jsonb_array_elements(
         public.pos_register_days('88888888-8888-8888-8888-888888888888',
           d.day, d.day)) x) AS end_d,
    (SELECT (x->>'drawer_start')::bigint
       FROM jsonb_array_elements(
         public.pos_register_days('88888888-8888-8888-8888-888888888888',
           d.day + 1, d.day + 1)) x) AS start_next
  FROM d
)
SELECT pg_temp.expect_true('drawer_end(d) = drawer_start(d+1)',
  (SELECT end_d = start_next FROM days));

SELECT pg_temp.expect_true('register day carries the day flows',
  EXISTS (
    SELECT 1 FROM jsonb_array_elements(
      public.pos_register_days('88888888-8888-8888-8888-888888888888',
        (now() AT TIME ZONE 'Africa/Addis_Ababa')::date,
        (now() AT TIME ZONE 'Africa/Addis_Ababa')::date)) x
     WHERE (x->>'cash_sales')::bigint = 7500
       AND (x->>'sales_count')::bigint = 1
       AND (x->>'cash_payment_changes')::bigint = -2500
       AND (x->>'credits_in')::bigint = 4000
       AND (x->>'debits_count')::bigint = 0
       AND (x->>'voided_count')::bigint = 0));

-- ===================================================== R3-G4 CANCEL ======
-- A collect-later line may already be 1000 milliunits out at the warehouse.
-- Cancelling all 2000 waiting milliunits must consume that outstanding part
-- in the same transaction instead of refunding a line nobody can collect.
SELECT public.pos_create_sale(
  '88888888-8888-8888-8888-888888888888', 'r3-owner', 'fp-r31', 'r3-shift',
  'R3-PICKUP',
  '[{"id":"r3-pickup-line","product_id":"r3-prod",
     "product_name_snapshot":"R3 Prod","unit_price_snapshot_minor_units":5000,
     "quantity_text":"2 Piece","billing_quantity_milliunits":2000,
     "unit_factor_milliunits":1000,"line_discount_minor_units":0,
     "line_total_minor_units":10000,"stock_store_id":"r3-store"}]'::jsonb,
  'LOAN', 0, 10000, 'R3 Debtor', 'r3-sale-pickup',
  NULL, 'r3-debtor', true, NULL);

DO $$
DECLARE
  v_item text;
BEGIN
  SELECT id INTO v_item FROM public.sale_items
   WHERE customer_id = '88888888-8888-8888-8888-888888888888'
     AND sale_id = 'r3-sale-pickup';
  INSERT INTO public.picklists
    (id, customer_id, customer_name, created_by)
  VALUES ('r3-picklist', '88888888-8888-8888-8888-888888888888',
          'R3 Debtor', 'r3-owner');
  INSERT INTO public.picklist_items
    (id, customer_id, picklist_id, product_name, requested_qty, taken_qty,
     sale_item_id, pickup_milliunits, pickup_store_id)
  VALUES ('r3-picklist-item', '88888888-8888-8888-8888-888888888888',
          'r3-picklist', 'R3 Prod', 2, 0, v_item, 1000, 'r3-store');
END $$;

SELECT pg_temp.expect_true('R3-G4 warehouse line holds 1000 before cancel',
  EXISTS (
    SELECT 1 FROM public.picklist_items
     WHERE customer_id = '88888888-8888-8888-8888-888888888888'
       AND id = 'r3-picklist-item'
       AND sale_item_id = 'r3-pickup-line'
       AND pickup_milliunits = 1000
       AND deleted_at IS NULL));

SELECT public.pos_pickup_cancel_core(
  '88888888-8888-8888-8888-888888888888', 'r3-owner', 'r3-sale-pickup',
  jsonb_build_array(jsonb_build_object(
    'sale_item_id', 'r3-pickup-line', 'quantity_milliunits', 2000)),
  'CASH', 'R3-G4 full waiting cancel');

SELECT pg_temp.expect_true('R3-G4 full waiting quantity cancelled',
  EXISTS (
    SELECT 1 FROM public.sale_pickups
     WHERE customer_id = '88888888-8888-8888-8888-888888888888'
       AND sale_id = 'r3-sale-pickup' AND kind = 'CANCEL'
       AND sale_item_id = 'r3-pickup-line'
       AND quantity_milliunits = 2000));
SELECT pg_temp.expect_true('R3-G4 warehouse line released in-transaction',
  EXISTS (
    SELECT 1 FROM public.picklist_items
     WHERE customer_id = '88888888-8888-8888-8888-888888888888'
       AND id = 'r3-picklist-item'
       AND pickup_milliunits = 0
       AND deleted_at IS NOT NULL));
SELECT pg_temp.expect_true('R3-G4 nothing left waiting after full cancel',
  NOT EXISTS (
    SELECT 1
      FROM public.pos_list_waiting_pickups(
             '88888888-8888-8888-8888-888888888888', 'r3-owner', NULL) w,
           jsonb_array_elements(w->'orders') o,
           jsonb_array_elements(o->'lines') l
     WHERE o->>'sale_id' = 'r3-sale-pickup'
       AND (l->>'waiting_milliunits')::bigint > 0));

ROLLBACK;

SELECT pg_temp.expect_true('round3 suite finished', true);
