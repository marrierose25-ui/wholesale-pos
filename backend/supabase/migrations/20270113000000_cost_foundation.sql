-- Cost foundation (Phase 1, Task 1.2): weighted-average cost, sale cost
-- snapshots and movement cost stamps — the server half of local schema v45.
--
--   products.avg_cost_mm        cost per SMALLEST unit, server-authoritative
--   sale_items.unit_cost_mm     snapshot of the product average at sale time
--   stock_movements.unit_cost_mm cost the movement carried (inbound purchase
--                               costs feed the average; everything else
--                               stamps the average it moved at)
--   stock_operations.source_*   reserved for Phase 4 provenance
--
-- Design notes:
--   * avg_cost_mm is NEVER taken from a client payload. The product sync
--     upsert does not list the column, and pos_update_product_unit_chain /
--     the stock paths recompute it server-side (decision D3).
--   * avg updates bump received_at (the pull cursor column) but NOT
--     updated_at, so catalogue last-writer-wins is undisturbed; the pull
--     applier force-applies avg_cost_mm even when the product row loses
--     the updated_at race.
--   * A BEFORE INSERT trigger seeds avg_cost_mm from bought_price for
--     every creation path (sync upsert, pos-api create RPCs) so no
--     function body needs the seed duplicated.
--   * An AFTER UPDATE OF pack_units_json trigger rescales avg_cost_mm
--     inversely to the biggest-unit factor change, covering sync pushes,
--     pos-api update_product and pos_update_product_unit_chain uniformly.
--     pos_update_product_unit_chain writes the new chain BEFORE posting
--     its rescale adjustments so the stamped movement cost matches what
--     the native repository writes.

-- ===========================================================================
-- 1. Columns
-- ===========================================================================

ALTER TABLE public.pos_products
  ADD COLUMN IF NOT EXISTS avg_cost_mm bigint;

ALTER TABLE public.sale_items
  ADD COLUMN IF NOT EXISTS unit_cost_mm bigint;

ALTER TABLE public.stock_movements
  ADD COLUMN IF NOT EXISTS unit_cost_mm bigint;

ALTER TABLE public.stock_operations
  ADD COLUMN IF NOT EXISTS source_kind text,
  ADD COLUMN IF NOT EXISTS source_id text;

-- ===========================================================================
-- 2. pos_cost_new_average — NUMERIC mirror of pos_core CostMath.newAverage
-- ===========================================================================
-- onHand <= 0 or a NULL average -> the inbound cost becomes the average;
-- otherwise the weighted mean, rounded half up (numeric round() is half
-- away from zero; every input here is non-negative).

CREATE OR REPLACE FUNCTION public.pos_cost_new_average(
  p_on_hand_milliunits numeric,
  p_avg_cost_mm        numeric,
  p_in_milliunits      numeric,
  p_in_cost_mm         numeric
)
RETURNS numeric
LANGUAGE sql
IMMUTABLE
SET search_path = ''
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

REVOKE ALL ON FUNCTION public.pos_cost_new_average(numeric, numeric, numeric, numeric)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_cost_new_average(numeric, numeric, numeric, numeric)
  TO "service_role";
GRANT EXECUTE ON FUNCTION public.pos_cost_new_average(numeric, numeric, numeric, numeric)
  TO "postgres";

-- ===========================================================================
-- 3. Seed avg_cost_mm for existing products (runs once, in this migration)
-- ===========================================================================
-- Latest purchase line wins across direct purchases (purchased_at,
-- created_at) and posted receipts (received_at, created_at); a direct
-- purchase wins an exact time tie. NULL-factor direct lines and receipt
-- lines bill the product's biggest unit. With no purchase history the
-- bought price converted by the biggest-unit factor seeds the average;
-- bought price 0/NULL stays NULL (unknown).

