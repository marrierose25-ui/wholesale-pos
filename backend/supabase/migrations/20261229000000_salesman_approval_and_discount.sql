-- A cashier's Salesman payment waits for the owner, Salesman cash goes into the
-- drawer, a faktur customer keeps its discount switch, and one sale takes more
-- than one bank. Older apps keep working against this.

ALTER TABLE public.salesman_payments
  ADD COLUMN status text CHECK (status IN ('PENDING', 'APPROVED', 'REJECTED')),
  ADD COLUMN decided_by text,
  ADD COLUMN decided_at timestamptz,
  ADD COLUMN shift_id text;
COMMENT ON COLUMN public.salesman_payments.status IS
  'NULL and APPROVED count; PENDING waits for the owner.';
COMMENT ON COLUMN public.salesman_payments.shift_id IS
  'The drawer that took the cash. NULL on payments from before cash went in.';
ALTER TABLE public.bulk_customers
  ADD COLUMN discount_on boolean NOT NULL DEFAULT false;

CREATE OR REPLACE VIEW public.pos_drawer_moves WITH (security_invoker='true') AS
 SELECT s.customer_id, s.shift_id, s.created_at, 'SALE'::text AS kind,
        (COALESCE((SELECT sum(sp.amount_minor_units) FROM public.sale_payments sp
             WHERE sp.customer_id = s.customer_id AND sp.sale_id = s.id AND sp.method = 'CASH'),
           CASE WHEN s.payment_method = 'CASH' THEN s.total_minor_units ELSE 0 END)
         - COALESCE((SELECT sum(c.delta_minor_units) FROM public.sale_payment_changes c
             JOIN public.sale_revisions r
               ON r.customer_id = c.customer_id AND r.id = c.revision_id AND r.kind = 'RETURN'
             WHERE c.customer_id = s.customer_id AND c.sale_id = s.id AND c.method = 'CASH'), 0))::bigint AS cash,
        (COALESCE((SELECT sum(sp.amount_minor_units) FROM public.sale_payments sp
             WHERE sp.customer_id = s.customer_id AND sp.sale_id = s.id AND sp.method = 'BANK'),
           CASE WHEN s.payment_method = 'BANK' THEN s.total_minor_units ELSE 0 END)
         - COALESCE((SELECT sum(c.delta_minor_units) FROM public.sale_payment_changes c
             JOIN public.sale_revisions r
               ON r.customer_id = c.customer_id AND r.id = c.revision_id AND r.kind = 'RETURN'
             WHERE c.customer_id = s.customer_id AND c.sale_id = s.id AND c.method = 'BANK'), 0))::bigint AS bank
   FROM public.sales s
  WHERE s.status IN ('COMPLETED', 'VOIDED')
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = s.customer_id AND u.id = s.cashier_id AND u.is_demo)
UNION ALL
 SELECT s.customer_id, COALESCE(s.voided_shift_id, s.shift_id), s.voided_at, 'VOID',
        -s.refund_cash_minor_units, -s.refund_bank_minor_units
   FROM public.sales s
  WHERE s.status = 'VOIDED'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = s.customer_id AND u.id = s.cashier_id AND u.is_demo)
UNION ALL
 SELECT r.customer_id, COALESCE(r.refund_shift_id, s.shift_id), r.edited_at, 'RETURN',
        -r.refund_cash_minor_units, -r.refund_bank_minor_units
   FROM public.sale_revisions r
   JOIN public.sales s ON s.customer_id = r.customer_id AND s.id = r.sale_id
  WHERE r.kind = 'RETURN'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = s.customer_id AND u.id = s.cashier_id AND u.is_demo)
UNION ALL
 SELECT pk.customer_id, COALESCE(pk.shift_id, s.shift_id), pk.created_at, 'CANCEL',
        CASE WHEN pk.refund_method = 'CASH' THEN -pk.refund_minor_units ELSE 0 END,
        CASE WHEN pk.refund_method = 'BANK' THEN -pk.refund_minor_units ELSE 0 END
   FROM public.sale_pickups pk
   JOIN public.sales s ON s.customer_id = pk.customer_id AND s.id = pk.sale_id
  WHERE pk.kind = 'CANCEL'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = s.customer_id AND u.id = s.cashier_id AND u.is_demo)
UNION ALL
 SELECT bp.customer_id, bp.shift_id, bp.created_at, 'FAKTUR',
        CASE WHEN bp.method = 'CASH' THEN -bp.amount_minor_units ELSE 0 END,
        CASE WHEN bp.method = 'BANK' THEN -bp.amount_minor_units ELSE 0 END
   FROM public.bulk_order_payments bp
  WHERE bp.kind = 'REFUND'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = bp.customer_id AND u.id = bp.created_by AND u.is_demo)
UNION ALL
 -- A 'refund:' row only puts the customer's account right; its money is in the
 -- VOID or RETURN above.
 SELECT cr.customer_id, cr.shift_id, cr.created_at, 'REPAID',
        cr.cash_minor_units, cr.bank_minor_units
   FROM public.credit_repayments cr
  WHERE cr.id NOT LIKE 'refund:%'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = cr.customer_id AND u.id = cr.created_by AND u.is_demo)
UNION ALL
 SELECT cm.customer_id, cm.shift_id, cm.created_at,
        CASE WHEN cm.type = 'DEPOSIT' THEN 'DEPOSIT'
             WHEN cm.type = 'WITHDRAWAL' AND cm.purpose = 'WORKERS_PAY' THEN 'WORKERS'
             ELSE 'OUT' END,
        CASE WHEN cm.type = 'DEPOSIT' THEN cm.amount_minor_units
             ELSE -cm.amount_minor_units END, 0
   FROM public.cash_movements cm
  WHERE cm.type IN ('DEPOSIT', 'WITHDRAWAL', 'EXPENSE')
    AND cm.void_status IS DISTINCT FROM 'APPROVED'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = cm.customer_id AND u.id = cm.user_id AND u.is_demo)
UNION ALL
 -- Salesman bank money stays out of the Register.
 SELECT sp.customer_id, sp.shift_id, COALESCE(sp.decided_at, sp.created_at), 'SALESMAN',
        sp.amount_minor_units, 0
   FROM public.salesman_payments sp
  WHERE sp.method = 'CASH' AND sp.shift_id IS NOT NULL
    AND COALESCE(sp.status, 'APPROVED') = 'APPROVED'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = sp.customer_id AND u.id = sp.created_by AND u.is_demo)
UNION ALL
 SELECT sp.customer_id, sp.shift_id, ss.cancelled_at, 'SALESMAN',
        -sp.amount_minor_units, 0
   FROM public.salesman_payments sp
   JOIN public.salesman_sales ss ON ss.customer_id = sp.customer_id AND ss.id = sp.sale_id
  WHERE ss.cancelled_at IS NOT NULL
    AND sp.method = 'CASH' AND sp.shift_id IS NOT NULL
    AND COALESCE(sp.status, 'APPROVED') = 'APPROVED'
    AND NOT EXISTS (SELECT 1 FROM public.pos_users u
          WHERE u.customer_id = sp.customer_id AND u.id = sp.created_by AND u.is_demo);

CREATE OR REPLACE FUNCTION public.pos_register_days(p_customer uuid, p_start date, p_end date) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_from timestamptz := p_start::timestamp AT TIME ZONE 'Africa/Addis_Ababa';
  v_to timestamptz := (p_end + 1)::timestamp AT TIME ZONE 'Africa/Addis_Ababa';
  v_opening bigint := public.pos_register_drawer_at(p_customer, v_from);
