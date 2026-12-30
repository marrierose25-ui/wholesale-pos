-- Exact Warehouse quantities. Existing rows remain at scale 1.
ALTER TABLE public.picklist_items ADD COLUMN qty_scale integer NOT NULL DEFAULT 1 CHECK (qty_scale IN (1, 1000));
ALTER TABLE public.picklist_items ADD COLUMN undone_qty integer NOT NULL DEFAULT 0 CHECK (undone_qty >= 0);
ALTER TABLE public.sale_pickups DROP CONSTRAINT IF EXISTS sale_pickups_kind_check;
ALTER TABLE public.sale_pickups ADD CONSTRAINT sale_pickups_kind_check
  CHECK (kind IN ('PICKUP', 'UNDO_PICKUP', 'CANCEL'));
ALTER TABLE public.salesman_sales
  ADD COLUMN IF NOT EXISTS give_undone_at timestamptz,
  ADD COLUMN IF NOT EXISTS give_undone_by text;

CREATE OR REPLACE FUNCTION public.pos_pickup_used(p_customer uuid, p_sale_item text) RETURNS bigint
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO '' AS $$
  SELECT COALESCE(SUM(
    CASE kind
      WHEN 'UNDO_PICKUP' THEN -quantity_milliunits
      ELSE quantity_milliunits
    END
  ), 0)::bigint
  FROM public.sale_pickups
  WHERE customer_id = p_customer AND sale_item_id = p_sale_item;
$$;
-- The OUT shape changes, so recreate this function.
DROP FUNCTION public.pos_warehouse_ask(uuid,text,bigint);

CREATE FUNCTION public.pos_warehouse_ask(p_customer uuid, p_sale_item_id text, p_qty bigint,
  OUT qty integer, OUT unit text, OUT total bigint, OUT qty_scale integer) RETURNS record
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO '' AS $$
  SELECT CASE WHEN x.whole THEN (p_qty / x.factor)::integer
              WHEN x.base % 1000 = 0 OR x.base > 2147483000 THEN ((x.base + 999) / 1000)::integer
              ELSE x.base::integer END,
         CASE WHEN x.whole THEN NULLIF(btrim(substr(x.quantity_text,
                 NULLIF(strpos(x.quantity_text, ' '), 0))), '')
              ELSE public.pos_pack_smallest_unit(x.unit, x.pack_units_json) END,
         round(x.price::numeric * p_qty / x.factor)::bigint,
         CASE WHEN x.whole OR x.base % 1000 = 0 OR x.base > 2147483000 THEN 1 ELSE 1000 END
  FROM (SELECT si.quantity_text, si.unit_price_snapshot_minor_units AS price,
               p.unit, p.pack_units_json, COALESCE(si.unit_factor_milliunits, 1000) AS factor,
               p_qty % COALESCE(si.unit_factor_milliunits, 1000) = 0 AS whole,
               p_qty AS base
        FROM public.sale_items si LEFT JOIN public.pos_products p
          ON p.customer_id = si.customer_id AND p.id = si.product_id
        WHERE si.customer_id = p_customer AND si.id = p_sale_item_id) x;
$$;

CREATE OR REPLACE FUNCTION public.pos_fit_sale_lines(p_customer uuid, p_sale text, p_line text DEFAULT NULL) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_line record;
  v_row record;
  v_left bigint;
  v_want bigint;
