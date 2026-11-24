-- Bag hold: the pieces in a customer's saved bag are held at their store for bag_hold_min minutes (default 10, 0 = off),
-- so the last piece isn't sold to someone else while they decide. A hold is counted in inventory.reserved, so every
-- place that works out stock (catalog, search, quotes, the reservation in place_order) already leaves held pieces out
-- for other shoppers. The holder's own quote and order count their hold back in (migration 158), and their order turns
-- the hold into the order's reservation.
-- A hold ends when it expires (redispatch_all), when the piece leaves the bag (save_bag), on order (place_order), on
-- sign-out (release_bag_hold) and when the account is deleted (its saved bag is deleted). Caps: 5 a size (as the bag),
-- 20 pieces a customer, first pieces in the bag first. Customers only. A hold keeps the time it started: saving the bag
-- again doesn't extend it, and once a hold on a size ends that size isn't held again for bag_hold_min (no endless
-- renewing).
-- Holds never block the store: a stock change that would leave reserved above on_hand gives up holds first, and a
-- shelf count only has to cover open orders.

insert into app_config (key, value, is_public) values ('bag_hold_min', '10', true) on conflict (key) do nothing;

create table if not exists public.bag_holds (
  user_id uuid not null,  -- no foreign key: a hold must always leave through a path that gives its pieces back
  store_id uuid not null references public.stores (id),
  sku_id uuid not null references public.skus (id),
  qty int not null check (qty between 1 and 5),
  expires_at timestamptz not null,
  primary key (user_id, store_id, sku_id)
);
create index if not exists bag_holds_stock_idx on public.bag_holds (store_id, sku_id);
create index if not exists bag_holds_expires_idx on public.bag_holds (expires_at);
alter table public.bag_holds enable row level security;

-- The store of the customer's default (else latest) address that we deliver to, or null.
create or replace function public._home_store(p_user uuid) returns uuid
language sql stable security definer set search_path = public, extensions as $$
  select z.store_id from addresses a cross join lateral (select * from _zone_at(a.location)) z
  where a.user_id = p_user and z.store_id is not null
  order by a.is_default desc, a.updated_at desc limit 1
$$;

-- When a customer's hold on a size last ended (any way: expiry, out of the bag, order, sign-out). save_bag doesn't
-- hold that size again for bag_hold_min after it. Rows older than an hour are purged (bag_hold_min is at most 30).
create table if not exists public.bag_hold_ends (
  user_id uuid not null,
  sku_id uuid not null,
  ended_at timestamptz not null,
  primary key (user_id, sku_id)
);
alter table public.bag_hold_ends enable row level security;

create or replace function public._bag_hold_ended() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  insert into bag_hold_ends (user_id, sku_id, ended_at) values (old.user_id, old.sku_id, now())
  on conflict (user_id, sku_id) do update set ended_at = excluded.ended_at;
  return null;
end $$;
drop trigger if exists bag_holds_ended on public.bag_holds;
create trigger bag_holds_ended after delete on public.bag_holds
for each row execute function public._bag_hold_ended();

