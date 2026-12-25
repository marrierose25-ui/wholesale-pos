-- === SALESMAN (local schema v54) ===
-- Loads that are sold outside the shop's own stock. Its rows never touch
-- products, stores, sales, shifts, the drawer or any report.

CREATE TABLE public.salesman_items (
  customer_id uuid NOT NULL REFERENCES public.customers(id),
  id text NOT NULL,
  base_name text NOT NULL,
  batch_no integer NOT NULL,
  name text NOT NULL,
  unit text NOT NULL,
  selling_price_minor_units bigint NOT NULL CHECK (selling_price_minor_units >= 0),
  quantity_milliunits bigint NOT NULL CHECK (quantity_milliunits > 0),
  came_at timestamptz NOT NULL,
  created_by text NOT NULL,
  created_at timestamptz NOT NULL,
  updated_at timestamptz NOT NULL,
  received_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (customer_id, id)
);

-- The bought price is secret: only pos_salesman_book returns it, to an owner.
-- It is never in the device pull. id is the item's id.
CREATE TABLE public.salesman_item_costs (
  customer_id uuid NOT NULL,
  id text NOT NULL,
  bought_price_minor_units bigint NOT NULL CHECK (bought_price_minor_units >= 0),
  updated_by text NOT NULL,
  updated_at timestamptz NOT NULL,
  received_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (customer_id, id),
  FOREIGN KEY (customer_id, id) REFERENCES public.salesman_items(customer_id, id)
);

CREATE TABLE public.salesman_customers (
  customer_id uuid NOT NULL REFERENCES public.customers(id),
  id text NOT NULL,
  name text NOT NULL,
  phone text,
  created_by text NOT NULL,
  created_at timestamptz NOT NULL,
  updated_at timestamptz NOT NULL,
  received_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (customer_id, id)
);

-- customer_id is the shop, so the buyer is salesman_customer_id here. The
-- devices store the buyer as customer_id: the pull applier and
-- pos_salesman_sales_json rename it.
CREATE TABLE public.salesman_sales (
  customer_id uuid NOT NULL REFERENCES public.customers(id),
  id text NOT NULL,
  sale_no bigint NOT NULL,
  item_id text NOT NULL,
  salesman_customer_id text NOT NULL,
  quantity_milliunits bigint NOT NULL CHECK (quantity_milliunits > 0),
  unit_price_minor_units bigint NOT NULL CHECK (unit_price_minor_units >= 0),
  released_at timestamptz,
  released_by text,
  given_at timestamptz,
  given_by text,
  cancelled_at timestamptz,
  cancelled_by text,
  archived_at timestamptz,
  archived_by text,
  created_by text NOT NULL,
  created_at timestamptz NOT NULL,
  updated_at timestamptz NOT NULL,
  received_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (customer_id, id),
  UNIQUE (customer_id, sale_no),
  CHECK (given_at IS NULL OR cancelled_at IS NULL),
  FOREIGN KEY (customer_id, item_id) REFERENCES public.salesman_items(customer_id, id),
  FOREIGN KEY (customer_id, salesman_customer_id)
    REFERENCES public.salesman_customers(customer_id, id)
);
CREATE INDEX salesman_sales_item ON public.salesman_sales (customer_id, item_id);

CREATE TABLE public.salesman_payments (
  customer_id uuid NOT NULL,
  id text NOT NULL,
  sale_id text NOT NULL,
  method text NOT NULL CHECK (method IN ('CASH', 'BANK')),
  amount_minor_units bigint NOT NULL CHECK (amount_minor_units > 0),
  created_by text NOT NULL,
  created_at timestamptz NOT NULL,
  received_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (customer_id, id),
  FOREIGN KEY (customer_id, sale_id) REFERENCES public.salesman_sales(customer_id, id)
);
CREATE INDEX salesman_payments_sale ON public.salesman_payments (customer_id, sale_id);

CREATE TABLE public.salesman_adjustments (
  customer_id uuid NOT NULL,
  id text NOT NULL,
  item_id text NOT NULL,
  delta_milliunits bigint NOT NULL CHECK (delta_milliunits <> 0),
  reason text NOT NULL CHECK (btrim(reason) <> ''),
  created_by text NOT NULL,
  created_at timestamptz NOT NULL,
  received_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (customer_id, id),
  FOREIGN KEY (customer_id, item_id) REFERENCES public.salesman_items(customer_id, id)
);
CREATE INDEX salesman_adjustments_item ON public.salesman_adjustments (customer_id, item_id);

