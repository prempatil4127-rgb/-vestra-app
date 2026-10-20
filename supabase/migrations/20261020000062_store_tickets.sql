-- Tickets (docs/variance-plan.md, "Tickets"). A store manager or assistant raises a ticket about what really happened
-- with a product: the central team it goes to, what happened (damaged, torn, missing, used, customer not genuine,
-- something else), the product and pieces, optionally a VAR ID or an order number, optionally the rider or picker
-- responsible (by code) and then optionally a charge (% of the selling price or ₹, never more than the pieces' cost),
-- 1 to 3 photos and details. A rider or picker named on it can reply once. Vestra Console approves (any charge is
-- deducted then; a rider's in their earnings) or rejects it, with a note, and can waive a deduction later.
--
-- Damage cases become tickets: the table is renamed and widened, and existing cases carry over.

alter table public.staff_deductions rename to store_tickets;
alter index public.staff_deductions_staff_idx rename to store_tickets_staff_idx;
alter table public.store_tickets drop constraint staff_deductions_status_check;
alter table public.store_tickets alter column variance_id drop not null, alter column staff_id drop not null,
                          alter column amount drop not null;
alter table public.store_tickets
  add column code text unique,
  add column store_id uuid references public.stores (id),
  add column team text check (team in ('store_ops', 'rider_ops', 'customer_support', 'finance')),
  add column reason text check (reason in ('damaged', 'torn', 'missing', 'used', 'customer_not_genuine', 'other')),
  add column sku_id uuid references public.skus (id),
  add column qty int check (qty > 0),
  add column order_id uuid references public.orders (id);

-- Existing cases: their store, the damaged item, rider cases to rider operations, and the new statuses.
do $$
declare t record;
begin
  for t in select d.id, v.store_id from store_tickets d join variances v on v.id = d.variance_id order by d.created_at, d.id loop
    update store_tickets set code = _store_number(t.store_id, 'TKT'), store_id = t.store_id where id = t.id;
  end loop;
end $$;
update store_tickets d set team = case when exists (select 1 from rider_profiles r where r.user_id = d.staff_id) then 'rider_ops' else 'store_ops' end,
                     reason = 'damaged',
                     sku_id = x.sku_id, qty = x.qty,
                     status = case d.status when 'review' then 'open' when 'disputed' then 'open'
                                            when 'charged' then 'approved' when 'kept' then 'approved' else d.status end
from (select distinct on (variance_id) variance_id, sku_id, greatest(-change, 1) as qty
      from variance_lines order by variance_id, change) x
where x.variance_id = d.variance_id;

alter table public.store_tickets alter column code set not null, alter column store_id set not null, alter column team set not null,
                          alter column reason set not null, alter column sku_id set not null, alter column qty set not null,
                          alter column status set default 'open';
alter table public.store_tickets add constraint store_tickets_status_check check (status in ('open', 'approved', 'rejected', 'waived'));
alter table public.store_tickets add constraint store_tickets_charge_needs_person check (amount is null or staff_id is not null);
drop index public.staff_deductions_review_idx;
create index store_tickets_store_idx on public.store_tickets (store_id, created_at desc);
create index store_tickets_open_idx on public.store_tickets (status) where status = 'open';

drop function public.store_case_raise(uuid, uuid, text[], text, numeric, bigint);
drop function public.my_case_reply(uuid, text);
drop function public.ops_case_decide(uuid, boolean, text);
drop function public.ops_charge_decide(uuid, boolean, text);
drop function public._charge_settle(uuid, boolean, text, uuid);

-- What pieces of an item cost Vestra (the brand's share of the price), the most a ticket can charge.
create function public._piece_cost(p_sku uuid) returns bigint
language sql stable security definer set search_path = public, extensions as $$
  select round(s.price * (1 - b.commission_pct / 100))::bigint
  from skus s join products p on p.id = s.product_id join brands b on b.id = p.brand_id where s.id = p_sku
$$;

-- A ticket as every screen shows it.
create function public._store_ticket_json(p_ticket uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object(
    'id', t.id, 'code', t.code, 'status', t.status, 'team', t.team, 'reason', t.reason, 'qty', t.qty,
    'amount', t.amount, 'mode', t.mode, 'pct', t.pct, 'photos', to_jsonb(t.photos), 'details', t.details,
    'reply_note', t.reply_note, 'replied_at', t.replied_at, 'decision_note', t.decision_note,
    'at', t.created_at, 'decided_at', t.decided_at,
    'can_reply', t.status = 'open' and t.staff_id is not null and t.reply_note is null,
    'store', jsonb_build_object('id', st.id, 'code', st.code, 'name', st.name),
    'product', jsonb_build_object('sku_id', s.id, 'title', p.title, 'size', s.size, 'colour', s.colour,
                                  'colour_hex', s.colour_hex, 'sku_code', s.sku_code, 'price', s.price,
                                  'category_slug', (select slug from categories where id = p.category_id),
                                  'image', (select file_path from product_images where product_id = p.id order by sort limit 1)),
    'max_charge', _piece_cost(t.sku_id) * t.qty,
    'variance', (select jsonb_build_object('id', v.id, 'code', v.code) from variances v where v.id = t.variance_id),
    'order_no', (select order_no from orders where id = t.order_id),
    'person', (select jsonb_build_object('id', x.id, 'name', x.full_name, 'code', x.staff_code,
                                         'role', case when exists (select 1 from rider_profiles r where r.user_id = x.id)
                                                      then 'rider' else 'store team' end)
               from profiles x where x.id = t.staff_id),
    'raised_by', (select full_name from profiles where id = t.raised_by),
    'decided_by', (select full_name from profiles where id = t.decided_by))
  from store_tickets t join stores st on st.id = t.store_id join skus s on s.id = t.sku_id join products p on p.id = s.product_id
  where t.id = p_ticket
$$;

-- Close a ticket because its variance was reversed or central waives it: an open one is rejected (never deducted),
-- an approved one waived (a rider is paid back in their earnings).
create function public._store_ticket_close(p_ticket uuid, p_uid uuid, p_note text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare t store_tickets;
begin
  select * into t from store_tickets where id = p_ticket for update;
  if t.status not in ('open', 'approved') then
    perform _fail('TICKET_CLOSED', 'This ticket is already closed.');
  end if;
  if t.status = 'approved' and t.rider_earning_id is not null and t.amount > 0 then
    insert into rider_earnings (rider_id, kind, amount, note) values (t.staff_id, 'penalty', t.amount, format('Ticket %s waived', t.code));
  end if;
  update store_tickets set status = case t.status when 'open' then 'rejected' else 'waived' end, decided_by = p_uid,
                     decided_at = now(), decision_note = p_note
  where id = t.id;
  if t.variance_id is not null then
    insert into variance_events (variance_id, kind, by_user, note)
    values (t.variance_id, case t.status when 'open' then 'not_genuine' else 'waived' end, p_uid, format('%s: %s', t.code, p_note));
  end if;
end $$;

-- Same as 20261020000060 apart from the variance's tickets in place of its cases.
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
    'tickets', (select coalesce(jsonb_agg(_store_ticket_json(t.id) order by t.created_at), '[]') from store_tickets t where t.variance_id = v.id),
    'can_raise_ticket', v.status <> 'pending' or v.source = 'missing_at_pick');
end $$;

-- Same as 20261020000060 apart from ticket counts in place of charges (tickets have their own page).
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
        'tickets', (select count(*) from store_tickets t where t.variance_id = v.id)) as x
      from variances v
      where (v.created_at >= since or v.status = 'pending')
        and (p_status is null or v.status = p_status or (p_status = 'closed' and v.status <> 'pending'))
        and (p_source is null or v.source = p_source or (p_source = 'damage' and v.source like '%damage'))
        and (term is null or v.code = term or v.code like '%' || term
             or exists (select 1 from count_tasks t where t.id = v.count_task_id and (t.code = term or t.code like '%' || term))
             or exists (select 1 from variance_lines l join skus s on s.id = l.sku_id
                        where l.variance_id = v.id and upper(s.sku_code) = term))
      order by v.created_at desc limit 1000) y));
