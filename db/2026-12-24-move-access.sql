-- Перемещать, передавать менеджерам и списывать товар могут только Виталий, Малика и Шодиёхон.
-- Ограничение действует поверх правил по ролям: новый сотрудник любой роли сам такого доступа не получит. Чтение не меняется.
-- Тот же список в приложении: MOVERS в index.html.
create or replace function public.can_move() returns boolean
language sql stable security definer set search_path to 'public' as $$
  select exists(select 1 from public.profiles where id = auth.uid() and active and id in (
    'abaf77c3-1db1-402b-9d75-ebe81b35500c',  -- Виталий
    'b4c0a6e8-f92c-4431-8aa9-561e80b89be3',  -- Малика
    'a72a4a3c-b095-45a9-b337-5afcf9cf0619')) -- Шодиёхон
$$;
revoke all on function public.can_move() from public, anon;
grant execute on function public.can_move() to authenticated;

create policy "movers add"    on public.transfers as restrictive for insert to authenticated with check ((select can_move()));
create policy "movers edit"   on public.transfers as restrictive for update to authenticated using ((select can_move())) with check ((select can_move()));
create policy "movers delete" on public.transfers as restrictive for delete to authenticated using ((select can_move()));
create policy "movers add"    on public.writeoffs as restrictive for insert to authenticated with check ((select can_move()));
create policy "movers edit"   on public.writeoffs as restrictive for update to authenticated using ((select can_move())) with check ((select can_move()));
create policy "movers delete" on public.writeoffs as restrictive for delete to authenticated using ((select can_move()));
