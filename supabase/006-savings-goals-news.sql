-- ════════════════════════════════════════════════════════════════════
--  Migration 006
--  • השקעה is merged into חסכון (balances moved with a logged transfer).
--  • Weekly interest: each child has a monthly interest amount (default 5 ₪),
--    paid weekly with the Friday allowance (monthly × 12 ÷ 52).
--  • savings_breakdown: how the savings were built (allowance / interest / other).
--  • Savings goals (child or parent can set them).
--  • "What's new" for parents: what the other parent recorded since last visit.
--  Run once in Supabase → SQL Editor (after 005). Safe to re-run.
-- ════════════════════════════════════════════════════════════════════

-- ── 1. Monthly interest per child; allowance moves to two accounts ──
alter table public.allowance add column if not exists interest_monthly numeric(10,2) not null default 5;
alter table public.allowance drop constraint if exists allowance_interest_check;
alter table public.allowance add constraint allowance_interest_check check (interest_monthly between 0 and 100);
update public.allowance set savings = least(savings + invest, 1000), invest = 0 where invest <> 0;

-- No new money may go into the retired השקעה account
create or replace function public._apply(
  p_group uuid, p_child text, p_account text, p_delta numeric,
  p_type text, p_desc text, p_reverses uuid default null, p_auto boolean default false
) returns void
language plpgsql security definer set search_path = public as $$
declare v_cur numeric;
begin
  if not p_auto and auth.uid() is null then raise exception 'אין הרשאה'; end if;
  if p_account = 'השקעה' and p_delta > 0 then raise exception 'חשבון ההשקעה אוחד לחסכון'; end if;

  select case p_account when 'בזבוזים' then spending
                        when 'חסכון'   then savings
                        when 'השקעה'   then invest end
    into v_cur
    from balances where child_id = p_child for update;

  if not found then raise exception 'ילד/ה לא נמצא/ה'; end if;
  if v_cur is null then raise exception 'חשבון לא תקין'; end if;
  if v_cur + p_delta < 0 then raise exception 'אין מספיק כסף ב%', p_account; end if;

  update balances set
    spending = spending + case when p_account = 'בזבוזים' then p_delta else 0 end,
    savings  = savings  + case when p_account = 'חסכון'   then p_delta else 0 end,
    invest   = invest   + case when p_account = 'השקעה'   then p_delta else 0 end
  where child_id = p_child;

  insert into transactions (group_id, child_id, account, amount, type, description, entered_by, reverses_group, auto)
  values (p_group, p_child, p_account, p_delta, p_type, left(p_desc, 120),
          case when p_auto then null else auth.uid() end, p_reverses, p_auto);
end $$;

-- ── 2. Move existing השקעה balances into חסכון (logged as a transfer) ─
do $$
declare b record; g uuid;
begin
  for b in select child_id, invest from public.balances where invest > 0 loop
    g := gen_random_uuid();
    perform public._apply(g, b.child_id, 'השקעה', -b.invest, 'העברה', '🔄 איחוד השקעה לחסכון', null, true);
    perform public._apply(g, b.child_id, 'חסכון',  b.invest, 'העברה', '🔄 איחוד השקעה לחסכון', null, true);
  end loop;
end $$;

-- ── 3. Allowance payment: spending + savings + weekly interest ──────
create or replace function public._pay_allowance(p_child text, p_auto boolean) returns boolean
language plpgsql security definer set search_path = public as $$
declare a allowance; wk numeric; paid boolean := false;
        d text := case when p_auto then '📅 דמי כיס שבועיים (אוטומטי)' else '📅 דמי כיס שבועיים' end;
begin
  insert into allowance (child_id) values (p_child) on conflict (child_id) do nothing;
  select * into a from allowance where child_id = p_child;
  wk := round(a.interest_monthly * 12 / 52, 2);
  if a.spending > 0 then perform _apply(gen_random_uuid(), p_child, 'בזבוזים', a.spending, 'דמי כיס', d, null, p_auto); paid := true; end if;
  if a.savings  > 0 then perform _apply(gen_random_uuid(), p_child, 'חסכון',   a.savings,  'דמי כיס', d, null, p_auto); paid := true; end if;
  if wk > 0 then
    perform _apply(gen_random_uuid(), p_child, 'חסכון', wk, 'ריבית', '📈 ריבית שבועית על החיסכון', null, p_auto);
    paid := true;
  end if;
  return paid;
end $$;

-- 📈 One-off interest now goes to חסכון
create or replace function public.add_interest(
  p_child text, p_amount numeric, p_note text
) returns int
language plpgsql security definer set search_path = public as $$
declare c text; n int := 0; v numeric := _amt(p_amount);
        d text := '📈 ' || coalesce(nullif(_txt(p_note), ''), 'ריבית');
begin
  perform _require_admin();
  for c in select * from _targets(p_child) loop
    perform _apply(gen_random_uuid(), c, 'חסכון', v, 'ריבית', d);
    n := n + 1;
  end loop;
  if n = 0 then raise exception 'ילד/ה לא נמצא/ה'; end if;
  return n;
end $$;

