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

-- ---------------------------------------------------------------------------
-- A purchase keeps the workers' price the shop saw while buying. The server
-- looked up today's price instead, so the workers' pay of an offline purchase
-- was one number on the till and another everywhere else.
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_def text;
  v_old text := E'THEN COALESCE((\n                SELECT (pp.workers_price_minor_units';
BEGIN
  v_def := replace(pg_get_functiondef(
    'public.pos_apply_direct_purchase(uuid, text, jsonb, text)'::regprocedure), E'\r', '');
  IF (length(v_def) - length(replace(v_def, v_old, ''))) <> length(v_old) THEN
    RAISE EXCEPTION 'pos_apply_direct_purchase is not as expected';
  END IF;
  EXECUTE replace(v_def, v_old,
    E'THEN COALESCE((l.value->>''workers_price_minor_units'')::bigint, (\n                SELECT (pp.workers_price_minor_units');
END;
$$;

-- ===========================================================================
-- Found by a busy shop of 10 devices (2026-12-25)
-- ===========================================================================

-- A later change of these rows never reached a device that already had them:
-- only the first version was sent, because nothing moved received_at.
CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.bulk_orders
  FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();
CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.bulk_order_lines
  FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();
CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.shop_profile
  FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();
CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.direct_purchase_lines
  FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();
CREATE TRIGGER touch_received_at BEFORE UPDATE ON public.inventory_sync_conflicts
  FOR EACH ROW EXECUTE FUNCTION public.pos_touch_received_at();

-- The answer to a change is the cloud's own row, sent again: a refused change,
-- or one older than what the cloud has, otherwise stays on its device forever.
CREATE FUNCTION public.pos_send_again()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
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
    WHEN 'stock_operation' THEN 'stock_operations'
    WHEN 'store_inventory' THEN 'store_inventory'
  END;
  v_sale text;
BEGIN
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
  ELSIF NEW.entity_type = 'purchase_edit' AND NEW.apply_status = 'REJECTED' THEN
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
  ELSIF NEW.entity_type IN ('sale_edit', 'sale_pickup', 'picklist_item')
      AND NEW.apply_status = 'REJECTED' THEN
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
$$;
CREATE TRIGGER send_again AFTER UPDATE ON public.sync_mirror
  FOR EACH ROW WHEN (NEW.apply_status <> 'PENDING' AND OLD.apply_status = 'PENDING')
  EXECUTE FUNCTION public.pos_send_again();

-- Goods sold on credit, or a faktur, for a customer someone removed meanwhile:
-- the goods are gone and the money is owed, so the customer comes back.
CREATE FUNCTION public.pos_bring_customer_back()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_id text := CASE TG_TABLE_NAME WHEN 'sales' THEN to_jsonb(NEW)->>'credit_customer_id'
    ELSE to_jsonb(NEW)->>'pos_customer_id' END;
BEGIN
  UPDATE public.pos_customers SET deleted_at = NULL, updated_at = now()
  WHERE customer_id = NEW.customer_id AND id = v_id AND deleted_at IS NOT NULL;
  IF TG_TABLE_NAME = 'bulk_orders' THEN
    UPDATE public.bulk_customers SET deleted_at = NULL, updated_at = now()
    WHERE customer_id = NEW.customer_id AND pos_customer_id = v_id AND deleted_at IS NOT NULL;
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER bring_customer_back AFTER INSERT ON public.sales
  FOR EACH ROW EXECUTE FUNCTION public.pos_bring_customer_back();
CREATE TRIGGER bring_customer_back AFTER INSERT ON public.bulk_orders
  FOR EACH ROW EXECUTE FUNCTION public.pos_bring_customer_back();

-- Voiding a cash in or out on a till never reached the cloud: the movement had
-- been sent before, and a second copy of it was ignored. It now travels as a
-- record of its own (entity cash_void); the grant says who decided.
CREATE FUNCTION public.pos_cash_void_sync(
  p_customer uuid, p_actor text, p_id text, p_payload jsonb)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v jsonb := p_payload->'cash_void';
  v_want text := upper(COALESCE(p_payload->'cash_void'->>'void_status', ''));
  v_now text;
BEGIN
  IF v_want NOT IN ('PENDING', 'APPROVED', 'REJECTED') OR COALESCE(btrim(v->>'void_reason'), '') = '' THEN
    RAISE EXCEPTION 'The cash void is incomplete.';
  END IF;
  PERFORM public.pos_require_feature(p_customer, p_actor, 'register');
  SELECT COALESCE(void_status, '') INTO v_now FROM public.cash_movements
  WHERE customer_id = p_customer AND id = p_id FOR UPDATE;
  IF NOT FOUND THEN RETURN 'DEFERRED: the cash movement has not landed yet.'; END IF;
  IF v_now = 'APPROVED' OR v_now = v_want THEN RETURN NULL; END IF;
  IF v_now <> 'PENDING' THEN
    UPDATE public.cash_movements SET void_status = 'PENDING',
      void_reason = btrim(v->>'void_reason'),
      void_requested_by = COALESCE((SELECT id FROM public.pos_users
        WHERE customer_id = p_customer AND id = v->>'void_requested_by'), p_actor),
      void_requested_at = COALESCE(public.pos_clamp_business_time(v->>'void_requested_at'), now()),
      voided_by = NULL, voided_at = NULL
    WHERE customer_id = p_customer AND id = p_id;
  END IF;
  IF v_want = 'APPROVED' THEN
    PERFORM public.pos_cash_movement_void_approve(p_customer, p_actor, p_id);
  ELSIF v_want = 'REJECTED' THEN
    PERFORM public.pos_cash_movement_void_reject(p_customer, p_actor, p_id);
  END IF;
  RETURN NULL;
END;
$$;

