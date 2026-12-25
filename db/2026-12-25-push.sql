-- Уведомления на телефон: новый заказ, оплата, возврат. Только Виталий, Малика и Шодиёхон.
-- База замечает событие и вызывает функцию push (functions/push/index.ts), та отправляет уведомление на телефоны.
-- Свои действия человеку не приходят. Тот же список людей в приложении: NOTIFY в index.html.
create or replace function public.notify_ids() returns uuid[] language sql immutable set search_path to 'public' as $$
  select array['abaf77c3-1db1-402b-9d75-ebe81b35500c',   -- Виталий
               'b4c0a6e8-f92c-4431-8aa9-561e80b89be3',   -- Малика
               'a72a4a3c-b095-45a9-b337-5afcf9cf0619']::uuid[]  -- Шодиёхон
$$;
create or replace function public.can_notify() returns boolean language sql stable security definer set search_path to 'public' as $$
  select exists(select 1 from profiles where id = auth.uid() and active and id = any(notify_ids()))
$$;

-- Ключи отправки. Из приложения не читаются; пару ключей функция push создаёт сама при первом вызове.
create table public.push_cfg(
  id int primary key default 1 check (id = 1),
  secret text not null default encode(extensions.gen_random_bytes(32), 'hex'),
  pub text,
  priv jsonb
);
insert into public.push_cfg default values;
-- Телефоны и компьютеры, на которых уведомления включены.
create table public.push_subs(
  endpoint text primary key check (endpoint ~ '^https://' and length(endpoint) < 1000),
  uid uuid not null references public.profiles(id) on delete cascade,
  p256dh text not null,
  auth text not null,
  created_at timestamptz not null default now()
);
create index push_subs_uid on public.push_subs(uid);
-- Что присылать: у каждого свои переключатели.
create table public.push_prefs(
  uid uuid primary key references public.profiles(id) on delete cascade,
  ord boolean not null default true,
  pay boolean not null default true,
  ret boolean not null default true
);
alter table public.push_cfg enable row level security;
alter table public.push_subs enable row level security;
alter table public.push_prefs enable row level security;
revoke all on public.push_cfg, public.push_subs, public.push_prefs from public, anon, authenticated;
grant select, update on public.push_cfg to service_role;
grant select, delete on public.push_subs to service_role;
grant select, insert, update on public.push_prefs to authenticated;
create policy "own prefs read" on public.push_prefs for select to authenticated using (uid = (select auth.uid()) and (select can_notify()));
create policy "own prefs add" on public.push_prefs for insert to authenticated with check (uid = (select auth.uid()) and (select can_notify()));
create policy "own prefs edit" on public.push_prefs for update to authenticated using (uid = (select auth.uid()) and (select can_notify())) with check (uid = (select auth.uid()));

create or replace function public.push_state() returns jsonb language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object('key', c.pub, 'ord', coalesce(p.ord, true), 'pay', coalesce(p.pay, true), 'ret', coalesce(p.ret, true))
    from push_cfg c left join push_prefs p on p.uid = auth.uid() where can_notify()
$$;
-- Устройство принадлежит тому, кто вошёл на нём последним.
create or replace function public.push_save(ep text, k text, a text) returns void language plpgsql security definer set search_path to 'public' as $$
begin
  if not can_notify() then raise exception 'Уведомления для этого входа не включены'; end if;
  insert into push_subs(endpoint, uid, p256dh, auth) values (ep, auth.uid(), k, a)
    on conflict (endpoint) do update set uid = excluded.uid, p256dh = excluded.p256dh, auth = excluded.auth;
end $$;
create or replace function public.push_drop(ep text) returns void language sql security definer set search_path to 'public' as $$
  delete from push_subs where endpoint = ep and uid = auth.uid()
$$;

-- Кому отправлять. test: только себе, остальное: всем, кроме автора действия.
create or replace function public.push_targets(kind text, by_uid uuid) returns table(endpoint text, p256dh text, auth text)
language sql stable security definer set search_path to 'public' as $$
  select s.endpoint, s.p256dh, s.auth from push_subs s join profiles f on f.id = s.uid and f.active left join push_prefs p on p.uid = s.uid
   where s.uid = any(notify_ids())
     and case kind when 'test' then s.uid = by_uid
                   when 'ord' then s.uid is distinct from by_uid and coalesce(p.ord, true)
                   when 'pay' then s.uid is distinct from by_uid and coalesce(p.pay, true)
                   when 'ret' then s.uid is distinct from by_uid and coalesce(p.ret, true) else false end
$$;
create or replace function public.push_send(kind text, title text, body text, open text) returns void
language plpgsql security definer set search_path to 'public' as $$
begin
  if not exists(select 1 from push_targets(kind, auth.uid())) then return; end if;
  perform net.http_post(
    url := 'https://znsoqstxracpyjsdvbit.supabase.co/functions/v1/push',
    body := jsonb_build_object('kind', kind, 'by', auth.uid(), 'title', title, 'body', body, 'open', open),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-push-secret', (select secret from push_cfg)),
    timeout_milliseconds := 15000);
