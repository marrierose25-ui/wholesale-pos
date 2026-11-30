-- Store direct-deduction classification is an owner-only setting.
-- The normal pos-api action already enforces OWNER. This migration closes the
-- second write path: native/offline stores arrive through pos_sync_apply using
-- a device-bound actor grant, so a staff inventory tick must not be able to
-- promote a warehouse or storage location to POS-deducting.
--
-- Other store lifecycle edits (name / tombstone) keep their existing inventory
-- permission. Only a classification value that differs from the current value
-- requires an OWNER grant. Historical rows without the field remain fail-closed.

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
  v_owner_rejected integer := 0;
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));

  PERFORM pg_catalog.set_config('pos.inventory_sync', 'on', true);
  v_result := public.pos_sync_apply_inventory_base(
    p_customer, p_limit, p_device_fingerprint);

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
