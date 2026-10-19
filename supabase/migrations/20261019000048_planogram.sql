-- Planogram: racks with bin codes, categories placed on rack columns, and put-away to the bin the planogram picks.
--
-- A rack is a series letter and a number (VS-A1). Its bins are named VS-<series><rack>-<column>-<level><position>:
-- VS-A1-01-1A, 1B, 1C, 1D, then VS-A1-02-1A … up to the rack's last column (7 columns of 4 by default). Each catalog
-- has a series letter (clothing A, beauty B, footwear S, jewellery J, home H, accessories C; central can change them
-- per store), and a rack only takes its series' categories, so products never mix. Central places categories on
-- column ranges of racks; a category with no place yet uses its series' free columns automatically, and auto-plan
-- places every category by how much it sells and stocks (fast sellers in the front columns).
--
-- Put-away goes to one bin the system chooses: one already holding the same item with room, else the first empty bin
-- of the item's category. One item per bin. Stores with no racks keep working as before (free put-away).

insert into app_config (key, value, is_public) values
  ('planogram_series', '{"women": "A", "men": "A", "kids": "A", "beauty": "B", "footwear": "S", "jewellery": "J",
                         "home": "H", "accessories": "C"}', false)
on conflict (key) do nothing;

create table public.store_racks (
  id uuid primary key default gen_random_uuid(),
  store_id uuid not null references public.stores (id),
  series text not null check (series ~ '^[A-Z]$'),
  number int not null check (number between 1 and 99),
  columns int not null default 7 check (columns between 1 and 30),
  levels int not null default 1 check (levels between 1 and 9),
  positions int not null default 4 check (positions between 1 and 8),
  bin_capacity int not null default 20 check (bin_capacity between 1 and 999),
  created_at timestamptz not null default now(),
  unique (store_id, series, number)
);
alter table public.store_racks enable row level security;

alter table public.store_locations
  add column rack_id uuid references public.store_racks (id) on delete set null,
  add column col int,
  add column capacity int check (capacity > 0);

-- Which catalog goes in which series at a store, where it differs from planogram_series.
create table public.store_series (
  store_id uuid not null references public.stores (id),
  catalog_id uuid not null references public.categories (id),
  series text not null check (series ~ '^[A-Z]$'),
  primary key (store_id, catalog_id)
);
alter table public.store_series enable row level security;

-- A category placed on a range of a rack's columns.
create table public.planogram_slots (
  id uuid primary key default gen_random_uuid(),
  store_id uuid not null references public.stores (id),
  category_id uuid not null references public.categories (id),
  rack_id uuid not null references public.store_racks (id) on delete cascade,
  col_from int not null,
  col_to int not null,
  source text not null default 'central' check (source in ('central', 'auto')),
  created_at timestamptz not null default now(),
  check (col_from between 1 and col_to)
);
create index planogram_slots_store_idx on public.planogram_slots (store_id, category_id);
alter table public.planogram_slots enable row level security;

-- A category's catalog (the top of its tree).
create function public._catalog_of(p_category uuid) returns uuid
language sql stable security definer set search_path = public, extensions as $$
  with recursive up as (
    select id, parent_id from categories where id = p_category
    union all select c.id, c.parent_id from categories c join up on c.id = up.parent_id
  )
  select id from up where parent_id is null
$$;

-- The series letter a category's products go in, at this store.
create function public._series_of(p_store uuid, p_category uuid) returns text
language sql stable security definer set search_path = public, extensions as $$
  select coalesce((select series from store_series where store_id = p_store and catalog_id = _catalog_of(p_category)),
                  _cfg('planogram_series') ->> (select slug from categories where id = _catalog_of(p_category)))
$$;

-- Bins a SKU's category may use: its own columns (the most specific category in its tree that has any), else the
-- free columns of its series (no category placed there). In walking order.
create function public._plan_bins(p_store uuid, p_sku uuid) returns setof uuid
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  cat uuid := (select p.category_id from skus s join products p on p.id = s.product_id where s.id = p_sku);
  placed uuid;
