-- 0091: CRM feeds send the company's address; unknown companies are found or
-- created automatically (Bart, 2026-12-07).
--
-- Bormann's first Zoho push had six visits to companies the portal did not
-- know, so they waited for review. Now a visit may carry the company's address
-- (company_city, company_state, company_zip, optional company_street,
-- company_phone, company_website). When the company is not found by name:
--   1. Look in the whole CRM, by name core (no Inc/LLC/Audio/...) and place:
--        same name, this firm, same city (or one of them has no city) -> link
--        same name elsewhere, or same first word in the same city     -> review
--          ("possible_match"), with the companies found as suggestions
--   2. Nothing found, city + state known, inside the firm's territory
--      (state, and the firm's ZIP part of a split state) -> create the company
--      under the firm (source 'manual'). The CRM write-back then sends it to
--      Dynamics with its own duplicate checks (same name in the country, e-mail
--      domain, phone, similar name in the city); doubtful ones are held for Bart.
--   3. No address -> review as before ("unknown_company");
--      outside the territory -> review ("outside_territory").
-- At most 50 companies per firm per hour are created this way; the rest wait
-- for review. A manager can also create one from /feeds (action 'create').

alter table public.rep_feed_items add column if not exists suggestions jsonb;

-- Stale suggestions are cleared whenever an item is queued again.
create or replace function public.rep_feed_queue(p_firm uuid, p_source text, p_kind text, p_source_id text, p_payload jsonb, p_reason text, p_detail text, p_related uuid, p_status text)
returns void language sql security definer set search_path = public
as $$
  insert into public.rep_feed_items (rep_firm_id, source, kind, source_id, payload, reason, detail, related_activity_id, status)
  values (p_firm, p_source, p_kind, p_source_id, p_payload, p_reason, p_detail, p_related, p_status)
  on conflict (rep_firm_id, source, kind, source_id) do update set
    payload = excluded.payload, reason = excluded.reason, detail = excluded.detail,
    related_activity_id = excluded.related_activity_id, status = excluded.status, suggestions = null,
    received_at = now(), resolved_at = null, resolved_by = null, resolution = null;
$$;

-- State/province code from what a CRM sends ("MN", "Minnesota", " mn ").
create or replace function public.rep_feed_state_code(p text)
returns text language sql stable set search_path = public
as $$
  select case
    when nullif(btrim(coalesce(p, '')), '') is null then null
    when upper(btrim(p)) ~ '^[A-Z]{2}$' then upper(btrim(p))
    else public.us_state_code_from_text(p) end;
$$;

-- Is this place inside the firm's territory? State in rep_firms.states and,
-- for a state split between firms by ZIP, the ZIP in this firm's part.
create or replace function public.rep_feed_in_territory(p_firm uuid, p_state text, p_zip text)
returns boolean language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.rep_firms f where f.id = p_firm and p_state = any (coalesce(f.states, '{}'::text[])))
     and (not exists (select 1 from public.rep_firm_zip_ranges z where z.rep_firm_id = p_firm and z.state_code = p_state)
          or (coalesce(p_zip, '') ~ '^\s*\d{3}'
              and exists (select 1 from public.rep_firm_zip_ranges z
                           where z.rep_firm_id = p_firm and z.state_code = p_state
                             and substring(btrim(p_zip) from '^\d{3}')::int between z.zip3_start and z.zip3_end)));
$$;

