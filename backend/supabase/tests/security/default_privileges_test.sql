-- SEC-02 (20270106000000_revoke_default_privileges.sql), on the replayed
-- schema: anon and authenticated can use nothing in public, now or for
-- objects created later; service_role still reaches the RPCs pos-api calls.
--
-- Never run against production.
-- psql -v ON_ERROR_STOP=1 -f default_privileges_test.sql

\set ON_ERROR_STOP on
\pset footer off

DO $$
DECLARE
  n int;
  sample text;
BEGIN
  SELECT count(*), min(p.proname) INTO n, sample
  FROM pg_proc p JOIN pg_namespace ns ON ns.oid = p.pronamespace
  WHERE ns.nspname = 'public'
    AND (has_function_privilege('anon', p.oid, 'EXECUTE')
         OR has_function_privilege('authenticated', p.oid, 'EXECUTE'));
  IF n <> 0 THEN
    RAISE EXCEPTION 'FAIL SEC-02a % public functions executable by anon/authenticated (e.g. %)', n, sample;
  END IF;
  RAISE NOTICE 'PASS SEC-02a no public function is executable by anon/authenticated';

  SELECT count(*), min(c.relname) INTO n, sample
  FROM pg_class c JOIN pg_namespace ns ON ns.oid = c.relnamespace
  WHERE ns.nspname = 'public' AND c.relkind IN ('r', 'v', 'm', 'p')
    AND (has_table_privilege('anon', c.oid,
           'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
         OR has_table_privilege('authenticated', c.oid,
           'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER'));
  IF n <> 0 THEN
    RAISE EXCEPTION 'FAIL SEC-02b % public tables usable by anon/authenticated (e.g. %)', n, sample;
  END IF;
  RAISE NOTICE 'PASS SEC-02b no public table is usable by anon/authenticated';

  SELECT count(*), min(c.relname) INTO n, sample
  FROM pg_class c JOIN pg_namespace ns ON ns.oid = c.relnamespace
  WHERE ns.nspname = 'public' AND c.relkind = 'S'
    AND (has_sequence_privilege('anon', c.oid, 'USAGE,SELECT,UPDATE')
         OR has_sequence_privilege('authenticated', c.oid, 'USAGE,SELECT,UPDATE'));
  IF n <> 0 THEN
    RAISE EXCEPTION 'FAIL SEC-02c % public sequences usable by anon/authenticated (e.g. %)', n, sample;
  END IF;
  RAISE NOTICE 'PASS SEC-02c no public sequence is usable by anon/authenticated';

  IF NOT has_function_privilege('service_role',
       'public.pos_sync_apply(uuid, integer, text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role',
       'public.register_device(text, text, text)', 'EXECUTE')
     OR NOT has_table_privilege('service_role', 'public.pos_products', 'SELECT') THEN
    RAISE EXCEPTION 'FAIL SEC-02d service_role lost a grant it needs';
  END IF;
  RAISE NOTICE 'PASS SEC-02d service_role keeps its RPC and table grants';
END $$;

-- Objects created after the migration inherit no anon/authenticated grant.
-- (PUBLIC EXECUTE on new functions is cluster-wide; see the migration.)
BEGIN;
CREATE TABLE public.sec02_probe (id int);
CREATE FUNCTION public.sec02_probe_fn() RETURNS int LANGUAGE sql AS 'SELECT 1';
DO $$
BEGIN
  IF has_table_privilege('anon', 'public.sec02_probe', 'SELECT')
     OR has_table_privilege('authenticated', 'public.sec02_probe', 'SELECT')
     OR EXISTS (
       SELECT 1 FROM pg_proc p, aclexplode(p.proacl) a
       WHERE p.oid = 'public.sec02_probe_fn()'::regprocedure
         AND a.grantee IN ('anon'::regrole, 'authenticated'::regrole)
     ) THEN
    RAISE EXCEPTION 'FAIL SEC-02e a new object is reachable by anon/authenticated';
  END IF;
  RAISE NOTICE 'PASS SEC-02e new tables and functions get no anon/authenticated grant';
END $$;
ROLLBACK;
