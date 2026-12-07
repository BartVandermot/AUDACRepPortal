-- Leads and deals per rep (Bart, 2026-12-07), on top of the areas of 0084.
--
--   * Firm admins see the whole firm; other reps only their own area
--     (rep_firms.area_visibility = 'own_area' is now the default for all firms;
--     a firm without areas is not affected).
--   * Every lead and deal has a responsible rep:
--       1. picked by hand in the portal (firm admin or AUDAC): lead_assignments
--          / deal_assignments;
--       2. else the Parent Contact in Dynamics, when that is one of the firm's
--          reps who is not a firm admin (Bart's "Forward Lead" flow sets Parent
--          Contact = the rep; a firm admin as Parent Contact means "the firm",
--          so the area decides);
--       3. else the reps of the area (lead: its state/ZIP; deal: the dealer's
--          area, else the state in the project location);
--       4. else the whole firm.
--   * A rep sees a lead/deal when they are responsible for it (or, in 'firm'
--     mode, always). New-lead pushes go to the responsible rep(s) and the
--     firm admins; reminders to the responsible rep(s).

alter table public.crm_leads add column if not exists parent_contact_external_id text;

create table if not exists public.lead_assignments (
  lead_external_id text primary key,
  profile_id uuid not null references public.profiles(id) on delete cascade,
  assigned_by uuid references public.profiles(id) on delete set null,
  assigned_at timestamptz not null default now()
);
create table if not exists public.deal_assignments (
  crm_id text primary key,
  profile_id uuid not null references public.profiles(id) on delete cascade,
  assigned_by uuid references public.profiles(id) on delete set null,
  assigned_at timestamptz not null default now()
);
alter table public.lead_assignments enable row level security;
alter table public.deal_assignments enable row level security;
revoke all on public.lead_assignments, public.deal_assignments from anon, authenticated;

alter table public.rep_firms alter column area_visibility set default 'own_area';
update public.rep_firms set area_visibility = 'own_area' where area_visibility <> 'own_area';

-- ---------- "River Falls, Wisconsin" / "MPLS, MN" / "Minnesota" -> state code ----------
create or replace function public.us_state_code_from_text(p_text text)
returns text
language sql
immutable
set search_path to 'public'
as $function$
  with s(code, name) as (values
    ('AL','alabama'),('AK','alaska'),('AZ','arizona'),('AR','arkansas'),('CA','california'),('CO','colorado'),
    ('CT','connecticut'),('DE','delaware'),('DC','district of columbia'),('FL','florida'),('GA','georgia'),
    ('HI','hawaii'),('ID','idaho'),('IL','illinois'),('IN','indiana'),('IA','iowa'),('KS','kansas'),
    ('KY','kentucky'),('LA','louisiana'),('ME','maine'),('MD','maryland'),('MA','massachusetts'),
    ('MI','michigan'),('MN','minnesota'),('MS','mississippi'),('MO','missouri'),('MT','montana'),
    ('NE','nebraska'),('NV','nevada'),('NH','new hampshire'),('NJ','new jersey'),('NM','new mexico'),
    ('NY','new york'),('NC','north carolina'),('ND','north dakota'),('OH','ohio'),('OK','oklahoma'),
    ('OR','oregon'),('PA','pennsylvania'),('RI','rhode island'),('SC','south carolina'),('SD','south dakota'),
    ('TN','tennessee'),('TX','texas'),('UT','utah'),('VT','vermont'),('VA','virginia'),('WA','washington'),
    ('WV','west virginia'),('WI','wisconsin'),('WY','wyoming')),
  t as (select lower(trim(regexp_replace(coalesce(p_text, ''), '\s+', ' ', 'g'))) as txt),
  l as (select txt, trim(regexp_replace(txt, '^.*,', '')) as part from t)
  select coalesce(
    (select s.code from s, l where lower(s.code) = regexp_replace(l.part, '[^a-z]', '', 'g') and length(l.part) <= 4),
    (select s.code from s, l where s.name = l.part),
    (select s.code from s, l where l.txt ~ ('(^|[^a-z])' || s.name || '($|[^a-z])') order by length(s.name) desc limit 1));
