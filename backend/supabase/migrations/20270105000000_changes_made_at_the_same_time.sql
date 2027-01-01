-- Two people working at once, or one press sent twice, no longer lose or stop
-- each other's work. Plus what the web app lost, allowed or did by halves.

CREATE FUNCTION public.pos_patch_function(p_name text, p_old text, p_new text) RETURNS void
    LANGUAGE plpgsql SET search_path TO ''
    AS $$
DECLARE
  v text := pg_catalog.pg_get_functiondef(p_name::regprocedure);
BEGIN
  IF length(v) - length(replace(v, p_old, '')) <> length(p_old) THEN
    RAISE EXCEPTION '% is not the expected version: %', p_name, p_old;
  END IF;
  EXECUTE replace(v, p_old, p_new);
END $$;
REVOKE ALL ON FUNCTION public.pos_patch_function(text, text, text) FROM PUBLIC;

-- A new item made in the browser keeps its workers price.
DO $do$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.pos_create_inventory_product(uuid,text,jsonb,text,bigint,bigint)',
    'public.pos_create_inventory_product_multi(uuid,text,jsonb,jsonb)'] LOOP
    PERFORM public.pos_patch_function(f,
      'selling_price_minor_units, bought_price_minor_units, discount_price_minor_units,',
      'selling_price_minor_units, bought_price_minor_units, discount_price_minor_units, workers_price_minor_units,');
    PERFORM public.pos_patch_function(f,
      'v_sell, v_buy, v_discount,',
      'v_sell, v_buy, v_discount, GREATEST(COALESCE((p_product->>''workers_price_minor_units'')::bigint, 0), 0),');
  END LOOP;
END $do$;

-- The browser saves a whole faktur: it may not undo what someone else changed
-- since it was opened, nor bring a cancelled one back. A phone's save is
-- merged instead (pos_faktur_merge). The very same save sent again is fine.
SELECT public.pos_patch_function(
  'public.pos_bulk_order_save_core(uuid,text,jsonb,boolean)',
  $old$  v_before := public.pos_bulk_order_reserved(p_customer, v_id);
  -- A release stays$old$,
  $new$  IF NOT p_from_sync THEN
    IF v_existing.status = 'CANCELLED' THEN
      RAISE EXCEPTION 'This faktur was cancelled.';
    END IF;
    -- A browser keeps time in milliseconds.
    IF date_trunc('milliseconds', v_existing.updated_at)
         <> date_trunc('milliseconds', NULLIF(v_bo->>'based_on', '')::timestamptz)
       AND date_trunc('milliseconds', v_existing.updated_at)
         <> date_trunc('milliseconds', v_updated_at) THEN
      RAISE EXCEPTION 'Someone else changed this faktur meanwhile. Open it again and make your change there.';
    END IF;
  END IF;
  v_before := public.pos_bulk_order_reserved(p_customer, v_id);
  -- A release stays$new$);
SELECT public.pos_patch_function(
  'public.pos_bulk_order_pay_core(uuid,text,jsonb,boolean)',
  $old$    IF NOT p_from_sync AND v_amount > (v_totals->>'balance')::bigint THEN$old$,
  $new$    IF NOT p_from_sync AND v_order.status = 'CANCELLED' THEN
      RAISE EXCEPTION 'This faktur was cancelled.';
    END IF;
    IF NOT p_from_sync AND v_amount > (v_totals->>'balance')::bigint THEN$new$);

-- Giving from one list on two screens adds up. A screen says what the line
-- had when it was opened ("was"); an old web app does not, and sets the total.
DO $do$
DECLARE f text := 'public.pos_give_picklist_items(uuid,text,text,jsonb)';
BEGIN
  PERFORM public.pos_patch_function(f,
    $old$    SELECT x.id, x.taken_qty
    FROM pg_catalog.jsonb_to_recordset(p_items) AS x(id text, taken_qty int)$old$,
    $new$    SELECT x.id, x.taken_qty, x.was, x.qty_scale
    FROM pg_catalog.jsonb_to_recordset(p_items)
      AS x(id text, taken_qty int, was int, qty_scale int)$new$);
  PERFORM public.pos_patch_function(f,
    $old$    CONTINUE WHEN NOT FOUND;
$old$,
    $new$    CONTINUE WHEN NOT FOUND;
    IF v_give.was IS NOT NULL THEN
      IF v_give.qty_scale <> v_item.qty_scale THEN
        RAISE EXCEPTION 'This list changed meanwhile. Open it again.';
      END IF;
      v_give.taken_qty := v_item.taken_qty + v_give.taken_qty - v_give.was;
    END IF;
$new$);
END $do$;

