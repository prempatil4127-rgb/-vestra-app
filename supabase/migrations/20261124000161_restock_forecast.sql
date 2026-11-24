-- Festival-aware restock forecast. Replaces the flat 14-day average of 20261124000146 with a forecast:
--   * rate: the last 28 full IST days of delivered sales (minus returns), the days on the same weekday as the
--     forecast day counting 3x (each weekday appears 4 times, so the weights add up to 36);
--   * times the demand-events calendar (demand_events, ops-managed): the largest multiplier of the events covering
--     that day, for this store or for every store (store_id null);
--   * predicted_24h = today's forecast, predicted_72h = today + the next 2 days, daily_avg = the next 7 days / 7.
-- Reorder when available < predicted_24h x 1.5 or days of cover < restock_cover_days. Suggested qty =
-- ceil(max(predicted_72h, a week at daily_avg)) - available. Every key of 146 stays; new keys predicted_24h,
-- predicted_72h and event (the active or upcoming event within the 7 forecast days, or null).
-- shortcut: predicted_24h is today's whole-day forecast even late in the day; split by hour if ops need it.

create table if not exists public.demand_events (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(btrim(name)) between 1 and 60),
  starts_on date not null,
  ends_on date not null,
  multiplier numeric(4, 2) not null check (multiplier between 0.1 and 5),
  store_id uuid references public.stores (id) on delete cascade,  -- null: every store
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (ends_on >= starts_on)
);
alter table public.demand_events enable row level security;

-- A few upcoming Indian sale dates with modest lifts. Ops can edit or delete them (Console).
insert into public.demand_events (name, starts_on, ends_on, multiplier)
select v.name, v.starts_on::date, v.ends_on::date, v.multiplier
from (values ('Christmas sale', '2026-12-20', '2026-12-25', 1.3),
             ('New Year sale', '2026-12-28', '2027-01-01', 1.4),
             ('Republic Day sale', '2027-01-22', '2027-01-26', 1.5)) v (name, starts_on, ends_on, multiplier)
where not exists (select 1 from public.demand_events e where e.name = v.name and e.starts_on = v.starts_on::date);

drop function if exists public._restock(uuid);
create function public._restock(p_store uuid)
returns table (sku_id uuid, units int, daily_avg numeric, available int, days_cover numeric, suggested_qty int,
               predicted_24h numeric, predicted_72h numeric, event text)
language sql stable security definer set search_path = public, extensions as $$
  with today as (select _ist_day() as d),
  sold as (  -- net pieces per SKU per IST day: the 28 full days before today, and today so far
    select i.sku_id, _ist_day(o.placed_at) as day, sum(i.qty - i.returned_qty) as n,
           sum(i.qty - i.returned_qty) filter (where o.placed_at > now() - interval '14 days') as n14
    from orders o join order_items i on i.order_id = o.id
    where o.store_id = p_store and o.status in ('delivered', 'return_requested', 'completed')
      and o.placed_at >= ((select d from today) - 28)::timestamp at time zone 'Asia/Kolkata'
    group by 1, 2
  ),
  days as (  -- the next 7 days and their event multiplier
    select t.d + k as day, k, coalesce(max(e.multiplier), 1) as m
    from today t cross join generate_series(0, 6) k
    left join demand_events e on t.d + k between e.starts_on and e.ends_on and (e.store_id is null or e.store_id = p_store)
    group by t.d, k
  ),
  fc as (
    select s.sku_id, x.k,
           sum(s.n * case when extract(isodow from s.day) = extract(isodow from x.day) then 3 else 1 end) / 36.0 * x.m as f
    from sold s cross join days x
    where s.day < (select d from today)
    group by s.sku_id, x.k, x.m
  ),
  per as (
    select sku_id, round(sum(f) filter (where k = 0), 6) as p24, round(sum(f) filter (where k < 3), 6) as p72,
           round(sum(f) / 7, 6) as avg
    from fc group by sku_id having sum(f) > 0
  ),
  r as (
    select p.*, (select coalesce(sum(n14), 0)::int from sold s where s.sku_id = p.sku_id) as units,
           greatest(coalesce(v.on_hand - v.reserved + _held(p_store, p.sku_id), 0), 0)::int as available  -- bag holds are still on the shelf
    from per p left join inventory v on v.store_id = p_store and v.sku_id = p.sku_id
  )
  select r.sku_id, r.units, round(r.avg, 2), r.available, round(r.available / r.avg, 1),
         case when r.available < r.p24 * 1.5 or r.available / r.avg < coalesce(_cfg('restock_cover_days')::numeric, 3)
              -- round first: 28 / 36.0 carries a 1e-16 tail that ceil would turn into a whole extra piece
              then greatest(ceil(round(greatest(r.p72, r.avg * 7) - r.available, 2))::int, 0) end,
         round(r.p24, 2), round(r.p72, 2),
         (select e.name from demand_events e, today t
          where (e.store_id is null or e.store_id = p_store) and e.ends_on >= t.d and e.starts_on <= t.d + 6
          order by e.starts_on, e.multiplier desc limit 1)
  from r
  order by r.available / r.avg, r.units desc
