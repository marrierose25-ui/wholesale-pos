-- Multi-unit purchasing + server-side unit-factor validation.
--
-- 1. direct_purchase_lines.unit_factor_milliunits snapshots the billed
--    unit's conversion per line (same semantics as
--    sale_items.unit_factor_milliunits). NULL marks rows written before
--    multi-unit purchasing, which were always billed in the product's
--    biggest unit.
--
-- 2. pos_product_unit_factors(product) returns the set of valid
--    billed-unit factors for a product, computed from its authoritative
--    pack_units_json chain. pos_create_sale_unchecked uses it to reject a
--    client-supplied conversion factor that is not one of the product's
--    configured units instead of blindly trusting it.
--
-- 3. pos_apply_direct_purchase persists the new column and keeps the
--    idempotent-replay identity check consistent with the local rule:
--    the factor participates only when the stored row carries one.

ALTER TABLE public.direct_purchase_lines
  ADD COLUMN IF NOT EXISTS unit_factor_milliunits bigint;

-- ===========================================================================
-- 1. pos_product_unit_factors: valid billed-unit factors for one product
-- ===========================================================================
-- Returns NULL when the product has not landed yet (callers skip
-- validation rather than blocking on sync ordering), ARRAY[1000] when the
-- product has no pack units, otherwise every chain factor from the
-- smallest unit (always 1000) up to the biggest unit.
CREATE OR REPLACE FUNCTION public.pos_product_unit_factors(
  p_customer uuid,
  p_product_id text
)
RETURNS bigint[]
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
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

REVOKE ALL ON FUNCTION public.pos_product_unit_factors(uuid, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_product_unit_factors(uuid, text)
  TO service_role, postgres;

-- ===========================================================================
-- 2. pos_apply_direct_purchase: persist unit_factor_milliunits
-- ===========================================================================
CREATE OR REPLACE FUNCTION public.pos_apply_direct_purchase(
  p_customer uuid,
  p_entity_id text,
  p_payload jsonb,
  p_actor_id text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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
    received_at)
  SELECT p_customer, l.value->>'id', p_entity_id,
         COALESCE((l.value->>'line_no')::int, 0),
         l.value->>'product_id', btrim(l.value->>'product_name'),
         btrim(l.value->>'unit'),
         (l.value->>'quantity_milliunits')::bigint,
         (l.value->>'unit_cost_minor_units')::bigint,
         CASE WHEN jsonb_typeof(l.value->'unit_factor_milliunits') = 'number'
              THEN (l.value->>'unit_factor_milliunits')::bigint
              ELSE NULL END,
         v_now
  FROM pg_catalog.jsonb_array_elements(
    p_payload->'direct_purchase_lines') AS l(value)
  WHERE jsonb_typeof(l.value) = 'object';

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

REVOKE ALL ON FUNCTION public.pos_apply_direct_purchase(uuid, text, jsonb, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_apply_direct_purchase(uuid, text, jsonb, text)
  TO "service_role";
GRANT EXECUTE ON FUNCTION public.pos_apply_direct_purchase(uuid, text, jsonb, text)
  TO "postgres";

-- ===========================================================================
-- 3. pos_create_sale_unchecked: validate unit_factor_milliunits against
--    the product's authoritative pack configuration
-- ===========================================================================
-- Identical to the 20261229000000 definition except the line-validation
-- loop now rejects a billed-unit factor that is not one of the product's
-- configured chain factors. A missing product row skips validation so
-- sync ordering is never blocked; NULL/legacy factors still default to
-- 1000 exactly as before.
CREATE OR REPLACE FUNCTION public.pos_create_sale_unchecked (
  p_customer      uuid,
  p_cashier       text,
  p_device        text,
  p_shift_id      text,
  p_receipt       text,
  p_items         jsonb,
  p_payment       text,
  p_discount      bigint,
  p_amount_paid   bigint,
  p_customer_name text   DEFAULT NULL::text,
  p_sale_id       text   DEFAULT NULL::text
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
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
      line_discount_minor_units, line_total_minor_units, notes)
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
$function$;

REVOKE ALL ON FUNCTION public.pos_create_sale_unchecked(
  uuid, text, text, text, text, jsonb, text, bigint, bigint, text, text)
  FROM PUBLIC, anon, authenticated, service_role;
-- Request 3 boundary: unchecked RPCs are never reachable by service_role.
GRANT EXECUTE ON FUNCTION public.pos_create_sale_unchecked(
  uuid, text, text, text, text, jsonb, text, bigint, bigint, text, text)
  TO postgres;
