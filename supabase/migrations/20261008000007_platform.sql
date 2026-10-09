-- supabase-only: storage buckets, realtime and scheduled jobs. The local test database skips this file.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('product-images', 'product-images', true, 5242880, '{image/jpeg,image/png,image/webp}'), ('kyc', 'kyc', false, null, null)
on conflict (id) do nothing;

-- Product photos: anyone can view; a brand uploads into a folder named after its brand id, ops anywhere
-- (banners and category pictures go in "vestra/"). Compared as text so a non-uuid folder can't error.
create policy "product images readable" on storage.objects for select using (bucket_id = 'product-images');
create policy "brands upload product images" on storage.objects for insert to authenticated
  with check (bucket_id = 'product-images'
              and ((storage.foldername(name))[1] in (select public.my_brand_ids()::text) or public.is_ops()));
create policy "brands manage product images" on storage.objects for delete to authenticated
  using (bucket_id = 'product-images'
         and ((storage.foldername(name))[1] in (select public.my_brand_ids()::text) or public.is_ops()));

-- KYC files: private. People upload into a folder named after their own user id.
create policy "upload own kyc" on storage.objects for insert to authenticated
  with check (bucket_id = 'kyc' and (storage.foldername(name))[1] = auth.uid()::text);
create policy "read own kyc or ops" on storage.objects for select to authenticated
  using (bucket_id = 'kyc' and ((storage.foldername(name))[1] = auth.uid()::text or public.is_ops()));

-- Live updates for tracking screens, store queues and notifications.
alter publication supabase_realtime add table public.orders, public.deliveries, public.rider_locations,
  public.notifications;

-- Scheduled jobs. Enable the pg_cron extension in the Supabase dashboard first.
create extension if not exists pg_cron;
select cron.schedule('vestra-redispatch', '* * * * *', 'select public.redispatch_all()');
select cron.schedule('vestra-expire-unpaid', '* * * * *', 'select public.expire_unpaid_orders()');
select cron.schedule('vestra-complete-orders', '7 * * * *', 'select public.complete_old_orders()');
select cron.schedule('vestra-trim-locations', '30 3 * * *',
                     $$delete from public.rider_locations where recorded_at < now() - interval '30 days'$$);