-- Find a company by name core and place in the whole CRM.
-- Returns {action: 'link', external_id} | {action: 'suggest', suggestions: [...]} | {action: 'none'}.
create or replace function public.rep_feed_company_match(p_firm uuid, p_name text, p_city text, p_state text)
returns jsonb language sql stable security definer set search_path = public
as $$
  with q as (
    select public.crm_name_core(p_name) as core,
           split_part(public.crm_name_core(p_name), ' ', 1) as fw,
           lower(btrim(coalesce(p_city, ''))) as city,
           coalesce(p_state, '') as st
  ), c as (
    select a.external_id, a.name, a.city, a.state_code, a.rep_firm_id, f.name as firm_name, a.updated_at,
           public.crm_name_core(a.name) = q.core as same_name,
           (q.city <> '' and lower(btrim(coalesce(a.city, ''))) = q.city) as same_city,
           (q.city = '' or nullif(btrim(coalesce(a.city, '')), '') is null) as city_unknown
      from public.crm_accounts a
      left join public.rep_firms f on f.id = a.rep_firm_id, q
     where a.is_active and length(q.core) >= 2
       and (q.st = '' or a.state_code is null or a.state_code = q.st)
       and (public.crm_name_core(a.name) = q.core
            or (length(q.fw) >= 2 and q.city <> '' and split_part(public.crm_name_core(a.name), ' ', 1) = q.fw
                and lower(btrim(coalesce(a.city, ''))) = q.city))
  ), l as (
    select * from c where same_name and rep_firm_id = p_firm and (same_city or city_unknown)
  )
  select case
    when exists (select 1 from l where same_city) then
      jsonb_build_object('action', 'link', 'external_id', (select external_id from l where same_city order by updated_at desc nulls last limit 1))
    when (select count(*) from l) = 1 then
      jsonb_build_object('action', 'link', 'external_id', (select external_id from l))
    when exists (select 1 from c) then
      jsonb_build_object('action', 'suggest', 'suggestions',
        (select jsonb_agg(jsonb_build_object('external_id', x.external_id, 'name', x.name, 'city', x.city, 'state', x.state_code,
                                             'firm', x.firm_name, 'same_firm', x.rep_firm_id is not distinct from p_firm)
                          order by x.same_name desc, (x.rep_firm_id is not distinct from p_firm) desc, x.name)
           from (select * from c order by same_name desc, name limit 5) x))
    else jsonb_build_object('action', 'none') end;
$$;
revoke all on function public.rep_feed_company_match(uuid, text, text, text) from public, anon, authenticated;
revoke all on function public.rep_feed_in_territory(uuid, text, text) from public, anon, authenticated;

-- Feed-created companies have their own limit (50 per firm per hour, below);
-- the 20-per-5-minutes limit for companies typed in the portal stays.
create or replace function public.enforce_manual_crm_account_rate_limit()
returns trigger language plpgsql security definer set search_path = public
as $function$
declare
  v_recent_count integer;
begin
  if new.source = 'manual' and new.rep_firm_id is not null and coalesce(current_setting('app.rep_feed_create', true), '') <> 'on' then
    select count(*) into v_recent_count
    from public.crm_accounts
    where rep_firm_id = new.rep_firm_id
      and source = 'manual'
      and updated_at > now() - interval '5 minutes';
    if v_recent_count >= 20 then
      raise exception 'Too many manually-added accounts for this firm in a short period. Please wait a few minutes and try again.';
    end if;
  end if;
  return new;
end;
$function$;

-- Which companies a CRM feed made, and when (for the hourly limit).
alter table public.crm_accounts add column if not exists created_via text;
alter table public.crm_accounts add column if not exists created_at timestamptz;

create or replace function public.rep_feed_apply_activity(p_firm uuid, p_source text, p_item jsonb, p_force text DEFAULT NULL::text, p_account text DEFAULT NULL::text)
returns jsonb language plpgsql security definer set search_path = public
as $function$
declare
  v_id text := nullif(left(btrim(p_item->>'id'), 200), '');
  v_company text := nullif(left(btrim(coalesce(p_item->>'company', p_item->>'account_name', p_item->>'account')), 500), '');
  v_con_name text := nullif(left(btrim(p_item->>'contact_name'), 300), '');
  v_con_email text := lower(nullif(btrim(p_item->>'contact_email'), ''));
  v_rep_email text := lower(nullif(btrim(coalesce(p_item->>'rep_email', p_item->>'owner_email')), ''));
  v_rep_name text := nullif(left(btrim(coalesce(p_item->>'rep_name', p_item->>'owner')), 120), '');
  v_notes text := nullif(btrim(coalesce(p_item->>'notes', p_item->>'description')), '');
  v_city text := nullif(left(btrim(coalesce(p_item->>'company_city', p_item->>'city')), 120), '');
  v_state text := public.rep_feed_state_code(coalesce(p_item->>'company_state', p_item->>'state'));
  v_zip text := nullif(left(btrim(coalesce(p_item->>'company_zip', p_item->>'zip')), 20), '');
  v_street text := nullif(left(btrim(coalesce(p_item->>'company_street', p_item->>'street')), 300), '');
  v_phone text := nullif(left(btrim(p_item->>'company_phone'), 50), '');
  v_website text := nullif(left(btrim(p_item->>'company_website'), 300), '');
  v_country text;
  v_date date;
  v_ex_id uuid; v_ex_name text; v_ex_acc text;
  v_acc_id text; v_acc_name text; v_btype text; v_rtype text;
  v_con_id text; v_con_full text;
  v_rep uuid; v_rep_mail text;
  v_type text; v_ctype text; v_dup uuid; v_new uuid; v_changed boolean;
  v_m jsonb; v_create boolean := false; v_created boolean := false;
