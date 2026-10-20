-- Store variance, phase 5b (docs/variance-plan.md): variances that raise themselves, and charges people can see and
-- dispute.
--
-- Pieces damaged on arrival and returns written off each get a variance, already settled (stock never had them). A
-- picker finding an item missing from its shelf opens a variance that the shelf's next count settles, taking that
-- count's outcome. Pickers and riders see what they've been charged for damage and can dispute a charge once, with a
-- note; Vestra's central team decides disputes.

alter table public.variance_events drop constraint variance_events_kind_check;
alter table public.variance_events add constraint variance_events_kind_check
  check (kind in ('raised', 'recounted', 'count_again', 'auto_approved', 'approved', 'declined', 'reversed', 'charged',
                  'disputed', 'waived', 'kept', 'settled'));

-- A settled variance from lines given as [{sku_id, expected, counted}], for things that already happened.
create function public._variance_settled(p_store uuid, p_source text, p_ref uuid, p_lines jsonb, p_note text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare vid uuid;
begin
  insert into variances (code, store_id, source, status, ref_id, raised_by, decided_at, note)
  values (_store_number(p_store, 'VAR'), p_store, p_source, 'auto_approved', p_ref, auth.uid(), now(), p_note)
  returning id into vid;
  insert into variance_lines (variance_id, sku_id, expected, counted, unit_price, unit_cost)
  select vid, s.id, x.expected, x.counted, s.price, round(s.price * (1 - b.commission_pct / 100))
  from jsonb_to_recordset(p_lines) as x(sku_id uuid, expected int, counted int)
  join skus s on s.id = x.sku_id join products p on p.id = s.product_id join brands b on b.id = p.brand_id;
  perform _variance_totals(vid);
  insert into variance_events (variance_id, kind, by_user, note) values (vid, 'auto_approved', auth.uid(), p_note);
end $$;

create function public._shipment_damage_variance() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare lines jsonb;
begin
  select jsonb_agg(jsonb_build_object('sku_id', sku_id, 'expected', qty_received + qty_damaged, 'counted', qty_received))
  into lines from inbound_items where shipment_id = new.id and qty_damaged > 0;
  if lines is not null then
    perform _variance_settled(new.store_id, 'receiving_damage', new.id, lines,
                              format('Damaged on arrival from %s', (select name from brands where id = new.brand_id)));
  end if;
  return null;
end $$;
create trigger shipment_damage_variance after update of status on public.inbound_shipments
for each row when (old.status = 'notified' and new.status = 'received') execute function public._shipment_damage_variance();

create function public._return_write_off_variance() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare lines jsonb; o orders;
begin
  select * into o from orders where id = new.order_id;
  select jsonb_agg(jsonb_build_object('sku_id', i.sku_id, 'expected', ri.qty, 'counted', 0))
  into lines from return_items ri join order_items i on i.id = ri.order_item_id
  where ri.return_id = new.id and ri.grade = 'write_off';
  if lines is not null then
    perform _variance_settled(o.store_id, 'return_write_off', new.id, lines, format('Return on order %s written off', o.order_no));
  end if;
  return null;
end $$;
create trigger return_write_off_variance after update of status on public.returns
for each row when (old.status = 'requested' and new.status <> 'requested') execute function public._return_write_off_variance();

-- A picker flagging an item missing from a shelf opens a variance (one per shelf and item while it's open).
create function public._missing_at_pick_variance() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare l store_locations; vid uuid;
begin
  select * into l from store_locations where id = new.location_id;
  if exists (select 1 from variances v join variance_lines x on x.variance_id = v.id
             where v.location_id = l.id and v.source = 'missing_at_pick' and v.status = 'pending' and x.sku_id = new.sku_id) then
    return null;
  end if;
  insert into variances (code, store_id, source, location_id, raised_by, note)
  values (_store_number(l.store_id, 'VAR'), l.store_id, 'missing_at_pick', l.id, new.flagged_by,
          format('Not found on %s while picking. The shelf''s count settles it.', l.code))
  returning id into vid;
  insert into variance_lines (variance_id, sku_id, expected, counted, unit_price, unit_cost)
  select vid, s.id, new.qty, new.qty, s.price, round(s.price * (1 - b.commission_pct / 100))
  from skus s join products p on p.id = s.product_id join brands b on b.id = p.brand_id where s.id = new.sku_id;
  insert into variance_events (variance_id, kind, by_user, note) values (vid, 'raised', new.flagged_by, 'Not found while picking');
  return null;
end $$;
create trigger missing_at_pick_variance after update of flagged_at on public.shelf_stock
for each row when (old.flagged_at is null and new.flagged_at is not null) execute function public._missing_at_pick_variance();

-- The shelf's count settles its open missing-at-pick variances: they take the count's outcome and point to its
-- variance. Runs after count_status_variance (triggers fire by name), so the count's variance exists.
create function public._count_settles_missing() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare c variances; m record;
begin
  select * into c from variances where count_task_id = new.id;
  for m in select v.id, x.sku_id from variances v join variance_lines x on x.variance_id = v.id
           where v.location_id = new.location_id and v.source = 'missing_at_pick' and v.status = 'pending' loop
    update variance_lines l set counted = l.expected + coalesce(
             (select change from variance_lines where variance_id = c.id and sku_id = m.sku_id), 0)
    where l.variance_id = m.id;
    perform _variance_totals(m.id);
    update variances set status = c.status, decided_by = c.decided_by, decided_at = now(),
                         note = format('Settled by count %s (%s).', new.code, c.code)
    where id = m.id;
    insert into variance_events (variance_id, kind, by_user, note)
    values (m.id, 'settled', c.decided_by, format('Count %s, %s: %s', new.code, c.code, replace(c.status, '_', ' ')));
  end loop;
  return null;
end $$;
create trigger count_variance_settles_missing after update of status on public.count_tasks
for each row when (old.status is distinct from new.status and new.status = 'done' and new.outcome is not null)
execute function public._count_settles_missing();

-- What I've been charged for damage, newest first.
create function public.my_charges() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare uid uuid := _require(array['rider', 'store_staff', 'assistant_store_manager', 'store_manager']::user_role[]);
begin
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'id', d.id, 'code', v.code, 'amount', d.amount, 'status', d.status, 'at', d.created_at, 'note', v.note,
    'dispute_note', d.dispute_note, 'can_dispute', d.status = 'charged',
    'store', (select name from stores where id = v.store_id),
    'item', (select jsonb_build_object('title', p.title, 'size', s.size, 'colour', s.colour, 'colour_hex', s.colour_hex,
                                       'pieces', -l.change,
                                       'image', (select file_path from product_images where product_id = p.id order by sort limit 1))
             from variance_lines l join skus s on s.id = l.sku_id join products p on p.id = s.product_id
             where l.variance_id = v.id and l.change < 0 limit 1)) order by d.created_at desc), '[]')
    from staff_deductions d join variances v on v.id = d.variance_id where d.staff_id = uid);
