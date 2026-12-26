-- upload 12 (app 4.3): platforms on the profile, visitors without an account, numbers of the cover settings
-- 1) platforms somebody plays on: everybody sees the icons, the account names have their own setting (friends unless changed)
alter table public.profiles add column if not exists plays jsonb not null default '[]';
alter table public.profiles drop constraint if exists profiles_plays_check;
alter table public.profiles add constraint profiles_plays_check check (jsonb_typeof(plays) = 'array' and length(plays::text) < 60 and plays <@ '["ps", "xb", "ns", "pc", "mb"]'::jsonb);
grant select (plays), update (plays) on public.profiles to authenticated;
create table if not exists public.play_names (user_id uuid primary key default auth.uid() references auth.users(id) on delete cascade, names jsonb not null default '{}', see text not null default 'friends' check (see in ('me', 'friends', 'all')),
  check (jsonb_typeof(names) = 'object' and length(names::text) < 400));
alter table public.play_names enable row level security;
drop policy if exists "play names read" on public.play_names;
create policy "play names read" on public.play_names for select to authenticated using (user_id = auth.uid() or see = 'all' or (see = 'friends' and is_friend(user_id)));
drop policy if exists "play names add" on public.play_names;
create policy "play names add" on public.play_names for insert to authenticated with check (user_id = auth.uid());
drop policy if exists "play names edit" on public.play_names;
create policy "play names edit" on public.play_names for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
revoke all on public.play_names from anon, authenticated;
grant select, insert, update on public.play_names to authenticated;
grant all on public.play_names to service_role;

-- 2) how many accounts chose each cover shape and switched each mark off. numbers only, for the founder
create or replace function public.card_stats() returns jsonb language sql stable security definer set search_path = public as $$
  with p as (select coalesce(data->'prefs'->>'cardS', '3') s, case when jsonb_typeof(data->'prefs'->'cardOff') = 'array' then data->'prefs'->'cardOff' else '[]' end o from libraries)
  select case when is_mod() then jsonb_build_object('n', (select count(*) from p), 's', (select jsonb_object_agg(s, c) from (select s, count(*) c from p group by s) x),
    'off', (select coalesce(jsonb_object_agg(k, c), '{}') from (select e.k, count(*) c from p, jsonb_array_elements_text(p.o) e(k) group by e.k) y)) end;
$$;

-- 3) visitors (no account): they read the catalog and what people chose to show to everybody. they write nothing on the server
create or replace function public.may_see(who uuid, k text) returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(who = auth.uid(), false) or exists (select 1 from profiles p, lateral (select coalesce(p.show->>k, case when k in ('rate', 'note') then 'all' else p.privacy end) l) x
    where p.id = who and (x.l = 'all' or (x.l = 'friends' and auth.uid() is not null and is_friend(who))));
$$;
create or replace function public.reviews_all() returns table (game bigint, user_id uuid, score int, body text, updated_at timestamptz) language sql stable security definer set search_path = public as $$
  with w as (select p.id, may_see(p.id, 'rate') r, may_see(p.id, 'note') n from profiles p)
  select v.game, v.user_id, case when w.r then v.score end, case when w.n then v.body end, v.updated_at
  from reviews v join w on w.id = v.user_id where (w.r and v.score is not null) or (w.n and nullif(v.body, '') is not null);
$$;
create or replace function public.feed2(scope text, kind text default 'all', before timestamptz default null) returns jsonb language sql stable security definer set search_path = public as $$
  with w as materialized (select p.id, may_see(p.id, 'rate') r, may_see(p.id, 'note') n, may_see(p.id, 'add') a, may_see(p.id, 'st') s, may_see(p.id, 'wish') h
      from profiles p where p.id is distinct from auth.uid() and (scope = 'all' or is_friend(p.id))),
  v as (select x.* from (select r.game g, r.user_id u, r.updated_at at, case when w.r then r.score end s, case when w.n then nullif(btrim(r.body), '') end b from reviews r join w on w.id = r.user_id) x
      where x.at <= now() and case kind when 'rate' then x.s is not null when 'note' then x.b is not null else x.s is not null or x.b is not null end),
  l as materialized (select w.id u, w.a, w.s, w.h, (e.v->>'rawg')::bigint g, e.v from w join libraries b on b.user_id = w.id, jsonb_each(b.data->'games') e(k, v)
      where kind = 'all' and (w.a or w.s or w.h) and coalesce(e.v->>'d', '0') in ('0', 'false') and e.v->>'rawg' ~ '^\d{1,12}$'),
  x as (
    select 'rev' k, max(v.at) at, v.g, count(*)::int n, (array_agg(v.u order by v.at desc))[1] u, '{}'::jsonb v,
      (select jsonb_agg(jsonb_strip_nulls(jsonb_build_object('u', q.u, 's', q.s, 'b', left(q.b, 1000), 'at', q.at)) order by q.at desc) from (select * from v y where y.g = v.g order by y.at desc limit 40) q) o
      from v group by v.g
    union all select k, at, g, c, u, case when k = 'st' then jsonb_build_object('st', s) else '{}' end, null from (
      select u, k, s, g, at, count(*) over (partition by u, k, s, at::date)::int c, row_number() over (partition by u, k, s, at::date order by at desc) i from (
        select u, 'st' k, v->>'st' s, g, to_timestamp((v->>'stAt')::bigint / 1000.0) at from l where s and v->>'st' in ('done', 'now') and v->>'stAt' ~ '^\d{12,14}$'
        union all select u, 'wish', '', g, to_timestamp((v->>'wishAt')::bigint / 1000.0) from l where h and coalesce(v->>'wish', 'false') = 'true' and v->>'wishAt' ~ '^\d{12,14}$'
        union all select u, 'add', '', g, to_timestamp((v->>'added')::bigint / 1000.0) from l where a and v->>'added' ~ '^\d{12,14}$') q) t where i = 1),
  t as (select x.* from x join games m on m.id = x.g where at <= now() and (before is null or at < before) order by at desc limit 40)
  select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('u', t.u, 'k', t.k, 'at', t.at, 'g', t.g, 'n', t.n, 'v', t.v, 'o', t.o, 'name', m.name, 'img', m.img, 'year', m.year)) order by t.at desc), '[]') from t join games m on m.id = t.g;
