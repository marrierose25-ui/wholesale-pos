-- ===========================================================================
-- Hand-written Round 3 sections. Verbatim copies with adaptations are
-- appended by the assembly script; see assemble_round3.py.
-- ===========================================================================

-- B3: cash-movement voids. APPROVED rows leave every money sum: the drawer
-- functions re-stated below each carry the exclusion themselves.
CREATE OR REPLACE FUNCTION public.pos_cash_movement_void_request(
  p_customer uuid,
  p_actor text,
  p_movement_id text,
  p_reason text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_owner boolean;
BEGIN
  IF p_reason IS NULL OR btrim(p_reason) = '' THEN
    RAISE EXCEPTION 'A reason is required to void a cash movement.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.cash_movements
     WHERE customer_id = p_customer AND id = p_movement_id
       AND void_status IN ('PENDING', 'APPROVED')
  ) THEN
    RAISE EXCEPTION 'This movement is already voided or waiting.';
  END IF;
  SELECT role = 'OWNER' INTO v_owner
    FROM public.pos_users
   WHERE customer_id = p_customer AND id = p_actor;
  UPDATE public.cash_movements
     SET void_status = CASE WHEN COALESCE(v_owner, false) THEN 'APPROVED' ELSE 'PENDING' END,
         void_reason = p_reason,
         void_requested_by = p_actor,
         void_requested_at = now(),
         voided_by = CASE WHEN COALESCE(v_owner, false) THEN p_actor END,
         voided_at = CASE WHEN COALESCE(v_owner, false) THEN now() END
   WHERE customer_id = p_customer AND id = p_movement_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'That cash movement could not be found.';
  END IF;
END;
$function$;

CREATE OR REPLACE FUNCTION public.pos_cash_movement_void_approve(
  p_customer uuid,
  p_actor text,
  p_movement_id text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.pos_users
     WHERE customer_id = p_customer AND id = p_actor AND role = 'OWNER'
  ) THEN
    RAISE EXCEPTION 'Only the owner can do this.';
  END IF;
  UPDATE public.cash_movements
     SET void_status = 'APPROVED', voided_by = p_actor, voided_at = now()
   WHERE customer_id = p_customer AND id = p_movement_id
     AND void_status = 'PENDING';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'This void request is no longer pending.';
  END IF;
END;
$function$;

CREATE OR REPLACE FUNCTION public.pos_cash_movement_void_reject(
  p_customer uuid,
  p_actor text,
  p_movement_id text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.pos_users
     WHERE customer_id = p_customer AND id = p_actor AND role = 'OWNER'
  ) THEN
    RAISE EXCEPTION 'Only the owner can do this.';
  END IF;
  UPDATE public.cash_movements
     SET void_status = 'REJECTED', voided_by = p_actor, voided_at = now()
   WHERE customer_id = p_customer AND id = p_movement_id
     AND void_status = 'PENDING';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'This void request is no longer pending.';
  END IF;
END;
$function$;

