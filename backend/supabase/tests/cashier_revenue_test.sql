-- Cashier totals reconcile to revenue, including loans and fakturs.
\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE
  t uuid := gen_random_uuid();
  rows jsonb;
  revenue bigint;
BEGIN
  INSERT INTO public.customers(id, name) VALUES (t, 'Cashier report test');
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('report-owner', t, 'reportowner', 'OWNER', '', '', true, '[]'),
      ('report-cashier', t, 'reportcashier', 'CASHIER', '', '', true, '[]');
  INSERT INTO public.shifts
    (id, customer_id, cashier_id, status, opening_cash_minor_units, device_id, opened_at)
    VALUES ('report-shift', t, 'report-owner', 'OPEN', 0, 'report-device', now());
  INSERT INTO public.stores(id, customer_id, name, created_at, updated_at)
    VALUES ('report-store', t, 'Store', now(), now());
  INSERT INTO public.pos_products
    (id, customer_id, name, unit, is_active, created_at, updated_at)
    VALUES ('report-product', t, 'Sugar', 'Piece', 1, now(), now());
  INSERT INTO public.pos_customers(id, customer_id, name)
    VALUES ('report-customer', t, 'Customer');
  INSERT INTO public.sales
    (id, customer_id, receipt_number, cashier_id, device_id, shift_id, payment_method,
     subtotal_minor_units, discount_minor_units, total_minor_units, amount_paid_minor_units,
     change_minor_units, status, created_at)
    VALUES
    ('report-loan', t, '1', 'report-owner', 'report-device', 'report-shift', 'LOAN', 50000, 0, 50000, 0, 0, 'COMPLETED', now()),
    ('report-cash', t, '2', 'report-owner', 'report-device', 'report-shift', 'CASH', 30000, 0, 30000, 30000, 0, 'COMPLETED', now()),
    ('report-mixed', t, '3', 'report-owner', 'report-device', 'report-shift', 'MIXED', 40000, 0, 40000, 40000, 0, 'COMPLETED', now()),
    ('report-void', t, '4', 'report-owner', 'report-device', 'report-shift', 'CASH', 20000, 0, 20000, 20000, 0, 'VOIDED', now()),
    ('report-free', t, '5', 'report-owner', 'report-device', 'report-shift', 'CASH', 0, 0, 0, 0, 0, 'COMPLETED', now()),
    ('report-other', t, '6', 'report-cashier', 'report-device', 'report-shift', 'CASH', 10000, 0, 10000, 10000, 0, 'COMPLETED', now());
  INSERT INTO public.sale_items
    (id, customer_id, sale_id, product_id, product_name_snapshot, quantity_text,
     unit_price_snapshot_minor_units, line_total_minor_units)
    VALUES ('report-line', t, 'report-mixed', 'report-product', 'Sugar', '4 Piece', 10000, 40000);
  INSERT INTO public.sale_pickups
    (customer_id, id, sale_id, sale_item_id, kind, quantity_milliunits,
     refund_minor_units, refund_method, created_by, created_at)
    VALUES (t, 'report-refund', 'report-mixed', 'report-line', 'CANCEL', 1000,
      10000, 'CASH', 'report-owner', now());
  INSERT INTO public.bulk_orders
    (customer_id, id, pos_customer_id, store_id, created_by, created_at, updated_at, checked_at)
    VALUES (t, 'report-order', 'report-customer', 'report-store', 'report-owner', now(), now(), now());
  INSERT INTO public.bulk_order_lines
    (customer_id, id, order_id, line_no, product_id, product_name_snapshot,
     unit_factor_milliunits, quantity_milliunits, list_price_minor_units,
     unit_price_minor_units, created_at, updated_at)
    VALUES (t, 'report-bulk-line', 'report-order', 1, 'report-product', 'Sugar',
      1000, 1000, 100000, 100000, now(), now());
  rows := public.pos_cashier_performance(t, NULL, NULL);
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(rows) r
      WHERE r->>'cashier_id' = 'report-owner' AND (r->>'total_revenue')::bigint = 210000) THEN
    RAISE EXCEPTION 'Wrong owner total: %', rows;
  END IF;
  SELECT sum((r->>'total_revenue')::bigint) INTO revenue FROM jsonb_array_elements(rows) r;
  IF revenue <> 220000 OR revenue <> (public.pos_sales_totals(t, NULL, NULL)->>'revenue')::bigint THEN
    RAISE EXCEPTION 'Cashier totals do not reconcile: %', rows;
  END IF;
  RAISE NOTICE 'PASS cashier totals: 210000 and 10000 minor units';
END $$;
ROLLBACK;
