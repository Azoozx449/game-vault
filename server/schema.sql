-- GameVault: shared game catalog + per-user libraries
create extension if not exists pg_trgm;

create table if not exists public.games (
  id bigint primary key,              -- RAWG id
  name text not null,
  name_ar text,
  year int,
  plats text[] default '{}',
  genres text[] default '{}',
  img text,                           -- RAWG image url
  thumb text,                         -- our stored thumbnail url
  descr text,
  created_at timestamptz default now()
);
alter table public.games add column if not exists slug text, add column if not exists meta jsonb default '{}'::jsonb;
create index if not exists games_name_trgm on public.games using gin (name gin_trgm_ops);
create index if not exists games_name_ar_trgm on public.games using gin (name_ar gin_trgm_ops);
alter table public.games enable row level security;
drop policy if exists "games read" on public.games;
create policy "games read" on public.games for select to authenticated using (true);
grant select on public.games to authenticated;

-- signed-in users may set the Arabic name of a game
create or replace function public.set_game_ar(gid bigint, ar text)
returns void language sql security definer set search_path = public as $$
  update public.games set name_ar = nullif(trim(ar), '') where id = gid;
$$;
revoke all on function public.set_game_ar(bigint, text) from public, anon;
grant execute on function public.set_game_ar(bigint, text) to authenticated;

-- search the shared catalog (English or Arabic name)
create or replace function public.search_games(q text, lim int default 12)
returns setof public.games language sql stable security definer set search_path = public as $$
  select * from public.games
  where name ilike '%' || q || '%' or name_ar ilike '%' || q || '%'
  order by greatest(similarity(name, q), similarity(coalesce(name_ar, ''), q)) desc
  limit lim;
$$;
revoke all on function public.search_games(text, int) from public, anon;
grant execute on function public.search_games(text, int) to authenticated;

-- one library document per user (same format the app already uses)
create table if not exists public.libraries (
  user_id uuid primary key references auth.users(id) on delete cascade default auth.uid(),
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz default now()
);
alter table public.libraries enable row level security;
drop policy if exists "own library" on public.libraries;
create policy "own library" on public.libraries for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());
grant select, insert, update, delete on public.libraries to authenticated;

-- covers bucket (public read, written only by the server function)
insert into storage.buckets (id, name, public) values ('covers', 'covers', true)
on conflict (id) do nothing;

select 'ok' as result;
