-- ROUND 3 DATA (schema v50). Additive only. No table rebuilds.

ALTER TABLE public.pos_products
  ADD COLUMN IF NOT EXISTS workers_price_minor_units bigint NOT NULL DEFAULT 0
    CHECK (workers_price_minor_units >= 0);

ALTER TABLE public.bulk_orders
  ADD COLUMN IF NOT EXISTS paid_step_at timestamptz,
  ADD COLUMN IF NOT EXISTS paid_step_by text;

ALTER TABLE public.cash_movements
  ADD COLUMN IF NOT EXISTS void_status text
    CHECK (void_status IN ('PENDING', 'APPROVED', 'REJECTED')),
  ADD COLUMN IF NOT EXISTS void_reason text,
  ADD COLUMN IF NOT EXISTS void_requested_by text,
  ADD COLUMN IF NOT EXISTS void_requested_at timestamptz,
  ADD COLUMN IF NOT EXISTS voided_by text,
  ADD COLUMN IF NOT EXISTS voided_at timestamptz;

ALTER TABLE public.sales
  ADD COLUMN IF NOT EXISTS edited_at timestamptz,
  ADD COLUMN IF NOT EXISTS edit_count integer NOT NULL DEFAULT 0;



-- B4: the sale-edit ledger is tenant-scoped exactly like sale_payments: the
-- PK is (customer_id, id), lookups filter by customer, and RLS is enabled
-- with the same grant shape (only service tools reach these tables).
CREATE TABLE IF NOT EXISTS public.sale_revisions (
  id text NOT NULL,
  customer_id uuid NOT NULL,
  sale_id text NOT NULL,
  revision_no integer NOT NULL,
  edited_by text NOT NULL,
  edited_at timestamptz NOT NULL,
  kind text NOT NULL CHECK (kind IN ('ITEMS', 'PAYMENTS', 'RETURN')),
  before_json jsonb NOT NULL,
  after_json jsonb NOT NULL,
  note text,
  received_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT sale_revisions_pkey PRIMARY KEY (customer_id, id),
  CONSTRAINT sale_revisions_customer_id_fkey FOREIGN KEY (customer_id)
    REFERENCES public.customers(id),
  CONSTRAINT sale_revisions_sale_fkey FOREIGN KEY (customer_id, sale_id)
    REFERENCES public.sales(customer_id, id) ON DELETE CASCADE,
  CONSTRAINT sale_revisions_sale_rev_unique UNIQUE (customer_id, sale_id, revision_no)
);

ALTER TABLE public.sale_revisions ENABLE ROW LEVEL SECURITY;

CREATE INDEX IF NOT EXISTS sale_revisions_customer_sale
  ON public.sale_revisions USING btree (customer_id, sale_id);

CREATE TRIGGER touch_received_at
  BEFORE UPDATE ON public.sale_revisions
  FOR EACH ROW
  EXECUTE FUNCTION public.pos_touch_received_at();

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE "public"."sale_revisions" TO "service_role";
REVOKE ALL ON TABLE "public"."sale_revisions" FROM "postgres";
GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE "public"."sale_revisions" TO "postgres";
REVOKE ALL ON TABLE "public"."sale_revisions" FROM "anon", "authenticated";

CREATE TABLE IF NOT EXISTS public.sale_payment_changes (
  id text NOT NULL,
  customer_id uuid NOT NULL,
  sale_id text NOT NULL,
  revision_id text NOT NULL,
  method text NOT NULL CHECK (method IN ('CASH', 'BANK', 'LOAN')),
  delta_minor_units bigint NOT NULL CHECK (delta_minor_units <> 0),
  created_at timestamptz NOT NULL,
  user_id text NOT NULL,
  received_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT sale_payment_changes_pkey PRIMARY KEY (customer_id, id),
  CONSTRAINT sale_payment_changes_customer_id_fkey FOREIGN KEY (customer_id)
    REFERENCES public.customers(id),
  CONSTRAINT sale_payment_changes_sale_fkey FOREIGN KEY (customer_id, sale_id)
    REFERENCES public.sales(customer_id, id) ON DELETE CASCADE,
  CONSTRAINT sale_payment_changes_method_delta CHECK (delta_minor_units <> 0)
);

ALTER TABLE public.sale_payment_changes ENABLE ROW LEVEL SECURITY;

CREATE INDEX IF NOT EXISTS sale_payment_changes_customer_sale
  ON public.sale_payment_changes USING btree (customer_id, sale_id);

CREATE TRIGGER touch_received_at
  BEFORE UPDATE ON public.sale_payment_changes
  FOR EACH ROW
  EXECUTE FUNCTION public.pos_touch_received_at();

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE "public"."sale_payment_changes" TO "service_role";
REVOKE ALL ON TABLE "public"."sale_payment_changes" FROM "postgres";
GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE
  ON TABLE "public"."sale_payment_changes" TO "postgres";
REVOKE ALL ON TABLE "public"."sale_payment_changes" FROM "anon", "authenticated";



-- B2: Release is a one-way owner step that requires CHECK and PAID.
CREATE OR REPLACE FUNCTION public.pos_round3_bulk_release_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
BEGIN
  IF NEW.released_at IS NOT NULL AND OLD.released_at IS NULL THEN
    IF NEW.checked_at IS NULL OR NEW.paid_step_at IS NULL THEN
      RAISE EXCEPTION 'Check and mark the order paid first.';
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS pos_round3_bulk_release_guard ON public.bulk_orders;
CREATE TRIGGER pos_round3_bulk_release_guard
  BEFORE UPDATE ON public.bulk_orders
  FOR EACH ROW EXECUTE FUNCTION public.pos_round3_bulk_release_guard();

