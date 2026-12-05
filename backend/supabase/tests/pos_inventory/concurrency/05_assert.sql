SELECT entity_id, apply_status, apply_error FROM public.sync_mirror
 WHERE customer_id='77777777-7777-7777-7777-777777777777' ORDER BY entity_id;
SELECT id, status FROM public.purchase_orders WHERE customer_id='77777777-7777-7777-7777-777777777777';
SELECT id, received_milliunits FROM public.purchase_order_lines WHERE customer_id='77777777-7777-7777-7777-777777777777';
SELECT on_hand_milliunits FROM public.store_inventory WHERE customer_id='77777777-7777-7777-7777-777777777777' AND store_id='cx-a' AND product_id='cx-prod';
SELECT count(*) AS ops FROM public.stock_operations WHERE customer_id='77777777-7777-7777-7777-777777777777' AND kind='PURCHASE_RECEIPT';
SELECT count(*) AS movs FROM public.stock_movements WHERE customer_id='77777777-7777-7777-7777-777777777777' AND kind='PURCHASE_RECEIPT';
SELECT count(*) AS receipts FROM public.purchase_receipts WHERE customer_id='77777777-7777-7777-7777-777777777777';
SELECT count(*) AS rlines FROM public.purchase_receipt_lines WHERE customer_id='77777777-7777-7777-7777-777777777777';