$function$;

-- ---------- Responsible rep ----------
create or replace function public.lead_owner(p_lead text)
returns uuid
language sql
stable
security definer
set search_path to 'public'
as $function$
  select coalesce(
    (select a.profile_id from public.lead_assignments a
       join public.crm_leads l on l.external_id = a.lead_external_id
       join public.profiles p on p.id = a.profile_id
      where a.lead_external_id = p_lead and p.rep_firm_id = l.rep_firm_id and p.is_active),
    (select p.id from public.crm_leads l
       join public.profiles p on p.crm_contact_external_id = l.parent_contact_external_id
                             and p.rep_firm_id = l.rep_firm_id and p.role = 'rep'
                             and p.is_active and p.approved_at is not null and not p.is_rep_admin
      where l.external_id = p_lead and l.parent_contact_external_id is not null
      limit 1));
$function$;

create or replace function public.lead_area(p_lead text)
returns uuid
language sql
stable
security definer
set search_path to 'public'
as $function$
  select public.rep_area_for(l.rep_firm_id, null, coalesce(l.state_code, l.state_raw), l.zip)
    from public.crm_leads l where l.external_id = p_lead;
$function$;

create or replace function public.deal_owner(p_crm_id text)
returns uuid
language sql
stable
security definer
set search_path to 'public'
as $function$
  select coalesce(
    (select a.profile_id from public.deal_assignments a
       join public.pipeline_entries d on d.crm_id = a.crm_id
       join public.profiles p on p.id = a.profile_id
      where a.crm_id = p_crm_id and p.rep_firm_id = d.rep_firm_id and p.is_active
      limit 1),
    (select p.id from public.pipeline_entries d
       join public.profiles p on p.crm_contact_external_id = d.contact_external_id
                             and p.rep_firm_id = d.rep_firm_id and p.role = 'rep'
                             and p.is_active and p.approved_at is not null and not p.is_rep_admin
      where d.crm_id = p_crm_id and d.contact_external_id is not null
      limit 1));
$function$;

create or replace function public.deal_area(p_crm_id text)
returns uuid
language sql
stable
security definer
set search_path to 'public'
as $function$
  select coalesce(
    (select public.rep_area_for(d.rep_firm_id, a.external_id, a.state_code, a.zip)
       from public.crm_accounts a where a.external_id = d.account_external_id),
    public.rep_area_for(d.rep_firm_id, null, public.us_state_code_from_text(d.location), null))
    from public.pipeline_entries d where d.crm_id = p_crm_id
   limit 1;
$function$;

-- Is this user one of the responsible reps (owner, else area reps, else whole firm)?
create or replace function public.rep_user_responsible(p_user uuid, p_owner uuid, p_area uuid)
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $function$
  select case when p_owner is not null then p_owner = p_user
              else p_area is null
                   or not exists (select 1 from public.rep_area_members m where m.area_id = p_area)
                   or exists (select 1 from public.rep_area_members m where m.area_id = p_area and m.profile_id = p_user) end;
$function$;

-- May this user see a lead/deal of this firm with this owner and area?
create or replace function public.rep_user_sees_item(p_user uuid, p_firm uuid, p_owner uuid, p_area uuid)
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $function$
  select exists (select 1 from public.profiles p where p.id = p_user
                   and (p.role in ('manager', 'executive') or (p.is_rep_admin and p.rep_firm_id = p_firm)))
      or (p_owner is not null and (p_owner = p_user
          or (select f.area_visibility = 'firm' from public.rep_firms f where f.id = p_firm)))
      or (p_owner is null and public.rep_user_sees_area(p_user, p_area));
$function$;

