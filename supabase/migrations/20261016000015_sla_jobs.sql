-- supabase-only: faster re-offers and SLA alerts. The local test database skips this file.
-- pg_cron 1.5+ accepts second intervals. Scheduling an existing job name replaces its schedule.

-- With 20-second offers, a once-a-minute job could leave an expired offer sitting for up to 40 seconds.
select cron.schedule('vestra-redispatch', '10 seconds', 'select public.redispatch_all()');
select cron.schedule('vestra-sla-check', '10 seconds', 'select public.sla_check()');

alter publication supabase_realtime add table public.order_events;
