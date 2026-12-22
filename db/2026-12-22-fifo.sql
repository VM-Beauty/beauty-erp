-- Себестоимость по ФИФО: проданный товар списывается из самых ранних приходов.
-- order_costs.cu: [{pid, cu, l:[{r: id прихода, q: штук, c: цена}]}], cu — средняя цена взятых партий.
-- Партии закрепляются за заказом при продаже и не меняются от правки даты, срока оплаты, цены или статуса.

create table public.backup_order_costs_20261221 as select * from public.order_costs;
alter table public.backup_order_costs_20261221 enable row level security;
revoke all on public.backup_order_costs_20261221 from anon, authenticated;

create table if not exists public.writeoff_costs(
  id text primary key references public.writeoffs(id) on delete cascade,
  cu jsonb not null default '[]'::jsonb);
alter table public.writeoff_costs enable row level security;
revoke all on public.writeoff_costs from anon, authenticated;

-- Состояние склада по партиям. Излишек инвентаризации (отрицательное списание) — отдельная партия 'w:id'.
create or replace function public.fifo_lots(p text)
 returns table(lot text, d text, qty numeric, cu numeric)
 language sql stable security definer set search_path to 'public' as $$
  with rc as (
    select r.id, r.data->>'date' d, sum((i->>'qty')::numeric) q,
           sum((i->>'qty')::numeric*coalesce((i->>'cu')::numeric,0))/nullif(sum((i->>'qty')::numeric),0) cu
      from receipts r, jsonb_array_elements(r.data->'items') i
     where i->>'pid' = p and (i->>'qty')::numeric > 0 group by r.id)
  select id, d, q, cu from rc
  union all
  select 'w:'||w.id, w.data->>'date', -sum((i->>'qty')::numeric),
         coalesce((select rc.cu from rc where rc.d <= w.data->>'date' order by rc.d desc, rc.id desc limit 1),
                  (select rc.cu from rc order by rc.d, rc.id limit 1),
                  (select cost from product_costs where id = p), 0)
    from writeoffs w, jsonb_array_elements(w.data->'items') i
   where i->>'pid' = p and (i->>'qty')::numeric < 0 group by w.id
  order by 2, 1
$$;

create or replace function public.fifo_sync(pids text[]) returns void
 language plpgsql security definer set search_path to 'public' as $$
declare
  p text; lid text[]; lrem numeric[]; lcu numeric[]; fb numeric;
  ck text[]; ci text[]; cq numeric[]; cl jsonb[]; ce jsonb[];
  n int; m int; j int; k int; need numeric; t numeric; x jsonb; nl jsonb; e jsonb;
