-- Combined delivery: the order that joins another order's trip pays no delivery fee (the shopper pays for one trip).
-- Pay-at-door orders just owe less; an order already paid online gets the fee back.

create function public._waive_delivery_fee(p_order uuid, p_mate uuid) returns bigint
language plpgsql security definer set search_path = public, extensions as $$
declare o orders; fee bigint;
begin
  select * into o from orders where id = p_order for update;
  fee := o.delivery_fee;
  if fee <= 0 then
    return 0;
  end if;
  update orders set delivery_fee = 0, surge_fee = 0, total = greatest(total - fee, 0) where id = o.id;
  if o.payment_method = 'online' then
    perform _refund(o.id, least(fee, _refundable(o.id)),
                    'Delivery fee off: coming with ' || (select order_no from orders where id = p_mate));
  end if;
  return fee;
end $$;

-- 20261024000101_combined_delivery.sql: the joining order's delivery fee comes off.
create or replace function public._dispatch(p_order uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  o orders;
  d deliveries;
  anchor geography;
  pick uuid;
  mate deliveries;
  waived bigint;
  secs int := coalesce(_cfg('offer_seconds')::int, 20);
begin
  select * into o from orders where id = p_order;
  select * into d from deliveries where order_id = p_order for update;
  if d.id is null or d.status not in ('pending', 'offered') then
    return;
  end if;
  if d.mode = 'rider' then
    select x.* into mate from deliveries x join orders xo on xo.id = x.order_id
    where x.order_id <> o.id and x.mode = 'rider' and x.status = 'assigned'
      and xo.customer_id = o.customer_id and xo.store_id = o.store_id
      and (xo.address_id = o.address_id
           or (xo.address_snapshot ->> 'lat', xo.address_snapshot ->> 'lng') = (o.address_snapshot ->> 'lat', o.address_snapshot ->> 'lng'))
    order by x.assigned_at desc limit 1;
    if mate.id is not null then
      update deliveries set status = 'assigned', rider_id = mate.rider_id, assigned_at = now(), offered_to = null,
                            offer_expires_at = null, combined_with = mate.order_id
      where id = d.id;
      waived := _waive_delivery_fee(o.id, mate.order_id);
      perform _notify(mate.rider_id, 'delivery_offer', 'Added to your trip: ' || o.order_no,
                      format('Same customer, same address as %s. Pick up both bags.',
                             (select order_no from orders where id = mate.order_id)),
                      jsonb_build_object('order_id', o.id));
      perform _notify(o.customer_id, 'rider_assigned', 'Coming together',
                      format('%s comes with your other order, with %s.%s', o.order_no,
                             coalesce((select full_name from profiles where id = mate.rider_id), 'your rider'),
                             case when waived > 0 then format(' No delivery fee for this one: %s off.', _rs(waived)) else '' end),
                      jsonb_build_object('order_id', o.id));
      return;
    end if;
  end if;
  if d.mode = 'drone' then
    select pd.location into anchor from drone_jobs j join drone_pads pd on pd.id = j.pad_id where j.order_id = p_order;
  else
    select location into anchor from stores where id = o.store_id;
  end if;

  select rp.user_id into pick
  from rider_profiles rp
  where rp.is_online and rp.kyc_status = 'approved'
    and rp.last_seen_at > now() - interval '2 minutes'
    and (d.mode = 'drone' or rp.home_store_id = o.store_id)
    and rp.returning_since is null and not _cash_blocked(rp.user_id)
    and not (rp.user_id = any (d.declined_by))
    and not exists (select 1 from deliveries x where x.rider_id = rp.user_id
                    and x.status in ('assigned', 'picked_up', 'arrived'))
    and not exists (select 1 from deliveries x where x.offered_to = rp.user_id and x.id <> d.id
                    and x.status = 'offered' and x.offer_expires_at > now())
  order by _on_shift(rp.user_id) desc, rp.fleet = 'own' desc, st_distance(coalesce(rp.last_location, anchor), anchor),
           rp.last_seen_at desc
  limit 1;

  if pick is null then
    -- Nobody free. Clear the decline list so everyone is asked again on the next round.
    update deliveries set status = 'pending', offered_to = null, offer_expires_at = null, declined_by = '{}'
    where id = d.id;
    return;
  end if;
  update deliveries set status = 'offered', offered_to = pick, offer_expires_at = now() + make_interval(secs => secs)
  where id = d.id;
  perform _notify(pick, 'delivery_offer', 'New order ' || o.order_no,
                  format('Accept within %s seconds.', secs), jsonb_build_object('order_id', o.id));
end $$;

select public._apply_grants();
