-- Masked calls between a customer and their rider. Service only (the connect-call Edge Function):
-- the real numbers go to Exotel, never to either app.

create function public.call_numbers(p_order uuid, p_caller uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare r jsonb;
begin
  select case when o.customer_id = p_caller then jsonb_build_object('from', c.phone, 'to', rp.phone)
              when d.rider_id = p_caller then jsonb_build_object('from', rp.phone, 'to', c.phone) end
  into r
  from orders o
  join deliveries d on d.order_id = o.id
  join profiles c on c.id = o.customer_id
  join profiles rp on rp.id = d.rider_id
  where o.id = p_order and d.status in ('assigned', 'picked_up', 'arrived')
    and o.status not in ('delivered', 'return_requested', 'completed', 'cancelled');
  if r is null or r ->> 'from' is null or r ->> 'to' is null then
    perform _fail('CALL_UNAVAILABLE', 'Calling works while a rider is on your order.');
  end if;
  return r;
end $$;

select public._apply_grants();
