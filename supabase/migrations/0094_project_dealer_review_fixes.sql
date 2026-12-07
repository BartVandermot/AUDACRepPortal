-- 0094: fixes from the review of 0093 (project dealers), 2026-12-07.
--
-- 1. Never a guess: a dealer name only links on its own when exactly one
--    active company of the firm has that name (Dynamics can hold the same
--    name twice); a remembered name only to an active company.
-- 2. Reps see the linked dealer company only when it is one of their own
--    firm's companies (rule: firm-scoped CRM lookups); managers see all.
-- 3. The "Involved installer" the portal put on an opportunity is
--    remembered (dynamics_installer_id), so it can be taken off again when
--    the rep's dealer changes to a company that is not in the CRM, without
--    ever touching an installer someone set by hand in Dynamics.

create or replace function public.rep_project_dealer_account(p_firm uuid, p_dealer text)
returns text language plpgsql stable security definer set search_path = public
as $$
declare v text; v_m jsonb;
begin
  if nullif(btrim(coalesce(p_dealer, '')), '') is null then return null; end if;
  select min(external_id) into v from public.crm_accounts
   where rep_firm_id = p_firm and is_active and name_key = lower(btrim(p_dealer))
  having count(*) = 1;
  if v is not null then return v; end if;
  select min(external_id) into v from public.crm_accounts
   where rep_firm_id = p_firm and is_active and public.rep_feed_norm_name(name) = public.rep_feed_norm_name(p_dealer)
  having count(*) = 1;
  if v is not null then return v; end if;
  select a.external_id into v from public.rep_feed_company_aliases al
    join public.crm_accounts a on a.external_id = al.account_external_id and a.rep_firm_id = p_firm and a.is_active
   where al.rep_firm_id = p_firm and al.name_key = public.rep_feed_norm_name(p_dealer);
  if v is not null then return v; end if;
  v_m := public.rep_feed_company_match(p_firm, p_dealer, null, null);
  if v_m->>'action' = 'link' then return v_m->>'external_id'; end if;
  -- As before 0093: the exact name anywhere in the CRM, when there is only one.
  select min(external_id) into v from public.crm_accounts
   where is_active and name_key = lower(btrim(p_dealer)) having count(*) = 1;
  return v;
end;
$$;
revoke all on function public.rep_project_dealer_account(uuid, text) from public, anon, authenticated;

alter table public.rep_projects add column if not exists dynamics_installer_id text;
comment on column public.rep_projects.dynamics_installer_id is
  'The Involved installer (account id) project-writeback last put on the Dynamics opportunity; null = the portal set none.';

-- What project-writeback sent so far: it bound the installer whenever the
-- dealer was linked to a Dynamics company (checked in Dynamics for the 7 open
-- opportunities on 2026-12-07).
update public.rep_projects
   set dynamics_installer_id = dealer_account_external_id
 where dynamics_id is not null and crm_push_status = 'sent'
   and dealer_account_external_id is not null and dealer_account_external_id not like 'manual:%';

-- Resend also when the link goes away while the portal's installer is on the
-- opportunity (e.g. the company was removed from Dynamics).
create or replace function public.rep_projects_dealer_resend()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if new.dealer_account_external_id is distinct from old.dealer_account_external_id
     and new.dynamics_id is not null and new.dynamics_closed_at is null
     and new.status = 'Open' and new.matched_crm_id is null
     and new.crm_push_status = 'sent'
     and ((new.dealer_account_external_id is not null and new.dealer_account_external_id not like 'manual:%')
          or (new.dealer_account_external_id is null and new.dynamics_installer_id is not null)) then
    new.crm_push_status := 'waiting';
    new.crm_push_attempts := 0;
    new.crm_push_error := null;
  end if;
  return new;
end;
$$;

-- Same function as in 0093; only the dealer company columns are now limited
-- to the rep's own firm for reps.
create or replace function public.get_rep_projects(p_firm_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(id uuid, rep_firm_id uuid, rep_crm_id text, project_name text, location text, dealer_name text, stage text, status text, value_usd numeric, expected_close_date date, sales_person text, products text, notes text, in_last_import boolean, last_imported_at timestamp with time zone, registered boolean, crm_id text, crm_project_name text, crm_stage text, crm_dealer_value_usd numeric, crm_push_status text, crm_push_error text, dynamics_id text, dynamics_closed_at timestamp with time zone, entered_date date, first_imported_at timestamp with time zone, edited_at timestamp with time zone, matched_by text, suggested_crm_id text, suggested_name text, suggested_account text, suggested_location text, suggested_created_date date, suggested_dealer_value_usd numeric, suggested_registered boolean, match_signals jsonb, dealer_account_external_id text, dealer_account_name text, dealer_account_city text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select r.id, r.rep_firm_id, r.rep_crm_id, r.project_name, r.location, r.dealer_name, r.stage, r.status,
         r.value_usd, r.expected_close_date, r.sales_person, r.products, r.notes, r.in_last_import,
         r.last_imported_at, (p.crm_id is not null and p.opportunity_type = 'Registered Project'), p.crm_id, p.project_name, p.stage, p.dealer_value_usd,
         r.crm_push_status, r.crm_push_error, r.dynamics_id, r.dynamics_closed_at,
         r.entered_date, r.first_imported_at, r.edited_at,
         r.matched_by, s.crm_id, s.project_name, s.account_name, s.location, s.created_date, s.dealer_value_usd,
         (s.opportunity_type = 'Registered Project'),
         case when s.crm_id is not null then public.rep_project_match_signals(r.project_name, r.location, r.dealer_name, r.value_usd,
                                                                               s.project_name, s.location, s.account_name, s.dealer_value_usd) end,
         d.external_id, d.name, d.city
    from public.rep_projects r
    left join public.pipeline_entries p on p.crm_id = r.matched_crm_id
    left join public.pipeline_entries s on s.crm_id = r.suggested_crm_id
    left join public.crm_accounts d on d.external_id = r.dealer_account_external_id
         and (public.current_role_name() in ('manager', 'executive') or d.rep_firm_id = r.rep_firm_id)
   where case when public.current_role_name() in ('manager', 'executive')
              then (p_firm_id is null or r.rep_firm_id = p_firm_id)
              else r.rep_firm_id = public.my_rep_firm_id() and public.rep_project_visible(r.id) end
   order by r.in_last_import desc, (r.status = 'Open') desc, r.expected_close_date nulls last, r.project_name;
$function$;
revoke all on function public.get_rep_projects(uuid) from public, anon;
grant execute on function public.get_rep_projects(uuid) to authenticated;
