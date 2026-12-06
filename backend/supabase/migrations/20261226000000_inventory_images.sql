-- Replace a product's ordered photo set as one tenant-scoped transaction.
-- Photos are tombstoned rather than physically deleted so sync can propagate removals.

CREATE OR REPLACE FUNCTION public.pos_replace_product_images(
  p_customer uuid,
  p_product_id text,
  p_actor_id text,
  p_images jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_image jsonb;
  v_image_id text;
  v_image_data text;
  v_order integer;
  v_created_at timestamptz;
  v_now timestamptz := clock_timestamp();
  v_ids text[] := ARRAY[]::text[];
  v_count integer;
  v_result jsonb;
  v_locked_product text;
BEGIN
  IF p_customer IS NULL OR p_actor_id IS NULL
     OR COALESCE(btrim(p_product_id), '') = ''
     OR p_images IS NULL OR jsonb_typeof(p_images) <> 'array' THEN
    RAISE EXCEPTION 'Invalid product image request.';
  END IF;

  v_count := jsonb_array_length(p_images);
  IF v_count > 5 THEN
    RAISE EXCEPTION 'A product can have no more than five images.';
  END IF;

  PERFORM public.pos_require_feature(p_customer, p_actor_id, 'inventory');

  SELECT p.id
  INTO v_locked_product
  FROM public.pos_products p
  WHERE p.customer_id = p_customer
    AND p.id = p_product_id
    AND p.deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Product not found.';
  END IF;

  FOR v_image, v_order IN
    SELECT value, (ordinality - 1)::integer
    FROM jsonb_array_elements(p_images) WITH ORDINALITY
  LOOP
    v_image_id := NULLIF(btrim(v_image->>'image_id'), '');
    v_image_data := COALESCE(v_image->>'image_data', '');
    IF v_image_id IS NULL OR v_image_id = ANY(v_ids) THEN
      RAISE EXCEPTION 'Image ids must be non-empty and unique.';
    END IF;
    IF COALESCE((v_image->>'sort_order')::integer, -1) <> v_order THEN
      RAISE EXCEPTION 'Image order must be contiguous from zero.';
    END IF;
    IF length(v_image_data) = 0 OR length(v_image_data) > 194560
       OR (length(v_image_data) % 4) <> 0
       OR v_image_data !~ '^[A-Za-z0-9+/]+={0,2}$' THEN
      RAISE EXCEPTION 'Product image data is invalid or too large.';
    END IF;
    v_ids := array_append(v_ids, v_image_id);
  END LOOP;

  UPDATE public.product_images
  SET image_data = NULL,
      deleted_at = v_now,
      updated_at = v_now,
      received_at = v_now
  WHERE customer_id = p_customer
    AND product_id = p_product_id
    AND deleted_at IS NULL
    AND NOT (image_id = ANY(v_ids));

  FOR v_image, v_order IN
    SELECT value, (ordinality - 1)::integer
    FROM jsonb_array_elements(p_images) WITH ORDINALITY
  LOOP
    v_image_id := btrim(v_image->>'image_id');
    v_image_data := v_image->>'image_data';
    v_created_at := COALESCE(
      NULLIF(v_image->>'created_at', '')::timestamptz,
      v_now
    );

    INSERT INTO public.product_images (
      customer_id, product_id, image_id, sort_order, image_data,
      created_at, updated_at, deleted_at, received_at
    ) VALUES (
      p_customer, p_product_id, v_image_id, v_order, v_image_data,
      v_created_at, v_now, NULL, v_now
    )
    ON CONFLICT (customer_id, product_id, image_id) DO UPDATE SET
      sort_order = EXCLUDED.sort_order,
      image_data = EXCLUDED.image_data,
      updated_at = EXCLUDED.updated_at,
      deleted_at = NULL,
      received_at = EXCLUDED.received_at;
  END LOOP;

  UPDATE public.pos_products
  SET image_id = CASE WHEN v_count = 0 THEN NULL ELSE v_ids[1] END,
      updated_at = v_now
  WHERE customer_id = p_customer AND id = p_product_id;

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'product_id', pi.product_id,
        'image_id', pi.image_id,
        'sort_order', pi.sort_order,
        'image_data', pi.image_data,
        'created_at', pi.created_at,
        'updated_at', pi.updated_at
      )
      ORDER BY pi.sort_order ASC
    ),
    '[]'::jsonb
  )
  INTO v_result
  FROM public.product_images pi
  WHERE pi.customer_id = p_customer
    AND pi.product_id = p_product_id
    AND pi.deleted_at IS NULL;

  RETURN COALESCE(v_result, '[]'::jsonb);
END;
$$;

REVOKE ALL ON FUNCTION public.pos_replace_product_images(uuid, text, text, jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_replace_product_images(uuid, text, text, jsonb)
  TO service_role, postgres;
