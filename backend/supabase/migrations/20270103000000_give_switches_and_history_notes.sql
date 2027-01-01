-- The two Give switches hold wherever goods are given: "Give from orders"
-- (warehouse_fill) for warehouse lists, "Give Faktur and Salesman goods"
-- (bulk_orders_take) for Salesman sales. "Make lists" alone gives nothing.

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

DO $do$
BEGIN
  PERFORM public.pos_patch_function('public.pos_give_picklist_items(uuid,text,text,jsonb)',
    $old$IF NOT public.pos_user_has_any_feature(
       p_customer, p_user, ARRAY['warehouse', 'warehouse_fill']) THEN
    PERFORM public.pos_require_feature(p_customer, p_user, 'warehouse_fill');
  END IF;$old$,
    $new$PERFORM public.pos_require_feature(p_customer, p_user, 'warehouse_fill');$new$);
  PERFORM public.pos_patch_function('public.pos_salesman_write(uuid,text,text,jsonb)',
    $old$ELSIF p_action = 'give_salesman_sale' THEN
    PERFORM public.pos_require_any_feature(p_customer, p_actor,
      ARRAY['warehouse', 'warehouse_fill', 'bulk_orders_take']);$old$,
    $new$ELSIF p_action = 'give_salesman_sale' THEN
    PERFORM public.pos_require_feature(p_customer, p_actor, 'bulk_orders_take');$new$);
  PERFORM public.pos_patch_function('public.pos_salesman_sync_row(uuid,text,text,text,jsonb)',
    $old$ELSIF v_step = 'give' THEN
    PERFORM public.pos_require_any_feature(p_customer, p_actor,
      ARRAY['warehouse', 'warehouse_fill', 'bulk_orders_take']);$old$,
    $new$ELSIF v_step = 'give' THEN
    PERFORM public.pos_require_feature(p_customer, p_actor, 'bulk_orders_take');$new$);
  -- By sync: more given (given plus undone goes up) is a Give.
  PERFORM public.pos_patch_function('public.pos_sync_require(uuid,text,text,text,jsonb)',
    $old$ELSIF p_entity = 'stock_operation' THEN$old$,
    $new$ELSIF p_entity = 'picklist_item' THEN
    d := p_payload->'picklist_item';
    SELECT * INTO o FROM public.picklist_items WHERE customer_id = p_customer AND id = p_id;
    IF (COALESCE((d->>'taken_qty')::numeric, 0) + COALESCE((d->>'undone_qty')::numeric, 0))
           * 1000 / COALESCE((d->>'qty_scale')::int, 1)
         > COALESCE((o.taken_qty + o.undone_qty)::numeric * 1000 / o.qty_scale, 0)
       -- ቀሪ እቃ lines are handed over under the ቀሪ እቃ rights.
       AND COALESCE(o.pickup_milliunits, 0) = 0
       AND COALESCE((d->>'pickup_milliunits')::bigint, 0) = 0
       AND NOT public.pos_edited_the_sale_of_list(p_customer, p_user, d->>'picklist_id', NULL) THEN
      PERFORM public.pos_require_action(p_customer, p_user, 'warehouse_fill');
    END IF;

  ELSIF p_entity = 'stock_operation' THEN$new$);
END $do$;

-- Money left on a faktur in history is only a note: no payment is taken on it
-- and it is not owed. A payment made before it went to history still arrives
-- from a phone that was offline.
DO $do$
BEGIN
  PERFORM public.pos_patch_function('public.pos_bulk_order_pay_core(uuid,text,jsonb,boolean)',
    $old$IF EXISTS (SELECT 1 FROM public.bulk_order_payments WHERE customer_id=p_customer AND id=v_id) THEN RETURN; END IF;$old$,
    $new$IF EXISTS (SELECT 1 FROM public.bulk_order_payments WHERE customer_id=p_customer AND id=v_id) THEN RETURN; END IF;
  IF v_kind = 'PAYMENT' AND v_order.archived_at IS NOT NULL AND v_created_at >= v_order.archived_at THEN
    RAISE EXCEPTION 'This faktur is in history: money left on it is only a note.';
  END IF;$new$);
  PERFORM public.pos_patch_function('public.pos_report_bulk_orders(uuid,timestamptz,timestamptz)',
    $old$(totals->>'balance')::bigint AS balance$old$,
    $new$CASE WHEN body->>'archived_at' IS NULL THEN (totals->>'balance')::bigint ELSE 0 END AS balance$new$);
END $do$;

DROP FUNCTION public.pos_patch_function(text,text,text);

-- A faktur's discount, and so its prices, is switched only while no money or
-- goods have moved on it, however the change arrives.
CREATE FUNCTION public.pos_bulk_order_keeps_prices() RETURNS trigger
    LANGUAGE plpgsql SET search_path TO ''
    AS $$
BEGIN
  IF OLD.status = 'CANCELLED' OR OLD.paid_step_at IS NOT NULL
     OR OLD.archived_at IS NOT NULL OR OLD.rest_moved_at IS NOT NULL
     OR EXISTS (SELECT 1 FROM public.bulk_order_takes
          WHERE customer_id = OLD.customer_id AND order_id = OLD.id)
     OR EXISTS (SELECT 1 FROM public.bulk_order_payments
          WHERE customer_id = OLD.customer_id AND order_id = OLD.id) THEN
    RAISE EXCEPTION 'This faktur has money or goods on it, so its prices stay.';
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.pos_bulk_order_keeps_prices() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER bulk_orders_keep_prices BEFORE UPDATE OF discount_on ON public.bulk_orders
    FOR EACH ROW WHEN (OLD.discount_on IS DISTINCT FROM NEW.discount_on)
    EXECUTE FUNCTION public.pos_bulk_order_keeps_prices();
