-- upload 7: invitations are accepted or rejected, "not wanted" marks in merged collections, the edit-together kind is archived
-- 1) an invitation waits until the friend answers (people already inside stay inside)
do $$ begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'shared_members' and column_name = 'status') then
    alter table public.shared_members add column status text not null default 'accepted' check (status in ('pending', 'accepted', 'rejected'));
    update public.shared_members m set status = 'pending' from public.shared_cols c where c.id = m.col and c.kind = 'merge' and m.src_col is null;
  end if;
end $$;
alter table public.shared_members alter column status set default 'pending';
-- can look: owner, member, or invited (to preview before answering)
create or replace function public.in_col(cid uuid) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from shared_cols where id = cid and owner = auth.uid())
      or exists (select 1 from shared_members where col = cid and member = auth.uid() and status <> 'rejected');
$$;
-- can change: owner or accepted member
create or replace function public.col_member(cid uuid) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from shared_cols where id = cid and owner = auth.uid())
      or exists (select 1 from shared_members where col = cid and member = auth.uid() and status = 'accepted');
$$;
drop policy if exists "members pick" on public.shared_members;
revoke update on public.shared_members from authenticated;
drop policy if exists "members add" on public.shared_members;
create policy "members add" on public.shared_members for insert to authenticated with check (col_owner(col) = auth.uid() and is_friend(member) and status = 'pending' and src_col is null);
create or replace function public.answer_col(cid uuid, yes boolean, src text) returns text language plpgsql security definer set search_path = public as $$
declare k text; ok boolean;
begin
  select c.kind into k from shared_cols c join shared_members m on m.col = c.id where c.id = cid and m.member = auth.uid() and m.status = 'pending' for update of m;
  if k is null then return null; end if;
  if not yes then update shared_members set status = 'rejected' where col = cid and member = auth.uid(); return 'rejected'; end if;
  if k = 'merge' then
    select src in ('own', 'wish', 'all') or exists (select 1 from libraries where user_id = auth.uid() and data->'cols' ? src) into ok;
    if ok is not true then return null; end if;
  end if;
  update shared_members set status = 'accepted', src_col = case when k = 'merge' then src end where col = cid and member = auth.uid();
  return 'accepted';
end $$;

-- 2) "not wanted": hidden for the person who marks it, shown to the others with their picture
create table if not exists public.col_no (
  col uuid not null references public.shared_cols(id) on delete cascade,
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  game text not null check (length(game) between 1 and 40),
  created_at timestamptz default now(), primary key (col, user_id, game));
alter table public.col_no enable row level security;
drop policy if exists "no read" on public.col_no;
create policy "no read" on public.col_no for select to authenticated using (col_member(col));
drop policy if exists "no add" on public.col_no;
create policy "no add" on public.col_no for insert to authenticated with check (user_id = auth.uid() and col_member(col));
drop policy if exists "no remove" on public.col_no;
create policy "no remove" on public.col_no for delete to authenticated using (user_id = auth.uid());
revoke all on public.col_no from anon, authenticated;
grant select, insert, delete on public.col_no to authenticated;

-- 3) only people inside can change the look or its cover
create or replace function public.set_look(cid uuid, n text, lk jsonb) returns boolean language plpgsql security definer set search_path = public as $$
begin
  update shared_cols set look = coalesce(lk, look), name = coalesce(nullif(trim(n), ''), name)
    where id = cid and col_member(cid) and (kind <> 'view' or owner = auth.uid());
  return found;
end $$;
drop policy if exists "shared cover add" on storage.objects;
create policy "shared cover add" on storage.objects for insert to authenticated with check (bucket_id = 'avatars'
  and case when (storage.foldername(name))[1] = 'shared' then col_member(((storage.foldername(name))[2])::uuid) else false end);
drop policy if exists "shared cover remove" on storage.objects;
create policy "shared cover remove" on storage.objects for delete to authenticated using (bucket_id = 'avatars'
  and case when (storage.foldername(name))[1] = 'shared' then col_member(((storage.foldername(name))[2])::uuid) else false end);
drop policy if exists "links make" on public.links;
create policy "links make" on public.links for insert to authenticated with check (owner = auth.uid()
  and case when kind = 'shared' then col_member(src::uuid) else true end);

