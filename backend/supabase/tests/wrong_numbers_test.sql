-- "Check the numbers" says nothing about a good sale and finds each damage.
\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE
  t uuid := gen_random_uuid();
  v text;
BEGIN
  INSERT INTO public.customers (id, name) VALUES (t, 'Numbers');
  INSERT INTO public.pos_users (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('wn-owner', t, 'owner', 'OWNER', '', '', true, '[]');
  INSERT INTO public.shifts (id, customer_id, cashier_id, opening_cash_minor_units, status, opened_at)
    VALUES ('wn-shift', t, 'wn-owner', 0, 'OPEN', now());
  INSERT INTO public.sales (id, customer_id, receipt_number, cashier_id, device_id, shift_id,
      subtotal_minor_units, discount_minor_units, total_minor_units, amount_paid_minor_units, change_minor_units,
      payment_method, status, created_at)
    VALUES ('wn-sale', t, '7', 'wn-owner', 'wn-device', 'wn-shift', 15000, 0, 15000, 15000, 0, 'CASH', 'COMPLETED', now());
  INSERT INTO public.sale_items (id, customer_id, sale_id, product_id, product_name_snapshot,
      unit_price_snapshot_minor_units, quantity_text, billing_quantity_milliunits,
      unit_factor_milliunits, line_total_minor_units)
    VALUES ('wn-line', t, 'wn-sale', 'wn-soap', 'Soap', 10000, '1.5 Carton', 1500, 12000, 15000);
  INSERT INTO public.sale_payments (id, customer_id, sale_id, method, amount_minor_units, created_at)
    VALUES ('wn-pay', t, 'wn-sale', 'CASH', 15000, now());
  INSERT INTO public.picklists (id, customer_id, customer_name, status, created_by, created_at, updated_at, sale_id)
    VALUES ('wn-list', t, '', 'PENDING', 'wn-owner', now(), now(), 'wn-sale');
  INSERT INTO public.picklist_items (id, customer_id, picklist_id, product_name,
      requested_qty, taken_qty, updated_at, unit, qty_scale)
    VALUES ('auto:wn-line', t, 'wn-list', 'Soap', 18, 0, now(), 'Piece', 1);
  v := public.pos_wrong_numbers(t)::text;
  IF v <> '[]' THEN RAISE EXCEPTION 'A good sale is called wrong: %', v; END IF;

  UPDATE public.picklist_items SET requested_qty = 2, unit = 'Carton' WHERE id = 'auto:wn-line';
  UPDATE public.sale_payments SET amount_minor_units = 14000 WHERE id = 'wn-pay' AND customer_id = t;
  UPDATE public.sale_items SET line_total_minor_units = 16000 WHERE id = 'wn-line' AND customer_id = t;
  INSERT INTO public.sale_pickups (customer_id, id, sale_id, sale_item_id, kind,
      quantity_milliunits, created_at, created_by)
    VALUES (t, 'wn-give', 'wn-sale', 'wn-line', 'PICKUP', 19000, now(), 'wn-owner');
  v := public.pos_wrong_numbers(t)::text;
  IF public.pos_wrong_numbers(t) <> jsonb_build_array(
    'Sale 7: its items make 160.00, the sale says 150.00.',
    'Sale 7: 140.00 was paid, the sale says 150.00.',
    'Sale 7, Soap: 19 left ቀሪ እቃ, only 18 were sold.',
    'Sale 7, Soap: Warehouse gets 24, sold were 18 (smallest unit).')
  THEN RAISE EXCEPTION 'Wrong answer: %', v; END IF;
  IF public.pos_wrong_numbers(gen_random_uuid()) <> '[]' THEN
    RAISE EXCEPTION 'Another shop sees it';
  END IF;
  RAISE NOTICE 'PASS check the numbers';
END $$;
ROLLBACK;
