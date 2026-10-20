-- Vestra Picker, phase 1 (docs/picker-app-plan.pdf): shifts, breaks and attendance.
--
-- The picker app beats every 30 seconds while it's open. Each beat adds the time since the last one (at most 3
-- minutes; a longer gap means the app was closed) to the shift's online time, or to break time on a break, and to the
-- person's attendance for that IST day. A beat saying there's been no touch for auto_break_minutes while no task is in
-- progress puts them on break, as a manual break would. A day is full at shift_full_hours online, half at
-- shift_half_hours, else absent (loss of pay). Every going online, break and sign-out is kept as an event.

insert into app_config (key, value, is_public) values
  ('shift_full_hours', '9', false), ('shift_half_hours', '4.5', false), ('auto_break_minutes', '5', false)
on conflict (key) do nothing;

alter table public.picker_shifts
  add column online_s int not null default 0,
  add column last_beat timestamptz,
  add column auto_breaks int not null default 0;

create table public.shift_events (
  id bigint generated always as identity primary key,
  shift_id uuid not null references public.picker_shifts (id),
  picker_id uuid not null references public.profiles (id),
  store_id uuid not null references public.stores (id),
  kind text not null check (kind in ('online', 'break', 'auto_break', 'back', 'sign_out')),
  at timestamptz not null default now()
);
create index shift_events_picker_idx on public.shift_events (picker_id, at desc);
alter table public.shift_events enable row level security;

create table public.attendance_days (
  picker_id uuid not null references public.profiles (id),
  day date not null,
  store_id uuid not null references public.stores (id),
  online_s int not null default 0,
  break_s int not null default 0,
  first_in timestamptz,
  last_out timestamptz,
  primary key (picker_id, day)
);
create index attendance_days_store_idx on public.attendance_days (store_id, day);
alter table public.attendance_days enable row level security;

create function public._ist_day(p_at timestamptz default now()) returns date
language sql stable as $$ select (p_at at time zone 'Asia/Kolkata')::date $$;

-- Full, half or absent for this many online seconds.
create function public._attendance_result(p_online_s int) returns text
language sql stable security definer set search_path = public, extensions as $$
  select case when p_online_s >= coalesce(_cfg('shift_full_hours')::numeric, 9) * 3600 then 'full'
              when p_online_s >= coalesce(_cfg('shift_half_hours')::numeric, 4.5) * 3600 then 'half'
              else 'absent' end
$$;

-- Something they must finish before a break: an order being picked.
create function public._floor_busy(p_picker uuid) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (select 1 from orders where picker_id = p_picker and status = 'picking')
$$;

