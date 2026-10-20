-- Damage cases (docs/variance-plan.md, "Damage cases"). Charging a picker or rider for damage becomes a case: a store
-- manager or assistant raises it on approved damage or a written-off return, picks the person by their staff code,
-- charges a % of the selling price or a rupee amount (never more than the pieces' cost) and attaches 1 to 3 photos.
-- The person sees it under review and can reply once. Vestra Console decides whether it's genuine; only then is it
-- deducted (a rider's in their earnings, a picker's in their charges). Approving damage no longer charges anyone.
--
-- Every picker, manager and fleet coordinator gets an employee code (EMP-BAN01-001) and every rider a rider code
-- (RDR-PNQ-0001), kept when they move stores.

alter table public.profiles add column staff_code text unique;
create sequence public.rider_code_seq;

create function public._staff_code() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare n int;
begin
  if new.staff_code is null and new.store_id is not null
     and new.role in ('store_staff', 'assistant_store_manager', 'store_manager', 'fleet_coordinator') then
    insert into store_numbers (store_id, kind, last) values (new.store_id, 'EMP', 1)
    on conflict (store_id, kind) do update set last = store_numbers.last + 1
    returning last into n;
    new.staff_code := format('EMP-%s-%s',
                             (select replace(regexp_replace(code, '^[^-]+-', ''), '-', '') from stores where id = new.store_id),
                             lpad(n::text, 3, '0'));
  end if;
  return new;
end $$;
create trigger staff_code before insert or update of role, store_id on public.profiles
for each row execute function public._staff_code();

create function public._rider_code() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  update profiles set staff_code = format('RDR-%s-%s',
                                          coalesce((select split_part(code, '-', 1) from stores where id = new.home_store_id), 'VST'),
                                          lpad(nextval('rider_code_seq')::text, 4, '0'))
  where id = new.user_id and staff_code is null;
  return null;
end $$;
create trigger rider_code after insert on public.rider_profiles for each row execute function public._rider_code();

-- Codes for everyone already here, oldest first.
do $$
declare r record;
begin
  for r in select id from profiles where store_id is not null and staff_code is null order by created_at, id loop
    update profiles set store_id = store_id where id = r.id;  -- the staff_code trigger fills it in
  end loop;
  for r in select p.id, s.code from rider_profiles x join profiles p on p.id = x.user_id left join stores s on s.id = x.home_store_id
           where p.staff_code is null order by x.created_at, p.id loop
    update profiles set staff_code = format('RDR-%s-%s', coalesce(split_part(r.code, '-', 1), 'VST'), lpad(nextval('rider_code_seq')::text, 4, '0'))
    where id = r.id;
  end loop;
end $$;

alter table public.staff_deductions drop constraint staff_deductions_status_check;
alter table public.staff_deductions add constraint staff_deductions_status_check
  check (status in ('review', 'charged', 'rejected', 'waived', 'disputed', 'kept'));
alter table public.staff_deductions alter column status set default 'review';
alter table public.staff_deductions
  add column photos text[] not null default '{}',
  add column mode text check (mode in ('pct', 'amount')),
  add column pct numeric(5, 2),
  add column details text,
  add column raised_by uuid references public.profiles (id),
  add column reply_note text,
  add column replied_at timestamptz,
  add column decision_note text;
create index staff_deductions_review_idx on public.staff_deductions (status) where status = 'review';

alter table public.variance_events drop constraint variance_events_kind_check;
alter table public.variance_events add constraint variance_events_kind_check
  check (kind in ('raised', 'recounted', 'count_again', 'auto_approved', 'approved', 'declined', 'reversed', 'charged',
                  'disputed', 'waived', 'kept', 'settled', 'case_raised', 'replied', 'genuine', 'not_genuine'));

drop function public.my_charge_dispute(uuid, text);

-- Same as 20261020000059 apart from approving no longer charging anyone (a damage case does).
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
  perform set_config('vestra.stock_from', '', true);

  update variances set status = 'approved', decided_by = uid, decided_at = now(), note = coalesce(why, note) where id = v.id;
  insert into variance_events (variance_id, kind, by_user, note) values (v.id, 'approved', uid, why);
  return;
end $$;

-- Same as 20261020000059 apart from damage cases in place of the one charge, and staff codes.
create or replace function public._variance_json(p_variance uuid) returns jsonb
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
    'cases', (select coalesce(jsonb_agg(jsonb_build_object(
                  'id', d.id, 'status', d.status, 'amount', d.amount, 'mode', d.mode, 'pct', d.pct, 'photos', to_jsonb(d.photos),
                  'details', d.details, 'reply_note', d.reply_note, 'replied_at', d.replied_at, 'at', d.created_at,
                  'decided_at', d.decided_at, 'decision_note', d.decision_note,
                  'name', p.full_name, 'code', p.staff_code,
                  'role', case when exists (select 1 from rider_profiles r where r.user_id = d.staff_id) then 'rider' else 'store team' end,
                  'raised_by', (select full_name from profiles where id = d.raised_by)) order by d.created_at), '[]')
                from staff_deductions d join profiles p on p.id = d.staff_id where d.variance_id = v.id),
    'can_raise_case', v.status in ('approved', 'auto_approved') and v.loss_cost > 0 and (v.source like '%damage' or v.source = 'return_write_off'),
    'default_pct', coalesce(_cfg('damage_deduction_pct')::numeric, 50),
    'people', case when v.status in ('approved', 'auto_approved') and v.loss_cost > 0 and (v.source like '%damage' or v.source = 'return_write_off') then (
      select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'name', x.full_name, 'code', x.staff_code, 'kind', x.kind)
                                order by x.kind, x.staff_code), '[]')
      from (select p.id, p.full_name, p.staff_code, 'picker' as kind from profiles p where p.store_id = sid and p.role = any (_picker_roles())
            union all
            select p.id, p.full_name, p.staff_code, 'rider' from profiles p join rider_profiles r on r.user_id = p.id
            where r.home_store_id = sid) x) end);
