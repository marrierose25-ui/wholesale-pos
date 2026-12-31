\set ON_ERROR_STOP on
-- pos_may gives the same answers as the app, and nothing drops the entries.
BEGIN;

CREATE FUNCTION pg_temp.eq(what text, got anyelement, want anyelement)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN RAISE EXCEPTION '%: got %, want %', what, got, want; END IF;
END $$;

CREATE FUNCTION pg_temp.fails(what text, q text, message text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE q;
  RAISE EXCEPTION '% did not fail', what;
EXCEPTION WHEN others THEN
  IF SQLERRM <> message THEN RAISE; END IF;
END $$;

CREATE FUNCTION pg_temp.push(t uuid, r jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v text;
BEGIN
  INSERT INTO public.sync_mirror (customer_id, entity_type, entity_id, operation,
    device_id, payload, actor_grant_hash)
  VALUES (t, 'user', r->>'id', 'UPSERT', 'A',
    jsonb_build_object('user', r, 'actor_id', 'owner'),
    public.pos_actor_grant_hash(t || 'ownerA'))
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
    payload = EXCLUDED.payload, apply_status = 'PENDING', apply_error = NULL, applied_at = NULL;
  PERFORM public.pos_sync_apply(t, 200, 'A');
  SELECT apply_status || COALESCE(' ' || apply_error, '') INTO v FROM public.sync_mirror
  WHERE customer_id = t AND entity_type = 'user' AND entity_id = r->>'id';
  PERFORM pg_temp.eq('user push', v, 'APPLIED');
END $$;

\set cases `cat backend/supabase/tests/rights_cases.json`
CREATE TEMP TABLE cases AS SELECT c FROM jsonb_array_elements(:'cases'::jsonb) c;

DO $$
DECLARE
  t uuid := gen_random_uuid();
  r record;
  n int := 0;
  full_list jsonb;
  u jsonb;
  stored jsonb;
BEGIN
  INSERT INTO public.customers (id, name) VALUES (t, 'Rights shop');
  INSERT INTO public.pos_users (id, customer_id, username, role, pw_salt, pw_hash) VALUES
    ('owner', t, '0900000000', 'OWNER', 's', 'h'), ('p', t, '0900000001', 'CASHIER', 's', 'h');
  INSERT INTO public.actor_grants (grant_hash, customer_id, user_id, device_fingerprint, expires_at)
    VALUES (public.pos_actor_grant_hash(t || 'ownerA'), t, 'owner', 'A', now() + interval '1 hour');

  FOR r IN SELECT c FROM cases LOOP
    UPDATE public.pos_users SET permissions = r.c->0 WHERE customer_id = t AND id = 'p';
    PERFORM pg_temp.eq((r.c)::text, public.pos_may(t, 'p', r.c->>1), r.c->>2);
    n := n + 1;
  END LOOP;
  RAISE NOTICE 'rights cases: %', n;
  PERFORM pg_temp.eq('owner', public.pos_may(t, 'owner', 'banks'), 'yes');
  PERFORM pg_temp.fails('unknown action', format('SELECT public.pos_may(%L, ''p'', ''x'')', t), 'Unknown action: x');

  UPDATE public.pos_users SET permissions = '["pos","customers:no"]' WHERE customer_id = t AND id = 'p';
  PERFORM public.pos_require_action(t, 'p', 'price_change');
  PERFORM pg_temp.fails('require', format('SELECT public.pos_require_action(%L, ''p'', ''customer_delete'')', t),
    'You may not do this: Delete a customer.');
  PERFORM pg_temp.eq('till adds a customer', public.pos_may_add_customer(t, 'p'), true);
  UPDATE public.pos_users SET permissions = '["customers:yes"]' WHERE customer_id = t AND id = 'p';
  PERFORM pg_temp.eq('page alone does not add', public.pos_may_add_customer(t, 'p'), false);

  FOR r IN SELECT unnest(ARRAY['sale_edit:ask', 'foo:yes', 'giveaway:maybe']) bad LOOP
    PERFORM pg_temp.fails(r.bad, format('SELECT public.pos_merge_rights(''[]'', %L, true)',
      jsonb_build_array(r.bad)), 'Unknown right: ' || r.bad || '.');
  END LOOP;

  SELECT jsonb_agg(key || ':yes') || '["rights:2"]' INTO full_list FROM public.pos_right_rules()
  WHERE key NOT IN ('warehouse', 'warehouse_fill', 'bulk_orders_take');
  u := jsonb_build_object('id', 'w', 'username', '0900000002', 'role', 'CASHIER',
    'is_active', 1, 'permissions', (full_list || '["pos"]')::text,
    'created_at', '2030-01-01T08:00:00Z', 'updated_at', '2030-01-01T08:00:00Z');
  PERFORM pg_temp.push(t, u);
  PERFORM pg_temp.push(t, u || '{"permissions":"[\"register\"]","updated_at":"2030-01-01T09:00:00Z"}');
  SELECT permissions INTO stored FROM public.pos_users WHERE customer_id = t AND id = 'w';
  PERFORM pg_temp.eq('old app keeps the entries', stored, '["register"]'::jsonb || full_list);
  PERFORM pg_temp.eq('56 entries', jsonb_array_length(stored), 58);

  PERFORM pg_temp.push(t, (u - 'permissions') || '{"updated_at":"2030-01-01T10:00:00Z"}');
  PERFORM pg_temp.push(t, u || '{"permissions":"","updated_at":"2030-01-01T11:00:00Z"}');
  PERFORM pg_temp.push(t, u || '{"permissions":"[broken","updated_at":"2030-01-01T12:00:00Z"}');
  PERFORM pg_temp.eq('no list leaves it', (SELECT permissions FROM public.pos_users
    WHERE customer_id = t AND id = 'w'), stored);

  PERFORM pg_temp.push(t, u || '{"permissions":"[\"pos\",\"rights:2\"]","updated_at":"2030-01-01T13:00:00Z"}');
  PERFORM pg_temp.eq('new app replaces', (SELECT permissions FROM public.pos_users
    WHERE customer_id = t AND id = 'w'), '["pos","rights:2"]'::jsonb);
END $$;
ROLLBACK;
