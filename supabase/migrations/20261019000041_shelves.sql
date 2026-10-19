-- Store Console phase 2: shelves and stock by shelf.
--
-- Every store has shelves (codes like A-03-2) and two system locations: RECEIVING (in the store, not on a shelf yet)
-- and PACKED (in bags waiting for a rider). The pieces across all of a store's locations always add up to its stock
-- (inventory.on_hand): a trigger moves pieces between locations whenever stock changes anywhere (receiving, returns,
-- counts, dispatch), so every existing flow keeps the totals right. Packing moves the order's pieces from shelves to
-- PACKED; a rider pickup takes them from PACKED; a packed order that is cancelled goes back to RECEIVING.
-- inventory.bin_code stays the item's pick face (the shelf to pick from first).

create table public.store_locations (
  id uuid primary key default gen_random_uuid(),
  store_id uuid not null references public.stores (id),
  code text not null check (code ~ '^[A-Z0-9-]{1,12}$'),
  kind text not null default 'shelf' check (kind in ('shelf', 'receiving', 'packed')),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  unique (store_id, code)
);
create unique index store_locations_one_system on public.store_locations (store_id, kind) where kind <> 'shelf';
alter table public.store_locations enable row level security;

create table public.shelf_stock (
  location_id uuid not null references public.store_locations (id),
  sku_id uuid not null references public.skus (id),
  qty int not null default 0 check (qty >= 0),
  flagged_at timestamptz,  -- a picker found it missing here; cleared by a count (phase 3) or a put-away
  flagged_by uuid references public.profiles (id),
  updated_at timestamptz not null default now(),
  primary key (location_id, sku_id)
);
create index shelf_stock_sku_idx on public.shelf_stock (sku_id);
alter table public.shelf_stock enable row level security;

create table public.location_moves (
  id uuid primary key default gen_random_uuid(),
  store_id uuid not null references public.stores (id),
  sku_id uuid not null references public.skus (id),
  from_location uuid references public.store_locations (id),
  to_location uuid references public.store_locations (id),
  qty int not null check (qty > 0),
  reason text not null,
  ref_id uuid,
  by_user uuid references public.profiles (id),
  created_at timestamptz not null default now()
);
create index location_moves_store_idx on public.location_moves (store_id, created_at desc);
alter table public.location_moves enable row level security;

-- A store's RECEIVING or PACKED location, made the first time it's needed.
create function public._sys_loc(p_store uuid, p_kind text) returns uuid
language plpgsql security definer set search_path = public, extensions as $$
declare lid uuid;
begin
  select id into lid from store_locations where store_id = p_store and kind = p_kind;
  if lid is null then
    insert into store_locations (store_id, code, kind) values (p_store, upper(p_kind), p_kind)
    on conflict (store_id, code) do update set kind = excluded.kind returning id into lid;
  end if;
  return lid;
end $$;

create function public._shelf_id(p_store uuid, p_code text) returns uuid
language sql stable security definer set search_path = public, extensions as $$
  select id from store_locations where store_id = p_store and code = upper(btrim(coalesce(p_code, ''))) and is_active
$$;

-- Adds (qty > 0) or takes (qty < 0) pieces at one location, and logs the move.
create function public._loc_add(p_loc uuid, p_sku uuid, p_qty int) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  if p_qty = 0 then
    return;
  end if;
  insert into shelf_stock (location_id, sku_id, qty) values (p_loc, p_sku, greatest(p_qty, 0))
  on conflict (location_id, sku_id) do update set qty = shelf_stock.qty + p_qty, updated_at = now();
end $$;

