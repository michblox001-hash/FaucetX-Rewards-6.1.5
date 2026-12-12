CREATE TABLE IF NOT EXISTS private.telegram_post_ad_browse_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  telegram_user_id bigint NOT NULL,
  skipped_task_ids uuid[] NOT NULL DEFAULT ARRAY[]::uuid[],
  current_task_id uuid REFERENCES public.sponsored_tasks(id) ON DELETE SET NULL,
  current_task_session_id uuid REFERENCES public.task_sessions(id) ON DELETE SET NULL,
  version integer NOT NULL DEFAULT 0 CHECK (version >= 0),
  expires_at timestamptz NOT NULL DEFAULT now() + interval '30 minutes',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS telegram_post_ad_browse_user_expiry_idx
  ON private.telegram_post_ad_browse_sessions(user_id, expires_at DESC);

ALTER TABLE private.telegram_post_ad_browse_sessions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.telegram_post_ad_browse_sessions FROM PUBLIC, anon, authenticated;
GRANT ALL ON private.telegram_post_ad_browse_sessions TO service_role;

ALTER TABLE public.telegram_task_reports
  DROP CONSTRAINT IF EXISTS telegram_task_reports_category_check,
  ADD CONSTRAINT telegram_task_reports_category_check
    CHECK (category IN ('join_chat', 'message_bot', 'post_ad'));

ALTER TABLE public.telegram_task_reports
  ADD COLUMN IF NOT EXISTS campaign_id uuid REFERENCES public.campaigns(id) ON DELETE CASCADE;

CREATE UNIQUE INDEX IF NOT EXISTS telegram_post_ad_report_once_per_campaign_idx
  ON public.telegram_task_reports(user_id, campaign_id)
  WHERE campaign_id IS NOT NULL;

