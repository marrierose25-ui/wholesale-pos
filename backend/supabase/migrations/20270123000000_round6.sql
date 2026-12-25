-- === ROUND6: A1 schema ===
ALTER TABLE public.pos_products ADD COLUMN IF NOT EXISTS discount_price_minor_units bigint
  CHECK (discount_price_minor_units >= 0);
ALTER TABLE public.bulk_orders
  ADD COLUMN IF NOT EXISTS front_balance_minor_units bigint NOT NULL DEFAULT 0 CHECK (front_balance_minor_units >= 0),
  ADD COLUMN IF NOT EXISTS discount_on boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS archived_at timestamptz,
  ADD COLUMN IF NOT EXISTS archived_by text,
  ADD COLUMN IF NOT EXISTS rest_moved_at timestamptz,
  ADD COLUMN IF NOT EXISTS rest_moved_by text;
ALTER TABLE public.direct_purchases
  ADD COLUMN IF NOT EXISTS void_status text CHECK (void_status IN ('PENDING','APPROVED','REJECTED')),
  ADD COLUMN IF NOT EXISTS void_request_id text,
  ADD COLUMN IF NOT EXISTS void_reason text,
  ADD COLUMN IF NOT EXISTS void_requested_by text,
  ADD COLUMN IF NOT EXISTS void_requested_at timestamptz,
  ADD COLUMN IF NOT EXISTS void_decided_by text,
  ADD COLUMN IF NOT EXISTS void_decided_at timestamptz;
ALTER TABLE public.direct_purchases DROP CONSTRAINT IF EXISTS direct_purchases_status_check;
ALTER TABLE public.direct_purchases ADD CONSTRAINT direct_purchases_status_check
  CHECK (status IN ('POSTED','VOIDED'));
INSERT INTO public.pos_customers (customer_id, id, name, created_at, updated_at)
SELECT id, 'giveaway', 'Home/Giveaway', now(), now() FROM public.customers
ON CONFLICT (customer_id, id) DO NOTHING;
UPDATE public.pos_customers SET name = 'Home/Giveaway', phone = NULL,
  deleted_at = NULL, updated_at = now()
WHERE id = 'giveaway' AND (name IS DISTINCT FROM 'Home/Giveaway'
  OR phone IS NOT NULL OR deleted_at IS NOT NULL);

CREATE OR REPLACE FUNCTION public.pos_seed_fixed_customers_round6()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.pos_customers (customer_id, id, name, created_at, updated_at)
  VALUES (NEW.id, 'giveaway', 'Home/Giveaway', now(), now())
  ON CONFLICT (customer_id, id) DO NOTHING;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.pos_seed_fixed_customers_round6() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_seed_fixed_customers_round6() TO service_role;
DROP TRIGGER IF EXISTS pos_seed_fixed_customers_round6 ON public.customers;
CREATE TRIGGER pos_seed_fixed_customers_round6 AFTER INSERT ON public.customers
FOR EACH ROW EXECUTE FUNCTION public.pos_seed_fixed_customers_round6();

CREATE OR REPLACE FUNCTION public.pos_remove_seed_customer_round6()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  DELETE FROM public.pos_customers WHERE customer_id = OLD.id AND id = 'giveaway';
  RETURN OLD;
END;
$$;
REVOKE ALL ON FUNCTION public.pos_remove_seed_customer_round6() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_remove_seed_customer_round6() TO service_role;
DROP TRIGGER IF EXISTS pos_remove_seed_customer_round6 ON public.customers;
CREATE TRIGGER pos_remove_seed_customer_round6 BEFORE DELETE ON public.customers
FOR EACH ROW EXECUTE FUNCTION public.pos_remove_seed_customer_round6();

-- === ROUND6: SYNC inventory base ===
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
        WHEN 'purchase_void_request' THEN 8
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

      -- Round 6 E-fix2: a sale can wait one pass (its store is allowed to sell
      -- only after this loop). Its edit, void request or pickup waits with it
      -- instead of being refused for good.
      IF rec.entity_type IN ('sale_edit', 'void_request', 'sale_pickup')
         AND EXISTS (
           SELECT 1 FROM public.sync_mirror m
           WHERE m.customer_id = p_customer AND m.entity_type = 'sale'
             AND (m.apply_status = 'PENDING'
               OR (m.applied_at = now() AND m.apply_error LIKE 'INVENTORY\_%'))
             AND m.entity_id = COALESCE(rec.payload->>'sale_id',
               rec.payload->rec.entity_type->>'sale_id')) THEN
        UPDATE public.sync_mirror
        SET apply_error = 'DEFERRED: sale has not landed yet.',
            received_at = now()
        WHERE customer_id = p_customer
          AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
        deferred := deferred + 1;
        CONTINUE;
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
        IF s->>'customer_id' = 'giveaway' THEN
          IF v_loan > 0 OR COALESCE((s->>'total_minor_units')::bigint,0) <> 0
            OR COALESCE((s->>'amount_paid_minor_units')::bigint,0) <> 0
            OR COALESCE((s->>'collect_later')::boolean,false)
            OR COALESCE(btrim(items->0->>'notes'),'') = ''
            OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(items) i
              WHERE COALESCE((i->>'unit_price_snapshot_minor_units')::bigint,0) <> 0)
            OR (rec.payload->'payments' IS NOT NULL
              AND jsonb_typeof(rec.payload->'payments') = 'array'
              AND EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(rec.payload->'payments') AS p(value)
                WHERE COALESCE((p.value->>'amount_minor_units')::bigint,0) > 0))
          THEN RAISE EXCEPTION 'Home/Giveaway needs zero prices, no payment or ቀሪ እቃ, and a reason.'; END IF;
        END IF;
        IF v_loan > 0 AND s->>'customer_id' = 'walk-in' THEN
          RAISE EXCEPTION 'Berari pays in full. Pick a saved customer to leave money on loan.';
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
          -- Cash given back leaves a drawer that exists here (see pay_core).
          CASE WHEN NULLIF(sp->>'refund_method', '') IS DISTINCT FROM 'CASH' THEN NULL
               WHEN EXISTS (SELECT 1 FROM public.shifts sh
                 WHERE sh.customer_id = p_customer AND sh.id = sp->>'shift_id') THEN sp->>'shift_id'
               WHEN EXISTS (SELECT 1 FROM public.sale_pickups k
                 WHERE k.customer_id = p_customer AND k.id = rec.entity_id) THEN NULL
               ELSE public.pos_ensure_shift(p_customer, v_actor_id, NULL) END,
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
          p_customer, v_actor_id, rec.payload, true);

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
        PERFORM public.pos_bulk_order_pay_core(
          p_customer, v_actor_id, rec.payload, true);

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
        -- Fixed customers cannot be removed.
        IF rec.entity_id IN ('walk-in', 'giveaway')
           AND NULLIF(c->>'deleted_at', '') IS NOT NULL THEN
          IF rec.entity_id = 'walk-in' THEN
            RAISE EXCEPTION 'Berari cannot be removed.';
          ELSE
            RAISE EXCEPTION 'Home/Giveaway cannot be removed.';
          END IF;
        END IF;
        -- Removing a customer requires an owner and no open fakturs.
        IF NULLIF(c->>'deleted_at', '') IS NOT NULL THEN
          IF v_actor_role IS DISTINCT FROM 'OWNER' THEN
            RAISE EXCEPTION 'Only an owner can remove a customer.';
          END IF;
          PERFORM 1 FROM public.pos_customers pc
          WHERE pc.customer_id = p_customer AND pc.id = rec.entity_id
          FOR UPDATE;
          IF EXISTS (
            SELECT 1 FROM public.bulk_orders o
            WHERE o.customer_id = p_customer AND o.pos_customer_id = rec.entity_id
              AND o.archived_at IS NULL AND o.cancelled_at IS NULL
          ) THEN
            RAISE EXCEPTION 'This customer still has an open faktur.';
          END IF;
        END IF;
        INSERT INTO public.pos_customers
          (customer_id, id, name, phone, notes, created_at, updated_at, deleted_at)
        VALUES (
          p_customer,
          rec.entity_id,
          -- Round 5 B1: the name is fixed; an older device's name is ignored.
          CASE WHEN rec.entity_id = 'walk-in' THEN 'Berari'
               WHEN rec.entity_id = 'giveaway' THEN 'Home/Giveaway'
               ELSE NULLIF(c->>'name', '') END,
          CASE WHEN rec.entity_id IN ('walk-in', 'giveaway') THEN NULL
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
          selling_price_minor_units, discount_price_minor_units, bought_price_minor_units,
          workers_price_minor_units,
          weight_text, description_text, image_id, pack_units_json,
          is_active, created_at, updated_at)
        VALUES (
          rec.entity_id, p_customer, btrim(pr->>'name'), pr->>'code', pr->>'category',
          pr->>'unit', COALESCE((pr->>'selling_price_minor_units')::bigint, 0),
          (pr->>'discount_price_minor_units')::bigint,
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
          discount_price_minor_units = CASE WHEN pr ? 'discount_price_minor_units' THEN EXCLUDED.discount_price_minor_units ELSE public.pos_products.discount_price_minor_units END,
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
        IF bc->>'customer_id' IN ('walk-in', 'giveaway') THEN
          RAISE EXCEPTION 'Berari and Home/Giveaway cannot be on the faktur list.';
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

      -- Round 6 (M13): a cashier's void request on a purchase. It only ever
      -- sets PENDING; the decision comes from the owner through pos-api.
      ELSIF rec.entity_type = 'purchase_void_request' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'inventory');
        vr := rec.payload->'purchase_void_request';
        IF vr IS NULL OR jsonb_typeof(vr) <> 'object' THEN
          RAISE EXCEPTION 'Purchase void request payload is missing.';
        END IF;
        IF NOT EXISTS (SELECT 1 FROM public.direct_purchases
            WHERE customer_id = p_customer AND id = vr->>'purchase_id') THEN
          UPDATE public.sync_mirror
          SET apply_error = 'DEFERRED: purchase has not landed yet.',
              received_at = now()
          WHERE customer_id = p_customer
            AND entity_type = rec.entity_type AND entity_id = rec.entity_id;
          deferred := deferred + 1;
          CONTINUE;
        END IF;
        PERFORM public.pos_purchase_void_request(p_customer, v_actor_id,
          rec.entity_id, vr->>'purchase_id', vr->>'reason',
          COALESCE((vr->>'requested_at')::timestamptz, now()));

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

