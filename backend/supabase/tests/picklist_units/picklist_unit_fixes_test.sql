-- (auto-picklists and multi-unit products), on the REAL replayed
-- schema:
--
--   4.2  PK-02  pos_void_sale / pos_approve_void cancel (tombstone) the open
--               picklist generated for the voided sale; a COMPLETED picklist
--               and manual picklists are left alone.
--   4.3  PK-03  a cashier with only "pos" may sync the picklist a sale made
--               (sale-linked, PENDING, nothing taken) but not a manual
--               picklist and not a completion.
--   4.5  Unit sizes (owner decision 2026-12-13):
--               a product sync that changes the factor chain of a stocked
--               product is applied (the device pushes its own rescale
--               adjustments); pos_update_product_unit_chain keeps the
--               biggest-unit count by posting ADJUSTMENT movements, rescales
--               reorder thresholds, moves nothing on a relabel, and waits for
--               an open stocktake.
--   4.7  Web stocktake confirm: pos_confirm_stocktake posts the
--               counted difference, is idempotent, refuses a stale count and
--               a cancelled stocktake.
--   4.6  pos_product_summary sums quantities in smallest-unit
--               milliunits and names that unit.
--
-- Never run against production.
-- psql -v ON_ERROR_STOP=1 -f picklist_unit_fixes_test.sql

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
  p_device   text DEFAULT 'fp-pu1',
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
  p_customer uuid DEFAULT 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4',
  p_device   text    DEFAULT 'fp-pu1'
) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT public.pos_sync_apply(p_customer, 500, p_device);
$$;

CREATE OR REPLACE FUNCTION pg_temp.verdict(
  p_type text, p_id text,
  p_customer uuid DEFAULT 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4'
) RETURNS text
LANGUAGE sql AS $$
  SELECT apply_status || ':' || COALESCE(apply_error, '')
  FROM public.sync_mirror
  WHERE customer_id = p_customer
    AND entity_type = p_type AND entity_id = p_id;
$$;


-- ---------------------------------------------------------------- seed --
BEGIN;

DELETE FROM actor_grants WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';
DELETE FROM sync_mirror WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';
DELETE FROM picklist_items WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';
DELETE FROM picklists WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';
DELETE FROM sale_payments WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';
DELETE FROM void_requests WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';
DELETE FROM stock_movements WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';
DELETE FROM sale_items WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';
DELETE FROM sales WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';
DELETE FROM shifts WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';
DELETE FROM store_inventory WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';
DELETE FROM pos_products WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';
DELETE FROM stores WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';
DELETE FROM pos_audit_logs WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';
DELETE FROM cash_movements WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';
DELETE FROM credit_repayments WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';
DELETE FROM pos_customers WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';
DELETE FROM pos_users WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';
DELETE FROM device_registrations WHERE activation_code = 'PU-CODE-AAAA-BBBB-CCCC-DDDD';
DELETE FROM licenses WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';
DELETE FROM customers WHERE id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4';

