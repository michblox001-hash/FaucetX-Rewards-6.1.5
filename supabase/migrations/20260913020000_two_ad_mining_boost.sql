ALTER TABLE public.ad_views
  ADD COLUMN IF NOT EXISTS completion_count integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS completion_provider text,
  ADD COLUMN IF NOT EXISTS completion_event_ids text[] NOT NULL DEFAULT '{}';

DROP FUNCTION IF EXISTS public.verify_ad_view(uuid, text);

CREATE OR REPLACE FUNCTION public.verify_ad_view(
  p_ad_view_id uuid,
  p_provider text,
  p_event_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, auth
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_ad public.ad_views%ROWTYPE;
  v_session public.mining_sessions%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_reward numeric(20,4);
  v_completion_count integer;
BEGIN
  IF v_user_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Authentication required');
  END IF;
  IF p_provider NOT IN ('adsgram', 'monetag') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid provider');
  END IF;
  IF p_event_id IS NOT NULL AND (
       length(p_event_id) = 0 OR length(p_event_id) > 256
     ) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid ad event id');
  END IF;

  SELECT * INTO v_ad
  FROM public.ad_views
  WHERE id = p_ad_view_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Ad view not found');
  END IF;
  IF v_ad.user_id <> v_user_id THEN
    RETURN jsonb_build_object('success', false, 'error', 'Not your ad view');
  END IF;
  IF v_ad.rewarded THEN
    RETURN jsonb_build_object(
      'success', true, 'rewarded', true, 'reward', v_ad.reward_amount, 'duplicate', true
    );
  END IF;
  IF v_ad.mining_session_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining session required');
  END IF;
  IF p_event_id = ANY(COALESCE(v_ad.completion_event_ids, '{}'::text[])) THEN
    RETURN jsonb_build_object(
      'success', true, 'rewarded', false, 'message', 'Ad event already verified'
    );
  END IF;
  IF v_ad.completion_provider IS NOT NULL AND v_ad.completion_provider <> p_provider THEN
    RETURN jsonb_build_object('success', false, 'error', 'Ad provider sequence changed');
  END IF;

  SELECT * INTO v_settings
  FROM public.platform_settings
  WHERE id = 1;
  IF NOT FOUND
     OR (p_provider = 'adsgram' AND NOT COALESCE(v_settings.adsgram_enabled, false))
     OR (p_provider = 'monetag' AND NOT COALESCE(v_settings.monetag_enabled, false)) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Ad provider is disabled');
  END IF;
  IF COALESCE(v_settings.max_ads_per_session, 0) <= 0
     OR COALESCE(v_settings.ad_boost_multiplier, 0) <= 0
     OR COALESCE(v_settings.base_mining_reward, 0) <= 0 THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining reward configuration is invalid');
  END IF;

  SELECT * INTO v_session
  FROM public.mining_sessions
  WHERE id = v_ad.mining_session_id
    AND user_id = v_user_id
  FOR UPDATE;
  IF NOT FOUND OR v_session.status <> 'active' OR v_session.claimed_at IS NOT NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining session is not active');
  END IF;
  IF v_session.ads_watched >= v_settings.max_ads_per_session THEN
    RETURN jsonb_build_object('success', false, 'error', 'Maximum ads reached for this session');
  END IF;

  v_completion_count := LEAST(COALESCE(v_ad.completion_count, 0) + 1, 2);
  UPDATE public.ad_views
  SET completion_count = v_completion_count,
      completion_provider = p_provider,
      completion_event_ids = CASE
        WHEN p_event_id IS NULL THEN COALESCE(completion_event_ids, '{}'::text[])
        ELSE array_append(COALESCE(completion_event_ids, '{}'::text[]), p_event_id)
      END,
      adsgram_verified = adsgram_verified OR p_provider = 'adsgram',
      monetag_verified = monetag_verified OR p_provider = 'monetag'
  WHERE id = p_ad_view_id;

  IF v_completion_count < 2 THEN
    RETURN jsonb_build_object(
      'success', true, 'rewarded', false, 'completion_count', v_completion_count,
      'message', 'Ad 1 of 2 verified'
    );
  END IF;

  v_reward := v_settings.ad_boost_multiplier * v_settings.base_mining_reward;
  UPDATE public.ad_views
  SET rewarded = true, reward_amount = v_reward, verified_at = now()
  WHERE id = p_ad_view_id AND NOT rewarded;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Ad pair was already rewarded');
  END IF;

  UPDATE public.mining_sessions
  SET ads_watched = ads_watched + 1,
      boost_multiplier = boost_multiplier + v_settings.ad_boost_multiplier,
      total_reward = base_reward * (boost_multiplier + v_settings.ad_boost_multiplier)
  WHERE id = v_session.id
    AND user_id = v_user_id
    AND status = 'active'
    AND claimed_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Mining session is no longer active';
  END IF;

  UPDATE public.profiles
  SET total_ads_watched = COALESCE(total_ads_watched, 0) + 1,
      updated_at = now()
  WHERE id = v_user_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Profile not found';
  END IF;

  RETURN jsonb_build_object(
    'success', true, 'rewarded', true, 'completion_count', 2, 'reward', v_reward,
    'total_reward', v_session.base_reward
      * (v_session.boost_multiplier + v_settings.ad_boost_multiplier)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.verify_ad_view(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.verify_ad_view(uuid, text, text) TO authenticated;

NOTIFY pgrst, 'reload schema';