revoke all on function public.lead_owner(text) from public, anon, authenticated;
revoke all on function public.lead_area(text) from public, anon, authenticated;
revoke all on function public.deal_owner(text) from public, anon, authenticated;
revoke all on function public.deal_area(text) from public, anon, authenticated;
revoke all on function public.rep_user_responsible(uuid, uuid, uuid) from public, anon, authenticated;
revoke all on function public.rep_user_sees_item(uuid, uuid, uuid, uuid) from public, anon, authenticated;

-- ---------- Leads: new columns -> new function, old one kept as superseded ----------
alter function public.get_my_leads() rename to get_my_leads_superseded_0085;
revoke all on function public.get_my_leads_superseded_0085() from public, anon, authenticated;

create or replace function public.get_my_leads()
 returns table(external_id text, full_name text, company text, email text, phone text, city text, state_code text, subject text, description text, source text, created_on timestamp with time zone, route text, crm_status_reason text, outcome text, outcome_note text, outcome_at timestamp with time zone, outcome_by text,
               owner_id uuid, owner_name text, owner_by_hand boolean, area_id uuid)
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  select l.external_id, l.full_name, l.company, l.email, l.phone, l.city, coalesce(l.state_code, l.state_raw),
         l.subject, l.description, coalesce(l.web_source, l.source), l.created_on,
         public.crm_lead_route(l), l.crm_status_reason,
         f.outcome, f.note, f.created_at, f.submitted_by_name,
         o.owner, (select coalesce(p.full_name, p.email) from public.profiles p where p.id = o.owner),
         exists (select 1 from public.lead_assignments a where a.lead_external_id = l.external_id), o.area
    from public.crm_leads l
    cross join lateral (select public.lead_owner(l.external_id) as owner,
                               public.rep_area_for(l.rep_firm_id, null, coalesce(l.state_code, l.state_raw), l.zip) as area) o
    left join lateral (
      select x.outcome, x.note, x.created_at, x.submitted_by_name
        from public.lead_followups x where x.lead_external_id = l.external_id
       order by x.created_at desc limit 1
    ) f on true
   where l.rep_firm_id = public.my_rep_firm_id()
     and (l.crm_status_reason in ('Forwarded', 'Qualified') or f.outcome is not null)
     and (public.crm_lead_route(l) in ('rep', 'trade_show')
          or (public.crm_lead_route(l) = 'info' and l.created_on >= now() - interval '12 months'))
     and public.rep_user_sees_item(auth.uid(), l.rep_firm_id, o.owner, o.area)
   order by l.created_on desc;
$function$;
revoke all on function public.get_my_leads() from public, anon;
grant execute on function public.get_my_leads() to authenticated;

-- ---------- Deals ----------
alter function public.get_my_deals() rename to get_my_deals_superseded_0085;
revoke all on function public.get_my_deals_superseded_0085() from public, anon, authenticated;

create or replace function public.get_my_deals()
 returns table(crm_id text, project_name text, account_name text, location text, status text, stage text, opportunity_type text, dealer_value_usd numeric, dealer_value_missing integer, bom jsonb, created_date date, expected_close_date date, actual_close_date date, pending_status text, pending_close_date date, pending_at timestamp with time zone,
               owner_id uuid, owner_name text, owner_by_hand boolean, area_id uuid)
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
         u.proposed_status, u.proposed_close_date, u.created_at,
         o.owner, (select coalesce(x.full_name, x.email) from public.profiles x where x.id = o.owner),
         exists (select 1 from public.deal_assignments a where a.crm_id = p.crm_id), o.area
    from public.pipeline_entries p
    cross join lateral (select public.deal_owner(p.crm_id) as owner, public.deal_area(p.crm_id) as area) o
    left join lateral (
      select d.proposed_status, d.proposed_close_date, d.created_at
        from public.deal_status_updates d
       where d.crm_id = p.crm_id and d.handled_at is null
       order by d.created_at desc limit 1
    ) u on true
   where p.rep_firm_id = public.my_rep_firm_id() and p.crm_id is not null
     and public.rep_user_sees_item(auth.uid(), p.rep_firm_id, o.owner, o.area)
   order by (p.status = 'Open') desc, p.expected_close_date nulls last, p.created_date desc;
