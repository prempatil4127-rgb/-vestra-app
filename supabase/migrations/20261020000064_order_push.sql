-- Vestra Picker, phase 2 (docs/picker-app-plan.pdf): orders pushed one at a time, ringing, and the pick timer.
--
-- A confirmed order is offered to one free person at the store (online, not on a break, no order in hand): the one
-- who's had nothing longest. Their app rings until they tap Start picking. Not started within offer_accept_s, the
-- offer is missed and the order goes to the next free person (someone who hasn't missed it, when there is one). Start
-- picking starts the timer: pick_base_s for the first piece and pick_per_piece_s for each one after. Packing stops it
-- and records whether it was on time. Every offer is kept.

update app_config set value = '1' where key = 'picker_max_orders';
insert into app_config (key, value, is_public) values
  ('pick_base_s', '35', false), ('pick_per_piece_s', '25', false), ('offer_accept_s', '45', false)
on conflict (key) do nothing;

alter table public.orders
  add column pick_allowed_s int,
  add column pick_started_at timestamptz,
  add column picked_at timestamptz,
  add column pick_on_time boolean;

create table public.order_offers (
  id bigint generated always as identity primary key,
  order_id uuid not null references public.orders (id),
  picker_id uuid not null references public.profiles (id),
  store_id uuid not null references public.stores (id),
  offered_at timestamptz not null default now(),
  accepted_at timestamptz,
  missed_at timestamptz
);
create index order_offers_order_idx on public.order_offers (order_id);
create index order_offers_picker_idx on public.order_offers (picker_id, offered_at desc);
alter table public.order_offers enable row level security;

-- Seconds allowed to pick an order: the first piece, then each piece after it.
create function public._pick_allowed(p_order uuid) returns int
language sql stable security definer set search_path = public, extensions as $$
  select (coalesce(_cfg('pick_base_s')::int, 35)
          + coalesce(_cfg('pick_per_piece_s')::int, 25) * greatest(coalesce(sum(qty), 1) - 1, 0))::int
  from order_items where order_id = p_order
$$;

-- An order handed to someone not yet picking is an offer.
create function public._orders_offer() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  insert into order_offers (order_id, picker_id, store_id) values (new.id, new.picker_id, new.store_id);
  return null;
end $$;
create trigger orders_offer after update of picker_id on public.orders
for each row when (new.picker_id is not null and new.picker_id is distinct from old.picker_id and new.status = 'confirmed')
execute function public._orders_offer();

-- Start picking accepts the offer and starts the timer; packing stops it.
create function public._orders_pick_timer() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  if new.status = 'picking' and old.status = 'confirmed' then
    new.pick_started_at := now();
    new.pick_allowed_s := _pick_allowed(new.id);
    update order_offers set accepted_at = now()
    where order_id = new.id and picker_id = new.picker_id and accepted_at is null and missed_at is null;
  elsif new.status = 'packed' and old.status = 'picking' and new.pick_started_at is not null then
    new.picked_at := now();
    new.pick_on_time := now() - new.pick_started_at <= make_interval(secs => new.pick_allowed_s);
  end if;
  return new;
end $$;
create trigger orders_pick_timer before update of status on public.orders
for each row execute function public._orders_pick_timer();


-- Same as 20261019000039 apart from missed offers and preferring someone who hasn't missed the order.
create or replace function public._assign_pickers(p_store uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  maxn int := coalesce(_cfg('picker_max_orders')::int, 2);
  o record;
  pick uuid;
begin
  -- Offers not started in time are missed and go back to the queue.
  update order_offers f set missed_at = now()
  from orders x
  where x.id = f.order_id and f.picker_id = x.picker_id and f.accepted_at is null and f.missed_at is null
    and x.store_id = p_store and x.status = 'confirmed'
    and x.picker_assigned_at < now() - make_interval(secs => coalesce(_cfg('offer_accept_s')::int, 45));
  update orders set picker_id = null, picker_assigned_at = null
  where store_id = p_store and status = 'confirmed' and picker_id is not null
    and (not _picker_online(picker_id, p_store)
         or picker_assigned_at < now() - make_interval(secs => coalesce(_cfg('offer_accept_s')::int, 45)));

  for o in select id, order_no from orders where store_id = p_store and status = 'confirmed' and picker_id is null
           order by confirmed_at nulls last, placed_at for update skip locked loop
    select s.picker_id into pick
    from picker_shifts s
    where s.store_id = p_store and s.ended_at is null and _picker_online(s.picker_id, p_store)
      and _picker_open(s.picker_id) < maxn
    order by exists (select 1 from order_offers f where f.order_id = o.id and f.picker_id = s.picker_id and f.missed_at is not null),
             _picker_open(s.picker_id),
             (select max(picker_assigned_at) from orders where picker_id = s.picker_id) nulls first
    limit 1;
    exit when pick is null;
    update orders set picker_id = pick, picker_assigned_at = now() where id = o.id;
    perform _notify(pick, 'pick_assigned', 'New order to pick', o.order_no || ' is yours.', jsonb_build_object('order_id', o.id));
  end loop;
end $$;

-- Same as 20261020000063 apart from the order in hand and the server clock.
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
  select * into sh from picker_shifts where picker_id = uid and ended_at is null;
  select * into a from attendance_days where picker_id = uid and day = _ist_day();
  select * into o from orders where picker_id = uid and status in ('confirmed', 'picking') order by picker_assigned_at limit 1;
  return jsonb_build_object(
    'id', me.id, 'name', me.full_name, 'role', me.role, 'phone', me.phone, 'staff_code', me.staff_code,
    'store', (select jsonb_build_object('id', id, 'code', code, 'name', name) from stores where id = me.store_id),
    'state', case when sh.id is null then 'off' when sh.break_since is not null then 'break' else 'online' end,
    'shift', case when sh.id is not null then jsonb_build_object(
               'started_at', sh.started_at, 'online_s', sh.online_s, 'break_since', sh.break_since,
               'auto_breaks', sh.auto_breaks) end,
    'busy', _floor_busy(uid),
    'server_now', now(),
    'order', case when o.id is not null then jsonb_build_object(
               'id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_mode', o.delivery_mode,
               'offered_at', o.picker_assigned_at, 'accept_s', coalesce(_cfg('offer_accept_s')::int, 45),
               'pick_started_at', o.pick_started_at, 'pick_allowed_s', coalesce(o.pick_allowed_s, _pick_allowed(o.id)),
               'pieces', (select coalesce(sum(qty), 0) from order_items where order_id = o.id),
               'items', _store_items_json(o.id, o.store_id)) end,
    'today', jsonb_build_object('online_s', coalesce(a.online_s, 0), 'break_s', coalesce(a.break_s, 0),
                                'result', _attendance_result(coalesce(a.online_s, 0)), 'first_in', a.first_in),
    'rules', jsonb_build_object('full_s', round(coalesce(_cfg('shift_full_hours')::numeric, 9) * 3600),
                                'half_s', round(coalesce(_cfg('shift_half_hours')::numeric, 4.5) * 3600),
                                'auto_break_s', round(coalesce(_cfg('auto_break_minutes')::numeric, 5) * 60)));
end $$;


-- The app's quick refresh while online (every few seconds): keeps them reachable, hands out waiting orders and
-- expires missed offers, and returns floor_me with the order in hand.
create function public.floor_jobs() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _require(_picker_roles());
begin
  update profiles set last_active_at = now() where id = uid;
  perform _assign_pickers(my_store_id());
  return floor_me();
end $$;

-- Start picking the order on offer.
create function public.floor_start(p_order uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform picker_start(p_order);
  return floor_me();
end $$;

-- Every piece scanned: packed. Returns where it goes next and the app's state.
create function public.floor_pack(p_order uuid, p_scanned text[]) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare r jsonb := picker_pack(p_order, p_scanned); o orders;
begin
  select * into o from orders where id = p_order;
  return jsonb_build_object('order_no', r ->> 'order_no', 'delivery_mode', r ->> 'delivery_mode',
                            'on_time', o.pick_on_time, 'taken_s', extract(epoch from o.picked_at - o.pick_started_at)::int,
                            'allowed_s', o.pick_allowed_s, 'me', floor_me());
end $$;

-- The item isn't on this shelf: flag it and send the picker to its next shelf.
create function public.floor_not_on_shelf(p_order uuid, p_sku uuid, p_shelf text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform picker_not_on_shelf(p_order, p_sku, p_shelf);
  return floor_me();
end $$;

select public._apply_grants();