-- ===========================================================================
-- B4: the edit is applied here. Everything is recomputed from the payload's
-- lines and payments; client totals are never trusted. Stock moves through
-- the shared pos_apply_stock_operation (source_kind 'SALE_EDIT', source_id =
-- the revision id), the same poster the server uses for every other
-- adjustment, so a pushed native edit and a web edit land identically.
-- Idempotent on (customer_id, revision id): a replay is a no-op.
-- ===========================================================================
CREATE OR REPLACE FUNCTION public.pos_sale_edit_apply_core(
  p_customer uuid,
  p_user text,
  p_payload jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_sale_id text := p_payload->>'sale_id';
  v_revision_id text := COALESCE(p_payload->>'revision_id', gen_random_uuid()::text);
  v_sale public.sales%ROWTYPE;
  v_edit_count integer;
  v_revision_no integer;
  v_expected integer;
  v_kind text;
  v_note text := NULLIF(p_payload->>'note', '');
  v_lines jsonb;
  v_payments_in jsonb;
  v_old_items jsonb;
  v_old_payments jsonb;
  v_line jsonb;
  v_product record;
  v_old_item jsonb;
  v_old_cash bigint := 0;
  v_old_bank bigint := 0;
  v_old_loan bigint := 0;
  v_new_cash bigint := 0;
  v_new_bank bigint := 0;
  v_new_loan bigint := 0;
  v_subtotal bigint := 0;
  v_discount bigint;
  v_total bigint;
  v_factor bigint;
  v_qty bigint;
  v_base bigint;
  v_line_total bigint;
  v_store text;
  v_fallback_store text;
  v_old_id text;
  v_item_id text;
  v_new_items jsonb := '[]'::jsonb;
  v_new_payments jsonb := '[]'::jsonb;
  v_old_base_by_product jsonb := '{}'::jsonb;
  v_new_base_by_product jsonb := '{}'::jsonb;
  v_store_by_product jsonb := '{}'::jsonb;
  v_cost_by_product jsonb := '{}'::jsonb;
  v_collected_by_product jsonb := '{}'::jsonb;
  v_collected bigint;
  v_before jsonb;
  v_after jsonb;
  v_changes jsonb := '[]'::jsonb;
  v_change_id text;
  v_delta bigint;
  v_op_payload jsonb;
  v_movements jsonb := '[]'::jsonb;
  v_mv jsonb;
  v_product_key text;
  v_cost_mm bigint;
  v_op_id text;
  v_has_stock_store boolean := false;
  v_payment_method text;
  v_change_created timestamptz := now();
BEGIN
  IF v_sale_id IS NULL OR btrim(v_sale_id) = '' THEN
    RAISE EXCEPTION 'Sale edit payload is missing its sale id.';
  END IF;

  SELECT * INTO v_sale
    FROM public.sales
   WHERE customer_id = p_customer AND id = v_sale_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sale not found';
  END IF;
  IF v_sale.status = 'VOIDED' THEN
    RAISE EXCEPTION 'A voided sale cannot be edited.';
  END IF;
  IF v_sale.status <> 'COMPLETED' THEN
    RAISE EXCEPTION 'Only a completed sale can be edited.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.void_requests
     WHERE customer_id = p_customer AND sale_id = v_sale_id AND status = 'PENDING'
  ) THEN
    RAISE EXCEPTION 'A void request is already pending for this sale.';
  END IF;

  v_edit_count := v_sale.edit_count;

  -- Idempotent replay, tenant-scoped. A replay wins over the
  -- stale-revision refusal: the edit already landed, so re-sending it
  -- changes nothing.
  IF EXISTS (
    SELECT 1 FROM public.sale_revisions
     WHERE customer_id = p_customer AND id = v_revision_id
  ) THEN
    RETURN jsonb_build_object('ok', true, 'revision_id', v_revision_id, 'replayed', true);
  END IF;

  v_revision_no := COALESCE((p_payload->>'revision_no')::int, v_edit_count + 1);
  v_expected := COALESCE(
    (p_payload->>'expected_revision')::int, v_revision_no - 1);
  IF v_expected <> v_edit_count THEN
    RAISE EXCEPTION 'This sale was changed on another device. Open it again.';
  END IF;

  v_kind := COALESCE(p_payload->>'kind', 'ITEMS');
  v_lines := COALESCE(p_payload->'after_json'->'lines', p_payload->'lines');
  v_payments_in := COALESCE(p_payload->'after_json'->'payments', p_payload->'payments');
  IF v_lines IS NULL OR jsonb_typeof(v_lines) <> 'array'
     OR jsonb_array_length(v_lines) = 0 THEN
    RAISE EXCEPTION 'Sale edit payload has no line items.';
  END IF;
  IF v_payments_in IS NULL OR jsonb_typeof(v_payments_in) <> 'array' THEN
    RAISE EXCEPTION 'Sale edit payload has no payments.';
  END IF;

  -- Old state, product-keyed quantities and stores, and what has already
  -- been handed over for collect-later sales.
  SELECT COALESCE(jsonb_agg(to_jsonb(si) ORDER BY si.id), '[]'::jsonb)
    INTO v_old_items
    FROM public.sale_items si
   WHERE si.customer_id = p_customer AND si.sale_id = v_sale_id;
  SELECT COALESCE(jsonb_agg(to_jsonb(sp) ORDER BY sp.created_at, sp.id), '[]'::jsonb)
    INTO v_old_payments
    FROM public.sale_payments sp
   WHERE sp.customer_id = p_customer AND sp.sale_id = v_sale_id;

  -- Old money. A sale without sale_payments rows (legacy header tender)
  -- carries its whole total under the header's method, exactly like the
  -- drawer functions' COALESCE fallback.
  SELECT COALESCE(SUM(amount_minor_units) FILTER (WHERE method = 'CASH'), 0),
         COALESCE(SUM(amount_minor_units) FILTER (WHERE method = 'BANK'), 0),
         COALESCE(SUM(amount_minor_units) FILTER (WHERE method = 'LOAN'), 0)
    INTO v_old_cash, v_old_bank, v_old_loan
    FROM public.sale_payments
   WHERE customer_id = p_customer AND sale_id = v_sale_id;
  IF NOT EXISTS (
    SELECT 1 FROM public.sale_payments
     WHERE customer_id = p_customer AND sale_id = v_sale_id
  ) THEN
    v_old_cash := CASE WHEN v_sale.payment_method = 'CASH'
                  THEN v_sale.total_minor_units ELSE 0 END;
    v_old_bank := CASE WHEN v_sale.payment_method = 'BANK'
                  THEN v_sale.total_minor_units ELSE 0 END;
    v_old_loan := CASE WHEN v_sale.payment_method = 'LOAN'
                  THEN v_sale.total_minor_units ELSE 0 END;
  END IF;

  FOR v_old_item IN SELECT * FROM jsonb_array_elements(v_old_items) LOOP
    v_product_key := v_old_item->>'product_id';
    v_old_base_by_product := jsonb_set(
      v_old_base_by_product, ARRAY[v_product_key],
      to_jsonb(COALESCE((v_old_base_by_product->>v_product_key)::bigint, 0)
        + ((COALESCE(v_old_item->>'billing_quantity_milliunits', '0')::bigint
            * COALESCE(v_old_item->>'unit_factor_milliunits', '1000')::bigint + 500) / 1000)));
    IF v_store_by_product->v_product_key IS NULL
       AND NULLIF(v_old_item->>'stock_store_id', '') IS NOT NULL THEN
      v_store_by_product := jsonb_set(
        v_store_by_product, ARRAY[v_product_key],
        to_jsonb(v_old_item->>'stock_store_id'));
    END IF;
    IF v_cost_by_product->v_product_key IS NULL THEN
      v_cost_by_product := jsonb_set(
        v_cost_by_product, ARRAY[v_product_key],
        to_jsonb(v_old_item->>'unit_cost_mm'));
    END IF;
  END LOOP;
  v_fallback_store := COALESCE(
    NULLIF(v_old_items->0->>'stock_store_id', ''));

  -- Collect-later goods already handed over can never be edited away.
  SELECT COALESCE(jsonb_object_agg(si.product_id, pk.qty), '{}'::jsonb)
    INTO v_collected_by_product
    FROM (
      SELECT si.product_id, SUM(pk.quantity_milliunits) AS qty
        FROM public.sale_pickups pk
        JOIN public.sale_items si
          ON si.customer_id = pk.customer_id AND si.id = pk.sale_item_id
       WHERE pk.customer_id = p_customer AND si.sale_id = v_sale_id
         AND pk.kind <> 'CANCEL'
       GROUP BY si.product_id
    ) pk
    RIGHT JOIN (
      SELECT DISTINCT product_id FROM public.sale_items
       WHERE customer_id = p_customer AND sale_id = v_sale_id
    ) si ON si.product_id = pk.product_id;

  -- Recompute every figure from the payload's lines. Client totals are
  -- never trusted: they are rebuilt here and checked against the payments.
  FOR v_line IN SELECT * FROM jsonb_array_elements(v_lines) LOOP
    IF jsonb_typeof(v_line) <> 'object' THEN
      RAISE EXCEPTION 'Sale edit payload has an invalid line item.';
    END IF;
    v_qty := COALESCE(
      NULLIF(v_line->>'billing_quantity_milliunits', '')::bigint,
      NULLIF(v_line->>'quantity_milliunits', '')::bigint);
    v_factor := COALESCE(
      NULLIF(v_line->>'unit_factor_milliunits', '')::bigint, 1000);
    IF v_qty IS NULL OR v_qty <= 0 THEN
      RAISE EXCEPTION 'Sale edit line quantity must be positive.';
    END IF;
    v_base := (v_qty * COALESCE(v_factor, 1000) + 500) / 1000;

    SELECT id, name, avg_cost_mm INTO v_product
      FROM public.pos_products
     WHERE customer_id = p_customer AND id = v_line->>'product_id';
    IF NOT FOUND THEN
      RAISE EXCEPTION 'A line item is not valid.';
    END IF;

    -- Keep line identity stable so the original deduction's stock movement
    -- stays attached (stock_movements.sale_item_id is an FK). Prefer the
    -- payload's own id when it matches an existing line of this sale;
    -- otherwise reuse the old line of the same product; only a genuinely
    -- new product line gets a fresh id.
    v_old_id := NULL;
    IF NULLIF(v_line->>'id', '') IS NOT NULL AND EXISTS (
      SELECT 1 FROM jsonb_array_elements(v_old_items) oi
       WHERE oi->>'id' = v_line->>'id'
    ) THEN
      v_old_id := v_line->>'id';
    ELSE
      FOR v_old_item IN SELECT * FROM jsonb_array_elements(v_old_items) LOOP
        IF v_old_item->>'product_id' = v_product.id THEN
          v_old_id := v_old_item->>'id';
          EXIT;
        END IF;
      END LOOP;
    END IF;

    v_collected := COALESCE((v_collected_by_product->>v_product.id)::bigint, 0);
    IF v_base < v_collected THEN
      RAISE EXCEPTION '%: % already handed over.', v_product.name, v_collected;
    END IF;

    v_store := COALESCE(
      NULLIF(v_line->>'stock_store_id', ''),
      v_store_by_product->>v_product.id,
      v_fallback_store);
    IF v_store IS NOT NULL THEN
      v_has_stock_store := true;
    END IF;

    v_line_total := (
      v_qty * COALESCE(
        NULLIF(v_line->>'unit_price_snapshot_minor_units', '')::bigint,
        NULLIF(v_line->>'unit_price_minor_units', '')::bigint, 0) + 500) / 1000;
    IF v_line_total < 0 THEN
      RAISE EXCEPTION 'Sale edit line price cannot be negative.';
    END IF;
    v_subtotal := v_subtotal + v_line_total;
    v_new_base_by_product := jsonb_set(
      v_new_base_by_product, ARRAY[v_product.id],
      to_jsonb(COALESCE((v_new_base_by_product->>v_product.id)::bigint, 0) + v_base));

    v_item_id := COALESCE(v_old_id, gen_random_uuid()::text);
    v_new_items := v_new_items || jsonb_build_object(
      'id', v_item_id,
      'sale_id', v_sale_id,
      'product_id', v_product.id,
      'stock_store_id', v_store,
      'product_name_snapshot', v_product.name,
      'unit_price_snapshot_minor_units', COALESCE(
        NULLIF(v_line->>'unit_price_snapshot_minor_units', '')::bigint,
        NULLIF(v_line->>'unit_price_minor_units', '')::bigint, 0),
      'quantity_text', (v_qty::numeric / 1000)::text,
      'billing_quantity_milliunits', v_qty,
      'unit_factor_milliunits', COALESCE(v_factor, 1000),
      'line_discount_minor_units', 0,
      'line_total_minor_units', v_line_total,
      'notes', NULLIF(v_line->>'notes', ''),
      'unit_cost_mm', CASE WHEN v_old_id IS NULL
        THEN v_product.avg_cost_mm
        ELSE (v_cost_by_product->>v_product.id)::bigint END);
  END LOOP;

  v_discount := COALESCE(v_sale.discount_minor_units, 0);
  v_total := v_subtotal - v_discount;

  FOR v_line IN SELECT * FROM jsonb_array_elements(v_payments_in) LOOP
    IF upper(COALESCE(v_line->>'method', '')) = 'CASH' THEN
      v_new_cash := v_new_cash + COALESCE((v_line->>'amount_minor_units')::bigint, 0);
    ELSIF upper(COALESCE(v_line->>'method', '')) = 'BANK' THEN
      v_new_bank := v_new_bank + COALESCE((v_line->>'amount_minor_units')::bigint, 0);
    ELSIF upper(COALESCE(v_line->>'method', '')) = 'LOAN' THEN
      v_new_loan := v_new_loan + COALESCE((v_line->>'amount_minor_units')::bigint, 0);
    ELSE
      RAISE EXCEPTION 'Sale edit payment method is invalid.';
    END IF;
  END LOOP;
  IF v_new_cash < 0 OR v_new_bank < 0 OR v_new_loan < 0 THEN
    RAISE EXCEPTION 'Sale payments cannot be negative.';
  END IF;
  IF v_new_cash + v_new_bank + v_new_loan <> v_total THEN
    RAISE EXCEPTION 'Sale totals do not match the line items or payment.';
  END IF;
  IF v_new_loan > 0 THEN
    -- The server's sales.customer_id is the tenant; the debtor is
    -- credit_customer_id (text), like the sale-create path.
    IF COALESCE(NULLIF(btrim(v_sale.credit_customer_id), ''), 'walk-in')
       = 'walk-in' OR NOT EXISTS (
      SELECT 1 FROM public.pos_customers pc
       WHERE pc.customer_id = p_customer
         AND pc.id = v_sale.credit_customer_id
         AND pc.deleted_at IS NULL
    ) THEN
      RAISE EXCEPTION 'Pick a saved customer to leave money on credit.';
    END IF;
  END IF;

  -- Stock difference through the shared stock poster: one ADJUSTMENT per
  -- (store, product) whose base quantity changed. Returns go back at the
  -- cost they left at (the SALE_EDIT source kind is cost-bearing in
  -- pos_apply_stock_operation); a larger deduction refuses below zero.
  FOR v_product_key IN SELECT jsonb_object_keys(v_new_base_by_product) LOOP
    v_delta := COALESCE((v_new_base_by_product->>v_product_key)::bigint, 0)
             - COALESCE((v_old_base_by_product->>v_product_key)::bigint, 0);
    IF v_delta = 0 THEN
      CONTINUE;
    END IF;
    v_store := v_store_by_product->>v_product_key;
    IF v_store IS NULL THEN
      CONTINUE;
    END IF;
    v_cost_mm := (v_cost_by_product->>v_product_key)::bigint;
    v_movements := v_movements || jsonb_build_object(
      'id', v_revision_id || ':edit:' || v_store || ':' || v_product_key,
      'operation_id', v_revision_id,
      'kind', CASE WHEN v_delta > 0 THEN 'ADJUSTMENT_OUT' ELSE 'ADJUSTMENT_IN' END,
      'store_id', v_store,
      'product_id', v_product_key,
      'quantity_milliunits', abs(v_delta),
      'occurred_at', v_sale.created_at,
      'created_at', v_change_created,
      'unit_cost_mm', CASE WHEN v_delta < 0 AND v_cost_mm IS NOT NULL
        THEN to_jsonb(v_cost_mm) ELSE NULL END);
  END LOOP;

  IF jsonb_array_length(v_movements) > 0 AND v_has_stock_store THEN
    v_op_payload := jsonb_build_object(
      'stock_operation', jsonb_build_object(
        'kind', 'ADJUSTMENT',
        'status', 'POSTED',
        'store_id', COALESCE(v_fallback_store,
          v_movements->0->>'store_id'),
        'notes', 'Sale edit revision ' || v_revision_id,
        'source_kind', 'SALE_EDIT',
        'source_id', v_revision_id,
        'created_by', p_user,
        'created_at', v_change_created,
        'posted_at', v_change_created),
      'stocktake_lines', '[]'::jsonb,
      'stock_movements', v_movements);
    PERFORM public.pos_apply_stock_operation(
      p_customer, v_revision_id, v_op_payload, p_user);
  END IF;

  -- Rewrite the sale's lines and payments. Upsert by id (never delete a
  -- line a stock movement still references) and tombstone only the lines
  -- the new set dropped. Unchanged ids survive untouched.
  FOR v_line IN SELECT * FROM jsonb_array_elements(v_new_items) LOOP
    INSERT INTO public.sale_items (
      id, customer_id, sale_id, product_id, product_name_snapshot,
      unit_price_snapshot_minor_units, quantity_text,
      billing_quantity_milliunits, unit_factor_milliunits,
      line_discount_minor_units, line_total_minor_units, notes,
      stock_store_id, unit_cost_mm, received_at)
    VALUES (
      v_line->>'id', p_customer, v_sale_id, v_line->>'product_id',
      COALESCE(v_line->>'product_name_snapshot', ''),
      COALESCE((v_line->>'unit_price_snapshot_minor_units')::bigint, 0),
      COALESCE(v_line->>'quantity_text', '0'),
      (v_line->>'billing_quantity_milliunits')::bigint,
      COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000),
      0,
      COALESCE((v_line->>'line_total_minor_units')::bigint, 0),
      NULLIF(v_line->>'notes', ''),
      NULLIF(v_line->>'stock_store_id', ''),
      (v_line->>'unit_cost_mm')::bigint,
      now())
    ON CONFLICT (customer_id, id) DO UPDATE SET
      product_id = EXCLUDED.product_id,
      product_name_snapshot = EXCLUDED.product_name_snapshot,
      unit_price_snapshot_minor_units = EXCLUDED.unit_price_snapshot_minor_units,
      quantity_text = EXCLUDED.quantity_text,
      billing_quantity_milliunits = EXCLUDED.billing_quantity_milliunits,
      unit_factor_milliunits = EXCLUDED.unit_factor_milliunits,
      line_discount_minor_units = EXCLUDED.line_discount_minor_units,
      line_total_minor_units = EXCLUDED.line_total_minor_units,
      notes = EXCLUDED.notes,
      stock_store_id = EXCLUDED.stock_store_id,
      unit_cost_mm = EXCLUDED.unit_cost_mm;
  END LOOP;
  DELETE FROM public.sale_items si
   WHERE si.customer_id = p_customer AND si.sale_id = v_sale_id
     AND NOT EXISTS (
       SELECT 1 FROM jsonb_array_elements(v_new_items) nl
        WHERE nl->>'id' = si.id);

  DELETE FROM public.sale_payments
   WHERE customer_id = p_customer AND sale_id = v_sale_id;
  FOR v_line IN SELECT * FROM jsonb_array_elements(v_payments_in) LOOP
    IF COALESCE((v_line->>'amount_minor_units')::bigint, 0) <= 0 THEN
      CONTINUE;
    END IF;
    INSERT INTO public.sale_payments (
      id, customer_id, sale_id, method, amount_minor_units,
      created_at, received_at)
    VALUES (
      gen_random_uuid()::text, p_customer, v_sale_id,
      upper(v_line->>'method'),
      (v_line->>'amount_minor_units')::bigint,
      v_change_created, now());
  END LOOP;

  v_payment_method := CASE
    WHEN v_new_loan > 0 AND v_new_cash = 0 AND v_new_bank = 0 THEN 'LOAN'
    WHEN v_new_cash > 0 AND v_new_bank > 0 THEN 'MIXED'
    WHEN v_new_bank > 0 THEN 'BANK'
    ELSE 'CASH'
  END;

  v_before := jsonb_build_object(
    'lines', v_old_items,
    'payments', v_old_payments,
    'totals', jsonb_build_object(
      'subtotal', v_sale.subtotal_minor_units,
      'discount', v_sale.discount_minor_units,
      'total', v_sale.total_minor_units));
  v_after := jsonb_build_object(
    'lines', v_new_items,
    'payments', (
      SELECT COALESCE(jsonb_agg(to_jsonb(p) ORDER BY p.method), '[]'::jsonb)
        FROM public.sale_payments p
       WHERE p.customer_id = p_customer AND p.sale_id = v_sale_id),
    'totals', jsonb_build_object(
      'subtotal', v_subtotal, 'discount', v_discount, 'total', v_total));

  -- One payment-change row per changed method, dated now.
  FOR v_line IN SELECT * FROM jsonb_array_elements(
      jsonb_build_array(
        jsonb_build_object('method', 'CASH', 'delta', v_new_cash - v_old_cash),
        jsonb_build_object('method', 'BANK', 'delta', v_new_bank - v_old_bank),
        jsonb_build_object('method', 'LOAN', 'delta', v_new_loan - v_old_loan))) LOOP
    v_delta := (v_line->>'delta')::bigint;
    IF v_delta = 0 THEN
      CONTINUE;
    END IF;
    v_change_id := gen_random_uuid()::text;
    v_changes := v_changes || jsonb_build_object(
      'id', v_change_id, 'method', v_line->>'method', 'delta', v_delta);
    INSERT INTO public.sale_payment_changes (
      id, customer_id, sale_id, revision_id, method, delta_minor_units,
      created_at, user_id, received_at)
    VALUES (
      v_change_id, p_customer, v_sale_id, v_revision_id,
      v_line->>'method', v_delta, v_change_created, p_user, now());
  END LOOP;

  INSERT INTO public.sale_revisions (
    id, customer_id, sale_id, revision_no, edited_by, edited_at, kind,
    before_json, after_json, note, received_at)
  VALUES (
    v_revision_id, p_customer, v_sale_id, v_revision_no, p_user,
    v_change_created, v_kind, v_before, v_after, v_note, now());

  UPDATE public.sales
     SET edited_at = v_change_created,
         edit_count = v_revision_no,
         subtotal_minor_units = v_subtotal,
         total_minor_units = v_total,
         amount_paid_minor_units = v_total,
         change_minor_units = 0,
         payment_method = v_payment_method
   WHERE customer_id = p_customer AND id = v_sale_id;

  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (
    gen_random_uuid(), p_customer, p_user, 'SALE_EDITED',
    'Sale ' || v_sale_id || ' revision ' || v_revision_no || ' (' || v_kind || ').',
    v_change_created);

  RETURN jsonb_build_object('ok', true, 'revision_id', v_revision_id);