end $$;

-- Same as 20261020000060 apart from reading tickets.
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
    'charged_30d', (select coalesce(sum(amount), 0) from store_tickets
                    where store_id = sid and status = 'approved' and decided_at > now() - interval '30 days'),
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
        'charged', (select jsonb_build_object('name', (select full_name from profiles where id = d.staff_id), 'code', d.code,
                                              'amount', d.amount, 'status', d.status)
                    from store_tickets d where d.variance_id = v.id and d.amount is not null limit 1)) as x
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

-- Same as 20261020000060 apart from closing the variance's tickets.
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
  for d in select id from store_tickets where variance_id = v.id and status in ('open', 'approved') loop
    perform _store_ticket_close(d, uid, 'Variance reversed');
  end loop;
  return _variance_json(v.id);
end $$;

-- Store Console ------------------------------------------------------------------------------------------------------

-- The people a ticket can name (the store's team and its riders, by code), and what a piece of p_sku costs (the cap
-- on a charge).
create function public.store_ticket_people(p_sku uuid default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare sid uuid;
begin
  perform _require(array['assistant_store_manager', 'store_manager']::user_role[]);
  sid := my_store_id();
  return jsonb_build_object(
    'default_pct', coalesce(_cfg('damage_deduction_pct')::numeric, 50),
    'piece_cost', case when p_sku is not null then _piece_cost(p_sku) end,
    'piece_price', (select price from skus where id = p_sku),
    'people', (select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'name', x.full_name, 'code', x.staff_code, 'kind', x.kind)
                                         order by x.kind, x.staff_code), '[]')
               from (select p.id, p.full_name, p.staff_code, 'picker' as kind from profiles p
                     where p.store_id = sid and p.role = any (_picker_roles())
                     union all
                     select p.id, p.full_name, p.staff_code, 'rider' from profiles p join rider_profiles r on r.user_id = p.id
                     where r.home_store_id = sid) x));
