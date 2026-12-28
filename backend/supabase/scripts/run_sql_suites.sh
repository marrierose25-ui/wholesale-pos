#!/usr/bin/env bash
# Builds the server database new and runs every SQL test on a copy of its own:
# tests/**/*_test.sql and tests/**/*concurrency.sh.
#
#   PGHOST=127.0.0.1 PGPORT=55432 PGUSER=postgres PGPASSWORD=postgres \
#     bash backend/supabase/scripts/run_sql_suites.sh
#
# For a throwaway local PostgreSQL 17 only: it erases its `pos_test*` databases.
set -uo pipefail
cd "$(dirname "$0")/../../.."

export PGHOST="${PGHOST:-127.0.0.1}" PGPORT="${PGPORT:-55432}"
export PGUSER="${PGUSER:-postgres}" PGPASSWORD="${PGPASSWORD:-postgres}"
case "$PGHOST" in
  127.0.0.1 | localhost | /*) ;;
  *) echo "only a local database, not $PGHOST" >&2; exit 1 ;;
esac

fresh() { # name, then the database to copy
  psql -q -d postgres -v ON_ERROR_STOP=1 -c "SET client_min_messages = error" \
    -c "DROP DATABASE IF EXISTS $1" -c "CREATE DATABASE $1 TEMPLATE $2"
}

one() {
  local test=$1 db output
  db=pos_test_$(basename "${test%.*}")_$$
  fresh "$db" pos_test || return 1
  export PGDATABASE=$db
  if output=$(case "$test" in
    *.sql) psql -v ON_ERROR_STOP=1 -f "$test" ;;
    *) bash "$test" ;;
  esac 2>&1 </dev/null); then
    echo "PASS $test"
  else
    printf 'FAIL %s\n%s\n' "$test" "$(tail -n 20 <<<"$output")"
  fi
  psql -q -d postgres -c "DROP DATABASE $db"
}

if [ $# -gt 0 ]; then
  one "$1"
  exit
fi

fresh pos_test template0 || exit 1
# A new Supabase project with "automatic RLS" already has these two.
psql -q -d pos_test -v ON_ERROR_STOP=1 -c "CREATE FUNCTION public.rls_auto_enable()
  RETURNS event_trigger LANGUAGE plpgsql AS 'BEGIN END'" \
  -c "CREATE EVENT TRIGGER ensure_rls ON ddl_command_end WHEN TAG IN ('CREATE TABLE')
  EXECUTE FUNCTION public.rls_auto_enable()" || exit 1
PGDATABASE=pos_test bash backend/supabase/scripts/replay_migrations.sh || exit 1
results=$(find backend/supabase/tests -name '*_test.sql' -o -name '*concurrency.sh' |
  sort | xargs -P 4 -n 1 bash backend/supabase/scripts/run_sql_suites.sh)
echo "$results"
psql -q -d postgres -c "DROP DATABASE pos_test"
passed=$(grep -c '^PASS ' <<<"$results")
total=$(find backend/supabase/tests -name '*_test.sql' -o -name '*concurrency.sh' | wc -l)
echo "$passed of $total passed"
[ "$passed" -eq "$total" ]
