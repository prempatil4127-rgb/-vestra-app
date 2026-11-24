-- The door bill left out the gift wrap fee: rider_finalize's final_total was kept + delivery fee + try-at-door fee -
-- discount, so a pay-at-door gift order was under-charged by the gift fee and a prepaid one had it refunded. It is now
-- place_order's total (as _pna_cancel in 149): kept + delivery_fee + try_fee + gift_fee - least(discount, kept). The
-- amount due at the door and the refund both follow final_total. An order paid online is refunded the difference even
-- if it was partly refunded before (payment_status then says partially_refunded), capped by what is refundable.

-- 20261024000103_no_returns_reasons.sql, plus gift_fee in final_total.
create or replace function public.rider_finalize(p_order uuid, p_returned jsonb default '[]') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  d deliveries := _my_delivery(p_order);
  o orders;
  x record;
  kept bigint;
  v_final bigint;
  rid uuid;
  wallet bigint := _prepaid(p_order);
  due bigint;
  back bigint := 0;
begin
  select * into o from orders where id = d.order_id for update;
  if o.status not in ('arrived', 'trying_on') then
    perform _fail('BAD_STATUS', 'Mark yourself arrived first.');
  end if;
  if o.final_total is not null then
    perform _fail('ALREADY_FINALIZED', 'The bill for this order is already settled.');
  end if;
  if jsonb_array_length(coalesce(p_returned, '[]')) > 0 then
    if not o.try_at_door then
      perform _fail('NO_TRY_ON', 'This order doesn''t include try at the door.');
    end if;
    insert into returns (order_id, kind, reason, status) values (o.id, 'at_door', 'Returned at the door', 'requested')
    returning id into rid;
    for x in select * from jsonb_to_recordset(p_returned) as t(order_item_id uuid, qty int) loop
      if _no_return(x.order_item_id) then
        perform _fail('NO_RETURN', 'Some pieces can''t be returned or swapped, like innerwear or opened beauty. They''re marked on the product page.');
      end if;
      update order_items set returned_qty = x.qty
      where id = x.order_item_id and order_id = o.id and x.qty between 1 and qty;
      if not found then
        perform _fail('BAD_RETURN_ITEM', 'Check the returned pieces and try again.');
      end if;
      insert into return_items (return_id, order_item_id, qty) values (rid, x.order_item_id, x.qty);
    end loop;
  end if;

  select coalesce(sum(unit_price * (qty - returned_qty)), 0) into kept from order_items where order_id = o.id;
  v_final := kept + o.delivery_fee + o.try_fee + o.gift_fee - least(o.discount, kept);
  update orders set final_total = v_final where id = o.id;
  due := v_final - wallet;

  if o.payment_method = 'online' then
    back := least(greatest(o.total - v_final, 0), _refundable(o.id));
    if back > 0 then
      perform _refund(o.id, back, 'Returned at the door');
    end if;
  elsif o.payment_method = 'pay_at_door' and due > 0 then
    insert into payments (order_id, purpose, amount) values (o.id, 'at_door', due);
  elsif o.payment_method = 'pay_at_door' and due < 0 then
    perform _refund(o.id, -due, 'Returned at the door');
  end if;
  return jsonb_build_object('final_total', v_final, 'kept_subtotal', kept,
                            'amount_due', case when o.payment_method = 'pay_at_door' then greatest(due, 0) else 0 end,
                            'refund', back);
end $$;

select public._apply_grants();
