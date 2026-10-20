-- Planogram from a spreadsheet. The console exports a store's planogram as an Excel workbook (racks, series, category
-- placements, plus bins and categories to look things up) and reads one back. This checks every row first and
-- reports each problem with its sheet and row; with no problems it applies everything at once: series changes, new
-- racks and bin sizes, and the placements, which replace the store's current ones. Without p_apply it only reports
-- what would change. Racks can be added but not reshaped or removed from the sheet (that could strand stock).

create function public.ops_planogram_import(p_store uuid, p jsonb, p_apply boolean default false) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _ops();
  errs jsonb := '[]';
  x record;
  r store_racks;
  cat uuid;
  m text[];
  added int := 0;
  resized int := 0;
  series_changed int := 0;
  placed int := 0;
  seen text[] := '{}';
  done boolean := false;
begin
  if not exists (select 1 from stores where id = p_store) then
    perform _fail('STORE_NOT_FOUND', 'Unknown store.');
  end if;

  -- Racks: new ones are added; existing ones may only change pieces per bin.
  for x in select * from jsonb_to_recordset(coalesce(p -> 'racks', '[]'))
           as t("row" int, series text, number int, columns int, levels int, positions int, capacity int) loop
    x.series := upper(btrim(coalesce(x.series, '')));
    if x.series !~ '^[A-Z]$' then
      errs := errs || jsonb_build_object('sheet', 'Racks', 'row', x."row", 'message', 'Series is one letter, like A.');
      continue;
    end if;
    if x.number is null or x.number not between 1 and 99 then
      errs := errs || jsonb_build_object('sheet', 'Racks', 'row', x."row", 'message', 'Rack number is 1 to 99.');
      continue;
    end if;
    if ('VS-' || x.series || x.number) = any (seen) then
      errs := errs || jsonb_build_object('sheet', 'Racks', 'row', x."row",
                                         'message', format('VS-%s%s is listed twice.', x.series, x.number));
      continue;
    end if;
    seen := seen || ('VS-' || x.series || x.number);
    if coalesce(x.columns, 0) not between 1 and 30 or coalesce(x.levels, 0) not between 1 and 9
       or coalesce(x.positions, 0) not between 1 and 8 or coalesce(x.capacity, 0) not between 1 and 999 then
      errs := errs || jsonb_build_object('sheet', 'Racks', 'row', x."row",
                                         'message', 'Columns 1–30, levels 1–9, bins per row 1–8 and pieces per bin 1–999.');
      continue;
    end if;
    select * into r from store_racks where store_id = p_store and series = x.series and number = x.number;
    if r.id is not null and (r.columns, r.levels, r.positions) is distinct from (x.columns, x.levels, x.positions) then
      errs := errs || jsonb_build_object('sheet', 'Racks', 'row', x."row", 'message', format(
        'VS-%s%s has %s columns, %s level(s) and %s bins per row. A rack can''t be reshaped from the sheet; add a new rack instead.',
        x.series, x.number, r.columns, r.levels, r.positions));
    end if;
  end loop;

  -- Series: a catalog code and a letter (empty goes back to the default).
  for x in select * from jsonb_to_recordset(coalesce(p -> 'series', '[]')) as t("row" int, catalog text, series text) loop
    if not exists (select 1 from categories where slug = lower(btrim(coalesce(x.catalog, ''))) and parent_id is null) then
      errs := errs || jsonb_build_object('sheet', 'Series', 'row', x."row",
                                         'message', format('"%s" isn''t a catalog code.', coalesce(x.catalog, '')));
    elsif upper(btrim(coalesce(x.series, ''))) !~ '^[A-Z]?$' then
      errs := errs || jsonb_build_object('sheet', 'Series', 'row', x."row", 'message', 'Series is one letter, or empty for the default.');
    end if;
  end loop;

  -- Placements: the shape of each row (the rest is checked once racks and series are in place).
  for x in select * from jsonb_to_recordset(coalesce(p -> 'placements', '[]'))
           as t("row" int, rack text, col_from int, col_to int, category text) loop
    if upper(btrim(coalesce(x.rack, ''))) !~ '^VS-[A-Z][0-9]{1,2}$' then
      errs := errs || jsonb_build_object('sheet', 'Placements', 'row', x."row", 'message', 'Rack looks like VS-A1.');
    elsif x.col_from is null or x.col_to is null or x.col_from < 1 or x.col_from > x.col_to then
      errs := errs || jsonb_build_object('sheet', 'Placements', 'row', x."row",
                                         'message', 'From and to columns are numbers, the first no bigger than the last.');
    elsif not exists (select 1 from categories where slug = lower(btrim(coalesce(x.category, '')))) then
      errs := errs || jsonb_build_object('sheet', 'Placements', 'row', x."row", 'message',
                                         format('"%s" isn''t a category code. Find codes on the Categories sheet.', coalesce(x.category, '')));
    end if;
  end loop;

  if jsonb_array_length(errs) > 0 then
    return jsonb_build_object('ok', false, 'applied', false, 'errors', errs);
  end if;

  -- Make the changes inside a savepoint, check the placements against the result, and keep them only when asked and
  -- everything fits.
  begin
    for x in select * from jsonb_to_recordset(coalesce(p -> 'series', '[]')) as t("row" int, catalog text, series text) loop
      cat := (select id from categories where slug = lower(btrim(x.catalog)) and parent_id is null);
      if upper(btrim(coalesce(x.series, ''))) is distinct from
         (select series from store_series where store_id = p_store and catalog_id = cat) then
        if upper(btrim(coalesce(x.series, ''))) = '' then
          if exists (select 1 from store_series where store_id = p_store and catalog_id = cat) then
            delete from store_series where store_id = p_store and catalog_id = cat;
            series_changed := series_changed + 1;
          end if;
        elsif upper(btrim(x.series)) is distinct from _series_of(p_store, cat)
              or exists (select 1 from store_series where store_id = p_store and catalog_id = cat) then
          insert into store_series (store_id, catalog_id, series) values (p_store, cat, upper(btrim(x.series)))
          on conflict (store_id, catalog_id) do update set series = excluded.series;
          series_changed := series_changed + 1;
        end if;
      end if;
    end loop;

    for x in select * from jsonb_to_recordset(coalesce(p -> 'racks', '[]'))
             as t("row" int, series text, number int, columns int, levels int, positions int, capacity int) loop
      select * into r from store_racks where store_id = p_store and series = upper(btrim(x.series)) and number = x.number;
      if r.id is null then
        perform ops_add_rack(p_store, upper(btrim(x.series)), x.number, x.columns, x.levels, x.positions, x.capacity);
        added := added + 1;
      elsif r.bin_capacity <> x.capacity then
        update store_racks set bin_capacity = x.capacity where id = r.id;
        update store_locations set capacity = x.capacity where rack_id = r.id;
        resized := resized + 1;
      end if;
    end loop;

    delete from planogram_slots where store_id = p_store;
    for x in select * from jsonb_to_recordset(coalesce(p -> 'placements', '[]'))
             as t("row" int, rack text, col_from int, col_to int, category text) order by "row" loop
      m := regexp_match(upper(btrim(x.rack)), '^VS-([A-Z])([0-9]{1,2})$');
      select * into r from store_racks where store_id = p_store and series = m[1] and number = m[2]::int;
      cat := (select id from categories where slug = lower(btrim(x.category)));
      if r.id is null then
        errs := errs || jsonb_build_object('sheet', 'Placements', 'row', x."row",
                                           'message', format('%s isn''t a rack here. Add it on the Racks sheet.', upper(btrim(x.rack))));
      elsif _series_of(p_store, cat) is distinct from r.series then
        errs := errs || jsonb_build_object('sheet', 'Placements', 'row', x."row", 'message', format(
          '%s goes in the %s series, not on %s.', (select name from categories where id = cat),
          coalesce(_series_of(p_store, cat), 'no'), upper(btrim(x.rack))));
      elsif x.col_to > r.columns then
        errs := errs || jsonb_build_object('sheet', 'Placements', 'row', x."row",
                                           'message', format('%s has columns 1 to %s.', upper(btrim(x.rack)), r.columns));
      elsif exists (select 1 from planogram_slots where rack_id = r.id and col_from <= x.col_to and col_to >= x.col_from) then
        errs := errs || jsonb_build_object('sheet', 'Placements', 'row', x."row", 'message', format(
          'Columns %s–%s of %s overlap another row. One category per column.', x.col_from, x.col_to, upper(btrim(x.rack))));
      else
        insert into planogram_slots (store_id, category_id, rack_id, col_from, col_to) values (p_store, cat, r.id, x.col_from, x.col_to);
        placed := placed + 1;
      end if;
    end loop;

    if jsonb_array_length(errs) > 0 or not coalesce(p_apply, false) then
      raise exception 'IMPORT_UNDO';
    end if;
    done := true;
  exception when raise_exception then
    if sqlerrm <> 'IMPORT_UNDO' then
      raise;
    end if;
  end;

  if done then
    insert into audit_logs (actor_id, action, table_name, row_id, after)
    values (uid, 'planogram_import', 'stores', p_store::text, jsonb_build_object(
      'racks_added', added, 'racks_resized', resized, 'series_changed', series_changed, 'placements', placed));
  end if;
  return jsonb_build_object(
    'ok', jsonb_array_length(errs) = 0, 'applied', done, 'errors', errs,
    'summary', jsonb_build_object('racks_added', added, 'racks_resized', resized, 'series_changed', series_changed,
                                  'placements', placed,
                                  'placements_before', (select count(*) from planogram_slots where store_id = p_store)));
end $$;

-- Same as 20261019000048 apart from each category's code (slug), which the spreadsheet uses.
create or replace function public.ops_planogram(p_store uuid) returns jsonb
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
                     'id', c.id, 'slug', c.slug, 'name', c.name, 'parent', p.name, 'catalog', k.name, 'series', _series_of(p_store, c.id),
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

select public._apply_grants();
