-- Restock suggestions. For each SKU a store sold in the last 14 days (delivered orders, minus pieces returned): units
-- sold, the daily average, stock available now (on hand minus held for orders), days of cover (available / daily
-- average) and, when cover is under restock_cover_days (3), a suggested order of ceil(daily average × 7) − available,
-- enough for a week. Most urgent (least cover) first. Store staff see their own store; ops see every store.
-- (Unlike the Express list in 20261016000016, which compares stock to a fixed par level, this follows sales.)

insert into app_config (key, value, is_public) values ('restock_cover_days', '3', false) on conflict (key) do nothing;

create function public._restock(p_store uuid)
returns table (sku_id uuid, units int, daily_avg numeric, available int, days_cover numeric, suggested_qty int)
language sql stable security definer set search_path = public, extensions as $$
  with sold as (
    select i.sku_id, sum(i.qty - i.returned_qty)::int as units
    from orders o join order_items i on i.order_id = o.id
    where o.store_id = p_store and o.status in ('delivered', 'return_requested', 'completed')
      and o.placed_at > now() - interval '14 days'
    group by i.sku_id having sum(i.qty - i.returned_qty) > 0
  ), r as (
    select s.sku_id, s.units, s.units / 14.0 as avg, greatest(coalesce(v.on_hand - v.reserved, 0), 0)::int as available
    from sold s left join inventory v on v.store_id = p_store and v.sku_id = s.sku_id
  )
  select r.sku_id, r.units, round(r.avg, 2), r.available, round(r.available / r.avg, 1),
         case when r.available / r.avg < coalesce(_cfg('restock_cover_days')::numeric, 3)
              then greatest(ceil(r.avg * 7)::int - r.available, 0) end
  from r
  order by r.available / r.avg, r.units desc
$$;

create function public._restock_json(p_store uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(_sku_brief(r.sku_id) || jsonb_build_object(
           'units_14d', r.units, 'daily_avg', r.daily_avg, 'available', r.available, 'days_cover', r.days_cover,
           'suggested_qty', r.suggested_qty,
           'store', (select jsonb_build_object('id', id, 'code', code, 'name', name) from stores where id = p_store))
         order by r.days_cover, r.units desc), '[]')
  from _restock(p_store) r
$$;

-- Store staff and managers: their own store (p_store null or their store).
create function public.store_restock_suggestions(p_store uuid default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare sid uuid;
begin
  perform _require(_store_roles());
  sid := my_store_id();
  if sid is null or (p_store is not null and p_store <> sid) then
    perform _fail('NOT_ALLOWED', 'You can only see your own store.');
  end if;
  return jsonb_build_object('cover_days', coalesce(_cfg('restock_cover_days')::numeric, 3), 'items', _restock_json(sid));
end $$;

-- Ops: every active store (or one), most urgent first across stores.
create function public.ops_restock_suggestions(p_store uuid default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return jsonb_build_object(
    'cover_days', coalesce(_cfg('restock_cover_days')::numeric, 3),
    'items', (select coalesce(jsonb_agg(x order by (x ->> 'days_cover')::numeric, (x ->> 'units_14d')::int desc), '[]')
              from stores s cross join lateral jsonb_array_elements(_restock_json(s.id)) x
              where s.is_active and (p_store is null or s.id = p_store)));
end $$;

select public._apply_grants();
