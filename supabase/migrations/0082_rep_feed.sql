-- 0082: rep CRM feed (Bart, 2026-12-04). Zoho first, works for any CRM that can
-- send a webhook or run a script.
--
-- A rep firm's CRM pushes its AUDAC activities and projects to the edge function
-- rep-feed with a firm API key. We never hold the firm's CRM credentials.
--
--   - rep_api_keys: one or more keys per firm, made and revoked by a manager.
--     Only the SHA-256 of the key is stored; the key is shown once. A key can
--     only write, and only for its own firm.
--   - The CRM record id is the key for everything: activity_entries.source +
--     source_id (unique per firm), rep_projects.rep_crm_id. A re-send updates,
--     a delete removes the activity / marks the project "no longer listed".
--   - Doubtful cases are not written but go to rep_feed_items for a manager:
--     unknown company, a visit that may already be in the portal (form/import),
--     a finalized month. Visits dated in the future wait there and are added on
--     their day.
--   - Projects go through the same upsert as /import-projects (rep_projects_upsert),
--     so they reach Dynamics through project-writeback like an upload does.

-- ---------------------------------------------------------------- columns
alter table public.activity_entries
  add column if not exists source text,
  add column if not exists source_id text;
create unique index if not exists activity_entries_source_uidx
  on public.activity_entries (rep_firm_id, source, source_id) where source_id is not null;

-- ---------------------------------------------------------------- tables
create table if not exists public.rep_api_keys (
  id uuid primary key default gen_random_uuid(),
  rep_firm_id uuid not null references public.rep_firms(id),
  label text not null,
  source text not null default 'zoho' check (source ~ '^[a-z0-9_-]{2,30}$'),
  key_prefix text not null,
  key_hash text not null unique,
  created_by uuid references auth.users(id),
  created_at timestamptz not null default now(),
  last_used_at timestamptz,
  revoked_at timestamptz,
  revoked_by uuid references auth.users(id)
);
alter table public.rep_api_keys enable row level security;
revoke all on public.rep_api_keys from anon, authenticated;

create table if not exists public.rep_feed_items (
  id uuid primary key default gen_random_uuid(),
  rep_firm_id uuid not null references public.rep_firms(id),
  source text not null,
  kind text not null check (kind in ('activity', 'project')),
  source_id text not null,
  payload jsonb not null,
  reason text not null,          -- unknown_company | possible_duplicate | future_date | month_closed
  detail text,
  related_activity_id uuid,
  status text not null default 'open' check (status in ('open', 'waiting', 'done', 'ignored')),
  received_at timestamptz not null default now(),
  resolved_at timestamptz,
  resolved_by uuid references auth.users(id),
  resolution text
);
create unique index if not exists rep_feed_items_source_uidx
  on public.rep_feed_items (rep_firm_id, source, kind, source_id);
create index if not exists rep_feed_items_status_idx on public.rep_feed_items (status) where status in ('open', 'waiting');
alter table public.rep_feed_items enable row level security;
revoke all on public.rep_feed_items from anon, authenticated;

create table if not exists public.rep_feed_calls (
  id bigint generated always as identity primary key,
  key_id uuid not null references public.rep_api_keys(id),
  rep_firm_id uuid not null references public.rep_firms(id),
  received_at timestamptz not null default now(),
  items integer not null default 0,
  summary jsonb,
  problems jsonb
);
create index if not exists rep_feed_calls_key_idx on public.rep_feed_calls (key_id, received_at desc);
alter table public.rep_feed_calls enable row level security;
revoke all on public.rep_feed_calls from anon, authenticated;

-- ---------------------------------------------------------------- helpers
create or replace function public.rep_feed_norm_name(p text)
returns text language sql immutable set search_path = public as $$
  select nullif(btrim(regexp_replace(
           btrim(regexp_replace(regexp_replace(lower(coalesce(p, '')), '[^a-z0-9&]+', ' ', 'g'), '\s+', ' ', 'g')),
           '\s(inc|llc|ltd|limited|corp|corporation|co|company|plc|lp|llp|pllc|gmbh|bv|nv)$', '')), '');
$$;

