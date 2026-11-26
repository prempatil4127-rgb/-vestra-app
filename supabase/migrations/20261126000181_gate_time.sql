-- Geofencing phase 2, at delivery completion and gate-to-door time.
-- Wrong spot: when a rider delivery becomes 'delivered' by the rider's own code, deliveries.done_location is set from
-- the rider's last ping, if that ping is at most 2 minutes old. Further than wrong_spot_m (150 m; 0 turns it off) from
-- the address pin AND outside the address's society area, deliveries.wrong_spot_m keeps the metres and ops and admins
-- are told (kind 'wrong_spot', data {order_id, rider_id, metres}). A stale ping or an ops override (an 'ops_override'
-- order event in the same transaction: the rider may be anywhere) leaves both null, so no false alarm and no bad pin
-- hint. It never blocks completion: any failure only warns.
-- Gate-to-door: _society_inside_min (B's stub in 176) is now the median minutes from deliveries.gate_at to arrived (or
-- delivered) for the society's deliveries of the last 30 days (deliveries.society_id, set with gate_at by 180), rounded
-- up and capped at 15; 0 with fewer than 3.

alter table public.deliveries add column if not exists wrong_spot_m int;

create or replace function public._deliveries_done_spot() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare
  o orders;
  m float8;
  wrong_m float8;
begin
  begin  -- everything inside: a bad setting or row never blocks the delivery
    wrong_m := coalesce(_cfg('wrong_spot_m')::float8, 150);
    if exists (select 1 from order_events where order_id = new.order_id and kind = 'ops_override' and at >= now()) then
      return new;  -- ops finished it, not the rider at the door
    end if;
    new.done_location := coalesce(new.done_location,
                                  (select last_location from rider_profiles where user_id = new.rider_id
                                   and last_seen_at > now() - interval '2 minutes'));
    select * into o from orders where id = new.order_id;
    if wrong_m > 0 and new.done_location is not null and o.address_snapshot ? 'lat' then
      m := st_distance(new.done_location, _point((o.address_snapshot ->> 'lat')::float8,
                                                 (o.address_snapshot ->> 'lng')::float8));
      if m > wrong_m and not exists (select 1 from addresses a join societies s on s.id = a.society_id
                                     where a.id = o.address_id and st_covers(s.area, new.done_location)) then
        new.wrong_spot_m := round(m);
        perform _notify(p.id, 'wrong_spot', format('Delivered away from the pin: %s', o.order_no),
                        format('%s finished it %s m from the address pin.',
                               coalesce((select full_name from profiles where id = new.rider_id), 'The rider'), round(m)),
                        jsonb_build_object('order_id', o.id, 'rider_id', new.rider_id, 'metres', round(m)::int))
        from profiles p where p.role in ('ops', 'admin');
      end if;
    end if;
  exception when others then
    raise warning 'done spot failed for %: %', new.order_id, sqlerrm;
  end;
  return new;
end $$;

drop trigger if exists deliveries_done_spot on public.deliveries;
create trigger deliveries_done_spot before update of status on public.deliveries
for each row when (new.status = 'delivered' and old.status is distinct from 'delivered' and new.mode = 'rider')
execute function public._deliveries_done_spot();

-- Minutes from the gate to the door, added to ETAs inside a society. One index range (deliveries_society_gate_idx).
-- shortcut: worked out on every call; cache per society if checkout ever shows it in a profile.
create or replace function public._society_inside_min(p_society uuid) returns int
language sql stable security definer set search_path = public, extensions as $$
  -- round first: a float tail (4.0000000001) would make ceil add a whole minute
  select coalesce(case when count(*) >= 3
                       then least(ceil(round((percentile_cont(0.5) within group (order by t.secs) / 60)::numeric, 2)), 15)
                  end, 0)::int
  from (select extract(epoch from coalesce(d.arrived_at, d.done_at) - d.gate_at)::float8 as secs
        from deliveries d
        where d.society_id = p_society and d.gate_at > now() - interval '30 days'
          and coalesce(d.arrived_at, d.done_at) > d.gate_at) t
$$;

select public._apply_grants();
