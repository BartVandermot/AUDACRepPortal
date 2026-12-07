-- Areas: closing the gaps (2026-12-07), after 0084 (areas) and 0085 (rep-level
-- leads and deals).
--
--  1. Only active, approved reps count as an area's reps. An area whose reps
--     have all left falls back to the whole firm, so nothing gets lost.
--  2. A rep always sees the companies they added themselves, even when the
--     company lies in another area.
--  3. Searching (to log a visit, pick a contact or spot a duplicate) covers the
--     whole firm except restricted areas (house accounts). Lists, leads, deals
--     and company details stay limited to the rep's own area. The duplicate
--     check covers everything, house accounts included.
--  4. Areas follow the firm's territory: an area rule must be a state of the
--     firm's territory (inside the firm's own ZIP range for a split state).
--     The Areas page shows the territory, the states no area covers, rules
--     left outside the territory, and what each rep sees.
--  5. Projects from the firm's own CRM (rep_projects) follow the same rules as
--     deals: the sales person, else the area of the dealer, deal or location.
--  6. Pushes: "A deal for you" when an admin hands over a deal; a weekly
--     reminder for open deals past their expected date (to the responsible
--     reps), and a weekly note to firm admins about leads and deals with no
--     rep.
--  7. AUDAC's monthly review shows which rep a waiting lead is with.

-- ---------- 1. Active reps only ----------
create or replace function public.rep_area_has_active_reps(p_area uuid)
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $function$
  select exists (select 1 from public.rep_area_members m join public.profiles p on p.id = m.profile_id
                  where m.area_id = p_area and p.role = 'rep' and p.is_active and p.approved_at is not null);
$function$;
revoke all on function public.rep_area_has_active_reps(uuid) from public, anon, authenticated;

create or replace function public.rep_user_responsible(p_user uuid, p_owner uuid, p_area uuid)
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $function$
  select case when p_owner is not null then p_owner = p_user
              else p_area is null
                   or not public.rep_area_has_active_reps(p_area)
                   or exists (select 1 from public.rep_area_members m where m.area_id = p_area and m.profile_id = p_user) end;
$function$;

create or replace function public.rep_user_gets_area_news(p_user uuid, p_area uuid)
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $function$
  select p_area is null
      or not public.rep_area_has_active_reps(p_area)
      or exists (select 1 from public.rep_area_members m where m.area_id = p_area and m.profile_id = p_user)
      or exists (select 1 from public.profiles p join public.rep_areas ar on ar.rep_firm_id = p.rep_firm_id
                  where p.id = p_user and p.is_rep_admin and ar.id = p_area);
$function$;

-- An area whose reps all left is seen by the whole firm, like a company in no area.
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
                  where ar.id = p_area and not ar.restricted
                    and (f.area_visibility = 'firm' or not public.rep_area_has_active_reps(ar.id)));
$function$;

-- ---------- 2. Your own companies ----------
create or replace function public.rep_user_sees_account(p_user uuid, p_firm uuid, p_account text, p_state text, p_zip text)
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $function$
  select public.rep_user_sees_area(p_user, public.rep_area_for(p_firm, p_account, p_state, p_zip))
      or (p_account is not null and exists (select 1 from public.crm_accounts a
                                             where a.external_id = p_account and a.created_by = p_user));
$function$;
revoke all on function public.rep_user_sees_account(uuid, uuid, text, text, text) from public, anon, authenticated;

create or replace function public.rep_can_see_account(p_firm uuid, p_account text, p_state text, p_zip text)
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $function$
  select public.rep_user_sees_account(auth.uid(), p_firm, p_account, p_state, p_zip);
$function$;

-- ---------- 3. Search: whole firm except house accounts ----------
create or replace function public.rep_can_find_account(p_firm uuid, p_account text, p_state text, p_zip text)
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $function$
  select public.rep_can_see_account(p_firm, p_account, p_state, p_zip)
      or not coalesce((select ar.restricted from public.rep_areas ar
                        where ar.id = public.rep_area_for(p_firm, p_account, p_state, p_zip)), false);
$function$;
revoke all on function public.rep_can_find_account(uuid, text, text, text) from public, anon, authenticated;

-- Search gets a note for companies outside your own area ("Tim's area").
alter function public.search_crm_accounts(text, uuid, integer) rename to search_crm_accounts_superseded_0086;
revoke all on function public.search_crm_accounts_superseded_0086(text, uuid, integer) from public, anon, authenticated;