BEGIN
  -- The open lists of a sale ask for what the sale holds and was not given yet.
  -- A ቀሪ እቃ sale keeps its goods in ቀሪ እቃ and guards them there.
  FOR v_line IN
    SELECT si.id, si.unit_price_snapshot_minor_units AS price,
           si.line_total_minor_units AS total,
           -- Part of it was given in the smallest unit: go on in that one.
           CASE WHEN g.small THEN CASE WHEN b.qty % 1000 = 0 OR b.qty > 2147483000 THEN (b.qty + 999) / 1000 ELSE b.qty END ELSE a.qty END AS qty,
           CASE WHEN g.small THEN g.unit ELSE a.unit END AS unit,
           CASE WHEN g.small THEN CASE WHEN b.qty % 1000 = 0 OR b.qty > 2147483000 THEN 1 ELSE 1000 END ELSE a.qty_scale END AS scale
    FROM public.sales s
    JOIN public.sale_items si ON si.customer_id = s.customer_id AND si.sale_id = s.id
    CROSS JOIN LATERAL (SELECT (si.billing_quantity_milliunits
      * COALESCE(si.unit_factor_milliunits, 1000) + 500) / 1000 AS qty) b
    CROSS JOIN LATERAL public.pos_warehouse_ask(p_customer, si.id, b.qty) a
    LEFT JOIN public.pos_products p ON p.customer_id = si.customer_id AND p.id = si.product_id
    CROSS JOIN LATERAL (
      SELECT u.unit, COALESCE(bool_and(pi.unit = u.unit), false) AS small
      FROM (SELECT public.pos_pack_smallest_unit(p.unit, p.pack_units_json) AS unit) u
      LEFT JOIN (public.picklists l
        JOIN public.picklist_items pi
          ON pi.customer_id = l.customer_id AND pi.picklist_id = l.id)
        ON l.customer_id = s.customer_id AND l.sale_id = s.id
       AND l.deleted_at IS NULL AND pi.deleted_at IS NULL AND pi.taken_qty > 0
       AND si.id = COALESCE(pi.sale_item_id,
             CASE WHEN pi.id LIKE 'auto:%' THEN substr(pi.id, 6) END)
      GROUP BY u.unit) g
    WHERE s.customer_id = p_customer AND s.id = p_sale AND NOT s.collect_later
      AND s.status <> 'VOIDED' AND si.billing_quantity_milliunits > 0
      AND (p_line IS NULL OR si.id = p_line)
  LOOP
    v_left := v_line.qty::bigint * (1000 / v_line.scale);
    FOR v_row IN
      SELECT pi.id, pi.picklist_id, pi.requested_qty, pi.taken_qty, pi.qty_scale, pi.unit, o.open,
             count(*) FILTER (WHERE o.open) OVER () AS opens,
             sum(pi.taken_qty::bigint * (1000 / pi.qty_scale)) OVER () AS given,
             -- Goods given in another unit can not be compared: the picker decides.
             bool_or(pi.taken_qty > 0 AND COALESCE(pi.unit, '')
               <> COALESCE(v_line.unit, pi.unit, '')) OVER () AS other_unit,
             row_number() OVER (ORDER BY o.open DESC, l.created_at, pi.id) AS nr
      FROM public.picklists l
      JOIN public.picklist_items pi
        ON pi.customer_id = l.customer_id AND pi.picklist_id = l.id
      CROSS JOIN LATERAL (SELECT l.status <> 'COMPLETED'
        OR pi.taken_qty < pi.requested_qty AS open) o
      WHERE l.customer_id = p_customer AND l.sale_id = p_sale
        AND l.deleted_at IS NULL AND pi.deleted_at IS NULL
        AND v_line.id = COALESCE(pi.sale_item_id,
          CASE WHEN pi.id LIKE 'auto:%' THEN substr(pi.id, 6) END)
      ORDER BY nr
    LOOP
      EXIT WHEN v_row.other_unit OR NOT v_row.open;
      IF v_row.nr = 1 THEN
        v_left := GREATEST(v_line.qty::bigint * (1000 / v_line.scale) - v_row.given, 0);
      END IF;
      v_want := CASE WHEN v_row.nr = v_row.opens THEN v_left
        ELSE LEAST(v_left, GREATEST((v_row.requested_qty - v_row.taken_qty)::bigint * (1000 / v_row.qty_scale), 0)) END;
      v_left := v_left - v_want;
      -- Preserve the scale of an already fractional line. Promote a whole line
      -- when the remaining amount needs thousandths.
      DECLARE
        v_taken_milli bigint := v_row.taken_qty::bigint * (1000 / v_row.qty_scale);
        v_requested_milli bigint := v_taken_milli + v_want;
        v_scale integer := CASE WHEN v_row.qty_scale = 1000 OR v_requested_milli % 1000 <> 0 THEN 1000 ELSE 1 END;
      BEGIN
        CONTINUE WHEN v_requested_milli = v_row.requested_qty::bigint * (1000 / v_row.qty_scale)
          AND v_scale = v_row.qty_scale AND COALESCE(v_row.unit, '') = COALESCE(v_line.unit, v_row.unit, '');
        UPDATE public.picklist_items SET
          requested_qty = CASE WHEN v_requested_milli > 0 THEN v_requested_milli / (1000 / v_scale) ELSE requested_qty END,
          taken_qty = v_taken_milli / (1000 / v_scale), qty_scale = v_scale,
          unit = COALESCE(v_line.unit, unit), unit_price_minor_units = v_line.price,
          line_total_minor_units = v_line.total,
          deleted_at = CASE WHEN v_requested_milli = 0 THEN now() END,
          updated_at = GREATEST(now(), updated_at + interval '1 microsecond')
        WHERE customer_id = p_customer AND id = v_row.id;
      END;
      PERFORM public.pos_fit_sale_list(p_customer, v_row.picklist_id);
    END LOOP;
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION public.pos_merge_sale_list_item(p_customer uuid, p_id text, p_payload jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_new jsonb := p_payload->'picklist_item';
  v_old public.picklist_items%ROWTYPE;
  v_sale text;
  v_at timestamptz := COALESCE((v_new->>'updated_at')::timestamptz, now());
  v_later boolean;
  v_line text;
  v_known boolean;
  v_edit boolean;
  v_asked bigint;
  v_given bigint;
  v_undone bigint;
  v_msg_total bigint;
  v_old_total bigint;
BEGIN
  SELECT * INTO v_old FROM public.picklist_items
  WHERE customer_id = p_customer AND id = p_id FOR UPDATE;
  SELECT s.id, s.collect_later INTO v_sale, v_later FROM public.picklists l
  JOIN public.sales s ON s.customer_id = l.customer_id AND s.id = l.sale_id
  WHERE l.customer_id = p_customer
    AND l.id = COALESCE(v_old.picklist_id, v_new->>'picklist_id');
  v_line := COALESCE(NULLIF(v_new->>'sale_item_id', ''), v_old.sale_item_id,
    CASE WHEN p_id LIKE 'auto:%' THEN substr(p_id, 6) END);
  v_known := EXISTS (SELECT 1 FROM public.sale_items
    WHERE customer_id = p_customer AND id = v_line AND sale_id = v_sale);
  -- An old client sends the stored integers without a scale or undone_qty.
  IF NOT (v_new ? 'qty_scale') AND v_old.qty_scale IS NOT NULL THEN
    v_new := v_new || jsonb_build_object('qty_scale', v_old.qty_scale);
  END IF;
  IF NOT (v_new ? 'undone_qty') AND v_old.id IS NOT NULL THEN
    v_new := v_new || jsonb_build_object('undone_qty', COALESCE(v_old.undone_qty, 0));
  END IF;
  -- Compare both messages in the same scale before merging progress.
  IF v_old.id IS NOT NULL AND v_old.qty_scale = 1
     AND COALESCE((v_new->>'qty_scale')::int, 1) = 1000 THEN
    v_old.requested_qty := v_old.requested_qty::bigint * 1000;
    v_old.taken_qty := v_old.taken_qty::bigint * 1000;
    v_old.undone_qty := COALESCE(v_old.undone_qty, 0)::bigint * 1000;
    v_old.qty_scale := 1000;
  ELSIF v_old.qty_scale = 1000 AND COALESCE((v_new->>'qty_scale')::int, 1) = 1 THEN
    v_new := v_new || jsonb_build_object(
      'requested_qty', COALESCE((v_new->>'requested_qty')::bigint, 0) * 1000,
      'taken_qty', COALESCE((v_new->>'taken_qty')::bigint, 0) * 1000,
      'undone_qty', COALESCE((v_new->>'undone_qty')::bigint, 0) * 1000,
      'qty_scale', 1000);
  END IF;
  v_undone := GREATEST(COALESCE(v_old.undone_qty, 0), COALESCE((v_new->>'undone_qty')::bigint, 0));
  v_old_total := COALESCE(v_old.taken_qty, 0) + COALESCE(v_old.undone_qty, 0);
  v_msg_total := COALESCE((v_new->>'taken_qty')::bigint, 0) + COALESCE((v_new->>'undone_qty')::bigint, 0);
  v_given := GREATEST(CASE
    WHEN v_old.updated_at < v_at AND NOT p_payload ? 'sale_edit_id'
      THEN v_msg_total
    ELSE GREATEST(v_old_total, v_msg_total) END - v_undone, 0);
  IF v_sale IS NOT NULL AND v_line IS NOT NULL AND NOT v_known THEN
    -- The sale does not hold this item any more: only what was given stays.
    RETURN v_new || jsonb_build_object(
      'sale_item_id', NULL, 'taken_qty', v_given, 'undone_qty', v_undone,
      'requested_qty', CASE WHEN v_given > 0 THEN v_given
        ELSE COALESCE(v_old.requested_qty, (v_new->>'requested_qty')::bigint) END,
      'updated_at', GREATEST(v_at, v_old.updated_at + interval '1 microsecond'),
      'deleted_at', CASE WHEN v_given = 0
        THEN COALESCE(NULLIF(v_new->>'deleted_at', '')::timestamptz, now()) END);
  END IF;
  IF v_sale IS NULL OR v_later OR v_old.id IS NULL
     OR COALESCE(v_old.pickup_milliunits, 0) > 0 THEN
    IF v_old.id IS NOT NULL THEN
      RETURN v_new || jsonb_build_object(
        'taken_qty', GREATEST(v_msg_total - v_undone, 0),
        'undone_qty', v_undone);
    END IF;
    RETURN v_new;
  END IF;
  -- The last edit of the sale says how much the list asks for, the warehouse
  -- how much was given. Each may come from a device that did not know of the
  -- other, so neither overwrites the other's number.
  v_edit := EXISTS (
    SELECT 1 FROM public.sale_revisions r
    WHERE r.customer_id = p_customer AND r.sale_id = v_sale
      AND r.id = p_payload->>'sale_edit_id'
      AND NOT EXISTS (
        SELECT 1 FROM public.sale_revisions x
        WHERE x.customer_id = p_customer AND x.sale_id = v_sale
          AND x.revision_no > r.revision_no AND x.kind <> 'PAYMENTS'));
  IF v_edit THEN
    v_asked := COALESCE((v_new->>'requested_qty')::bigint, 0);
  ELSE
    -- What a later message of the same device says instead of its edit; the
    -- sale itself has the last word (pos_fit_sale_lines).
    v_asked := GREATEST(v_old.requested_qty,
      CASE WHEN v_known THEN (v_new->>'requested_qty')::bigint END);
    v_new := v_new || jsonb_build_object(
      'unit', v_old.unit,
      'unit_price_minor_units', v_old.unit_price_minor_units,
      'line_total_minor_units', v_old.line_total_minor_units,
      'deleted_at', CASE WHEN v_old.updated_at < v_at AND NOT p_payload ? 'sale_edit_id'
        THEN v_new->>'deleted_at' END);
  END IF;
  IF v_known AND p_payload ? 'sale_edit_id' THEN
    v_new := v_new || jsonb_build_object('deleted_at', NULL);
  END IF;
  RETURN v_new || jsonb_build_object(
    'qty_scale', COALESCE((v_new->>'qty_scale')::int, v_old.qty_scale, 1),
    'taken_qty', v_given,
    'undone_qty', v_undone,
    'requested_qty', GREATEST(v_asked, v_given),
    'updated_at', GREATEST(v_at, v_old.updated_at + interval '1 microsecond'));
END;
$$;

CREATE OR REPLACE FUNCTION public.pos_take_off_warehouse(p_customer uuid, p_sale_item_id text, p_qty bigint) RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_row record;
  v_take bigint;
BEGIN
  -- Takes p_qty of a ቀሪ እቃ line off its lists and returns what it could not.
  -- Goods already given stay on their list.
  FOR v_row IN
    SELECT pi.id, pi.picklist_id, pi.taken_qty, pi.requested_qty, pi.qty_scale,
           pi.pickup_milliunits,
           pi.pickup_milliunits
             - pi.pickup_milliunits * pi.taken_qty / pi.requested_qty AS untaken
    FROM public.picklist_items pi
    JOIN public.picklists p
      ON p.customer_id = pi.customer_id AND p.id = pi.picklist_id
    WHERE pi.customer_id = p_customer AND pi.sale_item_id = p_sale_item_id
      AND pi.deleted_at IS NULL AND p.deleted_at IS NULL
      AND pi.pickup_milliunits > 0 AND pi.taken_qty < pi.requested_qty
    ORDER BY pi.taken_qty > 0, pi.updated_at, pi.id
    FOR UPDATE OF pi
  LOOP
    EXIT WHEN p_qty <= 0;
    v_take := LEAST(v_row.untaken, p_qty);
    -- What was given must stay what it is, so a list that was partly given
    -- gets smaller by whole pieces of it only. Thousandths hold a part amount
    -- that whole units can't: promote the row to scale 1000 first.
    IF v_row.taken_qty > 0 AND v_take < v_row.untaken
       AND v_take * v_row.requested_qty % v_row.pickup_milliunits <> 0 THEN
      IF v_row.qty_scale = 1 THEN
        UPDATE public.picklist_items
        SET requested_qty = requested_qty * 1000,
            taken_qty = taken_qty * 1000, qty_scale = 1000
        WHERE customer_id = p_customer AND id = v_row.id;
        v_row.requested_qty := v_row.requested_qty * 1000;
        v_row.taken_qty := v_row.taken_qty * 1000;
        v_row.qty_scale := 1000;
      END IF;
      CONTINUE WHEN v_take * v_row.requested_qty % v_row.pickup_milliunits <> 0;
    END IF;
    UPDATE public.picklist_items pi SET
      pickup_milliunits = v_row.pickup_milliunits - v_take,
      requested_qty = CASE WHEN v_row.taken_qty > 0 AND v_take = v_row.untaken THEN v_row.taken_qty
        WHEN v_row.taken_qty > 0
          THEN v_row.requested_qty - v_take * v_row.requested_qty / v_row.pickup_milliunits
        WHEN v_take < v_row.untaken THEN a.qty ELSE pi.requested_qty END,
      unit = CASE WHEN v_row.taken_qty = 0 AND v_take < v_row.untaken
        THEN a.unit ELSE pi.unit END,
      qty_scale = CASE WHEN v_row.taken_qty = 0 AND v_take < v_row.untaken THEN a.qty_scale ELSE pi.qty_scale END,
      line_total_minor_units = a.total,
      deleted_at = CASE WHEN v_row.taken_qty = 0 AND v_take = v_row.untaken
        THEN now() END,
      updated_at = GREATEST(now(), pi.updated_at + interval '1 microsecond')
    FROM public.pos_warehouse_ask(
      p_customer, p_sale_item_id, v_row.pickup_milliunits - v_take) a
    WHERE pi.customer_id = p_customer AND pi.id = v_row.id;
    PERFORM public.pos_fit_sale_list(p_customer, v_row.picklist_id);
    p_qty := p_qty - v_take;
  END LOOP;
  RETURN p_qty;
END;
$$;

CREATE OR REPLACE FUNCTION public.pos_send_pickup_to_warehouse(p_customer uuid, p_user text, p_sale_id text, p_lines jsonb, p_warehouse_store text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_sale      record;
  v_item      record;
  v_line      jsonb;
  v_item_id   text;
  v_qty       bigint;
  v_ordered   bigint;
  v_used      bigint;
  v_waiting   bigint;
  v_at_wh     bigint;
  v_picklist  text := gen_random_uuid()::text;
  v_count     int := 0;
  v_seen      text[] := '{}';
  v_ask       record;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_user, 'pickups');
  IF p_sale_id IS NULL OR btrim(p_sale_id) = ''
     OR p_warehouse_store IS NULL OR btrim(p_warehouse_store) = ''
     OR p_lines IS NULL OR jsonb_typeof(p_lines) <> 'array'
     OR jsonb_array_length(p_lines) = 0 THEN
    RAISE EXCEPTION 'Incomplete warehouse send.';
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));

  SELECT * INTO v_sale FROM public.sales s
  WHERE s.customer_id = p_customer AND s.id = p_sale_id
    AND s.collect_later AND s.status = 'COMPLETED'
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Waiting sale not found.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.stores st
    WHERE st.customer_id = p_customer AND st.id = p_warehouse_store
      AND st.deleted_at IS NULL AND st.pos_direct_deduction
      AND st.auto_picklist
  ) THEN
    RAISE EXCEPTION 'Choose a warehouse store.';
  END IF;

  INSERT INTO public.picklists (
    id, customer_id, customer_name, status, created_by, sale_id,
    created_at, updated_at, received_at)
  VALUES (
    v_picklist, p_customer,
    COALESCE(NULLIF(btrim(v_sale.customer_name), ''), 'Walk-in customer'),
    'PENDING', p_user, p_sale_id, now(), now(), now());

  FOR v_line IN SELECT * FROM jsonb_array_elements(p_lines) LOOP
    v_item_id := NULLIF(btrim(v_line->>'sale_item_id'), '');
    v_qty := COALESCE((v_line->>'quantity_milliunits')::bigint, 0);
    IF v_item_id IS NULL OR v_qty <= 0 THEN
      RAISE EXCEPTION 'Send line needs a sale line and positive quantity.';
    END IF;
    IF v_item_id = ANY(v_seen) THEN
      RAISE EXCEPTION 'Duplicate send line: %.', v_item_id;
    END IF;
    v_seen := array_append(v_seen, v_item_id);
    SELECT * INTO v_item FROM public.sale_items si
    WHERE si.customer_id = p_customer AND si.sale_id = p_sale_id
      AND si.id = v_item_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Sale line not found.';
    END IF;
    v_ordered := public.pos_billed_to_smallest(
      v_item.billing_quantity_milliunits, v_item.unit_factor_milliunits);
    v_used := public.pos_pickup_used(p_customer, v_item_id);
    v_waiting := GREATEST(v_ordered - v_used, 0);
    v_at_wh := public.pos_pickup_at_warehouse(p_customer, v_item_id);
    v_waiting := GREATEST(v_waiting - v_at_wh, 0);
    IF v_qty > v_waiting THEN
      RAISE EXCEPTION 'Send exceeds the free waiting quantity.';
    END IF;
    SELECT * INTO v_ask
    FROM public.pos_warehouse_ask(p_customer, v_item_id, v_qty);
    INSERT INTO public.picklist_items (
      id, customer_id, picklist_id, product_name, requested_qty, taken_qty,
      qty_scale, unit, unit_price_minor_units, line_total_minor_units,
      sale_item_id, pickup_milliunits, pickup_store_id,
      updated_at, received_at)
    VALUES (
      gen_random_uuid()::text, p_customer, v_picklist,
      v_item.product_name_snapshot, v_ask.qty, 0, v_ask.qty_scale, v_ask.unit,
      COALESCE(v_item.unit_price_snapshot_minor_units, 0),
      COALESCE(v_ask.total, 0),
      v_item_id, v_qty, p_warehouse_store, now(), now());
    v_count := v_count + 1;
  END LOOP;

  INSERT INTO public.pos_audit_logs
    (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid(), p_customer, p_user, 'PICKUP_SENT_TO_WAREHOUSE',
    'Sent ' || v_count || ' line(s) to warehouse for sale ' || p_sale_id || '.',
    now());
  RETURN jsonb_build_object('ok', true, 'picklist_id', v_picklist);
END;
$$;

-- Item 2: faktur refunds in the leftover goods history.
CREATE TABLE public.bulk_order_cancels (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    order_id text NOT NULL,
    line_id text NOT NULL,
    group_id text NOT NULL,
    quantity_milliunits bigint NOT NULL,
    was_pickup integer NOT NULL,
    refund_method text,
    created_by text NOT NULL,
    created_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT bulk_order_cancels_pkey PRIMARY KEY (customer_id, id),
    CONSTRAINT bulk_order_cancels_order_fkey FOREIGN KEY (customer_id, order_id)
      REFERENCES public.bulk_orders(customer_id, id) ON DELETE CASCADE,
    CONSTRAINT bulk_order_cancels_quantity_milliunits_check CHECK ((quantity_milliunits > 0)),
    CONSTRAINT bulk_order_cancels_was_pickup_check CHECK ((was_pickup = ANY (ARRAY[0, 1])))
);
CREATE INDEX bulk_order_cancels_order ON public.bulk_order_cancels USING btree (customer_id, order_id);
CREATE INDEX bulk_order_cancels_received ON public.bulk_order_cancels USING btree (customer_id, received_at, id);
CREATE TRIGGER bulk_order_cancels_no_delete BEFORE DELETE ON public.bulk_order_cancels
  FOR EACH ROW EXECUTE FUNCTION public.pos_bulk_orders_append_only();
