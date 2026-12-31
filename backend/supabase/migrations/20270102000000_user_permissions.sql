-- What each person may do. The table of pos_right_rules() is written from
-- pos_core's rights.dart by frontend/test/core/auth/rights_table_test.dart.

CREATE FUNCTION public.pos_patch_function(p_name text, p_old text, p_new text) RETURNS void
LANGUAGE plpgsql SET search_path TO '' AS $$
DECLARE v text := pg_catalog.pg_get_functiondef(p_name::regprocedure);
BEGIN
  IF length(v) - length(replace(v, p_old, '')) <> length(p_old) THEN
    RAISE EXCEPTION '% is not the expected version: %', p_name, p_old;
  END IF;
  EXECUTE replace(v, p_old, p_new);
END $$;
REVOKE ALL ON FUNCTION public.pos_patch_function(text,text,text) FROM PUBLIC;

CREATE FUNCTION public.pos_right_rules()
RETURNS TABLE (key text, page text, label text, today text, today_ticks text[], can_ask boolean)
LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$
  VALUES
  -- rights-table begin
  ('price_change', 'pos', 'Change a price while selling', 'yes', ARRAY['pos']::text[], false),
  ('sell_loan', 'pos', 'Sell on loan', 'yes', ARRAY['pos']::text[], false),
  ('giveaway', 'pos', 'Give goods away for free', 'yes', ARRAY['pos']::text[], false),
  ('customers', 'customers', 'See the Customers page (the switch of the page)', 'yes', ARRAY['pos']::text[], false),
  ('customer_save', 'customers', 'Add and edit customers', 'yes', ARRAY['pos']::text[], false),
  ('customer_delete', 'customers', 'Delete a customer', 'no', ARRAY[]::text[], false),
  ('sale_edit', 'history', 'Edit a finished sale', 'yes', ARRAY['pos']::text[], false),
  ('sale_lower', 'history', 'Make a finished sale smaller', 'yes', ARRAY['pos']::text[], true),
  ('sale_return', 'history', 'Return items', 'yes', ARRAY['pos']::text[], true),
  ('sale_void', 'history', 'Void a sale', 'ask', ARRAY['pos', 'history', 'register_history']::text[], true),
  ('cash_in', 'register', 'Cash in', 'yes', ARRAY['register']::text[], false),
  ('cash_out', 'register', 'Cash out', 'yes', ARRAY['register']::text[], false),
  ('cash_void', 'register', 'Void a cash in or out', 'ask', ARRAY['register']::text[], true),
  ('pay_workers', 'register', 'Pay the workers', 'no', ARRAY[]::text[], false),
  ('faktur_release', 'bulk_orders', 'Release a faktur', 'yes', ARRAY['bulk_orders']::text[], false),
  ('faktur_archive', 'bulk_orders', 'Save a faktur to history', 'yes', ARRAY['bulk_orders']::text[], false),
  ('faktur_price', 'bulk_orders', 'Change prices on a faktur', 'no', ARRAY[]::text[], false),
  ('faktur_edit_released', 'bulk_orders', 'Edit a faktur after Release', 'no', ARRAY[]::text[], false),
  ('faktur_unrelease', 'bulk_orders', 'Take back a release', 'no', ARRAY[]::text[], false),
  ('faktur_paid', 'bulk_orders', 'Mark a faktur paid', 'no', ARRAY[]::text[], false),
  ('faktur_undo_paid', 'bulk_orders', 'Undo a faktur payment', 'no', ARRAY[]::text[], false),
  ('faktur_cancel', 'bulk_orders', 'Cancel a faktur', 'no', ARRAY[]::text[], false),
  ('faktur_rest_moved', 'bulk_orders', 'Mark the rest moved', 'no', ARRAY[]::text[], false),
  ('faktur_customers', 'bulk_orders', 'Cities, customers and discounts', 'no', ARRAY[]::text[], false),
  ('salesman_sell', 'salesman', 'Sell and release', 'yes', ARRAY['salesman']::text[], false),
  ('salesman_paid', 'salesman', 'Mark a sale paid', 'ask', ARRAY['salesman']::text[], true),
  ('salesman_edit', 'salesman', 'Edit a sale', 'no', ARRAY[]::text[], false),
  ('salesman_cancel', 'salesman', 'Cancel a sale', 'no', ARRAY[]::text[], false),
  ('salesman_undo', 'salesman', 'Undo a payment, take goods back', 'no', ARRAY[]::text[], false),
  ('salesman_items', 'salesman', 'Add, edit and adjust items', 'no', ARRAY[]::text[], false),
  ('warehouse', 'warehouse', 'Make lists', 'yes', ARRAY['warehouse']::text[], false),
  ('warehouse_fill', 'warehouse', 'Give from orders', 'yes', ARRAY['warehouse_fill']::text[], false),
  ('bulk_orders_take', 'warehouse', 'Give Faktur and Salesman goods', 'yes', ARRAY['bulk_orders_take']::text[], false),
  ('list_delete', 'warehouse', 'Delete entries and lists', 'yes', ARRAY['warehouse', 'warehouse_fill']::text[], false),
  ('give_undo', 'warehouse', 'Undo a Give', 'no', ARRAY[]::text[], false),
  ('pickup_give', 'pickups', 'Hand over goods', 'yes', ARRAY['pickups']::text[], false),
  ('pickup_send', 'pickups', 'Send to a warehouse', 'yes', ARRAY['pickups']::text[], false),
  ('pickup_refund', 'pickups', 'Refund ቀሪ እቃ', 'yes', ARRAY['pickups']::text[], true),
  ('pickup_swap', 'pickups', 'Swap an item', 'no', ARRAY[]::text[], false),
  ('item_add', 'inventory', 'Add an item', 'yes', ARRAY['inventory']::text[], false),
  ('item_edit', 'inventory', 'Edit names, units and photos', 'yes', ARRAY['inventory']::text[], false),
  ('item_price', 'inventory', 'Change prices', 'yes', ARRAY['inventory']::text[], false),
  ('item_delete', 'inventory', 'Delete and restore items', 'yes', ARRAY['inventory']::text[], false),
  ('stock_raise', 'inventory', 'Add stock', 'yes', ARRAY['inventory']::text[], false),
  ('stock_lower', 'inventory', 'Lower the stock', 'yes', ARRAY['inventory']::text[], true),
  ('stock_move', 'inventory', 'Move stock to another store', 'yes', ARRAY['inventory']::text[], false),
  ('stocktake', 'inventory', 'Stocktake', 'yes', ARRAY['inventory']::text[], false),
  ('store_edit', 'inventory', 'Add, rename and delete stores', 'yes', ARRAY['inventory']::text[], false),
  ('store_switches', 'inventory', 'Choose if a store sells in POS and makes lists', 'no', ARRAY[]::text[], false),
  ('conflicts', 'inventory', 'Solve stock conflicts', 'no', ARRAY[]::text[], false),
  ('purchase_add', 'purchased', 'Add a purchase', 'yes', ARRAY['inventory']::text[], false),
  ('purchase_edit', 'purchased', 'Edit a purchase', 'yes', ARRAY['inventory']::text[], false),
  ('purchase_lower', 'purchased', 'Make a purchase smaller', 'yes', ARRAY['inventory']::text[], true),
  ('purchase_void', 'purchased', 'Void a purchase', 'ask', ARRAY['inventory']::text[], true),
  ('approve_requests', 'settings', 'Say yes or no to requests', 'no', ARRAY[]::text[], false),
  ('shop_details', 'settings', 'Shop details', 'no', ARRAY[]::text[], false),
  ('banks', 'settings', 'Add and edit banks', 'no', ARRAY[]::text[], false),
  ('backup', 'settings', 'Save a backup', 'no', ARRAY[]::text[], false),
  ('refused_drop', 'settings', 'Throw away a refused sale', 'no', ARRAY[]::text[], false)
  -- rights-table end
$$;

CREATE FUNCTION public.pos_may(p_customer uuid, p_user text, p_action text) RETURNS text
LANGUAGE plpgsql STABLE SET search_path TO '' AS $$
DECLARE
  r record;
  u record;
  held jsonb;
  w constant text[] := ARRAY['warehouse', 'warehouse_fill', 'bulk_orders_take'];
  v text;
