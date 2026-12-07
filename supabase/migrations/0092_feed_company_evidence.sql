-- 0092: CRM feeds recognise a company by its address, phone and website, and
-- remember every name they have linked (Bart, 2026-12-07).
--
-- Bormann's names often carry a branch or nickname ("OSA Integrated Solutions -
-- Wood Dale", "Professional Audio Designs, Inc. - PAD"), so the name match of
-- 0091 sent them to review although the address was the same. Now, when the
-- name gives no clear answer, the visit is compared with the CRM on hard data:
--   address  = same house number + same ZIP (5 digits / Canadian postal code)
--   phone    = same 10 digits
--   website  = same domain (not gmail.com and the like)
--   name     = same first word of the name core (crm_name_core)
-- A company counts as the same when
--   address + (name or phone or website), or
--   name + same city + (phone or website)
-- (so a chain's other branch, with the same website and phone but another
-- address, is not taken for this one). Exactly one such company under this
-- firm -> linked. Anything else that matches (several, another firm's, or the
-- same address under another name) -> review with suggestions, as before.
-- This runs before a new company is created, so no duplicate is made.
--
-- Every link that did not come from the exact name (found by address, or picked
-- by a manager on /feeds) is remembered per firm, so the next visit with that
-- name is linked straight away.

create table if not exists public.rep_feed_company_aliases (
  rep_firm_id uuid not null references public.rep_firms(id) on delete cascade,
  name_key text not null,
  account_external_id text not null,
  learned_from text not null check (learned_from in ('address', 'manager')),
  created_by uuid,
  created_at timestamptz not null default now(),
  primary key (rep_firm_id, name_key)
);
alter table public.rep_feed_company_aliases enable row level security;
revoke all on table public.rep_feed_company_aliases from public, anon, authenticated;

create or replace function public.rep_feed_zip5(p text)
returns text language sql immutable set search_path = public
as $$
  select case
    when x ~ '^\d{5}' then left(x, 5)
    when x ~ '^[A-Z]\d[A-Z]\d[A-Z]\d' then left(x, 6)
  end
  from (select upper(regexp_replace(coalesce(p, ''), '[\s-]', '', 'g')) as x) s;
$$;

-- House number: the first word with a digit in it ("11101", "W175N11117").
create or replace function public.rep_feed_house_no(p text)
returns text language sql immutable set search_path = public
as $$
  select nullif(regexp_replace(upper(coalesce(substring(btrim(coalesce(p, '')) from '^\S*\d\S*'), '')), '[^A-Z0-9]', '', 'g'), '');
$$;

create or replace function public.rep_feed_phone_key(p text)
returns text language plpgsql immutable set search_path = public
as $$
declare d text := regexp_replace(coalesce(p, ''), '\D', '', 'g');
begin
  if d like '1%' and length(d) >= 11 then d := substr(d, 2); end if;
  return case when length(d) >= 10 then left(d, 10) end;
end;
$$;

create or replace function public.rep_feed_web_domain(p text)
returns text language sql immutable set search_path = public
as $$
  select case when h like '%.%' and h not in (
      'gmail.com', 'googlemail.com', 'yahoo.com', 'hotmail.com', 'outlook.com', 'live.com', 'msn.com', 'aol.com',
      'icloud.com', 'me.com', 'comcast.net', 'att.net', 'sbcglobal.net', 'verizon.net', 'charter.net', 'shaw.ca',
      'rogers.com', 'bell.net', 'facebook.com', 'linkedin.com', 'instagram.com', 'google.com', 'sites.google.com')
    then h end
  from (select regexp_replace(split_part(split_part(split_part(
          regexp_replace(lower(btrim(coalesce(p, ''))), '^[a-z]+://', ''), '/', 1), '?', 1), ':', 1), '^www\.', '') as h) s;
$$;