CREATE TRIGGER bulk_order_cancels_no_update BEFORE UPDATE ON public.bulk_order_cancels
  FOR EACH ROW EXECUTE FUNCTION public.pos_bulk_orders_append_only();
ALTER TABLE public.bulk_order_cancels ENABLE ROW LEVEL SECURITY;
CREATE POLICY service_role_full_access_bulk_order_cancels ON public.bulk_order_cancels
  TO service_role USING (true) WITH CHECK (true);

DROP FUNCTION public.pos_bulk_order_refund(uuid,text,text,bigint,bigint,text,bigint,text);
CREATE FUNCTION public.pos_bulk_order_refund(
  p_customer uuid, p_actor text, p_order_id text, p_amount bigint,
  p_from_paid bigint, p_method text, p_cash bigint, p_bank text,
  p_group text DEFAULT NULL) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_method text := upper(COALESCE(p_method, ''));
  v_cash bigint;
  v_shift text;
  v_drawer bigint := public.pos_drawer_now(p_customer);
  v_group text := COALESCE(p_group, gen_random_uuid()::text);
BEGIN
  IF v_method NOT IN ('CASH', 'BANK', 'BOTH') THEN
    RAISE EXCEPTION 'Choose how to give the money back.';
  END IF;
  v_cash := CASE v_method WHEN 'CASH' THEN p_amount WHEN 'BANK' THEN 0
    ELSE LEAST(GREATEST(COALESCE(p_cash, 0), 0), p_amount) END;
  SELECT id INTO v_shift FROM public.shifts
   WHERE customer_id = p_customer AND status = 'OPEN' LIMIT 1 FOR SHARE;
  IF v_cash > 0 AND v_shift IS NULL THEN
    RAISE EXCEPTION 'Open a shift first: the refund comes from the drawer.';
  END IF;
  INSERT INTO public.bulk_order_payments (
    customer_id, id, order_id, kind, method, amount_minor_units,
    items_part_minor_units, workers_part_minor_units,
    created_by, created_at, received_at, group_id, bank_name, shift_id)
  SELECT p_customer, gen_random_uuid()::text, p_order_id, 'REFUND',
         p.method, p.amount, p.paid, 0, p_actor, now(), now(),
         v_group, public.pos_bank_name(p.method, p_bank), v_shift
  FROM (VALUES
    ('CASH', v_cash, LEAST(v_cash, p_from_paid)),
    ('BANK', p_amount - v_cash, p_from_paid - LEAST(v_cash, p_from_paid))
  ) AS p(method, amount, paid)
  WHERE p.amount > 0;
  PERFORM public.pos_keep_drawer(p_customer, v_drawer);
END;
$$;

-- Convert a quantity in the sale's original stock units to today's units.
-- A removed unit keeps its original factor.
CREATE FUNCTION public.pos_stock_qty_now(
  p_customer uuid, p_product text, p_quantity_text text, p_stored bigint, p_base bigint
) RETURNS bigint LANGUAGE plpgsql STABLE AS $$
DECLARE
  v_unit text;
  v_packs jsonb;
  v_factors bigint[];
  v_label text := lower(btrim(regexp_replace(COALESCE(p_quantity_text, ''),
    '^[[:space:]]*[0-9.,]+[[:space:]]*', '')));
  v_now bigint;
  v_pack record;
BEGIN
  IF COALESCE(p_stored, 0) <= 0 OR v_label = '' THEN RETURN p_base; END IF;
  SELECT unit, COALESCE(NULLIF(pack_units_json, '')::jsonb, '[]'::jsonb)
    INTO v_unit, v_packs FROM public.pos_products
    WHERE customer_id = p_customer AND id = p_product;
  IF NOT FOUND THEN RETURN p_base; END IF;
  v_factors := public.pos_product_unit_factors(p_customer, p_product);
  IF lower(btrim(COALESCE(v_unit, ''))) = v_label THEN
    v_now := v_factors[cardinality(v_factors)];
  ELSIF jsonb_typeof(v_packs) = 'array' THEN
    FOR v_pack IN SELECT value, ordinality FROM jsonb_array_elements(v_packs) WITH ORDINALITY LOOP
      IF lower(btrim(COALESCE(v_pack.value->>'unit', ''))) = v_label THEN
        v_now := v_factors[cardinality(v_factors) - v_pack.ordinality::int];
        EXIT;
      END IF;
    END LOOP;
  END IF;
  RETURN public.pos_rescale_milliunits(p_base, p_stored, COALESCE(NULLIF(v_now, 0), p_stored));
END $$;

CREATE FUNCTION public.pos_patch_function(p_name text, p_old text, p_new text) RETURNS void
LANGUAGE plpgsql SET search_path TO '' AS $$
DECLARE v text := pg_catalog.pg_get_functiondef(p_name::regprocedure);
BEGIN
  IF length(v) - length(replace(v, p_old, '')) <> length(p_old) THEN
    RAISE EXCEPTION '% is not the expected version: %', p_name, p_old;
  END IF;
  EXECUTE replace(v, p_old, p_new);
END $$;
REVOKE ALL ON FUNCTION public.pos_patch_function(text,text,text) FROM PUBLIC;
DO $do$ BEGIN
  PERFORM public.pos_patch_function('public.pos_sync_apply_inventory_base(uuid,integer,text)',
    $old$          taken_qty, unit, unit_price_minor_units, line_total_minor_units,$old$,
    $new$          taken_qty, undone_qty, qty_scale, unit, unit_price_minor_units, line_total_minor_units,$new$);
  PERFORM public.pos_patch_function('public.pos_sync_apply_inventory_base(uuid,integer,text)',
    $old$          COALESCE((pi->>'taken_qty')::int, 0),$old$,
    $new$          COALESCE((pi->>'taken_qty')::int, 0), COALESCE((pi->>'undone_qty')::int, 0), COALESCE((pi->>'qty_scale')::int, 1),$new$);
  PERFORM public.pos_patch_function('public.pos_sync_apply_inventory_base(uuid,integer,text)',
    $old$          taken_qty     = EXCLUDED.taken_qty,$old$,
    $new$          taken_qty     = EXCLUDED.taken_qty, undone_qty = EXCLUDED.undone_qty, qty_scale = EXCLUDED.qty_scale,$new$);
  -- pos_bulk_order_cancel_lines: remember each cancelled line in a group.
  PERFORM public.pos_patch_function('public.pos_bulk_order_cancel_lines(uuid,text,text,jsonb,text,text,bigint)',
    $old$  v_rest boolean := NOT v_cancel_all;$old$,
    $new$  v_rest boolean := NOT v_cancel_all;
  v_group text := gen_random_uuid()::text;$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_cancel_lines(uuid,text,text,jsonb,text,text,bigint)',
    $old$        UPDATE public.bulk_order_lines
        SET cancelled_milliunits = cancelled_milliunits + v_untaken,
            updated_at = now()
        WHERE customer_id = p_customer AND id = v_line.id;
      END IF;$old$,
    $new$        UPDATE public.bulk_order_lines
        SET cancelled_milliunits = cancelled_milliunits + v_untaken,
            updated_at = now()
        WHERE customer_id = p_customer AND id = v_line.id;
        INSERT INTO public.bulk_order_cancels (
          customer_id, id, order_id, line_id, group_id, quantity_milliunits,
          was_pickup, refund_method, created_by, created_at, received_at)
        VALUES (
          p_customer, gen_random_uuid()::text, p_order_id, v_line.id, v_group,
          v_untaken,
          CASE WHEN EXISTS (
            SELECT 1 FROM public.bulk_order_takes t
            WHERE t.customer_id = p_customer AND t.line_id = v_line.id
              AND t.kind = 'LATER'
          ) THEN 1 ELSE 0 END,
          p_refund_method, p_actor, now(), now());
      END IF;$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_cancel_lines(uuid,text,text,jsonb,text,text,bigint)',
    $old$      UPDATE public.bulk_order_lines
      SET cancelled_milliunits = cancelled_milliunits + v_qty,
          updated_at = now()
      WHERE customer_id = p_customer AND id = v_lid;$old$,
    $new$      UPDATE public.bulk_order_lines
      SET cancelled_milliunits = cancelled_milliunits + v_qty,
          updated_at = now()
      WHERE customer_id = p_customer AND id = v_lid;
      INSERT INTO public.bulk_order_cancels (
        customer_id, id, order_id, line_id, group_id, quantity_milliunits,
        was_pickup, refund_method, created_by, created_at, received_at)
      VALUES (
        p_customer, gen_random_uuid()::text, p_order_id, v_lid, v_group,
        v_qty,
        CASE WHEN EXISTS (
          SELECT 1 FROM public.bulk_order_takes t
          WHERE t.customer_id = p_customer AND t.line_id = v_lid
            AND t.kind = 'LATER'
        ) THEN 1 ELSE 0 END,
        p_refund_method, p_actor, now(), now());$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_cancel_lines(uuid,text,text,jsonb,text,text,bigint)',
    $old$    PERFORM public.pos_bulk_order_refund(p_customer, p_actor, p_order_id,
      v_refund, v_items_ref, p_refund_method, p_refund_cash, p_refund_bank);$old$,
    $new$    PERFORM public.pos_bulk_order_refund(p_customer, p_actor, p_order_id,
      v_refund, v_items_ref, p_refund_method, p_refund_cash, p_refund_bank, v_group);$new$);
  -- pos_sync_apply_inventory_base: bulk_order_cancel branch and order.
  PERFORM public.pos_patch_function('public.pos_sync_apply_inventory_base(uuid,integer,text)',
    $old$  bp               jsonb;$old$,
    $new$  bp               jsonb;
  bcan             jsonb;$new$);
  PERFORM public.pos_patch_function('public.pos_sync_apply_inventory_base(uuid,integer,text)',
    $old$        WHEN 'bulk_order_payment' THEN 10$old$,
    $new$        WHEN 'bulk_order_payment' THEN 10
        WHEN 'bulk_order_cancel'   THEN 10$new$);
  PERFORM public.pos_patch_function('public.pos_sync_apply_inventory_base(uuid,integer,text)',
    $old$        PERFORM public.pos_bulk_order_pay_core(
          p_customer, v_actor_id, rec.payload, true);$old$,
    $new$        PERFORM public.pos_bulk_order_pay_core(
          p_customer, v_actor_id, rec.payload, true);

      ELSIF rec.entity_type = 'bulk_order_cancel' THEN
        -- Cancelled line of a faktur refund. Never change cancelled_milliunits here:
        -- the faktur itself carries that number.
        bcan := rec.payload->'bulk_order_cancel';
        IF bcan IS NULL OR jsonb_typeof(bcan) <> 'object' THEN
          RAISE EXCEPTION 'Bulk order cancel payload is missing.';
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.bulk_orders o
          WHERE o.customer_id = p_customer AND o.id = bcan->>'order_id'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: bulk order has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF EXISTS (
          SELECT 1 FROM public.sync_mirror m
          WHERE m.customer_id = p_customer AND m.entity_type = 'bulk_order'
            AND m.entity_id = bcan->>'order_id' AND m.apply_status = 'PENDING'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: bulk order is still waiting.', received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.bulk_order_cancels c
          WHERE c.customer_id = p_customer AND c.id = rec.entity_id
        ) THEN
          PERFORM 1 FROM public.bulk_order_lines l
          WHERE l.customer_id = p_customer AND l.order_id = bcan->>'order_id'
            AND l.id = bcan->>'line_id'
            AND l.cancelled_milliunits >= COALESCE((bcan->>'quantity_milliunits')::bigint, 0)
              + COALESCE((SELECT SUM(c.quantity_milliunits) FROM public.bulk_order_cancels c
                  WHERE c.customer_id = p_customer AND c.order_id = l.order_id
                    AND c.line_id = l.id), 0)
          FOR UPDATE;
          IF NOT FOUND THEN
            RAISE EXCEPTION 'These goods were not cancelled on the faktur.';
          END IF;
        END IF;
        INSERT INTO public.bulk_order_cancels (
          customer_id, id, order_id, line_id, group_id, quantity_milliunits,
          was_pickup, refund_method, created_by, created_at, received_at)
        VALUES (
          p_customer, rec.entity_id, bcan->>'order_id', bcan->>'line_id',
          COALESCE(bcan->>'group_id', ''),
          COALESCE((bcan->>'quantity_milliunits')::bigint, 0),
          CASE WHEN COALESCE((bcan->>'was_pickup')::int, 0) = 1 THEN 1 ELSE 0 END,
          COALESCE(bcan->>'refund_method', ''),
          v_actor_id,
          COALESCE(NULLIF(bcan->>'created_at', '')::timestamptz, now()),
          now())
        ON CONFLICT (customer_id, id) DO NOTHING;$new$);
