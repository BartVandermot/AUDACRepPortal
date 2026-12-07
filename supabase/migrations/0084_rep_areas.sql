-- Areas inside a rep firm: who covers what (asked by a firm admin, 2026-12-04).
--
-- A rep firm can split its territory into areas. Each area has:
--   * its reps (members; usually one or two),
--   * rules: a whole state, or a state limited to 3-digit ZIP ranges
--     (the same unit as rep_firm_zip_ranges),
--   * "restricted": its companies are visible only to its own reps and the
--     firm's admins (house accounts).
-- A company can also be put in an area by hand (an override), which beats the
-- rules (e.g. a house account, or a town on the wrong side of a ZIP line).
--
-- Visibility per firm (rep_firms.area_visibility):
--   'firm'     (default) every rep sees the whole firm, except restricted areas;
--   'own_area' reps see only their own area(s) plus companies in no area.
-- Firm admins, managers and executives always see everything.
--
-- Leads and lead reminders for a company in an area go to that area's reps and
-- the firm admins (an area without reps: the whole firm, as before).
--
-- Every rep-facing function that lists accounts, contacts, deals or leads gets
-- the same check (rep_can_see_account / rep_user_sees_area). The tables are
-- read and written only through the functions below.

-- ---------- Tables ----------
create table if not exists public.rep_areas (
  id uuid primary key default gen_random_uuid(),
  rep_firm_id uuid not null references public.rep_firms(id) on delete cascade,
  name text not null check (length(trim(name)) between 1 and 80),
  restricted boolean not null default false,
  sort_order int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  updated_by uuid references public.profiles(id) on delete set null
);
create index if not exists rep_areas_firm_idx on public.rep_areas(rep_firm_id);

create table if not exists public.rep_area_members (
  area_id uuid not null references public.rep_areas(id) on delete cascade,
  profile_id uuid not null references public.profiles(id) on delete cascade,
  primary key (area_id, profile_id)
);
create index if not exists rep_area_members_profile_idx on public.rep_area_members(profile_id);

create table if not exists public.rep_area_rules (
  id uuid primary key default gen_random_uuid(),
  area_id uuid not null references public.rep_areas(id) on delete cascade,
  state_code text not null check (state_code ~ '^[A-Z]{2}$'),
  zip3_start int,
  zip3_end int,
  check ((zip3_start is null) = (zip3_end is null)),
  check (zip3_start is null or (zip3_start between 0 and 999 and zip3_end between zip3_start and 999))
);
create index if not exists rep_area_rules_area_idx on public.rep_area_rules(area_id);
create index if not exists rep_area_rules_state_idx on public.rep_area_rules(state_code);

create table if not exists public.rep_area_account_overrides (
  account_external_id text primary key,
  area_id uuid not null references public.rep_areas(id) on delete cascade,
  set_by uuid references public.profiles(id) on delete set null,
  set_at timestamptz not null default now()
);
create index if not exists rep_area_overrides_area_idx on public.rep_area_account_overrides(area_id);

alter table public.rep_firms add column if not exists area_visibility text not null default 'firm';
do $$ begin
  alter table public.rep_firms add constraint rep_firms_area_visibility_chk check (area_visibility in ('firm', 'own_area'));
exception when duplicate_object then null; end $$;

alter table public.rep_areas enable row level security;
alter table public.rep_area_members enable row level security;
alter table public.rep_area_rules enable row level security;
alter table public.rep_area_account_overrides enable row level security;
revoke all on public.rep_areas, public.rep_area_members, public.rep_area_rules, public.rep_area_account_overrides from anon, authenticated;

