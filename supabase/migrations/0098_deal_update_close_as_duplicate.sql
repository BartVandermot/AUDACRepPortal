-- 0098: a manager can close a deal as a duplicate through the deal-update
-- path (project-writeback v11): Lost + close_as_duplicate -> Dynamics
-- LoseOpportunity with status Canceled, so it doesn't count as a lost deal.
-- First use: Melissa's manual "Rosemount Arena Project" (46f5daca…), a
-- duplicate of the AVL registration (Bart, option a, 2026-12-08).
alter table public.deal_status_updates add column if not exists close_as_duplicate boolean not null default false;
