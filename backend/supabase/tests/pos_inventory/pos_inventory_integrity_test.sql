-- POS inventory movement, synchronization, conflict, and void invariants.
-- Runs only against the cold-replayed scratch schema. Never run in production.
\set ON_ERROR_STOP on
\pset footer off

CREATE OR REPLACE FUNCTION pg_temp.expect_true(
  p_label text, p_ok boolean, p_detail text DEFAULT ''
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok THEN RAISE NOTICE 'PASS % %', p_label, p_detail;
  ELSE RAISE EXCEPTION 'FAIL %: %', p_label, p_detail; END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.expect_error(
  p_label text, p_sql text, p_pattern text
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%' || p_pattern || '%' THEN
      RAISE NOTICE 'PASS % (expected error: %)', p_label, SQLERRM;
      RETURN;
    END IF;
    RAISE EXCEPTION 'FAIL %: expected /%/ got: %', p_label, p_pattern, SQLERRM;
  END;
  RAISE EXCEPTION 'FAIL %: expected error /%/ but succeeded', p_label, p_pattern;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.line(
  p_id text, p_product text, p_store text, p_quantity bigint,
  p_price bigint DEFAULT 5000, p_name text DEFAULT 'Inventory product'
) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'id', p_id, 'product_id', p_product, 'stock_store_id', p_store,
    'product_name_snapshot', p_name, 'quantity_text', p_quantity::text,
    'billing_quantity_milliunits', p_quantity,
    'unit_price_snapshot_minor_units', p_price,
    'line_discount_minor_units', 0,
    'line_total_minor_units', (p_price * p_quantity + 500) / 1000)
$$;

CREATE OR REPLACE FUNCTION pg_temp.manual_line(
  p_id text, p_total bigint DEFAULT 1000
) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'id', p_id, 'product_id', 'MANUAL', 'stock_store_id', NULL,
    'product_name_snapshot', 'Manual item', 'quantity_text', '1',
    'unit_price_snapshot_minor_units', p_total,
    'line_discount_minor_units', 0, 'line_total_minor_units', p_total)
$$;