-- === ROUND6: D5 CASHIER PICKUP REFUNDS WAITING LOAN FIELDS ===
CREATE OR REPLACE FUNCTION public.pos_list_waiting_pickups(
  p_customer uuid,
  p_user     text,
  p_search   text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_search text := lower(btrim(COALESCE(p_search, '')));
  v_out    jsonb;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_user, 'pickups');

  WITH waiting_sales AS (
    SELECT s.id, s.receipt_number, s.customer_name, s.created_at,
           s.credit_customer_id, s.discount_minor_units,
           s.payment_method, s.total_minor_units
    FROM public.sales s
    WHERE s.customer_id = p_customer
      AND s.collect_later AND s.status = 'COMPLETED'
      AND (v_search = ''
           OR lower(COALESCE(s.customer_name, ''))
                LIKE '%' || v_search || '%'
           OR lower(s.receipt_number) LIKE '%' || v_search || '%')
  ),
  loan AS (
    SELECT ws.id AS sale_id,
           CASE
             WHEN EXISTS (
               SELECT 1 FROM public.sale_payments sp
               WHERE sp.customer_id = p_customer AND sp.sale_id = ws.id)
               THEN COALESCE((
                 SELECT SUM(sp.amount_minor_units)
                 FROM public.sale_payments sp
                 WHERE sp.customer_id = p_customer AND sp.sale_id = ws.id
                   AND sp.method = 'LOAN'), 0)
             WHEN ws.payment_method = 'LOAN' THEN ws.total_minor_units
             ELSE 0
           END AS loan_minor,
           COALESCE((
             SELECT SUM(pk.refund_minor_units)
             FROM public.sale_pickups pk
             WHERE pk.customer_id = p_customer AND pk.sale_id = ws.id
               AND pk.kind = 'CANCEL' AND pk.refund_method = 'LOAN'), 0)
             AS earlier_loan
    FROM waiting_sales ws
  ),
  all_items AS (
    SELECT si.sale_id, si.id AS sale_item_id,
           si.line_total_minor_units AS lt_raw,
           GREATEST(si.line_total_minor_units, 0) AS lt,
           ws.discount_minor_units AS discount
    FROM public.sale_items si
    JOIN waiting_sales ws ON ws.id = si.sale_id
    WHERE si.customer_id = p_customer
  ),
  sale_totals AS (
    SELECT sale_id, SUM(lt) AS sale_total, MAX(discount) AS discount
    FROM all_items GROUP BY sale_id
  ),
  fl AS (
    SELECT a.sale_id, a.sale_item_id, a.lt_raw,
           CASE WHEN st.sale_total > 0
                THEN floor(a.lt::numeric * st.discount / st.sale_total)
                ELSE 0 END AS base,
           CASE WHEN st.sale_total > 0
                THEN (a.lt::numeric * st.discount)
                     - floor(a.lt::numeric * st.discount / st.sale_total)
                       * st.sale_total
                ELSE 0 END AS rem,
           st.discount, st.sale_total
    FROM all_items a
    JOIN sale_totals st ON st.sale_id = a.sale_id
  ),
  rk AS (
    SELECT f.*,
           row_number() OVER (
             PARTITION BY f.sale_id ORDER BY f.rem DESC, f.sale_item_id
           ) AS rn,
           f.discount - COALESCE(SUM(f.base) OVER (
             PARTITION BY f.sale_id
           ), 0) AS leftover
    FROM fl f
  ),
  shares AS (
    SELECT r.sale_id, r.sale_item_id,
           CASE
             WHEN r.discount <= 0 THEN 0
             WHEN r.sale_total <= 0
               THEN CASE WHEN r.rn = 1 THEN r.discount ELSE 0 END
             ELSE r.base + CASE WHEN r.rn <= r.leftover THEN 1 ELSE 0 END
           END AS share
    FROM rk r
  ),
  line_qty AS (
    SELECT si.sale_id, si.id AS sale_item_id,
           si.product_name_snapshot,
           public.pos_billed_to_smallest(
             si.billing_quantity_milliunits,
             si.unit_factor_milliunits) AS ordered,
           si.unit_factor_milliunits,
           si.line_total_minor_units
             - COALESCE(sh.share, 0) AS revenue
    FROM public.sale_items si
    JOIN waiting_sales ws ON ws.id = si.sale_id
    LEFT JOIN shares sh
      ON sh.sale_id = si.sale_id AND sh.sale_item_id = si.id
    WHERE si.customer_id = p_customer
  ),
  used AS (
    SELECT pk.sale_item_id,
           COALESCE(SUM(pk.quantity_milliunits)
                    FILTER (WHERE pk.kind = 'PICKUP'), 0) AS collected,
           COALESCE(SUM(pk.quantity_milliunits)
                    FILTER (WHERE pk.kind = 'CANCEL'), 0) AS cancelled
    FROM public.sale_pickups pk
    JOIN waiting_sales ws ON ws.id = pk.sale_id
    WHERE pk.customer_id = p_customer
    GROUP BY pk.sale_item_id
  ),
  at_wh AS (
    SELECT pi.sale_item_id,
           COALESCE(SUM(pi.pickup_milliunits), 0) AS at_warehouse
    FROM public.picklist_items pi
    JOIN public.picklists p
      ON p.customer_id = pi.customer_id AND p.id = pi.picklist_id
    WHERE pi.customer_id = p_customer
      AND pi.deleted_at IS NULL AND p.deleted_at IS NULL
      AND pi.taken_qty = 0 AND pi.pickup_milliunits IS NOT NULL
    GROUP BY pi.sale_item_id
  ),
  waiting AS (
    SELECT l.sale_id, l.sale_item_id, l.product_name_snapshot,
           l.ordered, l.unit_factor_milliunits, l.revenue,
           COALESCE(u.collected, 0) AS collected,
           COALESCE(u.cancelled, 0) AS cancelled,
           GREATEST(l.ordered - COALESCE(u.collected, 0)
                    - COALESCE(u.cancelled, 0), 0) AS waiting,
           COALESCE(a.at_warehouse, 0) AS at_warehouse
    FROM line_qty l
    LEFT JOIN used u ON u.sale_item_id = l.sale_item_id
    LEFT JOIN at_wh a ON a.sale_item_id = l.sale_item_id
  ),
  kept AS (
    SELECT * FROM waiting WHERE waiting > 0
  ),
  order_lines AS (
    SELECT k.sale_id,
           jsonb_agg(jsonb_build_object(
             'sale_item_id', k.sale_item_id,
             'product_name', k.product_name_snapshot,
             'ordered_milliunits', k.ordered,
             'collected_milliunits', k.collected,
             'cancelled_milliunits', k.cancelled,
             'waiting_milliunits', k.waiting,
             'at_warehouse_milliunits', k.at_warehouse,
             'unit_factor_milliunits', k.unit_factor_milliunits,
             'revenue_minor_units', k.revenue
           ) ORDER BY k.sale_item_id) AS lines,
           count(*) AS line_count
    FROM kept k
    GROUP BY k.sale_id
  )
  SELECT jsonb_agg(jsonb_build_object(
    'sale_id', ws.id,
    'receipt_number', ws.receipt_number,
    'customer_name',
      COALESCE(NULLIF(btrim(ws.customer_name), ''), 'Walk-in customer'),
    'customer_id', ws.credit_customer_id,
    'sale_date', ws.created_at,
    'waiting_item_count', ol.line_count,
    'loan_minor_units', COALESCE(ln.loan_minor, 0),
    'loan_available_minor_units',
      GREATEST(COALESCE(ln.loan_minor, 0) - COALESCE(ln.earlier_loan, 0), 0),
    'lines', ol.lines
  ) ORDER BY ws.created_at DESC)
    INTO v_out
  FROM waiting_sales ws
  JOIN order_lines ol ON ol.sale_id = ws.id
  LEFT JOIN loan ln ON ln.sale_id = ws.id;

  RETURN jsonb_build_object('ok', true, 'orders', COALESCE(v_out, '[]'::jsonb));
END;
$$;

REVOKE ALL ON FUNCTION public.pos_list_waiting_pickups(uuid, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_list_waiting_pickups(uuid, text, text)
  TO "service_role", "postgres";

-- === ROUND6: D5 CASHIER PICKUP REFUNDS ===
CREATE OR REPLACE FUNCTION public.pos_cancel_pickup_remainder(
  p_customer      uuid,
  p_user          text,
  p_sale_id       text,
  p_lines         jsonb,
  p_refund_method text,
  p_note          text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_refund bigint;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_user, 'pickups');
  v_refund := public.pos_pickup_cancel_core(
    p_customer, p_user, p_sale_id, p_lines, p_refund_method, p_note);
  RETURN jsonb_build_object('ok', true, 'refund_minor', v_refund);
END;
$$;

REVOKE ALL ON FUNCTION public.pos_cancel_pickup_remainder(uuid, text, text, jsonb, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_cancel_pickup_remainder(uuid, text, text, jsonb, text, text)
  TO "service_role", "postgres";


-- === ROUND6: D5 CASHIER PICKUP REFUNDS CORE ===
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

-- === ROUND6: D6 REFUND NET SALES TOTALS ===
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
      THEN total_minor_units - COALESCE((SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk WHERE pk.customer_id = sales.customer_id AND pk.sale_id = sales.id AND pk.kind = 'CANCEL'), 0) ELSE 0 END), 0),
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
  -- D6 cash and bank refunds are counted on their refund day.
  res := jsonb_set(res, '{cash_revenue}', to_jsonb((res->>'cash_revenue')::bigint - COALESCE((SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk JOIN public.sales ss ON ss.customer_id=pk.customer_id AND ss.id=pk.sale_id WHERE pk.customer_id=p_customer AND ss.status='COMPLETED' AND NOT public.pos_is_demo(p_customer, ss.cashier_id) AND pk.kind='CANCEL' AND pk.refund_method='CASH' AND (p_start IS NULL OR pk.created_at>=p_start) AND (p_end IS NULL OR pk.created_at<p_end)),0)));
  res := jsonb_set(res, '{bank_revenue}', to_jsonb((res->>'bank_revenue')::bigint - COALESCE((SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk JOIN public.sales ss ON ss.customer_id=pk.customer_id AND ss.id=pk.sale_id WHERE pk.customer_id=p_customer AND ss.status='COMPLETED' AND NOT public.pos_is_demo(p_customer, ss.cashier_id) AND pk.kind='CANCEL' AND pk.refund_method='BANK' AND (p_start IS NULL OR pk.created_at>=p_start) AND (p_end IS NULL OR pk.created_at<p_end)),0)));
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
             COALESCE(sum(s.total_minor_units - COALESCE((SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk WHERE pk.customer_id=s.customer_id AND pk.sale_id=s.id AND pk.kind='CANCEL'),0)), 0)::bigint AS total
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
             END - COALESCE((SELECT SUM(pk.quantity_milliunits) FROM public.sale_pickups pk WHERE pk.customer_id=it.customer_id AND pk.sale_id=it.sale_id AND pk.sale_item_id=it.id AND pk.kind='CANCEL'),0) AS qty,
             it.line_total_minor_units - COALESCE((SELECT SUM(pk.refund_minor_units) FROM public.sale_pickups pk WHERE pk.customer_id=it.customer_id AND pk.sale_id=it.sale_id AND pk.sale_item_id=it.id AND pk.kind='CANCEL'),0) AS revenue,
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