-- B2: zero-cash Paid confirmation.
CREATE OR REPLACE FUNCTION public.pos_bulk_order_mark_paid_step(
  p_customer uuid,
  p_actor text,
  p_order_id text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
BEGIN
  UPDATE public.bulk_orders
     SET paid_step_at = now(), paid_step_by = p_actor, updated_at = now()
   WHERE customer_id = p_customer AND id = p_order_id
     AND status = 'OPEN' AND checked_at IS NOT NULL
     AND paid_step_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Check and mark the order paid first.';
  END IF;
END;
$function$;

-- ===========================================================================
-- Hand-written Round 3 sections. Verbatim copies with adaptations are
-- appended by the assembly script; see assemble_round3.py.
-- ===========================================================================

-- B3: cash-movement voids. APPROVED rows leave every money sum: the drawer
-- functions re-stated below each carry the exclusion themselves.
CREATE OR REPLACE FUNCTION public.pos_cash_movement_void_request(
  p_customer uuid,
  p_actor text,
  p_movement_id text,
  p_reason text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_owner boolean;
BEGIN
  IF p_reason IS NULL OR btrim(p_reason) = '' THEN
    RAISE EXCEPTION 'A reason is required to void a cash movement.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.cash_movements
     WHERE customer_id = p_customer AND id = p_movement_id
       AND void_status IN ('PENDING', 'APPROVED')
  ) THEN
    RAISE EXCEPTION 'This movement is already voided or waiting.';
  END IF;
  SELECT role = 'OWNER' INTO v_owner
    FROM public.pos_users
   WHERE customer_id = p_customer AND id = p_actor;
  UPDATE public.cash_movements
     SET void_status = CASE WHEN COALESCE(v_owner, false) THEN 'APPROVED' ELSE 'PENDING' END,
         void_reason = p_reason,
         void_requested_by = p_actor,
         void_requested_at = now(),
         voided_by = CASE WHEN COALESCE(v_owner, false) THEN p_actor END,
         voided_at = CASE WHEN COALESCE(v_owner, false) THEN now() END
   WHERE customer_id = p_customer AND id = p_movement_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'That cash movement could not be found.';
  END IF;
END;
$function$;

CREATE OR REPLACE FUNCTION public.pos_cash_movement_void_approve(
  p_customer uuid,
  p_actor text,
  p_movement_id text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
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
END;
$function$;

CREATE OR REPLACE FUNCTION public.pos_cash_movement_void_reject(
  p_customer uuid,
  p_actor text,
  p_movement_id text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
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
$function$;

-- ===========================================================================
-- B4: the edit is applied here. Everything is recomputed from the payload's
-- lines and payments; client totals are never trusted. Stock moves through
-- the shared pos_apply_stock_operation (source_kind 'SALE_EDIT', source_id =
-- the revision id), the same poster the server uses for every other
-- adjustment, so a pushed native edit and a web edit land identically.
-- Idempotent on (customer_id, revision id): a replay is a no-op.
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
  v_collected_by_product jsonb := '{}'::jsonb;
  v_collected bigint;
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
  v_fallback_store := COALESCE(
    NULLIF(v_old_items->0->>'stock_store_id', ''));

  -- Collect-later goods already handed over can never be edited away.
  SELECT COALESCE(jsonb_object_agg(si.product_id, pk.qty), '{}'::jsonb)
    INTO v_collected_by_product
    FROM (
      SELECT si.product_id, SUM(pk.quantity_milliunits) AS qty
        FROM public.sale_pickups pk
        JOIN public.sale_items si
          ON si.customer_id = pk.customer_id AND si.id = pk.sale_item_id
       WHERE pk.customer_id = p_customer AND si.sale_id = v_sale_id
         AND pk.kind <> 'CANCEL'
       GROUP BY si.product_id
    ) pk
    RIGHT JOIN (
      SELECT DISTINCT product_id FROM public.sale_items
       WHERE customer_id = p_customer AND sale_id = v_sale_id
    ) si ON si.product_id = pk.product_id;

  -- Recompute every figure from the payload's lines. Client totals are
  -- never trusted: they are rebuilt here and checked against the payments.
  FOR v_line IN SELECT * FROM jsonb_array_elements(v_lines) LOOP
    IF jsonb_typeof(v_line) <> 'object' THEN
      RAISE EXCEPTION 'Sale edit payload has an invalid line item.';
    END IF;
    v_qty := COALESCE(
      NULLIF(v_line->>'billing_quantity_milliunits', '')::bigint,
      NULLIF(v_line->>'quantity_milliunits', '')::bigint);
    v_factor := COALESCE(
      NULLIF(v_line->>'unit_factor_milliunits', '')::bigint, 1000);
    IF v_qty IS NULL OR v_qty <= 0 THEN
      RAISE EXCEPTION 'Sale edit line quantity must be positive.';
    END IF;
    v_base := (v_qty * COALESCE(v_factor, 1000) + 500) / 1000;

    SELECT id, name, unit, pack_units_json, avg_cost_mm INTO v_product
      FROM public.pos_products
     WHERE customer_id = p_customer AND id = v_line->>'product_id';
    IF NOT FOUND THEN
      RAISE EXCEPTION 'A line item is not valid.';
    END IF;

    -- R3-G3: quantity_text is the billed quantity with its unit ("12
    -- kuntal"), the same text a normal sale stores. unit_index 0 is the
    -- product's base unit, 1..n map onto pack_units_json in order.
    v_unit_label := '';
    IF COALESCE((v_line->>'unit_index')::int, 0) <= 0 THEN
      v_unit_label := btrim(COALESCE(v_product.unit, ''));
    ELSIF NULLIF(btrim(COALESCE(v_product.pack_units_json, '')), '') IS NOT NULL
          AND jsonb_typeof(v_product.pack_units_json::jsonb) = 'array'
          AND jsonb_array_length(v_product.pack_units_json::jsonb)
              >= (v_line->>'unit_index')::int THEN
      v_unit_label := btrim(COALESCE(
        v_product.pack_units_json::jsonb
          -> ((v_line->>'unit_index')::int - 1) ->> 'unit', ''));
    END IF;

    -- Keep line identity stable so the original deduction's stock movement
    -- stays attached (stock_movements.sale_item_id is an FK). Prefer the
    -- payload's own id when it matches an existing line of this sale;
    -- otherwise reuse the old line of the same product; only a genuinely
    -- new product line gets a fresh id.
    v_old_id := NULL;
    IF NULLIF(v_line->>'id', '') IS NOT NULL AND EXISTS (
      SELECT 1 FROM jsonb_array_elements(v_old_items) oi
       WHERE oi->>'id' = v_line->>'id'
    ) THEN
      v_old_id := v_line->>'id';
    ELSE
      FOR v_old_item IN SELECT * FROM jsonb_array_elements(v_old_items) LOOP
        IF v_old_item->>'product_id' = v_product.id THEN
          v_old_id := v_old_item->>'id';
          EXIT;
        END IF;
      END LOOP;
    END IF;

    v_collected := COALESCE((v_collected_by_product->>v_product.id)::bigint, 0);
    IF v_base < v_collected THEN
      RAISE EXCEPTION '%: % already handed over.', v_product.name, v_collected;
    END IF;

    v_store := COALESCE(
      NULLIF(v_line->>'stock_store_id', ''),
      v_store_by_product->>v_product.id,
      v_fallback_store);
    IF v_store IS NOT NULL THEN
      v_has_stock_store := true;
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

    v_item_id := COALESCE(v_old_id, gen_random_uuid()::text);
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
      'unit_factor_milliunits', COALESCE(v_factor, 1000),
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

  -- Stock difference through the shared stock poster: one ADJUSTMENT per
  -- (store, product) whose base quantity changed. Returns go back at the
  -- cost they left at (the SALE_EDIT source kind is cost-bearing in
  -- pos_apply_stock_operation); a larger deduction refuses below zero.
  FOR v_product_key IN SELECT jsonb_object_keys(v_new_base_by_product) LOOP
    v_delta := COALESCE((v_new_base_by_product->>v_product_key)::bigint, 0)
             - COALESCE((v_old_base_by_product->>v_product_key)::bigint, 0);
    IF v_delta = 0 THEN
      CONTINUE;
    END IF;
    v_store := v_store_by_product->>v_product_key;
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

  IF jsonb_array_length(v_movements) > 0 AND v_has_stock_store THEN
    v_op_payload := jsonb_build_object(
      'stock_operation', jsonb_build_object(
        'kind', 'ADJUSTMENT',
        'status', 'POSTED',
        'store_id', COALESCE(v_fallback_store,
          v_movements->0->>'store_id'),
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
-- B5: register days on the Addis calendar. The drawer balance at any moment
-- is the first shift's opening cash plus every cash flow before that moment;
-- a day's drawer_end is its drawer_start plus the day's flows, so
-- drawer_end(d) = drawer_start(d+1) always holds. Workers' price never
-- touches the drawer (bulk items parts only) and APPROVED-voided cash
-- movements are excluded, exactly like the local query.
-- ===========================================================================
CREATE OR REPLACE FUNCTION public.pos_register_drawer_at(
  p_customer uuid,
  p_bound timestamptz
)
RETURNS bigint
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT COALESCE(
    (SELECT opening_cash_minor_units FROM public.shifts
      WHERE customer_id = p_customer
      ORDER BY opened_at NULLS LAST, id
      LIMIT 1), 0)
  + COALESCE((
      SELECT SUM(
        COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
             AND sp.method = 'CASH'),
          CASE WHEN sales.payment_method = 'CASH'
               THEN sales.total_minor_units ELSE 0 END))
      FROM public.sales
      WHERE customer_id = p_customer AND status = 'COMPLETED'
        AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
        AND sales.created_at < p_bound), 0)
  + COALESCE((
      SELECT SUM(cr.cash_minor_units) FROM public.credit_repayments cr
      WHERE cr.customer_id = p_customer
        AND NOT public.pos_is_demo(p_customer, cr.created_by)
        AND cr.created_at < p_bound), 0)
  + COALESCE((
      SELECT SUM(CASE WHEN bp.kind = 'PAYMENT' THEN bp.items_part_minor_units
                 ELSE -bp.items_part_minor_units END)
      FROM public.bulk_order_payments bp
      WHERE bp.customer_id = p_customer AND bp.method = 'CASH'
        AND bp.created_at < p_bound), 0)
  + COALESCE((
      SELECT SUM(pc.delta_minor_units) FROM public.sale_payment_changes pc
      WHERE pc.customer_id = p_customer AND pc.method = 'CASH'
        AND pc.created_at < p_bound), 0)
  - COALESCE((
      SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
      JOIN public.sales cs
        ON cs.customer_id = pk.customer_id AND cs.id = pk.sale_id
      WHERE pk.customer_id = p_customer AND pk.kind = 'CANCEL'
        AND pk.refund_method = 'CASH' AND cs.status = 'COMPLETED'
        AND pk.created_at < p_bound), 0)
  + COALESCE((
      SELECT SUM(CASE WHEN cm.type = 'DEPOSIT' THEN cm.amount_minor_units ELSE 0 END)
           - SUM(CASE WHEN cm.type IN ('WITHDRAWAL', 'EXPENSE')
                 THEN cm.amount_minor_units ELSE 0 END)
      FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at < p_bound), 0)
  - COALESCE((
      SELECT SUM(GREATEST(x.tender - x.cancels, 0)) FROM (
        SELECT COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
             AND sp.method = 'CASH'),
          CASE WHEN sales.payment_method = 'CASH'
               THEN sales.total_minor_units ELSE 0 END) AS tender,
          COALESCE((
            SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
            WHERE pk.customer_id = sales.customer_id AND pk.sale_id = sales.id
              AND pk.kind = 'CANCEL' AND pk.refund_method = 'CASH'), 0) AS cancels
        FROM public.sales
        WHERE customer_id = p_customer AND status = 'VOIDED'
          AND sales.payment_method <> 'LOAN'
          AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
          AND sales.voided_at < p_bound) x), 0)
$function$;

CREATE OR REPLACE FUNCTION public.pos_register_day(
  p_customer uuid,
  p_day date
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_start timestamptz := p_day::timestamp AT TIME ZONE 'Africa/Addis_Ababa';
  v_end timestamptz := v_start + interval '1 day';
  v_result jsonb;
BEGIN
  SELECT jsonb_build_object(
    'day', p_day,
    'drawer_start', public.pos_register_drawer_at(p_customer, v_start),
    'cash_sales', COALESCE((
      SELECT SUM(
        COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
             AND sp.method = 'CASH'),
          CASE WHEN sales.payment_method = 'CASH'
               THEN sales.total_minor_units ELSE 0 END))
      FROM public.sales
      WHERE customer_id = p_customer AND status = 'COMPLETED'
        AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
        AND sales.created_at >= v_start AND sales.created_at < v_end), 0),
    'bank_sales', COALESCE((
      SELECT SUM(
        COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
             AND sp.method = 'BANK'),
          CASE WHEN sales.payment_method = 'BANK'
               THEN sales.total_minor_units ELSE 0 END))
      FROM public.sales
      WHERE customer_id = p_customer AND status = 'COMPLETED'
        AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
        AND sales.created_at >= v_start AND sales.created_at < v_end), 0),
    'credit_repayments_cash', COALESCE((
      SELECT SUM(cr.cash_minor_units) FROM public.credit_repayments cr
      WHERE cr.customer_id = p_customer
        AND NOT public.pos_is_demo(p_customer, cr.created_by)
        AND cr.created_at >= v_start AND cr.created_at < v_end), 0),
    'credits_in', COALESCE((
      SELECT SUM(CASE WHEN cm.type = 'DEPOSIT' THEN cm.amount_minor_units ELSE 0 END)
      FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at >= v_start AND cm.created_at < v_end), 0),
    'debits_out', COALESCE((
      SELECT SUM(CASE WHEN cm.type IN ('WITHDRAWAL', 'EXPENSE')
                 THEN cm.amount_minor_units ELSE 0 END)
      FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at >= v_start AND cm.created_at < v_end), 0),
    'cash_refunds', COALESCE((
      SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
      JOIN public.sales cs
        ON cs.customer_id = pk.customer_id AND cs.id = pk.sale_id
      WHERE pk.customer_id = p_customer AND pk.kind = 'CANCEL'
        AND pk.refund_method = 'CASH' AND cs.status = 'COMPLETED'
        AND pk.created_at >= v_start AND pk.created_at < v_end), 0)
    + COALESCE((
      SELECT SUM(GREATEST(x.tender - x.cancels, 0)) FROM (
        SELECT COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
             AND sp.method = 'CASH'),
          CASE WHEN sales.payment_method = 'CASH'
               THEN sales.total_minor_units ELSE 0 END) AS tender,
          COALESCE((
            SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
            WHERE pk.customer_id = sales.customer_id AND pk.sale_id = sales.id
              AND pk.kind = 'CANCEL' AND pk.refund_method = 'CASH'), 0) AS cancels
        FROM public.sales
        WHERE customer_id = p_customer AND status = 'VOIDED'
          AND sales.payment_method <> 'LOAN'
          AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
          AND sales.voided_at >= v_start AND sales.voided_at < v_end) x), 0),
    'cash_payment_changes', COALESCE((
      SELECT SUM(pc.delta_minor_units) FROM public.sale_payment_changes pc
      WHERE pc.customer_id = p_customer AND pc.method = 'CASH'
        AND pc.created_at >= v_start AND pc.created_at < v_end), 0),
    'drawer_end', public.pos_register_drawer_at(p_customer, v_end),
    'sales_count', (
      SELECT COUNT(*) FROM public.sales
      WHERE customer_id = p_customer AND status = 'COMPLETED'
        AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
        AND sales.created_at >= v_start AND sales.created_at < v_end),
    'credits_count', (
      SELECT COUNT(*) FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer AND cm.type = 'DEPOSIT'
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at >= v_start AND cm.created_at < v_end),
    'debits_count', (
      SELECT COUNT(*) FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer
        AND cm.type IN ('WITHDRAWAL', 'EXPENSE')
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at >= v_start AND cm.created_at < v_end),
    'voided_count', (
      SELECT COUNT(*) FROM public.sales
      WHERE customer_id = p_customer AND status = 'VOIDED'
        AND sales.voided_at >= v_start AND sales.voided_at < v_end)
  ) INTO v_result;
  RETURN COALESCE(v_result, '{}'::jsonb);
