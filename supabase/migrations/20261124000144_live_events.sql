-- Instant live updates. The apps listen to live_events over Supabase Realtime and, on a row for them, re-call the RPC
-- they already poll. A row says only who should refresh (user_id), what about (topic) and which row (ref): no order
-- data, so nothing new is exposed. Each person reads only their own rows (RLS); nobody writes them but triggers.
--
-- Topics (ref is the order id unless said otherwise):
--   order           an order's status changed: its customer, picker, rider and the store's managers
--   pick            an order was given to (or taken from) a picker: that picker
--   floor_task      a store task was given to someone: that person (ref: floor_tasks.id)
--   delivery_offer  a delivery was offered to a rider: that rider
--   delivery        a delivery was offered, assigned or reassigned: the customer, the new rider and any rider it left
--   rider_location  the rider of an active delivery moved: the customer, at most once per order every 5 seconds
--   substitute      a substitute was proposed (customer) or answered or expired (the picker): migration 145
-- Rows older than a day are deleted by live_events_purge (Supabase cron, migration 148).

create table public.live_events (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.profiles (id) on delete cascade,
  topic text not null,
  ref uuid,
  created_at timestamptz not null default now()
);
create index live_events_user_idx on public.live_events (user_id, id);
create index live_events_ref_idx on public.live_events (ref, topic, created_at desc);
create index live_events_created_idx on public.live_events (created_at);
alter table public.live_events enable row level security;
revoke all on public.live_events from anon, authenticated;
grant select on public.live_events to authenticated;
create policy live_events_own on public.live_events for select to authenticated using (user_id = auth.uid());

-- Realtime sends inserts from this table to the person each row is for. PGlite and the local dev DB have no publication.
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.live_events;
  end if;
end $$;

-- One row for each distinct person given (nulls skipped).
create function public._live(p_users uuid[], p_topic text, p_ref uuid) returns void
language sql security definer set search_path = public, extensions as $$
  insert into live_events (user_id, topic, ref)
  select distinct u, p_topic, p_ref from unnest(p_users) u where u is not null
$$;

create function public._live_orders() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  if new.status is distinct from old.status then
    perform _live(array[new.customer_id, new.picker_id, (select rider_id from deliveries where order_id = new.id)]
                  || array(select id from profiles where store_id = new.store_id
                           and role in ('store_manager', 'assistant_store_manager')),
                  'order', new.id);
  end if;
  if new.picker_id is distinct from old.picker_id then
    perform _live(array[new.picker_id, old.picker_id], 'pick', new.id);
  end if;
  return null;
end $$;
create trigger orders_live after update of status, picker_id on public.orders
for each row execute function public._live_orders();

create function public._live_deliveries() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  if new.offered_to is not null and new.offered_to is distinct from old.offered_to then
    perform _live(array[new.offered_to], 'delivery_offer', new.order_id);
  end if;
  if (new.offered_to is not null and new.offered_to is distinct from old.offered_to)
     or new.rider_id is distinct from old.rider_id then
    perform _live(array[(select customer_id from orders where id = new.order_id), new.rider_id,
                        case when old.rider_id is distinct from new.rider_id then old.rider_id end],
                  'delivery', new.order_id);
  end if;
  return null;
end $$;
create trigger deliveries_live after update of offered_to, rider_id on public.deliveries
for each row execute function public._live_deliveries();

create function public._live_floor_tasks() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform _live(array[new.assigned_to], 'floor_task', new.id);
  return null;
end $$;
create trigger floor_tasks_live after insert or update of assigned_to on public.floor_tasks
for each row when (new.assigned_to is not null) execute function public._live_floor_tasks();

-- Riders ping every few seconds: the customer hears about it at most once per order every 5 seconds.
create function public._live_rider_locations() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare cust uuid;
begin
  select o.customer_id into cust from orders o join deliveries d on d.order_id = o.id
  where o.id = new.order_id and d.rider_id = new.rider_id and d.status in ('assigned', 'picked_up', 'arrived');
  if cust is not null and not exists (select 1 from live_events where ref = new.order_id and topic = 'rider_location'
                                      and created_at > now() - interval '5 seconds') then
    perform _live(array[cust], 'rider_location', new.order_id);
  end if;
  return null;
end $$;
create trigger rider_locations_live after insert on public.rider_locations
for each row when (new.order_id is not null) execute function public._live_rider_locations();

-- Keeps a day of events (scheduled on Supabase in migration 148).
create function public.live_events_purge() returns int
language sql security definer set search_path = public, extensions as $$
  with gone as (delete from live_events where created_at < now() - interval '1 day' returning 1)
  select count(*)::int from gone
$$;

-- Same as 20261113000141_otp_limits.sql plus live_events_purge kept for the server.
create or replace function public._apply_grants() returns void language plpgsql as $$
declare
  f record;
  service_only text[] := array['register_payment_order', 'confirm_payment', 'refunds_to_process', 'mark_refund',
                               'expire_unpaid_orders', 'complete_old_orders', 'redispatch_all', 'drone_event',
                               'push_targets', 'drop_push_token', 'call_numbers', 'sla_check',
                               'rider_settle', 'store_load_check', 'register_rider_deposit', 'picker_check',
                               'refund_not_sent', 'register_gift_card_payment',
                               'tryon_claim', 'tryon_finish', 'tryon_expired', 'tryon_purge',
                               'release_scheduled_orders',
                               'search_claim_tag_jobs', 'search_save_tags', 'search_fail_tag_job', 'search_purge',
                               'search_embed_work', 'search_save_embeddings', 'search_refresh_centroids',
                               'search_embed_failed',
                               'otp_send_allowed', 'live_events_purge'];
  triggers text[] := array['set_updated_at', 'audit_row', 'handle_new_user'];
begin
  -- Future migrations must opt in to exposing routines; CREATE FUNCTION otherwise grants PUBLIC execute.
  execute 'alter default privileges revoke execute on functions from public, anon, authenticated';
  execute 'alter default privileges in schema public revoke execute on functions from public, anon, authenticated';
  execute 'revoke execute on all functions in schema public from public, anon, authenticated';
  for f in select p.oid::regprocedure as sig, p.proname, p.prosecdef
           from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.prokind = 'f'
             and not exists (select 1 from pg_depend d where d.classid = 'pg_proc'::regclass
                             and d.objid = p.oid and d.deptype = 'e') loop
    if f.prosecdef then
      -- pg_temp must be explicit and last: otherwise temporary relations are searched first.
      execute format('alter function %s set search_path = pg_catalog, public, extensions, pg_temp', f.sig);
    end if;
    execute format('grant execute on function %s to service_role', f.sig);
    if left(f.proname, 1) <> '_' and not (f.proname = any (service_only)) and not (f.proname = any (triggers)) then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;
  end loop;
end $$;

select public._apply_grants();
