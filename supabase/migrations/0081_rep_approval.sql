-- New rep accounts need approval (Bart, 2026-12-04, after a rep firm's review
-- of the portal): until now anyone could sign up, join any firm via ?firm=
-- and log activity under its name.
--
--   profiles.approved_at  set = approved. Everyone who exists today is
--                         approved; new sign-ups start without it.
--   Auto-approved when the rep joins a firm with an e-mail address that is
--   a contact under the firm's own Dynamics account, or on a company domain
--   already known for that firm (its contacts in Dynamics, its approved reps,
--   its contact e-mail). Free mail domains never count. Otherwise managers
--   get a push and approve on the Reps page.
--   A manager giving a rep a firm on the Reps page approves them too.
--   Not approved = my_rep_firm_id() is null, so every firm-scoped function
--   returns nothing; no logging, importing, prices, cross-reference, news,
--   lead or review pushes.

alter table public.profiles add column if not exists approved_at timestamptz;
alter table public.profiles add column if not exists approved_by uuid;
update public.profiles set approved_at = coalesce(created_at, now()) where approved_at is null;

create or replace function public.my_rep_firm_id()
returns uuid
language sql stable security definer set search_path to 'public'
as $function$
  select p.rep_firm_id from public.profiles p
   where p.id = auth.uid() and p.role = 'rep' and p.is_active and p.rep_firm_id is not null
     and p.approved_at is not null;
$function$;

create or replace function public.can_import_activities_for_firm(p_firm_id uuid)
returns boolean
language sql stable security definer set search_path to 'public'
as $function$
  select auth.uid() is not null and exists (
    select 1 from public.profiles p
    where p.id = auth.uid()
      and p.is_active
      and (p.role = 'manager' or (p.rep_firm_id = p_firm_id and p.rep_firm_id is not null and p.approved_at is not null))
  );
$function$;

create or replace function public.can_attribute_activities_for_firm(p_firm_id uuid)
returns boolean
language sql stable security definer set search_path to 'public'
as $function$
  select auth.uid() is not null and exists (
    select 1 from public.profiles p
    where p.id = auth.uid()
      and (p.role = 'manager' or (p.is_rep_admin and p.rep_firm_id = p_firm_id and p.approved_at is not null))
  );
$function$;

create or replace function public.get_activity_import_context(p_firm_id uuid)
returns jsonb
language plpgsql stable security definer set search_path to 'public'
as $function$
declare
  v_can_attr boolean;
begin
  if not public.can_import_activities_for_firm(p_firm_id) then
    raise exception 'Not allowed to import activities for this firm';
  end if;
  v_can_attr := public.can_attribute_activities_for_firm(p_firm_id);
  return jsonb_build_object(
    'mapping', (select mapping from public.activity_import_mappings where rep_firm_id = p_firm_id),
    'can_attribute', v_can_attr,
    'reps', coalesce((
      select jsonb_agg(jsonb_build_object('id', p.id, 'full_name', p.full_name, 'email', p.email) order by coalesce(p.full_name, p.email))
      from public.profiles p
      where (v_can_attr and p.rep_firm_id = p_firm_id and p.role = 'rep' and p.approved_at is not null) or p.id = auth.uid()
    ), '[]'::jsonb)
  );
end;
$function$;

create or replace function public.get_my_team()
returns table(rep_id uuid, full_name text, email text, is_rep_admin boolean, last_sign_in_at timestamp with time zone, last_activity_date date, acts_this_month bigint, acts_prev_month bigint, acts_30d bigint)
language sql stable security definer set search_path to 'public'
as $function$
  with me as (
    select p.rep_firm_id from public.profiles p
     where p.id = auth.uid() and p.role = 'rep' and p.is_active and p.is_rep_admin and p.rep_firm_id is not null
       and p.approved_at is not null
  )
  select p.id, p.full_name, p.email, p.is_rep_admin,
         u.last_sign_in_at,
         (select max(e.entry_date) from public.activity_entries e where e.created_by = p.id),
         (select count(*) from public.activity_entries e where e.created_by = p.id and e.reporting_month = to_char(current_date, 'YYYY-MM')),
         (select count(*) from public.activity_entries e where e.created_by = p.id and e.reporting_month = to_char(current_date - interval '1 month', 'YYYY-MM')),
         (select count(*) from public.activity_entries e where e.created_by = p.id and e.submitted_at >= now() - interval '30 days')
    from public.profiles p
    join auth.users u on u.id = p.id
    join me on me.rep_firm_id = p.rep_firm_id
   where p.role = 'rep' and p.is_active and p.approved_at is not null
   order by 7 desc, p.full_name nulls last;
$function$;