BEGIN
  RETURN (WITH days AS (
    SELECT gs::date AS day
    FROM generate_series(p_start, p_end, interval '1 day') gs
  ), moves AS (
    SELECT (m.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date AS day,
      SUM(m.cash) AS moved,
      SUM(m.cash) FILTER (WHERE m.kind = 'SALE') AS cash_sales,
      SUM(m.bank) FILTER (WHERE m.kind = 'SALE') AS bank_sales,
      SUM(m.cash) FILTER (WHERE m.kind = 'REPAID') AS repaid,
      -SUM(m.cash) FILTER (WHERE m.kind IN ('VOID', 'RETURN')) AS void_refunds,
      -SUM(m.cash) FILTER (WHERE m.kind IN ('CANCEL', 'FAKTUR')) AS cash_refunds,
      -SUM(m.bank) FILTER (WHERE m.kind IN ('VOID', 'RETURN', 'CANCEL', 'FAKTUR')) AS bank_refunds,
      -SUM(m.cash) FILTER (WHERE m.kind = 'WORKERS') AS workers,
      SUM(m.cash) FILTER (WHERE m.kind = 'DEPOSIT') AS credits,
      COUNT(*) FILTER (WHERE m.kind = 'DEPOSIT') AS credits_n,
      -SUM(m.cash) FILTER (WHERE m.kind = 'OUT') AS debits,
      COUNT(*) FILTER (WHERE m.kind = 'OUT') AS debits_n,
      COUNT(*) FILTER (WHERE m.kind = 'VOID') AS voided_n,
      SUM(m.cash) FILTER (WHERE m.kind = 'SALESMAN') AS salesman
    FROM public.pos_drawer_moves m
    WHERE m.customer_id = p_customer
      AND m.created_at >= v_from AND m.created_at < v_to
    GROUP BY 1
  ), sold AS (
    SELECT (s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date AS day,
      COUNT(*) AS n
    FROM public.sales s
    WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'
      AND s.payment_method <> 'LOAN'
      AND NOT EXISTS (SELECT 1 FROM public.pos_users u
        WHERE u.customer_id = s.customer_id AND u.id = s.cashier_id AND u.is_demo)
      AND s.created_at >= v_from AND s.created_at < v_to
    GROUP BY 1
  ), balance AS (
    SELECT d.day, COALESCE(m.moved, 0) AS moved,
      v_opening + SUM(COALESCE(m.moved, 0)) OVER (ORDER BY d.day) AS drawer_end
    FROM days d LEFT JOIN moves m USING (day)
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'day', x.day,
    'drawer_start', x.drawer_end - x.moved,
    'drawer_end', x.drawer_end,
    'cash_sales', COALESCE(m.cash_sales, 0),
    'bank_sales', COALESCE(m.bank_sales, 0),
    'credit_repayments_cash', COALESCE(m.repaid, 0),
    -- Voided sales and returned items.
    'void_refunds_cash', COALESCE(m.void_refunds, 0),
    'workers_paid', COALESCE(m.workers, 0),
    'credits_in', COALESCE(m.credits, 0),
    'debits_out', COALESCE(m.debits, 0),
    -- Goods still to pick up and fakturs.
    'cash_refunds', COALESCE(m.cash_refunds, 0),
    -- Every refund by bank; it does not touch the drawer.
    'bank_refunds', COALESCE(m.bank_refunds, 0),
    'cash_payment_changes', 0,
    'salesman_cash', COALESCE(m.salesman, 0),
    'sales_count', COALESCE(sold.n, 0),
    'credits_count', COALESCE(m.credits_n, 0),
    'debits_count', COALESCE(m.debits_n, 0),
    'voided_count', COALESCE(m.voided_n, 0)) ORDER BY x.day), '[]'::jsonb)
  FROM balance x
  LEFT JOIN sold USING (day) LEFT JOIN moves m USING (day));
END;
$$;

CREATE OR REPLACE FUNCTION public.pos_send_again() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
DECLARE
  v_table text := CASE NEW.entity_type
    WHEN 'product' THEN 'pos_products'
    WHEN 'product_category' THEN 'product_categories'
    WHEN 'store' THEN 'stores'
    WHEN 'user' THEN 'pos_users'
    WHEN 'pos_customer' THEN 'pos_customers'
    WHEN 'bulk_customer' THEN 'bulk_customers'
    WHEN 'faktur_city' THEN 'faktur_cities'
    WHEN 'shop_profile' THEN 'shop_profile'
    WHEN 'bulk_order' THEN 'bulk_orders'
    WHEN 'picklist' THEN 'picklists'
    WHEN 'picklist_item' THEN 'picklist_items'
    WHEN 'cash_void' THEN 'cash_movements'
    WHEN 'salesman_item' THEN 'salesman_items'
    WHEN 'salesman_item_cost' THEN 'salesman_item_costs'
    WHEN 'salesman_customer' THEN 'salesman_customers'
    WHEN 'salesman_sale' THEN 'salesman_sales'
    WHEN 'salesman_payment' THEN 'salesman_payments'
    WHEN 'stock_operation' THEN 'stock_operations'
    WHEN 'store_inventory' THEN 'store_inventory'
  END;
  v_sale text;
  -- Refused, or the answer to it got lost: either way the device passed over
  -- the cloud's own rows while it waited.
  v_all boolean := NEW.apply_status = 'REJECTED' OR NEW.apply_status = OLD.apply_status;
BEGIN
  -- Voided, closed, decided or deleted by somebody else before the device heard
  -- that its own entry arrived.
  IF v_all THEN
    v_table := COALESCE(v_table, CASE NEW.entity_type
      WHEN 'direct_purchase' THEN 'direct_purchases'
      WHEN 'shift' THEN 'shifts'
      WHEN 'void_request' THEN 'void_requests'
    END);
    IF NEW.entity_type = 'product_image' THEN
      UPDATE public.product_images SET received_at = now()
      WHERE customer_id = NEW.customer_id
        AND NEW.entity_id IN (product_id, image_id, product_id || ':' || image_id);
    END IF;
  END IF;
  IF v_table IS NOT NULL THEN
    EXECUTE format('UPDATE public.%I SET received_at = now() WHERE customer_id = $1 AND id = $2', v_table)
      USING NEW.customer_id, NEW.entity_id;
  END IF;
  -- Goods that came back changed the average cost there by its own numbers.
  IF jsonb_typeof(NEW.payload->'stock_movements') = 'array' THEN
    UPDATE public.pos_products SET received_at = now()
    WHERE customer_id = NEW.customer_id AND id IN (
      SELECT m.value->>'product_id' FROM jsonb_array_elements(NEW.payload->'stock_movements') AS m(value)
      WHERE m.value->>'kind' = 'ADJUSTMENT_IN');
  ELSIF NEW.entity_type = 'sale_edit' THEN
    UPDATE public.pos_products SET received_at = now()
    WHERE customer_id = NEW.customer_id AND id IN (
      SELECT l.value->>'product_id'
      FROM jsonb_array_elements((NEW.payload->>'before_json')::jsonb->'lines') AS l(value));
  END IF;
  IF NEW.entity_type = 'store' AND NEW.apply_status = 'REJECTED' THEN
    UPDATE public.store_inventory SET received_at = now()
    WHERE customer_id = NEW.customer_id AND store_id = NEW.entity_id;
  ELSIF NEW.entity_type = 'bulk_order' THEN
    UPDATE public.bulk_order_lines SET received_at = now()
    WHERE customer_id = NEW.customer_id AND order_id = NEW.entity_id;
  ELSIF NEW.entity_type = 'bulk_order_reserve' AND NEW.apply_status = 'REJECTED' THEN
    PERFORM public.pos_faktur_settle(bo.customer_id, bo.created_by, bo.id)
    FROM public.bulk_orders bo
    WHERE bo.customer_id = NEW.customer_id AND bo.id = NEW.payload->>'order_id';
  ELSIF NEW.entity_type = 'purchase_void_request' THEN
    UPDATE public.direct_purchases SET received_at = now()
    WHERE customer_id = NEW.customer_id
      AND id = NEW.payload->'purchase_void_request'->>'purchase_id';
  ELSIF NEW.entity_type = 'purchase_edit' AND v_all THEN
    UPDATE public.pos_products p SET received_at = now()
    FROM public.direct_purchase_lines l
    WHERE l.customer_id = NEW.customer_id AND l.purchase_id = NEW.payload->>'purchase_id'
      AND p.customer_id = l.customer_id AND p.id = l.product_id;
    UPDATE public.pos_products SET received_at = now()
    WHERE customer_id = NEW.customer_id AND id IN (
      SELECT l.value->>'product_id' FROM jsonb_array_elements(NEW.payload->'lines') AS l(value));
    UPDATE public.direct_purchases SET received_at = now()
    WHERE customer_id = NEW.customer_id AND id = NEW.payload->>'purchase_id';
    UPDATE public.direct_purchase_lines SET received_at = now()
    WHERE customer_id = NEW.customer_id AND purchase_id = NEW.payload->>'purchase_id';
  ELSIF NEW.entity_type IN ('sale_edit', 'sale_pickup', 'picklist_item') AND v_all THEN
    v_sale := CASE NEW.entity_type
      WHEN 'sale_edit' THEN NEW.payload->>'sale_id'
      WHEN 'sale_pickup' THEN NEW.payload->'sale_pickup'->>'sale_id'
      ELSE (SELECT sale_id FROM public.picklists WHERE customer_id = NEW.customer_id
        AND id = NEW.payload->'picklist_item'->>'picklist_id') END;
    FOREACH v_table IN ARRAY ARRAY['sale_items', 'sale_payments',
        'sale_revisions', 'sale_payment_changes'] LOOP
      EXECUTE format('UPDATE public.%I SET received_at = now() WHERE customer_id = $1 AND sale_id = $2', v_table)
        USING NEW.customer_id, v_sale;
    END LOOP;
    UPDATE public.sales SET received_at = now()
    WHERE customer_id = NEW.customer_id AND id = v_sale;
  END IF;
  RETURN NULL;
