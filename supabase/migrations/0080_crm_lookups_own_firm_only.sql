-- CRM lookups only for your own firm (Bart, 2026-12-04, after a rep firm's
-- review of the portal). Until now these took the firm as a parameter and
-- only checked that the caller was signed in, so any account -- even one
-- without a firm -- could search any firm's companies and contacts or add
-- companies to it. Now: a manager, or an active rep of that same firm.

create or replace function public.can_use_firm(p_firm_id uuid)
returns boolean
language sql stable security definer set search_path to 'public'
as $$
  select coalesce(public.current_role_name() = 'manager'
      or (p_firm_id is not null and p_firm_id = public.my_rep_firm_id()), false);
$$;
revoke execute on function public.can_use_firm(uuid) from public, anon;
grant execute on function public.can_use_firm(uuid) to authenticated;

create or replace function public.search_crm_accounts(p_query text, p_firm_id uuid, p_limit integer default 8)
returns table(external_id text, name text, city text, state_code text)
language sql stable security definer set search_path to 'public'
as $function$
  select a.external_id, a.name, a.city, a.state_code
  from public.crm_accounts a
  where p_firm_id is not null
    and public.can_use_firm(p_firm_id)
    and a.rep_firm_id = p_firm_id
    and a.is_active
    and (public.current_role_name() = 'manager' or not public.crm_hidden_from_reps(a.relationship_type, a.business_type))
    and p_query is not null and length(trim(p_query)) >= 2
    and (a.name ilike '%' || trim(p_query) || '%'
         or (length(split_part(public.crm_name_core(p_query), ' ', 1)) >= 2
             and split_part(public.crm_name_core(a.name), ' ', 1) = split_part(public.crm_name_core(p_query), ' ', 1)))
  order by (a.name ilike '%' || trim(p_query) || '%') desc, a.name
  limit greatest(1, least(coalesce(p_limit, 8), 25));
$function$;

create or replace function public.search_crm_contacts(p_account_external_id text, p_firm_id uuid)
returns table(external_id text, full_name text)
language sql stable security definer set search_path to 'public'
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
  order by c.full_name
  limit 25;
$function$;

create or replace function public.find_crm_contact_by_email(p_email text, p_firm_id uuid)
returns table(external_id text, full_name text, account_external_id text, account_name text)
language sql stable security definer set search_path to 'public'
as $function$
  select c.external_id, c.full_name, a.external_id, a.name
  from public.crm_contacts c
  join public.crm_accounts a on a.external_id = c.parent_account_external_id
  where p_firm_id is not null
    and public.can_use_firm(p_firm_id)
    and a.rep_firm_id = p_firm_id
    and c.is_active and a.is_active
    and (public.current_role_name() = 'manager' or not public.crm_hidden_from_reps(a.relationship_type, a.business_type))
    and nullif(trim(coalesce(p_email, '')), '') is not null
    and c.email_key = lower(trim(p_email))
  order by (c.source = 'dataverse') desc
  limit 3;
$function$;

create or replace function public.check_duplicate_activity(p_rep_firm_id uuid, p_account_name text, p_entry_date date, p_activity_type text)
returns boolean
language sql stable security definer set search_path to 'public'
as $function$
  select public.can_use_firm(p_rep_firm_id) and exists (
    select 1 from public.activity_entries
    where rep_firm_id = p_rep_firm_id
      and lower(trim(account_name)) = lower(trim(coalesce(p_account_name, '')))
      and entry_date = p_entry_date
      and activity_type = p_activity_type
  );
$function$;

create or replace function public.crm_lookalike_accounts(p_name text, p_city text, p_state text, p_firm_id uuid, p_exclude text default null, p_limit integer default 5)
returns table(external_id text, name text, city text, state_code text, reason text)
language sql stable security definer set search_path to 'public'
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

