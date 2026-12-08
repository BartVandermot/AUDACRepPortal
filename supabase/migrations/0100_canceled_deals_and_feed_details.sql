-- 0100 (Bart, 2026-12-08)
-- 1. Canceled deals. The portal has no Canceled status: a Canceled
--    opportunity syncs as status Lost + stage Canceled (a duplicate, a test,
--    a project that fell away). Reps no longer see them under "Your deals" or
--    in get_deals, and they don't count as possible duplicates. The manager's
--    pages show them as Canceled instead of Lost (admin.html, dashboard.html).
-- 2. The feed's deal_update also takes "location" and "dealer" (0099 for the
--    API): filled in only where AUDAC has none; the dealer is matched to one
--    of the firm's companies by name (rep_project_dealer_account).

create or replace function public.deal_is_canceled(p_status text, p_stage text)
returns boolean language sql immutable as $$
  select coalesce(p_status, '') = 'Lost' and coalesce(p_stage, '') = 'Canceled';
$$;

-- get_my_deals, rep_feed_deals, get_deal_quality: the bodies of 0097/0099 with
-- the Canceled filter added (patched in place below, so nothing else changes).
do $$
declare v_def text;
begin
  v_def := pg_get_functiondef('public.get_my_deals()'::regprocedure);
  v_def := replace(v_def, $q$where p.rep_firm_id = public.my_rep_firm_id() and p.crm_id is not null$q$,
                          $q$where p.rep_firm_id = public.my_rep_firm_id() and p.crm_id is not null
     and not public.deal_is_canceled(p.status, p.stage)$q$);
  if v_def not like '%deal_is_canceled%' then raise exception 'get_my_deals: anchor not found'; end if;
  execute v_def;

  v_def := pg_get_functiondef('public.rep_feed_deals(uuid, integer)'::regprocedure);
  v_def := replace(v_def, $q$where p.rep_firm_id = p_firm and p.crm_id is not null$q$,
                          $q$where p.rep_firm_id = p_firm and p.crm_id is not null
     and not public.deal_is_canceled(p.status, p.stage)$q$);
  if v_def not like '%deal_is_canceled%' then raise exception 'rep_feed_deals: anchor not found'; end if;
  execute v_def;

  v_def := pg_get_functiondef('public.get_deal_quality()'::regprocedure);
  v_def := replace(v_def, $q$and not (a.status = 'Lost' and b.status = 'Lost')$q$,
                          $q$and not (a.status = 'Lost' and b.status = 'Lost')
         and not public.deal_is_canceled(a.status, a.stage) and not public.deal_is_canceled(b.status, b.stage)$q$);
  if v_def not like '%deal_is_canceled%' then raise exception 'get_deal_quality: anchor not found'; end if;
  execute v_def;
end $$;

-- ---------------------------------------------------------------- feed: deal update with details
create or replace function public.rep_feed_apply_deal_update(p_firm uuid, p_source text, p_label text, p_item jsonb)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare
  v_deal_id text := nullif(btrim(coalesce(p_item->>'deal_id', p_item->>'audac_deal_id', p_item->>'id')), '');
  v_raw text := lower(btrim(coalesce(p_item->>'status', p_item->>'stage', '')));
  v_loc text := nullif(left(btrim(coalesce(p_item->>'location', '')), 100), '');
  v_dealer_name text := nullif(btrim(coalesce(p_item->>'dealer', '')), '');
  v_status text;
  v_date date;
  v_note text := nullif(left(btrim(p_item->>'note'), 2000), '');
  v_email text := lower(nullif(btrim(p_item->>'rep_email'), ''));
  v_deal public.pipeline_entries;
  v_by uuid;
  v_id uuid;
  v_dealer public.crm_accounts;
  v_set_loc text;
  v_msgs text[] := '{}';
  v_details boolean := false;
