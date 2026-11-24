-- Out-of-stock substitutes. A picker who can't find an item on any shelf can, instead of dropping it (PNA), offer the
-- customer a substitute from the same store: the same product in another size or colour first, then the same category
-- and brand within 20% of the price, then the same category; in stock for the whole line, and not already on the order.
-- The customer has substitute_wait_s (180) to answer:
--   yes: the substitute's stock is reserved (or, if it just sold out, the item is dropped), the original's released,
--        the line swapped and the bill recomputed;
--   no, or no answer in time: the item is dropped exactly as PNA drops it (refund, notice, whole order if it was all).
-- Money: a prepaid order (paid online, even if partly refunded since, or already paid) only gets substitutes at the same or a lower price, and the
-- difference is refunded through _refund, like PNA; we never ask a prepaid customer for more money mid-pick. A
-- pay-at-door order may take a dearer substitute: the customer sees the price and the bill at the door goes up.
-- The lost stock opens the PNA ticket when the substitute is offered, whatever the answer. Overdue offers are settled
-- whenever the picker or customer looks (floor_substitute_status, substitute_offers, respond_substitute) and by the
-- minute picker_check job, so picking never waits more than substitute_wait_s.

insert into app_config (key, value, is_public) values ('substitute_wait_s', '180', false) on conflict (key) do nothing;

create table public.order_substitutes (
  id bigint generated always as identity primary key,
  order_id uuid not null references public.orders (id) on delete cascade,
  item_id uuid references public.order_items (id) on delete set null,
  from_sku uuid not null references public.skus (id),
  from_price bigint not null,
  to_sku uuid not null references public.skus (id),
  to_price bigint not null check (to_price > 0),
  qty int not null check (qty > 0),
  status text not null default 'proposed' check (status in ('proposed', 'accepted', 'declined', 'expired', 'sold_out')),
  expires_at timestamptz not null,
  proposed_by uuid references public.profiles (id),
  refund_id uuid references public.refunds (id),
  created_at timestamptz not null default now(),
  resolved_at timestamptz
);
create unique index order_substitutes_one_open on public.order_substitutes (item_id) where status = 'proposed';
create index order_substitutes_order_idx on public.order_substitutes (order_id);
create index order_substitutes_due_idx on public.order_substitutes (expires_at) where status = 'proposed';
alter table public.order_substitutes enable row level security;

-- The order, for its picker or a manager of its store. p_picking: it must be being picked.
create function public._sub_order(p_order uuid, p_picking boolean) returns public.orders
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  o orders;
begin
  select * into o from orders where id = p_order and store_id = my_store_id();
  if o.id is null then
    perform _fail('ORDER_NOT_FOUND', 'This order isn''t for your store.');
  end if;
  if o.picker_id is distinct from uid
     and not exists (select 1 from profiles where id = uid and role in ('store_manager', 'assistant_store_manager')) then
    perform _fail('NOT_YOUR_ORDER', 'This order was given to someone else. Pull down to refresh.');
  end if;
  if p_picking and o.status <> 'picking' then
    perform _fail('NOT_PICKING', 'Start picking this order first.');
  end if;
  return o;
end $$;

-- Every allowed substitute for an order line, best first.
create function public._sub_candidates(p_item uuid)
returns table (sku_id uuid, tier int, price bigint, available int)
language sql stable security definer set search_path = public, extensions as $$
  select s.id,
         case when s.product_id = it.product_id then 1
              when p.brand_id = it.brand_id and s.price between it.unit_price * 0.8 and it.unit_price * 1.2 then 2
              else 3 end,
         s.price, v.on_hand - v.reserved
  from (select i.order_id, i.sku_id, i.qty, i.unit_price, o.store_id, (o.payment_method = 'online' or o.payment_status = 'paid') as prepaid,
               k.product_id, pp.category_id, pp.brand_id
        from order_items i join orders o on o.id = i.order_id join skus k on k.id = i.sku_id
        join products pp on pp.id = k.product_id where i.id = p_item) it
  join inventory v on v.store_id = it.store_id and v.on_hand - v.reserved >= it.qty
  join skus s on s.id = v.sku_id and s.is_active and s.id <> it.sku_id
  join products p on p.id = s.product_id and p.status = 'live' and p.category_id = it.category_id
  join brands b on b.id = p.brand_id and b.status = 'approved'
  where (not it.prepaid or s.price <= it.unit_price)
    and not exists (select 1 from order_items x where x.order_id = it.order_id and x.sku_id = s.id)
    -- Nor one already offered for another line of this order: two lines must never share a SKU.
    and not exists (select 1 from order_substitutes x where x.order_id = it.order_id and x.to_sku = s.id
                     and x.status = 'proposed')
  order by 2, abs(s.price - it.unit_price), p.title, s.size