END;
$function$;

CREATE OR REPLACE FUNCTION public.pos_register_days(
  p_customer uuid,
  p_start date,
  p_end date
)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT COALESCE(jsonb_agg(r ORDER BY r.day), '[]'::jsonb)
  FROM (
    WITH bounds AS (
      SELECT gs::date AS day,
             gs::timestamp AT TIME ZONE 'Africa/Addis_Ababa' AS day_start,
             gs::timestamp AT TIME ZONE 'Africa/Addis_Ababa'
               + interval '1 day' AS day_end
      FROM generate_series(p_start, p_end, interval '1 day') gs
    )
    SELECT b.day,
      public.pos_register_drawer_at(p_customer, b.day_start) AS drawer_start,
      public.pos_register_drawer_at(p_customer, b.day_end) AS drawer_end,
      COALESCE((
        SELECT SUM(COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = s.customer_id AND sp.sale_id = s.id
             AND sp.method = 'CASH'),
          CASE WHEN s.payment_method = 'CASH' THEN s.total_minor_units ELSE 0 END))
        FROM public.sales s
        WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'
          AND s.payment_method <> 'LOAN'
          AND NOT public.pos_is_demo(p_customer, s.cashier_id)
          AND s.created_at >= b.day_start AND s.created_at < b.day_end), 0) AS cash_sales,
      COALESCE((
        SELECT SUM(COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = s.customer_id AND sp.sale_id = s.id
             AND sp.method = 'BANK'),
          CASE WHEN s.payment_method = 'BANK' THEN s.total_minor_units ELSE 0 END))
        FROM public.sales s
        WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'
          AND s.payment_method <> 'LOAN'
          AND NOT public.pos_is_demo(p_customer, s.cashier_id)
          AND s.created_at >= b.day_start AND s.created_at < b.day_end), 0) AS bank_sales,
      COALESCE((
        SELECT SUM(cr.cash_minor_units) FROM public.credit_repayments cr
        WHERE cr.customer_id = p_customer
          AND NOT public.pos_is_demo(p_customer, cr.created_by)
          AND cr.created_at >= b.day_start AND cr.created_at < b.day_end), 0) AS credit_repayments_cash,
      COALESCE((
        SELECT SUM(CASE WHEN cm.type = 'DEPOSIT' THEN cm.amount_minor_units ELSE 0 END)
        FROM public.cash_movements cm
        WHERE cm.customer_id = p_customer
          AND cm.void_status IS DISTINCT FROM 'APPROVED'
          AND NOT public.pos_is_demo(p_customer, cm.user_id)
          AND cm.created_at >= b.day_start AND cm.created_at < b.day_end), 0) AS credits_in,
      COALESCE((
        SELECT SUM(CASE WHEN cm.type IN ('WITHDRAWAL', 'EXPENSE')
                   THEN cm.amount_minor_units ELSE 0 END)
        FROM public.cash_movements cm
        WHERE cm.customer_id = p_customer
          AND cm.void_status IS DISTINCT FROM 'APPROVED'
          AND NOT public.pos_is_demo(p_customer, cm.user_id)
          AND cm.created_at >= b.day_start AND cm.created_at < b.day_end), 0) AS debits_out,
      COALESCE((
        SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
        JOIN public.sales cs
          ON cs.customer_id = pk.customer_id AND cs.id = pk.sale_id
        WHERE pk.customer_id = p_customer AND pk.kind = 'CANCEL'
          AND pk.refund_method = 'CASH' AND cs.status = 'COMPLETED'
          AND pk.created_at >= b.day_start AND pk.created_at < b.day_end), 0)
      + COALESCE((
        SELECT SUM(GREATEST(x.tender - x.cancels, 0)) FROM (
          SELECT COALESCE(
            (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
             WHERE sp.customer_id = s2.customer_id AND sp.sale_id = s2.id
               AND sp.method = 'CASH'),
            CASE WHEN s2.payment_method = 'CASH' THEN s2.total_minor_units ELSE 0 END) AS tender,
            COALESCE((
              SELECT SUM(pk2.refund_minor_units) FROM public.sale_pickups pk2
              WHERE pk2.customer_id = s2.customer_id AND pk2.sale_id = s2.id
                AND pk2.kind = 'CANCEL' AND pk2.refund_method = 'CASH'), 0) AS cancels
          FROM public.sales s2
          WHERE s2.customer_id = p_customer AND s2.status = 'VOIDED'
            AND s2.payment_method <> 'LOAN'
            AND NOT public.pos_is_demo(p_customer, s2.cashier_id)
            AND s2.voided_at >= b.day_start AND s2.voided_at < b.day_end) x), 0) AS cash_refunds,
      COALESCE((
        SELECT SUM(pc.delta_minor_units) FROM public.sale_payment_changes pc
        WHERE pc.customer_id = p_customer AND pc.method = 'CASH'
          AND pc.created_at >= b.day_start AND pc.created_at < b.day_end), 0) AS cash_payment_changes,
      (
        SELECT COUNT(*) FROM public.sales s
        WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'
          AND s.payment_method <> 'LOAN'
          AND NOT public.pos_is_demo(p_customer, s.cashier_id)
          AND s.created_at >= b.day_start AND s.created_at < b.day_end) AS sales_count,
      (
        SELECT COUNT(*) FROM public.cash_movements cm
        WHERE cm.customer_id = p_customer AND cm.type = 'DEPOSIT'
          AND cm.void_status IS DISTINCT FROM 'APPROVED'
          AND NOT public.pos_is_demo(p_customer, cm.user_id)
          AND cm.created_at >= b.day_start AND cm.created_at < b.day_end) AS credits_count,
      (
        SELECT COUNT(*) FROM public.cash_movements cm
        WHERE cm.customer_id = p_customer
          AND cm.type IN ('WITHDRAWAL', 'EXPENSE')
          AND cm.void_status IS DISTINCT FROM 'APPROVED'
          AND NOT public.pos_is_demo(p_customer, cm.user_id)
          AND cm.created_at >= b.day_start AND cm.created_at < b.day_end) AS debits_count,
      (
        SELECT COUNT(*) FROM public.sales s
        WHERE s.customer_id = p_customer AND s.status = 'VOIDED'
          AND s.voided_at >= b.day_start AND s.voided_at < b.day_end) AS voided_count
    FROM bounds b
  ) r;