-- Gives back every piece the customer holds, in (store, sku) order like every other stock writer.
create or replace function public._bag_hold_release(p_user uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare h record;
begin
  for h in select store_id, sku_id, qty from bag_holds where user_id = p_user
           order by store_id, sku_id for update loop
    delete from bag_holds where user_id = p_user and store_id = h.store_id and sku_id = h.sku_id;
    update inventory set reserved = reserved - h.qty where store_id = h.store_id and sku_id = h.sku_id;
  end loop;
end $$;

-- Gives back expired holds, or all of them once ops set bag_hold_min to 0. Runs from redispatch_all. Holds a
-- save_bag is working on are skipped (it settles them itself).
create or replace function public._bag_holds_expire() returns int
language plpgsql security definer set search_path = public, extensions as $$
declare
  h record;
  n int := 0;
  off boolean := coalesce(_cfg('bag_hold_min')::int, 10) <= 0;
begin
  for h in select user_id, store_id, sku_id, qty from bag_holds where off or expires_at <= now()
           order by store_id, sku_id for update skip locked loop
    delete from bag_holds where user_id = h.user_id and store_id = h.store_id and sku_id = h.sku_id;
    update inventory set reserved = reserved - h.qty where store_id = h.store_id and sku_id = h.sku_id;
    n := n + 1;
  end loop;
  delete from bag_hold_ends where ended_at < now() - interval '1 hour';
  return n;
end $$;

-- 20261024000099_account_filters_bag.sql, plus the hold. Same arguments and result, so older apps keep working.
create or replace function public.save_bag(p_items jsonb) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  mins int := coalesce(_cfg('bag_hold_min')::int, 10);
  store uuid;
  r record;
  amt int;
begin
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) > 30 or exists (
       select 1 from jsonb_to_recordset(p_items) as x(sku_id uuid, qty int) where x.sku_id is null or x.qty not between 1 and 5) then
    perform _fail('BAD_BAG', 'Your bag couldn''t be saved.');
  end if;
  -- Also locks this customer's row, so two saves of one bag run one after the other.
  insert into saved_bags (user_id, items, updated_at) values (uid, p_items, now())
  on conflict (user_id) do update set items = excluded.items, updated_at = now();

  if mins > 0 and exists (select 1 from profiles where id = uid and role = 'customer') then
    store := _home_store(uid);
  end if;
  perform 1 from bag_holds where user_id = uid for update;
  -- Each held or wanted piece, changed by the difference only (a release and a re-hold would ping "back in stock").
  -- An expired hold goes, and a size whose hold ended lately isn't held again yet. Unchanged holds aren't touched;
  -- inventory rows are locked in (store, sku) order, as place_order does.
  for r in
    with bag as (
      select x.sku_id, least(sum(x.qty), 5)::int as qty, min(x.n) as n
      from rows from (jsonb_to_recordset(p_items) as (sku_id uuid, qty int)) with ordinality as x(sku_id, qty, n)
      where store is not null
      group by x.sku_id),
    want as (
      select sku_id, least(qty, greatest(20 - coalesce(sum(qty) over (order by n rows between unbounded preceding
                                                                                and 1 preceding), 0), 0))::int as qty
      from bag),
    had as (select store_id, sku_id, qty, expires_at from bag_holds where user_id = uid)
    select coalesce(h.store_id, store) as store_id, coalesce(h.sku_id, w.sku_id) as sku_id,
           case when h.expires_at <= now() then 0
                when h.sku_id is null and e.ended_at > now() - make_interval(mins => mins) then 0
                else coalesce(w.qty, 0) end as want,
           coalesce(h.qty, 0) as had, h.expires_at
    from want w full join had h on h.store_id = store and h.sku_id = w.sku_id
    left join bag_hold_ends e on e.user_id = uid and e.sku_id = coalesce(h.sku_id, w.sku_id)
    order by 1, 2
  loop
    continue when r.want = r.had;
    select least(r.want, on_hand - reserved + r.had) into amt
    from inventory where store_id = r.store_id and sku_id = r.sku_id for update;
    amt := greatest(coalesce(amt, 0), 0);
    if amt <> r.had then
      update inventory set reserved = reserved + amt - r.had where store_id = r.store_id and sku_id = r.sku_id;
    end if;
    if amt = 0 then
      delete from bag_holds where user_id = uid and store_id = r.store_id and sku_id = r.sku_id;
    else
      insert into bag_holds (user_id, store_id, sku_id, qty, expires_at)
      values (uid, r.store_id, r.sku_id, amt,
              case when r.had > 0 then r.expires_at else now() + make_interval(mins => mins) end)
      on conflict (user_id, store_id, sku_id) do update set qty = excluded.qty, expires_at = excluded.expires_at;
    end if;
  end loop;
end $$;

-- For the customer app's sign-out: the bag stays saved, its pieces go back on sale.
create or replace function public.release_bag_hold() returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _bag_hold_release(_uid());
end $$;

-- delete_my_account deletes the saved bag: give its pieces back.
create or replace function public._saved_bag_gone() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _bag_hold_release(old.user_id);
  return null;
end $$;
drop trigger if exists saved_bags_release on public.saved_bags;
create trigger saved_bags_release after delete on public.saved_bags
for each row execute function public._saved_bag_gone();

