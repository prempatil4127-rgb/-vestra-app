-- Keep all / keep a few: during try at the door the shopper marks on their own phone what goes back. The rider
-- sees that choice, checks the pieces and settles the bill with rider_finalize as before.
-- Reactions: one of fire / heart / like / think per shopper per product, with counts on the product page.

alter table public.orders add column door_choice jsonb, add column door_choice_at timestamptz;

create table public.product_reactions (
  user_id uuid not null references public.profiles (id) on delete cascade,
  product_id uuid not null references public.products (id) on delete cascade,
  kind text not null check (kind in ('fire', 'heart', 'like', 'think')),
  created_at timestamptz not null default now(),
  primary key (user_id, product_id)
);
create index product_reactions_product_idx on public.product_reactions (product_id);
alter table public.product_reactions enable row level security;

-- p_returned: [{order_item_id, qty}] for the pieces going back; [] keeps everything. Can be changed until the
-- rider settles the bill.
create function public.door_choose(p_order uuid, p_returned jsonb default '[]') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare o orders; choice jsonb;
begin
  select * into o from orders where id = p_order and customer_id = _uid();
  if o.id is null or not o.try_at_door or o.status not in ('arrived', 'trying_on') then
    perform _fail('NOT_TRYING_ON', 'You can choose once your rider is at your door with the try-on.');
  end if;
  if o.final_total is not null then
    perform _fail('ALREADY_SETTLED', 'Your rider has already settled the bill.');
  end if;
  if jsonb_typeof(coalesce(p_returned, '[]')) <> 'array' or exists (
       select 1 from jsonb_to_recordset(coalesce(p_returned, '[]')) as r(order_item_id uuid, qty int)
       left join order_items i on i.id = r.order_item_id and i.order_id = o.id
       where i.id is null or r.qty is null or r.qty < 1 or r.qty > i.qty) then
    perform _fail('BAD_CHOICE', 'Pick pieces from this order.');
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('order_item_id', order_item_id, 'qty', qty)), '[]') into choice
  from (select r.order_item_id, least(sum(r.qty), max(i.qty))::int as qty
        from jsonb_to_recordset(coalesce(p_returned, '[]')) as r(order_item_id uuid, qty int)
        join order_items i on i.id = r.order_item_id
        group by r.order_item_id) x;
  update orders set door_choice = choice, door_choice_at = now() where id = o.id;
  return order_detail(o.id);
end $$;

create function public._reactions_json(p_product uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'counts', (select coalesce(jsonb_object_agg(kind, n), '{}')
               from (select kind, count(*) as n from product_reactions where product_id = p_product group by kind) x),
    'mine', (select kind from product_reactions where product_id = p_product and user_id = _uid()))
$$;

