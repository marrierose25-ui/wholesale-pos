#!/usr/bin/env bash
# Two devices and one server, for real: two SQLite databases, the app's sync
# code, the `sync` Edge Function (Deno), PostgREST and PostgreSQL, all on this
# machine. NEVER point it at a real Supabase project.
#
# SEED=<number> plays the busy shop instead: a random mix of computers, phones
# and browsers (or WEBS=, PHONES= and PCS=) that press every action in random
# order for STEPS steps, and then must all show the same numbers.
#
# Needs: the throwaway database replayed (scripts/replay_migrations.sh), and
# POSTGREST=<path to the postgrest program>, `deno` and `flutter` on the PATH.
#   PGHOST=127.0.0.1 PGPORT=55432 PGUSER=postgres PGPASSWORD=postgres \
#     PGDATABASE=postgres POSTGREST=./postgrest \
#     bash backend/supabase/tests/two_devices/run.sh
set -euo pipefail
cd "$(dirname "$0")/../../../.."
[ "${PGHOST:-127.0.0.1}" = 127.0.0.1 ] || { echo "local database only"; exit 1; }
PORT="${PORT:-24390}"
TMP="$(mktemp -d)"
SECRET="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$TMP"' EXIT

PGRST_DB_URI="postgres://${PGUSER:-postgres}:${PGPASSWORD:-postgres}@127.0.0.1:${PGPORT:-55432}/${PGDATABASE:-postgres}" \
  PGRST_DB_SCHEMAS=public PGRST_DB_ANON_ROLE=anon PGRST_JWT_SECRET="$SECRET" \
  PGRST_SERVER_HOST=127.0.0.1 PGRST_SERVER_PORT=$((PORT + 2)) \
  "${POSTGREST:-postgrest}" > "$TMP/postgrest.log" 2>&1 &
for _ in $(seq 50); do
  curl -sf -o /dev/null "http://127.0.0.1:$((PORT + 2))/" && break
  sleep 0.2
done
# shellcheck disable=SC2086
NO_PROXY=127.0.0.1 deno run -A ${DENO_ARGS:-} \
  backend/supabase/tests/two_devices/server.ts \
  "http://127.0.0.1:$((PORT + 2))" "$PORT" "$SECRET" "$TMP/shop.json" "$([ -n "${SEED:-}" ] && echo 12 || echo 2)" \
  > "$TMP/server.log" 2>&1 &
for _ in $(seq 150); do
  [ -s "$TMP/shop.json" ] && break
  sleep 0.2
done
[ -s "$TMP/shop.json" ] || { cat "$TMP"/*.log; exit 1; }

cd frontend
if [ -n "${SEED:-}" ]; then
  NO_PROXY=127.0.0.1 BUSY_SHOP="$TMP/shop.json" flutter test --no-pub \
    test/integration/busy_shop_local_test.dart || status=$?
  [ -z "${status:-}" ] || cat "$TMP/server.log"
  exit "${status:-0}"
fi
status=0
NO_PROXY=127.0.0.1 TWO_DEVICES="$TMP/shop.json" flutter test --no-pub \
  test/integration/two_devices_local_test.dart || status=$?
[ $status = 0 ] || tail -n 40 "$TMP/server.log"
[ $status = 0 ] || exit $status

# The shop is full now: try to break into it.
cd ..
# shellcheck disable=SC2086
NO_PROXY=127.0.0.1 deno run -A ${DENO_ARGS:-} \
  backend/supabase/tests/two_devices/break_in.ts \
  "http://127.0.0.1:$((PORT + 2))" $((PORT + 3)) "$SECRET"
