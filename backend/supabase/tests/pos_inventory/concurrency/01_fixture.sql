-- Concurrency fixture: tenant, two devices, ordered PO (10000 outstanding),
-- two staged 7000-unit receipts on separate devices.
INSERT INTO public.customers (id, name) VALUES ('77777777-7777-7777-7777-777777777777','Conc Shop');
INSERT INTO public.licenses (activation_code, customer_id, seat_limit) VALUES ('CONC-CODE-7777-6666-5555','77777777-7777-7777-7777-777777777777',5);
INSERT INTO public.device_registrations (activation_code, device_fingerprint, device_name) VALUES
 ('CONC-CODE-7777-6666-5555','fp-c1','Till 1'),('CONC-CODE-7777-6666-5555','fp-c2','Till 2');
INSERT INTO public.pos_users (id, customer_id, username, role, pw_salt, pw_hash, active, permissions)
 VALUES ('c-owner','77777777-7777-7777-7777-777777777777','c-owner','OWNER','s','h',true,'[]'::jsonb);
INSERT INTO public.stores (id, customer_id, name, pos_direct_deduction, created_at, updated_at)
 VALUES ('cx-a','77777777-7777-7777-7777-777777777777','Store A',false,now(),now());
INSERT INTO public.pos_products (id, customer_id, name, code, unit, selling_price_minor_units, bought_price_minor_units, is_active, created_at, updated_at)
 VALUES ('cx-prod','77777777-7777-7777-7777-777777777777','Conc Prod','CX-1','Pc',100,60,1,now(),now());
INSERT INTO public.store_inventory (id, customer_id, store_id, product_id, on_hand_milliunits, reorder_milliunits, created_at, updated_at)
 VALUES ('cx-si','77777777-7777-7777-7777-777777777777','cx-a','cx-prod',0,0,now(),now());
INSERT INTO public.suppliers (customer_id,id,name,created_by,created_at,updated_at)
 VALUES ('77777777-7777-7777-7777-777777777777','csup','Conc Supp','c-owner',now(),now());
INSERT INTO public.purchase_orders (customer_id,id,supplier_id,store_id,status,created_by,created_at,updated_at,submitted_at)
 VALUES ('77777777-7777-7777-7777-777777777777','cpo','csup','cx-a','ORDERED','c-owner',now(),now(),now());
INSERT INTO public.purchase_order_lines (customer_id,id,order_id,product_id,line_no,ordered_milliunits,received_milliunits,unit_cost_minor_units)
 VALUES ('77777777-7777-7777-7777-777777777777','cpol','cpo','cx-prod',1,10000,0,500);
