-- Vestra Console: ops & admin pages and the brand portal.

create function public._ops() returns uuid
language sql stable security definer set search_path = public, extensions as $$
  select _require(array['ops', 'admin']::user_role[])
$$;

create function public.list_stores() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'code', code, 'name', name, 'address', address,
                                               'lat', _lat(location), 'lng', _lng(location), 'is_active', is_active,
                                               'opens_at', opens_at, 'closes_at', closes_at) order by code), '[]')
  from stores where _uid() is not null
$$;

-- Ops ------------------------------------------------------------------------

create function public.ops_dashboard() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  perform _ops();
  return jsonb_build_object(
    'today', (select jsonb_build_object(
                'orders', count(*) filter (where status <> 'cancelled'),
                'cancelled', count(*) filter (where status = 'cancelled'),
                'delivered', count(*) filter (where status in ('delivered', 'return_requested', 'completed')),
                'gmv', coalesce(sum(coalesce(final_total, total)) filter (where status <> 'cancelled'), 0),
                'avg_delivery_min', round(avg(extract(epoch from delivered_at - placed_at) / 60)
                                          filter (where delivered_at is not null)::numeric, 1))
              from orders where (placed_at at time zone 'Asia/Kolkata')::date = today),
    'stores', (select coalesce(jsonb_agg(jsonb_build_object(
                 'id', s.id, 'code', s.code, 'name', s.name, 'open', coalesce(_store_open(s.id), false),
                 'queue', (select count(*) from orders where store_id = s.id and status in ('confirmed', 'picking', 'packed')),
                 'on_the_way', (select count(*) from orders where store_id = s.id
                                and status in ('out_for_delivery', 'arrived', 'trying_on')),
                 'late', (select count(*) from orders where store_id = s.id and eta_at < now()
                          and status in ('confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived')),
                 'riders_online', (select count(*) from rider_profiles where home_store_id = s.id and is_online
                                   and last_seen_at > now() - interval '2 minutes')) order by s.code), '[]')
               from stores s),
    'late_orders', (select coalesce(jsonb_agg(jsonb_build_object(
                      'id', o.id, 'order_no', o.order_no, 'status', o.status, 'store', s.code,
                      'minutes_late', ceil(extract(epoch from now() - o.eta_at) / 60)) order by o.eta_at), '[]')
                    from (select * from orders where eta_at < now()
                          and status in ('confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived')
                          order by eta_at limit 20) o join stores s on s.id = o.store_id),
    'drones_in_air', (select count(*) from drone_jobs where status = 'in_flight'),
    'needs_action', jsonb_build_object(
      'refunds', (select count(*) from refunds where status = 'pending_approval'),
      'listings', (select count(*) from products where status = 'in_review'),
      'brands', (select count(*) from brands where status = 'pending'),
      'rider_kyc', (select count(*) from rider_profiles where kyc_status = 'pending'),
      'tickets', (select count(*) from support_tickets where status = 'open'),
      'unassigned', (select count(*) from deliveries d join orders o on o.id = d.order_id
                     where d.status = 'pending' and o.status in ('confirmed', 'picking', 'packed'))));
end $$;

create function public.ops_orders(p_status public.order_status default null, p_query text default null,
                                  p_limit int default 50, p_offset int default 0) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare term text := nullif(lower(trim(p_query)), '');
begin
  perform _ops();
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', o.id, 'order_no', o.order_no, 'status', o.status, 'store', s.code, 'mode', o.delivery_mode,
      'try_at_door', o.try_at_door, 'payment_method', o.payment_method, 'payment_status', o.payment_status,
      'total', coalesce(o.final_total, o.total), 'placed_at', o.placed_at, 'eta_at', o.eta_at,
      'customer', o.address_snapshot ->> 'name', 'phone', o.address_snapshot ->> 'phone',
      'society', o.address_snapshot ->> 'society') order by o.placed_at desc), '[]')
    from (select * from orders
          where (p_status is null or status = p_status)
            and (term is null or lower(order_no) like '%' || term || '%'
                 or coalesce(address_snapshot ->> 'phone', '') like '%' || term || '%'
                 or lower(coalesce(address_snapshot ->> 'name', '')) like '%' || term || '%')
          order by placed_at desc
          limit least(greatest(p_limit, 1), 200) offset greatest(p_offset, 0)) o
    join stores s on s.id = o.store_id);
end $$;

create function public.ops_review_queue() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(product_detail(id) || jsonb_build_object('submitted_at', updated_at)
                                    order by updated_at), '[]')
          from products where status = 'in_review');
end $$;

