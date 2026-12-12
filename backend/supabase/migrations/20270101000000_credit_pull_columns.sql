-- ============================================================================
-- credit_pull_columns: make pos_customers pullable (CR-01 server half)
-- ============================================================================
--
-- The sync pull orders and keyset-pages every table by (received_at, keys).
-- pos_customers was created without received_at and without the
-- pos_touch_received_at trigger, so pulling it failed. credit_repayments and
-- sale_payments already carry both (20261228000000 / 20261227000000).
--
--   * pos_customers.received_at NOT NULL DEFAULT now(), backfilled from
--     updated_at/created_at so existing rows order by their last edit.
--   * BEFORE INSERT OR UPDATE trigger keeps received_at fresh on every
--     write, same as the other pulled tables.
--   * (customer_id, received_at, id) index matching the other pulled
--     tables' *_customer_received indexes; the same index is added to
--     sale_payments and credit_repayments, which lacked it.

-- ---------------------------------------------------------------------------
-- 1. pos_customers.received_at + backfill
-- ---------------------------------------------------------------------------

ALTER TABLE public.pos_customers
  ADD COLUMN IF NOT EXISTS received_at timestamp with time zone
    NOT NULL DEFAULT now();

UPDATE public.pos_customers
   SET received_at = COALESCE(updated_at, created_at, now());

-- ---------------------------------------------------------------------------
-- 2. received_at touch trigger (same function/name as the other pulled
--    tables; credit_repayments' suffixed name is the exception, not the rule)
-- ---------------------------------------------------------------------------

DROP TRIGGER IF EXISTS touch_received_at ON public.pos_customers;
CREATE TRIGGER touch_received_at
  BEFORE INSERT OR UPDATE ON public.pos_customers
  FOR EACH ROW
  EXECUTE FUNCTION public.pos_touch_received_at();

-- ---------------------------------------------------------------------------
-- 3. Pull-order indexes
-- ---------------------------------------------------------------------------

CREATE INDEX IF NOT EXISTS pos_customers_customer_received
  ON public.pos_customers USING btree (customer_id, received_at, id);

CREATE INDEX IF NOT EXISTS sale_payments_customer_received
  ON public.sale_payments USING btree (customer_id, received_at, id);

CREATE INDEX IF NOT EXISTS credit_repayments_customer_received
  ON public.credit_repayments USING btree (customer_id, received_at, id);