BEGIN
  SELECT * INTO r FROM public.pos_right_rules() t WHERE t.key = p_action;
  IF NOT FOUND THEN RAISE EXCEPTION 'Unknown action: %', p_action; END IF;
  SELECT role, active, deleted_at, permissions INTO u FROM public.pos_users
  WHERE customer_id = p_customer AND id = p_user;
  IF NOT FOUND THEN RETURN 'no'; END IF;
  IF u.role = 'OWNER' THEN RETURN 'yes'; END IF;
  IF NOT u.active OR u.deleted_at IS NOT NULL THEN RETURN 'no'; END IF;
  held := CASE WHEN jsonb_typeof(u.permissions) = 'array' THEN u.permissions ELSE '[]'::jsonb END;
  IF p_action = ANY (w) THEN
    RETURN CASE WHEN held ? p_action THEN 'yes' ELSE 'no' END;
  END IF;
  IF r.page = 'customers' AND p_action <> 'customers'
     AND public.pos_may(p_customer, p_user, 'customers') <> 'yes' THEN
    RETURN 'no';
  END IF;
  FOREACH v IN ARRAY ARRAY['yes', 'ask', 'no'] LOOP
    CONTINUE WHEN NOT held ? (p_action || ':' || v) OR (v = 'ask' AND NOT r.can_ask);
    IF r.page IN ('customers', 'settings')
       OR (r.page = 'warehouse' AND held ?| w) OR held ? r.page THEN
      RETURN v;
    END IF;
    RETURN 'no';
  END LOOP;
  RETURN CASE WHEN held ?| r.today_ticks THEN r.today ELSE 'no' END;
END $$;

CREATE FUNCTION public.pos_require_action(p_customer uuid, p_user text, p_action text) RETURNS void
LANGUAGE plpgsql STABLE SET search_path TO '' AS $$
BEGIN
  IF public.pos_may(p_customer, p_user, p_action) <> 'yes' THEN
    RAISE EXCEPTION 'You may not do this: %.',
      (SELECT t.label FROM public.pos_right_rules() t WHERE t.key = p_action)
      USING ERRCODE = 'insufficient_privilege';
  END IF;
END $$;

CREATE FUNCTION public.pos_may_add_customer(p_customer uuid, p_user text) RETURNS boolean
LANGUAGE sql STABLE SET search_path TO '' AS $$
  SELECT EXISTS (SELECT 1 FROM public.pos_users u
    WHERE u.customer_id = p_customer AND u.id = p_user
      AND (u.role = 'OWNER' OR (u.active AND u.deleted_at IS NULL AND u.permissions ? 'pos')))
    OR public.pos_may(p_customer, p_user, 'customer_save') = 'yes'
$$;

-- An app that writes rights:2 replaces the list. An older one drops what it
-- does not know, so only its ticks are taken and the stored entries stay.
CREATE FUNCTION public.pos_merge_rights(p_old jsonb, p_new jsonb, p_given boolean) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
DECLARE
  old jsonb := CASE WHEN jsonb_typeof(p_old) = 'array' THEN p_old ELSE '[]'::jsonb END;
  e text;
  seen text[] := '{}';
  kept jsonb := '[]';
BEGIN
  IF NOT p_given OR jsonb_typeof(p_new) IS DISTINCT FROM 'array' THEN RETURN old; END IF;
  FOR e IN SELECT jsonb_array_elements_text(p_new) LOOP
    IF position(':' IN e) > 0 THEN
      IF e <> 'rights:2' AND NOT EXISTS (
        SELECT 1 FROM public.pos_right_rules() r
        WHERE r.key NOT IN ('warehouse', 'warehouse_fill', 'bulk_orders_take')
          AND (e IN (r.key || ':yes', r.key || ':no') OR (r.can_ask AND e = r.key || ':ask'))
      ) THEN
        RAISE EXCEPTION 'Unknown right: %.', e;
      END IF;
      CONTINUE WHEN split_part(e, ':', 1) = ANY (seen);
      seen := seen || split_part(e, ':', 1);
    END IF;
    kept := kept || to_jsonb(e);
  END LOOP;
  IF kept ? 'rights:2' THEN RETURN kept; END IF;
  RETURN COALESCE((SELECT jsonb_agg(x) FROM jsonb_array_elements_text(kept) x
                   WHERE position(':' IN x) = 0), '[]'::jsonb)
      || COALESCE((SELECT jsonb_agg(x) FROM jsonb_array_elements_text(old) x
                   WHERE position(':' IN x) > 0), '[]'::jsonb);
END $$;

-- A synced account: no list, an empty text or broken JSON means "leave it".
CREATE FUNCTION public.pos_json_list(p_text text) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
BEGIN
  IF jsonb_typeof(p_text::jsonb) = 'array' THEN RETURN p_text::jsonb; END IF;
  RETURN NULL;
EXCEPTION WHEN others THEN
  RETURN NULL;
END $$;

DO $do$
DECLARE f constant text := 'public.pos_sync_apply_inventory_base(uuid,integer,text)';
BEGIN
  PERFORM public.pos_patch_function(f,
    $old$        perms := CASE
          WHEN btrim(COALESCE(us->>'permissions', '')) = '' THEN '[]'::jsonb
          WHEN left(btrim(us->>'permissions'), 1) IN ('[', '{')
            THEN btrim(us->>'permissions')::jsonb
          ELSE '[]'::jsonb
        END;
$old$,
    $new$        perms := public.pos_json_list(us->>'permissions');
$new$);
  PERFORM public.pos_patch_function(f,
    $old$              permissions = perms,
              active      = v_new_active,$old$,
    $new$              permissions = public.pos_merge_rights(permissions, perms, perms IS NOT NULL),
              active      = v_new_active,$new$);
  PERFORM public.pos_patch_function(f,
    $old$            perms,
            false,
            NULL,$old$,
    $new$            public.pos_merge_rights('[]'::jsonb, perms, perms IS NOT NULL),
            false,
            NULL,$new$);
END $do$;

