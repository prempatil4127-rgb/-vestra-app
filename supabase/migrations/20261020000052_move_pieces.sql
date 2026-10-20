-- Move shelf, by the piece: with p_items ([{sku_id, qty}]) only those items move, and only that many pieces of each.
-- Same as 20261020000051 otherwise.

drop function public.store_move_shelf(text, text, boolean);

create function public.store_move_shelf(p_from text, p_to text default null, p_apply boolean default false,
                                        p_items jsonb default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  sid uuid;
  f uuid;
  t uuid;
  x record;
  dest uuid;
  n int;
  left_ int;
  first_dest text;
  moved jsonb := '[]';
  stayed jsonb := '[]';
  done boolean := false;
begin
  perform _require(_picker_roles());
  sid := my_store_id();
  f := _shelf_id(sid, p_from);
  if f is null or (select kind from store_locations where id = f) = 'packed' then
    perform _fail('SHELF_NOT_FOUND', 'No shelf with this code.');
  end if;
  -- Chosen items: each one on this shelf, with no more pieces than it has here.
  if p_items is not null then
    if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
      perform _fail('NO_ITEMS', 'Choose at least one item to move.');
    end if;
    for x in select r.sku_id, r.qty, coalesce((select qty from shelf_stock where location_id = f and sku_id = r.sku_id), 0) as here
             from jsonb_to_recordset(p_items) as r(sku_id uuid, qty int) loop
      if x.qty is null or x.qty < 1 then
        perform _fail('BAD_QTY', 'Move at least one piece of each item you chose.');
      end if;
      if x.qty > x.here then
        perform _fail('NOT_ENOUGH_HERE', format('Only %s of %s on %s.', x.here,
          coalesce((select p.title || ' · ' || s.size from skus s join products p on p.id = s.product_id where s.id = x.sku_id), 'that item'),
          (select code from store_locations where id = f)));
      end if;
    end loop;
  end if;
  if nullif(btrim(coalesce(p_to, '')), '') is not null then
    t := _shelf_id(sid, p_to);
    if t is null or (select kind from store_locations where id = t) = 'packed' then
      perform _fail('SHELF_NOT_FOUND', format('No shelf called %s.', upper(btrim(p_to))));
    end if;
    if t = f then
      perform _fail('SAME_SHELF', 'Pick a different shelf to move to.');
    end if;
  end if;

  begin
    for x in select ss.sku_id, ss.qty, p.title || ' · ' || s.size || ' · ' || s.colour as item
             from shelf_stock ss join skus s on s.id = ss.sku_id join products p on p.id = s.product_id
             where ss.location_id = f and ss.qty > 0
               and (p_items is null or ss.sku_id in (select (e ->> 'sku_id')::uuid from jsonb_array_elements(p_items) e))
             order by p.title, s.size loop
      left_ := coalesce((select sum((e ->> 'qty')::int) from jsonb_array_elements(p_items) e
                         where (e ->> 'sku_id')::uuid = x.sku_id)::int, x.qty);
      first_dest := null;
      while left_ > 0 loop
        dest := coalesce(t, _putaway_bin(sid, x.sku_id));
        if dest is null then
          stayed := stayed || jsonb_build_object('item', x.item, 'qty', left_,
                                                 'why', 'No free bin for its category on the planogram');
          exit;
        end if;
        if dest = f then
          stayed := stayed || jsonb_build_object('item', x.item, 'qty', left_, 'why', 'Already in its bin');
          exit;
        end if;
        if (select rack_id from store_locations where id = dest) is not null then
          if not _bin_takes(sid, x.sku_id, dest) then
            stayed := stayed || jsonb_build_object('item', x.item, 'qty', left_, 'why',
                                                   format('Doesn''t belong on %s', (select code from store_locations where id = dest)));
            exit;
          end if;
          n := least(left_, _bin_room(dest));
          if n <= 0 then
            stayed := stayed || jsonb_build_object('item', x.item, 'qty', left_, 'why',
                                                   format('%s is full', (select code from store_locations where id = dest)));
            exit;
          end if;
        else
          n := left_;
        end if;
        perform _loc_move(sid, x.sku_id, f, dest, n, 'move');
        moved := moved || jsonb_build_object('item', x.item, 'qty', n, 'to', (select code from store_locations where id = dest));
        first_dest := coalesce(first_dest, (select code from store_locations where id = dest));
        left_ := left_ - n;
      end loop;
      -- All of it left this shelf: if it was the item's pick face, the new place is.
      if left_ = 0 and not exists (select 1 from shelf_stock where location_id = f and sku_id = x.sku_id and qty > 0) then
        update inventory set bin_code = first_dest
        where store_id = sid and sku_id = x.sku_id and upper(bin_code) = (select code from store_locations where id = f);
      end if;
    end loop;
    if not coalesce(p_apply, false) then
      raise exception 'MOVE_PREVIEW';
    end if;
    done := true;
  exception when raise_exception then
    if sqlerrm <> 'MOVE_PREVIEW' then
      raise;
    end if;
  end;

  return jsonb_build_object('from', (select code from store_locations where id = f), 'applied', done,
                            'moved', moved, 'stayed', stayed);
end $$;

select public._apply_grants();
