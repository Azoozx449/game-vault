-- upload 10 (app 4.1): invite links that end, friends' activity, privacy for each kind of activity, community colours, founder usage page
-- 1) invite links: three people or one day, whichever comes first; opening one and accepting makes both friends at once
create table if not exists public.invites (
  code text primary key, owner uuid not null references auth.users(id) on delete cascade,
  n int not null default 3 check (n >= 0), until timestamptz not null default now() + interval '1 day');
create index if not exists invites_owner on public.invites (owner);
alter table public.invites enable row level security;
revoke all on public.invites from anon, authenticated;
alter table public.friends add column if not exists via text, add column if not exists at timestamptz;
drop policy if exists "friends ask" on public.friends;
create policy "friends ask" on public.friends for insert to authenticated with check (requester = auth.uid() and status = 'pending' and via is null);
-- accepting may only change the status, never who the two people are
revoke update on public.friends, public.lib_shares from authenticated;
grant update (status) on public.friends, public.lib_shares to authenticated;

drop function if exists public.my_invite();
create or replace function public.my_invite() returns text language plpgsql security definer set search_path = public as $$
declare c text;
begin
  if auth.uid() is null then return null; end if;
  delete from invites where owner = auth.uid() and (until < now() or n < 1);
  if (select count(*) from invites where owner = auth.uid()) >= 20 then delete from invites where code = (select code from invites where owner = auth.uid() order by until limit 1); end if;
  c := substr(replace(gen_random_uuid()::text, '-', ''), 1, 16);
  insert into invites (code, owner) values (c, auth.uid()); return c;
end $$;
create or replace function public.peek_invite(code text) returns uuid language sql stable security definer set search_path = public as $$
  select i.owner from invites i where auth.uid() is not null and i.code = peek_invite.code and i.n > 0 and i.until > now();
$$;
create or replace function public.use_invite(code text) returns uuid language plpgsql security definer set search_path = public as $$
declare o uuid; me uuid := auth.uid();
begin
  if me is null then return null; end if;
  select i.owner into o from invites i where i.code = use_invite.code and i.n > 0 and i.until > now() for update;
  if o is null or o = me then return o; end if;
  if exists (select 1 from friends f where f.status = 'accepted' and ((f.requester = me and f.addressee = o) or (f.requester = o and f.addressee = me))) then return o; end if;
  delete from friends f where (f.requester = me and f.addressee = o) or (f.requester = o and f.addressee = me);
  insert into friends (requester, addressee, status, via, at) values (me, o, 'accepted', 'link', now());
  update invites i set n = i.n - 1 where i.code = use_invite.code;
  return o;
end $$;

-- 2) who sees each kind of activity: me, friends or all. nothing chosen = as before (rating and comment: all, the rest: same as the profile)
alter table public.profiles add column if not exists show jsonb not null default '{}';
alter table public.profiles drop constraint if exists profiles_show_check;
alter table public.profiles add constraint profiles_show_check check (jsonb_typeof(show) = 'object' and length(show::text) < 200);
grant select (show), update (show) on public.profiles to authenticated;
create or replace function public.may_see(who uuid, k text) returns boolean language sql stable security definer set search_path = public as $$
  select who = auth.uid() or exists (select 1 from profiles p, lateral (select coalesce(p.show->>k, case when k in ('rate', 'note') then 'all' else p.privacy end) l) x
    where p.id = who and auth.uid() is not null and (x.l = 'all' or (x.l = 'friends' and is_friend(who))));
$$;
drop policy if exists "reviews read" on public.reviews;
create policy "reviews read" on public.reviews for select to authenticated using (user_id = auth.uid() or is_mod() or (may_see(user_id, 'rate') and may_see(user_id, 'note')));
-- ratings and comments with the hidden half left out
create or replace function public.reviews_all() returns table (game bigint, user_id uuid, score int, body text, updated_at timestamptz) language sql stable security definer set search_path = public as $$
  with w as (select p.id, may_see(p.id, 'rate') r, may_see(p.id, 'note') n from profiles p where auth.uid() is not null)
  select v.game, v.user_id, case when w.r then v.score end, case when w.n then v.body end, v.updated_at
  from reviews v join w on w.id = v.user_id where (w.r and v.score is not null) or (w.n and nullif(v.body, '') is not null);
$$;

