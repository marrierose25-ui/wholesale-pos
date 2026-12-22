-- reporting_pnl (20270115000000) proof on the cold-replayed schema.
--
-- The same hand-computed fixture runs in
-- frontend/test/core/repositories/reporting_pnl_test.dart against the SQLite
-- implementation. Every number below is worked out in that file's comments;
-- the two runs must agree or the web and the till report different profits.
--
--   1. Summary: revenue 183999, cost 140000, gross 34999, stock loss 12500,
--      net 22499, margin 2000 bps, 2 sales, 1 missing-cost line; a wider
--      period that also holds the pre-tracking sale gains its 7000 revenue
--      and nothing else (190999, 3 sales).
--   2. A period entirely before profit tracking carries null profit fields.
--   3. Per day, per item, inventory value and stock losses.
--   4. `reports` AND `cost_profit` are both required.

DO $$
DECLARE
  v_cust    uuid := '77777777-7777-4777-8777-777777777771';
  v_cust2   uuid := '77777777-7777-4777-8777-777777777772';
  v_owner   text := 'rp-owner';
  v_cashier text := 'rp-cashier';
  v_from    timestamp with time zone := '2027-02-01T00:00:00+03';
  v_to      timestamp with time zone := '2027-03-01T00:00:00+03';
  v_out     jsonb;
  v_row     jsonb;
  v_before  jsonb;
