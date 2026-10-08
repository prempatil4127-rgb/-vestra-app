-- Vetsra schema: 33 tables.
-- Money is always paise in bigint (Rs 1,299 = 129900). Times are timestamptz.

create schema if not exists extensions;
create extension if not exists postgis with schema extensions;
create extension if not exists pg_trgm with schema extensions;

create type public.user_role as enum ('customer', 'rider', 'store_staff', 'store_manager', 'brand_user', 'ops', 'admin');
create type public.kyc_status as enum ('pending', 'approved', 'rejected');
create type public.brand_status as enum ('pending', 'approved', 'suspended');
create type public.product_status as enum ('draft', 'in_review', 'live', 'rejected');
create type public.movement_reason as enum ('inbound', 'dispatch', 'return', 'adjust', 'damage');
create type public.shipment_status as enum ('notified', 'received');
create type public.order_status as enum ('placed', 'confirmed', 'picking', 'packed', 'out_for_delivery', 'arrived',
                                         'trying_on', 'delivered', 'return_requested', 'completed', 'cancelled');
create type public.delivery_mode as enum ('rider', 'drone');
create type public.payment_method as enum ('online', 'pay_at_door');
create type public.payment_state as enum ('pending', 'paid', 'partially_refunded', 'refunded', 'failed');
create type public.txn_status as enum ('created', 'captured', 'failed');
create type public.refund_status as enum ('pending_approval', 'processing', 'processed', 'failed');
create type public.delivery_status as enum ('pending', 'offered', 'assigned', 'picked_up', 'arrived', 'delivered', 'cancelled');
create type public.drone_status as enum ('requested', 'confirmed', 'in_flight', 'landed', 'delivered', 'cancelled', 'failed');
create type public.return_kind as enum ('at_door', 'after_delivery');
create type public.return_status as enum ('requested', 'received', 'refunded', 'closed');
create type public.return_grade as enum ('resell', 'refresh', 'back_to_brand', 'write_off');
create type public.payout_status as enum ('draft', 'approved', 'paid');
create type public.ticket_status as enum ('open', 'pending', 'resolved');
create type public.coupon_kind as enum ('flat', 'percent');
create type public.earning_kind as enum ('base', 'distance', 'incentive', 'tip');

-- People & places ---------------------------------------------------------

