-- Conno-only shadowbans. Profiles and presence remain public; content keeps
-- its existing audience, intersected with the sender and Conno when restricted.
BEGIN;
SET LOCAL lock_timeout = '2s';
CREATE TABLE IF NOT EXISTS private.chat_shadowbans (
  username text PRIMARY KEY REFERENCES public.profiles(username) ON UPDATE CASCADE ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE private.chat_shadowbans ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.chat_shadowbans FROM PUBLIC, anon, authenticated;

-- Bind this privilege to Conno's verified account, never a display name,
-- caller-supplied username, or another owner/PRESTON role.
CREATE OR REPLACE FUNCTION private.chat_shadow_conno(p_username text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT p_username = 'connor' AND EXISTS (SELECT 1 FROM public.profiles p
    WHERE p.username = p_username AND p.user_id = 'bdb52c42-e826-4009-8c9f-294e903c7c57'::uuid
      AND p.is_owner AND NOT p.is_banned)
$$;

CREATE OR REPLACE FUNCTION private.chat_shadow_principals(p_sender text, p_reply jsonb, p_channel text)
RETURNS text[] LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT array_remove(ARRAY[p_sender, p_reply->>'sender', p_reply->>'requested_by',
    (SELECT t.author FROM public.forum_threads t WHERE p_channel LIKE 'forum:%'
      AND t.id::text = substring(p_channel FROM 7))], NULL)
$$;

CREATE OR REPLACE FUNCTION private.chat_shadow_visible_to(p_viewer text, p_sender text,
  p_reply jsonb DEFAULT NULL, p_channel text DEFAULT NULL)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT NOT EXISTS(SELECT 1 FROM private.chat_shadowbans)
    OR private.chat_shadow_conno(p_viewer)
    OR NOT EXISTS (SELECT 1 FROM private.chat_shadowbans b
      WHERE b.username = ANY(private.chat_shadow_principals(p_sender,p_reply,p_channel))
        AND b.username IS DISTINCT FROM p_viewer)
$$;

CREATE OR REPLACE FUNCTION private.chat_shadow_visible(p_sender text, p_reply jsonb DEFAULT NULL, p_channel text DEFAULT NULL)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT private.chat_shadow_visible_to((SELECT private.chat_username()),p_sender,p_reply,p_channel)
$$;
REVOKE ALL ON FUNCTION private.chat_shadow_conno(text), private.chat_shadow_principals(text,jsonb,text),
  private.chat_shadow_visible_to(text,text,jsonb,text),private.chat_shadow_visible(text,jsonb,text)
  FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION private.chat_shadow_visible(text,jsonb,text) TO authenticated;

DROP POLICY IF EXISTS messages_shadow_read ON public.messages;
CREATE POLICY messages_shadow_read ON public.messages AS RESTRICTIVE FOR SELECT TO authenticated
  USING (private.chat_shadow_visible(sender,reply_to,channel_id));
DROP POLICY IF EXISTS dm_messages_shadow_read ON public.dm_messages;
CREATE POLICY dm_messages_shadow_read ON public.dm_messages AS RESTRICTIVE FOR SELECT TO authenticated
  USING (private.chat_shadow_visible(sender,reply_to));
DROP POLICY IF EXISTS forum_shadow_read ON public.forum_threads;
CREATE POLICY forum_shadow_read ON public.forum_threads AS RESTRICTIVE FOR SELECT TO authenticated
  USING (private.chat_shadow_visible(author));
-- No profiles/presence policy is changed: shadowbanned accounts stay in the roster.

-- Preserve private groups, following feeds and owner-preview audiences. A
-- shadowban can only reduce an audience; it never adds Conno to a private DM.
CREATE OR REPLACE FUNCTION private.chat_shadow_topics(p_topics text[], p_sender text,
  p_reply jsonb DEFAULT NULL, p_channel text DEFAULT NULL)
RETURNS text[] LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM private.chat_shadowbans b
    WHERE b.username = ANY(private.chat_shadow_principals(p_sender,p_reply,p_channel))) THEN
    RETURN p_topics;
  END IF;
  RETURN coalesce((SELECT array_agg('chat:user:' || p.username) FROM public.profiles p
    WHERE NOT p.is_banned
      AND ('chat:live' = ANY(p_topics) OR 'chat:user:' || p.username = ANY(p_topics))
      AND private.chat_shadow_visible_to(p.username,p_sender,p_reply,p_channel)), '{}'::text[]);
END;
$$;
REVOKE ALL ON FUNCTION private.chat_shadow_topics(text[],text,jsonb,text) FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION public.chat_list_shadowbans()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF NOT private.chat_shadow_conno(private.chat_username()) THEN RAISE EXCEPTION 'Only Conno can manage shadowbans'; END IF;
  RETURN coalesce((SELECT jsonb_agg(username ORDER BY username) FROM private.chat_shadowbans),'[]'::jsonb);
END;
$$;
CREATE OR REPLACE FUNCTION public.chat_set_shadowban(p_target_username text,p_enabled boolean)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_target text;
BEGIN
  IF NOT private.chat_shadow_conno(private.chat_username()) THEN RAISE EXCEPTION 'Only Conno can manage shadowbans'; END IF;
  IF p_enabled IS NULL THEN RAISE EXCEPTION 'Choose a shadowban state'; END IF;
  SELECT username INTO v_target FROM public.profiles WHERE lower(username)=lower(btrim(p_target_username)) FOR UPDATE;
  IF v_target IS NULL THEN RAISE EXCEPTION 'Account not found'; END IF;
  IF v_target=private.chat_username() OR lower(v_target) IN ('luna','quotebot') THEN
    RAISE EXCEPTION 'This account cannot be shadowbanned';
  END IF;
  IF p_enabled THEN INSERT INTO private.chat_shadowbans(username) VALUES(v_target) ON CONFLICT DO NOTHING;
  ELSE DELETE FROM private.chat_shadowbans WHERE username=v_target; END IF;
  -- Data-free cache invalidation; neither the target nor the ban list is public.
  INSERT INTO public.app_settings(key,value,updated_at)
    VALUES('message_visibility_epoch',gen_random_uuid()::text,now())
    ON CONFLICT(key) DO UPDATE SET value=excluded.value,updated_at=excluded.updated_at;
  RETURN true;
END;
$$;
REVOKE ALL ON FUNCTION public.chat_list_shadowbans(), public.chat_set_shadowban(text,boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.chat_list_shadowbans(), public.chat_set_shadowban(text,boolean) TO authenticated;

-- Revalidate persisted inbox entries after offline clients return. Invoker
-- security deliberately applies all existing row policies before returning IDs.
CREATE OR REPLACE FUNCTION public.chat_visible_inbox_ids(p_ids uuid[])
RETURNS uuid[] LANGUAGE sql STABLE SECURITY INVOKER SET search_path = '' AS $$
  SELECT coalesce(array_agg(id),'{}'::uuid[]) FROM (
    SELECT m.id FROM public.messages m WHERE m.id=ANY(p_ids[1:200]) AND NOT m.deleted
    UNION SELECT m.id FROM public.dm_messages m WHERE m.id=ANY(p_ids[1:200]) AND NOT m.deleted
  ) x
$$;
REVOKE ALL ON FUNCTION public.chat_visible_inbox_ids(uuid[]) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.chat_visible_inbox_ids(uuid[]) TO authenticated;

-- Preserve the existing function and its authorization checks.
CREATE OR REPLACE FUNCTION private.chat_rt_messages()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_new jsonb; v_old jsonb; v_topics text[];
BEGIN
  IF TG_OP <> 'DELETE' THEN
    -- Soft-deleted rows carry no content.
    v_new := CASE WHEN NEW.deleted THEN jsonb_build_object('id', NEW.id, 'channel_id', NEW.channel_id, 'deleted', true)
      ELSE jsonb_build_object('id', NEW.id, 'channel_id', NEW.channel_id, 'sender', NEW.sender, 'content', NEW.content,
        'type', NEW.type, 'media_url', NEW.media_url, 'reply_to', NEW.reply_to, 'reactions', NEW.reactions,
        'deleted', NEW.deleted, 'edited', NEW.edited, 'created_at', NEW.created_at, 'pinned', NEW.pinned,
        'owner_preview', NEW.owner_preview) END;
    v_topics := private.chat_rt_message_topics(NEW.channel_id, NEW.owner_preview);
  END IF;
  IF TG_OP <> 'INSERT' THEN
    v_old := jsonb_build_object('id', OLD.id, 'channel_id', OLD.channel_id);
    v_topics := coalesce(v_topics, private.chat_rt_message_topics(OLD.channel_id, OLD.owner_preview));
  END IF;
  v_topics := private.chat_shadow_topics(v_topics, CASE WHEN TG_OP='DELETE' THEN OLD.sender ELSE NEW.sender END, CASE WHEN TG_OP='DELETE' THEN OLD.reply_to ELSE NEW.reply_to END, CASE WHEN TG_OP='DELETE' THEN OLD.channel_id ELSE NEW.channel_id END);
  PERFORM private.chat_rt_send(v_topics, 'messages', jsonb_build_object('op', TG_OP, 'new', v_new, 'old', v_old));
  RETURN NULL;
END;
$function$;

-- Preserve the existing function and its authorization checks.
CREATE OR REPLACE FUNCTION private.chat_rt_dm_messages()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_new jsonb; v_old jsonb; v_dm uuid;
BEGIN
  IF TG_OP <> 'DELETE' THEN
    v_dm := NEW.dm_id;
    v_new := CASE WHEN NEW.deleted THEN jsonb_build_object('id', NEW.id, 'dm_id', NEW.dm_id, 'deleted', true)
      ELSE jsonb_build_object('id', NEW.id, 'dm_id', NEW.dm_id, 'sender', NEW.sender, 'content', NEW.content,
        'type', NEW.type, 'media_url', NEW.media_url, 'reply_to', NEW.reply_to, 'reactions', NEW.reactions,
        'deleted', NEW.deleted, 'edited', NEW.edited, 'created_at', NEW.created_at) END;
  END IF;
  IF TG_OP <> 'INSERT' THEN
    v_dm := coalesce(v_dm, OLD.dm_id);
    v_old := jsonb_build_object('id', OLD.id, 'dm_id', OLD.dm_id);
  END IF;
  PERFORM private.chat_rt_send(
    private.chat_shadow_topics((SELECT private.chat_rt_user_topics(d.participants) FROM public.dms d WHERE d.id = v_dm), CASE WHEN TG_OP='DELETE' THEN OLD.sender ELSE NEW.sender END, CASE WHEN TG_OP='DELETE' THEN OLD.reply_to ELSE NEW.reply_to END),
    'dm_messages', jsonb_build_object('op', TG_OP, 'new', v_new, 'old', v_old));
  RETURN NULL;
END;
$function$;

-- Preserve the existing function and its authorization checks.
CREATE OR REPLACE FUNCTION private.chat_rt_forum_threads()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE r public.forum_threads; v_topics text[];
BEGIN
  IF TG_OP = 'DELETE' THEN r := OLD; ELSE r := NEW; END IF;
  v_topics := CASE WHEN r.channel_id = 'following' THEN private.chat_rt_follower_topics(r.author) ELSE ARRAY['chat:live'] END;
  v_topics := private.chat_shadow_topics(v_topics,r.author);
  PERFORM private.chat_rt_send(v_topics, 'forum_threads', jsonb_build_object('op', TG_OP,
    'new', CASE WHEN TG_OP <> 'DELETE' THEN to_jsonb(NEW) END,
    'old', CASE WHEN TG_OP <> 'INSERT' THEN jsonb_build_object('id', OLD.id, 'channel_id', OLD.channel_id, 'author', OLD.author) END));
  RETURN NULL;
END;
$function$;

-- Preserve the existing function and its authorization checks.
CREATE OR REPLACE FUNCTION private.chat_rt_polls()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_message uuid; v_topics text[];
BEGIN
  v_message := CASE WHEN TG_OP = 'DELETE' THEN OLD.message_id ELSE NEW.message_id END;
  SELECT private.chat_shadow_topics(CASE WHEN m.owner_preview THEN private.chat_rt_owner_topics() ELSE ARRAY['chat:live'] END,m.sender,m.reply_to,m.channel_id) INTO v_topics
  FROM public.messages m JOIN public.channels c ON c.id = m.channel_id
  WHERE m.id = v_message AND NOT m.deleted AND c.kind = 'chat';
  IF v_topics IS NULL THEN RETURN NULL; END IF;
  PERFORM private.chat_rt_send(v_topics, 'polls', jsonb_build_object('op', TG_OP,
    'new', CASE WHEN TG_OP <> 'DELETE' THEN to_jsonb(NEW) END,
    'old', jsonb_build_object('message_id', v_message)));
  RETURN NULL;
END;
$function$;

-- Preserve the existing function and its authorization checks.
CREATE OR REPLACE FUNCTION private.chat_reply_snapshot(p_kind text, p_destination text, p_reply jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_id uuid;
  v_sender text;
  v_content text;
  v_type text;
BEGIN
  IF p_reply IS NULL THEN RETURN null; END IF;
  BEGIN
    IF jsonb_typeof(p_reply) = 'string' THEN p_reply := (p_reply #>> '{}')::jsonb; END IF;
    v_id := (p_reply->>'id')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN RETURN null;
  END;
  IF p_kind = 'dm' THEN
    SELECT sender,content,type INTO v_sender,v_content,v_type FROM public.dm_messages
    WHERE private.chat_shadow_visible(sender,reply_to) AND id=v_id AND dm_id::text=p_destination AND NOT coalesce(deleted,false);
  ELSE
    SELECT sender,content,type INTO v_sender,v_content,v_type FROM public.messages
    WHERE private.chat_shadow_visible(sender,reply_to,channel_id) AND (NOT owner_preview OR private.chat_has_rank(6)) AND id=v_id AND channel_id=p_destination AND NOT coalesce(deleted,false);
  END IF;
  IF v_sender IS NULL THEN RETURN null; END IF;
  RETURN jsonb_build_object('id',v_id,'sender',v_sender,
    'snippet',left(coalesce(nullif(v_content,''),'['||coalesce(v_type,'text')||']'),90));
END;
$function$;

-- Preserve the existing function and its authorization checks.
CREATE OR REPLACE FUNCTION public.chat_list_mentions(p_limit integer DEFAULT 50)
 RETURNS TABLE(id uuid, channel_id text, sender text, content text, type text, created_at timestamp with time zone, deleted boolean)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT m.id, m.channel_id, m.sender, m.content, m.type, m.created_at, coalesce(m.deleted, false)
  FROM public.messages m
  WHERE private.chat_shadow_visible(m.sender,m.reply_to,m.channel_id) AND (NOT m.owner_preview OR private.chat_has_rank(6)) AND private.chat_username() IS NOT NULL
    AND m.sender IS DISTINCT FROM private.chat_username()
    AND m.deleted = false
    AND m.content ILIKE (
      '%@' || replace(replace(replace(private.chat_username(), E'\\', E'\\\\'), '%', E'\\%'), '_', E'\\_') || '%'
    ) ESCAPE E'\\'
    AND EXISTS (SELECT 1 FROM regexp_matches(m.content, '@([A-Za-z0-9_]{1,40})(?![A-Za-z0-9_])', 'gi') token
      WHERE lower(token[1])=lower(private.chat_username()))
    AND (
      m.channel_id !~~ 'forum:%'
      OR NOT EXISTS (
        SELECT 1 FROM public.forum_threads t
        WHERE t.id::text = substring(m.channel_id FROM 7)
          AND t.channel_id = 'following'
      )
      OR EXISTS (
        SELECT 1 FROM public.forum_threads t
        WHERE t.id::text = substring(m.channel_id FROM 7)
          AND t.channel_id = 'following'
          AND (
            t.author = private.chat_username()
            OR EXISTS (
              SELECT 1 FROM public.follows f
              WHERE f.follower = private.chat_username()
                AND f.followee = t.author
            )
          )
      )
    )
  ORDER BY m.created_at DESC, m.id DESC
  LIMIT least(greatest(coalesce(p_limit, 50), 1), 50);
$function$;

-- Preserve the existing function and its authorization checks.
CREATE OR REPLACE FUNCTION public.chat_list_conversations()
 RETURNS TABLE(id uuid, participants text[], created_at timestamp with time zone, title text, is_group boolean, group_owner text, last_id uuid, last_sender text, last_content text, last_type text, last_created_at timestamp with time zone, last_deleted boolean, last_read_by text[], my_last_read_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
SELECT d.id,d.participants,d.created_at,d.title,d.is_group,d.group_owner,m.id,m.sender,m.content,m.type,m.created_at,coalesce(m.deleted,false),ARRAY[]::text[],r.last_read_at
FROM public.dms d LEFT JOIN LATERAL (SELECT mm.id,mm.sender,mm.content,mm.type,mm.created_at,mm.deleted FROM public.dm_messages mm WHERE private.chat_shadow_visible(mm.sender,mm.reply_to) AND mm.dm_id=d.id ORDER BY mm.created_at DESC,mm.id DESC LIMIT 1) m ON true
LEFT JOIN public.dm_reads r ON r.dm_id=d.id AND r.username=(SELECT private.chat_username())
WHERE (SELECT private.chat_username())=ANY(d.participants);
$function$;

-- Preserve the existing function and its authorization checks.
DO $optional$ BEGIN IF to_regclass('public.polls') IS NOT NULL THEN EXECUTE $definition$
CREATE OR REPLACE FUNCTION public.chat_get_polls(p_message_ids uuid[])
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_user_id uuid := auth.uid();
begin
  if v_user_id is null
     or not exists (
       select 1 from public.profiles
       where user_id = v_user_id and not is_banned
     ) then
    raise exception 'Active account required';
  end if;
  if coalesce(pg_catalog.cardinality(p_message_ids), 0) > 100 then
    raise exception 'Too many poll ids';
  end if;

  return coalesce((
    select pg_catalog.jsonb_agg(
      private.chat_poll_payload(p.message_id, v_user_id)
      order by p.created_at
    )
    from public.polls p
    join public.messages m on m.id = p.message_id
    join public.channels c on c.id = m.channel_id
    where p.message_id = any(coalesce(p_message_ids, '{}'::uuid[]))
      and private.chat_shadow_visible(m.sender,m.reply_to,m.channel_id)
      and not m.deleted
      and c.kind = 'chat'
  ), '[]'::jsonb);
end;
$function$;
$definition$; END IF; END $optional$;

-- Preserve the existing function and its authorization checks.
DO $optional$ BEGIN IF to_regclass('public.polls') IS NOT NULL THEN EXECUTE $definition$
CREATE OR REPLACE FUNCTION public.chat_vote_poll(p_message_id uuid, p_option_index integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor public.profiles%rowtype;
  v_poll public.polls%rowtype;
  v_selected boolean;
begin
  select *
  into v_actor
  from public.profiles
  where user_id = auth.uid();

  if v_actor.username is null or v_actor.is_banned then
    raise exception 'Active account required';
  end if;
  if v_actor.timeout_until is not null and v_actor.timeout_until > pg_catalog.now() then
    raise exception 'You are timed out';
  end if;

  select p.*
  into v_poll
  from public.polls p
  join public.messages m on m.id = p.message_id
  join public.channels c on c.id = m.channel_id
  where p.message_id = p_message_id
    and private.chat_shadow_visible(m.sender,m.reply_to,m.channel_id)
      and not m.deleted
    and c.kind = 'chat'
  for update of p;

  if v_poll.message_id is null then raise exception 'Poll not found'; end if;
  if v_poll.closed_at is not null
     or (v_poll.closes_at is not null and v_poll.closes_at <= pg_catalog.now()) then
    raise exception 'Poll is closed';
  end if;
  if p_option_index < 0
     or p_option_index >= pg_catalog.cardinality(v_poll.options) then
    raise exception 'Invalid poll option';
  end if;

  select exists (
    select 1
    from public.poll_votes
    where poll_message_id = p_message_id
      and voter_user_id = auth.uid()
      and option_index = p_option_index
  )
  into v_selected;

  if v_poll.allow_multiple then
    if v_selected then
      delete from public.poll_votes
      where poll_message_id = p_message_id
        and voter_user_id = auth.uid()
        and option_index = p_option_index;
    else
      insert into public.poll_votes (
        poll_message_id,
        voter_user_id,
        option_index
      )
      values (p_message_id, auth.uid(), p_option_index);
    end if;
  else
    delete from public.poll_votes
    where poll_message_id = p_message_id
      and voter_user_id = auth.uid();
    if not v_selected then
      insert into public.poll_votes (
        poll_message_id,
        voter_user_id,
        option_index
      )
      values (p_message_id, auth.uid(), p_option_index);
    end if;
  end if;

  update public.polls
  set updated_at = pg_catalog.now()
  where message_id = p_message_id;

  return private.chat_poll_payload(p_message_id, auth.uid());
end;
$function$;
$definition$; END IF; END $optional$;

-- Preserve the existing function and its authorization checks.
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
  tuff boolean;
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
  tuff := actor.staff_role IN ('super_mega_tuff_co_owner', 'phoenix');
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
  IF NOT privileged THEN
    BEGIN
      SELECT value::integer INTO slow FROM public.app_settings WHERE key='slow_mode_seconds';
    EXCEPTION WHEN others THEN slow := 0;
    END;
  END IF;
  IF last_at > now() - (CASE WHEN tuff THEN interval '1 second'
                             ELSE make_interval(secs => greatest(5, least(coalesce(slow,0), 300))) END) THEN
    RAISE EXCEPTION 'QuoteBot needs a few seconds between quotes';
  END IF;
  IF (SELECT count(*) FROM private.chat_quote_requests
      WHERE requester = actor.username AND created_at > now() - interval '10 minutes') >= (CASE WHEN tuff THEN 30 ELSE 10 END) THEN
    RAISE EXCEPTION 'That is a lot of quotes. Try again in a few minutes';
  END IF;
  IF EXISTS(SELECT 1 FROM private.chat_quote_requests
      WHERE requester = actor.username AND source_message_id = source.id
        AND created_at > now() - (CASE WHEN tuff THEN interval '1 minute' ELSE interval '10 minutes' END)) THEN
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

-- Preserve the existing function and its authorization checks.
CREATE OR REPLACE FUNCTION public.chat_toggle_dm_reaction(p_message_id uuid, p_emoji text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor public.profiles%rowtype;
  v_row public.dm_messages%rowtype;
  v_reactions jsonb;
  v_users jsonb;
begin
  select * into v_actor
  from public.profiles
  where user_id = auth.uid();

  if v_actor.username is null or v_actor.is_banned then
    raise exception 'Active account required';
  end if;
  if v_actor.timeout_until is not null and v_actor.timeout_until > pg_catalog.now() then
    raise exception 'You are timed out';
  end if;
  if p_emoji is null or pg_catalog.length(p_emoji) = 0 or pg_catalog.length(p_emoji) > 32 then
    raise exception 'Invalid reaction';
  end if;

  select * into v_row
  from public.dm_messages
  where private.chat_shadow_visible(sender,reply_to) AND id = p_message_id
    and not coalesce(deleted, false)
  for update;

  if v_row.id is null then raise exception 'Message not found'; end if;
  if not exists (
    select 1 from public.dms d
    where d.id = v_row.dm_id and v_actor.username = any (d.participants)
  ) then
    raise exception 'Not a participant of this conversation';
  end if;

  v_reactions := coalesce(v_row.reactions, '{}'::jsonb);
  v_users := coalesce(v_reactions -> p_emoji, '[]'::jsonb);

  if v_users ? v_actor.username then
    select coalesce(pg_catalog.jsonb_agg(u), '[]'::jsonb)
    into v_users
    from pg_catalog.jsonb_array_elements_text(v_users) as u
    where u <> v_actor.username;
  else
    if not (v_reactions ? p_emoji)
       and (select pg_catalog.count(*) from pg_catalog.jsonb_object_keys(v_reactions)) >= 40 then
      raise exception 'Too many different reactions on this message';
    end if;
    v_users := v_users || pg_catalog.to_jsonb(v_actor.username);
  end if;

  if pg_catalog.jsonb_array_length(v_users) = 0 then
    v_reactions := v_reactions - p_emoji;
  else
    v_reactions := pg_catalog.jsonb_set(v_reactions, array[p_emoji], v_users, true);
  end if;

  update public.dm_messages
  set reactions = v_reactions
  where id = p_message_id
  returning * into v_row;

  return pg_catalog.to_jsonb(v_row) - 'search_tsv';
end;
$function$;

-- Preserve the existing function and its authorization checks.
CREATE OR REPLACE FUNCTION public.chat_toggle_forum_reaction(p_thread_id uuid, p_emoji text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor public.profiles%rowtype;
  v_row public.forum_threads%rowtype;
  v_reactions jsonb;
  v_users jsonb;
begin
  select *
  into v_actor
  from public.profiles
  where user_id = auth.uid();

  if v_actor.username is null or v_actor.is_banned then
    raise exception 'Active account required';
  end if;
  if v_actor.timeout_until is not null and v_actor.timeout_until > pg_catalog.now() then
    raise exception 'You are timed out';
  end if;

  -- Guard the emoji itself: this string becomes a jsonb object key.
  if p_emoji is null
     or pg_catalog.length(p_emoji) = 0
     or pg_catalog.length(p_emoji) > 32 then
    raise exception 'Invalid reaction';
  end if;

  -- FOR UPDATE is the whole point: it serialises concurrent reactors on the
  -- same thread so neither can overwrite the other's change.
  select *
  into v_row
  from public.forum_threads
  where private.chat_shadow_visible(author) AND id = p_thread_id
    and not coalesce(deleted, false)
  for update;

  if v_row.id is null then
    raise exception 'Thread not found';
  end if;

  -- SECURITY DEFINER bypasses RLS, so re-apply the forum_member_read rule by
  -- hand: 'following' feeds are visible to their author and that author's
  -- followers only, and you cannot react to what you cannot read.
  if v_row.channel_id = 'following'
     and v_row.author <> v_actor.username
     and not exists (
       select 1
       from public.follows f
       where f.follower = v_actor.username
         and f.followee = v_row.author
     ) then
    raise exception 'Thread not found';
  end if;

  v_reactions := coalesce(v_row.reactions, '{}'::jsonb);
  v_users := coalesce(v_reactions -> p_emoji, '[]'::jsonb);

  if v_users ? v_actor.username then
    -- Already reacted: drop this user from the list.
    select coalesce(pg_catalog.jsonb_agg(u), '[]'::jsonb)
    into v_users
    from pg_catalog.jsonb_array_elements_text(v_users) as u
    where u <> v_actor.username;
  else
    -- Cap distinct emoji per thread so one row cannot be grown without bound.
    if not (v_reactions ? p_emoji)
       and (select pg_catalog.count(*) from pg_catalog.jsonb_object_keys(v_reactions)) >= 40 then
      raise exception 'Too many different reactions on this post';
    end if;
    v_users := v_users || pg_catalog.to_jsonb(v_actor.username);
  end if;

  if pg_catalog.jsonb_array_length(v_users) = 0 then
    v_reactions := v_reactions - p_emoji;
  else
    v_reactions := pg_catalog.jsonb_set(v_reactions, array[p_emoji], v_users, true);
  end if;

  -- last_activity_at is deliberately left alone: a reaction should not bump a
  -- thread up the board the way a reply does.
  update public.forum_threads
  set reactions = v_reactions
  where id = p_thread_id
  returning * into v_row;

  -- forum_threads has no search_tsv column, so the row ships as-is.
  return pg_catalog.to_jsonb(v_row);
end;
$function$;

CREATE OR REPLACE FUNCTION public.chat_toggle_reaction(p_message_id uuid, p_emoji text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor public.profiles%rowtype;
  v_row public.messages%rowtype;
  v_reactions jsonb;
  v_users jsonb;
begin
  select *
  into v_actor
  from public.profiles
  where user_id = auth.uid();

  if v_actor.username is null or v_actor.is_banned then
    raise exception 'Active account required';
  end if;
  if v_actor.timeout_until is not null and v_actor.timeout_until > pg_catalog.now() then
    raise exception 'You are timed out';
  end if;

  -- Guard the emoji itself: this string becomes a jsonb object key.
  if p_emoji is null
     or pg_catalog.length(p_emoji) = 0
     or pg_catalog.length(p_emoji) > 32 then
    raise exception 'Invalid reaction';
  end if;

  -- FOR UPDATE is the whole point: it serialises concurrent reactors on the
  -- same message so neither can overwrite the other's change.
  select *
  into v_row
  from public.messages
  where private.chat_shadow_visible(sender,reply_to,channel_id) AND id = p_message_id
    and not coalesce(deleted, false)
  for update;

  if v_row.id is null then
    raise exception 'Message not found';
  end if;

  v_reactions := coalesce(v_row.reactions, '{}'::jsonb);
  v_users := coalesce(v_reactions -> p_emoji, '[]'::jsonb);

  if v_users ? v_actor.username then
    -- Already reacted: drop this user from the list.
    select coalesce(pg_catalog.jsonb_agg(u), '[]'::jsonb)
    into v_users
    from pg_catalog.jsonb_array_elements_text(v_users) as u
    where u <> v_actor.username;
  else
    -- Cap distinct emoji per message so one row cannot be grown without bound.
    if not (v_reactions ? p_emoji)
       and (select pg_catalog.count(*) from pg_catalog.jsonb_object_keys(v_reactions)) >= 40 then
      raise exception 'Too many different reactions on this message';
    end if;
    v_users := v_users || pg_catalog.to_jsonb(v_actor.username);
  end if;

  if pg_catalog.jsonb_array_length(v_users) = 0 then
    v_reactions := v_reactions - p_emoji;
  else
    v_reactions := pg_catalog.jsonb_set(v_reactions, array[p_emoji], v_users, true);
  end if;

  update public.messages
  set reactions = v_reactions
  where id = p_message_id
  returning * into v_row;

  -- search_tsv is a server-side index artefact; never ship it to the client.
  return pg_catalog.to_jsonb(v_row) - 'search_tsv';
end;
$function$;

-- Preserve the existing function and its authorization checks.
CREATE OR REPLACE FUNCTION public.chat_list_deleted_messages(p_limit integer DEFAULT 100)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  lim integer := least(greatest(coalesce(p_limit, 100), 1), 300);
begin
  if not private.chat_is_staff(false) then
    raise exception 'Administrator authorization failed';
  end if;

  return coalesce((
    select jsonb_agg(to_jsonb(x) order by x.sort_at desc)
    from (
      select * from (
        select
          m.id,
          'channel'::text as scope,
          m.channel_id as place,
          m.sender,
          m.content,
          m.type,
          m.media_url,
          m.created_at,
          m.deleted_at,
          m.deleted_by,
          true as kept,
          coalesce(m.deleted_at, m.created_at) as sort_at
        from public.messages m
        where private.chat_shadow_visible(m.sender,m.reply_to,m.channel_id) AND (NOT m.owner_preview OR private.chat_has_rank(6)) AND m.deleted
        union all
        select
          d.id,
          'dm'::text,
          d.dm_id::text,
          d.sender,
          d.content,
          d.type,
          d.media_url,
          d.created_at,
          d.deleted_at,
          d.deleted_by,
          true,
          coalesce(d.deleted_at, d.created_at)
        from public.dm_messages d
        where private.chat_shadow_visible(d.sender,d.reply_to) AND d.deleted AND EXISTS (SELECT 1 FROM public.dms g WHERE g.id=d.dm_id AND (NOT g.is_group OR private.chat_username()=ANY(g.participants)))
        union all
        select
          (a.details->>'message_id')::uuid,
          coalesce(a.details->>'scope', 'channel'),
          coalesce(a.details->>'place', a.details->>'channel_id', a.target),
          a.target,
          coalesce(a.details->>'content', a.details->>'preview', ''),
          coalesce(a.details->>'type', 'text'),
          a.details->>'media_url',
          a.created_at,
          a.created_at,
          a.actor_username,
          false,
          a.created_at
        from private.chat_admin_audit a
        where private.chat_shadow_visible(a.target,a.details->'reply_to') AND (coalesce(a.details->>'owner_preview','false')<>'true' OR private.chat_has_rank(6)) AND a.action = 'message_deleted'
          and a.details->>'message_id' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          and not exists (
            select 1 from public.messages m
            where m.id::text = a.details->>'message_id'
          )
          and not exists (
            select 1 from public.dm_messages d
            where d.id::text = a.details->>'message_id'
          )
      ) u
      order by sort_at desc
      limit lim
    ) x
  ), '[]'::jsonb);
end;
$function$;

-- Preserve the existing function and its authorization checks.
CREATE OR REPLACE FUNCTION public.admin_dashboard_get_state(p_admin_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor text;
  v_actor_owner boolean;
  v_settings jsonb;
  v_stats jsonb;
  v_users jsonb;
  v_channels jsonb;
  v_messages jsonb;
  v_deployments jsonb;
  v_audit jsonb;
begin
  v_actor := private.require_chat_admin(p_admin_token);
  select p.staff_role in ('owner','preston') into v_actor_owner
  from public.profiles p
  where p.username = v_actor;

  select coalesce(jsonb_object_agg(s.key, s.value), '{}'::jsonb)
  into v_settings
  from public.app_settings s;

  with humans as materialized (
    select * from public.profiles
    where not coalesce(is_test_account,false) and lower(username) <> 'luna'
  )
  select jsonb_build_object(
    'users_total', (select count(*) from humans),
    'members_total', (select count(*) from humans where not is_banned),
    'staff_total', (select count(*) from humans where not is_banned and private.chat_staff_rank(staff_role) >= 2),
    'banned_total', (select count(*) from public.profiles where is_banned),
    'timed_out_total', (select count(*) from public.profiles where timeout_until > now()),
    'devices_total', (select count(distinct device_id) from public.chat_devices),
    'devices_seen_7d', (select count(distinct device_id) from public.chat_devices where last_seen_at >= now() - interval '7 days'),
    'channels_total', (select count(*) from public.channels where kind in ('chat','forum')),
    'active_dashboard_sessions', (select count(distinct s.username)
      from private.chat_admin_sessions s join public.profiles p on p.username = s.username
      where s.expires_at > now() and s.last_seen_at > now() - interval '5 minutes'
        and not p.is_banned and private.chat_staff_rank(p.staff_role) >= 4)
  ) into v_stats;

  select coalesce(jsonb_agg(
    jsonb_build_object(
      'username', p.username,
      'display_name', p.display_name,
      'is_admin', p.is_admin,
      'is_owner', p.is_owner,
      'is_banned', p.is_banned,
      'ban_reason', p.ban_reason,
      'banned_by', p.banned_by,
      'timeout_until', p.timeout_until,
      'timeout_by', p.timeout_by,
      'kicked_at', p.kicked_at,
      'is_test_account', p.is_test_account,
      'created_at', p.created_at,
      'device_count', (select count(distinct d.device_id) from public.chat_devices d where d.username = p.username),
      'last_device_seen', (select max(d.last_seen_at) from public.chat_devices d where d.username = p.username)
    ) order by p.is_owner desc, p.is_admin desc, lower(p.username)
  ), '[]'::jsonb)
  into v_users
  from public.profiles p;

  select coalesce(jsonb_agg(
    jsonb_build_object(
      'id', c.id,
      'label', c.label,
      'icon', c.icon,
      'topic', c.topic,
      'position', c.position,
      'is_system', c.is_system,
      'created_at', c.created_at
    ) order by c.position, lower(c.label)
  ), '[]'::jsonb)
  into v_channels
  from public.channels c;

  select coalesce(jsonb_agg(to_jsonb(m) order by m.created_at desc), '[]'::jsonb)
  into v_messages
  from (
    select id, channel_id, sender, left(content, 500) as content, type,
           media_url, deleted, edited, created_at
    from public.messages where private.chat_shadow_visible_to(v_actor,sender,reply_to,channel_id) AND (not owner_preview or v_actor_owner)
    order by created_at desc
    limit 75
  ) m;

  select coalesce(jsonb_agg(to_jsonb(d) order by d.deployed_at desc), '[]'::jsonb)
  into v_deployments
  from (
    select id, app, version, notes, storage_path, size_bytes, sha256,
           deployed_by, deployed_at, is_rollback
    from (
      select r.*, row_number() over (partition by r.app order by r.deployed_at desc) as rn
      from private.chat_deployments r
    ) ranked
    where rn <= 25
  ) d;

  select coalesce(jsonb_agg(to_jsonb(a) order by a.created_at desc), '[]'::jsonb)
  into v_audit
  from (
    select id, actor_username, action, target, details, created_at
    from private.chat_admin_audit WHERE private.chat_shadow_visible_to(v_actor,target,details->'reply_to')
    order by created_at desc
    limit 100
  ) a;

  return jsonb_build_object(
    'actor', v_actor,
    'actor_is_owner', v_actor_owner,
    'generated_at', now(),
    'settings', v_settings,
    'stats', v_stats,
    'users', v_users,
    'channels', v_channels,
    'recent_messages', v_messages,
    'deployments', v_deployments,
    'audit', v_audit
  );
end;
$function$;

-- Preserve the existing function and its authorization checks.
CREATE OR REPLACE FUNCTION public.admin_dashboard_get_dm_messages(p_admin_token text, p_dm_id uuid, p_before timestamp with time zone DEFAULT NULL::timestamp with time zone, p_before_id uuid DEFAULT NULL::uuid, p_limit integer DEFAULT 50)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_actor text;
  v_dm public.dms%rowtype;
  v_limit integer := least(greatest(coalesce(p_limit,50),1),100);
  v_messages jsonb;
  v_count integer;
BEGIN
  v_actor := private.require_chat_admin(p_admin_token, true);
  SELECT * INTO v_dm FROM public.dms WHERE id=p_dm_id;
  IF v_dm.id IS NULL THEN RAISE EXCEPTION 'Conversation not found'; END IF;
  SELECT coalesce(jsonb_agg(private.chat_owner_dm_message_json(x) ORDER BY x.created_at, x.id),'[]'::jsonb), count(*)
  INTO v_messages, v_count
  FROM (SELECT m.* FROM public.dm_messages m
        WHERE private.chat_shadow_visible_to(v_actor,m.sender,m.reply_to) AND m.dm_id=p_dm_id
          AND (p_before IS NULL OR (m.created_at, m.id) < (p_before, coalesce(p_before_id,'ffffffff-ffff-ffff-ffff-ffffffffffff'::uuid)))
        ORDER BY m.created_at DESC, m.id DESC LIMIT v_limit) x;
  INSERT INTO private.chat_admin_audit(actor_username,action,target,details)
  VALUES(v_actor,'dm_conversation_viewed',array_to_string(v_dm.participants,', '),jsonb_build_object(
    'dm_id',v_dm.id,'is_group',coalesce(v_dm.is_group,false),'message_count',v_count,'older_page',p_before IS NOT NULL));
  RETURN jsonb_build_object('conversation',private.chat_owner_conversation_json(v_dm),
    'messages',v_messages,'has_more',v_count=v_limit);
END;
$function$;

-- Preserve the existing function and its authorization checks.
CREATE OR REPLACE FUNCTION public.admin_dashboard_get_dm_report_context(p_admin_token text, p_report_id uuid, p_radius integer DEFAULT 15)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_actor text;
  v_report private.chat_dm_reports%rowtype;
  v_radius integer := least(greatest(coalesce(p_radius,15),0),25);
  v_anchor timestamptz;
  v_messages jsonb := '[]'::jsonb;
BEGIN
  v_actor := private.require_chat_admin(p_admin_token, true);
  SELECT * INTO v_report FROM private.chat_dm_reports WHERE id=p_report_id AND private.chat_shadow_visible_to(v_actor,reported_user);
  IF v_report.id IS NULL THEN RAISE EXCEPTION 'Report not found'; END IF;

  IF v_report.dm_id IS NOT NULL THEN
    SELECT m.created_at INTO v_anchor FROM public.dm_messages m
    WHERE m.id=v_report.message_id AND m.dm_id=v_report.dm_id;
    v_anchor := coalesce(v_anchor, v_report.message_created_at, v_report.created_at);
    SELECT coalesce(jsonb_agg(private.chat_owner_dm_message_json(x)
        || jsonb_build_object('is_reported',x.id=v_report.message_id) ORDER BY x.created_at, x.id),'[]'::jsonb)
    INTO v_messages
    FROM (
      (SELECT m.* FROM public.dm_messages m
       WHERE private.chat_shadow_visible_to(v_actor,m.sender,m.reply_to) AND m.dm_id=v_report.dm_id AND (m.created_at, m.id) < (v_anchor, v_report.message_id)
       ORDER BY m.created_at DESC, m.id DESC LIMIT v_radius)
      UNION ALL
      (SELECT m.* FROM public.dm_messages m WHERE private.chat_shadow_visible_to(v_actor,m.sender,m.reply_to) AND m.dm_id=v_report.dm_id AND m.id=v_report.message_id)
      UNION ALL
      (SELECT m.* FROM public.dm_messages m
       WHERE private.chat_shadow_visible_to(v_actor,m.sender,m.reply_to) AND m.dm_id=v_report.dm_id AND (m.created_at, m.id) > (v_anchor, v_report.message_id)
       ORDER BY m.created_at, m.id LIMIT v_radius)
    ) x;
  END IF;

  INSERT INTO private.chat_admin_audit(actor_username,action,target,details)
  VALUES(v_actor,'dm_report_context_viewed',v_report.reported_user,jsonb_build_object(
    'report_id',v_report.id,'dm_id',v_report.dm_id,'message_count',jsonb_array_length(v_messages)));

  RETURN jsonb_build_object('report',private.chat_dm_report_json(v_report),'messages',v_messages,'radius',v_radius);
END;
$function$;

-- Preserve the existing function and its authorization checks.
CREATE OR REPLACE FUNCTION public.admin_dashboard_search_dm_messages(p_admin_token text, p_query text, p_sender text DEFAULT ''::text, p_limit integer DEFAULT 50)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_actor text;
  v_query text := btrim(coalesce(p_query,''));
  v_sender text := lower(ltrim(btrim(coalesce(p_sender,'')),'@'));
  v_limit integer := least(greatest(coalesce(p_limit,50),1),100);
  v_pattern text;
  v_rows jsonb;
  v_count integer;
BEGIN
  v_actor := private.require_chat_admin(p_admin_token, true);
  IF char_length(v_query) < 2 AND v_sender='' THEN RAISE EXCEPTION 'Enter at least 2 characters or a sender'; END IF;
  IF char_length(v_query) > 100 OR char_length(v_sender) > 60 THEN RAISE EXCEPTION 'Search is too long'; END IF;
  v_pattern := '%'||replace(replace(replace(v_query,'\','\\'),'%','\%'),'_','\_')||'%';
  SELECT coalesce(jsonb_agg(private.chat_owner_dm_message_json(x.m) || jsonb_build_object(
      'conversation',private.chat_owner_conversation_json(x.d)) ORDER BY (x.m).created_at DESC),'[]'::jsonb), count(*)
  INTO v_rows, v_count
  FROM (SELECT m, d FROM public.dm_messages m JOIN public.dms d ON d.id=m.dm_id
        WHERE private.chat_shadow_visible_to(v_actor,m.sender,m.reply_to) AND (v_query='' OR m.content ILIKE v_pattern) AND (v_sender='' OR lower(m.sender)=v_sender)
        ORDER BY m.created_at DESC LIMIT v_limit) x;
  INSERT INTO private.chat_admin_audit(actor_username,action,target,details)
  VALUES(v_actor,'dm_search',nullif(v_sender,''),jsonb_build_object('query',v_query,'result_count',v_count));
  RETURN jsonb_build_object('messages',v_rows,'limit',v_limit);
END;
$function$;

-- Preserve the existing function and its authorization checks.
CREATE OR REPLACE FUNCTION public.admin_dashboard_list_dm_reports(p_admin_token text, p_status text DEFAULT 'open', p_limit integer DEFAULT 50)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE
  v_actor text;
  v_status text := lower(btrim(coalesce(p_status,'open')));
  v_limit integer := least(greatest(coalesce(p_limit,50),1),200);
BEGIN
  v_actor := private.require_chat_admin(p_admin_token, true);
  IF v_status NOT IN ('open','actioned','dismissed','all') THEN RAISE EXCEPTION 'Unknown report filter'; END IF;
  RETURN jsonb_build_object(
    'counts', jsonb_build_object(
      'open',(SELECT count(*) FROM private.chat_dm_reports WHERE status='open'),
      'actioned',(SELECT count(*) FROM private.chat_dm_reports WHERE status='actioned'),
      'dismissed',(SELECT count(*) FROM private.chat_dm_reports WHERE status='dismissed')),
    'reports', coalesce((SELECT jsonb_agg(private.chat_dm_report_json(r) ORDER BY r.created_at DESC)
      FROM (SELECT * FROM private.chat_dm_reports
            WHERE private.chat_shadow_visible_to(v_actor,reported_user) AND (v_status='all' OR status=v_status)
            ORDER BY created_at DESC LIMIT v_limit) r),'[]'::jsonb));
END;
$$;;

-- Preserve the existing function and its authorization checks.
CREATE OR REPLACE FUNCTION public.admin_dashboard_resolve_dm_report(p_admin_token text, p_report_id uuid, p_status text, p_note text DEFAULT ''::text, p_remove_message boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_actor text;
  v_status text := lower(btrim(coalesce(p_status,'')));
  v_note text := btrim(coalesce(p_note,''));
  v_remove boolean := coalesce(p_remove_message,false);
  v_report private.chat_dm_reports%rowtype;
  v_removed boolean := false;
BEGIN
  v_actor := private.require_chat_admin(p_admin_token, true);
  IF v_status NOT IN ('open','actioned','dismissed') THEN RAISE EXCEPTION 'Choose open, actioned or dismissed'; END IF;
  IF char_length(v_note) > 500 THEN RAISE EXCEPTION 'Notes allow up to 500 characters'; END IF;
  IF v_remove AND v_status<>'actioned' THEN RAISE EXCEPTION 'Removing the message marks the report actioned'; END IF;
  SELECT * INTO v_report FROM private.chat_dm_reports WHERE id=p_report_id AND private.chat_shadow_visible_to(v_actor,reported_user) FOR UPDATE;
  IF v_report.id IS NULL THEN RAISE EXCEPTION 'Report not found'; END IF;

  IF v_remove AND EXISTS(SELECT 1 FROM public.dm_messages WHERE id=v_report.message_id) THEN
    v_removed := private.chat_owner_remove_dm_message(v_actor, v_report.message_id, v_note);
  END IF;

  UPDATE private.chat_dm_reports SET
    status=v_status, resolution_note=v_note,
    resolved_by=CASE WHEN v_status='open' THEN NULL ELSE v_actor END,
    resolved_at=CASE WHEN v_status='open' THEN NULL ELSE now() END
  WHERE id=v_report.id;

  INSERT INTO private.chat_admin_audit(actor_username,action,target,details)
  VALUES(v_actor,'dm_report_resolved',v_report.reported_user,jsonb_build_object(
    'report_id',v_report.id,'status',v_status,'removed_message',v_removed));

  SELECT * INTO v_report FROM private.chat_dm_reports WHERE id=p_report_id AND private.chat_shadow_visible_to(v_actor,reported_user);
  RETURN private.chat_dm_report_json(v_report);
END;
$function$;

-- Preserve the existing function and its authorization checks.
CREATE OR REPLACE FUNCTION public.chat_report_dm_message(p_message_id uuid, p_reason text, p_details text DEFAULT ''::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_actor text := private.chat_username();
  v_reason text := lower(btrim(coalesce(p_reason,'')));
  v_details text := btrim(coalesce(p_details,''));
  v_msg public.dm_messages%rowtype;
  v_dm public.dms%rowtype;
  v_id uuid;
  v_status text;
BEGIN
  IF v_actor IS NULL THEN RAISE EXCEPTION 'Sign in to report messages'; END IF;
  IF v_reason NOT IN ('sexual','harassment','spam','self_harm','other') THEN
    RAISE EXCEPTION 'Choose a reason for this report';
  END IF;
  IF char_length(v_details) > 500 THEN RAISE EXCEPTION 'Report details allow up to 500 characters'; END IF;

  SELECT * INTO v_msg FROM public.dm_messages WHERE id=p_message_id AND private.chat_shadow_visible(sender,reply_to);
  IF v_msg.id IS NOT NULL THEN SELECT * INTO v_dm FROM public.dms WHERE id=v_msg.dm_id; END IF;
  -- Same error for missing and inaccessible messages, so ids cannot be probed.
  IF v_msg.id IS NULL OR v_dm.id IS NULL OR NOT coalesce(v_actor=ANY(v_dm.participants),false) THEN
    RAISE EXCEPTION 'This message is unavailable';
  END IF;
  IF v_msg.sender=v_actor THEN RAISE EXCEPTION 'You cannot report your own message'; END IF;

  SELECT r.id,r.status INTO v_id,v_status FROM private.chat_dm_reports r
  WHERE r.reporter=v_actor AND r.message_id=p_message_id;
  IF v_id IS NOT NULL THEN
    -- Repeat reports refresh the reason; the original evidence snapshot is kept.
    UPDATE private.chat_dm_reports SET reason=v_reason, details=v_details WHERE id=v_id;
    RETURN jsonb_build_object('id',v_id,'status',v_status,'duplicate',true);
  END IF;

  IF (SELECT count(*) FROM private.chat_dm_reports r
      WHERE r.reporter=v_actor AND r.created_at > now()-interval '1 hour') >= 20 THEN
    RAISE EXCEPTION 'Too many reports. Try again later.';
  END IF;

  INSERT INTO private.chat_dm_reports(dm_id,message_id,reporter,reported_user,reason,details,is_group,
    conversation_title,participants,message_type,message_content,message_media_url,message_created_at)
  VALUES(v_dm.id,v_msg.id,v_actor,v_msg.sender,v_reason,v_details,coalesce(v_dm.is_group,false),
    CASE WHEN v_dm.is_group THEN coalesce(v_dm.title,'') ELSE '' END,v_dm.participants,
    coalesce(v_msg.type,'text'),coalesce(v_msg.content,''),coalesce(v_msg.media_url,''),v_msg.created_at)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('id',v_id,'status','open','duplicate',false);
END;
$function$;

DO $optional$ BEGIN
IF to_regprocedure('public.chat_list_admin_audit(integer)') IS NOT NULL THEN
  EXECUTE $definition$
CREATE OR REPLACE FUNCTION public.chat_list_admin_audit(p_limit integer DEFAULT 100)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $body$
BEGIN
  IF NOT private.chat_is_staff(false) THEN RAISE EXCEPTION 'Administrator authorization failed'; END IF;
  RETURN coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.created_at DESC) FROM (
    SELECT a.id,a.actor_username,a.action,a.target,a.details,a.created_at
    FROM private.chat_admin_audit a
    WHERE (coalesce(a.details->>'owner_preview','false')<>'true' OR private.chat_has_rank(6))
      AND private.chat_shadow_visible(a.target,a.details->'reply_to')
    ORDER BY a.created_at DESC LIMIT least(greatest(coalesce(p_limit,100),1),300)
  ) x),'[]'::jsonb);
END $body$;
$definition$;
END IF;
END $optional$;

NOTIFY pgrst, 'reload schema';
COMMIT;