CREATE OR REPLACE FUNCTION pg_temp.create_sale(
  p_sale_id text, p_items jsonb, p_receipt text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  RETURN public.pos_create_sale(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'::uuid, 'pos-cashier', 'dev-pos',
    'shift-pos', COALESCE(p_receipt, 'R-' || p_sale_id), p_items,
    'CASH', 0::bigint,
    (SELECT COALESCE(sum((item->>'line_total_minor_units')::bigint), 0)
       FROM jsonb_array_elements(p_items) item)::bigint,
    NULL::text, p_sale_id);
END $$;

CREATE OR REPLACE FUNCTION pg_temp.seed_store(
  p_id text, p_direct boolean DEFAULT true
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO public.stores
    (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
  VALUES (p_id, 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', p_id, p_direct, now(), now())
  ON CONFLICT (customer_id, id) DO NOTHING;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.seed_product(
  p_id text, p_store text, p_stock bigint
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO public.pos_products
    (id, customer_id, name, code, unit, selling_price_minor_units,
     bought_price_minor_units, is_active, created_at, updated_at)
  VALUES (p_id, 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', p_id, p_id, 'Pc',
          5000, 3000, 1, now(), now())
  ON CONFLICT (customer_id, id) DO NOTHING;
  INSERT INTO public.store_inventory
    (id, customer_id, store_id, product_id, on_hand_milliunits,
     reorder_milliunits, created_at, updated_at)
  VALUES ('si-' || p_id, 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', p_store, p_id,
          p_stock, 0, now(), now())
  ON CONFLICT (customer_id, id) DO NOTHING;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.stock(
  p_store text, p_product text
) RETURNS bigint LANGUAGE sql AS $$
  SELECT on_hand_milliunits FROM public.store_inventory
  WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
    AND store_id = p_store AND product_id = p_product AND deleted_at IS NULL
$$;

CREATE OR REPLACE FUNCTION pg_temp.stage_sale(
  p_sale_id text, p_items jsonb
) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_grant text;
BEGIN
  SELECT token INTO v_grant FROM pg_temp.grants WHERE label = 'pos';
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'sale', p_sale_id, 'UPSERT',
          'dev-pos', jsonb_build_object(
            'sale', jsonb_build_object(
              'receipt_number', 'R-' || p_sale_id, 'payment_method', 'CASH',
              'discount_minor_units', 0,
              'amount_paid_minor_units', 100000, 'device_id', 'dev-pos'),
            'items', p_items),
          public.pos_actor_grant_hash(v_grant), 'PENDING')
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
    payload = EXCLUDED.payload, actor_grant_hash = EXCLUDED.actor_grant_hash,
    device_id = EXCLUDED.device_id, apply_status = 'PENDING',
    apply_error = NULL, applied_at = NULL, received_at = now();
END $$;

CREATE OR REPLACE FUNCTION pg_temp.stage_store(
  p_id text, p_direct jsonb, p_updated text
) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_grant text;
BEGIN
  SELECT token INTO v_grant FROM pg_temp.grants WHERE label = 'owner';
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'store', p_id, 'UPSERT',
          'dev-pos', jsonb_build_object('store', jsonb_build_object(
            'id', p_id, 'name', p_id, 'pos_direct_deduction', p_direct,
            'created_at', '2029-01-01T00:00:00Z',
            'updated_at', p_updated, 'deleted_at', NULL)),
          public.pos_actor_grant_hash(v_grant), 'PENDING')
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
    payload = EXCLUDED.payload, actor_grant_hash = EXCLUDED.actor_grant_hash,
    device_id = EXCLUDED.device_id, apply_status = 'PENDING',
    apply_error = NULL, applied_at = NULL, received_at = now();
END $$;

CREATE OR REPLACE FUNCTION pg_temp.stage_store_as_inventory_staff(
  p_id text, p_direct jsonb, p_updated text
) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_grant text;
BEGIN
  SELECT token INTO v_grant FROM pg_temp.grants WHERE label = 'inventory';
  INSERT INTO public.sync_mirror
    (customer_id, entity_type, entity_id, operation, device_id, payload,
     actor_grant_hash, apply_status)
  VALUES ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'store', p_id, 'UPSERT',
          'dev-pos', jsonb_build_object('store', jsonb_build_object(
            'id', p_id, 'name', p_id, 'pos_direct_deduction', p_direct,
            'created_at', '2032-01-01T00:00:00Z',
            'updated_at', p_updated, 'deleted_at', NULL)),
          public.pos_actor_grant_hash(v_grant), 'PENDING')
  ON CONFLICT (customer_id, entity_type, entity_id) DO UPDATE SET
    payload = EXCLUDED.payload, actor_grant_hash = EXCLUDED.actor_grant_hash,
    device_id = EXCLUDED.device_id, apply_status = 'PENDING',
    apply_error = NULL, applied_at = NULL, received_at = now();
END $$;

-- Fixture --------------------------------------------------------------------
DELETE FROM public.inventory_stock_adjustments
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
DELETE FROM public.inventory_sync_conflicts
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
DELETE FROM public.stock_movements
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
DELETE FROM public.sync_mirror
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
DELETE FROM public.void_requests
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
DELETE FROM public.pos_audit_logs
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
-- Round 4: E2 - cash_movement_reconciliations table was removed.
DELETE FROM public.cash_movements
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
DELETE FROM public.sale_items
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
DELETE FROM public.sales
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
DELETE FROM public.store_inventory
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
DELETE FROM public.stores
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
DELETE FROM public.pos_products
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
DELETE FROM public.shifts
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
DELETE FROM public.pos_users
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
DELETE FROM public.device_registrations
WHERE activation_code = 'POS-INV-CODE-AAAA-BBBB-CCCC';
DELETE FROM public.licenses
WHERE activation_code = 'POS-INV-CODE-AAAA-BBBB-CCCC';
DELETE FROM public.customers
WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

INSERT INTO public.customers (id, name)
VALUES ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'POS Inventory Test');
INSERT INTO public.licenses (activation_code, customer_id, seat_limit)
VALUES ('POS-INV-CODE-AAAA-BBBB-CCCC',
        'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 10);
INSERT INTO public.device_registrations
  (activation_code, device_fingerprint, device_name)
VALUES ('POS-INV-CODE-AAAA-BBBB-CCCC', 'dev-pos', 'POS inventory till');
INSERT INTO public.pos_users
  (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
VALUES
  ('pos-owner', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'pos-owner',
   'OWNER', 's', 'h', true, '[]'::jsonb),
  ('pos-cashier', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'pos-cashier',
   'CASHIER', 's', 'h', true, '["pos"]'::jsonb),
  ('pos-inventory-staff', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
   'pos-inventory-staff', 'CASHIER', 's', 'h', true, '["inventory"]'::jsonb);
INSERT INTO public.shifts
  (id, customer_id, cashier_id, opening_cash_minor_units, status, opened_at,
   device_id)
VALUES ('shift-pos', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'pos-cashier',
        0, 'OPEN', now(), 'dev-pos');

CREATE TEMP TABLE grants (label text PRIMARY KEY, token text NOT NULL);
INSERT INTO grants VALUES
  ('pos', (public.pos_issue_actor_grant(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'pos-cashier', 'dev-pos', 3600)->>'grant')),
  ('owner', (public.pos_issue_actor_grant(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'pos-owner', 'dev-pos', 3600)->>'grant')),
  ('inventory', (public.pos_issue_actor_grant(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'pos-inventory-staff', 'dev-pos', 3600)->>'grant'));

SELECT pg_temp.seed_store('store-direct');
SELECT pg_temp.seed_store('store-other');
SELECT pg_temp.seed_store('store-warehouse', false);
SELECT pg_temp.seed_product('p-main', 'store-direct', 5000);
SELECT pg_temp.seed_product('p-short', 'store-direct', 500);
SELECT pg_temp.seed_product('p-warehouse', 'store-warehouse', 5000);
SELECT pg_temp.seed_product('p-sync', 'store-direct', 2000);
SELECT pg_temp.seed_product('p-offline', 'store-direct', 1000);

-- Direct sale: snapshots, negotiated price isolation, and atomic deduction -----
DO $$
DECLARE v_result jsonb;
BEGIN
  v_result := pg_temp.create_sale('sale-main', jsonb_build_array(
    pg_temp.line('item-main', 'p-main', 'store-direct', 1000, 4500, 'Sugar')));
  PERFORM pg_temp.expect_true('P1 inventory sale applied',
    v_result->>'inventory_status' = 'APPLIED');
  PERFORM pg_temp.expect_true('P2 sale line snapshots retained',
    (SELECT product_id = 'p-main' AND stock_store_id = 'store-direct'
       AND product_name_snapshot = 'Sugar' AND quantity_text = '1000'
       AND billing_quantity_milliunits = 1000
       AND unit_price_snapshot_minor_units = 4500
       FROM public.sale_items WHERE customer_id =
         'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' AND id = 'item-main'));
  PERFORM pg_temp.expect_true('P3 negotiated price did not change catalogue',
    (SELECT selling_price_minor_units = 5000 FROM public.pos_products
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND id = 'p-main'));
  PERFORM pg_temp.expect_true('P4 stock deducted once', pg_temp.stock('store-direct', 'p-main') = 4000);
  PERFORM pg_temp.expect_true('P5 durable deduction identity',
    (SELECT count(*) = 1 FROM public.stock_movements
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND id = 'stock:item-main:deduct' AND status = 'APPLIED'));
END $$;

-- Lost acknowledgement / repeated outbox delivery is a no-op.
DO $$
DECLARE v_result jsonb;
BEGIN
  v_result := pg_temp.create_sale('sale-main', '[]'::jsonb, 'ignored-retry');
  PERFORM pg_temp.expect_true('P6 duplicate sale is idempotent',
    (v_result->>'duplicate')::boolean AND v_result->>'inventory_status' = 'APPLIED');
  PERFORM pg_temp.expect_true('P7 duplicate sale did not deduct again',
    pg_temp.stock('store-direct', 'p-main') = 4000
    AND (SELECT count(*) FROM public.stock_movements
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND sale_item_id = 'item-main') = 1);
END $$;

-- Invalid quantity and direct oversell roll back the complete sale -------------
SELECT pg_temp.expect_error('P8 zero quantity refused',
  $$SELECT pg_temp.create_sale('sale-zero', jsonb_build_array(
    pg_temp.line('item-zero', 'p-main', 'store-direct', 0)))$$,
  'INVALID_INVENTORY_QUANTITY');
SELECT pg_temp.expect_true('P9 zero-quantity sale absent',
  NOT EXISTS (SELECT 1 FROM public.sales WHERE customer_id =
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' AND id = 'sale-zero'));

SELECT pg_temp.expect_error('P10 insufficient direct stock refused',
  $$SELECT pg_temp.create_sale('sale-short', jsonb_build_array(
    pg_temp.line('item-short', 'p-short', 'store-direct', 1000)))$$,
  'INVENTORY_INSUFFICIENT_STOCK');
SELECT pg_temp.expect_true('P11 failed direct sale left no rows or stock change',
  NOT EXISTS (SELECT 1 FROM public.sales WHERE customer_id =
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' AND id = 'sale-short')
  AND pg_temp.stock('store-direct', 'p-short') = 500
  AND NOT EXISTS (SELECT 1 FROM public.stock_movements
    WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
      AND sale_item_id = 'item-short'));

-- A later line failure rolls back an earlier line's movement too.
SELECT pg_temp.expect_error('P12 multi-line stock failure rolls back',
  $$SELECT pg_temp.create_sale('sale-atomic', jsonb_build_array(
    pg_temp.line('item-atomic-ok', 'p-main', 'store-direct', 100),
    pg_temp.line('item-atomic-short', 'p-short', 'store-direct', 1000)))$$,
  'INVENTORY_INSUFFICIENT_STOCK');
SELECT pg_temp.expect_true('P13 atomic rollback preserved stock and ledger',
  pg_temp.stock('store-direct', 'p-main') = 4000
  AND pg_temp.stock('store-direct', 'p-short') = 500
  AND NOT EXISTS (SELECT 1 FROM public.sales WHERE customer_id =
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' AND id = 'sale-atomic')
  AND NOT EXISTS (SELECT 1 FROM public.stock_movements
    WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
      AND sale_item_id IN ('item-atomic-ok', 'item-atomic-short')));

-- Manual/historical rows remain inventory-free.
DO $$
DECLARE v_result jsonb;
BEGIN
  v_result := pg_temp.create_sale('sale-manual', jsonb_build_array(pg_temp.manual_line('item-manual')));
  PERFORM pg_temp.expect_true('P14 manual sale remains compatible',
    v_result->>'inventory_status' = 'MANUAL'
    AND (SELECT stock_store_id IS NULL FROM public.sale_items
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' AND id = 'item-manual'));
  PERFORM pg_temp.expect_true('P15 manual sale has no movement',
    NOT EXISTS (SELECT 1 FROM public.stock_movements
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND sale_id = 'sale-manual'));
  PERFORM public.pos_void_sale('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
    'pos-owner', 'sale-manual', 'manual void');
  PERFORM pg_temp.expect_true('P16 manual void does not invent stock',
    NOT EXISTS (SELECT 1 FROM public.stock_movements
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND sale_id = 'sale-manual'));
END $$;

-- Explicit warehouse boundary -------------------------------------------------
SELECT pg_temp.expect_error('P17 warehouse store refused for direct deduction',
  $$SELECT pg_temp.create_sale('sale-warehouse', jsonb_build_array(
    pg_temp.line('item-warehouse', 'p-warehouse', 'store-warehouse', 100)))$$,
  'INVENTORY_STORE_NOT_DIRECT');
SELECT pg_temp.expect_true('P18 warehouse refusal left no sale or movement',
  NOT EXISTS (SELECT 1 FROM public.sales WHERE customer_id =
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' AND id = 'sale-warehouse')
  AND pg_temp.stock('store-warehouse', 'p-warehouse') = 5000);

-- POS-only authorization and tenant-aware conflict visibility ------------------
SELECT pg_temp.expect_error('P19 cashier cannot resolve owner conflicts',
  $$SELECT public.pos_resolve_inventory_conflict(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'pos-cashier', 'missing', 0, 'note')$$,
  'owner authorization');
SELECT pg_temp.expect_error('P20 cashier cannot void',
  $$SELECT public.pos_void_sale('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
    'pos-cashier', 'sale-main', 'not owner')$$,
  'owner authorization');

-- Cloud movement replay is idempotent and balance writes remain guarded ---------
DO $$
DECLARE v_result jsonb;
BEGIN
  v_result := public.pos_apply_stock_movement(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'sale-main', 'item-main',
    'SALE_DEDUCTION', 'pos-cashier');
  PERFORM pg_temp.expect_true('P21 movement replay is a no-op',
    (v_result->>'duplicate')::boolean AND v_result->>'status' = 'APPLIED'
    AND pg_temp.stock('store-direct', 'p-main') = 4000);
END $$;
SELECT pg_temp.expect_error('P22 absolute movement-backed balance write refused',
  $$UPDATE public.store_inventory SET on_hand_milliunits = 9999
    WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
      AND store_id = 'store-direct' AND product_id = 'p-main'$$,
  'absolute balance changes are disabled');

-- Void restoration uses the original deduction store, not mutable selection ----
DO $$
DECLARE v_result jsonb;
BEGIN
  UPDATE public.sale_items SET stock_store_id = 'store-other'
  WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' AND id = 'item-main';
  PERFORM public.pos_void_sale('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
    'pos-owner', 'sale-main', 'full void');
  PERFORM pg_temp.expect_true('P23 full void restored original store once',
    pg_temp.stock('store-direct', 'p-main') = 5000
    AND pg_temp.stock('store-other', 'p-main') IS NULL
    AND (SELECT count(*) = 1 FROM public.stock_movements
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND sale_item_id = 'item-main' AND kind = 'VOID_RESTORATION'
        AND status = 'APPLIED' AND store_id = 'store-direct'));
  v_result := public.pos_apply_stock_movement(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'sale-main', 'item-main',
    'VOID_RESTORATION', 'pos-owner');
  PERFORM pg_temp.expect_true('P24 duplicate restoration is a no-op',
    (v_result->>'duplicate')::boolean
    AND pg_temp.stock('store-direct', 'p-main') = 5000);
END $$;

-- Approved void path restores exactly once as well.
DO $$
DECLARE v_result jsonb;
BEGIN
  v_result := pg_temp.create_sale('sale-approved', jsonb_build_array(
    pg_temp.line('item-approved', 'p-sync', 'store-direct', 500)));
  INSERT INTO public.void_requests
    (id, customer_id, sale_id, requested_by, reason, status, created_at)
  VALUES ('req-approved', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
          'sale-approved', 'pos-cashier', 'approved return', 'PENDING', now());
  PERFORM public.pos_approve_void('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
    'pos-owner', 'req-approved');
  PERFORM pg_temp.expect_true('P25 approved void restored once',
    pg_temp.stock('store-direct', 'p-sync') = 2000
    AND (SELECT count(*) = 1 FROM public.stock_movements
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND sale_item_id = 'item-approved' AND kind = 'VOID_RESTORATION'));
END $$;

-- Sync: available offline sale deducts once; duplicate delivery is a no-op ------
DELETE FROM public.sync_mirror
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
SELECT pg_temp.seed_product('p-sync-online', 'store-direct', 2000);
SELECT pg_temp.stage_sale('sale-sync-online', jsonb_build_array(
  pg_temp.line('item-sync-online', 'p-sync-online', 'store-direct', 500)));
DO $$
DECLARE v_result jsonb;
BEGIN
  v_result := public.pos_sync_apply('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 100, 'dev-pos');
  PERFORM pg_temp.expect_true('P26 available offline sale synced once',
    (v_result->>'applied')::integer = 1
    AND pg_temp.stock('store-direct', 'p-sync-online') = 1500
    AND (SELECT count(*) = 1 FROM public.stock_movements
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND sale_item_id = 'item-sync-online' AND status = 'APPLIED'));
  PERFORM pg_temp.stage_sale('sale-sync-online', jsonb_build_array(
    pg_temp.line('item-sync-online', 'p-sync-online', 'store-direct', 500)));
  v_result := public.pos_sync_apply('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 100, 'dev-pos');
  PERFORM pg_temp.expect_true('P27 duplicate sync did not deduct twice',
    pg_temp.stock('store-direct', 'p-sync-online') = 1500
    AND (SELECT count(*) = 1 FROM public.stock_movements
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND sale_item_id = 'item-sync-online'));
END $$;

-- Missing master data is deferred, then applied when the dependency lands -------
DELETE FROM public.sync_mirror
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
SELECT pg_temp.stage_sale('sale-late-product', jsonb_build_array(
  pg_temp.line('item-late-product', 'p-late', 'store-direct', 250)));
DO $$
DECLARE v_result jsonb;
BEGIN
  v_result := public.pos_sync_apply('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 100, 'dev-pos');
  PERFORM pg_temp.expect_true('P28 missing product deferred, not rejected',
    (v_result->>'rejected')::integer = 0
    AND EXISTS (SELECT 1 FROM public.sync_mirror
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND entity_id = 'sale-late-product' AND apply_status = 'PENDING'));
  PERFORM pg_temp.seed_product('p-late', 'store-direct', 1000);
  v_result := public.pos_sync_apply('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 100, 'dev-pos');
  PERFORM pg_temp.expect_true('P29 dependency arrival applied sale once',
    (v_result->>'applied')::integer = 1
    AND pg_temp.stock('store-direct', 'p-late') = 750
    AND EXISTS (SELECT 1 FROM public.sales
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND id = 'sale-late-product'));
END $$;

-- Stale offline sale: preserve sale, reject negative stock, persist conflict -----
DELETE FROM public.sync_mirror
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
SELECT pg_temp.stage_sale('sale-offline-conflict', jsonb_build_array(
  pg_temp.line('item-offline-conflict', 'p-offline', 'store-direct', 600)));
DO $$
DECLARE v_result jsonb;
BEGIN
  -- Another device consumes 600 first, leaving only 400 in the cloud.
  v_result := pg_temp.create_sale('sale-cloud-first', jsonb_build_array(
    pg_temp.line('item-cloud-first', 'p-offline', 'store-direct', 600)));
  PERFORM pg_temp.expect_true('P30 online sale consumed stock first',
    v_result->>'inventory_status' = 'APPLIED'
    AND pg_temp.stock('store-direct', 'p-offline') = 400);
  v_result := public.pos_sync_apply('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 100, 'dev-pos');
  PERFORM pg_temp.expect_true('P31 stale offline sale reported deferred conflict',
    (v_result->>'applied')::integer = 0
    AND (v_result->>'rejected')::integer = 0
    AND (v_result->>'deferred')::integer = 1);
  PERFORM pg_temp.expect_true('P32 stale sale preserved without negative stock',
    EXISTS (SELECT 1 FROM public.sales
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND id = 'sale-offline-conflict')
    AND pg_temp.stock('store-direct', 'p-offline') = 400
    AND EXISTS (SELECT 1 FROM public.stock_movements
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND sale_item_id = 'item-offline-conflict' AND status = 'REJECTED'
        AND rejection_reason = 'INVENTORY_INSUFFICIENT_STOCK'));
  PERFORM pg_temp.expect_true('P33 conflict and outbox state persisted',
    EXISTS (SELECT 1 FROM public.inventory_sync_conflicts
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND sale_id = 'sale-offline-conflict' AND status = 'OPEN'
        AND available_milliunits = 400)
    AND EXISTS (SELECT 1 FROM public.sync_mirror
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND entity_id = 'sale-offline-conflict' AND apply_status = 'PENDING'
        AND apply_error LIKE 'INVENTORY_CONFLICT:%'));
  PERFORM pg_temp.expect_true('P34 owner can see persisted conflict',
    jsonb_array_length(public.pos_list_inventory_conflicts(
      'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'pos-owner', 'OPEN', 100)) = 1);
  PERFORM public.pos_resolve_inventory_conflict(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'pos-owner',
    'inventory-conflict:stock:item-offline-conflict:deduct',
    250, 'Physical stock counted and reconciled by owner.');
  PERFORM pg_temp.expect_true('P35 owner reconciliation applies physical stock count',
    pg_temp.stock('store-direct', 'p-offline') = 250
    AND EXISTS (SELECT 1 FROM public.inventory_sync_conflicts
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND sale_id = 'sale-offline-conflict' AND status = 'RESOLVED'
        AND counted_on_hand_milliunits = 250)
    AND EXISTS (SELECT 1 FROM public.inventory_stock_adjustments
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND conflict_id = 'inventory-conflict:stock:item-offline-conflict:deduct'
        AND previous_on_hand_milliunits = 400
        AND counted_on_hand_milliunits = 250
        AND adjustment_seq > 0)
    AND EXISTS (SELECT 1 FROM public.stock_movements
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND sale_item_id = 'item-offline-conflict' AND status = 'REJECTED')
    AND EXISTS (SELECT 1 FROM public.store_inventory
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND store_id = 'store-direct' AND product_id = 'p-offline'
        AND movement_sync_seq = (
          SELECT adjustment_seq FROM public.inventory_stock_adjustments
          WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
            AND conflict_id = 'inventory-conflict:stock:item-offline-conflict:deduct'))
    AND EXISTS (SELECT 1 FROM public.sync_mirror
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND entity_type = 'sale'
        AND entity_id = 'sale-offline-conflict'
        AND apply_status = 'APPLIED' AND apply_error IS NULL));

  v_result := public.pos_resolve_inventory_conflict(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'pos-owner',
    'inventory-conflict:stock:item-offline-conflict:deduct',
    999, 'Duplicate request must not overwrite original count.');
  PERFORM pg_temp.expect_true('P36 repeated reconciliation is idempotent',
    (v_result->>'duplicate')::boolean
    AND pg_temp.stock('store-direct', 'p-offline') = 250
    AND (SELECT count(*) = 1 FROM public.inventory_stock_adjustments
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND conflict_id = 'inventory-conflict:stock:item-offline-conflict:deduct')
    AND EXISTS (SELECT 1 FROM public.pos_audit_logs
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND user_id = 'pos-owner'
        AND action = 'INVENTORY_STOCK_RECONCILED'
        AND details LIKE '%physical count 250%'));
END $$;

-- Online sales cannot consume balances under an open offline conflict ----------
DELETE FROM public.sync_mirror
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
SELECT pg_temp.seed_product('p-block-open-conflict', 'store-direct', 500);
SELECT pg_temp.stage_sale('sale-block-open-conflict', jsonb_build_array(
  pg_temp.line('item-block-open-conflict', 'p-block-open-conflict',
    'store-direct', 600)));
DO $$
DECLARE v_result jsonb;
BEGIN
  -- This is an offline sync replay, so it is allowed to land as a durable
  -- rejected conflict instead of losing the completed sale.
  v_result := public.pos_sync_apply(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 100, 'dev-pos');
  PERFORM pg_temp.expect_true('P37 offline sale becomes an open conflict',
    (v_result->>'deferred')::integer = 1
    AND EXISTS (SELECT 1 FROM public.inventory_sync_conflicts
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND sale_id = 'sale-block-open-conflict' AND status = 'OPEN')
    AND pg_temp.stock('store-direct', 'p-block-open-conflict') = 500);

  PERFORM pg_temp.expect_error('P38 online sale paused while reconciliation is open',
    $q$SELECT pg_temp.create_sale('sale-blocked-online', jsonb_build_array(
      pg_temp.line('item-blocked-online', 'p-block-open-conflict',
        'store-direct', 100)))$q$,
    'INVENTORY_RECONCILIATION_REQUIRED');
  PERFORM pg_temp.expect_true('P39 blocked online sale leaves balance and sales untouched',
    pg_temp.stock('store-direct', 'p-block-open-conflict') = 500
    AND NOT EXISTS (SELECT 1 FROM public.sales
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND id = 'sale-blocked-online'));
END $$;

-- A void after a rejected deduction must not manufacture inventory --------------
DO $$
BEGIN
  PERFORM public.pos_void_sale('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
    'pos-owner', 'sale-offline-conflict', 'void conflicted sale');
  PERFORM pg_temp.expect_true('P40 rejected-deduction void created no stock',
    pg_temp.stock('store-direct', 'p-offline') = 250
    AND EXISTS (SELECT 1 FROM public.stock_movements
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND sale_item_id = 'item-offline-conflict' AND kind = 'VOID_RESTORATION'
        AND status = 'REJECTED' AND rejection_reason = 'VOID_DEDUCTION_NOT_APPLIED'));
END $$;

-- Duplicate responses retain the durable conflict identity for reconciliation. ---
DO $$
DECLARE v_result jsonb;
BEGIN
  v_result := pg_temp.create_sale('sale-offline-conflict', '[]'::jsonb, 'ignored-retry');
  PERFORM pg_temp.expect_true('P41 duplicate conflict response includes movement ids',
    (v_result->>'duplicate')::boolean
    AND v_result->>'inventory_status' = 'CONFLICT'
    AND v_result->'conflict_ids' ? 'stock:item-offline-conflict:deduct');
END $$;

-- Historical real-product rows without a store remain inventory-free on sync. ---
DELETE FROM public.sync_mirror
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
SELECT pg_temp.seed_product('p-history', 'store-direct', 1000);
SELECT pg_temp.stage_sale('sale-history', jsonb_build_array(
  pg_temp.line('item-history', 'p-history', 'store-direct', 250)
  || jsonb_build_object('stock_store_id', NULL)));
DO $$
DECLARE v_result jsonb;
BEGIN
  v_result := public.pos_sync_apply('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 100, 'dev-pos');
  PERFORM pg_temp.expect_true('P42 historical null-store sale synced without deduction',
    (v_result->>'applied')::integer = 1
    AND pg_temp.stock('store-direct', 'p-history') = 1000
    AND EXISTS (SELECT 1 FROM public.sales
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND id = 'sale-history')
    AND (SELECT stock_store_id IS NULL FROM public.sale_items
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND id = 'item-history')
    AND NOT EXISTS (SELECT 1 FROM public.stock_movements
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND sale_item_id = 'item-history'));
  v_result := public.pos_apply_stock_movement(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'sale-history', 'item-history',
    'SALE_DEDUCTION', 'pos-cashier');
  PERFORM pg_temp.expect_true('P43 historical movement replay is not applicable',
    v_result->>'status' = 'NOT_APPLICABLE'
    AND pg_temp.stock('store-direct', 'p-history') = 1000);
END $$;

SELECT pg_temp.expect_error('P44 new direct inventory sale still requires a store',
  $$SELECT pg_temp.create_sale('sale-missing-store', jsonb_build_array(
    pg_temp.line('item-missing-store', 'p-history', 'store-direct', 100)
    || jsonb_build_object('stock_store_id', NULL)))$$,
  'INVENTORY_STORE_REQUIRED');
SELECT pg_temp.expect_true('P45 rejected new sale left no rows or stock change',
  NOT EXISTS (SELECT 1 FROM public.sales WHERE customer_id =
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' AND id = 'sale-missing-store')
  AND pg_temp.stock('store-direct', 'p-history') = 1000
  AND NOT EXISTS (SELECT 1 FROM public.stock_movements
    WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
      AND sale_item_id = 'item-missing-store'));

-- Clearing a later store snapshot cannot redirect or suppress the reversal. ---
DO $$
BEGIN
  PERFORM pg_temp.create_sale('sale-null-selection', jsonb_build_array(
    pg_temp.line('item-null-selection', 'p-sync', 'store-direct', 100)));
  UPDATE public.sale_items SET stock_store_id = NULL
  WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
    AND id = 'item-null-selection';
  PERFORM public.pos_void_sale('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
    'pos-owner', 'sale-null-selection', 'clear snapshot after sale');
  PERFORM pg_temp.expect_true('P46 void uses deduction after store snapshot is cleared',
    pg_temp.stock('store-direct', 'p-sync') = 2000
    AND EXISTS (SELECT 1 FROM public.stock_movements
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND sale_item_id = 'item-null-selection' AND kind = 'VOID_RESTORATION'
        AND status = 'APPLIED' AND store_id = 'store-direct'
        AND quantity_milliunits = 100));
END $$;

-- Native SQLite store classification uses numeric 0/1 in older outbox rows. --
DELETE FROM public.sync_mirror
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
DO $$
DECLARE v_result jsonb;
BEGIN
  PERFORM pg_temp.stage_store('store-native-classification', '1'::jsonb,
    '2030-01-01T00:00:00Z');
  v_result := public.pos_sync_apply(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 100, 'dev-pos');
  PERFORM pg_temp.expect_true('P47 native numeric eligibility propagated',
    (v_result->>'applied')::integer = 1
    AND (SELECT pos_direct_deduction FROM public.stores
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND id = 'store-native-classification'));

  PERFORM pg_temp.stage_store('store-native-classification', '0'::jsonb,
    '2030-01-02T00:00:00Z');
  v_result := public.pos_sync_apply(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 100, 'dev-pos');
  PERFORM pg_temp.expect_true('P48 native numeric ineligibility propagated',
    NOT (SELECT pos_direct_deduction FROM public.stores
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND id = 'store-native-classification'));

  PERFORM pg_temp.stage_store('store-native-classification', '2'::jsonb,
    '2030-01-03T00:00:00Z');
  v_result := public.pos_sync_apply(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 100, 'dev-pos');
  PERFORM pg_temp.expect_true('P49 invalid numeric eligibility failed closed',
    NOT (SELECT pos_direct_deduction FROM public.stores
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND id = 'store-native-classification'));

  PERFORM pg_temp.stage_store('store-native-classification', '"true"'::jsonb,
    '2030-01-04T00:00:00Z');
  v_result := public.pos_sync_apply(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 100, 'dev-pos');
  PERFORM pg_temp.expect_true('P50 string eligibility failed closed',
    NOT (SELECT pos_direct_deduction FROM public.stores
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND id = 'store-native-classification'));
END $$;

-- A store classification and its first sale can share one sync batch. ----------
DELETE FROM public.sync_mirror
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
SELECT pg_temp.seed_store('store-same-batch', false);
SELECT pg_temp.seed_product('p-same-batch', 'store-same-batch', 1000);
DO $$
DECLARE v_result jsonb;
BEGIN
  PERFORM pg_temp.stage_store('store-same-batch', 'true'::jsonb,
    '2031-01-01T00:00:00Z');
  PERFORM pg_temp.stage_sale('sale-same-batch', jsonb_build_array(
    pg_temp.line('item-same-batch', 'p-same-batch', 'store-same-batch', 250)));
  v_result := public.pos_sync_apply(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 100, 'dev-pos');
  -- The sale of a till lands whatever the store allows by now: its goods are
  -- gone. It used to wait one pass for the store.
  PERFORM pg_temp.expect_true('P51 same-batch classification and first sale land',
    (v_result->>'applied')::integer = 2
    AND (v_result->>'rejected')::integer = 0
    AND (v_result->>'deferred')::integer = 0
    AND pg_temp.stock('store-same-batch', 'p-same-batch') = 750);

  v_result := public.pos_sync_apply(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 100, 'dev-pos');
  PERFORM pg_temp.expect_true('P52 same-batch sale applies once',
    (v_result->>'applied')::integer = 0
    AND pg_temp.stock('store-same-batch', 'p-same-batch') = 750
    AND (SELECT count(*) = 1 FROM public.stock_movements
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND sale_item_id = 'item-same-batch' AND kind = 'SALE_DEDUCTION'
        AND status = 'APPLIED'));
END $$;

-- Store POS deduction classification is OWNER-only even on offline sync. --
DELETE FROM public.sync_mirror
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
DO $$
DECLARE v_result jsonb;
BEGIN
  PERFORM pg_temp.stage_store_as_inventory_staff(
    'store-staff-classification', 'true'::jsonb, '2032-01-02T00:00:00Z');
  v_result := public.pos_sync_apply(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 100, 'dev-pos');

  PERFORM pg_temp.expect_true('P53 inventory staff cannot enable direct POS deduction',
    (v_result->>'applied')::integer = 0
    AND (v_result->>'rejected')::integer = 1
    AND NOT (SELECT pos_direct_deduction FROM public.stores
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND id = 'store-staff-classification')
    AND EXISTS (SELECT 1 FROM public.sync_mirror
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND entity_type = 'store'
        AND entity_id = 'store-staff-classification'
        AND apply_status = 'REJECTED'
        AND apply_error LIKE 'OWNER_AUTH_REQUIRED:%'));

  PERFORM pg_temp.stage_store(
    'store-staff-classification', 'true'::jsonb, '2032-01-03T00:00:00Z');
  v_result := public.pos_sync_apply(
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 100, 'dev-pos');
  PERFORM pg_temp.expect_true('P54 owner can enable direct POS deduction through sync',
    (v_result->>'applied')::integer = 1
    AND (SELECT pos_direct_deduction FROM public.stores
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND id = 'store-staff-classification')
    AND EXISTS (SELECT 1 FROM public.pos_audit_logs
      WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        AND user_id = 'pos-owner'
        AND action = 'STORE_POS_DEDUCTION_UPDATED'
        AND details LIKE '%store-staff-classification%'));
END $$;

-- Two offline sales, each short of the goods the other one already took ---------
DELETE FROM public.sync_mirror
WHERE customer_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
SELECT pg_temp.seed_product('p-cross-a', 'store-direct', 1000);
SELECT pg_temp.seed_product('p-cross-b', 'store-direct', 1000);
SELECT pg_temp.stage_sale('sale-cross-1', jsonb_build_array(
  pg_temp.line('item-cross-1a', 'p-cross-a', 'store-direct', 500),
  pg_temp.line('item-cross-1b', 'p-cross-b', 'store-direct', 5000)));
SELECT pg_temp.stage_sale('sale-cross-2', jsonb_build_array(
  pg_temp.line('item-cross-2a', 'p-cross-a', 'store-direct', 5000),
  pg_temp.line('item-cross-2b', 'p-cross-b', 'store-direct', 500)));
DO $$
DECLARE
  shop constant uuid := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
  line text;
BEGIN
  PERFORM public.pos_sync_apply(shop, 100, 'dev-pos');
  -- Another device asked in between; its answer is not this sale's.
  UPDATE public.sync_mirror SET apply_error = 'ACTOR_AUTH_REQUIRED: x'
  WHERE customer_id = shop AND entity_id = 'sale-cross-2';
  FOREACH line IN ARRAY ARRAY['item-cross-1b', 'item-cross-2a'] LOOP
    PERFORM public.pos_resolve_inventory_conflict(shop, 'pos-owner',
      'inventory-conflict:stock:' || line || ':deduct', 100, 'counted');
  END LOOP;
  PERFORM pg_temp.expect_true('two sales do not block each other''s count',
    NOT EXISTS (SELECT 1 FROM public.sync_mirror
      WHERE customer_id = shop AND apply_status = 'PENDING')
    AND pg_temp.stock('store-direct', 'p-cross-a') = 100
    AND pg_temp.stock('store-direct', 'p-cross-b') = 100);
END $$;

SELECT 'pos_inventory_integrity_test: ALL PASSED' AS result;
