-- Nightly: fill the empty Rep Firm field on open deals in Dynamics with the
-- firm the portal assigned (Bart, 2026-11-24). Runs at 03:15 UTC, after the
-- CRM sync at 03:00 (takes ~30 s). project-writeback v6, { fill_rep_firms }.
-- Only empty fields, only open deals; respects the crm_writeback_enabled switch.
-- Needs Write on Opportunity at Business Unit level for the "Rep Portal Sync"
-- role (Bart sets that in Dynamics); until then every update is refused.

select cron.schedule(
  'fill-rep-firms',
  '15 3 * * *',
  $cron$
  select net.http_post(
    url := 'https://dhabmvpngjgrepyklius.supabase.co/functions/v1/project-writeback',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-sync-secret', public.crm_sync_secret()),
    body := '{"fill_rep_firms": true}'::jsonb,
    timeout_milliseconds := 150000
  ) where coalesce((select value = 'true'::jsonb from public.app_flags where key = 'crm_writeback_enabled'), false);
  $cron$
);