create or replace function public.search_crm_accounts(p_query text, p_firm_id uuid, p_limit integer default 8)
 returns table(external_id text, name text, city text, state_code text, area_note text)
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  select a.external_id, a.name, a.city, a.state_code,
         case when not public.rep_can_see_account(a.rep_firm_id, a.external_id, a.state_code, a.zip) then
           (select coalesce(nullif((select string_agg(split_part(coalesce(p.full_name, p.email), ' ', 1), ' & ' order by p.full_name)
                                      from public.rep_area_members m join public.profiles p on p.id = m.profile_id
                                     where m.area_id = ar.id and p.is_active), '') || '''s area', ar.name)
              from public.rep_areas ar where ar.id = public.rep_area_for(a.rep_firm_id, a.external_id, a.state_code, a.zip))
         end
  from public.crm_accounts a
  where p_firm_id is not null
    and public.can_use_firm(p_firm_id)
    and a.rep_firm_id = p_firm_id
    and a.is_active
    and (public.current_role_name() = 'manager' or not public.crm_hidden_from_reps(a.relationship_type, a.business_type))
    and public.rep_can_find_account(a.rep_firm_id, a.external_id, a.state_code, a.zip)
    and p_query is not null and length(trim(p_query)) >= 2
    and (a.name ilike '%' || trim(p_query) || '%'
         or (length(split_part(public.crm_name_core(p_query), ' ', 1)) >= 2
             and split_part(public.crm_name_core(a.name), ' ', 1) = split_part(public.crm_name_core(p_query), ' ', 1)))
  order by public.rep_can_see_account(a.rep_firm_id, a.external_id, a.state_code, a.zip) desc,
           (a.name ilike '%' || trim(p_query) || '%') desc, a.name
  limit greatest(1, least(coalesce(p_limit, 8), 25));
$function$;
revoke all on function public.search_crm_accounts(text, uuid, integer) from public, anon;
grant execute on function public.search_crm_accounts(text, uuid, integer) to authenticated;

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
    and public.rep_can_find_account(a.rep_firm_id, a.external_id, a.state_code, a.zip)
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
    and public.rep_can_find_account(a.rep_firm_id, a.external_id, a.state_code, a.zip)
    and nullif(trim(coalesce(p_email, '')), '') is not null
    and c.email_key = lower(trim(p_email))
  order by (c.source = 'dataverse') desc
  limit 3;
$function$;

-- Duplicate check: the whole firm, house accounts included (names only), so a
-- rep cannot add a second copy of a company that sits in another area.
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
                     and not public.crm_hidden_from_reps(a.relationship_type, a.business_type) end)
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

-- ---------- 4. Areas follow the territory ----------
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
  v_firm public.rep_firms;
begin
  if not public.can_manage_firm_areas(p_firm) then
    raise exception 'Only AUDAC or your firm''s admins can change areas';
  end if;
  select * into v_firm from public.rep_firms where id = p_firm;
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

  -- Check every rule against the territory before changing anything.
  for r in select * from jsonb_array_elements(coalesce(p_rules, '[]'::jsonb)) loop
    v_state := upper(trim(coalesce(r->>'state', '')));
    v_from := nullif(r->>'from', '')::int;
    v_to := coalesce(nullif(r->>'to', '')::int, v_from);
    if v_state !~ '^[A-Z]{2}$' then raise exception 'Unknown state "%"', r->>'state'; end if;
    if v_from is not null and (v_from not between 0 and 999 or v_to not between v_from and 999) then
      raise exception 'ZIP range % to % for % is not a valid 3-digit range', v_from, v_to, v_state;
    end if;
    if not (v_state = any (coalesce(v_firm.states, '{}'::text[]))) then
      raise exception '% is not in %''s territory. AUDAC sets the territory; ask AUDAC if it should be added.', v_state, v_firm.name;
    end if;
    if v_from is not null and exists (select 1 from public.rep_firm_zip_ranges z where z.rep_firm_id = p_firm and z.state_code = v_state)
       and not exists (select 1 from public.rep_firm_zip_ranges z
                        where z.rep_firm_id = p_firm and z.state_code = v_state
                          and v_from <= z.zip3_end and v_to >= z.zip3_start) then
      raise exception 'ZIP % to % in % lies outside %''s part of that state', v_from, v_to, v_state, v_firm.name;
    end if;
  end loop;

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
    insert into public.rep_area_rules (area_id, state_code, zip3_start, zip3_end) values (v_id, v_state, v_from, v_to);
  end loop;
  return v_id;
end;
$function$;

-- What one rep sees: companies, leads waiting, open deals (for the Areas page).
create or replace function public.rep_visible_counts(p_user uuid)
returns jsonb
language sql
stable
security definer
set search_path to 'public'
as $function$
  with me as (select p.rep_firm_id as firm from public.profiles p where p.id = p_user)
  select jsonb_build_object(
    'companies', (select count(*) from public.crm_accounts a, me
                   where a.rep_firm_id = me.firm and a.is_active
                     and not public.crm_hidden_from_reps(a.relationship_type, a.business_type)
                     and not exists (select 1 from public.rep_firms f where f.crm_account_external_id = a.external_id)
                     and public.rep_user_sees_account(p_user, a.rep_firm_id, a.external_id, a.state_code, a.zip)),
    'leads', (select count(*) from public.crm_leads l, me
               where l.rep_firm_id = me.firm
                 and l.crm_status_reason = 'Forwarded'
                 and public.crm_lead_route(l) in ('rep', 'trade_show')
                 and l.created_on > now() - interval '60 days'
                 and not exists (select 1 from public.lead_followups f where f.lead_external_id = l.external_id)
                 and public.rep_user_sees_item(p_user, l.rep_firm_id, public.lead_owner(l.external_id), public.lead_area(l.external_id))),
    'deals', (select count(*) from public.pipeline_entries d, me
               where d.rep_firm_id = me.firm and d.status = 'Open' and d.crm_id is not null
                 and public.rep_user_sees_item(p_user, d.rep_firm_id, public.deal_owner(d.crm_id), public.deal_area(d.crm_id))));
$function$;
revoke all on function public.rep_visible_counts(uuid) from public, anon, authenticated;

-- Areas page: now with the territory, gaps, and (for managers and firm admins)
-- what each rep sees.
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
  v_manage boolean;
begin
  if v_firm is null or not (v_role in ('manager', 'executive') or v_firm = public.my_rep_firm_id()) then
    raise exception 'Not allowed to see this firm''s areas';
  end if;
  v_manage := public.can_manage_firm_areas(v_firm) or v_role = 'executive';
  return jsonb_build_object(
    'firm', (select jsonb_build_object('id', f.id, 'name', f.name, 'states', f.states, 'visibility', f.area_visibility,
                      'splits', coalesce((select jsonb_agg(jsonb_build_object('state', z.state_code, 'from', z.zip3_start, 'to', z.zip3_end) order by z.state_code)
                                            from public.rep_firm_zip_ranges z where z.rep_firm_id = f.id), '[]'::jsonb))
               from public.rep_firms f where f.id = v_firm),
    'can_manage', public.can_manage_firm_areas(v_firm),
    'me', auth.uid(),
    'reps', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'name', coalesce(p.full_name, p.email), 'email', p.email, 'admin', p.is_rep_admin,
                                                          'sees', case when v_manage then public.rep_visible_counts(p.id) end)
                                       order by coalesce(p.full_name, p.email))
                        from public.profiles p
                       where p.rep_firm_id = v_firm and p.role = 'rep' and p.is_active and p.approved_at is not null), '[]'::jsonb),
    'areas', coalesce((select jsonb_agg(jsonb_build_object(
                         'id', ar.id, 'name', ar.name, 'restricted', ar.restricted, 'sort_order', ar.sort_order,
                         'members', coalesce((select jsonb_agg(m.profile_id) from public.rep_area_members m
                                                join public.profiles p on p.id = m.profile_id
                                               where m.area_id = ar.id and p.is_active), '[]'::jsonb),
                         'rules', coalesce((select jsonb_agg(jsonb_build_object('state', r.state_code, 'from', r.zip3_start, 'to', r.zip3_end)
                                                             order by r.state_code, r.zip3_start nulls first)
                                              from public.rep_area_rules r where r.area_id = ar.id), '[]'::jsonb))
                         order by ar.sort_order, ar.created_at)
                        from public.rep_areas ar where ar.rep_firm_id = v_firm), '[]'::jsonb),
    -- Territory states no area rule mentions: their companies are in no area.
    'uncovered', coalesce((select jsonb_agg(s order by s) from public.rep_firms f, unnest(f.states) s
                            where f.id = v_firm and exists (select 1 from public.rep_areas ar where ar.rep_firm_id = v_firm)
                              and not exists (select 1 from public.rep_area_rules r join public.rep_areas ar on ar.id = r.area_id
                                               where ar.rep_firm_id = v_firm and r.state_code = s)), '[]'::jsonb),
    -- Rules for states the firm no longer has (the territory changed): they do nothing.
    'outside', coalesce((select jsonb_agg(distinct jsonb_build_object('area', ar.name, 'state', r.state_code))
                          from public.rep_area_rules r join public.rep_areas ar on ar.id = r.area_id
                          join public.rep_firms f on f.id = ar.rep_firm_id
                         where ar.rep_firm_id = v_firm and not (r.state_code = any (coalesce(f.states, '{}'::text[])))), '[]'::jsonb),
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

-- Territories page (AUDAC): the areas of every firm, and their gaps.
create or replace function public.get_areas_overview()
returns table(rep_firm_id uuid, areas jsonb, uncovered text[], outside text[])
language sql
stable
security definer
set search_path to 'public'
as $function$
  select f.id,
         (select jsonb_agg(jsonb_build_object('name', ar.name, 'restricted', ar.restricted,
                   'reps', (select count(*) from public.rep_area_members m join public.profiles p on p.id = m.profile_id
                             where m.area_id = ar.id and p.is_active and p.approved_at is not null))
                   order by ar.sort_order, ar.created_at)
            from public.rep_areas ar where ar.rep_firm_id = f.id),
         array(select s from unnest(f.states) s
                where not exists (select 1 from public.rep_area_rules r join public.rep_areas ar on ar.id = r.area_id
                                   where ar.rep_firm_id = f.id and r.state_code = s) order by s),
         array(select distinct r.state_code from public.rep_area_rules r join public.rep_areas ar on ar.id = r.area_id
                where ar.rep_firm_id = f.id and not (r.state_code = any (coalesce(f.states, '{}'::text[]))) order by 1)
    from public.rep_firms f
   where public.current_role_name() in ('manager', 'executive')
     and exists (select 1 from public.rep_areas ar where ar.rep_firm_id = f.id);
$function$;
revoke all on function public.get_areas_overview() from public, anon;
grant execute on function public.get_areas_overview() to authenticated;

-- ---------- 5. Projects from the firm's own CRM ----------
create or replace function public.rep_project_owner(p_project uuid)
returns uuid
language sql
stable
security definer
set search_path to 'public'
as $function$
  select p.id from public.rep_projects r
    join public.profiles p on p.rep_firm_id = r.rep_firm_id and p.role = 'rep' and p.is_active
                          and p.approved_at is not null and not p.is_rep_admin
                          and (lower(trim(p.full_name)) = lower(trim(r.sales_person)) or p.email = lower(trim(r.sales_person)))
   where r.id = p_project and nullif(trim(coalesce(r.sales_person, '')), '') is not null
   limit 1;
$function$;

create or replace function public.rep_project_area(p_project uuid)
returns uuid
language sql
stable
security definer
set search_path to 'public'
as $function$
  select coalesce(
    (select public.rep_area_for(r.rep_firm_id, a.external_id, a.state_code, a.zip)
       from public.crm_accounts a where a.external_id = r.dealer_account_external_id),
    (select public.deal_area(r.matched_crm_id) where r.matched_crm_id is not null),
    public.rep_area_for(r.rep_firm_id, null, public.us_state_code_from_text(r.location),
                        substring(coalesce(r.location, '') from '\m(\d{5})\M')))
    from public.rep_projects r where r.id = p_project;
$function$;

create or replace function public.rep_project_visible(p_project uuid)
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $function$
  select coalesce((select public.rep_user_sees_item(auth.uid(), r.rep_firm_id, public.rep_project_owner(r.id), public.rep_project_area(r.id))
                     from public.rep_projects r where r.id = p_project), false);
$function$;
revoke all on function public.rep_project_owner(uuid) from public, anon, authenticated;
revoke all on function public.rep_project_area(uuid) from public, anon, authenticated;
revoke all on function public.rep_project_visible(uuid) from public, anon, authenticated;

create or replace function public.get_rep_projects(p_firm_id uuid default null::uuid)
 returns table(id uuid, rep_firm_id uuid, rep_crm_id text, project_name text, location text, dealer_name text, stage text, status text, value_usd numeric, expected_close_date date, sales_person text, products text, notes text, in_last_import boolean, last_imported_at timestamp with time zone, registered boolean, crm_id text, crm_project_name text, crm_stage text, crm_dealer_value_usd numeric, crm_push_status text, crm_push_error text, dynamics_id text, dynamics_closed_at timestamp with time zone, entered_date date, first_imported_at timestamp with time zone, edited_at timestamp with time zone, matched_by text, suggested_crm_id text, suggested_name text, suggested_account text, suggested_location text, suggested_created_date date, suggested_dealer_value_usd numeric, suggested_registered boolean, match_signals jsonb)
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  select r.id, r.rep_firm_id, r.rep_crm_id, r.project_name, r.location, r.dealer_name, r.stage, r.status,
         r.value_usd, r.expected_close_date, r.sales_person, r.products, r.notes, r.in_last_import,
         r.last_imported_at, (p.crm_id is not null and p.opportunity_type = 'Registered Project'), p.crm_id, p.project_name, p.stage, p.dealer_value_usd,
         r.crm_push_status, r.crm_push_error, r.dynamics_id, r.dynamics_closed_at,
         r.entered_date, r.first_imported_at, r.edited_at,
         r.matched_by, s.crm_id, s.project_name, s.account_name, s.location, s.created_date, s.dealer_value_usd,
         (s.opportunity_type = 'Registered Project'),
         case when s.crm_id is not null then public.rep_project_match_signals(r.project_name, r.location, r.dealer_name, r.value_usd,
                                                                               s.project_name, s.location, s.account_name, s.dealer_value_usd) end
    from public.rep_projects r
    left join public.pipeline_entries p on p.crm_id = r.matched_crm_id
    left join public.pipeline_entries s on s.crm_id = r.suggested_crm_id
   where case when public.current_role_name() in ('manager', 'executive')
              then (p_firm_id is null or r.rep_firm_id = p_firm_id)
              else r.rep_firm_id = public.my_rep_firm_id() and public.rep_project_visible(r.id) end
   order by r.in_last_import desc, (r.status = 'Open') desc, r.expected_close_date nulls last, r.project_name;
$function$;

create or replace function public.update_rep_project(p_project_id uuid, p_status text, p_close date, p_value numeric, p_stage text, p_note text)
 returns void
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare v_firm uuid;
begin
  select rp.rep_firm_id into v_firm from public.rep_projects rp where rp.id = p_project_id;
  if v_firm is null then raise exception 'Project not found'; end if;
  if not public.can_import_projects_for_firm(v_firm) then raise exception 'Not allowed for this firm'; end if;
  if public.current_role_name() = 'rep' and not public.rep_project_visible(p_project_id) then
    raise exception 'This project belongs to another rep of your firm';
  end if;
  if p_status not in ('Open', 'Won', 'Lost') then raise exception 'Status must be Open, Won or Lost'; end if;
  if p_value is not null and p_value < 0 then raise exception 'The value cannot be negative'; end if;
  update public.rep_projects
     set status = p_status, expected_close_date = p_close, value_usd = p_value,
         stage = nullif(left(trim(coalesce(p_stage, '')), 100), ''),
         notes = nullif(left(trim(coalesce(p_note, '')), 2000), ''),
         edited_at = now(), edited_by = auth.uid(),
         crm_push_status = 'waiting', crm_push_attempts = 0, crm_push_error = null
   where id = p_project_id;
end;
$function$;

create or replace function public.confirm_rep_project_match(p_project_id uuid, p_same boolean)
 returns void
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare v_firm uuid; v_sugg text;
begin
  select rp.rep_firm_id, rp.suggested_crm_id into v_firm, v_sugg from public.rep_projects rp where rp.id = p_project_id;
  if v_firm is null then raise exception 'Project not found'; end if;
  if not public.can_import_projects_for_firm(v_firm) then raise exception 'Not allowed for this firm'; end if;
  if public.current_role_name() = 'rep' and not public.rep_project_visible(p_project_id) then
    raise exception 'This project belongs to another rep of your firm';
  end if;
  if v_sugg is null then raise exception 'This project has no open question'; end if;
  if p_same then
    update public.rep_projects
       set matched_crm_id = v_sugg, matched_by = case when public.current_role_name() = 'manager' then 'manager' else 'rep' end,
           suggested_crm_id = null, suggested_at = null,
           match_confirmed_at = now(), match_confirmed_by = auth.uid(),
           crm_push_status = 'waiting', crm_push_attempts = 0, crm_push_error = null
     where id = p_project_id;
  else
    update public.rep_projects
       set rejected_crm_ids = array_append(rejected_crm_ids, v_sugg),
           suggested_crm_id = null, suggested_at = null,
           match_confirmed_at = now(), match_confirmed_by = auth.uid(),
           crm_push_status = 'waiting', crm_push_attempts = 0, crm_push_error = null
     where id = p_project_id;
    perform public.match_rep_projects(v_firm);
  end if;
end;
$function$;

create or replace function public.link_rep_project(p_project_id uuid, p_crm_id text)
 returns void
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare v_firm uuid;
begin
  select rp.rep_firm_id into v_firm from public.rep_projects rp where rp.id = p_project_id;
  if v_firm is null then raise exception 'Project not found'; end if;
  if not public.can_import_projects_for_firm(v_firm) then raise exception 'Not allowed for this firm'; end if;
  if public.current_role_name() = 'rep' and not public.rep_project_visible(p_project_id) then
    raise exception 'This project belongs to another rep of your firm';
  end if;
  if p_crm_id is not null and not exists (select 1 from public.pipeline_entries pe where pe.crm_id = p_crm_id and pe.rep_firm_id = v_firm) then
    raise exception 'That deal is not one of this firm''s deals';
  end if;
  update public.rep_projects
     set matched_crm_id = p_crm_id,
         matched_by = case when p_crm_id is null then null when public.current_role_name() = 'manager' then 'manager' else 'rep' end,
         crm_push_status = 'waiting', crm_push_attempts = 0
   where id = p_project_id;
end;
$function$;

-- Direct table reads: AUDAC and the firm's admins only (the app reads through
-- get_rep_projects, which applies the area rules).
drop policy if exists rep_projects_read on public.rep_projects;
create policy rep_projects_read on public.rep_projects for select
  using (public.current_role_name() in ('manager', 'executive')
         or (rep_firm_id = public.my_rep_firm_id()
             and exists (select 1 from public.profiles p where p.id = (select auth.uid()) and p.is_rep_admin)));

-- ---------- 6. Pushes ----------
create or replace function public.assign_deal(p_crm_id text, p_profile uuid)
returns void
language plpgsql
security definer
set search_path to 'public'
as $function$
declare v_firm uuid; v_deal public.pipeline_entries;
begin
  select * into v_deal from public.pipeline_entries where crm_id = p_crm_id limit 1;
  v_firm := v_deal.rep_firm_id;
  if v_firm is null or not public.can_manage_firm_areas(v_firm) then
    raise exception 'Only AUDAC or your firm''s admins can hand out deals';
  end if;
  if p_profile is null then
    delete from public.deal_assignments where crm_id = p_crm_id;
    return;
  end if;
  if not exists (select 1 from public.profiles p where p.id = p_profile and p.rep_firm_id = v_firm and p.role = 'rep' and p.is_active and p.approved_at is not null) then
    raise exception 'Pick an active rep of this firm';
  end if;
  insert into public.deal_assignments (crm_id, profile_id, assigned_by, assigned_at)
  values (p_crm_id, p_profile, auth.uid(), now())
  on conflict (crm_id) do update set profile_id = excluded.profile_id, assigned_by = excluded.assigned_by, assigned_at = excluded.assigned_at;
  if p_profile is distinct from auth.uid() then
    perform public.enqueue_notification(p_profile, 'deal', p_crm_id || ':' || p_profile::text, 'A deal for you',
      concat_ws(' · ', v_deal.project_name, nullif(v_deal.account_name, 'Dealer not specified'), v_deal.location),
      '/territory#deals');
  end if;
end;
$function$;

-- Weekly (Monday): open deals past their expected date, to the reps
-- responsible; and leads and deals with no rep, to the firm admins of firms
-- with areas. One push per person per week.
create or replace function public.queue_area_reminders()
returns integer
language plpgsql
security definer
set search_path to 'public'
as $function$
declare v_week text := to_char(current_date, 'IYYY-IW'); v_n integer := 0; v_m integer := 0;
begin
  with deals as (
    select d.crm_id, d.rep_firm_id, d.project_name, public.deal_owner(d.crm_id) as owner, public.deal_area(d.crm_id) as area
      from public.pipeline_entries d
     where d.status = 'Open' and d.crm_id is not null
       and d.expected_close_date < current_date
       and d.expected_close_date >= current_date - interval '90 days'
       and not exists (select 1 from public.deal_status_updates u where u.crm_id = d.crm_id and u.handled_at is null)
  ), due as (
    select p.id as user_id, x.project_name
      from deals x
      join public.profiles p on p.rep_firm_id = x.rep_firm_id and p.role = 'rep' and p.is_active and p.approved_at is not null
     where public.rep_user_responsible(p.id, x.owner, x.area)
  ), sent as (
    select public.enqueue_notification(d.user_id, 'deal_reminder', d.user_id::text || ':' || v_week,
             case when count(*) = 1 then 'A deal passed its expected date' else count(*) || ' deals passed their expected date' end,
             case when count(*) = 1 then coalesce(min(d.project_name), 'Your deal') || ': still open, won or lost? Two clicks on My territory.'
                  else string_agg(coalesce(d.project_name, 'a deal'), ', ' order by d.project_name) || '. Still open, won or lost? Two clicks on My territory.' end,
             '/territory#deals')
      from due d group by d.user_id
  )
  select count(*) into v_n from sent;

  with firms as (
    select distinct ar.rep_firm_id as firm from public.rep_areas ar
  ), loose as (
    select l.rep_firm_id as firm, 1 as lead, 0 as deal
      from public.crm_leads l join firms f on f.firm = l.rep_firm_id
     where l.crm_status_reason = 'Forwarded' and public.crm_lead_route(l) in ('rep', 'trade_show')
       and l.created_on > now() - interval '60 days'
       and not exists (select 1 from public.lead_followups x where x.lead_external_id = l.external_id)
       and public.lead_owner(l.external_id) is null
       and (public.lead_area(l.external_id) is null or not public.rep_area_has_active_reps(public.lead_area(l.external_id)))
    union all
    select d.rep_firm_id, 0, 1
      from public.pipeline_entries d join firms f on f.firm = d.rep_firm_id
     where d.status = 'Open' and d.crm_id is not null
       and public.deal_owner(d.crm_id) is null
       and (public.deal_area(d.crm_id) is null or not public.rep_area_has_active_reps(public.deal_area(d.crm_id)))
  ), per_firm as (
    select firm, sum(lead) as leads, sum(deal) as deals from loose group by firm
  ), sent as (
    select public.enqueue_notification(p.id, 'no_rep', p.id::text || ':' || v_week,
             'Leads and deals without a rep',
             concat_ws(' and ', case when pf.leads > 0 then pf.leads || case when pf.leads = 1 then ' lead' else ' leads' end end,
                                case when pf.deals > 0 then pf.deals || case when pf.deals = 1 then ' open deal' else ' open deals' end end)
               || ' fall in no area. Hand them to a rep on My territory.',
             '/territory#deals')
      from per_firm pf
      join public.profiles p on p.rep_firm_id = pf.firm and p.role = 'rep' and p.is_rep_admin and p.is_active and p.approved_at is not null
  )
  select count(*) into v_m from sent;
  return v_n + v_m;
end;
$function$;
revoke all on function public.queue_area_reminders() from public, anon, authenticated;

do $$ begin
  perform cron.unschedule('area-reminders');
exception when others then null; end $$;
select cron.schedule('area-reminders', '0 14 * * 1', $cron$ select public.queue_area_reminders(); $cron$);

-- ---------- 7. AUDAC's monthly review: which rep a lead is with ----------
create or replace function public.get_lead_reps()
returns table(external_id text, rep text)
language sql
stable
security definer
set search_path to 'public'
as $function$
  select l.external_id,
         coalesce((select coalesce(p.full_name, p.email) from public.profiles p where p.id = o.owner),
                  (select nullif(string_agg(coalesce(p.full_name, p.email), ', ' order by p.full_name), '')
                     from public.rep_area_members m join public.profiles p on p.id = m.profile_id
                    where m.area_id = o.area and p.is_active and p.approved_at is not null))
    from public.crm_leads l
    cross join lateral (select public.lead_owner(l.external_id) as owner, public.lead_area(l.external_id) as area) o
   where public.current_role_name() in ('manager', 'executive')
     and l.rep_firm_id is not null
     and l.created_on > now() - interval '120 days'
     and (o.owner is not null or o.area is not null);
$function$;
revoke all on function public.get_lead_reps() from public, anon;
grant execute on function public.get_lead_reps() to authenticated;
