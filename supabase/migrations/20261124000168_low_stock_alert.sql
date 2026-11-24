-- Low-stock alerts. Once a minute (store_load_check), a sellable piece (live product, active SKU, active store) whose
-- free stock (on_hand - reserved, plus bag holds, which are still on the shelf, as 156 does) is at or under
-- low_stock_alert_at (2 by default) and that sold at least one in the last 7 days (any order not cancelled) is sent to
-- that store's managers and assistant managers: notification kind 'low_stock', data {store_id, sku_id}. At most once
-- per store and SKU every 24 hours. Pieces that don't sell are left alone. A failure here never stops the load check.

insert into app_config (key, value, is_public) values ('low_stock_alert_at', '2', false) on conflict (key) do nothing;

-- "Sold in the last 7 days" per piece (with orders_store_placed_idx from 167).
create index if not exists order_items_sku_idx on public.order_items (sku_id);
-- The 24-hour check without reading every notification.
create index if not exists notifications_low_stock_idx on public.notifications ((data ->> 'sku_id'), created_at)
where kind = 'low_stock';

-- Returns how many notifications were sent.
create or replace function public._low_stock_alerts() returns int
language plpgsql security definer set search_path = public, extensions as $$
declare
  at_most int := coalesce(_cfg('low_stock_alert_at')::int, 2);
  r record;
  n int := 0;
  cnt int;
begin
  for r in select i.store_id, i.sku_id, f.free, p.title, sk.size, s.code
           from inventory i
           join skus sk on sk.id = i.sku_id and sk.is_active
           join products p on p.id = sk.product_id and p.status = 'live'
           join stores s on s.id = i.store_id and s.is_active
           cross join lateral (select i.on_hand - i.reserved + _held(i.store_id, i.sku_id) as free) f
           where i.on_hand - i.reserved <= at_most  -- holds only add back, so this cheaply narrows it first
             and f.free <= at_most
             and exists (select 1 from order_items oi join orders o on o.id = oi.order_id
                         where oi.sku_id = i.sku_id and o.store_id = i.store_id and o.status <> 'cancelled'
                           and o.placed_at > now() - interval '7 days')
             and not exists (select 1 from notifications x
                             where x.kind = 'low_stock' and x.data ->> 'sku_id' = i.sku_id::text
                               and x.data ->> 'store_id' = i.store_id::text and x.created_at > now() - interval '24 hours') loop
    perform _notify(m.id, 'low_stock', format('Low stock: %s, size %s', r.title, r.size),
                    case when r.free <= 0 then format('Sold out at %s. Restock it soon.', r.code)
                         else format('Only %s left at %s. Restock it soon.', r.free, r.code) end,
                    jsonb_build_object('store_id', r.store_id, 'sku_id', r.sku_id))
    from profiles m where m.store_id = r.store_id and m.role in ('store_manager', 'assistant_store_manager');
    get diagnostics cnt = row_count;
    n := n + cnt;
  end loop;
  return n;
end $$;

-- 20261124000162_rider_heat.sql, plus the low-stock alerts at the end (guarded).
create or replace function public.store_load_check() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  s stores;
  l jsonb;
  f numeric;
  high boolean;
  low boolean;
  reason text;
  above numeric := coalesce(_cfg('load_pause_above')::numeric, 1.5);
  below numeric := coalesce(_cfg('load_resume_below')::numeric, 1.2);
  hold interval := make_interval(secs => coalesce(_cfg('load_hold_seconds')::int, 120));
  no_riders boolean := coalesce(_cfg('load_pause_no_riders')::boolean, true);
  paused int := 0;
  reopened int := 0;
begin
  for s in select * from stores where is_active for update loop
    continue when s.pause_reason = 'manual';  -- stays paused until the store manager resumes
    l := _store_load(s.id);
    f := (l ->> 'load_factor')::numeric;
    reason := case when (l ->> 'online_riders')::int = 0 then case when no_riders then 'no_riders' end
                   when f >= above then 'load' end;
    high := reason is not null;
    low := (l ->> 'online_riders')::int > 0 and f <= below;

    -- Outside opening hours, or with auto pause off, a store is never paused.
    if not coalesce(_store_hours_open(s.id), false) or not s.auto_pause then
      update stores set paused_at = null, pause_reason = null, load_high_since = null, load_low_since = null
      where id = s.id;
      continue;
    end if;

    update stores set load_high_since = case when high then coalesce(load_high_since, now()) end,
                      load_low_since = case when low then coalesce(load_low_since, now()) end
    where id = s.id returning * into s;

    if s.paused_at is null and high and s.load_high_since <= now() - hold then
      update stores set paused_at = now(), pause_reason = reason where id = s.id;
      insert into store_load_events (store_id, kind, reason, load_factor, waiting, free_riders, online_riders)
      values (s.id, 'paused', reason, f, (l ->> 'waiting')::int, (l ->> 'free_riders')::int, (l ->> 'online_riders')::int);
      perform _notify_store_leads(s.id, 'store_paused', s.code || ' paused for new orders',
        case reason when 'no_riders' then 'No rider is online at the store.'
             else format('%s orders are waiting for %s free riders.', l ->> 'waiting', l ->> 'free_riders') end
        || ' It reopens by itself once riders free up.', jsonb_build_object('store_id', s.id));
      paused := paused + 1;
    elsif s.paused_at is not null and low and s.load_low_since <= now() - hold then
      update stores set paused_at = null, pause_reason = null where id = s.id;
      insert into store_load_events (store_id, kind, load_factor, waiting, free_riders, online_riders)
      values (s.id, 'reopened', f, (l ->> 'waiting')::int, (l ->> 'free_riders')::int, (l ->> 'online_riders')::int);
      perform _notify_store_leads(s.id, 'store_reopened', s.code || ' is taking orders again',
        format('Rider load is back to %s.', f), jsonb_build_object('store_id', s.id));
      reopened := reopened + 1;
    end if;
  end loop;
  begin
    perform _store_busy_alerts();
  exception when others then
    raise warning 'store busy alerts failed: %', sqlerrm;
  end;
  begin
    perform _low_stock_alerts();
  exception when others then
    raise warning 'low stock alerts failed: %', sqlerrm;
  end;
  return jsonb_build_object('paused', paused, 'reopened', reopened);
end $$;

select public._apply_grants();