create or replace function public.rep_feed_activity_type(p text)
returns text language sql immutable set search_path = public as $$
  select case
    when nullif(btrim(p), '') is null then 'Other'
    when lower(btrim(p)) = 'brand introduction' then 'Brand Introduction'
    when lower(btrim(p)) = 'demo' then 'Demo'
    when lower(btrim(p)) = 'follow up' then 'Follow Up'
    when lower(btrim(p)) = 'lunch & learn' then 'Lunch & Learn'
    when lower(btrim(p)) = 'online demo' then 'Online Demo'
    when lower(btrim(p)) = 'dealer training' then 'Dealer Training'
    when lower(btrim(p)) = 'other' then 'Other'
    when p ~* 'webinar' or (p ~* 'demo' and p ~* '(online|virtual|remote|teams|zoom)') then 'Online Demo'
    when p ~* 'demo' then 'Demo'
    when p ~* '(lunch|l ?& ?l\M)' then 'Lunch & Learn'
    when p ~* 'train' then 'Dealer Training'
    when p ~* '(follow|call ?back)' then 'Follow Up'
    when p ~* '(intro|line ?card|brand)' then 'Brand Introduction'
    else 'Other' end;
$$;

create or replace function public.rep_feed_contact_type(p text, p_business_type text, p_relationship_type text)
returns text language sql immutable set search_path = public as $$
  select coalesce(
    case
      when lower(btrim(p)) = 'dealer' then 'Dealer'
      when lower(btrim(p)) = 'consultant' then 'Consultant'
      when lower(btrim(p)) = 'end user' then 'End User'
      when p ~* '(dealer|integrator|reseller|installer|contractor|distributor)' then 'Dealer'
      when p ~* '(consult|architect|engineer|designer|specifier)' then 'Consultant'
      when p ~* '(end ?user|customer|owner|venue)' then 'End User'
    end,
    -- same rules as suggest_contact_type
    case
      when p_business_type ilike 'end user%' or p_relationship_type = 'End User' then 'End User'
      when p_business_type in ('Study/Consultancy Office', 'Architect / Interior Designer')
        or p_relationship_type = 'Influencer' then 'Consultant'
      when p_business_type in ('A/V Integrator', 'Rental company', 'Distributor', 'Pro Audio Shop',
                               'Electrical Installer', 'IT Company', 'Home Automation Installer', 'Wholesaler')
        or p_relationship_type = 'Reseller' then 'Dealer'
    end,
    'Dealer');
$$;

create or replace function public.rep_feed_queue(p_firm uuid, p_source text, p_kind text, p_source_id text,
  p_payload jsonb, p_reason text, p_detail text, p_related uuid, p_status text)
returns void language sql security definer set search_path = public as $$
  insert into public.rep_feed_items (rep_firm_id, source, kind, source_id, payload, reason, detail, related_activity_id, status)
  values (p_firm, p_source, p_kind, p_source_id, p_payload, p_reason, p_detail, p_related, p_status)
  on conflict (rep_firm_id, source, kind, source_id) do update set
    payload = excluded.payload, reason = excluded.reason, detail = excluded.detail,
    related_activity_id = excluded.related_activity_id, status = excluded.status,
    received_at = now(), resolved_at = null, resolved_by = null, resolution = null;
$$;

