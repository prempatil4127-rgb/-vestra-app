-- A store paused within its hours (too busy, or paused by staff) has no "next opening": it's open, just not taking
-- orders for a few minutes. Booking "for when it opens" used to schedule such an order for tomorrow's opening. Now
-- that booking is refused as busy, and a saved address says whether its store is taking orders right now.

create or replace function public._next_opening(p_store uuid) returns timestamptz
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  if coalesce(_store_hours_open(p_store), false) then
    perform _fail('STORE_BUSY', 'Our store near you is very busy right now. Try again in a few minutes.');
  end if;
  return (select ((case when (now() at time zone 'Asia/Kolkata')::time < s.opens_at
                        then (now() at time zone 'Asia/Kolkata')::date
                        else (now() at time zone 'Asia/Kolkata')::date + 1 end) + s.opens_at) at time zone 'Asia/Kolkata'
          from stores s where s.id = p_store);
end $$;

-- 20261030000114_address_next_open.sql, plus store_open.
create or replace function public._address_json(p_id uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'id', a.id, 'label', a.label, 'society', a.society, 'tower', a.tower, 'flat', a.flat, 'floor', a.floor,
    'landmark', a.landmark, 'lat', _lat(a.location), 'lng', _lng(a.location), 'is_default', a.is_default,
    'serviceable', z.id is not null, 'store_id', z.store_id, 'store_name', s.name, 'eta_min', z.rider_eta_min,
    'catalog_eta_min', greatest(z.catalog_eta_min, z.rider_eta_min),
    'store_open', z.store_id is not null and coalesce(_store_open(z.store_id), false),
    'next_open_at', case when z.store_id is not null and not coalesce(_store_hours_open(z.store_id), false)
                         then _next_opening(z.store_id) end,
    'drone_available', pd.id is not null and coalesce(_cfg('drone_enabled')::boolean, false),
    'drone_eta_min', pd.drone_eta_min, 'pad_society', pd.society)
  from addresses a
  left join lateral (select * from _zone_at(a.location)) z on true
  left join stores s on s.id = z.store_id
  left join drone_pads pd on pd.id = a.drone_pad_id and pd.is_active
  where a.id = p_id
$$;

select public._apply_grants();