create or replace function public.get_crossref()
returns jsonb
language plpgsql stable security definer set search_path to 'public'
as $function$
declare v_out jsonb;
begin
  if not (public.current_role_name() in ('manager', 'executive') or public.my_rep_firm_id() is not null) then
    raise exception 'Sign in to use the cross-reference';
  end if;
  select jsonb_build_object('version', v.version, 'uploaded_at', v.uploaded_at,
           'rows', coalesce((select jsonb_agg(p.data order by p.position) from public.crossref_pairings p where p.version = v.version), '[]'::jsonb))
    into v_out
    from public.crossref_versions v where v.is_current limit 1;
  return coalesce(v_out, jsonb_build_object('version', null, 'rows', '[]'::jsonb));
end;
$function$;

-- Writing and reading: approved reps (or staff) only.
alter policy activity_entries_insert_own on public.activity_entries
  with check ((created_by = (select auth.uid())) and exists (
    select 1 from public.profiles p
     where p.id = (select auth.uid()) and p.is_active and (p.role <> 'rep' or p.approved_at is not null)));

alter policy activity_attachments_insert_own on public.activity_attachments
  with check ((uploaded_by = (select auth.uid()))
    and (public.current_role_name() in ('manager', 'executive') or public.my_rep_firm_id() is not null));

alter policy activity_attachments_storage_insert on storage.objects
  with check ((bucket_id = 'activity-attachments')
    and (public.current_role_name() in ('manager', 'executive') or public.my_rep_firm_id() is not null));

alter policy avl_dealer_prices_read on public.avl_dealer_prices
  using (public.current_role_name() in ('manager', 'executive') or public.my_rep_firm_id() is not null);
alter policy avl_sku_aliases_read on public.avl_sku_aliases
  using (public.current_role_name() in ('manager', 'executive') or public.my_rep_firm_id() is not null);

alter policy rep_news_select on public.rep_news
  using ((public.current_role_name() in ('manager', 'executive'))
    or (public.my_rep_firm_id() is not null and current_date >= starts_on and current_date <= ends_on));

-- Pushes about a firm's leads and reviews: approved reps only.
create or replace function public.notify_new_lead()
returns trigger
language plpgsql security definer set search_path to 'public'
as $function$
begin
  begin
    if new.rep_firm_id is null or new.crm_status_reason is distinct from 'Forwarded'
       or public.crm_lead_route(new) <> 'rep' or coalesce(new.created_on, now()) < now() - interval '14 days' then
      return new;
    end if;
    if tg_op = 'UPDATE' and public.crm_lead_route(old) = 'rep' and old.rep_firm_id is not distinct from new.rep_firm_id then
      return new;
    end if;
    perform public.enqueue_notification(p.id, 'lead', new.external_id, 'New lead from AUDAC',
      concat_ws(' · ', coalesce(new.company, new.full_name), nullif(concat_ws(', ', new.city, coalesce(new.state_code, new.state_raw)), '')),
      '/territory#leads')
    from public.profiles p where p.rep_firm_id = new.rep_firm_id and p.role = 'rep' and coalesce(p.is_active, true)
      and p.approved_at is not null;
  exception when others then raise warning 'notify_new_lead: %', sqlerrm;
  end;
  return new;
end; $function$;

create or replace function public.notify_review_finalized()
returns trigger
language plpgsql security definer set search_path to 'public'
as $function$
begin
  begin
    if not coalesce(new.is_finalized, false) or (tg_op = 'UPDATE' and coalesce(old.is_finalized, false)) then return new; end if;
    if coalesce(trim(new.rep_feedback), '') = '' then return new; end if;
    perform public.enqueue_notification(p.id, 'review', new.id::text,
      'A note from AUDAC',
      'About ' || to_char(to_date(new.reporting_month || '-01', 'YYYY-MM-DD'), 'FMMonth') || '. Open the portal to read it.',
      '/home')
    from public.profiles p where p.rep_firm_id = new.rep_firm_id and p.role = 'rep' and coalesce(p.is_active, true)
      and p.approved_at is not null;
  exception when others then raise warning 'notify_review_finalized: %', sqlerrm;
  end;
  return new;
end; $function$;

