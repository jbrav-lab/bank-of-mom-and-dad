-- ════════════════════════════════════════════════════════════════════
--  Migration 007 — phone notifications (Web Push)
--  Run once in Supabase → SQL Editor (after 006). Safe to re-run.
--
--  Who gets what
--  • Child:  money in or out of their account (expense, deposit, transfer,
--            balance fix, cancellation, edit), the Friday allowance, and
--            "🎯 goal reached". Anything a parent hid from the child is skipped.
--  • Parent: the OTHER parent recorded, edited or cancelled an entry.
--            (Automatic Friday deposits are not a parent action → no parent push.)
--
--  How it works
--  • Each phone that taps "🔔 הפעלת התראות" stores its push subscription in
--    push_subscriptions (via save_push_subscription).
--  • Triggers write the messages to the notifications outbox, at COMMIT time
--    (deferred), so a cancelled+hidden entry is already marked hidden.
--  • A trigger on the outbox calls the send-push Edge Function with pg_net.
--    The function only sends what is waiting in the outbox, so calling it
--    from outside does nothing harmful. Push keys never touch the database.
-- ════════════════════════════════════════════════════════════════════

create extension if not exists pg_net;

-- ── 1. Tables ───────────────────────────────────────────────────────
create table if not exists public.push_subscriptions (
  endpoint    text primary key,
  profile_id  uuid not null references public.profiles(id) on delete cascade,
  p256dh      text not null check (length(p256dh) between 20 and 200),
  auth        text not null check (length(auth) between 8 and 100),
  created_at  timestamptz not null default now()
);
create index if not exists push_subscriptions_profile on public.push_subscriptions (profile_id);

create table if not exists public.notifications (
  id          bigint generated always as identity primary key,
  profile_id  uuid not null references public.profiles(id) on delete cascade,
  title       text not null,
  body        text not null,
  created_at  timestamptz not null default now(),
  sent_at     timestamptz,
  result      text
);
create index if not exists notifications_pending on public.notifications (id) where sent_at is null;

-- Nobody reads or writes these from the app directly (only the RPCs below
-- and the Edge Function, which uses the service role).
revoke all on public.push_subscriptions, public.notifications from anon, authenticated, public;
alter table public.push_subscriptions enable row level security;
alter table public.notifications      enable row level security;

-- "Goal reached" is announced once per goal
alter table public.savings_goals add column if not exists reached_at timestamptz;