-- ---------- Core helpers ----------
-- The area a company (or a lead's location) falls in: a hand-set override
-- first, then a ZIP-range rule, then a whole-state rule.
create or replace function public.rep_area_for(p_firm uuid, p_account text, p_state text, p_zip text)
returns uuid
language sql
stable
security definer
set search_path to 'public'
as $function$
  select coalesce(
    (select o.area_id from public.rep_area_account_overrides o
       join public.rep_areas ar on ar.id = o.area_id
      where p_account is not null and o.account_external_id = p_account and ar.rep_firm_id = p_firm),
    (select r.area_id from public.rep_area_rules r
       join public.rep_areas ar on ar.id = r.area_id
      where ar.rep_firm_id = p_firm
        and r.state_code = upper(trim(coalesce(p_state, '')))
        and (r.zip3_start is null
             or substring(trim(coalesce(p_zip, '')) from '^(\d{3})')::int between r.zip3_start and r.zip3_end)
      order by (r.zip3_start is not null) desc, ar.sort_order, ar.created_at
      limit 1));
$function$;

-- May this user see companies in this area?
create or replace function public.rep_user_sees_area(p_user uuid, p_area uuid)
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $function$
  select p_area is null
      or exists (select 1 from public.profiles p where p.id = p_user and p.role in ('manager', 'executive'))
      or exists (select 1 from public.profiles p join public.rep_areas ar on ar.rep_firm_id = p.rep_firm_id
                  where p.id = p_user and p.is_rep_admin and ar.id = p_area)
      or exists (select 1 from public.rep_area_members m where m.area_id = p_area and m.profile_id = p_user)
      or exists (select 1 from public.rep_areas ar join public.rep_firms f on f.id = ar.rep_firm_id
                  where ar.id = p_area and not ar.restricted and f.area_visibility = 'firm');
$function$;

-- Should this user hear about a lead in this area? Its reps and the firm's
-- admins; everyone in the firm when there is no area or the area has no reps.
create or replace function public.rep_user_gets_area_news(p_user uuid, p_area uuid)
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $function$
  select p_area is null
      or not exists (select 1 from public.rep_area_members m where m.area_id = p_area)
      or exists (select 1 from public.rep_area_members m where m.area_id = p_area and m.profile_id = p_user)
      or exists (select 1 from public.profiles p join public.rep_areas ar on ar.rep_firm_id = p.rep_firm_id
                  where p.id = p_user and p.is_rep_admin and ar.id = p_area);
$function$;

create or replace function public.rep_can_see_account(p_firm uuid, p_account text, p_state text, p_zip text)
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $function$
  select public.rep_user_sees_area(auth.uid(), public.rep_area_for(p_firm, p_account, p_state, p_zip));
$function$;

create or replace function public.rep_can_see_account_id(p_firm uuid, p_account text)
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $function$
  select coalesce((select public.rep_can_see_account(p_firm, a.external_id, a.state_code, a.zip)
                     from public.crm_accounts a where a.external_id = p_account), true);
$function$;

revoke all on function public.rep_area_for(uuid, text, text, text) from public, anon, authenticated;
revoke all on function public.rep_user_sees_area(uuid, uuid) from public, anon, authenticated;
revoke all on function public.rep_user_gets_area_news(uuid, uuid) from public, anon, authenticated;
revoke all on function public.rep_can_see_account(uuid, text, text, text) from public, anon, authenticated;
revoke all on function public.rep_can_see_account_id(uuid, text) from public, anon, authenticated;

-- ---------- Rep-facing functions: same signatures, plus the area check ----------
create or replace function public.get_my_territory()
 returns table(external_id text, name text, street text, city text, state_code text, zip text, phone text, website text, relationship_type text, business_type text, key_reason text, added_by_firm boolean, last_logged date, logged_count integer, contacts jsonb, open_deals jsonb)
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  select a.external_id, a.name, a.street, a.city, a.state_code, a.zip, a.phone, a.website,
         a.relationship_type, a.business_type,
         case when a.classification = 'TOP AUDAC LEAD' then 'Top lead'
              when a.audac_partner_type ~* 'AUDAC\s+(Certified\s+)?(Partner|Distributor)' then trim(a.audac_partner_type) end,
         a.source = 'manual',
         (select max(e.entry_date) from public.activity_entries e where e.account_external_id = a.external_id and e.rep_firm_id = a.rep_firm_id),
         (select count(*)::int from public.activity_entries e where e.account_external_id = a.external_id and e.rep_firm_id = a.rep_firm_id),
         coalesce((select jsonb_agg(jsonb_build_object('id', c.external_id, 'name', c.full_name, 'email', c.email, 'phone', c.phone) order by c.full_name)
                     from public.crm_contacts c where c.parent_account_external_id = a.external_id and c.is_active), '[]'::jsonb),
         coalesce((select jsonb_agg(jsonb_build_object('crm_id', p.crm_id, 'name', p.project_name, 'value', p.dealer_value_usd, 'close', p.expected_close_date) order by p.expected_close_date nulls last)
                     from public.pipeline_entries p where p.account_external_id = a.external_id and p.rep_firm_id = a.rep_firm_id and p.status = 'Open'), '[]'::jsonb)
    from public.crm_accounts a
   where a.rep_firm_id = public.my_rep_firm_id()
     and a.is_active
     and not public.crm_hidden_from_reps(a.relationship_type, a.business_type)
     and not exists (select 1 from public.rep_firms f where f.crm_account_external_id = a.external_id)
     and public.rep_can_see_account(a.rep_firm_id, a.external_id, a.state_code, a.zip)
   order by a.name;
$function$;

create or replace function public.get_my_key_accounts()
 returns table(external_id text, name text, city text, state_code text, reason text, last_contact date, last_deal_date date, last_deal_name text)
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  select a.external_id, a.name, a.city, a.state_code,
         case when a.classification = 'TOP AUDAC LEAD' then 'Top lead' else trim(a.audac_partner_type) end,
         (select max(e.entry_date) from public.activity_entries e where e.account_external_id = a.external_id),
         d.when_date, d.project_name
    from public.crm_accounts a
    left join lateral (
      select coalesce(p.actual_close_date, p.created_date) as when_date, p.project_name
        from public.pipeline_entries p
       where p.account_external_id = a.external_id and p.crm_id is not null
       order by coalesce(p.actual_close_date, p.created_date) desc nulls last limit 1
    ) d on true
   where a.rep_firm_id = public.my_rep_firm_id()
     and a.is_active
     and not public.crm_hidden_from_reps(a.relationship_type, a.business_type)
     and (a.classification = 'TOP AUDAC LEAD' or a.audac_partner_type ~* 'AUDAC\s+(Certified\s+)?(Partner|Distributor)')
     and public.rep_can_see_account(a.rep_firm_id, a.external_id, a.state_code, a.zip)
   order by 6 nulls first, a.name;
$function$;

create or replace function public.search_crm_accounts(p_query text, p_firm_id uuid, p_limit integer default 8)
 returns table(external_id text, name text, city text, state_code text)
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  select a.external_id, a.name, a.city, a.state_code
  from public.crm_accounts a
  where p_firm_id is not null
    and public.can_use_firm(p_firm_id)
    and a.rep_firm_id = p_firm_id
    and a.is_active
    and (public.current_role_name() = 'manager' or not public.crm_hidden_from_reps(a.relationship_type, a.business_type))
    and public.rep_can_see_account(a.rep_firm_id, a.external_id, a.state_code, a.zip)
    and p_query is not null and length(trim(p_query)) >= 2
    and (a.name ilike '%' || trim(p_query) || '%'
         or (length(split_part(public.crm_name_core(p_query), ' ', 1)) >= 2
             and split_part(public.crm_name_core(a.name), ' ', 1) = split_part(public.crm_name_core(p_query), ' ', 1)))
  order by (a.name ilike '%' || trim(p_query) || '%') desc, a.name
  limit greatest(1, least(coalesce(p_limit, 8), 25));
$function$;

create or replace function public.search_crm_contacts(p_account_external_id text, p_firm_id uuid)
 returns table(external_id text, full_name text)
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  select c.external_id, c.full_name
  from public.crm_contacts c
  join public.crm_accounts a on a.external_id = c.parent_account_external_id
  where p_account_external_id is not null
    and p_firm_id is not null
    and public.can_use_firm(p_firm_id)
    and c.parent_account_external_id = p_account_external_id
    and a.rep_firm_id = p_firm_id
    and (public.current_role_name() = 'manager' or not public.crm_hidden_from_reps(a.relationship_type, a.business_type))
    and public.rep_can_see_account(a.rep_firm_id, a.external_id, a.state_code, a.zip)
  order by c.full_name
  limit 25;
$function$;

create or replace function public.find_crm_contact_by_email(p_email text, p_firm_id uuid)
 returns table(external_id text, full_name text, account_external_id text, account_name text)
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  select c.external_id, c.full_name, a.external_id, a.name
  from public.crm_contacts c
  join public.crm_accounts a on a.external_id = c.parent_account_external_id
  where p_firm_id is not null
    and public.can_use_firm(p_firm_id)
    and a.rep_firm_id = p_firm_id
    and c.is_active and a.is_active
    and (public.current_role_name() = 'manager' or not public.crm_hidden_from_reps(a.relationship_type, a.business_type))
    and public.rep_can_see_account(a.rep_firm_id, a.external_id, a.state_code, a.zip)
    and nullif(trim(coalesce(p_email, '')), '') is not null
    and c.email_key = lower(trim(p_email))
  order by (c.source = 'dataverse') desc
  limit 3;
$function$;

create or replace function public.crm_lookalike_accounts(p_name text, p_city text, p_state text, p_firm_id uuid, p_exclude text default null::text, p_limit integer default 5)
 returns table(external_id text, name text, city text, state_code text, reason text)
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  with q as (
    select public.crm_name_core(p_name) as core,
           split_part(public.crm_name_core(p_name), ' ', 1) as first_word,
           lower(trim(coalesce(p_city, ''))) as city,
           upper(trim(coalesce(p_state, ''))) as st
  ), cand as (
    select a.external_id, a.name, a.city, a.state_code,
           public.crm_name_core(a.name) as core,
           lower(trim(coalesce(a.city, ''))) as a_city
    from public.crm_accounts a, q
    where a.is_active
      and a.external_id is distinct from p_exclude
      and (q.st = '' or a.state_code = q.st)
      and (case when coalesce(auth.role(), '') = 'service_role' or public.current_role_name() = 'manager'
                then (p_firm_id is null or a.rep_firm_id = p_firm_id)
                else p_firm_id is not null and p_firm_id = public.my_rep_firm_id()
                     and a.rep_firm_id = p_firm_id
                     and not public.crm_hidden_from_reps(a.relationship_type, a.business_type)
                     and public.rep_can_see_account(a.rep_firm_id, a.external_id, a.state_code, a.zip) end)
  )
  select c.external_id, c.name, c.city, c.state_code,
         case when c.core = q.core then 'same name' else 'similar name, same city' end
  from cand c, q
  where length(q.core) >= 2
    and (c.core = q.core
         or (length(q.first_word) >= 2 and split_part(c.core, ' ', 1) = q.first_word and q.city <> '' and c.a_city = q.city))
  order by (c.core = q.core) desc, c.name
  limit greatest(1, least(coalesce(p_limit, 5), 10));
$function$;

create or replace function public.get_my_deals()
 returns table(crm_id text, project_name text, account_name text, location text, status text, stage text, opportunity_type text, dealer_value_usd numeric, dealer_value_missing integer, bom jsonb, created_date date, expected_close_date date, actual_close_date date, pending_status text, pending_close_date date, pending_at timestamp with time zone)
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  select p.crm_id, p.project_name, p.account_name, p.location, p.status, p.stage,
         p.opportunity_type, p.dealer_value_usd, p.dealer_value_missing,
         coalesce((select jsonb_agg(jsonb_build_object('sku', l.product_number, 'name', l.product_name, 'qty', l.quantity)
                                    order by l.product_number)
                     from public.pipeline_entry_products l where l.crm_id = p.crm_id), '[]'::jsonb),
         p.created_date, p.expected_close_date, p.actual_close_date,
         u.proposed_status, u.proposed_close_date, u.created_at
    from public.pipeline_entries p
    left join lateral (
      select d.proposed_status, d.proposed_close_date, d.created_at
        from public.deal_status_updates d
       where d.crm_id = p.crm_id and d.handled_at is null
       order by d.created_at desc limit 1
    ) u on true
   where p.rep_firm_id = public.my_rep_firm_id() and p.crm_id is not null
     and (p.account_external_id is null or public.rep_can_see_account_id(p.rep_firm_id, p.account_external_id))
   order by (p.status = 'Open') desc, p.expected_close_date nulls last, p.created_date desc;
$function$;

create or replace function public.get_my_leads()
 returns table(external_id text, full_name text, company text, email text, phone text, city text, state_code text, subject text, description text, source text, created_on timestamp with time zone, route text, crm_status_reason text, outcome text, outcome_note text, outcome_at timestamp with time zone, outcome_by text)
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  select l.external_id, l.full_name, l.company, l.email, l.phone, l.city, coalesce(l.state_code, l.state_raw),
         l.subject, l.description, coalesce(l.web_source, l.source), l.created_on,
         public.crm_lead_route(l), l.crm_status_reason,
         f.outcome, f.note, f.created_at, f.submitted_by_name
    from public.crm_leads l
    left join lateral (
      select x.outcome, x.note, x.created_at, x.submitted_by_name
        from public.lead_followups x where x.lead_external_id = l.external_id
       order by x.created_at desc limit 1
    ) f on true
   where l.rep_firm_id = public.my_rep_firm_id()
     and (l.crm_status_reason in ('Forwarded', 'Qualified') or f.outcome is not null)
     and (public.crm_lead_route(l) in ('rep', 'trade_show')
          or (public.crm_lead_route(l) = 'info' and l.created_on >= now() - interval '12 months'))
     and public.rep_user_sees_area(auth.uid(), public.rep_area_for(l.rep_firm_id, null, coalesce(l.state_code, l.state_raw), l.zip))
   order by l.created_on desc;
$function$;

-- New-lead push: the area's reps and the firm admins (whole firm when no area).
create or replace function public.notify_new_lead()
 returns trigger
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare v_area uuid;
begin
  begin
    if new.rep_firm_id is null or new.crm_status_reason is distinct from 'Forwarded'
       or public.crm_lead_route(new) <> 'rep' or coalesce(new.created_on, now()) < now() - interval '14 days' then
      return new;
    end if;
    if tg_op = 'UPDATE' and public.crm_lead_route(old) = 'rep' and old.rep_firm_id is not distinct from new.rep_firm_id then
      return new;
    end if;
    v_area := public.rep_area_for(new.rep_firm_id, null, coalesce(new.state_code, new.state_raw), new.zip);
    perform public.enqueue_notification(p.id, 'lead', new.external_id, 'New lead from AUDAC',
      concat_ws(' · ', coalesce(new.company, new.full_name), nullif(concat_ws(', ', new.city, coalesce(new.state_code, new.state_raw)), '')),
      '/territory#leads')
    from public.profiles p where p.rep_firm_id = new.rep_firm_id and p.role = 'rep' and coalesce(p.is_active, true)
      and p.approved_at is not null
      and public.rep_user_gets_area_news(p.id, v_area);
  exception when others then raise warning 'notify_new_lead: %', sqlerrm;
  end;
  return new;
end; $function$;

create or replace function public.queue_lead_reminders()
 returns integer
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare v_pushes integer := 0; v_leads integer := 0;
begin
  with due as (
    select p.id as user_id, l.external_id, coalesce(l.company, l.full_name, 'A lead') as who
      from public.crm_leads l
      join public.profiles p on p.rep_firm_id = l.rep_firm_id and p.role = 'rep' and coalesce(p.is_active, true)
                            and p.approved_at is not null
     where l.rep_firm_id is not null
       and l.crm_status_reason = 'Forwarded'
       and public.crm_lead_route(l) in ('rep', 'trade_show')
       and l.created_on < now() - interval '10 days'
       and l.created_on > now() - interval '60 days'
       and not exists (select 1 from public.lead_followups f where f.lead_external_id = l.external_id)
       and not exists (select 1 from public.lead_reminders r where r.lead_external_id = l.external_id and r.user_id = p.id)
       and public.rep_user_gets_area_news(p.id, public.rep_area_for(l.rep_firm_id, null, coalesce(l.state_code, l.state_raw), l.zip))
  ), pushes as (
    select public.enqueue_notification(d.user_id, 'lead_reminder', d.user_id::text || ':' || current_date::text,
             case when count(*) = 1 then 'How did this lead go?' else count(*) || ' leads: how did they go?' end,
             case when count(*) = 1 then min(d.who) || ': a quick word on what came of it helps AUDAC send you better leads.'
                  else string_agg(d.who, ', ' order by d.who) || '. Two clicks each on My territory.' end,
             '/territory#leads')
      from due d group by d.user_id
  ), marked as (
    insert into public.lead_reminders (lead_external_id, user_id)
    select external_id, user_id from due
    on conflict do nothing
    returning 1
  )
  select (select count(*) from pushes), (select count(*) from marked) into v_pushes, v_leads;
  return v_leads;
end;
$function$;

-- ---------- Areas page ----------
create or replace function public.can_manage_firm_areas(p_firm uuid)
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $function$
  select coalesce(public.current_role_name() = 'manager'
      or (p_firm is not null and p_firm = public.my_rep_firm_id()
          and exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_rep_admin)), false);