$function$;


-- Full order JSON for pos-api: header (customer_id carries the pos customer
-- id, like the local row), customer display fields, and every line, take
-- and payment. Derived totals ride alongside so JS never computes money.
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
        'shift_id', p.shift_id,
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

REVOKE ALL ON FUNCTION public.pos_bulk_order_json(uuid, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_json(uuid, text)
  TO "service_role", "postgres";

-- Builds {bulk_order: <row as the client sees it>, lines: [...]} for
-- save_core. customer_id carries pos_customer_id, like the local row.
CREATE OR REPLACE FUNCTION public.pos_bulk_order_payload(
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

REVOKE ALL ON FUNCTION public.pos_bulk_order_payload(uuid, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_payload(uuid, text)
  TO "service_role", "postgres";


-- ===========================================================================
-- pos_bulk_order_save_core — create/edit, shared by sync and pos-api.
-- p_payload = {bulk_order: {...}, lines: [...], refund_method?}.
-- p_from_sync skips the refund-needed refusal: for sync the REFUND rows
-- arrive as bulk_order_payment entities applied right after this one, and
-- pos_bulk_order_pay_core enforces the limit at that moment.
-- ===========================================================================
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
BEGIN
  IF v_bo IS NULL OR jsonb_typeof(v_bo) <> 'object' THEN
    RAISE EXCEPTION 'Bulk order payload is missing.';
  END IF;
  v_id := v_bo->>'id';
  v_pos_customer := v_bo->>'customer_id';
  v_store := v_bo->>'store_id';
  IF v_id IS NULL OR v_id = ''
     OR v_pos_customer IS NULL OR v_pos_customer = ''
     OR v_store IS NULL OR v_store = '' THEN
    RAISE EXCEPTION 'Bulk order payload is incomplete.';
  END IF;
  v_status := upper(COALESCE(NULLIF(v_bo->>'status', ''), 'OPEN'));
  IF v_status NOT IN ('OPEN', 'CANCELLED') THEN
    RAISE EXCEPTION 'Bulk order status is invalid.';
  END IF;
  v_note := NULLIF(v_bo->>'note', '');
  v_created_at := COALESCE(NULLIF(v_bo->>'created_at', '')::timestamptz, now());
  v_updated_at := COALESCE(NULLIF(v_bo->>'updated_at', '')::timestamptz, now());
  v_checked_at := NULLIF(v_bo->>'checked_at', '')::timestamptz;
  v_checked_by := NULLIF(v_bo->>'checked_by', '');
  -- R3-B: the Paid step rides with the payload like every other state
  -- field. One-way: an existing stamp is never cleared by a re-save.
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
    -- CREATE: feature-gated; a new order is OPEN and unchecked unless the
    -- owner explicitly stamps otherwise.
    PERFORM public.pos_require_feature(p_customer, p_actor, 'bulk_orders');
    IF v_status <> 'OPEN' OR v_checked_at IS NOT NULL
       OR v_released_at IS NOT NULL OR v_cancelled_at IS NOT NULL THEN
      IF NOT v_owner THEN
        RAISE EXCEPTION 'Only the owner can create a checked, released or cancelled bulk order.';
      END IF;
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.pos_customers pc
      WHERE pc.customer_id = p_customer AND pc.id = v_pos_customer
        AND pc.deleted_at IS NULL) THEN
      RAISE EXCEPTION 'Bulk order customer has not landed.';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.stores st
      WHERE st.customer_id = p_customer AND st.id = v_store
        AND st.deleted_at IS NULL) THEN
      RAISE EXCEPTION 'Bulk order store has not landed.';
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
      v_checked_at, v_checked_by, v_released_at, v_released_by,
      v_paid_step_at, v_paid_step_by,
      v_cancelled_at, v_cancelled_by, now());

    FOR v_line IN
      SELECT value FROM pg_catalog.jsonb_array_elements(
        COALESCE(p_payload->'lines', '[]'::jsonb)) AS l(value)
      WHERE jsonb_typeof(l.value) = 'object'
    LOOP
      v_lid := v_line->>'id';
      IF v_lid IS NULL OR v_lid = '' THEN
        RAISE EXCEPTION 'Bulk order line is missing its id.';
      END IF;
      IF COALESCE((v_line->>'quantity_milliunits')::bigint, 0) <= 0 THEN
        RAISE EXCEPTION 'Bulk order line quantity must be positive.';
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
        COALESCE((v_line->>'unit_price_minor_units')::bigint, 0),
        COALESCE((v_line->>'workers_price_minor_units')::bigint, 0),
        CASE WHEN v_checked_at IS NOT NULL THEN (
          SELECT pp.avg_cost_mm FROM public.pos_products pp
          WHERE pp.customer_id = p_customer
            AND pp.id = v_line->>'product_id')
        ELSE NULL END,
        COALESCE((v_line->>'cancelled_milliunits')::bigint, 0),
        COALESCE(NULLIF(v_line->>'created_at', '')::timestamptz, now()),
        COALESCE(NULLIF(v_line->>'updated_at', '')::timestamptz, now()),
        NULLIF(v_line->>'deleted_at', '')::timestamptz,
        now());
    END LOOP;
    RETURN;
  END IF;

  -- EDIT. State-field transitions and any change to a checked order are
  -- owner-only; an unchecked order belongs to its creator.
  v_state_change :=
    v_existing.checked_at IS DISTINCT FROM v_checked_at
    OR v_existing.checked_by IS DISTINCT FROM v_checked_by
    OR v_existing.released_at IS DISTINCT FROM v_released_at
    OR v_existing.released_by IS DISTINCT FROM v_released_by
    OR v_existing.cancelled_at IS DISTINCT FROM v_cancelled_at
    OR v_existing.cancelled_by IS DISTINCT FROM v_cancelled_by
    OR v_existing.status IS DISTINCT FROM v_status;

  IF NOT v_owner THEN
    IF v_state_change OR v_existing.checked_at IS NOT NULL THEN
      RAISE EXCEPTION 'Only the owner can change a checked bulk order.';
    END IF;
    IF v_existing.created_by IS DISTINCT FROM p_actor THEN
      RAISE EXCEPTION 'Only the creator can edit an unchecked bulk order.';
    END IF;
    PERFORM public.pos_require_feature(p_customer, p_actor, 'bulk_orders');
  END IF;

  -- A store move is only safe while nothing has been taken from the old
  -- one; taken goods already left that store's shelf.
  IF v_existing.store_id IS DISTINCT FROM v_store
     AND EXISTS (
       SELECT 1 FROM public.bulk_order_takes t
       JOIN public.bulk_order_lines l
         ON l.customer_id = t.customer_id AND l.id = t.line_id
       WHERE t.customer_id = p_customer AND l.order_id = v_id) THEN
    RAISE EXCEPTION 'The store cannot change after goods were taken.';
  END IF;

  UPDATE public.bulk_orders SET
    pos_customer_id = v_pos_customer,
    store_id = v_store,
    status = v_status,
    note = v_note,
    updated_at = v_updated_at,
    checked_at = v_checked_at,
    checked_by = v_checked_by,
    released_at = v_released_at,
    released_by = v_released_by,
    paid_step_at = COALESCE(v_existing.paid_step_at, v_paid_step_at),
    paid_step_by = COALESCE(v_existing.paid_step_by, v_paid_step_by),
    cancelled_at = v_cancelled_at,
    cancelled_by = v_cancelled_by
  WHERE customer_id = p_customer AND id = v_id;

  -- Lines: upsert by id, then soft-delete live lines the payload dropped.
  FOR v_line IN
    SELECT value FROM pg_catalog.jsonb_array_elements(
      COALESCE(p_payload->'lines', '[]'::jsonb)) AS l(value)
    WHERE jsonb_typeof(l.value) = 'object'
  LOOP
    v_lid := v_line->>'id';
    IF v_lid IS NULL OR v_lid = '' THEN
      RAISE EXCEPTION 'Bulk order line is missing its id.';
    END IF;
    v_seen := v_seen || v_lid;
    v_qty := COALESCE((v_line->>'quantity_milliunits')::bigint, 0);
    v_cancel := COALESCE((v_line->>'cancelled_milliunits')::bigint, 0);
    v_deleted := NULLIF(v_line->>'deleted_at', '')::timestamptz;
    IF v_qty <= 0 THEN
      RAISE EXCEPTION 'Bulk order line quantity must be positive.';
    END IF;

    SELECT * INTO v_lrow
      FROM public.bulk_order_lines
      WHERE customer_id = p_customer AND id = v_lid
      FOR UPDATE;

    IF v_lrow.id IS NULL THEN
      -- New line on an existing order.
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
        COALESCE((v_line->>'unit_price_minor_units')::bigint, 0),
        COALESCE((v_line->>'workers_price_minor_units')::bigint, 0),
        CASE WHEN v_checked_at IS NOT NULL THEN (
          SELECT pp.avg_cost_mm FROM public.pos_products pp
          WHERE pp.customer_id = p_customer
            AND pp.id = v_line->>'product_id')
        ELSE NULL END,
        v_cancel,
        COALESCE(NULLIF(v_line->>'created_at', '')::timestamptz, now()),
        COALESCE(NULLIF(v_line->>'updated_at', '')::timestamptz, now()),
        v_deleted,
        now());
      CONTINUE;
    END IF;

    v_taken := public.pos_bulk_order_line_taken(p_customer, v_lid);
    IF v_lrow.order_id IS DISTINCT FROM v_id THEN
      RAISE EXCEPTION 'Bulk order line belongs to another order.';
    END IF;
    IF v_qty < v_taken + v_cancel THEN
      RAISE EXCEPTION 'Line quantity cannot be below taken plus cancelled.';
    END IF;
    IF v_deleted IS NOT NULL AND v_taken <> 0 THEN
      RAISE EXCEPTION 'A line with taken goods cannot be deleted; cancel it instead.';
    END IF;
    IF NOT v_owner
       AND v_cancel < v_lrow.cancelled_milliunits THEN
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
      unit_price_minor_units = COALESCE(
        (v_line->>'unit_price_minor_units')::bigint,
        v_lrow.unit_price_minor_units),
      workers_price_minor_units = COALESCE(
        (v_line->>'workers_price_minor_units')::bigint,
        v_lrow.workers_price_minor_units),
      cancelled_milliunits = v_cancel,
      updated_at = COALESCE(
        NULLIF(v_line->>'updated_at', '')::timestamptz, now()),
      deleted_at = v_deleted
    WHERE customer_id = p_customer AND id = v_lid;
    -- unit_cost_mm is never taken from the client: CHECK stamps it and
    -- uncheck clears it below.
  END LOOP;

  -- Live lines absent from the payload are deleted; taken ones refuse.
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

  -- CHECK stamps every live line's cost from the product average (the
  -- client value is ignored); uncheck clears it — refused earlier when
  -- money is still out.
  IF v_existing.checked_at IS NULL AND v_checked_at IS NOT NULL THEN
    UPDATE public.bulk_order_lines l SET
      unit_cost_mm = (
        SELECT pp.avg_cost_mm FROM public.pos_products pp
        WHERE pp.customer_id = p_customer AND pp.id = l.product_id),
      updated_at = now()
    WHERE l.customer_id = p_customer AND l.order_id = v_id
      AND l.deleted_at IS NULL;
  ELSIF v_existing.checked_at IS NOT NULL AND v_checked_at IS NULL THEN
    -- Uncheck is allowed only while nothing is still owed back: any net
    -- payment (PAYMENT minus REFUND) refuses it.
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

  -- An edit that over-collects needs its refund in the same call (web) or
  -- as payment entities applied right after (sync).
  IF NOT p_from_sync THEN
    v_totals := public.pos_bulk_order_totals(p_customer, v_id);
    v_refund := (v_totals->>'items_refund')::bigint
              + (v_totals->>'workers_refund')::bigint;
    IF v_refund > 0 THEN
      v_refund_method := upper(COALESCE(p_payload->>'refund_method', ''));
      IF NOT v_owner THEN
        RAISE EXCEPTION 'Only the owner can refund a bulk order.';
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
  END IF;
