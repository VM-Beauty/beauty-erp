-- Журнал действий команды: кто, когда и что сделал. Пишет сама база, поэтому действие нельзя провести мимо журнала.
-- Читает только Виталий. Менять или удалять записи из приложения не может никто.
-- d: n — новые значения, o — прежние (при правке только изменённые поля), x — о чём запись, rp — розничные цены на момент продажи,
--    bf — запись восстановлена из данных, которые были до включения журнала.
create table if not exists public.activity(
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  uid uuid,
  name text not null default '',
  tb text not null,
  act text not null check (act in ('add','edit','del')),
  rid text not null,
  d jsonb not null default '{}'::jsonb
);
create index if not exists activity_at on public.activity(at desc);
alter table public.activity enable row level security;
revoke all on public.activity from public, anon, authenticated;
grant select on public.activity to authenticated;
create policy "vitaliy reads activity" on public.activity for select to authenticated
  using ((select auth.uid()) = 'abaf77c3-1db1-402b-9d75-ebe81b35500c'::uuid and (select is_owner()));

-- Содержимое записи без служебных полей и пустых значений; фото хранится только как отпечаток.
create or replace function public.activity_doc(tb text, r jsonb) returns jsonb
language sql immutable set search_path to 'public' as $$
  select coalesce(jsonb_object_agg(k, case when k in ('img','proto') then to_jsonb(md5(v::text)) else v end), '{}'::jsonb)
    from jsonb_each(coalesce(r->'data','{}'::jsonb)
         || case tb when 'product_costs' then jsonb_build_object('cost', r->'cost')
                    when 'tasks' then jsonb_build_object('mgr', r->'mgr', 'by', r->'by_mgr') else '{}'::jsonb end) e(k, v)
   where k not in ('id','b','edAt','edBy','edN','at','cbE') and v not in ('null','""','false','0','[]','{}')
$$;

create or replace function public.activity_log() returns trigger
language plpgsql security definer set search_path to 'public' as $$
declare u uuid := auth.uid(); o jsonb; n jsonb; f jsonb; dd jsonb := '{}'; r text; oid text; cid text;
begin
  if u is null then return null; end if;  -- служебные операции: курс по расписанию, работы в базе
  if tg_op <> 'INSERT' then o := activity_doc(tg_table_name, to_jsonb(old)); r := old.id; end if;
  if tg_op <> 'DELETE' then n := activity_doc(tg_table_name, to_jsonb(new)); r := new.id; end if;
  f := coalesce(n, o);
  if tg_op = 'UPDATE' then
    select coalesce(jsonb_object_agg(k, v) filter (where n->k is distinct from v), '{}') into o from jsonb_each(o) e(k, v);
    select coalesce(jsonb_object_agg(k, v) filter (where activity_doc(tg_table_name, to_jsonb(old))->k is distinct from v), '{}') into n from jsonb_each(n) e(k, v);
    if o = '{}' and n = '{}' then return null; end if;
  end if;
  cid := case when tg_table_name = 'clients' then r else f->>'clientId' end;
  oid := case when tg_table_name = 'orders' then r else f->>'orderId' end;
  dd := jsonb_strip_nulls(jsonb_build_object('o', o, 'n', n, 'x', jsonb_build_object(
    'no', f->'no', 'name', f->'name', 'sup', f->'sup', 'cat', f->'cat', 't', f->'t', 'usd', f->'usd', 'total', f->'total', 'wh', f->'wh', 'mgr', f->'mgr',
    'cid', cid, 'cn', case when tg_table_name = 'clients' then f->>'name' else (select data->>'name' from clients where id = cid) end,
    'oid', oid, 'ono', case when tg_table_name <> 'orders' then (select data->'no' from orders where id = oid) end)));
  if tg_table_name = 'product_costs' then
    dd := jsonb_set(dd, '{x,name}', coalesce((select data->'name' from products where id = r), '""'));
  end if;
  if tg_table_name = 'orders' and tg_op <> 'DELETE' and n ? 'items' then
    dd := dd || jsonb_build_object('rp', (select coalesce(jsonb_object_agg(p.id, p.data->'price'), '{}') from products p
      where p.id in (select i->>'pid' from jsonb_array_elements(n->'items') i)));
  end if;
  insert into activity(uid, name, tb, act, rid, d)
  values (u, coalesce((select p.name from profiles p where p.id = u), ''), tg_table_name,
          case tg_op when 'INSERT' then 'add' when 'UPDATE' then 'edit' else 'del' end, r, dd);
  return null;
exception when others then
  raise warning 'activity_log %: %', tg_table_name, sqlerrm;  -- сбой журнала не мешает сохранить заказ или оплату
  return null;
end $$;
revoke all on function public.activity_log() from public, anon, authenticated;
revoke all on function public.activity_doc(text, jsonb) from public, anon, authenticated;

do $$ declare t text; begin
  foreach t in array array['orders','payments','clients','products','receipts','suppays','suporders','transfers','writeoffs','expenses','cashmoves','rates','settings','tasks'] loop
    execute format('create trigger activity_log after insert or update or delete on public.%I for each row execute function public.activity_log()', t);
  end loop;
end $$;
-- Себестоимость создаётся вместе с товаром, отдельным действием считается только её изменение.
create trigger activity_log after update on public.product_costs for each row execute function public.activity_log();

-- Что можно восстановить за прошлое (сумма и товары заказа вместе с уже возвращёнными): оформленные заказы с записанным автором и возвраты (их автор раньше не сохранялся).
insert into public.activity(at, uid, name, tb, act, rid, d)
select * from (
  select to_timestamp((o.data->>'at')::numeric / 1000) at, (o.data->>'by')::uuid, coalesce(o.data->>'byN', ''), 'orders', 'add', o.id,
         jsonb_build_object('bf', 1, 'n', activity_doc('orders', to_jsonb(o)) - 'rets' - 'status'
           || jsonb_build_object('total', (o.data->>'total')::numeric + rt.sum, 'items', coalesce(o.data->'items', '[]') || rt.items), 'x', jsonb_build_object('no', o.data->'no', 'total', o.data->'total', 'wh', o.wh, 'mgr', o.mgr, 'cid', o.client_id, 'cn', c.data->>'name', 'oid', o.id))
    from orders o left join clients c on c.id = o.client_id
    cross join lateral (select coalesce(sum((x->>'amount')::numeric), 0) sum, coalesce(jsonb_agg(i) filter (where i is not null), '[]') items
      from jsonb_array_elements(coalesce(o.data->'rets', '[]')) x left join lateral jsonb_array_elements(x->'items') i on true) rt
   where o.data->>'by' ~ '^[0-9a-f-]{36}$' and o.data->>'at' ~ '^\d+$'
  union all
  select ((x->>'date') || ' 12:00+05')::timestamptz, null, '', 'orders', 'edit', o.id,
         jsonb_build_object('bf', 1, 'o', '{}'::jsonb, 'n', jsonb_build_object('rets', jsonb_build_array(x)), 'x', jsonb_build_object('no', o.data->'no', 'total', o.data->'total', 'wh', o.wh, 'mgr', o.mgr, 'cid', o.client_id, 'cn', c.data->>'name', 'oid', o.id))
    from orders o left join clients c on c.id = o.client_id, jsonb_array_elements(coalesce(o.data->'rets', '[]')) x
) z order by 1;
