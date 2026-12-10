BEGIN;

ALTER TABLE public.platform_settings
  ADD COLUMN IF NOT EXISTS minimum_campaign_budget_usd numeric(20,8) NOT NULL DEFAULT 0.10;

ALTER TABLE public.platform_settings
  ADD CONSTRAINT platform_settings_minimum_campaign_budget_positive
  CHECK (
    minimum_campaign_budget_usd > 0
    AND minimum_campaign_budget_usd <= telegram_channel_max_budget_usd
  );

UPDATE public.platform_settings
SET minimum_campaign_budget_usd = 0.10,
    telegram_channel_min_participants = 20
WHERE id = 1;

CREATE OR REPLACE FUNCTION private.create_telegram_campaign_priced(
  p_campaign_type text,
  p_advertiser_user_id uuid,
  p_title text,
  p_description text,
  p_destination_url text,
  p_chat_id text,
  p_instructions text,
  p_retention_hours integer,
  p_retention_required boolean,
  p_budget_usd numeric,
  p_advertiser_cpc_usd numeric,
  p_daily_budget_usd numeric,
  p_country_targeting text[],
  p_device_targeting text[],
  p_expires_at timestamptz
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  a public.advertisers%ROWTYPE;
  s public.platform_settings%ROWTYPE;
  v_minimum_cpc numeric(12,5);
  v_platform_charge numeric(12,5);
  v_advertiser_cpc numeric(12,5);
  v_reward_usd numeric(12,5);
  v_geo numeric(12,5);
  v_targeted_cost numeric(12,5);
  v_participants integer;
  v_reward_fcx numeric(20,4);
  v_task_id uuid;
  v_countries text[] := COALESCE(p_country_targeting, ARRAY[]::text[]);
  v_devices text[] := COALESCE(p_device_targeting, ARRAY[]::text[]);
  v_destination_is_valid boolean;
  v_retention integer := CASE WHEN p_retention_required THEN p_retention_hours ELSE 1 END;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required' USING ERRCODE = '42501';
  END IF;
  IF p_campaign_type NOT IN ('channel', 'group') THEN
    RAISE EXCEPTION 'Unsupported Telegram campaign type';
  END IF;
  IF length(btrim(COALESCE(p_title, ''))) NOT BETWEEN 3 AND 80
     OR length(btrim(COALESCE(p_description, ''))) NOT BETWEEN 10 AND 300
     OR length(btrim(COALESCE(p_instructions, ''))) NOT BETWEEN 3 AND 1000 THEN
    RAISE EXCEPTION 'Campaign title, description, and instructions are required';
  END IF;
  IF p_campaign_type = 'channel' THEN
    v_destination_is_valid := p_destination_url ~ '^https://t\.me/[A-Za-z0-9_]{5,32}/?$'
      AND p_chat_id ~ '^(@[A-Za-z0-9_]{5,32}|-?[0-9]{1,20})$';
  ELSE
    v_destination_is_valid :=
      p_destination_url ~ '^https://t\.me/[A-Za-z0-9_]{5,32}/?$'
      OR p_destination_url ~ '^https://t\.me/\+[A-Za-z0-9_-]{8,}/?$'
      OR p_destination_url ~ '^https://t\.me/joinchat/[A-Za-z0-9_-]{8,}/?$';
    v_destination_is_valid := COALESCE(v_destination_is_valid, false)
      AND p_chat_id ~ '^-?[0-9]{1,20}$';
  END IF;
  IF NOT COALESCE(v_destination_is_valid, false) THEN
    RAISE EXCEPTION 'Telegram destination or chat ID is invalid';
  END IF;
  IF EXISTS (SELECT 1 FROM unnest(v_countries) x WHERE x IS NULL OR x !~ '^[A-Z]{2}$')
     OR cardinality(v_countries) > 250
     OR EXISTS (SELECT 1 FROM unnest(v_devices) x WHERE x IS NULL OR x NOT IN ('mobile', 'desktop', 'tablet'))
     OR cardinality(v_devices) > 3 THEN
    RAISE EXCEPTION 'Campaign targeting is invalid';
  END IF;
  IF p_expires_at IS NOT NULL AND p_expires_at <= now() THEN
    RAISE EXCEPTION 'Campaign end date must be in the future';
  END IF;
  IF p_budget_usd IS NULL OR p_budget_usd <> round(p_budget_usd, 8)
     OR p_budget_usd NOT BETWEEN 0.00000001 AND 1000000000 THEN
    RAISE EXCEPTION 'Campaign budget is invalid';
  END IF;
  IF p_daily_budget_usd IS NOT NULL AND (
       p_daily_budget_usd <= 0
       OR p_daily_budget_usd <> round(p_daily_budget_usd, 8)
       OR p_daily_budget_usd > p_budget_usd
     ) THEN
    RAISE EXCEPTION 'Daily budget must be positive and cannot exceed the total campaign budget';
  END IF;
  IF p_advertiser_cpc_usd IS NULL
     OR p_advertiser_cpc_usd <> round(p_advertiser_cpc_usd, 5) THEN
    RAISE EXCEPTION 'Advertiser CPC must be a USD amount with at most five decimal places';
  END IF;

  SELECT * INTO a FROM public.advertisers
  WHERE user_id = p_advertiser_user_id AND status = 'active'
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Active advertiser account not found'; END IF;
  SELECT * INTO s FROM public.platform_settings WHERE id = 1;
  IF NOT FOUND OR s.exchange_rate_fcx_usd <= 0 THEN
    RAISE EXCEPTION 'Campaign pricing or FCX conversion settings are unavailable';
  END IF;
  IF p_budget_usd < s.minimum_campaign_budget_usd THEN
    RETURN jsonb_build_object(
      'success', false,
      'error_code', 'minimum_campaign_budget_not_met',
      'minimum_campaign_budget_usd', s.minimum_campaign_budget_usd,
      'entered_budget_usd', p_budget_usd
    );
  END IF;
  IF p_budget_usd > s.telegram_channel_max_budget_usd THEN
    RAISE EXCEPTION 'Campaign budget is outside administrator-configured limits';
  END IF;
  IF p_retention_required AND (
       p_retention_hours IS NULL OR
       p_retention_hours NOT BETWEEN s.telegram_channel_min_retention_hours
         AND s.telegram_channel_max_retention_hours
     ) THEN
    RAISE EXCEPTION 'Retention period is outside administrator-configured limits';
  END IF;
  v_minimum_cpc := CASE WHEN p_campaign_type = 'bot'
    THEN s.telegram_bot_minimum_cpc_usd ELSE s.telegram_chat_minimum_cpc_usd END;
  v_platform_charge := CASE WHEN p_campaign_type = 'bot'
    THEN s.telegram_bot_platform_charge_usd ELSE s.telegram_chat_platform_charge_usd END;
  v_advertiser_cpc := round(p_advertiser_cpc_usd, 5);
  IF v_advertiser_cpc < 0.00500 OR v_advertiser_cpc < v_minimum_cpc THEN
    RAISE EXCEPTION 'Advertiser CPC is below the administrator-configured minimum of $%', v_minimum_cpc;
  END IF;
  IF v_platform_charge < 0 OR v_platform_charge >= v_advertiser_cpc THEN
    RAISE EXCEPTION 'Platform charge must be less than advertiser CPC';
  END IF;
  v_reward_usd := v_advertiser_cpc - v_platform_charge;
  v_geo := CASE WHEN cardinality(v_countries) > 0
    THEN s.telegram_channel_geography_surcharge_usd ELSE 0 END;
  v_targeted_cost := v_advertiser_cpc + v_geo;
  IF p_daily_budget_usd IS NOT NULL AND p_daily_budget_usd < v_targeted_cost THEN
    RAISE EXCEPTION 'Daily budget must cover at least one verified completion';
  END IF;
  v_participants := LEAST(
    floor(p_budget_usd / v_targeted_cost)::integer,
    s.telegram_channel_max_participants
  );
  IF v_participants < s.telegram_channel_min_participants THEN
    RAISE EXCEPTION 'Budget cannot fund the minimum configured participant count';
  END IF;
  IF a.wallet_balance < p_budget_usd THEN
    RETURN jsonb_build_object(
      'success', false,
      'error_code', 'insufficient_advertising_balance',
      'required_campaign_budget_usd', p_budget_usd,
      'available_advertising_balance_usd', a.wallet_balance
    );
  END IF;

  v_reward_fcx := round(v_reward_usd / s.exchange_rate_fcx_usd, 4);
  IF v_reward_fcx <= 0 THEN RAISE EXCEPTION 'Participant reward converts to zero FCX'; END IF;
  PERFORM set_config('app.telegram_channel_campaign_rpc', 'on', true);
  INSERT INTO public.sponsored_tasks (
    advertiser_id, title, description, category, url, reward_amount, task_type,
    target_count, completed_count, budget, spent, status, verification_method,
    instructions, starts_at, expires_at, max_participants, country_targeting,
    device_targeting, task_config
  ) VALUES (
    a.id, btrim(p_title), btrim(p_description), 'telegram_join', p_destination_url,
    v_reward_fcx, 'join', v_participants, 0, 1000000000000000, 0,
    'pending_approval', 'automatic', btrim(p_instructions), now(), p_expires_at,
    2147483647, NULLIF(v_countries, ARRAY[]::text[]),
    NULLIF(v_devices, ARRAY[]::text[]),
    jsonb_build_object(
      'version', 1,
      'experience', 'watch_earn',
      'platform', 'telegram',
      'subcategory', CASE WHEN p_campaign_type = 'group' THEN 'Group join' ELSE 'Channel join' END,
      'channel_campaign', jsonb_build_object(
        'version', 1, 'campaign_type', p_campaign_type,
        'retention_hours', v_retention, 'retention_required', p_retention_required
      ),
      'reward', jsonb_build_object(
        'bonus_amount', 0, 'daily_user_limit', NULL,
        'estimated_completion_minutes', 1, 'allow_repeats', false, 'max_repeats', 1
      ),
      'targeting', jsonb_build_object(
        'countries', to_jsonb(v_countries), 'devices', to_jsonb(v_devices),
        'audience', 'all', 'user_limit', v_participants
      ),
      'verification', jsonb_build_object(
        'method', 'automatic',
        'telegram_chat_type', p_campaign_type,
        'telegram_chat_id', p_chat_id,
        'telegram_membership_status', 'any_member',
        'telegram_auto_verification_enabled', true
      )
    )
  ) RETURNING id INTO v_task_id;

  INSERT INTO public.telegram_channel_campaigns (
    task_id, advertiser_id, channel_url, channel_chat_id, budget_usd,
    retention_hours, retention_required, bot_access_verified_at, campaign_type,
    advertiser_cpc_usd, daily_budget_usd
  ) VALUES (
    v_task_id, a.id, btrim(p_destination_url), btrim(p_chat_id), round(p_budget_usd, 8),
    v_retention, p_retention_required, now(), p_campaign_type,
    v_advertiser_cpc, round(p_daily_budget_usd, 8)
  );
  RETURN jsonb_build_object(
    'success', true, 'task_id', v_task_id, 'status', 'pending_approval',
    'campaign_type', p_campaign_type, 'advertiser_cpc_usd', v_advertiser_cpc,
    'participant_reward_usd', v_reward_usd, 'platform_charge_usd', v_platform_charge,
    'geography_surcharge_usd', v_geo, 'targeted_cost_usd', v_targeted_cost,
    'max_participants', v_participants, 'budget_usd', p_budget_usd,
    'daily_budget_usd', p_daily_budget_usd, 'retention_hours', v_retention,
    'reward_fcx', v_reward_fcx, 'advertising_balance_usd', a.wallet_balance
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
  WHERE id = p_wizard_id
    AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id
    AND status = 'collecting'
    AND expires_at > now()
    AND version = p_expected_version
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Wizard is expired, stale, or belongs to another user';
  END IF;
  IF p_step = 'cpc_usd'
     AND v_row.campaign_type IN ('channel', 'group')
     AND p_draft ? 'budget_usd' THEN
    IF jsonb_typeof(p_draft->'budget_usd') IS DISTINCT FROM 'number' THEN
      RAISE EXCEPTION 'Campaign budget must be a positive USD amount' USING ERRCODE = '22023';
    END IF;
    v_budget := (p_draft->>'budget_usd')::numeric;
    SELECT minimum_campaign_budget_usd INTO STRICT v_minimum
    FROM public.platform_settings WHERE id = 1 FOR SHARE;
    IF v_budget < v_minimum THEN
      RETURN jsonb_build_object(
        'success', false,
        'error_code', 'minimum_campaign_budget_not_met',
        'minimum_campaign_budget_usd', v_minimum,
        'entered_budget_usd', v_budget
      );
    END IF;
  END IF;

  UPDATE public.telegram_advertiser_wizards
  SET step = p_step,
      draft = p_draft,
      version = version + 1,
      expires_at = now() + interval '24 hours',
      updated_at = now()
  WHERE id = v_row.id
  RETURNING * INTO v_row;
  RETURN jsonb_build_object(
    'success', true, 'wizard_id', v_row.id, 'step', v_row.step,
    'draft', v_row.draft, 'version', v_row.version, 'campaign_type', v_row.campaign_type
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
  WHERE id = p_wizard_id
    AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id
    AND status = 'collecting'
    AND expires_at > now()
    AND version = p_expected_version
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Wizard is expired, stale, or belongs to another user';
  END IF;
  IF v_row.campaign_type IN ('channel', 'group')
     AND v_row.draft ? 'budget_usd' THEN
    IF jsonb_typeof(v_row.draft->'budget_usd') IS DISTINCT FROM 'number' THEN
      RAISE EXCEPTION 'Campaign budget must be a positive USD amount' USING ERRCODE = '22023';
    END IF;
    v_budget := (v_row.draft->>'budget_usd')::numeric;
    SELECT minimum_campaign_budget_usd INTO STRICT v_minimum
    FROM public.platform_settings WHERE id = 1 FOR SHARE;
    IF v_budget < v_minimum THEN
      RETURN jsonb_build_object(
        'success', false,
        'error_code', 'minimum_campaign_budget_not_met',
        'minimum_campaign_budget_usd', v_minimum,
        'entered_budget_usd', v_budget
      );
    END IF;
  END IF;
  UPDATE public.telegram_advertiser_wizards
  SET status = 'saved_draft',
      step = CASE WHEN campaign_type IN ('channel', 'group') THEN 'verify_admin' ELSE step END,
      draft = CASE WHEN campaign_type IN ('channel', 'group')
        THEN draft - 'admin_verification' ELSE draft END,
      version = version + 1,
      expires_at = now() + interval '90 days',
      updated_at = now()
  WHERE id = v_row.id
  RETURNING * INTO v_row;
  RETURN jsonb_build_object(
    'success', true, 'wizard_id', v_row.id, 'status', v_row.status,
    'step', v_row.step, 'version', v_row.version
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.submit_telegram_advertiser_wizard(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_wizard_id uuid,
  p_verified_chat_id text,
  p_verified_destination_url text,
  p_bot_username text,
  p_affiliate_tracking_status text
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  w public.telegram_advertiser_wizards%ROWTYPE;
  a public.advertisers%ROWTYPE;
  s public.platform_settings%ROWTYPE;
  v_result jsonb;
  v_task_id uuid;
  v_countries text[];
  v_devices text[];
  v_expires_at timestamptz;
  v_retention_required boolean;
  v_retention_hours integer;
  v_budget numeric(20,8);
  v_daily_budget numeric(20,8);
  v_raw_cpc numeric;
  v_cpc numeric(12,5);
  v_minimum_cpc numeric(12,5);
  v_platform_charge numeric(12,5);
  v_geo numeric(12,5);
  v_participants integer;
  v_campaign_type text;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required';
  END IF;
  SELECT * INTO w FROM public.telegram_advertiser_wizards
  WHERE id = p_wizard_id AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Advertiser wizard not found'; END IF;
  IF w.status = 'submitted' THEN
    SELECT status INTO v_campaign_type
    FROM public.sponsored_tasks WHERE id = w.campaign_task_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Submitted campaign record is unavailable'; END IF;
    RETURN jsonb_build_object(
      'success', true, 'duplicate', true, 'task_id', w.campaign_task_id,
      'status', v_campaign_type, 'campaign_type', w.campaign_type
    );
  END IF;
  IF w.status <> 'collecting' OR w.expires_at <= now() OR w.step <> 'review' THEN
    RAISE EXCEPTION 'Advertiser wizard is not ready to submit';
  END IF;
  SELECT * INTO a FROM public.advertisers
  WHERE user_id = p_profile_id AND status = 'active' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Active advertiser account not found'; END IF;
  SELECT * INTO s FROM public.platform_settings WHERE id = 1;
  IF NOT FOUND THEN RAISE EXCEPTION 'Campaign pricing settings are unavailable'; END IF;

  v_campaign_type := w.campaign_type;
  v_budget := (w.draft->>'budget_usd')::numeric;
  v_daily_budget := NULLIF(w.draft->>'daily_budget_usd', '')::numeric;
  v_raw_cpc := (w.draft->>'cpc_usd')::numeric;
  v_countries := ARRAY(SELECT jsonb_array_elements_text(COALESCE(w.draft->'countries', '[]'::jsonb)));
  v_devices := ARRAY(SELECT jsonb_array_elements_text(COALESCE(w.draft->'devices', '[]'::jsonb)));
  v_expires_at := NULLIF(w.draft->>'expires_at', '')::timestamptz;
  v_minimum_cpc := CASE WHEN v_campaign_type = 'bot'
    THEN s.telegram_bot_minimum_cpc_usd ELSE s.telegram_chat_minimum_cpc_usd END;
  v_platform_charge := CASE WHEN v_campaign_type = 'bot'
    THEN s.telegram_bot_platform_charge_usd ELSE s.telegram_chat_platform_charge_usd END;
  IF v_budget IS NULL OR v_budget <= 0 THEN
    RAISE EXCEPTION 'Campaign budget must be a positive USD amount';
  END IF;
  IF v_campaign_type IN ('channel', 'group')
     AND v_budget < s.minimum_campaign_budget_usd THEN
    RETURN jsonb_build_object(
      'success', false,
      'error_code', 'minimum_campaign_budget_not_met',
      'minimum_campaign_budget_usd', s.minimum_campaign_budget_usd,
      'entered_budget_usd', v_budget
    );
  END IF;
  IF v_raw_cpc IS NULL OR v_raw_cpc <> round(v_raw_cpc, 5) THEN
    RAISE EXCEPTION 'Advertiser CPC must have at most five decimal places';
  END IF;
  v_cpc := v_raw_cpc;
  IF v_cpc < GREATEST(0.00500, v_minimum_cpc) THEN
    RAISE EXCEPTION 'Advertiser CPC is below the administrator-configured minimum of $%', v_minimum_cpc;
  END IF;
  IF v_platform_charge < 0 OR v_platform_charge >= v_cpc THEN
    RAISE EXCEPTION 'Platform charge must be less than advertiser CPC';
  END IF;
  IF v_daily_budget IS NOT NULL AND (
       v_daily_budget <= 0 OR round(v_daily_budget, 8) > round(v_budget, 8)
     ) THEN
    RAISE EXCEPTION 'Daily budget must be positive and cannot exceed total budget';
  END IF;
  IF v_budget > s.telegram_channel_max_budget_usd
     OR (v_expires_at IS NOT NULL AND v_expires_at <= now()) THEN
    RAISE EXCEPTION 'Campaign budget or end date is outside current limits';
  END IF;
  v_geo := CASE WHEN cardinality(v_countries) > 0
    THEN s.telegram_channel_geography_surcharge_usd ELSE 0 END;
  v_participants := LEAST(
    floor(v_budget / (v_cpc + v_geo))::integer,
    s.telegram_channel_max_participants
  );
  IF v_participants < s.telegram_channel_min_participants THEN
    RAISE EXCEPTION 'Campaign budget cannot fund the minimum configured participant count';
  END IF;
  IF a.wallet_balance < v_budget THEN
    RETURN jsonb_build_object(
      'success', false,
      'error_code', 'insufficient_advertising_balance',
      'required_campaign_budget_usd', v_budget,
      'available_advertising_balance_usd', a.wallet_balance
    );
  END IF;

  IF v_campaign_type IN ('channel', 'group') THEN
    IF p_verified_chat_id IS NULL OR p_verified_destination_url IS NULL
       OR w.draft->'admin_verification'->>'wizard_id' <> w.id::text
       OR (w.draft->'admin_verification'->>'wizard_version')::integer <> w.version
       OR w.draft->'admin_verification'->>'chat_id' <> p_verified_chat_id
       OR w.draft->'admin_verification'->>'destination_url' <> p_verified_destination_url THEN
      RAISE EXCEPTION 'Verified chat identity does not match the current campaign review';
    END IF;
    v_retention_required := COALESCE((w.draft->>'retention_required')::boolean, true);
    IF v_retention_required THEN
      v_retention_hours := (w.draft->>'retention_hours')::integer;
    ELSE
      v_retention_hours := s.telegram_channel_min_retention_hours;
    END IF;
    IF v_retention_required AND v_retention_hours NOT BETWEEN
         s.telegram_channel_min_retention_hours AND s.telegram_channel_max_retention_hours THEN
      RAISE EXCEPTION 'Retention period is outside administrator-configured limits';
    END IF;
    IF v_campaign_type = 'channel' THEN
      v_result := public.create_telegram_channel_campaign_priced(
        p_profile_id, w.draft->>'title', w.draft->>'description',
        p_verified_destination_url, p_verified_chat_id, w.draft->>'instructions',
        v_retention_hours, v_retention_required, v_budget, v_cpc, v_daily_budget,
        v_countries, v_devices, v_expires_at
      );
    ELSE
      v_result := public.create_telegram_group_campaign_priced(
        p_profile_id, w.draft->>'title', w.draft->>'description',
        p_verified_destination_url, p_verified_chat_id, w.draft->>'instructions',
        v_retention_hours, v_retention_required, v_budget, v_cpc, v_daily_budget,
        v_countries, v_devices, v_expires_at
      );
    END IF;
  ELSIF v_campaign_type = 'bot' THEN
    IF p_verified_destination_url IS NULL OR p_bot_username IS NULL THEN
      RAISE EXCEPTION 'Verified Telegram Bot identity and destination are required';
    END IF;
    v_result := public.create_telegram_bot_campaign_priced(
      p_profile_id, (w.draft->>'integration_id')::uuid,
      w.draft->>'title', w.draft->>'description', p_verified_destination_url,
      p_bot_username, w.draft->>'instructions', w.draft->>'objective',
      w.draft->>'action_description', p_affiliate_tracking_status,
      v_budget, v_cpc, v_daily_budget, v_countries, v_devices, v_expires_at
    );
  ELSE
    RAISE EXCEPTION 'Unsupported advertiser campaign type';
  END IF;
  IF COALESCE((v_result->>'success')::boolean, false) IS NOT TRUE THEN
    RETURN v_result;
  END IF;
  v_task_id := NULLIF(v_result->>'task_id', '')::uuid;
  IF v_task_id IS NULL THEN RAISE EXCEPTION 'Campaign creation returned no task ID'; END IF;

  PERFORM set_config('app.telegram_channel_campaign_rpc', 'on', true);
  UPDATE public.telegram_channel_campaigns
  SET advertiser_cpc_usd = v_cpc, daily_budget_usd = v_daily_budget,
      retention_required = COALESCE(v_retention_required, true), updated_at = now()
  WHERE task_id = v_task_id AND advertiser_id = a.id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Created campaign pricing could not be saved'; END IF;
  UPDATE public.telegram_advertiser_wizards
  SET status = 'submitted', campaign_task_id = v_task_id, updated_at = now()
  WHERE id = w.id;
  RETURN v_result || jsonb_build_object(
    'campaign_type', w.campaign_type,
    'advertiser_cpc_usd', v_cpc,
    'daily_budget_usd', v_daily_budget,
    'retention_required', CASE WHEN w.campaign_type IN ('channel', 'group')
      THEN v_retention_required ELSE NULL END
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.approve_telegram_channel_campaign(
  p_task_id uuid,
  p_admin_user_id uuid,
  p_verified_chat_id text,
  p_bot_status text
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  t public.sponsored_tasks%ROWTYPE;
  c public.telegram_channel_campaigns%ROWTYPE;
  a public.advertisers%ROWTYPE;
  s public.platform_settings%ROWTYPE;
  v_advertiser_cpc numeric(12,5);
  v_platform_charge numeric(12,5);
  v_reward_usd numeric(12,5);
  v_geo numeric(12,5);
  v_targeted_cost numeric(12,5);
  v_users integer;
  v_reward_fcx numeric(20,4);
  v_snapshot jsonb;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR NOT EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = p_admin_user_id) THEN
    RAISE EXCEPTION 'Authorized administrator and service authentication required';
  END IF;
  IF p_bot_status NOT IN ('administrator', 'creator') THEN
    RAISE EXCEPTION 'The FaucetX verification bot must be a chat administrator';
  END IF;
  SELECT * INTO t FROM public.sponsored_tasks WHERE id = p_task_id FOR UPDATE;
  SELECT * INTO c FROM public.telegram_channel_campaigns WHERE task_id = p_task_id FOR UPDATE;
  IF NOT FOUND OR c.campaign_type NOT IN ('channel', 'group')
     OR t.task_config->'channel_campaign'->>'version' <> '1' THEN
    RAISE EXCEPTION 'Telegram Chat campaign not found';
  END IF;
  IF t.status <> 'pending_approval' OR c.pricing_snapshot IS NOT NULL
     OR c.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION 'Campaign is not awaiting approval';
  END IF;
  IF c.channel_chat_id <> p_verified_chat_id THEN
    RAISE EXCEPTION 'Verified Telegram chat does not match the campaign';
  END IF;
  SELECT * INTO a FROM public.advertisers WHERE id = c.advertiser_id FOR UPDATE;
  SELECT * INTO s FROM public.platform_settings WHERE id = 1;
  IF a.status <> 'active' OR s.exchange_rate_fcx_usd <= 0 THEN
    RAISE EXCEPTION 'Advertiser or pricing configuration is unavailable';
  END IF;
  IF c.budget_usd > s.telegram_channel_max_budget_usd
     OR (c.retention_required AND c.retention_hours NOT BETWEEN
         s.telegram_channel_min_retention_hours AND s.telegram_channel_max_retention_hours) THEN
    RAISE EXCEPTION 'Campaign is outside current administrator-configured limits';
  END IF;
  v_platform_charge := CASE WHEN c.advertiser_cpc_usd IS NULL
    THEN s.telegram_channel_base_commission_usd ELSE s.telegram_chat_platform_charge_usd END;
  v_advertiser_cpc := COALESCE(c.advertiser_cpc_usd, s.telegram_channel_global_cpc_usd);
  IF c.advertiser_cpc_usd IS NOT NULL AND (
       v_advertiser_cpc < GREATEST(0.00500, s.telegram_chat_minimum_cpc_usd)
       OR v_advertiser_cpc <> round(v_advertiser_cpc, 5)
     ) THEN
    RAISE EXCEPTION 'Advertiser CPC is below the administrator-configured minimum';
  END IF;
  IF v_platform_charge < 0 OR v_platform_charge >= v_advertiser_cpc THEN
    RAISE EXCEPTION 'Platform charge must be less than advertiser CPC';
  END IF;
  v_reward_usd := v_advertiser_cpc - v_platform_charge;
  v_geo := CASE WHEN COALESCE(cardinality(t.country_targeting), 0) > 0
    THEN s.telegram_channel_geography_surcharge_usd ELSE 0 END;
  v_targeted_cost := v_advertiser_cpc + v_geo;
  v_users := LEAST(
    floor(c.budget_usd / v_targeted_cost)::integer,
    s.telegram_channel_max_participants
  );
  IF v_users < s.telegram_channel_min_participants THEN
    RAISE EXCEPTION 'Campaign budget no longer funds the minimum configured participant count';
  END IF;
  IF a.wallet_balance < c.budget_usd THEN
    RAISE EXCEPTION 'Advertising Balance is insufficient to reserve the campaign budget';
  END IF;
  v_reward_fcx := round(v_reward_usd / s.exchange_rate_fcx_usd, 4);
  IF v_reward_fcx <= 0 THEN RAISE EXCEPTION 'Participant reward converts to zero FCX'; END IF;
  v_snapshot := jsonb_build_object(
    'currency', 'USD', 'advertiser_cpc_usd', v_advertiser_cpc,
    'user_reward_usd', v_reward_usd, 'participant_reward_usd', v_reward_usd,
    'platform_charge_usd', v_platform_charge, 'base_commission_usd', v_platform_charge,
    'geography_surcharge_usd', v_geo, 'targeted_cpc_usd', v_targeted_cost,
    'exchange_rate_fcx_usd', s.exchange_rate_fcx_usd, 'reward_fcx', v_reward_fcx,
    'max_participants', v_users, 'budget_usd', c.budget_usd,
    'daily_budget_usd', c.daily_budget_usd, 'approved_at', now(),
    'campaign_type', c.campaign_type
  );
  UPDATE public.advertisers
  SET wallet_balance = wallet_balance - c.budget_usd, updated_at = now()
  WHERE id = a.id AND wallet_balance >= c.budget_usd;
  IF NOT FOUND THEN RAISE EXCEPTION 'Unable to reserve Advertising Balance'; END IF;
  UPDATE public.telegram_channel_campaigns
  SET pricing_snapshot = v_snapshot, live_pricing = v_snapshot,
      advertiser_cpc_usd = v_advertiser_cpc,
      reserved_budget_usd = c.budget_usd, bot_access_verified_at = now(), updated_at = now()
  WHERE task_id = p_task_id;
  INSERT INTO public.telegram_channel_campaign_ledger(task_id, entry_type, amount_usd, metadata)
  VALUES (p_task_id, 'reservation', c.budget_usd, v_snapshot);
  PERFORM set_config('app.telegram_channel_campaign_rpc', 'on', true);
  UPDATE public.sponsored_tasks
  SET reward_amount = v_reward_fcx, max_participants = 2147483647,
      target_count = 2147483647, budget = 1000000000000000,
      status = 'active', starts_at = now(),
      task_config = jsonb_set(
        jsonb_set(task_config, '{channel_campaign,pricing_snapshot}', v_snapshot, true),
        '{targeting,user_limit}', to_jsonb(2147483647), true
      )
  WHERE id = p_task_id;
  RETURN jsonb_build_object('success', true, 'status', 'active', 'pricing_snapshot', v_snapshot);
END;
$$;

REVOKE ALL ON FUNCTION private.create_telegram_campaign_priced(text, uuid, text, text, text, text, text, integer, boolean, numeric, numeric, numeric, text[], text[], timestamptz) FROM PUBLIC, anon, authenticated;

ALTER TABLE public.telegram_channel_campaigns
  ADD COLUMN IF NOT EXISTS submission_request_id uuid;

CREATE UNIQUE INDEX IF NOT EXISTS telegram_channel_campaigns_submission_request_id_uidx
  ON public.telegram_channel_campaigns (submission_request_id)
  WHERE submission_request_id IS NOT NULL;

CREATE OR REPLACE FUNCTION public.submit_telegram_campaign_idempotent(
  p_request_id uuid,
  p_campaign_type text,
  p_advertiser_user_id uuid,
  p_title text,
  p_description text,
  p_destination_url text,
  p_chat_id text,
  p_instructions text,
  p_retention_hours integer,
  p_retention_required boolean,
  p_budget_usd numeric,
  p_advertiser_cpc_usd numeric,
  p_daily_budget_usd numeric,
  p_country_targeting text[],
  p_device_targeting text[],
  p_expires_at timestamptz
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  v_campaign public.telegram_channel_campaigns%ROWTYPE;
  v_owner_user_id uuid;
  v_status text;
  v_result jsonb;
  v_task_id uuid;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required' USING ERRCODE = '42501';
  END IF;
  IF p_request_id IS NULL OR p_advertiser_user_id IS NULL
     OR p_campaign_type IS NULL OR p_campaign_type NOT IN ('channel', 'group') THEN
    RAISE EXCEPTION 'A request ID, advertiser, and supported campaign type are required'
      USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(pg_catalog.hashtextextended(p_request_id::text, 0));

  SELECT * INTO v_campaign
  FROM public.telegram_channel_campaigns
  WHERE submission_request_id = p_request_id
  FOR UPDATE;
  IF FOUND THEN
    SELECT user_id INTO v_owner_user_id
    FROM public.advertisers
    WHERE id = v_campaign.advertiser_id;
    IF v_owner_user_id IS DISTINCT FROM p_advertiser_user_id
       OR v_campaign.campaign_type <> p_campaign_type THEN
      RETURN jsonb_build_object('success', false, 'error_code', 'idempotency_key_reused');
    END IF;
    SELECT status INTO v_status
    FROM public.sponsored_tasks
    WHERE id = v_campaign.task_id;
    RETURN jsonb_build_object(
      'success', true, 'task_id', v_campaign.task_id,
      'status', v_status, 'duplicate', true
    );
  END IF;

  v_result := private.create_telegram_campaign_priced(
    p_campaign_type, p_advertiser_user_id, p_title, p_description,
    p_destination_url, p_chat_id, p_instructions, p_retention_hours,
    p_retention_required, p_budget_usd, p_advertiser_cpc_usd,
    p_daily_budget_usd, p_country_targeting, p_device_targeting, p_expires_at
  );
  IF v_result->>'success' = 'true' THEN
    v_task_id := NULLIF(v_result->>'task_id', '')::uuid;
    IF v_task_id IS NULL THEN
      RAISE EXCEPTION 'Campaign creation returned no task ID';
    END IF;
    UPDATE public.telegram_channel_campaigns
    SET submission_request_id = p_request_id
    WHERE task_id = v_task_id
      AND advertiser_id = (
        SELECT id FROM public.advertisers WHERE user_id = p_advertiser_user_id
      )
      AND campaign_type = p_campaign_type;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Unable to associate the campaign with its submission request';
    END IF;
  END IF;
  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.submit_telegram_campaign_idempotent(uuid, text, uuid, text, text, text, text, text, integer, boolean, numeric, numeric, numeric, text[], text[], timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.submit_telegram_campaign_idempotent(uuid, text, uuid, text, text, text, text, text, integer, boolean, numeric, numeric, numeric, text[], text[], timestamptz) TO service_role;

REVOKE ALL ON FUNCTION public.save_telegram_advertiser_wizard(uuid, bigint, uuid, integer, text, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.save_telegram_advertiser_wizard_as_draft(uuid, bigint, uuid, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.submit_telegram_advertiser_wizard(uuid, bigint, uuid, text, text, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.approve_telegram_channel_campaign(uuid, uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.save_telegram_advertiser_wizard(uuid, bigint, uuid, integer, text, jsonb) TO service_role;
GRANT EXECUTE ON FUNCTION public.save_telegram_advertiser_wizard_as_draft(uuid, bigint, uuid, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.submit_telegram_advertiser_wizard(uuid, bigint, uuid, text, text, text, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.approve_telegram_channel_campaign(uuid, uuid, text, text) TO service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;
