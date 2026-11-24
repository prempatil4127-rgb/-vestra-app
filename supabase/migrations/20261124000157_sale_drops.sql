-- Sale drops: flash sales with a virtual queue (as in a Myntra sale).
-- Ops create a drop: a name, a start and an end, the stores it runs at (none = every store), SKUs with a drop price
-- and a number of units per store, a per-customer limit, how many shoppers to let in every 10 seconds (batch_size)
-- and how long each has to check out (window_s). Every unit is a token row, made when the drop is saved. A checkout
-- (place_order with p_drop, migration 158) claims tokens with FOR UPDATE SKIP LOCKED, so no more than the units are
-- ever sold at the drop price.
-- Shoppers join the queue (drop_join) and poll drop_status. Every 10 seconds (redispatch_all on Supabase, and any
-- drop_status call) the next batch is let in, never more shoppers at once than units left. An admitted shopper gets a
-- live event (topic 'drop', ref = the drop id) and has window_s seconds to check out; a window that runs out passes
-- the slot on. Pausing a drop stops both admissions and drop checkouts; resuming gives shoppers whose window was
-- running a full window again.
-- Tokens come back when their order is cancelled (unpaid online orders expire this way) or when pieces leave it (not
-- available, size change, return).
-- Drop tokens don't set stock aside: the order still reserves real stock, so a store should get no more units than it
-- has.

create table if not exists public.drops (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 1 and 80),
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  store_ids uuid[],  -- null: every store
  per_customer_limit int not null default 2 check (per_customer_limit between 1 and 10),
  batch_size int not null default 50 check (batch_size between 1 and 1000),
  window_s int not null default 120 check (window_s between 30 and 900),
  paused boolean not null default false,
  paused_at timestamptz,
  last_admit_at timestamptz,
  created_by uuid references public.profiles (id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (ends_at > starts_at)
);
alter table public.drops enable row level security;

create table if not exists public.drop_skus (
  drop_id uuid not null references public.drops (id) on delete cascade,
  sku_id uuid not null references public.skus (id),
  drop_price bigint not null check (drop_price > 0),
  units int not null check (units between 1 and 10000),  -- per store
  primary key (drop_id, sku_id)
);
alter table public.drop_skus enable row level security;

-- One row a unit a store. Free while order_id is null.
create table if not exists public.drop_tokens (
  id bigint generated always as identity primary key,
  drop_id uuid not null references public.drops (id) on delete cascade,
  sku_id uuid not null references public.skus (id),
  store_id uuid not null references public.stores (id),
  order_id uuid references public.orders (id) on delete set null,
  user_id uuid,
  claimed_at timestamptz
);
create index if not exists drop_tokens_free_idx on public.drop_tokens (drop_id, store_id, sku_id) where order_id is null;
create index if not exists drop_tokens_order_idx on public.drop_tokens (order_id) where order_id is not null;
create index if not exists drop_tokens_user_idx on public.drop_tokens (drop_id, user_id) where order_id is not null;
alter table public.drop_tokens enable row level security;

