-- Home "Needs your attention" only nags about firms that need a nudge
-- (2026-12-04):
--   invited_at          when the firm got its personal Rep Portal intro mail;
--                       a firm invited less than two weeks ago isn't chased yet.
--   portal_hold_reason  set = left out of the adoption nudges on purpose
--                       (e.g. a firm on hold or one that resigned).
-- Neither column changes territories, routing or sign-up. The values per
-- firm are data, set in the database, not in this file.

alter table public.rep_firms add column if not exists invited_at date;
alter table public.rep_firms add column if not exists portal_hold_reason text;
