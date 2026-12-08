-- Null-safe access checks (found in the full role check of 2026-12-08).
--
-- "if not (<role check>) then raise" lets a caller through when the check is
-- NULL instead of false: a signed-in user whose role or firm is unknown
-- (not approved yet, deactivated, no firm, no profile row). get_firm_areas
-- then returned any firm's reps (names, e-mails) and area set-up to a user who
-- had only just signed up. Each check below now treats "unknown" as "no".
-- Nothing changes for approved reps, admins, executives or managers.

do $$
declare
  fixes text[][] := array[
    ['public.get_firm_areas(uuid)',
     'if\s+v_firm\s+is\s+null\s+or\s+not\s+\(v_role\s+in\s+\(''manager'',\s*''executive''\)\s+or\s+v_firm\s*=\s*public\.my_rep_firm_id\(\)\)\s+then',
     'if v_firm is null or not coalesce(v_role in (''manager'', ''executive'') or v_firm = public.my_rep_firm_id(), false) then'],
    ['public.get_crossref()',
     'if\s+not\s+\(public\.current_role_name\(\)\s+in\s+\(''manager'',\s*''executive''\)\s+or\s+public\.my_rep_firm_id\(\)\s+is\s+not\s+null\)\s+then',
     'if not coalesce(public.current_role_name() in (''manager'', ''executive'') or public.my_rep_firm_id() is not null, false) then'],
    ['public.undo_activity_import(uuid)',
     'if\s+not\s+\(v_batch\.imported_by\s*=\s*auth\.uid\(\)\s+or\s+public\.current_role_name\(\)\s*=\s*''manager''\)\s+then',
     'if not coalesce(v_batch.imported_by = auth.uid() or public.current_role_name() = ''manager'', false) then'],
    ['public.merge_manual_crm_account(text,text)',
     'if\s+public\.current_role_name\(\)\s*<>\s*''manager''\s+then',
     'if public.current_role_name() is distinct from ''manager'' then'],
    ['public.merge_manual_crm_contact(text,text)',
     'if\s+public\.current_role_name\(\)\s*<>\s*''manager''\s+then',
     'if public.current_role_name() is distinct from ''manager'' then'],
    ['public.publish_crossref(text,text,jsonb)',
     'if\s+public\.current_role_name\(\)\s*<>\s*''manager''\s+then',
     'if public.current_role_name() is distinct from ''manager'' then'],
    ['public.set_current_crossref(text)',
     'if\s+public\.current_role_name\(\)\s*<>\s*''manager''\s+then',
     'if public.current_role_name() is distinct from ''manager'' then']
  ];
  i int;
  v_old text;
  v_new text;
begin
  for i in 1 .. array_length(fixes, 1) loop
    v_old := pg_get_functiondef(fixes[i][1]::regprocedure);
    v_new := regexp_replace(v_old, fixes[i][2], fixes[i][3]);
    if v_new = v_old then
      raise exception '0102: check not found in %', fixes[i][1];
    end if;
    execute v_new;
  end loop;
end $$;

-- Advisor: fixed search_path.
alter function public.deal_is_canceled(text, text) set search_path = public;
alter function public.crm_hidden_from_reps(text, text) set search_path = public;
alter function public.us_state_from_zip(text) set search_path = public;

-- Trigger functions can't be called through the API anyway; take away the grant.
revoke execute on function public.rep_projects_dealer_resend() from public, anon, authenticated;
revoke execute on function public.rep_projects_link_dealers_after_sync() from public, anon, authenticated;
