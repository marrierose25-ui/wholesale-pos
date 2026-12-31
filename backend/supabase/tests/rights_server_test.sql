\set ON_ERROR_STOP on
-- The server's own functions refuse a person whose entry says no.
BEGIN;

CREATE FUNCTION pg_temp.fails(q text, message text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE q;
  RAISE EXCEPTION '% did not fail', q;
EXCEPTION WHEN others THEN
  IF SQLERRM <> message THEN RAISE; END IF;
END $$;

DO $$
DECLARE
  t uuid := gen_random_uuid();
  r record;
BEGIN
  INSERT INTO public.customers (id, name) VALUES (t, 'Rights shop');
  INSERT INTO public.pos_users (id, customer_id, username, role, pw_salt, pw_hash, permissions) VALUES
    ('owner', t, '0900000000', 'OWNER', 's', 'h', '[]'),
    ('p', t, '0900000001', 'CASHIER', 's', 'h',
     '["register","inventory","settings","cash_in:no","cash_out:no","pay_workers:no","conflicts:no","shop_details:no","banks:no","rights:2"]');

  FOR r IN SELECT * FROM (VALUES
    ('pos_add_cash_movement(%L,''p'',NULL,''DEPOSIT'',100,''x'',NULL)', 'Cash in'),
    ('pos_add_cash_movement(%L,''p'',NULL,''WITHDRAWAL'',100,''x'',NULL)', 'Cash out'),
    ('pos_add_cash_movement(%L,''p'',NULL,''WITHDRAWAL'',100,''x'',NULL,NULL,''WORKERS_PAY'')', 'Pay the workers'),
    ('pos_list_inventory_conflicts(%L,''p'')', NULL),
    ('pos_save_shop_profile(%L,''p'',''{"name":"Other"}'')', NULL)
  ) v(call, label) LOOP
    BEGIN
      EXECUTE 'SELECT public.' || format(r.call, t);
      RAISE EXCEPTION '% did not fail', r.call;
    EXCEPTION WHEN others THEN
      IF SQLERRM LIKE '% did not fail'
         OR (r.label IS NOT NULL AND SQLERRM <> 'You may not do this: ' || r.label || '.') THEN
        RAISE;
      END IF;
      RAISE NOTICE '%: %', r.call, SQLERRM;
    END;
  END LOOP;
  IF EXISTS (SELECT 1 FROM public.cash_movements WHERE customer_id = t) THEN
    RAISE EXCEPTION 'a refused movement was written';
  END IF;
END $$;

ROLLBACK;
