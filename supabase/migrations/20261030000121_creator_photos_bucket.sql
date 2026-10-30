-- supabase-only: the public bucket for creators' post photos. The local test database skips this file.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('creators', 'creators', true, 5242880, '{image/jpeg,image/png,image/webp}')
on conflict (id) do nothing;

create policy "creator photos readable" on storage.objects for select using (bucket_id = 'creators');
create policy "creator photos uploaded by their owner" on storage.objects for insert to authenticated
  with check (bucket_id = 'creators' and (storage.foldername(name))[1] = auth.uid()::text);
create policy "creator photos removed by their owner" on storage.objects for delete to authenticated
  using (bucket_id = 'creators' and (storage.foldername(name))[1] = auth.uid()::text);
