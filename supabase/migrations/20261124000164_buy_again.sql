-- Buy again: products from this shopper's delivered orders that they kept (not returned, no return asked), still
-- live and in stock at p_store (the store of the address the app is showing, as trending and discover_deck take it).
-- Each card is the usual browse card (_cards) plus the SKU to add: the one they bought when it's in stock, else
-- another in-stock SKU of the product, same size first, then same colour. Most recent first, then most often bought.

create or replace function public.buy_again(p_store uuid, p_limit int default 20) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare uid uuid := _require(array['customer']::user_role[]);
begin
  if p_store is null then
    return '[]';
  end if;
  return (
    with bought as (
      select k.product_id, i.sku_id, o.placed_at,
             i.qty - greatest(i.returned_qty, coalesce((select sum(ri.qty) from return_items ri where ri.order_item_id = i.id), 0))
               as kept
      from orders o join order_items i on i.order_id = o.id join skus k on k.id = i.sku_id
      where o.customer_id = uid and o.status in ('delivered', 'return_requested', 'completed')
    ),
    per as (
      select product_id, sum(kept)::int as times, max(placed_at) as last_at,
             (array_agg(sku_id order by placed_at desc))[1] as bought_sku
      from bought where kept > 0 group by product_id
    ),
    pick as (
      select per.*, (select k.id from skus k join skus b on b.id = per.bought_sku
                     join inventory v on v.sku_id = k.id and v.store_id = p_store
                     where k.product_id = per.product_id and k.is_active and v.on_hand - v.reserved > 0
                     order by k.id = b.id desc, k.size = b.size desc, k.colour = b.colour desc, k.price, k.id
                     limit 1) as sku
      from per join products p on p.id = per.product_id and p.status = 'live'
    ),
    top as (
      select *, row_number() over (order by last_at desc, times desc, product_id) as n
      from pick where sku is not null
      order by n limit least(greatest(coalesce(p_limit, 20), 1), 50)
    )
    select coalesce(jsonb_agg(c || jsonb_build_object(
             'sku_id', t.sku, 'size', k.size, 'colour', k.colour, 'bought_sku_id', t.bought_sku, 'bought_size', b.size,
             'times', t.times, 'last_bought_at', t.last_at) order by t.n), '[]')
    -- '{}' when empty: _cards with null ids would list the whole shop
    from jsonb_array_elements(_cards(p_store, coalesce((select array_agg(product_id order by n) from top), '{}'))) c
    join top t on t.product_id = (c ->> 'id')::uuid
    join skus k on k.id = t.sku
    join skus b on b.id = t.bought_sku);
end $$;

select public._apply_grants();