$function$;

-- Everything the Areas page shows. Managers and executives: any firm. Reps:
-- their own firm; companies only as far as they may see them.
create or replace function public.get_firm_areas(p_firm uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $function$
declare
  v_firm uuid := coalesce(p_firm, public.my_rep_firm_id());
  v_role text := public.current_role_name();
begin
  if v_firm is null or not (v_role in ('manager', 'executive') or v_firm = public.my_rep_firm_id()) then
    raise exception 'Not allowed to see this firm''s areas';
  end if;
  return jsonb_build_object(
    'firm', (select jsonb_build_object('id', f.id, 'name', f.name, 'states', f.states, 'visibility', f.area_visibility)
               from public.rep_firms f where f.id = v_firm),
    'can_manage', public.can_manage_firm_areas(v_firm),
    'me', auth.uid(),
    'reps', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'name', coalesce(p.full_name, p.email), 'email', p.email, 'admin', p.is_rep_admin)
                                       order by coalesce(p.full_name, p.email))
                        from public.profiles p
                       where p.rep_firm_id = v_firm and p.role = 'rep' and p.is_active and p.approved_at is not null), '[]'::jsonb),
    'areas', coalesce((select jsonb_agg(jsonb_build_object(
                         'id', ar.id, 'name', ar.name, 'restricted', ar.restricted, 'sort_order', ar.sort_order,
                         'members', coalesce((select jsonb_agg(m.profile_id) from public.rep_area_members m where m.area_id = ar.id), '[]'::jsonb),
                         'rules', coalesce((select jsonb_agg(jsonb_build_object('state', r.state_code, 'from', r.zip3_start, 'to', r.zip3_end)
                                                             order by r.state_code, r.zip3_start nulls first)
                                              from public.rep_area_rules r where r.area_id = ar.id), '[]'::jsonb))
                         order by ar.sort_order, ar.created_at)
                        from public.rep_areas ar where ar.rep_firm_id = v_firm), '[]'::jsonb),
    'accounts', coalesce((select jsonb_agg(x order by x->>'name')
                            from (select jsonb_build_object('id', a.external_id, 'name', a.name, 'city', a.city, 'state', a.state_code, 'zip', a.zip,
                                                            'area', public.rep_area_for(v_firm, a.external_id, a.state_code, a.zip),
                                                            'manual', o.area_id is not null) as x
                                    from public.crm_accounts a
                                    left join public.rep_area_account_overrides o on o.account_external_id = a.external_id
                                   where a.rep_firm_id = v_firm and a.is_active
                                     and not public.crm_hidden_from_reps(a.relationship_type, a.business_type)
                                     and not exists (select 1 from public.rep_firms f where f.crm_account_external_id = a.external_id)
                                     and public.rep_can_see_account(a.rep_firm_id, a.external_id, a.state_code, a.zip)) s), '[]'::jsonb)
  );