create function public._loc_move(p_store uuid, p_sku uuid, p_from uuid, p_to uuid, p_qty int, p_reason text,
                                 p_ref uuid default null) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  if p_qty <= 0 or p_from is not distinct from p_to then
    return;
  end if;
  if p_from is not null then
    if coalesce((select qty from shelf_stock where location_id = p_from and sku_id = p_sku), 0) < p_qty then
      perform _fail('NOT_ENOUGH_HERE', format('Only %s of this item at %s.',
                    coalesce((select qty from shelf_stock where location_id = p_from and sku_id = p_sku), 0),
                    (select code from store_locations where id = p_from)));
    end if;
    perform _loc_add(p_from, p_sku, -p_qty);
  end if;
  if p_to is not null then
    perform _loc_add(p_to, p_sku, p_qty);
  end if;
  insert into location_moves (store_id, sku_id, from_location, to_location, qty, reason, ref_id, by_user)
  values (p_store, p_sku, p_from, p_to, p_qty, p_reason, p_ref, auth.uid());
end $$;

-- Takes p_qty of an item out of the store's locations, in the order given by p_order (an array of location ids), then
-- anywhere else. Moves them to p_to (or nowhere, when stock leaves the store). Returns nothing; fails if they aren't
-- there, which would mean the totals were already wrong.
create function public._loc_take(p_store uuid, p_sku uuid, p_qty int, p_first uuid[], p_to uuid, p_reason text,
                                 p_ref uuid default null) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  left_ int := p_qty;
  r record;
  n int;
begin
  for r in select ss.location_id, ss.qty from shelf_stock ss join store_locations l on l.id = ss.location_id
           where l.store_id = p_store and ss.sku_id = p_sku and ss.qty > 0 and ss.location_id is distinct from p_to
           order by coalesce(array_position(p_first, ss.location_id), 1000), l.kind = 'packed', ss.flagged_at nulls first,
                    ss.qty desc
           for update of ss loop
    exit when left_ <= 0;
    n := least(left_, r.qty);
    perform _loc_move(p_store, p_sku, r.location_id, p_to, n, p_reason, p_ref);
    left_ := left_ - n;
  end loop;
  if left_ > 0 then
    perform _fail('STOCK_MISMATCH', 'Shelf stock doesn''t add up for this item. Count it.');
  end if;
end $$;

-- Pick order for an item: its pick face, then other shelves with stock (not flagged as missing), then RECEIVING.
create function public._pick_order(p_store uuid, p_sku uuid) returns uuid[]
language sql stable security definer set search_path = public, extensions as $$
  select array_agg(l.id order by (l.code = v.bin_code) desc, (l.kind = 'receiving'), ss.qty desc)
  from shelf_stock ss join store_locations l on l.id = ss.location_id
  left join inventory v on v.store_id = p_store and v.sku_id = p_sku
  where l.store_id = p_store and ss.sku_id = p_sku and ss.qty > 0 and ss.flagged_at is null and l.kind in ('shelf', 'receiving')
$$;

-- Keeps locations equal to stock: on_hand going up lands in RECEIVING; going down comes out of RECEIVING, then shelves,
-- then PACKED, unless the caller said otherwise (dispatch takes from PACKED first).
create function public._inventory_locations() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare
  delta int := new.on_hand - case when tg_op = 'INSERT' then 0 else old.on_hand end;
  dispatch boolean := current_setting('vestra.stock_from', true) = 'packed';
begin
  if delta > 0 then
    perform _loc_move(new.store_id, new.sku_id, null, _sys_loc(new.store_id, 'receiving'), delta, 'stock_in');
  elsif delta < 0 then
    perform _loc_take(new.store_id, new.sku_id, -delta,
                      array[_sys_loc(new.store_id, case when dispatch then 'packed' else 'receiving' end)],
                      null, case when dispatch then 'dispatch' else 'stock_out' end);
  end if;
  return null;
end $$;

create trigger inventory_locations after insert or update of on_hand on public.inventory
for each row execute function public._inventory_locations();

