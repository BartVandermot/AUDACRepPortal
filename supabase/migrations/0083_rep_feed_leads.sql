-- 0083: lead return path for the rep CRM feed (Bart, 2026-12-04: "ja").
--
-- AUDAC owns leads; the rep firm's CRM owns what they did with them.
--   - get_leads: their CRM fetches the leads AUDAC forwarded to their firm (the
--     same list their reps see on Home, get_my_leads), so the lead lands in
--     Zoho without retyping. We can't log in to their CRM, so they pull.
--   - lead_followup: their CRM reports the outcome back. It becomes a normal
--     lead_followups row (stops the reminders, shows on the dashboard).
-- Both need the 'leads' scope on the key: lead data is personal data, so a
-- manager turns it on per key. Every read is logged in rep_feed_calls.

alter table public.rep_api_keys add column if not exists scopes text[] not null default '{write}';

alter table public.lead_followups alter column submitted_by drop not null;   -- feed reports from reps without a portal login
alter table public.lead_followups add column if not exists source text;     -- null = the portal, else the CRM ('zoho')

-- ---------------------------------------------------------------- helpers
create or replace function public.rep_feed_lead_outcome(p text)
returns text language sql immutable set search_path = public as $$
  select case
    when nullif(btrim(p), '') is null then null
    when lower(btrim(p)) in ('contacted', 'meeting', 'project', 'not_relevant') then lower(btrim(p))
    when p ~* '(not|un|no)[ _-]?(contacted|attempted|touched)' then null      -- "Not Contacted": nothing to report yet
    when p ~* '(junk|not[ _-]?(relevant|qualified|interested)|disqualif|lost|dead|no[ _-]?interest|duplicate|spam)' then 'not_relevant'
    when p ~* '(convert|opportunit|project|deal|quote|won)' then 'project'
    when p ~* '(meeting|demo|visit|appointment)' then 'meeting'
    when p ~* '(contact|attempt|call|follow|progress|working|email|qualified)' then 'contacted'
  end;
$$;

-- The leads a firm's reps see on Home (same rules as get_my_leads).
create or replace function public.rep_feed_leads(p_firm uuid, p_days integer)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', l.external_id, 'created_on', l.created_on,
           'full_name', l.full_name, 'company', l.company, 'email', l.email, 'phone', l.phone,
           'city', l.city, 'state', coalesce(l.state_code, l.state_raw), 'zip', l.zip, 'country', l.country_code,
           'subject', l.subject, 'description', l.description, 'source', coalesce(l.web_source, l.source),
           'follow_up', public.crm_lead_route(l) in ('rep', 'trade_show'),
           'outcome', f.outcome, 'outcome_note', f.note, 'outcome_at', f.created_at)
         order by l.created_on desc), '[]')
    from public.crm_leads l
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