create function public.ops_review_product(p_product uuid, p_approve boolean, p_note text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare pr products;
begin
  perform _ops();
  if not p_approve and coalesce(trim(p_note), '') = '' then
    perform _fail('NOTE_REQUIRED', 'Tell the brand what to fix.');
  end if;
  update products set status = case when p_approve then 'live'::product_status else 'rejected'::product_status end,
                      review_note = nullif(trim(p_note), '')
  where id = p_product and status = 'in_review' returning * into pr;
  if pr.id is null then
    perform _fail('NOT_IN_REVIEW', 'This listing isn''t waiting for review.');
  end if;
  perform _notify(bu.user_id, 'listing_reviewed',
                  case when p_approve then 'Listing approved' else 'Listing needs changes' end,
                  case when p_approve then pr.title || ' is live.' else pr.title || ': ' || trim(p_note) end,
                  jsonb_build_object('product_id', pr.id))
  from brand_users bu where bu.brand_id = pr.brand_id;
  return jsonb_build_object('status', pr.status);
end $$;

create function public.ops_brands() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'id', b.id, 'name', b.name, 'legal_name', b.legal_name, 'gstin', b.gstin, 'pan', b.pan,
    'commission_pct', b.commission_pct, 'status', b.status, 'created_at', b.created_at,
    'live', (select count(*) from products where brand_id = b.id and status = 'live'),
    'in_review', (select count(*) from products where brand_id = b.id and status = 'in_review'))
    order by b.status, b.name), '[]') from brands b);
end $$;

create function public.ops_set_brand(p_brand uuid, p_status public.brand_status, p_commission numeric default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare b brands;
begin
  perform _ops();
  update brands set status = p_status, commission_pct = coalesce(p_commission, commission_pct)
  where id = p_brand returning * into b;
  if b.id is null then
    perform _fail('BRAND_NOT_FOUND', 'Unknown brand.');
  end if;
  return to_jsonb(b);
end $$;

create function public.ops_riders() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'user_id', r.user_id, 'name', p.full_name, 'phone', p.phone, 'kyc_status', r.kyc_status,
    'vehicle_no', r.vehicle_no, 'store', s.code,
    'online', r.is_online and r.last_seen_at > now() - interval '2 minutes', 'last_seen_at', r.last_seen_at,
    'lat', _lat(r.last_location), 'lng', _lng(r.last_location),
    'active_order', (select o.order_no from deliveries d join orders o on o.id = d.order_id
                     where d.rider_id = r.user_id and d.status in ('assigned', 'picked_up', 'arrived') limit 1),
    'documents', (select coalesce(jsonb_agg(jsonb_build_object('id', k.id, 'type', k.doc_type, 'status', k.status,
                                                                'file_path', k.file_path)), '[]')
                  from kyc_documents k where k.user_id = r.user_id))
    order by r.kyc_status, p.full_name), '[]')
    from rider_profiles r join profiles p on p.id = r.user_id left join stores s on s.id = r.home_store_id);
end $$;

create function public.ops_set_rider_kyc(p_user uuid, p_status public.kyc_status) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops();
begin
  update rider_profiles set kyc_status = p_status,
    is_online = case when p_status = 'approved' then is_online else false end
  where user_id = p_user;
  if not found then
    perform _fail('RIDER_NOT_FOUND', 'Unknown rider.');
  end if;
  update kyc_documents set status = p_status, reviewed_by = uid, reviewed_at = now()
  where user_id = p_user and status = 'pending';
  perform _notify(p_user, 'kyc_reviewed',
                  case when p_status = 'approved' then 'You''re approved' else 'Documents need attention' end,
                  case when p_status = 'approved' then 'Go online to start getting orders.'
                       else 'Open the app to see what to upload again.' end);
  return jsonb_build_object('kyc_status', p_status);
end $$;

create function public.ops_refunds(p_status public.refund_status default 'pending_approval') returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'id', r.id, 'order_id', o.id, 'order_no', o.order_no, 'amount', r.amount, 'reason', r.reason,
    'status', r.status, 'created_at', r.created_at, 'customer', o.address_snapshot ->> 'name')
    order by r.created_at), '[]')
    from refunds r join orders o on o.id = r.order_id where r.status = p_status);
end $$;

