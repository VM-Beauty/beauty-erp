-- Фото оплаты (чек, скриншот перевода). Файлы лежат в закрытом хранилище pay-photos, пути к ним в payments.data.ph.
-- Владелец и офис видят все фото, менеджер только по своим оплатам и те, что загрузил сам.
insert into storage.buckets(id, name, public, file_size_limit, allowed_mime_types)
values ('pay-photos', 'pay-photos', false, 5242880, array['image/jpeg'])
on conflict (id) do nothing;

create policy "pay photos add" on storage.objects for insert to authenticated
  with check (bucket_id = 'pay-photos' and public.my_role() in ('owner','office','manager'));
create policy "pay photos read" on storage.objects for select to authenticated
  using (bucket_id = 'pay-photos' and (public.my_role() in ('owner','office')
    or (public.my_role() = 'manager' and (owner_id = auth.uid()::text
      or exists (select 1 from public.payments p where p.mgr = public.my_mgr() and p.data->'ph' ? storage.objects.name)))));
create policy "pay photos delete" on storage.objects for delete to authenticated
  using (bucket_id = 'pay-photos' and public.my_role() in ('owner','office'));

-- Менеджер не может менять оплаты, но может прикрепить к своей оплате фото, которое сам загрузил.
create or replace function public.pay_photo_add(pid text, paths text[]) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare r text := my_role(); p payments; res jsonb;
begin
  if r is null or r not in ('owner','office','manager') then raise exception 'Нет доступа'; end if;
  select * into p from payments where id = pid for update;
  if not found then raise exception 'Оплата не найдена'; end if;
  if r = 'manager' and p.mgr is distinct from my_mgr() then raise exception 'Это не ваша оплата'; end if;
  if coalesce(array_length(paths, 1), 0) = 0 or exists (select 1 from unnest(paths) x where not exists (
       select 1 from storage.objects o where o.bucket_id = 'pay-photos' and o.name = x and o.owner_id = auth.uid()::text))
    then raise exception 'Фото не загружено'; end if;
  select coalesce(p.data->'ph', '[]') || coalesce(jsonb_agg(x), '[]') into res
    from unnest(paths) x where not coalesce(p.data->'ph', '[]') ? x;
  if jsonb_array_length(res) > 20 then raise exception 'К одной оплате можно прикрепить не больше 20 фото'; end if;
  update payments set data = data || jsonb_build_object('ph', res) where id = pid;
  return res;
end $$;
revoke all on function public.pay_photo_add(text, text[]) from public, anon;
grant execute on function public.pay_photo_add(text, text[]) to authenticated;
