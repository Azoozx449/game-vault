-- upload 6: open catalog, shared collections with a common look, safe leaving, public links
-- 1) every stored game shows in the catalog; updated_at lets devices download only what changed
alter table public.games add column if not exists updated_at timestamptz;
update public.games set updated_at = created_at where updated_at is null;
alter table public.games alter column updated_at set default now();
create index if not exists games_updated on public.games (updated_at, id);
create or replace function public.games_listed() returns trigger language plpgsql as $$
declare skip text[] := array['updated_at', 'listed', 'opened', 'descr', 'added', 'ratings_count', 'rating'];
begin
  new.listed := true;
  if tg_op = 'UPDATE' and (to_jsonb(new) - skip) = (to_jsonb(old) - skip) then new.updated_at := old.updated_at;
  else new.updated_at := now(); end if;
  return new;
end $$;
alter table public.games disable trigger games_listed;
update public.games set listed = true where listed is not true;
alter table public.games enable trigger games_listed;

-- 2) look (cover, colour, moving background) of a shared collection
alter table public.shared_cols add column if not exists look jsonb not null default '{}'::jsonb;
alter table public.shared_cols drop constraint if exists shared_cols_look_size;
alter table public.shared_cols add constraint shared_cols_look_size check (length(look::text) < 6000);
create or replace function public.set_look(cid uuid, n text, lk jsonb) returns boolean language plpgsql security definer set search_path = public as $$
begin
  update shared_cols set look = coalesce(lk, look), name = coalesce(nullif(trim(n), ''), name)
    where id = cid and in_col(cid) and (kind <> 'view' or owner = auth.uid());
  return found;
end $$;

-- 3) a shared collection is made in one step: collection, friend and games together or nothing
create or replace function public.make_shared(n text, lk jsonb, gids bigint[], other uuid) returns uuid language plpgsql security definer set search_path = public as $$
declare cid uuid;
begin
  if auth.uid() is null or not is_friend(other) then raise exception 'not friends'; end if;
  insert into shared_cols (owner, name, kind, look) values (auth.uid(), n, 'shared', coalesce(lk, '{}'::jsonb)) returning id into cid;
  insert into shared_members (col, member) values (cid, other);
  insert into shared_items (col, game, added_by) select cid, g.id, auth.uid() from games g where g.id = any(coalesce(gids, '{}'));
  return cid;
end $$;

-- 4) leaving only removes it from the person who leaves; the last one deletes it
create or replace function public.leave_shared(cid uuid) returns text language plpgsql security definer set search_path = public as $$
declare c shared_cols; heir uuid;
begin
  select * into c from shared_cols where id = cid for update;
  if c.id is null or auth.uid() is null or not in_col(cid) then return null; end if;
  if c.owner <> auth.uid() then delete from shared_members where col = cid and member = auth.uid(); return 'left'; end if;
  if c.kind = 'shared' then
    select member into heir from shared_members where col = cid order by member limit 1;
    if heir is not null then
      delete from shared_members where col = cid and member = heir;
      update shared_cols set owner = heir where id = cid;
      return 'passed';
    end if;
  end if;
  delete from shared_cols where id = cid;
  return 'deleted';
end $$;
drop policy if exists "cols delete" on public.shared_cols;
create policy "cols delete" on public.shared_cols for delete to authenticated using (owner = auth.uid() and kind <> 'shared');
drop policy if exists "members leave" on public.shared_members;
create policy "members leave" on public.shared_members for delete to authenticated using (member = auth.uid()
  or exists (select 1 from public.shared_cols c where c.id = col and c.owner = auth.uid() and c.kind <> 'shared'));

-- covers of shared collections: avatars/shared/<collection>/<file>, handled by anyone in the collection
drop policy if exists "shared cover add" on storage.objects;
create policy "shared cover add" on storage.objects for insert to authenticated with check (bucket_id = 'avatars'
  and case when (storage.foldername(name))[1] = 'shared' then in_col(((storage.foldername(name))[2])::uuid) else false end);