END;
$function$;

REVOKE ALL ON FUNCTION public.pos_bulk_order_save_core(uuid, text, jsonb, boolean)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_save_core(uuid, text, jsonb, boolean)
  TO "service_role", "postgres";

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
    -- F1: a PICKUP_CANCEL adjustment carrying the sale line's frozen cost is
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

REVOKE ALL ON FUNCTION public.pos_apply_stock_operation(uuid, text, jsonb, text)
  FROM PUBLIC, "anon", "authenticated";

GRANT EXECUTE ON FUNCTION public.pos_apply_stock_operation(uuid, text, jsonb, text)
  TO "service_role", "postgres";

-- pos_apply_stock_movement — identical to the 20270113000000 definition
-- ===========================================================================
-- Shift drawer figures: collect-later CANCEL refunds leave the same takings
-- the tenders entered while the parent sale stays COMPLETED, and a voided
-- sale's cash refund is only what its CANCEL rows have not already paid out
-- (D-VOID). Mirrors SqfliteShiftRepository exactly.
-- ===========================================================================
CREATE OR REPLACE FUNCTION public.pos_shift_summary (
  p_customer uuid,
  p_shift_id text
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
DECLARE
  res jsonb;
  v_credit_cash bigint := 0;
  v_credit_bank bigint := 0;
  v_pickup_cash bigint := 0;
  v_pickup_bank bigint := 0;
  v_bulk_cash bigint := 0;
  v_bulk_bank bigint := 0;
BEGIN
  -- CR-09: a debt collection is a tender. The cash portion is money in the
  -- drawer, the bank portion is money in the account, and both belong in the
  -- shift's takings exactly like a sale would.
  SELECT COALESCE(sum(cash_minor_units), 0), COALESCE(sum(bank_minor_units), 0)
    INTO v_credit_cash, v_credit_bank
  FROM public.credit_repayments
  WHERE customer_id = p_customer AND shift_id = p_shift_id
    AND NOT public.pos_is_demo(p_customer, created_by);

  -- F1: collect-later cancel refunds taken on this shift come out of the
  -- same takings the tenders went into. Rows of a since-voided sale no
  -- longer subtract — the void already took the whole tender back out.
  SELECT COALESCE(sum(CASE WHEN pk.refund_method = 'CASH'
                      THEN pk.refund_minor_units ELSE 0 END), 0),
         COALESCE(sum(CASE WHEN pk.refund_method = 'BANK'
                      THEN pk.refund_minor_units ELSE 0 END), 0)
    INTO v_pickup_cash, v_pickup_bank
  FROM public.sale_pickups pk
  JOIN public.sales cs
    ON cs.customer_id = pk.customer_id AND cs.id = pk.sale_id
  WHERE pk.customer_id = p_customer AND pk.kind = 'CANCEL'
    AND pk.shift_id = p_shift_id
    AND cs.status = 'COMPLETED'
    AND NOT public.pos_is_demo(p_customer, pk.created_by);

  -- F2: bulk-order money on this shift moves the drawer by its ITEMS part
  -- only — the workers' price is collected outside the app.
  SELECT COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.items_part_minor_units
                      ELSE -bp.items_part_minor_units END)
             FILTER (WHERE bp.method = 'CASH'), 0),
         COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.items_part_minor_units
                      ELSE -bp.items_part_minor_units END)
             FILTER (WHERE bp.method = 'BANK'), 0)
    INTO v_bulk_cash, v_bulk_bank
  FROM public.bulk_order_payments bp
  WHERE bp.customer_id = p_customer AND bp.shift_id = p_shift_id
    AND NOT public.pos_is_demo(p_customer, bp.created_by);

  SELECT jsonb_build_object(
    'cash_sales', (SELECT COALESCE(sum(
      COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'CASH'),
        CASE WHEN sales.payment_method = 'CASH'
             THEN sales.total_minor_units ELSE 0 END)), 0)
      FROM public.sales
      WHERE customer_id = p_customer AND shift_id = p_shift_id
        AND status = 'COMPLETED' AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id))
      + v_credit_cash - v_pickup_cash + v_bulk_cash,
    'bank_sales', (SELECT COALESCE(sum(
      COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'BANK'),
        CASE WHEN sales.payment_method = 'BANK'
             THEN sales.total_minor_units ELSE 0 END)), 0)
      FROM public.sales
      WHERE customer_id = p_customer AND shift_id = p_shift_id
        AND status = 'COMPLETED' AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id))
      + v_credit_bank - v_pickup_bank + v_bulk_bank,
    'voids', (SELECT COALESCE(sum(total_minor_units), 0) FROM public.sales
        WHERE customer_id = p_customer AND status = 'VOIDED'
          AND NOT public.pos_is_demo(p_customer, cashier_id)
          AND (voided_shift_id = p_shift_id
               OR (shift_id = p_shift_id AND voided_shift_id IS NULL))),
    'deposits', (SELECT COALESCE(sum(amount_minor_units), 0) FROM public.cash_movements
        WHERE customer_id = p_customer AND shift_id = p_shift_id AND type = 'DEPOSIT'
          AND NOT public.pos_is_demo(p_customer, user_id)
      AND void_status IS DISTINCT FROM 'APPROVED'),
    'withdrawals', (SELECT COALESCE(sum(amount_minor_units), 0) FROM public.cash_movements
        WHERE customer_id = p_customer AND shift_id = p_shift_id
          AND type IN ('WITHDRAWAL', 'EXPENSE')
          AND NOT public.pos_is_demo(p_customer, user_id)
      AND void_status IS DISTINCT FROM 'APPROVED'),
    'cash_refunds', (SELECT COALESCE(sum(GREATEST(x.tender - x.cancels, 0)), 0)
      FROM (
        SELECT COALESCE(
          (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
           WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
             AND sp.method = 'CASH'),
          CASE WHEN sales.payment_method = 'CASH'
               THEN sales.total_minor_units ELSE 0 END) AS tender,
          COALESCE((
            SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
            WHERE pk.customer_id = sales.customer_id AND pk.sale_id = sales.id
              AND pk.kind = 'CANCEL' AND pk.refund_method = 'CASH'), 0) AS cancels
        FROM public.sales
        WHERE customer_id = p_customer AND status = 'VOIDED'
          AND sales.payment_method <> 'LOAN'
          AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
          AND voided_shift_id = p_shift_id AND shift_id <> p_shift_id
      ) x),
    -- The collection legs are reported separately too, so a manager can see
    -- how much of the drawer is new sales and how much is recovered debt.
    'credit_cash', v_credit_cash,
    'credit_bank', v_credit_bank,
    'expected_cash', public.pos_expected_cash(p_customer, p_shift_id)
  ) INTO res;
  RETURN COALESCE(res, '{}'::jsonb);
