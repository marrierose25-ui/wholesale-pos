-- Credit pull columns proof on the cold-replayed scratch schema
-- (migration 20270101000000_credit_pull_columns).
--
-- Runs against the replayed schema in CI. Never run against production.
--
--   C1  pos_customers.received_at exists, is NOT NULL, and the
--       touch_received_at trigger is installed
--   C2  an UPDATE of a customer moves received_at forward
--       (separate transactions — now() is the transaction timestamp,
--       so the probe value crosses statements via a temp table)
--   C3  sale_payments and credit_repayments still carry received_at and
--       their touch triggers (confirmed, not re-created)
--   C4  the (customer_id, received_at, id) pull indexes exist on all
--       three credit tables
--
-- psql -v ON_ERROR_STOP=1 -f credit_pull_test.sql

\set ON_ERROR_STOP on

CREATE TEMP TABLE pull_probe (k text PRIMARY KEY, v timestamptz);

DO $$
DECLARE
  v_cust uuid := '5f0c2a1e-9d4b-4c7a-b8e2-1a3f5c7d9e0b';
BEGIN
  -- C1: column + trigger on pos_customers.
  ASSERT EXISTS (
    SELECT 1 FROM information_schema.columns
     WHERE table_schema = 'public' AND table_name = 'pos_customers'
       AND column_name = 'received_at'
       AND is_nullable = 'NO'
  ), 'pos_customers.received_at must exist NOT NULL';
  ASSERT EXISTS (
    SELECT 1 FROM pg_trigger t
      JOIN pg_class c ON c.oid = t.tgrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname = 'public' AND c.relname = 'pos_customers'
       AND t.tgname = 'touch_received_at' AND NOT t.tgisinternal
  ), 'pos_customers must have the touch_received_at trigger';

  INSERT INTO public.customers (id, name) VALUES (v_cust, 'Credit Pull Shop');
  INSERT INTO public.pos_customers (id, customer_id, name)
  VALUES ('cp-1', v_cust, 'Walk-in');
  INSERT INTO pull_probe
  SELECT 'received_at', received_at FROM public.pos_customers
   WHERE customer_id = v_cust AND id = 'cp-1';
  ASSERT (SELECT v FROM pull_probe WHERE k = 'received_at') IS NOT NULL,
    'received_at must be populated on insert';
END $$;

SELECT pg_sleep(0.02);

DO $$
DECLARE
  v_cust uuid := '5f0c2a1e-9d4b-4c7a-b8e2-1a3f5c7d9e0b';
  v_before timestamptz;
  v_after  timestamptz;
BEGIN
  -- C2: UPDATE moves received_at forward (new transaction -> new now()).
  SELECT v INTO v_before FROM pull_probe WHERE k = 'received_at';
  UPDATE public.pos_customers SET notes = 'called back'
   WHERE customer_id = v_cust AND id = 'cp-1';
  SELECT received_at INTO v_after FROM public.pos_customers
   WHERE customer_id = v_cust AND id = 'cp-1';
  ASSERT v_after > v_before,
    'UPDATE must move received_at forward for pull ordering';
END $$;

DO $$
BEGIN
  -- C3: sale_payments / credit_repayments already carry the pull columns.
  ASSERT EXISTS (
    SELECT 1 FROM information_schema.columns
     WHERE table_schema = 'public' AND table_name = 'sale_payments'
       AND column_name = 'received_at' AND is_nullable = 'NO'
  ), 'sale_payments.received_at must exist NOT NULL';
  ASSERT EXISTS (
    SELECT 1 FROM information_schema.columns
     WHERE table_schema = 'public' AND table_name = 'credit_repayments'
       AND column_name = 'received_at' AND is_nullable = 'NO'
  ), 'credit_repayments.received_at must exist NOT NULL';
  ASSERT EXISTS (
    SELECT 1 FROM pg_trigger t
      JOIN pg_class c ON c.oid = t.tgrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname = 'public' AND c.relname = 'sale_payments'
       AND t.tgname = 'touch_received_at' AND NOT t.tgisinternal
  ), 'sale_payments must have the touch_received_at trigger';
  ASSERT EXISTS (
    SELECT 1 FROM pg_trigger t
      JOIN pg_class c ON c.oid = t.tgrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname = 'public' AND c.relname = 'credit_repayments'
       AND t.tgname = 'touch_received_at_credit_repayments'
       AND NOT t.tgisinternal
  ), 'credit_repayments must have its touch_received_at trigger';

  -- C4: pull-order indexes on all three tables.
  ASSERT EXISTS (
    SELECT 1 FROM pg_indexes
     WHERE schemaname = 'public' AND tablename = 'pos_customers'
       AND indexname = 'pos_customers_customer_received'
  ), 'pos_customers_customer_received index missing';
  ASSERT EXISTS (
    SELECT 1 FROM pg_indexes
     WHERE schemaname = 'public' AND tablename = 'sale_payments'
       AND indexname = 'sale_payments_customer_received'
  ), 'sale_payments_customer_received index missing';
  ASSERT EXISTS (
    SELECT 1 FROM pg_indexes
     WHERE schemaname = 'public' AND tablename = 'credit_repayments'
       AND indexname = 'credit_repayments_customer_received'
  ), 'credit_repayments_customer_received index missing';
END $$;

-- Leave the scratch schema as found: other gates delete customers wholesale.
DELETE FROM public.pos_customers
 WHERE customer_id = '5f0c2a1e-9d4b-4c7a-b8e2-1a3f5c7d9e0b';
DELETE FROM public.customers
 WHERE id = '5f0c2a1e-9d4b-4c7a-b8e2-1a3f5c7d9e0b';
