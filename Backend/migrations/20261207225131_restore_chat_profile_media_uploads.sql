create policy chat_profile_media_insert
on storage.objects
for insert
to authenticated
with check (
  bucket_id = 'liminal-pfp'
  and (storage.foldername(name))[1] = (select auth.uid())::text
  and char_length(name) between 1 and 500
  and (select private.chat_username()) is not null
);