-- Same as 20261008000004 apart from telling the location trigger the pieces leave from PACKED.
create or replace function public._dispatch_stock(p_order uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare sid uuid := (select store_id from orders where id = p_order);
begin
  perform set_config('vestra.stock_from', 'packed', true);
  update inventory v set on_hand = v.on_hand - i.qty, reserved = v.reserved - i.qty
  from order_items i where i.order_id = p_order and v.store_id = sid and v.sku_id = i.sku_id;
  perform set_config('vestra.stock_from', '', true);
  insert into inventory_movements (store_id, sku_id, change, reason, ref_id, by_user)
  select sid, i.sku_id, -i.qty, 'dispatch', p_order, auth.uid() from order_items i where i.order_id = p_order;
end $$;

-- Packed: the order's pieces leave their shelves for PACKED. Cancelled after packing: back to RECEIVING to put away.
create function public._orders_locations() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare i record;
begin
  if new.status = 'packed' then
    for i in select sku_id, qty from order_items where order_id = new.id loop
      perform _loc_take(new.store_id, i.sku_id, i.qty, _pick_order(new.store_id, i.sku_id),
                        _sys_loc(new.store_id, 'packed'), 'pick', new.id);
    end loop;
  elsif new.status = 'cancelled' and old.status = 'packed' then
    for i in select sku_id, qty from order_items where order_id = new.id loop
      perform _loc_move(new.store_id, i.sku_id, _sys_loc(new.store_id, 'packed'), _sys_loc(new.store_id, 'receiving'),
                        i.qty, 'unpack', new.id);
    end loop;
  end if;
  return null;
end $$;

create trigger orders_locations after update of status on public.orders
for each row when (new.status is distinct from old.status and (new.status = 'packed' or old.status = 'packed'))
execute function public._orders_locations();

-- Moves everything waiting in RECEIVING onto each item's pick face shelf, making shelves from bin codes. For stock that
-- was on shelves before this migration (and the seed): nobody has to put away a whole store on day one.
create function public._shelve_received() returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  insert into store_locations (store_id, code)
  select distinct store_id, upper(bin_code) from inventory where bin_code ~* '^[A-Z0-9-]{1,12}$' and upper(bin_code) not in ('RECEIVING', 'PACKED')
  on conflict (store_id, code) do nothing;
  with s as (
    select r.location_id as from_loc, l.id as to_loc, r.sku_id, r.qty
    from shelf_stock r join store_locations rl on rl.id = r.location_id and rl.kind = 'receiving'
    join inventory v on v.store_id = rl.store_id and v.sku_id = r.sku_id
    join store_locations l on l.store_id = rl.store_id and l.code = upper(v.bin_code) and l.kind = 'shelf'
    where r.qty > 0
  ), emptied as (
    update shelf_stock ss set qty = 0 from s where ss.location_id = s.from_loc and ss.sku_id = s.sku_id
  )
  insert into shelf_stock (location_id, sku_id, qty) select to_loc, sku_id, qty from s
  on conflict (location_id, sku_id) do update set qty = shelf_stock.qty + excluded.qty;
end $$;

-- Today's stock: pieces packed for orders on PACKED, the rest in RECEIVING, then onto the pick face shelves.
insert into shelf_stock (location_id, sku_id, qty)
select _sys_loc(p.store_id, 'packed'), p.sku_id, p.qty
from (select o.store_id, i.sku_id, sum(i.qty)::int as qty from orders o join order_items i on i.order_id = o.id
      where o.status = 'packed' group by 1, 2) p;
insert into shelf_stock (location_id, sku_id, qty)
select _sys_loc(v.store_id, 'receiving'), v.sku_id, v.on_hand - coalesce(p.qty, 0)
from inventory v left join shelf_stock p on p.location_id = _sys_loc(v.store_id, 'packed') and p.sku_id = v.sku_id
where v.on_hand - coalesce(p.qty, 0) > 0;
select public._shelve_received();

-- For tests and support: items whose locations don't add up to stock (should always be empty).
create function public.ops_stock_mismatches(p_store uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object('sku_id', v.sku_id, 'on_hand', v.on_hand, 'located', coalesce(t.qty, 0))), '[]')
          from inventory v
          left join (select ss.sku_id, sum(ss.qty)::int as qty from shelf_stock ss join store_locations l on l.id = ss.location_id
                     where l.store_id = p_store group by ss.sku_id) t on t.sku_id = v.sku_id
          where v.store_id = p_store and v.on_hand <> coalesce(t.qty, 0));
end $$;

