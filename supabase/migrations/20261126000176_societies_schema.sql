-- Geofencing phase 2, schema: housing societies (gated communities) with their gates and towers. Ops draw them,
-- approve ones suggested from customers' addresses, or import them once from OpenStreetMap (177). Addresses inside
-- an approved society point at it (178), and a delivery keeps where the rider finished it (done_location, written at
-- completion by migration 180) so bad pins can be fixed (179).

create table if not exists public.societies (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 1 and 120),
  aliases text[] not null default '{}',
  area extensions.geography(polygon, 4326) not null,
  rules text not null default 'riders_inside' check (rules in ('riders_inside', 'meet_at_gate', 'security_call')),
  rules_note text check (char_length(rules_note) <= 200),
  status text not null default 'suggested' check (status in ('suggested', 'approved', 'rejected')),
  source text not null default 'ops' check (source in ('ops', 'orders', 'osm')),
  osm_id text unique,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists societies_area_idx on public.societies using gist (area);
alter table public.societies enable row level security;

create table if not exists public.society_gates (
  id uuid primary key default gen_random_uuid(),
  society_id uuid not null references public.societies (id) on delete cascade,
  name text not null check (char_length(name) between 1 and 60),
  location extensions.geography(point, 4326) not null,
  note text check (char_length(note) <= 200),
  is_main boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists society_gates_society_idx on public.society_gates (society_id);
create index if not exists society_gates_location_idx on public.society_gates using gist (location);
alter table public.society_gates enable row level security;

create table if not exists public.society_towers (
  id uuid primary key default gen_random_uuid(),
  society_id uuid not null references public.societies (id) on delete cascade,
  name text not null check (char_length(name) between 1 and 40),
  location extensions.geography(point, 4326),
  created_at timestamptz not null default now()
);
create index if not exists society_towers_society_idx on public.society_towers (society_id);
alter table public.society_towers enable row level security;

alter table public.addresses add column if not exists society_id uuid references public.societies (id) on delete set null;
alter table public.addresses add column if not exists tower_id uuid references public.society_towers (id) on delete set null;
create index if not exists addresses_society_idx on public.addresses (society_id) where society_id is not null;

-- Where the rider was when they finished the delivery (migration 180 writes it).
alter table public.deliveries add column if not exists done_location extensions.geography(point, 4326);

-- Minutes from the gate to the door, added to ETAs inside a society. 0 until migration 180 learns it.
create or replace function public._society_inside_min(p_society uuid) returns int
language sql stable security definer set search_path = public, extensions as $$
  select 0
$$;

select public._apply_grants();