INSERT INTO customers (id, name) VALUES ('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'Picklist Units Shop');
INSERT INTO licenses (activation_code, customer_id, seat_limit)
VALUES ('PU-CODE-AAAA-BBBB-CCCC-DDDD', 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 2);
INSERT INTO device_registrations
  (activation_code, device_fingerprint, device_name)
VALUES ('PU-CODE-AAAA-BBBB-CCCC-DDDD', 'fp-pu1', 'till 1');

INSERT INTO pos_users
  (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
VALUES
  ('pu-owner', 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'puowner', 'OWNER', 's', 'h-pu-owner', true, '[]'::jsonb),
  ('pu-cash', 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pucash', 'CASHIER', 's', 'h-pu-cash', true,
   '["pos"]'::jsonb),
  ('pu-wh', 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'puwh', 'CASHIER', 's', 'h-pu-wh', true,
   '["warehouse","warehouse_fill"]'::jsonb),
  ('pu-lists', 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pulists', 'CASHIER', 's', 'h-pu-lists', true,
   '["warehouse"]'::jsonb);

CREATE TEMP TABLE IF NOT EXISTS pu_grants (label text PRIMARY KEY, token text NOT NULL);
TRUNCATE pu_grants;
INSERT INTO pu_grants (label, token)
SELECT 'owner', (public.pos_issue_actor_grant('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'fp-pu1', 3600)->>'grant');
INSERT INTO pu_grants (label, token)
SELECT 'cash', (public.pos_issue_actor_grant('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-cash', 'fp-pu1', 3600)->>'grant');
INSERT INTO pu_grants (label, token)
SELECT 'wh', (public.pos_issue_actor_grant('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-wh', 'fp-pu1', 3600)->>'grant');
INSERT INTO pu_grants (label, token)
SELECT 'lists', (public.pos_issue_actor_grant('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-lists', 'fp-pu1', 3600)->>'grant');

CREATE OR REPLACE FUNCTION pg_temp.grant(p_label text) RETURNS text
LANGUAGE sql AS $$ SELECT token FROM pu_grants WHERE label = p_label $$;

INSERT INTO shifts (id, customer_id, cashier_id, status, opening_cash_minor_units,
                    device_id, opened_at)
VALUES ('pu-shift', 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'OPEN', 0, 'fp-pu1', now());

-- Two manual-line sales the picklists can point at.
DO $$
DECLARE i int;
BEGIN
  FOR i IN 1..3 LOOP
    PERFORM public.pos_create_sale(
      'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'fp-pu1', 'pu-shift', 'PU-R-' || i,
      jsonb_build_array(jsonb_build_object(
        'id', 'pu-li-' || i, 'product_id', 'MANUAL',
        'product_name_snapshot', 'Rice', 'quantity_text', '1',
        'unit_price_snapshot_minor_units', 1000,
        'line_total_minor_units', 1000)),
      'CASH', 0, 1000, NULL, 'pu-sale-' || i, NULL, NULL);
  END LOOP;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.picklist(
  p_id text, p_sale text, p_status text, p_at timestamptz
) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('picklist', jsonb_build_object(
    'id', p_id, 'customer_name', 'Walk-in customer', 'status', p_status,
    'sale_id', p_sale, 'created_at', p_at::text, 'updated_at', p_at::text));
$$;

CREATE OR REPLACE FUNCTION pg_temp.picklist_item(
  p_id text, p_list text, p_taken int, p_at timestamptz
) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('picklist_item', jsonb_build_object(
    'id', p_id, 'picklist_id', p_list, 'product_name', 'Rice',
    'requested_qty', 2, 'taken_qty', p_taken, 'unit', 'Piece',
    'updated_at', p_at::text));
$$;

-- ================================================================= 4.3 ====
SELECT pg_temp.stage('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'picklist', 'pu-pl-1',
  pg_temp.picklist('pu-pl-1', 'pu-sale-1', 'PENDING', now()),
  pg_temp.grant('cash'));
SELECT pg_temp.stage('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'picklist_item', 'pu-pi-1',
  pg_temp.picklist_item('pu-pi-1', 'pu-pl-1', 0, now()),
  pg_temp.grant('cash'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('4.3a pos-only actor syncs a sale-linked picklist',
  pg_temp.verdict('picklist', 'pu-pl-1') = 'APPLIED:'
  AND pg_temp.verdict('picklist_item', 'pu-pi-1') = 'APPLIED:',
  pg_temp.verdict('picklist', 'pu-pl-1') || ' / '
  || pg_temp.verdict('picklist_item', 'pu-pi-1'));

SELECT pg_temp.stage('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'picklist', 'pu-pl-manual',
  pg_temp.picklist('pu-pl-manual', NULL, 'PENDING', now()),
  pg_temp.grant('cash'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('4.3b pos-only actor cannot sync a manual picklist',
  pg_temp.verdict('picklist', 'pu-pl-manual') LIKE 'REJECTED:%',
  pg_temp.verdict('picklist', 'pu-pl-manual'));

SELECT pg_temp.stage('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'picklist', 'pu-pl-1',
  pg_temp.picklist('pu-pl-1', 'pu-sale-1', 'COMPLETED', now() + interval '1 minute'),
  pg_temp.grant('cash'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('4.3c pos-only actor cannot complete a picklist',
  pg_temp.verdict('picklist', 'pu-pl-1') LIKE 'REJECTED:%'
  AND (SELECT status FROM picklists WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-pl-1')
      = 'PENDING',
  pg_temp.verdict('picklist', 'pu-pl-1'));

SELECT pg_temp.stage('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'picklist_item', 'pu-pi-1',
  pg_temp.picklist_item('pu-pi-1', 'pu-pl-1', 2, now() + interval '1 minute'),
  pg_temp.grant('cash'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('4.3d pos-only actor cannot tick taken quantities',
  pg_temp.verdict('picklist_item', 'pu-pi-1') LIKE 'REJECTED:%',
  pg_temp.verdict('picklist_item', 'pu-pi-1'));

SELECT pg_temp.stage('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'picklist_item', 'pu-pi-1',
  pg_temp.picklist_item('pu-pi-1', 'pu-pl-1', 1, now() + interval '90 seconds'),
  pg_temp.grant('lists'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('4.3d2 Make lists alone cannot give',
  pg_temp.verdict('picklist_item', 'pu-pi-1') LIKE 'REJECTED:%Give from orders%',
  pg_temp.verdict('picklist_item', 'pu-pi-1'));

SELECT pg_temp.stage('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'picklist_item', 'pu-pi-1',
  pg_temp.picklist_item('pu-pi-1', 'pu-pl-1', 1, now() + interval '2 minutes'),
  pg_temp.grant('wh'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('4.3e warehouse actor still ticks quantities',
  pg_temp.verdict('picklist_item', 'pu-pi-1') = 'APPLIED:',
  pg_temp.verdict('picklist_item', 'pu-pi-1'));

-- 4.3f The cashier who edited a sale may change that sale's own list only.
SELECT pg_temp.expect_true('4.3f no edit, no right',
  NOT public.pos_edited_the_sale_of_list('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-cash', 'pu-pl-1', 'pu-sale-1'));
CREATE OR REPLACE FUNCTION pg_temp.list_is(p_label text, p_want text) RETURNS text
LANGUAGE sql AS $$
  SELECT pg_temp.expect_true(p_label, x.got = p_want, x.got) FROM (
    SELECT i.requested_qty || ' ' || i.taken_qty || ' ' || l.status AS got
    FROM picklist_items i JOIN picklists l ON l.customer_id = i.customer_id AND l.id = i.picklist_id
    WHERE i.customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND i.id = 'pu-pi-1') x;
$$;
SAVEPOINT edited;
INSERT INTO sale_revisions (id, customer_id, sale_id, revision_no, edited_by,
                            edited_at, kind, before_json, after_json)
VALUES ('pu-rev', 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-sale-1', 1,
        'pu-cash', now(), 'RETURN', '{}', '{}');
SELECT pg_temp.expect_true('4.3g the list of the edited sale, not another one',
  public.pos_edited_the_sale_of_list('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-cash', 'pu-pl-1', 'pu-sale-1')
  AND public.pos_edited_the_sale_of_list('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-cash', 'pu-pl-1', NULL)
  AND NOT public.pos_edited_the_sale_of_list('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-cash', 'pu-pl-1', 'pu-sale-2')
  AND NOT public.pos_edited_the_sale_of_list('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-wh', 'pu-pl-1', 'pu-sale-1'));
SELECT pg_temp.stage('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'picklist_item', 'pu-pi-1',
  pg_temp.picklist_item('pu-pi-1', 'pu-pl-1', 1, now() + interval '3 minutes'),
  pg_temp.grant('cash'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('4.3h the edit of that cashier reaches the list',
  pg_temp.verdict('picklist_item', 'pu-pi-1') = 'APPLIED:',
  pg_temp.verdict('picklist_item', 'pu-pi-1'));
ROLLBACK TO edited;

-- 4.3i An edit of the sale and the giving of its goods, made apart: the list
-- asks for what the sale says and keeps what was given, in either order.
CREATE OR REPLACE FUNCTION pg_temp.send(p_asked int, p_given int, p_edit text, p_at interval) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE v_edit jsonb := CASE WHEN p_edit IS NULL THEN '{}' ELSE jsonb_build_object('sale_edit_id', p_edit) END;
BEGIN
  PERFORM pg_temp.stage('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'picklist_item', 'pu-pi-1', v_edit || jsonb_set(
    pg_temp.picklist_item('pu-pi-1', 'pu-pl-1', p_given, now() + p_at),
    '{picklist_item,requested_qty}', to_jsonb(p_asked)), pg_temp.grant('owner'));
  PERFORM pg_temp.stage('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'picklist', 'pu-pl-1', v_edit || pg_temp.picklist('pu-pl-1', 'pu-sale-1',
    CASE WHEN p_given >= p_asked THEN 'COMPLETED' WHEN p_given > 0 THEN 'PARTIAL' ELSE 'PENDING' END,
    now() + p_at), pg_temp.grant('owner'));
  PERFORM pg_temp.apply();
END $$;
INSERT INTO sale_revisions (id, customer_id, sale_id, revision_no, edited_by,
                            edited_at, kind, before_json, after_json)
VALUES ('pu-rev-1', 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-sale-1', 1, 'pu-owner', now(), 'ITEMS', '{}', '{}');
SELECT pg_temp.list_is('4.3i before', '2 1 PARTIAL');
SELECT pg_temp.send(2, 2, NULL, '5 minutes');
SELECT pg_temp.list_is('4.3i all given', '2 2 COMPLETED');
SELECT pg_temp.send(5, 0, 'pu-rev-1', '4 minutes');
SELECT pg_temp.list_is('4.3j an older edit that did not know of it', '5 2 PARTIAL');
SELECT pg_temp.send(2, 3, NULL, '6 minutes');
SELECT pg_temp.list_is('4.3k goods given without knowing the edit', '5 3 PARTIAL');
INSERT INTO sale_revisions (id, customer_id, sale_id, revision_no, edited_by,
                            edited_at, kind, before_json, after_json)
VALUES ('pu-rev-2', 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-sale-1', 2, 'pu-owner', now(), 'ITEMS', '{}', '{}');
SELECT pg_temp.send(1, 0, 'pu-rev-2', '7 minutes');
SELECT pg_temp.list_is('4.3l never asks for less than was given', '3 3 COMPLETED');
SELECT pg_temp.send(5, 0, 'pu-rev-1', '8 minutes');
SELECT pg_temp.list_is('4.3m an edit that is not the last one', '3 3 COMPLETED');
ROLLBACK TO edited;

-- 4.3n The sale has the last word: a device's later "given" message replaces
-- its own edit message on the way, so it says how much without saying why.
CREATE OR REPLACE FUNCTION pg_temp.give(p_line text, p_asked int, p_given int, p_at interval) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.stage('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'picklist_item', 'pu-pi-1',
    jsonb_build_object('picklist_item',
      (pg_temp.picklist_item('pu-pi-1', 'pu-pl-1', p_given, now() + p_at)->'picklist_item')
      || jsonb_build_object('sale_item_id', p_line, 'requested_qty', p_asked)),
    pg_temp.grant('owner'));
  PERFORM pg_temp.apply();
  PERFORM pg_temp.expect_true('4.3n applied', pg_temp.verdict('picklist_item', 'pu-pi-1') = 'APPLIED:',
    pg_temp.verdict('picklist_item', 'pu-pi-1'));
END $$;
UPDATE sale_items SET billing_quantity_milliunits = 2000
WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-li-1';
SELECT pg_temp.give('pu-li-1', 2, 1, '5 minutes');
SELECT pg_temp.list_is('4.3n two sold, one given', '2 1 PARTIAL');
UPDATE sale_items SET billing_quantity_milliunits = 1000
WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-li-1';
SELECT pg_temp.give('pu-li-1', 2, 1, '6 minutes');
SELECT pg_temp.list_is('4.3n one was returned', '1 1 COMPLETED');
UPDATE sale_items SET billing_quantity_milliunits = 5000
WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-li-1';
SELECT pg_temp.give('pu-li-1', 5, 2, '7 minutes');
SELECT pg_temp.list_is('4.3n a finished list opens for more', '5 2 PARTIAL');
SAVEPOINT given;
-- 4.3o The item left the sale: only what was given stays on the list.
SELECT pg_temp.give('pu-li-gone', 5, 2, '8 minutes');
SELECT pg_temp.list_is('4.3o a returned item that was partly given', '2 2 COMPLETED');
ROLLBACK TO given;
SELECT pg_temp.give('pu-li-1', 5, 0, '8 minutes');
SELECT pg_temp.give('pu-li-gone', 5, 0, '9 minutes');
SELECT pg_temp.expect_true('4.3o a returned item leaves the list',
  (SELECT i.deleted_at IS NOT NULL AND l.deleted_at IS NOT NULL
   FROM picklist_items i JOIN picklists l ON l.customer_id = i.customer_id AND l.id = i.picklist_id
   WHERE i.customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND i.id = 'pu-pi-1'));
SELECT pg_temp.give('pu-li-gone', 5, 1, '10 minutes');
SELECT pg_temp.list_is('4.3o but it was given before anyone knew', '1 1 COMPLETED');
ROLLBACK TO edited;

-- ================================================================= 4.2 ====
SELECT public.pos_void_sale('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-sale-1', 'wrong goods');
SELECT pg_temp.expect_true('4.2a void tombstones the open sale picklist',
  (SELECT deleted_at FROM picklists WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-pl-1')
    IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM picklist_items
                  WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND picklist_id = 'pu-pl-1'
                    AND deleted_at IS NULL));

INSERT INTO picklists (id, customer_id, customer_name, status, created_by,
                       sale_id, created_at, updated_at)
VALUES ('pu-pl-done', 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'Walk-in', 'COMPLETED', 'pu-owner', 'pu-sale-2',
        now(), now()),
       ('pu-pl-hand', 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'Walk-in', 'PENDING', 'pu-owner', NULL,
        now(), now());
INSERT INTO picklist_items (id, customer_id, picklist_id, product_name,
                            requested_qty, taken_qty, unit, updated_at)
VALUES ('pu-pi-done', 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-pl-done', 'Soap',
        12, 10, 'Piece', now());
SELECT public.pos_void_sale('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-sale-2', 'wrong goods');
SELECT pg_temp.expect_true('4.2b a completed picklist is left alone',
  (SELECT deleted_at IS NULL AND status = 'COMPLETED' FROM picklists
    WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-pl-done'));
-- 4.2d (client, 2026-12-25): the void puts the stock back by itself, so the
-- warehouse gets no return list any more.
SELECT pg_temp.expect_true('4.2d nothing new goes to the warehouse',
  NOT EXISTS (SELECT 1 FROM picklists
    WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4'
      AND id LIKE 'return:%'));
SELECT pg_temp.expect_true('4.2c manual picklists are never touched',
  (SELECT deleted_at IS NULL FROM picklists
    WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-pl-hand'));

-- 4.2e The daily tidy: only applied copies and finished lists that are old.
SAVEPOINT tidy;
UPDATE picklists SET updated_at = now() - interval '91 days'
WHERE id IN ('pu-pl-done', 'pu-pl-hand');
INSERT INTO sync_mirror (customer_id, entity_type, entity_id, device_id, payload,
                         apply_status, received_at)
SELECT 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'sale', x.id, 'fp-pu1', '{}', x.s,
       now() - x.age
FROM (VALUES ('tidy-old', 'APPLIED', interval '61 days'),
             ('tidy-new', 'APPLIED', interval '59 days'),
             ('tidy-waits', 'PENDING', interval '300 days'),
             ('tidy-no', 'REJECTED', interval '300 days')) x(id, s, age);
SELECT public.pos_tidy('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4');
SELECT pg_temp.expect_true('4.2e old copies and finished lists go, the rest stays',
  (SELECT string_agg(entity_id, ',' ORDER BY entity_id) FROM sync_mirror
    WHERE entity_id LIKE 'tidy-%') = 'tidy-new,tidy-no,tidy-waits'
  AND NOT EXISTS (SELECT 1 FROM picklists WHERE id = 'pu-pl-done')
  AND NOT EXISTS (SELECT 1 FROM picklist_items WHERE id = 'pu-pi-done')
  AND EXISTS (SELECT 1 FROM picklists WHERE id = 'pu-pl-hand')
  AND (SELECT count(*) FROM sales WHERE id = 'pu-sale-2') = 1);
ROLLBACK TO tidy;

-- ================================================================= 4.5 ====
INSERT INTO stores (id, customer_id, name, created_at, updated_at)
VALUES ('pu-store', 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'Main', now(), now());
INSERT INTO pos_products (id, customer_id, name, code, unit,
  selling_price_minor_units, bought_price_minor_units, is_active,
  pack_units_json, created_at, updated_at)
VALUES
  ('pu-carton', 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'Soap', 'S1', 'Carton', 12000, 0, 1,
   '[{"unit":"Piece","factor_milliunits":12000}]',
   now() - interval '1 day', now() - interval '1 day'),
  ('pu-empty', 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'Bare', 'B1', 'Carton', 12000, 0, 1,
   '[{"unit":"Piece","factor_milliunits":12000}]',
   now() - interval '1 day', now() - interval '1 day');
INSERT INTO store_inventory (id, customer_id, store_id, product_id,
  on_hand_milliunits, created_at, updated_at)
VALUES ('pu-stock', 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-store', 'pu-carton', 24000, now(), now());

CREATE OR REPLACE FUNCTION pg_temp.product(
  p_id text, p_name text, p_unit text, p_factor int, p_at timestamptz
) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('product', jsonb_build_object(
    'id', p_id, 'name', p_name, 'code', p_id, 'unit', 'Carton',
    'selling_price_minor_units', 12000, 'is_active', 1,
    'pack_units_json', jsonb_build_array(jsonb_build_object(
      'unit', p_unit, 'factor_milliunits', p_factor))::text,
    'updated_at', p_at::text));
$$;

SELECT pg_temp.stage('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'product', 'pu-carton',
  pg_temp.product('pu-carton', 'Soap', 'Piece', 6000, now()),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('4.5a factor change on a stocked product syncs, stock untouched',
  pg_temp.verdict('product', 'pu-carton') = 'APPLIED:'
  AND (SELECT pack_units_json FROM pos_products
        WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-carton') LIKE '%6000%'
  AND (SELECT on_hand_milliunits FROM store_inventory
        WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-stock') = 24000,
  pg_temp.verdict('product', 'pu-carton'));

SELECT pg_temp.stage('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'product', 'pu-carton',
  pg_temp.product('pu-carton', 'Soap', 'Pcs', 12000, now() + interval '1 minute'),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('4.5b relabelling a stocked product is allowed',
  pg_temp.verdict('product', 'pu-carton') = 'APPLIED:'
  AND (SELECT pack_units_json FROM pos_products
        WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-carton') LIKE '%Pcs%',
  pg_temp.verdict('product', 'pu-carton'));

SELECT pg_temp.stage('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'product', 'pu-empty',
  pg_temp.product('pu-empty', 'Bare', 'Piece', 6000, now()),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('4.5c factor change without stock is applied',
  pg_temp.verdict('product', 'pu-empty') = 'APPLIED:'
  AND (SELECT pack_units_json FROM pos_products
        WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-empty') LIKE '%6000%',
  pg_temp.verdict('product', 'pu-empty'));

-- ================================================================= 4.6 ====
INSERT INTO sales (id, customer_id, receipt_number, cashier_id, device_id,
  shift_id, payment_method, subtotal_minor_units, discount_minor_units,
  total_minor_units, amount_paid_minor_units, change_minor_units, status,
  created_at)
VALUES ('pu-sale-mu', 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'PU-MU-1', 'pu-owner', 'fp-pu1', 'pu-shift',
        'CASH', 29000, 0, 29000, 29000, 0, 'COMPLETED', now());
INSERT INTO sale_items (id, customer_id, sale_id, product_id,
  product_name_snapshot, unit_price_snapshot_minor_units, quantity_text,
  billing_quantity_milliunits, unit_factor_milliunits, line_total_minor_units)
VALUES
  ('pu-mu-1', 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-sale-mu', 'pu-carton', 'Soap', 12000, '2', 2000,
   12000, 24000),
  ('pu-mu-2', 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-sale-mu', 'pu-carton', 'Soap', 1000, '5', 5000,
   1000, 5000);
SELECT pg_temp.expect_true('4.6 2 Carton(12) + 5 Piece = 29 smallest units',
  (SELECT (e->>'qty')::bigint = 29000 AND e->>'unit' = 'Pcs'
     FROM jsonb_array_elements(public.pos_product_summary('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', NULL, NULL)) e
    WHERE e->>'product_name_snapshot' = 'Soap'),
  public.pos_product_summary('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', NULL, NULL)::text);

-- ============================================================ 4.5d-g ====
-- Web path: pu-carton is Carton of 12 Pcs (4.5b) with 24 Pcs = 2 Carton.
UPDATE store_inventory SET reorder_milliunits = 12000
WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-stock';
SELECT pg_temp.expect_true('4.5d total factor math',
  public.pos_pack_total_factor('[{"unit":"Pcs","factor_milliunits":12000}]') = 12000
  AND public.pos_pack_total_factor(NULL) = 1000
  AND public.pos_pack_total_factor(
    '[{"unit":"Pack","factor_milliunits":12000},{"unit":"Pcs","factor_milliunits":10000}]') = 120000
  AND public.pos_rescale_milliunits(61000, 12000, 6000) = 30500,
  '');

SELECT public.pos_update_product_unit_chain(
  'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-carton',
  '[{"unit":"Pcs","factor_milliunits":24000}]');
SELECT pg_temp.expect_true('4.5e 12 -> 24 Pcs per Carton keeps 2 Carton',
  (SELECT on_hand_milliunits = 48000 AND reorder_milliunits = 24000
     FROM store_inventory
    WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-stock')
  AND (SELECT pack_units_json FROM pos_products
        WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-carton') LIKE '%24000%'
  AND (SELECT count(*) = 1 AND bool_and(m.kind = 'ADJUSTMENT_IN'
                                        AND m.quantity_milliunits = 24000
                                        AND m.created_by = 'pu-owner')
         FROM stock_movements m
        WHERE m.customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND m.product_id = 'pu-carton')
  AND EXISTS (SELECT 1 FROM stock_operations o
               WHERE o.customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4'
                 AND o.kind = 'ADJUSTMENT' AND o.status = 'POSTED'
                 AND o.notes LIKE '%count kept%'),
  (SELECT row_to_json(si)::text FROM store_inventory si
    WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-stock'));

SELECT public.pos_update_product_unit_chain(
  'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-carton',
  '[{"unit":"Piece","factor_milliunits":24000}]');
SELECT pg_temp.expect_true('4.5f relabel moves no stock',
  (SELECT on_hand_milliunits FROM store_inventory
    WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-stock') = 48000
  AND (SELECT count(*) FROM stock_movements
        WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND product_id = 'pu-carton') = 1,
  '');

INSERT INTO stock_operations (customer_id, id, kind, status, store_id,
  created_by, created_at)
VALUES ('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-st-draft', 'STOCKTAKE', 'DRAFT', 'pu-store',
        'pu-owner', now());
INSERT INTO stocktake_lines (customer_id, operation_id, product_id,
  counted_milliunits, system_milliunits)
VALUES ('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-st-draft', 'pu-carton', 48000, 48000);
SELECT pg_temp.expect_error('4.5g an open stocktake blocks a unit size change',
  $q$SELECT public.pos_update_product_unit_chain(
    'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-carton',
    '[{"unit":"Piece","factor_milliunits":6000}]')$q$,
  'open stocktake');

-- ================================================================= 4.7 ====
-- pu-st-draft (from 4.5g) counted 48000 vs system 48000; recount to 50000.
UPDATE stocktake_lines SET counted_milliunits = 50000
WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND operation_id = 'pu-st-draft';
SELECT public.pos_confirm_stocktake('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-st-draft');
SELECT public.pos_confirm_stocktake('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-st-draft');
SELECT pg_temp.expect_true('4.7a confirm posts the difference once',
  (SELECT on_hand_milliunits FROM store_inventory
    WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-stock') = 50000
  AND (SELECT status FROM stock_operations
        WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-st-draft') = 'POSTED'
  AND (SELECT count(*) = 1 AND bool_and(kind = 'STOCKTAKE_IN' AND quantity_milliunits = 2000)
         FROM stock_movements
        WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND operation_id = 'pu-st-draft'),
  '');

INSERT INTO stock_operations (customer_id, id, kind, status, store_id,
  created_by, created_at)
VALUES ('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-st-stale', 'STOCKTAKE', 'DRAFT', 'pu-store',
        'pu-owner', now()),
       ('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-st-gone', 'STOCKTAKE', 'CANCELLED', 'pu-store',
        'pu-owner', now());
INSERT INTO stocktake_lines (customer_id, operation_id, product_id,
  counted_milliunits, system_milliunits)
VALUES ('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-st-stale', 'pu-carton', 1000, 49000);
SELECT pg_temp.expect_error('4.7b a stale count is refused',
  $q$SELECT public.pos_confirm_stocktake(
    'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-st-stale')$q$,
  'Recount before confirming');
SELECT pg_temp.expect_error('4.7c a cancelled stocktake cannot be confirmed',
  $q$SELECT public.pos_confirm_stocktake(
    'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-st-gone')$q$,
  'cannot be confirmed');
SELECT pg_temp.expect_true('4.7d refusals moved no stock',
  (SELECT on_hand_milliunits FROM store_inventory
    WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-stock') = 50000,
  '');

-- ================================================================= 4.8 ====
-- Web procurement: same rules as the native repositories.
SELECT public.pos_web_save_supplier('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-sup',
  '{"name":"  Acme Wholesale ","phone":"0911"}'::jsonb, true);
SELECT pg_temp.expect_error('4.8a duplicate supplier name is refused',
  $q$SELECT public.pos_web_save_supplier('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-sup2',
    '{"name":"acme wholesale"}'::jsonb, true)$q$,
  'already exists');
SELECT pg_temp.expect_true('4.8b supplier saved trimmed, audited',
  (SELECT name FROM suppliers WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-sup') = 'Acme Wholesale'
  AND (SELECT count(*) FROM pos_audit_logs
        WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND action = 'SUPPLIER_CREATED') = 1,
  '');

SELECT public.pos_web_save_purchase_order('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-po',
  '{"supplier_id":"pu-sup","store_id":"pu-store","notes":"first"}'::jsonb,
  '[{"product_id":"pu-carton","ordered_milliunits":24000,"unit_cost_minor_units":500},
    {"product_id":"pu-empty","ordered_milliunits":6000,"unit_cost_minor_units":100}]'::jsonb,
  true);
CREATE TEMP TABLE pu_po_line_ids AS
  SELECT product_id, id FROM purchase_order_lines
  WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND order_id = 'pu-po';
SELECT pg_temp.expect_error('4.8c duplicate product on an order is refused',
  $q$SELECT public.pos_web_save_purchase_order('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-po', '{}'::jsonb,
    '[{"product_id":"pu-carton","ordered_milliunits":1000,"unit_cost_minor_units":1},
      {"product_id":"pu-carton","ordered_milliunits":1000,"unit_cost_minor_units":1}]'::jsonb,
    false)$q$,
  'Duplicate product');
SELECT public.pos_web_save_purchase_order('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-po', '{}'::jsonb,
  '[{"product_id":"pu-carton","ordered_milliunits":48000,"unit_cost_minor_units":450}]'::jsonb,
  false);
SELECT pg_temp.expect_true('4.8d restating a draft keeps the kept product''s line id',
  (SELECT count(*) FROM purchase_order_lines WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND order_id = 'pu-po') = 1
  AND (SELECT id FROM purchase_order_lines WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND order_id = 'pu-po')
      = (SELECT id FROM pu_po_line_ids WHERE product_id = 'pu-carton')
  AND (SELECT ordered_milliunits FROM purchase_order_lines
        WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND order_id = 'pu-po') = 48000
  AND (SELECT notes FROM purchase_orders WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-po') = 'first',
  '');

-- A native till restates the same draft with a NEW line id for the kept
-- product (older app) and adds pu-empty back.
SELECT pg_temp.stage('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'purchase_order', 'pu-po',
  jsonb_build_object(
    'purchase_order', jsonb_build_object('id', 'pu-po', 'supplier_id', 'pu-sup',
      'store_id', 'pu-store', 'status', 'DRAFT', 'created_by', 'pu-owner',
      'created_at', now()::text, 'updated_at', now()::text),
    'purchase_order_lines', jsonb_build_array(
      jsonb_build_object('id', 'pu-po-l-new1', 'product_id', 'pu-carton', 'line_no', 0,
        'ordered_milliunits', 12000, 'unit_cost_minor_units', 400),
      jsonb_build_object('id', 'pu-po-l-new2', 'product_id', 'pu-empty', 'line_no', 1,
        'ordered_milliunits', 3000, 'unit_cost_minor_units', 90))),
  pg_temp.grant('owner'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('4.8e a synced draft edit replaces the line set',
  pg_temp.verdict('purchase_order', 'pu-po') = 'APPLIED:'
  AND (SELECT string_agg(id || '=' || ordered_milliunits, ',' ORDER BY line_no)
         FROM purchase_order_lines WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND order_id = 'pu-po')
      = 'pu-po-l-new1=12000,pu-po-l-new2=3000',
  pg_temp.verdict('purchase_order', 'pu-po'));

SELECT public.pos_web_transition_purchase_order('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-po', 'SUBMIT');
SELECT pg_temp.expect_error('4.8f a submitted order cannot be edited',
  $q$SELECT public.pos_web_save_purchase_order('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-po',
    '{"notes":"x"}'::jsonb, NULL, false)$q$,
  'Only draft orders');
SELECT pg_temp.expect_error('4.8g a submitted order cannot be submitted again',
  $q$SELECT public.pos_web_transition_purchase_order('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-po', 'SUBMIT')$q$,
  'Only draft orders can be submitted');
SELECT public.pos_web_set_supplier_archived('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-sup', true);
SELECT pg_temp.expect_error('4.8h an archived supplier cannot be edited',
  $q$SELECT public.pos_web_save_supplier('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-sup',
    '{"phone":"1"}'::jsonb, false)$q$,
  'Archived suppliers cannot be edited');
SELECT pg_temp.expect_error('4.8i an archived supplier takes no new order',
  $q$SELECT public.pos_web_save_purchase_order('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-po2',
    '{"supplier_id":"pu-sup","store_id":"pu-store"}'::jsonb,
    '[{"product_id":"pu-carton","ordered_milliunits":1000,"unit_cost_minor_units":1}]'::jsonb,
    true)$q$,
  'Archived suppliers cannot take new orders');
SELECT public.pos_web_transition_purchase_order('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-po', 'CANCEL', 'wrong supplier');
SELECT pg_temp.expect_true('4.8j cancel is recorded with its reason',
  (SELECT status FROM purchase_orders WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND id = 'pu-po') = 'CANCELLED'
  AND EXISTS (SELECT 1 FROM pos_audit_logs WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4'
                AND action = 'PO_CANCELLED' AND details LIKE '%wrong supplier%'),
  '');
SELECT pg_temp.expect_error('4.8k a cancelled order cannot be cancelled again',
  $q$SELECT public.pos_web_transition_purchase_order('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-owner', 'pu-po', 'CANCEL')$q$,
  'cannot be cancelled');

-- 7a: pos_merge_sale_list_item with undone_qty (given 5, undo 2 -> taken 3, undone 2)
INSERT INTO public.picklists (customer_id, id, customer_name, status, created_by, sale_id, created_at, updated_at)
VALUES ('c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-pl-undo', 'Walk-in', 'IN_PROGRESS', 'pu-owner', 'pu-sale', now(), now());
INSERT INTO public.picklist_items (
  customer_id, id, picklist_id, product_name, requested_qty, taken_qty, undone_qty, qty_scale,
  unit, unit_price_minor_units, line_total_minor_units, sale_item_id, updated_at)
VALUES (
  'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-pli-undo', 'pu-pl-undo', 'Carton item', 5, 3, 2, 1,
  'Carton', 1000, 5000,
  (SELECT id FROM public.sale_items WHERE customer_id = 'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4' AND sale_id = 'pu-sale' LIMIT 1),
  '2026-12-30T10:00:00Z');

SELECT pg_temp.expect_true('7a.1 late message taken 5 undone 0 stays 3',
  (public.pos_merge_sale_list_item(
    'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-pli-undo',
    jsonb_build_object('picklist_item', jsonb_build_object(
      'id', 'pu-pli-undo', 'picklist_id', 'pu-pl-undo', 'product_name', 'Carton item',
      'requested_qty', 5, 'taken_qty', 5, 'undone_qty', 0, 'qty_scale', 1,
      'updated_at', '2026-12-30T09:00:00Z'))
  )->>'taken_qty')::int = 3,
  '');

SELECT pg_temp.expect_true('7a.2 newer message from unaware device taken 8 undone 0 becomes 6',
  (public.pos_merge_sale_list_item(
    'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-pli-undo',
    jsonb_build_object('picklist_item', jsonb_build_object(
      'id', 'pu-pli-undo', 'picklist_id', 'pu-pl-undo', 'product_name', 'Carton item',
      'requested_qty', 8, 'taken_qty', 8, 'undone_qty', 0, 'qty_scale', 1,
      'updated_at', '2026-12-30T11:00:00Z'))
  )->>'taken_qty')::int = 6,
  '');

SELECT pg_temp.expect_true('7a.3 aware device gives 1 more taken 4 undone 2 stays 4',
  (public.pos_merge_sale_list_item(
    'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-pli-undo',
    jsonb_build_object('picklist_item', jsonb_build_object(
      'id', 'pu-pli-undo', 'picklist_id', 'pu-pl-undo', 'product_name', 'Carton item',
      'requested_qty', 5, 'taken_qty', 4, 'undone_qty', 2, 'qty_scale', 1,
      'updated_at', '2026-12-30T11:00:00Z'))
  )->>'taken_qty')::int = 4,
  '');

SELECT pg_temp.expect_true('7a.4 old app without undone_qty gives 1 more taken 4 stays 4',
  (public.pos_merge_sale_list_item(
    'c4c4c4c4-c4c4-c4c4-c4c4-c4c4c4c4c4c4', 'pu-pli-undo',
    jsonb_build_object('picklist_item', jsonb_build_object(
      'id', 'pu-pli-undo', 'picklist_id', 'pu-pl-undo', 'product_name', 'Carton item',
      'requested_qty', 5, 'taken_qty', 4,
      'updated_at', '2026-12-30T11:00:00Z'))
  )->>'taken_qty')::int = 4,
  '');

ROLLBACK;
