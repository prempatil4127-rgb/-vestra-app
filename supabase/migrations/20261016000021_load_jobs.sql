-- supabase-only
-- Pause and reopen stores by rider load every minute.
select cron.schedule('vestra-store-load', '* * * * *', 'select public.store_load_check()');