DO $$
DECLARE
  t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['salesman_items', 'salesman_item_costs',
    'salesman_customers', 'salesman_sales', 'salesman_payments',
    'salesman_adjustments'] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('CREATE INDEX %I ON public.%I (customer_id, received_at, id)',
      t || '_received', t);
    EXECUTE format('CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.%I '
      'FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at()', t);
    EXECUTE format('REVOKE ALL ON TABLE public.%I FROM "anon", "authenticated", "postgres"', t);
    EXECUTE format('GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, '
      'TRUNCATE, UPDATE ON TABLE public.%I TO "service_role", "postgres"', t);
  END LOOP;
END;
$$;

-- The shop-wide S-number, like pos_assign_bulk_order_no: given on INSERT,
-- kept on UPDATE.
CREATE FUNCTION public.pos_assign_salesman_sale_no()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    NEW.sale_no := OLD.sale_no;
    RETURN NEW;
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(NEW.customer_id::text, 246813580));
  SELECT COALESCE(MAX(s.sale_no), 0) + 1 INTO NEW.sale_no
  FROM public.salesman_sales s WHERE s.customer_id = NEW.customer_id;
  RETURN NEW;
END;
$$;
CREATE TRIGGER salesman_sales_assign_no
  BEFORE INSERT OR UPDATE ON public.salesman_sales
  FOR EACH ROW EXECUTE FUNCTION public.pos_assign_salesman_sale_no();

-- Names a new load next to the shop's other loads: Sosi, Sosi 2, Sosi 3.
-- A device that typed the name while offline gets the next number here.
CREATE FUNCTION public.pos_salesman_name_batch()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_base text;
  v_max integer;
  v_relabel boolean;
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(NEW.customer_id::text, 246813581));
  SELECT i.base_name INTO v_base FROM public.salesman_items i
  WHERE i.customer_id = NEW.customer_id AND lower(i.base_name) = lower(NEW.base_name)
  ORDER BY i.batch_no LIMIT 1;
  NEW.base_name := COALESCE(v_base, NEW.base_name);
  v_relabel := EXISTS (SELECT 1 FROM public.salesman_items i
    WHERE i.customer_id = NEW.customer_id AND lower(i.name) = lower(NEW.name));
  IF v_relabel OR EXISTS (SELECT 1 FROM public.salesman_items i
    WHERE i.customer_id = NEW.customer_id
      AND lower(i.base_name) = lower(NEW.base_name) AND i.batch_no = NEW.batch_no) THEN
    SELECT COALESCE(MAX(i.batch_no), 0) + 1 INTO v_max FROM public.salesman_items i
    WHERE i.customer_id = NEW.customer_id AND lower(i.base_name) = lower(NEW.base_name);
    NEW.batch_no := v_max;
  END IF;
  WHILE v_relabel LOOP
    NEW.name := NEW.base_name
      || CASE WHEN NEW.batch_no <= 1 THEN '' ELSE ' ' || NEW.batch_no END;
    v_relabel := EXISTS (SELECT 1 FROM public.salesman_items i
      WHERE i.customer_id = NEW.customer_id AND lower(i.name) = lower(NEW.name));
    IF v_relabel THEN NEW.batch_no := NEW.batch_no + 1; END IF;
  END LOOP;
  RETURN NEW;
END;
$$;
CREATE TRIGGER salesman_items_name_batch BEFORE INSERT ON public.salesman_items
  FOR EACH ROW EXECUTE FUNCTION public.pos_salesman_name_batch();

CREATE FUNCTION public.pos_salesman_qty(p_milli bigint)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
  SELECT trim_scale(p_milli / 1000.0)::text;
$$;

CREATE FUNCTION public.pos_salesman_amount(p_milli bigint, p_price bigint)
RETURNS bigint LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
  SELECT round(p_milli::numeric * p_price / 1000)::bigint;
$$;

