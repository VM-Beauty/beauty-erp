-- Доска задач. mgr: кому задача, by_mgr: кто поставил (id из settings.mgrs).
-- Владелец видит и меняет всё. Сотрудник видит свои задачи и поставленные им, ставит задачи любому.
create table if not exists public.tasks(
  id text primary key,
  mgr text not null,
  by_mgr text not null,
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
alter table public.tasks enable row level security;
revoke all on public.tasks from anon, authenticated;
grant select, insert, update, delete on public.tasks to authenticated;
create policy "owner all" on public.tasks for all to authenticated using (is_owner()) with check (is_owner());
create policy "staff read tasks" on public.tasks for select to authenticated
  using (my_role() in ('manager','office') and my_mgr() in (mgr, by_mgr));
create policy "staff add tasks" on public.tasks for insert to authenticated
  with check (my_role() in ('manager','office') and by_mgr = my_mgr());
create policy "staff edit tasks" on public.tasks for update to authenticated
  using (my_role() in ('manager','office') and my_mgr() in (mgr, by_mgr))
  with check (my_mgr() in (mgr, by_mgr));
create policy "author deletes tasks" on public.tasks for delete to authenticated
  using (my_role() in ('manager','office') and by_mgr = my_mgr());

-- Автор задачи не меняется; исполнитель чужой задачи может только отметить её выполненной.
create or replace function public.tasks_guard() returns trigger language plpgsql set search_path to 'public' as $$
begin
  new.by_mgr := old.by_mgr;
  if auth.uid() is not null and not is_owner() and old.by_mgr is distinct from my_mgr() then
    new.mgr := old.mgr;
    new.data := old.data || jsonb_build_object('done', new.data->'done', 'doneAt', new.data->'doneAt');
  end if;
  return new;
end $$;
revoke all on function public.tasks_guard() from public, anon, authenticated;
create trigger tasks_guard before update on public.tasks for each row execute function public.tasks_guard();
