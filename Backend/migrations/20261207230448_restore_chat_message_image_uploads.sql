-- Channel and one-to-one DM images use this same account-folder layout.
create policy chat_message_images_own_insert
on storage.objects
for insert
to authenticated
with check (
  bucket_id = 'liminal-media'
  and cardinality(storage.foldername(name)) = 1
  and (storage.foldername(name))[1] = (select auth.uid())::text
  and lower(storage.extension(name)) in ('jpg', 'jpeg', 'png', 'webp', 'gif')
  and char_length(name) between 1 and 500
  and (select private.chat_username()) is not null
  and exists (
    select 1 from public.app_settings
    where key = 'uploads_enabled' and value = 'true'
  )
);
