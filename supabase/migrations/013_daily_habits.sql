-- Casa Yuffie update: daily habits (a walk, 10,000 steps, vitamins) as a person's check-in instead of weigh-ins.
-- Paste this whole file into Supabase: SQL Editor > New query > Run. Safe to run more than once.
--
-- - A profile with daily_habits on gets a Daily tab instead of Weigh-ins (and no weigh-in reminders).
-- - Each habit finished earns one random photo, and finishing all three in a day earns one more.

alter table public.profiles add column if not exists daily_habits boolean not null default false;

create table if not exists public.daily_habits (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null default auth.uid() references auth.users on delete cascade,
  profile_id uuid not null references public.profiles on delete cascade,
  date date not null,
  walk_minutes int not null default 0 check (walk_minutes between 0 and 1440),
  steps int not null default 0 check (steps between 0 and 200000),
  vitamins boolean not null default false,
  walk_at timestamptz,      -- set by the database when each goal is first met that day
  steps_at timestamptz,
  vitamins_at timestamptz,
  all_at timestamptz,
  created_at timestamptz not null default now(),
  unique (profile_id, date)
);
create index if not exists daily_habits_profile_date on public.daily_habits (profile_id, date desc);

alter table public.daily_habits enable row level security;
drop policy if exists "household only" on public.daily_habits;
create policy "household only" on public.daily_habits for all to authenticated
  using (owner = auth.uid()) with check (owner = auth.uid());
grant select, insert, update, delete on public.daily_habits to authenticated, service_role;

-- The database stamps when each goal was met, so the app can't fake a reward.
create or replace function public.stamp_daily_habits() returns trigger language plpgsql as $$
declare
  walk_was boolean := tg_op = 'UPDATE' and old.walk_minutes > 0;
  steps_was boolean := tg_op = 'UPDATE' and old.steps >= 10000;
  vit_was boolean := tg_op = 'UPDATE' and old.vitamins;
  all_was boolean := walk_was and steps_was and vit_was;
begin
  new.walk_at := case when new.walk_minutes > 0 then (case when walk_was then old.walk_at else now() end) end;
  new.steps_at := case when new.steps >= 10000 then (case when steps_was then old.steps_at else now() end) end;
  new.vitamins_at := case when new.vitamins then (case when vit_was then old.vitamins_at else now() end) end;
  new.all_at := case when new.walk_minutes > 0 and new.steps >= 10000 and new.vitamins
                     then (case when all_was then old.all_at else now() end) end;
  return new;
end $$;
drop trigger if exists daily_habits_stamp on public.daily_habits;
create trigger daily_habits_stamp before insert or update on public.daily_habits
  for each row execute function public.stamp_daily_habits();

-- Rewards: allow the habit kinds alongside weigh-ins, chores and bills.
alter table public.reward_claims drop constraint if exists reward_claims_kind_check;
alter table public.reward_claims add constraint reward_claims_kind_check
  check (kind in ('weigh_in', 'chore', 'bill', 'walk', 'steps', 'vitamins', 'habits_all'));

create or replace function public.grant_reward(kind text, event uuid) returns text
language plpgsql security definer set search_path = '' as $$
declare pick text; fresh boolean; claimed int;
begin
  fresh := case grant_reward.kind
    when 'weigh_in' then exists (select 1 from public.weigh_ins w where w.id = event and w.owner = auth.uid() and w.saved_at > now() - interval '10 minutes')
    when 'chore' then exists (select 1 from public.chores c where c.id = event and c.owner = auth.uid() and c.done and c.done_at > now() - interval '10 minutes')
    when 'bill' then exists (select 1 from public.bill_payments p where p.id = event and p.owner = auth.uid() and p.created_at > now() - interval '10 minutes')
    when 'walk' then exists (select 1 from public.daily_habits h where h.id = event and h.owner = auth.uid() and h.walk_at > now() - interval '10 minutes')
    when 'steps' then exists (select 1 from public.daily_habits h where h.id = event and h.owner = auth.uid() and h.steps_at > now() - interval '10 minutes')
    when 'vitamins' then exists (select 1 from public.daily_habits h where h.id = event and h.owner = auth.uid() and h.vitamins_at > now() - interval '10 minutes')
    when 'habits_all' then exists (select 1 from public.daily_habits h where h.id = event and h.owner = auth.uid() and h.all_at > now() - interval '10 minutes')
    else false end;
  if not fresh then return null; end if;

  insert into public.reward_claims (owner, kind, event_id) values (auth.uid(), grant_reward.kind, event)
    on conflict do nothing;
  get diagnostics claimed = row_count;
  if claimed = 0 then return null; end if;

  select o.name into pick from storage.objects o
    where o.bucket_id = 'photos' and (storage.foldername(o.name))[1] = auth.uid()::text and o.name not like '%/.%'
    order by random() limit 1;
  if pick is null then return null; end if;
  delete from public.reward_grants where owner = auth.uid() and expires_at < now();
  insert into public.reward_grants (owner, object_name, expires_at) values (auth.uid(), pick, now() + interval '2 minutes')
    on conflict (owner, object_name) do update set expires_at = excluded.expires_at;
  return pick;
end $$;

revoke execute on function public.grant_reward(text, uuid) from public, anon;
grant execute on function public.grant_reward(text, uuid) to authenticated;