END;
$function$;

CREATE OR REPLACE FUNCTION public.pos_expected_cash (
  p_customer uuid,
  p_shift_id text
)
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
DECLARE
  opening bigint := 0; cash bigint := 0; dep bigint := 0;
  wdr bigint := 0; refund bigint := 0; credit bigint := 0;
  pickup bigint := 0; bulk bigint := 0;
BEGIN
  SELECT COALESCE(opening_cash_minor_units, 0) INTO opening
    FROM public.shifts WHERE customer_id = p_customer AND id = p_shift_id;
  SELECT COALESCE(sum(
    COALESCE(
      (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
       WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
         AND sp.method = 'CASH'),
      CASE WHEN sales.payment_method = 'CASH'
           THEN sales.total_minor_units ELSE 0 END)), 0) INTO cash
    FROM public.sales
    WHERE customer_id = p_customer AND shift_id = p_shift_id
      AND status = 'COMPLETED' AND sales.payment_method <> 'LOAN'
      AND NOT public.pos_is_demo(p_customer, sales.cashier_id);
  SELECT
    COALESCE(sum(CASE WHEN type = 'DEPOSIT' THEN amount_minor_units ELSE 0 END), 0),
    COALESCE(sum(CASE WHEN type IN ('WITHDRAWAL', 'EXPENSE') THEN amount_minor_units ELSE 0 END), 0)
  INTO dep, wdr FROM public.cash_movements
    WHERE customer_id = p_customer AND shift_id = p_shift_id
      AND NOT public.pos_is_demo(p_customer, user_id)
      AND void_status IS DISTINCT FROM 'APPROVED';
  SELECT COALESCE(sum(GREATEST(x.tender - x.cancels, 0)), 0) INTO refund
    FROM (
      SELECT COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'CASH'),
        CASE WHEN sales.payment_method = 'CASH'
             THEN sales.total_minor_units ELSE 0 END) AS tender,
        COALESCE((
          SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
          WHERE pk.customer_id = sales.customer_id AND pk.sale_id = sales.id
            AND pk.kind = 'CANCEL' AND pk.refund_method = 'CASH'), 0) AS cancels
      FROM public.sales
      WHERE customer_id = p_customer AND status = 'VOIDED'
        AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
        AND voided_shift_id = p_shift_id AND shift_id <> p_shift_id
    ) x;
  -- CR-09: a cash debt collection is money the cashier physically put in the
  -- drawer, so it must be in the figure they are counted against.
  SELECT COALESCE(sum(cash_minor_units), 0) INTO credit
    FROM public.credit_repayments
    WHERE customer_id = p_customer AND shift_id = p_shift_id
      AND NOT public.pos_is_demo(p_customer, created_by);
  -- F1: CASH cancel refunds taken on this shift already left the drawer.
  SELECT COALESCE(sum(pk.refund_minor_units), 0) INTO pickup
    FROM public.sale_pickups pk
    JOIN public.sales cs
      ON cs.customer_id = pk.customer_id AND cs.id = pk.sale_id
    WHERE pk.customer_id = p_customer AND pk.kind = 'CANCEL'
      AND pk.refund_method = 'CASH' AND pk.shift_id = p_shift_id
      AND cs.status = 'COMPLETED'
      AND NOT public.pos_is_demo(p_customer, pk.created_by);
  -- F2: bulk-order items parts on this shift, CASH side only — workers'
  -- price never touches the drawer.
  SELECT COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.items_part_minor_units
                      ELSE -bp.items_part_minor_units END), 0) INTO bulk
    FROM public.bulk_order_payments bp
    WHERE bp.customer_id = p_customer AND bp.shift_id = p_shift_id
      AND bp.method = 'CASH'
      AND NOT public.pos_is_demo(p_customer, bp.created_by);
  RETURN opening + cash + credit + dep - wdr - refund - pickup + bulk;
END;
$function$;

