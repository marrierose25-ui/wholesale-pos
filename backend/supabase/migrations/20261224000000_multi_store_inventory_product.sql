-- Multi-store atomic product + opening stock for pos-api (web build).
-- The existing pos_create_inventory_product RPC only supports one store.
-- This new RPC accepts an array of store stocks and creates all in one transaction.
-- Mirrors the local createProductWithStockMulti which is fully atomic.

CREATE OR REPLACE FUNCTION public.pos_create_inventory_product_multi(
  p_customer      uuid,
  p_user          text,
  p_product       jsonb,
  p_store_stocks  jsonb
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_product_id text := COALESCE(NULLIF(p_product->>'id', ''), gen_random_uuid()::text);
  v_name       text := btrim(COALESCE(p_product->>'name', ''));
  v_unit       text := btrim(COALESCE(p_product->>'unit', ''));
  v_sell       bigint := COALESCE((p_product->>'selling_price_minor_units')::bigint, -1);
  v_buy        bigint := COALESCE((p_product->>'bought_price_minor_units')::bigint, 0);
  v_code       text;
  v_category   text := NULLIF(p_product->>'category', '');
  v_weight_text text := NULLIF(p_product->>'weight_text', '');
  v_desc_text  text := NULLIF(p_product->>'description_text', '');
  v_image_id   text := NULLIF(p_product->>'image_id', '');
  v_store_stock jsonb;
  v_inv_id     text;
  v_store_count integer := 0;
BEGIN
  IF v_name = '' THEN RAISE EXCEPTION 'A product name is required.'; END IF;
  IF v_unit = '' THEN RAISE EXCEPTION 'A unit is required.'; END IF;
  IF v_sell < 0 OR v_buy < 0 THEN RAISE EXCEPTION 'Prices cannot be negative.'; END IF;

  -- Validate all store stocks
  IF p_store_stocks IS NULL OR jsonb_typeof(p_store_stocks) <> 'array' THEN
    RAISE EXCEPTION 'store_stocks must be a non-empty array.';
  END IF;
  v_store_count := jsonb_array_length(p_store_stocks);
  IF v_store_count = 0 THEN
    RAISE EXCEPTION 'At least one store stock is required.';
  END IF;

  -- Validate each stock entry
  FOR v_store_stock IN SELECT * FROM jsonb_array_elements(p_store_stocks)
  LOOP
    IF (v_store_stock->>'store_id') IS NULL OR btrim(v_store_stock->>'store_id') = '' THEN
      RAISE EXCEPTION 'Each store stock must have a store_id.';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.stores
      WHERE customer_id = p_customer AND id = btrim(v_store_stock->>'store_id') AND deleted_at IS NULL
    ) THEN
      RAISE EXCEPTION 'Store "%" does not exist.', btrim(v_store_stock->>'store_id');
    END IF;
    IF (v_store_stock->>'on_hand_milliunits') IS NULL OR (v_store_stock->>'on_hand_milliunits')::bigint < 0 THEN
      RAISE EXCEPTION 'on_hand_milliunits must be non-negative.';
    END IF;
    IF (v_store_stock->>'reorder_milliunits') IS NULL OR (v_store_stock->>'reorder_milliunits')::bigint < 0 THEN
      RAISE EXCEPTION 'reorder_milliunits must be non-negative.';
    END IF;
  END LOOP;

  -- Check duplicate active product name
  IF EXISTS (
    SELECT 1 FROM public.pos_products
    WHERE customer_id = p_customer AND is_active = 1
      AND lower(btrim(name)) = lower(v_name)
  ) THEN
    RAISE EXCEPTION 'A product named "%" already exists.', v_name;
  END IF;

  -- Handle SKU/code
  v_code := NULLIF(btrim(COALESCE(p_product->>'code', '')), '');
  IF v_code IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.pos_products
    WHERE customer_id = p_customer AND code = v_code AND id <> v_product_id
  ) THEN
    v_code := v_product_id;
  END IF;
  IF v_code IS NULL THEN v_code := v_product_id; END IF;

  -- Create product
  INSERT INTO public.pos_products (
    id, customer_id, name, code, category, unit,
    selling_price_minor_units, bought_price_minor_units,
    weight_text, description_text, image_id,
    is_active, created_at, updated_at)
  VALUES (
    v_product_id, p_customer, v_name, v_code,
    v_category, v_unit,
    v_sell, v_buy,
    v_weight_text, v_desc_text, v_image_id,
    1, now(), now());

  -- Create all store_inventory rows atomically
  FOR v_store_stock IN SELECT * FROM jsonb_array_elements(p_store_stocks)
  LOOP
    v_inv_id := gen_random_uuid()::text;
    INSERT INTO public.store_inventory (
      id, customer_id, store_id, product_id,
      on_hand_milliunits, reorder_milliunits, created_at, updated_at)
    VALUES (
      v_inv_id, p_customer, btrim(v_store_stock->>'store_id'), v_product_id,
      (v_store_stock->>'on_hand_milliunits')::bigint,
      (v_store_stock->>'reorder_milliunits')::bigint,
      now(), now());
  END LOOP;

  RETURN jsonb_build_object('product_id', v_product_id, 'store_count', v_store_count);
END;
$$;
REVOKE ALL ON FUNCTION public.pos_create_inventory_product_multi(uuid, text, jsonb, jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_create_inventory_product_multi(uuid, text, jsonb, jsonb)
  TO service_role;