END;
$function$;

-- ===========================================================================
-- B5: register days on the Addis calendar. The drawer balance at any moment
-- is the first shift's opening cash plus every cash flow before that moment;
-- a day's drawer_end is its drawer_start plus the day's flows, so
-- drawer_end(d) = drawer_start(d+1) always holds. Workers' price never
-- touches the drawer (bulk items parts only) and APPROVED-voided cash
-- movements are excluded, exactly like the local query.
-- ===========================================================================
CREATE OR REPLACE FUNCTION public.pos_register_drawer_at(
  p_customer uuid,
  p_bound timestamptz
)
RETURNS bigint
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT COALESCE(
    (SELECT opening_cash_minor_units FROM public.shifts
      WHERE customer_id = p_customer
      ORDER BY opened_at NULLS LAST, id
      LIMIT 1), 0)
  + COALESCE((
      SELECT SUM(
        COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
             AND sp.method = 'CASH'),
          CASE WHEN sales.payment_method = 'CASH'
               THEN sales.total_minor_units ELSE 0 END))
      FROM public.sales
      WHERE customer_id = p_customer AND status = 'COMPLETED'
        AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
        AND sales.created_at < p_bound), 0)
  + COALESCE((
      SELECT SUM(cr.cash_minor_units) FROM public.credit_repayments cr
      WHERE cr.customer_id = p_customer
        AND NOT public.pos_is_demo(p_customer, cr.created_by)
        AND cr.created_at < p_bound), 0)
  + COALESCE((
      SELECT SUM(CASE WHEN bp.kind = 'PAYMENT' THEN bp.items_part_minor_units
                 ELSE -bp.items_part_minor_units END)
      FROM public.bulk_order_payments bp
      WHERE bp.customer_id = p_customer AND bp.method = 'CASH'
        AND bp.created_at < p_bound), 0)
  + COALESCE((
      SELECT SUM(pc.delta_minor_units) FROM public.sale_payment_changes pc
      WHERE pc.customer_id = p_customer AND pc.method = 'CASH'
        AND pc.created_at < p_bound), 0)
  - COALESCE((
      SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
      JOIN public.sales cs
        ON cs.customer_id = pk.customer_id AND cs.id = pk.sale_id
      WHERE pk.customer_id = p_customer AND pk.kind = 'CANCEL'
        AND pk.refund_method = 'CASH' AND cs.status = 'COMPLETED'
        AND pk.created_at < p_bound), 0)
  + COALESCE((
      SELECT SUM(CASE WHEN cm.type = 'DEPOSIT' THEN cm.amount_minor_units ELSE 0 END)
           - SUM(CASE WHEN cm.type IN ('WITHDRAWAL', 'EXPENSE')
                 THEN cm.amount_minor_units ELSE 0 END)
      FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at < p_bound), 0)
  - COALESCE((
      SELECT SUM(GREATEST(x.tender - x.cancels, 0)) FROM (
        SELECT COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
             AND sp.method = 'CASH'),
          CASE WHEN sales.payment_method = 'CASH'
               THEN sales.total_minor_units ELSE 0 END) AS tender,
          COALESCE((
            SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
            WHERE pk.customer_id = sales.customer_id AND pk.sale_id = sales.id
              AND pk.kind = 'CANCEL' AND pk.refund_method = 'CASH'), 0) AS cancels
        FROM public.sales
        WHERE customer_id = p_customer AND status = 'VOIDED'
          AND sales.payment_method <> 'LOAN'
          AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
          AND sales.voided_at < p_bound) x), 0)
