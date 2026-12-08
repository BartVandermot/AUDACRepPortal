-- 0097: deals that need fixing in Dynamics, and rep projects matched to a deal
-- by dealer + date (after Tony Grant's mail, 2026-12-08).
--
-- 1. get_deal_quality(): for the manager, on admin > Pipeline.
--    - Open deals that land nowhere: no location (no territory / area can be
--      found), a manual opportunity without a dealer (AVL registrations often
--      have none; that is normal and not listed), or no area in a firm that
--      works with areas.
--    - Possible duplicate deals: same firm, (nearly) the same name, created
--      within 45 days, not both lost. "Not a duplicate" is remembered.
-- 2. match_rep_projects(): besides the name, a rep project is also suggested
--    for a deal with the same dealer company, started within 30 days of each
--    other, when that is the only candidate both ways (the ALS case: "Audac
--    Project" vs our "Advanced Light and Sound"). It stays a question for the
--    rep, never an automatic link.
-- 3. rep_project_match_signals() gets the two dates, and no longer claims a
--    name match when the names differ.

-- ---------------------------------------------------------------- duplicates dismissed
create table if not exists public.deal_duplicate_dismissals (
  crm_a text not null,
  crm_b text not null,
  dismissed_by uuid references public.profiles(id),
  dismissed_at timestamptz not null default now(),
  primary key (crm_a, crm_b),
  check (crm_a < crm_b)
);
alter table public.deal_duplicate_dismissals enable row level security;
revoke all on public.deal_duplicate_dismissals from anon, authenticated;

create or replace function public.dismiss_deal_duplicate(p_a text, p_b text)
returns void language plpgsql security definer set search_path = public
as $$
begin
  if coalesce(public.current_role_name(), '') <> 'manager' then raise exception 'Managers only'; end if;
  if p_a is null or p_b is null or p_a = p_b then raise exception 'Two different deals needed'; end if;
  insert into public.deal_duplicate_dismissals (crm_a, crm_b, dismissed_by)
  values (least(p_a, p_b), greatest(p_a, p_b), auth.uid())
  on conflict do nothing;
end;
$$;
revoke all on function public.dismiss_deal_duplicate(text, text) from public, anon;
grant execute on function public.dismiss_deal_duplicate(text, text) to authenticated;

-- ---------------------------------------------------------------- quality list
create or replace function public.get_deal_quality()
returns jsonb language plpgsql stable security definer set search_path = public
as $$
declare v_missing jsonb; v_dups jsonb;
begin
  if coalesce(public.current_role_name(), '') not in ('manager', 'executive') then raise exception 'Managers only'; end if;

  select coalesce(jsonb_agg(x order by x->>'firm', x->>'created_date'), '[]'::jsonb) into v_missing
    from (
      select jsonb_build_object(
               'deal_id', p.crm_id, 'name', p.project_name, 'firm', f.name, 'status', p.status,
               'type', p.opportunity_type, 'origin', p.origin,
               'created_date', p.created_date, 'expected_close_date', p.expected_close_date,
               'location', nullif(btrim(p.location), ''),
               'dealer', nullif(p.account_name, 'Dealer not specified'),
               'problems', to_jsonb(array_remove(array[
                  case when q.no_location then 'No location' end,
                  case when q.no_dealer then 'No dealer' end,
                  case when q.no_area then 'No area' end], null))) x
        from public.pipeline_entries p
        join public.rep_firms f on f.id = p.rep_firm_id
        cross join lateral (select
            nullif(btrim(p.location), '') is null as no_location,
            coalesce(p.origin, '') <> 'PVS Portal'
              and (p.account_external_id is null or p.account_name ilike 'dealer not specified%') as no_dealer,
            exists (select 1 from public.rep_areas a where a.rep_firm_id = p.rep_firm_id)
              and public.deal_area(p.crm_id) is null as no_area) q
       where p.crm_id is not null and p.status = 'Open'
         and (q.no_location or q.no_dealer or q.no_area)
    ) s;

  select coalesce(jsonb_agg(x order by x->>'firm'), '[]'::jsonb) into v_dups
    from (
      select jsonb_build_object('firm', f.name,
               'a', jsonb_build_object('deal_id', a.crm_id, 'name', a.project_name, 'status', a.status, 'origin', a.origin,
                                       'created_date', a.created_date, 'actual_close_date', a.actual_close_date,
                                       'location', nullif(btrim(a.location), ''), 'dealer', nullif(a.account_name, 'Dealer not specified'),
                                       'value_usd', coalesce(a.actual_value_usd, a.dealer_value_usd, a.value_usd)),
               'b', jsonb_build_object('deal_id', b.crm_id, 'name', b.project_name, 'status', b.status, 'origin', b.origin,
                                       'created_date', b.created_date, 'actual_close_date', b.actual_close_date,
                                       'location', nullif(btrim(b.location), ''), 'dealer', nullif(b.account_name, 'Dealer not specified'),
                                       'value_usd', coalesce(b.actual_value_usd, b.dealer_value_usd, b.value_usd))) x
        from public.pipeline_entries a
        join public.pipeline_entries b on b.rep_firm_id = a.rep_firm_id and b.crm_id > a.crm_id
        join public.rep_firms f on f.id = a.rep_firm_id
        cross join lateral (select public.rep_project_key(a.project_name) ak, public.rep_project_key(b.project_name) bk) k
       where a.crm_id is not null and b.crm_id is not null
         and not (a.status = 'Lost' and b.status = 'Lost')
         and a.created_date is not null and b.created_date is not null
         and abs(a.created_date - b.created_date) <= 45
         and length(k.ak) >= 4 and length(k.bk) >= 4
         and (k.ak = k.bk
              or (length(k.ak) >= 8 and k.bk like '%' || k.ak || '%')
              or (length(k.bk) >= 8 and k.ak like '%' || k.bk || '%'))
         and not exists (select 1 from public.deal_duplicate_dismissals d where d.crm_a = a.crm_id and d.crm_b = b.crm_id)
    ) s;

  return jsonb_build_object('missing', v_missing, 'duplicates', v_dups);
end;
$$;
revoke all on function public.get_deal_quality() from public, anon;
grant execute on function public.get_deal_quality() to authenticated;

-- ---------------------------------------------------------------- why we ask (with dates)
create or replace function public.rep_project_match_signals(r_name text, r_location text, r_dealer text, r_value numeric,
                                                            p_name text, p_location text, p_account text, p_value numeric,
                                                            r_date date, p_date date)
returns jsonb language sql immutable set search_path = public
as $$
  with k as (
    select public.rep_project_key(r_name) rn, public.rep_project_key(p_name) pn,
           nullif(trim(lower(split_part(coalesce(r_location, ''), ',', 1))), '') rc,
           nullif(trim(lower(split_part(coalesce(p_location, ''), ',', 1))), '') pc,
           nullif(public.rep_project_key(r_dealer), '') rd,
           case when p_account is null or p_account ilike 'dealer not specified%' then null
                else nullif(public.rep_project_key(p_account), '') end pd,
           case when r_date is not null and p_date is not null then abs(r_date - p_date) end dd
  )
  select jsonb_agg(s order by o) from (
    select case
      when rn = pn then jsonb_build_object('ok', true, 'text', 'Same project name')
      when length(rn) >= 4 and pn like '%' || rn || '%' then jsonb_build_object('ok', true, 'text', format('Your project name “%s” is part of the registered name “%s”', r_name, p_name))
      when length(pn) >= 4 and rn like '%' || pn || '%' then jsonb_build_object('ok', true, 'text', format('The registered name “%s” is part of your project name “%s”', p_name, r_name))
      else jsonb_build_object('ok', null, 'text', format('Different names: “%s” and “%s”', r_name, p_name)) end s, 1 o from k
    union all
    select case
      when rc is null and pc is null then jsonb_build_object('ok', null, 'text', 'Neither has a location')
      when pc is null then jsonb_build_object('ok', null, 'text', 'The registration has no location')
      when rc is null then jsonb_build_object('ok', null, 'text', format('Your project has no location; the registration is in %s', p_location))
      when rc = pc then jsonb_build_object('ok', true, 'text', format('Same city: %s', initcap(rc)))
      else jsonb_build_object('ok', false, 'text', format('Different location: %s vs %s', r_location, p_location)) end, 2 from k
    union all
    select case
      when pd is null then jsonb_build_object('ok', null, 'text', 'The registration doesn’t name a dealer')
      when rd is null then jsonb_build_object('ok', null, 'text', format('Your project has no dealer; the registration has %s', p_account))
      when rd = pd or rd like '%' || pd || '%' or pd like '%' || rd || '%' then jsonb_build_object('ok', true, 'text', format('Same dealer: %s', p_account))
      else jsonb_build_object('ok', false, 'text', format('Different dealer: %s vs %s', r_dealer, p_account)) end, 3 from k
    union all
    select case
      when dd is null then null
      when dd <= 30 then jsonb_build_object('ok', true, 'text',
        format('Started %s: %s in your CRM, %s at AUDAC', case dd when 0 then 'the same day' when 1 then '1 day apart' else dd || ' days apart' end,
               to_char(r_date, 'Mon FMDD'), to_char(p_date, 'Mon FMDD')))
      when dd > 180 then jsonb_build_object('ok', false, 'text',
        format('Started %s months apart: %s in your CRM, %s at AUDAC', round(dd / 30.0), to_char(r_date, 'Mon FMDD, YYYY'), to_char(p_date, 'Mon FMDD, YYYY')))
      else jsonb_build_object('ok', null, 'text',
        format('Started %s days apart: %s in your CRM, %s at AUDAC', dd, to_char(r_date, 'Mon FMDD'), to_char(p_date, 'Mon FMDD'))) end, 4 from k
    union all
    select case
      when r_value is null or p_value is null or r_value <= 0 or p_value <= 0 then null
      when r_value / p_value between 0.67 and 1.5 then jsonb_build_object('ok', true, 'text',
        format('Similar value: $%s vs about $%s at dealer price', to_char(r_value, 'FM999,999,990'), to_char(p_value, 'FM999,999,990')))
      else jsonb_build_object('ok', false, 'text',
        format('Different value: $%s vs about $%s at dealer price', to_char(r_value, 'FM999,999,990'), to_char(p_value, 'FM999,999,990'))) end, 5
  ) x where s is not null;
$$;
revoke all on function public.rep_project_match_signals(text, text, text, numeric, text, text, text, numeric, date, date) from public, anon;

create or replace function public.get_rep_projects(p_firm_id uuid default null)
returns table(id uuid, rep_firm_id uuid, rep_crm_id text, project_name text, location text, dealer_name text, stage text, status text,
              value_usd numeric, expected_close_date date, sales_person text, products text, notes text, in_last_import boolean,
              last_imported_at timestamptz, registered boolean, crm_id text, crm_project_name text, crm_stage text,
              crm_dealer_value_usd numeric, crm_push_status text, crm_push_error text, dynamics_id text,
              dynamics_closed_at timestamptz, entered_date date, first_imported_at timestamptz, edited_at timestamptz,
              matched_by text, suggested_crm_id text, suggested_name text, suggested_account text, suggested_location text,
              suggested_created_date date, suggested_dealer_value_usd numeric, suggested_registered boolean,
              match_signals jsonb, dealer_account_external_id text, dealer_account_name text, dealer_account_city text)
language sql stable security definer set search_path = public
as $$
  select r.id, r.rep_firm_id, r.rep_crm_id, r.project_name, r.location, r.dealer_name, r.stage, r.status,
         r.value_usd, r.expected_close_date, r.sales_person, r.products, r.notes, r.in_last_import,
         r.last_imported_at, (p.crm_id is not null and p.opportunity_type = 'Registered Project'), p.crm_id, p.project_name, p.stage, p.dealer_value_usd,
         r.crm_push_status, r.crm_push_error, r.dynamics_id, r.dynamics_closed_at,
         r.entered_date, r.first_imported_at, r.edited_at,
         r.matched_by, s.crm_id, s.project_name, s.account_name, s.location, s.created_date, s.dealer_value_usd,
         (s.opportunity_type = 'Registered Project'),
         case when s.crm_id is not null then public.rep_project_match_signals(r.project_name, r.location, r.dealer_name, r.value_usd,
                                                                               s.project_name, s.location, s.account_name, s.dealer_value_usd,
                                                                               coalesce(r.entered_date, r.first_imported_at::date), s.created_date) end,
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
$$;

-- ---------------------------------------------------------------- matching: dealer + date
create or replace function public.match_rep_projects(p_firm_id uuid)
returns integer language plpgsql security definer set search_path = public
as $$
declare n integer; n2 integer;
begin
  perform public.rep_projects_link_dealers(p_firm_id);

  -- 1. By name (unchanged).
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
  best as (
    select distinct on (id) id, crm_id, exact from cand order by id, exact desc, created_date desc nulls last
  ),
  c as (
    select distinct on (crm_id) id, crm_id from best order by crm_id, exact desc, id
  )
  update public.rep_projects r
     set suggested_crm_id = c.crm_id, suggested_at = now()
    from c where r.id = c.id;
  get diagnostics n = row_count;

  -- 2. Same dealer company, started within 30 days, and the only candidate
  --    both ways. Names may differ completely ("Audac Project").
  with cand as (
    select r.id, p.crm_id
      from public.rep_projects r
      join public.pipeline_entries p on p.rep_firm_id = r.rep_firm_id and p.crm_id is not null
                                     and p.account_external_id = r.dealer_account_external_id
     where r.rep_firm_id = p_firm_id and r.matched_crm_id is null and r.suggested_crm_id is null
       and r.dealer_account_external_id is not null
       and p.created_date is not null
       and abs(coalesce(r.entered_date, r.first_imported_at::date) - p.created_date) <= 30
       and not (p.crm_id = any (r.rejected_crm_ids))
       and not exists (select 1 from public.rep_projects o where o.matched_crm_id = p.crm_id or o.suggested_crm_id = p.crm_id)
  ),
  c as (
    select id, crm_id from cand x
     where (select count(*) from cand y where y.id = x.id) = 1
       and (select count(*) from cand y where y.crm_id = x.crm_id) = 1
  )
  update public.rep_projects r
     set suggested_crm_id = c.crm_id, suggested_at = now()
    from c where r.id = c.id;
  get diagnostics n2 = row_count;

  return n + n2;
end;
$$;