WITH dp AS (
  SELECT DISTINCT ON (l.customer_id, l.product_id)
         l.customer_id, l.product_id,
         l.unit_cost_minor_units AS cost_minor,
         l.unit_factor_milliunits AS factor,
         p.purchased_at AS occurred,
         p.created_at AS created
  FROM public.direct_purchase_lines l
  JOIN public.direct_purchases p
    ON p.customer_id = l.customer_id AND p.id = l.purchase_id
  ORDER BY l.customer_id, l.product_id,
           p.purchased_at DESC, p.created_at DESC, l.line_no DESC
),
rc AS (
  SELECT DISTINCT ON (l.customer_id, l.product_id)
         l.customer_id, l.product_id,
         l.unit_cost_minor_units AS cost_minor,
         NULL::bigint AS factor,
         r.received_at AS occurred,
         r.created_at AS created
  FROM public.purchase_receipt_lines l
  JOIN public.purchase_receipts r
    ON r.customer_id = l.customer_id AND r.id = l.receipt_id
  ORDER BY l.customer_id, l.product_id,
           r.received_at DESC, r.created_at DESC, l.id DESC
),
best AS (
  SELECT DISTINCT ON (u.customer_id, u.product_id)
         u.customer_id, u.product_id, u.cost_minor, u.factor
  FROM (
    SELECT customer_id, product_id, cost_minor, factor,
           occurred, created, true AS is_direct
    FROM dp
    UNION ALL
    SELECT customer_id, product_id, cost_minor, factor,
           occurred, created, false
    FROM rc
  ) u
  ORDER BY u.customer_id, u.product_id,
           u.occurred DESC, u.created DESC, u.is_direct DESC
)
UPDATE public.pos_products pp
SET avg_cost_mm = calc.mm,
    received_at = now()
FROM (
  SELECT p.customer_id, p.id AS product_id,
    COALESCE(
      CASE WHEN b.cost_minor IS NOT NULL
                AND COALESCE(b.factor, big.factor) > 0
           THEN round(b.cost_minor::numeric * 1000000
                      / COALESCE(b.factor, big.factor))::bigint END,
      CASE WHEN COALESCE(p.bought_price_minor_units, 0) > 0
                AND big.factor > 0
           THEN round(p.bought_price_minor_units::numeric * 1000000
                      / big.factor)::bigint END
    ) AS mm
  FROM public.pos_products p
  LEFT JOIN best b
    ON b.customer_id = p.customer_id AND b.product_id = p.id
  CROSS JOIN LATERAL (
    SELECT public.pos_pack_total_factor(p.pack_units_json) AS factor
  ) big
) calc
WHERE pp.customer_id = calc.customer_id AND pp.id = calc.product_id
  AND calc.mm IS NOT NULL
  AND pp.avg_cost_mm IS NULL;

-- ===========================================================================
-- 4. avg_cost_mm seed on product creation (every insert path)
-- ===========================================================================
-- bought_price converted by the biggest-unit factor; NULL/0 bought price
-- leaves the average unknown. Explicit avg_cost_mm values are never
-- overwritten (the column is server-derived; no caller sets it today).

CREATE OR REPLACE FUNCTION public.pos_products_seed_avg_cost()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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

DROP TRIGGER IF EXISTS pos_products_seed_avg_cost ON public.pos_products;
CREATE TRIGGER pos_products_seed_avg_cost
  BEFORE INSERT ON public.pos_products
  FOR EACH ROW EXECUTE FUNCTION public.pos_products_seed_avg_cost();

-- ===========================================================================
-- 5. avg_cost_mm rescale on unit-chain change (every update path)
-- ===========================================================================
-- When the biggest unit's total size changes, stock milliunits rescale by
-- new/old and the per-smallest-unit cost must rescale INVERSELY so the
-- stock's total value is unchanged (10 cartons x 24 pcs @ 100/pc -> 12
-- pcs/carton keeps 10 cartons at 200/pc). pos_rescale_milliunits(v, a, b)
-- computes v * b / a, so the cost call swaps the totals.

