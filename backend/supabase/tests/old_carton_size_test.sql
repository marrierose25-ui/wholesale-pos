\set ON_ERROR_STOP on
-- A carton was 10 pieces when the till sold it; the item no longer has that
-- size. The web is refused, a till's synced sale is kept as sold.
BEGIN;
DO $$
DECLARE
  t uuid := gen_random_uuid();
  v_items text := '[{"id":"cs-i1","product_id":"cs-product",
    "product_name_snapshot":"Sugar","unit_price_snapshot_minor_units":50000,
    "quantity_text":"2 carton","billing_quantity_milliunits":2000,
    "unit_factor_milliunits":10000,"line_discount_minor_units":0,
    "line_total_minor_units":100000,"stock_store_id":"cs-store"}]';
  r text := 'not refused';
BEGIN
  INSERT INTO public.customers (id, name) VALUES (t, 'Carton shop');
  INSERT INTO public.pos_users
    (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
    VALUES ('cs-owner', t, 'owner', 'OWNER', '', '', true, '[]');
  INSERT INTO public.stores
    (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
    VALUES ('cs-store', t, 'Store', true, now(), now());
  INSERT INTO public.pos_products
    (id, customer_id, name, code, unit, selling_price_minor_units, is_active,
     created_at, updated_at)
    VALUES ('cs-product', t, 'Sugar', 'cs-sugar', 'Piece', 5000, 1, now(), now());
  INSERT INTO public.store_inventory
    (id, customer_id, store_id, product_id, on_hand_milliunits,
     reorder_milliunits, created_at, updated_at)
    VALUES ('cs-stock', t, 'cs-store', 'cs-product', 100000, 0, now(), now());
  INSERT INTO public.shifts
    (id, customer_id, cashier_id, opening_cash_minor_units, status, opened_at)
    VALUES ('cs-shift', t, 'cs-owner', 0, 'OPEN', now());
  BEGIN
    PERFORM public.pos_create_sale(t, 'cs-owner', 'd', 'cs-shift', 'CS-1',
      v_items::jsonb, 'CASH', 0, 100000, NULL, 'cs-sale', NULL, NULL, false, NULL);
  EXCEPTION WHEN raise_exception THEN r := SQLERRM;
  END;
  IF r NOT LIKE '%unit factor%' THEN RAISE EXCEPTION 'web: %', r; END IF;
  PERFORM set_config('pos.synced_sale', '1', true);
  PERFORM public.pos_create_sale(t, 'cs-owner', 'd', 'cs-shift', 'CS-1',
    v_items::jsonb, 'CASH', 0, 100000, NULL, 'cs-sale', NULL, NULL, false, NULL);
  SELECT concat_ws('/',
      (SELECT total_minor_units FROM public.sales WHERE customer_id = t),
      (SELECT on_hand_milliunits FROM public.store_inventory WHERE customer_id = t))
    INTO r;
  IF r <> '100000/80000' THEN RAISE EXCEPTION 'synced: %', r; END IF;
  RAISE NOTICE 'PASS old carton size: web refused, synced sale takes 20 pieces';
END $$;
ROLLBACK;