-- Holds give way to stock changes: when a write would leave reserved above on_hand (a damage write-off, a variance),
-- the holds on that piece shrink, oldest first, instead of the write failing.
create or replace function public._inventory_shed_holds() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare h record; take int;
begin
  for h in select user_id, qty from bag_holds where store_id = new.store_id and sku_id = new.sku_id
           order by expires_at for update skip locked loop  -- skip: save_bag locks holds before stock
    exit when new.reserved <= new.on_hand;
    take := least(h.qty, new.reserved - new.on_hand);
    if take = h.qty then
      delete from bag_holds where user_id = h.user_id and store_id = new.store_id and sku_id = new.sku_id;
    else
      update bag_holds set qty = qty - take where user_id = h.user_id and store_id = new.store_id and sku_id = new.sku_id;
    end if;
    new.reserved := new.reserved - take;
  end loop;
  return new;
end $$;
drop trigger if exists inventory_shed_holds on public.inventory;
create trigger inventory_shed_holds before update of on_hand, reserved on public.inventory
for each row when (new.reserved > new.on_hand) execute function public._inventory_shed_holds();

-- 20261008000004_fulfilment.sql, plus: held bag pieces don't block a count (the count only has to cover open orders;
-- the trigger above gives up holds that no longer fit).
create or replace function public.store_count(p_sku uuid, p_counted int) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['store_manager']::user_role[]);
  sid uuid := my_store_id();
  v inventory;
  held int;
begin
  select * into v from inventory where store_id = sid and sku_id = p_sku for update;
  if v.sku_id is null then
    insert into inventory (store_id, sku_id) values (sid, p_sku) returning * into v;
  end if;
  if p_counted is null or p_counted < 0 then
    perform _fail('BAD_QTY', 'Enter the number you counted.');
  end if;
  held := _held(sid, p_sku);
  if p_counted < v.reserved - held then
    perform _fail('COUNT_BELOW_RESERVED', format('%s of these are held for open orders. Finish those first.', v.reserved - held));
  end if;
  if p_counted <> v.on_hand then
    update inventory set on_hand = p_counted where store_id = sid and sku_id = p_sku;
    insert into inventory_movements (store_id, sku_id, change, reason, by_user)
    values (sid, p_sku, p_counted - v.on_hand, 'adjust', uid);
  end if;
  return jsonb_build_object('on_hand', p_counted, 'change', p_counted - v.on_hand);
end $$;

-- Store stock flows count held bag pieces as free, as store_count does: an approval may take stock that is only held
-- (the shed trigger then shrinks the holds). Each function is otherwise exactly its latest version.

-- Held pieces of a size at a store.
create or replace function public._held(p_store uuid, p_sku uuid) returns int
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(sum(qty), 0)::int from bag_holds where store_id = p_store and sku_id = p_sku
$$;

