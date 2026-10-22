-- Vestra Picker: bags. At the end of a pick the picker scans the bag's ID (a pre-printed sticker); it's saved on
-- the order (packing already tells the assigned rider the bag is ready), and at pickup the rider can scan the
-- bag or the order number. A bag can't be on two open orders at once; once an order is delivered or cancelled its
-- bag is free again.

alter table public.orders add column bag_code text;
create unique index orders_bag_in_use on public.orders (bag_code)
  where bag_code is not null and status in ('packed', 'out_for_delivery', 'arrived', 'trying_on');

-- Pack from the floor, now with the bag. The bag is optional for older callers; the picker app always sends one.
drop function public.floor_pack(uuid, text[]);
create function public.floor_pack(p_order uuid, p_scanned text[], p_bag text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  bag text := nullif(upper(btrim(p_bag)), '');
  r jsonb;
  o orders;
  rider uuid;
begin
  if bag is not null and exists (select 1 from orders where bag_code = bag and id <> p_order
                                 and status in ('packed', 'out_for_delivery', 'arrived', 'trying_on')) then
    perform _fail('BAG_IN_USE', format('Bag %s is already on %s. Take a new bag.',
                  bag, (select order_no from orders where bag_code = bag and id <> p_order
                        and status in ('packed', 'out_for_delivery', 'arrived', 'trying_on') limit 1)));
  end if;
  r := picker_pack(p_order, p_scanned);
  update orders set bag_code = bag where id = p_order and bag is not null;
  select * into o from orders where id = p_order;
  -- Packing already tells the assigned rider (store_mark_packed); say whether one is on it.
  select rider_id into rider from deliveries where order_id = o.id and status = 'assigned' and rider_id is not null;
  return jsonb_build_object('order_no', r ->> 'order_no', 'delivery_mode', r ->> 'delivery_mode', 'bag', bag,
                            'rider_told', rider is not null,
                            'on_time', o.pick_on_time, 'taken_s', extract(epoch from o.picked_at - o.pick_started_at)::int,
                            'allowed_s', o.pick_allowed_s, 'me', floor_me());
end $$;

-- Same as 20261008000004 apart from also taking the bag's ID.
create or replace function public.rider_pickup(p_order uuid, p_code text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  d deliveries := _my_delivery(p_order);
  o orders;
begin
  select * into o from orders where id = p_order;
  if d.mode <> 'rider' or d.status <> 'assigned' then
    perform _fail('BAD_STATUS', 'This order is already picked up.');
  end if;
  if upper(trim(coalesce(p_code, ''))) not in (o.order_no, coalesce(o.bag_code, o.order_no)) then
    perform _fail('WRONG_BAG', 'This bag is for a different order.');
  end if;
  if o.status <> 'packed' then
    perform _fail('NOT_PACKED', 'This order isn''t packed yet. Ask the store team.');
  end if;
  o := _set_status(o.id, array['packed']::order_status[], 'out_for_delivery');
  update deliveries set status = 'picked_up', picked_at = now() where id = d.id;
  perform _dispatch_stock(o.id);
  perform _notify(o.customer_id, 'out_for_delivery', 'On the way', format('%s has left the store.', o.order_no),
                  jsonb_build_object('order_id', o.id));
  return rider_jobs();
end $$;

select public._apply_grants();