END $do$;
DO $do$ BEGIN
  PERFORM public.pos_patch_function('public.pos_register_days(uuid,date,date)',
    $old$    'cash_payment_changes', COALESCE(m.changes, 0),$old$,
    $new$    'edited_sale_from', CASE WHEN COALESCE((
      SELECT SUM(v.cash) FROM public.pos_drawer_moves v
      WHERE v.customer_id = p_customer
        AND (v.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date = x.day
        AND v.kind IN ('DEPOSIT_VOID', 'OUT_VOID')
    ), 0) <> 0 THEN NULL ELSE (
      SELECT MIN((s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date)
      FROM public.sale_revisions r JOIN public.sales s
        ON s.customer_id = r.customer_id AND s.id = r.sale_id
      WHERE r.customer_id = p_customer AND r.kind <> 'RETURN'
        AND s.status IN ('COMPLETED', 'VOIDED')
        AND (r.edited_at AT TIME ZONE 'Africa/Addis_Ababa')::date = x.day
        AND (s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date < x.day
    ) END,
    'cash_payment_changes', COALESCE(m.changes, 0),$new$);
END $do$;
DO $do$ BEGIN
  PERFORM public.pos_patch_function('public.pos_cashier_performance(uuid,timestamptz,timestamptz)',
    $old$  SELECT COALESCE(jsonb_agg(t ORDER BY t.total_revenue DESC), '[]'::jsonb) INTO res FROM (
    SELECT s.cashier_id::text AS cashier_id,
           count(*)::int AS total_sales,
           COALESCE(sum(
             s.total_minor_units - COALESCE((
               SELECT SUM(pk.refund_minor_units)
               FROM public.sale_pickups pk
               WHERE pk.customer_id = s.customer_id AND pk.sale_id = s.id
                 AND pk.kind = 'CANCEL'), 0)), 0)::bigint AS total_revenue
    FROM public.sales s
    WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'
      AND s.payment_method IN ('CASH', 'BANK', 'MIXED')
      AND NOT public.pos_is_demo(p_customer, s.cashier_id)
      AND (p_start IS NULL OR s.created_at >= p_start)
      AND (p_end IS NULL OR s.created_at < p_end)
    GROUP BY 1
  ) t;$old$,
    $new$  SELECT COALESCE(jsonb_agg(t ORDER BY t.total_revenue DESC), '[]'::jsonb) INTO res FROM (
    SELECT x.cashier_id, count(*)::int AS total_sales,
           COALESCE(sum(x.revenue), 0)::bigint AS total_revenue
    FROM (
      SELECT s.cashier_id::text AS cashier_id,
        s.total_minor_units - COALESCE((
          SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
          WHERE pk.customer_id = s.customer_id AND pk.sale_id = s.id AND pk.kind = 'CANCEL'
        ), 0) AS revenue
      FROM public.sales s
      WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'
        AND NOT public.pos_is_demo(p_customer, s.cashier_id)
        AND (p_start IS NULL OR s.created_at >= p_start)
        AND (p_end IS NULL OR s.created_at < p_end)
      UNION ALL
      SELECT o.created_by::text, SUM(((l.quantity_milliunits - l.cancelled_milliunits)
        * l.unit_price_minor_units + 500) / 1000)
      FROM public.bulk_orders o JOIN public.bulk_order_lines l
        ON l.customer_id = o.customer_id AND l.order_id = o.id
      WHERE o.customer_id = p_customer AND o.checked_at IS NOT NULL
        AND l.deleted_at IS NULL AND l.quantity_milliunits > l.cancelled_milliunits
        AND NOT public.pos_is_demo(p_customer, o.created_by)
        AND (p_start IS NULL OR o.checked_at >= p_start)
        AND (p_end IS NULL OR o.checked_at < p_end)
      GROUP BY o.id, o.created_by
    ) x
    GROUP BY x.cashier_id
  ) t;$new$);
END $do$;
DO $do$ BEGIN
  PERFORM public.pos_patch_function('public.pos_bulk_order_save_core(uuid,text,jsonb,boolean)', $old$  v_state_change :=$old$, $new$  -- A release stays in place while any goods have been given.
  IF v_existing.released_at IS NOT NULL AND v_released_at IS NULL THEN
    SELECT COUNT(*) INTO v_taken FROM public.bulk_order_lines l
    WHERE l.customer_id = p_customer AND l.order_id = v_id AND l.deleted_at IS NULL
      AND public.pos_bulk_order_line_taken(p_customer, l.id) - CASE WHEN p_from_sync THEN COALESCE((
        SELECT SUM((m.payload->'bulk_order_take'->>'quantity_milliunits')::bigint)
        FROM public.sync_mirror m WHERE m.customer_id = p_customer
          AND m.entity_type = 'bulk_order_take' AND m.apply_status = 'PENDING'
          AND m.payload->'bulk_order_take'->>'kind' = 'RETURN'
          AND m.payload->'bulk_order_take'->>'line_id' = l.id
      ), 0) ELSE 0 END > 0;
    IF v_taken > 0 THEN
      IF p_from_sync THEN
        v_released_at := v_existing.released_at;
        v_released_by := v_existing.released_by;
      ELSE
        RAISE EXCEPTION '%', CASE WHEN v_taken = 1 THEN '1 item was' ELSE v_taken || ' items were' END
          || ' already given. Undo the Give first.';
      END IF;
    END IF;
  END IF;
  v_state_change :=$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_take_core(uuid,text,jsonb,boolean)', $old$  -- One BULK_LOAD / BULK_RETURN entry per TAKE/RETURN, deterministic$old$, $new$  -- An offline Give can arrive after a release was removed.
  IF p_from_sync AND v_kind = 'TAKE' AND v_order.released_at IS NULL
    AND NOT EXISTS (SELECT 1 FROM public.bulk_order_takes t
      WHERE t.customer_id = p_customer AND t.line_id = v_line_id AND t.kind = 'LATER')
    AND v_taken + v_qty - COALESCE((
      SELECT SUM((m.payload->'bulk_order_take'->>'quantity_milliunits')::bigint)
      FROM public.sync_mirror m WHERE m.customer_id = p_customer
        AND m.entity_type = 'bulk_order_take' AND m.apply_status = 'PENDING'
        AND m.payload->'bulk_order_take'->>'kind' = 'RETURN'
        AND m.payload->'bulk_order_take'->>'line_id' = v_line_id
    ), 0) > 0 THEN
    UPDATE public.bulk_orders SET released_at = v_created_at, released_by = p_actor, updated_at = now()
      WHERE customer_id = p_customer AND id = v_order_id;
    INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
    VALUES (gen_random_uuid()::text, p_customer, p_actor, 'BULK_ORDER_RELEASED',
      'Goods of faktur ' || public.pos_faktur_sentence(p_customer, v_order_id)
        || ' were given without a connection, so it is released again.', now());
  END IF;
  -- One BULK_LOAD / BULK_RETURN entry per TAKE/RETURN, deterministic$new$);
END $do$;
DO $do$ BEGIN
  PERFORM public.pos_patch_function('public.pos_reopen_used_stores(uuid,jsonb)', $old$    UPDATE public.store_inventory$old$, $new$    INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
    SELECT gen_random_uuid()::text, p_customer, p_payload->>'actor', 'STORE_REOPENED',
      'Store "' || s.name || '" is back, because goods of an old sale came back to it.', now()
    FROM public.stores s WHERE s.customer_id = p_customer AND s.id = st.id;
    UPDATE public.store_inventory$new$);
  PERFORM public.pos_patch_function('public.pos_void_sale_inventory_base(uuid,text,text,text)', $old$  UPDATE public.sales
  SET status = 'VOIDED'$old$, $new$  PERFORM 1 FROM public.sales WHERE customer_id = p_customer AND id = p_sale_id FOR UPDATE;
  PERFORM public.pos_reopen_used_stores(p_customer, jsonb_build_object('actor', p_user, 'stores', (
    SELECT jsonb_agg(id) FROM (
      SELECT stock_store_id AS id FROM public.sale_items WHERE customer_id = p_customer AND sale_id = p_sale_id
      UNION SELECT store_id FROM public.stock_movements WHERE customer_id = p_customer AND sale_id = p_sale_id
    ) used
  )));
  UPDATE public.sales
  SET status = 'VOIDED'$new$);
  PERFORM public.pos_patch_function('public.pos_sale_edit_apply_core(uuid,text,jsonb)', $old$  v_out := public.pos_sale_edit_apply_base(p_customer, p_user, p_payload);$old$, $new$  PERFORM public.pos_reopen_used_stores(p_customer, jsonb_build_object('actor', p_user, 'stores', (
    SELECT jsonb_agg(id) FROM (
      SELECT stock_store_id AS id FROM public.sale_items WHERE customer_id = p_customer AND sale_id = p_payload->>'sale_id'
      UNION SELECT store_id FROM public.stock_movements WHERE customer_id = p_customer AND sale_id = p_payload->>'sale_id'
    ) used
  )));
  v_out := public.pos_sale_edit_apply_base(p_customer, p_user, p_payload);$new$);
  PERFORM public.pos_patch_function('public.pos_pickup_cancel_core(uuid,text,text,jsonb,text,text,text,bigint)', $old$  -- Header-discount shares across ALL of the sale's lines, in sale_item_id$old$, $new$  PERFORM public.pos_reopen_used_stores(p_customer, jsonb_build_object('actor', p_user, 'stores', (
    SELECT jsonb_agg(id) FROM (
      SELECT stock_store_id AS id FROM public.sale_items WHERE customer_id = p_customer AND sale_id = p_sale_id
      UNION SELECT store_id FROM public.stock_movements WHERE customer_id = p_customer AND sale_id = p_sale_id
    ) used
  )));
  -- Header-discount shares across ALL of the sale's lines, in sale_item_id$new$);
END $do$;
DO $do$ BEGIN
  PERFORM public.pos_patch_function('public.pos_approve_void_inventory_base(uuid,text,text)', $old$  UPDATE public.sales
  SET status = 'VOIDED'$old$, $new$  PERFORM 1 FROM public.sales WHERE customer_id = p_customer AND id = vr.sale_id FOR UPDATE;
  PERFORM public.pos_reopen_used_stores(p_customer, jsonb_build_object('actor', p_user, 'stores', (
    SELECT jsonb_agg(id) FROM (
      SELECT stock_store_id AS id FROM public.sale_items WHERE customer_id = p_customer AND sale_id = vr.sale_id
      UNION SELECT store_id FROM public.stock_movements WHERE customer_id = p_customer AND sale_id = vr.sale_id
    ) used
  )));
  UPDATE public.sales
  SET status = 'VOIDED'$new$);
END $do$;
DO $do$ BEGIN
  PERFORM public.pos_patch_function('public.pos_delete_store(uuid,text)', $old$  UPDATE public.store_inventory SET deleted_at = now(), updated_at = now()$old$, $new$  DECLARE v_wait bigint;
  BEGIN
    SELECT COUNT(DISTINCT customer_id) INTO v_wait FROM (
      SELECT COALESCE(s.credit_customer_id, s.id) AS customer_id
      FROM public.sales s JOIN public.sale_items i ON i.customer_id = s.customer_id AND i.sale_id = s.id
      WHERE s.customer_id = p_customer AND s.status = 'COMPLETED' AND s.collect_later
        AND i.stock_store_id = p_store_id
        AND (COALESCE(i.billing_quantity_milliunits, 0) * COALESCE(i.unit_factor_milliunits, 1000) + 500) / 1000
          > public.pos_pickup_used(p_customer, i.id)
      UNION
      SELECT o.pos_customer_id FROM public.bulk_orders o JOIN public.bulk_order_lines l
        ON l.customer_id = o.customer_id AND l.order_id = o.id
      WHERE o.customer_id = p_customer AND o.archived_at IS NOT NULL AND o.store_id = p_store_id
        AND l.deleted_at IS NULL AND EXISTS (SELECT 1 FROM public.bulk_order_takes t
          WHERE t.customer_id = p_customer AND t.line_id = l.id AND t.kind = 'LATER')
        AND l.quantity_milliunits - l.cancelled_milliunits > (
          SELECT COALESCE(SUM(CASE t.kind WHEN 'TAKE' THEN t.quantity_milliunits
            WHEN 'RETURN' THEN -t.quantity_milliunits ELSE 0 END), 0)
          FROM public.bulk_order_takes t WHERE t.customer_id = p_customer AND t.line_id = l.id)
    ) waiting;
    IF v_wait > 0 THEN
      RAISE EXCEPTION '%', CASE WHEN v_wait = 1 THEN '1 customer still has ቀሪ እቃ from this store.'
        ELSE v_wait || ' customers still have ቀሪ እቃ from this store.' END;
    END IF;
    SELECT COUNT(DISTINCT o.id) INTO v_wait FROM public.bulk_orders o JOIN public.bulk_order_lines l
      ON l.customer_id = o.customer_id AND l.order_id = o.id
    WHERE o.customer_id = p_customer AND o.status = 'OPEN' AND o.archived_at IS NULL
      AND o.store_id = p_store_id AND l.deleted_at IS NULL;
    IF v_wait > 0 THEN
      RAISE EXCEPTION '%', CASE WHEN v_wait = 1 THEN '1 faktur that is not finished uses this store.'
        ELSE v_wait || ' fakturs that are not finished use this store.' END;
    END IF;
    IF EXISTS (
      SELECT 1 FROM public.picklist_items i JOIN public.picklists l
        ON l.customer_id = i.customer_id AND l.id = i.picklist_id
      LEFT JOIN public.sale_items s ON s.customer_id = i.customer_id AND s.id = i.sale_item_id
      WHERE i.customer_id = p_customer AND i.deleted_at IS NULL AND l.deleted_at IS NULL
        AND i.requested_qty > i.taken_qty AND (i.pickup_store_id = p_store_id OR s.stock_store_id = p_store_id)
    ) THEN
      RAISE EXCEPTION 'A Warehouse list still has goods to give from this store.';
    END IF;
  END;
  UPDATE public.store_inventory SET deleted_at = now(), updated_at = now()$new$);
END $do$;
DO $do$ BEGIN
  PERFORM public.pos_patch_function('public.pos_sync_apply_inventory_base(uuid,integer,text)', $old$          UPDATE public.store_inventory
          SET deleted_at = now(), updated_at = now()
          WHERE customer_id = p_customer AND store_id = rec.entity_id AND deleted_at IS NULL;$old$, $new$          BEGIN
            IF EXISTS (SELECT 1 FROM public.stores WHERE customer_id = p_customer AND id = rec.entity_id) THEN
              PERFORM public.pos_delete_store(p_customer, rec.entity_id);
            END IF;
          EXCEPTION WHEN raise_exception THEN
            IF NOT EXISTS (SELECT 1 FROM public.sync_mirror o
              WHERE o.customer_id = p_customer AND o.device_id = rec.device_id
                AND o.apply_status = 'PENDING' AND o.entity_type <> 'store') THEN
              RAISE;
            END IF;
            UPDATE public.sync_mirror
            SET apply_error = 'DEFERRED: the store is still in use.', received_at = now()
            WHERE customer_id = p_customer AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
            deferred := deferred + 1;
            CONTINUE;
          END;$new$);
END $do$;
DO $do$ BEGIN
  PERFORM public.pos_patch_function('public.pos_pickup_cancel_core(uuid,text,text,jsonb,text,text,text,bigint)',
    $old$      'product_id', v_item.product_id,
      'unit_cost_mm', v_item.unit_cost_mm,$old$,
    $new$      'product_id', v_item.product_id,
      'stock_qty', public.pos_stock_qty_now(p_customer, v_item.product_id,
        v_item.quantity_text, COALESCE(v_item.unit_factor_milliunits, 1000), v_qty),
      'unit_cost_mm', public.pos_rescale_milliunits(v_item.unit_cost_mm,
        public.pos_stock_qty_now(p_customer, v_item.product_id, v_item.quantity_text,
          COALESCE(v_item.unit_factor_milliunits, 1000), COALESCE(v_item.unit_factor_milliunits, 1000)),
        COALESCE(v_item.unit_factor_milliunits, 1000)),$new$);
  PERFORM public.pos_patch_function('public.pos_pickup_cancel_core(uuid,text,text,jsonb,text,text,text,bigint)',
    $old$        'quantity_milliunits', (v_sel.value->>'qty')::bigint,$old$,
    $new$        'quantity_milliunits', (v_sel.value->>'stock_qty')::bigint,$new$);
  PERFORM public.pos_patch_function('public.pos_pickup_return_check(uuid,text,jsonb)',
    $old$        SELECT SUM(k.quantity_milliunits) FROM public.sale_pickups k$old$,
    $new$        SELECT SUM(public.pos_stock_qty_now(p_customer, si.product_id, si.quantity_text,
          COALESCE(si.unit_factor_milliunits, 1000), k.quantity_milliunits))
        FROM public.sale_pickups k$new$);
END $do$;
DO $do$ BEGIN
  PERFORM public.pos_patch_function('public.pos_void_sale_credit_base(uuid,text,text,text)',
    $old$DECLARE
  line record;
BEGIN$old$,
    $new$DECLARE
  line record;
  v_before jsonb;
BEGIN$new$);
  PERFORM public.pos_patch_function('public.pos_void_sale_credit_base(uuid,text,text,text)',
    $old$  PERFORM public.pos_void_sale_inventory_base(
    p_customer, p_user, p_sale_id, p_reason);$old$,
    $new$  SELECT COALESCE(jsonb_object_agg(x.product_id,
    jsonb_build_object('qty', x.qty, 'cost', x.avg_cost_mm)), '{}'::jsonb)
    INTO v_before FROM (
      SELECT p.id AS product_id, p.avg_cost_mm, COALESCE(sum(i.on_hand_milliunits), 0) AS qty
      FROM public.pos_products p
      LEFT JOIN public.store_inventory i ON i.customer_id = p.customer_id
        AND i.product_id = p.id AND i.deleted_at IS NULL
      WHERE p.customer_id = p_customer AND p.id IN (
        SELECT product_id FROM public.sale_items WHERE customer_id = p_customer AND sale_id = p_sale_id)
      GROUP BY p.id, p.avg_cost_mm
    ) x;
  PERFORM public.pos_void_sale_inventory_base(
    p_customer, p_user, p_sale_id, p_reason);$new$);
  PERFORM public.pos_patch_function('public.pos_void_sale_credit_base(uuid,text,text,text)',
    $old$  PERFORM public.pos_void_edit_stock(p_customer, p_user, p_sale_id);$old$,
    $new$  PERFORM public.pos_void_edit_stock(p_customer, p_user, p_sale_id);
  -- The original restoration and edit reversal use the billed size. Post the
  -- difference once per store and product at today's size.
  DECLARE
    r record;
    p record;
    v_op text := 'void-size:' || p_sale_id;
    v_moves jsonb := '[]'::jsonb;
    v_extra bigint;
    v_cost bigint;
    v_now timestamptz := now();
    v_store text;
  BEGIN
    FOR r IN
      WITH lines AS (
        SELECT i.stock_store_id AS store_id, i.product_id, i.unit_cost_mm,
          greatest(public.pos_billed_to_smallest(i.billing_quantity_milliunits, i.unit_factor_milliunits)
            - COALESCE((SELECT sum(k.quantity_milliunits) FROM public.sale_pickups k
                WHERE k.customer_id = p_customer AND k.sale_item_id = i.id AND k.kind = 'CANCEL'), 0), 0)::bigint AS original,
          i.quantity_text, COALESCE(i.unit_factor_milliunits, 1000) AS factor
        FROM public.sale_items i WHERE i.customer_id = p_customer AND i.sale_id = p_sale_id
          AND i.stock_store_id IS NOT NULL
      ), totals AS (
        SELECT store_id, product_id, sum(original)::bigint AS original,
          sum(public.pos_stock_qty_now(p_customer, product_id, quantity_text, factor, original))::bigint AS target,
          sum(original::numeric * unit_cost_mm) AS value
        FROM lines GROUP BY store_id, product_id
      )
      SELECT t.*, COALESCE((SELECT sum(CASE WHEN m.kind = 'ADJUSTMENT_OUT'
          THEN -m.quantity_milliunits ELSE m.quantity_milliunits END)
        FROM public.stock_movements m WHERE m.customer_id = p_customer
          AND m.store_id = t.store_id AND m.product_id = t.product_id AND m.status = 'APPLIED'
          AND ((m.sale_id = p_sale_id AND m.kind = 'VOID_RESTORATION')
            OR m.operation_id = 'void-edit:' || p_sale_id)), 0)::bigint AS gave
      FROM totals t
    LOOP
      v_extra := r.target - r.gave;
      IF v_extra = 0 OR r.target = r.original THEN CONTINUE; END IF;
      v_store := COALESCE(v_store, r.store_id);
      v_cost := CASE WHEN r.target > 0 THEN round(r.value / r.target)::bigint END;
      v_moves := v_moves || jsonb_build_object(
        'id', v_op || ':' || r.store_id || ':' || r.product_id,
        'operation_id', v_op, 'kind', CASE WHEN v_extra > 0 THEN 'ADJUSTMENT_IN' ELSE 'ADJUSTMENT_OUT' END,
        'store_id', r.store_id, 'product_id', r.product_id, 'quantity_milliunits', abs(v_extra),
        'unit_cost_mm', CASE WHEN v_extra > 0 THEN v_cost END, 'occurred_at', v_now, 'created_at', v_now);
    END LOOP;
    IF jsonb_array_length(v_moves) > 0 THEN
      PERFORM public.pos_apply_stock_operation(p_customer, v_op, jsonb_build_object(
        'stock_operation', jsonb_build_object('kind', 'ADJUSTMENT', 'status', 'POSTED',
          'store_id', v_store, 'notes', 'Current unit size for void ' || p_sale_id,
          'source_kind', 'SALE_EDIT', 'source_id', v_op, 'created_by', p_user,
          'created_at', v_now, 'posted_at', v_now),
        'stocktake_lines', '[]'::jsonb, 'stock_movements', v_moves), p_user);
      FOR p IN
        WITH lines AS (
          SELECT i.product_id, i.unit_cost_mm, i.quantity_text, COALESCE(i.unit_factor_milliunits, 1000) AS factor,
            greatest(public.pos_billed_to_smallest(i.billing_quantity_milliunits, i.unit_factor_milliunits)
              - COALESCE((SELECT sum(k.quantity_milliunits) FROM public.sale_pickups k
                  WHERE k.customer_id = p_customer AND k.sale_item_id = i.id AND k.kind = 'CANCEL'), 0), 0)::bigint AS original
          FROM public.sale_items i WHERE i.customer_id = p_customer AND i.sale_id = p_sale_id
            AND i.stock_store_id IS NOT NULL
        )
        SELECT product_id, sum(public.pos_stock_qty_now(p_customer, product_id, quantity_text, factor, original))::bigint AS qty,
          sum(original::numeric * unit_cost_mm) AS value FROM lines GROUP BY product_id
        HAVING bool_or(public.pos_stock_qty_now(p_customer, product_id, quantity_text, factor, original) <> original)
      LOOP
        IF p.qty > 0 AND p.value IS NOT NULL THEN
          UPDATE public.pos_products SET avg_cost_mm = public.pos_cost_new_average(
            (v_before->p.product_id->>'qty')::bigint, (v_before->p.product_id->>'cost')::bigint,
            p.qty, round(p.value / p.qty)::bigint), received_at = v_now
          WHERE customer_id = p_customer AND id = p.product_id;
        END IF;
      END LOOP;
    END IF;
  END;
  -- End current size restoration.$new$);
END $do$;
DO $do$ BEGIN
  PERFORM public.pos_patch_function('public.pos_sale_edit_apply_base(uuid,text,jsonb)',
    $old$        + ((COALESCE(v_old_item->>'billing_quantity_milliunits', '0')::bigint
            * COALESCE(v_old_item->>'unit_factor_milliunits', '1000')::bigint + 500) / 1000)));$old$,
    $new$        + public.pos_stock_qty_now(p_customer, v_product_key, v_old_item->>'quantity_text',
          COALESCE(v_old_item->>'unit_factor_milliunits', '1000')::bigint,
          (COALESCE(v_old_item->>'billing_quantity_milliunits', '0')::bigint
            * COALESCE(v_old_item->>'unit_factor_milliunits', '1000')::bigint + 500) / 1000)));$new$);
  PERFORM public.pos_patch_function('public.pos_sale_edit_apply_base(uuid,text,jsonb)',
    $old$    v_kept_ids := v_kept_ids || v_item_id;$old$,
    $new$    v_kept_ids := v_kept_ids || v_item_id;
    -- A retained line keeps the factor it was billed with when its unit
    -- name is unchanged, even if the product's pack size has changed.
    SELECT COALESCE((oi.value->>'unit_factor_milliunits')::bigint, 1000)
      INTO v_factor FROM jsonb_array_elements(v_old_items) oi(value)
      WHERE oi.value->>'id' = v_old_id
        AND lower(btrim(regexp_replace(COALESCE(oi.value->>'quantity_text', ''),
          '^[[:space:]]*[0-9.,]+[[:space:]]*', ''))) = lower(v_unit_label);
    IF NOT FOUND THEN
      v_factor := COALESCE(NULLIF(v_line->>'unit_factor_milliunits', '')::bigint,
        v_factors[cardinality(v_factors) - v_unit_index]);
    END IF;
    v_base := (v_qty * v_factor + 500) / 1000;$new$);
  PERFORM public.pos_patch_function('public.pos_sale_edit_apply_base(uuid,text,jsonb)',
    $old$      to_jsonb(COALESCE((v_new_base_by_product->>v_product.id)::bigint, 0) + v_base));$old$,
    $new$      to_jsonb(COALESCE((v_new_base_by_product->>v_product.id)::bigint, 0)
        + public.pos_stock_qty_now(p_customer, v_product.id, v_unit_label, v_factor, v_base)));$new$);
  PERFORM public.pos_patch_function('public.pos_sale_edit_apply_base(uuid,text,jsonb)',
    $old$    v_cost_mm := (v_cost_by_product->>v_product_key)::bigint;$old$,
    $new$    v_cost_mm := (v_cost_by_product->>v_product_key)::bigint;
    SELECT public.pos_rescale_milliunits(v_cost_mm,
      public.pos_stock_qty_now(p_customer, v_product_key, si.quantity_text,
        COALESCE(si.unit_factor_milliunits, 1000), COALESCE(si.unit_factor_milliunits, 1000)),
      COALESCE(si.unit_factor_milliunits, 1000))
      INTO v_cost_mm FROM public.sale_items si
      WHERE si.customer_id = p_customer AND si.sale_id = v_sale_id AND si.product_id = v_product_key
      ORDER BY si.id LIMIT 1;
    v_cost_mm := COALESCE(v_cost_mm, (v_cost_by_product->>v_product_key)::bigint);$new$);