begin
  with recursive up as (
    select id, parent_id, 0 as depth from categories where id = cat
    union all select c.id, c.parent_id, up.depth + 1 from categories c join up on c.id = up.parent_id
  )
  select up.id into placed from up
  where exists (select 1 from planogram_slots x where x.store_id = p_store and x.category_id = up.id)
  order by up.depth limit 1;

  if placed is not null then
    return query
      select l.id from planogram_slots x join store_racks r on r.id = x.rack_id
      join store_locations l on l.rack_id = r.id and l.col between x.col_from and x.col_to and l.is_active
      where x.store_id = p_store and x.category_id = placed
      order by r.series, r.number, l.code;
  else
    return query
      select l.id from store_racks r join store_locations l on l.rack_id = r.id and l.is_active
      where r.store_id = p_store and r.series = _series_of(p_store, cat)
        and not exists (select 1 from planogram_slots x where x.rack_id = r.id and l.col between x.col_from and x.col_to)
      order by r.number, l.code;
  end if;
end $$;

-- Pieces in a bin, and room left.
create function public._bin_room(p_loc uuid) returns int
language sql stable security definer set search_path = public, extensions as $$
  select l.capacity - coalesce((select sum(qty) from shelf_stock where location_id = l.id), 0)::int
  from store_locations l where l.id = p_loc
$$;

-- Where a SKU goes now: a bin already holding it with room (keep the item together), else the first empty bin of its
-- category. Null when the planogram has no room for it.
create function public._putaway_bin(p_store uuid, p_sku uuid) returns uuid
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(
    (select l.id from shelf_stock ss join store_locations l on l.id = ss.location_id
     where l.store_id = p_store and l.rack_id is not null and l.is_active and ss.sku_id = p_sku and ss.qty > 0
       and _bin_room(l.id) > 0
     order by ss.qty desc, l.code limit 1),
    (select b from _plan_bins(p_store, p_sku) b
     where not exists (select 1 from shelf_stock ss where ss.location_id = b and ss.qty > 0) limit 1))
$$;

-- A bin a SKU may go into by hand (moves): one already holding it, or an empty bin its category may use.
create function public._bin_takes(p_store uuid, p_sku uuid, p_loc uuid) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (select 1 from shelf_stock where location_id = p_loc and sku_id = p_sku and qty > 0)
      or (not exists (select 1 from shelf_stock where location_id = p_loc and qty > 0)
          and p_loc in (select _plan_bins(p_store, p_sku)))
$$;

create function public._uses_planogram(p_store uuid) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (select 1 from store_racks where store_id = p_store)
$$;

-- Same as 20261019000041 apart from following the planogram where the store has one: the bin must be the one the
-- system chose (or one already holding the item), the pieces must fit, and the bin becomes the item's pick face.
create or replace function public.store_putaway(p_sku uuid, p_shelf text, p_qty int) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare sid uuid; lid uuid; want uuid; room int;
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
  if _uses_planogram(sid) then
    want := _putaway_bin(sid, p_sku);
    if want is null then
      perform _fail('NO_BIN', 'The planogram has no free bin for this item''s category. Ask Vestra to add room.');
    end if;
    if lid <> want and not exists (select 1 from shelf_stock ss join store_locations l on l.id = ss.location_id
                                   where ss.location_id = lid and l.rack_id is not null and ss.sku_id = p_sku and ss.qty > 0) then
      perform _fail('WRONG_BIN', format('This item goes on %s.', (select code from store_locations where id = want)));
    end if;
    room := _bin_room(lid);
    if p_qty > room then
      perform _fail('BIN_FULL', format('Only %s more fit on %s. Put %s there; the rest gets the next bin.',
                                       room, (select code from store_locations where id = lid), room));
    end if;
  end if;
  perform _loc_move(sid, p_sku, _sys_loc(sid, 'receiving'), lid, p_qty, 'put_away');
  update shelf_stock set flagged_at = null, flagged_by = null where location_id = lid and sku_id = p_sku;
  update inventory set bin_code = (select code from store_locations where id = lid)
  where store_id = sid and sku_id = p_sku
    and (bin_code is null or _shelf_id(sid, bin_code) is null
         or ((select rack_id from store_locations where id = lid) is not null
             and (select rack_id from store_locations where id = _shelf_id(sid, bin_code)) is null));
  return store_stock(null, 'put_away');
