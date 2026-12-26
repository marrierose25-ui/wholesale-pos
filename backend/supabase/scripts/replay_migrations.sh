#!/usr/bin/env bash
# Builds the server database from backend/supabase/migrations/ on an EMPTY
# local PostgreSQL 17 and checks that only the Edge Functions can reach it.
#
#   PGHOST=127.0.0.1 PGPORT=55432 PGUSER=postgres PGPASSWORD=postgres \
#     bash backend/supabase/scripts/replay_migrations.sh
#
# For a throwaway database only. It never touches a Supabase project.
set -euo pipefail

export PGHOST="${PGHOST:-127.0.0.1}" PGPORT="${PGPORT:-55432}"
export PGUSER="${PGUSER:-postgres}" PGPASSWORD="${PGPASSWORD:-postgres}"
MIGRATIONS="$(cd "$(dirname "$0")/../migrations" && pwd)"
PSQL="psql -v ON_ERROR_STOP=1 -q"

# What a Supabase project has from the start: the roles, and everything new in
# `public` open to them.
$PSQL <<'SQL'
DO $$
DECLARE r text;
BEGIN
  FOREACH r IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
      EXECUTE format('CREATE ROLE %I NOLOGIN %s', r,
        CASE r WHEN 'service_role' THEN 'BYPASSRLS' ELSE '' END);
    END IF;
  END LOOP;
END $$;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon, authenticated, service_role;
SQL

for f in "$MIGRATIONS"/*.sql; do
  echo "applying $(basename "$f")"
  $PSQL -f "$f" >/dev/null
done

$PSQL <<'SQL'
DO $$
DECLARE open text;
BEGIN
  SELECT string_agg(c.relname, ', ') INTO open
  FROM pg_class c
  WHERE c.relnamespace = 'public'::regnamespace
    AND ((c.relkind = 'r' AND NOT c.relrowsecurity)
      OR (c.relkind IN ('r', 'v')
        AND (has_table_privilege('anon', c.oid, 'SELECT, INSERT, UPDATE, DELETE')
          OR has_table_privilege('authenticated', c.oid, 'SELECT, INSERT, UPDATE, DELETE'))));
  IF open IS NOT NULL THEN
    RAISE EXCEPTION 'open to everyone: %', open;
  END IF;

  SELECT string_agg(p.oid::regprocedure::text, ', ') INTO open
  FROM pg_proc p
  WHERE p.pronamespace = 'public'::regnamespace
    AND (has_function_privilege('anon', p.oid, 'EXECUTE')
      OR has_function_privilege('authenticated', p.oid, 'EXECUTE'));
  IF open IS NOT NULL THEN
    RAISE EXCEPTION 'open to everyone: %', open;
  END IF;
END $$;
SQL
echo "server database built"
