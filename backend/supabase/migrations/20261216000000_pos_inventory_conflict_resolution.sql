-- Complete the inventory conflict owner acknowledgement workflow.
-- Acknowledging a discrepancy releases the sale's sync hold only after all
-- line conflicts for that sale are resolved. It never changes stock and never
-- changes a rejected stock movement into an applied movement.

CREATE OR REPLACE FUNCTION public.pos_resolve_inventory_conflict(
  p_customer    uuid,
  p_user        text,
  p_conflict_id text,
  p_note        text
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

  -- Serialize acknowledgements belonging to the same sale. Without this,
  -- simultaneous acknowledgements of two final line conflicts could each
  -- observe the other line as OPEN and leave the sale mirror deferred.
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
      'duplicate', true
    );
  END IF;

  UPDATE public.inventory_sync_conflicts
  SET status = 'RESOLVED',
      resolution_note = btrim(p_note),
      resolved_by = p_user,
      resolved_at = now(),
      received_at = now()
  WHERE customer_id = p_customer
    AND id = p_conflict_id
    AND status = 'OPEN';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Inventory conflict was changed by another owner.';
  END IF;

  -- Do not acknowledge a sale until every one of its rejected movements has
  -- an owner decision. The rejected movement ledger and stock balance remain
  -- unchanged; only the sync-mirror workflow state is released.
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
    'duplicate', false
  );
END;
$$;
