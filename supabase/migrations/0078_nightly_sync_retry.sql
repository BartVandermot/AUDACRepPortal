-- Retry the nightly CRM sync when it didn't happen (Bart, 2026-12-04).
-- On 2026-12-04 the 03:00 UTC call got a 503 from the edge gateway
-- ("upstream connect error ... connection timeout"), no sync ran, and a deal
-- closed in Dynamics the evening before (KMOJ) still showed as open.
--
-- At 03:30 and 05:30 UTC: if no sync run today finished ok (or is running),
-- start one by running the crm-nightly-sync job's own command, so the URL,
-- key and secret live in one place.

select cron.schedule(
  'crm-nightly-sync-retry',
  '30 3,5 * * *',
  $cron$
  do $do$
  declare c text;
  begin
    if not exists (
      select 1 from public.sync_runs
      where started_at >= date_trunc('day', now())
        and status in ('ok', 'running')
    ) then
      select command into c from cron.job where jobname = 'crm-nightly-sync';
      if c is not null then execute c; end if;
    end if;
  end
  $do$;
  $cron$
);
