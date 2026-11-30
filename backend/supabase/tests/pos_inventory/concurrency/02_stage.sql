CREATE OR REPLACE FUNCTION pg_temp.stage_conc(p_dev text, p_rid text, p_qty bigint) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_g text; v_op text := 'rcpt-'||p_rid;
BEGIN
  SELECT (public.pos_issue_actor_grant('77777777-7777-7777-7777-777777777777','c-owner',p_dev,3600)->>'grant') INTO v_g;
  INSERT INTO public.sync_mirror (customer_id, entity_type, entity_id, operation, device_id, payload, actor_grant_hash, apply_status)
  VALUES ('77777777-7777-7777-7777-777777777777','purchase_receipt',p_rid,'UPSERT',p_dev,
   jsonb_build_object(
    'purchase_receipt', jsonb_build_object('id',p_rid,'order_id','cpo','store_id','cx-a','received_by','c-owner','received_at','2026-12-04T00:00:00Z','created_at','2026-12-04T00:00:00Z'),
    'purchase_receipt_lines', jsonb_build_array(jsonb_build_object('id','rl-'||p_rid,'receipt_id',p_rid,'order_line_id','cpol','product_id','cx-prod','quantity_milliunits',p_qty,'unit_cost_minor_units',500)),
    'stock_operation', jsonb_build_object('id',v_op,'kind','PURCHASE_RECEIPT','status','POSTED','store_id','cx-a','created_by','c-owner','created_at','2026-12-04T00:00:00Z','posted_at','2026-12-04T00:00:00Z'),
    'stock_movements', jsonb_build_array(jsonb_build_object('id',v_op||':mv:0','operation_id',v_op,'kind','PURCHASE_RECEIPT','store_id','cx-a','product_id','cx-prod','quantity_milliunits',p_qty,'occurred_at','2026-12-04T00:00:00Z','created_at','2026-12-04T00:00:00Z'))),
   public.pos_actor_grant_hash(v_g),'PENDING');
END $$;
SELECT pg_temp.stage_conc('fp-c1','crc1',7000);
SELECT pg_temp.stage_conc('fp-c2','crc2',7000);