-- ---------------------------------------------------------------- projects
-- The upsert of /import-projects, shared with the feed. Same rules: an app edit
-- stays unless the CRM value changed since the last import; a change sets
-- crm_push_status 'waiting' so project-writeback picks it up.
create or replace function public.rep_projects_upsert(p_firm_id uuid, p_rows jsonb, p_by uuid, p_now timestamptz)
returns void language sql security definer set search_path = public as $$
  insert into public.rep_projects as rp (rep_firm_id, rep_crm_id, project_name, location, dealer_name, stage, status, value_usd,
                                   expected_close_date, sales_person, products, notes, entered_date, crm_snapshot,
                                   in_last_import, first_imported_at, last_imported_at, imported_by)
  select p_firm_id, x.rep_crm_id, x.project_name, x.location, x.dealer_name, x.stage, x.status, x.value_usd,
         x.expected_close_date, x.sales_person, x.products, x.notes, x.entered_date,
         jsonb_build_object('value_usd', x.value_usd, 'expected_close_date', x.expected_close_date, 'stage', x.stage, 'status', x.status, 'notes', x.notes),
         true, p_now, p_now, p_by
    from public.rep_projects_parse2(p_rows) x
  on conflict (rep_firm_id, rep_crm_id) do update set
    crm_push_status = case when (excluded.project_name, excluded.location, excluded.dealer_name, excluded.sales_person, excluded.products, excluded.entered_date)
                                  is distinct from (rp.project_name, rp.location, rp.dealer_name, rp.sales_person, rp.products, rp.entered_date)
                             or (excluded.value_usd, excluded.expected_close_date, excluded.stage, excluded.status, excluded.notes) is distinct from
                                ((rp.crm_snapshot->>'value_usd')::numeric, (rp.crm_snapshot->>'expected_close_date')::date,
                                 rp.crm_snapshot->>'stage', rp.crm_snapshot->>'status', rp.crm_snapshot->>'notes')
                           then 'waiting' else rp.crm_push_status end,
    crm_push_attempts = case when (excluded.project_name, excluded.location, excluded.dealer_name, excluded.sales_person, excluded.products, excluded.entered_date)
                                  is distinct from (rp.project_name, rp.location, rp.dealer_name, rp.sales_person, rp.products, rp.entered_date)
                             or (excluded.value_usd, excluded.expected_close_date, excluded.stage, excluded.status, excluded.notes) is distinct from
                                ((rp.crm_snapshot->>'value_usd')::numeric, (rp.crm_snapshot->>'expected_close_date')::date,
                                 rp.crm_snapshot->>'stage', rp.crm_snapshot->>'status', rp.crm_snapshot->>'notes')
                           then 0 else rp.crm_push_attempts end,
    value_usd = case when rp.edited_at is not null and excluded.value_usd is not distinct from (rp.crm_snapshot->>'value_usd')::numeric
                     then rp.value_usd else excluded.value_usd end,
    expected_close_date = case when rp.edited_at is not null and excluded.expected_close_date is not distinct from (rp.crm_snapshot->>'expected_close_date')::date
                               then rp.expected_close_date else excluded.expected_close_date end,
    stage = case when rp.edited_at is not null and excluded.stage is not distinct from rp.crm_snapshot->>'stage' then rp.stage else excluded.stage end,
    status = case when rp.edited_at is not null and excluded.status is not distinct from rp.crm_snapshot->>'status' then rp.status else excluded.status end,
    notes = case when rp.edited_at is not null and excluded.notes is not distinct from rp.crm_snapshot->>'notes' then rp.notes else excluded.notes end,
    crm_snapshot = excluded.crm_snapshot,
    project_name = excluded.project_name, location = excluded.location,
    dealer_name = excluded.dealer_name,
    dealer_account_external_id = case when excluded.dealer_name is distinct from rp.dealer_name then null else rp.dealer_account_external_id end,
    sales_person = excluded.sales_person, products = excluded.products,
    entered_date = coalesce(excluded.entered_date, rp.entered_date),
    in_last_import = true, last_imported_at = p_now, imported_by = p_by;
$$;
revoke execute on function public.rep_projects_upsert(uuid, jsonb, uuid, timestamptz) from public, anon, authenticated;

create or replace function public.import_rep_projects(p_firm_id uuid, p_rows jsonb, p_mapping jsonb)
returns jsonb language plpgsql security definer set search_path = public as $function$
declare
  v_in integer; v_new integer; v_upd integer; v_gone integer; v_matched integer; v_kept integer; v_now timestamptz := now();
begin
  if not public.can_import_projects_for_firm(p_firm_id) then raise exception 'Not allowed for this firm'; end if;
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) = 0 then raise exception 'No projects in the file'; end if;
  if jsonb_array_length(p_rows) > 2000 then raise exception 'At most 2,000 projects per import'; end if;

  select count(*) into v_in from public.rep_projects_parse2(p_rows);
  if v_in = 0 then raise exception 'No row has both a project name and a CRM id'; end if;
  select count(*) into v_new from public.rep_projects_parse2(p_rows) i
   where not exists (select 1 from public.rep_projects p where p.rep_firm_id = p_firm_id and p.rep_crm_id = i.rep_crm_id);
  -- Projects edited in the app whose CRM values did not change since the last import: the app edit stays.
  select count(*) into v_kept from public.rep_projects_parse2(p_rows) x
    join public.rep_projects rp on rp.rep_firm_id = p_firm_id and rp.rep_crm_id = x.rep_crm_id
   where rp.edited_at is not null
     and (x.value_usd, x.expected_close_date, x.stage, x.status, x.notes) is not distinct from
         ((rp.crm_snapshot->>'value_usd')::numeric, (rp.crm_snapshot->>'expected_close_date')::date,
          rp.crm_snapshot->>'stage', rp.crm_snapshot->>'status', rp.crm_snapshot->>'notes')
     and (rp.value_usd, rp.expected_close_date, rp.stage, rp.status, rp.notes) is distinct from
         (x.value_usd, x.expected_close_date, x.stage, x.status, x.notes);

  perform public.rep_projects_upsert(p_firm_id, p_rows, auth.uid(), v_now);
  v_upd := v_in - v_new;

  update public.rep_projects p set in_last_import = false
   where p.rep_firm_id = p_firm_id and p.in_last_import
     and not exists (select 1 from public.rep_projects_parse2(p_rows) i where i.rep_crm_id = p.rep_crm_id);
  get diagnostics v_gone = row_count;

  v_matched := public.match_rep_projects(p_firm_id);

  if p_mapping is not null and jsonb_typeof(p_mapping) = 'object' then
    insert into public.rep_project_import_mappings (rep_firm_id, mapping, updated_at, updated_by)
    values (p_firm_id, p_mapping, v_now, auth.uid())
    on conflict (rep_firm_id) do update set mapping = excluded.mapping, updated_at = v_now, updated_by = auth.uid();
  end if;

  return jsonb_build_object('new', v_new, 'updated', v_upd, 'no_longer_listed', v_gone, 'newly_linked', v_matched,
    'kept_app_edits', v_kept,
    'to_confirm', (select count(*) from public.rep_projects p where p.rep_firm_id = p_firm_id and p.in_last_import and p.suggested_crm_id is not null),
    'registered', (select count(*) from public.rep_projects p where p.rep_firm_id = p_firm_id and p.in_last_import and p.matched_crm_id is not null),
    'total', (select count(*) from public.rep_projects p where p.rep_firm_id = p_firm_id and p.in_last_import));
