-- Vestra Picker, phase 3 (docs/picker-app-plan.pdf): PNA, product not available.
--
-- A picker who can't find an item marks it PNA. The shelf is flagged (which raises a missing-at-pick variance that the
-- shelf's count settles) and, if another shelf holds the item, the picker is sent there. If no shelf has it, the
-- missing pieces are cancelled: the order line shrinks (so packing, dispatch and invoices count only what's going),
-- the reservation is released, the order's total drops, anything already paid for them is refunded, and the customer
-- is told. Every piece cancelled is the whole order: it's cancelled and refunded. Each loss also opens a store ticket to
-- Store operations asking where the stock went; if Vestra approves it, the store manager and assistant store manager
-- each get a warning.

create table public.order_item_cancellations (
  id bigint generated always as identity primary key,
  order_id uuid not null references public.orders (id),
  sku_id uuid not null references public.skus (id),
  qty int not null check (qty > 0),
  unit_price bigint not null,
  reason text not null,
  refund_id uuid references public.refunds (id),
  by_user uuid references public.profiles (id),
  at timestamptz not null default now()
);
create index order_item_cancellations_order_idx on public.order_item_cancellations (order_id);
alter table public.order_item_cancellations enable row level security;

drop function public.floor_not_on_shelf(uuid, uuid, text);  -- PNA (floor_pna) replaces it

alter table public.store_tickets add column source text not null default 'manual' check (source in ('manual', 'pna'));

create table public.staff_warnings (
  id uuid primary key default gen_random_uuid(),
  store_id uuid not null references public.stores (id),
  staff_id uuid not null references public.profiles (id),
  ticket_id uuid references public.store_tickets (id),
  reason text not null,
  by_user uuid references public.profiles (id),
  created_at timestamptz not null default now(),
  unique (ticket_id, staff_id)
);
create index staff_warnings_staff_idx on public.staff_warnings (staff_id, created_at desc);
alter table public.staff_warnings enable row level security;

-- Cancels p_qty pieces of an item in an order being picked because the store doesn't have them. Returns whether the
-- whole order was cancelled.
create function public._pna_cancel(p_order uuid, p_sku uuid, p_qty int) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
declare
  o orders;
  i order_items;
  left_pieces int;
  before bigint;
  rid uuid;
begin
  select * into o from orders where id = p_order for update;
  select * into i from order_items where order_id = o.id and sku_id = p_sku for update;
  if i.id is null or p_qty < 1 or p_qty > i.qty then
    perform _fail('BAD_QTY', 'That many pieces aren''t on this order.');
  end if;
  left_pieces := (select sum(qty) from order_items where order_id = o.id) - p_qty;

  if left_pieces = 0 then
    perform _cancel(o.id, array['confirmed', 'picking']::order_status[], 'Not available at the store');
    insert into order_item_cancellations (order_id, sku_id, qty, unit_price, reason, by_user)
    values (o.id, p_sku, p_qty, i.unit_price, 'pna', auth.uid());
    return true;
  end if;

  if p_qty = i.qty then
    delete from order_items where id = i.id;
  else
    update order_items set qty = qty - p_qty, updated_at = now() where id = i.id;
  end if;
  update inventory set reserved = reserved - p_qty where store_id = o.store_id and sku_id = p_sku;
  before := o.total;
  update orders set subtotal = subtotal - i.unit_price * p_qty,
                    total = greatest(subtotal - i.unit_price * p_qty + delivery_fee - discount, 0)
  where id = o.id
  returning * into o;
  if o.payment_status = 'paid' then
    rid := _refund(o.id, least(before - o.total, _refundable(o.id)), 'Item not available');
  end if;
  insert into order_item_cancellations (order_id, sku_id, qty, unit_price, reason, refund_id, by_user)
  values (o.id, p_sku, p_qty, i.unit_price, 'pna', rid, auth.uid());
  perform _order_event(o.id, 'item_cancelled', jsonb_build_object('sku_id', p_sku, 'qty', p_qty, 'reason', 'pna'));
  perform _notify(o.customer_id, 'item_unavailable', 'An item wasn''t available',
                  format('%s × %s from %s wasn''t available and was taken off your order. %s',
                         p_qty, (select p.title from skus s join products p on p.id = s.product_id where s.id = p_sku), o.order_no,
                         case when rid is not null then 'Your refund has started.' else 'You pay less at the door.' end),
                  jsonb_build_object('order_id', o.id));
  return false;
end $$;

-- The picker marks an item not available (after confirming in the app). p_missing is how many pieces they still
-- need. Another shelf has it: they're sent there. None has: those pieces are cancelled and a ticket opened.
create function public.floor_pna(p_order uuid, p_sku uuid, p_shelf text, p_missing int) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  o orders := _my_pick(p_order);
  next_shelf text;
  whole boolean;
  tcode text;
begin
  if o.status <> 'picking' then
    perform _fail('NOT_PICKING', 'Start picking this order first.');
  end if;
  if nullif(btrim(p_shelf), '') is not null
     and exists (select 1 from shelf_stock ss where ss.location_id = _shelf_id(o.store_id, p_shelf) and ss.sku_id = p_sku) then
    perform picker_not_on_shelf(o.id, p_sku, p_shelf);
  end if;
  select code into next_shelf from store_locations where id = (_pick_order(o.store_id, p_sku))[1];
  if next_shelf is not null then
    return jsonb_build_object('result', 'moved', 'shelf', next_shelf, 'me', floor_me());
  end if;

  whole := _pna_cancel(o.id, p_sku, p_missing);
  insert into store_tickets (code, store_id, team, reason, sku_id, qty, order_id, details, raised_by, source)
  values (_store_number(o.store_id, 'TKT'), o.store_id, 'store_ops', 'missing', p_sku, p_missing, o.id,
          format('Not found on any shelf while picking %s; %s piece%s cancelled for the customer. Where did the stock go?',
                 o.order_no, p_missing, case when p_missing = 1 then '' else 's' end),
          auth.uid(), 'pna')
  returning code into tcode;
  return jsonb_build_object('result', case when whole then 'order_cancelled' else 'item_cancelled' end, 'ticket', tcode,
                            'me', floor_me());
end $$;

-- Same as 20261020000062 apart from warnings for an approved PNA loss.
create or replace function public.ops_store_ticket_decide(p_ticket uuid, p_approve boolean, p_note text) returns jsonb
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
  -- An approved PNA loss is the store's responsibility: a warning for its manager and assistant manager.
  if p_approve and t.source = 'pna' then
    insert into staff_warnings (store_id, staff_id, ticket_id, reason, by_user)
    select t.store_id, p.id, t.id, format('Stock lost (%s): %s', t.code, why), uid
    from profiles p where p.store_id = t.store_id and p.role in ('store_manager', 'assistant_store_manager')
    on conflict (ticket_id, staff_id) do nothing;
  end if;
  return _store_ticket_json(t.id);
end $$;

-- Same as 20261020000062 apart from where the ticket came from and its warnings.
create or replace function public._store_ticket_json(p_ticket uuid) returns jsonb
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
    'decided_by', (select full_name from profiles where id = t.decided_by),
    'source', t.source,
    'warnings', (select coalesce(jsonb_agg(jsonb_build_object('name', p.full_name, 'code', p.staff_code, 'role', p.role)
                                           order by p.full_name), '[]')
                 from staff_warnings w join profiles p on p.id = w.staff_id where w.ticket_id = t.id))
  from store_tickets t join stores st on st.id = t.store_id join skus s on s.id = t.sku_id join products p on p.id = s.product_id
  where t.id = p_ticket
$$;

select public._apply_grants();
