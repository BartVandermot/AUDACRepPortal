-- 0090: match a CRM project's sales person to a rep regardless of spaces and
-- punctuation. Found in Bormann's first Zoho push (2026-12-07): Zoho sends
-- "Tim VonBargen", the portal has "Tim Von Bargen", so the project was not
-- tied to Tim and fell to the whole firm.

create or replace function public.rep_person_key(p text)
returns text language sql immutable set search_path = public
as $$ select nullif(regexp_replace(lower(coalesce(p, '')), '[^a-z0-9]', '', 'g'), '') $$;

create or replace function public.rep_project_owner(p_project uuid)
returns uuid language sql stable security definer set search_path = public
as $$
  select p.id from public.rep_projects r
    join public.profiles p on p.rep_firm_id = r.rep_firm_id and p.role = 'rep' and p.is_active
                          and p.approved_at is not null and not p.is_rep_admin
                          and (public.rep_person_key(p.full_name) = public.rep_person_key(r.sales_person)
                               or p.email = lower(trim(r.sales_person)))
   where r.id = p_project and public.rep_person_key(r.sales_person) is not null
   limit 1;
$$;