begin
  if v_id is null then return jsonb_build_object('result', 'rejected', 'message', 'Missing id'); end if;
  select id, account_name, account_external_id into v_ex_id, v_ex_name, v_ex_acc
    from public.activity_entries where rep_firm_id = p_firm and source = p_source and source_id = v_id;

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

  if v_ex_id is null and p_force is null and exists (
       select 1 from public.rep_feed_items where rep_firm_id = p_firm and source = p_source and kind = 'activity'
          and source_id = v_id and status = 'ignored') then
    update public.rep_feed_items set payload = p_item, received_at = now()
     where rep_firm_id = p_firm and source = p_source and kind = 'activity' and source_id = v_id;
    return jsonb_build_object('result', 'ignored');
  end if;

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
    if v_acc_id is null and v_ex_id is not null and v_ex_acc is not null and lower(btrim(v_ex_name)) = lower(v_company) then
      select external_id, name, business_type, relationship_type into v_acc_id, v_acc_name, v_btype, v_rtype
        from public.crm_accounts where external_id = v_ex_acc;
    end if;
  end if;

  -- Not found by name: look by name core and place, then create if clear (0091).
  if v_acc_id is null and (p_force is null or p_force = 'create') then
    v_m := public.rep_feed_company_match(p_firm, v_company, v_city, v_state);
    if v_m->>'action' = 'link' then
      select external_id, name, business_type, relationship_type into v_acc_id, v_acc_name, v_btype, v_rtype
        from public.crm_accounts where external_id = v_m->>'external_id';
    elsif v_m->>'action' = 'suggest' and p_force is null then
      if v_ex_id is null then
        perform public.rep_feed_queue(p_firm, p_source, 'activity', v_id, p_item, 'possible_match',
          'No exact match for "' || v_company || '", but the CRM has a company that looks the same', null, 'open');
        update public.rep_feed_items set suggestions = v_m->'suggestions'
         where rep_firm_id = p_firm and source = p_source and kind = 'activity' and source_id = v_id;
        return jsonb_build_object('result', 'review', 'reason', 'possible_match');
      end if;
    else
      if v_state = any (array['AB','BC','MB','NB','NL','NS','ON','PE','QC','SK','NT','NU','YT']) then v_country := 'CA';
      elsif v_state = any (array['AL','AK','AZ','AR','CA','CO','CT','DE','DC','FL','GA','HI','ID','IL','IN','IA','KS','KY','LA','ME','MD','MA','MI','MN','MS','MO','MT','NE','NV','NH','NJ','NM','NY','NC','ND','OH','OK','OR','PA','RI','SC','SD','TN','TX','UT','VT','VA','WA','WV','WI','WY','PR','GU']) then v_country := 'US';
      end if;
      if v_city is null or v_country is null then
        if p_force = 'create' then raise exception 'Needs the company''s city and state (2-letter code) to create it'; end if;
        if v_ex_id is null then
          perform public.rep_feed_queue(p_firm, p_source, 'activity', v_id, p_item, 'unknown_company',
            'No account called "' || v_company || '" under this firm, and no address to create it (send company_city, company_state, company_zip)', null, 'open');
          return jsonb_build_object('result', 'review', 'reason', 'unknown_company');
        end if;
      elsif not public.rep_feed_in_territory(p_firm, v_state, v_zip) then
        if p_force = 'create' then raise exception '% (% %) is outside this firm''s territory', v_company, v_state, coalesce(v_zip, ''); end if;
        if v_ex_id is null then
          perform public.rep_feed_queue(p_firm, p_source, 'activity', v_id, p_item, 'outside_territory',
            v_company || ' is in ' || v_city || ', ' || v_state || coalesce(' ' || v_zip, '') || ': outside this firm''s territory', null, 'open');
          return jsonb_build_object('result', 'review', 'reason', 'outside_territory');
        end if;
      elsif p_force is null and (select count(*) from public.crm_accounts
                                  where rep_firm_id = p_firm and created_via = 'rep_feed'
                                    and created_at > now() - interval '1 hour') >= 50 then
        if v_ex_id is null then
          perform public.rep_feed_queue(p_firm, p_source, 'activity', v_id, p_item, 'unknown_company',
            'More than 50 new companies in an hour; this one waits for review', null, 'open');
          return jsonb_build_object('result', 'review', 'reason', 'unknown_company');
        end if;
      else
        v_create := true;
      end if;
    end if;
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

  -- Runs before a new company is made, so a duplicate visit creates nothing.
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

  v_type := public.rep_feed_activity_type(p_item->>'activity_type');
  v_ctype := public.rep_feed_contact_type(p_item->>'contact_type', v_btype, v_rtype);

  perform set_config('app.bulk_import', 'on', true);
  begin
    -- The new company is made in the same step as the visit: if the visit
    -- fails, the company is rolled back too.
    if v_create then
      perform set_config('app.rep_feed_create', 'on', true);
      v_acc_id := 'manual:' || gen_random_uuid();
      insert into public.crm_accounts (external_id, name, name_key, street, city, state_code, zip, country_code, phone, website,
                                       rep_firm_id, source, created_by, created_via, created_at, updated_at)
      values (v_acc_id, v_company, lower(v_company), v_street, v_city, v_state, v_zip, v_country, v_phone, v_website,
              p_firm, 'manual', v_rep, 'rep_feed', now(), now());
      perform set_config('app.rep_feed_create', 'off', true);
      v_acc_name := v_company;
      v_created := true;
    end if;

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
    v_created := false;
    if sqlerrm ilike '%finalized%' then
      perform public.rep_feed_queue(p_firm, p_source, 'activity', v_id, p_item, 'month_closed', sqlerrm, v_ex_id, 'open');
      return jsonb_build_object('result', 'review', 'reason', 'month_closed', 'message', sqlerrm);
    end if;
    return jsonb_build_object('result', 'rejected', 'message', sqlerrm);
  end;
  perform set_config('app.bulk_import', 'off', true);

  update public.rep_feed_items set status = 'done', resolution = coalesce(p_force, case when v_created then 'company_created' else 'auto' end), resolved_at = now()
   where rep_firm_id = p_firm and source = p_source and kind = 'activity' and source_id = v_id and status in ('open', 'waiting');

  return jsonb_build_object(
    'result', case when v_ex_id is null then 'created' when v_changed then 'updated' else 'unchanged' end,
    'portal_id', coalesce(v_new, v_ex_id),
    'company_linked', v_acc_id is not null,
    'company_created', v_created,
    'contact_linked', v_con_id is not null,
    'rep_linked', v_rep is not null,
    'activity_type', v_type, 'contact_type', v_ctype);
