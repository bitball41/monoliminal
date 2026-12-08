drop policy if exists liminal_stickers_staff_insert on storage.objects;
create policy liminal_stickers_staff_insert
on storage.objects
for insert
to authenticated
with check (
  bucket_id = 'liminal-stickers'
  and (storage.foldername(name))[1] in ('sticker', 'emoji')
  and (storage.foldername(name))[2] = (select auth.uid())::text
  and char_length(name) <= 300
  and (select private.chat_has_rank(4))
);
