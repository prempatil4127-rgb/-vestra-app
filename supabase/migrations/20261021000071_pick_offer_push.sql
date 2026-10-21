-- Vestra Picker: an order offered to a picker is also a notification, which the push function sends as an urgent push
-- (kind 'pick_offer', like riders' 'delivery_offer'). Android shows it with sound on the lock screen even when the
-- picker app is closed or the screen is off; opening it brings up the ringing new-order screen.

create function public._order_offer_notify() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _notify(new.picker_id, 'pick_offer', 'New order to pick',
                  format('%s · %s piece%s. Open Vestra Picker and start picking.', o.order_no, n, case when n = 1 then '' else 's' end),
                  jsonb_build_object('order_id', o.id))
  from orders o, lateral (select coalesce(sum(qty), 0) as n from order_items where order_id = o.id) i
  where o.id = new.order_id;
  return null;
end $$;
create trigger order_offer_notify after insert on public.order_offers
for each row execute function public._order_offer_notify();

select public._apply_grants();