$function$;

CREATE OR REPLACE FUNCTION public.pos_register_day(
  p_customer uuid,
  p_day date
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_start timestamptz := p_day::timestamp AT TIME ZONE 'Africa/Addis_Ababa';
  v_end timestamptz := v_start + interval '1 day';
  v_result jsonb;
BEGIN
  SELECT jsonb_build_object(
    'day', p_day,
    'drawer_start', public.pos_register_drawer_at(p_customer, v_start),
    'cash_sales', COALESCE((
      SELECT SUM(
        COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
             AND sp.method = 'CASH'),
          CASE WHEN sales.payment_method = 'CASH'
               THEN sales.total_minor_units ELSE 0 END))
      FROM public.sales
      WHERE customer_id = p_customer AND status = 'COMPLETED'
        AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
        AND sales.created_at >= v_start AND sales.created_at < v_end), 0),
    'bank_sales', COALESCE((
      SELECT SUM(
        COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
             AND sp.method = 'BANK'),
          CASE WHEN sales.payment_method = 'BANK'
               THEN sales.total_minor_units ELSE 0 END))
      FROM public.sales
      WHERE customer_id = p_customer AND status = 'COMPLETED'
        AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
        AND sales.created_at >= v_start AND sales.created_at < v_end), 0),
    'credit_repayments_cash', COALESCE((
      SELECT SUM(cr.cash_minor_units) FROM public.credit_repayments cr
      WHERE cr.customer_id = p_customer
        AND NOT public.pos_is_demo(p_customer, cr.created_by)
        AND cr.created_at >= v_start AND cr.created_at < v_end), 0),
    'credits_in', COALESCE((
      SELECT SUM(CASE WHEN cm.type = 'DEPOSIT' THEN cm.amount_minor_units ELSE 0 END)
      FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at >= v_start AND cm.created_at < v_end), 0),
    'debits_out', COALESCE((
      SELECT SUM(CASE WHEN cm.type IN ('WITHDRAWAL', 'EXPENSE')
                 THEN cm.amount_minor_units ELSE 0 END)
      FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at >= v_start AND cm.created_at < v_end), 0),
    'cash_refunds', COALESCE((
      SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
      JOIN public.sales cs
        ON cs.customer_id = pk.customer_id AND cs.id = pk.sale_id
      WHERE pk.customer_id = p_customer AND pk.kind = 'CANCEL'
        AND pk.refund_method = 'CASH' AND cs.status = 'COMPLETED'
        AND pk.created_at >= v_start AND pk.created_at < v_end), 0)
    + COALESCE((
      SELECT SUM(GREATEST(x.tender - x.cancels, 0)) FROM (
        SELECT COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
             AND sp.method = 'CASH'),
          CASE WHEN sales.payment_method = 'CASH'
               THEN sales.total_minor_units ELSE 0 END) AS tender,
          COALESCE((
            SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
            WHERE pk.customer_id = sales.customer_id AND pk.sale_id = sales.id
              AND pk.kind = 'CANCEL' AND pk.refund_method = 'CASH'), 0) AS cancels
        FROM public.sales
        WHERE customer_id = p_customer AND status = 'VOIDED'
          AND sales.payment_method <> 'LOAN'
          AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
          AND sales.voided_at >= v_start AND sales.voided_at < v_end) x), 0),
    'cash_payment_changes', COALESCE((
      SELECT SUM(pc.delta_minor_units) FROM public.sale_payment_changes pc
      WHERE pc.customer_id = p_customer AND pc.method = 'CASH'
        AND pc.created_at >= v_start AND pc.created_at < v_end), 0),
    'drawer_end', public.pos_register_drawer_at(p_customer, v_end),
    'sales_count', (
      SELECT COUNT(*) FROM public.sales
      WHERE customer_id = p_customer AND status = 'COMPLETED'
        AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
        AND sales.created_at >= v_start AND sales.created_at < v_end),
    'credits_count', (
      SELECT COUNT(*) FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer AND cm.type = 'DEPOSIT'
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at >= v_start AND cm.created_at < v_end),
    'debits_count', (
      SELECT COUNT(*) FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer
        AND cm.type IN ('WITHDRAWAL', 'EXPENSE')
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at >= v_start AND cm.created_at < v_end),
    'voided_count', (
      SELECT COUNT(*) FROM public.sales
      WHERE customer_id = p_customer AND status = 'VOIDED'
        AND sales.voided_at >= v_start AND sales.voided_at < v_end)
  ) INTO v_result;
  RETURN COALESCE(v_result, '{}'::jsonb);
