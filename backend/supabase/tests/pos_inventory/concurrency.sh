#!/usr/bin/env bash
# POS inventory concurrency proof on the cold-replayed scratch schema.
# Two real psql sessions race sales against one stock row. Exactly one may win;
# the loser must roll back without a rejected movement or negative balance.
set -euo pipefail

PSQL="psql -v ON_ERROR_STOP=1 -q -tA"
CUST='bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'

$PSQL <<SQL
DELETE FROM public.inventory_stock_adjustments WHERE customer_id='$CUST';
DELETE FROM public.inventory_sync_conflicts WHERE customer_id='$CUST';
DELETE FROM public.stock_movements WHERE customer_id='$CUST';
DELETE FROM public.sync_mirror WHERE customer_id='$CUST';
DELETE FROM public.void_requests WHERE customer_id='$CUST';
DELETE FROM public.pos_audit_logs WHERE customer_id='$CUST';
DELETE FROM public.cash_movement_reconciliations WHERE customer_id='$CUST';
DELETE FROM public.cash_movements WHERE customer_id='$CUST';
DELETE FROM public.sale_items WHERE customer_id='$CUST';
DELETE FROM public.sales WHERE customer_id='$CUST';
DELETE FROM public.store_inventory WHERE customer_id='$CUST';
DELETE FROM public.stores WHERE customer_id='$CUST';
DELETE FROM public.pos_products WHERE customer_id='$CUST';
DELETE FROM public.shifts WHERE customer_id='$CUST';
DELETE FROM public.pos_users WHERE customer_id='$CUST';
DELETE FROM public.device_registrations
WHERE activation_code='POS-INV-RACE-CODE-AAAA-BBBB';
DELETE FROM public.licenses
WHERE activation_code='POS-INV-RACE-CODE-AAAA-BBBB';
DELETE FROM public.customers WHERE id='$CUST';

INSERT INTO public.customers (id, name)
VALUES ('$CUST', 'POS Inventory Race Shop');
INSERT INTO public.licenses (activation_code, customer_id, seat_limit)
VALUES ('POS-INV-RACE-CODE-AAAA-BBBB', '$CUST', 10);
INSERT INTO public.device_registrations
  (activation_code, device_fingerprint, device_name)
