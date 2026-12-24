-- Доска задач по сотрудникам. Пока доступ только у владельцев; права менеджеров добавим, когда откроем им раздел.
create table if not exists public.tasks(
  id text primary key,
  mgr text not null,
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
alter table public.tasks enable row level security;
revoke all on public.tasks from anon, authenticated;
grant select, insert, update, delete on public.tasks to authenticated;
create policy "owner all" on public.tasks for all to authenticated using (is_owner()) with check (is_owner());
