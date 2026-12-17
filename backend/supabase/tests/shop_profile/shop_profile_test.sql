-- Shop profile (Phase 6 / F3) proofs on the REAL replayed schema.
--
-- Covers migration 20270119000000_shop_profile.sql:
--   * pos_get_shop_profile returns null before any save and the saved row after.
--   * pos_save_shop_profile is owner-only (cashier raises insufficient_privilege).
--   * pos_sync_apply applies a shop_profile push newest-wins by updated_at.
--   * A non-owner shop_profile push is REJECTED with OWNER_AUTH_REQUIRED.
--
-- psql -v ON_ERROR_STOP=1 -f shop_profile_test.sql

\set ON_ERROR_STOP on
\pset footer off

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

CREATE OR REPLACE FUNCTION pg_temp.stage(
  p_customer uuid,
  p_type     text,
  p_id       text,
  p_payload  jsonb,
  p_grant    text,
  p_device   text DEFAULT 'fp-sp1'
) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES (
    p_customer, p_type, p_id, 'UPSERT', p_device, p_payload,
    public.pos_actor_grant_hash(p_grant), 'PENDING')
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

CREATE OR REPLACE FUNCTION pg_temp.verdict(
  p_type text, p_id text
) RETURNS text
LANGUAGE sql AS $$
  SELECT apply_status || ':' || COALESCE(apply_error, '')
  FROM public.sync_mirror
  WHERE customer_id = '88888888-8888-8888-8888-888888888888'
    AND entity_type = p_type AND entity_id = p_id;
$$;

BEGIN;

DELETE FROM public.sync_mirror
 WHERE customer_id = '88888888-8888-8888-8888-888888888888';
DELETE FROM public.shop_profile
 WHERE customer_id = '88888888-8888-8888-8888-888888888888';
DELETE FROM public.actor_grants
 WHERE customer_id = '88888888-8888-8888-8888-888888888888';
DELETE FROM public.device_registrations
 WHERE activation_code = 'SP-CODE-AAAA-BBBB-CCCC-DDDD';
DELETE FROM public.licenses
 WHERE customer_id = '88888888-8888-8888-8888-888888888888'
    OR activation_code = 'SP-CODE-AAAA-BBBB-CCCC-DDDD';
DELETE FROM public.pos_users
 WHERE customer_id = '88888888-8888-8888-8888-888888888888';
DELETE FROM public.customers
 WHERE id = '88888888-8888-8888-8888-888888888888';

INSERT INTO public.customers (id, name)
VALUES ('88888888-8888-8888-8888-888888888888', 'Shop Profile Shop');
INSERT INTO public.licenses (activation_code, customer_id, seat_limit)
VALUES ('SP-CODE-AAAA-BBBB-CCCC-DDDD',
        '88888888-8888-8888-8888-888888888888', 5);
INSERT INTO public.device_registrations
  (activation_code, device_fingerprint, device_name)