END;
$_$;

CREATE OR REPLACE FUNCTION public.pos_salesman_book(p_customer uuid, p_actor text) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v jsonb;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_actor, 'salesman');
  SELECT jsonb_build_object(
    'items', COALESCE((SELECT jsonb_agg(to_jsonb(i) - 'customer_id' ORDER BY i.came_at DESC, i.id)
      FROM public.salesman_items i WHERE i.customer_id = p_customer), '[]'::jsonb),
    'customers', COALESCE((SELECT jsonb_agg(to_jsonb(c) - 'customer_id' ORDER BY lower(c.name))
      FROM public.salesman_customers c WHERE c.customer_id = p_customer), '[]'::jsonb),
    'sales', public.pos_salesman_sales_json(p_customer, false),
    'payments', COALESCE((SELECT jsonb_agg(to_jsonb(p) - 'customer_id'
        || jsonb_build_object('created_by_name', u.username) ORDER BY p.created_at)
      FROM public.salesman_payments p
      LEFT JOIN public.pos_users u ON u.customer_id = p.customer_id AND u.id = p.created_by
      WHERE p.customer_id = p_customer), '[]'::jsonb),
    'adjustments', COALESCE((SELECT jsonb_agg(to_jsonb(a) - 'customer_id' ORDER BY a.created_at DESC)
      FROM public.salesman_adjustments a WHERE a.customer_id = p_customer), '[]'::jsonb))
  INTO v;
  IF public.pos_bulk_order_is_owner(p_customer, p_actor) THEN
    v := v || jsonb_build_object('costs', COALESCE((
      SELECT jsonb_agg(to_jsonb(k) - 'customer_id' - 'received_at')
      FROM public.salesman_item_costs k WHERE k.customer_id = p_customer), '[]'::jsonb));
  END IF;
  RETURN v;
END;
$$;

CREATE OR REPLACE FUNCTION public.pos_salesman_sync_row(p_customer uuid, p_actor text, p_type text, p_id text, p_payload jsonb) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  r jsonb := p_payload->p_type;
  v_owner boolean := public.pos_bulk_order_is_owner(p_customer, p_actor);
  v_at timestamptz;
  v_made timestamptz;
  v_creator text;
  i public.salesman_items%ROWTYPE;
  s public.salesman_sales%ROWTYPE;
  n public.salesman_sales%ROWTYPE;
  v_step text;
  v_rows integer;
  v_status text;
  v_shift text;
