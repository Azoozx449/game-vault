-- upload 1: scores, catalog listing rule, forgiving Arabic search
alter table public.games
  add column if not exists rating real,
  add column if not exists ratings_count int,
  add column if not exists metacritic int,
  add column if not exists added int,
  add column if not exists scored boolean default false,
  add column if not exists opened boolean default false,
  add column if not exists listed boolean default false;

-- Arabic normalising: also drops alef so "ميتل" matches "ميتال"
create or replace function public.norm_ar(t text) returns text language sql immutable as $$
  select lower(regexp_replace(translate(coalesce(t, ''), 'أإآةىجغ', 'اااهيقق'), '[\s:\-ا]', '', 'g'));
$$;

-- a game shows in the shared catalog when: someone opened / owns it,
-- or it is on a console, or it is a popular PC multiplayer game
create or replace function public.games_listed() returns trigger language plpgsql as $$
begin
  new.listed := coalesce(new.opened, false)
    or coalesce(new.plats, '{}') && array['PlayStation 5','PlayStation 4','Nintendo Switch','Nintendo Switch 2','Xbox Series S/X','Xbox One']
    or ('PC' = any(coalesce(new.plats, '{}')) and coalesce(new.added, 0) >= 50 and exists (
          select 1 from jsonb_array_elements(coalesce(new.meta->'tags', '[]'::jsonb)) t
          where t->>'s' in ('multiplayer','co-op','online-co-op','local-co-op','cooperative','online-multiplayer',
                            'online-pvp','pvp','split-screen','local-multiplayer','mmo','massively-multiplayer')));
  return new;
end $$;
drop trigger if exists games_listed on public.games;
create trigger games_listed before insert or update on public.games
  for each row execute function public.games_listed();

-- games that are in anyone's library count as opened
update public.games g set opened = true
where exists (select 1 from public.libraries l, jsonb_each(l.data->'games') e(k, v)
              where (v->>'rawg')::bigint = g.id and coalesce(v->>'d', '0') in ('0', 'false'));
update public.games set listed = listed; -- recompute every row

create or replace function public.mark_listed(gids bigint[]) returns void
language sql security definer set search_path = public as $$
  update public.games set opened = true where id = any(gids) and not coalesce(opened, false);
$$;
revoke all on function public.mark_listed(bigint[]) from public, anon;
grant execute on function public.mark_listed(bigint[]) to authenticated;

select count(*) total, count(*) filter (where listed) listed, count(*) filter (where opened) opened,
       norm_ar('ميتل قير') = norm_ar('ميتال قير') alef_ok from public.games;