-- Sets the shopper's reaction; the same kind again, or null, takes it off.
create function public.react(p_product uuid, p_kind text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _uid();
begin
  if not exists (select 1 from products where id = p_product and status = 'live') then
    perform _fail('PRODUCT_NOT_FOUND', 'This product isn''t on Vestra any more.');
  end if;
  if p_kind is null or exists (select 1 from product_reactions where user_id = uid and product_id = p_product and kind = p_kind) then
    delete from product_reactions where user_id = uid and product_id = p_product;
  elsif p_kind not in ('fire', 'heart', 'like', 'think') then
    perform _fail('BAD_REACTION', 'Pick one of the reactions.');
  else
    insert into product_reactions (user_id, product_id, kind) values (uid, p_product, p_kind)
    on conflict (user_id, product_id) do update set kind = excluded.kind, created_at = now();
  end if;
  return _reactions_json(p_product);
end $$;

-- 20261024000096_try_at_door_fee.sql, plus what the shopper chose to send back.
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
                       then greatest(coalesce(o.final_total, o.total) - _prepaid(o.id), 0) else 0 end,
    'try_fee', o.try_fee, 'door_choice', o.door_choice, 'pay_now', _pay_now(o.id), 'prepaid', _prepaid(o.id),
    'wallet_used', _wallet_paid(o.id),
    'exchange_of', (select order_no from orders x where x.id = o.exchange_of),
    'refunds', (select coalesce(jsonb_agg(jsonb_build_object('amount', rf.amount, 'status', rf.status, 'reason', rf.reason,
                                                             'created_at', rf.created_at,
                                                             'to_wallet', coalesce(pm.purpose = 'wallet', false))
                                          order by rf.created_at), '[]')
                from refunds rf left join payments pm on pm.id = rf.payment_id where rf.order_id = o.id),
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

-- 20261024000096_try_at_door_fee.sql: the rider sees the shopper's keep / send-back choice.
create or replace function public.rider_jobs() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  rp rider_profiles;
  today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  select * into rp from rider_profiles where user_id = uid;
  return jsonb_build_object(
    'online', coalesce(rp.is_online, false), 'kyc_status', rp.kyc_status,
    'skips', jsonb_build_object('today', _skips_today(uid), 'limit', coalesce(_cfg('rejection_limit')::int, 3),
                                'fee', coalesce(_cfg('rejection_fee')::bigint, 1000), 'over', _over_skips(uid)),
    'cash', jsonb_build_object('held', _cash_held(uid), 'limit', _cash_limit(uid), 'blocked', _cash_blocked(uid)),
    'returning', rp.returning_since is not null, 'back_at_store_m', coalesce(_cfg('back_at_store_m')::int, 200),
    'home', (select jsonb_build_object('name', name, 'lat', _lat(location), 'lng', _lng(location))
             from stores where id = rp.home_store_id),
    'offer', (select jsonb_build_object(
                'order_id', o.id, 'order_no', o.order_no, 'mode', o.delivery_mode,
                'expires_in', greatest(ceil(extract(epoch from d.offer_expires_at - now())), 0),
                'pickup', case when o.delivery_mode = 'drone'
                               then (select pd.society from drone_jobs j join drone_pads pd on pd.id = j.pad_id
                                     where j.order_id = o.id)
                               else (select name from stores where id = o.store_id) end,
                'drop', coalesce(o.address_snapshot ->> 'society', o.address_snapshot ->> 'landmark', 'Customer'),
                'items', (select sum(qty) from order_items where order_id = o.id),
                'try_at_door', o.try_at_door, 'pay', _rider_pay(o.id))
              from deliveries d join orders o on o.id = d.order_id
              where d.offered_to = uid and d.status = 'offered' and d.offer_expires_at > now()
              order by d.offer_expires_at limit 1),
    'active', (select coalesce(jsonb_agg(jsonb_build_object(
                 'order_id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_status', d.status,
                 'mode', o.delivery_mode, 'try_at_door', o.try_at_door, 'payment_method', o.payment_method,
                 'eta_at', o.eta_at,
                 'payment_status', o.payment_status, 'total', o.total, 'final_total', o.final_total,
                 'amount_due', case when o.payment_method = 'pay_at_door' then greatest(o.final_total - _prepaid(o.id), 0) end,
                 'door_choice', o.door_choice,
                 'collect', (select string_agg(format('%s, size %s', p.title, k.size), ' + ')
                             from returns r join return_items ri on ri.return_id = r.id
                             join order_items i on i.id = ri.order_item_id join skus k on k.id = i.sku_id
                             join products p on p.id = k.product_id
                             where r.exchange_order_id = o.id and r.status = 'requested'),
                 'door_payment', (select status from payments where order_id = o.id and purpose = 'at_door'
                                  order by created_at desc limit 1),
                 'store', (select jsonb_build_object('name', name, 'address', address, 'lat', _lat(location),
                                                     'lng', _lng(location)) from stores where id = o.store_id),
                 'drop', o.address_snapshot - 'phone' - 'name',
                 'customer', jsonb_build_object('name', coalesce(o.address_snapshot ->> 'name', 'Customer'),
                                                'phone_last4', right(o.address_snapshot ->> 'phone', 4)),
                 'items', _order_items_json(o.id), 'pay', _rider_pay(o.id))
                 order by d.assigned_at), '[]')
               from deliveries d join orders o on o.id = d.order_id
               where d.rider_id = uid and d.status in ('assigned', 'picked_up', 'arrived')),
    'today', (select jsonb_build_object('deliveries', count(distinct order_id), 'earnings', coalesce(sum(amount), 0))
              from rider_earnings where rider_id = uid and (created_at at time zone 'Asia/Kolkata')::date = today));
end $$;

-- 20261024000097_knot_more.sql, plus reactions.
create or replace function public.product_detail(p_product uuid, p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare r jsonb;
begin
  select jsonb_build_object(
    'id', p.id, 'title', p.title, 'description', p.description, 'fabric', p.fabric, 'care', p.care,
    'gender', p.gender, 'occasions', p.occasions, 'status', p.status, 'is_express', p.is_express, 'brand', b.name, 'brand_id', b.id, 'reactions', _reactions_json(p.id), 'category', c.name,
    'category_slug', c.slug, 'size_chart', _size_chart(c.id), 'rating', _rating(p.id), 'tryon', p.tryon_image is not null,
    'tryon_image', p.tryon_image, 'tryon_category', p.tryon_category,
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

select public._apply_grants();