BEGIN
  IF r IS NULL OR jsonb_typeof(r) <> 'object' OR r->>'id' IS DISTINCT FROM p_id THEN
    RAISE EXCEPTION 'The Salesman record is incomplete.';
  END IF;
  IF p_type = 'salesman_payment' AND NOT v_owner THEN
    PERFORM public.pos_require_feature(p_customer, p_actor, 'salesman');
  ELSIF p_type NOT IN ('salesman_customer', 'salesman_sale') AND NOT v_owner THEN
    PERFORM public.pos_salesman_require_owner(p_customer, p_actor);
  END IF;
  v_at := COALESCE((r->>'updated_at')::timestamptz, now());
  v_made := COALESCE(public.pos_clamp_business_time(r->>'created_at'), now());
  -- An owner's device may send a row a seller made before; keep that name when
  -- it is a real account of this shop.
  v_creator := COALESCE((SELECT u.id FROM public.pos_users u
    WHERE v_owner AND u.customer_id = p_customer AND u.id = r->>'created_by'), p_actor);

  IF p_type = 'salesman_item' THEN
    SELECT * INTO i FROM public.salesman_items WHERE customer_id = p_customer AND id = p_id;
    IF NOT FOUND THEN
      INSERT INTO public.salesman_items (customer_id, id, base_name, batch_no, name, unit,
        selling_price_minor_units, quantity_milliunits, came_at, created_by, created_at, updated_at)
      VALUES (p_customer, p_id, btrim(r->>'base_name'), (r->>'batch_no')::integer,
        btrim(r->>'name'), btrim(r->>'unit'), (r->>'selling_price_minor_units')::bigint,
        (r->>'quantity_milliunits')::bigint, v_made, v_creator, v_made, v_at);
      PERFORM public.pos_salesman_log_item(p_customer, p_actor, true, p_id);
    ELSIF v_at > i.updated_at THEN
      UPDATE public.salesman_items SET
        -- A name another load took meanwhile stays as the server has it.
        name = CASE WHEN EXISTS (SELECT 1 FROM public.salesman_items o
            WHERE o.customer_id = p_customer AND o.id <> p_id
              AND lower(o.name) = lower(btrim(r->>'name')))
          THEN name ELSE btrim(r->>'name') END,
        unit = CASE WHEN EXISTS (SELECT 1 FROM public.salesman_sales o
            WHERE o.customer_id = p_customer AND o.item_id = p_id)
          THEN unit ELSE btrim(r->>'unit') END,
        selling_price_minor_units = (r->>'selling_price_minor_units')::bigint,
        quantity_milliunits = (r->>'quantity_milliunits')::bigint, updated_at = v_at
      WHERE customer_id = p_customer AND id = p_id;
      PERFORM public.pos_salesman_log_item(p_customer, p_actor, false, p_id);
    END IF;
    RETURN NULL;
  END IF;

  IF p_type = 'salesman_customer' THEN
    PERFORM public.pos_require_feature(p_customer, p_actor, 'salesman');
    INSERT INTO public.salesman_customers
      (customer_id, id, name, phone, created_by, created_at, updated_at)
    VALUES (p_customer, p_id, btrim(r->>'name'), NULLIF(r->>'phone', ''),
      v_creator, v_made, v_at)
    ON CONFLICT (customer_id, id) DO NOTHING;
    RETURN NULL;
  END IF;

  IF p_type IN ('salesman_item_cost', 'salesman_adjustment') THEN
    IF NOT EXISTS (SELECT 1 FROM public.salesman_items WHERE customer_id = p_customer
        AND id = CASE WHEN p_type = 'salesman_item_cost' THEN p_id ELSE r->>'item_id' END) THEN
      RETURN 'DEFERRED: the Salesman item has not landed yet.';
    END IF;
    IF p_type = 'salesman_item_cost' THEN
      INSERT INTO public.salesman_item_costs AS k
        (customer_id, id, bought_price_minor_units, updated_by, updated_at)
      VALUES (p_customer, p_id, (r->>'bought_price_minor_units')::bigint, p_actor, v_at)
      ON CONFLICT (customer_id, id) DO UPDATE SET updated_by = EXCLUDED.updated_by,
        bought_price_minor_units = EXCLUDED.bought_price_minor_units,
        updated_at = EXCLUDED.updated_at
      WHERE EXCLUDED.updated_at > k.updated_at;
    ELSE
      INSERT INTO public.salesman_adjustments
        (customer_id, id, item_id, delta_milliunits, reason, created_by, created_at)
      VALUES (p_customer, p_id, r->>'item_id', (r->>'delta_milliunits')::bigint,
        btrim(r->>'reason'), v_creator, v_made)
      ON CONFLICT (customer_id, id) DO NOTHING;
      GET DIAGNOSTICS v_rows = ROW_COUNT;
      IF v_rows > 0 THEN
        PERFORM public.pos_salesman_log_adjustment(p_customer, p_actor, r->>'item_id',
          (r->>'delta_milliunits')::bigint, btrim(r->>'reason'));
      END IF;
    END IF;
    RETURN NULL;
  END IF;

  SELECT * INTO s FROM public.salesman_sales WHERE customer_id = p_customer
    AND id = CASE WHEN p_type = 'salesman_payment' THEN r->>'sale_id' ELSE p_id END;

  IF p_type = 'salesman_payment' THEN
    IF NOT FOUND THEN RETURN 'DEFERRED: the Salesman sale has not landed yet.'; END IF;
    -- Whatever the device says, only the owner's word counts.
    v_status := CASE WHEN v_owner THEN r->>'status' ELSE 'PENDING' END;
    IF r->>'method' = 'CASH' AND r->>'shift_id' IS NOT NULL
       AND COALESCE(v_status, 'APPROVED') = 'APPROVED' THEN
      SELECT id INTO v_shift FROM public.shifts
      WHERE customer_id = p_customer AND id = r->>'shift_id';
      v_shift := COALESCE(v_shift, public.pos_ensure_shift(p_customer, p_actor, NULL));
    END IF;
    INSERT INTO public.salesman_payments
      (customer_id, id, sale_id, method, amount_minor_units, created_by, created_at, bank_name,
       status, decided_by, decided_at, shift_id)
    VALUES (p_customer, p_id, s.id, r->>'method', (r->>'amount_minor_units')::bigint,
      v_creator, v_made, public.pos_bank_name(r->>'method', r->>'bank_name'),
      v_status, CASE WHEN v_status <> 'PENDING' THEN p_actor END,
      CASE WHEN v_status <> 'PENDING'
        THEN COALESCE(public.pos_clamp_business_time(r->>'decided_at'), now()) END, v_shift)
    ON CONFLICT (customer_id, id) DO NOTHING;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    IF v_rows = 0 AND v_owner AND v_status IN ('APPROVED', 'REJECTED') THEN
      -- The first decision stays; the device gets it back.
      UPDATE public.salesman_payments SET status = v_status, decided_by = p_actor,
        decided_at = COALESCE(public.pos_clamp_business_time(r->>'decided_at'), now()),
        shift_id = v_shift
      WHERE customer_id = p_customer AND id = p_id AND status = 'PENDING';
      GET DIAGNOSTICS v_rows = ROW_COUNT;
    END IF;
    IF v_rows > 0 THEN
      PERFORM public.pos_salesman_log(p_customer, p_actor,
        CASE v_status WHEN 'PENDING' THEN 'SALESMAN_PAYMENT_ASKED'
          WHEN 'APPROVED' THEN 'SALESMAN_PAYMENT_APPROVED'
          WHEN 'REJECTED' THEN 'SALESMAN_PAYMENT_REJECTED' ELSE 'SALESMAN_SALE_PAID' END,
        CASE v_status WHEN 'PENDING' THEN 'Asked to add '
          WHEN 'APPROVED' THEN 'Approved ' WHEN 'REJECTED' THEN 'Rejected ' ELSE 'Paid ' END || public.pos_format_br((r->>'amount_minor_units')::bigint) || ' on S-'
          || lpad(s.sale_no::text, GREATEST(5, length(s.sale_no::text)), '0') || ' for '
          || c.name || '.')
      FROM public.salesman_customers c
      WHERE c.customer_id = p_customer AND c.id = s.salesman_customer_id;
    END IF;
    RETURN NULL;
  END IF;

  IF p_type <> 'salesman_sale' THEN RAISE EXCEPTION 'Unknown entity type: %', p_type; END IF;

  IF NOT FOUND THEN
    IF NOT v_owner AND NOT public.pos_user_has_feature(p_customer, p_actor, 'salesman') THEN
      -- The storekeeper gave goods of a sale the server does not know yet.
      PERFORM public.pos_require_any_feature(p_customer, p_actor,
        ARRAY['warehouse', 'warehouse_fill', 'bulk_orders_take']);
      RETURN 'DEFERRED: the Salesman sale has not landed yet.';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.salesman_items
          WHERE customer_id = p_customer AND id = r->>'item_id')
       OR NOT EXISTS (SELECT 1 FROM public.salesman_customers
          WHERE customer_id = p_customer AND id = r->>'customer_id') THEN
      RETURN 'DEFERRED: the item or the customer has not landed yet.';
    END IF;
    INSERT INTO public.salesman_sales (customer_id, id, item_id, salesman_customer_id,
      quantity_milliunits, unit_price_minor_units, created_by, created_at, updated_at)
    VALUES (p_customer, p_id, r->>'item_id', r->>'customer_id',
      (r->>'quantity_milliunits')::bigint, (r->>'unit_price_minor_units')::bigint,
      v_creator, v_made, CASE WHEN v_owner THEN v_at ELSE v_made END)
    RETURNING * INTO s;
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_SALE_ADDED', 'Added', p_id);
  END IF;

  -- The steps only ever move forward: a device that did not know about a step
  -- cannot take it back. A row holds either "given" or "cancelled".
  n := s;
  IF r->>'cancelled_at' IS NOT NULL AND s.cancelled_at IS NULL AND v_owner THEN
    v_step := 'cancel';
  ELSIF r->>'given_at' IS NOT NULL AND s.given_at IS NULL THEN
    v_step := 'give';
  END IF;
  IF (v_step = 'cancel' AND s.given_at IS NOT NULL)
     OR (v_step = 'give' AND s.cancelled_at IS NOT NULL) THEN
    UPDATE public.salesman_sales SET updated_at = GREATEST(updated_at, v_at)
    WHERE customer_id = p_customer AND id = p_id;
    RETURN 'REFUSED: ' || CASE v_step
      WHEN 'cancel' THEN 'The goods are already given.'
      ELSE 'This sale is cancelled.' END;
  END IF;

  IF s.released_at IS NULL AND r->>'released_at' IS NOT NULL AND s.cancelled_at IS NULL
     AND (v_owner OR public.pos_user_has_feature(p_customer, p_actor, 'salesman')) THEN
    n.released_at := (r->>'released_at')::timestamptz;
    n.released_by := p_actor;
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_SALE_RELEASED', 'Released', p_id);
  END IF;
  IF v_owner THEN
    IF v_at > s.updated_at AND s.given_at IS NULL AND s.cancelled_at IS NULL
       AND (s.quantity_milliunits, s.unit_price_minor_units, s.salesman_customer_id)
         IS DISTINCT FROM ((r->>'quantity_milliunits')::bigint,
           (r->>'unit_price_minor_units')::bigint, r->>'customer_id') THEN
      IF NOT EXISTS (SELECT 1 FROM public.salesman_customers
          WHERE customer_id = p_customer AND id = r->>'customer_id') THEN
        RETURN 'DEFERRED: the customer has not landed yet.';
      END IF;
      n.quantity_milliunits := (r->>'quantity_milliunits')::bigint;
      n.unit_price_minor_units := (r->>'unit_price_minor_units')::bigint;
      n.salesman_customer_id := r->>'customer_id';
      v_step := COALESCE(v_step, 'edit');
    END IF;
  END IF;
  IF v_step = 'cancel' THEN
    n.cancelled_at := (r->>'cancelled_at')::timestamptz;
    n.cancelled_by := p_actor;
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_SALE_CANCELLED', 'Cancelled', p_id);
  ELSIF v_step = 'give' THEN
    PERFORM public.pos_require_any_feature(p_customer, p_actor,
      ARRAY['warehouse', 'warehouse_fill', 'bulk_orders_take']);
    IF n.released_at IS NULL THEN RAISE EXCEPTION 'This sale is not released.'; END IF;
    n.given_at := (r->>'given_at')::timestamptz;
    n.given_by := p_actor;
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_SALE_GIVEN', 'Gave', p_id);
  END IF;
  -- Always written, so the device gets the server's number and steps back.
  UPDATE public.salesman_sales SET
    quantity_milliunits = n.quantity_milliunits,
    unit_price_minor_units = n.unit_price_minor_units,
    salesman_customer_id = n.salesman_customer_id,
    released_at = n.released_at, released_by = n.released_by,
    given_at = n.given_at, given_by = n.given_by,
    cancelled_at = n.cancelled_at, cancelled_by = n.cancelled_by,
    updated_at = GREATEST(updated_at, v_at)
  WHERE customer_id = p_customer AND id = p_id;
  IF v_step = 'edit' THEN
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_SALE_EDITED', 'Edited', p_id);
  END IF;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.pos_salesman_write(p_customer uuid, p_actor text, p_action text, p_body jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  v_id text := NULLIF(btrim(COALESCE(p_body->>'id', '')), '');
  v_name text := btrim(COALESCE(p_body->>'name', ''));
  v_unit text := btrim(COALESCE(p_body->>'unit', ''));
  v_qty bigint := (p_body->>'quantity_milliunits')::bigint;
  v_price bigint := (p_body->>'price_minor_units')::bigint;
  v_cost bigint := (p_body->>'bought_price_minor_units')::bigint;
  v_cash bigint := COALESCE((p_body->>'cash_minor_units')::bigint, 0);
  v_bank bigint := COALESCE((p_body->>'bank_minor_units')::bigint, 0);
  v_payment text := NULLIF(btrim(COALESCE(p_body->>'payment_id', '')), '');
  v_new boolean;
  v_left bigint;
  v_paid bigint;
  v_buyer text;
  v_owner boolean := public.pos_bulk_order_is_owner(p_customer, p_actor);
  p public.salesman_payments%ROWTYPE;
  i public.salesman_items%ROWTYPE;
  s public.salesman_sales%ROWTYPE;
BEGIN
  IF p_action IN ('create_salesman_sale', 'release_salesman_sale', 'pay_salesman_sale') THEN
    PERFORM public.pos_require_feature(p_customer, p_actor, 'salesman');
  ELSIF p_action = 'give_salesman_sale' THEN
    PERFORM public.pos_require_any_feature(p_customer, p_actor,
      ARRAY['warehouse', 'warehouse_fill', 'bulk_orders_take']);
  ELSE
    PERFORM public.pos_salesman_require_owner(p_customer, p_actor);
  END IF;
  IF v_id IS NULL THEN RAISE EXCEPTION 'Something is missing. Try again.'; END IF;
  -- One Salesman change at a time in a shop, together with its sync.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));

  IF p_action = 'save_salesman_item' THEN
    IF v_name = '' THEN RAISE EXCEPTION 'Write the item name.'; END IF;
    IF v_unit = '' THEN RAISE EXCEPTION 'Write the unit.'; END IF;
    IF COALESCE(v_qty, 0) <= 0 THEN RAISE EXCEPTION 'Write the quantity.'; END IF;
    IF COALESCE(v_price, -1) < 0 OR v_cost < 0 THEN
      RAISE EXCEPTION 'A price cannot be below zero.';
    END IF;
    SELECT * INTO i FROM public.salesman_items WHERE customer_id = p_customer AND id = v_id;
    v_new := NOT FOUND;
    IF v_new THEN
      IF v_cost IS NULL THEN RAISE EXCEPTION 'Write the bought price.'; END IF;
      INSERT INTO public.salesman_items (customer_id, id, base_name, batch_no, name, unit,
        selling_price_minor_units, quantity_milliunits, came_at, created_by, created_at, updated_at)
      VALUES (p_customer, v_id, v_name, 1, v_name, v_unit, v_price, v_qty,
        now(), p_actor, now(), now());
    ELSE
      IF EXISTS (SELECT 1 FROM public.salesman_items o WHERE o.customer_id = p_customer
          AND o.id <> v_id AND lower(o.name) = lower(v_name)) THEN
        RAISE EXCEPTION 'Another item has this name.';
      END IF;
      IF v_unit <> i.unit AND EXISTS (SELECT 1 FROM public.salesman_sales o
          WHERE o.customer_id = p_customer AND o.item_id = v_id) THEN
        RAISE EXCEPTION 'The unit cannot change after a sale.';
      END IF;
      IF public.pos_salesman_left(p_customer, v_id, NULL) + v_qty - i.quantity_milliunits < 0 THEN
        RAISE EXCEPTION 'More than this quantity is already sold.';
      END IF;
      UPDATE public.salesman_items SET name = v_name, unit = v_unit,
        selling_price_minor_units = v_price, quantity_milliunits = v_qty, updated_at = now()
      WHERE customer_id = p_customer AND id = v_id;
    END IF;
    IF v_cost IS NOT NULL THEN
      INSERT INTO public.salesman_item_costs AS k
        (customer_id, id, bought_price_minor_units, updated_by, updated_at)
      VALUES (p_customer, v_id, v_cost, p_actor, now())
      ON CONFLICT (customer_id, id) DO UPDATE SET updated_by = EXCLUDED.updated_by,
        bought_price_minor_units = EXCLUDED.bought_price_minor_units,
        updated_at = EXCLUDED.updated_at;
    END IF;
    PERFORM public.pos_salesman_log_item(p_customer, p_actor, v_new, v_id);
    RETURN jsonb_build_object('id', v_id);
  END IF;

  IF p_action = 'adjust_salesman_item' THEN
    IF EXISTS (SELECT 1 FROM public.salesman_adjustments
        WHERE customer_id = p_customer AND id = v_id) THEN
      RETURN jsonb_build_object('id', v_id);
    END IF;
    IF COALESCE(v_qty, 0) = 0 THEN RAISE EXCEPTION 'Write the quantity.'; END IF;
    IF btrim(COALESCE(p_body->>'reason', '')) = '' THEN
      RAISE EXCEPTION 'Write the reason.';
    END IF;
    SELECT * INTO i FROM public.salesman_items
    WHERE customer_id = p_customer AND id = p_body->>'item_id';
    IF NOT FOUND THEN RAISE EXCEPTION 'That item could not be found.'; END IF;
    v_left := public.pos_salesman_left(p_customer, i.id, NULL);
    IF v_qty < 0 AND v_left + v_qty < 0 THEN
      RAISE EXCEPTION 'Only % % left.',
        public.pos_salesman_qty(GREATEST(v_left, 0)), i.unit;
    END IF;
    INSERT INTO public.salesman_adjustments
      (customer_id, id, item_id, delta_milliunits, reason, created_by, created_at)
    VALUES (p_customer, v_id, i.id, v_qty, btrim(p_body->>'reason'), p_actor, now());
    PERFORM public.pos_salesman_log_adjustment(
      p_customer, p_actor, i.id, v_qty, btrim(p_body->>'reason'));
    RETURN jsonb_build_object('id', v_id);
  END IF;

  SELECT * INTO s FROM public.salesman_sales WHERE customer_id = p_customer AND id = v_id;
  v_new := NOT FOUND;
  IF p_action = 'create_salesman_sale' AND NOT v_new THEN
    RETURN jsonb_build_object('id', v_id);
  END IF;
  IF p_action <> 'create_salesman_sale' THEN
    IF v_new THEN RAISE EXCEPTION 'That sale could not be found.'; END IF;
    -- A repeated request finds its own step already done.
    IF p_action = 'pay_salesman_sale' AND EXISTS (SELECT 1 FROM public.salesman_payments
        WHERE customer_id = p_customer AND sale_id = v_id
          AND id IN (v_payment || ':CASH', v_payment || ':BANK')) THEN
      RETURN jsonb_build_object('id', v_id);
    END IF;
    IF p_action IN ('approve_salesman_payment', 'reject_salesman_payment') THEN
      SELECT * INTO p FROM public.salesman_payments
      WHERE customer_id = p_customer AND sale_id = v_id AND id = v_payment;
      IF NOT FOUND THEN RAISE EXCEPTION 'That payment could not be found.'; END IF;
      IF p.status = (CASE p_action WHEN 'approve_salesman_payment' THEN 'APPROVED'
          ELSE 'REJECTED' END) THEN
        RETURN jsonb_build_object('id', v_id);
      END IF;
      IF p.status IS DISTINCT FROM 'PENDING' THEN
        RAISE EXCEPTION 'This payment is already decided.';
      END IF;
    END IF;
    IF s.cancelled_at IS NOT NULL THEN RAISE EXCEPTION 'This sale is cancelled.'; END IF;
    IF s.given_at IS NOT NULL AND p_action IN
        ('edit_salesman_sale', 'give_salesman_sale', 'cancel_salesman_sale') THEN
      RAISE EXCEPTION 'The goods are already given.';
    END IF;
  END IF;
  -- A payment that waits already takes its place.
  SELECT COALESCE(SUM(amount_minor_units), 0) INTO v_paid FROM public.salesman_payments
  WHERE customer_id = p_customer AND sale_id = v_id AND status IS DISTINCT FROM 'REJECTED';

  IF p_action IN ('create_salesman_sale', 'edit_salesman_sale') THEN
    IF COALESCE(v_qty, 0) <= 0 THEN RAISE EXCEPTION 'Write the quantity.'; END IF;
    IF COALESCE(v_price, -1) < 0 THEN RAISE EXCEPTION 'A price cannot be below zero.'; END IF;
    IF public.pos_salesman_amount(v_qty, v_price) < v_paid THEN
      RAISE EXCEPTION '% is already paid. The total cannot be less.',
        public.pos_format_br(v_paid);
    END IF;
    SELECT * INTO i FROM public.salesman_items
    WHERE customer_id = p_customer
      AND id = CASE WHEN v_new THEN p_body->>'item_id' ELSE s.item_id END;
    IF NOT FOUND THEN RAISE EXCEPTION 'That item could not be found.'; END IF;
    v_left := public.pos_salesman_left(p_customer, i.id, v_id);
    IF v_qty > v_left THEN
      RAISE EXCEPTION 'Only % % left.',
        public.pos_salesman_qty(GREATEST(v_left, 0)), i.unit;
    END IF;
    v_name := btrim(COALESCE(p_body->>'customer_name', ''));
    IF v_name = '' THEN RAISE EXCEPTION 'Choose the customer.'; END IF;
    SELECT c.id INTO v_buyer FROM public.salesman_customers c
    WHERE c.customer_id = p_customer AND lower(c.name) = lower(v_name)
    ORDER BY c.created_at, c.id LIMIT 1;
    IF v_buyer IS NULL THEN
      v_buyer := gen_random_uuid()::text;
      INSERT INTO public.salesman_customers
        (customer_id, id, name, created_by, created_at, updated_at)
      VALUES (p_customer, v_buyer, v_name, p_actor, now(), now());
    END IF;
    IF v_new THEN
      INSERT INTO public.salesman_sales (customer_id, id, item_id, salesman_customer_id,
        quantity_milliunits, unit_price_minor_units, created_by, created_at, updated_at)
      VALUES (p_customer, v_id, i.id, v_buyer, v_qty, v_price, p_actor, now(), now());
    ELSE
      UPDATE public.salesman_sales SET salesman_customer_id = v_buyer,
        quantity_milliunits = v_qty, unit_price_minor_units = v_price, updated_at = now()
      WHERE customer_id = p_customer AND id = v_id;
    END IF;
    PERFORM public.pos_salesman_log_sale(p_customer, p_actor,
      CASE WHEN v_new THEN 'SALESMAN_SALE_ADDED' ELSE 'SALESMAN_SALE_EDITED' END,
      CASE WHEN v_new THEN 'Added' ELSE 'Edited' END, v_id);

  ELSIF p_action = 'release_salesman_sale' THEN
    IF s.released_at IS NOT NULL THEN RAISE EXCEPTION 'Already released.'; END IF;
    UPDATE public.salesman_sales SET released_at = now(), released_by = p_actor,
      updated_at = now() WHERE customer_id = p_customer AND id = v_id;
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_SALE_RELEASED', 'Released', v_id);

  ELSIF p_action = 'give_salesman_sale' THEN
    IF s.released_at IS NULL THEN RAISE EXCEPTION 'This sale is not released.'; END IF;
    UPDATE public.salesman_sales SET given_at = now(), given_by = p_actor,
      updated_at = now() WHERE customer_id = p_customer AND id = v_id;
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_SALE_GIVEN', 'Gave', v_id);

  ELSIF p_action = 'cancel_salesman_sale' THEN
    UPDATE public.salesman_sales SET cancelled_at = now(), cancelled_by = p_actor,
      updated_at = now() WHERE customer_id = p_customer AND id = v_id;
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_SALE_CANCELLED', 'Cancelled', v_id);

  ELSIF p_action = 'pay_salesman_sale' THEN
    IF v_payment IS NULL THEN RAISE EXCEPTION 'Something is missing. Try again.'; END IF;
    IF v_cash < 0 OR v_bank < 0 OR v_cash + v_bank = 0 THEN
      RAISE EXCEPTION 'Write the amount.';
    END IF;
    v_left := public.pos_salesman_amount(s.quantity_milliunits, s.unit_price_minor_units) - v_paid;
    IF v_cash + v_bank > v_left THEN
      RAISE EXCEPTION 'Only % is not paid.', public.pos_format_br(v_left);
    END IF;
    INSERT INTO public.salesman_payments
      (customer_id, id, sale_id, method, amount_minor_units, created_by, created_at, bank_name,
       status, shift_id)
    SELECT p_customer, v_payment || ':' || m.method, v_id, m.method, m.amount, p_actor, now(),
      public.pos_bank_name(m.method, p_body->>'bank_name'),
      CASE WHEN NOT v_owner THEN 'PENDING' END,
      CASE WHEN v_owner AND m.method = 'CASH'
        THEN public.pos_ensure_shift(p_customer, p_actor, NULL) END
    FROM (VALUES ('CASH', v_cash), ('BANK', v_bank)) AS m(method, amount)
    WHERE m.amount > 0;
    PERFORM public.pos_salesman_log(p_customer, p_actor,
      CASE WHEN v_owner THEN 'SALESMAN_SALE_PAID' ELSE 'SALESMAN_PAYMENT_ASKED' END,
      CASE WHEN v_owner THEN 'Paid ' ELSE 'Asked to add ' END || public.pos_format_br(v_cash + v_bank) || ' on S-'
        || lpad(s.sale_no::text, GREATEST(5, length(s.sale_no::text)), '0') || ' for '
        || c.name || '.')
    FROM public.salesman_customers c
    WHERE c.customer_id = p_customer AND c.id = s.salesman_customer_id;

  ELSIF p_action IN ('approve_salesman_payment', 'reject_salesman_payment') THEN
    v_new := p_action = 'approve_salesman_payment';
    v_left := public.pos_salesman_amount(s.quantity_milliunits, s.unit_price_minor_units)
      - (SELECT COALESCE(SUM(amount_minor_units), 0) FROM public.salesman_payments
         WHERE customer_id = p_customer AND sale_id = v_id
           AND COALESCE(status, 'APPROVED') = 'APPROVED');
    IF v_new AND p.amount_minor_units > v_left THEN
      RAISE EXCEPTION 'Only % is not paid.', public.pos_format_br(GREATEST(v_left, 0));
    END IF;
    UPDATE public.salesman_payments SET
      status = CASE WHEN v_new THEN 'APPROVED' ELSE 'REJECTED' END,
      decided_by = p_actor, decided_at = now(),
      shift_id = CASE WHEN v_new AND p.method = 'CASH'
        THEN public.pos_ensure_shift(p_customer, p_actor, NULL) END
    WHERE customer_id = p_customer AND id = p.id;
    PERFORM public.pos_salesman_log(p_customer, p_actor,
      CASE WHEN v_new THEN 'SALESMAN_PAYMENT_APPROVED' ELSE 'SALESMAN_PAYMENT_REJECTED' END,
      CASE WHEN v_new THEN 'Approved ' ELSE 'Rejected ' END
        || public.pos_format_br(p.amount_minor_units) || ' on S-'
        || lpad(s.sale_no::text, GREATEST(5, length(s.sale_no::text)), '0') || ' for '
        || c.name || '.')
    FROM public.salesman_customers c
    WHERE c.customer_id = p_customer AND c.id = s.salesman_customer_id;
  ELSE
    RAISE EXCEPTION 'Unknown Salesman action.';
  END IF;
  RETURN jsonb_build_object('id', v_id);