-- 3) latest activity of friends, or of everyone who lets it show
create or replace function public.feed(scope text, before timestamptz default null) returns jsonb language sql stable security definer set search_path = public as $$
  with w as materialized (select p.id, may_see(p.id, 'rate') r, may_see(p.id, 'note') n, may_see(p.id, 'add') a, may_see(p.id, 'st') s, may_see(p.id, 'wish') h
      from profiles p where auth.uid() is not null and p.id <> auth.uid() and (scope = 'all' or is_friend(p.id))),
  l as materialized (select w.id u, w.a, w.s, w.h, (e.v->>'rawg')::bigint g, e.v from w join libraries b on b.user_id = w.id, jsonb_each(b.data->'games') e(k, v)
      where (w.a or w.s or w.h) and coalesce(e.v->>'d', '0') in ('0', 'false') and e.v->>'rawg' ~ '^\d{1,12}$'),
  x as (
    select v.user_id u, 'rev' k, v.updated_at at, v.game g, 1 n, jsonb_strip_nulls(jsonb_build_object('s', case when w.r then v.score end, 'b', case when w.n then left(nullif(v.body, ''), 240) end)) v
      from reviews v join w on w.id = v.user_id where (w.r and v.score is not null) or (w.n and nullif(v.body, '') is not null)
    union all select u, k, at, g, c, case when k = 'st' then jsonb_build_object('st', s) else '{}' end from (
      -- many games in one day become one line: the newest one and how many
      select u, k, s, g, at, count(*) over (partition by u, k, s, at::date)::int c, row_number() over (partition by u, k, s, at::date order by at desc) i from (
        select u, 'st' k, v->>'st' s, g, to_timestamp((v->>'stAt')::bigint / 1000.0) at from l where s and v->>'st' in ('done', 'now') and v->>'stAt' ~ '^\d{12,14}$'
        union all select u, 'wish', '', g, to_timestamp((v->>'wishAt')::bigint / 1000.0) from l where h and coalesce(v->>'wish', 'false') = 'true' and v->>'wishAt' ~ '^\d{12,14}$'
        union all select u, 'add', '', g, to_timestamp((v->>'added')::bigint / 1000.0) from l where a and v->>'added' ~ '^\d{12,14}$') q) t where i = 1),
  t as (select * from x where at <= now() and (before is null or at < before) order by at desc limit 40)
  select coalesce(jsonb_agg(jsonb_build_object('u', t.u, 'k', t.k, 'at', t.at, 'g', t.g, 'n', t.n, 'v', t.v, 'name', m.name, 'img', m.img, 'year', m.year) order by t.at desc), '[]') from t join games m on m.id = t.g;
$$;

-- 4) colours made by people and shown to everyone, under the maker's username
create table if not exists public.theme_pubs (
  id text primary key default 'u' || substr(md5(gen_random_uuid()::text), 1, 12),
  owner uuid not null default auth.uid() references auth.users(id) on delete cascade,
  c text not null check (c ~ '^([0-9a-f]{6} ){9}[0-9a-f]{6}$'), at timestamptz not null default now());
create index if not exists theme_pubs_owner on public.theme_pubs (owner);
alter table public.theme_pubs enable row level security;
revoke all on public.theme_pubs from anon, authenticated;
create table if not exists public.theme_ask (user_id uuid primary key default auth.uid() references auth.users(id) on delete cascade, at timestamptz not null default now());
alter table public.theme_ask enable row level security;
revoke all on public.theme_ask from anon, authenticated;
create or replace function public.unpub_theme(t text) returns boolean language plpgsql security definer set search_path = public as $$
begin
  delete from theme_pubs p where p.id = t and (p.owner = auth.uid() or is_mod());
  if not found then return false; end if;
  delete from theme_votes v where v.theme = t; return true;
