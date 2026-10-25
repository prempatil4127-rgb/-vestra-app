-- supabase-only: the private bucket for try-on photos and results. The local test database skips this file.
-- Shoppers upload, read and delete only inside their own folder; the GPU worker uses the service key.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('tryon', 'tryon', false, 8388608, '{image/jpeg,image/png,image/webp}')
on conflict (id) do nothing;

create policy "tryon photos read by their owner" on storage.objects for select to authenticated
  using (bucket_id = 'tryon' and (storage.foldername(name))[1] = auth.uid()::text);
create policy "tryon photos uploaded by their owner" on storage.objects for insert to authenticated
  with check (bucket_id = 'tryon' and (storage.foldername(name))[1] = auth.uid()::text);
create policy "tryon photos removed by their owner" on storage.objects for delete to authenticated
  using (bucket_id = 'tryon' and (storage.foldername(name))[1] = auth.uid()::text);
