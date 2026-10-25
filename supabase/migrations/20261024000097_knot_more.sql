-- Knot batch 2.
--   Brands page: shop_brands() lists the approved brands with live pieces in stock at the shopper's store.
--   Collections: named boards of saved pieces ("Goa trip"), shareable as a card.
--   Notification settings: shoppers switch off the alerts they don't want (orders can't be switched off).
--   Style quiz: who they shop for and their vibes, so the home screen opens on what they like.
--   maintenance / min_app_build (public settings): the app shows "back soon" or "please update".

alter table public.profiles
  add column shop_for text check (shop_for in ('women', 'men', 'all')),
  add column vibes text[] not null default '{}',
  add column muted_alerts text[] not null default '{}';

insert into app_config (key, value, is_public) values
  ('maintenance', 'false', true),
  ('maintenance_message', '"We''re making Vestra better. Back in a few minutes."', true),
  ('min_app_build', '0', true)
on conflict (key) do nothing;

create table public.collections (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  name text not null check (length(btrim(name)) between 1 and 40),
  created_at timestamptz not null default now()
);
create index collections_user_idx on public.collections (user_id, created_at desc);
alter table public.collections enable row level security;

create table public.collection_items (
  collection_id uuid not null references public.collections (id) on delete cascade,
  product_id uuid not null references public.products (id) on delete cascade,
  added_at timestamptz not null default now(),
  primary key (collection_id, product_id)
);
create index collection_items_product_idx on public.collection_items (product_id);
alter table public.collection_items enable row level security;

-- Alerts a shopper may switch off. Order, payment and refund messages always go out.
create function public._mutable_alerts() returns text[] language sql immutable as $$
  select array['price_drop', 'back_in_stock', 'tryon_ready', 'referral_reward']
$$;

create function public.set_alert(p_kind text, p_on boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _uid();
begin
  if not (p_kind = any (_mutable_alerts())) then
    perform _fail('ALERT_FIXED', 'This alert can''t be switched off.');
  end if;
  update profiles set muted_alerts = case when coalesce(p_on, true) then array_remove(muted_alerts, p_kind)
                                          else array_append(array_remove(muted_alerts, p_kind), p_kind) end
  where id = uid;
  return to_jsonb((select muted_alerts from profiles where id = uid));
end $$;

create function public.set_style(p_shop_for text, p_vibes text[] default '{}') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  if p_shop_for is null or p_shop_for not in ('women', 'men', 'all') then
    perform _fail('BAD_STYLE', 'Pick who you''re shopping for.');
  end if;
  if coalesce(cardinality(p_vibes), 0) > 10 or exists (select 1 from unnest(p_vibes) v where v !~ '^[a-z_]{1,20}$') then
    perform _fail('BAD_STYLE', 'Pick up to 10 vibes.');
  end if;
  update profiles set shop_for = p_shop_for, vibes = coalesce(p_vibes, '{}') where id = _uid();
  return me();
end $$;

-- Approved brands with at least one live piece in stock at the store, A to Z.
create function public.shop_brands(p_store uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'pieces', n) order by lower(name)), '[]')
  from (select b.id, b.name, count(distinct p.id) as n
        from brands b join products p on p.brand_id = b.id and p.status = 'live'
        join skus s on s.product_id = p.id and s.is_active
        join inventory v on v.sku_id = s.id and v.store_id = p_store and v.on_hand - v.reserved > 0
        where b.status = 'approved'
        group by b.id, b.name) x
$$;

create function public._my_collection(p_collection uuid) returns collections
language plpgsql stable security definer set search_path = public, extensions as $$
declare c collections;
begin
  select * into c from collections where id = p_collection and user_id = _uid();
  if c.id is null then
    perform _fail('COLLECTION_NOT_FOUND', 'We couldn''t find that collection.');
  end if;
  return c;
end $$;

create function public._collection_name(p_name text) returns text language plpgsql immutable as $$
begin
  if length(btrim(coalesce(p_name, ''))) not between 1 and 40 then
    perform _fail('BAD_NAME', 'Give it a name of up to 40 letters.');
  end if;
  return btrim(p_name);
end $$;

-- The shopper's collections, newest first, each with its pieces (newest first) for the cover and the grid.
create function public.my_collections() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name,
    'product_ids', (select coalesce(jsonb_agg(i.product_id order by i.added_at desc), '[]')
                    from collection_items i where i.collection_id = c.id),
    'cover', (select pi.file_path from collection_items i join product_images pi on pi.product_id = i.product_id
              where i.collection_id = c.id order by i.added_at desc, pi.sort limit 1))
    order by c.created_at desc), '[]')
  from collections c where c.user_id = _uid()
$$;

create function public.collection_create(p_name text, p_product uuid default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _uid(); cid uuid;
begin
  if (select count(*) from collections where user_id = uid) >= 50 then
    perform _fail('TOO_MANY_COLLECTIONS', 'You can have up to 50 collections.');
  end if;
  insert into collections (user_id, name) values (uid, _collection_name(p_name)) returning id into cid;
  if p_product is not null then
    perform collection_toggle(cid, p_product);
  end if;
  return my_collections();
end $$;

create function public.collection_rename(p_collection uuid, p_name text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  update collections set name = _collection_name(p_name) where id = (_my_collection(p_collection)).id;
  return my_collections();
end $$;

create function public.collection_delete(p_collection uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  delete from collections where id = (_my_collection(p_collection)).id;
  return my_collections();
end $$;

-- Adds the piece, or takes it out if it's already there. Returns true when it's now in the collection.
create function public.collection_toggle(p_collection uuid, p_product uuid) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
declare cid uuid := (_my_collection(p_collection)).id;
begin
  delete from collection_items where collection_id = cid and product_id = p_product;
  if found then
    return false;
  end if;
  if not exists (select 1 from products where id = p_product and status = 'live') then
    perform _fail('PRODUCT_NOT_FOUND', 'This product isn''t on Vestra any more.');
  end if;
  if (select count(*) from collection_items where collection_id = cid) >= 200 then
    perform _fail('COLLECTION_FULL', 'A collection holds up to 200 pieces.');
  end if;
  insert into collection_items (collection_id, product_id) values (cid, p_product);
  return true;
end $$;

-- 20261008000003_customer.sql: skips the alerts the shopper switched off.
create or replace function public._notify(p_user uuid, p_kind text, p_title text, p_body text, p_data jsonb default '{}')
returns void language sql security definer set search_path = public, extensions as $$
  insert into notifications (user_id, kind, title, body, data)
  select p_user, p_kind, p_title, p_body, p_data
  where not exists (select 1 from profiles where id = p_user and p_kind = any (muted_alerts))
$$;

-- 20261024000090_exchange_reviews_appearance.sql, plus the style quiz answers and the switched-off alerts.
create or replace function public.me() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'id', p.id, 'role', p.role, 'full_name', p.full_name, 'phone', p.phone, 'language', p.language, 'appearance', p.appearance,
    'shop_for', p.shop_for, 'vibes', to_jsonb(p.vibes), 'muted_alerts', to_jsonb(p.muted_alerts),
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

-- 20261024000093_tryon.sql, plus the brand id so the product page can open the brand.
create or replace function public.product_detail(p_product uuid, p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare r jsonb;
begin
  select jsonb_build_object(
    'id', p.id, 'title', p.title, 'description', p.description, 'fabric', p.fabric, 'care', p.care,
    'gender', p.gender, 'occasions', p.occasions, 'status', p.status, 'is_express', p.is_express, 'brand', b.name, 'brand_id', b.id, 'category', c.name,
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
