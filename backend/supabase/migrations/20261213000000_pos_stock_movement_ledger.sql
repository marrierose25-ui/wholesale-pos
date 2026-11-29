-- POS inventory phase: durable, idempotent cloud stock movements.
--
-- The sale line is the stable business identity. Every inventory-linked line
-- can therefore have at most one deduction and one void restoration:
--   stock:<sale_item_id>:deduct
--   stock:<sale_item_id>:restore
-- Balances remain in store_inventory; this ledger is the audit/feed/conflict
-- record, not a second independently mutable balance.

ALTER TABLE public.store_inventory
  ADD COLUMN movement_sync_seq bigint NOT NULL DEFAULT 0,
  ADD CONSTRAINT store_inventory_movement_sync_seq_nonneg
    CHECK (movement_sync_seq >= 0);

CREATE SEQUENCE public.stock_movements_cloud_seq_seq AS bigint MINVALUE 1 START 1;

CREATE TABLE public.stock_movements (
  customer_id            uuid                     NOT NULL,
  id                     text                     NOT NULL,
  sale_id                text                     NOT NULL,
  sale_item_id           text                     NOT NULL,
  kind                   text                     NOT NULL,
  store_id               text                     NOT NULL,
  product_id             text                     NOT NULL,
  quantity_milliunits    bigint                   NOT NULL,
  occurred_at            timestamp with time zone NOT NULL,
  created_at             timestamp with time zone NOT NULL DEFAULT now(),
  created_by             text,
  cloud_seq              bigint,
  status                 text                     NOT NULL DEFAULT 'APPLIED',
  rejection_reason       text,
  received_at            timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT stock_movements_pkey PRIMARY KEY (customer_id, id),
  CONSTRAINT stock_movements_customer_fkey FOREIGN KEY (customer_id)
    REFERENCES public.customers(id) ON DELETE RESTRICT,
  CONSTRAINT stock_movements_sale_fkey FOREIGN KEY (customer_id, sale_id)
    REFERENCES public.sales(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT stock_movements_sale_item_fkey
    FOREIGN KEY (customer_id, sale_item_id)
    REFERENCES public.sale_items(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT stock_movements_store_fkey FOREIGN KEY (customer_id, store_id)
    REFERENCES public.stores(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT stock_movements_product_fkey FOREIGN KEY (customer_id, product_id)
    REFERENCES public.pos_products(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT stock_movements_actor_fkey FOREIGN KEY (customer_id, created_by)
    REFERENCES public.pos_users(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT stock_movements_kind_check
    CHECK (kind IN ('SALE_DEDUCTION', 'VOID_RESTORATION')),
  CONSTRAINT stock_movements_quantity_positive
    CHECK (quantity_milliunits > 0),
  CONSTRAINT stock_movements_status_check
    CHECK (status IN ('APPLIED', 'REJECTED')),
  CONSTRAINT stock_movements_cloud_seq_positive CHECK (cloud_seq > 0),
  CONSTRAINT stock_movements_applied_has_sequence
    CHECK ((status = 'APPLIED' AND cloud_seq IS NOT NULL)
        OR (status = 'REJECTED' AND cloud_seq IS NULL)),
  CONSTRAINT stock_movements_rejection_reason_present
    CHECK ((status = 'APPLIED' AND rejection_reason IS NULL)
        OR (status = 'REJECTED' AND NULLIF(btrim(rejection_reason), '') IS NOT NULL))
);

CREATE UNIQUE INDEX stock_movements_sale_line_kind
  ON public.stock_movements (customer_id, sale_item_id, kind);
CREATE UNIQUE INDEX stock_movements_cloud_seq
  ON public.stock_movements (cloud_seq);
CREATE INDEX stock_movements_sale
  ON public.stock_movements (customer_id, sale_id);
CREATE INDEX stock_movements_store_product
  ON public.stock_movements (customer_id, store_id, product_id, cloud_seq);
CREATE INDEX stock_movements_rejected
  ON public.stock_movements (customer_id, status, created_at)
  WHERE status = 'REJECTED';

CREATE TABLE public.inventory_sync_conflicts (
  customer_id          uuid                     NOT NULL,
  id                   text                     NOT NULL,
  movement_id          text                     NOT NULL,
  sale_id              text                     NOT NULL,
  sale_item_id         text                     NOT NULL,
  kind                 text                     NOT NULL,
  store_id             text                     NOT NULL,
  product_id           text                     NOT NULL,
  requested_milliunits bigint                   NOT NULL,
  available_milliunits bigint,
  reason_code          text                     NOT NULL,
  details              text                     NOT NULL,
  status               text                     NOT NULL DEFAULT 'OPEN',
  resolution_note      text,
  resolved_by          text,
  resolved_at          timestamp with time zone,
  created_at           timestamp with time zone NOT NULL DEFAULT now(),
  received_at          timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT inventory_sync_conflicts_pkey PRIMARY KEY (customer_id, id),
  CONSTRAINT inventory_sync_conflicts_customer_fkey FOREIGN KEY (customer_id)
    REFERENCES public.customers(id) ON DELETE RESTRICT,
  CONSTRAINT inventory_sync_conflicts_movement_fkey
    FOREIGN KEY (customer_id, movement_id)
    REFERENCES public.stock_movements(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT inventory_sync_conflicts_sale_fkey FOREIGN KEY (customer_id, sale_id)
    REFERENCES public.sales(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT inventory_sync_conflicts_sale_item_fkey
    FOREIGN KEY (customer_id, sale_item_id)
    REFERENCES public.sale_items(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT inventory_sync_conflicts_store_fkey
    FOREIGN KEY (customer_id, store_id)
    REFERENCES public.stores(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT inventory_sync_conflicts_product_fkey
    FOREIGN KEY (customer_id, product_id)
    REFERENCES public.pos_products(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT inventory_sync_conflicts_resolver_fkey
    FOREIGN KEY (customer_id, resolved_by)
    REFERENCES public.pos_users(customer_id, id) ON DELETE RESTRICT,
  CONSTRAINT inventory_sync_conflicts_movement_unique UNIQUE (customer_id, movement_id),
  CONSTRAINT inventory_sync_conflicts_quantity_positive
    CHECK (requested_milliunits > 0),
  CONSTRAINT inventory_sync_conflicts_available_nonneg
    CHECK (available_milliunits IS NULL OR available_milliunits >= 0),
  CONSTRAINT inventory_sync_conflicts_status_check
    CHECK (status IN ('OPEN', 'RESOLVED')),
  CONSTRAINT inventory_sync_conflicts_resolution_present
    CHECK ((status = 'OPEN' AND resolved_at IS NULL AND resolved_by IS NULL)
        OR (status = 'RESOLVED' AND resolved_at IS NOT NULL
            AND resolved_by IS NOT NULL
            AND NULLIF(btrim(resolution_note), '') IS NOT NULL))
);

CREATE INDEX inventory_sync_conflicts_open
  ON public.inventory_sync_conflicts (customer_id, status, created_at DESC);
CREATE INDEX inventory_sync_conflicts_sale
  ON public.inventory_sync_conflicts (customer_id, sale_id);

ALTER TABLE public.stock_movements ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.inventory_sync_conflicts ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.stock_movements FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.inventory_sync_conflicts FROM PUBLIC, anon, authenticated;
GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE public.stock_movements TO service_role;
GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE public.inventory_sync_conflicts TO service_role;
REVOKE ALL ON TABLE public.stock_movements FROM postgres;
REVOKE ALL ON TABLE public.inventory_sync_conflicts FROM postgres;
GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE public.stock_movements TO postgres;
GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE public.inventory_sync_conflicts TO postgres;

-- Once a stock row has movement history, an absolute snapshot must never replace
-- its balance. Opening stock (sequence zero) remains compatible with the
-- existing inventory wizard and pre-ledger history. The movement helper opts in
-- with a transaction-local flag; inventory sync may still update metadata, but
-- a stale absolute balance is discarded by this trigger.
CREATE OR REPLACE FUNCTION public.pos_guard_store_inventory_movement()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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
  IF OLD.movement_sync_seq > 0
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

DROP TRIGGER IF EXISTS store_inventory_movement_guard ON public.store_inventory;
CREATE TRIGGER store_inventory_movement_guard
  BEFORE INSERT OR UPDATE ON public.store_inventory
  FOR EACH ROW EXECUTE FUNCTION public.pos_guard_store_inventory_movement();

CREATE OR REPLACE FUNCTION public.pos_record_inventory_conflict(
  p_customer            uuid,
  p_movement_id         text,
  p_sale_id             text,
  p_sale_item_id        text,
  p_kind                text,
  p_store_id            text,
  p_product_id          text,
  p_requested           bigint,
  p_available           bigint,
  p_reason_code         text,
  p_details             text
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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

-- Apply one line movement in the caller's transaction. A global transaction
-- advisory lock makes sequence allocation and stock updates commit in the same
-- order across tenants, so the cloud_seq feed cannot skip a lower sequence whose
-- transaction committed late.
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
    v_quantity := v_line.billing_quantity_milliunits;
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
      v_quantity := v_line.billing_quantity_milliunits;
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

  INSERT INTO public.stock_movements (
    customer_id, id, sale_id, sale_item_id, kind, store_id, product_id,
    quantity_milliunits, occurred_at, created_by, cloud_seq)
  VALUES (
    p_customer, v_id, p_sale_id, p_sale_item_id, p_kind, v_store_id,
    v_product_id, v_quantity, COALESCE(p_occurred_at, now()), p_actor,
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

REVOKE ALL ON FUNCTION public.pos_guard_store_inventory_movement()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.pos_record_inventory_conflict(
  uuid, text, text, text, text, text, text, bigint, bigint, text, text)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.pos_apply_stock_movement(
  uuid, text, text, text, text, timestamp with time zone)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_guard_store_inventory_movement() TO service_role, postgres;
GRANT EXECUTE ON FUNCTION public.pos_record_inventory_conflict(
  uuid, text, text, text, text, text, text, bigint, bigint, text, text)
  TO service_role, postgres;
GRANT EXECUTE ON FUNCTION public.pos_apply_stock_movement(
  uuid, text, text, text, text, timestamp with time zone)
  TO service_role, postgres;
REVOKE ALL ON SEQUENCE public.stock_movements_cloud_seq_seq FROM PUBLIC, anon, authenticated;
GRANT USAGE, SELECT ON SEQUENCE public.stock_movements_cloud_seq_seq TO service_role, postgres;
