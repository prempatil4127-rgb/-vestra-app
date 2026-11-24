-- supabase-only
-- Live update rows (migration 144) are only a "refresh now" signal: delete those over a day old, every hour.
select cron.schedule('vestra-live-events-purge', '7 * * * *', 'select public.live_events_purge()');

select public._apply_grants();
