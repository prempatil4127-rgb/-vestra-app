-- "This is a gift": the shopper pays a small wrapping fee (gift_wrap_fee, Rs 49) and can add a note. The picker sees
-- it while packing, wraps the order and puts the note card in. The fee is a Vestra service on the invoice, like
-- delivery.

alter table public.orders add column gift_fee bigint not null default 0 check (gift_fee >= 0);
alter table public.orders add column gift_note text check (char_length(gift_note) <= 200);
insert into app_config (key, value, is_public) values ('gift_wrap_fee', '4900', true) on conflict (key) do nothing;

-- 20261024000104_invoice_preorder.sql, plus p_gift and p_gift_note.
drop function public.place_order(uuid, jsonb, public.delivery_mode, boolean, public.payment_method, text, bigint, boolean, boolean);
create function public.place_order(p_address uuid, p_items jsonb, p_mode public.delivery_mode,
                                   p_try_at_door boolean, p_payment public.payment_method,
                                   p_coupon text default null, p_expected_total bigint default null,
                                   p_use_wallet boolean default false,
                                   p_when_open boolean default false, p_gift boolean default false,
                                   p_gift_note text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  q jsonb := _quote(uid, p_address, p_items, p_mode, p_coupon);
  store uuid := (q ->> 'store_id')::uuid;
  l record;
  o orders;
  a addresses;
  d uuid;
  jid uuid;
  used bigint := 0;
  later timestamptz;
  fee bigint := case when p_try_at_door then coalesce(_cfg('try_at_door_fee')::bigint, 5000) else 0 end;
  gift bigint := case when p_gift then coalesce(_cfg('gift_wrap_fee')::bigint, 4900) else 0 end;
  note text := case when p_gift then nullif(trim(p_gift_note), '') end;
begin
  if char_length(note) > 200 then
    perform _fail('GIFT_NOTE_LONG', 'Keep the gift note under 200 characters.');
  end if;
  if not (q ->> 'ok')::boolean then
    perform _fail('BAG_CHANGED', 'Some items just sold out or changed. Check your bag.');
  end if;
  if p_expected_total is not null and p_expected_total <> (q ->> 'total')::bigint then
    perform _fail('PRICE_CHANGED', 'Delivery charges just changed. Check the new total and place your order again.');
  end if;
  if not (q ->> 'store_open')::boolean and coalesce(p_when_open, false) then
    if p_mode = 'drone' then
      perform _fail('DRONE_WHEN_OPEN', 'Orders for later go by rider. Choose rider delivery.');
    end if;
    later := _next_opening(store);
  elsif not (q ->> 'store_open')::boolean then
    perform _fail('STORE_CLOSED', 'Our store near you is closed right now.');
  end if;
  if q ->> 'coupon_error' is not null then
    perform _fail('COUPON_INVALID', q ->> 'coupon_error');
  end if;
  if p_mode = 'drone' and not (q ->> 'drone_available')::boolean then
    perform _fail('DRONE_UNAVAILABLE', 'Drone delivery isn''t available for this order. Choose rider delivery.');
  end if;
  if p_mode = 'drone' and p_try_at_door then
    perform _fail('TRY_ON_RIDER_ONLY', 'Try at the door works with rider delivery only.');
  end if;
  if p_mode = 'drone' and p_payment = 'pay_at_door' then
    perform _fail('PAY_ONLINE_FOR_DRONE', 'Drone orders are paid online.');
  end if;
  if p_payment = 'pay_at_door' and (q ->> 'total')::bigint > (q ->> 'pay_at_door_max')::bigint then
    perform _fail('PAY_ONLINE_REQUIRED',
                  format('Orders above %s need online payment.', _rs((q ->> 'pay_at_door_max')::bigint)));
  end if;

  -- Reserve stock. The WHERE clause and the inventory check constraint make overselling impossible.
  for l in select * from jsonb_to_recordset(q -> 'lines') as x(sku_id uuid, qty int) loop
    update inventory set reserved = reserved + l.qty
    where store_id = store and sku_id = l.sku_id and on_hand - reserved >= l.qty;
    if not found then
      perform _fail('OUT_OF_STOCK', 'Someone just bought the last one. Check your bag.');
    end if;
  end loop;

  if q ->> 'coupon_code' is not null then
    update coupons set uses_left = uses_left - 1
    where code = q ->> 'coupon_code' and uses_left is not null and uses_left > 0;
    if not found and exists (select 1 from coupons where code = q ->> 'coupon_code' and uses_left is not null) then
      perform _fail('COUPON_INVALID', 'This coupon has run out.');
    end if;
  end if;

  select * into a from addresses where id = p_address;
  insert into orders (customer_id, store_id, zone_id, address_id, address_snapshot, delivery_mode, try_at_door,
                      payment_method, subtotal, delivery_fee, surge_fee, discount, total, coupon_code, eta_at, is_express, try_fee,
                      scheduled_for, gift_fee, gift_note)
  values (uid, store, (q ->> 'zone_id')::uuid, a.id,
          _address_json(a.id) || (select jsonb_build_object('name', full_name, 'phone', phone) from profiles where id = uid),
          p_mode, coalesce(p_try_at_door, false), p_payment, (q ->> 'subtotal')::bigint,
          (q ->> 'delivery_fee')::bigint, (q ->> 'surge_fee')::bigint, (q ->> 'discount')::bigint,
          (q ->> 'total')::bigint + fee + gift, q ->> 'coupon_code', coalesce(later, now()) + make_interval(mins => (q ->> 'eta_min')::int),
          coalesce((q ->> 'express')::boolean, false), fee, later, gift, note)
  returning * into o;

  insert into order_items (order_id, sku_id, qty, unit_price)
  select o.id, x.sku_id, x.qty, x.price from jsonb_to_recordset(q -> 'lines') as x(sku_id uuid, qty int, price bigint);

  insert into deliveries (order_id, mode, otp) values (o.id, p_mode, _otp()) returning id into d;
  if p_mode = 'drone' then
    insert into drone_jobs (order_id, partner, pad_id, payload_g)
    values (o.id, coalesce(_cfg('drone_partner') #>> '{}', 'manual'), a.drone_pad_id, (q ->> 'weight_g')::int)
    returning id into jid;
    update deliveries set drone_job_id = jid where id = d;
  end if;

  -- Wallet money goes first; whatever is left is paid online or at the door.
  if p_use_wallet then
    used := least(_wallet_balance(uid), o.total);
    if used > 0 then
      perform _wallet_add(uid, -used, 'order', o.order_no, o.id);
      insert into payments (order_id, purpose, amount, status, method, paid_at)
      values (o.id, 'wallet', used, 'captured', 'wallet', now());
    end if;
  end if;
  if p_payment = 'pay_at_door' then
    if _pay_now(o.id) = 0 then
      perform _confirm(o.id);  -- otherwise it waits for the try-at-door fee to be paid online
    end if;
  elsif used > 0 and used = o.total then
    update orders set payment_status = 'paid' where id = o.id;
    perform _confirm(o.id);
  end if;
  select * into o from orders where id = o.id;
  return jsonb_build_object('order_id', o.id, 'order_no', o.order_no, 'status', o.status, 'total', o.total,
                            'payment_method', o.payment_method, 'wallet_used', used, 'to_pay', o.total - used,
                            'try_fee', o.try_fee, 'gift_fee', o.gift_fee, 'pay_now', _pay_now(o.id));
end $$;

-- 20261024000104_invoice_preorder.sql: the gift wrap fee is billed by Vestra, like delivery.
create or replace function public._issue_invoices() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_fy text := to_char(now() at time zone 'Asia/Kolkata' - interval '3 months', 'YY')
             || to_char(now() at time zone 'Asia/Kolkata' + interval '9 months', 'YY');
  sel text;
  n int;
begin
  for sel in
    select distinct p.brand_id::text from order_items i join skus s on s.id = i.sku_id join products p on p.id = s.product_id
    where i.order_id = new.id and i.qty > i.returned_qty
    union
    select 'vestra' where coalesce(new.delivery_fee, 0) + coalesce(new.try_fee, 0) + coalesce(new.gift_fee, 0) > 0
  loop
    if not exists (select 1 from order_invoices where order_id = new.id and seller = sel) then
      insert into invoice_series (seller, fy, last_no) values (sel, v_fy, 1)
      on conflict (seller, fy) do update set last_no = invoice_series.last_no + 1
      returning last_no into n;
      insert into order_invoices (order_id, seller, invoice_no) values (new.id, sel, v_fy || '/' || lpad(n::text, 6, '0'));
    end if;
  end loop;
  return null;
end $$;

-- 20261024000104_invoice_preorder.sql, plus the gift wrap line.
create or replace function public.order_invoice(p_order uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare o orders; kept bigint; off bigint; services jsonb;
begin
  select * into o from orders where id = p_order and (customer_id = _uid() or is_ops());
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  if o.status not in ('delivered', 'return_requested', 'completed') then
    perform _fail('NOT_DELIVERED', 'The invoice is ready once your order is delivered.');
  end if;
  select coalesce(sum(unit_price * (qty - returned_qty)), 0) into kept from order_items where order_id = o.id;
  off := least(o.discount, kept);

  select coalesce(jsonb_agg(x order by x ->> 'title'), '[]') into services from (
    select jsonb_build_object('title', t.title, 'sac', '9968', 'amount', t.amount, 'rate', 18,
                              'taxable', round(t.amount * 100 / 118.0), 'tax', t.amount - round(t.amount * 100 / 118.0)) as x
    from (values ('Delivery', o.delivery_fee), ('Try at the door', o.try_fee), ('Gift wrap', o.gift_fee)) as t(title, amount) where t.amount > 0) s;

  return jsonb_build_object(
    'order_no', o.order_no, 'date', coalesce(o.delivered_at, o.created_at),
    'buyer', jsonb_build_object('name', o.address_snapshot ->> 'name',
                                'address', concat_ws(', ', o.address_snapshot ->> 'flat', o.address_snapshot ->> 'tower',
                                                     o.address_snapshot ->> 'society', o.address_snapshot ->> 'landmark')),
    'dispatched_from', (select jsonb_build_object('name', name, 'address', address) from stores where id = o.store_id),
    'place_of_supply', 'Maharashtra',
    'sellers', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'invoice_no', coalesce((select invoice_no from order_invoices where order_id = o.id and seller = g.brand_id::text),
                              o.order_no || '/' || g.n), 'name', coalesce(g.legal_name, g.brand), 'brand', g.brand, 'gstin', g.gstin,
        'items', g.items, 'taxable', g.taxable, 'tax', g.tax, 'total', g.total) order by g.n), '[]')
      from (
        select row_number() over (order by b.name) as n, b.id as brand_id, b.name as brand, b.legal_name, b.gstin,
               jsonb_agg(jsonb_build_object('title', l.title, 'size', l.size, 'hsn', l.hsn, 'qty', l.qty, 'price', l.unit_price,
                                            'discount', l.share, 'rate', l.rate, 'taxable', l.taxable, 'tax', l.net - l.taxable)
                         order by l.title) as items,
               sum(l.taxable) as taxable, sum(l.net - l.taxable) as tax, sum(l.net) as total
        from (
          select p.brand_id, p.title, s.size, p.hsn_code as hsn, i.qty - i.returned_qty as qty, i.unit_price, p.gst_rate as rate,
                 v.share, i.unit_price * (i.qty - i.returned_qty) - v.share as net,
                 round((i.unit_price * (i.qty - i.returned_qty) - v.share) * 100 / (100 + p.gst_rate)) as taxable
          from order_items i join skus s on s.id = i.sku_id join products p on p.id = s.product_id
          cross join lateral (select case when kept = 0 then 0
                                          else round(off::numeric * i.unit_price * (i.qty - i.returned_qty) / kept) end as share) v
          where i.order_id = o.id and i.qty > i.returned_qty
        ) l join brands b on b.id = l.brand_id
        group by b.id, b.name, b.legal_name, b.gstin
      ) g),
    'services', jsonb_build_object('name', coalesce(_cfg('vestra_legal_name') #>> '{}', 'Vestra'),
                                   'gstin', _cfg('vestra_gstin') #>> '{}',
                                   'invoice_no', coalesce((select invoice_no from order_invoices
                                                           where order_id = o.id and seller = 'vestra'), o.order_no || '/S'),
                                   'items', services),
    'total', coalesce(o.final_total, o.total));
end $$;

-- 20261024000104_invoice_preorder.sql, plus the gift.
create or replace function public.order_detail(p_order uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  o orders;
  d deliveries;
  window_h int := coalesce(_cfg('return_window_hours')::int, 24);
begin
  select * into o from orders where id = p_order and (customer_id = uid or is_ops());
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  select * into d from deliveries where order_id = o.id;
  return jsonb_build_object(
    'id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_mode', o.delivery_mode,
    'try_at_door', o.try_at_door, 'payment_method', o.payment_method, 'payment_status', o.payment_status,
    'subtotal', o.subtotal, 'delivery_fee', o.delivery_fee, 'surge_fee', o.surge_fee, 'discount', o.discount,
    'total', o.total, 'final_total', o.final_total, 'coupon_code', o.coupon_code, 'eta_at', o.eta_at,
    'placed_at', o.placed_at, 'confirmed_at', o.confirmed_at, 'delivered_at', o.delivered_at,
    'cancelled_at', o.cancelled_at, 'cancel_reason', o.cancel_reason, 'rating', o.rating,
    'address', o.address_snapshot,
    'store', (select jsonb_build_object('name', name, 'lat', _lat(location), 'lng', _lng(location))
              from stores where id = o.store_id),
    'items', _order_items_json(o.id),
    'delivery', jsonb_build_object(
      'status', d.status, 'otp', d.otp, 'assigned_at', d.assigned_at, 'picked_at', d.picked_at,
      'arrived_at', d.arrived_at,
      'rider_name', (select coalesce(full_name, 'Your rider') from profiles where id = d.rider_id),
      'rider_location', (select jsonb_build_object('lat', _lat(location), 'lng', _lng(location), 'at', recorded_at)
                         from rider_locations where order_id = o.id order by recorded_at desc limit 1)),
    'drone', (select jsonb_build_object('status', j.status, 'eta_at', j.eta_at, 'society', pd.society,
                                        'lat', _lat(pd.location), 'lng', _lng(pd.location))
              from drone_jobs j join drone_pads pd on pd.id = j.pad_id where j.order_id = o.id),
    'amount_due', case when o.payment_method = 'pay_at_door' and o.status not in ('delivered', 'completed', 'cancelled',
                                                                                   'return_requested')
                       then greatest(coalesce(o.final_total, o.total) - _prepaid(o.id), 0) else 0 end,
    'try_fee', o.try_fee, 'scheduled_for', o.scheduled_for, 'gift_fee', o.gift_fee, 'gift_note', o.gift_note,
    'together_with', coalesce((select order_no from orders where id = d.combined_with), (select xo.order_no from deliveries x join orders xo on xo.id = x.order_id where x.combined_with = o.id and x.status <> 'cancelled' limit 1)), 'door_choice', o.door_choice, 'pay_now', _pay_now(o.id), 'prepaid', _prepaid(o.id),
    'wallet_used', _wallet_paid(o.id),
    'exchange_of', (select order_no from orders x where x.id = o.exchange_of),
    'refunds', (select coalesce(jsonb_agg(jsonb_build_object('amount', rf.amount, 'status', rf.status, 'reason', rf.reason,
                                                             'created_at', rf.created_at,
                                                             'to_wallet', coalesce(pm.purpose = 'wallet', false))
                                          order by rf.created_at), '[]')
                from refunds rf left join payments pm on pm.id = rf.payment_id where rf.order_id = o.id),
    'returns', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'kind', r.kind, 'status', r.status,
                                                             'reason', r.reason) order by r.created_at), '[]')
                from returns r where r.order_id = o.id),
    'can_cancel', o.status in ('placed', 'confirmed'),
    'can_return', o.status = 'delivered' and o.delivered_at > now() - make_interval(hours => window_h)
                  and exists (select 1 from order_items where order_id = o.id and qty > returned_qty),
    'timeline', (select coalesce(jsonb_agg(jsonb_build_object('status', after ->> 'status', 'at', created_at)
                                           order by id), '[]')
                 from audit_logs where table_name = 'orders' and action = 'status' and row_id = o.id::text));