$function$;
revoke all on function public.get_my_deals() from public, anon;
grant execute on function public.get_my_deals() to authenticated;

-- ---------- Follow-up only on what you can see ----------
create or replace function public.submit_deal_update(p_crm_id text, p_status text, p_close_date date, p_note text)
 returns uuid
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_firm uuid := public.my_rep_firm_id();
  v_deal public.pipeline_entries;
  v_id uuid;
begin
  if v_firm is null then raise exception 'Only an active rep with a firm can update deals'; end if;
  if p_status not in ('Open', 'Won', 'Lost') then raise exception 'Status must be Open, Won or Lost'; end if;
  select * into v_deal from public.pipeline_entries where crm_id = p_crm_id and rep_firm_id = v_firm;
  if v_deal.id is null then raise exception 'This deal is not one of your firm''s deals'; end if;
  if not public.rep_user_sees_item(auth.uid(), v_firm, public.deal_owner(p_crm_id), public.deal_area(p_crm_id)) then
    raise exception 'This deal belongs to another rep of your firm';
  end if;
  insert into public.deal_status_updates (crm_id, rep_firm_id, project_name, submitted_by, submitted_by_email, proposed_status, proposed_close_date, note)
  values (p_crm_id, v_firm, v_deal.project_name, auth.uid(), (select email from public.profiles where id = auth.uid()),
          p_status, p_close_date, nullif(trim(coalesce(p_note, '')), ''))
  returning id into v_id;
  return v_id;
end;
$function$;

create or replace function public.submit_lead_followup(p_lead text, p_outcome text, p_note text)
 returns uuid
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_firm uuid := public.my_rep_firm_id();
  v_id uuid;
begin
  if v_firm is null then raise exception 'Only an active rep with a firm can report on leads'; end if;
  if p_outcome not in ('contacted', 'meeting', 'project', 'not_relevant') then raise exception 'Unknown outcome'; end if;
  if not exists (select 1 from public.crm_leads l
                  where l.external_id = p_lead and l.rep_firm_id = v_firm
                    and public.crm_lead_route(l) in ('rep', 'trade_show')) then
    raise exception 'This lead was not forwarded to your firm';
  end if;
  if not public.rep_user_sees_item(auth.uid(), v_firm, public.lead_owner(p_lead), public.lead_area(p_lead)) then
    raise exception 'This lead belongs to another rep of your firm';
  end if;
  insert into public.lead_followups (lead_external_id, rep_firm_id, submitted_by, submitted_by_name, outcome, note)
  values (p_lead, v_firm, auth.uid(),
          (select coalesce(full_name, email) from public.profiles where id = auth.uid()),
          p_outcome, nullif(trim(coalesce(p_note, '')), ''))
  returning id into v_id;
  return v_id;
end;
$function$;

