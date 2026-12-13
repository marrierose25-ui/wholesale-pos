-- Multi-unit (Carton/Piece) cloud validation proof on the cold-replayed
-- schema. Covers pos_product_unit_factors for 0-3 level pack chains and
-- pos_create_sale's billed-unit factor validation: legitimate factors for
-- every configured unit are accepted and deduct the right stock quantity;
-- invented factors are rejected; NULL/legacy factors still mean 1000.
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

-- ---------------------------------------------------------------------------
-- Fixture: one tenant, one till, one direct-deduction store, four products
-- covering 0/1/2/3 pack levels plus stock for the sale tests.
-- ---------------------------------------------------------------------------
DELETE FROM public.sync_mirror
WHERE customer_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';
DELETE FROM public.stock_movements
WHERE customer_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';
DELETE FROM public.sale_items
WHERE customer_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';
DELETE FROM public.sales
WHERE customer_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';
DELETE FROM public.store_inventory
WHERE customer_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';
DELETE FROM public.stores
WHERE customer_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';
DELETE FROM public.pos_products
WHERE customer_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';
DELETE FROM public.shifts
WHERE customer_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';
DELETE FROM public.pos_users
WHERE customer_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';
DELETE FROM public.customers
WHERE id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';

INSERT INTO public.customers (id, name)
VALUES ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'Multi-Unit Factors Test');
INSERT INTO public.pos_users
  (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
VALUES ('mu-cashier', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'mu-cashier',
        'CASHIER', 's', 'h', true, '["pos"]'::jsonb);
INSERT INTO public.shifts
  (id, customer_id, cashier_id, opening_cash_minor_units, status, opened_at,
   device_id)
VALUES ('mu-shift', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'mu-cashier',
        0, 'OPEN', now(), 'mu-device');
INSERT INTO public.stores
  (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
VALUES ('mu-store', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'Main', true,
        now(), now());

-- p-plain: no pack units (single-unit product).
-- p-carton: Carton = 6 Pieces           -> factors {1000, 6000}
-- p-case:   Case = 2 Packs, Pack = 6 Pc -> factors {1000, 6000, 12000}
-- p-pallet: Pallet = 2 Boxes, Box = 3 Packs, Pack = 10 Pieces
--           -> factors {1000, 10000, 30000, 60000}
INSERT INTO public.pos_products
  (id, customer_id, name, code, unit, pack_units_json,
   selling_price_minor_units, bought_price_minor_units, is_active, created_at)
VALUES
  ('p-plain',  'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'Plain',  'PLN', 'Piece', NULL,
   500, 300, 1, now()),
  ('p-carton', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'Carton', 'CTN', 'Carton',
   '[{"unit":"Piece","factor_milliunits":6000}]',
   12000, 9000, 1, now()),
  ('p-case',   'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'Case',   'CSE', 'Case',
   '[{"unit":"Pack","factor_milliunits":2000},{"unit":"Piece","factor_milliunits":6000}]',
   24000, 18000, 1, now()),
  ('p-pallet', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'Pallet', 'PLT', 'Pallet',
   '[{"unit":"Box","factor_milliunits":2000},{"unit":"Pack","factor_milliunits":3000},{"unit":"Piece","factor_milliunits":10000}]',
   50000, 40000, 1, now());

INSERT INTO public.store_inventory
  (id, customer_id, store_id, product_id, on_hand_milliunits,
   reorder_milliunits, created_at, updated_at)
VALUES
  ('si-plain',  'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'mu-store', 'p-plain',  100000, 0, now(), now()),
  ('si-carton', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'mu-store', 'p-carton', 120000, 0, now(), now()),
  ('si-case',   'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'mu-store', 'p-case',   240000, 0, now(), now()),
  ('si-pallet', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'mu-store', 'p-pallet', 600000, 0, now(), now());

CREATE OR REPLACE FUNCTION pg_temp.factors(p_product text)
RETURNS bigint[] LANGUAGE sql AS $$
  SELECT public.pos_product_unit_factors(
    'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'::uuid, p_product)
$$;

CREATE OR REPLACE FUNCTION pg_temp.stock(p_product text)
RETURNS bigint LANGUAGE sql AS $$
  SELECT on_hand_milliunits FROM public.store_inventory
  WHERE customer_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
    AND store_id = 'mu-store' AND product_id = p_product
    AND deleted_at IS NULL
$$;

-- A sale line billed in unit factor [p_factor]; line total follows the
-- server's own rounding so the wrapper's tamper check passes.
CREATE OR REPLACE FUNCTION pg_temp.billed_line(
  p_id text, p_product text, p_factor bigint, p_bq bigint, p_price bigint
) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'id', p_id, 'product_id', p_product, 'stock_store_id', 'mu-store',
    'product_name_snapshot', p_product, 'quantity_text', p_bq::text,
    'billing_quantity_milliunits', p_bq,
    'unit_factor_milliunits', p_factor,
    'unit_price_snapshot_minor_units', p_price,
    'line_discount_minor_units', 0,
    'line_total_minor_units', (p_price * p_bq + 500) / 1000)
$$;

CREATE OR REPLACE FUNCTION pg_temp.create_sale(
  p_sale_id text, p_items jsonb
) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  RETURN public.pos_create_sale(
    'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'::uuid, 'mu-cashier', 'mu-device',
    'mu-shift', 'R-' || p_sale_id, p_items, 'CASH', 0::bigint,
    (SELECT COALESCE(sum((item->>'line_total_minor_units')::bigint), 0)
       FROM jsonb_array_elements(p_items) item)::bigint,
    NULL::text, p_sale_id);
END $$;

-- ---------------------------------------------------------------------------
-- A-D: factor sets per chain depth
-- ---------------------------------------------------------------------------
SELECT pg_temp.expect_true('A: no pack units -> {1000}',
  pg_temp.factors('p-plain') = ARRAY[1000]::bigint[],
  pg_temp.factors('p-plain')::text);

SELECT pg_temp.expect_true('B: one pack level -> {1000,6000}',
  pg_temp.factors('p-carton') = ARRAY[1000,6000]::bigint[],
  pg_temp.factors('p-carton')::text);

SELECT pg_temp.expect_true('C: two pack levels -> {1000,6000,12000}',
  pg_temp.factors('p-case') = ARRAY[1000,6000,12000]::bigint[],
  pg_temp.factors('p-case')::text);

SELECT pg_temp.expect_true('D: three pack levels -> {1000,10000,30000,60000}',
  pg_temp.factors('p-pallet') = ARRAY[1000,10000,30000,60000]::bigint[],
  pg_temp.factors('p-pallet')::text);

-- ---------------------------------------------------------------------------
-- F: pos_create_sale accepts every legitimate factor and deducts the
--    converted stock quantity.
-- ---------------------------------------------------------------------------
DO $$
DECLARE v_before bigint; v_result jsonb;
BEGIN
  -- Piece line: 3 pieces @ 200.00 -> factor 1000, stock -3000.
  v_before := pg_temp.stock('p-carton');
  v_result := pg_temp.create_sale('mu-s1', jsonb_build_array(
    pg_temp.billed_line('li-1', 'p-carton', 1000, 3000, 20000)));
  PERFORM pg_temp.expect_true('F1 piece sale accepted',
    (v_result->>'duplicate')::boolean IS NOT TRUE);
  PERFORM pg_temp.expect_true('F2 piece sale deducted 3000 stock-milliunits',
    pg_temp.stock('p-carton') = v_before - 3000,
    'before=' || v_before || ' after=' || pg_temp.stock('p-carton'));
  PERFORM pg_temp.expect_true('F3 factor snapshot persisted',
    (SELECT unit_factor_milliunits FROM public.sale_items
      WHERE customer_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
        AND id = 'li-1') = 1000);

  -- Carton line: 2 cartons @ 1200.00 -> factor 6000, stock -12000.
  v_before := pg_temp.stock('p-carton');
  v_result := pg_temp.create_sale('mu-s2', jsonb_build_array(
    pg_temp.billed_line('li-2', 'p-carton', 6000, 2000, 120000)));
  PERFORM pg_temp.expect_true('F4 carton sale accepted',
    (v_result->>'duplicate')::boolean IS NOT TRUE);
  PERFORM pg_temp.expect_true('F5 carton sale deducted 12000 stock-milliunits',
    pg_temp.stock('p-carton') = v_before - 12000,
    'before=' || v_before || ' after=' || pg_temp.stock('p-carton'));
  PERFORM pg_temp.expect_true('F6 carton factor snapshot persisted',
    (SELECT unit_factor_milliunits FROM public.sale_items
      WHERE customer_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
        AND id = 'li-2') = 6000);

  -- Deepest chain: 1 Pack (factor 10000) on the pallet product.
  v_before := pg_temp.stock('p-pallet');
  v_result := pg_temp.create_sale('mu-s3', jsonb_build_array(
    pg_temp.billed_line('li-3', 'p-pallet', 10000, 1000, 5000)));
  PERFORM pg_temp.expect_true('F7 pack-level sale accepted on 3-level chain',
    (v_result->>'duplicate')::boolean IS NOT TRUE);
  PERFORM pg_temp.expect_true('F8 pack sale deducted 10000 stock-milliunits',
    pg_temp.stock('p-pallet') = v_before - 10000,
    'before=' || v_before || ' after=' || pg_temp.stock('p-pallet'));

  -- Single-unit product: explicit 1000 and omitted factor both fine.
  v_before := pg_temp.stock('p-plain');
  v_result := pg_temp.create_sale('mu-s4', jsonb_build_array(
    pg_temp.billed_line('li-4', 'p-plain', 1000, 5000, 500)));
  PERFORM pg_temp.expect_true('F9 single-unit explicit 1000 accepted',
    pg_temp.stock('p-plain') = v_before - 5000);
END $$;

-- ---------------------------------------------------------------------------
-- E: invented factors are rejected; legacy NULL factor still defaults 1000.
-- ---------------------------------------------------------------------------
DO $$
DECLARE v_before bigint; v_result jsonb; v_line jsonb;
BEGIN
  v_before := pg_temp.stock('p-carton');

  -- 4000 is not a configured factor for Carton/Piece (valid: 1000, 6000).
  BEGIN
    PERFORM pg_temp.create_sale('mu-bad-1', jsonb_build_array(
      pg_temp.billed_line('li-bad-1', 'p-carton', 4000, 1000, 120000)));
    RAISE EXCEPTION 'FAIL E1: invented factor 4000 was accepted';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%unit factor does not match%' THEN
      RAISE NOTICE 'PASS E1 invented factor rejected (%)', SQLERRM;
    ELSE
      RAISE;
    END IF;
  END;
  PERFORM pg_temp.expect_true('E2 rejected sale moved no stock',
    pg_temp.stock('p-carton') = v_before);
  PERFORM pg_temp.expect_true('E3 rejected sale wrote no rows',
    NOT EXISTS (SELECT 1 FROM public.sales
      WHERE customer_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
        AND id = 'mu-bad-1'));

  -- A factor that belongs to a DIFFERENT product is still invalid here:
  -- 12000 is the case product's biggest factor, not carton+piece's.
  BEGIN
    PERFORM pg_temp.create_sale('mu-bad-2', jsonb_build_array(
      pg_temp.billed_line('li-bad-2', 'p-carton', 12000, 1000, 120000)));
    RAISE EXCEPTION 'FAIL E4: cross-product factor 12000 was accepted';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%unit factor does not match%' THEN
      RAISE NOTICE 'PASS E4 cross-product factor rejected (%)', SQLERRM;
    ELSE
      RAISE;
    END IF;
  END;

  -- Legacy line without unit_factor_milliunits -> treated as 1000.
  v_line := pg_temp.billed_line('li-legacy', 'p-carton', 1000, 1000, 20000);
  v_line := v_line - 'unit_factor_milliunits';
  v_result := pg_temp.create_sale('mu-legacy', jsonb_build_array(v_line));
  PERFORM pg_temp.expect_true('E5 NULL factor defaults to smallest unit',
    (SELECT unit_factor_milliunits FROM public.sale_items
      WHERE customer_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
        AND id = 'li-legacy') = 1000);
END $$;

-- ---------------------------------------------------------------------------
-- G: pos_apply_direct_purchase validates billed-unit factors the same way.
--    Called directly (service-role path); the sync wrapper reaches it
--    identically through pos_sync_apply.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION pg_temp.dp_payload(
  p_id text, p_factor bigint
) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'direct_purchase', jsonb_build_object(
      'id', p_id, 'store_id', 'mu-store', 'payment_method', 'CASH',
      'notes', 'mu purchase', 'status', 'POSTED',
      'purchased_by', 'mu-cashier',
      'purchased_at', '2026-12-09T00:00:00Z',
      'created_at', '2026-12-09T00:00:00Z'),
    'direct_purchase_lines', jsonb_build_array(jsonb_build_object(
      'id', 'mu-dl-' || p_id, 'purchase_id', p_id, 'line_no', 1,
      'product_id', 'p-carton', 'product_name', 'Carton', 'unit', 'Carton',
      'quantity_milliunits', 2000, 'unit_cost_minor_units', 11000,
      'unit_factor_milliunits', p_factor)),
    'stock_operation', jsonb_build_object(
      'id', 'dp-' || p_id, 'kind', 'PURCHASE_RECEIPT', 'status', 'POSTED',
      'store_id', 'mu-store', 'to_store_id', null,
      'notes', 'direct purchase ' || p_id, 'created_by', 'mu-cashier',
      'created_at', '2026-12-09T00:00:00Z',
      'posted_at', '2026-12-09T00:00:00Z'),
    'stock_movements', jsonb_build_array(jsonb_build_object(
      'id', 'dp-' || p_id || ':mv:0', 'operation_id', 'dp-' || p_id,
      'kind', 'PURCHASE_RECEIPT', 'store_id', 'mu-store',
      'product_id', 'p-carton', 'quantity_milliunits', 12000,
      'occurred_at', '2026-12-09T00:00:00Z',
      'created_at', '2026-12-09T00:00:00Z')))
$$;

DO $$
DECLARE v_before bigint; v_after bigint;
BEGIN
  v_before := pg_temp.stock('p-carton');

  -- Legitimate carton factor (6000) applies: line snapshot + stock +12000.
  PERFORM public.pos_apply_direct_purchase(
    'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'mu-dp-ok',
    pg_temp.dp_payload('mu-dp-ok', 6000), 'mu-cashier');
  PERFORM pg_temp.expect_true('G1 carton-factor purchase applied',
    (SELECT unit_factor_milliunits FROM public.direct_purchase_lines
      WHERE customer_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
        AND purchase_id = 'mu-dp-ok') = 6000);
  PERFORM pg_temp.expect_true('G2 purchase posted 12000 stock-milliunits',
    pg_temp.stock('p-carton') = v_before + 12000,
    'before=' || v_before || ' after=' || pg_temp.stock('p-carton'));

  -- Idempotent replay: same id + same payload is a no-op, not a duplicate.
  PERFORM public.pos_apply_direct_purchase(
    'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'mu-dp-ok',
    pg_temp.dp_payload('mu-dp-ok', 6000), 'mu-cashier');
  PERFORM pg_temp.expect_true('G3 replay did not duplicate stock',
    pg_temp.stock('p-carton') = v_before + 12000
    AND (SELECT count(*) FROM public.direct_purchase_lines
         WHERE customer_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
           AND purchase_id = 'mu-dp-ok') = 1
    AND (SELECT count(*) FROM public.stock_movements
         WHERE customer_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
           AND operation_id = 'dp-mu-dp-ok') = 1);

  -- Invented factor rejected before any write.
  BEGIN
    PERFORM public.pos_apply_direct_purchase(
      'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'mu-dp-bad',
      pg_temp.dp_payload('mu-dp-bad', 4000), 'mu-cashier');
    RAISE EXCEPTION 'FAIL G4: invented purchase factor was accepted';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%not configured for%' THEN
      RAISE NOTICE 'PASS G4 invented purchase factor rejected (%)', SQLERRM;
    ELSE
      RAISE;
    END IF;
  END;
  PERFORM pg_temp.expect_true('G5 rejected purchase wrote nothing',
    NOT EXISTS (SELECT 1 FROM public.direct_purchases
      WHERE customer_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
        AND id = 'mu-dp-bad')
    AND pg_temp.stock('p-carton') = v_before + 12000);

  -- Legacy NULL factor still applies (pre-multi-unit biggest-unit rows).
  v_after := pg_temp.stock('p-carton');
  PERFORM public.pos_apply_direct_purchase(
    'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'mu-dp-legacy',
    pg_temp.dp_payload('mu-dp-legacy', NULL), 'mu-cashier');
  PERFORM pg_temp.expect_true('G6 NULL factor purchase still applies',
    (SELECT unit_factor_milliunits FROM public.direct_purchase_lines
      WHERE customer_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
        AND purchase_id = 'mu-dp-legacy') IS NULL
    AND pg_temp.stock('p-carton') = v_after + 12000);
END $$;

SELECT 'multi_unit_factors_test: ALL PASSED' AS result;
