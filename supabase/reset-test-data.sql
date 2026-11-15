-- ════════════════════════════════════════════════════════════════════
--  ⚠️  RESET ALL MONEY DATA — CANNOT BE UNDONE  ⚠️
--  Deletes every transaction, edit, cancellation, savings goal and the
--  settings history, and sets every balance to 0.
--  Keeps: users, children, allowance settings, the Friday schedule.
--  Use only to start fresh after testing.
--  Run in Supabase → SQL Editor. Supabase will ask you to confirm.
-- ════════════════════════════════════════════════════════════════════
begin;
  truncate table public.transaction_edits, public.transactions restart identity;
  truncate table public.savings_goals, public.settings_log restart identity;
  delete from public.allowance_runs;
  update public.parent_seen set seen_at = now();
  update public.balances set spending = 0, savings = 0, invest = 0;
commit;

select child_id, spending, savings, invest from public.balances order by child_id;
