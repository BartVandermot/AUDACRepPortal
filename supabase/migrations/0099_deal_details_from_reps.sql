-- 0099: reps fill in a deal's missing location and dealer (Bart, 2026-12-08).
--
-- On My territory, an open deal without a location or dealer gets "Add
-- details". The rep types the location and picks the dealer from the firm's
-- own CRM companies. Same path as won / lost / moved (0096): a row in
-- deal_status_updates (status Open, no date), the portal copy changes at once,
-- and project-writeback (v12) fills the empty fields in Dynamics
-- (pvs_opportunitylocation, pvs_involvedinstallerid). Only empty fields: a
-- value already in the portal or in Dynamics is never overwritten; a change
-- of a known value goes in the note.

alter table public.deal_status_updates
  add column if not exists proposed_location text,
  add column if not exists proposed_dealer_account text,
  add column if not exists proposed_dealer_name text;

create or replace function public.submit_deal_details(p_crm_id text, p_location text, p_dealer_account text, p_note text)
returns uuid language plpgsql security definer set search_path = public
as $$
declare
  v_firm uuid := public.my_rep_firm_id();
  v_deal public.pipeline_entries;
  v_loc text := nullif(btrim(coalesce(p_location, '')), '');
  v_note text := nullif(btrim(coalesce(p_note, '')), '');
  v_dealer public.crm_accounts;
  v_id uuid;
begin
  if v_firm is null then raise exception 'Only an active rep with a firm can update deals'; end if;
  select * into v_deal from public.pipeline_entries where crm_id = p_crm_id and rep_firm_id = v_firm;
  if v_deal.id is null then raise exception 'This deal is not one of your firm''s deals'; end if;
  if not public.rep_user_sees_item(auth.uid(), v_firm, public.deal_owner(p_crm_id), public.deal_area(p_crm_id)) then
    raise exception 'This deal belongs to another rep of your firm';
  end if;
  if v_deal.status <> 'Open' then raise exception 'This deal is already closed'; end if;

  if v_loc is not null then
    if nullif(btrim(coalesce(v_deal.location, '')), '') is not null then
      raise exception 'This deal already has a location; put a correction in the note';
    end if;
    if length(v_loc) < 3 or length(v_loc) > 100 then raise exception 'Give the location as city, state'; end if;
  end if;

  if nullif(btrim(coalesce(p_dealer_account, '')), '') is not null then
    if v_deal.account_external_id is not null and coalesce(v_deal.account_name, '') not ilike 'dealer not specified%' then
      raise exception 'This deal already has a dealer; put a correction in the note';
    end if;
    select * into v_dealer from public.crm_accounts
     where external_id = p_dealer_account and rep_firm_id = v_firm and is_active;
    if v_dealer.external_id is null then raise exception 'Pick the dealer from your firm''s companies'; end if;
  end if;

  if v_loc is null and v_dealer.external_id is null and v_note is null then
    raise exception 'Nothing to send: add a location, a dealer or a note';
  end if;

  insert into public.deal_status_updates (crm_id, rep_firm_id, project_name, submitted_by, submitted_by_email,
                                          proposed_status, proposed_close_date, note,
                                          proposed_location, proposed_dealer_account, proposed_dealer_name)
  values (p_crm_id, v_firm, v_deal.project_name, auth.uid(), (select email from public.profiles where id = auth.uid()),
          'Open', null, v_note, v_loc, v_dealer.external_id, v_dealer.name)
  returning id into v_id;

  -- The portal shows it at once; the nightly sync then brings Dynamics' values.
  update public.pipeline_entries
     set location = coalesce(nullif(btrim(coalesce(location, '')), ''), v_loc),
         account_external_id = coalesce(v_dealer.external_id, account_external_id),
         account_name = coalesce(v_dealer.name, account_name)
   where crm_id = p_crm_id and status = 'Open';
  return v_id;
end;
$$;
revoke all on function public.submit_deal_details(text, text, text, text) from public, anon;
grant execute on function public.submit_deal_details(text, text, text, text) to authenticated;

-- A details-only update is not "moved": keep it out of the pending status the
-- rep sees (chip "Updating AUDAC's CRM: moved") and the feed's pending_update.
create or replace function public.get_my_deals()
returns table(crm_id text, project_name text, account_name text, location text, status text, stage text,
              opportunity_type text, dealer_value_usd numeric, dealer_value_missing integer, bom jsonb,
              created_date date, expected_close_date date, actual_close_date date,
              pending_status text, pending_close_date date, pending_at timestamptz,
              owner_id uuid, owner_name text, owner_by_hand boolean, area_id uuid)
language sql stable security definer set search_path = public
as $$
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
         and not (d.proposed_status = 'Open' and d.proposed_close_date is null)
       order by d.created_at desc limit 1
    ) u on true
   where p.rep_firm_id = public.my_rep_firm_id() and p.crm_id is not null
     and public.rep_user_sees_item(auth.uid(), p.rep_firm_id, o.owner, o.area)
   order by (p.status = 'Open') desc, p.expected_close_date nulls last, p.created_date desc;
$$;

create or replace function public.rep_feed_deals(p_firm uuid, p_days integer)
returns jsonb language sql stable security definer set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'deal_id', p.crm_id,
           'name', p.project_name,
           'type', p.opportunity_type,
           'dealer', nullif(p.account_name, 'Dealer not specified'),
           'location', nullif(btrim(p.location), ''),
           'state', public.us_state_code_from_text(p.location),
           'status', p.status,
           'stage', p.stage,
           'registered_date', p.created_date,
           'expected_close_date', p.expected_close_date,
           'actual_close_date', p.actual_close_date,
           'dealer_value_usd', p.dealer_value_usd,
           'dealer_value_complete', coalesce(p.dealer_value_missing, 0) = 0,
           'products', coalesce((select jsonb_agg(jsonb_build_object('sku', l.product_number, 'name', l.product_name, 'qty', l.quantity)
                                                   order by l.product_number)
                                   from public.pipeline_entry_products l where l.crm_id = p.crm_id), '[]'::jsonb),
           'area', (select ar.name from public.rep_areas ar where ar.id = o.area),
           'rep', (select jsonb_build_object('name', x.full_name, 'email', x.email) from public.profiles x where x.id = o.owner),
           'area_reps', coalesce((select jsonb_agg(jsonb_build_object('name', x.full_name, 'email', x.email) order by x.full_name)
                                    from public.rep_area_members m join public.profiles x on x.id = m.profile_id
                                   where m.area_id = o.area and x.is_active), '[]'::jsonb),
           'pending_update', (select jsonb_build_object('status', d.proposed_status, 'close_date', d.proposed_close_date,
                                                        'state', case when d.apply_status = 'failed' then 'failed' else 'updating' end)
                                from public.deal_status_updates d
                               where d.crm_id = p.crm_id and d.handled_at is null
                                 and not (d.proposed_status = 'Open' and d.proposed_close_date is null)
                               order by d.created_at desc limit 1),
           'synced_at', p.last_synced_at)
         order by (p.status = 'Open') desc, p.expected_close_date nulls last, p.created_date desc), '[]'::jsonb)
    from public.pipeline_entries p
    cross join lateral (select public.deal_owner(p.crm_id) as owner, public.deal_area(p.crm_id) as area) o
   where p.rep_firm_id = p_firm and p.crm_id is not null
     and (p.status = 'Open' or coalesce(p.actual_close_date, p.created_date) >= current_date - p_days);
$$;
revoke all on function public.rep_feed_deals(uuid, integer) from public, anon, authenticated;
