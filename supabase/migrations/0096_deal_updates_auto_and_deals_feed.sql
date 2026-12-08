-- 0096: deal updates go to Dynamics by themselves, and the deals feed for
-- rep CRMs (Bart, 2026-12-08: "zorg ervoor dat ipv update sent, dit
-- automatisch overal geupdate wordt" + "bouw maar" on Tony's request).
--
-- 1. A won / lost / moved update from a rep (Update button on My territory,
--    or their CRM through the feed) no longer waits for a manager's Apply:
--    the portal's own copy of the deal changes right away, and
--    project-writeback (every 5 minutes) closes the deal or moves its date
--    in Dynamics. The admin page keeps a log; failures and notes show there.
-- 2. Feed, with the new "deals" permission on a key (a manager turns it on
--    per key on /feeds, like "leads"):
--      {"type": "get_deals"}           the firm's deals (open + closed in the last N days)
--      "deal_updates": [...]           the same update as the Update button
--    and on projects: "audac_deal_id" links the rep's opportunity to our
--    deal, so it isn't shown (or sent to Dynamics) a second time.

-- ---------------------------------------------------------------- updates
alter table public.deal_status_updates alter column submitted_by drop not null;   -- from a rep CRM without a portal login
alter table public.deal_status_updates add column if not exists source text;      -- null = the portal, else the CRM ('zoho')
alter table public.deal_status_updates add column if not exists apply_status text not null default 'waiting'
  check (apply_status in ('waiting', 'applied', 'skipped', 'failed'));
alter table public.deal_status_updates add column if not exists apply_error text;
alter table public.deal_status_updates add column if not exists apply_attempts integer not null default 0;
alter table public.deal_status_updates add column if not exists applied_at timestamptz;
update public.deal_status_updates set apply_status = 'applied', applied_at = handled_at
 where handled_at is not null and apply_status = 'waiting';

-- The portal's copy of the deal follows the update at once (Dynamics follows
-- within minutes; the nightly sync then brings Dynamics' own values).
create or replace function public.deal_update_portal_copy(p_crm_id text, p_status text, p_date date)
returns void language plpgsql security definer set search_path = public
as $$
begin
  if p_status in ('Won', 'Lost') then
    update public.pipeline_entries
       set status = p_status, stage = p_status, actual_close_date = coalesce(p_date, current_date)
     where crm_id = p_crm_id and status = 'Open';
  elsif p_status = 'Open' and p_date is not null then
    update public.pipeline_entries set expected_close_date = p_date
     where crm_id = p_crm_id and status = 'Open';
  end if;
end;
$$;
revoke all on function public.deal_update_portal_copy(text, text, date) from public, anon, authenticated;

create or replace function public.submit_deal_update(p_crm_id text, p_status text, p_close_date date, p_note text)
returns uuid language plpgsql security definer set search_path = public
as $$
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
  if v_deal.status <> 'Open' then raise exception 'This deal is already closed'; end if;
  if p_status = 'Open' and p_close_date is null then raise exception 'Give the new expected close date'; end if;
  insert into public.deal_status_updates (crm_id, rep_firm_id, project_name, submitted_by, submitted_by_email, proposed_status, proposed_close_date, note)
  values (p_crm_id, v_firm, v_deal.project_name, auth.uid(), (select email from public.profiles where id = auth.uid()),
          p_status, p_close_date, nullif(trim(coalesce(p_note, '')), ''))
  returning id into v_id;
  perform public.deal_update_portal_copy(p_crm_id, p_status, p_close_date);
  return v_id;
end;
$$;
revoke all on function public.submit_deal_update(text, text, date, text) from public, anon;
grant execute on function public.submit_deal_update(text, text, date, text) to authenticated;

-- ---------------------------------------------------------------- feed: permission
create or replace function public.set_rep_api_key_deals(p_id uuid, p_on boolean)
returns void language plpgsql security definer set search_path = public
as $$
begin
  if coalesce(public.current_role_name(), '') <> 'manager' then raise exception 'Managers only'; end if;
  update public.rep_api_keys
     set scopes = case when p_on then array(select distinct unnest(scopes || '{deals}'::text[]) order by 1)
                       else array_remove(scopes, 'deals') end
   where id = p_id and revoked_at is null;
  if not found then raise exception 'Key not found or revoked'; end if;
end;
$$;
revoke all on function public.set_rep_api_key_deals(uuid, boolean) from public, anon;
grant execute on function public.set_rep_api_key_deals(uuid, boolean) to authenticated;

-- ---------------------------------------------------------------- feed: read deals
-- The firm's deals as its reps see them under "Your deals": open ones, and
-- those closed in the last p_days days.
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
                               order by d.created_at desc limit 1),
           'synced_at', p.last_synced_at)
         order by (p.status = 'Open') desc, p.expected_close_date nulls last, p.created_date desc), '[]'::jsonb)
    from public.pipeline_entries p
    cross join lateral (select public.deal_owner(p.crm_id) as owner, public.deal_area(p.crm_id) as area) o
   where p.rep_firm_id = p_firm and p.crm_id is not null
     and (p.status = 'Open' or coalesce(p.actual_close_date, p.created_date) >= current_date - p_days);
