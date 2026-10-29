-- The product page shows what each size really costs with the best coupon the shopper can use, like the cards do.

-- Copied from 20261024000103_no_returns_reasons.sql; adds 'best' to each size.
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
               'alert', exists (select 1 from stock_alerts a where a.sku_id = s.id and a.store_id = p_store and a.user_id = _uid()),
               'best', _best_price(_uid(), s.price))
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

select public._apply_grants();