-- Store Console: shelves and stock --------------------------------------------------------------------------------

create function public.store_shelves() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare sid uuid;
begin
  perform _require(_picker_roles());
  sid := my_store_id();
  return (select coalesce(jsonb_agg(jsonb_build_object(
            'code', l.code, 'kind', l.kind,
            'items', (select count(*) from shelf_stock ss where ss.location_id = l.id and ss.qty > 0),
            'pieces', (select coalesce(sum(qty), 0) from shelf_stock ss where ss.location_id = l.id),
            'flagged', (select count(*) from shelf_stock ss where ss.location_id = l.id and ss.flagged_at is not null))
          order by l.kind <> 'receiving', l.kind <> 'packed', l.code), '[]')
          from store_locations l where l.store_id = sid and l.is_active);
end $$;

-- Store manager: add shelves by code (A-03-2). Codes already there are left as they are.
create function public.store_add_shelves(p_codes text[]) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare sid uuid; c text; n int := 0;
begin
  perform _require(array['store_manager']::user_role[]);
  sid := my_store_id();
  if coalesce(array_length(p_codes, 1), 0) = 0 or array_length(p_codes, 1) > 500 then
    perform _fail('BAD_SHELVES', 'Add 1 to 500 shelves at a time.');
  end if;
  foreach c in array p_codes loop
    c := upper(btrim(c));
    if c !~ '^[A-Z0-9-]{1,12}$' or c in ('RECEIVING', 'PACKED') then
      perform _fail('BAD_SHELF', format('"%s" isn''t a shelf code. Use letters, numbers and dashes, like A-03-2.', c));
    end if;
    insert into store_locations (store_id, code) values (sid, c)
    on conflict (store_id, code) do update set is_active = true where store_locations.kind = 'shelf';
    n := n + 1;
  end loop;
  return jsonb_build_object('added', n, 'shelves', store_shelves());
end $$;

