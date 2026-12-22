-- upload 3: profiles, friends, shared collections, reviews, community hashtags
create table if not exists public.profiles (
  id uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  username text unique check (username ~ '^[A-Za-z0-9_.]{3,20}$'),
  display_name text check (length(display_name) <= 40),
  avatar text, color text default '#4cc9f0', mark text default '★' check (length(mark) <= 4),
  privacy text not null default 'friends' check (privacy in ('all', 'friends', 'me')),
  invite text unique default substr(md5(random()::text || clock_timestamp()::text), 1, 12),
  created_at timestamptz default now());
alter table public.profiles enable row level security;
drop policy if exists "profiles read" on public.profiles;
create policy "profiles read" on public.profiles for select to authenticated using (true);
drop policy if exists "profiles own" on public.profiles;
create policy "profiles own" on public.profiles for insert to authenticated with check (id = auth.uid());
drop policy if exists "profiles edit" on public.profiles;
create policy "profiles edit" on public.profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());
revoke all on public.profiles from anon, authenticated;
grant select (id, username, display_name, avatar, color, mark, privacy, created_at) on public.profiles to authenticated;
grant insert (id, username, display_name, avatar, color, mark, privacy) on public.profiles to authenticated;
grant update (username, display_name, avatar, color, mark, privacy) on public.profiles to authenticated;

create table if not exists public.friends (
  requester uuid not null default auth.uid() references auth.users(id) on delete cascade,
  addressee uuid not null references auth.users(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending', 'accepted')),
  created_at timestamptz default now(),
  primary key (requester, addressee), check (requester <> addressee));
alter table public.friends enable row level security;
drop policy if exists "friends read" on public.friends;
create policy "friends read" on public.friends for select to authenticated using (auth.uid() in (requester, addressee));
drop policy if exists "friends ask" on public.friends;
create policy "friends ask" on public.friends for insert to authenticated with check (requester = auth.uid() and status = 'pending');
drop policy if exists "friends accept" on public.friends;
create policy "friends accept" on public.friends for update to authenticated using (addressee = auth.uid()) with check (status = 'accepted');
drop policy if exists "friends remove" on public.friends;
create policy "friends remove" on public.friends for delete to authenticated using (auth.uid() in (requester, addressee));
grant select, insert, update, delete on public.friends to authenticated;

create or replace function public.is_friend(other uuid) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from friends where status = 'accepted'
    and ((requester = auth.uid() and addressee = other) or (requester = other and addressee = auth.uid())));
$$;
create or replace function public.can_view(owner uuid) returns boolean language sql stable security definer set search_path = public as $$
  select owner = auth.uid() or exists (select 1 from profiles p where p.id = owner
    and (p.privacy = 'all' or (p.privacy = 'friends' and is_friend(owner))));
$$;
drop policy if exists "view others" on public.libraries;
create policy "view others" on public.libraries for select to authenticated using (can_view(user_id));

create or replace function public.my_invite() returns text language sql stable security definer set search_path = public as $$
  select invite from profiles where id = auth.uid();
$$;
create or replace function public.use_invite(code text) returns uuid language plpgsql security definer set search_path = public as $$
declare o uuid;
begin
  select id into o from profiles where invite = code;
  if o is null or o = auth.uid() then return o; end if;
  if not exists (select 1 from friends where (requester = auth.uid() and addressee = o) or (requester = o and addressee = auth.uid())) then
    insert into friends (requester, addressee) values (auth.uid(), o);
  end if;
  return o;
end $$;

-- moderators can remove anyone's review or community hashtag
create table if not exists public.mods (user_id uuid primary key references auth.users(id) on delete cascade);
alter table public.mods enable row level security;
insert into public.mods select id from auth.users where id = 'fcc72642-11ff-4edc-90b4-5481e6b64000' on conflict do nothing;
create or replace function public.is_mod() returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from mods where user_id = auth.uid());
$$;

create table if not exists public.reviews (
  game bigint not null, user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  score int check (score between 0 and 100), body text check (length(body) <= 1000),
  updated_at timestamptz default now(), primary key (game, user_id));
alter table public.reviews enable row level security;
drop policy if exists "reviews read" on public.reviews;
create policy "reviews read" on public.reviews for select to authenticated using (true);
drop policy if exists "reviews write" on public.reviews;
create policy "reviews write" on public.reviews for insert to authenticated with check (user_id = auth.uid());
drop policy if exists "reviews edit" on public.reviews;
create policy "reviews edit" on public.reviews for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists "reviews delete" on public.reviews;
create policy "reviews delete" on public.reviews for delete to authenticated using (user_id = auth.uid() or is_mod());
grant select, insert, update, delete on public.reviews to authenticated;

create table if not exists public.game_tags (
  game bigint not null, tag text not null check (length(tag) between 1 and 40),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  created_at timestamptz default now(), primary key (game, tag, user_id));
alter table public.game_tags enable row level security;
drop policy if exists "tags read" on public.game_tags;
create policy "tags read" on public.game_tags for select to authenticated using (true);
drop policy if exists "tags write" on public.game_tags;
create policy "tags write" on public.game_tags for insert to authenticated with check (user_id = auth.uid());
drop policy if exists "tags delete" on public.game_tags;
create policy "tags delete" on public.game_tags for delete to authenticated using (user_id = auth.uid() or is_mod());
grant select, insert, delete on public.game_tags to authenticated;
create or replace function public.mod_remove_tag(gid bigint, t text) returns void language sql security definer set search_path = public as $$
  delete from game_tags where game = gid and tag = t and is_mod();
$$;

