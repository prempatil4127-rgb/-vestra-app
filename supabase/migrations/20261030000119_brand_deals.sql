-- "Up to 35% off" on brands, like the big shops' brand tiles: each brand says the biggest discount on anything it has
-- in stock at the shopper's store.

-- 20261024000097_knot_more.sql, plus off (whole percent, 0 when nothing is discounted).
create or replace function public.shop_brands(p_store uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'pieces', n, 'off', off) order by lower(name)), '[]')
  from (select b.id, b.name, count(distinct p.id) as n,
               coalesce(floor(max((s.mrp - s.price) * 100.0 / nullif(s.mrp, 0))), 0)::int as off
        from brands b join products p on p.brand_id = b.id and p.status = 'live'
        join skus s on s.product_id = p.id and s.is_active
        join inventory v on v.sku_id = s.id and v.store_id = p_store and v.on_hand - v.reserved > 0
        where b.status = 'approved'
        group by b.id, b.name) x
$$;

select public._apply_grants();
