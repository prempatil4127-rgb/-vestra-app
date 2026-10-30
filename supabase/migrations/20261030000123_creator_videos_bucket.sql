-- supabase-only: creators' posts may carry a short MP4 video, up to 25 MB. The local test database skips this file.

update storage.buckets
set file_size_limit = 26214400, allowed_mime_types = '{image/jpeg,image/png,image/webp,video/mp4}'
where id = 'creators';