end $$;

-- Same as 20261020000059 apart from cases under review coming first, with codes and details.
create or replace function public.ops_variances(p_status text default null, p_source text default null, p_query text default null,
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
                  'name', p.full_name, 'staff_code', p.staff_code, 'details', d.details, 'reply_note', d.reply_note,
                  'photos', cardinality(d.photos),
                  'role', case when exists (select 1 from rider_profiles r where r.user_id = d.staff_id) then 'rider' else 'store team' end,
                  'amount', d.amount, 'status', d.status, 'dispute_note', d.dispute_note, 'at', d.created_at,
                  'decided_at', d.decided_at) order by d.status <> 'review', d.created_at desc), '[]')
                from staff_deductions d join variances v on v.id = d.variance_id join profiles p on p.id = d.staff_id
                where d.created_at >= since or d.status = 'review'));
end $$;

-- Same as 20261020000059 apart from also dropping cases still under review.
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
  for d in select id from staff_deductions where variance_id = v.id and status in ('charged', 'disputed', 'review') loop
    perform _charge_settle(d, true, 'Variance reversed', uid);
  end loop;
  return _variance_json(v.id);
end $$;

-- Same as 20261020000059 apart from cases under review (dropped, never deducted) and the decision note.
create or replace function public._charge_settle(p_charge uuid, p_waive boolean, p_note text, p_uid uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare d staff_deductions; vcode text;
begin
  select * into d from staff_deductions where id = p_charge for update;
  if d.id is null then
    perform _fail('CHARGE_NOT_FOUND', 'Unknown charge.');
  end if;
  vcode := (select code from variances where id = d.variance_id);
  if p_waive then
    if d.status not in ('charged', 'disputed', 'review') then
      perform _fail('CHARGE_SETTLED', 'This charge has been settled.');
    end if;
    if d.rider_earning_id is not null and d.amount > 0 then
      insert into rider_earnings (rider_id, kind, amount, note) values (d.staff_id, 'penalty', d.amount, format('Damage %s waived', vcode));
    end if;
  elsif d.status <> 'disputed' then
    perform _fail('NOT_DISPUTED', 'Only a disputed charge is kept or waived.');
  end if;
  -- A case still under review was never deducted: it's dropped as not genuine.
  update staff_deductions set status = case when not p_waive then 'kept' when d.status = 'review' then 'rejected' else 'waived' end,
                              decided_by = p_uid, decided_at = now(), decision_note = p_note
  where id = d.id;
  insert into variance_events (variance_id, kind, by_user, note)
  values (d.variance_id, case when not p_waive then 'kept' when d.status = 'review' then 'not_genuine' else 'waived' end, p_uid, p_note);
end $$;

-- Same as 20261020000058 apart from counting only deducted cases as charged.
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
                    where v.store_id = sid and d.status = 'charged' and d.created_at > now() - interval '30 days'),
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

