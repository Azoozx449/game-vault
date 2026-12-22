-- upload 4a: sharing fix, case-insensitive usernames, owned/wishlist sharing, friend library without private collections
-- root cause of failed sharing: the read rule checked membership through a function that cannot see the row being inserted
drop policy if exists "cols read" on public.shared_cols;
create policy "cols read" on public.shared_cols for select to authenticated using (owner = auth.uid() or in_col(id));
create unique index if not exists profiles_username_ci on public.profiles (lower(username));

create table if not exists public.lib_shares (
  requester uuid not null default auth.uid() references auth.users(id) on delete cascade,
  addressee uuid not null references auth.users(id) on delete cascade,
  what text not null check (what in ('own', 'wish')),
  status text not null default 'pending' check (status in ('pending', 'accepted')),
  created_at timestamptz default now(),
  primary key (requester, addressee, what), check (requester <> addressee));
alter table public.lib_shares enable row level security;
drop policy if exists "ls read" on public.lib_shares;
create policy "ls read" on public.lib_shares for select to authenticated using (auth.uid() in (requester, addressee));
drop policy if exists "ls ask" on public.lib_shares;
create policy "ls ask" on public.lib_shares for insert to authenticated with check (requester = auth.uid() and status = 'pending');
drop policy if exists "ls accept" on public.lib_shares;
create policy "ls accept" on public.lib_shares for update to authenticated using (addressee = auth.uid()) with check (status = 'accepted');
drop policy if exists "ls stop" on public.lib_shares;
create policy "ls stop" on public.lib_shares for delete to authenticated using (auth.uid() in (requester, addressee));
grant select, insert, update, delete on public.lib_shares to authenticated;

create or replace function public.lib_share_data(w text) returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('user', p.other, 'accts', l.data->'prefs'->'accts',
    'games', (select coalesce(jsonb_agg(v), '[]'::jsonb) from jsonb_each(l.data->'games') e(k, v)
      where coalesce(v->>'d', '0') in ('0', 'false')
        and case when w = 'own' then jsonb_array_length(coalesce(v->'own', '[]'::jsonb)) > 0 else coalesce(v->>'wish', 'false') = 'true' end))), '[]'::jsonb)
  from (select case when requester = auth.uid() then addressee else requester end as other from lib_shares
        where status = 'accepted' and what = w and auth.uid() in (requester, addressee)) p
  join libraries l on l.user_id = p.other;
$$;

create or replace function public.friend_lib(uid uuid) returns jsonb language plpgsql stable security definer set search_path = public as $$
declare d jsonb; keep jsonb := '{}'::jsonb; games jsonb := '{}'::jsonb; k text; c jsonb;
begin
  if not can_view(uid) then return null; end if;
  select data into d from libraries where user_id = uid;
  if d is null then return '{}'::jsonb; end if;
  if uid = auth.uid() then return d; end if;
  for k, c in select * from jsonb_each(coalesce(d->'cols', '{}'::jsonb)) loop
    if coalesce(c->>'d', '0') in ('0', 'false') and (coalesce(c->>'priv', 'false') <> 'true'
       or (c->>'access' = 'all' and is_friend(uid))
       or (jsonb_typeof(c->'access') = 'array' and c->'access' ? auth.uid()::text)) then
      keep := keep || jsonb_build_object(k, c);
    end if;
  end loop;
  select coalesce(jsonb_object_agg(e.k, jsonb_set(e.v, '{cols}', coalesce((select jsonb_agg(x) from jsonb_array_elements_text(coalesce(e.v->'cols', '[]'::jsonb)) x where keep ? x), '[]'::jsonb))), '{}'::jsonb)
    into games from jsonb_each(coalesce(d->'games', '{}'::jsonb)) e(k, v);
  return jsonb_build_object('games', games, 'cols', keep, 'prefs', jsonb_build_object('accts', d->'prefs'->'accts'));
end $$;
drop policy if exists "view others" on public.libraries;
grant execute on function public.lib_share_data(text), public.friend_lib(uuid) to authenticated;
select (select count(*) from pg_policies where tablename = 'lib_shares') ls_rules,
       (select count(*) from pg_indexes where indexname = 'profiles_username_ci') ci_index;