begin
  perform pg_advisory_xact_lock(hashtext('fifo'));
  foreach p in array (select coalesce(array_agg(distinct u order by u), '{}') from unnest(pids) u where u is not null) loop
    select array_agg(f.lot order by f.d, f.lot), array_agg(f.qty order by f.d, f.lot), array_agg(f.cu order by f.d, f.lot)
      into lid, lrem, lcu from fifo_lots(p) f;
    m := coalesce(array_length(lid,1), 0);
    -- цена для проданного сверх приходов: последний приход, иначе закупочная цена из карточки
    fb := coalesce(case when m > 0 then lcu[m] end, (select cost from product_costs where id = p), 0);

    -- кто расходует товар: заказы и списания, по дате
    select array_agg(z.k order by z.d, z.id), array_agg(z.id order by z.d, z.id),
           array_agg(z.q order by z.d, z.id), array_agg(z.e order by z.d, z.id)
      into ck, ci, cq, ce
      from (
        select 'o' k, o.id, o.data->>'date' d, sum((i->>'qty')::numeric) q,
               (select v from order_costs c, jsonb_array_elements(c.cu) v where c.id = o.id and v->>'pid' = p limit 1) e
          from orders o, jsonb_array_elements(o.data->'items') i
         where i->>'pid' = p and coalesce(o.data->>'status','') <> 'cancel' group by o.id
        union all
        select 'w', w.id, w.data->>'date', sum((i->>'qty')::numeric),
               (select v from writeoff_costs c, jsonb_array_elements(c.cu) v where c.id = w.id and v->>'pid' = p limit 1)
          from writeoffs w, jsonb_array_elements(w.data->'items') i
         where i->>'pid' = p and (i->>'qty')::numeric > 0 group by w.id) z
     where z.q > 0;
    n := coalesce(array_length(ci,1), 0);
    cl := array_fill('[]'::jsonb, array[greatest(n,1)]);

    -- 1) уже закреплённые партии остаются; если товара стало меньше, отпускаем последние взятые
    for j in 1..n loop
      need := cq[j]; nl := '[]';
      for x in select v from jsonb_array_elements(coalesce(ce[j]->'l','[]')) v loop
        k := array_position(lid, x->>'r');
        if k is null then continue; end if;
        t := least(need, (x->>'q')::numeric, lrem[k]);
        if t > 0 then
          nl := nl || jsonb_build_object('r', lid[k], 'q', t, 'c', round(lcu[k],6));
          need := need - t; lrem[k] := lrem[k] - t;
        end if;
      end loop;
      cl[j] := nl; cq[j] := need;
    end loop;

    -- 2) недостающее берём из самых ранних партий с остатком
    k := 1;
    for j in 1..n loop
      while cq[j] > 0 and k <= m loop
        if lrem[k] <= 0 then k := k + 1; continue; end if;
        t := least(cq[j], lrem[k]); lrem[k] := lrem[k] - t; cq[j] := cq[j] - t;
        cl[j] := cl[j] || jsonb_build_object('r', lid[k], 'q', t, 'c', round(lcu[k],6));
      end loop;
      if cq[j] > 0 then cl[j] := cl[j] || jsonb_build_object('r', null, 'q', cq[j], 'c', round(fb,6)); end if;

      select jsonb_build_object('pid', p, 'cu', trim_scale(round(sum((v->>'q')::numeric*(v->>'c')::numeric)/sum((v->>'q')::numeric),6)), 'l', cl[j])
        into e from jsonb_array_elements(cl[j]) v;
      if e is distinct from ce[j] then
        if ck[j] = 'o' then
          insert into order_costs(id, cu) values (ci[j], jsonb_build_array(e))
          on conflict (id) do update set cu =
            (select coalesce(jsonb_agg(v),'[]') from jsonb_array_elements(order_costs.cu) v where v->>'pid' <> p) || excluded.cu;
        else
          insert into writeoff_costs(id, cu) values (ci[j], jsonb_build_array(e))
          on conflict (id) do update set cu =
            (select coalesce(jsonb_agg(v),'[]') from jsonb_array_elements(writeoff_costs.cu) v where v->>'pid' <> p) || excluded.cu;
        end if;
      end if;
    end loop;
  end loop;
end $$;

create or replace function public.fifo_qty(d jsonb) returns jsonb
 language sql immutable set search_path to 'public' as $$
  select coalesce(jsonb_object_agg(pid, q), '{}') from (
    select i->>'pid' pid, sum((i->>'qty')::numeric) q from jsonb_array_elements(coalesce(d->'items','[]')) i
     where coalesce(d->>'status','') <> 'cancel' and i->>'pid' is not null group by 1) z
$$;

-- Себестоимость пересчитывается, только если изменились товары или их количество (или заказ отменён).
create or replace function public.orders_cost_fill() returns trigger
 language plpgsql security definer set search_path to 'public' as $$
declare a jsonb := '{}'; b jsonb := '{}';
begin
  if tg_op <> 'INSERT' then a := fifo_qty(old.data); end if;
  if tg_op <> 'DELETE' then b := fifo_qty(new.data); end if;
  if tg_op = 'UPDATE' and a = b then return null; end if;
  if tg_op <> 'DELETE' then
    insert into order_costs(id, cu) values (new.id, '[]') on conflict (id) do nothing;
    if new.data->>'status' is distinct from 'cancel' then
      update order_costs set cu = (select coalesce(jsonb_agg(v),'[]') from jsonb_array_elements(cu) v where b ? (v->>'pid')) where id = new.id;
    end if;
  end if;
  perform fifo_sync(array(select jsonb_object_keys(a || b)));
  return null;