-- 20261020000059_central_variance.sql, with held pieces not counted as reserved.
create or replace function public._count_decide(p_task uuid, p_action text, p_note text, p_uid uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := p_uid;
  t count_tasks;
  why text := nullif(btrim(p_note), '');
  x record;
begin
  select * into t from count_tasks where id = p_task for update;
  if t.status <> 'review' then
    perform _fail('COUNT_CLOSED', 'This count isn''t waiting for approval.');
  end if;
  if p_action is null or p_action not in ('approve', 'decline', 'count_again') then
    perform _fail('BAD_ACTION', 'Approve, decline or count again.');
  end if;
  if p_action = 'decline' and why is null then
    perform _fail('NOTE_NEEDED', 'Say why you''re declining it.');
  end if;

  if p_action = 'count_again' then
    update count_lines set recount_qty = null, recount_expected = null where task_id = t.id;
    update count_tasks set status = 'recount', recount_by = null, recount_at = null where id = t.id;
  elsif p_action = 'decline' then
    update count_tasks set decided_by = uid where id = t.id;
    perform _count_finish(t.id, 'declined');
  else
    perform set_config('vestra.stock_from', 'count', true);
    for x in select c.sku_id, c.recount_qty - c.recount_expected as d,
                    coalesce((select qty from shelf_stock where location_id = t.location_id and sku_id = c.sku_id), 0) as here,
                    v.on_hand, v.reserved - _held(t.store_id, c.sku_id) as reserved
             from count_lines c left join inventory v on v.store_id = t.store_id and v.sku_id = c.sku_id
             where c.task_id = t.id and c.recount_qty <> c.recount_expected loop
      if x.here + x.d < 0 then
        perform _fail('SHELF_CHANGED', 'Stock on this shelf changed since the recount. Count it again.');
      end if;
      if coalesce(x.on_hand, 0) + x.d < coalesce(x.reserved, 0) then
        perform _fail('RESERVED_STOCK', 'Orders are waiting for some of these pieces. Pack or cancel them first, then approve.');
      end if;
      update inventory set on_hand = on_hand + x.d where store_id = t.store_id and sku_id = x.sku_id;
      if not found then
        insert into inventory (store_id, sku_id, on_hand) values (t.store_id, x.sku_id, x.d);
      end if;
      perform _loc_move(t.store_id, x.sku_id, case when x.d < 0 then t.location_id end,
                        case when x.d > 0 then t.location_id end, abs(x.d), 'count', t.id);
      insert into inventory_movements (store_id, sku_id, change, reason, ref_id, by_user)
      values (t.store_id, x.sku_id, x.d, 'adjust', t.id, uid);
    end loop;
    perform set_config('vestra.stock_from', '', true);
    update count_tasks set decided_by = uid where id = t.id;
    perform _count_finish(t.id, 'approved');
  end if;

  if why is not null then
    update variances set note = why where count_task_id = t.id and p_action <> 'count_again';
    update variance_events set note = why
    where id = (select max(e.id) from variance_events e join variances v on v.id = e.variance_id where v.count_task_id = t.id);
  end if;
end $$;

-- 20261024000078_excess_approval.sql, with held pieces not counted as reserved.
create or replace function public._variance_decide(p_variance uuid, p_action text, p_note text, p_person uuid, p_amount bigint,
                                        p_uid uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := p_uid;
  v variances;
  why text := nullif(btrim(p_note), '');
  x record;
begin
  select * into v from variances where id = p_variance for update;
  if v.id is null then
    perform _fail('VARIANCE_NOT_FOUND', 'Unknown variance.');
  end if;
  if v.source = 'cycle_count' then
    perform _count_decide(v.count_task_id, p_action, p_note, uid);
    return;
  end if;
  if v.source = 'missing_at_pick' then
    perform _fail('SETTLED_BY_COUNT', 'The shelf''s next count settles this.');
  end if;
  if v.status <> 'pending' then
    perform _fail('VARIANCE_CLOSED', 'This variance has been decided.');
  end if;
  if p_action is null or p_action not in ('approve', 'decline') then
    perform _fail('BAD_ACTION', 'Approve or decline.');
  end if;

  if p_action = 'decline' then
    if why is null then
      perform _fail('NOTE_NEEDED', 'Say why you''re declining it.');
    end if;
    update variances set status = 'declined', decided_by = uid, decided_at = now(), note = why where id = v.id;
    insert into variance_events (variance_id, kind, by_user, note) values (v.id, 'declined', uid, why);
    return;
  end if;

  if p_person is not null then
    perform _fail('RAISE_A_CASE', 'Approve it first, then raise a damage case with photos.');
  end if;

  perform set_config('vestra.stock_from', 'count', true);
  for x in select l.sku_id, -l.change as qty, i.on_hand, i.reserved - _held(v.store_id, l.sku_id) as reserved
           from variance_lines l left join inventory i on i.store_id = v.store_id and i.sku_id = l.sku_id
           where l.variance_id = v.id and l.change < 0 loop
    if coalesce(x.on_hand, 0) - x.qty < coalesce(x.reserved, 0) then
      perform _fail('RESERVED_STOCK', 'Orders are waiting for some of these pieces. Pack or cancel them first, then approve.');
    end if;
    update inventory set on_hand = on_hand - x.qty where store_id = v.store_id and sku_id = x.sku_id;
    perform _loc_move(v.store_id, x.sku_id, v.location_id, null, x.qty, 'damage', v.id);
    insert into inventory_movements (store_id, sku_id, change, reason, ref_id, by_user)
    values (v.store_id, x.sku_id, -x.qty, 'damage', v.id, uid);
  end loop;
  -- Extra pieces found on a shelf: approving adds them to stock there.
  for x in select l.sku_id, l.change as qty from variance_lines l where l.variance_id = v.id and l.change > 0 loop
    insert into inventory (store_id, sku_id, on_hand) values (v.store_id, x.sku_id, x.qty)
    on conflict (store_id, sku_id) do update set on_hand = inventory.on_hand + x.qty;
    perform _loc_move(v.store_id, x.sku_id, null, v.location_id, x.qty, 'excess', v.id);
    insert into inventory_movements (store_id, sku_id, change, reason, ref_id, by_user)
    values (v.store_id, x.sku_id, x.qty, 'adjust', v.id, uid);
  end loop;
  perform set_config('vestra.stock_from', '', true);

  update variances set status = 'approved', decided_by = uid, decided_at = now(), note = coalesce(why, note) where id = v.id;
  insert into variance_events (variance_id, kind, by_user, note) values (v.id, 'approved', uid, why);
  return;
end $$;

-- 20261020000062_store_tickets.sql, with held pieces not counted as reserved.
create or replace function public.ops_variance_reverse(p_variance uuid, p_note text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _ops();
  why text := nullif(btrim(p_note), '');
  v variances;
  x record;
  d uuid;
begin
  select * into v from variances where id = p_variance for update;
  if v.id is null then
    perform _fail('VARIANCE_NOT_FOUND', 'Unknown variance.');
  end if;
  if v.status <> 'approved' or v.source not in ('cycle_count', 'shelf_damage', 'picker_damage', 'rider_damage') then
    perform _fail('CANT_REVERSE', 'Only an approved count or damage can be reversed.');
  end if;
  if why is null then
    perform _fail('NOTE_NEEDED', 'Say why you''re reversing it.');
  end if;

  perform set_config('vestra.stock_from', 'count', true);
  for x in select l.sku_id, -l.change as d, i.on_hand, i.reserved - _held(v.store_id, l.sku_id) as reserved
           from variance_lines l left join inventory i on i.store_id = v.store_id and i.sku_id = l.sku_id
           where l.variance_id = v.id and l.change <> 0 loop
    if coalesce(x.on_hand, 0) + x.d < coalesce(x.reserved, 0) then
      perform _fail('RESERVED_STOCK', 'Orders are waiting for some of these pieces. Pack or cancel them first, then reverse.');
    end if;
    update inventory set on_hand = on_hand + x.d where store_id = v.store_id and sku_id = x.sku_id;
    perform _loc_move(v.store_id, x.sku_id, case when x.d < 0 then v.location_id end,
                      case when x.d > 0 then v.location_id end, abs(x.d), 'reverse', v.id);
    insert into inventory_movements (store_id, sku_id, change, reason, ref_id, by_user)
    values (v.store_id, x.sku_id, x.d, case when v.source = 'cycle_count' then 'adjust' else 'damage' end::movement_reason, v.id, uid);
  end loop;
  perform set_config('vestra.stock_from', '', true);

  update variances set status = 'reversed' where id = v.id;
  insert into variance_events (variance_id, kind, by_user, note) values (v.id, 'reversed', uid, why);
  for d in select id from store_tickets where variance_id = v.id and status in ('open', 'approved') loop
    perform _store_ticket_close(d, uid, 'Variance reversed');
  end loop;
  return _variance_json(v.id);
end $$;
-- 20261124000151_rider_rescue.sql, plus giving back expired bag holds (its own guard: it can never stop dispatch).
create or replace function public.redispatch_all() returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  begin
    perform _rider_rescue();
  exception when others then
    raise warning 'redispatch_all: rescue failed: %', sqlerrm;
  end;
  begin
    perform _bag_holds_expire();
  exception when others then
    raise warning 'redispatch_all: bag holds failed: %', sqlerrm;
  end;
  perform _redispatch(null);
end $$;

-- 20261124000155_rider_settings.sql, plus bag_hold_min (whole minutes, 0 = off, up to 30).
create or replace function public.ops_set_config(p_key text, p_value jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  other date;
begin
  perform _ops();
  if p_key = 'staff_invites' then
    perform _fail('NOT_ALLOWED', 'Use Users & roles to invite staff.');
  end if;
  if p_key in ('search_hints', 'popular_searches') and not (
       jsonb_typeof(p_value) = 'array'
       and jsonb_array_length(p_value) between 1 and 20
       and not exists (select 1 from jsonb_array_elements(p_value) w
                       where jsonb_typeof(w) <> 'string' or length(btrim(w #>> '{}')) not between 1 and 30)) then
    perform _fail('BAD_WORDS', 'Use 1 to 20 words or short phrases, each up to 30 letters.');
  end if;
  if p_key = 'surge_enabled' and jsonb_typeof(p_value) <> 'boolean' then
    perform _fail('BAD_SETTING', 'Use true or false.');
  end if;
  if p_key = 'surge_fee' and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 0 and 10000
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SURGE_FEE', 'The surge fee is in paise: a whole number from 0 to 10000 (₹0 to ₹100).');
  end if;
  if p_key in ('cash_limit', 'cash_limit_new', 'cash_new_rider_deliveries') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 0 and 10000000
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SETTING', 'Use a whole number (limits are in paise: 50000 = ₹500).');
  end if;
  if p_key = 'rider_cycle_min' and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 5 and 120
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SETTING', 'Use a whole number of minutes from 5 to 120.');
  end if;
  if p_key in ('batch_max_orders', 'restock_cover_days', 'substitute_wait_s') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'substitute_wait_s' then 30 else 1 end
                                           and case p_key when 'batch_max_orders' then 5 when 'restock_cover_days' then 60
                                                          else 900 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: orders per trip 1 to 5 (1 turns batching off), cover days 1 to 60, '
                                 'substitute wait 30 to 900 seconds.');
  end if;
  if p_key in ('batch_max_drop_km', 'batch_kmph') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between case p_key when 'batch_kmph' then 5 else 0.1 end
                                           and case p_key when 'batch_kmph' then 60 else 10 end) then
    perform _fail('BAD_SETTING', 'Use a number: drop distance 0.1 to 10 km, speed 5 to 60 km/h.');
  end if;
  if p_key in ('rider_silent_s', 'near_push_m') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
       and (p_value #>> '{}')::numeric between case p_key when 'rider_silent_s' then 120 else 100 end
                                           and case p_key when 'rider_silent_s' then 900 else 3000 end) then
    perform _fail('BAD_SETTING', 'Use a whole number: silent rider 120 to 900 seconds, near distance 100 to 3000 metres.');
  end if;
  if p_key = 'bag_hold_min' and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 0 and 30
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SETTING', 'Use a whole number of minutes from 0 (off) to 30.');
  end if;
  if p_key in ('rejection_limit', 'rejection_fee') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 0 and case p_key when 'rejection_limit' then 50 else 100000 end
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SETTING', 'Use a whole number: skips 0 to 50, fee in paise 0 to 100000 (1000 = ₹10).');
  end if;
  if p_key = 'store_theme' and p_value not in ('"diwali"'::jsonb, '"default"'::jsonb) then
    perform _fail('BAD_SETTING', 'Use "diwali" or "default".');
  end if;
  if p_key in ('store_theme_from', 'store_theme_to') then
    p_value := coalesce(p_value, 'null'); -- clearing a date arrives as SQL null: store it as "no date"
  end if;
  if p_key in ('store_theme_from', 'store_theme_to') and jsonb_typeof(p_value) <> 'null' then
    if jsonb_typeof(p_value) <> 'string' or (p_value #>> '{}') !~ '^\d{4}-\d{2}-\d{2}$' then
      perform _fail('BAD_DATE', 'Use a date like "2026-10-20", or null for no date.');
    end if;
    begin
      perform (p_value #>> '{}')::date;
    exception when others then
      perform _fail('BAD_DATE', 'That date doesn''t exist.');
    end;
    select (value #>> '{}')::date into other from app_config
    where key = case p_key when 'store_theme_from' then 'store_theme_to' else 'store_theme_from' end;
    if other is not null and (case p_key when 'store_theme_from' then (p_value #>> '{}')::date > other
                                          else (p_value #>> '{}')::date < other end) then
      perform _fail('BAD_DATE', 'The end date can''t be before the start date.');
    end if;
  end if;
  update app_config set value = p_value where key = p_key;
  if not found then
    perform _fail('UNKNOWN_SETTING', 'Unknown setting.');
  end if;
  return ops_config();
end $$;

select public._apply_grants();
