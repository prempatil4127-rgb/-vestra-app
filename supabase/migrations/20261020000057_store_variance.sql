-- Store variance, phase 5a (docs/variance-plan.md): the Store variance page and damage.
--
-- Anyone at the store can report pieces damaged on a shelf. That raises a variance waiting for the store manager or
-- assistant store manager. Approving takes the pieces out of stock and can charge whoever damaged them, a picker or a
-- rider: by default damage_deduction_pct of the selling price, never more than the pieces' cost, and the approver may
-- set any amount from 0 to the cost. A rider's charge also lands in their earnings as a penalty. Declining keeps stock,
-- with a reason. Count variances are decided here too, the same as on the Cycle counts page.

create function public._variance_totals(p_variance uuid) returns void
language sql security definer set search_path = public, extensions as $$
  update variances v set
    loss_pieces = x.lp, loss_value = x.lv, loss_cost = x.lc, gain_pieces = x.gp, gain_value = x.gv, gain_cost = x.gc
  from (select coalesce(sum(-change) filter (where change < 0), 0) as lp,
               coalesce(sum(-change * unit_price) filter (where change < 0), 0) as lv,
               coalesce(sum(-change * unit_cost) filter (where change < 0), 0) as lc,
               coalesce(sum(change) filter (where change > 0), 0) as gp,
               coalesce(sum(change * unit_price) filter (where change > 0), 0) as gv,
               coalesce(sum(change * unit_cost) filter (where change > 0), 0) as gc
        from variance_lines where variance_id = p_variance) x
  where v.id = p_variance
$$;

-- What a damage charge comes to unless the approver sets it: a share of the price, at most the cost.
create function public._damage_charge(p_variance uuid) returns bigint
language sql stable security definer set search_path = public, extensions as $$
  select least(round(loss_value * coalesce(_cfg('damage_deduction_pct')::numeric, 50) / 100), loss_cost)::bigint
  from variances where id = p_variance
$$;

create function public._variance_of_store(p_variance uuid) returns public.variances
language plpgsql security definer set search_path = public, extensions as $$
declare v variances;
begin
  select * into v from variances where id = p_variance and store_id = my_store_id() for update;
  if v.id is null then
    perform _fail('VARIANCE_NOT_FOUND', 'This variance isn''t one of your store''s.');
  end if;
  return v;
end $$;

-- Report pieces of an item damaged on a shelf. Returns the new variance's ID.
create function public.store_damage_report(p_sku uuid, p_shelf text, p_qty int, p_note text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  sid uuid := my_store_id();
  loc uuid := _shelf_id(sid, p_shelf);
  here int;
  vid uuid;
  vcode text;
begin
  if loc is null or (select kind from store_locations where id = loc) = 'packed' then
    perform _fail('SHELF_NOT_FOUND', 'Pick the shelf the pieces are on.');
  end if;
  here := coalesce((select qty from shelf_stock where location_id = loc and sku_id = p_sku), 0);
  if p_qty is null or p_qty <= 0 or p_qty > here then
    perform _fail('BAD_QTY', format('Enter 1 to %s: that many are on %s.', here, upper(btrim(p_shelf))));
  end if;
  insert into variances (code, store_id, source, location_id, raised_by, note)
  values (_store_number(sid, 'VAR'), sid, 'shelf_damage', loc, uid, nullif(btrim(p_note), ''))
  returning id, code into vid, vcode;
  insert into variance_lines (variance_id, sku_id, expected, counted, unit_price, unit_cost)
  select vid, s.id, here, here - p_qty, s.price, round(s.price * (1 - b.commission_pct / 100))
  from skus s join products p on p.id = s.product_id join brands b on b.id = p.brand_id where s.id = p_sku;
  perform _variance_totals(vid);
  insert into variance_events (variance_id, kind, by_user, note) values (vid, 'raised', uid, nullif(btrim(p_note), ''));
  return jsonb_build_object('id', vid, 'code', vcode);
end $$;

-- The store's variances, newest first, filtered by status ('pending', 'approved', 'declined', 'closed' for all but
-- pending), source, and an ID (VAR or CC) or item code.
create function public.store_variances(p_status text default null, p_source text default null, p_query text default null)
returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  sid uuid;
  term text := nullif(upper(btrim(p_query)), '');
begin
  perform _require(array['assistant_store_manager', 'store_manager']::user_role[]);
  sid := my_store_id();
  return jsonb_build_object(
    'waiting', (select count(*) from variances where store_id = sid and status = 'pending'),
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

-- One variance: its items with photos, its history, any charge, and for a pending damage the people it can be
-- charged to and the default charge.
create function public.store_variance(p_variance uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  sid uuid;
  v variances;
begin
  perform _require(array['assistant_store_manager', 'store_manager']::user_role[]);
  sid := my_store_id();
  select * into v from variances where id = p_variance and store_id = sid;
  if v.id is null then
    perform _fail('VARIANCE_NOT_FOUND', 'This variance isn''t one of your store''s.');
  end if;
  return to_jsonb(v) || jsonb_build_object(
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
    'charged', (select jsonb_build_object('name', (select full_name from profiles where id = d.staff_id),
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

-- Decide a pending variance. Counts take 'approve', 'decline' or 'count_again' as on the Cycle counts page. Damage
-- takes 'approve' (pieces leave stock; p_person is charged p_amount, or the default charge when it's null) or
-- 'decline' (a note is required).
create function public.store_variance_decide(p_variance uuid, p_action text, p_note text default null,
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