-- ✏️ Allowance settings: spending, savings, monthly interest, auto on/off
drop function if exists public.set_allowance(text, numeric, numeric, numeric, boolean);
create function public.set_allowance(
  p_child text, p_spending numeric, p_savings numeric, p_interest_monthly numeric, p_auto_active boolean
) returns void
language plpgsql security definer set search_path = public as $$
declare c text; n int := 0; nm text;
begin
  perform _require_admin();
  if p_spending is null or p_savings is null or least(p_spending, p_savings) < 0 or greatest(p_spending, p_savings) > 1000 then
    raise exception 'סכום לא תקין (0 – 1,000)';
  end if;
  if p_interest_monthly is null or p_interest_monthly < 0 or p_interest_monthly > 100 then
    raise exception 'ריבית חודשית לא תקינה (0 – 100)';
  end if;
  for c in select * from _targets(p_child) loop
    insert into allowance (child_id, spending, savings, invest, interest_monthly, auto_active, updated_at, updated_by)
    values (c, round(p_spending, 2), round(p_savings, 2), 0, round(p_interest_monthly, 2), coalesce(p_auto_active, true), now(), auth.uid())
    on conflict (child_id) do update set
      spending = excluded.spending, savings = excluded.savings, invest = 0,
      interest_monthly = excluded.interest_monthly, auto_active = excluded.auto_active,
      updated_at = now(), updated_by = auth.uid();
    select name into nm from children where id = c;
    insert into settings_log (entered_by, action, details) values (auth.uid(), 'שינוי דמי כיס',
      format('%s: בזבוזים %s · חסכון %s · ריבית חודשית %s · אוטומטי %s', nm,
             round(p_spending, 2), round(p_savings, 2), round(p_interest_monthly, 2),
             case when coalesce(p_auto_active, true) then 'פעיל' else 'כבוי' end));
    n := n + 1;
  end loop;
  if n = 0 then raise exception 'ילד/ה לא נמצא/ה'; end if;
end $$;

-- Edits may only use the two remaining accounts
create or replace function public.edit_entry(
  p_tx bigint, p_account text, p_amount numeric, p_type text, p_desc text, p_note text default null
) returns void
language plpgsql security definer set search_path = public as $$
declare c record; v_amt numeric;
        v_type text := _txt(p_type, 40); v_desc text := _txt(p_desc, 120);
        v_note text := nullif(_txt(p_note, 200), '');
begin
  perform _require_admin();
  select * into c from transactions_current where id = p_tx;
  if not found then raise exception 'פעולה לא נמצאה'; end if;
  perform pg_advisory_xact_lock(hashtext(c.group_id::text));

  if c.reverses_group is not null then raise exception 'אי אפשר לערוך ביטול'; end if;
  if c.type = 'העברה' then raise exception 'אי אפשר לערוך העברה — בטלו אותה ובצעו מחדש'; end if;
  if exists (select 1 from transactions where reverses_group = c.group_id) then
    raise exception 'הפעולה בוטלה ולכן אי אפשר לערוך אותה';
  end if;
  if p_account is null or p_account not in ('בזבוזים', 'חסכון') then raise exception 'חשבון לא תקין'; end if;
  if v_type = '' then raise exception 'חובה לבחור סוג'; end if;
  if v_desc = '' then raise exception 'חובה להזין תיאור'; end if;

  v_amt := _amt(p_amount) * sign(c.amount);
  if v_amt = c.amount and p_account = c.account and v_type = c.type and v_desc = c.description then
    raise exception 'לא השתנה דבר';
  end if;

  if p_account = c.account then
    perform _move(c.child_id, c.account, v_amt - c.amount);
  elsif v_amt > 0 then
    perform _move(c.child_id, p_account, v_amt);
    perform _move(c.child_id, c.account, -c.amount);
  else
    perform _move(c.child_id, c.account, -c.amount);
    perform _move(c.child_id, p_account, v_amt);
  end if;

  insert into transaction_edits (tx_id, edited_by, prev_account, prev_amount, prev_type, prev_description,
                                 account, amount, type, description, note)
  values (p_tx, auth.uid(), c.account, c.amount, c.type, c.description,
          p_account, v_amt, v_type, v_desc, v_note);
end $$;

-- ── 4. How the savings were built ───────────────────────────────────
-- Excludes cancelled entries + their cancellations, and transfers that
-- only moved money inside savings (the השקעה→חסכון merge).
drop view if exists public.savings_breakdown;
create view public.savings_breakdown with (security_invoker = true) as
select t.child_id,
  coalesce(sum(t.amount) filter (where t.type = 'דמי כיס'), 0)                                  as allowance,
  coalesce(sum(t.amount) filter (where t.type = 'ריבית'), 0)                                     as interest,
  coalesce(sum(t.amount) filter (where t.type not in ('דמי כיס', 'ריבית') and t.amount > 0), 0)  as other_in,
  coalesce(-sum(t.amount) filter (where t.type not in ('דמי כיס', 'ריבית') and t.amount < 0), 0) as taken_out
