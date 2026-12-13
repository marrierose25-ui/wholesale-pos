-- Web stock operations (owner decision 2026-12-13: web and app do the same).
--
-- The browser build posts adjustments, transfers and stocktakes through
-- pos-api, which builds the same aggregate a native till pushes and hands it
-- to pos_apply_stock_operation. Confirming a stocktake needs the stale-count
-- guard the native repository runs (every line's live balance must still
-- equal its count-time snapshot), and that check has to hold the stock rows
-- while the movements post, so it lives here:
--
--   pos_confirm_stocktake(customer, actor, operation id)
--     DRAFT -> POSTED with STOCKTAKE_IN/OUT movements for each non-zero
--     counted - system delta. POSTED again is a no-op (idempotent retry);
--     CANCELLED, a non-stocktake, or a stale line is refused.

CREATE OR REPLACE FUNCTION public.pos_confirm_stocktake(
  p_customer uuid,
  p_actor text,
  p_operation_id text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_op record;
  ln record;
  v_live bigint;
  v_stale text[] := ARRAY[]::text[];
  v_moves jsonb := '[]'::jsonb;
  v_seq int := 0;
  v_delta bigint;
  v_now text := to_char(now() AT TIME ZONE 'UTC',
                        'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
BEGIN
  IF p_customer IS NULL OR p_actor IS NULL OR p_operation_id IS NULL THEN
    RAISE EXCEPTION 'Customer, actor and stocktake are required.';
  END IF;
  SELECT * INTO v_op FROM public.stock_operations
  WHERE customer_id = p_customer AND id = p_operation_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Stock operation not found.';
  END IF;
  IF v_op.kind <> 'STOCKTAKE' THEN
    RAISE EXCEPTION 'Only a stocktake can be confirmed this way.';
  END IF;
  IF v_op.status = 'POSTED' THEN
    RETURN;
  END IF;
  IF v_op.status <> 'DRAFT' THEN
    RAISE EXCEPTION 'This stocktake is % and cannot be confirmed.',
      lower(v_op.status);
  END IF;

  FOR ln IN
    SELECT l.product_id, l.counted_milliunits, l.system_milliunits
    FROM public.stocktake_lines l
    WHERE l.customer_id = p_customer AND l.operation_id = p_operation_id
    ORDER BY l.product_id
  LOOP
    SELECT si.on_hand_milliunits INTO v_live
    FROM public.store_inventory si
    WHERE si.customer_id = p_customer AND si.store_id = v_op.store_id
      AND si.product_id = ln.product_id AND si.deleted_at IS NULL
    FOR UPDATE;
    IF COALESCE(v_live, 0) <> ln.system_milliunits THEN
      v_stale := v_stale || ln.product_id;
      CONTINUE;
    END IF;
    v_delta := ln.counted_milliunits - ln.system_milliunits;
    IF v_delta <> 0 THEN
      v_moves := v_moves || jsonb_build_array(jsonb_build_object(
        'id', p_operation_id || ':mv:' || v_seq,
        'operation_id', p_operation_id,
        'kind', CASE WHEN v_delta > 0 THEN 'STOCKTAKE_IN'
                     ELSE 'STOCKTAKE_OUT' END,
        'store_id', v_op.store_id,
        'product_id', ln.product_id,
        'quantity_milliunits', abs(v_delta),
        'occurred_at', v_now,
        'created_at', v_now));
      v_seq := v_seq + 1;
    END IF;
  END LOOP;
  IF array_length(v_stale, 1) > 0 THEN
    RAISE EXCEPTION 'Stock changed after the count for: %. Recount before confirming.',
      array_to_string(v_stale, ', ');
  END IF;

  PERFORM public.pos_apply_stock_operation(
    p_customer,
    p_operation_id,
    jsonb_build_object(
      'stock_operation', jsonb_build_object(
        'id', p_operation_id,
        'kind', 'STOCKTAKE',
        'status', 'POSTED',
        'store_id', v_op.store_id,
        'to_store_id', NULL,
        'notes', v_op.notes,
        'created_by', v_op.created_by,
        'created_at', v_op.created_at,
        'posted_at', v_now),
      'stock_movements', v_moves,
      'stocktake_lines', '[]'::jsonb),
    p_actor);
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details)
  VALUES (pg_catalog.gen_random_uuid()::text, p_customer, p_actor,
          'STOCKTAKE_CONFIRMED',
          'stocktake ' || p_operation_id || ' @ ' || v_op.store_id);
END;
$$;

REVOKE ALL ON FUNCTION public.pos_confirm_stocktake(uuid, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_confirm_stocktake(uuid, text, text)
  TO service_role, postgres;
