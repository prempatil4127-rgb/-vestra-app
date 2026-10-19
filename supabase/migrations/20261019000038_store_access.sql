-- Store Console access (phase 0). Central ops decide, per store code, how many people of each store role a store can
-- have (seats) and who they are, from Vestra Console → Stores → Store access. Every change is logged.
-- Store roles: store_staff (picker), assistant_store_manager, store_manager, fleet_coordinator. One store per person.

alter table public.profiles add column last_active_at timestamptz;  -- last time they opened Store Console

create table public.store_seats (
  store_id uuid not null references public.stores (id) on delete cascade,
  role public.user_role not null,
  seats int not null check (seats between 0 and 500),
  updated_at timestamptz not null default now(),
  primary key (store_id, role),
  check (role in ('store_staff', 'assistant_store_manager', 'store_manager', 'fleet_coordinator'))
);
alter table public.store_seats enable row level security;

create table public.store_access_log (
  id uuid primary key default gen_random_uuid(),
  store_id uuid not null references public.stores (id) on delete cascade,
  actor_id uuid references public.profiles (id),
  action text not null check (action in ('added', 'invited', 'moved_in', 'moved_out', 'role_changed', 'removed', 'seats')),
  phone text,
  name text,
  role public.user_role,
  detail jsonb not null default '{}',
  created_at timestamptz not null default now()
);
create index store_access_log_store_idx on public.store_access_log (store_id, created_at desc);
alter table public.store_access_log enable row level security;

create function public._store_roles() returns public.user_role[] language sql immutable as $$
  select array['store_staff', 'assistant_store_manager', 'store_manager', 'fleet_coordinator']::user_role[]
$$;

-- Seats when central hasn't set any: 25 pickers, 2 assistant managers, 1 manager, 2 fleet coordinators.
create function public._seats(p_store uuid, p_role public.user_role) returns int
language sql stable security definer set search_path = public, extensions as $$
  select coalesce((select seats from store_seats where store_id = p_store and role = p_role),
                  case p_role when 'store_staff' then 25 when 'store_manager' then 1 else 2 end)
$$;

-- People holding (or invited to) a role at a store, not counting p_except (a phone being changed).
create function public._seats_used(p_store uuid, p_role public.user_role, p_except text default null) returns int
language sql stable security definer set search_path = public, extensions as $$
  select (select count(*) from profiles where store_id = p_store and role = p_role and phone is distinct from p_except)::int
       + (select count(*) from app_config c, jsonb_each(c.value) i
          where c.key = 'staff_invites' and i.key is distinct from p_except and i.value ->> 'role' = p_role::text
            and i.value ->> 'store' = (select code from stores where id = p_store)
            and not exists (select 1 from profiles x where x.phone = i.key))::int
$$;

create function public._norm_phone(p_phone text) returns text language plpgsql immutable as $$
declare ph text := regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g');
begin
  if length(ph) = 10 then
    ph := '91' || ph;
  end if;
  if ph !~ '^91[6-9][0-9]{9}$' then
    perform _fail('BAD_PHONE', 'Enter a 10-digit Indian mobile number.');
  end if;
  return ph;
end $$;

create function public._store_log(p_store uuid, p_action text, p_phone text, p_name text, p_role public.user_role,
                                  p_detail jsonb default '{}') returns void
language sql security definer set search_path = public, extensions as $$
  insert into store_access_log (store_id, actor_id, action, phone, name, role, detail)
  values (p_store, auth.uid(), p_action, p_phone, p_name, p_role, p_detail)
$$;