end $$;

create or replace function public.stock_cost_fill() returns trigger
 language plpgsql security definer set search_path to 'public' as $$
declare a jsonb := '{}'; b jsonb := '{}';
begin
  if tg_op <> 'INSERT' then a := old.data; end if;
  if tg_op <> 'DELETE' then b := new.data; end if;
  if tg_op = 'UPDATE' and a->'items' is not distinct from b->'items' and a->'date' is not distinct from b->'date' then return null; end if;
  perform fifo_sync(array(select i->>'pid' from jsonb_array_elements(coalesce(a->'items','[]') || coalesce(b->'items','[]')) i));
  return null;
end $$;

drop trigger if exists orders_cost_fill on public.orders;
create trigger orders_cost_fill after insert or delete or update of data on public.orders for each row execute function public.orders_cost_fill();
drop trigger if exists receipts_cost_fill on public.receipts;
create trigger receipts_cost_fill after insert or delete or update of data on public.receipts for each row execute function public.stock_cost_fill();
drop trigger if exists writeoffs_cost_fill on public.writeoffs;
create trigger writeoffs_cost_fill after insert or delete or update of data on public.writeoffs for each row execute function public.stock_cost_fill();

-- Для приложения (только владельцу): остаток по партиям и себестоимость списаний.
create or replace function public.fifo_state() returns jsonb
 language sql stable security definer set search_path to 'public' as $$
  select case when public.is_owner() then jsonb_build_object(
    'lots', coalesce((select jsonb_agg(jsonb_build_object('pid',pid,'d',d,'q',q,'c',round(cu,6)) order by pid, d, lot) from (
      select pr.id pid, f.lot, f.d, f.cu, f.qty - coalesce(u.q,0) q
        from products pr cross join lateral fifo_lots(pr.id) f
        left join (select pid, r, sum(q) q from (
            select v->>'pid' pid, y->>'r' r, (y->>'q')::numeric q
              from order_costs c join orders o on o.id = c.id and coalesce(o.data->>'status','') <> 'cancel',
                   jsonb_array_elements(c.cu) v, jsonb_array_elements(coalesce(v->'l','[]')) y
            union all
            select v->>'pid', y->>'r', (y->>'q')::numeric
              from writeoff_costs c, jsonb_array_elements(c.cu) v, jsonb_array_elements(coalesce(v->'l','[]')) y) s
          group by 1,2) u on u.pid = pr.id and u.r = f.lot) z where q > 0), '[]'),
    'wo', coalesce((select jsonb_object_agg(id, cu) from writeoff_costs), '{}')) end
$$;

revoke all on function public.fifo_lots(text), public.fifo_sync(text[]), public.fifo_qty(jsonb),
  public.orders_cost_fill(), public.stock_cost_fill(), public.fifo_state() from public, anon, authenticated;
grant execute on function public.fifo_state() to authenticated;

-- Старые заказы: закрепляем за ними партии, записанная себестоимость должна остаться прежней.
do $$
declare bad int;
begin
  create temp table _old on commit drop as
    select c.id, v->>'pid' pid, (v->>'cu')::numeric cu from order_costs c, jsonb_array_elements(c.cu) v;
  perform fifo_sync(array(select id from products));
  select count(*) into bad from _old o
    left join lateral (select (v->>'cu')::numeric cu from order_costs c, jsonb_array_elements(c.cu) v where c.id = o.id and v->>'pid' = o.pid) k on true
   where k.cu is distinct from o.cu;
  if bad > 0 then raise exception 'ФИФО меняет себестоимость старых заказов: % строк', bad; end if;
end $$;
drop function if exists public.unit_cost(text);