create or replace function public.rep_feed_apply_lead_followup(p_firm uuid, p_source text, p_label text, p_item jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_lead text := nullif(btrim(coalesce(p_item->>'lead_id', p_item->>'id')), '');
  v_outcome text := public.rep_feed_lead_outcome(coalesce(p_item->>'outcome', p_item->>'status'));
  v_note text := nullif(left(btrim(p_item->>'note'), 2000), '');
  v_rep_email text := lower(nullif(btrim(p_item->>'rep_email'), ''));
  v_rep uuid; v_rep_name text; v_route text;
  v_last record; v_id uuid;
begin
  if v_lead is null then return jsonb_build_object('result', 'rejected', 'message', 'Missing lead_id (the AUDAC lead id from get_leads)'); end if;
  select public.crm_lead_route(l) into v_route from public.crm_leads l where l.external_id = v_lead and l.rep_firm_id = p_firm;
  if v_route is null then return jsonb_build_object('result', 'rejected', 'message', 'This lead was not forwarded to your firm'); end if;
  if v_route not in ('rep', 'trade_show') then return jsonb_build_object('result', 'skipped', 'message', 'Information-only lead: no follow-up needed'); end if;
  if v_outcome is null then
    return jsonb_build_object('result', 'skipped', 'message', 'No outcome to report (use contacted, meeting, project or not_relevant)');
  end if;

  select outcome, note into v_last from public.lead_followups where lead_external_id = v_lead order by created_at desc limit 1;
  if v_last.outcome = v_outcome and (v_note is null or v_note is not distinct from v_last.note) then
    return jsonb_build_object('result', 'unchanged', 'outcome', v_outcome);
  end if;

  if v_rep_email is not null then
    select id, coalesce(full_name, email) into v_rep, v_rep_name from public.profiles
     where lower(email) = v_rep_email and rep_firm_id = p_firm and approved_at is not null and is_active limit 1;
  end if;
  v_rep_name := coalesce(v_rep_name, nullif(left(btrim(p_item->>'rep_name'), 120), ''), v_rep_email, p_label);

  insert into public.lead_followups (lead_external_id, rep_firm_id, submitted_by, submitted_by_name, outcome, note, source)
  values (v_lead, p_firm, v_rep, v_rep_name, v_outcome, v_note, p_source)
  returning id into v_id;
  return jsonb_build_object('result', 'created', 'outcome', v_outcome, 'portal_id', v_id, 'rep_linked', v_rep is not null);
end;
$$;

-- ---------------------------------------------------------------- entry point
create or replace function public.rep_feed_ingest(p_key_hash text, p_body jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_key public.rep_api_keys%rowtype;
  v_firm_name text;
  v_leads_ok boolean;
  v_acts jsonb := '[]'; v_projs jsonb := '[]'; v_fus jsonb := '[]';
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

  if p_body->>'type' = 'ping' then
    update public.rep_api_keys set last_used_at = now() where id = v_key.id;
    return jsonb_build_object('ok', true, 'status', 200, 'firm', v_firm_name, 'scopes', to_jsonb(v_key.scopes),
      'message', 'Key works. Nothing was written.');
  end if;

  -- Read: the leads AUDAC forwarded to this firm.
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

  -- Write: { activities, projects, lead_followups } or one record with "type".
  if jsonb_typeof(p_body->'activities') = 'array' then v_acts := p_body->'activities'; end if;
  if jsonb_typeof(p_body->'projects') = 'array' then v_projs := p_body->'projects'; end if;
  if jsonb_typeof(p_body->'lead_followups') = 'array' then v_fus := p_body->'lead_followups'; end if;
  if p_body->>'type' = 'activity' then v_acts := v_acts || jsonb_build_array(p_body - 'type');
  elsif p_body->>'type' = 'project' then v_projs := v_projs || jsonb_build_array(p_body - 'type');
  elsif p_body->>'type' = 'lead_followup' then v_fus := v_fus || jsonb_build_array(p_body - 'type');
  end if;
  v_n := jsonb_array_length(v_acts) + jsonb_array_length(v_projs) + jsonb_array_length(v_fus);
  if v_n = 0 then
    return jsonb_build_object('ok', false, 'status', 400, 'error', 'Nothing to process: send "activities", "projects" and/or "lead_followups", or one record with "type"');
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

-- ---------------------------------------------------------------- manager RPCs
alter function public.create_rep_api_key(uuid, text, text) rename to create_rep_api_key_superseded_0083;
revoke execute on function public.create_rep_api_key_superseded_0083(uuid, text, text) from public, anon, authenticated;

create or replace function public.create_rep_api_key(p_firm_id uuid, p_label text, p_source text default 'zoho', p_leads boolean default false)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_key text; v_id uuid;
begin
  if coalesce(public.current_role_name(), '') <> 'manager' then raise exception 'Managers only'; end if;
  if not exists (select 1 from public.rep_firms where id = p_firm_id and status = 'active') then raise exception 'Pick an active rep firm'; end if;
  if nullif(btrim(p_label), '') is null then raise exception 'Give the key a name, e.g. "Zoho CRM"'; end if;
  v_key := 'audac_' || encode(extensions.gen_random_bytes(24), 'hex');
  insert into public.rep_api_keys (rep_firm_id, label, source, key_prefix, key_hash, created_by, scopes)
  values (p_firm_id, left(btrim(p_label), 80), lower(coalesce(nullif(btrim(p_source), ''), 'zoho')),
          left(v_key, 12), encode(extensions.digest(v_key, 'sha256'), 'hex'), auth.uid(),
          case when p_leads then '{write,leads}'::text[] else '{write}'::text[] end)
  returning id into v_id;
  return jsonb_build_object('id', v_id, 'key', v_key);
end;
$$;

create or replace function public.set_rep_api_key_leads(p_id uuid, p_on boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if coalesce(public.current_role_name(), '') <> 'manager' then raise exception 'Managers only'; end if;
  update public.rep_api_keys
     set scopes = case when p_on then array(select distinct unnest(scopes || '{leads}'::text[]) order by 1)
                       else array_remove(scopes, 'leads') end
   where id = p_id and revoked_at is null;
  if not found then raise exception 'Key not found or revoked'; end if;
end;
$$;

create or replace function public.get_rep_feed_overview()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if coalesce(public.current_role_name(), '') <> 'manager' then raise exception 'Managers only'; end if;
  return jsonb_build_object(
    'keys', (select coalesce(jsonb_agg(jsonb_build_object(
                'id', k.id, 'firm_id', k.rep_firm_id, 'firm', f.name, 'label', k.label, 'source', k.source,
                'key_prefix', k.key_prefix, 'created_at', k.created_at, 'last_used_at', k.last_used_at,
                'revoked_at', k.revoked_at, 'scopes', to_jsonb(k.scopes)) order by k.revoked_at nulls first, f.name, k.created_at), '[]')
               from public.rep_api_keys k join public.rep_firms f on f.id = k.rep_firm_id),
    'items', (select coalesce(jsonb_agg(jsonb_build_object(
                'id', i.id, 'firm_id', i.rep_firm_id, 'firm', f.name, 'source', i.source, 'kind', i.kind,
                'source_id', i.source_id, 'payload', i.payload, 'reason', i.reason, 'detail', i.detail,
                'status', i.status, 'received_at', i.received_at,
                'related', case when e.id is not null then jsonb_build_object(
                    'id', e.id, 'entry_date', e.entry_date, 'account_name', e.account_name, 'activity_type', e.activity_type,
                    'created_by_email', e.created_by_email, 'topic', e.topic_opportunity, 'source', e.source) end)
                order by i.status, i.received_at desc), '[]')
               from public.rep_feed_items i
               join public.rep_firms f on f.id = i.rep_firm_id
               left join public.activity_entries e on e.id = i.related_activity_id
              where i.status in ('open', 'waiting')),
    'calls', (select coalesce(jsonb_agg(jsonb_build_object(
                'received_at', c.received_at, 'firm', f.name, 'key', k.label, 'items', c.items,
                'summary', c.summary, 'problems', c.problems) order by c.received_at desc), '[]')
               from (select * from public.rep_feed_calls order by received_at desc limit 50) c
               join public.rep_api_keys k on k.id = c.key_id
               join public.rep_firms f on f.id = c.rep_firm_id));
end;
$$;

-- ---------------------------------------------------------------- grants
revoke execute on function public.rep_feed_lead_outcome(text) from public, anon, authenticated;
revoke execute on function public.rep_feed_leads(uuid, integer) from public, anon, authenticated;
revoke execute on function public.rep_feed_apply_lead_followup(uuid, text, text, jsonb) from public, anon, authenticated;
revoke execute on function public.rep_feed_ingest(text, jsonb) from public, anon, authenticated;
grant execute on function public.rep_feed_ingest(text, jsonb) to service_role;
revoke execute on function public.create_rep_api_key(uuid, text, text, boolean) from public, anon;
revoke execute on function public.set_rep_api_key_leads(uuid, boolean) from public, anon;
grant execute on function public.create_rep_api_key(uuid, text, text, boolean) to authenticated;
grant execute on function public.set_rep_api_key_leads(uuid, boolean) to authenticated;