-- A phone's give says how much it gave. The ids keep one sent twice from
-- counting twice.
ALTER TABLE public.picklist_items ADD COLUMN give_ids text[] NOT NULL DEFAULT '{}';

CREATE FUNCTION public.pos_add_give(p_customer uuid, p_id text, p_payload jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path TO '' AS $$
DECLARE
  v_new   jsonb := p_payload->'picklist_item';
  v_give  jsonb := p_payload->'give';
  v_old   public.picklist_items%ROWTYPE;
  v_qty   bigint := (v_give->>'qty')::bigint;
  v_undone bigint := GREATEST(COALESCE((v_give->>'undone')::bigint, 0), 0);
  v_asked bigint := COALESCE((v_new->>'requested_qty')::bigint, 0);
  v_up    int;  -- what one of the message, and of the row, is in the finer scale
  v_row_up int;
BEGIN
  SELECT * INTO v_old FROM public.picklist_items
  WHERE customer_id = p_customer AND id = p_id;
  IF NOT FOUND OR v_qty IS NULL THEN RETURN v_new; END IF;
  v_up := GREATEST(v_old.qty_scale / COALESCE((v_new->>'qty_scale')::int, 1), 1);
  v_row_up := GREATEST(COALESCE((v_new->>'qty_scale')::int, 1) / v_old.qty_scale, 1);
  IF v_give->>'id' = ANY (v_old.give_ids) THEN
    v_qty := 0;
    v_undone := 0;
  END IF;
  RETURN v_new || jsonb_build_object(
    'qty_scale', COALESCE((v_new->>'qty_scale')::int, 1) * v_up,
    'requested_qty', v_asked * v_up,
    'taken_qty', GREATEST(0, LEAST(
      v_old.taken_qty::bigint * v_row_up + v_qty * v_up,
      GREATEST(v_asked * v_up, v_old.requested_qty::bigint * v_row_up))),
    'undone_qty', COALESCE(v_old.undone_qty, 0)::bigint * v_row_up + v_undone * v_up,
    'updated_at', GREATEST(COALESCE((v_new->>'updated_at')::timestamptz, now()),
      v_old.updated_at + interval '1 microsecond'));
END $$;
REVOKE ALL ON FUNCTION public.pos_add_give(uuid, text, jsonb) FROM PUBLIC, anon, authenticated;

-- Who may give is asked about what the line will say, not about what the
-- message says it has. A plain line stays one, whatever the message calls it.
SELECT public.pos_patch_function(
  'public.pos_sync_require(uuid,text,text,text,jsonb)',
  $old$    d := p_payload->'picklist_item';
$old$,
  $new$    d := CASE WHEN p_payload ? 'give'
      THEN public.pos_add_give(p_customer, p_id, p_payload)
      ELSE p_payload->'picklist_item' END;
$new$);
SELECT public.pos_patch_function(
  'public.pos_sync_require(uuid,text,text,text,jsonb)',
  $old$       AND COALESCE(o.pickup_milliunits, 0) = 0
       AND COALESCE((d->>'pickup_milliunits')::bigint, 0) = 0
$old$,
  $new$       AND COALESCE(CASE WHEN o.id IS NULL THEN (d->>'pickup_milliunits')::bigint
         ELSE o.pickup_milliunits END, 0) = 0
$new$);

DO $do$
DECLARE f text := 'public.pos_sync_apply_inventory_base(uuid,integer,text)';
BEGIN
  PERFORM public.pos_patch_function(f,
    $old$          RAISE EXCEPTION 'Picklist item payload is missing.';
        END IF;
$old$,
    $new$          RAISE EXCEPTION 'Picklist item payload is missing.';
        END IF;
        IF rec.payload ? 'give' THEN
          pi := public.pos_add_give(p_customer, rec.entity_id, rec.payload);
        END IF;
$new$);
  PERFORM public.pos_patch_function(f,
    $old$           OR public.picklist_items.updated_at < EXCLUDED.updated_at;
$old$,
    $new$           OR public.picklist_items.updated_at < EXCLUDED.updated_at;
        IF rec.payload ? 'give' THEN
          UPDATE public.picklist_items
          SET give_ids = array_append(give_ids, rec.payload->'give'->>'id')
          WHERE customer_id = p_customer AND id = rec.entity_id
            AND NOT rec.payload->'give'->>'id' = ANY (give_ids);
        END IF;
$new$);

  -- Two phones without internet may both add "Sofa". The second one used to be
  -- refused, and with it every purchase and sale of that item. It now lands as
  -- "Sofa (2)", for the owner to rename or stop using. An item that is already
  -- here keeps its name instead, and takes the rest of the change.
  PERFORM public.pos_patch_function(f,
    $old$          RAISE EXCEPTION 'A saved name "%" already exists.', btrim(pr->>'name');
        END IF;
        v_audit_old := (SELECT to_jsonb(p) FROM public.pos_products p
          WHERE p.customer_id = p_customer AND p.id = rec.entity_id);$old$,
    $new$          pr := pr || jsonb_build_object('name', COALESCE(
            (SELECT p.name FROM public.pos_products p
              WHERE p.customer_id = p_customer AND p.id = rec.entity_id),
            (SELECT btrim(pr->>'name') || ' (' || n || ')'
              FROM generate_series(2, 1000) n
              WHERE NOT EXISTS (SELECT 1 FROM public.pos_products p
                WHERE p.customer_id = p_customer
                  AND lower(btrim(p.name)) = lower(btrim(pr->>'name') || ' (' || n || ')'))
              ORDER BY n LIMIT 1)));
        END IF;
        v_audit_old := (SELECT to_jsonb(p) FROM public.pos_products p
          WHERE p.customer_id = p_customer AND p.id = rec.entity_id);
        -- The same barcode twice: the id stands in, as on the device.
        IF v_audit_old IS NULL AND EXISTS (SELECT 1 FROM public.pos_products p
            WHERE p.customer_id = p_customer AND p.code = pr->>'code') THEN
          pr := pr || jsonb_build_object('code', rec.entity_id);
        END IF;$new$);
END $do$;

-- Goods of a ቀሪ እቃ sale given on one phone while another, that did not know,
-- took some of them off the sale. The list keeps what it says was given; what
-- came off the sale comes off the list at the end of the batch
-- (pos_take_off_warehouse).
SELECT public.pos_patch_function(
  'public.pos_merge_sale_list_item(uuid,text,jsonb)',
  $old$    IF v_old.id IS NOT NULL THEN
      RETURN v_new || jsonb_build_object($old$,
  $new$    IF v_old.pickup_milliunits > 0 AND NOT p_payload ? 'give'
       AND v_old_total > v_msg_total THEN
      RETURN v_new || jsonb_build_object(
        'requested_qty', v_old.requested_qty, 'qty_scale', v_old.qty_scale,
        'unit', v_old.unit, 'pickup_milliunits', v_old.pickup_milliunits,
        'line_total_minor_units', v_old.line_total_minor_units,
        'taken_qty', v_old_total - v_undone, 'undone_qty', v_undone,
        'deleted_at', v_old.deleted_at,
        'updated_at', GREATEST(v_at, v_old.updated_at + interval '1 microsecond'));
    END IF;
    IF v_old.id IS NOT NULL THEN
      RETURN v_new || jsonb_build_object($new$);

-- A customer deleted on one phone stays deleted when another phone, that did
-- not know, changes their number. A sale or faktur of them still brings them
-- back (pos_bring_customer_back).
SELECT public.pos_patch_function(
  'public.pos_sync_apply_inventory_base(uuid,integer,text)',
  $old$          updated_at = EXCLUDED.updated_at,
          deleted_at = EXCLUDED.deleted_at
        WHERE public.pos_customers.updated_at IS NULL$old$,
  $new$          updated_at = EXCLUDED.updated_at,
          deleted_at = COALESCE(EXCLUDED.deleted_at, public.pos_customers.deleted_at)
        WHERE public.pos_customers.updated_at IS NULL$new$);

-- The browser leaves several items of a faktur for later: all of them or none.
CREATE FUNCTION public.pos_bulk_order_take_all(p_customer uuid, p_actor text, p_takes jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $$
DECLARE v_take jsonb;
BEGIN
  FOR v_take IN SELECT jsonb_array_elements(p_takes) LOOP
    PERFORM public.pos_bulk_order_take_core(p_customer, p_actor,
      jsonb_build_object('bulk_order_take', v_take));
  END LOOP;
END $$;
REVOKE ALL ON FUNCTION public.pos_bulk_order_take_all(uuid, text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_take_all(uuid, text, jsonb) TO service_role;

DROP FUNCTION public.pos_patch_function(text, text, text);
