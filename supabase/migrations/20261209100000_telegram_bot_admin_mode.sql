BEGIN;

ALTER TABLE public.platform_settings
  ADD COLUMN IF NOT EXISTS bot_admin_mode boolean NOT NULL DEFAULT false;

CREATE TABLE IF NOT EXISTS private.telegram_bot_admin_identity (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  telegram_user_id bigint NOT NULL CHECK (telegram_user_id > 0),
  updated_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO private.telegram_bot_admin_identity(singleton, telegram_user_id)
VALUES (true, 8307302561)
ON CONFLICT (singleton) DO NOTHING;

ALTER TABLE private.telegram_bot_admin_identity ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.telegram_bot_admin_identity FROM PUBLIC, anon, authenticated;
GRANT ALL ON private.telegram_bot_admin_identity TO service_role;

CREATE OR REPLACE FUNCTION private.is_primary_telegram_bot_admin(
  p_profile_id uuid,
  p_telegram_user_id bigint
)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, private
AS $$
  SELECT COALESCE(auth.role() = 'service_role', false)
    AND COALESCE((
      SELECT s.bot_admin_mode
      FROM public.platform_settings s
      WHERE s.id = 1
    ), false)
    AND EXISTS (
      SELECT 1
      FROM private.telegram_bot_admin_identity i
      JOIN public.profiles p ON p.telegram_id = i.telegram_user_id
      WHERE i.singleton
        AND i.telegram_user_id = p_telegram_user_id
        AND p.id = p_profile_id
    )
$$;

CREATE OR REPLACE FUNCTION public.telegram_bot_admin_state_for_user(
  p_telegram_user_id bigint
)
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, private
AS $$
  SELECT jsonb_build_object(
    'is_primary', auth.role() = 'service_role' AND EXISTS (
      SELECT 1
      FROM private.telegram_bot_admin_identity i
      JOIN public.profiles p ON p.telegram_id = i.telegram_user_id
      WHERE i.singleton
        AND i.telegram_user_id = p_telegram_user_id
    ),
    'mode_enabled', auth.role() = 'service_role'
      AND COALESCE((
        SELECT s.bot_admin_mode
        FROM public.platform_settings s
        WHERE s.id = 1
      ), false)
      AND EXISTS (
        SELECT 1
        FROM private.telegram_bot_admin_identity i
        JOIN public.profiles p ON p.telegram_id = i.telegram_user_id
        WHERE i.singleton
          AND i.telegram_user_id = p_telegram_user_id
      )
  )
$$;

REVOKE ALL ON FUNCTION private.is_primary_telegram_bot_admin(uuid, bigint)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.is_primary_telegram_bot_admin(uuid, bigint)
  TO service_role;
REVOKE ALL ON FUNCTION public.telegram_bot_admin_state_for_user(bigint)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.telegram_bot_admin_state_for_user(bigint)
  TO service_role;

ALTER TABLE public.telegram_advertiser_wizards
  ADD COLUMN IF NOT EXISTS admin_test_mode boolean NOT NULL DEFAULT false;

CREATE TABLE IF NOT EXISTS private.telegram_admin_test_campaigns (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  wizard_id uuid NOT NULL UNIQUE
    REFERENCES public.telegram_advertiser_wizards(id) ON DELETE RESTRICT,
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  telegram_user_id bigint NOT NULL CHECK (telegram_user_id > 0),
  campaign_type text NOT NULL CHECK (campaign_type IN ('channel', 'group', 'bot')),
  configuration jsonb NOT NULL CHECK (jsonb_typeof(configuration) = 'object'),
  estimated_participants integer NOT NULL CHECK (estimated_participants >= 0),
  test_only boolean NOT NULL DEFAULT true CHECK (test_only),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS telegram_admin_test_campaigns_profile_created_idx
  ON private.telegram_admin_test_campaigns(profile_id, created_at DESC);

ALTER TABLE private.telegram_admin_test_campaigns ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.telegram_admin_test_campaigns FROM PUBLIC, anon, authenticated;
GRANT ALL ON private.telegram_admin_test_campaigns TO service_role;

CREATE OR REPLACE FUNCTION public.start_telegram_advertiser_wizard(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_campaign_type text
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  v_id uuid;
  v_admin_test_mode boolean;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required' USING ERRCODE = '42501';
  END IF;
  IF p_campaign_type IS NULL OR p_campaign_type NOT IN ('channel', 'group', 'bot') THEN
    RAISE EXCEPTION 'Unsupported advertiser campaign type' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.profiles
    WHERE id = p_profile_id AND telegram_id = p_telegram_user_id
  ) THEN
    RAISE EXCEPTION 'A linked Telegram identity is required' USING ERRCODE = '42501';
  END IF;

  v_admin_test_mode := private.is_primary_telegram_bot_admin(p_profile_id, p_telegram_user_id);
  IF NOT v_admin_test_mode AND NOT EXISTS (
    SELECT 1 FROM public.advertisers
    WHERE user_id = p_profile_id AND status = 'active'
  ) THEN
    RAISE EXCEPTION 'A linked Telegram identity and active advertiser account are required';
  END IF;
  IF v_admin_test_mode AND p_campaign_type = 'bot' AND NOT EXISTS (
    SELECT 1 FROM public.advertisers
    WHERE user_id = p_profile_id AND status = 'active'
  ) THEN
    RAISE EXCEPTION 'Bot campaign tests require an active advertiser-owned tested integration';
  END IF;

  UPDATE public.telegram_advertiser_wizards
  SET status = 'cancelled', updated_at = now(), version = version + 1
  WHERE profile_id = p_profile_id AND status = 'collecting';
  INSERT INTO public.telegram_advertiser_wizards(
    profile_id, telegram_user_id, campaign_type, step, admin_test_mode
  ) VALUES (
    p_profile_id, p_telegram_user_id, p_campaign_type, 'title', v_admin_test_mode
  )
  RETURNING id INTO v_id;
  RETURN jsonb_build_object(
    'success', true, 'wizard_id', v_id, 'step', 'title', 'version', 0,
    'admin_test_mode', v_admin_test_mode
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.save_telegram_advertiser_wizard(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_wizard_id uuid,
  p_expected_version integer,
  p_step text,
  p_draft jsonb
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  v_row public.telegram_advertiser_wizards%ROWTYPE;
  v_minimum numeric(20,8);
  v_budget numeric(20,8);
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required' USING ERRCODE = '42501';
  END IF;
  IF p_step IS NULL OR p_step NOT IN (
    'title', 'description', 'destination_url', 'group_chat_id', 'instructions',
    'retention_hours', 'objective', 'action_description', 'integration_id',
    'budget_usd', 'cpc_usd', 'daily_budget_usd', 'countries', 'devices',
    'expires_at', 'verify_admin', 'review'
  ) THEN
    RAISE EXCEPTION 'Unsupported advertiser wizard step' USING ERRCODE = '22023';
  END IF;
  IF p_draft IS NULL OR jsonb_typeof(p_draft) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'Advertiser wizard data must be a JSON object' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_row
  FROM public.telegram_advertiser_wizards
  WHERE id = p_wizard_id AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id
    AND status = 'collecting' AND expires_at > now()
    AND version = p_expected_version
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Wizard is expired, stale, or belongs to another user';
  END IF;
  IF v_row.admin_test_mode
     AND NOT private.is_primary_telegram_bot_admin(p_profile_id, p_telegram_user_id) THEN
    RAISE EXCEPTION 'Bot Admin Mode is off or this identity is not authorized'
      USING ERRCODE = '42501';
  END IF;
  IF NOT v_row.admin_test_mode AND NOT EXISTS (
    SELECT 1 FROM public.advertisers
    WHERE user_id = p_profile_id AND status = 'active'
  ) THEN
    RAISE EXCEPTION 'Active advertiser account not found';
  END IF;
  IF p_step = 'cpc_usd' AND v_row.campaign_type IN ('channel', 'group')
     AND p_draft ? 'budget_usd' AND NOT v_row.admin_test_mode THEN
    IF jsonb_typeof(p_draft->'budget_usd') IS DISTINCT FROM 'number' THEN
      RAISE EXCEPTION 'Campaign budget must be a positive USD amount' USING ERRCODE = '22023';
    END IF;
    v_budget := (p_draft->>'budget_usd')::numeric;
    SELECT minimum_campaign_budget_usd INTO STRICT v_minimum
    FROM public.platform_settings WHERE id = 1 FOR SHARE;
    IF v_budget < v_minimum THEN
      RETURN jsonb_build_object(
        'success', false, 'error_code', 'minimum_campaign_budget_not_met',
        'minimum_campaign_budget_usd', v_minimum, 'entered_budget_usd', v_budget
      );
    END IF;
  END IF;

  UPDATE public.telegram_advertiser_wizards
  SET step = p_step, draft = p_draft, version = version + 1,
      expires_at = now() + interval '24 hours', updated_at = now()
  WHERE id = v_row.id
  RETURNING * INTO v_row;
  RETURN jsonb_build_object(
    'success', true, 'wizard_id', v_row.id, 'step', v_row.step,
    'draft', v_row.draft, 'version', v_row.version,
    'campaign_type', v_row.campaign_type, 'admin_test_mode', v_row.admin_test_mode
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.save_telegram_advertiser_wizard_as_draft(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_wizard_id uuid,
  p_expected_version integer
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  v_row public.telegram_advertiser_wizards%ROWTYPE;
  v_minimum numeric(20,8);
  v_budget numeric(20,8);
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO v_row
  FROM public.telegram_advertiser_wizards
  WHERE id = p_wizard_id AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id
    AND status = 'collecting' AND expires_at > now()
    AND version = p_expected_version
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Wizard is expired, stale, or belongs to another user';
  END IF;
  IF v_row.admin_test_mode
     AND NOT private.is_primary_telegram_bot_admin(p_profile_id, p_telegram_user_id) THEN
    RAISE EXCEPTION 'Bot Admin Mode is off or this identity is not authorized'
      USING ERRCODE = '42501';
  END IF;
  IF NOT v_row.admin_test_mode AND NOT EXISTS (
    SELECT 1 FROM public.advertisers
    WHERE user_id = p_profile_id AND status = 'active'
  ) THEN
    RAISE EXCEPTION 'Active advertiser account not found';
  END IF;
  IF v_row.campaign_type IN ('channel', 'group')
     AND v_row.draft ? 'budget_usd' AND NOT v_row.admin_test_mode THEN
    IF jsonb_typeof(v_row.draft->'budget_usd') IS DISTINCT FROM 'number' THEN
      RAISE EXCEPTION 'Campaign budget must be a positive USD amount' USING ERRCODE = '22023';
    END IF;
    v_budget := (v_row.draft->>'budget_usd')::numeric;
    SELECT minimum_campaign_budget_usd INTO STRICT v_minimum
    FROM public.platform_settings WHERE id = 1 FOR SHARE;
    IF v_budget < v_minimum THEN
      RETURN jsonb_build_object(
        'success', false, 'error_code', 'minimum_campaign_budget_not_met',
        'minimum_campaign_budget_usd', v_minimum, 'entered_budget_usd', v_budget
      );
    END IF;
  END IF;

  UPDATE public.telegram_advertiser_wizards
  SET status = 'saved_draft',
      step = CASE WHEN campaign_type IN ('channel', 'group') THEN 'verify_admin' ELSE step END,
      draft = CASE WHEN campaign_type IN ('channel', 'group')
        THEN draft - 'admin_verification' ELSE draft END,
      version = version + 1, expires_at = now() + interval '90 days', updated_at = now()
  WHERE id = v_row.id
  RETURNING * INTO v_row;
  RETURN jsonb_build_object(
    'success', true, 'wizard_id', v_row.id, 'status', v_row.status,
    'step', v_row.step, 'version', v_row.version
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.resume_telegram_advertiser_wizard(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_wizard_id uuid,
  p_expected_version integer
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  v_row public.telegram_advertiser_wizards%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles
       WHERE id = p_profile_id AND telegram_id = p_telegram_user_id
     ) THEN
    RAISE EXCEPTION 'Service authentication or linked Telegram identity is invalid';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.telegram_advertiser_wizards
    WHERE profile_id = p_profile_id AND status = 'collecting'
      AND expires_at > now() AND id <> p_wizard_id
  ) THEN
    RAISE EXCEPTION 'Finish or save your current campaign setup before resuming another draft';
  END IF;
  SELECT * INTO v_row FROM public.telegram_advertiser_wizards
  WHERE id = p_wizard_id AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id AND status = 'saved_draft'
    AND expires_at > now() AND version = p_expected_version
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Saved draft is expired, stale, or belongs to another user';
  END IF;
  IF v_row.admin_test_mode THEN
    IF NOT private.is_primary_telegram_bot_admin(p_profile_id, p_telegram_user_id) THEN
      RAISE EXCEPTION 'Bot Admin Mode is off or this identity is not authorized'
        USING ERRCODE = '42501';
    END IF;
  ELSIF NOT EXISTS (
    SELECT 1 FROM public.advertisers
    WHERE user_id = p_profile_id AND status = 'active'
  ) THEN
    RAISE EXCEPTION 'Active advertiser account not found';
  END IF;

  UPDATE public.telegram_advertiser_wizards
  SET status = 'collecting', version = version + 1,
      expires_at = now() + interval '24 hours', updated_at = now()
  WHERE id = v_row.id
  RETURNING * INTO v_row;
  RETURN jsonb_build_object(
    'success', true, 'wizard_id', v_row.id, 'step', v_row.step,
    'draft', v_row.draft, 'version', v_row.version,
    'campaign_type', v_row.campaign_type, 'admin_test_mode', v_row.admin_test_mode
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.submit_telegram_admin_test_campaign(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_wizard_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  w public.telegram_advertiser_wizards%ROWTYPE;
  s public.platform_settings%ROWTYPE;
  v_test private.telegram_admin_test_campaigns%ROWTYPE;
  v_budget numeric(20,8);
  v_daily_budget numeric(20,8);
  v_cpc numeric(12,5);
  v_platform_charge numeric(12,5);
  v_geo numeric(12,5);
  v_cost numeric(20,8);
  v_participants integer;
  v_countries text[];
  v_devices text[];
  v_expires_at timestamptz;
  v_retention_required boolean;
  v_retention_hours integer;
  v_destination text;
  v_bot_username text;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR NOT private.is_primary_telegram_bot_admin(p_profile_id, p_telegram_user_id) THEN
    RAISE EXCEPTION 'Bot Admin Mode and primary Telegram identity are required'
      USING ERRCODE = '42501';
  END IF;
  SELECT * INTO w FROM public.telegram_advertiser_wizards
  WHERE id = p_wizard_id AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id AND admin_test_mode
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Admin test wizard not found or identity mismatch'
      USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_test FROM private.telegram_admin_test_campaigns
  WHERE wizard_id = w.id;
  IF FOUND THEN
    RETURN jsonb_build_object(
      'success', true, 'duplicate', true, 'admin_test', true,
      'admin_test_campaign_id', v_test.id,
      'campaign_type', v_test.campaign_type,
      'estimated_participants', v_test.estimated_participants,
      'test_only', true
    );
  END IF;
  IF w.status <> 'collecting' OR w.expires_at <= now() OR w.step <> 'review' THEN
    RAISE EXCEPTION 'Admin test wizard is not ready to submit';
  END IF;

  SELECT * INTO STRICT s FROM public.platform_settings WHERE id = 1;
  IF jsonb_typeof(w.draft) IS DISTINCT FROM 'object'
     OR jsonb_typeof(w.draft->'budget_usd') IS DISTINCT FROM 'number'
     OR jsonb_typeof(w.draft->'cpc_usd') IS DISTINCT FROM 'number'
     OR COALESCE(jsonb_typeof(w.draft->'countries'), 'null') NOT IN ('array', 'null')
     OR COALESCE(jsonb_typeof(w.draft->'devices'), 'null') NOT IN ('array', 'null')
     OR COALESCE(jsonb_typeof(w.draft->'retention_required'), 'null')
        NOT IN ('boolean', 'null') THEN
    RAISE EXCEPTION 'Admin test campaign data is incomplete or invalid'
      USING ERRCODE = '22023';
  END IF;
  IF length(btrim(COALESCE(w.draft->>'title', ''))) NOT BETWEEN 3 AND 80
     OR length(btrim(COALESCE(w.draft->>'description', ''))) NOT BETWEEN 10 AND 300
     OR length(btrim(COALESCE(w.draft->>'instructions', ''))) NOT BETWEEN 3 AND 1000 THEN
    RAISE EXCEPTION 'Campaign title, description, or instructions are invalid'
      USING ERRCODE = '22023';
  END IF;

  v_budget := (w.draft->>'budget_usd')::numeric;
  v_cpc := (w.draft->>'cpc_usd')::numeric;
  v_daily_budget := NULLIF(w.draft->>'daily_budget_usd', '')::numeric;
  v_countries := ARRAY(
    SELECT jsonb_array_elements_text(
      CASE WHEN jsonb_typeof(w.draft->'countries') = 'array'
        THEN w.draft->'countries' ELSE '[]'::jsonb END
    )
  );
  v_devices := ARRAY(
    SELECT jsonb_array_elements_text(
      CASE WHEN jsonb_typeof(w.draft->'devices') = 'array'
        THEN w.draft->'devices' ELSE '[]'::jsonb END
    )
  );
  v_expires_at := NULLIF(w.draft->>'expires_at', '')::timestamptz;
  IF v_budget <= 0 OR v_budget > s.telegram_channel_max_budget_usd
     OR v_budget <> round(v_budget, 8)
     OR (v_daily_budget IS NOT NULL AND (
       v_daily_budget <= 0 OR v_daily_budget > v_budget
       OR v_daily_budget <> round(v_daily_budget, 8)
     ))
     OR (v_expires_at IS NOT NULL AND v_expires_at <= now()) THEN
    RAISE EXCEPTION 'Test campaign budget is outside valid positive limits'
      USING ERRCODE = '22023';
  END IF;
  IF EXISTS (
       SELECT 1 FROM jsonb_array_elements(
         CASE WHEN jsonb_typeof(w.draft->'countries') = 'array'
           THEN w.draft->'countries' ELSE '[]'::jsonb END
       ) AS country(value)
       WHERE jsonb_typeof(country.value) IS DISTINCT FROM 'string'
     ) OR EXISTS (
       SELECT 1 FROM jsonb_array_elements(
         CASE WHEN jsonb_typeof(w.draft->'devices') = 'array'
           THEN w.draft->'devices' ELSE '[]'::jsonb END
       ) AS device(value)
       WHERE jsonb_typeof(device.value) IS DISTINCT FROM 'string'
     ) OR EXISTS (
       SELECT 1 FROM unnest(v_countries) AS country
       WHERE country IS NULL OR country !~ '^[A-Z]{2}$'
     ) OR cardinality(v_countries) > 250
     OR EXISTS (
       SELECT 1 FROM unnest(v_devices) AS device
       WHERE device IS NULL OR device NOT IN ('mobile', 'desktop', 'tablet')
     ) OR cardinality(v_devices) > 3 THEN
    RAISE EXCEPTION 'Campaign targeting data is invalid' USING ERRCODE = '22023';
  END IF;
  IF v_cpc < 0.005 OR v_cpc <> round(v_cpc, 5) THEN
    RAISE EXCEPTION 'Campaign CPC is invalid' USING ERRCODE = '22023';
  END IF;
  IF w.campaign_type = 'bot' THEN
    v_platform_charge := s.telegram_bot_platform_charge_usd;
    IF v_cpc < s.telegram_bot_minimum_cpc_usd THEN
      RAISE EXCEPTION 'Campaign CPC is below the configured Bot minimum'
        USING ERRCODE = '22023';
    END IF;
  ELSE
    v_platform_charge := s.telegram_chat_platform_charge_usd;
    IF v_cpc < s.telegram_chat_minimum_cpc_usd THEN
      RAISE EXCEPTION 'Campaign CPC is below the configured Chat minimum'
        USING ERRCODE = '22023';
    END IF;
  END IF;
  IF v_platform_charge < 0 OR v_platform_charge >= v_cpc THEN
    RAISE EXCEPTION 'Campaign CPC does not fund the configured platform charge'
      USING ERRCODE = '22023';
  END IF;
  v_geo := CASE
    WHEN jsonb_typeof(w.draft->'countries') = 'array'
      THEN CASE WHEN jsonb_array_length(w.draft->'countries') > 0
        THEN s.telegram_channel_geography_surcharge_usd ELSE 0 END
    ELSE 0
  END;
  v_cost := v_cpc + v_geo;
  IF v_daily_budget IS NOT NULL AND v_daily_budget < v_cost THEN
    RAISE EXCEPTION 'Daily budget must cover one estimated completion'
      USING ERRCODE = '22023';
  END IF;
  IF w.campaign_type IN ('channel', 'group') THEN
    v_retention_required := COALESCE((w.draft->>'retention_required')::boolean, true);
    IF v_retention_required THEN
      IF jsonb_typeof(w.draft->'retention_hours') IS DISTINCT FROM 'number'
         OR (w.draft->>'retention_hours')::numeric <>
            round((w.draft->>'retention_hours')::numeric) THEN
        RAISE EXCEPTION 'Campaign retention period is invalid' USING ERRCODE = '22023';
      END IF;
      v_retention_hours := (w.draft->>'retention_hours')::integer;
      IF v_retention_hours NOT BETWEEN s.telegram_channel_min_retention_hours
           AND s.telegram_channel_max_retention_hours THEN
        RAISE EXCEPTION 'Campaign retention period is outside configured limits'
          USING ERRCODE = '22023';
      END IF;
    END IF;
  END IF;
  v_participants := LEAST(
    floor(v_budget / v_cost)::numeric,
    s.telegram_channel_max_participants::numeric
  )::integer;
  IF w.campaign_type IN ('channel', 'group') THEN
    v_destination := w.draft->>'destination_url';
    IF v_destination IS NULL
       OR w.draft->'admin_verification'->>'chat_id' IS NULL
       OR w.draft->'admin_verification'->>'verified_at' IS NULL
       OR p_wizard_id::text IS DISTINCT FROM w.draft->'admin_verification'->>'wizard_id'
       OR w.version::text IS DISTINCT FROM w.draft->'admin_verification'->>'wizard_version'
       OR w.draft->'admin_verification'->>'destination_url' IS DISTINCT FROM v_destination
       OR (w.campaign_type = 'group'
         AND w.draft->'admin_verification'->>'chat_id'
           IS DISTINCT FROM w.draft->>'group_chat_id') THEN
      RAISE EXCEPTION 'Campaign destination verification is stale or mismatched'
        USING ERRCODE = '22023';
    END IF;
    IF (w.campaign_type = 'channel'
          AND v_destination !~ '^https://t\.me/[A-Za-z0-9_]{5,32}/?$')
       OR (w.campaign_type = 'group'
          AND v_destination !~ '^https://t\.me/[A-Za-z0-9_]{5,32}/?$'
          AND v_destination !~ '^https://t\.me/\+[A-Za-z0-9_-]{8,}/?$'
          AND v_destination !~ '^https://t\.me/joinchat/[A-Za-z0-9_-]{8,}/?$') THEN
      RAISE EXCEPTION 'Telegram destination is invalid' USING ERRCODE = '22023';
    END IF;
    IF w.campaign_type = 'group'
       AND (w.draft->>'group_chat_id' IS NULL
         OR w.draft->>'group_chat_id' !~ '^-?[0-9]{5,20}$') THEN
      RAISE EXCEPTION 'Telegram group ID is invalid' USING ERRCODE = '22023';
    END IF;
  ELSE
    v_destination := w.draft->>'destination_url';
    v_bot_username := substring(v_destination from '^https://t\.me/([A-Za-z0-9_]{5,32})');
    IF v_bot_username IS NULL
       OR v_destination !~ '^https://t\.me/[A-Za-z0-9_]{5,32}(\?start=[A-Za-z0-9_-]{1,64})?$'
       OR lower(v_bot_username) !~ 'bot$'
       OR w.draft->>'objective' IS NULL
       OR w.draft->>'objective' NOT IN (
         'start_bot', 'complete_interaction', 'advertiser_action'
       )
       OR (w.draft->>'objective' = 'advertiser_action'
         AND length(btrim(COALESCE(w.draft->>'action_description', ''))) NOT BETWEEN 3 AND 500)
       OR NOT EXISTS (
         SELECT 1
         FROM public.telegram_bot_integrations i
         JOIN public.advertisers a ON a.id = i.advertiser_id
         WHERE i.id = NULLIF(w.draft->>'integration_id', '')::uuid
           AND a.user_id = p_profile_id AND a.status = 'active'
           AND i.status = 'active' AND i.last_tested_at IS NOT NULL
           AND lower(i.bot_username) = lower(v_bot_username)
       ) THEN
      RAISE EXCEPTION 'An active tested integration owned by this profile is required'
        USING ERRCODE = '42501';
    END IF;
  END IF;

  INSERT INTO private.telegram_admin_test_campaigns(
    wizard_id, profile_id, telegram_user_id, campaign_type,
    configuration, estimated_participants
  ) VALUES (
    w.id, p_profile_id, p_telegram_user_id, w.campaign_type,
    w.draft || jsonb_build_object(
      'admin_test_campaign', true,
      'test_only', true,
      'budget_minimum_bypassed', true,
      'advertising_balance_bypassed', true,
      'live_delivery', false
    ),
    v_participants
  )
  RETURNING * INTO v_test;

  UPDATE public.telegram_advertiser_wizards
  SET status = 'submitted', version = version + 1, updated_at = now()
  WHERE id = w.id;
  RETURN jsonb_build_object(
    'success', true, 'admin_test', true,
    'admin_test_campaign_id', v_test.id,
    'campaign_type', v_test.campaign_type,
    'estimated_participants', v_test.estimated_participants,
    'test_only', true
  );
END;
$$;

REVOKE ALL ON FUNCTION public.submit_telegram_admin_test_campaign(uuid, bigint, uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.submit_telegram_admin_test_campaign(uuid, bigint, uuid)
  TO service_role;

CREATE OR REPLACE FUNCTION private.guard_admin_test_wizard_live_submission()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, private
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.admin_test_mode AND NOT private.is_primary_telegram_bot_admin(
      NEW.profile_id, NEW.telegram_user_id
    ) THEN
      RAISE EXCEPTION 'Only the enabled primary Telegram administrator can create test wizards'
        USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;
  IF OLD.admin_test_mode IS DISTINCT FROM NEW.admin_test_mode THEN
    RAISE EXCEPTION 'Admin test wizard status cannot be changed'
      USING ERRCODE = '42501';
  END IF;
  IF OLD.admin_test_mode AND NEW.campaign_task_id IS NOT NULL THEN
    RAISE EXCEPTION 'Admin test wizards cannot be attached to a live campaign task'
      USING ERRCODE = '42501';
  END IF;
  IF OLD.admin_test_mode AND NEW.status = 'submitted'
     AND NOT EXISTS (
       SELECT 1 FROM private.telegram_admin_test_campaigns
       WHERE wizard_id = OLD.id AND profile_id = OLD.profile_id
         AND telegram_user_id = OLD.telegram_user_id AND test_only
     ) THEN
    RAISE EXCEPTION 'Admin test wizards can only submit isolated test records'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS guard_admin_test_wizard_live_submission
  ON public.telegram_advertiser_wizards;
CREATE TRIGGER guard_admin_test_wizard_live_submission
  BEFORE INSERT OR UPDATE ON public.telegram_advertiser_wizards
  FOR EACH ROW EXECUTE FUNCTION private.guard_admin_test_wizard_live_submission();

CREATE OR REPLACE FUNCTION private.cancel_admin_test_wizards_when_mode_disabled()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
BEGIN
  IF OLD.bot_admin_mode AND NOT NEW.bot_admin_mode THEN
    UPDATE public.telegram_advertiser_wizards
    SET status = 'cancelled', version = version + 1, updated_at = now()
    WHERE admin_test_mode
      AND status IN ('collecting', 'saved_draft');
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS cancel_admin_test_wizards_when_mode_disabled
  ON public.platform_settings;
CREATE TRIGGER cancel_admin_test_wizards_when_mode_disabled
  AFTER UPDATE OF bot_admin_mode ON public.platform_settings
  FOR EACH ROW EXECUTE FUNCTION private.cancel_admin_test_wizards_when_mode_disabled();

REVOKE ALL ON FUNCTION private.guard_admin_test_wizard_live_submission()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.cancel_admin_test_wizards_when_mode_disabled()
  FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.start_telegram_advertiser_wizard(uuid, bigint, text)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.save_telegram_advertiser_wizard(uuid, bigint, uuid, integer, text, jsonb)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.save_telegram_advertiser_wizard_as_draft(uuid, bigint, uuid, integer)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.resume_telegram_advertiser_wizard(uuid, bigint, uuid, integer)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.start_telegram_advertiser_wizard(uuid, bigint, text)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.save_telegram_advertiser_wizard(uuid, bigint, uuid, integer, text, jsonb)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.save_telegram_advertiser_wizard_as_draft(uuid, bigint, uuid, integer)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.resume_telegram_advertiser_wizard(uuid, bigint, uuid, integer)
  TO service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;