BEGIN
  -- =====================================================================
  -- Fixture
  -- =====================================================================
  INSERT INTO public.customers (id, name) VALUES
    (v_cust, 'RP Shop'),
    (v_cust2, 'RP Other');

  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
  VALUES
    (v_owner, v_cust, 'rp-owner', 'OWNER', 's', 'h', true, '[]'::jsonb),
    ('rp-owner2', v_cust2, 'rp-owner2', 'OWNER', 's', 'h', true,
     '[]'::jsonb),
    (v_cashier, v_cust, 'rp-cashier', 'CASHIER', 's', 'h', true,
     '["reports"]'::jsonb),
    ('rp-cost', v_cust, 'rp-cost', 'CASHIER', 's', 'h', true,
     '["cost_profit"]'::jsonb);

  INSERT INTO public.stores
    (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
  VALUES
    ('rp-store-a', v_cust, 'Main', false, now(), now()),
    ('rp-store-b', v_cust, 'Branch', false, now(), now());

  -- p1 Sugar: Carton of 12 Pieces, average 5.00 per Piece (5,000,000 cost_mm).
  -- p2 Soap:  Pieces only, average 2.50 per Piece.
  -- p3 Salt:  Pieces only, no average cost at all (unknown).
  INSERT INTO public.pos_products
    (id, customer_id, name, code, unit, pack_units_json,
     selling_price_minor_units, bought_price_minor_units, avg_cost_mm,
     is_active, created_at, updated_at)
  VALUES
    ('p1', v_cust, 'Sugar', 'RP1', 'Carton',
     '[{"unit":"Piece","factor_milliunits":12000}]', 60000, 0, 5000000,
     1, now(), now()),
    ('p2', v_cust, 'Soap', 'RP2', 'Piece', NULL, 7000, 0, 2500000,
     1, now(), now()),
    ('p3', v_cust, 'Salt', 'RP3', 'Piece', NULL, 9000, 0, NULL,
     1, now(), now());

  -- S1: day 1, cashier sale with a 1001 header discount over lines 120000 and
  -- 35000. S2: day 2, no discount, one costed line and one missing-cost line.
  -- S3: voided on day 2 (excluded entirely). S4: before profit tracking.
  INSERT INTO public.sales
    (id, customer_id, receipt_number, cashier_id, device_id, shift_id,
     payment_method, subtotal_minor_units, discount_minor_units,
     total_minor_units, amount_paid_minor_units, change_minor_units, status,
     created_at)
  VALUES
    ('s1', v_cust, 'RP-1', v_owner, 'dev', 'sh', 'CASH',
     155000, 1001, 153999, 153999, 0, 'COMPLETED',
     '2027-02-10T10:00:00+03'),
    ('s2', v_cust, 'RP-2', v_owner, 'dev', 'sh', 'CASH',
     30000, 0, 30000, 30000, 0, 'COMPLETED',
     '2027-02-11T09:30:00+03'),
    ('s3', v_cust, 'RP-3', v_owner, 'dev', 'sh', 'CASH',
     10000, 0, 10000, 10000, 0, 'VOIDED',
     '2027-02-11T11:00:00+03'),
    ('s4', v_cust, 'RP-4', v_owner, 'dev', 'sh', 'CASH',
     7000, 0, 7000, 7000, 0, 'COMPLETED',
     '2027-01-05T10:00:00+03');

  INSERT INTO public.sale_items
    (id, customer_id, sale_id, product_id, product_name_snapshot,
     unit_price_snapshot_minor_units, quantity_text,
     billing_quantity_milliunits, unit_factor_milliunits,
     line_discount_minor_units, line_total_minor_units, unit_cost_mm)
  VALUES
    -- 2 cartons of 12 = 24 pieces; cost 24 * 5.00 = 120000.
    ('l1', v_cust, 's1', 'p1', 'Sugar', 60000, '2 carton',
     2000, 12000, 0, 120000, 5000000),
    -- 5 pieces at 2.50 = 12500 cost.
    ('l2', v_cust, 's1', 'p2', 'Soap', 7000, '5 piece',
     5000, 1000, 0, 35000, 2500000),
    ('l3', v_cust, 's2', 'p2', 'Soap', 7000, '3 piece',
     3000, 1000, 0, 21000, 2500000),
    -- No cost snapshot: revenue only, counted as a missing-cost line.
    ('l4', v_cust, 's2', 'p3', 'Salt', 9000, '1 piece',
     1000, 1000, 0, 9000, NULL),
    ('l5', v_cust, 's3', 'p2', 'Soap', 7000, '1 piece',
     1000, 1000, 0, 10000, 2500000),
    -- Sold before profit tracking started: revenue counts, cost/profit do not.
    ('l6', v_cust, 's4', 'p2', 'Soap', 7000, '1 piece',
     1000, 1000, 0, 7000, 2500000);

  -- Stock loss sources: a real adjustment and a real stocktake, plus a
  -- transfer (never a loss) and a sourced adjustment (Phase 4 provenance).
  INSERT INTO public.stock_operations
    (id, customer_id, kind, status, store_id, to_store_id, created_by,
     created_at, posted_at, source_kind, source_id)
  VALUES
    ('o1', v_cust, 'ADJUSTMENT', 'POSTED', 'rp-store-a', NULL, v_owner,
     '2027-02-10T12:00:00+03', '2027-02-10T12:00:00+03', NULL, NULL),
    ('o2', v_cust, 'STOCKTAKE', 'POSTED', 'rp-store-a', NULL, v_owner,
     '2027-02-11T12:00:00+03', '2027-02-11T12:00:00+03', NULL, NULL),
    ('o3', v_cust, 'TRANSFER', 'POSTED', 'rp-store-a', 'rp-store-b', v_owner,
     '2027-02-10T13:00:00+03', '2027-02-10T13:00:00+03', NULL, NULL),
    ('o4', v_cust, 'ADJUSTMENT', 'POSTED', 'rp-store-a', NULL, v_owner,
     '2027-02-10T14:00:00+03', '2027-02-10T14:00:00+03',
     'CANCELLATION', 'x1');

  -- Every APPLIED movement carries a cloud sequence number.
  INSERT INTO public.stock_movements
    (id, customer_id, operation_id, kind, store_id, product_id,
     quantity_milliunits, occurred_at, created_by, unit_cost_mm, cloud_seq)
  VALUES
    -- 2 pieces lost at 5.00 = 10000.
    ('m1', v_cust, 'o1', 'ADJUSTMENT_OUT', 'rp-store-a', 'p1',
     2000, '2027-02-10T12:00:00+03', v_owner, 5000000,
     nextval('public.stock_movements_cloud_seq_seq')),
    -- 1 piece lost at 2.50 = 2500.
    ('m2', v_cust, 'o2', 'STOCKTAKE_OUT', 'rp-store-a', 'p2',
     1000, '2027-02-11T12:00:00+03', v_owner, 2500000,
     nextval('public.stock_movements_cloud_seq_seq')),
    ('m3', v_cust, 'o3', 'TRANSFER_OUT', 'rp-store-a', 'p1',
     5000, '2027-02-10T13:00:00+03', v_owner, 5000000,
     nextval('public.stock_movements_cloud_seq_seq')),
    ('m4', v_cust, 'o4', 'ADJUSTMENT_OUT', 'rp-store-a', 'p1',
     1000, '2027-02-10T14:00:00+03', v_owner, 5000000,
     nextval('public.stock_movements_cloud_seq_seq'));

  INSERT INTO public.store_inventory
    (id, customer_id, store_id, product_id, on_hand_milliunits,
     reorder_milliunits, created_at, updated_at, deleted_at)
  VALUES
    ('si1', v_cust, 'rp-store-a', 'p1', 24000, 0, now(), now(), NULL),
    ('si2', v_cust, 'rp-store-a', 'p2', 8000, 0, now(), now(), NULL),
    ('si3', v_cust, 'rp-store-a', 'p3', 2000, 0, now(), now(), NULL),
    ('si4', v_cust, 'rp-store-b', 'p2', 1000, 0, now(), now(), NULL),
    ('si5', v_cust, 'rp-store-a', 'p2', 9999, 0, now(), now(), now());

  -- Profit tracking began on 2027-02-01 for this fixture (the real row keeps
  -- the moment this migration was applied).
  UPDATE public.pos_cost_tracking SET started_at = '2027-02-01T00:00:00+03';

  -- =====================================================================
  -- 1. Summary
  -- =====================================================================
  v_out := public.pos_report_profit_summary(v_cust, v_owner, v_from, v_to);
  ASSERT (v_out->>'revenue_minor')::bigint = 183999,
    format('revenue: got %s', v_out->>'revenue_minor');
  ASSERT (v_out->>'cost_minor')::bigint = 140000,
    format('cost: got %s', v_out->>'cost_minor');
  ASSERT (v_out->>'gross_profit_minor')::bigint = 34999,
    format('gross: got %s', v_out->>'gross_profit_minor');
  ASSERT (v_out->>'stock_loss_minor')::bigint = 12500,
    format('stock loss: got %s', v_out->>'stock_loss_minor');
  ASSERT (v_out->>'net_profit_minor')::bigint = 22499,
    format('net: got %s', v_out->>'net_profit_minor');
  ASSERT (v_out->>'margin_basis_points')::bigint = 2000,
    format('margin: got %s', v_out->>'margin_basis_points');
  ASSERT (v_out->>'sales_count')::bigint = 2,
    format('sales count: got %s', v_out->>'sales_count');
  ASSERT (v_out->>'missing_cost_lines')::bigint = 1,
    format('missing cost lines: got %s', v_out->>'missing_cost_lines');
  ASSERT v_out ? 'tracking_started_at', 'tracking start reported';

  -- The same figures over a period that also holds the pre-tracking sale:
  -- its revenue joins in, cost/profit/margin do not move.
  v_out := public.pos_report_profit_summary(
    v_cust, v_owner, '2027-01-01T00:00:00+03', v_to);
  ASSERT (v_out->>'revenue_minor')::bigint = 190999,
    format('wide revenue: got %s', v_out->>'revenue_minor');
  ASSERT (v_out->>'cost_minor')::bigint = 140000, 'wide cost unchanged';
  ASSERT (v_out->>'gross_profit_minor')::bigint = 34999,
    'wide gross unchanged';
  ASSERT (v_out->>'margin_basis_points')::bigint = 2000,
    'wide margin unchanged';
  ASSERT (v_out->>'sales_count')::bigint = 3, 'wide sales count';
  ASSERT (v_out->>'missing_cost_lines')::bigint = 1,
    'wide missing cost lines';

  -- The same summary restricted to one product.
  v_out := public.pos_report_profit_summary(
    v_cust, v_owner, v_from, v_to, 'p2');
  ASSERT (v_out->>'revenue_minor')::bigint = 55774,
    format('p2 revenue: got %s', v_out->>'revenue_minor');
  ASSERT (v_out->>'cost_minor')::bigint = 20000,
    format('p2 cost: got %s', v_out->>'cost_minor');
  ASSERT (v_out->>'gross_profit_minor')::bigint = 35774,
    format('p2 gross: got %s', v_out->>'gross_profit_minor');
  ASSERT (v_out->>'stock_loss_minor')::bigint = 2500,
    format('p2 stock loss: got %s', v_out->>'stock_loss_minor');

  -- =====================================================================
  -- 2. A period entirely before tracking carries null profit fields
  -- =====================================================================
  v_before := public.pos_report_profit_summary(
    v_cust, v_owner, '2027-01-01T00:00:00+03', '2027-02-01T00:00:00+03');
  ASSERT (v_before->>'revenue_minor')::bigint = 7000,
    format('pre-tracking revenue: got %s', v_before->>'revenue_minor');
  ASSERT (v_before->>'sales_count')::bigint = 1, 'pre-tracking sale counted';
  ASSERT v_before->'cost_minor' = 'null'::jsonb, 'pre-tracking cost is null';
  ASSERT v_before->'gross_profit_minor' = 'null'::jsonb,
    'pre-tracking gross is null';
  ASSERT v_before->'net_profit_minor' = 'null'::jsonb,
    'pre-tracking net is null';
  ASSERT v_before->'margin_basis_points' = 'null'::jsonb,
    'pre-tracking margin is null';
  ASSERT (v_before->>'stock_loss_minor')::bigint = 0,
    'pre-tracking stock loss is zero';

  -- =====================================================================
  -- 3a. Per day
  -- =====================================================================
  v_out := public.pos_report_profit_by_day(v_cust, v_owner, v_from, v_to);
  ASSERT jsonb_array_length(v_out) = 2,
    format('day count: got %s', jsonb_array_length(v_out));

  v_row := v_out->0;
  ASSERT v_row->>'day' = '2027-02-10',
    format('first day: got %s', v_row->>'day');
  ASSERT (v_row->>'revenue_minor')::bigint = 153999,
    format('day1 revenue: got %s', v_row->>'revenue_minor');
  ASSERT (v_row->>'cost_minor')::bigint = 132500, 'day1 cost';
  ASSERT (v_row->>'gross_profit_minor')::bigint = 21499, 'day1 gross';
  ASSERT (v_row->>'stock_loss_minor')::bigint = 10000, 'day1 stock loss';
  ASSERT (v_row->>'net_profit_minor')::bigint = 11499, 'day1 net';
  ASSERT (v_row->>'margin_basis_points')::bigint = 1396, 'day1 margin';
  ASSERT (v_row->>'sales_count')::bigint = 1, 'day1 sale count';

  v_row := v_out->1;
  ASSERT v_row->>'day' = '2027-02-11', 'second day';
  ASSERT (v_row->>'revenue_minor')::bigint = 30000, 'day2 revenue';
  ASSERT (v_row->>'cost_minor')::bigint = 7500, 'day2 cost';
  ASSERT (v_row->>'gross_profit_minor')::bigint = 13500, 'day2 gross';
  ASSERT (v_row->>'stock_loss_minor')::bigint = 2500, 'day2 stock loss';
  ASSERT (v_row->>'net_profit_minor')::bigint = 11000, 'day2 net';
  ASSERT (v_row->>'margin_basis_points')::bigint = 6429, 'day2 margin';

  -- =====================================================================
  -- 3b. Per item
  -- =====================================================================
  v_out := public.pos_report_item_profit(v_cust, v_owner, v_from, v_to, 50,
    'revenue');
  ASSERT jsonb_array_length(v_out) = 3,
    format('item count: got %s', jsonb_array_length(v_out));
  v_row := v_out->0;
  ASSERT v_row->>'product_id' = 'p1', 'item 0 is the top seller';
  ASSERT (v_row->>'qty_milliunits')::bigint = 24000,
    format('p1 qty: got %s', v_row->>'qty_milliunits');
  ASSERT (v_row->>'revenue_minor')::bigint = 119225, 'p1 revenue';
  ASSERT (v_row->>'cost_minor')::bigint = 120000, 'p1 cost';
  ASSERT (v_row->>'profit_minor')::bigint = -775, 'p1 profit';
  ASSERT (v_row->>'margin_basis_points')::bigint = -65, 'p1 margin';

  v_row := v_out->1;
  ASSERT v_row->>'product_id' = 'p2', 'item 1 is Soap';
  ASSERT (v_row->>'qty_milliunits')::bigint = 8000, 'p2 qty';
  ASSERT (v_row->>'revenue_minor')::bigint = 55774, 'p2 revenue';
  ASSERT (v_row->>'cost_minor')::bigint = 20000, 'p2 cost';
  ASSERT (v_row->>'profit_minor')::bigint = 35774, 'p2 profit';
  ASSERT (v_row->>'margin_basis_points')::bigint = 6414, 'p2 margin';

  v_row := v_out->2;
  ASSERT v_row->>'product_id' = 'p3', 'item 2 is Salt';
  ASSERT (v_row->>'revenue_minor')::bigint = 9000, 'p3 revenue';
  ASSERT v_row->'cost_minor' = 'null'::jsonb,
    'an item with no cost has no cost figure';
  ASSERT v_row->'profit_minor' = 'null'::jsonb, 'nor a profit figure';

  -- Quantity sort and the limit both apply.
  v_out := public.pos_report_item_profit(v_cust, v_owner, v_from, v_to, 1,
    'quantity');
  ASSERT jsonb_array_length(v_out) = 1, 'limit applies';
  ASSERT v_out->0->>'product_id' = 'p1', 'quantity sort puts 24000 first';

  -- =====================================================================
  -- 3c. Inventory value
  -- =====================================================================
  v_out := public.pos_report_inventory_value(v_cust, v_owner, NULL);
  ASSERT (v_out->>'total_value_minor')::bigint = 142500,
    format('all stores value: got %s', v_out->>'total_value_minor');
  ASSERT (v_out->>'item_count')::bigint = 4,
    format('all stores items: got %s', v_out->>'item_count');
  ASSERT (v_out->>'missing_cost_items')::bigint = 1,
    format('missing cost items: got %s', v_out->>'missing_cost_items');

  v_out := public.pos_report_inventory_value(v_cust, v_owner, 'rp-store-a');
  ASSERT (v_out->>'total_value_minor')::bigint = 140000,
    format('store a value: got %s', v_out->>'total_value_minor');
  ASSERT (v_out->>'item_count')::bigint = 3, 'store a items';
  ASSERT (v_out->>'missing_cost_items')::bigint = 1, 'store a missing cost';

  -- =====================================================================
  -- 3d. Stock losses — a transfer is not a loss, a sourced adjustment is
  --     not a loss, a voided sale is not revenue.
  -- =====================================================================
  v_out := public.pos_report_stock_losses(v_cust, v_owner, v_from, v_to);
  ASSERT jsonb_array_length(v_out) = 2,
    format('loss rows: got %s', jsonb_array_length(v_out));
  v_row := v_out->0;
  ASSERT v_row->>'product_id' = 'p1', 'loss row 0 is Sugar';
  ASSERT (v_row->>'qty_milliunits')::bigint = 2000,
    format('p1 loss qty: got %s', v_row->>'qty_milliunits');
  ASSERT (v_row->>'loss_minor')::bigint = 10000, 'p1 loss value';
  ASSERT (v_row->>'movement_count')::bigint = 1, 'p1 loss movements';
  v_row := v_out->1;
  ASSERT v_row->>'product_id' = 'p2', 'loss row 1 is Soap';
  ASSERT (v_row->>'loss_minor')::bigint = 2500, 'p2 loss value';

  -- =====================================================================
  -- 4. Permissions: reports AND cost_profit, owner bypasses
  -- =====================================================================
  BEGIN
    PERFORM public.pos_report_profit_summary(v_cust, v_cashier, v_from, v_to);
    RAISE EXCEPTION 'a caller without cost_profit read the profit summary';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  BEGIN
    PERFORM public.pos_report_profit_summary(v_cust, 'rp-cost', v_from, v_to);
    RAISE EXCEPTION 'a caller without reports read the profit summary';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  BEGIN
    PERFORM public.pos_report_inventory_value(v_cust, v_cashier, NULL);
    RAISE EXCEPTION 'a caller without cost_profit read the inventory value';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  -- SEC-04: every pos_report_* function takes the tenant as an argument and
  -- is SECURITY DEFINER, so a client-held key must not reach it. EXECUTE is
  -- revoked from PUBLIC, anon AND authenticated; only service_role (what
  -- pos-api uses after it verifies the JWT) may call them.
  ASSERT NOT has_function_privilege(
    'anon', 'public.pos_report_profit_summary(uuid, text, timestamptz, timestamptz, text)',
    'EXECUTE'), 'anon must not execute the profit summary';
  ASSERT NOT has_function_privilege(
    'authenticated', 'public.pos_report_profit_summary(uuid, text, timestamptz, timestamptz, text)',
    'EXECUTE'), 'authenticated must not execute the profit summary';
  ASSERT NOT has_function_privilege(
    'authenticated', 'public.pos_report_profit_by_day(uuid, text, timestamptz, timestamptz, text)',
    'EXECUTE'), 'authenticated must not execute profit by day'; -- Round 4: A10
  ASSERT NOT has_function_privilege(
    'authenticated', 'public.pos_report_item_profit(uuid, text, timestamptz, timestamptz, integer, text, text)',
    'EXECUTE'), 'authenticated must not execute item profit'; -- Round 4: A10
  ASSERT NOT has_function_privilege(
    'authenticated', 'public.pos_report_inventory_value(uuid, text, text)',
    'EXECUTE'), 'authenticated must not execute inventory value';
  ASSERT NOT has_function_privilege(
    'authenticated', 'public.pos_report_stock_losses(uuid, text, timestamptz, timestamptz)',
    'EXECUTE'), 'authenticated must not execute stock losses';
  -- The named sources and helpers are internal too.
  ASSERT NOT has_function_privilege(
    'authenticated', 'public.pos_report_sale_revenue_lines(uuid, timestamptz, timestamptz, text)',
    'EXECUTE'), 'authenticated must not execute the revenue source';
  ASSERT NOT has_function_privilege(
    'authenticated', 'public.pos_report_stock_loss_totals(uuid, timestamptz, timestamptz, text)',
    'EXECUTE'), 'authenticated must not execute the stock-loss source';
  ASSERT NOT has_function_privilege(
    'authenticated', 'public.pos_cost_value_minor(bigint, bigint)',
    'EXECUTE'), 'authenticated must not execute the cost helper';
  ASSERT NOT has_function_privilege(
    'anon', 'public.pos_report_item_profit(uuid, text, timestamptz, timestamptz, integer, text, text)',
    'EXECUTE'), 'anon must not execute item profit'; -- Round 4: A10

  -- service_role, which pos-api uses after verifying the JWT, still may.
  ASSERT has_function_privilege(
    'service_role', 'public.pos_report_profit_summary(uuid, text, timestamptz, timestamptz, text)',
    'EXECUTE'), 'service_role keeps the profit summary';

  -- The tenant is the argument pos-api passes from the verified JWT; another
  -- shop's id must never return this shop's books.
  ASSERT (public.pos_report_profit_summary(
            v_cust2, 'rp-owner2', v_from, v_to)
          ->> 'revenue_minor')::bigint = 0,
    'a report is scoped to the customer id it is given';
END $$;
