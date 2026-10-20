-- Store variance, phase 6 (docs/variance-plan.md): Vestra Console. The central team sees every store's counts and
-- variances (by India, city, cluster or store, and by CC or VAR ID), decides what's still waiting as a store manager
-- would, reverses an approved count or damage with a reason (stock goes back and any charge is waived), and settles
-- disputed charges. The store functions keep their checks and now share the decision code with the console's.


create function public._count_decide(p_task uuid, p_action text, p_note text, p_uid uuid) returns void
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
                    v.on_hand, v.reserved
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

create function public._variance_decide(p_variance uuid, p_action text, p_note text, p_person uuid, p_amount bigint,
                                        p_uid uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := p_uid;
  v variances;
  why text := nullif(btrim(p_note), '');
  kind text;
  charge bigint;
  earning uuid;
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
  return;
end $$;

create function public._variance_json(p_variance uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  sid uuid;
  v variances;
begin
  select * into v from variances where id = p_variance;
  sid := v.store_id;
  if v.id is null then
    perform _fail('VARIANCE_NOT_FOUND', 'This variance isn''t one of your store''s.');
  end if;
  return to_jsonb(v) || jsonb_build_object(
    'store', (select jsonb_build_object('id', id, 'code', code, 'name', name) from stores where id = v.store_id),
    'shelf', (select code from store_locations where id = v.location_id),
    'count_code', (select code from count_tasks where id = v.count_task_id),
    'lines', (select coalesce(jsonb_agg(jsonb_build_object(
                'sku_id', s.id, 'title', p.title, 'size', s.size, 'colour', s.colour, 'colour_hex', s.colour_hex,
                'sku_code', s.sku_code, 'image', (select file_path from product_images where product_id = p.id order by sort limit 1),
                'category_slug', (select slug from categories where id = p.category_id),
                'expected', l.expected, 'counted', l.counted, 'change', l.change, 'unit_price', l.unit_price)
              order by l.change = 0, p.title, s.size), '[]')
              from variance_lines l join skus s on s.id = l.sku_id join products p on p.id = s.product_id
              where l.variance_id = v.id),
    'events', (select coalesce(jsonb_agg(jsonb_build_object(
                 'kind', e.kind, 'note', e.note, 'at', e.created_at,
                 'by', (select full_name from profiles where id = e.by_user)) order by e.id), '[]')
               from variance_events e where e.variance_id = v.id),
    'charged', (select jsonb_build_object('id', d.id, 'name', (select full_name from profiles where id = d.staff_id),
                                          'amount', d.amount, 'status', d.status, 'dispute_note', d.dispute_note)
                from staff_deductions d where d.variance_id = v.id limit 1),
    'default_charge', case when v.status = 'pending' and v.source <> 'cycle_count' then _damage_charge(v.id) end,
    'people', case when v.status = 'pending' and v.source <> 'cycle_count' then (
      select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'name', x.full_name, 'kind', x.kind) order by x.kind, x.full_name), '[]')
      from (select p.id, p.full_name, 'picker' as kind from profiles p where p.store_id = sid and p.role = any (_picker_roles())
            union all
            select p.id, p.full_name, 'rider' from profiles p join rider_profiles r on r.user_id = p.id
            where r.home_store_id = sid) x) end);
end $$;


-- Same as 20261020000056, its body now in _count_decide.
create or replace function public.store_count_decide(p_task uuid, p_action text, p_note text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['assistant_store_manager', 'store_manager']::user_role[]);
  t count_tasks := _count_task(p_task);
begin
  perform _count_decide(t.id, p_action, p_note, uid);
  return store_counts();
end $$;

-- Same as 20261020000058, its body now in _variance_decide.
create or replace function public.store_variance_decide(p_variance uuid, p_action text, p_note text default null,
                                                        p_person uuid default null, p_amount bigint default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['assistant_store_manager', 'store_manager']::user_role[]);
  v variances := _variance_of_store(p_variance);
begin
  perform _variance_decide(v.id, p_action, p_note, p_person, p_amount, uid);
  return store_variance(v.id);
end $$;