-- shared collections: shared (everyone edits), merge (each keeps own collection), view (watch only)
create table if not exists public.shared_cols (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null default auth.uid() references auth.users(id) on delete cascade,
  name text not null check (length(name) between 1 and 60),
  kind text not null check (kind in ('shared', 'merge', 'view')),
  src_col text, created_at timestamptz default now());
create table if not exists public.shared_members (
  col uuid not null references public.shared_cols(id) on delete cascade,
  member uuid not null references auth.users(id) on delete cascade,
  src_col text, primary key (col, member));
create table if not exists public.shared_items (
  col uuid not null references public.shared_cols(id) on delete cascade,
  game bigint not null, added_by uuid default auth.uid(), added_at timestamptz default now(),
  primary key (col, game));
alter table public.shared_cols enable row level security;
alter table public.shared_members enable row level security;
alter table public.shared_items enable row level security;
create or replace function public.in_col(cid uuid) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from shared_cols where id = cid and owner = auth.uid())
      or exists (select 1 from shared_members where col = cid and member = auth.uid());
$$;
create or replace function public.col_owner(cid uuid) returns uuid language sql stable security definer set search_path = public as $$
  select owner from shared_cols where id = cid;
$$;
drop policy if exists "cols read" on public.shared_cols;
create policy "cols read" on public.shared_cols for select to authenticated using (in_col(id));
drop policy if exists "cols make" on public.shared_cols;
create policy "cols make" on public.shared_cols for insert to authenticated with check (owner = auth.uid());
drop policy if exists "cols edit" on public.shared_cols;
create policy "cols edit" on public.shared_cols for update to authenticated using (owner = auth.uid()) with check (owner = auth.uid());
drop policy if exists "cols delete" on public.shared_cols;
create policy "cols delete" on public.shared_cols for delete to authenticated using (owner = auth.uid());
drop policy if exists "members read" on public.shared_members;
create policy "members read" on public.shared_members for select to authenticated using (in_col(col));
drop policy if exists "members add" on public.shared_members;
create policy "members add" on public.shared_members for insert to authenticated with check (col_owner(col) = auth.uid() and is_friend(member));
drop policy if exists "members pick" on public.shared_members;
create policy "members pick" on public.shared_members for update to authenticated using (member = auth.uid()) with check (member = auth.uid());
drop policy if exists "members leave" on public.shared_members;
create policy "members leave" on public.shared_members for delete to authenticated using (member = auth.uid() or col_owner(col) = auth.uid());
drop policy if exists "items read" on public.shared_items;
create policy "items read" on public.shared_items for select to authenticated using (in_col(col));
drop policy if exists "items add" on public.shared_items;
create policy "items add" on public.shared_items for insert to authenticated with check (in_col(col) and added_by = auth.uid() and exists (select 1 from shared_cols c where c.id = col and c.kind = 'shared'));
drop policy if exists "items remove" on public.shared_items;
create policy "items remove" on public.shared_items for delete to authenticated using (in_col(col));
grant select, insert, update, delete on public.shared_cols, public.shared_members, public.shared_items to authenticated;

-- games of one user's collection ('own', 'wish', 'all' or a collection id); only used inside shared_games
create or replace function public.col_games(uid uuid, src text) returns setof jsonb language sql stable security definer set search_path = public as $$
  select v from libraries l, jsonb_each(l.data->'games') e(k, v)
  where l.user_id = uid and coalesce(v->>'d', '0') in ('0', 'false')
    and case when src = 'own' then jsonb_array_length(coalesce(v->'own', '[]'::jsonb)) > 0
             when src = 'wish' then coalesce(v->>'wish', 'false') = 'true'
             when src = 'all' then true
             else coalesce(v->'cols', '[]'::jsonb) ? src end;
$$;
revoke all on function public.col_games(uuid, text) from public, anon, authenticated;
create or replace function public.shared_games(cid uuid) returns jsonb language plpgsql stable security definer set search_path = public as $$
declare c shared_cols; res jsonb;
begin
  select * into c from shared_cols where id = cid;
  if c.id is null or not in_col(cid) then return null; end if;
  if c.kind = 'shared' then
    select coalesce(jsonb_agg(jsonb_build_object('by', i.added_by, 'g', to_jsonb(g) - 'descr')), '[]') into res
      from shared_items i join games g on g.id = i.game where i.col = cid;
  elsif c.kind = 'view' then
    select coalesce(jsonb_agg(jsonb_build_object('by', c.owner, 'g', v)), '[]') into res from col_games(c.owner, c.src_col) v;
  else
    select coalesce(jsonb_agg(x), '[]') into res from (
      select jsonb_build_object('by', c.owner, 'g', v) x from col_games(c.owner, c.src_col) v
      union all
      select jsonb_build_object('by', m.member, 'g', v) from shared_members m, lateral col_games(m.member, m.src_col) v
      where m.col = cid and m.src_col is not null) s;
  end if;
  return res;
end $$;
revoke all on function public.shared_games(uuid) from public, anon;
grant execute on function public.shared_games(uuid), public.my_invite(), public.use_invite(text), public.is_friend(uuid), public.is_mod(), public.mod_remove_tag(bigint, text) to authenticated;

-- profile pictures
insert into storage.buckets (id, name, public) values ('avatars', 'avatars', true) on conflict (id) do nothing;
drop policy if exists "avatar upload" on storage.objects;
create policy "avatar upload" on storage.objects for insert to authenticated with check (bucket_id = 'avatars' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists "avatar read" on storage.objects;
create policy "avatar read" on storage.objects for select to authenticated using (bucket_id = 'avatars');
drop policy if exists "avatar update" on storage.objects;
create policy "avatar update" on storage.objects for update to authenticated using (bucket_id = 'avatars' and (storage.foldername(name))[1] = auth.uid()::text);

select (select count(*) from mods) mods, (select count(*) from pg_tables where schemaname = 'public') tables;