begin
  if v_deal_id is null then return jsonb_build_object('result', 'rejected', 'message', 'Missing deal_id'); end if;
  if v_raw = '' and v_loc is null and v_dealer_name is null then
    return jsonb_build_object('result', 'rejected', 'message', 'Send a status (won, lost or open), a location or a dealer');
  end if;
  if v_raw <> '' then
    v_status := case when v_raw ~ 'won' then 'Won'
                     when v_raw ~ '(lost|dead|cancel)' then 'Lost'
                     when v_raw ~ '(open|moved|progress|pending|delay)' then 'Open' end;
    if v_status is null then return jsonb_build_object('result', 'rejected', 'message', 'status must be won, lost or open (moved)'); end if;
  end if;
  begin
    v_date := nullif(left(coalesce(p_item->>'close_date', p_item->>'date', p_item->>'expected_close_date', ''), 10), '')::date;
  exception when others then
    return jsonb_build_object('result', 'rejected', 'message', 'close_date must be YYYY-MM-DD');
  end;

  select * into v_deal from public.pipeline_entries where crm_id = v_deal_id and rep_firm_id = p_firm;
  if v_deal.id is null then return jsonb_build_object('result', 'rejected', 'message', 'Not one of your firm''s deals'); end if;

  if v_email is not null then
    select id into v_by from public.profiles where rep_firm_id = p_firm and lower(email) = v_email and is_active limit 1;
  end if;

  -- Location and dealer: only where AUDAC has none, only on open deals.
  if v_deal.status = 'Open' and (v_loc is not null or v_dealer_name is not null) then
    if v_loc is not null then
      if nullif(btrim(coalesce(v_deal.location, '')), '') is null then
        if length(v_loc) >= 3 then v_set_loc := v_loc; else v_msgs := v_msgs || 'location too short; not set'::text; end if;
      elsif lower(btrim(v_deal.location)) <> lower(v_loc) then
        v_msgs := v_msgs || 'AUDAC already has a location; not changed'::text;
      end if;
    end if;
    if v_dealer_name is not null then
      if v_deal.account_external_id is null or coalesce(v_deal.account_name, '') ilike 'dealer not specified%' then
        select * into v_dealer from public.crm_accounts
         where external_id = public.rep_project_dealer_account(p_firm, v_dealer_name) and rep_firm_id = p_firm and is_active;
        if v_dealer.external_id is null then
          v_msgs := v_msgs || format('dealer "%s" not found among your companies in the portal; not set', v_dealer_name);
        end if;
      elsif public.rep_project_dealer_account(p_firm, v_dealer_name) is distinct from v_deal.account_external_id then
        v_msgs := v_msgs || 'AUDAC already has a dealer; not changed'::text;
      end if;
    end if;
    if (v_set_loc is not null or v_dealer.external_id is not null)
       and not exists (select 1 from public.deal_status_updates d
                        where d.crm_id = v_deal_id and d.handled_at is null and d.proposed_close_date is null
                          and d.proposed_status = 'Open'
                          and d.proposed_location is not distinct from v_set_loc
                          and d.proposed_dealer_account is not distinct from v_dealer.external_id) then
      insert into public.deal_status_updates (crm_id, rep_firm_id, project_name, submitted_by, submitted_by_email,
                                              proposed_status, proposed_close_date, note, source,
                                              proposed_location, proposed_dealer_account, proposed_dealer_name)
      values (v_deal_id, p_firm, v_deal.project_name, v_by, coalesce(v_email, p_label), 'Open', null,
              case when v_status is null then v_note end, p_source, v_set_loc, v_dealer.external_id, v_dealer.name)
      returning id into v_id;
      update public.pipeline_entries
         set location = coalesce(nullif(btrim(coalesce(location, '')), ''), v_set_loc),
             account_external_id = coalesce(v_dealer.external_id, account_external_id),
             account_name = coalesce(v_dealer.name, account_name)
       where crm_id = v_deal_id and status = 'Open';
      v_details := true;
      select * into v_deal from public.pipeline_entries where crm_id = v_deal_id;
    end if;
  end if;

  if v_status is null then
    return jsonb_build_object('result', case when v_details then 'created' else 'unchanged' end)
      || case when v_id is not null then jsonb_build_object('update_id', v_id) else '{}'::jsonb end
      || case when cardinality(v_msgs) > 0 then jsonb_build_object('message', array_to_string(v_msgs, '; ')) else '{}'::jsonb end;
  end if;

  -- Won, lost or moved (as before).
  if v_status = 'Open' and v_date is null then
    if v_details then return jsonb_build_object('result', 'created', 'update_id', v_id); end if;
    return jsonb_build_object('result', 'rejected', 'message', 'A moved deal needs the new close_date');
  end if;
  if v_deal.status <> 'Open' then
    return jsonb_build_object('result', case when v_deal.status = v_status then 'unchanged' else 'rejected' end,
      'message', 'This deal is already ' || lower(v_deal.status) || ' at AUDAC');
  end if;
  if (v_status = 'Open' and v_deal.expected_close_date = v_date)
     or exists (select 1 from public.deal_status_updates d
                 where d.crm_id = v_deal_id and d.handled_at is null
                   and d.proposed_status = v_status and d.proposed_close_date is not distinct from v_date) then
    return jsonb_build_object('result', case when v_details then 'created' else 'unchanged' end)
      || case when v_id is not null then jsonb_build_object('update_id', v_id) else '{}'::jsonb end
      || case when cardinality(v_msgs) > 0 then jsonb_build_object('message', array_to_string(v_msgs, '; ')) else '{}'::jsonb end;
  end if;

  insert into public.deal_status_updates (crm_id, rep_firm_id, project_name, submitted_by, submitted_by_email, proposed_status, proposed_close_date, note, source)
  values (v_deal_id, p_firm, v_deal.project_name, v_by, coalesce(v_email, p_label), v_status, v_date, v_note, p_source)
  returning id into v_id;
  perform public.deal_update_portal_copy(v_deal_id, v_status, v_date);
  return jsonb_build_object('result', 'created', 'update_id', v_id)
    || case when cardinality(v_msgs) > 0 then jsonb_build_object('message', array_to_string(v_msgs, '; ')) else '{}'::jsonb end;
end;
$$;
revoke all on function public.rep_feed_apply_deal_update(uuid, text, text, jsonb) from public, anon, authenticated;