-- Same as 20261020000057, its body now in _variance_json.
create or replace function public.store_variance(p_variance uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _require(array['assistant_store_manager', 'store_manager']::user_role[]);
  if not exists (select 1 from variances where id = p_variance and store_id = my_store_id()) then
    perform _fail('VARIANCE_NOT_FOUND', 'This variance isn''t one of your store''s.');
  end if;
  return _variance_json(p_variance);
end $$;


-- Waive a charge (a rider's penalty is paid back in their earnings) or keep a disputed one.
create function public._charge_settle(p_charge uuid, p_waive boolean, p_note text, p_uid uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare d staff_deductions; vcode text;
begin
  select * into d from staff_deductions where id = p_charge for update;
  if d.id is null then
    perform _fail('CHARGE_NOT_FOUND', 'Unknown charge.');
  end if;
  vcode := (select code from variances where id = d.variance_id);
  if p_waive then
    if d.status not in ('charged', 'disputed') then
      perform _fail('CHARGE_SETTLED', 'This charge has been settled.');
    end if;
    if d.rider_earning_id is not null and d.amount > 0 then
      insert into rider_earnings (rider_id, kind, amount, note) values (d.staff_id, 'penalty', d.amount, format('Damage %s waived', vcode));
    end if;
  elsif d.status <> 'disputed' then
    perform _fail('NOT_DISPUTED', 'Only a disputed charge is kept or waived.');
  end if;
  update staff_deductions set status = case when p_waive then 'waived' else 'kept' end, decided_by = p_uid, decided_at = now()
  where id = d.id;
  insert into variance_events (variance_id, kind, by_user, note)
  values (d.variance_id, case when p_waive then 'waived' else 'kept' end, p_uid, p_note);
end $$;

-- Every store's variances in the last p_days (and any still waiting), with the stores' cities and clusters for the
-- page to group by, and staff charges for disputes and payroll.
-- shortcut: the newest 1000 variances only; page by date when stores raise more than that in p_days.
create function public.ops_variances(p_status text default null, p_source text default null, p_query text default null,
                                     p_days int default 30) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  since timestamptz := now() - make_interval(days => greatest(coalesce(p_days, 30), 1));
  term text := nullif(upper(btrim(p_query)), '');
begin
  perform _ops();
  return jsonb_build_object(
    'stores', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'code', s.code, 'name', s.name,
                                                            'city', _city_of(s), 'cluster', s.cluster) order by s.code), '[]')
               from stores s),
    'variances', (select coalesce(jsonb_agg(x order by x ->> 'created_at' desc), '[]') from (
      select jsonb_build_object(
        'id', v.id, 'code', v.code, 'store_id', v.store_id, 'source', v.source, 'status', v.status, 'note', v.note,
        'created_at', v.created_at, 'decided_at', v.decided_at,
        'shelf', (select code from store_locations where id = v.location_id),
        'count_code', (select code from count_tasks where id = v.count_task_id),
        'loss_pieces', v.loss_pieces, 'loss_value', v.loss_value, 'loss_cost', v.loss_cost,
        'gain_pieces', v.gain_pieces, 'gain_value', v.gain_value, 'gain_cost', v.gain_cost,
        'raised_by', (select full_name from profiles where id = v.raised_by),
        'decided_by', (select full_name from profiles where id = v.decided_by),
        'items', (select string_agg(distinct p.title, ', ' order by p.title) from variance_lines l join skus s on s.id = l.sku_id
                  join products p on p.id = s.product_id where l.variance_id = v.id and l.change <> 0),
        'charged', (select jsonb_build_object('name', (select full_name from profiles where id = d.staff_id),
                                              'amount', d.amount, 'status', d.status)
                    from staff_deductions d where d.variance_id = v.id limit 1)) as x
      from variances v
      where (v.created_at >= since or v.status = 'pending')
        and (p_status is null or v.status = p_status or (p_status = 'closed' and v.status <> 'pending'))
        and (p_source is null or v.source = p_source or (p_source = 'damage' and v.source like '%damage'))
        and (term is null or v.code = term or v.code like '%' || term
             or exists (select 1 from count_tasks t where t.id = v.count_task_id and (t.code = term or t.code like '%' || term))
             or exists (select 1 from variance_lines l join skus s on s.id = l.sku_id
                        where l.variance_id = v.id and upper(s.sku_code) = term))
      order by v.created_at desc limit 1000) y),
    'charges', (select coalesce(jsonb_agg(jsonb_build_object(
                  'id', d.id, 'variance_id', d.variance_id, 'code', v.code, 'store_id', v.store_id, 'staff_id', d.staff_id,
                  'name', p.full_name,
                  'role', case when exists (select 1 from rider_profiles r where r.user_id = d.staff_id) then 'rider' else 'store team' end,
                  'amount', d.amount, 'status', d.status, 'dispute_note', d.dispute_note, 'at', d.created_at,
                  'decided_at', d.decided_at) order by d.status <> 'disputed', d.created_at desc), '[]')
                from staff_deductions d join variances v on v.id = d.variance_id join profiles p on p.id = d.staff_id
                where d.created_at >= since or d.status = 'disputed'));
end $$;

create function public.ops_variance(p_variance uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  if not exists (select 1 from variances where id = p_variance) then
    perform _fail('VARIANCE_NOT_FOUND', 'Unknown variance.');
  end if;
  return _variance_json(p_variance);
end $$;

-- Decide a waiting variance as the store's manager would.
create function public.ops_variance_decide(p_variance uuid, p_action text, p_note text default null,
                                           p_person uuid default null, p_amount bigint default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops();
begin
  perform _variance_decide(p_variance, p_action, p_note, p_person, p_amount, uid);
  return _variance_json(p_variance);
end $$;

-- Undo an approved count or damage: stock goes back to what it was before, on the same shelf, and any charge is
-- waived. Fails if orders now need the pieces or the shelf no longer holds what the count added.
create function public.ops_variance_reverse(p_variance uuid, p_note text) returns jsonb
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
  for x in select l.sku_id, -l.change as d, i.on_hand, i.reserved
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
  for d in select id from staff_deductions where variance_id = v.id and status in ('charged', 'disputed') loop
    perform _charge_settle(d, true, 'Variance reversed', uid);
  end loop;
  return _variance_json(v.id);
end $$;

-- Settle a charge: waive it (any time it's open) or keep it (after a dispute).
create function public.ops_charge_decide(p_charge uuid, p_waive boolean, p_note text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops();
begin
  perform _charge_settle(p_charge, coalesce(p_waive, false), nullif(btrim(p_note), ''), uid);
  return (select to_jsonb(d) from staff_deductions d where id = p_charge);
end $$;

select public._apply_grants();
