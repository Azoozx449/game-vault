-- images: 2 MB per file, and people can delete their own pictures
update storage.buckets set file_size_limit = 2097152 where id in ('covers', 'avatars');
drop policy if exists "avatar delete" on storage.objects;
create policy "avatar delete" on storage.objects for delete to authenticated using (bucket_id = 'avatars' and (storage.foldername(name))[1] = auth.uid()::text);
