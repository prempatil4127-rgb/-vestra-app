-- Geofencing phase 2: fixing bad pins from where riders actually finish, and the society in the address JSON.
-- pin_suggestion (the address's owner): when at least 2 trips (orders delivered together count once) among the
-- address's last 5 delivered orders were finished
-- (deliveries.done_location, written by migration 180) 100 m or more from the pin and within 40 m of one of them,
-- their centre is offered as {lat, lng, deliveries}. accept_pin_suggestion moves the pin there and snaps it to its
-- society again. The address JSON says pin_hint, society {id, name, rules, rules_note} and main_gate {lat, lng, name}
-- (the main gate, else any gate), and its ETAs add the society's gate-to-door minutes.

create index if not exists orders_address_idx on public.orders (address_id, delivered_at desc) where delivered_at is not null;

-- The suggestion for an address, whoever asks (callers check the owner).
-- shortcut: "within 40 m of each other" is "within 40 m of the busiest finish point"; with at most 5 points that's
-- what matters, use a real cluster if the window grows.
create or replace function public._pin_suggestion(p_address uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  with a as (select location from addresses where id = p_address),
  -- One point a trip: orders delivered together (combined_with) were finished at one door.
  pts as (
    select distinct on (coalesce(d.combined_with, d.order_id)) d.done_location as pt
    from (select o.id from orders o where o.address_id = p_address and o.delivered_at is not null
          order by o.delivered_at desc limit 5) o
    join deliveries d on d.order_id = o.id and d.done_location is not null
    where not st_dwithin(d.done_location, (select location from a), 100)
    order by coalesce(d.combined_with, d.order_id)),
  best as (
    select p.pt as seed, (select count(*) from pts q where st_dwithin(q.pt, p.pt, 40)) as n from pts p
    order by n desc limit 1),
  members as (select q.pt from pts q, best b where st_dwithin(q.pt, b.seed, 40))
  select jsonb_build_object('lat', round(_lat(c)::numeric, 6), 'lng', round(_lng(c)::numeric, 6), 'deliveries', n)
  from (select st_centroid(st_collect(pt::geometry))::geography as c, count(*)::int as n from members) x
  where n >= 2
$$;

-- The shopper's own address: a better pin, or null.
create or replace function public.pin_suggestion(p_address uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  if not exists (select 1 from addresses where id = p_address and user_id = _uid()) then
    perform _fail('ADDRESS_NOT_FOUND', 'We couldn''t find that address.');
  end if;
  return _pin_suggestion(p_address);
end $$;

-- The shopper takes the suggestion: the pin moves there (its drone pad and society are worked out again). Returns
-- the address.
create or replace function public.accept_pin_suggestion(p_address uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  s jsonb;
  pt geography;
begin
  if not exists (select 1 from addresses where id = p_address and user_id = _uid()) then
    perform _fail('ADDRESS_NOT_FOUND', 'We couldn''t find that address.');
  end if;
  s := _pin_suggestion(p_address);
  if s is null then
    perform _fail('NO_SUGGESTION', 'There''s no better pin for this address.');
  end if;
  pt := _point((s ->> 'lat')::float8, (s ->> 'lng')::float8);
  update addresses set location = pt, drone_pad_id = (_pad_near(pt)).id, updated_at = now() where id = p_address;
  perform _society_snap(p_address);
  return _address_json(p_address);
end $$;

-- 20261125000175_geo_checkout.sql, plus the society: society_id, tower_id, society_info {id, name, rules, rules_note}
-- (society stays the address's own text, which every app shows), main_gate {lat, lng, name}, pin_hint, and the
-- society's gate-to-door minutes in the ETAs.
create or replace function public._address_json(p_id uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'society_id', sc.id, 'tower_id', a.tower_id,
    'society_info', case when sc.id is not null
                         then jsonb_build_object('id', sc.id, 'name', sc.name, 'rules', sc.rules, 'rules_note', sc.rules_note) end,
    'main_gate', (select jsonb_build_object('lat', _lat(gt.location), 'lng', _lng(gt.location), 'name', gt.name)
                  from society_gates gt where gt.society_id = sc.id order by gt.is_main desc, gt.name limit 1),
    'pin_hint', _pin_suggestion(a.id) is not null)
  || jsonb_build_object(
    'id', a.id, 'label', a.label, 'society', a.society, 'tower', a.tower, 'flat', a.flat, 'floor', a.floor,
    'landmark', a.landmark, 'lat', _lat(a.location), 'lng', _lng(a.location), 'is_default', a.is_default,
    'serviceable', z.id is not null and coalesce((g.r ->> 'served')::boolean, false),
    'store_id', z.store_id, 'store_name', s.name, 'eta_min', z.rider_eta_min + w.min + g.eta,
    'eta_max', z.rider_eta_min + w.min + g.eta + _eta_spread_min(w.pressure), 'busy', w.pressure > 0,
    'catalog_eta_min', greatest(z.catalog_eta_min, z.rider_eta_min + w.min + g.eta), 'rider_wait_min', w.min,
    'no_riders', z.store_id is not null and _store_no_riders(z.store_id),
    'store_open', z.store_id is not null and coalesce(_store_open(z.store_id), false),
    'next_open_at', case when z.store_id is not null and not coalesce(_store_hours_open(z.store_id), false)
                         then _next_opening(z.store_id) end,
    'drone_available', pd.id is not null and coalesce(_cfg('drone_enabled')::boolean, false) and not g.no_fly,
    'drone_reason', case when pd.id is not null and g.no_fly then 'no_fly' end,
    'drone_eta_min', pd.drone_eta_min, 'pad_society', pd.society,
    'area_reason', g.r ->> 'area_reason', 'area_msg', g.r ->> 'area_msg', 'ring_min', (g.r ->> 'ring_min')::int,
    'cod_allowed', coalesce((g.r ->> 'cod_allowed')::boolean, true))
  from addresses a
  left join lateral (select * from _zone_at(a.location)) z on true
  left join lateral (select coalesce(_rider_wait_min(z.store_id), 0) as min, _eta_pressure(z.store_id) as pressure) w on true
  left join stores s on s.id = z.store_id
  left join drone_pads pd on pd.id = a.drone_pad_id and pd.is_active
  left join societies sc on sc.id = a.society_id and sc.status = 'approved'
  cross join lateral (select r, coalesce((r ->> 'area_eta')::int, 0) + coalesce((r ->> 'rain_eta')::int, 0)
                                + case when sc.id is not null then coalesce(_society_inside_min(sc.id), 0) else 0 end as eta,
                             coalesce((r ->> 'no_fly')::boolean, false) or (pd.id is not null and _no_fly(z.store_id, pd.location)) as no_fly
                      from (select _pin_rules(z.store_id, a.location, _geo_at(z.store_id)) as r) x) g
  where a.id = p_id
$$;

select public._apply_grants();