END;
$$;

CREATE OR REPLACE FUNCTION public.pos_create_sale(p_customer uuid, p_cashier text, p_device text, p_shift_id text, p_receipt text, p_items jsonb, p_payment text, p_discount bigint, p_amount_paid bigint, p_customer_name text DEFAULT NULL::text, p_sale_id text DEFAULT NULL::text, p_payments jsonb DEFAULT NULL::jsonb, p_credit_customer_id text DEFAULT NULL::text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
DECLARE
  item jsonb;
  base_result jsonb;
  movement_result jsonb;
  sale_record record;
  store_record record;
  product_record record;
  inventory_record record;
  v_item_id text;
  v_product_id text;
  v_store_id text;
  v_quantity numeric;
  v_price numeric;
  v_seen text[] := '{}';
  v_conflicts text[] := '{}';
  v_inventory_status text;
  v_has_inventory boolean := false;
  v_sync boolean := COALESCE(current_setting('pos.inventory_sync', true), '') = 'on';
  v_pay jsonb;
  v_pay_id text;
  v_pay_method text;
  v_pay_amount bigint;
  v_pay_seen text[] := '{}';
  v_pay_total bigint := 0;
  v_pay_collected bigint := 0;
  v_has_loan boolean := false;
  v_derived text;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_cashier, 'pos');
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_customer::text, 741852963));

  -- Replays answer from durable cloud state before validating the retried body.
  -- This preserves old manual/historical sale compatibility and makes a lost
  -- acknowledgement safe even if the client no longer has the original items.
  IF p_sale_id IS NOT NULL AND btrim(p_sale_id) <> '' THEN
    SELECT * INTO sale_record FROM public.sales
    WHERE customer_id = p_customer AND id = p_sale_id
    FOR UPDATE;
    IF FOUND THEN
      RETURN jsonb_build_object(
        'id', sale_record.id,
        'receipt_number', sale_record.receipt_number,
        'subtotal_minor_units', sale_record.subtotal_minor_units,
        'total_minor_units', sale_record.total_minor_units,
        'amount_paid_minor_units', sale_record.amount_paid_minor_units,
        'change_minor_units', sale_record.change_minor_units,
        'duplicate', true,
        'inventory_status', public.pos_inventory_status_for_sale(
          p_customer, sale_record.id),
        'conflict_ids', COALESCE((
          SELECT jsonb_agg(m.id ORDER BY m.created_at, m.id)
          FROM public.stock_movements m
          WHERE m.customer_id = p_customer AND m.sale_id = sale_record.id
            AND m.status = 'REJECTED'
        ), '[]'::jsonb));
    END IF;
  END IF;

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array'
     OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'Sale items must be a non-empty JSON array.';
  END IF;

  -- Validate all inventory references before the base writes the sale. Missing
  -- master data is deferred by sync; a warehouse/inactive association is a
  -- permanent refusal. The movement helper rechecks under locks atomically.
  FOR item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    IF jsonb_typeof(item) <> 'object' THEN
      RAISE EXCEPTION 'Every sale line must be an object.';
    END IF;
    v_item_id := NULLIF(btrim(item->>'id'), '');
    v_product_id := NULLIF(btrim(item->>'product_id'), '');
    v_store_id := NULLIF(btrim(item->>'stock_store_id'), '');
    IF v_item_id IS NULL THEN
      RAISE EXCEPTION 'Every sale line requires an id.';
    END IF;
    IF v_item_id = ANY(v_seen) THEN
      RAISE EXCEPTION 'Duplicate sale line id: %.', v_item_id;
    END IF;
    v_seen := array_append(v_seen, v_item_id);
    IF v_product_id IS NULL THEN
      RAISE EXCEPTION 'Every sale line requires a product id.';
    END IF;

    IF v_product_id = 'MANUAL' THEN
      IF v_store_id IS NOT NULL THEN
        RAISE EXCEPTION 'Manual sale lines cannot select an inventory store.';
      END IF;
      CONTINUE;
    END IF;

    IF v_store_id IS NULL THEN
      -- Old offline sale rows predate stock_store_id. Sync preserves those rows
      -- as inventory-free history; a new direct inventory sale must select a
      -- store explicitly. This is not inferred from product id or store name.
      IF NOT v_sync THEN
        RAISE EXCEPTION 'INVENTORY_STORE_REQUIRED: inventory-linked line % requires its original store.', v_item_id;
      END IF;
      CONTINUE;
    END IF;
    IF NULLIF(btrim(item->>'product_name_snapshot'), '') IS NULL
       OR NULLIF(btrim(item->>'quantity_text'), '') IS NULL THEN
      RAISE EXCEPTION 'Inventory-linked line % requires name and unit snapshots.', v_item_id;
    END IF;
    IF jsonb_typeof(item->'billing_quantity_milliunits') <> 'number' THEN
      RAISE EXCEPTION 'INVALID_INVENTORY_QUANTITY: line % requires a numeric quantity.', v_item_id;
    END IF;
    v_quantity := (item->>'billing_quantity_milliunits')::numeric;
    IF v_quantity <= 0 OR v_quantity <> trunc(v_quantity)
       OR v_quantity > 9223372036854775807 THEN
      RAISE EXCEPTION 'INVALID_INVENTORY_QUANTITY: line % requires a positive whole number.', v_item_id;
    END IF;
    v_price := COALESCE((item->>'unit_price_snapshot_minor_units')::numeric, -1);
    IF v_price < 0 OR v_price <> trunc(v_price)
       OR v_price > 9223372036854775807 THEN
      RAISE EXCEPTION 'Invalid negotiated price snapshot on line %.', v_item_id;
    END IF;

    SELECT * INTO store_record FROM public.stores
    WHERE customer_id = p_customer AND id = v_store_id
    FOR SHARE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: store has not landed yet.';
    END IF;
    IF NOT v_sync AND (store_record.deleted_at IS NOT NULL
       OR NOT store_record.pos_direct_deduction) THEN
      RAISE EXCEPTION 'INVENTORY_STORE_NOT_DIRECT: store is not eligible for direct POS deduction.';
    END IF;

    SELECT * INTO product_record FROM public.pos_products
    WHERE customer_id = p_customer AND id = v_product_id
    FOR SHARE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: product has not landed yet.';
    END IF;
    IF NOT v_sync AND product_record.is_active IS DISTINCT FROM 1 THEN
      RAISE EXCEPTION 'INVENTORY_PRODUCT_INACTIVE: product is not active.';
    END IF;

    -- This is an existence/dependency check only. The movement helper
    -- acquires the shared stock-sequence lock and then locks/revalidates the
    -- stock row before deduction. Taking FOR SHARE here would invert that lock
    -- order against owner physical reconciliation and could deadlock.
    SELECT * INTO inventory_record FROM public.store_inventory
    WHERE customer_id = p_customer
      AND store_id = v_store_id AND product_id = v_product_id
      AND deleted_at IS NULL;
    IF NOT FOUND AND NOT EXISTS (
      SELECT 1 FROM public.store_inventory
      WHERE customer_id = p_customer
        AND store_id = v_store_id AND product_id = v_product_id
    ) THEN
      RAISE EXCEPTION 'INVENTORY_DEPENDENCY_MISSING: store/product stock has not landed yet.';
    END IF;
    v_has_inventory := true;
  END LOOP;

  -- A MIXED sale is only meaningful as a set of tenders. Without
  -- allocations the header's amount_paid is unaccounted cash and the drawer
  -- cannot reconcile it, so refuse the sale rather than book a mystery split.
  IF upper(COALESCE(p_payment, '')) = 'MIXED'
     AND (p_payments IS NULL
          OR jsonb_typeof(p_payments) <> 'array'
          OR jsonb_array_length(p_payments) = 0) THEN
    RAISE EXCEPTION 'Mixed sale requires payment allocations.';
  END IF;

  -- A LOAN part is money owed by a person. Naming nobody (or somebody
  -- who has been removed) would leave the debt attached to no account, so the
  -- customer must exist and be live before anything is written. Locked so a
  -- concurrent delete cannot win the race between this check and the insert.
  IF p_credit_customer_id IS NOT NULL THEN
    PERFORM 1 FROM public.pos_customers pc
    WHERE pc.customer_id = p_customer
      AND pc.id = p_credit_customer_id
      AND (v_sync OR pc.deleted_at IS NULL)
    FOR SHARE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Loan part requires a credit customer.';
    END IF;
  END IF;

  base_result := public.pos_create_sale_authorized_base(
    p_customer, p_cashier, p_device, p_shift_id, p_receipt, p_items,
    p_payment, p_discount, p_amount_paid, p_customer_name, p_sale_id);

  -- Credit link (customer_credit): the POS customer this sale's loan
  -- portion is booked against. Idempotent — replays rewrite the same value.
  IF p_credit_customer_id IS NOT NULL THEN
    UPDATE public.sales
    SET credit_customer_id = p_credit_customer_id
    WHERE customer_id = p_customer AND id = base_result->>'id';
  END IF;

  IF COALESCE((base_result->>'duplicate')::boolean, false) THEN
    base_result := base_result || jsonb_build_object(
      'inventory_status', public.pos_inventory_status_for_sale(
        p_customer, base_result->>'id'));
    RETURN base_result;
  END IF;

  FOR item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    v_product_id := NULLIF(btrim(item->>'product_id'), '');
    v_store_id := NULLIF(btrim(item->>'stock_store_id'), '');
    IF v_product_id = 'MANUAL' OR v_store_id IS NULL THEN
      CONTINUE;
    END IF;
    v_item_id := item->>'id';
    UPDATE public.sale_items
    SET stock_store_id = v_store_id
    WHERE customer_id = p_customer
      AND sale_id = base_result->>'id' AND id = v_item_id
      AND stock_store_id IS NULL;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Inventory sale line % was not persisted.', v_item_id;
    END IF;

    movement_result := public.pos_apply_stock_movement(
      p_customer, base_result->>'id', v_item_id, 'SALE_DEDUCTION', p_cashier,
      (SELECT created_at FROM public.sales
       WHERE customer_id = p_customer AND id = base_result->>'id'));
    IF movement_result->>'status' = 'CONFLICT' THEN
      v_conflicts := array_append(v_conflicts, movement_result->>'conflict_id');
    END IF;
  END LOOP;

  -- Mixed-payment allocation (sale_payments). p_payments is a
  -- JSON array of {id, method, amount_minor_units}; absent or empty keeps
  -- the legacy single-method header behavior. When present, the tenders
  -- must sum to the recomputed total, use cash and loan at most once
  -- (bank once per bank), and
  -- derive the same payment_method header the caller claimed.
  IF p_payments IS NOT NULL AND jsonb_typeof(p_payments) = 'array'
     AND jsonb_array_length(p_payments) > 0 THEN
    FOR v_pay IN SELECT * FROM jsonb_array_elements(p_payments) LOOP
      IF jsonb_typeof(v_pay) <> 'object' THEN
        RAISE EXCEPTION 'Every payment must be an object.';
      END IF;
      v_pay_id := NULLIF(btrim(v_pay->>'id'), '');
      v_pay_method := upper(COALESCE(v_pay->>'method', ''));
      IF jsonb_typeof(v_pay->'amount_minor_units') <> 'number' THEN
        RAISE EXCEPTION 'Payment amount must be a number.';
      END IF;
      v_pay_amount := (v_pay->>'amount_minor_units')::bigint;
      IF v_pay_id IS NULL
         OR v_pay_method NOT IN ('CASH', 'BANK', 'LOAN')
         OR v_pay_amount <= 0
         OR v_pay_amount > 9007199254740991
         OR (v_pay_method <> 'BANK' AND v_pay_method = ANY(v_pay_seen)) THEN
        RAISE EXCEPTION 'Invalid payment allocation.';
      END IF;
      IF NOT v_pay_method = ANY(v_pay_seen) THEN
        v_pay_seen := array_append(v_pay_seen, v_pay_method);
      END IF;
      v_pay_total := v_pay_total + v_pay_amount;
      IF v_pay_method IN ('CASH', 'BANK') THEN
        v_pay_collected := v_pay_collected + v_pay_amount;
      ELSE
        v_has_loan := true;
      END IF;
    END LOOP;
    IF v_pay_total <> (base_result->>'total_minor_units')::bigint THEN
      RAISE EXCEPTION 'Payment allocations do not sum to the sale total.';
    END IF;
    v_derived := CASE
      WHEN v_pay_collected = 0 THEN 'LOAN'
      WHEN v_pay_seen = ARRAY['CASH']::text[] THEN 'CASH'
      WHEN v_pay_seen = ARRAY['BANK']::text[] THEN 'BANK'
      ELSE 'MIXED' END;
    IF v_derived IS DISTINCT FROM upper(COALESCE(p_payment, '')) THEN
      RAISE EXCEPTION 'Payment method % does not match its allocation.', p_payment;
    END IF;
    IF v_derived = 'MIXED'
       AND p_amount_paid IS DISTINCT FROM v_pay_collected THEN
      RAISE EXCEPTION 'Mixed sale amount paid must equal cash + bank collected.';
    END IF;
    -- The allocation loop is the last word on whether debt exists. A
    -- LOAN part must name a live customer even when the caller passed the id
    -- on the header only after the base wrote the row; checking here too
    -- covers a header that disagreed with its own tenders.
    IF v_has_loan AND p_credit_customer_id IS NULL THEN
      RAISE EXCEPTION 'Loan part requires a credit customer.';
    END IF;
    FOR v_pay IN SELECT * FROM jsonb_array_elements(p_payments) LOOP
      INSERT INTO public.sale_payments
        (id, customer_id, sale_id, method, amount_minor_units, created_at, bank_name)
      VALUES (
        btrim(v_pay->>'id'), p_customer, base_result->>'id',
        upper(v_pay->>'method'),
        (v_pay->>'amount_minor_units')::bigint, now(),
        public.pos_bank_name(v_pay->>'method', v_pay->>'bank_name'));
    END LOOP;
  END IF;

  v_inventory_status := CASE
    WHEN NOT v_has_inventory THEN 'MANUAL'
    WHEN cardinality(v_conflicts) > 0 THEN 'CONFLICT'
    ELSE 'APPLIED'
  END;
  RETURN base_result || jsonb_build_object(
    'inventory_status', v_inventory_status,
    'conflict_ids', to_jsonb(v_conflicts));
