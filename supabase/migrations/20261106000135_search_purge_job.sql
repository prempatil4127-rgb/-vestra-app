-- supabase-only
-- Search jobs on Supabase's cron (the local dev API has no cron):
--   - the nightly retag at 02:30 IST (21:00 UTC): queues the live catalogue for the AI tagger (_search_retag_all,
--     migration 134); the search worker, running all the time, works through it
--   - search log retention at 03:15 UTC: searches lose who made them after 30 days and are deleted after 90
select cron.schedule('vestra-search-retag', '0 21 * * *', 'select public._search_retag_all()');
select cron.schedule('vestra-search-purge', '15 3 * * *', 'select public.search_purge()');
-- Category centroids for meaning search on a big catalogue (migration 137), after the night's embeddings.
select cron.schedule('vestra-search-centroids', '30 4 * * *', 'select public.search_refresh_centroids()');

select public._apply_grants();
