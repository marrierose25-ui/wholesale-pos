-- SEC-06 (20270107000000_security_hygiene.sql), on the replayed schema: a
-- cashier deactivated or removed through sync gets a new token_version, which
-- ends their web session and every actor grant; pos-api's own bump is not
-- doubled; reactivation does not bump.
--
-- Never run against production.
-- psql -v ON_ERROR_STOP=1 -f security_hygiene_test.sql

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
  p_device   text DEFAULT 'fp-sh1',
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
  p_customer uuid DEFAULT 'd5d5d5d5-d5d5-d5d5-d5d5-d5d5d5d5d5d5',
  p_device   text    DEFAULT 'fp-sh1'
) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT public.pos_sync_apply(p_customer, 500, p_device);
$$;

CREATE OR REPLACE FUNCTION pg_temp.verdict(
  p_type text, p_id text,
  p_customer uuid DEFAULT 'd5d5d5d5-d5d5-d5d5-d5d5-d5d5d5d5d5d5'
) RETURNS text
LANGUAGE sql AS $$
  SELECT apply_status || ':' || COALESCE(apply_error, '')
  FROM public.sync_mirror
  WHERE customer_id = p_customer
    AND entity_type = p_type AND entity_id = p_id;
$$;


BEGIN;

INSERT INTO customers (id, name) VALUES ('d5d5d5d5-d5d5-d5d5-d5d5-d5d5d5d5d5d5', 'Security Hygiene Shop');
INSERT INTO licenses (activation_code, customer_id, seat_limit)
VALUES ('SH-CODE-AAAA-BBBB-CCCC-DDDD', 'd5d5d5d5-d5d5-d5d5-d5d5-d5d5d5d5d5d5', 2);
INSERT INTO device_registrations
  (activation_code, device_fingerprint, device_name)
VALUES ('SH-CODE-AAAA-BBBB-CCCC-DDDD', 'fp-sh1', 'till 1');
INSERT INTO pos_users
  (id, customer_id, username, role, pw_salt, pw_hash, active, permissions,
   token_version, updated_at)
VALUES
  ('sh-owner', 'd5d5d5d5-d5d5-d5d5-d5d5-d5d5d5d5d5d5', 'showner', 'OWNER', 's', 'h', true, '[]'::jsonb, 0, now()),
  ('sh-cash', 'd5d5d5d5-d5d5-d5d5-d5d5-d5d5d5d5d5d5', 'shcash', 'CASHIER', 's', 'h', true, '["pos"]'::jsonb, 3,
   now() - interval '1 day'),
  ('sh-cash2', 'd5d5d5d5-d5d5-d5d5-d5d5-d5d5d5d5d5d5', 'shcash2', 'CASHIER', 's', 'h', true, '["pos"]'::jsonb, 5,
   now() - interval '1 day');

SELECT pg_temp.stage('d5d5d5d5-d5d5-d5d5-d5d5-d5d5d5d5d5d5', 'user', 'sh-cash',
  jsonb_build_object('user', jsonb_build_object(
    'id', 'sh-cash', 'username', 'shcash', 'role', 'CASHIER',
    'permissions', '["pos"]', 'is_active', 0,
    'updated_at', (now() + interval '1 minute')::text)),
  (public.pos_issue_actor_grant('d5d5d5d5-d5d5-d5d5-d5d5-d5d5d5d5d5d5', 'sh-owner', 'fp-sh1', 3600)->>'grant'));
SELECT pg_temp.apply();
SELECT pg_temp.expect_true('SEC-06a deactivation through sync bumps token_version',
  pg_temp.verdict('user', 'sh-cash') = 'APPLIED:'
  AND (SELECT token_version FROM pos_users
        WHERE customer_id = 'd5d5d5d5-d5d5-d5d5-d5d5-d5d5d5d5d5d5' AND id = 'sh-cash') = 4,
  pg_temp.verdict('user', 'sh-cash'));

-- pos-api style: the writer bumps itself; the trigger must not add another.
UPDATE pos_users SET active = false, token_version = token_version + 1
 WHERE customer_id = 'd5d5d5d5-d5d5-d5d5-d5d5-d5d5d5d5d5d5' AND id = 'sh-cash2';
SELECT pg_temp.expect_true('SEC-06b a writer that bumps is not bumped twice',
  (SELECT token_version FROM pos_users
    WHERE customer_id = 'd5d5d5d5-d5d5-d5d5-d5d5-d5d5d5d5d5d5' AND id = 'sh-cash2') = 6);

UPDATE pos_users SET active = true
 WHERE customer_id = 'd5d5d5d5-d5d5-d5d5-d5d5-d5d5d5d5d5d5' AND id = 'sh-cash';
SELECT pg_temp.expect_true('SEC-06c reactivation does not bump',
  (SELECT token_version FROM pos_users
    WHERE customer_id = 'd5d5d5d5-d5d5-d5d5-d5d5-d5d5d5d5d5d5' AND id = 'sh-cash') = 4);

UPDATE pos_users SET deleted_at = now()
 WHERE customer_id = 'd5d5d5d5-d5d5-d5d5-d5d5-d5d5d5d5d5d5' AND id = 'sh-cash';
SELECT pg_temp.expect_true('SEC-06d removal bumps',
  (SELECT token_version FROM pos_users
    WHERE customer_id = 'd5d5d5d5-d5d5-d5d5-d5d5-d5d5d5d5d5d5' AND id = 'sh-cash') = 5);

ROLLBACK;
