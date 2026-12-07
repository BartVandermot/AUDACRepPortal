-- 0089: the leads feed (get_leads) tells the firm's CRM which rep a lead is for.
--
-- Since 0084-0086 a firm can split its territory into areas, and a lead can be
-- handed to a rep by hand. The CRM feed still returned every lead without a
-- rep, so Zoho could not assign it. Two fields are added (old fields unchanged):
--   area        name of the area the lead falls in, or null
--   rep_emails  email(s) of the rep(s) responsible: the rep it was handed to,
--               else the active reps of its area; empty = the whole firm
-- Same rule as the portal (lead_owner, lead_area, active approved reps).

create or replace function public.rep_feed_leads(p_firm uuid, p_days integer)
returns jsonb language sql stable security definer set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', l.external_id, 'created_on', l.created_on,
           'full_name', l.full_name, 'company', l.company, 'email', l.email, 'phone', l.phone,
           'city', l.city, 'state', coalesce(l.state_code, l.state_raw), 'zip', l.zip, 'country', l.country_code,
           'subject', l.subject, 'description', l.description, 'source', coalesce(l.web_source, l.source),
           'follow_up', public.crm_lead_route(l) in ('rep', 'trade_show'),
           'area', (select a.name from public.rep_areas a where a.id = o.area),
           'rep_emails', case
              when o.owner is not null then
                coalesce((select jsonb_agg(p.email) from public.profiles p where p.id = o.owner and p.email is not null), '[]'::jsonb)
              else
                coalesce((select jsonb_agg(p.email order by p.email)
                            from public.rep_area_members m join public.profiles p on p.id = m.profile_id
                           where m.area_id = o.area and p.is_active and p.approved_at is not null and p.email is not null), '[]'::jsonb)
            end,
           'outcome', f.outcome, 'outcome_note', f.note, 'outcome_at', f.created_at)
         order by l.created_on desc), '[]')
    from public.crm_leads l
    cross join lateral (select public.lead_owner(l.external_id) as owner, public.lead_area(l.external_id) as area) o
    left join lateral (
      select x.outcome, x.note, x.created_at from public.lead_followups x
       where x.lead_external_id = l.external_id order by x.created_at desc limit 1
    ) f on true
   where l.rep_firm_id = p_firm
     and l.created_on >= now() - make_interval(days => p_days)
     and (l.crm_status_reason in ('Forwarded', 'Qualified') or f.outcome is not null)
     and (public.crm_lead_route(l) in ('rep', 'trade_show')
          or (public.crm_lead_route(l) = 'info' and l.created_on >= now() - interval '12 months'));
$$;
