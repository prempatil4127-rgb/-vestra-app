-- Non-returnable pieces: a brand marks a product "no returns" (innerwear, opened beauty). The product page says so,
--   and returns, exchanges and hand-backs at the door refuse it.
-- Reasons: an exchange can say why (kept with the return for brands), and an account deletion can say why
--   (kept without who it was).
-- whatsapp_support (public setting): the shopper app shows "Chat on WhatsApp" when it's set.

alter table public.products add column no_returns boolean not null default false;

create table public.account_deletions (
  id bigint generated always as identity primary key,
  reason text check (char_length(reason) <= 200),
  created_at timestamptz not null default now()
);
alter table public.account_deletions enable row level security;

insert into app_config (key, value, is_public) values ('whatsapp_support', 'null', true) on conflict (key) do nothing;

create function public._no_return(p_order_item uuid) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select coalesce((select p.no_returns from order_items i join skus s on s.id = i.sku_id join products p on p.id = s.product_id
                   where i.id = p_order_item), false)
$$;

-- 20261008000003_customer.sql: refuses non-returnable pieces.
create or replace function public.request_return(p_order uuid, p_items jsonb, p_reason text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  o orders;
  rid uuid;
  x record;
begin
  select * into o from orders where id = p_order and customer_id = uid;
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  if o.status <> 'delivered'
     or o.delivered_at < now() - make_interval(hours => coalesce(_cfg('return_window_hours')::int, 24)) then
    perform _fail('RETURN_CLOSED', 'Returns are open for 24 hours after delivery.');
  end if;
  if coalesce(trim(p_reason), '') = '' then
    perform _fail('REASON_REQUIRED', 'Tell us why you''re returning it.');
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    perform _fail('NO_ITEMS', 'Pick at least one item to return.');
  end if;
  insert into returns (order_id, kind, reason) values (o.id, 'after_delivery', trim(p_reason)) returning id into rid;
  for x in select * from jsonb_to_recordset(p_items) as t(order_item_id uuid, qty int) loop
    if x.qty is null or x.qty < 1 or not exists (
         select 1 from order_items where id = x.order_item_id and order_id = o.id and qty - returned_qty >= x.qty) then
      perform _fail('BAD_RETURN_ITEM', 'One of these items can''t be returned.');
    end if;
    if _no_return(x.order_item_id) then
      perform _fail('NO_RETURN', 'Some pieces can''t be returned or swapped, like innerwear or opened beauty. They''re marked on the product page.');
    end if;
    insert into return_items (return_id, order_item_id, qty) values (rid, x.order_item_id, x.qty);
  end loop;
  perform _set_status(o.id, array['delivered']::order_status[], 'return_requested');
  perform _notify(uid, 'return_booked', 'Return booked',
                  'We''ll pick it up within 24 hours. Your refund starts once it reaches our store.',
                  jsonb_build_object('order_id', o.id));
  return order_detail(o.id);
end $$;

-- 20261024000096_try_at_door_fee.sql: non-returnable pieces can't be handed back at the door.
create or replace function public.rider_finalize(p_order uuid, p_returned jsonb default '[]') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  d deliveries := _my_delivery(p_order);
  o orders;
  x record;
  kept bigint;
  v_final bigint;
  rid uuid;
  wallet bigint := _prepaid(p_order);
  due bigint;
begin
  select * into o from orders where id = d.order_id for update;
  if o.status not in ('arrived', 'trying_on') then
    perform _fail('BAD_STATUS', 'Mark yourself arrived first.');
  end if;
  if o.final_total is not null then
    perform _fail('ALREADY_FINALIZED', 'The bill for this order is already settled.');
  end if;
  if jsonb_array_length(coalesce(p_returned, '[]')) > 0 then
    if not o.try_at_door then
      perform _fail('NO_TRY_ON', 'This order doesn''t include try at the door.');
    end if;
    insert into returns (order_id, kind, reason, status) values (o.id, 'at_door', 'Returned at the door', 'requested')
    returning id into rid;
    for x in select * from jsonb_to_recordset(p_returned) as t(order_item_id uuid, qty int) loop
      if _no_return(x.order_item_id) then
        perform _fail('NO_RETURN', 'Some pieces can''t be returned or swapped, like innerwear or opened beauty. They''re marked on the product page.');
      end if;
      update order_items set returned_qty = x.qty
      where id = x.order_item_id and order_id = o.id and x.qty between 1 and qty;
      if not found then
        perform _fail('BAD_RETURN_ITEM', 'Check the returned pieces and try again.');
      end if;
      insert into return_items (return_id, order_item_id, qty) values (rid, x.order_item_id, x.qty);
    end loop;
  end if;

  select coalesce(sum(unit_price * (qty - returned_qty)), 0) into kept from order_items where order_id = o.id;
  v_final := kept + o.delivery_fee + o.try_fee - least(o.discount, kept);
  update orders set final_total = v_final where id = o.id;
  due := v_final - wallet;

  if o.payment_method = 'online' and o.payment_status = 'paid' and o.total > v_final then
    perform _refund(o.id, o.total - v_final, 'Returned at the door');
  elsif o.payment_method = 'pay_at_door' and due > 0 then
    insert into payments (order_id, purpose, amount) values (o.id, 'at_door', due);
  elsif o.payment_method = 'pay_at_door' and due < 0 then
    perform _refund(o.id, -due, 'Returned at the door');
  end if;
  return jsonb_build_object('final_total', v_final, 'kept_subtotal', kept,
                            'amount_due', case when o.payment_method = 'pay_at_door' then greatest(due, 0) else 0 end,
                            'refund', case when o.payment_method = 'online' then greatest(o.total - v_final, 0) else 0 end);
end $$;

-- 20261024000096_try_at_door_fee.sql, plus why (kept on the return for the brand) and refusing non-returnable pieces.
drop function public.request_exchange(uuid, uuid, uuid);
create function public.request_exchange(p_order uuid, p_order_item uuid, p_sku uuid, p_reason text default null) returns jsonb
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
  if _no_return(i.id) then
    perform _fail('NO_RETURN', 'Some pieces can''t be returned or swapped, like innerwear or opened beauty. They''re marked on the product page.');
  end if;
  select * into was from skus where id = i.sku_id;
  select * into s from skus where id = p_sku and product_id = was.product_id and is_active;
  if s.id is null or s.id = was.id then
    perform _fail('PICK_ANOTHER_SIZE', 'Pick a different size or colour of the same piece.');
  end if;
  if s.price < i.unit_price then
    perform _fail('SIZE_PRICE_DIFFERS', 'That size costs less. Return this one and order the size you want.');
  end if;
  update inventory set reserved = reserved + 1 where store_id = o.store_id and sku_id = s.id and on_hand - reserved >= 1;
  if not found then
    perform _fail('OUT_OF_STOCK', 'That size is sold out at your store right now.');
  end if;

  insert into returns (order_id, kind, reason) values (o.id, 'after_delivery', format('Exchange for %s %s', s.colour, s.size) || coalesce(': ' || left(nullif(btrim(p_reason), ''), 120), ''))
  returning id into rid;
  insert into return_items (return_id, order_item_id, qty) values (rid, i.id, 1);
  perform _set_status(o.id, array['delivered']::order_status[], 'return_requested');

  select rider_eta_min into mins from zones where id = o.zone_id;
  insert into orders (customer_id, store_id, zone_id, address_id, address_snapshot, delivery_mode, try_at_door,
                      payment_method, payment_status, subtotal, delivery_fee, discount, total, eta_at, exchange_of)
  values (o.customer_id, o.store_id, o.zone_id, o.address_id, o.address_snapshot, 'rider', false,
          'pay_at_door', case when s.price > i.unit_price then 'pending' else 'paid' end::payment_state,
          s.price, 0, i.unit_price, s.price - i.unit_price, now() + make_interval(mins => coalesce(mins, 30)), o.id)
  returning * into n;
  insert into order_items (order_id, sku_id, qty, unit_price) values (n.id, s.id, 1, s.price);
  insert into deliveries (order_id, mode, otp) values (n.id, 'rider', _otp());
  update returns set exchange_order_id = n.id where id = rid;
  perform _confirm(n.id);
  perform _notify(uid, 'exchange_booked', 'Exchange booked',
                  format('Size %s is on its way as %s.%s Keep the old piece ready: we''ll collect it within 24 hours.',
                         s.size, n.order_no,
                         case when s.price > i.unit_price then format(' Pay %s at the door.', _rs(s.price - i.unit_price)) else '' end),
                  jsonb_build_object('order_id', n.id));
  return jsonb_build_object('order_id', n.id, 'order_no', n.order_no);
end $$;

-- 20261024000099_account_filters_bag.sql, plus why, kept without who it was.
drop function public.delete_my_account();
create function public.delete_my_account(p_reason text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _uid(); photos jsonb;
begin
  if (select role from profiles where id = uid) <> 'customer' or exists (select 1 from brand_users where user_id = uid) then
    perform _fail('STAFF_ACCOUNT', 'This number is on a Vestra team. Ask your Vestra lead to remove it.');
  end if;
  if exists (select 1 from orders where customer_id = uid and status not in ('delivered', 'completed', 'cancelled')) then
    perform _fail('ORDER_OPEN', 'You have an order on its way. You can delete your account once it''s delivered.');
  end if;
  if exists (select 1 from returns r join orders o on o.id = r.order_id where o.customer_id = uid and r.status = 'requested') then
    perform _fail('RETURN_OPEN', 'You have a return waiting. You can delete your account once it''s done.');
  end if;
  insert into account_deletions (reason) values (left(nullif(btrim(p_reason), ''), 200));
  photos := tryon_forget();
  delete from addresses where user_id = uid;
  delete from wishlists where user_id = uid;
  delete from collections where user_id = uid;
  delete from product_reactions where user_id = uid;
  delete from push_tokens where user_id = uid;
  delete from stock_alerts where user_id = uid;
  delete from discover_swipes where user_id = uid;
  delete from notifications where user_id = uid;
  delete from saved_bags where user_id = uid;
  delete from referral_codes where user_id = uid;
  update profiles set full_name = null, phone = null, vibes = '{}', shop_for = null, deleted_at = now() where id = uid;
  update auth.users set phone = null where id = uid;
  return photos;
end $$;

-- 20261024000098_door_choice_reactions.sql, plus no_returns.
create or replace function public.product_detail(p_product uuid, p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare r jsonb;
begin
  select jsonb_build_object(
    'id', p.id, 'title', p.title, 'description', p.description, 'fabric', p.fabric, 'care', p.care,
    'gender', p.gender, 'occasions', p.occasions, 'status', p.status, 'is_express', p.is_express, 'brand', b.name, 'brand_id', b.id, 'no_returns', p.no_returns, 'reactions', _reactions_json(p.id), 'category', c.name,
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

-- 20261024000090_exchange_reviews_appearance.sql, plus no_returns per piece.
create or replace function public._order_items_json(p_order uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', i.id, 'sku_id', s.id, 'product_id', p.id, 'title', p.title, 'brand', b.name, 'category', c.slug, 'size', s.size,
    'colour', s.colour, 'colour_hex', s.colour_hex, 'sku_code', s.sku_code, 'barcode', s.barcode, 'qty', i.qty,
    'returned_qty', i.returned_qty, 'no_returns', p.no_returns, 'unit_price', i.unit_price,
    'image', (select file_path from product_images where product_id = p.id order by sort limit 1))
    order by p.title, s.size), '[]')
  from order_items i join skus s on s.id = i.sku_id join products p on p.id = s.product_id
  join brands b on b.id = p.brand_id join categories c on c.id = p.category_id
  where i.order_id = p_order
$$;

-- 20261008000005_console.sql, plus no_returns.
create or replace function public.brand_save_product(p jsonb) returns jsonb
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
        no_returns = coalesce((p ->> 'no_returns')::boolean, false),
        status = case when status = 'rejected' then 'draft'::product_status else status end
      where id = pr.id returning * into pr;
    else
      insert into products (brand_id, category_id, title, description, fabric, care, gender, occasions, hsn_code, gst_rate,
                            no_returns)
      values (bid, cat, trim(p ->> 'title'), p ->> 'description', p ->> 'fabric', p ->> 'care',
              coalesce(p ->> 'gender', 'unisex'), coalesce(array(select jsonb_array_elements_text(p -> 'occasions')), '{}'),
              nullif(p ->> 'hsn_code', ''), coalesce((p ->> 'gst_rate')::numeric, 5),
              coalesce((p ->> 'no_returns')::boolean, false))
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

-- 20261008000005_console.sql, plus no_returns.
create or replace function public.brand_products(p_brand uuid default null, p_status public.product_status default null)
returns jsonb language plpgsql stable security definer set search_path = public, extensions as $$
declare bid uuid := _brand(p_brand);
begin
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'id', p.id, 'title', p.title, 'status', p.status, 'review_note', p.review_note, 'category_slug', c.slug,
    'category', c.name, 'description', p.description, 'fabric', p.fabric, 'care', p.care, 'gender', p.gender,
    'occasions', p.occasions, 'hsn_code', p.hsn_code, 'gst_rate', p.gst_rate, 'no_returns', p.no_returns, 'updated_at', p.updated_at,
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

select public._apply_grants();
