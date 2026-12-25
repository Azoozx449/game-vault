-- upload 11 (app 4.2): activity grouped by game, "your voice" (polls and ideas), badges, founder's box and design gallery
-- 1) latest activity: one line per game for ratings and comments, everybody who rated it inside; the rest as before
create or replace function public.feed2(scope text, kind text default 'all', before timestamptz default null) returns jsonb language sql stable security definer set search_path = public as $$
  with w as materialized (select p.id, may_see(p.id, 'rate') r, may_see(p.id, 'note') n, may_see(p.id, 'add') a, may_see(p.id, 'st') s, may_see(p.id, 'wish') h
      from profiles p where auth.uid() is not null and p.id <> auth.uid() and (scope = 'all' or is_friend(p.id))),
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

-- 2) designs: the founder's gallery. others can only read the ones in use or in a poll
create table if not exists public.designs (
  id text primary key default 'x' || substr(md5(gen_random_uuid()::text), 1, 12), grp text not null, sub text not null default '', name text not null default '', data text not null check (length(data) < 700000), no int not null default 0);
create index if not exists designs_grp on public.designs (grp, sub);
create table if not exists public.polls (
  id bigint generated always as identity primary key, q text not null check (length(q) between 2 and 120), opts jsonb not null check (jsonb_typeof(opts) = 'array' and jsonb_array_length(opts) between 2 and 60),
  slot text, at timestamptz not null default now(), until timestamptz not null, done text, done_at timestamptz);
create table if not exists public.poll_votes (poll bigint not null references public.polls(id) on delete cascade, opt text not null, user_id uuid not null references auth.users(id) on delete cascade, v smallint not null check (v in (-1, 1)), primary key (poll, opt, user_id));
alter table public.designs enable row level security; alter table public.polls enable row level security; alter table public.poll_votes enable row level security;
revoke all on public.designs, public.polls, public.poll_votes from anon, authenticated;
create or replace function public.design_open(d text) returns boolean language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and (is_mod() or exists (select 1 from app_config c, jsonb_each_text(c.val) e where c.key = 'use' and jsonb_typeof(c.val) = 'object' and e.value = d)
    or exists (select 1 from polls p, jsonb_array_elements(p.opts) o where o->>'i' = d));
$$;
grant select on public.designs to authenticated;
drop policy if exists "designs read" on public.designs;
create policy "designs read" on public.designs for select to authenticated using (design_open(id));

-- 3) ideas: they reach the founder first, everybody else only sees what he puts to a vote or what came out
create table if not exists public.ideas (
  id bigint generated always as identity primary key, user_id uuid not null references auth.users(id) on delete cascade,
  body text not null check (length(body) between 3 and 600), img text check (img is null or (img ~ '^data:image/(jpeg|png|webp);base64,[A-Za-z0-9+/=]+$' and length(img) < 420000)),
  hide boolean not null default false, at timestamptz not null default now(), upd timestamptz not null default now(),
  st text not null default 'new' check (st in ('new', 'no', 'vote', 'ok', 'live')), kind text check (kind in ('idea', 'fix', 'tidy')), stk text check (length(stk) < 12), msg text check (length(msg) <= 400), ver text check (length(ver) < 12));
create index if not exists ideas_user on public.ideas (user_id, at desc); create index if not exists ideas_st on public.ideas (st, at desc);
create table if not exists public.idea_votes (idea bigint not null references public.ideas(id) on delete cascade, user_id uuid not null references auth.users(id) on delete cascade, v smallint not null check (v in (-1, 1)), primary key (idea, user_id));
create table if not exists public.idea_bans (user_id uuid primary key references auth.users(id) on delete cascade, at timestamptz not null default now());
create table if not exists public.idea_notes (id bigint generated always as identity primary key, user_id uuid not null references auth.users(id) on delete cascade, body text not null check (length(body) between 2 and 400), at timestamptz not null default now());
alter table public.ideas enable row level security; alter table public.idea_votes enable row level security; alter table public.idea_bans enable row level security; alter table public.idea_notes enable row level security;
revoke all on public.ideas, public.idea_votes, public.idea_bans, public.idea_notes from anon, authenticated;

create or replace function public.idea_add(b text, pic text, hidden boolean) returns text language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return 'login'; end if;
  if exists (select 1 from idea_bans where user_id = auth.uid()) then return 'ban'; end if;
  perform pg_advisory_xact_lock(hashtext('idea' || auth.uid()::text));
  if (select count(*) from ideas where user_id = auth.uid() and at > now() - interval '1 day') >= 3 then return 'lim'; end if;
  insert into ideas (user_id, body, img, hide) values (auth.uid(), btrim(b), nullif(pic, ''), coalesce(hidden, false)); return 'ok';