-- Returns {action: 'link', external_id} | {action: 'suggest', suggestions: [...]} | {action: 'none'}.
create or replace function public.rep_feed_company_evidence(p_firm uuid, p_name text, p_street text, p_city text, p_zip text, p_phone text, p_website text)
returns jsonb language sql stable security definer set search_path = public
as $$
  with q as (
    select public.rep_feed_zip5(p_zip) as zip, public.rep_feed_house_no(p_street) as house,
           public.rep_feed_phone_key(p_phone) as phone, public.rep_feed_web_domain(p_website) as dom,
           split_part(public.crm_name_core(p_name), ' ', 1) as fw,
           lower(btrim(coalesce(p_city, ''))) as city
  ), c as (
    select a.external_id, a.name, a.city, a.state_code, a.rep_firm_id, f.name as firm_name, a.updated_at,
           (q.zip is not null and q.house is not null
              and public.rep_feed_zip5(a.zip) = q.zip and public.rep_feed_house_no(a.street) = q.house) as addr,
           (q.phone is not null and public.rep_feed_phone_key(a.phone) = q.phone) as ph,
           (q.dom is not null and public.rep_feed_web_domain(a.website) = q.dom) as web,
           (length(q.fw) >= 2 and split_part(public.crm_name_core(a.name), ' ', 1) = q.fw) as nm,
           (q.city <> '' and lower(btrim(coalesce(a.city, ''))) = q.city) as same_city
      from public.crm_accounts a
      left join public.rep_firms f on f.id = a.rep_firm_id, q
     where a.is_active
  ), s as (
    select *, (addr and (nm or ph or web)) or (nm and same_city and (ph or web)) as strong
      from c where addr or ph or web
  ), hits as (
    select * from s where strong or addr
  )
  select case
    when (select count(distinct external_id) from hits where strong and rep_firm_id = p_firm) = 1 then
      jsonb_build_object('action', 'link', 'external_id', (select external_id from hits where strong and rep_firm_id = p_firm limit 1))
    when exists (select 1 from hits) then
      jsonb_build_object('action', 'suggest', 'suggestions',
        (select jsonb_agg(jsonb_build_object('external_id', x.external_id, 'name', x.name, 'city', x.city, 'state', x.state_code,
                                             'firm', x.firm_name, 'same_firm', x.rep_firm_id is not distinct from p_firm)
                          order by x.strong desc, (x.rep_firm_id is not distinct from p_firm) desc, x.name)
           from (select * from hits order by strong desc, name limit 5) x))
    else jsonb_build_object('action', 'none') end;
$$;
revoke all on function public.rep_feed_company_evidence(uuid, text, text, text, text, text, text) from public, anon, authenticated;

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
  v_e jsonb; v_learn boolean := false;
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
    -- A name linked before, by address or by a manager (0092).
    if v_acc_id is null then
      select a.external_id, a.name, a.business_type, a.relationship_type into v_acc_id, v_acc_name, v_btype, v_rtype
        from public.rep_feed_company_aliases al
        join public.crm_accounts a on a.external_id = al.account_external_id and a.rep_firm_id = p_firm
       where al.rep_firm_id = p_firm and al.name_key = public.rep_feed_norm_name(v_company);
    end if;
    if v_acc_id is null and v_ex_id is not null and v_ex_acc is not null and lower(btrim(v_ex_name)) = lower(v_company) then
      select external_id, name, business_type, relationship_type into v_acc_id, v_acc_name, v_btype, v_rtype
        from public.crm_accounts where external_id = v_ex_acc;
    end if;
  end if;

  -- Not found by name: look by name core and place, then create if clear (0091).
  if v_acc_id is null and (p_force is null or p_force = 'create') then
    v_m := public.rep_feed_company_match(p_firm, v_company, v_city, v_state);
    -- No link by name: compare address, phone and website (0092).
    if v_m->>'action' <> 'link' and p_force is null then
      v_e := public.rep_feed_company_evidence(p_firm, v_company, v_street, v_city, v_zip, v_phone, v_website);
      if v_e->>'action' = 'link' then
        v_m := v_e;
        v_learn := true;
      elsif v_e->>'action' = 'suggest' then
        v_m := jsonb_build_object('action', 'suggest', 'suggestions',
          (select jsonb_agg(d.x order by d.o) from (
             select distinct on (u.x->>'external_id') u.x, u.o from (
               select t.x, t.o from jsonb_array_elements(v_e->'suggestions') with ordinality as t(x, o)
               union all
               select t.x, t.o + 100 from jsonb_array_elements(coalesce(v_m->'suggestions', '[]'::jsonb)) with ordinality as t(x, o)) u
             order by u.x->>'external_id', u.o) d));
      end if;
    end if;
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

  -- Remember which company this name is, for the next visits (0092).
  if v_acc_id is not null and (v_learn or p_account is not null)
     and public.rep_feed_norm_name(v_company) is not null
     and public.rep_feed_norm_name(v_company) is distinct from public.rep_feed_norm_name(v_acc_name) then
    insert into public.rep_feed_company_aliases (rep_firm_id, name_key, account_external_id, learned_from, created_by)
    values (p_firm, public.rep_feed_norm_name(v_company), v_acc_id, case when v_learn then 'address' else 'manager' end, auth.uid())
    on conflict (rep_firm_id, name_key) do update
      set account_external_id = excluded.account_external_id, learned_from = excluded.learned_from,
          created_by = excluded.created_by, created_at = now();
  end if;

  update public.rep_feed_items set status = 'done', resolution = coalesce(p_force, case when v_created then 'company_created' when v_learn then 'company_matched' else 'auto' end), resolved_at = now()
   where rep_firm_id = p_firm and source = p_source and kind = 'activity' and source_id = v_id and status in ('open', 'waiting');

  return jsonb_build_object(
    'result', case when v_ex_id is null then 'created' when v_changed then 'updated' else 'unchanged' end,
    'portal_id', coalesce(v_new, v_ex_id),
    'company_linked', v_acc_id is not null,
    'company_created', v_created,
    'company_matched_by_address', v_learn,
    'contact_linked', v_con_id is not null,
    'rep_linked', v_rep is not null,
    'activity_type', v_type, 'contact_type', v_ctype);
end;
$function$;
