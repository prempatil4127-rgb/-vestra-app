-- Size charts, "notify me" when a sold-out size is back, and a push when a hearted item gets cheaper.

-- Size charts live on a category and apply to everything under it, e.g. one chart on "Women" covers dresses and tops.
-- Shape: {"columns": ["Size", "Bust (in)", ...], "rows": [["XS", "32", ...], ...]}.
alter table public.categories add column size_chart jsonb;

update categories set size_chart = '{"columns": ["Size", "Bust (in)", "Waist (in)", "Hip (in)"], "rows": [
  ["XS", "32", "26", "35"], ["S", "34", "28", "37"], ["M", "36", "30", "39"], ["L", "38", "32", "41"], ["XL", "40", "34", "43"]]}'
where slug = 'women';
update categories set size_chart = '{"columns": ["Size", "Chest (in)", "Waist (in)"], "rows": [
  ["S", "38", "30"], ["M", "40", "32"], ["L", "42", "34"], ["XL", "44", "36"]]}'
where slug = 'men';
update categories set size_chart = '{"columns": ["Size", "Waist (in)"], "rows": [
  ["30", "30"], ["32", "32"], ["34", "34"], ["36", "36"], ["M", "32-33"], ["L", "34-35"], ["XL", "36-37"]]}'
where slug = 'men-bottoms';

-- The nearest chart up the category tree.
create function public._size_chart(p_category uuid) returns jsonb language sql stable as $$
  with recursive up as (
    select id, parent_id, size_chart, 0 as depth from categories where id = p_category
    union all
    select c.id, c.parent_id, c.size_chart, up.depth + 1 from categories c join up on c.id = up.parent_id
  )
  select size_chart from up where size_chart is not null order by depth limit 1
$$;

create table public.stock_alerts (
  user_id uuid not null references public.profiles (id) on delete cascade,
  sku_id uuid not null references public.skus (id) on delete cascade,
  store_id uuid not null references public.stores (id),
  created_at timestamptz not null default now(),
  primary key (user_id, sku_id, store_id)
);
create index stock_alerts_sku_idx on public.stock_alerts (sku_id, store_id);
alter table public.stock_alerts enable row level security;
create policy stock_alerts_own on public.stock_alerts for select using (user_id = _uid());

-- "Notify me" on a sold-out size at the shopper's store. Returns true once the alert is set.
create function public.notify_me(p_sku uuid, p_store uuid) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
begin
  if not exists (select 1 from skus where id = p_sku and is_active) then
    perform _fail('SKU_NOT_FOUND', 'This size isn''t available any more.');
  end if;
  insert into stock_alerts (user_id, sku_id, store_id) values (_uid(), p_sku, p_store) on conflict do nothing;
  return true;
end $$;

-- When a size comes back at a store, tell everyone waiting for it there, once.
create function public._stock_back() returns trigger language plpgsql security definer set search_path = public, extensions as $$
declare
  waiting uuid;
  v_sku uuid := new.sku_id;
  v_store uuid := new.store_id;
  item record;
begin
  if new.on_hand - new.reserved <= 0 or (tg_op = 'UPDATE' and old.on_hand - old.reserved > 0)
     or not exists (select 1 from stock_alerts where sku_id = v_sku and store_id = v_store) then
    return new;
  end if;
  select p.id, p.title, s.size into item from skus s join products p on p.id = s.product_id where s.id = v_sku;
  for waiting in delete from stock_alerts where sku_id = v_sku and store_id = v_store returning user_id loop
    perform _notify(waiting, 'back_in_stock', 'Back in stock',
      format('%s in size %s is back. Grab it before it goes.', item.title, item.size),
      jsonb_build_object('product', item.id));
  end loop;
  return new;
end $$;

create trigger inventory_stock_back after insert or update of on_hand, reserved on public.inventory
for each row execute function public._stock_back();

-- When a hearted item gets cheaper, tell the people who hearted it: at most one push per item per day.
create function public._price_drop() returns trigger language plpgsql security definer set search_path = public, extensions as $$
declare
  w record;
  title text := (select p.title from products p where p.id = new.product_id);
begin
  if new.price >= old.price or not new.is_active then
    return new;
  end if;
  for w in
    select wl.user_id from wishlists wl
    where wl.product_id = new.product_id
      and not exists (select 1 from notifications n where n.user_id = wl.user_id and n.kind = 'price_drop'
                        and n.data->>'product' = new.product_id::text and n.created_at > now() - interval '1 day')
  loop
    perform _notify(w.user_id, 'price_drop', 'Price drop on your wishlist',
      format('%s in size %s is now %s (was %s).', title, new.size, _rs(new.price), _rs(old.price)),
      jsonb_build_object('product', new.product_id));
  end loop;
  return new;
end $$;

create trigger skus_price_drop after update of price on public.skus
for each row execute function public._price_drop();

-- product_detail (last in 20261016000016_express.sql) plus the size chart and, per size, whether this shopper asked
-- to be told when it's back.
create or replace function public.product_detail(p_product uuid, p_store uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare r jsonb;
begin
  select jsonb_build_object(
    'id', p.id, 'title', p.title, 'description', p.description, 'fabric', p.fabric, 'care', p.care,
    'gender', p.gender, 'occasions', p.occasions, 'status', p.status, 'is_express', p.is_express, 'brand', b.name, 'category', c.name,
    'category_slug', c.slug, 'size_chart', _size_chart(c.id),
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