-- What is left of an item, without the sale p_except.
CREATE FUNCTION public.pos_salesman_left(p_customer uuid, p_item text, p_except text)
RETURNS bigint LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT i.quantity_milliunits
    + COALESCE((SELECT SUM(a.delta_milliunits) FROM public.salesman_adjustments a
        WHERE a.customer_id = i.customer_id AND a.item_id = i.id), 0)::bigint
    - COALESCE((SELECT SUM(s.quantity_milliunits) FROM public.salesman_sales s
        WHERE s.customer_id = i.customer_id AND s.item_id = i.id
          AND s.cancelled_at IS NULL AND s.id IS DISTINCT FROM p_except), 0)::bigint
  FROM public.salesman_items i WHERE i.customer_id = p_customer AND i.id = p_item;
$$;

-- Activity log, same words as the tablet. Never a bought price.
CREATE FUNCTION public.pos_salesman_log(
  p_customer uuid, p_actor text, p_action text, p_details text)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  INSERT INTO public.pos_audit_logs (id, customer_id, user_id, action, details, created_at)
  VALUES (gen_random_uuid()::text, p_customer, p_actor, p_action, p_details, now());
$$;

CREATE FUNCTION public.pos_salesman_log_sale(
  p_customer uuid, p_actor text, p_action text, p_verb text, p_sale text)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  SELECT public.pos_salesman_log(p_customer, p_actor, p_action,
    p_verb || ' S-' || lpad(s.sale_no::text, GREATEST(5, length(s.sale_no::text)), '0')
      || ' for ' || c.name || ': ' || public.pos_salesman_qty(s.quantity_milliunits)
      || ' ' || i.unit || ' of ' || i.name
      || CASE WHEN p_action IN ('SALESMAN_SALE_ADDED', 'SALESMAN_SALE_EDITED')
           THEN ', total ' || public.pos_format_br(public.pos_salesman_amount(
             s.quantity_milliunits, s.unit_price_minor_units))
           ELSE '' END || '.')
  FROM public.salesman_sales s
  JOIN public.salesman_items i ON i.customer_id = s.customer_id AND i.id = s.item_id
  JOIN public.salesman_customers c
    ON c.customer_id = s.customer_id AND c.id = s.salesman_customer_id
  WHERE s.customer_id = p_customer AND s.id = p_sale;
$$;

CREATE FUNCTION public.pos_salesman_log_item(
  p_customer uuid, p_actor text, p_new boolean, p_item text)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  SELECT public.pos_salesman_log(p_customer, p_actor,
    CASE WHEN p_new THEN 'SALESMAN_ITEM_ADDED' ELSE 'SALESMAN_ITEM_EDITED' END,
    CASE WHEN p_new THEN 'Added ' ELSE 'Edited ' END || i.name || ': '
      || public.pos_salesman_qty(i.quantity_milliunits) || ' ' || i.unit || ' at '
      || public.pos_format_br(i.selling_price_minor_units) || '.')
  FROM public.salesman_items i WHERE i.customer_id = p_customer AND i.id = p_item;
$$;

CREATE FUNCTION public.pos_salesman_log_adjustment(
  p_customer uuid, p_actor text, p_item text, p_delta bigint, p_reason text)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  SELECT public.pos_salesman_log(p_customer, p_actor, 'SALESMAN_ITEM_ADJUSTED',
    CASE WHEN p_delta > 0 THEN 'Added ' ELSE 'Took off ' END
      || public.pos_salesman_qty(abs(p_delta)) || ' ' || i.unit || ' of '
      || i.name || '. Reason: ' || p_reason)
  FROM public.salesman_items i WHERE i.customer_id = p_customer AND i.id = p_item;
$$;

CREATE FUNCTION public.pos_salesman_require_owner(p_customer uuid, p_actor text)
RETURNS void LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF NOT public.pos_bulk_order_is_owner(p_customer, p_actor) THEN
    RAISE EXCEPTION 'Only the owner can do this.' USING ERRCODE = 'insufficient_privilege';
  END IF;
END;
$$;

