-- 0087: monthly review per rep, next to the firm.
--
-- The firm's RAG (get_rag_scorecard) stays the basis of the review. This adds
-- a per-rep breakdown for firms with more than one rep, for AUDAC staff only
-- (RAG stays hidden from reps).
--
-- Per rep:
--   activities / demo gear  = entries the rep logged in the month (created_by)
--   leads_followed_up       = lead follow-ups the rep reported in the month
--   leads_waiting           = leads the rep is responsible for, no follow-up, older than 14 days (now)
--   open deals / past date  = open deals the rep is responsible for (now)
--   new_deals               = deals created in the month the rep is responsible for
-- A rep's own items: handed to the rep, Dynamics Parent Contact is the rep, or
-- the rep is in the item's area (an area with active reps). Items for the
-- whole firm (no rep, no area) are counted on the "No specific rep" row, so a
-- firm without areas does not repeat every deal on every rep.
--
-- RAG per rep (informational):
--   Red   = nothing logged in the month
--   Amber = 1-3 activities, or a lead waiting > 14 days, or an open deal past its date
--   Green = 4+ activities and nothing waiting
--
-- One extra row (rep_id null, "No specific rep") counts activities not logged
-- by one of the firm's current reps (imports, CRM feeds, AUDAC, former reps)
-- and leads/deals for the whole firm. Test accounts are left out.

create or replace function public.rep_item_is_own(p_user uuid, p_owner uuid, p_area uuid)
returns boolean language sql stable security definer set search_path = public
as $$
  select case when p_owner is not null then p_owner = p_user
              else p_area is not null and public.rep_area_has_active_reps(p_area)
                   and exists (select 1 from public.rep_area_members m where m.area_id = p_area and m.profile_id = p_user) end;
$$;
revoke all on function public.rep_item_is_own(uuid, uuid, uuid) from public, anon, authenticated;

create or replace function public.get_rep_scorecard(p_month text, p_firm uuid)
returns table(rep_id uuid, full_name text, is_rep_admin boolean, areas text,
              activity_count bigint, demo_gear_count bigint, leads_followed_up bigint,
              leads_waiting bigint, open_deals bigint, open_deals_value_usd numeric,
              deals_past_date bigint, new_deals bigint, rag_status text)
language sql stable security definer set search_path = public
as $$
  with ok as (
    select 1 where public.current_role_name() in ('manager', 'executive')
  ), reps as (
    select p.id, p.full_name, p.is_rep_admin
      from public.profiles p, ok
     where p.rep_firm_id = p_firm and p.role = 'rep' and p.is_active and p.approved_at is not null
       and not coalesce(p.is_test_account, false)
  ), leads as (
    select public.lead_owner(l.external_id) as owner,
           public.rep_area_for(l.rep_firm_id, null, coalesce(l.state_code, l.state_raw), l.zip) as area
      from public.crm_leads l, ok
     where l.rep_firm_id = p_firm
       and l.crm_status_reason = 'Forwarded'
       and public.crm_lead_route(l) in ('rep', 'trade_show')
       and l.created_on > now() - interval '60 days'
       and l.created_on < now() - interval '14 days'
       and not exists (select 1 from public.lead_followups f where f.lead_external_id = l.external_id)
  ), deals as (
    select d.status, d.value_usd, d.expected_close_date, d.created_date,
           public.deal_owner(d.crm_id) as owner, public.deal_area(d.crm_id) as area
      from public.pipeline_entries d, ok
     where d.rep_firm_id = p_firm and d.crm_id is not null
       and (d.status = 'Open' or to_char(d.created_date, 'YYYY-MM') = p_month)
  ), per_rep as (
    select r.id, r.full_name, r.is_rep_admin,
           (select string_agg(a.name, ', ' order by a.name)
              from public.rep_area_members m join public.rep_areas a on a.id = m.area_id
             where m.profile_id = r.id) as areas,
           (select count(*) from public.activity_entries e
             where e.rep_firm_id = p_firm and e.created_by = r.id and e.reporting_month = p_month) as acts,
           (select count(*) from public.activity_entries e
             where e.rep_firm_id = p_firm and e.created_by = r.id and e.reporting_month = p_month and e.demo_gear_used) as demo,
           (select count(*) from public.lead_followups f
             where f.rep_firm_id = p_firm and f.submitted_by = r.id and to_char(f.created_at, 'YYYY-MM') = p_month) as fu,
           (select count(*) from leads x where public.rep_item_is_own(r.id, x.owner, x.area)) as waiting,
           (select count(*) from deals x where x.status = 'Open' and public.rep_item_is_own(r.id, x.owner, x.area)) as open_n,
           (select coalesce(sum(x.value_usd), 0) from deals x where x.status = 'Open' and public.rep_item_is_own(r.id, x.owner, x.area)) as open_v,
           (select count(*) from deals x where x.status = 'Open' and x.expected_close_date < current_date
                                         and public.rep_item_is_own(r.id, x.owner, x.area)) as past,
           (select count(*) from deals x where to_char(x.created_date, 'YYYY-MM') = p_month
                                         and public.rep_item_is_own(r.id, x.owner, x.area)) as new_n
      from reps r
  )
  select id, full_name, is_rep_admin, areas, acts, demo, fu, waiting, open_n, open_v, past, new_n,
         case when acts = 0 then 'Red'
              when acts < 4 or waiting > 0 or past > 0 then 'Amber'
              else 'Green' end
    from per_rep
  union all
  select * from (
    select null::uuid, 'No specific rep'::text, null::boolean, null::text,
           (select count(*) from public.activity_entries e, ok
             where e.rep_firm_id = p_firm and e.reporting_month = p_month
               and (e.created_by is null or e.created_by not in (select id from reps))) as acts,
           (select count(*) from public.activity_entries e, ok
             where e.rep_firm_id = p_firm and e.reporting_month = p_month and e.demo_gear_used
               and (e.created_by is null or e.created_by not in (select id from reps))),
           null::bigint,
           (select count(*) from leads x where not exists (select 1 from reps r where public.rep_item_is_own(r.id, x.owner, x.area))) as waiting,
           (select count(*) from deals x where x.status = 'Open' and not exists (select 1 from reps r where public.rep_item_is_own(r.id, x.owner, x.area))) as open_n,
           (select coalesce(sum(x.value_usd), 0) from deals x where x.status = 'Open' and not exists (select 1 from reps r where public.rep_item_is_own(r.id, x.owner, x.area))),
           (select count(*) from deals x where x.status = 'Open' and x.expected_close_date < current_date and not exists (select 1 from reps r where public.rep_item_is_own(r.id, x.owner, x.area))),
           (select count(*) from deals x where to_char(x.created_date, 'YYYY-MM') = p_month and not exists (select 1 from reps r where public.rep_item_is_own(r.id, x.owner, x.area))),
           null::text
      from ok
  ) z where z.acts > 0 or z.waiting > 0 or z.open_n > 0
  order by 5 desc, 2;
$$;

revoke all on function public.get_rep_scorecard(text, uuid) from public, anon;
grant execute on function public.get_rep_scorecard(text, uuid) to authenticated;