-- Store manager: take an empty shelf out of use.
create function public.store_retire_shelf(p_code text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare sid uuid; lid uuid;
begin
  perform _require(array['store_manager']::user_role[]);
  sid := my_store_id();
  select id into lid from store_locations where store_id = sid and code = upper(btrim(p_code)) and kind = 'shelf';
  if lid is null then
    perform _fail('SHELF_NOT_FOUND', 'No shelf with this code.');
  end if;
  if exists (select 1 from shelf_stock where location_id = lid and qty > 0) then
    perform _fail('SHELF_NOT_EMPTY', 'Move everything off this shelf first.');
  end if;
  update store_locations set is_active = false where id = lid;
  return store_shelves();
end $$;

-- Items in stock at the store with where they are: search by name, SKU, barcode or shelf code, or one of the views.
create function public.store_stock(p_query text default null, p_view text default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare sid uuid; term text := nullif(lower(btrim(p_query)), '');
begin
  perform _require(_picker_roles());
  sid := my_store_id();
  if p_view is not null and p_view not in ('put_away', 'flagged', 'low') then
    perform _fail('BAD_VIEW', 'Unknown view.');
  end if;
  return (select coalesce(jsonb_agg(x order by x ->> 'title', x ->> 'size'), '[]') from (
    select jsonb_build_object(
      'sku_id', s.id, 'title', p.title, 'brand', b.name, 'size', s.size, 'colour', s.colour, 'colour_hex', s.colour_hex,
      'sku_code', s.sku_code, 'barcode', s.barcode, 'on_hand', v.on_hand, 'reserved', v.reserved,
      'available', v.on_hand - v.reserved, 'pick_face', v.bin_code,
      'locations', (select coalesce(jsonb_agg(jsonb_build_object('code', l.code, 'kind', l.kind, 'qty', ss.qty,
                                                                 'flagged', ss.flagged_at is not null)
                                              order by l.kind <> 'shelf', (l.code = v.bin_code) desc, l.code), '[]')
                    from shelf_stock ss join store_locations l on l.id = ss.location_id
                    where l.store_id = sid and ss.sku_id = s.id and (ss.qty > 0 or ss.flagged_at is not null))) as x
    from inventory v join skus s on s.id = v.sku_id join products p on p.id = s.product_id join brands b on b.id = p.brand_id
    where v.store_id = sid
      and (term is null or lower(p.title) like '%' || term || '%' or lower(s.sku_code) = term or s.barcode = btrim(p_query)
           or exists (select 1 from shelf_stock ss where ss.location_id = _shelf_id(sid, term) and ss.sku_id = s.id
                      and (ss.qty > 0 or ss.flagged_at is not null)))
      and (p_view is null
           or (p_view = 'put_away' and exists (select 1 from shelf_stock ss where ss.location_id = _sys_loc(sid, 'receiving')
                                               and ss.sku_id = s.id and ss.qty > 0))
           or (p_view = 'flagged' and exists (select 1 from shelf_stock ss join store_locations l on l.id = ss.location_id
                                              where l.store_id = sid and ss.sku_id = s.id and ss.flagged_at is not null))
           or (p_view = 'low' and v.on_hand - v.reserved <= 2 and p.status = 'live'))
    order by p.title, s.size limit 100) t);
end $$;

-- Put away: pieces from RECEIVING onto a shelf. The item's first shelf becomes its pick face.
create function public.store_putaway(p_sku uuid, p_shelf text, p_qty int) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare sid uuid; lid uuid;
begin
  perform _require(_picker_roles());
  sid := my_store_id();
  lid := _shelf_id(sid, p_shelf);
  if lid is null or (select kind from store_locations where id = lid) <> 'shelf' then
    perform _fail('SHELF_NOT_FOUND', 'No shelf with this code. Ask your manager to add it.');
  end if;
  if p_qty is null or p_qty <= 0 then
    perform _fail('BAD_QTY', 'Enter how many you put on the shelf.');
  end if;
  perform _loc_move(sid, p_sku, _sys_loc(sid, 'receiving'), lid, p_qty, 'put_away');
  update shelf_stock set flagged_at = null, flagged_by = null where location_id = lid and sku_id = p_sku;
  update inventory set bin_code = (select code from store_locations where id = lid)
  where store_id = sid and sku_id = p_sku and (bin_code is null or _shelf_id(sid, bin_code) is null);
  return store_stock(null, 'put_away');
end $$;

-- Move pieces from one shelf to another (or back to RECEIVING).
create function public.store_move_stock(p_sku uuid, p_from text, p_to text, p_qty int) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare sid uuid; f uuid; t uuid;
begin
  perform _require(_picker_roles());
  sid := my_store_id();
  f := _shelf_id(sid, p_from);
  t := _shelf_id(sid, p_to);
  if f is null or t is null or (select kind from store_locations where id = f) = 'packed'
     or (select kind from store_locations where id = t) = 'packed' then
    perform _fail('SHELF_NOT_FOUND', 'Pick two shelves (or Receiving).');
  end if;
  if p_qty is null or p_qty <= 0 then
    perform _fail('BAD_QTY', 'Enter how many you moved.');
  end if;
  perform _loc_move(sid, p_sku, f, t, p_qty, 'move');
  return (select x from jsonb_array_elements(store_stock((select sku_code from skus where id = p_sku))) x
          where x ->> 'sku_id' = p_sku::text);
end $$;

-- Store manager: the shelf an item is picked from first.
create function public.store_set_pick_face(p_sku uuid, p_shelf text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare sid uuid; lid uuid;
begin
  perform _require(array['store_manager']::user_role[]);
  sid := my_store_id();
  lid := _shelf_id(sid, p_shelf);
  if lid is null or (select kind from store_locations where id = lid) <> 'shelf' then
    perform _fail('SHELF_NOT_FOUND', 'No shelf with this code.');
  end if;
  update inventory set bin_code = (select code from store_locations where id = lid) where store_id = sid and sku_id = p_sku;
  if not found then
    perform _fail('NOT_STOCKED', 'This store doesn''t stock this item.');
  end if;
  return jsonb_build_object('pick_face', (select code from store_locations where id = lid));
end $$;

-- Picker: the item isn't on this shelf. The shelf is flagged (it's skipped when picking, until a count or put-away
-- clears it) and the pick list moves the item to its next shelf.
create function public.picker_not_on_shelf(p_order uuid, p_sku uuid, p_shelf text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare o orders := _my_pick(p_order); lid uuid;
begin
  lid := _shelf_id(o.store_id, p_shelf);
  update shelf_stock set flagged_at = now(), flagged_by = auth.uid() where location_id = lid and sku_id = p_sku;
  if not found then
    perform _fail('SHELF_NOT_FOUND', 'This item isn''t listed on that shelf.');
  end if;
  return picker_jobs();
end $$;

-- Same as 20261008000004 apart from bin_code: the shelf to pick from now (the pick face if it has the item, else the
-- next shelf with it, skipping shelves flagged as missing it), so the pick list follows where stock really is.
create or replace function public._store_items_json(p_order uuid, p_store uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', i.id, 'sku_id', s.id, 'title', p.title, 'brand', b.name, 'size', s.size, 'colour', s.colour,
    'colour_hex', s.colour_hex, 'sku_code', s.sku_code, 'barcode', s.barcode, 'bin_code', x.shelf,
    'qty', i.qty, 'returned_qty', i.returned_qty, 'unit_price', i.unit_price)
    order by x.shelf nulls last, p.title, s.size), '[]')
  from order_items i join skus s on s.id = i.sku_id join products p on p.id = s.product_id
  join brands b on b.id = p.brand_id
  left join lateral (select l.code as shelf from store_locations l
                     where l.id = (_pick_order(p_store, s.id))[1]) x on true
  where i.order_id = p_order
$$;

-- Same as 20261008000004 apart from letting assistant store managers receive shipments and returns.
create or replace function public.store_pending_shipments() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _require(_picker_roles());
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', sh.id, 'brand', b.name, 'expected_at', sh.expected_at, 'created_at', sh.created_at,
      'items', (select jsonb_agg(jsonb_build_object(
                  'sku_id', s.id, 'title', p.title, 'size', s.size, 'colour', s.colour, 'colour_hex', s.colour_hex,
                  'sku_code', s.sku_code, 'barcode', s.barcode, 'qty_expected', it.qty_expected)
                  order by p.title, s.size)
                from inbound_items it join skus s on s.id = it.sku_id join products p on p.id = s.product_id
                where it.shipment_id = sh.id)) order by sh.expected_at nulls last, sh.created_at), '[]')
    from inbound_shipments sh join brands b on b.id = sh.brand_id
    where sh.store_id = my_store_id() and sh.status = 'notified');