-- === ROUND6: D6 REFUND NET CASHIER PERFORMANCE ===
CREATE OR REPLACE FUNCTION public.pos_cashier_performance (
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
  SELECT COALESCE(jsonb_agg(t ORDER BY t.total_revenue DESC), '[]'::jsonb) INTO res FROM (
    SELECT s.cashier_id::text AS cashier_id,
           count(*)::int AS total_sales,
           COALESCE(sum(
             s.total_minor_units - COALESCE((
               SELECT SUM(pk.refund_minor_units)
               FROM public.sale_pickups pk
               WHERE pk.customer_id = s.customer_id AND pk.sale_id = s.id
                 AND pk.kind = 'CANCEL'), 0)), 0)::bigint AS total_revenue
    FROM public.sales s
    WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'
      AND s.payment_method IN ('CASH', 'BANK', 'MIXED')
      AND NOT public.pos_is_demo(p_customer, s.cashier_id)
      AND (p_start IS NULL OR s.created_at >= p_start)
      AND (p_end IS NULL OR s.created_at < p_end)
    GROUP BY 1
  ) t;
  RETURN res;
END;
$function$;

REVOKE ALL ON FUNCTION public.pos_cashier_performance(uuid, timestamp with time zone, timestamp with time zone) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_cashier_performance(uuid, timestamp with time zone, timestamp with time zone) TO "service_role", "postgres";

-- === ROUND6: E1-sql Faktur totals ===
CREATE OR REPLACE FUNCTION public.pos_bulk_order_totals(p_customer uuid, p_order_id text)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  WITH t AS (
    SELECT
      COALESCE((SELECT SUM(((l.quantity_milliunits - l.cancelled_milliunits)
        * l.unit_price_minor_units + 500) / 1000)
        FROM public.bulk_order_lines l WHERE l.customer_id = p_customer
        AND l.order_id = p_order_id AND l.deleted_at IS NULL), 0) AS items,
      COALESCE((SELECT SUM(((l.quantity_milliunits - l.cancelled_milliunits)
        * l.workers_price_minor_units + 500) / 1000)
        FROM public.bulk_order_lines l WHERE l.customer_id = p_customer
        AND l.order_id = p_order_id AND l.deleted_at IS NULL), 0) AS workers,
      COALESCE((SELECT SUM(CASE WHEN bp.kind = 'PAYMENT' THEN bp.amount_minor_units
        ELSE -bp.amount_minor_units END) FROM public.bulk_order_payments bp
        WHERE bp.customer_id = p_customer AND bp.order_id = p_order_id), 0) AS paid,
      COALESCE((SELECT CASE WHEN o.status = 'CANCELLED' THEN 0 ELSE o.front_balance_minor_units END
        FROM public.bulk_orders o WHERE o.customer_id = p_customer AND o.id = p_order_id), 0) AS front,
      EXISTS(SELECT 1 FROM public.bulk_orders o WHERE o.customer_id = p_customer
        AND o.id = p_order_id AND o.rest_moved_at IS NOT NULL) AS moved
  )
  SELECT jsonb_build_object(
    'items_total', items, 'workers_total', workers, 'front_total', front,
    'own_total', items + workers, 'grand_total', items + workers + front,
    'paid', paid, 'items_paid', LEAST(paid, items),
    'workers_paid', LEAST(GREATEST(paid - items, 0), workers),
    'front_paid', GREATEST(paid - items - workers, 0),
    'balance', CASE WHEN moved THEN 0 ELSE GREATEST(items + workers + front - paid, 0) END,
    'overpaid', GREATEST(paid - items - workers - front, 0),
    'items_balance', GREATEST(items - paid, 0),
    'workers_balance', workers - LEAST(GREATEST(paid - items, 0), workers))
  FROM t;
$$;
REVOKE ALL ON FUNCTION public.pos_bulk_order_totals(uuid, text) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_totals(uuid, text) TO "service_role", "postgres";

-- === ROUND6: E1-sql Faktur JSON ===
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
    'front_balance_minor_units', o.front_balance_minor_units,
    'discount_on', o.discount_on,
    'archived_at', o.archived_at, 'archived_by', o.archived_by,
    'rest_moved_at', o.rest_moved_at, 'rest_moved_by', o.rest_moved_by,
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
REVOKE ALL ON FUNCTION public.pos_bulk_order_json(uuid, text) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_json(uuid, text) TO "service_role", "postgres";

-- === ROUND6: E1-sql Payment core ===
DROP FUNCTION IF EXISTS public.pos_bulk_order_pay_core(uuid,text,jsonb);
CREATE OR REPLACE FUNCTION public.pos_bulk_order_pay_core(
  p_customer uuid,
  p_actor    text,
  p_payload  jsonb,
  p_from_sync boolean DEFAULT false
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
  v_id := v_pay->>'id';
  v_order_id := v_pay->>'order_id';
  v_kind := upper(COALESCE(v_pay->>'kind', ''));
  v_method := upper(COALESCE(v_pay->>'method', ''));
  v_amount := COALESCE((v_pay->>'amount_minor_units')::bigint, 0);
  v_items_part := COALESCE((v_pay->>'items_part_minor_units')::bigint, 0);
  v_workers_part := COALESCE((v_pay->>'workers_part_minor_units')::bigint, 0);
  IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN
    IF v_kind <> 'REFUND' THEN RAISE EXCEPTION 'Only an active owner can do this.'; END IF;
    PERFORM public.pos_require_any_feature(p_customer,p_actor,ARRAY['bulk_orders','pickups']);
  END IF;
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

  IF EXISTS (SELECT 1 FROM public.bulk_order_payments WHERE customer_id=p_customer AND id=v_id) THEN RETURN; END IF;
  IF NOT p_from_sync AND (v_order.archived_at IS NOT NULL OR v_order.rest_moved_at IS NOT NULL) THEN
    RAISE EXCEPTION 'This faktur cannot be paid.';
  END IF;
  v_totals := public.pos_bulk_order_totals(p_customer, v_order_id);

  IF v_kind = 'PAYMENT' THEN
    IF NOT p_from_sync AND v_amount > (v_totals->>'balance')::bigint THEN
      RAISE EXCEPTION 'More than the order''s balance.';
    END IF;
    v_items_bal := (v_totals->>'items_total')::bigint
                 - (v_totals->>'items_paid')::bigint;
  ELSE
    IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN
      IF v_amount > (v_totals->>'overpaid')::bigint AND
         COALESCE((SELECT SUM(bp.amount_minor_units) FROM public.bulk_order_payments bp
          WHERE bp.customer_id=p_customer AND bp.order_id=v_order_id AND bp.created_by=p_actor AND bp.kind='REFUND'),0) + v_amount >
         COALESCE((SELECT SUM((l.cancelled_milliunits * l.unit_price_minor_units + 500)/1000 +
           (l.cancelled_milliunits * l.workers_price_minor_units + 500)/1000)
           FROM public.bulk_order_lines l WHERE l.customer_id=p_customer AND l.order_id=v_order_id AND l.deleted_at IS NULL),0)
      THEN RAISE EXCEPTION 'Refund exceeds cancelled goods value.'; END IF;
    END IF;
    IF v_amount > (v_totals->>'paid')::bigint THEN
      RAISE EXCEPTION 'Refund exceeds the amount paid on the faktur.';
    END IF;
  END IF;

  -- A device's shift id never exists here: re-home the cash onto the
  -- shop's open server shift, as sales, repayments and cash movements already are.
  IF p_from_sync THEN
    IF v_method = 'BANK' THEN
      v_shift_id := NULL;
    ELSIF v_shift_id IS NULL OR NOT EXISTS (
      SELECT 1 FROM public.shifts sh WHERE sh.customer_id = p_customer
        AND sh.id = v_shift_id) THEN
      v_shift_id := public.pos_ensure_shift(p_customer, p_actor, NULL);
    END IF;
  END IF;
  IF v_method = 'CASH' THEN
    IF v_shift_id IS NULL OR NOT EXISTS (
      SELECT 1 FROM public.shifts sh
      WHERE sh.customer_id = p_customer AND sh.id = v_shift_id
        AND (p_from_sync OR (sh.status = 'OPEN' AND sh.cashier_id = p_actor))) THEN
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
  IF v_kind = 'PAYMENT' THEN
    PERFORM public.pos_faktur_payment_log(
      p_customer, p_actor, v_order_id,
      COALESCE(NULLIF(v_pay->>'group_id', ''), v_id), v_created_at);
  END IF;
END;
$function$;
REVOKE ALL ON FUNCTION public.pos_bulk_order_pay_core(uuid, text, jsonb, boolean) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_pay_core(uuid, text, jsonb, boolean) TO "service_role", "postgres";

-- === ROUND6: E1-sql Faktur report ===
CREATE OR REPLACE FUNCTION public.pos_report_bulk_orders(
  p_customer uuid,
  p_start    timestamptz,
  p_end      timestamptz
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  RETURN jsonb_build_object(
    'order_count', (SELECT COUNT(*) FROM public.bulk_orders o
      WHERE o.customer_id = p_customer AND o.checked_at IS NOT NULL
        AND o.checked_at >= p_start AND o.checked_at < p_end),
    'items_total_minor_units', COALESCE((
      SELECT SUM((public.pos_bulk_order_totals(p_customer, o.id)->>'items_total')::bigint)
      FROM public.bulk_orders o
      WHERE o.customer_id = p_customer AND o.checked_at IS NOT NULL
        AND o.checked_at >= p_start AND o.checked_at < p_end), 0),
    'workers_paid_minor_units', COALESCE((
      SELECT SUM((public.pos_bulk_order_totals(p_customer, o.id)->>'workers_paid')::bigint)
      FROM public.bulk_orders o
      WHERE o.customer_id = p_customer AND o.checked_at IS NOT NULL
        AND o.checked_at >= p_start AND o.checked_at < p_end), 0),
    'unpaid_balance_minor_units', COALESCE((
      SELECT SUM((public.pos_bulk_order_totals(p_customer, o.id)->>'balance')::bigint)
      FROM public.bulk_orders o
      WHERE o.customer_id = p_customer AND o.checked_at IS NOT NULL
        AND o.checked_at >= p_start AND o.checked_at < p_end), 0),
    'orders', COALESCE((
      SELECT jsonb_agg(
        public.pos_bulk_order_json(p_customer, o.id)
        || jsonb_build_object(
             'items_total_minor_units',
               (public.pos_bulk_order_totals(p_customer, o.id)->>'items_total')::bigint,
             'workers_total_minor_units',
               (public.pos_bulk_order_totals(p_customer, o.id)->>'workers_total')::bigint,
             'paid_minor_units',
               (public.pos_bulk_order_totals(p_customer, o.id)->>'paid')::bigint,
             'balance_minor_units',
               (public.pos_bulk_order_totals(p_customer, o.id)->>'balance')::bigint)
        ORDER BY o.checked_at DESC)
      FROM public.bulk_orders o
      WHERE o.customer_id = p_customer AND o.checked_at IS NOT NULL
        AND o.checked_at >= p_start AND o.checked_at < p_end), '[]'::jsonb));
END;
$function$;
REVOKE ALL ON FUNCTION public.pos_report_bulk_orders(uuid, timestamp with time zone, timestamp with time zone) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_report_bulk_orders(uuid, timestamp with time zone, timestamp with time zone) TO "service_role", "postgres";

-- === ROUND6: E2-price Product price ===
DROP FUNCTION IF EXISTS public.pos_bulk_line_price(uuid, text, text, text, bigint);
CREATE OR REPLACE FUNCTION public.pos_bulk_line_price(
  p_customer     uuid,
  p_product      text,
  p_unit_label   text,
  p_unit_factor  bigint,
  p_discount boolean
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

  v_cust_price := CASE WHEN p_discount THEN NULLIF(v_product.discount_price_minor_units, 0) ELSE NULL END;
  IF v_cust_price IS NOT NULL THEN
    RETURN FLOOR((v_cust_price::numeric * v_factor * 2 + v_biggest) / (v_biggest * 2));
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
REVOKE ALL ON FUNCTION public.pos_bulk_line_price(uuid, text, text, bigint, boolean) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_line_price(uuid, text, text, bigint, boolean) TO "service_role", "postgres";

-- === ROUND6: E2-server Save faktur ===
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
  IF COALESCE((v_bo->>'front_balance_minor_units')::bigint, 0) < 0 THEN
    RAISE EXCEPTION 'የፊት ቀሪ cannot be negative.';
  END IF;
  IF v_pos_customer IN ('walk-in', 'giveaway') THEN
    RAISE EXCEPTION 'This customer cannot have a faktur.';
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
    IF v_status <> 'OPEN' OR v_cancelled_at IS NOT NULL
       OR NULLIF(v_bo->>'rest_moved_at','') IS NOT NULL
       OR (NOT p_from_sync AND (v_released_at IS NOT NULL OR v_bo->>'archived_at' IS NOT NULL)) THEN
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
      customer_id, id, pos_customer_id, order_no, store_id, status, note, front_balance_minor_units, discount_on,
      created_by, created_at, updated_at,
      checked_at, checked_by, released_at, released_by,
      paid_step_at, paid_step_by,
      cancelled_at, cancelled_by, archived_at, archived_by, rest_moved_at, rest_moved_by, received_at)
    VALUES (
      p_customer, v_id, v_pos_customer, NULL, v_store, v_status, v_note, COALESCE((v_bo->>'front_balance_minor_units')::bigint, 0), COALESCE((v_bo->>'discount_on')::boolean, false),
      p_actor, v_created_at, v_updated_at,
      COALESCE(v_checked_at, v_created_at), COALESCE(v_checked_by, p_actor),
      v_released_at, CASE WHEN v_released_at IS NOT NULL THEN p_actor END,
      v_paid_step_at, CASE WHEN v_paid_step_at IS NOT NULL THEN p_actor END,
      v_cancelled_at, v_cancelled_by,
      CASE WHEN p_from_sync THEN NULLIF(v_bo->>'archived_at','')::timestamptz END,
      CASE WHEN p_from_sync AND v_bo->>'archived_at' IS NOT NULL THEN p_actor END,
      CASE WHEN v_owner THEN NULLIF(v_bo->>'rest_moved_at','')::timestamptz END,
      CASE WHEN v_owner AND v_bo->>'rest_moved_at' IS NOT NULL THEN p_actor END, now());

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
        CASE WHEN p_from_sync THEN COALESCE((v_line->>'unit_price_minor_units')::bigint, 0) ELSE public.pos_bulk_line_price(p_customer, v_line->>'product_id', v_line->>'unit_label', COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000), COALESCE((v_bo->>'discount_on')::boolean, false)) END,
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
    PERFORM public.pos_faktur_state_log(p_customer, p_actor, v_id, p_from_sync, NULL, NULL);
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
    PERFORM public.pos_require_any_feature(p_customer, p_actor, ARRAY['bulk_orders','pickups']);
    IF v_status IS DISTINCT FROM v_existing.status
       OR v_cancelled_at IS DISTINCT FROM v_existing.cancelled_at
       OR (v_existing.released_at IS NOT NULL AND (
         v_released_at IS DISTINCT FROM v_existing.released_at
         OR v_released_by IS DISTINCT FROM v_existing.released_by
         OR v_pos_customer IS DISTINCT FROM v_existing.pos_customer_id
         OR v_note IS DISTINCT FROM v_existing.note
         OR v_checked_at IS DISTINCT FROM v_existing.checked_at
         OR v_checked_by IS DISTINCT FROM v_existing.checked_by
         OR v_paid_step_at IS DISTINCT FROM v_existing.paid_step_at
         OR v_paid_step_by IS DISTINCT FROM v_existing.paid_step_by))
       OR (v_bo ? 'rest_moved_at' AND (NOT p_from_sync OR NULLIF(v_bo->>'rest_moved_at','') IS NOT NULL) AND NULLIF(v_bo->>'rest_moved_at','')::timestamptz IS DISTINCT FROM v_existing.rest_moved_at)
       OR (v_existing.released_at IS NOT NULL AND (
         COALESCE((v_bo->>'front_balance_minor_units')::bigint,v_existing.front_balance_minor_units) <> v_existing.front_balance_minor_units
         OR COALESCE((v_bo->>'discount_on')::boolean,v_existing.discount_on) <> v_existing.discount_on
         OR EXISTS (
           SELECT 1 FROM public.bulk_order_lines l
           LEFT JOIN LATERAL (SELECT value AS j FROM jsonb_array_elements(COALESCE(p_payload->'lines','[]'::jsonb))
             WHERE value->>'id'=l.id LIMIT 1) x ON true
           WHERE l.customer_id=p_customer AND l.order_id=v_id AND (
             x.j IS NULL OR x.j->>'product_id' IS DISTINCT FROM l.product_id
             OR (x.j->>'unit_label') IS DISTINCT FROM l.unit_label
             OR COALESCE((x.j->>'unit_factor_milliunits')::bigint,1000) <> l.unit_factor_milliunits
             OR (x.j->>'quantity_milliunits')::bigint <> l.quantity_milliunits
             OR (x.j->>'list_price_minor_units')::bigint IS DISTINCT FROM l.list_price_minor_units
             OR (x.j->>'unit_price_minor_units')::bigint <> l.unit_price_minor_units
             OR (x.j->>'workers_price_minor_units')::bigint <> l.workers_price_minor_units
             OR NULLIF(x.j->>'deleted_at','')::timestamptz IS DISTINCT FROM l.deleted_at
             OR COALESCE((x.j->>'cancelled_milliunits')::bigint,0) < l.cancelled_milliunits))
         OR EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(p_payload->'lines','[]'::jsonb)) j
           WHERE NOT EXISTS (SELECT 1 FROM public.bulk_order_lines l WHERE l.customer_id=p_customer AND l.order_id=v_id AND l.id=j->>'id'))
       ))
    THEN RAISE EXCEPTION 'Only the owner can change a released faktur.'; END IF;
    IF v_existing.released_at IS NULL AND v_released_at IS NULL THEN
      PERFORM public.pos_require_feature(p_customer,p_actor,'bulk_orders');
    END IF;
  END IF;
  IF NOT v_owner AND v_bo->>'archived_at' IS NOT NULL THEN
    PERFORM public.pos_require_feature(p_customer,p_actor,'bulk_orders');
  END IF;
  IF v_existing.archived_at IS NOT NULL AND NOT p_from_sync THEN
    RAISE EXCEPTION 'This faktur is in history.';
  END IF;
  IF NOT p_from_sync AND (v_bo->>'archived_at')::timestamptz IS DISTINCT FROM v_existing.archived_at THEN
    RAISE EXCEPTION 'Use Save to history.';
  END IF;

  IF v_existing.store_id IS DISTINCT FROM v_store THEN
    RAISE EXCEPTION 'The store cannot change after the faktur is created.';
  END IF;

  UPDATE public.bulk_orders SET
    pos_customer_id = v_pos_customer,
    store_id = v_store,
    status = v_status,
    note = v_note,
    front_balance_minor_units = COALESCE((v_bo->>'front_balance_minor_units')::bigint, v_existing.front_balance_minor_units),
    discount_on = COALESCE((v_bo->>'discount_on')::boolean, v_existing.discount_on),
    archived_at = CASE WHEN p_from_sync THEN COALESCE(v_existing.archived_at, NULLIF(v_bo->>'archived_at','')::timestamptz) ELSE v_existing.archived_at END,
    archived_by = CASE WHEN p_from_sync AND NULLIF(v_bo->>'archived_at','') IS NOT NULL
      THEN COALESCE(v_existing.archived_by, p_actor) ELSE v_existing.archived_by END,
    rest_moved_at = CASE WHEN v_owner AND v_bo ? 'rest_moved_at' THEN NULLIF(v_bo->>'rest_moved_at','')::timestamptz ELSE v_existing.rest_moved_at END,
    rest_moved_by = CASE WHEN v_owner AND v_bo ? 'rest_moved_at' THEN CASE WHEN v_bo->>'rest_moved_at' IS NOT NULL THEN p_actor END ELSE v_existing.rest_moved_by END,
    updated_at = v_updated_at,
    checked_at = COALESCE(v_existing.checked_at, v_checked_at, v_created_at),
    checked_by = COALESCE(v_existing.checked_by, v_checked_by, p_actor),
    released_at = v_released_at,
    released_by = CASE WHEN v_existing.released_at IS NULL AND v_released_at IS NOT NULL
      THEN p_actor ELSE v_existing.released_by END,
    paid_step_at = COALESCE(v_existing.paid_step_at, v_paid_step_at),
    paid_step_by = COALESCE(v_existing.paid_step_by, v_paid_step_by),
    cancelled_at = v_cancelled_at,
    cancelled_by = v_cancelled_by
  WHERE customer_id = p_customer AND id = v_id;
  PERFORM public.pos_faktur_state_log(p_customer, p_actor, v_id, p_from_sync,
    v_existing.archived_at, v_existing.rest_moved_at);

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
      IF NOT p_from_sync AND v_cancel <> 0 THEN
        RAISE EXCEPTION 'Cancel goods through cancel_bulk_order_lines.';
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
        v_qty,
        COALESCE((v_line->>'list_price_minor_units')::bigint, 0),
        CASE WHEN v_owner OR p_from_sync
             THEN COALESCE((v_line->>'unit_price_minor_units')::bigint, 0)
             ELSE public.pos_bulk_line_price(p_customer, v_line->>'product_id', v_line->>'unit_label', COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000), COALESCE((v_bo->>'discount_on')::boolean, false))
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
    IF NOT p_from_sync AND v_qty < v_taken + v_cancel THEN
      RAISE EXCEPTION 'Line quantity cannot be below taken plus cancelled.';
    END IF;
    IF NOT p_from_sync AND v_deleted IS NOT NULL AND v_taken <> 0 THEN
      RAISE EXCEPTION 'A line with taken goods cannot be deleted; cancel it instead.';
    END IF;
    IF NOT p_from_sync AND v_cancel > v_lrow.cancelled_milliunits THEN
      RAISE EXCEPTION 'Cancel goods through cancel_bulk_order_lines.';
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
      unit_price_minor_units = CASE
        WHEN NOT p_from_sync AND v_existing.discount_on IS DISTINCT FROM
          COALESCE((v_bo->>'discount_on')::boolean,v_existing.discount_on)
          AND v_lrow.product_id = v_line->>'product_id'
          AND v_lrow.unit_label IS NOT DISTINCT FROM NULLIF(v_line->>'unit_label','')
          AND (NOT v_owner OR
            COALESCE((v_line->>'unit_price_minor_units')::bigint,v_lrow.unit_price_minor_units) = v_lrow.unit_price_minor_units OR
            (v_line->>'unit_price_minor_units')::bigint = public.pos_bulk_line_price(
              p_customer,v_lrow.product_id,v_lrow.unit_label,v_lrow.unit_factor_milliunits,
              COALESCE((v_bo->>'discount_on')::boolean,v_existing.discount_on)))
          AND v_lrow.unit_price_minor_units = public.pos_bulk_line_price(p_customer,
            v_lrow.product_id,v_lrow.unit_label,v_lrow.unit_factor_milliunits,v_existing.discount_on)
        THEN public.pos_bulk_line_price(p_customer,v_lrow.product_id,v_lrow.unit_label,
          v_lrow.unit_factor_milliunits,COALESCE((v_bo->>'discount_on')::boolean,v_existing.discount_on))
        WHEN v_owner OR p_from_sync
        THEN COALESCE((v_line->>'unit_price_minor_units')::bigint,
                      v_lrow.unit_price_minor_units)
        WHEN v_lrow.product_id = v_line->>'product_id'
             AND v_lrow.unit_label IS NOT DISTINCT FROM
                 NULLIF(v_line->>'unit_label', '')
             AND v_lrow.unit_factor_milliunits = COALESCE(
                   (v_line->>'unit_factor_milliunits')::bigint,
                   v_lrow.unit_factor_milliunits)
          THEN v_lrow.unit_price_minor_units
        ELSE public.pos_bulk_line_price(p_customer, v_line->>'product_id', v_line->>'unit_label', COALESCE((v_line->>'unit_factor_milliunits')::bigint, 1000), COALESCE((v_bo->>'discount_on')::boolean, false))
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
      IF NOT p_from_sync AND v_taken <> 0 THEN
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
    IF (v_totals->>'paid')::bigint <> 0 THEN
      RAISE EXCEPTION 'Refund the payments before unchecking.';
    END IF;
    UPDATE public.bulk_order_lines l SET
      unit_cost_mm = NULL, updated_at = now()
    WHERE l.customer_id = p_customer AND l.order_id = v_id
      AND l.deleted_at IS NULL;
  END IF;

  IF NOT p_from_sync THEN
    v_totals := public.pos_bulk_order_totals(p_customer, v_id);
    v_refund := (v_totals->>'overpaid')::bigint;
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
        v_refund, 0,
        v_shift_id, p_actor, now(), now());
    END IF;
    PERFORM public.pos_bulk_order_reserve_web(
      p_customer, p_actor, v_id, v_before);
  END IF;