end;
$function$;

-- Create (p_area null) or change an area. p_rules: [{"state":"WI","from":538,"to":548}, {"state":"MN"}].
create or replace function public.save_rep_area(p_firm uuid, p_area uuid, p_name text, p_restricted boolean, p_members uuid[], p_rules jsonb)
returns uuid
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_id uuid := p_area;
  r jsonb;
  v_state text; v_from int; v_to int;
begin
  if not public.can_manage_firm_areas(p_firm) then
    raise exception 'Only AUDAC or your firm''s admins can change areas';
  end if;
  if nullif(trim(coalesce(p_name, '')), '') is null then
    raise exception 'Give the area a name';
  end if;
  if v_id is not null and not exists (select 1 from public.rep_areas where id = v_id and rep_firm_id = p_firm) then
    raise exception 'Area not found';
  end if;
  if exists (select 1 from unnest(coalesce(p_members, '{}'::uuid[])) m(id)
              where not exists (select 1 from public.profiles p where p.id = m.id and p.rep_firm_id = p_firm and p.role = 'rep')) then
    raise exception 'Only reps of this firm can be in its areas';
  end if;

  if v_id is null then
    insert into public.rep_areas (rep_firm_id, name, restricted, sort_order, updated_by)
    values (p_firm, trim(p_name), coalesce(p_restricted, false),
            coalesce((select max(sort_order) + 1 from public.rep_areas where rep_firm_id = p_firm), 0), auth.uid())
    returning id into v_id;
  else
    update public.rep_areas set name = trim(p_name), restricted = coalesce(p_restricted, false),
           updated_at = now(), updated_by = auth.uid()
     where id = v_id;
  end if;

  delete from public.rep_area_members where area_id = v_id;
  insert into public.rep_area_members (area_id, profile_id)
  select distinct v_id, m from unnest(coalesce(p_members, '{}'::uuid[])) m;

  delete from public.rep_area_rules where area_id = v_id;
  for r in select * from jsonb_array_elements(coalesce(p_rules, '[]'::jsonb)) loop
    v_state := upper(trim(coalesce(r->>'state', '')));
    v_from := nullif(r->>'from', '')::int;
    v_to := coalesce(nullif(r->>'to', '')::int, v_from);
    if v_state !~ '^[A-Z]{2}$' then raise exception 'Unknown state "%"', r->>'state'; end if;
    if v_from is not null and (v_from not between 0 and 999 or v_to not between v_from and 999) then
      raise exception 'ZIP range % to % for % is not a valid 3-digit range', v_from, v_to, v_state;
    end if;
    insert into public.rep_area_rules (area_id, state_code, zip3_start, zip3_end) values (v_id, v_state, v_from, v_to);
  end loop;
  return v_id;
