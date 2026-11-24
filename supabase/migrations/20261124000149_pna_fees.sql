-- PNA kept every fee: dropping an item recomputed the order's total as subtotal + delivery fee - discount, losing the
-- try-at-door fee and the gift wrap fee, so the customer was under-charged (or over-refunded when prepaid). The total
-- is now place_order's: subtotal + delivery_fee (surge included) - discount + try_fee + gift_fee, with the discount
-- never more than what's left of the subtotal (as rider_finalize does). The refund follows the corrected total, for
-- every order paid online (also one partly refunded since, e.g. after an earlier PNA) or already paid, capped by what is
-- refundable.
-- p_item (optional) names the line, so a substitute offer drops exactly the line it was made for.

-- 20261021000065_pna.sql, with the total recomputed from every fee the order has, and the line by id when given.
drop function public._pna_cancel(uuid, uuid, int);
create function public._pna_cancel(p_order uuid, p_sku uuid, p_qty int, p_item uuid default null) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
declare
  o orders;
  i order_items;
  left_pieces int;
  before bigint;
  amt bigint;
  rid uuid;
begin
  select * into o from orders where id = p_order for update;
  select * into i from order_items
  where order_id = o.id and sku_id = p_sku and (p_item is null or id = p_item) for update;
  if i.id is null or p_qty < 1 or p_qty > i.qty then
    perform _fail('BAD_QTY', 'That many pieces aren''t on this order.');
  end if;
  left_pieces := (select sum(qty) from order_items where order_id = o.id) - p_qty;

  if left_pieces = 0 then
    perform _cancel(o.id, array['confirmed', 'picking']::order_status[], 'Not available at the store');
    insert into order_item_cancellations (order_id, sku_id, qty, unit_price, reason, by_user)
    values (o.id, p_sku, p_qty, i.unit_price, 'pna', auth.uid());
    return true;
  end if;

  if p_qty = i.qty then
    delete from order_items where id = i.id;
  else
    update order_items set qty = qty - p_qty, updated_at = now() where id = i.id;
  end if;
  update inventory set reserved = reserved - p_qty where store_id = o.store_id and sku_id = p_sku;
  before := o.total;
  update orders set subtotal = subtotal - i.unit_price * p_qty,
                    total = greatest(subtotal - i.unit_price * p_qty + delivery_fee
                                     - least(discount, subtotal - i.unit_price * p_qty) + try_fee + gift_fee, 0)
  where id = o.id
  returning * into o;
  amt := least(before - o.total, _refundable(o.id));
  if (o.payment_method = 'online' or o.payment_status = 'paid') and amt > 0 then
    rid := _refund(o.id, amt, 'Item not available');
  end if;
  insert into order_item_cancellations (order_id, sku_id, qty, unit_price, reason, refund_id, by_user)
  values (o.id, p_sku, p_qty, i.unit_price, 'pna', rid, auth.uid());
  perform _order_event(o.id, 'item_cancelled', jsonb_build_object('sku_id', p_sku, 'qty', p_qty, 'reason', 'pna'));
  perform _notify(o.customer_id, 'item_unavailable', 'An item wasn''t available',
                  format('%s × %s from %s wasn''t available and was taken off your order. %s',
                         p_qty, (select p.title from skus s join products p on p.id = s.product_id where s.id = p_sku), o.order_no,
                         case when rid is not null then 'Your refund has started.' else 'You pay less at the door.' end),
                  jsonb_build_object('order_id', o.id));
  return false;
end $$;

select public._apply_grants();