end $$;

-- Dispute a charge, once, saying why. Vestra's central team then waives or keeps it.
create function public.my_charge_dispute(p_charge uuid, p_note text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider', 'store_staff', 'assistant_store_manager', 'store_manager']::user_role[]);
  d staff_deductions;
  why text := nullif(btrim(p_note), '');
begin
  select * into d from staff_deductions where id = p_charge and staff_id = uid for update;
  if d.id is null then
    perform _fail('CHARGE_NOT_FOUND', 'This isn''t one of your charges.');
  end if;
  if d.status <> 'charged' then
    perform _fail('ALREADY_DISPUTED', 'You can dispute a charge once.');
  end if;
  if why is null then
    perform _fail('NOTE_NEEDED', 'Say why the charge is wrong.');
  end if;
  update staff_deductions set status = 'disputed', dispute_note = why, disputed_at = now() where id = d.id;
  insert into variance_events (variance_id, kind, by_user, note) values (d.variance_id, 'disputed', uid, why);
  return my_charges();
end $$;

-- Same as 20261020000057 apart from missing-at-pick variances not counting as waiting (a count settles them).
create or replace function public.store_variances(p_status text default null, p_source text default null, p_query text default null)
returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  sid uuid;
  term text := nullif(upper(btrim(p_query)), '');
begin
  perform _require(array['assistant_store_manager', 'store_manager']::user_role[]);
  sid := my_store_id();
  return jsonb_build_object(
    'waiting', (select count(*) from variances where store_id = sid and status = 'pending' and source <> 'missing_at_pick'),
    'loss_30d', (select coalesce(sum(loss_value), 0) from variances
                 where store_id = sid and status = 'approved' and decided_at > now() - interval '30 days'),
    'gain_30d', (select coalesce(sum(gain_value), 0) from variances
                 where store_id = sid and status = 'approved' and decided_at > now() - interval '30 days'),
    'charged_30d', (select coalesce(sum(d.amount), 0) from staff_deductions d join variances v on v.id = d.variance_id
                    where v.store_id = sid and d.status <> 'waived' and d.created_at > now() - interval '30 days'),
    'variances', (select coalesce(jsonb_agg(x order by x ->> 'created_at' desc), '[]') from (
      select jsonb_build_object(
        'id', v.id, 'code', v.code, 'source', v.source, 'status', v.status, 'created_at', v.created_at,
        'shelf', (select code from store_locations where id = v.location_id),
        'count_code', (select code from count_tasks where id = v.count_task_id),
        'loss_pieces', v.loss_pieces, 'loss_value', v.loss_value, 'gain_pieces', v.gain_pieces, 'gain_value', v.gain_value,
        'raised_by', (select full_name from profiles where id = v.raised_by),
        'decided_by', (select full_name from profiles where id = v.decided_by),
        'items', (select string_agg(distinct p.title, ', ' order by p.title) from variance_lines l join skus s on s.id = l.sku_id
                  join products p on p.id = s.product_id where l.variance_id = v.id and l.change <> 0),
        'charged', (select jsonb_build_object('name', (select full_name from profiles where id = d.staff_id),
                                              'amount', d.amount, 'status', d.status)
                    from staff_deductions d where d.variance_id = v.id limit 1)) as x
      from variances v
      where v.store_id = sid
        and (p_status is null or v.status = p_status or (p_status = 'closed' and v.status <> 'pending'))
        and (p_source is null or v.source = p_source or (p_source = 'damage' and v.source like '%damage'))
        and (term is null or v.code = term or v.code like '%' || term
             or exists (select 1 from count_tasks t where t.id = v.count_task_id and (t.code = term or t.code like '%' || term))
             or exists (select 1 from variance_lines l join skus s on s.id = l.sku_id
                        where l.variance_id = v.id and upper(s.sku_code) = term))
      order by v.created_at desc limit 200) y));
end $$;

-- Same as 20261020000057 apart from leaving missing-at-pick variances to the shelf's count.
create or replace function public.store_variance_decide(p_variance uuid, p_action text, p_note text default null,
                                             p_person uuid default null, p_amount bigint default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['assistant_store_manager', 'store_manager']::user_role[]);
  v variances := _variance_of_store(p_variance);
  why text := nullif(btrim(p_note), '');
  kind text;
  charge bigint;
  earning uuid;
  x record;
begin
  if v.source = 'cycle_count' then
    perform store_count_decide(v.count_task_id, p_action, p_note);
    return store_variance(v.id);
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
    return store_variance(v.id);
  end if;

  if p_person is not null then
    kind := case when exists (select 1 from profiles where id = p_person and store_id = v.store_id and role = any (_picker_roles()))
                 then 'picker'
                 when exists (select 1 from rider_profiles where user_id = p_person and home_store_id = v.store_id) then 'rider' end;
    if kind is null then
      perform _fail('PERSON_NOT_FOUND', 'Charge someone on this store''s team or one of its riders.');
    end if;
    charge := coalesce(p_amount, _damage_charge(v.id));
    if charge < 0 or charge > v.loss_cost then
      perform _fail('BAD_AMOUNT', format('Charge from ₹0 to ₹%s, the pieces'' cost.', round(v.loss_cost / 100.0)));
    end if;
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
  perform set_config('vestra.stock_from', '', true);

  update variances set status = 'approved', decided_by = uid, decided_at = now(), note = coalesce(why, note),
                       source = case kind when 'picker' then 'picker_damage' when 'rider' then 'rider_damage' else source end
  where id = v.id;
  insert into variance_events (variance_id, kind, by_user, note) values (v.id, 'approved', uid, why);
  if kind is not null then
    if kind = 'rider' and charge > 0 then
      insert into rider_earnings (rider_id, kind, amount, note)
      values (p_person, 'penalty', -charge, format('Damage %s', v.code))
      returning id into earning;
    end if;
    insert into staff_deductions (variance_id, staff_id, amount, rider_earning_id) values (v.id, p_person, charge, earning);
    insert into variance_events (variance_id, kind, by_user, note)
    values (v.id, 'charged', uid, format('%s charged ₹%s', (select full_name from profiles where id = p_person),
                                         to_char(charge / 100.0, 'FM999999990.00')));
  end if;
  return store_variance(v.id);
end $$;

select public._apply_grants();
