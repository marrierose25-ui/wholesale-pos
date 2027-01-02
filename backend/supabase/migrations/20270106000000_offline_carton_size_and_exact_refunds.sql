-- Work done offline, while another device changed how many pieces a carton
-- holds. Before, the server refused it, and the goods were missing in the stock.
-- A purchase keeps the size it was bought with, as a sale already does. Goods
-- that come back from ቀሪ እቃ come back in the size of today, as on the web.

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

SELECT public.pos_patch_function(
  'public.pos_sync_apply_inventory_base(uuid,integer,text)',
  '        PERFORM public.pos_purchase_edit_core(',
  $new$        PERFORM pg_catalog.set_config('pos.synced_sale', '1', true);
        PERFORM public.pos_purchase_edit_core($new$);
SELECT public.pos_patch_function(
  'public.pos_sync_apply_inventory_base(uuid,integer,text)',
  '        PERFORM public.pos_apply_direct_purchase(',
  $new$        PERFORM pg_catalog.set_config('pos.synced_sale', '1', true);
        PERFORM public.pos_apply_direct_purchase($new$);

SELECT public.pos_patch_function(
  'public.pos_apply_direct_purchase(uuid,text,jsonb,text)',
  'IF v_factors IS NOT NULL AND NOT (v_factor = ANY(v_factors)) THEN',
  $new$IF v_factors IS NOT NULL AND NOT (v_factor = ANY(v_factors))
         AND NOT (v_factor > 0 AND COALESCE(
           pg_catalog.current_setting('pos.synced_sale', true), '') = '1') THEN$new$);

SELECT public.pos_patch_function(
  'public.pos_purchase_edit_base(uuid,text,jsonb)',
  '    IF v_factor IS NULL OR v_factor <= 0 THEN',
  $new$    IF COALESCE(pg_catalog.current_setting('pos.synced_sale', true), '') = '1' THEN
      v_factor := COALESCE(
        NULLIF(v_line->>'unit_factor_milliunits', '')::bigint, v_factor);
    END IF;
    IF v_factor IS NULL OR v_factor <= 0 THEN$new$);

-- The movements of one cancellation, in the size of today. Two lines of one
-- item share its amount, so the parts always make the whole.
CREATE FUNCTION public.pos_returned_in_size_now(p_customer uuid, p_payload jsonb) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
    AS $$
  WITH m AS (
    SELECT x.value, x.ord, x.value->>'product_id' AS product,
           sum((x.value->>'quantity_milliunits')::bigint)
             OVER (PARTITION BY x.value->>'product_id' ORDER BY x.ord) AS upto,
           (x.value->>'quantity_milliunits')::bigint AS qty,
           sum((x.value->>'quantity_milliunits')::bigint)
             OVER (PARTITION BY x.value->>'product_id') AS sent
    FROM jsonb_array_elements(COALESCE(p_payload->'stock_movements', '[]'::jsonb))
      WITH ORDINALITY AS x(value, ord)),
  c AS (
    SELECT si.product_id AS product,
           sum(public.pos_stock_qty_now(p_customer, si.product_id, si.quantity_text,
             COALESCE(si.unit_factor_milliunits, 1000), k.quantity_milliunits))::bigint AS today
    FROM public.sale_pickups f
    JOIN public.sale_pickups k ON k.customer_id = f.customer_id
      AND k.sale_id = f.sale_id AND k.kind = 'CANCEL' AND k.created_at = f.created_at
    JOIN public.sale_items si ON si.customer_id = k.customer_id AND si.id = k.sale_item_id
    WHERE f.customer_id = p_customer
      AND f.id = p_payload->'stock_operation'->>'source_id'
    GROUP BY si.product_id)
  SELECT p_payload || jsonb_build_object('stock_movements', COALESCE(jsonb_agg(
    CASE WHEN c.today > 0 AND m.sent > 0
      THEN m.value || jsonb_build_object('quantity_milliunits', COALESCE(
        -- Sent again: what is in the stock already.
        (SELECT s.quantity_milliunits FROM public.stock_movements s
          WHERE s.customer_id = p_customer AND s.id = m.value->>'id'),
        public.pos_rescale_milliunits(m.upto::bigint, m.sent::bigint, c.today)
          - public.pos_rescale_milliunits((m.upto - m.qty)::bigint, m.sent::bigint, c.today)),
        -- The goods are worth what they were.
        'unit_cost_mm', public.pos_rescale_milliunits(
          (m.value->>'unit_cost_mm')::bigint, c.today, m.sent::bigint))
      ELSE m.value END ORDER BY m.ord), '[]'::jsonb))
  FROM m LEFT JOIN c USING (product);
$$;
REVOKE ALL ON FUNCTION public.pos_returned_in_size_now(uuid, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_returned_in_size_now(uuid, jsonb) TO service_role;

SELECT public.pos_patch_function(
  'public.pos_sync_apply_inventory_base(uuid,integer,text)',
  '          PERFORM public.pos_pickup_return_check(',
  $new$          rec.payload := public.pos_returned_in_size_now(p_customer, rec.payload);
          PERFORM public.pos_pickup_return_check($new$);

-- Money back for a cancelled part is what was left less what is left now, as a
-- faktur does it. Three times a third of 100.00 was 99.99 before.
SELECT public.pos_patch_function(
  'public.pos_pickup_cancel_core(uuid,text,text,jsonb,text,text,text,bigint)',
  $old$    v_count := v_count + 1;
  END LOOP;
  IF v_count = 0 THEN$old$,
  $new$    v_shares := COALESCE(v_shares, '{}'::jsonb) || jsonb_build_object(v_item_id, (
      SELECT public.pos_rescale_milliunits(x.revenue, v_ordered, x.before)
        - public.pos_rescale_milliunits(x.revenue, v_ordered, x.before - v_qty)
      FROM (SELECT (v_selected->-1->>'revenue')::bigint AS revenue,
        v_ordered - COALESCE((SELECT SUM(k.quantity_milliunits)
          FROM public.sale_pickups k WHERE k.customer_id = p_customer
            AND k.sale_item_id = v_item_id AND k.kind = 'CANCEL'), 0)::bigint AS before) x));
    v_count := v_count + 1;
  END LOOP;
  IF v_count = 0 THEN$new$);
DO $do$
DECLARE
  f CONSTANT text := 'public.pos_pickup_cancel_core(uuid,text,text,jsonb,text,text,text,bigint)';
  v text := pg_get_functiondef(f::regprocedure);
  a int := strpos(v, '  -- Pass 2: the cancelled quantity');
  b int := strpos(v, '  SELECT COALESCE(SUM((v_shares->>');
BEGIN
  IF a = 0 OR b < a THEN RAISE EXCEPTION '% is not the expected version', f; END IF;
  EXECUTE left(v, a - 1) || substr(v, b);
END $do$;

-- A faktur that was refused and then accepted when it was sent again brings the
-- rest of the same press back too: its goods stayed out of the stock.
SELECT public.pos_patch_function(
  'public.pos_send_again()',
  $old$    WHERE customer_id = NEW.customer_id AND order_id = NEW.entity_id;
  ELSIF NEW.entity_type = 'bulk_order_reserve'$old$,
  $new$    WHERE customer_id = NEW.customer_id AND order_id = NEW.entity_id;
    IF NEW.apply_status = 'APPLIED' THEN
      UPDATE public.sync_mirror m
      SET apply_status = 'PENDING', apply_error = NULL, applied_at = NULL, received_at = now()
      WHERE m.customer_id = NEW.customer_id AND m.device_id = NEW.device_id
        AND m.apply_status = 'REJECTED'
        AND m.entity_type IN ('bulk_order_reserve', 'bulk_order_cancel', 'bulk_order_payment')
        AND COALESCE(m.payload->>'order_id', m.payload->m.entity_type->>'order_id') = NEW.entity_id
        AND (COALESCE(m.payload->'stock_operation', m.payload->m.entity_type)->>'created_at')::timestamptz
          >= (NEW.payload->'bulk_order'->>'updated_at')::timestamptz;
    END IF;
  ELSIF NEW.entity_type = 'bulk_order_reserve'$new$);

DROP FUNCTION public.pos_patch_function(text, text, text);