VALUES ('SP-CODE-AAAA-BBBB-CCCC-DDDD', 'fp-sp1', 'till 1');
INSERT INTO public.pos_users
  (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
VALUES
  ('sp-owner', '88888888-8888-8888-8888-888888888888', 'spowner', 'OWNER',
   's', 'h-sp-owner', true, '[]'::jsonb),
  ('sp-cashier', '88888888-8888-8888-8888-888888888888', 'spcashier', 'CASHIER',
   's', 'h-sp-cashier', true, '["pos"]'::jsonb);

CREATE TEMP TABLE IF NOT EXISTS sp_grants (label text PRIMARY KEY, token text NOT NULL);
TRUNCATE sp_grants;
INSERT INTO sp_grants (label, token)
SELECT 'owner', (public.pos_issue_actor_grant(
  '88888888-8888-8888-8888-888888888888', 'sp-owner', 'fp-sp1', 3600)->>'grant');
INSERT INTO sp_grants (label, token)
SELECT 'cashier', (public.pos_issue_actor_grant(
  '88888888-8888-8888-8888-888888888888', 'sp-cashier', 'fp-sp1', 3600)->>'grant');
CREATE OR REPLACE FUNCTION pg_temp.grant(p_label text) RETURNS text
LANGUAGE sql AS $$ SELECT token FROM sp_grants WHERE label = p_label $$;

-- ------------------------------------------------------- get/save RPCs --
SELECT pg_temp.expect_true(
  'no shop profile before save',
  public.pos_get_shop_profile('88888888-8888-8888-8888-888888888888')
    ->'shop_profile' = 'null'::jsonb);

SELECT pg_temp.expect_error(
  'cashier cannot save shop profile',
  $$SELECT public.pos_save_shop_profile(
      '88888888-8888-8888-8888-888888888888', 'sp-cashier',
      '{"name":"Nope"}'::jsonb)$$,
  'Only an active owner');

SELECT public.pos_save_shop_profile(
  '88888888-8888-8888-8888-888888888888', 'sp-owner',
  '{"name":"Abebe Shop","phone":"+251911000111","tin":"0012345"}'::jsonb)
  AS saved \gset
SELECT pg_temp.expect_true(
  'owner save stores the profile',
  (:'saved')::jsonb->'shop_profile'->>'name' = 'Abebe Shop');
SELECT pg_temp.expect_true(
  'get returns the saved profile',
  public.pos_get_shop_profile('88888888-8888-8888-8888-888888888888')
    ->'shop_profile'->>'tin' = '0012345');

-- ------------------------------------------------------------ sync apply --
SELECT pg_temp.stage(
  '88888888-8888-8888-8888-888888888888', 'shop_profile', 'shop',
  jsonb_build_object('shop_profile', jsonb_build_object(
    'id', 'shop', 'name', 'Synced Shop', 'phone', '+251911000222',
    'address', 'Addis', 'tin', '0099999', 'footer_note', 'Thanks',
    'updated_at', '2030-01-01T10:00:00Z')),
  pg_temp.grant('owner'));
SELECT public.pos_sync_apply(
  '88888888-8888-8888-8888-888888888888', 500, 'fp-sp1');
SELECT pg_temp.expect_true(
  'owner push is APPLIED',
  pg_temp.verdict('shop_profile', 'shop') = 'APPLIED:');
SELECT pg_temp.expect_true(
  'owner push upserts the row',
  (SELECT name FROM public.shop_profile
   WHERE customer_id = '88888888-8888-8888-8888-888888888888'
     AND id = 'shop') = 'Synced Shop');

-- Older push must not overwrite the newer row.
SELECT pg_temp.stage(
  '88888888-8888-8888-8888-888888888888', 'shop_profile', 'shop',
  jsonb_build_object('shop_profile', jsonb_build_object(
    'id', 'shop', 'name', 'Stale Shop',
    'updated_at', '2029-01-01T10:00:00Z')),
  pg_temp.grant('owner'));
SELECT public.pos_sync_apply(
  '88888888-8888-8888-8888-888888888888', 500, 'fp-sp1');
SELECT pg_temp.expect_true(
  'older push does not overwrite newer row',
  (SELECT name FROM public.shop_profile
   WHERE customer_id = '88888888-8888-8888-8888-888888888888'
     AND id = 'shop') = 'Synced Shop');

-- A cashier push is REJECTED with OWNER_AUTH_REQUIRED and changes nothing.
SELECT pg_temp.stage(
  '88888888-8888-8888-8888-888888888888', 'shop_profile', 'shop',
  jsonb_build_object('shop_profile', jsonb_build_object(
    'id', 'shop', 'name', 'Cashier Shop',
    'updated_at', '2031-01-01T10:00:00Z')),
  pg_temp.grant('cashier'));
SELECT public.pos_sync_apply(
  '88888888-8888-8888-8888-888888888888', 500, 'fp-sp1');
SELECT pg_temp.expect_true(
  'cashier push is REJECTED with OWNER_AUTH_REQUIRED',
  pg_temp.verdict('shop_profile', 'shop')
    = 'REJECTED:OWNER_AUTH_REQUIRED: only an owner may change shop details.');
SELECT pg_temp.expect_true(
  'cashier push leaves the row unchanged',
  (SELECT name FROM public.shop_profile
   WHERE customer_id = '88888888-8888-8888-8888-888888888888'
     AND id = 'shop') = 'Synced Shop');

ROLLBACK;
