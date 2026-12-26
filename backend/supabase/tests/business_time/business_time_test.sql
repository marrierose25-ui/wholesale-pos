-- BIZ-01 (20270108000000_sync_business_time.sql), on the REAL replayed
-- schema: a sale or cash movement synced from a till keeps the time the till
-- recorded it, clamped to [received - 7 days, received + 10 minutes]. Tender
-- rows follow the sale; a replayed push never restamps.
--
-- Never run against production.
-- psql -v ON_ERROR_STOP=1 -f business_time_test.sql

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
  p_device   text DEFAULT 'fp-bt1',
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
  p_customer uuid DEFAULT 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6',
  p_device   text    DEFAULT 'fp-bt1'
) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT public.pos_sync_apply(p_customer, 500, p_device);
$$;

CREATE OR REPLACE FUNCTION pg_temp.verdict(
  p_type text, p_id text,
  p_customer uuid DEFAULT 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6'
) RETURNS text
LANGUAGE sql AS $$
  SELECT apply_status || ':' || COALESCE(apply_error, '')
  FROM public.sync_mirror
  WHERE customer_id = p_customer
    AND entity_type = p_type AND entity_id = p_id;
$$;



-- ---------------------------------------------------------------- seed --
DELETE FROM actor_grants WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6';
DELETE FROM sync_mirror WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6';
DELETE FROM picklist_items WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6';
DELETE FROM picklists WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6';
DELETE FROM sale_payments WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6';
DELETE FROM void_requests WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6';
DELETE FROM stock_movements WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6';
DELETE FROM sale_items WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6';
DELETE FROM sales WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6';
DELETE FROM shifts WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6';
DELETE FROM pos_audit_logs WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6';
DELETE FROM cash_movements WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6';
DELETE FROM credit_repayments WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6';
DELETE FROM pos_customers WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6';
DELETE FROM pos_users WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6';
DELETE FROM device_registrations WHERE activation_code = 'BT-CODE-AAAA-BBBB-CCCC-DDDD';
DELETE FROM licenses WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6';
DELETE FROM customers WHERE id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6';