create table public.stores (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  name text not null,
  address text not null,
  location extensions.geography(point, 4326) not null,
  opens_at time not null default '08:00',
  closes_at time not null default '23:30',
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  role public.user_role not null default 'customer',
  full_name text check (char_length(full_name) <= 80),
  phone text,
  language text not null default 'en' check (language in ('en', 'hi', 'mr')),
  store_id uuid references public.stores (id),  -- set for store staff and managers
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.zones (
  id uuid primary key default gen_random_uuid(),
  store_id uuid not null references public.stores (id),
  name text not null,
  area extensions.geography(polygon, 4326) not null,
  delivery_fee bigint not null default 2900 check (delivery_fee >= 0),
  free_delivery_above bigint not null default 99900 check (free_delivery_above >= 0),
  rider_eta_min int not null default 12 check (rider_eta_min between 5 and 60),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index zones_area_idx on public.zones using gist (area);

create table public.drone_pads (
  id uuid primary key default gen_random_uuid(),
  partner_pad_ref text,
  society text not null,
  location extensions.geography(point, 4326) not null,
  max_payload_g int not null default 2500 check (max_payload_g > 0),
  drone_eta_min int not null default 9 check (drone_eta_min between 3 and 60),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.addresses (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  label text not null default 'Home' check (char_length(label) <= 30),
  society text check (char_length(society) <= 120),
  tower text check (char_length(tower) <= 40),
  flat text not null check (char_length(flat) between 1 and 40),
  floor text check (char_length(floor) <= 20),
  landmark text check (char_length(landmark) <= 120),
  location extensions.geography(point, 4326) not null,
  drone_pad_id uuid references public.drone_pads (id),
  is_default boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index addresses_user_idx on public.addresses (user_id);

create table public.rider_profiles (
  user_id uuid primary key references public.profiles (id) on delete cascade,
  vehicle_no text,
  kyc_status public.kyc_status not null default 'pending',
  home_store_id uuid references public.stores (id),
  is_online boolean not null default false,
  last_location extensions.geography(point, 4326),
  last_seen_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.kyc_documents (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  doc_type text not null check (doc_type in ('aadhaar', 'driving_licence', 'vehicle_rc', 'bank', 'selfie',
                                             'gst', 'pan', 'brand_authorisation')),
  file_path text not null,
  status public.kyc_status not null default 'pending',
  reviewed_by uuid references public.profiles (id),
  reviewed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- Catalog -----------------------------------------------------------------

create table public.brands (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  legal_name text,
  gstin text check (gstin ~ '^[0-9]{2}[A-Z0-9]{13}$'),
  pan text check (pan ~ '^[A-Z]{5}[0-9]{4}[A-Z]$'),
  commission_pct numeric(5, 2) not null default 20 check (commission_pct between 0 and 100),
  status public.brand_status not null default 'pending',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.brand_users (
  brand_id uuid not null references public.brands (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  role text not null default 'owner' check (role in ('owner', 'staff')),
  created_at timestamptz not null default now(),
  primary key (brand_id, user_id)
);

create table public.categories (
  id uuid primary key default gen_random_uuid(),
  parent_id uuid references public.categories (id),
  name text not null,
  slug text not null unique,
  sort int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.products (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references public.brands (id),
  category_id uuid not null references public.categories (id),
  title text not null check (char_length(title) between 3 and 120),
  description text check (char_length(description) <= 2000),
  fabric text,
  care text,
  gender text not null default 'unisex' check (gender in ('women', 'men', 'unisex')),
  occasions text[] not null default '{}',
  hsn_code text check (hsn_code ~ '^[0-9]{4,8}$'),
  gst_rate numeric(4, 2) not null default 5 check (gst_rate between 0 and 28),
  status public.product_status not null default 'draft',
  review_note text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index products_brand_idx on public.products (brand_id);
create index products_live_idx on public.products (category_id) where status = 'live';
create index products_title_trgm_idx on public.products using gin (lower(title) extensions.gin_trgm_ops);

create table public.product_images (
  id uuid primary key default gen_random_uuid(),
  product_id uuid not null references public.products (id) on delete cascade,
  file_path text not null,
  sort int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.skus (
  id uuid primary key default gen_random_uuid(),
  product_id uuid not null references public.products (id) on delete cascade,
  sku_code text not null unique,
  size text not null,
  colour text not null,
  colour_hex text not null default '#888888' check (colour_hex ~ '^#[0-9A-Fa-f]{6}$'),
  mrp bigint not null check (mrp > 0),
  price bigint not null check (price > 0),
  barcode text unique,
  weight_g int not null default 300 check (weight_g > 0),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (product_id, size, colour),
  check (price <= mrp)
);

-- Stock -------------------------------------------------------------------

create table public.inventory (
  store_id uuid not null references public.stores (id),
  sku_id uuid not null references public.skus (id),
  on_hand int not null default 0 check (on_hand >= 0),
  reserved int not null default 0 check (reserved >= 0),
  bin_code text,
  updated_at timestamptz not null default now(),
  primary key (store_id, sku_id),
  check (reserved <= on_hand)  -- the database itself refuses to oversell
);

create table public.inventory_movements (
  id bigint generated always as identity primary key,
  store_id uuid not null references public.stores (id),
  sku_id uuid not null references public.skus (id),
  change int not null check (change <> 0),
  reason public.movement_reason not null,
  ref_id uuid,
  by_user uuid references public.profiles (id),
  created_at timestamptz not null default now()
);
create index inventory_movements_idx on public.inventory_movements (store_id, sku_id, created_at desc);

create table public.inbound_shipments (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references public.brands (id),
  store_id uuid not null references public.stores (id),
  status public.shipment_status not null default 'notified',
  expected_at date,
  received_at timestamptz,
  created_by uuid references public.profiles (id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.inbound_items (
  shipment_id uuid not null references public.inbound_shipments (id) on delete cascade,
  sku_id uuid not null references public.skus (id),
  qty_expected int not null check (qty_expected > 0),
  qty_received int not null default 0 check (qty_received >= 0),
  qty_damaged int not null default 0 check (qty_damaged >= 0),
  primary key (shipment_id, sku_id)
);

-- Orders & money ----------------------------------------------------------

create table public.coupons (
  code text primary key check (code = upper(code) and char_length(code) between 3 and 20),
  kind public.coupon_kind not null,
  value bigint not null check (value > 0),  -- paise for flat, percent for percent
  min_order bigint not null default 0,
  max_discount bigint,
  uses_left int check (uses_left >= 0),     -- null means unlimited
  per_user_limit int not null default 1 check (per_user_limit > 0),
  valid_from timestamptz not null default now(),
  valid_to timestamptz not null,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (kind = 'flat' or value between 1 and 90)
);

create sequence public.order_no_seq start 1001;

create table public.orders (
  id uuid primary key default gen_random_uuid(),
  order_no text not null unique default 'VT-' || lpad(nextval('public.order_no_seq')::text, 6, '0'),
  customer_id uuid not null references public.profiles (id),
  store_id uuid not null references public.stores (id),
  zone_id uuid not null references public.zones (id),
  address_id uuid references public.addresses (id) on delete set null,
  address_snapshot jsonb not null,  -- copied at order time so later edits don't change old orders
  delivery_mode public.delivery_mode not null,
  try_at_door boolean not null default false,
  payment_method public.payment_method not null,
  payment_status public.payment_state not null default 'pending',
  status public.order_status not null default 'placed',
  subtotal bigint not null check (subtotal >= 0),
  delivery_fee bigint not null default 0 check (delivery_fee >= 0),
  discount bigint not null default 0 check (discount >= 0),
  total bigint not null check (total >= 0),
  final_total bigint check (final_total >= 0),  -- set at the door, after try-on
  coupon_code text references public.coupons (code),
  eta_at timestamptz not null,
  placed_at timestamptz not null default now(),
  confirmed_at timestamptz,
  delivered_at timestamptz,
  cancelled_at timestamptz,
  cancel_reason text,
  rating smallint check (rating between 1 and 5),
  rating_note text check (char_length(rating_note) <= 500),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (not (delivery_mode = 'drone' and try_at_door)),
  check (not (delivery_mode = 'drone' and payment_method = 'pay_at_door'))
);
create index orders_customer_idx on public.orders (customer_id, placed_at desc);
create index orders_store_status_idx on public.orders (store_id, status);

create table public.order_items (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders (id) on delete cascade,
  sku_id uuid not null references public.skus (id),
  qty int not null check (qty between 1 and 5),
  unit_price bigint not null check (unit_price > 0),
  returned_qty int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (returned_qty between 0 and qty)
);
create index order_items_order_idx on public.order_items (order_id);

create table public.payments (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders (id),
  purpose text not null default 'order' check (purpose in ('order', 'at_door')),
  provider_order_id text unique,
  provider_payment_id text unique,
  method text,
  amount bigint not null check (amount > 0),
  status public.txn_status not null default 'created',
  paid_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index payments_order_idx on public.payments (order_id);

create table public.refunds (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders (id),
  payment_id uuid references public.payments (id),
  amount bigint not null check (amount > 0),
  reason text not null,
  provider_refund_id text unique,
  status public.refund_status not null,
  approved_by uuid references public.profiles (id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.payouts (
  id uuid primary key default gen_random_uuid(),
  brand_id uuid not null references public.brands (id),
  period_start date not null,
  period_end date not null,
  gross_sales bigint not null default 0,
  commission bigint not null default 0,
  tcs bigint not null default 0,
  tds bigint not null default 0,
  net bigint not null default 0,
  status public.payout_status not null default 'draft',
  bank_ref text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (brand_id, period_start, period_end),
  check (period_end >= period_start)
);

create table public.rider_earnings (
  id uuid primary key default gen_random_uuid(),
  rider_id uuid not null references public.profiles (id),
  order_id uuid references public.orders (id),
  kind public.earning_kind not null,
  amount bigint not null check (amount >= 0),
  paid_at timestamptz,
  created_at timestamptz not null default now(),
  unique (rider_id, order_id, kind)
);

-- Delivery & returns ------------------------------------------------------

create table public.drone_jobs (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null unique references public.orders (id) on delete cascade,
  partner text not null,
  pad_id uuid not null references public.drone_pads (id),
  status public.drone_status not null default 'requested',
  payload_g int not null check (payload_g > 0),
  eta_at timestamptz,
  last_event jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.deliveries (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null unique references public.orders (id) on delete cascade,
  mode public.delivery_mode not null,
  rider_id uuid references public.profiles (id),
  drone_job_id uuid references public.drone_jobs (id),
  status public.delivery_status not null default 'pending',
  -- Readable only by the customer and ops (RLS). Riders check it through rider_complete().
  otp text not null check (otp ~ '^[0-9]{4}$'),
  otp_attempts int not null default 0,
  offered_to uuid references public.profiles (id),
  offer_expires_at timestamptz,
  declined_by uuid[] not null default '{}',
  assigned_at timestamptz,
  picked_at timestamptz,
  arrived_at timestamptz,
  done_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index deliveries_rider_idx on public.deliveries (rider_id) where status in ('assigned', 'picked_up', 'arrived');
create index deliveries_offer_idx on public.deliveries (offered_to) where status = 'offered';

create table public.rider_locations (
  id bigint generated always as identity primary key,
  rider_id uuid not null references public.profiles (id),
  order_id uuid references public.orders (id) on delete cascade,
  location extensions.geography(point, 4326) not null,
  recorded_at timestamptz not null default now()
);
create index rider_locations_order_idx on public.rider_locations (order_id, recorded_at desc);

create table public.returns (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders (id),
  kind public.return_kind not null,
  reason text not null,
  status public.return_status not null default 'requested',
  received_at timestamptz,
  refund_id uuid references public.refunds (id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.return_items (
  id uuid primary key default gen_random_uuid(),
  return_id uuid not null references public.returns (id) on delete cascade,
  order_item_id uuid not null references public.order_items (id),
  qty int not null check (qty > 0),
  grade public.return_grade,
  created_at timestamptz not null default now(),
  unique (return_id, order_item_id)
);

-- System ------------------------------------------------------------------

create table public.notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  kind text not null,
  title text not null,
  body text not null default '',
  data jsonb not null default '{}',
  read_at timestamptz,
  created_at timestamptz not null default now()
);
create index notifications_user_idx on public.notifications (user_id, created_at desc);

create table public.support_tickets (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id),
  order_id uuid references public.orders (id),
  subject text not null check (char_length(subject) between 3 and 120),
  status public.ticket_status not null default 'open',
  assigned_to uuid references public.profiles (id),
  messages jsonb not null default '[]',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.audit_logs (
  id bigint generated always as identity primary key,
  actor_id uuid,
  action text not null,
  table_name text not null,
  row_id text,
  before jsonb,
  after jsonb,
  created_at timestamptz not null default now()
);
create index audit_logs_row_idx on public.audit_logs (table_name, row_id, created_at desc);

create table public.app_config (
  key text primary key,
  value jsonb not null,
  is_public boolean not null default false,
  updated_at timestamptz not null default now()
);

-- Triggers ----------------------------------------------------------------

create function public.set_updated_at() returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end $$;

do $$
declare t text;
begin
  for t in select table_name from information_schema.columns
           where table_schema = 'public' and column_name = 'updated_at' loop
    execute format('create trigger set_updated_at before update on public.%I
                    for each row execute function public.set_updated_at()', t);
  end loop;
end $$;

-- Every change to these tables is written to audit_logs with who made it.
create function public.audit_row() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare j jsonb := case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end;
begin
  insert into audit_logs (actor_id, action, table_name, row_id, before, after)
  values (auth.uid(), lower(tg_op), tg_table_name,
          coalesce(j ->> 'id', j ->> 'code', j ->> 'key', j ->> 'user_id'),
          case when tg_op <> 'INSERT' then to_jsonb(old) end,
          case when tg_op <> 'DELETE' then to_jsonb(new) end);
  return coalesce(new, old);
end $$;

do $$
declare t text;
begin
  foreach t in array array['profiles', 'stores', 'zones', 'drone_pads', 'brands', 'products', 'skus', 'coupons',
                           'refunds', 'payouts', 'app_config', 'rider_profiles', 'kyc_documents'] loop
    execute format('create trigger audit after insert or update or delete on public.%I
                    for each row execute function public.audit_row()', t);
  end loop;
end $$;

-- New login -> profile. Staff phones listed in app_config.staff_invites get their role on first login.
create function public.handle_new_user() returns trigger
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
          case when inv ->> 'role' in ('store_staff', 'store_manager') then st end)
  on conflict (id) do nothing;

  if inv ->> 'role' = 'rider' then
    insert into rider_profiles (user_id, home_store_id, kyc_status, vehicle_no)
    values (new.id, st, coalesce((inv ->> 'kyc')::kyc_status, 'pending'), inv ->> 'vehicle_no');
  elsif inv ->> 'role' = 'brand_user' then
    insert into brand_users (brand_id, user_id, role)
    select id, new.id, 'owner' from brands where name = inv ->> 'brand';
  end if;
  return new;
end $$;

create trigger on_auth_user_created after insert on auth.users
for each row execute function public.handle_new_user();