CREATE OR REPLACE FUNCTION public.pos_products_rescale_avg_cost()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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

DROP TRIGGER IF EXISTS pos_products_rescale_avg_cost ON public.pos_products;
CREATE TRIGGER pos_products_rescale_avg_cost
  AFTER UPDATE OF pack_units_json ON public.pos_products
  FOR EACH ROW EXECUTE FUNCTION public.pos_products_rescale_avg_cost();

-- Both trigger functions are SECURITY DEFINER, and Supabase's default
-- privileges grant EXECUTE on every new public function to anon and
-- authenticated by name (REVOKE ... FROM PUBLIC alone does not undo that).
-- The trigger keeps firing for every write: EXECUTE on the function is
-- checked when the trigger is created, not when it runs.
REVOKE EXECUTE ON FUNCTION public.pos_products_seed_avg_cost()
  FROM PUBLIC, "anon", "authenticated";
REVOKE EXECUTE ON FUNCTION public.pos_products_rescale_avg_cost()
  FROM PUBLIC, "anon", "authenticated";

-- ===========================================================================
-- 6. pos_last_purchase_cost_mm — newest purchase cost per smallest unit
-- ===========================================================================
-- Task 1.1 fix-up (c): the pos-api last_purchase_cost action delegates
-- here. Same ordering as the Dart repository and the previous JS
-- implementation: direct purchases by (purchased_at, created_at),
-- receipts by (received_at, created_at); a direct purchase wins an exact
-- time tie; receipt lines and NULL-factor legacy lines bill the biggest
-- unit. Receipt lines carry no sequence column, so the intra-receipt
-- tiebreak uses the order line's line_no (receipt lines are unique per
-- order line) — the same "newest line" intent as the local rowid order.
-- NUMERIC math identical to CostMath.costMmFromBilled: round half up.
-- With no purchase history it falls back to the product's bought price
-- (per biggest unit, converted by the biggest-unit factor) — the same
-- fallback order the native purchase form applies — because pos-api
-- strips bought_price_minor_units from reads for callers without
-- cost_profit.

CREATE OR REPLACE FUNCTION public.pos_last_purchase_cost_mm(
  p_customer   uuid,
  p_product_id text
)
RETURNS bigint
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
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
    -- F2: no purchase history — fall back to the bought price per biggest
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

REVOKE ALL ON FUNCTION public.pos_last_purchase_cost_mm(uuid, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_last_purchase_cost_mm(uuid, text)
  TO "service_role";
GRANT EXECUTE ON FUNCTION public.pos_last_purchase_cost_mm(uuid, text)
  TO "postgres";

-- ===========================================================================
-- 7. pos_apply_stock_operation — cost stamps + average maintenance
-- ===========================================================================
-- Identical to the 20261220000000 definition except:
--   * stock_operations gains source_kind/source_id from the payload;
--   * every applied movement is stamped with unit_cost_mm: a cost-bearing
--     inbound (PURCHASE_RECEIPT / SALE_RETURN carrying a non-negative
--     unit_cost_mm) recomputes products.avg_cost_mm through
--     pos_cost_new_average over the product's TOTAL live on-hand BEFORE
--     the balance posts, and stamps the movement with that cost; every
--     other movement stamps the product's current average (NULL when
--     unknown). Adjustments, transfers and stocktakes never carry a cost,
--     so they cannot move the average — transfers change store balances
--     but the product-level on-hand sum is unchanged.