end;
$function$;

-- /feeds: 'create' makes the company from the address the CRM sent, then adds the visit.
create or replace function public.resolve_rep_feed_item(p_id uuid, p_action text, p_account_external_id text DEFAULT NULL::text)
returns jsonb language plpgsql security definer set search_path = public
as $function$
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
  elsif p_action in ('add', 'create', 'retry') then
    if i.kind <> 'activity' then raise exception 'Only activities wait for review'; end if;
    if i.reason = 'future_date' then raise exception 'This visit is added automatically on its day'; end if;
    -- retry: the normal route again (company found or created as if it just came in).
    v_r := public.rep_feed_apply_activity(i.rep_firm_id, i.source, i.payload,
                                          case when p_action = 'retry' then null else p_action end,
                                          case when p_action = 'add' then nullif(btrim(p_account_external_id), '') end);
    if v_r->>'result' not in ('created', 'updated', 'unchanged') then
      raise exception '%', coalesce(v_r->>'message', 'Still waits for review (' || coalesce(v_r->>'reason', v_r->>'result') || ')');
    end if;
    update public.rep_feed_items set resolved_by = auth.uid() where id = p_id;
    return v_r;
  end if;
  raise exception 'Unknown action';
end;
$function$;

-- Overview for /feeds: include the suggestions.
create or replace function public.get_rep_feed_overview()
returns jsonb language plpgsql stable security definer set search_path = public
as $function$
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
                'suggestions', i.suggestions,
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
$function$;
