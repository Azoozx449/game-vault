-- upload 8: Arabic names are corrected by the moderator only, series / same developer lists, links made in one tap
-- 1) anyone's app may fill an empty Arabic name (automatic spelling, so search works); only the moderator changes one
create or replace function public.set_game_ar(gid bigint, ar text) returns void language sql security definer set search_path = public as $$
  update public.games set name_ar = nullif(left(trim(ar), 120), '') where id = gid and auth.uid() is not null and (is_mod() or coalesce(name_ar, '') = '');
$$;
revoke all on function public.set_game_ar(bigint, text) from public, anon;
grant execute on function public.set_game_ar(bigint, text) to authenticated;

-- 2) lists that RAWG gives once and everyone reads from here: 's:<game id>' = same series, 'd:<developer slug>' = same developer
create table if not exists public.game_lists (
  key text primary key check (length(key) <= 120),
  ids bigint[] not null default '{}', total int not null default 0, at timestamptz not null default now());
alter table public.game_lists enable row level security;
drop policy if exists "lists read" on public.game_lists;
create policy "lists read" on public.game_lists for select to authenticated using (true);
revoke all on public.game_lists from anon, authenticated;
grant select on public.game_lists to authenticated;
grant all on public.game_lists to service_role;

-- 3) the app prepares the link id itself so the share window opens at once; it must be 32 random hex digits
alter table public.links drop constraint if exists links_id_shape;
alter table public.links add constraint links_id_shape check (id ~ '^[0-9a-f]{32}$');
grant insert (id, kind, src) on public.links to authenticated;
select (select count(*) from public.links) links, (select count(*) from pg_policies where tablename = 'game_lists') rules,
       (select count(*) from public.games where coalesce(name_ar, '') = '') no_arabic;
