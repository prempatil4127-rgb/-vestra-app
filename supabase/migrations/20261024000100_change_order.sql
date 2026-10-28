-- Change an order before the store starts packing:
--   another address in the same delivery area (so the fee and ETA stay the same; rider orders only),
--   another size of the same piece at the same price (the stock reservation moves to the new size).
-- Anything else: cancel and order again.

create function public._changeable(p_order uuid) returns orders
language plpgsql stable security definer set search_path = public, extensions as $$
declare o orders;
begin
  select * into o from orders where id = p_order and customer_id = _uid();
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  if o.status not in ('placed', 'confirmed') then
    perform _fail('ORDER_PACKING', 'The store has started packing. You can''t change this order now.');
  end if;
  return o;
end $$;

create function public.order_change_address(p_order uuid, p_address uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare o orders := _changeable(p_order); a addresses;
begin
  if o.delivery_mode = 'drone' then
    perform _fail('DRONE_ADDRESS', 'Drone orders land on a fixed pad, so the address can''t change.');
  end if;
  select * into a from addresses where id = p_address and user_id = o.customer_id;
  if a.id is null then
    perform _fail('ADDRESS_NOT_FOUND', 'Pick one of your saved addresses.');
  end if;
  if (select id from _zone_at(a.location)) is distinct from o.zone_id then
    perform _fail('OTHER_AREA', 'That address is outside this order''s delivery area. Cancel and order again for it.');
  end if;
  update orders set address_id = a.id,
         address_snapshot = _address_json(a.id) || jsonb_build_object('name', o.address_snapshot -> 'name',
                                                                      'phone', o.address_snapshot -> 'phone')
  where id = o.id;
  return order_detail(o.id);
end $$;

create function public.order_change_size(p_order uuid, p_item uuid, p_sku uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare o orders := _changeable(p_order); i order_items; old skus; s skus;
begin
  select * into i from order_items where id = p_item and order_id = o.id for update;
  select * into old from skus where id = i.sku_id;
  select * into s from skus where id = p_sku and is_active;
  if i.id is null or s.id is null or s.product_id <> old.product_id or s.id = old.id then
    perform _fail('PICK_ANOTHER_SIZE', 'Pick another size of the same piece.');
  end if;
  if s.price <> i.unit_price then
    perform _fail('SIZE_PRICE_DIFFERS', 'That size costs a different amount. Cancel and order it instead.');
  end if;
  update inventory set reserved = reserved + i.qty
  where store_id = o.store_id and sku_id = s.id and on_hand - reserved >= i.qty;
  if not found then
    perform _fail('SIZE_SOLD_OUT', 'That size just sold out here.');
  end if;
  update inventory set reserved = greatest(reserved - i.qty, 0) where store_id = o.store_id and sku_id = old.id;
  update order_items set sku_id = s.id where id = i.id;
  return order_detail(o.id);
end $$;

select public._apply_grants();
