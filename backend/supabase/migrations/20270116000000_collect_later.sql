-- F1 collect-later: local/schema v46 counterpart. Forward-only; production
-- is untouched. Every new synced table follows master rule 9: id PK, tenant
-- + received_at, RLS, SyncEntities, pos_sync_apply, pull handler/order,
-- backup/restore, pos-api + cloud repository parity.

ALTER TABLE public.sales
  ADD COLUMN IF NOT EXISTS collect_later boolean NOT NULL DEFAULT false;

ALTER TABLE public.picklist_items
  ADD COLUMN IF NOT EXISTS sale_item_id text;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'picklist_items_sale_item_fkey'
      AND conrelid = 'public.picklist_items'::regclass
  ) THEN
    ALTER TABLE public.picklist_items
      ADD CONSTRAINT picklist_items_sale_item_fkey
      FOREIGN KEY (customer_id, sale_item_id)
      REFERENCES public.sale_items(customer_id, id);
  END IF;
END $$;

CREATE TABLE IF NOT EXISTS public.sale_pickups (
  customer_id uuid NOT NULL REFERENCES public.customers(id),
  id text NOT NULL,
  sale_id text NOT NULL,
  sale_item_id text NOT NULL,
  kind text NOT NULL CHECK (kind IN ('PICKUP', 'CANCEL')),
  quantity_milliunits bigint NOT NULL CHECK (quantity_milliunits > 0),
  refund_minor_units bigint NOT NULL DEFAULT 0 CHECK (refund_minor_units >= 0),
  refund_method text CHECK (refund_method IN ('CASH', 'BANK', 'LOAN')),
  shift_id text,
  created_by text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  note text,
  received_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (customer_id, id),
  CONSTRAINT sale_pickups_sale_fkey FOREIGN KEY (customer_id, sale_id)
    REFERENCES public.sales(customer_id, id) ON DELETE CASCADE,
  CONSTRAINT sale_pickups_line_fkey FOREIGN KEY (customer_id, sale_item_id)
    REFERENCES public.sale_items(customer_id, id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS sale_pickups_customer_sale
  ON public.sale_pickups USING btree (customer_id, sale_id, created_at);
CREATE INDEX IF NOT EXISTS sale_pickups_customer_line
  ON public.sale_pickups USING btree (customer_id, sale_item_id, kind);
CREATE INDEX IF NOT EXISTS sale_pickups_customer_received
  ON public.sale_pickups USING btree (customer_id, received_at, id);

ALTER TABLE public.sale_pickups ENABLE ROW LEVEL SECURITY;
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname = 'public' AND tablename = 'sale_pickups'
      AND policyname = 'service_role_full_access_sale_pickups'
  ) THEN
    CREATE POLICY service_role_full_access_sale_pickups
      ON public.sale_pickups FOR ALL TO service_role USING (true)
      WITH CHECK (true);
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.pos_sale_pickups_append_only()
RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  RAISE EXCEPTION 'sale_pickups is append-only';
END;
$$;

DROP TRIGGER IF EXISTS sale_pickups_no_update ON public.sale_pickups;
CREATE TRIGGER sale_pickups_no_update
  BEFORE UPDATE ON public.sale_pickups
  FOR EACH ROW EXECUTE FUNCTION public.pos_sale_pickups_append_only();
DROP TRIGGER IF EXISTS sale_pickups_no_delete ON public.sale_pickups;
CREATE TRIGGER sale_pickups_no_delete
  BEFORE DELETE ON public.sale_pickups
  FOR EACH ROW EXECUTE FUNCTION public.pos_sale_pickups_append_only();

REVOKE ALL ON TABLE public.sale_pickups FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT ON TABLE public.sale_pickups TO service_role;
GRANT ALL ON TABLE public.sale_pickups TO postgres;
REVOKE ALL ON FUNCTION public.pos_sale_pickups_append_only()
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_sale_pickups_append_only() TO postgres;

-- Collect-later overload of the current 13-argument wrapper. The old
-- signature stays for existing callers; this one adds the two F1 arguments
-- and runs in the same transaction as the base sale.
CREATE OR REPLACE FUNCTION public.pos_create_sale(
  p_customer           uuid,
  p_cashier            text,
  p_device             text,
  p_shift_id           text,
  p_receipt            text,
  p_items              jsonb,
  p_payment            text,
  p_discount           bigint,
  p_amount_paid        bigint,
  p_customer_name      text,
  p_sale_id            text,
  p_payments           jsonb,
  p_credit_customer_id text,
  p_collect_later      boolean,
  p_initial_pickups    jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_result jsonb;
  v_sale_id text;
  pickup jsonb;
  v_item_id text;
  v_qty bigint;
  v_line_qty bigint;
BEGIN
  v_result := public.pos_create_sale(
    p_customer, p_cashier, p_device, p_shift_id, p_receipt, p_items,
    p_payment, p_discount, p_amount_paid, p_customer_name, p_sale_id,
    p_payments, p_credit_customer_id);
  v_sale_id := v_result->>'id';
  IF NOT p_collect_later OR COALESCE((v_result->>'duplicate')::boolean, false) THEN
    RETURN v_result;
  END IF;

  UPDATE public.sales
  SET collect_later = true
  WHERE customer_id = p_customer AND id = v_sale_id;

  IF p_initial_pickups IS NULL OR jsonb_typeof(p_initial_pickups) <> 'array' THEN
    RETURN v_result;
  END IF;
  FOR pickup IN SELECT * FROM jsonb_array_elements(p_initial_pickups) LOOP
    v_item_id := pickup->>'sale_item_id';
    v_qty := COALESCE((pickup->>'quantity_milliunits')::bigint, 0);
    IF v_qty <= 0 OR v_item_id IS NULL OR v_item_id = '' THEN
      RAISE EXCEPTION 'Initial pickup needs a line and positive quantity.';
    END IF;
    -- Both sides are smallest-unit milliunits: the pickup quantity the
    -- caller sent and the line's full billed quantity converted the same
    -- way CollectLaterMath.lineOutMilliunits does.
    SELECT public.pos_billed_to_smallest(
        si.billing_quantity_milliunits, si.unit_factor_milliunits)
      INTO v_line_qty
    FROM public.sale_items si
    WHERE si.customer_id = p_customer AND si.id = v_item_id
      AND si.sale_id = v_sale_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Initial pickup references another sale line.';
    END IF;
    IF v_qty > v_line_qty THEN
      RAISE EXCEPTION 'Take now exceeds the sale line quantity.';
    END IF;
    INSERT INTO public.sale_pickups
      (customer_id, id, sale_id, sale_item_id, kind, quantity_milliunits,
       refund_minor_units, created_by, created_at, note, received_at)
    VALUES (
      p_customer,
      -- The till's own row id travels in the payload so the cloud row and
      -- the pulled copy are the same row: a device that already wrote this
      -- pickup never sees a second one arrive.
      COALESCE(NULLIF(pickup->>'id', ''), gen_random_uuid()::text),
      v_sale_id, v_item_id, 'PICKUP',
      v_qty, 0, p_cashier,
      COALESCE(NULLIF(pickup->>'created_at', '')::timestamptz, now()),
      NULLIF(pickup->>'note', ''), now());
  END LOOP;
  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.pos_create_sale(uuid, text, text, text, text, jsonb, text, bigint, bigint, text, text, jsonb, text, boolean, jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_create_sale(uuid, text, text, text, text, jsonb, text, bigint, bigint, text, text, jsonb, text, boolean, jsonb)
  TO service_role, postgres;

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
        WHEN 'sale_pickup'       THEN 9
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
          weight_text, description_text, image_id, pack_units_json,
          is_active, created_at, updated_at)
        VALUES (
          rec.entity_id, p_customer, btrim(pr->>'name'), pr->>'code', pr->>'category',
          pr->>'unit', COALESCE((pr->>'selling_price_minor_units')::bigint, 0),
          CASE WHEN v_actor_can_costs
               THEN COALESCE((pr->>'bought_price_minor_units')::bigint, 0)
               ELSE 0 END,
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

-- ===========================================================================
-- F1 Task 4.2 (round 2): server-side collect-later functions.
--
-- The web actions used to compute quantities, refund shares and stock returns
-- in JavaScript with Number/Math.round across several non-transactional
-- PostgREST calls. Everything money- or stock-shaped now lives here in SQL:
-- integer/NUMERIC math mirroring pos_core CollectLaterMath and
-- DiscountAllocation, one transaction per call, and the same owner/feature
-- gates the till enforces. pos-api handlers are thin RPC callers.
-- ===========================================================================

-- Smallest-unit milliunits behind a billed quantity — the SQL mirror of
-- pos_core CostMath.smallestQtyMilli / CollectLaterMath.
CREATE OR REPLACE FUNCTION public.pos_billed_to_smallest(
  p_billing bigint,
  p_factor  bigint
)
RETURNS bigint
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN p_billing IS NULL OR p_billing <= 0 THEN 0
    WHEN COALESCE(p_factor, 1000) IN (0, 1000) THEN p_billing
    ELSE (p_billing * COALESCE(p_factor, 1000) + 500) / 1000
  END;
$$;

REVOKE ALL ON FUNCTION public.pos_billed_to_smallest(bigint, bigint)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_billed_to_smallest(bigint, bigint)
  TO "service_role", "postgres";

-- Record what a customer took from a waiting collect-later sale. Cashiers
-- with the 'pickups' tick may do this; the owner-only cancel/swap paths are
-- separate functions below.
CREATE OR REPLACE FUNCTION public.pos_record_pickup(
  p_customer uuid,
  p_user     text,
  p_sale_id  text,
  p_lines    jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_sale     record;
  v_item     record;
  v_line     jsonb;
  v_item_id  text;
  v_qty      bigint;
  v_ordered  bigint;
  v_used     bigint;
  v_waiting  bigint;
  v_count    int := 0;
  v_seen     text[] := '{}';
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_user, 'pickups');
  IF p_sale_id IS NULL OR btrim(p_sale_id) = ''
     OR p_lines IS NULL OR jsonb_typeof(p_lines) <> 'array'
     OR jsonb_array_length(p_lines) = 0 THEN
    RAISE EXCEPTION 'Incomplete pickup.';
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

  FOR v_line IN SELECT * FROM jsonb_array_elements(p_lines) LOOP
    v_item_id := NULLIF(btrim(v_line->>'sale_item_id'), '');
    -- The API speaks the line's smallest unit — the same unit
    -- sale_pickups stores and pos_list_waiting_pickups reports.
    v_qty := COALESCE((v_line->>'quantity_milliunits')::bigint, 0);
    IF v_item_id IS NULL OR v_qty <= 0 THEN
      RAISE EXCEPTION 'Pickup line needs a sale line and positive quantity.';
    END IF;
    IF v_item_id = ANY(v_seen) THEN
      RAISE EXCEPTION 'Duplicate pickup line: %.', v_item_id;
    END IF;
    v_seen := array_append(v_seen, v_item_id);

    SELECT * INTO v_item FROM public.sale_items si
    WHERE si.customer_id = p_customer AND si.sale_id = p_sale_id
      AND si.id = v_item_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Sale line not found.';
    END IF;
    IF v_qty <= 0 THEN
      RAISE EXCEPTION 'Pickup quantity must be positive.';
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
      RAISE EXCEPTION 'Pickup exceeds the waiting quantity.';
    END IF;

    INSERT INTO public.sale_pickups
      (customer_id, id, sale_id, sale_item_id, kind, quantity_milliunits,
       refund_minor_units, created_by, created_at, received_at)
    VALUES (p_customer, gen_random_uuid()::text, p_sale_id, v_item_id,
            'PICKUP', v_qty, 0, p_user, now(), now());
    v_count := v_count + 1;
  END LOOP;

  INSERT INTO public.pos_audit_logs
    (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid(), p_customer, p_user, 'PICKUP_RECORDED',
    'Recorded ' || v_count || ' pickup line(s) for sale ' || p_sale_id || '.',
    now());
  RETURN jsonb_build_object('ok', true, 'rows', v_count);
END;
$$;

REVOKE ALL ON FUNCTION public.pos_record_pickup(uuid, text, text, jsonb)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_record_pickup(uuid, text, text, jsonb)
  TO "service_role", "postgres";

-- The waiting-pickups board: every COMPLETED collect-later sale that still
-- has quantity a customer has not collected or cancelled, with per-line
-- Ordered/Collected/Cancelled/Waiting in smallest units.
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
           s.credit_customer_id, s.discount_minor_units
    FROM public.sales s
    WHERE s.customer_id = p_customer
      AND s.collect_later AND s.status = 'COMPLETED'
      AND (v_search = ''
           OR lower(COALESCE(s.customer_name, ''))
                LIKE '%' || v_search || '%'
           OR lower(s.receipt_number) LIKE '%' || v_search || '%')
  ),
  -- Every line of every waiting sale, in sale_item_id order per sale — the
  -- input DiscountAllocation.share and pos_pickup_cancel_core both use.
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
  waiting AS (
    SELECT l.sale_id, l.sale_item_id, l.product_name_snapshot,
           l.ordered, l.unit_factor_milliunits, l.revenue,
           COALESCE(u.collected, 0) AS collected,
           COALESCE(u.cancelled, 0) AS cancelled,
           GREATEST(l.ordered - COALESCE(u.collected, 0)
                    - COALESCE(u.cancelled, 0), 0) AS waiting
    FROM line_qty l
    LEFT JOIN used u ON u.sale_item_id = l.sale_item_id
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
    'lines', ol.lines
  ) ORDER BY ws.created_at DESC)
    INTO v_out
  FROM waiting_sales ws
  JOIN order_lines ol ON ol.sale_id = ws.id;

  RETURN jsonb_build_object('ok', true, 'orders', COALESCE(v_out, '[]'::jsonb));
END;
$$;

REVOKE ALL ON FUNCTION public.pos_list_waiting_pickups(uuid, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_list_waiting_pickups(uuid, text, text)
  TO "service_role", "postgres";

-- ---------------------------------------------------------------------------
-- pos_pickup_cancel_core — the shared CANCEL engine behind both the owner
-- cancel and the swap. Callers do their own owner/feature gates; this function
-- owns the math: per-line waiting validation, the header-discount shares
-- (DiscountAllocation), the cancelled-quantity revenue shares (largest
-- remainder, D-REFUND), the refund-method legs (D-LOAN limits, open shift for
-- CASH, the sale's shift for BANK), the append-only CANCEL rows, the
-- PICKUP_CANCEL stock return (D-STOCK) and the audit row — all in the
-- caller's transaction. Internal: EXECUTE is postgres-only.
-- ---------------------------------------------------------------------------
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

    v_selected := v_selected || jsonb_build_object(
      'sale_item_id', v_item_id,
      'qty', v_qty,
      'ordered', v_ordered,
      'revenue', v_item.line_total_minor_units
                 - COALESCE((v_discount_shares->>v_item_id)::bigint, 0),
      'product_id', v_item.product_id,
      'unit_cost_mm', v_item.unit_cost_mm);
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

-- Owner-only: cancel the still-waiting part of a collect-later sale.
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
  IF NOT EXISTS (
    SELECT 1 FROM public.pos_users pu
    WHERE pu.customer_id = p_customer AND pu.id = p_user
      AND pu.role = 'OWNER' AND pu.active AND pu.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Only an active owner can do this.';
  END IF;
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

-- Owner-only: cancel the waiting remainder as CASH and ring up the
-- replacement collect-later sale in the same transaction (D-SWAP). The
-- replacement's take-now PICKUP rows arrive precomputed in
-- p_initial_pickups, exactly like insert_sale's contract.
CREATE OR REPLACE FUNCTION public.pos_swap_collect_later(
  p_customer        uuid,
  p_user            text,
  p_sale_id         text,
  p_cancel_lines    jsonb,
  p_new_sale        jsonb,
  p_initial_pickups jsonb DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_sale       record;
  v_new        record;
  v_shift      text;
  v_receipt    text;
  v_new_id     text;
  v_refund     bigint;
  v_result     jsonb;
  v_replay     bigint;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.pos_users pu
    WHERE pu.customer_id = p_customer AND pu.id = p_user
      AND pu.role = 'OWNER' AND pu.active AND pu.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Only an active owner can do this.';
  END IF;
  PERFORM public.pos_require_feature(p_customer, p_user, 'pickups');
  IF p_new_sale IS NULL OR jsonb_typeof(p_new_sale) <> 'object'
     OR p_new_sale->'sale' IS NULL
     OR jsonb_typeof(p_new_sale->'sale') <> 'object' THEN
    RAISE EXCEPTION 'Incomplete swap.';
  END IF;
  v_receipt := NULLIF(btrim(p_new_sale->'sale'->>'receipt_number'), '');
  IF v_receipt IS NULL THEN
    RAISE EXCEPTION 'Replacement receipt required.';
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

  -- Idempotent replay: the replacement already booked, so answer from the
  -- durable rows instead of cancelling twice (the CANCEL ledger is
  -- append-only — a second pass would refund the same stock twice).
  v_new_id := NULLIF(btrim(p_new_sale->'sale'->>'id'), '');
  IF v_new_id IS NOT NULL THEN
    SELECT * INTO v_new FROM public.sales ns
    WHERE ns.customer_id = p_customer AND ns.id = v_new_id;
    IF FOUND AND v_new.collect_later
       AND COALESCE(v_new.customer_name, '')
           IS NOT DISTINCT FROM COALESCE(v_sale.customer_name, '') THEN
      SELECT COALESCE(SUM(pk.refund_minor_units), 0) INTO v_replay
      FROM public.sale_pickups pk
      WHERE pk.customer_id = p_customer AND pk.sale_id = p_sale_id
        AND pk.kind = 'CANCEL' AND pk.note = 'SWAP:' || v_receipt;
      RETURN jsonb_build_object(
        'ok', true, 'duplicate', true,
        'refund_minor', v_replay,
        'new_sale_id', v_new.id,
        'new_receipt_number', v_new.receipt_number);
    END IF;
  END IF;

  -- The swap keeps the same customer: the debtor link and the displayed
  -- name must both match the waiting sale.
  IF COALESCE(p_new_sale->'sale'->>'customer_id', '')
       IS DISTINCT FROM COALESCE(v_sale.credit_customer_id, '')
     OR COALESCE(p_new_sale->'sale'->>'customer_name', '')
       IS DISTINCT FROM COALESCE(v_sale.customer_name, '') THEN
    RAISE EXCEPTION 'A swap must keep the same customer.';
  END IF;
  IF COALESCE((p_new_sale->'sale'->>'collect_later')::boolean, false)
     IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'A swap replacement must be collect-later.';
  END IF;

  -- The refund is CASH out of the shared drawer and the replacement lands on
  -- the same open shift, exactly like the till's own open shift.
  SELECT s.id INTO v_shift FROM public.shifts s
  WHERE s.customer_id = p_customer AND s.status = 'OPEN'
  LIMIT 1 FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION
      'Open a shift first: the refund comes from the cash drawer.';
  END IF;
  IF COALESCE(p_new_sale->'sale'->>'shift_id', '') <> v_shift THEN
    RAISE EXCEPTION 'A swap replacement uses the open shift.';
  END IF;

  v_refund := public.pos_pickup_cancel_core(
    p_customer, p_user, p_sale_id, p_cancel_lines, 'CASH',
    'SWAP:' || v_receipt);

  v_result := public.pos_create_sale(
    p_customer,
    p_user,
    COALESCE(NULLIF(p_new_sale->'sale'->>'device_id', ''), 'swap'),
    v_shift,
    v_receipt,
    p_new_sale->'items',
    upper(COALESCE(p_new_sale->'sale'->>'payment_method', 'CASH')),
    COALESCE((p_new_sale->'sale'->>'discount_minor_units')::bigint, 0),
    COALESCE((p_new_sale->'sale'->>'amount_paid_minor_units')::bigint, 0),
    NULLIF(p_new_sale->'sale'->>'customer_name', ''),
    v_new_id,
    p_new_sale->'payments',
    NULLIF(p_new_sale->'sale'->>'customer_id', ''),
    true,
    p_initial_pickups);

  INSERT INTO public.pos_audit_logs
    (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid(), p_customer, p_user, 'PICKUP_SWAP',
    'Swapped ' || v_sale.receipt_number || ' -> '
    || COALESCE(v_result->>'receipt_number', v_receipt)
    || ', refund ' || v_refund || ' (minor units).', now());

  RETURN jsonb_build_object(
    'ok', true,
    'refund_minor', v_refund,
    'new_sale_id', v_result->>'id',
    'new_receipt_number',
      COALESCE(v_result->>'receipt_number', v_receipt));
END;
$$;

REVOKE ALL ON FUNCTION public.pos_swap_collect_later(uuid, text, text, jsonb, jsonb, jsonb)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_swap_collect_later(uuid, text, text, jsonb, jsonb, jsonb)
  TO "service_role", "postgres";

-- ===========================================================================
-- F1 Task 4.2 (round 2): downstream adjustments the new ledger feeds.
-- ===========================================================================

-- pos_apply_stock_operation — identical to the 20270113000000 definition
-- except a PICKUP_CANCEL ADJUSTMENT_IN carrying unit_cost_mm is treated like
-- the other cost-bearing inbounds: it recomputes the product average and
-- stamps the movement at that cost, so a collect-later cancel values the
-- returned stock exactly like the till's own StockPosting does (D-STOCK).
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
            OR (v_mkind = 'ADJUSTMENT_IN' AND v_source_kind = 'PICKUP_CANCEL'))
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
-- except VOID_RESTORATION nets out the quantity collect-later CANCEL rows
-- already returned through PICKUP_CANCEL adjustments (D-VOID): stock
-- restored = deduction qty − Σ CANCEL qty. A fully cancelled line restores
-- nothing and reports NOT_APPLICABLE instead of failing the whole void.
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
  v_cancelled bigint;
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

  -- F1 (D-VOID): collect-later CANCEL rows already returned part of this
  -- line's stock through their PICKUP_CANCEL adjustments, so the void only
  -- restores what is still out — the deduction quantity minus the cancelled
  -- quantity, never below zero. A fully cancelled line restores nothing.
  IF p_kind = 'VOID_RESTORATION' AND v_quantity IS NOT NULL THEN
    SELECT COALESCE(SUM(pk.quantity_milliunits), 0) INTO v_cancelled
      FROM public.sale_pickups pk
      WHERE pk.customer_id = p_customer
        AND pk.sale_item_id = p_sale_item_id
        AND pk.kind = 'CANCEL';
    v_quantity := v_quantity - v_cancelled;
    IF v_quantity <= 0 THEN
      RETURN jsonb_build_object('status', 'NOT_APPLICABLE', 'duplicate', false);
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
-- D-LOAN: a LOAN cancel credits the customer's debt — it pays nothing back
-- and writes no credit_repayments row. Outstanding becomes
--   Σ LOAN tenders of non-voided sales
--   − Σ refund_minor_units of LOAN CANCEL rows of non-voided sales
--   − Σ repayments,
-- the same formula SqfliteCreditRepository.customerOutstandingMinorUnits
-- computes on the till.
-- ===========================================================================
CREATE OR REPLACE FUNCTION public.pos_credit_customer_balances(
  p_customer uuid
)
RETURNS TABLE (
  pos_customer_id          text,
  debt_minor_units         bigint,
  repaid_minor_units       bigint,
  outstanding_minor_units  bigint
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  WITH debt AS (
    SELECT s.credit_customer_id AS pos_customer_id,
           SUM(COALESCE(
             (SELECT SUM(sp.amount_minor_units)
              FROM public.sale_payments sp
              WHERE sp.customer_id = s.customer_id
                AND sp.sale_id = s.id
                AND sp.method = 'LOAN'),
             CASE WHEN s.payment_method = 'LOAN'
                  THEN s.total_minor_units ELSE 0 END)
           ) AS debt
    FROM public.sales s
    WHERE s.customer_id = p_customer
      AND s.credit_customer_id IS NOT NULL
      AND s.status = 'COMPLETED'
    GROUP BY s.credit_customer_id
  ),
  credited AS (
    SELECT s.credit_customer_id AS pos_customer_id,
           SUM(pk.refund_minor_units)::bigint AS credited
    FROM public.sale_pickups pk
    JOIN public.sales s
      ON s.customer_id = pk.customer_id AND s.id = pk.sale_id
    WHERE pk.customer_id = p_customer
      AND pk.kind = 'CANCEL' AND pk.refund_method = 'LOAN'
      AND s.status = 'COMPLETED'
    GROUP BY s.credit_customer_id
  ),
  repaid AS (
    SELECT r.pos_customer_id,
           SUM(CASE WHEN public.pos_is_demo(p_customer, r.created_by) THEN 0
                    ELSE r.cash_minor_units + r.bank_minor_units END) AS repaid
    FROM public.credit_repayments r
    WHERE r.customer_id = p_customer
    GROUP BY r.pos_customer_id
  ),
  keys AS (
    SELECT pos_customer_id FROM debt
    UNION SELECT pos_customer_id FROM credited
    UNION SELECT pos_customer_id FROM repaid
  )
  SELECT k.pos_customer_id AS pos_customer_id,
         COALESCE(d.debt, 0) - COALESCE(c.credited, 0) AS debt_minor_units,
         COALESCE(r.repaid, 0) AS repaid_minor_units,
         COALESCE(d.debt, 0) - COALESCE(c.credited, 0)
           - COALESCE(r.repaid, 0) AS outstanding_minor_units
  FROM keys k
  LEFT JOIN debt d ON d.pos_customer_id = k.pos_customer_id
  LEFT JOIN credited c ON c.pos_customer_id = k.pos_customer_id
  LEFT JOIN repaid r ON r.pos_customer_id = k.pos_customer_id;
$$;

REVOKE ALL ON FUNCTION public.pos_credit_customer_balances(uuid)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_credit_customer_balances(uuid)
  TO "service_role", "postgres";

-- ===========================================================================
-- D-VOID: voiding a collect-later sale. The surviving debt of the customer is
-- every OTHER completed sale's loan minus that customer's LOAN cancel
-- credits — the voided sale's own loan and cancels drop out together, so the
-- refund is repaid − surviving, exactly like the till's
-- _voidRefundMinorUnits. pos_refund_for_void needs no change: it already
-- writes the negative 'refund:<sale>' credit_repayments row this amount.
-- ===========================================================================
CREATE OR REPLACE FUNCTION public.pos_void_refund_amount(
  p_customer uuid,
  p_sale_id  text
)
RETURNS bigint
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_credit_customer text;
  v_repaid bigint;
  v_loans bigint;
  v_credits bigint;
  v_remaining bigint;
BEGIN
  SELECT s.credit_customer_id INTO v_credit_customer
  FROM public.sales s
  WHERE s.customer_id = p_customer AND s.id = p_sale_id
    AND s.status = 'COMPLETED';
  IF v_credit_customer IS NULL THEN
    RETURN 0;
  END IF;
  -- Debt that survives the void: every other completed sale's loan tender…
  SELECT COALESCE(SUM(COALESCE(
           (SELECT SUM(sp.amount_minor_units)
            FROM public.sale_payments sp
            WHERE sp.customer_id = s.customer_id
              AND sp.sale_id = s.id
              AND sp.method = 'LOAN'),
           CASE WHEN s.payment_method = 'LOAN'
                THEN s.total_minor_units ELSE 0 END)), 0)
    INTO v_loans
  FROM public.sales s
  WHERE s.customer_id = p_customer
    AND s.credit_customer_id = v_credit_customer
    AND s.status = 'COMPLETED'
    AND s.id <> p_sale_id;
  -- …minus the LOAN cancel credits those sales already gave back (D-LOAN).
  SELECT COALESCE(SUM(pk.refund_minor_units), 0)::bigint
    INTO v_credits
  FROM public.sale_pickups pk
  JOIN public.sales s
    ON s.customer_id = pk.customer_id AND s.id = pk.sale_id
  WHERE pk.customer_id = p_customer
    AND s.credit_customer_id = v_credit_customer
    AND s.status = 'COMPLETED'
    AND s.id <> p_sale_id
    AND pk.kind = 'CANCEL' AND pk.refund_method = 'LOAN';
  v_remaining := v_loans - v_credits;
  SELECT COALESCE(SUM(r.cash_minor_units + r.bank_minor_units), 0)
    INTO v_repaid
  FROM public.credit_repayments r
  WHERE r.customer_id = p_customer
    AND r.pos_customer_id = v_credit_customer;
  RETURN GREATEST(v_repaid - v_remaining, 0);
END;
$$;

REVOKE ALL ON FUNCTION public.pos_void_refund_amount(uuid, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_void_refund_amount(uuid, text)
  TO "service_role", "postgres";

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
      + v_credit_cash - v_pickup_cash,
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
      + v_credit_bank - v_pickup_bank,
    'voids', (SELECT COALESCE(sum(total_minor_units), 0) FROM public.sales
        WHERE customer_id = p_customer AND status = 'VOIDED'
          AND NOT public.pos_is_demo(p_customer, cashier_id)
          AND (voided_shift_id = p_shift_id
               OR (shift_id = p_shift_id AND voided_shift_id IS NULL))),
    'deposits', (SELECT COALESCE(sum(amount_minor_units), 0) FROM public.cash_movements
        WHERE customer_id = p_customer AND shift_id = p_shift_id AND type = 'DEPOSIT'
          AND NOT public.pos_is_demo(p_customer, user_id)),
    'withdrawals', (SELECT COALESCE(sum(amount_minor_units), 0) FROM public.cash_movements
        WHERE customer_id = p_customer AND shift_id = p_shift_id
          AND type IN ('WITHDRAWAL', 'EXPENSE')
          AND NOT public.pos_is_demo(p_customer, user_id)),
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
  pickup bigint := 0;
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
      AND NOT public.pos_is_demo(p_customer, user_id);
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
  RETURN opening + cash + credit + dep - wdr - refund - pickup;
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

  SELECT jsonb_build_object(
    'cash_sales', COALESCE(sum(CASE WHEN status = 'COMPLETED' THEN
      COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'CASH'),
        CASE WHEN payment_method = 'CASH'
             THEN total_minor_units ELSE 0 END)
      ELSE 0 END), 0) + v_credit_cash - v_pickup_cash,
    'bank_sales', COALESCE(sum(CASE WHEN status = 'COMPLETED' THEN
      COALESCE(
        (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
         WHERE sp.customer_id = sales.customer_id AND sp.sale_id = sales.id
           AND sp.method = 'BANK'),
        CASE WHEN payment_method = 'BANK'
             THEN total_minor_units ELSE 0 END)
      ELSE 0 END), 0) + v_credit_bank - v_pickup_bank,
    'deposits', (SELECT COALESCE(sum(amount_minor_units), 0) FROM public.cash_movements
        WHERE customer_id = p_customer AND shift_id = p_shift_id AND type = 'DEPOSIT'
          AND NOT public.pos_is_demo(p_customer, user_id)
          AND (p_start IS NULL OR created_at >= p_start)
          AND (p_end IS NULL OR created_at < p_end)),
    'withdrawals', (SELECT COALESCE(sum(amount_minor_units), 0) FROM public.cash_movements
        WHERE customer_id = p_customer AND shift_id = p_shift_id
          AND type IN ('WITHDRAWAL', 'EXPENSE')
          AND NOT public.pos_is_demo(p_customer, user_id)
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
    AND NOT public.pos_is_demo(p_customer, user_id);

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

  expected := shift_row.opening_cash_minor_units + cash_total + credit
              + dep - wdr - refund - pickup;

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

-- ===========================================================================
-- D-REPORT: a collect-later CANCEL reduces its sale line's revenue by the
-- refund actually credited and its cost by the cancelled quantity at the
-- line's frozen cost — on the SALE's day, because the reduction rides inside
-- the sale's own line rather than appearing on the cancel date. A voided
-- sale drops out of source_lines above and its CANCEL rows drop out with it
-- (the join requires status = 'COMPLETED'), so nothing is subtracted twice.
-- Identical fixture numbers to SqfliteReportingRepository's revenue lines.
-- ===========================================================================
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
         a.qty_milli,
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
  WHERE p_product_id IS NULL OR a.product_id = p_product_id;
$$;

REVOKE ALL ON FUNCTION public.pos_report_sale_revenue_lines(
  uuid, timestamp with time zone, timestamp with time zone, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_report_sale_revenue_lines(
  uuid, timestamp with time zone, timestamp with time zone, text)
  TO "service_role", "postgres";
