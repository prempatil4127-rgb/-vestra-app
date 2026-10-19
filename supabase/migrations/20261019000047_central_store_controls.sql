-- Store hours, pausing and rider-load auto-pause are run by Vestra's central team from the console (Store access),
-- not by the store: Store Console shows these settings to the store's managers but can't change them. The store's
-- leads are told when central pauses or resumes their store.

drop function public.store_set_hours(text, text);
drop function public.store_pause(boolean, text);

-- Same as store_set_hours in 20261019000046, for central and any store.
create function public.ops_set_store_hours(p_store uuid, p_opens text, p_closes text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _ops();
  o time;
  c time;
begin
  begin
    o := p_opens::time;
    c := p_closes::time;
  exception when others then
    perform _fail('BAD_HOURS', 'Use times like 08:00 and 23:30.');
  end;
  if o >= c then
    perform _fail('BAD_HOURS', 'The store has to open before it closes.');
  end if;
  update stores set opens_at = o, closes_at = c where id = p_store;
  if not found then
    perform _fail('STORE_NOT_FOUND', 'Unknown store.');
  end if;
  insert into audit_logs (actor_id, action, table_name, row_id, after)
  values (uid, 'set_hours', 'stores', p_store::text, jsonb_build_object('opens_at', o, 'closes_at', c));
  return ops_store_load(p_store) -> 0;
end $$;

-- Same as store_pause in 20261019000046, for central and any store, and the store's leads hear about it.
create function public.ops_pause_store(p_store uuid, p_on boolean, p_note text default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  uid uuid := _ops();
  st stores;
  l jsonb;
begin
  select * into st from stores where id = p_store;
  if st.id is null then
    perform _fail('STORE_NOT_FOUND', 'Unknown store.');
  end if;
  l := _store_load(p_store);
  if p_on then
    if length(btrim(coalesce(p_note, ''))) < 3 then
      perform _fail('REASON_REQUIRED', 'Say why the store is pausing.');
    end if;
    update stores set paused_at = now(), pause_reason = 'manual', pause_note = btrim(p_note) where id = p_store;
  else
    update stores set paused_at = null, pause_reason = null, pause_note = null, load_high_since = null, load_low_since = null
    where id = p_store;
  end if;
  insert into store_load_events (store_id, kind, reason, load_factor, waiting, free_riders, online_riders)
  values (p_store, case when p_on then 'paused' else 'reopened' end, case when p_on then 'manual' end,
          (l ->> 'load_factor')::numeric, (l ->> 'waiting')::int, (l ->> 'free_riders')::int, (l ->> 'online_riders')::int);
  insert into audit_logs (actor_id, action, table_name, row_id, after)
  values (uid, case when p_on then 'pause' else 'resume' end, 'stores', p_store::text, jsonb_build_object('note', btrim(p_note)));
  perform _notify_store_leads(p_store, case when p_on then 'store_paused' else 'store_reopened' end,
    case when p_on then st.code || ' paused by Vestra' else st.code || ' is taking orders again' end,
    case when p_on then btrim(p_note) else 'Vestra reopened the store for new orders.' end,
    jsonb_build_object('store_id', p_store));
  return ops_store_load(p_store) -> 0;
end $$;

-- Same as 20261019000046 apart from being central's only again.
create or replace function public.ops_set_auto_pause(p_store uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare uid uuid := _ops();
begin
  update stores set auto_pause = p_on,
                    paused_at = case when p_on or pause_reason = 'manual' then paused_at end,
                    pause_reason = case when p_on or pause_reason = 'manual' then pause_reason end,
                    load_high_since = null, load_low_since = null
  where id = p_store;
  if not found then
    perform _fail('STORE_NOT_FOUND', 'Unknown store.');
  end if;
  insert into audit_logs (actor_id, action, table_name, row_id, after)
  values (uid, 'set_auto_pause', 'stores', p_store::text, jsonb_build_object('auto_pause', p_on));
  return (select x from jsonb_array_elements(ops_store_load(p_store)) x);
end $$;

select public._apply_grants();
