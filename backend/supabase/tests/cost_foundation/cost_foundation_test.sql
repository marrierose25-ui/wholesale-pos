-- cost_foundation (20270113000000) proof on the cold-replayed schema.
--
--   1. pos_cost_new_average matches every pos_core CostMath.newAverage
--      vector, including Umer's 8@100 + 10@120 -> 111.11 example.
--   2. pos_last_purchase_cost_mm returns the newest purchase cost per
--      smallest unit with the same vectors as the Dart
--      lastUnitCostPerSmallestUnitMm tests: direct vs receipt ordering,
--      the direct-purchase exact-tie win, NULL-factor biggest-unit
--      resolution, no-history NULL and tenant isolation.
--   3. avg_cost_mm maintenance end to end: the insert seed trigger, a
--      PURCHASE_RECEIPT through pos_apply_stock_operation (average +
--      movement stamp), an ADJUSTMENT_OUT that stamps but never moves the
--      average, a SALE_RETURN that folds its cost back in, and the
--      pack_units_json rescale trigger plus pos_update_product_unit_chain.

DO $$
DECLARE
  v_cust  uuid := '88888888-8888-4888-8888-888888888881';
  v_cust2 uuid := '88888888-8888-4888-8888-888888888882';
  v_avg   numeric;
  v_cost  bigint;