end $$;
create or replace function public.push_test() returns void language plpgsql security definer set search_path to 'public' as $$
begin
  if not can_notify() then raise exception 'Уведомления для этого входа не включены'; end if;
  perform push_send('test', 'Уведомления работают', 'Так будут приходить заказы, оплаты и возвраты', '');
end $$;

create or replace function public.push_num(v numeric) returns text language sql immutable set search_path to 'public' as $$
  select replace(rtrim(rtrim(to_char(round(coalesce(v, 0), 2), 'FM999,999,999,990.00'), '0'), '.'), ',', ' ')
$$;
create or replace function public.push_who() returns text language sql stable security definer set search_path to 'public' as $$
  select coalesce((select E'\n' || name from profiles where id = auth.uid()), '')
$$;

-- Сбой уведомления не мешает сохранить заказ или оплату.
create or replace function public.push_orders() returns trigger language plpgsql security definer set search_path to 'public' as $$
declare d jsonb := new.data; x jsonb; cn text;
begin
  if auth.uid() is null then return null; end if;  -- служебные работы в базе
  select data->>'name' into cn from clients where id = new.client_id;
  if tg_op = 'INSERT' then
    -- старые заказы, которые возвращают из резервной копии, не новые
    if d->>'status' = 'cancel' or (d->>'at' ~ '^\d+$' and (d->>'at')::numeric / 1000 < extract(epoch from now()) - 86400) then return null; end if;
    perform push_send('ord', 'Новый заказ №' || coalesce(d->>'no', '') || ' · ' || push_num((d->>'total')::numeric) || ' $',
      concat_ws(' · ', cn, case new.wh when 'na' then 'Natural Aesthetic' when 'vm' then 'VM Beauty' end) || push_who(), 'o:' || new.id);
  elsif jsonb_array_length(coalesce(d->'rets', '[]')) > jsonb_array_length(coalesce(old.data->'rets', '[]')) then
    x := d->'rets'->-1;
    perform push_send('ret', 'Возврат ' || push_num((x->>'amount')::numeric) || ' $ · заказ №' || coalesce(d->>'no', ''),
      concat_ws(' · ', cn, (select string_agg(coalesce(p.data->>'name', 'товар') || ' × ' || (i->>'qty'), ', ')
        from jsonb_array_elements(coalesce(x->'items', '[]')) i left join products p on p.id = i->>'pid')) || push_who(), 'o:' || new.id);
  end if;
  return null;
exception when others then raise warning 'push_orders: %', sqlerrm; return null;
end $$;
create trigger push_orders after insert or update of data on public.orders for each row execute function public.push_orders();

-- Оплата несколькими способами сохраняется одной командой и приходит одним уведомлением. Списание бонусов оплатой не считается.
create or replace function public.push_payments() returns trigger language plpgsql security definer set search_path to 'public' as $$
declare g record;
begin
  if auth.uid() is null then return null; end if;
  for g in select n.client_id cid, nullif(n.order_id, '') oid, sum((n.data->>'usd')::numeric) usd, sum((n.data->>'amount')::numeric) amt,
                  bool_and(n.data->>'cur' = 'UZS') uzs, string_agg(distinct n.data->>'method', ', ') ms
             from new_rows n where n.data->>'method' is distinct from 'Бонусы' and (n.data->>'usd')::numeric > 0 group by 1, 2 limit 5 loop
    perform push_send('pay', 'Оплата ' || case when g.uzs then push_num(g.amt) || ' сум (' || push_num(g.usd) || ' $)' else push_num(g.usd) || ' $' end,
      concat_ws(' · ', (select data->>'name' from clients where id = g.cid), (select 'заказ №' || (data->>'no') from orders where id = g.oid), g.ms) || push_who(),
      coalesce('o:' || (select id from orders where id = g.oid), 'c:' || g.cid));
  end loop;
  return null;
exception when others then raise warning 'push_payments: %', sqlerrm; return null;
end $$;
create trigger push_payments after insert on public.payments referencing new table as new_rows for each statement execute function public.push_payments();

revoke all on function public.notify_ids(), public.can_notify(), public.push_state(), public.push_save(text,text,text), public.push_drop(text), public.push_test(),
  public.push_targets(text,uuid), public.push_send(text,text,text,text), public.push_num(numeric), public.push_who(), public.push_orders(), public.push_payments() from public, anon, authenticated;
grant execute on function public.can_notify(), public.push_state(), public.push_save(text,text,text), public.push_drop(text), public.push_test() to authenticated;
grant execute on function public.push_targets(text,uuid) to service_role;