$$;
revoke all on function public.rep_feed_deals(uuid, integer) from public, anon, authenticated;

-- ---------------------------------------------------------------- feed: deal update
-- Same as the Update button. A CRM that sends its stage on every sync must
-- not flood us: an update that changes nothing is answered "unchanged".
create or replace function public.rep_feed_apply_deal_update(p_firm uuid, p_source text, p_label text, p_item jsonb)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare
  v_deal_id text := nullif(btrim(coalesce(p_item->>'deal_id', p_item->>'audac_deal_id', p_item->>'id')), '');
  v_raw text := lower(btrim(coalesce(p_item->>'status', p_item->>'stage', '')));
  v_status text;
  v_date date;
  v_note text := nullif(left(btrim(p_item->>'note'), 2000), '');
  v_email text := lower(nullif(btrim(p_item->>'rep_email'), ''));
  v_deal public.pipeline_entries;
  v_by uuid;
  v_id uuid;
begin
  if v_deal_id is null then return jsonb_build_object('result', 'rejected', 'message', 'Missing deal_id'); end if;
  v_status := case when v_raw ~ 'won' then 'Won'
                   when v_raw ~ '(lost|dead|cancel)' then 'Lost'
                   when v_raw ~ '(open|moved|progress|pending|delay)' then 'Open' end;
  if v_status is null then return jsonb_build_object('result', 'rejected', 'message', 'status must be won, lost or open (moved)'); end if;
  begin
    v_date := nullif(left(coalesce(p_item->>'close_date', p_item->>'date', p_item->>'expected_close_date', ''), 10), '')::date;
  exception when others then
    return jsonb_build_object('result', 'rejected', 'message', 'close_date must be YYYY-MM-DD');
  end;
  if v_status = 'Open' and v_date is null then
    return jsonb_build_object('result', 'rejected', 'message', 'A moved deal needs the new close_date');
  end if;

  select * into v_deal from public.pipeline_entries where crm_id = v_deal_id and rep_firm_id = p_firm;
  if v_deal.id is null then return jsonb_build_object('result', 'rejected', 'message', 'Not one of your firm''s deals'); end if;
  if v_deal.status <> 'Open' then
    return jsonb_build_object('result', case when v_deal.status = v_status then 'unchanged' else 'rejected' end,
      'message', 'This deal is already ' || lower(v_deal.status) || ' at AUDAC');
  end if;
  if v_status = 'Open' and v_deal.expected_close_date = v_date then
    return jsonb_build_object('result', 'unchanged');
  end if;
  if exists (select 1 from public.deal_status_updates d
              where d.crm_id = v_deal_id and d.handled_at is null
                and d.proposed_status = v_status and d.proposed_close_date is not distinct from v_date) then
    return jsonb_build_object('result', 'unchanged', 'message', 'Already on its way');
  end if;

  if v_email is not null then
    select id into v_by from public.profiles where rep_firm_id = p_firm and lower(email) = v_email and is_active limit 1;
  end if;
  insert into public.deal_status_updates (crm_id, rep_firm_id, project_name, submitted_by, submitted_by_email, proposed_status, proposed_close_date, note, source)
  values (v_deal_id, p_firm, v_deal.project_name, v_by, coalesce(v_email, p_label), v_status, v_date, v_note, p_source)
  returning id into v_id;
  perform public.deal_update_portal_copy(v_deal_id, v_status, v_date);
  return jsonb_build_object('result', 'created', 'update_id', v_id);
