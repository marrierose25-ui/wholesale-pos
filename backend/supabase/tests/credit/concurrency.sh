#!/usr/bin/env bash
# Credit concurrency proof (CR-11) — two tills collect the whole balance at
# the same instant, run as TWO real psql sessions against the replayed
# database.
#
#   A  both sessions collect the FULL outstanding balance simultaneously.
#      pos_record_credit_repayment takes SELECT ... FOR UPDATE on the
#      pos_customers row before deriving the balance, so the second session
#      blocks until the first commits and then sees the reduced figure.
#      Exactly one may succeed; the other must be refused, and the customer
#      must end up settled — never in credit.
#
#   B  the same race through the sync gateway (two devices pushing a
#      credit_repayment for the same customer). The branch does not itself
#      re-check the balance — the till is responsible for that — so what is
#      asserted here is the thing the cloud owns: both rows are stored, the
#      derived balance is exactly zero, and neither push is lost or doubled.
#
# Usage: same PG* env as replay_migrations.sh. Exits non-zero on failure.
set -euo pipefail

PSQL="psql -v ON_ERROR_STOP=1 -q -tA"
CUST='77777777-7777-7777-7777-777777777777'
SHIFT='cc-shift'
CUST_A='cc-debtor'
CUST_B='cc-debtor-b'

seed() {
  $PSQL <<SQL
DELETE FROM actor_grants WHERE customer_id='$CUST';
DELETE FROM sync_mirror WHERE customer_id='$CUST';
DELETE FROM credit_repayments WHERE customer_id='$CUST';
DELETE FROM sale_payments WHERE customer_id='$CUST';
DELETE FROM sale_items WHERE customer_id='$CUST';
DELETE FROM sales WHERE customer_id='$CUST';
DELETE FROM shifts WHERE customer_id='$CUST';
DELETE FROM pos_customers WHERE customer_id='$CUST';
DELETE FROM pos_users WHERE customer_id='$CUST';
DELETE FROM device_registrations WHERE activation_code='CC-CODE-AAAA-BBBB-CCCC-DDDD';
DELETE FROM licenses WHERE activation_code='CC-CODE-AAAA-BBBB-CCCC-DDDD';
DELETE FROM customers WHERE id='$CUST';

INSERT INTO customers (id, name) VALUES ('$CUST', 'Credit Concurrency Shop');
INSERT INTO licenses (activation_code, customer_id, seat_limit)
VALUES ('CC-CODE-AAAA-BBBB-CCCC-DDDD', '$CUST', 2);
INSERT INTO device_registrations (activation_code, device_fingerprint, device_name)
VALUES ('CC-CODE-AAAA-BBBB-CCCC-DDDD', 'fp-cc1', 'till 1'),
       ('CC-CODE-AAAA-BBBB-CCCC-DDDD', 'fp-cc2', 'till 2');
INSERT INTO pos_users (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
VALUES ('cc-owner', '$CUST', 'ccowner', 'OWNER', 's', 'h', true, '{}'::jsonb);
INSERT INTO shifts (id, customer_id, cashier_id, status, opening_cash_minor_units,
                    device_id, opened_at)
VALUES ('$SHIFT', '$CUST', 'cc-owner', 'OPEN', 0, 'fp-cc1', now());
INSERT INTO pos_customers (id, customer_id, name, created_at, updated_at)
VALUES ('$CUST_A', '$CUST', 'Debtor A', now(), now()),
       ('$CUST_B', '$CUST', 'Debtor B', now(), now());
SQL
  # One actor grant per device: the gateway verifies the grant's fingerprint
  # against the device that pushed the row, so each till needs its own.
  GRANT1=$($PSQL -c "SELECT (pos_issue_actor_grant('$CUST','cc-owner','fp-cc1',3600))->>'grant'")
  GRANT2=$($PSQL -c "SELECT (pos_issue_actor_grant('$CUST','cc-owner','fp-cc2',3600))->>'grant'")
  export GRANT1 GRANT2
  # 5000 of debt for each customer, through the real sale RPC.
  for pair in "$CUST_A:CC-R-A:cc-sale-a:cc-li-a:cc-pay-a" \
              "$CUST_B:CC-R-B:cc-sale-b:cc-li-b:cc-pay-b"; do
    IFS=':' read -r debtor receipt sale line pay <<<"$pair"
    $PSQL -c "SELECT pos_create_sale(
      '$CUST','cc-owner','fp-cc1','$SHIFT','$receipt',
      jsonb_build_array(jsonb_build_object(
        'id','$line','product_id','MANUAL','product_name_snapshot','Rice',
        'quantity_text','1','unit_price_snapshot_minor_units',5000,
        'line_total_minor_units',5000)),
      'LOAN',0,0,'Debtor','$sale',
      jsonb_build_array(jsonb_build_object(
        'id','$pay','method','LOAN','amount_minor_units',5000)),
      '$debtor');" >/dev/null
  done
}

outstanding() { # $1=customer id
  $PSQL -c "SELECT outstanding_minor_units FROM pos_credit_customer_balances('$CUST')
            WHERE pos_customer_id='$1'"
}