END $do$;
-- Approved void requests use a separate path to the same stock restoration.
DO $do$
DECLARE
  v_body text := pg_get_functiondef('public.pos_void_sale_credit_base(uuid,text,text,text)'::regprocedure);
  v_start int := strpos(v_body, '  -- The original restoration and edit reversal');
  v_end int := strpos(v_body, '  -- End current size restoration.');
  v_block text;
BEGIN
  IF v_start = 0 OR v_end <= v_start THEN RAISE EXCEPTION 'Missing void size block.'; END IF;
  v_block := replace(substr(v_body, v_start, v_end - v_start), 'p_sale_id', 'v_sale_id');
  PERFORM public.pos_patch_function('public.pos_approve_void_credit_base(uuid,text,text)',
    $old$  v_sale_id text;
  line record;$old$,
    $new$  v_sale_id text;
  v_before jsonb;
  line record;$new$);
  PERFORM public.pos_patch_function('public.pos_approve_void_credit_base(uuid,text,text)',
    $old$  PERFORM public.pos_approve_void_inventory_base(
    p_customer, p_user, p_request_id);$old$,
    $new$  SELECT COALESCE(jsonb_object_agg(x.product_id,
    jsonb_build_object('qty', x.qty, 'cost', x.avg_cost_mm)), '{}'::jsonb)
    INTO v_before FROM (
      SELECT p.id AS product_id, p.avg_cost_mm, COALESCE(sum(i.on_hand_milliunits), 0) AS qty
      FROM public.pos_products p
      LEFT JOIN public.store_inventory i ON i.customer_id = p.customer_id
        AND i.product_id = p.id AND i.deleted_at IS NULL
      WHERE p.customer_id = p_customer AND p.id IN (
        SELECT si.product_id FROM public.sale_items si JOIN public.void_requests r
          ON r.customer_id = si.customer_id AND r.sale_id = si.sale_id
        WHERE r.customer_id = p_customer AND r.id = p_request_id)
      GROUP BY p.id, p.avg_cost_mm
    ) x;
  PERFORM public.pos_approve_void_inventory_base(
    p_customer, p_user, p_request_id);$new$);
  PERFORM public.pos_patch_function('public.pos_approve_void_credit_base(uuid,text,text)',
    '  PERFORM public.pos_void_edit_stock(p_customer, p_user, v_sale_id);',
    '  PERFORM public.pos_void_edit_stock(p_customer, p_user, v_sale_id);' || chr(10) || v_block);
