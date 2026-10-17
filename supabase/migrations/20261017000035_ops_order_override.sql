-- Emergency order controls for ops (Console → order): when a rider or the system gets stuck, ops move an order on
-- themselves. Each action runs the real step (the store's or the rider's), with the same stock, payment, rider pay and
-- notification effects, skipping only the checks a person on the spot would do: the pack scan, the bag scan, the
-- arrival GPS check and the customer's delivery code. Every action needs a reason, which goes into the order timeline
-- with who did it.

-- Runs the following calls as another user (a rider's own step checks that the caller is that rider). The caller
-- restores the previous user before returning; nothing outside this transaction sees the change.
create function public._run_as(p_user text) returns void
language sql as $$
  select set_config('request.jwt.claim.sub', coalesce(p_user, ''), true)
$$;

create function public.ops_order_action(p_order uuid, p_action text, p_reason text, p jsonb default '{}')
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _ops();
  me text := current_setting('request.jwt.claim.sub', true);
  o orders;
  d deliveries;
  new_rider uuid;
  old_rider uuid;
  due payments;
  res jsonb;
  dispatched boolean;
  rid uuid;
begin
  if length(btrim(coalesce(p_reason, ''))) < 3 then
    perform _fail('REASON_REQUIRED', 'Say why you''re changing this order.');
  end if;
  select * into o from orders where id = p_order for update;
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  if o.status in ('delivered', 'completed', 'return_requested', 'cancelled') then
    perform _fail('ORDER_CLOSED', format('This order is already %s.', replace(o.status::text, '_', ' ')));
  end if;
  select * into d from deliveries where order_id = o.id for update;
  perform _order_event(o.id, 'ops_override', jsonb_build_object('action', p_action, 'reason', btrim(p_reason)));

  case p_action
  when 'start_picking' then
    perform _set_status(o.id, array['confirmed']::order_status[], 'picking');

  when 'packed' then
    -- Without the pack scan: ops confirm the bag is right.
    perform _set_status(o.id, array['confirmed', 'picking']::order_status[], 'packed');
    if d.rider_id is not null and o.delivery_mode = 'rider' then
      perform _notify(d.rider_id, 'order_packed', o.order_no || ' is packed', 'Pick it up from the counter.',
                      jsonb_build_object('order_id', o.id));
    end if;

  when 'assign' then
    new_rider := nullif(p ->> 'rider_id', '')::uuid;
    if new_rider is null or not exists (select 1 from rider_profiles where user_id = new_rider and kyc_status = 'approved') then
      perform _fail('RIDER_NOT_FOUND', 'Pick an approved rider.');
    end if;
    if d.status not in ('pending', 'offered', 'assigned', 'picked_up', 'arrived') then
      perform _fail('BAD_STATUS', 'This delivery can''t take a rider now.');
    end if;
    old_rider := d.rider_id;
    if old_rider = new_rider then
      perform _fail('SAME_RIDER', 'This rider already has the order.');
    end if;
    -- After pickup the bag is with the old rider: the new rider takes it over where it is.
    update deliveries set rider_id = new_rider, offered_to = null, offer_expires_at = null,
      status = case when status in ('pending', 'offered') then 'assigned'::delivery_status else status end,
      assigned_at = now()
    where id = d.id;
    perform _notify(new_rider, 'ops_assigned', format('%s is yours', o.order_no),
                    'Vestra gave you this order. Open the app to start.', jsonb_build_object('order_id', o.id));
    if old_rider is not null then
      perform _notify(old_rider, 'ops_unassigned', format('%s moved to another rider', o.order_no),
                      btrim(p_reason), jsonb_build_object('order_id', o.id));
    end if;
    perform _notify(o.customer_id, 'rider_assigned', 'Rider assigned',
                    format('%s will deliver %s.', coalesce((select full_name from profiles where id = new_rider), 'Your rider'),
                           o.order_no), jsonb_build_object('order_id', o.id));

  when 'unassign' then
    if d.status not in ('offered', 'assigned') then
      perform _fail('BAD_STATUS', 'Only before pickup. Once a rider has the bag, assign another rider instead.');
    end if;
    old_rider := coalesce(d.rider_id, d.offered_to);
    update deliveries set status = 'pending', rider_id = null, offered_to = null, offer_expires_at = null,
      assigned_at = null, declined_by = array_append(declined_by, old_rider)
    where id = d.id;
    perform _notify(old_rider, 'ops_unassigned', format('%s was taken off you', o.order_no), btrim(p_reason),
                    jsonb_build_object('order_id', o.id));
    perform _dispatch(o.id);

  when 'dispatch' then
    if d.rider_id is null then
      perform _fail('NO_RIDER', 'Assign a rider first.');
    end if;
    perform _run_as(d.rider_id::text);
    perform rider_pickup(o.id, o.order_no);  -- the bag code is the order number

  when 'arrived' then
    if d.rider_id is null then
      perform _fail('NO_RIDER', 'Assign a rider first.');
    end if;
    perform _run_as(d.rider_id::text);
    perform rider_arrived(o.id, (o.address_snapshot ->> 'lat')::float8, (o.address_snapshot ->> 'lng')::float8);

  when 'settle', 'delivered' then
    if d.rider_id is null then
      perform _fail('NO_RIDER', 'Assign a rider first.');
    end if;
    perform _run_as(d.rider_id::text);
    if o.status = 'out_for_delivery' then
      perform rider_arrived(o.id, (o.address_snapshot ->> 'lat')::float8, (o.address_snapshot ->> 'lng')::float8);
    end if;
    -- Try-on: which pieces the customer handed back ([{order_item_id, qty}]); none means they kept everything.
    if o.final_total is null and (p_action = 'settle' or jsonb_array_length(coalesce(p -> 'returned', '[]')) > 0) then
      perform rider_finalize(o.id, coalesce(p -> 'returned', '[]'));
    end if;
    if p_action = 'delivered' then
      select * into o from orders where id = o.id;
      if o.final_total is null then
        perform rider_finalize(o.id, '[]');
        select * into o from orders where id = o.id;
      end if;
      if o.payment_method = 'pay_at_door' and o.final_total > 0
         and not exists (select 1 from payments where order_id = o.id and purpose = 'at_door' and status = 'captured') then
        case p ->> 'paid'
        when 'cash' then
          perform rider_take_cash(o.id);
        when 'upi' then
          select * into due from payments where order_id = o.id and purpose = 'at_door' order by created_at desc limit 1;
          insert into payments (order_id, purpose, method, amount, status, paid_at)
          values (o.id, 'at_door', 'upi', due.amount, 'captured', now());
        else
          perform _fail('PAYMENT_NEEDED', 'Say how the customer paid: cash to the rider, or UPI.');
        end case;
      end if;
      res := rider_complete(o.id, d.otp);
      if res ->> 'ok' <> 'true' then
        perform _fail('NOT_DELIVERED', coalesce(res ->> 'error', 'The delivery couldn''t be completed.'));
      end if;
    end if;

  when 'cancel' then
    dispatched := o.status in ('out_for_delivery', 'arrived', 'trying_on');
    if not dispatched then
      perform _cancel(o.id, array['placed', 'confirmed', 'picking', 'packed']::order_status[], btrim(p_reason));
    else
      -- Like _cancel, except the stock: it left the store at pickup (unreserved then), so nothing is unreserved
      -- now. The bag comes back through the store's Returns, which puts the pieces back on the shelf.
      perform _set_status(o.id, array['out_for_delivery', 'arrived', 'trying_on']::order_status[], 'cancelled');
      update orders set cancel_reason = btrim(p_reason) where id = o.id;
      update deliveries set status = 'cancelled', offered_to = null, offer_expires_at = null where order_id = o.id;
      if o.coupon_code is not null then
        update coupons set uses_left = uses_left + 1 where code = o.coupon_code and uses_left is not null;
      end if;
      if o.payment_status = 'paid' then
        -- A settled try-on may already have refunded the returned pieces.
        perform _refund(o.id, o.total - (select coalesce(sum(amount), 0) from refunds where order_id = o.id)::bigint,
                        'Order cancelled');
      end if;
      perform _notify(o.customer_id, 'order_cancelled', 'Order cancelled', format('%s was cancelled. %s', o.order_no,
                      case when o.payment_status = 'paid' then 'Your refund has started.' else '' end),
                      jsonb_build_object('order_id', o.id));
      insert into returns (order_id, kind, reason, status)
      values (o.id, 'at_door', 'Order cancelled by Vestra: ' || btrim(p_reason), 'requested') returning id into rid;
      insert into return_items (return_id, order_item_id, qty)
      select rid, i.id, i.qty - i.returned_qty from order_items i where i.order_id = o.id and i.qty > i.returned_qty;
      if d.rider_id is not null then
        perform _notify(d.rider_id, 'ops_cancelled', format('%s was cancelled', o.order_no),
                        'Bring the bag back to the store.', jsonb_build_object('order_id', o.id));
      end if;
    end if;

  else
    perform _fail('BAD_ACTION', 'Unknown action.');
  end case;

  perform _run_as(me);
  return order_detail(o.id);
end $$;

select public._apply_grants();
