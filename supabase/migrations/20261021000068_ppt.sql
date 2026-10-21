-- Vestra Picker, phase 6 (docs/picker-app-plan.pdf): PPT, picking performance, and the floor reports.
--
-- PPT is worked out from what is already recorded, so there is nothing extra to keep in step:
--   speed    each picked order's time against the pick timer it was given (35s + 25s per extra piece);
--   on time  the share of orders packed before the timer ran out, with missed pushes counted as late.
-- The score out of 100 is half each, as chosen for the picker app (seconds per piece and on-time share). Pieces per
-- hour and PNAs are shown but not scored: quiet hours and missing stock aren't the picker's doing, and scoring PNAs
-- would push people not to mark them.
-- Days are IST. The picker sees today, this week (from Monday) and this month; Store Console's Pickers page shows
-- today and this week; Vestra Console exports attendance and PPT per person and day for payroll.

create function public._ppt(p_person uuid, p_from date, p_to date) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  with picked as (
    select extract(epoch from o.picked_at - o.pick_started_at) as taken_s, o.pick_allowed_s as allowed_s, o.pick_on_time,
           (select coalesce(sum(qty), 0) from order_items where order_id = o.id) as pieces
    from orders o
    where o.picker_id = p_person and o.picked_at is not null and o.pick_started_at is not null
      and _ist_day(o.picked_at) between p_from and p_to),
  x as (
    select count(*) as orders, coalesce(sum(pieces), 0) as pieces, coalesce(sum(taken_s), 0) as taken_s,
           coalesce(sum(allowed_s), 0) as allowed_s, count(*) filter (where pick_on_time) as on_time,
           (select count(*) from order_offers f where f.picker_id = p_person and f.missed_at is not null
              and _ist_day(f.offered_at) between p_from and p_to) as misses,
           (select coalesce(sum(c.qty), 0) from order_item_cancellations c where c.by_user = p_person and c.reason = 'pna'
              and _ist_day(c.at) between p_from and p_to) as pna,
           (select coalesce(sum(online_s), 0) from attendance_days where picker_id = p_person and day between p_from and p_to)
             as online_s
    from picked)
  select jsonb_build_object(
    'orders', orders, 'pieces', pieces, 'on_time', on_time, 'misses', misses, 'pna', pna, 'online_s', online_s,
    'sec_per_piece', round((taken_s / nullif(pieces, 0))::numeric, 1),
    'on_time_pct', round(100.0 * on_time / nullif(orders + misses, 0)),
    'pieces_per_hour', round(pieces * 3600.0 / nullif(online_s, 0), 1),
    'speed', case when orders > 0 then round(100 * least(1, allowed_s / greatest(taken_s, 1))::numeric) end,
    'score', case when orders + misses > 0
                  then round(50 * case when orders > 0 then least(1, allowed_s / greatest(taken_s, 1)) else 0 end
                             + 50.0 * on_time / (orders + misses)) end)
  from x
$$;

-- The signed-in person's PPT: today, this week and this month.
create function public.floor_ppt() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  d date := _ist_day();
begin
  return jsonb_build_object('today', _ppt(uid, d, d), 'week', _ppt(uid, date_trunc('week', d)::date, d),
                            'month', _ppt(uid, date_trunc('month', d)::date, d));
end $$;

-- Vestra Console: attendance and PPT for every floor person, per day and over the range, for payroll.
create function public.ops_floor_report(p_from date, p_to date) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 61 then
    perform _fail('BAD_RANGE', 'Pick up to two months.');
  end if;
  return jsonb_build_object(
    'stores', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'code', s.code, 'name', s.name,
                                                            'city', _city_of(s), 'cluster', s.cluster) order by s.code), '[]')
               from stores s),
    'people', (select coalesce(jsonb_agg(x order by x ->> 'store_code', x ->> 'name'), '[]') from (
      select jsonb_build_object(
        'id', p.id, 'store_id', p.store_id, 'store_code', s.code, 'code', p.staff_code, 'name', p.full_name, 'role', p.role,
        'ppt', _ppt(p.id, p_from, p_to),
        'days', (select jsonb_agg(jsonb_build_object(
                          'day', g::date, 'online_s', coalesce(a.online_s, 0), 'break_s', coalesce(a.break_s, 0),
                          'result', case when g::date = _ist_day() then 'today' when a.day is null then 'none'
                                         else _attendance_result(a.online_s) end,
                          'ppt', _ppt(p.id, g::date, g::date)) order by g)
                 from generate_series(p_from, p_to, interval '1 day') g
                 left join attendance_days a on a.picker_id = p.id and a.day = g::date)) as x
      -- shortcut: one _ppt per person and day, fine for a store's team over two months; precompute if it gets slow.
      from profiles p join stores s on s.id = p.store_id
      where p.role = any(_picker_roles())) t));
end $$;

-- Same as 20261019000039 apart from online time and PPT, for Store Console's Pickers page.
create or replace function public._picker_today(p_picker uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object('packed', count(*), 'avg_pick_s', round(avg(extract(epoch from packed - picking)))::int,
                            'online_s', (select online_s from attendance_days where picker_id = p_picker and day = _ist_day()),
                            'ppt', _ppt(p_picker, _ist_day(), _ist_day()) -> 'score',
                            'ppt_week', _ppt(p_picker, date_trunc('week', _ist_day())::date, _ist_day()) -> 'score')
  from (select o.id,
               (select min(at) from order_events e where e.order_id = o.id and e.kind = 'picking') as picking,
               (select min(at) from order_events e where e.order_id = o.id and e.kind = 'packed') as packed
        from orders o
        where o.packed_by = p_picker and o.placed_at >= _today_ist()) t
$$;

select public._apply_grants();