$$;

-- 20261124000146, plus predicted_24h, predicted_72h and event.
create or replace function public._restock_json(p_store uuid) returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(jsonb_agg(_sku_brief(r.sku_id) || jsonb_build_object(
           'units_14d', r.units, 'daily_avg', r.daily_avg, 'available', r.available, 'days_cover', r.days_cover,
           'suggested_qty', r.suggested_qty, 'predicted_24h', r.predicted_24h, 'predicted_72h', r.predicted_72h,
           'event', r.event,
           'store', (select jsonb_build_object('id', id, 'code', code, 'name', name) from stores where id = p_store))
         order by r.days_cover, r.units desc), '[]')
  from _restock(p_store) r
$$;

-- Demand events (Console): list, save (new when p_id is null), delete. Each returns the list.
create or replace function public.ops_demand_events() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object(
            'id', e.id, 'name', e.name, 'starts_on', e.starts_on, 'ends_on', e.ends_on, 'multiplier', e.multiplier,
            'store_id', e.store_id, 'store', s.code, 'store_name', s.name,
            'active', _ist_day() between e.starts_on and e.ends_on)
          order by e.starts_on, e.name), '[]')
          from demand_events e left join stores s on s.id = e.store_id
          where e.ends_on >= _ist_day() - 30);  -- long-past events drop off the list
end $$;

create or replace function public.ops_save_demand_event(p_id uuid, p_name text, p_starts_on date, p_ends_on date,
                                                        p_multiplier numeric, p_store uuid default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ops();
  if char_length(btrim(coalesce(p_name, ''))) not between 1 and 60 or p_starts_on is null or p_ends_on is null
     or p_ends_on < p_starts_on or p_ends_on - p_starts_on > 60
     or p_multiplier is null or p_multiplier not between 0.1 and 5 then
    perform _fail('BAD_EVENT', 'Give the event a name, dates up to 60 days apart and a multiplier from 0.1 to 5.');
  end if;
  if p_store is not null and not exists (select 1 from stores where id = p_store) then
    perform _fail('STORE_NOT_FOUND', 'Pick one of the stores, or none for every store.');
  end if;
  if p_id is null then
    insert into demand_events (name, starts_on, ends_on, multiplier, store_id)
    values (btrim(p_name), p_starts_on, p_ends_on, round(p_multiplier, 2), p_store);
  else
    update demand_events set name = btrim(p_name), starts_on = p_starts_on, ends_on = p_ends_on,
                             multiplier = round(p_multiplier, 2), store_id = p_store, updated_at = now()
    where id = p_id;
    if not found then
      perform _fail('EVENT_NOT_FOUND', 'That event has been deleted.');
    end if;
  end if;
  return ops_demand_events();
end $$;

create or replace function public.ops_delete_demand_event(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ops();
  delete from demand_events where id = p_id;
  return ops_demand_events();
end $$;

select public._apply_grants();
