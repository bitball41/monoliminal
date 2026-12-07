-- Restore the access model expected by Chat's signed group attachments.
update storage.buckets
set public = false
where id = 'liminal-group-media'
  and public;
