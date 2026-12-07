-- Restore topic authorization without letting browser clients forge chat events.
drop policy if exists chat_live_read on realtime.messages;
create policy chat_live_read on realtime.messages for select to authenticated
using (
  extension = 'broadcast'
  and (select realtime.topic()) = 'chat:live'
  and (select private.chat_username()) is not null
);

drop policy if exists chat_user_read on realtime.messages;
create policy chat_user_read on realtime.messages for select to authenticated
using (
  extension = 'broadcast'
  and (select realtime.topic()) = 'chat:user:' || (select private.chat_username())
);

drop policy if exists chat_voice_signal_read on realtime.messages;
create policy chat_voice_signal_read on realtime.messages for select to authenticated
using (
  extension = 'broadcast'
  and (select realtime.topic()) = 'liminal-voice-signal'
  and (select private.chat_username()) is not null
);

drop policy if exists chat_voice_signal_write on realtime.messages;
create policy chat_voice_signal_write on realtime.messages for insert to authenticated
with check (
  extension = 'broadcast'
  and (select realtime.topic()) = 'liminal-voice-signal'
  and (select private.chat_username()) is not null
);

drop policy if exists chat_private_voice_read on realtime.messages;
create policy chat_private_voice_read on realtime.messages for select to authenticated
using (
  extension = 'broadcast'
  and (select private.chat_private_voice_topic_allowed(realtime.topic()))
);

drop policy if exists chat_private_voice_write on realtime.messages;
create policy chat_private_voice_write on realtime.messages for insert to authenticated
with check (
  extension = 'broadcast'
  and (select private.chat_private_voice_topic_allowed(realtime.topic()))
);