end;
$function$;

create or replace function public.rep_feed_apply_project(p_firm uuid, p_source text, p_item jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_id text := nullif(left(btrim(p_item->>'id'), 200), '');
  v_name text := nullif(btrim(coalesce(p_item->>'name', p_item->>'project_name', p_item->>'deal_name')), '');
  v_stage text := nullif(btrim(p_item->>'stage'), '');
  v_status text := nullif(btrim(p_item->>'status'), '');
  v_value text := regexp_replace(coalesce(p_item->>'value_usd', p_item->>'amount', ''), '[^0-9.-]', '', 'g');
  v_existed boolean;
  v_row record;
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
  perform public.match_rep_projects(p_firm);

  select id, matched_crm_id, suggested_crm_id into v_row from public.rep_projects where rep_firm_id = p_firm and rep_crm_id = v_id;
  return jsonb_build_object('result', case when v_existed then 'updated' else 'created' end,
    'portal_id', v_row.id,
    'registration', case when v_row.matched_crm_id is not null then 'registered'
                         when v_row.suggested_crm_id is not null then 'possible_match' else 'not_registered' end);
end;
$$;

-- ---------------------------------------------------------------- activities
-- p_force 'add': a manager accepted the item (skip the company and duplicate
-- checks); p_account: the company the manager picked.
create or replace function public.rep_feed_apply_activity(p_firm uuid, p_source text, p_item jsonb,
  p_force text default null, p_account text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_id text := nullif(left(btrim(p_item->>'id'), 200), '');
  v_company text := nullif(left(btrim(coalesce(p_item->>'company', p_item->>'account_name', p_item->>'account')), 500), '');
  v_con_name text := nullif(left(btrim(p_item->>'contact_name'), 300), '');
  v_con_email text := lower(nullif(btrim(p_item->>'contact_email'), ''));
  v_rep_email text := lower(nullif(btrim(coalesce(p_item->>'rep_email', p_item->>'owner_email')), ''));
  v_rep_name text := nullif(left(btrim(coalesce(p_item->>'rep_name', p_item->>'owner')), 120), '');
  v_notes text := nullif(btrim(coalesce(p_item->>'notes', p_item->>'description')), '');
  v_date date;
  v_ex_id uuid; v_ex_name text; v_ex_acc text;
  v_acc_id text; v_acc_name text; v_btype text; v_rtype text;
  v_con_id text; v_con_full text;
  v_rep uuid; v_rep_mail text;
  v_type text; v_ctype text; v_dup uuid; v_new uuid; v_changed boolean;
begin
  if v_id is null then return jsonb_build_object('result', 'rejected', 'message', 'Missing id'); end if;
  select id, account_name, account_external_id into v_ex_id, v_ex_name, v_ex_acc
    from public.activity_entries where rep_firm_id = p_firm and source = p_source and source_id = v_id;

  -- Deleted in the CRM
  if lower(coalesce(p_item->>'deleted', '')) in ('true', '1', 'yes') then
    if v_ex_id is not null then
      begin
        delete from public.activity_entries where id = v_ex_id;
      exception when others then
        perform public.rep_feed_queue(p_firm, p_source, 'activity', v_id, p_item, 'month_closed', sqlerrm, v_ex_id, 'open');
        return jsonb_build_object('result', 'review', 'reason', 'month_closed', 'message', sqlerrm);
      end;
    end if;
    update public.rep_feed_items set status = 'done', resolution = 'deleted_in_source', resolved_at = now()
     where rep_firm_id = p_firm and source = p_source and kind = 'activity' and source_id = v_id and status in ('open', 'waiting');
    return jsonb_build_object('result', case when v_ex_id is null then 'skipped' else 'deleted' end);
  end if;

  begin v_date := left(btrim(p_item->>'date'), 10)::date; exception when others then v_date := null; end;
  if v_date is null or v_company is null then
    return jsonb_build_object('result', 'rejected', 'message', 'Needs a date (YYYY-MM-DD) and a company name');
  end if;
  if v_date < date '2025-01-01' then
    return jsonb_build_object('result', 'rejected', 'message', 'Date is too far in the past');
  end if;
  if v_date > current_date then
    perform public.rep_feed_queue(p_firm, p_source, 'activity', v_id, p_item, 'future_date',
      'Dated ' || v_date || '; added automatically on that day.', v_ex_id, 'waiting');
    return jsonb_build_object('result', 'waiting', 'message', 'Future date: added automatically on ' || v_date);
  end if;

  -- A manager chose to ignore this record before: stay ignored.
  if v_ex_id is null and p_force is null and exists (
       select 1 from public.rep_feed_items where rep_firm_id = p_firm and source = p_source and kind = 'activity'
          and source_id = v_id and status = 'ignored') then
    update public.rep_feed_items set payload = p_item, received_at = now()
     where rep_firm_id = p_firm and source = p_source and kind = 'activity' and source_id = v_id;
    return jsonb_build_object('result', 'ignored');
  end if;

  -- Company: the one the manager picked, else exact name, else the name without punctuation / Inc / LLC.
  if p_account is not null then
    select external_id, name, business_type, relationship_type into v_acc_id, v_acc_name, v_btype, v_rtype
      from public.crm_accounts where external_id = p_account and rep_firm_id = p_firm;
    if v_acc_id is null then raise exception 'That company is not one of this firm''s accounts'; end if;
  else
    select external_id, name, business_type, relationship_type into v_acc_id, v_acc_name, v_btype, v_rtype
      from public.crm_accounts a where a.rep_firm_id = p_firm and a.name_key = lower(btrim(v_company))
     order by a.is_active desc nulls last, a.updated_at desc nulls last limit 1;
    if v_acc_id is null then
      select external_id, name, business_type, relationship_type into v_acc_id, v_acc_name, v_btype, v_rtype
        from public.crm_accounts a where a.rep_firm_id = p_firm
         and public.rep_feed_norm_name(a.name) = public.rep_feed_norm_name(v_company)
       order by a.is_active desc nulls last, a.updated_at desc nulls last limit 1;
    end if;
    -- An update with the same company name keeps the link (a manager may have set it by hand).
    if v_acc_id is null and v_ex_id is not null and v_ex_acc is not null and lower(btrim(v_ex_name)) = lower(v_company) then
      select external_id, name, business_type, relationship_type into v_acc_id, v_acc_name, v_btype, v_rtype
        from public.crm_accounts where external_id = v_ex_acc;
    end if;
  end if;

  if v_acc_id is null and v_ex_id is null and p_force is null then
    perform public.rep_feed_queue(p_firm, p_source, 'activity', v_id, p_item, 'unknown_company',
      'No account called "' || v_company || '" under this firm', null, 'open');
    return jsonb_build_object('result', 'review', 'reason', 'unknown_company');
  end if;

  if v_acc_id is not null and (v_con_name is not null or v_con_email is not null) then
    select external_id, full_name into v_con_id, v_con_full
      from public.crm_contacts c
     where c.parent_account_external_id = v_acc_id
       and ((v_con_email is not null and lower(c.email) = v_con_email)
         or (v_con_name is not null and lower(btrim(c.full_name)) = lower(v_con_name)))
     order by (v_con_email is not null and lower(c.email) = v_con_email) desc, c.is_active desc nulls last
     limit 1;
  end if;

  if v_rep_email is not null then
    select id, email into v_rep, v_rep_mail from public.profiles
     where lower(email) = v_rep_email and rep_firm_id = p_firm and approved_at is not null and is_active limit 1;
  end if;
  if v_rep is null and v_rep_email is null and v_rep_name is not null then
    v_notes := concat_ws(E'\n', v_notes, 'Rep: ' || v_rep_name);
  end if;

  v_type := public.rep_feed_activity_type(p_item->>'activity_type');
  v_ctype := public.rep_feed_contact_type(p_item->>'contact_type', v_btype, v_rtype);

  -- Same visit already in the portal (form, import, another feed)? Firm + company + day.
  if v_ex_id is null and p_force is null then
    select e.id into v_dup from public.activity_entries e
     where e.rep_firm_id = p_firm and e.entry_date = v_date
       and ((v_acc_id is not null and e.account_external_id = v_acc_id)
         or lower(btrim(e.account_name)) = lower(coalesce(v_acc_name, v_company)))
       and (e.source_id is null or e.source is distinct from p_source)
     limit 1;
    if v_dup is not null then
      perform public.rep_feed_queue(p_firm, p_source, 'activity', v_id, p_item, 'possible_duplicate',
        'An activity for this company on this day is already in the portal', v_dup, 'open');
      return jsonb_build_object('result', 'review', 'reason', 'possible_duplicate');
    end if;
  end if;

  perform set_config('app.bulk_import', 'on', true);
  begin
    if v_ex_id is null then
      insert into public.activity_entries (
        rep_firm_id, reporting_month, entry_date, account_name, account_external_id,
        contact_name, contact_external_id, contact_type, activity_type, demo_gear_used,
        topic_opportunity, solution_feedback, competitive_feedback, additional_comments,
        created_by, created_by_email, source, source_id)
      values (
        p_firm, to_char(v_date, 'YYYY-MM'), v_date, coalesce(v_acc_name, v_company), v_acc_id,
        coalesce(v_con_full, v_con_name), v_con_id, v_ctype, v_type,
        lower(coalesce(p_item->>'demo_gear_used', '')) in ('true', '1', 'yes'),
        nullif(left(btrim(coalesce(p_item->>'topic', p_item->>'subject')), 2000), ''),
        nullif(left(btrim(p_item->>'solution_feedback'), 2000), ''),
        nullif(left(btrim(p_item->>'competitive_feedback'), 2000), ''),
        left(v_notes, 4000),
        v_rep, coalesce(v_rep_mail, v_rep_email), p_source, v_id)
      returning id into v_new;
    else
      update public.activity_entries e set
        reporting_month = to_char(v_date, 'YYYY-MM'), entry_date = v_date,
        account_name = coalesce(v_acc_name, v_company), account_external_id = v_acc_id,
        contact_name = coalesce(v_con_full, v_con_name), contact_external_id = v_con_id,
        contact_type = v_ctype, activity_type = v_type,
        demo_gear_used = lower(coalesce(p_item->>'demo_gear_used', '')) in ('true', '1', 'yes'),
        topic_opportunity = nullif(left(btrim(coalesce(p_item->>'topic', p_item->>'subject')), 2000), ''),
        solution_feedback = nullif(left(btrim(p_item->>'solution_feedback'), 2000), ''),
        competitive_feedback = nullif(left(btrim(p_item->>'competitive_feedback'), 2000), ''),
        additional_comments = left(v_notes, 4000),
        created_by = coalesce(v_rep, e.created_by),
        created_by_email = coalesce(v_rep_mail, v_rep_email, e.created_by_email)
      where e.id = v_ex_id
        and (e.entry_date, e.account_name, e.account_external_id, e.contact_name, e.contact_external_id, e.contact_type,
             e.activity_type, e.demo_gear_used, e.topic_opportunity, e.solution_feedback, e.competitive_feedback,
             e.additional_comments, e.created_by_email)
          is distinct from
            (v_date, coalesce(v_acc_name, v_company), v_acc_id, coalesce(v_con_full, v_con_name), v_con_id, v_ctype,
             v_type, lower(coalesce(p_item->>'demo_gear_used', '')) in ('true', '1', 'yes'),
             nullif(left(btrim(coalesce(p_item->>'topic', p_item->>'subject')), 2000), ''),
             nullif(left(btrim(p_item->>'solution_feedback'), 2000), ''),
             nullif(left(btrim(p_item->>'competitive_feedback'), 2000), ''),
             left(v_notes, 4000), coalesce(v_rep_mail, v_rep_email, e.created_by_email));
      v_changed := found;
    end if;
  exception when others then
    perform set_config('app.bulk_import', 'off', true);
    if sqlerrm ilike '%finalized%' then
      perform public.rep_feed_queue(p_firm, p_source, 'activity', v_id, p_item, 'month_closed', sqlerrm, v_ex_id, 'open');
      return jsonb_build_object('result', 'review', 'reason', 'month_closed', 'message', sqlerrm);
    end if;
    return jsonb_build_object('result', 'rejected', 'message', sqlerrm);
  end;
  perform set_config('app.bulk_import', 'off', true);

  update public.rep_feed_items set status = 'done', resolution = coalesce(p_force, 'auto'), resolved_at = now()
   where rep_firm_id = p_firm and source = p_source and kind = 'activity' and source_id = v_id and status in ('open', 'waiting');

  return jsonb_build_object(
    'result', case when v_ex_id is null then 'created' when v_changed then 'updated' else 'unchanged' end,
    'portal_id', coalesce(v_new, v_ex_id),
    'company_linked', v_acc_id is not null,
    'contact_linked', v_con_id is not null,
    'rep_linked', v_rep is not null,
    'activity_type', v_type, 'contact_type', v_ctype);
end;
$$;

-- ---------------------------------------------------------------- entry point (edge function rep-feed)
create or replace function public.rep_feed_ingest(p_key_hash text, p_body jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_key public.rep_api_keys%rowtype;
  v_firm_name text;
  v_acts jsonb := '[]'; v_projs jsonb := '[]';
  v_n integer; v_recent integer;
  v_item jsonb; v_r jsonb;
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

  -- { activities: [...], projects: [...] } or one record { type: "activity" | "project", ... }
  if jsonb_typeof(p_body->'activities') = 'array' then v_acts := p_body->'activities'; end if;
  if jsonb_typeof(p_body->'projects') = 'array' then v_projs := p_body->'projects'; end if;
  if p_body->>'type' in ('activity', 'project') then
    if p_body->>'type' = 'activity' then v_acts := v_acts || jsonb_build_array(p_body - 'type');
    else v_projs := v_projs || jsonb_build_array(p_body - 'type'); end if;
  end if;
  v_n := jsonb_array_length(v_acts) + jsonb_array_length(v_projs);
  if p_body->>'type' = 'ping' then
    update public.rep_api_keys set last_used_at = now() where id = v_key.id;
    return jsonb_build_object('ok', true, 'status', 200, 'firm', v_firm_name, 'message', 'Key works. Nothing was written.');
  end if;
  if v_n = 0 then
    return jsonb_build_object('ok', false, 'status', 400, 'error', 'Nothing to process: send "activities" and/or "projects", or one record with "type"');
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
    v_r := jsonb_build_object('type', 'activity', 'id', v_item->>'id') || v_r;
    v_results := v_results || jsonb_build_array(v_r);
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
    v_r := jsonb_build_object('type', 'project', 'id', v_item->>'id') || v_r;
    v_results := v_results || jsonb_build_array(v_r);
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

-- Visits that arrived with a future date: add them on their day.
create or replace function public.rep_feed_release_due()
returns integer language plpgsql security definer set search_path = public as $$
declare r record; n integer := 0;
begin
  for r in select * from public.rep_feed_items
            where status = 'waiting' and reason = 'future_date' and kind = 'activity'
              and left(btrim(payload->>'date'), 10) <= to_char(current_date, 'YYYY-MM-DD') loop
    begin
      perform public.rep_feed_apply_activity(r.rep_firm_id, r.source, r.payload);
      n := n + 1;
    exception when others then
      update public.rep_feed_items set status = 'open', detail = sqlerrm where id = r.id;
    end;
  end loop;
  return n;
end;
$$;

-- ---------------------------------------------------------------- manager RPCs
create or replace function public.create_rep_api_key(p_firm_id uuid, p_label text, p_source text default 'zoho')
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare v_key text; v_id uuid;
begin
  if coalesce(public.current_role_name(), '') <> 'manager' then raise exception 'Managers only'; end if;
  if not exists (select 1 from public.rep_firms where id = p_firm_id and status = 'active') then raise exception 'Pick an active rep firm'; end if;
  if nullif(btrim(p_label), '') is null then raise exception 'Give the key a name, e.g. "Zoho CRM"'; end if;
  v_key := 'audac_' || encode(extensions.gen_random_bytes(24), 'hex');
  insert into public.rep_api_keys (rep_firm_id, label, source, key_prefix, key_hash, created_by)
  values (p_firm_id, left(btrim(p_label), 80), lower(coalesce(nullif(btrim(p_source), ''), 'zoho')),
          left(v_key, 12), encode(extensions.digest(v_key, 'sha256'), 'hex'), auth.uid())
  returning id into v_id;
  return jsonb_build_object('id', v_id, 'key', v_key);
end;
$$;

create or replace function public.revoke_rep_api_key(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if coalesce(public.current_role_name(), '') <> 'manager' then raise exception 'Managers only'; end if;
  update public.rep_api_keys set revoked_at = now(), revoked_by = auth.uid() where id = p_id and revoked_at is null;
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
                'revoked_at', k.revoked_at) order by k.revoked_at nulls first, f.name, k.created_at), '[]')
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

create or replace function public.rep_feed_open_count()
returns integer language sql stable security definer set search_path = public as $$
  select case when public.current_role_name() = 'manager'
    then (select count(*)::int from public.rep_feed_items where status = 'open') end;
$$;

-- p_action: 'add' (write it anyway; p_account = the company picked for an unknown one),
-- 'link' (it is the same visit as the portal entry: that entry gets the CRM id, so
-- later edits in the CRM update it), 'ignore'.
create or replace function public.resolve_rep_feed_item(p_id uuid, p_action text, p_account_external_id text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare i public.rep_feed_items%rowtype; v_r jsonb;
begin
  if coalesce(public.current_role_name(), '') <> 'manager' then raise exception 'Managers only'; end if;
  select * into i from public.rep_feed_items where id = p_id and status in ('open', 'waiting');
  if i.id is null then raise exception 'This item was already handled'; end if;

  if p_action = 'ignore' then
    update public.rep_feed_items set status = 'ignored', resolution = 'ignored', resolved_at = now(), resolved_by = auth.uid() where id = p_id;
    return jsonb_build_object('result', 'ignored');
  elsif p_action = 'link' then
    if i.related_activity_id is null then raise exception 'There is no portal entry to link to'; end if;
    update public.activity_entries set source = i.source, source_id = i.source_id
     where id = i.related_activity_id and source_id is null;
    if not found then raise exception 'That portal entry is already linked to a CRM record'; end if;
    update public.rep_feed_items set status = 'done', resolution = 'linked', resolved_at = now(), resolved_by = auth.uid() where id = p_id;
    return jsonb_build_object('result', 'linked');
  elsif p_action = 'add' then
    if i.kind <> 'activity' then raise exception 'Only activities wait for review'; end if;
    if i.reason = 'future_date' then raise exception 'This visit is added automatically on its day'; end if;
    v_r := public.rep_feed_apply_activity(i.rep_firm_id, i.source, i.payload, 'add', nullif(btrim(p_account_external_id), ''));
    if v_r->>'result' not in ('created', 'updated', 'unchanged') then
      raise exception '%', coalesce(v_r->>'message', 'Could not add it (' || (v_r->>'result') || ')');
    end if;
    update public.rep_feed_items set resolved_by = auth.uid() where id = p_id;
    return v_r;
  end if;
  raise exception 'Unknown action';
end;
$$;

-- ---------------------------------------------------------------- grants
revoke execute on function public.rep_feed_norm_name(text) from public, anon, authenticated;
revoke execute on function public.rep_feed_activity_type(text) from public, anon, authenticated;
revoke execute on function public.rep_feed_contact_type(text, text, text) from public, anon, authenticated;
revoke execute on function public.rep_feed_queue(uuid, text, text, text, jsonb, text, text, uuid, text) from public, anon, authenticated;
revoke execute on function public.rep_feed_apply_project(uuid, text, jsonb) from public, anon, authenticated;
revoke execute on function public.rep_feed_apply_activity(uuid, text, jsonb, text, text) from public, anon, authenticated;
revoke execute on function public.rep_feed_ingest(text, jsonb) from public, anon, authenticated;
revoke execute on function public.rep_feed_release_due() from public, anon, authenticated;
grant execute on function public.rep_feed_ingest(text, jsonb) to service_role;
revoke execute on function public.create_rep_api_key(uuid, text, text) from public, anon;
revoke execute on function public.revoke_rep_api_key(uuid) from public, anon;
revoke execute on function public.get_rep_feed_overview() from public, anon;
revoke execute on function public.rep_feed_open_count() from public, anon;
revoke execute on function public.resolve_rep_feed_item(uuid, text, text) from public, anon;
grant execute on function public.create_rep_api_key(uuid, text, text) to authenticated;
grant execute on function public.revoke_rep_api_key(uuid) to authenticated;
grant execute on function public.get_rep_feed_overview() to authenticated;
grant execute on function public.rep_feed_open_count() to authenticated;
grant execute on function public.resolve_rep_feed_item(uuid, text, text) to authenticated;

-- ---------------------------------------------------------------- schedule
select cron.schedule('rep-feed-release', '15 6 * * *', $$select public.rep_feed_release_due()$$);
