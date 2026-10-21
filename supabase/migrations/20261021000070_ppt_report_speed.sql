-- Vestra Picker: the PPT figures worked out in one pass instead of one lookup per person and day, so Vestra Console's
-- Floor team report stays quick across every store over two months (40 people × 62 days took 1.7 s locally before).
-- The figures are the same as 20261021000068.

-- What PPT is made of, per person and IST day: picked orders and their timings, missed pushes, PNAs and online time.
create function public._ppt_rows(p_people uuid[], p_from date, p_to date)
returns table (person uuid, day date, orders numeric, pieces numeric, taken_s numeric, allowed_s numeric, on_time numeric,
               misses numeric, pna numeric, online_s numeric)
language sql stable security definer set search_path = public, extensions as $$
  with span as (select (p_from::timestamp at time zone 'Asia/Kolkata') as t0,
                       ((p_to + 1)::timestamp at time zone 'Asia/Kolkata') as t1),
  picked as (
    select o.picker_id as person, _ist_day(o.picked_at) as day, count(*) as orders, sum(i.pieces) as pieces,
           sum(extract(epoch from o.picked_at - o.pick_started_at)) as taken_s, sum(o.pick_allowed_s) as allowed_s,
           count(*) filter (where o.pick_on_time) as on_time
    from orders o cross join span
    left join lateral (select coalesce(sum(qty), 0) as pieces from order_items where order_id = o.id) i on true
    where o.picker_id = any(p_people) and o.pick_started_at is not null and o.picked_at >= span.t0 and o.picked_at < span.t1
    group by 1, 2),
  missed as (
    select f.picker_id as person, _ist_day(f.offered_at) as day, count(*) as misses
    from order_offers f cross join span
    where f.picker_id = any(p_people) and f.missed_at is not null and f.offered_at >= span.t0 and f.offered_at < span.t1
    group by 1, 2),
  pnas as (
    select c.by_user as person, _ist_day(c.at) as day, sum(c.qty) as pna
    from order_item_cancellations c cross join span
    where c.by_user = any(p_people) and c.reason = 'pna' and c.at >= span.t0 and c.at < span.t1
    group by 1, 2),
  att as (
    select picker_id as person, a.day, a.online_s
    from attendance_days a where a.picker_id = any(p_people) and a.day between p_from and p_to)
  select person, day, pk.orders, pk.pieces, pk.taken_s, pk.allowed_s, pk.on_time, m.misses, n.pna, a.online_s
  from picked pk full join missed m using (person, day) full join pnas n using (person, day) full join att a using (person, day)
$$;

-- The PPT figures and score from those sums.
create function public._ppt_json(p_orders numeric, p_pieces numeric, p_taken_s numeric, p_allowed_s numeric,
                                 p_on_time numeric, p_misses numeric, p_pna numeric, p_online_s numeric) returns jsonb
language sql immutable as $$
  select jsonb_build_object(
    'orders', o, 'pieces', pc, 'on_time', ot, 'misses', m, 'pna', pn, 'online_s', os,
    'sec_per_piece', round(t / nullif(pc, 0), 1),
    'on_time_pct', round(100.0 * ot / nullif(o + m, 0)),
    'pieces_per_hour', round(pc * 3600.0 / nullif(os, 0), 1),
    'speed', case when o > 0 then round(100 * least(1, al / greatest(t, 1))) end,
    'score', case when o + m > 0
                  then round(50 * case when o > 0 then least(1, al / greatest(t, 1)) else 0 end + 50.0 * ot / (o + m)) end)
  from (select coalesce(p_orders, 0) as o, coalesce(p_pieces, 0) as pc, coalesce(p_taken_s, 0) as t,
               coalesce(p_allowed_s, 0) as al, coalesce(p_on_time, 0) as ot, coalesce(p_misses, 0) as m,
               coalesce(p_pna, 0) as pn, coalesce(p_online_s, 0) as os) x
$$;

-- Same result as 20261021000068, from the rows above.
create or replace function public._ppt(p_person uuid, p_from date, p_to date) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select _ppt_json(sum(orders), sum(pieces), sum(taken_s), sum(allowed_s), sum(on_time), sum(misses), sum(pna), sum(online_s))
  from _ppt_rows(array[p_person], p_from, p_to)
$$;

-- Same as 20261021000068, with every person's days worked out together.
create or replace function public.ops_floor_report(p_from date, p_to date) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 61 then
    perform _fail('BAD_RANGE', 'Pick up to two months.');
  end if;
  return (
    with people as (
      select p.id, p.store_id, p.staff_code, p.full_name, p.role, s.code as store_code
      from profiles p join stores s on s.id = p.store_id where p.role = any(_picker_roles())),
    r as (select * from _ppt_rows((select array_agg(id) from people), p_from, p_to)),
    grid as (
      select p.id as person, g::date as day, a.online_s, a.break_s, a.day as worked,
             r.orders, r.pieces, r.taken_s, r.allowed_s, r.on_time, r.misses, r.pna
      from people p cross join generate_series(p_from, p_to, interval '1 day') g
      left join attendance_days a on a.picker_id = p.id and a.day = g::date
      left join r on r.person = p.id and r.day = g::date),
    per as (
      select person,
             _ppt_json(sum(orders), sum(pieces), sum(taken_s), sum(allowed_s), sum(on_time), sum(misses), sum(pna), sum(online_s))
               as ppt,
             jsonb_agg(jsonb_build_object(
               'day', day, 'online_s', coalesce(online_s, 0), 'break_s', coalesce(break_s, 0),
               'result', case when day = _ist_day() then 'today' when worked is null then 'none'
                              else _attendance_result(online_s) end,
               'ppt', _ppt_json(orders, pieces, taken_s, allowed_s, on_time, misses, pna, online_s)) order by day) as days
      from grid group by person)
    select jsonb_build_object(
      'stores', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'code', s.code, 'name', s.name,
                                                              'city', _city_of(s), 'cluster', s.cluster) order by s.code), '[]')
                 from stores s),
      'people', (select coalesce(jsonb_agg(jsonb_build_object(
                          'id', p.id, 'store_id', p.store_id, 'store_code', p.store_code, 'code', p.staff_code,
                          'name', p.full_name, 'role', p.role, 'ppt', per.ppt, 'days', per.days)
                        order by p.store_code, p.full_name), '[]')
                 from people p join per on per.person = p.id)));
end $$;

select public._apply_grants();
