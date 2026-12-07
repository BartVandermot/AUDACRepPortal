-- 0088: a rep can only log, move or attach to activities of their own firm.
--
-- Found in the full check of 2026-12-07: the insert policy on activity_entries
-- checked who wrote the entry (created_by = me, approved) but not for which
-- firm, so a signed-in rep could post an activity on another firm's record.
-- The update policies had no WITH CHECK, so an entry could also be moved to
-- another firm. Attachments only checked that the uploader had a firm.
--
-- can_use_firm(): managers any firm, everyone else only their own firm.
-- CRM feeds, Quick log and imports write through the service role or
-- SECURITY DEFINER functions and are not affected.

alter policy activity_entries_insert_own on public.activity_entries
  with check (
    created_by = (select auth.uid())
    and public.can_use_firm(rep_firm_id)
    and exists (select 1 from public.profiles p
                 where p.id = (select auth.uid()) and p.is_active
                   and (p.role <> 'rep' or p.approved_at is not null)));

alter policy activity_entries_update_own on public.activity_entries
  using (created_by = (select auth.uid()))
  with check (created_by = (select auth.uid()) and public.can_use_firm(rep_firm_id));

alter policy activity_entries_update_firm_admin on public.activity_entries
  with check (exists (select 1 from public.profiles p
                       where p.id = (select auth.uid()) and p.is_rep_admin
                         and p.rep_firm_id = activity_entries.rep_firm_id));

-- An attachment must belong to an activity the uploader can see
-- (own entry, firm admin of that firm, or AUDAC staff; RLS of activity_entries applies).
alter policy activity_attachments_insert_own on public.activity_attachments
  with check (
    uploaded_by = (select auth.uid())
    and exists (select 1 from public.activity_entries e where e.id = activity_entry_id));

-- who_covers: only active, approved reps count (same rule as 0086).
create or replace function public.who_covers(p_firm uuid, p_state text, p_zip text)
returns jsonb language sql stable security definer set search_path = public
as $$
  select case when public.current_role_name() in ('manager', 'executive') or p_firm = public.my_rep_firm_id() then
    (select jsonb_build_object('area', ar.id, 'name', ar.name,
              'reps', coalesce((select jsonb_agg(coalesce(p.full_name, p.email) order by p.full_name)
                                  from public.rep_area_members m join public.profiles p on p.id = m.profile_id
                                 where m.area_id = ar.id and p.is_active and p.approved_at is not null), '[]'::jsonb))
       from public.rep_areas ar
      where ar.id = public.rep_area_for(p_firm, null, public.us_state_code_from_text(p_state), p_zip)
         or ar.id = public.rep_area_for(p_firm, null, upper(trim(p_state)), p_zip)
      limit 1)
  end;
$$;