create function public.ops_approve_refund(p_refund uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops();
begin
  update refunds set status = 'processing', approved_by = uid where id = p_refund and status = 'pending_approval';
  if not found then
    perform _fail('REFUND_NOT_PENDING', 'This refund isn''t waiting for approval.');
  end if;
  return jsonb_build_object('status', 'processing');
end $$;

-- Gives a phone number a staff role. Works before the person's first login too.
create function public.admin_set_role(p_phone text, p_role public.user_role, p_store_code text default null,
                                      p_brand uuid default null, p_name text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  ph text := regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g');
  pid uuid;
  sid uuid;
begin
  perform _require(array['admin']::user_role[]);
  if length(ph) = 10 then
    ph := '91' || ph;
  end if;
  if ph !~ '^91[6-9][0-9]{9}$' then
    perform _fail('BAD_PHONE', 'Enter a 10-digit Indian mobile number.');
  end if;
  if p_store_code is not null then
    select id into sid from stores where code = upper(p_store_code);
    if sid is null then
      perform _fail('STORE_NOT_FOUND', 'Unknown store code.');
    end if;
  end if;
  if p_role in ('store_staff', 'store_manager', 'rider') and sid is null then
    perform _fail('STORE_REQUIRED', 'Choose a store for this role.');
  end if;
  if p_role = 'brand_user' and not exists (select 1 from brands where id = p_brand) then
    perform _fail('BRAND_REQUIRED', 'Choose a brand for this person.');
  end if;

  select id into pid from profiles where phone = ph;
  if pid is null then
    insert into app_config (key, value) values ('staff_invites', '{}') on conflict (key) do nothing;
    update app_config set value = value || jsonb_build_object(ph, jsonb_strip_nulls(jsonb_build_object(
      'role', p_role, 'store', upper(p_store_code), 'name', p_name,
      'brand', (select name from brands where id = p_brand))))
    where key = 'staff_invites';
    return jsonb_build_object('invited', true);
  end if;

  update profiles set role = p_role, full_name = coalesce(p_name, full_name),
    store_id = case when p_role in ('store_staff', 'store_manager') then sid end
  where id = pid;
  if p_role = 'rider' then
    insert into rider_profiles (user_id, home_store_id) values (pid, sid)
    on conflict (user_id) do update set home_store_id = excluded.home_store_id;
  elsif p_role = 'brand_user' then
    insert into brand_users (brand_id, user_id) values (p_brand, pid) on conflict do nothing;
  end if;
  return jsonb_build_object('invited', false, 'user_id', pid);
end $$;

create function public.ops_zones() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'id', z.id, 'name', z.name, 'store_id', z.store_id, 'store', s.code, 'area', st_asgeojson(z.area)::jsonb,
    'delivery_fee', z.delivery_fee, 'free_delivery_above', z.free_delivery_above, 'rider_eta_min', z.rider_eta_min,
    'is_active', z.is_active, 'area_km2', round((st_area(z.area) / 1e6)::numeric, 2)) order by s.code, z.name), '[]')
    from zones z join stores s on s.id = z.store_id);
end $$;

create function public.ops_save_zone(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  shape geography;
  zid uuid;
begin
  perform _ops();
  begin
    shape := st_setsrid(st_geomfromgeojson(p ->> 'area'), 4326)::geography;
  exception when others then
    perform _fail('BAD_AREA', 'Draw the delivery area again.');
  end;
  if geometrytype(shape::geometry) <> 'POLYGON' or not st_isvalid(shape::geometry) then
    perform _fail('BAD_AREA', 'The area must be one closed shape that doesn''t cross itself.');
  end if;
  if p ->> 'id' is null then
    insert into zones (store_id, name, area, delivery_fee, free_delivery_above, rider_eta_min, is_active)
    values ((p ->> 'store_id')::uuid, p ->> 'name', shape, coalesce((p ->> 'delivery_fee')::bigint, 2900),
            coalesce((p ->> 'free_delivery_above')::bigint, 99900), coalesce((p ->> 'rider_eta_min')::int, 12),
            coalesce((p ->> 'is_active')::boolean, true))
    returning id into zid;
  else
    update zones set store_id = coalesce((p ->> 'store_id')::uuid, store_id), name = coalesce(p ->> 'name', name),
      area = shape, delivery_fee = coalesce((p ->> 'delivery_fee')::bigint, delivery_fee),
      free_delivery_above = coalesce((p ->> 'free_delivery_above')::bigint, free_delivery_above),
      rider_eta_min = coalesce((p ->> 'rider_eta_min')::int, rider_eta_min),
      is_active = coalesce((p ->> 'is_active')::boolean, is_active)
    where id = (p ->> 'id')::uuid returning id into zid;
    if zid is null then
      perform _fail('ZONE_NOT_FOUND', 'Unknown zone.');
    end if;
  end if;
  return (select z from jsonb_array_elements(ops_zones()) z where z ->> 'id' = zid::text);
end $$;

create function public.ops_tickets(p_status public.ticket_status default 'open') returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(to_jsonb(t) || jsonb_build_object(
            'phone', p.phone, 'name', p.full_name, 'order_no', (select order_no from orders where id = t.order_id))
            order by t.updated_at), '[]')
          from support_tickets t join profiles p on p.id = t.user_id where t.status = p_status);
end $$;

create function public.ops_resolve_ticket(p_ticket uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ops();
  update support_tickets set status = 'resolved' where id = p_ticket;
end $$;

create function public.ops_config() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object('key', key, 'value', value, 'is_public', is_public)
                                    order by key), '[]')
          from app_config where key <> 'staff_invites');
end $$;

