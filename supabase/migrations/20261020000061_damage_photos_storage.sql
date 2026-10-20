-- supabase-only: the private "damage" bucket for damage case photos. The local test database skips this file; the
-- local server applies the same rule through can_see_damage_photo.
--
-- A store manager uploads into a folder named after their user id. The uploader, Vestra ops, the person the case is
-- against and the managers of the case's store can open a photo (can_see_damage_photo, in the damage cases migration).

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('damage', 'damage', false, 5242880, '{image/jpeg,image/png,image/webp}')
on conflict (id) do nothing;

create policy "upload own damage photos" on storage.objects for insert to authenticated
  with check (bucket_id = 'damage' and (storage.foldername(name))[1] = auth.uid()::text);
create policy "read damage photos on a case" on storage.objects for select to authenticated
  using (bucket_id = 'damage' and public.can_see_damage_photo(name));