end $$;

-- Same as 20261019000041 apart from moves into planogram bins following the planogram (an empty bin of the item's
-- category, or one already holding it) and fitting.
create or replace function public.store_move_stock(p_sku uuid, p_from text, p_to text, p_qty int) returns jsonb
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
  if (select rack_id from store_locations where id = t) is not null then
    if not _bin_takes(sid, p_sku, t) then
      perform _fail('WRONG_BIN', format('This item doesn''t belong on %s.%s', (select code from store_locations where id = t),
                    coalesce(' Use ' || (select code from store_locations where id = _putaway_bin(sid, p_sku)) || '.', '')));
    end if;
    if p_qty > _bin_room(t) then
      perform _fail('BIN_FULL', format('Only %s more fit on %s.', _bin_room(t), (select code from store_locations where id = t)));
    end if;
  end if;
  perform _loc_move(sid, p_sku, f, t, p_qty, 'move');
  return (select x from jsonb_array_elements(store_stock((select sku_code from skus where id = p_sku))) x
          where x ->> 'sku_id' = p_sku::text);
end $$;

-- Console: the planogram --------------------------------------------------------------------------------------------

-- Everything the planogram page shows for a store: series per catalog, racks with their bins and what's in them, the
-- categories placed on each rack, and categories with stock that have no place of their own yet (with whether their
-- series has racks for them to fall back to).
create function public.ops_planogram(p_store uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  if not exists (select 1 from stores where id = p_store) then
    perform _fail('STORE_NOT_FOUND', 'Unknown store.');
  end if;
  return jsonb_build_object(
    'catalogs', (select coalesce(jsonb_agg(jsonb_build_object(
                   'id', c.id, 'name', c.name, 'slug', c.slug, 'series', _series_of(p_store, c.id),
                   'custom', exists (select 1 from store_series x where x.store_id = p_store and x.catalog_id = c.id))
                 order by c.sort, c.name), '[]')
                 from categories c where c.parent_id is null),
    'categories', (select coalesce(jsonb_agg(jsonb_build_object(
                     'id', c.id, 'name', c.name, 'parent', p.name, 'catalog', k.name, 'series', _series_of(p_store, c.id),
                     'products', (select count(*) from products x where x.category_id = c.id and x.status = 'live'))
                   order by k.sort,  -- each sub-category right under its category
                            case when p.parent_id is null then c.sort else p.sort end,
                            case when p.parent_id is null then c.name else p.name end,
                            p.parent_id is not null, c.sort, c.name), '[]')
                   from categories c left join categories p on p.id = c.parent_id
                   join categories k on k.id = _catalog_of(c.id)
                   where c.parent_id is not null),
    'racks', (select coalesce(jsonb_agg(jsonb_build_object(
                'id', r.id, 'series', r.series, 'number', r.number, 'code', 'VS-' || r.series || r.number,
                'columns', r.columns, 'levels', r.levels, 'positions', r.positions, 'bin_capacity', r.bin_capacity,
                'slots', (select coalesce(jsonb_agg(jsonb_build_object(
                            'id', x.id, 'category_id', x.category_id, 'category', c.name, 'col_from', x.col_from,
                            'col_to', x.col_to, 'source', x.source) order by x.col_from), '[]')
                          from planogram_slots x join categories c on c.id = x.category_id where x.rack_id = r.id),
                'bins', (select coalesce(jsonb_agg(jsonb_build_object(
                           'code', l.code, 'col', l.col, 'capacity', l.capacity,
                           'qty', coalesce((select sum(qty) from shelf_stock ss where ss.location_id = l.id), 0),
                           'item', (select p.title || ' · ' || s.size || ' · ' || s.colour
                                    from shelf_stock ss join skus s on s.id = ss.sku_id join products p on p.id = s.product_id
                                    where ss.location_id = l.id and ss.qty > 0 order by ss.qty desc limit 1))
                         order by l.code), '[]')
                         from store_locations l where l.rack_id = r.id and l.is_active))
              order by r.series, r.number), '[]')
              from store_racks r where r.store_id = p_store),
    'unplaced', (select coalesce(jsonb_agg(distinct jsonb_build_object('name', c.name, 'series', _series_of(p_store, c.id),
                   'has_racks', exists (select 1 from store_racks r where r.store_id = p_store and r.series = _series_of(p_store, c.id)))), '[]')
                 from inventory v join skus s on s.id = v.sku_id join products p on p.id = s.product_id
                 join categories c on c.id = p.category_id
                 where v.store_id = p_store and v.on_hand > 0
                   and not exists (with recursive up as (
                                     select id, parent_id from categories where id = c.id
                                     union all select k.id, k.parent_id from categories k join up on k.id = up.parent_id)
                                   select 1 from up join planogram_slots x on x.category_id = up.id
                                   where x.store_id = p_store)));
end $$;

-- Add a rack: its series, number (next free when left out) and shape; makes its bins.
create function public.ops_add_rack(p_store uuid, p_series text, p_number int default null, p_columns int default 7,
                                    p_levels int default 1, p_positions int default 4, p_capacity int default 20)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _ops();
  s text := upper(btrim(coalesce(p_series, '')));
  n int;
  r store_racks;
begin
  if s !~ '^[A-Z]$' then
    perform _fail('BAD_SERIES', 'A series is one letter, like A.');
  end if;
  n := coalesce(p_number, (select coalesce(max(number), 0) + 1 from store_racks where store_id = p_store and series = s));
  if exists (select 1 from store_racks where store_id = p_store and series = s and number = n) then
    perform _fail('RACK_EXISTS', format('VS-%s%s is already there.', s, n));
  end if;
  insert into store_racks (store_id, series, number, columns, levels, positions, bin_capacity)
  values (p_store, s, n, p_columns, p_levels, p_positions, p_capacity) returning * into r;
  insert into store_locations (store_id, code, rack_id, col, capacity)
  select p_store, format('VS-%s%s-%s-%s%s', s, n, lpad(c::text, 2, '0'), lv, chr(64 + ps)), r.id, c, r.bin_capacity
  from generate_series(1, r.columns) c, generate_series(1, r.levels) lv, generate_series(1, r.positions) ps
  on conflict (store_id, code) do update set rack_id = excluded.rack_id, col = excluded.col,
    capacity = excluded.capacity, is_active = true;
  insert into audit_logs (actor_id, action, table_name, row_id, after)
  values (uid, 'add_rack', 'store_racks', r.id::text, to_jsonb(r));
  return ops_planogram(p_store);
exception when check_violation then
  perform _fail('BAD_RACK', 'Racks have up to 99 numbers, 30 columns, 9 levels, 8 positions and 999 pieces a bin.');
end $$;

-- Change how many pieces each of a rack's bins holds.
create function public.ops_rack_capacity(p_rack uuid, p_capacity int) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops(); sid uuid;
begin
  if p_capacity is null or p_capacity not between 1 and 999 then
    perform _fail('BAD_CAPACITY', 'A bin holds 1 to 999 pieces.');
  end if;
  update store_racks set bin_capacity = p_capacity where id = p_rack returning store_id into sid;
  if sid is null then
    perform _fail('RACK_NOT_FOUND', 'Unknown rack.');
  end if;
  update store_locations set capacity = p_capacity where rack_id = p_rack;
  return ops_planogram(sid);
end $$;

-- Take an empty rack away.
create function public.ops_remove_rack(p_rack uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops(); sid uuid := (select store_id from store_racks where id = p_rack);
begin
  if sid is null then
    perform _fail('RACK_NOT_FOUND', 'Unknown rack.');
  end if;
  if exists (select 1 from shelf_stock ss join store_locations l on l.id = ss.location_id
             where l.rack_id = p_rack and ss.qty > 0) then
    perform _fail('RACK_NOT_EMPTY', 'Move everything off this rack first.');
  end if;
  update store_locations set is_active = false where rack_id = p_rack;
  delete from store_racks where id = p_rack;
  return ops_planogram(sid);
end $$;

-- Which series a catalog goes in at this store (null goes back to the default).
create function public.ops_set_series(p_store uuid, p_catalog uuid, p_series text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops(); s text := upper(btrim(coalesce(p_series, '')));
begin
  if (select parent_id from categories where id = p_catalog) is not null then
    perform _fail('NOT_A_CATALOG', 'Series are set for whole catalogs, like Women or Beauty.');
  end if;
  if s = '' then
    delete from store_series where store_id = p_store and catalog_id = p_catalog;
  elsif s !~ '^[A-Z]$' then
    perform _fail('BAD_SERIES', 'A series is one letter, like A.');
  else
    insert into store_series (store_id, catalog_id, series) values (p_store, p_catalog, s)
    on conflict (store_id, catalog_id) do update set series = excluded.series;
  end if;
  return ops_planogram(p_store);
end $$;

-- Place a category on columns of a rack of its series. Columns can't hold two categories.
create function public.ops_place_category(p_rack uuid, p_category uuid, p_from int, p_to int) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops(); r store_racks;
begin
  select * into r from store_racks where id = p_rack;
  if r.id is null then
    perform _fail('RACK_NOT_FOUND', 'Unknown rack.');
  end if;
  if not exists (select 1 from categories where id = p_category) then
    perform _fail('CATEGORY_NOT_FOUND', 'Unknown category.');
  end if;
  if _series_of(r.store_id, p_category) is distinct from r.series then
    perform _fail('WRONG_SERIES', format('%s goes in the %s series, not %s.', (select name from categories where id = p_category),
                                         coalesce(_series_of(r.store_id, p_category), 'no'), r.series));
  end if;
  if p_from is null or p_to is null or p_from < 1 or p_to > r.columns or p_from > p_to then
    perform _fail('BAD_COLUMNS', format('Pick columns 1 to %s.', r.columns));
  end if;
  if exists (select 1 from planogram_slots where rack_id = p_rack and col_from <= p_to and col_to >= p_from) then
    perform _fail('COLUMNS_TAKEN', 'Some of these columns already hold another category. Clear them first.');
  end if;
  insert into planogram_slots (store_id, category_id, rack_id, col_from, col_to) values (r.store_id, p_category, p_rack, p_from, p_to);
  return ops_planogram(r.store_id);
end $$;

create function public.ops_clear_slot(p_slot uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops(); sid uuid;
begin
  delete from planogram_slots where id = p_slot returning store_id into sid;
  if sid is null then
    perform _fail('SLOT_NOT_FOUND', 'Already cleared.');
  end if;
  return ops_planogram(sid);
end $$;

-- Auto-plan: for each series, share its rack columns among the categories that sell or stock there, in proportion
-- to units sold in the last 30 days plus pieces in stock, biggest first (front columns). Too many categories for the
-- columns: their parent categories are placed instead. Returns the plan; with p_apply it replaces the store's places.
create function public.ops_planogram_auto(p_store uuid, p_apply boolean default false) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _ops();
  s text;
  cols uuid[];   -- one entry per rack column, in walking order: rack id
  colno int[];
  n int;
  cats record;
  w_total numeric;
  given int;
  share int;
  plan jsonb := '[]';
begin
  create temp table _plan (category_id uuid, rack_id uuid, col int) on commit drop;
  for s in select distinct series from store_racks where store_id = p_store order by 1 loop
    select array_agg(r.id order by r.number, c), array_agg(c order by r.number, c) into cols, colno
    from store_racks r, generate_series(1, r.columns) c where r.store_id = p_store and r.series = s;
    n := coalesce(array_length(cols, 1), 0);

    create temp table _w on commit drop as
    select p.category_id as cat,
           1 + coalesce(sum(i.qty) filter (where o.placed_at > now() - interval '30 days'), 0)
             + coalesce((select sum(v.on_hand) from inventory v join skus k on k.id = v.sku_id join products q on q.id = k.product_id
                         where v.store_id = p_store and q.category_id = p.category_id), 0) as w
    from products p
    left join skus k on k.product_id = p.id
    left join order_items i on i.sku_id = k.id
    left join orders o on o.id = i.order_id and o.store_id = p_store and o.status <> 'cancelled'
    where p.status = 'live' and _series_of(p_store, p.category_id) = s
      and exists (select 1 from skus k2 join inventory v2 on v2.sku_id = k2.id where k2.product_id = p.id and v2.store_id = p_store)
    group by p.category_id;
    -- Too many categories for the columns: place their parents instead, up to whole catalogs; still too many, the
    -- biggest get the columns and the rest fall back to free columns (none left) until racks are added.
    while (select count(*) from _w) > n
          and exists (select 1 from _w join categories c on c.id = _w.cat where c.parent_id is not null) loop
      create temp table _w2 on commit drop as
      select coalesce(c.parent_id, c.id) as cat, sum(w) as w from _w join categories c on c.id = _w.cat group by 1;
      truncate _w;
      insert into _w select cat, w from _w2;
      drop table _w2;
    end loop;
    delete from _w where cat not in (select cat from _w order by w desc, cat limit n);

    select sum(w) into w_total from _w;
    given := 0;
    for cats in select cat, w, row_number() over (order by w desc, cat) as rn, count(*) over () as k from _w order by w desc, cat loop
      exit when given >= n;
      -- each category's share of the columns, at least one, leaving one for each one still to come
      share := greatest(1, round(n * cats.w / w_total)::int);
      share := least(share, n - given - (cats.k - cats.rn)::int);
      if cats.rn = cats.k then
        share := n - given;
      end if;
      exit when share < 1;
      for i in given + 1 .. given + share loop
        insert into _plan values (cats.cat, cols[i], colno[i]);
      end loop;
      given := given + share;
    end loop;
    drop table _w;
  end loop;

  plan := (select coalesce(jsonb_agg(jsonb_build_object(
             'category_id', category_id, 'category', (select name from categories where id = category_id),
             'rack', (select 'VS-' || series || number from store_racks where id = rack_id), 'rack_id', rack_id,
             'col_from', a, 'col_to', b) order by (select series from store_racks where id = rack_id),
             (select number from store_racks where id = rack_id), a), '[]')
           from (select category_id, rack_id, min(col) as a, max(col) as b
                 from (select *, col - row_number() over (partition by category_id, rack_id order by col) as grp from _plan) g
                 group by category_id, rack_id, grp) x);
  if p_apply then
    delete from planogram_slots where store_id = p_store;
    insert into planogram_slots (store_id, category_id, rack_id, col_from, col_to, source)
    select p_store, (x ->> 'category_id')::uuid, (x ->> 'rack_id')::uuid, (x ->> 'col_from')::int, (x ->> 'col_to')::int, 'auto'
    from jsonb_array_elements(plan) x;
    insert into audit_logs (actor_id, action, table_name, row_id, after)
    values (uid, 'auto_plan', 'stores', p_store::text, jsonb_build_object('slots', jsonb_array_length(plan)));
  end if;
  drop table _plan;
  return jsonb_build_object('plan', plan, 'planogram', case when p_apply then ops_planogram(p_store) end);
end $$;

-- Same as 20261019000041 apart from each item's category and, waiting to be put away at a store with a planogram,
-- the bin it goes on (NONE when the planogram has no room for it) and the room there.
create or replace function public.store_stock(p_query text default null, p_view text default null) returns jsonb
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
      'category', (select name from categories where id = p.category_id),
      'putaway_to', case when _uses_planogram(sid) and exists (select 1 from shelf_stock r where r.location_id = _sys_loc(sid, 'receiving')
                                                                and r.sku_id = s.id and r.qty > 0)
                         then coalesce((select code from store_locations where id = _putaway_bin(sid, s.id)), 'NONE') end,
      'putaway_room', (select _bin_room(_putaway_bin(sid, s.id)) where _uses_planogram(sid)),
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

select public._apply_grants();