END;
$function$;
REVOKE ALL ON FUNCTION public.pos_bulk_order_save_core(uuid, text, jsonb, boolean) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_save_core(uuid, text, jsonb, boolean) TO "service_role", "postgres";

-- === ROUND6: E3-server Release ===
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
  PERFORM public.pos_require_feature(p_customer, p_actor, 'bulk_orders');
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
REVOKE ALL ON FUNCTION public.pos_bulk_order_release(uuid, text, text) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_release(uuid, text, text) TO "service_role", "postgres";

-- === ROUND6: E3-server Archive and rest moved ===
CREATE OR REPLACE FUNCTION public.pos_bulk_order_archive(p_customer uuid, p_actor text, p_order_id text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE o public.bulk_orders%ROWTYPE;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_actor, 'bulk_orders');
  SELECT * INTO o FROM public.bulk_orders WHERE customer_id=p_customer AND id=p_order_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Faktur not found.'; END IF;
  IF o.archived_at IS NOT NULL THEN RAISE EXCEPTION 'This faktur is in history.'; END IF;
  IF o.released_at IS NULL OR NOT EXISTS (SELECT 1 FROM public.bulk_order_lines l WHERE l.customer_id=p_customer AND l.order_id=p_order_id AND l.deleted_at IS NULL AND l.quantity_milliunits>l.cancelled_milliunits)
    OR EXISTS (SELECT 1 FROM public.bulk_order_lines l WHERE l.customer_id=p_customer AND l.order_id=p_order_id AND l.deleted_at IS NULL AND
      l.quantity_milliunits-l.cancelled_milliunits > COALESCE((SELECT SUM(CASE WHEN t.kind='TAKE' THEN t.quantity_milliunits WHEN t.kind='RETURN' THEN -t.quantity_milliunits ELSE 0 END) FROM public.bulk_order_takes t WHERE t.customer_id=p_customer AND t.line_id=l.id),0)
      AND NOT EXISTS (SELECT 1 FROM public.bulk_order_takes t WHERE t.customer_id=p_customer AND t.line_id=l.id AND t.kind='LATER'))
  THEN RAISE EXCEPTION 'Give everything or send it to ቀሪ እቃ first.'; END IF;
  IF (public.pos_bulk_order_totals(p_customer,p_order_id)->>'balance')::bigint <> 0 THEN RAISE EXCEPTION 'This faktur is not fully paid.'; END IF;
  UPDATE public.bulk_orders SET archived_at=now(), archived_by=p_actor, updated_at=now() WHERE customer_id=p_customer AND id=p_order_id;
  PERFORM public.pos_faktur_state_log(p_customer, p_actor, p_order_id, false, o.archived_at, o.rest_moved_at);
END; $$;
REVOKE ALL ON FUNCTION public.pos_bulk_order_archive(uuid,text,text) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_archive(uuid,text,text) TO "service_role", "postgres";
CREATE OR REPLACE FUNCTION public.pos_bulk_order_set_rest_moved(p_customer uuid,p_actor text,p_order_id text,p_moved boolean)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_old timestamptz;
BEGIN
  IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN RAISE EXCEPTION 'Only an active owner can do this.'; END IF;
  SELECT rest_moved_at INTO v_old FROM public.bulk_orders
    WHERE customer_id=p_customer AND id=p_order_id FOR UPDATE;
  UPDATE public.bulk_orders SET rest_moved_at=CASE WHEN p_moved THEN now() END,
    rest_moved_by=CASE WHEN p_moved THEN p_actor END, updated_at=now()
    WHERE customer_id=p_customer AND id=p_order_id AND archived_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'This faktur is in history or was not found.'; END IF;
  PERFORM public.pos_faktur_state_log(p_customer, p_actor, p_order_id, false, NULL, v_old);
END; $$;
REVOKE ALL ON FUNCTION public.pos_bulk_order_set_rest_moved(uuid,text,text,boolean) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_set_rest_moved(uuid,text,text,boolean) TO "service_role", "postgres";

-- === ROUND6: E3-server Reserve permission ===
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
  PERFORM public.pos_require_any_feature(p_customer, p_actor, ARRAY['bulk_orders','pickups']);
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
REVOKE ALL ON FUNCTION public.pos_bulk_order_reserve_core(uuid,text,jsonb) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_reserve_core(uuid,text,jsonb) TO "service_role", "postgres";

-- === ROUND6: E4 Payment for one faktur ===
DROP FUNCTION IF EXISTS public.pos_faktur_pay(uuid,text,text,text,bigint,bigint,boolean,text,text);
CREATE OR REPLACE FUNCTION public.pos_faktur_pay(p_customer uuid,p_actor text,p_order_id text,
 p_cash bigint,p_bank bigint,p_full boolean,p_shift_id text,p_group_id text)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE t jsonb; due bigint; amount bigint := COALESCE(p_cash,0)+COALESCE(p_bank,0);
 g text := COALESCE(NULLIF(p_group_id,''),gen_random_uuid()::text); sh text; a bigint; w bigint; leg record;
BEGIN
  IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN RAISE EXCEPTION 'Only an active owner can do this.'; END IF;
  PERFORM 1 FROM public.bulk_orders WHERE customer_id=p_customer AND id=p_order_id
    AND status='OPEN' AND archived_at IS NULL AND rest_moved_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'This faktur cannot be paid.'; END IF;
  t := public.pos_bulk_order_totals(p_customer,p_order_id);
  due := (t->>'balance')::bigint;
  IF COALESCE(p_cash,0)<0 OR COALESCE(p_bank,0)<0 OR amount<=0 OR amount>due OR (p_full AND amount<>due)
  THEN RAISE EXCEPTION 'Enter an amount within this faktur’s balance.'; END IF;
  SELECT id INTO sh FROM public.shifts WHERE customer_id=p_customer AND cashier_id=p_actor AND status='OPEN' LIMIT 1;
  IF COALESCE(p_cash,0)>0 AND sh IS NULL THEN RAISE EXCEPTION 'Cash faktur payments need an open shift.'; END IF;
  FOR leg IN SELECT * FROM (VALUES ('CASH',COALESCE(p_cash,0)), ('BANK',COALESCE(p_bank,0))) AS x(method,amount) LOOP
    a := leg.amount;
    IF a>0 THEN
      t := public.pos_bulk_order_totals(p_customer,p_order_id);
      w := LEAST(GREATEST(a-GREATEST((t->>'items_total')::bigint-(t->>'items_paid')::bigint,0),0),
                 GREATEST((t->>'workers_total')::bigint-(t->>'workers_paid')::bigint,0));
      PERFORM public.pos_bulk_order_pay_core(p_customer,p_actor,jsonb_build_object('bulk_order_payment',
        jsonb_build_object('id',gen_random_uuid()::text,'order_id',p_order_id,'kind','PAYMENT',
          'method',leg.method,
          'amount_minor_units',a,'items_part_minor_units',a-w,'workers_part_minor_units',w,
          'shift_id',sh,'group_id',g,'created_at',now())));
    END IF;
  END LOOP;
  RETURN g;
END; $$;
REVOKE ALL ON FUNCTION public.pos_faktur_pay(uuid,text,text,bigint,bigint,boolean,text,text) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_faktur_pay(uuid,text,text,bigint,bigint,boolean,text,text) TO "service_role", "postgres";

-- === ROUND6: E6 Cancel and refund ===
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
  v_old_totals jsonb;
  v_value bigint;
BEGIN
  IF v_cancel_all THEN
    IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN RAISE EXCEPTION 'Only an active owner can do this.'; END IF;
  ELSE
    PERFORM public.pos_require_any_feature(p_customer,p_actor,ARRAY['bulk_orders','pickups']);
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
  v_old_totals := public.pos_bulk_order_totals(p_customer,p_order_id);
  IF v_order.archived_at IS NOT NULL AND v_cancel_all THEN RAISE EXCEPTION 'This faktur is in history.'; END IF;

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
      IF NOT EXISTS (SELECT 1 FROM public.bulk_order_takes t WHERE t.customer_id=p_customer AND t.line_id=v_lid AND t.kind='LATER') THEN
        IF v_order.archived_at IS NOT NULL THEN RAISE EXCEPTION 'This faktur is in history.'; END IF;
        IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN RAISE EXCEPTION 'Only an active owner can do this.'; END IF;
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
  v_value := (v_old_totals->>'grand_total')::bigint - (v_totals->>'grand_total')::bigint;
  v_refund := LEAST(v_value, (v_old_totals->>'paid')::bigint);
  IF v_refund > 0 AND upper(COALESCE(p_refund_method,'')) = 'REST' THEN
    IF v_value > (v_old_totals->>'balance')::bigint THEN
      RAISE EXCEPTION 'Only % is unpaid. Give the money back by cash or bank.', v_old_totals->>'balance';
    END IF;
  ELSIF v_refund > 0 THEN
    IF p_refund_method IS NULL OR upper(p_refund_method) NOT IN ('CASH','BANK') THEN
      RAISE EXCEPTION 'Choose how to give the money back.';
    END IF;
    v_items_ref := v_refund;
    v_workers_ref := 0;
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
REVOKE ALL ON FUNCTION public.pos_bulk_order_cancel_lines(uuid,text,text,jsonb,text) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_cancel_lines(uuid,text,text,jsonb,text) TO "service_role", "postgres";

