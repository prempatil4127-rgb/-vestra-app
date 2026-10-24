-- Size exchange, photo reviews and the appearance setting.

-- Exchange: swap a delivered piece for another size or colour of the same item at the same price, within the return
-- window. The old piece goes back through the normal return (no refund when it arrives); the new one goes out as a
-- free rider order linked to the first.
alter table public.orders add column exchange_of uuid references public.orders (id);
alter table public.returns add column exchange_order_id uuid references public.orders (id);

create function public.request_exchange(p_order uuid, p_order_item uuid, p_sku uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  o orders;
  i order_items;
  was skus;
  s skus;
  n orders;
  rid uuid;
  mins int;
begin
  select * into o from orders where id = p_order and customer_id = uid for update;
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  if o.status <> 'delivered'
     or o.delivered_at < now() - make_interval(hours => coalesce(_cfg('return_window_hours')::int, 24)) then
    perform _fail('RETURN_CLOSED', 'Exchanges are open for 24 hours after delivery.');
  end if;
  select * into i from order_items where id = p_order_item and order_id = o.id;
  if i.id is null or i.qty - i.returned_qty < 1 then
    perform _fail('BAD_RETURN_ITEM', 'This piece can''t be exchanged.');
  end if;
  select * into was from skus where id = i.sku_id;
  select * into s from skus where id = p_sku and product_id = was.product_id and is_active;
  if s.id is null or s.id = was.id then
    perform _fail('PICK_ANOTHER_SIZE', 'Pick a different size or colour of the same piece.');
  end if;
  if s.price <> i.unit_price then
    perform _fail('SIZE_PRICE_DIFFERS', 'That size has a different price. Return this one and order the size you want.');
  end if;
  update inventory set reserved = reserved + 1 where store_id = o.store_id and sku_id = s.id and on_hand - reserved >= 1;
  if not found then
    perform _fail('OUT_OF_STOCK', 'That size is sold out at your store right now.');
  end if;

  insert into returns (order_id, kind, reason) values (o.id, 'after_delivery', format('Exchange for %s %s', s.colour, s.size))
  returning id into rid;
  insert into return_items (return_id, order_item_id, qty) values (rid, i.id, 1);
  perform _set_status(o.id, array['delivered']::order_status[], 'return_requested');

  select rider_eta_min into mins from zones where id = o.zone_id;
  insert into orders (customer_id, store_id, zone_id, address_id, address_snapshot, delivery_mode, try_at_door,
                      payment_method, payment_status, subtotal, delivery_fee, discount, total, eta_at, exchange_of)
  values (o.customer_id, o.store_id, o.zone_id, o.address_id, o.address_snapshot, 'rider', false,
          'pay_at_door', 'paid', s.price, 0, s.price, 0, now() + make_interval(mins => coalesce(mins, 30)), o.id)
  returning * into n;
  insert into order_items (order_id, sku_id, qty, unit_price) values (n.id, s.id, 1, s.price);
  insert into deliveries (order_id, mode, otp) values (n.id, 'rider', _otp());
  update returns set exchange_order_id = n.id where id = rid;
  perform _confirm(n.id);
  perform _notify(uid, 'exchange_booked', 'Exchange booked',
                  format('Size %s is on its way as %s. Keep the old piece ready: we''ll collect it within 24 hours.',
                         s.size, n.order_no),
                  jsonb_build_object('order_id', n.id));
  return jsonb_build_object('order_id', n.id, 'order_no', n.order_no);
end $$;

-- Photo reviews. One review per piece bought, after delivery; photos are paths in the public reviews bucket.
create table public.reviews (
  id uuid primary key default gen_random_uuid(),
  order_item_id uuid not null unique references public.order_items (id) on delete cascade,
  product_id uuid not null references public.products (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  rating smallint not null check (rating between 1 and 5),
  body text check (char_length(body) <= 1000),
  photos text[] not null default '{}' check (cardinality(photos) <= 4),
  hidden boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index reviews_product_idx on public.reviews (product_id, created_at desc) where not hidden;
alter table public.reviews enable row level security;
create policy reviews_read on public.reviews for select using (not hidden or user_id = _uid());

create function public.write_review(p_order_item uuid, p_rating int, p_body text default null, p_photos text[] default '{}')
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  pid uuid;
begin
  select k.product_id into pid from order_items i join orders o on o.id = i.order_id join skus k on k.id = i.sku_id
  where i.id = p_order_item and o.customer_id = uid and o.status in ('delivered', 'completed', 'return_requested');
  if pid is null then
    perform _fail('CANT_REVIEW', 'You can review pieces once they''re delivered.');
  end if;
  if p_rating is null or p_rating not between 1 and 5 then
    perform _fail('BAD_RATING', 'Pick 1 to 5 stars.');
  end if;
  if cardinality(coalesce(p_photos, '{}')) > 4 then
    perform _fail('TOO_MANY_PHOTOS', 'Add up to 4 photos.');
  end if;
  -- Photos must be the reviewer's own uploads.
  if exists (select 1 from unnest(coalesce(p_photos, '{}')) ph where ph not like uid::text || '/%') then
    perform _fail('BAD_PHOTO', 'Upload the photo again and retry.');
  end if;
  insert into reviews (order_item_id, product_id, user_id, rating, body, photos)
  values (p_order_item, pid, uid, p_rating, nullif(trim(p_body), ''), coalesce(p_photos, '{}'))
  on conflict (order_item_id) do update
    set rating = excluded.rating, body = excluded.body, photos = excluded.photos, updated_at = now();
  return jsonb_build_object('ok', true);
end $$;

-- The shopper's own stars for the pieces of one order, so the order page can ask for the rest.
create function public.my_order_reviews(p_order uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object('order_item_id', r.order_item_id, 'rating', r.rating)), '[]')
  from reviews r join order_items i on i.id = r.order_item_id join orders o on o.id = i.order_id
  where o.id = p_order and o.customer_id = _uid()
$$;

create function public._rating(p_product uuid) returns jsonb language sql stable as $$
  select case when count(*) = 0 then null
              else jsonb_build_object('avg', round(avg(rating)::numeric, 1), 'count', count(*)) end
  from reviews where product_id = p_product and not hidden
$$;

-- Reviews of a product: photo reviews first, then newest. Shows first names only.
create function public.product_reviews(p_product uuid, p_limit int default 20) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'rating', _rating(p_product),
    'stars', (select jsonb_object_agg(rating, n) from (select rating, count(*) as n from reviews
              where product_id = p_product and not hidden group by rating) x),
    'items', (select coalesce(jsonb_agg(jsonb_build_object(
                'rating', r.rating, 'body', r.body, 'photos', r.photos, 'size', k.size, 'created_at', r.created_at,
                'name', coalesce(split_part(trim(p.full_name), ' ', 1), 'A shopper'))
                order by cardinality(r.photos) > 0 desc, r.created_at desc), '[]')
              from (select * from reviews where product_id = p_product and not hidden
                    order by cardinality(photos) > 0 desc, created_at desc limit least(greatest(p_limit, 1), 50)) r
              join profiles p on p.id = r.user_id
              join order_items i on i.id = r.order_item_id join skus k on k.id = i.sku_id))
$$;

-- Appearance: follow the phone, or always light or dark. Kept on the profile so it follows the shopper.
alter table public.profiles add column appearance text not null default 'system'
  check (appearance in ('system', 'light', 'dark'));

create function public.set_appearance(p_appearance text) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  if p_appearance not in ('system', 'light', 'dark') then
    perform _fail('BAD_APPEARANCE', 'Pick system, light or dark.');
  end if;
  update profiles set appearance = p_appearance where id = _uid();
end $$;

-- 20261019000041_shelves.sql, plus exchanges: the old piece comes back, nothing is refunded.
create or replace function public.store_receive_return(p_return uuid, p_grades jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  r returns;
  o orders;
  x record;
  amt bigint := 0;
  rid uuid;
begin
  select ret.* into r from returns ret join orders ord on ord.id = ret.order_id
  where ret.id = p_return and ord.store_id = my_store_id() for update of ret;
  if r.id is null or r.status <> 'requested' then
    perform _fail('RETURN_NOT_FOUND', 'This return isn''t waiting at your store.');
  end if;
  select * into o from orders where id = r.order_id;

  for x in select * from jsonb_to_recordset(p_grades) as t(return_item_id uuid, grade return_grade) loop
    update return_items set grade = x.grade where id = x.return_item_id and return_id = r.id;
    if not found or x.grade is null then
      perform _fail('BAD_GRADE', 'Grade every returned piece.');
    end if;
  end loop;
  if exists (select 1 from return_items where return_id = r.id and grade is null) then
    perform _fail('BAD_GRADE', 'Grade every returned piece.');
  end if;

  for x in select ri.qty, i.sku_id, i.unit_price, ri.grade
           from return_items ri join order_items i on i.id = ri.order_item_id where ri.return_id = r.id loop
    if x.grade in ('resell', 'refresh') then
      insert into inventory (store_id, sku_id, on_hand) values (o.store_id, x.sku_id, x.qty)
      on conflict (store_id, sku_id) do update set on_hand = inventory.on_hand + excluded.on_hand;
      insert into inventory_movements (store_id, sku_id, change, reason, ref_id, by_user)
      values (o.store_id, x.sku_id, x.qty, 'return', r.id, uid);
    end if;
    amt := amt + x.unit_price * x.qty;
  end loop;

  if r.exchange_order_id is not null then
    update order_items i set returned_qty = i.returned_qty + ri.qty
    from return_items ri where ri.return_id = r.id and ri.order_item_id = i.id;
    update returns set status = 'closed', received_at = now() where id = r.id;
    if o.status = 'return_requested' then
      perform _set_status(o.id, array['return_requested']::order_status[], 'completed');
    end if;
    perform _notify(o.customer_id, 'exchange_done', 'Exchange done',
                    format('We got the old piece from %s back. Enjoy the new size!', o.order_no),
                    jsonb_build_object('order_id', o.id));
    amt := 0;
  elsif r.kind = 'after_delivery' then
    update order_items i set returned_qty = i.returned_qty + ri.qty
    from return_items ri where ri.return_id = r.id and ri.order_item_id = i.id;
    rid := _refund(o.id, amt, 'Returned after delivery');
    update returns set status = 'refunded', received_at = now(), refund_id = rid where id = r.id;
    if o.status = 'return_requested' then
      perform _set_status(o.id, array['return_requested']::order_status[], 'completed');
    end if;
    perform _notify(o.customer_id, 'refund_started', 'Refund started',
                    format('We got your return for %s. %s is on its way back to you.', o.order_no, _rs(amt)),
                    jsonb_build_object('order_id', o.id));
  else
    update returns set status = 'closed', received_at = now() where id = r.id;
  end if;
  return jsonb_build_object('status', (select status from returns where id = r.id), 'refund', amt);
end $$;
-- 20261024000087_size_chart_alerts.sql, plus the star rating.
create or replace function public.product_detail(p_product uuid, p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare r jsonb;
begin
  select jsonb_build_object(
    'id', p.id, 'title', p.title, 'description', p.description, 'fabric', p.fabric, 'care', p.care,
    'gender', p.gender, 'occasions', p.occasions, 'status', p.status, 'is_express', p.is_express, 'brand', b.name, 'category', c.name,
    'category_slug', c.slug, 'size_chart', _size_chart(c.id), 'rating', _rating(p.id),
    'images', (select coalesce(jsonb_agg(i.file_path order by i.sort), '[]') from product_images i where i.product_id = p.id),
    'skus', (select coalesce(jsonb_agg(jsonb_build_object(
               'id', s.id, 'size', s.size, 'colour', s.colour, 'colour_hex', s.colour_hex, 'price', s.price,
               'mrp', s.mrp, 'available', least(greatest(coalesce(v.on_hand - v.reserved, 0), 0), 5),
               'alert', exists (select 1 from stock_alerts a where a.sku_id = s.id and a.store_id = p_store and a.user_id = _uid()))
               order by s.colour, _size_rank(s.size), s.size), '[]')
             from skus s left join inventory v on v.sku_id = s.id and v.store_id = p_store
             where s.product_id = p.id and s.is_active))
  into r
  from products p join brands b on b.id = p.brand_id join categories c on c.id = p.category_id
  where p.id = p_product
    and ((p.status = 'live' and b.status = 'approved') or is_ops() or p.brand_id in (select my_brand_ids()));
  if r is null then
    perform _fail('PRODUCT_NOT_FOUND', 'This item isn''t available any more.');
  end if;
  return r;
end $$;
-- 20261024000089_wallet_gift_referral.sql, plus which order an exchange came from.
create or replace function public.order_detail(p_order uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  o orders;
  d deliveries;
  window_h int := coalesce(_cfg('return_window_hours')::int, 24);
begin
  select * into o from orders where id = p_order and (customer_id = uid or is_ops());
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  select * into d from deliveries where order_id = o.id;
  return jsonb_build_object(
    'id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_mode', o.delivery_mode,
    'try_at_door', o.try_at_door, 'payment_method', o.payment_method, 'payment_status', o.payment_status,
    'subtotal', o.subtotal, 'delivery_fee', o.delivery_fee, 'surge_fee', o.surge_fee, 'discount', o.discount,
    'total', o.total, 'final_total', o.final_total, 'coupon_code', o.coupon_code, 'eta_at', o.eta_at,
    'placed_at', o.placed_at, 'confirmed_at', o.confirmed_at, 'delivered_at', o.delivered_at,
    'cancelled_at', o.cancelled_at, 'cancel_reason', o.cancel_reason, 'rating', o.rating,
    'address', o.address_snapshot,
    'store', (select jsonb_build_object('name', name, 'lat', _lat(location), 'lng', _lng(location))
              from stores where id = o.store_id),
    'items', _order_items_json(o.id),
    'delivery', jsonb_build_object(
      'status', d.status, 'otp', d.otp, 'assigned_at', d.assigned_at, 'picked_at', d.picked_at,
      'arrived_at', d.arrived_at,
      'rider_name', (select coalesce(full_name, 'Your rider') from profiles where id = d.rider_id),
      'rider_location', (select jsonb_build_object('lat', _lat(location), 'lng', _lng(location), 'at', recorded_at)
                         from rider_locations where order_id = o.id order by recorded_at desc limit 1)),
    'drone', (select jsonb_build_object('status', j.status, 'eta_at', j.eta_at, 'society', pd.society,
                                        'lat', _lat(pd.location), 'lng', _lng(pd.location))
              from drone_jobs j join drone_pads pd on pd.id = j.pad_id where j.order_id = o.id),
    'amount_due', case when o.payment_method = 'pay_at_door' and o.status not in ('delivered', 'completed', 'cancelled',
                                                                                   'return_requested')
                       then greatest(coalesce(o.final_total, o.total) - _wallet_paid(o.id), 0) else 0 end,
    'wallet_used', _wallet_paid(o.id),
    'exchange_of', (select order_no from orders x where x.id = o.exchange_of),
    'refunds', (select coalesce(jsonb_agg(jsonb_build_object('amount', amount, 'status', status, 'reason', reason,
                                                             'created_at', created_at) order by created_at), '[]')
                from refunds where order_id = o.id),
    'returns', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'kind', r.kind, 'status', r.status,
                                                             'reason', r.reason) order by r.created_at), '[]')
                from returns r where r.order_id = o.id),
    'can_cancel', o.status in ('placed', 'confirmed'),
    'can_return', o.status = 'delivered' and o.delivered_at > now() - make_interval(hours => window_h)
                  and exists (select 1 from order_items where order_id = o.id and qty > returned_qty),
    'timeline', (select coalesce(jsonb_agg(jsonb_build_object('status', after ->> 'status', 'at', created_at)
                                           order by id), '[]')
                 from audit_logs where table_name = 'orders' and action = 'status' and row_id = o.id::text));
