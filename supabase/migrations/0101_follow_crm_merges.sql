-- Follow Dynamics merges: when a synced account/contact turns inactive because it
-- was merged into another record, re-point every portal reference to the master.
alter table public.crm_accounts add column if not exists merged_into text;
alter table public.crm_accounts add column if not exists merge_checked_at timestamptz;
alter table public.crm_contacts add column if not exists merged_into text;
alter table public.crm_contacts add column if not exists merge_checked_at timestamptz;

-- Called by dataverse-sync (service role) for each inactive record it checked.
-- p_master null = not a merge (deactivated/deleted/out of territory): only mark it checked.
-- Returns 'relinked', 'master_missing' (merge noted, master not in the portal yet:
-- retried next run) or 'checked'.
create or replace function public.apply_crm_merge(p_kind text, p_old text, p_master text)
returns text
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  if p_kind not in ('account', 'contact') or p_old is null then
    raise exception 'apply_crm_merge: bad arguments';
  end if;

  if p_master is null or p_master = p_old then
    if p_kind = 'account' then
      update public.crm_accounts set merge_checked_at = now() where external_id = p_old;
    else
      update public.crm_contacts set merge_checked_at = now() where external_id = p_old;
    end if;
    return 'checked';
  end if;

  if p_kind = 'account' then
    if not exists (select 1 from public.crm_accounts where external_id = p_master and is_active) then
      update public.crm_accounts set merged_into = p_master where external_id = p_old;
      return 'master_missing';
    end if;
    perform public.relink_crm_account_refs(p_old, p_master);
    update public.crm_accounts set merged_into = p_master, merge_checked_at = now() where external_id = p_old;
  else
    if not exists (select 1 from public.crm_contacts where external_id = p_master and is_active) then
      update public.crm_contacts set merged_into = p_master where external_id = p_old;
      return 'master_missing';
    end if;
    perform public.relink_crm_contact_refs(p_old, p_master);
    update public.crm_contacts set merged_into = p_master, merge_checked_at = now() where external_id = p_old;
  end if;
  return 'relinked';
end;
$$;

revoke all on function public.apply_crm_merge(text, text, text) from public, anon, authenticated;
grant execute on function public.apply_crm_merge(text, text, text) to service_role;

-- A record that becomes active again (un-merged / reactivated) gets checked anew next time.
create or replace function public.crm_reset_merge_check()
returns trigger
language plpgsql
set search_path to 'public'
as $$
begin
  if new.is_active and not old.is_active then
    new.merge_checked_at := null;
    new.merged_into := null;
  end if;
  return new;
end;
$$;

drop trigger if exists crm_accounts_reset_merge_check on public.crm_accounts;
create trigger crm_accounts_reset_merge_check before update of is_active on public.crm_accounts
  for each row execute function public.crm_reset_merge_check();
drop trigger if exists crm_contacts_reset_merge_check on public.crm_contacts;
create trigger crm_contacts_reset_merge_check before update of is_active on public.crm_contacts
  for each row execute function public.crm_reset_merge_check();
