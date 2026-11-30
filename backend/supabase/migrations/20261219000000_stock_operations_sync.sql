-- Stock operations sync: adjustments, transfers and stocktakes.
--
-- Local schema v31 generalized the stock ledger beyond sale lines. This
-- migration gives the cloud the same shape:
--   * stock_operations / stocktake_lines mirror the local tables;
--   * stock_movements gains operation_id and the non-sale movement kinds,
--     with sale references relaxed to nullable for operation movements;
--   * pos_apply_stock_operation applies one staged aggregate atomically;
--   * pos_sync_apply_inventory_base learns the 'stock_operation' entity.
--
-- Forward-only: no existing migration is touched.

-- ===========================================================================
-- 1. Tables
-- ===========================================================================

CREATE TABLE public.stock_operations (
  customer_id   uuid                     NOT NULL,
  id            text                     NOT NULL,
  kind          text                     NOT NULL,
  status        text                     NOT NULL,
  store_id      text                     NOT NULL,
  to_store_id   text,
  notes         text,
  created_by    text                     NOT NULL,
  created_at    timestamp with time zone NOT NULL,
  posted_at     timestamp with time zone,
  received_at   timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT stock_operations_pkey PRIMARY KEY (customer_id, id),
  CONSTRAINT stock_operations_customer_fkey FOREIGN KEY (customer_id)
    REFERENCES public.customers(id) ON DELETE RESTRICT,
  CONSTRAINT stock_operations_store_fkey FOREIGN KEY (customer_id, store_id)
    REFERENCES public.stores(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT stock_operations_to_store_fkey
    FOREIGN KEY (customer_id, to_store_id)
    REFERENCES public.stores(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT stock_operations_actor_fkey FOREIGN KEY (customer_id, created_by)
    REFERENCES public.pos_users(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT stock_operations_kind_check
    CHECK (kind IN ('ADJUSTMENT', 'TRANSFER', 'STOCKTAKE')),
  CONSTRAINT stock_operations_status_check
    CHECK (status IN ('DRAFT', 'POSTED', 'CANCELLED')),
  CONSTRAINT stock_operations_transfer_target
    CHECK ((kind = 'TRANSFER') = (to_store_id IS NOT NULL))
);

CREATE TABLE public.stocktake_lines (
  customer_id          uuid NOT NULL,
  operation_id         text NOT NULL,
  product_id           text NOT NULL,
  counted_milliunits   bigint NOT NULL,
  system_milliunits    bigint NOT NULL,
  received_at          timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT stocktake_lines_pkey
    PRIMARY KEY (customer_id, operation_id, product_id),
  CONSTRAINT stocktake_lines_customer_fkey FOREIGN KEY (customer_id)
    REFERENCES public.customers(id) ON DELETE RESTRICT,
  CONSTRAINT stocktake_lines_operation_fkey
    FOREIGN KEY (customer_id, operation_id)
    REFERENCES public.stock_operations(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT stocktake_lines_product_fkey
    FOREIGN KEY (customer_id, product_id)
    REFERENCES public.pos_products(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT stocktake_lines_counted_nonneg CHECK (counted_milliunits >= 0),
  CONSTRAINT stocktake_lines_system_nonneg CHECK (system_milliunits >= 0)
);

CREATE INDEX stock_operations_store
  ON public.stock_operations (customer_id, store_id, received_at);
CREATE INDEX stocktake_lines_product
  ON public.stocktake_lines (customer_id, product_id);

ALTER TABLE public.stock_operations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.stocktake_lines ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.stock_operations FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.stocktake_lines FROM PUBLIC, anon, authenticated;
GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE public.stock_operations TO service_role;
GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE public.stocktake_lines TO service_role;
GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE public.stock_operations TO postgres;
GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE public.stocktake_lines TO postgres;

DROP TRIGGER IF EXISTS touch_received_at ON public.stock_operations;
CREATE TRIGGER touch_received_at
  BEFORE UPDATE ON public.stock_operations
  FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

-- ===========================================================================
-- 2. stock_movements: operation linkage and non-sale kinds
-- ===========================================================================

ALTER TABLE public.stock_movements
  ALTER COLUMN sale_id DROP NOT NULL,
  ALTER COLUMN sale_item_id DROP NOT NULL,
  ADD COLUMN operation_id text;

ALTER TABLE public.stock_movements
  DROP CONSTRAINT stock_movements_kind_check,
  ADD CONSTRAINT stock_movements_kind_check CHECK (kind IN (
    'SALE_DEDUCTION', 'VOID_RESTORATION',
    'ADJUSTMENT_IN', 'ADJUSTMENT_OUT',
    'TRANSFER_OUT', 'TRANSFER_IN',
    'STOCKTAKE_IN', 'STOCKTAKE_OUT',
    'PURCHASE_RECEIPT', 'SALE_RETURN')),
  ADD CONSTRAINT stock_movements_operation_fkey
    FOREIGN KEY (customer_id, operation_id)
    REFERENCES public.stock_operations(customer_id, id) ON DELETE RESTRICT,
  ADD CONSTRAINT stock_movements_source_present CHECK (
    (kind IN ('SALE_DEDUCTION', 'VOID_RESTORATION')
      AND sale_item_id IS NOT NULL AND operation_id IS NULL)
    OR (kind NOT IN ('SALE_DEDUCTION', 'VOID_RESTORATION')
      AND operation_id IS NOT NULL AND sale_item_id IS NULL));

CREATE INDEX stock_movements_operation
  ON public.stock_movements (customer_id, operation_id);

-- ===========================================================================
-- 3. pos_apply_stock_operation helper
-- ===========================================================================

-- Apply one staged stock_operation aggregate: the operation header, its
-- stocktake count lines and the immutable movement rows it produced, plus
-- the store_inventory balance updates those movements imply. Everything
-- runs inside the caller's per-row block, so any failure rolls the whole
-- aggregate back — an operation can never be marked POSTED while its stock
-- did not move, and a replay can never double-apply a movement.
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
BEGIN
  IF p_customer IS NULL OR p_entity_id IS NULL OR p_actor_id IS NULL THEN
    RAISE EXCEPTION 'Stock operation requires tenant, id, and actor.';
  END IF;
  IF v_kind NOT IN ('ADJUSTMENT', 'TRANSFER', 'STOCKTAKE')
     OR v_status NOT IN ('DRAFT', 'POSTED', 'CANCELLED') THEN
    RAISE EXCEPTION 'Stock operation has an invalid kind or status.';
  END IF;
  IF v_kind = 'TRANSFER' AND v_to_store_id IS NULL THEN
    RAISE EXCEPTION 'A transfer needs a destination store.';
  END IF;
  IF v_kind <> 'TRANSFER' AND v_to_store_id IS NOT NULL THEN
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
    -- Immutable identity: a replay must restate the same operation, never
    -- rewrite what was posted.
    IF v_existing.kind <> v_kind
       OR v_existing.store_id <> v_store_id
       OR v_existing.to_store_id IS DISTINCT FROM v_to_store_id
       OR v_existing.created_by <> v_created_by
       OR v_existing.created_at <> v_created_at THEN
      RAISE EXCEPTION 'STOCK_OPERATION_IDENTITY_CONFLICT: immutable operation data differs.';
    END IF;
    -- POSTED and CANCELLED are terminal. A stale DRAFT/CANCELLED payload
    -- arriving after the fact cannot regress the operation.
    v_effective_status := CASE
      WHEN v_existing.status = 'POSTED' THEN 'POSTED'
      WHEN v_existing.status = 'CANCELLED' THEN 'CANCELLED'
      ELSE v_status END;
  ELSE
    v_effective_status := v_status;
  END IF;

  INSERT INTO public.stock_operations (
    customer_id, id, kind, status, store_id, to_store_id, notes,
    created_by, created_at, posted_at, received_at)
  VALUES (
    p_customer, p_entity_id, v_kind, v_effective_status, v_store_id,
    v_to_store_id, v_notes, v_created_by, v_created_at,
    CASE WHEN v_effective_status = 'POSTED'
         THEN COALESCE(v_posted_at, now()) ELSE v_posted_at END,
    now())
  ON CONFLICT (customer_id, id) DO UPDATE SET
    status = EXCLUDED.status,
    posted_at = COALESCE(
      public.stock_operations.posted_at, EXCLUDED.posted_at),
    notes = EXCLUDED.notes,
    received_at = now();

  -- Count lines are written once with the draft and never change.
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

  -- Movements only exist for a POSTED operation. The global sequence
  -- advisory lock keeps cloud_seq allocation and balance updates in commit
  -- order across tenants — the same discipline pos_apply_stock_movement uses.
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
      -- Deterministic id: a replay restates the same row. Verify the
      -- immutable fields instead of inserting a second copy.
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
    IF NOT FOUND AND v_mkind = 'TRANSFER_IN' AND v_kind = 'TRANSFER' THEN
      -- A transfer destination may not have a stock row yet; the local
      -- writer creates one inheriting the source reorder threshold. Mirror
      -- that here so every device converges on the same row.
      INSERT INTO public.store_inventory (
        id, customer_id, store_id, product_id,
        on_hand_milliunits, reorder_milliunits,
        movement_sync_seq, created_at, updated_at, received_at)
      SELECT 'si-sync-' || p_entity_id || '-' || v_mprod,
             p_customer, v_mstore, v_mprod, 0,
             COALESCE((
               SELECT si.reorder_milliunits FROM public.store_inventory si
               WHERE si.customer_id = p_customer
                 AND si.store_id = v_store_id
                 AND si.product_id = v_mprod
                 AND si.deleted_at IS NULL), 0),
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

    UPDATE public.store_inventory
    SET on_hand_milliunits = v_next,
        movement_sync_seq = v_seq,
        updated_at = now()
    WHERE customer_id = p_customer AND id = v_stock.id;

    INSERT INTO public.stock_movements (
      customer_id, id, sale_id, sale_item_id, operation_id, kind,
      store_id, product_id, quantity_milliunits,
      occurred_at, created_at, created_by, cloud_seq, status, received_at)
    VALUES (
      p_customer, v_mvid, NULL, NULL, p_entity_id, v_mkind,
      v_mstore, v_mprod, v_mqty,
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
-- 4. pos_sync_apply_inventory_base learns 'stock_operation'
-- ===========================================================================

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
  sale_row         record;
  cat_row          record;
  user_row         record;
  pl_row           text;
  perms            jsonb;
  skipped          int := 0;
  v_actor_id       text;
  v_actor_role     text;
  v_actor_perms    jsonb;
  v_existing_role  text;
  v_entry_status   text;
  v_new_active     bool;
  v_new_deleted    timestamptz;
  v_defer_reason   text;
  v_product_updated_at timestamptz;
  -- Finance attribution: creator, completer and deleter are resolved
  -- independently through their own staged grant digests.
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
  v_row_count      int;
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
        WHEN 'store'             THEN 2
        WHEN 'product_image'     THEN 3
        WHEN 'store_inventory'   THEN 4
        WHEN 'stock_operation'    THEN 5
        WHEN 'finance_category'  THEN 5
        WHEN 'shift'             THEN 6
        WHEN 'sale'              THEN 7
        WHEN 'cash_movement'     THEN 8
        WHEN 'void_request'      THEN 9
        WHEN 'finance_entry'     THEN 10
        WHEN 'picklist'          THEN 11
        WHEN 'picklist_item'     THEN 12
        ELSE 13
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
      IF upper(rec.operation) = 'DELETE'
         AND rec.entity_type <> 'finance_category' THEN
        RAISE EXCEPTION 'A device cannot delete a cloud record.';
      END IF;

      -- A training account's money stays on the till that rang it up. The
      -- actor is now the resolved grant user, never a payload claim.
      IF rec.entity_type IN (
           'sale', 'shift', 'cash_movement', 'void_request', 'finance_entry') THEN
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
        PERFORM public.pos_create_sale(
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
          rec.entity_id);

      ELSIF rec.entity_type = 'cash_movement' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'register');
        mv := rec.payload->'cash_movement';
        IF mv IS NULL OR jsonb_typeof(mv) <> 'object' THEN
          RAISE EXCEPTION 'Cash movement payload is missing.';
        END IF;
        shift_id := public.pos_ensure_shift(
          p_customer, v_actor_id, NULL);
        PERFORM public.pos_add_cash_movement(
          p_customer,
          v_actor_id,
          shift_id,
          upper(COALESCE(mv->>'type', '')),
          abs(COALESCE((mv->>'amount_minor_units')::bigint, 0)),
          mv->>'reason',
          NULLIF(mv->>'photo', ''),
          rec.entity_id,
          NULLIF(mv->>'source_finance_entry_id', ''));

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
          is_active, created_at, updated_at)
        VALUES (
          rec.entity_id, p_customer, btrim(pr->>'name'), pr->>'code', pr->>'category',
          pr->>'unit', COALESCE((pr->>'selling_price_minor_units')::bigint, 0),
          COALESCE((pr->>'bought_price_minor_units')::bigint, 0),
          COALESCE((pr->>'is_active')::int, 1),
          COALESCE((pr->>'created_at')::timestamptz, now()),
          COALESCE((pr->>'updated_at')::timestamptz, now()))
        ON CONFLICT (customer_id, id) DO UPDATE SET
          name                     = EXCLUDED.name,
          code                     = EXCLUDED.code,
          category                 = EXCLUDED.category,
          unit                     = EXCLUDED.unit,
          selling_price_minor_units = EXCLUDED.selling_price_minor_units,
          bought_price_minor_units  = COALESCE(
            (pr->>'bought_price_minor_units')::bigint,
            public.pos_products.bought_price_minor_units),
          is_active                = EXCLUDED.is_active,
          updated_at               = EXCLUDED.updated_at
        WHERE public.pos_products.updated_at IS NULL
           OR public.pos_products.updated_at < EXCLUDED.updated_at;

      ELSIF rec.entity_type = 'finance_category' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'finance');
        IF upper(rec.operation) = 'DELETE' THEN
          IF NOT EXISTS (SELECT 1 FROM public.pos_finance_categories
                         WHERE customer_id = p_customer AND id = rec.entity_id) THEN
            NULL;
          ELSE
            UPDATE public.pos_finance_categories
            SET deleted_at = COALESCE(deleted_at, now())
            WHERE customer_id = p_customer AND id = rec.entity_id;
            PERFORM public.pos_delete_finance_category(
              p_customer, rec.entity_id, v_actor_id);
          END IF;
        ELSE
          fc := rec.payload->'finance_category';
          IF fc IS NULL OR jsonb_typeof(fc) <> 'object' THEN
            RAISE EXCEPTION 'Finance category payload is missing.';
          END IF;
          IF NULLIF(fc->>'name', '') IS NULL THEN
            RAISE EXCEPTION 'A person needs a name.';
          END IF;
          INSERT INTO public.pos_finance_categories (
            id, customer_id, name, created_at, updated_at, deleted_at)
          VALUES (
            rec.entity_id, p_customer, fc->>'name',
            COALESCE((fc->>'created_at')::timestamptz, now()),
            COALESCE((fc->>'updated_at')::timestamptz, now()),
            (fc->>'deleted_at')::timestamptz)
          ON CONFLICT (customer_id, id) DO UPDATE SET
            name       = EXCLUDED.name,
            deleted_at = EXCLUDED.deleted_at,
            updated_at = EXCLUDED.updated_at
          WHERE public.pos_finance_categories.updated_at IS NULL
             OR public.pos_finance_categories.updated_at < EXCLUDED.updated_at;
        END IF;

      ELSIF rec.entity_type = 'finance_entry' THEN
        fe := rec.payload->'finance_entry';
        IF fe IS NULL OR jsonb_typeof(fe) <> 'object' THEN
          RAISE EXCEPTION 'Finance entry payload is missing.';
        END IF;

        -- The CREATOR is resolved through the grant staged under the payload's
        -- created_by key (falling back to the row's primary grant). The key
        -- only selects the digest; the resolved user id is what is recorded.
        SELECT g.user_id, g.role, g.permissions
          INTO v_created_id, v_created_role, v_created_perms
        FROM public.pos_resolve_staged_actor(
          p_customer, rec.actor_grant_hashes,
          fe->>'created_by', rec.actor_grant_hash,
          p_device_fingerprint) g;
        IF v_created_id IS NULL THEN
          UPDATE public.sync_mirror
          SET apply_error =
                'ACTOR_AUTH_REQUIRED: creator grant is expired, revoked, or invalid.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        PERFORM public.pos_require_feature(p_customer, v_created_id, 'finance');

        -- The payload's final status is NOT the whole story: creation,
        -- completion and deletion are three independently authorized acts
        -- that can ALL happen while the device is offline. Replay each one
        -- through its own locked RPC with its own resolved actor, so
        -- created_by stays the creator, completed_by/completed_at (and the
        -- FINANCE_COMPLETED audit) belong to the completer, and the delete —
        -- with its own audit — belongs to the deleter.
        v_req_status := upper(COALESCE(fe->>'status', ''));
        -- A completion is requested by a COMPLETED final status, or by a
        -- DELETED final status whose row still carries completed_by (the
        -- local ledger only sets that column inside markCompleted, so its
        -- presence proves the completion happened before the delete).
        v_want_complete := v_req_status = 'COMPLETED'
           OR (v_req_status = 'DELETED'
               AND NULLIF(fe->>'completed_by', '') IS NOT NULL);
        v_want_delete := v_req_status = 'DELETED';

        -- Resolve the COMPLETER through the grant staged under completed_by
        -- (NULL key falls back to the row's primary grant, preserving the
        -- single-actor behaviour for legacy payloads). Resolve BEFORE writing
        -- so a missing grant defers the whole row instead of half-applying it.
        IF v_want_complete THEN
          SELECT g.user_id, g.role, g.permissions
            INTO v_completer_id, v_completer_role, v_completer_perms
          FROM public.pos_resolve_staged_actor(
            p_customer, rec.actor_grant_hashes,
            NULLIF(fe->>'completed_by', ''),
            rec.actor_grant_hash, p_device_fingerprint) g;
          IF v_completer_id IS NULL THEN
            UPDATE public.sync_mirror
            SET apply_error =
                  'ACTOR_AUTH_REQUIRED: completion grant is expired, revoked, or invalid.',
                received_at = now()
            WHERE customer_id = p_customer
              AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
            deferred := deferred + 1;
            CONTINUE;
          END IF;
          PERFORM public.pos_require_feature(p_customer, v_completer_id, 'finance');
        ELSE
          v_completer_id := NULL;
        END IF;

        -- Resolve the DELETER independently: deleted_by first, then
        -- completed_by for rows written before the column existed, then the
        -- primary grant — the same fallback chain as before, but now it is a
        -- separate actor slot rather than the row's only transition.
        IF v_want_delete THEN
          SELECT g.user_id, g.role, g.permissions
            INTO v_deleter_id, v_deleter_role, v_deleter_perms
          FROM public.pos_resolve_staged_actor(
            p_customer, rec.actor_grant_hashes,
            COALESCE(NULLIF(fe->>'deleted_by', ''),
                     NULLIF(fe->>'completed_by', '')),
            rec.actor_grant_hash, p_device_fingerprint) g;
          IF v_deleter_id IS NULL THEN
            UPDATE public.sync_mirror
            SET apply_error =
                  'ACTOR_AUTH_REQUIRED: deletion grant is expired, revoked, or invalid.',
                received_at = now()
            WHERE customer_id = p_customer
              AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
            deferred := deferred + 1;
            CONTINUE;
          END IF;
          PERFORM public.pos_require_feature(p_customer, v_deleter_id, 'finance');
        ELSE
          v_deleter_id := NULL;
        END IF;

        SELECT id, deleted_at INTO cat_row FROM public.pos_finance_categories
        WHERE customer_id = p_customer AND id = COALESCE(fe->>'category_id', '');
        IF NOT FOUND THEN
          -- The person has not landed yet: leave it PENDING for the next pass.
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: finance category has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF cat_row.deleted_at IS NOT NULL THEN
          RAISE EXCEPTION 'The person this collection belongs to is in the recycle bin.';
        END IF;
        -- Client-supplied status/completed_at/completed_by/created_by are
        -- ignored for the WRITE: created_by is the resolved creator, and a new
        -- row is always PENDING until the locked RPCs transition it.
        INSERT INTO public.pos_finance_entries (
          id, customer_id, category_id, source, amount_minor_units, description,
          status, entry_date, created_at, created_by, completed_at, completed_by,
          updated_at, payment_method)
        VALUES (
          rec.entity_id, p_customer, cat_row.id,
          COALESCE(fe->>'source', ''),
          COALESCE((fe->>'amount_minor_units')::bigint, 0),
          fe->>'description',
          'PENDING',
          COALESCE((fe->>'entry_date')::timestamptz, now()),
          COALESCE((fe->>'created_at')::timestamptz, now()),
          v_created_id,
          NULL,
          NULL,
          COALESCE((fe->>'updated_at')::timestamptz, now()),
          NULLIF(fe->>'payment_method', ''))
        ON CONFLICT (customer_id, id) DO UPDATE SET
          source             = EXCLUDED.source,
          amount_minor_units = EXCLUDED.amount_minor_units,
          description        = EXCLUDED.description,
          entry_date         = EXCLUDED.entry_date,
          payment_method     = EXCLUDED.payment_method,
          updated_at         = EXCLUDED.updated_at
        WHERE public.pos_finance_entries.status = 'PENDING'
          AND (public.pos_finance_entries.updated_at IS NULL
               OR public.pos_finance_entries.updated_at < EXCLUDED.updated_at);

        SELECT status INTO v_entry_status FROM public.pos_finance_entries
        WHERE customer_id = p_customer AND id = rec.entity_id;

        -- Replay the requested transitions in order. Each RPC re-locks the
        -- entry row, re-checks the actor's live permissions, writes its own
        -- audit row, and is idempotent against the device-pushed cash legs
        -- (one deposit and one reversal per collection, never two).
        IF v_want_complete AND v_entry_status = 'PENDING' THEN
          PERFORM public.pos_complete_finance(
            p_customer, v_completer_id, rec.entity_id);
          SELECT status INTO v_entry_status FROM public.pos_finance_entries
          WHERE customer_id = p_customer AND id = rec.entity_id;
        END IF;
        IF v_want_delete AND v_entry_status IS DISTINCT FROM 'DELETED' THEN
          -- A pre-20261204 device queued its reversal without the collection
          -- link. If more than one unlinked reversal matches this collection,
          -- deleting would either duplicate the money or require a guess.
          -- Leave the row PENDING with a durable marker; the payload and the
          -- movements stay exactly as they are for operator resolution.
          SELECT count(*) INTO v_legacy_count
          FROM public.pos_legacy_reversal_candidates(
            p_customer, rec.entity_id, v_deleter_id);
          IF v_legacy_count > 1 THEN
            UPDATE public.sync_mirror
            SET apply_error = 'LEGACY_REVERSAL_AMBIGUOUS: ' || v_legacy_count
                  || ' unlinked reversal movements match this collection; link the correct movement before retrying.',
                applied_at = NULL,
                received_at = now()
            WHERE customer_id = p_customer
              AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
            deferred := deferred + 1;
            CONTINUE;
          END IF;
          PERFORM public.pos_delete_finance_entry(
            p_customer, v_deleter_id, rec.entity_id);
        END IF;

      -- =====================================================================
      -- Warehouse picklists
      -- =====================================================================

      ELSIF rec.entity_type = 'picklist' THEN
        PERFORM public.pos_require_any_feature(
          p_customer, v_actor_id, ARRAY['warehouse', 'warehouse_fill']);
        pk := rec.payload->'picklist';
        IF pk IS NULL OR jsonb_typeof(pk) <> 'object' THEN
          RAISE EXCEPTION 'Picklist payload is missing.';
        END IF;
        IF NULLIF(pk->>'customer_name', '') IS NULL THEN
          RAISE EXCEPTION 'A picklist needs a customer name.';
        END IF;
        INSERT INTO public.picklists (
          id, customer_id, customer_name, status, created_by,
          created_at, updated_at, deleted_at, received_at)
        VALUES (
          rec.entity_id, p_customer, pk->>'customer_name',
          upper(COALESCE(NULLIF(pk->>'status', ''), 'PENDING')),
          v_actor_id,
          COALESCE((pk->>'created_at')::timestamptz, now()),
          COALESCE((pk->>'updated_at')::timestamptz, now()),
          NULLIF(pk->>'deleted_at', '')::timestamptz,
          now())
        ON CONFLICT (customer_id, id) DO UPDATE SET
          customer_name = EXCLUDED.customer_name,
          status        = EXCLUDED.status,
          updated_at    = EXCLUDED.updated_at,
          deleted_at    = COALESCE(EXCLUDED.deleted_at, public.picklists.deleted_at)
        WHERE public.picklists.updated_at IS NULL
           OR public.picklists.updated_at < EXCLUDED.updated_at;

      ELSIF rec.entity_type = 'picklist_item' THEN
        PERFORM public.pos_require_any_feature(
          p_customer, v_actor_id, ARRAY['warehouse', 'warehouse_fill']);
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
        INSERT INTO public.picklist_items (
          id, customer_id, picklist_id, product_name, requested_qty,
          taken_qty, unit, unit_price_minor_units, line_total_minor_units,
          updated_at, deleted_at, received_at)
        VALUES (
          rec.entity_id, p_customer, pl_row,
          COALESCE(pi->>'product_name', ''),
          COALESCE((pi->>'requested_qty')::int, 0),
          COALESCE((pi->>'taken_qty')::int, 0),
          COALESCE(pi->>'unit', ''),
          COALESCE((pi->>'unit_price_minor_units')::int, 0),
          COALESCE((pi->>'line_total_minor_units')::int, 0),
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
          id, customer_id, name, created_at, updated_at, deleted_at, received_at)
        VALUES (
          rec.entity_id, p_customer, btrim(st->>'name'),
          COALESCE((st->>'created_at')::timestamptz, now()),
          COALESCE((st->>'updated_at')::timestamptz, now()),
          NULLIF(st->>'deleted_at', '')::timestamptz,
          now())
        ON CONFLICT (id) DO UPDATE SET
          name       = EXCLUDED.name,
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
        INSERT INTO public.product_images (
          customer_id, product_id, image_data,
          created_at, updated_at, deleted_at, received_at)
        VALUES (
          p_customer, pimg->>'product_id', NULLIF(pimg->>'image_data', ''),
          COALESCE((pimg->>'created_at')::timestamptz, now()),
          COALESCE((pimg->>'updated_at')::timestamptz, now()),
          NULLIF(pimg->>'deleted_at', '')::timestamptz,
          now())
        ON CONFLICT (customer_id, product_id) DO UPDATE SET
          image_data = EXCLUDED.image_data,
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
        IF COALESCE(so->>'kind', '') NOT IN ('ADJUSTMENT', 'TRANSFER', 'STOCKTAKE')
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
            -- TRANSFER_IN legitimately has no stock row yet: the apply
            -- helper creates the destination row, so it must not defer.
            AND upper(COALESCE(mv.value->>'kind', '')) <> 'TRANSFER_IN'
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