-- Item 2: the owner and tick checks now ask pos_may.
DO $do$
BEGIN
  PERFORM public.pos_patch_function('public.pos_apply_stock_movement(uuid,text,text,text,text,timestamp with time zone)',
    $old$ELSIF NOT EXISTS (
    SELECT 1 FROM public.pos_users
    WHERE customer_id = p_customer AND id = p_actor
      AND role = 'OWNER' AND active = true AND deleted_at IS NULL
  ) THEN$old$,
    $new$ELSIF public.pos_may(p_customer, p_actor, 'sale_void') <> 'yes'
    AND public.pos_may(p_customer, p_actor, 'conflicts') <> 'yes' THEN$new$);
  PERFORM public.pos_patch_function('public.pos_approve_void_inventory_base(uuid,text,text)',
    $old$IF NOT EXISTS (
    SELECT 1 FROM public.pos_users
    WHERE customer_id = p_customer AND id = p_user
      AND role = 'OWNER' AND active = true AND deleted_at IS NULL
  ) THEN$old$,
    $new$IF public.pos_may(p_customer, p_user, 'sale_void') <> 'yes'
     OR (public.pos_may(p_customer, p_user, 'approve_requests') <> 'yes'
         AND NOT EXISTS (SELECT 1 FROM public.void_requests v WHERE v.customer_id = p_customer AND v.id = p_request_id AND v.requested_by = p_user)) THEN$new$);
  PERFORM public.pos_patch_function('public.pos_reject_void(uuid,text,text)',
    $old$IF NOT EXISTS (
    SELECT 1 FROM public.pos_users
    WHERE customer_id = p_customer AND id = p_user
      AND role = 'OWNER' AND active = true AND deleted_at IS NULL
  ) THEN$old$,
    $new$IF public.pos_may(p_customer, p_user, 'sale_void') <> 'yes' OR public.pos_may(p_customer, p_user, 'approve_requests') <> 'yes' THEN$new$);
  PERFORM public.pos_patch_function('public.pos_void_sale_inventory_base(uuid,text,text,text)',
    $old$IF NOT EXISTS (
    SELECT 1 FROM public.pos_users
    WHERE customer_id = p_customer AND id = p_user
      AND role = 'OWNER' AND active = true AND deleted_at IS NULL
  ) THEN$old$,
    $new$IF public.pos_may(p_customer, p_user, 'sale_void') <> 'yes' THEN$new$);
  PERFORM public.pos_patch_function('public.pos_cash_movement_void_approve(uuid,text,text)',
    $old$IF NOT EXISTS (
    SELECT 1 FROM public.pos_users
     WHERE customer_id = p_customer AND id = p_actor AND role = 'OWNER'
  ) THEN$old$,
    $new$IF public.pos_may(p_customer, p_actor, 'cash_void') <> 'yes'
     OR (public.pos_may(p_customer, p_actor, 'approve_requests') <> 'yes'
         AND NOT EXISTS (SELECT 1 FROM public.cash_movements m WHERE m.customer_id = p_customer AND m.id = p_movement_id AND m.void_requested_by = p_actor)) THEN$new$);
  PERFORM public.pos_patch_function('public.pos_cash_movement_void_reject(uuid,text,text)',
    $old$IF NOT EXISTS (
    SELECT 1 FROM public.pos_users
     WHERE customer_id = p_customer AND id = p_actor AND role = 'OWNER'
  ) THEN$old$,
    $new$IF public.pos_may(p_customer, p_actor, 'cash_void') <> 'yes' OR public.pos_may(p_customer, p_actor, 'approve_requests') <> 'yes' THEN$new$);
  PERFORM public.pos_patch_function('public.pos_cash_movement_void_request(uuid,text,text,text)',
    $old$IF public.pos_bulk_order_is_owner(p_customer, p_actor) THEN$old$,
    $new$IF public.pos_may(p_customer, p_actor, 'cash_void') = 'yes' THEN$new$);
  PERFORM public.pos_patch_function('public.pos_purchase_void_core(uuid,text,text,text,integer)',
    $old$IF NOT public.pos_bulk_order_is_owner(p_customer, p_user) THEN$old$,
    $new$IF public.pos_may(p_customer, p_user, 'purchase_void') <> 'yes' THEN$new$);
  PERFORM public.pos_patch_function('public.pos_purchase_void_decide(uuid,text,text,boolean,integer)',
    $old$IF NOT public.pos_bulk_order_is_owner(p_customer, p_user) THEN$old$,
    $new$IF public.pos_may(p_customer, p_user, 'purchase_void') <> 'yes'
     OR (public.pos_may(p_customer, p_user, 'approve_requests') <> 'yes'
         AND NOT EXISTS (SELECT 1 FROM public.direct_purchases d WHERE d.customer_id = p_customer AND d.void_request_id = p_request_id AND d.void_requested_by = p_user)) THEN$new$);
  PERFORM public.pos_patch_function('public.pos_pay_workers(uuid,text,bigint,text,text)',
    $old$IF v_role IS DISTINCT FROM 'OWNER' THEN$old$,
    $new$IF public.pos_may(p_customer, p_user, 'pay_workers') <> 'yes' THEN$new$);
  PERFORM public.pos_patch_function('public.pos_save_shop_profile(uuid,text,jsonb)',
    $old$IF NOT EXISTS (
    SELECT 1 FROM public.pos_users pu
    WHERE pu.customer_id = p_customer AND pu.id = p_user
      AND pu.role = 'OWNER' AND pu.active AND pu.deleted_at IS NULL
  ) THEN$old$,
    $new$IF public.pos_may(p_customer, p_user, 'shop_details') <> 'yes' AND public.pos_may(p_customer, p_user, 'banks') <> 'yes' THEN$new$);
  PERFORM public.pos_patch_function('public.pos_swap_collect_later_base(uuid,text,text,jsonb,jsonb,jsonb)',
    $old$IF NOT EXISTS (
    SELECT 1 FROM public.pos_users pu
    WHERE pu.customer_id = p_customer AND pu.id = p_user
      AND pu.role = 'OWNER' AND pu.active AND pu.deleted_at IS NULL
  ) THEN$old$,
    $new$IF public.pos_may(p_customer, p_user, 'pickup_swap') <> 'yes' THEN$new$);
  PERFORM public.pos_patch_function('public.pos_swap_collect_later_base(uuid,text,text,jsonb,jsonb,jsonb)',
    $old$PERFORM public.pos_require_feature(p_customer, p_user, 'pickups');$old$,
    $new$$new$);
  PERFORM public.pos_patch_function('public.pos_list_inventory_conflicts(uuid,text,text,integer)',
    $old$IF NOT EXISTS (
    SELECT 1 FROM public.pos_users
    WHERE customer_id = p_customer
      AND id = p_user
      AND role = 'OWNER'
      AND active = true
      AND deleted_at IS NULL
  ) THEN$old$,
    $new$IF public.pos_may(p_customer, p_user, 'conflicts') <> 'yes' THEN$new$);
  PERFORM public.pos_patch_function('public.pos_resolve_inventory_conflict(uuid,text,text,bigint,text)',
    $old$IF NOT EXISTS (
    SELECT 1 FROM public.pos_users
    WHERE customer_id = p_customer
      AND id = p_user
      AND role = 'OWNER'
      AND active = true
      AND deleted_at IS NULL
  ) THEN$old$,
    $new$IF public.pos_may(p_customer, p_user, 'conflicts') <> 'yes' THEN$new$);
  PERFORM public.pos_patch_function('public.pos_purchase_edit_base(uuid,text,jsonb)',
    $old$PERFORM public.pos_require_feature(p_customer, p_user, 'inventory');$old$,
    $new$IF public.pos_may(p_customer, p_user, 'purchase_lower') <> 'yes' THEN
    PERFORM public.pos_require_action(p_customer, p_user, 'purchase_edit');
  END IF;$new$);
  PERFORM public.pos_patch_function('public.pos_add_cash_movement(uuid,text,text,text,bigint,text,text,text,text)',
    $old$PERFORM public.pos_require_feature(p_customer, p_user, 'register');$old$,
    $new$PERFORM public.pos_require_action(p_customer, p_user,
    CASE WHEN p_purpose = 'WORKERS_PAY' THEN 'pay_workers'
         WHEN p_type = 'DEPOSIT' THEN 'cash_in' ELSE 'cash_out' END);$new$);
  PERFORM public.pos_patch_function('public.pos_record_pickup(uuid,text,text,jsonb)',
    $old$PERFORM public.pos_require_feature(p_customer, p_user, 'pickups');$old$,
    $new$IF public.pos_may(p_customer, p_user, 'pickup_give') <> 'yes' THEN
    PERFORM public.pos_require_feature(p_customer, p_user, 'pickups');
    PERFORM public.pos_require_action(p_customer, p_user, 'pickup_give');
  END IF;$new$);
  PERFORM public.pos_patch_function('public.pos_send_pickup_to_warehouse(uuid,text,text,jsonb,text)',
    $old$PERFORM public.pos_require_feature(p_customer, p_user, 'pickups');$old$,
    $new$IF public.pos_may(p_customer, p_user, 'pickup_send') <> 'yes' THEN
    PERFORM public.pos_require_feature(p_customer, p_user, 'pickups');
    PERFORM public.pos_require_action(p_customer, p_user, 'pickup_send');
  END IF;$new$);
  PERFORM public.pos_patch_function('public.pos_cancel_pickup_remainder(uuid,text,text,jsonb,text,text,text,bigint)',
    $old$PERFORM public.pos_require_feature(p_customer, p_user, 'pickups');$old$,
    $new$IF public.pos_may(p_customer, p_user, 'pickup_refund') <> 'yes' THEN
    PERFORM public.pos_require_feature(p_customer, p_user, 'pickups');
    PERFORM public.pos_require_action(p_customer, p_user, 'pickup_refund');
  END IF;$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_release(uuid,text,text)',
    $old$PERFORM public.pos_require_feature(p_customer, p_actor, 'bulk_orders');$old$,
    $new$IF public.pos_may(p_customer, p_actor, 'faktur_release') <> 'yes' THEN
    PERFORM public.pos_require_feature(p_customer, p_actor, 'bulk_orders');
    PERFORM public.pos_require_action(p_customer, p_actor, 'faktur_release');
  END IF;$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_archive(uuid,text,text)',
    $old$PERFORM public.pos_require_feature(p_customer, p_actor, 'bulk_orders');$old$,
    $new$IF public.pos_may(p_customer, p_actor, 'faktur_archive') <> 'yes' THEN
    PERFORM public.pos_require_feature(p_customer, p_actor, 'bulk_orders');
    PERFORM public.pos_require_action(p_customer, p_actor, 'faktur_archive');
  END IF;$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_set_rest_moved(uuid,text,text,boolean)',
    $old$IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN$old$,
    $new$IF public.pos_may(p_customer, p_actor, 'faktur_rest_moved') <> 'yes' THEN$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_unrelease(uuid,text,text)',
    $old$IF NOT public.pos_bulk_order_is_owner(p_customer, p_actor) THEN$old$,
    $new$IF public.pos_may(p_customer, p_actor, 'faktur_unrelease') <> 'yes' THEN$new$);
  PERFORM public.pos_patch_function('public.pos_faktur_pay(uuid,text,text,bigint,bigint,boolean,text,text)',
    $old$IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN$old$,
    $new$IF public.pos_may(p_customer, p_actor, 'faktur_paid') <> 'yes' THEN$new$);
  PERFORM public.pos_patch_function('public.pos_faktur_undo_pay(uuid,text,text)',
    $old$IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN$old$,
    $new$IF public.pos_may(p_customer, p_actor, 'faktur_undo_paid') <> 'yes' THEN$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_pay_core(uuid,text,jsonb,boolean)',
    $old$IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN
    IF v_kind <> 'REFUND'$old$,
    $new$IF public.pos_may(p_customer, p_actor, (CASE v_kind WHEN 'UNDO' THEN 'faktur_undo_paid' ELSE 'faktur_paid' END)) <> 'yes' THEN
    IF v_kind <> 'REFUND'$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_pay_core(uuid,text,jsonb,boolean)',
    $old$ELSE
    IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN
      IF v_amount$old$,
    $new$ELSE
    IF public.pos_may(p_customer, p_actor, 'faktur_paid') <> 'yes' THEN
      IF v_amount$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_cancel_lines(uuid,text,text,jsonb,text,text,bigint)',
    $old$IF v_cancel_all THEN
    IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN RAISE EXCEPTION 'Only an active owner can do this.'; END IF;
  ELSE
    PERFORM public.pos_require_any_feature(p_customer,p_actor,ARRAY['bulk_orders','pickups']);$old$,
    $new$IF v_cancel_all THEN
    IF public.pos_may(p_customer, p_actor, 'faktur_cancel') <> 'yes' THEN RAISE EXCEPTION 'Only an active owner can do this.'; END IF;
  ELSIF public.pos_may(p_customer, p_actor, 'pickup_refund') <> 'yes' THEN
    -- A stored No or Ask holds; without one the Faktur page tick is enough, as before.
    IF EXISTS (SELECT 1 FROM public.pos_users u WHERE u.customer_id = p_customer AND u.id = p_actor
        AND u.permissions ?| ARRAY['pickup_refund:ask', 'pickup_refund:no']) THEN
      PERFORM public.pos_require_action(p_customer, p_actor, 'pickup_refund');
    END IF;
    PERFORM public.pos_require_feature(p_customer, p_actor, 'bulk_orders');$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_cancel_lines(uuid,text,text,jsonb,text,text,bigint)',
    $old$THEN RAISE EXCEPTION 'This faktur is in history.'; END IF;
        IF NOT public.pos_bulk_order_is_owner(p_customer,p_actor) THEN RAISE EXCEPTION 'Only an active owner can do this.'; END IF;$old$,
    $new$THEN RAISE EXCEPTION 'This faktur is in history.'; END IF;
        IF public.pos_may(p_customer, p_actor, 'faktur_cancel') <> 'yes' THEN RAISE EXCEPTION 'Only an active owner can do this.'; END IF;$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_take_core(uuid,text,jsonb,boolean)',
    $old$IF NOT v_owner THEN
      RAISE EXCEPTION 'Only an active owner can return faktur goods.';$old$,
    $new$IF public.pos_may(p_customer, p_actor, 'give_undo') <> 'yes' THEN
      RAISE EXCEPTION 'Only an active owner can return faktur goods.';$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_save_core(uuid,text,jsonb,boolean)',
    $old$v_owner       boolean;$old$,
    $new$v_owner       boolean;
  v_price       boolean;
  v_released    boolean;$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_save_core(uuid,text,jsonb,boolean)',
    $old$v_owner := public.pos_bulk_order_is_owner(p_customer, p_actor);$old$,
    $new$v_owner := public.pos_bulk_order_is_owner(p_customer, p_actor);
  v_price := public.pos_may(p_customer, p_actor, 'faktur_price') = 'yes';
  v_released := public.pos_may(p_customer, p_actor, 'faktur_edit_released') = 'yes';$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_save_core(uuid,text,jsonb,boolean)',
    $old$IF NOT v_owner THEN
        RAISE EXCEPTION 'Only the owner can create$old$,
    $new$IF NOT v_released THEN
        RAISE EXCEPTION 'Only the owner can create$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_save_core(uuid,text,jsonb,boolean)',
    $old$CASE WHEN v_owner THEN NULLIF(v_bo->>'rest_moved_at','')::timestamptz END,
      CASE WHEN v_owner AND$old$,
    $new$CASE WHEN public.pos_may(p_customer, p_actor, 'faktur_rest_moved') = 'yes' THEN NULLIF(v_bo->>'rest_moved_at','')::timestamptz END,
      CASE WHEN public.pos_may(p_customer, p_actor, 'faktur_rest_moved') = 'yes' AND$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_save_core(uuid,text,jsonb,boolean)',
    $old$IF NOT v_owner THEN
    PERFORM public.pos_require_any_feature(p_customer, p_actor, ARRAY['bulk_orders','pickups']);
    IF v_status IS DISTINCT FROM v_existing.status
       OR v_cancelled_at IS DISTINCT FROM v_existing.cancelled_at
       OR (v_existing.released_at IS NOT NULL AND (
         v_released_at IS DISTINCT FROM v_existing.released_at
         OR v_released_by IS DISTINCT FROM v_existing.released_by
         OR v_pos_customer$old$,
    $new$IF NOT v_owner THEN
    PERFORM public.pos_require_any_feature(p_customer, p_actor, ARRAY['bulk_orders','pickups']);
    IF ((v_status IS DISTINCT FROM v_existing.status
         OR v_cancelled_at IS DISTINCT FROM v_existing.cancelled_at)
        AND public.pos_may(p_customer, p_actor, 'faktur_cancel') <> 'yes')
       OR (v_bo ? 'rest_moved_at' AND (NOT p_from_sync OR NULLIF(v_bo->>'rest_moved_at','') IS NOT NULL) AND NULLIF(v_bo->>'rest_moved_at','')::timestamptz IS DISTINCT FROM v_existing.rest_moved_at
           AND public.pos_may(p_customer, p_actor, 'faktur_rest_moved') <> 'yes')
       OR (v_existing.released_at IS NOT NULL
         AND (v_released_at IS DISTINCT FROM v_existing.released_at
           OR v_released_by IS DISTINCT FROM v_existing.released_by)
         AND NOT v_released
         AND NOT (v_released_at IS NULL AND public.pos_may(p_customer, p_actor, 'faktur_unrelease') = 'yes'))
       OR (NOT v_released AND v_existing.released_at IS NOT NULL AND (
         v_pos_customer$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_save_core(uuid,text,jsonb,boolean)',
    $old$       OR (v_bo ? 'rest_moved_at' AND (NOT p_from_sync OR NULLIF(v_bo->>'rest_moved_at','') IS NOT NULL) AND NULLIF(v_bo->>'rest_moved_at','')::timestamptz IS DISTINCT FROM v_existing.rest_moved_at)
       OR (v_existing.released_at IS NOT NULL AND (
         COALESCE$old$,
    $new$       OR (NOT v_released AND v_existing.released_at IS NOT NULL AND (
         COALESCE$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_save_core(uuid,text,jsonb,boolean)',
    $old$IF NOT v_owner AND v_bo->>'archived_at' IS NOT NULL THEN
    PERFORM public.pos_require_feature(p_customer,p_actor,'bulk_orders');$old$,
    $new$IF v_bo->>'archived_at' IS NOT NULL AND v_existing.archived_at IS NULL THEN
    PERFORM public.pos_require_action(p_customer, p_actor, 'faktur_archive');$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_save_core(uuid,text,jsonb,boolean)',
    $old$rest_moved_at = CASE WHEN v_owner AND v_bo ? 'rest_moved_at'$old$,
    $new$rest_moved_at = CASE WHEN public.pos_may(p_customer, p_actor, 'faktur_rest_moved') = 'yes' AND v_bo ? 'rest_moved_at'$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_save_core(uuid,text,jsonb,boolean)',
    $old$rest_moved_by = CASE WHEN v_owner AND v_bo ? 'rest_moved_at'$old$,
    $new$rest_moved_by = CASE WHEN public.pos_may(p_customer, p_actor, 'faktur_rest_moved') = 'yes' AND v_bo ? 'rest_moved_at'$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_save_core(uuid,text,jsonb,boolean)',
    $old$CASE WHEN v_owner OR p_from_sync
             THEN$old$,
    $new$CASE WHEN v_price OR p_from_sync
             THEN$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_save_core(uuid,text,jsonb,boolean)',
    $old$IF NOT v_owner AND v_cancel < v_lrow.cancelled_milliunits THEN$old$,
    $new$IF public.pos_may(p_customer, p_actor, 'faktur_cancel') <> 'yes' AND v_cancel < v_lrow.cancelled_milliunits THEN$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_save_core(uuid,text,jsonb,boolean)',
    $old$AND (NOT v_owner OR
$old$,
    $new$AND (NOT v_price OR
$new$);
  PERFORM public.pos_patch_function('public.pos_bulk_order_save_core(uuid,text,jsonb,boolean)',
    $old$WHEN v_owner OR p_from_sync
        THEN$old$,
    $new$WHEN v_price OR p_from_sync
        THEN$new$);
  PERFORM public.pos_patch_function('public.pos_salesman_write(uuid,text,text,jsonb)',
    $old$v_owner boolean := public.pos_bulk_order_is_owner(p_customer, p_actor);$old$,
    $new$v_owner boolean := public.pos_may(p_customer, p_actor, 'salesman_paid') = 'yes'; -- pays at once$new$);
  PERFORM public.pos_patch_function('public.pos_salesman_write(uuid,text,text,jsonb)',
    $old$IF p_action IN ('create_salesman_sale', 'release_salesman_sale', 'pay_salesman_sale') THEN
    PERFORM public.pos_require_feature(p_customer, p_actor, 'salesman');
  ELSIF$old$,
    $new$IF p_action IN ('create_salesman_sale', 'release_salesman_sale') THEN
    IF public.pos_may(p_customer, p_actor, 'salesman_sell') <> 'yes' THEN
      PERFORM public.pos_require_feature(p_customer, p_actor, 'salesman');
      PERFORM public.pos_require_action(p_customer, p_actor, 'salesman_sell');
    END IF;
  ELSIF p_action = 'pay_salesman_sale' THEN
    IF public.pos_may(p_customer, p_actor, 'salesman_paid') = 'no' THEN
      PERFORM public.pos_require_feature(p_customer, p_actor, 'salesman');
      PERFORM public.pos_require_action(p_customer, p_actor, 'salesman_paid');
    END IF;
  ELSIF$new$);
  PERFORM public.pos_patch_function('public.pos_salesman_write(uuid,text,text,jsonb)',
    $old$ELSE
    PERFORM public.pos_salesman_require_owner(p_customer, p_actor);
  END IF;$old$,
    $new$ELSIF public.pos_may(p_customer, p_actor, CASE
      WHEN p_action IN ('save_salesman_item', 'adjust_salesman_item') THEN 'salesman_items'
      WHEN p_action = 'edit_salesman_sale' THEN 'salesman_edit'
      WHEN p_action = 'cancel_salesman_sale' THEN 'salesman_cancel'
      WHEN p_action IN ('approve_salesman_payment', 'reject_salesman_payment') THEN 'salesman_paid'
      WHEN p_action = 'undo_give_salesman_sale' THEN 'give_undo'
      ELSE 'salesman_undo' END) <> 'yes'
     OR (p_action IN ('approve_salesman_payment', 'reject_salesman_payment')
         AND public.pos_may(p_customer, p_actor, 'approve_requests') <> 'yes')
     OR p_action NOT IN ('save_salesman_item', 'adjust_salesman_item', 'edit_salesman_sale',
         'cancel_salesman_sale', 'approve_salesman_payment', 'reject_salesman_payment',
         'undo_give_salesman_sale', 'undo_salesman_payment', 'return_salesman_sale') THEN
    PERFORM public.pos_salesman_require_owner(p_customer, p_actor);
  END IF;$new$);
  PERFORM public.pos_patch_function('public.pos_salesman_sync_row(uuid,text,text,text,jsonb)',
    $old$ELSIF p_type NOT IN ('salesman_customer', 'salesman_sale') AND NOT v_owner THEN$old$,
    $new$ELSIF p_type NOT IN ('salesman_customer', 'salesman_sale', 'salesman_payment') AND NOT v_owner
      AND public.pos_may(p_customer, p_actor,
        CASE WHEN p_type = 'salesman_return' THEN 'salesman_undo' ELSE 'salesman_items' END) <> 'yes' THEN$new$);
  PERFORM public.pos_patch_function('public.pos_salesman_sync_row(uuid,text,text,text,jsonb)',
    $old$v_status := CASE WHEN v_owner THEN r->>'status' ELSE 'PENDING' END;$old$,
    $new$v_status := CASE WHEN public.pos_may(p_customer, p_actor, 'salesman_paid') = 'yes' THEN r->>'status' ELSE 'PENDING' END;$new$);
  PERFORM public.pos_patch_function('public.pos_salesman_sync_row(uuid,text,text,text,jsonb)',
    $old$v_undone := CASE WHEN v_owner THEN$old$,
    $new$v_undone := CASE WHEN public.pos_may(p_customer, p_actor, 'salesman_undo') = 'yes' THEN$new$);
  PERFORM public.pos_patch_function('public.pos_salesman_sync_row(uuid,text,text,text,jsonb)',
    $old$IF v_rows = 0 AND v_owner AND v_status$old$,
    $new$IF v_rows = 0 AND public.pos_may(p_customer, p_actor, 'salesman_paid') = 'yes' AND public.pos_may(p_customer, p_actor, 'approve_requests') = 'yes'
       AND v_status$new$);
  PERFORM public.pos_patch_function('public.pos_salesman_sync_row(uuid,text,text,text,jsonb)',
    $old$s.cancelled_at IS NULL AND v_owner THEN$old$,
    $new$s.cancelled_at IS NULL
     AND public.pos_may(p_customer, p_actor, 'salesman_cancel') = 'yes' THEN$new$);
  PERFORM public.pos_patch_function('public.pos_salesman_sync_row(uuid,text,text,text,jsonb)',
    $old$r->>'give_undone_at' IS NOT NULL AND v_owner AND$old$,
    $new$r->>'give_undone_at' IS NOT NULL
     AND public.pos_may(p_customer, p_actor, 'give_undo') = 'yes' AND$new$);
  PERFORM public.pos_patch_function('public.pos_salesman_sync_row(uuid,text,text,text,jsonb)',
    $old$(v_owner OR public.pos_user_has_feature(p_customer, p_actor, 'salesman'))$old$,
    $new$public.pos_may(p_customer, p_actor, 'salesman_sell') = 'yes'$new$);
  PERFORM public.pos_patch_function('public.pos_salesman_sync_row(uuid,text,text,text,jsonb)',
    $old$IF v_owner THEN
    IF v_at > s.updated_at$old$,
    $new$IF public.pos_may(p_customer, p_actor, 'salesman_edit') = 'yes' THEN
    IF v_at > s.updated_at$new$);
  PERFORM public.pos_patch_function('public.pos_salesman_book(uuid,text)',
    $old$IF public.pos_bulk_order_is_owner(p_customer, p_actor) THEN$old$,
    $new$IF public.pos_bulk_order_is_owner(p_customer, p_actor) OR EXISTS (
      SELECT 1 FROM public.pos_users u WHERE u.customer_id = p_customer AND u.id = p_actor
        AND u.permissions ?& ARRAY['cost_profit', 'salesman_items:yes']) THEN$new$);
  PERFORM public.pos_patch_function('public.pos_undo_give_picklist_item(uuid,text,text,text,integer)',
    $old$PERFORM public.pos_salesman_require_owner(p_customer, p_actor);$old$,
    $new$IF public.pos_may(p_customer, p_actor, 'give_undo') <> 'yes' THEN
    PERFORM public.pos_salesman_require_owner(p_customer, p_actor);
  END IF;$new$);
  PERFORM public.pos_patch_function('public.pos_undo_pickup(uuid,text,text,text,bigint)',
    $old$PERFORM public.pos_salesman_require_owner(p_customer, p_actor);$old$,
    $new$IF public.pos_may(p_customer, p_actor, 'give_undo') <> 'yes' THEN
    PERFORM public.pos_salesman_require_owner(p_customer, p_actor);
  END IF;$new$);
END $do$;

-- Item 4: what arrives by sync holds the same rights as pos-api.
CREATE FUNCTION public.pos_item_price(p_customer uuid, p_product text, p_factor bigint) RETURNS bigint
LANGUAGE sql STABLE SET search_path TO '' AS $$
  WITH chain AS (SELECT public.pos_product_unit_factors(p_customer, p_product) AS f),
  at AS (SELECT greatest(COALESCE(array_length(f, 1) - array_position(f, p_factor), 0), 0) AS i FROM chain)
  SELECT public.pos_bulk_line_price(p_customer, p_product,
    CASE WHEN at.i = 0 THEN p.unit
         ELSE COALESCE(NULLIF(p.pack_units_json, ''), '[]')::jsonb->(at.i - 1)->>'unit' END,
    p_factor, false)
  FROM public.pos_products p, at WHERE p.customer_id = p_customer AND p.id = p_product
$$;

-- The rights a synced record holds, worked out from the stored rows. A sale
-- and a cash in or out already happened, so their own keys are not asked here.
CREATE FUNCTION public.pos_sync_require(p_customer uuid, p_user text, p_entity text, p_id text, p_payload jsonb)
RETURNS void LANGUAGE plpgsql STABLE SET search_path TO '' AS $$
DECLARE
  d jsonb; o record; l jsonb; v_factor bigint; v_qty bigint; v_price bigint;
  v_total bigint := 0; v_lowered boolean := false; v_more boolean := false;
  v_lower text; v_old jsonb := '{}'; v_new jsonb := '{}'; k text;
BEGIN
  -- Without the page the branch refuses, with its own words.
  IF p_entity IN ('store', 'product_image', 'stock_operation', 'direct_purchase', 'product')
     AND NOT public.pos_user_has_any_feature(p_customer, p_user,
       CASE WHEN p_entity = 'product' THEN ARRAY['pos', 'inventory'] ELSE ARRAY['inventory'] END) THEN
    RETURN;
  END IF;
  IF p_entity = 'pos_customer' THEN
    d := p_payload->'customer';
    SELECT * INTO o FROM public.pos_customers WHERE customer_id = p_customer AND id = p_id;
    IF NOT FOUND THEN
      IF NOT public.pos_may_add_customer(p_customer, p_user) THEN
        PERFORM public.pos_require_action(p_customer, p_user, 'customer_save');
      END IF;
    ELSIF o.updated_at IS NULL OR COALESCE(NULLIF(d->>'updated_at', '')::timestamptz, now()) > o.updated_at THEN
      IF NULLIF(d->>'deleted_at', '') IS NOT NULL AND o.deleted_at IS NULL THEN
        PERFORM public.pos_require_action(p_customer, p_user, 'customer_delete');
      ELSIF (o.deleted_at IS NOT NULL AND NULLIF(d->>'deleted_at', '') IS NULL)
         OR (p_id NOT IN ('walk-in', 'giveaway') AND (
              COALESCE(o.name, '') <> COALESCE(d->>'name', '')
              OR COALESCE(o.phone, '') <> COALESCE(d->>'phone', '')))
         OR COALESCE(o.notes, '') <> COALESCE(d->>'notes', '') THEN
        PERFORM public.pos_require_action(p_customer, p_user, 'customer_save');
      END IF;
    END IF;

  ELSIF p_entity = 'sale_edit' THEN
    IF jsonb_typeof(p_payload->'after_json') = 'string' THEN
      d := (p_payload->>'after_json')::jsonb;
    ELSE
      d := COALESCE(p_payload->'after_json', p_payload);
    END IF;
    SELECT * INTO o FROM public.sales WHERE customer_id = p_customer AND id = p_payload->>'sale_id';
    IF NOT FOUND OR jsonb_typeof(d->'lines') IS DISTINCT FROM 'array'
       OR EXISTS (SELECT 1 FROM public.sale_revisions
         WHERE customer_id = p_customer AND id = p_payload->>'revision_id') THEN
      RETURN;
    END IF;
    SELECT COALESCE(jsonb_object_agg(x.product_id, x.q), '{}') INTO v_old FROM (
      SELECT i.product_id, sum(round(i.billing_quantity_milliunits::numeric
               * COALESCE(NULLIF(i.unit_factor_milliunits, 0), 1000) / 1000)) AS q
      FROM public.sale_items i WHERE i.customer_id = p_customer AND i.sale_id = o.id
      GROUP BY i.product_id) x;
    FOR l IN SELECT * FROM jsonb_array_elements(d->'lines') LOOP
      v_qty := COALESCE((l->>'billing_quantity_milliunits')::bigint, (l->>'quantity_milliunits')::bigint, 0);
      v_price := COALESCE((l->>'unit_price_snapshot_minor_units')::bigint, (l->>'unit_price_minor_units')::bigint, 0);
      v_factor := COALESCE(NULLIF((l->>'unit_factor_milliunits')::bigint, 0), 1000);
      v_total := v_total + round(v_qty::numeric * v_price / 1000);
      k := l->>'product_id';
      v_new := v_new || jsonb_build_object(k,
        COALESCE((v_new->>k)::numeric, 0) + round(v_qty::numeric * v_factor / 1000));
      IF v_old ? k AND NOT EXISTS (SELECT 1 FROM public.sale_items i
          WHERE i.customer_id = p_customer AND i.sale_id = o.id AND i.product_id = k
            AND i.unit_price_snapshot_minor_units = v_price) THEN
        v_more := true;
      END IF;
    END LOOP;
    FOR k IN SELECT jsonb_object_keys(v_old || v_new) LOOP
      IF COALESCE((v_new->>k)::numeric, 0) < COALESCE((v_old->>k)::numeric, 0) THEN v_lowered := true; END IF;
      IF COALESCE((v_new->>k)::numeric, 0) > COALESCE((v_old->>k)::numeric, 0) THEN v_more := true; END IF;
    END LOOP;
    v_lowered := v_lowered OR v_total < o.total_minor_units;
    v_lower := CASE WHEN upper(COALESCE(p_payload->>'kind', d->>'kind', '')) = 'RETURN'
                    THEN 'sale_return' ELSE 'sale_lower' END;
    IF v_lowered THEN PERFORM public.pos_require_action(p_customer, p_user, v_lower); END IF;
    -- Anything that is not only smaller is an edit, a moved payment too.
    IF v_more OR NOT v_lowered THEN PERFORM public.pos_require_action(p_customer, p_user, 'sale_edit'); END IF;

  ELSIF p_entity = 'sale_pickup' THEN
    d := p_payload->'sale_pickup';
    IF NOT EXISTS (SELECT 1 FROM public.sale_pickups WHERE customer_id = p_customer AND id = p_id) THEN
      CASE upper(d->>'kind')
        WHEN 'UNDO_PICKUP' THEN PERFORM public.pos_require_action(p_customer, p_user, 'give_undo');
        WHEN 'CANCEL' THEN PERFORM public.pos_require_action(p_customer, p_user, 'pickup_refund');
        ELSE
          IF public.pos_may(p_customer, p_user, 'pickup_send') <> 'yes' THEN
            PERFORM public.pos_require_action(p_customer, p_user, 'pickup_give');
          END IF;
      END CASE;
    END IF;

  ELSIF p_entity = 'void_request' THEN
    IF NOT EXISTS (SELECT 1 FROM public.void_requests WHERE customer_id = p_customer AND id = p_id)
       AND public.pos_may(p_customer, p_user, 'sale_void') = 'no' THEN
      PERFORM public.pos_require_action(p_customer, p_user, 'sale_void');
    END IF;

  ELSIF p_entity = 'purchase_void_request' THEN
    IF public.pos_may(p_customer, p_user, 'purchase_void') = 'no' THEN
      PERFORM public.pos_require_action(p_customer, p_user, 'purchase_void');
    END IF;

  ELSIF p_entity = 'direct_purchase' THEN
    IF NOT EXISTS (SELECT 1 FROM public.direct_purchases WHERE customer_id = p_customer AND id = p_id) THEN
      PERFORM public.pos_require_action(p_customer, p_user, 'purchase_add');
    END IF;

  ELSIF p_entity = 'workers_pay_entry' THEN
    IF p_payload->'workers_pay_entry'->>'kind' IN ('PAYOUT', 'PAYOUT_VOID')
       AND NOT EXISTS (SELECT 1 FROM public.workers_pay_entries WHERE customer_id = p_customer AND id = p_id) THEN
      PERFORM public.pos_require_action(p_customer, p_user, 'pay_workers');
    END IF;

  ELSIF p_entity IN ('bulk_customer', 'faktur_city', 'bulk_customer_price') THEN
    PERFORM public.pos_require_action(p_customer, p_user, 'faktur_customers');

  ELSIF p_entity = 'shop_profile' THEN
    d := p_payload->'shop_profile';
    SELECT to_jsonb(s) INTO l FROM public.shop_profile s WHERE s.customer_id = p_customer AND s.id = 'shop';
    IF COALESCE(d->>'banks', '') <> COALESCE(l->>'banks', '') THEN
      PERFORM public.pos_require_action(p_customer, p_user, 'banks');
    END IF;
    IF EXISTS (SELECT 1 FROM unnest(ARRAY['name','phone','address','tin','footer_note','logo_base64']) f
               WHERE COALESCE(d->>f, '') <> COALESCE(l->>f, '')) THEN
      PERFORM public.pos_require_action(p_customer, p_user, 'shop_details');
    END IF;

  ELSIF p_entity = 'product' THEN
    d := p_payload->'product';
    SELECT to_jsonb(p), p.updated_at INTO o FROM public.pos_products p
    WHERE p.customer_id = p_customer AND p.id = p_id;
    IF NOT FOUND THEN
      PERFORM public.pos_require_action(p_customer, p_user, 'item_add');
    ELSIF o.updated_at IS NULL OR COALESCE((d->>'updated_at')::timestamptz, now()) > o.updated_at THEN
      l := o.to_jsonb;
      IF EXISTS (SELECT 1 FROM unnest(ARRAY['selling_price_minor_units','discount_price_minor_units','workers_price_minor_units']) f
                 WHERE d ? f AND COALESCE((d->>f)::bigint, 0) <> COALESCE((l->>f)::bigint, 0))
         OR (d ? 'pack_units_json' AND public.pos_pack_part(d->>'pack_units_json', true)
             <> public.pos_pack_part(l->>'pack_units_json', true)) THEN
        PERFORM public.pos_require_action(p_customer, p_user, 'item_price');
      END IF;
      IF EXISTS (SELECT 1 FROM unnest(ARRAY['name','code','category','unit']) f
                 WHERE d ? f AND btrim(COALESCE(d->>f, '')) <> btrim(COALESCE(l->>f, '')))
         OR (d ? 'pack_units_json' AND public.pos_pack_part(d->>'pack_units_json', false)
             <> public.pos_pack_part(l->>'pack_units_json', false)) THEN
        PERFORM public.pos_require_action(p_customer, p_user, 'item_edit');
      END IF;
      IF d ? 'is_active' AND (d->>'is_active') IN ('0', 'false') IS DISTINCT FROM NOT COALESCE((l->>'is_active') NOT IN ('0', 'false'), true) THEN
        PERFORM public.pos_require_action(p_customer, p_user, 'item_delete');
      END IF;
    END IF;

  ELSIF p_entity = 'product_image' THEN
    d := p_payload->'product_image';
    -- The same photo again, or one for an item not there yet, asks nothing.
    IF EXISTS (SELECT 1 FROM public.pos_products WHERE customer_id = p_customer AND id = d->>'product_id')
       AND NOT EXISTS (SELECT 1 FROM public.product_images i WHERE i.customer_id = p_customer
         AND i.product_id = d->>'product_id' AND i.image_id = COALESCE(NULLIF(d->>'image_id', ''), 'primary')
         AND (i.updated_at >= COALESCE((d->>'updated_at')::timestamptz, now())
           OR (i.image_data IS NOT DISTINCT FROM NULLIF(d->>'image_data', '')
             AND (i.deleted_at IS NULL) = (NULLIF(d->>'deleted_at', '') IS NULL))))
       AND public.pos_may(p_customer, p_user, 'item_add') <> 'yes' THEN
      PERFORM public.pos_require_action(p_customer, p_user, 'item_edit');
    END IF;

  ELSIF p_entity = 'store' THEN
    d := p_payload->'store';
    SELECT * INTO o FROM public.stores WHERE customer_id = p_customer AND id = p_id;
    IF NOT FOUND OR (COALESCE(NULLIF(d->>'updated_at', '')::timestamptz, now()) > o.updated_at
         AND (o.name <> d->>'name' OR (o.deleted_at IS NULL) <> (NULLIF(d->>'deleted_at', '') IS NULL))) THEN
      PERFORM public.pos_require_action(p_customer, p_user, 'store_edit');
    END IF;

  ELSIF p_entity = 'stock_operation' THEN
    d := p_payload->'stock_operation';
    IF d->>'source_kind' = 'PICKUP_CANCEL' OR EXISTS (SELECT 1 FROM public.stock_operations
        WHERE customer_id = p_customer AND id = p_id) THEN
      RETURN;
    END IF;
    IF d->>'kind' = 'TRANSFER' THEN
      PERFORM public.pos_require_action(p_customer, p_user, 'stock_move');
    ELSIF d->>'kind' = 'STOCKTAKE' THEN
      PERFORM public.pos_require_action(p_customer, p_user, 'stocktake');
    ELSIF d->>'kind' = 'ADJUSTMENT' AND NULLIF(d->>'source_kind', '') IS NULL THEN
      FOR k IN SELECT DISTINCT m->>'kind' FROM jsonb_array_elements(COALESCE(p_payload->'stock_movements', '[]')) m LOOP
        IF k = 'ADJUSTMENT_IN' THEN PERFORM public.pos_require_action(p_customer, p_user, 'stock_raise');
        ELSIF k = 'ADJUSTMENT_OUT' THEN PERFORM public.pos_require_action(p_customer, p_user, 'stock_lower');
        END IF;
      END LOOP;
    END IF;
  END IF;
END $$;

-- The units of a pack list, or their prices.
CREATE FUNCTION public.pos_pack_part(p_json text, p_prices boolean) RETURNS jsonb
LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$
  SELECT COALESCE(jsonb_agg(CASE WHEN p_prices
      THEN to_jsonb(COALESCE((u->>'price_minor_units')::bigint, 0))
      ELSE jsonb_build_array(u->>'unit', COALESCE(u->>'per_previous', u->>'factor'), u->'quantity') END ORDER BY n), '[]')
  FROM jsonb_array_elements(COALESCE(NULLIF(p_json, ''), '[]')::jsonb) WITH ORDINALITY x(u, n)
$$;

-- One audit row for what a person did offline without the right for it.
CREATE FUNCTION public.pos_note_without_right(p_customer uuid, p_user text, p_entity text, p_id text)
RETURNS void LANGUAGE plpgsql SET search_path TO '' AS $$
DECLARE
  who text; s record; i record; m record; v_price bigint; v_loan bigint; v_goods text;
  money constant text := 'FM999,999,999,990.00';
BEGIN
  SELECT username INTO who FROM public.pos_users WHERE customer_id = p_customer AND id = p_user;
  IF p_entity = 'cash_movement' THEN
    SELECT * INTO m FROM public.cash_movements WHERE customer_id = p_customer AND id = p_id;
    IF NOT FOUND OR public.pos_may(p_customer, p_user,
        CASE WHEN m.type = 'DEPOSIT' THEN 'cash_in' ELSE 'cash_out' END) = 'yes' THEN
      RETURN;
    END IF;
    PERFORM public.pos_audit_write(p_customer, p_user, 'CASH_WITHOUT_RIGHT', format('%s %s: %s Br', who,
      CASE WHEN m.type = 'DEPOSIT' THEN 'put cash in' ELSE 'took cash out' END,
      to_char(m.amount_minor_units / 100.0, money)));
    RETURN;
  END IF;
  SELECT * INTO s FROM public.sales WHERE customer_id = p_customer AND id = p_id;
  IF NOT FOUND THEN RETURN; END IF;
  IF s.credit_customer_id = 'giveaway' THEN
    IF public.pos_may(p_customer, p_user, 'giveaway') <> 'yes' THEN
      SELECT string_agg(format('%s %s of %s', trim_scale(x.billing_quantity_milliunits / 1000.0),
               COALESCE(CASE WHEN x.pos = 0 THEN p.unit
                 ELSE COALESCE(NULLIF(p.pack_units_json, ''), '[]')::jsonb->(x.pos - 1)->>'unit' END, ''),
               x.product_name_snapshot), ', ') INTO v_goods
      FROM (SELECT si.*, greatest(COALESCE(array_length(f, 1) - array_position(f,
              COALESCE(NULLIF(si.unit_factor_milliunits, 0), 1000)), 0), 0) AS pos
            FROM public.sale_items si, LATERAL public.pos_product_unit_factors(p_customer, si.product_id) f
            WHERE si.customer_id = p_customer AND si.sale_id = p_id) x
      LEFT JOIN public.pos_products p ON p.customer_id = p_customer AND p.id = x.product_id;
      PERFORM public.pos_audit_write(p_customer, p_user, 'SALE_WITHOUT_RIGHT',
        format('%s gave goods away: %s (receipt %s)', who, v_goods, s.receipt_number));
    END IF;
    RETURN;
  END IF;
  SELECT COALESCE(sum(amount_minor_units), 0) INTO v_loan FROM public.sale_payments
  WHERE customer_id = p_customer AND sale_id = p_id AND method = 'LOAN';
  IF v_loan > 0 AND public.pos_may(p_customer, p_user, 'sell_loan') <> 'yes' THEN
    PERFORM public.pos_audit_write(p_customer, p_user, 'SALE_WITHOUT_RIGHT',
      format('%s sold on loan: %s Br (receipt %s)', who, to_char(v_loan / 100.0, money), s.receipt_number));
  END IF;
  IF public.pos_may(p_customer, p_user, 'price_change') <> 'yes' THEN
    FOR i IN SELECT * FROM public.sale_items WHERE customer_id = p_customer AND sale_id = p_id LOOP
      v_price := public.pos_item_price(p_customer, i.product_id, COALESCE(NULLIF(i.unit_factor_milliunits, 0), 1000));
      IF v_price IS NOT NULL AND v_price <> i.unit_price_snapshot_minor_units THEN
        PERFORM public.pos_audit_write(p_customer, p_user, 'SALE_WITHOUT_RIGHT',
          format('%s sold %s %s the price: %s instead of %s Br (receipt %s)', who, i.product_name_snapshot,
            CASE WHEN i.unit_price_snapshot_minor_units < v_price THEN 'below' ELSE 'above' END,
            to_char(i.unit_price_snapshot_minor_units / 100.0, money), to_char(v_price / 100.0, money),
            s.receipt_number));
      END IF;
    END LOOP;
  END IF;
END $$;

DO $do$
DECLARE
  f constant text := 'public.pos_sync_apply_inventory_base(uuid,integer,text)';
  n text;
BEGIN
  PERFORM public.pos_patch_function(f,
    $old$IF rec.entity_type = 'sale' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'pos');$old$,
    $new$PERFORM public.pos_sync_require(p_customer, v_actor_id, rec.entity_type, rec.entity_id, rec.payload);
      IF rec.entity_type = 'sale' THEN
        PERFORM public.pos_require_feature(p_customer, v_actor_id, 'pos');$new$);
  PERFORM public.pos_patch_function(f,
    $old$          v_business_at := public.pos_clamp_business_time(s->>'created_at');$old$,
    $new$          PERFORM public.pos_note_without_right(p_customer, v_actor_id, 'sale', v_sale_result->>'id');
          v_business_at := public.pos_clamp_business_time(s->>'created_at');$new$);
  PERFORM public.pos_patch_function(f,
    $old$        v_move_result := public.pos_add_cash_movement($old$,
    $new$        PERFORM pg_catalog.set_config('pos.synced_cash', '1', true);
        v_move_result := public.pos_add_cash_movement($new$);
  PERFORM public.pos_patch_function(f,
    $old$          v_business_at := public.pos_clamp_business_time(mv->>'created_at');$old$,
    $new$          PERFORM public.pos_note_without_right(p_customer, v_actor_id, 'cash_movement', v_move_result->>'id');
          v_business_at := public.pos_clamp_business_time(mv->>'created_at');$new$);
  PERFORM public.pos_patch_function('public.pos_add_cash_movement(uuid,text,text,text,bigint,text,text,text,text)',
    $old$PERFORM public.pos_require_action(p_customer, p_user,
    CASE WHEN p_purpose = 'WORKERS_PAY' THEN 'pay_workers'
         WHEN p_type = 'DEPOSIT' THEN 'cash_in' ELSE 'cash_out' END);$old$,
    $new$IF p_purpose = 'WORKERS_PAY' THEN
    PERFORM public.pos_require_action(p_customer, p_user, 'pay_workers');
  ELSIF current_setting('pos.synced_cash', true) IS DISTINCT FROM '1' THEN
    PERFORM public.pos_require_action(p_customer, p_user,
      CASE WHEN p_type = 'DEPOSIT' THEN 'cash_in' ELSE 'cash_out' END);
  END IF;$new$);
  -- Owner and tick checks that pos_sync_require now makes.
  PERFORM public.pos_patch_function(f,
    $old$PERFORM public.pos_require_feature(p_customer, v_actor_id, 'pickups');
        sp := rec.payload->'sale_pickup';$old$,
    $new$sp := rec.payload->'sale_pickup';$new$);
  PERFORM public.pos_patch_function(f,
    $old$        IF upper(sp->>'kind') = 'UNDO_PICKUP' THEN
          PERFORM public.pos_salesman_require_owner(p_customer, v_actor_id);
        END IF;
$old$, '');
  PERFORM public.pos_patch_function(f,
    $old$PERFORM public.pos_require_feature(p_customer, v_actor_id, 'pos');
        c := rec.payload->'customer';$old$,
    $new$c := rec.payload->'customer';$new$);
  PERFORM public.pos_patch_function(f,
    $old$          IF v_actor_role IS DISTINCT FROM 'OWNER' THEN
            RAISE EXCEPTION 'Only an owner can remove a customer.';
          END IF;
$old$, '');
  PERFORM public.pos_patch_function(f,
    $old$        IF v_actor_role IS DISTINCT FROM 'OWNER' THEN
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
$old$, '');
  FOREACH n IN ARRAY ARRAY['bulk_customer:bulk-order list', 'faktur_city:faktur cities',
      'bulk_customer_price:bulk-order list'] LOOP
    PERFORM public.pos_patch_function(f, format($o$rec.entity_type = '%s' THEN
        IF v_actor_role IS DISTINCT FROM 'OWNER' THEN
          RAISE EXCEPTION 'Only the owner can change the %s.';
        END IF;
$o$, split_part(n, ':', 1), split_part(n, ':', 2)),
      format($o$rec.entity_type = '%s' THEN
$o$, split_part(n, ':', 1)));
  END LOOP;
  PERFORM public.pos_patch_function(f,
    $old$        IF wp->>'kind' IN ('PAYOUT', 'PAYOUT_VOID')
           AND v_actor_role IS DISTINCT FROM 'OWNER' THEN
          RAISE EXCEPTION 'Only the owner can pay workers.';
        END IF;
$old$, '');
  -- A store's two switches: store_switches passes where only an owner did.
  EXECUTE replace(pg_get_functiondef('public.pos_sync_apply(uuid,integer,text)'::regprocedure),
    'SELECT resolved.role',
    'SELECT CASE WHEN public.pos_may(p_customer, resolved.user_id, ''store_switches'') = ''yes''
        THEN ''OWNER'' ELSE resolved.role END AS role');
END $do$;

REVOKE ALL ON FUNCTION public.pos_item_price(uuid,text,bigint), public.pos_pack_part(text,boolean),
  public.pos_sync_require(uuid,text,text,text,jsonb), public.pos_note_without_right(uuid,text,text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pos_item_price(uuid,text,bigint), public.pos_pack_part(text,boolean),
  public.pos_sync_require(uuid,text,text,text,jsonb), public.pos_note_without_right(uuid,text,text,text) TO service_role;

DROP FUNCTION public.pos_patch_function(text,text,text);

REVOKE ALL ON FUNCTION public.pos_right_rules() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_right_rules() TO service_role;

REVOKE ALL ON FUNCTION public.pos_may(uuid,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_may(uuid,text,text) TO service_role;

REVOKE ALL ON FUNCTION public.pos_require_action(uuid,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_require_action(uuid,text,text) TO service_role;

REVOKE ALL ON FUNCTION public.pos_may_add_customer(uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_may_add_customer(uuid,text) TO service_role;

REVOKE ALL ON FUNCTION public.pos_merge_rights(jsonb,jsonb,boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_merge_rights(jsonb,jsonb,boolean) TO service_role;

REVOKE ALL ON FUNCTION public.pos_json_list(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.pos_json_list(text) TO service_role;