END;
$$;

-- The bank payments left once a return brought them down to p_total: off the
-- bank it was given back from, then off the others, last name first
-- (SaleEditMath.banksFor in the app).
CREATE FUNCTION public.pos_bank_left(p_old jsonb, p_total bigint, p_from text) RETURNS jsonb
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO ''
    AS $$
DECLARE
  b record;
  v_less bigint;
  v_left jsonb := '[]'::jsonb;
BEGIN
  SELECT COALESCE(SUM((o->>'amount_minor_units')::bigint), 0) - p_total INTO v_less
    FROM jsonb_array_elements(p_old) o WHERE o->>'method' = 'BANK';
  IF v_less < 0 THEN -- a sale from before payments had rows of their own
    RETURN jsonb_build_array(
      jsonb_build_object('method', 'BANK', 'amount_minor_units', p_total));
  END IF;
  FOR b IN SELECT o->>'bank_name' AS name, (o->>'amount_minor_units')::bigint AS amount
      FROM jsonb_array_elements(p_old) o WHERE o->>'method' = 'BANK'
      ORDER BY COALESCE(o->>'bank_name' = p_from, false) DESC,
        COALESCE(o->>'bank_name', '') COLLATE "C" DESC LOOP
    v_left := v_left || jsonb_build_object('method', 'BANK', 'bank_name', b.name,
      'amount_minor_units', b.amount - LEAST(v_less, b.amount));
    v_less := v_less - LEAST(v_less, b.amount);
  END LOOP;
  RETURN v_left;