INSERT INTO customers (id, name) VALUES ('e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6', 'Business Time Shop');
INSERT INTO licenses (activation_code, customer_id, seat_limit)
VALUES ('BT-CODE-AAAA-BBBB-CCCC-DDDD', 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6', 2);
INSERT INTO device_registrations (activation_code, device_fingerprint, device_name)
VALUES ('BT-CODE-AAAA-BBBB-CCCC-DDDD', 'fp-bt1', 'till 1');
INSERT INTO pos_users
  (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
VALUES
  ('bt-owner', 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6', 'btowner', 'OWNER', 's', 'h-bt-owner', true, '[]'::jsonb),
  ('bt-cash', 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6', 'btcash', 'CASHIER', 's', 'h-bt-cash', true,
   '["pos","register"]'::jsonb);

CREATE TEMP TABLE IF NOT EXISTS bt_grants (label text PRIMARY KEY, token text NOT NULL);
TRUNCATE bt_grants;
INSERT INTO bt_grants (label, token)
SELECT 'cash', (public.pos_issue_actor_grant('e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6', 'bt-cash', 'fp-bt1', 3600)->>'grant');

INSERT INTO shifts (id, customer_id, cashier_id, status, opening_cash_minor_units,
                    device_id, opened_at)
VALUES ('bt-shift', 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6', 'bt-owner', 'OPEN', 0, 'fp-bt1', now());

CREATE OR REPLACE FUNCTION pg_temp.sale(p_id text, p_at timestamptz)
RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'sale', jsonb_build_object(
      'id', p_id, 'receipt_number', 'BT-' || p_id, 'cashier_id', 'bt-cash',
      'device_id', 'fp-bt1', 'shift_id', 'bt-shift', 'payment_method', 'CASH',
      'discount_minor_units', 0, 'amount_paid_minor_units', 1000,
      'created_at', to_char(p_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')),
    'items', jsonb_build_array(jsonb_build_object(
      'id', p_id || '-li', 'product_id', 'MANUAL',
      'product_name_snapshot', 'Rice', 'quantity_text', '1',
      'unit_price_snapshot_minor_units', 1000,
      'line_total_minor_units', 1000)),
    'payments', jsonb_build_array(jsonb_build_object(
      'id', p_id || '-pay', 'sale_id', p_id, 'method', 'CASH',
      'amount_minor_units', 1000)));
$$;

CREATE OR REPLACE FUNCTION pg_temp.movement(p_id text, p_at timestamptz)
RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('cash_movement', jsonb_build_object(
    'id', p_id, 'shift_id', 'bt-shift', 'user_id', 'bt-cash',
    'type', 'DEPOSIT', 'amount_minor_units', 500, 'reason', 'float',
    'created_at', to_char(p_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')));
$$;

CREATE OR REPLACE FUNCTION pg_temp.sale_at(p_id text) RETURNS timestamptz
LANGUAGE sql AS $$
  SELECT created_at FROM public.sales WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6' AND id = p_id;
$$;

CREATE OR REPLACE FUNCTION pg_temp.near(a timestamptz, b timestamptz)
RETURNS boolean LANGUAGE sql AS $$
  SELECT a IS NOT NULL AND b IS NOT NULL
     AND abs(extract(epoch FROM a - b)) < 60;
$$;

CREATE TEMP TABLE IF NOT EXISTS bt_times (label text PRIMARY KEY, at timestamptz);
TRUNCATE bt_times;
INSERT INTO bt_times VALUES
  ('yesterday', date_trunc('second', now() - interval '1 day')),
  ('weeks', date_trunc('second', now() - interval '30 days')),
  ('old', now() - interval '4000 days'),
  ('future', now() + interval '7 days');
CREATE OR REPLACE FUNCTION pg_temp.t(p text) RETURNS timestamptz
LANGUAGE sql AS $$ SELECT at FROM bt_times WHERE label = p $$;

SELECT pg_temp.stage('e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6', 'sale', 'bt-s-yday', pg_temp.sale('bt-s-yday', pg_temp.t('yesterday')),
  (SELECT token FROM bt_grants WHERE label = 'cash'));
SELECT pg_temp.stage('e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6', 'sale', 'bt-s-old', pg_temp.sale('bt-s-old', pg_temp.t('old')),
  (SELECT token FROM bt_grants WHERE label = 'cash'));
SELECT pg_temp.stage('e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6', 'sale', 'bt-s-future', pg_temp.sale('bt-s-future', pg_temp.t('future')),
  (SELECT token FROM bt_grants WHERE label = 'cash'));
SELECT pg_temp.stage('e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6', 'cash_movement', 'bt-m-yday', pg_temp.movement('bt-m-yday', pg_temp.t('yesterday')),
  (SELECT token FROM bt_grants WHERE label = 'cash'));
SELECT pg_temp.stage('e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6', 'cash_movement', 'bt-m-old', pg_temp.movement('bt-m-old', pg_temp.t('old')),
  (SELECT token FROM bt_grants WHERE label = 'cash'));
SELECT pg_temp.stage('e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6', 'sale', 'bt-s-weeks', pg_temp.sale('bt-s-weeks', pg_temp.t('weeks')),
  (SELECT token FROM bt_grants WHERE label = 'cash'));
SELECT pg_temp.apply();

SELECT pg_temp.expect_true('6.1a every staged row applied',
  pg_temp.verdict('sale', 'bt-s-yday') = 'APPLIED:'
  AND pg_temp.verdict('sale', 'bt-s-old') = 'APPLIED:'
  AND pg_temp.verdict('sale', 'bt-s-future') = 'APPLIED:'
  AND pg_temp.verdict('cash_movement', 'bt-m-yday') = 'APPLIED:'
  AND pg_temp.verdict('cash_movement', 'bt-m-old') = 'APPLIED:',
  pg_temp.verdict('sale', 'bt-s-yday') || ' / ' || pg_temp.verdict('cash_movement', 'bt-m-yday'));

SELECT pg_temp.expect_true('6.1b a sale made yesterday keeps yesterday',
  pg_temp.sale_at('bt-s-yday') = pg_temp.t('yesterday'),
  pg_temp.sale_at('bt-s-yday')::text);

SELECT pg_temp.expect_true('6.1c its tender rows follow the sale',
  NOT EXISTS (SELECT 1 FROM public.sale_payments
              WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6' AND sale_id = 'bt-s-yday'
                AND created_at <> pg_temp.t('yesterday'))
  AND EXISTS (SELECT 1 FROM public.sale_payments
              WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6' AND sale_id = 'bt-s-yday'));

SELECT pg_temp.expect_true('6.1d a sale from an impossible date gets the time it arrived',
  pg_temp.near(pg_temp.sale_at('bt-s-old'), now()),
  pg_temp.sale_at('bt-s-old')::text);

SELECT pg_temp.expect_true('6.1d2 a sale made offline 30 days ago keeps its day',
  pg_temp.sale_at('bt-s-weeks') = pg_temp.t('weeks'),
  pg_temp.sale_at('bt-s-weeks')::text);

SELECT pg_temp.expect_true('6.1e a sale dated next week is clamped to now + 10 minutes',
  pg_temp.near(pg_temp.sale_at('bt-s-future'), now() + interval '10 minutes'),
  pg_temp.sale_at('bt-s-future')::text);

SELECT pg_temp.expect_true('6.1f a cash movement made yesterday keeps yesterday',
  (SELECT created_at FROM public.cash_movements
   WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6' AND id = 'bt-m-yday') = pg_temp.t('yesterday'));

SELECT pg_temp.expect_true('6.1g a cash movement from an impossible date gets the time it arrived',
  pg_temp.near((SELECT created_at FROM public.cash_movements
                WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6' AND id = 'bt-m-old'),
               now()));

-- A replayed push with a different time changes nothing.
SELECT pg_temp.stage('e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6', 'sale', 'bt-s-yday', pg_temp.sale('bt-s-yday', now() - interval '2 days'),
  (SELECT token FROM bt_grants WHERE label = 'cash'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('6.1h a replayed sale keeps its first booking time',
  pg_temp.sale_at('bt-s-yday') = pg_temp.t('yesterday')
  AND (SELECT count(*) FROM public.sales WHERE customer_id = 'e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6' AND id = 'bt-s-yday') = 1,
  pg_temp.sale_at('bt-s-yday')::text);

-- A missing or unreadable time falls back to the time the cloud booked it.
SELECT pg_temp.stage('e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6', 'sale', 'bt-s-bad',
  jsonb_set(pg_temp.sale('bt-s-bad', now()), '{sale,created_at}', '"not a time"'),
  (SELECT token FROM bt_grants WHERE label = 'cash'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('6.1i an unreadable device time keeps the cloud time',
  pg_temp.verdict('sale', 'bt-s-bad') = 'APPLIED:'
  AND pg_temp.near(pg_temp.sale_at('bt-s-bad'), now()),
  pg_temp.verdict('sale', 'bt-s-bad'));

-- Browser sales (pos-api -> pos_create_sale directly) are untouched.
SELECT public.pos_create_sale('e6e6e6e6-e6e6-e6e6-e6e6-e6e6e6e6e6e6', 'bt-owner', 'web', 'bt-shift', 'BT-WEB-1',
  jsonb_build_array(jsonb_build_object(
    'id', 'bt-web-li', 'product_id', 'MANUAL', 'product_name_snapshot', 'Rice',
    'quantity_text', '1', 'unit_price_snapshot_minor_units', 1000,
    'line_total_minor_units', 1000)),
  'CASH', 0, 1000, NULL, 'bt-web-1', NULL, NULL);
SELECT pg_temp.expect_true('6.1j a browser sale keeps the time it was booked',
  pg_temp.near(pg_temp.sale_at('bt-web-1'), now()));

SELECT 'business time tests passed' AS result;
