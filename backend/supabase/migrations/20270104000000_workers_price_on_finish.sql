-- The workers' price of a faktur is recorded once, in full, when the faktur is
-- finished (everything given or sent to ቀሪ እቃ). Giving ቀሪ እቃ later adds
-- nothing; only goods refunded before they are taken are deducted.

CREATE INDEX workers_pay_entries_source ON public.workers_pay_entries USING btree (customer_id, source_id);

-- Brings the ledger of one faktur to what its lines are worth. Rows of the old
-- rule (one per Give) count as recorded, so nothing is paid twice.
-- Mirrors SqfliteBulkOrderRepository._recordWorkersPay.
CREATE FUNCTION public.pos_faktur_workers_pay(p_customer uuid, p_actor text, p_order_id text, p_at timestamptz) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  l record;
  v_finished boolean;
  v_label text;
  v_n bigint;
BEGIN
  SELECT CASE WHEN order_no IS NOT NULL THEN 'F-' || lpad(order_no::text, 5, '0')
              ELSE 'F-' || upper(left(id, 6)) END
    INTO v_label
    FROM public.bulk_orders WHERE customer_id = p_customer AND id = p_order_id FOR UPDATE;
  v_finished := NOT EXISTS (
    SELECT 1 FROM public.bulk_order_lines b
     WHERE b.customer_id = p_customer AND b.order_id = p_order_id AND b.deleted_at IS NULL
       AND b.quantity_milliunits - b.cancelled_milliunits > public.pos_bulk_order_line_taken(p_customer, b.id)
       AND NOT EXISTS (SELECT 1 FROM public.bulk_order_takes t
         WHERE t.customer_id = p_customer AND t.line_id = b.id AND t.kind = 'LATER'));
  FOR l IN
    SELECT b.id, b.product_name_snapshot,
           CASE WHEN b.deleted_at IS NULL THEN
             (b.workers_price_minor_units * (b.quantity_milliunits - b.cancelled_milliunits) + 500) / 1000
           ELSE 0 END - COALESCE(r.amount, 0) AS due,
           COALESCE(r.n, 0) AS n
      FROM public.bulk_order_lines b
      CROSS JOIN LATERAL (
        SELECT SUM(w.amount_minor_units)::bigint AS amount,
               COUNT(*) FILTER (WHERE w.source_id = b.id) AS n
          FROM public.workers_pay_entries w
         WHERE w.customer_id = p_customer AND w.kind IN ('BULK_LOAD', 'BULK_RETURN')
           AND w.source_id = ANY (ARRAY(
             SELECT t.id FROM public.bulk_order_takes t
              WHERE t.customer_id = p_customer AND t.line_id = b.id) || b.id)) r
     WHERE b.customer_id = p_customer AND b.order_id = p_order_id
     ORDER BY b.line_no, b.id
  LOOP
    CONTINUE WHEN l.due = 0 OR (l.due > 0 AND NOT v_finished);
    v_n := l.n;
    WHILE EXISTS (SELECT 1 FROM public.workers_pay_entries
      WHERE customer_id = p_customer AND id = 'wp:faktur:' || l.id || ':' || v_n) LOOP
      v_n := v_n + 1;
    END LOOP;
    INSERT INTO public.workers_pay_entries (
      customer_id, id, kind, source_id, amount_minor_units, note, created_by, created_at)
    VALUES (
      p_customer, 'wp:faktur:' || l.id || ':' || v_n,
      CASE WHEN l.due > 0 THEN 'BULK_LOAD' ELSE 'BULK_RETURN' END,
      l.id, l.due,
      CASE WHEN l.due > 0 THEN '' ELSE 'Refund ' END || v_label || ' · ' || l.product_name_snapshot,
      p_actor, p_at);
  END LOOP;
END $$;
REVOKE ALL ON FUNCTION public.pos_faktur_workers_pay(uuid, text, text, timestamptz) FROM PUBLIC, anon, authenticated;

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
  PERFORM public.pos_patch_function('public.pos_bulk_order_take_core(uuid,text,jsonb,boolean)',
    $old$  -- One BULK_LOAD / BULK_RETURN entry per TAKE/RETURN, deterministic
  -- id, in the same transaction. LATER writes no workers' pay.
  IF v_kind IN ('TAKE', 'RETURN') THEN
    v_label := CASE WHEN v_order.order_no IS NOT NULL
      THEN 'F-' || lpad(v_order.order_no::text, 5, '0')
      ELSE 'F-' || upper(left(v_order.id, 6)) END;
    v_qty_text := trim(to_char(v_qty / 1000.0, 'FM9999999990.999')
      || ' ' || COALESCE(v_line.unit_label, ''));
    v_workers := CASE WHEN v_kind = 'TAKE' THEN 1 ELSE -1 END
      * ((v_line.workers_price_minor_units * v_qty + 500) / 1000);
    INSERT INTO public.workers_pay_entries (
      customer_id, id, kind, source_id, amount_minor_units, note,
      created_by, created_at)
    VALUES (
      p_customer,
      CASE WHEN v_kind = 'TAKE' THEN 'wp:load:' || v_id
           ELSE 'wp:return:' || v_id END,
      CASE WHEN v_kind = 'TAKE' THEN 'BULK_LOAD' ELSE 'BULK_RETURN' END,
      v_id, v_workers,
      CASE WHEN v_kind = 'TAKE' THEN '' ELSE 'Return ' END
        || v_label || ' · ' || v_line.product_name_snapshot || ' ' || v_qty_text,
      p_actor, v_created_at)
    ON CONFLICT (customer_id, id) DO NOTHING;
  END IF;$old$,
    $new$  PERFORM public.pos_faktur_workers_pay(p_customer, p_actor, v_order_id, v_created_at);$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_cancel_lines(uuid,text,text,jsonb,text,text,bigint)',
    $old$  PERFORM public.pos_bulk_order_reserve_web(
    p_customer, p_actor, p_order_id, v_before);$old$,
    $new$  PERFORM public.pos_faktur_workers_pay(p_customer, p_actor, p_order_id, now());
  PERFORM public.pos_bulk_order_reserve_web(
    p_customer, p_actor, p_order_id, v_before);$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_save_core(uuid,text,jsonb,boolean)',
    $old$  -- A faktur is checked at create; uncheck refunds first and$old$,
    $new$  PERFORM public.pos_faktur_workers_pay(p_customer, p_actor, v_id, v_updated_at);

  -- A faktur is checked at create; uncheck refunds first and$new$);
  -- A device copy of a faktur row that the cloud did not write itself (an app
  -- of the old rule, or a Give that was refused) is kept as zero, so the next
  -- pull sets that device right.
  PERFORM public.pos_patch_function('public.pos_sync_apply_inventory_base(uuid,integer,text)',
    $old$          NULL;  -- the server writes these itself inside the purchase /
                 -- edit / take cores with the same id; the device copy is
                 -- ignored$old$,
    $new$          -- The server writes these itself; the device copy is ignored.
          IF wp->>'kind' IN ('BULK_LOAD', 'BULK_RETURN') THEN
            INSERT INTO public.workers_pay_entries (
              customer_id, id, kind, source_id, amount_minor_units, note,
              created_by, created_at)
            VALUES (
              p_customer, rec.entity_id, wp->>'kind', wp->>'source_id',
              0, wp->>'note', v_actor_id,
              COALESCE((wp->>'created_at')::timestamptz, now()))
            ON CONFLICT (customer_id, id) DO NOTHING;
          END IF;$new$);
END $do$;

DROP FUNCTION public.pos_patch_function(text, text, text);