-- === Reads ===
CREATE FUNCTION public.pos_salesman_sales_json(p_customer uuid, p_to_give boolean)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT COALESCE(jsonb_agg(
      to_jsonb(s) - 'salesman_customer_id' - 'received_at' || jsonb_build_object(
        'customer_id', s.salesman_customer_id, 'item_name', i.name, 'unit', i.unit, 'customer_name', c.name,
        'created_by_name', u.username)
      ORDER BY CASE WHEN p_to_give THEN s.released_at END, s.created_at DESC),
    '[]'::jsonb)
  FROM public.salesman_sales s
  JOIN public.salesman_items i ON i.customer_id = s.customer_id AND i.id = s.item_id
  JOIN public.salesman_customers c
    ON c.customer_id = s.customer_id AND c.id = s.salesman_customer_id
  LEFT JOIN public.pos_users u ON u.customer_id = s.customer_id AND u.id = s.created_by
  WHERE s.customer_id = p_customer
    AND (NOT p_to_give OR (s.released_at IS NOT NULL AND s.given_at IS NULL
      AND s.cancelled_at IS NULL));
$$;

-- shortcut: the whole Salesman history in one answer, page the archived sales
-- once a shop has tens of thousands of them.
CREATE FUNCTION public.pos_salesman_book(p_customer uuid, p_actor text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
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
    'payments', COALESCE((SELECT jsonb_agg(to_jsonb(p) - 'customer_id' ORDER BY p.created_at)
      FROM public.salesman_payments p WHERE p.customer_id = p_customer), '[]'::jsonb),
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

CREATE FUNCTION public.pos_salesman_to_give(p_customer uuid, p_actor text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  PERFORM public.pos_require_any_feature(p_customer, p_actor,
    ARRAY['warehouse', 'warehouse_fill', 'bulk_orders_take']);
  RETURN jsonb_build_object('sales', public.pos_salesman_sales_json(p_customer, true));
END;
$$;

-- === Web writes ===
-- p_actor comes from the verified session. Ids are made by the browser, so a
-- repeated request changes nothing. The rules are those of
-- SqfliteSalesmanRepository.
CREATE FUNCTION public.pos_salesman_write(
  p_customer uuid, p_actor text, p_action text, p_body jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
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
  i public.salesman_items%ROWTYPE;
  s public.salesman_sales%ROWTYPE;
BEGIN
  IF p_action = 'create_salesman_sale' THEN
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
    IF s.cancelled_at IS NOT NULL THEN RAISE EXCEPTION 'This sale is cancelled.'; END IF;
    IF s.archived_at IS NOT NULL THEN RAISE EXCEPTION 'This sale is in history.'; END IF;
    IF s.given_at IS NOT NULL AND p_action IN
        ('edit_salesman_sale', 'give_salesman_sale', 'cancel_salesman_sale') THEN
      RAISE EXCEPTION 'The goods are already given.';
    END IF;
  END IF;
  SELECT COALESCE(SUM(amount_minor_units), 0) INTO v_paid FROM public.salesman_payments
  WHERE customer_id = p_customer AND sale_id = v_id;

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

  ELSIF p_action = 'archive_salesman_sale' THEN
    IF s.given_at IS NULL THEN RAISE EXCEPTION 'The goods are not given yet.'; END IF;
    IF v_paid < public.pos_salesman_amount(s.quantity_milliunits, s.unit_price_minor_units) THEN
      RAISE EXCEPTION 'This sale is not fully paid.';
    END IF;
    UPDATE public.salesman_sales SET archived_at = now(), archived_by = p_actor,
      updated_at = now() WHERE customer_id = p_customer AND id = v_id;
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_SALE_ARCHIVED', 'Sent to history', v_id);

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
      (customer_id, id, sale_id, method, amount_minor_units, created_by, created_at)
    SELECT p_customer, v_payment || ':' || m.method, v_id, m.method, m.amount, p_actor, now()
    FROM (VALUES ('CASH', v_cash), ('BANK', v_bank)) AS m(method, amount)
    WHERE m.amount > 0;
    PERFORM public.pos_salesman_log(p_customer, p_actor, 'SALESMAN_SALE_PAID',
      'Paid ' || public.pos_format_br(v_cash + v_bank) || ' on S-'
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

-- === Device sync ===
-- Applies one staged row for p_actor (resolved from the actor grant, never
-- from the payload). Returns NULL when applied, 'DEFERRED: ...' to wait for a
-- parent, or 'REFUSED: ...' when the server's copy stays and the device must
-- take it back on its next pull.
-- Stock and "paid above total" never refuse a synced row: two devices sold
-- the same goods while offline, and both sales are real.
CREATE FUNCTION public.pos_salesman_sync_row(
  p_customer uuid, p_actor text, p_type text, p_id text, p_payload jsonb)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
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
BEGIN
  IF r IS NULL OR jsonb_typeof(r) <> 'object' OR r->>'id' IS DISTINCT FROM p_id THEN
    RAISE EXCEPTION 'The Salesman record is incomplete.';
  END IF;
  IF p_type NOT IN ('salesman_customer', 'salesman_sale') AND NOT v_owner THEN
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
    INSERT INTO public.salesman_payments
      (customer_id, id, sale_id, method, amount_minor_units, created_by, created_at)
    VALUES (p_customer, p_id, s.id, r->>'method', (r->>'amount_minor_units')::bigint,
      v_creator, v_made)
    ON CONFLICT (customer_id, id) DO NOTHING;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    IF v_rows > 0 THEN
      PERFORM public.pos_salesman_log(p_customer, p_actor, 'SALESMAN_SALE_PAID',
        'Paid ' || public.pos_format_br((r->>'amount_minor_units')::bigint) || ' on S-'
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

  IF v_owner THEN
    IF s.released_at IS NULL AND r->>'released_at' IS NOT NULL THEN
      n.released_at := (r->>'released_at')::timestamptz;
      n.released_by := p_actor;
      PERFORM public.pos_salesman_log_sale(
        p_customer, p_actor, 'SALESMAN_SALE_RELEASED', 'Released', p_id);
    END IF;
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
    IF s.archived_at IS NULL AND r->>'archived_at' IS NOT NULL THEN
      n.archived_at := (r->>'archived_at')::timestamptz;
      n.archived_by := p_actor;
      PERFORM public.pos_salesman_log_sale(
        p_customer, p_actor, 'SALESMAN_SALE_ARCHIVED', 'Sent to history', p_id);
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
    archived_at = n.archived_at, archived_by = n.archived_by,
    updated_at = GREATEST(updated_at, v_at)
  WHERE customer_id = p_customer AND id = p_id;
  IF v_step = 'edit' THEN
    PERFORM public.pos_salesman_log_sale(
      p_customer, p_actor, 'SALESMAN_SALE_EDITED', 'Edited', p_id);
  END IF;
  RETURN NULL;
END;
$$;

-- The staged Salesman rows of a push. Adds its counts to p_result, the answer
-- of pos_sync_apply_inventory_base, which leaves these rows alone.
CREATE FUNCTION public.pos_salesman_sync_apply(
  p_customer uuid, p_limit integer, p_device_fingerprint text, p_result jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  rec record;
  v_actor text;
  v_answer text;
  applied integer := 0;
  rejected integer := 0;
  deferred integer := 0;
  retryable integer := 0;
  v_count integer;
BEGIN
  FOR rec IN
    SELECT entity_type, entity_id, operation, device_id, payload, actor_grant_hash
    FROM public.sync_mirror
    WHERE customer_id = p_customer AND apply_status = 'PENDING'
      AND entity_type LIKE 'salesman\_%'
    ORDER BY CASE entity_type
        WHEN 'salesman_item' THEN 0
        WHEN 'salesman_customer' THEN 0
        WHEN 'salesman_sale' THEN 2
        WHEN 'salesman_payment' THEN 3
        ELSE 1
      END, received_at, entity_id
    LIMIT COALESCE(NULLIF(p_limit, 0), 200)
    FOR UPDATE SKIP LOCKED
  LOOP
    BEGIN
      v_actor := NULL;
      v_answer := NULL;
      IF p_device_fingerprint IS NULL OR btrim(p_device_fingerprint) = ''
         OR rec.device_id IS DISTINCT FROM p_device_fingerprint THEN
        v_answer := 'ACTOR_AUTH_REQUIRED: device identity is not the licensed device.';
      ELSE
        SELECT g.user_id INTO v_actor FROM public.pos_resolve_actor_grant(
          p_customer, rec.actor_grant_hash, p_device_fingerprint) g;
        IF v_actor IS NULL THEN
          v_answer := 'ACTOR_AUTH_REQUIRED: actor grant is missing, expired, revoked, or invalid.';
        END IF;
      END IF;
      IF v_answer IS NULL THEN
        IF upper(rec.operation) = 'DELETE' THEN
          RAISE EXCEPTION 'A device cannot delete a cloud record.';
        END IF;
        IF public.pos_is_demo(p_customer, v_actor) THEN
          UPDATE public.sync_mirror SET apply_status = 'APPLIED', applied_at = now(),
            apply_error = 'Training-account data stays on the till that made it.'
          WHERE customer_id = p_customer AND entity_type = rec.entity_type
            AND entity_id = rec.entity_id;
          CONTINUE;
        END IF;
        v_answer := public.pos_salesman_sync_row(
          p_customer, v_actor, rec.entity_type, rec.entity_id, rec.payload);
      END IF;
      IF v_answer LIKE 'REFUSED: %' THEN
        rejected := rejected + 1;
      ELSIF v_answer IS NOT NULL THEN
        deferred := deferred + 1;
      ELSE
        applied := applied + 1;
      END IF;
      UPDATE public.sync_mirror SET
        apply_status = CASE WHEN v_answer IS NULL THEN 'APPLIED'
          WHEN v_answer LIKE 'REFUSED: %' THEN 'REJECTED' ELSE 'PENDING' END,
        apply_error = regexp_replace(v_answer, '^REFUSED: ', ''),
        applied_at = CASE WHEN v_answer IS NULL OR v_answer LIKE 'REFUSED: %' THEN now() END,
        received_at = CASE WHEN v_answer IS NULL THEN received_at ELSE now() END
      WHERE customer_id = p_customer AND entity_type = rec.entity_type
        AND entity_id = rec.entity_id;
    EXCEPTION WHEN OTHERS THEN
      IF public.pos_sync_error_retryable(SQLSTATE) THEN
        retryable := retryable + 1;
        UPDATE public.sync_mirror SET apply_error = 'RETRYABLE: ' || SQLERRM,
          applied_at = NULL, received_at = now()
        WHERE customer_id = p_customer AND entity_type = rec.entity_type
          AND entity_id = rec.entity_id;
      ELSE
        rejected := rejected + 1;
        UPDATE public.sync_mirror SET apply_status = 'REJECTED', applied_at = now(),
          apply_error = SQLERRM
        WHERE customer_id = p_customer AND entity_type = rec.entity_type
          AND entity_id = rec.entity_id;
      END IF;
    END;
  END LOOP;
  SELECT count(*) INTO v_count FROM public.sync_mirror
  WHERE customer_id = p_customer AND apply_status = 'PENDING';
  RETURN p_result || jsonb_build_object(
    'applied', (p_result->>'applied')::integer + applied,
    'rejected', (p_result->>'rejected')::integer + rejected,
    'deferred', (p_result->>'deferred')::integer + deferred,
    'retryable', COALESCE((p_result->>'retryable')::integer, 0) + retryable,
    'pending', v_count);
END;
$$;

-- Two one-line changes in the newest bodies of the sync functions, made in
-- place instead of repeating their 2,200 lines. Each must match exactly once.
DO $$
DECLARE
  v_def text;
  v_old text;
BEGIN
  v_def := replace(pg_get_functiondef(
    'public.pos_sync_apply_inventory_base(uuid, integer, text)'::regprocedure), E'\r', '');
  v_old := E'AND apply_status = ''PENDING''\n    -- Parents before children, whatever order they arrived in.';
  IF (length(v_def) - length(replace(v_def, v_old, ''))) <> length(v_old) THEN
    RAISE EXCEPTION 'pos_sync_apply_inventory_base does not look as expected';
  END IF;
  EXECUTE replace(v_def, v_old,
    E'AND apply_status = ''PENDING''\n      AND entity_type NOT LIKE ''salesman\\_%''\n    -- Parents before children, whatever order they arrived in.');

  v_def := replace(pg_get_functiondef(
    'public.pos_sync_apply(uuid, integer, text)'::regprocedure), E'\r', '');
  v_old := E'v_result := public.pos_sync_apply_inventory_base(\n    p_customer, p_limit, p_device_fingerprint);';
  IF (length(v_def) - length(replace(v_def, v_old, ''))) <> length(v_old) THEN
    RAISE EXCEPTION 'pos_sync_apply does not look as expected';
  END IF;
  EXECUTE replace(v_def, v_old, v_old
    || E'\n  v_result := public.pos_salesman_sync_apply(\n    p_customer, p_limit, p_device_fingerprint, v_result);');
END;
$$;

DO $$
DECLARE
  f regprocedure;
BEGIN
  FOR f IN SELECT p.oid::regprocedure FROM pg_proc p
    WHERE p.pronamespace = 'public'::regnamespace
      AND (p.proname LIKE 'pos\_salesman\_%' OR p.proname = 'pos_assign_salesman_sale_no')
  LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, "anon", "authenticated"', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO "service_role", "postgres"', f);
  END LOOP;
END;
$$;

-- ---------------------------------------------------------------------------
-- One question instead of 46: which pulled tables have rows past the device's
-- cursors? Table and key names come from the Edge Function's own list, never
-- from the caller, and are quoted all the same.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.pos_sync_changed(p_customer uuid, p_pages jsonb)
RETURNS text[]
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog
AS $$
DECLARE
  v_page jsonb;
  v_after text;
  v_found boolean;
  v_changed text[] := '{}';
BEGIN
  FOR v_page IN SELECT value FROM jsonb_array_elements(p_pages) LOOP
    v_after := CASE
      WHEN v_page->>'seq' IS NOT NULL THEN
        format('status = ''APPLIED'' AND cloud_seq > %L', v_page->>'seq')
      WHEN v_page->>'at' IS NULL THEN 'true'
      WHEN v_page->'keys' IS NULL THEN format('received_at >= %L', v_page->>'at')
      ELSE format('(received_at, %s) > (%L, %s)',
        (SELECT string_agg(format('%I', k), ', ' ORDER BY n)
           FROM jsonb_array_elements_text(v_page->'keys') WITH ORDINALITY x(k, n)),
        v_page->>'at',
        (SELECT string_agg(format('%L', v), ', ' ORDER BY n)
           FROM jsonb_array_elements_text(v_page->'values') WITH ORDINALITY x(v, n)))
    END;
    EXECUTE format('SELECT EXISTS (SELECT 1 FROM public.%I WHERE customer_id = %L AND %s)',
      v_page->>'from', p_customer, v_after) INTO v_found;
    IF v_found THEN
      v_changed := v_changed || (v_page->>'table');
    END IF;
  END LOOP;
  RETURN v_changed;
END;
$$;
REVOKE ALL ON FUNCTION public.pos_sync_changed(uuid, jsonb) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_sync_changed(uuid, jsonb) TO "service_role", "postgres";

-- ---------------------------------------------------------------------------
-- The browser's Inventory list, product photos and stock setting asked for
-- pos_products.deleted_at, a column that never existed: every call failed.
-- Items are switched off with is_active, which the callers show themselves.
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  f regprocedure;
  v_def text;
BEGIN
  FOR f IN SELECT p.oid::regprocedure FROM pg_proc p
    WHERE p.pronamespace = 'public'::regnamespace
      AND p.proname IN ('pos_list_inventory_page', 'pos_replace_product_images', 'pos_set_inventory_on_hand')
  LOOP
    v_def := pg_get_functiondef(f);
    EXECUTE regexp_replace(v_def, '\s+AND p\.deleted_at IS NULL', '', 'g');
  END LOOP;
END;
$$;

-- ---------------------------------------------------------------------------
-- Voided sale: the void puts the stock back by itself, so the warehouse gets
-- no "Return: ..." list any more (client, 2026-12-25; replaces the list added
-- by 20270109). Return lists still waiting are taken away on every device.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.pos_cancel_sale_picklists(
  p_customer uuid,
  p_sale_id  text,
  p_user     text
)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
AS $$
  UPDATE public.picklist_items pi
  SET deleted_at = now(), updated_at = now()
  FROM public.picklists pl
  WHERE pl.customer_id = p_customer AND pl.sale_id = p_sale_id
    AND pl.deleted_at IS NULL AND pl.status <> 'COMPLETED'
    AND pi.customer_id = p_customer AND pi.picklist_id = pl.id
    AND pi.deleted_at IS NULL;
  UPDATE public.picklists
  SET deleted_at = now(), updated_at = now()
  WHERE customer_id = p_customer AND sale_id = p_sale_id
    AND deleted_at IS NULL AND status <> 'COMPLETED';
$$;

UPDATE public.picklist_items SET deleted_at = now(), updated_at = now()
WHERE deleted_at IS NULL AND (customer_id, picklist_id) IN (
  SELECT customer_id, id FROM public.picklists
  WHERE id LIKE 'return:%' AND status <> 'COMPLETED' AND deleted_at IS NULL);
UPDATE public.picklists SET deleted_at = now(), updated_at = now()
WHERE id LIKE 'return:%' AND status <> 'COMPLETED' AND deleted_at IS NULL;

-- ---------------------------------------------------------------------------
-- An edit or a return changes what the warehouse still has to give out for
-- that sale (_fitWarehouseListToSale on the device). The cashier who made the
-- edit may hold only "pos", so that person may update the lists of the sales
-- they edited themselves, and no other list.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.pos_edited_the_sale_of_list(
  p_customer uuid, p_user text, p_list text, p_sale text)
RETURNS boolean
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.sale_revisions r
    WHERE r.customer_id = p_customer AND r.edited_by = p_user
      AND r.sale_id = COALESCE(
        (SELECT COALESCE(l.sale_id, '') FROM public.picklists l
         WHERE l.customer_id = p_customer AND l.id = p_list), p_sale)
      AND (p_sale IS NULL OR r.sale_id = p_sale));
$$;
REVOKE ALL ON FUNCTION public.pos_edited_the_sale_of_list(uuid, text, text, text) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_edited_the_sale_of_list(uuid, text, text, text) TO "service_role", "postgres";

DO $$
DECLARE
  v_def text;
  v_old text;
BEGIN
  v_def := replace(pg_get_functiondef(
    'public.pos_sync_apply_inventory_base(uuid, integer, text)'::regprocedure), E'\r', '');
  v_old := E'p_customer, v_actor_id, ARRAY[''warehouse'', ''warehouse_fill'']) THEN\n          IF NOT public.pos_user_has_feature(p_customer, v_actor_id, ''pos'')';
  IF (length(v_def) - length(replace(v_def, v_old, ''))) <> length(v_old) THEN
    RAISE EXCEPTION 'pos_sync_apply_inventory_base: the picklist check is not as expected';
  END IF;
  v_def := replace(v_def, v_old, replace(v_old, ' THEN',
    E'\n           AND NOT public.pos_edited_the_sale_of_list(\n             p_customer, v_actor_id, rec.entity_id, NULLIF(pk->>''sale_id'', '''')) THEN'));
  v_old := E'p_customer, v_actor_id, ARRAY[''warehouse'', ''warehouse_fill''])\n           AND (\n             NOT EXISTS (';
  IF (length(v_def) - length(replace(v_def, v_old, ''))) <> length(v_old) THEN
    RAISE EXCEPTION 'pos_sync_apply_inventory_base: the picklist item check is not as expected';
  END IF;
  EXECUTE replace(v_def, v_old, replace(v_old, E'\n           AND (',
    E'\n           AND NOT public.pos_edited_the_sale_of_list(\n             p_customer, v_actor_id, pl_row, NULL)\n           AND ('));
END;
$$;

-- ---------------------------------------------------------------------------
-- Keeps the database small (free plan: 500 MB). sync_mirror holds a second
-- copy of every synced row, which nothing reads once it is applied; a device
-- that sends one again after two months gets the same answer, because every
-- apply step knows its own ids. A finished or deleted warehouse list says
-- nothing the sale does not. Sales, money and stock are never removed.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.pos_tidy(p_customer uuid)
RETURNS void
LANGUAGE sql
SET search_path = ''
AS $$
  DELETE FROM public.sync_mirror
  WHERE customer_id = p_customer AND apply_status = 'APPLIED'
    AND received_at < now() - interval '60 days';
  DELETE FROM public.picklists
  WHERE customer_id = p_customer AND updated_at < now() - interval '90 days'
    AND (status = 'COMPLETED' OR deleted_at IS NOT NULL);
  DELETE FROM public.rate_limit_buckets
  WHERE updated_at < now() - interval '2 days';
$$;
REVOKE ALL ON FUNCTION public.pos_tidy(uuid) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_tidy(uuid) TO "service_role", "postgres";

-- A sale has no stock operation, so its movements need no entry here.
DROP INDEX IF EXISTS public.stock_movements_operation;
CREATE INDEX stock_movements_operation
  ON public.stock_movements (customer_id, operation_id)
  WHERE operation_id IS NOT NULL;
