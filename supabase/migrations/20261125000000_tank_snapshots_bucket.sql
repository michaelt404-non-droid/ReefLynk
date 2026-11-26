-- Private bucket for ESP32-CAM tank snapshots (written by the upload-snapshot edge function
-- with the service role). Each user can only read files under their own folder: <user_id>/...
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('tank-snapshots', 'tank-snapshots', false, 1500000, array['image/jpeg'])
on conflict (id) do nothing;

create policy "Users read their own tank snapshots"
  on storage.objects for select
  to authenticated
  using (
    bucket_id = 'tank-snapshots'
    and (storage.foldername(name))[1] = auth.uid()::text
  );
