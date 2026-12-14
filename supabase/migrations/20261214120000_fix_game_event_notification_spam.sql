-- Fix: game reminder notifications were being inserted over and over.
--
-- The live database had a hand-edited create_game_event_notification(uuid, text, jsonb)
-- that skipped the checks in 20260328120000_retention_systems.sql:
--   * no auth check (callable by anon), so anyone could write notifications for any game
--   * no entity_id, so the unique index uq_user_notifications_game_event never applied
--   * no dedupe, so the app's 60-second check added a fresh 'game_last_spot' row each time
-- Result as of 2026-12-14: 73,185 unread 'game_last_spot' rows for 3 users.
--
-- This restores the intended version (self only, participant check, entity_id, dedupe)
-- and removes anon / PUBLIC execute. The client calls it with named params, so the
-- argument order change is safe.
--
-- Existing junk rows are NOT deleted here; cleanup is a separate, owner-approved step.

DROP FUNCTION IF EXISTS public.create_game_event_notification(uuid, text, jsonb);

CREATE OR REPLACE FUNCTION public.create_game_event_notification(
  p_type text,
  p_game_id uuid,
  p_payload jsonb DEFAULT '{}'::jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  me uuid := auth.uid();
  allowed boolean;
  new_id uuid;
BEGIN
  IF me IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED';
  END IF;

  IF p_type NOT IN (
    'game_almost_full',
    'game_last_spot',
    'game_starting_soon',
    'post_game_share_prompt'
  ) THEN
    RAISE EXCEPTION 'INVALID_TYPE';
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.game_participants
    WHERE game_id = p_game_id AND user_id = me AND status = 'joined'
  ) INTO allowed;

  IF NOT allowed THEN
    RAISE EXCEPTION 'NOT_PARTICIPANT';
  END IF;

  SELECT id INTO new_id
  FROM public.user_notifications
  WHERE user_id = me AND type = p_type AND entity_id = p_game_id
  LIMIT 1;

  IF new_id IS NOT NULL THEN
    RETURN new_id;
  END IF;

  INSERT INTO public.user_notifications (
    user_id, actor_user_id, type, entity_type, entity_id, payload
  )
  VALUES (
    me,
    NULL,
    p_type,
    'game',
    p_game_id,
    COALESCE(p_payload, '{}'::jsonb) || jsonb_build_object('game_id', p_game_id::text)
  )
  ON CONFLICT DO NOTHING
  RETURNING id INTO new_id;

  RETURN new_id;
END;
$$;

REVOKE ALL ON FUNCTION public.create_game_event_notification(text, uuid, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.create_game_event_notification(text, uuid, jsonb) FROM anon;
GRANT EXECUTE ON FUNCTION public.create_game_event_notification(text, uuid, jsonb) TO authenticated;
