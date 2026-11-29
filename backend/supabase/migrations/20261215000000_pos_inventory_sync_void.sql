-- Inventory-aware synchronization, owner conflict resolution, and void reversal.
-- Forward-only: the preceding functions are retained under explicit base names so
-- receipt/shift/payment/audit behavior is not rewritten by this migration.

ALTER FUNCTION public.pos_sync_apply(uuid, integer, text)
  RENAME TO pos_sync_apply_inventory_base;

CREATE OR REPLACE FUNCTION public.pos_sync_apply(
  p_customer           uuid,
  p_limit              integer,
  p_device_fingerprint text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_result jsonb;
  v_count integer;
  v_dependency_current integer := 0;
  v_conflict_current integer := 0;
BEGIN
  -- Match the direct-sale/void lock order before the base sync can lock store or
  -- stock rows. Otherwise a concurrent direct sale can hold the tenant lock
  -- while sync holds a store lock and each waits for the other.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));

  -- The sale RPC distinguishes an offline replay from a direct online sale by
  -- this transaction-local flag. Inventory snapshots may still update metadata,
  -- while the movement guard prevents them from replacing an adjusted balance.
  PERFORM pg_catalog.set_config('pos.inventory_sync', 'on', true);
  v_result := public.pos_sync_apply_inventory_base(
    p_customer, p_limit, p_device_fingerprint);

  -- The legacy store branch predates explicit POS eligibility. Propagate a
  -- classification only when that branch actually inserted or newest-won the
  -- row; an older or equal-timestamp payload cannot flip a live store. Native
  -- SQLite payloads may carry 0/1 while cloud clients carry JSON booleans; any
  -- other representation fails closed and leaves the existing flag unchanged.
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
    WHERE s.id = c.entity_id
      AND c.pos_direct_deduction IS NOT NULL
      -- The base store upsert only fires the received_at trigger when it inserts
      -- or wins the strict updated_at comparison. A no-op older payload therefore
      -- cannot flip the live classification.
      AND s.received_at = now()
    RETURNING 1
  )
  SELECT count(*) INTO v_count FROM updated;

  -- A missing product/store/stock parent is a dependency race, not a permanent
  -- refusal. Requeue it so the parent can land on a later pass.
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

  -- The legacy store branch cannot copy eligibility until this wrapper runs.
  -- A store classification and its first inventory sale may therefore arrive in
  -- one batch: the sale is rejected against the old flag, then the validated
  -- classification lands. Requeue only when every referenced inventory store is
  -- now live and direct-deduction eligible; a real warehouse/store refusal stays
  -- rejected. The next pass applies the sale exactly once.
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

  -- A stale offline sale is preserved, but a rejected deduction is not a
  -- successful inventory sync. Keep its outbox entry unacknowledged and expose
  -- the durable conflict id in the mirror verdict.
  SELECT count(*) INTO v_conflict_current
    FROM public.sync_mirror sm
    WHERE sm.customer_id = p_customer
      AND sm.entity_type = 'sale'
      AND sm.apply_status = 'APPLIED'
      AND sm.applied_at = now()
      AND EXISTS (
        SELECT 1 FROM public.stock_movements m
        WHERE m.customer_id = p_customer
          AND m.sale_id = sm.entity_id
          AND m.status = 'REJECTED');
  UPDATE public.sync_mirror sm
  SET apply_status = 'PENDING', applied_at = NULL, received_at = now(),
      apply_error = 'INVENTORY_CONFLICT: ' || COALESCE((
        SELECT string_agg(m.id, ',' ORDER BY m.created_at, m.id)
        FROM public.stock_movements m
        WHERE m.customer_id = p_customer
          AND m.sale_id = sm.entity_id
          AND m.status = 'REJECTED'), 'unresolved')
    WHERE sm.customer_id = p_customer
      AND sm.entity_type = 'sale'
      AND sm.apply_status = 'APPLIED'
      AND sm.applied_at = now()
      AND EXISTS (
        SELECT 1 FROM public.stock_movements m
        WHERE m.customer_id = p_customer
          AND m.sale_id = sm.entity_id
          AND m.status = 'REJECTED');

  PERFORM pg_catalog.set_config('pos.inventory_sync', 'off', true);

  SELECT count(*) INTO v_count
    FROM public.sync_mirror
    WHERE customer_id = p_customer AND apply_status = 'PENDING';

  v_result := jsonb_build_object(
    'applied', GREATEST((v_result->>'applied')::integer - v_conflict_current, 0),
    'rejected', GREATEST((v_result->>'rejected')::integer - v_dependency_current, 0),
    'pending', v_count,
    'deferred', (v_result->>'deferred')::integer
      + v_dependency_current + v_conflict_current,
    'retryable', (v_result->>'retryable')::integer);
  RETURN v_result;
END;
$$;