BEGIN
  -- =====================================================================
  -- 1. pos_cost_new_average — Dart CostMath.newAverage vectors
  -- =====================================================================
  -- Umer's example: 8 @100 + 10 @120 -> 111.11 per unit.
  v_avg := public.pos_cost_new_average(8000, 10000000, 10000, 12000000);
  ASSERT v_avg = 11111111, format('umer example: got %s', v_avg);

  -- First stock sets the average; non-positive on-hand or NULL average
  -- behaves the same.
  ASSERT public.pos_cost_new_average(0, NULL, 5000, 7000000) = 7000000,
    'empty stock takes inbound cost';
  ASSERT public.pos_cost_new_average(-100, 5000000, 5000, 7000000) = 7000000,
    'negative on-hand takes inbound cost';
  ASSERT public.pos_cost_new_average(8000, NULL, 2000, 9000000) = 9000000,
    'null average takes inbound cost';

  -- Later purchases move the average by value: 100@10 then 100@20 -> 15.
  v_avg := public.pos_cost_new_average(0, NULL, 100000, 10000000);
  v_avg := public.pos_cost_new_average(100000, v_avg, 100000, 20000000);
  ASSERT v_avg = 15000000, format('two purchases: got %s', v_avg);
  -- Small top-up: (100000*15e6 + 1000*50e6)/101000 = 15346534.65 -> 15346535.
  v_avg := public.pos_cost_new_average(100000, v_avg, 1000, 50000000);
  ASSERT v_avg = 15346535, format('top-up: got %s', v_avg);

  -- Half-up rounding: (1000*1 + 1000*2)/2000 = 1.5 -> 2.
  ASSERT public.pos_cost_new_average(1000, 1, 1000, 2) = 2,
    'half-up rounding';

  -- Degenerate inbound leaves the average alone.
  ASSERT public.pos_cost_new_average(1000, 500, NULL, 700) = 500,
    'null inbound qty keeps average';
  ASSERT public.pos_cost_new_average(1000, 500, 1000, NULL) = 500,
    'null inbound cost keeps average';

  -- =====================================================================
  -- Fixture: tenants, users, store, products, purchase history
  -- =====================================================================
  INSERT INTO public.customers (id, name) VALUES
    (v_cust,  'CF Shop'),
    (v_cust2, 'CF Other');
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
  VALUES
    ('cf-owner', v_cust, 'cf-owner', 'OWNER', 's', 'h', true, '[]'::jsonb),
    ('cf-owner2', v_cust2, 'cf-owner2', 'OWNER', 's', 'h', true,
     '[]'::jsonb);
  INSERT INTO public.stores
    (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
  VALUES
    ('cf-store', v_cust, 'CF Store', false, now(), now()),
    ('cf-store2', v_cust2, 'CF Store 2', false, now(), now());

  -- Purchase-history products: cf-lpc* carry pack Carton(24 Pieces) so the
  -- biggest-unit factor is 24000 milliunits.
  INSERT INTO public.pos_products
    (id, customer_id, name, code, unit, pack_units_json,
     selling_price_minor_units, bought_price_minor_units, is_active,
     created_at, updated_at)
  VALUES
    ('cf-lpc1', v_cust, 'LPC One', 'L1', 'Carton',
     '[{"unit":"Piece","factor_milliunits":24000}]',
     300000, 0, 1, now(), now()),
    ('cf-lpc2', v_cust, 'LPC Two', 'L2', 'Carton',
     '[{"unit":"Piece","factor_milliunits":24000}]',
     300000, 0, 1, now(), now()),
    ('cf-lpc3', v_cust, 'LPC Three', 'L3', 'Carton',
     '[{"unit":"Piece","factor_milliunits":24000}]',
     300000, 0, 1, now(), now()),
    ('cf-lpct', v_cust, 'LPC Tie', 'LT', 'Carton',
     '[{"unit":"Piece","factor_milliunits":24000}]',
     300000, 0, 1, now(), now()),
    ('cf-lpc4', v_cust, 'LPC None', 'L4', 'Carton',
     '[{"unit":"Piece","factor_milliunits":24000}]',
     300000, 0, 1, now(), now()),
    -- F2: no purchase history but a bought price -> fallback cost_mm.
    -- 480000 minor per Carton(24) -> 480000 * 1e6 / 24000 = 20,000,000.
    ('cf-lpc5', v_cust, 'LPC Bought', 'L5', 'Carton',
     '[{"unit":"Piece","factor_milliunits":24000}]',
     300000, 480000, 1, now(), now()),
    ('cf-lpcx', v_cust2, 'LPC Other', 'LX', 'Carton',
     '[{"unit":"Piece","factor_milliunits":24000}]',
     300000, 0, 1, now(), now()),
    -- Bought-price seed + stock-operation + rescale products.
    ('cf-seed', v_cust, 'Seed Prod', 'S1', 'Carton',
     '[{"unit":"Piece","factor_milliunits":24000}]',
     300000, 600000, 1, now(), now()),
    ('cf-buy', v_cust, 'Buy Prod', 'B1', 'Pc', NULL,
     10000, 0, 1, now(), now()),
    ('cf-chain', v_cust, 'Chain Prod', 'C1', 'Carton',
     '[{"unit":"Piece","factor_milliunits":24000}]',
     300000, 0, 1, now(), now()),
    -- F3: direct-purchase average proof.
    ('cf-dp', v_cust, 'DP Prod', 'D1', 'Pc', NULL,
     10000, 0, 1, now(), now());

  -- =====================================================================
  -- 2. pos_last_purchase_cost_mm — Dart lastUnitCostPerSmallestUnitMm
  --    vectors: 240000/Carton(24) -> 10,000,000; 130000/Carton ->
  --    5,416,667; NULL factor 4800/Carton -> 200,000; no history NULL.
  -- =====================================================================
  INSERT INTO public.direct_purchases
    (customer_id, id, store_id, payment_method, purchased_by,
     purchased_at, created_at)
  VALUES
    (v_cust, 'cf-dp-old', 'cf-store', 'CASH', 'cf-owner',
     '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z'),
    (v_cust, 'cf-dp-new', 'cf-store', 'CASH', 'cf-owner',
     '2026-03-01T00:00:00Z', '2026-03-01T00:00:00Z'),
    (v_cust, 'cf-dp-legacy', 'cf-store', 'CASH', 'cf-owner',
     '2026-02-01T00:00:00Z', '2026-02-01T00:00:00Z'),
    (v_cust, 'cf-dp-tie', 'cf-store', 'CASH', 'cf-owner',
     '2026-03-01T00:00:00Z', '2026-03-01T00:00:00Z'),
    (v_cust2, 'cf-dp-x', 'cf-store2', 'CASH', 'cf-owner2',
     '2026-12-01T00:00:00Z', '2026-12-01T00:00:00Z');

  INSERT INTO public.direct_purchase_lines
    (customer_id, id, purchase_id, line_no, product_id, product_name, unit,
     quantity_milliunits, unit_cost_minor_units, unit_factor_milliunits)
  VALUES
    (v_cust, 'cf-dl-1', 'cf-dp-old', 1, 'cf-lpc1', 'LPC One', 'Carton',
     24000, 240000, 24000),
    (v_cust, 'cf-dl-2', 'cf-dp-new', 1, 'cf-lpc2', 'LPC Two', 'Carton',
     24000, 240000, 24000),
    (v_cust, 'cf-dl-3', 'cf-dp-legacy', 1, 'cf-lpc3', 'LPC Three', 'Carton',
     1000, 4800, NULL),
    (v_cust, 'cf-dl-4', 'cf-dp-tie', 1, 'cf-lpct', 'LPC Tie', 'Carton',
     24000, 240000, 24000),
    (v_cust2, 'cf-dl-x', 'cf-dp-x', 1, 'cf-lpcx', 'LPC Other', 'Carton',
     24000, 1, 24000);

  INSERT INTO public.suppliers
    (id, customer_id, name, created_by, created_at, updated_at)
  VALUES ('cf-sup', v_cust, 'CF Supplier', 'cf-owner', now(), now());
  INSERT INTO public.purchase_orders
    (customer_id, id, supplier_id, store_id, status, created_by,
     created_at, updated_at)
  VALUES
    (v_cust, 'cf-po-1', 'cf-sup', 'cf-store', 'ORDERED', 'cf-owner',
     now(), now()),
    (v_cust, 'cf-po-2', 'cf-sup', 'cf-store', 'ORDERED', 'cf-owner',
     now(), now()),
    (v_cust, 'cf-po-3', 'cf-sup', 'cf-store', 'ORDERED', 'cf-owner',
     now(), now());
  INSERT INTO public.purchase_order_lines
    (customer_id, id, order_id, product_id, line_no, ordered_milliunits,
     unit_cost_minor_units)
  VALUES
    (v_cust, 'cf-pol-1', 'cf-po-1', 'cf-lpc1', 1, 24000, 130000),
    (v_cust, 'cf-pol-2', 'cf-po-2', 'cf-lpc2', 1, 24000, 130000),
    (v_cust, 'cf-pol-3', 'cf-po-3', 'cf-lpct', 1, 24000, 130000);

  -- Newer receipt beats the older direct purchase on cf-lpc1.
  INSERT INTO public.purchase_receipts
    (customer_id, id, order_id, store_id, received_by, received_at,
     created_at)
  VALUES
    (v_cust, 'cf-rc-new', 'cf-po-1', 'cf-store', 'cf-owner',
     '2026-06-01T00:00:00Z', '2026-06-01T00:00:00Z'),
    (v_cust, 'cf-rc-old', 'cf-po-2', 'cf-store', 'cf-owner',
     '2020-01-01T00:00:00Z', '2020-01-01T00:00:00Z'),
    (v_cust, 'cf-rc-tie', 'cf-po-3', 'cf-store', 'cf-owner',
     '2026-03-01T00:00:00Z', '2026-03-01T00:00:00Z');
  INSERT INTO public.purchase_receipt_lines
    (customer_id, id, receipt_id, order_line_id, product_id,
     quantity_milliunits, unit_cost_minor_units)
  VALUES
    (v_cust, 'cf-rl-1', 'cf-rc-new', 'cf-pol-1', 'cf-lpc1', 24000, 130000),
    (v_cust, 'cf-rl-2', 'cf-rc-old', 'cf-pol-2', 'cf-lpc2', 24000, 130000),
    (v_cust, 'cf-rl-3', 'cf-rc-tie', 'cf-pol-3', 'cf-lpct', 24000, 130000);

  -- cf-lpc1: receipt (2026-06) is newer than the direct purchase (2026-01).
  -- 130000 * 1e6 / 24000 = 5,416,666.67 -> 5416667.
  v_cost := public.pos_last_purchase_cost_mm(v_cust, 'cf-lpc1');
  ASSERT v_cost = 5416667, format('receipt newer: got %s', v_cost);

  -- cf-lpc2: direct purchase (2026-03) beats the 2020 receipt.
  -- 240000 * 1e6 / 24000 = 10,000,000.
  v_cost := public.pos_last_purchase_cost_mm(v_cust, 'cf-lpc2');
  ASSERT v_cost = 10000000, format('direct newer: got %s', v_cost);

  -- cf-lpc3: legacy NULL factor resolves to the biggest unit.
  -- 4800 * 1e6 / 24000 = 200,000.
  v_cost := public.pos_last_purchase_cost_mm(v_cust, 'cf-lpc3');
  ASSERT v_cost = 200000, format('null factor: got %s', v_cost);

  -- cf-lpct: exact (occurred, created) tie -> the direct purchase wins.
  -- 240000 * 1e6 / 24000 = 10,000,000 (the receipt's 130000 would give
  -- 5,416,667).
  v_cost := public.pos_last_purchase_cost_mm(v_cust, 'cf-lpct');
  ASSERT v_cost = 10000000, format('tie direct wins: got %s', v_cost);

  -- cf-lpc4: no purchase history and bought price 0 -> NULL.
  ASSERT public.pos_last_purchase_cost_mm(v_cust, 'cf-lpc4') IS NULL,
    'no history returns null';

  -- cf-lpc5 (F2): no purchase history -> bought price fallback.
  -- 480000 * 1e6 / 24000 = 20,000,000.
  v_cost := public.pos_last_purchase_cost_mm(v_cust, 'cf-lpc5');
  ASSERT v_cost = 20000000, format('bought fallback: got %s', v_cost);

  -- Tenant isolation: cf-lpcx exists only under cf-cust2; cf-cust sees
  -- NULL and cf-cust2 sees its own newest line (1 * 1e6 / 24000 -> 42).
  ASSERT public.pos_last_purchase_cost_mm(v_cust, 'cf-lpcx') IS NULL,
    'cross-tenant product invisible';
  v_cost := public.pos_last_purchase_cost_mm(v_cust2, 'cf-lpcx');
  ASSERT v_cost = 42, format('own tenant: got %s', v_cost);

  -- =====================================================================
  -- 3a. Seed trigger: bought price converts by the biggest-unit factor.
  --     600000 minor per Carton / 24000 -> 25,000,000 cost_mm.
  -- =====================================================================
  ASSERT (SELECT avg_cost_mm FROM public.pos_products
          WHERE customer_id = v_cust AND id = 'cf-seed') = 25000000,
    'insert seed from bought price';
  -- bought_price 0 leaves the average unknown.
  ASSERT (SELECT avg_cost_mm FROM public.pos_products
          WHERE customer_id = v_cust AND id = 'cf-buy') IS NULL,
    'zero bought price stays null';

  -- =====================================================================
  -- 3b. pos_apply_stock_operation: PURCHASE_RECEIPT updates the average
  --     and stamps the movement; ADJUSTMENT_OUT stamps but never moves it;
  --     SALE_RETURN folds its snapshot cost back in.
  -- =====================================================================
  -- First receipt: 10 units @ cost_mm 10,000,000 on empty stock.
  PERFORM public.pos_apply_stock_operation(
    v_cust, 'op-cf-1',
    jsonb_build_object(
      'stock_operation', jsonb_build_object(
        'id', 'op-cf-1', 'kind', 'PURCHASE_RECEIPT', 'status', 'POSTED',
        'store_id', 'cf-store', 'to_store_id', null, 'notes', null,
        'created_by', 'cf-owner',
        'created_at', '2026-01-01T00:00:00Z',
        'posted_at', '2026-01-01T00:00:00Z'),
      'stock_movements', jsonb_build_array(jsonb_build_object(
        'id', 'op-cf-1:mv:0', 'operation_id', 'op-cf-1',
        'kind', 'PURCHASE_RECEIPT', 'store_id', 'cf-store',
        'product_id', 'cf-buy', 'quantity_milliunits', 10000,
        'unit_cost_mm', 10000000,
        'occurred_at', '2026-01-01T00:00:00Z',
        'created_at', '2026-01-01T00:00:00Z')),
      'stocktake_lines', '[]'::jsonb),
    'cf-owner');
  ASSERT (SELECT avg_cost_mm FROM public.pos_products
          WHERE customer_id = v_cust AND id = 'cf-buy') = 10000000,
    'first purchase sets average';
  ASSERT (SELECT unit_cost_mm FROM public.stock_movements
          WHERE customer_id = v_cust AND id = 'op-cf-1:mv:0') = 10000000,
    'purchase movement stamped with line cost';

  -- Second receipt: 10 more @ 12,000,000 -> (10k*10M + 10k*12M)/20k.
  PERFORM public.pos_apply_stock_operation(
    v_cust, 'op-cf-2',
    jsonb_build_object(
      'stock_operation', jsonb_build_object(
        'id', 'op-cf-2', 'kind', 'PURCHASE_RECEIPT', 'status', 'POSTED',
        'store_id', 'cf-store', 'to_store_id', null, 'notes', null,
        'created_by', 'cf-owner',
        'created_at', '2026-01-02T00:00:00Z',
        'posted_at', '2026-01-02T00:00:00Z'),
      'stock_movements', jsonb_build_array(jsonb_build_object(
        'id', 'op-cf-2:mv:0', 'operation_id', 'op-cf-2',
        'kind', 'PURCHASE_RECEIPT', 'store_id', 'cf-store',
        'product_id', 'cf-buy', 'quantity_milliunits', 10000,
        'unit_cost_mm', 12000000,
        'occurred_at', '2026-01-02T00:00:00Z',
        'created_at', '2026-01-02T00:00:00Z')),
      'stocktake_lines', '[]'::jsonb),
    'cf-owner');
  ASSERT (SELECT avg_cost_mm FROM public.pos_products
          WHERE customer_id = v_cust AND id = 'cf-buy') = 11000000,
    'second purchase weighted average';

  -- Adjustment out 5000: stamps the current average, average unchanged.
  PERFORM public.pos_apply_stock_operation(
    v_cust, 'op-cf-3',
    jsonb_build_object(
      'stock_operation', jsonb_build_object(
        'id', 'op-cf-3', 'kind', 'ADJUSTMENT', 'status', 'POSTED',
        'store_id', 'cf-store', 'to_store_id', null, 'notes', null,
        'created_by', 'cf-owner',
        'created_at', '2026-01-03T00:00:00Z',
        'posted_at', '2026-01-03T00:00:00Z'),
      'stock_movements', jsonb_build_array(jsonb_build_object(
        'id', 'op-cf-3:mv:0', 'operation_id', 'op-cf-3',
        'kind', 'ADJUSTMENT_OUT', 'store_id', 'cf-store',
        'product_id', 'cf-buy', 'quantity_milliunits', 5000,
        'occurred_at', '2026-01-03T00:00:00Z',
        'created_at', '2026-01-03T00:00:00Z')),
      'stocktake_lines', '[]'::jsonb),
    'cf-owner');
  ASSERT (SELECT avg_cost_mm FROM public.pos_products
          WHERE customer_id = v_cust AND id = 'cf-buy') = 11000000,
    'adjustment out keeps average';
  ASSERT (SELECT unit_cost_mm FROM public.stock_movements
          WHERE customer_id = v_cust AND id = 'op-cf-3:mv:0') = 11000000,
    'adjustment movement stamped with average';

  -- Sale return of 2000 @ snapshot cost 9,000,000:
  -- (15000*11M + 2000*9M)/17000 = 10764705.88 -> 10764706.
  PERFORM public.pos_apply_stock_operation(
    v_cust, 'op-cf-4',
    jsonb_build_object(
      'stock_operation', jsonb_build_object(
        'id', 'op-cf-4', 'kind', 'ADJUSTMENT', 'status', 'POSTED',
        'store_id', 'cf-store', 'to_store_id', null, 'notes', null,
        'created_by', 'cf-owner',
        'created_at', '2026-01-04T00:00:00Z',
        'posted_at', '2026-01-04T00:00:00Z'),
      'stock_movements', jsonb_build_array(jsonb_build_object(
        'id', 'op-cf-4:mv:0', 'operation_id', 'op-cf-4',
        'kind', 'SALE_RETURN', 'store_id', 'cf-store',
        'product_id', 'cf-buy', 'quantity_milliunits', 2000,
        'unit_cost_mm', 9000000,
        'occurred_at', '2026-01-04T00:00:00Z',
        'created_at', '2026-01-04T00:00:00Z')),
      'stocktake_lines', '[]'::jsonb),
    'cf-owner');
  ASSERT (SELECT avg_cost_mm FROM public.pos_products
          WHERE customer_id = v_cust AND id = 'cf-buy') = 10764706,
    'sale return folds snapshot cost';
  ASSERT (SELECT unit_cost_mm FROM public.stock_movements
          WHERE customer_id = v_cust AND id = 'op-cf-4:mv:0') = 9000000,
    'return movement stamped with snapshot cost';

  -- =====================================================================
  -- 3b2. pos_apply_direct_purchase end to end (F3): the purchase delegates
  --      its stock effect to pos_apply_stock_operation, so the average
  --      updates and the movement is stamped — 5000 milli @ 20,000,000
  --      cost_mm on empty stock -> average 20,000,000.
  -- =====================================================================
  PERFORM public.pos_apply_direct_purchase(
    v_cust, 'cf-dp-1',
    jsonb_build_object(
      'direct_purchase', jsonb_build_object(
        'id', 'cf-dp-1', 'store_id', 'cf-store',
        'payment_method', 'CASH', 'notes', null,
        'purchased_by', 'cf-owner',
        'purchased_at', '2026-02-01T00:00:00Z',
        'created_at', '2026-02-01T00:00:00Z'),
      'direct_purchase_lines', jsonb_build_array(jsonb_build_object(
        'id', 'cf-dl-dp1', 'line_no', 1, 'product_id', 'cf-dp',
        'product_name', 'DP Prod', 'unit', 'Pc',
        'quantity_milliunits', 5000,
        'unit_cost_minor_units', 20000,
        'unit_factor_milliunits', 1000)),
      'stock_operation', jsonb_build_object(
        'id', 'dp-cf-dp-1', 'kind', 'PURCHASE_RECEIPT', 'status', 'POSTED',
        'store_id', 'cf-store', 'to_store_id', null, 'notes', null,
        'source_kind', 'DIRECT_PURCHASE', 'source_id', 'cf-dp-1',
        'created_by', 'cf-owner',
        'created_at', '2026-02-01T00:00:00Z',
        'posted_at', '2026-02-01T00:00:00Z'),
      'stock_movements', jsonb_build_array(jsonb_build_object(
        'id', 'dp-cf-dp-1:mv:0', 'operation_id', 'dp-cf-dp-1',
        'kind', 'PURCHASE_RECEIPT', 'store_id', 'cf-store',
        'product_id', 'cf-dp', 'quantity_milliunits', 5000,
        'unit_cost_mm', 20000000,
        'occurred_at', '2026-02-01T00:00:00Z',
        'created_at', '2026-02-01T00:00:00Z'))),
    'cf-owner');
  ASSERT (SELECT avg_cost_mm FROM public.pos_products
          WHERE customer_id = v_cust AND id = 'cf-dp') = 20000000,
    'direct purchase sets average';
  ASSERT (SELECT unit_cost_mm FROM public.stock_movements
          WHERE customer_id = v_cust AND id = 'dp-cf-dp-1:mv:0')
        = 20000000,
    'direct purchase movement stamped';

  -- =====================================================================
  -- 3c. Rescale: direct pack change fires the trigger; the web path
  --     pos_update_product_unit_chain rescales avg AND stock, and its
  --     adjustment movements stamp the rescaled cost.
  -- =====================================================================
  -- cf-chain: 10 cartons (240000 milli) at avg 10,000,000/pc.
  UPDATE public.pos_products
  SET avg_cost_mm = 10000000
  WHERE customer_id = v_cust AND id = 'cf-chain';
  INSERT INTO public.store_inventory
    (id, customer_id, store_id, product_id, on_hand_milliunits,
     reorder_milliunits, created_at, updated_at)
  VALUES ('cf-si-chain', v_cust, 'cf-store', 'cf-chain', 240000, 24000,
          now(), now());

  -- 24 -> 12 Pieces per Carton: stock halves to 120000, cost doubles.
  PERFORM public.pos_update_product_unit_chain(
    v_cust, 'cf-owner', 'cf-chain',
    '[{"unit":"Piece","factor_milliunits":12000}]');
  ASSERT (SELECT avg_cost_mm FROM public.pos_products
          WHERE customer_id = v_cust AND id = 'cf-chain') = 20000000,
    'unit chain rescale doubles per-piece cost';
  ASSERT (SELECT on_hand_milliunits FROM public.store_inventory
          WHERE customer_id = v_cust AND id = 'cf-si-chain') = 120000,
    'unit chain rescale halves stock';
  ASSERT (SELECT unit_cost_mm FROM public.stock_movements
          WHERE customer_id = v_cust
            AND product_id = 'cf-chain'
            AND kind = 'ADJUSTMENT_OUT') = 20000000,
    'rescale adjustment stamped with rescaled cost';

  -- Value preservation: 120000 * 20000000 == 240000 * 10000000.
  ASSERT (SELECT on_hand_milliunits * avg_cost_mm
          FROM public.store_inventory si
          JOIN public.pos_products pp
            ON pp.customer_id = si.customer_id
           AND pp.id = si.product_id
          WHERE si.customer_id = v_cust AND si.id = 'cf-si-chain')
        = 2400000000000,
    'stock value unchanged by rescale';
END $$;