create or replace function public.queue_lead_reminders()
returns integer
language plpgsql security definer set search_path to 'public'
as $function$
declare v_pushes integer := 0; v_leads integer := 0;
begin
  with due as (
    select p.id as user_id, l.external_id, coalesce(l.company, l.full_name, 'A lead') as who
      from public.crm_leads l
      join public.profiles p on p.rep_firm_id = l.rep_firm_id and p.role = 'rep' and coalesce(p.is_active, true)
                            and p.approved_at is not null
     where l.rep_firm_id is not null
       and l.crm_status_reason = 'Forwarded'
       and public.crm_lead_route(l) in ('rep', 'trade_show')
       and l.created_on < now() - interval '10 days'
       and l.created_on > now() - interval '60 days'
       and not exists (select 1 from public.lead_followups f where f.lead_external_id = l.external_id)
       and not exists (select 1 from public.lead_reminders r where r.lead_external_id = l.external_id and r.user_id = p.id)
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

-- Joining a firm: approve right away when the address is known for that
-- firm, else wait for a manager (who gets a push).
create or replace function public.rep_email_known_for_firm(p_email text, p_firm_id uuid)
returns boolean
language sql stable security definer set search_path to 'public'
as $$
  with e as (
    select lower(trim(coalesce(p_email, ''))) as email,
           split_part(lower(trim(coalesce(p_email, ''))), '@', 2) as domain
  ), f as (
    select crm_account_external_id as acct, lower(trim(coalesce(contact_email, ''))) as contact_email
      from public.rep_firms where id = p_firm_id
  )
  select exists (
      -- the person is a contact under the firm's own Dynamics account
      select 1 from public.crm_contacts c, e, f
       where f.acct is not null and c.parent_account_external_id = f.acct and c.is_active and c.email_key = e.email)
    or (
      (select domain from e) <> ''
      and (select domain from e) not in (
        'gmail.com','googlemail.com','outlook.com','hotmail.com','live.com','msn.com','yahoo.com','ymail.com',
        'rocketmail.com','icloud.com','me.com','mac.com','aol.com','protonmail.com','proton.me','gmx.com','gmx.net',
        'mail.com','zoho.com','comcast.net','att.net','sbcglobal.net','verizon.net','bellsouth.net','cox.net',
        'charter.net','earthlink.net','hotmail.ca','yahoo.ca','outlook.ca','live.ca','shaw.ca','rogers.com',
        'sympatico.ca','telus.net','pvs.global','audac.eu')
      and (
        -- a company domain already known for this firm
        exists (select 1 from public.crm_contacts c, f, e
                 where f.acct is not null and c.parent_account_external_id = f.acct and c.is_active
                   and split_part(c.email_key, '@', 2) = e.domain)
        or exists (select 1 from public.profiles p, e
                    where p.rep_firm_id = p_firm_id and p.role = 'rep' and p.is_active and p.approved_at is not null
                      and not coalesce(p.is_test_account, false)
                      and split_part(lower(p.email), '@', 2) = e.domain)
        or exists (select 1 from f, e where split_part(f.contact_email, '@', 2) = e.domain)
      )
    );
$$;
revoke execute on function public.rep_email_known_for_firm(text, uuid) from public, anon, authenticated;

create or replace function public.claim_rep_firm(p_firm_id uuid)
returns void
language plpgsql security definer set search_path to 'public'
as $function$
declare
  v_me record;
  v_firm text;
begin
  if auth.uid() is null then
    raise exception 'Must be signed in';
  end if;
  select name into v_firm from public.rep_firms where id = p_firm_id and status = 'active';
  if v_firm is null then
    raise exception 'Invalid rep firm';
  end if;
  update public.profiles set rep_firm_id = p_firm_id
   where id = auth.uid() and rep_firm_id is null and role = 'rep'
  returning id, email, full_name into v_me;
  if v_me.id is null then
    return;
  end if;
  -- Joining a firm is always checked, also for an account approved before
  -- without a firm.
  if public.rep_email_known_for_firm(v_me.email, p_firm_id) then
    update public.profiles set approved_at = coalesce(approved_at, now()) where id = v_me.id;
  else
    update public.profiles set approved_at = null, approved_by = null where id = v_me.id;
    begin
      perform public.enqueue_notification(m.id, 'signup', v_me.id::text || ':' || p_firm_id::text,
        'New rep waiting for approval',
        coalesce(v_me.full_name || ' · ', '') || coalesce(v_me.email, '') || ' wants to join ' || v_firm,
        '/reps?view=pending')
      from public.profiles m where m.role = 'manager' and coalesce(m.is_active, true);
    exception when others then raise warning 'claim_rep_firm notify: %', sqlerrm;
    end;
  end if;
end;
$function$;

-- A manager giving a waiting rep a firm on the Reps page approves them.
create or replace function public.approve_on_manager_firm_assign()
returns trigger
language plpgsql security definer set search_path to 'public'
as $function$
begin
  if new.role = 'rep' and new.approved_at is null and new.rep_firm_id is not null
     and old.rep_firm_id is distinct from new.rep_firm_id
     and public.current_role_name() = 'manager' then
    new.approved_at := now();
    new.approved_by := auth.uid();
  end if;
  return new;
end;
$function$;
revoke execute on function public.approve_on_manager_firm_assign() from public, anon, authenticated;

create trigger profiles_approve_on_manager_assign
  before update of rep_firm_id on public.profiles
  for each row execute function public.approve_on_manager_firm_assign();