end $$;

create or replace function public.store_receive_shipment(p_shipment uuid, p_items jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  sh inbound_shipments;
  x record;
  got int := 0;
  bad int := 0;
begin
  select * into sh from inbound_shipments where id = p_shipment and store_id = my_store_id() for update;
  if sh.id is null or sh.status <> 'notified' then
    perform _fail('SHIPMENT_NOT_FOUND', 'This shipment isn''t waiting at your store.');
  end if;
  for x in select * from jsonb_to_recordset(p_items) as t(sku_id uuid, received int, damaged int) loop
    if coalesce(x.received, 0) < 0 or coalesce(x.damaged, 0) < 0 then
      perform _fail('BAD_QTY', 'Quantities can''t be negative.');
    end if;
    update inbound_items set qty_received = coalesce(x.received, 0), qty_damaged = coalesce(x.damaged, 0)
    where shipment_id = sh.id and sku_id = x.sku_id;
    if not found then
      perform _fail('UNKNOWN_ITEM', 'A scanned item isn''t on this shipment.');
    end if;
    if coalesce(x.received, 0) > 0 then
      insert into inventory (store_id, sku_id, on_hand) values (sh.store_id, x.sku_id, x.received)
      on conflict (store_id, sku_id) do update set on_hand = inventory.on_hand + excluded.on_hand;
      insert into inventory_movements (store_id, sku_id, change, reason, ref_id, by_user)
      values (sh.store_id, x.sku_id, x.received, 'inbound', sh.id, uid);
    end if;
    got := got + coalesce(x.received, 0);
    bad := bad + coalesce(x.damaged, 0);
  end loop;
  update inbound_shipments set status = 'received', received_at = now() where id = sh.id;
  perform _notify(bu.user_id, 'shipment_received', 'Shipment received',
                  format('%s pieces added to stock, %s damaged.', got, bad), jsonb_build_object('shipment_id', sh.id))
  from brand_users bu where bu.brand_id = sh.brand_id;
  return jsonb_build_object('received', got, 'damaged', bad);
end $$;

create or replace function public.store_pending_returns() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _require(_picker_roles());
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', r.id, 'kind', r.kind, 'reason', r.reason, 'order_no', o.order_no, 'created_at', r.created_at,
      'items', (select jsonb_agg(jsonb_build_object(
                  'id', ri.id, 'title', p.title, 'size', s.size, 'colour', s.colour, 'colour_hex', s.colour_hex,
                  'sku_code', s.sku_code, 'barcode', s.barcode, 'qty', ri.qty) order by p.title)
                from return_items ri join order_items i on i.id = ri.order_item_id
                join skus s on s.id = i.sku_id join products p on p.id = s.product_id
                where ri.return_id = r.id)) order by r.created_at), '[]')
    from returns r join orders o on o.id = r.order_id
    where o.store_id = my_store_id() and r.status = 'requested');