end;
$function$;

create or replace function public.delete_rep_area(p_area uuid)
returns void
language plpgsql
security definer
set search_path to 'public'
as $function$
declare v_firm uuid;
begin
  select rep_firm_id into v_firm from public.rep_areas where id = p_area;
  if v_firm is null or not public.can_manage_firm_areas(v_firm) then
    raise exception 'Only AUDAC or your firm''s admins can change areas';
  end if;
  delete from public.rep_areas where id = p_area;  -- members, rules and overrides go with it
end;
$function$;

-- Put one company in an area by hand; p_area null = back to the rules.
create or replace function public.set_account_area(p_account text, p_area uuid)
returns void
language plpgsql
security definer
set search_path to 'public'
as $function$
declare v_firm uuid;
begin
  select rep_firm_id into v_firm from public.crm_accounts where external_id = p_account;
  if v_firm is null or not public.can_manage_firm_areas(v_firm) then
    raise exception 'Only AUDAC or your firm''s admins can change areas';
  end if;
  if p_area is null then
    delete from public.rep_area_account_overrides where account_external_id = p_account;
    return;
  end if;
  if not exists (select 1 from public.rep_areas where id = p_area and rep_firm_id = v_firm) then
    raise exception 'That area belongs to another firm';
  end if;
  insert into public.rep_area_account_overrides (account_external_id, area_id, set_by, set_at)
  values (p_account, p_area, auth.uid(), now())
  on conflict (account_external_id) do update set area_id = excluded.area_id, set_by = excluded.set_by, set_at = excluded.set_at;
