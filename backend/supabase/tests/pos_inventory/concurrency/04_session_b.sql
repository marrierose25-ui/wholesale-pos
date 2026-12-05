SELECT public.pos_sync_apply('77777777-7777-7777-7777-777777777777',500,'fp-c2') AS b_result;
SELECT pid, wait_event_type, wait_event, state, now()-query_start AS dur
  FROM pg_stat_activity WHERE datname='replay_check' AND pid<>pg_backend_pid();