create or replace function public.suggest_contact_type(p_account_external_id text)
returns text
language sql stable security definer set search_path to 'public'
as $function$
  select case
    when a.business_type ilike 'end user%' or a.relationship_type = 'End User' then 'End User'
    when a.business_type in ('Study/Consultancy Office', 'Architect / Interior Designer')
      or a.relationship_type = 'Influencer' then 'Consultant'
    when a.business_type in ('A/V Integrator', 'Rental company', 'Distributor', 'Pro Audio Shop',
                             'Electrical Installer', 'IT Company', 'Home Automation Installer', 'Wholesaler')
      or a.relationship_type = 'Reseller' then 'Dealer'
  end
  from public.crm_accounts a
  where a.external_id = p_account_external_id
    and public.can_use_firm(a.rep_firm_id);
$function$;

create or replace function public.add_manual_crm_account(p_name text, p_street text, p_city text, p_state_code text, p_zip text, p_phone text, p_rep_firm_id uuid)
returns text
language plpgsql security definer set search_path to 'public'
as $function$
declare
  v_external_id text;
  v_state text := nullif(upper(trim(coalesce(p_state_code, ''))), '');
  v_country text;
begin
  if public.current_role_name() is distinct from 'manager'
     and (p_rep_firm_id is null or p_rep_firm_id is distinct from public.my_rep_firm_id()) then
    raise exception 'You can only add companies for your own firm';
  end if;
  if p_name is null or length(trim(p_name)) = 0 then raise exception 'Company name is required'; end if;
  if nullif(trim(coalesce(p_city, '')), '') is null then raise exception 'City is required'; end if;
  if v_state = any (array['AB','BC','MB','NB','NL','NS','ON','PE','QC','SK','NT','NU','YT']) then
    v_country := 'CA';
  elsif v_state = any (array['AL','AK','AZ','AR','CA','CO','CT','DE','DC','FL','GA','HI','ID','IL','IN','IA','KS','KY','LA','ME','MD','MA','MI','MN','MS','MO','MT','NE','NV','NH','NJ','NM','NY','NC','ND','OH','OK','OR','PA','RI','SC','SD','TN','TX','UT','VT','VA','WA','WV','WI','WY','PR','GU']) then
    v_country := 'US';
  else
    raise exception 'Use a 2-letter US state or Canadian province code, e.g. OH or ON';
  end if;
  if p_rep_firm_id is not null and not exists (select 1 from public.rep_firms where id = p_rep_firm_id and status = 'active') then
    raise exception 'Invalid rep firm';
  end if;
  v_external_id := 'manual:' || gen_random_uuid();
  insert into public.crm_accounts (external_id, name, name_key, street, city, state_code, zip, country_code, phone, rep_firm_id, source, created_by, updated_at)
  values (v_external_id, trim(p_name), lower(trim(p_name)), nullif(trim(coalesce(p_street, '')), ''), trim(p_city), v_state,
          nullif(trim(coalesce(p_zip, '')), ''), v_country, nullif(trim(coalesce(p_phone, '')), ''), p_rep_firm_id, 'manual', auth.uid(), now());
  return v_external_id;
end; $function$;

-- Older variant, no longer called by any page: managers only.
create or replace function public.create_manual_crm_account(p_name text, p_street text, p_city text, p_state_code text, p_phone text, p_rep_firm_id uuid)
returns text
language plpgsql security definer set search_path to 'public'
as $function$
declare
  v_external_id text;
begin
  if public.current_role_name() is distinct from 'manager' then
    raise exception 'Managers only';
  end if;
  if p_name is null or length(trim(p_name)) = 0 then
    raise exception 'Account name is required';
  end if;
  if p_rep_firm_id is not null and not exists (select 1 from public.rep_firms where id = p_rep_firm_id and status = 'active') then
    raise exception 'Invalid rep firm';
  end if;
  v_external_id := 'manual:' || gen_random_uuid();
  insert into public.crm_accounts (external_id, name, name_key, street, city, state_code, phone, rep_firm_id, source, updated_at)
  values (
    v_external_id, trim(p_name), lower(trim(p_name)),
    nullif(trim(coalesce(p_street, '')), ''),
    nullif(trim(coalesce(p_city, '')), ''),
    nullif(upper(trim(coalesce(p_state_code, ''))), ''),
    nullif(trim(coalesce(p_phone, '')), ''),
    p_rep_firm_id, 'manual', now()
  );
  return v_external_id;