create or replace function public.leave_shared(cid uuid) returns text language plpgsql security definer set search_path = public as $$
declare c shared_cols; heir uuid;
begin
  select * into c from shared_cols where id = cid for update;
  if c.id is null or auth.uid() is null or not in_col(cid) then return null; end if;
  delete from col_no where col = cid and user_id = auth.uid();
  delete from links where owner = auth.uid() and kind = 'shared' and src = cid::text;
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

-- 4) games of a merged collection: only from people who accepted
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
      where m.col = cid and m.status = 'accepted' and m.src_col is not null) s;
  end if;
  return res;
end $$;

-- 5) a public link to a merged / view-only collection shows its games too (it was empty)
create or replace function public.link_open(tok text) returns jsonb language plpgsql stable security definer set search_path = public as $$
declare l links; c jsonb; sc shared_cols; gs jsonb; title text; lk jsonb := '{}'::jsonb; who jsonb;
begin
  select * into l from links where id = tok;
  if l.id is null then return null; end if;
  if l.kind = 'shared' then
    select * into sc from shared_cols s where s.id = l.src::uuid
      and (s.owner = l.owner or exists (select 1 from shared_members m where m.col = s.id and m.member = l.owner and m.status = 'accepted'));
    if sc.id is null then return null; end if;
    title := sc.name; lk := sc.look;
    if sc.kind = 'shared' then
      select coalesce(jsonb_agg(jsonb_build_object('id', g.id, 'n', g.name, 'a', g.name_ar, 'y', g.year, 'i', coalesce(g.thumb, g.img), 'p', to_jsonb(g.plats)) order by i.added_at desc), '[]'::jsonb)
        into gs from shared_items i join games g on g.id = i.game where i.col = sc.id;
    else
      select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('id', v->'rawg', 'n', v->'name', 'a', v->'name_ar', 'y', v->'year', 'i', v->'img', 'p', v->'plats')) order by v->>'name'), '[]'::jsonb) into gs from (
        select distinct on (coalesce(x->>'rawg', x->>'id')) x v from (
          select col_games(sc.owner, sc.src_col) x
          union all
          select g from shared_members m, lateral col_games(m.member, m.src_col) g where sc.kind = 'merge' and m.col = sc.id and m.status = 'accepted' and m.src_col is not null) a
        order by coalesce(x->>'rawg', x->>'id')) d;
    end if;
  else
    if l.kind = 'col' then
      select data->'cols'->l.src into c from libraries where user_id = l.owner;
      if c is null or coalesce(c->>'d', '0') not in ('0', 'false') then return null; end if;
      title := c->>'name';
      lk := jsonb_strip_nulls(jsonb_build_object('cover', c->'cover', 'coverMode', c->'coverMode', 'color', c->'color', 'desc', c->'desc', 'cpos', c->'cpos'));
    end if;
    select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('id', v->'rawg', 'n', v->'name', 'a', v->'name_ar', 'y', v->'year', 'i', v->'img', 'p', v->'plats',
        'o', case when l.kind = 'own' then v->'own' end)) order by coalesce((v->>'added')::numeric, 0) desc), '[]'::jsonb)
      into gs from col_games(l.owner, case when l.kind = 'col' then l.src else l.kind end) v;
  end if;
  select jsonb_build_object('name', coalesce(p.display_name, '@' || p.username), 'avatar', p.avatar, 'color', p.color) into who from profiles p where p.id = l.owner;
  return jsonb_build_object('kind', l.kind, 'title', title, 'look', lk, 'who', who, 'games', gs);
end $$;

-- 6) archived: collections that both edit (see archive/01-shared-collections). To bring it back: grant make_shared again and restore the old "cols make" rule
revoke all on function public.make_shared(text, jsonb, bigint[], uuid) from public, anon, authenticated;
drop policy if exists "cols make" on public.shared_cols;
create policy "cols make" on public.shared_cols for insert to authenticated with check (owner = auth.uid() and kind in ('merge', 'view'));

revoke all on function public.answer_col(uuid, boolean, text), public.col_member(uuid) from public, anon;
grant execute on function public.answer_col(uuid, boolean, text), public.col_member(uuid) to authenticated;
select (select count(*) from public.shared_members where status = 'accepted') inside, (select count(*) from public.shared_members where status <> 'accepted') waiting,
       (select count(*) from public.shared_cols where kind = 'shared') old_kind, (select count(*) from pg_policies where tablename in ('shared_members', 'shared_cols', 'col_no', 'links')) rules;