-- ---------- Hand a lead or deal to a rep (firm admin or AUDAC) ----------
create or replace function public.assign_lead(p_lead text, p_profile uuid)
returns void
language plpgsql
security definer
set search_path to 'public'
as $function$
declare v_firm uuid; v_lead public.crm_leads;
begin
  select * into v_lead from public.crm_leads where external_id = p_lead;
  v_firm := v_lead.rep_firm_id;
  if v_firm is null or not public.can_manage_firm_areas(v_firm) then
    raise exception 'Only AUDAC or your firm''s admins can hand out leads';
  end if;
  if p_profile is null then
    delete from public.lead_assignments where lead_external_id = p_lead;
    return;
  end if;
  if not exists (select 1 from public.profiles p where p.id = p_profile and p.rep_firm_id = v_firm and p.role = 'rep' and p.is_active and p.approved_at is not null) then
    raise exception 'Pick an active rep of this firm';
  end if;
  insert into public.lead_assignments (lead_external_id, profile_id, assigned_by, assigned_at)
  values (p_lead, p_profile, auth.uid(), now())
  on conflict (lead_external_id) do update set profile_id = excluded.profile_id, assigned_by = excluded.assigned_by, assigned_at = excluded.assigned_at;
  if p_profile is distinct from auth.uid() then
    perform public.enqueue_notification(p_profile, 'lead', p_lead, 'A lead for you',
      concat_ws(' · ', coalesce(v_lead.company, v_lead.full_name), nullif(concat_ws(', ', v_lead.city, coalesce(v_lead.state_code, v_lead.state_raw)), '')),
      '/territory#leads');
  end if;
end;
$function$;

create or replace function public.assign_deal(p_crm_id text, p_profile uuid)
returns void
language plpgsql
security definer
set search_path to 'public'
as $function$
declare v_firm uuid;
begin
  select rep_firm_id into v_firm from public.pipeline_entries where crm_id = p_crm_id limit 1;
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
end;
$function$;

revoke all on function public.assign_lead(text, uuid) from public, anon;
revoke all on function public.assign_deal(text, uuid) from public, anon;
grant execute on function public.assign_lead(text, uuid) to authenticated;
grant execute on function public.assign_deal(text, uuid) to authenticated;

-- ---------- Pushes ----------
create or replace function public.notify_new_lead()
 returns trigger
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare v_area uuid; v_owner uuid;
begin
  begin
    if new.rep_firm_id is null or new.crm_status_reason is distinct from 'Forwarded'
       or public.crm_lead_route(new) <> 'rep' or coalesce(new.created_on, now()) < now() - interval '14 days' then
      return new;
    end if;
    if tg_op = 'UPDATE' and public.crm_lead_route(old) = 'rep' and old.rep_firm_id is not distinct from new.rep_firm_id
       and old.parent_contact_external_id is not distinct from new.parent_contact_external_id then
      return new;
    end if;
    v_area := public.rep_area_for(new.rep_firm_id, null, coalesce(new.state_code, new.state_raw), new.zip);
    v_owner := public.lead_owner(new.external_id);
    perform public.enqueue_notification(p.id, 'lead', new.external_id, 'New lead from AUDAC',
      concat_ws(' · ', coalesce(new.company, new.full_name), nullif(concat_ws(', ', new.city, coalesce(new.state_code, new.state_raw)), '')),
      '/territory#leads')
    from public.profiles p where p.rep_firm_id = new.rep_firm_id and p.role = 'rep' and coalesce(p.is_active, true)
      and p.approved_at is not null
      and (p.is_rep_admin or public.rep_user_responsible(p.id, v_owner, v_area));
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
      cross join lateral (select public.lead_owner(l.external_id) as owner,
                                 public.rep_area_for(l.rep_firm_id, null, coalesce(l.state_code, l.state_raw), l.zip) as area) o
      join public.profiles p on p.rep_firm_id = l.rep_firm_id and p.role = 'rep' and coalesce(p.is_active, true)
                            and p.approved_at is not null
     where l.rep_firm_id is not null
       and l.crm_status_reason = 'Forwarded'
       and public.crm_lead_route(l) in ('rep', 'trade_show')
       and l.created_on < now() - interval '10 days'
       and l.created_on > now() - interval '60 days'
       and not exists (select 1 from public.lead_followups f where f.lead_external_id = l.external_id)
       and not exists (select 1 from public.lead_reminders r where r.lead_external_id = l.external_id and r.user_id = p.id)
       and public.rep_user_responsible(p.id, o.owner, o.area)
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

-- ---------- Firm admins: follow-up per rep ----------
alter function public.get_my_team() rename to get_my_team_superseded_0085;
revoke all on function public.get_my_team_superseded_0085() from public, anon, authenticated;