CREATE OR REPLACE FUNCTION private.telegram_post_ad_profile(
  p_telegram_user_id bigint
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_profile_id uuid;
BEGIN
  IF p_telegram_user_id IS NULL OR p_telegram_user_id <= 0 THEN
    RAISE EXCEPTION 'Invalid Telegram identity';
  END IF;
  SELECT id INTO v_profile_id
  FROM public.profiles
  WHERE telegram_id = p_telegram_user_id
    AND COALESCE(is_banned, false) = false;
  IF v_profile_id IS NULL THEN
    RAISE EXCEPTION 'Link an active FaucetX account before viewing sponsored posts';
  END IF;
  RETURN v_profile_id;
END;
$$;

CREATE OR REPLACE FUNCTION private.telegram_post_ad_next(
  p_browse_id uuid,
  p_profile_id uuid,
  p_telegram_user_id bigint
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_browse private.telegram_post_ad_browse_sessions%ROWTYPE;
  v_campaign jsonb;
  v_task_id uuid;
  v_exchange_rate numeric;
BEGIN
  SELECT * INTO v_browse
  FROM private.telegram_post_ad_browse_sessions
  WHERE id = p_browse_id AND user_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id
    AND expires_at > now()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'This Post Ad browsing session expired');
  END IF;

  SELECT available.campaign
  INTO v_campaign
  FROM public.get_available_post_ads() AS available(campaign)
  WHERE NOT ((available.campaign->>'task_id')::uuid = ANY(v_browse.skipped_task_ids))
    AND NOT EXISTS (
      SELECT 1
      FROM public.task_completions completion
      WHERE completion.task_id = (available.campaign->>'task_id')::uuid
        AND completion.user_id = p_profile_id
    )
    AND NOT EXISTS (
      SELECT 1
      FROM public.telegram_task_reports report
      WHERE report.task_id = (available.campaign->>'task_id')::uuid
        AND report.user_id = p_profile_id
        AND report.category = 'post_ad'
    )
  ORDER BY (available.campaign->>'campaign_id')::uuid
  LIMIT 1;

  IF v_campaign IS NULL THEN
    UPDATE private.telegram_post_ad_browse_sessions
    SET current_task_id = NULL, current_task_session_id = NULL,
        version = version + 1, updated_at = now()
    WHERE id = p_browse_id
    RETURNING * INTO v_browse;
    RETURN jsonb_build_object(
      'success', true, 'no_posts', true,
      'browse_id', v_browse.id, 'version', v_browse.version
    );
  END IF;

  v_task_id := (v_campaign->>'task_id')::uuid;
  SELECT exchange_rate_fcx_usd INTO v_exchange_rate
  FROM public.platform_settings WHERE id = 1;

  UPDATE private.telegram_post_ad_browse_sessions
  SET current_task_id = v_task_id, current_task_session_id = NULL,
      version = version + 1, updated_at = now()
  WHERE id = p_browse_id
  RETURNING * INTO v_browse;

  RETURN jsonb_build_object(
    'success', true,
    'no_posts', false,
    'browse_id', v_browse.id,
    'version', v_browse.version,
    'campaign', v_campaign || jsonb_build_object(
      'reward_usd',
      CASE
        WHEN v_exchange_rate IS NOT NULL AND v_exchange_rate > 0
          THEN round((v_campaign->>'reward_fcx')::numeric * v_exchange_rate, 8)
        ELSE NULL
      END
    )
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.telegram_post_ad_start(
  p_telegram_user_id bigint
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_profile_id uuid;
  v_browse_id uuid;
BEGIN
  BEGIN
    v_profile_id := private.telegram_post_ad_profile(p_telegram_user_id);
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
    RETURN jsonb_build_object(
      'success', false,
      'error', 'Link an active FaucetX account before viewing sponsored posts'
    );
  END;
  PERFORM pg_advisory_xact_lock(hashtext(p_telegram_user_id::text));
  PERFORM set_config('request.jwt.claim.sub', v_profile_id::text, true);

  INSERT INTO private.telegram_post_ad_browse_sessions (
    user_id, telegram_user_id
  ) VALUES (
    v_profile_id, p_telegram_user_id
  ) RETURNING id INTO v_browse_id;

  RETURN private.telegram_post_ad_next(
    v_browse_id, v_profile_id, p_telegram_user_id
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.telegram_post_ad_open(
  p_telegram_user_id bigint,
  p_browse_id uuid,
  p_version integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_profile_id uuid;
  v_browse private.telegram_post_ad_browse_sessions%ROWTYPE;
  v_session jsonb;
  v_open jsonb;
  v_task_id uuid;
BEGIN
  v_profile_id := private.telegram_post_ad_profile(p_telegram_user_id);
  PERFORM set_config('request.jwt.claim.sub', v_profile_id::text, true);
  SELECT * INTO v_browse
  FROM private.telegram_post_ad_browse_sessions
  WHERE id = p_browse_id AND user_id = v_profile_id
    AND telegram_user_id = p_telegram_user_id
    AND version = p_version AND expires_at > now()
  FOR UPDATE;
  IF NOT FOUND OR v_browse.current_task_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'This Post Ad button has expired');
  END IF;
  v_task_id := v_browse.current_task_id;
  IF EXISTS (
    SELECT 1 FROM public.task_completions
    WHERE task_id = v_task_id AND user_id = v_profile_id
  ) OR NOT EXISTS (
    SELECT 1
    FROM public.get_available_post_ads() AS available(campaign)
    WHERE (available.campaign->>'task_id')::uuid = v_task_id
  ) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Post Ad is no longer available');
  END IF;
  v_session := public.start_post_ad_view_session(v_task_id);
  IF COALESCE((v_session->>'success')::boolean, false) IS NOT TRUE THEN
    RETURN v_session;
  END IF;
  v_open := public.open_post_ad_view((v_session->>'session_id')::uuid);
  IF COALESCE((v_open->>'success')::boolean, false) IS NOT TRUE THEN
    RETURN v_open;
  END IF;

  UPDATE private.telegram_post_ad_browse_sessions
  SET current_task_session_id = (v_session->>'session_id')::uuid,
      version = version + 1, updated_at = now()
  WHERE id = v_browse.id
  RETURNING * INTO v_browse;

  RETURN jsonb_build_object(
    'success', true,
    'browse_id', v_browse.id,
    'version', v_browse.version,
    'session_id', v_session->>'session_id',
    'original_post_url', v_open->>'original_post_url',
    'title', v_session->>'title',
    'description', v_session->>'description',
    'post_image_url', v_session->>'post_image_url',
    'reward_fcx', v_session->>'reward_fcx',
    'view_seconds', v_session->>'view_seconds'
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.telegram_post_ad_skip(
  p_telegram_user_id bigint,
  p_browse_id uuid,
  p_version integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_profile_id uuid;
  v_browse private.telegram_post_ad_browse_sessions%ROWTYPE;
BEGIN
  v_profile_id := private.telegram_post_ad_profile(p_telegram_user_id);
  PERFORM set_config('request.jwt.claim.sub', v_profile_id::text, true);
  SELECT * INTO v_browse
  FROM private.telegram_post_ad_browse_sessions
  WHERE id = p_browse_id AND user_id = v_profile_id
    AND telegram_user_id = p_telegram_user_id
    AND version = p_version AND expires_at > now()
  FOR UPDATE;
  IF NOT FOUND OR v_browse.current_task_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'This Post Ad button has expired');
  END IF;
  IF v_browse.current_task_session_id IS NOT NULL THEN
    UPDATE public.task_sessions
    SET status = 'expired', updated_at = now(),
        last_error = 'Skipped in Telegram Post Ad browser',
        last_error_code = 'telegram_post_ad_skipped'
    WHERE id = v_browse.current_task_session_id
      AND user_id = v_profile_id
      AND status = 'in_progress';
  END IF;
  UPDATE private.telegram_post_ad_browse_sessions
  SET skipped_task_ids = array_append(skipped_task_ids, v_browse.current_task_id),
      updated_at = now()
  WHERE id = p_browse_id;
  RETURN private.telegram_post_ad_next(
    p_browse_id, v_profile_id, p_telegram_user_id
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.telegram_post_ad_next(
  p_telegram_user_id bigint,
  p_browse_id uuid,
  p_version integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_profile_id uuid;
  v_browse private.telegram_post_ad_browse_sessions%ROWTYPE;
BEGIN
  v_profile_id := private.telegram_post_ad_profile(p_telegram_user_id);
  PERFORM set_config('request.jwt.claim.sub', v_profile_id::text, true);
  SELECT * INTO v_browse
  FROM private.telegram_post_ad_browse_sessions
  WHERE id = p_browse_id AND user_id = v_profile_id
    AND telegram_user_id = p_telegram_user_id
    AND version = p_version AND expires_at > now()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'This Post Ad browsing session expired');
  END IF;
  IF v_browse.current_task_id IS NOT NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Skip or complete the current post first');
  END IF;
  RETURN private.telegram_post_ad_next(
    p_browse_id, v_profile_id, p_telegram_user_id
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.telegram_post_ad_report(
  p_telegram_user_id bigint,
  p_browse_id uuid,
  p_version integer,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_profile_id uuid;
  v_browse private.telegram_post_ad_browse_sessions%ROWTYPE;
  v_task public.sponsored_tasks%ROWTYPE;
  v_campaign_id uuid;
  v_reason text;
  v_inserted integer;
  v_next jsonb;
BEGIN
  v_profile_id := private.telegram_post_ad_profile(p_telegram_user_id);
  PERFORM set_config('request.jwt.claim.sub', v_profile_id::text, true);
  SELECT * INTO v_browse
  FROM private.telegram_post_ad_browse_sessions
  WHERE id = p_browse_id AND user_id = v_profile_id
    AND telegram_user_id = p_telegram_user_id
    AND version = p_version AND expires_at > now()
  FOR UPDATE;
  IF NOT FOUND OR v_browse.current_task_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'This Post Ad report button has expired');
  END IF;
  v_reason := CASE p_reason
    WHEN 'broken' THEN 'broken_link'
    WHEN 'misleading' THEN 'misleading_task'
    WHEN 'inappropriate' THEN 'inappropriate_content'
    WHEN 'other' THEN 'other'
    ELSE NULL
  END;
  IF v_reason IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid report reason');
  END IF;
  IF v_browse.current_task_session_id IS NOT NULL THEN
    UPDATE public.task_sessions
    SET status = 'expired', updated_at = now(),
        last_error = 'Reported in Telegram Post Ad browser',
        last_error_code = 'telegram_post_ad_reported'
    WHERE id = v_browse.current_task_session_id
      AND user_id = v_profile_id
      AND status = 'in_progress';
  END IF;

  SELECT * INTO v_task
  FROM public.sponsored_tasks WHERE id = v_browse.current_task_id;
  IF NOT FOUND OR v_task.task_config->'post_ad'->>'version' IS DISTINCT FROM '1' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Post Ad is unavailable');
  END IF;
  v_campaign_id := v_task.campaign_id;
  INSERT INTO public.telegram_task_reports (
    task_id, campaign_id, user_id, telegram_user_id, category, reason
  ) VALUES (
    v_task.id, v_campaign_id, v_profile_id, p_telegram_user_id, 'post_ad', v_reason
  ) ON CONFLICT (user_id, task_id) DO NOTHING;
  GET DIAGNOSTICS v_inserted = ROW_COUNT;

  UPDATE private.telegram_post_ad_browse_sessions
  SET skipped_task_ids = array_append(skipped_task_ids, v_task.id),
      updated_at = now()
  WHERE id = p_browse_id;
  v_next := private.telegram_post_ad_next(
    p_browse_id, v_profile_id, p_telegram_user_id
  );
  RETURN v_next || jsonb_build_object('report_recorded', v_inserted = 1);
END;
$$;

CREATE OR REPLACE FUNCTION public.telegram_post_ad_claim(
  p_telegram_user_id bigint,
  p_browse_id uuid,
  p_version integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_profile_id uuid;
  v_browse private.telegram_post_ad_browse_sessions%ROWTYPE;
  v_claim jsonb;
  v_eligibility jsonb;
  v_next jsonb;
BEGIN
  v_profile_id := private.telegram_post_ad_profile(p_telegram_user_id);
  PERFORM set_config('request.jwt.claim.sub', v_profile_id::text, true);
  SELECT * INTO v_browse
  FROM private.telegram_post_ad_browse_sessions
  WHERE id = p_browse_id AND user_id = v_profile_id
    AND telegram_user_id = p_telegram_user_id
    AND version = p_version AND expires_at > now()
  FOR UPDATE;
  IF NOT FOUND OR v_browse.current_task_session_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'This Post Ad claim button has expired');
  END IF;

  v_eligibility := public.check_post_ad_view_eligibility(
    v_browse.current_task_session_id
  );
  v_claim := public.claim_post_ad_view_reward(
    v_browse.current_task_session_id
  );
  IF COALESCE((v_claim->>'success')::boolean, false) IS NOT TRUE THEN
    RETURN v_claim || jsonb_build_object(
      'remaining_seconds', COALESCE((v_eligibility->>'remaining_seconds')::integer, 0)
    );
  END IF;

  v_next := private.telegram_post_ad_next(
    p_browse_id, v_profile_id, p_telegram_user_id
  );
  RETURN v_claim || jsonb_build_object(
    'next', v_next,
    'claim_message', 'Reward added to Earned Balance.'
  );
END;
$$;

REVOKE ALL ON FUNCTION private.telegram_post_ad_profile(bigint)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.telegram_post_ad_next(uuid, uuid, bigint)
  FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.telegram_post_ad_start(bigint),
  public.telegram_post_ad_open(bigint, uuid, integer),
  public.telegram_post_ad_skip(bigint, uuid, integer),
  public.telegram_post_ad_next(bigint, uuid, integer),
  public.telegram_post_ad_report(bigint, uuid, integer, text),
  public.telegram_post_ad_claim(bigint, uuid, integer)
FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.telegram_post_ad_start(bigint),
  public.telegram_post_ad_open(bigint, uuid, integer),
  public.telegram_post_ad_skip(bigint, uuid, integer),
  public.telegram_post_ad_next(bigint, uuid, integer),
  public.telegram_post_ad_report(bigint, uuid, integer, text),
  public.telegram_post_ad_claim(bigint, uuid, integer)
TO service_role;

NOTIFY pgrst, 'reload schema';