-- Owner-only conflict visibility. Resolving records an operator decision; it
-- never fabricates a movement or changes a rejected movement to APPLIED.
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
    WHERE customer_id = p_customer AND id = p_user
      AND role = 'OWNER' AND active = true AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Inventory conflicts require owner authorization.';
  END IF;
  IF v_status NOT IN ('OPEN', 'RESOLVED', 'ALL') THEN
    RAISE EXCEPTION 'Invalid inventory conflict status.';
  END IF;

  RETURN COALESCE((
    SELECT jsonb_agg(row_to_json(v) ORDER BY v.created_at DESC, v.id)
    FROM (
      SELECT c.id, c.movement_id, c.sale_id, c.sale_item_id, c.kind,
             c.store_id, c.product_id, c.requested_milliunits,
             c.available_milliunits, c.reason_code, c.details, c.status,
             c.resolution_note, c.resolved_by, c.resolved_at, c.created_at,
             s.receipt_number, st.name AS store_name, p.name AS product_name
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

CREATE OR REPLACE FUNCTION public.pos_resolve_inventory_conflict(
  p_customer   uuid,
  p_user       text,
  p_conflict_id text,
  p_note       text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_conflict record;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.pos_users
    WHERE customer_id = p_customer AND id = p_user
      AND role = 'OWNER' AND active = true AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Inventory conflicts require owner authorization.';
  END IF;
  IF NULLIF(btrim(p_note), '') IS NULL OR length(btrim(p_note)) > 2000 THEN
    RAISE EXCEPTION 'A resolution note of 1-2000 characters is required.';
  END IF;

  SELECT * INTO v_conflict
    FROM public.inventory_sync_conflicts
    WHERE customer_id = p_customer AND id = p_conflict_id
    FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Inventory conflict not found.';
  END IF;
  IF v_conflict.status = 'RESOLVED' THEN
    RETURN jsonb_build_object('id', v_conflict.id, 'status', 'RESOLVED',
      'duplicate', true);
  END IF;

  UPDATE public.inventory_sync_conflicts
  SET status = 'RESOLVED', resolution_note = btrim(p_note),
      resolved_by = p_user, resolved_at = now()
  WHERE customer_id = p_customer AND id = p_conflict_id AND status = 'OPEN';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Inventory conflict was changed by another owner.';
  END IF;
  RETURN jsonb_build_object('id', p_conflict_id, 'status', 'RESOLVED',
    'duplicate', false);
END;
$$;

-- Both owner-authorized void paths retain their original public signatures.
-- The base owns shift attribution and audit; restoration runs in the same
-- transaction and is driven by the original applied deduction.
ALTER FUNCTION public.pos_void_sale(uuid, text, text, text)
  RENAME TO pos_void_sale_inventory_base;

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
DECLARE
  line record;
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));
  PERFORM public.pos_void_sale_inventory_base(
    p_customer, p_user, p_sale_id, p_reason);

  FOR line IN
    SELECT id FROM public.sale_items
    WHERE customer_id = p_customer AND sale_id = p_sale_id
    ORDER BY id
  LOOP
    PERFORM public.pos_apply_stock_movement(
      p_customer, p_sale_id, line.id, 'VOID_RESTORATION', p_user, now());
  END LOOP;
END;
$$;

ALTER FUNCTION public.pos_approve_void(uuid, text, text)
  RENAME TO pos_approve_void_inventory_base;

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
    SELECT id FROM public.sale_items
    WHERE customer_id = p_customer AND sale_id = v_sale_id
    ORDER BY id
  LOOP
    PERFORM public.pos_apply_stock_movement(
      p_customer, v_sale_id, line.id, 'VOID_RESTORATION', p_user, now());
  END LOOP;
END;
$$;

REVOKE ALL ON FUNCTION public.pos_sync_apply_inventory_base(uuid, integer, text)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.pos_void_sale_inventory_base(uuid, text, text, text)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.pos_approve_void_inventory_base(uuid, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_sync_apply_inventory_base(uuid, integer, text)
  TO service_role, postgres;
GRANT EXECUTE ON FUNCTION public.pos_void_sale_inventory_base(uuid, text, text, text)
  TO service_role, postgres;
GRANT EXECUTE ON FUNCTION public.pos_approve_void_inventory_base(uuid, text, text)
  TO service_role, postgres;

REVOKE ALL ON FUNCTION public.pos_sync_apply(uuid, integer, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_sync_apply(uuid, integer, text)
  TO service_role, postgres;
REVOKE ALL ON FUNCTION public.pos_list_inventory_conflicts(uuid, text, text, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_list_inventory_conflicts(uuid, text, text, integer)
  TO service_role, postgres;
REVOKE ALL ON FUNCTION public.pos_resolve_inventory_conflict(uuid, text, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_resolve_inventory_conflict(uuid, text, text, text)
  TO service_role, postgres;
REVOKE ALL ON FUNCTION public.pos_void_sale(uuid, text, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_void_sale(uuid, text, text, text)
  TO service_role, postgres;
REVOKE ALL ON FUNCTION public.pos_approve_void(uuid, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_approve_void(uuid, text, text)
  TO service_role, postgres;