from public.transactions_current t
where t.account in ('חסכון', 'השקעה')
  and t.reverses_group is null
  and not exists (select 1 from public.transactions r where r.reverses_group = t.group_id)
  and not (t.type = 'העברה' and exists (
        select 1 from public.transactions_current o
        where o.group_id = t.group_id and o.id <> t.id and o.account in ('חסכון', 'השקעה')))
group by t.child_id;
revoke all on public.savings_breakdown from anon, authenticated, public;
grant select on public.savings_breakdown to authenticated;

-- ── 5. Savings goals ────────────────────────────────────────────────
create table if not exists public.savings_goals (
  id          bigint generated always as identity primary key,
  child_id    text not null references public.children(id) on delete cascade,
  target      numeric(10,2) not null check (target between 1 and 99999),
  title       text not null check (length(title) between 1 and 60),
  created_by  uuid not null references public.profiles(id),
  created_at  timestamptz not null default now(),
  closed_at   timestamptz
);
create unique index if not exists savings_goals_one_open on public.savings_goals (child_id) where closed_at is null;

revoke all on public.savings_goals from anon, authenticated, public;
grant select on public.savings_goals to authenticated;
alter table public.savings_goals enable row level security;
drop policy if exists savings_goals_read on public.savings_goals;
create policy savings_goals_read on public.savings_goals for select to authenticated
  using (public.is_admin() or child_id = public.my_child_id());

-- settings_log rows can now come from a child too (goals)
create or replace function public._may_manage(p_child text) returns boolean
language sql stable security definer set search_path = public as $$
  select is_admin() or (p_child is not null and p_child = my_child_id());
$$;

create or replace function public.set_goal(p_child text, p_target numeric, p_title text) returns void
language plpgsql security definer set search_path = public as $$
declare v_title text := _txt(p_title, 60); v_name text;
begin
  if not _may_manage(p_child) then raise exception 'אין הרשאה'; end if;
  if v_title = '' then raise exception 'כתבו בשביל מה חוסכים'; end if;
  if p_target is null or p_target < 1 or p_target > 99999 then raise exception 'סכום יעד לא תקין (1 – 99,999)'; end if;
  update savings_goals set closed_at = now() where child_id = p_child and closed_at is null;
  insert into savings_goals (child_id, target, title, created_by) values (p_child, round(p_target, 2), v_title, auth.uid());
  select name into v_name from children where id = p_child;
  insert into settings_log (entered_by, action, details)
  values (auth.uid(), 'יעד חיסכון', format('%s: %s — %s ₪', v_name, v_title, round(p_target, 2)));
end $$;

create or replace function public.clear_goal(p_child text) returns void
language plpgsql security definer set search_path = public as $$
declare v_name text;
begin
  if not _may_manage(p_child) then raise exception 'אין הרשאה'; end if;
  update savings_goals set closed_at = now() where child_id = p_child and closed_at is null;
  select name into v_name from children where id = p_child;
  insert into settings_log (entered_by, action, details) values (auth.uid(), 'יעד חיסכון', v_name || ': היעד הוסר');
end $$;

-- ── 6. "What's new" for parents ─────────────────────────────────────
create table if not exists public.parent_seen (
  profile_id uuid primary key references public.profiles(id) on delete cascade,
  seen_at    timestamptz not null default now()
);
revoke all on public.parent_seen from anon, authenticated, public;
grant select on public.parent_seen to authenticated;
alter table public.parent_seen enable row level security;
drop policy if exists parent_seen_read on public.parent_seen;
create policy parent_seen_read on public.parent_seen for select to authenticated using (profile_id = auth.uid());

-- Returns when I last looked (creates the row the first time).
create or replace function public.my_seen_at() returns timestamptz
language plpgsql security definer set search_path = public as $$
declare v timestamptz;
begin
  perform _require_admin();
  insert into parent_seen (profile_id) values (auth.uid()) on conflict (profile_id) do nothing;
  select seen_at into v from parent_seen where profile_id = auth.uid();
  return v;
end $$;

create or replace function public.mark_seen() returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _require_admin();
  insert into parent_seen (profile_id, seen_at) values (auth.uid(), now())
  on conflict (profile_id) do update set seen_at = now();
end $$;

-- ── Function privileges ─────────────────────────────────────────────
revoke execute on function public._may_manage(text) from public, anon, authenticated;
revoke execute on function public._pay_allowance(text, boolean) from public, anon, authenticated;
revoke execute on function public._apply(uuid, text, text, numeric, text, text, uuid, boolean) from public, anon, authenticated;
grant execute on function
  public.set_allowance(text, numeric, numeric, numeric, boolean),
  public.add_interest(text, numeric, text),
  public.edit_entry(bigint, text, numeric, text, text, text),
  public.set_goal(text, numeric, text),
  public.clear_goal(text),
  public.my_seen_at(),
  public.mark_seen()
to authenticated;
revoke execute on function
  public.set_allowance(text, numeric, numeric, numeric, boolean),
  public.set_goal(text, numeric, text), public.clear_goal(text),
  public.my_seen_at(), public.mark_seen()
from public, anon;

-- Check: every child's השקעה should now be 0
select child_id, spending, savings, invest from public.balances order by child_id;
