-- Возвраты своих клиентов из заказов, которые записаны на другого менеджера.
-- Политики таблицы orders не меняются: такие заказы менеджер видит только через эту функцию, без права правки.
create or replace function public.my_client_returns() returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select coalesce(jsonb_agg(o.data || jsonb_build_object('id', o.id, 'mgr', o.mgr)), '[]'::jsonb)
    from orders o join clients c on c.id = o.client_id
   where my_role() = 'manager' and c.mgr = my_mgr() and o.mgr is distinct from my_mgr()
     and jsonb_array_length(coalesce(o.data->'rets', '[]'::jsonb)) > 0
$$;
revoke all on function public.my_client_returns() from public, anon;
grant execute on function public.my_client_returns() to authenticated;