VALUES ('POS-INV-RACE-CODE-AAAA-BBBB', 'dev-race', 'POS race till');
INSERT INTO public.pos_users
  (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
VALUES
  ('race-owner', '$CUST', 'race-owner', 'OWNER', 's', 'h', true, '[]'::jsonb),
  ('race-cashier', '$CUST', 'race-cashier', 'CASHIER', 's', 'h', true, '["pos"]'::jsonb);
INSERT INTO public.shifts
  (id, customer_id, cashier_id, opening_cash_minor_units, status, opened_at,
   device_id)
VALUES ('shift-race', '$CUST', 'race-cashier', 0, 'OPEN', now(), 'dev-race');
INSERT INTO public.stores
  (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
VALUES ('store-race', '$CUST', 'Race Store', true, now(), now());
INSERT INTO public.pos_products
  (id, customer_id, name, code, unit, selling_price_minor_units,
   bought_price_minor_units, is_active, created_at, updated_at)
VALUES ('p-race', '$CUST', 'Race Product', 'POS-RACE', 'Pc', 5000, 3000,
        1, now(), now());
INSERT INTO public.store_inventory
  (id, customer_id, store_id, product_id, on_hand_milliunits,
   reorder_milliunits, created_at, updated_at)
VALUES ('si-race', '$CUST', 'store-race', 'p-race', 1000, 0, now(), now());
SQL

sale_sql() { # $1=sale id $2=item id $3=quantity
  cat <<SQL
BEGIN;
SELECT public.pos_create_sale(
  '$CUST'::uuid, 'race-cashier', 'dev-race', 'shift-race', 'R-$1',
  jsonb_build_array(jsonb_build_object(
    'id', '$2', 'product_id', 'p-race', 'stock_store_id', 'store-race',
    'product_name_snapshot', 'Race Product', 'quantity_text', '$3',
    'billing_quantity_milliunits', $3,
    'unit_price_snapshot_minor_units', 5000,
    'line_discount_minor_units', 0,
    'line_total_minor_units', (5000 * $3 + 500) / 1000)),
  'CASH', 0::bigint, ((5000 * $3 + 500) / 1000)::bigint,
  NULL::text, '$1');
SELECT pg_sleep(3);
COMMIT;
SQL
}

echo "== A: concurrent 600-unit sales cannot oversell 1000 units =="
sale_sql sale-race-a item-race-a 600 > /tmp/pos_inv_race_a.sql
sale_sql sale-race-b item-race-b 600 > /tmp/pos_inv_race_b.sql
$PSQL -f /tmp/pos_inv_race_a.sql > /tmp/pos_inv_race_a.out 2> /tmp/pos_inv_race_a.err &
P_A=$!
sleep 1
$PSQL -f /tmp/pos_inv_race_b.sql > /tmp/pos_inv_race_b.out 2> /tmp/pos_inv_race_b.err &
P_B=$!
RC_A=0; RC_B=0
wait "$P_A" || RC_A=$?
wait "$P_B" || RC_B=$?
if { [ "$RC_A" -eq 0 ] && [ "$RC_B" -eq 0 ]; } ||
   { [ "$RC_A" -ne 0 ] && [ "$RC_B" -ne 0 ]; }; then
  echo "FAIL A: expected exactly one successful sale" >&2
  cat /tmp/pos_inv_race_a.err /tmp/pos_inv_race_b.err >&2
  exit 1
fi
if [ "$RC_A" -ne 0 ]; then
  grep -q 'INVENTORY_INSUFFICIENT_STOCK' /tmp/pos_inv_race_a.err || {
    echo "FAIL A: session A failed for the wrong reason" >&2
    cat /tmp/pos_inv_race_a.err >&2; exit 1; }
else
  grep -q 'INVENTORY_INSUFFICIENT_STOCK' /tmp/pos_inv_race_b.err || {
    echo "FAIL A: session B failed for the wrong reason" >&2
    cat /tmp/pos_inv_race_b.err >&2; exit 1; }
fi
STOCK=$($PSQL -c "SELECT on_hand_milliunits FROM public.store_inventory
  WHERE customer_id='$CUST' AND id='si-race'")
SALES=$($PSQL -c "SELECT count(*) FROM public.sales WHERE customer_id='$CUST'")
MOVES=$($PSQL -c "SELECT count(*) FROM public.stock_movements
  WHERE customer_id='$CUST' AND status='APPLIED'")
REJECTED=$($PSQL -c "SELECT count(*) FROM public.stock_movements
  WHERE customer_id='$CUST' AND status='REJECTED'")
[ "$STOCK" = "400" ] || { echo "FAIL A: stock=$STOCK" >&2; exit 1; }
[ "$SALES" = "1" ] || { echo "FAIL A: sales=$SALES" >&2; exit 1; }
[ "$MOVES" = "1" ] || { echo "FAIL A: applied movements=$MOVES" >&2; exit 1; }
[ "$REJECTED" = "0" ] || { echo "FAIL A: rejected movements=$REJECTED" >&2; exit 1; }
echo "PASS A: one sale committed, one rolled back, stock=400, no negative balance"

echo "== B: concurrent replay of one sale identity converges to one deduction =="
$PSQL <<SQL
INSERT INTO public.pos_products
  (id, customer_id, name, code, unit, selling_price_minor_units,
   bought_price_minor_units, is_active, created_at, updated_at)
VALUES ('p-replay', '$CUST', 'Replay Product', 'POS-REPLAY', 'Pc', 5000, 3000,
        1, now(), now());
INSERT INTO public.store_inventory
  (id, customer_id, store_id, product_id, on_hand_milliunits,
   reorder_milliunits, created_at, updated_at)
VALUES ('si-replay', '$CUST', 'store-race', 'p-replay', 1000, 0, now(), now());
SQL
# Same deterministic sale/item identity and payload in both sessions.
sale_sql sale-replay item-replay 400 | sed 's/p-race/p-replay/g' > /tmp/pos_inv_replay.sql
$PSQL -f /tmp/pos_inv_replay.sql > /tmp/pos_inv_replay_a.out 2> /tmp/pos_inv_replay_a.err &
P_A=$!
sleep 1
$PSQL -f /tmp/pos_inv_replay.sql > /tmp/pos_inv_replay_b.out 2> /tmp/pos_inv_replay_b.err &
P_B=$!
RC_A=0; RC_B=0
wait "$P_A" || RC_A=$?
wait "$P_B" || RC_B=$?
if [ "$RC_A" -ne 0 ] || [ "$RC_B" -ne 0 ]; then
  echo "FAIL B: identical replay should converge without an error" >&2
  cat /tmp/pos_inv_replay_a.err /tmp/pos_inv_replay_b.err >&2
  exit 1
fi
STOCK=$($PSQL -c "SELECT on_hand_milliunits FROM public.store_inventory
  WHERE customer_id='$CUST' AND id='si-replay'")
SALES=$($PSQL -c "SELECT count(*) FROM public.sales
  WHERE customer_id='$CUST' AND id='sale-replay'")
MOVES=$($PSQL -c "SELECT count(*) FROM public.stock_movements
  WHERE customer_id='$CUST' AND sale_item_id='item-replay'")
[ "$STOCK" = "600" ] || { echo "FAIL B: stock=$STOCK" >&2; exit 1; }
[ "$SALES" = "1" ] || { echo "FAIL B: sales=$SALES" >&2; exit 1; }
[ "$MOVES" = "1" ] || { echo "FAIL B: movements=$MOVES" >&2; exit 1; }
echo "PASS B: identical concurrent replays produced one sale and one deduction"

# C: sync must take the tenant lock before it locks a store row. A test-only
# trigger widens the old lock-order window: sync pauses while updating the store
# while a direct sale starts. The fixed wrapper serializes them without deadlock.
echo "== C: concurrent sync and direct sale share one lock order =="
$PSQL <<SQL
CREATE OR REPLACE FUNCTION public.pos_test_pause_store_update()
RETURNS trigger LANGUAGE plpgsql AS \$\$
BEGIN
  PERFORM pg_catalog.pg_sleep(3);
  RETURN NEW;
END
\$\$;
CREATE TRIGGER pos_test_pause_store_update
AFTER UPDATE ON public.stores
FOR EACH ROW WHEN (NEW.id = 'store-race')
EXECUTE FUNCTION public.pos_test_pause_store_update();

DO \$\$
DECLARE
  v_owner_grant text := (public.pos_issue_actor_grant(
    '$CUST'::uuid, 'race-owner', 'dev-race', 3600)->>'grant');
  v_cashier_grant text := (public.pos_issue_actor_grant(
    '$CUST'::uuid, 'race-cashier', 'dev-race', 3600)->>'grant');
BEGIN
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES
    ('$CUST'::uuid, 'store', 'store-race', 'UPSERT', 'dev-race',
     jsonb_build_object('store', jsonb_build_object(
       'id', 'store-race', 'name', 'Race Store', 'pos_direct_deduction', true,
       'created_at', '2029-01-01T00:00:00Z',
       'updated_at', '2035-01-01T00:00:00Z', 'deleted_at', NULL)),
     public.pos_actor_grant_hash(v_owner_grant), 'PENDING'),
    ('$CUST'::uuid, 'sale', 'sale-lock-sync', 'UPSERT', 'dev-race',
     jsonb_build_object(
       'sale', jsonb_build_object(
         'receipt_number', 'R-sale-lock-sync', 'payment_method', 'CASH',
         'discount_minor_units', 0, 'amount_paid_minor_units', 500,
         'device_id', 'dev-race'),
       'items', jsonb_build_array(jsonb_build_object(
         'id', 'item-lock-sync', 'product_id', 'p-race',
         'stock_store_id', 'store-race', 'product_name_snapshot', 'Race Product',
         'quantity_text', '100', 'billing_quantity_milliunits', 100,
         'unit_price_snapshot_minor_units', 5000,
         'line_discount_minor_units', 0, 'line_total_minor_units', 500))),
     public.pos_actor_grant_hash(v_cashier_grant), 'PENDING');
END
\$\$;
SQL

$PSQL <<SQL > /tmp/pos_inv_lock_sync.out 2> /tmp/pos_inv_lock_sync.err &
BEGIN;
SELECT public.pos_sync_apply('$CUST'::uuid, 100, 'dev-race');
COMMIT;
SQL
P_SYNC=$!
sleep 1
sale_sql sale-lock-direct item-lock-direct 100 > /tmp/pos_inv_lock_direct.sql
$PSQL -f /tmp/pos_inv_lock_direct.sql > /tmp/pos_inv_lock_direct.out 2> /tmp/pos_inv_lock_direct.err &
P_DIRECT=$!
RC_SYNC=0; RC_DIRECT=0
wait "$P_SYNC" || RC_SYNC=$?
wait "$P_DIRECT" || RC_DIRECT=$?
if [ "$RC_SYNC" -ne 0 ] || [ "$RC_DIRECT" -ne 0 ]; then
  echo "FAIL C: sync/direct sale deadlocked or failed" >&2
  cat /tmp/pos_inv_lock_sync.err /tmp/pos_inv_lock_direct.err >&2
  exit 1
fi
STOCK=$($PSQL -c "SELECT on_hand_milliunits FROM public.store_inventory
  WHERE customer_id='$CUST' AND id='si-race'")
SYNC_SALES=$($PSQL -c "SELECT count(*) FROM public.sales
  WHERE customer_id='$CUST' AND id='sale-lock-sync'")
DIRECT_SALES=$($PSQL -c "SELECT count(*) FROM public.sales
  WHERE customer_id='$CUST' AND id='sale-lock-direct'")
MOVES=$($PSQL -c "SELECT count(*) FROM public.stock_movements
  WHERE customer_id='$CUST' AND sale_item_id IN ('item-lock-sync', 'item-lock-direct')
    AND status='APPLIED'")
[ "$STOCK" = "200" ] || { echo "FAIL C: stock=$STOCK" >&2; exit 1; }
[ "$SYNC_SALES" = "1" ] || { echo "FAIL C: sync sales=$SYNC_SALES" >&2; exit 1; }
[ "$DIRECT_SALES" = "1" ] || { echo "FAIL C: direct sales=$DIRECT_SALES" >&2; exit 1; }
[ "$MOVES" = "2" ] || { echo "FAIL C: applied movements=$MOVES" >&2; exit 1; }
$PSQL <<SQL
DROP TRIGGER pos_test_pause_store_update ON public.stores;
DROP FUNCTION public.pos_test_pause_store_update();
SQL
echo "PASS C: sync and direct sale both committed without deadlock"

echo "pos_inventory_concurrency_test: ALL PASSED"