end $$;

-- Raise a ticket. A charge (p_pct of the selling price, or p_amount in paise) needs a person and stays within the
-- pieces' cost. Photos are 1 to 3 files the raiser uploaded to the "damage" bucket.
create function public.store_ticket_raise(p_team text, p_reason text, p_sku uuid, p_qty int, p_photos text[], p_details text,
                                          p_variance uuid default null, p_order_no text default null, p_person uuid default null,
                                          p_pct numeric default null, p_amount bigint default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['assistant_store_manager', 'store_manager']::user_role[]);
  sid uuid := my_store_id();
  why text := nullif(btrim(p_details), '');
  oid uuid;
  kind text;
  cost bigint;
  charge bigint;
  tid uuid;
  tcode text;
  v variances;
begin
  if p_team is null or p_team not in ('store_ops', 'rider_ops', 'customer_support', 'finance') then
    perform _fail('BAD_TEAM', 'Pick the team the ticket goes to.');
  end if;
  if p_reason is null or p_reason not in ('damaged', 'torn', 'missing', 'used', 'customer_not_genuine', 'other') then
    perform _fail('BAD_REASON', 'Pick what happened.');
  end if;
  if not exists (select 1 from skus where id = p_sku) then
    perform _fail('ITEM_NOT_FOUND', 'Scan or pick the item.');
  end if;
  if p_qty is null or p_qty < 1 then
    perform _fail('BAD_QTY', 'Enter how many pieces.');
  end if;
  if p_variance is not null then
    v := _variance_of_store(p_variance);
  end if;
  if nullif(btrim(p_order_no), '') is not null then
    select id into oid from orders where order_no = upper(btrim(p_order_no)) and store_id = sid;
    if oid is null then
      perform _fail('ORDER_NOT_FOUND', 'That order isn''t one of this store''s.');
    end if;
  end if;
  if p_person is not null then
    kind := case when exists (select 1 from profiles where id = p_person and store_id = sid and role = any (_picker_roles())) then 'picker'
                 when exists (select 1 from rider_profiles where user_id = p_person and home_store_id = sid) then 'rider' end;
    if kind is null then
      perform _fail('PERSON_NOT_FOUND', 'Pick someone on this store''s team or one of its riders.');
    end if;
  end if;
  if p_pct is not null or p_amount is not null then
    if p_person is null then
      perform _fail('CHARGE_NEEDS_PERSON', 'Pick the rider or picker to charge.');
    end if;
    if p_pct is not null and p_amount is not null then
      perform _fail('BAD_CHARGE', 'Charge by % or by ₹.');
    end if;
    if p_pct is not null and (p_pct <= 0 or p_pct > 100) then
      perform _fail('BAD_CHARGE', 'Pick a % from 1 to 100.');
    end if;
    cost := _piece_cost(p_sku) * p_qty;
    charge := coalesce(p_amount, round((select price from skus where id = p_sku) * p_qty * p_pct / 100));
    if charge <= 0 or charge > cost then
      perform _fail('BAD_AMOUNT', format('Charge up to ₹%s, the pieces'' cost.', to_char(cost / 100.0, 'FM999999990.00')));
    end if;
  end if;
  if coalesce(cardinality(p_photos), 0) not between 1 and 3 or exists (select 1 from unnest(p_photos) f where not _own_file(f)) then
    perform _fail('PHOTOS_NEEDED', 'Add 1 to 3 photos.');
  end if;
  if why is null then
    perform _fail('DETAILS_NEEDED', 'Say what happened.');
  end if;
  if p_variance is not null and p_person is not null
     and exists (select 1 from store_tickets where variance_id = p_variance and staff_id = p_person) then
    perform _fail('TICKET_EXISTS', 'There''s already a ticket on this variance for this person.');
  end if;

  insert into store_tickets (code, store_id, team, reason, sku_id, qty, variance_id, order_id, staff_id, amount, mode, pct,
                       photos, details, raised_by)
  values (_store_number(sid, 'TKT'), sid, p_team, p_reason, p_sku, p_qty, p_variance, oid, p_person, charge,
          case when charge is null then null when p_pct is null then 'amount' else 'pct' end, p_pct, p_photos, why, uid)
  returning id, code into tid, tcode;
  if v.id is not null then
    if v.source = 'shelf_damage' and kind is not null then
      update variances set source = kind || '_damage' where id = v.id;
    end if;
    insert into variance_events (variance_id, kind, by_user, note) values (v.id, 'case_raised', uid, format('Ticket %s: %s', tcode, why));
  end if;
  return _store_ticket_json(tid);
