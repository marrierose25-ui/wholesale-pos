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
