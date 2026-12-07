-- 0095: a project dealer linked to a company that was merged or deactivated
-- in Dynamics is linked again (2026-12-07). The nightly sync keeps such a
-- company with is_active = false instead of removing it, so 0093 only
-- repaired links to companies that were gone. Now an inactive one counts as
-- broken too: the dealer name is looked up again (the surviving company of a
-- merge usually has the same name); no clear match -> not linked, and the
-- manager picks it on the admin page. The installer Dynamics moved to the
-- surviving company itself is left alone (project-writeback only removes an
-- installer that is still the one the portal set, 0094).

create or replace function public.rep_projects_link_dealers(p_firm uuid)
returns integer language plpgsql security definer set search_path = public
as $$
declare n integer;
begin
  with todo as (
    select r.id, r.rep_firm_id, r.dealer_name, r.dealer_account_external_id as old_id
      from public.rep_projects r
     where (p_firm is null or r.rep_firm_id = p_firm)
       and (r.dealer_account_external_id is null
            or not exists (select 1 from public.crm_accounts a
                            where a.external_id = r.dealer_account_external_id and a.is_active))
       and (r.dealer_name is not null or r.dealer_account_external_id is not null)
  ), c as (
    select t.id, coalesce(
             (select x.external_id from public.crm_accounts x
               where t.old_id is not null and x.is_active
                 and x.external_id = public.crm_current_id('account', t.old_id)),
             public.rep_project_dealer_account(t.rep_firm_id, t.dealer_name)) as acc
      from todo t
  )
  update public.rep_projects r set dealer_account_external_id = c.acc
    from c where r.id = c.id and r.dealer_account_external_id is distinct from c.acc;
  get diagnostics n = row_count;
  return n;
end;
$$;
revoke all on function public.rep_projects_link_dealers(uuid) from public, anon, authenticated;