-- Credits the time since the last beat (if the app was open all along) to online or break time, for the shift and
-- the day.
create function public._shift_accrue(p_shift uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare sh picker_shifts; d int;
begin
  select * into sh from picker_shifts where id = p_shift for update;
  d := coalesce(extract(epoch from now() - sh.last_beat)::int, 0);
  if d > 0 and d <= 180 then
    if sh.break_since is null then
      update picker_shifts set online_s = online_s + d where id = sh.id;
    end if;
    insert into attendance_days (picker_id, day, store_id, online_s, break_s, first_in)
    values (sh.picker_id, _ist_day(), sh.store_id, case when sh.break_since is null then d else 0 end,
            case when sh.break_since is null then 0 else d end, now())
    on conflict (picker_id, day) do update set online_s = attendance_days.online_s + excluded.online_s,
                                               break_s = attendance_days.break_s + excluded.break_s;
  end if;
  update picker_shifts set last_beat = now() where id = sh.id;
end $$;

-- Who I am, my shift right now and today's attendance.
create function public.floor_me() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  me profiles;
  sh picker_shifts;
  a attendance_days;
begin
  select * into me from profiles where id = uid;
  select * into sh from picker_shifts where picker_id = uid and ended_at is null;
  select * into a from attendance_days where picker_id = uid and day = _ist_day();
  return jsonb_build_object(
    'id', me.id, 'name', me.full_name, 'role', me.role, 'phone', me.phone, 'staff_code', me.staff_code,
    'store', (select jsonb_build_object('id', id, 'code', code, 'name', name) from stores where id = me.store_id),
    'state', case when sh.id is null then 'off' when sh.break_since is not null then 'break' else 'online' end,
    'shift', case when sh.id is not null then jsonb_build_object(
               'started_at', sh.started_at, 'online_s', sh.online_s, 'break_since', sh.break_since,
               'auto_breaks', sh.auto_breaks) end,
    'busy', _floor_busy(uid),
    'today', jsonb_build_object('online_s', coalesce(a.online_s, 0), 'break_s', coalesce(a.break_s, 0),
                                'result', _attendance_result(coalesce(a.online_s, 0)), 'first_in', a.first_in),
    'rules', jsonb_build_object('full_s', round(coalesce(_cfg('shift_full_hours')::numeric, 9) * 3600),
                                'half_s', round(coalesce(_cfg('shift_half_hours')::numeric, 4.5) * 3600),
                                'auto_break_s', round(coalesce(_cfg('auto_break_minutes')::numeric, 5) * 60)));
end $$;

-- Go online (start the shift, or come back from a break), take a break, or sign out. Breaks and signing out hand back
-- orders not started; an order being picked must be finished first.
create function public.floor_shift(p_action text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  sh picker_shifts;
  kind text;
begin
  if p_action is null or p_action not in ('online', 'break', 'sign_out') then
    perform _fail('BAD_ACTION', 'Go online, take a break or sign out.');
  end if;
  select * into sh from picker_shifts where picker_id = uid and ended_at is null;
  if sh.id is not null then
    perform _shift_accrue(sh.id);
  end if;
  if p_action = 'online' then
    if sh.id is null then
      perform picker_clock('in');
      kind := 'online';
    elsif sh.break_since is not null then
      perform picker_clock('back');
      kind := 'back';
    end if;
  elsif sh.id is null then
    perform _fail('NOT_CLOCKED_IN', 'Go online first.');
  elsif p_action = 'break' then
    if sh.break_since is null then
      perform picker_clock('break');
      kind := 'break';
    end if;
  else
    perform picker_clock('out');
    kind := 'sign_out';
    update attendance_days set last_out = now() where picker_id = uid and day = _ist_day();
  end if;
  select * into sh from picker_shifts where picker_id = uid order by started_at desc limit 1;
  if kind is not null then
    insert into shift_events (shift_id, picker_id, store_id, kind) values (sh.id, uid, sh.store_id, kind);
  end if;
  if kind in ('online', 'back') then
    update picker_shifts set last_beat = now() where id = sh.id;
    insert into attendance_days (picker_id, day, store_id, first_in) values (uid, _ist_day(), sh.store_id, now())
    on conflict (picker_id, day) do nothing;
  end if;
  return floor_me();
end $$;

-- The app's heartbeat, every 30 seconds while open: p_idle_s is how long since the last touch. Credits the time,
-- keeps them reachable for orders, and puts them on break after auto_break_minutes idle with nothing in progress.
create function public.floor_beat(p_idle_s int default 0) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(_picker_roles());
  sh picker_shifts;
begin
  update profiles set last_active_at = now() where id = uid;
  select * into sh from picker_shifts where picker_id = uid and ended_at is null;
  if sh.id is not null then
    perform _shift_accrue(sh.id);
    if sh.break_since is null and not _floor_busy(uid)
       and coalesce(p_idle_s, 0) >= coalesce(_cfg('auto_break_minutes')::numeric, 5) * 60 then
      update orders set picker_id = null, picker_assigned_at = null where picker_id = uid and status = 'confirmed';
      update picker_shifts set break_since = now(), auto_breaks = auto_breaks + 1 where id = sh.id;
      insert into shift_events (shift_id, picker_id, store_id, kind) values (sh.id, uid, sh.store_id, 'auto_break');
    end if;
    perform _assign_pickers(sh.store_id);
  end if;
  return floor_me();
end $$;

-- My attendance from p_from to p_to (at most 62 days): each day's online and break time and result, and totals.
-- Days with no shift come back as 'none'; today is 'today' (not judged until it's over) and left out of the totals.
create function public.floor_attendance(p_from date, p_to date) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare uid uuid := _require(_picker_roles());
begin
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 61 then
    perform _fail('BAD_RANGE', 'Pick up to two months.');
  end if;
  return (
    with days as (
      select g::date as day, a.online_s, a.break_s, a.first_in, a.last_out,
             case when g::date = _ist_day() then 'today' when a.day is null then 'none'
                  else _attendance_result(a.online_s) end as result
      from generate_series(p_from, p_to, interval '1 day') g
      left join attendance_days a on a.picker_id = uid and a.day = g::date)
    select jsonb_build_object(
      'days', coalesce(jsonb_agg(jsonb_build_object('day', day, 'online_s', coalesce(online_s, 0), 'break_s', coalesce(break_s, 0),
                                                    'first_in', first_in, 'last_out', last_out, 'result', result) order by day), '[]'),
      'online_s', coalesce(sum(online_s), 0),
      'full', count(*) filter (where result = 'full'),
      'half', count(*) filter (where result = 'half'),
      'absent', count(*) filter (where result = 'absent'))
    from days);
end $$;

select public._apply_grants();