end;
$$;
revoke all on function public.rep_feed_apply_deal_update(uuid, text, text, jsonb) from public, anon, authenticated;

-- ---------------------------------------------------------------- feed: projects with audac_deal_id
create or replace function public.rep_feed_apply_project(p_firm uuid, p_source text, p_item jsonb)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare
  v_id text := nullif(left(btrim(p_item->>'id'), 200), '');
  v_name text := nullif(btrim(coalesce(p_item->>'name', p_item->>'project_name', p_item->>'deal_name')), '');
  v_stage text := nullif(btrim(p_item->>'stage'), '');
  v_status text := nullif(btrim(p_item->>'status'), '');
  v_value text := regexp_replace(coalesce(p_item->>'value_usd', p_item->>'amount', ''), '[^0-9.-]', '', 'g');
  v_deal text := nullif(btrim(p_item->>'audac_deal_id'), '');
  v_existed boolean;
  v_row record;
  v_link text;
begin
  if v_id is null then return jsonb_build_object('result', 'rejected', 'message', 'Missing id'); end if;
  if lower(coalesce(p_item->>'deleted', '')) in ('true', '1', 'yes') then
    update public.rep_projects set in_last_import = false where rep_firm_id = p_firm and rep_crm_id = v_id and in_last_import;
    return jsonb_build_object('result', case when found then 'deleted' else 'skipped' end);
  end if;
  if v_name is null then return jsonb_build_object('result', 'rejected', 'message', 'Missing project name'); end if;

  v_status := case
    when coalesce(v_status, v_stage) ~* 'won' then 'Won'
    when coalesce(v_status, v_stage) ~* '(lost|dead|cancel)' then 'Lost'
    else 'Open' end;
  v_existed := exists (select 1 from public.rep_projects where rep_firm_id = p_firm and rep_crm_id = v_id);

  perform public.rep_projects_upsert(p_firm, jsonb_build_array(jsonb_build_object(
    'rep_crm_id', v_id,
    'project_name', v_name,
    'location', coalesce(p_item->>'location', p_item->>'city'),
    'dealer_name', coalesce(p_item->>'dealer', p_item->>'dealer_name', p_item->>'company'),
    'stage', v_stage,
    'status', v_status,
    'value_usd', case when v_value ~ '^-?[0-9]+(\.[0-9]+)?$' then v_value end,
    'expected_close_date', left(coalesce(p_item->>'expected_close_date', p_item->>'close_date', ''), 10),
    'sales_person', coalesce(p_item->>'sales_person', p_item->>'rep_name', p_item->>'owner'),
    'products', p_item->>'products',
    'notes', coalesce(p_item->>'notes', p_item->>'description'),
    'entered_date', left(coalesce(p_item->>'created_date', ''), 10))), null, now());

  -- Their opportunity is one of our deals: link it, so it is one record.
  if v_deal is not null then
    if not exists (select 1 from public.pipeline_entries where crm_id = v_deal and rep_firm_id = p_firm) then
      v_link := 'audac_deal_id is not one of your firm''s deals; not linked';
    elsif exists (select 1 from public.rep_projects where matched_crm_id = v_deal and not (rep_firm_id = p_firm and rep_crm_id = v_id)) then
      v_link := 'Another project is already linked to this deal; not linked';
    else
      update public.rep_projects
         set matched_crm_id = v_deal, matched_by = 'rep', suggested_crm_id = null, suggested_at = null,
             match_confirmed_at = now(), match_confirmed_by = null,
             crm_push_status = 'waiting', crm_push_attempts = 0, crm_push_error = null
       where rep_firm_id = p_firm and rep_crm_id = v_id and matched_crm_id is distinct from v_deal;
    end if;
  end if;
  perform public.match_rep_projects(p_firm);

  select id, matched_crm_id, suggested_crm_id into v_row from public.rep_projects where rep_firm_id = p_firm and rep_crm_id = v_id;
  return jsonb_build_object('result', case when v_existed then 'updated' else 'created' end,
    'portal_id', v_row.id,
    'audac_deal_id', v_row.matched_crm_id,
    'registration', case when v_row.matched_crm_id is not null then 'registered'
                         when v_row.suggested_crm_id is not null then 'possible_match' else 'not_registered' end)
    || case when v_link is not null then jsonb_build_object('message', v_link) else '{}'::jsonb end;