END $$;
REVOKE ALL ON FUNCTION public.pos_bank_left(jsonb, bigint, text) FROM PUBLIC;

DO $do$
DECLARE
  v text := pg_get_functiondef(
    'public.pos_sale_edit_apply_base(uuid, text, jsonb)'::regprocedure);
  a text := $a$      jsonb_build_object('method', 'BANK', 'amount_minor_units', v_new_bank),
      jsonb_build_object('method', 'LOAN', 'amount_minor_units', v_new_loan));$a$;
BEGIN
  IF (length(v) - length(replace(v, a, ''))) <> length(a) THEN
    RAISE EXCEPTION 'pos_sale_edit_apply_base is not the expected version';
  END IF;
  EXECUTE replace(v, a,
    $b$      jsonb_build_object('method', 'LOAN', 'amount_minor_units', v_new_loan))
      || public.pos_bank_left(v_old_payments, v_new_bank, v_refund->>'bank_name');$b$);
END $do$;

-- One branch of a 2,000-line function: changed in place instead of repeated.
DO $do$
DECLARE
  v text := pg_get_functiondef(
    'public.pos_sync_apply_inventory_base(uuid, integer, text)'::regprocedure);
  c text[];
BEGIN
  FOREACH c SLICE 1 IN ARRAY ARRAY[
    [$a$          customer_id, id, pos_customer_id, added_by, created_at, updated_at,
          deleted_at, city_id)$a$,
     $b$          customer_id, id, pos_customer_id, added_by, created_at, updated_at,
          deleted_at, city_id, discount_on)$b$],
    [$a$          NULLIF(bc->>'city_id', ''))$a$,
     $b$          NULLIF(bc->>'city_id', ''),
          COALESCE(bc->>'discount_on', '') IN ('1', 'true'))$b$],
    -- An older app does not send the switch: it stays as it is.
    [$a$          city_id = EXCLUDED.city_id,$a$,
     $b$          city_id = EXCLUDED.city_id,
          discount_on = CASE WHEN bc ? 'discount_on' THEN EXCLUDED.discount_on
            ELSE public.bulk_customers.discount_on END,$b$]] LOOP
    IF (length(v) - length(replace(v, c[1], ''))) <> length(c[1]) THEN
      RAISE EXCEPTION 'pos_sync_apply_inventory_base is not the expected version';
    END IF;
    v := replace(v, c[1], c[2]);
  END LOOP;
  EXECUTE v;
END $do$;
