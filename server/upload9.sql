-- upload 9 (app 4.0): shared lists for the browse page, player counts agreed by users, colour votes, founder settings
-- 1) lists refreshed by the server itself when someone opens the app and they are old ('h:...' keys); extra facts live in data
alter table public.game_lists add column if not exists data jsonb not null default '{}';

-- 2) how many people can play a game: everyone writes one number, the most agreed one is shown (tie: the bigger), never who wrote it
create table if not exists public.game_players (
  game bigint not null, user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  n int not null check (n between 1 and 1000), at timestamptz not null default now(), primary key (game, user_id));
alter table public.game_players enable row level security;
revoke all on public.game_players from anon, authenticated;
create or replace function public.set_players(gid bigint, num int) returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or gid is null then return; end if;
  if coalesce(num, 0) < 1 then delete from game_players where game = gid and user_id = auth.uid();
  else insert into game_players (game, user_id, n) values (gid, auth.uid(), least(num, 1000)) on conflict (game, user_id) do update set n = excluded.n, at = now(); end if;
end $$;
create or replace function public.players_all() returns table (g bigint, n int, c int) language sql stable security definer set search_path = public as $$
  select distinct on (x.game) x.game, x.n, x.c from (select p.game, p.n, count(*)::int c from game_players p group by 1, 2) x where auth.uid() is not null order by x.game, x.c desc, x.n desc;
$$;
-- numbers people typed before today
insert into public.game_players (game, user_id, n)
  select (e.v->>'rawg')::bigint, l.user_id, least((e.v->>'maxP')::int, 1000) from public.libraries l, jsonb_each(l.data->'games') e(k, v)
  where coalesce(e.v->>'d', '0') = '0' and e.v->>'rawg' ~ '^\d{1,12}$' and e.v->>'maxP' ~ '^\d{1,4}$' and (e.v->>'maxP')::int > 0 on conflict do nothing;

-- 3) colours: likes, dislikes and the colour in use; only totals can be read, and only by the founder
create table if not exists public.theme_votes (
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  theme text not null check (length(theme) between 1 and 24), v smallint not null check (v in (-1, 1)), primary key (user_id, theme));
create table if not exists public.theme_use (
  user_id uuid primary key default auth.uid() references auth.users(id) on delete cascade, theme text not null check (length(theme) between 1 and 24), at timestamptz not null default now());
alter table public.theme_votes enable row level security;
alter table public.theme_use enable row level security;
revoke all on public.theme_votes, public.theme_use from anon, authenticated;
create or replace function public.vote_theme(t text, val int) returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return; end if;
  if val not in (-1, 1) then delete from theme_votes where user_id = auth.uid() and theme = t;
  else insert into theme_votes (user_id, theme, v) values (auth.uid(), t, val) on conflict (user_id, theme) do update set v = excluded.v; end if;
end $$;
create or replace function public.use_theme(t text) returns void language sql security definer set search_path = public as $$
  insert into theme_use (user_id, theme) select auth.uid(), t where auth.uid() is not null on conflict (user_id) do update set theme = excluded.theme, at = now();
$$;
create or replace function public.theme_stats() returns table (theme text, likes int, dislikes int, uses int) language sql stable security definer set search_path = public as $$
  select t.theme, (select count(*)::int from theme_votes v where v.theme = t.theme and v.v = 1), (select count(*)::int from theme_votes v where v.theme = t.theme and v.v = -1), (select count(*)::int from theme_use u where u.theme = t.theme)
  from (select v.theme from theme_votes v union select u.theme from theme_use u) t where is_mod();
$$;

-- 4) settings that count for everyone, changed by the founder alone
create table if not exists public.app_config (key text primary key check (length(key) <= 40), val jsonb not null, at timestamptz not null default now());
alter table public.app_config enable row level security;
drop policy if exists "config read" on public.app_config;
create policy "config read" on public.app_config for select to anon, authenticated using (true);
revoke all on public.app_config from anon, authenticated;
grant select on public.app_config to anon, authenticated;
create or replace function public.set_app(k text, v jsonb) returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not is_mod() or k not in ('star', 'rank', 'themes') or length(v::text) > 2000 then return false; end if;
  insert into app_config (key, val) values (k, v) on conflict (key) do update set val = excluded.val, at = now(); return true;
end $$;

grant all on public.game_players, public.theme_votes, public.theme_use, public.app_config to service_role;
revoke all on function public.set_players(bigint, int), public.players_all(), public.vote_theme(text, int), public.use_theme(text), public.theme_stats(), public.set_app(text, jsonb) from public, anon;
grant execute on function public.set_players(bigint, int), public.players_all(), public.vote_theme(text, int), public.use_theme(text), public.theme_stats(), public.set_app(text, jsonb) to authenticated;
select (select count(*) from public.game_players) players, (select count(*) from pg_policies where tablename = 'app_config') rules, (select count(*) from pg_proc where proname in ('set_players', 'players_all', 'vote_theme', 'use_theme', 'theme_stats', 'set_app')) funcs;
