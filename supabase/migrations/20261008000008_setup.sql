-- What every environment needs (production included): settings defaults and the category tree,
-- plus console tools to add stores, delivery zones and drone pads without writing SQL.

insert into app_config (key, value, is_public) values
  ('env', '"production"', true),
  ('drone_enabled', 'false', true),
  ('drone_fee', '4900', true),
  ('try_at_door_wait_min', '10', true),
  ('return_window_hours', '24', true),
  ('pay_at_door_max', '1000000', true),
  ('offer_seconds', '20', false),
  ('refund_approval_above', '300000', false),
  ('rider_base_pay', '3500', false),
  ('rider_per_km', '800', false),
  ('arrival_radius_m', '500', false),
  ('payment_timeout_min', '15', false),
  ('gst_tcs_pct', '0.5', false),
  ('tds_194o_pct', '0.1', false),
  ('drone_partner', '"manual"', false),
  ('staff_invites', '{}', false)
on conflict (key) do nothing;

insert into categories (name, slug, sort) values ('Women', 'women', 1), ('Men', 'men', 2), ('Beauty', 'beauty', 3)
on conflict (slug) do nothing;
insert into categories (parent_id, name, slug, sort)
select p.id, c.name, c.slug, c.sort
from (values ('women', 'Dresses', 'women-dresses', 1), ('women', 'Tops', 'women-tops', 2),
             ('women', 'Co-ord sets', 'women-coords', 3), ('women', 'Bottoms', 'women-bottoms', 4),
             ('men', 'T-shirts', 'men-tees', 1), ('men', 'Shirts', 'men-shirts', 2), ('men', 'Bottoms', 'men-bottoms', 3),
             ('beauty', 'Lips', 'beauty-lips', 1), ('beauty', 'Eyes', 'beauty-eyes', 2), ('beauty', 'Skin', 'beauty-skin', 3))
     as c(parent, name, slug, sort)
join categories p on p.slug = c.parent
on conflict (slug) do nothing;

-- Stores ---------------------------------------------------------------------

create function public.ops_save_store(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  sid uuid;
  v_code text := upper(trim(p ->> 'code'));
begin
  perform _ops();
  if v_code !~ '^[A-Z]{3}-[A-Z]{3}-[0-9]{2}$' then
    perform _fail('BAD_CODE', 'Store codes look like PNQ-BAN-01 (city, area, number).');
  end if;
  if coalesce(trim(p ->> 'name'), '') = '' or coalesce(trim(p ->> 'address'), '') = '' then
    perform _fail('NAME_REQUIRED', 'Add the store name and address.');
  end if;
  if p ->> 'id' is null then
    insert into stores (code, name, address, location, opens_at, closes_at)
    values (v_code, trim(p ->> 'name'), trim(p ->> 'address'), _point((p ->> 'lat')::float8, (p ->> 'lng')::float8),
            coalesce((p ->> 'opens_at')::time, '08:00'), coalesce((p ->> 'closes_at')::time, '23:30'))
    returning id into sid;
  else
    update stores set code = v_code, name = trim(p ->> 'name'), address = trim(p ->> 'address'),
      location = _point((p ->> 'lat')::float8, (p ->> 'lng')::float8),
      opens_at = coalesce((p ->> 'opens_at')::time, opens_at), closes_at = coalesce((p ->> 'closes_at')::time, closes_at),
      is_active = coalesce((p ->> 'is_active')::boolean, is_active)
    where id = (p ->> 'id')::uuid returning id into sid;
    if sid is null then
      perform _fail('STORE_NOT_FOUND', 'Unknown store.');
    end if;
  end if;
  return (select s from jsonb_array_elements(list_stores()) s where s ->> 'id' = sid::text);
exception when unique_violation then
  perform _fail('DUPLICATE_CODE', 'Another store already uses this code.');
end $$;

-- A round delivery area around a store. Fine-tuned shapes can be saved later with ops_save_zone.
create function public.ops_add_zone(p_store uuid, p_name text, p_radius_m int, p_delivery_fee bigint default 2900,
                                    p_free_above bigint default 99900, p_eta_min int default 12) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare zid uuid;
begin
  perform _ops();
  if p_radius_m not between 500 and 8000 then
    perform _fail('BAD_RADIUS', 'Pick a radius between 0.5 and 8 km.');
  end if;
  if coalesce(trim(p_name), '') = '' then
    perform _fail('NAME_REQUIRED', 'Name the zone, e.g. Baner-Balewadi.');
  end if;
  insert into zones (store_id, name, area, delivery_fee, free_delivery_above, rider_eta_min)
  select id, trim(p_name), st_buffer(location, p_radius_m)::geography, p_delivery_fee, p_free_above, p_eta_min
  from stores where id = p_store
  returning id into zid;
  if zid is null then
    perform _fail('STORE_NOT_FOUND', 'Unknown store.');
  end if;
  return (select z from jsonb_array_elements(ops_zones()) z where z ->> 'id' = zid::text);
end $$;

-- Drone pads ---------------------------------------------------------------------

create function public.ops_pads() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'id', id, 'society', society, 'partner_pad_ref', partner_pad_ref, 'lat', _lat(location), 'lng', _lng(location),
    'max_payload_g', max_payload_g, 'drone_eta_min', drone_eta_min, 'is_active', is_active,
    'served', exists (select 1 from zones z where z.is_active and st_covers(z.area, location)))
    order by society), '[]') from drone_pads);
end $$;

create function public.ops_save_pad(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare pid uuid;
begin
  perform _ops();
  if coalesce(trim(p ->> 'society'), '') = '' then
    perform _fail('NAME_REQUIRED', 'Add the society or campus name.');
  end if;
  if p ->> 'id' is null then
    insert into drone_pads (society, partner_pad_ref, location, max_payload_g, drone_eta_min)
    values (trim(p ->> 'society'), nullif(trim(p ->> 'partner_pad_ref'), ''),
            _point((p ->> 'lat')::float8, (p ->> 'lng')::float8),
            coalesce((p ->> 'max_payload_g')::int, 2500), coalesce((p ->> 'drone_eta_min')::int, 9))
    returning id into pid;
  else
    update drone_pads set society = trim(p ->> 'society'), partner_pad_ref = nullif(trim(p ->> 'partner_pad_ref'), ''),
      location = _point((p ->> 'lat')::float8, (p ->> 'lng')::float8),
      max_payload_g = coalesce((p ->> 'max_payload_g')::int, max_payload_g),
      drone_eta_min = coalesce((p ->> 'drone_eta_min')::int, drone_eta_min),
      is_active = coalesce((p ->> 'is_active')::boolean, is_active)
    where id = (p ->> 'id')::uuid returning id into pid;
    if pid is null then
      perform _fail('PAD_NOT_FOUND', 'Unknown drone pad.');
    end if;
  end if;
  -- Addresses near the pad can now (or no longer) choose drone delivery.
  update addresses a set drone_pad_id = (_pad_near(a.location)).id
  where st_dwithin(a.location, (select location from drone_pads where id = pid), 400);
  return (select x from jsonb_array_elements(ops_pads()) x where x ->> 'id' = pid::text);
end $$;

select public._apply_grants();