END;
$function$;

CREATE OR REPLACE FUNCTION public.pos_register_days(
  p_customer uuid,
  p_start date,
  p_end date
)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT COALESCE(jsonb_agg(r ORDER BY r.day), '[]'::jsonb)
  FROM (
    WITH bounds AS (
      SELECT gs::date AS day,
             gs::timestamp AT TIME ZONE 'Africa/Addis_Ababa' AS day_start,
             gs::timestamp AT TIME ZONE 'Africa/Addis_Ababa'
               + interval '1 day' AS day_end
      FROM generate_series(p_start, p_end, interval '1 day') gs
    )
    SELECT b.day,
      public.pos_register_drawer_at(p_customer, b.day_start) AS drawer_start,
      public.pos_register_drawer_at(p_customer, b.day_end) AS drawer_end,
      COALESCE((
        SELECT SUM(COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = s.customer_id AND sp.sale_id = s.id
             AND sp.method = 'CASH'),
          CASE WHEN s.payment_method = 'CASH' THEN s.total_minor_units ELSE 0 END))
        FROM public.sales s
        WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'
          AND s.payment_method <> 'LOAN'
          AND NOT public.pos_is_demo(p_customer, s.cashier_id)
          AND s.created_at >= b.day_start AND s.created_at < b.day_end), 0) AS cash_sales,
      COALESCE((
        SELECT SUM(COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = s.customer_id AND sp.sale_id = s.id
             AND sp.method = 'BANK'),
          CASE WHEN s.payment_method = 'BANK' THEN s.total_minor_units ELSE 0 END))
        FROM public.sales s
        WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'
          AND s.payment_method <> 'LOAN'
          AND NOT public.pos_is_demo(p_customer, s.cashier_id)
          AND s.created_at >= b.day_start AND s.created_at < b.day_end), 0) AS bank_sales,
      COALESCE((
        SELECT SUM(cr.cash_minor_units) FROM public.credit_repayments cr
        WHERE cr.customer_id = p_customer
          AND NOT public.pos_is_demo(p_customer, cr.created_by)
          AND cr.created_at >= b.day_start AND cr.created_at < b.day_end), 0) AS credit_repayments_cash,
      COALESCE((
        SELECT SUM(CASE WHEN cm.type = 'DEPOSIT' THEN cm.amount_minor_units ELSE 0 END)
        FROM public.cash_movements cm
        WHERE cm.customer_id = p_customer
          AND cm.void_status IS DISTINCT FROM 'APPROVED'
          AND NOT public.pos_is_demo(p_customer, cm.user_id)
          AND cm.created_at >= b.day_start AND cm.created_at < b.day_end), 0) AS credits_in,
      COALESCE((
        SELECT SUM(CASE WHEN cm.type IN ('WITHDRAWAL', 'EXPENSE')
                   THEN cm.amount_minor_units ELSE 0 END)
        FROM public.cash_movements cm
        WHERE cm.customer_id = p_customer
          AND cm.void_status IS DISTINCT FROM 'APPROVED'
          AND NOT public.pos_is_demo(p_customer, cm.user_id)
          AND cm.created_at >= b.day_start AND cm.created_at < b.day_end), 0) AS debits_out,
      COALESCE((
        SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
        JOIN public.sales cs
          ON cs.customer_id = pk.customer_id AND cs.id = pk.sale_id
        WHERE pk.customer_id = p_customer AND pk.kind = 'CANCEL'
          AND pk.refund_method = 'CASH' AND cs.status = 'COMPLETED'
          AND pk.created_at >= b.day_start AND pk.created_at < b.day_end), 0)
      + COALESCE((
        SELECT SUM(GREATEST(x.tender - x.cancels, 0)) FROM (
          SELECT COALESCE(
            (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
             WHERE sp.customer_id = s2.customer_id AND sp.sale_id = s2.id
               AND sp.method = 'CASH'),
            CASE WHEN s2.payment_method = 'CASH' THEN s2.total_minor_units ELSE 0 END) AS tender,
            COALESCE((
              SELECT SUM(pk2.refund_minor_units) FROM public.sale_pickups pk2
              WHERE pk2.customer_id = s2.customer_id AND pk2.sale_id = s2.id
                AND pk2.kind = 'CANCEL' AND pk2.refund_method = 'CASH'), 0) AS cancels
          FROM public.sales s2
          WHERE s2.customer_id = p_customer AND s2.status = 'VOIDED'
            AND s2.payment_method <> 'LOAN'
            AND NOT public.pos_is_demo(p_customer, s2.cashier_id)
            AND s2.voided_at >= b.day_start AND s2.voided_at < b.day_end) x), 0) AS cash_refunds,
      COALESCE((
        SELECT SUM(pc.delta_minor_units) FROM public.sale_payment_changes pc
        WHERE pc.customer_id = p_customer AND pc.method = 'CASH'
          AND pc.created_at >= b.day_start AND pc.created_at < b.day_end), 0) AS cash_payment_changes,
      (
        SELECT COUNT(*) FROM public.sales s
        WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'
          AND s.payment_method <> 'LOAN'
          AND NOT public.pos_is_demo(p_customer, s.cashier_id)
          AND s.created_at >= b.day_start AND s.created_at < b.day_end) AS sales_count,
      (
        SELECT COUNT(*) FROM public.cash_movements cm
        WHERE cm.customer_id = p_customer AND cm.type = 'DEPOSIT'
          AND cm.void_status IS DISTINCT FROM 'APPROVED'
          AND NOT public.pos_is_demo(p_customer, cm.user_id)
          AND cm.created_at >= b.day_start AND cm.created_at < b.day_end) AS credits_count,
      (
        SELECT COUNT(*) FROM public.cash_movements cm
        WHERE cm.customer_id = p_customer
          AND cm.type IN ('WITHDRAWAL', 'EXPENSE')
          AND cm.void_status IS DISTINCT FROM 'APPROVED'
          AND NOT public.pos_is_demo(p_customer, cm.user_id)
          AND cm.created_at >= b.day_start AND cm.created_at < b.day_end) AS debits_count,
      (
        SELECT COUNT(*) FROM public.sales s
        WHERE s.customer_id = p_customer AND s.status = 'VOIDED'
          AND s.voided_at >= b.day_start AND s.voided_at < b.day_end) AS voided_count
    FROM bounds b
  ) r;
$function$;