end $$;

-- The store's tickets, open first, then newest. p_status: 'open', 'closed' (anything decided) or null for all.
create function public.store_ticket_list(p_status text default null, p_query text default null) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare sid uuid; term text := nullif(upper(btrim(p_query)), '');
begin
  perform _require(array['assistant_store_manager', 'store_manager']::user_role[]);
  sid := my_store_id();
  return jsonb_build_object(
    'open', (select count(*) from store_tickets where store_id = sid and status = 'open'),
    'tickets', (select coalesce(jsonb_agg(_store_ticket_json(t.id) order by t.status = 'open' desc, t.created_at desc), '[]')
                from (select t.* from store_tickets t
                      left join variances v on v.id = t.variance_id left join orders o on o.id = t.order_id
                      left join profiles p on p.id = t.staff_id join skus s on s.id = t.sku_id
                      where t.store_id = sid
                        and (p_status is null or t.status = p_status or (p_status = 'closed' and t.status <> 'open'))
                        and (term is null or t.code = term or t.code like '%' || term or v.code = term or o.order_no = term
                             or p.staff_code = term or upper(s.sku_code) = term)
                      order by t.status = 'open' desc, t.created_at desc limit 200) t));
end $$;

create function public.store_ticket(p_ticket uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _require(array['assistant_store_manager', 'store_manager']::user_role[]);
  if not exists (select 1 from store_tickets where id = p_ticket and store_id = my_store_id()) then
    perform _fail('TICKET_NOT_FOUND', 'This ticket isn''t one of your store''s.');
  end if;
  return _store_ticket_json(p_ticket);
end $$;

-- Riders and pickers --------------------------------------------------------------------------------------------------

-- Tickets that name me, newest first, with my code.
create or replace function public.my_charges() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare uid uuid := _require(array['rider', 'store_staff', 'assistant_store_manager', 'store_manager']::user_role[]);
begin
  return jsonb_build_object(
    'staff_code', (select staff_code from profiles where id = uid),
    'tickets', (select coalesce(jsonb_agg(_store_ticket_json(id) order by created_at desc), '[]') from store_tickets where staff_id = uid));
end $$;

-- Give my side of an open ticket, once.
create function public.my_store_ticket_reply(p_ticket uuid, p_note text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider', 'store_staff', 'assistant_store_manager', 'store_manager']::user_role[]);
  t store_tickets;
  why text := nullif(btrim(p_note), '');
begin
  select * into t from store_tickets where id = p_ticket and staff_id = uid for update;
  if t.id is null then
    perform _fail('TICKET_NOT_FOUND', 'This isn''t one of your store_tickets.');
  end if;
  if t.status <> 'open' then
    perform _fail('TICKET_CLOSED', 'Vestra has already decided this ticket.');
  end if;
  if t.reply_note is not null then
    perform _fail('ALREADY_REPLIED', 'You can reply to a ticket once.');
  end if;
  if why is null then
    perform _fail('NOTE_NEEDED', 'Say what happened from your side.');
  end if;
  update store_tickets set reply_note = why, replied_at = now() where id = t.id;
  if t.variance_id is not null then
    insert into variance_events (variance_id, kind, by_user, note) values (t.variance_id, 'replied', uid, format('%s: %s', t.code, why));
  end if;
  return my_charges();
end $$;

-- Vestra Console ------------------------------------------------------------------------------------------------------

-- Every ticket in the last p_days and every open one, with the stores (to group by city or cluster) and counts by team.
-- shortcut: the newest 1000 tickets only; page by date when the period holds more.
create function public.ops_store_tickets(p_status text default null, p_team text default null, p_reason text default null,
                                   p_query text default null, p_days int default 30) returns jsonb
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
    'open_by_team', (select coalesce(jsonb_object_agg(team, n), '{}')
                     from (select team, count(*) as n from store_tickets where status = 'open' group by team) x),
    'tickets', (select coalesce(jsonb_agg(_store_ticket_json(t.id) order by t.status = 'open' desc, t.created_at desc), '[]')
                from (select t.* from store_tickets t
                      left join variances v on v.id = t.variance_id left join orders o on o.id = t.order_id
                      left join profiles p on p.id = t.staff_id join skus s on s.id = t.sku_id
                      where (t.created_at >= since or t.status = 'open')
                        and (p_status is null or t.status = p_status or (p_status = 'closed' and t.status <> 'open'))
                        and (p_team is null or t.team = p_team)
                        and (p_reason is null or t.reason = p_reason)
                        and (term is null or t.code = term or t.code like '%' || term or v.code = term or o.order_no = term
                             or p.staff_code = term or upper(s.sku_code) = term)
                      order by t.status = 'open' desc, t.created_at desc limit 1000) t));
end $$;

create function public.ops_store_ticket(p_ticket uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  if not exists (select 1 from store_tickets where id = p_ticket) then
    perform _fail('TICKET_NOT_FOUND', 'Unknown ticket.');
  end if;
  return _store_ticket_json(p_ticket);
end $$;

-- Approve (genuine: any charge is deducted now, a rider's in their earnings) or reject (not genuine) an open ticket.
create function public.ops_store_ticket_decide(p_ticket uuid, p_approve boolean, p_note text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _ops();
  t store_tickets;
  why text := nullif(btrim(p_note), '');
  earning uuid;
begin
  select * into t from store_tickets where id = p_ticket for update;
  if t.id is null then
    perform _fail('TICKET_NOT_FOUND', 'Unknown ticket.');
  end if;
  if t.status <> 'open' then
    perform _fail('TICKET_CLOSED', 'This ticket has been decided.');
  end if;
  if p_approve is null then
    perform _fail('BAD_ACTION', 'Approve or reject.');
  end if;
  if why is null then
    perform _fail('NOTE_NEEDED', 'Say why.');
  end if;
  if p_approve and t.amount > 0 and exists (select 1 from rider_profiles where user_id = t.staff_id) then
    insert into rider_earnings (rider_id, kind, amount, note) values (t.staff_id, 'penalty', -t.amount, format('Ticket %s', t.code))
    returning id into earning;
  end if;
  update store_tickets set status = case when p_approve then 'approved' else 'rejected' end, rider_earning_id = earning,
                     decided_by = uid, decided_at = now(), decision_note = why
  where id = t.id;
  if t.variance_id is not null then
    insert into variance_events (variance_id, kind, by_user, note)
    values (t.variance_id, case when p_approve then 'genuine' else 'not_genuine' end, uid, format('%s: %s', t.code, why));
  end if;
  return _store_ticket_json(t.id);
end $$;

-- Waive an approved ticket's deduction.
create function public.ops_store_ticket_waive(p_ticket uuid, p_note text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops(); why text := nullif(btrim(p_note), '');
begin
  if why is null then
    perform _fail('NOTE_NEEDED', 'Say why.');
  end if;
  if not exists (select 1 from store_tickets where id = p_ticket and status = 'approved' and amount > 0) then
    perform _fail('NOTHING_TO_WAIVE', 'Only an approved ticket with a charge can be waived.');
  end if;
  perform _store_ticket_close(p_ticket, uid, why);
  return _store_ticket_json(p_ticket);
end $$;

-- Same as 20261020000060 apart from reading tickets: whoever uploaded the photo, Vestra ops, the person a ticket with
-- it names, and the managers of that ticket's store.
create or replace function public.can_see_damage_photo(p_path text) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(split_part(p_path, '/', 1) = auth.uid()::text, false) or is_ops()
    or exists (select 1 from store_tickets t
               where p_path = any (t.photos)
                 and (t.staff_id = auth.uid()
                      or exists (select 1 from profiles me where me.id = auth.uid() and me.store_id = t.store_id
                                 and me.role in ('assistant_store_manager', 'store_manager'))))
$$;

select public._apply_grants();
