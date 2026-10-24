-- Vestra Picker: extra pieces found on a shelf go to the store manager to approve, like damage does. The picker says
-- which shelf and how many; that raises a 'shelf_excess' variance on the Store Console's Variance page, and approving
-- it adds the pieces to stock on that shelf. Declining leaves stock as it was.

alter table public.variances drop constraint variances_source_check;
alter table public.variances add constraint variances_source_check
  check (source in ('cycle_count', 'shelf_damage', 'receiving_damage', 'return_write_off', 'missing_at_pick',
                    'picker_damage', 'rider_damage', 'shelf_excess'));

-- Ask the manager to add extra pieces found on a shelf. Returns the new variance's ID.
create function public.floor_excess_request(p_sku uuid, p_shelf text, p_qty int, p_note text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  sid uuid := my_store_id();
  loc uuid := _shelf_id(sid, p_shelf);
  here int;
  vid uuid;
  vcode text;
begin
  if loc is null or (select kind from store_locations where id = loc) <> 'shelf' then
    perform _fail('SHELF_NOT_FOUND', 'Scan the shelf the extra pieces are on.');
  end if;
  if not exists (select 1 from skus where id = p_sku) then
    perform _fail('SKU_NOT_FOUND', 'Unknown item.');
  end if;
  if p_qty is null or p_qty <= 0 or p_qty > 50 then
    perform _fail('BAD_QTY', 'Enter 1 to 50 pieces.');
  end if;
  here := coalesce((select qty from shelf_stock where location_id = loc and sku_id = p_sku), 0);
  insert into variances (code, store_id, source, location_id, raised_by, note)
  values (_store_number(sid, 'VAR'), sid, 'shelf_excess', loc, uid, nullif(btrim(p_note), ''))
  returning id, code into vid, vcode;
  insert into variance_lines (variance_id, sku_id, expected, counted, unit_price, unit_cost)
  select vid, s.id, here, here + p_qty, s.price, round(s.price * (1 - b.commission_pct / 100))
  from skus s join products p on p.id = s.product_id join brands b on b.id = p.brand_id where s.id = p_sku;
  perform _variance_totals(vid);
  insert into variance_events (variance_id, kind, by_user, note) values (vid, 'raised', uid, nullif(btrim(p_note), ''));
  return jsonb_build_object('id', vid, 'code', vcode);
end $$;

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
  for x in select l.sku_id, -l.change as qty, i.on_hand, i.reserved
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

select public._apply_grants();