-- Gives a phone a store role at a store, within its seats. A person not signed up yet is invited (they get the role on
-- first sign-in). Someone at another store is moved: their access there ends. Returns what happened.
create function public._assign_store_role(p_phone text, p_role public.user_role, p_store uuid, p_name text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
  ph text := _norm_phone(p_phone);
  pr profiles;
  st stores;
  name text := nullif(btrim(coalesce(p_name, '')), '');
  inv jsonb;
begin
  select * into st from stores where id = p_store;
  if st.id is null then
    perform _fail('STORE_NOT_FOUND', 'Unknown store.');
  end if;
  if not (p_role = any (_store_roles())) then
    perform _fail('BAD_ROLE', 'Pick a store role.');
  end if;
  if _seats_used(p_store, p_role, ph) >= _seats(p_store, p_role) then
    perform _fail('SEATS_FULL', format('%s has no free %s seat (%s of %s used). Ask central to add a seat or remove someone first.',
                                       st.code, replace(p_role::text, '_', ' '), _seats_used(p_store, p_role, ph), _seats(p_store, p_role)));
  end if;

  select * into pr from profiles where phone = ph;
  if pr.id is null then
    inv := (select value -> ph from app_config where key = 'staff_invites');
    insert into app_config (key, value) values ('staff_invites', '{}') on conflict (key) do nothing;
    update app_config set value = value || jsonb_build_object(ph, jsonb_strip_nulls(jsonb_build_object(
      'role', p_role, 'store', st.code, 'name', coalesce(name, inv ->> 'name'))))
    where key = 'staff_invites';
    if inv ->> 'store' is not null and inv ->> 'store' <> st.code then
      perform _store_log((select id from stores where code = inv ->> 'store'), 'moved_out', ph, coalesce(name, inv ->> 'name'),
                         (inv ->> 'role')::user_role, jsonb_build_object('to', st.code));
    end if;
    perform _store_log(p_store, 'invited', ph, coalesce(name, inv ->> 'name'), p_role);
    return jsonb_build_object('invited', true);
  end if;

  if pr.store_id is not null and pr.store_id <> p_store and pr.role = any (_store_roles()) then
    perform _store_log(pr.store_id, 'moved_out', ph, coalesce(name, pr.full_name), pr.role, jsonb_build_object('to', st.code));
    perform _store_log(p_store, 'moved_in', ph, coalesce(name, pr.full_name), p_role,
                       jsonb_build_object('from', (select code from stores where id = pr.store_id)));
  elsif pr.store_id = p_store and pr.role = any (_store_roles()) then
    if pr.role <> p_role then
      perform _store_log(p_store, 'role_changed', ph, coalesce(name, pr.full_name), p_role, jsonb_build_object('from', pr.role));
    end if;
  else
    perform _store_log(p_store, 'added', ph, coalesce(name, pr.full_name), p_role);
  end if;
  update profiles set role = p_role, store_id = p_store, full_name = coalesce(name, full_name) where id = pr.id;
  update app_config set value = value - ph where key = 'staff_invites';
  return jsonb_build_object('invited', false, 'user_id', pr.id);
end $$;

-- Same as 20261008000002 apart from the new store roles.
create or replace function public.my_store_id() returns uuid
language sql stable security definer set search_path = public, extensions as $$
  select store_id from profiles where id = auth.uid() and role = any (_store_roles())
$$;

-- Same as 20261008000001 apart from the new store roles.
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare
  ph text := regexp_replace(coalesce(new.phone, ''), '[^0-9]', '', 'g');
  inv jsonb := (select value -> ph from app_config where key = 'staff_invites');
  st uuid;
begin
  if inv is not null and inv ? 'store' then
    select id into st from stores where code = inv ->> 'store';
  end if;
  insert into profiles (id, phone, role, full_name, store_id)
  values (new.id, nullif(ph, ''), coalesce((inv ->> 'role')::user_role, 'customer'), inv ->> 'name',
          case when (inv ->> 'role')::user_role = any (_store_roles()) then st end)
  on conflict (id) do nothing;

  if inv ->> 'role' = 'rider' then
    insert into rider_profiles (user_id, home_store_id, kyc_status, vehicle_no)
    values (new.id, st, coalesce((inv ->> 'kyc')::kyc_status, 'pending'), inv ->> 'vehicle_no');
  elsif inv ->> 'role' = 'brand_user' then
    insert into brand_users (brand_id, user_id, role)
    select id, new.id, 'owner' from brands where name = inv ->> 'brand';
  end if;
  if inv is not null then
    update app_config set value = value - ph where key = 'staff_invites';  -- used up: it no longer holds a seat
  end if;
  return new;
end $$;

-- Same as 20261008000005 except that store roles go through _assign_store_role (seats and the access log), and a
-- person leaving a store role is logged at that store.
create or replace function public.admin_set_role(p_phone text, p_role public.user_role, p_store_code text default null,
                                                 p_brand uuid default null, p_name text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  ph text;
  pid uuid;
  sid uuid;
  pr profiles;
begin
  perform _require(array['admin']::user_role[]);
  ph := _norm_phone(p_phone);
  if p_store_code is not null then
    select id into sid from stores where code = upper(p_store_code);
    if sid is null then
      perform _fail('STORE_NOT_FOUND', 'Unknown store code.');
    end if;
  end if;
  if (p_role = any (_store_roles()) or p_role = 'rider') and sid is null then
    perform _fail('STORE_REQUIRED', 'Choose a store for this role.');
  end if;
  if p_role = 'brand_user' and not exists (select 1 from brands where id = p_brand) then
    perform _fail('BRAND_REQUIRED', 'Choose a brand for this person.');
  end if;
  if p_role = any (_store_roles()) then
    return _assign_store_role(ph, p_role, sid, p_name);
  end if;

  select * into pr from profiles where phone = ph;
  pid := pr.id;
  if pid is null then
    insert into app_config (key, value) values ('staff_invites', '{}') on conflict (key) do nothing;
    update app_config set value = value || jsonb_build_object(ph, jsonb_strip_nulls(jsonb_build_object(
      'role', p_role, 'store', upper(p_store_code), 'name', p_name,
      'brand', (select name from brands where id = p_brand))))
    where key = 'staff_invites';
    return jsonb_build_object('invited', true);
  end if;

  if pr.role = any (_store_roles()) and pr.store_id is not null then
    perform _store_log(pr.store_id, 'removed', ph, pr.full_name, pr.role, jsonb_build_object('now', p_role));
  end if;
  update profiles set role = p_role, full_name = coalesce(p_name, full_name), store_id = null
  where id = pid;
  if p_role = 'rider' then
    insert into rider_profiles (user_id, home_store_id) values (pid, sid)
    on conflict (user_id) do update set home_store_id = excluded.home_store_id;
  elsif p_role = 'brand_user' then
    insert into brand_users (brand_id, user_id) values (p_brand, pid) on conflict do nothing;
  end if;
  return jsonb_build_object('invited', false, 'user_id', pid);
end $$;

-- Vestra Console → Stores → Store access ---------------------------------------------------------------------------

create function public.ops_store_access(p_store uuid) returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare st stores;
begin
  perform _ops();
  select * into st from stores where id = p_store;
  if st.id is null then
    perform _fail('STORE_NOT_FOUND', 'Unknown store.');
  end if;
  return jsonb_build_object(
    'store', jsonb_build_object('id', st.id, 'code', st.code, 'name', st.name),
    'seats', (select jsonb_agg(jsonb_build_object('role', r, 'seats', _seats(st.id, r), 'used', _seats_used(st.id, r))
                               order by array_position(_store_roles(), r))
              from unnest(_store_roles()) r),
    'people', (select coalesce(jsonb_agg(x order by array_position(_store_roles(), (x ->> 'role')::user_role), x ->> 'name'), '[]')
               from (select jsonb_build_object('phone', p.phone, 'name', p.full_name, 'role', p.role, 'status', 'active',
                                               'user_id', p.id, 'last_active_at', p.last_active_at) as x
                     from profiles p where p.store_id = st.id and p.role = any (_store_roles())
                     union all
                     select jsonb_build_object('phone', i.key, 'name', i.value ->> 'name', 'role', i.value ->> 'role',
                                               'status', 'invited')
                     from app_config c, jsonb_each(c.value) i
                     where c.key = 'staff_invites' and i.value ->> 'store' = st.code
                       and (i.value ->> 'role')::user_role = any (_store_roles())
                       and not exists (select 1 from profiles x where x.phone = i.key)) t),
    'log', (select coalesce(jsonb_agg(jsonb_build_object('at', l.created_at, 'action', l.action, 'phone', l.phone,
                                                         'name', l.name, 'role', l.role, 'detail', l.detail,
                                                         'by', a.full_name) order by l.created_at desc), '[]')
            from (select * from store_access_log where store_id = st.id order by created_at desc limit 50) l
            left join profiles a on a.id = l.actor_id));
end $$;

create function public.ops_set_store_seats(p_store uuid, p_role public.user_role, p_seats int) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare before int;
begin
  perform _ops();
  if not exists (select 1 from stores where id = p_store) then
    perform _fail('STORE_NOT_FOUND', 'Unknown store.');
  end if;
  if not (p_role = any (_store_roles())) then
    perform _fail('BAD_ROLE', 'Pick a store role.');
  end if;
  if p_seats is null or p_seats < 0 or p_seats > 500 then
    perform _fail('BAD_SEATS', 'Seats must be a whole number from 0 to 500.');
  end if;
  if p_seats < _seats_used(p_store, p_role) then
    perform _fail('SEATS_IN_USE', format('%s people hold this role now. Remove some before lowering the seats to %s.',
                                         _seats_used(p_store, p_role), p_seats));
  end if;
  before := _seats(p_store, p_role);
  insert into store_seats (store_id, role, seats) values (p_store, p_role, p_seats)
  on conflict (store_id, role) do update set seats = excluded.seats, updated_at = now();
  if before <> p_seats then
    perform _store_log(p_store, 'seats', null, null, p_role, jsonb_build_object('from', before, 'to', p_seats));
  end if;
  return ops_store_access(p_store);
end $$;

-- Central adds a person to a store role. Riders, brand users and central staff can't be made store staff here.
create function public.ops_store_add_person(p_store uuid, p_phone text, p_role public.user_role, p_name text default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare r public.user_role;
begin
  perform _ops();
  select role into r from profiles where phone = _norm_phone(p_phone);
  if r is not null and r <> 'customer' and not (r = any (_store_roles())) then
    perform _fail('PERSON_HAS_ROLE', format('This number is a Vestra %s. Use a different number for store work.',
                                            replace(r::text, '_', ' ')));
  end if;
  perform _assign_store_role(p_phone, p_role, p_store, p_name);
  return ops_store_access(p_store);
end $$;

-- Central removes a person (or a pending invite) from a store. Their next Store Console request is refused.
create function public.ops_store_remove_person(p_store uuid, p_phone text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  ph text := _norm_phone(p_phone);
  pr profiles;
  inv jsonb;
begin
  perform _ops();
  select * into pr from profiles where phone = ph and store_id = p_store and role = any (_store_roles());
  if pr.id is not null then
    update profiles set role = 'customer', store_id = null where id = pr.id;
    perform _store_log(p_store, 'removed', ph, pr.full_name, pr.role);
    return ops_store_access(p_store);
  end if;
  inv := (select value -> ph from app_config where key = 'staff_invites');
  if inv ->> 'store' = (select code from stores where id = p_store) then
    update app_config set value = value - ph where key = 'staff_invites';
    perform _store_log(p_store, 'removed', ph, inv ->> 'name', (inv ->> 'role')::user_role, '{"invite": true}');
    return ops_store_access(p_store);
  end if;
  perform _fail('NOT_IN_STORE', 'This number isn''t on this store''s team.');
end $$;

-- Store Console ----------------------------------------------------------------------------------------------------

-- Opening Store Console: the person's profile and store, and when they were last active. Only store roles get in.
create function public.store_console_me() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _require(_store_roles());
begin
  if (select store_id from profiles where id = uid) is null then
    perform _fail('NO_STORE', 'Your account isn''t linked to a store. Ask your Vestra lead.');
  end if;
  update profiles set last_active_at = now() where id = uid;
  return me();
end $$;

select public._apply_grants();