CREATE OR REPLACE FUNCTION public.pos_apply_stock_operation(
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
  so jsonb := p_payload->'stock_operation';
  v_kind text := upper(COALESCE(so->>'kind', ''));
  v_status text := upper(COALESCE(so->>'status', ''));
  v_store_id text := so->>'store_id';
  v_to_store_id text := NULLIF(so->>'to_store_id', '');
  v_notes text := so->>'notes';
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
    SELECT pp.avg_cost_mm INTO v_avg_mm
      FROM public.pos_products pp
      WHERE pp.customer_id = p_customer AND pp.id = v_mprod;
    v_stamp_mm := v_avg_mm;
    IF v_delta > 0
       AND v_mkind IN ('PURCHASE_RECEIPT', 'SALE_RETURN')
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

REVOKE ALL ON FUNCTION public.pos_apply_stock_operation(uuid, text, jsonb, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_apply_stock_operation(uuid, text, jsonb, text)
  TO "service_role";
GRANT EXECUTE ON FUNCTION public.pos_apply_stock_operation(uuid, text, jsonb, text)
  TO "postgres";

-- ===========================================================================
-- 8. pos_apply_stock_movement — deduction stamps + restoration restores avg
-- ===========================================================================
-- Identical to the 20261229000000 definition except the APPLIED movement
-- INSERT carries unit_cost_mm, and a VOID_RESTORATION whose sale line has
-- a cost snapshot folds the returned stock back into the average at that
-- snapshot cost (NULL snapshot leaves the average untouched — pre-v45
-- history). Deductions never move the average; they stamp the current
-- one, matching the native repository.

CREATE OR REPLACE FUNCTION public.pos_apply_stock_movement(
  p_customer     uuid,
  p_sale_id      text,
  p_sale_item_id text,
  p_kind         text,
  p_actor        text,
  p_occurred_at  timestamp with time zone DEFAULT now()
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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
    IF v_store.deleted_at IS NOT NULL OR NOT v_store.pos_direct_deduction THEN
      RAISE EXCEPTION 'INVENTORY_STORE_NOT_DIRECT: store is not eligible for direct POS deduction.';
    END IF;
    IF v_product.is_active IS DISTINCT FROM 1 THEN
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

REVOKE ALL ON FUNCTION public.pos_apply_stock_movement(uuid, text, text, text, text, timestamp with time zone)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_apply_stock_movement(uuid, text, text, text, text, timestamp with time zone)
  TO "service_role";
GRANT EXECUTE ON FUNCTION public.pos_apply_stock_movement(uuid, text, text, text, text, timestamp with time zone)
  TO "postgres";

-- ===========================================================================
-- 9. pos_create_sale_unchecked — keep the device's unit_cost_mm snapshot
-- ===========================================================================
-- Identical to the 20261230000000 definition except sale_items gains
-- unit_cost_mm: a synced sale keeps the snapshot its device recorded (a
-- non-negative number in the payload); a web sale — or a missing/invalid
-- snapshot — fills from products.avg_cost_mm at insert time. The column
-- is a snapshot, never recomputed later.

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
$function$;

REVOKE ALL ON FUNCTION public.pos_create_sale_unchecked(
  uuid, text, text, text, text, jsonb, text, bigint, bigint, text, text)
  FROM PUBLIC, anon, authenticated, service_role;
-- Request 3 boundary: unchecked RPCs are never reachable by service_role.
GRANT EXECUTE ON FUNCTION public.pos_create_sale_unchecked(
  uuid, text, text, text, text, jsonb, text, bigint, bigint, text, text)
  TO postgres;

-- ===========================================================================
-- 10. pos_update_product_unit_chain — rescale avg before stamping
-- ===========================================================================
-- Identical to the 20270110000000 definition except the pack_units_json
-- UPDATE now runs BEFORE the rescale adjustments: the
-- pos_products_rescale_avg_cost trigger folds the new chain into
-- avg_cost_mm at that point, so each adjustment movement stamps the
-- rescaled per-smallest-unit cost — the same order the native
-- _rescaleStockForUnitChainChange uses. When totals are equal the chain
-- is still rewritten (relabel-only change) and the trigger no-ops.

CREATE OR REPLACE FUNCTION public.pos_update_product_unit_chain(
  p_customer uuid,
  p_actor text,
  p_product_id text,
  p_pack_units_json text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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
