ALTER TABLE public.telegram_channel_campaigns
  ALTER COLUMN channel_chat_id DROP NOT NULL,
  ADD COLUMN IF NOT EXISTS verification_method text,
  ADD COLUMN IF NOT EXISTS bot_telegram_id bigint;

UPDATE public.telegram_channel_campaigns
SET verification_method = CASE
  WHEN campaign_type = 'bot' THEN 'integration_callback'
  ELSE verification_method
END
WHERE verification_method IS NULL;

UPDATE public.telegram_advertiser_wizards
SET step = CASE
      WHEN NULLIF(draft->>'title', '') IS NULL THEN 'title'
      WHEN NULLIF(draft->>'description', '') IS NULL THEN 'description'
      WHEN NULLIF(draft->>'destination_url', '') IS NULL THEN 'destination_url'
      WHEN NULLIF(draft->>'instructions', '') IS NULL THEN 'instructions'
      WHEN draft->>'objective' IS DISTINCT FROM 'start_bot' THEN 'objective'
      ELSE 'budget_usd'
    END,
    draft = draft - 'integration_id' - 'integration_username'
      - 'affiliate_tracking_status' - 'action_description',
    version = version + 1,
    updated_at = now()
WHERE campaign_type = 'bot'
  AND status IN ('collecting', 'saved_draft');

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.telegram_channel_campaigns'::regclass
      AND conname = 'telegram_bot_campaign_verification_method_check'
  ) THEN
    ALTER TABLE public.telegram_channel_campaigns
      ADD CONSTRAINT telegram_bot_campaign_verification_method_check
      CHECK (
        (campaign_type = 'bot' AND verification_method IN ('integration_callback', 'forwarded_message'))
        OR (campaign_type <> 'bot' AND verification_method IS NULL)
      );
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.telegram_channel_campaigns'::regclass
      AND conname = 'telegram_bot_campaign_forwarded_identity_check'
  ) THEN
    ALTER TABLE public.telegram_channel_campaigns
      ADD CONSTRAINT telegram_bot_campaign_forwarded_identity_check
      CHECK (
        verification_method <> 'forwarded_message'
        OR (
          bot_integration_id IS NULL
          AND channel_chat_id IS NULL
          AND bot_telegram_id IS NULL
          AND bot_objective = 'start_bot'
        )
      );
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.telegram_channel_campaigns'::regclass
      AND conname = 'telegram_bot_campaign_bot_id_check'
  ) THEN
    ALTER TABLE public.telegram_channel_campaigns
      ADD CONSTRAINT telegram_bot_campaign_bot_id_check
      CHECK (bot_telegram_id IS NULL OR bot_telegram_id > 0);
  END IF;
END;
$$;

ALTER TABLE private.telegram_bot_campaign_sessions
  ALTER COLUMN integration_id DROP NOT NULL,
  ALTER COLUMN referral_token_hash DROP NOT NULL,
  ALTER COLUMN referral_token_ciphertext DROP NOT NULL,
  ALTER COLUMN referral_token_nonce DROP NOT NULL,
  ALTER COLUMN verification_code_hash DROP NOT NULL,
  ALTER COLUMN verification_code_ciphertext DROP NOT NULL,
  ALTER COLUMN verification_code_nonce DROP NOT NULL,
  ADD COLUMN IF NOT EXISTS forwarded_message_verified boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS forwarded_update_id bigint,
  ADD COLUMN IF NOT EXISTS forwarded_message_id bigint,
  ADD COLUMN IF NOT EXISTS forwarded_bot_id bigint,
  ADD COLUMN IF NOT EXISTS forwarded_bot_username text,
  ADD COLUMN IF NOT EXISTS forwarded_at timestamptz;

CREATE UNIQUE INDEX IF NOT EXISTS telegram_bot_campaign_forwarded_update_id_key
  ON private.telegram_bot_campaign_sessions(forwarded_update_id)
  WHERE forwarded_update_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS telegram_bot_campaign_forwarded_message_key
  ON private.telegram_bot_campaign_sessions(telegram_user_id, forwarded_message_id)
  WHERE forwarded_message_id IS NOT NULL;

CREATE OR REPLACE FUNCTION private.guard_telegram_bot_identity_pin()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, private
AS $$
BEGIN
  IF OLD.bot_telegram_id IS NOT NULL
     AND NEW.bot_telegram_id IS DISTINCT FROM OLD.bot_telegram_id THEN
    RAISE EXCEPTION 'Pinned Telegram Bot identity cannot be changed';
  END IF;
  IF OLD.bot_telegram_id IS NULL AND NEW.bot_telegram_id IS NOT NULL
     AND current_setting('app.telegram_bot_forward_verification_rpc', true) IS DISTINCT FROM 'on' THEN
    RAISE EXCEPTION 'Telegram Bot identity must be pinned by verified forwarded proof';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS guard_telegram_bot_identity_pin
  ON public.telegram_channel_campaigns;
CREATE TRIGGER guard_telegram_bot_identity_pin
  BEFORE UPDATE OF bot_telegram_id ON public.telegram_channel_campaigns
  FOR EACH ROW EXECUTE FUNCTION private.guard_telegram_bot_identity_pin();

