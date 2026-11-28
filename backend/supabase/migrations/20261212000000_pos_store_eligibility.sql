-- POS inventory phase: explicit direct-deduction store eligibility and the
-- original store snapshot on sale lines. Additive and forward-only.
--
-- Existing stores deliberately default to false. The current schema has no
-- reliable direct-vs-warehouse classification, and names, ids, balances, or
-- stock presence are not safe proxies. An inventory-authorized administrator
-- must explicitly enable each ordinary store before POS can deduct from it.

ALTER TABLE public.stores
  ADD COLUMN pos_direct_deduction boolean NOT NULL DEFAULT false,
  ADD CONSTRAINT stores_pos_direct_deduction_boolean
    CHECK (pos_direct_deduction IN (false, true));

ALTER TABLE public.sale_items
  ADD COLUMN stock_store_id text,
  ADD CONSTRAINT sale_items_stock_store_fkey
    FOREIGN KEY (customer_id, stock_store_id)
    REFERENCES public.stores (customer_id, id) ON DELETE RESTRICT;

CREATE INDEX stores_pos_direct_deduction
  ON public.stores (customer_id, id)
  WHERE deleted_at IS NULL AND pos_direct_deduction;

CREATE INDEX sale_items_stock_store_id
  ON public.sale_items (customer_id, stock_store_id);
