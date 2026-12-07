-- Chat resolves group attachments through short-lived URLs for members only.
drop policy if exists group_media_members_read on storage.objects;
create policy group_media_members_read
on storage.objects
for select
to authenticated
using (
  bucket_id = 'liminal-group-media'
  and exists (
    select 1 from public.dms d
    where d.is_group
      and d.id::text = (storage.foldername(name))[1]
      and (select private.chat_username()) = any(d.participants)
  )
);

create policy chat_group_images_member_insert
on storage.objects
for insert
to authenticated
with check (
  bucket_id = 'liminal-group-media'
  and cardinality(storage.foldername(name)) = 2
  and (storage.foldername(name))[2] = (select auth.uid())::text
  and lower(storage.extension(name)) in ('jpg', 'jpeg', 'png', 'webp', 'gif')
  and char_length(name) between 1 and 500
  and exists (
    select 1 from public.dms d
    where d.is_group
      and d.id::text = (storage.foldername(name))[1]
      and (select private.chat_username()) = any(d.participants)
  )
  and exists (
    select 1 from public.app_settings
    where key = 'uploads_enabled' and value = 'true'
  )
);