create sequence if not exists public.drop_queue_seq;
create table if not exists public.drop_queue (
  drop_id uuid not null references public.drops (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  seq bigint not null default nextval('public.drop_queue_seq'),
  status text not null default 'waiting' check (status in ('waiting', 'admitted', 'expired')),
  joined_at timestamptz not null default now(),
  admitted_at timestamptz,
  window_ends_at timestamptz,
  primary key (drop_id, user_id)
);
create index if not exists drop_queue_line_idx on public.drop_queue (drop_id, status, seq);
alter table public.drop_queue enable row level security;

create or replace function public._drop_state(d public.drops) returns text
language sql stable as $$
  select case when now() >= d.ends_at then 'ended' when now() < d.starts_at then 'upcoming'
              when d.paused then 'paused' else 'live' end
$$;

-- Lets the next batch in, at most every 10 seconds a drop: expires finished windows, then admits up to batch_size
-- waiting shoppers, never more than the units left minus admitted shoppers who haven't bought yet.
create or replace function public._drop_admit(p_drop uuid) returns int
language plpgsql security definer set search_path = public, extensions as $$
declare
  d drops;
  room int;
  users uuid[];
begin
  select * into d from drops
  where id = p_drop and not paused and now() >= starts_at and now() < ends_at
    and (last_admit_at is null or last_admit_at <= now() - interval '10 seconds')
  for update skip locked;
  if d.id is null then
    return 0;
  end if;
  update drop_queue set status = 'expired'
  where drop_id = d.id and status = 'admitted' and window_ends_at <= now();
  room := (select count(*) from drop_tokens where drop_id = d.id and order_id is null)
        - (select count(*) from drop_queue q where q.drop_id = d.id and q.status = 'admitted'
           and not exists (select 1 from drop_tokens t where t.drop_id = d.id and t.user_id = q.user_id
                           and t.order_id is not null));
  with picked as (
    update drop_queue q set status = 'admitted', admitted_at = now(),
                            window_ends_at = now() + make_interval(secs => d.window_s)
    where q.drop_id = d.id and q.user_id = any (array(
      select user_id from drop_queue where drop_id = d.id and status = 'waiting'
      order by seq limit greatest(least(d.batch_size, room), 0)))
    returning q.user_id)
  select array_agg(user_id) into users from picked;
  perform _live(users, 'drop', d.id);
  update drops set last_admit_at = now() where id = d.id;
  return coalesce(cardinality(users), 0);
end $$;

-- Every live drop, each on its own (one failing drop doesn't stop the others). Runs from redispatch_all.
create or replace function public._drops_tick() returns int
language plpgsql security definer set search_path = public, extensions as $$
declare r record; n int := 0;
begin
  for r in select id from drops where not paused and now() >= starts_at and now() < ends_at loop
    begin
      n := n + _drop_admit(r.id);
    exception when others then
      raise warning '_drops_tick: drop % failed: %', r.id, sqlerrm;
    end;
  end loop;
  return n;
end $$;

-- What ops see of a drop.
create or replace function public._drop_ops_json(p_drop uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'id', d.id, 'name', d.name, 'starts_at', d.starts_at, 'ends_at', d.ends_at, 'store_ids', d.store_ids,
    'per_customer_limit', d.per_customer_limit, 'batch_size', d.batch_size, 'window_s', d.window_s,
    'paused', d.paused, 'state', _drop_state(d),
    'waiting', (select count(*) from drop_queue where drop_id = d.id and status = 'waiting'),
    'admitted', (select count(*) from drop_queue where drop_id = d.id and status = 'admitted' and window_ends_at > now()),
    'items', (select coalesce(jsonb_agg(jsonb_build_object(
                'sku_id', ds.sku_id, 'title', p.title, 'size', s.size, 'colour', s.colour, 'price', s.price,
                'drop_price', ds.drop_price, 'units', ds.units,
                'sold', (select count(*) from drop_tokens t where t.drop_id = d.id and t.sku_id = ds.sku_id and t.order_id is not null),
                'left', (select count(*) from drop_tokens t where t.drop_id = d.id and t.sku_id = ds.sku_id and t.order_id is null))
                order by p.title, s.size), '[]')
              from drop_skus ds join skus s on s.id = ds.sku_id join products p on p.id = s.product_id
              where ds.drop_id = d.id))
  from drops d where d.id = p_drop
$$;

-- Creates (p_drop null) or edits a drop. p_items: [{sku_id, drop_price (paise), units (per store)}]. Units can be
-- raised or lowered at any time; units already bought are never taken back.
create or replace function public.ops_drop_save(p_name text, p_starts_at timestamptz, p_ends_at timestamptz,
                                                p_items jsonb, p_store_ids uuid[] default null, p_limit int default 2,
                                                p_batch_size int default 50, p_window_s int default 120,
                                                p_drop uuid default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _ops();
  d drops;
  stores_now uuid[];
begin
  if char_length(btrim(coalesce(p_name, ''))) not between 1 and 80 then
    perform _fail('BAD_DROP', 'Give the drop a name of up to 80 letters.');
  end if;
  if p_starts_at is null or p_ends_at is null or p_ends_at <= p_starts_at then
    perform _fail('BAD_DROP', 'The drop must end after it starts.');
  end if;
  if coalesce(p_limit, 0) not between 1 and 10 or coalesce(p_batch_size, 0) not between 1 and 1000
     or coalesce(p_window_s, 0) not between 30 and 900 then
    perform _fail('BAD_DROP', 'Use a limit of 1 to 10 a customer, 1 to 1000 shoppers a batch and a 30 to 900 second window.');
  end if;
  p_store_ids := nullif(p_store_ids, '{}');  -- no stores = every store
  if p_store_ids is not null and (exists (
       select 1 from unnest(p_store_ids) x(id) where not exists (select 1 from stores s where s.id = x.id and s.is_active))) then
    perform _fail('BAD_DROP', 'Pick stores that are open for business, or no store for every store.');
  end if;
  if jsonb_typeof(p_items) is distinct from 'array' or jsonb_array_length(p_items) not between 1 and 50
     or exists (select 1 from jsonb_to_recordset(p_items) as x(sku_id uuid, drop_price bigint, units int)
                left join skus s on s.id = x.sku_id and s.is_active
                where s.id is null or x.drop_price is null or x.drop_price not between 1 and s.price
                   or x.units is null or x.units not between 1 and 10000)
     or (select count(distinct x.sku_id) <> count(*) from jsonb_to_recordset(p_items) as x(sku_id uuid)) then
    perform _fail('BAD_DROP', 'Add 1 to 50 different sizes, each with a drop price up to its price and 1 to 10000 units a store.');
  end if;
  stores_now := coalesce(p_store_ids, array(select id from stores where is_active));
  if (select sum(x.units) from jsonb_to_recordset(p_items) as x(units int)) * cardinality(stores_now) > 200000 then
    perform _fail('BAD_DROP', 'That''s too many units for one drop (200000 at most across stores).');
  end if;

  if p_drop is null then
    insert into drops (name, starts_at, ends_at, store_ids, per_customer_limit, batch_size, window_s, created_by)
    values (btrim(p_name), p_starts_at, p_ends_at, p_store_ids, p_limit, p_batch_size, p_window_s, uid)
    returning * into d;
  else
    update drops set name = btrim(p_name), starts_at = p_starts_at, ends_at = p_ends_at, store_ids = p_store_ids,
                     per_customer_limit = p_limit, batch_size = p_batch_size, window_s = p_window_s, updated_at = now()
    where id = p_drop returning * into d;
    if d.id is null then
      perform _fail('DROP_NOT_FOUND', 'We couldn''t find that drop.');
    end if;
  end if;

  delete from drop_skus where drop_id = d.id
    and sku_id not in (select x.sku_id from jsonb_to_recordset(p_items) as x(sku_id uuid));
  insert into drop_skus (drop_id, sku_id, drop_price, units)
  select d.id, x.sku_id, x.drop_price, x.units from jsonb_to_recordset(p_items) as x(sku_id uuid, drop_price bigint, units int)
  on conflict (drop_id, sku_id) do update set drop_price = excluded.drop_price, units = excluded.units;

  -- Tokens to match: units for each SKU at each store; free ones over that go, bought ones stay.
  delete from drop_tokens where order_id is null and id = any (array(
    select f.id from (
      select t.id, row_number() over (partition by t.sku_id, t.store_id order by t.id desc) as rn,
             h.n - coalesce(ds.units, 0) as extra
      from drop_tokens t
      join (select sku_id, store_id, count(*) as n from drop_tokens where drop_id = d.id group by 1, 2) h
        on h.sku_id = t.sku_id and h.store_id = t.store_id
      left join drop_skus ds on ds.drop_id = d.id and ds.sku_id = t.sku_id and t.store_id = any (stores_now)
      where t.drop_id = d.id and t.order_id is null) f
    where f.rn <= f.extra));
  insert into drop_tokens (drop_id, sku_id, store_id)
  select d.id, ds.sku_id, st.id
  from drop_skus ds cross join unnest(stores_now) st(id)
  left join (select sku_id, store_id, count(*)::int as n from drop_tokens where drop_id = d.id group by 1, 2) h
    on h.sku_id = ds.sku_id and h.store_id = st.id
  cross join generate_series(1, ds.units - coalesce(h.n, 0))
  where ds.drop_id = d.id;

  return _drop_ops_json(d.id);
end $$;

-- The circuit breaker: a paused drop lets nobody in and sells nothing until it's resumed.
create or replace function public.ops_drop_pause(p_drop uuid, p_paused boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare d drops;
begin
  perform _ops();
  select * into d from drops where id = p_drop for update;
  if d.id is null then
    perform _fail('DROP_NOT_FOUND', 'We couldn''t find that drop.');
  end if;
  if coalesce(p_paused, true) and not d.paused then
    update drops set paused = true, paused_at = now(), updated_at = now() where id = d.id;
  elsif not coalesce(p_paused, true) and d.paused then
    -- Shoppers whose turn was running when the drop paused get a full window again.
    update drop_queue set window_ends_at = now() + make_interval(secs => d.window_s)
    where drop_id = d.id and status = 'admitted' and window_ends_at > d.paused_at;
    update drops set paused = false, paused_at = null, last_admit_at = null, updated_at = now() where id = d.id;
  end if;
  return _drop_ops_json(d.id);
end $$;

create or replace function public.ops_drops() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(_drop_ops_json(id) order by starts_at desc), '[]')
          from (select id, starts_at from drops order by starts_at desc limit 50) d);
end $$;

-- For the storefront: drops at the shopper's store (or every store) that haven't ended. Prices and units left at the
-- shopper's store (every store when we don't know theirs); no queue or ops data.
create or replace function public.drops_live() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  with home as (select _home_store(_uid()) as store)
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', d.id, 'name', d.name, 'starts_at', d.starts_at, 'ends_at', d.ends_at, 'state', _drop_state(d),
    'per_customer_limit', d.per_customer_limit,
    'units_left', (select count(*) from drop_tokens t where t.drop_id = d.id and t.order_id is null
                   and (h.store is null or t.store_id = h.store)),
    'items', (select coalesce(jsonb_agg(jsonb_build_object(
                'sku_id', s.id, 'product_id', p.id, 'title', p.title, 'brand', b.name, 'size', s.size,
                'colour', s.colour, 'colour_hex', s.colour_hex, 'price', s.price, 'mrp', s.mrp,
                'drop_price', ds.drop_price,
                'image', (select i.file_path from product_images i where i.product_id = p.id order by i.sort limit 1),
                'units_left', (select count(*) from drop_tokens t where t.drop_id = d.id and t.sku_id = s.id
                               and t.order_id is null and (h.store is null or t.store_id = h.store)))
                order by p.title, s.size), '[]')
              from drop_skus ds join skus s on s.id = ds.sku_id join products p on p.id = s.product_id
              join brands b on b.id = p.brand_id
              where ds.drop_id = d.id))
    order by d.starts_at), '[]')
  from drops d cross join home h
  where d.ends_at > now() and (d.store_ids is null or h.store = any (d.store_ids))