end $$;
-- 20261008000003_customer.sql, plus the product id (the exchange sheet lists its other sizes).
create or replace function public._order_items_json(p_order uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', i.id, 'sku_id', s.id, 'product_id', p.id, 'title', p.title, 'brand', b.name, 'category', c.slug, 'size', s.size,
    'colour', s.colour, 'colour_hex', s.colour_hex, 'sku_code', s.sku_code, 'barcode', s.barcode, 'qty', i.qty,
    'returned_qty', i.returned_qty, 'unit_price', i.unit_price,
    'image', (select file_path from product_images where product_id = p.id order by sort limit 1))
    order by p.title, s.size), '[]')
  from order_items i join skus s on s.id = i.sku_id join products p on p.id = s.product_id
  join brands b on b.id = p.brand_id join categories c on c.id = p.category_id
  where i.order_id = p_order
$$;
-- 20261024000085_home_rails.sql, plus the appearance setting.
create or replace function public.me() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'id', p.id, 'role', p.role, 'full_name', p.full_name, 'phone', p.phone, 'language', p.language, 'appearance', p.appearance,
    'store', (select jsonb_build_object('id', s.id, 'code', s.code, 'name', s.name) from stores s where s.id = p.store_id),
    'rider', (select jsonb_build_object('kyc_status', r.kyc_status, 'is_online', r.is_online,
                                        'home_store', (select name from stores where id = r.home_store_id))
              from rider_profiles r where r.user_id = p.id),
    'brands', (select coalesce(jsonb_agg(jsonb_build_object('id', b.id, 'name', b.name, 'status', b.status)), '[]')
               from brand_users bu join brands b on b.id = bu.brand_id where bu.user_id = p.id),
    'settings', app_settings(),
    -- How they paid last time, so the bag preselects it.
    'last_payment', (select o.payment_method from orders o where o.customer_id = p.id order by o.created_at desc limit 1))
  from profiles p where p.id = _uid()
$$;
select public._apply_grants();
