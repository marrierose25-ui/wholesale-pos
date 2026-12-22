-- ===========================================================================
-- Round 5: fixes and features from the Round 5 spec.
-- ===========================================================================

-- === ROUND5: A4 purchase edit drift self-check ===
CREATE OR REPLACE FUNCTION public.pos_purchase_edit_core(
  p_customer uuid,
  p_user     text,
  p_payload  jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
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

  -- Round 5 A4: capture on-hand for every touched store+product BEFORE the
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

  -- H-e: stock self-check (Round 5 A4). Only verify what this edit did —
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
  -- (H1) and the audit row — the caller (sync apply / pos-api) commits the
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

  -- H1: entry 'PURCHASE_EDIT', amount = newSum - oldSum (none if 0).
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
$function$;

REVOKE ALL ON FUNCTION public.pos_purchase_edit_core(uuid, text, jsonb)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_purchase_edit_core(uuid, text, jsonb)
  TO "service_role", "postgres";


-- === ROUND5: A14 reporting totals (sales + faktur once, payments, trend, product summary) ===

CREATE OR REPLACE FUNCTION public.pos_sales_totals (
  p_customer uuid,
  p_start    timestamp with time zone,
  p_end      timestamp with time zone
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
DECLARE res jsonb;
  v_bulk_revenue bigint := 0;
  v_bulk_count   bigint := 0;
  v_bulk_cash    bigint := 0;
  v_bulk_bank    bigint := 0;
BEGIN
  SELECT jsonb_build_object(
    -- A11: the header total is the revenue, whatever tender mix it
    -- carries (credit included).
    'revenue', COALESCE(sum(CASE WHEN status = 'COMPLETED'
      THEN total_minor_units ELSE 0 END), 0),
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
  -- Round 5 A14: checked bulk orders in the range add their items total to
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

  -- Faktur payments made in the range add to the cash/bank collected tiles.
  SELECT COALESCE(SUM(CASE WHEN p.kind = 'PAYMENT'
                           THEN p.amount_minor_units
                           ELSE -p.amount_minor_units END), 0)
    INTO v_bulk_cash
  FROM public.bulk_order_payments p
  JOIN public.bulk_orders o
    ON o.customer_id = p.customer_id AND o.id = p.order_id
  WHERE p.customer_id = p_customer AND p.method = 'CASH'
    AND NOT public.pos_is_demo(p_customer, o.created_by)
    AND (p_start IS NULL OR p.created_at >= p_start)
    AND (p_end IS NULL OR p.created_at < p_end);
  SELECT COALESCE(SUM(CASE WHEN p.kind = 'PAYMENT'
                           THEN p.amount_minor_units
                           ELSE -p.amount_minor_units END), 0)
    INTO v_bulk_bank
  FROM public.bulk_order_payments p
  JOIN public.bulk_orders o
    ON o.customer_id = p.customer_id AND o.id = p.order_id
  WHERE p.customer_id = p_customer AND p.method = 'BANK'
    AND NOT public.pos_is_demo(p_customer, o.created_by)
    AND (p_start IS NULL OR p.created_at >= p_start)
    AND (p_end IS NULL OR p.created_at < p_end);

  res := jsonb_set(jsonb_set(jsonb_set(jsonb_set(res, '{revenue}',
           to_jsonb((res->>'revenue')::bigint + v_bulk_revenue)),
         '{sales_count}',
           to_jsonb((res->>'sales_count')::bigint + v_bulk_count)),
         '{cash_revenue}',
           to_jsonb((res->>'cash_revenue')::bigint + v_bulk_cash)),
         '{bank_revenue}',
           to_jsonb((res->>'bank_revenue')::bigint + v_bulk_bank));
  RETURN res;
END;
$function$;

CREATE OR REPLACE FUNCTION public.pos_revenue_trend (
  p_customer uuid,
  p_start    timestamp with time zone,
  p_end      timestamp with time zone
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
DECLARE res jsonb;
BEGIN
  SELECT COALESCE(jsonb_agg(t ORDER BY t.day), '[]'::jsonb) INTO res FROM (
    SELECT u.day AS day,
           sum(u.count)::int AS count,
           sum(u.total)::bigint AS total
    FROM (
      SELECT ((s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date)::text AS day,
             count(*)::int AS count,
             COALESCE(sum(s.total_minor_units), 0)::bigint AS total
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
$function$;

CREATE OR REPLACE FUNCTION public.pos_product_summary (
  p_customer uuid,
  p_start    timestamp with time zone,
  p_end      timestamp with time zone
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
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
             END AS qty,
             it.line_total_minor_units AS revenue,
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
$function$;

REVOKE ALL ON FUNCTION public.pos_sales_totals(uuid, timestamp with time zone, timestamp with time zone) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_sales_totals(uuid, timestamp with time zone, timestamp with time zone) TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_revenue_trend(uuid, timestamp with time zone, timestamp with time zone) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_revenue_trend(uuid, timestamp with time zone, timestamp with time zone) TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_product_summary(uuid, timestamp with time zone, timestamp with time zone) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_product_summary(uuid, timestamp with time zone, timestamp with time zone) TO "service_role", "postgres";


-- === ROUND5: B1 Berari seed ===
INSERT INTO public.pos_customers (customer_id, id, name, created_at, updated_at)
SELECT c.id, 'walk-in', 'Berari', now(), now()
  FROM public.customers c
ON CONFLICT (customer_id, id) DO NOTHING;

UPDATE public.pos_customers
   SET name = 'Berari', phone = NULL, deleted_at = NULL, updated_at = now()
 WHERE id = 'walk-in'
   AND (name IS DISTINCT FROM 'Berari' OR phone IS NOT NULL
        OR deleted_at IS NOT NULL);


-- === ROUND5: C3 faktur cities ===
CREATE TABLE IF NOT EXISTS public.faktur_cities (
  customer_id uuid NOT NULL REFERENCES public.customers(id),
  id text NOT NULL,
  name text NOT NULL,
  created_by text NOT NULL,
  created_at timestamptz NOT NULL,
  updated_at timestamptz NOT NULL,
  deleted_at timestamptz,
  received_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (customer_id, id)
);
CREATE UNIQUE INDEX IF NOT EXISTS faktur_cities_live_name
  ON public.faktur_cities (customer_id, lower(name)) WHERE deleted_at IS NULL;
ALTER TABLE public.faktur_cities ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER touch_received_at
  BEFORE UPDATE ON public.faktur_cities
  FOR EACH ROW
  EXECUTE FUNCTION public.pos_touch_received_at();
GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE "public"."faktur_cities" TO "service_role";
REVOKE ALL ON TABLE "public"."faktur_cities" FROM "postgres";
GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE "public"."faktur_cities" TO "postgres";
REVOKE ALL ON TABLE "public"."faktur_cities" FROM "anon", "authenticated";
ALTER TABLE public.bulk_customers ADD COLUMN IF NOT EXISTS city_id text;


-- === ROUND5: C4-server-table bulk_order_takes nullable stock_operation_id + LATER ===
ALTER TABLE public.bulk_order_takes ALTER COLUMN stock_operation_id DROP NOT NULL;
ALTER TABLE public.bulk_order_takes DROP CONSTRAINT IF EXISTS bulk_order_takes_kind_check;
ALTER TABLE public.bulk_order_takes
  ADD CONSTRAINT bulk_order_takes_kind_check
  CHECK (kind IN ('TAKE', 'RETURN', 'LATER'));


-- === ROUND5: C4-reserve-core, C4-reserve-web, C4-take-core ===
-- C4-reserve-core: sync path for the reserve operation built on the device.
CREATE OR REPLACE FUNCTION public.pos_bulk_order_reserve_core(
  p_customer uuid,
  p_actor    text,
  p_payload  jsonb
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_so       jsonb := p_payload->'stock_operation';
  v_order_id text := p_payload->>'order_id';
  v_mv       jsonb;
  v_mv_count int := 0;
  v_order    public.bulk_orders%ROWTYPE;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_actor, 'bulk_orders');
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
$function$;

REVOKE ALL ON FUNCTION public.pos_bulk_order_reserve_core(uuid, text, jsonb)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_reserve_core(uuid, text, jsonb)
  TO "service_role", "postgres";

-- C4-reserve-web: per-product reserved smallest-unit map for one faktur.
CREATE OR REPLACE FUNCTION public.pos_bulk_order_reserved(
  p_customer  uuid,
  p_order_id  text
)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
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

REVOKE ALL ON FUNCTION public.pos_bulk_order_reserved(uuid, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_reserved(uuid, text)
  TO "service_role", "postgres";

-- C4-reserve-web: post the reserve delta for a web save/cancel.
CREATE OR REPLACE FUNCTION public.pos_bulk_order_reserve_web(
  p_customer uuid,
  p_actor    text,
  p_order_id text,
  p_before   jsonb
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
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
$function$;

REVOKE ALL ON FUNCTION public.pos_bulk_order_reserve_web(uuid, text, text, jsonb)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_reserve_web(uuid, text, text, jsonb)
  TO "service_role", "postgres";

-- C4/C9: LATER rows are not takes (matches BulkOrderMath.taken).
CREATE OR REPLACE FUNCTION public.pos_bulk_order_line_taken(
  p_customer uuid,
  p_line_id  text
)
RETURNS bigint
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(SUM(CASE t.kind
                      WHEN 'TAKE' THEN t.quantity_milliunits
                      WHEN 'RETURN' THEN -t.quantity_milliunits
                      ELSE 0 END), 0)::bigint
  FROM public.bulk_order_takes t
  WHERE t.customer_id = p_customer AND t.line_id = p_line_id;
$$;

REVOKE ALL ON FUNCTION public.pos_bulk_order_line_taken(uuid, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_line_taken(uuid, text)
  TO "service_role", "postgres";

-- C4-take-core: takes/returns/LATER move no stock (M3, M9); workers' pay
-- note uses the Round 5 A7 faktur format ('F-00012 · item qty').
CREATE OR REPLACE FUNCTION public.pos_bulk_order_take_core(
  p_customer uuid,
  p_actor    text,
  p_payload  jsonb
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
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
  IF v_order.status <> 'OPEN' THEN
    RAISE EXCEPTION 'Faktur is not open.';
  END IF;

  v_active := v_line.quantity_milliunits - v_line.cancelled_milliunits;
  v_taken := public.pos_bulk_order_line_taken(p_customer, v_line_id);
  v_untaken := v_active - v_taken;

  IF v_kind = 'TAKE' THEN
    IF NOT v_owner THEN
      PERFORM public.pos_require_feature(
        p_customer, p_actor, 'bulk_orders_take');
    END IF;
    IF v_order.released_at IS NULL AND NOT EXISTS (
      SELECT 1 FROM public.bulk_order_takes t
       WHERE t.customer_id = p_customer AND t.line_id = v_line_id
         AND t.kind = 'LATER') THEN
      RAISE EXCEPTION 'Faktur is not released.';
    END IF;
    IF v_qty > v_untaken THEN
      RAISE EXCEPTION 'Take exceeds the untaken quantity.';
    END IF;
  ELSIF v_kind = 'LATER' THEN
    IF NOT v_owner THEN
      PERFORM public.pos_require_feature(
        p_customer, p_actor, 'bulk_orders_take');
    END IF;
    IF v_order.released_at IS NULL THEN
      RAISE EXCEPTION 'Faktur is not released.';
    END IF;
    IF v_qty <> v_untaken OR v_qty <= 0 THEN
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

  -- H1: one BULK_LOAD / BULK_RETURN entry per TAKE/RETURN, deterministic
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
$function$;

REVOKE ALL ON FUNCTION public.pos_bulk_order_take_core(uuid, text, jsonb)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_take_core(uuid, text, jsonb)
  TO "service_role", "postgres";


-- === ROUND5: C5-save-create, C5-save-edit, C5-save-web-reserve, C5-cancel-lines ===
CREATE OR REPLACE FUNCTION public.pos_bulk_order_save_core(
  p_customer    uuid,
  p_actor       text,
  p_payload     jsonb,
  p_from_sync   boolean DEFAULT false
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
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
    -- Round 5 C5 CREATE: feature-gated; checked_at is ALWAYS stamped at
    -- create (M2). Released/cancelled on create stay owner-only.
    PERFORM public.pos_require_feature(p_customer, p_actor, 'bulk_orders');
    IF v_status <> 'OPEN'
       OR v_released_at IS NOT NULL OR v_cancelled_at IS NOT NULL THEN
      IF NOT v_owner THEN
        RAISE EXCEPTION 'Only the owner can create a released or cancelled faktur.';
      END IF;
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.pos_customers pc
      WHERE pc.customer_id = p_customer AND pc.id = v_pos_customer
        AND pc.deleted_at IS NULL) THEN
      RAISE EXCEPTION 'Faktur customer has not landed.';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.bulk_customers bc
      WHERE bc.customer_id = p_customer
        AND bc.pos_customer_id = v_pos_customer
        AND bc.deleted_at IS NULL) THEN
      RAISE EXCEPTION 'This customer is not on the faktur list.';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.stores st
      WHERE st.customer_id = p_customer AND st.id = v_store
        AND st.deleted_at IS NULL) THEN
      RAISE EXCEPTION 'Faktur store has not landed.';
    END IF;
    INSERT INTO public.bulk_orders (
      customer_id, id, pos_customer_id, order_no, store_id, status, note,
      created_by, created_at, updated_at,
      checked_at, checked_by, released_at, released_by,
      paid_step_at, paid_step_by,
      cancelled_at, cancelled_by, received_at)
    VALUES (
      p_customer, v_id, v_pos_customer, NULL, v_store, v_status, v_note,
      p_actor, v_created_at, v_updated_at,
      COALESCE(v_checked_at, v_created_at), COALESCE(v_checked_by, p_actor),
      v_released_at, v_released_by,
      v_paid_step_at, v_paid_step_by,
      v_cancelled_at, v_cancelled_by, now());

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
        -- M10: nobody types a price at create, owner included.
        public.pos_bulk_line_price(p_customer, v_pos_customer,
          v_line->>'product_id', v_line->>'unit_label',
          COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000)),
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
    RETURN;
  END IF;

  -- EDIT (Round 5 C5): only a released faktur or a state transition is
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
    IF v_state_change OR v_existing.released_at IS NOT NULL THEN
      RAISE EXCEPTION 'Only the owner can change a released faktur.';
    END IF;
    PERFORM public.pos_require_feature(p_customer, p_actor, 'bulk_orders');
  END IF;

  IF v_existing.store_id IS DISTINCT FROM v_store THEN
    RAISE EXCEPTION 'The store cannot change after the faktur is created.';
  END IF;

  UPDATE public.bulk_orders SET
    pos_customer_id = v_pos_customer,
    store_id = v_store,
    status = v_status,
    note = v_note,
    updated_at = v_updated_at,
    checked_at = COALESCE(v_existing.checked_at, v_checked_at, v_created_at),
    checked_by = COALESCE(v_existing.checked_by, v_checked_by, p_actor),
    released_at = v_released_at,
    released_by = v_released_by,
    paid_step_at = COALESCE(v_existing.paid_step_at, v_paid_step_at),
    paid_step_by = COALESCE(v_existing.paid_step_by, v_paid_step_by),
    cancelled_at = v_cancelled_at,
    cancelled_by = v_cancelled_by
  WHERE customer_id = p_customer AND id = v_id;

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
        CASE WHEN v_owner
             THEN COALESCE((v_line->>'unit_price_minor_units')::bigint, 0)
             ELSE public.pos_bulk_line_price(p_customer, v_pos_customer,
                  v_line->>'product_id', v_line->>'unit_label',
                  COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000))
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
    IF v_qty < v_taken + v_cancel THEN
      RAISE EXCEPTION 'Line quantity cannot be below taken plus cancelled.';
    END IF;
    IF v_deleted IS NOT NULL AND v_taken <> 0 THEN
      RAISE EXCEPTION 'A line with taken goods cannot be deleted; cancel it instead.';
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
      unit_price_minor_units = CASE WHEN v_owner
        THEN COALESCE((v_line->>'unit_price_minor_units')::bigint,
                      v_lrow.unit_price_minor_units)
        WHEN v_lrow.product_id = v_line->>'product_id'
             AND v_lrow.unit_label IS NOT DISTINCT FROM
                 NULLIF(v_line->>'unit_label', '')
             AND v_lrow.unit_factor_milliunits = COALESCE(
                   (v_line->>'unit_factor_milliunits')::bigint,
                   v_lrow.unit_factor_milliunits)
          THEN v_lrow.unit_price_minor_units
        ELSE public.pos_bulk_line_price(p_customer, v_pos_customer,
             v_line->>'product_id', v_line->>'unit_label',
             COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000))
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
      IF v_taken <> 0 THEN
        RAISE EXCEPTION 'A line with taken goods cannot be deleted; cancel it instead.';
      END IF;
      UPDATE public.bulk_order_lines
      SET deleted_at = now(), updated_at = now()
      WHERE customer_id = p_customer AND id = v_lrow.id;
    END IF;
  END LOOP;

  -- Round 5: a faktur is checked at create; uncheck refunds first and
  -- clears the cost snapshot.
  IF v_existing.checked_at IS NOT NULL AND v_checked_at IS NULL THEN
    v_totals := public.pos_bulk_order_totals(p_customer, v_id);
    IF (v_totals->>'items_paid')::bigint <> 0
       OR (v_totals->>'workers_paid')::bigint <> 0 THEN
      RAISE EXCEPTION 'Refund the payments before unchecking.';
    END IF;
    UPDATE public.bulk_order_lines l SET
      unit_cost_mm = NULL, updated_at = now()
    WHERE l.customer_id = p_customer AND l.order_id = v_id
      AND l.deleted_at IS NULL;
  END IF;

  IF NOT p_from_sync THEN
    v_totals := public.pos_bulk_order_totals(p_customer, v_id);
    v_refund := (v_totals->>'items_refund')::bigint
              + (v_totals->>'workers_refund')::bigint;
    IF v_refund > 0 THEN
      v_refund_method := upper(COALESCE(p_payload->>'refund_method', ''));
      IF NOT v_owner THEN
        RAISE EXCEPTION 'Only the owner can refund a faktur.';
      END IF;
      IF v_refund_method NOT IN ('CASH', 'BANK') THEN
        RAISE EXCEPTION 'Refund needed: %', v_refund;
      END IF;
      v_shift_id := NULL;
      IF v_refund_method = 'CASH' THEN
        SELECT sh.id INTO v_shift_id FROM public.shifts sh
        WHERE sh.customer_id = p_customer AND sh.cashier_id = p_actor
          AND sh.status = 'OPEN'
        LIMIT 1;
        IF v_shift_id IS NULL THEN
          RAISE EXCEPTION 'Open a shift first: the refund leaves the drawer.';
        END IF;
      END IF;
      INSERT INTO public.bulk_order_payments (
        customer_id, id, order_id, kind, method, amount_minor_units,
        items_part_minor_units, workers_part_minor_units, shift_id,
        created_by, created_at, received_at)
      VALUES (
        p_customer, gen_random_uuid()::text, v_id, 'REFUND', v_refund_method,
        v_refund,
        (v_totals->>'items_refund')::bigint,
        (v_totals->>'workers_refund')::bigint,
        v_shift_id, p_actor, now(), now());
    END IF;
    PERFORM public.pos_bulk_order_reserve_web(
      p_customer, p_actor, v_id, v_before);
  END IF;
END;
$function$;

REVOKE ALL ON FUNCTION public.pos_bulk_order_save_core(uuid, text, jsonb, boolean)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_save_core(uuid, text, jsonb, boolean)
  TO "service_role", "postgres";

CREATE OR REPLACE FUNCTION public.pos_bulk_order_cancel_lines(
  p_customer       uuid,
  p_actor          text,
  p_order_id       text,
  p_lines          jsonb,
  p_refund_method  text DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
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
  v_workers_ref bigint;
  v_refund     bigint;
  v_shift_id   text;
  v_before     jsonb;
BEGIN
  IF NOT public.pos_bulk_order_is_owner(p_customer, p_actor) THEN
    RAISE EXCEPTION 'Only an active owner can do this.';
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
  v_items_ref := (v_totals->>'items_refund')::bigint;
  v_workers_ref := (v_totals->>'workers_refund')::bigint;
  v_refund := v_items_ref + v_workers_ref;
  IF v_refund > 0 THEN
    IF p_refund_method IS NULL
       OR upper(p_refund_method) NOT IN ('CASH', 'BANK') THEN
      RAISE EXCEPTION 'Refund needed: %', v_refund;
    END IF;
    v_shift_id := NULL;
    IF upper(p_refund_method) = 'CASH' THEN
      SELECT sh.id INTO v_shift_id FROM public.shifts sh
      WHERE sh.customer_id = p_customer AND sh.cashier_id = p_actor
        AND sh.status = 'OPEN'
      LIMIT 1;
      IF v_shift_id IS NULL THEN
        RAISE EXCEPTION 'Open a shift first: the refund leaves the drawer.';
      END IF;
    END IF;
    INSERT INTO public.bulk_order_payments (
      customer_id, id, order_id, kind, method, amount_minor_units,
      items_part_minor_units, workers_part_minor_units, shift_id,
      created_by, created_at, received_at)
    VALUES (
      p_customer, gen_random_uuid()::text, p_order_id, 'REFUND',
      upper(p_refund_method), v_refund, v_items_ref, v_workers_ref,
      v_shift_id, p_actor, now(), now());
  END IF;
  PERFORM public.pos_bulk_order_reserve_web(
    p_customer, p_actor, p_order_id, v_before);
END;
$function$;

REVOKE ALL ON FUNCTION public.pos_bulk_order_cancel_lines(uuid, text, text, jsonb, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_cancel_lines(uuid, text, text, jsonb, text)
  TO "service_role", "postgres";


-- === ROUND5: C6 release does not need payment ===
-- Round 5 C6 (M8): the Round 3 release guard required checked + paid.
-- Creating a faktur now stamps checked_at and release no longer needs the
-- Paid step, so the old guard is removed.
DROP TRIGGER IF EXISTS pos_round3_bulk_release_guard ON public.bulk_orders;

CREATE OR REPLACE FUNCTION public.pos_bulk_order_release(
  p_customer uuid, p_actor text, p_order_id text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_payload jsonb;
BEGIN
  IF NOT public.pos_bulk_order_is_owner(p_customer, p_actor) THEN
    RAISE EXCEPTION 'Only an active owner can do this.';
  END IF;
  v_payload := public.pos_bulk_order_payload(p_customer, p_order_id);
  IF v_payload IS NULL THEN
    RAISE EXCEPTION 'Faktur not found.';
  END IF;
  -- Round 5 C6 (M8): release does not need the Paid step.
  v_payload := jsonb_set(
    jsonb_set(v_payload, '{bulk_order,released_at}', to_jsonb(now())),
    '{bulk_order,released_by}', to_jsonb(p_actor));
  PERFORM public.pos_bulk_order_save_core(
    p_customer, p_actor, v_payload, false);
END;
$function$;

REVOKE ALL ON FUNCTION public.pos_bulk_order_release(uuid, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_release(uuid, text, text)
  TO "service_role", "postgres";


-- === ROUND5: C7-pay-core, C7-server pos_faktur_pay ===
ALTER TABLE public.bulk_order_payments ADD COLUMN IF NOT EXISTS group_id text;

CREATE OR REPLACE FUNCTION public.pos_bulk_order_pay_core(
  p_customer uuid,
  p_actor    text,
  p_payload  jsonb
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_pay        jsonb := p_payload->'bulk_order_payment';
  v_id         text;
  v_order_id   text;
  v_kind       text;
  v_method     text;
  v_amount     bigint;
  v_items_part bigint;
  v_workers_part bigint;
  v_shift_id   text;
  v_created_at timestamptz;
  v_order      public.bulk_orders%ROWTYPE;
  v_totals     jsonb;
  v_items_bal  bigint;
  v_workers_bal bigint;
  v_exp_items  bigint;
  v_exp_workers bigint;
  v_inserted   int;
BEGIN
  IF v_pay IS NULL OR jsonb_typeof(v_pay) <> 'object' THEN
    RAISE EXCEPTION 'Faktur payment payload is missing.';
  END IF;
  IF NOT public.pos_bulk_order_is_owner(p_customer, p_actor) THEN
    RAISE EXCEPTION 'Only an active owner can do this.';
  END IF;
  v_id := v_pay->>'id';
  v_order_id := v_pay->>'order_id';
  v_kind := upper(COALESCE(v_pay->>'kind', ''));
  v_method := upper(COALESCE(v_pay->>'method', ''));
  v_amount := COALESCE((v_pay->>'amount_minor_units')::bigint, 0);
  v_items_part := COALESCE((v_pay->>'items_part_minor_units')::bigint, 0);
  v_workers_part := COALESCE((v_pay->>'workers_part_minor_units')::bigint, 0);
  v_shift_id := NULLIF(v_pay->>'shift_id', '');
  IF v_id IS NULL OR v_order_id IS NULL OR v_amount <= 0 THEN
    RAISE EXCEPTION 'Faktur payment payload is incomplete.';
  END IF;
  IF v_kind NOT IN ('PAYMENT', 'REFUND')
     OR v_method NOT IN ('CASH', 'BANK') THEN
    RAISE EXCEPTION 'Faktur payment kind or method is invalid.';
  END IF;
  IF v_items_part + v_workers_part <> v_amount THEN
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

  v_totals := public.pos_bulk_order_totals(p_customer, v_order_id);

  IF v_kind = 'PAYMENT' THEN
    v_items_bal := (v_totals->>'items_total')::bigint
                 - (v_totals->>'items_paid')::bigint;
    v_workers_bal := (v_totals->>'workers_total')::bigint
                   - (v_totals->>'workers_paid')::bigint;
    v_exp_items := LEAST(v_amount, GREATEST(v_items_bal, 0));
    v_exp_workers := v_amount - v_exp_items;
    IF v_exp_workers > GREATEST(v_workers_bal, 0) THEN
      RAISE EXCEPTION 'More than the order''s balance.';
    END IF;
    IF v_items_part <> v_exp_items OR v_workers_part <> v_exp_workers THEN
      RAISE EXCEPTION 'Faktur payment allocation mismatch.';
    END IF;
  ELSE
    IF v_items_part > (v_totals->>'items_refund')::bigint
       OR v_workers_part > (v_totals->>'workers_refund')::bigint THEN
      RAISE EXCEPTION 'Refund exceeds the amount owed on the faktur.';
    END IF;
  END IF;

  IF v_method = 'CASH' THEN
    IF v_shift_id IS NULL OR NOT EXISTS (
      SELECT 1 FROM public.shifts sh
      WHERE sh.customer_id = p_customer AND sh.id = v_shift_id
        AND sh.status = 'OPEN' AND sh.cashier_id = p_actor) THEN
      RAISE EXCEPTION 'Cash faktur payments need an open shift.';
    END IF;
  END IF;

  INSERT INTO public.bulk_order_payments (
    customer_id, id, order_id, kind, method, amount_minor_units,
    items_part_minor_units, workers_part_minor_units, shift_id,
    group_id, created_by, created_at, received_at)
  VALUES (
    p_customer, v_id, v_order_id, v_kind, v_method, v_amount,
    v_items_part, v_workers_part, v_shift_id,
    NULLIF(v_pay->>'group_id', ''),
    p_actor, v_created_at, now())
  ON CONFLICT (customer_id, id) DO NOTHING;
  GET DIAGNOSTICS v_inserted = ROW_COUNT;
  IF v_inserted = 0 THEN
    RETURN; -- replay
  END IF;
END;
$function$;

REVOKE ALL ON FUNCTION public.pos_bulk_order_pay_core(uuid, text, jsonb)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_pay_core(uuid, text, jsonb)
  TO "service_role", "postgres";

-- Round 5 C7: one cash+bank payment split across the customer's open
-- fakturs oldest first, all rows sharing one group id.
CREATE OR REPLACE FUNCTION public.pos_faktur_pay(
  p_customer       uuid,
  p_actor          text,
  p_pos_customer_id text,
  p_up_to_order_id text,
  p_cash           bigint,
  p_bank           bigint,
  p_full           boolean,
  p_shift_id       text,
  p_group_id       text
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_payment    bigint := COALESCE(p_cash, 0) + COALESCE(p_bank, 0);
  v_due_total  bigint := 0;
  v_remaining  bigint;
  v_cash_left  bigint := COALESCE(p_cash, 0);
  v_bank_left  bigint := COALESCE(p_bank, 0);
  v_group_id   text := COALESCE(NULLIF(p_group_id, ''), gen_random_uuid()::text);
  v_up_to      public.bulk_orders%ROWTYPE;
  v_order      public.bulk_orders%ROWTYPE;
  v_totals     jsonb;
  v_balance    bigint;
  v_take       bigint;
  v_cash_part  bigint;
  v_bank_part  bigint;
  v_items_bal  bigint;
  v_workers_bal bigint;
  v_exp_items  bigint;
  v_exp_workers bigint;
BEGIN
  IF NOT public.pos_bulk_order_is_owner(p_customer, p_actor) THEN
    RAISE EXCEPTION 'Only an active owner can do this.';
  END IF;
  IF COALESCE(p_cash, 0) < 0 OR COALESCE(p_bank, 0) < 0
     OR v_payment <= 0 THEN
    RAISE EXCEPTION 'Enter an amount.';
  END IF;
  IF p_up_to_order_id IS NOT NULL THEN
    SELECT * INTO v_up_to
      FROM public.bulk_orders
      WHERE customer_id = p_customer AND id = p_up_to_order_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Faktur not found.';
    END IF;
  END IF;

  v_remaining := v_payment;
  FOR v_order IN
    SELECT * FROM public.bulk_orders
     WHERE customer_id = p_customer
       AND pos_customer_id = p_pos_customer_id
       AND status = 'OPEN' AND cancelled_at IS NULL
     ORDER BY created_at, id
     FOR UPDATE
  LOOP
    v_totals := public.pos_bulk_order_totals(p_customer, v_order.id);
    v_balance := (v_totals->>'items_balance')::bigint
               + (v_totals->>'workers_balance')::bigint;
    IF v_balance <= 0 THEN CONTINUE; END IF;
    IF p_up_to_order_id IS NOT NULL AND (
         v_order.created_at > v_up_to.created_at
         OR (v_order.created_at = v_up_to.created_at
             AND v_order.id > v_up_to.id)) THEN
      CONTINUE;
    END IF;
    v_due_total := v_due_total + v_balance;
  END LOOP;

  IF v_payment > v_due_total THEN
    RAISE EXCEPTION 'That is more than % owed.', v_due_total;
  END IF;
  IF COALESCE(p_full, false) AND v_payment <> v_due_total THEN
    RAISE EXCEPTION 'Full payment must be exactly %.', v_due_total;
  END IF;

  FOR v_order IN
    SELECT * FROM public.bulk_orders
     WHERE customer_id = p_customer
       AND pos_customer_id = p_pos_customer_id
       AND status = 'OPEN' AND cancelled_at IS NULL
     ORDER BY created_at, id
     FOR UPDATE
  LOOP
    EXIT WHEN v_remaining <= 0;
    v_totals := public.pos_bulk_order_totals(p_customer, v_order.id);
    v_balance := (v_totals->>'items_balance')::bigint
               + (v_totals->>'workers_balance')::bigint;
    IF v_balance <= 0 THEN CONTINUE; END IF;
    IF p_up_to_order_id IS NOT NULL AND (
         v_order.created_at > v_up_to.created_at
         OR (v_order.created_at = v_up_to.created_at
             AND v_order.id > v_up_to.id)) THEN
      CONTINUE;
    END IF;
    v_take := LEAST(v_remaining, v_balance);
    v_remaining := v_remaining - v_take;
    v_cash_part := LEAST(v_take, v_cash_left);
    v_cash_left := v_cash_left - v_cash_part;
    v_bank_part := v_take - v_cash_part;
    v_bank_left := v_bank_left - v_bank_part;

    v_items_bal := (v_totals->>'items_total')::bigint
                 - (v_totals->>'items_paid')::bigint;
    v_workers_bal := (v_totals->>'workers_total')::bigint
                   - (v_totals->>'workers_paid')::bigint;

    IF v_cash_part > 0 THEN
      v_exp_items := LEAST(v_cash_part, GREATEST(v_items_bal, 0));
      v_exp_workers := v_cash_part - v_exp_items;
      PERFORM public.pos_bulk_order_pay_core(
        p_customer, p_actor, jsonb_build_object(
          'bulk_order_payment', jsonb_build_object(
            'id', gen_random_uuid()::text,
            'order_id', v_order.id,
            'kind', 'PAYMENT', 'method', 'CASH',
            'amount_minor_units', v_cash_part,
            'items_part_minor_units', v_exp_items,
            'workers_part_minor_units', v_exp_workers,
            'shift_id', NULLIF(p_shift_id, ''),
            'group_id', v_group_id,
            'created_by', p_actor, 'created_at', now())));
      v_items_bal := v_items_bal - v_exp_items;
      v_workers_bal := v_workers_bal - v_exp_workers;
    END IF;
    IF v_bank_part > 0 THEN
      v_exp_items := LEAST(v_bank_part, GREATEST(v_items_bal, 0));
      v_exp_workers := v_bank_part - v_exp_items;
      PERFORM public.pos_bulk_order_pay_core(
        p_customer, p_actor, jsonb_build_object(
          'bulk_order_payment', jsonb_build_object(
            'id', gen_random_uuid()::text,
            'order_id', v_order.id,
            'kind', 'PAYMENT', 'method', 'BANK',
            'amount_minor_units', v_bank_part,
            'items_part_minor_units', v_exp_items,
            'workers_part_minor_units', v_exp_workers,
            'shift_id', NULLIF(p_shift_id, ''),
            'group_id', v_group_id,
            'created_by', p_actor, 'created_at', now())));
    END IF;
  END LOOP;
  RETURN v_group_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.pos_faktur_pay(uuid, text, text, text, bigint, bigint, boolean, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_faktur_pay(uuid, text, text, text, bigint, bigint, boolean, text, text)
  TO "service_role", "postgres";

-- pos_bulk_order_json lists payment columns explicitly; carry group_id so
-- the cloud repository sees the same receipt grouping as native.
CREATE OR REPLACE FUNCTION public.pos_bulk_order_json(
  p_customer uuid,
  p_order_id text
)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT jsonb_build_object(
    'id', o.id,
    'order_no', o.order_no,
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
    'cancelled_by', o.cancelled_by,
    'customer_name', cu.name,
    'customer_phone', cu.phone,
    'lines', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', l.id, 'order_id', l.order_id, 'line_no', l.line_no,
        'product_id', l.product_id,
        'product_name_snapshot', l.product_name_snapshot,
        'unit_label', l.unit_label,
        'unit_factor_milliunits', l.unit_factor_milliunits,
        'quantity_milliunits', l.quantity_milliunits,
        'list_price_minor_units', l.list_price_minor_units,
        'unit_price_minor_units', l.unit_price_minor_units,
        'workers_price_minor_units', l.workers_price_minor_units,
        'unit_cost_mm', l.unit_cost_mm,
        'cancelled_milliunits', l.cancelled_milliunits,
        'created_at', l.created_at, 'updated_at', l.updated_at,
        'deleted_at', l.deleted_at)
        ORDER BY l.line_no, l.id)
      FROM public.bulk_order_lines l
      WHERE l.customer_id = o.customer_id AND l.order_id = o.id), '[]'::jsonb),
    'takes', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', t.id, 'order_id', t.order_id, 'line_id', t.line_id,
        'kind', t.kind, 'quantity_milliunits', t.quantity_milliunits,
        'stock_operation_id', t.stock_operation_id,
        'created_by_name', (SELECT u.username FROM public.pos_users u
          WHERE u.customer_id = t.customer_id AND u.id = t.created_by),
        'created_by', t.created_by, 'created_at', t.created_at)
        ORDER BY t.created_at, t.id)
      FROM public.bulk_order_takes t
      WHERE t.customer_id = o.customer_id AND t.order_id = o.id), '[]'::jsonb),
    'payments', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', p.id, 'order_id', p.order_id, 'kind', p.kind,
        'method', p.method, 'amount_minor_units', p.amount_minor_units,
        'items_part_minor_units', p.items_part_minor_units,
        'workers_part_minor_units', p.workers_part_minor_units,
        'shift_id', p.shift_id, 'group_id', p.group_id,
        'created_by', p.created_by, 'created_at', p.created_at)
        ORDER BY p.created_at, p.id)
      FROM public.bulk_order_payments p
      WHERE p.customer_id = o.customer_id AND p.order_id = o.id), '[]'::jsonb),
    'totals', public.pos_bulk_order_totals(p_customer, p_order_id))
  FROM public.bulk_orders o
  LEFT JOIN public.pos_customers cu
    ON cu.customer_id = o.customer_id AND cu.id = o.pos_customer_id
  WHERE o.customer_id = p_customer AND o.id = p_order_id;
$$;


-- === ROUND5: SYNC pos_sync_apply_inventory_base (all Round 5 branches) ===
CREATE OR REPLACE FUNCTION public.pos_sync_apply_inventory_base(
  p_customer            uuid,
  p_limit               integer,
  p_device_fingerprint  text
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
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
BEGIN
  FOR rec IN
    SELECT entity_type, entity_id, operation, device_id, payload,
           actor_grant_hash, actor_grant_hashes
    FROM public.sync_mirror
    WHERE customer_id = p_customer AND apply_status = 'PENDING'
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
        WHEN 'stock_operation'   THEN 5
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
        -- Round 5 B1: Berari (walk-in) pays in full; never on credit.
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
        IF v_loan > 0 AND s->>'customer_id' = 'walk-in' THEN
          RAISE EXCEPTION 'Berari pays in full. Pick a saved customer to leave money on credit.';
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
        -- BIZ-01: a sale rung up offline belongs to the day the till made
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
        -- R3-B: a finished-sale edit needs no approval. The resolved grant
        -- user is recorded as edited_by data only; the edit itself
        -- recomputes every figure in pos_sale_edit_apply_core, and a
        -- refused edit is a per-entry rejection via the loop's handler.
        PERFORM public.pos_require_any_feature(
          p_customer, v_actor_id, ARRAY['pos', 'history']);
        PERFORM public.pos_sale_edit_apply_core(p_customer, v_actor_id, rec.payload);
      ELSIF rec.entity_type = 'sale_pickup' THEN
        -- F1 append-only collect-later rows. The parent sale and line must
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
        INSERT INTO public.sale_pickups
          (customer_id, id, sale_id, sale_item_id, kind, quantity_milliunits,
           refund_minor_units, refund_method, shift_id, created_by,
           created_at, note, received_at)
        VALUES (
          p_customer,
          rec.entity_id,
          sp->>'sale_id',
          sp->>'sale_item_id',
          upper(sp->>'kind'),
          (sp->>'quantity_milliunits')::bigint,
          COALESCE((sp->>'refund_minor_units')::bigint, 0),
          NULLIF(sp->>'refund_method', ''),
          NULLIF(sp->>'shift_id', ''),
          -- The verified pusher owns the row server-side; the payload's own
          -- created_by is device metadata, not authority.
          v_actor_id,
          COALESCE(NULLIF(sp->>'created_at', '')::timestamptz, now()),
          NULLIF(sp->>'note', ''),
          COALESCE(NULLIF(rec.payload->>'received_at', '')::timestamptz, now()))
        ON CONFLICT (customer_id, id) DO NOTHING;

      ELSIF rec.entity_type = 'bulk_order' THEN
        -- F2 mutable order + lines. Parents (pos customer, store) must have
        -- landed; the core function re-checks every business rule.
        bo := rec.payload->'bulk_order';
        IF bo IS NULL OR jsonb_typeof(bo) <> 'object' THEN
          RAISE EXCEPTION 'Bulk order payload is missing.';
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.pos_customers pc
          WHERE pc.customer_id = p_customer
            AND pc.id = bo->>'customer_id'
            AND pc.deleted_at IS NULL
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
        PERFORM public.pos_bulk_order_save_core(
          p_customer, v_actor_id, rec.payload, true);

      ELSIF rec.entity_type = 'bulk_order_reserve' THEN
        -- Round 5 C4: the reserve operation built at faktur create/edit/cancel.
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
        PERFORM public.pos_bulk_order_reserve_core(
          p_customer, v_actor_id, rec.payload);

      ELSIF rec.entity_type = 'bulk_order_take' THEN
        -- Round 5 C4 (M3): takes/LATER/returns carry NO stock operation.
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
        PERFORM public.pos_bulk_order_take_core(
          p_customer, v_actor_id, rec.payload);

      ELSIF rec.entity_type = 'bulk_order_payment' THEN
        -- F2 payment/refund row. The order (and its shift, for CASH) must
        -- have landed; pay_core recomputes the allocation server-side.
        bp := rec.payload->'bulk_order_payment';
        IF bp IS NULL OR jsonb_typeof(bp) <> 'object' THEN
          RAISE EXCEPTION 'Bulk order payment payload is missing.';
        END IF;
        IF NOT EXISTS (
          SELECT 1 FROM public.bulk_orders o
          WHERE o.customer_id = p_customer AND o.id = bp->>'order_id'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: bulk order has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NULLIF(bp->>'shift_id', '') IS NOT NULL AND NOT EXISTS (
          SELECT 1 FROM public.shifts sh
          WHERE sh.customer_id = p_customer AND sh.id = bp->>'shift_id'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: bulk order shift has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        PERFORM public.pos_bulk_order_pay_core(
          p_customer, v_actor_id, rec.payload);

      ELSIF rec.entity_type = 'shop_profile' THEN
        -- F3 shop print header: mutable, owner-only, newest-wins by updated_at.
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
           logo_base64, updated_at, updated_by, received_at)
        VALUES (
          p_customer, 'shop',
          NULLIF(btrim(COALESCE(sp->>'name', '')), ''),
          NULLIF(btrim(COALESCE(sp->>'phone', '')), ''),
          NULLIF(btrim(COALESCE(sp->>'address', '')), ''),
          NULLIF(btrim(COALESCE(sp->>'tin', '')), ''),
          NULLIF(btrim(COALESCE(sp->>'footer_note', '')), ''),
          NULLIF(btrim(COALESCE(sp->>'logo_base64', '')), ''),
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
          updated_at = EXCLUDED.updated_at,
          updated_by = EXCLUDED.updated_by,
          received_at = EXCLUDED.received_at
        WHERE EXCLUDED.updated_at >= public.shop_profile.updated_at;

      ELSIF rec.entity_type = 'pos_customer' THEN
        -- CR-03: a customer is mutable master data, so the newest payload wins
        -- -- but only when it is genuinely newer, and only for an actor allowed
        -- to use the POS. A replayed older push must never overwrite a newer
        -- edit made on another device; a tie keeps the stored row.
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'pos');
        c := rec.payload->'customer';
        IF c IS NULL OR jsonb_typeof(c) <> 'object' THEN
          RAISE EXCEPTION 'Customer payload is missing.';
        END IF;
        -- Round 5 B1: Berari can never be removed.
        IF rec.entity_id = 'walk-in'
           AND NULLIF(c->>'deleted_at', '') IS NOT NULL THEN
          RAISE EXCEPTION 'Berari cannot be removed.';
        END IF;
        -- CR-04: removing a customer is an owner act, and never allowed while
        -- the customer still owes money — otherwise the debtor vanishes from
        -- the directory while their debt stays on the books. The tombstone is
        -- judged against the same derived balance pos-api uses, read under a
        -- lock so a concurrent repayment cannot slip between check and write.
        IF NULLIF(c->>'deleted_at', '') IS NOT NULL THEN
          IF v_actor_role IS DISTINCT FROM 'OWNER' THEN
            RAISE EXCEPTION 'Only an owner can remove a customer.';
          END IF;
          PERFORM 1 FROM public.pos_customers pc
          WHERE pc.customer_id = p_customer AND pc.id = rec.entity_id
          FOR UPDATE;
          IF EXISTS (
            SELECT 1 FROM public.pos_credit_customer_balances(p_customer) b
            WHERE b.pos_customer_id = rec.entity_id
              AND b.outstanding_minor_units <> 0
          ) THEN
            RAISE EXCEPTION
              'This customer still owes money. Settle the balance first.';
          END IF;
          -- Round 5 C10 (M5): faktur debt lives only in Faktur, so a customer
          -- who owes on an open faktur cannot be removed either.
          IF EXISTS (
            SELECT 1 FROM public.bulk_orders o
            WHERE o.customer_id = p_customer
              AND o.pos_customer_id = rec.entity_id
              AND o.status = 'OPEN' AND o.cancelled_at IS NULL
              AND (
                COALESCE((SELECT SUM(
                   ((l.quantity_milliunits - l.cancelled_milliunits)
                    * l.unit_price_minor_units + 500) / 1000)
                 FROM public.bulk_order_lines l
                 WHERE l.customer_id = o.customer_id AND l.order_id = o.id
                   AND l.deleted_at IS NULL), 0)
                + COALESCE((SELECT SUM(
                   ((l.quantity_milliunits - l.cancelled_milliunits)
                    * l.workers_price_minor_units + 500) / 1000)
                 FROM public.bulk_order_lines l
                 WHERE l.customer_id = o.customer_id AND l.order_id = o.id
                   AND l.deleted_at IS NULL), 0)
                - COALESCE((SELECT SUM(
                   CASE WHEN bp.kind = 'PAYMENT' THEN bp.amount_minor_units
                        ELSE -bp.amount_minor_units END)
                  FROM public.bulk_order_payments bp
                  WHERE bp.customer_id = o.customer_id AND bp.order_id = o.id), 0)
              ) > 0
          ) THEN
            RAISE EXCEPTION
              'This customer still owes on faktur. Settle it first.';
          END IF;
        END IF;
        INSERT INTO public.pos_customers
          (customer_id, id, name, phone, notes, created_at, updated_at, deleted_at)
        VALUES (
          p_customer,
          rec.entity_id,
          -- Round 5 B1: the name is fixed; an older device's name is ignored.
          CASE WHEN rec.entity_id = 'walk-in' THEN 'Berari'
               ELSE NULLIF(c->>'name', '') END,
          CASE WHEN rec.entity_id = 'walk-in' THEN NULL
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
        -- CR-10: the cash leg of a collection lands in the drawer, so it must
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
        -- BIZ-01: same business-time rule as sales.
        IF NOT COALESCE((v_move_result->>'duplicate')::boolean, false) THEN
          v_business_at := public.pos_clamp_business_time(mv->>'created_at');
          IF v_business_at IS NOT NULL THEN
            UPDATE public.cash_movements SET created_at = v_business_at
            WHERE customer_id = p_customer AND id = v_move_result->>'id';
          END IF;
        END IF;


        -- R3-B: a pushed cash_movement may carry a PENDING void request as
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
          RAISE EXCEPTION 'Sale % is not voidable.', sale_row.id;
        END IF;
        -- Owner decision 2026-12-13: a void of a part-repaid credit sale is
        -- allowed; the owner confirms a refund when approving (20270109).
        INSERT INTO public.void_requests (id, customer_id, sale_id, requested_by,
          reason, status, created_at, received_at)
        VALUES (rec.entity_id, p_customer, sale_row.id, v_actor_id,
          COALESCE(vr->>'reason', ''), 'PENDING',
          COALESCE((vr->>'created_at')::timestamptz, now()), now())
        ON CONFLICT (customer_id, id) DO NOTHING;

      ELSIF rec.entity_type = 'shift' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'register');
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
        -- F1: bought_price_minor_units is a cost field. An actor without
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
          PERFORM public.pos_require_feature(p_customer, v_actor_id, 'pos');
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
          selling_price_minor_units, bought_price_minor_units,
          workers_price_minor_units,
          weight_text, description_text, image_id, pack_units_json,
          is_active, created_at, updated_at)
        VALUES (
          rec.entity_id, p_customer, btrim(pr->>'name'), pr->>'code', pr->>'category',
          pr->>'unit', COALESCE((pr->>'selling_price_minor_units')::bigint, 0),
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
      -- Round 4 (I1): the bulk-order customer list and its price list.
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
          SELECT 1 FROM public.bulk_customers
          WHERE customer_id = p_customer AND city_id = rec.entity_id
            AND deleted_at IS NULL) THEN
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
      -- Round 4 (G1): purchase edit. The core owns validation, locking,
      -- the stock movements, the average cost, the revision and the
      -- workers' pay adjustment; the payload is the device outbox's.
      -- =====================================================================

      ELSIF rec.entity_type = 'purchase_edit' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        PERFORM public.pos_purchase_edit_core(p_customer, v_actor_id, rec.payload);

      -- =====================================================================
      -- Round 4 (H1): the workers' pay ledger. PURCHASE / PURCHASE_EDIT /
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
             p_customer, v_actor_id, ARRAY['warehouse', 'warehouse_fill']) THEN
          IF NOT public.pos_user_has_feature(p_customer, v_actor_id, 'pos')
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

      ELSIF rec.entity_type = 'picklist_item' THEN
        -- PK-03: a pos-only actor may add untouched lines to a sale-linked
        -- PENDING list (checked once the header is known, below).
        IF NOT public.pos_user_has_any_feature(
             p_customer, v_actor_id, ARRAY['warehouse', 'warehouse_fill'])
           AND NOT public.pos_user_has_feature(p_customer, v_actor_id, 'pos') THEN
          PERFORM public.pos_require_any_feature(
            p_customer, v_actor_id, ARRAY['warehouse', 'warehouse_fill']);
        END IF;
        pi := rec.payload->'picklist_item';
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
          COALESCE((pi->>'unit_price_minor_units')::int, 0),
          COALESCE((pi->>'line_total_minor_units')::int, 0),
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
          IF FOUND AND EXISTS (
            SELECT 1 FROM public.store_inventory
            WHERE customer_id = p_customer
              AND store_id = rec.entity_id
              AND deleted_at IS NULL
          ) THEN
            UPDATE public.sync_mirror
            SET apply_error = 'DEFERRED: store still has live inventory.',
                received_at = now()
            WHERE customer_id = p_customer
              AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
            deferred := deferred + 1;
            CONTINUE;
          END IF;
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
          on_hand_milliunits  = EXCLUDED.on_hand_milliunits,
          reorder_milliunits  = EXCLUDED.reorder_milliunits,
          updated_at          = EXCLUDED.updated_at,
          deleted_at          = COALESCE(EXCLUDED.deleted_at, public.store_inventory.deleted_at)
        WHERE public.store_inventory.customer_id = p_customer
          AND (public.store_inventory.updated_at IS NULL
               OR public.store_inventory.updated_at < EXCLUDED.updated_at);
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
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        so := rec.payload->'stock_operation';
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

  SELECT count(*) INTO left_over FROM public.sync_mirror
  WHERE customer_id = p_customer AND apply_status = 'PENDING';

  RETURN jsonb_build_object(
    'applied', applied, 'rejected', rejected, 'pending', left_over,
    'deferred', deferred, 'retryable', retryable);
END;
$function$;

REVOKE ALL ON FUNCTION public.pos_sync_apply_inventory_base(uuid, integer, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_sync_apply_inventory_base(uuid, integer, text)
  TO "service_role", "postgres";

-- === ROUND5: C10 pos_credit_customer_balances (M5) — faktur debt leaves
-- Customers credit. Copy of 20270121 524-623 without the bulk CTE. ===
CREATE OR REPLACE FUNCTION public.pos_credit_customer_balances(
  p_customer uuid
)
RETURNS TABLE (
  pos_customer_id          text,
  debt_minor_units         bigint,
  repaid_minor_units       bigint,
  outstanding_minor_units  bigint
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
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

REVOKE ALL ON FUNCTION public.pos_credit_customer_balances(uuid)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_credit_customer_balances(uuid)
  TO "service_role", "postgres";

-- ===========================================================================
-- Sale edits: 20270120000000 lost stock when an edit removed or added a
-- product, merged two lines of one product sent without ids, and read every
-- unit from the web as the smallest one.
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

    -- R3-G3: quantity_text is the billed quantity with its unit ("12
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
  UPDATE public.picklist_items
     SET sale_item_id = NULL
   WHERE customer_id = p_customer AND sale_item_id = ANY (v_dropped_ids);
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
-- Voiding an edited sale. Each line's first deduction is restored as before;
-- this returns (or takes back) what the edits moved since, once.
-- ===========================================================================
CREATE OR REPLACE FUNCTION public.pos_void_edit_stock(
  p_customer uuid,
  p_user     text,
  p_sale_id  text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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
           SUM(CASE WHEN m.kind = 'ADJUSTMENT_IN' THEN -m.quantity_milliunits
                    ELSE m.quantity_milliunits END)::bigint AS net,
           (SELECT si.unit_cost_mm FROM public.sale_items si
             WHERE si.customer_id = p_customer AND si.sale_id = p_sale_id
               AND si.product_id = m.product_id
             ORDER BY si.id LIMIT 1) AS cost_mm
      FROM public.stock_movements m
      JOIN public.stock_operations o
        ON o.customer_id = m.customer_id AND o.id = m.operation_id
      JOIN public.sale_revisions r
        ON r.customer_id = o.customer_id AND r.id = o.source_id
     WHERE m.customer_id = p_customer AND o.source_kind = 'SALE_EDIT'
       AND r.sale_id = p_sale_id AND m.status = 'APPLIED'
     GROUP BY m.store_id, m.product_id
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

REVOKE ALL ON FUNCTION public.pos_void_edit_stock(uuid, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_void_edit_stock(uuid, text, text)
  TO "service_role", "postgres";

-- The restoration itself, in the two base functions only: a line an edit
-- added never had a deduction of its own, so there is nothing to restore (and
-- no stock conflict to record).
CREATE OR REPLACE FUNCTION public.pos_void_sale_credit_base(
  p_customer uuid,
  p_user     text,
  p_sale_id  text,
  p_reason   text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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

CREATE OR REPLACE FUNCTION public.pos_approve_void_credit_base(
  p_customer   uuid,
  p_user       text,
  p_request_id text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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

CREATE OR REPLACE FUNCTION public.pos_void_sale(
  p_customer uuid,
  p_user     text,
  p_sale_id  text,
  p_reason   text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));

  -- Owner decision 2026-12-13: what the customer already repaid beyond the
  -- debt that survives this void is refunded (the owner confirmed it on the
  -- till or in the browser before calling).
  PERFORM public.pos_refund_for_void(p_customer, p_user, p_sale_id);

  PERFORM public.pos_void_sale_credit_base(
    p_customer, p_user, p_sale_id, p_reason);

  -- PK-02: the warehouse must not pick a voided sale.
  PERFORM public.pos_cancel_sale_picklists(p_customer, p_sale_id, p_user);
END;
$$;

CREATE OR REPLACE FUNCTION public.pos_approve_void(
  p_customer   uuid,
  p_user       text,
  p_request_id text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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
  -- debt that survives this void is refunded (the owner confirmed it on the
  -- till or in the browser before calling).
  PERFORM public.pos_refund_for_void(p_customer, p_user, v_sale_id);

  PERFORM public.pos_approve_void_credit_base(
    p_customer, p_user, p_request_id);

  -- PK-02: the warehouse must not pick a voided sale.
  PERFORM public.pos_cancel_sale_picklists(p_customer, v_sale_id, p_user);
END;
$$;

-- Take-now rows of one line are checked together, not one by one.
CREATE OR REPLACE FUNCTION public.pos_create_sale(
  p_customer           uuid,
  p_cashier            text,
  p_device             text,
  p_shift_id           text,
  p_receipt            text,
  p_items              jsonb,
  p_payment            text,
  p_discount           bigint,
  p_amount_paid        bigint,
  p_customer_name      text,
  p_sale_id            text,
  p_payments           jsonb,
  p_credit_customer_id text,
  p_collect_later      boolean,
  p_initial_pickups    jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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

-- pack_units_json names its units 'unit'; 'label' never matched, so a
-- configured pack price was ignored.
CREATE OR REPLACE FUNCTION public.pos_bulk_line_price(
  p_customer     uuid,
  p_pos_customer text,
  p_product      text,
  p_unit_label   text,
  p_unit_factor  bigint
)
RETURNS bigint
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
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

  SELECT price_minor_units INTO v_cust_price
  FROM public.bulk_customer_prices
  WHERE customer_id = p_customer AND pos_customer_id = p_pos_customer
    AND product_id = p_product AND deleted_at IS NULL;

  IF v_cust_price IS NOT NULL THEN
    -- The customer's fixed price is per BIGGEST unit; smaller units scale
    -- through the chain (round half up), the biggest unit is exact.
    IF v_factor = v_biggest THEN
      RETURN v_cust_price;
    END IF;
    RETURN FLOOR((v_cust_price::numeric * v_factor * 2 + v_biggest)
                 / (v_biggest * 2));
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
$function$;
