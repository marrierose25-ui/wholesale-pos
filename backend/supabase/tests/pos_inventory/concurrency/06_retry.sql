-- Re-stage the rejected receipt exactly as a client retry would.
UPDATE public.sync_mirror SET apply_status='PENDING', apply_error=NULL, applied_at=NULL
 WHERE customer_id='77777777-7777-7777-7777-777777777777' AND entity_id='crc2';
SELECT public.pos_sync_apply('77777777-7777-7777-7777-777777777777',500,'fp-c2');
SELECT entity_id, apply_status, apply_error FROM public.sync_mirror
 WHERE customer_id='77777777-7777-7777-7777-777777777777' AND entity_id='crc2';
SELECT count(*) AS receipts FROM public.purchase_receipts WHERE customer_id='77777777-7777-7777-7777-777777777777';
SELECT on_hand_milliunits FROM public.store_inventory WHERE customer_id='77777777-7777-7777-7777-777777777777' AND store_id='cx-a';