-- Raise a damage case: who (on this store's team or one of its riders), a % of the selling price or a rupee amount
-- (paise) up to the pieces' cost, 1 to 3 photos uploaded to the "damage" bucket, and what happened.
create function public.store_case_raise(p_variance uuid, p_person uuid, p_photos text[], p_details text,
                                        p_pct numeric default null, p_amount bigint default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['assistant_store_manager', 'store_manager']::user_role[]);
  v variances := _variance_of_store(p_variance);
  why text := nullif(btrim(p_details), '');
  kind text;
  charge bigint;
  who profiles;
begin
  if not (v.status in ('approved', 'auto_approved') and v.loss_cost > 0
          and (v.source like '%damage' or v.source = 'return_write_off')) then
    perform _fail('CANT_RAISE', 'Raise a case on approved damage or a written-off return.');
  end if;
  kind := case when exists (select 1 from profiles where id = p_person and store_id = v.store_id and role = any (_picker_roles()))
               then 'picker'
               when exists (select 1 from rider_profiles where user_id = p_person and home_store_id = v.store_id) then 'rider' end;
  if kind is null then
    perform _fail('PERSON_NOT_FOUND', 'Pick someone on this store''s team or one of its riders.');
  end if;
  if (p_pct is null) = (p_amount is null) then
    perform _fail('BAD_CHARGE', 'Charge by % or by ₹.');
  end if;
  if p_pct is not null and (p_pct <= 0 or p_pct > 100) then
    perform _fail('BAD_CHARGE', 'Pick a % from 1 to 100.');
  end if;
  charge := coalesce(p_amount, round(v.loss_value * p_pct / 100));
  if charge <= 0 or charge > v.loss_cost then
    perform _fail('BAD_AMOUNT', format('Charge up to ₹%s, the pieces'' cost.', to_char(v.loss_cost / 100.0, 'FM999999990.00')));
  end if;
  if coalesce(cardinality(p_photos), 0) not between 1 and 3 or exists (select 1 from unnest(p_photos) f where not _own_file(f)) then
    perform _fail('PHOTOS_NEEDED', 'Add 1 to 3 photos of the damage.');
  end if;
  if why is null then
    perform _fail('DETAILS_NEEDED', 'Say what happened.');
  end if;
  if exists (select 1 from staff_deductions where variance_id = v.id and staff_id = p_person) then
    perform _fail('CASE_EXISTS', 'There''s already a case against this person for this variance.');
  end if;

  select * into who from profiles where id = p_person;
  insert into staff_deductions (variance_id, staff_id, amount, status, photos, mode, pct, details, raised_by)
  values (v.id, p_person, charge, 'review', p_photos, case when p_pct is null then 'amount' else 'pct' end, p_pct, why, uid);
  if v.source = 'shelf_damage' then
    update variances set source = kind || '_damage' where id = v.id;
  end if;
  insert into variance_events (variance_id, kind, by_user, note)
  values (v.id, 'case_raised', uid, format('%s %s · ₹%s · %s', who.staff_code, who.full_name, to_char(charge / 100.0, 'FM999999990.00'), why));
  return store_variance(v.id);
end $$;

-- My damage cases, newest first: under review (I can reply once), charged, not genuine or waived.
create or replace function public.my_charges() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare uid uuid := _require(array['rider', 'store_staff', 'assistant_store_manager', 'store_manager']::user_role[]);
begin
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'id', d.id, 'code', v.code, 'amount', d.amount, 'status', d.status, 'at', d.created_at, 'details', d.details,
    'photos', to_jsonb(d.photos), 'reply_note', d.reply_note, 'decision_note', d.decision_note,
    'can_reply', d.status = 'review' and d.reply_note is null,
    'staff_code', (select staff_code from profiles where id = uid),
    'store', (select name from stores where id = v.store_id),
    'item', (select jsonb_build_object('title', p.title, 'size', s.size, 'colour', s.colour, 'colour_hex', s.colour_hex,
                                       'pieces', -l.change,
                                       'image', (select file_path from product_images where product_id = p.id order by sort limit 1))
             from variance_lines l join skus s on s.id = l.sku_id join products p on p.id = s.product_id
             where l.variance_id = v.id and l.change < 0 limit 1)) order by d.created_at desc), '[]')
    from staff_deductions d join variances v on v.id = d.variance_id where d.staff_id = uid);
