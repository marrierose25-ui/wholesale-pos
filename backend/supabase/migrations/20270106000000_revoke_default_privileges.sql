-- SEC-02: the browser never holds a Supabase key (pos-api signs its own
-- sessions and talks to the database as service_role), so the anon and
-- authenticated roles need no access to anything in public. The production
-- baseline (20261030000000, default_privileges section) still granted them
-- full table rights and EXECUTE on every new function by default, and many
-- legacy tables carry explicit grants (including TRUNCATE and TRIGGER).
-- Row-level security without policies already stops PostgREST reads through
-- those roles; this removes the grants underneath it as defence in depth.
--
-- service_role and postgres grants are NOT touched: every Edge Function path
-- and every SQL test runs as one of those two.
--
-- Future objects: the default privileges for objects postgres creates in
-- public stop granting anon/authenticated anything. EXECUTE for PUBLIC on new
-- functions is a cluster-wide default that a per-schema rule cannot remove,
-- and removing it globally would also strip it from functions that Supabase
-- extensions and test helpers create later, so it is left alone: every new
-- public function must keep the chain's convention of
-- `REVOKE ALL ON FUNCTION ... FROM PUBLIC` followed by an explicit GRANT.

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  REVOKE ALL ON TABLES FROM anon, authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  REVOKE ALL ON SEQUENCES FROM anon, authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  REVOKE ALL ON FUNCTIONS FROM anon, authenticated, PUBLIC;

REVOKE ALL ON ALL TABLES IN SCHEMA public FROM anon, authenticated;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM anon, authenticated;
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA public FROM anon, authenticated, PUBLIC;