end $$;
create or replace function public.idea_show(i bigint, hidden boolean) returns boolean language plpgsql security definer set search_path = public as $$
begin update ideas set hide = hidden where id = i and user_id = auth.uid(); return found; end $$;
create or replace function public.idea_del(i bigint) returns boolean language plpgsql security definer set search_path = public as $$
begin delete from ideas where id = i and ((user_id = auth.uid() and st in ('new', 'no')) or is_mod()); return found; end $$;
create or replace function public.idea_img(i bigint) returns text language sql stable security definer set search_path = public as $$
  select img from ideas where id = i and auth.uid() is not null and (user_id = auth.uid() or st in ('vote', 'live') or is_mod());
$$;
create or replace function public.idea_vote(i bigint, val int) returns boolean language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not exists (select 1 from ideas where id = i and st = 'vote' and user_id <> auth.uid()) then return false; end if;
  if val not in (-1, 1) then delete from idea_votes where idea = i and user_id = auth.uid(); return true; end if;
  insert into idea_votes (idea, user_id, v) values (i, auth.uid(), val) on conflict (idea, user_id) do update set v = excluded.v; return true;
end $$;
create or replace function public.poll_vote(p bigint, o text, val int) returns boolean language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not exists (select 1 from polls x, jsonb_array_elements(x.opts) e where x.id = p and x.done is null and x.until > now() and e->>'i' = o) then return false; end if;
  if val not in (-1, 1) then delete from poll_votes where poll = p and opt = o and user_id = auth.uid(); return true; end if;
  insert into poll_votes (poll, opt, user_id, v) values (p, o, auth.uid(), val) on conflict (poll, opt, user_id) do update set v = excluded.v; return true;
end $$;
-- everything the page needs in one answer. a hidden sender never leaves the server, and nobody sees who voted for what
create or replace function public.voice() returns jsonb language sql stable security definer set search_path = public as $$
  select case when auth.uid() is null then null else jsonb_build_object(
    'polls', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'q', p.q, 'opts', p.opts, 'slot', p.slot, 'at', p.at, 'until', p.until, 'done', p.done,
        'n', (select coalesce(jsonb_object_agg(z.opt, jsonb_build_array(z.l, z.d)), '{}') from (select opt, count(*) filter (where v = 1) l, count(*) filter (where v = -1) d from poll_votes where poll = p.id group by opt) z),
        'me', (select coalesce(jsonb_object_agg(opt, v), '{}') from poll_votes where poll = p.id and user_id = auth.uid())) order by p.at desc), '[]')
      from (select * from polls where done is null or done_at > now() - interval '30 days' order by at desc limit 30) p),
    'ideas', (select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'b', i.body, 'pic', i.img is not null, 'at', i.at, 'upd', i.upd, 'st', i.st, 'u', case when not i.hide then i.user_id end, 'own', i.user_id = auth.uid(), 'kind', i.kind, 'ver', i.ver,
        'l', (select count(*) from idea_votes where idea = i.id and v = 1), 'me', (select v from idea_votes where idea = i.id and user_id = auth.uid())) order by i.upd desc), '[]')
      from (select * from ideas where st in ('vote', 'live') order by upd desc limit 200) i),
    'mine', (select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'b', i.body, 'pic', i.img is not null, 'at', i.at, 'upd', i.upd, 'st', i.st, 'hide', i.hide, 'kind', i.kind, 'stk', i.stk, 'msg', i.msg, 'ver', i.ver,
        'l', (select count(*) from idea_votes where idea = i.id and v = 1)) order by i.upd desc), '[]') from (select * from ideas where user_id = auth.uid() order by upd desc limit 60) i),
    'notes', (select coalesce(jsonb_agg(jsonb_build_object('b', n.body, 'at', n.at) order by n.at desc), '[]') from (select * from idea_notes where user_id = auth.uid() order by at desc limit 5) n),
    'ban', exists (select 1 from idea_bans where user_id = auth.uid()),
    'bdg', (select coalesce(jsonb_object_agg(u, o), '{}') from (select user_id u, jsonb_object_agg(kind, n) o from (select user_id, kind, count(*) n from ideas where st = 'live' and kind is not null and not hide group by 1, 2) a group by 1) b),
    'box', case when is_mod() then (select count(*) from ideas where st = 'new') end) end;
$$;

-- 4) founder only
create or replace function public.ideas_box() returns jsonb language sql stable security definer set search_path = public as $$
  select case when is_mod() then (select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'b', i.body, 'pic', i.img is not null, 'at', i.at, 'upd', i.upd, 'st', i.st, 'u', i.user_id, 'hide', i.hide, 'kind', i.kind, 'stk', i.stk, 'msg', i.msg, 'ver', i.ver,
      'l', (select count(*) from idea_votes where idea = i.id and v = 1), 'd', (select count(*) from idea_votes where idea = i.id and v = -1), 'ban', exists (select 1 from idea_bans where user_id = i.user_id)) order by i.at desc), '[]')
    from (select * from ideas order by at desc limit 300) i) end;
