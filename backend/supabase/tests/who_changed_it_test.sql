\set ON_ERROR_STOP on
-- The server writes who changed an item or a customer, in the device's words.
BEGIN;

CREATE FUNCTION pg_temp.eq(what text, got anyelement, want anyelement)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN RAISE EXCEPTION '%: got %, want %', what, got, want; END IF;
END $$;

CREATE FUNCTION pg_temp.push(t uuid, kind text, r jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v text;
BEGIN
  INSERT INTO public.sync_mirror (customer_id, entity_type, entity_id, operation,
    device_id, payload, actor_grant_hash)
  VALUES (t, kind, r->>'id', 'UPSERT', 'A',
    jsonb_build_object(CASE kind WHEN 'pos_customer' THEN 'customer' ELSE kind END, r, 'actor_id', 'owner'),
    public.pos_actor_grant_hash(t || 'ownerA'))
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
    payload = EXCLUDED.payload, apply_status = 'PENDING', apply_error = NULL, applied_at = NULL;
  PERFORM public.pos_sync_apply(t, 200, 'A');
  SELECT apply_status || COALESCE(' ' || apply_error, '') INTO v FROM public.sync_mirror
  WHERE customer_id = t AND entity_type = kind AND entity_id = r->>'id';
  PERFORM pg_temp.eq(kind || ' push', v, 'APPLIED');
END $$;

CREATE FUNCTION pg_temp.lines(t uuid) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(user_id || ' ' || action || ' ' || details, E'\n' ORDER BY action, details), '')
  FROM public.pos_audit_logs WHERE customer_id = t AND (action LIKE 'PRODUCT_%' OR action LIKE 'CUSTOMER_%') $$;

DO $$
DECLARE
  t uuid := gen_random_uuid();
  p jsonb := jsonb_build_object('id', 'p1', 'name', 'Sugar', 'code', 'S', 'unit', 'Kg',
    'selling_price_minor_units', 120000, 'bought_price_minor_units', 100000,
    'workers_price_minor_units', 0, 'is_active', 1,
    'created_at', '2026-12-30T08:00:00Z', 'updated_at', '2026-12-30T08:00:00Z');
  c jsonb := jsonb_build_object('id', 'c1', 'name', 'Abebe', 'phone', '0911',
    'created_at', '2026-12-30T08:00:00Z', 'updated_at', '2026-12-30T08:00:00Z');
BEGIN
  INSERT INTO public.customers (id, name) VALUES (t, 'Audit shop');
  INSERT INTO public.pos_users (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('owner', t, 'owner', 'OWNER', '', '', true, '[]');
  INSERT INTO public.actor_grants (grant_hash, customer_id, user_id, device_fingerprint, expires_at)
    VALUES (public.pos_actor_grant_hash(t || 'ownerA'), t, 'owner', 'A', now() + interval '1 hour');

  PERFORM pg_temp.push(t, 'product', p);
  PERFORM pg_temp.push(t, 'product', p);
  PERFORM pg_temp.eq('created once', pg_temp.lines(t),
    E'owner PRODUCT_COST_CHANGED Sugar: bought price 0.00 to 1,000.00 Br\nowner PRODUCT_CREATED Sugar: added, selling price 1,200.00 Br');
  DELETE FROM public.pos_audit_logs WHERE customer_id = t;

  p := p || jsonb_build_object('selling_price_minor_units', 125000, 'updated_at', '2026-12-30T09:00:00Z');
  PERFORM pg_temp.push(t, 'product', p);
  PERFORM pg_temp.push(t, 'product', p);
  PERFORM pg_temp.eq('one row for one change', pg_temp.lines(t),
    'owner PRODUCT_UPDATED Sugar: selling price 1,200.00 to 1,250.00 Br');
  DELETE FROM public.pos_audit_logs WHERE customer_id = t;

  PERFORM pg_temp.push(t, 'pos_customer', c);
  PERFORM pg_temp.push(t, 'pos_customer', c || jsonb_build_object('phone', '0922', 'updated_at', '2026-12-30T09:00:00Z'));
  PERFORM pg_temp.push(t, 'pos_customer', c || jsonb_build_object('phone', '0922', 'updated_at', '2026-12-30T10:00:00Z', 'deleted_at', '2026-12-30T10:00:00Z'));
  PERFORM pg_temp.eq('customer', pg_temp.lines(t),
    E'owner CUSTOMER_CREATED Abebe: added\nowner CUSTOMER_DELETED Abebe: removed\nowner CUSTOMER_UPDATED Abebe: phone 0911 to 0922');
END $$;

ROLLBACK;