$$;
-- name and picture of the people a visitor can meet in the activity, nobody else
create or replace function public.guest_people() returns table (id uuid, username text, display_name text, avatar text, color text, mark text) language sql stable security definer set search_path = public as $$
  select p.id, p.username, p.display_name, p.avatar, p.color, p.mark from profiles p
  where may_see(p.id, 'add') or may_see(p.id, 'st') or may_see(p.id, 'wish') or exists (select 1 from reviews r where r.user_id = p.id and ((r.score is not null and may_see(p.id, 'rate')) or (nullif(r.body, '') is not null and may_see(p.id, 'note'))));
$$;
create or replace function public.design_open(d text) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from app_config c, jsonb_each_text(c.val) e where c.key = 'use' and jsonb_typeof(c.val) = 'object' and e.value = d)
    or (auth.uid() is not null and (is_mod() or exists (select 1 from polls p, jsonb_array_elements(p.opts) o where o->>'i' = d)));
$$;
drop policy if exists "games read visitor" on public.games;
create policy "games read visitor" on public.games for select to anon using (true);
drop policy if exists "lists read visitor" on public.game_lists;
create policy "lists read visitor" on public.game_lists for select to anon using (true);
drop policy if exists "designs read visitor" on public.designs;
create policy "designs read visitor" on public.designs for select to anon using (design_open(id));
grant select on public.games, public.game_lists, public.designs to anon;
do $$ declare f text; begin
  foreach f in array array['feed2(text, text, timestamptz)', 'reviews_all()', 'guest_people()', 'search_games(text, int)', 'design_open(text)', 'players_all()'] loop
    execute 'revoke all on function public.' || f || ' from public'; execute 'grant execute on function public.' || f || ' to anon, authenticated';
  end loop; end $$;
revoke all on function public.card_stats() from public, anon; grant execute on function public.card_stats() to authenticated;

-- 4) visitors share one small part of the RAWG allowance: a number for each of them and one for all of them, every day. h is a scrambled address that changes daily
create table if not exists public.guest_hits (d date not null default current_date, h text not null check (length(h) <= 40), n int not null default 0, primary key (d, h));
alter table public.guest_hits enable row level security;
revoke all on public.guest_hits from anon, authenticated;
grant all on public.guest_hits to service_role;
create or replace function public.guest_hit(who text, one int, everyone int) returns boolean language plpgsql security definer set search_path = public as $$
declare a int; b int; begin
  delete from guest_hits where d < current_date - 1;
  select n into b from guest_hits where d = current_date and h = '*'; if coalesce(b, 0) >= everyone then return false; end if;
  select n into a from guest_hits where d = current_date and h = who; if coalesce(a, 0) >= one then return false; end if;
  insert into guest_hits (h, n) values (who, 1), ('*', 1) on conflict (d, h) do update set n = guest_hits.n + 1; return true;
end $$;
revoke all on function public.guest_hit(text, int, int) from public, anon, authenticated; grant execute on function public.guest_hit(text, int, int) to service_role;
select (select count(*) from pg_tables where schemaname = 'public') tables, (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname in ('card_stats', 'may_see', 'reviews_all', 'feed2', 'guest_people', 'design_open', 'guest_hit')) funcs,
  (select count(*) from pg_policies where 'anon' = any(roles) and schemaname = 'public') visitor_rules;
