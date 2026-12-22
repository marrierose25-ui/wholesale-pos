#!/usr/bin/env bash
# CN customer-number concurrency proof — two devices create a customer in the
# SAME tenant at the same instant through two real psql sessions. The BEFORE
# INSERT trigger takes a per-tenant advisory transaction lock and computes
# MAX+1, so both rows must land with distinct sequential numbers.
#
# Usage: same PG* env as replay_migrations.sh. Exits non-zero on failure.
set -euo pipefail

PSQL="psql -v ON_ERROR_STOP=1 -q -tA"
CUST='c3c3c3c3-c3c3-4c3c-8c3c-c3c3c3c3c3c3'

$PSQL <<SQL
INSERT INTO customers (id, name) VALUES ('$CUST', 'Customer Numbers Concurrency')
  ON CONFLICT (id) DO NOTHING;
DELETE FROM pos_customers WHERE customer_id = '$CUST';
SQL

echo "== customer number concurrency: two devices insert at once =="
( sleep 0.4; $PSQL -c "BEGIN; INSERT INTO pos_customers
    (id, customer_id, name, created_at, updated_at)
    VALUES ('cn-dev1', '$CUST', 'Device 1', now(), now());
    SELECT pg_sleep(0.5); COMMIT;" ) >/tmp/cn_1.out 2>/tmp/cn_1.err &
P1=$!
( sleep 0.4; $PSQL -c "BEGIN; INSERT INTO pos_customers
    (id, customer_id, name, created_at, updated_at)
    VALUES ('cn-dev2', '$CUST', 'Device 2', now(), now());
    SELECT pg_sleep(0.5); COMMIT;" ) >/tmp/cn_2.out 2>/tmp/cn_2.err &
P2=$!
RC1=0; RC2=0
wait $P1 || RC1=$?
wait $P2 || RC2=$?
if [ $RC1 -ne 0 ] || [ $RC2 -ne 0 ]; then
  echo "FAIL: a concurrent customer insert errored" >&2
  cat /tmp/cn_1.err /tmp/cn_2.err >&2
  exit 1
fi

COUNT=$($PSQL -c "SELECT count(*) FROM pos_customers
  WHERE customer_id = '$CUST' AND id IN ('cn-dev1','cn-dev2')")
NUMS=$($PSQL -c "SELECT string_agg(customer_no::text, ',' ORDER BY customer_no)
  FROM pos_customers
  WHERE customer_id = '$CUST' AND id IN ('cn-dev1','cn-dev2')")
if [ "$COUNT" != "2" ]; then
  echo "FAIL: expected 2 rows, got '$COUNT'" >&2
  exit 1
fi
if [ "$NUMS" != "1,2" ]; then
  echo "FAIL: expected distinct numbers 1,2, got '$NUMS'" >&2
  exit 1
fi
echo "PASS two devices received distinct customer numbers: $NUMS"

$PSQL -c "DELETE FROM pos_customers WHERE customer_id = '$CUST';" >/dev/null
echo "== customer number concurrency: ALL PASSED =="
