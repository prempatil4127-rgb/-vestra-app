-- Product suggestions for the product page and the bag.
--   similar:  same category and gender, closest in price first ("Similar products").
--   together: other categories that shoppers ordered alongside these items, most-ordered first, then items for the
--             same occasion ("Customers also bought" / "Complete your look").
-- Both come back as the shop's own cards (browse), so price, best price and stock match everywhere else.

create function public.suggest(p_store uuid, p_products uuid[]) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  with seed as (
    select p.id, p.category_id, p.gender, p.occasions,
           (select min(s.price) from skus s where s.product_id = p.id and s.is_active) as price
    from products p where p.id = any (p_products)
  ),
  candidate as (
    select p.id, p.category_id, p.gender, p.occasions, p.created_at,
           (select min(s.price) from skus s where s.product_id = p.id and s.is_active) as price
    from products p
    where p.status = 'live' and p.id <> all (p_products)
  ),
  alike as (
    select c.id from candidate c join seed s on s.category_id = c.category_id
      and (c.gender = s.gender or 'unisex' in (c.gender, s.gender))
    group by c.id
    order by min(abs(c.price - s.price)), c.id
    limit 12
  ),
  -- shortcut: counts co-orders across all orders on every call; fine while orders are in the thousands, move to a
  -- nightly pair table when this shows up in slow queries.
  bought as (
    select k.product_id as id, count(distinct i.order_id) as n
    from order_items i
    join skus k on k.id = i.sku_id
    join orders o on o.id = i.order_id and o.status <> 'cancelled'
    where i.order_id in (select i2.order_id from order_items i2 join skus k2 on k2.id = i2.sku_id
                         where k2.product_id = any (p_products))
    group by k.product_id
  ),
  paired as (
    select c.id from candidate c
    left join bought b on b.id = c.id
    where c.category_id not in (select category_id from seed)
      and (b.id is not null
           or exists (select 1 from seed s where c.occasions && s.occasions
                        and (c.gender = s.gender or 'unisex' in (c.gender, s.gender))))
    order by coalesce(b.n, 0) desc, c.created_at desc, c.id
    limit 12
  )
  select jsonb_build_object(
    'similar', browse(p_store, p_ids := (select coalesce(array_agg(id), '{}') from alike), p_limit := 12),
    'together', browse(p_store, p_ids := (select coalesce(array_agg(id), '{}') from paired), p_limit := 12))
$$;

select public._apply_grants();
