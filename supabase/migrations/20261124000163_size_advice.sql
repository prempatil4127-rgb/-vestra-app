-- Size advice: the size this shopper most likely wears in a product, from their own orders.
-- Each piece they received scores for its size: +1 for every piece kept (not returned and not on a return request),
-- -1 for every piece sent back for size (a reason like "Too big"/"Too small"/fit, or an exchange to another size).
-- An exchange's new piece (orders.exchange_of) counts as kept from the moment it is ordered, so an exchange from
-- S to M counts as M. Brand first (this product's brand), then category; only sizes this product comes in, and only
-- sizes with a score above 0. Null when there is nothing to go on.

create or replace function public.size_advice(p_product uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['customer']::user_role[]);
  p products;
  r record;
begin
  select * into p from products where id = p_product;
  if p.id is null then
    perform _fail('PRODUCT_NOT_FOUND', 'We couldn''t find that item.');
  end if;

  with lines as (
    select k.size, pr.brand_id, pr.category_id, o.placed_at,
           i.qty - greatest(i.returned_qty, coalesce(b.qty, 0)) - coalesce(b.size_qty, 0) as score
    from orders o
    join order_items i on i.order_id = o.id
    join skus k on k.id = i.sku_id
    join products pr on pr.id = k.product_id
    left join lateral (
      select sum(ri.qty) as qty,
             sum(ri.qty) filter (where rt.reason ~* '(too (big|small|tight|loose)|size|fit)'
                                    or exists (select 1 from order_items ni join skus nk on nk.id = ni.sku_id
                                               where ni.order_id = rt.exchange_order_id and nk.size <> k.size)) as size_qty
      from return_items ri join returns rt on rt.id = ri.return_id
      where ri.order_item_id = i.id) b on true
    where o.customer_id = uid
      and (o.status in ('delivered', 'return_requested', 'completed') or (o.exchange_of is not null and o.status <> 'cancelled'))
  ),
  opts as (select distinct size from skus where product_id = p.id and is_active),
  scored as (
    select 'brand' as basis, 1 as pri, size, sum(score) as n, max(placed_at) as last
    from lines where brand_id = p.brand_id and size in (select size from opts) group by size
    union all
    select 'category', 2, size, sum(score), max(placed_at)
    from lines where category_id = p.category_id and size in (select size from opts) group by size
  )
  select basis, size, n::int as n into r from scored where n > 0 order by pri, n desc, last desc limit 1;

  if r.size is null then
    return null;
  end if;
  return jsonb_build_object(
    'size', r.size,
    'sku_id', (select id from skus where product_id = p.id and is_active and size = r.size order by colour, price, id limit 1),
    'basis', r.basis, 'count', r.n,
    'note', format('You usually keep %s in %s', r.size,
                   case r.basis when 'brand' then (select name from brands where id = p.brand_id)
                        else (select name from categories where id = p.category_id) end));
end $$;

select public._apply_grants();