end $$;

create or replace function public.store_receive_return(p_return uuid, p_grades jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  r returns;
  o orders;
  x record;
  amt bigint := 0;
  rid uuid;
begin
  select ret.* into r from returns ret join orders ord on ord.id = ret.order_id
  where ret.id = p_return and ord.store_id = my_store_id() for update of ret;
  if r.id is null or r.status <> 'requested' then
    perform _fail('RETURN_NOT_FOUND', 'This return isn''t waiting at your store.');
  end if;
  select * into o from orders where id = r.order_id;

  for x in select * from jsonb_to_recordset(p_grades) as t(return_item_id uuid, grade return_grade) loop
    update return_items set grade = x.grade where id = x.return_item_id and return_id = r.id;
    if not found or x.grade is null then
      perform _fail('BAD_GRADE', 'Grade every returned piece.');
    end if;
  end loop;
  if exists (select 1 from return_items where return_id = r.id and grade is null) then
    perform _fail('BAD_GRADE', 'Grade every returned piece.');
  end if;

  for x in select ri.qty, i.sku_id, i.unit_price, ri.grade
           from return_items ri join order_items i on i.id = ri.order_item_id where ri.return_id = r.id loop
    if x.grade in ('resell', 'refresh') then
      insert into inventory (store_id, sku_id, on_hand) values (o.store_id, x.sku_id, x.qty)
      on conflict (store_id, sku_id) do update set on_hand = inventory.on_hand + excluded.on_hand;
      insert into inventory_movements (store_id, sku_id, change, reason, ref_id, by_user)
      values (o.store_id, x.sku_id, x.qty, 'return', r.id, uid);
    end if;
    amt := amt + x.unit_price * x.qty;
  end loop;

  if r.kind = 'after_delivery' then
    update order_items i set returned_qty = i.returned_qty + ri.qty
    from return_items ri where ri.return_id = r.id and ri.order_item_id = i.id;
    rid := _refund(o.id, amt, 'Returned after delivery');
    update returns set status = 'refunded', received_at = now(), refund_id = rid where id = r.id;
    if o.status = 'return_requested' then
      perform _set_status(o.id, array['return_requested']::order_status[], 'completed');
    end if;
    perform _notify(o.customer_id, 'refund_started', 'Refund started',
                    format('We got your return for %s. %s is on its way back to you.', o.order_no, _rs(amt)),
                    jsonb_build_object('order_id', o.id));
  else
    update returns set status = 'closed', received_at = now() where id = r.id;
  end if;
  return jsonb_build_object('status', (select status from returns where id = r.id), 'refund', amt);
end $$;

select public._apply_grants();