END $do$;
DO $do$ BEGIN
  PERFORM public.pos_patch_function('public.pos_list_waiting_pickups(uuid,text,text)',
    $old$    SELECT si.sale_id, si.id AS sale_item_id,
           si.product_name_snapshot,$old$,
    $new$    SELECT si.sale_id, si.id AS sale_item_id, si.product_id,
           si.product_name_snapshot,$new$);
  PERFORM public.pos_patch_function('public.pos_list_waiting_pickups(uuid,text,text)',
    $old$    SELECT l.sale_id, l.sale_item_id, l.product_name_snapshot,$old$,
    $new$    SELECT l.sale_id, l.sale_item_id, l.product_id, l.product_name_snapshot,$new$);
  PERFORM public.pos_patch_function('public.pos_list_waiting_pickups(uuid,text,text)',
    $old$             'sale_item_id', k.sale_item_id,
             'product_name', k.product_name_snapshot,$old$,
    $new$             'sale_item_id', k.sale_item_id, 'product_id', k.product_id,
             'product_name', k.product_name_snapshot,$new$);
END $do$;
DO $do$ BEGIN
  -- The cancel gave this money back already.
  PERFORM public.pos_patch_function('public.pos_salesman_sync_row(uuid,text,text,text,jsonb)',
    $old$    v_undone := CASE WHEN v_owner THEN public.pos_clamp_business_time(r->>'undone_at') END;
$old$, $new$    v_undone := CASE WHEN v_owner THEN public.pos_clamp_business_time(r->>'undone_at') END;
    IF v_undone > s.cancelled_at AND EXISTS (SELECT 1 FROM public.salesman_payments
        WHERE customer_id = p_customer AND id = p_id AND undone_at IS NULL) THEN
      RETURN 'REFUSED: This sale is cancelled.';
    END IF;
$new$);
END $do$;
DO $do$ BEGIN
  -- 7b: subtract UNDO_PICKUP from sale_pickups sums
  PERFORM public.pos_patch_function('public.pos_list_waiting_pickups(uuid,text,text)',
    $old$           COALESCE(SUM(pk.quantity_milliunits)
                    FILTER (WHERE pk.kind = 'PICKUP'), 0) AS collected,$old$,
    $new$           COALESCE(SUM(pk.quantity_milliunits)
                    FILTER (WHERE pk.kind = 'PICKUP'), 0)
         - COALESCE(SUM(pk.quantity_milliunits)
                    FILTER (WHERE pk.kind = 'UNDO_PICKUP'), 0) AS collected,$new$);
  PERFORM public.pos_patch_function('public.pos_pickup_cancel_core(uuid,text,text,jsonb,text,text,text,bigint)',
    $old$    SELECT COALESCE(SUM(pk.quantity_milliunits)
                    FILTER (WHERE pk.kind = 'PICKUP'), 0)
         + COALESCE(SUM(pk.quantity_milliunits)
                    FILTER (WHERE pk.kind = 'CANCEL'), 0)
      INTO v_used
    FROM public.sale_pickups pk
    WHERE pk.customer_id = p_customer AND pk.sale_item_id = v_item_id;$old$,
    $new$    v_used := public.pos_pickup_used(p_customer, v_item_id);$new$);
  PERFORM public.pos_patch_function('public.pos_record_pickup(uuid,text,text,jsonb)',
    $old$    SELECT COALESCE(SUM(pk.quantity_milliunits)
                    FILTER (WHERE pk.kind = 'PICKUP'), 0)
         + COALESCE(SUM(pk.quantity_milliunits)
                    FILTER (WHERE pk.kind = 'CANCEL'), 0)
      INTO v_used
    FROM public.sale_pickups pk
    WHERE pk.customer_id = p_customer AND pk.sale_item_id = v_item_id;$old$,
    $new$    v_used := public.pos_pickup_used(p_customer, v_item_id);$new$);
  PERFORM public.pos_patch_function('public.pos_pickup_sync_check(uuid,text,jsonb)',
    $old$    IF (v_line->>'quantity_milliunits')::bigint > COALESCE((
      SELECT public.pos_billed_to_smallest(si.billing_quantity_milliunits, si.unit_factor_milliunits)
        - COALESCE((SELECT SUM(k.quantity_milliunits) FROM public.sale_pickups k
            WHERE k.customer_id = p_customer AND k.sale_item_id = si.id), 0)
      FROM public.sale_items si
      WHERE si.customer_id = p_customer AND si.id = v_line->>'sale_item_id'), 0) THEN
      RAISE EXCEPTION 'These goods are not waiting any more.';
    END IF;$old$,
    $new$    IF upper(v_line->>'kind') = 'UNDO_PICKUP' THEN
      IF (v_line->>'quantity_milliunits')::bigint > COALESCE((
        SELECT COALESCE(SUM(CASE k.kind WHEN 'PICKUP' THEN k.quantity_milliunits WHEN 'UNDO_PICKUP' THEN -k.quantity_milliunits ELSE 0 END), 0)
        FROM public.sale_pickups k
        WHERE k.customer_id = p_customer AND k.sale_item_id = v_line->>'sale_item_id'), 0) THEN
        RAISE EXCEPTION 'Undo exceeds the picked up quantity.';
      END IF;
    ELSIF (v_line->>'quantity_milliunits')::bigint > COALESCE((
      SELECT public.pos_billed_to_smallest(si.billing_quantity_milliunits, si.unit_factor_milliunits)
        - public.pos_pickup_used(p_customer, si.id)
      FROM public.sale_items si
      WHERE si.customer_id = p_customer AND si.id = v_line->>'sale_item_id'), 0) THEN
      RAISE EXCEPTION 'These goods are not waiting any more.';
    END IF;$new$);
  PERFORM public.pos_patch_function('public.pos_sync_apply_inventory_base(uuid,integer,text)',
    $old$        PERFORM public.pos_pickup_sync_check(p_customer, rec.entity_id, rec.payload);$old$,
    $new$        IF upper(sp->>'kind') = 'UNDO_PICKUP' THEN
          PERFORM public.pos_salesman_require_owner(p_customer, v_actor_id);
        END IF;
        PERFORM public.pos_pickup_sync_check(p_customer, rec.entity_id, rec.payload);$new$);
  PERFORM public.pos_patch_function('public.pos_take_picklist_pickup_item(uuid,text,text,text,integer)',
    $old$  SELECT COALESCE(SUM(pk.quantity_milliunits)
                  FILTER (WHERE pk.kind = 'PICKUP'), 0)
       + COALESCE(SUM(pk.quantity_milliunits)
                  FILTER (WHERE pk.kind = 'CANCEL'), 0)
    INTO v_used
  FROM public.sale_pickups pk
  WHERE pk.customer_id = p_customer AND pk.sale_item_id = v_item.sale_item_id;$old$,
    $new$  v_used := public.pos_pickup_used(p_customer, v_item.sale_item_id);$new$);
  PERFORM public.pos_patch_function('public.pos_sale_edit_apply_base(uuid,text,jsonb)',
    $old$    SELECT COALESCE(SUM(pk.quantity_milliunits), 0) INTO v_used
      FROM public.sale_pickups pk
     WHERE pk.customer_id = p_customer AND pk.sale_item_id = v_old_id;$old$,
    $new$    v_used := public.pos_pickup_used(p_customer, v_old_id);$new$);
  PERFORM public.pos_patch_function('public.pos_sync_apply_inventory_base(uuid,integer,text)',
    $old$            CEIL((GREATEST(0, (SELECT COALESCE(SUM(k.quantity_milliunits), 0)
                FROM public.sale_pickups k
                WHERE k.customer_id = p_customer AND k.sale_item_id = pi->>'sale_item_id'
                  AND k.kind = 'PICKUP')$old$,
    $new$            CEIL((GREATEST(0, (SELECT COALESCE(SUM(CASE k.kind WHEN 'PICKUP' THEN k.quantity_milliunits WHEN 'UNDO_PICKUP' THEN -k.quantity_milliunits ELSE 0 END), 0)
                FROM public.sale_pickups k
                WHERE k.customer_id = p_customer AND k.sale_item_id = pi->>'sale_item_id')$new$);
  PERFORM public.pos_patch_function('public.pos_sync_apply_inventory_base(uuid,integer,text)',
    $old$            - (SELECT COALESCE(SUM(k.quantity_milliunits), 0) FROM public.sale_pickups k
                WHERE k.customer_id = p_customer AND k.sale_item_id = si.id)) AS too_much$old$,
    $new$            - public.pos_pickup_used(p_customer, si.id)) AS too_much$new$);
  PERFORM public.pos_patch_function('public.pos_give_picklist_items(uuid,text,text,jsonb)',
    $old$      SELECT v_line.ordered - COALESCE(SUM(pk.quantity_milliunits), 0)
        INTO v_waiting
      FROM public.sale_pickups pk
      WHERE pk.customer_id = p_customer
        AND pk.sale_item_id = v_item.sale_item_id;$old$,
    $new$      v_waiting := v_line.ordered - public.pos_pickup_used(p_customer, v_item.sale_item_id);$new$);
  -- 7d: undo give on Salesman goods
  PERFORM public.pos_patch_function('public.pos_salesman_sync_row(uuid,text,text,text,jsonb)',
    $old$  IF r->>'cancelled_at' IS NOT NULL AND s.cancelled_at IS NULL AND v_owner THEN
    v_step := 'cancel';
  ELSIF r->>'given_at' IS NOT NULL AND s.given_at IS NULL THEN
    v_step := 'give';
  END IF;$old$,
    $new$  IF r->>'cancelled_at' IS NOT NULL AND s.cancelled_at IS NULL AND v_owner THEN
    v_step := 'cancel';
  ELSIF r->>'give_undone_at' IS NOT NULL AND v_owner AND s.given_at IS NOT NULL
     AND (r->>'give_undone_at')::timestamptz > s.given_at THEN
    IF EXISTS (SELECT 1 FROM public.salesman_returns WHERE customer_id = p_customer AND sale_id = p_id) THEN
      RETURN 'REFUSED: Some of these goods came back already.';
    END IF;
    v_step := 'undo_give';
  ELSIF r->>'given_at' IS NOT NULL AND s.given_at IS NULL
     AND COALESCE((r->>'given_at')::timestamptz > GREATEST(
       (r->>'give_undone_at')::timestamptz, s.give_undone_at), true) THEN
    -- A device that did not know of the undo still sends the old "given".
    v_step := 'give';
  END IF;$new$);
  PERFORM public.pos_patch_function('public.pos_salesman_sync_row(uuid,text,text,text,jsonb)',
    $old$  ELSIF v_step = 'give' THEN
    PERFORM public.pos_require_any_feature(p_customer, p_actor,
      ARRAY['warehouse', 'warehouse_fill', 'bulk_orders_take']);
    IF n.released_at IS NULL THEN RAISE EXCEPTION 'This sale is not released.'; END IF;
    n.given_at := (r->>'given_at')::timestamptz;
    n.given_by := p_actor;
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_SALE_GIVEN', 'Gave', p_id);$old$,
    $new$  ELSIF v_step = 'undo_give' THEN
    -- Undone and given again without internet arrives as one row.
    n.given_at := CASE WHEN (r->>'given_at')::timestamptz > (r->>'give_undone_at')::timestamptz
      THEN (r->>'given_at')::timestamptz END;
    n.given_by := CASE WHEN n.given_at IS NOT NULL THEN p_actor END;
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_GIVE_UNDONE', 'Undid giving', p_id);
    UPDATE public.salesman_sales SET give_undone_by = p_actor,
      give_undone_at = (r->>'give_undone_at')::timestamptz
    WHERE customer_id = p_customer AND id = p_id;
  ELSIF v_step = 'give' THEN
    PERFORM public.pos_require_any_feature(p_customer, p_actor,
      ARRAY['warehouse', 'warehouse_fill', 'bulk_orders_take']);
    IF n.released_at IS NULL THEN RAISE EXCEPTION 'This sale is not released.'; END IF;
    n.given_at := (r->>'given_at')::timestamptz;
    n.given_by := p_actor;
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_SALE_GIVEN', 'Gave', p_id);$new$);
  PERFORM public.pos_patch_function('public.pos_salesman_sync_row(uuid,text,text,text,jsonb)',
    $old$    IF s.given_at IS NULL THEN RETURN 'DEFERRED: the goods are not given yet.'; END IF;$old$,
    $new$    IF s.give_undone_at IS NOT NULL AND s.given_at IS NULL THEN
      RETURN 'REFUSED: The goods are not given yet.';
    END IF;
    IF s.given_at IS NULL THEN RETURN 'DEFERRED: the goods are not given yet.'; END IF;$new$);
  PERFORM public.pos_patch_function('public.pos_salesman_write(uuid,text,text,jsonb)',
    $old$  ELSIF p_action = 'cancel_salesman_sale' THEN$old$,
    $new$  ELSIF p_action = 'undo_give_salesman_sale' THEN
    IF s.given_at IS NULL THEN RAISE EXCEPTION 'The goods are not given yet.'; END IF;
    IF EXISTS (SELECT 1 FROM public.salesman_returns
        WHERE customer_id = p_customer AND sale_id = v_id) THEN
      RAISE EXCEPTION 'Some of these goods came back already.';
    END IF;
    UPDATE public.salesman_sales SET given_at = NULL, given_by = NULL,
      give_undone_at = now(), give_undone_by = p_actor, updated_at = now()
    WHERE customer_id = p_customer AND id = v_id;
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_GIVE_UNDONE', 'Undid giving', v_id);

  ELSIF p_action = 'cancel_salesman_sale' THEN$new$);
END $do$;
-- Who changed prices, items and customers. The same words the device writes
-- (audit_changes.dart). The same message twice changes nothing, so logs once.
CREATE FUNCTION public.pos_audit_money(p text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$
  SELECT COALESCE(to_char(p::numeric / 100, 'FM999,999,999,999,990.00'), 'none') $$;

CREATE FUNCTION public.pos_audit_write(p_customer uuid, p_actor text, p_action text, p_details text) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path TO '' AS $$
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details)
  SELECT gen_random_uuid()::text, p_customer, p_actor, p_action, p_details
  WHERE p_actor IS NOT NULL $$;

CREATE FUNCTION public.pos_log_product(p_customer uuid, p_actor text, p_old jsonb, p_new jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $$
DECLARE
  v_name text := p_new->>'name';
  v_was bigint := COALESCE((p_old->>'bought_price_minor_units')::bigint, 0);
  v_now bigint := COALESCE((p_new->>'bought_price_minor_units')::bigint, 0);
  v_live_was boolean := COALESCE(p_old->>'is_active', '1') <> '0' AND p_old->>'deleted_at' IS NULL;
  v_live boolean := COALESCE(p_new->>'is_active', '1') <> '0' AND p_new->>'deleted_at' IS NULL;
  v_changes text;
BEGIN
  IF p_new IS NULL THEN RETURN; END IF;
  IF p_old IS NULL THEN
    PERFORM public.pos_audit_write(p_customer, p_actor, 'PRODUCT_CREATED',
      v_name || ': added, selling price ' || public.pos_audit_money(p_new->>'selling_price_minor_units') || ' Br');
  ELSE
    SELECT string_agg(f.label || ' ' || CASE WHEN f.money
        THEN public.pos_audit_money(p_old->>f.col) || ' to ' || public.pos_audit_money(p_new->>f.col) || ' Br'
        ELSE COALESCE(NULLIF(btrim(p_old->>f.col), ''), 'none') || ' to ' || COALESCE(NULLIF(btrim(p_new->>f.col), ''), 'none')
      END, ', ' ORDER BY f.n)
    INTO v_changes
    FROM (VALUES (1, 'name', 'name', false), (2, 'code', 'code', false),
      (3, 'selling_price_minor_units', 'selling price', true),
      (4, 'discount_price_minor_units', 'discount', true),
      (5, 'workers_price_minor_units', 'workers'' price', true)) AS f(n, col, label, money)
    WHERE p_old->>f.col IS DISTINCT FROM p_new->>f.col;
    IF v_changes IS NOT NULL THEN
      PERFORM public.pos_audit_write(p_customer, p_actor, 'PRODUCT_UPDATED', v_name || ': ' || v_changes);
    END IF;
    IF v_live <> v_live_was THEN
      PERFORM public.pos_audit_write(p_customer, p_actor,
        CASE WHEN v_live THEN 'PRODUCT_RESTORED' ELSE 'PRODUCT_DELETED' END,
        v_name || CASE WHEN v_live THEN ': brought back' ELSE ': removed' END);
    END IF;
  END IF;
  IF v_now <> v_was THEN
    PERFORM public.pos_audit_write(p_customer, p_actor, 'PRODUCT_COST_CHANGED',
      v_name || ': bought price ' || public.pos_audit_money(v_was::text) || ' to ' || public.pos_audit_money(v_now::text) || ' Br');
  END IF;
END $$;

CREATE FUNCTION public.pos_log_customer(p_customer uuid, p_actor text, p_old jsonb, p_new jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $$
DECLARE
  v_name text := p_new->>'name';
  v_changes text;
BEGIN
  IF p_new IS NULL THEN RETURN; END IF;
  IF p_old IS NULL THEN
    PERFORM public.pos_audit_write(p_customer, p_actor, 'CUSTOMER_CREATED', v_name || ': added');
  ELSIF p_old->>'deleted_at' IS NULL AND p_new->>'deleted_at' IS NOT NULL THEN
    PERFORM public.pos_audit_write(p_customer, p_actor, 'CUSTOMER_DELETED', v_name || ': removed');
  ELSE
    SELECT string_agg(f.col || ' ' || COALESCE(NULLIF(btrim(p_old->>f.col), ''), 'none')
        || ' to ' || COALESCE(NULLIF(btrim(p_new->>f.col), ''), 'none'), ', ' ORDER BY f.n)
    INTO v_changes
    FROM (VALUES (1, 'name'), (2, 'phone'), (3, 'notes')) AS f(n, col)
    WHERE COALESCE(btrim(p_old->>f.col), '') IS DISTINCT FROM COALESCE(btrim(p_new->>f.col), '');
    IF v_changes IS NOT NULL THEN
      PERFORM public.pos_audit_write(p_customer, p_actor, 'CUSTOMER_UPDATED', v_name || ': ' || v_changes);
    END IF;
  END IF;
END $$;

REVOKE ALL ON FUNCTION public.pos_audit_money(text), public.pos_audit_write(uuid,text,text,text),
  public.pos_log_product(uuid,text,jsonb,jsonb), public.pos_log_customer(uuid,text,jsonb,jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_audit_money(text), public.pos_audit_write(uuid,text,text,text),
  public.pos_log_product(uuid,text,jsonb,jsonb), public.pos_log_customer(uuid,text,jsonb,jsonb)
  TO service_role;
DO $do$ BEGIN
  PERFORM public.pos_patch_function('public.pos_sync_apply_inventory_base(uuid,integer,text)',
    $old$  v_actor_id       text;$old$,
    $new$  v_actor_id       text;
  v_audit_old      jsonb;$new$);
  PERFORM public.pos_patch_function('public.pos_sync_apply_inventory_base(uuid,integer,text)',
    $old$        INSERT INTO public.pos_products (
          id, customer_id, name, code, category, unit,$old$,
    $new$        v_audit_old := (SELECT to_jsonb(p) FROM public.pos_products p
          WHERE p.customer_id = p_customer AND p.id = rec.entity_id);
        INSERT INTO public.pos_products (
          id, customer_id, name, code, category, unit,$new$);
  PERFORM public.pos_patch_function('public.pos_sync_apply_inventory_base(uuid,integer,text)',
    $old$        WHERE public.pos_products.updated_at IS NULL
           OR public.pos_products.updated_at < EXCLUDED.updated_at;$old$,
    $new$        WHERE public.pos_products.updated_at IS NULL
           OR public.pos_products.updated_at < EXCLUDED.updated_at;
        PERFORM public.pos_log_product(p_customer, v_actor_id, v_audit_old,
          (SELECT to_jsonb(p) FROM public.pos_products p
            WHERE p.customer_id = p_customer AND p.id = rec.entity_id));$new$);
  PERFORM public.pos_patch_function('public.pos_sync_apply_inventory_base(uuid,integer,text)',
    $old$        INSERT INTO public.pos_customers
          (customer_id, id, name, phone, notes, created_at, updated_at, deleted_at)$old$,
    $new$        v_audit_old := (SELECT to_jsonb(cu) FROM public.pos_customers cu
          WHERE cu.customer_id = p_customer AND cu.id = rec.entity_id);
        INSERT INTO public.pos_customers
          (customer_id, id, name, phone, notes, created_at, updated_at, deleted_at)$new$);
  PERFORM public.pos_patch_function('public.pos_sync_apply_inventory_base(uuid,integer,text)',
    $old$           OR EXCLUDED.updated_at > public.pos_customers.updated_at;$old$,
    $new$           OR EXCLUDED.updated_at > public.pos_customers.updated_at;
        PERFORM public.pos_log_customer(p_customer, v_actor_id, v_audit_old,
          (SELECT to_jsonb(cu) FROM public.pos_customers cu
            WHERE cu.customer_id = p_customer AND cu.id = rec.entity_id));$new$);
  -- A sale a till made before it heard of a carton size change is kept at the
  -- size it was sold with. The web, which is always online, is still refused.
  PERFORM public.pos_patch_function('public.pos_create_sale_unchecked(uuid,text,text,text,text,jsonb,text,bigint,bigint,text,text)',
    $old$      IF v_factors IS NOT NULL
         AND NOT (v_factor = ANY(v_factors)) THEN$old$,
    $new$      IF v_factors IS NOT NULL
         AND NOT (v_factor = ANY(v_factors))
         AND NOT (v_factor > 0 AND COALESCE(
           pg_catalog.current_setting('pos.synced_sale', true), '') = '1') THEN$new$);
  PERFORM public.pos_patch_function('public.pos_sync_apply_inventory_base(uuid,integer,text)',
    $old$        v_sale_result := public.pos_create_sale($old$,
    $new$        PERFORM pg_catalog.set_config('pos.synced_sale', '1', true);
        v_sale_result := public.pos_create_sale($new$);
END $do$;
DROP FUNCTION public.pos_patch_function(text,text,text);

CREATE FUNCTION public.pos_undo_give_picklist_item(
  p_customer uuid, p_actor text, p_picklist_id text, p_item_id text, p_qty integer
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $$
DECLARE
  v_header record;
  v_item   public.picklist_items%ROWTYPE;
  v_line   record;
  v_taken  integer;
  v_back   bigint;
  v_status text;
  v_op     text;
BEGIN
  PERFORM public.pos_salesman_require_owner(p_customer, p_actor);
  IF COALESCE(p_qty, 0) <= 0 THEN
    RAISE EXCEPTION 'Enter a quantity above zero.';
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));
  SELECT p.*, s.status AS sale_status INTO v_header FROM public.picklists p
  LEFT JOIN public.sales s ON s.customer_id = p.customer_id AND s.id = p.sale_id
  WHERE p.customer_id = p_customer AND p.id = p_picklist_id AND p.deleted_at IS NULL
  FOR UPDATE OF p;
  IF NOT FOUND THEN RAISE EXCEPTION 'Picklist not found.'; END IF;
  IF v_header.sale_status = 'VOIDED' THEN RAISE EXCEPTION 'This sale is voided.'; END IF;
  SELECT * INTO v_item FROM public.picklist_items
  WHERE customer_id = p_customer AND id = p_item_id AND picklist_id = p_picklist_id
    AND deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Item not found.'; END IF;
  IF p_qty > v_item.taken_qty THEN
    RAISE EXCEPTION 'Only % can be undone.',
      trim_scale(v_item.taken_qty::numeric / v_item.qty_scale);
  END IF;
  v_taken := v_item.taken_qty - p_qty;

  -- A swap or return can take the line off its sale after it was given:
  -- there is nothing left to give again.
  IF v_header.sale_id IS NOT NULL AND v_taken < v_item.requested_qty
     AND NOT EXISTS (SELECT 1 FROM public.sale_items si
       WHERE si.customer_id = p_customer AND si.sale_id = v_header.sale_id
         AND si.id IN (v_item.sale_item_id, replace(v_item.id, 'auto:', ''))) THEN
    RAISE EXCEPTION 'This item is no longer on the sale.';
  END IF;

  -- ቀሪ እቃ: the hand-over and the move between the stores go back too, with
  -- the same parts that pos_give_picklist_items wrote.
  SELECT si.* INTO v_line FROM public.sale_items si
  JOIN public.sales sa ON sa.customer_id = si.customer_id AND sa.id = si.sale_id
  WHERE si.customer_id = p_customer AND si.id = v_item.sale_item_id AND sa.collect_later;
  IF FOUND AND COALESCE(v_item.pickup_milliunits, 0) > 0 AND v_item.requested_qty > 0 THEN
    v_back := v_item.pickup_milliunits * LEAST(v_item.taken_qty, v_item.requested_qty)
                / v_item.requested_qty
            - v_item.pickup_milliunits * LEAST(v_taken, v_item.requested_qty)
                / v_item.requested_qty;
    IF v_back > 0 THEN
      IF v_item.pickup_store_id <> v_line.stock_store_id THEN
        v_op := gen_random_uuid()::text;
        PERFORM public.pos_apply_stock_operation(p_customer, v_op, jsonb_build_object(
          'stock_operation', jsonb_build_object(
            'kind', 'TRANSFER', 'status', 'POSTED',
            'store_id', v_line.stock_store_id, 'to_store_id', v_item.pickup_store_id,
            'notes', 'PICKUP_TO_WAREHOUSE', 'source_kind', 'PICKUP_TO_WAREHOUSE',
            'source_id', v_item.id, 'created_by', p_actor,
            'created_at', now(), 'posted_at', now()),
          'stock_movements', jsonb_build_array(
            jsonb_build_object('id', v_op || ':0', 'operation_id', v_op,
              'kind', 'TRANSFER_OUT', 'store_id', v_line.stock_store_id,
              'product_id', v_line.product_id, 'quantity_milliunits', v_back,
              'occurred_at', now(), 'created_at', now()),
            jsonb_build_object('id', v_op || ':1', 'operation_id', v_op,
              'kind', 'TRANSFER_IN', 'store_id', v_item.pickup_store_id,
              'product_id', v_line.product_id, 'quantity_milliunits', v_back,
              'occurred_at', now(), 'created_at', now()))), p_actor);
      END IF;
      INSERT INTO public.sale_pickups (customer_id, id, sale_id, sale_item_id, kind,
        quantity_milliunits, refund_minor_units, created_by, created_at, received_at)
      VALUES (p_customer, gen_random_uuid()::text, v_line.sale_id, v_line.id, 'UNDO_PICKUP',
        v_back, 0, p_actor, now(), now());
    END IF;
  END IF;

  UPDATE public.picklist_items SET taken_qty = v_taken, undone_qty = undone_qty + p_qty,
    updated_at = GREATEST(now(), updated_at + interval '1 microsecond')
  WHERE customer_id = p_customer AND id = v_item.id;
  SELECT CASE
    WHEN bool_and(taken_qty >= requested_qty) THEN 'COMPLETED'
    WHEN bool_and(taken_qty <= 0) THEN 'PENDING'
    ELSE 'PARTIAL' END INTO v_status
  FROM public.picklist_items
  WHERE customer_id = p_customer AND picklist_id = p_picklist_id AND deleted_at IS NULL;
  UPDATE public.picklists SET status = v_status,
    updated_at = GREATEST(now(), updated_at + interval '1 microsecond')
  WHERE customer_id = p_customer AND id = p_picklist_id;
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details)
  VALUES (gen_random_uuid()::text, p_customer, p_actor, 'PICKLIST_GIVE_UNDONE',
    format('Undid giving %s %s of %s to %s.',
      trim_scale(p_qty::numeric / v_item.qty_scale), COALESCE(v_item.unit, ''),
      v_item.product_name, v_header.customer_name));
  RETURN jsonb_build_object('id', v_item.id, 'picklist_id', p_picklist_id,
    'taken_qty', v_taken, 'undone_qty', v_item.undone_qty + p_qty, 'status', v_status);
END;
$$;

REVOKE ALL ON FUNCTION public.pos_warehouse_ask(uuid,text,bigint) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_warehouse_ask(uuid,text,bigint) TO service_role;
REVOKE ALL ON FUNCTION public.pos_bulk_order_refund(uuid,text,text,bigint,bigint,text,bigint,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_refund(uuid,text,text,bigint,bigint,text,bigint,text,text) TO service_role;

REVOKE ALL ON FUNCTION public.pos_stock_qty_now(uuid,text,text,bigint,bigint) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_stock_qty_now(uuid,text,text,bigint,bigint) TO service_role;
REVOKE ALL ON FUNCTION public.pos_undo_give_picklist_item(uuid,text,text,text,integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_undo_give_picklist_item(uuid,text,text,text,integer) TO service_role;
REVOKE ALL ON FUNCTION public.pos_pickup_used(uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_pickup_used(uuid,text) TO service_role;

CREATE FUNCTION public.pos_undo_pickup(
  p_customer uuid,
  p_actor text,
  p_sale_id text,
  p_sale_item_id text,
  p_qty bigint
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $$
DECLARE
  v_sale public.sales%ROWTYPE;
  v_item public.sale_items%ROWTYPE;
  v_picked bigint;
  v_wh_given bigint;
  v_hand bigint;
  v_id text := gen_random_uuid()::text;
BEGIN
  PERFORM public.pos_salesman_require_owner(p_customer, p_actor);
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));
  IF COALESCE(p_qty, 0) <= 0 THEN
    RAISE EXCEPTION 'Enter a quantity above zero.' USING ERRCODE = 'P0001';
  END IF;
  SELECT * INTO v_sale FROM public.sales
  WHERE customer_id = p_customer AND id = p_sale_id FOR UPDATE;
  IF v_sale.id IS NULL THEN
    RAISE EXCEPTION 'Sale not found.' USING ERRCODE = 'P0002';
  END IF;
  IF v_sale.status = 'VOIDED' THEN
    RAISE EXCEPTION 'This sale is voided.' USING ERRCODE = 'P0001';
  END IF;
  SELECT * INTO v_item FROM public.sale_items
  WHERE customer_id = p_customer AND id = p_sale_item_id AND sale_id = p_sale_id;
  IF v_item.id IS NULL THEN
    RAISE EXCEPTION 'Sale line not found.' USING ERRCODE = 'P0002';
  END IF;
  SELECT COALESCE(SUM(CASE kind WHEN 'PICKUP' THEN quantity_milliunits WHEN 'UNDO_PICKUP' THEN -quantity_milliunits ELSE 0 END), 0)
    INTO v_picked
  FROM public.sale_pickups
  WHERE customer_id = p_customer AND sale_item_id = p_sale_item_id;
  SELECT COALESCE(SUM(pickup_milliunits * taken_qty / requested_qty), 0)
    INTO v_wh_given
  FROM public.picklist_items
  WHERE customer_id = p_customer AND sale_item_id = p_sale_item_id
    AND deleted_at IS NULL AND pickup_milliunits > 0 AND requested_qty > 0;
  v_hand := GREATEST(v_picked - v_wh_given, 0);
  IF p_qty > v_hand THEN
    IF v_wh_given > 0 THEN
      RAISE EXCEPTION '% were given from the Warehouse list. Undo them there.',
        trim_scale(v_wh_given::numeric / 1000) USING ERRCODE = 'P0001';
    END IF;
    RAISE EXCEPTION 'Only % can be undone.', trim_scale(v_hand::numeric / 1000) USING ERRCODE = 'P0001';
  END IF;
  INSERT INTO public.sale_pickups (
    customer_id, id, sale_id, sale_item_id, kind, quantity_milliunits, created_by, created_at, received_at
  ) VALUES (
    p_customer, v_id, p_sale_id, p_sale_item_id, 'UNDO_PICKUP', p_qty, p_actor, now(), now()
  );
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details)
  VALUES (gen_random_uuid()::text, p_customer, p_actor, 'PICKUP_UNDONE',
    format('Undid handing over %s of %s to %s.', trim_scale(p_qty::numeric / 1000),
      v_item.product_name_snapshot, COALESCE(v_sale.customer_name, 'the customer')));
  RETURN jsonb_build_object('id', v_id, 'quantity_milliunits', p_qty);
END;
$$;
REVOKE ALL ON FUNCTION public.pos_undo_pickup(uuid,text,text,text,bigint) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_undo_pickup(uuid,text,text,text,bigint) TO service_role;
