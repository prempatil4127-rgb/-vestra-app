-- Customer app: a saved address also carries the store's catalogue delivery time, so the app shows the quick time only
-- on Express items and the real time on everything else (the order already used it; the app promised the quick one).

create or replace function public._address_json(p_id uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'id', a.id, 'label', a.label, 'society', a.society, 'tower', a.tower, 'flat', a.flat, 'floor', a.floor,
    'landmark', a.landmark, 'lat', _lat(a.location), 'lng', _lng(a.location), 'is_default', a.is_default,
    'serviceable', z.id is not null, 'store_id', z.store_id, 'store_name', s.name, 'eta_min', z.rider_eta_min,
    'catalog_eta_min', greatest(z.catalog_eta_min, z.rider_eta_min),
    'drone_available', pd.id is not null and coalesce(_cfg('drone_enabled')::boolean, false),
    'drone_eta_min', pd.drone_eta_min, 'pad_society', pd.society)
  from addresses a
  left join lateral (select * from _zone_at(a.location)) z on true
  left join stores s on s.id = z.store_id
  left join drone_pads pd on pd.id = a.drone_pad_id and pd.is_active
  where a.id = p_id
$$;

select public._apply_grants();
