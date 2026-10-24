-- supabase-only: the public bucket for review photos. The local test database skips this file.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('reviews', 'reviews', true, 5242880, '{image/jpeg,image/png,image/webp}')
on conflict (id) do nothing;

create policy "review photos readable" on storage.objects for select using (bucket_id = 'reviews');
create policy "review photos uploaded by their owner" on storage.objects for insert to authenticated
  with check (bucket_id = 'reviews' and (storage.foldername(name))[1] = auth.uid()::text);
create policy "review photos removed by their owner" on storage.objects for delete to authenticated
  using (bucket_id = 'reviews' and (storage.foldername(name))[1] = auth.uid()::text);
