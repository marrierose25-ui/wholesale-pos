BEGIN;
SELECT public.pos_sync_apply('77777777-7777-7777-7777-777777777777',500,'fp-c1') AS a_result;
SELECT pg_sleep(3);
COMMIT;