CREATE OR REPLACE FUNCTION public.pos_shift_counters (
  p_customer uuid,
  p_shift_id text,
  p_start    timestamp with time zone,
  p_end      timestamp with time zone
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
DECLARE
  res jsonb;
  v_credit_cash bigint := 0;
  v_credit_bank bigint := 0;
  v_pickup_cash bigint := 0;
  v_pickup_bank bigint := 0;
  v_bulk_cash bigint := 0;
  v_bulk_bank bigint := 0;
BEGIN
  SELECT COALESCE(sum(cash_minor_units), 0), COALESCE(sum(bank_minor_units), 0)
    INTO v_credit_cash, v_credit_bank
  FROM public.credit_repayments
  WHERE customer_id = p_customer AND shift_id = p_shift_id
    AND NOT public.pos_is_demo(p_customer, created_by)
    AND (p_start IS NULL OR created_at >= p_start)
    AND (p_end IS NULL OR created_at < p_end);

  -- F1: the interval view nets collect-later cancel refunds exactly like
  -- getShiftSummary does — the refund's own created_at decides the window.
  SELECT COALESCE(sum(CASE WHEN pk.refund_method = 'CASH'
                      THEN pk.refund_minor_units ELSE 0 END), 0),
         COALESCE(sum(CASE WHEN pk.refund_method = 'BANK'
                      THEN pk.refund_minor_units ELSE 0 END), 0)
    INTO v_pickup_cash, v_pickup_bank
  FROM public.sale_pickups pk
  JOIN public.sales cs
    ON cs.customer_id = pk.customer_id AND cs.id = pk.sale_id
  WHERE pk.customer_id = p_customer AND pk.kind = 'CANCEL'
    AND pk.shift_id = p_shift_id
    AND cs.status = 'COMPLETED'
    AND NOT public.pos_is_demo(p_customer, pk.created_by)
    AND (p_start IS NULL OR pk.created_at >= p_start)
    AND (p_end IS NULL OR pk.created_at < p_end);

  -- F2: the interval view nets bulk-order items parts exactly like
  -- pos_shift_summary — the payment's own created_at decides the window.
  SELECT COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.items_part_minor_units
                      ELSE -bp.items_part_minor_units END)
             FILTER (WHERE bp.method = 'CASH'), 0),
         COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.items_part_minor_units
                      ELSE -bp.items_part_minor_units END)
             FILTER (WHERE bp.method = 'BANK'), 0)
    INTO v_bulk_cash, v_bulk_bank
  FROM public.bulk_order_payments bp
  WHERE bp.customer_id = p_customer AND bp.shift_id = p_shift_id
    AND NOT public.pos_is_demo(p_customer, bp.created_by)
    AND (p_start IS NULL OR bp.created_at >= p_start)
    AND (p_end IS NULL OR bp.created_at < p_end);

  SELECT jsonb_build_object(
    'cash_sales', COALESCE(sum(CASE WHEN status = 'COMPLETED' THEN
      COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'CASH'),
        CASE WHEN payment_method = 'CASH'
             THEN total_minor_units ELSE 0 END)
      ELSE 0 END), 0) + v_credit_cash - v_pickup_cash + v_bulk_cash,
    'bank_sales', COALESCE(sum(CASE WHEN status = 'COMPLETED' THEN
      COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'BANK'),
        CASE WHEN payment_method = 'BANK'
             THEN total_minor_units ELSE 0 END)
      ELSE 0 END), 0) + v_credit_bank - v_pickup_bank + v_bulk_bank,
    'deposits', (SELECT COALESCE(sum(amount_minor_units), 0) FROM public.cash_movements
        WHERE customer_id = p_customer AND shift_id = p_shift_id AND type = 'DEPOSIT'
          AND NOT public.pos_is_demo(p_customer, user_id)
      AND void_status IS DISTINCT FROM 'APPROVED'
          AND (p_start IS NULL OR created_at >= p_start)
          AND (p_end IS NULL OR created_at < p_end)),
    'withdrawals', (SELECT COALESCE(sum(amount_minor_units), 0) FROM public.cash_movements
        WHERE customer_id = p_customer AND shift_id = p_shift_id
          AND type IN ('WITHDRAWAL', 'EXPENSE')
          AND NOT public.pos_is_demo(p_customer, user_id)
      AND void_status IS DISTINCT FROM 'APPROVED'
          AND (p_start IS NULL OR created_at >= p_start)
          AND (p_end IS NULL OR created_at < p_end))
  ) INTO res
  FROM public.sales
  WHERE customer_id = p_customer AND shift_id = p_shift_id
    AND NOT public.pos_is_demo(p_customer, cashier_id)
    AND (p_start IS NULL OR created_at >= p_start)
    AND (p_end IS NULL OR created_at < p_end);
  RETURN COALESCE(res, '{}'::jsonb);
END;
$function$;

CREATE OR REPLACE FUNCTION public.pos_close_shift_unchecked (
  p_customer uuid,
  p_user     text,
  p_shift_id text,
  p_closing  bigint
)
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
DECLARE
  shift_row   public.shifts%ROWTYPE;
  cash_total  bigint := 0;
  dep         bigint := 0;
  wdr         bigint := 0;
  refund      bigint := 0;
  credit      bigint := 0;
  pickup      bigint := 0;
  bulk        bigint := 0;
  expected    bigint;
  updated     int;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext(p_customer::text));
  IF p_closing < 0 THEN
    RAISE EXCEPTION 'Closing cash cannot be negative.';
  END IF;

  SELECT * INTO shift_row FROM public.shifts
  WHERE customer_id = p_customer AND id = p_shift_id AND status = 'OPEN'
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Shift is no longer open.';
  END IF;

  SELECT COALESCE(sum(
    COALESCE(
      (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
       WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
         AND sp.method = 'CASH'),
      CASE WHEN sales.payment_method = 'CASH'
           THEN sales.total_minor_units ELSE 0 END)), 0) INTO cash_total
  FROM public.sales
  WHERE customer_id = p_customer AND shift_id = p_shift_id
    AND status = 'COMPLETED' AND sales.payment_method <> 'LOAN'
    AND NOT public.pos_is_demo(p_customer, sales.cashier_id);

  SELECT COALESCE(sum(CASE WHEN type = 'DEPOSIT' THEN amount_minor_units ELSE 0 END), 0),
         COALESCE(sum(CASE WHEN type IN ('WITHDRAWAL', 'EXPENSE') THEN amount_minor_units ELSE 0 END), 0)
  INTO dep, wdr FROM public.cash_movements
  WHERE customer_id = p_customer AND shift_id = p_shift_id
    AND NOT public.pos_is_demo(p_customer, user_id)
      AND void_status IS DISTINCT FROM 'APPROVED';

  SELECT COALESCE(sum(GREATEST(x.tender - x.cancels, 0)), 0) INTO refund
    FROM (
      SELECT COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'CASH'),
        CASE WHEN sales.payment_method = 'CASH'
             THEN sales.total_minor_units ELSE 0 END) AS tender,
        COALESCE((
          SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk
          WHERE pk.customer_id = sales.customer_id AND pk.sale_id = sales.id
            AND pk.kind = 'CANCEL' AND pk.refund_method = 'CASH'), 0) AS cancels
      FROM public.sales
      WHERE customer_id = p_customer AND status = 'VOIDED'
        AND sales.payment_method <> 'LOAN'
        AND NOT public.pos_is_demo(p_customer, sales.cashier_id)
        AND voided_shift_id = p_shift_id AND shift_id <> p_shift_id
    ) x;

  -- CR-09: the collection leg, so the stored expected figure matches what the
  -- cashier counted against.
  SELECT COALESCE(sum(cash_minor_units), 0) INTO credit
    FROM public.credit_repayments
    WHERE customer_id = p_customer AND shift_id = p_shift_id
      AND NOT public.pos_is_demo(p_customer, created_by);

  -- F1: CASH cancel refunds taken on this shift already left the drawer —
  -- the same netting pos_expected_cash applies (D-SWAP/D-VOID).
  SELECT COALESCE(sum(pk.refund_minor_units), 0) INTO pickup
    FROM public.sale_pickups pk
    JOIN public.sales cs
      ON cs.customer_id = pk.customer_id AND cs.id = pk.sale_id
    WHERE pk.customer_id = p_customer AND pk.kind = 'CANCEL'
      AND pk.refund_method = 'CASH' AND pk.shift_id = p_shift_id
      AND cs.status = 'COMPLETED'
      AND NOT public.pos_is_demo(p_customer, pk.created_by);

  -- F2: bulk-order CASH items parts on this shift — the same netting
  -- pos_expected_cash applies.
  SELECT COALESCE(sum(CASE WHEN bp.kind = 'PAYMENT'
                      THEN bp.items_part_minor_units
                      ELSE -bp.items_part_minor_units END), 0) INTO bulk
    FROM public.bulk_order_payments bp
    WHERE bp.customer_id = p_customer AND bp.shift_id = p_shift_id
      AND bp.method = 'CASH'
      AND NOT public.pos_is_demo(p_customer, bp.created_by);

  expected := shift_row.opening_cash_minor_units + cash_total + credit
              + dep - wdr - refund - pickup + bulk;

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
$function$;

