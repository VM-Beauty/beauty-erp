-- Прайс-лист: владелец загружает файл в «Справочниках», менеджеры скачивают его на «Складе».
-- Файлы лежат в закрытом хранилище price-list, действует самый новый. Загружать и удалять может только владелец.
insert into storage.buckets(id, name, public, file_size_limit, allowed_mime_types)
values ('price-list', 'price-list', false, 52428800, array['application/pdf','application/vnd.ms-excel',
  'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet','application/msword',
  'application/vnd.openxmlformats-officedocument.wordprocessingml.document','image/jpeg','image/png'])
on conflict (id) do nothing;

create policy "price list add" on storage.objects for insert to authenticated
  with check (bucket_id = 'price-list' and public.my_role() = 'owner');
create policy "price list read" on storage.objects for select to authenticated
  using (bucket_id = 'price-list' and public.my_role() in ('owner','office','manager','stock'));
create policy "price list delete" on storage.objects for delete to authenticated
  using (bucket_id = 'price-list' and public.my_role() = 'owner');
