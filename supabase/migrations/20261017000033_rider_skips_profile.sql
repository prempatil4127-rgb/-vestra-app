-- Rider skips and the rider profile.
--
-- Skips: tapping Skip on an offer counts (an offer left to time out doesn't). Counts reset at midnight (India time).
-- Over rejection_limit skips in a day (3 by default) a rider gets no incentive bonuses for the rest of that day, a
-- target bonus whose window includes such a day isn't paid, and every skip over the limit costs rejection_fee
-- (₹10 by default, 0 turns it off) as a negative "penalty" earning. Ops can waive a rider's day in Console.
--
-- Profile: riders also upload their PAN card and a photo of their vehicle, and fill in their bio data (date of
-- birth, address, emergency contact, blood group). Ops approve a rider once every document and the bio data are in.

insert into app_config (key, value, is_public) values
  ('rejection_limit', '3', false),
  ('rejection_fee', '1000', false)
on conflict (key) do nothing;

-- Skip fees ------------------------------------------------------------------------------------------------------

alter type public.earning_kind add value if not exists 'penalty';
-- Penalties are the only negative earnings, so today's, weekly and payout totals subtract them as they are.
alter table public.rider_earnings drop constraint rider_earnings_amount_check;
alter table public.rider_earnings add constraint rider_earnings_amount_check check (amount >= 0 or kind::text = 'penalty');

create table public.rider_rejections (
  id uuid primary key default gen_random_uuid(),
  rider_id uuid not null references public.profiles (id),
  order_id uuid not null references public.orders (id),
  penalty_id uuid references public.rider_earnings (id) on delete set null,
  waived_at timestamptz,
  waived_by uuid references public.profiles (id),
  created_at timestamptz not null default now()
);
create index rider_rejections_rider_idx on public.rider_rejections (rider_id, created_at);
alter table public.rider_rejections enable row level security;

create function public._today_ist() returns timestamptz language sql stable as $$
  select date_trunc('day', now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata'
$$;

-- Skips that count today (ops can waive them).
create function public._skips_today(p_rider uuid) returns int
language sql stable security definer set search_path = public, extensions as $$
  select count(*)::int from rider_rejections
  where rider_id = p_rider and waived_at is null and created_at >= _today_ist()
$$;

create function public._over_skips(p_rider uuid) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select _skips_today(p_rider) > coalesce(_cfg('rejection_limit')::int, 3)
$$;

-- Went over the limit on any day between p_from and p_to (for target bonuses).
create function public._over_skips_between(p_rider uuid, p_from timestamptz, p_to timestamptz) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (select 1 from rider_rejections
                 where rider_id = p_rider and waived_at is null and created_at >= p_from and created_at < p_to
                 group by (created_at at time zone 'Asia/Kolkata')::date
                 having count(*) > coalesce(_cfg('rejection_limit')::int, 3))
$$;

-- Ops: today's skips per rider, and the settings.
create function public.ops_rider_skips() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  perform _ops();
  return jsonb_build_object(
    'limit', coalesce(_cfg('rejection_limit')::int, 3), 'fee', coalesce(_cfg('rejection_fee')::bigint, 1000),
    'riders', (select coalesce(jsonb_agg(x order by (x ->> 'skips')::int desc, x ->> 'name'), '[]') from (
      select jsonb_build_object(
        'user_id', rp.user_id, 'name', coalesce(p.full_name, 'Rider'), 'phone', p.phone, 'store', s.code,
        'skips', _skips_today(rp.user_id), 'over', _over_skips(rp.user_id),
        'waived', (select count(*) from rider_rejections j where j.rider_id = rp.user_id and j.waived_at is not null
                   and j.created_at >= _today_ist()),
        'fees', (select coalesce(-sum(e.amount), 0) from rider_rejections j join rider_earnings e on e.id = j.penalty_id
                 where j.rider_id = rp.user_id and j.waived_at is null and j.created_at >= _today_ist()),
        'last_skip_at', (select max(created_at) from rider_rejections j where j.rider_id = rp.user_id),
        'skipped', (select coalesce(jsonb_agg(jsonb_build_object('order_no', o.order_no, 'at', j.created_at,
                                                                 'waived', j.waived_at is not null) order by j.created_at), '[]')
                    from rider_rejections j join orders o on o.id = j.order_id
                    where j.rider_id = rp.user_id and j.created_at >= _today_ist())) as x
      from rider_profiles rp join profiles p on p.id = rp.user_id left join stores s on s.id = rp.home_store_id
      where rp.kyc_status = 'approved') r));
end $$;

-- Ops: clear a rider's skips for today. Their bonuses come back and today's unpaid skip fees are removed.
create function public.ops_waive_skips(p_rider uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops(); n int;
begin
  with w as (
    update rider_rejections set waived_at = now(), waived_by = uid
    where rider_id = p_rider and waived_at is null and created_at >= _today_ist()
    returning penalty_id
  )
  delete from rider_earnings e using w where e.id = w.penalty_id and e.paid_at is null;
  get diagnostics n = row_count;
  perform _notify(p_rider, 'skips_waived', 'Today''s skips cleared',
                  'Vestra cleared your skips for today. Bonuses are back on.', '{}');
  return jsonb_build_object('fees_removed', n);
end $$;

-- Profile ----------------------------------------------------------------------------------------------------------

alter table public.kyc_documents drop constraint kyc_documents_doc_type_check;
alter table public.kyc_documents add constraint kyc_documents_doc_type_check check (doc_type in (
  'aadhaar', 'driving_licence', 'vehicle_rc', 'bank', 'selfie', 'gst', 'pan', 'brand_authorisation', 'vehicle_photo'));

create or replace function public._rider_docs() returns text[] language sql immutable as $$
  select array['selfie', 'aadhaar', 'pan', 'driving_licence', 'vehicle_rc', 'vehicle_photo', 'bank']
$$;

create or replace function public._doc_label(p_type text) returns text language sql immutable as $$
  select case p_type when 'aadhaar' then 'Aadhaar' when 'driving_licence' then 'driving licence'
                     when 'vehicle_rc' then 'vehicle RC' when 'bank' then 'bank proof' when 'pan' then 'PAN card'
                     when 'vehicle_photo' then 'vehicle photo' else p_type end
$$;

alter table public.rider_profiles
  add column date_of_birth date,
  add column address text,
  add column emergency_name text,
  add column emergency_phone text,
  add column blood_group text check (blood_group in ('A+', 'A-', 'B+', 'B-', 'AB+', 'AB-', 'O+', 'O-'));

create function public._rider_bio(rp rider_profiles) returns jsonb language sql stable as $$
  select jsonb_build_object('date_of_birth', rp.date_of_birth, 'address', rp.address, 'emergency_name', rp.emergency_name,
                            'emergency_phone', rp.emergency_phone, 'blood_group', rp.blood_group,
                            'done', rp.date_of_birth is not null and rp.address is not null and rp.emergency_name is not null
                                    and rp.emergency_phone is not null and rp.blood_group is not null)
$$;

-- Rider: save their bio data (all fields together).
create function public.rider_save_bio(p jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  dob date;
  age int;
begin
  begin
    dob := (p ->> 'date_of_birth')::date;
  exception when others then
    perform _fail('BAD_DOB', 'Enter your date of birth as YYYY-MM-DD.');
  end;
  age := extract(year from age((now() at time zone 'Asia/Kolkata')::date, dob));
  if dob is null or age < 18 or age > 70 then
    perform _fail('BAD_DOB', 'Riders must be between 18 and 70 years old.');
  end if;
  if length(btrim(coalesce(p ->> 'address', ''))) not between 10 and 300 then
    perform _fail('BAD_ADDRESS', 'Enter your full home address.');
  end if;
  if length(btrim(coalesce(p ->> 'emergency_name', ''))) not between 2 and 60 then
    perform _fail('BAD_EMERGENCY_NAME', 'Enter the name of someone we can call in an emergency.');
  end if;
  if coalesce(p ->> 'emergency_phone', '') !~ '^[6-9][0-9]{9}$' then
    perform _fail('BAD_EMERGENCY_PHONE', 'Enter their 10-digit mobile number.');
  end if;
  if coalesce(p ->> 'blood_group', '') not in ('A+', 'A-', 'B+', 'B-', 'AB+', 'AB-', 'O+', 'O-') then
    perform _fail('BAD_BLOOD_GROUP', 'Pick your blood group.');
  end if;
  if (p ->> 'emergency_phone') = (select right(phone, 10) from profiles where id = uid) then
    perform _fail('BAD_EMERGENCY_PHONE', 'Use someone else''s number, not your own.');
  end if;
  update rider_profiles set date_of_birth = dob, address = btrim(p ->> 'address'),
    emergency_name = btrim(p ->> 'emergency_name'), emergency_phone = p ->> 'emergency_phone',
    blood_group = p ->> 'blood_group'
  where user_id = uid;
  return rider_kyc();
end $$;


-- Same as 20261008000004 plus counting the skip and, over the limit, its fee.
create or replace function public.rider_decline(p_order uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  lim int := coalesce(_cfg('rejection_limit')::int, 3);
  fee bigint := coalesce(_cfg('rejection_fee')::bigint, 1000);
  rid uuid;
  pid uuid;
  n int;
begin
  update deliveries set declined_by = array_append(declined_by, uid), status = 'pending', offered_to = null,
                        offer_expires_at = null
  where order_id = p_order and offered_to = uid and status = 'offered';
  if found then
    insert into rider_rejections (rider_id, order_id) values (uid, p_order) returning id into rid;
    n := _skips_today(uid);
    if n > lim and fee > 0 then
      insert into rider_earnings (rider_id, kind, amount, note)
      values (uid, 'penalty', -fee, format('Skip fee: %s (skip %s, %s allowed a day)',
                                         (select order_no from orders where id = p_order), n, lim))
      returning id into pid;
      update rider_rejections set penalty_id = pid where id = rid;
    end if;
    if n = lim + 1 then
      perform _notify(uid, 'skip_limit', 'Over today''s skip limit',
                      format('No bonuses for the rest of today%s. It resets at midnight.',
                             case when fee > 0 then format(', and each skip now costs %s', _rs(fee)) else '' end), '{}');
    end if;
    perform _dispatch(p_order);
  end if;
  return rider_jobs();
end $$;

-- Same as 20261016000018 apart from no bonus while the rider is over today's skip limit.
create or replace function public._rider_order_incentive() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare inc rider_incentives;
begin
  if (select fleet from rider_profiles where user_id = new.rider_id) <> 'own' or _over_skips(new.rider_id) then
    return null;
  end if;
  select i.* into inc from rider_incentives i join orders o on o.id = new.order_id
  where i.kind = 'per_order' and i.is_active and now() >= i.starts_at and now() < i.ends_at
    and (i.store_id is null or i.store_id = o.store_id)
  order by i.amount desc limit 1;
  if inc.id is not null then
    insert into rider_earnings (rider_id, order_id, kind, amount, incentive_id, note)
    values (new.rider_id, new.order_id, 'incentive', inc.amount, inc.id, inc.name)
    on conflict do nothing;
  end if;
  return null;
end $$;

-- Same as 20261016000018 apart from no target bonus for a rider who went over the skip limit in its window.
create or replace function public.rider_settle() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  b record;
  inc rider_incentives;
  r record;
  shifts int := 0;
  bonuses int := 0;
  v_online int;
  v_earned bigint;
  v_topup bigint;
  len_s int;
begin
  -- Riders who stopped pinging are counted offline from their last ping.
  update rider_sessions s set ended_at = greatest(s.started_at, rp.last_seen_at + interval '1 minute')
  from rider_profiles rp
  where rp.user_id = s.rider_id and s.ended_at is null
    and (rp.last_seen_at is null or rp.last_seen_at < now() - interval '5 minutes');

  for b in select bk.id, bk.rider_id, s.starts_at, s.ends_at, s.hourly_minimum
           from shift_bookings bk join rider_shifts s on s.id = bk.shift_id
           where bk.status = 'booked' and s.status = 'open' and s.ends_at < now()
           for update of bk skip locked loop
    len_s := extract(epoch from b.ends_at - b.starts_at)::int;
    v_online := least(_online_s(b.rider_id, b.starts_at, b.ends_at), len_s);
    v_earned := (select coalesce(sum(e.amount), 0) from rider_earnings e join deliveries d on d.order_id = e.order_id
               where e.rider_id = b.rider_id and d.done_at >= b.starts_at and d.done_at < b.ends_at);
    v_topup := 0;
    if v_online >= len_s * 0.8 then
      v_topup := greatest(0, (b.hourly_minimum * v_online / 3600.0)::bigint - v_earned);
      v_topup := (v_topup / 100) * 100;
      if v_topup > 0 then
        insert into rider_earnings (rider_id, kind, amount, shift_booking_id, note)
        values (b.rider_id, 'incentive', v_topup, b.id,
                format('Shift minimum, %s to %s', to_char(_ist(b.starts_at), 'DD Mon HH24:MI'), to_char(_ist(b.ends_at), 'HH24:MI')))
        on conflict do nothing;
        perform _notify(b.rider_id, 'shift_topup', 'Shift minimum paid',
                        format('We added %s so your shift pays its minimum.', _rs(v_topup)), jsonb_build_object('booking_id', b.id));
      end if;
    end if;
    update shift_bookings set status = case when v_online >= len_s * 0.8 then 'completed' else 'missed' end,
      online_s = v_online, earned = v_earned, topup = v_topup, settled_at = now()
    where id = b.id;
    shifts := shifts + 1;
  end loop;

  for inc in select * from rider_incentives where kind = 'target' and is_active and settled_at is null and ends_at < now()
             for update skip locked loop
    for r in select rp.user_id from rider_profiles rp
             where rp.kyc_status = 'approved' and rp.fleet = 'own' and (inc.store_id is null or rp.home_store_id = inc.store_id)
               and _rider_done(rp.user_id, inc.starts_at, inc.ends_at, inc.store_id) >= inc.target_orders
               and not _over_skips_between(rp.user_id, inc.starts_at, inc.ends_at) loop
      insert into rider_earnings (rider_id, kind, amount, incentive_id, note)
      values (r.user_id, 'incentive', inc.amount, inc.id, inc.name) on conflict do nothing;
      if found then
        bonuses := bonuses + 1;
        perform _notify(r.user_id, 'incentive_paid', 'Bonus earned',
                        format('You hit %s deliveries: %s added for %s.', inc.target_orders, _rs(inc.amount), inc.name),
                        jsonb_build_object('incentive_id', inc.id));
      end if;
    end loop;
    update rider_incentives set settled_at = now() where id = inc.id;
  end loop;
  return jsonb_build_object('shifts', shifts, 'bonuses', bonuses);
end $$;

-- Same as 20261017000032 plus today's skips.
create or replace function public.rider_jobs() returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  rp rider_profiles;
  today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  select * into rp from rider_profiles where user_id = uid;
  return jsonb_build_object(
    'online', coalesce(rp.is_online, false), 'kyc_status', rp.kyc_status,
    'skips', jsonb_build_object('today', _skips_today(uid), 'limit', coalesce(_cfg('rejection_limit')::int, 3),
                                'fee', coalesce(_cfg('rejection_fee')::bigint, 1000), 'over', _over_skips(uid)),
    'cash', jsonb_build_object('held', _cash_held(uid), 'limit', _cash_limit(uid), 'blocked', _cash_blocked(uid)),
    'returning', rp.returning_since is not null, 'back_at_store_m', coalesce(_cfg('back_at_store_m')::int, 200),
    'home', (select jsonb_build_object('name', name, 'lat', _lat(location), 'lng', _lng(location))
             from stores where id = rp.home_store_id),
    'offer', (select jsonb_build_object(
                'order_id', o.id, 'order_no', o.order_no, 'mode', o.delivery_mode,
                'expires_in', greatest(ceil(extract(epoch from d.offer_expires_at - now())), 0),
                'pickup', case when o.delivery_mode = 'drone'
                               then (select pd.society from drone_jobs j join drone_pads pd on pd.id = j.pad_id
                                     where j.order_id = o.id)
                               else (select name from stores where id = o.store_id) end,
                'drop', coalesce(o.address_snapshot ->> 'society', o.address_snapshot ->> 'landmark', 'Customer'),
                'items', (select sum(qty) from order_items where order_id = o.id),
                'try_at_door', o.try_at_door, 'pay', _rider_pay(o.id))
              from deliveries d join orders o on o.id = d.order_id
              where d.offered_to = uid and d.status = 'offered' and d.offer_expires_at > now()
              order by d.offer_expires_at limit 1),
    'active', (select coalesce(jsonb_agg(jsonb_build_object(
                 'order_id', o.id, 'order_no', o.order_no, 'status', o.status, 'delivery_status', d.status,
                 'mode', o.delivery_mode, 'try_at_door', o.try_at_door, 'payment_method', o.payment_method,
                 'eta_at', o.eta_at,
                 'payment_status', o.payment_status, 'total', o.total, 'final_total', o.final_total,
                 'amount_due', case when o.payment_method = 'pay_at_door' then o.final_total end,
                 'door_payment', (select status from payments where order_id = o.id and purpose = 'at_door'
                                  order by created_at desc limit 1),
                 'store', (select jsonb_build_object('name', name, 'address', address, 'lat', _lat(location),
                                                     'lng', _lng(location)) from stores where id = o.store_id),
                 'drop', o.address_snapshot - 'phone' - 'name',
                 'customer', jsonb_build_object('name', coalesce(o.address_snapshot ->> 'name', 'Customer'),
                                                'phone_last4', right(o.address_snapshot ->> 'phone', 4)),
                 'items', _order_items_json(o.id), 'pay', _rider_pay(o.id))
                 order by d.assigned_at), '[]')
               from deliveries d join orders o on o.id = d.order_id
               where d.rider_id = uid and d.status in ('assigned', 'picked_up', 'arrived')),
    'today', (select jsonb_build_object('deliveries', count(distinct order_id), 'earnings', coalesce(sum(amount), 0))
              from rider_earnings where rider_id = uid and (created_at at time zone 'Asia/Kolkata')::date = today));
end $$;

-- Same as 20261008000004 plus the rider's recent skip fees (they have no order, so "recent" skips them).
create or replace function public.rider_earnings_summary() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare
  uid uuid := _require(array['rider']::user_role[]);
  today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  return jsonb_build_object(
    'today', (select coalesce(sum(amount), 0) from rider_earnings
              where rider_id = uid and (created_at at time zone 'Asia/Kolkata')::date = today),
    'week', (select coalesce(sum(amount), 0) from rider_earnings
             where rider_id = uid and created_at > now() - interval '7 days'),
    'unpaid', (select coalesce(sum(amount), 0) from rider_earnings where rider_id = uid and paid_at is null),
    'fees', (select coalesce(jsonb_agg(jsonb_build_object('note', note, 'amount', -amount, 'at', created_at)
                                       order by created_at desc), '[]')
             from (select * from rider_earnings where rider_id = uid and kind = 'penalty'
                   order by created_at desc limit 20) f),
    'recent', (select coalesce(jsonb_agg(jsonb_build_object('order_no', o.order_no, 'amount', t.amount, 'at', t.at)
                                         order by t.at desc), '[]')
               from (select order_id, sum(amount) as amount, max(created_at) as at from rider_earnings
                     where rider_id = uid group by order_id order by max(created_at) desc limit 30) t
               join orders o on o.id = t.order_id));
end $$;

-- Same as 20261017000032 plus checks for the skip limit and fee.
create or replace function public.ops_set_config(p_key text, p_value jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _ops();
  if p_key = 'staff_invites' then
    perform _fail('NOT_ALLOWED', 'Use Users & roles to invite staff.');
  end if;
  if p_key in ('search_hints', 'popular_searches') and not (
       jsonb_typeof(p_value) = 'array'
       and jsonb_array_length(p_value) between 1 and 20
       and not exists (select 1 from jsonb_array_elements(p_value) w
                       where jsonb_typeof(w) <> 'string' or length(btrim(w #>> '{}')) not between 1 and 30)) then
    perform _fail('BAD_WORDS', 'Use 1 to 20 words or short phrases, each up to 30 letters.');
  end if;
  if p_key = 'surge_enabled' and jsonb_typeof(p_value) <> 'boolean' then
    perform _fail('BAD_SETTING', 'Use true or false.');
  end if;
  if p_key = 'surge_fee' and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 0 and 10000
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SURGE_FEE', 'The surge fee is in paise: a whole number from 0 to 10000 (₹0 to ₹100).');
  end if;
  if p_key in ('cash_limit', 'cash_limit_new', 'cash_new_rider_deliveries') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 0 and 10000000
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SETTING', 'Use a whole number (limits are in paise: 50000 = ₹500).');
  end if;
  if p_key in ('rejection_limit', 'rejection_fee') and not (jsonb_typeof(p_value) = 'number'
       and (p_value #>> '{}')::numeric between 0 and case p_key when 'rejection_limit' then 50 else 100000 end
       and (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)) then
    perform _fail('BAD_SETTING', 'Use a whole number: skips 0 to 50, fee in paise 0 to 100000 (1000 = ₹10).');
  end if;
  update app_config set value = p_value where key = p_key;
  if not found then
    perform _fail('UNKNOWN_SETTING', 'Unknown setting.');
  end if;
  return ops_config();
end $$;

-- Same as 20261009000013 plus the rider's name, phone and bio data.
create or replace function public.rider_kyc() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare uid uuid := _require(array['rider']::user_role[]);
begin
  return (select jsonb_build_object(
    'kyc_status', r.kyc_status, 'vehicle_no', r.vehicle_no, 'required', to_jsonb(_rider_docs()),
    'name', (select full_name from profiles where id = r.user_id), 'phone', (select phone from profiles where id = r.user_id),
    'bio', _rider_bio(r),
    'documents', (select coalesce(jsonb_object_agg(k.doc_type, jsonb_build_object(
                    'id', k.id, 'status', k.status, 'note', k.note, 'file_path', k.file_path,
                    'uploaded_at', k.updated_at)), '{}')
                  from kyc_documents k where k.user_id = r.user_id))
    from rider_profiles r where r.user_id = uid);
end $$;

-- Same as 20261016000018 plus each rider's bio data.
create or replace function public.ops_riders() returns jsonb
language plpgsql stable security definer set search_path = public, extensions as $$
declare week_start timestamptz := date_trunc('week', now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata';
begin
  perform _ops();
  return (select coalesce(jsonb_agg(jsonb_build_object(
    'user_id', r.user_id, 'name', p.full_name, 'phone', p.phone, 'kyc_status', r.kyc_status,
    'vehicle_no', r.vehicle_no, 'bio', _rider_bio(r), 'store', s.code, 'store_id', r.home_store_id, 'fleet', r.fleet, 'partner', r.partner,
    'online', r.is_online and r.last_seen_at > now() - interval '2 minutes', 'last_seen_at', r.last_seen_at,
    'lat', _lat(r.last_location), 'lng', _lng(r.last_location),
    'active_order', (select o.order_no from deliveries d join orders o on o.id = d.order_id
                     where d.rider_id = r.user_id and d.status in ('assigned', 'picked_up', 'arrived') limit 1),
    'week_deliveries', _rider_done(r.user_id, week_start, now()),
    'week_pay', (select coalesce(sum(amount), 0) from rider_earnings where rider_id = r.user_id and created_at >= week_start),
    'documents', (select coalesce(jsonb_object_agg(k.doc_type, jsonb_build_object(
                    'id', k.id, 'status', k.status, 'note', k.note, 'file_path', k.file_path,
                    'uploaded_at', k.updated_at)), '{}')
                  from kyc_documents k where k.user_id = r.user_id),
    'docs_done', (select count(*) from kyc_documents k
                  where k.user_id = r.user_id and k.doc_type = any (_rider_docs()) and k.status <> 'rejected'))
    order by r.kyc_status, p.full_name), '[]')
    from rider_profiles r join profiles p on p.id = r.user_id left join stores s on s.id = r.home_store_id);
end $$;

-- Same as 20261009000013 apart from also needing the bio data to approve.
create or replace function public.ops_set_rider_kyc(p_user uuid, p_status public.kyc_status) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops();
begin
  if p_status = 'approved' and exists (
       select 1 from unnest(_rider_docs()) d
       where not exists (select 1 from kyc_documents k where k.user_id = p_user and k.doc_type = d and k.status <> 'rejected')) then
    perform _fail('DOCS_MISSING', 'This rider hasn''t uploaded every document yet, or one needs fixing.');
  end if;
  if p_status = 'approved' and not coalesce((select (_rider_bio(r) ->> 'done')::boolean from rider_profiles r
                                            where r.user_id = p_user), false) then
    perform _fail('BIO_MISSING', 'This rider hasn''t filled in their bio data yet.');
  end if;
  update rider_profiles set kyc_status = p_status,
    is_online = case when p_status = 'approved' then is_online else false end
  where user_id = p_user;
  if not found then
    perform _fail('RIDER_NOT_FOUND', 'Unknown rider.');
  end if;
  if p_status = 'approved' then
    update kyc_documents set status = 'approved', reviewed_by = uid, reviewed_at = now()
    where user_id = p_user and status = 'pending';
    perform _notify(p_user, 'kyc_reviewed', 'You''re approved', 'Go online to start getting orders.');
  elsif p_status = 'rejected' then
    perform _notify(p_user, 'kyc_reviewed', 'Your rider account is paused', 'Contact your Vestra lead to know more.');
  end if;
  return jsonb_build_object('kyc_status', p_status);
end $$;

select public._apply_grants();
