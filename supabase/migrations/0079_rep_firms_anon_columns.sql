-- Signed-out visitors (the sign-up form) only need a firm's id, name and
-- territory. Since 0077 rep_firms also holds manager-only columns, so anon
-- now gets column-level SELECT on the public ones only (2026-12-04).

revoke select on public.rep_firms from anon;
grant select (id, name, territory, states, status) on public.rep_firms to anon;