-- === ROUND6: E9-core Take sync ===
DROP FUNCTION IF EXISTS public.pos_bulk_order_take_core(uuid,text,jsonb);
CREATE OR REPLACE FUNCTION public.pos_bulk_order_take_core(
  p_customer uuid,
  p_actor    text,
  p_payload  jsonb,
  p_from_sync boolean DEFAULT false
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
  IF NOT p_from_sync AND v_order.status <> 'OPEN' THEN
    RAISE EXCEPTION 'Faktur is not open.';
  END IF;

  v_active := v_line.quantity_milliunits - v_line.cancelled_milliunits;
  v_taken := public.pos_bulk_order_line_taken(p_customer, v_line_id);
  v_untaken := v_active - v_taken;

  IF EXISTS (SELECT 1 FROM public.bulk_order_takes WHERE customer_id=p_customer AND id=v_id) THEN RETURN; END IF;
  IF NOT p_from_sync AND v_order.archived_at IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.bulk_order_takes WHERE customer_id=p_customer AND line_id=v_line_id AND kind='LATER')
  THEN RAISE EXCEPTION 'This faktur is in history.'; END IF;
  IF v_kind = 'TAKE' THEN
    IF NOT v_owner THEN
      IF EXISTS (SELECT 1 FROM public.bulk_order_takes WHERE customer_id=p_customer AND line_id=v_line_id AND kind='LATER') THEN
        PERFORM public.pos_require_any_feature(p_customer,p_actor,ARRAY['bulk_orders_take','pickups']);
      ELSE
        PERFORM public.pos_require_feature(p_customer,p_actor,'bulk_orders_take');
      END IF;
    END IF;
    IF NOT p_from_sync AND v_order.released_at IS NULL AND NOT EXISTS (
      SELECT 1 FROM public.bulk_order_takes t
       WHERE t.customer_id = p_customer AND t.line_id = v_line_id
         AND t.kind = 'LATER') THEN
      RAISE EXCEPTION 'Faktur is not released.';
    END IF;
    IF NOT p_from_sync AND v_qty > v_untaken THEN
      RAISE EXCEPTION 'Take exceeds the untaken quantity.';
    END IF;
  ELSIF v_kind = 'LATER' THEN
    IF NOT v_owner THEN
      PERFORM public.pos_require_any_feature(p_customer,p_actor,ARRAY['bulk_orders','bulk_orders_take']);
    END IF;
    IF NOT p_from_sync AND v_order.released_at IS NULL THEN
      RAISE EXCEPTION 'Faktur is not released.';
    END IF;
    IF NOT p_from_sync AND (v_qty <> v_untaken OR v_qty <= 0) THEN
      RAISE EXCEPTION 'LATER quantity must equal the untaken quantity.';
    END IF;
  ELSE
    IF NOT v_owner THEN
      RAISE EXCEPTION 'Only an active owner can return faktur goods.';
    END IF;
    IF NOT p_from_sync AND v_qty > v_taken THEN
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
REVOKE ALL ON FUNCTION public.pos_bulk_order_take_core(uuid,text,jsonb,boolean) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_bulk_order_take_core(uuid,text,jsonb,boolean) TO "service_role", "postgres";

-- The single-faktur payment action replaces the legacy paid step and payment.
DROP FUNCTION IF EXISTS public.pos_bulk_order_pay(uuid,text,text,bigint,bigint,text);
DROP FUNCTION IF EXISTS public.pos_bulk_order_mark_paid_step(uuid,text,text);

-- === ROUND6: E-fix5 product creation ===
CREATE OR REPLACE FUNCTION public.pos_create_inventory_product(
  p_customer      uuid,
  p_user          text,
  p_product       jsonb,
  p_store_id      text,
  p_on_hand       bigint,
  p_reorder       bigint
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_product_id text := COALESCE(NULLIF(p_product->>'id', ''), gen_random_uuid()::text);
  v_name       text := btrim(COALESCE(p_product->>'name', ''));
  v_unit       text := btrim(COALESCE(p_product->>'unit', ''));
  v_sell       bigint := COALESCE((p_product->>'selling_price_minor_units')::bigint, -1);
  v_discount bigint := (p_product->>'discount_price_minor_units')::bigint;
  v_buy        bigint := COALESCE((p_product->>'bought_price_minor_units')::bigint, 0);
  v_code       text;
  v_inv_id     text := gen_random_uuid()::text;
  v_image      text := NULLIF(p_product->>'image_data', '');
  v_rows       bigint;
BEGIN
  IF v_name = '' THEN RAISE EXCEPTION 'A product name is required.'; END IF;
  IF v_unit = '' THEN RAISE EXCEPTION 'A unit is required.'; END IF;
  IF v_discount > v_sell OR v_discount < 0 THEN RAISE EXCEPTION 'Discount cannot be above the selling price or negative.'; END IF;
  IF v_sell < 0 OR v_buy < 0 THEN RAISE EXCEPTION 'Prices cannot be negative.'; END IF;
  IF p_on_hand < 0 OR p_reorder < 0 THEN
    RAISE EXCEPTION 'Quantities cannot be negative.';
  END IF;
  -- Lock the live store row: pos_delete_store takes the same lock before
  -- tombstoning, so stock creation and store deletion serialize on it.
  PERFORM 1 FROM public.stores
  WHERE customer_id = p_customer AND id = p_store_id AND deleted_at IS NULL
  FOR UPDATE;
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows = 0 THEN
    RAISE EXCEPTION 'The selected store does not exist.';
  END IF;
  -- Product names are unique per tenant (case/space-insensitive) in the
  -- native repository. Serialize this check across tills and across both
  -- creation paths (this RPC and pos_sync_apply) so two devices cannot pass
  -- the check concurrently and create indistinguishable saved names.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(
      p_customer::text || ':' || lower(v_name),
      0
    )
  );
  IF EXISTS (
    SELECT 1 FROM public.pos_products
    WHERE customer_id = p_customer
      AND lower(btrim(name)) = lower(v_name)
  ) THEN
    RAISE EXCEPTION 'A product named "%" already exists.', v_name;
  END IF;
  -- pos_products.code is nullable here but a duplicate would still collide
  -- on the tenant+code index when one exists; fall back to the id.
  v_code := NULLIF(btrim(COALESCE(p_product->>'code', '')), '');
  IF v_code IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.pos_products
    WHERE customer_id = p_customer AND code = v_code AND id <> v_product_id
  ) THEN
    v_code := v_product_id;
  END IF;
  IF v_code IS NULL THEN v_code := v_product_id; END IF;

  -- Same image budget pos_sync_apply enforces: ~190 KB base64 is what the
  -- encodeProof pipeline guarantees; 400k chars leaves headroom.
  IF v_image IS NOT NULL THEN
    IF length(v_image) > 400000
       OR (length(v_image) % 4) <> 0
       OR v_image !~ '^[A-Za-z0-9+/]+={0,2}$' THEN
      RAISE EXCEPTION 'Product image is not valid base64 image data.';
    END IF;
  END IF;

  -- F1: bought price is a cost field — actors without cost_profit store 0.
  IF NOT public.pos_user_has_feature(p_customer, p_user, 'cost_profit') THEN
    v_buy := 0;
  END IF;

  INSERT INTO public.pos_products (
    id, customer_id, name, code, category, unit,
    selling_price_minor_units, bought_price_minor_units, discount_price_minor_units,
    pack_units_json, is_active, created_at, updated_at)
  VALUES (
    v_product_id, p_customer, v_name, v_code,
    NULLIF(p_product->>'category', ''), v_unit,
    v_sell, v_buy, v_discount,
    NULLIF(p_product->>'pack_units_json', ''),
    1, now(), now());

  INSERT INTO public.store_inventory (
    id, customer_id, store_id, product_id,
    on_hand_milliunits, reorder_milliunits, created_at, updated_at)
  VALUES (
    v_inv_id, p_customer, p_store_id, v_product_id,
    p_on_hand, p_reorder, now(), now());

  -- Optional photo, same transaction: an invalid image raises above and
  -- rolls the product and its opening stock back with it.
  IF v_image IS NOT NULL THEN
    INSERT INTO public.product_images (
      customer_id, product_id, image_data, created_at, updated_at)
    VALUES (p_customer, v_product_id, v_image, now(), now());
  END IF;

  RETURN jsonb_build_object(
    'product_id', v_product_id, 'inventory_id', v_inv_id);
END;
$$;
REVOKE ALL ON FUNCTION public.pos_create_inventory_product(uuid, text, jsonb, text, bigint, bigint)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_create_inventory_product(uuid, text, jsonb, text, bigint, bigint)
  TO service_role;



CREATE OR REPLACE FUNCTION public.pos_create_inventory_product_multi(
  p_customer      uuid,
  p_user          text,
  p_product       jsonb,
  p_store_stocks  jsonb
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_product_id text := COALESCE(NULLIF(p_product->>'id', ''), gen_random_uuid()::text);
  v_name       text := btrim(COALESCE(p_product->>'name', ''));
  v_unit       text := btrim(COALESCE(p_product->>'unit', ''));
  v_sell       bigint := COALESCE((p_product->>'selling_price_minor_units')::bigint, -1);
  v_discount bigint := (p_product->>'discount_price_minor_units')::bigint;
  v_buy        bigint := COALESCE((p_product->>'bought_price_minor_units')::bigint, 0);
  v_code       text;
  v_category   text := NULLIF(p_product->>'category', '');
  v_weight_text text := NULLIF(p_product->>'weight_text', '');
  v_desc_text  text := NULLIF(p_product->>'description_text', '');
  v_image_id   text := NULLIF(p_product->>'image_id', '');
  v_store_stock jsonb;
  v_inv_id     text;
  v_store_count integer := 0;
BEGIN
  IF v_name = '' THEN RAISE EXCEPTION 'A product name is required.'; END IF;
  IF v_unit = '' THEN RAISE EXCEPTION 'A unit is required.'; END IF;
  IF v_discount > v_sell OR v_discount < 0 THEN RAISE EXCEPTION 'Discount cannot be above the selling price or negative.'; END IF;
  IF v_sell < 0 OR v_buy < 0 THEN RAISE EXCEPTION 'Prices cannot be negative.'; END IF;

  -- Validate all store stocks
  IF p_store_stocks IS NULL OR jsonb_typeof(p_store_stocks) <> 'array' THEN
    RAISE EXCEPTION 'store_stocks must be a non-empty array.';
  END IF;
  v_store_count := jsonb_array_length(p_store_stocks);
  IF v_store_count = 0 THEN
    RAISE EXCEPTION 'At least one store stock is required.';
  END IF;

  -- Validate each stock entry
  FOR v_store_stock IN SELECT * FROM jsonb_array_elements(p_store_stocks)
  LOOP
    IF (v_store_stock->>'store_id') IS NULL OR btrim(v_store_stock->>'store_id') = '' THEN
      RAISE EXCEPTION 'Each store stock must have a store_id.';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.stores
      WHERE customer_id = p_customer AND id = btrim(v_store_stock->>'store_id') AND deleted_at IS NULL
    ) THEN
      RAISE EXCEPTION 'Store "%" does not exist.', btrim(v_store_stock->>'store_id');
    END IF;
    IF (v_store_stock->>'on_hand_milliunits') IS NULL OR (v_store_stock->>'on_hand_milliunits')::bigint < 0 THEN
      RAISE EXCEPTION 'on_hand_milliunits must be non-negative.';
    END IF;
    IF (v_store_stock->>'reorder_milliunits') IS NULL OR (v_store_stock->>'reorder_milliunits')::bigint < 0 THEN
      RAISE EXCEPTION 'reorder_milliunits must be non-negative.';
    END IF;
  END LOOP;

  -- Check duplicate active product name
  IF EXISTS (
    SELECT 1 FROM public.pos_products
    WHERE customer_id = p_customer AND is_active = 1
      AND lower(btrim(name)) = lower(v_name)
  ) THEN
    RAISE EXCEPTION 'A product named "%" already exists.', v_name;
  END IF;

  -- Handle SKU/code
  v_code := NULLIF(btrim(COALESCE(p_product->>'code', '')), '');
  IF v_code IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.pos_products
    WHERE customer_id = p_customer AND code = v_code AND id <> v_product_id
  ) THEN
    v_code := v_product_id;
  END IF;
  IF v_code IS NULL THEN v_code := v_product_id; END IF;

  -- F1: bought price is a cost field — actors without cost_profit store 0.
  IF NOT public.pos_user_has_feature(p_customer, p_user, 'cost_profit') THEN
    v_buy := 0;
  END IF;

  -- Create product
  INSERT INTO public.pos_products (
    id, customer_id, name, code, category, unit,
    selling_price_minor_units, bought_price_minor_units, discount_price_minor_units,
    weight_text, description_text, image_id, pack_units_json,
    is_active, created_at, updated_at)
  VALUES (
    v_product_id, p_customer, v_name, v_code,
    v_category, v_unit,
    v_sell, v_buy, v_discount,
    v_weight_text, v_desc_text, v_image_id,
    NULLIF(p_product->>'pack_units_json', ''),
    1, now(), now());

  -- Create all store_inventory rows atomically
  FOR v_store_stock IN SELECT * FROM jsonb_array_elements(p_store_stocks)
  LOOP
    v_inv_id := gen_random_uuid()::text;
    INSERT INTO public.store_inventory (
      id, customer_id, store_id, product_id,
      on_hand_milliunits, reorder_milliunits, created_at, updated_at)
    VALUES (
      v_inv_id, p_customer, btrim(v_store_stock->>'store_id'), v_product_id,
      (v_store_stock->>'on_hand_milliunits')::bigint,
      (v_store_stock->>'reorder_milliunits')::bigint,
      now(), now());
  END LOOP;

  RETURN jsonb_build_object('product_id', v_product_id, 'store_count', v_store_count);