assert_eq() { # $1=label $2=actual $3=expected
  if [ "$2" != "$3" ]; then
    echo "FAIL $1: expected '$3', got '$2'" >&2
    exit 1
  fi
  echo "PASS $1"
}

repay() { # $1=customer $2=repayment id $3=amount
  $PSQL -c "SELECT pos_record_credit_repayment('$CUST', jsonb_build_object(
    'id','$2','customer_id','$1',
    'cash_minor_units','$3','bank_minor_units',0,
    'created_by','cc-owner'));"
}

echo "== credit concurrency: seeding =="
seed
assert_eq "A seed: debtor owes 5000" "$(outstanding "$CUST_A")" "5000"

echo "== A: two tills collect the full 5000 at once =="
# Both sessions sleep to the same instant, then race. The first to reach the
# FOR UPDATE lock wins; the second blocks, re-reads, and finds nothing left.
( sleep 0.4; repay "$CUST_A" 'cc-rep-a1' 5000 ) >/tmp/cc_a1.out 2>/tmp/cc_a1.err &
P1=$!
( sleep 0.4; repay "$CUST_A" 'cc-rep-a2' 5000 ) >/tmp/cc_a2.out 2>/tmp/cc_a2.err &
P2=$!
RC1=0; RC2=0
wait $P1 || RC1=$?
wait $P2 || RC2=$?
if [ $RC1 -eq 0 ] && [ $RC2 -eq 0 ]; then
  echo "FAIL A: both collections succeeded — the balance was paid twice" >&2
  exit 1
fi
if [ $RC1 -ne 0 ] && [ $RC2 -ne 0 ]; then
  echo "FAIL A: both collections were refused" >&2
  cat /tmp/cc_a1.err /tmp/cc_a2.err >&2
  exit 1
fi
# The loser must have been refused for the right reason, not a deadlock or a
# constraint violation that happens to produce a non-zero exit.
LOSER_ERR="$(cat /tmp/cc_a1.err /tmp/cc_a2.err)"
if ! grep -qi "Repayment exceeds the outstanding balance" <<<"$LOSER_ERR"; then
  echo "FAIL A: loser refused for the wrong reason: $LOSER_ERR" >&2
  exit 1
fi
echo "PASS A exactly one collection accepted"
assert_eq "A customer settled, never in credit" "$(outstanding "$CUST_A")" "0"
STORED=$($PSQL -c "SELECT count(*) FROM credit_repayments
  WHERE customer_id='$CUST' AND pos_customer_id='$CUST_A'")
assert_eq "A only one repayment row" "$STORED" "1"

echo "== B: the same race through the sync gateway =="
# Two devices each push a 2500 collection for the same customer. Both are
# legitimate halves, so both must land exactly once, and the balance must be
# exactly zero.
stage_and_apply() { # $1=device $2=repayment id $3=amount $4=grant
  $PSQL -c "INSERT INTO sync_mirror
      (customer_id, entity_type, entity_id, operation, device_id, payload,
       actor_grant_hash, apply_status)
    VALUES ('$CUST','credit_repayment','$2','UPSERT','$1',
      jsonb_build_object('repayment', jsonb_build_object(
        'id','$2','customer_id','$CUST_B',
        'cash_minor_units','$3','bank_minor_units',0,
        'created_by','cc-owner')),
      pos_actor_grant_hash('$4'),'PENDING')
    ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
      payload=EXCLUDED.payload, device_id=EXCLUDED.device_id,
      actor_grant_hash=EXCLUDED.actor_grant_hash,
      apply_status='PENDING', apply_error=NULL;
    SELECT pos_sync_apply('$CUST', 500, '$1');" >/dev/null
}
( sleep 0.4; stage_and_apply 'fp-cc1' 'cc-rep-b1' 2500 "$GRANT1" ) >/tmp/cc_b1.out 2>/tmp/cc_b1.err &
P1=$!
( sleep 0.4; stage_and_apply 'fp-cc2' 'cc-rep-b2' 2500 "$GRANT2" ) >/tmp/cc_b2.out 2>/tmp/cc_b2.err &
P2=$!
RC1=0; RC2=0
wait $P1 || RC1=$?
wait $P2 || RC2=$?
if [ $RC1 -ne 0 ] || [ $RC2 -ne 0 ]; then
  echo "FAIL B: a sync push errored" >&2
  cat /tmp/cc_b1.err /tmp/cc_b2.err >&2
  exit 1
fi
ROWS=$($PSQL -c "SELECT count(*) FROM credit_repayments
  WHERE customer_id='$CUST' AND pos_customer_id='$CUST_B'")
assert_eq "B both halves stored exactly once" "$ROWS" "2"
assert_eq "B customer settled" "$(outstanding "$CUST_B")" "0"
PENDING=$($PSQL -c "SELECT count(*) FROM sync_mirror
  WHERE customer_id='$CUST' AND entity_type='credit_repayment'
    AND entity_id IN ('cc-rep-b1','cc-rep-b2') AND apply_status<>'APPLIED'")
assert_eq "B no push left unapplied" "$PENDING" "0"

echo "== credit concurrency: ALL PASSED =="