end;
$$;
revoke all on function public.rep_feed_apply_project(uuid, text, jsonb) from public, anon, authenticated;

-- ---------------------------------------------------------------- feed: entry point
create or replace function public.rep_feed_ingest(p_key_hash text, p_body jsonb)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare
  v_key public.rep_api_keys%rowtype;
  v_firm_name text;
  v_leads_ok boolean;
  v_deals_ok boolean;
  v_acts jsonb := '[]'; v_projs jsonb := '[]'; v_fus jsonb := '[]'; v_dus jsonb := '[]';
  v_n integer; v_recent integer; v_days integer;
  v_item jsonb; v_r jsonb; v_out jsonb;
  v_results jsonb := '[]';
  v_summary jsonb := '{}';
  v_problems jsonb := '[]';
begin
  select * into v_key from public.rep_api_keys where key_hash = p_key_hash and revoked_at is null;
  if v_key.id is null then
    return jsonb_build_object('ok', false, 'status', 401, 'error', 'Unknown or revoked API key');
  end if;
  select name into v_firm_name from public.rep_firms where id = v_key.rep_firm_id and status = 'active';
  if v_firm_name is null then
    return jsonb_build_object('ok', false, 'status', 403, 'error', 'This firm is not active in the AUDAC Rep Portal');
  end if;
  v_leads_ok := 'leads' = any (v_key.scopes);
  v_deals_ok := 'deals' = any (v_key.scopes);

  if p_body->>'type' = 'ping' then
    update public.rep_api_keys set last_used_at = now() where id = v_key.id;
    return jsonb_build_object('ok', true, 'status', 200, 'firm', v_firm_name, 'scopes', to_jsonb(v_key.scopes),
      'message', 'Key works. Nothing was written.');
  end if;

  if p_body->>'type' = 'get_leads' then
    if not v_leads_ok then
      return jsonb_build_object('ok', false, 'status', 403, 'error', 'This key can''t read leads. Ask AUDAC to turn on leads for it.');
    end if;
    select count(*) into v_recent from public.rep_feed_calls
     where key_id = v_key.id and received_at > now() - interval '1 hour' and summary ? 'leads_read';
    if v_recent >= 60 then
      return jsonb_build_object('ok', false, 'status', 429, 'error', 'At most 60 lead reads per hour');
    end if;
    v_days := case when (p_body->>'days') ~ '^[0-9]{1,3}$' then least(greatest((p_body->>'days')::int, 1), 365) else 30 end;
    v_out := public.rep_feed_leads(v_key.rep_firm_id, v_days);
    update public.rep_api_keys set last_used_at = now() where id = v_key.id;
    insert into public.rep_feed_calls (key_id, rep_firm_id, items, summary)
    values (v_key.id, v_key.rep_firm_id, 0, jsonb_build_object('leads_read', jsonb_array_length(v_out), 'days', v_days));
    return jsonb_build_object('ok', true, 'status', 200, 'firm', v_firm_name, 'days', v_days, 'leads', v_out);
  end if;

  if p_body->>'type' = 'get_deals' then
    if not v_deals_ok then
      return jsonb_build_object('ok', false, 'status', 403, 'error', 'This key can''t read deals. Ask AUDAC to turn on deals for it.');
    end if;
    select count(*) into v_recent from public.rep_feed_calls
     where key_id = v_key.id and received_at > now() - interval '1 hour' and summary ? 'deals_read';
    if v_recent >= 60 then
      return jsonb_build_object('ok', false, 'status', 429, 'error', 'At most 60 deal reads per hour');
    end if;
    v_days := case when (p_body->>'days') ~ '^[0-9]{1,3}$' then least(greatest((p_body->>'days')::int, 1), 730) else 90 end;
    v_out := public.rep_feed_deals(v_key.rep_firm_id, v_days);
    update public.rep_api_keys set last_used_at = now() where id = v_key.id;
    insert into public.rep_feed_calls (key_id, rep_firm_id, items, summary)
    values (v_key.id, v_key.rep_firm_id, 0, jsonb_build_object('deals_read', jsonb_array_length(v_out), 'days', v_days));
    return jsonb_build_object('ok', true, 'status', 200, 'firm', v_firm_name, 'days', v_days, 'deals', v_out);
  end if;

  if jsonb_typeof(p_body->'activities') = 'array' then v_acts := p_body->'activities'; end if;
  if jsonb_typeof(p_body->'projects') = 'array' then v_projs := p_body->'projects'; end if;
  if jsonb_typeof(p_body->'lead_followups') = 'array' then v_fus := p_body->'lead_followups'; end if;
  if jsonb_typeof(p_body->'deal_updates') = 'array' then v_dus := p_body->'deal_updates'; end if;
  if p_body->>'type' = 'activity' then v_acts := v_acts || jsonb_build_array(p_body - 'type');
  elsif p_body->>'type' = 'project' then v_projs := v_projs || jsonb_build_array(p_body - 'type');
  elsif p_body->>'type' = 'lead_followup' then v_fus := v_fus || jsonb_build_array(p_body - 'type');
  elsif p_body->>'type' = 'deal_update' then v_dus := v_dus || jsonb_build_array(p_body - 'type');
  end if;
  v_n := jsonb_array_length(v_acts) + jsonb_array_length(v_projs) + jsonb_array_length(v_fus) + jsonb_array_length(v_dus);
  if v_n = 0 then
    return jsonb_build_object('ok', false, 'status', 400, 'error', 'Nothing to process: send "activities", "projects", "lead_followups" and/or "deal_updates", or one record with "type"');
  end if;
  if v_n > 200 then
    return jsonb_build_object('ok', false, 'status', 413, 'error', 'At most 200 records per call');
  end if;
  select coalesce(sum(items), 0) into v_recent from public.rep_feed_calls
   where key_id = v_key.id and received_at > now() - interval '1 hour';
  if v_recent + v_n > 2000 then
    return jsonb_build_object('ok', false, 'status', 429, 'error', 'More than 2,000 records in the last hour; try again later');
  end if;

  for v_item in select value from jsonb_array_elements(v_acts) loop
    if jsonb_typeof(v_item) <> 'object' then
      v_r := jsonb_build_object('result', 'rejected', 'message', 'Each record must be an object');
    elsif nullif(btrim(v_item->>'brand'), '') is not null and v_item->>'brand' !~* 'audac' then
      v_r := jsonb_build_object('result', 'skipped', 'message', 'Not an AUDAC record');
    else
      begin
        v_r := public.rep_feed_apply_activity(v_key.rep_firm_id, v_key.source, v_item);
      exception when others then
        v_r := jsonb_build_object('result', 'rejected', 'message', sqlerrm);
      end;
    end if;
    v_results := v_results || jsonb_build_array(jsonb_build_object('type', 'activity', 'id', v_item->>'id') || v_r);
  end loop;

  for v_item in select value from jsonb_array_elements(v_projs) loop
    if jsonb_typeof(v_item) <> 'object' then
      v_r := jsonb_build_object('result', 'rejected', 'message', 'Each record must be an object');
    elsif nullif(btrim(v_item->>'brand'), '') is not null and v_item->>'brand' !~* 'audac' then
      v_r := jsonb_build_object('result', 'skipped', 'message', 'Not an AUDAC record');
    else
      begin
        v_r := public.rep_feed_apply_project(v_key.rep_firm_id, v_key.source, v_item);
      exception when others then
        v_r := jsonb_build_object('result', 'rejected', 'message', sqlerrm);
      end;
    end if;
    v_results := v_results || jsonb_build_array(jsonb_build_object('type', 'project', 'id', v_item->>'id') || v_r);
  end loop;

  for v_item in select value from jsonb_array_elements(v_fus) loop
    if jsonb_typeof(v_item) <> 'object' then
      v_r := jsonb_build_object('result', 'rejected', 'message', 'Each record must be an object');
    elsif not v_leads_ok then
      v_r := jsonb_build_object('result', 'rejected', 'message', 'This key can''t report on leads. Ask AUDAC to turn on leads for it.');
    else
      begin
        v_r := public.rep_feed_apply_lead_followup(v_key.rep_firm_id, v_key.source, v_key.label, v_item);
      exception when others then
        v_r := jsonb_build_object('result', 'rejected', 'message', sqlerrm);
      end;
    end if;
    v_results := v_results || jsonb_build_array(jsonb_build_object('type', 'lead_followup', 'id', coalesce(v_item->>'lead_id', v_item->>'id')) || v_r);
  end loop;

  for v_item in select value from jsonb_array_elements(v_dus) loop
    if jsonb_typeof(v_item) <> 'object' then
      v_r := jsonb_build_object('result', 'rejected', 'message', 'Each record must be an object');
    elsif not v_deals_ok then
      v_r := jsonb_build_object('result', 'rejected', 'message', 'This key can''t update deals. Ask AUDAC to turn on deals for it.');
    else
      begin
        v_r := public.rep_feed_apply_deal_update(v_key.rep_firm_id, v_key.source, v_key.label, v_item);
      exception when others then
        v_r := jsonb_build_object('result', 'rejected', 'message', sqlerrm);
      end;
    end if;
    v_results := v_results || jsonb_build_array(jsonb_build_object('type', 'deal_update', 'id', coalesce(v_item->>'deal_id', v_item->>'id')) || v_r);
  end loop;

  select coalesce(jsonb_object_agg(result, n), '{}') into v_summary
    from (select r->>'result' as result, count(*) as n from jsonb_array_elements(v_results) r group by 1) s;
  select coalesce(jsonb_agg(r), '[]') into v_problems
    from (select r from jsonb_array_elements(v_results) r where r->>'result' = 'rejected' limit 20) s;

  update public.rep_api_keys set last_used_at = now() where id = v_key.id;
  insert into public.rep_feed_calls (key_id, rep_firm_id, items, summary, problems)
  values (v_key.id, v_key.rep_firm_id, v_n, v_summary, case when jsonb_array_length(v_problems) > 0 then v_problems end);

  return jsonb_build_object('ok', true, 'status', 200, 'firm', v_firm_name, 'summary', v_summary, 'results', v_results);
end;
$$;
revoke all on function public.rep_feed_ingest(text, jsonb) from public, anon, authenticated;

-- ---------------------------------------------------------------- scheduler
-- project-writeback also runs when a deal update waits.
select cron.alter_job(j.jobid, command := replace(replace(j.command,
         'and exists (select 1 from public.rep_projects',
         'and (exists (select 1 from public.rep_projects'),
         'suggested_crm_id is null);',
         'suggested_crm_id is null)
         or exists (select 1 from public.deal_status_updates where handled_at is null and apply_status in (''waiting'', ''failed'') and apply_attempts < 5));'))
  from cron.job j
 where j.jobname = 'project-writeback' and j.command not like '%deal_status_updates%';
