-- 0103 (Bart, 2026-12-09)
-- get_deals without "days" now returns deals closed in the last 365 days
-- (was 90). Open deals are always returned; the maximum stays 730.
-- rep_feed_ingest is patched in place, so nothing else changes.
do $$
declare v_def text;
begin
  v_def := pg_get_functiondef('public.rep_feed_ingest(text, jsonb)'::regprocedure);
  if v_def not like '%730) else 90 end%' then raise exception 'rep_feed_ingest: anchor not found'; end if;
  v_def := replace(v_def, '730) else 90 end', '730) else 365 end');
  execute v_def;
end $$;