create function public.ops_set_config(p_key text, p_value jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ops();
  if p_key = 'staff_invites' then
    perform _fail('NOT_ALLOWED', 'Use Users & roles to invite staff.');
  end if;
  update app_config set value = p_value where key = p_key;
  if not found then
    perform _fail('UNKNOWN_SETTING', 'Unknown setting.');
  end if;
  return ops_config();
end $$;

-- Weekly brand settlement: kept items from delivered orders, minus commission, TCS and TDS.
-- Rates come from app_config so a CA can change them without a release.
create function public.run_payouts(p_start date, p_end date) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  tcs_pct numeric := coalesce(_cfg('gst_tcs_pct')::numeric, 0.5);
  tds_pct numeric := coalesce(_cfg('tds_194o_pct')::numeric, 0.1);
begin
  if auth.uid() is not null then
    perform _ops();
  end if;
  if p_end < p_start then
    perform _fail('BAD_PERIOD', 'The end date is before the start date.');
  end if;
  insert into payouts (brand_id, period_start, period_end, gross_sales, commission, tcs, tds, net)
  select b.id, p_start, p_end, g.gross, round(g.gross * b.commission_pct / 100), round(g.gross * tcs_pct / 100),
         round(g.gross * tds_pct / 100),
         g.gross - round(g.gross * b.commission_pct / 100) - round(g.gross * tcs_pct / 100) - round(g.gross * tds_pct / 100)
  from brands b
  join (select p.brand_id, sum(i.unit_price * (i.qty - i.returned_qty))::bigint as gross
        from orders o join order_items i on i.order_id = o.id join skus s on s.id = i.sku_id
        join products p on p.id = s.product_id
        where o.status in ('delivered', 'return_requested', 'completed')
          and (o.delivered_at at time zone 'Asia/Kolkata')::date between p_start and p_end
        group by p.brand_id) g on g.brand_id = b.id
  where g.gross > 0
  on conflict (brand_id, period_start, period_end) do update
    set gross_sales = excluded.gross_sales, commission = excluded.commission, tcs = excluded.tcs,
        tds = excluded.tds, net = excluded.net
    where payouts.status = 'draft';
  return (select coalesce(jsonb_agg(to_jsonb(x) || jsonb_build_object('brand', b.name) order by b.name), '[]')
          from payouts x join brands b on b.id = x.brand_id
          where x.period_start = p_start and x.period_end = p_end);
end $$;

create function public.ops_payouts() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(to_jsonb(x) || jsonb_build_object('brand', b.name)
                                    order by x.period_start desc, b.name), '[]')
          from (select * from payouts order by period_start desc limit 200) x join brands b on b.id = x.brand_id);
end $$;

create function public.ops_mark_payout(p_payout uuid, p_status public.payout_status, p_bank_ref text default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare x payouts;
begin
  perform _ops();
  if p_status = 'paid' and coalesce(trim(p_bank_ref), '') = '' then
    perform _fail('BANK_REF_REQUIRED', 'Enter the bank reference (UTR).');
  end if;
  update payouts set status = p_status, bank_ref = coalesce(nullif(trim(p_bank_ref), ''), bank_ref)
  where id = p_payout returning * into x;
  if x.id is null then
    perform _fail('PAYOUT_NOT_FOUND', 'Unknown payout.');
  end if;
  if p_status = 'paid' then
    perform _notify(bu.user_id, 'payout_paid', 'Payout sent',
                    format('%s for %s to %s. Ref %s.', _rs(x.net), x.period_start, x.period_end, x.bank_ref))
    from brand_users bu where bu.brand_id = x.brand_id;
  end if;
  return to_jsonb(x);
end $$;

-- Brand portal ---------------------------------------------------------------

create function public._brand(p_brand uuid) returns uuid
language plpgsql stable security definer set search_path = public, extensions as $$
declare uid uuid := _uid(); bid uuid;
begin
  if is_ops() and p_brand is not null then
    return p_brand;
  end if;
  select brand_id into bid from brand_users
  where user_id = uid and (p_brand is null or brand_id = p_brand)
  order by created_at limit 1;
  if bid is null then
    perform _fail('NOT_ALLOWED', 'Your account isn''t linked to this brand.');
  end if;
  return bid;
end $$;

create function public.brand_dashboard(p_brand uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare bid uuid := _brand(p_brand);
begin
  return jsonb_build_object(
    'brand', (select jsonb_build_object('id', id, 'name', name, 'status', status, 'commission_pct', commission_pct)
              from brands where id = bid),
    'sales', (select jsonb_build_object(
                'gross_7d', coalesce(sum(i.unit_price * (i.qty - i.returned_qty)) filter (where o.delivered_at > now() - interval '7 days'), 0),
                'gross_30d', coalesce(sum(i.unit_price * (i.qty - i.returned_qty)), 0),
                'units_30d', coalesce(sum(i.qty - i.returned_qty), 0),
                'return_rate_30d', round(coalesce(sum(i.returned_qty)::numeric / nullif(sum(i.qty), 0), 0) * 100, 1))
              from orders o join order_items i on i.order_id = o.id join skus s on s.id = i.sku_id
              join products p on p.id = s.product_id
              where p.brand_id = bid and o.status in ('delivered', 'return_requested', 'completed')
                and o.delivered_at > now() - interval '30 days'),
    'products', (select jsonb_build_object(
                   'live', count(*) filter (where status = 'live'),
                   'in_review', count(*) filter (where status = 'in_review'),
                   'draft', count(*) filter (where status = 'draft'),
                   'rejected', count(*) filter (where status = 'rejected'))
                 from products where brand_id = bid),
    'top', (select coalesce(jsonb_agg(t order by (t ->> 'units')::int desc), '[]') from (
              select jsonb_build_object('title', p.title, 'units', sum(i.qty - i.returned_qty)) as t
              from orders o join order_items i on i.order_id = o.id join skus s on s.id = i.sku_id
              join products p on p.id = s.product_id
              where p.brand_id = bid and o.status in ('delivered', 'return_requested', 'completed')
                and o.delivered_at > now() - interval '30 days'
              group by p.id order by sum(i.qty - i.returned_qty) desc limit 5) x),
    'low_stock', (select count(*) from inventory v join skus s on s.id = v.sku_id join products p on p.id = s.product_id
                  where p.brand_id = bid and p.status = 'live' and s.is_active and v.on_hand - v.reserved <= 2));
end $$;

create function public.brand_products(p_brand uuid default null, p_status public.product_status default null)
returns jsonb language plpgsql stable security definer set search_path = public, extensions as $$
declare bid uuid := _brand(p_brand);
begin
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'id', p.id, 'title', p.title, 'status', p.status, 'review_note', p.review_note, 'category_slug', c.slug,
    'category', c.name, 'description', p.description, 'fabric', p.fabric, 'care', p.care, 'gender', p.gender,
    'occasions', p.occasions, 'hsn_code', p.hsn_code, 'gst_rate', p.gst_rate, 'updated_at', p.updated_at,
    'images', (select coalesce(jsonb_agg(file_path order by sort), '[]') from product_images where product_id = p.id),
    'skus', (select coalesce(jsonb_agg(jsonb_build_object(
               'id', s.id, 'sku_code', s.sku_code, 'size', s.size, 'colour', s.colour, 'colour_hex', s.colour_hex,
               'mrp', s.mrp, 'price', s.price, 'barcode', s.barcode, 'weight_g', s.weight_g, 'is_active', s.is_active,
               'stock', (select coalesce(sum(on_hand - reserved), 0) from inventory where sku_id = s.id))
               order by s.colour, _size_rank(s.size)), '[]')
             from skus s where s.product_id = p.id))
    order by p.updated_at desc), '[]')
    from products p join categories c on c.id = p.category_id
    where p.brand_id = bid and (p_status is null or p.status = p_status));
