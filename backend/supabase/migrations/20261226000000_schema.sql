-- The whole server database, for an EMPTY Supabase project.
-- A later change is a new file next to this one; a file that has run on the
-- real server is never edited.

DO $$
BEGIN
  IF to_regclass('public.customers') IS NOT NULL THEN
    RAISE EXCEPTION 'This project already has the shop tables. This file only builds an empty one.';
  END IF;
END $$;

SET check_function_bodies = false;
SET search_path = '';

CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;
CREATE EXTENSION IF NOT EXISTS "uuid-ossp" WITH SCHEMA extensions;

-- Only the Edge Functions (service_role) reach the tables and functions, the
-- ones made later too. A Supabase project starts with the opposite.
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE ALL ON TABLES FROM PUBLIC, anon, authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE ALL ON SEQUENCES FROM PUBLIC, anon, authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE ALL ON FUNCTIONS FROM PUBLIC, anon, authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO service_role;

CREATE FUNCTION public.pos_actor_grant_hash(p_token text) RETURNS text
    LANGUAGE sql IMMUTABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT CASE
    WHEN p_token IS NULL OR btrim(p_token) = '' THEN NULL
    ELSE encode(sha256(convert_to(p_token, 'UTF8')), 'hex')
  END;
$$;

CREATE FUNCTION public.pos_add_cash_movement(p_customer uuid, p_user text, p_shift_id text, p_type text, p_amount bigint, p_reason text, p_photo text, p_movement_id text DEFAULT NULL::text, p_purpose text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_user, 'register');
  RETURN public.pos_add_cash_movement_unchecked(
    p_customer, p_user, p_shift_id, p_type, p_amount, p_reason, p_photo,
    p_movement_id, p_purpose);
END;
$$;

CREATE FUNCTION public.pos_add_cash_movement_unchecked(p_customer uuid, p_user text, p_shift_id text, p_type text, p_amount bigint, p_reason text, p_photo text, p_movement_id text DEFAULT NULL::text, p_purpose text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  mv_id    text;
  existing text;
  inserted boolean;
  v_reason text;
BEGIN
  IF public.pos_is_demo(p_customer, p_user) THEN
    RAISE EXCEPTION 'Training-account data stays on the till that made it.';
  END IF;
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'Amount must be positive.';
  END IF;
  IF p_type NOT IN ('WITHDRAWAL', 'DEPOSIT', 'EXPENSE') THEN
    RAISE EXCEPTION 'Invalid movement type.';
  END IF;
  IF p_reason IS NULL OR btrim(p_reason) = '' THEN
    RAISE EXCEPTION 'A reason is required.';
  END IF;
  IF p_photo IS NOT NULL AND length(p_photo) > 5000000 THEN
    RAISE EXCEPTION 'Photo too large (max 5MB).';
  END IF;
  IF p_purpose IS NOT NULL AND p_purpose NOT IN ('WORKERS_PAY') THEN
    RAISE EXCEPTION 'Invalid movement purpose.';
  END IF;

  v_reason := btrim(p_reason);

  -- The same movement, arriving twice (a device retrying a push it never got
  -- an ack for). Answer with the row that exists instead of writing a second.
  IF p_movement_id IS NOT NULL THEN
    SELECT id INTO existing FROM public.cash_movements
    WHERE customer_id = p_customer AND id = p_movement_id;
    IF FOUND THEN
      RETURN jsonb_build_object('id', existing, 'duplicate', true);
    END IF;
  END IF;

  -- Checked after the replays on purpose: a movement re-sent after its shift
  -- closed is still the same money already in the drawer, not a failure.
  PERFORM 1 FROM public.shifts
    WHERE customer_id = p_customer AND id = p_shift_id AND status = 'OPEN'
    FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Movement requires an open shift.';
  END IF;

  mv_id := COALESCE(p_movement_id, gen_random_uuid()::text);
  INSERT INTO public.cash_movements (id, customer_id, shift_id, user_id, type,
    amount_minor_units, reason, photo, created_at, purpose)
  VALUES (mv_id, p_customer, p_shift_id, p_user, p_type, p_amount,
    v_reason, NULLIF(p_photo, ''), now(),
    NULLIF(btrim(COALESCE(p_purpose, '')), ''))
  -- No conflict target: the primary key AND the one-leg replay guards lose
  -- to a concurrent twin here instead of raising.
  ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS inserted = ROW_COUNT;
  IF NOT inserted THEN
    SELECT id INTO existing FROM public.cash_movements
    WHERE customer_id = p_customer AND id = mv_id;
    RETURN jsonb_build_object('id', COALESCE(existing, mv_id), 'duplicate', true);
  END IF;

  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid(), p_customer, p_user, 'CASH_MOVEMENT_ADDED',
    p_type || ' ' || p_amount, now());

  RETURN jsonb_build_object('id', mv_id);
END;
$$;

CREATE FUNCTION public.pos_apply_direct_purchase(p_customer uuid, p_entity_id text, p_payload jsonb, p_actor_id text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  dp        jsonb := p_payload->'direct_purchase';
  v_store_id text := dp->>'store_id';
  v_method  text := upper(COALESCE(dp->>'payment_method', ''));
  v_notes   text := dp->>'notes';
  v_status  text := upper(COALESCE(dp->>'status', 'POSTED'));
  -- The purchaser IS the verified actor resolved from the staged grant —
  -- the payload's purchased_by is never trusted. A same-tenant id in the
  -- payload cannot re-attribute the purchase, and a deferred row whose
  -- grant was refreshed by a later pusher still attributes to whoever the
  -- gateway authenticated, so legitimate offline purchases always apply.
  v_purchased_by text := p_actor_id;
  v_purchased_at timestamptz := COALESCE((dp->>'purchased_at')::timestamptz, now());
  v_created_at   timestamptz := COALESCE((dp->>'created_at')::timestamptz, now());
  v_op_id    text := 'dp-' || p_entity_id;
  v_existing record;
  v_line     jsonb;
  v_qty      bigint;
  v_cost     bigint;
  v_factor   bigint;
  v_factors  bigint[];
  v_seen     int;
  v_now      timestamptz := now();
BEGIN
  IF p_customer IS NULL OR p_entity_id IS NULL OR p_actor_id IS NULL THEN
    RAISE EXCEPTION 'Direct purchase requires tenant, id, and actor.';
  END IF;
  IF dp IS NULL OR jsonb_typeof(dp) <> 'object'
     OR v_store_id IS NULL THEN
    RAISE EXCEPTION 'Direct purchase payload is missing.';
  END IF;
  IF v_method NOT IN ('CASH', 'BANK', 'LOAN') THEN
    RAISE EXCEPTION 'Direct purchase has an invalid payment method.';
  END IF;
  IF v_status <> 'POSTED' THEN
    RAISE EXCEPTION 'Direct purchases only exist POSTED.';
  END IF;
  IF jsonb_array_length(COALESCE(p_payload->'direct_purchase_lines', '[]'::jsonb)) = 0 THEN
    RAISE EXCEPTION 'Direct purchase needs at least one line.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.pos_users
    WHERE customer_id = p_customer AND id = v_purchased_by) THEN
    RAISE EXCEPTION 'Purchase actor is not a tenant user.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.stores
    WHERE customer_id = p_customer AND id = v_store_id AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: store has not landed yet.';
  END IF;

  -- Idempotent replay: same id + same content returns quietly; same id +
  -- different content is an idempotency conflict, never silent success.
  -- Purchase identity is the complete request: header (store, method,
  -- normalized notes, purchaser, purchase timestamp) plus EVERY line in
  -- persisted order (line_no is business identity, so position matters)
  -- compared on product, name/unit snapshots, quantity, unit cost and —
  -- only when the stored row carries one — the billed-unit factor. Rows
  -- written before multi-unit purchasing have a NULL factor and were
  -- always billed in the biggest unit, so the factor is not part of
  -- their recorded identity (mirrors the local repository rule).
  SELECT * INTO v_existing
    FROM public.direct_purchases
    WHERE customer_id = p_customer AND id = p_entity_id;
  IF v_existing.id IS NOT NULL THEN
    IF v_existing.store_id <> v_store_id
       OR v_existing.payment_method <> v_method
       OR v_existing.purchased_by <> v_purchased_by
       OR v_existing.purchased_at <> v_purchased_at
       OR NULLIF(BTRIM(COALESCE(v_existing.notes, '')), '')
          IS DISTINCT FROM
          NULLIF(BTRIM(COALESCE(v_notes, '')), '')
       OR (SELECT count(*) FROM public.direct_purchase_lines dl
           WHERE dl.customer_id = p_customer AND dl.purchase_id = p_entity_id)
          <> jsonb_array_length(
               COALESCE(p_payload->'direct_purchase_lines', '[]'::jsonb))
       OR EXISTS (
         SELECT 1
         FROM (
           SELECT dl.product_id, dl.product_name, dl.unit,
                  dl.quantity_milliunits, dl.unit_cost_minor_units,
                  dl.unit_factor_milliunits,
                  dl.line_no,
                  row_number() OVER (ORDER BY dl.line_no) AS ord
           FROM public.direct_purchase_lines dl
           WHERE dl.customer_id = p_customer
             AND dl.purchase_id = p_entity_id
         ) s
         FULL OUTER JOIN (
           SELECT l.value->>'product_id' AS product_id,
                  btrim(l.value->>'product_name') AS product_name,
                  btrim(l.value->>'unit') AS unit,
                  (l.value->>'quantity_milliunits')::bigint
                    AS quantity_milliunits,
                  (l.value->>'unit_cost_minor_units')::bigint
                    AS unit_cost_minor_units,
                  CASE WHEN jsonb_typeof(l.value->'unit_factor_milliunits')
                            = 'number'
                       THEN (l.value->>'unit_factor_milliunits')::bigint
                       ELSE NULL END AS unit_factor_milliunits,
                  COALESCE((l.value->>'line_no')::int, -1) AS line_no,
                  l.ord
           FROM pg_catalog.jsonb_array_elements(
             COALESCE(p_payload->'direct_purchase_lines', '[]'::jsonb))
             WITH ORDINALITY AS l(value, ord)
           WHERE jsonb_typeof(l.value) = 'object'
         ) p ON p.ord = s.ord
         WHERE s.ord IS NULL OR p.ord IS NULL
            OR s.product_id IS DISTINCT FROM p.product_id
            OR s.product_name IS DISTINCT FROM p.product_name
            OR s.unit IS DISTINCT FROM p.unit
            OR s.quantity_milliunits IS DISTINCT FROM p.quantity_milliunits
            OR s.unit_cost_minor_units IS DISTINCT FROM p.unit_cost_minor_units
            OR (s.unit_factor_milliunits IS NOT NULL
                AND s.unit_factor_milliunits
                    IS DISTINCT FROM p.unit_factor_milliunits)
            OR s.line_no IS DISTINCT FROM p.line_no) THEN
      RAISE EXCEPTION 'DIRECT_PURCHASE_IDENTITY_CONFLICT: purchase data differs.';
    END IF;
    RETURN;
  END IF;

  -- Validate every line BEFORE writing anything: positive quantity,
  -- non-negative price, existing product, non-empty name/unit snapshots.
  FOR v_line IN
    SELECT value FROM pg_catalog.jsonb_array_elements(
      p_payload->'direct_purchase_lines') AS l(value)
    WHERE jsonb_typeof(l.value) = 'object'
  LOOP
    v_qty  := (v_line->>'quantity_milliunits')::bigint;
    v_cost := (v_line->>'unit_cost_minor_units')::bigint;
    IF NULLIF(v_line->>'product_id', '') IS NULL
       OR v_qty IS NULL OR v_qty <= 0
       OR v_cost IS NULL OR v_cost < 0
       OR NULLIF(btrim(COALESCE(v_line->>'product_name', '')), '') IS NULL
       OR NULLIF(btrim(COALESCE(v_line->>'unit', '')), '') IS NULL THEN
      RAISE EXCEPTION 'Direct purchase line payload is invalid.';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.pos_products pp
      WHERE pp.customer_id = p_customer AND pp.id = v_line->>'product_id'
    ) THEN
      RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: product has not landed yet.';
    END IF;
    -- The billed-unit factor is a snapshot, but it must still be one of
    -- the product's configured chain factors — never a client-invented
    -- number. NULL (pre-multi-unit rows, always billed in the biggest
    -- unit) skips the check; a product that has not landed is already
    -- rejected above.
    IF jsonb_typeof(v_line->'unit_factor_milliunits') = 'number' THEN
      v_factor := (v_line->>'unit_factor_milliunits')::bigint;
      v_factors := public.pos_product_unit_factors(
        p_customer, v_line->>'product_id');
      IF v_factors IS NOT NULL AND NOT (v_factor = ANY(v_factors)) THEN
        RAISE EXCEPTION
          'Direct purchase line bills a unit the product is not configured for.';
      END IF;
    END IF;
  END LOOP;

  INSERT INTO public.direct_purchases (
    customer_id, id, store_id, payment_method, notes, status,
    purchased_by, purchased_at, created_at, received_at)
  VALUES (
    p_customer, p_entity_id, v_store_id, v_method, v_notes, 'POSTED',
    v_purchased_by, v_purchased_at, v_created_at, v_now);

  INSERT INTO public.direct_purchase_lines (
    customer_id, id, purchase_id, line_no, product_id, product_name, unit,
    quantity_milliunits, unit_cost_minor_units, unit_factor_milliunits,
    workers_price_minor_units, received_at)
  SELECT p_customer, l.value->>'id', p_entity_id,
         COALESCE((l.value->>'line_no')::int, 0),
         l.value->>'product_id', btrim(l.value->>'product_name'),
         btrim(l.value->>'unit'),
         (l.value->>'quantity_milliunits')::bigint,
         (l.value->>'unit_cost_minor_units')::bigint,
         CASE WHEN jsonb_typeof(l.value->'unit_factor_milliunits') = 'number'
              THEN (l.value->>'unit_factor_milliunits')::bigint
              ELSE NULL END,
         -- The workers' price snapshot per BILLED unit of this line,
         -- scaled from the product's biggest-unit price (round half up).
         CASE WHEN (l.value->>'quantity_milliunits')::bigint IS NOT NULL
              THEN COALESCE((l.value->>'workers_price_minor_units')::bigint, (
                SELECT (pp.workers_price_minor_units
                        * COALESCE(
                            (l.value->>'unit_factor_milliunits')::bigint,
                            public.pos_biggest_unit_factor(pp.pack_units_json)) * 2
                        + COALESCE(public.pos_biggest_unit_factor(pp.pack_units_json), 1000))
                        / (COALESCE(public.pos_biggest_unit_factor(pp.pack_units_json), 1000) * 2)
                FROM public.pos_products pp
                WHERE pp.customer_id = p_customer
                  AND pp.id = l.value->>'product_id'), 0)
              ELSE 0 END,
         v_now
  FROM pg_catalog.jsonb_array_elements(
    p_payload->'direct_purchase_lines') AS l(value)
  WHERE jsonb_typeof(l.value) = 'object';

  -- One PURCHASE entry per purchase, deterministic id, in the same
  -- transaction as the lines. Amount = SUM(line workers' snapshot * qty),
  -- half up; no entry when the sum is 0.
  INSERT INTO public.workers_pay_entries (
    customer_id, id, kind, source_id, amount_minor_units, note,
    created_by, created_at)
  SELECT p_customer, 'wp:purchase:' || p_entity_id, 'PURCHASE', p_entity_id,
         COALESCE(SUM((COALESCE(dl.workers_price_minor_units, 0)
                       * dl.quantity_milliunits + 500) / 1000), 0),
         'Purchase ' || p_entity_id, v_purchased_by, v_created_at
  FROM public.direct_purchase_lines dl
  WHERE dl.customer_id = p_customer AND dl.purchase_id = p_entity_id
  HAVING COALESCE(SUM((COALESCE(dl.workers_price_minor_units, 0)
                       * dl.quantity_milliunits + 500) / 1000), 0) > 0
  ON CONFLICT (customer_id, id) DO NOTHING;

  -- Stock effect: delegate to the single authoritative stock-operation
  -- path. The purchase payload carries the deterministic operation header
  -- ('dp-<purchaseId>') and its PURCHASE_RECEIPT movements.
  PERFORM public.pos_apply_stock_operation(
    p_customer, v_op_id,
    jsonb_build_object(
      'stock_operation', p_payload->'stock_operation',
      'stock_movements', p_payload->'stock_movements'),
    v_purchased_by);
END;
$$;

CREATE FUNCTION public.pos_apply_purchase_receipt(p_customer uuid, p_entity_id text, p_payload jsonb, p_actor_id text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  rc        jsonb := p_payload->'purchase_receipt';
  v_order_id text := rc->>'order_id';
  v_store_id text := rc->>'store_id';
  v_override text := NULLIF(btrim(COALESCE(rc->>'destination_override_reason', '')), '');
  v_notes    text := rc->>'notes';
  v_received_by text := COALESCE(NULLIF(rc->>'received_by', ''), p_actor_id);
  v_received_at timestamptz := COALESCE((rc->>'received_at')::timestamptz, now());
  v_created_at timestamptz := COALESCE((rc->>'created_at')::timestamptz, now());
  v_op_id    text;
  v_po       record;
  v_existing record;
  v_line     jsonb;
  v_ol       record;
  v_qty      bigint;
  v_seen     int;
  v_any_out  boolean;
  v_now      timestamptz := now();
BEGIN
  IF p_customer IS NULL OR p_entity_id IS NULL OR p_actor_id IS NULL THEN
    RAISE EXCEPTION 'Purchase receipt requires tenant, id, and actor.';
  END IF;
  IF rc IS NULL OR jsonb_typeof(rc) <> 'object'
     OR v_order_id IS NULL OR v_store_id IS NULL THEN
    RAISE EXCEPTION 'Purchase receipt payload is missing.';
  END IF;
  IF jsonb_array_length(COALESCE(p_payload->'purchase_receipt_lines', '[]'::jsonb)) = 0 THEN
    RAISE EXCEPTION 'Purchase receipt needs at least one line.';
  END IF;
  IF v_received_by IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.pos_users
       WHERE customer_id = p_customer AND id = v_received_by) THEN
    RAISE EXCEPTION 'Receipt actor is not a tenant user.';
  END IF;

  v_op_id := 'rcpt-' || p_entity_id;

  -- Lock the order row FIRST: every receipt for this PO serializes here,
  -- so concurrent deliveries cannot both pass the outstanding check.
  SELECT * INTO v_po
    FROM public.purchase_orders
    WHERE customer_id = p_customer AND id = v_order_id
    FOR UPDATE;
  IF v_po.id IS NULL THEN
    RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: purchase order has not landed yet.';
  END IF;
  IF v_po.status NOT IN ('ORDERED', 'PARTIALLY_RECEIVED') THEN
    RAISE EXCEPTION 'Purchase order % cannot receive stock (status %).',
      v_order_id, v_po.status;
  END IF;
  -- An archived supplier must not block receiving an already-ordered PO;
  -- only NEW orders are gated on archive state.
  IF v_store_id <> v_po.store_id AND v_override IS NULL THEN
    RAISE EXCEPTION 'Receiving into a different store requires an override reason.';
  END IF;

  -- Idempotent replay: same id + same content returns quietly; same id +
  -- different content is an idempotency conflict, never silent success.
  SELECT * INTO v_existing
    FROM public.purchase_receipts
    WHERE customer_id = p_customer AND id = p_entity_id;
  IF v_existing.id IS NOT NULL THEN
    IF v_existing.order_id <> v_order_id
       OR v_existing.store_id <> v_store_id
       OR v_existing.received_by <> v_received_by
       OR v_existing.received_at <> v_received_at
       OR (SELECT count(*) FROM public.purchase_receipt_lines rl
           WHERE rl.customer_id = p_customer AND rl.receipt_id = p_entity_id)
          <> jsonb_array_length(
               COALESCE(p_payload->'purchase_receipt_lines', '[]'::jsonb))
       OR EXISTS (
         SELECT 1
         FROM pg_catalog.jsonb_array_elements(
           COALESCE(p_payload->'purchase_receipt_lines', '[]'::jsonb)) AS l(value)
         WHERE jsonb_typeof(l.value) = 'object'
           AND NOT EXISTS (
             SELECT 1 FROM public.purchase_receipt_lines rl
             WHERE rl.customer_id = p_customer
               AND rl.receipt_id = p_entity_id
               AND rl.order_line_id = l.value->>'order_line_id'
               AND rl.product_id = l.value->>'product_id'
               AND rl.quantity_milliunits =
                   (l.value->>'quantity_milliunits')::bigint
               AND rl.unit_cost_minor_units =
                   (l.value->>'unit_cost_minor_units')::bigint)) THEN
      RAISE EXCEPTION 'PURCHASE_RECEIPT_IDENTITY_CONFLICT: receipt data differs.';
    END IF;
    RETURN;
  END IF;

  -- Validate every line against SERVER-persisted order lines. The order
  -- row lock above already serializes competing receipts for this PO.
  FOR v_line IN
    SELECT value FROM pg_catalog.jsonb_array_elements(
      p_payload->'purchase_receipt_lines') AS l(value)
    WHERE jsonb_typeof(l.value) = 'object'
  LOOP
    v_qty := (v_line->>'quantity_milliunits')::bigint;
    IF v_qty IS NULL OR v_qty <= 0 THEN
      RAISE EXCEPTION 'Receipt quantities must be positive.';
    END IF;
    SELECT * INTO v_ol
      FROM public.purchase_order_lines
      WHERE customer_id = p_customer
        AND id = v_line->>'order_line_id'
        AND order_id = v_order_id
      FOR UPDATE;
    IF v_ol.id IS NULL THEN
      RAISE EXCEPTION 'Receipt line does not belong to this order.';
    END IF;
    IF v_ol.product_id <> v_line->>'product_id' THEN
      RAISE EXCEPTION 'Receipt line product does not match the order line.';
    END IF;
    IF (v_ol.ordered_milliunits - v_ol.received_milliunits) < v_qty THEN
      RAISE EXCEPTION 'Receipt exceeds the outstanding quantity on order line %.',
        v_ol.id;
    END IF;
  END LOOP;

  INSERT INTO public.purchase_receipts (
    customer_id, id, order_id, store_id, destination_override_reason,
    notes, received_by, received_at, created_at, received_at_seq)
  VALUES (
    p_customer, p_entity_id, v_order_id, v_store_id,
    CASE WHEN v_store_id <> v_po.store_id THEN v_override ELSE NULL END,
    v_notes, v_received_by, v_received_at, v_created_at, v_now);

  INSERT INTO public.purchase_receipt_lines (
    customer_id, id, receipt_id, order_line_id, product_id,
    quantity_milliunits, unit_cost_minor_units, received_at)
  SELECT p_customer, l.value->>'id', p_entity_id,
         l.value->>'order_line_id', l.value->>'product_id',
         (l.value->>'quantity_milliunits')::bigint,
         (l.value->>'unit_cost_minor_units')::bigint, v_now
  FROM pg_catalog.jsonb_array_elements(
    p_payload->'purchase_receipt_lines') AS l(value)
  WHERE jsonb_typeof(l.value) = 'object';

  -- Stock effect: delegate to the single authoritative stock-operation
  -- path. The receipt payload carries the deterministic operation header
  -- ('rcpt-<receiptId>') and its PURCHASE_RECEIPT movements.
  PERFORM public.pos_apply_stock_operation(
    p_customer, v_op_id,
    jsonb_build_object(
      'stock_operation', p_payload->'stock_operation',
      'stock_movements', p_payload->'stock_movements'),
    v_received_by);

  -- Received projections are computed SERVER-side from the just-inserted
  -- receipt lines — client-supplied received_milliunits is never trusted.
  UPDATE public.purchase_order_lines ol
  SET received_milliunits = ol.received_milliunits + agg.qty,
      received_at = v_now
  FROM (
    SELECT order_line_id, sum(quantity_milliunits) AS qty
    FROM public.purchase_receipt_lines
    WHERE customer_id = p_customer AND receipt_id = p_entity_id
    GROUP BY order_line_id
  ) agg
  WHERE ol.customer_id = p_customer AND ol.id = agg.order_line_id;

  SELECT EXISTS (
    SELECT 1 FROM public.purchase_order_lines
    WHERE customer_id = p_customer AND order_id = v_order_id
      AND received_milliunits < ordered_milliunits
  ) INTO v_any_out;

  UPDATE public.purchase_orders
  SET status = CASE WHEN v_any_out
                    THEN 'PARTIALLY_RECEIVED' ELSE 'FULLY_RECEIVED' END,
      completed_at = CASE WHEN v_any_out THEN NULL ELSE v_now END,
      updated_at = v_now
  WHERE customer_id = p_customer AND id = v_order_id
    AND status <> 'CANCELLED';
END;
$$;

CREATE FUNCTION public.pos_apply_stock_movement(p_customer uuid, p_sale_id text, p_sale_item_id text, p_kind text, p_actor text, p_occurred_at timestamp with time zone DEFAULT now()) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_sync boolean := COALESCE(current_setting('pos.inventory_sync', true), '') = 'on';
  v_line record;
  v_deduction record;
  v_existing record;
  v_store record;
  v_product record;
  v_stock record;
  v_id text;
  v_store_id text;
  v_product_id text;
  v_quantity bigint;
  v_cancelled bigint;
  v_available bigint;
  v_reason text;
  v_conflict_id text;
  v_cloud_seq bigint;
  v_has_applied_deduction boolean := false;
  v_onhand numeric;
  v_cost_mm bigint;
BEGIN
  IF p_customer IS NULL OR p_sale_id IS NULL OR p_sale_item_id IS NULL
     OR p_actor IS NULL OR btrim(p_actor) = '' THEN
    RAISE EXCEPTION 'Stock movement requires tenant, sale, line, and actor.';
  END IF;
  IF p_kind NOT IN ('SALE_DEDUCTION', 'VOID_RESTORATION') THEN
    RAISE EXCEPTION 'Invalid stock movement kind.';
  END IF;
  IF p_kind = 'SALE_DEDUCTION' THEN
    PERFORM public.pos_require_feature(p_customer, p_actor, 'pos');
  ELSIF NOT EXISTS (
    SELECT 1 FROM public.pos_users
    WHERE customer_id = p_customer AND id = p_actor
      AND role = 'OWNER' AND active = true AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Void requires owner authorization.';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtext('pos_stock_movement_sequence'), 0);

  SELECT si.*, s.status AS sale_status
    INTO v_line
    FROM public.sale_items si
    JOIN public.sales s
      ON s.customer_id = si.customer_id AND s.id = si.sale_id
    WHERE si.customer_id = p_customer
      AND si.sale_id = p_sale_id AND si.id = p_sale_item_id
    FOR UPDATE OF si;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: sale line was not found.';
  END IF;

  -- Manual and historical null-store lines never receive a new deduction.
  -- New direct inventory sales are rejected before reaching this helper; legacy
  -- sync rows preserve their original null-store snapshot without a deduction.
  -- A restoration still proceeds for an applied deduction so a later cleared
  -- store snapshot cannot change the original reversal destination.
  IF p_kind = 'SALE_DEDUCTION' AND v_line.stock_store_id IS NULL THEN
    RETURN jsonb_build_object('status', 'NOT_APPLICABLE', 'duplicate', false);
  END IF;

  v_id := 'stock:' || p_sale_item_id || ':'
       || CASE WHEN p_kind = 'SALE_DEDUCTION' THEN 'deduct' ELSE 'restore' END;

  SELECT * INTO v_existing
    FROM public.stock_movements
    WHERE customer_id = p_customer
      AND sale_item_id = p_sale_item_id AND kind = p_kind
    FOR UPDATE;
  IF NOT FOUND THEN
    SELECT * INTO v_existing
      FROM public.stock_movements
      WHERE customer_id = p_customer AND id = v_id
      FOR UPDATE;
  END IF;

  IF p_kind = 'SALE_DEDUCTION' THEN
    v_store_id := v_line.stock_store_id;
    v_product_id := v_line.product_id;
    -- Billing qty is in sold units; stock moves in base units. The line's
    -- unit_factor_milliunits snapshots the pack conversion at sale time.
    v_quantity := (v_line.billing_quantity_milliunits
      * COALESCE(v_line.unit_factor_milliunits, 1000) + 500) / 1000;
  ELSE
    -- Restoration is derived from the original deduction, never from a mutable
    -- selection or a later catalogue row.
    SELECT * INTO v_deduction
      FROM public.stock_movements
      WHERE customer_id = p_customer
        AND sale_item_id = p_sale_item_id AND kind = 'SALE_DEDUCTION'
      FOR UPDATE;
    IF FOUND THEN
      v_store_id := v_deduction.store_id;
      v_product_id := v_deduction.product_id;
      v_quantity := v_deduction.quantity_milliunits;
      v_has_applied_deduction := v_deduction.status = 'APPLIED';
    ELSE
      IF v_line.stock_store_id IS NULL THEN
        RETURN jsonb_build_object('status', 'NOT_APPLICABLE', 'duplicate', false);
      END IF;
      v_store_id := v_line.stock_store_id;
      v_product_id := v_line.product_id;
      v_quantity := (v_line.billing_quantity_milliunits
        * COALESCE(v_line.unit_factor_milliunits, 1000) + 500) / 1000;
    END IF;
  END IF;

  -- Collect-later CANCEL rows already returned part of this
  -- line's stock through their PICKUP_CANCEL adjustments, so the void only
  -- restores what is still out — the deduction quantity minus the cancelled
  -- quantity, never below zero. A fully cancelled line restores nothing.
  IF p_kind = 'VOID_RESTORATION' AND v_quantity IS NOT NULL THEN
    SELECT COALESCE(SUM(pk.quantity_milliunits), 0) INTO v_cancelled
      FROM public.sale_pickups pk
      WHERE pk.customer_id = p_customer
        AND pk.sale_item_id = p_sale_item_id
        AND pk.kind = 'CANCEL';
    v_quantity := v_quantity - v_cancelled;
    IF v_quantity <= 0 THEN
      RETURN jsonb_build_object('status', 'NOT_APPLICABLE', 'duplicate', false);
    END IF;
  END IF;

  IF v_quantity IS NULL OR v_quantity <= 0 THEN
    RAISE EXCEPTION 'INVALID_INVENTORY_QUANTITY: quantity must be a positive whole number.';
  END IF;

  IF v_existing.id IS NOT NULL THEN
    IF v_existing.sale_id <> p_sale_id
       OR v_existing.store_id <> v_store_id
       OR v_existing.product_id <> v_product_id
       OR v_existing.quantity_milliunits <> v_quantity THEN
      RAISE EXCEPTION 'STOCK_MOVEMENT_IDENTITY_CONFLICT: immutable movement data differs.';
    END IF;
    RETURN jsonb_build_object(
      'id', v_existing.id,
      'status', CASE WHEN v_existing.status = 'APPLIED' THEN 'APPLIED' ELSE 'CONFLICT' END,
      'duplicate', true,
      'cloud_seq', v_existing.cloud_seq);
  END IF;

  SELECT * INTO v_store
    FROM public.stores
    WHERE customer_id = p_customer AND id = v_store_id
    FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: store has not landed yet.';
  END IF;
  SELECT * INTO v_product
    FROM public.pos_products
    WHERE customer_id = p_customer AND id = v_product_id
    FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: product has not landed yet.';
  END IF;

  IF p_kind = 'SALE_DEDUCTION' THEN
    IF NOT v_sync AND (v_store.deleted_at IS NOT NULL OR NOT v_store.pos_direct_deduction) THEN
      RAISE EXCEPTION 'INVENTORY_STORE_NOT_DIRECT: store is not eligible for direct POS deduction.';
    END IF;
    IF NOT v_sync AND v_product.is_active IS DISTINCT FROM 1 THEN
      RAISE EXCEPTION 'INVENTORY_PRODUCT_INACTIVE: product is not active.';
    END IF;

    -- While an offline stock discrepancy is awaiting physical reconciliation,
    -- prevent a new online sale from consuming the same uncertain balance.
    -- Offline sync is deliberately allowed through this gate: all queued tills
    -- must first be synchronized so the owner can count once with the complete
    -- set of applied sales and durable rejected conflicts.
    IF NOT v_sync AND EXISTS (
      SELECT 1
      FROM public.inventory_sync_conflicts c
      WHERE c.customer_id = p_customer
        AND c.store_id = v_store_id
        AND c.product_id = v_product_id
        AND c.status = 'OPEN'
    ) THEN
      RAISE EXCEPTION
        'INVENTORY_RECONCILIATION_REQUIRED: online sales are paused for this item until the owner completes physical stock reconciliation.';
    END IF;
  END IF;

  IF p_kind = 'VOID_RESTORATION' AND NOT v_has_applied_deduction THEN
    -- The original deduction never applied (or was rejected). The sale is kept,
    -- but restoring now would manufacture stock. Persist an explicit conflict.
    INSERT INTO public.stock_movements (
      customer_id, id, sale_id, sale_item_id, kind, store_id, product_id,
      quantity_milliunits, occurred_at, created_by, status, rejection_reason)
    VALUES (
      p_customer, v_id, p_sale_id, p_sale_item_id, p_kind, v_store_id,
      v_product_id, v_quantity, COALESCE(p_occurred_at, now()), p_actor,
      'REJECTED', 'VOID_DEDUCTION_NOT_APPLIED');
    v_conflict_id := public.pos_record_inventory_conflict(
      p_customer, v_id, p_sale_id, p_sale_item_id, p_kind, v_store_id,
      v_product_id, v_quantity, NULL, 'VOID_DEDUCTION_NOT_APPLIED',
      'No applied original deduction exists; restoration was not invented.');
    RETURN jsonb_build_object('id', v_id, 'status', 'CONFLICT',
      'duplicate', false, 'conflict_id', v_conflict_id);
  END IF;

  SELECT * INTO v_stock
    FROM public.store_inventory
    WHERE customer_id = p_customer
      AND store_id = v_store_id AND product_id = v_product_id
      AND deleted_at IS NULL
    FOR UPDATE;
  IF NOT FOUND THEN
    IF EXISTS (
      SELECT 1 FROM public.store_inventory
      WHERE customer_id = p_customer
        AND store_id = v_store_id AND product_id = v_product_id
    ) THEN
      IF p_kind = 'SALE_DEDUCTION' AND v_sync THEN
        INSERT INTO public.stock_movements (
          customer_id, id, sale_id, sale_item_id, kind, store_id, product_id,
          quantity_milliunits, occurred_at, created_by, status, rejection_reason)
        VALUES (
          p_customer, v_id, p_sale_id, p_sale_item_id, p_kind, v_store_id,
          v_product_id, v_quantity, COALESCE(p_occurred_at, now()), p_actor,
          'REJECTED', 'INVENTORY_ASSOCIATION_MISSING');
        v_conflict_id := public.pos_record_inventory_conflict(
          p_customer, v_id, p_sale_id, p_sale_item_id, p_kind, v_store_id,
          v_product_id, v_quantity, NULL, 'INVENTORY_ASSOCIATION_MISSING',
          'The original store/product stock association is tombstoned.');
        RETURN jsonb_build_object('id', v_id, 'status', 'CONFLICT',
          'duplicate', false, 'conflict_id', v_conflict_id);
      END IF;
      RAISE EXCEPTION 'INVENTORY_ASSOCIATION_MISSING: live store/product stock is unavailable.';
    END IF;
    RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: store/product stock has not landed yet.';
  END IF;
  v_available := v_stock.on_hand_milliunits;

  IF p_kind = 'SALE_DEDUCTION' AND v_stock.on_hand_milliunits < v_quantity THEN
    IF v_sync THEN
      INSERT INTO public.stock_movements (
        customer_id, id, sale_id, sale_item_id, kind, store_id, product_id,
        quantity_milliunits, occurred_at, created_by, status, rejection_reason)
      VALUES (
        p_customer, v_id, p_sale_id, p_sale_item_id, p_kind, v_store_id,
        v_product_id, v_quantity, COALESCE(p_occurred_at, now()), p_actor,
        'REJECTED', 'INVENTORY_INSUFFICIENT_STOCK');
      v_conflict_id := public.pos_record_inventory_conflict(
        p_customer, v_id, p_sale_id, p_sale_item_id, p_kind, v_store_id,
        v_product_id, v_quantity, v_stock.on_hand_milliunits,
        'INVENTORY_INSUFFICIENT_STOCK',
        'Offline sale exceeded cloud stock; the sale is preserved without a negative balance.');
      RETURN jsonb_build_object('id', v_id, 'status', 'CONFLICT',
        'duplicate', false, 'conflict_id', v_conflict_id,
        'available_milliunits', v_stock.on_hand_milliunits);
    END IF;
    RAISE EXCEPTION 'INVENTORY_INSUFFICIENT_STOCK: requested %, available %.',
      v_quantity, v_stock.on_hand_milliunits;
  END IF;

  IF p_kind = 'VOID_RESTORATION'
     AND v_stock.on_hand_milliunits > 9223372036854775807 - v_quantity THEN
    RAISE EXCEPTION 'INVENTORY_QUANTITY_OVERFLOW: restoration exceeds stock range.';
  END IF;

  -- Cost stamp: deductions and costless restorations carry the product's
  -- current average; a restoration with a sale-line snapshot returns the
  -- stock at that cost and folds it into the average first.
  v_cost_mm := v_product.avg_cost_mm;
  IF p_kind = 'VOID_RESTORATION' AND v_line.unit_cost_mm IS NOT NULL THEN
    SELECT COALESCE(SUM(si.on_hand_milliunits), 0) INTO v_onhand
      FROM public.store_inventory si
      WHERE si.customer_id = p_customer
        AND si.product_id = v_product_id AND si.deleted_at IS NULL;
    UPDATE public.pos_products
    SET avg_cost_mm = public.pos_cost_new_average(
          v_onhand, v_product.avg_cost_mm, v_quantity, v_line.unit_cost_mm
        )::bigint,
        received_at = now()
    WHERE customer_id = p_customer AND id = v_product_id;
    v_cost_mm := v_line.unit_cost_mm;
  END IF;

  INSERT INTO public.stock_movements (
    customer_id, id, sale_id, sale_item_id, kind, store_id, product_id,
    quantity_milliunits, unit_cost_mm, occurred_at, created_by, cloud_seq)
  VALUES (
    p_customer, v_id, p_sale_id, p_sale_item_id, p_kind, v_store_id,
    v_product_id, v_quantity, v_cost_mm,
    COALESCE(p_occurred_at, now()), p_actor,
    nextval('public.stock_movements_cloud_seq_seq'::regclass))
  RETURNING cloud_seq INTO v_cloud_seq;

  PERFORM pg_catalog.set_config('pos.stock_movement', 'on', true);
  IF p_kind = 'SALE_DEDUCTION' THEN
    UPDATE public.store_inventory
    SET on_hand_milliunits = on_hand_milliunits - v_quantity,
        movement_sync_seq = v_cloud_seq,
        updated_at = now()
    WHERE customer_id = p_customer AND id = v_stock.id
      AND deleted_at IS NULL
      AND on_hand_milliunits >= v_quantity;
  ELSE
    UPDATE public.store_inventory
    SET on_hand_milliunits = on_hand_milliunits + v_quantity,
        movement_sync_seq = v_cloud_seq,
        updated_at = now()
    WHERE customer_id = p_customer AND id = v_stock.id
      AND deleted_at IS NULL
      AND on_hand_milliunits <= 9223372036854775807 - v_quantity;
  END IF;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'INVENTORY_CONCURRENT_CHANGE: stock changed during movement application.';
  END IF;
  PERFORM pg_catalog.set_config('pos.stock_movement', 'off', true);

  RETURN jsonb_build_object('id', v_id, 'status', 'APPLIED',
    'duplicate', false, 'cloud_seq', v_cloud_seq);
END;
$$;

CREATE FUNCTION public.pos_apply_stock_operation(p_customer uuid, p_entity_id text, p_payload jsonb, p_actor_id text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  so jsonb := p_payload->'stock_operation';
  v_kind text := upper(COALESCE(so->>'kind', ''));
  v_status text := upper(COALESCE(so->>'status', ''));
  v_store_id text := so->>'store_id';
  v_to_store_id text := NULLIF(so->>'to_store_id', '');
  v_notes text := so->>'notes';
  v_source_kind text := NULLIF(so->>'source_kind', '');
  v_created_at timestamptz := COALESCE((so->>'created_at')::timestamptz, now());
  v_posted_at timestamptz := NULLIF(so->>'posted_at', '')::timestamptz;
  v_created_by text := COALESCE(NULLIF(so->>'created_by', ''), p_actor_id);
  v_existing record;
  v_effective_status text;
  v_mv jsonb;
  v_mvid text;
  v_mkind text;
  v_mstore text;
  v_mprod text;
  v_mqty bigint;
  v_moccurred timestamptz;
  v_mcreated timestamptz;
  v_mv_existing record;
  v_stock record;
  v_next bigint;
  v_seq bigint;
  v_inserted int;
  v_delta bigint;
  v_avg_mm bigint;
  v_onhand numeric;
  v_mcost_mm bigint;
  v_stamp_mm bigint;
BEGIN
  IF p_customer IS NULL OR p_entity_id IS NULL OR p_actor_id IS NULL THEN
    RAISE EXCEPTION 'Stock operation requires tenant, id, and actor.';
  END IF;
  IF v_kind NOT IN ('ADJUSTMENT', 'TRANSFER', 'STOCKTAKE', 'PURCHASE_RECEIPT')
     OR v_status NOT IN ('DRAFT', 'POSTED', 'CANCELLED') THEN
    RAISE EXCEPTION 'Stock operation has an invalid kind or status.';
  END IF;
  IF v_kind = 'TRANSFER' AND v_to_store_id IS NULL THEN
    RAISE EXCEPTION 'A transfer needs a destination store.';
  END IF;
  IF v_kind NOT IN ('TRANSFER') AND v_to_store_id IS NOT NULL THEN
    RAISE EXCEPTION 'Only a transfer may name a destination store.';
  END IF;
  IF v_created_by IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.pos_users
       WHERE customer_id = p_customer AND id = v_created_by) THEN
    RAISE EXCEPTION 'Stock operation actor is not a tenant user.';
  END IF;

  SELECT * INTO v_existing
    FROM public.stock_operations
    WHERE customer_id = p_customer AND id = p_entity_id
    FOR UPDATE;

  IF v_existing.id IS NOT NULL THEN
    IF v_existing.kind <> v_kind
       OR v_existing.store_id <> v_store_id
       OR v_existing.to_store_id IS DISTINCT FROM v_to_store_id
       OR v_existing.created_by <> v_created_by
       OR v_existing.created_at <> v_created_at THEN
      RAISE EXCEPTION 'STOCK_OPERATION_IDENTITY_CONFLICT: immutable operation data differs.';
    END IF;
    IF v_existing.status = 'CANCELLED' AND v_status = 'POSTED' THEN
      RAISE EXCEPTION 'This count was cancelled on another device.';
    END IF;
    v_effective_status := CASE
      WHEN v_existing.status = 'POSTED' THEN 'POSTED'
      WHEN v_existing.status = 'CANCELLED' THEN 'CANCELLED'
      ELSE v_status END;
  ELSE
    v_effective_status := v_status;
  END IF;

  INSERT INTO public.stock_operations (
    customer_id, id, kind, status, store_id, to_store_id, notes,
    source_kind, source_id,
    created_by, created_at, posted_at, received_at)
  VALUES (
    p_customer, p_entity_id, v_kind, v_effective_status, v_store_id,
    v_to_store_id, v_notes,
    NULLIF(so->>'source_kind', ''), NULLIF(so->>'source_id', ''),
    v_created_by, v_created_at,
    CASE WHEN v_effective_status = 'POSTED'
         THEN COALESCE(v_posted_at, now()) ELSE v_posted_at END,
    now())
  ON CONFLICT (customer_id, id) DO UPDATE SET
    status = EXCLUDED.status,
    posted_at = COALESCE(
      public.stock_operations.posted_at, EXCLUDED.posted_at),
    notes = EXCLUDED.notes,
    received_at = now();

  INSERT INTO public.stocktake_lines (
    customer_id, operation_id, product_id,
    counted_milliunits, system_milliunits, received_at)
  SELECT p_customer, p_entity_id,
         ln.value->>'product_id',
         (ln.value->>'counted_milliunits')::bigint,
         (ln.value->>'system_milliunits')::bigint,
         now()
  FROM pg_catalog.jsonb_array_elements(
    COALESCE(p_payload->'stocktake_lines', '[]'::jsonb)) AS ln(value)
  WHERE jsonb_typeof(ln.value) = 'object'
    AND NULLIF(ln.value->>'product_id', '') IS NOT NULL
  ON CONFLICT (customer_id, operation_id, product_id) DO NOTHING;

  IF v_effective_status <> 'POSTED' THEN
    RETURN;
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtext('pos_stock_movement_sequence'), 0);
  PERFORM pg_catalog.set_config('pos.stock_movement', 'on', true);

  FOR v_mv IN
    SELECT value FROM pg_catalog.jsonb_array_elements(
      COALESCE(p_payload->'stock_movements', '[]'::jsonb)) AS m(value)
    WHERE jsonb_typeof(m.value) = 'object'
  LOOP
    v_mvid := v_mv->>'id';
    v_mkind := upper(COALESCE(v_mv->>'kind', ''));
    v_mstore := v_mv->>'store_id';
    v_mprod := v_mv->>'product_id';
    v_mqty := (v_mv->>'quantity_milliunits')::bigint;
    v_moccurred := COALESCE((v_mv->>'occurred_at')::timestamptz, now());
    v_mcreated := COALESCE((v_mv->>'created_at')::timestamptz, now());

    IF v_mvid IS NULL OR v_mvid NOT LIKE p_entity_id || ':%'
       OR v_mkind NOT IN (
         'ADJUSTMENT_IN', 'ADJUSTMENT_OUT',
         'TRANSFER_OUT', 'TRANSFER_IN',
         'STOCKTAKE_IN', 'STOCKTAKE_OUT',
         'PURCHASE_RECEIPT', 'SALE_RETURN')
       OR v_mstore IS NULL OR v_mprod IS NULL
       OR v_mqty IS NULL OR v_mqty <= 0 THEN
      RAISE EXCEPTION 'Stock operation movement payload is invalid.';
    END IF;
    IF COALESCE(v_mv->>'operation_id', '') <> p_entity_id THEN
      RAISE EXCEPTION 'Stock operation movement % belongs to another operation.', v_mvid;
    END IF;

    SELECT * INTO v_mv_existing
      FROM public.stock_movements
      WHERE customer_id = p_customer AND id = v_mvid
      FOR UPDATE;
    IF v_mv_existing.id IS NOT NULL THEN
      IF v_mv_existing.operation_id IS DISTINCT FROM p_entity_id
         OR v_mv_existing.kind <> v_mkind
         OR v_mv_existing.store_id <> v_mstore
         OR v_mv_existing.product_id <> v_mprod
         OR v_mv_existing.quantity_milliunits <> v_mqty THEN
        RAISE EXCEPTION 'STOCK_MOVEMENT_IDENTITY_CONFLICT: immutable movement data differs.';
      END IF;
      CONTINUE;
    END IF;

    v_seq := pg_catalog.nextval('public.stock_movements_cloud_seq_seq');

    SELECT * INTO v_stock
      FROM public.store_inventory
      WHERE customer_id = p_customer
        AND store_id = v_mstore AND product_id = v_mprod
        AND deleted_at IS NULL
      FOR UPDATE;
    IF NOT FOUND
       AND ((v_mkind = 'TRANSFER_IN' AND v_kind = 'TRANSFER')
            OR v_mkind = 'PURCHASE_RECEIPT') THEN
      -- Inbound-only flows legitimately stock a pair with no row yet:
      -- transfer destinations inherit the source reorder threshold;
      -- purchase receipts start at zero. Mirror the local writer.
      INSERT INTO public.store_inventory (
        id, customer_id, store_id, product_id,
        on_hand_milliunits, reorder_milliunits,
        movement_sync_seq, created_at, updated_at, received_at)
      SELECT 'si-sync-' || p_entity_id || '-' || v_mprod,
             p_customer, v_mstore, v_mprod, 0,
             CASE WHEN v_mkind = 'TRANSFER_IN' THEN COALESCE((
               SELECT si.reorder_milliunits FROM public.store_inventory si
               WHERE si.customer_id = p_customer
                 AND si.store_id = v_store_id
                 AND si.product_id = v_mprod
                 AND si.deleted_at IS NULL), 0) ELSE 0 END,
             0, now(), now(), now()
      ON CONFLICT (customer_id, store_id, product_id)
        WHERE deleted_at IS NULL
      DO NOTHING;
      SELECT * INTO v_stock
        FROM public.store_inventory
        WHERE customer_id = p_customer
          AND store_id = v_mstore AND product_id = v_mprod
          AND deleted_at IS NULL
        FOR UPDATE;
    END IF;
    IF v_stock.id IS NULL THEN
      RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: stock row has not landed yet.';
    END IF;

    v_delta := CASE WHEN v_mkind IN (
      'ADJUSTMENT_OUT', 'TRANSFER_OUT', 'STOCKTAKE_OUT')
      THEN -v_mqty ELSE v_mqty END;
    v_next := v_stock.on_hand_milliunits + v_delta;
    IF v_next < 0 THEN
      RAISE EXCEPTION 'Insufficient stock for stock operation %.', p_entity_id;
    END IF;

    -- Cost foundation: stamp the movement with the per-smallest-unit cost
    -- it moved at. A cost-bearing inbound recomputes the product average
    -- over TOTAL live on-hand BEFORE the balance posts (the movement
    -- sequence advisory lock above serializes this read-modify-write);
    -- every other movement stamps the current average. received_at (not
    -- updated_at) is bumped so the pull feed carries the new average.
    -- A PICKUP_CANCEL adjustment carrying the sale line's frozen cost is
    -- cost-bearing too — the returned goods go back at what they left at.
    SELECT pp.avg_cost_mm INTO v_avg_mm
      FROM public.pos_products pp
      WHERE pp.customer_id = p_customer AND pp.id = v_mprod;
    v_stamp_mm := v_avg_mm;
    IF v_delta > 0
       AND (v_mkind IN ('PURCHASE_RECEIPT', 'SALE_RETURN')
            OR (v_mkind = 'ADJUSTMENT_IN' AND v_source_kind IN ('PICKUP_CANCEL', 'BULK_ORDER_RETURN', 'SALE_EDIT')))
       AND jsonb_typeof(v_mv->'unit_cost_mm') = 'number' THEN
      v_mcost_mm := (v_mv->>'unit_cost_mm')::bigint;
      IF v_mcost_mm IS NOT NULL AND v_mcost_mm >= 0 THEN
        SELECT COALESCE(SUM(si.on_hand_milliunits), 0) INTO v_onhand
          FROM public.store_inventory si
          WHERE si.customer_id = p_customer
            AND si.product_id = v_mprod AND si.deleted_at IS NULL;
        UPDATE public.pos_products
        SET avg_cost_mm = public.pos_cost_new_average(
              v_onhand, v_avg_mm, v_mqty, v_mcost_mm)::bigint,
            received_at = now()
        WHERE customer_id = p_customer AND id = v_mprod;
        v_stamp_mm := v_mcost_mm;
      END IF;
    END IF;

    UPDATE public.store_inventory
    SET on_hand_milliunits = v_next,
        movement_sync_seq = v_seq,
        updated_at = now()
    WHERE customer_id = p_customer AND id = v_stock.id;

    INSERT INTO public.stock_movements (
      customer_id, id, sale_id, sale_item_id, operation_id, kind,
      store_id, product_id, quantity_milliunits, unit_cost_mm,
      occurred_at, created_at, created_by, cloud_seq, status, received_at)
    VALUES (
      p_customer, v_mvid, NULL, NULL, p_entity_id, v_mkind,
      v_mstore, v_mprod, v_mqty, v_stamp_mm,
      v_moccurred, v_mcreated, p_actor_id, v_seq, 'APPLIED', now());
    GET DIAGNOSTICS v_inserted = ROW_COUNT;
    IF v_inserted <> 1 THEN
      RAISE EXCEPTION 'Stock movement % could not be recorded.', v_mvid;
    END IF;
  END LOOP;
END;
$$;

CREATE FUNCTION public.pos_approve_void(p_customer uuid, p_user text, p_request_id text, p_refund jsonb DEFAULT NULL::jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_sale_id text;
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));

  SELECT r.sale_id INTO v_sale_id
  FROM public.void_requests r
  WHERE r.customer_id = p_customer AND r.id = p_request_id;

  -- Owner decision 2026-12-13: what the customer already repaid beyond the
  -- debt that survives this void is refunded, with what they paid at the sale.
  PERFORM public.pos_refund_for_void(p_customer, p_user, v_sale_id, p_refund);

  PERFORM public.pos_approve_void_credit_base(
    p_customer, p_user, p_request_id);

  UPDATE public.sales
     SET voided_at = public.pos_void_time(p_refund, created_at)
   WHERE customer_id = p_customer AND id = v_sale_id;

  -- PK-02: the warehouse must not pick a voided sale.
  PERFORM public.pos_cancel_sale_picklists(p_customer, v_sale_id, p_user);
END;
$$;

CREATE FUNCTION public.pos_approve_void_credit_base(p_customer uuid, p_user text, p_request_id text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_sale_id text;
  line record;
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));
  PERFORM public.pos_approve_void_inventory_base(
    p_customer, p_user, p_request_id);

  SELECT sale_id INTO v_sale_id
    FROM public.void_requests
    WHERE customer_id = p_customer AND id = p_request_id;
  FOR line IN
    SELECT si.id FROM public.sale_items si
    JOIN public.sales s ON s.customer_id = si.customer_id AND s.id = si.sale_id
    WHERE si.customer_id = p_customer AND si.sale_id = v_sale_id
      AND (s.edit_count = 0 OR EXISTS (
        SELECT 1 FROM public.stock_movements m
        WHERE m.customer_id = si.customer_id AND m.sale_item_id = si.id
          AND m.kind = 'SALE_DEDUCTION'))
    ORDER BY si.id
  LOOP
    PERFORM public.pos_apply_stock_movement(
      p_customer, v_sale_id, line.id, 'VOID_RESTORATION', p_user, now());
  END LOOP;
  PERFORM public.pos_void_edit_stock(p_customer, p_user, v_sale_id);
END;
$$;

CREATE FUNCTION public.pos_approve_void_inventory_base(p_customer uuid, p_user text, p_request_id text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  vr            record;
  active_shift  text;
  sale_updated  int;
  decided       int;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.pos_users
    WHERE customer_id = p_customer AND id = p_user
      AND role = 'OWNER' AND active = true AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Void requires owner authorization.';
  END IF;

  SELECT * INTO vr FROM public.void_requests
  WHERE customer_id = p_customer AND id = p_request_id AND status = 'PENDING';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Void request not found or already decided.';
  END IF;

  UPDATE public.void_requests
  SET status = 'APPROVED', decided_by = p_user, decided_at = now()
  WHERE customer_id = p_customer AND id = p_request_id AND status = 'PENDING';
  GET DIAGNOSTICS decided = ROW_COUNT;
  IF decided <> 1 THEN
    RAISE EXCEPTION 'Void request was decided by someone else.';
  END IF;

  -- Share-lock the open drawer for the same reason as the sale/movement RPCs:
  -- a close must not reconcile the shift while a void is being attributed to
  -- it. No open shift means an explicit after-close adjustment (NULL), never a
  -- half-attributed one.
  SELECT id INTO active_shift FROM public.shifts
  WHERE customer_id = p_customer AND status = 'OPEN' LIMIT 1 FOR SHARE;

  UPDATE public.sales
  SET status = 'VOIDED', void_reason = vr.reason, voided_at = now(),
      voided_by = p_user, voided_shift_id = active_shift
  WHERE customer_id = p_customer AND id = vr.sale_id AND status = 'COMPLETED';
  GET DIAGNOSTICS sale_updated = ROW_COUNT;
  IF sale_updated = 0 THEN
    RAISE EXCEPTION 'Sale is no longer voidable (not COMPLETED).';
  END IF;

  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid(), p_customer, p_user, 'VOID_APPROVED',
    'Request ' || p_request_id || ' approved.', now());
END;
$$;

CREATE FUNCTION public.pos_assign_bulk_order_no() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_no bigint;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    NEW.order_no := OLD.order_no;
    RETURN NEW;
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(NEW.customer_id::text, 246813579));
  SELECT COALESCE(MAX(bo.order_no), 0) + 1
    INTO v_no
  FROM public.bulk_orders bo
  WHERE bo.customer_id = NEW.customer_id;
  NEW.order_no := v_no;
  RETURN NEW;
END;
$$;

CREATE FUNCTION public.pos_assign_customer_no() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_no bigint;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    NEW.customer_no := OLD.customer_no;
    RETURN NEW;
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(NEW.customer_id::text, 135792468));
  SELECT COALESCE(MAX(pc.customer_no), 0) + 1
    INTO v_no
  FROM public.pos_customers pc
  WHERE pc.customer_id = NEW.customer_id;
  NEW.customer_no := v_no;
  RETURN NEW;
END;
$$;

CREATE FUNCTION public.pos_assign_salesman_sale_no() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    NEW.sale_no := OLD.sale_no;
    RETURN NEW;
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(NEW.customer_id::text, 246813580));
  SELECT COALESCE(MAX(s.sale_no), 0) + 1 INTO NEW.sale_no
  FROM public.salesman_sales s WHERE s.customer_id = NEW.customer_id;
  RETURN NEW;
END;
$$;

CREATE FUNCTION public.pos_biggest_unit_factor(p_pack_units_json text) RETURNS bigint
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO ''
    AS $$
DECLARE
  v_factors bigint[];
  v_packs   jsonb;
  v_acc     bigint := 1000;
  v_packs_n int;
  i         int;
BEGIN
  v_packs := NULLIF(p_pack_units_json, '')::jsonb;
  IF v_packs IS NULL OR jsonb_typeof(v_packs) IS DISTINCT FROM 'array' THEN
    RETURN 1000;
  END IF;
  v_packs_n := jsonb_array_length(v_packs);
  -- Same walk as pos_product_unit_factors: from the smallest unit upward,
  -- half up at every step.
  FOR i IN REVERSE (v_packs_n - 1) .. 0 LOOP
    v_acc := (v_acc
              * CASE WHEN jsonb_typeof(v_packs->i->'factor_milliunits')
                          = 'number'
                     THEN (v_packs->i->>'factor_milliunits')::bigint
                     ELSE 0 END
              + 500) / 1000;
  END LOOP;
  RETURN v_acc;
END;
$$;

CREATE FUNCTION public.pos_billed_to_smallest(p_billing bigint, p_factor bigint) RETURNS bigint
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  SELECT CASE
    WHEN p_billing IS NULL OR p_billing <= 0 THEN 0
    WHEN COALESCE(p_factor, 1000) IN (0, 1000) THEN p_billing
    ELSE (p_billing * COALESCE(p_factor, 1000) + 500) / 1000
  END;
$$;

CREATE FUNCTION public.pos_bring_customer_back() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_id text := CASE TG_TABLE_NAME WHEN 'sales' THEN to_jsonb(NEW)->>'credit_customer_id'
    ELSE to_jsonb(NEW)->>'pos_customer_id' END;
BEGIN
  UPDATE public.pos_customers SET deleted_at = NULL, updated_at = now()
  WHERE customer_id = NEW.customer_id AND id = v_id AND deleted_at IS NOT NULL;
  IF TG_TABLE_NAME = 'bulk_orders' THEN
    UPDATE public.bulk_customers SET deleted_at = NULL, updated_at = now()
    WHERE customer_id = NEW.customer_id AND pos_customer_id = v_id AND deleted_at IS NOT NULL;
  END IF;
  RETURN NULL;
END;
$$;

CREATE FUNCTION public.pos_bulk_line_price(p_customer uuid, p_product text, p_unit_label text, p_unit_factor bigint, p_discount boolean) RETURNS bigint
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_product     public.pos_products%ROWTYPE;
  v_factors     bigint[];
  v_biggest     bigint;
  v_factor      bigint;
  v_cust_price  bigint;
  v_packs       jsonb;
  v_n_packs     int := 0;
  v_pack_price  bigint;
  i             int;
BEGIN
  SELECT * INTO v_product FROM public.pos_products
  WHERE customer_id = p_customer AND id = p_product;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: product has not landed yet.';
  END IF;
  v_factors := public.pos_product_unit_factors(p_customer, p_product);
  v_biggest := v_factors[COALESCE(array_length(v_factors, 1), 1)];
  v_factor := COALESCE(NULLIF(p_unit_factor, 0), v_biggest);

  v_cust_price := CASE WHEN p_discount THEN NULLIF(v_product.discount_price_minor_units, 0) ELSE NULL END;
  IF v_cust_price IS NOT NULL THEN
    RETURN FLOOR((v_cust_price::numeric * v_factor * 2 + v_biggest) / (v_biggest * 2));
  END IF;
  v_packs := NULLIF(v_product.pack_units_json, '')::jsonb;
  IF v_packs IS NOT NULL AND jsonb_typeof(v_packs) = 'array' THEN
    v_n_packs := jsonb_array_length(v_packs);
  END IF;
  IF v_factor = v_biggest THEN
    RETURN v_product.selling_price_minor_units;
  END IF;
  -- The pack unit's configured price for this label, when one exists.
  FOR i IN 0 .. v_n_packs - 1 LOOP
    IF v_packs->i->>'unit' = p_unit_label
       AND jsonb_typeof(v_packs->i->'price_minor_units') = 'number' THEN
      RETURN (v_packs->i->>'price_minor_units')::bigint;
    END IF;
  END LOOP;
  IF v_biggest <= 0 THEN
    RETURN 0;
  END IF;
  RETURN FLOOR((v_product.selling_price_minor_units::numeric * v_factor * 2
                + v_biggest) / (v_biggest * 2));
END;
$$;

CREATE FUNCTION public.pos_bulk_order_archive(p_customer uuid, p_actor text, p_order_id text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE o public.bulk_orders%ROWTYPE;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_actor, 'bulk_orders');
  SELECT * INTO o FROM public.bulk_orders WHERE customer_id=p_customer AND id=p_order_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Faktur not found.'; END IF;
  IF o.archived_at IS NOT NULL THEN RAISE EXCEPTION 'This faktur is in history.'; END IF;
  IF o.released_at IS NULL OR NOT EXISTS (SELECT 1 FROM public.bulk_order_lines l WHERE l.customer_id=p_customer AND l.order_id=p_order_id AND l.deleted_at IS NULL AND l.quantity_milliunits>l.cancelled_milliunits)
    OR EXISTS (SELECT 1 FROM public.bulk_order_lines l WHERE l.customer_id=p_customer AND l.order_id=p_order_id AND l.deleted_at IS NULL AND
      l.quantity_milliunits-l.cancelled_milliunits > COALESCE((SELECT SUM(CASE WHEN t.kind='TAKE' THEN t.quantity_milliunits WHEN t.kind='RETURN' THEN -t.quantity_milliunits ELSE 0 END) FROM public.bulk_order_takes t WHERE t.customer_id=p_customer AND t.line_id=l.id),0)
      AND NOT EXISTS (SELECT 1 FROM public.bulk_order_takes t WHERE t.customer_id=p_customer AND t.line_id=l.id AND t.kind='LATER'))
  THEN RAISE EXCEPTION 'Give everything or send it to ቀሪ እቃ first.'; END IF;
  UPDATE public.bulk_orders SET archived_at=now(), archived_by=p_actor, updated_at=now() WHERE customer_id=p_customer AND id=p_order_id;
  PERFORM public.pos_faktur_state_log(p_customer, p_actor, p_order_id, false, o.archived_at, o.rest_moved_at);
END; $$;

-- The bank a payment went into, or a refund came out of. Only bank money has one.
CREATE FUNCTION public.pos_bank_name(p_method text, p_name text) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  SELECT CASE WHEN upper(p_method) = 'BANK'
    THEN NULLIF(left(btrim(COALESCE(p_name, '')), 60), '') END;
$$;

-- Gives money of a faktur back: one row for the cash and one for the bank part.
-- p_from_paid is the part that comes off the paid money. The cash leaves the
-- drawer of the open shift.
CREATE FUNCTION public.pos_bulk_order_refund(p_customer uuid, p_actor text, p_order_id text, p_amount bigint, p_from_paid bigint, p_method text, p_cash bigint, p_bank text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_method text := upper(COALESCE(p_method, ''));
  v_cash bigint;
  v_shift text;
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
    created_by, created_at, received_at, bank_name, shift_id)
  SELECT p_customer, gen_random_uuid()::text, p_order_id, 'REFUND',
         p.method, p.amount, p.paid, 0, p_actor, now(), now(),
         public.pos_bank_name(p.method, p_bank), v_shift
  FROM (VALUES
    ('CASH', v_cash, LEAST(v_cash, p_from_paid)),
    ('BANK', p_amount - v_cash, p_from_paid - LEAST(v_cash, p_from_paid))
  ) AS p(method, amount, paid)
  WHERE p.amount > 0;
END;
$$;

CREATE FUNCTION public.pos_bulk_order_cancel_lines(p_customer uuid, p_actor text, p_order_id text, p_lines jsonb, p_refund_method text DEFAULT NULL::text, p_refund_bank text DEFAULT NULL::text, p_refund_cash bigint DEFAULT 0) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_order      public.bulk_orders%ROWTYPE;
  v_line       public.bulk_order_lines%ROWTYPE;
  v_entry      jsonb;
  v_lid        text;
  v_qty        bigint;
  v_active     bigint;
  v_taken      bigint;
  v_untaken    bigint;
  v_cancel_all boolean := p_lines IS NULL
                      OR jsonb_typeof(p_lines) <> 'array'
                      OR jsonb_array_length(p_lines) = 0;
  v_any_taken  boolean;
  v_totals     jsonb;
  v_items_ref  bigint;
  v_refund     bigint;
  v_before     jsonb;
  v_old_totals jsonb;
  v_value bigint;
  -- Only ቀሪ እቃ goods: they are sold already, so their whole value goes back
  -- whether or not the payment was marked.
  v_rest boolean := NOT v_cancel_all;
BEGIN
  IF v_cancel_all THEN
    IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN RAISE EXCEPTION 'Only an active owner can do this.'; END IF;
  ELSE
    PERFORM public.pos_require_any_feature(p_customer,p_actor,ARRAY['bulk_orders','pickups']);
  END IF;
  SELECT * INTO v_order
    FROM public.bulk_orders
    WHERE customer_id = p_customer AND id = p_order_id
    FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Faktur not found.';
  END IF;
  IF v_order.status <> 'OPEN' THEN
    RAISE EXCEPTION 'Faktur is not open.';
  END IF;
  v_before := public.pos_bulk_order_reserved(p_customer, p_order_id);
  v_old_totals := public.pos_bulk_order_totals(p_customer,p_order_id);
  IF v_order.archived_at IS NOT NULL AND v_cancel_all THEN RAISE EXCEPTION 'This faktur is in history.'; END IF;

  IF v_cancel_all THEN
    FOR v_line IN
      SELECT * FROM public.bulk_order_lines
      WHERE customer_id = p_customer AND order_id = p_order_id
        AND deleted_at IS NULL
      FOR UPDATE
    LOOP
      v_active := v_line.quantity_milliunits - v_line.cancelled_milliunits;
      v_taken := public.pos_bulk_order_line_taken(p_customer, v_line.id);
      v_untaken := v_active - v_taken;
      IF v_untaken > 0 THEN
        UPDATE public.bulk_order_lines
        SET cancelled_milliunits = cancelled_milliunits + v_untaken,
            updated_at = now()
        WHERE customer_id = p_customer AND id = v_line.id;
      END IF;
    END LOOP;
  ELSE
    FOR v_entry IN
      SELECT value FROM pg_catalog.jsonb_array_elements(p_lines) AS e(value)
      WHERE jsonb_typeof(e.value) = 'object'
    LOOP
      v_lid := v_entry->>'line_id';
      v_qty := COALESCE((v_entry->>'quantity_milliunits')::bigint, 0);
      IF v_lid IS NULL OR v_qty <= 0 THEN
        RAISE EXCEPTION 'Cancel lines payload is incomplete.';
      END IF;
      SELECT * INTO v_line
        FROM public.bulk_order_lines
        WHERE customer_id = p_customer AND id = v_lid
        FOR UPDATE;
      IF NOT FOUND OR v_line.order_id IS DISTINCT FROM p_order_id
         OR v_line.deleted_at IS NOT NULL THEN
        RAISE EXCEPTION 'Faktur line not found.';
      END IF;
      IF NOT EXISTS (SELECT 1 FROM public.bulk_order_takes t WHERE t.customer_id=p_customer AND t.line_id=v_lid AND t.kind='LATER') THEN
        v_rest := false;
        IF v_order.archived_at IS NOT NULL THEN RAISE EXCEPTION 'This faktur is in history.'; END IF;
        IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN RAISE EXCEPTION 'Only an active owner can do this.'; END IF;
      END IF;
      v_active := v_line.quantity_milliunits - v_line.cancelled_milliunits;
      v_taken := public.pos_bulk_order_line_taken(p_customer, v_lid);
      v_untaken := v_active - v_taken;
      IF v_qty > v_untaken THEN
        RAISE EXCEPTION 'Cannot cancel more than the untaken quantity.';
      END IF;
      UPDATE public.bulk_order_lines
      SET cancelled_milliunits = cancelled_milliunits + v_qty,
          updated_at = now()
      WHERE customer_id = p_customer AND id = v_lid;
    END LOOP;
  END IF;

  IF v_cancel_all THEN
    SELECT COALESCE(SUM(CASE t.kind
                        WHEN 'TAKE' THEN t.quantity_milliunits
                        WHEN 'RETURN' THEN -t.quantity_milliunits
                        ELSE 0 END), 0) > 0
      INTO v_any_taken
    FROM public.bulk_order_takes t
    JOIN public.bulk_order_lines l
      ON l.customer_id = t.customer_id AND l.id = t.line_id
    WHERE t.customer_id = p_customer AND l.order_id = p_order_id;
    IF NOT v_any_taken THEN
      UPDATE public.bulk_orders
      SET status = 'CANCELLED', cancelled_at = now(),
          cancelled_by = p_actor, updated_at = now()
      WHERE customer_id = p_customer AND id = p_order_id;
    END IF;
  END IF;

  UPDATE public.bulk_orders SET updated_at = now()
  WHERE customer_id = p_customer AND id = p_order_id;

  v_totals := public.pos_bulk_order_totals(p_customer, p_order_id);
  v_value := (v_old_totals->>'grand_total')::bigint - (v_totals->>'grand_total')::bigint;
  v_items_ref := LEAST(v_value, (v_old_totals->>'paid')::bigint);
  v_refund := CASE WHEN v_rest THEN v_value ELSE v_items_ref END;
  IF v_refund > 0 AND upper(COALESCE(p_refund_method,'')) = 'REST' THEN
    IF v_value > (v_old_totals->>'balance')::bigint THEN
      RAISE EXCEPTION 'Only % is unpaid. Give the money back by cash or bank.', v_old_totals->>'balance';
    END IF;
  ELSIF v_refund > 0 THEN
    PERFORM public.pos_bulk_order_refund(p_customer, p_actor, p_order_id,
      v_refund, v_items_ref, p_refund_method, p_refund_cash, p_refund_bank);
  END IF;
  PERFORM public.pos_bulk_order_reserve_web(
    p_customer, p_actor, p_order_id, v_before);
END;
$$;

CREATE FUNCTION public.pos_bulk_order_is_owner(p_customer uuid, p_actor text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.pos_users pu
    WHERE pu.customer_id = p_customer AND pu.id = p_actor
      AND pu.role = 'OWNER' AND pu.active AND pu.deleted_at IS NULL
  );
$$;

CREATE FUNCTION public.pos_bulk_order_json(p_customer uuid, p_order_id text) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT body || jsonb_build_object('totals', totals)
  FROM public.pos_bulk_orders_full
  WHERE customer_id = p_customer AND id = p_order_id;
$$;

CREATE FUNCTION public.pos_bulk_order_line_taken(p_customer uuid, p_line_id text) RETURNS bigint
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT COALESCE(SUM(CASE t.kind
                      WHEN 'TAKE' THEN t.quantity_milliunits
                      WHEN 'RETURN' THEN -t.quantity_milliunits
                      ELSE 0 END), 0)::bigint
  FROM public.bulk_order_takes t
  WHERE t.customer_id = p_customer AND t.line_id = p_line_id;
$$;

CREATE FUNCTION public.pos_bulk_order_pay_core(p_customer uuid, p_actor text, p_payload jsonb, p_from_sync boolean DEFAULT false) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_pay        jsonb := p_payload->'bulk_order_payment';
  v_id         text;
  v_order_id   text;
  v_kind       text;
  v_method     text;
  v_amount     bigint;
  v_items_part bigint;
  v_workers_part bigint;
  v_created_at timestamptz;
  v_order      public.bulk_orders%ROWTYPE;
  v_totals     jsonb;
  v_items_bal  bigint;
  v_workers_bal bigint;
  v_exp_items  bigint;
  v_exp_workers bigint;
  v_inserted   int;
  v_shift      text;
BEGIN
  IF v_pay IS NULL OR jsonb_typeof(v_pay) <> 'object' THEN
    RAISE EXCEPTION 'Faktur payment payload is missing.';
  END IF;
  v_id := v_pay->>'id';
  v_order_id := v_pay->>'order_id';
  v_kind := upper(COALESCE(v_pay->>'kind', ''));
  -- Taking a payment back copies the payment itself, never what was sent. One
  -- id for each payment, so undoing it twice counts once.
  IF v_kind = 'UNDO' THEN
    SELECT v_pay || jsonb_build_object('method', bp.method, 'bank_name', bp.bank_name,
        'amount_minor_units', bp.amount_minor_units, 'items_part_minor_units', bp.items_part_minor_units,
        'workers_part_minor_units', bp.workers_part_minor_units, 'group_id', bp.group_id)
      INTO v_pay
      FROM public.bulk_order_payments bp
     WHERE bp.customer_id = p_customer AND bp.order_id = v_order_id
       AND bp.kind = 'PAYMENT' AND 'undo:' || bp.id = v_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'This payment was not found.'; END IF;
  END IF;
  v_method := upper(COALESCE(v_pay->>'method', ''));
  v_amount := COALESCE((v_pay->>'amount_minor_units')::bigint, 0);
  v_items_part := COALESCE((v_pay->>'items_part_minor_units')::bigint, 0);
  v_workers_part := COALESCE((v_pay->>'workers_part_minor_units')::bigint, 0);
  IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN
    IF v_kind <> 'REFUND' THEN RAISE EXCEPTION 'Only an active owner can do this.'; END IF;
    PERFORM public.pos_require_any_feature(p_customer,p_actor,ARRAY['bulk_orders','pickups']);
  END IF;
  IF v_id IS NULL OR v_order_id IS NULL OR v_amount <= 0 THEN
    RAISE EXCEPTION 'Faktur payment payload is incomplete.';
  END IF;
  IF v_kind NOT IN ('PAYMENT', 'REFUND', 'UNDO')
     OR v_method NOT IN ('CASH', 'BANK') THEN
    RAISE EXCEPTION 'Faktur payment kind or method is invalid.';
  END IF;
  IF v_items_part + v_workers_part <> v_amount
     AND NOT (v_kind = 'REFUND' AND v_items_part >= 0 AND v_workers_part >= 0
       AND v_items_part + v_workers_part < v_amount) THEN
    RAISE EXCEPTION 'Faktur payment parts do not add up to the amount.';
  END IF;
  v_created_at := COALESCE(
    NULLIF(v_pay->>'created_at', '')::timestamptz, now());

  SELECT * INTO v_order
    FROM public.bulk_orders
    WHERE customer_id = p_customer AND id = v_order_id
    FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Faktur has not landed.';
  END IF;

  IF EXISTS (SELECT 1 FROM public.bulk_order_payments WHERE customer_id=p_customer AND id=v_id) THEN RETURN; END IF;
  IF NOT p_from_sync AND v_order.rest_moved_at IS NOT NULL THEN
    RAISE EXCEPTION 'This faktur cannot be paid.';
  END IF;
  v_totals := public.pos_bulk_order_totals(p_customer, v_order_id);

  IF v_kind = 'PAYMENT' THEN
    IF NOT p_from_sync AND v_amount > (v_totals->>'balance')::bigint THEN
      RAISE EXCEPTION 'More than the order''s balance.';
    END IF;
    v_items_bal := (v_totals->>'items_total')::bigint
                 - (v_totals->>'items_paid')::bigint;
  ELSIF v_kind = 'UNDO' THEN
    IF v_amount > (v_totals->>'paid')::bigint THEN
      RAISE EXCEPTION 'Money of this payment was given back already.';
    END IF;
  ELSE
    IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN
      IF v_amount > (v_totals->>'overpaid')::bigint AND
         COALESCE((SELECT SUM(bp.amount_minor_units) FROM public.bulk_order_payments bp
          WHERE bp.customer_id=p_customer AND bp.order_id=v_order_id AND bp.created_by=p_actor AND bp.kind='REFUND'),0) + v_amount >
         COALESCE((SELECT SUM((l.cancelled_milliunits * l.unit_price_minor_units + 500)/1000 +
           (l.cancelled_milliunits * l.workers_price_minor_units + 500)/1000)
           FROM public.bulk_order_lines l WHERE l.customer_id=p_customer AND l.order_id=v_order_id AND l.deleted_at IS NULL),0)
      THEN RAISE EXCEPTION 'Refund exceeds cancelled goods value.'; END IF;
    END IF;
    IF v_items_part + v_workers_part > (v_totals->>'paid')::bigint THEN
      RAISE EXCEPTION 'Refund exceeds the amount paid on the faktur.';
    END IF;
    -- What was never marked as paid goes back only for cancelled goods.
    IF v_items_part + v_workers_part < v_amount
       AND v_amount - v_items_part - v_workers_part + COALESCE((
         SELECT SUM(bp.amount_minor_units - bp.items_part_minor_units - bp.workers_part_minor_units)
         FROM public.bulk_order_payments bp
         WHERE bp.customer_id=p_customer AND bp.order_id=v_order_id AND bp.kind='REFUND'),0) >
       COALESCE((SELECT SUM((l.quantity_milliunits * l.unit_price_minor_units + 500)/1000 +
           (l.quantity_milliunits * l.workers_price_minor_units + 500)/1000 -
           ((l.quantity_milliunits - l.cancelled_milliunits) * l.unit_price_minor_units + 500)/1000 -
           ((l.quantity_milliunits - l.cancelled_milliunits) * l.workers_price_minor_units + 500)/1000)
         FROM public.bulk_order_lines l WHERE l.customer_id=p_customer AND l.order_id=v_order_id AND l.deleted_at IS NULL),0)
    THEN RAISE EXCEPTION 'Refund exceeds cancelled goods value.'; END IF;
  END IF;

  -- Cash given back leaves a drawer that exists here. A payment is only a note.
  IF v_kind = 'REFUND' THEN
    SELECT sh.id INTO v_shift FROM public.shifts sh
     WHERE sh.customer_id = p_customer
       AND (sh.id = v_pay->>'shift_id' OR sh.status = 'OPEN')
     ORDER BY (sh.id = v_pay->>'shift_id') DESC NULLS LAST LIMIT 1;
    IF v_shift IS NULL AND v_method = 'CASH' THEN
      v_shift := public.pos_ensure_shift(p_customer, p_actor, NULL);
    END IF;
  END IF;

  INSERT INTO public.bulk_order_payments (
    customer_id, id, order_id, kind, method, amount_minor_units,
    items_part_minor_units, workers_part_minor_units,
    group_id, created_by, created_at, received_at, bank_name, shift_id)
  VALUES (
    p_customer, v_id, v_order_id, v_kind, v_method, v_amount,
    v_items_part, v_workers_part,
    NULLIF(v_pay->>'group_id', ''),
    p_actor, v_created_at, now(),
    public.pos_bank_name(v_method, v_pay->>'bank_name'), v_shift)
  ON CONFLICT (customer_id, id) DO NOTHING;
  GET DIAGNOSTICS v_inserted = ROW_COUNT;
  IF v_inserted = 0 THEN
    RETURN; -- replay
  END IF;
  IF v_kind = 'PAYMENT' THEN
    PERFORM public.pos_faktur_payment_log(
      p_customer, p_actor, v_order_id,
      COALESCE(NULLIF(v_pay->>'group_id', ''), v_id), v_created_at);
  ELSIF v_kind = 'UNDO' THEN
    INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
    VALUES ('f' || v_id, p_customer, p_actor, 'FAKTUR_PAYMENT_UNDONE',
      'Undid the payment of ' || public.pos_format_br(v_amount) || ' on faktur '
        || public.pos_faktur_sentence(p_customer, v_order_id) || '.', v_created_at)
    ON CONFLICT (customer_id, id) DO NOTHING;
  END IF;
END;
$$;

CREATE FUNCTION public.pos_bulk_order_payload(p_customer uuid, p_order_id text) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT jsonb_build_object(
    'bulk_order', jsonb_build_object(
      'id', o.id,
      'customer_id', o.pos_customer_id,
      'store_id', o.store_id,
      'status', o.status,
      'note', o.note,
      'created_by', o.created_by,
      'created_at', o.created_at,
      'updated_at', o.updated_at,
      'checked_at', o.checked_at,
      'checked_by', o.checked_by,
      'released_at', o.released_at,
      'released_by', o.released_by,
      'paid_step_at', o.paid_step_at,
      'paid_step_by', o.paid_step_by,
      'cancelled_at', o.cancelled_at,
      'cancelled_by', o.cancelled_by),
    'lines', COALESCE((
      SELECT jsonb_agg(to_jsonb(l) ORDER BY l.line_no, l.id)
      FROM public.bulk_order_lines l
      WHERE l.customer_id = o.customer_id AND l.order_id = o.id),
      '[]'::jsonb))
  FROM public.bulk_orders o
  WHERE o.customer_id = p_customer AND o.id = p_order_id;
$$;

CREATE FUNCTION public.pos_bulk_order_release(p_customer uuid, p_actor text, p_order_id text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_payload jsonb;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_actor, 'bulk_orders');
  v_payload := public.pos_bulk_order_payload(p_customer, p_order_id);
  IF v_payload IS NULL THEN
    RAISE EXCEPTION 'Faktur not found.';
  END IF;
  -- Release does not need the Paid step.
  v_payload := jsonb_set(
    jsonb_set(v_payload, '{bulk_order,released_at}', to_jsonb(now())),
    '{bulk_order,released_by}', to_jsonb(p_actor));
  PERFORM public.pos_bulk_order_save_core(
    p_customer, p_actor, v_payload, false);
END;
$$;

CREATE FUNCTION public.pos_bulk_order_reserve_core(p_customer uuid, p_actor text, p_payload jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_so       jsonb := p_payload->'stock_operation';
  v_order_id text := p_payload->>'order_id';
  v_mv       jsonb;
  v_mv_count int := 0;
  v_order    public.bulk_orders%ROWTYPE;
BEGIN
  PERFORM public.pos_require_any_feature(p_customer, p_actor, ARRAY['bulk_orders','pickups']);
  IF v_so IS NULL OR jsonb_typeof(v_so) <> 'object' THEN
    RAISE EXCEPTION 'Bulk order reserve payload is missing.';
  END IF;
  IF upper(COALESCE(v_so->>'kind', '')) <> 'ADJUSTMENT'
     OR upper(COALESCE(v_so->>'status', '')) <> 'POSTED'
     OR v_so->>'source_kind' IS DISTINCT FROM 'BULK_ORDER_RESERVE'
     OR v_so->>'source_id' IS DISTINCT FROM v_order_id THEN
    RAISE EXCEPTION 'Bulk order reserve stock operation is invalid.';
  END IF;
  SELECT * INTO v_order
    FROM public.bulk_orders
    WHERE customer_id = p_customer AND id = v_order_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Faktur has not landed.';
  END IF;
  IF v_so->>'store_id' IS DISTINCT FROM v_order.store_id THEN
    RAISE EXCEPTION 'Bulk order reserve store does not match the faktur.';
  END IF;
  FOR v_mv IN
    SELECT value FROM pg_catalog.jsonb_array_elements(
      COALESCE(p_payload->'stock_movements', '[]'::jsonb)) AS m(value)
    WHERE jsonb_typeof(m.value) = 'object'
  LOOP
    v_mv_count := v_mv_count + 1;
    IF upper(COALESCE(v_mv->>'kind', '')) NOT IN
         ('ADJUSTMENT_OUT', 'ADJUSTMENT_IN')
       OR NOT EXISTS (
         -- C-fix2: an edit that removes a line soft-deletes it before its
         -- reserve entity lands, so accept any line of this order.
         SELECT 1 FROM public.bulk_order_lines l
         WHERE l.customer_id = p_customer AND l.order_id = v_order_id
           AND l.product_id = v_mv->>'product_id') THEN
      RAISE EXCEPTION 'Bulk order reserve movement does not match a line.';
    END IF;
  END LOOP;
  IF v_mv_count = 0 THEN
    RAISE EXCEPTION 'Bulk order reserve needs at least one movement.';
  END IF;
  -- Replay guard: the operation id is the idempotency key.
  IF EXISTS (
    SELECT 1 FROM public.stock_operations
    WHERE customer_id = p_customer AND id = v_so->>'id') THEN
    RETURN;
  END IF;
  PERFORM public.pos_apply_stock_operation(
    p_customer, v_so->>'id',
    jsonb_build_object(
      'stock_operation', v_so,
      'stocktake_lines', '[]'::jsonb,
      'stock_movements', COALESCE(p_payload->'stock_movements', '[]'::jsonb)),
    p_actor);
END;
$$;

CREATE FUNCTION public.pos_bulk_order_reserve_web(p_customer uuid, p_actor text, p_order_id text, p_before jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_after    jsonb := public.pos_bulk_order_reserved(p_customer, p_order_id);
  v_order    public.bulk_orders%ROWTYPE;
  v_op_id    text := gen_random_uuid()::text;
  v_mvs      jsonb := '[]'::jsonb;
  v_prod     text;
  v_delta    bigint;
  v_before_q bigint;
  v_after_q  bigint;
  v_seq      int := 0;
  v_cost_mm  bigint;
BEGIN
  SELECT * INTO v_order
    FROM public.bulk_orders
    WHERE customer_id = p_customer AND id = p_order_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Faktur has not landed.';
  END IF;
  FOR v_prod IN
    SELECT DISTINCT k FROM pg_catalog.jsonb_object_keys(
      (COALESCE(p_before, '{}'::jsonb) || v_after)) AS k
    ORDER BY k
  LOOP
    v_before_q := COALESCE((COALESCE(p_before, '{}'::jsonb)->>v_prod)::bigint, 0);
    v_after_q := COALESCE((v_after->>v_prod)::bigint, 0);
    v_delta := v_after_q - v_before_q;
    IF v_delta = 0 THEN CONTINUE; END IF;
    IF v_delta > 0 THEN
      v_mvs := v_mvs || jsonb_build_array(jsonb_build_object(
        'id', v_op_id || ':' || v_seq,
        'operation_id', v_op_id,
        'kind', 'ADJUSTMENT_OUT',
        'store_id', v_order.store_id,
        'product_id', v_prod,
        'quantity_milliunits', v_delta,
        'unit_cost_mm', NULL,
        'occurred_at', now(),
        'created_at', now()));
    ELSE
      SELECT l.unit_cost_mm INTO v_cost_mm
        FROM public.bulk_order_lines l
       WHERE l.customer_id = p_customer AND l.order_id = p_order_id
         AND l.product_id = v_prod AND l.deleted_at IS NULL
       ORDER BY l.line_no, l.id
       LIMIT 1;
      IF v_cost_mm IS NULL THEN
        SELECT pp.avg_cost_mm INTO v_cost_mm
          FROM public.pos_products pp
         WHERE pp.customer_id = p_customer AND pp.id = v_prod;
      END IF;
      v_mvs := v_mvs || jsonb_build_array(jsonb_build_object(
        'id', v_op_id || ':' || v_seq,
        'operation_id', v_op_id,
        'kind', 'ADJUSTMENT_IN',
        'store_id', v_order.store_id,
        'product_id', v_prod,
        'quantity_milliunits', -v_delta,
        'unit_cost_mm', v_cost_mm,
        'occurred_at', now(),
        'created_at', now()));
    END IF;
    v_seq := v_seq + 1;
  END LOOP;
  IF v_seq = 0 THEN RETURN; END IF;
  PERFORM public.pos_apply_stock_operation(
    p_customer, v_op_id,
    jsonb_build_object(
      'stock_operation', jsonb_build_object(
        'id', v_op_id,
        'kind', 'ADJUSTMENT',
        'status', 'POSTED',
        'store_id', v_order.store_id,
        'notes', 'FAKTUR_RESERVE',
        'source_kind', 'BULK_ORDER_RESERVE',
        'source_id', p_order_id,
        'created_by', p_actor,
        'created_at', now(),
        'posted_at', now()),
      'stocktake_lines', '[]'::jsonb,
      'stock_movements', v_mvs),
    p_actor);
END;
$$;

CREATE FUNCTION public.pos_bulk_order_reserved(p_customer uuid, p_order_id text) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT COALESCE(jsonb_object_agg(product_id, qty), '{}'::jsonb)
    FROM (
      SELECT l.product_id,
             SUM(public.pos_billed_to_smallest(
               l.quantity_milliunits - l.cancelled_milliunits,
               l.unit_factor_milliunits))::bigint AS qty
        FROM public.bulk_order_lines l
        JOIN public.bulk_orders o
          ON o.customer_id = l.customer_id AND o.id = l.order_id
       WHERE l.customer_id = p_customer AND l.order_id = p_order_id
         AND l.deleted_at IS NULL AND o.status <> 'CANCELLED'
       GROUP BY l.product_id
    ) r;
$$;

CREATE FUNCTION public.pos_bulk_order_save_core(p_customer uuid, p_actor text, p_payload jsonb, p_from_sync boolean DEFAULT false) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_bo          jsonb := p_payload->'bulk_order';
  v_id          text;
  v_pos_customer text;
  v_store       text;
  v_status      text;
  v_note        text;
  v_created_at  timestamptz;
  v_updated_at  timestamptz;
  v_checked_at  timestamptz;
  v_checked_by  text;
  v_paid_step_at timestamptz;
  v_paid_step_by text;
  v_released_at timestamptz;
  v_released_by text;
  v_cancelled_at timestamptz;
  v_cancelled_by text;
  v_existing    public.bulk_orders%ROWTYPE;
  v_owner       boolean;
  v_state_change boolean;
  v_line        jsonb;
  v_lid         text;
  v_lrow        public.bulk_order_lines%ROWTYPE;
  v_taken       bigint;
  v_qty         bigint;
  v_cancel      bigint;
  v_deleted     timestamptz;
  v_seen        text[] := '{}';
  v_totals      jsonb;
  v_refund      bigint;
  v_refund_method text;
  v_shift_id    text;
  v_before      jsonb := '{}'::jsonb;
BEGIN
  IF v_bo IS NULL OR jsonb_typeof(v_bo) <> 'object' THEN
    RAISE EXCEPTION 'Faktur payload is missing.';
  END IF;
  v_id := v_bo->>'id';
  v_pos_customer := v_bo->>'customer_id';
  v_store := v_bo->>'store_id';
  IF v_id IS NULL OR v_id = ''
     OR v_pos_customer IS NULL OR v_pos_customer = ''
     OR v_store IS NULL OR v_store = '' THEN
    RAISE EXCEPTION 'Faktur payload is incomplete.';
  END IF;
  v_status := upper(COALESCE(NULLIF(v_bo->>'status', ''), 'OPEN'));
  IF v_status NOT IN ('OPEN', 'CANCELLED') THEN
    RAISE EXCEPTION 'Faktur status is invalid.';
  END IF;
  IF COALESCE((v_bo->>'front_balance_minor_units')::bigint, 0) < 0 THEN
    RAISE EXCEPTION 'የፊት ቀሪ cannot be negative.';
  END IF;
  IF v_pos_customer IN ('walk-in', 'giveaway') THEN
    RAISE EXCEPTION 'This customer cannot have a faktur.';
  END IF;
  v_note := NULLIF(v_bo->>'note', '');
  v_created_at := COALESCE(NULLIF(v_bo->>'created_at', '')::timestamptz, now());
  v_updated_at := COALESCE(NULLIF(v_bo->>'updated_at', '')::timestamptz, now());
  v_checked_at := NULLIF(v_bo->>'checked_at', '')::timestamptz;
  v_checked_by := NULLIF(v_bo->>'checked_by', '');
  v_paid_step_at := NULLIF(v_bo->>'paid_step_at', '')::timestamptz;
  v_paid_step_by := NULLIF(v_bo->>'paid_step_by', '');
  v_released_at := NULLIF(v_bo->>'released_at', '')::timestamptz;
  v_released_by := NULLIF(v_bo->>'released_by', '');
  v_cancelled_at := NULLIF(v_bo->>'cancelled_at', '')::timestamptz;
  v_cancelled_by := NULLIF(v_bo->>'cancelled_by', '');
  v_owner := public.pos_bulk_order_is_owner(p_customer, p_actor);

  SELECT * INTO v_existing
    FROM public.bulk_orders
    WHERE customer_id = p_customer AND id = v_id
    FOR UPDATE;

  IF NOT FOUND THEN
    -- CREATE: feature-gated; checked_at is ALWAYS stamped at
    -- Create. Released/cancelled on create stay owner-only.
    PERFORM public.pos_require_feature(p_customer, p_actor, 'bulk_orders');
    IF v_status <> 'OPEN' OR v_cancelled_at IS NOT NULL
       OR NULLIF(v_bo->>'rest_moved_at','') IS NOT NULL
       OR (NOT p_from_sync AND (v_released_at IS NOT NULL OR v_bo->>'archived_at' IS NOT NULL)) THEN
      IF NOT v_owner THEN
        RAISE EXCEPTION 'Only the owner can create a released or cancelled faktur.';
      END IF;
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.pos_customers pc
      WHERE pc.customer_id = p_customer AND pc.id = v_pos_customer) THEN
      RAISE EXCEPTION 'Faktur customer has not landed.';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.bulk_customers bc
      WHERE bc.customer_id = p_customer
        AND bc.pos_customer_id = v_pos_customer) THEN
      RAISE EXCEPTION 'This customer is not on the faktur list.';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.stores st
      WHERE st.customer_id = p_customer AND st.id = v_store
        AND st.deleted_at IS NULL) THEN
      RAISE EXCEPTION 'Faktur store has not landed.';
    END IF;
    INSERT INTO public.bulk_orders (
      customer_id, id, pos_customer_id, order_no, store_id, status, note, front_balance_minor_units, discount_on,
      created_by, created_at, updated_at,
      checked_at, checked_by, released_at, released_by,
      paid_step_at, paid_step_by,
      cancelled_at, cancelled_by, archived_at, archived_by, rest_moved_at, rest_moved_by, received_at)
    VALUES (
      p_customer, v_id, v_pos_customer, NULL, v_store, v_status, v_note, COALESCE((v_bo->>'front_balance_minor_units')::bigint, 0), COALESCE((v_bo->>'discount_on')::boolean, false),
      p_actor, v_created_at, v_updated_at,
      COALESCE(v_checked_at, v_created_at), COALESCE(v_checked_by, p_actor),
      v_released_at, CASE WHEN v_released_at IS NOT NULL THEN p_actor END,
      v_paid_step_at, CASE WHEN v_paid_step_at IS NOT NULL THEN p_actor END,
      v_cancelled_at, v_cancelled_by,
      CASE WHEN p_from_sync THEN NULLIF(v_bo->>'archived_at','')::timestamptz END,
      CASE WHEN p_from_sync AND v_bo->>'archived_at' IS NOT NULL THEN p_actor END,
      CASE WHEN v_owner THEN NULLIF(v_bo->>'rest_moved_at','')::timestamptz END,
      CASE WHEN v_owner AND v_bo->>'rest_moved_at' IS NOT NULL THEN p_actor END, now());

    FOR v_line IN
      SELECT value FROM pg_catalog.jsonb_array_elements(
        COALESCE(p_payload->'lines', '[]'::jsonb)) AS l(value)
      WHERE jsonb_typeof(l.value) = 'object'
    LOOP
      v_lid := v_line->>'id';
      IF v_lid IS NULL OR v_lid = '' THEN
        RAISE EXCEPTION 'Faktur line is missing its id.';
      END IF;
      IF COALESCE((v_line->>'quantity_milliunits')::bigint, 0) <= 0 THEN
        RAISE EXCEPTION 'A faktur line needs a positive quantity.';
      END IF;
      INSERT INTO public.bulk_order_lines (
        customer_id, id, order_id, line_no, product_id,
        product_name_snapshot, unit_label, unit_factor_milliunits,
        quantity_milliunits, list_price_minor_units,
        unit_price_minor_units, workers_price_minor_units,
        unit_cost_mm, cancelled_milliunits,
        created_at, updated_at, deleted_at, received_at)
      VALUES (
        p_customer, v_lid, v_id,
        COALESCE((v_line->>'line_no')::integer, 0),
        v_line->>'product_id',
        COALESCE(v_line->>'product_name_snapshot', ''),
        NULLIF(v_line->>'unit_label', ''),
        COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000),
        (v_line->>'quantity_milliunits')::bigint,
        COALESCE((v_line->>'list_price_minor_units')::bigint, 0),
        -- Nobody types a price at create, owner included.
        CASE WHEN p_from_sync THEN COALESCE((v_line->>'unit_price_minor_units')::bigint, 0) ELSE public.pos_bulk_line_price(p_customer, v_line->>'product_id', v_line->>'unit_label', COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000), COALESCE((v_bo->>'discount_on')::boolean, false)) END,
        COALESCE((v_line->>'workers_price_minor_units')::bigint, 0),
        (SELECT pp.avg_cost_mm FROM public.pos_products pp
          WHERE pp.customer_id = p_customer
            AND pp.id = v_line->>'product_id'),
        COALESCE((v_line->>'cancelled_milliunits')::bigint, 0),
        COALESCE(NULLIF(v_line->>'created_at', '')::timestamptz, now()),
        COALESCE(NULLIF(v_line->>'updated_at', '')::timestamptz, now()),
        NULLIF(v_line->>'deleted_at', '')::timestamptz,
        now());
    END LOOP;
    IF NOT p_from_sync THEN
      PERFORM public.pos_bulk_order_reserve_web(
        p_customer, p_actor, v_id, '{}'::jsonb);
    END IF;
    PERFORM public.pos_faktur_state_log(p_customer, p_actor, v_id, p_from_sync, NULL, NULL);
    RETURN;
  END IF;

  -- EDIT: only a released faktur or a state transition is
  -- owner-only; an unreleased faktur may be edited by owner or 'bulk_orders'.
  v_before := public.pos_bulk_order_reserved(p_customer, v_id);
  v_state_change :=
    v_existing.checked_at IS DISTINCT FROM v_checked_at
    OR v_existing.checked_by IS DISTINCT FROM v_checked_by
    OR v_existing.released_at IS DISTINCT FROM v_released_at
    OR v_existing.released_by IS DISTINCT FROM v_released_by
    OR v_existing.cancelled_at IS DISTINCT FROM v_cancelled_at
    OR v_existing.cancelled_by IS DISTINCT FROM v_cancelled_by
    OR v_existing.status IS DISTINCT FROM v_status;

  IF NOT v_owner THEN
    PERFORM public.pos_require_any_feature(p_customer, p_actor, ARRAY['bulk_orders','pickups']);
    IF v_status IS DISTINCT FROM v_existing.status
       OR v_cancelled_at IS DISTINCT FROM v_existing.cancelled_at
       OR (v_existing.released_at IS NOT NULL AND (
         v_released_at IS DISTINCT FROM v_existing.released_at
         OR v_released_by IS DISTINCT FROM v_existing.released_by
         OR v_pos_customer IS DISTINCT FROM v_existing.pos_customer_id
         OR v_note IS DISTINCT FROM v_existing.note
         OR v_checked_at IS DISTINCT FROM v_existing.checked_at
         OR v_checked_by IS DISTINCT FROM v_existing.checked_by
         OR v_paid_step_at IS DISTINCT FROM v_existing.paid_step_at
         OR v_paid_step_by IS DISTINCT FROM v_existing.paid_step_by))
       OR (v_bo ? 'rest_moved_at' AND (NOT p_from_sync OR NULLIF(v_bo->>'rest_moved_at','') IS NOT NULL) AND NULLIF(v_bo->>'rest_moved_at','')::timestamptz IS DISTINCT FROM v_existing.rest_moved_at)
       OR (v_existing.released_at IS NOT NULL AND (
         COALESCE((v_bo->>'front_balance_minor_units')::bigint,v_existing.front_balance_minor_units) <> v_existing.front_balance_minor_units
         OR COALESCE((v_bo->>'discount_on')::boolean,v_existing.discount_on) <> v_existing.discount_on
         OR EXISTS (
           SELECT 1 FROM public.bulk_order_lines l
           LEFT JOIN LATERAL (SELECT value AS j FROM jsonb_array_elements(COALESCE(p_payload->'lines','[]'::jsonb))
             WHERE value->>'id'=l.id LIMIT 1) x ON true
           WHERE l.customer_id=p_customer AND l.order_id=v_id AND (
             x.j IS NULL OR x.j->>'product_id' IS DISTINCT FROM l.product_id
             OR (x.j->>'unit_label') IS DISTINCT FROM l.unit_label
             OR COALESCE((x.j->>'unit_factor_milliunits')::bigint,1000) <> l.unit_factor_milliunits
             OR (x.j->>'quantity_milliunits')::bigint <> l.quantity_milliunits
             OR (x.j->>'list_price_minor_units')::bigint IS DISTINCT FROM l.list_price_minor_units
             OR (x.j->>'unit_price_minor_units')::bigint <> l.unit_price_minor_units
             OR (x.j->>'workers_price_minor_units')::bigint <> l.workers_price_minor_units
             OR NULLIF(x.j->>'deleted_at','')::timestamptz IS DISTINCT FROM l.deleted_at
             OR COALESCE((x.j->>'cancelled_milliunits')::bigint,0) < l.cancelled_milliunits))
         OR EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(p_payload->'lines','[]'::jsonb)) j
           WHERE NOT EXISTS (SELECT 1 FROM public.bulk_order_lines l WHERE l.customer_id=p_customer AND l.order_id=v_id AND l.id=j->>'id'))
       ))
    THEN RAISE EXCEPTION 'Only the owner can change a released faktur.'; END IF;
    IF v_existing.released_at IS NULL AND v_released_at IS NULL THEN
      PERFORM public.pos_require_feature(p_customer,p_actor,'bulk_orders');
    END IF;
  END IF;
  IF NOT v_owner AND v_bo->>'archived_at' IS NOT NULL THEN
    PERFORM public.pos_require_feature(p_customer,p_actor,'bulk_orders');
  END IF;
  IF v_existing.archived_at IS NOT NULL AND NOT p_from_sync THEN
    RAISE EXCEPTION 'This faktur is in history.';
  END IF;
  IF NOT p_from_sync AND (v_bo->>'archived_at')::timestamptz IS DISTINCT FROM v_existing.archived_at THEN
    RAISE EXCEPTION 'Use Save to history.';
  END IF;

  IF v_existing.store_id IS DISTINCT FROM v_store THEN
    RAISE EXCEPTION 'The store cannot change after the faktur is created.';
  END IF;

  UPDATE public.bulk_orders SET
    pos_customer_id = v_pos_customer,
    store_id = v_store,
    status = v_status,
    note = v_note,
    front_balance_minor_units = COALESCE((v_bo->>'front_balance_minor_units')::bigint, v_existing.front_balance_minor_units),
    discount_on = COALESCE((v_bo->>'discount_on')::boolean, v_existing.discount_on),
    archived_at = CASE WHEN p_from_sync THEN COALESCE(v_existing.archived_at, NULLIF(v_bo->>'archived_at','')::timestamptz) ELSE v_existing.archived_at END,
    archived_by = CASE WHEN p_from_sync AND NULLIF(v_bo->>'archived_at','') IS NOT NULL
      THEN COALESCE(v_existing.archived_by, p_actor) ELSE v_existing.archived_by END,
    rest_moved_at = CASE WHEN v_owner AND v_bo ? 'rest_moved_at' THEN NULLIF(v_bo->>'rest_moved_at','')::timestamptz ELSE v_existing.rest_moved_at END,
    rest_moved_by = CASE WHEN v_owner AND v_bo ? 'rest_moved_at' THEN CASE WHEN v_bo->>'rest_moved_at' IS NOT NULL THEN p_actor END ELSE v_existing.rest_moved_by END,
    updated_at = v_updated_at,
    checked_at = COALESCE(v_existing.checked_at, v_checked_at, v_created_at),
    checked_by = COALESCE(v_existing.checked_by, v_checked_by, p_actor),
    released_at = v_released_at,
    released_by = CASE WHEN v_existing.released_at IS NULL AND v_released_at IS NOT NULL
      THEN p_actor ELSE v_existing.released_by END,
    paid_step_at = COALESCE(v_existing.paid_step_at, v_paid_step_at),
    paid_step_by = COALESCE(v_existing.paid_step_by, v_paid_step_by),
    cancelled_at = v_cancelled_at,
    cancelled_by = v_cancelled_by
  WHERE customer_id = p_customer AND id = v_id;
  PERFORM public.pos_faktur_state_log(p_customer, p_actor, v_id, p_from_sync,
    v_existing.archived_at, v_existing.rest_moved_at);

  FOR v_line IN
    SELECT value FROM pg_catalog.jsonb_array_elements(
      COALESCE(p_payload->'lines', '[]'::jsonb)) AS l(value)
    WHERE jsonb_typeof(l.value) = 'object'
  LOOP
    v_lid := v_line->>'id';
    IF v_lid IS NULL OR v_lid = '' THEN
      RAISE EXCEPTION 'Faktur line is missing its id.';
    END IF;
    v_seen := v_seen || v_lid;
    v_qty := COALESCE((v_line->>'quantity_milliunits')::bigint, 0);
    v_cancel := COALESCE((v_line->>'cancelled_milliunits')::bigint, 0);
    v_deleted := NULLIF(v_line->>'deleted_at', '')::timestamptz;
    IF v_qty <= 0 THEN
      RAISE EXCEPTION 'A faktur line needs a positive quantity.';
    END IF;

    SELECT * INTO v_lrow
      FROM public.bulk_order_lines
      WHERE customer_id = p_customer AND id = v_lid
      FOR UPDATE;

    IF v_lrow.id IS NULL THEN
      IF NOT p_from_sync AND v_cancel <> 0 THEN
        RAISE EXCEPTION 'Cancel goods through cancel_bulk_order_lines.';
      END IF;
      INSERT INTO public.bulk_order_lines (
        customer_id, id, order_id, line_no, product_id,
        product_name_snapshot, unit_label, unit_factor_milliunits,
        quantity_milliunits, list_price_minor_units,
        unit_price_minor_units, workers_price_minor_units,
        unit_cost_mm, cancelled_milliunits,
        created_at, updated_at, deleted_at, received_at)
      VALUES (
        p_customer, v_lid, v_id,
        COALESCE((v_line->>'line_no')::integer, 0),
        v_line->>'product_id',
        COALESCE(v_line->>'product_name_snapshot', ''),
        NULLIF(v_line->>'unit_label', ''),
        COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000),
        v_qty,
        COALESCE((v_line->>'list_price_minor_units')::bigint, 0),
        CASE WHEN v_owner OR p_from_sync
             THEN COALESCE((v_line->>'unit_price_minor_units')::bigint, 0)
             ELSE public.pos_bulk_line_price(p_customer, v_line->>'product_id', v_line->>'unit_label', COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000), COALESCE((v_bo->>'discount_on')::boolean, false))
        END,
        COALESCE((v_line->>'workers_price_minor_units')::bigint, 0),
        (SELECT pp.avg_cost_mm FROM public.pos_products pp
          WHERE pp.customer_id = p_customer AND pp.id = v_line->>'product_id'),
        v_cancel,
        COALESCE(NULLIF(v_line->>'created_at', '')::timestamptz, now()),
        COALESCE(NULLIF(v_line->>'updated_at', '')::timestamptz, now()),
        v_deleted,
        now());
      CONTINUE;
    END IF;

    v_taken := public.pos_bulk_order_line_taken(p_customer, v_lid);
    IF v_lrow.order_id IS DISTINCT FROM v_id THEN
      RAISE EXCEPTION 'Faktur line belongs to another order.';
    END IF;
    IF NOT p_from_sync AND v_qty < v_taken + v_cancel THEN
      RAISE EXCEPTION 'Line quantity cannot be below taken plus cancelled.';
    END IF;
    IF NOT p_from_sync AND v_deleted IS NOT NULL AND v_taken <> 0 THEN
      RAISE EXCEPTION 'A line with taken goods cannot be deleted; cancel it instead.';
    END IF;
    IF NOT p_from_sync AND v_cancel > v_lrow.cancelled_milliunits THEN
      RAISE EXCEPTION 'Cancel goods through cancel_bulk_order_lines.';
    END IF;
    IF NOT v_owner AND v_cancel < v_lrow.cancelled_milliunits THEN
      RAISE EXCEPTION 'Cancelled quantity can only grow for the owner.';
    END IF;

    UPDATE public.bulk_order_lines SET
      order_id = v_id,
      line_no = COALESCE((v_line->>'line_no')::integer, v_lrow.line_no),
      product_id = v_line->>'product_id',
      product_name_snapshot = COALESCE(
        v_line->>'product_name_snapshot', v_lrow.product_name_snapshot),
      unit_label = NULLIF(v_line->>'unit_label', ''),
      unit_factor_milliunits = COALESCE(
        (v_line->>'unit_factor_milliunits')::bigint,
        v_lrow.unit_factor_milliunits),
      quantity_milliunits = v_qty,
      list_price_minor_units = COALESCE(
        (v_line->>'list_price_minor_units')::bigint,
        v_lrow.list_price_minor_units),
      unit_price_minor_units = CASE
        WHEN NOT p_from_sync AND v_existing.discount_on IS DISTINCT FROM
          COALESCE((v_bo->>'discount_on')::boolean,v_existing.discount_on)
          AND v_lrow.product_id = v_line->>'product_id'
          AND v_lrow.unit_label IS NOT DISTINCT FROM NULLIF(v_line->>'unit_label','')
          AND (NOT v_owner OR
            COALESCE((v_line->>'unit_price_minor_units')::bigint,v_lrow.unit_price_minor_units) = v_lrow.unit_price_minor_units OR
            (v_line->>'unit_price_minor_units')::bigint = public.pos_bulk_line_price(
              p_customer,v_lrow.product_id,v_lrow.unit_label,v_lrow.unit_factor_milliunits,
              COALESCE((v_bo->>'discount_on')::boolean,v_existing.discount_on)))
          AND v_lrow.unit_price_minor_units = public.pos_bulk_line_price(p_customer,
            v_lrow.product_id,v_lrow.unit_label,v_lrow.unit_factor_milliunits,v_existing.discount_on)
        THEN public.pos_bulk_line_price(p_customer,v_lrow.product_id,v_lrow.unit_label,
          v_lrow.unit_factor_milliunits,COALESCE((v_bo->>'discount_on')::boolean,v_existing.discount_on))
        WHEN v_owner OR p_from_sync
        THEN COALESCE((v_line->>'unit_price_minor_units')::bigint,
                      v_lrow.unit_price_minor_units)
        WHEN v_lrow.product_id = v_line->>'product_id'
             AND v_lrow.unit_label IS NOT DISTINCT FROM
                 NULLIF(v_line->>'unit_label', '')
             AND v_lrow.unit_factor_milliunits = COALESCE(
                   (v_line->>'unit_factor_milliunits')::bigint,
                   v_lrow.unit_factor_milliunits)
          THEN v_lrow.unit_price_minor_units
        ELSE public.pos_bulk_line_price(p_customer, v_line->>'product_id', v_line->>'unit_label', COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000), COALESCE((v_bo->>'discount_on')::boolean, false))
        END,
      workers_price_minor_units = COALESCE(
        (v_line->>'workers_price_minor_units')::bigint,
        v_lrow.workers_price_minor_units),
      cancelled_milliunits = v_cancel,
      updated_at = COALESCE(
        NULLIF(v_line->>'updated_at', '')::timestamptz, now()),
      deleted_at = v_deleted
    WHERE customer_id = p_customer AND id = v_lid;
  END LOOP;

  FOR v_lrow IN
    SELECT * FROM public.bulk_order_lines
    WHERE customer_id = p_customer AND order_id = v_id
      AND deleted_at IS NULL
  LOOP
    IF NOT (v_lrow.id = ANY(v_seen)) THEN
      v_taken := public.pos_bulk_order_line_taken(p_customer, v_lrow.id);
      IF NOT p_from_sync AND v_taken <> 0 THEN
        RAISE EXCEPTION 'A line with taken goods cannot be deleted; cancel it instead.';
      END IF;
      UPDATE public.bulk_order_lines
      SET deleted_at = now(), updated_at = now()
      WHERE customer_id = p_customer AND id = v_lrow.id;
    END IF;
  END LOOP;

  -- A faktur is checked at create; uncheck refunds first and
  -- clears the cost snapshot.
  IF v_existing.checked_at IS NOT NULL AND v_checked_at IS NULL THEN
    v_totals := public.pos_bulk_order_totals(p_customer, v_id);
    IF (v_totals->>'paid')::bigint <> 0 THEN
      RAISE EXCEPTION 'Refund the payments before unchecking.';
    END IF;
    UPDATE public.bulk_order_lines l SET
      unit_cost_mm = NULL, updated_at = now()
    WHERE l.customer_id = p_customer AND l.order_id = v_id
      AND l.deleted_at IS NULL;
  END IF;

  IF NOT p_from_sync THEN
    v_totals := public.pos_bulk_order_totals(p_customer, v_id);
    v_refund := (v_totals->>'overpaid')::bigint;
    IF v_refund > 0 THEN
      v_refund_method := upper(COALESCE(p_payload->>'refund_method', ''));
      IF NOT v_owner THEN
        RAISE EXCEPTION 'Only the owner can refund a faktur.';
      END IF;
      IF v_refund_method NOT IN ('CASH', 'BANK', 'BOTH') THEN
        RAISE EXCEPTION 'Refund needed: %', v_refund;
      END IF;
      PERFORM public.pos_bulk_order_refund(p_customer, p_actor, v_id,
        v_refund, v_refund, v_refund_method,
        (p_payload->>'refund_cash_minor')::bigint, p_payload->>'bank_name');
    END IF;
    PERFORM public.pos_bulk_order_reserve_web(
      p_customer, p_actor, v_id, v_before);
  END IF;
END;
$$;

CREATE FUNCTION public.pos_bulk_order_set_rest_moved(p_customer uuid, p_actor text, p_order_id text, p_moved boolean) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE v_old timestamptz;
BEGIN
  IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN RAISE EXCEPTION 'Only an active owner can do this.'; END IF;
  SELECT rest_moved_at INTO v_old FROM public.bulk_orders
    WHERE customer_id=p_customer AND id=p_order_id FOR UPDATE;
  UPDATE public.bulk_orders SET rest_moved_at=CASE WHEN p_moved THEN now() END,
    rest_moved_by=CASE WHEN p_moved THEN p_actor END, updated_at=now()
    WHERE customer_id=p_customer AND id=p_order_id AND archived_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'This faktur is in history or was not found.'; END IF;
  PERFORM public.pos_faktur_state_log(p_customer, p_actor, p_order_id, false, NULL, v_old);
END; $$;

CREATE FUNCTION public.pos_bulk_order_take_core(p_customer uuid, p_actor text, p_payload jsonb, p_from_sync boolean DEFAULT false) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_take      jsonb := p_payload->'bulk_order_take';
  v_id        text;
  v_order_id  text;
  v_line_id   text;
  v_kind      text;
  v_qty       bigint;
  v_created_at timestamptz;
  v_order     public.bulk_orders%ROWTYPE;
  v_line      public.bulk_order_lines%ROWTYPE;
  v_taken     bigint;
  v_active    bigint;
  v_untaken   bigint;
  v_owner     boolean;
  v_inserted  int;
  v_label     text;
  v_qty_text  text;
  v_workers   bigint;
BEGIN
  IF v_take IS NULL OR jsonb_typeof(v_take) <> 'object' THEN
    RAISE EXCEPTION 'Faktur take payload is missing.';
  END IF;
  v_id := v_take->>'id';
  v_order_id := v_take->>'order_id';
  v_line_id := v_take->>'line_id';
  v_kind := upper(COALESCE(v_take->>'kind', ''));
  v_qty := COALESCE((v_take->>'quantity_milliunits')::bigint, 0);
  IF v_id IS NULL OR v_order_id IS NULL OR v_line_id IS NULL
     OR v_qty <= 0 THEN
    RAISE EXCEPTION 'Faktur take payload is incomplete.';
  END IF;
  IF v_kind NOT IN ('TAKE', 'RETURN', 'LATER') THEN
    RAISE EXCEPTION 'Faktur take kind is invalid.';
  END IF;
  v_created_at := COALESCE(
    NULLIF(v_take->>'created_at', '')::timestamptz, now());
  v_owner := public.pos_bulk_order_is_owner(p_customer, p_actor);

  SELECT * INTO v_order
    FROM public.bulk_orders
    WHERE customer_id = p_customer AND id = v_order_id
    FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Faktur has not landed.';
  END IF;
  SELECT * INTO v_line
    FROM public.bulk_order_lines
    WHERE customer_id = p_customer AND id = v_line_id
    FOR UPDATE;
  IF NOT FOUND OR v_line.order_id IS DISTINCT FROM v_order_id THEN
    RAISE EXCEPTION 'Faktur line has not landed.';
  END IF;
  IF NOT p_from_sync AND v_order.status <> 'OPEN' THEN
    RAISE EXCEPTION 'Faktur is not open.';
  END IF;

  v_active := v_line.quantity_milliunits - v_line.cancelled_milliunits;
  v_taken := public.pos_bulk_order_line_taken(p_customer, v_line_id);
  v_untaken := v_active - v_taken;

  IF EXISTS (SELECT 1 FROM public.bulk_order_takes WHERE customer_id=p_customer AND id=v_id) THEN RETURN; END IF;
  IF NOT p_from_sync AND v_order.archived_at IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.bulk_order_takes WHERE customer_id=p_customer AND line_id=v_line_id AND kind='LATER')
  THEN RAISE EXCEPTION 'This faktur is in history.'; END IF;
  IF v_kind = 'TAKE' THEN
    IF NOT v_owner THEN
      IF EXISTS (SELECT 1 FROM public.bulk_order_takes WHERE customer_id=p_customer AND line_id=v_line_id AND kind='LATER') THEN
        PERFORM public.pos_require_any_feature(p_customer,p_actor,ARRAY['bulk_orders_take','pickups']);
      ELSE
        PERFORM public.pos_require_feature(p_customer,p_actor,'bulk_orders_take');
      END IF;
    END IF;
    IF NOT p_from_sync AND v_order.released_at IS NULL AND NOT EXISTS (
      SELECT 1 FROM public.bulk_order_takes t
       WHERE t.customer_id = p_customer AND t.line_id = v_line_id
         AND t.kind = 'LATER') THEN
      RAISE EXCEPTION 'Faktur is not released.';
    END IF;
    -- Two devices can give the same goods while apart: the first one counts.
    -- What the same person took back again right after leaves room for it.
    IF v_qty > v_untaken + (CASE WHEN p_from_sync THEN COALESCE((
        SELECT SUM((m.payload->'bulk_order_take'->>'quantity_milliunits')::bigint)
          FROM public.sync_mirror m
         WHERE m.customer_id = p_customer AND m.entity_type = 'bulk_order_take'
           AND m.apply_status = 'PENDING'
           AND m.payload->'bulk_order_take'->>'kind' = 'RETURN'
           AND m.payload->'bulk_order_take'->>'line_id' = v_line_id), 0)
      ELSE 0 END) THEN
      RAISE EXCEPTION 'Take exceeds the untaken quantity.';
    END IF;
  ELSIF v_kind = 'LATER' THEN
    IF NOT v_owner THEN
      PERFORM public.pos_require_any_feature(p_customer,p_actor,ARRAY['bulk_orders','bulk_orders_take']);
    END IF;
    IF NOT p_from_sync AND v_order.released_at IS NULL THEN
      RAISE EXCEPTION 'Faktur is not released.';
    END IF;
    IF NOT p_from_sync AND (v_qty <> v_untaken OR v_qty <= 0) THEN
      RAISE EXCEPTION 'LATER quantity must equal the untaken quantity.';
    END IF;
  ELSE
    IF NOT v_owner THEN
      RAISE EXCEPTION 'Only an active owner can return faktur goods.';
    END IF;
    IF v_qty > v_taken THEN
      RAISE EXCEPTION 'Return exceeds the taken quantity.';
    END IF;
  END IF;

  -- Replay guard: the take row is the idempotency key.
  INSERT INTO public.bulk_order_takes (
    customer_id, id, order_id, line_id, kind, quantity_milliunits,
    stock_operation_id, created_by, created_at, received_at)
  VALUES (
    p_customer, v_id, v_order_id, v_line_id, v_kind, v_qty,
    NULL, p_actor, v_created_at, now())
  ON CONFLICT (customer_id, id) DO NOTHING;
  GET DIAGNOSTICS v_inserted = ROW_COUNT;
  IF v_inserted = 0 THEN
    RETURN;
  END IF;

  -- One BULK_LOAD / BULK_RETURN entry per TAKE/RETURN, deterministic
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
  END IF;
END;
$$;

CREATE FUNCTION public.pos_bulk_order_totals(p_customer uuid, p_order_id text) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT totals FROM public.pos_bulk_orders_full
  WHERE customer_id = p_customer AND id = p_order_id;
$$;

CREATE FUNCTION public.pos_bulk_order_unrelease(p_customer uuid, p_actor text, p_order_id text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_payload jsonb;
BEGIN
  IF NOT public.pos_bulk_order_is_owner(p_customer, p_actor) THEN
    RAISE EXCEPTION 'Only an active owner can do this.';
  END IF;
  v_payload := public.pos_bulk_order_payload(p_customer, p_order_id);
  IF v_payload IS NULL THEN
    RAISE EXCEPTION 'Bulk order not found.';
  END IF;
  v_payload := jsonb_set(
    jsonb_set(v_payload, '{bulk_order,released_at}', 'null'::jsonb),
    '{bulk_order,released_by}', 'null'::jsonb);
  PERFORM public.pos_bulk_order_save_core(
    p_customer, p_actor, v_payload, false);
END;
$$;

CREATE FUNCTION public.pos_bulk_orders_append_only() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
BEGIN
  RAISE EXCEPTION 'bulk order ledger tables are append-only';
END;
$$;

CREATE FUNCTION public.pos_cancel_pickup_remainder(p_customer uuid, p_user text, p_sale_id text, p_lines jsonb, p_refund_method text, p_note text DEFAULT NULL::text, p_refund_bank text DEFAULT NULL::text, p_refund_cash bigint DEFAULT 0) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_refund bigint;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_user, 'pickups');
  v_refund := public.pos_pickup_cancel_core(
    p_customer, p_user, p_sale_id, p_lines, p_refund_method, p_note, p_refund_bank, p_refund_cash);
  RETURN jsonb_build_object('ok', true, 'refund_minor', v_refund);
END;
$$;

CREATE FUNCTION public.pos_cancel_sale_picklists(p_customer uuid, p_sale_id text, p_user text) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  UPDATE public.picklist_items pi
  SET deleted_at = now(), updated_at = now()
  FROM public.picklists pl
  WHERE pl.customer_id = p_customer AND pl.sale_id = p_sale_id
    AND pl.deleted_at IS NULL AND pl.status <> 'COMPLETED'
    AND pi.customer_id = p_customer AND pi.picklist_id = pl.id
    AND pi.deleted_at IS NULL;
  UPDATE public.picklists
  SET deleted_at = now(), updated_at = now()
  WHERE customer_id = p_customer AND sale_id = p_sale_id
    AND deleted_at IS NULL AND status <> 'COMPLETED';
$$;

CREATE FUNCTION public.pos_cash_movement_void_approve(p_customer uuid, p_actor text, p_movement_id text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
DECLARE
  v_payout record;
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
  SELECT * INTO v_payout FROM public.cash_movements
   WHERE customer_id = p_customer AND id = p_movement_id
     AND purpose = 'WORKERS_PAY' AND type = 'WITHDRAWAL';
  IF FOUND THEN
    INSERT INTO public.workers_pay_entries (
      customer_id, id, kind, source_id, amount_minor_units, note,
      created_by, created_at)
    VALUES (
      p_customer, 'wp:payvoid:' || p_movement_id, 'PAYOUT_VOID',
      p_movement_id, v_payout.amount_minor_units, v_payout.reason,
      p_actor, now())
    ON CONFLICT (customer_id, id) DO NOTHING;
    INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
    VALUES (gen_random_uuid(), p_customer, p_actor, 'WORKERS_PAY_VOIDED',
      'Workers'' pay payout voided '
        || to_char(v_payout.amount_minor_units::numeric / 100,
                   'FM999999990.00') || ' Br', now());
  END IF;
END;
$$;

CREATE FUNCTION public.pos_cash_movement_void_reject(p_customer uuid, p_actor text, p_movement_id text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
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
$$;

CREATE FUNCTION public.pos_cash_movement_void_request(p_customer uuid, p_actor text, p_movement_id text, p_reason text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  IF p_reason IS NULL OR btrim(p_reason) = '' THEN
    RAISE EXCEPTION 'A reason is required to void a cash movement.';
  END IF;
  UPDATE public.cash_movements
     SET void_status = 'PENDING', void_reason = p_reason,
         void_requested_by = p_actor, void_requested_at = now(),
         voided_by = NULL, voided_at = NULL
   WHERE customer_id = p_customer AND id = p_movement_id
     AND COALESCE(void_status, '') NOT IN ('PENDING', 'APPROVED');
  IF NOT FOUND THEN
    IF EXISTS (SELECT 1 FROM public.cash_movements
        WHERE customer_id = p_customer AND id = p_movement_id) THEN
      RAISE EXCEPTION 'This movement is already voided or waiting.';
    END IF;
    RAISE EXCEPTION 'That cash movement could not be found.';
  END IF;
  IF public.pos_bulk_order_is_owner(p_customer, p_actor) THEN
    PERFORM public.pos_cash_movement_void_approve(p_customer, p_actor, p_movement_id);
  END IF;
END;
$$;

CREATE FUNCTION public.pos_cash_void_sync(p_customer uuid, p_actor text, p_id text, p_payload jsonb) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v jsonb := p_payload->'cash_void';
  v_want text := upper(COALESCE(p_payload->'cash_void'->>'void_status', ''));
  v_now text;
BEGIN
  IF v_want NOT IN ('PENDING', 'APPROVED', 'REJECTED') OR COALESCE(btrim(v->>'void_reason'), '') = '' THEN
    RAISE EXCEPTION 'The cash void is incomplete.';
  END IF;
  PERFORM public.pos_require_feature(p_customer, p_actor, 'register');
  SELECT COALESCE(void_status, '') INTO v_now FROM public.cash_movements
  WHERE customer_id = p_customer AND id = p_id FOR UPDATE;
  IF NOT FOUND THEN RETURN 'DEFERRED: the cash movement has not landed yet.'; END IF;
  IF v_now = 'APPROVED' OR v_now = v_want THEN RETURN NULL; END IF;
  IF v_now <> 'PENDING' THEN
    UPDATE public.cash_movements SET void_status = 'PENDING',
      void_reason = btrim(v->>'void_reason'),
      void_requested_by = COALESCE((SELECT id FROM public.pos_users
        WHERE customer_id = p_customer AND id = v->>'void_requested_by'), p_actor),
      void_requested_at = COALESCE(public.pos_clamp_business_time(v->>'void_requested_at'), now()),
      voided_by = NULL, voided_at = NULL
    WHERE customer_id = p_customer AND id = p_id;
  END IF;
  IF v_want = 'APPROVED' THEN
    PERFORM public.pos_cash_movement_void_approve(p_customer, p_actor, p_id);
  ELSIF v_want = 'REJECTED' THEN
    PERFORM public.pos_cash_movement_void_reject(p_customer, p_actor, p_id);
  END IF;
  RETURN NULL;
END;
$$;

CREATE FUNCTION public.pos_cashier_performance(p_customer uuid, p_start timestamp with time zone, p_end timestamp with time zone) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE res jsonb;
BEGIN
  SELECT COALESCE(jsonb_agg(t ORDER BY t.total_revenue DESC), '[]'::jsonb) INTO res FROM (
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
  ) t;
  RETURN res;
END;
$$;

CREATE FUNCTION public.pos_clamp_business_time(p_value text) RETURNS timestamp with time zone
    LANGUAGE plpgsql STABLE
    SET search_path TO 'pg_catalog', 'public'
    AS $$
DECLARE
  v timestamptz;
BEGIN
  IF p_value IS NULL OR btrim(p_value) = '' THEN
    RETURN NULL;
  END IF;
  BEGIN
    v := p_value::timestamptz;
  EXCEPTION WHEN others THEN
    RETURN NULL;
  END;
  IF v IS NULL OR isfinite(v) IS NOT TRUE THEN
    RETURN NULL;
  END IF;
  IF v < now() - interval '90 days' THEN
    RETURN now();
  END IF;
  RETURN LEAST(now() + interval '10 minutes', v);
END;
$$;

CREATE FUNCTION public.pos_close_shift(p_customer uuid, p_user text, p_shift_id text, p_closing bigint) RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_user, 'register');
  RETURN public.pos_close_shift_unchecked(
    p_customer, p_user, p_shift_id, p_closing);
END;
$$;

CREATE FUNCTION public.pos_close_shift_unchecked(p_customer uuid, p_user text, p_shift_id text, p_closing bigint) RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  expected    bigint;
  updated     int;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext(p_customer::text));
  IF p_closing < 0 THEN
    RAISE EXCEPTION 'Closing cash cannot be negative.';
  END IF;

  PERFORM 1 FROM public.shifts
  WHERE customer_id = p_customer AND id = p_shift_id AND status = 'OPEN'
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Shift is no longer open.';
  END IF;

  expected := public.pos_expected_cash(p_customer, p_shift_id);

  UPDATE public.shifts
  SET closing_cash_minor_units = p_closing, expected_cash_minor_units = expected,
      status = 'CLOSED', closed_at = now()
  WHERE customer_id = p_customer AND id = p_shift_id AND status = 'OPEN';
  GET DIAGNOSTICS updated = ROW_COUNT;
  IF updated = 0 THEN
    RAISE EXCEPTION 'Shift is no longer open.';
  END IF;

  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid(), p_customer, p_user, 'SHIFT_CLOSED',
    'Expected ' || expected || ', Counted ' || p_closing ||
    ', Difference ' || (p_closing - expected), now());
  RETURN expected;
END;
$$;

CREATE FUNCTION public.pos_confirm_stocktake(p_customer uuid, p_actor text, p_operation_id text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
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

CREATE FUNCTION public.pos_cost_new_average(p_on_hand_milliunits numeric, p_avg_cost_mm numeric, p_in_milliunits numeric, p_in_cost_mm numeric) RETURNS numeric
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  SELECT CASE
    WHEN p_on_hand_milliunits IS NULL OR p_on_hand_milliunits <= 0
         OR p_avg_cost_mm IS NULL
      THEN p_in_cost_mm
    WHEN p_in_milliunits IS NULL OR p_in_milliunits <= 0
         OR p_in_cost_mm IS NULL
      THEN p_avg_cost_mm
    ELSE round(
      (p_on_hand_milliunits * p_avg_cost_mm
       + p_in_milliunits * p_in_cost_mm)
      / (p_on_hand_milliunits + p_in_milliunits))
  END;
$$;

CREATE FUNCTION public.pos_cost_value_minor(p_qty_milli bigint, p_cost_mm bigint) RETURNS bigint
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  SELECT CASE
    WHEN p_qty_milli IS NULL OR p_cost_mm IS NULL THEN 0
    ELSE round(p_qty_milli::numeric * p_cost_mm::numeric / 1000000)::bigint
  END;
$$;

CREATE FUNCTION public.pos_create_inventory_product(p_customer uuid, p_user text, p_product jsonb, p_store_id text, p_on_hand bigint, p_reorder bigint) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
DECLARE
  v_product_id text := COALESCE(NULLIF(p_product->>'id', ''), gen_random_uuid()::text);
  v_name       text := btrim(COALESCE(p_product->>'name', ''));
  v_unit       text := btrim(COALESCE(p_product->>'unit', ''));
  v_sell       bigint := COALESCE((p_product->>'selling_price_minor_units')::bigint, -1);
  v_discount bigint := (p_product->>'discount_price_minor_units')::bigint;
  v_buy        bigint := COALESCE((p_product->>'bought_price_minor_units')::bigint, 0);
  v_code       text;
  v_inv_id     text := gen_random_uuid()::text;
  v_image      text := NULLIF(p_product->>'image_data', '');
  v_rows       bigint;
BEGIN
  IF v_name = '' THEN RAISE EXCEPTION 'A product name is required.'; END IF;
  IF v_unit = '' THEN RAISE EXCEPTION 'A unit is required.'; END IF;
  IF v_discount > v_sell OR v_discount < 0 THEN RAISE EXCEPTION 'Discount cannot be above the selling price or negative.'; END IF;
  IF v_sell < 0 OR v_buy < 0 THEN RAISE EXCEPTION 'Prices cannot be negative.'; END IF;
  IF p_on_hand < 0 OR p_reorder < 0 THEN
    RAISE EXCEPTION 'Quantities cannot be negative.';
  END IF;
  -- Lock the live store row: pos_delete_store takes the same lock before
  -- tombstoning, so stock creation and store deletion serialize on it.
  PERFORM 1 FROM public.stores
  WHERE customer_id = p_customer AND id = p_store_id AND deleted_at IS NULL
  FOR UPDATE;
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows = 0 THEN
    RAISE EXCEPTION 'The selected store does not exist.';
  END IF;
  -- Product names are unique per tenant (case/space-insensitive) in the
  -- native repository. Serialize this check across tills and across both
  -- creation paths (this RPC and pos_sync_apply) so two devices cannot pass
  -- the check concurrently and create indistinguishable saved names.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(
      p_customer::text || ':' || lower(v_name),
      0
    )
  );
  IF EXISTS (
    SELECT 1 FROM public.pos_products
    WHERE customer_id = p_customer
      AND lower(btrim(name)) = lower(v_name)
  ) THEN
    RAISE EXCEPTION 'A product named "%" already exists.', v_name;
  END IF;
  -- pos_products.code is nullable here but a duplicate would still collide
  -- on the tenant+code index when one exists; fall back to the id.
  v_code := NULLIF(btrim(COALESCE(p_product->>'code', '')), '');
  IF v_code IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.pos_products
    WHERE customer_id = p_customer AND code = v_code AND id <> v_product_id
  ) THEN
    v_code := v_product_id;
  END IF;
  IF v_code IS NULL THEN v_code := v_product_id; END IF;

  -- Same image budget pos_sync_apply enforces: ~190 KB base64 is what the
  -- encodeProof pipeline guarantees; 400k chars leaves headroom.
  IF v_image IS NOT NULL THEN
    IF length(v_image) > 400000
       OR (length(v_image) % 4) <> 0
       OR v_image !~ '^[A-Za-z0-9+/]+={0,2}$' THEN
      RAISE EXCEPTION 'Product image is not valid base64 image data.';
    END IF;
  END IF;

  -- Bought price is a cost field — actors without cost_profit store 0.
  IF NOT public.pos_user_has_feature(p_customer, p_user, 'cost_profit') THEN
    v_buy := 0;
  END IF;

  INSERT INTO public.pos_products (
    id, customer_id, name, code, category, unit,
    selling_price_minor_units, bought_price_minor_units, discount_price_minor_units,
    pack_units_json, is_active, created_at, updated_at)
  VALUES (
    v_product_id, p_customer, v_name, v_code,
    NULLIF(p_product->>'category', ''), v_unit,
    v_sell, v_buy, v_discount,
    NULLIF(p_product->>'pack_units_json', ''),
    1, now(), now());

  INSERT INTO public.store_inventory (
    id, customer_id, store_id, product_id,
    on_hand_milliunits, reorder_milliunits, created_at, updated_at)
  VALUES (
    v_inv_id, p_customer, p_store_id, v_product_id,
    p_on_hand, p_reorder, now(), now());

  -- Optional photo, same transaction: an invalid image raises above and
  -- rolls the product and its opening stock back with it.
  IF v_image IS NOT NULL THEN
    INSERT INTO public.product_images (
      customer_id, product_id, image_data, created_at, updated_at)
    VALUES (p_customer, v_product_id, v_image, now(), now());
  END IF;

  RETURN jsonb_build_object(
    'product_id', v_product_id, 'inventory_id', v_inv_id);
END;
$_$;

CREATE FUNCTION public.pos_create_inventory_product_multi(p_customer uuid, p_user text, p_product jsonb, p_store_stocks jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_product_id text := COALESCE(NULLIF(p_product->>'id', ''), gen_random_uuid()::text);
  v_name       text := btrim(COALESCE(p_product->>'name', ''));
  v_unit       text := btrim(COALESCE(p_product->>'unit', ''));
  v_sell       bigint := COALESCE((p_product->>'selling_price_minor_units')::bigint, -1);
  v_discount bigint := (p_product->>'discount_price_minor_units')::bigint;
  v_buy        bigint := COALESCE((p_product->>'bought_price_minor_units')::bigint, 0);
  v_code       text;
  v_category   text := NULLIF(p_product->>'category', '');
  v_weight_text text := NULLIF(p_product->>'weight_text', '');
  v_desc_text  text := NULLIF(p_product->>'description_text', '');
  v_image_id   text := NULLIF(p_product->>'image_id', '');
  v_store_stock jsonb;
  v_inv_id     text;
  v_store_count integer := 0;
BEGIN
  IF v_name = '' THEN RAISE EXCEPTION 'A product name is required.'; END IF;
  IF v_unit = '' THEN RAISE EXCEPTION 'A unit is required.'; END IF;
  IF v_discount > v_sell OR v_discount < 0 THEN RAISE EXCEPTION 'Discount cannot be above the selling price or negative.'; END IF;
  IF v_sell < 0 OR v_buy < 0 THEN RAISE EXCEPTION 'Prices cannot be negative.'; END IF;

  -- Validate all store stocks
  IF p_store_stocks IS NULL OR jsonb_typeof(p_store_stocks) <> 'array' THEN
    RAISE EXCEPTION 'store_stocks must be a non-empty array.';
  END IF;
  v_store_count := jsonb_array_length(p_store_stocks);
  IF v_store_count = 0 THEN
    RAISE EXCEPTION 'At least one store stock is required.';
  END IF;

  -- Validate each stock entry
  FOR v_store_stock IN SELECT * FROM jsonb_array_elements(p_store_stocks)
  LOOP
    IF (v_store_stock->>'store_id') IS NULL OR btrim(v_store_stock->>'store_id') = '' THEN
      RAISE EXCEPTION 'Each store stock must have a store_id.';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.stores
      WHERE customer_id = p_customer AND id = btrim(v_store_stock->>'store_id') AND deleted_at IS NULL
    ) THEN
      RAISE EXCEPTION 'Store "%" does not exist.', btrim(v_store_stock->>'store_id');
    END IF;
    IF (v_store_stock->>'on_hand_milliunits') IS NULL OR (v_store_stock->>'on_hand_milliunits')::bigint < 0 THEN
      RAISE EXCEPTION 'on_hand_milliunits must be non-negative.';
    END IF;
    IF (v_store_stock->>'reorder_milliunits') IS NULL OR (v_store_stock->>'reorder_milliunits')::bigint < 0 THEN
      RAISE EXCEPTION 'reorder_milliunits must be non-negative.';
    END IF;
  END LOOP;

  -- Check duplicate active product name
  IF EXISTS (
    SELECT 1 FROM public.pos_products
    WHERE customer_id = p_customer AND is_active = 1
      AND lower(btrim(name)) = lower(v_name)
  ) THEN
    RAISE EXCEPTION 'A product named "%" already exists.', v_name;
  END IF;

  -- Handle SKU/code
  v_code := NULLIF(btrim(COALESCE(p_product->>'code', '')), '');
  IF v_code IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.pos_products
    WHERE customer_id = p_customer AND code = v_code AND id <> v_product_id
  ) THEN
    v_code := v_product_id;
  END IF;
  IF v_code IS NULL THEN v_code := v_product_id; END IF;

  -- Bought price is a cost field — actors without cost_profit store 0.
  IF NOT public.pos_user_has_feature(p_customer, p_user, 'cost_profit') THEN
    v_buy := 0;
  END IF;

  -- Create product
  INSERT INTO public.pos_products (
    id, customer_id, name, code, category, unit,
    selling_price_minor_units, bought_price_minor_units, discount_price_minor_units,
    weight_text, description_text, image_id, pack_units_json,
    is_active, created_at, updated_at)
  VALUES (
    v_product_id, p_customer, v_name, v_code,
    v_category, v_unit,
    v_sell, v_buy, v_discount,
    v_weight_text, v_desc_text, v_image_id,
    NULLIF(p_product->>'pack_units_json', ''),
    1, now(), now());

  -- Create all store_inventory rows atomically
  FOR v_store_stock IN SELECT * FROM jsonb_array_elements(p_store_stocks)
  LOOP
    v_inv_id := gen_random_uuid()::text;
    INSERT INTO public.store_inventory (
      id, customer_id, store_id, product_id,
      on_hand_milliunits, reorder_milliunits, created_at, updated_at)
    VALUES (
      v_inv_id, p_customer, btrim(v_store_stock->>'store_id'), v_product_id,
      (v_store_stock->>'on_hand_milliunits')::bigint,
      (v_store_stock->>'reorder_milliunits')::bigint,
      now(), now());
  END LOOP;

  RETURN jsonb_build_object('product_id', v_product_id, 'store_count', v_store_count);
END;
$$;

CREATE FUNCTION public.pos_create_sale(p_customer uuid, p_cashier text, p_device text, p_shift_id text, p_receipt text, p_items jsonb, p_payment text, p_discount bigint, p_amount_paid bigint, p_customer_name text DEFAULT NULL::text, p_sale_id text DEFAULT NULL::text, p_payments jsonb DEFAULT NULL::jsonb, p_credit_customer_id text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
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
  v_pay jsonb;
  v_pay_id text;
  v_pay_method text;
  v_pay_amount bigint;
  v_pay_seen text[] := '{}';
  v_pay_total bigint := 0;
  v_pay_collected bigint := 0;
  v_has_loan boolean := false;
  v_derived text;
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
    IF NOT v_sync AND (store_record.deleted_at IS NOT NULL
       OR NOT store_record.pos_direct_deduction) THEN
      RAISE EXCEPTION 'INVENTORY_STORE_NOT_DIRECT: store is not eligible for direct POS deduction.';
    END IF;

    SELECT * INTO product_record FROM public.pos_products
    WHERE customer_id = p_customer AND id = v_product_id
    FOR SHARE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: product has not landed yet.';
    END IF;
    IF NOT v_sync AND product_record.is_active IS DISTINCT FROM 1 THEN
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

  -- A MIXED sale is only meaningful as a set of tenders. Without
  -- allocations the header's amount_paid is unaccounted cash and the drawer
  -- cannot reconcile it, so refuse the sale rather than book a mystery split.
  IF upper(COALESCE(p_payment, '')) = 'MIXED'
     AND (p_payments IS NULL
          OR jsonb_typeof(p_payments) <> 'array'
          OR jsonb_array_length(p_payments) = 0) THEN
    RAISE EXCEPTION 'Mixed sale requires payment allocations.';
  END IF;

  -- A LOAN part is money owed by a person. Naming nobody (or somebody
  -- who has been removed) would leave the debt attached to no account, so the
  -- customer must exist and be live before anything is written. Locked so a
  -- concurrent delete cannot win the race between this check and the insert.
  IF p_credit_customer_id IS NOT NULL THEN
    PERFORM 1 FROM public.pos_customers pc
    WHERE pc.customer_id = p_customer
      AND pc.id = p_credit_customer_id
      AND (v_sync OR pc.deleted_at IS NULL)
    FOR SHARE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Loan part requires a credit customer.';
    END IF;
  END IF;

  base_result := public.pos_create_sale_authorized_base(
    p_customer, p_cashier, p_device, p_shift_id, p_receipt, p_items,
    p_payment, p_discount, p_amount_paid, p_customer_name, p_sale_id);

  -- Credit link (customer_credit): the POS customer this sale's loan
  -- portion is booked against. Idempotent — replays rewrite the same value.
  IF p_credit_customer_id IS NOT NULL THEN
    UPDATE public.sales
    SET credit_customer_id = p_credit_customer_id
    WHERE customer_id = p_customer AND id = base_result->>'id';
  END IF;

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

  -- Mixed-payment allocation (sale_payments). p_payments is a
  -- JSON array of {id, method, amount_minor_units}; absent or empty keeps
  -- the legacy single-method header behavior. When present, the tenders
  -- must sum to the recomputed total, use each method at most once, and
  -- derive the same payment_method header the caller claimed.
  IF p_payments IS NOT NULL AND jsonb_typeof(p_payments) = 'array'
     AND jsonb_array_length(p_payments) > 0 THEN
    FOR v_pay IN SELECT * FROM jsonb_array_elements(p_payments) LOOP
      IF jsonb_typeof(v_pay) <> 'object' THEN
        RAISE EXCEPTION 'Every payment must be an object.';
      END IF;
      v_pay_id := NULLIF(btrim(v_pay->>'id'), '');
      v_pay_method := upper(COALESCE(v_pay->>'method', ''));
      IF jsonb_typeof(v_pay->'amount_minor_units') <> 'number' THEN
        RAISE EXCEPTION 'Payment amount must be a number.';
      END IF;
      v_pay_amount := (v_pay->>'amount_minor_units')::bigint;
      IF v_pay_id IS NULL
         OR v_pay_method NOT IN ('CASH', 'BANK', 'LOAN')
         OR v_pay_amount <= 0
         OR v_pay_amount > 9007199254740991
         OR v_pay_method = ANY(v_pay_seen) THEN
        RAISE EXCEPTION 'Invalid payment allocation.';
      END IF;
      v_pay_seen := array_append(v_pay_seen, v_pay_method);
      v_pay_total := v_pay_total + v_pay_amount;
      IF v_pay_method IN ('CASH', 'BANK') THEN
        v_pay_collected := v_pay_collected + v_pay_amount;
      ELSE
        v_has_loan := true;
      END IF;
    END LOOP;
    IF v_pay_total <> (base_result->>'total_minor_units')::bigint THEN
      RAISE EXCEPTION 'Payment allocations do not sum to the sale total.';
    END IF;
    v_derived := CASE
      WHEN v_pay_collected = 0 THEN 'LOAN'
      WHEN v_pay_seen = ARRAY['CASH']::text[] THEN 'CASH'
      WHEN v_pay_seen = ARRAY['BANK']::text[] THEN 'BANK'
      ELSE 'MIXED' END;
    IF v_derived IS DISTINCT FROM upper(COALESCE(p_payment, '')) THEN
      RAISE EXCEPTION 'Payment method % does not match its allocation.', p_payment;
    END IF;
    IF v_derived = 'MIXED'
       AND p_amount_paid IS DISTINCT FROM v_pay_collected THEN
      RAISE EXCEPTION 'Mixed sale amount paid must equal cash + bank collected.';
    END IF;
    -- The allocation loop is the last word on whether debt exists. A
    -- LOAN part must name a live customer even when the caller passed the id
    -- on the header only after the base wrote the row; checking here too
    -- covers a header that disagreed with its own tenders.
    IF v_has_loan AND p_credit_customer_id IS NULL THEN
      RAISE EXCEPTION 'Loan part requires a credit customer.';
    END IF;
    FOR v_pay IN SELECT * FROM jsonb_array_elements(p_payments) LOOP
      INSERT INTO public.sale_payments
        (id, customer_id, sale_id, method, amount_minor_units, created_at, bank_name)
      VALUES (
        btrim(v_pay->>'id'), p_customer, base_result->>'id',
        upper(v_pay->>'method'),
        (v_pay->>'amount_minor_units')::bigint, now(),
        public.pos_bank_name(v_pay->>'method', v_pay->>'bank_name'));
    END LOOP;
  END IF;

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

CREATE FUNCTION public.pos_create_sale(p_customer uuid, p_cashier text, p_device text, p_shift_id text, p_receipt text, p_items jsonb, p_payment text, p_discount bigint, p_amount_paid bigint, p_customer_name text, p_sale_id text, p_payments jsonb, p_credit_customer_id text, p_collect_later boolean, p_initial_pickups jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_result jsonb;
  v_sale_id text;
  pickup jsonb;
  v_item_id text;
  v_qty bigint;
  v_line_qty bigint;
BEGIN
  v_result := public.pos_create_sale(
    p_customer, p_cashier, p_device, p_shift_id, p_receipt, p_items,
    p_payment, p_discount, p_amount_paid, p_customer_name, p_sale_id,
    p_payments, p_credit_customer_id);
  v_sale_id := v_result->>'id';
  IF NOT p_collect_later OR COALESCE((v_result->>'duplicate')::boolean, false) THEN
    RETURN v_result;
  END IF;

  UPDATE public.sales
  SET collect_later = true
  WHERE customer_id = p_customer AND id = v_sale_id;

  IF p_initial_pickups IS NULL OR jsonb_typeof(p_initial_pickups) <> 'array' THEN
    RETURN v_result;
  END IF;
  FOR pickup IN SELECT * FROM jsonb_array_elements(p_initial_pickups) LOOP
    v_item_id := pickup->>'sale_item_id';
    v_qty := COALESCE((pickup->>'quantity_milliunits')::bigint, 0);
    IF v_qty <= 0 OR v_item_id IS NULL OR v_item_id = '' THEN
      RAISE EXCEPTION 'Initial pickup needs a line and positive quantity.';
    END IF;
    -- Both sides are smallest-unit milliunits: the pickup quantity the
    -- caller sent and the line's full billed quantity converted the same
    -- way CollectLaterMath.lineOutMilliunits does.
    SELECT public.pos_billed_to_smallest(
        si.billing_quantity_milliunits, si.unit_factor_milliunits)
      INTO v_line_qty
    FROM public.sale_items si
    WHERE si.customer_id = p_customer AND si.id = v_item_id
      AND si.sale_id = v_sale_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Initial pickup references another sale line.';
    END IF;
    IF v_qty + (
      SELECT COALESCE(SUM(pk.quantity_milliunits), 0)
        FROM public.sale_pickups pk
       WHERE pk.customer_id = p_customer AND pk.sale_item_id = v_item_id
    ) > v_line_qty THEN
      RAISE EXCEPTION 'Take now exceeds the sale line quantity.';
    END IF;
    INSERT INTO public.sale_pickups
      (customer_id, id, sale_id, sale_item_id, kind, quantity_milliunits,
       refund_minor_units, created_by, created_at, note, received_at)
    VALUES (
      p_customer,
      -- The till's own row id travels in the payload so the cloud row and
      -- the pulled copy are the same row: a device that already wrote this
      -- pickup never sees a second one arrive.
      COALESCE(NULLIF(pickup->>'id', ''), gen_random_uuid()::text),
      v_sale_id, v_item_id, 'PICKUP',
      v_qty, 0, p_cashier,
      COALESCE(NULLIF(pickup->>'created_at', '')::timestamptz, now()),
      NULLIF(pickup->>'note', ''), now());
  END LOOP;
  RETURN v_result;
END;
$$;

CREATE FUNCTION public.pos_create_sale_authorized_base(p_customer uuid, p_cashier text, p_device text, p_shift_id text, p_receipt text, p_items jsonb, p_payment text, p_discount bigint, p_amount_paid bigint, p_customer_name text DEFAULT NULL::text, p_sale_id text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_cashier, 'pos');
  RETURN public.pos_create_sale_unchecked(
    p_customer, p_cashier, p_device, p_shift_id, p_receipt, p_items,
    p_payment, p_discount, p_amount_paid, p_customer_name, p_sale_id);
END;
$$;

CREATE FUNCTION public.pos_create_sale_unchecked(p_customer uuid, p_cashier text, p_device text, p_shift_id text, p_receipt text, p_items jsonb, p_payment text, p_discount bigint, p_amount_paid bigint, p_customer_name text DEFAULT NULL::text, p_sale_id text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  item       jsonb;
  computed   bigint;
  line_disc  bigint;
  bq         bigint;
  price      bigint;
  v_factor   bigint;
  v_factors  bigint[];
  subtotal   bigint := 0;
  total_val  bigint;
  chg        bigint;
  sale_id    text;
  n          int := 0;
  res        jsonb;
BEGIN
  -- Defensive: p_items must be a JSON array of at least one object. A
  -- malformed payload previously crashed jsonb_array_elements with a
  -- Postgres internal error instead of a clean 4xx.
  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' THEN
    RAISE EXCEPTION 'Sale items must be a JSON array.';
  END IF;
  IF jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'Sale must have at least one line item.';
  END IF;

  -- LOAN is money owed, not money collected: it settles in full with nothing
  -- tendered at the till, and the revenue aggregates filter it out. The PWA
  -- offers all three methods, so the server accepts all three.
  IF p_payment NOT IN ('CASH', 'BANK', 'LOAN', 'MIXED') THEN
    RAISE EXCEPTION 'Invalid payment method: %', p_payment;
  END IF;
  IF p_discount IS NULL OR p_discount < 0 THEN
    RAISE EXCEPTION 'Discount must be a non-negative integer.';
  END IF;
  IF p_device IS NULL OR p_device = '' THEN
    RAISE EXCEPTION 'Sale requires a device id.';
  END IF;
  IF p_receipt IS NULL OR p_receipt = '' THEN
    RAISE EXCEPTION 'Sale requires a receipt number.';
  END IF;

  -- The browser has no local store, so a sale posted here IS the cloud's sale.
  -- The native `SyncOutbox` and `pos_sync_apply` both refuse the training
  -- account; this is the third door, and it has to be shut or a demo login in a
  -- browser keeps writing practice takings straight into the shop's books.
  IF public.pos_is_demo(p_customer, p_cashier) THEN
    RAISE EXCEPTION 'Training-account data stays on the till that made it.';
  END IF;

  -- Idempotency: a retried sale returns the row that already exists, so a
  -- client timeout followed by a retry can never book the sale twice.
  IF p_sale_id IS NOT NULL AND btrim(p_sale_id) <> '' THEN
    SELECT jsonb_build_object('id', s.id, 'receipt_number', s.receipt_number,
        'subtotal_minor_units', s.subtotal_minor_units,
        'total_minor_units', s.total_minor_units,
        'amount_paid_minor_units', s.amount_paid_minor_units,
        'change_minor_units', s.change_minor_units, 'duplicate', true)
      INTO res
      FROM public.sales s
      WHERE s.customer_id = p_customer AND s.id = p_sale_id;
    IF res IS NOT NULL THEN
      RETURN res;
    END IF;
  END IF;

  -- Share-lock the session row: concurrent sales proceed, a close cannot slip
  -- between this check and the insert.
  PERFORM 1 FROM public.shifts
    WHERE customer_id = p_customer AND id = p_shift_id AND status = 'OPEN'
    FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sale requires an open shift.';
  END IF;

  sale_id := COALESCE(NULLIF(btrim(p_sale_id), ''), gen_random_uuid()::text);

  -- Recompute subtotal from authoritative line math and verify each derived
  -- line total matches what the client sent (catches tampering).
  FOR item IN SELECT * FROM jsonb_array_elements(p_items)
  LOOP
    n := n + 1;
    IF (item->>'id') IS NULL OR (item->>'id') = '' THEN
      RAISE EXCEPTION 'Line %: missing item id.', n;
    END IF;
    price := COALESCE((item->>'unit_price_snapshot_minor_units')::bigint, 0);

    IF item ? 'billing_quantity_milliunits'
       AND jsonb_typeof(item->'billing_quantity_milliunits') = 'number' THEN
      bq := (item->>'billing_quantity_milliunits')::bigint;
      IF price < 0 OR bq < 0 THEN
        RAISE EXCEPTION 'Line %: negative price or quantity.', n;
      END IF;
      IF price > 0 AND bq > 9223372036854775807 / price THEN
        RAISE EXCEPTION 'Line %: numeric overflow.', n;
      END IF;
      -- The billed-unit conversion must be one of the product's configured
      -- chain factors — never a client-invented number. pos_product_unit_
      -- factors returns NULL while the product has not landed, so sync
      -- ordering is never blocked by this check.
      v_factor := CASE
        WHEN jsonb_typeof(item->'unit_factor_milliunits') = 'number'
          THEN (item->>'unit_factor_milliunits')::bigint ELSE 1000 END;
      v_factors := public.pos_product_unit_factors(
        p_customer, item->>'product_id');
      IF v_factors IS NOT NULL
         AND NOT (v_factor = ANY(v_factors)) THEN
        RAISE EXCEPTION
          'Line %: unit factor does not match the product''s pack configuration.',
          n;
      END IF;
      computed := (price * bq + 500) / 1000;  -- round half up, integer
      -- A line discount is subtracted BEFORE the comparison, exactly as the
      -- native repository does: line_total = base - discount. Storing a
      -- discount while comparing against the undiscounted base let the cloud
      -- persist a discount that was never applied to the total (audit 2 #9).
      line_disc := COALESCE((item->>'line_discount_minor_units')::bigint, 0);
      IF line_disc < 0 OR line_disc > computed THEN
        RAISE EXCEPTION 'Line %: discount must be between 0 and the line total.', n;
      END IF;
      computed := computed - line_disc;
      IF COALESCE((item->>'line_total_minor_units')::bigint, -1) <> computed THEN
        RAISE EXCEPTION 'Line %: total mismatch (server %, client %).',
          n, computed, COALESCE((item->>'line_total_minor_units')::bigint, -1);
      END IF;
    ELSE
      -- Manual line entry: no numeric quantity, so the entered amount stands.
      computed := COALESCE((item->>'line_total_minor_units')::bigint, -1);
      IF computed < 0 THEN
        RAISE EXCEPTION 'Line %: negative manual total.', n;
      END IF;
    END IF;

    subtotal := subtotal + computed;
    IF subtotal > 9007199254740991 THEN
      RAISE EXCEPTION 'Sale subtotal exceeds safe integer range.';
    END IF;
  END LOOP;

  IF n = 0 THEN
    RAISE EXCEPTION 'Sale must have at least one line item.';
  END IF;
  IF p_discount > subtotal THEN
    RAISE EXCEPTION 'Discount exceeds subtotal.';
  END IF;

  total_val := subtotal - p_discount;

  IF p_payment = 'CASH' THEN
    IF p_amount_paid IS NULL OR p_amount_paid < total_val THEN
      RAISE EXCEPTION 'Insufficient amount paid for cash sale.';
    END IF;
    chg := p_amount_paid - total_val;
  ELSIF p_payment = 'MIXED' THEN
    -- Mixed tender: p_amount_paid is the cash+bank actually collected; the
    -- loan remainder is validated against sale_payments by the wrapper.
    IF p_amount_paid IS NULL OR p_amount_paid < 0
       OR p_amount_paid > total_val THEN
      RAISE EXCEPTION 'Invalid collected amount for mixed sale.';
    END IF;
    chg := 0;
  ELSE
    p_amount_paid := total_val;
    chg := 0;
  END IF;

  BEGIN
    INSERT INTO public.sales (id, customer_id, receipt_number, cashier_id, device_id,
      shift_id, customer_name, payment_method, subtotal_minor_units,
      discount_minor_units, total_minor_units, amount_paid_minor_units,
      change_minor_units, status, created_at)
    VALUES (sale_id, p_customer, p_receipt, p_cashier, p_device,
      p_shift_id, p_customer_name, p_payment, subtotal,
      p_discount, total_val, p_amount_paid, chg, 'COMPLETED', now());
  EXCEPTION WHEN unique_violation THEN
    -- ONLY the same sale id may be answered as an idempotent replay. A receipt
    -- number that already belongs to a DIFFERENT sale is a real conflict: the
    -- old handler returned that other sale with duplicate:true, so a cashier
    -- was told a sale was saved while its own row and lines were never
    -- inserted (audit 2 #7).
    SELECT jsonb_build_object('id', s.id, 'receipt_number', s.receipt_number,
        'subtotal_minor_units', s.subtotal_minor_units,
        'total_minor_units', s.total_minor_units,
        'amount_paid_minor_units', s.amount_paid_minor_units,
        'change_minor_units', s.change_minor_units, 'duplicate', true)
      INTO res
      FROM public.sales s
      WHERE s.customer_id = p_customer AND s.id = sale_id;
    IF res IS NOT NULL THEN
      RETURN res;
    END IF;
    RAISE EXCEPTION 'Receipt % is already used by another sale.', p_receipt
      USING ERRCODE = 'unique_violation';
  END;

  FOR item IN SELECT * FROM jsonb_array_elements(p_items)
  LOOP
    INSERT INTO public.sale_items (id, customer_id, sale_id, product_id,
      product_name_snapshot, unit_price_snapshot_minor_units, quantity_text,
      billing_quantity_milliunits, unit_factor_milliunits,
      line_discount_minor_units, line_total_minor_units, unit_cost_mm, notes)
    VALUES (
      (item->>'id'),
      p_customer,
      sale_id,
      (item->>'product_id'),
      (item->>'product_name_snapshot'),
      COALESCE((item->>'unit_price_snapshot_minor_units')::bigint, 0),
      (item->>'quantity_text'),
      CASE WHEN jsonb_typeof(item->'billing_quantity_milliunits') = 'number'
           THEN (item->>'billing_quantity_milliunits')::bigint ELSE NULL END,
      CASE WHEN jsonb_typeof(item->'unit_factor_milliunits') = 'number'
           THEN (item->>'unit_factor_milliunits')::bigint ELSE 1000 END,
      COALESCE((item->>'line_discount_minor_units')::bigint, 0),
      (item->>'line_total_minor_units')::bigint,
      -- Device snapshot wins for synced sales; web sales and missing or
      -- invalid snapshots fall back to the product's current average.
      COALESCE(
        CASE WHEN jsonb_typeof(item->'unit_cost_mm') = 'number'
                  AND (item->>'unit_cost_mm')::numeric >= 0
             THEN (item->>'unit_cost_mm')::bigint END,
        (SELECT pp.avg_cost_mm FROM public.pos_products pp
         WHERE pp.customer_id = p_customer
           AND pp.id = item->>'product_id')),
      (item->>'notes')
    );
  END LOOP;

  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid(), p_customer, p_cashier, 'SALE_COMPLETED',
    'Total: ' || total_val || ' minor units, Lines: ' || n, now());

  RETURN jsonb_build_object('id', sale_id, 'receipt_number', p_receipt,
    'subtotal_minor_units', subtotal, 'total_minor_units', total_val,
    'amount_paid_minor_units', p_amount_paid, 'change_minor_units', chg);
END;
$$;

CREATE FUNCTION public.pos_credit_customer_balances(p_customer uuid) RETURNS TABLE(pos_customer_id text, debt_minor_units bigint, repaid_minor_units bigint, outstanding_minor_units bigint)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  WITH debt AS (
    SELECT s.credit_customer_id AS pos_customer_id,
           SUM(COALESCE(
             (SELECT SUM(sp.amount_minor_units)
              FROM public.sale_payments sp
              WHERE sp.customer_id = s.customer_id
                AND sp.sale_id = s.id
                AND sp.method = 'LOAN'),
             CASE WHEN s.payment_method = 'LOAN'
                  THEN s.total_minor_units ELSE 0 END)
           ) AS debt
    FROM public.sales s
    WHERE s.customer_id = p_customer
      AND s.credit_customer_id IS NOT NULL
      AND s.status = 'COMPLETED'
    GROUP BY s.credit_customer_id
  ),
  credited AS (
    SELECT s.credit_customer_id AS pos_customer_id,
           SUM(pk.refund_minor_units)::bigint AS credited
    FROM public.sale_pickups pk
    JOIN public.sales s
      ON s.customer_id = pk.customer_id AND s.id = pk.sale_id
    WHERE pk.customer_id = p_customer
      AND pk.kind = 'CANCEL' AND pk.refund_method = 'LOAN'
      AND s.status = 'COMPLETED'
    GROUP BY s.credit_customer_id
  ),
  repaid AS (
    SELECT r.pos_customer_id,
           SUM(CASE WHEN public.pos_is_demo(p_customer, r.created_by) THEN 0
                    ELSE r.cash_minor_units + r.bank_minor_units END) AS repaid
    FROM public.credit_repayments r
    WHERE r.customer_id = p_customer
    GROUP BY r.pos_customer_id
  ),
  keys AS (
    SELECT pos_customer_id FROM debt
    UNION SELECT pos_customer_id FROM credited
    UNION SELECT pos_customer_id FROM repaid
  )
  SELECT k.pos_customer_id AS pos_customer_id,
         COALESCE(d.debt, 0) - COALESCE(c.credited, 0) AS debt_minor_units,
         COALESCE(r.repaid, 0) AS repaid_minor_units,
         COALESCE(d.debt, 0) - COALESCE(c.credited, 0)
           - COALESCE(r.repaid, 0) AS outstanding_minor_units
  FROM keys k
  LEFT JOIN debt d ON d.pos_customer_id = k.pos_customer_id
  LEFT JOIN credited c ON c.pos_customer_id = k.pos_customer_id
  LEFT JOIN repaid r ON r.pos_customer_id = k.pos_customer_id;
$$;

CREATE FUNCTION public.pos_delete_store(p_customer uuid, p_store_id text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_deleted timestamptz;
BEGIN
  -- Lock the store row first: pos_create_inventory_product and the
  -- store_inventory sync branch take the same lock, so a stock write and a
  -- store delete serialize instead of racing past each other.
  SELECT deleted_at INTO v_deleted
  FROM public.stores
  WHERE customer_id = p_customer AND id = p_store_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Store not found.';
  END IF;
  IF v_deleted IS NOT NULL THEN
    RETURN jsonb_build_object('ok', true, 'already_deleted', true);
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.store_inventory
    WHERE customer_id = p_customer AND store_id = p_store_id
      AND deleted_at IS NULL AND on_hand_milliunits <> 0
  ) THEN
    RAISE EXCEPTION 'This store still has stock. Remove all inventory before deleting it.';
  END IF;
  UPDATE public.store_inventory SET deleted_at = now(), updated_at = now()
  WHERE customer_id = p_customer AND store_id = p_store_id AND deleted_at IS NULL;

  UPDATE public.stores
  SET deleted_at = now(), updated_at = now()
  WHERE customer_id = p_customer AND id = p_store_id;

  RETURN jsonb_build_object('ok', true);
END;
$$;

CREATE FUNCTION public.pos_reopen_used_stores(p_customer uuid, p_payload jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  st record;
BEGIN
  -- Somebody without internet still used a store that was deleted meanwhile.
  -- Its goods are real, so the store comes back with them.
  FOR st IN
    SELECT s.id, s.name FROM public.stores s
    WHERE s.customer_id = p_customer AND s.deleted_at IS NOT NULL
      AND pg_catalog.strpos(p_payload::text, pg_catalog.to_jsonb(s.id)::text) > 0
    FOR UPDATE
  LOOP
    UPDATE public.stores s
    SET deleted_at = NULL, updated_at = now(),
        name = CASE WHEN EXISTS (
          SELECT 1 FROM public.stores x
          WHERE x.customer_id = p_customer AND x.deleted_at IS NULL
            AND lower(btrim(x.name)) = lower(btrim(st.name)))
          THEN btrim(st.name) || ' ' || left(st.id, 4) ELSE s.name END
    WHERE s.customer_id = p_customer AND s.id = st.id;
    UPDATE public.store_inventory
    SET deleted_at = NULL, updated_at = now()
    WHERE customer_id = p_customer AND store_id = st.id AND deleted_at IS NOT NULL;
  END LOOP;
END;
$$;

CREATE FUNCTION public.pos_edited_the_sale_of_list(p_customer uuid, p_user text, p_list text, p_sale text) RETURNS boolean
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.sale_revisions r
    WHERE r.customer_id = p_customer AND r.edited_by = p_user
      AND r.sale_id = COALESCE(
        (SELECT COALESCE(l.sale_id, '') FROM public.picklists l
         WHERE l.customer_id = p_customer AND l.id = p_list), p_sale)
      AND (p_sale IS NULL OR r.sale_id = p_sale));
$$;

CREATE FUNCTION public.pos_ensure_shift(p_customer uuid, p_user text, p_device text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE shift_found text;
BEGIN
  -- Serialize open-or-create per tenant so two concurrent ensure_shift calls
  -- cannot both find "no OPEN shift" and both insert. The shop runs ONE shared
  -- drawer, so the lookup ignores the device: whatever shift is open is the
  -- session every till posts to (shifts_one_open_per_tenant enforces it).
  PERFORM pg_advisory_xact_lock(hashtext(p_customer::text));

  SELECT id INTO shift_found FROM public.shifts
  WHERE customer_id = p_customer AND status = 'OPEN'
  LIMIT 1;
  IF shift_found IS NOT NULL THEN
    RETURN shift_found;
  END IF;

  -- Reading the shop's open drawer is harmless, so only the CREATE below is
  -- refused for a training account: an unguarded create would leave the tenant
  -- with a shift that exists purely because somebody practised in a browser.
  IF public.pos_is_demo(p_customer, p_user) THEN
    RAISE EXCEPTION 'Training-account data stays on the till that made it.';
  END IF;

  shift_found := gen_random_uuid()::text;
  INSERT INTO public.shifts (id, customer_id, cashier_id, opening_cash_minor_units,
    status, opened_at, device_id)
  VALUES (shift_found, p_customer, p_user, 0, 'OPEN', now(), p_device);
  RETURN shift_found;
EXCEPTION WHEN unique_violation THEN
  SELECT id INTO shift_found FROM public.shifts
  WHERE customer_id = p_customer AND status = 'OPEN'
  LIMIT 1;
  RETURN shift_found;
END;
$$;

CREATE FUNCTION public.pos_expected_cash(p_customer uuid, p_shift_id text) RETURNS bigint
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT (COALESCE((SELECT opening_cash_minor_units FROM public.shifts
      WHERE customer_id = p_customer AND id = p_shift_id), 0)
    + COALESCE((SELECT SUM(m.cash) FROM public.pos_drawer_moves m
      WHERE m.customer_id = p_customer AND m.shift_id = p_shift_id), 0))::bigint;
$$;

CREATE FUNCTION public.pos_faktur_merge(p_customer uuid, p_payload jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_new jsonb := p_payload->'bulk_order';
  v_base jsonb := p_payload->'base_order';
  v_cur jsonb;
  v_line jsonb;
  v_was jsonb;
  v_is jsonb;
  v_lines jsonb := '[]'::jsonb;
  v_ids text[] := '{}';
  v_taken bigint;
  k text;
BEGIN
  IF NOT p_payload ? 'base_order' THEN RETURN p_payload; END IF;
  SELECT to_jsonb(o) - 'customer_id' || jsonb_build_object('customer_id', o.pos_customer_id)
    INTO v_cur FROM public.bulk_orders o
  WHERE o.customer_id = p_customer AND o.id = v_new->>'id' FOR UPDATE;
  IF NOT FOUND THEN RETURN p_payload; END IF;
  -- The first version, sent again: the cloud has it and knows more.
  IF jsonb_typeof(v_base) <> 'object'
     OR v_cur->'change_ids' ? (p_payload->>'change_id') THEN RETURN NULL; END IF;

  FOREACH k IN ARRAY ARRAY['customer_id', 'store_id', 'note', 'status',
    'front_balance_minor_units', 'discount_on', 'checked_at', 'checked_by',
    'released_at', 'released_by', 'paid_step_at', 'paid_step_by',
    'cancelled_at', 'cancelled_by', 'archived_at', 'archived_by',
    'rest_moved_at', 'rest_moved_by'] LOOP
    IF v_new->k IS NOT DISTINCT FROM v_base->k THEN
      v_new := v_new || jsonb_build_object(k, v_cur->k);
    END IF;
  END LOOP;

  FOR v_line IN SELECT value FROM jsonb_array_elements(p_payload->'lines') LOOP
    v_ids := v_ids || (v_line->>'id');
    SELECT to_jsonb(l) INTO v_is FROM public.bulk_order_lines l
    WHERE l.customer_id = p_customer AND l.id = v_line->>'id';
    IF FOUND THEN
      SELECT value INTO v_was FROM jsonb_array_elements(p_payload->'base_lines')
      WHERE value->>'id' = v_line->>'id';
      v_was := COALESCE(v_was, v_line);
      FOREACH k IN ARRAY ARRAY['line_no', 'product_id', 'product_name_snapshot',
        'unit_label', 'unit_factor_milliunits', 'list_price_minor_units',
        'unit_price_minor_units', 'workers_price_minor_units', 'deleted_at'] LOOP
        IF v_line->k IS NOT DISTINCT FROM v_was->k THEN
          v_line := v_line || jsonb_build_object(k, v_is->k);
        END IF;
      END LOOP;
      v_line := v_line || jsonb_build_object(
        'cancelled_milliunits', GREATEST((v_is->>'cancelled_milliunits')::bigint
          + (v_line->>'cancelled_milliunits')::bigint - (v_was->>'cancelled_milliunits')::bigint, 0),
        'quantity_milliunits', (v_is->>'quantity_milliunits')::bigint
          + (v_line->>'quantity_milliunits')::bigint - (v_was->>'quantity_milliunits')::bigint);
      v_line := v_line || jsonb_build_object('quantity_milliunits', GREATEST(
        (v_line->>'quantity_milliunits')::bigint, (v_line->>'cancelled_milliunits')::bigint, 1));
      -- Goods another device gave meanwhile are gone: they stay on the faktur.
      v_taken := public.pos_bulk_order_line_taken(p_customer, v_line->>'id');
      IF v_taken > 0 THEN
        v_line := v_line || jsonb_build_object('deleted_at', NULL,
          'cancelled_milliunits', LEAST((v_line->>'cancelled_milliunits')::bigint,
            GREATEST((v_is->>'cancelled_milliunits')::bigint,
              (v_line->>'quantity_milliunits')::bigint - v_taken)));
        v_line := v_line || jsonb_build_object('quantity_milliunits', GREATEST(
          (v_line->>'quantity_milliunits')::bigint,
          (v_line->>'cancelled_milliunits')::bigint + v_taken));
        IF v_new->>'status' = 'CANCELLED' AND v_cur->>'status' = 'OPEN' THEN
          v_new := v_new || jsonb_build_object('status', 'OPEN',
            'cancelled_at', NULL, 'cancelled_by', NULL);
        END IF;
      END IF;
    END IF;
    v_lines := v_lines || jsonb_build_array(v_line);
  END LOOP;
  -- Goods another device added.
  SELECT v_lines || COALESCE(jsonb_agg(to_jsonb(l)), '[]'::jsonb) INTO v_lines
  FROM public.bulk_order_lines l
  WHERE l.customer_id = p_customer AND l.order_id = v_new->>'id' AND NOT l.id = ANY(v_ids);

  RETURN p_payload || jsonb_build_object('lines', v_lines, 'bulk_order', v_new
    || jsonb_build_object('updated_at', GREATEST(now(), (v_new->>'updated_at')::timestamptz)));
END;
$$;

CREATE FUNCTION public.pos_faktur_pay(p_customer uuid, p_actor text, p_order_id text, p_cash bigint, p_bank bigint, p_full boolean, p_group_id text, p_bank_name text DEFAULT NULL::text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE t jsonb; due bigint; amount bigint := COALESCE(p_cash,0)+COALESCE(p_bank,0);
 g text := COALESCE(NULLIF(p_group_id,''),gen_random_uuid()::text); a bigint; w bigint; leg record;
BEGIN
  IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN RAISE EXCEPTION 'Only an active owner can do this.'; END IF;
  PERFORM 1 FROM public.bulk_orders WHERE customer_id=p_customer AND id=p_order_id
    AND status='OPEN' AND rest_moved_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'This faktur cannot be paid.'; END IF;
  t := public.pos_bulk_order_totals(p_customer,p_order_id);
  due := (t->>'balance')::bigint;
  IF COALESCE(p_cash,0)<0 OR COALESCE(p_bank,0)<0 OR amount<=0 OR amount>due OR (p_full AND amount<>due)
  THEN RAISE EXCEPTION 'Enter an amount within this faktur’s balance.'; END IF;
  FOR leg IN SELECT * FROM (VALUES ('CASH',COALESCE(p_cash,0)), ('BANK',COALESCE(p_bank,0))) AS x(method,amount) LOOP
    a := leg.amount;
    IF a>0 THEN
      t := public.pos_bulk_order_totals(p_customer,p_order_id);
      w := LEAST(GREATEST(a-GREATEST((t->>'items_total')::bigint-(t->>'items_paid')::bigint,0),0),
                 GREATEST((t->>'workers_total')::bigint-(t->>'workers_paid')::bigint,0));
      PERFORM public.pos_bulk_order_pay_core(p_customer,p_actor,jsonb_build_object('bulk_order_payment',
        jsonb_build_object('id',gen_random_uuid()::text,'order_id',p_order_id,'kind','PAYMENT',
          'method',leg.method,'bank_name',p_bank_name,
          'amount_minor_units',a,'items_part_minor_units',a-w,'workers_part_minor_units',w,
          'group_id',g,'created_at',now())));
    END IF;
  END LOOP;
  RETURN g;
END; $$;

CREATE FUNCTION public.pos_faktur_undo_pay(p_customer uuid, p_actor text, p_payment_id text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE v_order text;
BEGIN
  IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN RAISE EXCEPTION 'Only an active owner can do this.'; END IF;
  SELECT order_id INTO v_order FROM public.bulk_order_payments
   WHERE customer_id=p_customer AND id=p_payment_id AND kind='PAYMENT';
  IF NOT FOUND THEN RAISE EXCEPTION 'This payment was not found.'; END IF;
  PERFORM public.pos_bulk_order_pay_core(p_customer,p_actor,jsonb_build_object('bulk_order_payment',
    jsonb_build_object('id','undo:'||p_payment_id,'order_id',v_order,'kind','UNDO','created_at',now())));
END; $$;

CREATE FUNCTION public.pos_faktur_payment_log(p_customer uuid, p_actor text, p_order_id text, p_group text, p_at timestamp with time zone) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  SELECT 'fpay:' || p_order_id || ':' || p_group, p_customer, p_actor, 'FAKTUR_PAYMENT',
    'Paid ' || public.pos_format_br(SUM(bp.amount_minor_units)::bigint)
      || ' on faktur ' || public.pos_faktur_sentence(p_customer, p_order_id) || '.',
    p_at
  FROM public.bulk_order_payments bp
  WHERE bp.customer_id = p_customer AND bp.order_id = p_order_id
    AND bp.kind = 'PAYMENT' AND COALESCE(bp.group_id, bp.id) = p_group
  HAVING COUNT(*) > 0
  ON CONFLICT (customer_id, id) DO UPDATE SET details = EXCLUDED.details;
$$;

CREATE FUNCTION public.pos_faktur_sentence(p_customer uuid, p_order_id text) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT CASE WHEN o.order_no IS NULL THEN 'F-' || upper(left(o.id, 6))
              ELSE 'F-' || lpad(o.order_no::text, GREATEST(5, length(o.order_no::text)), '0') END
    || COALESCE(' for ' || NULLIF(c.name, ''), '')
  FROM public.bulk_orders o
  LEFT JOIN public.pos_customers c
    ON c.customer_id = o.customer_id AND c.id = o.pos_customer_id
  WHERE o.customer_id = p_customer AND o.id = p_order_id;
$$;

CREATE FUNCTION public.pos_faktur_settle(p_customer uuid, p_actor text, p_order_id text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_out jsonb;
BEGIN
  SELECT COALESCE(jsonb_object_agg(r.product_id, r.qty), '{}'::jsonb) INTO v_out
  FROM (
    SELECT m.product_id, SUM(CASE m.kind WHEN 'ADJUSTMENT_OUT' THEN m.quantity_milliunits
        ELSE -m.quantity_milliunits END)::bigint AS qty
    FROM public.stock_operations o
    JOIN public.stock_movements m ON m.customer_id = o.customer_id AND m.operation_id = o.id
    WHERE o.customer_id = p_customer AND o.source_kind = 'BULK_ORDER_RESERVE'
      AND o.source_id = p_order_id AND m.status <> 'REJECTED'
    GROUP BY m.product_id
  ) r;
  -- Sold on two devices at once, there can be less than the faktur says. It
  -- takes what there is; the rest follows when goods come in.
  SELECT v_out || COALESCE(jsonb_object_agg(l.key, l.value::bigint - si.on_hand_milliunits), '{}'::jsonb)
    INTO v_out
  FROM jsonb_each_text(public.pos_bulk_order_reserved(p_customer, p_order_id)) l
  JOIN public.bulk_orders bo ON bo.customer_id = p_customer AND bo.id = p_order_id
  JOIN public.store_inventory si ON si.customer_id = p_customer AND si.store_id = bo.store_id
    AND si.product_id = l.key AND si.deleted_at IS NULL
  WHERE l.value::bigint - COALESCE((v_out->>l.key)::bigint, 0) > si.on_hand_milliunits;
  PERFORM public.pos_bulk_order_reserve_web(p_customer, p_actor, p_order_id, v_out);
EXCEPTION WHEN raise_exception THEN
  -- The store is gone, or the like. The next change of this faktur tries again.
  NULL;
END;
$$;

CREATE FUNCTION public.pos_faktur_state_log(p_customer uuid, p_actor text, p_order_id text, p_from_sync boolean, p_old_archived timestamp with time zone, p_old_moved timestamp with time zone) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  o public.bulk_orders%ROWTYPE;
  t jsonb;
  v_rest text;
BEGIN
  SELECT * INTO o FROM public.bulk_orders WHERE customer_id = p_customer AND id = p_order_id;
  IF o.archived_at IS NOT NULL AND p_old_archived IS NULL THEN
    INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
    VALUES (gen_random_uuid()::text, p_customer, p_actor, 'FAKTUR_ARCHIVED',
      'Saved faktur ' || public.pos_faktur_sentence(p_customer, p_order_id)
        || ' to history.', o.archived_at);
  END IF;
  IF (o.rest_moved_at IS NULL) <> (p_old_moved IS NULL) THEN
    IF NOT p_from_sync THEN
      t := public.pos_bulk_order_totals(p_customer, p_order_id);
      v_rest := ': ' || public.pos_format_br(GREATEST(
        (t->>'grand_total')::bigint - (t->>'paid')::bigint, 0));
    END IF;
    INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
    VALUES (gen_random_uuid()::text, p_customer, p_actor,
      CASE WHEN o.rest_moved_at IS NULL THEN 'FAKTUR_REST_UNDONE' ELSE 'FAKTUR_REST_MOVED' END,
      CASE WHEN o.rest_moved_at IS NULL THEN 'Restored' ELSE 'Moved' END
        || ' rest on faktur ' || public.pos_faktur_sentence(p_customer, p_order_id)
        || COALESCE(v_rest, '') || '.', COALESCE(o.rest_moved_at, now()));
  END IF;
END; $$;

CREATE FUNCTION public.pos_faktur_sync(p_customer uuid, p_actor text, p_payload jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_merged jsonb := public.pos_faktur_merge(p_customer, p_payload);
BEGIN
  IF v_merged IS NULL THEN RETURN; END IF;
  PERFORM public.pos_bulk_order_save_core(p_customer, p_actor, v_merged, true);
  IF p_payload->>'change_id' IS NOT NULL THEN
    UPDATE public.bulk_orders
    SET change_ids = (ARRAY[p_payload->>'change_id'] || change_ids)[1:50]
    WHERE customer_id = p_customer AND id = p_payload->'bulk_order'->>'id';
  END IF;
END;
$$;

CREATE FUNCTION public.pos_format_br(p_minor bigint) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  SELECT CASE WHEN p_minor < 0 THEN '-' ELSE '' END
    || btrim(to_char(abs(p_minor) / 100, 'FM999,999,999,999,999,990'))
    || CASE WHEN abs(p_minor) % 100 = 0 THEN ''
            ELSE '.' || lpad((abs(p_minor) % 100)::text, 2, '0') END
    || ' Br';
$$;

CREATE FUNCTION public.pos_get_bulk_order(p_customer uuid, p_order_id text) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT jsonb_build_object(
    'order', public.pos_bulk_order_json(p_customer, p_order_id));
$$;

CREATE FUNCTION public.pos_get_shop_profile(p_customer uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_row jsonb;
BEGIN
  IF p_customer IS NULL THEN
    RAISE EXCEPTION 'Tenant is required.';
  END IF;
  SELECT to_jsonb(sp) INTO v_row
  FROM public.shop_profile sp
  WHERE sp.customer_id = p_customer AND sp.id = 'shop';
  RETURN jsonb_build_object('shop_profile', v_row);
END;
$$;

CREATE FUNCTION public.pos_guard_store_inventory_movement() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.movement_sync_seq <> 0 THEN
      RAISE EXCEPTION 'STOCK_MOVEMENT_REQUIRED: new stock rows start at sequence zero.';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.movement_sync_seq < OLD.movement_sync_seq THEN
    RAISE EXCEPTION 'STOCK_MOVEMENT_REQUIRED: movement sequence cannot move backwards.';
  END IF;

  IF OLD.movement_sync_seq > 0 AND (
       NEW.store_id IS DISTINCT FROM OLD.store_id
       OR NEW.product_id IS DISTINCT FROM OLD.product_id) THEN
    RAISE EXCEPTION 'STOCK_MOVEMENT_REQUIRED: movement-backed stock cannot change product or store.';
  END IF;
  -- Goods can not vanish with their row; an emptied one closes with its store.
  IF OLD.movement_sync_seq > 0 AND OLD.on_hand_milliunits <> 0
     AND OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION 'STOCK_MOVEMENT_REQUIRED: movement-backed stock cannot be tombstoned.';
  END IF;

  IF current_setting('pos.stock_movement', true) = 'on' THEN
    IF NEW.on_hand_milliunits IS DISTINCT FROM OLD.on_hand_milliunits
       AND NEW.movement_sync_seq <= OLD.movement_sync_seq THEN
      RAISE EXCEPTION 'STOCK_MOVEMENT_REQUIRED: balance change needs a newer movement sequence.';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.movement_sync_seq IS DISTINCT FROM OLD.movement_sync_seq THEN
    IF current_setting('pos.inventory_sync', true) = 'on' THEN
      NEW.movement_sync_seq := OLD.movement_sync_seq;
    ELSE
      RAISE EXCEPTION 'STOCK_MOVEMENT_REQUIRED: only a stock movement may advance the sequence.';
    END IF;
  END IF;

  IF NEW.on_hand_milliunits IS DISTINCT FROM OLD.on_hand_milliunits THEN
    IF OLD.movement_sync_seq > 0 THEN
      IF current_setting('pos.inventory_sync', true) = 'on' THEN
        NEW.on_hand_milliunits := OLD.on_hand_milliunits;
      ELSE
        RAISE EXCEPTION 'STOCK_MOVEMENT_REQUIRED: absolute balance changes are disabled after movements begin.';
      END IF;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE FUNCTION public.pos_inventory_status_for_sale(p_customer uuid, p_sale_id text) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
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

CREATE FUNCTION public.pos_is_demo(p_customer uuid, p_user text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.pos_users u
    WHERE u.customer_id = p_customer AND u.id = p_user AND u.is_demo
  );
$$;

CREATE FUNCTION public.pos_issue_actor_grant(p_customer uuid, p_user text, p_device_fingerprint text, p_ttl_seconds integer DEFAULT 2592000) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_token    text;
  v_hash     text;
  v_expires  timestamp with time zone;
  v_ttl      integer;
  v_tv       integer;
BEGIN
  IF p_customer IS NULL OR p_user IS NULL OR btrim(p_user) = ''
     OR p_device_fingerprint IS NULL OR btrim(p_device_fingerprint) = '' THEN
    RAISE EXCEPTION 'A user and device fingerprint are required.';
  END IF;

  -- The user must be a live account of this tenant. Role/permissions are
  -- re-read on every resolve, so a demotion takes effect immediately; the
  -- token_version snapshot invalidates the grant on any credential/status
  -- change.
  SELECT token_version INTO v_tv
  FROM public.pos_users
  WHERE customer_id = p_customer AND id = p_user
    AND active = true AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'User is not active.';
  END IF;

  -- A grant is bound to a device that is actually registered for one of the
  -- tenant's licences. The Edge Function has already verified the signed
  -- licence; this is defence in depth against a direct service-role mistake.
  IF NOT EXISTS (
    SELECT 1
    FROM public.device_registrations d
    JOIN public.licenses l ON l.activation_code = d.activation_code
    WHERE l.customer_id = p_customer
      AND d.device_fingerprint = p_device_fingerprint
      AND d.revoked_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Device is not registered for this tenant.';
  END IF;

  v_ttl := greatest(300, least(coalesce(p_ttl_seconds, 2592000), 7776000));
  v_expires := now() + make_interval(secs => v_ttl);
  v_token := encode(extensions.gen_random_bytes(32), 'hex');
  v_hash := public.pos_actor_grant_hash(v_token);

  -- One live grant per (user, device): issuing a new one retires the old.
  UPDATE public.actor_grants
  SET revoked_at = now()
  WHERE customer_id = p_customer
    AND user_id = p_user
    AND device_fingerprint = p_device_fingerprint
    AND revoked_at IS NULL;

  INSERT INTO public.actor_grants
    (grant_hash, customer_id, user_id, device_fingerprint, token_version,
     expires_at)
  VALUES (v_hash, p_customer, p_user, p_device_fingerprint, v_tv, v_expires);

  RETURN jsonb_build_object(
    'grant', v_token,
    'expires_at', v_expires);
END;
$$;

CREATE FUNCTION public.pos_last_purchase_cost_mm(p_customer uuid, p_product_id text) RETURNS bigint
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_pack    text;
  v_biggest bigint;
  v_bought  bigint;
  v_cost    bigint;
  v_factor  bigint;
BEGIN
  SELECT pp.pack_units_json, pp.bought_price_minor_units
    INTO v_pack, v_bought
    FROM public.pos_products pp
   WHERE pp.customer_id = p_customer AND pp.id = p_product_id;
  v_biggest := public.pos_pack_total_factor(v_pack);

  SELECT u.cost, u.factor INTO v_cost, v_factor
  FROM (
    SELECT l.unit_cost_minor_units AS cost,
           COALESCE(l.unit_factor_milliunits, v_biggest) AS factor,
           p.purchased_at AS occurred,
           p.created_at AS created,
           1 AS direct_rank,
           l.line_no AS seq
    FROM public.direct_purchase_lines l
    JOIN public.direct_purchases p
      ON p.customer_id = l.customer_id AND p.id = l.purchase_id
    WHERE l.customer_id = p_customer AND l.product_id = p_product_id
      AND p.status <> 'VOIDED'
    UNION ALL
    SELECT l.unit_cost_minor_units,
           v_biggest,
           r.received_at,
           r.created_at,
           0,
           pol.line_no
    FROM public.purchase_receipt_lines l
    JOIN public.purchase_receipts r
      ON r.customer_id = l.customer_id AND r.id = l.receipt_id
    LEFT JOIN public.purchase_order_lines pol
      ON pol.customer_id = l.customer_id AND pol.id = l.order_line_id
    WHERE l.customer_id = p_customer AND l.product_id = p_product_id
  ) u
  ORDER BY u.occurred DESC, u.created DESC,
           u.direct_rank DESC, u.seq DESC NULLS LAST
  LIMIT 1;

  IF v_cost IS NULL THEN
    -- No purchase history — fall back to the bought price per biggest
    -- unit, the same fallback the native purchase form applies. Needed
    -- because pos-api strips bought_price_minor_units from reads for
    -- callers without cost_profit, so the web form cannot fall back
    -- client-side.
    IF v_bought IS NOT NULL AND v_bought > 0
       AND v_biggest IS NOT NULL AND v_biggest > 0 THEN
      RETURN round(v_bought::numeric * 1000000 / v_biggest)::bigint;
    END IF;
    RETURN NULL;
  END IF;
  IF v_factor IS NULL OR v_factor <= 0 THEN
    v_factor := v_biggest;
  END IF;
  IF v_factor IS NULL OR v_factor <= 0 THEN
    RETURN NULL;
  END IF;
  RETURN round(v_cost::numeric * 1000000 / v_factor)::bigint;
END;
$$;

CREATE FUNCTION public.pos_list_bulk_orders(p_customer uuid, p_status text DEFAULT NULL::text, p_search text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_term text := NULLIF(btrim(COALESCE(p_search, '')), '');
  v_num  bigint;
BEGIN
  IF v_term IS NOT NULL THEN
    v_num := NULLIF(regexp_replace(v_term, '\D', '', 'g'), '')::bigint;
  END IF;
  RETURN (
    SELECT jsonb_build_object('orders', COALESCE(jsonb_agg(
      o.body || jsonb_build_object('totals', o.totals)
      ORDER BY o.created_at DESC, o.id DESC), '[]'::jsonb))
    FROM public.pos_bulk_orders_full o
    WHERE o.customer_id = p_customer
      AND (p_status IS NULL OR p_status = '' OR o.status = p_status)
      AND (v_term IS NULL
           OR o.customer_name ILIKE '%' || v_term || '%'
           OR o.customer_phone ILIKE '%' || v_term || '%'
           OR (v_num IS NOT NULL AND o.order_no = v_num)
           OR upper(o.id) LIKE '%' || upper(v_term) || '%'));
END;
$$;

CREATE FUNCTION public.pos_list_inventory_conflicts(p_customer uuid, p_user text, p_status text DEFAULT 'OPEN'::text, p_limit integer DEFAULT 100) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_status text := upper(COALESCE(NULLIF(btrim(p_status), ''), 'OPEN'));
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.pos_users
    WHERE customer_id = p_customer
      AND id = p_user
      AND role = 'OWNER'
      AND active = true
      AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Inventory conflicts require owner authorization.';
  END IF;
  IF v_status NOT IN ('OPEN', 'RESOLVED', 'ALL') THEN
    RAISE EXCEPTION 'Invalid inventory conflict status.';
  END IF;

  RETURN COALESCE((
    SELECT jsonb_agg(row_to_json(v) ORDER BY v.created_at DESC, v.id)
    FROM (
      SELECT
        c.id, c.movement_id, c.sale_id, c.sale_item_id, c.kind,
        c.store_id, c.product_id, c.requested_milliunits,
        c.available_milliunits, c.reason_code, c.details, c.status,
        c.resolution_note, c.resolved_by, c.resolved_at,
        c.counted_on_hand_milliunits, c.created_at,
        s.receipt_number, st.name AS store_name,
        p.name AS product_name, p.unit AS product_unit
      FROM public.inventory_sync_conflicts c
      JOIN public.sales s
        ON s.customer_id = c.customer_id AND s.id = c.sale_id
      JOIN public.stores st
        ON st.customer_id = c.customer_id AND st.id = c.store_id
      JOIN public.pos_products p
        ON p.customer_id = c.customer_id AND p.id = c.product_id
      WHERE c.customer_id = p_customer
        AND (v_status = 'ALL' OR c.status = v_status)
      ORDER BY c.created_at DESC, c.id
      LIMIT LEAST(GREATEST(COALESCE(p_limit, 100), 1), 500)
    ) v
  ), '[]'::jsonb);
END;
$$;

CREATE FUNCTION public.pos_list_inventory_page(p_customer uuid, p_store_id text, p_limit integer, p_cursor text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
DECLARE
  v_cursor jsonb;
  v_cursor_name text;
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
    v_cursor_name := v_cursor->>0;
    v_cursor_id := v_cursor->>1;
  END IF;

  WITH product_page AS MATERIALIZED (
    SELECT p.* FROM public.pos_products p
    WHERE p.customer_id = p_customer
      AND EXISTS (
        SELECT 1 FROM public.store_inventory si
        WHERE si.customer_id = p_customer AND si.product_id = p.id
          AND si.deleted_at IS NULL
          AND (p_store_id IS NULL OR si.store_id = p_store_id)
      )
      AND (v_cursor_name IS NULL
        OR lower(p.name) COLLATE "C" > v_cursor_name COLLATE "C"
        OR (lower(p.name) COLLATE "C" = v_cursor_name COLLATE "C"
          AND p.id COLLATE "C" > v_cursor_id COLLATE "C"))
    ORDER BY lower(p.name) COLLATE "C" ASC, p.id COLLATE "C" ASC
    LIMIT p_limit + 1
  ), visible AS MATERIALIZED (
    SELECT * FROM product_page
    ORDER BY lower(name) COLLATE "C" ASC, id COLLATE "C" ASC
    LIMIT p_limit
  ), item_rows AS (
    SELECT p.id, lower(p.name) AS cursor_name,
      to_jsonb(p) || jsonb_build_object('image_data', image.image_data) AS product,
      COALESCE(stock.stocks, '[]'::jsonb) AS stocks
    FROM visible p
    LEFT JOIN LATERAL (
      SELECT pi.image_data FROM public.product_images pi
      WHERE pi.customer_id = p_customer AND pi.product_id = p.id
        AND pi.deleted_at IS NULL
      ORDER BY pi.sort_order ASC, pi.image_id ASC LIMIT 1
    ) image ON true
    LEFT JOIN LATERAL (
      SELECT jsonb_agg(jsonb_build_object(
        'store_id', si.store_id, 'store_name', s.name,
        'on_hand_milliunits', si.on_hand_milliunits,
        'reorder_milliunits', si.reorder_milliunits
      ) ORDER BY s.name COLLATE "C" ASC, si.store_id COLLATE "C" ASC) AS stocks
      FROM public.store_inventory si JOIN public.stores s
        ON s.customer_id = si.customer_id AND s.id = si.store_id
       AND s.deleted_at IS NULL
      WHERE si.customer_id = p_customer AND si.product_id = p.id
        AND si.deleted_at IS NULL
        AND (p_store_id IS NULL OR si.store_id = p_store_id)
    ) stock ON true
  ), last_visible AS (
    SELECT cursor_name, id FROM item_rows
    ORDER BY cursor_name COLLATE "C" ASC, id COLLATE "C" ASC
    OFFSET GREATEST(p_limit - 1, 0) LIMIT 1
  )
  SELECT jsonb_build_object(
    'items', COALESCE(jsonb_agg(jsonb_build_object(
      'product', product, 'stocks', stocks
    ) ORDER BY cursor_name COLLATE "C" ASC, id COLLATE "C" ASC), '[]'::jsonb),
    'next_cursor', CASE WHEN (SELECT count(*) FROM product_page) > p_limit THEN
      (SELECT encode(convert_to(jsonb_build_array(cursor_name, id)::text, 'UTF8'), 'hex')
       FROM last_visible) ELSE NULL END
  ) INTO v_result FROM item_rows;
  RETURN COALESCE(v_result, jsonb_build_object('items', '[]'::jsonb, 'next_cursor', NULL));
END;
$_$;

CREATE FUNCTION public.pos_list_waiting_pickups(p_customer uuid, p_user text, p_search text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_search text := lower(btrim(COALESCE(p_search, '')));
  v_out    jsonb;
BEGIN
  PERFORM public.pos_require_any_feature(p_customer, p_user, ARRAY['pickups', 'dashboard', 'reports']);

  WITH waiting_sales AS (
    SELECT s.id, s.receipt_number, s.customer_name, s.created_at,
           s.credit_customer_id, s.discount_minor_units,
           s.payment_method, s.total_minor_units
    FROM public.sales s
    WHERE s.customer_id = p_customer
      AND s.collect_later AND s.status = 'COMPLETED'
      AND (v_search = ''
           OR lower(COALESCE(s.customer_name, ''))
                LIKE '%' || v_search || '%'
           OR lower(s.receipt_number) LIKE '%' || v_search || '%')
  ),
  loan AS (
    SELECT ws.id AS sale_id,
           CASE
             WHEN EXISTS (
               SELECT 1 FROM public.sale_payments sp
               WHERE sp.customer_id = p_customer AND sp.sale_id = ws.id)
               THEN COALESCE((
                 SELECT SUM(sp.amount_minor_units)
                 FROM public.sale_payments sp
                 WHERE sp.customer_id = p_customer AND sp.sale_id = ws.id
                   AND sp.method = 'LOAN'), 0)
             WHEN ws.payment_method = 'LOAN' THEN ws.total_minor_units
             ELSE 0
           END AS loan_minor,
           COALESCE((
             SELECT SUM(pk.refund_minor_units)
             FROM public.sale_pickups pk
             WHERE pk.customer_id = p_customer AND pk.sale_id = ws.id
               AND pk.kind = 'CANCEL' AND pk.refund_method = 'LOAN'), 0)
             AS earlier_loan
    FROM waiting_sales ws
  ),
  all_items AS (
    SELECT si.sale_id, si.id AS sale_item_id,
           si.line_total_minor_units AS lt_raw,
           GREATEST(si.line_total_minor_units, 0) AS lt,
           ws.discount_minor_units AS discount
    FROM public.sale_items si
    JOIN waiting_sales ws ON ws.id = si.sale_id
    WHERE si.customer_id = p_customer
  ),
  sale_totals AS (
    SELECT sale_id, SUM(lt) AS sale_total, MAX(discount) AS discount
    FROM all_items GROUP BY sale_id
  ),
  fl AS (
    SELECT a.sale_id, a.sale_item_id, a.lt_raw,
           CASE WHEN st.sale_total > 0
                THEN floor(a.lt::numeric * st.discount / st.sale_total)
                ELSE 0 END AS base,
           CASE WHEN st.sale_total > 0
                THEN (a.lt::numeric * st.discount)
                     - floor(a.lt::numeric * st.discount / st.sale_total)
                       * st.sale_total
                ELSE 0 END AS rem,
           st.discount, st.sale_total
    FROM all_items a
    JOIN sale_totals st ON st.sale_id = a.sale_id
  ),
  rk AS (
    SELECT f.*,
           row_number() OVER (
             PARTITION BY f.sale_id ORDER BY f.rem DESC, f.sale_item_id
           ) AS rn,
           f.discount - COALESCE(SUM(f.base) OVER (
             PARTITION BY f.sale_id
           ), 0) AS leftover
    FROM fl f
  ),
  shares AS (
    SELECT r.sale_id, r.sale_item_id,
           CASE
             WHEN r.discount <= 0 THEN 0
             WHEN r.sale_total <= 0
               THEN CASE WHEN r.rn = 1 THEN r.discount ELSE 0 END
             ELSE r.base + CASE WHEN r.rn <= r.leftover THEN 1 ELSE 0 END
           END AS share
    FROM rk r
  ),
  line_qty AS (
    SELECT si.sale_id, si.id AS sale_item_id,
           si.product_name_snapshot,
           public.pos_billed_to_smallest(
             si.billing_quantity_milliunits,
             si.unit_factor_milliunits) AS ordered,
           si.unit_factor_milliunits,
           si.line_total_minor_units
             - COALESCE(sh.share, 0) AS revenue
    FROM public.sale_items si
    JOIN waiting_sales ws ON ws.id = si.sale_id
    LEFT JOIN shares sh
      ON sh.sale_id = si.sale_id AND sh.sale_item_id = si.id
    WHERE si.customer_id = p_customer
  ),
  used AS (
    SELECT pk.sale_item_id,
           COALESCE(SUM(pk.quantity_milliunits)
                    FILTER (WHERE pk.kind = 'PICKUP'), 0) AS collected,
           COALESCE(SUM(pk.quantity_milliunits)
                    FILTER (WHERE pk.kind = 'CANCEL'), 0) AS cancelled
    FROM public.sale_pickups pk
    JOIN waiting_sales ws ON ws.id = pk.sale_id
    WHERE pk.customer_id = p_customer
    GROUP BY pk.sale_item_id
  ),
  at_wh AS (
    SELECT pi.sale_item_id,
           public.pos_pickup_at_warehouse(p_customer, pi.sale_item_id) AS at_warehouse
    FROM public.picklist_items pi
    JOIN public.picklists p
      ON p.customer_id = pi.customer_id AND p.id = pi.picklist_id
    WHERE pi.customer_id = p_customer
      AND pi.deleted_at IS NULL AND p.deleted_at IS NULL
      AND pi.sale_item_id IS NOT NULL
    GROUP BY pi.sale_item_id
  ),
  waiting AS (
    SELECT l.sale_id, l.sale_item_id, l.product_name_snapshot,
           l.ordered, l.unit_factor_milliunits, l.revenue,
           COALESCE(u.collected, 0) AS collected,
           COALESCE(u.cancelled, 0) AS cancelled,
           GREATEST(l.ordered - COALESCE(u.collected, 0)
                    - COALESCE(u.cancelled, 0), 0) AS waiting,
           COALESCE(a.at_warehouse, 0) AS at_warehouse
    FROM line_qty l
    LEFT JOIN used u ON u.sale_item_id = l.sale_item_id
    LEFT JOIN at_wh a ON a.sale_item_id = l.sale_item_id
  ),
  kept AS (
    SELECT * FROM waiting WHERE waiting > 0
  ),
  order_lines AS (
    SELECT k.sale_id,
           jsonb_agg(jsonb_build_object(
             'sale_item_id', k.sale_item_id,
             'product_name', k.product_name_snapshot,
             'ordered_milliunits', k.ordered,
             'collected_milliunits', k.collected,
             'cancelled_milliunits', k.cancelled,
             'waiting_milliunits', k.waiting,
             'at_warehouse_milliunits', k.at_warehouse,
             'unit_factor_milliunits', k.unit_factor_milliunits,
             'revenue_minor_units', k.revenue
           ) ORDER BY k.sale_item_id) AS lines,
           count(*) AS line_count
    FROM kept k
    GROUP BY k.sale_id
  )
  SELECT jsonb_agg(jsonb_build_object(
    'sale_id', ws.id,
    'receipt_number', ws.receipt_number,
    'customer_name',
      COALESCE(NULLIF(btrim(ws.customer_name), ''), 'Walk-in customer'),
    'customer_id', ws.credit_customer_id,
    'sale_date', ws.created_at,
    'waiting_item_count', ol.line_count,
    'loan_minor_units', COALESCE(ln.loan_minor, 0),
    'loan_available_minor_units',
      GREATEST(COALESCE(ln.loan_minor, 0) - COALESCE(ln.earlier_loan, 0), 0),
    'lines', ol.lines
  ) ORDER BY ws.created_at DESC)
    INTO v_out
  FROM waiting_sales ws
  JOIN order_lines ol ON ol.sale_id = ws.id
  LEFT JOIN loan ln ON ln.sale_id = ws.id;

  RETURN jsonb_build_object('ok', true, 'orders', COALESCE(v_out, '[]'::jsonb));
END;
$$;

CREATE FUNCTION public.pos_next_receipt(p_customer uuid, p_day text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE v bigint;
BEGIN
  INSERT INTO public.pos_counters (customer_id, name, value)
  VALUES (p_customer, 'receipt-' || p_day, 1)
  ON CONFLICT (customer_id, name)
  DO UPDATE SET value = public.pos_counters.value + 1
  RETURNING value INTO v;
  RETURN 'REC-' || p_day || '-' || lpad(v::text, 4, '0');
END;
$$;

CREATE FUNCTION public.pos_open_shift(p_customer uuid, p_user text, p_device text, p_opening bigint) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_user, 'register');
  RETURN public.pos_open_shift_unchecked(
    p_customer, p_user, p_device, p_opening);
END;
$$;

CREATE FUNCTION public.pos_open_shift_unchecked(p_customer uuid, p_user text, p_device text, p_opening bigint) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE shift_new text;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext(p_customer::text));
  IF public.pos_is_demo(p_customer, p_user) THEN
    RAISE EXCEPTION 'Training-account data stays on the till that made it.';
  END IF;
  IF p_opening < 0 THEN
    RAISE EXCEPTION 'Opening cash cannot be negative.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.shifts
    WHERE customer_id = p_customer AND status = 'OPEN'
  ) THEN
    RAISE EXCEPTION 'A shift is already open.';
  END IF;
  shift_new := gen_random_uuid()::text;
  INSERT INTO public.shifts (id, customer_id, cashier_id, opening_cash_minor_units,
    status, opened_at, device_id)
  VALUES (shift_new, p_customer, p_user, p_opening, 'OPEN', now(), p_device);

  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid(), p_customer, p_user, 'SHIFT_OPENED',
    'Shift ' || shift_new || ' opened.', now());
  RETURN shift_new;
EXCEPTION WHEN unique_violation THEN
  RAISE EXCEPTION 'A shift is already open.';
END;
$$;

CREATE FUNCTION public.pos_pack_smallest_unit(p_unit text, p_pack text) RETURNS text
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO ''
    AS $$
DECLARE
  v jsonb;
  v_last text;
BEGIN
  IF p_pack IS NULL OR btrim(p_pack) = '' THEN
    RETURN NULLIF(btrim(p_unit), '');
  END IF;
  BEGIN
    v := p_pack::jsonb;
  EXCEPTION WHEN others THEN
    RETURN NULLIF(btrim(p_unit), '');
  END;
  IF jsonb_typeof(v) = 'array' AND jsonb_array_length(v) > 0 THEN
    v_last := NULLIF(btrim(v->(jsonb_array_length(v) - 1)->>'unit'), '');
  END IF;
  RETURN COALESCE(v_last, NULLIF(btrim(p_unit), ''));
END;
$$;

CREATE FUNCTION public.pos_pack_total_factor(p_pack text) RETURNS bigint
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO ''
    AS $$
DECLARE
  v jsonb;
  v_factors bigint[] := ARRAY[]::bigint[];
  v_total bigint := 1000;
  e jsonb;
  f bigint;
  k int;
BEGIN
  IF p_pack IS NULL OR btrim(p_pack) = '' THEN
    RETURN 1000;
  END IF;
  BEGIN
    v := p_pack::jsonb;
  EXCEPTION WHEN others THEN
    RETURN 1000;
  END;
  IF jsonb_typeof(v) <> 'array' THEN
    RETURN 1000;
  END IF;
  FOR e IN SELECT x FROM jsonb_array_elements(v) WITH ORDINALITY AS t(x, o)
           ORDER BY o
  LOOP
    -- Same filter as the Dart parser: a unit name and a whole factor >= 1.
    IF jsonb_typeof(e) = 'object'
       AND NULLIF(btrim(COALESCE(e->>'unit', '')), '') IS NOT NULL
       AND jsonb_typeof(e->'factor_milliunits') = 'number'
       AND (e->>'factor_milliunits')::numeric >= 1
       AND (e->>'factor_milliunits')::numeric
           = trunc((e->>'factor_milliunits')::numeric) THEN
      v_factors := v_factors || (e->>'factor_milliunits')::bigint;
    END IF;
  END LOOP;
  FOR k IN REVERSE COALESCE(array_length(v_factors, 1), 0)..1 LOOP
    f := v_factors[k];
    v_total := (v_total * f + 500) / 1000;
    IF v_total < 1 THEN
      v_total := 1;
    END IF;
  END LOOP;
  RETURN v_total;
END;
$$;

CREATE FUNCTION public.pos_pay_workers(p_customer uuid, p_user text, p_amount bigint, p_note text, p_movement_id text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_balance bigint;
  v_role    text;
  v_result  jsonb;
BEGIN
  SELECT role INTO v_role FROM public.pos_users
  WHERE customer_id = p_customer AND id = p_user;
  IF v_role IS DISTINCT FROM 'OWNER' THEN
    RAISE EXCEPTION 'Only the owner can pay workers.';
  END IF;
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'Amount must be positive.';
  END IF;
  SELECT COALESCE(SUM(amount_minor_units), 0) INTO v_balance
  FROM public.workers_pay_entries
  WHERE customer_id = p_customer;
  IF p_amount > v_balance THEN
    RAISE EXCEPTION 'Amount is more than the workers have earned.';
  END IF;
  v_result := public.pos_add_cash_movement(
    p_customer, p_user,
    public.pos_ensure_shift(p_customer, p_user, NULL),
    'WITHDRAWAL', p_amount,
    COALESCE(NULLIF(p_note, ''), 'Workers'' pay'),
    NULL, p_movement_id, 'WORKERS_PAY');
  INSERT INTO public.workers_pay_entries (
    customer_id, id, kind, source_id, amount_minor_units, note,
    created_by, created_at)
  VALUES (
    p_customer, 'wp:pay:' || (v_result->>'id'), 'PAYOUT',
    v_result->>'id', -p_amount,
    COALESCE(NULLIF(p_note, ''), 'Workers'' pay'), p_user, now())
  ON CONFLICT (customer_id, id) DO NOTHING;
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid(), p_customer, p_user, 'WORKERS_PAID',
    'Paid workers '
      || to_char(p_amount::numeric / 100, 'FM999999990.00') || ' Br', now());
  RETURN v_result;
END;
$$;

CREATE FUNCTION public.pos_pickup_at_warehouse(p_customer uuid, p_sale_item_id text) RETURNS bigint
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT COALESCE(SUM(pi.pickup_milliunits - pi.pickup_milliunits
      * LEAST(pi.taken_qty, pi.requested_qty) / pi.requested_qty), 0)::bigint
  FROM public.picklist_items pi
  JOIN public.picklists p
    ON p.customer_id = pi.customer_id AND p.id = pi.picklist_id
  WHERE pi.customer_id = p_customer AND pi.sale_item_id = p_sale_item_id
    AND pi.deleted_at IS NULL AND p.deleted_at IS NULL
    AND pi.pickup_milliunits > 0 AND pi.requested_qty > 0;
$$;

CREATE FUNCTION public.pos_pickup_cancel_core(p_customer uuid, p_user text, p_sale_id text, p_lines jsonb, p_refund_method text, p_note text, p_refund_bank text DEFAULT NULL::text, p_refund_cash bigint DEFAULT 0) RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_sale        record;
  v_method      text := upper(COALESCE(p_refund_method, ''));
  v_line        jsonb;
  v_item_id     text;
  v_qty         bigint;
  v_ordered     bigint;
  v_used        bigint;
  v_waiting     bigint;
  v_seen        text[] := '{}';
  v_selected    jsonb := '[]'::jsonb;
  v_discount    bigint;
  v_sale_total  bigint;
  v_discount_shares jsonb;
  v_shares      jsonb;
  v_item        record;
  v_share       bigint;
  v_total       bigint := 0;
  v_shift       text;
  v_credit_customer text;
  v_sale_loan   bigint;
  v_earlier     bigint;
  v_now         timestamptz := now();
  v_first_cancel text;
  v_movements   jsonb := '[]'::jsonb;
  v_op_store    text;
  v_op_id       text;
  v_deduction   record;
  v_sel         record;
  v_payload     jsonb;
  v_count       int := 0;
  v_at_warehouse bigint;
  v_free        bigint;
  v_extra       bigint;
  v_cash_left   bigint := 0;
  v_by_cash     bigint;
BEGIN
  IF v_method NOT IN ('CASH', 'BANK', 'BOTH', 'LOAN') THEN
    RAISE EXCEPTION 'Invalid refund method.';
  END IF;
  IF p_sale_id IS NULL OR btrim(p_sale_id) = ''
     OR p_lines IS NULL OR jsonb_typeof(p_lines) <> 'array'
     OR jsonb_array_length(p_lines) = 0 THEN
    RAISE EXCEPTION 'Incomplete cancellation.';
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

  -- Header-discount shares across ALL of the sale's lines, in sale_item_id
  -- order — the same largest-remainder rule DiscountAllocation.share uses.
  v_discount := COALESCE(v_sale.discount_minor_units, 0);
  SELECT COALESCE(SUM(GREATEST(si.line_total_minor_units, 0)), 0)
    INTO v_sale_total
  FROM public.sale_items si
  WHERE si.customer_id = p_customer AND si.sale_id = p_sale_id;

  WITH items AS (
    SELECT si.id, GREATEST(si.line_total_minor_units, 0) AS lt,
           row_number() OVER (ORDER BY si.id) AS ord
    FROM public.sale_items si
    WHERE si.customer_id = p_customer AND si.sale_id = p_sale_id
  ),
  fl AS (
    SELECT i.ord, i.id,
           CASE WHEN v_sale_total > 0
                THEN floor(i.lt::numeric * v_discount / v_sale_total)
                ELSE 0 END AS base,
           CASE WHEN v_sale_total > 0
                THEN (i.lt::numeric * v_discount)
                     - floor(i.lt::numeric * v_discount / v_sale_total)
                       * v_sale_total
                ELSE 0 END AS rem
    FROM items i
  ),
  rk AS (
    SELECT f.*,
           row_number() OVER (ORDER BY f.rem DESC, f.id ASC) AS rn,
           v_discount - COALESCE(SUM(f.base) OVER (), 0) AS leftover
    FROM fl f
  )
  SELECT COALESCE(jsonb_object_agg(id, share), '{}'::jsonb)
    INTO v_discount_shares
  FROM (
    SELECT r.id,
           CASE
             WHEN v_discount <= 0 THEN 0
             WHEN v_sale_total <= 0
               THEN CASE WHEN r.rn = 1 THEN v_discount ELSE 0 END
             ELSE r.base + CASE WHEN r.rn <= r.leftover THEN 1 ELSE 0 END
           END AS share
    FROM rk r
  ) s;

  -- Pass 1: validate every requested line and collect its revenue after the
  -- header-discount share. Nothing is written yet — a refused method or a
  -- bad line leaves no trace (share == refunded always).
  FOR v_line IN SELECT * FROM jsonb_array_elements(p_lines) LOOP
    v_item_id := NULLIF(btrim(v_line->>'sale_item_id'), '');
    -- The API speaks the line's smallest unit — the same unit
    -- sale_pickups stores and pos_list_waiting_pickups reports.
    v_qty := COALESCE((v_line->>'quantity_milliunits')::bigint, 0);
    IF v_item_id IS NULL OR v_qty <= 0 THEN
      RAISE EXCEPTION 'Cancellation line needs a sale line and positive quantity.';
    END IF;
    IF v_item_id = ANY(v_seen) THEN
      RAISE EXCEPTION 'Duplicate cancellation line: %.', v_item_id;
    END IF;
    v_seen := array_append(v_seen, v_item_id);

    SELECT * INTO v_item FROM public.sale_items si
    WHERE si.customer_id = p_customer AND si.sale_id = p_sale_id
      AND si.id = v_item_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Sale line not found.';
    END IF;
    IF v_qty <= 0 THEN
      RAISE EXCEPTION 'Cancellation quantity must be positive.';
    END IF;
    v_ordered := public.pos_billed_to_smallest(
      v_item.billing_quantity_milliunits, v_item.unit_factor_milliunits);
    SELECT COALESCE(SUM(pk.quantity_milliunits)
                    FILTER (WHERE pk.kind = 'PICKUP'), 0)
         + COALESCE(SUM(pk.quantity_milliunits)
                    FILTER (WHERE pk.kind = 'CANCEL'), 0)
      INTO v_used
    FROM public.sale_pickups pk
    WHERE pk.customer_id = p_customer AND pk.sale_item_id = v_item_id;
    v_waiting := GREATEST(v_ordered - v_used, 0);
    IF v_qty > v_waiting THEN
      RAISE EXCEPTION 'Cancellation exceeds the waiting quantity.';
    END IF;
    -- The whole waiting quantity may be cancelled. The part above
    -- what is still free here is taken out of the untaken warehouse list.
    v_at_warehouse := public.pos_pickup_at_warehouse(p_customer, v_item_id);
    v_free := GREATEST(v_waiting - v_at_warehouse, 0);
    v_extra := GREATEST(v_qty - v_free, 0);

    v_selected := v_selected || jsonb_build_object(
      'sale_item_id', v_item_id,
      'qty', v_qty,
      'ordered', v_ordered,
      'revenue', v_item.line_total_minor_units
                 - COALESCE((v_discount_shares->>v_item_id)::bigint, 0),
      'product_id', v_item.product_id,
      'unit_cost_mm', v_item.unit_cost_mm,
      'from_warehouse', v_extra);
    v_count := v_count + 1;
  END LOOP;
  IF v_count = 0 THEN
    RETURN 0;
  END IF;

  -- Pass 2: the cancelled quantity's revenue share per line, split by
  -- Largest remainder over this call's lines. Exact share of a
  -- line is revenue * qty / ordered; NUMERIC division is the same rule the
  -- report's discount shares already use.
  WITH sel AS (
    SELECT row_number() OVER (
             ORDER BY e.value->>'sale_item_id') AS ord,
           e.value->>'sale_item_id' AS item_id,
           (e.value->>'qty')::bigint      AS qty,
           (e.value->>'revenue')::bigint  AS revenue,
           (e.value->>'ordered')::bigint AS ordered
    FROM jsonb_array_elements(v_selected) e
  ),
  ex AS (
    SELECT s.*,
           s.revenue::numeric * s.qty / NULLIF(s.ordered, 0) AS exact_share,
           floor(s.revenue::numeric * s.qty / NULLIF(s.ordered, 0)) AS fl
    FROM sel s
  ),
  rk AS (
    SELECT x.*,
           round(COALESCE(SUM(x.exact_share) OVER (), 0))
             - COALESCE(SUM(x.fl) OVER (), 0) AS leftover,
           row_number() OVER (
             ORDER BY (x.exact_share - x.fl) DESC, x.ord ASC) AS rn
    FROM ex x
  )
  SELECT COALESCE(jsonb_object_agg(item_id, share), '{}'::jsonb)
    INTO v_shares
  FROM (
    SELECT r.item_id,
           r.fl + CASE WHEN r.rn <= r.leftover THEN 1 ELSE 0 END AS share
    FROM rk r
  ) s;

  SELECT COALESCE(SUM((v_shares->>(e->>'sale_item_id'))::bigint), 0)
    INTO v_total
  FROM jsonb_array_elements(v_selected) e;

  -- The drawer/bank/debt leg is settled BEFORE any row is written, so a
  -- refused method leaves nothing behind (the transaction would roll back
  -- anyway, but failing fast keeps the message precise).
  v_cash_left := CASE v_method WHEN 'CASH' THEN v_total
    WHEN 'BOTH' THEN LEAST(GREATEST(COALESCE(p_refund_cash, 0), 0), v_total) ELSE 0 END;
  IF v_cash_left > 0 OR (v_method = 'CASH') THEN
    -- The shop runs one shared drawer: the tenant's OPEN shift pays out.
    SELECT s.id INTO v_shift FROM public.shifts s
    WHERE s.customer_id = p_customer AND s.status = 'OPEN'
    LIMIT 1 FOR SHARE;
    IF NOT FOUND THEN
      RAISE EXCEPTION
        'Open a shift first: the refund comes from the drawer.';
    END IF;
  ELSIF v_method = 'LOAN' THEN
    -- A LOAN cancel credits the customer's debt — it pays nothing
    -- back and writes no credit_repayments row. It is refused when the
    -- credit would exceed what this sale's loan can still carry or what the
    -- customer still owes; the owner is told to use CASH or BANK for the
    -- rest. share == refunded always, so the whole call is refused.
    v_credit_customer := v_sale.credit_customer_id;
    IF v_credit_customer IS NULL THEN
      RAISE EXCEPTION 'A loan refund needs the sale customer.';
    END IF;
    SELECT CASE
             WHEN count(*) > 0
               THEN COALESCE(SUM(sp.amount_minor_units)
                             FILTER (WHERE sp.method = 'LOAN'), 0)
             WHEN v_sale.payment_method = 'LOAN'
               THEN v_sale.total_minor_units
             ELSE 0
           END
      INTO v_sale_loan
    FROM public.sale_payments sp
    WHERE sp.customer_id = p_customer AND sp.sale_id = p_sale_id;
    SELECT COALESCE(SUM(pk.refund_minor_units), 0) INTO v_earlier
    FROM public.sale_pickups pk
    WHERE pk.customer_id = p_customer AND pk.sale_id = p_sale_id
      AND pk.kind = 'CANCEL' AND pk.refund_method = 'LOAN';
    IF v_total > v_sale_loan - v_earlier THEN
      RAISE EXCEPTION
        'The loan tender on this sale cannot cover the refund. '
        'Cancel with CASH or BANK instead.';
    END IF;
  END IF;

  -- Pass 3: write the CANCEL rows, then the PICKUP_CANCEL stock return for
  -- Every cancelled line that actually deducted stock. The first
  -- row's id doubles as the stock operation's source_id.
  v_count := 0;
  v_first_cancel := gen_random_uuid()::text;
  FOR v_sel IN
    SELECT e.value, e.ord
    FROM jsonb_array_elements(v_selected) WITH ORDINALITY AS e(value, ord)
  LOOP
    v_item_id := v_sel.value->>'sale_item_id';
    v_share := COALESCE((v_shares->>v_item_id)::bigint, 0);
    v_by_cash := LEAST(v_cash_left, v_share);
    v_cash_left := v_cash_left - v_by_cash;
    -- The goods are in the first row; the bank part of a line that is paid
    -- both ways is a row of its own without goods. A bank refund is recorded
    -- against the shift that collected the sale.
    INSERT INTO public.sale_pickups
      (customer_id, id, sale_id, sale_item_id, kind, quantity_milliunits,
       refund_minor_units, refund_method, shift_id, created_by, created_at,
       note, received_at, bank_name)
    SELECT p_customer,
           CASE WHEN v_sel.ord = 1 AND p.goods
                THEN v_first_cancel ELSE gen_random_uuid()::text END,
           p_sale_id, v_item_id, 'CANCEL',
           CASE WHEN p.goods THEN (v_sel.value->>'qty')::bigint ELSE 0 END,
           p.amount, p.method,
           CASE p.method WHEN 'CASH' THEN v_shift WHEN 'BANK' THEN v_sale.shift_id END,
           p_user, v_now, NULLIF(p_note, ''), v_now,
           public.pos_bank_name(p.method, p_refund_bank)
    FROM (
      SELECT true AS goods,
             CASE WHEN v_method <> 'BOTH' THEN v_method
                  WHEN v_by_cash > 0 THEN 'CASH' ELSE 'BANK' END AS method,
             CASE WHEN v_by_cash > 0 THEN v_by_cash ELSE v_share END AS amount
      UNION ALL
      SELECT false, 'BANK', v_share - v_by_cash
      WHERE v_by_cash > 0 AND v_share > v_by_cash) p;
    v_count := v_count + 1;

    -- Reduce the untaken warehouse picklist line(s) for the part of
    -- the cancellation that came out of what was already sent there, in the
    -- same transaction. A line that reaches zero is tombstoned.
    v_extra := COALESCE((v_sel.value->>'from_warehouse')::bigint, 0);
    IF v_extra > 0 THEN
      v_extra := public.pos_take_off_warehouse(p_customer, v_item_id, v_extra);
      IF v_extra > 0 THEN
        RAISE EXCEPTION 'Cancellation exceeds the waiting quantity.';
      END IF;
    END IF;

    SELECT * INTO v_deduction FROM public.stock_movements m
    WHERE m.customer_id = p_customer AND m.sale_item_id = v_item_id
      AND m.kind = 'SALE_DEDUCTION' AND m.status = 'APPLIED'
    LIMIT 1;
    -- A line that an edit added has no deduction of its own; the edit took
    -- its goods.
    IF NOT FOUND THEN
      SELECT m.* INTO v_deduction
      FROM public.sale_items si
      JOIN public.sale_revisions r
        ON r.customer_id = p_customer AND r.sale_id = si.sale_id
      JOIN public.stock_movements m
        ON m.customer_id = p_customer AND m.operation_id = r.id
       AND m.product_id = si.product_id AND m.store_id = si.stock_store_id
       AND m.kind = 'ADJUSTMENT_OUT' AND m.status = 'APPLIED'
      WHERE si.customer_id = p_customer AND si.id = v_item_id
        AND NOT EXISTS (SELECT 1 FROM public.stock_movements d
          WHERE d.customer_id = p_customer AND d.sale_item_id = v_item_id
            AND d.kind = 'SALE_DEDUCTION')
      LIMIT 1;
    END IF;
    IF FOUND THEN
      v_op_store := COALESCE(v_op_store, v_deduction.store_id);
      v_movements := v_movements || jsonb_build_object(
        'id', 'pending',
        'kind', 'ADJUSTMENT_IN',
        'store_id', v_deduction.store_id,
        'product_id', v_deduction.product_id,
        'quantity_milliunits', (v_sel.value->>'qty')::bigint,
        'operation_id', 'pending',
        'unit_cost_mm', v_sel.value->'unit_cost_mm',
        'occurred_at', v_now,
        'created_at', v_now);
    END IF;
  END LOOP;

  IF jsonb_array_length(v_movements) > 0 THEN
    v_op_id := 'pickup-cancel-' || gen_random_uuid()::text;
    -- Movement ids and their operation link are fixed up once the operation
    -- id exists ({op}:mv:{seq}, the same shape the till writes).
    SELECT jsonb_agg(
             jsonb_set(
               jsonb_set(m.value, '{id}',
                 to_jsonb(v_op_id || ':mv:' || m.ord)),
               '{operation_id}', to_jsonb(v_op_id))
             ORDER BY m.ord)
      INTO v_movements
    FROM jsonb_array_elements(v_movements)
         WITH ORDINALITY AS m(value, ord);
    v_payload := jsonb_build_object(
      'stock_operation', jsonb_build_object(
        'id', v_op_id,
        'kind', 'ADJUSTMENT',
        'status', 'POSTED',
        'store_id', v_op_store,
        'notes', 'PICKUP_CANCEL',
        'source_kind', 'PICKUP_CANCEL',
        'source_id', v_first_cancel,
        'created_by', p_user,
        'created_at', v_now,
        'posted_at', v_now),
      'stocktake_lines', '[]'::jsonb,
      'stock_movements', v_movements);
    PERFORM public.pos_apply_stock_operation(p_customer, v_op_id, v_payload, p_user);
  END IF;

  INSERT INTO public.pos_audit_logs
    (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid(), p_customer, p_user, 'PICKUP_CANCEL',
    'Cancelled ' || v_count || ' collect-later line(s) for sale ' || p_sale_id
    || ', refund ' || v_total || ' (minor units) by ' || v_method || '.',
    v_now);
  RETURN v_total;
END;
$$;

CREATE FUNCTION public.pos_pickup_return_check(p_customer uuid, p_actor text, p_payload jsonb) RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  so jsonb := p_payload->'stock_operation';
  v_sale text;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_actor, 'pickups');
  SELECT sale_id INTO v_sale FROM public.sale_pickups
  WHERE customer_id = p_customer AND id = so->>'source_id' AND kind = 'CANCEL';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'The cancellation of these goods was refused.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.stock_operations
      WHERE customer_id = p_customer AND source_kind = 'PICKUP_CANCEL'
        AND source_id = so->>'source_id' AND id <> so->>'id') THEN
    RAISE EXCEPTION 'These goods came back already.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(COALESCE(p_payload->'stock_movements', '[]'::jsonb)) AS m(value)
    WHERE upper(m.value->>'kind') IS DISTINCT FROM 'ADJUSTMENT_IN'
      OR (m.value->>'quantity_milliunits')::bigint > COALESCE((
        SELECT SUM(k.quantity_milliunits) FROM public.sale_pickups k
        JOIN public.sale_items si ON si.customer_id = k.customer_id AND si.id = k.sale_item_id
        WHERE k.customer_id = p_customer AND k.sale_id = v_sale AND k.kind = 'CANCEL'
          AND si.product_id = m.value->>'product_id'), 0)) THEN
    RAISE EXCEPTION 'The returned goods do not match the cancellation.';
  END IF;
END;
$$;

CREATE FUNCTION public.pos_pickup_sync_check(p_customer uuid, p_id text, p_payload jsonb) RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  sp jsonb := p_payload->'sale_pickup';
  v_first text := p_payload->>'first_id';
  v_line jsonb;
BEGIN
  IF EXISTS (SELECT 1 FROM public.sale_pickups
      WHERE customer_id = p_customer AND id = p_id)
     OR v_first <> p_id AND EXISTS (SELECT 1 FROM public.sale_pickups
      WHERE customer_id = p_customer AND id = v_first) THEN RETURN; END IF;
  IF v_first <> p_id THEN
    RAISE EXCEPTION 'The cancellation of these goods was refused.';
  END IF;
  IF (SELECT status FROM public.sales
      WHERE customer_id = p_customer AND id = sp->>'sale_id') = 'VOIDED' THEN
    RAISE EXCEPTION 'This sale is voided.';
  END IF;
  FOR v_line IN SELECT * FROM jsonb_array_elements(
      COALESCE(p_payload->'lines', jsonb_build_array(sp))) LOOP
    IF (v_line->>'quantity_milliunits')::bigint > COALESCE((
      SELECT public.pos_billed_to_smallest(si.billing_quantity_milliunits, si.unit_factor_milliunits)
        - COALESCE((SELECT SUM(k.quantity_milliunits) FROM public.sale_pickups k
            WHERE k.customer_id = p_customer AND k.sale_item_id = si.id), 0)
      FROM public.sale_items si
      WHERE si.customer_id = p_customer AND si.id = v_line->>'sale_item_id'), 0) THEN
      RAISE EXCEPTION 'These goods are not waiting any more.';
    END IF;
  END LOOP;
END;
$$;

CREATE FUNCTION public.pos_product_summary(p_customer uuid, p_start timestamp with time zone, p_end timestamp with time zone) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE res jsonb;
BEGIN
  SELECT COALESCE(jsonb_agg(t ORDER BY t.revenue DESC), '[]'::jsonb) INTO res FROM (
    SELECT x.product_name_snapshot AS product_name_snapshot,
           COALESCE(sum(x.qty), 0)::bigint AS qty,
           count(*)::int AS lines,
           COALESCE(sum(x.revenue), 0)::bigint AS revenue,
           (SELECT public.pos_pack_smallest_unit(p.unit, p.pack_units_json)
              FROM public.pos_products p
             WHERE p.customer_id = p_customer
               AND p.id = max(x.product_id)) AS unit
    FROM (
      SELECT it.product_name_snapshot AS product_name_snapshot,
             CASE
               WHEN it.billing_quantity_milliunits IS NULL THEN 0
               WHEN COALESCE(it.unit_factor_milliunits, 1000) IN (0, 1000)
                 THEN it.billing_quantity_milliunits
               ELSE (it.billing_quantity_milliunits * it.unit_factor_milliunits
                     + 500) / 1000
             END - COALESCE((SELECT SUM(pk.quantity_milliunits) FROM public.sale_pickups pk WHERE pk.customer_id=it.customer_id AND pk.sale_id=it.sale_id AND pk.sale_item_id=it.id AND pk.kind='CANCEL'),0) AS qty,
             it.line_total_minor_units - COALESCE((SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk WHERE pk.customer_id=it.customer_id AND pk.sale_id=it.sale_id AND pk.sale_item_id=it.id AND pk.kind='CANCEL'),0) AS revenue,
             it.product_id AS product_id
      FROM public.sale_items it
      JOIN public.sales s ON s.customer_id = it.customer_id AND s.id = it.sale_id
      WHERE it.customer_id = p_customer AND s.status = 'COMPLETED'
        AND NOT public.pos_is_demo(p_customer, s.cashier_id)
        AND (p_start IS NULL OR s.created_at >= p_start)
        AND (p_end IS NULL OR s.created_at < p_end)
      UNION ALL
      SELECT l.product_name_snapshot,
             CASE
               WHEN COALESCE(l.unit_factor_milliunits, 1000) IN (0, 1000)
                 THEN l.quantity_milliunits - l.cancelled_milliunits
               ELSE ((l.quantity_milliunits - l.cancelled_milliunits)
                     * l.unit_factor_milliunits + 500) / 1000
             END,
             ((l.quantity_milliunits - l.cancelled_milliunits)
               * l.unit_price_minor_units + 500) / 1000,
             l.product_id
      FROM public.bulk_order_lines l
      JOIN public.bulk_orders o
        ON o.customer_id = l.customer_id AND o.id = l.order_id
      WHERE l.customer_id = p_customer AND o.checked_at IS NOT NULL
        AND l.deleted_at IS NULL
        AND l.quantity_milliunits > l.cancelled_milliunits
        AND NOT public.pos_is_demo(p_customer, o.created_by)
        AND (p_start IS NULL OR o.checked_at >= p_start)
        AND (p_end IS NULL OR o.checked_at < p_end)
    ) x
    GROUP BY x.product_name_snapshot
  ) t;
  RETURN res;
END;
$$;

CREATE FUNCTION public.pos_product_unit_factors(p_customer uuid, p_product_id text) RETURNS bigint[]
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_raw    text;
  v_packs  jsonb;
  v_count  int;
  v_acc    bigint := 1000;
  v_factors bigint[] := ARRAY[1000::bigint];
  i        int;
BEGIN
  IF p_customer IS NULL OR p_product_id IS NULL THEN
    RETURN NULL;
  END IF;
  SELECT pp.pack_units_json INTO v_raw
    FROM public.pos_products pp
   WHERE pp.customer_id = p_customer AND pp.id = p_product_id;
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  IF v_raw IS NULL OR btrim(v_raw) = '' THEN
    RETURN v_factors;
  END IF;
  BEGIN
    v_packs := v_raw::jsonb;
  EXCEPTION WHEN OTHERS THEN
    RETURN v_factors;
  END;
  IF jsonb_typeof(v_packs) <> 'array' THEN
    RETURN v_factors;
  END IF;
  v_count := jsonb_array_length(v_packs);
  -- Walk from the smallest unit upward: each step multiplies by how many
  -- of the lower unit fit inside the unit above (per-parent milliunits,
  -- half-up — identical to Product.unitFactorMilliunitsForChain).
  -- REVERSE counts DOWN from the first bound toward the second, so the
  -- bounds must be written high..low: (v_count - 1) down to 0 walks the
  -- pack array from the smallest unit back to the biggest. Written the
  -- other way round (0 .. v_count-1) the loop is empty for any chain
  -- deeper than one level and every multi-level product would validate
  -- only the 1000 smallest-unit factor.
  FOR i IN REVERSE (v_count - 1) .. 0 LOOP
    v_acc := (v_acc
              * CASE WHEN jsonb_typeof(v_packs->i->'factor_milliunits')
                          = 'number'
                     THEN (v_packs->i->>'factor_milliunits')::bigint
                     ELSE 0 END
              + 500) / 1000;
    v_factors := v_factors || v_acc;
  END LOOP;
  RETURN v_factors;
END;
$$;

CREATE FUNCTION public.pos_products_rescale_avg_cost() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_old_total bigint;
  v_new_total bigint;
BEGIN
  IF NEW.pack_units_json IS DISTINCT FROM OLD.pack_units_json
     AND NEW.avg_cost_mm IS NOT NULL THEN
    v_old_total := public.pos_pack_total_factor(OLD.pack_units_json);
    v_new_total := public.pos_pack_total_factor(NEW.pack_units_json);
    IF v_old_total > 0 AND v_new_total > 0
       AND v_old_total <> v_new_total THEN
      UPDATE public.pos_products
      SET avg_cost_mm = public.pos_rescale_milliunits(
            NEW.avg_cost_mm, v_new_total, v_old_total),
          received_at = now()
      WHERE customer_id = NEW.customer_id AND id = NEW.id;
    END IF;
  END IF;
  RETURN NULL;
END;
$$;

CREATE FUNCTION public.pos_products_seed_avg_cost() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_biggest bigint;
BEGIN
  IF NEW.avg_cost_mm IS NULL
     AND COALESCE(NEW.bought_price_minor_units, 0) > 0 THEN
    v_biggest := public.pos_pack_total_factor(NEW.pack_units_json);
    IF v_biggest > 0 THEN
      NEW.avg_cost_mm := round(
        NEW.bought_price_minor_units::numeric * 1000000 / v_biggest
      )::bigint;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE FUNCTION public.pos_purchase_edit_base(p_customer uuid, p_user text, p_payload jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_rev_id      text;
  v_purchase_id text;
  v_rev_no      integer;
  v_new_store   text;
  v_lines       jsonb;
  v_norm        jsonb := '[]'::jsonb;
  v_purchase    public.direct_purchases%ROWTYPE;
  v_line        jsonb;
  v_old_lines   jsonb;
  v_old_norm    jsonb := '[]'::jsonb;
  v_factors     bigint[];
  v_factor      bigint;
  v_unit_label  text;
  v_pack_raw    text;
  v_packs       jsonb;
  v_n_packs     int := 0;
  v_qty         bigint;
  v_cost        bigint;
  v_old_total   bigint := 0;
  v_new_total   bigint := 0;
  v_old_store   text;
  v_touch       record;
  v_touched     jsonb := '[]'::jsonb;
  v_movements   jsonb := '[]'::jsonb;
  v_mv_index    int := 0;
  v_onhand      bigint;
  v_mv_sum      bigint;
  v_onhand_before jsonb := '{}'::jsonb;
  v_before      bigint;
  v_delta       bigint;
  v_store_name  text;
  v_prod_name   text;
  v_a           jsonb := '[]'::jsonb;  -- per-product {product_id, avg_a, total_h}
  v_avg_a       bigint;
  v_total_h     bigint;
  v_a_row       jsonb;
  v_old_q       bigint;
  v_old_val     numeric;
  v_new_q       bigint := 0;
  v_new_val     numeric := 0;
  v_h2          bigint;
  v_new_avg     bigint;
  v_new_c_mm    bigint;
  v_workers_old bigint := 0;
  v_workers_new bigint := 0;
  v_wp_total    bigint;
  v_created_at  timestamptz;
  v_seen        text[] := '{}';
  v_lid         text;
  v_product     text;
  v_ord         int;
BEGIN
  IF p_payload IS NULL OR jsonb_typeof(p_payload) <> 'object' THEN
    RAISE EXCEPTION 'Purchase edit payload is missing.';
  END IF;
  v_rev_id := NULLIF(p_payload->>'revision_id', '');
  v_purchase_id := NULLIF(p_payload->>'purchase_id', '');
  v_rev_no := COALESCE((p_payload->>'revision_no')::integer, 0);
  v_new_store := NULLIF(p_payload->>'store_id', '');
  v_lines := COALESCE(p_payload->'lines', '[]'::jsonb);
  v_created_at := COALESCE(
    NULLIF(p_payload->>'created_at', '')::timestamptz, now());
  IF v_rev_id IS NULL OR v_purchase_id IS NULL THEN
    RAISE EXCEPTION 'Purchase edit payload is incomplete.';
  END IF;
  PERFORM public.pos_require_feature(p_customer, p_user, 'inventory');

  -- H-a: lock the purchase row first; stock rows are locked below ordered
  -- by product id (no deadlocks).
  SELECT * INTO v_purchase FROM public.direct_purchases
  WHERE customer_id = p_customer AND id = v_purchase_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Purchase not found.';
  END IF;
  IF v_purchase.status IS DISTINCT FROM 'POSTED' THEN
    RAISE EXCEPTION 'A purchase that is not posted cannot be edited.';
  END IF;
  v_old_store := v_purchase.store_id;
  v_old_lines := COALESCE(
    (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.line_no)
     FROM public.direct_purchase_lines l
     WHERE l.customer_id = p_customer AND l.purchase_id = v_purchase_id),
    '[]'::jsonb);

  -- Old lines carry their own factor, but a NULL one was billed in the
  -- product's BIGGEST unit: resolve it from the product's current chain so
  -- every smallest-unit conversion below is exact (never assume 1000).
  v_old_norm := '[]'::jsonb;
  FOR v_line IN
    SELECT value FROM pg_catalog.jsonb_array_elements(v_old_lines)
    WHERE jsonb_typeof(value) = 'object'
  LOOP
    v_factor := COALESCE((v_line->>'unit_factor_milliunits')::bigint, 0);
    IF v_factor <= 0 THEN
      v_factors := public.pos_product_unit_factors(
        p_customer, v_line->>'product_id');
      v_factor := CASE
        WHEN v_factors IS NULL
             OR array_length(v_factors, 1) IS NULL THEN 1000
        ELSE v_factors[array_length(v_factors, 1)]
      END;
    END IF;
    v_old_norm := v_old_norm
      || (v_line || jsonb_build_object('unit_factor_milliunits', v_factor));
  END LOOP;

  -- H-b: idempotent replay — the revision id is the idempotency key, so a
  -- retried sync never applies an edit twice.
  IF EXISTS (
    SELECT 1 FROM public.purchase_revisions
    WHERE customer_id = p_customer AND id = v_rev_id
  ) THEN
    RETURN jsonb_build_object('ok', true, 'revision_id', v_rev_id,
                              'replay', true);
  END IF;

  -- H-a: stale edit guard. The device sends the revision it computed
  -- (edit_count + 1); anything else means another device edited first.
  IF v_rev_no <> COALESCE(v_purchase.edit_count, 0) + 1 THEN
    RAISE EXCEPTION 'This purchase was changed on another device. Close it and open it again.';
  END IF;
  IF jsonb_array_length(v_lines) = 0 THEN
    RAISE EXCEPTION 'A purchase needs at least one line.';
  END IF;
  IF v_new_store IS NULL THEN
    v_new_store := v_old_store;
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.stores st
    WHERE st.customer_id = p_customer AND st.id = v_new_store
      AND st.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: store has not landed yet.';
  END IF;

  -- H-c: input checks, device AND server. Every line qty > 0, cost >= 0,
  -- product exists and is active; the unit factor is RECOMPUTED from the
  -- product's unit chain at edit time (never trusted from the client).
  v_ord := 0;
  FOR v_line IN
    SELECT value FROM pg_catalog.jsonb_array_elements(v_lines) AS l(value)
    WHERE jsonb_typeof(l.value) = 'object'
  LOOP
    v_ord := v_ord + 1;
    v_lid := NULLIF(v_line->>'id', '');
    v_product := NULLIF(v_line->>'product_id', '');
    v_qty := (v_line->>'quantity_milliunits')::bigint;
    v_cost := (v_line->>'unit_cost_minor_units')::bigint;
    IF v_lid IS NULL OR v_product IS NULL
       OR v_qty IS NULL OR v_qty <= 0
       OR v_cost IS NULL OR v_cost < 0
       OR NULLIF(btrim(COALESCE(v_line->>'unit', '')), '') IS NULL THEN
      RAISE EXCEPTION 'Purchase edit line payload is invalid.';
    END IF;
    IF v_lid = ANY(v_seen) THEN
      RAISE EXCEPTION 'Purchase edit repeats line id %.', v_lid;
    END IF;
    v_seen := v_seen || v_lid;

    SELECT pp.pack_units_json, pp.unit, pp.name
      INTO v_pack_raw, v_unit_label, v_prod_name
      FROM public.pos_products pp
     WHERE pp.customer_id = p_customer AND pp.id = v_product
       AND pp.is_active = 1;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: product has not landed yet.';
    END IF;
    v_factors := public.pos_product_unit_factors(p_customer, v_product);
    v_packs := NULLIF(v_pack_raw, '')::jsonb;
    v_n_packs := CASE WHEN jsonb_typeof(v_packs) = 'array'
                      THEN jsonb_array_length(v_packs) ELSE 0 END;
    IF v_line->>'unit' IS NOT DISTINCT FROM v_unit_label THEN
      -- The biggest unit: the LAST chain element (Dart At(0)).
      v_factor := v_factors[COALESCE(array_length(v_factors, 1), 1)];
    ELSE
      v_factor := NULL;
      FOR v_wp IN 0 .. v_n_packs - 1 LOOP
        IF v_packs->v_wp->>'unit' = v_line->>'unit' THEN
          -- Pack index v_wp (0-based, biggest first) is Dart unit index
          -- v_wp + 1 = SQL chain element (v_n_packs - v_wp).
          v_factor := v_factors[v_n_packs - v_wp];
        END IF;
      END LOOP;
    END IF;
    IF v_factor IS NULL OR v_factor <= 0 THEN
      RAISE EXCEPTION 'Purchase edit line bills a unit the product is not configured for.';
    END IF;
    v_norm := v_norm || jsonb_build_object(
      'id', v_lid,
      'product_id', v_product,
      'product_name', v_prod_name,
      'unit', v_line->>'unit',
      'unit_factor_milliunits', v_factor,
      'quantity_milliunits', v_qty,
      'unit_cost_minor_units', v_cost,
      'workers_price_minor_units',
        COALESCE((v_line->>'workers_price_minor_units')::bigint, 0),
      'line_no', v_ord);
    v_new_total := v_new_total + (v_qty * v_cost + 500) / 1000;
    v_new_val := v_new_val + v_qty * v_cost;
    v_new_q := v_new_q + v_qty * v_factor / 1000;
    v_workers_new := v_workers_new
      + (COALESCE((v_line->>'workers_price_minor_units')::bigint, 0)
         * v_qty + 500) / 1000;
  END LOOP;

  -- Step 1: per product+store delta in smallest-unit milliunits, computed
  -- as new - old (the convention every consumer below uses). Same store:
  -- new - old nets out. Store change: -old at the old store, +new at the
  -- new store. Factors are never NULL here (v_old_norm resolved them).
  FOR v_touch IN
    WITH moves AS (
      SELECT o.value->>'product_id' AS product_id,
             v_old_store AS store_id,
             -((o.value->>'quantity_milliunits')::bigint
               * (o.value->>'unit_factor_milliunits')::bigint / 1000)
               AS smallest
      FROM pg_catalog.jsonb_array_elements(v_old_norm) AS o(value)
      WHERE jsonb_typeof(o.value) = 'object'
      UNION ALL
      SELECT n.value->>'product_id',
             v_new_store,
             (n.value->>'quantity_milliunits')::bigint
               * (n.value->>'unit_factor_milliunits')::bigint / 1000
      FROM pg_catalog.jsonb_array_elements(v_norm) AS n(value)
      WHERE jsonb_typeof(n.value) = 'object'
    )
    SELECT product_id, store_id, SUM(smallest)::bigint AS delta
    FROM moves
    GROUP BY product_id, store_id
    -- A zero delta still counts: a changed cost moves the average.
    ORDER BY product_id, store_id
  LOOP
    -- Step 2: an edit that would make stock negative is BLOCKED.
    IF v_touch.delta < 0 THEN
      SELECT COALESCE(si.on_hand_milliunits, 0), pp.name
        INTO v_onhand, v_prod_name
      FROM public.pos_products pp
      LEFT JOIN public.store_inventory si
        ON si.customer_id = pp.customer_id AND si.product_id = pp.id
       AND si.store_id = v_touch.store_id AND si.deleted_at IS NULL
      WHERE pp.customer_id = p_customer AND pp.id = v_touch.product_id;
      IF v_onhand + v_touch.delta < 0 THEN
        SELECT st.name INTO v_store_name FROM public.stores st
         WHERE st.customer_id = p_customer AND st.id = v_touch.store_id;
        RAISE EXCEPTION 'This change would make % negative in %.',
          v_prod_name, COALESCE(v_store_name, v_touch.store_id);
      END IF;
    END IF;
    -- H-a: lock the touched stock row (ordered by product id above).
    PERFORM 1 FROM public.store_inventory si
      WHERE si.customer_id = p_customer
        AND si.store_id = v_touch.store_id
        AND si.product_id = v_touch.product_id
        AND si.deleted_at IS NULL
      FOR UPDATE;
    -- Capture the pre-edit average (A) and total on-hand (H) for step 4.
    SELECT pp.avg_cost_mm,
           COALESCE((SELECT SUM(si.on_hand_milliunits)
                     FROM public.store_inventory si
                     WHERE si.customer_id = p_customer
                       AND si.product_id = v_touch.product_id
                       AND si.deleted_at IS NULL), 0)
      INTO v_avg_a, v_total_h
    FROM public.pos_products pp
    WHERE pp.customer_id = p_customer AND pp.id = v_touch.product_id;
    v_a := v_a || jsonb_build_object(
      'product_id', v_touch.product_id,
      'avg_a', COALESCE(v_avg_a, 0),
      'total_h', v_total_h,
      'has_avg', v_avg_a IS NOT NULL);
    -- Step 3: one movement per touched product+store; the deltas apply
    -- through the shared poster with source_kind 'PURCHASE_EDIT', which is
    -- NOT cost-bearing (the average is recomputed explicitly in step 4).
    IF v_touch.delta = 0 THEN
      CONTINUE;
    END IF;
    v_mv_index := v_mv_index + 1;
    v_movements := v_movements || jsonb_build_object(
      'id', v_rev_id || ':' || v_mv_index,
      'operation_id', v_rev_id,
      'kind', CASE WHEN v_touch.delta > 0
                   THEN 'ADJUSTMENT_IN' ELSE 'ADJUSTMENT_OUT' END,
      'store_id', v_touch.store_id,
      'product_id', v_touch.product_id,
      'quantity_milliunits', abs(v_touch.delta),
      'occurred_at', v_created_at,
      'created_at', v_created_at);
    v_touched := v_touched || jsonb_build_object(
      'product_id', v_touch.product_id,
      'store_id', v_touch.store_id,
      'delta', v_touch.delta);
  END LOOP;

  -- Old-line aggregates for the average formula, the old total and the
  -- workers' pay sum.
  SELECT COALESCE(SUM(l.quantity_milliunits
                      * COALESCE(l.unit_factor_milliunits, 1000) / 1000), 0),
         COALESCE(SUM(l.quantity_milliunits * l.unit_cost_minor_units), 0),
         COALESCE(SUM((l.quantity_milliunits * l.unit_cost_minor_units
                       + 500) / 1000), 0),
         COALESCE(SUM((COALESCE(l.workers_price_minor_units, 0)
                       * l.quantity_milliunits + 500) / 1000), 0)
    INTO v_old_q, v_old_val, v_old_total, v_workers_old
  FROM public.direct_purchase_lines l
  WHERE l.customer_id = p_customer AND l.purchase_id = v_purchase_id;
  -- v_new_val / v_new_q / v_workers_new were accumulated per line above.

  -- Capture on-hand for every touched store+product BEFORE the
  -- deltas post, so the self-check only verifies what this edit did.
  FOR v_a_row IN SELECT * FROM pg_catalog.jsonb_array_elements(v_touched)
  LOOP
    SELECT COALESCE((
      SELECT si.on_hand_milliunits
        FROM public.store_inventory si
       WHERE si.customer_id = p_customer
         AND si.store_id = v_a_row->>'store_id'
         AND si.product_id = v_a_row->>'product_id'
         AND si.deleted_at IS NULL), 0)
      INTO v_onhand;
    v_onhand_before := v_onhand_before || jsonb_build_object(
      (v_a_row->>'store_id') || '|' || (v_a_row->>'product_id'),
      v_onhand);
  END LOOP;

  -- Step 3: apply the deltas through the single authoritative stock path
  -- (same call shape as pos_sale_edit_apply_core).
  PERFORM public.pos_apply_stock_operation(
    p_customer, v_rev_id,
    jsonb_build_object(
      'stock_operation', jsonb_build_object(
        'kind', 'ADJUSTMENT',
        'status', 'POSTED',
        'store_id', v_new_store,
        'source_kind', 'PURCHASE_EDIT',
        'source_id', v_rev_id,
        'created_by', p_user,
        'created_at', v_created_at,
        'posted_at', now(),
        'notes', 'Purchase edit DP-' || upper(substr(v_purchase_id, 1, 8))),
      'stocktake_lines', '[]'::jsonb,
      'stock_movements', v_movements),
    p_user);

  -- Stock self-check. Only verify what this edit did —
  -- on-hand after must equal on-hand before + delta and stay >= 0. Any
  -- older drift in stock_movements no longer fails a valid edit.
  FOR v_a_row IN SELECT * FROM pg_catalog.jsonb_array_elements(v_touched)
  LOOP
    SELECT COALESCE((
      SELECT si.on_hand_milliunits
        FROM public.store_inventory si
       WHERE si.customer_id = p_customer
         AND si.store_id = v_a_row->>'store_id'
         AND si.product_id = v_a_row->>'product_id'
         AND si.deleted_at IS NULL), 0)
      INTO v_onhand;
    v_before := COALESCE(
      (v_onhand_before->>((v_a_row->>'store_id') || '|'
                          || (v_a_row->>'product_id')))::bigint, 0);
    v_delta := COALESCE((v_a_row->>'delta')::bigint, 0);
    IF v_onhand < 0 THEN
      SELECT pp.name INTO v_prod_name FROM public.pos_products pp
       WHERE pp.customer_id = p_customer AND pp.id = v_a_row->>'product_id';
      SELECT st.name INTO v_store_name FROM public.stores st
       WHERE st.customer_id = p_customer AND st.id = v_a_row->>'store_id';
      RAISE EXCEPTION 'This change would make % negative in %.',
        COALESCE(v_prod_name, v_a_row->>'product_id'),
        COALESCE(v_store_name, v_a_row->>'store_id');
    END IF;
    IF v_onhand IS DISTINCT FROM (v_before + v_delta) THEN
      RAISE EXCEPTION 'Stock check failed; nothing was changed.';
    END IF;
  END LOOP;

  -- Step 4: the average cost, explicitly, after the deltas. For each
  -- touched product, with A = the average before the edit (NULL -> skip),
  -- H = total on-hand in ALL stores before the edit, oldQ/oldVal and
  -- newVal = the old/new lines' billed quantity and value:
  --   H2 = H - oldQ + newQ; when H2 > 0
  --   newAvg = round_half_up((A*H - oldVal + newVal) / H2); newAvg <= 0
  --   keeps A. The edit's movements are stamped newC (ADJUSTMENT_IN) / A
  -- (ADJUSTMENT_OUT).
  FOR v_a_row IN SELECT * FROM pg_catalog.jsonb_array_elements(v_a) AS a(value)
  LOOP
    IF NOT (v_a_row->>'has_avg')::boolean THEN
      CONTINUE;
    END IF;
    v_avg_a := (v_a_row->>'avg_a')::bigint;
    v_total_h := (v_a_row->>'total_h')::bigint;
    -- Per-product new-line aggregates (the loop totals above are global).
    -- Values are avg_cost_mm times smallest-unit milliunits, like the app:
    -- each line's cost is first brought to 1/1000 cent per smallest unit.
    SELECT COALESCE(SUM(FLOOR((n.value->>'unit_cost_minor_units')::numeric
                              * 1000000
                              / (n.value->>'unit_factor_milliunits')::bigint
                              + 0.5)
                        * ((n.value->>'quantity_milliunits')::bigint
                           * (n.value->>'unit_factor_milliunits')::bigint
                           / 1000)), 0),
           COALESCE(SUM((n.value->>'quantity_milliunits')::bigint
                        * (n.value->>'unit_factor_milliunits')::bigint / 1000), 0)
      INTO v_new_val, v_new_q
    FROM pg_catalog.jsonb_array_elements(v_norm) AS n(value)
    WHERE n.value->>'product_id' = v_a_row->>'product_id';
    v_old_val := 0;
    v_old_q := 0;
    FOR v_line IN
      SELECT value FROM pg_catalog.jsonb_array_elements(v_old_norm)
      WHERE (value)->>'product_id' = v_a_row->>'product_id'
    LOOP
      v_old_q := v_old_q + (v_line->>'quantity_milliunits')::bigint
                 * (v_line->>'unit_factor_milliunits')::bigint
                 / 1000;
      v_old_val := v_old_val
        + FLOOR((v_line->>'unit_cost_minor_units')::numeric * 1000000
                / (v_line->>'unit_factor_milliunits')::bigint + 0.5)
          * ((v_line->>'quantity_milliunits')::bigint
             * (v_line->>'unit_factor_milliunits')::bigint / 1000);
    END LOOP;
    v_h2 := v_total_h - v_old_q + v_new_q;
    v_new_avg := v_avg_a;
    IF v_h2 > 0 THEN
      v_new_avg := FLOOR(
        ((v_avg_a::numeric * v_total_h - v_old_val + v_new_val) / v_h2)
        + 0.5)::bigint;
      IF v_new_avg <= 0 THEN
        v_new_avg := v_avg_a;
      END IF;
    END IF;
    UPDATE public.pos_products
       SET avg_cost_mm = v_new_avg, received_at = now()
     WHERE customer_id = p_customer AND id = v_a_row->>'product_id';
    -- Stamp the edit's movements: newC (per-smallest-unit cost of the new
    -- lines) on inbound rows, A on outbound rows.
    v_new_c_mm := NULL;
    IF v_new_q > 0 THEN
      v_new_c_mm := FLOOR(v_new_val::numeric / v_new_q + 0.5)::bigint;
    END IF;
    UPDATE public.stock_movements
       SET unit_cost_mm = CASE WHEN kind = 'ADJUSTMENT_IN'
                               THEN COALESCE(v_new_c_mm, v_avg_a)
                               ELSE v_avg_a END
     WHERE customer_id = p_customer AND operation_id = v_rev_id
       AND product_id = v_a_row->>'product_id';
  END LOOP;

  -- Step 5: replace the lines. Verified: no table has a foreign key to
  -- direct_purchase_lines.id (only purchase_id is used), so
  -- delete-and-reinsert is safe. The payload's line ids are used exactly.
  DELETE FROM public.direct_purchase_lines
   WHERE customer_id = p_customer AND purchase_id = v_purchase_id;
  INSERT INTO public.direct_purchase_lines (
    customer_id, id, purchase_id, line_no, product_id, product_name, unit,
    unit_factor_milliunits, quantity_milliunits, unit_cost_minor_units,
    workers_price_minor_units, received_at)
  SELECT p_customer, n.value->>'id', v_purchase_id,
         COALESCE((n.value->>'line_no')::integer, 0),
         n.value->>'product_id', n.value->>'product_name',
         n.value->>'unit',
         (n.value->>'unit_factor_milliunits')::bigint,
         (n.value->>'quantity_milliunits')::bigint,
         (n.value->>'unit_cost_minor_units')::bigint,
         (n.value->>'workers_price_minor_units')::bigint,
         now()
  FROM pg_catalog.jsonb_array_elements(v_norm) AS n(value)
  WHERE jsonb_typeof(n.value) = 'object';

  -- Step 6: the revision, the header stamps, the workers' pay adjustment
  -- And the audit row — the caller (sync apply / pos-api) commits the
  -- outbox entry in the same transaction.
  INSERT INTO public.purchase_revisions (
    id, customer_id, purchase_id, revision_no, old_lines_json,
    new_lines_json, old_store_id, new_store_id, edited_by, created_at)
  VALUES (
    v_rev_id, p_customer, v_purchase_id, v_rev_no, v_old_lines, v_norm,
    v_old_store, v_new_store, p_user, v_created_at)
  ON CONFLICT (customer_id, id) DO NOTHING;
  UPDATE public.direct_purchases
     SET edited_at = v_created_at, edit_count = v_rev_no,
         store_id = v_new_store,
         notes = CASE WHEN p_payload ? 'notes'
                      THEN NULLIF(btrim(p_payload->>'notes'), '')
                      ELSE notes END
   WHERE customer_id = p_customer AND id = v_purchase_id;

  -- Entry 'PURCHASE_EDIT', amount = newSum - oldSum (none if 0).
  v_wp_total := v_workers_new - v_workers_old;
  IF v_wp_total <> 0 THEN
    INSERT INTO public.workers_pay_entries (
      customer_id, id, kind, source_id, amount_minor_units, note,
      created_by, created_at)
    VALUES (
      p_customer, 'wp:pedit:' || v_rev_id, 'PURCHASE_EDIT', v_rev_id,
      v_wp_total, 'Purchase edit DP-' || upper(substr(v_purchase_id, 1, 8)), p_user, v_created_at)
    ON CONFLICT (customer_id, id) DO NOTHING;
  END IF;

  -- H-f: the edit shows in the audit log (who, when, old -> new total).
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid(), p_customer, p_user, 'PURCHASE_EDITED',
    'Purchase edited: total ' || v_old_total || ' -> ' || v_new_total, now());

  RETURN jsonb_build_object('ok', true, 'revision_id', v_rev_id,
                            'edit_count', v_rev_no);
END;
$$;

CREATE FUNCTION public.pos_purchase_edit_core(p_customer uuid, p_user text, p_payload jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE p public.direct_purchases%ROWTYPE;
BEGIN
  SELECT * INTO p FROM public.direct_purchases
    WHERE customer_id = p_customer AND id = p_payload->>'purchase_id' FOR UPDATE;
  IF FOUND AND (p.status = 'VOIDED' OR p.void_status = 'PENDING') THEN
    -- A replayed edit that already landed stays a success.
    IF EXISTS (SELECT 1 FROM public.purchase_revisions
        WHERE customer_id = p_customer AND id = p_payload->>'revision_id') THEN
      RETURN jsonb_build_object('ok', true, 'replay', true,
        'revision_id', p_payload->>'revision_id');
    END IF;
    RAISE EXCEPTION '%', CASE WHEN p.status = 'VOIDED'
      THEN 'This purchase is voided and cannot be edited.'
      ELSE 'A void is waiting for this purchase.' END;
  END IF;
  RETURN public.pos_purchase_edit_base(p_customer, p_user, p_payload);
END;
$$;

CREATE FUNCTION public.pos_purchase_void_check(p_customer uuid, p_purchase_id text) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  p public.direct_purchases%ROWTYPE;
  v_lines jsonb;
  v_takers jsonb := '[]'::jsonb;
BEGIN
  SELECT * INTO p FROM public.direct_purchases
    WHERE customer_id = p_customer AND id = p_purchase_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase not found.'; END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'product_id', g.product_id, 'product_name', g.product_name,
      'unit', g.unit, 'unit_factor_milliunits', g.factor,
      'bought_milliunits', g.bought,
      'bought_value', g.bought_value,
      'on_hand_milliunits', COALESCE((SELECT si.on_hand_milliunits
        FROM public.store_inventory si
        WHERE si.customer_id = p_customer AND si.store_id = p.store_id
          AND si.product_id = g.product_id AND si.deleted_at IS NULL), 0))
      ORDER BY g.first_line), '[]'::jsonb)
    INTO v_lines
  FROM (
    SELECT l.product_id,
           (array_agg(l.product_name ORDER BY l.line_no))[1] AS product_name,
           (array_agg(l.unit ORDER BY l.line_no))[1] AS unit,
           (array_agg(l.factor ORDER BY l.line_no))[1] AS factor,
           min(l.line_no) AS first_line,
           SUM(l.smallest)::bigint AS bought,
           -- cost_mm times quantity, the same scale the app uses
           SUM(floor(l.unit_cost_minor_units::numeric * 1000000 / l.factor + 0.5)
               * l.smallest) AS bought_value
    FROM (
      SELECT dl.*, u.factor,
             (dl.quantity_milliunits * u.factor + 500) / 1000 AS smallest
      FROM public.direct_purchase_lines dl
      CROSS JOIN LATERAL (SELECT COALESCE(dl.unit_factor_milliunits,
        (SELECT x.f[array_length(x.f, 1)]
         FROM (SELECT public.pos_product_unit_factors(p_customer, dl.product_id) AS f) x),
        1000) AS factor) u
      WHERE dl.customer_id = p_customer AND dl.purchase_id = p_purchase_id
    ) l
    GROUP BY l.product_id
  ) g;

  SELECT COALESCE(jsonb_agg(to_jsonb(t) ORDER BY t.created_at DESC), '[]'::jsonb)
    INTO v_takers
  FROM (
    WITH short AS (
      SELECT x->>'product_id' AS product_id FROM jsonb_array_elements(v_lines) x
      WHERE (x->>'on_hand_milliunits')::bigint < (x->>'bought_milliunits')::bigint
    )
    SELECT * FROM (
      SELECT 'SALE' AS kind, s.id, s.receipt_number AS reference,
             COALESCE(c.name, 'Berari') AS customer_name, s.created_at,
             i.product_id, i.product_name_snapshot AS product_name,
             public.pos_billed_to_smallest(
               i.billing_quantity_milliunits, i.unit_factor_milliunits)
             - COALESCE((SELECT SUM(k.quantity_milliunits)
                 FROM public.sale_pickups k
                 WHERE k.customer_id = p_customer AND k.sale_item_id = i.id
                   AND k.kind = 'CANCEL'), 0)::bigint AS quantity_milliunits
      FROM public.sale_items i
      JOIN public.sales s ON s.customer_id = i.customer_id AND s.id = i.sale_id
      LEFT JOIN public.pos_customers c
        ON c.customer_id = s.customer_id AND c.id = s.credit_customer_id
      WHERE i.customer_id = p_customer AND s.status = 'COMPLETED'
        AND i.stock_store_id = p.store_id AND s.created_at >= p.purchased_at
        AND i.product_id IN (SELECT product_id FROM short)
      UNION ALL
      SELECT 'FAKTUR', o.id, 'F-' || COALESCE(lpad(o.order_no::text, 5, '0'),
               upper(left(o.id, 6))), c.name, o.created_at,
             l.product_id, l.product_name_snapshot,
             (l.quantity_milliunits - l.cancelled_milliunits)
               * l.unit_factor_milliunits / 1000
      FROM public.bulk_order_lines l
      JOIN public.bulk_orders o ON o.customer_id = l.customer_id AND o.id = l.order_id
      JOIN public.pos_customers c
        ON c.customer_id = o.customer_id AND c.id = o.pos_customer_id
      WHERE l.customer_id = p_customer AND o.status = 'OPEN'
        AND l.deleted_at IS NULL AND o.store_id = p.store_id
        AND o.created_at >= p.purchased_at
        AND l.product_id IN (SELECT product_id FROM short)
    ) q
    WHERE q.quantity_milliunits > 0
    ORDER BY q.created_at DESC LIMIT 20
  ) t;
  RETURN jsonb_build_object('lines', v_lines, 'takers', v_takers);
END;
$$;

CREATE FUNCTION public.pos_purchase_void_core(p_customer uuid, p_user text, p_purchase_id text, p_reason text, p_expected_edit_count integer DEFAULT NULL::integer) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  p public.direct_purchases%ROWTYPE;
  v_op text := 'pv-' || p_purchase_id;
  v_ref text := 'DP-' || upper(left(p_purchase_id, 8));
  v_reason text := btrim(COALESCE(p_reason, ''));
  v_check jsonb;
  v_line jsonb;
  v_moves jsonb := '[]'::jsonb;
  v_avgs jsonb := '{}'::jsonb;
  v_seq int := 0;
  v_avg bigint;
  v_hand bigint;
  v_qty bigint;
  v_new bigint;
  v_paid bigint;
  v_total bigint;
  v_now timestamptz := now();
BEGIN
  IF NOT public.pos_bulk_order_is_owner(p_customer, p_user) THEN
    RAISE EXCEPTION 'Only an active owner can void a purchase.';
  END IF;
  IF char_length(v_reason) NOT BETWEEN 1 AND 240 THEN
    RAISE EXCEPTION 'A void reason of 1 to 240 characters is required.';
  END IF;
  SELECT * INTO p FROM public.direct_purchases
    WHERE customer_id = p_customer AND id = p_purchase_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase not found.'; END IF;
  IF p.status = 'VOIDED' THEN
    RETURN jsonb_build_object('ok', true, 'replay', true);
  END IF;
  IF p_expected_edit_count IS NOT NULL
     AND p.edit_count IS DISTINCT FROM p_expected_edit_count THEN
    RAISE EXCEPTION 'This purchase was changed on another device. It cannot be voided until this device has synced.';
  END IF;
  PERFORM 1 FROM public.store_inventory si
    WHERE si.customer_id = p_customer AND si.deleted_at IS NULL
      AND si.product_id IN (SELECT dl.product_id FROM public.direct_purchase_lines dl
        WHERE dl.customer_id = p_customer AND dl.purchase_id = p_purchase_id)
    ORDER BY si.product_id, si.store_id FOR UPDATE;
  v_check := public.pos_purchase_void_check(p_customer, p_purchase_id);
  PERFORM public.pos_purchase_void_refuse_short(v_check);

  FOR v_line IN SELECT x FROM jsonb_array_elements(v_check->'lines') x
    ORDER BY (x->>'product_id') COLLATE "C"
  LOOP
    v_seq := v_seq + 1;
    v_qty := (v_line->>'bought_milliunits')::bigint;
    SELECT pp.avg_cost_mm, COALESCE((SELECT SUM(si.on_hand_milliunits)
             FROM public.store_inventory si WHERE si.customer_id = p_customer
               AND si.product_id = pp.id AND si.deleted_at IS NULL), 0)
      INTO v_avg, v_hand
      FROM public.pos_products pp
     WHERE pp.customer_id = p_customer AND pp.id = v_line->>'product_id'
     FOR UPDATE OF pp;
    v_moves := v_moves || jsonb_build_object(
      'id', v_op || ':mv:' || v_seq, 'operation_id', v_op,
      'kind', 'ADJUSTMENT_OUT', 'store_id', p.store_id,
      'product_id', v_line->>'product_id', 'quantity_milliunits', v_qty,
      'occurred_at', v_now, 'created_at', v_now);
    v_new := NULL;
    IF v_avg IS NOT NULL AND v_hand > v_qty THEN
      v_new := floor((v_avg::numeric * v_hand - (v_line->>'bought_value')::numeric)
                     / (v_hand - v_qty) + 0.5)::bigint;
    END IF;
    v_avgs := v_avgs || jsonb_build_object(v_line->>'product_id', jsonb_build_object(
      'old', v_avg, 'new', CASE WHEN v_new > 0 THEN v_new ELSE v_avg END));
  END LOOP;

  PERFORM public.pos_apply_stock_operation(p_customer, v_op, jsonb_build_object(
    'stock_operation', jsonb_build_object('kind', 'ADJUSTMENT', 'status', 'POSTED',
      'store_id', p.store_id, 'source_kind', 'PURCHASE_VOID',
      'source_id', p_purchase_id, 'created_by', p_user, 'created_at', v_now,
      'posted_at', v_now, 'notes', 'Purchase void ' || v_ref),
    'stocktake_lines', '[]'::jsonb, 'stock_movements', v_moves), p_user);
  UPDATE public.stock_movements m
     SET unit_cost_mm = (v_avgs->m.product_id->>'old')::bigint
   WHERE m.customer_id = p_customer AND m.operation_id = v_op;
  UPDATE public.pos_products pp
     SET avg_cost_mm = (v_avgs->pp.id->>'new')::bigint, received_at = now()
   WHERE pp.customer_id = p_customer AND v_avgs ? pp.id
     AND pp.avg_cost_mm IS DISTINCT FROM (v_avgs->pp.id->>'new')::bigint;

  SELECT COALESCE(SUM(w.amount_minor_units), 0) INTO v_paid
    FROM public.workers_pay_entries w
   WHERE w.customer_id = p_customer
     AND ((w.kind = 'PURCHASE' AND w.source_id = p_purchase_id)
       OR (w.kind = 'PURCHASE_EDIT' AND w.source_id IN (
         SELECT r.id FROM public.purchase_revisions r
          WHERE r.customer_id = p_customer AND r.purchase_id = p_purchase_id)));
  IF v_paid <> 0 THEN
    INSERT INTO public.workers_pay_entries (customer_id, id, kind, source_id,
      amount_minor_units, note, created_by, created_at)
    VALUES (p_customer, 'wp:pvoid:' || p_purchase_id, 'PURCHASE_EDIT',
      p_purchase_id, -v_paid, 'Purchase void ' || v_ref, p_user, v_now)
    ON CONFLICT (customer_id, id) DO NOTHING;
  END IF;

  UPDATE public.direct_purchases
     SET status = 'VOIDED', void_status = 'APPROVED', void_reason = v_reason,
         void_requested_by = CASE WHEN p.void_status = 'PENDING'
           THEN p.void_requested_by ELSE p_user END,
         void_requested_at = CASE WHEN p.void_status = 'PENDING'
           THEN p.void_requested_at ELSE v_now END,
         void_decided_by = p_user, void_decided_at = v_now, received_at = now()
   WHERE customer_id = p_customer AND id = p_purchase_id;
  SELECT COALESCE(SUM((dl.quantity_milliunits * dl.unit_cost_minor_units + 500) / 1000), 0)
    INTO v_total FROM public.direct_purchase_lines dl
   WHERE dl.customer_id = p_customer AND dl.purchase_id = p_purchase_id;
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid()::text, p_customer, p_user, 'PURCHASE_VOIDED',
    'Purchase ' || v_ref || ' of ' || public.pos_format_br(v_total)
      || ' voided. Reason: ' || v_reason, v_now);
  RETURN jsonb_build_object('ok', true, 'replay', false);
END;
$$;

CREATE FUNCTION public.pos_purchase_void_decide(p_customer uuid, p_user text, p_request_id text, p_approve boolean, p_expected_edit_count integer DEFAULT NULL::integer) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE p public.direct_purchases%ROWTYPE;
BEGIN
  IF NOT public.pos_bulk_order_is_owner(p_customer, p_user) THEN
    RAISE EXCEPTION 'Only an active owner can decide a void request.';
  END IF;
  SELECT * INTO p FROM public.direct_purchases
    WHERE customer_id = p_customer AND void_request_id = p_request_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Void request not found.'; END IF;
  IF (p_approve AND p.status = 'VOIDED')
     OR (NOT p_approve AND p.void_status = 'REJECTED') THEN
    RETURN jsonb_build_object('ok', true, 'replay', true);
  END IF;
  IF p.status = 'VOIDED' OR p.void_status IS DISTINCT FROM 'PENDING' THEN
    RAISE EXCEPTION 'This void request cannot be decided again.';
  END IF;
  IF p_approve THEN
    RETURN public.pos_purchase_void_core(
      p_customer, p_user, p.id, p.void_reason, p_expected_edit_count);
  END IF;
  UPDATE public.direct_purchases
     SET void_status = 'REJECTED', void_decided_by = p_user,
         void_decided_at = now(), received_at = now()
   WHERE customer_id = p_customer AND id = p.id;
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid()::text, p_customer, p_user, 'PURCHASE_VOID_REJECTED',
    'Kept purchase DP-' || upper(left(p.id, 8)) || '. Reason given: ' || p.void_reason, now());
  RETURN jsonb_build_object('ok', true, 'replay', false);
END;
$$;

CREATE FUNCTION public.pos_purchase_void_refuse_short(p_check jsonb) RETURNS void
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO ''
    AS $$
DECLARE v_name text;
BEGIN
  SELECT x->>'product_name' INTO v_name FROM jsonb_array_elements(p_check->'lines') x
    WHERE (x->>'on_hand_milliunits')::bigint < (x->>'bought_milliunits')::bigint
    LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'This purchase can''t be voided. Some of its % is already sold.', v_name;
  END IF;
END;
$$;

CREATE FUNCTION public.pos_purchase_void_request(p_customer uuid, p_user text, p_request_id text, p_purchase_id text, p_reason text, p_requested_at timestamp with time zone) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  p public.direct_purchases%ROWTYPE;
  v_reason text := btrim(COALESCE(p_reason, ''));
BEGIN
  IF p_request_id IS NULL OR char_length(v_reason) NOT BETWEEN 1 AND 240 THEN
    RAISE EXCEPTION 'A void reason of 1 to 240 characters is required.';
  END IF;
  SELECT * INTO p FROM public.direct_purchases
    WHERE customer_id = p_customer AND id = p_purchase_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase not found.'; END IF;
  IF p.status = 'VOIDED' OR p.void_request_id = p_request_id
     OR p.void_requested_at >= p_requested_at THEN
    RETURN;
  END IF;
  UPDATE public.direct_purchases
     SET void_status = 'PENDING', void_request_id = p_request_id,
         void_reason = v_reason, void_requested_by = p_user,
         void_requested_at = p_requested_at,
         void_decided_by = NULL, void_decided_at = NULL, received_at = now()
   WHERE customer_id = p_customer AND id = p_purchase_id;
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid()::text, p_customer, p_user, 'PURCHASE_VOID_REQUESTED',
    'Asked to void purchase DP-' || upper(left(p_purchase_id, 8))
      || '. Reason: ' || v_reason, p_requested_at);
END;
$$;

CREATE FUNCTION public.pos_reactivate_device(p_registration_id uuid, p_customer_id uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_reg     public.device_registrations%rowtype;
  v_license public.licenses%rowtype;
  v_target  uuid;
begin
  select * into v_reg from public.device_registrations
    where id = p_registration_id;
  if not found then
    return jsonb_build_object('status', 'not_found');
  end if;

  select * into v_license from public.licenses
    where activation_code = v_reg.activation_code
    for update;
  -- A foreign registration is indistinguishable from a missing one.
  if not found or v_license.customer_id is distinct from p_customer_id then
    return jsonb_build_object('status', 'not_found');
  end if;
  if v_license.revoked_at is not null then
    return jsonb_build_object('status', 'license_revoked');
  end if;

  perform 1 from public.device_registrations
    where activation_code = v_reg.activation_code
      and device_fingerprint = v_reg.device_fingerprint
      and revoked_at is null;
  if found then
    return jsonb_build_object('status', 'already_active');
  end if;

  select id into v_target from public.device_registrations
    where activation_code = v_reg.activation_code
      and device_fingerprint = v_reg.device_fingerprint
      and revoked_at is not null
    order by revoked_at desc, id
    limit 1;
  update public.device_registrations
    set revoked_at = null
    where id = v_target;
  return jsonb_build_object('status', 'reactivated', 'registration_id', v_target,
    'device_fingerprint', v_reg.device_fingerprint);
end;
$$;

CREATE FUNCTION public.pos_record_credit_repayment(p_customer uuid, p_repayment jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_id text;
  v_pos_customer text;
  v_cash bigint;
  v_bank bigint;
  v_amount bigint;
  v_outstanding bigint;
  v_row record;
  v_shift_id text;
BEGIN
  IF p_repayment IS NULL OR jsonb_typeof(p_repayment) <> 'object' THEN
    RAISE EXCEPTION 'Repayment payload is missing.';
  END IF;
  PERFORM public.pos_require_feature(
    p_customer, p_repayment->>'created_by', 'pos');
  v_id := NULLIF(btrim(p_repayment->>'id'), '');
  v_pos_customer := NULLIF(btrim(p_repayment->>'customer_id'), '');
  IF v_id IS NULL OR v_pos_customer IS NULL THEN
    RAISE EXCEPTION 'Repayment requires id and customer_id.';
  END IF;
  v_cash := COALESCE((p_repayment->>'cash_minor_units')::bigint, 0);
  v_bank := COALESCE((p_repayment->>'bank_minor_units')::bigint, 0);
  v_amount := v_cash + v_bank;
  IF v_cash < 0 OR v_bank < 0 OR v_amount <= 0 THEN
    RAISE EXCEPTION 'Enter a repayment amount greater than zero.';
  END IF;

  -- Replay: the id already exists -> return the stored row untouched.
  SELECT * INTO v_row FROM public.credit_repayments r
  WHERE r.customer_id = p_customer AND r.id = v_id;
  IF FOUND THEN
    RETURN jsonb_build_object('repayment', to_jsonb(v_row), 'duplicate', true);
  END IF;

  -- Lock the customer row FIRST: the balance below is derived from this
  -- customer's sales and repayments, so serialising on the row keeps two
  -- concurrent collectors from both passing the check.
  PERFORM 1 FROM public.pos_customers pc
  WHERE pc.customer_id = p_customer
    AND pc.id = v_pos_customer
    AND pc.deleted_at IS NULL
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Customer not found.';
  END IF;

  -- The cash leg belongs to a drawer, so it needs a shift open on the cloud.
  IF v_cash <> 0 THEN
    v_shift_id := public.pos_ensure_shift(
      p_customer, NULLIF(p_repayment->>'created_by', ''), NULL);
  ELSE
    v_shift_id := NULLIF(p_repayment->>'shift_id', '');
  END IF;

  SELECT b.outstanding_minor_units INTO v_outstanding
  FROM public.pos_credit_customer_balances(p_customer) b
  WHERE b.pos_customer_id = v_pos_customer;
  v_outstanding := COALESCE(v_outstanding, 0);
  IF v_amount > v_outstanding THEN
    RAISE EXCEPTION 'Repayment exceeds the outstanding balance.';
  END IF;

  INSERT INTO public.credit_repayments
    (customer_id, id, pos_customer_id, cash_minor_units,
     bank_minor_units, note, shift_id, created_by, created_at)
  VALUES (
    p_customer, v_id, v_pos_customer, v_cash, v_bank,
    NULLIF(p_repayment->>'note', ''),
    v_shift_id,
    NULLIF(p_repayment->>'created_by', ''),
    COALESCE(NULLIF(p_repayment->>'created_at', '')::timestamptz, now()));

  RETURN jsonb_build_object('repayment', jsonb_build_object(
    'id', v_id, 'customer_id', v_pos_customer,
    'cash_minor_units', v_cash, 'bank_minor_units', v_bank,
    'note', p_repayment->>'note', 'shift_id', v_shift_id,
    'created_by', p_repayment->>'created_by',
    'created_at', COALESCE(p_repayment->>'created_at', now()::text)),
    'duplicate', false);
END;
$$;

CREATE FUNCTION public.pos_record_inventory_conflict(p_customer uuid, p_movement_id text, p_sale_id text, p_sale_item_id text, p_kind text, p_store_id text, p_product_id text, p_requested bigint, p_available bigint, p_reason_code text, p_details text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_id text := 'inventory-conflict:' || p_movement_id;
BEGIN
  INSERT INTO public.inventory_sync_conflicts (
    customer_id, id, movement_id, sale_id, sale_item_id, kind, store_id,
    product_id, requested_milliunits, available_milliunits, reason_code, details)
  VALUES (
    p_customer, v_id, p_movement_id, p_sale_id, p_sale_item_id, p_kind,
    p_store_id, p_product_id, p_requested, p_available, p_reason_code, p_details)
  ON CONFLICT (customer_id, id) DO NOTHING;
  RETURN v_id;
END;
$$;

CREATE FUNCTION public.pos_record_pickup(p_customer uuid, p_user text, p_sale_id text, p_lines jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_sale     record;
  v_item     record;
  v_line     jsonb;
  v_item_id  text;
  v_qty      bigint;
  v_ordered  bigint;
  v_used     bigint;
  v_waiting  bigint;
  v_at_wh    bigint;
  v_count    int := 0;
  v_seen     text[] := '{}';
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_user, 'pickups');
  IF p_sale_id IS NULL OR btrim(p_sale_id) = ''
     OR p_lines IS NULL OR jsonb_typeof(p_lines) <> 'array'
     OR jsonb_array_length(p_lines) = 0 THEN
    RAISE EXCEPTION 'Incomplete pickup.';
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

  FOR v_line IN SELECT * FROM jsonb_array_elements(p_lines) LOOP
    v_item_id := NULLIF(btrim(v_line->>'sale_item_id'), '');
    v_qty := COALESCE((v_line->>'quantity_milliunits')::bigint, 0);
    IF v_item_id IS NULL OR v_qty <= 0 THEN
      RAISE EXCEPTION 'Pickup line needs a sale line and positive quantity.';
    END IF;
    IF v_item_id = ANY(v_seen) THEN
      RAISE EXCEPTION 'Duplicate pickup line: %.', v_item_id;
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
    SELECT COALESCE(SUM(pk.quantity_milliunits)
                    FILTER (WHERE pk.kind = 'PICKUP'), 0)
         + COALESCE(SUM(pk.quantity_milliunits)
                    FILTER (WHERE pk.kind = 'CANCEL'), 0)
      INTO v_used
    FROM public.sale_pickups pk
    WHERE pk.customer_id = p_customer AND pk.sale_item_id = v_item_id;
    v_waiting := GREATEST(v_ordered - v_used, 0);
    v_at_wh := public.pos_pickup_at_warehouse(p_customer, v_item_id);
    v_waiting := GREATEST(v_waiting - v_at_wh, 0);
    IF v_qty > v_waiting THEN
      RAISE EXCEPTION 'Pickup exceeds the waiting quantity.';
    END IF;

    INSERT INTO public.sale_pickups
      (customer_id, id, sale_id, sale_item_id, kind, quantity_milliunits,
       refund_minor_units, created_by, created_at, received_at)
    VALUES (p_customer, gen_random_uuid()::text, p_sale_id, v_item_id,
            'PICKUP', v_qty, 0, p_user, now(), now());
    v_count := v_count + 1;
  END LOOP;

  INSERT INTO public.pos_audit_logs
    (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid(), p_customer, p_user, 'PICKUP_RECORDED',
    'Recorded ' || v_count || ' pickup line(s) for sale ' || p_sale_id || '.',
    now());
  RETURN jsonb_build_object('ok', true, 'rows', v_count);
END;
$$;

-- How the money of a void goes back: p_refund {method: CASH|BANK|BOTH,
-- cash_minor_units, bank_name, voided_at}. The amount is always worked out here.
-- Without a method it goes back the way it was paid.
CREATE FUNCTION public.pos_refund_for_void(p_customer uuid, p_user text, p_sale_id text, p_refund jsonb) RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_sale public.sales%ROWTYPE;
  v_method text := upper(NULLIF(p_refund->>'method', ''));
  v_money record;
  v_cash bigint;
  v_bank bigint;
  v_bank_name text;
  v_shift text;
BEGIN
  SELECT * INTO v_sale FROM public.sales s
  WHERE s.customer_id = p_customer AND s.id = p_sale_id
    AND s.status = 'COMPLETED' FOR UPDATE;
  IF NOT FOUND THEN
    RETURN 0;
  END IF;
  -- Serialise against concurrent repayments for this customer.
  PERFORM 1 FROM public.pos_customers pc
  WHERE pc.customer_id = p_customer AND pc.id = v_sale.credit_customer_id
  FOR UPDATE;
  SELECT * INTO v_money FROM public.pos_void_money(p_customer, p_sale_id);
  IF v_money.repaid > 0 AND v_money.total > 0 AND p_refund IS NULL THEN
    RAISE EXCEPTION 'REFUND_REQUIRED: %', v_money.total;
  END IF;
  IF v_method IS NOT NULL AND v_method NOT IN ('CASH', 'BANK', 'BOTH') THEN
    RAISE EXCEPTION 'Choose how to give the money back.';
  END IF;
  v_cash := CASE v_method
    WHEN 'CASH' THEN v_money.total
    WHEN 'BANK' THEN 0
    WHEN 'BOTH' THEN LEAST(GREATEST(COALESCE((p_refund->>'cash_minor_units')::bigint, 0), 0), v_money.total)
    ELSE v_money.cash END;
  v_bank := v_money.total - v_cash;
  IF v_bank > 0 THEN
    v_bank_name := public.pos_bank_name('BANK', CASE WHEN v_method IS NULL
      THEN (SELECT sp.bank_name FROM public.sale_payments sp
        WHERE sp.customer_id = p_customer AND sp.sale_id = p_sale_id
          AND sp.method = 'BANK' ORDER BY sp.id LIMIT 1)
      ELSE p_refund->>'bank_name' END);
  END IF;
  -- The void that follows books itself on the open shift.
  IF v_cash > 0 OR v_money.account > 0 THEN
    v_shift := public.pos_ensure_shift(p_customer, p_user, NULL);
  END IF;
  UPDATE public.sales
     SET refund_cash_minor_units = v_cash, refund_bank_minor_units = v_bank,
         refund_bank_name = v_bank_name
   WHERE customer_id = p_customer AND id = p_sale_id;
  PERFORM public.pos_account_refund(p_customer, p_user, 'refund:' || p_sale_id,
    v_sale.credit_customer_id, v_money.account, v_bank, 'Refund for voided sale',
    v_shift, public.pos_void_time(p_refund, v_sale.created_at));
  RETURN v_money.total;
END;
$$;

-- A device that voided without a connection tells when it gave the money back.
CREATE FUNCTION public.pos_void_time(p_refund jsonb, p_sold timestamp with time zone) RETURNS timestamp with time zone
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  SELECT LEAST(GREATEST(COALESCE(
    public.pos_clamp_business_time(p_refund->>'voided_at'), now()), p_sold), now());
$$;

-- Charges the customer's account with money they got back, so what they owe
-- stays right. The drawer does not count these rows ('refund:').
CREATE FUNCTION public.pos_account_refund(p_customer uuid, p_user text, p_id text, p_buyer text, p_amount bigint, p_bank bigint, p_note text, p_shift text, p_at timestamp with time zone) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  IF p_amount <= 0 OR COALESCE(p_buyer, '') = '' THEN
    RETURN;
  END IF;
  INSERT INTO public.credit_repayments
    (customer_id, id, pos_customer_id, cash_minor_units, bank_minor_units,
     note, shift_id, created_by, created_at)
  VALUES (p_customer, p_id, p_buyer, LEAST(p_bank, p_amount) - p_amount,
          -LEAST(p_bank, p_amount), p_note, p_shift, p_user, p_at)
  ON CONFLICT (customer_id, id) DO NOTHING;
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details)
  VALUES (gen_random_uuid()::text, p_customer, p_user, 'CREDIT_REFUND',
          p_note || ': ' || p_amount || ' (minor units) on the account.');
END;
$$;

CREATE FUNCTION public.pos_merge_sale_list_item(p_customer uuid, p_id text, p_payload jsonb) RETURNS jsonb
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
  v_given := CASE
    WHEN v_old.updated_at < v_at AND NOT p_payload ? 'sale_edit_id'
      THEN COALESCE((v_new->>'taken_qty')::bigint, 0)
    ELSE GREATEST(v_old.taken_qty, COALESCE((v_new->>'taken_qty')::bigint, 0)) END;
  IF v_sale IS NOT NULL AND v_line IS NOT NULL AND NOT v_known THEN
    -- The sale does not hold this item any more: only what was given stays.
    RETURN v_new || jsonb_build_object(
      'sale_item_id', NULL, 'taken_qty', v_given,
      'requested_qty', CASE WHEN v_given > 0 THEN v_given
        ELSE COALESCE(v_old.requested_qty, (v_new->>'requested_qty')::bigint) END,
      'updated_at', GREATEST(v_at, v_old.updated_at + interval '1 microsecond'),
      'deleted_at', CASE WHEN v_given = 0
        THEN COALESCE(NULLIF(v_new->>'deleted_at', '')::timestamptz, now()) END);
  END IF;
  IF v_sale IS NULL OR v_later OR v_old.id IS NULL
     OR COALESCE(v_old.pickup_milliunits, 0) > 0 THEN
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
    'taken_qty', v_given,
    'requested_qty', GREATEST(v_asked, v_given),
    'updated_at', GREATEST(v_at, v_old.updated_at + interval '1 microsecond'));
END;
$$;

CREATE FUNCTION public.pos_fit_sale_list(p_customer uuid, p_list text) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  -- A list says what its lines say; one without lines left is gone.
  UPDATE public.picklists l SET
    status = COALESCE(i.status, l.status),
    deleted_at = CASE WHEN i.live = 0 THEN now() END,
    updated_at = GREATEST(now(), l.updated_at + interval '1 microsecond')
  FROM (SELECT count(*) FILTER (WHERE deleted_at IS NULL) AS live,
          CASE
            WHEN bool_and(taken_qty >= requested_qty)
              FILTER (WHERE deleted_at IS NULL) THEN 'COMPLETED'
            WHEN bool_or(taken_qty > 0)
              FILTER (WHERE deleted_at IS NULL) THEN 'PARTIAL'
            WHEN bool_or(deleted_at IS NULL) THEN 'PENDING' END AS status
        FROM public.picklist_items
        WHERE customer_id = p_customer AND picklist_id = p_list
        HAVING count(*) > 0) i
  WHERE l.customer_id = p_customer AND l.id = p_list AND l.deleted_at IS NULL
    AND (l.status IS DISTINCT FROM i.status OR i.live = 0)
    AND EXISTS (SELECT 1 FROM public.sales s
      WHERE s.customer_id = p_customer AND s.id = l.sale_id);
$$;

CREATE FUNCTION public.pos_fit_sale_lines(p_customer uuid, p_sale text, p_line text DEFAULT NULL) RETURNS void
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
           CASE WHEN g.small THEN (b.qty + 999) / 1000 ELSE a.qty END AS qty,
           CASE WHEN g.small THEN g.unit ELSE a.unit END AS unit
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
    v_left := v_line.qty;
    FOR v_row IN
      SELECT pi.id, pi.picklist_id, pi.requested_qty, pi.taken_qty, pi.unit, o.open,
             count(*) FILTER (WHERE o.open) OVER () AS opens,
             sum(pi.taken_qty) OVER () AS given,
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
        v_left := GREATEST(v_line.qty - v_row.given, 0);
      END IF;
      v_want := CASE WHEN v_row.nr = v_row.opens THEN v_left
        ELSE LEAST(v_left, GREATEST(v_row.requested_qty - v_row.taken_qty, 0)) END;
      v_left := v_left - v_want;
      CONTINUE WHEN v_row.taken_qty + v_want = v_row.requested_qty
        AND COALESCE(v_row.unit, '') = COALESCE(v_line.unit, v_row.unit, '');
      UPDATE public.picklist_items SET
        requested_qty = CASE WHEN v_row.taken_qty + v_want > 0
          THEN v_row.taken_qty + v_want ELSE requested_qty END,
        unit = COALESCE(v_line.unit, unit),
        unit_price_minor_units = v_line.price,
        line_total_minor_units = v_line.total,
        deleted_at = CASE WHEN v_row.taken_qty + v_want = 0 THEN now() END,
        updated_at = GREATEST(now(), updated_at + interval '1 microsecond')
      WHERE customer_id = p_customer AND id = v_row.id;
      PERFORM public.pos_fit_sale_list(p_customer, v_row.picklist_id);
    END LOOP;
  END LOOP;
END;
$$;

CREATE FUNCTION public.pos_warehouse_ask(p_customer uuid, p_sale_item_id text, p_qty bigint, OUT qty integer, OUT unit text, OUT total bigint) RETURNS record
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  -- What a list asks for p_qty of a sale line: the sold unit when it is a whole
  -- number of them, otherwise the smallest unit. Half a carton is never "1 carton".
  SELECT GREATEST(1, CASE WHEN x.whole THEN p_qty / x.factor ELSE (p_qty + 999) / 1000 END)::integer,
         CASE WHEN x.whole THEN NULLIF(btrim(substr(x.quantity_text,
                NULLIF(strpos(x.quantity_text, ' '), 0))), '')
              ELSE public.pos_pack_smallest_unit(x.unit, x.pack_units_json) END,
         round(x.price::numeric * p_qty / x.factor)::bigint
  FROM (SELECT si.quantity_text, si.unit_price_snapshot_minor_units AS price,
               p.unit, p.pack_units_json,
               COALESCE(si.unit_factor_milliunits, 1000) AS factor,
               p_qty % COALESCE(si.unit_factor_milliunits, 1000) = 0 AS whole
        FROM public.sale_items si
        LEFT JOIN public.pos_products p
          ON p.customer_id = si.customer_id AND p.id = si.product_id
        WHERE si.customer_id = p_customer AND si.id = p_sale_item_id) x;
$$;

CREATE FUNCTION public.pos_take_off_warehouse(p_customer uuid, p_sale_item_id text, p_qty bigint) RETURNS bigint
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
    SELECT pi.id, pi.picklist_id, pi.taken_qty, pi.requested_qty, pi.pickup_milliunits,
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
    -- gets smaller by whole pieces of it only.
    CONTINUE WHEN v_row.taken_qty > 0 AND v_take < v_row.untaken
      AND v_take * v_row.requested_qty % v_row.pickup_milliunits <> 0;
    UPDATE public.picklist_items pi SET
      pickup_milliunits = v_row.pickup_milliunits - v_take,
      requested_qty = CASE WHEN v_row.taken_qty > 0 AND v_take = v_row.untaken THEN v_row.taken_qty
        WHEN v_row.taken_qty > 0
          THEN v_row.requested_qty - v_take * v_row.requested_qty / v_row.pickup_milliunits
        WHEN v_take < v_row.untaken THEN a.qty ELSE pi.requested_qty END,
      unit = CASE WHEN v_row.taken_qty = 0 AND v_take < v_row.untaken
        THEN a.unit ELSE pi.unit END,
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

CREATE FUNCTION public.pos_refuse_with_sale_edit(p_customer uuid, p_payload jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  IF p_payload ? 'sale_edit_id' AND EXISTS (
    SELECT 1 FROM public.sync_mirror
    WHERE customer_id = p_customer AND entity_type = 'sale_edit'
      AND entity_id = p_payload->>'sale_edit_id' AND apply_status = 'REJECTED') THEN
    RAISE EXCEPTION 'The change of this sale was refused.';
  END IF;
END;
$$;

CREATE FUNCTION public.pos_register_day(p_customer uuid, p_day date) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT public.pos_register_days(p_customer, p_day, p_day)->0;
$$;

CREATE FUNCTION public.pos_register_days(p_customer uuid, p_start date, p_end date) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_from timestamptz := p_start::timestamp AT TIME ZONE 'Africa/Addis_Ababa';
  v_to timestamptz := (p_end + 1)::timestamp AT TIME ZONE 'Africa/Addis_Ababa';
  v_opening bigint := public.pos_register_drawer_at(p_customer, v_from);
BEGIN
  RETURN (WITH days AS (
    SELECT gs::date AS day
    FROM generate_series(p_start, p_end, interval '1 day') gs
  ), moves AS (
    SELECT (m.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date AS day,
      SUM(m.cash) AS moved,
      SUM(m.cash) FILTER (WHERE m.kind = 'SALE') AS cash_sales,
      SUM(m.bank) FILTER (WHERE m.kind = 'SALE') AS bank_sales,
      SUM(m.cash) FILTER (WHERE m.kind = 'REPAID') AS repaid,
      -SUM(m.cash) FILTER (WHERE m.kind IN ('VOID', 'RETURN')) AS void_refunds,
      -SUM(m.cash) FILTER (WHERE m.kind IN ('CANCEL', 'FAKTUR')) AS cash_refunds,
      -SUM(m.bank) FILTER (WHERE m.kind IN ('VOID', 'RETURN', 'CANCEL', 'FAKTUR')) AS bank_refunds,
      -SUM(m.cash) FILTER (WHERE m.kind = 'WORKERS') AS workers,
      SUM(m.cash) FILTER (WHERE m.kind = 'DEPOSIT') AS credits,
      COUNT(*) FILTER (WHERE m.kind = 'DEPOSIT') AS credits_n,
      -SUM(m.cash) FILTER (WHERE m.kind = 'OUT') AS debits,
      COUNT(*) FILTER (WHERE m.kind = 'OUT') AS debits_n,
      COUNT(*) FILTER (WHERE m.kind = 'VOID') AS voided_n
    FROM public.pos_drawer_moves m
    WHERE m.customer_id = p_customer
      AND m.created_at >= v_from AND m.created_at < v_to
    GROUP BY 1
  ), sold AS (
    SELECT (s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date AS day,
      COUNT(*) AS n
    FROM public.sales s
    WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'
      AND s.payment_method <> 'LOAN'
      AND NOT EXISTS (SELECT 1 FROM public.pos_users u
        WHERE u.customer_id = s.customer_id AND u.id = s.cashier_id AND u.is_demo)
      AND s.created_at >= v_from AND s.created_at < v_to
    GROUP BY 1
  ), balance AS (
    SELECT d.day, COALESCE(m.moved, 0) AS moved,
      v_opening + SUM(COALESCE(m.moved, 0)) OVER (ORDER BY d.day) AS drawer_end
    FROM days d LEFT JOIN moves m USING (day)
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'day', x.day,
    'drawer_start', x.drawer_end - x.moved,
    'drawer_end', x.drawer_end,
    'cash_sales', COALESCE(m.cash_sales, 0),
    'bank_sales', COALESCE(m.bank_sales, 0),
    'credit_repayments_cash', COALESCE(m.repaid, 0),
    -- Voided sales and returned items.
    'void_refunds_cash', COALESCE(m.void_refunds, 0),
    'workers_paid', COALESCE(m.workers, 0),
    'credits_in', COALESCE(m.credits, 0),
    'debits_out', COALESCE(m.debits, 0),
    -- Goods still to pick up and fakturs.
    'cash_refunds', COALESCE(m.cash_refunds, 0),
    -- Every refund by bank; it does not touch the drawer.
    'bank_refunds', COALESCE(m.bank_refunds, 0),
    'cash_payment_changes', 0,
    'sales_count', COALESCE(sold.n, 0),
    'credits_count', COALESCE(m.credits_n, 0),
    'debits_count', COALESCE(m.debits_n, 0),
    'voided_count', COALESCE(m.voided_n, 0)) ORDER BY x.day), '[]'::jsonb)
  FROM balance x
  LEFT JOIN sold USING (day) LEFT JOIN moves m USING (day));
END;
$$;

CREATE FUNCTION public.pos_register_drawer_at(p_customer uuid, p_bound timestamp with time zone) RETURNS bigint
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT COALESCE(
    (SELECT opening_cash_minor_units FROM public.shifts
      WHERE customer_id = p_customer
      ORDER BY opened_at NULLS LAST, id
      LIMIT 1), 0)
  + COALESCE((SELECT SUM(cash) FROM public.pos_drawer_moves
      WHERE customer_id = p_customer AND created_at < p_bound), 0)::bigint;
$$;

CREATE FUNCTION public.pos_reject_void(p_customer uuid, p_user text, p_request_id text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.pos_users
    WHERE customer_id = p_customer AND id = p_user
      AND role = 'OWNER' AND active = true AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Void requires owner authorization.';
  END IF;

  UPDATE public.void_requests
  SET status = 'REJECTED', decided_by = p_user, decided_at = now()
  WHERE customer_id = p_customer AND id = p_request_id AND status = 'PENDING';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Void request not found or already decided.';
  END IF;
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid(), p_customer, p_user, 'VOID_REJECTED',
    'Request ' || p_request_id || ' rejected.', now());
END;
$$;

CREATE FUNCTION public.pos_remove_fixed_customers() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  DELETE FROM public.pos_customers WHERE customer_id = OLD.id AND id = 'giveaway';
  RETURN OLD;
END;
$$;

CREATE FUNCTION public.pos_replace_product_images(p_customer uuid, p_product_id text, p_actor_id text, p_images jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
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
$_$;

CREATE FUNCTION public.pos_report_bulk_orders(p_customer uuid, p_start timestamp with time zone, p_end timestamp with time zone) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  WITH o AS MATERIALIZED (
    SELECT checked_at, body, totals,
      (totals->>'items_total')::bigint AS items,
      (totals->>'workers_total')::bigint AS workers,
      (totals->>'workers_paid')::bigint AS workers_paid,
      (totals->>'paid')::bigint AS paid,
      (totals->>'balance')::bigint AS balance
    FROM public.pos_bulk_orders_full
    WHERE customer_id = p_customer
      AND checked_at >= p_start AND checked_at < p_end)
  SELECT jsonb_build_object(
    'order_count', COUNT(*),
    'items_total_minor_units', COALESCE(SUM(items), 0),
    'workers_paid_minor_units', COALESCE(SUM(workers_paid), 0),
    'unpaid_balance_minor_units', COALESCE(SUM(balance), 0),
    'orders', COALESCE(jsonb_agg(body || jsonb_build_object(
      'totals', totals,
      'items_total_minor_units', items,
      'workers_total_minor_units', workers,
      'paid_minor_units', paid,
      'balance_minor_units', balance) ORDER BY checked_at DESC), '[]'::jsonb))
  FROM o;
$$;

CREATE FUNCTION public.pos_report_inventory_value(p_customer uuid, p_user text, p_store_id text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_out jsonb;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_user, 'reports');
  PERFORM public.pos_require_feature(p_customer, p_user, 'cost_profit');

  SELECT jsonb_build_object(
           'total_value_minor',
             COALESCE(SUM(
               CASE WHEN pp.avg_cost_mm IS NULL THEN 0
                    ELSE public.pos_cost_value_minor(
                           si.on_hand_milliunits, pp.avg_cost_mm) END), 0),
           'item_count', COUNT(*),
           'missing_cost_items',
             COUNT(*) FILTER (WHERE pp.avg_cost_mm IS NULL)
         )
    INTO v_out
    FROM public.store_inventory si
    JOIN public.pos_products pp
      ON pp.customer_id = si.customer_id AND pp.id = si.product_id
    WHERE si.customer_id = p_customer
      AND si.deleted_at IS NULL
      AND (p_store_id IS NULL OR si.store_id = p_store_id);

  RETURN COALESCE(v_out, jsonb_build_object(
    'total_value_minor', 0, 'item_count', 0, 'missing_cost_items', 0));
END;
$$;

CREATE FUNCTION public.pos_report_item_profit(p_customer uuid, p_user text, p_start timestamp with time zone, p_end timestamp with time zone, p_limit integer DEFAULT 50, p_sort text DEFAULT 'revenue'::text, p_product_id text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_out jsonb;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_user, 'reports');
  PERFORM public.pos_require_feature(p_customer, p_user, 'cost_profit');

  WITH revenue AS (
    SELECT r.product_id,
           r.product_name,
           r.occurred_at,
           r.qty_milli,
           r.revenue_minor,
           r.cost_minor,
           r.has_cost,
           r.tracked
    FROM public.pos_report_sale_revenue_lines(
           p_customer, p_start, p_end, p_product_id) r
  ),
  items AS (
    SELECT product_id,
           (array_agg(product_name ORDER BY occurred_at DESC))[1]
             AS product_name,
           COALESCE(SUM(qty_milli), 0) AS qty_milliunits,
           COALESCE(SUM(revenue_minor), 0) AS revenue,
           COALESCE(SUM(cost_minor) FILTER (WHERE tracked AND has_cost),
                    0) AS cost,
           COALESCE(SUM(CASE WHEN tracked AND has_cost
                             THEN revenue_minor - cost_minor ELSE 0 END),
                    0) AS profit,
           COALESCE(SUM(CASE WHEN tracked AND has_cost
                             THEN revenue_minor ELSE 0 END), 0) AS costed,
           COUNT(*) FILTER (WHERE tracked AND has_cost) AS costed_lines
    FROM revenue
    GROUP BY product_id
  )
  SELECT COALESCE(jsonb_agg(item), '[]'::jsonb)
    INTO v_out
  FROM (
    SELECT jsonb_build_object(
             'product_id', i.product_id,
             'product_name', i.product_name,
             'qty_milliunits', i.qty_milliunits,
             'revenue_minor', i.revenue,
             'cost_minor', CASE WHEN i.costed_lines > 0
                                THEN to_jsonb(i.cost) END,
             'profit_minor', CASE WHEN i.costed_lines > 0
                                  THEN to_jsonb(i.profit) END,
             'margin_basis_points', CASE WHEN i.costed_lines > 0
                                          AND i.costed > 0
                                         THEN to_jsonb(round(i.profit::numeric
                                                * 10000 / i.costed)::bigint) END
           ) AS item,
           i.product_id,
           i.qty_milliunits,
           i.revenue,
           i.profit,
           i.product_name
    FROM items i
    ORDER BY
      CASE WHEN p_sort = 'name' THEN lower(i.product_name) END ASC NULLS LAST,
      CASE WHEN p_sort = 'quantity' THEN i.qty_milliunits END DESC NULLS LAST,
      CASE WHEN p_sort = 'profit' THEN i.profit END DESC NULLS LAST,
      CASE WHEN p_sort IS NULL OR p_sort NOT IN ('name', 'quantity', 'profit')
           THEN i.revenue END DESC NULLS LAST,
      i.product_id ASC
    LIMIT GREATEST(COALESCE(p_limit, 50), 0)
  ) ordered;

  RETURN COALESCE(v_out, '[]'::jsonb);
END;
$$;

CREATE FUNCTION public.pos_report_profit_by_day(p_customer uuid, p_user text, p_start timestamp with time zone, p_end timestamp with time zone, p_product_id text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_started timestamp with time zone;
  v_out     jsonb;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_user, 'reports');
  PERFORM public.pos_require_feature(p_customer, p_user, 'cost_profit');

  SELECT started_at INTO v_started FROM public.pos_cost_tracking LIMIT 1;

  WITH revenue AS (
    SELECT ((r.occurred_at AT TIME ZONE 'Africa/Addis_Ababa')::date)::text
             AS day,
           r.sale_id,
           r.revenue_minor,
           r.cost_minor,
           r.has_cost,
           r.tracked
    FROM public.pos_report_sale_revenue_lines(
           p_customer, p_start, p_end, p_product_id) r
  ),
  revenue_day AS (
    SELECT day,
           count(DISTINCT sale_id) AS sales_count,
           COALESCE(SUM(revenue_minor), 0) AS revenue,
           COALESCE(SUM(cost_minor) FILTER (WHERE tracked AND has_cost),
                    0) AS cost,
           COALESCE(SUM(CASE WHEN tracked AND has_cost
                             THEN revenue_minor - cost_minor ELSE 0 END),
                    0) AS gross,
           COALESCE(SUM(CASE WHEN tracked AND has_cost
                             THEN revenue_minor ELSE 0 END), 0) AS costed
    FROM revenue
    GROUP BY day
  ),
  loss_day AS (
    SELECT l.day, COALESCE(SUM(l.loss_minor), 0) AS loss
    FROM public.pos_report_stock_loss_totals(
           p_customer, p_start, p_end, p_product_id) l
    GROUP BY l.day
  ),
  days AS (
    SELECT day FROM revenue_day
    UNION
    SELECT day FROM loss_day
  )
  SELECT jsonb_agg(
           jsonb_build_object(
             'day', d.day,
             'revenue_minor', COALESCE(rd.revenue, 0),
             'cost_minor',
               CASE WHEN day_tracked THEN to_jsonb(COALESCE(rd.cost, 0)) END,
             'gross_profit_minor',
               CASE WHEN day_tracked THEN to_jsonb(COALESCE(rd.gross, 0)) END,
             'stock_loss_minor', COALESCE(ld.loss, 0),
             'net_profit_minor',
               CASE WHEN day_tracked
                    THEN to_jsonb(COALESCE(rd.gross, 0)
                                  - COALESCE(ld.loss, 0)) END,
             'margin_basis_points',
               CASE WHEN day_tracked AND COALESCE(rd.costed, 0) > 0
                    THEN to_jsonb(round(COALESCE(rd.gross, 0)::numeric * 10000
                                        / rd.costed)::bigint) END,
             'sales_count', COALESCE(rd.sales_count, 0)
           )
           ORDER BY d.day
         )
    INTO v_out
    FROM days d
    LEFT JOIN revenue_day rd ON rd.day = d.day
    LEFT JOIN loss_day ld ON ld.day = d.day
    CROSS JOIN LATERAL (
      SELECT v_started IS NOT NULL
             AND ((d.day::date + 1)::timestamp
                  AT TIME ZONE 'Africa/Addis_Ababa') > v_started
             AS day_tracked
    ) t;

  RETURN COALESCE(v_out, '[]'::jsonb);
END;
$$;

CREATE FUNCTION public.pos_report_profit_summary(p_customer uuid, p_user text, p_start timestamp with time zone, p_end timestamp with time zone, p_product_id text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_started  timestamp with time zone;
  v_tracked  boolean;
  v_sales    bigint := 0;
  v_revenue  bigint := 0;
  v_cost     bigint := 0;
  v_gross    bigint := 0;
  v_costed   bigint := 0;
  v_missing  bigint := 0;
  v_loss     bigint := 0;
  v_giveaway bigint := 0;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_user, 'reports');
  PERFORM public.pos_require_feature(p_customer, p_user, 'cost_profit');

  SELECT started_at INTO v_started FROM public.pos_cost_tracking LIMIT 1;
  v_tracked := v_started IS NOT NULL AND p_end > v_started;

  SELECT count(DISTINCT r.sale_id),
         COALESCE(SUM(r.revenue_minor), 0),
         COALESCE(SUM(r.cost_minor) FILTER (WHERE r.tracked AND r.has_cost), 0),
         COALESCE(SUM(CASE WHEN r.tracked AND r.has_cost
                           THEN r.revenue_minor - r.cost_minor ELSE 0 END), 0),
         COALESCE(SUM(CASE WHEN r.tracked AND r.has_cost
                           THEN r.revenue_minor ELSE 0 END), 0),
         COALESCE(COUNT(*) FILTER (WHERE r.tracked AND NOT r.has_cost), 0)
    INTO v_sales, v_revenue, v_cost, v_gross, v_costed, v_missing
    FROM public.pos_report_sale_revenue_lines(
           p_customer, p_start, p_end, p_product_id) r;

  SELECT COALESCE(SUM(r.cost_minor),0) INTO v_giveaway
    FROM public.pos_report_sale_revenue_lines(p_customer,p_start,p_end,p_product_id) r
    JOIN public.sales s ON s.customer_id=p_customer AND s.id=r.sale_id
    WHERE s.customer_id IS NOT NULL AND s.credit_customer_id='giveaway'
      AND r.tracked AND r.has_cost;

  SELECT COALESCE(SUM(l.loss_minor), 0) INTO v_loss
    FROM public.pos_report_stock_loss_totals(
           p_customer, p_start, p_end, p_product_id) l;

  RETURN jsonb_build_object(
    'revenue_minor', v_revenue,
    'cost_minor', CASE WHEN v_tracked THEN to_jsonb(v_cost - v_giveaway) END,
    'giveaway_cost_minor', v_giveaway,
    'gross_profit_minor', CASE WHEN v_tracked THEN to_jsonb(v_gross + v_giveaway) END,
    'stock_loss_minor', v_loss,
    'net_profit_minor',
      CASE WHEN v_tracked THEN to_jsonb(v_gross - v_loss) END,
    'margin_basis_points',
      CASE WHEN v_tracked AND v_costed > 0
           THEN to_jsonb(round(v_gross::numeric * 10000 / v_costed)::bigint)
      END,
    'sales_count', v_sales,
    'missing_cost_lines', CASE WHEN v_tracked THEN v_missing ELSE 0 END,
    'tracking_started_at', to_jsonb(v_started)
  );
END;
$$;

CREATE FUNCTION public.pos_report_sale_revenue_lines(p_customer uuid, p_start timestamp with time zone, p_end timestamp with time zone, p_product_id text DEFAULT NULL::text) RETURNS TABLE(sale_id text, sale_item_id text, product_id text, product_name text, occurred_at timestamp with time zone, qty_milli bigint, revenue_minor bigint, cost_minor bigint, has_cost boolean, tracked boolean)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  WITH source_lines AS (
    SELECT s.id                            AS sale_id,
           si.id                           AS sale_item_id,
           si.product_id                   AS product_id,
           si.product_name_snapshot        AS product_name,
           s.created_at                    AS occurred_at,
           s.discount_minor_units          AS header_discount,
           si.line_total_minor_units       AS line_total,
           CASE
             WHEN si.billing_quantity_milliunits IS NULL THEN 0
             WHEN COALESCE(si.unit_factor_milliunits, 1000) IN (0, 1000)
               THEN si.billing_quantity_milliunits
             ELSE (si.billing_quantity_milliunits
                   * si.unit_factor_milliunits + 500) / 1000
           END                             AS qty_milli,
           si.unit_cost_mm                 AS unit_cost_mm
    FROM public.sales s
    JOIN public.sale_items si
      ON si.customer_id = s.customer_id AND si.sale_id = s.id
    WHERE s.customer_id = p_customer
      AND s.status = 'COMPLETED'
      AND s.created_at >= p_start
      AND s.created_at < p_end
      AND NOT EXISTS (
        SELECT 1 FROM public.pos_users d
        WHERE d.customer_id = s.customer_id
          AND d.id = s.cashier_id
          AND d.is_demo
      )
  ),
  cancels AS (
    SELECT pk.sale_item_id,
           SUM(pk.quantity_milliunits)::bigint AS cancel_qty,
           SUM(pk.refund_minor_units)::bigint   AS refund_minor
    FROM public.sale_pickups pk
    JOIN public.sales s
      ON s.customer_id = pk.customer_id AND s.id = pk.sale_id
    WHERE pk.customer_id = p_customer
      AND pk.kind = 'CANCEL'
      AND s.status = 'COMPLETED'
      AND s.created_at >= p_start
      AND s.created_at < p_end
      AND NOT EXISTS (
        SELECT 1 FROM public.pos_users d
        WHERE d.customer_id = s.customer_id
          AND d.id = s.cashier_id
          AND d.is_demo
      )
    GROUP BY pk.sale_item_id
  ),
  sale_totals AS (
    SELECT l.sale_id, SUM(l.line_total) AS sale_total
    FROM source_lines l
    GROUP BY l.sale_id
  ),
  shares AS (
    SELECT l.sale_id,
           l.sale_item_id,
           l.product_id,
           l.product_name,
           l.occurred_at,
           l.qty_milli,
           l.unit_cost_mm,
           l.line_total,
           l.header_discount,
           t.sale_total,
           CASE WHEN t.sale_total > 0
             THEN floor(l.line_total::numeric * l.header_discount
                        / t.sale_total)::bigint
             ELSE 0 END AS base_share,
           CASE WHEN t.sale_total > 0
             THEN (l.line_total::numeric * l.header_discount)
                  - floor(l.line_total::numeric * l.header_discount
                          / t.sale_total) * t.sale_total
             ELSE 0 END AS remainder
    FROM source_lines l
    JOIN sale_totals t ON t.sale_id = l.sale_id
  ),
  ranked AS (
    SELECT s.*,
           row_number() OVER (
             PARTITION BY s.sale_id
             ORDER BY s.remainder DESC, s.sale_item_id ASC
           ) AS line_rank,
           s.header_discount
             - SUM(s.base_share) OVER (PARTITION BY s.sale_id) AS leftover
    FROM shares s
  ),
  allocated AS (
    SELECT r.sale_id,
           r.sale_item_id,
           r.product_id,
           r.product_name,
           r.occurred_at,
           r.qty_milli,
           r.unit_cost_mm,
           r.line_total,
           CASE WHEN r.sale_total > 0
             THEN r.base_share
                  + CASE WHEN r.line_rank <= r.leftover THEN 1 ELSE 0 END
             ELSE CASE WHEN r.line_rank = 1 THEN r.header_discount ELSE 0 END
           END AS discount_share
    FROM ranked r
  )
  SELECT a.sale_id,
         a.sale_item_id,
         a.product_id,
         a.product_name,
         a.occurred_at,
         a.qty_milli - COALESCE(c.cancel_qty, 0) AS qty_milli,
         a.line_total - a.discount_share - COALESCE(c.refund_minor, 0)
           AS revenue_minor,
         CASE WHEN a.unit_cost_mm IS NULL THEN 0
              ELSE public.pos_cost_value_minor(a.qty_milli, a.unit_cost_mm)
                   - public.pos_cost_value_minor(
                       COALESCE(c.cancel_qty, 0), a.unit_cost_mm) END
           AS cost_minor,
         a.unit_cost_mm IS NOT NULL AS has_cost,
         COALESCE(tk.started_at, 'infinity'::timestamp with time zone)
           <= a.occurred_at AS tracked
  FROM allocated a
  LEFT JOIN cancels c ON c.sale_item_id = a.sale_item_id
  CROSS JOIN LATERAL (
    SELECT started_at FROM public.pos_cost_tracking LIMIT 1
  ) tk
  WHERE p_product_id IS NULL OR a.product_id = p_product_id
  -- A checked bulk order's live lines are revenue on the day it was
  -- checked. qty_milli uses the same smallest-unit convention as the sale
  -- branch; workers' price never enters revenue or cost.
  UNION ALL
  SELECT o.id,
         l.id,
         l.product_id,
         l.product_name_snapshot,
         o.checked_at,
         public.pos_billed_to_smallest(
           l.quantity_milliunits - l.cancelled_milliunits,
           l.unit_factor_milliunits) AS qty_milli,
         ((l.quantity_milliunits - l.cancelled_milliunits)
          * l.unit_price_minor_units + 500) / 1000 AS revenue_minor,
         CASE WHEN l.unit_cost_mm IS NULL THEN 0
              ELSE public.pos_cost_value_minor(
                public.pos_billed_to_smallest(
                  l.quantity_milliunits - l.cancelled_milliunits,
                  l.unit_factor_milliunits),
                l.unit_cost_mm) END AS cost_minor,
         l.unit_cost_mm IS NOT NULL AS has_cost,
         COALESCE(tk.started_at, 'infinity'::timestamp with time zone)
           <= o.checked_at AS tracked
  FROM public.bulk_orders o
  JOIN public.bulk_order_lines l
    ON l.customer_id = o.customer_id AND l.order_id = o.id
  CROSS JOIN LATERAL (
    SELECT started_at FROM public.pos_cost_tracking LIMIT 1
  ) tk
  WHERE o.customer_id = p_customer
    AND o.checked_at IS NOT NULL
    AND o.checked_at >= p_start
    AND o.checked_at < p_end
    AND l.deleted_at IS NULL
    AND l.quantity_milliunits > l.cancelled_milliunits
    AND (p_product_id IS NULL OR l.product_id = p_product_id)
    AND NOT EXISTS (
      SELECT 1 FROM public.pos_users d
      WHERE d.customer_id = o.customer_id
        AND d.id = o.created_by
        AND d.is_demo
    );
$$;

CREATE FUNCTION public.pos_report_stock_loss_totals(p_customer uuid, p_start timestamp with time zone, p_end timestamp with time zone, p_product_id text DEFAULT NULL::text) RETURNS TABLE(day text, product_id text, product_name text, qty_milliunits bigint, loss_minor bigint, movement_count bigint)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT ((m.occurred_at AT TIME ZONE 'Africa/Addis_Ababa')::date)::text AS day,
         m.product_id,
         COALESCE(p.name, m.product_id) AS product_name,
         SUM(m.quantity_milliunits)::bigint AS qty_milliunits,
         SUM(public.pos_cost_value_minor(m.quantity_milliunits,
                                         m.unit_cost_mm))::bigint
           AS loss_minor,
         COUNT(*)::bigint AS movement_count
  FROM public.stock_movements m
  JOIN public.stock_operations o
    ON o.customer_id = m.customer_id AND o.id = m.operation_id
  LEFT JOIN public.pos_products p
    ON p.customer_id = m.customer_id AND p.id = m.product_id
  WHERE m.customer_id = p_customer
    AND m.kind IN ('ADJUSTMENT_OUT', 'STOCKTAKE_OUT')
    AND m.status <> 'REJECTED'
    AND o.source_kind IS NULL
    AND m.occurred_at >= p_start
    AND m.occurred_at < p_end
    AND (p_product_id IS NULL OR m.product_id = p_product_id)
  GROUP BY day, m.product_id, p.name;
$$;

CREATE FUNCTION public.pos_report_stock_losses(p_customer uuid, p_user text, p_start timestamp with time zone, p_end timestamp with time zone) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_out jsonb;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_user, 'reports');
  PERFORM public.pos_require_feature(p_customer, p_user, 'cost_profit');

  SELECT COALESCE(jsonb_agg(item), '[]'::jsonb)
    INTO v_out
  FROM (
    SELECT jsonb_build_object(
             'product_id', l.product_id,
             'product_name', max(l.product_name),
             'qty_milliunits', SUM(l.qty_milliunits),
             'loss_minor', SUM(l.loss_minor),
             'movement_count', SUM(l.movement_count)
           ) AS item,
           SUM(l.loss_minor) AS loss,
           l.product_id
    FROM public.pos_report_stock_loss_totals(
           p_customer, p_start, p_end, NULL) l
    GROUP BY l.product_id
    ORDER BY SUM(l.loss_minor) DESC, l.product_id ASC
  ) ordered;

  RETURN COALESCE(v_out, '[]'::jsonb);
END;
$$;

CREATE FUNCTION public.pos_request_claim(p_customer uuid, p_user text, p_key text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_row public.api_requests;
BEGIN
  -- A run that never ended (three minutes) does not block the next one.
  DELETE FROM public.api_requests WHERE customer_id = p_customer
    AND (created_at < now() - interval '1 day'
      OR (answer IS NULL AND created_at < now() - interval '3 minutes'));
  INSERT INTO public.api_requests (customer_id, user_id, request_key)
  VALUES (p_customer, p_user, p_key) ON CONFLICT DO NOTHING;
  IF FOUND THEN RETURN NULL; END IF;
  SELECT * INTO v_row FROM public.api_requests
  WHERE customer_id = p_customer AND request_key = p_key;
  IF v_row.user_id IS DISTINCT FROM p_user THEN
    RAISE EXCEPTION 'This request belongs to another user.';
  END IF;
  RETURN COALESCE(v_row.answer, '{"busy": true}'::jsonb);
END;
$$;

CREATE FUNCTION public.pos_request_done(p_customer uuid, p_key text, p_answer jsonb) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  DELETE FROM public.api_requests
  WHERE customer_id = p_customer AND request_key = p_key AND p_answer IS NULL;
  UPDATE public.api_requests SET answer = p_answer
  WHERE customer_id = p_customer AND request_key = p_key AND p_answer IS NOT NULL;
$$;

CREATE FUNCTION public.pos_require_any_feature(p_customer uuid, p_user text, p_features text[]) RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  IF NOT public.pos_user_has_any_feature(p_customer, p_user, p_features) THEN
    RAISE EXCEPTION 'Not authorized: one of % is required.', p_features
      USING ERRCODE = 'insufficient_privilege';
  END IF;
END;
$$;

CREATE FUNCTION public.pos_require_feature(p_customer uuid, p_user text, p_feature text) RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  IF NOT public.pos_user_has_feature(p_customer, p_user, p_feature) THEN
    RAISE EXCEPTION 'Not authorized: % permission required.', p_feature
      USING ERRCODE = 'insufficient_privilege';
  END IF;
END;
$$;

CREATE FUNCTION public.pos_rescale_milliunits(p_value bigint, p_old_total bigint, p_new_total bigint) RETURNS bigint
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  SELECT CASE
    WHEN p_value = 0 OR p_old_total = p_new_total OR p_old_total <= 0
      THEN p_value
    ELSE sign(p_value)::bigint
      * div(abs(p_value)::numeric * p_new_total * 2 + p_old_total,
            p_old_total::numeric * 2)::bigint
  END;
$$;

CREATE FUNCTION public.pos_resolve_actor_grant(p_customer uuid, p_grant_hash text, p_device_fingerprint text) RETURNS TABLE(user_id text, role text, permissions jsonb)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_user text;
BEGIN
  IF p_customer IS NULL OR p_grant_hash IS NULL OR btrim(p_grant_hash) = ''
     OR p_device_fingerprint IS NULL OR btrim(p_device_fingerprint) = '' THEN
    RETURN;
  END IF;

  UPDATE public.actor_grants g
  SET last_used_at = now()
  FROM public.pos_users u
  WHERE g.grant_hash = p_grant_hash
    AND g.customer_id = p_customer
    AND g.device_fingerprint = p_device_fingerprint
    AND g.revoked_at IS NULL
    AND g.expires_at > now()
    AND u.customer_id = g.customer_id
    AND u.id = g.user_id
    AND u.active = true
    AND u.deleted_at IS NULL
    AND u.token_version = g.token_version
  RETURNING g.user_id INTO v_user;

  IF v_user IS NULL THEN
    RETURN;
  END IF;

  RETURN QUERY
    SELECT u.id, u.role, u.permissions
    FROM public.pos_users u
    WHERE u.customer_id = p_customer
      AND u.id = v_user
      AND u.active = true
      AND u.deleted_at IS NULL;
END;
$$;

CREATE FUNCTION public.pos_resolve_inventory_conflict(p_customer uuid, p_user text, p_conflict_id text, p_counted_on_hand_milliunits bigint, p_note text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_conflict record;
  v_stock_id text;
  v_previous_on_hand bigint;
  v_adjustment_seq bigint;
  v_adjustment_id text;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.pos_users
    WHERE customer_id = p_customer
      AND id = p_user
      AND role = 'OWNER'
      AND active = true
      AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Inventory conflicts require owner authorization.';
  END IF;
  IF p_counted_on_hand_milliunits IS NULL OR p_counted_on_hand_milliunits < 0 THEN
    RAISE EXCEPTION 'A non-negative physical stock count is required.';
  END IF;
  IF NULLIF(btrim(p_note), '') IS NULL OR length(btrim(p_note)) > 2000 THEN
    RAISE EXCEPTION 'A resolution note of 1-2000 characters is required.';
  END IF;

  -- Use the same lock order as pos_sync_apply and the stock movement helper:
  -- tenant sync lock first, then the shared stock sequence lock. This makes
  -- the pending-sale check and physical count atomic with any upload or online
  -- sale already entering the server.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963)
  );
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtext('pos_stock_movement_sequence'),
    0
  );

  SELECT * INTO v_conflict
  FROM public.inventory_sync_conflicts
  WHERE customer_id = p_customer AND id = p_conflict_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Inventory conflict not found.';
  END IF;

  -- Serialize acknowledgements belonging to the same sale, including
  -- concurrent line-level reconciliations.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(
      p_customer::text || ':' || v_conflict.sale_id,
      16062026
    )
  );

  IF v_conflict.status = 'RESOLVED' THEN
    RETURN jsonb_build_object(
      'id', v_conflict.id,
      'status', 'RESOLVED',
      'counted_on_hand_milliunits', v_conflict.counted_on_hand_milliunits,
      'duplicate', true
    );
  END IF;

  SELECT id, on_hand_milliunits
    INTO v_stock_id, v_previous_on_hand
  FROM public.store_inventory
  WHERE customer_id = p_customer
    AND store_id = v_conflict.store_id
    AND product_id = v_conflict.product_id
    AND deleted_at IS NULL
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'The conflicted store/product stock row no longer exists.';
  END IF;

  -- A physical count must not absorb another register's already-pushed but
  -- still-pending sale and then deduct that sale again when its outbox retries.
  -- The conflicted sale itself is excluded: its rejected lines are exactly
  -- what this owner reconciliation is settling.
  IF EXISTS (
    SELECT 1
    FROM public.sync_mirror sm
    CROSS JOIN LATERAL jsonb_array_elements(
      CASE
        WHEN jsonb_typeof(sm.payload->'items') = 'array'
          THEN sm.payload->'items'
        ELSE '[]'::jsonb
      END
    ) AS item(value)
    WHERE sm.customer_id = p_customer
      AND sm.entity_type = 'sale'
      AND sm.entity_id <> v_conflict.sale_id
      AND sm.apply_status = 'PENDING'
      AND item.value->>'product_id' = v_conflict.product_id
      AND item.value->>'stock_store_id' = v_conflict.store_id
      AND NOT EXISTS (SELECT 1 FROM public.stock_movements m
        WHERE m.customer_id = sm.customer_id AND m.sale_item_id = item.value->>'id'
          AND m.status IN ('APPLIED', 'REJECTED'))
      -- Another queued sale that already has a durable OPEN inventory conflict
      -- for this exact stock pair belongs to the same reconciliation batch.
      -- Allow the owner to settle those conflicts one by one; otherwise two
      -- rejected offline sales would block each other's reconciliation forever.
      AND NOT EXISTS (
        SELECT 1
        FROM public.inventory_sync_conflicts c
        WHERE c.customer_id = sm.customer_id
          AND c.sale_id = sm.entity_id
          AND c.store_id = v_conflict.store_id
          AND c.product_id = v_conflict.product_id
          AND c.status = 'OPEN'
      )
  ) THEN
    RAISE EXCEPTION
      'Other offline sales for this stock item are still pending. Sync or reconcile every register before counting stock.';
  END IF;

  -- This is a stock snapshot boundary, not a fabricated SALE_DEDUCTION or
  -- VOID_RESTORATION. Later accepted movements receive higher sequence values.
  v_adjustment_seq := nextval('public.stock_movements_cloud_seq_seq');
  v_adjustment_id := 'reconcile:' || v_conflict.id;

  INSERT INTO public.inventory_stock_adjustments (
    customer_id, id, conflict_id, movement_id, sale_id, sale_item_id,
    store_id, product_id, previous_on_hand_milliunits,
    counted_on_hand_milliunits, adjustment_seq, resolution_note, created_by,
    created_at, received_at
  ) VALUES (
    p_customer, v_adjustment_id, v_conflict.id, v_conflict.movement_id,
    v_conflict.sale_id, v_conflict.sale_item_id, v_conflict.store_id,
    v_conflict.product_id, v_previous_on_hand, p_counted_on_hand_milliunits,
    v_adjustment_seq, btrim(p_note), p_user, now(), now()
  );

  -- The adjustment advances the shared movement sequence, so it must opt in
  -- to the store_inventory movement guard exactly like pos_apply_stock_movement.
  -- The guard still requires the sequence to move forward and forbids
  -- product/store reassignment or tombstoning.
  PERFORM pg_catalog.set_config('pos.stock_movement', 'on', true);
  UPDATE public.store_inventory
  SET on_hand_milliunits = p_counted_on_hand_milliunits,
      movement_sync_seq = v_adjustment_seq,
      updated_at = now(),
      received_at = now()
  WHERE customer_id = p_customer AND id = v_stock_id;
  PERFORM pg_catalog.set_config('pos.stock_movement', 'off', true);

  UPDATE public.inventory_sync_conflicts
  SET status = 'RESOLVED',
      resolution_note = btrim(p_note),
      resolved_by = p_user,
      resolved_at = now(),
      counted_on_hand_milliunits = p_counted_on_hand_milliunits,
      received_at = now()
  WHERE customer_id = p_customer
    AND id = p_conflict_id
    AND status = 'OPEN';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Inventory conflict was changed by another owner.';
  END IF;

  INSERT INTO public.pos_audit_logs
    (id, customer_id, user_id, action, details, created_at)
  VALUES (
    gen_random_uuid(),
    p_customer,
    p_user,
    'INVENTORY_STOCK_RECONCILED',
    'Conflict ' || p_conflict_id || ': store ' || v_conflict.store_id ||
      ', product ' || v_conflict.product_id ||
      ', previous ' || v_previous_on_hand ||
      ', physical count ' || p_counted_on_hand_milliunits ||
      '. ' || btrim(p_note),
    now()
  );

  -- The rejected movement stays REJECTED. A sale leaves the retry queue only
  -- after all its line discrepancies have been physically reconciled.
  IF NOT EXISTS (
    SELECT 1
    FROM public.inventory_sync_conflicts c
    WHERE c.customer_id = p_customer
      AND c.sale_id = v_conflict.sale_id
      AND c.status = 'OPEN'
  ) THEN
    UPDATE public.sync_mirror
    SET apply_status = 'APPLIED',
        apply_error = NULL,
        applied_at = now(),
        received_at = now()
    WHERE customer_id = p_customer
      AND entity_type = 'sale'
      AND entity_id = v_conflict.sale_id
      AND apply_status = 'PENDING';
  END IF;

  RETURN jsonb_build_object(
    'id', p_conflict_id,
    'status', 'RESOLVED',
    'counted_on_hand_milliunits', p_counted_on_hand_milliunits,
    'adjustment_id', v_adjustment_id,
    'adjustment_seq', v_adjustment_seq,
    'duplicate', false
  );
END;
$$;

CREATE FUNCTION public.pos_revenue_trend(p_customer uuid, p_start timestamp with time zone, p_end timestamp with time zone) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE res jsonb;
BEGIN
  SELECT COALESCE(jsonb_agg(t ORDER BY t.day), '[]'::jsonb) INTO res FROM (
    SELECT u.day AS day,
           sum(u.count)::int AS count,
           sum(u.total)::bigint AS total
    FROM (
      SELECT ((s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date)::text AS day,
             count(*)::int AS count,
             COALESCE(sum(s.total_minor_units - COALESCE((SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk WHERE pk.customer_id=s.customer_id AND pk.sale_id=s.id AND pk.kind='CANCEL'),0)), 0)::bigint AS total
      FROM public.sales s
      WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'
        AND NOT public.pos_is_demo(p_customer, s.cashier_id)
        AND (p_start IS NULL OR s.created_at >= p_start)
        AND (p_end IS NULL OR s.created_at < p_end)
      GROUP BY 1
      UNION ALL
      SELECT ((o.checked_at AT TIME ZONE 'Africa/Addis_Ababa')::date)::text AS day,
             count(DISTINCT o.id)::int AS count,
             COALESCE(sum(
               ((l.quantity_milliunits - l.cancelled_milliunits)
                * l.unit_price_minor_units + 500) / 1000), 0)::bigint AS total
      FROM public.bulk_orders o
      JOIN public.bulk_order_lines l
        ON l.customer_id = o.customer_id AND l.order_id = o.id
       AND l.deleted_at IS NULL
       AND l.quantity_milliunits > l.cancelled_milliunits
      WHERE o.customer_id = p_customer AND o.checked_at IS NOT NULL
        AND NOT public.pos_is_demo(p_customer, o.created_by)
        AND (p_start IS NULL OR o.checked_at >= p_start)
        AND (p_end IS NULL OR o.checked_at < p_end)
      GROUP BY 1
    ) u
    GROUP BY u.day
  ) t;
  RETURN res;
END;
$$;

CREATE FUNCTION public.pos_revoke_actor_grants(p_customer uuid, p_user text DEFAULT NULL::text, p_device_fingerprint text DEFAULT NULL::text) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_count integer;
BEGIN
  IF p_customer IS NULL
     OR (p_user IS NULL AND p_device_fingerprint IS NULL) THEN
    RAISE EXCEPTION 'A user or device fingerprint filter is required.';
  END IF;

  UPDATE public.actor_grants
  SET revoked_at = now()
  WHERE customer_id = p_customer
    AND revoked_at IS NULL
    AND (p_user IS NULL OR user_id = p_user)
    AND (p_device_fingerprint IS NULL
         OR device_fingerprint = p_device_fingerprint);
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

CREATE FUNCTION public.pos_sale_edit_apply_base(p_customer uuid, p_user text, p_payload jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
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
  v_unit_label text;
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
  v_factors bigint[];
  v_unit_index int;
  v_kept_ids text[] := '{}';
  v_dropped_ids text[];
  v_lists text[];
  v_used bigint;
  v_at_warehouse bigint;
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
  -- When the change was made: a device without a connection tells it.
  v_edited_at timestamptz := COALESCE(LEAST(
    public.pos_clamp_business_time(p_payload->>'edited_at'), now()), now());
  v_refund jsonb := NULLIF(p_payload->'refund', 'null'::jsonb);
  v_method text := upper(p_payload->'refund'->>'method');
  v_amount bigint;
  v_back_cash bigint := 0;
  v_back_bank bigint := 0;
  v_owed_again bigint := 0;
  v_back_name text;
  v_back_shift text;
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
  IF p_payload ? 'live' AND EXISTS (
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
        COALESCE(to_jsonb(v_old_item->>'unit_cost_mm'), 'null'::jsonb));
    END IF;
  END LOOP;
  SELECT NULLIF(oi.value->>'stock_store_id', '') INTO v_fallback_store
    FROM jsonb_array_elements(v_old_items) WITH ORDINALITY AS oi(value, ord)
   WHERE NULLIF(oi.value->>'stock_store_id', '') IS NOT NULL
   ORDER BY oi.ord LIMIT 1;

  -- Old lines the payload names itself; the matching below leaves them alone.
  SELECT COALESCE(array_agg(l.value->>'id'), '{}') INTO v_kept_ids
    FROM jsonb_array_elements(v_lines) AS l(value)
   WHERE NULLIF(l.value->>'id', '') IS NOT NULL;

  -- Recompute every figure from the payload's lines. Client totals are
  -- never trusted: they are rebuilt here and checked against the payments.
  FOR v_line IN SELECT * FROM jsonb_array_elements(v_lines) LOOP
    IF jsonb_typeof(v_line) <> 'object' THEN
      RAISE EXCEPTION 'Sale edit payload has an invalid line item.';
    END IF;
    v_qty := COALESCE(
      NULLIF(v_line->>'billing_quantity_milliunits', '')::bigint,
      NULLIF(v_line->>'quantity_milliunits', '')::bigint);
    IF v_qty IS NULL OR v_qty <= 0 THEN
      RAISE EXCEPTION 'Sale edit line quantity must be positive.';
    END IF;

    SELECT id, name, unit, pack_units_json, avg_cost_mm INTO v_product
      FROM public.pos_products
     WHERE customer_id = p_customer AND id = v_line->>'product_id';
    IF NOT FOUND THEN
      RAISE EXCEPTION 'A line item is not valid.';
    END IF;

    -- A till sends the billed unit's factor, the web only its index
    -- (0 = the biggest unit, 1..n = pack_units_json in order). Each gives the
    -- other through the product's chain, which runs smallest to biggest.
    v_factors := COALESCE(
      public.pos_product_unit_factors(p_customer, v_product.id), ARRAY[1000::bigint]);
    v_factor := NULLIF(v_line->>'unit_factor_milliunits', '')::bigint;
    v_unit_index := NULLIF(v_line->>'unit_index', '')::int;
    IF v_unit_index IS NULL AND v_factor IS NOT NULL THEN
      v_unit_index := cardinality(v_factors)
        - array_position(v_factors, v_factor);
    END IF;
    v_unit_index := LEAST(
      GREATEST(COALESCE(v_unit_index, 0), 0), cardinality(v_factors) - 1);
    v_factor := COALESCE(
      v_factor, v_factors[cardinality(v_factors) - v_unit_index]);
    v_base := (v_qty * v_factor + 500) / 1000;

    -- Quantity_text is the billed quantity with its unit ("12
    -- kuntal"), the same text a normal sale stores.
    v_unit_label := btrim(COALESCE(CASE WHEN v_unit_index = 0
      THEN v_product.unit
      ELSE v_product.pack_units_json::jsonb -> (v_unit_index - 1) ->> 'unit'
      END, ''));

    -- Keep line identity stable so the original deduction's stock movement
    -- stays attached (stock_movements.sale_item_id is an FK). A till names
    -- its lines; the web does not, so those take an old line of the same
    -- product that no other new line has: the unchanged one first.
    v_old_id := NULL;
    v_item_id := NULLIF(v_line->>'id', '');
    IF v_item_id IS NOT NULL THEN
      SELECT oi.value->>'id' INTO v_old_id
        FROM jsonb_array_elements(v_old_items) AS oi(value)
       WHERE oi.value->>'id' = v_item_id
         AND oi.value->>'product_id' = v_product.id;
      IF v_old_id IS NULL AND EXISTS (
        SELECT 1 FROM public.sale_items si
         WHERE si.customer_id = p_customer AND si.id = v_item_id
      ) THEN
        RAISE EXCEPTION 'A line item is not valid.';
      END IF;
    ELSE
      SELECT oi.value->>'id' INTO v_old_id
        FROM jsonb_array_elements(v_old_items) WITH ORDINALITY AS oi(value, ord)
       WHERE oi.value->>'product_id' = v_product.id
         AND oi.value->>'id' <> ALL (v_kept_ids)
       ORDER BY (oi.value->>'unit_factor_milliunits' = v_factor::text) DESC,
                (oi.value->>'billing_quantity_milliunits' = v_qty::text) DESC,
                oi.ord
       LIMIT 1;
      v_item_id := COALESCE(v_old_id, gen_random_uuid()::text);
    END IF;
    IF EXISTS (
      SELECT 1 FROM jsonb_array_elements(v_new_items) AS ni(value)
       WHERE ni.value->>'id' = v_item_id
    ) THEN
      RAISE EXCEPTION 'Sale edit payload repeats a line item.';
    END IF;
    v_kept_ids := v_kept_ids || v_item_id;

    -- Goods handed over, cancelled or sent to the warehouse can never be
    -- edited away (dropped lines are checked below).
    SELECT COALESCE(SUM(pk.quantity_milliunits), 0) INTO v_used
      FROM public.sale_pickups pk
     WHERE pk.customer_id = p_customer AND pk.sale_item_id = v_old_id;
    IF v_base < v_used THEN
      RAISE EXCEPTION '%: % already handed over or cancelled.',
        v_product.name, trim_scale(v_used::numeric / 1000);
    END IF;
    SELECT COALESCE(SUM(pi.pickup_milliunits - pi.pickup_milliunits
             * LEAST(pi.taken_qty, pi.requested_qty) / pi.requested_qty), 0)
      INTO v_at_warehouse
      FROM public.picklist_items pi
      JOIN public.picklists p
        ON p.customer_id = pi.customer_id AND p.id = pi.picklist_id
     WHERE pi.customer_id = p_customer AND pi.sale_item_id = v_old_id
       AND pi.deleted_at IS NULL AND p.deleted_at IS NULL
       AND pi.pickup_milliunits > 0 AND pi.requested_qty > 0;
    IF v_at_warehouse > 0 AND v_base < v_used + v_at_warehouse THEN
      RAISE EXCEPTION '%: % is at the warehouse. Cancel it in Pickups first.',
        v_product.name, trim_scale(v_at_warehouse::numeric / 1000);
    END IF;

    v_store := COALESCE(
      NULLIF(v_line->>'stock_store_id', ''),
      v_store_by_product->>v_product.id,
      v_fallback_store);
    IF v_store IS NOT NULL THEN
      v_has_stock_store := true;
      -- An added product moves stock in the store its line names.
      IF v_store_by_product->>v_product.id IS NULL THEN
        v_store_by_product := jsonb_set(
          v_store_by_product, ARRAY[v_product.id], to_jsonb(v_store));
      END IF;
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

    v_new_items := v_new_items || jsonb_build_object(
      'id', v_item_id,
      'sale_id', v_sale_id,
      'product_id', v_product.id,
      'stock_store_id', v_store,
      'product_name_snapshot', v_product.name,
      'unit_price_snapshot_minor_units', COALESCE(
        NULLIF(v_line->>'unit_price_snapshot_minor_units', '')::bigint,
        NULLIF(v_line->>'unit_price_minor_units', '')::bigint, 0),
      'quantity_text', trim_scale(v_qty::numeric / 1000)::text
        || CASE WHEN v_unit_label = '' THEN ''
                ELSE ' ' || v_unit_label END,
      'billing_quantity_milliunits', v_qty,
      'unit_factor_milliunits', v_factor,
      'line_discount_minor_units', 0,
      'line_total_minor_units', v_line_total,
      'notes', COALESCE(NULLIF(v_line->>'notes', ''), (SELECT si.notes FROM public.sale_items si
        WHERE si.customer_id = p_customer AND si.id = v_old_id)),
      'unit_cost_mm', CASE WHEN v_old_id IS NULL
        THEN v_product.avg_cost_mm
        ELSE (v_cost_by_product->>v_product.id)::bigint END);
  END LOOP;

  v_discount := COALESCE(v_sale.discount_minor_units, 0);
  v_total := v_subtotal - v_discount;

  -- Returned items: what is left of each payment follows from how the money
  -- went back (SaleEditMath.afterRefund in the app).
  IF v_kind = 'RETURN' AND v_refund IS NOT NULL THEN
    v_amount := GREATEST(v_sale.total_minor_units - v_total, 0);
    IF v_method NOT IN ('CASH', 'BANK', 'BOTH', 'LOAN') OR v_method IS NULL THEN
      RAISE EXCEPTION 'Choose how to give the money back.';
    ELSIF v_method = 'LOAN' THEN
      IF v_amount > v_old_loan THEN
        RAISE EXCEPTION 'Only the part on loan can come off the loan.';
      END IF;
      v_new_cash := v_old_cash; v_new_bank := v_old_bank;
      v_new_loan := v_old_loan - v_amount;
    ELSE
      v_back_cash := CASE v_method WHEN 'CASH' THEN v_amount WHEN 'BANK' THEN 0
        ELSE LEAST(GREATEST(COALESCE((v_refund->>'cash_minor_units')::bigint, 0), 0), v_amount) END;
      v_back_bank := v_amount - v_back_cash;
      -- Off the same kind of money first, then the other, then the loan.
      v_amount := LEAST(GREATEST(v_back_bank - v_old_bank, 0), GREATEST(v_old_cash - v_back_cash, 0));
      v_new_cash := GREATEST(v_old_cash - v_back_cash, 0) - v_amount;
      v_amount := LEAST(GREATEST(v_back_cash - v_old_cash, 0), GREATEST(v_old_bank - v_back_bank, 0));
      v_new_bank := GREATEST(v_old_bank - v_back_bank, 0) - v_amount;
      v_new_loan := v_total - v_new_cash - v_new_bank;
      -- Money given for goods on loan: the customer still owes it.
      v_owed_again := v_old_loan - v_new_loan;
    END IF;
    v_payments_in := jsonb_build_array(
      jsonb_build_object('method', 'CASH', 'amount_minor_units', v_new_cash),
      jsonb_build_object('method', 'BANK', 'amount_minor_units', v_new_bank),
      jsonb_build_object('method', 'LOAN', 'amount_minor_units', v_new_loan));
    v_new_cash := 0; v_new_bank := 0; v_new_loan := 0;
  END IF;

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

  SELECT COALESCE(array_agg(oi.value->>'id'), '{}') INTO v_dropped_ids
    FROM jsonb_array_elements(v_old_items) AS oi(value)
   WHERE NOT EXISTS (
     SELECT 1 FROM jsonb_array_elements(v_new_items) AS ni(value)
      WHERE ni.value->>'id' = oi.value->>'id');
  IF EXISTS (
    SELECT 1 FROM public.sale_pickups pk
     WHERE pk.customer_id = p_customer
       AND pk.sale_item_id = ANY (v_dropped_ids)
  ) THEN
    RAISE EXCEPTION 'This item was already handed over or cancelled.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.picklist_items pi
      JOIN public.picklists p
        ON p.customer_id = pi.customer_id AND p.id = pi.picklist_id
     WHERE pi.customer_id = p_customer
       AND pi.sale_item_id = ANY (v_dropped_ids)
       AND pi.deleted_at IS NULL AND p.deleted_at IS NULL
       AND pi.pickup_milliunits > 0
  ) THEN
    RAISE EXCEPTION 'This item is at the warehouse. Cancel it in Pickups first.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.inventory_sync_conflicts c
     WHERE c.customer_id = p_customer
       AND c.sale_item_id = ANY (v_dropped_ids)
  ) THEN
    RAISE EXCEPTION 'This item had a stock conflict, so it can not be removed. Void the sale instead.';
  END IF;

  -- Stock difference through the shared stock poster: one ADJUSTMENT per
  -- (store, product) whose base quantity changed. Returns go back at the
  -- cost they left at (the SALE_EDIT source kind is cost-bearing in
  -- pos_apply_stock_operation); a larger deduction refuses below zero.
  FOR v_product_key IN
    SELECT jsonb_object_keys(v_old_base_by_product || v_new_base_by_product)
  LOOP
    v_delta := COALESCE((v_new_base_by_product->>v_product_key)::bigint, 0)
             - COALESCE((v_old_base_by_product->>v_product_key)::bigint, 0);
    IF v_delta = 0 THEN
      CONTINUE;
    END IF;
    v_store := COALESCE(
      v_store_by_product->>v_product_key, v_fallback_store);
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

  IF v_has_stock_store AND (jsonb_array_length(v_movements) > 0
      OR cardinality(v_dropped_ids) > 0) THEN
    v_op_payload := jsonb_build_object(
      'stock_operation', jsonb_build_object(
        'kind', 'ADJUSTMENT',
        'status', 'POSTED',
        'store_id', COALESCE(v_fallback_store, v_movements->0->>'store_id'),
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
  -- A dropped line's deduction stays in the ledger as a plain ADJUSTMENT_OUT
  -- of this edit, so the edit's return balances it and a void never restores
  -- it a second time.
  UPDATE public.stock_movements
     SET kind = 'ADJUSTMENT_OUT', sale_item_id = NULL,
         operation_id = v_revision_id
   WHERE customer_id = p_customer AND kind = 'SALE_DEDUCTION'
     AND sale_item_id = ANY (v_dropped_ids);
  -- The warehouse gives nothing more of it; what was given stays on the list.
  WITH gone AS (
    UPDATE public.picklist_items
       SET sale_item_id = NULL,
           requested_qty = CASE WHEN taken_qty > 0 THEN taken_qty ELSE requested_qty END,
           deleted_at = CASE WHEN taken_qty = 0 THEN COALESCE(deleted_at, now()) ELSE deleted_at END,
           updated_at = GREATEST(now(), updated_at + interval '1 microsecond')
     WHERE customer_id = p_customer
       AND (sale_item_id = ANY (v_dropped_ids)
         OR id IN (SELECT 'auto:' || d FROM unnest(v_dropped_ids) d))
    RETURNING picklist_id)
  SELECT array_agg(DISTINCT picklist_id) INTO v_lists FROM gone;
  PERFORM public.pos_fit_sale_list(p_customer, l) FROM unnest(v_lists) l;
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
      created_at, received_at, bank_name)
    VALUES (
      gen_random_uuid()::text, p_customer, v_sale_id,
      upper(v_line->>'method'),
      (v_line->>'amount_minor_units')::bigint,
      v_change_created, now(),
      -- An edit that does not name a bank keeps the one written before.
      public.pos_bank_name(v_line->>'method', COALESCE(
        NULLIF(btrim(v_line->>'bank_name'), ''),
        (SELECT o->>'bank_name' FROM jsonb_array_elements(v_old_payments) o
          WHERE o->>'method' = 'BANK' LIMIT 1))));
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
      v_line->>'method', v_delta, v_edited_at, p_user, now());
  END LOOP;

  -- A return that does not say how: what left the payments went back.
  IF v_kind = 'RETURN' AND v_refund IS NULL THEN
    v_back_cash := GREATEST(v_old_cash - v_new_cash, 0);
    v_back_bank := GREATEST(v_old_bank - v_new_bank, 0);
  END IF;
  IF v_back_bank > 0 THEN
    v_back_name := public.pos_bank_name('BANK', CASE WHEN v_refund IS NOT NULL
      THEN v_refund->>'bank_name'
      ELSE (SELECT o->>'bank_name' FROM jsonb_array_elements(v_old_payments) o
        WHERE o->>'method' = 'BANK' LIMIT 1) END);
  END IF;
  IF v_back_cash + v_back_bank > 0 THEN
    SELECT sh.id INTO v_back_shift FROM public.shifts sh
     WHERE sh.customer_id = p_customer
       AND (sh.id = v_refund->>'shift_id' OR sh.status = 'OPEN')
     ORDER BY (sh.id = v_refund->>'shift_id') DESC NULLS LAST LIMIT 1;
    IF v_back_shift IS NULL AND v_back_cash > 0 THEN
      v_back_shift := public.pos_ensure_shift(p_customer, p_user, NULL);
    END IF;
  END IF;

  INSERT INTO public.sale_revisions (
    id, customer_id, sale_id, revision_no, edited_by, edited_at, kind,
    before_json, after_json, note, received_at, refund_cash_minor_units,
    refund_bank_minor_units, refund_bank_name, refund_shift_id)
  VALUES (
    v_revision_id, p_customer, v_sale_id, v_revision_no, p_user,
    v_edited_at, v_kind, v_before, v_after, v_note, now(),
    v_back_cash, v_back_bank, v_back_name, v_back_shift);
  PERFORM public.pos_account_refund(p_customer, p_user, 'refund:' || v_revision_id,
    v_sale.credit_customer_id, v_owed_again, v_back_bank,
    'Refund for returned items', v_back_shift, v_edited_at);

  UPDATE public.sales
     SET edited_at = v_edited_at,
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

  PERFORM public.pos_fit_sale_lines(p_customer, v_sale_id);

  RETURN jsonb_build_object('ok', true, 'revision_id', v_revision_id);
END;
$$;

CREATE FUNCTION public.pos_sale_edit_apply_core(p_customer uuid, p_user text, p_payload jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_buyer text;
  v_lines jsonb;
  v_pays jsonb;
BEGIN
  -- The tablet stores the two snapshots as text and sends them that way.
  IF jsonb_typeof(p_payload->'after_json') = 'string' THEN
    p_payload := p_payload || jsonb_build_object(
      'after_json', (p_payload->>'after_json')::jsonb,
      'before_json', (p_payload->>'before_json')::jsonb);
  END IF;
  v_lines := COALESCE(p_payload->'after_json'->'lines', p_payload->'lines');
  v_pays := COALESCE(p_payload->'after_json'->'payments', p_payload->'payments');
  SELECT credit_customer_id INTO v_buyer FROM public.sales
    WHERE customer_id = p_customer AND id = p_payload->>'sale_id' FOR UPDATE;
  -- The base function reports missing lines or payments itself.
  IF FOUND AND jsonb_typeof(v_lines) = 'array' AND jsonb_typeof(v_pays) = 'array'
     AND NOT EXISTS (SELECT 1 FROM public.sale_revisions
       WHERE customer_id = p_customer AND id = p_payload->>'revision_id') THEN
    IF v_buyer = 'giveaway' THEN
      IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_lines) l WHERE COALESCE(
             NULLIF(l->>'unit_price_snapshot_minor_units', '')::bigint,
             NULLIF(l->>'unit_price_minor_units', '')::bigint, 0) <> 0)
         OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_pays) p
             WHERE COALESCE((p->>'amount_minor_units')::bigint, 0) <> 0) THEN
        RAISE EXCEPTION 'Home/Giveaway can not be edited.';
      END IF;
    ELSIF EXISTS (SELECT 1 FROM jsonb_array_elements(v_lines) l
        WHERE COALESCE(
             NULLIF(l->>'unit_price_snapshot_minor_units', '')::bigint,
             NULLIF(l->>'unit_price_minor_units', '')::bigint, 0) = 0
          -- A line that was already free before this rule may stay.
          AND NOT EXISTS (SELECT 1 FROM public.sale_items si
            WHERE si.customer_id = p_customer AND si.sale_id = p_payload->>'sale_id'
              AND si.product_id = l->>'product_id'
              AND si.unit_price_snapshot_minor_units = 0)) THEN
      RAISE EXCEPTION 'Only Home/Giveaway can have a zero price.';
    END IF;
  END IF;
  RETURN public.pos_sale_edit_apply_base(p_customer, p_user, p_payload);
END;
$$;

CREATE FUNCTION public.pos_sale_pickups_append_only() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
BEGIN
  RAISE EXCEPTION 'sale_pickups is append-only';
END;
$$;

CREATE FUNCTION public.pos_sales_totals(p_customer uuid, p_start timestamp with time zone, p_end timestamp with time zone) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE res jsonb;
  v_bulk_revenue bigint := 0;
  v_bulk_count   bigint := 0;
BEGIN
  SELECT jsonb_build_object(
    -- The header total is the revenue, whatever tender mix it
    -- carries (credit included).
    'revenue', COALESCE(sum(CASE WHEN status = 'COMPLETED'
      THEN total_minor_units - COALESCE((SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk WHERE pk.customer_id = sales.customer_id AND pk.sale_id = sales.id AND pk.kind = 'CANCEL'), 0) ELSE 0 END), 0),
    'sales_count', COALESCE(count(*) FILTER (WHERE status = 'COMPLETED'), 0),
    'cash_revenue', COALESCE(sum(CASE WHEN status = 'COMPLETED' THEN
      COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'CASH'),
        CASE WHEN payment_method = 'CASH'
             THEN total_minor_units ELSE 0 END)
      ELSE 0 END), 0),
    'bank_revenue', COALESCE(sum(CASE WHEN status = 'COMPLETED' THEN
      COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'BANK'),
        CASE WHEN payment_method = 'BANK'
             THEN total_minor_units ELSE 0 END)
      ELSE 0 END), 0),
    'void_count', COALESCE(count(*) FILTER (WHERE status = 'VOIDED'), 0),
    'pending_void_requests', (
      SELECT count(*) FROM public.void_requests vr
        JOIN public.sales s2 ON s2.customer_id = vr.customer_id AND s2.id = vr.sale_id
        WHERE vr.customer_id = p_customer AND vr.status = 'PENDING'
          AND NOT public.pos_is_demo(p_customer, s2.cashier_id)
          AND (p_start IS NULL OR s2.created_at >= p_start)
          AND (p_end IS NULL OR s2.created_at < p_end)
    )
  ) INTO res
  FROM public.sales
  WHERE customer_id = p_customer AND status IN ('COMPLETED', 'VOIDED')
    AND NOT public.pos_is_demo(p_customer, cashier_id)
    AND (p_start IS NULL OR created_at >= p_start)
    AND (p_end IS NULL OR created_at < p_end);
  -- Cash and bank refunds are counted on their refund day.
  res := jsonb_set(res, '{cash_revenue}', to_jsonb((res->>'cash_revenue')::bigint - COALESCE((SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk JOIN public.sales ss ON ss.customer_id=pk.customer_id AND ss.id=pk.sale_id WHERE pk.customer_id=p_customer AND ss.status='COMPLETED' AND NOT public.pos_is_demo(p_customer, ss.cashier_id) AND pk.kind='CANCEL' AND pk.refund_method='CASH' AND (p_start IS NULL OR pk.created_at>=p_start) AND (p_end IS NULL OR pk.created_at<p_end)),0)));
  res := jsonb_set(res, '{bank_revenue}', to_jsonb((res->>'bank_revenue')::bigint - COALESCE((SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk JOIN public.sales ss ON ss.customer_id=pk.customer_id AND ss.id=pk.sale_id WHERE pk.customer_id=p_customer AND ss.status='COMPLETED' AND NOT public.pos_is_demo(p_customer, ss.cashier_id) AND pk.kind='CANCEL' AND pk.refund_method='BANK' AND (p_start IS NULL OR pk.created_at>=p_start) AND (p_end IS NULL OR pk.created_at<p_end)),0)));
  -- Checked bulk orders in the range add their items total to
  -- the revenue and one sale per order to the count (faktur part only; the
  -- old version added the sales revenue twice). Workers' price is never
  -- revenue.
  SELECT COALESCE(SUM(
           ((l.quantity_milliunits - l.cancelled_milliunits)
            * l.unit_price_minor_units + 500) / 1000), 0),
         COUNT(DISTINCT o.id)
    INTO v_bulk_revenue, v_bulk_count
  FROM public.bulk_orders o
  JOIN public.bulk_order_lines l
    ON l.customer_id = o.customer_id AND l.order_id = o.id
   AND l.deleted_at IS NULL
   AND l.quantity_milliunits > l.cancelled_milliunits
  WHERE o.customer_id = p_customer AND o.checked_at IS NOT NULL
    AND NOT public.pos_is_demo(p_customer, o.created_by)
    AND (p_start IS NULL OR o.checked_at >= p_start)
    AND (p_end IS NULL OR o.checked_at < p_end);

  res := jsonb_set(jsonb_set(res, '{revenue}',
           to_jsonb((res->>'revenue')::bigint + v_bulk_revenue)),
         '{sales_count}',
           to_jsonb((res->>'sales_count')::bigint + v_bulk_count));
  RETURN res;
END;
$$;

CREATE FUNCTION public.pos_salesman_amount(p_milli bigint, p_price bigint) RETURNS bigint
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  SELECT round(p_milli::numeric * p_price / 1000)::bigint;
$$;

CREATE FUNCTION public.pos_salesman_book(p_customer uuid, p_actor text) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v jsonb;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_actor, 'salesman');
  SELECT jsonb_build_object(
    'items', COALESCE((SELECT jsonb_agg(to_jsonb(i) - 'customer_id' ORDER BY i.came_at DESC, i.id)
      FROM public.salesman_items i WHERE i.customer_id = p_customer), '[]'::jsonb),
    'customers', COALESCE((SELECT jsonb_agg(to_jsonb(c) - 'customer_id' ORDER BY lower(c.name))
      FROM public.salesman_customers c WHERE c.customer_id = p_customer), '[]'::jsonb),
    'sales', public.pos_salesman_sales_json(p_customer, false),
    'payments', COALESCE((SELECT jsonb_agg(to_jsonb(p) - 'customer_id' ORDER BY p.created_at)
      FROM public.salesman_payments p WHERE p.customer_id = p_customer), '[]'::jsonb),
    'adjustments', COALESCE((SELECT jsonb_agg(to_jsonb(a) - 'customer_id' ORDER BY a.created_at DESC)
      FROM public.salesman_adjustments a WHERE a.customer_id = p_customer), '[]'::jsonb))
  INTO v;
  IF public.pos_bulk_order_is_owner(p_customer, p_actor) THEN
    v := v || jsonb_build_object('costs', COALESCE((
      SELECT jsonb_agg(to_jsonb(k) - 'customer_id' - 'received_at')
      FROM public.salesman_item_costs k WHERE k.customer_id = p_customer), '[]'::jsonb));
  END IF;
  RETURN v;
END;
$$;

CREATE FUNCTION public.pos_salesman_left(p_customer uuid, p_item text, p_except text) RETURNS bigint
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT i.quantity_milliunits
    + COALESCE((SELECT SUM(a.delta_milliunits) FROM public.salesman_adjustments a
        WHERE a.customer_id = i.customer_id AND a.item_id = i.id), 0)::bigint
    - COALESCE((SELECT SUM(s.quantity_milliunits) FROM public.salesman_sales s
        WHERE s.customer_id = i.customer_id AND s.item_id = i.id
          AND s.cancelled_at IS NULL AND s.id IS DISTINCT FROM p_except), 0)::bigint
  FROM public.salesman_items i WHERE i.customer_id = p_customer AND i.id = p_item;
$$;

CREATE FUNCTION public.pos_salesman_log(p_customer uuid, p_actor text, p_action text, p_details text) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid()::text, p_customer, p_actor, p_action, p_details, now());
$$;

CREATE FUNCTION public.pos_salesman_log_adjustment(p_customer uuid, p_actor text, p_item text, p_delta bigint, p_reason text) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT public.pos_salesman_log(p_customer, p_actor, 'SALESMAN_ITEM_ADJUSTED',
    CASE WHEN p_delta > 0 THEN 'Added ' ELSE 'Took off ' END
      || public.pos_salesman_qty(abs(p_delta)) || ' ' || i.unit || ' of '
      || i.name || '. Reason: ' || p_reason)
  FROM public.salesman_items i WHERE i.customer_id = p_customer AND i.id = p_item;
$$;

CREATE FUNCTION public.pos_salesman_log_item(p_customer uuid, p_actor text, p_new boolean, p_item text) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT public.pos_salesman_log(p_customer, p_actor,
    CASE WHEN p_new THEN 'SALESMAN_ITEM_ADDED' ELSE 'SALESMAN_ITEM_EDITED' END,
    CASE WHEN p_new THEN 'Added ' ELSE 'Edited ' END || i.name || ': '
      || public.pos_salesman_qty(i.quantity_milliunits) || ' ' || i.unit || ' at '
      || public.pos_format_br(i.selling_price_minor_units) || '.')
  FROM public.salesman_items i WHERE i.customer_id = p_customer AND i.id = p_item;
$$;

CREATE FUNCTION public.pos_salesman_log_sale(p_customer uuid, p_actor text, p_action text, p_verb text, p_sale text) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT public.pos_salesman_log(p_customer, p_actor, p_action,
    p_verb || ' S-' || lpad(s.sale_no::text, GREATEST(5, length(s.sale_no::text)), '0')
      || ' for ' || c.name || ': ' || public.pos_salesman_qty(s.quantity_milliunits)
      || ' ' || i.unit || ' of ' || i.name
      || CASE WHEN p_action IN ('SALESMAN_SALE_ADDED', 'SALESMAN_SALE_EDITED')
           THEN ', total ' || public.pos_format_br(public.pos_salesman_amount(
             s.quantity_milliunits, s.unit_price_minor_units))
           ELSE '' END || '.')
  FROM public.salesman_sales s
  JOIN public.salesman_items i ON i.customer_id = s.customer_id AND i.id = s.item_id
  JOIN public.salesman_customers c
    ON c.customer_id = s.customer_id AND c.id = s.salesman_customer_id
  WHERE s.customer_id = p_customer AND s.id = p_sale;
$$;

CREATE FUNCTION public.pos_salesman_name_batch() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_base text;
  v_max integer;
  v_relabel boolean;
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(NEW.customer_id::text, 246813581));
  SELECT i.base_name INTO v_base FROM public.salesman_items i
  WHERE i.customer_id = NEW.customer_id AND lower(i.base_name) = lower(NEW.base_name)
  ORDER BY i.batch_no LIMIT 1;
  NEW.base_name := COALESCE(v_base, NEW.base_name);
  v_relabel := EXISTS (SELECT 1 FROM public.salesman_items i
    WHERE i.customer_id = NEW.customer_id AND lower(i.name) = lower(NEW.name));
  IF v_relabel OR EXISTS (SELECT 1 FROM public.salesman_items i
    WHERE i.customer_id = NEW.customer_id
      AND lower(i.base_name) = lower(NEW.base_name) AND i.batch_no = NEW.batch_no) THEN
    SELECT COALESCE(MAX(i.batch_no), 0) + 1 INTO v_max FROM public.salesman_items i
    WHERE i.customer_id = NEW.customer_id AND lower(i.base_name) = lower(NEW.base_name);
    NEW.batch_no := v_max;
  END IF;
  WHILE v_relabel LOOP
    NEW.name := NEW.base_name
      || CASE WHEN NEW.batch_no <= 1 THEN '' ELSE ' ' || NEW.batch_no END;
    v_relabel := EXISTS (SELECT 1 FROM public.salesman_items i
      WHERE i.customer_id = NEW.customer_id AND lower(i.name) = lower(NEW.name));
    IF v_relabel THEN NEW.batch_no := NEW.batch_no + 1; END IF;
  END LOOP;
  RETURN NEW;
END;
$$;

CREATE FUNCTION public.pos_salesman_qty(p_milli bigint) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  SELECT trim_scale(p_milli / 1000.0)::text;
$$;

CREATE FUNCTION public.pos_salesman_require_owner(p_customer uuid, p_actor text) RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  IF NOT public.pos_bulk_order_is_owner(p_customer, p_actor) THEN
    RAISE EXCEPTION 'Only the owner can do this.' USING ERRCODE = 'insufficient_privilege';
  END IF;
END;
$$;

CREATE FUNCTION public.pos_salesman_sales_json(p_customer uuid, p_to_give boolean) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT COALESCE(jsonb_agg(
      to_jsonb(s) - 'salesman_customer_id' - 'received_at' || jsonb_build_object(
        'customer_id', s.salesman_customer_id, 'item_name', i.name, 'unit', i.unit, 'customer_name', c.name,
        'created_by_name', u.username)
      ORDER BY CASE WHEN p_to_give THEN s.released_at END, s.created_at DESC),
    '[]'::jsonb)
  FROM public.salesman_sales s
  JOIN public.salesman_items i ON i.customer_id = s.customer_id AND i.id = s.item_id
  JOIN public.salesman_customers c
    ON c.customer_id = s.customer_id AND c.id = s.salesman_customer_id
  LEFT JOIN public.pos_users u ON u.customer_id = s.customer_id AND u.id = s.created_by
  WHERE s.customer_id = p_customer
    AND (NOT p_to_give OR (s.released_at IS NOT NULL AND s.given_at IS NULL
      AND s.cancelled_at IS NULL));
$$;

CREATE FUNCTION public.pos_salesman_sync_apply(p_customer uuid, p_limit integer, p_device_fingerprint text, p_result jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  rec record;
  v_actor text;
  v_answer text;
  applied integer := 0;
  rejected integer := 0;
  deferred integer := 0;
  retryable integer := 0;
  v_count integer;
BEGIN
  FOR rec IN
    SELECT entity_type, entity_id, operation, device_id, payload, actor_grant_hash
    FROM public.sync_mirror
    WHERE customer_id = p_customer AND apply_status = 'PENDING'
      AND (entity_type LIKE 'salesman\_%' OR entity_type = 'cash_void')
    ORDER BY CASE entity_type
        WHEN 'salesman_item' THEN 0
        WHEN 'salesman_customer' THEN 0
        WHEN 'salesman_sale' THEN 2
        WHEN 'salesman_payment' THEN 3
        ELSE 1
      END, received_at, entity_id
    LIMIT COALESCE(NULLIF(p_limit, 0), 200)
    FOR UPDATE SKIP LOCKED
  LOOP
    BEGIN
      v_actor := NULL;
      v_answer := NULL;
      IF p_device_fingerprint IS NULL OR btrim(p_device_fingerprint) = ''
         OR rec.device_id IS DISTINCT FROM p_device_fingerprint THEN
        v_answer := 'ACTOR_AUTH_REQUIRED: device identity is not the licensed device.';
      ELSE
        SELECT g.user_id INTO v_actor FROM public.pos_resolve_actor_grant(
          p_customer, rec.actor_grant_hash, p_device_fingerprint) g;
        IF v_actor IS NULL THEN
          v_answer := 'ACTOR_AUTH_REQUIRED: actor grant is missing, expired, revoked, or invalid.';
        END IF;
      END IF;
      IF v_answer IS NULL THEN
        IF upper(rec.operation) = 'DELETE' THEN
          RAISE EXCEPTION 'A device cannot delete a cloud record.';
        END IF;
        IF public.pos_is_demo(p_customer, v_actor) THEN
          UPDATE public.sync_mirror SET apply_status = 'APPLIED', applied_at = now(),
            apply_error = 'Training-account data stays on the till that made it.'
          WHERE customer_id = p_customer AND entity_type = rec.entity_type
            AND entity_id = rec.entity_id;
          CONTINUE;
        END IF;
        v_answer := CASE WHEN rec.entity_type = 'cash_void'
          THEN public.pos_cash_void_sync(p_customer, v_actor, rec.entity_id, rec.payload)
          ELSE public.pos_salesman_sync_row(
            p_customer, v_actor, rec.entity_type, rec.entity_id, rec.payload) END;
      END IF;
      IF v_answer LIKE 'REFUSED: %' THEN
        rejected := rejected + 1;
      ELSIF v_answer IS NOT NULL THEN
        deferred := deferred + 1;
      ELSE
        applied := applied + 1;
      END IF;
      UPDATE public.sync_mirror SET
        apply_status = CASE WHEN v_answer IS NULL THEN 'APPLIED'
          WHEN v_answer LIKE 'REFUSED: %' THEN 'REJECTED' ELSE 'PENDING' END,
        apply_error = regexp_replace(v_answer, '^REFUSED: ', ''),
        applied_at = CASE WHEN v_answer IS NULL OR v_answer LIKE 'REFUSED: %' THEN now() END,
        received_at = CASE WHEN v_answer IS NULL THEN received_at ELSE now() END
      WHERE customer_id = p_customer AND entity_type = rec.entity_type
        AND entity_id = rec.entity_id;
    EXCEPTION WHEN OTHERS THEN
      IF public.pos_sync_error_retryable(SQLSTATE) THEN
        retryable := retryable + 1;
        UPDATE public.sync_mirror SET apply_error = 'RETRYABLE: ' || SQLERRM,
          applied_at = NULL, received_at = now()
        WHERE customer_id = p_customer AND entity_type = rec.entity_type
          AND entity_id = rec.entity_id;
      ELSE
        rejected := rejected + 1;
        UPDATE public.sync_mirror SET apply_status = 'REJECTED', applied_at = now(),
          apply_error = SQLERRM
        WHERE customer_id = p_customer AND entity_type = rec.entity_type
          AND entity_id = rec.entity_id;
      END IF;
    END;
  END LOOP;
  SELECT count(*) INTO v_count FROM public.sync_mirror
  WHERE customer_id = p_customer AND apply_status = 'PENDING';
  RETURN p_result || jsonb_build_object(
    'applied', (p_result->>'applied')::integer + applied,
    'rejected', (p_result->>'rejected')::integer + rejected,
    'deferred', (p_result->>'deferred')::integer + deferred,
    'retryable', COALESCE((p_result->>'retryable')::integer, 0) + retryable,
    'pending', v_count);
END;
$$;

CREATE FUNCTION public.pos_salesman_sync_row(p_customer uuid, p_actor text, p_type text, p_id text, p_payload jsonb) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  r jsonb := p_payload->p_type;
  v_owner boolean := public.pos_bulk_order_is_owner(p_customer, p_actor);
  v_at timestamptz;
  v_made timestamptz;
  v_creator text;
  i public.salesman_items%ROWTYPE;
  s public.salesman_sales%ROWTYPE;
  n public.salesman_sales%ROWTYPE;
  v_step text;
  v_rows integer;
BEGIN
  IF r IS NULL OR jsonb_typeof(r) <> 'object' OR r->>'id' IS DISTINCT FROM p_id THEN
    RAISE EXCEPTION 'The Salesman record is incomplete.';
  END IF;
  IF p_type NOT IN ('salesman_customer', 'salesman_sale') AND NOT v_owner THEN
    PERFORM public.pos_salesman_require_owner(p_customer, p_actor);
  END IF;
  v_at := COALESCE((r->>'updated_at')::timestamptz, now());
  v_made := COALESCE(public.pos_clamp_business_time(r->>'created_at'), now());
  -- An owner's device may send a row a seller made before; keep that name when
  -- it is a real account of this shop.
  v_creator := COALESCE((SELECT u.id FROM public.pos_users u
    WHERE v_owner AND u.customer_id = p_customer AND u.id = r->>'created_by'), p_actor);

  IF p_type = 'salesman_item' THEN
    SELECT * INTO i FROM public.salesman_items WHERE customer_id = p_customer AND id = p_id;
    IF NOT FOUND THEN
      INSERT INTO public.salesman_items (customer_id, id, base_name, batch_no, name, unit,
        selling_price_minor_units, quantity_milliunits, came_at, created_by, created_at, updated_at)
      VALUES (p_customer, p_id, btrim(r->>'base_name'), (r->>'batch_no')::integer,
        btrim(r->>'name'), btrim(r->>'unit'), (r->>'selling_price_minor_units')::bigint,
        (r->>'quantity_milliunits')::bigint, v_made, v_creator, v_made, v_at);
      PERFORM public.pos_salesman_log_item(p_customer, p_actor, true, p_id);
    ELSIF v_at > i.updated_at THEN
      UPDATE public.salesman_items SET
        -- A name another load took meanwhile stays as the server has it.
        name = CASE WHEN EXISTS (SELECT 1 FROM public.salesman_items o
            WHERE o.customer_id = p_customer AND o.id <> p_id
              AND lower(o.name) = lower(btrim(r->>'name')))
          THEN name ELSE btrim(r->>'name') END,
        unit = CASE WHEN EXISTS (SELECT 1 FROM public.salesman_sales o
            WHERE o.customer_id = p_customer AND o.item_id = p_id)
          THEN unit ELSE btrim(r->>'unit') END,
        selling_price_minor_units = (r->>'selling_price_minor_units')::bigint,
        quantity_milliunits = (r->>'quantity_milliunits')::bigint, updated_at = v_at
      WHERE customer_id = p_customer AND id = p_id;
      PERFORM public.pos_salesman_log_item(p_customer, p_actor, false, p_id);
    END IF;
    RETURN NULL;
  END IF;

  IF p_type = 'salesman_customer' THEN
    PERFORM public.pos_require_feature(p_customer, p_actor, 'salesman');
    INSERT INTO public.salesman_customers
      (customer_id, id, name, phone, created_by, created_at, updated_at)
    VALUES (p_customer, p_id, btrim(r->>'name'), NULLIF(r->>'phone', ''),
      v_creator, v_made, v_at)
    ON CONFLICT (customer_id, id) DO NOTHING;
    RETURN NULL;
  END IF;

  IF p_type IN ('salesman_item_cost', 'salesman_adjustment') THEN
    IF NOT EXISTS (SELECT 1 FROM public.salesman_items WHERE customer_id = p_customer
        AND id = CASE WHEN p_type = 'salesman_item_cost' THEN p_id ELSE r->>'item_id' END) THEN
      RETURN 'DEFERRED: the Salesman item has not landed yet.';
    END IF;
    IF p_type = 'salesman_item_cost' THEN
      INSERT INTO public.salesman_item_costs AS k
        (customer_id, id, bought_price_minor_units, updated_by, updated_at)
      VALUES (p_customer, p_id, (r->>'bought_price_minor_units')::bigint, p_actor, v_at)
      ON CONFLICT (customer_id, id) DO UPDATE SET updated_by = EXCLUDED.updated_by,
        bought_price_minor_units = EXCLUDED.bought_price_minor_units,
        updated_at = EXCLUDED.updated_at
      WHERE EXCLUDED.updated_at > k.updated_at;
    ELSE
      INSERT INTO public.salesman_adjustments
        (customer_id, id, item_id, delta_milliunits, reason, created_by, created_at)
      VALUES (p_customer, p_id, r->>'item_id', (r->>'delta_milliunits')::bigint,
        btrim(r->>'reason'), v_creator, v_made)
      ON CONFLICT (customer_id, id) DO NOTHING;
      GET DIAGNOSTICS v_rows = ROW_COUNT;
      IF v_rows > 0 THEN
        PERFORM public.pos_salesman_log_adjustment(p_customer, p_actor, r->>'item_id',
          (r->>'delta_milliunits')::bigint, btrim(r->>'reason'));
      END IF;
    END IF;
    RETURN NULL;
  END IF;

  SELECT * INTO s FROM public.salesman_sales WHERE customer_id = p_customer
    AND id = CASE WHEN p_type = 'salesman_payment' THEN r->>'sale_id' ELSE p_id END;

  IF p_type = 'salesman_payment' THEN
    IF NOT FOUND THEN RETURN 'DEFERRED: the Salesman sale has not landed yet.'; END IF;
    INSERT INTO public.salesman_payments
      (customer_id, id, sale_id, method, amount_minor_units, created_by, created_at, bank_name)
    VALUES (p_customer, p_id, s.id, r->>'method', (r->>'amount_minor_units')::bigint,
      v_creator, v_made, public.pos_bank_name(r->>'method', r->>'bank_name'))
    ON CONFLICT (customer_id, id) DO NOTHING;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    IF v_rows > 0 THEN
      PERFORM public.pos_salesman_log(p_customer, p_actor, 'SALESMAN_SALE_PAID',
        'Paid ' || public.pos_format_br((r->>'amount_minor_units')::bigint) || ' on S-'
          || lpad(s.sale_no::text, GREATEST(5, length(s.sale_no::text)), '0') || ' for '
          || c.name || '.')
      FROM public.salesman_customers c
      WHERE c.customer_id = p_customer AND c.id = s.salesman_customer_id;
    END IF;
    RETURN NULL;
  END IF;

  IF p_type <> 'salesman_sale' THEN RAISE EXCEPTION 'Unknown entity type: %', p_type; END IF;

  IF NOT FOUND THEN
    IF NOT v_owner AND NOT public.pos_user_has_feature(p_customer, p_actor, 'salesman') THEN
      -- The storekeeper gave goods of a sale the server does not know yet.
      PERFORM public.pos_require_any_feature(p_customer, p_actor,
        ARRAY['warehouse', 'warehouse_fill', 'bulk_orders_take']);
      RETURN 'DEFERRED: the Salesman sale has not landed yet.';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.salesman_items
          WHERE customer_id = p_customer AND id = r->>'item_id')
       OR NOT EXISTS (SELECT 1 FROM public.salesman_customers
          WHERE customer_id = p_customer AND id = r->>'customer_id') THEN
      RETURN 'DEFERRED: the item or the customer has not landed yet.';
    END IF;
    INSERT INTO public.salesman_sales (customer_id, id, item_id, salesman_customer_id,
      quantity_milliunits, unit_price_minor_units, created_by, created_at, updated_at)
    VALUES (p_customer, p_id, r->>'item_id', r->>'customer_id',
      (r->>'quantity_milliunits')::bigint, (r->>'unit_price_minor_units')::bigint,
      v_creator, v_made, CASE WHEN v_owner THEN v_at ELSE v_made END)
    RETURNING * INTO s;
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_SALE_ADDED', 'Added', p_id);
  END IF;

  -- The steps only ever move forward: a device that did not know about a step
  -- cannot take it back. A row holds either "given" or "cancelled".
  n := s;
  IF r->>'cancelled_at' IS NOT NULL AND s.cancelled_at IS NULL AND v_owner THEN
    v_step := 'cancel';
  ELSIF r->>'given_at' IS NOT NULL AND s.given_at IS NULL THEN
    v_step := 'give';
  END IF;
  IF (v_step = 'cancel' AND s.given_at IS NOT NULL)
     OR (v_step = 'give' AND s.cancelled_at IS NOT NULL) THEN
    UPDATE public.salesman_sales SET updated_at = GREATEST(updated_at, v_at)
    WHERE customer_id = p_customer AND id = p_id;
    RETURN 'REFUSED: ' || CASE v_step
      WHEN 'cancel' THEN 'The goods are already given.'
      ELSE 'This sale is cancelled.' END;
  END IF;

  IF v_owner THEN
    IF s.released_at IS NULL AND r->>'released_at' IS NOT NULL THEN
      n.released_at := (r->>'released_at')::timestamptz;
      n.released_by := p_actor;
      PERFORM public.pos_salesman_log_sale(
        p_customer, p_actor, 'SALESMAN_SALE_RELEASED', 'Released', p_id);
    END IF;
    IF v_at > s.updated_at AND s.given_at IS NULL AND s.cancelled_at IS NULL
       AND (s.quantity_milliunits, s.unit_price_minor_units, s.salesman_customer_id)
         IS DISTINCT FROM ((r->>'quantity_milliunits')::bigint,
           (r->>'unit_price_minor_units')::bigint, r->>'customer_id') THEN
      IF NOT EXISTS (SELECT 1 FROM public.salesman_customers
          WHERE customer_id = p_customer AND id = r->>'customer_id') THEN
        RETURN 'DEFERRED: the customer has not landed yet.';
      END IF;
      n.quantity_milliunits := (r->>'quantity_milliunits')::bigint;
      n.unit_price_minor_units := (r->>'unit_price_minor_units')::bigint;
      n.salesman_customer_id := r->>'customer_id';
      v_step := COALESCE(v_step, 'edit');
    END IF;
  END IF;
  IF v_step = 'cancel' THEN
    n.cancelled_at := (r->>'cancelled_at')::timestamptz;
    n.cancelled_by := p_actor;
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_SALE_CANCELLED', 'Cancelled', p_id);
  ELSIF v_step = 'give' THEN
    PERFORM public.pos_require_any_feature(p_customer, p_actor,
      ARRAY['warehouse', 'warehouse_fill', 'bulk_orders_take']);
    IF n.released_at IS NULL THEN RAISE EXCEPTION 'This sale is not released.'; END IF;
    n.given_at := (r->>'given_at')::timestamptz;
    n.given_by := p_actor;
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_SALE_GIVEN', 'Gave', p_id);
  END IF;
  -- Always written, so the device gets the server's number and steps back.
  UPDATE public.salesman_sales SET
    quantity_milliunits = n.quantity_milliunits,
    unit_price_minor_units = n.unit_price_minor_units,
    salesman_customer_id = n.salesman_customer_id,
    released_at = n.released_at, released_by = n.released_by,
    given_at = n.given_at, given_by = n.given_by,
    cancelled_at = n.cancelled_at, cancelled_by = n.cancelled_by,
    updated_at = GREATEST(updated_at, v_at)
  WHERE customer_id = p_customer AND id = p_id;
  IF v_step = 'edit' THEN
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_SALE_EDITED', 'Edited', p_id);
  END IF;
  RETURN NULL;
END;
$$;

CREATE FUNCTION public.pos_salesman_to_give(p_customer uuid, p_actor text) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  PERFORM public.pos_require_any_feature(p_customer, p_actor,
    ARRAY['warehouse', 'warehouse_fill', 'bulk_orders_take']);
  RETURN jsonb_build_object('sales', public.pos_salesman_sales_json(p_customer, true));
END;
$$;

CREATE FUNCTION public.pos_salesman_write(p_customer uuid, p_actor text, p_action text, p_body jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_id text := NULLIF(btrim(COALESCE(p_body->>'id', '')), '');
  v_name text := btrim(COALESCE(p_body->>'name', ''));
  v_unit text := btrim(COALESCE(p_body->>'unit', ''));
  v_qty bigint := (p_body->>'quantity_milliunits')::bigint;
  v_price bigint := (p_body->>'price_minor_units')::bigint;
  v_cost bigint := (p_body->>'bought_price_minor_units')::bigint;
  v_cash bigint := COALESCE((p_body->>'cash_minor_units')::bigint, 0);
  v_bank bigint := COALESCE((p_body->>'bank_minor_units')::bigint, 0);
  v_payment text := NULLIF(btrim(COALESCE(p_body->>'payment_id', '')), '');
  v_new boolean;
  v_left bigint;
  v_paid bigint;
  v_buyer text;
  i public.salesman_items%ROWTYPE;
  s public.salesman_sales%ROWTYPE;
BEGIN
  IF p_action = 'create_salesman_sale' THEN
    PERFORM public.pos_require_feature(p_customer, p_actor, 'salesman');
  ELSIF p_action = 'give_salesman_sale' THEN
    PERFORM public.pos_require_any_feature(p_customer, p_actor,
      ARRAY['warehouse', 'warehouse_fill', 'bulk_orders_take']);
  ELSE
    PERFORM public.pos_salesman_require_owner(p_customer, p_actor);
  END IF;
  IF v_id IS NULL THEN RAISE EXCEPTION 'Something is missing. Try again.'; END IF;
  -- One Salesman change at a time in a shop, together with its sync.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));

  IF p_action = 'save_salesman_item' THEN
    IF v_name = '' THEN RAISE EXCEPTION 'Write the item name.'; END IF;
    IF v_unit = '' THEN RAISE EXCEPTION 'Write the unit.'; END IF;
    IF COALESCE(v_qty, 0) <= 0 THEN RAISE EXCEPTION 'Write the quantity.'; END IF;
    IF COALESCE(v_price, -1) < 0 OR v_cost < 0 THEN
      RAISE EXCEPTION 'A price cannot be below zero.';
    END IF;
    SELECT * INTO i FROM public.salesman_items WHERE customer_id = p_customer AND id = v_id;
    v_new := NOT FOUND;
    IF v_new THEN
      IF v_cost IS NULL THEN RAISE EXCEPTION 'Write the bought price.'; END IF;
      INSERT INTO public.salesman_items (customer_id, id, base_name, batch_no, name, unit,
        selling_price_minor_units, quantity_milliunits, came_at, created_by, created_at, updated_at)
      VALUES (p_customer, v_id, v_name, 1, v_name, v_unit, v_price, v_qty,
        now(), p_actor, now(), now());
    ELSE
      IF EXISTS (SELECT 1 FROM public.salesman_items o WHERE o.customer_id = p_customer
          AND o.id <> v_id AND lower(o.name) = lower(v_name)) THEN
        RAISE EXCEPTION 'Another item has this name.';
      END IF;
      IF v_unit <> i.unit AND EXISTS (SELECT 1 FROM public.salesman_sales o
          WHERE o.customer_id = p_customer AND o.item_id = v_id) THEN
        RAISE EXCEPTION 'The unit cannot change after a sale.';
      END IF;
      IF public.pos_salesman_left(p_customer, v_id, NULL) + v_qty - i.quantity_milliunits < 0 THEN
        RAISE EXCEPTION 'More than this quantity is already sold.';
      END IF;
      UPDATE public.salesman_items SET name = v_name, unit = v_unit,
        selling_price_minor_units = v_price, quantity_milliunits = v_qty, updated_at = now()
      WHERE customer_id = p_customer AND id = v_id;
    END IF;
    IF v_cost IS NOT NULL THEN
      INSERT INTO public.salesman_item_costs AS k
        (customer_id, id, bought_price_minor_units, updated_by, updated_at)
      VALUES (p_customer, v_id, v_cost, p_actor, now())
      ON CONFLICT (customer_id, id) DO UPDATE SET updated_by = EXCLUDED.updated_by,
        bought_price_minor_units = EXCLUDED.bought_price_minor_units,
        updated_at = EXCLUDED.updated_at;
    END IF;
    PERFORM public.pos_salesman_log_item(p_customer, p_actor, v_new, v_id);
    RETURN jsonb_build_object('id', v_id);
  END IF;

  IF p_action = 'adjust_salesman_item' THEN
    IF EXISTS (SELECT 1 FROM public.salesman_adjustments
        WHERE customer_id = p_customer AND id = v_id) THEN
      RETURN jsonb_build_object('id', v_id);
    END IF;
    IF COALESCE(v_qty, 0) = 0 THEN RAISE EXCEPTION 'Write the quantity.'; END IF;
    IF btrim(COALESCE(p_body->>'reason', '')) = '' THEN
      RAISE EXCEPTION 'Write the reason.';
    END IF;
    SELECT * INTO i FROM public.salesman_items
    WHERE customer_id = p_customer AND id = p_body->>'item_id';
    IF NOT FOUND THEN RAISE EXCEPTION 'That item could not be found.'; END IF;
    v_left := public.pos_salesman_left(p_customer, i.id, NULL);
    IF v_qty < 0 AND v_left + v_qty < 0 THEN
      RAISE EXCEPTION 'Only % % left.',
        public.pos_salesman_qty(GREATEST(v_left, 0)), i.unit;
    END IF;
    INSERT INTO public.salesman_adjustments
      (customer_id, id, item_id, delta_milliunits, reason, created_by, created_at)
    VALUES (p_customer, v_id, i.id, v_qty, btrim(p_body->>'reason'), p_actor, now());
    PERFORM public.pos_salesman_log_adjustment(
      p_customer, p_actor, i.id, v_qty, btrim(p_body->>'reason'));
    RETURN jsonb_build_object('id', v_id);
  END IF;

  SELECT * INTO s FROM public.salesman_sales WHERE customer_id = p_customer AND id = v_id;
  v_new := NOT FOUND;
  IF p_action = 'create_salesman_sale' AND NOT v_new THEN
    RETURN jsonb_build_object('id', v_id);
  END IF;
  IF p_action <> 'create_salesman_sale' THEN
    IF v_new THEN RAISE EXCEPTION 'That sale could not be found.'; END IF;
    -- A repeated request finds its own step already done.
    IF p_action = 'pay_salesman_sale' AND EXISTS (SELECT 1 FROM public.salesman_payments
        WHERE customer_id = p_customer AND sale_id = v_id
          AND id IN (v_payment || ':CASH', v_payment || ':BANK')) THEN
      RETURN jsonb_build_object('id', v_id);
    END IF;
    IF s.cancelled_at IS NOT NULL THEN RAISE EXCEPTION 'This sale is cancelled.'; END IF;
    IF s.given_at IS NOT NULL AND p_action IN
        ('edit_salesman_sale', 'give_salesman_sale', 'cancel_salesman_sale') THEN
      RAISE EXCEPTION 'The goods are already given.';
    END IF;
  END IF;
  SELECT COALESCE(SUM(amount_minor_units), 0) INTO v_paid FROM public.salesman_payments
  WHERE customer_id = p_customer AND sale_id = v_id;

  IF p_action IN ('create_salesman_sale', 'edit_salesman_sale') THEN
    IF COALESCE(v_qty, 0) <= 0 THEN RAISE EXCEPTION 'Write the quantity.'; END IF;
    IF COALESCE(v_price, -1) < 0 THEN RAISE EXCEPTION 'A price cannot be below zero.'; END IF;
    IF public.pos_salesman_amount(v_qty, v_price) < v_paid THEN
      RAISE EXCEPTION '% is already paid. The total cannot be less.',
        public.pos_format_br(v_paid);
    END IF;
    SELECT * INTO i FROM public.salesman_items
    WHERE customer_id = p_customer
      AND id = CASE WHEN v_new THEN p_body->>'item_id' ELSE s.item_id END;
    IF NOT FOUND THEN RAISE EXCEPTION 'That item could not be found.'; END IF;
    v_left := public.pos_salesman_left(p_customer, i.id, v_id);
    IF v_qty > v_left THEN
      RAISE EXCEPTION 'Only % % left.',
        public.pos_salesman_qty(GREATEST(v_left, 0)), i.unit;
    END IF;
    v_name := btrim(COALESCE(p_body->>'customer_name', ''));
    IF v_name = '' THEN RAISE EXCEPTION 'Choose the customer.'; END IF;
    SELECT c.id INTO v_buyer FROM public.salesman_customers c
    WHERE c.customer_id = p_customer AND lower(c.name) = lower(v_name)
    ORDER BY c.created_at, c.id LIMIT 1;
    IF v_buyer IS NULL THEN
      v_buyer := gen_random_uuid()::text;
      INSERT INTO public.salesman_customers
        (customer_id, id, name, created_by, created_at, updated_at)
      VALUES (p_customer, v_buyer, v_name, p_actor, now(), now());
    END IF;
    IF v_new THEN
      INSERT INTO public.salesman_sales (customer_id, id, item_id, salesman_customer_id,
        quantity_milliunits, unit_price_minor_units, created_by, created_at, updated_at)
      VALUES (p_customer, v_id, i.id, v_buyer, v_qty, v_price, p_actor, now(), now());
    ELSE
      UPDATE public.salesman_sales SET salesman_customer_id = v_buyer,
        quantity_milliunits = v_qty, unit_price_minor_units = v_price, updated_at = now()
      WHERE customer_id = p_customer AND id = v_id;
    END IF;
    PERFORM public.pos_salesman_log_sale(p_customer, p_actor,
      CASE WHEN v_new THEN 'SALESMAN_SALE_ADDED' ELSE 'SALESMAN_SALE_EDITED' END,
      CASE WHEN v_new THEN 'Added' ELSE 'Edited' END, v_id);

  ELSIF p_action = 'release_salesman_sale' THEN
    IF s.released_at IS NOT NULL THEN RAISE EXCEPTION 'Already released.'; END IF;
    UPDATE public.salesman_sales SET released_at = now(), released_by = p_actor,
      updated_at = now() WHERE customer_id = p_customer AND id = v_id;
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_SALE_RELEASED', 'Released', v_id);

  ELSIF p_action = 'give_salesman_sale' THEN
    IF s.released_at IS NULL THEN RAISE EXCEPTION 'This sale is not released.'; END IF;
    UPDATE public.salesman_sales SET given_at = now(), given_by = p_actor,
      updated_at = now() WHERE customer_id = p_customer AND id = v_id;
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_SALE_GIVEN', 'Gave', v_id);

  ELSIF p_action = 'cancel_salesman_sale' THEN
    UPDATE public.salesman_sales SET cancelled_at = now(), cancelled_by = p_actor,
      updated_at = now() WHERE customer_id = p_customer AND id = v_id;
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_SALE_CANCELLED', 'Cancelled', v_id);

  ELSIF p_action = 'pay_salesman_sale' THEN
    IF v_payment IS NULL THEN RAISE EXCEPTION 'Something is missing. Try again.'; END IF;
    IF v_cash < 0 OR v_bank < 0 OR v_cash + v_bank = 0 THEN
      RAISE EXCEPTION 'Write the amount.';
    END IF;
    v_left := public.pos_salesman_amount(s.quantity_milliunits, s.unit_price_minor_units) - v_paid;
    IF v_cash + v_bank > v_left THEN
      RAISE EXCEPTION 'Only % is not paid.', public.pos_format_br(v_left);
    END IF;
    INSERT INTO public.salesman_payments
      (customer_id, id, sale_id, method, amount_minor_units, created_by, created_at, bank_name)
    SELECT p_customer, v_payment || ':' || m.method, v_id, m.method, m.amount, p_actor, now(),
      public.pos_bank_name(m.method, p_body->>'bank_name')
    FROM (VALUES ('CASH', v_cash), ('BANK', v_bank)) AS m(method, amount)
    WHERE m.amount > 0;
    PERFORM public.pos_salesman_log(p_customer, p_actor, 'SALESMAN_SALE_PAID',
      'Paid ' || public.pos_format_br(v_cash + v_bank) || ' on S-'
        || lpad(s.sale_no::text, GREATEST(5, length(s.sale_no::text)), '0') || ' for '
        || c.name || '.')
    FROM public.salesman_customers c
    WHERE c.customer_id = p_customer AND c.id = s.salesman_customer_id;
  ELSE
    RAISE EXCEPTION 'Unknown Salesman action.';
  END IF;
  RETURN jsonb_build_object('id', v_id);
END;
$$;

CREATE FUNCTION public.pos_save_shop_profile(p_customer uuid, p_user text, p_profile jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_row jsonb;
BEGIN
  IF p_customer IS NULL THEN
    RAISE EXCEPTION 'Tenant is required.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.pos_users pu
    WHERE pu.customer_id = p_customer AND pu.id = p_user
      AND pu.role = 'OWNER' AND pu.active AND pu.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Only an active owner can change shop details.'
      USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_profile IS NULL OR jsonb_typeof(p_profile) <> 'object' THEN
    RAISE EXCEPTION 'Shop profile payload is missing.';
  END IF;
  INSERT INTO public.shop_profile
    (customer_id, id, name, phone, address, tin, footer_note, logo_base64, banks,
     updated_at, updated_by, received_at)
  VALUES (
    p_customer, 'shop',
    NULLIF(btrim(COALESCE(p_profile->>'name', '')), ''),
    NULLIF(btrim(COALESCE(p_profile->>'phone', '')), ''),
    NULLIF(btrim(COALESCE(p_profile->>'address', '')), ''),
    NULLIF(btrim(COALESCE(p_profile->>'tin', '')), ''),
    NULLIF(btrim(COALESCE(p_profile->>'footer_note', '')), ''),
    NULLIF(btrim(COALESCE(p_profile->>'logo_base64', '')), ''),
    NULLIF(btrim(COALESCE(p_profile->>'banks', '')), ''),
    now(), p_user, now())
  ON CONFLICT (customer_id, id) DO UPDATE SET
    name = EXCLUDED.name,
    phone = EXCLUDED.phone,
    address = EXCLUDED.address,
    tin = EXCLUDED.tin,
    footer_note = EXCLUDED.footer_note,
    logo_base64 = EXCLUDED.logo_base64,
    banks = EXCLUDED.banks,
    updated_at = EXCLUDED.updated_at,
    updated_by = EXCLUDED.updated_by,
    received_at = EXCLUDED.received_at;
  SELECT to_jsonb(sp) INTO v_row
  FROM public.shop_profile sp
  WHERE sp.customer_id = p_customer AND sp.id = 'shop';
  RETURN jsonb_build_object('shop_profile', v_row);
END;
$$;

CREATE FUNCTION public.pos_seed_fixed_customers() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  INSERT INTO public.pos_customers (customer_id, id, name, created_at, updated_at)
  VALUES (NEW.id, 'giveaway', 'Home/Giveaway', now(), now())
  ON CONFLICT (customer_id, id) DO NOTHING;
  RETURN NEW;
END;
$$;

CREATE FUNCTION public.pos_send_again() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
DECLARE
  v_table text := CASE NEW.entity_type
    WHEN 'product' THEN 'pos_products'
    WHEN 'product_category' THEN 'product_categories'
    WHEN 'store' THEN 'stores'
    WHEN 'user' THEN 'pos_users'
    WHEN 'pos_customer' THEN 'pos_customers'
    WHEN 'bulk_customer' THEN 'bulk_customers'
    WHEN 'faktur_city' THEN 'faktur_cities'
    WHEN 'shop_profile' THEN 'shop_profile'
    WHEN 'bulk_order' THEN 'bulk_orders'
    WHEN 'picklist' THEN 'picklists'
    WHEN 'picklist_item' THEN 'picklist_items'
    WHEN 'cash_void' THEN 'cash_movements'
    WHEN 'salesman_item' THEN 'salesman_items'
    WHEN 'salesman_item_cost' THEN 'salesman_item_costs'
    WHEN 'salesman_customer' THEN 'salesman_customers'
    WHEN 'salesman_sale' THEN 'salesman_sales'
    WHEN 'stock_operation' THEN 'stock_operations'
    WHEN 'store_inventory' THEN 'store_inventory'
  END;
  v_sale text;
  -- Refused, or the answer to it got lost: either way the device passed over
  -- the cloud's own rows while it waited.
  v_all boolean := NEW.apply_status = 'REJECTED' OR NEW.apply_status = OLD.apply_status;
BEGIN
  -- Voided, closed, decided or deleted by somebody else before the device heard
  -- that its own entry arrived.
  IF v_all THEN
    v_table := COALESCE(v_table, CASE NEW.entity_type
      WHEN 'direct_purchase' THEN 'direct_purchases'
      WHEN 'shift' THEN 'shifts'
      WHEN 'void_request' THEN 'void_requests'
    END);
    IF NEW.entity_type = 'product_image' THEN
      UPDATE public.product_images SET received_at = now()
      WHERE customer_id = NEW.customer_id
        AND NEW.entity_id IN (product_id, image_id, product_id || ':' || image_id);
    END IF;
  END IF;
  IF v_table IS NOT NULL THEN
    EXECUTE format('UPDATE public.%I SET received_at = now() WHERE customer_id = $1 AND id = $2', v_table)
      USING NEW.customer_id, NEW.entity_id;
  END IF;
  -- Goods that came back changed the average cost there by its own numbers.
  IF jsonb_typeof(NEW.payload->'stock_movements') = 'array' THEN
    UPDATE public.pos_products SET received_at = now()
    WHERE customer_id = NEW.customer_id AND id IN (
      SELECT m.value->>'product_id' FROM jsonb_array_elements(NEW.payload->'stock_movements') AS m(value)
      WHERE m.value->>'kind' = 'ADJUSTMENT_IN');
  ELSIF NEW.entity_type = 'sale_edit' THEN
    UPDATE public.pos_products SET received_at = now()
    WHERE customer_id = NEW.customer_id AND id IN (
      SELECT l.value->>'product_id'
      FROM jsonb_array_elements((NEW.payload->>'before_json')::jsonb->'lines') AS l(value));
  END IF;
  IF NEW.entity_type = 'store' AND NEW.apply_status = 'REJECTED' THEN
    UPDATE public.store_inventory SET received_at = now()
    WHERE customer_id = NEW.customer_id AND store_id = NEW.entity_id;
  ELSIF NEW.entity_type = 'bulk_order' THEN
    UPDATE public.bulk_order_lines SET received_at = now()
    WHERE customer_id = NEW.customer_id AND order_id = NEW.entity_id;
  ELSIF NEW.entity_type = 'bulk_order_reserve' AND NEW.apply_status = 'REJECTED' THEN
    PERFORM public.pos_faktur_settle(bo.customer_id, bo.created_by, bo.id)
    FROM public.bulk_orders bo
    WHERE bo.customer_id = NEW.customer_id AND bo.id = NEW.payload->>'order_id';
  ELSIF NEW.entity_type = 'purchase_void_request' THEN
    UPDATE public.direct_purchases SET received_at = now()
    WHERE customer_id = NEW.customer_id
      AND id = NEW.payload->'purchase_void_request'->>'purchase_id';
  ELSIF NEW.entity_type = 'purchase_edit' AND v_all THEN
    UPDATE public.pos_products p SET received_at = now()
    FROM public.direct_purchase_lines l
    WHERE l.customer_id = NEW.customer_id AND l.purchase_id = NEW.payload->>'purchase_id'
      AND p.customer_id = l.customer_id AND p.id = l.product_id;
    UPDATE public.pos_products SET received_at = now()
    WHERE customer_id = NEW.customer_id AND id IN (
      SELECT l.value->>'product_id' FROM jsonb_array_elements(NEW.payload->'lines') AS l(value));
    UPDATE public.direct_purchases SET received_at = now()
    WHERE customer_id = NEW.customer_id AND id = NEW.payload->>'purchase_id';
    UPDATE public.direct_purchase_lines SET received_at = now()
    WHERE customer_id = NEW.customer_id AND purchase_id = NEW.payload->>'purchase_id';
  ELSIF NEW.entity_type IN ('sale_edit', 'sale_pickup', 'picklist_item') AND v_all THEN
    v_sale := CASE NEW.entity_type
      WHEN 'sale_edit' THEN NEW.payload->>'sale_id'
      WHEN 'sale_pickup' THEN NEW.payload->'sale_pickup'->>'sale_id'
      ELSE (SELECT sale_id FROM public.picklists WHERE customer_id = NEW.customer_id
        AND id = NEW.payload->'picklist_item'->>'picklist_id') END;
    FOREACH v_table IN ARRAY ARRAY['sale_items', 'sale_payments',
        'sale_revisions', 'sale_payment_changes'] LOOP
      EXECUTE format('UPDATE public.%I SET received_at = now() WHERE customer_id = $1 AND sale_id = $2', v_table)
        USING NEW.customer_id, v_sale;
    END LOOP;
    UPDATE public.sales SET received_at = now()
    WHERE customer_id = NEW.customer_id AND id = v_sale;
  END IF;
  RETURN NULL;
END;
$_$;

CREATE FUNCTION public.pos_send_pickup_to_warehouse(p_customer uuid, p_user text, p_sale_id text, p_lines jsonb, p_warehouse_store text) RETURNS jsonb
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
    SELECT COALESCE(SUM(pk.quantity_milliunits)
                    FILTER (WHERE pk.kind = 'PICKUP'), 0)
         + COALESCE(SUM(pk.quantity_milliunits)
                    FILTER (WHERE pk.kind = 'CANCEL'), 0)
      INTO v_used
    FROM public.sale_pickups pk
    WHERE pk.customer_id = p_customer AND pk.sale_item_id = v_item_id;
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
      unit, unit_price_minor_units, line_total_minor_units,
      sale_item_id, pickup_milliunits, pickup_store_id,
      updated_at, received_at)
    VALUES (
      gen_random_uuid()::text, p_customer, v_picklist,
      v_item.product_name_snapshot, v_ask.qty, 0, v_ask.unit,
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

CREATE FUNCTION public.pos_set_inventory_on_hand(p_customer uuid, p_store_id text, p_product_id text, p_new_on_hand bigint, p_actor_id text, p_reason text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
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
    WHERE p.customer_id = p_customer AND p.id = p_product_id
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

CREATE FUNCTION public.pos_settle_short_fakturs() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  PERFORM public.pos_faktur_settle(NEW.customer_id, bo.created_by, bo.id)
  FROM public.bulk_orders bo
  WHERE bo.customer_id = NEW.customer_id AND bo.store_id = NEW.store_id
    AND bo.id IN (SELECT m.payload->>'order_id' FROM public.sync_mirror m
      WHERE m.customer_id = NEW.customer_id AND m.entity_type = 'bulk_order_reserve'
        AND m.apply_status = 'REJECTED')
    AND EXISTS (SELECT 1 FROM public.bulk_order_lines l
      WHERE l.customer_id = NEW.customer_id AND l.order_id = bo.id
        AND l.product_id = NEW.product_id);
  RETURN NULL;
END;
$$;

CREATE FUNCTION public.pos_setup_owner(p_customer uuid, p_id text, p_username text, p_pw_salt text, p_pw_hash text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE existing_count int;
BEGIN
  -- Serialize first-owner creation per tenant: without this, two concurrent
  -- bootstrap attempts (two tills, or a retry racing the original) can both
  -- pass the count check below and insert two owners.
  PERFORM pg_advisory_xact_lock(
    hashtext('pos_setup_owner'), hashtext(p_customer::text));

  -- Idempotent retry: the same owner id already present means a previous
  -- attempt committed and only the response was lost — but ONLY when the
  -- retry proves it is the same account. The caller must present the same
  -- username and the same stored credential pair; knowing the id and
  -- formatting a replacement hash is not enough for a session.
  IF EXISTS (
    SELECT 1 FROM public.pos_users
    WHERE customer_id = p_customer AND id = p_id
      AND role = 'OWNER' AND deleted_at IS NULL
  ) THEN
    IF EXISTS (
      SELECT 1 FROM public.pos_users
      WHERE customer_id = p_customer AND id = p_id
        AND role = 'OWNER' AND deleted_at IS NULL
        AND lower(username) = lower(p_username)
        AND pw_salt = p_pw_salt
        AND pw_hash = p_pw_hash
    ) THEN
      RETURN;
    END IF;
    RAISE EXCEPTION 'Owner already exists.';
  END IF;

  SELECT count(*) INTO existing_count FROM public.pos_users
   WHERE customer_id = p_customer AND deleted_at IS NULL;
  IF existing_count > 0 THEN
    RAISE EXCEPTION 'Owner already exists.';
  END IF;
  INSERT INTO public.pos_users (id, customer_id, username, role, pw_salt, pw_hash, active, token_version)
  VALUES (p_id, p_customer, p_username, 'OWNER', p_pw_salt, p_pw_hash, true, 0);
END;
$$;

CREATE FUNCTION public.pos_shift_counters(p_customer uuid, p_shift_id text, p_start timestamp with time zone, p_end timestamp with time zone) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT jsonb_build_object(
    'cash_sales', COALESCE(SUM(m.cash) FILTER (WHERE m.kind IN ('SALE', 'REPAID')), 0),
    'bank_sales', COALESCE(SUM(m.bank) FILTER (WHERE m.kind IN ('SALE', 'REPAID')), 0),
    'deposits', COALESCE(SUM(m.cash) FILTER (WHERE m.kind = 'DEPOSIT'), 0),
    'withdrawals', COALESCE(-SUM(m.cash) FILTER (WHERE m.kind IN ('OUT', 'WORKERS')), 0))
  FROM public.pos_drawer_moves m
  WHERE m.customer_id = p_customer AND m.shift_id = p_shift_id
    AND (p_start IS NULL OR m.created_at >= p_start)
    AND (p_end IS NULL OR m.created_at < p_end);
$$;

CREATE FUNCTION public.pos_shift_summary(p_customer uuid, p_shift_id text) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  -- A debt collection is a tender: it belongs in the shift's takings like a
  -- sale. Money given back is on its own lines.
  SELECT jsonb_build_object(
    'cash_sales', COALESCE(SUM(m.cash) FILTER (WHERE m.kind IN ('SALE', 'REPAID')), 0),
    'bank_sales', COALESCE(SUM(m.bank) FILTER (WHERE m.kind IN ('SALE', 'REPAID')), 0),
    'voids', (SELECT COALESCE(SUM(s.total_minor_units), 0) FROM public.sales s
        WHERE s.customer_id = p_customer AND s.status = 'VOIDED'
          AND NOT public.pos_is_demo(p_customer, s.cashier_id)
          AND (s.voided_shift_id = p_shift_id
               OR (s.shift_id = p_shift_id AND s.voided_shift_id IS NULL))),
    'deposits', COALESCE(SUM(m.cash) FILTER (WHERE m.kind = 'DEPOSIT'), 0),
    'withdrawals', COALESCE(-SUM(m.cash) FILTER (WHERE m.kind IN ('OUT', 'WORKERS')), 0),
    'cash_refunds', COALESCE(-SUM(m.cash) FILTER (
        WHERE m.kind IN ('VOID', 'RETURN', 'CANCEL', 'FAKTUR')), 0),
    'bank_refunds', COALESCE(-SUM(m.bank) FILTER (
        WHERE m.kind IN ('VOID', 'RETURN', 'CANCEL', 'FAKTUR')), 0),
    'credit_cash', COALESCE(SUM(m.cash) FILTER (WHERE m.kind = 'REPAID'), 0),
    'credit_bank', COALESCE(SUM(m.bank) FILTER (WHERE m.kind = 'REPAID'), 0),
    'expected_cash', public.pos_expected_cash(p_customer, p_shift_id))
  FROM public.pos_drawer_moves m
  WHERE m.customer_id = p_customer AND m.shift_id = p_shift_id;
$$;

CREATE FUNCTION public.pos_swap_collect_later(p_customer uuid, p_user text, p_sale_id text, p_cancel_lines jsonb, p_new_sale jsonb, p_initial_pickups jsonb DEFAULT NULL::jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  IF jsonb_typeof(p_new_sale->'items') = 'array' AND EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_new_sale->'items') i
    WHERE COALESCE(
      NULLIF(i->>'unit_price_snapshot_minor_units', '')::bigint,
      NULLIF(i->>'unit_price_minor_units', '')::bigint, 0) = 0) THEN
    RAISE EXCEPTION 'Only Home/Giveaway can have a zero price.';
  END IF;
  RETURN public.pos_swap_collect_later_base(
    p_customer, p_user, p_sale_id, p_cancel_lines, p_new_sale, p_initial_pickups);
END;
$$;

CREATE FUNCTION public.pos_swap_collect_later_base(p_customer uuid, p_user text, p_sale_id text, p_cancel_lines jsonb, p_new_sale jsonb, p_initial_pickups jsonb DEFAULT NULL::jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_sale       record;
  v_new        record;
  v_shift      text;
  v_receipt    text;
  v_new_id     text;
  v_refund     bigint;
  v_result     jsonb;
  v_replay     bigint;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.pos_users pu
    WHERE pu.customer_id = p_customer AND pu.id = p_user
      AND pu.role = 'OWNER' AND pu.active AND pu.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Only an active owner can do this.';
  END IF;
  PERFORM public.pos_require_feature(p_customer, p_user, 'pickups');
  IF p_new_sale IS NULL OR jsonb_typeof(p_new_sale) <> 'object'
     OR p_new_sale->'sale' IS NULL
     OR jsonb_typeof(p_new_sale->'sale') <> 'object' THEN
    RAISE EXCEPTION 'Incomplete swap.';
  END IF;
  v_receipt := NULLIF(btrim(p_new_sale->'sale'->>'receipt_number'), '');
  IF v_receipt IS NULL THEN
    RAISE EXCEPTION 'Replacement receipt required.';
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

  -- Idempotent replay: the replacement already booked, so answer from the
  -- durable rows instead of cancelling twice (the CANCEL ledger is
  -- append-only — a second pass would refund the same stock twice).
  v_new_id := NULLIF(btrim(p_new_sale->'sale'->>'id'), '');
  IF v_new_id IS NOT NULL THEN
    SELECT * INTO v_new FROM public.sales ns
    WHERE ns.customer_id = p_customer AND ns.id = v_new_id;
    IF FOUND AND v_new.collect_later
       AND COALESCE(v_new.customer_name, '')
           IS NOT DISTINCT FROM COALESCE(v_sale.customer_name, '') THEN
      SELECT COALESCE(SUM(pk.refund_minor_units), 0) INTO v_replay
      FROM public.sale_pickups pk
      WHERE pk.customer_id = p_customer AND pk.sale_id = p_sale_id
        AND pk.kind = 'CANCEL' AND pk.note = 'SWAP:' || v_receipt;
      RETURN jsonb_build_object(
        'ok', true, 'duplicate', true,
        'refund_minor', v_replay,
        'new_sale_id', v_new.id,
        'new_receipt_number', v_new.receipt_number);
    END IF;
  END IF;

  -- The swap keeps the same customer: the debtor link and the displayed
  -- name must both match the waiting sale.
  IF COALESCE(p_new_sale->'sale'->>'customer_id', '')
       IS DISTINCT FROM COALESCE(v_sale.credit_customer_id, '')
     OR COALESCE(p_new_sale->'sale'->>'customer_name', '')
       IS DISTINCT FROM COALESCE(v_sale.customer_name, '') THEN
    RAISE EXCEPTION 'A swap must keep the same customer.';
  END IF;
  IF COALESCE((p_new_sale->'sale'->>'collect_later')::boolean, false)
     IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'A swap replacement must be collect-later.';
  END IF;

  -- The refund is CASH out of the shared drawer and the replacement lands on
  -- the same open shift, exactly like the till's own open shift.
  SELECT s.id INTO v_shift FROM public.shifts s
  WHERE s.customer_id = p_customer AND s.status = 'OPEN'
  LIMIT 1 FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION
      'Open a shift first: the refund comes from the drawer.';
  END IF;
  IF COALESCE(p_new_sale->'sale'->>'shift_id', '') <> v_shift THEN
    RAISE EXCEPTION 'A swap replacement uses the open shift.';
  END IF;

  v_refund := public.pos_pickup_cancel_core(
    p_customer, p_user, p_sale_id, p_cancel_lines, 'CASH',
    'SWAP:' || v_receipt);

  v_result := public.pos_create_sale(
    p_customer,
    p_user,
    COALESCE(NULLIF(p_new_sale->'sale'->>'device_id', ''), 'swap'),
    v_shift,
    v_receipt,
    p_new_sale->'items',
    upper(COALESCE(p_new_sale->'sale'->>'payment_method', 'CASH')),
    COALESCE((p_new_sale->'sale'->>'discount_minor_units')::bigint, 0),
    COALESCE((p_new_sale->'sale'->>'amount_paid_minor_units')::bigint, 0),
    NULLIF(p_new_sale->'sale'->>'customer_name', ''),
    v_new_id,
    p_new_sale->'payments',
    NULLIF(p_new_sale->'sale'->>'customer_id', ''),
    true,
    p_initial_pickups);

  INSERT INTO public.pos_audit_logs
    (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid(), p_customer, p_user, 'PICKUP_SWAP',
    'Swapped ' || v_sale.receipt_number || ' -> '
    || COALESCE(v_result->>'receipt_number', v_receipt)
    || ', refund ' || v_refund || ' (minor units).', now());

  RETURN jsonb_build_object(
    'ok', true,
    'refund_minor', v_refund,
    'new_sale_id', v_result->>'id',
    'new_receipt_number',
      COALESCE(v_result->>'receipt_number', v_receipt));
END;
$$;

CREATE FUNCTION public.pos_sync_apply(p_customer uuid, p_limit integer DEFAULT 200) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  RETURN public.pos_sync_apply(p_customer, p_limit, NULL);
END;
$$;

CREATE FUNCTION public.pos_sync_apply(p_customer uuid, p_limit integer, p_device_fingerprint text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_result jsonb;
  v_count integer;
  v_dependency_current integer := 0;
  v_conflict_current integer := 0;
  v_owner_rejected integer := 0;
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));

  PERFORM pg_catalog.set_config('pos.inventory_sync', 'on', true);
  v_result := public.pos_sync_apply_inventory_base(
    p_customer, p_limit, p_device_fingerprint);
  v_result := public.pos_salesman_sync_apply(
    p_customer, p_limit, p_device_fingerprint, v_result);

  -- The base store branch has applied lifecycle fields but deliberately does
  -- not write pos_direct_deduction. Resolve the grant again and reject any
  -- attempted classification change not made by an OWNER. This includes a
  -- new store created with the flag set true: its default is false, so it is
  -- still a privileged change. Same-value name/tombstone updates remain valid.
  WITH candidate AS (
    SELECT
      m.entity_id,
      CASE
        WHEN jsonb_typeof(m.payload->'store'->'pos_direct_deduction') = 'boolean'
          THEN (m.payload->'store'->>'pos_direct_deduction')::boolean
        WHEN jsonb_typeof(m.payload->'store'->'pos_direct_deduction') = 'number'
          AND (m.payload->'store'->>'pos_direct_deduction')::numeric IN (0, 1)
          THEN (m.payload->'store'->>'pos_direct_deduction')::numeric = 1
        ELSE NULL
      END AS requested_flag,
      COALESCE(s.pos_direct_deduction, false) AS current_flag,
      actor.role AS actor_role
    FROM public.sync_mirror m
    LEFT JOIN public.stores s
      ON s.customer_id = m.customer_id AND s.id = m.entity_id
    LEFT JOIN LATERAL (
      SELECT resolved.role
      FROM public.pos_resolve_actor_grant(
        p_customer, m.actor_grant_hash, p_device_fingerprint
      ) AS resolved
      LIMIT 1
    ) actor ON true
    WHERE m.customer_id = p_customer
      AND m.entity_type = 'store'
      AND m.apply_status = 'APPLIED'
      AND m.applied_at = now()
  ), rejected AS (
    UPDATE public.sync_mirror m
    SET apply_status = 'REJECTED',
        apply_error = 'OWNER_AUTH_REQUIRED: only an owner may change POS direct-deduction classification.',
        applied_at = NULL,
        received_at = now()
    FROM candidate c
    WHERE m.customer_id = p_customer
      AND m.entity_type = 'store'
      AND m.entity_id = c.entity_id
      AND c.requested_flag IS NOT NULL
      AND c.requested_flag IS DISTINCT FROM c.current_flag
      AND c.actor_role IS DISTINCT FROM 'OWNER'
    RETURNING 1
  )
  SELECT count(*) INTO v_owner_rejected FROM rejected;

  -- Copy classification only for rows that survived the owner gate. Native
  -- SQLite payloads may carry 0/1 while cloud clients carry JSON booleans.
  WITH classified AS (
    SELECT m.entity_id,
      CASE
        WHEN jsonb_typeof(m.payload->'store'->'pos_direct_deduction') = 'boolean'
          THEN (m.payload->'store'->>'pos_direct_deduction')::boolean
        WHEN jsonb_typeof(m.payload->'store'->'pos_direct_deduction') = 'number'
          AND (m.payload->'store'->>'pos_direct_deduction')::numeric IN (0, 1)
          THEN (m.payload->'store'->>'pos_direct_deduction')::numeric = 1
        ELSE NULL
      END AS pos_direct_deduction
    FROM public.sync_mirror m
    WHERE m.customer_id = p_customer
      AND m.entity_type = 'store'
      AND m.apply_status = 'APPLIED'
      AND m.applied_at = now()
  ), updated AS (
    UPDATE public.stores s
    SET pos_direct_deduction = c.pos_direct_deduction
    FROM classified c
    WHERE s.customer_id = p_customer
      AND s.id = c.entity_id
      AND c.pos_direct_deduction IS NOT NULL
      AND s.received_at = now()
    RETURNING 1
  )
  SELECT count(*) INTO v_count FROM updated;

  -- Offline owner changes use the sync outbox instead of the direct pos-api
  -- action, so emit the same durable audit event after the privileged change
  -- has passed the actor-grant role check.
  INSERT INTO public.pos_audit_logs
    (id, customer_id, user_id, action, details, created_at)
  SELECT
    gen_random_uuid(),
    p_customer,
    actor.user_id,
    'STORE_POS_DEDUCTION_UPDATED',
    'Store ' || m.entity_id || ' direct POS deduction ' ||
      CASE
        WHEN jsonb_typeof(m.payload->'store'->'pos_direct_deduction') = 'boolean'
          THEN CASE WHEN (m.payload->'store'->>'pos_direct_deduction')::boolean
            THEN 'enabled' ELSE 'disabled' END
        WHEN jsonb_typeof(m.payload->'store'->'pos_direct_deduction') = 'number'
          THEN CASE WHEN (m.payload->'store'->>'pos_direct_deduction')::numeric = 1
            THEN 'enabled' ELSE 'disabled' END
        ELSE 'unchanged'
      END || ' (offline sync).',
    now()
  FROM public.sync_mirror m
  JOIN public.stores s
    ON s.customer_id = m.customer_id AND s.id = m.entity_id
  CROSS JOIN LATERAL public.pos_resolve_actor_grant(
    p_customer, m.actor_grant_hash, p_device_fingerprint
  ) actor
  WHERE m.customer_id = p_customer
    AND m.entity_type = 'store'
    AND m.apply_status = 'APPLIED'
    AND m.applied_at = now()
    AND actor.role = 'OWNER'
    AND s.received_at = now()
    AND (
      jsonb_typeof(m.payload->'store'->'pos_direct_deduction') = 'boolean'
      OR (
        jsonb_typeof(m.payload->'store'->'pos_direct_deduction') = 'number'
        AND (m.payload->'store'->>'pos_direct_deduction')::numeric IN (0, 1)
      )
    );

  -- auto_picklist is an owner-only store setting, same as
  -- pos_direct_deduction: reject classification changes from non-owners.
  WITH candidate AS (
    SELECT
      m.entity_id,
      CASE
        WHEN jsonb_typeof(m.payload->'store'->'auto_picklist') = 'boolean'
          THEN (m.payload->'store'->>'auto_picklist')::boolean
        WHEN jsonb_typeof(m.payload->'store'->'auto_picklist') = 'number'
          AND (m.payload->'store'->>'auto_picklist')::numeric IN (0, 1)
          THEN (m.payload->'store'->>'auto_picklist')::numeric = 1
        ELSE NULL
      END AS requested_flag,
      COALESCE(s.auto_picklist, false) AS current_flag,
      actor.role AS actor_role
    FROM public.sync_mirror m
    LEFT JOIN public.stores s
      ON s.customer_id = m.customer_id AND s.id = m.entity_id
    LEFT JOIN LATERAL (
      SELECT resolved.role
      FROM public.pos_resolve_actor_grant(
        p_customer, m.actor_grant_hash, p_device_fingerprint
      ) AS resolved
      LIMIT 1
    ) actor ON true
    WHERE m.customer_id = p_customer
      AND m.entity_type = 'store'
      AND m.apply_status = 'APPLIED'
      AND m.applied_at = now()
  ), rejected AS (
    UPDATE public.sync_mirror m
    SET apply_status = 'REJECTED',
        apply_error = 'OWNER_AUTH_REQUIRED: only an owner may change warehouse auto-picklist classification.',
        applied_at = NULL,
        received_at = now()
    FROM candidate c
    WHERE m.customer_id = p_customer
      AND m.entity_type = 'store'
      AND m.entity_id = c.entity_id
      AND c.requested_flag IS NOT NULL
      AND c.requested_flag IS DISTINCT FROM c.current_flag
      AND c.actor_role IS DISTINCT FROM 'OWNER'
    RETURNING 1
  )
  SELECT count(*) INTO v_count FROM rejected;
  v_owner_rejected := v_owner_rejected + v_count;

  -- Propagate auto_picklist only for rows that survived the owner gate.
  WITH classified AS (
    SELECT m.entity_id,
      CASE
        WHEN jsonb_typeof(m.payload->'store'->'auto_picklist') = 'boolean'
          THEN (m.payload->'store'->>'auto_picklist')::boolean
        WHEN jsonb_typeof(m.payload->'store'->'auto_picklist') = 'number'
          AND (m.payload->'store'->>'auto_picklist')::numeric IN (0, 1)
          THEN (m.payload->'store'->>'auto_picklist')::numeric = 1
        ELSE NULL
      END AS auto_picklist
    FROM public.sync_mirror m
    WHERE m.customer_id = p_customer
      AND m.entity_type = 'store'
      AND m.apply_status = 'APPLIED'
      AND m.applied_at = now()
  ), updated AS (
    UPDATE public.stores s
    SET auto_picklist = c.auto_picklist
    FROM classified c
    WHERE s.customer_id = p_customer
      AND s.id = c.entity_id
      AND c.auto_picklist IS NOT NULL
      AND s.received_at = now()
    RETURNING 1
  )
  SELECT count(*) INTO v_count FROM updated;

  -- Audit owner-driven auto_picklist changes that arrived via the outbox.
  INSERT INTO public.pos_audit_logs
    (id, customer_id, user_id, action, details, created_at)
  SELECT
    gen_random_uuid(),
    p_customer,
    actor.user_id,
    'STORE_AUTO_PICKLIST_UPDATED',
    'Store ' || m.entity_id || ' warehouse auto-picklist ' ||
      CASE
        WHEN jsonb_typeof(m.payload->'store'->'auto_picklist') = 'boolean'
          THEN CASE WHEN (m.payload->'store'->>'auto_picklist')::boolean
            THEN 'enabled' ELSE 'disabled' END
        WHEN jsonb_typeof(m.payload->'store'->'auto_picklist') = 'number'
          THEN CASE WHEN (m.payload->'store'->>'auto_picklist')::numeric = 1
            THEN 'enabled' ELSE 'disabled' END
        ELSE 'unchanged'
      END || ' (offline sync).',
    now()
  FROM public.sync_mirror m
  JOIN public.stores s
    ON s.customer_id = m.customer_id AND s.id = m.entity_id
  CROSS JOIN LATERAL public.pos_resolve_actor_grant(
    p_customer, m.actor_grant_hash, p_device_fingerprint
  ) actor
  WHERE m.customer_id = p_customer
    AND m.entity_type = 'store'
    AND m.apply_status = 'APPLIED'
    AND m.applied_at = now()
    AND actor.role = 'OWNER'
    AND s.received_at = now()
    AND (
      jsonb_typeof(m.payload->'store'->'auto_picklist') = 'boolean'
      OR (
        jsonb_typeof(m.payload->'store'->'auto_picklist') = 'number'
        AND (m.payload->'store'->>'auto_picklist')::numeric IN (0, 1)
      )
    );

  -- Requeue a sale whose parent was not present when the first apply pass ran.
  SELECT count(*) INTO v_dependency_current
    FROM public.sync_mirror
    WHERE customer_id = p_customer
      AND entity_type = 'sale'
      AND apply_status = 'REJECTED'
      AND apply_error LIKE 'INVENTORY_DEPENDENCY_MISSING:%'
      AND applied_at = now();
  UPDATE public.sync_mirror
  SET apply_status = 'PENDING', apply_error = NULL,
      applied_at = NULL, received_at = now()
    WHERE customer_id = p_customer
      AND entity_type = 'sale'
      AND apply_status = 'REJECTED'
      AND apply_error LIKE 'INVENTORY_DEPENDENCY_MISSING:%';

  -- A store classification and its first sale may arrive in one sync batch.
  -- Requeue only if the store is now explicitly direct-deduction eligible.
  SELECT count(*) INTO v_count
    FROM public.sync_mirror sm
    WHERE sm.customer_id = p_customer
      AND sm.entity_type = 'sale'
      AND sm.apply_status = 'REJECTED'
      AND sm.apply_error LIKE 'INVENTORY_STORE_NOT_DIRECT:%'
      AND sm.applied_at = now()
      AND NOT EXISTS (
        SELECT 1
        FROM pg_catalog.jsonb_array_elements(sm.payload->'items') AS item(value)
        WHERE jsonb_typeof(item.value) = 'object'
          AND COALESCE(item.value->>'product_id', '') <> 'MANUAL'
          AND NULLIF(btrim(item.value->>'stock_store_id'), '') IS NOT NULL
          AND NOT EXISTS (
            SELECT 1 FROM public.stores s
            WHERE s.customer_id = sm.customer_id
              AND s.id = NULLIF(btrim(item.value->>'stock_store_id'), '')
              AND s.deleted_at IS NULL
              AND s.pos_direct_deduction
          )
      );
  v_dependency_current := v_dependency_current + v_count;
  UPDATE public.sync_mirror sm
  SET apply_status = 'PENDING', apply_error = NULL,
      applied_at = NULL, received_at = now()
    WHERE sm.customer_id = p_customer
      AND sm.entity_type = 'sale'
      AND sm.apply_status = 'REJECTED'
      AND sm.apply_error LIKE 'INVENTORY_STORE_NOT_DIRECT:%'
      AND sm.applied_at = now()
      AND NOT EXISTS (
        SELECT 1
        FROM pg_catalog.jsonb_array_elements(sm.payload->'items') AS item(value)
        WHERE jsonb_typeof(item.value) = 'object'
          AND COALESCE(item.value->>'product_id', '') <> 'MANUAL'
          AND NULLIF(btrim(item.value->>'stock_store_id'), '') IS NOT NULL
          AND NOT EXISTS (
            SELECT 1 FROM public.stores s
            WHERE s.customer_id = sm.customer_id
              AND s.id = NULLIF(btrim(item.value->>'stock_store_id'), '')
              AND s.deleted_at IS NULL
              AND s.pos_direct_deduction
          )
      );

  -- A rejected offline deduction is not a successful inventory sync. Keep its
  -- sale outbox pending and expose the durable conflict id to the owner.
  SELECT count(*) INTO v_conflict_current
    FROM public.sync_mirror sm
    WHERE sm.customer_id = p_customer
      AND sm.entity_type = 'sale'
      AND sm.apply_status = 'APPLIED'
      AND sm.applied_at = now()
      AND EXISTS (
        SELECT 1
        FROM public.stock_movements m
        JOIN public.inventory_sync_conflicts c
          ON c.customer_id = m.customer_id
         AND c.movement_id = m.id
         AND c.status = 'OPEN'
        WHERE m.customer_id = p_customer
          AND m.sale_id = sm.entity_id
          AND m.status = 'REJECTED');
  UPDATE public.sync_mirror sm
  SET apply_status = 'PENDING', applied_at = NULL, received_at = now(),
      apply_error = 'INVENTORY_CONFLICT: ' || COALESCE((
        SELECT string_agg(m.id, ',' ORDER BY m.created_at, m.id)
        FROM public.stock_movements m
        JOIN public.inventory_sync_conflicts c
          ON c.customer_id = m.customer_id
         AND c.movement_id = m.id
         AND c.status = 'OPEN'
        WHERE m.customer_id = p_customer
          AND m.sale_id = sm.entity_id
          AND m.status = 'REJECTED'), 'unresolved')
    WHERE sm.customer_id = p_customer
      AND sm.entity_type = 'sale'
      AND sm.apply_status = 'APPLIED'
      AND sm.applied_at = now()
      AND EXISTS (
        SELECT 1
        FROM public.stock_movements m
        JOIN public.inventory_sync_conflicts c
          ON c.customer_id = m.customer_id
         AND c.movement_id = m.id
         AND c.status = 'OPEN'
        WHERE m.customer_id = p_customer
          AND m.sale_id = sm.entity_id
          AND m.status = 'REJECTED');

  PERFORM pg_catalog.set_config('pos.inventory_sync', 'off', true);

  SELECT count(*) INTO v_count
    FROM public.sync_mirror
    WHERE customer_id = p_customer AND apply_status = 'PENDING';

  v_result := jsonb_build_object(
    'applied', GREATEST(
      (v_result->>'applied')::integer - v_conflict_current - v_owner_rejected,
      0
    ),
    'rejected', GREATEST(
      (v_result->>'rejected')::integer - v_dependency_current,
      0
    ) + v_owner_rejected,
    'pending', v_count,
    'deferred', (v_result->>'deferred')::integer
      + v_dependency_current + v_conflict_current,
    'retryable', (v_result->>'retryable')::integer
  );
  RETURN v_result;
END;
$$;

CREATE FUNCTION public.pos_sync_apply_inventory_base(p_customer uuid, p_limit integer, p_device_fingerprint text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
DECLARE
  rec              record;
  applied          int := 0;
  rejected         int := 0;
  deferred         int := 0;
  retryable        int := 0;
  left_over        int := 0;
  s                jsonb;
  sp               jsonb;
  c                jsonb;
  r                jsonb;
  items            jsonb;
  shift_id         text;
  device           text;
  mv               jsonb;
  vr               jsonb;
  us               jsonb;
  pr               jsonb;
  fc               jsonb;
  fe               jsonb;
  pk               jsonb;
  pi               jsonb;
  pc               jsonb;
  bo               jsonb;
  bt               jsonb;
  bp               jsonb;
  bc               jsonb;
  bcp              jsonb;
  wp               jsonb;
  sale_row         record;
  cat_row          record;
  user_row         record;
  pl_row           text;
  perms            jsonb;
  skipped          int := 0;
  v_actor_id       text;
  v_actor_role     text;
  v_actor_perms    jsonb;
  v_actor_can_costs boolean;
  v_existing_role  text;
  v_entry_status   text;
  v_new_active     bool;
  v_new_deleted    timestamptz;
  v_defer_reason   text;
  v_product_updated_at timestamptz;
  v_created_id     text;
  v_created_role   text;
  v_created_perms  jsonb;
  v_completer_id   text;
  v_completer_role text;
  v_completer_perms jsonb;
  v_deleter_id     text;
  v_deleter_role   text;
  v_deleter_perms  jsonb;
  v_req_status     text;
  v_want_complete  boolean;
  v_want_delete    boolean;
  v_legacy_count   int;
  st               jsonb;
  si               jsonb;
  pimg             jsonb;
  so               jsonb;
  sup              jsonb;
  po               jsonb;
  pol              jsonb;
  rc               jsonb;
  dp               jsonb;
  v_ord_status     text;
  v_row_count      int;
  v_sale_result    jsonb;
  v_move_result    jsonb;
  v_loan           bigint := 0;
  v_business_at    timestamptz;
  v_sent_items     text[] := '{}';
BEGIN
  FOR rec IN
    SELECT entity_type, entity_id, operation, device_id, payload,
           actor_grant_hash, actor_grant_hashes
    FROM public.sync_mirror
    WHERE customer_id = p_customer AND apply_status = 'PENDING'
      AND entity_type NOT LIKE 'salesman\_%' AND entity_type <> 'cash_void'
    -- Parents before children, whatever order they arrived in.
    ORDER BY CASE entity_type
        WHEN 'user'              THEN 0
        WHEN 'product'           THEN 1
        WHEN 'product_category'  THEN 1
        WHEN 'shop_profile'      THEN 2
        WHEN 'store'             THEN 2
        WHEN 'product_image'     THEN 3
        WHEN 'faktur_city'       THEN 3
        WHEN 'store_inventory'   THEN 4
        WHEN 'pos_customer'       THEN 4
        WHEN 'supplier'          THEN 4
        WHEN 'purchase_order'    THEN 5
        WHEN 'stock_operation'   THEN
          CASE WHEN payload->'stock_operation'->>'source_kind' = 'PICKUP_CANCEL' THEN 10 ELSE 5 END
        WHEN 'bulk_customer'    THEN 4
        WHEN 'purchase_receipt'  THEN 6
        WHEN 'direct_purchase'   THEN 6
        WHEN 'shift'             THEN 7
        WHEN 'sale'              THEN 8
        WHEN 'sale_edit'         THEN 9
        WHEN 'sale_pickup'       THEN 9
        WHEN 'bulk_order'        THEN 9
        WHEN 'bulk_order_take'   THEN 10
        WHEN 'bulk_order_reserve' THEN 10
        WHEN 'bulk_order_payment' THEN 10
        WHEN 'cash_movement'     THEN 9
        WHEN 'credit_repayment'   THEN 9
        WHEN 'void_request'      THEN 10
        WHEN 'bulk_customer_price' THEN 5
        WHEN 'purchase_edit'       THEN 7
        WHEN 'purchase_void_request' THEN 8
        WHEN 'workers_pay_entry'   THEN 11
        WHEN 'picklist'          THEN 12
        WHEN 'picklist_item'     THEN 13
        ELSE 14
      END, received_at, entity_id
    LIMIT COALESCE(NULLIF(p_limit, 0), 200)
    FOR UPDATE SKIP LOCKED
  LOOP
    BEGIN
      v_defer_reason := NULL;
      v_actor_id := NULL;
      v_actor_role := NULL;
      v_actor_perms := '[]'::jsonb;

      -- ---------------------------------------------------------------
      -- Resolve the human actor. A licence authenticates the DEVICE, not a
      -- person; only a server-issued grant names the user. The grant must
      -- belong to this tenant, this device, and be live.
      -- ---------------------------------------------------------------
      IF p_device_fingerprint IS NULL
         OR btrim(p_device_fingerprint) = ''
         OR rec.device_id IS DISTINCT FROM p_device_fingerprint THEN
        v_defer_reason :=
          'ACTOR_AUTH_REQUIRED: device identity is not the licensed device.';
      ELSIF rec.actor_grant_hash IS NULL
            OR btrim(rec.actor_grant_hash) = '' THEN
        v_defer_reason :=
          'ACTOR_AUTH_REQUIRED: no actor grant was presented for this entry.';
      ELSE
        SELECT g.user_id, g.role, g.permissions
          INTO v_actor_id, v_actor_role, v_actor_perms
        FROM public.pos_resolve_actor_grant(
          p_customer, rec.actor_grant_hash, p_device_fingerprint) g;
        IF v_actor_id IS NULL THEN
          v_defer_reason :=
            'ACTOR_AUTH_REQUIRED: actor grant is expired, revoked, or invalid.';
        END IF;
      END IF;

      IF v_defer_reason IS NOT NULL THEN
        -- Leave the row PENDING so the client keeps its outbox entry and can
        -- retry after acquiring a grant. Moving received_at to now() keeps a
        -- large deferred backlog from starving later rows.
        UPDATE public.sync_mirror
        SET apply_error = v_defer_reason,
            applied_at = NULL,
            received_at = now()
        WHERE customer_id = p_customer
          AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
        deferred := deferred + 1;
        CONTINUE;
      END IF;

      -- A device may only delete master data it owns the lifecycle of. Ledger
      -- rows are immutable money and are refused below as they always were.
      IF upper(rec.operation) = 'DELETE' THEN
        RAISE EXCEPTION 'A device cannot delete a cloud record.';
      END IF;

      -- A training account's money stays on the till that rang it up. The
      -- actor is now the resolved grant user, never a payload claim.
      IF rec.entity_type IN (
           'sale', 'sale_edit', 'shift', 'cash_movement', 'void_request') THEN
        IF public.pos_is_demo(p_customer, v_actor_id) THEN
          skipped := skipped + 1;
          UPDATE public.sync_mirror
          SET apply_status = 'APPLIED', applied_at = now(),
              apply_error = 'Training-account data stays on the till that made it.'
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          CONTINUE;
        END IF;
      END IF;

      -- A sale can wait one pass (its store is allowed to sell
      -- only after this loop). Its edit, void request or pickup waits with it
      -- instead of being refused for good.
      IF rec.entity_type IN ('sale_edit', 'void_request', 'sale_pickup')
         AND EXISTS (
           SELECT 1 FROM public.sync_mirror m
           WHERE m.customer_id = p_customer AND m.entity_type = 'sale'
             AND (m.apply_status = 'PENDING'
               OR (m.applied_at = now() AND m.apply_error LIKE 'INVENTORY\_%'))
             AND m.entity_id = COALESCE(rec.payload->>'sale_id',
               rec.payload->rec.entity_type->>'sale_id')) THEN
        UPDATE public.sync_mirror
        SET apply_error = 'DEFERRED: sale has not landed yet.',
            received_at = now()
        WHERE customer_id = p_customer
          AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
        deferred := deferred + 1;
        CONTINUE;
      END IF;

      IF rec.entity_type IN ('stock_operation', 'store_inventory', 'direct_purchase',
           'purchase_edit', 'purchase_order', 'purchase_receipt', 'bulk_order') THEN
        PERFORM public.pos_reopen_used_stores(p_customer, rec.payload);
      END IF;

      IF rec.entity_type = 'sale' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'pos');
        s := rec.payload->'sale';
        items := rec.payload->'items';
        IF s IS NULL OR jsonb_typeof(s) <> 'object' THEN
          RAISE EXCEPTION 'Sale payload is missing its header.';
        END IF;
        IF items IS NULL OR jsonb_typeof(items) <> 'array'
           OR jsonb_array_length(items) = 0 THEN
          RAISE EXCEPTION 'Sale payload has no line items.';
        END IF;
        device  := COALESCE(NULLIF(s->>'device_id', ''),
                            NULLIF(rec.device_id, ''), 'sync');
        -- The till owns the drawer: land the device's sale on the tenant's
        -- current open shift. pos_create_sale recomputes every figure.
        shift_id := public.pos_ensure_shift(p_customer, v_actor_id, NULL);
        -- Berari (walk-in) pays in full; never on credit.
        v_loan := 0;
        IF rec.payload->'payments' IS NOT NULL
           AND jsonb_typeof(rec.payload->'payments') = 'array'
           AND jsonb_array_length(rec.payload->'payments') > 0 THEN
          SELECT COALESCE(SUM((p.value->>'amount_minor_units')::bigint), 0)
            INTO v_loan
          FROM pg_catalog.jsonb_array_elements(rec.payload->'payments') AS p(value)
          WHERE upper(COALESCE(p.value->>'method', '')) = 'LOAN';
        ELSIF upper(COALESCE(s->>'payment_method', 'CASH')) = 'LOAN' THEN
          v_loan := COALESCE((s->>'total_minor_units')::bigint, 0);
        END IF;
        IF s->>'customer_id' = 'giveaway' THEN
          IF v_loan > 0
            OR COALESCE((s->>'collect_later')::boolean,false)
            OR COALESCE(btrim(items->0->>'notes'),'') = ''
          THEN RAISE EXCEPTION 'Home/Giveaway needs a reason, and no loan or ቀሪ እቃ.'; END IF;
        END IF;
        IF v_loan > 0 AND s->>'customer_id' = 'walk-in' THEN
          RAISE EXCEPTION 'Berari pays in full. Pick a saved customer to leave money on loan.';
        END IF;
        v_sale_result := public.pos_create_sale(
          p_customer,
          v_actor_id,
          device,
          shift_id,
          s->>'receipt_number',
          items,
          upper(COALESCE(s->>'payment_method', 'CASH')),
          COALESCE((s->>'discount_minor_units')::bigint, 0),
          COALESCE((s->>'amount_paid_minor_units')::bigint, 0),
          NULLIF(s->>'customer_name', ''),
          rec.entity_id,
          rec.payload->'payments',
          NULLIF(s->>'customer_id', ''),
          COALESCE((s->>'collect_later')::boolean, false),
          rec.payload->'pickups');
        -- A sale rung up offline belongs to the day the till made
        -- it, not the day it reached the cloud. Keep the device's time,
        -- clamped to [received - 7 days, received + 10 minutes] so a wrong
        -- clock cannot move money far into the past or the future. Only a
        -- newly booked sale is restamped; a replay leaves the first booking.
        IF NOT COALESCE((v_sale_result->>'duplicate')::boolean, false) THEN
          v_business_at := public.pos_clamp_business_time(s->>'created_at');
          IF v_business_at IS NOT NULL THEN
            UPDATE public.sales SET created_at = v_business_at
            WHERE customer_id = p_customer AND id = v_sale_result->>'id';
            UPDATE public.sale_payments SET created_at = v_business_at
            WHERE customer_id = p_customer AND sale_id = v_sale_result->>'id';
          END IF;
        END IF;

      ELSIF rec.entity_type = 'sale_edit' THEN
        -- A finished-sale edit needs no approval. The resolved grant
        -- user is recorded as edited_by data only; the edit itself
        -- recomputes every figure in pos_sale_edit_apply_core, and a
        -- refused edit is a per-entry rejection via the loop's handler.
        PERFORM public.pos_require_any_feature(
          p_customer, v_actor_id, ARRAY['pos', 'history']);
        PERFORM public.pos_sale_edit_apply_core(p_customer, v_actor_id, rec.payload);
      ELSIF rec.entity_type = 'sale_pickup' THEN
        -- Append-only collect-later rows. The parent sale and line must
        -- already be local; a replay is a no-op, never an update.
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'pickups');
        sp := rec.payload->'sale_pickup';
        IF sp IS NULL OR jsonb_typeof(sp) <> 'object' THEN
          RAISE EXCEPTION 'Sale pickup payload is missing.';
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.sales
          WHERE customer_id = p_customer AND id = sp->>'sale_id') THEN
          RAISE EXCEPTION 'Sale pickup parent sale has not landed.';
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.sale_items
          WHERE customer_id = p_customer AND id = sp->>'sale_item_id') THEN
          RAISE EXCEPTION 'Sale pickup parent line has not landed.';
        END IF;
        PERFORM public.pos_pickup_sync_check(p_customer, rec.entity_id, rec.payload);
        INSERT INTO public.sale_pickups
          (customer_id, id, sale_id, sale_item_id, kind, quantity_milliunits,
           refund_minor_units, refund_method, shift_id, created_by,
           created_at, note, received_at, bank_name)
        VALUES (
          p_customer,
          rec.entity_id,
          sp->>'sale_id',
          sp->>'sale_item_id',
          upper(sp->>'kind'),
          (sp->>'quantity_milliunits')::bigint,
          COALESCE((sp->>'refund_minor_units')::bigint, 0),
          NULLIF(sp->>'refund_method', ''),
          -- Cash given back leaves a drawer that exists here (see pay_core).
          CASE WHEN NULLIF(sp->>'refund_method', '') IS DISTINCT FROM 'CASH' THEN NULL
               WHEN EXISTS (SELECT 1 FROM public.shifts sh
                 WHERE sh.customer_id = p_customer AND sh.id = sp->>'shift_id') THEN sp->>'shift_id'
               WHEN EXISTS (SELECT 1 FROM public.sale_pickups k
                 WHERE k.customer_id = p_customer AND k.id = rec.entity_id) THEN NULL
               ELSE public.pos_ensure_shift(p_customer, v_actor_id, NULL) END,
          -- The verified pusher owns the row server-side; the payload's own
          -- created_by is device metadata, not authority.
          v_actor_id,
          COALESCE(NULLIF(sp->>'created_at', '')::timestamptz, now()),
          NULLIF(sp->>'note', ''),
          COALESCE(NULLIF(rec.payload->>'received_at', '')::timestamptz, now()),
          public.pos_bank_name(sp->>'refund_method', sp->>'bank_name'))
        ON CONFLICT (customer_id, id) DO NOTHING;
        v_sent_items := array_append(v_sent_items, sp->>'sale_item_id');

      ELSIF rec.entity_type = 'bulk_order' THEN
        -- Mutable order + lines. Parents (pos customer, store) must have
        -- landed; the core function re-checks every business rule.
        bo := rec.payload->'bulk_order';
        IF bo IS NULL OR jsonb_typeof(bo) <> 'object' THEN
          RAISE EXCEPTION 'Bulk order payload is missing.';
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.pos_customers pc
          WHERE pc.customer_id = p_customer
            AND pc.id = bo->>'customer_id'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: bulk order customer has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.stores st
          WHERE st.customer_id = p_customer
            AND st.id = bo->>'store_id'
            AND st.deleted_at IS NULL
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: bulk order store has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        PERFORM public.pos_faktur_sync(p_customer, v_actor_id, rec.payload);

      ELSIF rec.entity_type = 'bulk_order_reserve' THEN
        -- The reserve operation built at faktur create/edit/cancel.
        -- Defer until the order has landed; reserve_core replays it once.
        IF NOT EXISTS (
          SELECT 1 FROM public.bulk_orders o
          WHERE o.customer_id = p_customer
            AND o.id = rec.payload->>'order_id'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: bulk order has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF EXISTS (SELECT 1 FROM public.sync_mirror m
          WHERE m.customer_id = p_customer AND m.entity_type = 'bulk_order'
            AND m.entity_id = rec.payload->>'order_id' AND m.apply_status = 'REJECTED'
            AND m.device_id = rec.device_id) THEN
          RAISE EXCEPTION 'The change of this faktur was refused.';
        END IF;
        PERFORM public.pos_bulk_order_reserve_core(
          p_customer, v_actor_id, rec.payload);
        PERFORM public.pos_faktur_settle(p_customer, v_actor_id, rec.payload->>'order_id');

      ELSIF rec.entity_type = 'bulk_order_take' THEN
        -- Takes/LATER/returns carry NO stock operation.
        bt := rec.payload->'bulk_order_take';
        IF bt IS NULL OR jsonb_typeof(bt) <> 'object' THEN
          RAISE EXCEPTION 'Faktur take payload is missing.';
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.bulk_orders o
          WHERE o.customer_id = p_customer AND o.id = bt->>'order_id'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: bulk order has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.bulk_order_lines l
          WHERE l.customer_id = p_customer AND l.id = bt->>'line_id'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: bulk order line has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        -- What this device gave was refused, so its return has nothing to undo.
        IF bt->>'kind' = 'RETURN' AND EXISTS (SELECT 1 FROM public.sync_mirror m
          WHERE m.customer_id = p_customer AND m.entity_type = 'bulk_order_take'
            AND m.apply_status = 'REJECTED' AND m.device_id = rec.device_id
            AND m.payload->'bulk_order_take'->>'line_id' = bt->>'line_id'
            AND m.payload->'bulk_order_take'->>'kind' = 'TAKE'
            AND m.received_at > (bt->>'created_at')::timestamptz) THEN
          RAISE EXCEPTION 'Return exceeds the taken quantity.';
        END IF;
        PERFORM public.pos_bulk_order_take_core(
          p_customer, v_actor_id, rec.payload, true);

      ELSIF rec.entity_type = 'bulk_order_payment' THEN
        -- Payment/refund row. The order (and its shift, for CASH) must
        -- have landed; pay_core recomputes the allocation server-side.
        bp := rec.payload->'bulk_order_payment';
        IF bp IS NULL OR jsonb_typeof(bp) <> 'object' THEN
          RAISE EXCEPTION 'Bulk order payment payload is missing.';
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.bulk_orders o
          WHERE o.customer_id = p_customer AND o.id = bp->>'order_id'
        ) OR (bp->>'kind' = 'UNDO' AND EXISTS (
          -- The payment it takes back is still waiting itself.
          SELECT 1 FROM public.sync_mirror m
          WHERE m.customer_id = p_customer AND m.entity_type = 'bulk_order_payment'
            AND 'undo:' || m.entity_id = rec.entity_id AND m.apply_status = 'PENDING'
        )) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: bulk order has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        PERFORM public.pos_bulk_order_pay_core(
          p_customer, v_actor_id, rec.payload, true);

      ELSIF rec.entity_type = 'shop_profile' THEN
        -- Shop print header: mutable, owner-only, newest-wins by updated_at.
        IF v_actor_role IS DISTINCT FROM 'OWNER' THEN
          UPDATE public.sync_mirror
          SET apply_status = 'REJECTED',
              apply_error = 'OWNER_AUTH_REQUIRED: only an owner may change shop details.',
              applied_at = NULL,
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          rejected := rejected + 1;
          CONTINUE;
        END IF;
        sp := rec.payload->'shop_profile';
        IF sp IS NULL OR jsonb_typeof(sp) <> 'object' THEN
          RAISE EXCEPTION 'Shop profile payload is missing.';
        END IF;
        INSERT INTO public.shop_profile
          (customer_id, id, name, phone, address, tin, footer_note,
           logo_base64, banks, updated_at, updated_by, received_at)
        VALUES (
          p_customer, 'shop',
          NULLIF(btrim(COALESCE(sp->>'name', '')), ''),
          NULLIF(btrim(COALESCE(sp->>'phone', '')), ''),
          NULLIF(btrim(COALESCE(sp->>'address', '')), ''),
          NULLIF(btrim(COALESCE(sp->>'tin', '')), ''),
          NULLIF(btrim(COALESCE(sp->>'footer_note', '')), ''),
          NULLIF(btrim(COALESCE(sp->>'logo_base64', '')), ''),
          NULLIF(btrim(COALESCE(sp->>'banks', '')), ''),
          COALESCE(NULLIF(sp->>'updated_at', '')::timestamptz, now()),
          v_actor_id,
          now())
        ON CONFLICT (customer_id, id) DO UPDATE SET
          name = EXCLUDED.name,
          phone = EXCLUDED.phone,
          address = EXCLUDED.address,
          tin = EXCLUDED.tin,
          footer_note = EXCLUDED.footer_note,
          logo_base64 = EXCLUDED.logo_base64,
          banks = EXCLUDED.banks,
          updated_at = EXCLUDED.updated_at,
          updated_by = EXCLUDED.updated_by,
          received_at = EXCLUDED.received_at
        WHERE EXCLUDED.updated_at >= public.shop_profile.updated_at;

      ELSIF rec.entity_type = 'pos_customer' THEN
        -- A customer is mutable master data, so the newest payload wins
        -- -- but only when it is genuinely newer, and only for an actor allowed
        -- to use the POS. A replayed older push must never overwrite a newer
        -- edit made on another device; a tie keeps the stored row.
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'pos');
        c := rec.payload->'customer';
        IF c IS NULL OR jsonb_typeof(c) <> 'object' THEN
          RAISE EXCEPTION 'Customer payload is missing.';
        END IF;
        -- Fixed customers cannot be removed.
        IF rec.entity_id IN ('walk-in', 'giveaway')
           AND NULLIF(c->>'deleted_at', '') IS NOT NULL THEN
          IF rec.entity_id = 'walk-in' THEN
            RAISE EXCEPTION 'Berari cannot be removed.';
          ELSE
            RAISE EXCEPTION 'Home/Giveaway cannot be removed.';
          END IF;
        END IF;
        -- Removing a customer requires an owner and no open fakturs.
        IF NULLIF(c->>'deleted_at', '') IS NOT NULL THEN
          IF v_actor_role IS DISTINCT FROM 'OWNER' THEN
            RAISE EXCEPTION 'Only an owner can remove a customer.';
          END IF;
          PERFORM 1 FROM public.pos_customers pc
          WHERE pc.customer_id = p_customer AND pc.id = rec.entity_id
          FOR UPDATE;
          IF EXISTS (
            SELECT 1 FROM public.bulk_orders o
            WHERE o.customer_id = p_customer AND o.pos_customer_id = rec.entity_id
              AND o.archived_at IS NULL AND o.cancelled_at IS NULL
          ) THEN
            RAISE EXCEPTION 'This customer still has an open faktur.';
          END IF;
        END IF;
        INSERT INTO public.pos_customers
          (customer_id, id, name, phone, notes, created_at, updated_at, deleted_at)
        VALUES (
          p_customer,
          rec.entity_id,
          -- The name is fixed; an older device's name is ignored.
          CASE WHEN rec.entity_id = 'walk-in' THEN 'Berari'
               WHEN rec.entity_id = 'giveaway' THEN 'Home/Giveaway'
               ELSE NULLIF(c->>'name', '') END,
          CASE WHEN rec.entity_id IN ('walk-in', 'giveaway') THEN NULL
               ELSE NULLIF(c->>'phone', '') END,
          NULLIF(c->>'notes', ''),
          COALESCE(NULLIF(c->>'created_at', '')::timestamptz, now()),
          COALESCE(NULLIF(c->>'updated_at', '')::timestamptz, now()),
          NULLIF(c->>'deleted_at', '')::timestamptz)
        ON CONFLICT (customer_id, id) DO UPDATE SET
          name = EXCLUDED.name,
          phone = EXCLUDED.phone,
          notes = EXCLUDED.notes,
          updated_at = EXCLUDED.updated_at,
          deleted_at = EXCLUDED.deleted_at
        WHERE public.pos_customers.updated_at IS NULL
           OR EXCLUDED.updated_at > public.pos_customers.updated_at;

      ELSIF rec.entity_type = 'credit_repayment' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'pos');
        r := rec.payload->'repayment';
        IF r IS NULL OR jsonb_typeof(r) <> 'object' THEN
          RAISE EXCEPTION 'Repayment payload is missing.';
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.pos_customers pc
          WHERE pc.customer_id = p_customer
            AND pc.id = r->>'customer_id'
            AND pc.deleted_at IS NULL
        ) THEN
          RAISE EXCEPTION 'Repayment names an unknown credit customer.';
        END IF;
        -- The cash leg of a collection lands in the drawer, so it must
        -- belong to a shift that is open on the cloud. Re-home the row onto
        -- the server's open shift the way sales and cash movements already
        -- are: the device's shift id is only a hint and is often a shift the
        -- cloud has since closed. A bank-only collection has no drawer leg
        -- and needs no shift at all.
        IF COALESCE((r->>'cash_minor_units')::bigint, 0) < 0
           OR COALESCE((r->>'bank_minor_units')::bigint, 0) < 0
           OR rec.entity_id LIKE 'refund:%' THEN
          RAISE EXCEPTION
            'Refunds are recorded by the void itself and cannot be pushed.';
        END IF;
        IF COALESCE((r->>'cash_minor_units')::bigint, 0) <> 0 THEN
          shift_id := public.pos_ensure_shift(p_customer, v_actor_id, NULL);
        ELSE
          shift_id := NULL;
        END IF;
        -- Append-only ledger: a replayed push is a no-op, never a second
        -- collection. created_by is the RESOLVED actor, never a payload claim:
        -- a device cannot attribute a collection to somebody else.
        INSERT INTO public.credit_repayments
          (customer_id, id, pos_customer_id, cash_minor_units,
           bank_minor_units, note, shift_id, created_by, created_at)
        VALUES (
          p_customer,
          rec.entity_id,
          r->>'customer_id',
          COALESCE((r->>'cash_minor_units')::bigint, 0),
          COALESCE((r->>'bank_minor_units')::bigint, 0),
          NULLIF(r->>'note', ''),
          shift_id,
          v_actor_id,
          COALESCE(NULLIF(r->>'created_at', '')::timestamptz, now()))
        ON CONFLICT (customer_id, id) DO NOTHING;

      ELSIF rec.entity_type = 'cash_movement' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'register');
        mv := rec.payload->'cash_movement';
        IF mv IS NULL OR jsonb_typeof(mv) <> 'object' THEN
          RAISE EXCEPTION 'Cash movement payload is missing.';
        END IF;
        shift_id := public.pos_ensure_shift(
          p_customer, v_actor_id, NULL);
        v_move_result := public.pos_add_cash_movement(
          p_customer,
          v_actor_id,
          shift_id,
          upper(COALESCE(mv->>'type', '')),
          abs(COALESCE((mv->>'amount_minor_units')::bigint, 0)),
          mv->>'reason',
          NULLIF(mv->>'photo', ''),
          rec.entity_id,
          NULLIF(mv->>'purpose', ''));
        -- Same business-time rule as sales.
        IF NOT COALESCE((v_move_result->>'duplicate')::boolean, false) THEN
          v_business_at := public.pos_clamp_business_time(mv->>'created_at');
          IF v_business_at IS NOT NULL THEN
            UPDATE public.cash_movements SET created_at = v_business_at
            WHERE customer_id = p_customer AND id = v_move_result->>'id';
          END IF;
        END IF;

        -- A pushed cash_movement may carry a PENDING void request as
        -- data, but never a decision: APPROVED/REJECTED and the voided_by/
        -- voided_at stamps only arrive through the pos-api JWT actions.
        IF upper(COALESCE(mv->>'void_status', '')) = 'PENDING' THEN
          UPDATE public.cash_movements
             SET void_status = 'PENDING',
                 void_reason = NULLIF(mv->>'void_reason', ''),
                 void_requested_by = NULLIF(mv->>'void_requested_by', ''),
                 void_requested_at = COALESCE(
                   (mv->>'void_requested_at')::timestamptz, now())
           WHERE customer_id = p_customer AND id = v_move_result->>'id'
             AND void_status IS NULL;
        END IF;
      ELSIF rec.entity_type = 'void_request' THEN
        PERFORM public.pos_require_any_feature(
          p_customer, v_actor_id,
          ARRAY['pos', 'history', 'register_history']);
        vr := rec.payload->'void_request';
        IF vr IS NULL OR jsonb_typeof(vr) <> 'object' THEN
          RAISE EXCEPTION 'Void request payload is missing.';
        END IF;
        SELECT id, status INTO sale_row FROM public.sales
        WHERE customer_id = p_customer AND id = vr->>'sale_id';
        IF NOT FOUND THEN
          RAISE EXCEPTION 'The sale this void request names is not in the cloud.';
        END IF;
        IF sale_row.status <> 'COMPLETED' THEN
          NULL;
        END IF;
        -- Owner decision 2026-12-13: a void of a part-repaid credit sale is
        -- allowed; the owner confirms a refund when approving.
        INSERT INTO public.void_requests (id, customer_id, sale_id, requested_by,
          reason, status, created_at, received_at, decided_by, decided_at)
        SELECT rec.entity_id, p_customer, s.id, v_actor_id, COALESCE(vr->>'reason', ''),
          CASE WHEN s.status = 'VOIDED' THEN 'APPROVED' WHEN w.id IS NULL THEN 'PENDING' ELSE 'REJECTED' END,
          COALESCE((vr->>'created_at')::timestamptz, now()), now(),
          CASE WHEN s.status = 'VOIDED' THEN s.voided_by WHEN w.id IS NOT NULL THEN w.requested_by END,
          CASE WHEN s.status = 'VOIDED' OR w.id IS NOT NULL THEN now() END
        FROM public.sales s LEFT JOIN public.void_requests w ON w.customer_id = s.customer_id
          AND w.sale_id = s.id AND w.status = 'PENDING'
        WHERE s.customer_id = p_customer AND s.id = sale_row.id
        ON CONFLICT (customer_id, id) DO NOTHING;

      ELSIF rec.entity_type = 'shift' THEN
        PERFORM public.pos_require_any_feature(p_customer, v_actor_id, ARRAY['register','pos']);
        us := rec.payload->'shift';
        IF us IS NULL OR jsonb_typeof(us) <> 'object' THEN
          RAISE EXCEPTION 'Shift payload is missing.';
        END IF;
        IF upper(COALESCE(us->>'status', 'OPEN')) = 'OPEN' THEN
          PERFORM public.pos_ensure_shift(
            p_customer, v_actor_id,
            COALESCE(NULLIF(us->>'device_id', ''),
                     NULLIF(rec.device_id, ''), 'sync'));
        END IF;

      -- =====================================================================
      -- Master data
      -- =====================================================================

      ELSIF rec.entity_type = 'user' THEN
        -- Account provisioning is an OWNER action. A device may create a
        -- CASHIER (offline provisioning) and edit non-credential fields of an
        -- existing CASHIER, but it may never create/promote an OWNER, touch an
        -- OWNER row, change the demo account, or replace an existing
        -- credential. Credential changes go through live pos-api only.
        IF v_actor_role IS DISTINCT FROM 'OWNER' THEN
          RAISE EXCEPTION 'Only an owner can provision or change accounts.';
        END IF;
        us := rec.payload->'user';
        IF us IS NULL OR jsonb_typeof(us) <> 'object' THEN
          RAISE EXCEPTION 'User payload is missing.';
        END IF;
        IF NULLIF(us->>'username', '') IS NULL THEN
          RAISE EXCEPTION 'Account payload has no login name.';
        END IF;
        IF upper(COALESCE(us->>'role', 'CASHIER')) = 'OWNER' THEN
          RAISE EXCEPTION 'A device cannot create or promote an owner account.';
        END IF;
        SELECT role INTO v_existing_role FROM public.pos_users
        WHERE customer_id = p_customer AND id = rec.entity_id;
        IF FOUND AND v_existing_role = 'OWNER' THEN
          RAISE EXCEPTION 'Owner accounts cannot be changed by a device.';
        END IF;
        IF EXISTS (
          SELECT 1 FROM public.pos_users
          WHERE customer_id = p_customer AND id = rec.entity_id AND is_demo
        ) THEN
          RAISE EXCEPTION 'The demo account is managed by the server.';
        END IF;
        SELECT id INTO user_row FROM public.pos_users
        WHERE customer_id = p_customer
          AND lower(username) = lower(us->>'username')
          AND id <> rec.entity_id
        LIMIT 1;
        IF FOUND THEN
          RAISE EXCEPTION 'That login is already in use by another account.';
        END IF;
        perms := CASE
          WHEN btrim(COALESCE(us->>'permissions', '')) = '' THEN '[]'::jsonb
          WHEN left(btrim(us->>'permissions'), 1) IN ('[', '{')
            THEN btrim(us->>'permissions')::jsonb
          ELSE '[]'::jsonb
        END;
        v_new_active := COALESCE((us->>'is_active')::int, 1) = 1;
        v_new_deleted := NULLIF(us->>'deleted_at', '')::timestamptz;

        IF v_existing_role IS NOT NULL THEN
          -- Existing CASHIER: apply owner-editable state, never role,
          -- credentials, or is_demo.
          UPDATE public.pos_users
          SET username    = us->>'username',
              permissions = perms,
              active      = v_new_active,
              deleted_at  = v_new_deleted,
              updated_at  = COALESCE((us->>'updated_at')::timestamptz, now())
          WHERE customer_id = p_customer AND id = rec.entity_id
            AND role <> 'OWNER'
            AND (updated_at IS NULL
                 OR updated_at < COALESCE((us->>'updated_at')::timestamptz,
                                          updated_at + interval '1 second'));
        ELSE
          -- New CASHIER only. Credentials are provisioning material and are
          -- accepted here; the role is forced, never taken from the device.
          INSERT INTO public.pos_users (
            id, customer_id, username, role, pw_salt, pw_hash, active,
            permissions, is_demo, deleted_at, created_at, updated_at)
          VALUES (
            rec.entity_id, p_customer, us->>'username', 'CASHIER',
            COALESCE(NULLIF(us->>'pw_salt', ''), gen_random_uuid()::text),
            COALESCE(NULLIF(us->>'pw_hash', ''),
                     md5(random()::text || clock_timestamp()::text)),
            v_new_active,
            perms,
            false,
            NULL,
            COALESCE((us->>'created_at')::timestamptz, now()),
            COALESCE((us->>'updated_at')::timestamptz, now()));
        END IF;

      ELSIF rec.entity_type = 'product' THEN
        pr := rec.payload->'product';
        IF pr IS NULL OR jsonb_typeof(pr) <> 'object' THEN
          RAISE EXCEPTION 'Product payload is missing.';
        END IF;
        -- Bought_price_minor_units is a cost field. An actor without
        -- cost_profit cannot change it: inserts store 0 and updates keep
        -- the stored value.
        v_actor_can_costs := public.pos_user_has_feature(
          p_customer, v_actor_id, 'cost_profit');
        SELECT p.updated_at INTO v_product_updated_at
        FROM public.pos_products p
        WHERE p.customer_id = p_customer AND p.id = rec.entity_id;
        -- Product sync stays POS-authorized for updates. The inventory
        -- feature may land a product the tenant does not have, and may
        -- replay a payload that cannot update the existing row (lost-ack
        -- retry or stale copy); a payload that can move updated_at forward
        -- is catalogue editing and still requires 'pos'.
        IF NOT FOUND
           OR (v_product_updated_at IS NOT NULL
               AND v_product_updated_at >= COALESCE(
                 (pr->>'updated_at')::timestamptz, now())) THEN
          PERFORM public.pos_require_any_feature(
            p_customer, v_actor_id, ARRAY['pos', 'inventory']);
        ELSE
          PERFORM public.pos_require_any_feature(
            p_customer, v_actor_id, ARRAY['pos', 'inventory']);
        END IF;
        IF NULLIF(btrim(pr->>'name'), '') IS NULL THEN
          RAISE EXCEPTION 'A saved name needs a name.';
        END IF;
        -- Owner decision 2026-12-13: unit sizes may change on a stocked
        -- product. The device that changed them rescaled its stock through
        -- the ledger and pushes those ADJUSTMENT operations next to this
        -- product row, so nothing is refused or rescaled here.
        -- Use the same tenant/name advisory key as
        -- pos_create_inventory_product. The lock spans the check + upsert,
        -- so concurrent offline devices cannot create the same saved name.
        PERFORM pg_catalog.pg_advisory_xact_lock(
          pg_catalog.hashtextextended(
            p_customer::text || ':' || lower(btrim(pr->>'name')),
            0
          )
        );
        IF EXISTS (
          SELECT 1 FROM public.pos_products
          WHERE customer_id = p_customer
            AND lower(btrim(name)) = lower(btrim(pr->>'name'))
            AND id <> rec.entity_id
        ) THEN
          RAISE EXCEPTION 'A saved name "%" already exists.', btrim(pr->>'name');
        END IF;
        INSERT INTO public.pos_products (
          id, customer_id, name, code, category, unit,
          selling_price_minor_units, discount_price_minor_units, bought_price_minor_units,
          workers_price_minor_units,
          weight_text, description_text, image_id, pack_units_json,
          is_active, created_at, updated_at)
        VALUES (
          rec.entity_id, p_customer, btrim(pr->>'name'), pr->>'code', pr->>'category',
          pr->>'unit', COALESCE((pr->>'selling_price_minor_units')::bigint, 0),
          (pr->>'discount_price_minor_units')::bigint,
          CASE WHEN v_actor_can_costs
               THEN COALESCE((pr->>'bought_price_minor_units')::bigint, 0)
               ELSE 0 END,
          COALESCE((pr->>'workers_price_minor_units')::bigint, 0),
          NULLIF(pr->>'weight_text', ''), NULLIF(pr->>'description_text', ''),
          NULLIF(pr->>'image_id', ''),
          NULLIF(pr->>'pack_units_json', ''),
          COALESCE((pr->>'is_active')::int, 1),
          COALESCE((pr->>'created_at')::timestamptz, now()),
          COALESCE((pr->>'updated_at')::timestamptz, now()))
        ON CONFLICT (customer_id, id) DO UPDATE SET
          name                     = EXCLUDED.name,
          code                     = EXCLUDED.code,
          category                 = EXCLUDED.category,
          unit                     = EXCLUDED.unit,
          selling_price_minor_units = EXCLUDED.selling_price_minor_units,
          bought_price_minor_units  = CASE WHEN v_actor_can_costs
            THEN COALESCE(
              (pr->>'bought_price_minor_units')::bigint,
              public.pos_products.bought_price_minor_units)
            ELSE public.pos_products.bought_price_minor_units END,
          workers_price_minor_units = COALESCE(
            (pr->>'workers_price_minor_units')::bigint,
            public.pos_products.workers_price_minor_units),
          discount_price_minor_units = CASE WHEN pr ? 'discount_price_minor_units' THEN EXCLUDED.discount_price_minor_units ELSE public.pos_products.discount_price_minor_units END,
          weight_text              = EXCLUDED.weight_text,
          description_text         = EXCLUDED.description_text,
          image_id                 = EXCLUDED.image_id,
          -- Older clients never send the key; only overwrite when present so
          -- a stale payload cannot wipe pack units edited elsewhere.
          pack_units_json          = CASE WHEN pr ? 'pack_units_json'
                                    THEN NULLIF(pr->>'pack_units_json', '')
                                    ELSE public.pos_products.pack_units_json END,
          is_active                = EXCLUDED.is_active,
          updated_at               = EXCLUDED.updated_at
        WHERE public.pos_products.updated_at IS NULL
           OR public.pos_products.updated_at < EXCLUDED.updated_at;

      ELSIF rec.entity_type = 'product_category' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        pc := rec.payload->'product_category';
        IF pc IS NULL OR jsonb_typeof(pc) <> 'object' THEN
          RAISE EXCEPTION 'Product category payload is missing.';
        END IF;
        IF NULLIF(btrim(pc->>'name'), '') IS NULL THEN
          RAISE EXCEPTION 'A category needs a name.';
        END IF;
        -- Mutable master data: newest payload wins, archive state rides
        -- along so a later unarchive/archive converges on every device.
        INSERT INTO public.product_categories (
          customer_id, id, name, archived,
          created_at, updated_at, received_at)
        VALUES (
          p_customer, rec.entity_id, btrim(pc->>'name'),
          COALESCE((pc->>'archived')::int, 0),
          COALESCE((pc->>'created_at')::timestamptz, now()),
          COALESCE((pc->>'updated_at')::timestamptz, now()), now())
        ON CONFLICT (customer_id, id) DO UPDATE SET
          name       = EXCLUDED.name,
          archived   = EXCLUDED.archived,
          updated_at = EXCLUDED.updated_at
        WHERE public.product_categories.updated_at IS NULL
           OR public.product_categories.updated_at < EXCLUDED.updated_at;

      -- =====================================================================
      -- The bulk-order customer list and its price list.
      -- Owner-only, in the same style as the pos_customer branch.
      -- =====================================================================

      ELSIF rec.entity_type = 'bulk_customer' THEN
        IF v_actor_role IS DISTINCT FROM 'OWNER' THEN
          RAISE EXCEPTION 'Only the owner can change the bulk-order list.';
        END IF;
        bc := rec.payload->'bulk_customer';
        IF bc IS NULL OR jsonb_typeof(bc) <> 'object' THEN
          RAISE EXCEPTION 'Bulk customer payload is missing.';
        END IF;
        IF bc->>'customer_id' IN ('walk-in', 'giveaway') THEN
          RAISE EXCEPTION 'Berari and Home/Giveaway cannot be on the faktur list.';
        END IF;
        IF EXISTS (
          SELECT 1 FROM public.bulk_customers
          WHERE customer_id = p_customer
            AND pos_customer_id = bc->>'customer_id'
            AND deleted_at IS NULL
            AND id <> rec.entity_id) THEN
          NULL;
        ELSE
        INSERT INTO public.bulk_customers (
          customer_id, id, pos_customer_id, added_by, created_at, updated_at,
          deleted_at, city_id)
        VALUES (
          p_customer, rec.entity_id, bc->>'customer_id', v_actor_id,
          COALESCE((bc->>'created_at')::timestamptz, now()),
          COALESCE((bc->>'updated_at')::timestamptz, now()),
          NULLIF(bc->>'deleted_at', '')::timestamptz,
          NULLIF(bc->>'city_id', ''))
        ON CONFLICT (customer_id, id) DO UPDATE SET
          added_by = EXCLUDED.added_by,
          deleted_at = EXCLUDED.deleted_at,
          city_id = EXCLUDED.city_id,
          updated_at = EXCLUDED.updated_at
        WHERE public.bulk_customers.updated_at < EXCLUDED.updated_at;
        END IF;

      ELSIF rec.entity_type = 'faktur_city' THEN
        IF v_actor_role IS DISTINCT FROM 'OWNER' THEN
          RAISE EXCEPTION 'Only the owner can change the faktur cities.';
        END IF;
        fc := rec.payload->'faktur_city';
        IF fc IS NULL OR jsonb_typeof(fc) <> 'object' THEN
          RAISE EXCEPTION 'Faktur city payload is missing.';
        END IF;
        IF NULLIF(fc->>'deleted_at', '')::timestamptz IS NOT NULL AND EXISTS (
          SELECT 1 FROM public.bulk_customers b
          JOIN public.pos_customers c
            ON c.customer_id = b.customer_id AND c.id = b.pos_customer_id
          WHERE b.customer_id = p_customer AND b.city_id = rec.entity_id
            AND b.deleted_at IS NULL AND c.deleted_at IS NULL) THEN
          RAISE EXCEPTION 'Move this city''s customers first.';
        END IF;
        IF EXISTS (
          SELECT 1 FROM public.faktur_cities
          WHERE customer_id = p_customer
            AND lower(name) = lower(fc->>'name')
            AND deleted_at IS NULL
            AND id <> rec.entity_id) THEN
          RAISE EXCEPTION 'A city with this name already exists.';
        END IF;
        INSERT INTO public.faktur_cities (
          customer_id, id, name, created_by, created_at, updated_at, deleted_at)
        VALUES (
          p_customer, rec.entity_id, fc->>'name', v_actor_id,
          COALESCE((fc->>'created_at')::timestamptz, now()),
          COALESCE((fc->>'updated_at')::timestamptz, now()),
          NULLIF(fc->>'deleted_at', '')::timestamptz)
        ON CONFLICT (customer_id, id) DO UPDATE SET
          name = EXCLUDED.name,
          deleted_at = EXCLUDED.deleted_at,
          updated_at = EXCLUDED.updated_at
        WHERE public.faktur_cities.updated_at < EXCLUDED.updated_at;

      ELSIF rec.entity_type = 'bulk_customer_price' THEN
        IF v_actor_role IS DISTINCT FROM 'OWNER' THEN
          RAISE EXCEPTION 'Only the owner can change the bulk-order list.';
        END IF;
        bcp := rec.payload->'bulk_customer_price';
        IF bcp IS NULL OR jsonb_typeof(bcp) <> 'object' THEN
          RAISE EXCEPTION 'Bulk customer price payload is missing.';
        END IF;
        IF EXISTS (
          SELECT 1 FROM public.bulk_customer_prices
          WHERE customer_id = p_customer
            AND pos_customer_id = bcp->>'customer_id'
            AND product_id = bcp->>'product_id'
            AND deleted_at IS NULL
            AND id <> rec.entity_id) THEN
          NULL;
        ELSE
        INSERT INTO public.bulk_customer_prices (
          customer_id, id, pos_customer_id, product_id, price_minor_units,
          updated_by, created_at, updated_at, deleted_at)
        VALUES (
          p_customer, rec.entity_id, bcp->>'customer_id',
          bcp->>'product_id',
          COALESCE((bcp->>'price_minor_units')::bigint, 0),
          v_actor_id,
          COALESCE((bcp->>'created_at')::timestamptz, now()),
          COALESCE((bcp->>'updated_at')::timestamptz, now()),
          NULLIF(bcp->>'deleted_at', '')::timestamptz)
        ON CONFLICT (customer_id, id) DO UPDATE SET
          price_minor_units = EXCLUDED.price_minor_units,
          deleted_at = EXCLUDED.deleted_at,
          updated_at = EXCLUDED.updated_at,
          updated_by = EXCLUDED.updated_by
        WHERE public.bulk_customer_prices.updated_at < EXCLUDED.updated_at;
        END IF;

      -- =====================================================================
      -- Purchase edit. The core owns validation, locking,
      -- the stock movements, the average cost, the revision and the
      -- workers' pay adjustment; the payload is the device outbox's.
      -- =====================================================================

      ELSIF rec.entity_type = 'purchase_edit' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        PERFORM public.pos_purchase_edit_core(p_customer, v_actor_id, rec.payload);

      -- A cashier's void request on a purchase. It only ever
      -- sets PENDING; the decision comes from the owner through pos-api.
      ELSIF rec.entity_type = 'purchase_void_request' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        vr := rec.payload->'purchase_void_request';
        IF vr IS NULL OR jsonb_typeof(vr) <> 'object' THEN
          RAISE EXCEPTION 'Purchase void request payload is missing.';
        END IF;
        IF NOT EXISTS (SELECT 1 FROM public.direct_purchases
            WHERE customer_id = p_customer AND id = vr->>'purchase_id') THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: purchase has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        PERFORM public.pos_purchase_void_request(p_customer, v_actor_id,
          rec.entity_id, vr->>'purchase_id', vr->>'reason',
          COALESCE((vr->>'requested_at')::timestamptz, now()));

      -- =====================================================================
      -- The workers' pay ledger. PURCHASE / PURCHASE_EDIT /
      -- BULK_LOAD / BULK_RETURN rows are written by the server cores with
      -- the same deterministic ids, so a device copy of those is ignored;
      -- only the owner's PAYOUT / PAYOUT_VOID rows are applied here.
      -- =====================================================================

      ELSIF rec.entity_type = 'workers_pay_entry' THEN
        wp := rec.payload->'workers_pay_entry';
        IF wp IS NULL OR jsonb_typeof(wp) <> 'object' THEN
          RAISE EXCEPTION 'Workers pay payload is missing.';
        END IF;
        IF wp->>'kind' IN ('PAYOUT', 'PAYOUT_VOID')
           AND v_actor_role IS DISTINCT FROM 'OWNER' THEN
          RAISE EXCEPTION 'Only the owner can pay workers.';
        END IF;
        IF wp->>'kind' IN ('PURCHASE', 'PURCHASE_EDIT', 'BULK_LOAD',
                           'BULK_RETURN') THEN
          NULL;  -- the server writes these itself inside the purchase /
                 -- edit / take cores with the same id; the device copy is
                 -- ignored
        ELSE
          INSERT INTO public.workers_pay_entries (
            customer_id, id, kind, source_id, amount_minor_units, note,
            created_by, created_at)
          VALUES (
            p_customer, rec.entity_id, wp->>'kind', wp->>'source_id',
            (wp->>'amount_minor_units')::bigint, wp->>'note', v_actor_id,
            COALESCE((wp->>'created_at')::timestamptz, now()))
          ON CONFLICT (customer_id, id) DO NOTHING;
        END IF;

      ELSIF rec.entity_type = 'picklist' THEN
        pk := rec.payload->'picklist';
        PERFORM public.pos_refuse_with_sale_edit(p_customer, rec.payload);
        IF pk IS NULL OR jsonb_typeof(pk) <> 'object' THEN
          PERFORM public.pos_require_any_feature(
            p_customer, v_actor_id, ARRAY['warehouse', 'warehouse_fill']);
          RAISE EXCEPTION 'Picklist payload is missing.';
        END IF;
        -- PK-03: the auto-picklist a sale generates is written by the
        -- cashier who rang the sale, who usually holds only "pos". Such an
        -- actor may land exactly that: a sale-linked, PENDING, live header
        -- whose sale exists in this tenant, and never change an existing
        -- header's status or link. Everything else (manual lists, progress,
        -- completion, deletion) still needs warehouse or warehouse_fill.
        IF NOT public.pos_user_has_any_feature(
             p_customer, v_actor_id, ARRAY['warehouse', 'warehouse_fill'])
           AND NOT public.pos_edited_the_sale_of_list(
             p_customer, v_actor_id, rec.entity_id, NULLIF(pk->>'sale_id', '')) THEN
          IF NOT public.pos_user_has_any_feature(
               p_customer, v_actor_id, ARRAY['pos', 'pickups'])
             OR NULLIF(pk->>'sale_id', '') IS NULL
             OR upper(COALESCE(NULLIF(pk->>'status', ''), 'PENDING')) <> 'PENDING'
             OR NULLIF(pk->>'deleted_at', '') IS NOT NULL
             OR EXISTS (
               SELECT 1 FROM public.picklists x
               WHERE x.customer_id = p_customer AND x.id = rec.entity_id
                 AND (x.status <> 'PENDING' OR x.deleted_at IS NOT NULL
                      OR x.sale_id IS DISTINCT FROM NULLIF(pk->>'sale_id', '')))
          THEN
            PERFORM public.pos_require_any_feature(
              p_customer, v_actor_id, ARRAY['warehouse', 'warehouse_fill']);
          END IF;
          IF NOT EXISTS (
            SELECT 1 FROM public.sales sx
            WHERE sx.customer_id = p_customer AND sx.id = pk->>'sale_id'
          ) THEN
            -- The sale rides the same push and normally lands first; if it
            -- has not, retry on the next pass instead of rejecting.
            UPDATE public.sync_mirror
            SET apply_error = 'DEFERRED: picklist sale has not landed yet.',
                received_at = now()
            WHERE customer_id = p_customer
              AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
            deferred := deferred + 1;
            CONTINUE;
          END IF;
        END IF;
        IF NULLIF(pk->>'customer_name', '') IS NULL THEN
          RAISE EXCEPTION 'A picklist needs a customer name.';
        END IF;
        INSERT INTO public.picklists (
          id, customer_id, customer_name, status, created_by,
          sale_id, created_at, updated_at, deleted_at, received_at)
        VALUES (
          rec.entity_id, p_customer, pk->>'customer_name',
          upper(COALESCE(NULLIF(pk->>'status', ''), 'PENDING')),
          v_actor_id,
          NULLIF(pk->>'sale_id', ''),
          COALESCE((pk->>'created_at')::timestamptz, now()),
          COALESCE((pk->>'updated_at')::timestamptz, now()),
          NULLIF(pk->>'deleted_at', '')::timestamptz,
          now())
        ON CONFLICT (customer_id, id) DO UPDATE SET
          customer_name = EXCLUDED.customer_name,
          status        = EXCLUDED.status,
          sale_id       = EXCLUDED.sale_id,
          updated_at    = EXCLUDED.updated_at,
          deleted_at    = COALESCE(EXCLUDED.deleted_at, public.picklists.deleted_at)
        WHERE public.picklists.updated_at IS NULL
           OR public.picklists.updated_at < EXCLUDED.updated_at;
        PERFORM public.pos_fit_sale_list(p_customer, rec.entity_id);

      ELSIF rec.entity_type = 'picklist_item' THEN
        -- PK-03: who sells or sends ቀሪ እቃ may add untouched lines to a
        -- sale-linked PENDING list (checked once the header is known, below).
        IF NOT public.pos_user_has_any_feature(p_customer, v_actor_id,
             ARRAY['warehouse', 'warehouse_fill', 'pos', 'pickups']) THEN
          PERFORM public.pos_require_any_feature(
            p_customer, v_actor_id, ARRAY['warehouse', 'warehouse_fill']);
        END IF;
        pi := rec.payload->'picklist_item';
        -- A list that was there before the refused edit may say what was given.
        IF NOT EXISTS (SELECT 1 FROM public.picklist_items
            WHERE customer_id = p_customer AND id = rec.entity_id) THEN
          PERFORM public.pos_refuse_with_sale_edit(p_customer, rec.payload);
        END IF;
        IF pi IS NULL OR jsonb_typeof(pi) <> 'object' THEN
          RAISE EXCEPTION 'Picklist item payload is missing.';
        END IF;
        SELECT id INTO pl_row FROM public.picklists
        WHERE customer_id = p_customer AND id = COALESCE(pi->>'picklist_id', '');
        IF pl_row IS NULL THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: picklist header has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NOT public.pos_user_has_any_feature(
             p_customer, v_actor_id, ARRAY['warehouse', 'warehouse_fill'])
           AND NOT public.pos_edited_the_sale_of_list(
             p_customer, v_actor_id, pl_row, NULL)
           AND (
             NOT EXISTS (
               SELECT 1 FROM public.picklists x
               WHERE x.customer_id = p_customer AND x.id = pl_row
                 AND x.sale_id IS NOT NULL AND x.status = 'PENDING'
                 AND x.deleted_at IS NULL)
             OR COALESCE((pi->>'taken_qty')::int, 0) <> 0
             OR NULLIF(pi->>'deleted_at', '') IS NOT NULL
             OR EXISTS (
               SELECT 1 FROM public.picklist_items y
               WHERE y.customer_id = p_customer AND y.id = rec.entity_id
                 AND (y.taken_qty <> 0 OR y.deleted_at IS NOT NULL))) THEN
          PERFORM public.pos_require_any_feature(
            p_customer, v_actor_id, ARRAY['warehouse', 'warehouse_fill']);
        END IF;
        -- Goods of a ቀሪ እቃ sale whose giving was refused are not given here
        -- either: the list never says more than the sale.
        IF COALESCE((pi->>'pickup_milliunits')::bigint, 0) > 0
           AND EXISTS (SELECT 1 FROM public.sales s
             JOIN public.sale_items si ON si.customer_id = s.customer_id AND si.sale_id = s.id
             WHERE si.customer_id = p_customer AND si.id = pi->>'sale_item_id'
               AND s.collect_later) THEN
          -- The most this list can have given of what was handed over and is
          -- not on another list.
          pi := pi || jsonb_build_object('taken_qty', LEAST(
            COALESCE((pi->>'taken_qty')::bigint, 0),
            CEIL((GREATEST(0, (SELECT COALESCE(SUM(k.quantity_milliunits), 0)
                FROM public.sale_pickups k
                WHERE k.customer_id = p_customer AND k.sale_item_id = pi->>'sale_item_id'
                  AND k.kind = 'PICKUP')
              - (SELECT COALESCE(SUM(o.pickup_milliunits * o.taken_qty / o.requested_qty), 0)
                FROM public.picklist_items o
                WHERE o.customer_id = p_customer AND o.sale_item_id = pi->>'sale_item_id'
                  AND o.id <> rec.entity_id AND o.deleted_at IS NULL
                  AND o.pickup_milliunits > 0 AND o.requested_qty > 0)) + 1)
              * COALESCE((pi->>'requested_qty')::numeric, 0)
              / (pi->>'pickup_milliunits')::bigint)::bigint - 1));
          v_sent_items := array_append(v_sent_items, pi->>'sale_item_id');
        END IF;
        pi := public.pos_merge_sale_list_item(
          p_customer, rec.entity_id, rec.payload || jsonb_build_object('picklist_item', pi));
        -- Goods were given from a list that was taken off meanwhile.
        IF (pi->>'taken_qty')::bigint > 0 AND NULLIF(pi->>'deleted_at', '') IS NULL
           AND EXISTS (SELECT 1 FROM public.picklists l
             JOIN public.sales s ON s.customer_id = l.customer_id AND s.id = l.sale_id
             WHERE l.customer_id = p_customer AND l.id = pl_row AND s.status <> 'VOIDED') THEN
          UPDATE public.picklist_items SET deleted_at = NULL
          WHERE customer_id = p_customer AND id = rec.entity_id AND deleted_at IS NOT NULL
            AND ((pi->>'pickup_milliunits')::bigint > 0
              OR taken_qty < (pi->>'taken_qty')::bigint);
          IF FOUND THEN
            UPDATE public.picklists SET deleted_at = NULL
            WHERE customer_id = p_customer AND id = pl_row AND deleted_at IS NOT NULL;
          END IF;
        END IF;
        INSERT INTO public.picklist_items (
          id, customer_id, picklist_id, product_name, requested_qty,
          taken_qty, unit, unit_price_minor_units, line_total_minor_units,
          sale_item_id, pickup_milliunits, pickup_store_id,
          updated_at, deleted_at, received_at)
        VALUES (
          rec.entity_id, p_customer, pl_row,
          COALESCE(pi->>'product_name', ''),
          COALESCE((pi->>'requested_qty')::int, 0),
          COALESCE((pi->>'taken_qty')::int, 0),
          COALESCE(pi->>'unit', ''),
          COALESCE((pi->>'unit_price_minor_units')::bigint, 0),
          COALESCE((pi->>'line_total_minor_units')::bigint, 0),
          NULLIF(pi->>'sale_item_id', ''),
          (pi->>'pickup_milliunits')::bigint,
          NULLIF(pi->>'pickup_store_id', ''),
          COALESCE((pi->>'updated_at')::timestamptz, now()),
          NULLIF(pi->>'deleted_at', '')::timestamptz,
          now())
        ON CONFLICT (customer_id, id) DO UPDATE SET
          product_name  = EXCLUDED.product_name,
          requested_qty = EXCLUDED.requested_qty,
          taken_qty     = EXCLUDED.taken_qty,
          unit = EXCLUDED.unit,
          unit_price_minor_units = EXCLUDED.unit_price_minor_units,
          line_total_minor_units = EXCLUDED.line_total_minor_units,
          sale_item_id = EXCLUDED.sale_item_id,
          pickup_milliunits = EXCLUDED.pickup_milliunits,
          pickup_store_id = EXCLUDED.pickup_store_id,
          updated_at    = EXCLUDED.updated_at,
          deleted_at    = COALESCE(EXCLUDED.deleted_at, public.picklist_items.deleted_at)
        WHERE public.picklist_items.updated_at IS NULL
           OR public.picklist_items.updated_at < EXCLUDED.updated_at;
        PERFORM public.pos_fit_sale_list(p_customer, pl_row);
        PERFORM public.pos_fit_sale_lines(p_customer, l.sale_id, COALESCE(
            NULLIF(pi->>'sale_item_id', ''), regexp_replace(rec.entity_id, '^auto:', '')))
          FROM public.picklists l
          WHERE l.customer_id = p_customer AND l.id = pl_row AND l.sale_id IS NOT NULL;

      -- =====================================================================
      -- Inventory foundation: stores, per-store stock, product images
      -- =====================================================================

      ELSIF rec.entity_type = 'store' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        st := rec.payload->'store';
        IF st IS NULL OR jsonb_typeof(st) <> 'object' THEN
          RAISE EXCEPTION 'Store payload is missing.';
        END IF;
        IF NULLIF(btrim(COALESCE(st->>'name', '')), '') IS NULL THEN
          RAISE EXCEPTION 'A store needs a name.';
        END IF;
        -- A store tombstone must not be acknowledged while live per-store
        -- stock still references it: deleting now would orphan live
        -- inventory. Lock the store row FIRST — the same lock
        -- pos_delete_store and the store_inventory writer take — so a
        -- concurrent stock write cannot slip between this check and the
        -- tombstone. Lock order is store-then-inventory everywhere.
        IF NULLIF(st->>'deleted_at', '') IS NOT NULL THEN
          PERFORM 1 FROM public.stores
          WHERE customer_id = p_customer AND id = rec.entity_id
          FOR UPDATE;
          -- What this device did in the store before it deleted it goes first.
          IF EXISTS (
            SELECT 1 FROM public.sync_mirror o
            WHERE o.customer_id = p_customer AND o.device_id = rec.device_id
              AND o.apply_status = 'PENDING'
              AND o.entity_type IN ('stock_operation', 'store_inventory',
                'direct_purchase', 'purchase_edit', 'purchase_order',
                'purchase_receipt', 'bulk_order')
              AND pg_catalog.strpos(o.payload::text,
                pg_catalog.to_jsonb(rec.entity_id)::text) > 0
          ) THEN
            UPDATE public.sync_mirror
            SET apply_error = 'DEFERRED: the store is still in use.',
                received_at = now()
            WHERE customer_id = p_customer
              AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
            deferred := deferred + 1;
            CONTINUE;
          END IF;
          IF FOUND AND EXISTS (
            SELECT 1 FROM public.store_inventory
            WHERE customer_id = p_customer
              AND store_id = rec.entity_id
              AND deleted_at IS NULL AND on_hand_milliunits <> 0
          ) THEN
            IF NOT EXISTS (SELECT 1 FROM public.sync_mirror o
              WHERE o.customer_id = p_customer AND o.device_id = rec.device_id
                AND o.apply_status = 'PENDING' AND o.entity_type <> 'store') THEN
              RAISE EXCEPTION 'This store still has stock. Remove all inventory before deleting it.';
            END IF;
            UPDATE public.sync_mirror
            SET apply_error = 'DEFERRED: store still has live inventory.',
                received_at = now()
            WHERE customer_id = p_customer
              AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
            deferred := deferred + 1;
            CONTINUE;
          END IF;
          UPDATE public.store_inventory
          SET deleted_at = now(), updated_at = now()
          WHERE customer_id = p_customer AND store_id = rec.entity_id AND deleted_at IS NULL;
        END IF;

        INSERT INTO public.stores (
          id, customer_id, name, code, created_at, updated_at, deleted_at, received_at)
        VALUES (
          rec.entity_id, p_customer, btrim(st->>'name'),
          NULLIF(st->>'code', ''),
          COALESCE((st->>'created_at')::timestamptz, now()),
          COALESCE((st->>'updated_at')::timestamptz, now()),
          NULLIF(st->>'deleted_at', '')::timestamptz,
          now())
        ON CONFLICT (id) DO UPDATE SET
          name       = EXCLUDED.name,
          code       = EXCLUDED.code,
          updated_at = EXCLUDED.updated_at,
          deleted_at = COALESCE(EXCLUDED.deleted_at, public.stores.deleted_at)
        WHERE public.stores.customer_id = p_customer
          AND (public.stores.updated_at IS NULL
               OR public.stores.updated_at < EXCLUDED.updated_at);
        GET DIAGNOSTICS v_row_count = ROW_COUNT;
        -- A same-id row under another tenant can never be overwritten: the
        -- conflict target is the global `id` primary key, so the tenant guard
        -- above skips the update. Refuse loudly instead of acking a no-op.
        IF v_row_count = 0 AND EXISTS (
          SELECT 1 FROM public.stores
          WHERE id = rec.entity_id AND customer_id <> p_customer
        ) THEN
          RAISE EXCEPTION 'Store % belongs to another tenant.', rec.entity_id;
        END IF;

      ELSIF rec.entity_type = 'store_inventory' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        si := rec.payload->'store_inventory';
        IF si IS NULL OR jsonb_typeof(si) <> 'object' THEN
          RAISE EXCEPTION 'Store inventory payload is missing.';
        END IF;
        -- Both parents are foreign keys. A missing store or product leaves
        -- the row PENDING for the next pass — deferral, never data loss.
        PERFORM 1 FROM public.stores
        WHERE customer_id = p_customer
          AND id = COALESCE(si->>'store_id', '')
          AND deleted_at IS NULL
        FOR UPDATE;
        GET DIAGNOSTICS v_row_count = ROW_COUNT;
        IF v_row_count = 0 THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: store has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.pos_products
          WHERE customer_id = p_customer
            AND id = COALESCE(si->>'product_id', '')
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: product has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        INSERT INTO public.store_inventory (
          id, customer_id, store_id, product_id,
          on_hand_milliunits, reorder_milliunits,
          created_at, updated_at, deleted_at, received_at)
        VALUES (
          rec.entity_id, p_customer,
          si->>'store_id', si->>'product_id',
          COALESCE((si->>'on_hand_milliunits')::bigint, 0),
          COALESCE((si->>'reorder_milliunits')::bigint, 0),
          COALESCE((si->>'created_at')::timestamptz, now()),
          COALESCE((si->>'updated_at')::timestamptz, now()),
          NULLIF(si->>'deleted_at', '')::timestamptz,
          now())
        ON CONFLICT (id) DO UPDATE SET
          store_id            = EXCLUDED.store_id,
          product_id          = EXCLUDED.product_id,
          on_hand_milliunits  = CASE WHEN public.store_inventory.updated_at < EXCLUDED.updated_at
            THEN EXCLUDED.on_hand_milliunits ELSE public.store_inventory.on_hand_milliunits END,
          reorder_milliunits  = EXCLUDED.reorder_milliunits,
          updated_at          = GREATEST(public.store_inventory.updated_at, EXCLUDED.updated_at),
          deleted_at          = COALESCE(EXCLUDED.deleted_at, public.store_inventory.deleted_at)
        WHERE public.store_inventory.customer_id = p_customer;
        GET DIAGNOSTICS v_row_count = ROW_COUNT;
        IF v_row_count = 0 AND EXISTS (
          SELECT 1 FROM public.store_inventory
          WHERE id = rec.entity_id AND customer_id <> p_customer
        ) THEN
          RAISE EXCEPTION 'Store inventory % belongs to another tenant.', rec.entity_id;
        END IF;

      ELSIF rec.entity_type = 'product_image' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        pimg := rec.payload->'product_image';
        IF pimg IS NULL OR jsonb_typeof(pimg) <> 'object' THEN
          RAISE EXCEPTION 'Product image payload is missing.';
        END IF;
        IF NULLIF(pimg->>'product_id', '') IS NULL THEN
          RAISE EXCEPTION 'A product image needs a product.';
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.pos_products
          WHERE customer_id = p_customer AND id = pimg->>'product_id'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: product has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        -- Same budget the proof-photo pipeline guarantees (~190 KB base64);
        -- 400k chars leaves headroom while still refusing blob-sized abuse.
        -- A tombstone (deleted_at, no bytes) skips the payload checks.
        IF NULLIF(pimg->>'image_data', '') IS NOT NULL THEN
          IF length(pimg->>'image_data') > 400000
             OR (length(pimg->>'image_data') % 4) <> 0
             OR pimg->>'image_data' !~ '^[A-Za-z0-9+/]+={0,2}$' THEN
            RAISE EXCEPTION 'Product image is not valid base64 image data.';
          END IF;
        END IF;
        -- image_id falls back to 'primary' — the backfilled constant — so a
        -- legacy payload (no image_id) upserts the existing row instead of
        -- forking a duplicate under the new 3-column key.
        INSERT INTO public.product_images (
          customer_id, product_id, image_id, sort_order, image_data,
          created_at, updated_at, deleted_at, received_at)
        VALUES (
          p_customer, pimg->>'product_id',
          COALESCE(NULLIF(pimg->>'image_id', ''), 'primary'),
          COALESCE((pimg->>'sort_order')::int, 0),
          NULLIF(pimg->>'image_data', ''),
          COALESCE((pimg->>'created_at')::timestamptz, now()),
          COALESCE((pimg->>'updated_at')::timestamptz, now()),
          NULLIF(pimg->>'deleted_at', '')::timestamptz,
          now())
        ON CONFLICT (customer_id, product_id, image_id) DO UPDATE SET
          image_data = EXCLUDED.image_data,
          sort_order = EXCLUDED.sort_order,
          updated_at = EXCLUDED.updated_at,
          deleted_at = EXCLUDED.deleted_at
        WHERE public.product_images.updated_at IS NULL
           OR public.product_images.updated_at < EXCLUDED.updated_at;

      ELSIF rec.entity_type = 'stock_operation' THEN
        so := rec.payload->'stock_operation';
        IF so->>'source_kind' = 'PICKUP_CANCEL' THEN
          PERFORM public.pos_pickup_return_check(p_customer, v_actor_id, rec.payload);
        ELSE
          PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        END IF;
        IF so IS NULL OR jsonb_typeof(so) <> 'object' THEN
          RAISE EXCEPTION 'Stock operation payload is missing.';
        END IF;
        IF COALESCE(so->>'kind', '') NOT IN
             ('ADJUSTMENT', 'TRANSFER', 'STOCKTAKE', 'PURCHASE_RECEIPT')
           OR COALESCE(so->>'status', '') NOT IN ('DRAFT', 'POSTED', 'CANCELLED') THEN
          RAISE EXCEPTION 'Stock operation has an invalid kind or status.';
        END IF;
        -- Every referenced store and stock row must have landed first;
        -- deferral keeps the entry PENDING for the next pass, never a
        -- permanent rejection for ordinary replication lag.
        IF NOT EXISTS (
          SELECT 1 FROM public.stores
          WHERE customer_id = p_customer AND id = so->>'store_id'
            AND deleted_at IS NULL
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: store has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NULLIF(so->>'to_store_id', '') IS NOT NULL AND NOT EXISTS (
          SELECT 1 FROM public.stores
          WHERE customer_id = p_customer AND id = so->>'to_store_id'
            AND deleted_at IS NULL
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: destination store has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF EXISTS (
          SELECT 1
          FROM pg_catalog.jsonb_array_elements(
            COALESCE(rec.payload->'stock_movements', '[]'::jsonb)) AS mv(value)
          WHERE jsonb_typeof(mv.value) = 'object'
            -- TRANSFER_IN and PURCHASE_RECEIPT legitimately have no stock
            -- row yet: the apply helper creates the destination row, so
            -- they must not defer.
            AND upper(COALESCE(mv.value->>'kind', '')) <> 'TRANSFER_IN'
            AND upper(COALESCE(mv.value->>'kind', '')) <> 'PURCHASE_RECEIPT'
            AND NOT EXISTS (
              SELECT 1 FROM public.store_inventory si
              WHERE si.customer_id = p_customer
                AND si.store_id = mv.value->>'store_id'
                AND si.product_id = mv.value->>'product_id'
                AND si.deleted_at IS NULL
            )
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: stock row has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF EXISTS (
          SELECT 1
          FROM pg_catalog.jsonb_array_elements(
            COALESCE(rec.payload->'stocktake_lines', '[]'::jsonb)) AS ln(value)
          WHERE jsonb_typeof(ln.value) = 'object'
            AND NOT EXISTS (
              SELECT 1 FROM public.pos_products pp
              WHERE pp.customer_id = p_customer
                AND pp.id = ln.value->>'product_id'
            )
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: product has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        PERFORM public.pos_apply_stock_operation(
          p_customer, rec.entity_id, rec.payload, v_actor_id);

      ELSIF rec.entity_type = 'supplier' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        sup := rec.payload->'supplier';
        IF sup IS NULL OR jsonb_typeof(sup) <> 'object'
           OR NULLIF(btrim(COALESCE(sup->>'name', '')), '') IS NULL THEN
          RAISE EXCEPTION 'Supplier payload is missing or unnamed.';
        END IF;
        -- Mutable master data: newest payload wins, archive state rides
        -- along so a later unarchive/archive converges on every device.
        INSERT INTO public.suppliers (
          customer_id, id, name, contact_person, phone, email, address,
          notes, archived_at, created_by, created_at, updated_at,
          received_at)
        VALUES (
          p_customer, rec.entity_id, btrim(sup->>'name'),
          sup->>'contact_person', sup->>'phone', sup->>'email',
          sup->>'address', sup->>'notes',
          NULLIF(sup->>'archived_at', '')::timestamptz,
          COALESCE(NULLIF(sup->>'created_by', ''), v_actor_id),
          COALESCE((sup->>'created_at')::timestamptz, now()),
          COALESCE((sup->>'updated_at')::timestamptz, now()), now())
        ON CONFLICT (customer_id, id) DO UPDATE SET
          name = EXCLUDED.name,
          contact_person = EXCLUDED.contact_person,
          phone = EXCLUDED.phone,
          email = EXCLUDED.email,
          address = EXCLUDED.address,
          notes = EXCLUDED.notes,
          archived_at = EXCLUDED.archived_at,
          updated_at = EXCLUDED.updated_at,
          received_at = now();

      ELSIF rec.entity_type = 'purchase_order' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        po := rec.payload->'purchase_order';
        IF po IS NULL OR jsonb_typeof(po) <> 'object'
           OR NULLIF(po->>'supplier_id', '') IS NULL
           OR NULLIF(po->>'store_id', '') IS NULL
           OR COALESCE(po->>'status', '') NOT IN
              ('DRAFT', 'ORDERED', 'PARTIALLY_RECEIVED', 'FULLY_RECEIVED',
               'CANCELLED') THEN
          RAISE EXCEPTION 'Purchase order payload is missing or invalid.';
        END IF;
        -- Parent dependencies must have landed; deferral keeps the entry
        -- PENDING for the next pass rather than rejecting valid offline work.
        IF NOT EXISTS (
          SELECT 1 FROM public.suppliers
          WHERE customer_id = p_customer AND id = po->>'supplier_id'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: supplier has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.stores
          WHERE customer_id = p_customer AND id = po->>'store_id'
            AND deleted_at IS NULL
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: store has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        -- An archived supplier may still own historical orders; only NEW
        -- order creation is blocked locally, so the server mirrors rows
        -- as sent and lets the receipt path enforce receive eligibility.
        INSERT INTO public.purchase_orders (
          customer_id, id, supplier_id, store_id, status, notes,
          created_by, created_at, updated_at, submitted_at, cancelled_at,
          completed_at, received_at)
        VALUES (
          p_customer, rec.entity_id, po->>'supplier_id', po->>'store_id',
          po->>'status', po->>'notes',
          COALESCE(NULLIF(po->>'created_by', ''), v_actor_id),
          COALESCE((po->>'created_at')::timestamptz, now()),
          COALESCE((po->>'updated_at')::timestamptz, now()),
          NULLIF(po->>'submitted_at', '')::timestamptz,
          NULLIF(po->>'cancelled_at', '')::timestamptz,
          NULLIF(po->>'completed_at', '')::timestamptz, now())
        ON CONFLICT (customer_id, id) DO UPDATE SET
          supplier_id = EXCLUDED.supplier_id,
          store_id = EXCLUDED.store_id,
          status = EXCLUDED.status,
          notes = EXCLUDED.notes,
          submitted_at = COALESCE(
            public.purchase_orders.submitted_at, EXCLUDED.submitted_at),
          cancelled_at = COALESCE(
            public.purchase_orders.cancelled_at, EXCLUDED.cancelled_at),
          completed_at = COALESCE(
            public.purchase_orders.completed_at, EXCLUDED.completed_at),
          updated_at = EXCLUDED.updated_at,
          received_at = now();
        SELECT status INTO v_ord_status FROM public.purchase_orders
         WHERE customer_id = p_customer AND id = rec.entity_id;
        -- A draft push carries the order's whole line set. Lines the device
        -- no longer has are dropped first, so a re-added product (new line
        -- id, same product) does not trip the one-line-per-product key.
        IF v_ord_status = 'DRAFT'
           AND jsonb_typeof(rec.payload->'purchase_order_lines') = 'array'
           AND jsonb_array_length(rec.payload->'purchase_order_lines') > 0 THEN
          DELETE FROM public.purchase_order_lines ol
          WHERE ol.customer_id = p_customer AND ol.order_id = rec.entity_id
            AND ol.received_milliunits = 0
            AND NOT EXISTS (
              SELECT 1 FROM pg_catalog.jsonb_array_elements(
                rec.payload->'purchase_order_lines') AS l(value)
              WHERE l.value->>'id' = ol.id);
        END IF;
        -- Lines: identity fields are immutable once the order leaves DRAFT;
        -- received_milliunits is server-authoritative and never taken
        -- from the client payload.
        FOR pol IN
          SELECT value FROM pg_catalog.jsonb_array_elements(
            COALESCE(rec.payload->'purchase_order_lines', '[]'::jsonb))
            AS l(value)
          WHERE jsonb_typeof(l.value) = 'object'
        LOOP
          IF NULLIF(pol->>'product_id', '') IS NULL
             OR (pol->>'ordered_milliunits')::bigint IS NULL
             OR (pol->>'ordered_milliunits')::bigint <= 0
             OR (pol->>'unit_cost_minor_units')::bigint IS NULL
             OR (pol->>'unit_cost_minor_units')::bigint < 0 THEN
            RAISE EXCEPTION 'Purchase order line payload is invalid.';
          END IF;
          IF NOT EXISTS (
            SELECT 1 FROM public.pos_products pp
            WHERE pp.customer_id = p_customer
              AND pp.id = pol->>'product_id'
          ) THEN
            UPDATE public.sync_mirror
            SET apply_error = 'DEFERRED: product has not landed yet.',
                received_at = now()
            WHERE customer_id = p_customer
              AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
            deferred := deferred + 1;
            CONTINUE;
          END IF;
          IF v_ord_status = 'DRAFT' THEN
            -- Editable draft: header fields and lines may be restated.
            -- received_milliunits stays server-owned (always 0 on a draft).
            INSERT INTO public.purchase_order_lines (
              customer_id, id, order_id, product_id, line_no, description,
              ordered_milliunits, received_milliunits,
              unit_cost_minor_units, received_at)
            VALUES (
              p_customer, pol->>'id', rec.entity_id,
              pol->>'product_id',
              COALESCE((pol->>'line_no')::int, 0) + 1,
              pol->>'description',
              (pol->>'ordered_milliunits')::bigint, 0,
              (pol->>'unit_cost_minor_units')::bigint, now())
            ON CONFLICT (customer_id, id) DO UPDATE SET
              ordered_milliunits = EXCLUDED.ordered_milliunits,
              unit_cost_minor_units = EXCLUDED.unit_cost_minor_units,
              description = EXCLUDED.description,
              line_no = EXCLUDED.line_no,
              received_at = now();
          ELSE
            -- Ordered and beyond: lines are immutable identity. A replayed
            -- payload can only restate the same line, never rewrite it;
            -- received projections are owned by the receipt apply path.
            INSERT INTO public.purchase_order_lines (
              customer_id, id, order_id, product_id, line_no, description,
              ordered_milliunits, received_milliunits,
              unit_cost_minor_units, received_at)
            VALUES (
              p_customer, pol->>'id', rec.entity_id,
              pol->>'product_id',
              COALESCE((pol->>'line_no')::int, 0) + 1,
              pol->>'description',
              (pol->>'ordered_milliunits')::bigint, 0,
              (pol->>'unit_cost_minor_units')::bigint, now())
            ON CONFLICT (customer_id, id) DO NOTHING;
          END IF;
        END LOOP;

      ELSIF rec.entity_type = 'purchase_receipt' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        rc := rec.payload->'purchase_receipt';
        IF rc IS NULL OR jsonb_typeof(rc) <> 'object'
           OR NULLIF(rc->>'order_id', '') IS NULL
           OR NULLIF(rc->>'store_id', '') IS NULL THEN
          RAISE EXCEPTION 'Purchase receipt payload is missing.';
        END IF;
        -- Defer until every parent reference has landed: order, store and
        -- each line's product. Missing deps keep the entry PENDING.
        IF NOT EXISTS (
          SELECT 1 FROM public.purchase_orders po
          WHERE po.customer_id = p_customer AND po.id = rc->>'order_id'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: purchase order has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.stores
          WHERE customer_id = p_customer AND id = rc->>'store_id'
            AND deleted_at IS NULL
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: store has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF EXISTS (
          SELECT 1
          FROM pg_catalog.jsonb_array_elements(
            COALESCE(rec.payload->'purchase_receipt_lines', '[]'::jsonb))
            AS rl(value)
          WHERE jsonb_typeof(rl.value) = 'object'
            AND NOT EXISTS (
              SELECT 1 FROM public.pos_products pp
              WHERE pp.customer_id = p_customer
                AND pp.id = rl.value->>'product_id'
            )
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: product has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        PERFORM public.pos_apply_purchase_receipt(
          p_customer, rec.entity_id, rec.payload, v_actor_id);

      ELSIF rec.entity_type = 'direct_purchase' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        dp := rec.payload->'direct_purchase';
        IF dp IS NULL OR jsonb_typeof(dp) <> 'object'
           OR NULLIF(dp->>'store_id', '') IS NULL
           OR upper(COALESCE(dp->>'payment_method', '')) NOT IN
              ('CASH', 'BANK', 'LOAN') THEN
          RAISE EXCEPTION 'Direct purchase payload is missing or invalid.';
        END IF;
        -- Defer until every parent reference has landed: store and each
        -- line's product. Missing deps keep the entry PENDING.
        IF NOT EXISTS (
          SELECT 1 FROM public.stores
          WHERE customer_id = p_customer AND id = dp->>'store_id'
            AND deleted_at IS NULL
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: store has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF EXISTS (
          SELECT 1
          FROM pg_catalog.jsonb_array_elements(
            COALESCE(rec.payload->'direct_purchase_lines', '[]'::jsonb))
            AS dl(value)
          WHERE jsonb_typeof(dl.value) = 'object'
            AND NOT EXISTS (
              SELECT 1 FROM public.pos_products pp
              WHERE pp.customer_id = p_customer
                AND pp.id = dl.value->>'product_id'
            )
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: product has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        PERFORM public.pos_apply_direct_purchase(
          p_customer, rec.entity_id, rec.payload, v_actor_id);

      ELSE
        RAISE EXCEPTION 'Unknown entity type: %', rec.entity_type;
      END IF;

      UPDATE public.sync_mirror
      SET apply_status = 'APPLIED', applied_at = now(), apply_error = NULL
      WHERE customer_id = p_customer
        AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
      applied := applied + 1;

    EXCEPTION WHEN OTHERS THEN
      -- An ambiguity discovered after the pre-check (a concurrent link or
      -- delete) is still not a permanent refusal: leave the row PENDING so
      -- the operator can resolve it and the client keeps the outbox entry.
      IF SQLERRM LIKE 'LEGACY_REVERSAL_AMBIGUOUS:%' THEN
        UPDATE public.sync_mirror
        SET apply_error = SQLERRM,
            applied_at = NULL,
            received_at = now()
        WHERE customer_id = p_customer
          AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
        deferred := deferred + 1;
      ELSIF public.pos_sync_error_retryable(SQLSTATE) THEN
        -- Transient infrastructure/transaction failures must NOT become
        -- permanent rejections: a deadlock, serialization failure, lock timeout,
        -- cancelled query, dropped connection, or server shutdown says nothing
        -- about the record's validity. Leave the row PENDING with a RETRYABLE
        -- marker so the next apply pass (or the client's next push) tries again.
        -- Everything else — validation, authorization, FK/check violations,
        -- our own RAISE EXCEPTION business refusals (P0001) — is a permanent
        -- REJECTED the client quarantines for the operator.
        UPDATE public.sync_mirror
        SET apply_error = 'RETRYABLE: ' || SQLERRM,
            applied_at = NULL,
            received_at = now()
        WHERE customer_id = p_customer
          AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
        retryable := retryable + 1;
      ELSE
        UPDATE public.sync_mirror
        SET apply_status = 'REJECTED', applied_at = now(), apply_error = SQLERRM
        WHERE customer_id = p_customer
          AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
        rejected := rejected + 1;
      END IF;
    END;
  END LOOP;

  -- Two devices may have handed over, refunded or sent the same ቀሪ እቃ goods.
  -- The lists never ask for more than still waits; the rest is in ቀሪ እቃ.
  PERFORM public.pos_take_off_warehouse(p_customer, w.id, w.too_much::bigint)
  FROM (SELECT si.id, public.pos_pickup_at_warehouse(p_customer, si.id)
          - GREATEST(0, public.pos_billed_to_smallest(
              si.billing_quantity_milliunits, si.unit_factor_milliunits)
            - (SELECT COALESCE(SUM(k.quantity_milliunits), 0) FROM public.sale_pickups k
                WHERE k.customer_id = p_customer AND k.sale_item_id = si.id)) AS too_much
        FROM public.sale_items si
        WHERE si.customer_id = p_customer AND si.id = ANY (v_sent_items)
          AND NOT EXISTS (SELECT 1 FROM public.sync_mirror m
            WHERE m.customer_id = p_customer AND m.apply_status = 'PENDING'
              AND m.entity_type = 'picklist_item'
              AND m.payload->'picklist_item'->>'sale_item_id' = si.id)) w
  WHERE w.too_much > 0;

  SELECT count(*) INTO left_over FROM public.sync_mirror
  WHERE customer_id = p_customer AND apply_status = 'PENDING';

  RETURN jsonb_build_object(
    'applied', applied, 'rejected', rejected, 'pending', left_over,
    'deferred', deferred, 'retryable', retryable);
END;
$_$;

CREATE FUNCTION public.pos_sync_changed(p_customer uuid, p_pages jsonb) RETURNS text[]
    LANGUAGE plpgsql STABLE
    SET search_path TO 'pg_catalog'
    AS $$
DECLARE
  v_page jsonb;
  v_after text;
  v_found boolean;
  v_changed text[] := '{}';
BEGIN
  FOR v_page IN SELECT value FROM jsonb_array_elements(p_pages) LOOP
    v_after := CASE
      WHEN v_page->>'seq' IS NOT NULL THEN
        format('status = ''APPLIED'' AND cloud_seq > %L', v_page->>'seq')
      WHEN v_page->>'at' IS NULL THEN 'true'
      WHEN v_page->'keys' IS NULL THEN format('received_at >= %L', v_page->>'at')
      ELSE format('(received_at, %s) > (%L, %s)',
        (SELECT string_agg(format('%I', k), ', ' ORDER BY n)
           FROM jsonb_array_elements_text(v_page->'keys') WITH ORDINALITY x(k, n)),
        v_page->>'at',
        (SELECT string_agg(format('%L', v), ', ' ORDER BY n)
           FROM jsonb_array_elements_text(v_page->'values') WITH ORDINALITY x(v, n)))
    END;
    EXECUTE format('SELECT EXISTS (SELECT 1 FROM public.%I WHERE customer_id = %L AND %s)',
      v_page->>'from', p_customer, v_after) INTO v_found;
    IF v_found THEN
      v_changed := v_changed || (v_page->>'table');
    END IF;
  END LOOP;
  RETURN v_changed;
END;
$$;

CREATE FUNCTION public.pos_sync_error_retryable(p_sqlstate text) RETURNS boolean
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  SELECT p_sqlstate IN (
    '40001',  -- serialization_failure
    '40P01',  -- deadlock_detected
    '55P03',  -- lock_not_available
    '57014',  -- query_canceled
    '57P01', '57P02', '57P03',  -- admin_shutdown / crash_shutdown / cannot_connect_now
    '53300',  -- too_many_connections
    '53400',  -- configuration_limit_exceeded
    '08000', '08001', '08003', '08004', '08006', '08007', '08P01'
  );
$$;

CREATE FUNCTION public.pos_sync_recover(p_customer uuid, p_device_fingerprint text, p_entries jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  e          jsonb;
  v_type     text;
  v_id       text;
  v_entry_id text;
  v_status   text;
  v_error    text;
  v_results  jsonb := '[]'::jsonb;
BEGIN
  IF p_customer IS NULL
     OR p_entries IS NULL
     OR jsonb_typeof(p_entries) <> 'array' THEN
    RAISE EXCEPTION 'Recovery entries must be a JSON array.';
  END IF;
  IF jsonb_array_length(p_entries) > 200 THEN
    RAISE EXCEPTION 'Too many recovery entries (max 200).';
  END IF;

  FOR e IN SELECT * FROM jsonb_array_elements(p_entries) LOOP
    v_type     := NULLIF(btrim(COALESCE(e->>'entity_type', '')), '');
    v_id       := NULLIF(btrim(COALESCE(e->>'entity_id', '')), '');
    v_entry_id := NULLIF(btrim(COALESCE(e->>'entry_id', '')), '');
    IF v_type IS NULL OR v_id IS NULL THEN
      v_results := v_results || jsonb_build_object(
        'entry_id', v_entry_id, 'entity_type', v_type, 'entity_id', v_id,
        'status', 'rejected',
        'error', 'Recovery entry needs an entity type and id.');
      CONTINUE;
    END IF;

    SELECT apply_status, apply_error INTO v_status, v_error
    FROM public.sync_mirror
    WHERE customer_id = p_customer
      AND entity_type = v_type AND entity_id = v_id
    FOR UPDATE;

    IF NOT FOUND THEN
      -- The gateway refused this entry before it ever staged (bad entity
      -- type, oversized payload). There is nothing server-side to recover;
      -- the client keeps it quarantined with this explanation.
      v_results := v_results || jsonb_build_object(
        'entry_id', v_entry_id, 'entity_type', v_type, 'entity_id', v_id,
        'status', 'missing',
        'error', 'The cloud has no staged record for this entry.');
      CONTINUE;
    END IF;

    IF v_status = 'REJECTED' THEN
      -- The ONLY transition recovery may make. The previous refusal is
      -- preserved in the audit trail and in the PENDING row's apply_error
      -- until the next verdict overwrites it.
      UPDATE public.sync_mirror
      SET apply_status = 'PENDING',
          apply_error = 'RECOVERY: operator retry; previous refusal: '
                        || COALESCE(apply_error, ''),
          applied_at = NULL,
          received_at = now()
      WHERE customer_id = p_customer
        AND entity_type = v_type AND entity_id = v_id;

      INSERT INTO public.pos_audit_logs
        (id, customer_id, user_id, action, details, created_at)
      VALUES (
        gen_random_uuid(), p_customer, 'system', 'SYNC_RECOVERY',
        v_type || ' ' || v_id || ' re-queued after rejection. Previous refusal: '
          || COALESCE(v_error, ''), now());
    END IF;
    -- APPLIED and PENDING rows are reported as they are; only REJECTED rows
    -- were re-queued above.
  END LOOP;

  -- Re-validate everything that is PENDING — the recovered rows plus any
  -- backlog — through the same apply path a push uses.
  PERFORM public.pos_sync_apply(p_customer, 500, p_device_fingerprint);

  -- Read back the verdict for every requested entry.
  v_results := '[]'::jsonb;
  FOR e IN SELECT * FROM jsonb_array_elements(p_entries) LOOP
    v_type     := NULLIF(btrim(COALESCE(e->>'entity_type', '')), '');
    v_id       := NULLIF(btrim(COALESCE(e->>'entity_id', '')), '');
    v_entry_id := NULLIF(btrim(COALESCE(e->>'entry_id', '')), '');
    IF v_type IS NULL OR v_id IS NULL THEN
      v_results := v_results || jsonb_build_object(
        'entry_id', v_entry_id, 'entity_type', v_type, 'entity_id', v_id,
        'status', 'rejected',
        'error', 'Recovery entry needs an entity type and id.');
      CONTINUE;
    END IF;

    SELECT apply_status, apply_error INTO v_status, v_error
    FROM public.sync_mirror
    WHERE customer_id = p_customer
      AND entity_type = v_type AND entity_id = v_id;

    IF NOT FOUND THEN
      v_results := v_results || jsonb_build_object(
        'entry_id', v_entry_id, 'entity_type', v_type, 'entity_id', v_id,
        'status', 'missing',
        'error', 'The cloud has no staged record for this entry.');
    ELSIF v_status = 'APPLIED' THEN
      v_results := v_results || jsonb_build_object(
        'entry_id', v_entry_id, 'entity_type', v_type, 'entity_id', v_id,
        'status', 'applied');
    ELSIF v_status = 'REJECTED' THEN
      v_results := v_results || jsonb_build_object(
        'entry_id', v_entry_id, 'entity_type', v_type, 'entity_id', v_id,
        'status', 'rejected',
        'error', v_error);
    ELSIF COALESCE(v_error, '') LIKE 'ACTOR_AUTH_REQUIRED:%'
       OR COALESCE(v_error, '') LIKE 'DEFERRED:%' THEN
      v_results := v_results || jsonb_build_object(
        'entry_id', v_entry_id, 'entity_type', v_type, 'entity_id', v_id,
        'status', 'deferred',
        'error', v_error);
    ELSE
      v_results := v_results || jsonb_build_object(
        'entry_id', v_entry_id, 'entity_type', v_type, 'entity_id', v_id,
        'status', 'stored',
        'error', v_error);
    END IF;
  END LOOP;

  RETURN jsonb_build_object('results', v_results);
END;
$$;

CREATE FUNCTION public.pos_take_picklist_pickup_item(p_customer uuid, p_user text, p_picklist_id text, p_item_id text, p_new_taken integer) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_item      record;
  v_header    record;
  v_si        record;
  v_total     bigint;
  v_requested bigint;
  v_part_new  bigint;
  v_delta     bigint;
  v_ordered   bigint;
  v_used      bigint;
  v_waiting   bigint;
  v_at_wh     bigint;
  v_other     bigint;
  v_status    text;
  v_op        text;
BEGIN
  IF NOT public.pos_user_has_any_feature(
       p_customer, p_user, ARRAY['warehouse', 'warehouse_fill']) THEN
    PERFORM public.pos_require_feature(p_customer, p_user, 'pickups');
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));

  SELECT * INTO v_header FROM public.picklists p
  WHERE p.customer_id = p_customer AND p.id = p_picklist_id
    AND p.deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Picklist not found.';
  END IF;
  SELECT * INTO v_item FROM public.picklist_items pi
  WHERE pi.customer_id = p_customer AND pi.picklist_id = p_picklist_id
    AND pi.id = p_item_id AND pi.deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Item not found.';
  END IF;
  IF v_item.pickup_milliunits IS NULL OR v_item.sale_item_id IS NULL THEN
    IF v_header.status = 'COMPLETED' THEN
      RAISE EXCEPTION 'A completed picklist can no longer be edited.';
    END IF;
    RETURN jsonb_build_object('ok', true, 'handled', false);
  END IF;
  IF v_header.status = 'COMPLETED' THEN
    RAISE EXCEPTION 'A completed picklist can no longer be edited.';
  END IF;

  SELECT * INTO v_si FROM public.sale_items si
  WHERE si.customer_id = p_customer AND si.id = v_item.sale_item_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sale line not found.';
  END IF;

  -- Delta rule: the part of the pickup given at taken_qty = p_new_taken
  -- minus the part that was already given at the old taken_qty.
  v_total := v_item.pickup_milliunits;
  v_requested := v_item.requested_qty;
  v_part_new := CASE WHEN p_new_taken >= v_requested THEN v_total
                     ELSE v_total * p_new_taken / v_requested END;
  v_delta := v_part_new
           - CASE WHEN v_item.taken_qty >= v_requested THEN v_total
                  ELSE v_total * v_item.taken_qty / v_requested END;
  IF v_delta < 0 THEN
    RAISE EXCEPTION 'This quantity was already given; record a cancellation in Pickups instead.';
  END IF;
  IF v_delta = 0 THEN
    RETURN jsonb_build_object('ok', true, 'handled', true);
  END IF;

  v_ordered := public.pos_billed_to_smallest(
    v_si.billing_quantity_milliunits, v_si.unit_factor_milliunits);
  SELECT COALESCE(SUM(pk.quantity_milliunits)
                  FILTER (WHERE pk.kind = 'PICKUP'), 0)
       + COALESCE(SUM(pk.quantity_milliunits)
                  FILTER (WHERE pk.kind = 'CANCEL'), 0)
    INTO v_used
  FROM public.sale_pickups pk
  WHERE pk.customer_id = p_customer AND pk.sale_item_id = v_item.sale_item_id;
  v_waiting := GREATEST(v_ordered - v_used, 0);
  v_at_wh := public.pos_pickup_at_warehouse(p_customer, v_item.sale_item_id);
  -- After this update the line still holds (total - part_new) untaken
  -- pickup milliunits at the warehouse; only the delta leaves it.
  v_other := GREATEST(v_at_wh - (v_total - v_part_new), 0);
  IF v_delta > GREATEST(v_waiting - v_other, 0) THEN
    RAISE EXCEPTION 'Pickup exceeds the waiting quantity.';
  END IF;

  IF v_item.pickup_store_id IS NOT NULL
     AND v_si.stock_store_id IS NOT NULL
     AND v_item.pickup_store_id <> v_si.stock_store_id THEN
    -- Post the warehouse -> counter transfer through the shared ledger
    -- helper so balances move only with matching TRANSFER_OUT/TRANSFER_IN
    -- movements.
    -- Unique per call: two takes of the same item with the same delta are
    -- two real transfers. Replays are safe anyway — a repeated p_new_taken
    -- yields delta 0 and returns before reaching this block.
    v_op := 'pickup_to_warehouse:' || v_item.id || ':'
            || gen_random_uuid()::text;
    PERFORM public.pos_apply_stock_operation(
      p_customer, v_op,
      jsonb_build_object(
        'stock_operation', jsonb_build_object(
          'kind', 'TRANSFER', 'status', 'POSTED',
          'store_id', v_item.pickup_store_id,
          'to_store_id', v_si.stock_store_id,
          'notes', 'PICKUP_TO_WAREHOUSE',
          'source_kind', 'PICKUP_TO_WAREHOUSE',
          'source_id', v_item.id,
          'created_by', p_user,
          'created_at', now(), 'posted_at', now()),
        'stock_movements', jsonb_build_array(
          jsonb_build_object(
            'id', v_op || ':0', 'operation_id', v_op,
            'kind', 'TRANSFER_OUT',
            'store_id', v_item.pickup_store_id,
            'product_id', v_si.product_id,
            'quantity_milliunits', v_delta,
            'occurred_at', now(), 'created_at', now()),
          jsonb_build_object(
            'id', v_op || ':1', 'operation_id', v_op,
            'kind', 'TRANSFER_IN',
            'store_id', v_si.stock_store_id,
            'product_id', v_si.product_id,
            'quantity_milliunits', v_delta,
            'occurred_at', now(), 'created_at', now()))),
      p_user);
  END IF;

  INSERT INTO public.sale_pickups
    (customer_id, id, sale_id, sale_item_id, kind, quantity_milliunits,
     refund_minor_units, created_by, created_at, received_at)
  VALUES (
    p_customer, gen_random_uuid()::text, v_si.sale_id,
    v_si.id, 'PICKUP', v_delta, 0, p_user, now(), now());
  UPDATE public.picklist_items
  SET taken_qty = p_new_taken, updated_at = now()
  WHERE customer_id = p_customer AND id = p_item_id;

  SELECT CASE
    WHEN bool_and(taken_qty >= requested_qty) THEN 'COMPLETED'
    WHEN bool_and(taken_qty <= 0) THEN 'PENDING'
    ELSE 'PARTIAL' END
    INTO v_status
  FROM public.picklist_items
  WHERE customer_id = p_customer AND picklist_id = p_picklist_id
    AND deleted_at IS NULL;
  UPDATE public.picklists
  SET status = COALESCE(v_status, 'PENDING'), updated_at = now()
  WHERE customer_id = p_customer AND id = p_picklist_id;

  RETURN jsonb_build_object('ok', true, 'handled', true, 'status', v_status);
END;
$$;

CREATE FUNCTION public.pos_tidy(p_customer uuid) RETURNS void
    LANGUAGE sql
    SET search_path TO ''
    AS $$
  DELETE FROM public.sync_mirror
  WHERE customer_id = p_customer AND apply_status = 'APPLIED'
    AND received_at < now() - interval '60 days';
  DELETE FROM public.picklists
  WHERE customer_id = p_customer AND updated_at < now() - interval '90 days'
    AND (status = 'COMPLETED' OR deleted_at IS NOT NULL);
  DELETE FROM public.rate_limit_buckets
  WHERE updated_at < now() - interval '2 days';
$$;

CREATE FUNCTION public.pos_give_picklist_items(p_customer uuid, p_user text, p_picklist_id text, p_items jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_header  record;
  v_item    record;
  v_line    record;
  v_give    record;
  v_qty     bigint;
  v_waiting bigint;
  v_status  text;
  v_op      text;
BEGIN
  -- Saves how much of each line is given. A line of a collect-later sale also
  -- hands the goods over: the PICKUP row and the transfer from the warehouse
  -- to the sale's store are written with it. The device does the same in
  -- SqflitePicklistRepository.updateItemQuantities.
  IF NOT public.pos_user_has_any_feature(
       p_customer, p_user, ARRAY['warehouse', 'warehouse_fill']) THEN
    PERFORM public.pos_require_feature(p_customer, p_user, 'warehouse_fill');
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));

  SELECT * INTO v_header FROM public.picklists p
  WHERE p.customer_id = p_customer AND p.id = p_picklist_id
    AND p.deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Picklist not found.';
  END IF;
  IF v_header.status = 'COMPLETED' THEN
    RAISE EXCEPTION 'A completed picklist can no longer be edited.';
  END IF;

  FOR v_give IN
    SELECT x.id, x.taken_qty
    FROM pg_catalog.jsonb_to_recordset(p_items) AS x(id text, taken_qty int)
  LOOP
    SELECT * INTO v_item FROM public.picklist_items pi
    WHERE pi.customer_id = p_customer AND pi.picklist_id = p_picklist_id
      AND pi.id = v_give.id AND pi.deleted_at IS NULL FOR UPDATE;
    CONTINUE WHEN NOT FOUND;
    IF v_give.taken_qty IS NULL OR v_give.taken_qty < 0 THEN
      RAISE EXCEPTION 'Taken quantity must be a non-negative whole number.';
    END IF;
    IF v_give.taken_qty > v_item.requested_qty THEN
      RAISE EXCEPTION 'More than the list has can not be given.';
    END IF;

    SELECT si.*, public.pos_billed_to_smallest(
             si.billing_quantity_milliunits, si.unit_factor_milliunits)
             AS ordered
      INTO v_line
    FROM public.sale_items si
    JOIN public.sales sa
      ON sa.customer_id = si.customer_id AND sa.id = si.sale_id
    WHERE si.customer_id = p_customer AND si.id = v_item.sale_item_id
      AND sa.collect_later;
    IF FOUND AND COALESCE(v_item.pickup_milliunits, 0) > 0 THEN
      v_qty := v_item.pickup_milliunits * v_give.taken_qty
                 / v_item.requested_qty
             - v_item.pickup_milliunits * v_item.taken_qty
                 / v_item.requested_qty;
      IF v_qty < 0 THEN
        RAISE EXCEPTION 'This quantity was already given; record a cancellation in ቀሪ እቃ instead.';
      END IF;
      SELECT v_line.ordered - COALESCE(SUM(pk.quantity_milliunits), 0)
        INTO v_waiting
      FROM public.sale_pickups pk
      WHERE pk.customer_id = p_customer
        AND pk.sale_item_id = v_item.sale_item_id;
      IF v_qty > v_waiting THEN
        RAISE EXCEPTION 'Pickup exceeds the waiting quantity.';
      END IF;
      IF v_qty > 0 THEN
        IF v_item.pickup_store_id IS NOT NULL
           AND v_line.stock_store_id IS NOT NULL
           AND v_item.pickup_store_id <> v_line.stock_store_id THEN
          v_op := gen_random_uuid()::text;
          PERFORM public.pos_apply_stock_operation(
            p_customer, v_op,
            jsonb_build_object(
              'stock_operation', jsonb_build_object(
                'kind', 'TRANSFER', 'status', 'POSTED',
                'store_id', v_item.pickup_store_id,
                'to_store_id', v_line.stock_store_id,
                'notes', 'PICKUP_TO_WAREHOUSE',
                'source_kind', 'PICKUP_TO_WAREHOUSE',
                'source_id', v_item.id,
                'created_by', p_user,
                'created_at', now(), 'posted_at', now()),
              'stock_movements', jsonb_build_array(
                jsonb_build_object(
                  'id', v_op || ':0', 'operation_id', v_op,
                  'kind', 'TRANSFER_OUT',
                  'store_id', v_item.pickup_store_id,
                  'product_id', v_line.product_id,
                  'quantity_milliunits', v_qty,
                  'occurred_at', now(), 'created_at', now()),
                jsonb_build_object(
                  'id', v_op || ':1', 'operation_id', v_op,
                  'kind', 'TRANSFER_IN',
                  'store_id', v_line.stock_store_id,
                  'product_id', v_line.product_id,
                  'quantity_milliunits', v_qty,
                  'occurred_at', now(), 'created_at', now()))),
            p_user);
        END IF;
        INSERT INTO public.sale_pickups
          (customer_id, id, sale_id, sale_item_id, kind, quantity_milliunits,
           refund_minor_units, created_by, created_at, received_at)
        VALUES (
          p_customer, gen_random_uuid()::text, v_line.sale_id,
          v_line.id, 'PICKUP', v_qty, 0, p_user, now(), now());
      END IF;
    END IF;
    UPDATE public.picklist_items
    SET taken_qty = v_give.taken_qty, updated_at = now()
    WHERE customer_id = p_customer AND id = v_item.id;
  END LOOP;

  SELECT CASE
    WHEN bool_and(taken_qty >= requested_qty) THEN 'COMPLETED'
    WHEN bool_and(taken_qty <= 0) THEN 'PENDING'
    ELSE 'PARTIAL' END
    INTO v_status
  FROM public.picklist_items
  WHERE customer_id = p_customer AND picklist_id = p_picklist_id
    AND deleted_at IS NULL;
  v_status := COALESCE(v_status, 'PENDING');
  UPDATE public.picklists SET status = v_status, updated_at = now()
  WHERE customer_id = p_customer AND id = p_picklist_id;
  RETURN jsonb_build_object('ok', true, 'status', v_status);
END;
$$;

CREATE FUNCTION public.pos_touch_received_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  NEW.received_at := now();
  RETURN NEW;
END;
$$;

CREATE FUNCTION public.pos_touch_user_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.updated_at IS NULL
       OR NEW.updated_at <= COALESCE(NEW.created_at, now()) THEN
      NEW.updated_at := now();
    END IF;
  ELSIF NEW.updated_at IS NULL
        OR OLD.updated_at IS NULL
        OR NEW.updated_at <= OLD.updated_at THEN
    NEW.updated_at := now();
  END IF;
  RETURN NEW;
END;
$$;

CREATE FUNCTION public.pos_update_product_unit_chain(p_customer uuid, p_actor text, p_product_id text, p_pack_units_json text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_old text;
  v_unit text;
  v_old_total bigint;
  v_new_total bigint;
  si record;
  v_new bigint;
  v_delta bigint;
  v_reorder bigint;
  v_op text;
  v_now text := to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
  v_note text;
  v_adjusted int := 0;
BEGIN
  IF p_customer IS NULL OR p_actor IS NULL OR p_product_id IS NULL THEN
    RAISE EXCEPTION 'Customer, actor and product are required.';
  END IF;
  SELECT pack_units_json, unit INTO v_old, v_unit
  FROM public.pos_products
  WHERE customer_id = p_customer AND id = p_product_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Product not found.';
  END IF;
  v_old_total := public.pos_pack_total_factor(v_old);
  v_new_total := public.pos_pack_total_factor(p_pack_units_json);

  IF v_old_total <> v_new_total THEN
    IF EXISTS (
      SELECT 1 FROM public.stocktake_lines l
      JOIN public.stock_operations o
        ON o.customer_id = l.customer_id AND o.id = l.operation_id
      WHERE l.customer_id = p_customer AND l.product_id = p_product_id
        AND o.status = 'DRAFT') THEN
      RAISE EXCEPTION
        'Finish or cancel the open stocktake for this product before changing its unit sizes.';
    END IF;
  END IF;

  -- Write the new chain BEFORE posting adjustments: the avg_cost_mm
  -- rescale trigger fires here so the movements below stamp the rescaled
  -- per-smallest-unit cost, matching the native repository's order.
  UPDATE public.pos_products
  SET pack_units_json = NULLIF(p_pack_units_json, ''), updated_at = now()
  WHERE customer_id = p_customer AND id = p_product_id;

  IF v_old_total <> v_new_total THEN
    v_note := 'Unit size change: ' || (v_old_total::numeric / 1000)::text
      || ' to ' || (v_new_total::numeric / 1000)::text
      || ' smallest units per ' || COALESCE(v_unit, 'unit') || '; '
      || COALESCE(v_unit, 'unit') || ' count kept.';
    FOR si IN
      SELECT * FROM public.store_inventory
      WHERE customer_id = p_customer AND product_id = p_product_id
        AND deleted_at IS NULL
      ORDER BY store_id
      FOR UPDATE
    LOOP
      v_new := public.pos_rescale_milliunits(
        si.on_hand_milliunits, v_old_total, v_new_total);
      v_delta := v_new - si.on_hand_milliunits;
      IF v_delta <> 0 THEN
        v_op := 'op:' || pg_catalog.gen_random_uuid()::text;
        PERFORM public.pos_apply_stock_operation(
          p_customer,
          v_op,
          jsonb_build_object(
            'stock_operation', jsonb_build_object(
              'id', v_op,
              'kind', 'ADJUSTMENT',
              'status', 'POSTED',
              'store_id', si.store_id,
              'to_store_id', NULL,
              'notes', v_note,
              'created_by', p_actor,
              'created_at', v_now,
              'posted_at', v_now),
            'stock_movements', jsonb_build_array(jsonb_build_object(
              'id', v_op || ':mv:0',
              'operation_id', v_op,
              'kind', CASE WHEN v_delta > 0 THEN 'ADJUSTMENT_IN'
                           ELSE 'ADJUSTMENT_OUT' END,
              'store_id', si.store_id,
              'product_id', p_product_id,
              'quantity_milliunits', abs(v_delta),
              'occurred_at', v_now,
              'created_at', v_now)),
            'stocktake_lines', '[]'::jsonb),
          p_actor);
        v_adjusted := v_adjusted + 1;
      END IF;
      v_reorder := public.pos_rescale_milliunits(
        si.reorder_milliunits, v_old_total, v_new_total);
      IF v_reorder <> si.reorder_milliunits THEN
        UPDATE public.store_inventory
        SET reorder_milliunits = v_reorder, updated_at = now()
        WHERE customer_id = p_customer AND id = si.id;
      END IF;
    END LOOP;
    INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details)
    VALUES (pg_catalog.gen_random_uuid()::text, p_customer, p_actor,
            'STOCK_UNIT_RESCALE',
            p_product_id || ': ' || v_old_total || ' -> ' || v_new_total
              || ' smallest milliunits per biggest unit, '
              || v_adjusted || ' store(s) adjusted');
  END IF;

  RETURN jsonb_build_object(
    'old_total_milliunits', v_old_total,
    'new_total_milliunits', v_new_total,
    'adjusted_stores', v_adjusted);
END;
$$;

CREATE FUNCTION public.pos_user_has_any_feature(p_customer uuid, p_user text, p_features text[]) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.pos_users u
    WHERE u.customer_id = p_customer
      AND u.id = p_user
      AND u.active = true
      AND u.deleted_at IS NULL
      AND (u.role = 'OWNER' OR u.permissions ?| p_features)
  );
$$;

CREATE FUNCTION public.pos_user_has_feature(p_customer uuid, p_user text, p_feature text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.pos_users u
    WHERE u.customer_id = p_customer
      AND u.id = p_user
      AND u.active = true
      AND u.deleted_at IS NULL
      AND (u.role = 'OWNER' OR u.permissions ? p_feature)
  );
$$;

CREATE FUNCTION public.pos_void_edit_stock(p_customer uuid, p_user text, p_sale_id text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_op_id text := 'void-edit:' || p_sale_id;
  v_now timestamptz := now();
  v_row record;
  v_movements jsonb := '[]'::jsonb;
  v_store text;
BEGIN
  IF EXISTS (
    SELECT 1 FROM public.stock_operations
     WHERE customer_id = p_customer AND id = v_op_id
  ) THEN
    RETURN;
  END IF;
  FOR v_row IN
    SELECT m.store_id, m.product_id,
           SUM(m.qty)::bigint AS net,
           (SELECT si.unit_cost_mm FROM public.sale_items si
             WHERE si.customer_id = p_customer AND si.sale_id = p_sale_id
               AND si.product_id = m.product_id
             ORDER BY si.id LIMIT 1) AS cost_mm
      FROM (
        SELECT mv.store_id, mv.product_id,
               CASE WHEN mv.kind = 'ADJUSTMENT_IN' THEN -mv.quantity_milliunits
                    ELSE mv.quantity_milliunits END AS qty,
               true AS of_edit
          FROM public.stock_movements mv
          JOIN public.stock_operations o
            ON o.customer_id = mv.customer_id AND o.id = mv.operation_id
          JOIN public.sale_revisions r
            ON r.customer_id = o.customer_id AND r.id = o.source_id
         WHERE mv.customer_id = p_customer AND o.source_kind = 'SALE_EDIT'
           AND r.sale_id = p_sale_id AND mv.status = 'APPLIED'
        UNION ALL
        -- Goods an edit added and ቀሪ እቃ then refunded came back already.
        SELECT COALESCE(d.store_id, si.stock_store_id), si.product_id,
               COALESCE(d.quantity_milliunits, 0) - k.qty, false
          FROM public.sale_items si
          JOIN (SELECT sale_item_id, SUM(quantity_milliunits) AS qty
                  FROM public.sale_pickups
                 WHERE customer_id = p_customer AND sale_id = p_sale_id
                   AND kind = 'CANCEL'
                 GROUP BY sale_item_id) k ON k.sale_item_id = si.id
          LEFT JOIN public.stock_movements d
            ON d.customer_id = p_customer AND d.sale_item_id = si.id
           AND d.kind = 'SALE_DEDUCTION'
         WHERE si.customer_id = p_customer AND si.sale_id = p_sale_id
           AND si.stock_store_id IS NOT NULL
           AND COALESCE(d.status, 'APPLIED') = 'APPLIED'
           AND k.qty > COALESCE(d.quantity_milliunits, 0)) m
     GROUP BY m.store_id, m.product_id
    HAVING bool_or(m.of_edit)
     ORDER BY m.product_id, m.store_id
  LOOP
    IF v_row.net = 0 THEN
      CONTINUE;
    END IF;
    v_store := COALESCE(v_store, v_row.store_id);
    IF v_row.net < 0 AND v_row.cost_mm IS NOT NULL THEN
      -- The line restoration averaged in goods the edit had already returned;
      -- take them out of the average again at the same cost.
      UPDATE public.pos_products pp
         SET avg_cost_mm = ROUND((pp.avg_cost_mm::numeric * h.total
               + v_row.cost_mm::numeric * v_row.net) / (h.total + v_row.net)),
             received_at = v_now
        FROM (SELECT SUM(on_hand_milliunits) AS total
                FROM public.store_inventory
               WHERE customer_id = p_customer
                 AND product_id = v_row.product_id
                 AND deleted_at IS NULL) h
       WHERE pp.customer_id = p_customer AND pp.id = v_row.product_id
         AND h.total + v_row.net > 0
         AND pp.avg_cost_mm::numeric * h.total
             + v_row.cost_mm::numeric * v_row.net > 0;
    END IF;
    v_movements := v_movements || jsonb_build_object(
      'id', v_op_id || ':' || v_row.store_id || ':' || v_row.product_id,
      'operation_id', v_op_id,
      'kind', CASE WHEN v_row.net > 0
                   THEN 'ADJUSTMENT_IN' ELSE 'ADJUSTMENT_OUT' END,
      'store_id', v_row.store_id,
      'product_id', v_row.product_id,
      'quantity_milliunits', abs(v_row.net),
      'occurred_at', v_now,
      'created_at', v_now,
      'unit_cost_mm', CASE WHEN v_row.net > 0 THEN v_row.cost_mm END);
  END LOOP;
  IF jsonb_array_length(v_movements) = 0 THEN
    RETURN;
  END IF;
  PERFORM public.pos_apply_stock_operation(
    p_customer, v_op_id,
    jsonb_build_object(
      'stock_operation', jsonb_build_object(
        'kind', 'ADJUSTMENT',
        'status', 'POSTED',
        'store_id', v_store,
        'notes', 'Void of edited sale ' || p_sale_id,
        'source_kind', 'SALE_EDIT',
        'source_id', v_op_id,
        'created_by', p_user,
        'created_at', v_now,
        'posted_at', v_now),
      'stocktake_lines', '[]'::jsonb,
      'stock_movements', v_movements),
    p_user);
END;
$$;

CREATE FUNCTION public.pos_void_money(p_customer uuid, p_sale_id text, OUT total bigint, OUT cash bigint, OUT account bigint, OUT repaid bigint) RETURNS record
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_sale public.sales%ROWTYPE;
  v_cash bigint;
  v_bank bigint;
  v_loan bigint;
BEGIN
  total := 0; cash := 0; account := 0; repaid := 0;
  SELECT * INTO v_sale FROM public.sales s
  WHERE s.customer_id = p_customer AND s.id = p_sale_id
    AND s.status = 'COMPLETED';
  IF NOT FOUND THEN
    RETURN;
  END IF;
  -- What was paid for the sale, less what ቀሪ እቃ refunds gave back already.
  SELECT COALESCE(SUM(sp.amount_minor_units) FILTER (WHERE sp.method = 'CASH'),
           CASE WHEN count(*) = 0 AND v_sale.payment_method = 'CASH' THEN v_sale.total_minor_units ELSE 0 END),
         COALESCE(SUM(sp.amount_minor_units) FILTER (WHERE sp.method = 'BANK'),
           CASE WHEN count(*) = 0 AND v_sale.payment_method = 'BANK' THEN v_sale.total_minor_units ELSE 0 END),
         COALESCE(SUM(sp.amount_minor_units) FILTER (WHERE sp.method = 'LOAN'),
           CASE WHEN count(*) = 0 AND v_sale.payment_method = 'LOAN' THEN v_sale.total_minor_units ELSE 0 END)
    INTO v_cash, v_bank, v_loan
  FROM public.sale_payments sp
  WHERE sp.customer_id = p_customer AND sp.sale_id = p_sale_id;
  SELECT v_cash - COALESCE(SUM(pk.refund_minor_units) FILTER (WHERE pk.refund_method = 'CASH'), 0),
         v_bank - COALESCE(SUM(pk.refund_minor_units) FILTER (WHERE pk.refund_method = 'BANK'), 0)
    INTO v_cash, v_bank
  FROM public.sale_pickups pk
  WHERE pk.customer_id = p_customer AND pk.sale_id = p_sale_id AND pk.kind = 'CANCEL';
  -- Plus what the customer repaid beyond the debt that survives the void
  -- (owner decision 2026-12-13).
  IF v_loan > 0 AND v_sale.credit_customer_id IS NOT NULL THEN
    repaid := public.pos_void_repaid(p_customer, p_sale_id);
  END IF;
  total := GREATEST(v_cash + v_bank + repaid, 0);
  cash := LEAST(GREATEST(v_cash + repaid, 0), total);
  -- What the account has to be charged to be right again: the repaid money
  -- that goes back, or money given back earlier for goods never paid.
  account := GREATEST(repaid, -(v_cash + v_bank));
END;
$$;

CREATE FUNCTION public.pos_void_refund_amount(p_customer uuid, p_sale_id text) RETURNS bigint
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  SELECT m.total FROM public.pos_void_money(p_customer, p_sale_id) m;
$$;

CREATE FUNCTION public.pos_void_repaid(p_customer uuid, p_sale_id text) RETURNS bigint
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_credit_customer text;
  v_repaid bigint;
  v_loans bigint;
  v_credits bigint;
  v_remaining bigint;
BEGIN
  SELECT s.credit_customer_id INTO v_credit_customer
  FROM public.sales s
  WHERE s.customer_id = p_customer AND s.id = p_sale_id
    AND s.status = 'COMPLETED';
  IF v_credit_customer IS NULL THEN
    RETURN 0;
  END IF;
  -- Debt that survives the void: every other completed sale's loan tender…
  SELECT COALESCE(SUM(COALESCE(
           (SELECT SUM(sp.amount_minor_units)
            FROM public.sale_payments sp
            WHERE sp.customer_id = s.customer_id
              AND sp.sale_id = s.id
              AND sp.method = 'LOAN'),
           CASE WHEN s.payment_method = 'LOAN'
                THEN s.total_minor_units ELSE 0 END)), 0)
    INTO v_loans
  FROM public.sales s
  WHERE s.customer_id = p_customer
    AND s.credit_customer_id = v_credit_customer
    AND s.status = 'COMPLETED'
    AND s.id <> p_sale_id;
  -- …minus the LOAN cancel credits those sales already gave back.
  SELECT COALESCE(SUM(pk.refund_minor_units), 0)::bigint
    INTO v_credits
  FROM public.sale_pickups pk
  JOIN public.sales s
    ON s.customer_id = pk.customer_id AND s.id = pk.sale_id
  WHERE pk.customer_id = p_customer
    AND s.credit_customer_id = v_credit_customer
    AND s.status = 'COMPLETED'
    AND s.id <> p_sale_id
    AND pk.kind = 'CANCEL' AND pk.refund_method = 'LOAN';
  v_remaining := v_loans - v_credits;
  SELECT COALESCE(SUM(r.cash_minor_units + r.bank_minor_units), 0)
    INTO v_repaid
  FROM public.credit_repayments r
  WHERE r.customer_id = p_customer
    AND r.pos_customer_id = v_credit_customer;
  RETURN GREATEST(v_repaid - v_remaining, 0);
END;
$$;

CREATE FUNCTION public.pos_void_sale(p_customer uuid, p_user text, p_sale_id text, p_reason text, p_refund jsonb DEFAULT NULL::jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));

  -- Owner decision 2026-12-13: what the customer already repaid beyond the
  -- debt that survives this void is refunded, with what they paid at the sale.
  PERFORM public.pos_refund_for_void(p_customer, p_user, p_sale_id, p_refund);

  PERFORM public.pos_void_sale_credit_base(
    p_customer, p_user, p_sale_id, p_reason);

  UPDATE public.sales
     SET voided_at = public.pos_void_time(p_refund, created_at)
   WHERE customer_id = p_customer AND id = p_sale_id;

  -- PK-02: the warehouse must not pick a voided sale.
  PERFORM public.pos_cancel_sale_picklists(p_customer, p_sale_id, p_user);
END;
$$;

CREATE FUNCTION public.pos_void_sale_credit_base(p_customer uuid, p_user text, p_sale_id text, p_reason text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  line record;
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));
  PERFORM public.pos_void_sale_inventory_base(
    p_customer, p_user, p_sale_id, p_reason);

  FOR line IN
    SELECT si.id FROM public.sale_items si
    JOIN public.sales s ON s.customer_id = si.customer_id AND s.id = si.sale_id
    WHERE si.customer_id = p_customer AND si.sale_id = p_sale_id
      AND (s.edit_count = 0 OR EXISTS (
        SELECT 1 FROM public.stock_movements m
        WHERE m.customer_id = si.customer_id AND m.sale_item_id = si.id
          AND m.kind = 'SALE_DEDUCTION'))
    ORDER BY si.id
  LOOP
    PERFORM public.pos_apply_stock_movement(
      p_customer, p_sale_id, line.id, 'VOID_RESTORATION', p_user, now());
  END LOOP;
  PERFORM public.pos_void_edit_stock(p_customer, p_user, p_sale_id);
END;
$$;

CREATE FUNCTION public.pos_void_sale_inventory_base(p_customer uuid, p_user text, p_sale_id text, p_reason text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  active_shift text;
  updated      int;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.pos_users
    WHERE customer_id = p_customer AND id = p_user
      AND role = 'OWNER' AND active = true AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Void requires owner authorization.';
  END IF;

  -- Same lock protocol as pos_close_shift / pos_create_sale (audit 2 #6).
  SELECT id INTO active_shift FROM public.shifts
  WHERE customer_id = p_customer AND status = 'OPEN' LIMIT 1 FOR SHARE;

  UPDATE public.sales
  SET status = 'VOIDED', void_reason = p_reason, voided_at = now(),
      voided_by = p_user, voided_shift_id = active_shift
  WHERE customer_id = p_customer AND id = p_sale_id AND status <> 'VOIDED';
  GET DIAGNOSTICS updated = ROW_COUNT;
  IF updated = 0 THEN
    RAISE EXCEPTION 'Sale not found or already voided.';
  END IF;

  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid(), p_customer, p_user, 'SALE_VOIDED',
    'Sale ' || p_sale_id, now());
END;
$$;

CREATE FUNCTION public.pos_void_send_again(p_customer uuid, p_id text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_sale text := COALESCE((SELECT sale_id FROM public.void_requests
    WHERE customer_id = p_customer AND id = p_id), p_id);
  v_purchase text := (SELECT id FROM public.direct_purchases
    WHERE customer_id = p_customer AND (id = p_id OR void_request_id = p_id));
BEGIN
  UPDATE public.sales SET received_at = now() WHERE customer_id = p_customer AND id = v_sale;
  UPDATE public.void_requests SET received_at = now()
  WHERE customer_id = p_customer AND sale_id = v_sale;
  UPDATE public.pos_products SET received_at = now()
  WHERE customer_id = p_customer AND id IN (
    SELECT product_id FROM public.direct_purchase_lines
    WHERE customer_id = p_customer AND purchase_id = v_purchase);
  UPDATE public.direct_purchase_lines SET received_at = now()
  WHERE customer_id = p_customer AND purchase_id = v_purchase;
  UPDATE public.direct_purchases SET received_at = now()
  WHERE customer_id = p_customer AND id = v_purchase;
END;
$$;

CREATE FUNCTION public.pos_web_save_purchase_order(p_customer uuid, p_actor text, p_id text, p_fields jsonb, p_lines jsonb, p_create boolean) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_order record;
  v_supplier text := NULLIF(p_fields->>'supplier_id', '');
  v_store text := NULLIF(p_fields->>'store_id', '');
  v_sup record;
  ln jsonb;
  v_no int := 0;
  v_seen text[] := ARRAY[]::text[];
  v_now timestamptz := now();
BEGIN
  IF p_customer IS NULL OR p_actor IS NULL OR NULLIF(p_id, '') IS NULL THEN
    RAISE EXCEPTION 'Customer, actor and order id are required.';
  END IF;
  PERFORM public.pos_require_feature(p_customer, p_actor, 'inventory');

  -- Line rules first, like the native _validateLines.
  IF p_lines IS NOT NULL THEN
    IF jsonb_typeof(p_lines) <> 'array' OR jsonb_array_length(p_lines) = 0 THEN
      RAISE EXCEPTION 'A purchase order needs at least one line.';
    END IF;
    FOR ln IN SELECT value FROM jsonb_array_elements(p_lines) LOOP
      IF jsonb_typeof(ln->'ordered_milliunits') <> 'number'
         OR (ln->>'ordered_milliunits')::numeric <= 0
         OR (ln->>'ordered_milliunits')::numeric
            <> trunc((ln->>'ordered_milliunits')::numeric) THEN
        RAISE EXCEPTION 'Ordered quantities must be positive.';
      END IF;
      IF jsonb_typeof(ln->'unit_cost_minor_units') <> 'number'
         OR (ln->>'unit_cost_minor_units')::numeric < 0
         OR (ln->>'unit_cost_minor_units')::numeric
            <> trunc((ln->>'unit_cost_minor_units')::numeric) THEN
        RAISE EXCEPTION 'Unit costs cannot be negative.';
      END IF;
      IF NULLIF(ln->>'product_id', '') IS NULL
         OR NOT EXISTS (SELECT 1 FROM public.pos_products
                        WHERE customer_id = p_customer
                          AND id = ln->>'product_id') THEN
        RAISE EXCEPTION 'Product not found.';
      END IF;
      IF (ln->>'product_id') = ANY(v_seen) THEN
        RAISE EXCEPTION 'Duplicate product on the order.';
      END IF;
      v_seen := v_seen || (ln->>'product_id');
    END LOOP;
  ELSIF p_create THEN
    RAISE EXCEPTION 'A purchase order needs at least one line.';
  END IF;

  IF NOT p_create THEN
    SELECT * INTO v_order FROM public.purchase_orders
    WHERE customer_id = p_customer AND id = p_id
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Purchase order not found.';
    END IF;
    IF v_order.status <> 'DRAFT' THEN
      RAISE EXCEPTION 'Only draft orders can be edited.';
    END IF;
  ELSIF v_supplier IS NULL OR v_store IS NULL THEN
    RAISE EXCEPTION 'Supplier and store are required.';
  END IF;

  IF v_supplier IS NOT NULL THEN
    SELECT id, archived_at INTO v_sup FROM public.suppliers
    WHERE customer_id = p_customer AND id = v_supplier;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Supplier not found.';
    END IF;
    IF v_sup.archived_at IS NOT NULL THEN
      RAISE EXCEPTION 'Archived suppliers cannot take new orders.';
    END IF;
  END IF;
  IF v_store IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.stores
    WHERE customer_id = p_customer AND id = v_store AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'The selected store no longer exists.';
  END IF;

  IF p_create THEN
    INSERT INTO public.purchase_orders (
      customer_id, id, supplier_id, store_id, status, notes, created_by,
      created_at, updated_at)
    VALUES (
      p_customer, p_id, v_supplier, v_store, 'DRAFT',
      NULLIF(btrim(COALESCE(p_fields->>'notes', '')), ''),
      p_actor, v_now, v_now);
  ELSE
    UPDATE public.purchase_orders SET
      supplier_id = COALESCE(v_supplier, supplier_id),
      store_id = COALESCE(v_store, store_id),
      notes = CASE WHEN p_fields ? 'notes'
                   THEN NULLIF(btrim(COALESCE(p_fields->>'notes', '')), '')
                   ELSE notes END,
      updated_at = v_now
    WHERE customer_id = p_customer AND id = p_id;
  END IF;

  IF p_lines IS NOT NULL THEN
    -- A product that stays keeps its line id: devices that already pulled
    -- the draft update that row instead of meeting a second line for the
    -- same product (one line per product, on the server and in SQLite).
    DELETE FROM public.purchase_order_lines
    WHERE customer_id = p_customer AND order_id = p_id
      AND NOT (product_id = ANY(v_seen));
    FOR ln IN SELECT value FROM jsonb_array_elements(p_lines) LOOP
      v_no := v_no + 1;
      INSERT INTO public.purchase_order_lines (
        customer_id, id, order_id, product_id, line_no, description,
        ordered_milliunits, received_milliunits, unit_cost_minor_units)
      VALUES (
        p_customer, pg_catalog.gen_random_uuid()::text, p_id,
        ln->>'product_id', v_no,
        NULLIF(btrim(COALESCE(ln->>'description', '')), ''),
        (ln->>'ordered_milliunits')::bigint, 0,
        (ln->>'unit_cost_minor_units')::bigint)
      ON CONFLICT (customer_id, order_id, product_id) DO UPDATE SET
        line_no = EXCLUDED.line_no,
        description = EXCLUDED.description,
        ordered_milliunits = EXCLUDED.ordered_milliunits,
        unit_cost_minor_units = EXCLUDED.unit_cost_minor_units,
        received_at = now();
    END LOOP;
  END IF;

  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details)
  VALUES (pg_catalog.gen_random_uuid()::text, p_customer, p_actor,
          CASE WHEN p_create THEN 'PO_CREATED' ELSE 'PO_UPDATED' END,
          'order ' || p_id);
END;
$$;

CREATE FUNCTION public.pos_web_save_supplier(p_customer uuid, p_actor text, p_id text, p_fields jsonb, p_create boolean) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_name text := NULLIF(btrim(COALESCE(p_fields->>'name', '')), '');
  v_current record;
  v_now timestamptz := now();
BEGIN
  IF p_customer IS NULL OR p_actor IS NULL OR NULLIF(p_id, '') IS NULL THEN
    RAISE EXCEPTION 'Customer, actor and supplier id are required.';
  END IF;
  PERFORM public.pos_require_feature(p_customer, p_actor, 'inventory');
  IF p_create THEN
    IF v_name IS NULL THEN
      RAISE EXCEPTION 'Supplier name is required.';
    END IF;
  ELSE
    SELECT * INTO v_current FROM public.suppliers
    WHERE customer_id = p_customer AND id = p_id
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Supplier not found.';
    END IF;
    IF v_current.archived_at IS NOT NULL THEN
      RAISE EXCEPTION 'Archived suppliers cannot be edited.';
    END IF;
    IF p_fields ? 'name' AND v_name IS NULL THEN
      RAISE EXCEPTION 'Supplier name is required.';
    END IF;
  END IF;
  IF v_name IS NOT NULL THEN
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
      'supplier:' || p_customer::text || ':' || lower(v_name), 0));
    IF EXISTS (
      SELECT 1 FROM public.suppliers
      WHERE customer_id = p_customer AND lower(btrim(name)) = lower(v_name)
        AND id <> p_id) THEN
      RAISE EXCEPTION 'A supplier with that name already exists.';
    END IF;
  END IF;

  IF p_create THEN
    INSERT INTO public.suppliers (
      customer_id, id, name, contact_person, phone, email, address, notes,
      archived_at, created_by, created_at, updated_at)
    VALUES (
      p_customer, p_id, v_name,
      NULLIF(btrim(COALESCE(p_fields->>'contact_person', '')), ''),
      NULLIF(btrim(COALESCE(p_fields->>'phone', '')), ''),
      NULLIF(btrim(COALESCE(p_fields->>'email', '')), ''),
      NULLIF(btrim(COALESCE(p_fields->>'address', '')), ''),
      NULLIF(btrim(COALESCE(p_fields->>'notes', '')), ''),
      NULL, p_actor, v_now, v_now);
    INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details)
    VALUES (pg_catalog.gen_random_uuid()::text, p_customer, p_actor,
            'SUPPLIER_CREATED', 'supplier ' || p_id || ' ' || v_name);
  ELSE
    -- Same as the native update: the optional contact fields are restated
    -- (blank clears them); the name only changes when sent.
    UPDATE public.suppliers SET
      name = COALESCE(v_name, name),
      contact_person = NULLIF(btrim(COALESCE(p_fields->>'contact_person', '')), ''),
      phone = NULLIF(btrim(COALESCE(p_fields->>'phone', '')), ''),
      email = NULLIF(btrim(COALESCE(p_fields->>'email', '')), ''),
      address = NULLIF(btrim(COALESCE(p_fields->>'address', '')), ''),
      notes = NULLIF(btrim(COALESCE(p_fields->>'notes', '')), ''),
      updated_at = v_now
    WHERE customer_id = p_customer AND id = p_id;
    INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details)
    VALUES (pg_catalog.gen_random_uuid()::text, p_customer, p_actor,
            'SUPPLIER_UPDATED', 'supplier ' || p_id);
  END IF;
END;
$$;

CREATE FUNCTION public.pos_web_set_supplier_archived(p_customer uuid, p_actor text, p_id text, p_archived boolean) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_actor, 'inventory');
  UPDATE public.suppliers
  SET archived_at = CASE WHEN p_archived THEN now() ELSE NULL END,
      updated_at = now()
  WHERE customer_id = p_customer AND id = p_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Supplier not found.';
  END IF;
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details)
  VALUES (pg_catalog.gen_random_uuid()::text, p_customer, p_actor,
          CASE WHEN p_archived THEN 'SUPPLIER_ARCHIVED'
               ELSE 'SUPPLIER_UNARCHIVED' END,
          'supplier ' || p_id);
END;
$$;

CREATE FUNCTION public.pos_web_transition_purchase_order(p_customer uuid, p_actor text, p_id text, p_action text, p_reason text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_order record;
  v_reason text := NULLIF(btrim(COALESCE(p_reason, '')), '');
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_actor, 'inventory');
  SELECT * INTO v_order FROM public.purchase_orders
  WHERE customer_id = p_customer AND id = p_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Purchase order not found.';
  END IF;
  IF p_action = 'SUBMIT' THEN
    IF v_order.status <> 'DRAFT' THEN
      RAISE EXCEPTION 'Only draft orders can be submitted.';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.purchase_order_lines
                   WHERE customer_id = p_customer AND order_id = p_id) THEN
      RAISE EXCEPTION 'Cannot submit an order with no lines.';
    END IF;
    UPDATE public.purchase_orders
    SET status = 'ORDERED', submitted_at = now(), updated_at = now()
    WHERE customer_id = p_customer AND id = p_id;
    INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details)
    VALUES (pg_catalog.gen_random_uuid()::text, p_customer, p_actor,
            'PO_SUBMITTED', 'order ' || p_id);
  ELSIF p_action = 'CANCEL' THEN
    IF v_order.status IN ('CANCELLED', 'FULLY_RECEIVED') THEN
      RAISE EXCEPTION 'This order cannot be cancelled.';
    END IF;
    UPDATE public.purchase_orders
    SET status = 'CANCELLED', cancelled_at = now(), updated_at = now()
    WHERE customer_id = p_customer AND id = p_id;
    INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details)
    VALUES (pg_catalog.gen_random_uuid()::text, p_customer, p_actor,
            'PO_CANCELLED',
            'order ' || p_id
              || CASE WHEN v_reason IS NULL THEN '' ELSE ' reason: ' || v_reason END);
  ELSE
    RAISE EXCEPTION 'Unknown purchase order action.';
  END IF;
END;
$$;

CREATE FUNCTION public.rate_limit_hit(p_key text, p_limit integer, p_window_seconds integer, p_charge boolean DEFAULT true) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_window_start timestamptz;
  v_count        integer;
  v_allowed      boolean;
  v_retry        integer;
begin
  -- Opportunistic cleanup: ~2% of calls sweep buckets whose window ended
  -- more than a day ago. Keeps the table bounded without a scheduler.
  if random() < 0.02 then
    delete from public.rate_limit_buckets
      where window_started_at < now() - interval '1 day';
  end if;

  -- One atomic upsert decides AND records the hit. Two concurrent callers
  -- cannot both observe count <= limit: the row lock inside ON CONFLICT
  -- serializes them, and the second sees the first's committed hit_count.
  insert into public.rate_limit_buckets as b
    (bucket_key, window_started_at, hit_count, updated_at)
  values (p_key, now(), case when p_charge then 1 else 0 end, now())
  on conflict (bucket_key) do update set
    window_started_at = case
      when b.window_started_at + make_interval(secs => p_window_seconds) <= now()
      then now() else b.window_started_at end,
    hit_count = case
      when b.window_started_at + make_interval(secs => p_window_seconds) <= now()
      then case when p_charge then 1 else 0 end
      else b.hit_count + case when p_charge then 1 else 0 end end,
    updated_at = now()
  returning window_started_at, hit_count into v_window_start, v_count;

  v_allowed := v_count <= p_limit;
  v_retry := greatest(0, ceil(extract(epoch from
    (v_window_start + make_interval(secs => p_window_seconds) - now()))))::integer;
  return jsonb_build_object(
    'allowed', v_allowed,
    'count', v_count,
    'retry_after_seconds', v_retry);
end;
$$;

CREATE FUNCTION public.rate_limit_reset(p_key text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  delete from public.rate_limit_buckets where bucket_key = p_key;
end;
$$;

CREATE FUNCTION public.register_device(p_activation_code text, p_device_fingerprint text, p_device_name text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_license public.licenses%rowtype;
  v_reg     public.device_registrations%rowtype;
  v_used    int;
begin
  -- Serialize ALL activations for this code behind the license row lock, so
  -- a concurrent revocation cannot interleave with a registration and two
  -- requests for the same fingerprint cannot both insert.
  select * into v_license from public.licenses
    where activation_code = p_activation_code
    for update;
  if not found then
    return jsonb_build_object('status', 'not_found');
  end if;
  if v_license.revoked_at is not null then
    return jsonb_build_object('status', 'revoked');
  end if;
  if v_license.expires_at is not null and v_license.expires_at < now() then
    return jsonb_build_object('status', 'expired');
  end if;

  -- Existing ACTIVE (code, fingerprint) row? Reuse it; never inserts a
  -- duplicate. This is checked BEFORE any revoked row: a fingerprint can
  -- accumulate several historical revoked registrations, and reactivating
  -- one of those while an active row already exists would violate
  -- device_reg_active_unique.
  select * into v_reg from public.device_registrations
    where activation_code = p_activation_code
      and device_fingerprint = p_device_fingerprint
      and revoked_at is null;
  if found then
    update public.device_registrations
      set last_heartbeat = now(), device_name = p_device_name
      where id = v_reg.id;
    select count(*) into v_used from public.device_registrations
      where activation_code = p_activation_code and revoked_at is null;
    return jsonb_build_object('status', 'refreshed', 'seats_used', v_used,
      'seat_limit', v_license.seat_limit, 'customer_id', v_license.customer_id,
      'expires_at', v_license.expires_at);
  end if;

  -- No active row, but this fingerprint was deactivated by the owner
  --: revocation is sticky. Presenting the activation code again
  -- does NOT bring it back; only the owner's reactivate_device action
  -- (pos_reactivate_device) can.
  perform 1 from public.device_registrations
    where activation_code = p_activation_code
      and device_fingerprint = p_device_fingerprint
      and revoked_at is not null;
  if found then
    return jsonb_build_object('status', 'device_revoked');
  end if;

  -- Brand-new device. Unlimited policy: no seat count is consulted. The
  -- license-row lock above still serializes this insert against concurrent
  -- activations for the same code, and device_reg_active_unique backstops
  -- the (activation_code, device_fingerprint) pair.
  insert into public.device_registrations
    (activation_code, device_fingerprint, device_name, last_heartbeat)
    values (p_activation_code, p_device_fingerprint, p_device_name, now());
  select count(*) into v_used from public.device_registrations
    where activation_code = p_activation_code and revoked_at is null;
  return jsonb_build_object('status', 'activated', 'seats_used', v_used,
    'seat_limit', v_license.seat_limit, 'customer_id', v_license.customer_id,
    'expires_at', v_license.expires_at);
end;
$$;

-- Supabase makes this function and its trigger itself when "automatic RLS" was
-- chosen for the new project. Then its own stay.
DO $make$
BEGIN
  IF to_regprocedure('public.rls_auto_enable()') IS NULL THEN
CREATE FUNCTION public.rls_auto_enable() RETURNS event_trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog'
    AS $$
DECLARE
  cmd record;
  tbl name;
BEGIN
  FOR cmd IN
    SELECT *
    FROM pg_event_trigger_ddl_commands()
    WHERE command_tag IN ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO')
      AND object_type IN ('table','partitioned table')
  LOOP
     IF cmd.schema_name IS NOT NULL AND cmd.schema_name IN ('public') AND cmd.schema_name NOT IN ('pg_catalog','information_schema') AND cmd.schema_name NOT LIKE 'pg_toast%' AND cmd.schema_name NOT LIKE 'pg_temp%' THEN
      BEGIN
        SELECT c.relname INTO tbl FROM pg_catalog.pg_class c WHERE c.oid = cmd.objid;
        EXECUTE format('alter table if exists %I.%I enable row level security', cmd.schema_name, tbl);
        RAISE LOG 'rls_auto_enable: enabled RLS on %', cmd.object_identity;
      EXCEPTION
        WHEN OTHERS THEN
          RAISE LOG 'rls_auto_enable: failed to enable RLS on %', cmd.object_identity;
      END;
     ELSE
        RAISE LOG 'rls_auto_enable: skip % (either system schema or not in enforced list: %.)', cmd.object_identity, cmd.schema_name;
     END IF;
  END LOOP;
END;
$$;
  END IF;
END $make$;

CREATE FUNCTION public.tg_pos_users_bump_token_on_disable() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
BEGIN
  IF ((OLD.active IS TRUE AND NEW.active IS NOT TRUE)
      OR (OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL))
     AND COALESCE(NEW.token_version, 0) <= COALESCE(OLD.token_version, 0) THEN
    NEW.token_version := COALESCE(OLD.token_version, 0) + 1;
  END IF;
  RETURN NEW;
END;
$$;

CREATE FUNCTION public.tg_settle_pending_void_requests() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF NEW.status = 'VOIDED'
     AND OLD.status IS DISTINCT FROM 'VOIDED'
     AND NEW.voided_by IS NOT NULL THEN
    UPDATE public.void_requests
       SET status = 'APPROVED',
           decided_by = NEW.voided_by,
           decided_at = COALESCE(NEW.voided_at, now())
     WHERE customer_id = NEW.customer_id
       AND sale_id = NEW.id
       AND status = 'PENDING';
  END IF;
  RETURN NEW;
END;
$$;

CREATE FUNCTION public.tg_void_request_require_voidable() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
  sale_status text;
BEGIN
  -- Lock the sale row for the duration of this transaction. Concurrent
  -- voids block on the same row, which is exactly the serialization we need.
  SELECT status INTO sale_status
    FROM public.sales
   WHERE customer_id = NEW.customer_id
     AND id = NEW.sale_id
   FOR UPDATE;

  -- A missing sale is left to the existing foreign-key / app-level checks;
  -- this trigger only polices the voidable-state invariant.
  IF sale_status IS NULL THEN
    RETURN NEW;
  END IF;
  IF sale_status <> 'COMPLETED' AND NEW.status = 'PENDING' THEN
    RAISE EXCEPTION 'Sale % is not voidable (status %).', NEW.sale_id, sale_status;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TABLE public.actor_grants (
    grant_hash text NOT NULL,
    customer_id uuid NOT NULL,
    user_id text NOT NULL,
    device_fingerprint text NOT NULL,
    token_version integer DEFAULT 0 NOT NULL,
    issued_at timestamp with time zone DEFAULT now() NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    revoked_at timestamp with time zone,
    last_used_at timestamp with time zone,
    CONSTRAINT actor_grants_expiry_check CHECK ((expires_at > issued_at))
);

CREATE TABLE public.api_requests (
    customer_id uuid NOT NULL,
    user_id text NOT NULL,
    request_key text NOT NULL,
    answer jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

CREATE TABLE public.audit_logs (
    id uuid NOT NULL,
    user_id uuid,
    action text NOT NULL,
    details text,
    created_at timestamp with time zone NOT NULL,
    origin_device_id uuid,
    received_at timestamp with time zone DEFAULT now() NOT NULL
);

CREATE TABLE public.bulk_customer_prices (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    pos_customer_id text NOT NULL,
    product_id text NOT NULL,
    price_minor_units bigint NOT NULL,
    updated_by text NOT NULL,
    created_at timestamp with time zone NOT NULL,
    updated_at timestamp with time zone NOT NULL,
    deleted_at timestamp with time zone,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT bulk_customer_prices_price_minor_units_check CHECK ((price_minor_units >= 0))
);

CREATE TABLE public.bulk_customers (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    pos_customer_id text NOT NULL,
    added_by text NOT NULL,
    created_at timestamp with time zone NOT NULL,
    updated_at timestamp with time zone NOT NULL,
    deleted_at timestamp with time zone,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    city_id text
);

CREATE TABLE public.bulk_order_lines (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    order_id text NOT NULL,
    line_no integer NOT NULL,
    product_id text NOT NULL,
    product_name_snapshot text NOT NULL,
    unit_label text,
    unit_factor_milliunits bigint NOT NULL,
    quantity_milliunits bigint NOT NULL,
    list_price_minor_units bigint NOT NULL,
    unit_price_minor_units bigint NOT NULL,
    workers_price_minor_units bigint DEFAULT 0 NOT NULL,
    unit_cost_mm bigint,
    cancelled_milliunits bigint DEFAULT 0 NOT NULL,
    created_at timestamp with time zone NOT NULL,
    updated_at timestamp with time zone NOT NULL,
    deleted_at timestamp with time zone,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT bulk_order_lines_cancelled_milliunits_check CHECK ((cancelled_milliunits >= 0)),
    CONSTRAINT bulk_order_lines_list_price_minor_units_check CHECK ((list_price_minor_units >= 0)),
    CONSTRAINT bulk_order_lines_quantity_milliunits_check CHECK ((quantity_milliunits > 0)),
    CONSTRAINT bulk_order_lines_unit_price_minor_units_check CHECK ((unit_price_minor_units >= 0)),
    CONSTRAINT bulk_order_lines_workers_price_minor_units_check CHECK ((workers_price_minor_units >= 0))
);

CREATE TABLE public.bulk_order_payments (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    order_id text NOT NULL,
    kind text NOT NULL,
    method text NOT NULL,
    amount_minor_units bigint NOT NULL,
    items_part_minor_units bigint NOT NULL,
    workers_part_minor_units bigint NOT NULL,
    created_by text NOT NULL,
    created_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    group_id text,
    bank_name text,
    shift_id text,
    CONSTRAINT bulk_order_payments_amount_minor_units_check CHECK ((amount_minor_units > 0)),
    CONSTRAINT bulk_order_payments_items_part_minor_units_check CHECK ((items_part_minor_units >= 0)),
    CONSTRAINT bulk_order_payments_kind_check CHECK ((kind = ANY (ARRAY['PAYMENT'::text, 'REFUND'::text, 'UNDO'::text]))),
    CONSTRAINT bulk_order_payments_method_check CHECK ((method = ANY (ARRAY['CASH'::text, 'BANK'::text]))),
    CONSTRAINT bulk_order_payments_parts_check CHECK ((((items_part_minor_units + workers_part_minor_units) = amount_minor_units) OR ((kind = 'REFUND'::text) AND ((items_part_minor_units + workers_part_minor_units) < amount_minor_units)))),
    CONSTRAINT bulk_order_payments_workers_part_minor_units_check CHECK ((workers_part_minor_units >= 0))
);

CREATE TABLE public.bulk_order_takes (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    order_id text NOT NULL,
    line_id text NOT NULL,
    kind text NOT NULL,
    quantity_milliunits bigint NOT NULL,
    stock_operation_id text,
    created_by text NOT NULL,
    created_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT bulk_order_takes_kind_check CHECK ((kind = ANY (ARRAY['TAKE'::text, 'RETURN'::text, 'LATER'::text]))),
    CONSTRAINT bulk_order_takes_quantity_milliunits_check CHECK ((quantity_milliunits > 0))
);

CREATE TABLE public.bulk_orders (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    pos_customer_id text NOT NULL,
    order_no bigint,
    store_id text NOT NULL,
    status text DEFAULT 'OPEN'::text NOT NULL,
    note text,
    created_by text NOT NULL,
    created_at timestamp with time zone NOT NULL,
    updated_at timestamp with time zone NOT NULL,
    checked_at timestamp with time zone,
    checked_by text,
    released_at timestamp with time zone,
    released_by text,
    cancelled_at timestamp with time zone,
    cancelled_by text,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    paid_step_at timestamp with time zone,
    paid_step_by text,
    front_balance_minor_units bigint DEFAULT 0 NOT NULL,
    discount_on boolean DEFAULT false NOT NULL,
    archived_at timestamp with time zone,
    archived_by text,
    rest_moved_at timestamp with time zone,
    rest_moved_by text,
    change_ids text[] DEFAULT '{}'::text[] NOT NULL,
    CONSTRAINT bulk_orders_front_balance_minor_units_check CHECK ((front_balance_minor_units >= 0)),
    CONSTRAINT bulk_orders_status_check CHECK ((status = ANY (ARRAY['OPEN'::text, 'CANCELLED'::text])))
);

CREATE TABLE public.cash_movements (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    shift_id text NOT NULL,
    type text NOT NULL,
    amount_minor_units bigint NOT NULL,
    reason text,
    created_at timestamp with time zone NOT NULL,
    user_id text,
    origin_device_id text,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    photo text,
    void_status text,
    void_reason text,
    void_requested_by text,
    void_requested_at timestamp with time zone,
    voided_by text,
    voided_at timestamp with time zone,
    purpose text,
    CONSTRAINT cash_movements_purpose_check CHECK (((purpose IS NULL) OR (purpose = 'WORKERS_PAY'::text))),
    CONSTRAINT cash_movements_void_status_check CHECK ((void_status = ANY (ARRAY['PENDING'::text, 'APPROVED'::text, 'REJECTED'::text])))
);

CREATE TABLE public.credit_repayments (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    pos_customer_id text NOT NULL,
    cash_minor_units bigint DEFAULT 0 NOT NULL,
    bank_minor_units bigint DEFAULT 0 NOT NULL,
    note text,
    shift_id text,
    created_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT credit_repayments_amount_check CHECK ((((cash_minor_units >= 0) AND (bank_minor_units >= 0) AND ((cash_minor_units + bank_minor_units) > 0)) OR ((id ~~ 'refund:%'::text) AND (cash_minor_units <= 0) AND (bank_minor_units <= 0) AND ((cash_minor_units + bank_minor_units) < 0))))
);

CREATE TABLE public.customers (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    contact text,
    notes text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

CREATE TABLE public.device_registrations (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    activation_code text NOT NULL,
    device_fingerprint text NOT NULL,
    device_name text,
    first_seen timestamp with time zone DEFAULT now() NOT NULL,
    last_heartbeat timestamp with time zone,
    revoked_at timestamp with time zone
);

CREATE TABLE public.devices (
    id uuid NOT NULL,
    name text NOT NULL,
    platform text NOT NULL,
    license_key text,
    last_sync_at timestamp with time zone,
    received_at timestamp with time zone DEFAULT now() NOT NULL
);

CREATE TABLE public.direct_purchase_lines (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    purchase_id text NOT NULL,
    line_no integer NOT NULL,
    product_id text NOT NULL,
    product_name text NOT NULL,
    unit text NOT NULL,
    quantity_milliunits bigint NOT NULL,
    unit_cost_minor_units bigint NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    unit_factor_milliunits bigint,
    workers_price_minor_units bigint,
    CONSTRAINT direct_purchase_lines_cost_check CHECK ((unit_cost_minor_units >= 0)),
    CONSTRAINT direct_purchase_lines_line_no_check CHECK ((line_no > 0)),
    CONSTRAINT direct_purchase_lines_name_check CHECK ((length(btrim(product_name)) > 0)),
    CONSTRAINT direct_purchase_lines_qty_check CHECK ((quantity_milliunits > 0)),
    CONSTRAINT direct_purchase_lines_unit_check CHECK ((length(btrim(unit)) > 0))
);

CREATE TABLE public.direct_purchases (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    store_id text NOT NULL,
    payment_method text NOT NULL,
    notes text,
    status text DEFAULT 'POSTED'::text NOT NULL,
    purchased_by text NOT NULL,
    purchased_at timestamp with time zone NOT NULL,
    created_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    edited_at timestamp with time zone,
    edit_count integer DEFAULT 0 NOT NULL,
    void_status text,
    void_request_id text,
    void_reason text,
    void_requested_by text,
    void_requested_at timestamp with time zone,
    void_decided_by text,
    void_decided_at timestamp with time zone,
    CONSTRAINT direct_purchases_method_check CHECK ((payment_method = ANY (ARRAY['CASH'::text, 'BANK'::text, 'LOAN'::text]))),
    CONSTRAINT direct_purchases_status_check CHECK ((status = ANY (ARRAY['POSTED'::text, 'VOIDED'::text]))),
    CONSTRAINT direct_purchases_void_status_check CHECK ((void_status = ANY (ARRAY['PENDING'::text, 'APPROVED'::text, 'REJECTED'::text])))
);

CREATE TABLE public.faktur_cities (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    name text NOT NULL,
    created_by text NOT NULL,
    created_at timestamp with time zone NOT NULL,
    updated_at timestamp with time zone NOT NULL,
    deleted_at timestamp with time zone,
    received_at timestamp with time zone DEFAULT now() NOT NULL
);

CREATE TABLE public.inventory_stock_adjustments (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    conflict_id text NOT NULL,
    movement_id text NOT NULL,
    sale_id text NOT NULL,
    sale_item_id text NOT NULL,
    store_id text NOT NULL,
    product_id text NOT NULL,
    previous_on_hand_milliunits bigint NOT NULL,
    counted_on_hand_milliunits bigint NOT NULL,
    adjustment_seq bigint NOT NULL,
    resolution_note text NOT NULL,
    created_by text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT inventory_stock_adjustments_counted_nonneg CHECK ((counted_on_hand_milliunits >= 0)),
    CONSTRAINT inventory_stock_adjustments_note_present CHECK ((NULLIF(btrim(resolution_note), ''::text) IS NOT NULL)),
    CONSTRAINT inventory_stock_adjustments_previous_nonneg CHECK ((previous_on_hand_milliunits >= 0)),
    CONSTRAINT inventory_stock_adjustments_sequence_positive CHECK ((adjustment_seq > 0))
);

CREATE TABLE public.inventory_sync_conflicts (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    movement_id text NOT NULL,
    sale_id text NOT NULL,
    sale_item_id text NOT NULL,
    kind text NOT NULL,
    store_id text NOT NULL,
    product_id text NOT NULL,
    requested_milliunits bigint NOT NULL,
    available_milliunits bigint,
    reason_code text NOT NULL,
    details text NOT NULL,
    status text DEFAULT 'OPEN'::text NOT NULL,
    resolution_note text,
    resolved_by text,
    resolved_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    counted_on_hand_milliunits bigint,
    CONSTRAINT inventory_sync_conflicts_available_nonneg CHECK (((available_milliunits IS NULL) OR (available_milliunits >= 0))),
    CONSTRAINT inventory_sync_conflicts_counted_nonneg CHECK (((counted_on_hand_milliunits IS NULL) OR (counted_on_hand_milliunits >= 0))),
    CONSTRAINT inventory_sync_conflicts_quantity_positive CHECK ((requested_milliunits > 0)),
    CONSTRAINT inventory_sync_conflicts_resolution_present CHECK ((((status = 'OPEN'::text) AND (resolved_at IS NULL) AND (resolved_by IS NULL)) OR ((status = 'RESOLVED'::text) AND (resolved_at IS NOT NULL) AND (resolved_by IS NOT NULL) AND (NULLIF(btrim(resolution_note), ''::text) IS NOT NULL)))),
    CONSTRAINT inventory_sync_conflicts_status_check CHECK ((status = ANY (ARRAY['OPEN'::text, 'RESOLVED'::text])))
);

CREATE TABLE public.license_audit (
    id bigint NOT NULL,
    activation_code text NOT NULL,
    device_fingerprint text,
    event text NOT NULL,
    detail jsonb,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE public.license_audit ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.license_audit_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);

CREATE TABLE public.licenses (
    activation_code text NOT NULL,
    customer_id uuid NOT NULL,
    seat_limit integer DEFAULT 3 NOT NULL,
    expires_at timestamp with time zone,
    revoked_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT licenses_seat_limit_check CHECK ((seat_limit >= 1))
);

CREATE VIEW public.license_seat_usage WITH (security_invoker='true') AS
 SELECT l.activation_code,
    l.customer_id,
    c.name AS customer_name,
    l.seat_limit,
    count(d.id) FILTER (WHERE (d.revoked_at IS NULL)) AS seats_used,
    l.expires_at,
    l.revoked_at,
    l.created_at
   FROM ((public.licenses l
     JOIN public.customers c ON ((c.id = l.customer_id)))
     LEFT JOIN public.device_registrations d ON ((d.activation_code = l.activation_code)))
  GROUP BY l.activation_code, l.customer_id, c.name, l.seat_limit, l.expires_at, l.revoked_at, l.created_at;

CREATE TABLE public.picklist_customers (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    name text NOT NULL,
    phone text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL
);

CREATE TABLE public.picklist_items (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    picklist_id text NOT NULL,
    product_name text NOT NULL,
    requested_qty integer NOT NULL,
    taken_qty integer DEFAULT 0 NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    unit text,
    unit_price_minor_units bigint DEFAULT 0 NOT NULL,
    line_total_minor_units bigint DEFAULT 0 NOT NULL,
    deleted_at timestamp with time zone,
    sale_item_id text,
    pickup_milliunits bigint,
    pickup_store_id text
);

CREATE TABLE public.picklists (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    customer_name text NOT NULL,
    status text DEFAULT 'PENDING'::text NOT NULL,
    created_by text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    sale_id text
);

CREATE TABLE public.pos_audit_logs (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    user_id text,
    action text NOT NULL,
    details text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

CREATE TABLE public.pos_customers (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    name text NOT NULL,
    phone text,
    notes text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone,
    deleted_at timestamp with time zone,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    customer_no bigint
);

CREATE TABLE public.pos_users (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    username text NOT NULL,
    role text NOT NULL,
    pw_salt text NOT NULL,
    pw_hash text NOT NULL,
    active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    token_version integer DEFAULT 0 NOT NULL,
    permissions jsonb DEFAULT '[]'::jsonb NOT NULL,
    is_demo boolean DEFAULT false NOT NULL,
    deleted_at timestamp with time zone,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone,
    CONSTRAINT pos_users_role_check CHECK ((role = ANY (ARRAY['OWNER'::text, 'CASHIER'::text])))
);

CREATE VIEW public.pos_bulk_orders_full WITH (security_invoker='true') AS
 SELECT o.customer_id,
    o.id,
    o.order_no,
    o.pos_customer_id,
    o.status,
    o.created_at,
    o.checked_at,
    cu.name AS customer_name,
    cu.phone AS customer_phone,
    jsonb_build_object('items_total', m.items, 'workers_total', m.workers, 'front_total', m.front, 'own_total', (m.items + m.workers), 'grand_total', ((m.items + m.workers) + (m.front)::numeric), 'paid', m.paid, 'items_paid', LEAST(m.paid, m.items), 'workers_paid', LEAST(GREATEST((m.paid - m.items), (0)::numeric), m.workers), 'front_paid', GREATEST(((m.paid - m.items) - m.workers), (0)::numeric), 'balance',
        CASE
            WHEN (o.rest_moved_at IS NOT NULL) THEN (0)::numeric
            ELSE GREATEST((((m.items + m.workers) + (m.front)::numeric) - m.paid), (0)::numeric)
        END, 'overpaid', GREATEST((((m.paid - m.items) - m.workers) - (m.front)::numeric), (0)::numeric), 'items_balance', GREATEST((m.items - m.paid), (0)::numeric), 'workers_balance', (m.workers - LEAST(GREATEST((m.paid - m.items), (0)::numeric), m.workers))) AS totals,
    jsonb_build_object('id', o.id, 'order_no', o.order_no, 'customer_id', o.pos_customer_id, 'store_id', o.store_id, 'status', o.status, 'note', o.note, 'created_by', o.created_by, 'created_at', o.created_at, 'updated_at', o.updated_at, 'checked_at', o.checked_at, 'checked_by', o.checked_by, 'released_at', o.released_at, 'released_by', o.released_by, 'paid_step_at', o.paid_step_at, 'paid_step_by', o.paid_step_by, 'cancelled_at', o.cancelled_at, 'cancelled_by', o.cancelled_by, 'front_balance_minor_units', o.front_balance_minor_units, 'discount_on', o.discount_on, 'archived_at', o.archived_at, 'archived_by', o.archived_by, 'rest_moved_at', o.rest_moved_at, 'rest_moved_by', o.rest_moved_by, 'customer_name', cu.name, 'customer_phone', cu.phone, 'lines', COALESCE(( SELECT jsonb_agg(jsonb_build_object('id', l.id, 'order_id', l.order_id, 'line_no', l.line_no, 'product_id', l.product_id, 'product_name_snapshot', l.product_name_snapshot, 'unit_label', l.unit_label, 'unit_factor_milliunits', l.unit_factor_milliunits, 'quantity_milliunits', l.quantity_milliunits, 'list_price_minor_units', l.list_price_minor_units, 'unit_price_minor_units', l.unit_price_minor_units, 'workers_price_minor_units', l.workers_price_minor_units, 'unit_cost_mm', l.unit_cost_mm, 'cancelled_milliunits', l.cancelled_milliunits, 'created_at', l.created_at, 'updated_at', l.updated_at, 'deleted_at', l.deleted_at) ORDER BY l.line_no, l.id) AS jsonb_agg
           FROM public.bulk_order_lines l
          WHERE ((l.customer_id = o.customer_id) AND (l.order_id = o.id))), '[]'::jsonb), 'takes', COALESCE(( SELECT jsonb_agg(jsonb_build_object('id', t.id, 'order_id', t.order_id, 'line_id', t.line_id, 'kind', t.kind, 'quantity_milliunits', t.quantity_milliunits, 'stock_operation_id', t.stock_operation_id, 'created_by_name', ( SELECT u.username
                   FROM public.pos_users u
                  WHERE ((u.customer_id = t.customer_id) AND (u.id = t.created_by))), 'created_by', t.created_by, 'created_at', t.created_at) ORDER BY t.created_at, t.id) AS jsonb_agg
           FROM public.bulk_order_takes t
          WHERE ((t.customer_id = o.customer_id) AND (t.order_id = o.id))), '[]'::jsonb), 'payments', COALESCE(( SELECT jsonb_agg(jsonb_build_object('id', p.id, 'order_id', p.order_id, 'kind', p.kind, 'method', p.method, 'bank_name', p.bank_name, 'amount_minor_units', p.amount_minor_units, 'items_part_minor_units', p.items_part_minor_units, 'workers_part_minor_units', p.workers_part_minor_units, 'group_id', p.group_id, 'created_by', p.created_by, 'created_at', p.created_at) ORDER BY p.created_at, p.id) AS jsonb_agg
           FROM public.bulk_order_payments p
          WHERE ((p.customer_id = o.customer_id) AND (p.order_id = o.id))), '[]'::jsonb)) AS body
   FROM ((public.bulk_orders o
     LEFT JOIN public.pos_customers cu ON (((cu.customer_id = o.customer_id) AND (cu.id = o.pos_customer_id))))
     CROSS JOIN LATERAL ( SELECT COALESCE(sum(((((l.quantity_milliunits - l.cancelled_milliunits) * l.unit_price_minor_units) + 500) / 1000)), (0)::numeric) AS items,
            COALESCE(sum(((((l.quantity_milliunits - l.cancelled_milliunits) * l.workers_price_minor_units) + 500) / 1000)), (0)::numeric) AS workers,
            COALESCE(( SELECT sum(
                        CASE
                            WHEN (bp.kind = 'PAYMENT'::text) THEN bp.amount_minor_units
                            ELSE (- (bp.items_part_minor_units + bp.workers_part_minor_units))
                        END) AS sum
                   FROM public.bulk_order_payments bp
                  WHERE ((bp.customer_id = o.customer_id) AND (bp.order_id = o.id))), (0)::numeric) AS paid,
                CASE
                    WHEN (o.status = 'CANCELLED'::text) THEN (0)::bigint
                    ELSE o.front_balance_minor_units
                END AS front
           FROM public.bulk_order_lines l
          WHERE ((l.customer_id = o.customer_id) AND (l.order_id = o.id) AND (l.deleted_at IS NULL))) m);

CREATE TABLE public.pos_cost_tracking (
    id boolean DEFAULT true NOT NULL,
    started_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT pos_cost_tracking_single CHECK (id)
);

CREATE TABLE public.pos_counters (
    customer_id uuid NOT NULL,
    name text NOT NULL,
    value bigint NOT NULL
);

CREATE TABLE public.sale_payments (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    sale_id text NOT NULL,
    method text NOT NULL,
    amount_minor_units bigint NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    bank_name text,
    CONSTRAINT sale_payments_amount_check CHECK ((amount_minor_units > 0)),
    CONSTRAINT sale_payments_method_check CHECK ((method = ANY (ARRAY['CASH'::text, 'BANK'::text, 'LOAN'::text])))
);

CREATE TABLE public.sale_pickups (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    sale_id text NOT NULL,
    sale_item_id text NOT NULL,
    kind text NOT NULL,
    quantity_milliunits bigint NOT NULL,
    refund_minor_units bigint DEFAULT 0 NOT NULL,
    refund_method text,
    shift_id text,
    created_by text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    note text,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    bank_name text,
    CONSTRAINT sale_pickups_kind_check CHECK ((kind = ANY (ARRAY['PICKUP'::text, 'CANCEL'::text]))),
    -- The bank part of a line refunded both ways is a row without goods.
    CONSTRAINT sale_pickups_quantity_milliunits_check CHECK (((quantity_milliunits > 0) OR ((quantity_milliunits = 0) AND (kind = 'CANCEL'::text) AND (refund_minor_units > 0)))),
    CONSTRAINT sale_pickups_refund_method_check CHECK ((refund_method = ANY (ARRAY['CASH'::text, 'BANK'::text, 'LOAN'::text]))),
    CONSTRAINT sale_pickups_refund_minor_units_check CHECK ((refund_minor_units >= 0))
);

CREATE TABLE public.sales (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    receipt_number text NOT NULL,
    cashier_id text NOT NULL,
    device_id text NOT NULL,
    shift_id text NOT NULL,
    customer_name text,
    payment_method text DEFAULT 'CASH'::text NOT NULL,
    subtotal_minor_units bigint NOT NULL,
    discount_minor_units bigint NOT NULL,
    total_minor_units bigint NOT NULL,
    amount_paid_minor_units bigint NOT NULL,
    change_minor_units bigint NOT NULL,
    status text NOT NULL,
    void_reason text,
    voided_at timestamp with time zone,
    voided_by text,
    voided_shift_id text,
    created_at timestamp with time zone NOT NULL,
    synced_at timestamp with time zone,
    origin_device_id text,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    credit_customer_id text,
    collect_later boolean DEFAULT false NOT NULL,
    edited_at timestamp with time zone,
    edit_count integer DEFAULT 0 NOT NULL,
    refund_cash_minor_units bigint DEFAULT 0 NOT NULL,
    refund_bank_minor_units bigint DEFAULT 0 NOT NULL,
    refund_bank_name text,
    CONSTRAINT sales_refund_check CHECK (((refund_cash_minor_units >= 0) AND (refund_bank_minor_units >= 0)))
);

CREATE TABLE public.pos_products (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    name text NOT NULL,
    code text,
    category text,
    unit text,
    selling_price_minor_units bigint DEFAULT 0 NOT NULL,
    is_active integer DEFAULT 1 NOT NULL,
    created_at timestamp with time zone NOT NULL,
    updated_at timestamp with time zone,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    bought_price_minor_units bigint DEFAULT 0 NOT NULL,
    weight_text text,
    description_text text,
    image_id text,
    pack_units_json text,
    avg_cost_mm bigint,
    workers_price_minor_units bigint DEFAULT 0 NOT NULL,
    discount_price_minor_units bigint,
    CONSTRAINT pos_products_discount_price_minor_units_check CHECK ((discount_price_minor_units >= 0)),
    CONSTRAINT pos_products_workers_price_minor_units_check CHECK ((workers_price_minor_units >= 0))
);

CREATE TABLE public.pos_settings (
    customer_id uuid NOT NULL,
    key text NOT NULL,
    value text
);

CREATE TABLE public.product_categories (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    name text NOT NULL,
    archived integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone NOT NULL,
    updated_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT product_categories_name_check CHECK ((length(btrim(name)) > 0))
);

CREATE TABLE public.product_images (
    customer_id uuid NOT NULL,
    product_id text NOT NULL,
    image_data text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    image_id text DEFAULT 'primary'::text NOT NULL,
    sort_order integer DEFAULT 0 NOT NULL
);

CREATE TABLE public.products (
    id uuid NOT NULL,
    name text NOT NULL,
    code text NOT NULL,
    category text,
    unit text NOT NULL,
    selling_price_minor_units bigint NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone NOT NULL,
    updated_at timestamp with time zone NOT NULL,
    origin_device_id uuid,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT products_selling_price_minor_units_check CHECK ((selling_price_minor_units >= 0))
);

CREATE TABLE public.purchase_order_lines (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    order_id text NOT NULL,
    product_id text NOT NULL,
    line_no integer NOT NULL,
    description text,
    ordered_milliunits bigint NOT NULL,
    received_milliunits bigint DEFAULT 0 NOT NULL,
    unit_cost_minor_units bigint NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT purchase_order_lines_cost_check CHECK ((unit_cost_minor_units >= 0)),
    CONSTRAINT purchase_order_lines_line_no_check CHECK ((line_no > 0)),
    CONSTRAINT purchase_order_lines_ordered_check CHECK ((ordered_milliunits > 0)),
    CONSTRAINT purchase_order_lines_overcheck CHECK ((received_milliunits <= ordered_milliunits)),
    CONSTRAINT purchase_order_lines_received_check CHECK ((received_milliunits >= 0))
);

CREATE TABLE public.purchase_orders (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    supplier_id text NOT NULL,
    store_id text NOT NULL,
    status text DEFAULT 'DRAFT'::text NOT NULL,
    notes text,
    created_by text NOT NULL,
    created_at timestamp with time zone NOT NULL,
    updated_at timestamp with time zone NOT NULL,
    submitted_at timestamp with time zone,
    cancelled_at timestamp with time zone,
    completed_at timestamp with time zone,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT purchase_orders_status_check CHECK ((status = ANY (ARRAY['DRAFT'::text, 'ORDERED'::text, 'PARTIALLY_RECEIVED'::text, 'FULLY_RECEIVED'::text, 'CANCELLED'::text])))
);

CREATE TABLE public.purchase_receipt_lines (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    receipt_id text NOT NULL,
    order_line_id text NOT NULL,
    product_id text NOT NULL,
    quantity_milliunits bigint NOT NULL,
    unit_cost_minor_units bigint NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT purchase_receipt_lines_cost_check CHECK ((unit_cost_minor_units >= 0)),
    CONSTRAINT purchase_receipt_lines_qty_check CHECK ((quantity_milliunits > 0))
);

CREATE TABLE public.purchase_receipts (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    order_id text NOT NULL,
    store_id text NOT NULL,
    destination_override_reason text,
    notes text,
    received_by text NOT NULL,
    received_at timestamp with time zone NOT NULL,
    created_at timestamp with time zone NOT NULL,
    received_at_seq timestamp with time zone DEFAULT now() NOT NULL
);

CREATE TABLE public.purchase_revisions (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    purchase_id text NOT NULL,
    revision_no integer NOT NULL,
    old_lines_json jsonb NOT NULL,
    new_lines_json jsonb NOT NULL,
    old_store_id text,
    new_store_id text,
    edited_by text NOT NULL,
    created_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL
);

CREATE TABLE public.rate_limit_buckets (
    bucket_key text NOT NULL,
    window_started_at timestamp with time zone NOT NULL,
    hit_count integer DEFAULT 0 NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT rate_limit_buckets_hit_count_check CHECK ((hit_count >= 0))
);

CREATE TABLE public.sale_items (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    sale_id text NOT NULL,
    product_id text NOT NULL,
    product_name_snapshot text NOT NULL,
    unit_price_snapshot_minor_units bigint NOT NULL,
    quantity_text text NOT NULL,
    billing_quantity_milliunits bigint,
    line_discount_minor_units bigint DEFAULT 0 NOT NULL,
    line_total_minor_units bigint NOT NULL,
    notes text,
    origin_device_id text,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    stock_store_id text,
    unit_factor_milliunits bigint DEFAULT 1000 NOT NULL,
    unit_cost_mm bigint
);

CREATE TABLE public.sale_payment_changes (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    sale_id text NOT NULL,
    revision_id text NOT NULL,
    method text NOT NULL,
    delta_minor_units bigint NOT NULL,
    created_at timestamp with time zone NOT NULL,
    user_id text NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT sale_payment_changes_delta_minor_units_check CHECK ((delta_minor_units <> 0)),
    CONSTRAINT sale_payment_changes_method_check CHECK ((method = ANY (ARRAY['CASH'::text, 'BANK'::text, 'LOAN'::text]))),
    CONSTRAINT sale_payment_changes_method_delta CHECK ((delta_minor_units <> 0))
);

CREATE TABLE public.sale_revisions (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    sale_id text NOT NULL,
    revision_no integer NOT NULL,
    edited_by text NOT NULL,
    edited_at timestamp with time zone NOT NULL,
    kind text NOT NULL,
    before_json jsonb NOT NULL,
    after_json jsonb NOT NULL,
    note text,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    refund_cash_minor_units bigint DEFAULT 0 NOT NULL,
    refund_bank_minor_units bigint DEFAULT 0 NOT NULL,
    refund_bank_name text,
    refund_shift_id text,
    CONSTRAINT sale_revisions_refund_check CHECK (((refund_cash_minor_units >= 0) AND (refund_bank_minor_units >= 0))),
    CONSTRAINT sale_revisions_kind_check CHECK ((kind = ANY (ARRAY['ITEMS'::text, 'PAYMENTS'::text, 'RETURN'::text])))
);

-- Every money move of the shop, one row each, in the drawer (cash) or a bank
-- (bank). A sale stays on its day with what was paid; money given back leaves
-- on the day it was given.
CREATE VIEW public.pos_drawer_moves WITH (security_invoker='true') AS
 SELECT s.customer_id, s.shift_id, s.created_at, 'SALE'::text AS kind,
        (COALESCE((SELECT sum(sp.amount_minor_units) FROM public.sale_payments sp
             WHERE sp.customer_id = s.customer_id AND sp.sale_id = s.id AND sp.method = 'CASH'),
           CASE WHEN s.payment_method = 'CASH' THEN s.total_minor_units ELSE 0 END)
         - COALESCE((SELECT sum(c.delta_minor_units) FROM public.sale_payment_changes c
             JOIN public.sale_revisions r
               ON r.customer_id = c.customer_id AND r.id = c.revision_id AND r.kind = 'RETURN'
             WHERE c.customer_id = s.customer_id AND c.sale_id = s.id AND c.method = 'CASH'), 0))::bigint AS cash,
        (COALESCE((SELECT sum(sp.amount_minor_units) FROM public.sale_payments sp
             WHERE sp.customer_id = s.customer_id AND sp.sale_id = s.id AND sp.method = 'BANK'),
           CASE WHEN s.payment_method = 'BANK' THEN s.total_minor_units ELSE 0 END)
         - COALESCE((SELECT sum(c.delta_minor_units) FROM public.sale_payment_changes c
             JOIN public.sale_revisions r
               ON r.customer_id = c.customer_id AND r.id = c.revision_id AND r.kind = 'RETURN'
             WHERE c.customer_id = s.customer_id AND c.sale_id = s.id AND c.method = 'BANK'), 0))::bigint AS bank
   FROM public.sales s
  WHERE s.status IN ('COMPLETED', 'VOIDED')
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = s.customer_id AND u.id = s.cashier_id AND u.is_demo)
UNION ALL
 SELECT s.customer_id, COALESCE(s.voided_shift_id, s.shift_id), s.voided_at, 'VOID',
        -s.refund_cash_minor_units, -s.refund_bank_minor_units
   FROM public.sales s
  WHERE s.status = 'VOIDED'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = s.customer_id AND u.id = s.cashier_id AND u.is_demo)
UNION ALL
 SELECT r.customer_id, COALESCE(r.refund_shift_id, s.shift_id), r.edited_at, 'RETURN',
        -r.refund_cash_minor_units, -r.refund_bank_minor_units
   FROM public.sale_revisions r
   JOIN public.sales s ON s.customer_id = r.customer_id AND s.id = r.sale_id
  WHERE r.kind = 'RETURN'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = s.customer_id AND u.id = s.cashier_id AND u.is_demo)
UNION ALL
 SELECT pk.customer_id, COALESCE(pk.shift_id, s.shift_id), pk.created_at, 'CANCEL',
        CASE WHEN pk.refund_method = 'CASH' THEN -pk.refund_minor_units ELSE 0 END,
        CASE WHEN pk.refund_method = 'BANK' THEN -pk.refund_minor_units ELSE 0 END
   FROM public.sale_pickups pk
   JOIN public.sales s ON s.customer_id = pk.customer_id AND s.id = pk.sale_id
  WHERE pk.kind = 'CANCEL'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = s.customer_id AND u.id = s.cashier_id AND u.is_demo)
UNION ALL
 SELECT bp.customer_id, bp.shift_id, bp.created_at, 'FAKTUR',
        CASE WHEN bp.method = 'CASH' THEN -bp.amount_minor_units ELSE 0 END,
        CASE WHEN bp.method = 'BANK' THEN -bp.amount_minor_units ELSE 0 END
   FROM public.bulk_order_payments bp
  WHERE bp.kind = 'REFUND'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = bp.customer_id AND u.id = bp.created_by AND u.is_demo)
UNION ALL
 -- A 'refund:' row only puts the customer's account right; its money is in the
 -- VOID or RETURN above.
 SELECT cr.customer_id, cr.shift_id, cr.created_at, 'REPAID',
        cr.cash_minor_units, cr.bank_minor_units
   FROM public.credit_repayments cr
  WHERE cr.id NOT LIKE 'refund:%'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = cr.customer_id AND u.id = cr.created_by AND u.is_demo)
UNION ALL
 SELECT cm.customer_id, cm.shift_id, cm.created_at,
        CASE WHEN cm.type = 'DEPOSIT' THEN 'DEPOSIT'
             WHEN cm.type = 'WITHDRAWAL' AND cm.purpose = 'WORKERS_PAY' THEN 'WORKERS'
             ELSE 'OUT' END,
        CASE WHEN cm.type = 'DEPOSIT' THEN cm.amount_minor_units
             ELSE -cm.amount_minor_units END, 0
   FROM public.cash_movements cm
  WHERE cm.type IN ('DEPOSIT', 'WITHDRAWAL', 'EXPENSE')
    AND cm.void_status IS DISTINCT FROM 'APPROVED'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = cm.customer_id AND u.id = cm.user_id AND u.is_demo);

CREATE TABLE public.salesman_adjustments (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    item_id text NOT NULL,
    delta_milliunits bigint NOT NULL,
    reason text NOT NULL,
    created_by text NOT NULL,
    created_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT salesman_adjustments_delta_milliunits_check CHECK ((delta_milliunits <> 0)),
    CONSTRAINT salesman_adjustments_reason_check CHECK ((btrim(reason) <> ''::text))
);

CREATE TABLE public.salesman_customers (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    name text NOT NULL,
    phone text,
    created_by text NOT NULL,
    created_at timestamp with time zone NOT NULL,
    updated_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL
);

CREATE TABLE public.salesman_item_costs (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    bought_price_minor_units bigint NOT NULL,
    updated_by text NOT NULL,
    updated_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT salesman_item_costs_bought_price_minor_units_check CHECK ((bought_price_minor_units >= 0))
);

CREATE TABLE public.salesman_items (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    base_name text NOT NULL,
    batch_no integer NOT NULL,
    name text NOT NULL,
    unit text NOT NULL,
    selling_price_minor_units bigint NOT NULL,
    quantity_milliunits bigint NOT NULL,
    came_at timestamp with time zone NOT NULL,
    created_by text NOT NULL,
    created_at timestamp with time zone NOT NULL,
    updated_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT salesman_items_quantity_milliunits_check CHECK ((quantity_milliunits > 0)),
    CONSTRAINT salesman_items_selling_price_minor_units_check CHECK ((selling_price_minor_units >= 0))
);

CREATE TABLE public.salesman_payments (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    sale_id text NOT NULL,
    method text NOT NULL,
    amount_minor_units bigint NOT NULL,
    created_by text NOT NULL,
    created_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    bank_name text,
    CONSTRAINT salesman_payments_amount_minor_units_check CHECK ((amount_minor_units > 0)),
    CONSTRAINT salesman_payments_method_check CHECK ((method = ANY (ARRAY['CASH'::text, 'BANK'::text])))
);

CREATE TABLE public.salesman_sales (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    sale_no bigint NOT NULL,
    item_id text NOT NULL,
    salesman_customer_id text NOT NULL,
    quantity_milliunits bigint NOT NULL,
    unit_price_minor_units bigint NOT NULL,
    released_at timestamp with time zone,
    released_by text,
    given_at timestamp with time zone,
    given_by text,
    cancelled_at timestamp with time zone,
    cancelled_by text,
    created_by text NOT NULL,
    created_at timestamp with time zone NOT NULL,
    updated_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT salesman_sales_check CHECK (((given_at IS NULL) OR (cancelled_at IS NULL))),
    CONSTRAINT salesman_sales_quantity_milliunits_check CHECK ((quantity_milliunits > 0)),
    CONSTRAINT salesman_sales_unit_price_minor_units_check CHECK ((unit_price_minor_units >= 0))
);

CREATE TABLE public.shifts (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    cashier_id text NOT NULL,
    opening_cash_minor_units bigint NOT NULL,
    closing_cash_minor_units bigint,
    expected_cash_minor_units bigint,
    status text NOT NULL,
    opened_at timestamp with time zone NOT NULL,
    closed_at timestamp with time zone,
    origin_device_id text,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    device_id text
);

CREATE TABLE public.shop_profile (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    name text,
    phone text,
    address text,
    tin text,
    footer_note text,
    logo_base64 text,
    banks text,
    updated_at timestamp with time zone NOT NULL,
    updated_by text,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT shop_profile_id_check CHECK ((id = 'shop'::text))
);

CREATE TABLE public.stock_movements (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    sale_id text,
    sale_item_id text,
    kind text NOT NULL,
    store_id text NOT NULL,
    product_id text NOT NULL,
    quantity_milliunits bigint NOT NULL,
    occurred_at timestamp with time zone NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by text,
    cloud_seq bigint,
    status text DEFAULT 'APPLIED'::text NOT NULL,
    rejection_reason text,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    operation_id text,
    unit_cost_mm bigint,
    CONSTRAINT stock_movements_applied_has_sequence CHECK ((((status = 'APPLIED'::text) AND (cloud_seq IS NOT NULL)) OR ((status = 'REJECTED'::text) AND (cloud_seq IS NULL)))),
    CONSTRAINT stock_movements_cloud_seq_positive CHECK ((cloud_seq > 0)),
    CONSTRAINT stock_movements_kind_check CHECK ((kind = ANY (ARRAY['SALE_DEDUCTION'::text, 'VOID_RESTORATION'::text, 'ADJUSTMENT_IN'::text, 'ADJUSTMENT_OUT'::text, 'TRANSFER_OUT'::text, 'TRANSFER_IN'::text, 'STOCKTAKE_IN'::text, 'STOCKTAKE_OUT'::text, 'PURCHASE_RECEIPT'::text, 'SALE_RETURN'::text]))),
    CONSTRAINT stock_movements_quantity_positive CHECK ((quantity_milliunits > 0)),
    CONSTRAINT stock_movements_rejection_reason_present CHECK ((((status = 'APPLIED'::text) AND (rejection_reason IS NULL)) OR ((status = 'REJECTED'::text) AND (NULLIF(btrim(rejection_reason), ''::text) IS NOT NULL)))),
    CONSTRAINT stock_movements_source_present CHECK ((((kind = ANY (ARRAY['SALE_DEDUCTION'::text, 'VOID_RESTORATION'::text])) AND (sale_item_id IS NOT NULL) AND (operation_id IS NULL)) OR ((kind <> ALL (ARRAY['SALE_DEDUCTION'::text, 'VOID_RESTORATION'::text])) AND (operation_id IS NOT NULL) AND (sale_item_id IS NULL)))),
    CONSTRAINT stock_movements_status_check CHECK ((status = ANY (ARRAY['APPLIED'::text, 'REJECTED'::text])))
);

CREATE SEQUENCE public.stock_movements_cloud_seq_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;

CREATE TABLE public.stock_operations (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    kind text NOT NULL,
    status text NOT NULL,
    store_id text NOT NULL,
    to_store_id text,
    notes text,
    created_by text NOT NULL,
    created_at timestamp with time zone NOT NULL,
    posted_at timestamp with time zone,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    source_kind text,
    source_id text,
    CONSTRAINT stock_operations_kind_check CHECK ((kind = ANY (ARRAY['ADJUSTMENT'::text, 'TRANSFER'::text, 'STOCKTAKE'::text, 'PURCHASE_RECEIPT'::text]))),
    CONSTRAINT stock_operations_status_check CHECK ((status = ANY (ARRAY['DRAFT'::text, 'POSTED'::text, 'CANCELLED'::text]))),
    CONSTRAINT stock_operations_transfer_target CHECK (((kind = 'TRANSFER'::text) = (to_store_id IS NOT NULL)))
);

CREATE TABLE public.stocktake_lines (
    customer_id uuid NOT NULL,
    operation_id text NOT NULL,
    product_id text NOT NULL,
    counted_milliunits bigint NOT NULL,
    system_milliunits bigint NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT stocktake_lines_counted_nonneg CHECK ((counted_milliunits >= 0)),
    CONSTRAINT stocktake_lines_system_nonneg CHECK ((system_milliunits >= 0))
);

CREATE TABLE public.store_inventory (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    store_id text NOT NULL,
    product_id text NOT NULL,
    on_hand_milliunits bigint DEFAULT 0 NOT NULL,
    reorder_milliunits bigint DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    movement_sync_seq bigint DEFAULT 0 NOT NULL,
    CONSTRAINT store_inventory_movement_sync_seq_nonneg CHECK ((movement_sync_seq >= 0)),
    CONSTRAINT store_inventory_on_hand_nonneg CHECK ((on_hand_milliunits >= 0)),
    CONSTRAINT store_inventory_reorder_nonneg CHECK ((reorder_milliunits >= 0))
);

CREATE TABLE public.stores (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    name text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    deleted_at timestamp with time zone,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    pos_direct_deduction boolean DEFAULT false NOT NULL,
    code text,
    auto_picklist boolean DEFAULT false NOT NULL,
    CONSTRAINT stores_auto_picklist_boolean CHECK ((auto_picklist = ANY (ARRAY[false, true]))),
    CONSTRAINT stores_pos_direct_deduction_boolean CHECK ((pos_direct_deduction = ANY (ARRAY[false, true])))
);

CREATE TABLE public.suppliers (
    customer_id uuid NOT NULL,
    id text NOT NULL,
    name text NOT NULL,
    contact_person text,
    phone text,
    email text,
    address text,
    notes text,
    archived_at timestamp with time zone,
    created_by text NOT NULL,
    created_at timestamp with time zone NOT NULL,
    updated_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT suppliers_name_nonempty CHECK ((length(btrim(name)) > 0))
);

CREATE TABLE public.sync_mirror (
    customer_id uuid NOT NULL,
    entity_type text NOT NULL,
    entity_id text NOT NULL,
    operation text DEFAULT 'UPSERT'::text NOT NULL,
    device_id text,
    payload jsonb NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    apply_status text DEFAULT 'PENDING'::text NOT NULL,
    apply_error text,
    applied_at timestamp with time zone,
    actor_grant_hash text,
    actor_grant_hashes jsonb,
    CONSTRAINT sync_mirror_operation_check CHECK ((operation = ANY (ARRAY['UPSERT'::text, 'DELETE'::text])))
);

CREATE TABLE public.users (
    id uuid NOT NULL,
    username text NOT NULL,
    password_hash text NOT NULL,
    salt text NOT NULL,
    role text NOT NULL,
    is_active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone NOT NULL,
    origin_device_id uuid,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT users_role_check CHECK ((role = ANY (ARRAY['OWNER'::text, 'CASHIER'::text])))
);

CREATE TABLE public.void_requests (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    sale_id text NOT NULL,
    requested_by text NOT NULL,
    reason text NOT NULL,
    status text DEFAULT 'PENDING'::text NOT NULL,
    created_at timestamp with time zone NOT NULL,
    decided_by text,
    decided_at timestamp with time zone,
    origin_device_id text,
    received_at timestamp with time zone DEFAULT now() NOT NULL
);

CREATE TABLE public.workers_pay_entries (
    id text NOT NULL,
    customer_id uuid NOT NULL,
    kind text NOT NULL,
    source_id text,
    amount_minor_units bigint NOT NULL,
    note text,
    created_by text NOT NULL,
    created_at timestamp with time zone NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT workers_pay_entries_kind_check CHECK ((kind = ANY (ARRAY['PURCHASE'::text, 'PURCHASE_EDIT'::text, 'BULK_LOAD'::text, 'BULK_RETURN'::text, 'PAYOUT'::text, 'PAYOUT_VOID'::text])))
);

ALTER TABLE ONLY public.actor_grants
    ADD CONSTRAINT actor_grants_pkey PRIMARY KEY (grant_hash);

ALTER TABLE ONLY public.api_requests
    ADD CONSTRAINT api_requests_pkey PRIMARY KEY (customer_id, request_key);

ALTER TABLE ONLY public.audit_logs
    ADD CONSTRAINT audit_logs_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.bulk_customer_prices
    ADD CONSTRAINT bulk_customer_prices_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.bulk_customers
    ADD CONSTRAINT bulk_customers_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.bulk_order_lines
    ADD CONSTRAINT bulk_order_lines_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.bulk_order_payments
    ADD CONSTRAINT bulk_order_payments_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.bulk_order_takes
    ADD CONSTRAINT bulk_order_takes_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.bulk_orders
    ADD CONSTRAINT bulk_orders_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.cash_movements
    ADD CONSTRAINT cash_movements_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.credit_repayments
    ADD CONSTRAINT credit_repayments_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.customers
    ADD CONSTRAINT customers_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.device_registrations
    ADD CONSTRAINT device_registrations_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.devices
    ADD CONSTRAINT devices_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.direct_purchase_lines
    ADD CONSTRAINT direct_purchase_lines_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.direct_purchase_lines
    ADD CONSTRAINT direct_purchase_lines_purchase_line_key UNIQUE (customer_id, purchase_id, line_no);

ALTER TABLE ONLY public.direct_purchases
    ADD CONSTRAINT direct_purchases_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.faktur_cities
    ADD CONSTRAINT faktur_cities_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.inventory_stock_adjustments
    ADD CONSTRAINT inventory_stock_adjustments_conflict_unique UNIQUE (customer_id, conflict_id);

ALTER TABLE ONLY public.inventory_stock_adjustments
    ADD CONSTRAINT inventory_stock_adjustments_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.inventory_stock_adjustments
    ADD CONSTRAINT inventory_stock_adjustments_sequence_unique UNIQUE (adjustment_seq);

ALTER TABLE ONLY public.inventory_sync_conflicts
    ADD CONSTRAINT inventory_sync_conflicts_movement_unique UNIQUE (customer_id, movement_id);

ALTER TABLE ONLY public.inventory_sync_conflicts
    ADD CONSTRAINT inventory_sync_conflicts_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.license_audit
    ADD CONSTRAINT license_audit_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.licenses
    ADD CONSTRAINT licenses_pkey PRIMARY KEY (activation_code);

ALTER TABLE ONLY public.picklist_customers
    ADD CONSTRAINT picklist_customers_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.picklist_items
    ADD CONSTRAINT picklist_items_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.picklists
    ADD CONSTRAINT picklists_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.pos_audit_logs
    ADD CONSTRAINT pos_audit_logs_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.pos_cost_tracking
    ADD CONSTRAINT pos_cost_tracking_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.pos_counters
    ADD CONSTRAINT pos_counters_pkey PRIMARY KEY (customer_id, name);

ALTER TABLE ONLY public.pos_customers
    ADD CONSTRAINT pos_customers_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.pos_products
    ADD CONSTRAINT pos_products_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.pos_settings
    ADD CONSTRAINT pos_settings_pkey PRIMARY KEY (customer_id, key);

ALTER TABLE ONLY public.pos_users
    ADD CONSTRAINT pos_users_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.product_categories
    ADD CONSTRAINT product_categories_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.product_images
    ADD CONSTRAINT product_images_pkey PRIMARY KEY (customer_id, product_id, image_id);

ALTER TABLE ONLY public.products
    ADD CONSTRAINT products_code_key UNIQUE (code);

ALTER TABLE ONLY public.products
    ADD CONSTRAINT products_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.purchase_order_lines
    ADD CONSTRAINT purchase_order_lines_order_product_key UNIQUE (customer_id, order_id, product_id);

ALTER TABLE ONLY public.purchase_order_lines
    ADD CONSTRAINT purchase_order_lines_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.purchase_orders
    ADD CONSTRAINT purchase_orders_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.purchase_receipt_lines
    ADD CONSTRAINT purchase_receipt_lines_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.purchase_receipt_lines
    ADD CONSTRAINT purchase_receipt_lines_unique UNIQUE (customer_id, receipt_id, order_line_id);

ALTER TABLE ONLY public.purchase_receipts
    ADD CONSTRAINT purchase_receipts_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.purchase_revisions
    ADD CONSTRAINT purchase_revisions_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.purchase_revisions
    ADD CONSTRAINT purchase_revisions_purchase_rev_unique UNIQUE (customer_id, purchase_id, revision_no);

ALTER TABLE ONLY public.rate_limit_buckets
    ADD CONSTRAINT rate_limit_buckets_pkey PRIMARY KEY (bucket_key);

ALTER TABLE ONLY public.sale_items
    ADD CONSTRAINT sale_items_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.sale_payment_changes
    ADD CONSTRAINT sale_payment_changes_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.sale_payments
    ADD CONSTRAINT sale_payments_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.sale_pickups
    ADD CONSTRAINT sale_pickups_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.sale_revisions
    ADD CONSTRAINT sale_revisions_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.sale_revisions
    ADD CONSTRAINT sale_revisions_sale_rev_unique UNIQUE (customer_id, sale_id, revision_no);

ALTER TABLE ONLY public.sales
    ADD CONSTRAINT sales_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.salesman_adjustments
    ADD CONSTRAINT salesman_adjustments_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.salesman_customers
    ADD CONSTRAINT salesman_customers_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.salesman_item_costs
    ADD CONSTRAINT salesman_item_costs_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.salesman_items
    ADD CONSTRAINT salesman_items_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.salesman_payments
    ADD CONSTRAINT salesman_payments_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.salesman_sales
    ADD CONSTRAINT salesman_sales_customer_id_sale_no_key UNIQUE (customer_id, sale_no);

ALTER TABLE ONLY public.salesman_sales
    ADD CONSTRAINT salesman_sales_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.shifts
    ADD CONSTRAINT shifts_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.shop_profile
    ADD CONSTRAINT shop_profile_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.stock_operations
    ADD CONSTRAINT stock_operations_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.stocktake_lines
    ADD CONSTRAINT stocktake_lines_pkey PRIMARY KEY (customer_id, operation_id, product_id);

ALTER TABLE ONLY public.store_inventory
    ADD CONSTRAINT store_inventory_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.stores
    ADD CONSTRAINT stores_customer_id_id_key UNIQUE (customer_id, id);

ALTER TABLE ONLY public.stores
    ADD CONSTRAINT stores_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.suppliers
    ADD CONSTRAINT suppliers_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.sync_mirror
    ADD CONSTRAINT sync_mirror_pkey PRIMARY KEY (customer_id, entity_type, entity_id);

ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_pkey PRIMARY KEY (id);

ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_username_key UNIQUE (username);

ALTER TABLE ONLY public.void_requests
    ADD CONSTRAINT void_requests_pkey PRIMARY KEY (customer_id, id);

ALTER TABLE ONLY public.workers_pay_entries
    ADD CONSTRAINT workers_pay_entries_pkey PRIMARY KEY (customer_id, id);

CREATE INDEX actor_grants_customer_device ON public.actor_grants USING btree (customer_id, device_fingerprint);

CREATE INDEX actor_grants_customer_user ON public.actor_grants USING btree (customer_id, user_id);

CREATE INDEX audit_logs_created_at ON public.audit_logs USING btree (created_at);

CREATE UNIQUE INDEX bulk_customer_prices_live_pair ON public.bulk_customer_prices USING btree (customer_id, pos_customer_id, product_id) WHERE (deleted_at IS NULL);

CREATE UNIQUE INDEX bulk_customers_live_customer ON public.bulk_customers USING btree (customer_id, pos_customer_id) WHERE (deleted_at IS NULL);

CREATE INDEX bulk_order_lines_order ON public.bulk_order_lines USING btree (customer_id, order_id);

CREATE INDEX bulk_order_payments_order ON public.bulk_order_payments USING btree (customer_id, order_id);

CREATE INDEX bulk_order_payments_received ON public.bulk_order_payments USING btree (customer_id, received_at, id);

CREATE INDEX bulk_order_takes_line ON public.bulk_order_takes USING btree (customer_id, line_id);

CREATE INDEX bulk_order_takes_received ON public.bulk_order_takes USING btree (customer_id, received_at, id);

CREATE INDEX bulk_orders_customer ON public.bulk_orders USING btree (customer_id, pos_customer_id);

CREATE INDEX bulk_orders_order_no ON public.bulk_orders USING btree (customer_id, order_no);

CREATE INDEX bulk_orders_status_checked ON public.bulk_orders USING btree (customer_id, status, checked_at);

CREATE INDEX cm_customer_shift ON public.cash_movements USING btree (customer_id, shift_id);

CREATE INDEX credit_repayments_customer_pos ON public.credit_repayments USING btree (customer_id, pos_customer_id);

CREATE INDEX credit_repayments_customer_received ON public.credit_repayments USING btree (customer_id, received_at, id);

CREATE UNIQUE INDEX device_reg_active_unique ON public.device_registrations USING btree (activation_code, device_fingerprint) WHERE (revoked_at IS NULL);

CREATE INDEX device_reg_code_idx ON public.device_registrations USING btree (activation_code) WHERE (revoked_at IS NULL);

CREATE INDEX direct_purchase_lines_product ON public.direct_purchase_lines USING btree (customer_id, product_id);

CREATE INDEX direct_purchase_lines_purchase ON public.direct_purchase_lines USING btree (customer_id, purchase_id);

CREATE INDEX direct_purchases_actor ON public.direct_purchases USING btree (customer_id, purchased_by, purchased_at);

CREATE INDEX direct_purchases_store ON public.direct_purchases USING btree (customer_id, store_id, purchased_at);

CREATE UNIQUE INDEX faktur_cities_live_name ON public.faktur_cities USING btree (customer_id, lower(name)) WHERE (deleted_at IS NULL);

CREATE INDEX inventory_stock_adjustments_received ON public.inventory_stock_adjustments USING btree (customer_id, received_at, id);

CREATE INDEX inventory_stock_adjustments_store_product_seq ON public.inventory_stock_adjustments USING btree (customer_id, store_id, product_id, adjustment_seq);

CREATE INDEX inventory_sync_conflicts_open ON public.inventory_sync_conflicts USING btree (customer_id, status, created_at DESC);

CREATE INDEX inventory_sync_conflicts_sale ON public.inventory_sync_conflicts USING btree (customer_id, sale_id);

CREATE INDEX items_customer_sale ON public.sale_items USING btree (customer_id, sale_id);

CREATE INDEX license_audit_code_idx ON public.license_audit USING btree (activation_code, occurred_at DESC);

CREATE INDEX licenses_customer_idx ON public.licenses USING btree (customer_id);

CREATE UNIQUE INDEX picklist_customers_customer_id ON public.picklist_customers USING btree (customer_id, id);

CREATE INDEX picklist_customers_customer_name ON public.picklist_customers USING btree (customer_id, lower(name));

CREATE UNIQUE INDEX picklist_items_customer_id ON public.picklist_items USING btree (customer_id, id);

CREATE INDEX picklist_items_customer_received ON public.picklist_items USING btree (customer_id, received_at, id);

CREATE UNIQUE INDEX picklists_customer_id ON public.picklists USING btree (customer_id, id);

CREATE INDEX picklists_customer_received ON public.picklists USING btree (customer_id, received_at, id);

CREATE INDEX picklists_sale_id ON public.picklists USING btree (customer_id, sale_id) WHERE (sale_id IS NOT NULL);

CREATE INDEX pos_audit_logs_customer_created ON public.pos_audit_logs USING btree (customer_id, created_at DESC);

CREATE INDEX pos_customers_customer_received ON public.pos_customers USING btree (customer_id, received_at, id);

CREATE INDEX pos_customers_tenant_name ON public.pos_customers USING btree (customer_id, name);

CREATE UNIQUE INDEX pos_customers_tenant_no ON public.pos_customers USING btree (customer_id, customer_no) WHERE (customer_no IS NOT NULL);

CREATE INDEX pos_products_customer_active ON public.pos_products USING btree (customer_id, is_active);

CREATE UNIQUE INDEX pos_products_customer_code ON public.pos_products USING btree (customer_id, code) WHERE (code IS NOT NULL);

CREATE UNIQUE INDEX pos_products_customer_name_active ON public.pos_products USING btree (customer_id, lower(name)) WHERE (is_active = 1);

CREATE INDEX pos_products_customer_received ON public.pos_products USING btree (customer_id, received_at, id);

CREATE INDEX pos_users_customer_active ON public.pos_users USING btree (customer_id, active);

CREATE INDEX pos_users_customer_received ON public.pos_users USING btree (customer_id, received_at, id);

CREATE UNIQUE INDEX pos_users_customer_username ON public.pos_users USING btree (customer_id, lower(username));

CREATE UNIQUE INDEX pos_users_one_owner ON public.pos_users USING btree (customer_id) WHERE ((role = 'OWNER'::text) AND (deleted_at IS NULL));

CREATE INDEX product_categories_customer_name ON public.product_categories USING btree (customer_id, name);

CREATE INDEX product_images_customer_received ON public.product_images USING btree (customer_id, received_at, product_id);

CREATE INDEX purchase_order_lines_order ON public.purchase_order_lines USING btree (customer_id, order_id);

CREATE INDEX purchase_order_lines_product ON public.purchase_order_lines USING btree (customer_id, product_id);

CREATE INDEX purchase_orders_status ON public.purchase_orders USING btree (customer_id, status, received_at);

CREATE INDEX purchase_orders_supplier ON public.purchase_orders USING btree (customer_id, supplier_id, received_at);

CREATE INDEX purchase_receipt_lines_order_line ON public.purchase_receipt_lines USING btree (customer_id, order_line_id);

CREATE INDEX purchase_receipt_lines_receipt ON public.purchase_receipt_lines USING btree (customer_id, receipt_id);

CREATE INDEX purchase_receipts_order ON public.purchase_receipts USING btree (customer_id, order_id, received_at_seq);

CREATE INDEX purchase_revisions_customer_purchase ON public.purchase_revisions USING btree (customer_id, purchase_id);

CREATE INDEX sale_items_stock_store_id ON public.sale_items USING btree (customer_id, stock_store_id);

CREATE INDEX sale_payment_changes_customer_sale ON public.sale_payment_changes USING btree (customer_id, sale_id);

CREATE INDEX sale_payments_customer_received ON public.sale_payments USING btree (customer_id, received_at, id);

CREATE INDEX sale_payments_customer_sale ON public.sale_payments USING btree (customer_id, sale_id);

CREATE INDEX sale_pickups_customer_line ON public.sale_pickups USING btree (customer_id, sale_item_id, kind);

CREATE INDEX sale_pickups_customer_received ON public.sale_pickups USING btree (customer_id, received_at, id);

CREATE INDEX sale_pickups_customer_sale ON public.sale_pickups USING btree (customer_id, sale_id, created_at);

CREATE INDEX sale_revisions_customer_sale ON public.sale_revisions USING btree (customer_id, sale_id);

CREATE INDEX sales_credit_customer ON public.sales USING btree (customer_id, credit_customer_id) WHERE (credit_customer_id IS NOT NULL);

CREATE INDEX sales_customer_created ON public.sales USING btree (customer_id, created_at);

CREATE INDEX sales_customer_shift ON public.sales USING btree (customer_id, shift_id);

CREATE UNIQUE INDEX sales_receipt_per_device ON public.sales USING btree (customer_id, device_id, receipt_number);

CREATE INDEX salesman_adjustments_item ON public.salesman_adjustments USING btree (customer_id, item_id);

CREATE INDEX salesman_adjustments_received ON public.salesman_adjustments USING btree (customer_id, received_at, id);

CREATE INDEX salesman_customers_received ON public.salesman_customers USING btree (customer_id, received_at, id);

CREATE INDEX salesman_item_costs_received ON public.salesman_item_costs USING btree (customer_id, received_at, id);

CREATE INDEX salesman_items_received ON public.salesman_items USING btree (customer_id, received_at, id);

CREATE INDEX salesman_payments_received ON public.salesman_payments USING btree (customer_id, received_at, id);

CREATE INDEX salesman_payments_sale ON public.salesman_payments USING btree (customer_id, sale_id);

CREATE INDEX salesman_sales_item ON public.salesman_sales USING btree (customer_id, item_id);

CREATE INDEX salesman_sales_received ON public.salesman_sales USING btree (customer_id, received_at, id);

CREATE UNIQUE INDEX shifts_one_open_per_device ON public.shifts USING btree (customer_id, device_id) WHERE ((status = 'OPEN'::text) AND (device_id IS NOT NULL));

CREATE UNIQUE INDEX shifts_one_open_per_tenant ON public.shifts USING btree (customer_id) WHERE (status = 'OPEN'::text);

CREATE UNIQUE INDEX stock_movements_cloud_seq ON public.stock_movements USING btree (cloud_seq);

CREATE INDEX stock_movements_operation ON public.stock_movements USING btree (customer_id, operation_id) WHERE (operation_id IS NOT NULL);

CREATE INDEX stock_movements_rejected ON public.stock_movements USING btree (customer_id, status, created_at) WHERE (status = 'REJECTED'::text);

CREATE INDEX stock_movements_sale ON public.stock_movements USING btree (customer_id, sale_id);

CREATE UNIQUE INDEX stock_movements_sale_line_kind ON public.stock_movements USING btree (customer_id, sale_item_id, kind);

CREATE INDEX stock_movements_store_product ON public.stock_movements USING btree (customer_id, store_id, product_id, cloud_seq);

CREATE INDEX stock_operations_store ON public.stock_operations USING btree (customer_id, store_id, received_at);

CREATE INDEX stocktake_lines_product ON public.stocktake_lines USING btree (customer_id, product_id);

CREATE UNIQUE INDEX store_inventory_customer_id ON public.store_inventory USING btree (customer_id, id);

CREATE INDEX store_inventory_customer_received ON public.store_inventory USING btree (customer_id, received_at, id);

CREATE UNIQUE INDEX store_inventory_pair ON public.store_inventory USING btree (customer_id, store_id, product_id) WHERE (deleted_at IS NULL);

CREATE INDEX store_inventory_product ON public.store_inventory USING btree (customer_id, product_id);

CREATE INDEX store_inventory_store ON public.store_inventory USING btree (customer_id, store_id);

CREATE INDEX stores_auto_picklist ON public.stores USING btree (customer_id) WHERE ((deleted_at IS NULL) AND auto_picklist);

CREATE UNIQUE INDEX stores_code_unique ON public.stores USING btree (customer_id, code) WHERE (code IS NOT NULL);

CREATE INDEX stores_customer_received ON public.stores USING btree (customer_id, received_at, id);

CREATE UNIQUE INDEX stores_name_unique ON public.stores USING btree (customer_id, lower(btrim(name))) WHERE (deleted_at IS NULL);

CREATE INDEX stores_pos_direct_deduction ON public.stores USING btree (customer_id, id) WHERE ((deleted_at IS NULL) AND pos_direct_deduction);

CREATE UNIQUE INDEX suppliers_name_unique ON public.suppliers USING btree (customer_id, lower(btrim(name)));

CREATE INDEX suppliers_tenant_name ON public.suppliers USING btree (customer_id, name);

CREATE INDEX sync_mirror_pending ON public.sync_mirror USING btree (customer_id, received_at) WHERE (apply_status = 'PENDING'::text);

CREATE UNIQUE INDEX void_requests_one_pending_per_sale ON public.void_requests USING btree (customer_id, sale_id) WHERE (status = 'PENDING'::text);

CREATE INDEX vr_customer_sale ON public.void_requests USING btree (customer_id, sale_id);

CREATE INDEX vr_customer_status ON public.void_requests USING btree (customer_id, status);

CREATE INDEX workers_pay_entries_created ON public.workers_pay_entries USING btree (customer_id, created_at);

CREATE TRIGGER bring_customer_back AFTER INSERT ON public.bulk_orders FOR EACH ROW EXECUTE FUNCTION public.pos_bring_customer_back();

CREATE TRIGGER bring_customer_back AFTER INSERT ON public.sales FOR EACH ROW EXECUTE FUNCTION public.pos_bring_customer_back();

CREATE TRIGGER bulk_order_payments_no_delete BEFORE DELETE ON public.bulk_order_payments FOR EACH ROW EXECUTE FUNCTION public.pos_bulk_orders_append_only();

CREATE TRIGGER bulk_order_payments_no_update BEFORE UPDATE ON public.bulk_order_payments FOR EACH ROW EXECUTE FUNCTION public.pos_bulk_orders_append_only();

CREATE TRIGGER bulk_order_takes_no_delete BEFORE DELETE ON public.bulk_order_takes FOR EACH ROW EXECUTE FUNCTION public.pos_bulk_orders_append_only();

CREATE TRIGGER bulk_order_takes_no_update BEFORE UPDATE ON public.bulk_order_takes FOR EACH ROW EXECUTE FUNCTION public.pos_bulk_orders_append_only();

CREATE TRIGGER bulk_orders_assign_no BEFORE INSERT OR UPDATE ON public.bulk_orders FOR EACH ROW EXECUTE FUNCTION public.pos_assign_bulk_order_no();

CREATE TRIGGER pos_customers_assign_no BEFORE INSERT OR UPDATE ON public.pos_customers FOR EACH ROW EXECUTE FUNCTION public.pos_assign_customer_no();

CREATE TRIGGER pos_products_rescale_avg_cost AFTER UPDATE OF pack_units_json ON public.pos_products FOR EACH ROW EXECUTE FUNCTION public.pos_products_rescale_avg_cost();

CREATE TRIGGER pos_products_seed_avg_cost BEFORE INSERT ON public.pos_products FOR EACH ROW EXECUTE FUNCTION public.pos_products_seed_avg_cost();

CREATE TRIGGER pos_remove_fixed_customers BEFORE DELETE ON public.customers FOR EACH ROW EXECUTE FUNCTION public.pos_remove_fixed_customers();

CREATE TRIGGER pos_seed_fixed_customers AFTER INSERT ON public.customers FOR EACH ROW EXECUTE FUNCTION public.pos_seed_fixed_customers();

CREATE TRIGGER pos_users_bump_token_on_disable BEFORE UPDATE OF active, deleted_at ON public.pos_users FOR EACH ROW EXECUTE FUNCTION public.tg_pos_users_bump_token_on_disable();

CREATE TRIGGER sale_pickups_no_delete BEFORE DELETE ON public.sale_pickups FOR EACH ROW EXECUTE FUNCTION public.pos_sale_pickups_append_only();

CREATE TRIGGER sale_pickups_no_update BEFORE UPDATE ON public.sale_pickups FOR EACH ROW EXECUTE FUNCTION public.pos_sale_pickups_append_only();

CREATE TRIGGER sales_void_settles_pending_requests AFTER UPDATE OF status ON public.sales FOR EACH ROW EXECUTE FUNCTION public.tg_settle_pending_void_requests();

CREATE TRIGGER salesman_items_name_batch BEFORE INSERT ON public.salesman_items FOR EACH ROW EXECUTE FUNCTION public.pos_salesman_name_batch();

CREATE TRIGGER salesman_sales_assign_no BEFORE INSERT OR UPDATE ON public.salesman_sales FOR EACH ROW EXECUTE FUNCTION public.pos_assign_salesman_sale_no();

CREATE TRIGGER send_again AFTER UPDATE ON public.sync_mirror FOR EACH ROW WHEN (((new.apply_status <> 'PENDING'::text) AND ((old.apply_status = 'PENDING'::text) OR (new.received_at <> old.received_at)))) EXECUTE FUNCTION public.pos_send_again();

CREATE CONSTRAINT TRIGGER settle_short_fakturs AFTER UPDATE ON public.store_inventory DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN ((new.on_hand_milliunits > old.on_hand_milliunits)) EXECUTE FUNCTION public.pos_settle_short_fakturs();

CREATE TRIGGER store_inventory_movement_guard BEFORE INSERT OR UPDATE ON public.store_inventory FOR EACH ROW EXECUTE FUNCTION public.pos_guard_store_inventory_movement();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.bulk_customer_prices FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.bulk_customers FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.bulk_order_lines FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.bulk_orders FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.cash_movements FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.direct_purchase_lines FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.direct_purchases FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.faktur_cities FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.inventory_sync_conflicts FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.picklist_items FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.picklists FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE INSERT OR UPDATE ON public.pos_customers FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.pos_products FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.pos_users FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.product_categories FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.product_images FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.purchase_orders FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.purchase_revisions FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.sale_items FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.sale_payment_changes FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.sale_payments FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.sale_revisions FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.sales FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.salesman_adjustments FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.salesman_customers FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.salesman_item_costs FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.salesman_items FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.salesman_payments FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.salesman_sales FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.shifts FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.shop_profile FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.stock_operations FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.store_inventory FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.stores FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.suppliers FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.void_requests FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.workers_pay_entries FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_received_at_credit_repayments BEFORE UPDATE ON public.credit_repayments FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

CREATE TRIGGER touch_user_updated_at BEFORE INSERT OR UPDATE ON public.pos_users FOR EACH ROW EXECUTE FUNCTION public.pos_touch_user_updated_at();

CREATE TRIGGER void_requests_require_voidable_sale BEFORE INSERT ON public.void_requests FOR EACH ROW EXECUTE FUNCTION public.tg_void_request_require_voidable();

ALTER TABLE ONLY public.actor_grants
    ADD CONSTRAINT actor_grants_customer_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.api_requests
    ADD CONSTRAINT api_requests_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.audit_logs
    ADD CONSTRAINT audit_logs_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id);

ALTER TABLE ONLY public.bulk_customer_prices
    ADD CONSTRAINT bulk_customer_prices_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.bulk_customer_prices
    ADD CONSTRAINT bulk_customer_prices_pos_customer_fkey FOREIGN KEY (customer_id, pos_customer_id) REFERENCES public.pos_customers(customer_id, id) ON DELETE CASCADE;

ALTER TABLE ONLY public.bulk_customers
    ADD CONSTRAINT bulk_customers_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.bulk_customers
    ADD CONSTRAINT bulk_customers_pos_customer_fkey FOREIGN KEY (customer_id, pos_customer_id) REFERENCES public.pos_customers(customer_id, id) ON DELETE CASCADE;

ALTER TABLE ONLY public.bulk_order_lines
    ADD CONSTRAINT bulk_order_lines_order_fkey FOREIGN KEY (customer_id, order_id) REFERENCES public.bulk_orders(customer_id, id) ON DELETE CASCADE;

ALTER TABLE ONLY public.bulk_order_lines
    ADD CONSTRAINT bulk_order_lines_product_fkey FOREIGN KEY (customer_id, product_id) REFERENCES public.pos_products(customer_id, id);

ALTER TABLE ONLY public.bulk_order_payments
    ADD CONSTRAINT bulk_order_payments_order_fkey FOREIGN KEY (customer_id, order_id) REFERENCES public.bulk_orders(customer_id, id) ON DELETE CASCADE;

ALTER TABLE ONLY public.bulk_order_takes
    ADD CONSTRAINT bulk_order_takes_line_fkey FOREIGN KEY (customer_id, line_id) REFERENCES public.bulk_order_lines(customer_id, id);

ALTER TABLE ONLY public.bulk_order_takes
    ADD CONSTRAINT bulk_order_takes_order_fkey FOREIGN KEY (customer_id, order_id) REFERENCES public.bulk_orders(customer_id, id) ON DELETE CASCADE;

ALTER TABLE ONLY public.bulk_orders
    ADD CONSTRAINT bulk_orders_customer_fkey FOREIGN KEY (customer_id, pos_customer_id) REFERENCES public.pos_customers(customer_id, id);

ALTER TABLE ONLY public.bulk_orders
    ADD CONSTRAINT bulk_orders_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.bulk_orders
    ADD CONSTRAINT bulk_orders_store_fkey FOREIGN KEY (customer_id, store_id) REFERENCES public.stores(customer_id, id);

ALTER TABLE ONLY public.cash_movements
    ADD CONSTRAINT cash_movements_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.credit_repayments
    ADD CONSTRAINT credit_repayments_customer_fkey FOREIGN KEY (customer_id, pos_customer_id) REFERENCES public.pos_customers(customer_id, id);

ALTER TABLE ONLY public.credit_repayments
    ADD CONSTRAINT credit_repayments_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.device_registrations
    ADD CONSTRAINT device_registrations_activation_code_fkey FOREIGN KEY (activation_code) REFERENCES public.licenses(activation_code) ON DELETE CASCADE;

ALTER TABLE ONLY public.direct_purchase_lines
    ADD CONSTRAINT direct_purchase_lines_customer_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.direct_purchase_lines
    ADD CONSTRAINT direct_purchase_lines_product_fkey FOREIGN KEY (customer_id, product_id) REFERENCES public.pos_products(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.direct_purchase_lines
    ADD CONSTRAINT direct_purchase_lines_purchase_fkey FOREIGN KEY (customer_id, purchase_id) REFERENCES public.direct_purchases(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.direct_purchases
    ADD CONSTRAINT direct_purchases_actor_fkey FOREIGN KEY (customer_id, purchased_by) REFERENCES public.pos_users(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.direct_purchases
    ADD CONSTRAINT direct_purchases_customer_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.direct_purchases
    ADD CONSTRAINT direct_purchases_store_fkey FOREIGN KEY (customer_id, store_id) REFERENCES public.stores(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.faktur_cities
    ADD CONSTRAINT faktur_cities_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.inventory_stock_adjustments
    ADD CONSTRAINT inventory_stock_adjustments_actor_fkey FOREIGN KEY (customer_id, created_by) REFERENCES public.pos_users(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.inventory_stock_adjustments
    ADD CONSTRAINT inventory_stock_adjustments_conflict_fkey FOREIGN KEY (customer_id, conflict_id) REFERENCES public.inventory_sync_conflicts(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.inventory_stock_adjustments
    ADD CONSTRAINT inventory_stock_adjustments_customer_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.inventory_stock_adjustments
    ADD CONSTRAINT inventory_stock_adjustments_movement_fkey FOREIGN KEY (customer_id, movement_id) REFERENCES public.stock_movements(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.inventory_stock_adjustments
    ADD CONSTRAINT inventory_stock_adjustments_product_fkey FOREIGN KEY (customer_id, product_id) REFERENCES public.pos_products(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.inventory_stock_adjustments
    ADD CONSTRAINT inventory_stock_adjustments_sale_fkey FOREIGN KEY (customer_id, sale_id) REFERENCES public.sales(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.inventory_stock_adjustments
    ADD CONSTRAINT inventory_stock_adjustments_sale_item_fkey FOREIGN KEY (customer_id, sale_item_id) REFERENCES public.sale_items(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.inventory_stock_adjustments
    ADD CONSTRAINT inventory_stock_adjustments_store_fkey FOREIGN KEY (customer_id, store_id) REFERENCES public.stores(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.inventory_sync_conflicts
    ADD CONSTRAINT inventory_sync_conflicts_customer_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.inventory_sync_conflicts
    ADD CONSTRAINT inventory_sync_conflicts_movement_fkey FOREIGN KEY (customer_id, movement_id) REFERENCES public.stock_movements(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.inventory_sync_conflicts
    ADD CONSTRAINT inventory_sync_conflicts_product_fkey FOREIGN KEY (customer_id, product_id) REFERENCES public.pos_products(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.inventory_sync_conflicts
    ADD CONSTRAINT inventory_sync_conflicts_resolver_fkey FOREIGN KEY (customer_id, resolved_by) REFERENCES public.pos_users(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.inventory_sync_conflicts
    ADD CONSTRAINT inventory_sync_conflicts_sale_fkey FOREIGN KEY (customer_id, sale_id) REFERENCES public.sales(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.inventory_sync_conflicts
    ADD CONSTRAINT inventory_sync_conflicts_sale_item_fkey FOREIGN KEY (customer_id, sale_item_id) REFERENCES public.sale_items(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.inventory_sync_conflicts
    ADD CONSTRAINT inventory_sync_conflicts_store_fkey FOREIGN KEY (customer_id, store_id) REFERENCES public.stores(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.licenses
    ADD CONSTRAINT licenses_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.picklist_customers
    ADD CONSTRAINT picklist_customers_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.picklist_items
    ADD CONSTRAINT picklist_items_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.picklist_items
    ADD CONSTRAINT picklist_items_picklist_id_fkey FOREIGN KEY (picklist_id) REFERENCES public.picklists(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.picklist_items
    ADD CONSTRAINT picklist_items_sale_item_fkey FOREIGN KEY (customer_id, sale_item_id) REFERENCES public.sale_items(customer_id, id);

ALTER TABLE ONLY public.picklists
    ADD CONSTRAINT picklists_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.pos_audit_logs
    ADD CONSTRAINT pos_audit_logs_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.pos_counters
    ADD CONSTRAINT pos_counters_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.pos_customers
    ADD CONSTRAINT pos_customers_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.pos_products
    ADD CONSTRAINT pos_products_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.pos_settings
    ADD CONSTRAINT pos_settings_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.pos_users
    ADD CONSTRAINT pos_users_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE CASCADE;

ALTER TABLE ONLY public.product_categories
    ADD CONSTRAINT product_categories_customer_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.product_images
    ADD CONSTRAINT product_images_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.product_images
    ADD CONSTRAINT product_images_product_fkey FOREIGN KEY (customer_id, product_id) REFERENCES public.pos_products(customer_id, id) ON DELETE CASCADE;

ALTER TABLE ONLY public.purchase_order_lines
    ADD CONSTRAINT purchase_order_lines_customer_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.purchase_order_lines
    ADD CONSTRAINT purchase_order_lines_order_fkey FOREIGN KEY (customer_id, order_id) REFERENCES public.purchase_orders(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.purchase_order_lines
    ADD CONSTRAINT purchase_order_lines_product_fkey FOREIGN KEY (customer_id, product_id) REFERENCES public.pos_products(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.purchase_orders
    ADD CONSTRAINT purchase_orders_actor_fkey FOREIGN KEY (customer_id, created_by) REFERENCES public.pos_users(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.purchase_orders
    ADD CONSTRAINT purchase_orders_customer_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.purchase_orders
    ADD CONSTRAINT purchase_orders_store_fkey FOREIGN KEY (customer_id, store_id) REFERENCES public.stores(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.purchase_orders
    ADD CONSTRAINT purchase_orders_supplier_fkey FOREIGN KEY (customer_id, supplier_id) REFERENCES public.suppliers(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.purchase_receipt_lines
    ADD CONSTRAINT purchase_receipt_lines_customer_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.purchase_receipt_lines
    ADD CONSTRAINT purchase_receipt_lines_order_line_fkey FOREIGN KEY (customer_id, order_line_id) REFERENCES public.purchase_order_lines(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.purchase_receipt_lines
    ADD CONSTRAINT purchase_receipt_lines_product_fkey FOREIGN KEY (customer_id, product_id) REFERENCES public.pos_products(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.purchase_receipt_lines
    ADD CONSTRAINT purchase_receipt_lines_receipt_fkey FOREIGN KEY (customer_id, receipt_id) REFERENCES public.purchase_receipts(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.purchase_receipts
    ADD CONSTRAINT purchase_receipts_actor_fkey FOREIGN KEY (customer_id, received_by) REFERENCES public.pos_users(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.purchase_receipts
    ADD CONSTRAINT purchase_receipts_customer_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.purchase_receipts
    ADD CONSTRAINT purchase_receipts_order_fkey FOREIGN KEY (customer_id, order_id) REFERENCES public.purchase_orders(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.purchase_receipts
    ADD CONSTRAINT purchase_receipts_store_fkey FOREIGN KEY (customer_id, store_id) REFERENCES public.stores(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.purchase_revisions
    ADD CONSTRAINT purchase_revisions_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.purchase_revisions
    ADD CONSTRAINT purchase_revisions_purchase_fkey FOREIGN KEY (customer_id, purchase_id) REFERENCES public.direct_purchases(customer_id, id) ON DELETE CASCADE;

ALTER TABLE ONLY public.sale_items
    ADD CONSTRAINT sale_items_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.sale_items
    ADD CONSTRAINT sale_items_stock_store_fkey FOREIGN KEY (customer_id, stock_store_id) REFERENCES public.stores(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.sale_payment_changes
    ADD CONSTRAINT sale_payment_changes_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.sale_payment_changes
    ADD CONSTRAINT sale_payment_changes_sale_fkey FOREIGN KEY (customer_id, sale_id) REFERENCES public.sales(customer_id, id) ON DELETE CASCADE;

ALTER TABLE ONLY public.sale_payments
    ADD CONSTRAINT sale_payments_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.sale_payments
    ADD CONSTRAINT sale_payments_sale_fkey FOREIGN KEY (customer_id, sale_id) REFERENCES public.sales(customer_id, id) ON DELETE CASCADE;

ALTER TABLE ONLY public.sale_pickups
    ADD CONSTRAINT sale_pickups_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.sale_pickups
    ADD CONSTRAINT sale_pickups_line_fkey FOREIGN KEY (customer_id, sale_item_id) REFERENCES public.sale_items(customer_id, id) ON DELETE CASCADE;

ALTER TABLE ONLY public.sale_pickups
    ADD CONSTRAINT sale_pickups_sale_fkey FOREIGN KEY (customer_id, sale_id) REFERENCES public.sales(customer_id, id) ON DELETE CASCADE;

ALTER TABLE ONLY public.sale_revisions
    ADD CONSTRAINT sale_revisions_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.sale_revisions
    ADD CONSTRAINT sale_revisions_sale_fkey FOREIGN KEY (customer_id, sale_id) REFERENCES public.sales(customer_id, id) ON DELETE CASCADE;

ALTER TABLE ONLY public.sales
    ADD CONSTRAINT sales_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.salesman_adjustments
    ADD CONSTRAINT salesman_adjustments_customer_id_item_id_fkey FOREIGN KEY (customer_id, item_id) REFERENCES public.salesman_items(customer_id, id);

ALTER TABLE ONLY public.salesman_customers
    ADD CONSTRAINT salesman_customers_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.salesman_item_costs
    ADD CONSTRAINT salesman_item_costs_customer_id_id_fkey FOREIGN KEY (customer_id, id) REFERENCES public.salesman_items(customer_id, id);

ALTER TABLE ONLY public.salesman_items
    ADD CONSTRAINT salesman_items_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.salesman_payments
    ADD CONSTRAINT salesman_payments_customer_id_sale_id_fkey FOREIGN KEY (customer_id, sale_id) REFERENCES public.salesman_sales(customer_id, id);

ALTER TABLE ONLY public.salesman_sales
    ADD CONSTRAINT salesman_sales_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.salesman_sales
    ADD CONSTRAINT salesman_sales_customer_id_item_id_fkey FOREIGN KEY (customer_id, item_id) REFERENCES public.salesman_items(customer_id, id);

ALTER TABLE ONLY public.salesman_sales
    ADD CONSTRAINT salesman_sales_customer_id_salesman_customer_id_fkey FOREIGN KEY (customer_id, salesman_customer_id) REFERENCES public.salesman_customers(customer_id, id);

ALTER TABLE ONLY public.shifts
    ADD CONSTRAINT shifts_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.shop_profile
    ADD CONSTRAINT shop_profile_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_actor_fkey FOREIGN KEY (customer_id, created_by) REFERENCES public.pos_users(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_customer_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_operation_fkey FOREIGN KEY (customer_id, operation_id) REFERENCES public.stock_operations(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_product_fkey FOREIGN KEY (customer_id, product_id) REFERENCES public.pos_products(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_sale_fkey FOREIGN KEY (customer_id, sale_id) REFERENCES public.sales(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_sale_item_fkey FOREIGN KEY (customer_id, sale_item_id) REFERENCES public.sale_items(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_store_fkey FOREIGN KEY (customer_id, store_id) REFERENCES public.stores(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.stock_operations
    ADD CONSTRAINT stock_operations_actor_fkey FOREIGN KEY (customer_id, created_by) REFERENCES public.pos_users(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.stock_operations
    ADD CONSTRAINT stock_operations_customer_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.stock_operations
    ADD CONSTRAINT stock_operations_store_fkey FOREIGN KEY (customer_id, store_id) REFERENCES public.stores(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.stock_operations
    ADD CONSTRAINT stock_operations_to_store_fkey FOREIGN KEY (customer_id, to_store_id) REFERENCES public.stores(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.stocktake_lines
    ADD CONSTRAINT stocktake_lines_customer_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.stocktake_lines
    ADD CONSTRAINT stocktake_lines_operation_fkey FOREIGN KEY (customer_id, operation_id) REFERENCES public.stock_operations(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.stocktake_lines
    ADD CONSTRAINT stocktake_lines_product_fkey FOREIGN KEY (customer_id, product_id) REFERENCES public.pos_products(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.store_inventory
    ADD CONSTRAINT store_inventory_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.store_inventory
    ADD CONSTRAINT store_inventory_product_fkey FOREIGN KEY (customer_id, product_id) REFERENCES public.pos_products(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.store_inventory
    ADD CONSTRAINT store_inventory_store_fkey FOREIGN KEY (customer_id, store_id) REFERENCES public.stores(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.stores
    ADD CONSTRAINT stores_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.suppliers
    ADD CONSTRAINT suppliers_actor_fkey FOREIGN KEY (customer_id, created_by) REFERENCES public.pos_users(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.suppliers
    ADD CONSTRAINT suppliers_customer_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.sync_mirror
    ADD CONSTRAINT sync_mirror_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.void_requests
    ADD CONSTRAINT void_requests_customer_id_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE ONLY public.void_requests
    ADD CONSTRAINT void_requests_sale_fkey FOREIGN KEY (customer_id, sale_id) REFERENCES public.sales(customer_id, id);

ALTER TABLE ONLY public.workers_pay_entries
    ADD CONSTRAINT workers_pay_entries_actor_fkey FOREIGN KEY (customer_id, created_by) REFERENCES public.pos_users(customer_id, id) ON DELETE RESTRICT;

ALTER TABLE ONLY public.workers_pay_entries
    ADD CONSTRAINT workers_pay_entries_customer_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id);

ALTER TABLE public.actor_grants ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.api_requests ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.audit_logs ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.bulk_customer_prices ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.bulk_customers ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.bulk_order_lines ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.bulk_order_payments ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.bulk_order_takes ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.bulk_orders ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.cash_movements ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.credit_repayments ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.customers ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.device_registrations ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.devices ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.direct_purchase_lines ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.direct_purchases ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.faktur_cities ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.inventory_stock_adjustments ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.inventory_sync_conflicts ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.license_audit ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.licenses ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.picklist_customers ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.picklist_items ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.picklists ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.pos_audit_logs ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.pos_cost_tracking ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.pos_counters ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.pos_customers ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.pos_products ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.pos_settings ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.pos_users ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.product_categories ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.product_images ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.products ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.purchase_order_lines ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.purchase_orders ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.purchase_receipt_lines ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.purchase_receipts ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.purchase_revisions ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.rate_limit_buckets ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.sale_items ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.sale_payment_changes ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.sale_payments ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.sale_pickups ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.sale_revisions ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.sales ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.salesman_adjustments ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.salesman_customers ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.salesman_item_costs ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.salesman_items ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.salesman_payments ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.salesman_sales ENABLE ROW LEVEL SECURITY;

CREATE POLICY service_role_full_access_bulk_order_lines ON public.bulk_order_lines TO service_role USING (true) WITH CHECK (true);

CREATE POLICY service_role_full_access_bulk_order_payments ON public.bulk_order_payments TO service_role USING (true) WITH CHECK (true);

CREATE POLICY service_role_full_access_bulk_order_takes ON public.bulk_order_takes TO service_role USING (true) WITH CHECK (true);

CREATE POLICY service_role_full_access_bulk_orders ON public.bulk_orders TO service_role USING (true) WITH CHECK (true);

CREATE POLICY service_role_full_access_sale_pickups ON public.sale_pickups TO service_role USING (true) WITH CHECK (true);

CREATE POLICY service_role_full_access_shop_profile ON public.shop_profile TO service_role USING (true) WITH CHECK (true);

ALTER TABLE public.shifts ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.shop_profile ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.stock_movements ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.stock_operations ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.stocktake_lines ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.store_inventory ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.stores ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.suppliers ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.sync_mirror ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.users ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.void_requests ENABLE ROW LEVEL SECURITY;

ALTER TABLE public.workers_pay_entries ENABLE ROW LEVEL SECURITY;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_event_trigger WHERE evtname = 'ensure_rls') THEN
    CREATE EVENT TRIGGER ensure_rls ON ddl_command_end
      WHEN TAG IN ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO')
      EXECUTE FUNCTION public.rls_auto_enable();
  END IF;
END $$;

-- When the shop started to count profit.
INSERT INTO public.pos_cost_tracking DEFAULT VALUES;

REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC, anon, authenticated;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC, anon, authenticated;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA public FROM PUBLIC, anon, authenticated;
REVOKE CREATE ON SCHEMA public FROM PUBLIC, anon, authenticated;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
REVOKE DELETE, TRUNCATE, REFERENCES, TRIGGER, MAINTAIN ON public.pos_cost_tracking FROM postgres;

-- Steps of a checked function; nobody calls them on their own.
REVOKE ALL ON FUNCTION
  public.pos_refund_for_void,
  public.pos_account_refund,
  public.pos_bulk_order_refund,
  public.pos_sale_edit_apply_base,
  public.pos_pickup_cancel_core,
  public.pos_open_shift_unchecked,
  public.pos_close_shift_unchecked,
  public.pos_create_sale_unchecked,
  public.pos_swap_collect_later_base,
  public.pos_add_cash_movement_unchecked,
  public.pos_cancel_sale_picklists,
  public.pos_purchase_edit_base
FROM service_role;

RESET search_path;
RESET check_function_bodies;
