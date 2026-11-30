-- Inventory-aware cloud sale creation. The public signature is unchanged.
-- The authorized base still owns receipt/shift/payment/audit behavior; this
-- wrapper adds store validation, original-store snapshots, and atomic stock
-- movements in the same transaction.

ALTER FUNCTION public.pos_create_sale(
  uuid, text, text, text, text, jsonb, text, bigint, bigint, text, text)
  RENAME TO pos_create_sale_authorized_base;

CREATE OR REPLACE FUNCTION public.pos_inventory_status_for_sale(
  p_customer uuid,
  p_sale_id  text
)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN NOT EXISTS (
      SELECT 1 FROM public.sales
      WHERE customer_id = p_customer AND id = p_sale_id
    ) THEN NULL
    WHEN NOT EXISTS (
      SELECT 1 FROM public.sale_items
      WHERE customer_id = p_customer AND sale_id = p_sale_id
        AND stock_store_id IS NOT NULL
    ) THEN 'MANUAL'
    WHEN EXISTS (
      SELECT 1 FROM public.stock_movements m
      WHERE m.customer_id = p_customer AND m.sale_id = p_sale_id
        AND m.status = 'REJECTED'
    ) THEN 'CONFLICT'
    WHEN (
      SELECT count(*) FROM public.sale_items si
      WHERE si.customer_id = p_customer AND si.sale_id = p_sale_id
        AND si.stock_store_id IS NOT NULL
    ) <> (
      SELECT count(*) FROM public.stock_movements m
      WHERE m.customer_id = p_customer AND m.sale_id = p_sale_id
        AND m.kind = 'SALE_DEDUCTION' AND m.status = 'APPLIED'
    ) THEN 'UNRECONCILED'
    ELSE 'APPLIED'
  END;
$$;