create or replace function public.get_my_team()
 returns table(rep_id uuid, full_name text, email text, is_rep_admin boolean, last_sign_in_at timestamp with time zone, last_activity_date date, acts_this_month bigint, acts_prev_month bigint, acts_30d bigint,
               leads_waiting bigint, deals_open bigint, deals_past_date bigint)
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  with me as (
    select p.rep_firm_id from public.profiles p
     where p.id = auth.uid() and p.role = 'rep' and p.is_active and p.is_rep_admin and p.rep_firm_id is not null
       and p.approved_at is not null
  ), leads as (
    select l.external_id, public.lead_owner(l.external_id) as owner,
           public.rep_area_for(l.rep_firm_id, null, coalesce(l.state_code, l.state_raw), l.zip) as area
      from public.crm_leads l join me on me.rep_firm_id = l.rep_firm_id
     where l.crm_status_reason = 'Forwarded'
       and public.crm_lead_route(l) in ('rep', 'trade_show')
       and l.created_on > now() - interval '60 days'
       and not exists (select 1 from public.lead_followups f where f.lead_external_id = l.external_id)
  ), deals as (
    select d.crm_id, d.expected_close_date, public.deal_owner(d.crm_id) as owner, public.deal_area(d.crm_id) as area
      from public.pipeline_entries d join me on me.rep_firm_id = d.rep_firm_id
     where d.status = 'Open' and d.crm_id is not null
  )
  select p.id, p.full_name, p.email, p.is_rep_admin,
         u.last_sign_in_at,
         (select max(e.entry_date) from public.activity_entries e where e.created_by = p.id),
         (select count(*) from public.activity_entries e where e.created_by = p.id and e.reporting_month = to_char(current_date, 'YYYY-MM')),
         (select count(*) from public.activity_entries e where e.created_by = p.id and e.reporting_month = to_char(current_date - interval '1 month', 'YYYY-MM')),
         (select count(*) from public.activity_entries e where e.created_by = p.id and e.submitted_at >= now() - interval '30 days'),
         (select count(*) from leads x where public.rep_user_responsible(p.id, x.owner, x.area)),
         (select count(*) from deals x where public.rep_user_responsible(p.id, x.owner, x.area)),
         (select count(*) from deals x where public.rep_user_responsible(p.id, x.owner, x.area) and x.expected_close_date < current_date)
    from public.profiles p
    join auth.users u on u.id = p.id
    join me on me.rep_firm_id = p.rep_firm_id
   where p.role = 'rep' and p.is_active and p.approved_at is not null
   order by 7 desc, p.full_name nulls last;
$function$;
revoke all on function public.get_my_team() from public, anon;
grant execute on function public.get_my_team() to authenticated;

-- ---------- Who covers a place (for forwarding a lead from Dynamics) ----------
create or replace function public.who_covers(p_firm uuid, p_state text, p_zip text)
returns jsonb
language sql
stable
security definer
set search_path to 'public'
as $function$
  select case when public.current_role_name() in ('manager', 'executive') or p_firm = public.my_rep_firm_id() then
    (select jsonb_build_object('area', ar.id, 'name', ar.name,
              'reps', coalesce((select jsonb_agg(coalesce(p.full_name, p.email) order by p.full_name)
                                  from public.rep_area_members m join public.profiles p on p.id = m.profile_id
                                 where m.area_id = ar.id and p.is_active), '[]'::jsonb))
       from public.rep_areas ar
      where ar.id = public.rep_area_for(p_firm, null, public.us_state_code_from_text(p_state), p_zip)
         or ar.id = public.rep_area_for(p_firm, null, upper(trim(p_state)), p_zip)
      limit 1)
  end;
$function$;
revoke all on function public.who_covers(uuid, text, text) from public, anon;
grant execute on function public.who_covers(uuid, text, text) to authenticated;