$$;

create function public._sku_brief(p_sku uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object('sku_id', s.id, 'title', p.title, 'brand', b.name, 'size', s.size, 'colour', s.colour,
                            'colour_hex', s.colour_hex, 'sku_code', s.sku_code, 'price', s.price,
                            'image', (select file_path from product_images where product_id = p.id order by sort limit 1))
  from skus s join products p on p.id = s.product_id join brands b on b.id = p.brand_id where s.id = p_sku
$$;

create function public._sub_json(p_sub bigint) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object('id', x.id, 'item_id', x.item_id, 'status', x.status, 'qty', x.qty,
                            'from', _sku_brief(x.from_sku) || jsonb_build_object('price', x.from_price),
                            'to', _sku_brief(x.to_sku) || jsonb_build_object('price', x.to_price),
                            'price_change', (x.to_price - x.from_price) * x.qty,
                            'expires_at', x.expires_at,
                            'expires_in', case when x.status = 'proposed'
                                               then greatest(ceil(extract(epoch from x.expires_at - now())), 0)::int end,
                            'created_at', x.created_at, 'resolved_at', x.resolved_at)
  from order_substitutes x where x.id = p_sub
$$;

-- Settles an open offer: 'accepted', 'declined' or 'expired'. Returns what happened ('sold_out' when the substitute
-- went before the yes), or null when it was already settled.
create function public._sub_resolve(p_sub bigint, p_outcome text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare
  x order_substitutes;
  o orders;
  i order_items;
  delta bigint;
  after_total bigint;
  amt bigint;
  rid uuid;
  moved boolean;
  outcome text := p_outcome;
begin
  select * into x from order_substitutes where id = p_sub and status = 'proposed' for update;
  if x.id is null then
    return null;
  end if;
  select * into o from orders where id = x.order_id for update;
  select * into i from order_items where id = x.item_id for update;
  moved := o.status <> 'picking' or i.id is null or i.sku_id <> x.from_sku or i.qty <> x.qty;
  if moved then
    outcome := 'expired';  -- the order moved on (cancelled, or the line changed): nothing left to swap or drop
  elsif outcome = 'accepted'
        and exists (select 1 from order_items where order_id = o.id and sku_id = x.to_sku and id <> i.id) then
    outcome := 'sold_out';  -- another line already has that SKU: two lines must never share one
  elsif outcome = 'accepted' then
    -- The WHERE clause and the inventory check constraint keep two orders from taking the last piece.
    update inventory set reserved = reserved + x.qty
    where store_id = o.store_id and sku_id = x.to_sku and on_hand - reserved >= x.qty;
    if not found then
      outcome := 'sold_out';
    end if;
  end if;

  if outcome = 'accepted' then
    update inventory set reserved = reserved - x.qty where store_id = o.store_id and sku_id = x.from_sku;
    update order_items set sku_id = x.to_sku, unit_price = x.to_price, updated_at = now() where id = i.id;
    delta := (x.to_price - x.from_price) * x.qty;
    -- place_order's total (as _pna_cancel, migration 149): the discount never exceeds the subtotal.
    update orders set subtotal = subtotal + delta,
                      total = greatest(subtotal + delta + delivery_fee - least(discount, subtotal + delta)
                                       + try_fee + gift_fee, 0)
    where id = o.id returning total into after_total;
    amt := least(o.total - after_total, _refundable(o.id));
    if (o.payment_method = 'online' or o.payment_status = 'paid') and amt > 0 then
      rid := _refund(o.id, amt, 'Substitute costs less');
    end if;
    perform _order_event(o.id, 'item_substituted', jsonb_build_object('from_sku', x.from_sku, 'to_sku', x.to_sku,
                                                                       'qty', x.qty, 'price_change', delta));
  elsif not moved then
    perform _pna_cancel(o.id, x.from_sku, x.qty, i.id);  -- declined, expired or sold out: dropped as PNA drops it
  end if;

  update order_substitutes set status = outcome, resolved_at = now(), refund_id = rid where id = x.id;
  if o.picker_id is not null then
    perform _notify(o.picker_id, 'substitute_answer',
                    case outcome when 'accepted' then 'Substitute accepted' else 'No substitute' end,
                    format('%s: %s', o.order_no, case outcome when 'accepted' then 'pick the substitute.'
                                                              when 'declined' then 'the customer said no; the item is off the order.'
                                                              when 'sold_out' then 'the substitute sold out; the item is off the order.'
                                                              else 'no answer in time; the item is off the order.' end),
                    jsonb_build_object('order_id', o.id, 'substitute_id', x.id));
  end if;
  perform _live(array[o.picker_id, x.proposed_by, o.customer_id], 'substitute', o.id);
  return outcome;
end $$;

-- Settles offers past their time: one order's, or every store's (p_order null, from picker_check).
create function public._subs_expire(p_order uuid) returns int
language plpgsql security definer set search_path = public, extensions as $$
declare r record; n int := 0;
begin
  for r in select id from order_substitutes
           where status = 'proposed' and expires_at <= now() and (p_order is null or order_id = p_order)
           order by id loop
    begin
      if _sub_resolve(r.id, 'expired') is not null then
        n := n + 1;
      end if;
    exception when others then
      -- One bad offer must never stop the sweep (picker_check runs it for every store): close it untouched.
      raise warning 'substitute % not settled: % (%)', r.id, sqlerrm, sqlstate;
      update order_substitutes set status = 'expired', resolved_at = now() where id = r.id and status = 'proposed';
      n := n + 1;
    end;
  end loop;
  return n;
end $$;

-- 20261021000065_pna.sql, plus: not while a substitute for that item waits for the customer.
create or replace function public.floor_pna(p_order uuid, p_sku uuid, p_shelf text, p_missing int) returns jsonb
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
  if exists (select 1 from order_substitutes x join order_items i on i.id = x.item_id
             where x.order_id = o.id and i.sku_id = p_sku and x.status = 'proposed') then
    perform _fail('SUB_PENDING', 'A substitute for this item is waiting for the customer.');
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

-- Picker: substitutes for an item they can't find, best first (up to 10).
create function public.floor_substitutes(p_order uuid, p_sku uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  o orders := _sub_order(p_order, true);
  i order_items;
begin
  select * into i from order_items where order_id = o.id and sku_id = p_sku;
  if i.id is null then
    perform _fail('ITEM_NOT_FOUND', 'This item isn''t on the order.');
  end if;
  return jsonb_build_object(
    'item', _sku_brief(i.sku_id) || jsonb_build_object('item_id', i.id, 'qty', i.qty, 'price', i.unit_price),
    'prepaid', (o.payment_method = 'online' or o.payment_status = 'paid'),
    'candidates', (select coalesce(jsonb_agg(_sku_brief(c.sku_id) || jsonb_build_object(
                     'price', c.price, 'available', c.available,
                     'match', case c.tier when 1 then 'same_product' when 2 then 'same_brand' else 'same_category' end,
                     'price_change', (c.price - i.unit_price) * i.qty,
                     'shelf', (select code from store_locations where id = (_pick_order(o.store_id, c.sku_id))[1]))
                   order by c.n), '[]')
                   from (select *, row_number() over () as n from _sub_candidates(i.id) limit 10) c));
end $$;

-- Picker (or a manager): offers p_sub_sku instead of the item they can't find on p_shelf. Like floor_pna, the shelf is
-- flagged and, if another shelf has the item, the picker is sent there instead ('moved').
create function public.floor_propose_substitute(p_order uuid, p_sku uuid, p_shelf text, p_sub_sku uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  o orders := _sub_order(p_order, true);
  i order_items;
  s skus;
  next_shelf text;
  tcode text;
  sid bigint;
  wait_s int := coalesce(_cfg('substitute_wait_s')::int, 180);
begin
  select * into o from orders where id = o.id for update;
  select * into i from order_items where order_id = o.id and sku_id = p_sku for update;
  if i.id is null then
    perform _fail('ITEM_NOT_FOUND', 'This item isn''t on the order.');
  end if;
  if exists (select 1 from order_substitutes where item_id = i.id and status = 'proposed') then
    perform _fail('SUB_PENDING', 'A substitute for this item is already waiting for the customer.');
  end if;
  if nullif(btrim(p_shelf), '') is not null then
    update shelf_stock set flagged_at = now(), flagged_by = auth.uid()
    where location_id = _shelf_id(o.store_id, p_shelf) and sku_id = p_sku;
  end if;
  select code into next_shelf from store_locations where id = (_pick_order(o.store_id, p_sku))[1];
  if next_shelf is not null then
    return jsonb_build_object('result', 'moved', 'shelf', next_shelf, 'me', floor_me());
  end if;

  select * into s from skus where id = p_sub_sku;
  if s.id is null then
    perform _fail('SUB_NOT_AVAILABLE', 'That piece can''t be offered. Pick one from the list.');
  end if;
  if (o.payment_method = 'online' or o.payment_status = 'paid') and s.price > i.unit_price then
    perform _fail('SUB_PRICE_TOO_HIGH', 'This order is paid. Offer something at the same price or less.');
  end if;
  if not exists (select 1 from _sub_candidates(i.id) c where c.sku_id = s.id) then
    perform _fail('SUB_NOT_AVAILABLE', 'That piece can''t be offered. Pick one from the list.');
  end if;

  insert into order_substitutes (order_id, item_id, from_sku, from_price, to_sku, to_price, qty, expires_at, proposed_by)
  values (o.id, i.id, i.sku_id, i.unit_price, s.id, s.price, i.qty, now() + make_interval(secs => wait_s), auth.uid())
  returning id into sid;
  -- The stock is lost whatever the customer says: the same ticket PNA opens.
  insert into store_tickets (code, store_id, team, reason, sku_id, qty, order_id, details, raised_by, source)
  values (_store_number(o.store_id, 'TKT'), o.store_id, 'store_ops', 'missing', i.sku_id, i.qty, o.id,
          format('Not found on any shelf while picking %s; a substitute was offered to the customer. Where did the stock go?',
                 o.order_no),
          auth.uid(), 'pna')
  returning code into tcode;
  perform _order_event(o.id, 'substitute_proposed', jsonb_build_object('from_sku', i.sku_id, 'to_sku', s.id, 'qty', i.qty));
  perform _notify(o.customer_id, 'substitute_offered', 'Swap an item?',
                  format('%s isn''t available for %s. Can we send %s instead? Answer within %s minutes.',
                         (select title from products where id = (select product_id from skus where id = i.sku_id)),
                         o.order_no,
                         format('%s (%s, %s)', (select title from products where id = s.product_id), s.size, s.colour),
                         ceil(wait_s / 60.0)),
                  jsonb_build_object('order_id', o.id, 'substitute_id', sid));
  perform _live(array[o.customer_id], 'substitute', o.id);
  return jsonb_build_object('result', 'proposed', 'substitute', _sub_json(sid), 'ticket', tcode, 'me', floor_me());
end $$;

-- Picker (or a manager): the order's substitute offers, newest first, after settling any past their time.
create function public.floor_substitute_status(p_order uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare o orders := _sub_order(p_order, false);
begin
  perform _subs_expire(o.id);
  return jsonb_build_object(
    'order_status', (select status from orders where id = o.id),
    'substitutes', (select coalesce(jsonb_agg(_sub_json(id) order by id desc), '[]')
                    from order_substitutes where order_id = o.id),
    'me', floor_me());
end $$;

-- Customer: the order's substitute offers, newest first (open ones have expires_in).
create function public.substitute_offers(p_order uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _uid();
begin
  if not exists (select 1 from orders where id = p_order and customer_id = uid) then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  perform _subs_expire(p_order);
  return (select coalesce(jsonb_agg(_sub_json(id) order by id desc), '[]') from order_substitutes where order_id = p_order);
end $$;

-- Customer: yes or no to a substitute. result: accepted, declined, sold_out (yes, but it just sold out: the item is
-- dropped) or expired (too late: the item was dropped).
create function public.respond_substitute(p_order uuid, p_item uuid, p_accept boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _uid();
  x order_substitutes;
  outcome text;
begin
  if not exists (select 1 from orders where id = p_order and customer_id = uid) then
    perform _fail('ORDER_NOT_FOUND', 'We couldn''t find that order.');
  end if;
  if p_accept is null then
    perform _fail('BAD_ACTION', 'Say yes or no.');
  end if;
  select * into x from order_substitutes
  where order_id = p_order and item_id = p_item and status = 'proposed' order by id desc limit 1;
  if x.id is null then
    perform _fail('SUB_NOT_PENDING', 'This swap isn''t waiting for an answer any more.');
  end if;
  outcome := _sub_resolve(x.id, case when x.expires_at <= now() then 'expired'
                                     when p_accept then 'accepted' else 'declined' end);
  if outcome is null then
    perform _fail('SUB_NOT_PENDING', 'This swap isn''t waiting for an answer any more.');
  end if;
  return jsonb_build_object('result', outcome, 'substitute', _sub_json(x.id),
                            'order_status', (select status from orders where id = p_order));
end $$;

-- 20261019000039_picking.sql, plus settling substitute offers past their time (every minute on Supabase).
create or replace function public.picker_check() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare s record; n int := 0;
begin
  perform _subs_expire(null);
  for s in select distinct store_id from orders where status = 'confirmed' loop
    perform _assign_pickers(s.store_id);
    n := n + 1;
  end loop;
  return jsonb_build_object('stores', n);
end $$;

select public._apply_grants();