CREATE OR REPLACE FUNCTION public.pos_create_sale(
  p_customer      uuid,
  p_cashier       text,
  p_device        text,
  p_shift_id      text,
  p_receipt       text,
  p_items         jsonb,
  p_payment       text,
  p_discount      bigint,
  p_amount_paid   bigint,
  p_customer_name text DEFAULT NULL::text,
  p_sale_id       text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  item jsonb;
  base_result jsonb;
  movement_result jsonb;
  sale_record record;
  store_record record;
  product_record record;
  inventory_record record;
  v_item_id text;
  v_product_id text;
  v_store_id text;
  v_quantity numeric;
  v_price numeric;
  v_seen text[] := '{}';
  v_conflicts text[] := '{}';
  v_inventory_status text;
  v_has_inventory boolean := false;
  v_sync boolean := COALESCE(current_setting('pos.inventory_sync', true), '') = 'on';
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_cashier, 'pos');
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));

  -- Replays answer from durable cloud state before validating the retried body.
  -- This preserves old manual/historical sale compatibility and makes a lost
  -- acknowledgement safe even if the client no longer has the original items.
  IF p_sale_id IS NOT NULL AND btrim(p_sale_id) <> '' THEN
    SELECT * INTO sale_record FROM public.sales
    WHERE customer_id = p_customer AND id = p_sale_id
    FOR UPDATE;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'id', sale_record.id,
        'receipt_number', sale_record.receipt_number,
        'subtotal_minor_units', sale_record.subtotal_minor_units,
        'total_minor_units', sale_record.total_minor_units,
        'amount_paid_minor_units', sale_record.amount_paid_minor_units,
        'change_minor_units', sale_record.change_minor_units,
        'duplicate', true,
        'inventory_status', public.pos_inventory_status_for_sale(
          p_customer, sale_record.id),
        'conflict_ids', COALESCE((
          SELECT jsonb_agg(m.id ORDER BY m.created_at, m.id)
          FROM public.stock_movements m
          WHERE m.customer_id = p_customer AND m.sale_id = sale_record.id
            AND m.status = 'REJECTED'
        ), '[]'::jsonb));
    END IF;
  END IF;

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array'
     OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'Sale items must be a non-empty JSON array.';
  END IF;

  -- Validate all inventory references before the base writes the sale. Missing
  -- master data is deferred by sync; a warehouse/inactive association is a
  -- permanent refusal. The movement helper rechecks under locks atomically.
  FOR item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    IF jsonb_typeof(item) <> 'object' THEN
      RAISE EXCEPTION 'Every sale line must be an object.';
    END IF;
    v_item_id := NULLIF(btrim(item->>'id'), '');
    v_product_id := NULLIF(btrim(item->>'product_id'), '');
    v_store_id := NULLIF(btrim(item->>'stock_store_id'), '');
    IF v_item_id IS NULL THEN
      RAISE EXCEPTION 'Every sale line requires an id.';
    END IF;
    IF v_item_id = ANY(v_seen) THEN
      RAISE EXCEPTION 'Duplicate sale line id: %.', v_item_id;
    END IF;
    v_seen := array_append(v_seen, v_item_id);
    IF v_product_id IS NULL THEN
      RAISE EXCEPTION 'Every sale line requires a product id.';
    END IF;

    IF v_product_id = 'MANUAL' THEN
      IF v_store_id IS NOT NULL THEN
        RAISE EXCEPTION 'Manual sale lines cannot select an inventory store.';
      END IF;
      CONTINUE;
    END IF;

    IF v_store_id IS NULL THEN
      -- Old offline sale rows predate stock_store_id. Sync preserves those rows
      -- as inventory-free history; a new direct inventory sale must select a
      -- store explicitly. This is not inferred from product id or store name.
      IF NOT v_sync THEN
        RAISE EXCEPTION 'INVENTORY_STORE_REQUIRED: inventory-linked line % requires its original store.', v_item_id;
      END IF;
      CONTINUE;
    END IF;
    IF NULLIF(btrim(item->>'product_name_snapshot'), '') IS NULL
       OR NULLIF(btrim(item->>'quantity_text'), '') IS NULL THEN
      RAISE EXCEPTION 'Inventory-linked line % requires name and unit snapshots.', v_item_id;
    END IF;
    IF jsonb_typeof(item->'billing_quantity_milliunits') <> 'number' THEN
      RAISE EXCEPTION 'INVALID_INVENTORY_QUANTITY: line % requires a numeric quantity.', v_item_id;
    END IF;
    v_quantity := (item->>'billing_quantity_milliunits')::numeric;
    IF v_quantity <= 0 OR v_quantity <> trunc(v_quantity)
       OR v_quantity > 9223372036854775807 THEN
      RAISE EXCEPTION 'INVALID_INVENTORY_QUANTITY: line % requires a positive whole number.', v_item_id;
    END IF;
    v_price := COALESCE((item->>'unit_price_snapshot_minor_units')::numeric, -1);
    IF v_price < 0 OR v_price <> trunc(v_price)
       OR v_price > 9223372036854775807 THEN
      RAISE EXCEPTION 'Invalid negotiated price snapshot on line %.', v_item_id;
    END IF;

    SELECT * INTO store_record FROM public.stores
    WHERE customer_id = p_customer AND id = v_store_id
    FOR SHARE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: store has not landed yet.';
    END IF;
    IF store_record.deleted_at IS NOT NULL
       OR NOT store_record.pos_direct_deduction THEN
      RAISE EXCEPTION 'INVENTORY_STORE_NOT_DIRECT: store is not eligible for direct POS deduction.';
    END IF;

    SELECT * INTO product_record FROM public.pos_products
    WHERE customer_id = p_customer AND id = v_product_id
    FOR SHARE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: product has not landed yet.';
    END IF;
    IF product_record.is_active IS DISTINCT FROM 1 THEN
      RAISE EXCEPTION 'INVENTORY_PRODUCT_INACTIVE: product is not active.';
    END IF;

    -- This is an existence/dependency check only. The movement helper
    -- acquires the shared stock-sequence lock and then locks/revalidates the
    -- stock row before deduction. Taking FOR SHARE here would invert that lock
    -- order against owner physical reconciliation and could deadlock.
    SELECT * INTO inventory_record FROM public.store_inventory
    WHERE customer_id = p_customer
      AND store_id = v_store_id AND product_id = v_product_id
      AND deleted_at IS NULL;
    IF NOT FOUND AND NOT EXISTS (
      SELECT 1 FROM public.store_inventory
      WHERE customer_id = p_customer
        AND store_id = v_store_id AND product_id = v_product_id
    ) THEN
      RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: store/product stock has not landed yet.';
    END IF;
    v_has_inventory := true;
  END LOOP;

  base_result := public.pos_create_sale_authorized_base(
    p_customer, p_cashier, p_device, p_shift_id, p_receipt, p_items,
    p_payment, p_discount, p_amount_paid, p_customer_name, p_sale_id);

  IF COALESCE((base_result->>'duplicate')::boolean, false) THEN
    base_result := base_result || jsonb_build_object(
      'inventory_status', public.pos_inventory_status_for_sale(
        p_customer, base_result->>'id'));
    RETURN base_result;
  END IF;

  FOR item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    v_product_id := NULLIF(btrim(item->>'product_id'), '');
    v_store_id := NULLIF(btrim(item->>'stock_store_id'), '');
    IF v_product_id = 'MANUAL' OR v_store_id IS NULL THEN
      CONTINUE;
    END IF;
    v_item_id := item->>'id';
    UPDATE public.sale_items
    SET stock_store_id = v_store_id
    WHERE customer_id = p_customer
      AND sale_id = base_result->>'id' AND id = v_item_id
      AND stock_store_id IS NULL;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Inventory sale line % was not persisted.', v_item_id;
    END IF;

    movement_result := public.pos_apply_stock_movement(
      p_customer, base_result->>'id', v_item_id, 'SALE_DEDUCTION', p_cashier,
      (SELECT created_at FROM public.sales
       WHERE customer_id = p_customer AND id = base_result->>'id'));
    IF movement_result->>'status' = 'CONFLICT' THEN
      v_conflicts := array_append(v_conflicts, movement_result->>'conflict_id');
    END IF;
  END LOOP;

  v_inventory_status := CASE
    WHEN NOT v_has_inventory THEN 'MANUAL'
    WHEN cardinality(v_conflicts) > 0 THEN 'CONFLICT'
    ELSE 'APPLIED'
  END;
  RETURN base_result || jsonb_build_object(
    'inventory_status', v_inventory_status,
    'conflict_ids', to_jsonb(v_conflicts));
END;
$$;

REVOKE ALL ON FUNCTION public.pos_inventory_status_for_sale(uuid, text)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.pos_create_sale(
  uuid, text, text, text, text, jsonb, text, bigint, bigint, text, text)
  FROM PUBLIC, anon, authenticated, postgres;
GRANT EXECUTE ON FUNCTION public.pos_inventory_status_for_sale(uuid, text)
  TO service_role, postgres;
GRANT EXECUTE ON FUNCTION public.pos_create_sale(
  uuid, text, text, text, text, jsonb, text, bigint, bigint, text, text)
  TO service_role, postgres;
