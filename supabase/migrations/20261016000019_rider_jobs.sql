-- supabase-only
-- Settle ended rider shifts (minimum pay top-ups) and target incentives every minute.
select cron.schedule('vestra-rider-settle', '* * * * *', 'select public.rider_settle()');
