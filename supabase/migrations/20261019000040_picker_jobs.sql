-- supabase-only
-- Hand waiting orders to online pickers every minute (the apps also do it whenever they refresh).
select cron.schedule('vestra-picker-check', '* * * * *', 'select public.picker_check()');
