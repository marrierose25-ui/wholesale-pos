#!/usr/bin/env bash
# Run the full local PostgreSQL 17 gate exactly as CI does:
#   1. reset the scratch database to empty (safe: throwaway container only)
#   2. bash backend/supabase/scripts/replay_migrations.sh
#   3. every `psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/...` line and
#      every `bash backend/supabase/tests/...concurrency.sh` line in
#      .github/workflows/ci.yml, in file order, continuing after failures.
#
# Usage (same env vars as replay_migrations.sh / CI):
#   PGHOST=127.0.0.1 PGPORT=55432 PGUSER=postgres PGPASSWORD=postgres \
#     bash backend/supabase/scripts/run_sql_suites.sh
#
# NEVER point this at a real Supabase project — it drops the public schema.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
cd "$REPO_ROOT"

PGHOST="${PGHOST:-127.0.0.1}"
PGPORT="${PGPORT:-55432}"
PGUSER="${PGUSER:-postgres}"
PGPASSWORD="${PGPASSWORD:-postgres}"
export PGHOST PGPORT PGUSER PGPASSWORD

PSQL="psql -v ON_ERROR_STOP=1 -q"

echo "== resetting scratch database $PGHOST:$PGPORT =="
$PSQL <<'SQL'
DROP SCHEMA IF EXISTS public CASCADE;
-- Extensions live outside the public schema and survive the drop; the
-- baseline creates them without IF NOT EXISTS, so remove them too.
DROP EXTENSION IF EXISTS pgcrypto CASCADE;
DROP EXTENSION IF EXISTS "uuid-ossp" CASCADE;
CREATE SCHEMA public;
GRANT ALL ON SCHEMA public TO postgres;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
SQL

echo "== cold migration replay =="
if ! bash backend/supabase/scripts/replay_migrations.sh; then
  echo "FAIL replay_migrations.sh"
  echo "0 passed, 1 failed"
  exit 1
fi
echo "PASS replay_migrations.sh"

# Run every psql and concurrency test line from ci.yml, in file order.
# stdin is closed for each test so psql cannot swallow the next line.
passed=0
failed=0
while IFS= read -r line; do
  case "$line" in
    "psql "*)
      file="${line##*-f }"
      if psql -v ON_ERROR_STOP=1 -f "$file" >/dev/null 2>&1 </dev/null; then
        echo "PASS $file"
        passed=$((passed + 1))
      else
        echo "FAIL $file"
        failed=$((failed + 1))
      fi
      ;;
    "bash "*)
      script="${line#bash }"
      if bash "$script" >/dev/null 2>&1 </dev/null; then
        echo "PASS $script"
        passed=$((passed + 1))
      else
        echo "FAIL $script"
        failed=$((failed + 1))
      fi
      ;;
  esac
done < <(grep -oE 'psql -v ON_ERROR_STOP=1 -f backend/supabase/tests/[^ ]+\.sql|bash backend/supabase/tests/[^ ]+concurrency\.sh' .github/workflows/ci.yml)

echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