-- Grants restated for every re-created function (CREATE OR REPLACE preserves
-- them; this keeps the file self-describing like the baseline).
REVOKE ALL ON FUNCTION public.pos_shift_summary(uuid, text) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_shift_summary(uuid, text) TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_expected_cash(uuid, text) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_expected_cash(uuid, text) TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_shift_counters(uuid, text, timestamp with time zone, timestamp with time zone) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_shift_counters(uuid, text, timestamp with time zone, timestamp with time zone) TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_close_shift_unchecked(uuid, text, text, bigint) FROM PUBLIC, "anon", "authenticated", "service_role";
-- Request 3 boundary: unchecked RPCs are never reachable by service_role.
GRANT EXECUTE ON FUNCTION public.pos_close_shift_unchecked(uuid, text, text, bigint) TO "postgres";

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
        WHEN 'store_inventory'   THEN 4
        WHEN 'pos_customer'       THEN 4
        WHEN 'supplier'          THEN 4
        WHEN 'purchase_order'    THEN 5
        WHEN 'stock_operation'   THEN 5
        WHEN 'finance_category'  THEN 5
        WHEN 'purchase_receipt'  THEN 6
        WHEN 'direct_purchase'   THEN 6
        WHEN 'shift'             THEN 7
        WHEN 'sale'              THEN 8
        WHEN 'sale_edit'         THEN 9
        WHEN 'sale_pickup'       THEN 9
        WHEN 'bulk_order'        THEN 9
        WHEN 'bulk_order_take'   THEN 10
        WHEN 'bulk_order_payment' THEN 10
        WHEN 'cash_movement'     THEN 9
        WHEN 'credit_repayment'   THEN 9
        WHEN 'void_request'      THEN 10
        WHEN 'finance_entry'     THEN 11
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
      IF upper(rec.operation) = 'DELETE'
         AND rec.entity_type <> 'finance_category' THEN
        RAISE EXCEPTION 'A device cannot delete a cloud record.';
      END IF;

      -- A training account's money stays on the till that rang it up. The
      -- actor is now the resolved grant user, never a payload claim.
      IF rec.entity_type IN (
           'sale', 'sale_edit', 'shift', 'cash_movement', 'void_request',
           'finance_entry') THEN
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

      ELSIF rec.entity_type = 'bulk_order_take' THEN
        -- F2 take/return carrying its stock operation inline. Order, line,
        -- product and store parents must all have landed.
        bt := rec.payload->'bulk_order_take';
        IF bt IS NULL OR jsonb_typeof(bt) <> 'object' THEN
          RAISE EXCEPTION 'Bulk order take payload is missing.';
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
        IF NOT EXISTS (
          SELECT 1
          FROM public.bulk_order_lines l
          JOIN public.pos_products pp
            ON pp.customer_id = l.customer_id AND pp.id = l.product_id
          WHERE l.customer_id = p_customer AND l.id = bt->>'line_id'
        ) THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: bulk order product has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        IF NOT EXISTS (
          SELECT 1
          FROM public.bulk_order_lines l
          JOIN public.bulk_orders o
            ON o.customer_id = l.customer_id AND o.id = l.order_id
          JOIN public.stores st
            ON st.customer_id = o.customer_id AND st.id = o.store_id
          WHERE l.customer_id = p_customer AND l.id = bt->>'line_id'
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
        END IF;
        INSERT INTO public.pos_customers
          (customer_id, id, name, phone, notes, created_at, updated_at, deleted_at)
        VALUES (
          p_customer,
          rec.entity_id,
          NULLIF(c->>'name', ''),
          NULLIF(c->>'phone', ''),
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
          NULLIF(mv->>'source_finance_entry_id', ''));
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


REVOKE ALL ON FUNCTION public.pos_round3_bulk_release_guard()
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_round3_bulk_release_guard()
  TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_bulk_order_mark_paid_step(uuid, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_mark_paid_step(uuid, text, text)
  TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_cash_movement_void_request(uuid, text, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_cash_movement_void_request(uuid, text, text, text)
  TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_cash_movement_void_approve(uuid, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_cash_movement_void_approve(uuid, text, text)
  TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_cash_movement_void_reject(uuid, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_cash_movement_void_reject(uuid, text, text)
  TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_sale_edit_apply_core(uuid, text, jsonb)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_sale_edit_apply_core(uuid, text, jsonb)
  TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_register_drawer_at(uuid, timestamptz)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_register_drawer_at(uuid, timestamptz)
  TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_register_day(uuid, date)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_register_day(uuid, date)
  TO "service_role", "postgres";
REVOKE ALL ON FUNCTION public.pos_register_days(uuid, date, date)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_register_days(uuid, date, date)
  TO "service_role", "postgres";

-- ============================================================================
-- R3-G4: pos_pickup_cancel_core redefinition. Cancelling (or swapping) may
-- now use the whole waiting quantity; the part above the free quantity is
-- taken out of the untaken warehouse picklist line in the same transaction.
-- Copied verbatim from 20270116000000_collect_later.sql with only that change.
-- ============================================================================
CREATE OR REPLACE FUNCTION public.pos_pickup_cancel_core(
  p_customer      uuid,
  p_user          text,
  p_sale_id       text,
  p_lines         jsonb,
  p_refund_method text,
  p_note          text
)
RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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
  v_outstanding bigint;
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
  v_pi          record;
  v_take        bigint;
BEGIN
  IF v_method NOT IN ('CASH', 'BANK', 'LOAN') THEN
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
  -- bad line leaves no trace (D-REFUND: share == refunded always).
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
    -- R3-G4: the whole waiting quantity may be cancelled. The part above
    -- what is still free here is taken out of the untaken warehouse list.
    SELECT COALESCE(SUM(pi.pickup_milliunits), 0) INTO v_at_warehouse
    FROM public.picklist_items pi
    JOIN public.picklists p ON p.id = pi.picklist_id
    WHERE pi.customer_id = p_customer AND pi.sale_item_id = v_item_id
      AND pi.deleted_at IS NULL AND p.deleted_at IS NULL
      AND pi.taken_qty = 0 AND pi.pickup_milliunits IS NOT NULL;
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
  -- largest remainder over this call's lines (D-REFUND). Exact share of a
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
  IF v_method = 'CASH' THEN
    -- The shop runs one shared drawer: the tenant's OPEN shift pays out.
    SELECT s.id INTO v_shift FROM public.shifts s
    WHERE s.customer_id = p_customer AND s.status = 'OPEN'
    LIMIT 1 FOR SHARE;
    IF NOT FOUND THEN
      RAISE EXCEPTION
        'Open a shift first: the refund comes from the cash drawer.';
    END IF;
  ELSIF v_method = 'BANK' THEN
    -- A bank refund is recorded against the shift that collected the sale's
    -- bank tender, so the shift's bank takings net out.
    v_shift := v_sale.shift_id;
  ELSE
    -- D-LOAN: a LOAN cancel credits the customer's debt — it pays nothing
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
    SELECT COALESCE(b.outstanding_minor_units, 0) INTO v_outstanding
    FROM public.pos_credit_customer_balances(p_customer) b
    WHERE b.pos_customer_id = v_credit_customer;
    IF v_total > v_outstanding THEN
      RAISE EXCEPTION
        'The customer owes less than the refund. '
        'Cancel with CASH or BANK instead.';
    END IF;
    v_shift := NULL;
  END IF;

  -- Pass 3: write the CANCEL rows, then the PICKUP_CANCEL stock return for
  -- every cancelled line that actually deducted stock (D-STOCK). The first
  -- row's id doubles as the stock operation's source_id.
  v_count := 0;
  v_first_cancel := gen_random_uuid()::text;
  FOR v_sel IN
    SELECT e.value, e.ord
    FROM jsonb_array_elements(v_selected) WITH ORDINALITY AS e(value, ord)
  LOOP
    v_item_id := v_sel.value->>'sale_item_id';
    v_share := COALESCE((v_shares->>v_item_id)::bigint, 0);
    INSERT INTO public.sale_pickups
      (customer_id, id, sale_id, sale_item_id, kind, quantity_milliunits,
       refund_minor_units, refund_method, shift_id, created_by, created_at,
       note, received_at)
    VALUES (p_customer,
            CASE WHEN v_sel.ord = 1
                 THEN v_first_cancel ELSE gen_random_uuid()::text END,
            p_sale_id, v_item_id, 'CANCEL',
            (v_sel.value->>'qty')::bigint, v_share, v_method, v_shift, p_user,
            v_now, NULLIF(p_note, ''), v_now);
    v_count := v_count + 1;

    -- R3-G4: reduce the untaken warehouse picklist line(s) for the part of
    -- the cancellation that came out of what was already sent there, in the
    -- same transaction. A line that reaches zero is tombstoned.
    v_extra := COALESCE((v_sel.value->>'from_warehouse')::bigint, 0);
    IF v_extra > 0 THEN
      FOR v_pi IN
        SELECT pi.id, pi.picklist_id, pi.pickup_milliunits
        FROM public.picklist_items pi
        JOIN public.picklists p ON p.id = pi.picklist_id
        WHERE pi.customer_id = p_customer AND pi.sale_item_id = v_item_id
          AND pi.deleted_at IS NULL AND p.deleted_at IS NULL
          AND pi.taken_qty = 0 AND pi.pickup_milliunits IS NOT NULL
          AND pi.pickup_milliunits > 0
        ORDER BY pi.updated_at ASC, pi.id ASC
        FOR UPDATE OF pi
      LOOP
        EXIT WHEN v_extra <= 0;
        v_take := LEAST(v_pi.pickup_milliunits, v_extra);
        UPDATE public.picklist_items
           SET pickup_milliunits = v_pi.pickup_milliunits - v_take,
               deleted_at = CASE
                 WHEN v_pi.pickup_milliunits - v_take = 0
                   THEN v_now ELSE deleted_at END,
               updated_at = v_now
         WHERE customer_id = p_customer AND id = v_pi.id;
        UPDATE public.picklists
           SET updated_at = v_now
         WHERE customer_id = p_customer AND id = v_pi.picklist_id;
        v_extra := v_extra - v_take;
      END LOOP;
      IF v_extra > 0 THEN
        RAISE EXCEPTION 'Cancellation exceeds the waiting quantity.';
      END IF;
    END IF;

    SELECT * INTO v_deduction FROM public.stock_movements m
    WHERE m.customer_id = p_customer AND m.sale_item_id = v_item_id
      AND m.kind = 'SALE_DEDUCTION' AND m.status = 'APPLIED'
    LIMIT 1;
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

REVOKE ALL ON FUNCTION public.pos_pickup_cancel_core(uuid, text, text, jsonb, text, text)
  FROM PUBLIC, "anon", "authenticated", "service_role";
GRANT EXECUTE ON FUNCTION public.pos_pickup_cancel_core(uuid, text, text, jsonb, text, text)
  TO "postgres";