end $$;

-- Give my side of a case under review, once.
create function public.my_case_reply(p_case uuid, p_note text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider', 'store_staff', 'assistant_store_manager', 'store_manager']::user_role[]);
  d staff_deductions;
  why text := nullif(btrim(p_note), '');
begin
  select * into d from staff_deductions where id = p_case and staff_id = uid for update;
  if d.id is null then
    perform _fail('CHARGE_NOT_FOUND', 'This isn''t one of your cases.');
  end if;
  if d.status <> 'review' then
    perform _fail('CASE_DECIDED', 'Vestra has already decided this case.');
  end if;
  if d.reply_note is not null then
    perform _fail('ALREADY_REPLIED', 'You can reply to a case once.');
  end if;
  if why is null then
    perform _fail('NOTE_NEEDED', 'Say what happened from your side.');
  end if;
  update staff_deductions set reply_note = why, replied_at = now() where id = d.id;
  insert into variance_events (variance_id, kind, by_user, note) values (d.variance_id, 'replied', uid, why);
  return my_charges();
end $$;

-- Vestra Console decides a case: genuine (deducted now; a rider's in their earnings) or not genuine (dropped).
create function public.ops_case_decide(p_case uuid, p_genuine boolean, p_note text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _ops();
  d staff_deductions;
  why text := nullif(btrim(p_note), '');
  earning uuid;
begin
  select * into d from staff_deductions where id = p_case for update;
  if d.id is null then
    perform _fail('CHARGE_NOT_FOUND', 'Unknown case.');
  end if;
  if d.status <> 'review' then
    perform _fail('CASE_DECIDED', 'This case has been decided.');
  end if;
  if p_genuine is null then
    perform _fail('BAD_ACTION', 'Genuine or not genuine.');
  end if;
  if p_genuine and exists (select 1 from rider_profiles where user_id = d.staff_id) then
    insert into rider_earnings (rider_id, kind, amount, note)
    values (d.staff_id, 'penalty', -d.amount, format('Damage %s', (select code from variances where id = d.variance_id)))
    returning id into earning;
  end if;
  update staff_deductions set status = case when p_genuine then 'charged' else 'rejected' end, rider_earning_id = earning,
                              decided_by = uid, decided_at = now(), decision_note = why
  where id = d.id;
  insert into variance_events (variance_id, kind, by_user, note)
  values (d.variance_id, case when p_genuine then 'genuine' else 'not_genuine' end, uid, why);
  return _variance_json(d.variance_id);
end $$;

-- Who may open a damage photo: whoever uploaded it, Vestra ops, the person the case is against, and the managers of
-- the case's store. Used by storage (production policy and the local server).
create function public.can_see_damage_photo(p_path text) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(split_part(p_path, '/', 1) = auth.uid()::text, false) or is_ops()
    or exists (select 1 from staff_deductions d join variances v on v.id = d.variance_id
               where p_path = any (d.photos)
                 and (d.staff_id = auth.uid()
                      or exists (select 1 from profiles me where me.id = auth.uid() and me.store_id = v.store_id
                                 and me.role in ('assistant_store_manager', 'store_manager'))))
$$;

select public._apply_grants();
