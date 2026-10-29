-- supabase-only
-- Every minute: send orders booked while the store was closed to the store once it opens.
select cron.schedule('vestra-release-scheduled', '* * * * *', 'select public.release_scheduled_orders()');

select public._apply_grants();