END;
$$;
REVOKE ALL ON FUNCTION public.pos_create_inventory_product_multi(uuid, text, jsonb, jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_create_inventory_product_multi(uuid, text, jsonb, jsonb)
  TO service_role;

-- === ROUND6: G4 giveaway cost ===
CREATE OR REPLACE FUNCTION public.pos_report_profit_summary(
  p_customer   uuid,
  p_user       text,
  p_start      timestamp with time zone,
  p_end        timestamp with time zone,
  p_product_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_started  timestamp with time zone;
  v_tracked  boolean;
  v_sales    bigint := 0;
  v_revenue  bigint := 0;
  v_cost     bigint := 0;
  v_gross    bigint := 0;
  v_costed   bigint := 0;
  v_missing  bigint := 0;
  v_loss     bigint := 0;
  v_giveaway bigint := 0;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_user, 'reports');
  PERFORM public.pos_require_feature(p_customer, p_user, 'cost_profit');

  SELECT started_at INTO v_started FROM public.pos_cost_tracking LIMIT 1;
  v_tracked := v_started IS NOT NULL AND p_end > v_started;

  SELECT count(DISTINCT r.sale_id),
         COALESCE(SUM(r.revenue_minor), 0),
         COALESCE(SUM(r.cost_minor) FILTER (WHERE r.tracked AND r.has_cost), 0),
         COALESCE(SUM(CASE WHEN r.tracked AND r.has_cost
                           THEN r.revenue_minor - r.cost_minor ELSE 0 END), 0),
         COALESCE(SUM(CASE WHEN r.tracked AND r.has_cost
                           THEN r.revenue_minor ELSE 0 END), 0),
         COALESCE(COUNT(*) FILTER (WHERE r.tracked AND NOT r.has_cost), 0)
    INTO v_sales, v_revenue, v_cost, v_gross, v_costed, v_missing
    FROM public.pos_report_sale_revenue_lines(
           p_customer, p_start, p_end, p_product_id) r;

  SELECT COALESCE(SUM(r.cost_minor),0) INTO v_giveaway
    FROM public.pos_report_sale_revenue_lines(p_customer,p_start,p_end,p_product_id) r
    JOIN public.sales s ON s.customer_id=p_customer AND s.id=r.sale_id
    WHERE s.customer_id IS NOT NULL AND s.credit_customer_id='giveaway'
      AND r.tracked AND r.has_cost;

  SELECT COALESCE(SUM(l.loss_minor), 0) INTO v_loss
    FROM public.pos_report_stock_loss_totals(
           p_customer, p_start, p_end, p_product_id) l;

  RETURN jsonb_build_object(
    'revenue_minor', v_revenue,
    'cost_minor', CASE WHEN v_tracked THEN to_jsonb(v_cost - v_giveaway) END,
    'giveaway_cost_minor', v_giveaway,
    'gross_profit_minor', CASE WHEN v_tracked THEN to_jsonb(v_gross + v_giveaway) END,
    'stock_loss_minor', v_loss,
    'net_profit_minor',
      CASE WHEN v_tracked THEN to_jsonb(v_gross - v_loss) END,
    'margin_basis_points',
      CASE WHEN v_tracked AND v_costed > 0
           THEN to_jsonb(round(v_gross::numeric * 10000 / v_costed)::bigint)
      END,
    'sales_count', v_sales,
    'missing_cost_lines', CASE WHEN v_tracked THEN v_missing ELSE 0 END,
    'tracking_started_at', to_jsonb(v_started)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.pos_report_profit_summary(
  uuid, text, timestamp with time zone, timestamp with time zone, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_report_profit_summary(
  uuid, text, timestamp with time zone, timestamp with time zone, text)
  TO "service_role", "postgres";

-- === ROUND6: C9 faktur lines of the activity log (web and sync, same words as the tablet) ===
CREATE OR REPLACE FUNCTION public.pos_format_br(p_minor bigint)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
  SELECT CASE WHEN p_minor < 0 THEN '-' ELSE '' END
    || btrim(to_char(abs(p_minor) / 100, 'FM999,999,999,999,999,990'))
    || CASE WHEN abs(p_minor) % 100 = 0 THEN ''
            ELSE '.' || lpad((abs(p_minor) % 100)::text, 2, '0') END
    || ' Br';
$$;
REVOKE ALL ON FUNCTION public.pos_format_br(bigint) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_format_br(bigint) TO "service_role", "postgres";

CREATE OR REPLACE FUNCTION public.pos_faktur_sentence(p_customer uuid, p_order_id text)
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT CASE WHEN o.order_no IS NULL THEN 'F-' || upper(left(o.id, 6))
              ELSE 'F-' || lpad(o.order_no::text, GREATEST(5, length(o.order_no::text)), '0') END
    || COALESCE(' for ' || NULLIF(c.name, ''), '')
  FROM public.bulk_orders o
  LEFT JOIN public.pos_customers c
    ON c.customer_id = o.customer_id AND c.id = o.pos_customer_id
  WHERE o.customer_id = p_customer AND o.id = p_order_id;
$$;
REVOKE ALL ON FUNCTION public.pos_faktur_sentence(uuid, text) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_faktur_sentence(uuid, text) TO "service_role", "postgres";

-- One line per payment group: cash + bank paid together stay one line, and a
-- replay rewrites the same row.
CREATE OR REPLACE FUNCTION public.pos_faktur_payment_log(
  p_customer uuid, p_actor text, p_order_id text, p_group text, p_at timestamptz)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  SELECT 'fpay:' || p_order_id || ':' || p_group, p_customer, p_actor, 'FAKTUR_PAYMENT',
    'Paid ' || public.pos_format_br(SUM(bp.amount_minor_units)::bigint)
      || ' on faktur ' || public.pos_faktur_sentence(p_customer, p_order_id) || '.',
    p_at
  FROM public.bulk_order_payments bp
  WHERE bp.customer_id = p_customer AND bp.order_id = p_order_id
    AND bp.kind = 'PAYMENT' AND COALESCE(bp.group_id, bp.id) = p_group
  HAVING COUNT(*) > 0
  ON CONFLICT (customer_id, id) DO UPDATE SET details = EXCLUDED.details;
$$;
REVOKE ALL ON FUNCTION public.pos_faktur_payment_log(uuid, text, text, text, timestamptz) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_faktur_payment_log(uuid, text, text, text, timestamptz) TO "service_role", "postgres";

-- Logs only a real change of archived_at / rest_moved_at. From sync the
-- payments of the faktur may land later, so the line carries no amount.
CREATE OR REPLACE FUNCTION public.pos_faktur_state_log(
  p_customer uuid, p_actor text, p_order_id text, p_from_sync boolean,
  p_old_archived timestamptz, p_old_moved timestamptz)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  o public.bulk_orders%ROWTYPE;
  t jsonb;
  v_rest text;
BEGIN
  SELECT * INTO o FROM public.bulk_orders WHERE customer_id = p_customer AND id = p_order_id;
  IF o.archived_at IS NOT NULL AND p_old_archived IS NULL THEN
    INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
    VALUES (gen_random_uuid()::text, p_customer, p_actor, 'FAKTUR_ARCHIVED',
      'Saved faktur ' || public.pos_faktur_sentence(p_customer, p_order_id)
        || ' to history. 0 Br remaining.', o.archived_at);
  END IF;
  IF (o.rest_moved_at IS NULL) <> (p_old_moved IS NULL) THEN
    IF NOT p_from_sync THEN
      t := public.pos_bulk_order_totals(p_customer, p_order_id);
      v_rest := ': ' || public.pos_format_br(GREATEST(
        (t->>'grand_total')::bigint - (t->>'paid')::bigint, 0));
    END IF;
    INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
    VALUES (gen_random_uuid()::text, p_customer, p_actor,
      CASE WHEN o.rest_moved_at IS NULL THEN 'FAKTUR_REST_UNDONE' ELSE 'FAKTUR_REST_MOVED' END,
      CASE WHEN o.rest_moved_at IS NULL THEN 'Restored' ELSE 'Moved' END
        || ' rest on faktur ' || public.pos_faktur_sentence(p_customer, p_order_id)
        || COALESCE(v_rest, '') || '.', COALESCE(o.rest_moved_at, now()));
  END IF;
END; $$;
REVOKE ALL ON FUNCTION public.pos_faktur_state_log(uuid, text, text, boolean, timestamptz, timestamptz) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_faktur_state_log(uuid, text, text, boolean, timestamptz, timestamptz) TO "service_role", "postgres";

-- === ROUND6: C8 Home/Giveaway guards on sale edit and swap ===
-- Only Home/Giveaway has zero prices, and it has nothing else.
ALTER FUNCTION public.pos_sale_edit_apply_core(uuid, text, jsonb)
  RENAME TO pos_sale_edit_apply_base;
REVOKE ALL ON FUNCTION public.pos_sale_edit_apply_base(uuid, text, jsonb)
  FROM PUBLIC, "anon", "authenticated", "service_role";
CREATE OR REPLACE FUNCTION public.pos_sale_edit_apply_core(
  p_customer uuid, p_user text, p_payload jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE
  v_buyer text;
  v_lines jsonb;
  v_pays jsonb;
BEGIN
  -- The tablet stores the two snapshots as text and sends them that way.
  IF jsonb_typeof(p_payload->'after_json') = 'string' THEN
    p_payload := p_payload || jsonb_build_object(
      'after_json', (p_payload->>'after_json')::jsonb,
      'before_json', (p_payload->>'before_json')::jsonb);
  END IF;
  v_lines := COALESCE(p_payload->'after_json'->'lines', p_payload->'lines');
  v_pays := COALESCE(p_payload->'after_json'->'payments', p_payload->'payments');
  SELECT credit_customer_id INTO v_buyer FROM public.sales
    WHERE customer_id = p_customer AND id = p_payload->>'sale_id' FOR UPDATE;
  -- The base function reports missing lines or payments itself.
  IF FOUND AND jsonb_typeof(v_lines) = 'array' AND jsonb_typeof(v_pays) = 'array'
     AND NOT EXISTS (SELECT 1 FROM public.sale_revisions
       WHERE customer_id = p_customer AND id = p_payload->>'revision_id') THEN
    IF v_buyer = 'giveaway' THEN
      IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_lines) l WHERE COALESCE(
             NULLIF(l->>'unit_price_snapshot_minor_units', '')::bigint,
             NULLIF(l->>'unit_price_minor_units', '')::bigint, 0) <> 0)
         OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_pays) p
             WHERE COALESCE((p->>'amount_minor_units')::bigint, 0) <> 0) THEN
        RAISE EXCEPTION 'Home/Giveaway stays free: no price and no payment.';
      END IF;
    ELSIF EXISTS (SELECT 1 FROM jsonb_array_elements(v_lines) l
        WHERE COALESCE(
             NULLIF(l->>'unit_price_snapshot_minor_units', '')::bigint,
             NULLIF(l->>'unit_price_minor_units', '')::bigint, 0) = 0
          -- A line that was already free before this rule may stay.
          AND NOT EXISTS (SELECT 1 FROM public.sale_items si
            WHERE si.customer_id = p_customer AND si.sale_id = p_payload->>'sale_id'
              AND si.product_id = l->>'product_id'
              AND si.unit_price_snapshot_minor_units = 0)) THEN
      RAISE EXCEPTION 'Only Home/Giveaway can have a zero price.';
    END IF;
  END IF;
  RETURN public.pos_sale_edit_apply_base(p_customer, p_user, p_payload);
END;
$function$;
REVOKE ALL ON FUNCTION public.pos_sale_edit_apply_core(uuid, text, jsonb) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_sale_edit_apply_core(uuid, text, jsonb) TO "service_role", "postgres";

ALTER FUNCTION public.pos_swap_collect_later(uuid, text, text, jsonb, jsonb, jsonb)
  RENAME TO pos_swap_collect_later_base;
REVOKE ALL ON FUNCTION public.pos_swap_collect_later_base(uuid, text, text, jsonb, jsonb, jsonb)
  FROM PUBLIC, "anon", "authenticated", "service_role";
CREATE OR REPLACE FUNCTION public.pos_swap_collect_later(
  p_customer uuid, p_user text, p_sale_id text, p_cancel_lines jsonb,
  p_new_sale jsonb, p_initial_pickups jsonb DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
BEGIN
  IF jsonb_typeof(p_new_sale->'items') = 'array' AND EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_new_sale->'items') i
    WHERE COALESCE(
      NULLIF(i->>'unit_price_snapshot_minor_units', '')::bigint,
      NULLIF(i->>'unit_price_minor_units', '')::bigint, 0) = 0) THEN
    RAISE EXCEPTION 'Only Home/Giveaway can have a zero price.';
  END IF;
  RETURN public.pos_swap_collect_later_base(
    p_customer, p_user, p_sale_id, p_cancel_lines, p_new_sale, p_initial_pickups);
END;
$function$;
REVOKE ALL ON FUNCTION public.pos_swap_collect_later(uuid, text, text, jsonb, jsonb, jsonb) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_swap_collect_later(uuid, text, text, jsonb, jsonb, jsonb) TO "service_role", "postgres";

