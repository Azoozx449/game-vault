create or replace function public.keep_alive() returns boolean language sql stable security definer set search_path = '' as 'select exists (select 1 from public.games)';
revoke all on function public.keep_alive() from public;
grant execute on function public.keep_alive() to anon;