$$;
create or replace function public.idea_act(i bigint, act text, k text default null, s text default null, m text default null, vr text default null) returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not is_mod() or act not in ('new', 'no', 'vote', 'ok', 'live') then return false; end if;
  update ideas set st = act, kind = coalesce(k, kind), stk = case when act = 'live' then stk else nullif(s, '') end, msg = case when act = 'live' then msg else nullif(btrim(m), '') end, ver = case when act = 'live' then vr end, upd = now() where id = i;
  return found;
end $$;
create or replace function public.idea_ban(who uuid, stop boolean) returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not is_mod() or who = auth.uid() then return false; end if;
  if stop then insert into idea_bans (user_id) values (who) on conflict do nothing; else delete from idea_bans where user_id = who; end if; return true;
end $$;
create or replace function public.idea_warn(who uuid, m text) returns boolean language plpgsql security definer set search_path = public as $$
begin if not is_mod() then return false; end if; insert into idea_notes (user_id, body) values (who, btrim(m)); return true; end $$;
create or replace function public.poll_new(q text, opts jsonb, slot text, days int) returns bigint language plpgsql security definer set search_path = public as $$
declare r bigint;
begin
  if not is_mod() then return null; end if;
  if (select count(distinct e->>'i') <> count(*) or bool_or(coalesce(e->>'i', '') = '') from jsonb_array_elements(opts) e) then return null; end if;
  insert into polls (q, opts, slot, until) values (btrim(poll_new.q), poll_new.opts, nullif(poll_new.slot, ''), now() + make_interval(days => greatest(1, least(60, days)))) returning id into r; return r;
end $$;
-- ending a poll: with a winner that has a place in the app, it goes there for everyone at once
create or replace function public.poll_end(p bigint, win text) returns boolean language plpgsql security definer set search_path = public as $$
declare x polls;
begin
  if not is_mod() then return false; end if;
  select * into x from polls where id = p for update; if x.id is null then return false; end if;
  if win is null then delete from polls where id = p; return true; end if;
  if not exists (select 1 from jsonb_array_elements(x.opts) e where e->>'i' = win) then return false; end if;
  update polls set done = win, done_at = now() where id = p;
  if x.slot is not null then insert into app_config (key, val) values ('use', jsonb_build_object(x.slot, win)) on conflict (key) do update set val = app_config.val || excluded.val, at = now(); end if;
  return true;
end $$;
create or replace function public.design_add(g text, s text, n text, d text) returns text language plpgsql security definer set search_path = public as $$
declare r text; begin if not is_mod() then return null; end if; insert into designs (grp, sub, name, data) values (g, s, n, d) returning id into r; return r; end $$;
create or replace function public.set_app(k text, v jsonb) returns boolean language plpgsql security definer set search_path = public as $$
begin
  if not is_mod() or k not in ('star', 'rank', 'themes', 'slots', 'pubs', 'tdef', 'use', 'bdg') or length(v::text) > 4000 then return false; end if;
  insert into app_config (key, val) values (k, v) on conflict (key) do update set val = excluded.val, at = now(); return true;
end $$;

grant all on public.designs, public.polls, public.poll_votes, public.ideas, public.idea_votes, public.idea_bans, public.idea_notes to service_role;
do $$ declare f text; begin
  foreach f in array array['feed2(text, text, timestamptz)', 'design_open(text)', 'idea_add(text, text, boolean)', 'idea_show(bigint, boolean)', 'idea_del(bigint)', 'idea_img(bigint)', 'idea_vote(bigint, int)', 'poll_vote(bigint, text, int)', 'voice()', 'ideas_box()',
    'idea_act(bigint, text, text, text, text, text)', 'idea_ban(uuid, boolean)', 'idea_warn(uuid, text)', 'poll_new(text, jsonb, text, int)', 'poll_end(bigint, text)', 'design_add(text, text, text, text)'] loop
    execute 'revoke all on function public.' || f || ' from public, anon'; execute 'grant execute on function public.' || f || ' to authenticated';
  end loop; end $$;
select (select count(*) from pg_tables where schemaname = 'public') tables, (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname in ('feed2', 'design_open', 'idea_add', 'idea_show', 'idea_del', 'idea_img', 'idea_vote', 'poll_vote', 'voice', 'ideas_box', 'idea_act', 'idea_ban', 'idea_warn', 'poll_new', 'poll_end', 'design_add')) funcs;
