-- Console drill-down: every number on the dashboard opens the orders or riders behind it.

-- Orders list filters: today only, one store, and views matching the dashboard's numbers. Each order also carries
-- its rider, delivery time and cancel reason.
drop function public.ops_orders(public.order_status, text, int, int);
create function public.ops_orders(p_status public.order_status default null, p_query text default null,
                                  p_limit int default 50, p_offset int default 0, p_today boolean default false,
                                  p_store uuid default null, p_view text default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  term text := nullif(lower(trim(p_query)), '');
  today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  perform _ops();
  if p_view is not null and p_view not in ('active', 'late', 'unassigned', 'delivered', 'drone_flying') then
    perform _fail('BAD_VIEW', 'Unknown view.');
  end if;
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', o.id, 'order_no', o.order_no, 'status', o.status, 'store', s.code, 'mode', o.delivery_mode,
      'try_at_door', o.try_at_door, 'payment_method', o.payment_method, 'payment_status', o.payment_status,
      'total', coalesce(o.final_total, o.total), 'placed_at', o.placed_at, 'eta_at', o.eta_at,
      'delivered_at', o.delivered_at, 'cancel_reason', o.cancel_reason,
      'customer', o.address_snapshot ->> 'name', 'phone', o.address_snapshot ->> 'phone',
      'society', o.address_snapshot ->> 'society',
      'delivery_status', d.status, 'rider', (select full_name from profiles where id = d.rider_id))
      order by o.placed_at desc), '[]')
    from (select * from orders x
          where (p_status is null or x.status = p_status)
            and (not p_today or (x.placed_at at time zone 'Asia/Kolkata')::date = today)
            and (p_store is null or x.store_id = p_store)
            and (p_view is null
                 or (p_view = 'active' and x.status in ('confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived', 'trying_on'))
                 -- the same orders the dashboard counts as late
                 or (p_view = 'late' and x.eta_at < now()
                     and x.status in ('confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived'))
                 or (p_view = 'unassigned' and x.status in ('confirmed', 'picking', 'packed')
                     and exists (select 1 from deliveries y where y.order_id = x.id and y.status = 'pending'))
                 or (p_view = 'delivered' and x.status in ('delivered', 'return_requested', 'completed'))
                 or (p_view = 'drone_flying' and exists (select 1 from drone_jobs j where j.order_id = x.id and j.status = 'in_flight')))
            and (term is null or lower(x.order_no) like '%' || term || '%'
                 or coalesce(x.address_snapshot ->> 'phone', '') like '%' || term || '%'
                 or lower(coalesce(x.address_snapshot ->> 'name', '')) like '%' || term || '%')
          order by x.placed_at desc
          limit least(greatest(p_limit, 1), 200) offset greatest(p_offset, 0)) o
    join stores s on s.id = o.store_id
    left join deliveries d on d.order_id = o.id);
end $$;

-- Riders' delivery times over the last p_days days (today = 1): who is slow or late, slowest and latest first.
create function public.ops_rider_times(p_days int default 1) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  since timestamptz := _today_ist() - make_interval(days => least(greatest(p_days, 1), 90) - 1);
begin
  perform _ops();
  return (select coalesce(jsonb_agg(x order by (x ->> 'late')::int desc, (x ->> 'avg_total_min')::numeric desc nulls last,
                                    x ->> 'name'), '[]')
    from (
      select jsonb_build_object(
        'user_id', rp.user_id, 'name', coalesce(p.full_name, 'Rider'), 'phone', p.phone, 'store', s.code,
        'fleet', rp.fleet, 'deliveries', count(d.id),
        -- order placed to delivered, rider pickup to delivered, and accepting to pickup
        'avg_total_min', round(avg(extract(epoch from d.done_at - o.placed_at) / 60)::numeric, 1),
        'avg_ride_min', round(avg(extract(epoch from d.done_at - d.picked_at) / 60)::numeric, 1),
        'avg_pickup_min', round(avg(extract(epoch from d.picked_at - d.assigned_at) / 60)::numeric, 1),
        'late', count(d.id) filter (where o.delivered_at > o.eta_at),
        'skips', (select count(*) from rider_rejections j where j.rider_id = rp.user_id and j.waived_at is null
                  and j.created_at >= since),
        'late_now', (select o2.order_no from deliveries d2 join orders o2 on o2.id = d2.order_id
                     where d2.rider_id = rp.user_id and d2.status in ('assigned', 'picked_up', 'arrived')
                       and o2.eta_at < now() order by o2.eta_at limit 1)) as x
      from rider_profiles rp
      join profiles p on p.id = rp.user_id
      left join stores s on s.id = rp.home_store_id
      left join deliveries d on d.rider_id = rp.user_id and d.status = 'delivered' and d.done_at >= since
      left join orders o on o.id = d.order_id
      where rp.kyc_status = 'approved'
      group by rp.user_id, p.full_name, p.phone, s.code, rp.fleet) t);
end $$;

select public._apply_grants();
