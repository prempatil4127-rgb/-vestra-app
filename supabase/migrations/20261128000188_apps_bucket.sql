-- supabase-only: the public bucket for the Android APKs (vestranow.com/demo and the in-app update popup link here),
-- so APK files stay out of git. Only the service role uploads (Supabase CLI); anyone can download.
-- The local test database skips this file.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('apps', 'apps', true, 104857600, '{application/vnd.android.package-archive,application/octet-stream}')
on conflict (id) do nothing;