CREATE OR REPLACE FUNCTION public.create_telegram_bot_campaign(
  p_advertiser_user_id uuid,
  p_integration_id uuid,
  p_title text,
  p_description text,
  p_bot_url text,
  p_bot_username text,
  p_instructions text,
  p_objective text,
  p_action_description text,
  p_affiliate_tracking_status text,
  p_budget_usd numeric,
  p_country_targeting text[] DEFAULT ARRAY[]::text[],
  p_device_targeting text[] DEFAULT ARRAY[]::text[],
  p_expires_at timestamptz DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  a public.advertisers%ROWTYPE;
  s public.platform_settings%ROWTYPE;
  v_task_id uuid;
  v_reward_fcx numeric(20,4);
  v_cpc numeric(12,5);
  v_users integer;
  v_countries text[] := COALESCE(p_country_targeting, ARRAY[]::text[]);
  v_devices text[] := COALESCE(p_device_targeting, ARRAY[]::text[]);
  v_url_username text;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required';
  END IF;
  IF p_integration_id IS NOT NULL THEN
    RAISE EXCEPTION 'New Bot campaigns use forwarded-message verification without an integration';
  END IF;
  IF p_objective IS DISTINCT FROM 'start_bot' OR p_action_description IS NOT NULL
     OR p_affiliate_tracking_status IS DISTINCT FROM 'not_configured' THEN
    RAISE EXCEPTION 'New Bot campaigns support only start_bot without integration attribution';
  END IF;
  IF p_title IS NULL OR p_description IS NULL OR p_instructions IS NULL
     OR length(btrim(COALESCE(p_title, ''))) NOT BETWEEN 3 AND 80
     OR length(btrim(COALESCE(p_description, ''))) NOT BETWEEN 10 AND 300
     OR length(btrim(COALESCE(p_instructions, ''))) NOT BETWEEN 3 AND 1000 THEN
    RAISE EXCEPTION 'Campaign title, description, and instructions are required';
  END IF;
  IF p_bot_url IS NULL OR p_bot_username IS NULL
     OR p_bot_url !~ '^https://t\.me/[A-Za-z0-9_]{5,32}(\?start=[A-Za-z0-9_-]{1,64})?$'
     OR p_bot_username !~ '^[A-Za-z0-9_]{5,32}$' THEN
    RAISE EXCEPTION 'Telegram Bot URL or username is invalid';
  END IF;
  v_url_username := substring(p_bot_url from '^https://t\.me/([A-Za-z0-9_]{5,32})');
  IF lower(v_url_username) <> lower(p_bot_username) THEN
    RAISE EXCEPTION 'Telegram Bot URL and username do not match';
  END IF;
  IF EXISTS (SELECT 1 FROM unnest(v_countries) x WHERE x IS NULL OR x !~ '^[A-Z]{2}$')
     OR cardinality(v_countries) > 250
     OR EXISTS (
       SELECT 1 FROM unnest(v_devices) x
       WHERE x IS NULL OR x NOT IN ('mobile', 'desktop', 'tablet')
     )
     OR cardinality(v_devices) > 3 THEN
    RAISE EXCEPTION 'Campaign targeting is invalid';
  END IF;
  IF p_expires_at IS NOT NULL AND p_expires_at <= now() THEN
    RAISE EXCEPTION 'Campaign end date must be in the future';
  END IF;
  SELECT * INTO a FROM public.advertisers
  WHERE user_id = p_advertiser_user_id AND status = 'active' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Active advertiser account not found'; END IF;
  SELECT * INTO s FROM public.platform_settings WHERE id = 1;
  IF NOT FOUND OR s.exchange_rate_fcx_usd <= 0 THEN
    RAISE EXCEPTION 'Campaign pricing or FCX conversion settings are unavailable';
  END IF;
  IF p_budget_usd IS NULL OR p_budget_usd NOT BETWEEN
    s.telegram_channel_min_budget_usd AND s.telegram_channel_max_budget_usd THEN
    RAISE EXCEPTION 'Campaign budget is outside administrator-configured limits';
  END IF;
  v_cpc := s.telegram_channel_global_cpc_usd
    + CASE WHEN cardinality(v_countries) > 0
      THEN s.telegram_channel_geography_surcharge_usd ELSE 0 END;
  v_users := LEAST(
    floor(p_budget_usd / v_cpc)::integer,
    s.telegram_channel_max_participants
  );
  IF v_users < s.telegram_channel_min_participants THEN
    RAISE EXCEPTION 'Budget cannot fund the minimum configured participant count';
  END IF;
  v_reward_fcx := round(s.telegram_channel_user_reward_usd / s.exchange_rate_fcx_usd, 4);
  IF v_reward_fcx <= 0 OR a.wallet_balance < p_budget_usd THEN
    RAISE EXCEPTION 'Reward conversion or advertiser balance is insufficient';
  END IF;

  PERFORM set_config('app.telegram_channel_campaign_rpc', 'on', true);
  INSERT INTO public.sponsored_tasks (
    advertiser_id, title, description, category, url, reward_amount, task_type,
    target_count, completed_count, budget, spent, status, verification_method,
    instructions, starts_at, expires_at, max_participants, country_targeting,
    device_targeting, task_config
  ) VALUES (
    a.id, btrim(p_title), btrim(p_description), 'telegram_join',
    format('https://t.me/%s', p_bot_username), v_reward_fcx, 'join',
    v_users, 0, v_reward_fcx * v_users, 0, 'pending_approval', 'automatic',
    btrim(p_instructions), now(), p_expires_at, v_users,
    NULLIF(v_countries, ARRAY[]::text[]), NULLIF(v_devices, ARRAY[]::text[]),
    jsonb_build_object(
      'version', 1,
      'experience', 'watch_earn',
      'platform', 'telegram',
      'subcategory', 'Bot interaction',
      'channel_campaign', jsonb_build_object('version', 1, 'campaign_type', 'bot'),
      'telegram_bot_campaign', jsonb_build_object(
        'version', 1, 'bot_username', p_bot_username, 'objective', 'start_bot'
      ),
      'reward', jsonb_build_object(
        'bonus_amount', 0, 'daily_user_limit', null, 'allow_repeats', false, 'max_repeats', 1
      ),
      'targeting', jsonb_build_object(
        'countries', to_jsonb(v_countries), 'devices', to_jsonb(v_devices),
        'audience', 'all', 'user_limit', v_users
      ),
      'verification', jsonb_build_object(
        'method', 'forwarded_message',
        'telegram_bot_forwarded_message_required', true
      )
    )
  ) RETURNING id INTO v_task_id;

  INSERT INTO public.telegram_channel_campaigns (
    task_id, advertiser_id, channel_url, channel_chat_id, budget_usd,
    retention_hours, campaign_type, bot_integration_id, bot_username,
    bot_objective, bot_action_description, affiliate_tracking_status,
    bot_affiliate_reference, verification_method, bot_telegram_id
  ) VALUES (
    v_task_id, a.id, btrim(p_bot_url), NULL, p_budget_usd,
    1, 'bot', NULL, p_bot_username, 'start_bot', NULL, 'not_configured',
    NULL, 'forwarded_message', NULL
  );
  RETURN jsonb_build_object(
    'success', true, 'task_id', v_task_id, 'status', 'pending_approval',
    'campaign_type', 'bot', 'verification_method', 'forwarded_message',
    'cpc_usd', v_cpc, 'user_reward_usd', s.telegram_channel_user_reward_usd,
    'max_participants', v_users, 'budget_usd', p_budget_usd,
    'reward_fcx', v_reward_fcx
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_telegram_bot_campaign(uuid, uuid, text, text, text, text, text, text, text, text, numeric, text[], text[], timestamptz)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.approve_telegram_bot_campaign(
  p_task_id uuid,
  p_admin_user_id uuid,
  p_integration_id uuid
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
  i public.telegram_bot_integrations%ROWTYPE;
  v_cpc numeric(12,5);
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
  SELECT * INTO t FROM public.sponsored_tasks WHERE id = p_task_id FOR UPDATE;
  SELECT * INTO c FROM public.telegram_channel_campaigns WHERE task_id = p_task_id FOR UPDATE;
  IF NOT FOUND OR c.campaign_type <> 'bot' OR t.status <> 'pending_approval'
     OR c.pricing_snapshot IS NOT NULL OR c.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION 'Telegram Bot campaign is not awaiting approval';
  END IF;
  IF c.verification_method = 'forwarded_message' THEN
    IF p_integration_id IS NOT NULL OR c.bot_integration_id IS NOT NULL
       OR c.bot_telegram_id IS NOT NULL OR c.channel_chat_id IS NOT NULL
       OR c.bot_objective <> 'start_bot'
       OR c.bot_username IS NULL
       OR c.bot_username !~ '^[A-Za-z0-9_]{5,32}$'
       OR lower(substring(c.channel_url from '^https://t\.me/([A-Za-z0-9_]{5,32})'))
          IS DISTINCT FROM lower(c.bot_username) THEN
      RAISE EXCEPTION 'Forwarded-message Bot campaign identity is invalid';
    END IF;
  ELSIF c.verification_method = 'integration_callback' THEN
    IF c.bot_integration_id IS DISTINCT FROM p_integration_id THEN
      RAISE EXCEPTION 'Campaign bot integration does not match';
    END IF;
    SELECT * INTO i FROM public.telegram_bot_integrations
    WHERE id = c.bot_integration_id AND advertiser_id = c.advertiser_id
      AND status = 'active' AND identity_verified_at IS NOT NULL
      AND last_tested_at IS NOT NULL
    FOR SHARE;
    IF NOT FOUND OR i.bot_id::text <> c.channel_chat_id
       OR lower(i.bot_username) <> lower(c.bot_username) THEN
      RAISE EXCEPTION 'Advertiser bot integration is not active or verified';
    END IF;
  ELSE
    RAISE EXCEPTION 'Bot campaign verification method is unsupported';
  END IF;

  SELECT * INTO a FROM public.advertisers WHERE id = c.advertiser_id FOR UPDATE;
  SELECT * INTO s FROM public.platform_settings WHERE id = 1;
  IF a.status <> 'active' OR s.exchange_rate_fcx_usd <= 0 THEN
    RAISE EXCEPTION 'Advertiser or pricing configuration is unavailable';
  END IF;
  IF c.budget_usd NOT BETWEEN s.telegram_channel_min_budget_usd
     AND s.telegram_channel_max_budget_usd THEN
    RAISE EXCEPTION 'Campaign is outside current administrator-configured limits';
  END IF;
  v_platform_charge := CASE WHEN c.advertiser_cpc_usd IS NULL
    THEN s.telegram_channel_base_commission_usd ELSE s.telegram_bot_platform_charge_usd END;
  v_cpc := COALESCE(c.advertiser_cpc_usd, s.telegram_channel_global_cpc_usd);
  IF c.advertiser_cpc_usd IS NOT NULL AND (
       v_cpc < GREATEST(0.00500, s.telegram_bot_minimum_cpc_usd)
       OR v_cpc <> round(v_cpc, 5)
     ) THEN
    RAISE EXCEPTION 'Advertiser CPC is below the administrator-configured minimum';
  END IF;
  IF v_platform_charge < 0 OR v_platform_charge >= v_cpc THEN
    RAISE EXCEPTION 'Platform charge must be less than advertiser CPC';
  END IF;
  v_reward_usd := v_cpc - v_platform_charge;
  v_geo := CASE WHEN COALESCE(cardinality(t.country_targeting), 0) > 0
    THEN s.telegram_channel_geography_surcharge_usd ELSE 0 END;
  v_targeted_cost := v_cpc + v_geo;
  v_users := LEAST(
    floor(c.budget_usd / v_targeted_cost)::integer,
    s.telegram_channel_max_participants
  );
  IF v_users < s.telegram_channel_min_participants OR a.wallet_balance < c.budget_usd THEN
    RAISE EXCEPTION 'Campaign budget or Advertising Balance is insufficient';
  END IF;
  IF c.daily_budget_usd IS NOT NULL AND c.daily_budget_usd < v_targeted_cost THEN
    RAISE EXCEPTION 'Daily budget cannot fund one verified completion';
  END IF;
  v_reward_fcx := round(v_reward_usd / s.exchange_rate_fcx_usd, 4);
  IF v_reward_fcx <= 0 THEN RAISE EXCEPTION 'Participant reward converts to zero FCX'; END IF;
  v_snapshot := jsonb_build_object(
    'currency', 'USD', 'advertiser_cpc_usd', v_cpc,
    'user_reward_usd', v_reward_usd, 'participant_reward_usd', v_reward_usd,
    'platform_charge_usd', v_platform_charge, 'base_commission_usd', v_platform_charge,
    'geography_surcharge_usd', v_geo, 'targeted_cpc_usd', v_targeted_cost,
    'exchange_rate_fcx_usd', s.exchange_rate_fcx_usd, 'reward_fcx', v_reward_fcx,
    'max_participants', v_users, 'budget_usd', c.budget_usd,
    'daily_budget_usd', c.daily_budget_usd, 'approved_at', now(), 'campaign_type', 'bot'
  );
  UPDATE public.advertisers
  SET wallet_balance = wallet_balance - c.budget_usd, updated_at = now()
  WHERE id = a.id AND wallet_balance >= c.budget_usd;
  IF NOT FOUND THEN RAISE EXCEPTION 'Unable to reserve Advertising Balance'; END IF;
  UPDATE public.telegram_channel_campaigns
  SET pricing_snapshot = v_snapshot, live_pricing = v_snapshot,
      advertiser_cpc_usd = v_cpc, reserved_budget_usd = c.budget_usd,
      bot_access_verified_at = CASE
        WHEN c.verification_method = 'integration_callback' THEN now()
        ELSE bot_access_verified_at
      END,
      updated_at = now()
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
  RETURN jsonb_build_object(
    'success', true, 'status', 'active', 'pricing_snapshot', v_snapshot,
    'verification_method', c.verification_method
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.create_admin_sponsored_telegram_bot_campaign(
  p_admin_user_id uuid,
  p_integration_id uuid,
  p_title text,
  p_description text,
  p_bot_url text,
  p_bot_username text,
  p_instructions text,
  p_objective text,
  p_action_description text,
  p_affiliate_tracking_status text,
  p_budget_usd numeric,
  p_country_targeting text[] DEFAULT ARRAY[]::text[],
  p_device_targeting text[] DEFAULT ARRAY[]::text[],
  p_expires_at timestamptz DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  a public.advertisers%ROWTYPE;
  s public.platform_settings%ROWTYPE;
  f private.telegram_campaign_sponsor_fund%ROWTYPE;
  v_task_id uuid;
  v_reward_fcx numeric(20,4);
  v_cpc numeric(12,5);
  v_users integer;
  v_countries text[] := COALESCE(p_country_targeting, ARRAY[]::text[]);
  v_devices text[] := COALESCE(p_device_targeting, ARRAY[]::text[]);
  v_url_username text;
BEGIN
  IF COALESCE(auth.role(), '') <> 'service_role'
     OR NOT EXISTS (
       SELECT 1 FROM public.admin_users
       WHERE user_id = p_admin_user_id AND role = 'super_admin'
     ) THEN
    RAISE EXCEPTION 'Super administrator and service authentication required';
  END IF;
  IF p_integration_id IS NOT NULL OR p_objective IS DISTINCT FROM 'start_bot'
     OR p_action_description IS NOT NULL
     OR p_affiliate_tracking_status IS DISTINCT FROM 'not_configured' THEN
    RAISE EXCEPTION 'New sponsored Bot campaigns use forwarded-message verification';
  END IF;
  IF p_title IS NULL OR p_description IS NULL OR p_instructions IS NULL
     OR length(btrim(p_title)) NOT BETWEEN 3 AND 80
     OR length(btrim(p_description)) NOT BETWEEN 10 AND 300
     OR length(btrim(p_instructions)) NOT BETWEEN 3 AND 1000 THEN
    RAISE EXCEPTION 'Campaign title, description, and instructions are required';
  END IF;
  IF p_bot_url IS NULL OR p_bot_username IS NULL
     OR p_bot_url !~ '^https://t\.me/[A-Za-z0-9_]{5,32}(\?start=[A-Za-z0-9_-]{1,64})?$'
     OR p_bot_username !~ '^[A-Za-z0-9_]{5,32}$' THEN
    RAISE EXCEPTION 'Telegram Bot URL or username is invalid';
  END IF;
  v_url_username := substring(p_bot_url from '^https://t\.me/([A-Za-z0-9_]{5,32})');
  IF lower(v_url_username) <> lower(p_bot_username) THEN
    RAISE EXCEPTION 'Telegram Bot URL and username do not match';
  END IF;
  IF EXISTS (SELECT 1 FROM unnest(v_countries) x WHERE x IS NULL OR x !~ '^[A-Z]{2}$')
     OR cardinality(v_countries) > 250
     OR EXISTS (
       SELECT 1 FROM unnest(v_devices) x
       WHERE x IS NULL OR x NOT IN ('mobile', 'desktop', 'tablet')
     )
     OR cardinality(v_devices) > 3 THEN
    RAISE EXCEPTION 'Campaign targeting is invalid';
  END IF;
  IF p_expires_at IS NOT NULL AND p_expires_at <= now() THEN
    RAISE EXCEPTION 'Campaign end date must be in the future';
  END IF;
  INSERT INTO public.advertisers(user_id, company_name, status)
  VALUES (p_admin_user_id, 'FaucetX Sponsored', 'active')
  ON CONFLICT (user_id) DO NOTHING;
  SELECT * INTO a FROM public.advertisers
  WHERE user_id = p_admin_user_id AND status = 'active' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Active sponsor campaign owner is unavailable'; END IF;
  SELECT * INTO f FROM private.telegram_campaign_sponsor_fund
  WHERE id = true FOR UPDATE;
  SELECT * INTO s FROM public.platform_settings WHERE id = 1;
  IF p_budget_usd IS NULL OR p_budget_usd NOT BETWEEN
    s.telegram_channel_min_budget_usd AND s.telegram_channel_max_budget_usd
     OR f.available_usd < p_budget_usd THEN
    RAISE EXCEPTION 'Campaign budget is invalid or exceeds the available platform sponsor pool';
  END IF;
  IF s.exchange_rate_fcx_usd <= 0 THEN
    RAISE EXCEPTION 'Campaign pricing or FCX conversion settings are unavailable';
  END IF;
  v_cpc := s.telegram_channel_global_cpc_usd
    + CASE WHEN cardinality(v_countries) > 0
      THEN s.telegram_channel_geography_surcharge_usd ELSE 0 END;
  v_users := LEAST(
    floor(p_budget_usd / v_cpc)::integer,
    s.telegram_channel_max_participants
  );
  IF v_users < s.telegram_channel_min_participants THEN
    RAISE EXCEPTION 'Budget cannot fund the minimum configured participant count';
  END IF;
  v_reward_fcx := round(s.telegram_channel_user_reward_usd / s.exchange_rate_fcx_usd, 4);
  IF v_reward_fcx <= 0 THEN RAISE EXCEPTION 'Configured user reward converts to zero FCX'; END IF;

  INSERT INTO public.sponsored_tasks (
    advertiser_id, title, description, category, url, reward_amount, task_type,
    target_count, completed_count, budget, spent, status, verification_method,
    instructions, starts_at, expires_at, max_participants, country_targeting,
    device_targeting, task_config
  ) VALUES (
    a.id, btrim(p_title), btrim(p_description), 'telegram_join',
    format('https://t.me/%s', p_bot_username), v_reward_fcx, 'join',
    v_users, 0, v_reward_fcx * v_users, 0, 'pending_approval', 'automatic',
    btrim(p_instructions), now(), p_expires_at, v_users,
    NULLIF(v_countries, ARRAY[]::text[]), NULLIF(v_devices, ARRAY[]::text[]),
    jsonb_build_object(
      'version', 1, 'experience', 'watch_earn', 'platform', 'telegram',
      'subcategory', 'Bot interaction',
      'channel_campaign', jsonb_build_object('version', 1, 'campaign_type', 'bot'),
      'telegram_bot_campaign', jsonb_build_object(
        'version', 1, 'bot_username', p_bot_username, 'objective', 'start_bot'
      ),
      'reward', jsonb_build_object(
        'bonus_amount', 0, 'daily_user_limit', null, 'allow_repeats', false, 'max_repeats', 1
      ),
      'targeting', jsonb_build_object(
        'countries', to_jsonb(v_countries), 'devices', to_jsonb(v_devices),
        'audience', 'all', 'user_limit', v_users
      ),
      'verification', jsonb_build_object(
        'method', 'forwarded_message',
        'telegram_bot_forwarded_message_required', true
      )
    )
  ) RETURNING id INTO v_task_id;
  INSERT INTO public.telegram_channel_campaigns (
    task_id, advertiser_id, channel_url, channel_chat_id, budget_usd,
    retention_hours, campaign_type, bot_integration_id, bot_username,
    bot_objective, bot_action_description, affiliate_tracking_status,
    bot_affiliate_reference, verification_method, bot_telegram_id,
    funding_source, created_by_admin_user_id
  ) VALUES (
    v_task_id, a.id, btrim(p_bot_url), NULL, p_budget_usd, 1, 'bot', NULL,
    p_bot_username, 'start_bot', NULL, 'not_configured', NULL,
    'forwarded_message', NULL, 'platform_sponsored', p_admin_user_id
  );
  RETURN jsonb_build_object(
    'success', true, 'task_id', v_task_id, 'status', 'pending_approval',
    'campaign_type', 'bot', 'verification_method', 'forwarded_message',
    'funding_source', 'platform_sponsored', 'cpc_usd', v_cpc,
    'user_reward_usd', s.telegram_channel_user_reward_usd,
    'max_participants', v_users, 'budget_usd', p_budget_usd,
    'reward_fcx', v_reward_fcx
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.approve_admin_sponsored_telegram_bot_campaign(
  p_task_id uuid,
  p_admin_user_id uuid,
  p_integration_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  t public.sponsored_tasks%ROWTYPE;
  c public.telegram_channel_campaigns%ROWTYPE;
  s public.platform_settings%ROWTYPE;
  f private.telegram_campaign_sponsor_fund%ROWTYPE;
  i public.telegram_bot_integrations%ROWTYPE;
  v_cpc numeric(12,5);
  v_users integer;
  v_reward_fcx numeric(20,4);
  v_geo numeric(12,5);
  v_snapshot jsonb;
BEGIN
  IF COALESCE(auth.role(), '') <> 'service_role'
     OR NOT EXISTS (
       SELECT 1 FROM public.admin_users
       WHERE user_id = p_admin_user_id AND role = 'super_admin'
     ) THEN
    RAISE EXCEPTION 'Super administrator and service authentication required';
  END IF;
  SELECT * INTO t FROM public.sponsored_tasks WHERE id = p_task_id FOR UPDATE;
  SELECT * INTO c FROM public.telegram_channel_campaigns WHERE task_id = p_task_id FOR UPDATE;
  IF NOT FOUND OR c.campaign_type <> 'bot' OR c.funding_source <> 'platform_sponsored'
     OR t.status <> 'pending_approval' OR c.pricing_snapshot IS NOT NULL THEN
    RAISE EXCEPTION 'Platform-sponsored Bot campaign is not awaiting approval';
  END IF;
  IF c.verification_method = 'forwarded_message' THEN
    IF p_integration_id IS NOT NULL OR c.bot_integration_id IS NOT NULL
       OR c.bot_telegram_id IS NOT NULL OR c.channel_chat_id IS NOT NULL
       OR c.bot_objective <> 'start_bot'
       OR c.bot_username IS NULL OR c.bot_username !~ '^[A-Za-z0-9_]{5,32}$'
       OR lower(substring(c.channel_url from '^https://t\.me/([A-Za-z0-9_]{5,32})'))
          IS DISTINCT FROM lower(c.bot_username) THEN
      RAISE EXCEPTION 'Forwarded-message Bot campaign identity is invalid';
    END IF;
  ELSIF c.verification_method = 'integration_callback' THEN
    IF c.bot_integration_id IS DISTINCT FROM p_integration_id THEN
      RAISE EXCEPTION 'Campaign bot integration does not match';
    END IF;
    SELECT * INTO i FROM public.telegram_bot_integrations
    WHERE id = c.bot_integration_id AND advertiser_id = c.advertiser_id
      AND status = 'active' AND identity_verified_at IS NOT NULL
      AND last_tested_at IS NOT NULL
    FOR SHARE;
    IF NOT FOUND OR i.bot_id::text <> c.channel_chat_id
       OR lower(i.bot_username) <> lower(c.bot_username) THEN
      RAISE EXCEPTION 'Advertiser bot integration is not active or verified';
    END IF;
  ELSE
    RAISE EXCEPTION 'Bot campaign verification method is unsupported';
  END IF;
  SELECT * INTO s FROM public.platform_settings WHERE id = 1;
  SELECT * INTO f FROM private.telegram_campaign_sponsor_fund WHERE id = true FOR UPDATE;
  IF s.exchange_rate_fcx_usd <= 0 OR c.budget_usd NOT BETWEEN
    s.telegram_channel_min_budget_usd AND s.telegram_channel_max_budget_usd THEN
    RAISE EXCEPTION 'Campaign or pricing configuration is unavailable';
  END IF;
  IF f.available_usd < c.budget_usd THEN
    RAISE EXCEPTION 'Platform sponsor pool has insufficient unreserved funds';
  END IF;
  v_geo := CASE WHEN COALESCE(cardinality(t.country_targeting), 0) > 0
    THEN s.telegram_channel_geography_surcharge_usd ELSE 0 END;
  v_cpc := s.telegram_channel_global_cpc_usd + v_geo;
  v_users := LEAST(
    floor(c.budget_usd / v_cpc)::integer,
    s.telegram_channel_max_participants
  );
  IF v_users < s.telegram_channel_min_participants THEN
    RAISE EXCEPTION 'Budget cannot fund the minimum configured participant count';
  END IF;
  v_reward_fcx := round(s.telegram_channel_user_reward_usd / s.exchange_rate_fcx_usd, 4);
  IF v_reward_fcx <= 0 THEN RAISE EXCEPTION 'Configured user reward converts to zero FCX'; END IF;
  v_snapshot := jsonb_build_object(
    'currency', 'USD', 'global_cpc_usd', s.telegram_channel_global_cpc_usd,
    'user_reward_usd', s.telegram_channel_user_reward_usd,
    'base_commission_usd', s.telegram_channel_base_commission_usd,
    'geography_surcharge_usd', v_geo, 'targeted_cpc_usd', v_cpc,
    'exchange_rate_fcx_usd', s.exchange_rate_fcx_usd, 'reward_fcx', v_reward_fcx,
    'max_participants', v_users, 'budget_usd', c.budget_usd,
    'approved_at', now(), 'campaign_type', 'bot',
    'funding_source', 'platform_sponsored'
  );
  UPDATE public.telegram_channel_campaigns
  SET pricing_snapshot = v_snapshot, reserved_budget_usd = c.budget_usd,
      bot_access_verified_at = CASE
        WHEN c.verification_method = 'integration_callback' THEN now()
        ELSE bot_access_verified_at
      END,
      updated_at = now()
  WHERE task_id = p_task_id;
  INSERT INTO public.telegram_channel_campaign_ledger(task_id, entry_type, amount_usd, metadata)
  VALUES (p_task_id, 'reservation', c.budget_usd, v_snapshot);
  PERFORM set_config('app.telegram_channel_campaign_rpc', 'on', true);
  UPDATE public.sponsored_tasks
  SET reward_amount = v_reward_fcx, max_participants = v_users,
      target_count = v_users, budget = v_reward_fcx * v_users, status = 'active',
      starts_at = now(),
      task_config = jsonb_set(task_config, '{channel_campaign,pricing_snapshot}', v_snapshot, true)
  WHERE id = p_task_id;
  RETURN jsonb_build_object(
    'success', true, 'status', 'active', 'pricing_snapshot', v_snapshot,
    'verification_method', c.verification_method
  );
END;
$$;

ALTER FUNCTION public.submit_telegram_advertiser_wizard(uuid, bigint, uuid, text, text, text, text)
  RENAME TO submit_telegram_advertiser_wizard_integration_legacy;
REVOKE ALL ON FUNCTION public.submit_telegram_advertiser_wizard_integration_legacy(
  uuid, bigint, uuid, text, text, text, text
) FROM PUBLIC, anon, authenticated, service_role;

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
  v_campaign_type text;
  v_status text;
  v_method text;
  v_budget numeric(20,8);
  v_daily_budget numeric(20,8);
  v_cpc numeric(12,5);
  v_minimum_cpc numeric(12,5);
  v_platform_charge numeric(12,5);
  v_geo numeric(12,5);
  v_countries text[];
  v_devices text[];
  v_expires_at timestamptz;
  v_participants integer;
  v_result jsonb;
  v_task_id uuid;
  v_username text;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required';
  END IF;
  SELECT campaign_type INTO v_campaign_type
  FROM public.telegram_advertiser_wizards
  WHERE id = p_wizard_id AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Advertiser wizard not found'; END IF;
  IF v_campaign_type <> 'bot' THEN
    RETURN public.submit_telegram_advertiser_wizard_integration_legacy(
      p_profile_id, p_telegram_user_id, p_wizard_id, p_verified_chat_id,
      p_verified_destination_url, p_bot_username, p_affiliate_tracking_status
    );
  END IF;

  SELECT * INTO w FROM public.telegram_advertiser_wizards
  WHERE id = p_wizard_id AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id
  FOR UPDATE;
  IF w.status = 'submitted' THEN
    SELECT status INTO v_status FROM public.sponsored_tasks WHERE id = w.campaign_task_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Submitted campaign record is unavailable'; END IF;
    SELECT verification_method INTO v_method
    FROM public.telegram_channel_campaigns WHERE task_id = w.campaign_task_id;
    RETURN jsonb_build_object(
      'success', true, 'duplicate', true, 'task_id', w.campaign_task_id,
      'status', v_status, 'campaign_type', w.campaign_type,
      'verification_method', v_method
    );
  END IF;
  IF w.status <> 'collecting' OR w.expires_at <= now() OR w.step <> 'review' THEN
    RAISE EXCEPTION 'Advertiser wizard is not ready to submit';
  END IF;
  IF p_verified_chat_id IS NOT NULL
     OR p_affiliate_tracking_status IS DISTINCT FROM 'not_configured'
     OR p_verified_destination_url IS NULL OR p_bot_username IS NULL
     OR w.draft->>'objective' IS DISTINCT FROM 'start_bot'
     OR NULLIF(w.draft->>'integration_id', '') IS NOT NULL
     OR NULLIF(w.draft->>'action_description', '') IS NOT NULL THEN
    RAISE EXCEPTION 'New Bot campaigns require only a public link and the start_bot objective';
  END IF;
  IF p_verified_destination_url !~ '^https://t\.me/[A-Za-z0-9_]{5,32}(\?start=[A-Za-z0-9_-]{1,64})?$'
     OR p_bot_username !~ '^[A-Za-z0-9_]{5,32}$' THEN
    RAISE EXCEPTION 'Telegram Bot URL or username is invalid';
  END IF;
  v_username := substring(
    p_verified_destination_url FROM '^https://t\.me/([A-Za-z0-9_]{5,32})'
  );
  IF lower(v_username) IS DISTINCT FROM lower(p_bot_username)
     OR w.draft->>'destination_url' IS DISTINCT FROM p_verified_destination_url THEN
    RAISE EXCEPTION 'Telegram Bot link does not match the saved campaign draft';
  END IF;

  SELECT * INTO a FROM public.advertisers
  WHERE user_id = p_profile_id AND status = 'active' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Active advertiser account not found'; END IF;
  SELECT * INTO s FROM public.platform_settings WHERE id = 1;
  IF NOT FOUND OR s.exchange_rate_fcx_usd <= 0 THEN
    RAISE EXCEPTION 'Campaign pricing settings are unavailable';
  END IF;
  v_budget := (w.draft->>'budget_usd')::numeric;
  v_daily_budget := NULLIF(w.draft->>'daily_budget_usd', '')::numeric;
  v_cpc := (w.draft->>'cpc_usd')::numeric;
  v_countries := ARRAY(
    SELECT jsonb_array_elements_text(COALESCE(w.draft->'countries', '[]'::jsonb))
  );
  v_devices := ARRAY(
    SELECT jsonb_array_elements_text(COALESCE(w.draft->'devices', '[]'::jsonb))
  );
  v_expires_at := NULLIF(w.draft->>'expires_at', '')::timestamptz;
  v_minimum_cpc := s.telegram_bot_minimum_cpc_usd;
  v_platform_charge := s.telegram_bot_platform_charge_usd;
  IF v_cpc IS NULL OR v_cpc <> round(v_cpc, 5)
     OR v_cpc < GREATEST(0.00500, v_minimum_cpc)
     OR v_platform_charge < 0 OR v_platform_charge >= v_cpc THEN
    RAISE EXCEPTION 'Advertiser CPC is invalid or below the configured minimum';
  END IF;
  IF v_budget IS NULL OR v_budget <> round(v_budget, 8)
     OR v_budget NOT BETWEEN s.telegram_channel_min_budget_usd AND s.telegram_channel_max_budget_usd
     OR (v_daily_budget IS NOT NULL AND (
       v_daily_budget <= 0 OR v_daily_budget > v_budget
       OR v_daily_budget <> round(v_daily_budget, 8)
     ))
     OR (v_expires_at IS NOT NULL AND v_expires_at <= now()) THEN
    RAISE EXCEPTION 'Campaign budget, daily limit, or end date is outside current limits';
  END IF;
  IF EXISTS (SELECT 1 FROM unnest(v_countries) x WHERE x IS NULL OR x !~ '^[A-Z]{2}$')
     OR cardinality(v_countries) > 250
     OR EXISTS (
       SELECT 1 FROM unnest(v_devices) x
       WHERE x IS NULL OR x NOT IN ('mobile', 'desktop', 'tablet')
     )
     OR cardinality(v_devices) > 3 THEN
    RAISE EXCEPTION 'Campaign targeting is invalid';
  END IF;
  v_geo := CASE WHEN cardinality(v_countries) > 0
    THEN s.telegram_channel_geography_surcharge_usd ELSE 0 END;
  IF v_daily_budget IS NOT NULL AND v_daily_budget < v_cpc + v_geo THEN
    RAISE EXCEPTION 'Daily budget cannot fund one verified completion';
  END IF;
  v_participants := LEAST(
    floor(v_budget / (v_cpc + v_geo))::integer,
    s.telegram_channel_max_participants
  );
  IF v_participants < s.telegram_channel_min_participants
     OR a.wallet_balance < v_budget THEN
    RAISE EXCEPTION 'Campaign budget or advertiser balance is insufficient';
  END IF;

  v_result := public.create_telegram_bot_campaign_priced(
    p_profile_id, NULL, w.draft->>'title', w.draft->>'description',
    p_verified_destination_url, p_bot_username, w.draft->>'instructions',
    'start_bot', NULL, 'not_configured', v_budget, v_cpc, v_daily_budget,
    v_countries, v_devices, v_expires_at
  );
  IF COALESCE((v_result->>'success')::boolean, false) IS NOT TRUE THEN
    RETURN v_result;
  END IF;
  v_task_id := NULLIF(v_result->>'task_id', '')::uuid;
  IF v_task_id IS NULL THEN RAISE EXCEPTION 'Campaign creation returned no task ID'; END IF;
  UPDATE public.telegram_channel_campaigns
  SET advertiser_cpc_usd = v_cpc, daily_budget_usd = v_daily_budget, updated_at = now()
  WHERE task_id = v_task_id AND advertiser_id = a.id
    AND verification_method = 'forwarded_message';
  IF NOT FOUND THEN RAISE EXCEPTION 'Created Bot campaign pricing could not be saved'; END IF;
  UPDATE public.telegram_advertiser_wizards
  SET status = 'submitted', campaign_task_id = v_task_id, updated_at = now()
  WHERE id = w.id;
  RETURN v_result || jsonb_build_object(
    'campaign_type', 'bot', 'verification_method', 'forwarded_message',
    'advertiser_cpc_usd', v_cpc, 'daily_budget_usd', v_daily_budget
  );
END;
$$;

REVOKE ALL ON FUNCTION public.submit_telegram_advertiser_wizard(
  uuid, bigint, uuid, text, text, text, text
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.submit_telegram_advertiser_wizard(
  uuid, bigint, uuid, text, text, text, text
) TO service_role;

CREATE OR REPLACE FUNCTION public.start_telegram_bot_forwarded_campaign_session(
  p_user_id uuid,
  p_task_id uuid,
  p_country_code text,
  p_device_type text,
  p_telegram_user_id text
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  t public.sponsored_tasks%ROWTYPE;
  c public.telegram_channel_campaigns%ROWTYPE;
  p public.profiles%ROWTYPE;
  v_result jsonb;
  v_session_id uuid;
  v_expires_at timestamptz := now() + interval '10 minutes';
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role'
     OR p_telegram_user_id IS NULL OR p_telegram_user_id !~ '^[0-9]{1,20}$'
     OR (p_country_code IS NOT NULL AND upper(p_country_code) !~ '^[A-Z]{2}$')
     OR (p_device_type IS NOT NULL AND lower(p_device_type) NOT IN ('mobile', 'desktop', 'tablet')) THEN
    RAISE EXCEPTION 'Service authentication or Bot session parameters are invalid';
  END IF;
  SELECT * INTO t FROM public.sponsored_tasks WHERE id = p_task_id FOR UPDATE;
  SELECT * INTO c FROM public.telegram_channel_campaigns WHERE task_id = p_task_id FOR SHARE;
  SELECT * INTO p FROM public.profiles WHERE id = p_user_id FOR SHARE;
  IF t.id IS NULL OR c.task_id IS NULL OR p.id IS NULL
     OR t.status <> 'active' OR c.campaign_type <> 'bot'
     OR c.verification_method <> 'forwarded_message'
     OR c.bot_objective <> 'start_bot' OR c.bot_username IS NULL
     OR c.bot_integration_id IS NOT NULL OR c.channel_chat_id IS NOT NULL
     OR c.bot_telegram_id IS NOT NULL OR c.deleted_at IS NOT NULL
     OR c.delete_requested_at IS NOT NULL OR c.pricing_snapshot IS NULL
     OR (t.expires_at IS NOT NULL AND t.expires_at <= now())
     OR p.telegram_id IS NULL OR p.telegram_id::text IS DISTINCT FROM p_telegram_user_id THEN
    RAISE EXCEPTION 'Active forwarded-message Bot campaign and linked Telegram account are required';
  END IF;
  IF EXISTS (
    SELECT 1 FROM private.telegram_bot_campaign_sessions b
    WHERE b.task_id = p_task_id AND b.user_id = p_user_id
  ) THEN
    RAISE EXCEPTION 'This Bot campaign participation has already started';
  END IF;
  PERFORM set_config('app.telegram_bot_start_rpc', 'on', true);
  v_result := public.start_task_session_for_user(
    p_user_id, p_task_id, upper(p_country_code), lower(p_device_type)
  )::jsonb;
  IF COALESCE((v_result->>'success')::boolean, false) IS NOT TRUE THEN
    RETURN v_result;
  END IF;
  v_session_id := NULLIF(v_result->'session'->>'id', '')::uuid;
  IF v_session_id IS NULL OR v_result->'session'->>'status' <> 'in_progress' THEN
    RAISE EXCEPTION 'Task participation session is not active';
  END IF;
  INSERT INTO private.telegram_bot_campaign_sessions (
    session_id, task_id, user_id, integration_id, telegram_user_id,
    original_bot_url, expires_at
  ) VALUES (
    v_session_id, p_task_id, p_user_id, NULL, p_telegram_user_id,
    c.channel_url, v_expires_at
  );
  UPDATE public.task_sessions
  SET expires_at = v_expires_at, updated_at = now()
  WHERE id = v_session_id AND user_id = p_user_id AND status = 'in_progress';
  IF NOT FOUND THEN RAISE EXCEPTION 'Bot campaign session could not be activated'; END IF;
  RETURN jsonb_build_object(
    'success', true, 'session_id', v_session_id, 'expires_at', v_expires_at,
    'bot_username', c.bot_username, 'bot_url', c.channel_url,
    'verification_method', 'forwarded_message', 'objective', 'start_bot'
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_telegram_bot_campaign_session(
  p_user_id uuid,
  p_session_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  b private.telegram_bot_campaign_sessions%ROWTYPE;
  c public.telegram_channel_campaigns%ROWTYPE;
  t public.sponsored_tasks%ROWTYPE;
  s public.task_sessions%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required';
  END IF;
  SELECT * INTO b FROM private.telegram_bot_campaign_sessions
  WHERE session_id = p_session_id AND user_id = p_user_id;
  SELECT * INTO s FROM public.task_sessions
  WHERE id = p_session_id AND user_id = p_user_id;
  SELECT * INTO c FROM public.telegram_channel_campaigns WHERE task_id = b.task_id;
  SELECT * INTO t FROM public.sponsored_tasks WHERE id = b.task_id;
  IF b.session_id IS NULL OR s.id IS NULL OR c.campaign_type <> 'bot'
     OR t.id IS NULL THEN
    RAISE EXCEPTION 'Bot campaign session not found';
  END IF;
  RETURN jsonb_build_object(
    'session_id', b.session_id,
    'task_session_status', s.status,
    'integration_id', b.integration_id,
    'referral_token_ciphertext', b.referral_token_ciphertext,
    'referral_token_nonce', b.referral_token_nonce,
    'expires_at', b.expires_at,
    'status', CASE
      WHEN s.status = 'rewarded' THEN 'rewarded'
      WHEN s.status = 'rejected' THEN 'rejected'
      WHEN s.status = 'expired' THEN 'expired'
      WHEN b.expires_at <= now() THEN 'expired'
      WHEN c.verification_method = 'forwarded_message'
        AND b.forwarded_message_verified THEN 'verified'
      WHEN b.code_verified AND b.callback_verified THEN 'verified'
      WHEN b.code_verified THEN 'code_submitted'
      WHEN b.callback_verified THEN 'bot_started'
      ELSE 'created'
    END,
    'attempts_remaining', GREATEST(0, 5 - b.code_attempts),
    'objective', c.bot_objective,
    'action_description', c.bot_action_description,
    'bot_username', c.bot_username,
    'bot_url', c.channel_url,
    'campaign_status', t.status,
    'verification_method', c.verification_method,
    'forwarded_message_verified', b.forwarded_message_verified
  );
END;
$$;

REVOKE ALL ON FUNCTION public.start_telegram_bot_forwarded_campaign_session(uuid, uuid, text, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.start_telegram_bot_forwarded_campaign_session(uuid, uuid, text, text, text)
  TO service_role;
REVOKE ALL ON FUNCTION public.get_telegram_bot_campaign_session(uuid, uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_telegram_bot_campaign_session(uuid, uuid)
  TO service_role;

CREATE OR REPLACE FUNCTION public.verify_telegram_bot_forwarded_message(
  p_session_id uuid,
  p_user_id uuid,
  p_telegram_user_id text,
  p_telegram_update_id bigint,
  p_incoming_message_id bigint,
  p_origin_type text,
  p_origin_sender_id bigint,
  p_origin_is_bot boolean,
  p_origin_username text,
  p_origin_date timestamptz
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  b private.telegram_bot_campaign_sessions%ROWTYPE;
  s public.task_sessions%ROWTYPE;
  t public.sponsored_tasks%ROWTYPE;
  c public.telegram_channel_campaigns%ROWTYPE;
  p public.profiles%ROWTYPE;
  v_result jsonb;
  v_reward numeric(20,8);
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required';
  END IF;
  IF p_session_id IS NULL OR p_user_id IS NULL
     OR p_telegram_user_id IS NULL OR p_telegram_user_id !~ '^[0-9]{1,20}$'
     OR p_telegram_update_id IS NULL OR p_telegram_update_id < 0
     OR p_incoming_message_id IS NULL OR p_incoming_message_id <= 0
     OR p_origin_sender_id IS NULL OR p_origin_sender_id <= 0
     OR p_origin_date IS NULL THEN
    RAISE EXCEPTION 'Forwarded-message proof parameters are invalid';
  END IF;
  PERFORM pg_advisory_xact_lock(
    hashtextextended('telegram-update:' || p_telegram_update_id::text, 0)
  );
  PERFORM pg_advisory_xact_lock(
    hashtextextended(
      'telegram-message:' || p_telegram_user_id || ':' || p_incoming_message_id::text,
      0
    )
  );
  SELECT * INTO b FROM private.telegram_bot_campaign_sessions
  WHERE session_id = p_session_id FOR UPDATE;
  SELECT * INTO s FROM public.task_sessions
  WHERE id = p_session_id FOR UPDATE;
  SELECT * INTO p FROM public.profiles
  WHERE id = p_user_id AND telegram_id::text = p_telegram_user_id FOR SHARE;
  IF b.session_id IS NULL OR s.id IS NULL OR p.id IS NULL
     OR b.user_id <> p_user_id OR s.user_id <> p_user_id
     OR b.task_id <> s.task_id OR b.telegram_user_id <> p_telegram_user_id THEN
    RETURN jsonb_build_object(
      'success', false, 'status', 'rejected', 'error_code', 'wrong_participant'
    );
  END IF;
  SELECT * INTO t FROM public.sponsored_tasks WHERE id = b.task_id FOR UPDATE;
  SELECT * INTO c FROM public.telegram_channel_campaigns
  WHERE task_id = b.task_id FOR UPDATE;
  IF t.id IS NULL OR c.task_id IS NULL OR c.campaign_type <> 'bot'
     OR c.verification_method <> 'forwarded_message'
     OR c.bot_objective <> 'start_bot' THEN
    RETURN jsonb_build_object(
      'success', false, 'status', 'rejected', 'error_code', 'campaign_inactive'
    );
  END IF;
  IF s.status = 'rewarded' THEN
    IF NOT b.forwarded_message_verified
       OR b.forwarded_update_id IS DISTINCT FROM p_telegram_update_id
       OR b.forwarded_message_id IS DISTINCT FROM p_incoming_message_id
       OR b.forwarded_bot_id IS DISTINCT FROM p_origin_sender_id
       OR p_origin_type IS DISTINCT FROM 'user'
       OR p_origin_is_bot IS NOT TRUE
       OR b.forwarded_bot_username IS NULL OR p_origin_username IS NULL
       OR lower(b.forwarded_bot_username) IS DISTINCT FROM lower(p_origin_username)
       OR b.forwarded_at IS DISTINCT FROM p_origin_date THEN
      RETURN jsonb_build_object(
        'success', false, 'status', 'rejected', 'error_code', 'session_already_completed'
      );
    END IF;
    SELECT reward_amount INTO v_reward
    FROM public.task_completions
    WHERE id = s.completion_id AND task_id = s.task_id AND user_id = s.user_id;
    RETURN jsonb_build_object(
      'success', true, 'status', 'rewarded', 'already_processed', true,
      'verification_method', 'forwarded_message',
      'reward', COALESCE(v_reward, 0), 'new_balance', p.wallet_balance
    );
  END IF;
  IF t.status <> 'active' OR c.deleted_at IS NOT NULL
     OR c.delete_requested_at IS NOT NULL OR c.pause_reason IS NOT NULL
     OR c.pricing_snapshot IS NULL THEN
    RETURN jsonb_build_object(
      'success', false, 'status', 'paused', 'error_code', 'campaign_inactive'
    );
  END IF;
  IF (t.expires_at IS NOT NULL AND t.expires_at <= now())
     OR b.expires_at <= now() OR s.expires_at IS NULL OR s.expires_at <= now()
     OR s.status NOT IN ('in_progress', 'verification', 'verification_failed') THEN
    UPDATE public.task_sessions
    SET status = CASE WHEN status = 'rewarded' THEN status ELSE 'expired' END,
        last_error_code = CASE WHEN status = 'rewarded' THEN last_error_code ELSE 'expired' END,
        updated_at = now()
    WHERE id = p_session_id;
    RETURN jsonb_build_object(
      'success', false, 'status', 'expired', 'error_code', 'expired'
    );
  END IF;
  IF p_origin_type IS DISTINCT FROM 'user' THEN
    RETURN jsonb_build_object(
      'success', false, 'status', 'rejected', 'error_code', 'unsupported_origin'
    );
  END IF;
  IF p_origin_is_bot IS NOT TRUE THEN
    RETURN jsonb_build_object(
      'success', false, 'status', 'rejected', 'error_code', 'origin_not_bot'
    );
  END IF;
  IF p_origin_username IS NULL
     OR p_origin_username !~ '^[A-Za-z0-9_]{5,32}$'
     OR c.bot_username IS NULL
     OR lower(p_origin_username) IS DISTINCT FROM lower(c.bot_username) THEN
    RETURN jsonb_build_object(
      'success', false, 'status', 'rejected', 'error_code', 'wrong_username'
    );
  END IF;
  IF p_origin_date < s.started_at THEN
    RETURN jsonb_build_object(
      'success', false, 'status', 'rejected', 'error_code', 'message_before_session'
    );
  END IF;
  IF EXISTS (
    SELECT 1 FROM private.telegram_bot_campaign_sessions prior
    WHERE prior.session_id <> p_session_id
      AND (
        prior.forwarded_update_id = p_telegram_update_id
        OR (
          prior.telegram_user_id = p_telegram_user_id
          AND prior.forwarded_message_id = p_incoming_message_id
        )
      )
  ) THEN
    RETURN jsonb_build_object(
      'success', false, 'status', 'rejected', 'error_code', 'duplicate_update'
    );
  END IF;
  IF c.bot_telegram_id IS NOT NULL AND c.bot_telegram_id <> p_origin_sender_id THEN
    RETURN jsonb_build_object(
      'success', false, 'status', 'rejected', 'error_code', 'wrong_bot_id'
    );
  END IF;
  IF c.bot_telegram_id IS NULL THEN
    PERFORM set_config('app.telegram_bot_forward_verification_rpc', 'on', true);
    UPDATE public.telegram_channel_campaigns
    SET bot_telegram_id = p_origin_sender_id, updated_at = now()
    WHERE task_id = c.task_id AND bot_telegram_id IS NULL
    RETURNING * INTO c;
    IF c.bot_telegram_id IS DISTINCT FROM p_origin_sender_id THEN
      RETURN jsonb_build_object(
        'success', false, 'status', 'rejected', 'error_code', 'wrong_bot_id'
      );
    END IF;
  END IF;
  IF b.forwarded_message_verified THEN
    IF b.forwarded_update_id = p_telegram_update_id
       AND b.forwarded_message_id IS DISTINCT FROM p_incoming_message_id THEN
      RETURN jsonb_build_object(
        'success', false, 'status', 'rejected', 'error_code', 'duplicate_update'
      );
    END IF;
    RETURN private.try_settle_telegram_bot_campaign_session(p_session_id)
      || jsonb_build_object('proof_verified', true, 'verification_method', 'forwarded_message');
  END IF;
  UPDATE private.telegram_bot_campaign_sessions
  SET forwarded_message_verified = true,
      forwarded_update_id = p_telegram_update_id,
      forwarded_message_id = p_incoming_message_id,
      forwarded_bot_id = p_origin_sender_id,
      forwarded_bot_username = p_origin_username,
      forwarded_at = p_origin_date,
      updated_at = now()
  WHERE session_id = p_session_id
  RETURNING * INTO b;
  UPDATE public.task_sessions
  SET verification_data = COALESCE(verification_data, '{}'::jsonb)
        || jsonb_build_object(
          'forwarded_message_verified', true,
          'telegram_forwarded_update_id', p_telegram_update_id,
          'telegram_forwarded_message_id', p_incoming_message_id,
          'telegram_forwarded_bot_id', p_origin_sender_id,
          'telegram_forwarded_at', p_origin_date
        ),
      updated_at = now()
  WHERE id = p_session_id;
  v_result := private.try_settle_telegram_bot_campaign_session(p_session_id);
  RETURN v_result || jsonb_build_object(
    'proof_verified', true,
    'verification_method', 'forwarded_message'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.verify_telegram_bot_forwarded_message(uuid, uuid, text, bigint, bigint, text, bigint, boolean, text, timestamptz)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.verify_telegram_bot_forwarded_message(uuid, uuid, text, bigint, bigint, text, bigint, boolean, text, timestamptz)
  TO service_role;

ALTER FUNCTION private.try_settle_telegram_bot_campaign_session(uuid)
  RENAME TO try_settle_telegram_bot_campaign_session_integration_legacy;

CREATE OR REPLACE FUNCTION private.try_settle_telegram_bot_campaign_session_forwarded(
  p_session_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  b private.telegram_bot_campaign_sessions%ROWTYPE;
  s public.task_sessions%ROWTYPE;
  t public.sponsored_tasks%ROWTYPE;
  c public.telegram_channel_campaigns%ROWTYPE;
  v_cpc numeric(20,8);
  v_reward_usd numeric(20,8);
  v_commission_usd numeric(20,8);
  v_surcharge_usd numeric(20,8);
  v_daily_spent numeric(20,8);
  v_remaining numeric(20,8);
  v_today_start timestamptz := date_trunc('day', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC';
  v_result jsonb;
  v_delete_result jsonb;
  v_pause_reason text;
  v_paused_now boolean := false;
  v_participant_limit integer;
BEGIN
  SELECT * INTO b FROM private.telegram_bot_campaign_sessions
  WHERE session_id = p_session_id FOR UPDATE;
  SELECT * INTO s FROM public.task_sessions WHERE id = p_session_id FOR UPDATE;
  IF b.session_id IS NULL OR s.id IS NULL THEN
    RAISE EXCEPTION 'Telegram Bot campaign session not found';
  END IF;
  IF s.status = 'rewarded' THEN
    RETURN jsonb_build_object('success', true, 'status', 'rewarded', 'already_processed', true);
  END IF;
  SELECT * INTO t FROM public.sponsored_tasks WHERE id = s.task_id FOR UPDATE;
  SELECT * INTO c FROM public.telegram_channel_campaigns WHERE task_id = t.id FOR UPDATE;
  IF c.campaign_type <> 'bot' OR c.verification_method <> 'forwarded_message'
     OR c.deleted_at IS NOT NULL OR c.delete_requested_at IS NOT NULL
     OR c.pricing_snapshot IS NULL OR t.status <> 'active'
     OR c.pause_reason IS NOT NULL OR c.bot_telegram_id IS NULL
     OR NOT b.forwarded_message_verified
     OR b.forwarded_bot_id IS DISTINCT FROM c.bot_telegram_id
     OR c.bot_username IS NULL
     OR lower(b.forwarded_bot_username) IS DISTINCT FROM lower(c.bot_username) THEN
    RETURN jsonb_build_object(
      'success', false, 'status', 'pending', 'error_code', 'campaign_inactive'
    );
  END IF;
  IF (t.expires_at IS NOT NULL AND t.expires_at <= now())
     OR b.expires_at <= now() OR s.expires_at IS NULL OR s.expires_at <= now() THEN
    UPDATE public.task_sessions SET status = 'expired', updated_at = now()
    WHERE id = p_session_id AND status <> 'rewarded';
    RETURN jsonb_build_object('success', false, 'status', 'expired', 'error_code', 'expired');
  END IF;
  v_participant_limit := COALESCE(
    NULLIF(c.pricing_snapshot->>'max_participants', '')::integer,
    t.max_participants
  );
  IF v_participant_limit IS NOT NULL AND t.completed_count >= v_participant_limit THEN
    UPDATE public.task_sessions
    SET status = 'rejected', last_error = 'Campaign participant limit reached',
        last_error_code = 'participant_limit', updated_at = now()
    WHERE id = p_session_id AND status <> 'rewarded';
    RETURN jsonb_build_object(
      'success', false, 'status', 'rejected', 'error_code', 'participant_limit'
    );
  END IF;
  v_cpc := COALESCE(
    s.campaign_cpc_usd_snapshot,
    (c.pricing_snapshot->>'targeted_cpc_usd')::numeric
  );
  v_reward_usd := COALESCE(
    s.campaign_reward_usd_snapshot,
    (c.pricing_snapshot->>'user_reward_usd')::numeric
  );
  v_commission_usd := COALESCE(
    s.campaign_platform_charge_usd_snapshot,
    (c.pricing_snapshot->>'base_commission_usd')::numeric
  );
  v_surcharge_usd := COALESCE(
    s.campaign_geography_surcharge_usd_snapshot,
    COALESCE((c.pricing_snapshot->>'geography_surcharge_usd')::numeric, 0)
  );
  IF v_cpc <= 0 OR v_reward_usd <= 0 OR v_commission_usd < 0 OR v_surcharge_usd < 0
     OR v_cpc <> v_reward_usd + v_commission_usd + v_surcharge_usd THEN
    RAISE EXCEPTION 'Campaign session pricing snapshot is invalid';
  END IF;
  v_remaining := c.reserved_budget_usd - c.spent_usd - c.released_usd;
  IF v_remaining < v_cpc THEN
    PERFORM set_config('app.telegram_channel_campaign_rpc', 'on', true);
    UPDATE public.sponsored_tasks SET status = 'paused' WHERE id = t.id;
    UPDATE public.telegram_channel_campaigns
    SET pause_reason = 'budget_exhausted', updated_at = now()
    WHERE task_id = t.id AND pause_reason IS DISTINCT FROM 'manual';
    v_paused_now := c.pause_reason IS DISTINCT FROM 'budget_exhausted'
      AND c.pause_reason IS DISTINCT FROM 'manual';
    RETURN jsonb_build_object(
      'success', false, 'status', 'paused', 'error_code', 'budget_exhausted',
      'pause_reason', 'budget_exhausted', 'paused_now', v_paused_now,
      'add_funds', true, 'available_budget_usd', GREATEST(0, v_remaining)
    );
  END IF;
  SELECT COALESCE(sum(amount_usd), 0) INTO v_daily_spent
  FROM public.telegram_channel_campaign_ledger
  WHERE task_id = t.id AND created_at >= v_today_start
    AND entry_type IN ('user_reward', 'base_commission', 'geography_surcharge');
  IF c.daily_budget_usd IS NOT NULL
     AND v_daily_spent + v_cpc > c.daily_budget_usd THEN
    PERFORM set_config('app.telegram_channel_campaign_rpc', 'on', true);
    UPDATE public.sponsored_tasks SET status = 'paused' WHERE id = t.id;
    UPDATE public.telegram_channel_campaigns
    SET pause_reason = 'daily_limit', updated_at = now() WHERE task_id = t.id;
    RETURN jsonb_build_object(
      'success', false, 'status', 'paused', 'error_code', 'daily_limit',
      'pause_reason', 'daily_limit', 'daily_spent_usd', v_daily_spent,
      'daily_budget_usd', c.daily_budget_usd
    );
  END IF;
  IF s.status NOT IN ('in_progress', 'verification', 'verification_failed') THEN
    RAISE EXCEPTION 'Bot campaign session cannot be verified from its current state';
  END IF;
  UPDATE public.task_sessions
  SET status = 'verified', verified_at = now(),
      verification_data = COALESCE(verification_data, '{}'::jsonb)
        || jsonb_build_object(
          'forwarded_message_verified', true,
          'telegram_forwarded_message_id', b.forwarded_message_id,
          'telegram_forwarded_update_id', b.forwarded_update_id,
          'telegram_forwarded_bot_id', b.forwarded_bot_id,
          'telegram_forwarded_at', b.forwarded_at
        ),
      last_error = NULL, last_error_code = NULL, updated_at = now()
  WHERE id = p_session_id;
  UPDATE private.telegram_bot_campaign_sessions
  SET verified_at = now(), updated_at = now()
  WHERE session_id = p_session_id;
  PERFORM set_config('app.telegram_channel_campaign_rpc', 'on', true);
  v_result := private.finalize_task_session(p_session_id)::jsonb;
  IF COALESCE((v_result->>'success')::boolean, false) IS NOT TRUE
     OR v_result->>'status' <> 'rewarded' THEN
    RAISE EXCEPTION 'FaucetX task settlement rejected the verified Bot campaign: %',
      v_result->>'error';
  END IF;
  UPDATE public.telegram_channel_campaigns
  SET spent_usd = spent_usd + v_cpc, updated_at = now()
  WHERE task_id = t.id;
  UPDATE public.advertisers SET total_spent = total_spent + v_cpc, updated_at = now()
  WHERE id = c.advertiser_id;
  INSERT INTO public.telegram_channel_campaign_ledger(
    task_id, session_id, entry_type, amount_usd, metadata
  ) VALUES
    (t.id, p_session_id, 'user_reward', v_reward_usd,
      jsonb_build_object('reward_fcx', s.campaign_reward_fcx_snapshot, 'campaign_type', 'bot')),
    (t.id, p_session_id, 'base_commission', v_commission_usd,
      jsonb_build_object('recognized_at', now(), 'campaign_type', 'bot'));
  IF v_surcharge_usd > 0 THEN
    INSERT INTO public.telegram_channel_campaign_ledger(
      task_id, session_id, entry_type, amount_usd, metadata
    ) VALUES (
      t.id, p_session_id, 'geography_surcharge', v_surcharge_usd,
      jsonb_build_object('campaign_type', 'bot')
    );
  END IF;
  SELECT * INTO c FROM public.telegram_channel_campaigns WHERE task_id = t.id;
  v_remaining := c.reserved_budget_usd - c.spent_usd - c.released_usd;
  SELECT COALESCE(sum(amount_usd), 0) INTO v_daily_spent
  FROM public.telegram_channel_campaign_ledger
  WHERE task_id = t.id AND created_at >= v_today_start
    AND entry_type IN ('user_reward', 'base_commission', 'geography_surcharge');
  v_pause_reason := CASE
    WHEN c.pause_reason = 'manual' THEN 'manual'
    WHEN c.delete_requested_at IS NOT NULL THEN 'deletion_pending'
    WHEN c.pause_reason = 'budget_exhausted' THEN 'budget_exhausted'
    WHEN v_remaining < v_cpc THEN 'budget_exhausted'
    WHEN c.daily_budget_usd IS NOT NULL AND v_daily_spent >= c.daily_budget_usd THEN 'daily_limit'
    ELSE NULL
  END;
  IF v_pause_reason IS NOT NULL THEN
    UPDATE public.sponsored_tasks SET status = 'paused' WHERE id = t.id;
    UPDATE public.telegram_channel_campaigns
    SET pause_reason = v_pause_reason, updated_at = now() WHERE task_id = t.id;
    v_paused_now := v_pause_reason = 'budget_exhausted'
      AND c.pause_reason IS DISTINCT FROM 'budget_exhausted'
      AND c.pause_reason IS DISTINCT FROM 'manual';
  ELSIF c.pause_reason = 'daily_limit' THEN
    UPDATE public.telegram_channel_campaigns
    SET pause_reason = NULL, updated_at = now() WHERE task_id = t.id;
  END IF;
  IF c.delete_requested_at IS NOT NULL THEN
    v_delete_result := private.finish_telegram_advertiser_campaign_deletion(t.id);
  END IF;
  RETURN v_result || jsonb_build_object(
    'status', 'rewarded', 'advertiser_spent_usd', v_cpc,
    'faucetx_revenue_usd', v_commission_usd + v_surcharge_usd,
    'pause_reason', v_pause_reason, 'paused_now', v_paused_now,
    'released_usd', COALESCE((v_delete_result->>'refunded_usd')::numeric, 0)
  );
END;
$$;

CREATE OR REPLACE FUNCTION private.try_settle_telegram_bot_campaign_session(
  p_session_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  v_method text;
BEGIN
  SELECT c.verification_method INTO v_method
  FROM private.telegram_bot_campaign_sessions b
  JOIN public.telegram_channel_campaigns c ON c.task_id = b.task_id
  WHERE b.session_id = p_session_id;
  IF v_method = 'forwarded_message' THEN
    RETURN private.try_settle_telegram_bot_campaign_session_forwarded(p_session_id);
  ELSIF v_method = 'integration_callback' THEN
    RETURN private.try_settle_telegram_bot_campaign_session_integration_legacy(p_session_id);
  END IF;
  RAISE EXCEPTION 'Bot campaign verification method is unavailable';
END;
$$;

REVOKE ALL ON FUNCTION private.try_settle_telegram_bot_campaign_session(uuid)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.try_settle_telegram_bot_campaign_session_integration_legacy(uuid)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.try_settle_telegram_bot_campaign_session_forwarded(uuid)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION private.try_settle_telegram_bot_campaign_session(uuid)
  TO service_role;

CREATE OR REPLACE FUNCTION private.guard_telegram_channel_completion_settlement()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, private
AS $$
DECLARE
  v_campaign_type text;
  v_method text;
BEGIN
  SELECT
    t.task_config->'channel_campaign'->>'campaign_type',
    c.verification_method
  INTO v_campaign_type, v_method
  FROM public.sponsored_tasks t
  LEFT JOIN public.telegram_channel_campaigns c ON c.task_id = t.id
  WHERE t.id = NEW.task_id;
  IF v_campaign_type IN ('channel', 'group') AND NOT EXISTS (
    SELECT 1 FROM public.task_sessions s
    WHERE s.task_id = NEW.task_id AND s.user_id = NEW.user_id
      AND s.status = 'verified' AND s.retention_deadline <= now()
      AND s.verification_data->>'retention_verified' = 'true'
      AND s.verification_data->>'retention_verified_at' IS NOT NULL
      AND NEW.verification_data->>'retention_verified' = 'true'
  ) THEN
    RAISE EXCEPTION 'Telegram Channel and Group rewards require retention verification';
  END IF;
  IF v_campaign_type = 'bot' AND v_method = 'integration_callback'
     AND NOT EXISTS (
       SELECT 1 FROM public.task_sessions s
       JOIN private.telegram_bot_campaign_sessions b ON b.session_id = s.id
       WHERE s.task_id = NEW.task_id AND s.user_id = NEW.user_id
         AND s.status = 'verified'
         AND b.code_verified AND b.callback_verified
         AND b.verified_at IS NOT NULL AND b.expires_at > now()
         AND NEW.verification_data->>'telegram_bot_code_verified' = 'true'
         AND NEW.verification_data->>'telegram_bot_callback_verified' = 'true'
     ) THEN
    RAISE EXCEPTION 'Legacy Telegram Bot rewards require both integration verifications';
  END IF;
  IF v_campaign_type = 'bot' AND v_method = 'forwarded_message'
     AND NOT EXISTS (
       SELECT 1
       FROM public.task_sessions s
       JOIN private.telegram_bot_campaign_sessions b ON b.session_id = s.id
       JOIN public.telegram_channel_campaigns c ON c.task_id = s.task_id
       WHERE s.task_id = NEW.task_id AND s.user_id = NEW.user_id
         AND s.status = 'verified'
         AND b.forwarded_message_verified AND b.verified_at IS NOT NULL
         AND b.expires_at > now()
         AND b.forwarded_bot_id = c.bot_telegram_id
         AND lower(b.forwarded_bot_username) = lower(c.bot_username)
         AND b.forwarded_at >= s.started_at
         AND NEW.verification_data->>'forwarded_message_verified' = 'true'
         AND NEW.verification_data->>'telegram_forwarded_message_id' = b.forwarded_message_id::text
         AND NEW.verification_data->>'telegram_forwarded_update_id' = b.forwarded_update_id::text
     ) THEN
    RAISE EXCEPTION 'Forwarded-message Telegram Bot rewards require a valid verified proof';
  END IF;
  IF v_campaign_type = 'bot' AND COALESCE(v_method NOT IN (
    'integration_callback', 'forwarded_message'
  ), true) THEN
    RAISE EXCEPTION 'Telegram Bot campaign verification method is unsupported';
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION private.guard_telegram_bot_legacy_verification_flags()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, private
AS $$
BEGIN
  IF (NEW.code_verified OR NEW.callback_verified)
     AND EXISTS (
       SELECT 1
       FROM public.telegram_channel_campaigns c
       WHERE c.task_id = NEW.task_id
         AND c.verification_method = 'forwarded_message'
     ) THEN
    RAISE EXCEPTION 'Forwarded-message Bot sessions do not accept codes or integration callbacks';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS guard_telegram_bot_legacy_verification_flags
  ON private.telegram_bot_campaign_sessions;
CREATE TRIGGER guard_telegram_bot_legacy_verification_flags
  BEFORE INSERT OR UPDATE OF code_verified, callback_verified
  ON private.telegram_bot_campaign_sessions
  FOR EACH ROW EXECUTE FUNCTION private.guard_telegram_bot_legacy_verification_flags();

REVOKE ALL ON FUNCTION private.guard_telegram_bot_identity_pin() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.guard_telegram_channel_completion_settlement() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.guard_telegram_bot_legacy_verification_flags() FROM PUBLIC, anon, authenticated;

NOTIFY pgrst, 'reload schema';







