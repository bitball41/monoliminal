-- Apply the same QuoteBot rate limits to every account.
CREATE OR REPLACE FUNCTION public.chat_post_quote(p_source_message_id uuid, p_style text DEFAULT 'classic'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  actor public.profiles%rowtype;
  source public.messages%rowtype;
  channel public.channels%rowtype;
  quoted_name text;
  quote_text text;
  privileged boolean;
  slow integer := 0;
  last_at timestamptz;
  result public.messages%rowtype;
BEGIN
  SELECT * INTO actor FROM public.profiles WHERE user_id = auth.uid();
  IF actor.username IS NULL OR actor.is_banned THEN RAISE EXCEPTION 'Active account required'; END IF;
  IF actor.timeout_until IS NOT NULL AND actor.timeout_until > now() THEN
    RAISE EXCEPTION 'You are timed out and cannot send messages right now';
  END IF;
  privileged := actor.is_admin OR actor.is_owner;
  IF EXISTS(SELECT 1 FROM public.app_settings WHERE key='app_enabled' AND value='false') AND NOT actor.is_owner THEN
    RAISE EXCEPTION 'Corazon Chat is currently disabled';
  END IF;
  IF EXISTS(SELECT 1 FROM public.app_settings WHERE key='messages_enabled' AND value='false') AND NOT privileged THEN
    RAISE EXCEPTION 'Message sending is currently paused';
  END IF;
  IF p_style IS NULL OR p_style NOT IN ('classic','color','light') THEN
    RAISE EXCEPTION 'Choose classic, color or light';
  END IF;

  SELECT * INTO source FROM public.messages WHERE id = p_source_message_id AND private.chat_shadow_visible(sender,reply_to,channel_id);
  IF source.id IS NULL OR coalesce(source.deleted,false)
     OR (source.owner_preview AND NOT private.chat_has_rank(6)) THEN
    RAISE EXCEPTION 'Message not found';
  END IF;
  SELECT * INTO channel FROM public.channels WHERE id = source.channel_id;
  IF channel.id IS NULL OR channel.kind <> 'chat' THEN
    RAISE EXCEPTION 'QuoteBot only works in text channels';
  END IF;
  IF private.chat_staff_rank(actor.staff_role) < private.chat_staff_rank(coalesce(channel.min_speak_role,'member')) THEN
    RAISE EXCEPTION 'You cannot send messages in this channel';
  END IF;
  IF source.sender = 'QuoteBot' THEN RAISE EXCEPTION 'You cannot quote a quote'; END IF;
  quote_text := btrim(coalesce(source.content,''));
  IF quote_text = '' OR coalesce(source.type,'text') IN ('poll','system','quote') THEN
    RAISE EXCEPTION 'That message has no text to quote';
  END IF;

  -- One request at a time per member, so the limits below cannot be raced.
  PERFORM pg_advisory_xact_lock(hashtext('chat_quote:' || actor.username));
  SELECT max(created_at) INTO last_at FROM private.chat_quote_requests WHERE requester = actor.username;
  BEGIN
    SELECT value::integer INTO slow FROM public.app_settings WHERE key='slow_mode_seconds';
  EXCEPTION WHEN others THEN slow := 0;
  END;
  IF last_at > now() - make_interval(secs => greatest(5, least(coalesce(slow,0), 300))) THEN
    RAISE EXCEPTION 'QuoteBot needs a few seconds between quotes';
  END IF;
  IF (SELECT count(*) FROM private.chat_quote_requests
      WHERE requester = actor.username AND created_at > now() - interval '10 minutes') >= 10 THEN
    RAISE EXCEPTION 'That is a lot of quotes. Try again in a few minutes';
  END IF;
  IF EXISTS(SELECT 1 FROM private.chat_quote_requests
      WHERE requester = actor.username AND source_message_id = source.id
        AND created_at > now() - interval '10 minutes') THEN
    RAISE EXCEPTION 'You just quoted that message';
  END IF;

  SELECT coalesce(nullif(btrim(p.display_name),''), source.sender) INTO quoted_name
  FROM public.profiles p WHERE p.username = source.sender;
  quoted_name := coalesce(quoted_name, source.sender);

  PERFORM set_config('app.luna_reply_insert','true',true);
  INSERT INTO public.messages(channel_id,sender,content,type,media_url,reply_to)
  VALUES(source.channel_id,'QuoteBot','','quote','',jsonb_build_object(
    'id',source.id,'sender',source.sender,'snippet',left(quote_text,90),
    'bot','quote','requested_by',actor.username,
    'quote',jsonb_build_object('text',left(quote_text,1000),'display_name',left(quoted_name,40),
      'style',p_style,'said_at',source.created_at)))
  RETURNING * INTO result;
  PERFORM set_config('app.luna_reply_insert','false',true);

  INSERT INTO private.chat_quote_requests(requester,source_message_id,quote_message_id)
  VALUES(actor.username,source.id,result.id);
  RETURN to_jsonb(result) - 'search_tsv';
END $function$;