-- === ROUND6: M13 purchase void ===
-- What a void takes back per product, and who already took it when the
-- purchase's store is short. Quantities are smallest-unit milliunits.
CREATE OR REPLACE FUNCTION public.pos_purchase_void_check(
  p_customer uuid, p_purchase_id text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $function$
DECLARE
  p public.direct_purchases%ROWTYPE;
  v_lines jsonb;
  v_takers jsonb := '[]'::jsonb;
BEGIN
  SELECT * INTO p FROM public.direct_purchases
    WHERE customer_id = p_customer AND id = p_purchase_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase not found.'; END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'product_id', g.product_id, 'product_name', g.product_name,
      'unit', g.unit, 'unit_factor_milliunits', g.factor,
      'bought_milliunits', g.bought,
      'bought_value', g.bought_value,
      'on_hand_milliunits', COALESCE((SELECT si.on_hand_milliunits
        FROM public.store_inventory si
        WHERE si.customer_id = p_customer AND si.store_id = p.store_id
          AND si.product_id = g.product_id AND si.deleted_at IS NULL), 0))
      ORDER BY g.first_line), '[]'::jsonb)
    INTO v_lines
  FROM (
    SELECT l.product_id,
           (array_agg(l.product_name ORDER BY l.line_no))[1] AS product_name,
           (array_agg(l.unit ORDER BY l.line_no))[1] AS unit,
           (array_agg(l.factor ORDER BY l.line_no))[1] AS factor,
           min(l.line_no) AS first_line,
           SUM(l.smallest)::bigint AS bought,
           -- cost_mm times quantity, the same scale the app uses
           SUM(floor(l.unit_cost_minor_units::numeric * 1000000 / l.factor + 0.5)
               * l.smallest) AS bought_value
    FROM (
      SELECT dl.*, u.factor,
             (dl.quantity_milliunits * u.factor + 500) / 1000 AS smallest
      FROM public.direct_purchase_lines dl
      CROSS JOIN LATERAL (SELECT COALESCE(dl.unit_factor_milliunits,
        (SELECT x.f[array_length(x.f, 1)]
         FROM (SELECT public.pos_product_unit_factors(p_customer, dl.product_id) AS f) x),
        1000) AS factor) u
      WHERE dl.customer_id = p_customer AND dl.purchase_id = p_purchase_id
    ) l
    GROUP BY l.product_id
  ) g;

  SELECT COALESCE(jsonb_agg(to_jsonb(t) ORDER BY t.created_at DESC), '[]'::jsonb)
    INTO v_takers
  FROM (
    WITH short AS (
      SELECT x->>'product_id' AS product_id FROM jsonb_array_elements(v_lines) x
      WHERE (x->>'on_hand_milliunits')::bigint < (x->>'bought_milliunits')::bigint
    )
    SELECT * FROM (
      SELECT 'SALE' AS kind, s.id, s.receipt_number AS reference,
             COALESCE(c.name, 'Berari') AS customer_name, s.created_at,
             i.product_id, i.product_name_snapshot AS product_name,
             public.pos_billed_to_smallest(
               i.billing_quantity_milliunits, i.unit_factor_milliunits)
             - COALESCE((SELECT SUM(k.quantity_milliunits)
                 FROM public.sale_pickups k
                 WHERE k.customer_id = p_customer AND k.sale_item_id = i.id
                   AND k.kind = 'CANCEL'), 0)::bigint AS quantity_milliunits
      FROM public.sale_items i
      JOIN public.sales s ON s.customer_id = i.customer_id AND s.id = i.sale_id
      LEFT JOIN public.pos_customers c
        ON c.customer_id = s.customer_id AND c.id = s.credit_customer_id
      WHERE i.customer_id = p_customer AND s.status = 'COMPLETED'
        AND i.stock_store_id = p.store_id AND s.created_at >= p.purchased_at
        AND i.product_id IN (SELECT product_id FROM short)
      UNION ALL
      SELECT 'FAKTUR', o.id, 'F-' || COALESCE(lpad(o.order_no::text, 5, '0'),
               upper(left(o.id, 6))), c.name, o.created_at,
             l.product_id, l.product_name_snapshot,
             (l.quantity_milliunits - l.cancelled_milliunits)
               * l.unit_factor_milliunits / 1000
      FROM public.bulk_order_lines l
      JOIN public.bulk_orders o ON o.customer_id = l.customer_id AND o.id = l.order_id
      JOIN public.pos_customers c
        ON c.customer_id = o.customer_id AND c.id = o.pos_customer_id
      WHERE l.customer_id = p_customer AND o.status = 'OPEN'
        AND l.deleted_at IS NULL AND o.store_id = p.store_id
        AND o.created_at >= p.purchased_at
        AND l.product_id IN (SELECT product_id FROM short)
    ) q
    WHERE q.quantity_milliunits > 0
    ORDER BY q.created_at DESC LIMIT 20
  ) t;
  RETURN jsonb_build_object('lines', v_lines, 'takers', v_takers);
END;
$function$;

CREATE OR REPLACE FUNCTION public.pos_purchase_void_refuse_short(p_check jsonb)
RETURNS void LANGUAGE plpgsql IMMUTABLE SET search_path = '' AS $function$
DECLARE v_name text;
BEGIN
  SELECT x->>'product_name' INTO v_name FROM jsonb_array_elements(p_check->'lines') x
    WHERE (x->>'on_hand_milliunits')::bigint < (x->>'bought_milliunits')::bigint
    LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'This purchase can''t be voided. Some of its % is already sold.', v_name;
  END IF;
END;
$function$;

-- A request never decides anything. A repeated or older request changes
-- nothing; a newer one replaces a waiting one (the owner may have rejected
-- the first on a tablet that has not signed in to the cloud yet).
CREATE OR REPLACE FUNCTION public.pos_purchase_void_request(
  p_customer uuid, p_user text, p_request_id text, p_purchase_id text,
  p_reason text, p_requested_at timestamptz)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE
  p public.direct_purchases%ROWTYPE;
  v_reason text := btrim(COALESCE(p_reason, ''));
BEGIN
  IF p_request_id IS NULL OR char_length(v_reason) NOT BETWEEN 1 AND 240 THEN
    RAISE EXCEPTION 'A void reason of 1 to 240 characters is required.';
  END IF;
  SELECT * INTO p FROM public.direct_purchases
    WHERE customer_id = p_customer AND id = p_purchase_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase not found.'; END IF;
  IF p.status = 'VOIDED' OR p.void_request_id = p_request_id
     OR p.void_requested_at >= p_requested_at THEN
    RETURN;
  END IF;
  UPDATE public.direct_purchases
     SET void_status = 'PENDING', void_request_id = p_request_id,
         void_reason = v_reason, void_requested_by = p_user,
         void_requested_at = p_requested_at,
         void_decided_by = NULL, void_decided_at = NULL, received_at = now()
   WHERE customer_id = p_customer AND id = p_purchase_id;
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid()::text, p_customer, p_user, 'PURCHASE_VOID_REQUESTED',
    'Asked to void purchase DP-' || upper(left(p_purchase_id, 8))
      || '. Reason: ' || v_reason, p_requested_at);
END;
$function$;

-- The void itself: same checks, maths and row ids as the tablet
-- (SqfliteDirectPurchaseRepository._applyVoid). Idempotent per purchase.
CREATE OR REPLACE FUNCTION public.pos_purchase_void_core(
  p_customer uuid, p_user text, p_purchase_id text, p_reason text,
  p_expected_edit_count integer DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE
  p public.direct_purchases%ROWTYPE;
  v_op text := 'pv-' || p_purchase_id;
  v_ref text := 'DP-' || upper(left(p_purchase_id, 8));
  v_reason text := btrim(COALESCE(p_reason, ''));
  v_check jsonb;
  v_line jsonb;
  v_moves jsonb := '[]'::jsonb;
  v_avgs jsonb := '{}'::jsonb;
  v_seq int := 0;
  v_avg bigint;
  v_hand bigint;
  v_qty bigint;
  v_new bigint;
  v_paid bigint;
  v_total bigint;
  v_now timestamptz := now();
BEGIN
  IF NOT public.pos_bulk_order_is_owner(p_customer, p_user) THEN
    RAISE EXCEPTION 'Only an active owner can void a purchase.';
  END IF;
  IF char_length(v_reason) NOT BETWEEN 1 AND 240 THEN
    RAISE EXCEPTION 'A void reason of 1 to 240 characters is required.';
  END IF;
  SELECT * INTO p FROM public.direct_purchases
    WHERE customer_id = p_customer AND id = p_purchase_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Purchase not found.'; END IF;
  IF p.status = 'VOIDED' THEN
    RETURN jsonb_build_object('ok', true, 'replay', true);
  END IF;
  IF p_expected_edit_count IS NOT NULL
     AND p.edit_count IS DISTINCT FROM p_expected_edit_count THEN
    RAISE EXCEPTION 'This purchase was changed on another device. It cannot be voided until this device has synced.';
  END IF;
  PERFORM 1 FROM public.store_inventory si
    WHERE si.customer_id = p_customer AND si.deleted_at IS NULL
      AND si.product_id IN (SELECT dl.product_id FROM public.direct_purchase_lines dl
        WHERE dl.customer_id = p_customer AND dl.purchase_id = p_purchase_id)
    ORDER BY si.product_id, si.store_id FOR UPDATE;
  v_check := public.pos_purchase_void_check(p_customer, p_purchase_id);
  PERFORM public.pos_purchase_void_refuse_short(v_check);

  FOR v_line IN SELECT x FROM jsonb_array_elements(v_check->'lines') x
    ORDER BY (x->>'product_id') COLLATE "C"
  LOOP
    v_seq := v_seq + 1;
    v_qty := (v_line->>'bought_milliunits')::bigint;
    SELECT pp.avg_cost_mm, COALESCE((SELECT SUM(si.on_hand_milliunits)
             FROM public.store_inventory si WHERE si.customer_id = p_customer
               AND si.product_id = pp.id AND si.deleted_at IS NULL), 0)
      INTO v_avg, v_hand
      FROM public.pos_products pp
     WHERE pp.customer_id = p_customer AND pp.id = v_line->>'product_id'
     FOR UPDATE OF pp;
    v_moves := v_moves || jsonb_build_object(
      'id', v_op || ':mv:' || v_seq, 'operation_id', v_op,
      'kind', 'ADJUSTMENT_OUT', 'store_id', p.store_id,
      'product_id', v_line->>'product_id', 'quantity_milliunits', v_qty,
      'occurred_at', v_now, 'created_at', v_now);
    v_new := NULL;
    IF v_avg IS NOT NULL AND v_hand > v_qty THEN
      v_new := floor((v_avg::numeric * v_hand - (v_line->>'bought_value')::numeric)
                     / (v_hand - v_qty) + 0.5)::bigint;
    END IF;
    v_avgs := v_avgs || jsonb_build_object(v_line->>'product_id', jsonb_build_object(
      'old', v_avg, 'new', CASE WHEN v_new > 0 THEN v_new ELSE v_avg END));
  END LOOP;

  PERFORM public.pos_apply_stock_operation(p_customer, v_op, jsonb_build_object(
    'stock_operation', jsonb_build_object('kind', 'ADJUSTMENT', 'status', 'POSTED',
      'store_id', p.store_id, 'source_kind', 'PURCHASE_VOID',
      'source_id', p_purchase_id, 'created_by', p_user, 'created_at', v_now,
      'posted_at', v_now, 'notes', 'Purchase void ' || v_ref),
    'stocktake_lines', '[]'::jsonb, 'stock_movements', v_moves), p_user);
  UPDATE public.stock_movements m
     SET unit_cost_mm = (v_avgs->m.product_id->>'old')::bigint
   WHERE m.customer_id = p_customer AND m.operation_id = v_op;
  UPDATE public.pos_products pp
     SET avg_cost_mm = (v_avgs->pp.id->>'new')::bigint, received_at = now()
   WHERE pp.customer_id = p_customer AND v_avgs ? pp.id
     AND pp.avg_cost_mm IS DISTINCT FROM (v_avgs->pp.id->>'new')::bigint;

  SELECT COALESCE(SUM(w.amount_minor_units), 0) INTO v_paid
    FROM public.workers_pay_entries w
   WHERE w.customer_id = p_customer
     AND ((w.kind = 'PURCHASE' AND w.source_id = p_purchase_id)
       OR (w.kind = 'PURCHASE_EDIT' AND w.source_id IN (
         SELECT r.id FROM public.purchase_revisions r
          WHERE r.customer_id = p_customer AND r.purchase_id = p_purchase_id)));
  IF v_paid <> 0 THEN
    INSERT INTO public.workers_pay_entries (customer_id, id, kind, source_id,
      amount_minor_units, note, created_by, created_at)
    VALUES (p_customer, 'wp:pvoid:' || p_purchase_id, 'PURCHASE_EDIT',
      p_purchase_id, -v_paid, 'Purchase void ' || v_ref, p_user, v_now)
    ON CONFLICT (customer_id, id) DO NOTHING;
  END IF;

  UPDATE public.direct_purchases
     SET status = 'VOIDED', void_status = 'APPROVED', void_reason = v_reason,
         void_requested_by = CASE WHEN p.void_status = 'PENDING'
           THEN p.void_requested_by ELSE p_user END,
         void_requested_at = CASE WHEN p.void_status = 'PENDING'
           THEN p.void_requested_at ELSE v_now END,
         void_decided_by = p_user, void_decided_at = v_now, received_at = now()
   WHERE customer_id = p_customer AND id = p_purchase_id;
  SELECT COALESCE(SUM((dl.quantity_milliunits * dl.unit_cost_minor_units + 500) / 1000), 0)
    INTO v_total FROM public.direct_purchase_lines dl
   WHERE dl.customer_id = p_customer AND dl.purchase_id = p_purchase_id;
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid()::text, p_customer, p_user, 'PURCHASE_VOIDED',
    'Purchase ' || v_ref || ' of ' || public.pos_format_br(v_total)
      || ' voided. Reason: ' || v_reason, v_now);
  RETURN jsonb_build_object('ok', true, 'replay', false);
END;
$function$;

CREATE OR REPLACE FUNCTION public.pos_purchase_void_decide(
  p_customer uuid, p_user text, p_request_id text, p_approve boolean,
  p_expected_edit_count integer DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE p public.direct_purchases%ROWTYPE;
BEGIN
  IF NOT public.pos_bulk_order_is_owner(p_customer, p_user) THEN
    RAISE EXCEPTION 'Only an active owner can decide a void request.';
  END IF;
  SELECT * INTO p FROM public.direct_purchases
    WHERE customer_id = p_customer AND void_request_id = p_request_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Void request not found.'; END IF;
  IF (p_approve AND p.status = 'VOIDED')
     OR (NOT p_approve AND p.void_status = 'REJECTED') THEN
    RETURN jsonb_build_object('ok', true, 'replay', true);
  END IF;
  IF p.status = 'VOIDED' OR p.void_status IS DISTINCT FROM 'PENDING' THEN
    RAISE EXCEPTION 'This void request cannot be decided again.';
  END IF;
  IF p_approve THEN
    RETURN public.pos_purchase_void_core(
      p_customer, p_user, p.id, p.void_reason, p_expected_edit_count);
  END IF;
  UPDATE public.direct_purchases
     SET void_status = 'REJECTED', void_decided_by = p_user,
         void_decided_at = now(), received_at = now()
   WHERE customer_id = p_customer AND id = p.id;
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid()::text, p_customer, p_user, 'PURCHASE_VOID_REJECTED',
    'Kept purchase DP-' || upper(left(p.id, 8)) || '. Reason given: ' || p.void_reason, now());
  RETURN jsonb_build_object('ok', true, 'replay', false);
END;
$function$;

-- A purchase whose void waits or is done cannot be edited.
ALTER FUNCTION public.pos_purchase_edit_core(uuid, text, jsonb)
  RENAME TO pos_purchase_edit_base;
REVOKE ALL ON FUNCTION public.pos_purchase_edit_base(uuid, text, jsonb)
  FROM PUBLIC, "anon", "authenticated", "service_role";