end;
$function$;

create or replace function public.set_area_visibility(p_firm uuid, p_mode text)
returns void
language plpgsql
security definer
set search_path to 'public'
as $function$
begin
  if not public.can_manage_firm_areas(p_firm) then
    raise exception 'Only AUDAC or your firm''s admins can change this';
  end if;
  if p_mode not in ('firm', 'own_area') then raise exception 'Unknown setting %', p_mode; end if;
  update public.rep_firms set area_visibility = p_mode where id = p_firm;
end;
$function$;

revoke all on function public.can_manage_firm_areas(uuid) from public, anon;
revoke all on function public.get_firm_areas(uuid) from public, anon;
revoke all on function public.save_rep_area(uuid, uuid, text, boolean, uuid[], jsonb) from public, anon;
revoke all on function public.delete_rep_area(uuid) from public, anon;
revoke all on function public.set_account_area(text, uuid) from public, anon;
revoke all on function public.set_area_visibility(uuid, text) from public, anon;
grant execute on function public.can_manage_firm_areas(uuid) to authenticated;
grant execute on function public.get_firm_areas(uuid) to authenticated;
grant execute on function public.save_rep_area(uuid, uuid, text, boolean, uuid[], jsonb) to authenticated;
grant execute on function public.delete_rep_area(uuid) to authenticated;
grant execute on function public.set_account_area(text, uuid) to authenticated;
grant execute on function public.set_area_visibility(uuid, text) to authenticated;
