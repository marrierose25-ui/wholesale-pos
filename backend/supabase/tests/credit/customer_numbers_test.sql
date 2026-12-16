-- CN-1..CN-4 customer numbers proofs on the REAL replayed schema.
--
-- Covers:
--   * Server assigns customer_no per tenant by MAX+1, independent across tenants.
--   * An insert carrying customer_no is ignored and gets the next real number.
--   * An update trying to change customer_no is ignored.
--   * updated_at is not overwritten by the numbering trigger (newest-wins
--     sync still sees the client timestamp).
--   * Unique index blocks a duplicate number within one tenant.
--   * Numbers are never reused after a soft delete.
--
-- psql -v ON_ERROR_STOP=1 -f customer_numbers_test.sql

\set ON_ERROR_STOP on
\pset footer off

CREATE OR REPLACE FUNCTION pg_temp.expect_true(
  p_label text, p_ok boolean, p_detail text DEFAULT ''
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok THEN
    RAISE NOTICE 'PASS % %', p_label, p_detail;
  ELSE
    RAISE EXCEPTION 'FAIL %: %', p_label, p_detail;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION pg_temp.expect_error(
  p_label text, p_sql text, p_pattern text
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    IF p_pattern = '' OR SQLERRM LIKE '%' || p_pattern || '%' THEN
      RAISE NOTICE 'PASS % (expected error: %)', p_label, SQLERRM;
      RETURN;
    END IF;
    RAISE EXCEPTION 'FAIL %: expected error matching /%/ but got: %',
      p_label, p_pattern, SQLERRM;
  END;
  RAISE EXCEPTION 'FAIL %: expected error matching /%/ but statement succeeded',
    p_label, p_pattern;
END $$;

BEGIN;

INSERT INTO public.customers (id, name)
VALUES
  ('c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1', 'Customer Numbers 1'),
  ('c2c2c2c2-c2c2-4c2c-8c2c-c2c2c2c2c2c2', 'Customer Numbers 2')
ON CONFLICT (id) DO NOTHING;

DELETE FROM public.pos_customers
 WHERE customer_id IN (
   'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1',
   'c2c2c2c2-c2c2-4c2c-8c2c-c2c2c2c2c2c2');

INSERT INTO public.pos_customers
  (id, customer_id, name, created_at, updated_at)
VALUES
  ('cn-a', 'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1', 'A',
   '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z'),
  ('cn-b', 'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1', 'B',
   '2026-01-02T00:00:00Z', '2026-01-02T00:00:00Z'),
  ('cn-other', 'c2c2c2c2-c2c2-4c2c-8c2c-c2c2c2c2c2c2', 'Other',
   '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z');

SELECT pg_temp.expect_true('first customers get 1, 2 per tenant',
  (SELECT customer_no FROM public.pos_customers
    WHERE customer_id = 'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1'
      AND id = 'cn-a') = 1
  AND (SELECT customer_no FROM public.pos_customers
        WHERE customer_id = 'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1'
          AND id = 'cn-b') = 2
  AND (SELECT customer_no FROM public.pos_customers
        WHERE customer_id = 'c2c2c2c2-c2c2-4c2c-8c2c-c2c2c2c2c2c2'
          AND id = 'cn-other') = 1,
  'tenant 1 -> 1,2; tenant 2 -> 1');

SELECT pg_temp.expect_true('trigger keeps the client updated_at',
  (SELECT updated_at = '2026-01-01T00:00:00Z'::timestamptz
    FROM public.pos_customers
    WHERE customer_id = 'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1'
      AND id = 'cn-a'),
  (SELECT updated_at::text FROM public.pos_customers
    WHERE customer_id = 'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1'
      AND id = 'cn-a'));

INSERT INTO public.pos_customers
  (id, customer_id, name, customer_no, created_at, updated_at)
VALUES ('cn-incoming', 'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1',
        'Incoming Number', 999,
        '2026-01-03T00:00:00Z', '2026-01-03T00:00:00Z');

INSERT INTO public.pos_customers
  (id, customer_id, name, created_at, updated_at)
VALUES ('cn-next', 'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1', 'Next',
        '2026-01-04T00:00:00Z', '2026-01-04T00:00:00Z');

SELECT pg_temp.expect_true('incoming number ignored, next is MAX+1',
  (SELECT customer_no FROM public.pos_customers
    WHERE customer_id = 'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1'
      AND id = 'cn-incoming') = 3
  AND (SELECT customer_no FROM public.pos_customers
        WHERE customer_id = 'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1'
          AND id = 'cn-next') = 4,
  'incoming 999 -> 3, next -> 4');

UPDATE public.pos_customers SET customer_no = 999, updated_at = updated_at
 WHERE customer_id = 'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1'
   AND id = 'cn-next';

SELECT pg_temp.expect_true('update trying to change the number is ignored',
  (SELECT customer_no FROM public.pos_customers
    WHERE customer_id = 'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1'
      AND id = 'cn-next') = 4,
  (SELECT customer_no::text FROM public.pos_customers
    WHERE customer_id = 'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1'
      AND id = 'cn-next'));

SAVEPOINT sp_unique;
ALTER TABLE public.pos_customers DISABLE TRIGGER pos_customers_assign_no;
SELECT pg_temp.expect_error('duplicate number in a tenant is refused',
  $q$INSERT INTO public.pos_customers
       (id, customer_id, name, customer_no, created_at, updated_at)
     VALUES ('cn-dup', 'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1', 'Dup',
             2, now(), now())$q$,
  'duplicate key');
ROLLBACK TO SAVEPOINT sp_unique;

UPDATE public.pos_customers SET deleted_at = now()
 WHERE customer_id = 'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1'
   AND id = 'cn-a';

INSERT INTO public.pos_customers
  (id, customer_id, name, created_at, updated_at)
VALUES ('cn-after-delete', 'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1',
        'After Delete', '2026-01-05T00:00:00Z', '2026-01-05T00:00:00Z');

SELECT pg_temp.expect_true('deleted numbers are never reused',
  (SELECT customer_no FROM public.pos_customers
    WHERE customer_id = 'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1'
      AND id = 'cn-after-delete') = 5,
  (SELECT customer_no::text FROM public.pos_customers
    WHERE customer_id = 'c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1'
      AND id = 'cn-after-delete'));

SELECT pg_temp.expect_true('tenant numbers stay independent',
  (SELECT customer_no FROM public.pos_customers
    WHERE customer_id = 'c2c2c2c2-c2c2-4c2c-8c2c-c2c2c2c2c2c2'
      AND id = 'cn-other') = 1,
  'tenant 2 still 1');

COMMIT;
