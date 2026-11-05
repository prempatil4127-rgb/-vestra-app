-- No two home tiles that open the same products. While a festival is in season (Diwali nights, tag festive), the
-- everyday occasion with the same tag (Festive) steps aside: both opened the same list and showed the same photo.

-- Copied from 20261030000120_creators.sql; occasions skip an undated one whose tag a festival in season already shows.
create or replace function public.storefront() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  return jsonb_build_object(
    'offers', (select coalesce(jsonb_agg(jsonb_build_object(
                 'id', id, 'title', title, 'subtitle', subtitle, 'image', image, 'colour', colour, 'link', link,
                 'coupon_code', coupon_code) order by sort, created_at), '[]')
               from offers where is_active),
    'coupons', (select coalesce(jsonb_agg(jsonb_build_object(
                  'code', c.code, 'title', c.title, 'kind', c.kind, 'value', c.value, 'min_order', c.min_order,
                  'max_discount', c.max_discount, 'valid_to', c.valid_to) order by c.min_order, c.code), '[]')
                from coupons c
                where c.is_public and c.is_active and now() between c.valid_from and c.valid_to
                  and (c.uses_left is null or c.uses_left > 0)
                  and (select count(*) from orders o where o.customer_id = uid and o.coupon_code = c.code
                       and o.status <> 'cancelled') < c.per_user_limit),
    'categories', _shop_tree(),
    'rails', (select coalesce(jsonb_agg(jsonb_build_object('brand_id', brand_id, 'brand', brand, 'title', title)
              order by sort nulls last, brand), '[]') from _rails() where is_active),
    -- Only occasions with something to show; festivals in season come first.
    'occasions', (select coalesce(jsonb_agg(jsonb_build_object(
                    'id', o.id, 'title', o.title, 'line', o.line, 'tag', o.tag, 'image', coalesce(o.image, cover.file_path),
                    'seasonal', o.starts_on is not null or o.ends_on is not null)
                  order by (o.starts_on is null and o.ends_on is null), o.sort, o.created_at), '[]')
                  from occasions o
                  left join lateral (
                    select i.file_path from products p join product_images i on i.product_id = p.id
                    where p.status = 'live' and o.tag = any (p.occasions)
                    order by p.created_at desc, i.sort limit 1) cover on true
                  where o.is_active and today between coalesce(o.starts_on, today) and coalesce(o.ends_on, today)
                    and exists (select 1 from products p where p.status = 'live' and o.tag = any (p.occasions))
                    and not (o.starts_on is null and o.ends_on is null and exists (
                      select 1 from occasions f
                      where f.is_active and f.tag = o.tag and (f.starts_on is not null or f.ends_on is not null)
                        and today between coalesce(f.starts_on, today) and coalesce(f.ends_on, today)))),
    -- Looks with at least two pieces on sale, in the order Ops set; without a photo, the first piece's photo.
    'looks', (select coalesce(jsonb_agg(jsonb_build_object(
                'id', l.id, 'title', l.title, 'line', l.line, 'image', coalesce(l.image, cover.file_path),
                'product_ids', live.ids) order by l.sort, l.created_at), '[]')
              from looks l
              cross join lateral (
                select array_agg(p.id order by x.n) as ids
                from unnest(l.product_ids) with ordinality x(id, n)
                join products p on p.id = x.id and p.status = 'live'
                join brands b on b.id = p.brand_id and b.status = 'approved') live
              left join lateral (
                select i.file_path from product_images i where i.product_id = live.ids[1] order by i.sort limit 1) cover on true
              where l.is_active and l.creator_id is null and cardinality(live.ids) >= 2));
end $$;

select public._apply_grants();