end $$;
create or replace function public.pub_theme(col text, repl text default null) returns text language plpgsql security definer set search_path = public as $$
declare lim int; r text;
begin
  if auth.uid() is null or col !~ '^([0-9a-f]{6} ){9}[0-9a-f]{6}$' then return null; end if;
  perform pg_advisory_xact_lock(hashtext('pub' || auth.uid()::text));
  select id into r from theme_pubs where owner = auth.uid() and c = col; if r is not null then return r; end if;
  if repl is not null then perform unpub_theme(p.id) from theme_pubs p where p.id = repl and p.owner = auth.uid(); end if;
  lim := coalesce((select (val#>>'{}')::int from app_config where key = 'pubs' and val#>>'{}' ~ '^\d{1,3}$'), 1);
  if (select count(*) from theme_pubs where owner = auth.uid()) >= lim then return 'full'; end if;
  insert into theme_pubs (owner, c) values (auth.uid(), col) returning id into r; return r;
end $$;
create or replace function public.vote_theme(t text, val int) returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return; end if;
  if val not in (-1, 1) then delete from theme_votes where user_id = auth.uid() and theme = t; return; end if;
  if not (t ~ '^t\d{1,3}$' or exists (select 1 from theme_pubs p where p.id = t and p.owner <> auth.uid())) then return; end if;
  insert into theme_votes (user_id, theme, v) values (auth.uid(), t, val) on conflict (user_id, theme) do update set v = excluded.v;
end $$;
-- everyone sees the good votes and the uses; the bad ones stay with the founder (theme_stats)
create or replace function public.themes_all() returns jsonb language sql stable security definer set search_path = public as $$
  select case when auth.uid() is null then null else jsonb_build_object(
    'pubs', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'o', p.owner, 'c', p.c) order by p.at desc), '[]') from theme_pubs p),
    'top', (select coalesce(jsonb_object_agg(t.theme, jsonb_build_array(t.l, t.u)), '{}') from (select n.theme, (select count(*) from theme_votes v where v.theme = n.theme and v.v = 1) l, (select count(*) from theme_use u where u.theme = n.theme) u
      from (select theme from theme_votes union select theme from theme_use) n) t)) end;
$$;
create or replace function public.ask_more() returns void language sql security definer set search_path = public as $$
  insert into theme_ask (user_id) select auth.uid() where auth.uid() is not null on conflict do nothing;
$$;
create or replace function public.set_app(k text, v jsonb) returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not is_mod() or k not in ('star', 'rank', 'themes', 'slots', 'pubs', 'tdef') or length(v::text) > 4000 then return false; end if;
  insert into app_config (key, val) values (k, v) on conflict (key) do update set val = excluded.val, at = now(); return true;
end $$;

-- 5) founder only: how full the free server is. requests are counted by the server function itself, one row a day
create table if not exists public.usage_days (d date primary key, rawg int not null default 0, edge int not null default 0);
alter table public.usage_days enable row level security;
revoke all on public.usage_days from anon, authenticated;
create or replace function public.bump_usage(r int, e int) returns void language sql security definer set search_path = public as $$
  insert into usage_days (d, rawg, edge) values ((now() at time zone 'utc')::date, r, e) on conflict (d) do update set rawg = usage_days.rawg + excluded.rawg, edge = usage_days.edge + excluded.edge;
$$;
create or replace function public.founder_usage() returns jsonb language plpgsql stable security definer set search_path = public as $$
declare cyc date := (date_trunc('month', (now() at time zone 'utc') - interval '19 days') + interval '19 days')::date; mon date := date_trunc('month', now() at time zone 'utc')::date;
begin
  if not is_mod() then return null; end if;
  return jsonb_build_object('db', pg_database_size(current_database()),
    'files', (select coalesce(sum((metadata->>'size')::bigint), 0) from storage.objects), 'nfiles', (select count(*) from storage.objects),
    'rawg', (select coalesce(sum(rawg), 0) from usage_days where d >= mon), 'edge', (select coalesce(sum(edge), 0) from usage_days where d >= cyc),
    'since', (select min(d) from usage_days), 'cyc', cyc, 'mon', mon,
    'mau', (select count(*) from auth.users u where u.last_sign_in_at >= cyc or exists (select 1 from auth.sessions s where s.user_id = u.id and greatest(s.created_at, s.updated_at, s.refreshed_at::timestamptz) >= cyc)),
    'users', (select count(*) from auth.users), 'asks', (select count(*) from theme_ask));
end $$;

grant all on public.invites, public.theme_pubs, public.theme_ask, public.usage_days to service_role;
revoke all on function public.my_invite(), public.peek_invite(text), public.use_invite(text), public.may_see(uuid, text), public.reviews_all(), public.feed(text, timestamptz), public.unpub_theme(text), public.pub_theme(text, text), public.themes_all(), public.ask_more(), public.bump_usage(int, int), public.founder_usage() from public, anon, authenticated;
grant execute on function public.my_invite(), public.peek_invite(text), public.use_invite(text), public.may_see(uuid, text), public.reviews_all(), public.feed(text, timestamptz), public.unpub_theme(text), public.pub_theme(text, text), public.themes_all(), public.ask_more(), public.founder_usage() to authenticated;
grant execute on function public.bump_usage(int, int) to service_role;
select (select count(*) from pg_tables where schemaname = 'public') tables, (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname in ('my_invite', 'peek_invite', 'use_invite', 'may_see', 'reviews_all', 'feed', 'unpub_theme', 'pub_theme', 'vote_theme', 'themes_all', 'ask_more', 'set_app', 'bump_usage', 'founder_usage')) funcs;