CREATE OR REPLACE FUNCTION public.pos_purchase_edit_core(
  p_customer uuid, p_user text, p_payload jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE p public.direct_purchases%ROWTYPE;
BEGIN
  SELECT * INTO p FROM public.direct_purchases
    WHERE customer_id = p_customer AND id = p_payload->>'purchase_id' FOR UPDATE;
  IF FOUND AND (p.status = 'VOIDED' OR p.void_status = 'PENDING') THEN
    -- A replayed edit that already landed stays a success.
    IF EXISTS (SELECT 1 FROM public.purchase_revisions
        WHERE customer_id = p_customer AND id = p_payload->>'revision_id') THEN
      RETURN jsonb_build_object('ok', true, 'replay', true,
        'revision_id', p_payload->>'revision_id');
    END IF;
    RAISE EXCEPTION '%', CASE WHEN p.status = 'VOIDED'
      THEN 'This purchase is voided and cannot be edited.'
      ELSE 'A void is waiting for this purchase.' END;
  END IF;
  RETURN public.pos_purchase_edit_base(p_customer, p_user, p_payload);
END;
$function$;

-- The last-cost hint ignores voided purchases.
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
      AND p.status <> 'VOIDED'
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

DO $$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'pos_purchase_void_check(uuid, text)',
    'pos_purchase_void_refuse_short(jsonb)',
    'pos_purchase_void_request(uuid, text, text, text, text, timestamptz)',
    'pos_purchase_void_core(uuid, text, text, text, integer)',
    'pos_purchase_void_decide(uuid, text, text, boolean, integer)',
    'pos_purchase_edit_core(uuid, text, jsonb)'] LOOP
    EXECUTE 'REVOKE ALL ON FUNCTION public.' || f || ' FROM PUBLIC, "anon", "authenticated"';
    EXECUTE 'GRANT EXECUTE ON FUNCTION public.' || f || ' TO "service_role", "postgres"';
  END LOOP;
END $$;

-- === ROUND6: an edited sale counted its cash change twice in the register ===
-- sale_payments already hold the edited amounts. Bodies are round4's without
-- the sale_payment_changes term; 'cash_payment_changes' stays in the answer as 0.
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
      SELECT SUM(CASE WHEN bp.kind = 'PAYMENT' THEN bp.amount_minor_units
                 ELSE -bp.amount_minor_units END)
      FROM public.bulk_order_payments bp
      WHERE bp.customer_id = p_customer AND bp.method = 'CASH'
        AND bp.created_at < p_bound), 0)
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
    -- A5/Round 4: refund rows of voided sales are not repayments; they
    -- are reported separately (negative).
    'credit_repayments_cash', COALESCE((
      SELECT SUM(cr.cash_minor_units) FROM public.credit_repayments cr
      WHERE cr.customer_id = p_customer
        AND cr.id NOT LIKE 'refund:%'
        AND NOT public.pos_is_demo(p_customer, cr.created_by)
        AND cr.created_at >= v_start AND cr.created_at < v_end), 0),
    'void_refunds_cash', COALESCE((
      SELECT -SUM(cr.cash_minor_units) FROM public.credit_repayments cr
      WHERE cr.customer_id = p_customer
        AND cr.id LIKE 'refund:%'
        AND NOT public.pos_is_demo(p_customer, cr.created_by)
        AND cr.created_at >= v_start AND cr.created_at < v_end), 0),
    -- H2/A5: bulk-order CASH payments count in full (items + workers).
    'bulk_order_cash', COALESCE((
      SELECT SUM(CASE WHEN bp.kind = 'PAYMENT' THEN bp.amount_minor_units
                 ELSE -bp.amount_minor_units END)
      FROM public.bulk_order_payments bp
      WHERE bp.customer_id = p_customer AND bp.method = 'CASH'
        AND bp.created_at >= v_start AND bp.created_at < v_end), 0),
    -- H2: non-voided WORKERS_PAY withdrawals are the day's workers' pay.
    'workers_paid', COALESCE((
      SELECT SUM(cm.amount_minor_units) FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer AND cm.type = 'WITHDRAWAL'
        AND cm.purpose = 'WORKERS_PAY'
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at >= v_start AND cm.created_at < v_end), 0),
    'credits_in', COALESCE((
      SELECT SUM(CASE WHEN cm.type = 'DEPOSIT' THEN cm.amount_minor_units ELSE 0 END)
      FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer
        AND cm.void_status IS DISTINCT FROM 'APPROVED'
        AND NOT public.pos_is_demo(p_customer, cm.user_id)
        AND cm.created_at >= v_start AND cm.created_at < v_end), 0),
    -- H2: the workers' pay payout is shown separately, not as an expense.
    'debits_out', COALESCE((
      SELECT SUM(CASE WHEN cm.type IN ('WITHDRAWAL', 'EXPENSE')
                 THEN cm.amount_minor_units ELSE 0 END)
      FROM public.cash_movements cm
      WHERE cm.customer_id = p_customer
        AND (cm.purpose IS NULL OR cm.purpose <> 'WORKERS_PAY')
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
    'cash_payment_changes', 0::bigint,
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
        AND (cm.purpose IS NULL OR cm.purpose <> 'WORKERS_PAY')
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
          AND cr.id NOT LIKE 'refund:%'
          AND NOT public.pos_is_demo(p_customer, cr.created_by)
          AND cr.created_at >= b.day_start AND cr.created_at < b.day_end), 0) AS credit_repayments_cash,
      COALESCE((
        SELECT -SUM(cr.cash_minor_units) FROM public.credit_repayments cr
        WHERE cr.customer_id = p_customer
          AND cr.id LIKE 'refund:%'
          AND NOT public.pos_is_demo(p_customer, cr.created_by)
          AND cr.created_at >= b.day_start AND cr.created_at < b.day_end), 0) AS void_refunds_cash,
      COALESCE((
        SELECT SUM(CASE WHEN bp.kind = 'PAYMENT' THEN bp.amount_minor_units
                   ELSE -bp.amount_minor_units END)
        FROM public.bulk_order_payments bp
        WHERE bp.customer_id = p_customer AND bp.method = 'CASH'
          AND bp.created_at >= b.day_start AND bp.created_at < b.day_end), 0) AS bulk_order_cash,
      COALESCE((
        SELECT SUM(cm.amount_minor_units) FROM public.cash_movements cm
        WHERE cm.customer_id = p_customer AND cm.type = 'WITHDRAWAL'
          AND cm.purpose = 'WORKERS_PAY'
          AND cm.void_status IS DISTINCT FROM 'APPROVED'
          AND NOT public.pos_is_demo(p_customer, cm.user_id)
          AND cm.created_at >= b.day_start AND cm.created_at < b.day_end), 0) AS workers_paid,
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
          AND (cm.purpose IS NULL OR cm.purpose <> 'WORKERS_PAY')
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
      0::bigint AS cash_payment_changes,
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
          AND (cm.purpose IS NULL OR cm.purpose <> 'WORKERS_PAY')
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

-- === ROUND6: E-fix11 CANCELLED GOODS LEAVE THE ITEM QUANTITY TOO ===
-- Body of 20270118 with one change: qty_milli is net of cancelled goods, as
-- revenue and cost already are.
CREATE OR REPLACE FUNCTION public.pos_report_sale_revenue_lines(
  p_customer   uuid,
  p_start      timestamp with time zone,
  p_end        timestamp with time zone,
  p_product_id text DEFAULT NULL
)
RETURNS TABLE (
  sale_id       text,
  sale_item_id  text,
  product_id    text,
  product_name  text,
  occurred_at   timestamp with time zone,
  qty_milli     bigint,
  revenue_minor bigint,
  cost_minor    bigint,
  has_cost      boolean,
  tracked       boolean
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  WITH source_lines AS (
    SELECT s.id                            AS sale_id,
           si.id                           AS sale_item_id,
           si.product_id                   AS product_id,
           si.product_name_snapshot        AS product_name,
           s.created_at                    AS occurred_at,
           s.discount_minor_units          AS header_discount,
           si.line_total_minor_units       AS line_total,
           CASE
             WHEN si.billing_quantity_milliunits IS NULL THEN 0
             WHEN COALESCE(si.unit_factor_milliunits, 1000) IN (0, 1000)
               THEN si.billing_quantity_milliunits
             ELSE (si.billing_quantity_milliunits
                   * si.unit_factor_milliunits + 500) / 1000
           END                             AS qty_milli,
           si.unit_cost_mm                 AS unit_cost_mm
    FROM public.sales s
    JOIN public.sale_items si
      ON si.customer_id = s.customer_id AND si.sale_id = s.id
    WHERE s.customer_id = p_customer
      AND s.status = 'COMPLETED'
      AND s.created_at >= p_start
      AND s.created_at < p_end
      AND NOT EXISTS (
        SELECT 1 FROM public.pos_users d
        WHERE d.customer_id = s.customer_id
          AND d.id = s.cashier_id
          AND d.is_demo
      )
  ),
  cancels AS (
    SELECT pk.sale_item_id,
           SUM(pk.quantity_milliunits)::bigint AS cancel_qty,
           SUM(pk.refund_minor_units)::bigint   AS refund_minor
    FROM public.sale_pickups pk
    JOIN public.sales s
      ON s.customer_id = pk.customer_id AND s.id = pk.sale_id
    WHERE pk.customer_id = p_customer
      AND pk.kind = 'CANCEL'
      AND s.status = 'COMPLETED'
      AND s.created_at >= p_start
      AND s.created_at < p_end
      AND NOT EXISTS (
        SELECT 1 FROM public.pos_users d
        WHERE d.customer_id = s.customer_id
          AND d.id = s.cashier_id
          AND d.is_demo
      )
    GROUP BY pk.sale_item_id
  ),
  sale_totals AS (
    SELECT l.sale_id, SUM(l.line_total) AS sale_total
    FROM source_lines l
    GROUP BY l.sale_id
  ),
  shares AS (
    SELECT l.sale_id,
           l.sale_item_id,
           l.product_id,
           l.product_name,
           l.occurred_at,
           l.qty_milli,
           l.unit_cost_mm,
           l.line_total,
           l.header_discount,
           t.sale_total,
           CASE WHEN t.sale_total > 0
             THEN floor(l.line_total::numeric * l.header_discount
                        / t.sale_total)::bigint
             ELSE 0 END AS base_share,
           CASE WHEN t.sale_total > 0
             THEN (l.line_total::numeric * l.header_discount)
                  - floor(l.line_total::numeric * l.header_discount
                          / t.sale_total) * t.sale_total
             ELSE 0 END AS remainder
    FROM source_lines l
    JOIN sale_totals t ON t.sale_id = l.sale_id
  ),
  ranked AS (
    SELECT s.*,
           row_number() OVER (
             PARTITION BY s.sale_id
             ORDER BY s.remainder DESC, s.sale_item_id ASC
           ) AS line_rank,
           s.header_discount
             - SUM(s.base_share) OVER (PARTITION BY s.sale_id) AS leftover
    FROM shares s
  ),
  allocated AS (
    SELECT r.sale_id,
           r.sale_item_id,
           r.product_id,
           r.product_name,
           r.occurred_at,
           r.qty_milli,
           r.unit_cost_mm,
           r.line_total,
           CASE WHEN r.sale_total > 0
             THEN r.base_share
                  + CASE WHEN r.line_rank <= r.leftover THEN 1 ELSE 0 END
             ELSE CASE WHEN r.line_rank = 1 THEN r.header_discount ELSE 0 END
           END AS discount_share
    FROM ranked r
  )
  SELECT a.sale_id,
         a.sale_item_id,
         a.product_id,
         a.product_name,
         a.occurred_at,
         a.qty_milli - COALESCE(c.cancel_qty, 0) AS qty_milli,
         a.line_total - a.discount_share - COALESCE(c.refund_minor, 0)
           AS revenue_minor,
         CASE WHEN a.unit_cost_mm IS NULL THEN 0
              ELSE public.pos_cost_value_minor(a.qty_milli, a.unit_cost_mm)
                   - public.pos_cost_value_minor(
                       COALESCE(c.cancel_qty, 0), a.unit_cost_mm) END
           AS cost_minor,
         a.unit_cost_mm IS NOT NULL AS has_cost,
         COALESCE(tk.started_at, 'infinity'::timestamp with time zone)
           <= a.occurred_at AS tracked
  FROM allocated a
  LEFT JOIN cancels c ON c.sale_item_id = a.sale_item_id
  CROSS JOIN LATERAL (
    SELECT started_at FROM public.pos_cost_tracking LIMIT 1
  ) tk
  WHERE p_product_id IS NULL OR a.product_id = p_product_id
  -- F2: a checked bulk order's live lines are revenue on the day it was
  -- checked. qty_milli uses the same smallest-unit convention as the sale
  -- branch; workers' price never enters revenue or cost.
  UNION ALL
  SELECT o.id,
         l.id,
         l.product_id,
         l.product_name_snapshot,
         o.checked_at,
         public.pos_billed_to_smallest(
           l.quantity_milliunits - l.cancelled_milliunits,
           l.unit_factor_milliunits) AS qty_milli,
         ((l.quantity_milliunits - l.cancelled_milliunits)
          * l.unit_price_minor_units + 500) / 1000 AS revenue_minor,
         CASE WHEN l.unit_cost_mm IS NULL THEN 0
              ELSE public.pos_cost_value_minor(
                public.pos_billed_to_smallest(
                  l.quantity_milliunits - l.cancelled_milliunits,
                  l.unit_factor_milliunits),
                l.unit_cost_mm) END AS cost_minor,
         l.unit_cost_mm IS NOT NULL AS has_cost,
         COALESCE(tk.started_at, 'infinity'::timestamp with time zone)
           <= o.checked_at AS tracked
  FROM public.bulk_orders o
  JOIN public.bulk_order_lines l
    ON l.customer_id = o.customer_id AND l.order_id = o.id
  CROSS JOIN LATERAL (
    SELECT started_at FROM public.pos_cost_tracking LIMIT 1
  ) tk
  WHERE o.customer_id = p_customer
    AND o.checked_at IS NOT NULL
    AND o.checked_at >= p_start
    AND o.checked_at < p_end
    AND l.deleted_at IS NULL
    AND l.quantity_milliunits > l.cancelled_milliunits
    AND (p_product_id IS NULL OR l.product_id = p_product_id)
    AND NOT EXISTS (
      SELECT 1 FROM public.pos_users d
      WHERE d.customer_id = o.customer_id
        AND d.id = o.created_by
        AND d.is_demo
    );
$$;

REVOKE ALL ON FUNCTION public.pos_report_sale_revenue_lines(
  uuid, timestamp with time zone, timestamp with time zone, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_report_sale_revenue_lines(
  uuid, timestamp with time zone, timestamp with time zone, text)
  TO "service_role", "postgres";