end $$;

create function public._sku_code(p_product uuid, p_colour text, p_size text) returns text language sql immutable as $$
  select upper(substr(replace(p_product::text, '-', ''), 1, 6) || '-'
               || left(regexp_replace(p_colour, '[^A-Za-z0-9]', '', 'g'), 6) || '-'
               || regexp_replace(p_size, '[^A-Za-z0-9]', '', 'g'))
$$;

create function public.brand_save_product(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  bid uuid := _brand((p ->> 'brand_id')::uuid);
  cat uuid := (select id from categories where slug = p ->> 'category_slug');
  pr products;
  s jsonb;
  keep uuid[] := '{}';
  sid uuid;
begin
  if cat is null then
    perform _fail('BAD_CATEGORY', 'Choose a category.');
  end if;
  if char_length(coalesce(trim(p ->> 'title'), '')) not between 3 and 120 then
    perform _fail('BAD_TITLE', 'The title should be 3 to 120 characters.');
  end if;
  if jsonb_typeof(p -> 'skus') <> 'array' or jsonb_array_length(p -> 'skus') = 0 then
    perform _fail('NO_SIZES', 'Add at least one size and colour.');
  end if;

  begin
    if p ->> 'id' is not null then
      select * into pr from products where id = (p ->> 'id')::uuid and brand_id = bid for update;
      if pr.id is null then
        perform _fail('PRODUCT_NOT_FOUND', 'We couldn''t find that product.');
      end if;
      if pr.status not in ('draft', 'rejected') and not is_ops() then
        perform _fail('LOCKED', 'Products in review or live can only change price and stock here.');
      end if;
      update products set category_id = cat, title = trim(p ->> 'title'), description = p ->> 'description',
        fabric = p ->> 'fabric', care = p ->> 'care', gender = coalesce(p ->> 'gender', 'unisex'),
        occasions = coalesce(array(select jsonb_array_elements_text(p -> 'occasions')), '{}'),
        hsn_code = nullif(p ->> 'hsn_code', ''), gst_rate = coalesce((p ->> 'gst_rate')::numeric, 5),
        status = case when status = 'rejected' then 'draft'::product_status else status end
      where id = pr.id returning * into pr;
    else
      insert into products (brand_id, category_id, title, description, fabric, care, gender, occasions, hsn_code, gst_rate)
      values (bid, cat, trim(p ->> 'title'), p ->> 'description', p ->> 'fabric', p ->> 'care',
              coalesce(p ->> 'gender', 'unisex'), coalesce(array(select jsonb_array_elements_text(p -> 'occasions')), '{}'),
              nullif(p ->> 'hsn_code', ''), coalesce((p ->> 'gst_rate')::numeric, 5))
      returning * into pr;
    end if;

    for s in select * from jsonb_array_elements(p -> 'skus') loop
      if coalesce(trim(s ->> 'size'), '') = '' or coalesce(trim(s ->> 'colour'), '') = '' then
        perform _fail('BAD_SKU', 'Every row needs a size and a colour.');
      end if;
      if coalesce((s ->> 'price')::bigint, 0) <= 0 or coalesce((s ->> 'mrp')::bigint, 0) < (s ->> 'price')::bigint then
        perform _fail('BAD_PRICE', 'Price must be above zero and not more than MRP.');
      end if;
      if s ->> 'id' is not null then
        update skus set size = trim(s ->> 'size'), colour = trim(s ->> 'colour'),
          colour_hex = coalesce(nullif(s ->> 'colour_hex', ''), colour_hex), mrp = (s ->> 'mrp')::bigint,
          price = (s ->> 'price')::bigint, barcode = nullif(trim(s ->> 'barcode'), ''),
          weight_g = coalesce((s ->> 'weight_g')::int, weight_g),
          sku_code = coalesce(nullif(upper(trim(s ->> 'sku_code')), ''), sku_code)
        where id = (s ->> 'id')::uuid and product_id = pr.id returning id into sid;
        if sid is null then
          perform _fail('BAD_SKU', 'One of the sizes doesn''t belong to this product.');
        end if;
      else
        insert into skus (product_id, sku_code, size, colour, colour_hex, mrp, price, barcode, weight_g)
        values (pr.id, coalesce(nullif(upper(trim(s ->> 'sku_code')), ''),
                                _sku_code(pr.id, trim(s ->> 'colour'), trim(s ->> 'size'))),
                trim(s ->> 'size'), trim(s ->> 'colour'), coalesce(nullif(s ->> 'colour_hex', ''), '#888888'),
                (s ->> 'mrp')::bigint, (s ->> 'price')::bigint, nullif(trim(s ->> 'barcode'), ''),
                coalesce((s ->> 'weight_g')::int, 300))
        returning id into sid;
      end if;
      keep := keep || sid;
    end loop;
    if pr.status = 'draft' then
      delete from skus where product_id = pr.id and not (id = any (keep));
    end if;
  exception
    when unique_violation then
      perform _fail('DUPLICATE_CODE', 'Another product already uses one of these SKU codes or barcodes, or a size and colour repeats.');
    when check_violation then
      perform _fail('BAD_VALUE', 'Check the colour code (like #A83A4E), HSN code and GST rate.');
  end;
  return (select x from jsonb_array_elements(brand_products(bid)) x where x ->> 'id' = pr.id::text);
end $$;

create function public.brand_submit_product(p_product uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare bid uuid := _brand(null);
begin
  update products set status = 'in_review', review_note = null
  where id = p_product and brand_id in (select my_brand_ids()) and status = 'draft'
    and exists (select 1 from skus where product_id = p_product);
  if not found then
    perform _fail('CANNOT_SUBMIT', 'Only drafts with at least one size can be sent for review.');
  end if;
  return jsonb_build_object('status', 'in_review', 'brand_id', bid);
end $$;

create function public.brand_update_sku(p_sku uuid, p_price bigint, p_mrp bigint, p_is_active boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare s skus;
begin
  perform _brand(null);
  if p_price is null or p_mrp is null or p_price <= 0 or p_price > p_mrp then
    perform _fail('BAD_PRICE', 'Price must be above zero and not more than MRP.');
  end if;
  update skus set price = p_price, mrp = p_mrp, is_active = coalesce(p_is_active, is_active)
  where id = p_sku and product_id in (select id from products where brand_id in (select my_brand_ids()))
  returning * into s;
  if s.id is null then
    perform _fail('SKU_NOT_FOUND', 'We couldn''t find that size.');
  end if;
  return to_jsonb(s);
end $$;

-- Spreadsheet upload. Checks every row first and imports nothing if any row is wrong.
create function public.brand_bulk_import(p_rows jsonb, p_brand uuid default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  bid uuid := _brand(p_brand);
  errs jsonb := '[]';
  r jsonb;
  n int := 0;
  seen_codes text[] := '{}';
  seen_barcodes text[] := '{}';
  money text := '^[0-9]+(\.[0-9]{1,2})?$';
  g record;
  pid uuid;
  nprod int := 0;
  nsku int := 0;
  code text;
begin
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) = 0 then
    perform _fail('EMPTY_FILE', 'The file has no rows.');
  end if;
  if jsonb_array_length(p_rows) > 1000 then
    perform _fail('FILE_TOO_BIG', 'Upload up to 1,000 rows at a time.');
  end if;

  for r in select * from jsonb_array_elements(p_rows) loop
    n := n + 1;
    if char_length(coalesce(trim(r ->> 'title'), '')) not between 3 and 120 then
      errs := errs || jsonb_build_object('row', n, 'field', 'title', 'message', 'Title should be 3 to 120 characters.');
    end if;
    if not exists (select 1 from categories where slug = r ->> 'category_slug') then
      errs := errs || jsonb_build_object('row', n, 'field', 'category_slug', 'message', 'Unknown category.');
    end if;
    if coalesce(trim(r ->> 'size'), '') = '' or coalesce(trim(r ->> 'colour'), '') = '' then
      errs := errs || jsonb_build_object('row', n, 'field', 'size', 'message', 'Size and colour are required.');
    end if;
    if coalesce(r ->> 'mrp', '') !~ money or coalesce(r ->> 'price', '') !~ money then
      errs := errs || jsonb_build_object('row', n, 'field', 'price', 'message', 'MRP and price must be numbers like 1299 or 1299.50.');
    elsif (r ->> 'price')::numeric <= 0 or (r ->> 'price')::numeric > (r ->> 'mrp')::numeric then
      errs := errs || jsonb_build_object('row', n, 'field', 'price', 'message', 'Price must be above zero and not more than MRP.');
    end if;
    if coalesce(r ->> 'colour_hex', '') <> '' and r ->> 'colour_hex' !~ '^#[0-9A-Fa-f]{6}$' then
      errs := errs || jsonb_build_object('row', n, 'field', 'colour_hex', 'message', 'Colour code should look like #A83A4E.');
    end if;
    if coalesce(r ->> 'hsn_code', '') <> '' and r ->> 'hsn_code' !~ '^[0-9]{4,8}$' then
      errs := errs || jsonb_build_object('row', n, 'field', 'hsn_code', 'message', 'HSN code should be 4 to 8 digits.');
    end if;
    if coalesce(r ->> 'gst_rate', '') <> '' and (r ->> 'gst_rate' !~ money or (r ->> 'gst_rate')::numeric > 28) then
      errs := errs || jsonb_build_object('row', n, 'field', 'gst_rate', 'message', 'GST rate should be between 0 and 28.');
    end if;
    if coalesce(r ->> 'weight_g', '') <> '' and r ->> 'weight_g' !~ '^[1-9][0-9]{0,4}$' then
      errs := errs || jsonb_build_object('row', n, 'field', 'weight_g', 'message', 'Weight should be grams, like 250.');
    end if;
    if coalesce(r ->> 'gender', '') <> '' and r ->> 'gender' not in ('women', 'men', 'unisex') then
      errs := errs || jsonb_build_object('row', n, 'field', 'gender', 'message', 'Gender should be women, men or unisex.');
    end if;
    code := nullif(upper(trim(r ->> 'sku_code')), '');
    if code is not null then
      if code = any (seen_codes) or exists (select 1 from skus where sku_code = code) then
        errs := errs || jsonb_build_object('row', n, 'field', 'sku_code', 'message', 'This SKU code is already used.');
      end if;
      seen_codes := seen_codes || code;
    end if;
    if nullif(trim(r ->> 'barcode'), '') is not null then
      if trim(r ->> 'barcode') = any (seen_barcodes) or exists (select 1 from skus where barcode = trim(r ->> 'barcode')) then
        errs := errs || jsonb_build_object('row', n, 'field', 'barcode', 'message', 'This barcode is already used.');
      end if;
      seen_barcodes := seen_barcodes || trim(r ->> 'barcode');
    end if;
  end loop;

  if jsonb_array_length(errs) > 0 then
    return jsonb_build_object('ok', false, 'errors', (select jsonb_agg(e) from (select e from jsonb_array_elements(errs) e limit 100) t));
  end if;

  begin
    for g in
      select lower(trim(x ->> 'title')) as k, x ->> 'category_slug' as slug, jsonb_agg(x) as rows
      from jsonb_array_elements(p_rows) x group by 1, 2
    loop
      r := g.rows -> 0;
      insert into products (brand_id, category_id, title, description, fabric, care, gender, occasions, hsn_code, gst_rate)
      values (bid, (select id from categories where slug = g.slug), trim(r ->> 'title'), nullif(r ->> 'description', ''),
              nullif(r ->> 'fabric', ''), nullif(r ->> 'care', ''), coalesce(nullif(r ->> 'gender', ''), 'unisex'),
              coalesce(array(select trim(o) from unnest(regexp_split_to_array(coalesce(r ->> 'occasions', ''), '[|,]')) o
                             where trim(o) <> ''), '{}'),
              nullif(r ->> 'hsn_code', ''), coalesce(nullif(r ->> 'gst_rate', '')::numeric, 5))
      returning id into pid;
      nprod := nprod + 1;
      insert into skus (product_id, sku_code, size, colour, colour_hex, mrp, price, barcode, weight_g)
      select pid, coalesce(nullif(upper(trim(x ->> 'sku_code')), ''), _sku_code(pid, trim(x ->> 'colour'), trim(x ->> 'size'))),
             trim(x ->> 'size'), trim(x ->> 'colour'), coalesce(nullif(x ->> 'colour_hex', ''), '#888888'),
             round((x ->> 'mrp')::numeric * 100)::bigint, round((x ->> 'price')::numeric * 100)::bigint,
             nullif(trim(x ->> 'barcode'), ''), coalesce(nullif(x ->> 'weight_g', '')::int, 300)
      from jsonb_array_elements(g.rows) x;
      nsku := nsku + jsonb_array_length(g.rows);
    end loop;
  exception when unique_violation then
    perform _fail('DUPLICATE_CODE', 'A size and colour repeats for the same product, or a code is already used.');
  end;
  return jsonb_build_object('ok', true, 'products', nprod, 'skus', nsku);
end $$;

create function public.brand_create_shipment(p_store uuid, p_items jsonb, p_expected date default null,
                                             p_brand uuid default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  bid uuid := _brand(p_brand);
  shid uuid;
  x record;
begin
  if not exists (select 1 from stores where id = p_store and is_active) then
    perform _fail('STORE_NOT_FOUND', 'Choose a store.');
  end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    perform _fail('NO_ITEMS', 'Add at least one item.');
  end if;
  insert into inbound_shipments (brand_id, store_id, expected_at, created_by)
  values (bid, p_store, p_expected, _uid()) returning id into shid;
  for x in select sku_id, sum(qty)::int as qty from jsonb_to_recordset(p_items) as t(sku_id uuid, qty int) group by sku_id loop
    if x.qty is null or x.qty not between 1 and 500 then
      perform _fail('BAD_QTY', 'Send between 1 and 500 pieces of each size.');
    end if;
    if not exists (select 1 from skus s join products p on p.id = s.product_id where s.id = x.sku_id and p.brand_id = bid) then
      perform _fail('SKU_NOT_FOUND', 'One of these sizes isn''t yours.');
    end if;
    insert into inbound_items (shipment_id, sku_id, qty_expected) values (shid, x.sku_id, x.qty);
  end loop;
  return jsonb_build_object('shipment_id', shid);
end $$;

create function public.brand_shipments(p_brand uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare bid uuid := _brand(p_brand);
begin
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'id', sh.id, 'store', s.name, 'status', sh.status, 'expected_at', sh.expected_at, 'received_at', sh.received_at,
    'created_at', sh.created_at,
    'pieces', (select sum(qty_expected) from inbound_items where shipment_id = sh.id),
    'received', (select sum(qty_received) from inbound_items where shipment_id = sh.id),
    'damaged', (select sum(qty_damaged) from inbound_items where shipment_id = sh.id))
    order by sh.created_at desc), '[]')
    from inbound_shipments sh join stores s on s.id = sh.store_id where sh.brand_id = bid);
end $$;

create function public.brand_inventory(p_brand uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare bid uuid := _brand(p_brand);
begin
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'store', st.code, 'sku_id', s.id, 'sku_code', s.sku_code, 'title', p.title, 'size', s.size, 'colour', s.colour,
    'on_hand', v.on_hand, 'reserved', v.reserved,
    'sold_14d', (select coalesce(-sum(change), 0) from inventory_movements m
                 where m.store_id = v.store_id and m.sku_id = v.sku_id and m.reason = 'dispatch'
                   and m.created_at > now() - interval '14 days'))
    order by st.code, p.title, s.colour, _size_rank(s.size)), '[]')
    from inventory v join skus s on s.id = v.sku_id join products p on p.id = s.product_id
    join stores st on st.id = v.store_id
    where p.brand_id = bid);