$$;

-- The caller's own place in a drop's queue (nobody else's), after letting the next batch in if it's due.
create or replace function public.drop_status(p_drop uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  d drops;
  q drop_queue;
  store uuid := _home_store(uid);
  pos int;
  turn boolean;
begin
  select * into d from drops where id = p_drop;
  if d.id is null then
    perform _fail('DROP_NOT_FOUND', 'We couldn''t find that sale.');
  end if;
  perform _drop_admit(d.id);
  select * into q from drop_queue where drop_id = d.id and user_id = uid;
  turn := q.status = 'admitted' and q.window_ends_at > now();
  if q.status = 'waiting' then
    -- Roughly: places since the front of the line (one index lookup, not a count of the whole queue).
    pos := q.seq - (select min(seq) from drop_queue where drop_id = d.id and status = 'waiting') + 1;
  end if;
  return jsonb_build_object(
    'drop_id', d.id, 'state', _drop_state(d),
    'status', case when q.user_id is null then 'not_joined' when q.status = 'waiting' then 'waiting'
                   when turn then 'admitted' else 'window_over' end,
    'position', pos, 'eta_s', ceil(pos::numeric / d.batch_size)::int * 10,
    'admitted', coalesce(turn, false), 'window_ends_at', case when turn then q.window_ends_at end,
    'units_left', (select count(*) from drop_tokens t where t.drop_id = d.id and t.order_id is null
                   and (store is null or t.store_id = store)),
    'bought', (select count(*) from drop_tokens t where t.drop_id = d.id and t.user_id = uid and t.order_id is not null),
    'limit', d.per_customer_limit);
end $$;

-- Joins the queue (again at the back after a window ran out). Joining twice keeps your place.
create or replace function public.drop_join(p_drop uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['customer']::user_role[]);
  d drops;
  store uuid := _home_store(uid);
begin
  select * into d from drops where id = p_drop;
  if d.id is null then
    perform _fail('DROP_NOT_FOUND', 'We couldn''t find that sale.');
  end if;
  if now() < d.starts_at then
    perform _fail('DROP_NOT_STARTED', 'This sale hasn''t started yet.');
  end if;
  if now() >= d.ends_at then
    perform _fail('DROP_OVER', 'This sale has ended.');
  end if;
  if store is null then
    perform _fail('NOT_SERVICEABLE', 'Add an address we deliver to first.');
  end if;
  if d.store_ids is not null and not (store = any (d.store_ids)) then
    perform _fail('DROP_NOT_HERE', 'This sale isn''t on at your store.');
  end if;
  if (select count(*) from drop_tokens where drop_id = d.id and user_id = uid and order_id is not null)
     >= d.per_customer_limit then
    perform _fail('DROP_LIMIT', format('You''ve bought the most this sale allows (%s).', d.per_customer_limit));
  end if;
  if not exists (select 1 from drop_tokens where drop_id = d.id and store_id = store and order_id is null) then
    perform _fail('DROP_SOLD_OUT', 'This sale has sold out.');
  end if;
  insert into drop_queue (drop_id, user_id) values (d.id, uid)
  on conflict (drop_id, user_id) do update
    set seq = nextval('public.drop_queue_seq'), status = 'waiting', joined_at = now(), admitted_at = null,
        window_ends_at = null
    where drop_queue.status = 'expired' or (drop_queue.status = 'admitted' and drop_queue.window_ends_at <= now());
  return drop_status(d.id);
end $$;

-- Tokens come back when their order is cancelled, or when pieces leave the order (not available, size change, return).
create or replace function public._drop_tokens_back() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare keep int := 0;
begin
  if tg_table_name = 'orders' then
    update drop_tokens set order_id = null, user_id = null, claimed_at = null where order_id = new.id;
    return null;
  end if;
  if tg_op = 'UPDATE' then
    if new.sku_id = old.sku_id then
      keep := new.qty - new.returned_qty;
    end if;
  end if;
  update drop_tokens set order_id = null, user_id = null, claimed_at = null
  where id = any (array(select id from drop_tokens where order_id = old.order_id and sku_id = old.sku_id
                        order by id offset keep));
  return null;
end $$;
drop trigger if exists orders_drop_tokens on public.orders;
create trigger orders_drop_tokens after update of status on public.orders
for each row when (new.status = 'cancelled' and old.status is distinct from 'cancelled')
execute function public._drop_tokens_back();
drop trigger if exists order_items_drop_tokens on public.order_items;
create trigger order_items_drop_tokens after update of qty, returned_qty, sku_id or delete on public.order_items
for each row execute function public._drop_tokens_back();

-- 20261124000156_bag_hold.sql, plus letting the next drop batches in (its own guard: it can never stop dispatch).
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
  begin
    perform _drops_tick();
  exception when others then
    raise warning 'redispatch_all: drops failed: %', sqlerrm;
  end;
  perform _redispatch(null);
end $$;

select public._apply_grants();