-- ── 2. Subscribe / unsubscribe (called by the app) ──────────────────
-- Only real browser push services are accepted (no arbitrary URLs).
create or replace function public.save_push_subscription(p_endpoint text, p_p256dh text, p_auth text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not exists (select 1 from profiles where id = auth.uid()) then
    raise exception 'אין הרשאה';
  end if;
  if p_endpoint is null or length(p_endpoint) > 1000 or p_endpoint !~
     '^https://(fcm\.googleapis\.com|updates\.push\.services\.mozilla\.com|web\.push\.apple\.com|[a-z0-9-]+\.notify\.windows\.com)/'
  then
    raise exception 'שירות ההתראות של הדפדפן לא נתמך';
  end if;
  -- The same phone may switch user: the subscription follows whoever is logged in.
  insert into push_subscriptions (endpoint, profile_id, p256dh, auth)
  values (p_endpoint, auth.uid(), p_p256dh, p_auth)
  on conflict (endpoint) do update
    set profile_id = auth.uid(), p256dh = excluded.p256dh, auth = excluded.auth, created_at = now();
end $$;

create or replace function public.delete_push_subscription(p_endpoint text) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from push_subscriptions where endpoint = p_endpoint and profile_id = auth.uid();
end $$;

-- ── 3. Outbox helpers ───────────────────────────────────────────────
-- Queue one message (only if that person has a phone signed up).
create or replace function public._notify(p_profile uuid, p_title text, p_body text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if p_profile is null or nullif(btrim(p_body), '') is null then return; end if;
  if not exists (select 1 from push_subscriptions where profile_id = p_profile) then return; end if;
  insert into notifications (profile_id, title, body) values (p_profile, left(p_title, 100), left(p_body, 400));
end $$;

-- "‎+12.50 ₪" (the invisible LRM keeps the sign on the left in Hebrew text)
create or replace function public._money(p numeric, p_signed boolean default true) returns text
language sql stable as $$
  select E'‎' || case when not p_signed then '' when p > 0 then '+' else '−' end
         || to_char(abs(p), 'FM999990.00') || ' ₪';
$$;

create or replace function public._acct(p text) returns text
language sql immutable as $$ select case when p = 'השקעה' then 'חסכון' else p end $$;

create or replace function public._balance_line(p_child text) returns text
language sql stable security definer set search_path = public as $$
  select format('💰 יתרה: %s (🛍️ %s · 🐷 %s)',
                _money(spending + savings + invest, false), _money(spending, false), _money(savings + invest, false))
  from balances where child_id = p_child;
$$;

-- 🎯 Tell the child once when savings reach the open goal.
create or replace function public._check_goal(p_child text) returns void
language plpgsql security definer set search_path = public as $$
declare g savings_goals; v_sav numeric; k uuid;
begin
  select * into g from savings_goals where child_id = p_child and closed_at is null and reached_at is null;
  if not found then return; end if;
  select savings + invest into v_sav from balances where child_id = p_child;
  if v_sav < g.target then return; end if;
  update savings_goals set reached_at = now() where id = g.id;
  for k in select id from profiles where role = 'child' and child_id = p_child loop
    perform _notify(k, '🎯 הגעת ליעד!',
      format('יש לך %s בחיסכון — מספיק בשביל %s (%s) 🎉', _money(v_sav, false), g.title, _money(g.target, false)));
  end loop;
end $$;

-- A goal set when the savings are already enough counts as reached (no push).
create or replace function public._goal_reached_on_insert() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if (select savings + invest from balances where child_id = new.child_id) >= new.target then
    new.reached_at := now();
  end if;
  return new;
end $$;
drop trigger if exists savings_goals_reached on public.savings_goals;
create trigger savings_goals_reached before insert on public.savings_goals
  for each row execute function public._goal_reached_on_insert();

-- ── 4. New entries → messages ───────────────────────────────────────
-- Runs at COMMIT, once per row; only the first row of each child in a DB
-- transaction does the work (rows of one action share created_at = now()),
-- so a transfer or a Friday allowance is ONE message, not two or three.
create or replace function public._tx_notify_do(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
declare
  t transactions; r record; c children; k uuid;
  all_lines text[] := '{}'; kid_lines text[] := '{}';
  net numeric := 0; kid_net numeric := 0;
  is_allowance boolean := false; is_cancel boolean := true; kid_cancel boolean := true;
  is_transfer boolean := true;
  note text; line text; title text; actor text;
begin
  select * into t from transactions where id = p_id;
  if exists (select 1 from transactions
             where child_id = t.child_id and created_at = t.created_at and id < t.id) then
    return;
  end if;
  select * into c from children where id = t.child_id;

  for r in select * from transactions
           where child_id = t.child_id and created_at = t.created_at order by id loop
    line := format('%s · %s %s', r.description, _acct(r.account), _money(r.amount));
    all_lines := all_lines || line;
    net := net + r.amount;
    is_allowance := is_allowance or r.type = 'דמי כיס';
    is_cancel := is_cancel and r.reverses_group is not null;
    is_transfer := is_transfer and r.type = 'העברה';
    note := coalesce(note, r.note);
    if not r.hidden_from_child and not _group_hidden(r.group_id) then
      kid_lines := kid_lines || line;
      kid_net := kid_net + r.amount;
      kid_cancel := kid_cancel and r.reverses_group is not null;
    end if;
  end loop;

  -- Child
  if cardinality(kid_lines) > 0 then
    title := case
      when is_allowance then '📅 דמי הכיס הגיעו!'
      when kid_cancel   then '↩️ פעולה בוטלה'
      when is_transfer  then '🔄 העברה בין החשבונות'
      when kid_net > 0  then '💰 נכנס כסף לחשבון'
      when kid_net < 0  then '🛒 יצא כסף מהחשבון'
      else '🔄 עדכון בחשבון' end;
    for k in select id from profiles where role = 'child' and child_id = t.child_id loop
      perform _notify(k, title,
        array_to_string(kid_lines, E'\n')
        || case when note is not null then E'\n📝 ' || note else '' end
        || E'\n' || coalesce(_balance_line(t.child_id), ''));
    end loop;
  end if;

  -- The other parent(s) — only for entries a parent made
  if t.entered_by is not null and not t.auto then
    select display_name into actor from profiles where id = t.entered_by;
    for k in select id from profiles where role = 'admin' and id <> t.entered_by loop
      perform _notify(k,
        format('🔔 %s · %s %s%s', actor, c.avatar, c.name, case when is_cancel then ' · ביטול' else '' end),
        array_to_string(all_lines, E'\n')
        || case when note is not null then E'\n📝 ' || note else '' end);
    end loop;
  end if;

  perform _check_goal(t.child_id);
end $$;

-- A notification problem must never block saving money: errors become warnings.
create or replace function public._tx_notify() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  begin
    perform _tx_notify_do(new.id);
  exception when others then
    raise warning 'push notification skipped: %', sqlerrm;
  end;
  return null;
end $$;

drop trigger if exists transactions_notify on public.transactions;
create constraint trigger transactions_notify after insert on public.transactions
  deferrable initially deferred
  for each row execute function public._tx_notify();

-- ── 5. Edits → messages ─────────────────────────────────────────────
create or replace function public._edit_notify_do(e transaction_edits) returns void
language plpgsql security definer set search_path = public as $$
declare t transactions; c children; k uuid; actor text; body text; ch text[] := '{}';
begin
  select * into t from transactions where id = e.tx_id;
  select * into c from children where id = t.child_id;
  select display_name into actor from profiles where id = e.edited_by;

  if e.prev_amount <> e.amount then
    ch := ch || format('סכום: %s ← %s', _money(e.prev_amount), _money(e.amount)); end if;
  if _acct(e.prev_account) <> _acct(e.account) then
    ch := ch || format('חשבון: %s ← %s', _acct(e.prev_account), _acct(e.account)); end if;
  if e.prev_type <> e.type then
    ch := ch || format('סוג: %s ← %s', e.prev_type, e.type); end if;
  if e.prev_description <> e.description then
    ch := ch || format('תיאור: %s ← %s', e.prev_description, e.description); end if;
  body := e.description || E'\n' || array_to_string(ch, E'\n')
          || case when e.note is not null then E'\n📝 ' || e.note else '' end;

  if not t.hidden_from_child and not _group_hidden(t.group_id) then
    for k in select id from profiles where role = 'child' and child_id = t.child_id loop
      perform _notify(k, '✏️ פעולה עודכנה', body || E'\n' || coalesce(_balance_line(t.child_id), ''));
    end loop;
  end if;

  for k in select id from profiles where role = 'admin' and id <> e.edited_by loop
    perform _notify(k, format('✏️ %s ערך/ה · %s %s', actor, c.avatar, c.name), body);
  end loop;

  perform _check_goal(t.child_id);
end $$;

create or replace function public._edit_notify() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  begin
    perform _edit_notify_do(new);
  exception when others then
    raise warning 'push notification skipped: %', sqlerrm;
  end;
  return null;
end $$;

drop trigger if exists transaction_edits_notify on public.transaction_edits;
create constraint trigger transaction_edits_notify after insert on public.transaction_edits
  deferrable initially deferred
  for each row execute function public._edit_notify();

-- ── 6. Outbox → Edge Function ───────────────────────────────────────
-- pg_net sends the request only after the transaction commits.
create or replace function public._kick_sender() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  begin
    perform net.http_post(
      url := 'https://tpnfzwkywipiclxozimb.supabase.co/functions/v1/send-push',
      body := '{}'::jsonb,
      headers := '{"Content-Type": "application/json"}'::jsonb,
      timeout_milliseconds := 15000);
  exception when others then
    raise warning 'push sender not called: %', sqlerrm;
  end;
  return null;
end $$;

drop trigger if exists notifications_kick on public.notifications;
create trigger notifications_kick after insert on public.notifications
  for each statement execute function public._kick_sender();

-- Called by the Edge Function (service role only): take what is waiting.
-- Messages older than an hour are dropped instead of arriving late.
create or replace function public.claim_notifications()
returns table (id bigint, profile_id uuid, title text, body text)
language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
begin
  delete from notifications n where n.created_at < now() - interval '30 days';
  update notifications n set sent_at = now(), result = 'expired'
   where n.sent_at is null and n.created_at < now() - interval '1 hour';
  return query
    update notifications n set sent_at = now()
     where n.id in (select x.id from notifications x
                    where x.sent_at is null order by x.id limit 100
                    for update skip locked)
    returning n.id, n.profile_id, n.title, n.body;
end $$;

-- ── Function privileges ─────────────────────────────────────────────
revoke execute on function
  public._notify(uuid, text, text), public._money(numeric, boolean), public._acct(text),
  public._balance_line(text), public._check_goal(text), public._goal_reached_on_insert(),
  public._tx_notify(), public._edit_notify(), public._kick_sender(),
  public._tx_notify_do(bigint), public._edit_notify_do(public.transaction_edits),
  public.claim_notifications()
from public, anon, authenticated;
grant execute on function public.claim_notifications() to service_role;

revoke execute on function
  public.save_push_subscription(text, text, text), public.delete_push_subscription(text)
from public, anon;
grant execute on function
  public.save_push_subscription(text, text, text), public.delete_push_subscription(text)
to authenticated;

-- Check: should list 4 triggers
select tgname from pg_trigger
where tgname in ('transactions_notify', 'transaction_edits_notify', 'notifications_kick', 'savings_goals_reached')
order by tgname;