end $$;

-- ponytail: two-week sell-through heuristic; replace with the demand forecast in Phase 2.
create function public.brand_suggest_stock(p_store uuid, p_brand uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare bid uuid := _brand(p_brand);
begin
  return (select coalesce(jsonb_agg(x order by (x ->> 'suggested')::int desc), '[]') from (
    select jsonb_build_object('sku_id', s.id, 'sku_code', s.sku_code, 'title', p.title, 'size', s.size,
                              'colour', s.colour, 'available', avail, 'sold_14d', sold,
                              'suggested', greatest(sold - avail, case when sold = 0 and avail = 0 then 2 else 0 end)) as x
    from skus s join products p on p.id = s.product_id
    cross join lateral (
      select coalesce((select on_hand - reserved from inventory where store_id = p_store and sku_id = s.id), 0) as avail,
             coalesce((select -sum(change) from inventory_movements where store_id = p_store and sku_id = s.id
                       and reason = 'dispatch' and created_at > now() - interval '14 days'), 0)::int as sold
    ) t
    where p.brand_id = bid and p.status = 'live' and s.is_active
  ) y where (x ->> 'suggested')::int > 0);
end $$;

create function public.brand_sales(p_days int default 30, p_brand uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare bid uuid := _brand(p_brand);
begin
  return jsonb_build_object(
    'lines', (select coalesce(jsonb_agg(jsonb_build_object(
                'order_no', o.order_no, 'delivered_at', o.delivered_at, 'title', p.title, 'size', s.size,
                'colour', s.colour, 'qty', i.qty, 'returned_qty', i.returned_qty, 'unit_price', i.unit_price)
                order by o.delivered_at desc), '[]')
              from orders o join order_items i on i.order_id = o.id join skus s on s.id = i.sku_id
              join products p on p.id = s.product_id
              where p.brand_id = bid and o.delivered_at > now() - make_interval(days => least(greatest(p_days, 1), 365))),
    'return_reasons', (select coalesce(jsonb_agg(jsonb_build_object('reason', reason, 'count', n) order by n desc), '[]')
                       from (select r.reason, sum(ri.qty) as n from returns r join return_items ri on ri.return_id = r.id
                             join order_items i on i.id = ri.order_item_id join skus s on s.id = i.sku_id
                             join products p on p.id = s.product_id
                             where p.brand_id = bid and r.created_at > now() - make_interval(days => least(greatest(p_days, 1), 365))
                             group by r.reason) t));
end $$;

create function public.brand_payouts(p_brand uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare bid uuid := _brand(p_brand);
begin
  return (select coalesce(jsonb_agg(to_jsonb(x) order by x.period_start desc), '[]') from payouts x where x.brand_id = bid);
end $$;
