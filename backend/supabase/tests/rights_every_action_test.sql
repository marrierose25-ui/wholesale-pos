\set ON_ERROR_STOP on
-- Every action of the table: the server's own functions and the sync rights
-- check refuse a person whose entry says No, and let a Yes through.
BEGIN;

CREATE FUNCTION pg_temp.ticks() RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_agg(DISTINCT page) || '["pos","cost_profit","warehouse","rights:2"]'
  FROM public.pos_right_rules() WHERE page NOT IN ('settings', 'customers', 'warehouse')
$$;

-- What a call answers: the error, or 'ran'.
CREATE FUNCTION pg_temp.try(q text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE q;
  RAISE EXCEPTION 'undo:ran';
EXCEPTION WHEN others THEN
  RETURN CASE WHEN SQLERRM = 'undo:ran' THEN 'ran' ELSE SQLERRM END;
END $$;

CREATE FUNCTION pg_temp.refusal(label text, message text) RETURNS boolean LANGUAGE sql AS $$
  SELECT message = 'You may not do this: ' || label || '.'
    OR message ~* '^(only |you may not|you are not|not allowed|this needs|an owner)'
    OR message ~* '(owner can|requires? owner authorization|not have access|permission|access to)'
$$;

DO $$
DECLARE
  t uuid := gen_random_uuid();
  r record;
  no text;
  yes text;
  bad text := '';
BEGIN
  INSERT INTO public.customers (id, name) VALUES (t, 'Every right');
  INSERT INTO public.pos_users (id, customer_id, username, role, pw_salt, pw_hash)
  VALUES ('o', t, 'owner', 'OWNER', 's', 'h'), ('p', t, 'Dawit', 'CASHIER', 's', 'h');
  INSERT INTO public.stores (id, customer_id, name, code, created_at, updated_at, received_at)
  VALUES ('st', t, 'Main store', 'M', now(), now(), now());
  INSERT INTO public.pos_products (id, customer_id, name, code, category, unit,
    selling_price_minor_units, is_active, created_at, updated_at, received_at)
  VALUES ('x', t, 'Sugar', 'S', 'c', 'pc', 100, 1, now(), now(), now());
  INSERT INTO public.store_inventory (id, customer_id, store_id, product_id, on_hand_milliunits,
    reorder_milliunits, created_at, updated_at, received_at)
  VALUES ('si', t, 'st', 'x', 10000, 0, now(), now(), now());
  INSERT INTO public.direct_purchases (id, customer_id, store_id, payment_method, status, purchased_by,
    purchased_at, created_at, edit_count)
  VALUES ('x', t, 'st', 'CASH', 'POSTED', 'o', now(), now(), 0);
  INSERT INTO public.direct_purchase_lines (customer_id, id, purchase_id, line_no, product_id,
    product_name, unit, unit_factor_milliunits, quantity_milliunits, unit_cost_minor_units)
  VALUES (t, 'l0', 'x', 1, 'x', 'Sugar', 'pc', 1000, 5000, 1);

  FOR r IN SELECT v.key, k.label, v.call FROM (VALUES
    ('sale_void', 'pos_void_sale_inventory_base(%1$L,''p'',''x'',''why'')'),
    ('sale_void', 'pos_approve_void(%1$L,''p'',''x'')'),
    ('sale_void', 'pos_reject_void(%1$L,''p'',''x'')'),
    ('cash_void', 'pos_cash_movement_void_approve(%1$L,''p'',''x'')'),
    ('cash_void', 'pos_cash_movement_void_reject(%1$L,''p'',''x'')'),
    ('purchase_void', 'pos_purchase_void_core(%1$L,''p'',''x'',''why'')'),
    ('purchase_void', 'pos_purchase_void_decide(%1$L,''p'',''x'',true)'),
    ('pay_workers', 'pos_pay_workers(%1$L,''p'',100,''x'',''m'')'),
    ('shop_details', 'pos_save_shop_profile(%1$L,''p'',''{"name":"Other"}'')'),
    ('pickup_swap', 'pos_swap_collect_later(%1$L,''p'',''x'',''[]'',''{}'')'),
    ('conflicts', 'pos_list_inventory_conflicts(%1$L,''p'')'),
    ('conflicts', 'pos_resolve_inventory_conflict(%1$L,''p'',''x'',1000,''n'')'),
    ('purchase_edit', 'pos_purchase_edit_base(%1$L,''p'',''{"revision_id":"r","purchase_id":"x","revision_no":1,"lines":[{"id":"l","product_id":"x","quantity_milliunits":9000,"unit":"pc","unit_cost_minor_units":1}]}'')'),
    ('purchase_lower', 'pos_purchase_edit_base(%1$L,''p'',''{"revision_id":"r","purchase_id":"x","revision_no":1,"lines":[{"id":"l","product_id":"x","quantity_milliunits":1000,"unit":"pc","unit_cost_minor_units":1}]}'')'),
    ('cash_in', 'pos_add_cash_movement(%1$L,''p'',NULL,''DEPOSIT'',100,''x'',NULL)'),
    ('cash_out', 'pos_add_cash_movement(%1$L,''p'',NULL,''WITHDRAWAL'',100,''x'',NULL)'),
    ('pickup_give', 'pos_record_pickup(%1$L,''p'',''x'',''[]'')'),
    ('pickup_send', 'pos_send_pickup_to_warehouse(%1$L,''p'',''x'',''[]'',''st'')'),
    ('pickup_refund', 'pos_cancel_pickup_remainder(%1$L,''p'',''x'',''[]'',''CASH'')'),
    ('faktur_release', 'pos_bulk_order_release(%1$L,''p'',''x'')'),
    ('faktur_archive', 'pos_bulk_order_archive(%1$L,''p'',''x'')'),
    ('faktur_rest_moved', 'pos_bulk_order_set_rest_moved(%1$L,''p'',''x'',true)'),
    ('faktur_unrelease', 'pos_bulk_order_unrelease(%1$L,''p'',''x'')'),
    ('faktur_paid', 'pos_faktur_pay(%1$L,''p'',''x'',100,0,false,''g'')'),
    ('faktur_undo_paid', 'pos_faktur_undo_pay(%1$L,''p'',''x'')'),
    ('faktur_cancel', 'pos_bulk_order_cancel_lines(%1$L,''p'',''x'',NULL)'),
    ('give_undo', 'pos_undo_give_picklist_item(%1$L,''p'',''x'',''x'',1)'),
    ('give_undo', 'pos_undo_pickup(%1$L,''p'',''x'',''x'',1)'),
    ('salesman_sell', 'pos_salesman_write(%1$L,''p'',''create_salesman_sale'',''{}'')'),
    ('salesman_sell', 'pos_salesman_write(%1$L,''p'',''release_salesman_sale'',''{}'')'),
    ('salesman_paid', 'pos_salesman_write(%1$L,''p'',''pay_salesman_sale'',''{}'')'),
    ('salesman_paid', 'pos_salesman_write(%1$L,''p'',''approve_salesman_payment'',''{}'')'),
    ('salesman_paid', 'pos_salesman_write(%1$L,''p'',''reject_salesman_payment'',''{}'')'),
    ('salesman_edit', 'pos_salesman_write(%1$L,''p'',''edit_salesman_sale'',''{}'')'),
    ('salesman_cancel', 'pos_salesman_write(%1$L,''p'',''cancel_salesman_sale'',''{}'')'),
    ('salesman_undo', 'pos_salesman_write(%1$L,''p'',''undo_salesman_payment'',''{}'')'),
    ('salesman_undo', 'pos_salesman_write(%1$L,''p'',''return_salesman_sale'',''{}'')'),
    ('salesman_items', 'pos_salesman_write(%1$L,''p'',''save_salesman_item'',''{}'')'),
    ('salesman_items', 'pos_salesman_write(%1$L,''p'',''adjust_salesman_item'',''{}'')'),
    ('give_undo', 'pos_salesman_write(%1$L,''p'',''undo_give_salesman_sale'',''{}'')')
  ) v(key, call) JOIN public.pos_right_rules() k USING (key) LOOP
    UPDATE public.pos_users SET permissions = pg_temp.ticks() || jsonb_build_array(r.key || ':no',
      'approve_requests:yes') WHERE customer_id = t AND id = 'p';
    no := pg_temp.try('SELECT public.' || format(r.call, t));
    UPDATE public.pos_users SET permissions = pg_temp.ticks() || jsonb_build_array(r.key || ':yes',
      'approve_requests:yes') WHERE customer_id = t AND id = 'p';
    yes := pg_temp.try('SELECT public.' || format(r.call, t));
    IF NOT pg_temp.refusal(r.label, no) OR pg_temp.refusal(r.label, yes) THEN
      bad := bad || format(E'\n%s %s\n  no:  %s\n  yes: %s', r.key, split_part(r.call, '(', 1), no, yes);
    END IF;
  END LOOP;
  IF bad <> '' THEN RAISE EXCEPTION 'FAIL%', bad; END IF;
END $$;
ROLLBACK;