end $$;

-- 20261022000074_floor_modes.sql: the picker's order says when it's a gift, and the note to put in.
create or replace function public.floor_me() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  me profiles;
  sh picker_shifts;
  a attendance_days;
  o orders;
begin
  select * into me from profiles where id = uid;
  if me.store_id is not null then
    perform _end_stale_shifts(me.store_id);
  end if;
  select * into sh from picker_shifts where picker_id = uid and ended_at is null;
  select * into a from attendance_days where picker_id = uid and day = _ist_day();
  select * into o from orders where picker_id = uid and status in ('confirmed', 'picking') order by picker_assigned_at limit 1;
  if me.store_id is not null then
    perform _floor_tasks_sync(me.store_id);
  end if;
  return jsonb_build_object(
    'id', me.id, 'name', me.full_name, 'role', me.role, 'phone', me.phone, 'staff_code', me.staff_code,
    'store', (select jsonb_build_object('id', id, 'code', code, 'name', name) from stores where id = me.store_id),
    'state', case when sh.id is null then 'off' when sh.break_since is not null then 'break' else 'online' end,
    'shift', case when sh.id is not null then jsonb_build_object(
               'started_at', sh.started_at, 'online_s', sh.online_s, 'break_since', sh.break_since,
               'auto_breaks', sh.auto_breaks) end,
    'busy', _floor_busy(uid),
    'server_now', now(),
    'task', (select _floor_task_json(id) from floor_tasks where assigned_to = uid and status = 'active' limit 1),
    -- Offered only to someone free: online, no order, no task of their own.
    'mode', coalesce(sh.mode, 'picking'),
    -- What's waiting in each mode, for the mode switcher.
    'waiting', jsonb_build_object(
      'picking', (select count(*) from orders where store_id = me.store_id and status = 'confirmed' and picker_id is null),
      'putaway', (select count(*) from floor_tasks where store_id = me.store_id and status = 'open'
                  and kind in ('return', 'receiving', 'putaway')),
      -- the same bins floor_shelf_list shows: not your own recounts
      'shelf', (select count(*) from floor_tasks f join count_tasks c on c.id = f.ref_id
                where f.store_id = me.store_id and f.kind = 'count' and f.status <> 'done'
                  and not (c.status = 'recount' and c.first_by = uid))),
    'next_task', case when sh.id is not null and sh.break_since is null and o.id is null
                       and not exists (select 1 from floor_tasks where assigned_to = uid and status = 'active') then
                   (select _floor_task_json(t.id) from floor_tasks t
                    where t.store_id = me.store_id and t.status = 'open' and t.kind = any(_mode_kinds(sh.mode))
                      and not exists (select 1 from count_tasks c where t.kind = 'count' and c.id = t.ref_id
                                      and c.status = 'recount' and c.first_by = uid)  -- never your own recount
                    order by array_position(array['cash', 'return', 'receiving', 'putaway', 'count'], t.kind), t.created_at limit 1) end,
    'order', case when o.id is not null then jsonb_build_object(
               'id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_mode', o.delivery_mode,
               'offered_at', o.picker_assigned_at, 'accept_s', coalesce(_cfg('offer_accept_s')::int, 45),
               'pick_started_at', o.pick_started_at, 'pick_allowed_s', coalesce(o.pick_allowed_s, _pick_allowed(o.id)),
               'pieces', (select coalesce(sum(qty), 0) from order_items where order_id = o.id),
               'gift', o.gift_fee > 0, 'gift_note', o.gift_note,
               'items', _store_items_json(o.id, o.store_id)) end,
    'today', jsonb_build_object('online_s', coalesce(a.online_s, 0), 'break_s', coalesce(a.break_s, 0),
                                'result', _attendance_result(coalesce(a.online_s, 0)), 'first_in', a.first_in),
    'rules', jsonb_build_object('full_s', round(coalesce(_cfg('shift_full_hours')::numeric, 9) * 3600),
                                'half_s', round(coalesce(_cfg('shift_half_hours')::numeric, 4.5) * 3600),
                                'auto_break_s', round(coalesce(_cfg('auto_break_minutes')::numeric, 5) * 60)));
end $$;

select public._apply_grants();
