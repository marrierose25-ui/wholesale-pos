-- Inventory reference hardening: safe cloud paging and atomic set-on-hand.
-- Additive only. This file is not applied to any database by this change.

CREATE OR REPLACE FUNCTION public.pos_list_inventory_page(
  p_customer uuid, p_store_id text, p_limit integer, p_cursor text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_cursor jsonb;
  v_cursor_code text;
  v_cursor_id text;
  v_result jsonb;
BEGIN
  IF p_customer IS NULL OR p_limit IS NULL OR p_limit < 1 OR p_limit > 200 THEN
    RAISE EXCEPTION 'Inventory page request is invalid.';
  END IF;
  IF p_cursor IS NOT NULL THEN
    IF length(p_cursor) > 2048 OR p_cursor !~ '^[0-9a-f]+$' THEN
      RAISE EXCEPTION 'Inventory page cursor is invalid.';
    END IF;
    v_cursor := convert_from(decode(p_cursor, 'hex'), 'UTF8')::jsonb;
    IF jsonb_typeof(v_cursor) <> 'array'
       OR jsonb_array_length(v_cursor) <> 2
       OR COALESCE(v_cursor->>0, '') = ''
       OR COALESCE(v_cursor->>1, '') = '' THEN
      RAISE EXCEPTION 'Inventory page cursor is invalid.';
    END IF;
    v_cursor_code := v_cursor->>0;
    v_cursor_id := v_cursor->>1;
  END IF;

  WITH product_page AS MATERIALIZED (
    SELECT p.*
    FROM public.pos_products p
    WHERE p.customer_id = p_customer
      AND p.deleted_at IS NULL
      AND (p_store_id IS NULL OR EXISTS (
        SELECT 1
        FROM public.store_inventory filter_si
        WHERE filter_si.customer_id = p_customer
          AND filter_si.product_id = p.id
          AND filter_si.store_id = p_store_id
          AND filter_si.deleted_at IS NULL
      ))
      AND (
        v_cursor_code IS NULL
        OR COALESCE(p.code, p.id) COLLATE "C" < v_cursor_code COLLATE "C"
        OR (
          COALESCE(p.code, p.id) COLLATE "C" = v_cursor_code COLLATE "C"
          AND p.id COLLATE "C" < v_cursor_id COLLATE "C"
        )
      )
    ORDER BY COALESCE(p.code, p.id) COLLATE "C" DESC, p.id COLLATE "C" DESC
    LIMIT p_limit + 1
  ),
  visible AS MATERIALIZED (
    SELECT *
    FROM product_page
    ORDER BY COALESCE(code, id) COLLATE "C" DESC, id COLLATE "C" DESC
    LIMIT p_limit
  ),
  item_rows AS (
    SELECT
      p.id,
      COALESCE(p.code, p.id) AS cursor_code,
      to_jsonb(p) || jsonb_build_object('image_data', image.image_data) AS product,
      COALESCE(stock.stocks, '[]'::jsonb) AS stocks
    FROM visible p
    LEFT JOIN LATERAL (
      SELECT pi.image_data
      FROM public.product_images pi
      WHERE pi.customer_id = p_customer
        AND pi.product_id = p.id
        AND pi.deleted_at IS NULL
      ORDER BY pi.sort_order ASC, pi.image_id ASC
      LIMIT 1
    ) image ON true
    LEFT JOIN LATERAL (
      SELECT jsonb_agg(
        jsonb_build_object(
          'store_id', si.store_id,
          'store_name', s.name,
          'on_hand_milliunits', si.on_hand_milliunits,
          'reorder_milliunits', si.reorder_milliunits
        )
        ORDER BY s.name COLLATE "C" ASC, si.store_id COLLATE "C" ASC
      ) AS stocks
      FROM public.store_inventory si
      JOIN public.stores s
        ON s.customer_id = si.customer_id
       AND s.id = si.store_id
       AND s.deleted_at IS NULL
      WHERE si.customer_id = p_customer
        AND si.product_id = p.id
        AND si.deleted_at IS NULL
        AND (p_store_id IS NULL OR si.store_id = p_store_id)
    ) stock ON true
  ),
  last_visible AS (
    SELECT cursor_code, id
    FROM item_rows
    ORDER BY cursor_code COLLATE "C" DESC, id COLLATE "C" DESC
    OFFSET GREATEST(p_limit - 1, 0)
    LIMIT 1
  )
  SELECT jsonb_build_object(
    'items',
    COALESCE(
      jsonb_agg(
        jsonb_build_object('product', product, 'stocks', stocks)
        ORDER BY cursor_code COLLATE "C" DESC, id COLLATE "C" DESC
      ),
      '[]'::jsonb
    ),
    'next_cursor',
    CASE WHEN (SELECT count(*) FROM product_page) > p_limit THEN (
      SELECT encode(
        convert_to(jsonb_build_array(cursor_code, id)::text, 'UTF8'),
        'hex'
      ) FROM last_visible
    ) ELSE NULL END
  )
  INTO v_result
  FROM item_rows;

  RETURN COALESCE(
    v_result,
    jsonb_build_object('items', '[]'::jsonb, 'next_cursor', NULL)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.pos_list_inventory_page(uuid, text, integer, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_list_inventory_page(uuid, text, integer, text)
  TO service_role, postgres;

CREATE OR REPLACE FUNCTION public.pos_set_inventory_on_hand(
  p_customer uuid, p_store_id text, p_product_id text,
  p_new_on_hand bigint, p_actor_id text, p_reason text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_stock public.store_inventory%ROWTYPE;
  v_delta bigint;
  v_operation_id text;
  v_now timestamptz := clock_timestamp();
  v_payload jsonb;
  v_product jsonb;
  v_stocks jsonb;
BEGIN
  IF p_customer IS NULL OR p_actor_id IS NULL
     OR COALESCE(btrim(p_store_id), '') = ''
     OR COALESCE(btrim(p_product_id), '') = ''
     OR p_new_on_hand IS NULL OR p_new_on_hand < 0 THEN
    RAISE EXCEPTION 'Invalid inventory quantity request.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.pos_users u
    WHERE u.customer_id = p_customer AND u.id = p_actor_id
  ) THEN
    RAISE EXCEPTION 'Inventory actor is not a tenant user.';
  END IF;

  SELECT si.* INTO v_stock
  FROM public.store_inventory si
  WHERE si.customer_id = p_customer
    AND si.store_id = p_store_id
    AND si.product_id = p_product_id
    AND si.deleted_at IS NULL
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Store inventory row not found.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.stores s
    WHERE s.customer_id = p_customer AND s.id = p_store_id AND s.deleted_at IS NULL
  ) OR NOT EXISTS (
    SELECT 1 FROM public.pos_products p
    WHERE p.customer_id = p_customer AND p.id = p_product_id AND p.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Inventory product or store not found.';
  END IF;

  v_delta := p_new_on_hand - v_stock.on_hand_milliunits;
  IF v_delta <> 0 THEN
    v_operation_id := 'op:' || gen_random_uuid()::text;
    v_payload := jsonb_build_object(
      'stock_operation',
      jsonb_build_object(
        'id', v_operation_id, 'kind', 'ADJUSTMENT', 'status', 'POSTED',
        'store_id', p_store_id, 'to_store_id', NULL,
        'notes', NULLIF(left(btrim(COALESCE(p_reason, '')), 500), ''),
        'created_by', p_actor_id, 'created_at', v_now, 'posted_at', v_now
      ),
      'stock_movements',
      jsonb_build_array(
        jsonb_build_object(
          'id', v_operation_id || ':mv:0',
          'operation_id', v_operation_id,
          'kind', CASE WHEN v_delta > 0 THEN 'ADJUSTMENT_IN' ELSE 'ADJUSTMENT_OUT' END,
          'store_id', p_store_id,
          'product_id', p_product_id,
          'quantity_milliunits', abs(v_delta),
          'occurred_at', v_now, 'created_at', v_now
        )
      ),
      'stocktake_lines', '[]'::jsonb
    );
    PERFORM public.pos_apply_stock_operation(
      p_customer, v_operation_id, v_payload, p_actor_id
    );
  END IF;

  SELECT to_jsonb(p) INTO v_product
  FROM public.pos_products p
  WHERE p.customer_id = p_customer AND p.id = p_product_id;
  SELECT jsonb_agg(jsonb_build_object(
    'store_id', si.store_id, 'store_name', s.name,
    'on_hand_milliunits', si.on_hand_milliunits,
    'reorder_milliunits', si.reorder_milliunits
  ))
  INTO v_stocks
  FROM public.store_inventory si
  JOIN public.stores s
    ON s.customer_id = si.customer_id AND s.id = si.store_id
  WHERE si.customer_id = p_customer AND si.product_id = p_product_id
    AND si.store_id = p_store_id AND si.deleted_at IS NULL AND s.deleted_at IS NULL;

  RETURN jsonb_build_object(
    'product', v_product, 'stocks', COALESCE(v_stocks, '[]'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.pos_set_inventory_on_hand(uuid, text, text, bigint, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_set_inventory_on_hand(uuid, text, text, bigint, text, text)
  TO service_role, postgres;