end;
$function$;

create or replace function public.create_manual_crm_contact(p_account_external_id text, p_full_name text, p_email text, p_phone text)
returns text
language plpgsql security definer set search_path to 'public'
as $function$
declare
  v_external_id text;
  v_rep_firm_id uuid;
  v_email text := nullif(lower(trim(coalesce(p_email, ''))), '');
  v_account text := p_account_external_id;
begin
  if p_full_name is null or length(trim(p_full_name)) = 0 then raise exception 'Contact name is required'; end if;
  if v_email is null or v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'An e-mail address is required for a new contact'; end if;
  -- The company may have been sent to Dynamics while the form was open.
  if not exists (select 1 from public.crm_accounts where external_id = v_account) then
    v_account := public.crm_current_id('account', v_account);
  end if;
  select rep_firm_id into v_rep_firm_id from public.crm_accounts where external_id = v_account;
  if not found then raise exception 'Invalid account'; end if;
  -- Was: only checked when the caller had a firm, so an account without one
  -- could add contacts anywhere.
  if not public.can_use_firm(v_rep_firm_id) then
    raise exception 'You can only add contacts to your own firm''s accounts';
  end if;
  v_external_id := 'manual:' || gen_random_uuid();
  insert into public.crm_contacts (external_id, full_name, email, email_key, phone, parent_account_external_id, rep_firm_id, source, created_by, updated_at)
  values (v_external_id, trim(p_full_name), trim(p_email), v_email, nullif(trim(coalesce(p_phone, '')), ''), v_account, v_rep_firm_id, 'manual', auth.uid(), now());
  return v_external_id;
end; $function$;

-- Dealer prices and the manual-to-Dynamics id map: server-side, signed-in
-- staff or an active rep with a firm, not any account.
create or replace function public.avl_piece_price(p_sku text)
returns numeric
language sql stable security definer set search_path to 'public'
as $function$
  select case when d.per_pair then d.dealer_usd / 2 else d.dealer_usd end
    from public.avl_dealer_prices d
   where (auth.uid() is null or public.current_role_name() in ('manager', 'executive') or public.my_rep_firm_id() is not null)
     and d.active
     and d.sku = coalesce((select a.to_sku from public.avl_sku_aliases a where a.from_sku = upper(trim(p_sku))), upper(trim(p_sku)));
$function$;

create or replace function public.crm_current_id(p_kind text, p_id text)
returns text
language sql stable security definer set search_path to 'public'
as $function$
  select case
    -- auth.uid() is null: server-side (triggers run by the sync, cron); anon
    -- can't execute this function at all.
    when p_id like 'manual:%' and (auth.uid() is null or public.current_role_name() in ('manager', 'executive')
                                   or public.my_rep_firm_id() is not null) then coalesce(
      (select l.dynamics_id from public.crm_writeback_log l
        where l.kind = p_kind and l.manual_external_id = p_id and l.dynamics_id is not null
        order by l.at desc limit 1),
      p_id)
    else p_id end;
$function$;

-- Firm records: signed-in users see only the public columns. The adoption
-- notes on Home (invited_at, portal_hold_reason) and the firm contact come
-- through a manager-only function.
revoke select on public.rep_firms from authenticated;
grant select (id, name, territory, states, status, created_at, crm_account_external_id) on public.rep_firms to authenticated;

create or replace function public.get_firm_portal_status()
returns table(id uuid, invited_at date, portal_hold_reason text)
language sql stable security definer set search_path to 'public'
as $$
  select f.id, f.invited_at, f.portal_hold_reason
    from public.rep_firms f
   where public.current_role_name() = 'manager';
$$;
revoke execute on function public.get_firm_portal_status() from public, anon;
grant execute on function public.get_firm_portal_status() to authenticated;
