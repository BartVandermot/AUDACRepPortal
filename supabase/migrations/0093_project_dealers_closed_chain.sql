-- 0093: project dealers linked like feed companies, and one closed chain
-- whenever a company or contact gets its real Dynamics id (Bart, 2026-12-07).
--
-- 1. One place that moves every reference from an old company/contact id to
--    the new one: relink_crm_account_refs / relink_crm_contact_refs. Used by
--    the CRM write-back (rep-added company created in or linked to Dynamics)
--    and by the manual merge on Accounts & Contacts. Before, project dealers,
--    area choices and remembered feed names were left pointing at the old
--    temporary id (Muska Electric's project lost its dealer that way), and the
--    manual merge didn't move deals either.
-- 2. The dealer of a rep project is found like a feed company: exact name in
--    the firm, the same name without Inc/LLC, a remembered name (0092), the
--    same name core in the firm when there is only one; as before 0093, the
--    exact name anywhere in the CRM when there is only one. A dealer link that
--    points at a company that no longer exists is repaired: first through the
--    write-back log (old -> new id), else found again. Runs on every import /
--    feed call and after every successful nightly sync.
-- 3. A manager can pick the dealer on Admin -> Projects from rep CRMs
--    (set_rep_project_dealer); the choice is remembered for the firm.
-- 4. When the dealer of a project that is already an open opportunity in
--    Dynamics changes, the project is sent again so "Involved installer" is
--    filled (project-writeback).

create or replace function public.relink_crm_account_refs(p_old text, p_new text)
returns void language plpgsql security definer set search_path = public
as $$
begin
  if p_old is null or p_new is null or p_old = p_new then return; end if;
  update public.crm_contacts set parent_account_external_id = p_new where parent_account_external_id = p_old;
  update public.crm_accounts set parent_account_external_id = p_new where parent_account_external_id = p_old;
  update public.activity_entries set account_external_id = p_new where account_external_id = p_old;
  update public.pipeline_entries set account_external_id = p_new where account_external_id = p_old;
  update public.crm_leads set parent_account_external_id = p_new where parent_account_external_id = p_old;
  update public.rep_projects set dealer_account_external_id = p_new where dealer_account_external_id = p_old;
  update public.rep_firms set crm_account_external_id = p_new where crm_account_external_id = p_old;
  update public.rep_feed_company_aliases set account_external_id = p_new where account_external_id = p_old;
  if exists (select 1 from public.rep_area_account_overrides where account_external_id = p_new) then
    delete from public.rep_area_account_overrides where account_external_id = p_old;
  else
    update public.rep_area_account_overrides set account_external_id = p_new where account_external_id = p_old;
  end if;
end;
$$;

create or replace function public.relink_crm_contact_refs(p_old text, p_new text)
returns void language plpgsql security definer set search_path = public
as $$
begin
  if p_old is null or p_new is null or p_old = p_new then return; end if;
  update public.activity_entries set contact_external_id = p_new where contact_external_id = p_old;
  update public.pipeline_entries set contact_external_id = p_new where contact_external_id = p_old;
  update public.crm_leads set parent_contact_external_id = p_new where parent_contact_external_id = p_old;
  update public.profiles set crm_contact_external_id = p_new where crm_contact_external_id = p_old;
end;
$$;
revoke all on function public.relink_crm_account_refs(text, text) from public, anon, authenticated;
revoke all on function public.relink_crm_contact_refs(text, text) from public, anon, authenticated;

-- The manual merge on Accounts & Contacts uses the same chain.
create or replace function public.merge_manual_crm_account(p_manual_external_id text, p_target_external_id text)
returns void language plpgsql security definer set search_path = public
as $function$
declare
  v_manual_source text;
  v_target_source text;
  v_contact record;
  v_match_external_id text;
begin
  if public.current_role_name() <> 'manager' then
    raise exception 'Manager role required';
  end if;

  select source into v_manual_source from public.crm_accounts where external_id = p_manual_external_id;
  select source into v_target_source from public.crm_accounts where external_id = p_target_external_id;
  if v_manual_source is distinct from 'manual' then
    raise exception 'Source account is not a manually-added account';
  end if;
  if v_target_source is distinct from 'dataverse' then
    raise exception 'Target account is not a CRM-synced account';
  end if;

  -- Contacts first: a rep-added contact that already exists under the target is merged into it.
  for v_contact in
    select external_id, full_name from public.crm_contacts
    where parent_account_external_id = p_manual_external_id and source = 'manual'
  loop
    select external_id into v_match_external_id
      from public.crm_contacts
      where parent_account_external_id = p_target_external_id
        and source = 'dataverse'
        and full_name is not null and v_contact.full_name is not null
        and lower(trim(full_name)) = lower(trim(v_contact.full_name))
      limit 1;

    if v_match_external_id is not null then
      perform public.merge_manual_crm_contact(v_contact.external_id, v_match_external_id);
    end if;
  end loop;

  perform public.relink_crm_account_refs(p_manual_external_id, p_target_external_id);
  delete from public.crm_accounts where external_id = p_manual_external_id;
end;
$function$;

create or replace function public.merge_manual_crm_contact(p_manual_external_id text, p_target_external_id text)
returns void language plpgsql security definer set search_path = public
as $function$
declare
  v_manual_source text;
  v_target_source text;
begin
  if public.current_role_name() <> 'manager' then
    raise exception 'Manager role required';
  end if;

  select source into v_manual_source from public.crm_contacts where external_id = p_manual_external_id;
  select source into v_target_source from public.crm_contacts where external_id = p_target_external_id;
  if v_manual_source is distinct from 'manual' then
    raise exception 'Source contact is not a manually-added contact';
  end if;
  if v_target_source is distinct from 'dataverse' then
    raise exception 'Target contact is not a CRM-synced contact';
  end if;

  perform public.relink_crm_contact_refs(p_manual_external_id, p_target_external_id);
  delete from public.crm_contacts where external_id = p_manual_external_id;
end;
$function$;

-- Which company is this dealer? (null when not clear)
create or replace function public.rep_project_dealer_account(p_firm uuid, p_dealer text)
returns text language plpgsql stable security definer set search_path = public
as $$
declare v text; v_m jsonb;
begin
  if nullif(btrim(coalesce(p_dealer, '')), '') is null then return null; end if;
  select external_id into v from public.crm_accounts
   where rep_firm_id = p_firm and is_active and name_key = lower(btrim(p_dealer))
   order by updated_at desc nulls last limit 1;
  if v is not null then return v; end if;
  select external_id into v from public.crm_accounts
   where rep_firm_id = p_firm and is_active and public.rep_feed_norm_name(name) = public.rep_feed_norm_name(p_dealer)
   order by updated_at desc nulls last limit 1;
  if v is not null then return v; end if;
  select a.external_id into v from public.rep_feed_company_aliases al
    join public.crm_accounts a on a.external_id = al.account_external_id and a.rep_firm_id = p_firm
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

-- Link the dealers of a firm's projects (all firms when null). Leaves a
-- working link alone; repairs one that points at a company that is gone.
create or replace function public.rep_projects_link_dealers(p_firm uuid)
returns integer language plpgsql security definer set search_path = public
as $$
declare n integer;
begin
  with todo as (
    select r.id, r.rep_firm_id, r.dealer_name, r.dealer_account_external_id as old_id
      from public.rep_projects r
     where (p_firm is null or r.rep_firm_id = p_firm)
       and (r.dealer_account_external_id is null
            or not exists (select 1 from public.crm_accounts a where a.external_id = r.dealer_account_external_id))
       and (r.dealer_name is not null or r.dealer_account_external_id is not null)
  ), c as (
    select t.id, coalesce(
             (select x.external_id from public.crm_accounts x
               where t.old_id is not null and x.external_id = public.crm_current_id('account', t.old_id)),
             public.rep_project_dealer_account(t.rep_firm_id, t.dealer_name)) as acc
      from todo t
  )
  update public.rep_projects r set dealer_account_external_id = c.acc
    from c where r.id = c.id and r.dealer_account_external_id is distinct from c.acc;
  get diagnostics n = row_count;
  return n;
end;
$$;
revoke all on function public.rep_projects_link_dealers(uuid) from public, anon, authenticated;

create or replace function public.match_rep_projects(p_firm_id uuid)
returns integer language plpgsql security definer set search_path to 'public'
as $function$
declare n integer;
begin
  perform public.rep_projects_link_dealers(p_firm_id);

  with cand as (
    select r.id, p.crm_id, p.created_date,
           (public.rep_project_key(p.project_name) = public.rep_project_key(r.project_name)) as exact
      from public.rep_projects r
      join public.pipeline_entries p on p.rep_firm_id = r.rep_firm_id and p.crm_id is not null
     where r.rep_firm_id = p_firm_id and r.matched_crm_id is null and r.suggested_crm_id is null
       and length(public.rep_project_key(r.project_name)) >= 4
       and (public.rep_project_key(p.project_name) = public.rep_project_key(r.project_name)
            or (length(public.rep_project_key(r.project_name)) >= 8 and public.rep_project_key(p.project_name) like '%' || public.rep_project_key(r.project_name) || '%')
            or (length(public.rep_project_key(p.project_name)) >= 8 and public.rep_project_key(r.project_name) like '%' || public.rep_project_key(p.project_name) || '%'))
       and not (p.crm_id = any (r.rejected_crm_ids))
       and not exists (select 1 from public.rep_projects o where o.matched_crm_id = p.crm_id or o.suggested_crm_id = p.crm_id)
  ),
  best as (   -- one deal per project: the exact name first, then the newest
    select distinct on (id) id, crm_id, exact from cand order by id, exact desc, created_date desc nulls last
  ),
  c as (      -- and one project per deal, so a registration is never offered twice
    select distinct on (crm_id) id, crm_id from best order by crm_id, exact desc, id
  )
  update public.rep_projects r
     set suggested_crm_id = c.crm_id, suggested_at = now()
    from c where r.id = c.id;
  get diagnostics n = row_count;
  return n;
end;
$function$;

-- After every successful nightly sync: repair dealer links to companies
-- that were merged or removed in Dynamics, and link new ones.
create or replace function public.rep_projects_link_dealers_after_sync()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  perform public.rep_projects_link_dealers(null);
  return new;
end;
$$;
create trigger sync_runs_link_project_dealers
  after update of status on public.sync_runs
  for each row when (new.status = 'ok' and old.status is distinct from 'ok')
  execute function public.rep_projects_link_dealers_after_sync();

-- Dealer changed on a project that is an open opportunity in Dynamics:
-- send it again, so "Involved installer" follows.
create or replace function public.rep_projects_dealer_resend()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if new.dealer_account_external_id is distinct from old.dealer_account_external_id
     and new.dealer_account_external_id is not null and new.dealer_account_external_id not like 'manual:%'
     and new.dynamics_id is not null and new.dynamics_closed_at is null
     and new.status = 'Open' and new.matched_crm_id is null
     and new.crm_push_status = 'sent' then
    new.crm_push_status := 'waiting';
    new.crm_push_attempts := 0;
    new.crm_push_error := null;
  end if;
  return new;
end;
$$;
create trigger rep_projects_dealer_resend
  before update of dealer_account_external_id on public.rep_projects
  for each row execute function public.rep_projects_dealer_resend();

-- A manager picks the dealer of a project; remembered for the firm.
create or replace function public.set_rep_project_dealer(p_project_id uuid, p_account_external_id text)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare r public.rep_projects%rowtype; a public.crm_accounts%rowtype; n integer;
begin
  if coalesce(public.current_role_name(), '') <> 'manager' then raise exception 'Managers only'; end if;
  select * into r from public.rep_projects where id = p_project_id;
  if r.id is null then raise exception 'Project not found'; end if;
  select * into a from public.crm_accounts where external_id = p_account_external_id and is_active;
  if a.external_id is null then raise exception 'That company is not in the CRM (or no longer active)'; end if;

  update public.rep_projects set dealer_account_external_id = a.external_id where id = r.id;

  if a.rep_firm_id = r.rep_firm_id and public.rep_feed_norm_name(r.dealer_name) is not null
     and public.rep_feed_norm_name(r.dealer_name) is distinct from public.rep_feed_norm_name(a.name) then
    insert into public.rep_feed_company_aliases (rep_firm_id, name_key, account_external_id, learned_from, created_by)
    values (r.rep_firm_id, public.rep_feed_norm_name(r.dealer_name), a.external_id, 'manager', auth.uid())
    on conflict (rep_firm_id, name_key) do update
      set account_external_id = excluded.account_external_id, learned_from = 'manager',
          created_by = excluded.created_by, created_at = now();
  end if;
  n := public.rep_projects_link_dealers(r.rep_firm_id);   -- other projects with the same dealer name
  return jsonb_build_object('result', 'linked', 'account', a.name, 'others_linked', n);
end;
$$;
revoke all on function public.set_rep_project_dealer(uuid, text) from public, anon;
grant execute on function public.set_rep_project_dealer(uuid, text) to authenticated;

-- get_rep_projects also returns the linked dealer company.
alter function public.get_rep_projects(uuid) rename to get_rep_projects_superseded_0093;
revoke all on function public.get_rep_projects_superseded_0093(uuid) from public, anon, authenticated;

create function public.get_rep_projects(p_firm_id uuid DEFAULT NULL::uuid)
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
   where case when public.current_role_name() in ('manager', 'executive')
              then (p_firm_id is null or r.rep_firm_id = p_firm_id)
              else r.rep_firm_id = public.my_rep_firm_id() and public.rep_project_visible(r.id) end
   order by r.in_last_import desc, (r.status = 'Open') desc, r.expected_close_date nulls last, r.project_name;
$function$;
revoke all on function public.get_rep_projects(uuid) from public, anon;
grant execute on function public.get_rep_projects(uuid) to authenticated;

-- Repair: references still pointing at a temporary id whose company or
-- contact the write-back already created in (or linked to) Dynamics.
do $$
declare l record;
begin
  for l in select distinct on (manual_external_id) kind, manual_external_id, dynamics_id
             from public.crm_writeback_log
            where dynamics_id is not null and manual_external_id like 'manual:%'
            order by manual_external_id, at desc loop
    if l.kind = 'account' and exists (select 1 from public.crm_accounts where external_id = l.dynamics_id)
       and not exists (select 1 from public.crm_accounts where external_id = l.manual_external_id) then
      perform public.relink_crm_account_refs(l.manual_external_id, l.dynamics_id);
    elsif l.kind = 'contact' and exists (select 1 from public.crm_contacts where external_id = l.dynamics_id)
       and not exists (select 1 from public.crm_contacts where external_id = l.manual_external_id) then
      perform public.relink_crm_contact_refs(l.manual_external_id, l.dynamics_id);
    end if;
  end loop;
end $$;

select public.rep_projects_link_dealers(null);