-- Two people without a connection change the same faktur. Each device sends
-- the faktur as it had it from the cloud (base_order, base_lines) beside its
-- own version, so only what that person changed is taken: one releases it, the
-- other lowers an amount, and both stay. Amounts add up, because the goods
-- were already moved by the same differences. change_ids remembers the last
-- changes, so one that is sent twice counts once.
ALTER TABLE public.bulk_orders ADD COLUMN change_ids text[] NOT NULL DEFAULT '{}';
CREATE FUNCTION public.pos_faktur_merge(p_customer uuid, p_payload jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_new jsonb := p_payload->'bulk_order';
  v_base jsonb := p_payload->'base_order';
  v_cur jsonb;
  v_line jsonb;
  v_was jsonb;
  v_is jsonb;
  v_lines jsonb := '[]'::jsonb;
  v_ids text[] := '{}';
  k text;
BEGIN
  IF NOT p_payload ? 'base_order' THEN RETURN p_payload; END IF;
  SELECT to_jsonb(o) - 'customer_id' || jsonb_build_object('customer_id', o.pos_customer_id)
    INTO v_cur FROM public.bulk_orders o
  WHERE o.customer_id = p_customer AND o.id = v_new->>'id' FOR UPDATE;
  IF NOT FOUND THEN RETURN p_payload; END IF;
  -- The first version, sent again: the cloud has it and knows more.
  IF jsonb_typeof(v_base) <> 'object'
     OR v_cur->'change_ids' ? (p_payload->>'change_id') THEN RETURN NULL; END IF;

  FOREACH k IN ARRAY ARRAY['customer_id', 'store_id', 'note', 'status',
    'front_balance_minor_units', 'discount_on', 'checked_at', 'checked_by',
    'released_at', 'released_by', 'paid_step_at', 'paid_step_by',
    'cancelled_at', 'cancelled_by', 'archived_at', 'archived_by',
    'rest_moved_at', 'rest_moved_by'] LOOP
    IF v_new->k IS NOT DISTINCT FROM v_base->k THEN
      v_new := v_new || jsonb_build_object(k, v_cur->k);
    END IF;
  END LOOP;

  FOR v_line IN SELECT value FROM jsonb_array_elements(p_payload->'lines') LOOP
    v_ids := v_ids || (v_line->>'id');
    SELECT to_jsonb(l) INTO v_is FROM public.bulk_order_lines l
    WHERE l.customer_id = p_customer AND l.id = v_line->>'id';
    IF FOUND THEN
      SELECT value INTO v_was FROM jsonb_array_elements(p_payload->'base_lines')
      WHERE value->>'id' = v_line->>'id';
      v_was := COALESCE(v_was, v_line);
      FOREACH k IN ARRAY ARRAY['line_no', 'product_id', 'product_name_snapshot',
        'unit_label', 'unit_factor_milliunits', 'list_price_minor_units',
        'unit_price_minor_units', 'workers_price_minor_units', 'deleted_at'] LOOP
        IF v_line->k IS NOT DISTINCT FROM v_was->k THEN
          v_line := v_line || jsonb_build_object(k, v_is->k);
        END IF;
      END LOOP;
      v_line := v_line || jsonb_build_object(
        'cancelled_milliunits', GREATEST((v_is->>'cancelled_milliunits')::bigint
          + (v_line->>'cancelled_milliunits')::bigint - (v_was->>'cancelled_milliunits')::bigint, 0),
        'quantity_milliunits', (v_is->>'quantity_milliunits')::bigint
          + (v_line->>'quantity_milliunits')::bigint - (v_was->>'quantity_milliunits')::bigint);
      v_line := v_line || jsonb_build_object('quantity_milliunits', GREATEST(
        (v_line->>'quantity_milliunits')::bigint, (v_line->>'cancelled_milliunits')::bigint, 1));
    END IF;
    v_lines := v_lines || jsonb_build_array(v_line);
  END LOOP;
  -- Goods another device added.
  SELECT v_lines || COALESCE(jsonb_agg(to_jsonb(l)), '[]'::jsonb) INTO v_lines
  FROM public.bulk_order_lines l
  WHERE l.customer_id = p_customer AND l.order_id = v_new->>'id' AND NOT l.id = ANY(v_ids);

  RETURN p_payload || jsonb_build_object('lines', v_lines, 'bulk_order', v_new
    || jsonb_build_object('updated_at', GREATEST(now(), (v_new->>'updated_at')::timestamptz)));
END;
$$;

CREATE FUNCTION public.pos_faktur_sync(p_customer uuid, p_actor text, p_payload jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_merged jsonb := public.pos_faktur_merge(p_customer, p_payload);
BEGIN
  IF v_merged IS NULL THEN RETURN; END IF;
  PERFORM public.pos_bulk_order_save_core(p_customer, p_actor, v_merged, true);
  IF p_payload->>'change_id' IS NOT NULL THEN
    UPDATE public.bulk_orders
    SET change_ids = (ARRAY[p_payload->>'change_id'] || change_ids)[1:50]
    WHERE customer_id = p_customer AND id = p_payload->'bulk_order'->>'id';
  END IF;
END;
$$;

-- Each device moved the goods by the difference it saw. When two of them
-- cancelled the same goods, those came back twice: put the stock right.
CREATE FUNCTION public.pos_faktur_settle(p_customer uuid, p_actor text, p_order_id text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_out jsonb;
BEGIN
  SELECT COALESCE(jsonb_object_agg(r.product_id, r.qty), '{}'::jsonb) INTO v_out
  FROM (
    SELECT m.product_id, SUM(CASE m.kind WHEN 'ADJUSTMENT_OUT' THEN m.quantity_milliunits
        ELSE -m.quantity_milliunits END)::bigint AS qty
    FROM public.stock_operations o
    JOIN public.stock_movements m ON m.customer_id = o.customer_id AND m.operation_id = o.id
    WHERE o.customer_id = p_customer AND o.source_kind = 'BULK_ORDER_RESERVE'
      AND o.source_id = p_order_id AND m.status <> 'REJECTED'
    GROUP BY m.product_id
  ) r;
  -- Sold on two devices at once, there can be less than the faktur says. It
  -- takes what there is; the rest follows when goods come in.
  SELECT v_out || COALESCE(jsonb_object_agg(l.key, l.value::bigint - si.on_hand_milliunits), '{}'::jsonb)
    INTO v_out
  FROM jsonb_each_text(public.pos_bulk_order_reserved(p_customer, p_order_id)) l
  JOIN public.bulk_orders bo ON bo.customer_id = p_customer AND bo.id = p_order_id
  JOIN public.store_inventory si ON si.customer_id = p_customer AND si.store_id = bo.store_id
    AND si.product_id = l.key AND si.deleted_at IS NULL
  WHERE l.value::bigint - COALESCE((v_out->>l.key)::bigint, 0) > si.on_hand_milliunits;
  PERFORM public.pos_bulk_order_reserve_web(p_customer, p_actor, p_order_id, v_out);
EXCEPTION WHEN raise_exception THEN
  -- The store is gone, or the like. The next change of this faktur tries again.
  NULL;
END;
$$;

-- Goods came in: first what a faktur is still short of. Only one whose goods
-- were refused once can be short.
CREATE FUNCTION public.pos_settle_short_fakturs()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  PERFORM public.pos_faktur_settle(NEW.customer_id, bo.created_by, bo.id)
  FROM public.bulk_orders bo
  WHERE bo.customer_id = NEW.customer_id AND bo.store_id = NEW.store_id
    AND bo.id IN (SELECT m.payload->>'order_id' FROM public.sync_mirror m
      WHERE m.customer_id = NEW.customer_id AND m.entity_type = 'bulk_order_reserve'
        AND m.apply_status = 'REJECTED')
    AND EXISTS (SELECT 1 FROM public.bulk_order_lines l
      WHERE l.customer_id = NEW.customer_id AND l.order_id = bo.id
        AND l.product_id = NEW.product_id);
  RETURN NULL;
END;
$$;
CREATE CONSTRAINT TRIGGER settle_short_fakturs AFTER UPDATE ON public.store_inventory
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW WHEN (NEW.on_hand_milliunits > OLD.on_hand_milliunits)
  EXECUTE FUNCTION public.pos_settle_short_fakturs();

-- An owner who voids a workers' pay payout in the browser gave the money back
-- to the drawer but not to the workers. Ask, then decide: one way for both.
CREATE OR REPLACE FUNCTION public.pos_cash_movement_void_request(
  p_customer uuid, p_actor text, p_movement_id text, p_reason text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF p_reason IS NULL OR btrim(p_reason) = '' THEN
    RAISE EXCEPTION 'A reason is required to void a cash movement.';
  END IF;
  UPDATE public.cash_movements
     SET void_status = 'PENDING', void_reason = p_reason,
         void_requested_by = p_actor, void_requested_at = now(),
         voided_by = NULL, voided_at = NULL
   WHERE customer_id = p_customer AND id = p_movement_id
     AND COALESCE(void_status, '') NOT IN ('PENDING', 'APPROVED');
  IF NOT FOUND THEN
    IF EXISTS (SELECT 1 FROM public.cash_movements
        WHERE customer_id = p_customer AND id = p_movement_id) THEN
      RAISE EXCEPTION 'This movement is already voided or waiting.';
    END IF;
    RAISE EXCEPTION 'That cash movement could not be found.';
  END IF;
  IF public.pos_bulk_order_is_owner(p_customer, p_actor) THEN
    PERFORM public.pos_cash_movement_void_approve(p_customer, p_actor, p_movement_id);
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.pos_send_again(), public.pos_settle_short_fakturs(), public.pos_bring_customer_back(),
  public.pos_cash_void_sync(uuid, text, text, jsonb), public.pos_faktur_merge(uuid, jsonb),
  public.pos_faktur_sync(uuid, text, jsonb), public.pos_faktur_settle(uuid, text, text)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_cash_void_sync(uuid, text, text, jsonb),
  public.pos_faktur_merge(uuid, jsonb),
  public.pos_faktur_sync(uuid, text, jsonb), public.pos_faktur_settle(uuid, text, text) TO "service_role", "postgres";

CREATE FUNCTION public.pos_refuse_with_sale_edit(p_customer uuid, p_payload jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF p_payload ? 'sale_edit_id' AND EXISTS (
    SELECT 1 FROM public.sync_mirror
    WHERE customer_id = p_customer AND entity_type = 'sale_edit'
      AND entity_id = p_payload->>'sale_edit_id' AND apply_status = 'REJECTED') THEN
    RAISE EXCEPTION 'The change of this sale was refused.';
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.pos_refuse_with_sale_edit(uuid, jsonb)
  FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_refuse_with_sale_edit(uuid, jsonb) TO "service_role", "postgres";

-- Goods waiting for a customer, given or cancelled on a till that did not know
-- yet that the sale was changed, voided or already served elsewhere. The first
-- one to arrive counts; the same goods are not given or paid back twice. One
-- cancellation of several lines is one act: all of it lands or nothing.
CREATE FUNCTION public.pos_pickup_sync_check(p_customer uuid, p_id text, p_payload jsonb)
RETURNS void LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  sp jsonb := p_payload->'sale_pickup';
  v_first text := p_payload->>'first_id';
  v_line jsonb;
BEGIN
  IF EXISTS (SELECT 1 FROM public.sale_pickups
      WHERE customer_id = p_customer AND id = p_id)
     OR v_first <> p_id AND EXISTS (SELECT 1 FROM public.sale_pickups
      WHERE customer_id = p_customer AND id = v_first) THEN RETURN; END IF;
  IF v_first <> p_id THEN
    RAISE EXCEPTION 'The cancellation of these goods was refused.';
  END IF;
  IF (SELECT status FROM public.sales
      WHERE customer_id = p_customer AND id = sp->>'sale_id') = 'VOIDED' THEN
    RAISE EXCEPTION 'This sale is voided.';
  END IF;
  FOR v_line IN SELECT * FROM jsonb_array_elements(
      COALESCE(p_payload->'lines', jsonb_build_array(sp))) LOOP
    IF (v_line->>'quantity_milliunits')::bigint > COALESCE((
      SELECT public.pos_billed_to_smallest(si.billing_quantity_milliunits, si.unit_factor_milliunits)
        - COALESCE((SELECT SUM(k.quantity_milliunits) FROM public.sale_pickups k
            WHERE k.customer_id = p_customer AND k.sale_item_id = si.id), 0)
      FROM public.sale_items si
      WHERE si.customer_id = p_customer AND si.id = v_line->>'sale_item_id'), 0) THEN
      RAISE EXCEPTION 'These goods are not waiting any more.';
    END IF;
  END LOOP;
END;
$$;

-- The goods of such a cancellation come back into the store with it, and only
-- with it: whoever may cancel waiting goods needs no right to the inventory.
CREATE FUNCTION public.pos_pickup_return_check(
  p_customer uuid, p_actor text, p_payload jsonb)
RETURNS void LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  so jsonb := p_payload->'stock_operation';
  v_sale text;
BEGIN
  PERFORM public.pos_require_feature(p_customer, p_actor, 'pickups');
  SELECT sale_id INTO v_sale FROM public.sale_pickups
  WHERE customer_id = p_customer AND id = so->>'source_id' AND kind = 'CANCEL';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'The cancellation of these goods was refused.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.stock_operations
      WHERE customer_id = p_customer AND source_kind = 'PICKUP_CANCEL'
        AND source_id = so->>'source_id' AND id <> so->>'id') THEN
    RAISE EXCEPTION 'These goods came back already.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(COALESCE(p_payload->'stock_movements', '[]'::jsonb)) AS m(value)
    WHERE upper(m.value->>'kind') IS DISTINCT FROM 'ADJUSTMENT_IN'
      OR (m.value->>'quantity_milliunits')::bigint > COALESCE((
        SELECT SUM(k.quantity_milliunits) FROM public.sale_pickups k
        JOIN public.sale_items si ON si.customer_id = k.customer_id AND si.id = k.sale_item_id
        WHERE k.customer_id = p_customer AND k.sale_id = v_sale AND k.kind = 'CANCEL'
          AND si.product_id = m.value->>'product_id'), 0)) THEN
    RAISE EXCEPTION 'The returned goods do not match the cancellation.';
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.pos_pickup_sync_check(uuid, text, jsonb),
  public.pos_pickup_return_check(uuid, text, jsonb) FROM PUBLIC, "anon", "authenticated";
GRANT EXECUTE ON FUNCTION public.pos_pickup_sync_check(uuid, text, jsonb),
  public.pos_pickup_return_check(uuid, text, jsonb) TO "service_role", "postgres";

-- A warehouse list that is half given out still holds the other half. The
-- browser counted those goods as free to give; the apps never did.
CREATE OR REPLACE FUNCTION public.pos_pickup_at_warehouse(p_customer uuid, p_sale_item_id text)
RETURNS bigint LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT COALESCE(SUM(pi.pickup_milliunits - pi.pickup_milliunits
      * LEAST(pi.taken_qty, pi.requested_qty) / pi.requested_qty), 0)::bigint
  FROM public.picklist_items pi
  JOIN public.picklists p
    ON p.customer_id = pi.customer_id AND p.id = pi.picklist_id
  WHERE pi.customer_id = p_customer AND pi.sale_item_id = p_sale_item_id
    AND pi.deleted_at IS NULL AND p.deleted_at IS NULL
    AND pi.pickup_milliunits > 0 AND pi.requested_qty > 0;
$$;

-- Small changes in the newest bodies, made in place. Each must match once.
CREATE FUNCTION pg_temp.change(p_function regprocedure, p_old text, p_new text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  v_def text := replace(pg_get_functiondef(p_function), E'\r', '');
BEGIN
  IF length(v_def) - length(replace(v_def, p_old, '')) <> length(p_old) THEN
    RAISE EXCEPTION '% is not as expected: %', p_function, p_old;
  END IF;
  EXECUTE replace(v_def, p_old, p_new);
END;
$$;

-- A warehouse list line held at most 21,474,836.47 birr (a 4 byte number of
-- cents). One more expensive line stopped the whole list from syncing.
ALTER TABLE public.picklist_items
  ALTER COLUMN unit_price_minor_units TYPE bigint,
  ALTER COLUMN line_total_minor_units TYPE bigint;
DO $do$
BEGIN
  PERFORM pg_temp.change('public.pos_sync_apply_inventory_base(uuid, integer, text)',
    '(pi->>''unit_price_minor_units'')::int,', '(pi->>''unit_price_minor_units'')::bigint,');
  PERFORM pg_temp.change('public.pos_sync_apply_inventory_base(uuid, integer, text)',
    '(pi->>''line_total_minor_units'')::int,', '(pi->>''line_total_minor_units'')::bigint,');
END;
$do$;

DO $do$
DECLARE
  base constant regprocedure := 'public.pos_sync_apply_inventory_base(uuid, integer, text)';
  faktur constant regprocedure := 'public.pos_bulk_order_save_core(uuid, text, jsonb, boolean)';
  f regprocedure;
  loads constant regprocedure := 'public.pos_salesman_sync_apply(uuid, integer, text, jsonb)';
BEGIN
  PERFORM pg_temp.change(base, E'AND entity_type NOT LIKE ''salesman\\_%''',
    E'AND entity_type NOT LIKE ''salesman\\_%'' AND entity_type <> ''cash_void''');
  PERFORM pg_temp.change(loads, E'AND entity_type LIKE ''salesman\\_%''',
    E'AND (entity_type LIKE ''salesman\\_%'' OR entity_type = ''cash_void'')');
  PERFORM pg_temp.change(loads, E'v_answer := public.pos_salesman_sync_row(\n          p_customer, v_actor, rec.entity_type, rec.entity_id, rec.payload);',
    E'v_answer := CASE WHEN rec.entity_type = ''cash_void''\n          THEN public.pos_cash_void_sync(p_customer, v_actor, rec.entity_id, rec.payload)\n          ELSE public.pos_salesman_sync_row(\n            p_customer, v_actor, rec.entity_type, rec.entity_id, rec.payload) END;');

  PERFORM pg_temp.change(base, E'PERFORM public.pos_bulk_order_save_core(\n          p_customer, v_actor_id, rec.payload, true);',
    'PERFORM public.pos_faktur_sync(p_customer, v_actor_id, rec.payload);');
  PERFORM pg_temp.change(base, E'AND pc.id = bo->>''customer_id''\n            AND pc.deleted_at IS NULL',
    E'AND pc.id = bo->>''customer_id''');
  PERFORM pg_temp.change(faktur, E'AND pc.id = v_pos_customer\n        AND pc.deleted_at IS NULL)',
    E'AND pc.id = v_pos_customer)');
  PERFORM pg_temp.change(faktur, E'AND bc.pos_customer_id = v_pos_customer\n        AND bc.deleted_at IS NULL)',
    E'AND bc.pos_customer_id = v_pos_customer)');
  -- A faktur change that was refused must not move its goods either.
  PERFORM pg_temp.change(base, E'PERFORM public.pos_bulk_order_reserve_core(',
    E'IF EXISTS (SELECT 1 FROM public.sync_mirror m\n          WHERE m.customer_id = p_customer AND m.entity_type = ''bulk_order''\n            AND m.entity_id = rec.payload->>''order_id'' AND m.apply_status = ''REJECTED''\n            AND m.device_id = rec.device_id) THEN\n          RAISE EXCEPTION ''The change of this faktur was refused.'';\n        END IF;\n        PERFORM public.pos_bulk_order_reserve_core(');

  PERFORM pg_temp.change(base, E'PERFORM public.pos_bulk_order_reserve_core(\n          p_customer, v_actor_id, rec.payload);',
    E'PERFORM public.pos_bulk_order_reserve_core(\n          p_customer, v_actor_id, rec.payload);\n        PERFORM public.pos_faktur_settle(p_customer, v_actor_id, rec.payload->>''order_id'');');

  PERFORM pg_temp.change('public.pos_create_sale(uuid,text,text,text,text,jsonb,text,bigint,bigint,text,text,jsonb,text)',
    E'AND pc.id = p_credit_customer_id\n      AND pc.deleted_at IS NULL', E'AND pc.id = p_credit_customer_id\n      AND (v_sync OR pc.deleted_at IS NULL)');

  -- The warehouse list follows the edit of its sale, also into a refusal.
  PERFORM pg_temp.change(base, E'pk := rec.payload->''picklist'';',
    E'pk := rec.payload->''picklist'';\n        PERFORM public.pos_refuse_with_sale_edit(p_customer, rec.payload);');
  PERFORM pg_temp.change(base, E'pi := rec.payload->''picklist_item'';',
    E'pi := rec.payload->''picklist_item'';\n        PERFORM public.pos_refuse_with_sale_edit(p_customer, rec.payload);');

  -- The goods of an offline sale are gone, whatever the owner switched off
  -- meanwhile: an item hidden, a store closed or no longer sold from.
  FOR f IN SELECT p.oid::regprocedure FROM pg_proc p
    WHERE p.pronamespace = 'public'::regnamespace
      AND (p.proname = 'pos_apply_stock_movement'
        OR p.oid = 'public.pos_create_sale(uuid,text,text,text,text,jsonb,text,bigint,bigint,text,text,jsonb,text)'::regprocedure)
  LOOP
    PERFORM pg_temp.change(f, CASE WHEN f::text LIKE '%pos_create_sale%'
      THEN 'IF product_record.is_active IS' ELSE 'IF v_product.is_active IS' END,
      CASE WHEN f::text LIKE '%pos_create_sale%'
      THEN 'IF NOT v_sync AND product_record.is_active IS' ELSE 'IF NOT v_sync AND v_product.is_active IS' END);
  END LOOP;
  PERFORM pg_temp.change('public.pos_create_sale(uuid,text,text,text,text,jsonb,text,bigint,bigint,text,text,jsonb,text)',
    E'IF store_record.deleted_at IS NOT NULL\n       OR NOT store_record.pos_direct_deduction THEN',
    E'IF NOT v_sync AND (store_record.deleted_at IS NOT NULL\n       OR NOT store_record.pos_direct_deduction) THEN');
  PERFORM pg_temp.change('public.pos_apply_stock_movement(uuid,text,text,text,text,timestamptz)',
    'IF v_store.deleted_at IS NOT NULL OR NOT v_store.pos_direct_deduction THEN',
    'IF NOT v_sync AND (v_store.deleted_at IS NOT NULL OR NOT v_store.pos_direct_deduction) THEN');

  PERFORM pg_temp.change('public.pos_list_waiting_pickups(uuid, text, text)',
    'COALESCE(SUM(pi.pickup_milliunits), 0) AS at_warehouse',
    'public.pos_pickup_at_warehouse(p_customer, pi.sale_item_id) AS at_warehouse');
  PERFORM pg_temp.change('public.pos_list_waiting_pickups(uuid, text, text)',
    'AND pi.taken_qty = 0 AND pi.pickup_milliunits IS NOT NULL', 'AND pi.sale_item_id IS NOT NULL');
  PERFORM pg_temp.change('public.pos_pickup_cancel_core(uuid, text, text, jsonb, text, text)',
    E'SELECT COALESCE(SUM(pi.pickup_milliunits), 0) INTO v_at_warehouse\n    FROM public.picklist_items pi\n    JOIN public.picklists p ON p.id = pi.picklist_id\n    WHERE pi.customer_id = p_customer AND pi.sale_item_id = v_item_id\n      AND pi.deleted_at IS NULL AND p.deleted_at IS NULL\n      AND pi.taken_qty = 0 AND pi.pickup_milliunits IS NOT NULL;',
    'v_at_warehouse := public.pos_pickup_at_warehouse(p_customer, v_item_id);');

  PERFORM pg_temp.change(base, E'        INSERT INTO public.sale_pickups\n',
    E'        PERFORM public.pos_pickup_sync_check(p_customer, rec.entity_id, rec.payload);\n        INSERT INTO public.sale_pickups\n');
  PERFORM pg_temp.change(base, E'WHEN ''stock_operation''   THEN 5',
    E'WHEN ''stock_operation''   THEN\n          CASE WHEN payload->''stock_operation''->>''source_kind'' = ''PICKUP_CANCEL'' THEN 10 ELSE 5 END');
  PERFORM pg_temp.change(base, E'PERFORM public.pos_require_feature(p_customer, v_actor_id, ''inventory'');\n        so := rec.payload->''stock_operation'';',
    E'so := rec.payload->''stock_operation'';\n        IF so->>''source_kind'' = ''PICKUP_CANCEL'' THEN\n          PERFORM public.pos_pickup_return_check(p_customer, v_actor_id, rec.payload);\n        ELSE\n          PERFORM public.pos_require_feature(p_customer, v_actor_id, ''inventory'');\n        END IF;');
  -- A count one device cancelled and another finished: the first one counts.
  PERFORM pg_temp.change('public.pos_apply_stock_operation(uuid, text, jsonb, text)',
    E'v_effective_status := CASE\n',
    E'IF v_existing.status = ''CANCELLED'' AND v_status = ''POSTED'' THEN\n      RAISE EXCEPTION ''This count was cancelled on another device.'';\n    END IF;\n    v_effective_status := CASE\n');

  -- Whoever may edit an item in the browser may do so in the app.
  PERFORM pg_temp.change(base, E'ELSE\n          PERFORM public.pos_require_feature(p_customer, v_actor_id, ''pos'');\n        END IF;\n        IF NULLIF(btrim(pr->>''name''), '''') IS NULL',
    E'ELSE\n          PERFORM public.pos_require_any_feature(\n            p_customer, v_actor_id, ARRAY[''pos'', ''inventory'']);\n        END IF;\n        IF NULLIF(btrim(pr->>''name''), '''') IS NULL');

  -- Asking to void a sale that is already void, or already asked for: that is
  -- the answer, not a refusal.
  PERFORM pg_temp.change(base, E'RAISE EXCEPTION ''Sale % is not voidable.'', sale_row.id;', 'NULL;');
  PERFORM pg_temp.change(base, E'reason, status, created_at, received_at)\n        VALUES (rec.entity_id, p_customer, sale_row.id, v_actor_id,\n          COALESCE(vr->>''reason'', ''''), ''PENDING'',\n          COALESCE((vr->>''created_at'')::timestamptz, now()), now())',
    E'reason, status, created_at, received_at, decided_by, decided_at)\n        SELECT rec.entity_id, p_customer, s.id, v_actor_id, COALESCE(vr->>''reason'', ''''),\n          CASE WHEN s.status = ''VOIDED'' THEN ''APPROVED'' WHEN w.id IS NULL THEN ''PENDING'' ELSE ''REJECTED'' END,\n          COALESCE((vr->>''created_at'')::timestamptz, now()), now(),\n          CASE WHEN s.status = ''VOIDED'' THEN s.voided_by WHEN w.id IS NOT NULL THEN w.requested_by END,\n          CASE WHEN s.status = ''VOIDED'' OR w.id IS NOT NULL THEN now() END\n        FROM public.sales s LEFT JOIN public.void_requests w ON w.customer_id = s.customer_id\n          AND w.sale_id = s.id AND w.status = ''PENDING''\n        WHERE s.customer_id = p_customer AND s.id = sale_row.id');
  PERFORM pg_temp.change('public.tg_void_request_require_voidable()',
    'IF sale_status <> ''COMPLETED'' THEN', 'IF sale_status <> ''COMPLETED'' AND NEW.status = ''PENDING'' THEN');

  -- The warning level of an item is somebody's choice. Every sale stamps the
  -- same row, so by its date the choice looked old and was dropped.
  PERFORM pg_temp.change(base,
    E'on_hand_milliunits  = EXCLUDED.on_hand_milliunits,\n          reorder_milliunits  = EXCLUDED.reorder_milliunits,\n          updated_at          = EXCLUDED.updated_at,',
    E'on_hand_milliunits  = CASE WHEN public.store_inventory.updated_at < EXCLUDED.updated_at\n            THEN EXCLUDED.on_hand_milliunits ELSE public.store_inventory.on_hand_milliunits END,\n          reorder_milliunits  = EXCLUDED.reorder_milliunits,\n          updated_at          = GREATEST(public.store_inventory.updated_at, EXCLUDED.updated_at),');
  PERFORM pg_temp.change(base,
    E'WHERE public.store_inventory.customer_id = p_customer\n          AND (public.store_inventory.updated_at IS NULL\n               OR public.store_inventory.updated_at < EXCLUDED.updated_at);',
    'WHERE public.store_inventory.customer_id = p_customer;');

  -- Whoever may sell needs the drawer their sale goes into.
  PERFORM pg_temp.change(base,
    E'ELSIF rec.entity_type = ''shift'' THEN\n        PERFORM public.pos_require_feature(p_customer, v_actor_id, ''register'');',
    E'ELSIF rec.entity_type = ''shift'' THEN\n        PERFORM public.pos_require_any_feature(p_customer, v_actor_id, ARRAY[''register'',''pos'']);');

  -- An empty store can be deleted, as on the apps; its empty stock rows go
  -- with it. One that got goods from another device meanwhile is refused at
  -- once, so it comes back on the device that deleted it.
  PERFORM pg_temp.change(base,
    E'AND store_id = rec.entity_id\n              AND deleted_at IS NULL\n          ) THEN\n',
    E'AND store_id = rec.entity_id\n              AND deleted_at IS NULL AND on_hand_milliunits <> 0\n          ) THEN\n'
    '            IF NOT EXISTS (SELECT 1 FROM public.sync_mirror o\n'
    '              WHERE o.customer_id = p_customer AND o.device_id = rec.device_id\n'
    '                AND o.apply_status = ''PENDING'' AND o.entity_type <> ''store'') THEN\n'
    '              RAISE EXCEPTION ''This store still has stock. Remove all inventory before deleting it.'';\n'
    '            END IF;\n');
  PERFORM pg_temp.change(base,
    E'            CONTINUE;\n          END IF;\n        END IF;\n\n        INSERT INTO public.stores (',
    E'            CONTINUE;\n          END IF;\n          UPDATE public.store_inventory\n'
    '          SET deleted_at = now(), updated_at = now()\n'
    '          WHERE customer_id = p_customer AND store_id = rec.entity_id AND deleted_at IS NULL;\n'
    '        END IF;\n\n        INSERT INTO public.stores (');
  PERFORM pg_temp.change('public.pos_delete_store(uuid, text)',
    E'AND deleted_at IS NULL\n  ) THEN\n    RAISE EXCEPTION ''Store still has inventory records.'';\n  END IF;\n',
    E'AND deleted_at IS NULL AND on_hand_milliunits <> 0\n  ) THEN\n'
    '    RAISE EXCEPTION ''This store still has stock. Remove all inventory before deleting it.'';\n  END IF;\n'
    '  UPDATE public.store_inventory SET deleted_at = now(), updated_at = now()\n'
    '  WHERE customer_id = p_customer AND store_id = p_store_id AND deleted_at IS NULL;\n');

  -- A city whose only customers are deleted can go too.
  PERFORM pg_temp.change(base,
    E'SELECT 1 FROM public.bulk_customers\n          WHERE customer_id = p_customer AND city_id = rec.entity_id\n            AND deleted_at IS NULL) THEN',
    E'SELECT 1 FROM public.bulk_customers b\n          JOIN public.pos_customers c\n            ON c.customer_id = b.customer_id AND c.id = b.pos_customer_id\n'
    '          WHERE b.customer_id = p_customer AND b.city_id = rec.entity_id\n            AND b.deleted_at IS NULL AND c.deleted_at IS NULL) THEN');

  -- What was written on a line, such as where a gift went, stays.
  PERFORM pg_temp.change('public.pos_sale_edit_apply_base(uuid, text, jsonb)',
    '''notes'', NULLIF(v_line->>''notes'', ''''),',
    E'''notes'', COALESCE(NULLIF(v_line->>''notes'', ''''), (SELECT si.notes FROM public.sale_items si\n        WHERE si.customer_id = p_customer AND si.id = v_old_id)),');

  -- Goods another waiting sale already took off (or that were counted) are in
  -- the stock the owner counts. They blocked the count, and two sales could
  -- block each other for good. The sale is done when its last line is counted,
  -- whatever another device's request wrote beside it meanwhile.
  PERFORM pg_temp.change('public.pos_resolve_inventory_conflict(uuid, text, text, bigint, text)',
    E'AND item.value->>''stock_store_id'' = v_conflict.store_id\n',
    E'AND item.value->>''stock_store_id'' = v_conflict.store_id\n'
    '      AND NOT EXISTS (SELECT 1 FROM public.stock_movements m\n'
    '        WHERE m.customer_id = sm.customer_id AND m.sale_item_id = item.value->>''id''\n'
    '          AND m.status IN (''APPLIED'', ''REJECTED''))\n');
  PERFORM pg_temp.change('public.pos_resolve_inventory_conflict(uuid, text, text, bigint, text)',
    E'\n      AND apply_error LIKE ''INVENTORY_CONFLICT:%''', '');

  -- One item of unknown cost emptied the whole list, and the edited sale lost
  -- the cost of all its goods.
  PERFORM pg_temp.change('public.pos_sale_edit_apply_base(uuid, text, jsonb)',
    'to_jsonb(v_old_item->>''unit_cost_mm''));',
    'COALESCE(to_jsonb(v_old_item->>''unit_cost_mm''), ''null''::jsonb));');

  -- Edited on a till while another asked for a void: the change happened, and
  -- the owner decides on the sale as it is now.
  PERFORM pg_temp.change('public.pos_sale_edit_apply_base(uuid, text, jsonb)',
    E'IF EXISTS (\n    SELECT 1 FROM public.void_requests', E'IF p_payload ? ''live'' AND EXISTS (\n    SELECT 1 FROM public.void_requests');
END;
$do$;

-- A voided sale is not in the register's cash sales, so nothing has to be
-- taken off for it. The browser's register took its cash off all the same and
-- showed less money than the drawer held; the apps never did.
DO $do$
DECLARE
  v_name text;
  v_def text;
  v_new text;
BEGIN
  FOREACH v_name IN ARRAY ARRAY['pos_register_drawer_at(uuid, timestamptz)',
      'pos_register_day(uuid, date)', 'pos_register_days(uuid, date, date)'] LOOP
    v_def := pg_get_functiondef(('public.' || v_name)::regprocedure);
    v_new := regexp_replace(v_def,
      '[+-] COALESCE\(\(\s+SELECT SUM\(GREATEST\(x\.tender - x\.cancels, 0\)\).*?\) x\), 0\)', '');
    IF v_new = v_def OR v_new LIKE '%x.tender%' THEN
      RAISE EXCEPTION '% is not as expected', v_name;
    END IF;
    EXECUTE v_new;
  END LOOP;
END;
$do$;

-- The Dashboard's waiting goods tile and the Reports page read this list too;
-- the apps show both to a worker with only that page ticked.
DO $do$
BEGIN
  PERFORM pg_temp.change('public.pos_list_waiting_pickups(uuid, text, text)',
    'public.pos_require_feature(p_customer, p_user, ''pickups'')',
    'public.pos_require_any_feature(p_customer, p_user, ARRAY[''pickups'', ''dashboard'', ''reports''])');
END;
$do$;

-- The same for an owner's void, which does not travel with the sync: p_id is
-- the sale, the purchase or the void request the till asks about.
CREATE FUNCTION public.pos_void_send_again(p_customer uuid, p_id text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_sale text := COALESCE((SELECT sale_id FROM public.void_requests
    WHERE customer_id = p_customer AND id = p_id), p_id);
  v_purchase text := (SELECT id FROM public.direct_purchases
    WHERE customer_id = p_customer AND (id = p_id OR void_request_id = p_id));
BEGIN
  UPDATE public.sales SET received_at = now() WHERE customer_id = p_customer AND id = v_sale;
  UPDATE public.void_requests SET received_at = now()
  WHERE customer_id = p_customer AND sale_id = v_sale;
  UPDATE public.pos_products SET received_at = now()
  WHERE customer_id = p_customer AND id IN (
    SELECT product_id FROM public.direct_purchase_lines
    WHERE customer_id = p_customer AND purchase_id = v_purchase);
  UPDATE public.direct_purchase_lines SET received_at = now()
  WHERE customer_id = p_customer AND purchase_id = v_purchase;
  UPDATE public.direct_purchases SET received_at = now()
  WHERE customer_id = p_customer AND id = v_purchase;
END;
$$;
REVOKE ALL ON FUNCTION public.pos_void_send_again(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_void_send_again(uuid, text) TO service_role;

-- A browser on a bad line presses again when the answer got lost. The answer
-- of the first press waits here for a day, so cash or goods count once.
CREATE TABLE public.api_requests (
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
  user_id text NOT NULL,
  request_key text NOT NULL,
  answer jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (customer_id, request_key)
);
ALTER TABLE public.api_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.api_requests FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.api_requests TO service_role;

-- NULL: go on. {"busy": true}: the first press still runs. Else its answer.
CREATE FUNCTION public.pos_request_claim(p_customer uuid, p_user text, p_key text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_row public.api_requests;
BEGIN
  -- A run that never ended (three minutes) does not block the next one.
  DELETE FROM public.api_requests WHERE customer_id = p_customer
    AND (created_at < now() - interval '1 day'
      OR (answer IS NULL AND created_at < now() - interval '3 minutes'));
  INSERT INTO public.api_requests (customer_id, user_id, request_key)
  VALUES (p_customer, p_user, p_key) ON CONFLICT DO NOTHING;
  IF FOUND THEN RETURN NULL; END IF;
  SELECT * INTO v_row FROM public.api_requests
  WHERE customer_id = p_customer AND request_key = p_key;
  IF v_row.user_id IS DISTINCT FROM p_user THEN
    RAISE EXCEPTION 'This request belongs to another user.';
  END IF;
  RETURN COALESCE(v_row.answer, '{"busy": true}'::jsonb);
END;
$$;
-- A refused press leaves nothing behind.
CREATE FUNCTION public.pos_request_done(p_customer uuid, p_key text, p_answer jsonb)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  DELETE FROM public.api_requests
  WHERE customer_id = p_customer AND request_key = p_key AND p_answer IS NULL;
  UPDATE public.api_requests SET answer = p_answer
  WHERE customer_id = p_customer AND request_key = p_key AND p_answer IS NOT NULL;
$$;
REVOKE ALL ON FUNCTION public.pos_request_claim(uuid, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.pos_request_done(uuid, text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_request_claim(uuid, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.pos_request_done(uuid, text, jsonb) TO service_role;

-- After three years a shop has thousands of fakturs. The two functions below
-- ran once per faktur and the list took over six seconds, so their query is a
-- view: the database plans it once for the whole list.
CREATE VIEW public.pos_bulk_orders_full WITH (security_invoker = true) AS
SELECT o.customer_id, o.id, o.order_no, o.pos_customer_id, o.status,
  o.created_at, o.checked_at, cu.name AS customer_name, cu.phone AS customer_phone,
  jsonb_build_object(
    'items_total', m.items, 'workers_total', m.workers, 'front_total', m.front,
    'own_total', m.items + m.workers,
    'grand_total', m.items + m.workers + m.front,
    'paid', m.paid, 'items_paid', LEAST(m.paid, m.items),
    'workers_paid', LEAST(GREATEST(m.paid - m.items, 0), m.workers),
    'front_paid', GREATEST(m.paid - m.items - m.workers, 0),
    'balance', CASE WHEN o.rest_moved_at IS NOT NULL THEN 0
      ELSE GREATEST(m.items + m.workers + m.front - m.paid, 0) END,
    'overpaid', GREATEST(m.paid - m.items - m.workers - m.front, 0),
    'items_balance', GREATEST(m.items - m.paid, 0),
    'workers_balance',
      m.workers - LEAST(GREATEST(m.paid - m.items, 0), m.workers)) AS totals,
  jsonb_build_object(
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
      WHERE p.customer_id = o.customer_id AND p.order_id = o.id), '[]'::jsonb)
  ) AS body
FROM public.bulk_orders o
LEFT JOIN public.pos_customers cu
  ON cu.customer_id = o.customer_id AND cu.id = o.pos_customer_id
CROSS JOIN LATERAL (
  SELECT
    COALESCE(SUM(((l.quantity_milliunits - l.cancelled_milliunits)
      * l.unit_price_minor_units + 500) / 1000), 0) AS items,
    COALESCE(SUM(((l.quantity_milliunits - l.cancelled_milliunits)
      * l.workers_price_minor_units + 500) / 1000), 0) AS workers,
    COALESCE((SELECT SUM(CASE WHEN bp.kind = 'PAYMENT' THEN bp.amount_minor_units
      ELSE -bp.amount_minor_units END) FROM public.bulk_order_payments bp
      WHERE bp.customer_id = o.customer_id AND bp.order_id = o.id), 0) AS paid,
    CASE WHEN o.status = 'CANCELLED' THEN 0
      ELSE o.front_balance_minor_units END AS front
  FROM public.bulk_order_lines l
  WHERE l.customer_id = o.customer_id AND l.order_id = o.id
    AND l.deleted_at IS NULL
) m;
REVOKE ALL ON public.pos_bulk_orders_full FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.pos_bulk_orders_full TO service_role;

CREATE OR REPLACE FUNCTION public.pos_bulk_order_totals(p_customer uuid, p_order_id text)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT totals FROM public.pos_bulk_orders_full
  WHERE customer_id = p_customer AND id = p_order_id;
$$;

CREATE OR REPLACE FUNCTION public.pos_bulk_order_json(p_customer uuid, p_order_id text)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT body || jsonb_build_object('totals', totals)
  FROM public.pos_bulk_orders_full
  WHERE customer_id = p_customer AND id = p_order_id;
$$;

CREATE OR REPLACE FUNCTION public.pos_list_bulk_orders(
  p_customer uuid, p_status text DEFAULT NULL, p_search text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_term text := NULLIF(btrim(COALESCE(p_search, '')), '');
  v_num  bigint;
BEGIN
  IF v_term IS NOT NULL THEN
    v_num := NULLIF(regexp_replace(v_term, '\D', '', 'g'), '')::bigint;
  END IF;
  RETURN (
    SELECT jsonb_build_object('orders', COALESCE(jsonb_agg(
      o.body || jsonb_build_object('totals', o.totals)
      ORDER BY o.created_at DESC, o.id DESC), '[]'::jsonb))
    FROM public.pos_bulk_orders_full o
    WHERE o.customer_id = p_customer
      AND (p_status IS NULL OR p_status = '' OR o.status = p_status)
      AND (v_term IS NULL
           OR o.customer_name ILIKE '%' || v_term || '%'
           OR o.customer_phone ILIKE '%' || v_term || '%'
           OR (v_num IS NOT NULL AND o.order_no = v_num)
           OR upper(o.id) LIKE '%' || upper(v_term) || '%'));
END;
$$;

CREATE OR REPLACE FUNCTION public.pos_report_bulk_orders(
  p_customer uuid, p_start timestamptz, p_end timestamptz)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  WITH o AS MATERIALIZED (
    SELECT checked_at, body, totals,
      (totals->>'items_total')::bigint AS items,
      (totals->>'workers_total')::bigint AS workers,
      (totals->>'workers_paid')::bigint AS workers_paid,
      (totals->>'paid')::bigint AS paid,
      (totals->>'balance')::bigint AS balance
    FROM public.pos_bulk_orders_full
    WHERE customer_id = p_customer
      AND checked_at >= p_start AND checked_at < p_end)
  SELECT jsonb_build_object(
    'order_count', COUNT(*),
    'items_total_minor_units', COALESCE(SUM(items), 0),
    'workers_paid_minor_units', COALESCE(SUM(workers_paid), 0),
    'unpaid_balance_minor_units', COALESCE(SUM(balance), 0),
    'orders', COALESCE(jsonb_agg(body || jsonb_build_object(
      'totals', totals,
      'items_total_minor_units', items,
      'workers_total_minor_units', workers,
      'paid_minor_units', paid,
      'balance_minor_units', balance) ORDER BY checked_at DESC), '[]'::jsonb))
  FROM o;
$$;

-- Everything that moved the drawer, one row each. The register pages add the
-- same rows, so a day's end is always the next day's start.
CREATE VIEW public.pos_drawer_moves WITH (security_invoker = true) AS
SELECT s.customer_id, s.created_at,
  COALESCE(
    (SELECT SUM(sp.amount_minor_units) FROM public.sale_payments sp
     WHERE sp.customer_id = s.customer_id AND sp.sale_id = s.id
       AND sp.method = 'CASH'),
    CASE WHEN s.payment_method = 'CASH'
         THEN s.total_minor_units ELSE 0 END)::bigint AS amount
FROM public.sales s
WHERE s.status = 'COMPLETED' AND s.payment_method <> 'LOAN'
  AND NOT EXISTS (SELECT 1 FROM public.pos_users u
    WHERE u.customer_id = s.customer_id AND u.id = s.cashier_id AND u.is_demo)
UNION ALL
SELECT cr.customer_id, cr.created_at, cr.cash_minor_units
FROM public.credit_repayments cr
WHERE NOT EXISTS (SELECT 1 FROM public.pos_users u
  WHERE u.customer_id = cr.customer_id AND u.id = cr.created_by AND u.is_demo)
UNION ALL
SELECT bp.customer_id, bp.created_at,
  CASE WHEN bp.kind = 'PAYMENT' THEN bp.amount_minor_units
       ELSE -bp.amount_minor_units END
FROM public.bulk_order_payments bp WHERE bp.method = 'CASH'
UNION ALL
SELECT pk.customer_id, pk.created_at, -pk.refund_minor_units
FROM public.sale_pickups pk
JOIN public.sales cs ON cs.customer_id = pk.customer_id AND cs.id = pk.sale_id
WHERE pk.kind = 'CANCEL' AND pk.refund_method = 'CASH'
  AND cs.status = 'COMPLETED'
UNION ALL
SELECT cm.customer_id, cm.created_at,
  CASE WHEN cm.type = 'DEPOSIT' THEN cm.amount_minor_units
       WHEN cm.type IN ('WITHDRAWAL', 'EXPENSE') THEN -cm.amount_minor_units
       ELSE 0 END
FROM public.cash_movements cm
WHERE cm.void_status IS DISTINCT FROM 'APPROVED'
  AND NOT EXISTS (SELECT 1 FROM public.pos_users u
    WHERE u.customer_id = cm.customer_id AND u.id = cm.user_id AND u.is_demo);
REVOKE ALL ON public.pos_drawer_moves FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.pos_drawer_moves TO service_role;

CREATE OR REPLACE FUNCTION public.pos_register_drawer_at(
  p_customer uuid, p_bound timestamptz)
RETURNS bigint LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT COALESCE(
    (SELECT opening_cash_minor_units FROM public.shifts
      WHERE customer_id = p_customer
      ORDER BY opened_at NULLS LAST, id
      LIMIT 1), 0)
  + COALESCE((SELECT SUM(amount) FROM public.pos_drawer_moves
      WHERE customer_id = p_customer AND created_at < p_bound), 0)::bigint;
$$;

-- One pass over each table instead of a dozen questions per day: a month of
-- history timed out after three years of sales.
CREATE OR REPLACE FUNCTION public.pos_register_days(
  p_customer uuid, p_start date, p_end date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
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
      SUM(m.amount)::bigint AS amount
    FROM public.pos_drawer_moves m
    WHERE m.customer_id = p_customer
      AND m.created_at >= v_from AND m.created_at < v_to
    GROUP BY 1
  ), sold AS (
    SELECT (s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date AS day,
      COUNT(*) AS n,
      SUM(COALESCE(p.cash,
        CASE WHEN s.payment_method = 'CASH' THEN s.total_minor_units ELSE 0 END)) AS cash,
      SUM(COALESCE(p.bank,
        CASE WHEN s.payment_method = 'BANK' THEN s.total_minor_units ELSE 0 END)) AS bank
    FROM public.sales s
    LEFT JOIN LATERAL (
      SELECT
        SUM(sp.amount_minor_units) FILTER (WHERE sp.method = 'CASH') AS cash,
        SUM(sp.amount_minor_units) FILTER (WHERE sp.method = 'BANK') AS bank
      FROM public.sale_payments sp
      WHERE sp.customer_id = s.customer_id AND sp.sale_id = s.id
    ) p ON true
    WHERE s.customer_id = p_customer AND s.status = 'COMPLETED'
      AND s.payment_method <> 'LOAN'
      AND NOT EXISTS (SELECT 1 FROM public.pos_users u
        WHERE u.customer_id = s.customer_id AND u.id = s.cashier_id AND u.is_demo)
      AND s.created_at >= v_from AND s.created_at < v_to
    GROUP BY 1
  ), voided AS (
    SELECT (s.voided_at AT TIME ZONE 'Africa/Addis_Ababa')::date AS day,
      COUNT(*) AS n
    FROM public.sales s
    WHERE s.customer_id = p_customer AND s.status = 'VOIDED'
      AND s.voided_at >= v_from AND s.voided_at < v_to
    GROUP BY 1
  ), repaid AS (
    SELECT (cr.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date AS day,
      SUM(cr.cash_minor_units) FILTER (WHERE cr.id NOT LIKE 'refund:%') AS cash,
      -SUM(cr.cash_minor_units) FILTER (WHERE cr.id LIKE 'refund:%') AS refunds
    FROM public.credit_repayments cr
    WHERE cr.customer_id = p_customer
      AND NOT EXISTS (SELECT 1 FROM public.pos_users u
        WHERE u.customer_id = cr.customer_id AND u.id = cr.created_by AND u.is_demo)
      AND cr.created_at >= v_from AND cr.created_at < v_to
    GROUP BY 1
  ), faktur AS (
    SELECT (bp.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date AS day,
      SUM(CASE WHEN bp.kind = 'PAYMENT' THEN bp.amount_minor_units
        ELSE -bp.amount_minor_units END) AS cash
    FROM public.bulk_order_payments bp
    WHERE bp.customer_id = p_customer AND bp.method = 'CASH'
      AND bp.created_at >= v_from AND bp.created_at < v_to
    GROUP BY 1
  ), cancelled AS (
    SELECT (pk.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date AS day,
      SUM(pk.refund_minor_units) AS cash
    FROM public.sale_pickups pk
    JOIN public.sales cs ON cs.customer_id = pk.customer_id AND cs.id = pk.sale_id
    WHERE pk.customer_id = p_customer AND pk.kind = 'CANCEL'
      AND pk.refund_method = 'CASH' AND cs.status = 'COMPLETED'
      AND pk.created_at >= v_from AND pk.created_at < v_to
    GROUP BY 1
  ), drawer AS (
    SELECT (cm.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date AS day,
      SUM(cm.amount_minor_units) FILTER (WHERE cm.type = 'WITHDRAWAL'
        AND cm.purpose = 'WORKERS_PAY') AS workers,
      SUM(cm.amount_minor_units) FILTER (WHERE cm.type = 'DEPOSIT') AS credits,
      COUNT(*) FILTER (WHERE cm.type = 'DEPOSIT') AS credits_n,
      SUM(cm.amount_minor_units) FILTER (WHERE cm.type IN ('WITHDRAWAL', 'EXPENSE')
        AND cm.purpose IS DISTINCT FROM 'WORKERS_PAY') AS debits,
      COUNT(*) FILTER (WHERE cm.type IN ('WITHDRAWAL', 'EXPENSE')
        AND cm.purpose IS DISTINCT FROM 'WORKERS_PAY') AS debits_n
    FROM public.cash_movements cm
    WHERE cm.customer_id = p_customer
      AND cm.void_status IS DISTINCT FROM 'APPROVED'
      AND NOT EXISTS (SELECT 1 FROM public.pos_users u
        WHERE u.customer_id = cm.customer_id AND u.id = cm.user_id AND u.is_demo)
      AND cm.created_at >= v_from AND cm.created_at < v_to
    GROUP BY 1
  ), balance AS (
    SELECT d.day, COALESCE(m.amount, 0) AS moved,
      v_opening + SUM(COALESCE(m.amount, 0)) OVER (ORDER BY d.day) AS drawer_end
    FROM days d LEFT JOIN moves m USING (day)
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'day', x.day,
    'drawer_start', x.drawer_end - x.moved,
    'drawer_end', x.drawer_end,
    'cash_sales', COALESCE(sold.cash, 0),
    'bank_sales', COALESCE(sold.bank, 0),
    -- Refund rows of voided credit sales are not repayments: they stand on
    -- their own line.
    'credit_repayments_cash', COALESCE(repaid.cash, 0),
    'void_refunds_cash', COALESCE(repaid.refunds, 0),
    'bulk_order_cash', COALESCE(faktur.cash, 0),
    'workers_paid', COALESCE(drawer.workers, 0),
    'credits_in', COALESCE(drawer.credits, 0),
    'debits_out', COALESCE(drawer.debits, 0),
    'cash_refunds', COALESCE(cancelled.cash, 0),
    'cash_payment_changes', 0,
    'sales_count', COALESCE(sold.n, 0),
    'credits_count', COALESCE(drawer.credits_n, 0),
    'debits_count', COALESCE(drawer.debits_n, 0),
    'voided_count', COALESCE(voided.n, 0)) ORDER BY x.day), '[]'::jsonb)
  FROM balance x
  LEFT JOIN sold USING (day) LEFT JOIN voided USING (day)
  LEFT JOIN repaid USING (day) LEFT JOIN faktur USING (day)
  LEFT JOIN cancelled USING (day) LEFT JOIN drawer USING (day));
END;
$$;

CREATE OR REPLACE FUNCTION public.pos_register_day(p_customer uuid, p_day date)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT public.pos_register_days(p_customer, p_day, p_day)->0;
$$;

-- A shop that was offline for weeks keeps the true days of its sales: up to 90
-- days back (was 7, which moved older sales to the wrong day). A date older
-- than that comes from a device whose clock was reset, so the time the row
-- arrived is the better guess.
CREATE OR REPLACE FUNCTION public.pos_clamp_business_time(p_value text)
RETURNS timestamptz
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, public
AS $fn$
DECLARE
  v timestamptz;
BEGIN
  IF p_value IS NULL OR btrim(p_value) = '' THEN
    RETURN NULL;
  END IF;
  BEGIN
    v := p_value::timestamptz;
  EXCEPTION WHEN others THEN
    RETURN NULL;
  END;
  IF v IS NULL OR isfinite(v) IS NOT TRUE THEN
    RETURN NULL;
  END IF;
  IF v < now() - interval '90 days' THEN
    RETURN now();
  END IF;
  RETURN LEAST(now() + interval '10 minutes', v);
END;
$fn$;
