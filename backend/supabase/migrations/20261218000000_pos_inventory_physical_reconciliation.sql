-- Owner reconciliation must record the physically counted stock quantity.
-- Acknowledging a stale offline sale without a stock count would release the
-- sync hold while leaving an inflated balance that could be sold again.
--
-- This migration adds an immutable adjustment ledger. An owner resolution:
--   1. records the actual physical on-hand quantity;
--   2. advances the stock watermark using the shared movement sequence;
--   3. leaves the rejected sale movement REJECTED;
--   4. releases the sale outbox only after every conflict line is reconciled.
--
-- Other tills pull inventory_stock_adjustments even when they have a local
-- pending sale, so they can update the cloud baseline without overwriting
-- their local provisional projection.

ALTER TABLE public.inventory_sync_conflicts
  ADD COLUMN counted_on_hand_milliunits bigint,
  ADD CONSTRAINT inventory_sync_conflicts_counted_nonneg
    CHECK (counted_on_hand_milliunits IS NULL OR counted_on_hand_milliunits >= 0);

CREATE TABLE public.inventory_stock_adjustments (
  customer_id                 uuid                     NOT NULL,
  id                          text                     NOT NULL,
  conflict_id                 text                     NOT NULL,
  movement_id                text                     NOT NULL,
  sale_id                     text                     NOT NULL,
  sale_item_id                text                     NOT NULL,
  store_id                    text                     NOT NULL,
  product_id                  text                     NOT NULL,
  previous_on_hand_milliunits bigint                   NOT NULL,
  counted_on_hand_milliunits  bigint                   NOT NULL,
  adjustment_seq              bigint                   NOT NULL,
  resolution_note             text                     NOT NULL,
  created_by                  text                     NOT NULL,
  created_at                  timestamp with time zone NOT NULL DEFAULT now(),
  received_at                 timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT inventory_stock_adjustments_pkey
    PRIMARY KEY (customer_id, id),
  CONSTRAINT inventory_stock_adjustments_customer_fkey
    FOREIGN KEY (customer_id) REFERENCES public.customers(id) ON DELETE RESTRICT,
  CONSTRAINT inventory_stock_adjustments_conflict_fkey
    FOREIGN KEY (customer_id, conflict_id)
    REFERENCES public.inventory_sync_conflicts(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT inventory_stock_adjustments_movement_fkey
    FOREIGN KEY (customer_id, movement_id)
    REFERENCES public.stock_movements(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT inventory_stock_adjustments_sale_fkey
    FOREIGN KEY (customer_id, sale_id)
    REFERENCES public.sales(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT inventory_stock_adjustments_sale_item_fkey
    FOREIGN KEY (customer_id, sale_item_id)
    REFERENCES public.sale_items(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT inventory_stock_adjustments_store_fkey
    FOREIGN KEY (customer_id, store_id)
    REFERENCES public.stores(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT inventory_stock_adjustments_product_fkey
    FOREIGN KEY (customer_id, product_id)
    REFERENCES public.pos_products(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT inventory_stock_adjustments_actor_fkey
    FOREIGN KEY (customer_id, created_by)
    REFERENCES public.pos_users(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT inventory_stock_adjustments_conflict_unique
    UNIQUE (customer_id, conflict_id),
  CONSTRAINT inventory_stock_adjustments_sequence_unique
    UNIQUE (adjustment_seq),
  CONSTRAINT inventory_stock_adjustments_previous_nonneg
    CHECK (previous_on_hand_milliunits >= 0),
  CONSTRAINT inventory_stock_adjustments_counted_nonneg
    CHECK (counted_on_hand_milliunits >= 0),
  CONSTRAINT inventory_stock_adjustments_sequence_positive
    CHECK (adjustment_seq > 0),
  CONSTRAINT inventory_stock_adjustments_note_present
    CHECK (NULLIF(btrim(resolution_note), '') IS NOT NULL)
);

CREATE INDEX inventory_stock_adjustments_store_product_seq
  ON public.inventory_stock_adjustments
    (customer_id, store_id, product_id, adjustment_seq);
CREATE INDEX inventory_stock_adjustments_received
  ON public.inventory_stock_adjustments (customer_id, received_at, id);

ALTER TABLE public.inventory_stock_adjustments ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.inventory_stock_adjustments
  FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.inventory_stock_adjustments
  TO service_role;

-- Replace the acknowledgement-only endpoint with a physical-count reconciliation.
DROP FUNCTION IF EXISTS public.pos_resolve_inventory_conflict(uuid, text, text, text);

CREATE OR REPLACE FUNCTION public.pos_resolve_inventory_conflict(
  p_customer                   uuid,
  p_user                       text,
  p_conflict_id                text,
  p_counted_on_hand_milliunits bigint,
  p_note                       text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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
      AND apply_status = 'PENDING'
      AND apply_error LIKE 'INVENTORY_CONFLICT:%';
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

REVOKE ALL ON FUNCTION public.pos_resolve_inventory_conflict(
  uuid, text, text, bigint, text
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_resolve_inventory_conflict(
  uuid, text, text, bigint, text
) TO service_role, postgres;


-- Enrich the owner queue with unit labels and the recorded physical count.
CREATE OR REPLACE FUNCTION public.pos_list_inventory_conflicts(
  p_customer uuid,
  p_user     text,
  p_status   text DEFAULT 'OPEN',
  p_limit    integer DEFAULT 100
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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

REVOKE ALL ON FUNCTION public.pos_list_inventory_conflicts(uuid, text, text, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_list_inventory_conflicts(uuid, text, text, integer)
  TO service_role, postgres;
