-- Let users delete their own tank camera snapshots from the app (files under <user_id>/...).
create policy "Users delete their own tank snapshots"
  on storage.objects for delete
  to authenticated
  using (
    bucket_id = 'tank-snapshots'
    and (storage.foldername(name))[1] = auth.uid()::text
  );