drop policy if exists "shared cover remove" on storage.objects;
create policy "shared cover remove" on storage.objects for delete to authenticated using (bucket_id = 'avatars'
  and case when (storage.foldername(name))[1] = 'shared' then in_col(((storage.foldername(name))[2])::uuid) else false end);

-- 5) public links: anyone with the link can look, only the owner can make or stop one
create table if not exists public.links (
  id text primary key default replace(gen_random_uuid()::text, '-', ''),
  owner uuid not null default auth.uid() references auth.users(id) on delete cascade,
  kind text not null check (kind in ('col', 'own', 'wish', 'shared')),
  src text not null default '' check (length(src) <= 60),
  created_at timestamptz default now(), unique (owner, kind, src));
alter table public.links enable row level security;
drop policy if exists "links read" on public.links;
create policy "links read" on public.links for select to authenticated using (owner = auth.uid());
drop policy if exists "links make" on public.links;
create policy "links make" on public.links for insert to authenticated with check (owner = auth.uid()
  and case when kind = 'shared' then in_col(src::uuid) else true end);
drop policy if exists "links stop" on public.links;
create policy "links stop" on public.links for delete to authenticated using (owner = auth.uid());
revoke all on public.links from anon, authenticated;
grant select, delete on public.links to authenticated;
grant insert (kind, src) on public.links to authenticated;

create or replace function public.link_open(tok text) returns jsonb language plpgsql stable security definer set search_path = public as $$
declare l links; c jsonb; sc shared_cols; gs jsonb; title text; lk jsonb := '{}'::jsonb; who jsonb;
begin
  select * into l from links where id = tok;
  if l.id is null then return null; end if;
  if l.kind = 'shared' then
    select * into sc from shared_cols s where s.id = l.src::uuid
      and (s.owner = l.owner or exists (select 1 from shared_members m where m.col = s.id and m.member = l.owner));
    if sc.id is null then return null; end if;
    title := sc.name; lk := sc.look;
    select coalesce(jsonb_agg(jsonb_build_object('id', g.id, 'n', g.name, 'a', g.name_ar, 'y', g.year, 'i', coalesce(g.thumb, g.img), 'p', to_jsonb(g.plats)) order by i.added_at desc), '[]'::jsonb)
      into gs from shared_items i join games g on g.id = i.game where i.col = sc.id;
  else
    if l.kind = 'col' then
      select data->'cols'->l.src into c from libraries where user_id = l.owner;
      if c is null or coalesce(c->>'d', '0') not in ('0', 'false') then return null; end if;
      title := c->>'name';
      lk := jsonb_strip_nulls(jsonb_build_object('cover', c->'cover', 'coverMode', c->'coverMode', 'color', c->'color', 'desc', c->'desc'));
    end if;
    select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('id', v->'rawg', 'n', v->'name', 'a', v->'name_ar', 'y', v->'year', 'i', v->'img', 'p', v->'plats',
        'o', case when l.kind = 'own' then v->'own' end)) order by coalesce((v->>'added')::numeric, 0) desc), '[]'::jsonb)
      into gs from col_games(l.owner, case when l.kind = 'col' then l.src else l.kind end) v;
  end if;
  select jsonb_build_object('name', coalesce(p.display_name, '@' || p.username), 'avatar', p.avatar, 'color', p.color) into who from profiles p where p.id = l.owner;
  return jsonb_build_object('kind', l.kind, 'title', title, 'look', lk, 'who', who, 'games', gs);
end $$;

revoke all on function public.set_look(uuid, text, jsonb), public.make_shared(text, jsonb, bigint[], uuid), public.leave_shared(uuid), public.link_open(text) from public, anon;
grant execute on function public.set_look(uuid, text, jsonb), public.make_shared(text, jsonb, bigint[], uuid), public.leave_shared(uuid) to authenticated;
grant execute on function public.link_open(text) to anon, authenticated;
select (select count(*) from public.games where listed) listed, (select count(*) from public.games) total,
       (select count(*) from pg_policies where tablename in ('links', 'shared_cols', 'shared_members')) rules;
