-- Consolidated Supabase migrations from supabase/migrations, in filename order.


-- -----------------------------------------------------------------------------
-- 20260819000000_production_referrals.sql
-- -----------------------------------------------------------------------------
-- Production referral attribution and reward settlement.

ALTER TABLE referrals
  ADD COLUMN IF NOT EXISTS attributed_at timestamptz NOT NULL DEFAULT now(),
  ADD COLUMN IF NOT EXISTS rewarded_at timestamptz;

CREATE OR REPLACE FUNCTION prevent_referral_identity_changes()
RETURNS trigger AS $$
BEGIN
  IF OLD.referred_by IS NOT NULL AND NEW.referred_by IS DISTINCT FROM OLD.referred_by THEN
    RAISE EXCEPTION 'A user referral attribution cannot be changed';
  END IF;
  IF NEW.referral_code IS DISTINCT FROM OLD.referral_code THEN
    RAISE EXCEPTION 'A user referral identifier cannot be changed';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS profiles_referral_identity_guard ON profiles;
CREATE TRIGGER profiles_referral_identity_guard
  BEFORE UPDATE ON profiles
  FOR EACH ROW EXECUTE FUNCTION prevent_referral_identity_changes();

-- Attribution and referral rows are created only by the auth RPC.
DROP POLICY IF EXISTS "insert_own_referrals" ON referrals;
REVOKE INSERT, UPDATE, DELETE ON referrals FROM authenticated;
REVOKE UPDATE (referred_by, referral_code) ON profiles FROM authenticated;

CREATE OR REPLACE FUNCTION process_referral(p_referred_id uuid, p_referral_code text)
RETURNS jsonb AS $$
DECLARE
  v_referrer profiles%ROWTYPE;
  v_referred profiles%ROWTYPE;
  v_ref_reward numeric(20,4);
  v_referral_id uuid;
BEGIN
  SELECT * INTO v_referred FROM profiles WHERE id = p_referred_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Referred user not found');
  END IF;
  IF v_referred.referred_by IS NOT NULL OR EXISTS (
    SELECT 1 FROM referrals WHERE referred_id = p_referred_id
  ) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Already referred');
  END IF;

  -- New links use the immutable profile UUID. Accept the legacy code during rollout.
  SELECT * INTO v_referrer
  FROM profiles
  WHERE id::text = p_referral_code OR referral_code = p_referral_code
  LIMIT 1;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid referral link');
  END IF;
  IF v_referrer.id = p_referred_id THEN
    RETURN jsonb_build_object('success', false, 'error', 'Cannot refer yourself');
  END IF;

  SELECT referral_reward_referrer INTO v_ref_reward
  FROM platform_settings WHERE id = 1;

  UPDATE profiles SET referred_by = v_referrer.id WHERE id = p_referred_id;
  INSERT INTO referrals (
    referrer_id, referred_id, reward_amount, referrer_reward, referred_reward, status
  ) VALUES (
    v_referrer.id, p_referred_id, v_ref_reward, v_ref_reward, 0, 'pending'
  )
  ON CONFLICT (referred_id) DO NOTHING
  RETURNING id INTO v_referral_id;

  IF v_referral_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Already referred');
  END IF;

  RETURN jsonb_build_object(
    'success', true,
    'referral_id', v_referral_id,
    'referrer_id', v_referrer.id,
    'status', 'pending'
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

CREATE OR REPLACE FUNCTION settle_referral_reward()
RETURNS trigger AS $$
DECLARE
  v_referral referrals%ROWTYPE;
  v_new_balance numeric(20,4);
BEGIN
  IF NEW.type NOT IN ('mining', 'ad', 'task') OR NEW.amount <= 0 THEN
    RETURN NEW;
  END IF;

  SELECT * INTO v_referral
  FROM referrals
  WHERE referred_id = NEW.user_id AND status = 'pending'
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN NEW;
  END IF;

  UPDATE profiles
  SET wallet_balance = wallet_balance + v_referral.referrer_reward,
      total_earned = total_earned + v_referral.referrer_reward,
      referral_count = referral_count + 1
  WHERE id = v_referral.referrer_id
  RETURNING wallet_balance INTO v_new_balance;

  UPDATE referrals
  SET status = 'completed', rewarded_at = now()
  WHERE id = v_referral.id;

  INSERT INTO transactions (
    user_id, type, amount, balance_after, description, reference_id, metadata
  ) VALUES (
    v_referral.referrer_id, 'referral', v_referral.referrer_reward, v_new_balance,
    'Referral reward', v_referral.id,
    jsonb_build_object('qualifying_transaction_id', NEW.id, 'referred_id', NEW.user_id)
  );

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

DROP TRIGGER IF EXISTS transactions_settle_referral ON transactions;
CREATE TRIGGER transactions_settle_referral
  AFTER INSERT ON transactions
  FOR EACH ROW EXECUTE FUNCTION settle_referral_reward();

-- Earning transactions must come from server-side RPCs. Preserve admin adjustments.
DROP POLICY IF EXISTS "insert_own_tx" ON transactions;
REVOKE INSERT ON transactions FROM authenticated;
CREATE POLICY "admin_insert_transactions" ON transactions FOR INSERT
  TO authenticated
  WITH CHECK (EXISTS (SELECT 1 FROM admin_users WHERE user_id = auth.uid()));

CREATE OR REPLACE FUNCTION get_referral_dashboard()
RETURNS jsonb AS $$
DECLARE
  v_user_id uuid := auth.uid();
BEGIN
  RETURN jsonb_build_object(
    'total_referrals', (SELECT count(*) FROM referrals WHERE referrer_id = v_user_id),
    'active_referrals', (SELECT count(*) FROM referrals WHERE referrer_id = v_user_id AND status = 'completed'),
    'fcx_earned', COALESCE((SELECT sum(amount) FROM transactions WHERE user_id = v_user_id AND type = 'referral'), 0),
    'ledger', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', t.id,
        'amount', t.amount,
        'description', t.description,
        'created_at', t.created_at
      ) ORDER BY t.created_at DESC)
      FROM transactions t
      WHERE t.user_id = v_user_id AND t.type = 'referral'
    ), '[]'::jsonb),
    'referrals', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'id', r.id,
        'referred_id', r.referred_id,
        'first_name', p.first_name,
        'last_name', p.last_name,
        'username', p.username,
        'joined_at', r.created_at,
        'status', r.status,
        'reward', CASE WHEN r.status = 'completed' THEN r.referrer_reward ELSE 0 END
      ) ORDER BY r.created_at DESC)
      FROM referrals r JOIN profiles p ON p.id = r.referred_id
      WHERE r.referrer_id = v_user_id
    ), '[]'::jsonb)
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER STABLE SET search_path = public;

REVOKE EXECUTE ON FUNCTION process_referral(uuid, text) FROM PUBLIC, authenticated, anon;
GRANT EXECUTE ON FUNCTION process_referral(uuid, text) TO service_role;
GRANT EXECUTE ON FUNCTION get_referral_dashboard() TO authenticated;

-- -----------------------------------------------------------------------------
-- 20260819010000_task_banner_storage.sql
-- -----------------------------------------------------------------------------
-- Storage for creator-uploaded sponsored task banners.
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
  'task-banners',
  'task-banners',
  true,
  5242880,
  ARRAY['image/png', 'image/jpeg', 'image/webp']
)
ON CONFLICT (id) DO UPDATE SET
  public = EXCLUDED.public,
  file_size_limit = EXCLUDED.file_size_limit,
  allowed_mime_types = EXCLUDED.allowed_mime_types;

DROP POLICY IF EXISTS "Public can view task banners" ON storage.objects;
CREATE POLICY "Public can view task banners"
  ON storage.objects FOR SELECT
  USING (bucket_id = 'task-banners');

DROP POLICY IF EXISTS "Creators can upload task banners" ON storage.objects;
CREATE POLICY "Creators can upload task banners"
  ON storage.objects FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id = 'task-banners'
    AND (
      (storage.foldername(name))[1] = auth.uid()::text
      OR EXISTS (SELECT 1 FROM admin_users WHERE user_id = auth.uid())
    )
  );

-- -----------------------------------------------------------------------------
-- 20260820000000_pending_mining_ad_rewards.sql
-- -----------------------------------------------------------------------------
-- Keep mining ad rewards pending until the mining session is claimed.
CREATE OR REPLACE FUNCTION verify_ad_view(p_ad_view_id uuid, p_provider text)
RETURNS jsonb AS $$
DECLARE
  v_ad ad_views%ROWTYPE;
  v_session mining_sessions%ROWTYPE;
  v_reward numeric(20,4);
  v_boost numeric(10,4);
  v_base numeric(20,4);
  v_max_ads int;
  v_current_ads int;
BEGIN
  SELECT * INTO v_ad FROM ad_views WHERE id = p_ad_view_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Ad view not found');
  END IF;
  IF v_ad.user_id != auth.uid() THEN
    RETURN jsonb_build_object('success', false, 'error', 'Not your ad view');
  END IF;
  IF v_ad.rewarded THEN
    RETURN jsonb_build_object('success', false, 'error', 'Already rewarded');
  END IF;

  IF p_provider = 'adsgram' THEN
    UPDATE ad_views SET adsgram_verified = true WHERE id = p_ad_view_id;
  ELSIF p_provider = 'monetag' THEN
    UPDATE ad_views SET monetag_verified = true WHERE id = p_ad_view_id;
  ELSE
    RETURN jsonb_build_object('success', false, 'error', 'Invalid provider');
  END IF;

  SELECT * INTO v_ad FROM ad_views WHERE id = p_ad_view_id;

  IF v_ad.adsgram_verified AND v_ad.monetag_verified THEN
    SELECT ad_boost_multiplier, base_mining_reward, max_ads_per_session
      INTO v_boost, v_base, v_max_ads
      FROM platform_settings WHERE id = 1;

    IF v_ad.mining_session_id IS NOT NULL THEN
      SELECT * INTO v_session FROM mining_sessions WHERE id = v_ad.mining_session_id FOR UPDATE;
      v_current_ads := v_session.ads_watched;

      IF v_current_ads >= v_max_ads THEN
        RETURN jsonb_build_object('success', false, 'error', 'Maximum ads reached for this session');
      END IF;
    END IF;

    v_reward := v_boost * v_base;

    UPDATE ad_views
    SET rewarded = true, reward_amount = v_reward, verified_at = now()
    WHERE id = p_ad_view_id;

    IF v_ad.mining_session_id IS NOT NULL THEN
      UPDATE mining_sessions
      SET ads_watched = ads_watched + 1,
          boost_multiplier = boost_multiplier + v_boost,
          total_reward = base_reward * (boost_multiplier + v_boost)
      WHERE id = v_ad.mining_session_id;
    END IF;

    -- The reward remains in mining_sessions.total_reward until claim_mining.
    RETURN jsonb_build_object('success', true, 'rewarded', true, 'reward', v_reward);
  END IF;

  RETURN jsonb_build_object('success', true, 'rewarded', false, 'message', 'Waiting for second provider');
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- -----------------------------------------------------------------------------
-- 20260821000000_telegram_referral_links.sql
-- -----------------------------------------------------------------------------
-- Telegram Mini App referrals use the immutable Telegram user ID in the
-- signed start parameter: ref_<TELEGRAM_ID>.
--
-- Keep support for existing UUID/code links during the rollout, but generate
-- and prioritize Telegram-ID links going forward.
-- Drop the legacy same-signature function first because PostgreSQL does not
-- allow CREATE OR REPLACE FUNCTION to rename input parameters.
DROP FUNCTION IF EXISTS public.process_referral(uuid, text);

CREATE OR REPLACE FUNCTION process_referral(p_referred_id uuid, p_referral_identifier text)
RETURNS jsonb AS $$
DECLARE
  v_referrer profiles%ROWTYPE;
  v_referred profiles%ROWTYPE;
  v_ref_reward numeric(20,4);
  v_referral_id uuid;
  v_identifier text := NULLIF(trim(p_referral_identifier), '');
BEGIN
  IF v_identifier IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid referral link');
  END IF;

  -- Serialize attribution attempts for a user. Once attributed, the profile
  -- trigger and this guard make that identity permanent.
  SELECT * INTO v_referred FROM profiles WHERE id = p_referred_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Referred user not found');
  END IF;

  IF v_referred.referred_by IS NOT NULL OR EXISTS (
    SELECT 1 FROM referrals WHERE referred_id = p_referred_id
  ) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Already referred');
  END IF;

  -- Telegram IDs are the canonical referral identifier. Legacy identifiers
  -- remain valid for people who shared a link before this migration.
  SELECT * INTO v_referrer
  FROM profiles
  WHERE telegram_id::text = v_identifier
     OR id::text = v_identifier
     OR referral_code = v_identifier
  LIMIT 1
  FOR SHARE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid referral link');
  END IF;

  IF v_referrer.id = p_referred_id THEN
    RETURN jsonb_build_object('success', false, 'error', 'Cannot refer yourself');
  END IF;

  IF v_referrer.is_banned THEN
    RETURN jsonb_build_object('success', false, 'error', 'Referrer is unavailable');
  END IF;

  SELECT GREATEST(COALESCE(referral_reward_referrer, 0), 0)
  INTO v_ref_reward
  FROM platform_settings
  WHERE id = 1;

  IF v_ref_reward IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Referral reward is not configured');
  END IF;

  UPDATE profiles SET referred_by = v_referrer.id WHERE id = p_referred_id;

  INSERT INTO referrals (
    referrer_id, referred_id, reward_amount, referrer_reward, referred_reward, status
  ) VALUES (
    v_referrer.id, p_referred_id, v_ref_reward, v_ref_reward, 0, 'pending'
  )
  ON CONFLICT (referred_id) DO NOTHING
  RETURNING id INTO v_referral_id;

  IF v_referral_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Already referred');
  END IF;

  RETURN jsonb_build_object(
    'success', true,
    'referral_id', v_referral_id,
    'referrer_id', v_referrer.id,
    'status', 'pending'
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

REVOKE EXECUTE ON FUNCTION process_referral(uuid, text) FROM PUBLIC, authenticated, anon;
GRANT EXECUTE ON FUNCTION process_referral(uuid, text) TO service_role;

-- -----------------------------------------------------------------------------
-- 20260901010500_add_crypto_withdrawal_requests.sql
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.crypto_withdrawal_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id),
  currency text NOT NULL CHECK (currency IN ('USDT', 'USDC', 'TON')),
  network text NOT NULL,
  amount numeric(20, 8) NOT NULL CHECK (amount > 0),
  wallet_address text NOT NULL,
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'processing', 'completed', 'rejected')),
  tx_hash text,
  admin_note text,
  processed_by uuid REFERENCES public.profiles(id),
  processed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_cwr_user
  ON public.crypto_withdrawal_requests(user_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_cwr_status
  ON public.crypto_withdrawal_requests(status);

ALTER TABLE public.crypto_withdrawal_requests ENABLE ROW LEVEL SECURITY;

DO $migration$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename = 'crypto_withdrawal_requests'
      AND policyname = 'Users read own withdrawal requests'
  ) THEN
    CREATE POLICY "Users read own withdrawal requests"
      ON public.crypto_withdrawal_requests FOR SELECT
      USING (auth.uid() = user_id);
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename = 'crypto_withdrawal_requests'
      AND policyname = 'Users insert own withdrawal requests'
  ) THEN
    CREATE POLICY "Users insert own withdrawal requests"
      ON public.crypto_withdrawal_requests FOR INSERT
      WITH CHECK (auth.uid() = user_id);
  END IF;
END
$migration$;

CREATE OR REPLACE FUNCTION public.submit_withdrawal(
  p_user_id uuid,
  p_currency text,
  p_network text,
  p_amount numeric,
  p_address text
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_balance numeric;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> p_user_id THEN
    RETURN json_build_object('success', false, 'error', 'Unauthorized withdrawal request');
  END IF;

  IF p_amount IS NULL OR p_amount <= 0 THEN
    RETURN json_build_object('success', false, 'error', 'Withdrawal amount must be greater than zero');
  END IF;

  IF p_currency NOT IN ('USDT', 'USDC', 'TON') THEN
    RETURN json_build_object('success', false, 'error', 'Unsupported withdrawal currency');
  END IF;

  IF nullif(btrim(p_network), '') IS NULL OR nullif(btrim(p_address), '') IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'Network and wallet address are required');
  END IF;

  SELECT balance INTO v_balance
  FROM public.crypto_wallets
  WHERE user_id = p_user_id AND currency = p_currency
  FOR UPDATE;

  IF v_balance IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'No ' || p_currency || ' wallet found');
  END IF;

  IF v_balance < p_amount THEN
    RETURN json_build_object('success', false, 'error', 'Insufficient ' || p_currency || ' balance');
  END IF;

  UPDATE public.crypto_wallets
  SET balance = balance - p_amount,
      updated_at = now()
  WHERE user_id = p_user_id AND currency = p_currency;

  INSERT INTO public.crypto_withdrawal_requests
    (user_id, currency, network, amount, wallet_address, status)
  VALUES
    (p_user_id, p_currency, btrim(p_network), p_amount, btrim(p_address), 'pending');

  RETURN json_build_object('success', true);
END;
$function$;

REVOKE ALL ON FUNCTION public.submit_withdrawal(uuid, text, text, numeric, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.submit_withdrawal(uuid, text, text, numeric, text) FROM anon;
GRANT EXECUTE ON FUNCTION public.submit_withdrawal(uuid, text, text, numeric, text) TO authenticated;

-- Process an admin decision atomically. The request lock makes repeated or
-- concurrent decisions harmless, and rejected requests refund the exact
-- amount that was held by submit_withdrawal.
CREATE OR REPLACE FUNCTION public.process_crypto_withdrawal(
  p_request_id uuid,
  p_status text,
  p_admin_id uuid,
  p_tx_hash text DEFAULT NULL,
  p_admin_note text DEFAULT NULL
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_request public.crypto_withdrawal_requests%ROWTYPE;
  v_new_balance numeric;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.admin_users WHERE user_id = p_admin_id
  ) THEN
    RETURN json_build_object('success', false, 'error_code', 'unauthorized', 'error', 'Admin access required');
  END IF;

  IF p_status NOT IN ('completed', 'rejected') THEN
    RETURN json_build_object('success', false, 'error_code', 'invalid_status', 'error', 'Status must be completed or rejected');
  END IF;

  SELECT *
  INTO v_request
  FROM public.crypto_withdrawal_requests
  WHERE id = p_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error_code', 'not_found', 'error', 'Crypto withdrawal not found');
  END IF;

  IF v_request.status <> 'pending' THEN
    RETURN json_build_object(
      'success', false,
      'error_code', 'already_processed',
      'error', 'Withdrawal was already processed',
      'status', v_request.status
    );
  END IF;

  IF p_status = 'rejected' THEN
    UPDATE public.crypto_wallets
    SET balance = balance + v_request.amount,
        updated_at = now()
    WHERE user_id = v_request.user_id
      AND currency = v_request.currency
    RETURNING balance INTO v_new_balance;

    IF NOT FOUND THEN
      RETURN json_build_object(
        'success', false,
        'error_code', 'wallet_not_found',
        'error', 'Crypto wallet could not be restored'
      );
    END IF;
  END IF;

  UPDATE public.crypto_withdrawal_requests
  SET status = p_status,
      tx_hash = CASE WHEN p_status = 'completed' THEN nullif(btrim(p_tx_hash), '') ELSE NULL END,
      admin_note = nullif(btrim(p_admin_note), ''),
      processed_by = p_admin_id,
      processed_at = now()
  WHERE id = p_request_id;

  INSERT INTO public.wallet_audit_logs (user_id, action, details)
  VALUES (
    v_request.user_id,
    CASE WHEN p_status = 'rejected' THEN 'crypto_withdrawal_rejected' ELSE 'crypto_withdrawal_completed' END,
    jsonb_build_object(
      'withdrawal_id', v_request.id,
      'currency', v_request.currency,
      'amount', v_request.amount,
      'network', v_request.network,
      'admin_id', p_admin_id,
      'refunded_balance', CASE WHEN p_status = 'rejected' THEN v_new_balance ELSE NULL END
    )
  );

  RETURN json_build_object('success', true, 'status', p_status, 'withdrawal_id', p_request_id);
END;
$function$;

REVOKE ALL ON FUNCTION public.process_crypto_withdrawal(uuid, text, uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.process_crypto_withdrawal(uuid, text, uuid, text, text) TO service_role;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260901020000_advertiser_task_builder.sql
-- -----------------------------------------------------------------------------
-- Advertiser campaign builder configuration.
--
-- The existing sponsored_tasks columns remain the compatibility layer used by
-- older clients and by complete_task. New editor capabilities are stored in a
-- versioned JSON document so category/platform options can grow without
-- repeatedly changing the task table.

ALTER TABLE public.sponsored_tasks
  ADD COLUMN IF NOT EXISTS task_config jsonb NOT NULL DEFAULT '{}'::jsonb;

-- The builder uses this state while an advertiser's task waits for review.
ALTER TABLE public.sponsored_tasks
  DROP CONSTRAINT IF EXISTS sponsored_tasks_status_check;

ALTER TABLE public.sponsored_tasks
  ADD CONSTRAINT sponsored_tasks_status_check
  CHECK (status = ANY (ARRAY[
    'draft'::text,
    'pending_approval'::text,
    'active'::text,
    'paused'::text,
    'completed'::text,
    'rejected'::text
  ]));

CREATE INDEX IF NOT EXISTS idx_sponsored_tasks_task_config_gin
  ON public.sponsored_tasks USING gin (task_config);

COMMENT ON COLUMN public.sponsored_tasks.task_config IS
  'Versioned advertiser campaign configuration including platform, audience, reward and verification rules.';

-- Advertisers can manage their own tasks; admins can create, review and edit
-- tasks even when the task is not attached to an advertiser account.
DROP POLICY IF EXISTS "admin_select_tasks" ON public.sponsored_tasks;
CREATE POLICY "admin_select_tasks"
  ON public.sponsored_tasks FOR SELECT
  TO authenticated
  USING (EXISTS (
    SELECT 1 FROM public.admin_users WHERE user_id = auth.uid()
  ));

DROP POLICY IF EXISTS "admin_insert_tasks" ON public.sponsored_tasks;
CREATE POLICY "admin_insert_tasks"
  ON public.sponsored_tasks FOR INSERT
  TO authenticated
  WITH CHECK (EXISTS (
    SELECT 1 FROM public.admin_users WHERE user_id = auth.uid()
  ));

DROP POLICY IF EXISTS "admin_update_tasks" ON public.sponsored_tasks;
CREATE POLICY "admin_update_tasks"
  ON public.sponsored_tasks FOR UPDATE
  TO authenticated
  USING (EXISTS (
    SELECT 1 FROM public.admin_users WHERE user_id = auth.uid()
  ))
  WITH CHECK (EXISTS (
    SELECT 1 FROM public.admin_users WHERE user_id = auth.uid()
  ));

DROP POLICY IF EXISTS "advertiser_select_own_tasks" ON public.sponsored_tasks;
CREATE POLICY "advertiser_select_own_tasks"
  ON public.sponsored_tasks FOR SELECT
  TO authenticated
  USING (advertiser_id IN (
    SELECT id FROM public.advertisers WHERE user_id = auth.uid()
  ));

-- This is a gate, not the reward operation. complete_task remains the only
-- function that credits FCX. For new builder tasks the client must pass this
-- gate before it can call complete_task.
CREATE OR REPLACE FUNCTION public.verify_task_completion(
  p_task_id uuid,
  p_verification_data jsonb DEFAULT '{}'::jsonb
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_task public.sponsored_tasks%ROWTYPE;
  v_user_id uuid := auth.uid();
  v_config jsonb;
  v_verification jsonb;
  v_method text;
  v_threshold integer;
  v_started_at timestamptz;
  v_country_code text;
  v_device_type text;
  v_is_builder_task boolean;
  v_audience text;
  v_user_limit integer;
  v_daily_limit integer;
  v_daily_count integer;
  v_task_count integer;
  v_profile_created_at timestamptz;
BEGIN
  IF v_user_id IS NULL THEN
    RETURN json_build_object('verified', false, 'error_code', 'unauthorized', 'error', 'Authentication required');
  END IF;

  SELECT *
  INTO v_task
  FROM public.sponsored_tasks
  WHERE id = p_task_id
  FOR SHARE;

  IF NOT FOUND THEN
    RETURN json_build_object('verified', false, 'error_code', 'not_found', 'error', 'Task not found');
  END IF;

  v_config := COALESCE(v_task.task_config, '{}'::jsonb);
  v_is_builder_task := COALESCE((v_config->>'version')::integer, 0) >= 1;

  -- Old tasks are still validated and rewarded by the existing complete_task
  -- RPC. This gate only adds rules where the new builder supplied them.
  IF NOT v_is_builder_task THEN
    RETURN json_build_object('verified', true, 'legacy', true);
  END IF;

  IF v_task.status <> 'active'
     OR (v_task.starts_at IS NOT NULL AND v_task.starts_at > now())
     OR (v_task.expires_at IS NOT NULL AND v_task.expires_at < now()) THEN
    RETURN json_build_object('verified', false, 'error_code', 'unavailable', 'error', 'This task is not currently available');
  END IF;

  IF v_task.max_participants > 0 AND v_task.completed_count >= v_task.max_participants THEN
    RETURN json_build_object('verified', false, 'error_code', 'full', 'error', 'This task has reached its completion limit');
  END IF;

  IF v_task.budget > 0 AND v_task.spent + v_task.reward_amount > v_task.budget THEN
    RETURN json_build_object('verified', false, 'error_code', 'budget_exhausted', 'error', 'This task budget is exhausted');
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.task_completions
    WHERE task_id = p_task_id AND user_id = v_user_id
  ) THEN
    RETURN json_build_object('verified', false, 'error_code', 'already_completed', 'error', 'You already completed this task');
  END IF;

  v_country_code := upper(nullif(btrim(p_verification_data->>'country_code'), ''));
  IF jsonb_typeof(v_config->'targeting'->'countries') = 'array'
     AND jsonb_array_length(v_config->'targeting'->'countries') > 0
     AND (v_country_code IS NULL OR NOT (v_config->'targeting'->'countries' ? v_country_code)) THEN
    RETURN json_build_object('verified', false, 'error_code', 'country_targeting', 'error', 'This task is not available in your country');
  END IF;

  v_device_type := lower(nullif(btrim(p_verification_data->>'device_type'), ''));
  IF jsonb_typeof(v_config->'targeting'->'devices') = 'array'
     AND jsonb_array_length(v_config->'targeting'->'devices') > 0
     AND (v_device_type IS NULL OR NOT (v_config->'targeting'->'devices' ? v_device_type)) THEN
    RETURN json_build_object('verified', false, 'error_code', 'device_targeting', 'error', 'This task is not available on your device');
  END IF;

  v_audience := COALESCE(v_config->'targeting'->>'audience', 'all');
  SELECT created_at
  INTO v_profile_created_at
  FROM public.profiles
  WHERE id = v_user_id;

  -- "New user" means an account created within the 30 days before completion.
  -- This is evaluated by the database, not by a client-supplied claim.
  IF v_audience = 'new_users' AND (v_profile_created_at IS NULL OR v_profile_created_at < now() - interval '30 days') THEN
    RETURN json_build_object('verified', false, 'error_code', 'audience_targeting', 'error', 'This task is for new users only');
  ELSIF v_audience = 'existing_users' AND v_profile_created_at >= now() - interval '30 days' THEN
    RETURN json_build_object('verified', false, 'error_code', 'audience_targeting', 'error', 'This task is for existing users only');
  END IF;

  v_user_limit := NULLIF(v_config->'targeting'->>'user_limit', '')::integer;
  IF v_user_limit IS NOT NULL AND v_user_limit > 0 THEN
    SELECT count(*) INTO v_task_count
    FROM public.task_completions
    WHERE task_id = p_task_id;
    IF v_task_count >= v_user_limit THEN
      RETURN json_build_object('verified', false, 'error_code', 'user_limit', 'error', 'This task audience limit has been reached');
    END IF;
  END IF;

  v_daily_limit := NULLIF(v_config->'reward'->>'daily_user_limit', '')::integer;
  IF v_daily_limit IS NOT NULL AND v_daily_limit > 0 THEN
    SELECT count(*) INTO v_daily_count
    FROM public.task_completions
    WHERE user_id = v_user_id
      AND created_at >= date_trunc('day', now());
    IF v_daily_count >= v_daily_limit THEN
      RETURN json_build_object('verified', false, 'error_code', 'daily_user_limit', 'error', 'You have reached the daily limit for this campaign');
    END IF;
  END IF;

  v_verification := COALESCE(v_config->'verification', '{}'::jsonb);
  v_method := COALESCE(v_verification->>'method', v_task.verification_method::text, 'automatic');

  IF v_method = 'secret_code' THEN
    IF nullif(btrim(p_verification_data->>'secret_code'), '') IS NULL
       OR btrim(p_verification_data->>'secret_code') <> COALESCE(v_verification->>'secret_code', v_task.secret_code) THEN
      RETURN json_build_object('verified', false, 'error_code', 'invalid_secret_code', 'error', 'The secret code is incorrect');
    END IF;
  ELSIF v_method IN ('screenshot_proof', 'manual') THEN
    IF nullif(btrim(p_verification_data->>'proof_url'), '') IS NULL
       AND nullif(btrim(p_verification_data->>'screenshot_url'), '') IS NULL THEN
      RETURN json_build_object('verified', false, 'error_code', 'proof_required', 'error', 'Proof is required and will be reviewed');
    END IF;
    RETURN json_build_object('verified', false, 'pending_review', true, 'error_code', 'pending_review', 'error', 'Proof submitted for review');
  ELSIF v_method = 'postback' THEN
    IF p_verification_data->>'postback_token' IS NULL THEN
      RETURN json_build_object('verified', false, 'error_code', 'postback_pending', 'error', 'This task is waiting for provider confirmation');
    END IF;
  ELSIF v_method IN ('completion_threshold', 'automatic') THEN
    v_threshold := GREATEST(0, LEAST(86400, COALESCE((v_verification->>'completion_threshold_seconds')::integer, 0)));
    IF v_threshold > 0 THEN
      BEGIN
        v_started_at := (p_verification_data->>'started_at')::timestamptz;
      EXCEPTION WHEN others THEN
        v_started_at := NULL;
      END;
      IF v_started_at IS NULL OR v_started_at > now() OR extract(epoch FROM (now() - v_started_at)) < v_threshold THEN
        RETURN json_build_object('verified', false, 'error_code', 'threshold_not_met', 'error', 'Watch the task for the required amount of time');
      END IF;
    END IF;
  END IF;

  RETURN json_build_object('verified', true, 'method', v_method);
END;
$function$;

REVOKE ALL ON FUNCTION public.verify_task_completion(uuid, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.verify_task_completion(uuid, jsonb) TO authenticated;

-- Defense in depth: complete_task is an existing RPC and may be called by
-- older clients. Enforce builder verification again at the row/reward boundary
-- so a caller cannot bypass the verifier by invoking complete_task directly.
CREATE OR REPLACE FUNCTION public.enforce_builder_task_verification()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_config jsonb;
  v_verification jsonb;
  v_method text;
  v_threshold integer;
  v_started_at timestamptz;
  v_data jsonb := COALESCE(NEW.verification_data, '{}'::jsonb);
BEGIN
  SELECT COALESCE(task_config, '{}'::jsonb)
  INTO v_config
  FROM public.sponsored_tasks
  WHERE id = NEW.task_id;

  IF COALESCE((v_config->>'version')::integer, 0) < 1 THEN
    RETURN NEW;
  END IF;

  v_verification := COALESCE(v_config->'verification', '{}'::jsonb);
  v_method := COALESCE(v_verification->>'method', 'automatic');

  IF v_method IN ('screenshot_proof', 'manual') THEN
    RAISE EXCEPTION 'Screenshot proof tasks must be approved before reward crediting';
  END IF;

  IF v_method = 'secret_code'
     AND nullif(btrim(v_data->>'secret_code'), '') IS DISTINCT FROM nullif(btrim(v_verification->>'secret_code'), '') THEN
    RAISE EXCEPTION 'Invalid task secret code';
  END IF;

  IF v_method IN ('completion_threshold', 'automatic') THEN
    v_threshold := GREATEST(0, LEAST(86400, COALESCE((v_verification->>'completion_threshold_seconds')::integer, 0)));
    IF v_threshold > 0 THEN
      BEGIN
        v_started_at := (v_data->>'started_at')::timestamptz;
      EXCEPTION WHEN others THEN
        v_started_at := NULL;
      END;
      IF v_started_at IS NULL
         OR v_started_at > now()
         OR extract(epoch FROM (now() - v_started_at)) < v_threshold THEN
        RAISE EXCEPTION 'Task completion threshold has not been met';
      END IF;
    END IF;
  END IF;

  IF v_method = 'postback' AND nullif(btrim(v_data->>'postback_token'), '') IS NULL THEN
    RAISE EXCEPTION 'Provider postback confirmation is required';
  END IF;

  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS enforce_builder_task_verification ON public.task_completions;
CREATE TRIGGER enforce_builder_task_verification
  BEFORE INSERT ON public.task_completions
  FOR EACH ROW
  EXECUTE FUNCTION public.enforce_builder_task_verification();

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260902090000_repair_crypto_withdrawal_processor.sql
-- -----------------------------------------------------------------------------
-- Restore the atomic admin processor if the original crypto withdrawal
-- migration was recorded without installing its function definition.
CREATE OR REPLACE FUNCTION public.process_crypto_withdrawal(
  p_request_id uuid,
  p_status text,
  p_admin_id uuid,
  p_tx_hash text DEFAULT NULL,
  p_admin_note text DEFAULT NULL
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_request public.crypto_withdrawal_requests%ROWTYPE;
  v_new_balance numeric;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.admin_users WHERE user_id = p_admin_id
  ) THEN
    RETURN json_build_object(
      'success', false,
      'error_code', 'unauthorized',
      'error', 'Admin access required'
    );
  END IF;

  IF p_status NOT IN ('completed', 'rejected') THEN
    RETURN json_build_object(
      'success', false,
      'error_code', 'invalid_status',
      'error', 'Status must be completed or rejected'
    );
  END IF;

  SELECT *
  INTO v_request
  FROM public.crypto_withdrawal_requests
  WHERE id = p_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object(
      'success', false,
      'error_code', 'not_found',
      'error', 'Crypto withdrawal not found'
    );
  END IF;

  IF v_request.status <> 'pending' THEN
    RETURN json_build_object(
      'success', false,
      'error_code', 'already_processed',
      'error', 'Withdrawal was already processed',
      'status', v_request.status
    );
  END IF;

  IF p_status = 'rejected' THEN
    UPDATE public.crypto_wallets
    SET balance = balance + v_request.amount,
        updated_at = now()
    WHERE user_id = v_request.user_id
      AND currency = v_request.currency
    RETURNING balance INTO v_new_balance;

    IF NOT FOUND THEN
      RETURN json_build_object(
        'success', false,
        'error_code', 'wallet_not_found',
        'error', 'Crypto wallet could not be restored'
      );
    END IF;
  END IF;

  UPDATE public.crypto_withdrawal_requests
  SET status = p_status,
      tx_hash = CASE
        WHEN p_status = 'completed' THEN nullif(btrim(p_tx_hash), '')
        ELSE NULL
      END,
      admin_note = nullif(btrim(p_admin_note), ''),
      processed_by = p_admin_id,
      processed_at = now()
  WHERE id = p_request_id;

  INSERT INTO public.wallet_audit_logs (user_id, action, details)
  VALUES (
    v_request.user_id,
    CASE
      WHEN p_status = 'rejected' THEN 'crypto_withdrawal_rejected'
      ELSE 'crypto_withdrawal_completed'
    END,
    jsonb_build_object(
      'withdrawal_id', v_request.id,
      'currency', v_request.currency,
      'amount', v_request.amount,
      'network', v_request.network,
      'admin_id', p_admin_id,
      'refunded_balance', CASE
        WHEN p_status = 'rejected' THEN v_new_balance
        ELSE NULL
      END
    )
  );

  RETURN json_build_object(
    'success', true,
    'status', p_status,
    'withdrawal_id', p_request_id
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.process_crypto_withdrawal(uuid, text, uuid, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.process_crypto_withdrawal(uuid, text, uuid, text, text)
  TO service_role;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260902100000_repair_advertiser_task_policies.sql
-- -----------------------------------------------------------------------------
-- Ensure advertisers can see drafts and pending-review tasks after saving them.
-- The original task read policy intentionally exposes only participant-visible
-- statuses, so advertiser-owned management views need their own policy.
DROP POLICY IF EXISTS "advertiser_select_own_tasks" ON public.sponsored_tasks;

CREATE POLICY "advertiser_select_own_tasks"
  ON public.sponsored_tasks FOR SELECT
  TO authenticated
  USING (advertiser_id IN (
    SELECT id FROM public.advertisers WHERE user_id = auth.uid()
  ));

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260902110000_bonus_codes.sql
-- -----------------------------------------------------------------------------
-- Bonus codes
-- A bonus redemption is intentionally a single database transaction:
-- lock the code, validate the user, update the wallet, record the claim,
-- increment the aggregate counter, and write the shared bonus ledger entry.

create table if not exists public.bonus_codes (
  id uuid primary key default gen_random_uuid(),
  code text not null,
  code_normalized text generated always as (
    upper(regexp_replace(trim(code), '\s+', '', 'g'))
  ) stored,
  reward_amount numeric(20, 4) not null check (reward_amount > 0),
  max_claims integer not null check (max_claims > 0),
  total_claims integer not null default 0 check (total_claims >= 0),
  max_claims_per_user integer not null default 1 check (max_claims_per_user > 0),
  starts_at timestamptz not null default now(),
  expires_at timestamptz not null,
  status text not null default 'active' check (status in ('active', 'inactive', 'expired')),
  description text,
  minimum_account_age_days integer not null default 0 check (minimum_account_age_days >= 0),
  minimum_user_level integer not null default 1 check (minimum_user_level >= 1),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint bonus_codes_dates_check check (starts_at < expires_at),
  constraint bonus_codes_claim_count_check check (total_claims <= max_claims),
  constraint bonus_codes_code_unique unique (code_normalized)
);

create table if not exists public.bonus_code_claims (
  id uuid primary key default gen_random_uuid(),
  bonus_code_id uuid not null references public.bonus_codes(id) on delete restrict,
  user_id uuid not null references public.profiles(id) on delete cascade,
  code text not null,
  reward_amount numeric(20, 4) not null check (reward_amount > 0),
  claim_number integer not null default 1 check (claim_number > 0),
  claimed_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  constraint bonus_code_claims_user_sequence_unique
    unique (bonus_code_id, user_id, claim_number)
);

create index if not exists bonus_codes_status_expires_idx
  on public.bonus_codes(status, expires_at);
create index if not exists bonus_code_claims_code_idx
  on public.bonus_code_claims(bonus_code_id, claimed_at desc);
create index if not exists bonus_code_claims_user_idx
  on public.bonus_code_claims(user_id, claimed_at desc);

alter table public.bonus_codes enable row level security;
alter table public.bonus_code_claims enable row level security;

drop policy if exists "Admins can read bonus codes" on public.bonus_codes;
create policy "Admins can read bonus codes"
  on public.bonus_codes for select to authenticated
  using (exists (
    select 1 from public.admin_users
    where admin_users.user_id = auth.uid()
  ));

drop policy if exists "Admins can create bonus codes" on public.bonus_codes;
create policy "Admins can create bonus codes"
  on public.bonus_codes for insert to authenticated
  with check (exists (
    select 1 from public.admin_users
    where admin_users.user_id = auth.uid()
  ));

drop policy if exists "Admins can update bonus codes" on public.bonus_codes;
create policy "Admins can update bonus codes"
  on public.bonus_codes for update to authenticated
  using (exists (
    select 1 from public.admin_users
    where admin_users.user_id = auth.uid()
  ))
  with check (exists (
    select 1 from public.admin_users
    where admin_users.user_id = auth.uid()
  ));

drop policy if exists "Admins can delete bonus codes" on public.bonus_codes;
create policy "Admins can delete bonus codes"
  on public.bonus_codes for delete to authenticated
  using (exists (
    select 1 from public.admin_users
    where admin_users.user_id = auth.uid()
  ));

drop policy if exists "Users can read their bonus claims" on public.bonus_code_claims;
create policy "Users can read their bonus claims"
  on public.bonus_code_claims for select to authenticated
  using (
    user_id = auth.uid()
    or exists (
      select 1 from public.admin_users
      where admin_users.user_id = auth.uid()
    )
  );

revoke all on public.bonus_codes from anon;
revoke all on public.bonus_code_claims from anon;
grant select, insert, update, delete on public.bonus_codes to authenticated;
grant select on public.bonus_code_claims to authenticated;

create or replace function public.redeem_bonus_code(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $function$
declare
  v_user_id uuid := auth.uid();
  v_code public.bonus_codes%rowtype;
  v_profile public.profiles%rowtype;
  v_user_claims integer;
  v_claim_number integer;
  v_new_balance numeric(20, 4);
  v_normalized_code text := upper(regexp_replace(trim(coalesce(p_code, '')), '\s+', '', 'g'));
begin
  if v_user_id is null or v_normalized_code = '' then
    return jsonb_build_object(
      'success', false,
      'error_code', 'invalid_code',
      'error', 'Enter a valid bonus code'
    );
  end if;

  select *
  into v_code
  from public.bonus_codes
  where code_normalized = v_normalized_code
  for update;

  if not found then
    return jsonb_build_object(
      'success', false,
      'error_code', 'invalid_code',
      'error', 'This bonus code is not valid'
    );
  end if;

  if v_code.status = 'expired' or v_code.expires_at <= now() then
    return jsonb_build_object(
      'success', false,
      'error_code', 'expired',
      'error', 'This bonus code has expired'
    );
  end if;

  if v_code.status <> 'active' then
    return jsonb_build_object(
      'success', false,
      'error_code', 'inactive',
      'error', 'This bonus code is inactive'
    );
  end if;

  if v_code.starts_at > now() then
    return jsonb_build_object(
      'success', false,
      'error_code', 'not_started',
      'error', 'This bonus code is not available yet'
    );
  end if;

  if v_code.total_claims >= v_code.max_claims then
    return jsonb_build_object(
      'success', false,
      'error_code', 'limit_reached',
      'error', 'This bonus code has reached its claim limit'
    );
  end if;

  select *
  into v_profile
  from public.profiles
  where id = v_user_id
  for update;

  if not found then
    return jsonb_build_object(
      'success', false,
      'error_code', 'profile_not_found',
      'error', 'Your FaucetX profile could not be found'
    );
  end if;

  select count(*)::integer
  into v_user_claims
  from public.bonus_code_claims
  where bonus_code_id = v_code.id
    and user_id = v_user_id;

  if v_user_claims >= v_code.max_claims_per_user then
    return jsonb_build_object(
      'success', false,
      'error_code', case when v_code.max_claims_per_user = 1 then 'already_used' else 'user_limit_reached' end,
      'error', case when v_code.max_claims_per_user = 1
        then 'You have already used this bonus code'
        else 'You have reached your claim limit for this bonus code'
      end
    );
  end if;

  if v_code.minimum_account_age_days > 0
     and v_profile.created_at + make_interval(days => v_code.minimum_account_age_days) > now() then
    return jsonb_build_object(
      'success', false,
      'error_code', 'account_too_new',
      'error', format('Your account must be at least %s days old', v_code.minimum_account_age_days)
    );
  end if;

  if coalesce(v_profile.mining_level, 1) < v_code.minimum_user_level then
    return jsonb_build_object(
      'success', false,
      'error_code', 'level_required',
      'error', format('You need to reach level %s to use this code', v_code.minimum_user_level)
    );
  end if;

  v_claim_number := v_user_claims + 1;

  update public.profiles
  set wallet_balance = wallet_balance + v_code.reward_amount,
      total_earned = total_earned + v_code.reward_amount,
      updated_at = now()
  where id = v_user_id
  returning wallet_balance into v_new_balance;

  insert into public.bonus_code_claims (
    bonus_code_id, user_id, code, reward_amount, claim_number
  )
  values (
    v_code.id, v_user_id, v_code.code_normalized, v_code.reward_amount, v_claim_number
  );

  update public.bonus_codes
  set total_claims = total_claims + 1,
      updated_at = now()
  where id = v_code.id;

  insert into public.transactions (
    user_id, type, amount, balance_after, description, reference_id, metadata
  )
  values (
    v_user_id,
    'bonus',
    v_code.reward_amount,
    v_new_balance,
    'Bonus code: ' || v_code.code_normalized,
    v_code.id,
    jsonb_build_object(
      'bonus_code_id', v_code.id,
      'code', v_code.code_normalized,
      'claim_number', v_claim_number
    )
  );

  return jsonb_build_object(
    'success', true,
    'code', v_code.code_normalized,
    'reward', v_code.reward_amount,
    'new_balance', v_new_balance,
    'claim_number', v_claim_number
  );
end;
$function$;

revoke all on function public.redeem_bonus_code(text) from public;
revoke all on function public.redeem_bonus_code(text) from anon;
grant execute on function public.redeem_bonus_code(text) to authenticated;

-- -----------------------------------------------------------------------------
-- 20260902112000_bonus_code_claim_guard.sql
-- -----------------------------------------------------------------------------
-- Keep the default one-claim-per-user invariant explicit while allowing
-- sequenced repeat claims only when max_claims_per_user is raised by an admin.
create unique index if not exists bonus_code_claims_one_per_user_guard
  on public.bonus_code_claims (bonus_code_id, user_id)
  where claim_number = 1;

-- -----------------------------------------------------------------------------
-- 20260902130000_fix_admin_users_policy_recursion.sql
-- -----------------------------------------------------------------------------
-- Avoid recursively querying admin_users from its own SELECT policy.
-- Other admin-gated policies can safely check this table once authenticated
-- users are limited to reading only the row matching their own auth identity.

drop policy if exists "select_admin_if_admin" on public.admin_users;

create policy "select_admin_if_admin"
  on public.admin_users
  for select
  to authenticated
  using (user_id = auth.uid());

-- -----------------------------------------------------------------------------
-- 20260903110000_referrals_require_full_mining_ads.sql
-- -----------------------------------------------------------------------------
-- A referred user becomes active only after completing every mining ad boost
-- allowed by the current platform setting in a single mining session.

drop trigger if exists transactions_settle_referral on public.transactions;

create or replace function public.settle_referral_after_full_mining_ads()
returns trigger
language plpgsql
security definer
set search_path = public
as $function$
declare
  v_max_ads integer;
  v_referral public.referrals%rowtype;
  v_new_balance numeric(20, 4);
begin
  select max_ads_per_session
  into v_max_ads
  from public.platform_settings
  where id = 1;

  if v_max_ads is null
     or v_max_ads <= 0
     or new.ads_watched < v_max_ads
     or old.ads_watched >= v_max_ads then
    return new;
  end if;

  select *
  into v_referral
  from public.referrals
  where referred_id = new.user_id
    and status = 'pending'
  for update;

  if not found then
    return new;
  end if;

  update public.profiles
  set wallet_balance = wallet_balance + v_referral.referrer_reward,
      total_earned = total_earned + v_referral.referrer_reward,
      referral_count = referral_count + 1
  where id = v_referral.referrer_id
  returning wallet_balance into v_new_balance;

  update public.referrals
  set status = 'completed',
      rewarded_at = now()
  where id = v_referral.id;

  insert into public.transactions (
    user_id,
    type,
    amount,
    balance_after,
    description,
    reference_id,
    metadata
  ) values (
    v_referral.referrer_id,
    'referral',
    v_referral.referrer_reward,
    v_new_balance,
    'Referral reward: full mining ad boost completed',
    v_referral.id,
    jsonb_build_object(
      'referred_id', new.user_id,
      'mining_session_id', new.id,
      'required_ads', v_max_ads,
      'ads_watched', new.ads_watched
    )
  );

  return new;
end;
$function$;

drop trigger if exists mining_sessions_settle_referral on public.mining_sessions;
create trigger mining_sessions_settle_referral
  after update of ads_watched on public.mining_sessions
  for each row
  when (new.ads_watched > old.ads_watched)
  execute function public.settle_referral_after_full_mining_ads();


-- -----------------------------------------------------------------------------
-- 20260903130000_allow_task_deletion.sql
-- -----------------------------------------------------------------------------
-- Allow task owners and admins to permanently remove sponsored tasks.
-- Deleting a task also removes its task_completions through the existing
-- sponsored_tasks -> task_completions cascade.

DROP POLICY IF EXISTS "admin_delete_tasks" ON public.sponsored_tasks;
CREATE POLICY "admin_delete_tasks"
  ON public.sponsored_tasks FOR DELETE
  TO authenticated
  USING (EXISTS (
    SELECT 1
    FROM public.admin_users
    WHERE user_id = auth.uid()
  ));

DROP POLICY IF EXISTS "advertiser_delete_own_tasks" ON public.sponsored_tasks;
CREATE POLICY "advertiser_delete_own_tasks"
  ON public.sponsored_tasks FOR DELETE
  TO authenticated
  USING (advertiser_id IN (
    SELECT id
    FROM public.advertisers
    WHERE user_id = auth.uid()
  ));

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20260904030000_task_completion_sessions.sql
-- -----------------------------------------------------------------------------
-- Server-authoritative task completion sessions.  Rewards remain in the
-- existing task_completions ledger; sessions only control how a row gets there.

ALTER TABLE public.task_completions
  ADD COLUMN IF NOT EXISTS repeat_number integer NOT NULL DEFAULT 1;

DO $$
DECLARE
  v_constraint text;
BEGIN
  -- The original ledger key was (user_id, task_id).  Remove only unique
  -- constraints with precisely those two columns, leaving primary keys alone.
  FOR v_constraint IN
    SELECT c.conname
    FROM pg_constraint c
    WHERE c.conrelid = 'public.task_completions'::regclass
      AND c.contype = 'u'
      AND (SELECT array_agg(a.attname ORDER BY x.n)
           FROM unnest(c.conkey) WITH ORDINALITY AS x(attnum, n)
           JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = x.attnum)
          = ARRAY['user_id', 'task_id']::name[]
  LOOP
    EXECUTE format('ALTER TABLE public.task_completions DROP CONSTRAINT %I', v_constraint);
  END LOOP;
END $$;

ALTER TABLE public.task_completions
  DROP CONSTRAINT IF EXISTS task_completions_user_task_repeat_key;
ALTER TABLE public.task_completions
  ADD CONSTRAINT task_completions_user_task_repeat_key
  UNIQUE (user_id, task_id, repeat_number);

CREATE TABLE IF NOT EXISTS public.task_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  task_id uuid NOT NULL REFERENCES public.sponsored_tasks(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  status text NOT NULL DEFAULT 'in_progress'
    CHECK (status IN ('in_progress','verification','verification_failed','pending_review','verified','rewarded','rejected','expired')),
  country_code text,
  device_type text,
  started_at timestamptz NOT NULL DEFAULT now(),
  action_opened_at timestamptz,
  expires_at timestamptz,
  verification_started_at timestamptz,
  verified_at timestamptz,
  rewarded_at timestamptz,
  proof_url text,
  attempt_count integer NOT NULL DEFAULT 0 CHECK (attempt_count >= 0),
  last_error text,
  last_error_code text,
  verification_data jsonb NOT NULL DEFAULT '{}'::jsonb,
  completion_id uuid REFERENCES public.task_completions(id),
  repeat_number integer NOT NULL DEFAULT 1 CHECK (repeat_number > 0),
  review_note text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, task_id, repeat_number)
);
ALTER TABLE public.task_sessions ADD COLUMN IF NOT EXISTS review_note text;

CREATE TABLE IF NOT EXISTS public.task_verification_attempts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  session_id uuid NOT NULL REFERENCES public.task_sessions(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  method text NOT NULL,
  submitted_data jsonb NOT NULL DEFAULT '{}'::jsonb,
  success boolean NOT NULL DEFAULT false,
  status text NOT NULL,
  error_code text,
  error text,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.task_provider_confirmations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  session_id uuid NOT NULL REFERENCES public.task_sessions(id) ON DELETE CASCADE,
  external_event_id text NOT NULL,
  payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  confirmed_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (external_event_id)
);

CREATE INDEX IF NOT EXISTS idx_task_sessions_user_created ON public.task_sessions(user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_task_sessions_task_status ON public.task_sessions(task_id, status);
CREATE INDEX IF NOT EXISTS idx_task_verification_attempts_session ON public.task_verification_attempts(session_id, created_at DESC);

ALTER TABLE public.task_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.task_verification_attempts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.task_provider_confirmations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.task_completions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS task_sessions_select_own_or_admin ON public.task_sessions;
CREATE POLICY task_sessions_select_own_or_admin ON public.task_sessions FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid()));
DROP POLICY IF EXISTS task_attempts_select_own_or_admin ON public.task_verification_attempts;
CREATE POLICY task_attempts_select_own_or_admin ON public.task_verification_attempts FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid()));
DROP POLICY IF EXISTS task_provider_confirmations_select_admin ON public.task_provider_confirmations;
CREATE POLICY task_provider_confirmations_select_admin ON public.task_provider_confirmations FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid()));
DROP POLICY IF EXISTS task_completions_select_own_or_admin ON public.task_completions;
CREATE POLICY task_completions_select_own_or_admin ON public.task_completions FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid()));

-- Remove common legacy direct-write policies and deny ledger writes at the
-- privilege layer. SECURITY DEFINER reward functions are intentionally the
-- sole writer.
DROP POLICY IF EXISTS "Users can insert own task completions" ON public.task_completions;
DROP POLICY IF EXISTS "users_insert_task_completions" ON public.task_completions;
DROP POLICY IF EXISTS "task_completions_insert_own" ON public.task_completions;
DROP POLICY IF EXISTS insert_own_completions ON public.task_completions;
REVOKE INSERT, UPDATE, DELETE ON public.task_completions FROM anon, authenticated;
REVOKE INSERT, UPDATE, DELETE ON public.task_sessions, public.task_verification_attempts, public.task_provider_confirmations FROM anon, authenticated;
GRANT SELECT ON public.task_sessions, public.task_verification_attempts, public.task_completions TO authenticated;

INSERT INTO storage.buckets (id, name, public)
VALUES ('task-proofs', 'task-proofs', false)
ON CONFLICT (id) DO NOTHING;
DROP POLICY IF EXISTS task_proofs_upload_own ON storage.objects;
CREATE POLICY task_proofs_upload_own ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'task-proofs' AND (storage.foldername(name))[1] = auth.uid()::text);
DROP POLICY IF EXISTS task_proofs_read_own ON storage.objects;
CREATE POLICY task_proofs_read_own ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'task-proofs' AND (storage.foldername(name))[1] = auth.uid()::text);
DROP POLICY IF EXISTS task_proofs_read_admin ON storage.objects;
CREATE POLICY task_proofs_read_admin ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'task-proofs' AND EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid()));

DROP TRIGGER IF EXISTS enforce_builder_task_verification ON public.task_completions;
DROP FUNCTION IF EXISTS public.enforce_builder_task_verification();

CREATE SCHEMA IF NOT EXISTS private;

CREATE OR REPLACE FUNCTION private.task_result(
  p_success boolean, p_status text, p_reward numeric DEFAULT 0, p_balance numeric DEFAULT NULL,
  p_error text DEFAULT NULL, p_code text DEFAULT NULL, p_pending boolean DEFAULT false,
  p_can_proof boolean DEFAULT false, p_session public.task_sessions DEFAULT NULL
) RETURNS json
LANGUAGE sql STABLE SET search_path = public, private AS $$
  SELECT json_build_object('success', p_success, 'status', p_status, 'reward', COALESCE(p_reward, 0),
    'new_balance', p_balance, 'error', p_error, 'error_code', p_code,
    'pending_review', p_pending, 'can_submit_proof', p_can_proof,
    'session', CASE WHEN p_session IS NULL THEN NULL ELSE row_to_json(p_session) END)
$$;

CREATE OR REPLACE FUNCTION private.task_eligibility(
  p_session public.task_sessions, p_task public.sponsored_tasks, p_profile public.profiles
) RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, private AS $$
DECLARE v_limit integer; v_daily integer; v_count integer; v_audience text;
BEGIN
  IF p_profile.id IS NULL OR p_profile.is_banned THEN RETURN 'profile_ineligible'; END IF;
  IF p_task.status <> 'active' OR (p_task.starts_at IS NOT NULL AND p_task.starts_at > now()) OR (p_task.expires_at IS NOT NULL AND p_task.expires_at < now()) THEN RETURN 'unavailable'; END IF;
  IF p_task.max_participants > 0 AND p_task.completed_count >= p_task.max_participants THEN RETURN 'full'; END IF;
  IF p_task.budget > 0 AND p_task.spent + p_task.reward_amount > p_task.budget THEN RETURN 'budget_exhausted'; END IF;
  IF jsonb_typeof(p_task.task_config->'targeting'->'countries')='array' AND jsonb_array_length(p_task.task_config->'targeting'->'countries')>0
     AND (p_session.country_code IS NULL OR NOT (p_task.task_config->'targeting'->'countries' ? p_session.country_code)) THEN RETURN 'country_targeting'; END IF;
  IF jsonb_typeof(p_task.task_config->'targeting'->'devices')='array' AND jsonb_array_length(p_task.task_config->'targeting'->'devices')>0
     AND (p_session.device_type IS NULL OR NOT (p_task.task_config->'targeting'->'devices' ? p_session.device_type)) THEN RETURN 'device_targeting'; END IF;
  v_audience:=COALESCE(p_task.task_config->'targeting'->>'audience','all');
  IF v_audience='new_users' AND p_profile.created_at < now()-interval '30 days' THEN RETURN 'audience_targeting'; END IF;
  IF v_audience='existing_users' AND p_profile.created_at >= now()-interval '30 days' THEN RETURN 'audience_targeting'; END IF;
  BEGIN v_limit:=NULLIF(p_task.task_config->'targeting'->>'user_limit','')::integer; EXCEPTION WHEN others THEN v_limit:=NULL; END;
  IF v_limit IS NOT NULL AND v_limit>0 THEN SELECT count(*) INTO v_count FROM public.task_completions WHERE task_id=p_task.id; IF v_count>=v_limit THEN RETURN 'user_limit'; END IF; END IF;
  BEGIN v_daily:=NULLIF(p_task.task_config->'reward'->>'daily_user_limit','')::integer; EXCEPTION WHEN others THEN v_daily:=NULL; END;
  IF v_daily IS NOT NULL AND v_daily>0 THEN SELECT count(*) INTO v_count FROM public.task_completions WHERE user_id=p_session.user_id AND created_at>=date_trunc('day',now()); IF v_count>=v_daily THEN RETURN 'daily_user_limit'; END IF; END IF;
  RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION private.finalize_task_session(p_session_id uuid)
RETURNS json
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private AS $$
DECLARE
  s public.task_sessions%ROWTYPE; t public.sponsored_tasks%ROWTYPE; p public.profiles%ROWTYPE;
  v_reward numeric; v_max_repeats integer := 1; v_existing integer; v_completion uuid; v_balance numeric; v_eligibility text;
BEGIN
  SELECT * INTO s FROM public.task_sessions WHERE id = p_session_id FOR UPDATE;
  IF NOT FOUND THEN RETURN private.task_result(false, 'rejected', 0, NULL, 'Session not found', 'not_found'); END IF;
  IF s.status = 'rewarded' THEN
    SELECT wallet_balance INTO v_balance FROM public.profiles WHERE id = s.user_id;
    RETURN private.task_result(true, s.status, 0, v_balance, NULL, NULL, false, false, s);
  END IF;
  SELECT * INTO t FROM public.sponsored_tasks WHERE id = s.task_id FOR UPDATE;
  SELECT * INTO p FROM public.profiles WHERE id = s.user_id FOR UPDATE;
  IF s.status <> 'verified' THEN RETURN private.task_result(false, s.status, 0, p.wallet_balance, 'Session is not verified', 'not_verified', false, false, s); END IF;
  IF (t.expires_at IS NOT NULL AND t.expires_at < now()) OR (s.expires_at IS NOT NULL AND s.expires_at < now()) THEN
    UPDATE public.task_sessions SET status = 'expired', last_error = 'Task session expired', last_error_code = 'expired', updated_at = now() WHERE id = s.id RETURNING * INTO s;
    RETURN private.task_result(false, s.status, 0, p.wallet_balance, s.last_error, s.last_error_code, false, false, s);
  END IF;
  v_eligibility:=private.task_eligibility(s,t,p);
  IF v_eligibility IS NOT NULL THEN
    UPDATE public.task_sessions SET status='verification_failed',last_error='Task is no longer eligible for reward',last_error_code=v_eligibility,updated_at=now() WHERE id=s.id RETURNING * INTO s;
    RETURN private.task_result(false,s.status,0,p.wallet_balance,s.last_error,v_eligibility,false,false,s);
  END IF;
  IF t.max_participants > 0 AND t.completed_count >= t.max_participants THEN RETURN private.task_result(false, s.status, 0, p.wallet_balance, 'Task has reached its completion limit', 'full', false, false, s); END IF;
  v_reward := t.reward_amount;
  IF t.budget > 0 AND t.spent + v_reward > t.budget THEN RETURN private.task_result(false, s.status, 0, p.wallet_balance, 'Task budget is exhausted', 'budget_exhausted', false, false, s); END IF;
  IF COALESCE(t.task_config->'reward'->>'allow_repeats', 'false') = 'true' THEN
    BEGIN v_max_repeats := GREATEST(1, (t.task_config->'reward'->>'max_repeats')::integer); EXCEPTION WHEN others THEN v_max_repeats := 1; END;
  END IF;
  IF s.repeat_number > v_max_repeats THEN
    UPDATE public.task_sessions SET status='verification_failed',last_error='Repeat limit reached',last_error_code='repeat_limit',updated_at=now() WHERE id=s.id RETURNING * INTO s;
    RETURN private.task_result(false, s.status, 0, p.wallet_balance, s.last_error, s.last_error_code, false, false, s);
  END IF;
  SELECT count(*) INTO v_existing FROM public.task_completions WHERE user_id = s.user_id AND task_id = s.task_id;
  IF v_existing >= v_max_repeats THEN
    UPDATE public.task_sessions SET status='verification_failed',last_error='Repeat limit reached',last_error_code='repeat_limit',updated_at=now() WHERE id=s.id RETURNING * INTO s;
    RETURN private.task_result(false, s.status, 0, p.wallet_balance, s.last_error, s.last_error_code, false, false, s);
  END IF;
  INSERT INTO public.task_completions (user_id, task_id, reward_amount, verified, verification_data, repeat_number)
  VALUES (s.user_id, s.task_id, v_reward, true, s.verification_data, s.repeat_number)
  ON CONFLICT (user_id, task_id, repeat_number) DO NOTHING RETURNING id INTO v_completion;
  IF v_completion IS NULL THEN
    UPDATE public.task_sessions SET status='verification_failed',last_error='This repeat was already rewarded',last_error_code='already_completed',updated_at=now() WHERE id=s.id RETURNING * INTO s;
    RETURN private.task_result(false, s.status, 0, p.wallet_balance, s.last_error, s.last_error_code, false, false, s);
  END IF;
  UPDATE public.sponsored_tasks SET spent = spent + v_reward, completed_count = completed_count + 1 WHERE id = t.id;
  UPDATE public.profiles SET wallet_balance = wallet_balance + v_reward, total_earned = total_earned + v_reward, total_tasks_done = total_tasks_done + 1, updated_at = now() WHERE id = p.id RETURNING wallet_balance INTO v_balance;
  INSERT INTO public.transactions (user_id, type, amount, balance_after, description, reference_id, metadata)
  VALUES (s.user_id, 'task', v_reward, v_balance, 'Task reward: ' || t.title, v_completion, jsonb_build_object('task_id', t.id, 'session_id', s.id, 'repeat_number', s.repeat_number));
  UPDATE public.task_sessions SET status = 'rewarded', completion_id = v_completion, rewarded_at = now(), updated_at = now() WHERE id = s.id RETURNING * INTO s;
  RETURN private.task_result(true, s.status, v_reward, v_balance, NULL, NULL, false, false, s);
END $$;

CREATE OR REPLACE FUNCTION public.start_task_session(p_task_id uuid, p_country_code text DEFAULT NULL, p_device_type text DEFAULT NULL)
RETURNS json LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private AS $$
DECLARE u uuid := auth.uid(); t public.sponsored_tasks%ROWTYPE; s public.task_sessions%ROWTYPE; p public.profiles%ROWTYPE; n integer; mx integer := 1; v_eligibility text;
BEGIN
  IF u IS NULL THEN RETURN private.task_result(false, 'rejected', 0, NULL, 'Authentication required', 'unauthorized'); END IF;
  SELECT * INTO t FROM public.sponsored_tasks WHERE id = p_task_id FOR UPDATE;
  IF NOT FOUND THEN RETURN private.task_result(false, 'rejected', 0, NULL, 'Task is unavailable', 'unavailable'); END IF;
  SELECT * INTO p FROM public.profiles WHERE id=u FOR SHARE;
  IF NOT FOUND OR p.is_banned THEN RETURN private.task_result(false, 'rejected', 0, NULL, 'Profile is not eligible', 'profile_ineligible'); END IF;
  IF COALESCE(t.task_config->'reward'->>'allow_repeats', 'false') = 'true' THEN BEGIN mx := GREATEST(1, (t.task_config->'reward'->>'max_repeats')::integer); EXCEPTION WHEN others THEN mx := 1; END; END IF;
  SELECT COALESCE(max(repeat_number), 0) + 1 INTO n FROM public.task_completions WHERE user_id = u AND task_id = p_task_id;
  IF n > mx THEN RETURN private.task_result(false, 'rejected', 0, NULL, 'Repeat limit reached', 'repeat_limit'); END IF;
  SELECT * INTO s FROM public.task_sessions WHERE task_id=p_task_id AND user_id=u AND repeat_number=n FOR UPDATE;
  IF FOUND THEN RETURN private.task_result(true,s.status,0,NULL,NULL,NULL,s.status='pending_review',false,s); END IF;
  s.task_id:=p_task_id; s.user_id:=u; s.country_code:=upper(nullif(btrim(p_country_code),'')); s.device_type:=lower(nullif(btrim(p_device_type),''));
  v_eligibility:=private.task_eligibility(s,t,p);
  IF v_eligibility IS NOT NULL THEN RETURN private.task_result(false,'rejected',0,NULL,'Task is not available for this profile',v_eligibility); END IF;
  INSERT INTO public.task_sessions(task_id,user_id,country_code,device_type,expires_at,repeat_number) VALUES (p_task_id,u,s.country_code,s.device_type,t.expires_at,n) RETURNING * INTO s;
  RETURN private.task_result(true, s.status, 0, NULL, NULL, NULL, false, false, s);
END $$;

CREATE OR REPLACE FUNCTION public.mark_task_action_opened(p_session_id uuid)
RETURNS json LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private AS $$
DECLARE s public.task_sessions%ROWTYPE;
BEGIN
  UPDATE public.task_sessions SET action_opened_at = COALESCE(action_opened_at, now()), updated_at = now() WHERE id = p_session_id AND user_id = auth.uid() AND status = 'in_progress' RETURNING * INTO s;
  IF NOT FOUND THEN RETURN private.task_result(false, 'rejected', 0, NULL, 'Session cannot be opened', 'invalid_session'); END IF;
  RETURN private.task_result(true, s.status, 0, NULL, NULL, NULL, false, false, s);
END $$;

CREATE OR REPLACE FUNCTION public.verify_task_session(p_session_id uuid, p_verification_data jsonb DEFAULT '{}'::jsonb)
RETURNS json LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private AS $$
DECLARE s public.task_sessions%ROWTYPE; t public.sponsored_tasks%ROWTYPE; p public.profiles%ROWTYPE; m text; threshold integer := 0; ok boolean := false; code text; msg text; pending boolean := false; proof boolean := false; v_clean jsonb; v_proof text; v_eligibility text;
BEGIN
  SELECT * INTO s FROM public.task_sessions WHERE id=p_session_id AND user_id=auth.uid() FOR UPDATE;
  IF NOT FOUND THEN RETURN private.task_result(false,'rejected',0,NULL,'Session not found','not_found'); END IF;
  IF s.status='rewarded' THEN RETURN private.task_result(true,s.status,0,NULL,NULL,NULL,false,false,s); END IF;
  SELECT * INTO t FROM public.sponsored_tasks WHERE id=s.task_id FOR SHARE;
  SELECT * INTO p FROM public.profiles WHERE id=s.user_id FOR SHARE;
  v_clean:=COALESCE(p_verification_data,'{}'::jsonb) - ARRAY['secret_code','postback_token','postback_secret','secret','signature'];
  v_eligibility:=private.task_eligibility(s,t,p);
  IF v_eligibility IS NOT NULL THEN
    UPDATE public.task_sessions SET status='verification_failed',attempt_count=attempt_count+1,last_error='Task is no longer eligible',last_error_code=v_eligibility,updated_at=now() WHERE id=s.id RETURNING * INTO s;
    INSERT INTO public.task_verification_attempts(session_id,user_id,method,submitted_data,success,status,error_code,error) VALUES(s.id,s.user_id,'eligibility',v_clean,false,s.status,v_eligibility,s.last_error);
    RETURN private.task_result(false,s.status,0,NULL,s.last_error,v_eligibility,false,false,s);
  END IF;
  m := COALESCE(t.task_config->'verification'->>'method', t.verification_method::text, 'automatic');
  UPDATE public.task_sessions SET status='verification', verification_started_at=now(), verification_data=v_clean, proof_url=COALESCE(nullif(btrim(v_clean->>'proof_url'),''),proof_url), attempt_count=attempt_count+1, updated_at=now() WHERE id=s.id RETURNING * INTO s;
  IF m='secret_code' THEN ok := nullif(btrim(p_verification_data->>'secret_code'),'') IS NOT NULL AND btrim(p_verification_data->>'secret_code')=COALESCE(t.task_config->'verification'->>'secret_code',t.secret_code); IF NOT ok THEN code:='invalid_secret_code'; msg:='The secret code is incorrect'; END IF;
  ELSIF m='completion_threshold' THEN BEGIN threshold:=GREATEST(0,(t.task_config->'verification'->>'completion_threshold_seconds')::integer); EXCEPTION WHEN others THEN threshold:=0; END; ok:=s.action_opened_at IS NOT NULL AND now()-s.action_opened_at >= make_interval(secs=>threshold); IF NOT ok THEN code:='threshold_not_met'; msg:='Required completion time has not elapsed'; END IF;
  ELSIF m='postback' THEN ok:=EXISTS(SELECT 1 FROM public.task_provider_confirmations WHERE session_id=s.id); IF NOT ok THEN code:='postback_pending'; msg:='Waiting for provider confirmation'; END IF;
  ELSIF m IN ('screenshot_proof','manual','proof_upload') THEN v_proof:=COALESCE(nullif(btrim(v_clean->>'proof_url'),''),nullif(btrim(v_clean->>'screenshot_url'),'')); pending:=v_proof IS NOT NULL AND (storage.foldername(v_proof))[1]=s.user_id::text AND EXISTS(SELECT 1 FROM storage.objects WHERE bucket_id='task-proofs' AND name=v_proof); proof:=NOT pending; IF pending THEN UPDATE public.task_sessions SET status='pending_review', proof_url=v_proof, updated_at=now() WHERE id=s.id RETURNING * INTO s; ELSE code:='proof_required'; msg:='A proof object in your task-proofs folder is required'; END IF;
  ELSIF m='automatic' AND nullif(btrim(v_clean->>'proof_url'),'') IS NOT NULL THEN
    v_proof:=nullif(btrim(v_clean->>'proof_url'),'');
    pending:=(storage.foldername(v_proof))[1]=s.user_id::text
      AND EXISTS(SELECT 1 FROM storage.objects WHERE bucket_id='task-proofs' AND name=v_proof);
    proof:=NOT pending;
    IF pending THEN
      UPDATE public.task_sessions
      SET status='pending_review', proof_url=v_proof, updated_at=now()
      WHERE id=s.id RETURNING * INTO s;
      msg:='Proof submitted for review';
      code:='pending_review';
    ELSE
      code:='proof_required';
      msg:='A proof object in your task-proofs folder is required';
    END IF;
  ELSIF m='automatic' AND COALESCE(t.task_config->>'platform','')='telegram' THEN code:='external_verification_required'; msg:='Telegram tasks require external verification'; proof:=true;
  ELSIF m='automatic' THEN code:='can_submit_proof'; msg:='Automatic verification is unavailable'; proof:=true;
  ELSE code:='unsupported_verification'; msg:='Unsupported verification method'; END IF;
  INSERT INTO public.task_verification_attempts(session_id,user_id,method,submitted_data,success,status,error_code,error) VALUES(s.id,s.user_id,m,v_clean,ok,CASE WHEN ok THEN 'verified' WHEN pending THEN 'pending_review' ELSE 'verification_failed' END,code,msg);
  IF ok THEN UPDATE public.task_sessions SET status='verified',verified_at=now(),last_error=NULL,last_error_code=NULL,updated_at=now() WHERE id=s.id; RETURN private.finalize_task_session(s.id); END IF;
  IF NOT pending THEN UPDATE public.task_sessions SET status='verification_failed',last_error=msg,last_error_code=code,updated_at=now() WHERE id=s.id RETURNING * INTO s; END IF;
  RETURN private.task_result(false,s.status,0,NULL,msg,code,pending,proof,s);
END $$;

CREATE OR REPLACE FUNCTION public.verify_external_task_session(
  p_session_id uuid, p_user_id uuid, p_verified boolean, p_method text DEFAULT 'external',
  p_evidence jsonb DEFAULT '{}'::jsonb, p_error text DEFAULT NULL
) RETURNS json LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private AS $$
DECLARE s public.task_sessions%ROWTYPE; v_clean jsonb;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RETURN private.task_result(false,'rejected',0,NULL,'Service authentication required','forbidden'); END IF;
  SELECT * INTO s FROM public.task_sessions WHERE id=p_session_id AND user_id=p_user_id FOR UPDATE;
  IF NOT FOUND THEN RETURN private.task_result(false,'rejected',0,NULL,'Session not found','not_found'); END IF;
  IF s.status='rewarded' THEN RETURN private.task_result(true,s.status,0,NULL,NULL,NULL,false,false,s); END IF;
  v_clean:=COALESCE(p_evidence,'{}'::jsonb) - ARRAY['secret_code','postback_token','postback_secret','secret','signature'];
  UPDATE public.task_sessions SET attempt_count=attempt_count+1, verification_data=verification_data || v_clean, status=CASE WHEN p_verified THEN 'verified' ELSE 'verification_failed' END, verified_at=CASE WHEN p_verified THEN now() ELSE NULL END, last_error=CASE WHEN p_verified THEN NULL ELSE COALESCE(p_error,'External verification failed') END, last_error_code=CASE WHEN p_verified THEN NULL ELSE 'external_verification_failed' END, updated_at=now() WHERE id=s.id RETURNING * INTO s;
  INSERT INTO public.task_verification_attempts(session_id,user_id,method,submitted_data,success,status,error_code,error) VALUES(s.id,s.user_id,COALESCE(nullif(btrim(p_method),''),'external'),v_clean,p_verified,s.status,CASE WHEN p_verified THEN NULL ELSE 'external_verification_failed' END,CASE WHEN p_verified THEN NULL ELSE COALESCE(p_error,'External verification failed') END);
  IF p_verified THEN RETURN private.finalize_task_session(s.id); END IF;
  RETURN private.task_result(false,s.status,0,NULL,s.last_error,s.last_error_code,false,false,s);
END $$;

CREATE OR REPLACE FUNCTION public.confirm_task_postback(
  p_session_id uuid, p_external_event_id text, p_payload jsonb DEFAULT '{}'::jsonb
) RETURNS json LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private AS $$
DECLARE s public.task_sessions%ROWTYPE; t public.sponsored_tasks%ROWTYPE; m text; v_clean jsonb; v_confirmation_session uuid;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN RETURN private.task_result(false,'rejected',0,NULL,'Service authentication required','forbidden'); END IF;
  SELECT * INTO s FROM public.task_sessions WHERE id=p_session_id FOR UPDATE;
  IF NOT FOUND THEN RETURN private.task_result(false,'rejected',0,NULL,'Session not found','not_found'); END IF;
  SELECT * INTO t FROM public.sponsored_tasks WHERE id=s.task_id FOR SHARE;
  IF s.status='rewarded' THEN RETURN private.task_result(true,s.status,0,NULL,NULL,NULL,false,false,s); END IF;
  m:=COALESCE(t.task_config->'verification'->>'method',t.verification_method::text,'automatic');
  IF nullif(btrim(p_external_event_id),'') IS NULL THEN RETURN private.task_result(false,s.status,0,NULL,'External event ID is required','event_id_required',false,false,s); END IF;
  v_clean:=COALESCE(p_payload,'{}'::jsonb) - ARRAY['secret_code','postback_token','postback_secret','secret','signature'];
  SELECT session_id INTO v_confirmation_session FROM public.task_provider_confirmations WHERE external_event_id=p_external_event_id FOR UPDATE;
  IF v_confirmation_session IS NOT NULL AND v_confirmation_session <> s.id THEN RETURN private.task_result(false,s.status,0,NULL,'External event ID belongs to another session','duplicate_event_id',false,false,s); END IF;
  INSERT INTO public.task_provider_confirmations(session_id,external_event_id,payload) VALUES(s.id,p_external_event_id,v_clean) ON CONFLICT(external_event_id) DO UPDATE SET payload=EXCLUDED.payload,confirmed_at=now();
  UPDATE public.task_sessions SET attempt_count=attempt_count+1,verification_data=verification_data || v_clean,status=CASE WHEN m='postback' THEN 'verified' ELSE status END,verified_at=CASE WHEN m='postback' THEN now() ELSE verified_at END,updated_at=now() WHERE id=s.id RETURNING * INTO s;
  INSERT INTO public.task_verification_attempts(session_id,user_id,method,submitted_data,success,status,error_code,error) VALUES(s.id,s.user_id,'postback',v_clean,m='postback',CASE WHEN m='postback' THEN 'verified' ELSE s.status END,CASE WHEN m='postback' THEN NULL ELSE 'unexpected_postback' END,CASE WHEN m='postback' THEN NULL ELSE 'Task does not use postback verification' END);
  IF m='postback' THEN RETURN private.finalize_task_session(s.id); END IF;
  RETURN private.task_result(false,s.status,0,NULL,'Task does not use postback verification','unexpected_postback',false,false,s);
END $$;

CREATE OR REPLACE FUNCTION public.review_task_session(p_session_id uuid, p_approved boolean, p_note text DEFAULT NULL)
RETURNS json LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private AS $$
DECLARE s public.task_sessions%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM public.admin_users WHERE user_id=auth.uid()) THEN RETURN private.task_result(false,'rejected',0,NULL,'Administrator access required','forbidden'); END IF;
  SELECT * INTO s FROM public.task_sessions WHERE id=p_session_id FOR UPDATE;
  IF NOT FOUND THEN RETURN private.task_result(false,'rejected',0,NULL,'Session not found','not_found'); END IF;
  IF s.status <> 'pending_review' THEN RETURN private.task_result(false,s.status,0,NULL,'Session is not pending review','invalid_status',false,false,s); END IF;
  UPDATE public.task_sessions SET status=CASE WHEN p_approved THEN 'verified' ELSE 'rejected' END,verified_at=CASE WHEN p_approved THEN now() ELSE NULL END,review_note=p_note,last_error=CASE WHEN p_approved THEN NULL ELSE COALESCE(p_note,'Proof was rejected') END,last_error_code=CASE WHEN p_approved THEN NULL ELSE 'proof_rejected' END,updated_at=now() WHERE id=s.id RETURNING * INTO s;
  INSERT INTO public.task_verification_attempts(session_id,user_id,method,submitted_data,success,status,error_code,error) VALUES(s.id,s.user_id,'manual_review',jsonb_build_object('note',p_note),p_approved,s.status,CASE WHEN p_approved THEN NULL ELSE 'proof_rejected' END,CASE WHEN p_approved THEN NULL ELSE s.last_error END);
  IF p_approved THEN RETURN private.finalize_task_session(s.id); END IF;
  RETURN private.task_result(false,s.status,0,NULL,s.last_error,s.last_error_code,false,false,s);
END $$;

-- Older clients may still call this endpoint. Builder rows must use a session,
-- while a non-builder task receives a server-created, immediately verified
-- legacy session so its existing safe completion path remains available.
DROP FUNCTION IF EXISTS public.complete_task(uuid,jsonb);
CREATE OR REPLACE FUNCTION public.complete_task(p_task_id uuid, p_verification_data jsonb DEFAULT '{}'::jsonb)
RETURNS json LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, private AS $$
DECLARE u uuid:=auth.uid(); t public.sponsored_tasks%ROWTYPE; s public.task_sessions%ROWTYPE; n integer;
BEGIN
  IF u IS NULL THEN RETURN private.task_result(false,'rejected',0,NULL,'Authentication required','unauthorized'); END IF;
  SELECT * INTO t FROM public.sponsored_tasks WHERE id=p_task_id FOR SHARE;
  IF NOT FOUND THEN RETURN private.task_result(false,'rejected',0,NULL,'Task not found','not_found'); END IF;
  IF COALESCE((t.task_config->>'version')::integer,0) >= 1 THEN RETURN private.task_result(false,'rejected',0,NULL,'Start and verify a task session before completing this task','session_required'); END IF;
  IF t.verification_method::text = 'secret_code'
     AND nullif(btrim(p_verification_data->>'secret_code'),'') IS DISTINCT FROM nullif(btrim(t.secret_code),'') THEN
    RETURN private.task_result(false,'rejected',0,NULL,'The secret code is incorrect','invalid_secret_code');
  END IF;
  IF t.verification_method::text IN ('manual','proof_upload','screenshot_proof') THEN
    RETURN private.task_result(false,'rejected',0,NULL,'Start a task session and submit proof for review','session_required',false,true);
  END IF;
  SELECT COALESCE(max(repeat_number),0)+1 INTO n FROM public.task_completions WHERE user_id=u AND task_id=p_task_id;
  IF n > 1 THEN RETURN private.task_result(false,'rejected',0,NULL,'You already completed this task','already_completed'); END IF;
  INSERT INTO public.task_sessions(task_id,user_id,status,action_opened_at,verification_data,expires_at,repeat_number)
  VALUES(p_task_id,u,'verified',now(),COALESCE(p_verification_data,'{}'::jsonb) - ARRAY['secret_code','postback_token','postback_secret','secret','signature'],t.expires_at,n) RETURNING * INTO s;
  RETURN private.finalize_task_session(s.id);
END $$;

REVOKE ALL ON FUNCTION private.task_result(boolean,text,numeric,numeric,text,text,boolean,boolean,public.task_sessions) FROM PUBLIC;
REVOKE ALL ON FUNCTION private.task_eligibility(public.task_sessions,public.sponsored_tasks,public.profiles) FROM PUBLIC;
REVOKE ALL ON FUNCTION private.finalize_task_session(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.start_task_session(uuid,text,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.mark_task_action_opened(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.verify_task_session(uuid,jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.verify_external_task_session(uuid,uuid,boolean,text,jsonb,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.confirm_task_postback(uuid,text,jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.review_task_session(uuid,boolean,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.complete_task(uuid,jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_task_session(uuid,text,text), public.mark_task_action_opened(uuid), public.verify_task_session(uuid,jsonb), public.complete_task(uuid,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.review_task_session(uuid,boolean,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.verify_external_task_session(uuid,uuid,boolean,text,jsonb,text), public.confirm_task_postback(uuid,text,jsonb) TO service_role;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20260904040000_remove_legacy_task_completion_insert_policy.sql
-- -----------------------------------------------------------------------------
-- The live project used this additional legacy policy name. Direct completion
-- writes must remain impossible; only the atomic reward finalizer may insert.
DROP POLICY IF EXISTS insert_own_completions ON public.task_completions;
REVOKE INSERT, UPDATE, DELETE ON public.task_completions FROM anon, authenticated;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260904050000_secure_task_verification_secrets.sql
-- -----------------------------------------------------------------------------
-- Keep advertiser-configured verification credentials out of the public task
-- row. The private table is not exposed through PostgREST; only the narrowly
-- scoped SECURITY DEFINER functions below can read or update its hashes.

CREATE EXTENSION IF NOT EXISTS pgcrypto;
CREATE SCHEMA IF NOT EXISTS private;
SET search_path = public, private, extensions;

CREATE TABLE IF NOT EXISTS private.task_verification_secrets (
  task_id uuid PRIMARY KEY REFERENCES public.sponsored_tasks(id) ON DELETE CASCADE,
  secret_code_hash text,
  postback_secret_hash text,
  completion_challenge_hash text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

REVOKE ALL ON SCHEMA private FROM anon, authenticated;
REVOKE ALL ON TABLE private.task_verification_secrets FROM PUBLIC, anon, authenticated;

-- bcrypt hashes are salted and crypt() performs the password comparison
-- without ever needing to return a stored credential.
CREATE OR REPLACE FUNCTION private.hash_task_secret(p_candidate text)
RETURNS text
LANGUAGE sql
SECURITY DEFINER
SET search_path = public, private, extensions
AS $function$
  SELECT CASE
    WHEN NULLIF(btrim(p_candidate), '') IS NULL THEN NULL
    ELSE crypt(encode(digest(btrim(p_candidate), 'sha256'), 'hex'), gen_salt('bf', 12))
  END
$function$;

CREATE OR REPLACE FUNCTION private.task_secret_matches(
  p_task_id uuid,
  p_secret_kind text,
  p_candidate text
) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, extensions
AS $function$
DECLARE
  v_hash text;
BEGIN
  IF p_task_id IS NULL OR p_candidate IS NULL OR btrim(p_candidate) = '' THEN
    RETURN false;
  END IF;

  SELECT CASE p_secret_kind
    WHEN 'secret_code' THEN secret_code_hash
    WHEN 'postback_secret' THEN postback_secret_hash
    WHEN 'completion_challenge' THEN completion_challenge_hash
    ELSE NULL
  END
  INTO v_hash
  FROM private.task_verification_secrets
  WHERE task_id = p_task_id;

  RETURN v_hash IS NOT NULL
    AND crypt(encode(digest(btrim(p_candidate), 'sha256'), 'hex'), v_hash) = v_hash;
END;
$function$;

-- Migrate credentials before removing them from participant-readable rows.
INSERT INTO private.task_verification_secrets (
  task_id,
  secret_code_hash,
  postback_secret_hash,
  completion_challenge_hash
)
SELECT
  id,
  CASE
    WHEN NULLIF(btrim(COALESCE(NULLIF(btrim(task_config #>> '{verification,secret_code}'), ''), secret_code)), '') IS NULL THEN NULL
    ELSE private.hash_task_secret(COALESCE(NULLIF(btrim(task_config #>> '{verification,secret_code}'), ''), secret_code))
  END,
  CASE
    WHEN NULLIF(btrim(task_config #>> '{verification,postback_secret}'), '') IS NULL THEN NULL
    ELSE private.hash_task_secret(task_config #>> '{verification,postback_secret}')
  END,
  CASE
    WHEN NULLIF(btrim(task_config #>> '{verification,completion_challenge}'), '') IS NULL THEN NULL
    ELSE private.hash_task_secret(task_config #>> '{verification,completion_challenge}')
  END
FROM public.sponsored_tasks
WHERE NULLIF(btrim(COALESCE(NULLIF(btrim(task_config #>> '{verification,secret_code}'), ''), secret_code)), '') IS NOT NULL
   OR NULLIF(btrim(task_config #>> '{verification,postback_secret}'), '') IS NOT NULL
   OR NULLIF(btrim(task_config #>> '{verification,completion_challenge}'), '') IS NOT NULL
ON CONFLICT (task_id) DO UPDATE
SET secret_code_hash = COALESCE(EXCLUDED.secret_code_hash, private.task_verification_secrets.secret_code_hash),
    postback_secret_hash = COALESCE(EXCLUDED.postback_secret_hash, private.task_verification_secrets.postback_secret_hash),
    completion_challenge_hash = COALESCE(EXCLUDED.completion_challenge_hash, private.task_verification_secrets.completion_challenge_hash),
    updated_at = now();

UPDATE public.sponsored_tasks
SET task_config = COALESCE(task_config, '{}'::jsonb)
  #- '{verification,secret_code}'
  #- '{verification,postback_secret}'
  #- '{verification,completion_challenge}',
    secret_code = NULL
WHERE secret_code IS NOT NULL
   OR task_config #>> '{verification,secret_code}' IS NOT NULL
   OR task_config #>> '{verification,postback_secret}' IS NOT NULL
   OR task_config #>> '{verification,completion_challenge}' IS NOT NULL;

-- Defense in depth for legacy clients that still write directly to
-- sponsored_tasks. Any raw credential is hashed and removed before the row is
-- visible to a participant.
CREATE OR REPLACE FUNCTION private.capture_task_verification_secrets()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, extensions
AS $function$
DECLARE
  v_method text := COALESCE(NEW.task_config->'verification'->>'method', NEW.verification_method::text, 'automatic');
  v_secret_code text := NULLIF(btrim(COALESCE(NULLIF(btrim(NEW.task_config #>> '{verification,secret_code}'), ''), NEW.secret_code)), '');
  v_postback_secret text := NULLIF(btrim(NEW.task_config #>> '{verification,postback_secret}'), '');
  v_completion_challenge text := NULLIF(btrim(NEW.task_config #>> '{verification,completion_challenge}'), '');
  v_secret_code_hash text;
  v_postback_secret_hash text;
  v_completion_challenge_hash text;
BEGIN
  SELECT secret_code_hash, postback_secret_hash, completion_challenge_hash
  INTO v_secret_code_hash, v_postback_secret_hash, v_completion_challenge_hash
  FROM private.task_verification_secrets
  WHERE task_id = NEW.id
  FOR UPDATE;

  IF v_method = 'secret_code' AND v_secret_code IS NOT NULL THEN
    v_secret_code_hash := private.hash_task_secret(v_secret_code);
  ELSIF v_method <> 'secret_code' THEN
    v_secret_code_hash := NULL;
  END IF;

  IF v_method = 'postback' AND v_postback_secret IS NOT NULL THEN
    v_postback_secret_hash := private.hash_task_secret(v_postback_secret);
  ELSIF v_method <> 'postback' THEN
    v_postback_secret_hash := NULL;
  END IF;

  IF v_method = 'completion_threshold' AND v_completion_challenge IS NOT NULL THEN
    v_completion_challenge_hash := private.hash_task_secret(v_completion_challenge);
  ELSIF v_method <> 'completion_threshold' THEN
    v_completion_challenge_hash := NULL;
  END IF;

  INSERT INTO private.task_verification_secrets (
    task_id, secret_code_hash, postback_secret_hash, completion_challenge_hash
  )
  VALUES (NEW.id, v_secret_code_hash, v_postback_secret_hash, v_completion_challenge_hash)
  ON CONFLICT (task_id) DO UPDATE
  SET secret_code_hash = EXCLUDED.secret_code_hash,
      postback_secret_hash = EXCLUDED.postback_secret_hash,
      completion_challenge_hash = EXCLUDED.completion_challenge_hash,
      updated_at = now();

  NEW.secret_code := NULL;
  NEW.task_config := COALESCE(NEW.task_config, '{}'::jsonb)
    #- '{verification,secret_code}'
    #- '{verification,postback_secret}'
    #- '{verification,completion_challenge}';
  RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS capture_task_verification_secrets ON public.sponsored_tasks;
CREATE TRIGGER capture_task_verification_secrets
  BEFORE INSERT OR UPDATE ON public.sponsored_tasks
  FOR EACH ROW
  EXECUTE FUNCTION private.capture_task_verification_secrets();

CREATE OR REPLACE FUNCTION public.set_task_verification_secrets(
  p_task_id uuid,
  p_verification_method text,
  p_secret_code text DEFAULT NULL,
  p_postback_secret text DEFAULT NULL,
  p_completion_challenge text DEFAULT NULL
) RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private, extensions
AS $function$
DECLARE
  v_task public.sponsored_tasks%ROWTYPE;
  v_is_admin boolean;
  v_secret_code_hash text;
  v_postback_secret_hash text;
  v_completion_challenge_hash text;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN json_build_object('success', false, 'error_code', 'unauthorized', 'error', 'Authentication required');
  END IF;

  SELECT * INTO v_task
  FROM public.sponsored_tasks
  WHERE id = p_task_id;
  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error_code', 'not_found', 'error', 'Task not found');
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.admin_users WHERE user_id = auth.uid()
  ) OR EXISTS (
    SELECT 1
    FROM public.advertisers
    WHERE id = v_task.advertiser_id AND user_id = auth.uid()
  )
  INTO v_is_admin;

  IF NOT v_is_admin THEN
    RETURN json_build_object('success', false, 'error_code', 'forbidden', 'error', 'You cannot edit this task');
  END IF;

  SELECT secret_code_hash, postback_secret_hash, completion_challenge_hash
  INTO v_secret_code_hash, v_postback_secret_hash, v_completion_challenge_hash
  FROM private.task_verification_secrets
  WHERE task_id = p_task_id
  FOR UPDATE;

  -- A null/blank value means "leave the current credential unchanged" so an
  -- advertiser can edit a task without first reading its existing secret.
  IF p_verification_method = 'secret_code' THEN
    IF NULLIF(btrim(p_secret_code), '') IS NOT NULL THEN
      v_secret_code_hash := private.hash_task_secret(p_secret_code);
    END IF;
  ELSE
    v_secret_code_hash := NULL;
  END IF;

  IF p_verification_method = 'postback' THEN
    IF NULLIF(btrim(p_postback_secret), '') IS NOT NULL THEN
      v_postback_secret_hash := private.hash_task_secret(p_postback_secret);
    END IF;
  ELSE
    v_postback_secret_hash := NULL;
  END IF;

  IF p_verification_method = 'completion_threshold' THEN
    IF NULLIF(btrim(p_completion_challenge), '') IS NOT NULL THEN
      v_completion_challenge_hash := private.hash_task_secret(p_completion_challenge);
    END IF;
  ELSE
    v_completion_challenge_hash := NULL;
  END IF;

  INSERT INTO private.task_verification_secrets (
    task_id, secret_code_hash, postback_secret_hash, completion_challenge_hash
  )
  VALUES (p_task_id, v_secret_code_hash, v_postback_secret_hash, v_completion_challenge_hash)
  ON CONFLICT (task_id) DO UPDATE
  SET secret_code_hash = EXCLUDED.secret_code_hash,
      postback_secret_hash = EXCLUDED.postback_secret_hash,
      completion_challenge_hash = EXCLUDED.completion_challenge_hash,
      updated_at = now();

  RETURN json_build_object(
    'success', true,
    'secret_code_configured', v_secret_code_hash IS NOT NULL,
    'postback_secret_configured', v_postback_secret_hash IS NOT NULL,
    'completion_challenge_configured', v_completion_challenge_hash IS NOT NULL
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_task_verification_secret_status(p_task_id uuid)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private
AS $function$
DECLARE
  v_allowed boolean;
  v_secret_code_configured boolean := false;
  v_postback_secret_configured boolean := false;
  v_completion_challenge_configured boolean := false;
BEGIN
  SELECT EXISTS (
    SELECT 1
    FROM public.sponsored_tasks t
    WHERE t.id = p_task_id
      AND (
        EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid())
        OR t.advertiser_id IN (SELECT id FROM public.advertisers WHERE user_id = auth.uid())
      )
  ) INTO v_allowed;

  IF NOT v_allowed THEN
    RETURN json_build_object('success', false, 'error_code', 'forbidden', 'error', 'You cannot view this task');
  END IF;

  SELECT secret_code_hash IS NOT NULL,
         postback_secret_hash IS NOT NULL,
         completion_challenge_hash IS NOT NULL
  INTO v_secret_code_configured, v_postback_secret_configured, v_completion_challenge_configured
  FROM private.task_verification_secrets
  WHERE task_id = p_task_id;

  RETURN json_build_object(
    'success', true,
    'secret_code_configured', COALESCE(v_secret_code_configured, false),
    'postback_secret_configured', COALESCE(v_postback_secret_configured, false),
    'completion_challenge_configured', COALESCE(v_completion_challenge_configured, false)
  );
END;
$function$;

-- Replace the legacy completion gate so it checks the private hash rather
-- than the now-scrubbed public columns.
CREATE OR REPLACE FUNCTION public.verify_task_completion(
  p_task_id uuid,
  p_verification_data jsonb DEFAULT '{}'::jsonb
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private
AS $function$
DECLARE
  v_task public.sponsored_tasks%ROWTYPE;
  v_user_id uuid := auth.uid();
  v_config jsonb;
  v_verification jsonb;
  v_method text;
  v_threshold integer;
  v_started_at timestamptz;
  v_country_code text;
  v_device_type text;
  v_is_builder_task boolean;
  v_audience text;
  v_user_limit integer;
  v_daily_limit integer;
  v_daily_count integer;
  v_task_count integer;
  v_profile_created_at timestamptz;
BEGIN
  IF v_user_id IS NULL THEN
    RETURN json_build_object('verified', false, 'error_code', 'unauthorized', 'error', 'Authentication required');
  END IF;

  SELECT * INTO v_task FROM public.sponsored_tasks WHERE id = p_task_id FOR SHARE;
  IF NOT FOUND THEN
    RETURN json_build_object('verified', false, 'error_code', 'not_found', 'error', 'Task not found');
  END IF;

  v_config := COALESCE(v_task.task_config, '{}'::jsonb);
  v_is_builder_task := COALESCE((v_config->>'version')::integer, 0) >= 1;
  IF NOT v_is_builder_task THEN
    RETURN json_build_object('verified', true, 'legacy', true);
  END IF;

  IF v_task.status <> 'active'
     OR (v_task.starts_at IS NOT NULL AND v_task.starts_at > now())
     OR (v_task.expires_at IS NOT NULL AND v_task.expires_at < now()) THEN
    RETURN json_build_object('verified', false, 'error_code', 'unavailable', 'error', 'This task is not currently available');
  END IF;

  IF v_task.max_participants > 0 AND v_task.completed_count >= v_task.max_participants THEN
    RETURN json_build_object('verified', false, 'error_code', 'full', 'error', 'This task has reached its completion limit');
  END IF;
  IF v_task.budget > 0 AND v_task.spent + v_task.reward_amount > v_task.budget THEN
    RETURN json_build_object('verified', false, 'error_code', 'budget_exhausted', 'error', 'This task budget is exhausted');
  END IF;
  IF EXISTS (SELECT 1 FROM public.task_completions WHERE task_id = p_task_id AND user_id = v_user_id) THEN
    RETURN json_build_object('verified', false, 'error_code', 'already_completed', 'error', 'You already completed this task');
  END IF;

  v_country_code := upper(nullif(btrim(p_verification_data->>'country_code'), ''));
  IF jsonb_typeof(v_config->'targeting'->'countries') = 'array'
     AND jsonb_array_length(v_config->'targeting'->'countries') > 0
     AND (v_country_code IS NULL OR NOT (v_config->'targeting'->'countries' ? v_country_code)) THEN
    RETURN json_build_object('verified', false, 'error_code', 'country_targeting', 'error', 'This task is not available in your country');
  END IF;

  v_device_type := lower(nullif(btrim(p_verification_data->>'device_type'), ''));
  IF jsonb_typeof(v_config->'targeting'->'devices') = 'array'
     AND jsonb_array_length(v_config->'targeting'->'devices') > 0
     AND (v_device_type IS NULL OR NOT (v_config->'targeting'->'devices' ? v_device_type)) THEN
    RETURN json_build_object('verified', false, 'error_code', 'device_targeting', 'error', 'This task is not available on your device');
  END IF;

  v_audience := COALESCE(v_config->'targeting'->>'audience', 'all');
  SELECT created_at INTO v_profile_created_at FROM public.profiles WHERE id = v_user_id;
  IF v_audience = 'new_users' AND (v_profile_created_at IS NULL OR v_profile_created_at < now() - interval '30 days') THEN
    RETURN json_build_object('verified', false, 'error_code', 'audience_targeting', 'error', 'This task is for new users only');
  ELSIF v_audience = 'existing_users' AND v_profile_created_at >= now() - interval '30 days' THEN
    RETURN json_build_object('verified', false, 'error_code', 'audience_targeting', 'error', 'This task is for existing users only');
  END IF;

  v_user_limit := NULLIF(v_config->'targeting'->>'user_limit', '')::integer;
  IF v_user_limit IS NOT NULL AND v_user_limit > 0 THEN
    SELECT count(*) INTO v_task_count FROM public.task_completions WHERE task_id = p_task_id;
    IF v_task_count >= v_user_limit THEN
      RETURN json_build_object('verified', false, 'error_code', 'user_limit', 'error', 'This task audience limit has been reached');
    END IF;
  END IF;

  v_daily_limit := NULLIF(v_config->'reward'->>'daily_user_limit', '')::integer;
  IF v_daily_limit IS NOT NULL AND v_daily_limit > 0 THEN
    SELECT count(*) INTO v_daily_count FROM public.task_completions
    WHERE user_id = v_user_id AND created_at >= date_trunc('day', now());
    IF v_daily_count >= v_daily_limit THEN
      RETURN json_build_object('verified', false, 'error_code', 'daily_user_limit', 'error', 'You have reached the daily limit for this campaign');
    END IF;
  END IF;

  v_verification := COALESCE(v_config->'verification', '{}'::jsonb);
  v_method := COALESCE(v_verification->>'method', v_task.verification_method::text, 'automatic');
  IF v_method = 'secret_code' THEN
    IF NOT private.task_secret_matches(p_task_id, 'secret_code', p_verification_data->>'secret_code') THEN
      RETURN json_build_object('verified', false, 'error_code', 'invalid_secret_code', 'error', 'The secret code is incorrect');
    END IF;
  ELSIF v_method IN ('screenshot_proof', 'manual') THEN
    IF nullif(btrim(p_verification_data->>'proof_url'), '') IS NULL
       AND nullif(btrim(p_verification_data->>'screenshot_url'), '') IS NULL THEN
      RETURN json_build_object('verified', false, 'error_code', 'proof_required', 'error', 'Proof is required and will be reviewed');
    END IF;
    RETURN json_build_object('verified', false, 'pending_review', true, 'error_code', 'pending_review', 'error', 'Proof submitted for review');
  ELSIF v_method = 'postback' THEN
    IF p_verification_data->>'postback_token' IS NULL THEN
      RETURN json_build_object('verified', false, 'error_code', 'postback_pending', 'error', 'This task is waiting for provider confirmation');
    END IF;
  ELSIF v_method IN ('completion_threshold', 'automatic') THEN
    v_threshold := GREATEST(0, LEAST(86400, COALESCE((v_verification->>'completion_threshold_seconds')::integer, 0)));
    IF v_threshold > 0 THEN
      BEGIN
        v_started_at := (p_verification_data->>'started_at')::timestamptz;
      EXCEPTION WHEN others THEN
        v_started_at := NULL;
      END;
      IF v_started_at IS NULL OR v_started_at > now() OR extract(epoch FROM (now() - v_started_at)) < v_threshold THEN
        RETURN json_build_object('verified', false, 'error_code', 'threshold_not_met', 'error', 'Watch the task for the required amount of time');
      END IF;
    END IF;
  END IF;

  RETURN json_build_object('verified', true, 'method', v_method);
END;
$function$;

-- Replace the session verifier's secret-code branch while preserving the
-- existing proof, threshold, automatic, and postback behavior.
CREATE OR REPLACE FUNCTION public.verify_task_session(
  p_session_id uuid,
  p_verification_data jsonb DEFAULT '{}'::jsonb
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private
AS $function$
DECLARE
  s public.task_sessions%ROWTYPE;
  t public.sponsored_tasks%ROWTYPE;
  p public.profiles%ROWTYPE;
  m text;
  threshold integer := 0;
  ok boolean := false;
  code text;
  msg text;
  pending boolean := false;
  proof boolean := false;
  v_clean jsonb;
  v_proof text;
  v_eligibility text;
BEGIN
  SELECT * INTO s FROM public.task_sessions WHERE id = p_session_id AND user_id = auth.uid() FOR UPDATE;
  IF NOT FOUND THEN RETURN private.task_result(false, 'rejected', 0, NULL, 'Session not found', 'not_found'); END IF;
  IF s.status = 'rewarded' THEN RETURN private.task_result(true, s.status, 0, NULL, NULL, NULL, false, false, s); END IF;
  SELECT * INTO t FROM public.sponsored_tasks WHERE id = s.task_id FOR SHARE;
  SELECT * INTO p FROM public.profiles WHERE id = s.user_id FOR SHARE;
  v_clean := COALESCE(p_verification_data, '{}'::jsonb) - ARRAY['secret_code', 'postback_token', 'postback_secret', 'secret', 'signature'];
  v_eligibility := private.task_eligibility(s, t, p);
  IF v_eligibility IS NOT NULL THEN
    UPDATE public.task_sessions
    SET status = 'verification_failed', attempt_count = attempt_count + 1,
        last_error = 'Task is no longer eligible', last_error_code = v_eligibility, updated_at = now()
    WHERE id = s.id RETURNING * INTO s;
    INSERT INTO public.task_verification_attempts(session_id, user_id, method, submitted_data, success, status, error_code, error)
    VALUES (s.id, s.user_id, 'eligibility', v_clean, false, s.status, v_eligibility, s.last_error);
    RETURN private.task_result(false, s.status, 0, NULL, s.last_error, v_eligibility, false, false, s);
  END IF;

  m := COALESCE(t.task_config->'verification'->>'method', t.verification_method::text, 'automatic');
  UPDATE public.task_sessions
  SET status = 'verification', verification_started_at = now(), verification_data = v_clean,
      proof_url = COALESCE(nullif(btrim(v_clean->>'proof_url'), ''), proof_url),
      attempt_count = attempt_count + 1, updated_at = now()
  WHERE id = s.id RETURNING * INTO s;

  IF m = 'secret_code' THEN
    ok := private.task_secret_matches(s.task_id, 'secret_code', p_verification_data->>'secret_code');
    IF NOT ok THEN code := 'invalid_secret_code'; msg := 'The secret code is incorrect'; END IF;
  ELSIF m = 'completion_threshold' THEN
    BEGIN threshold := GREATEST(0, (t.task_config->'verification'->>'completion_threshold_seconds')::integer); EXCEPTION WHEN others THEN threshold := 0; END;
    ok := s.action_opened_at IS NOT NULL AND now() - s.action_opened_at >= make_interval(secs => threshold);
    IF NOT ok THEN code := 'threshold_not_met'; msg := 'Required completion time has not elapsed'; END IF;
  ELSIF m = 'postback' THEN
    ok := EXISTS (SELECT 1 FROM public.task_provider_confirmations WHERE session_id = s.id);
    IF NOT ok THEN code := 'postback_pending'; msg := 'Waiting for provider confirmation'; END IF;
  ELSIF m IN ('screenshot_proof', 'manual', 'proof_upload') THEN
    v_proof := COALESCE(nullif(btrim(v_clean->>'proof_url'), ''), nullif(btrim(v_clean->>'screenshot_url'), ''));
    pending := v_proof IS NOT NULL AND (storage.foldername(v_proof))[1] = s.user_id::text
      AND EXISTS (SELECT 1 FROM storage.objects WHERE bucket_id = 'task-proofs' AND name = v_proof);
    proof := NOT pending;
    IF pending THEN
      UPDATE public.task_sessions SET status = 'pending_review', proof_url = v_proof, updated_at = now()
      WHERE id = s.id RETURNING * INTO s;
    ELSE
      code := 'proof_required'; msg := 'A proof object in your task-proofs folder is required';
    END IF;
  ELSIF m = 'automatic' AND nullif(btrim(v_clean->>'proof_url'), '') IS NOT NULL THEN
    v_proof := nullif(btrim(v_clean->>'proof_url'), '');
    pending := (storage.foldername(v_proof))[1] = s.user_id::text
      AND EXISTS (SELECT 1 FROM storage.objects WHERE bucket_id = 'task-proofs' AND name = v_proof);
    proof := NOT pending;
    IF pending THEN
      UPDATE public.task_sessions SET status = 'pending_review', proof_url = v_proof, updated_at = now()
      WHERE id = s.id RETURNING * INTO s;
      msg := 'Proof submitted for review'; code := 'pending_review';
    ELSE
      code := 'proof_required'; msg := 'A proof object in your task-proofs folder is required';
    END IF;
  ELSIF m = 'automatic' AND COALESCE(t.task_config->>'platform', '') = 'telegram' THEN
    code := 'external_verification_required'; msg := 'Telegram tasks require external verification'; proof := true;
  ELSIF m = 'automatic' THEN
    code := 'can_submit_proof'; msg := 'Automatic verification is unavailable'; proof := true;
  ELSE
    code := 'unsupported_verification'; msg := 'Unsupported verification method';
  END IF;

  INSERT INTO public.task_verification_attempts(session_id, user_id, method, submitted_data, success, status, error_code, error)
  VALUES (s.id, s.user_id, m, v_clean, ok,
    CASE WHEN ok THEN 'verified' WHEN pending THEN 'pending_review' ELSE 'verification_failed' END, code, msg);
  IF ok THEN
    UPDATE public.task_sessions SET status = 'verified', verified_at = now(), last_error = NULL, last_error_code = NULL, updated_at = now()
    WHERE id = s.id;
    RETURN private.finalize_task_session(s.id);
  END IF;
  IF NOT pending THEN
    UPDATE public.task_sessions SET status = 'verification_failed', last_error = msg, last_error_code = code, updated_at = now()
    WHERE id = s.id RETURNING * INTO s;
  END IF;
  RETURN private.task_result(false, s.status, 0, NULL, msg, code, pending, proof, s);
END;
$function$;

-- The old RPC remains callable by older clients, so its legacy secret-code
-- branch must use the private hash as well.
CREATE OR REPLACE FUNCTION public.complete_task(
  p_task_id uuid,
  p_verification_data jsonb DEFAULT '{}'::jsonb
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private
AS $function$
DECLARE
  u uuid := auth.uid();
  t public.sponsored_tasks%ROWTYPE;
  s public.task_sessions%ROWTYPE;
  n integer;
BEGIN
  IF u IS NULL THEN RETURN private.task_result(false, 'rejected', 0, NULL, 'Authentication required', 'unauthorized'); END IF;
  SELECT * INTO t FROM public.sponsored_tasks WHERE id = p_task_id FOR SHARE;
  IF NOT FOUND THEN RETURN private.task_result(false, 'rejected', 0, NULL, 'Task not found', 'not_found'); END IF;
  IF COALESCE((t.task_config->>'version')::integer, 0) >= 1 THEN
    RETURN private.task_result(false, 'rejected', 0, NULL, 'Start and verify a task session before completing this task', 'session_required');
  END IF;
  IF t.verification_method::text = 'secret_code'
     AND NOT private.task_secret_matches(p_task_id, 'secret_code', p_verification_data->>'secret_code') THEN
    RETURN private.task_result(false, 'rejected', 0, NULL, 'The secret code is incorrect', 'invalid_secret_code');
  END IF;
  IF t.verification_method::text IN ('manual', 'proof_upload', 'screenshot_proof') THEN
    RETURN private.task_result(false, 'rejected', 0, NULL, 'Start a task session and submit proof for review', 'session_required', false, true);
  END IF;
  SELECT COALESCE(max(repeat_number), 0) + 1 INTO n
  FROM public.task_completions WHERE user_id = u AND task_id = p_task_id;
  IF n > 1 THEN RETURN private.task_result(false, 'rejected', 0, NULL, 'You already completed this task', 'already_completed'); END IF;
  INSERT INTO public.task_sessions(task_id, user_id, status, action_opened_at, verification_data, expires_at, repeat_number)
  VALUES (p_task_id, u, 'verified', now(),
    COALESCE(p_verification_data, '{}'::jsonb) - ARRAY['secret_code', 'postback_token', 'postback_secret', 'secret', 'signature'],
    t.expires_at, n)
  RETURNING * INTO s;
  RETURN private.finalize_task_session(s.id);
END;
$function$;

-- The Edge Function uses this service-role-only check for provider callbacks;
-- it never queries or returns the stored hash.
CREATE OR REPLACE FUNCTION public.verify_task_postback_secret(
  p_session_id uuid,
  p_secret text
) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private
AS $function$
DECLARE
  v_task_id uuid;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RETURN false;
  END IF;
  SELECT task_id INTO v_task_id FROM public.task_sessions WHERE id = p_session_id;
  IF v_task_id IS NULL THEN RETURN false; END IF;
  RETURN private.task_secret_matches(v_task_id, 'postback_secret', p_secret);
END;
$function$;

REVOKE ALL ON FUNCTION private.task_secret_matches(uuid, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION private.hash_task_secret(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION private.capture_task_verification_secrets() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.set_task_verification_secrets(uuid, text, text, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_task_verification_secret_status(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.verify_task_postback_secret(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_task_verification_secrets(uuid, text, text, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_task_verification_secret_status(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.verify_task_postback_secret(uuid, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.verify_task_completion(uuid, jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.verify_task_session(uuid, jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.complete_task(uuid, jsonb) TO authenticated;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260904050001_withdrawal_review_notifications.sql
-- -----------------------------------------------------------------------------
-- Tracks notification state independently from payout state so retries
-- cannot publish duplicate withdrawal reviews.
CREATE TABLE IF NOT EXISTS public.withdrawal_review_notifications (
  record_type text NOT NULL CHECK (record_type IN ('fcx', 'crypto')),
  withdrawal_id uuid NOT NULL,
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'sent', 'failed')),
  attempts integer NOT NULL DEFAULT 0 CHECK (attempts >= 0),
  last_error text,
  sent_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (record_type, withdrawal_id)
);

ALTER TABLE public.withdrawal_review_notifications ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.withdrawal_review_notifications FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON public.withdrawal_review_notifications TO service_role;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260904060000_atomic_fcx_crypto_swaps.sql
-- -----------------------------------------------------------------------------
ALTER TABLE public.swap_requests
  ADD COLUMN IF NOT EXISTS target_price_usd numeric(24, 12) NOT NULL DEFAULT 1,
  ADD COLUMN IF NOT EXISTS token_amount numeric(24, 12);

UPDATE public.swap_requests
SET token_amount = estimated_usd / NULLIF(target_price_usd, 0)
WHERE token_amount IS NULL;

ALTER TABLE public.swap_requests
  ALTER COLUMN token_amount SET NOT NULL;

CREATE OR REPLACE FUNCTION public.execute_fcx_crypto_swap(
  p_user_id uuid,
  p_fcx_amount numeric,
  p_target_currency text,
  p_target_price_usd numeric
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_settings record;
  v_balance numeric;
  v_daily_total numeric;
  v_currency text := lower(trim(p_target_currency));
  v_fee numeric;
  v_amount_after_fee numeric;
  v_estimated_usd numeric;
  v_token_amount numeric;
  v_new_balance numeric;
  v_swap_id uuid;
BEGIN
  IF p_fcx_amount IS NULL OR p_fcx_amount <= 0 THEN
    RAISE EXCEPTION 'Invalid FCX amount';
  END IF;
  IF v_currency NOT IN ('usdt', 'usdc', 'ton') THEN
    RAISE EXCEPTION 'Target currency must be USDT, USDC, or TON';
  END IF;
  IF p_target_price_usd IS NULL OR p_target_price_usd <= 0 THEN
    RAISE EXCEPTION 'Live target price is unavailable';
  END IF;

  SELECT exchange_rate_fcx_usd, min_swap_fcx, max_daily_swap_fcx, swap_fee_percent
  INTO v_settings
  FROM public.platform_settings
  WHERE id = 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Platform settings not found';
  END IF;
  IF p_fcx_amount < COALESCE(v_settings.min_swap_fcx, 100) THEN
    RAISE EXCEPTION 'Minimum swap is % FCX', COALESCE(v_settings.min_swap_fcx, 100);
  END IF;

  SELECT wallet_balance
  INTO v_balance
  FROM public.profiles
  WHERE id = p_user_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Profile not found';
  END IF;
  IF v_balance < p_fcx_amount THEN
    RAISE EXCEPTION 'Insufficient FCX balance';
  END IF;

  SELECT COALESCE(sum(fcx_amount), 0)
  INTO v_daily_total
  FROM public.swap_requests
  WHERE user_id = p_user_id
    AND status = 'approved'
    AND created_at >= date_trunc('day', now());

  IF v_daily_total + p_fcx_amount > COALESCE(v_settings.max_daily_swap_fcx, 10000) THEN
    RAISE EXCEPTION 'Daily swap limit is % FCX', COALESCE(v_settings.max_daily_swap_fcx, 10000);
  END IF;

  v_fee := p_fcx_amount * (COALESCE(v_settings.swap_fee_percent, 5) / 100);
  v_amount_after_fee := p_fcx_amount - v_fee;
  v_estimated_usd := v_amount_after_fee * COALESCE(v_settings.exchange_rate_fcx_usd, 0.001);
  v_token_amount := v_estimated_usd / p_target_price_usd;
  v_new_balance := v_balance - p_fcx_amount;

  UPDATE public.profiles
  SET wallet_balance = v_new_balance, updated_at = now()
  WHERE id = p_user_id;

  INSERT INTO public.crypto_wallets (user_id, currency, balance)
  VALUES (p_user_id, upper(v_currency), v_token_amount)
  ON CONFLICT (user_id, currency) DO UPDATE
  SET balance = COALESCE(public.crypto_wallets.balance, 0) + EXCLUDED.balance,
      updated_at = now();

  INSERT INTO public.swap_requests (
    user_id, fcx_amount, fee, amount_after_fee, exchange_rate,
    estimated_usd, target_currency, target_price_usd, token_amount,
    status, processed_by, processed_at
  )
  VALUES (
    p_user_id, p_fcx_amount, v_fee, v_amount_after_fee,
    COALESCE(v_settings.exchange_rate_fcx_usd, 0.001),
    v_estimated_usd, v_currency, p_target_price_usd, v_token_amount,
    'approved', p_user_id, now()
  )
  RETURNING id INTO v_swap_id;

  INSERT INTO public.fcx_transactions (
    user_id, type, amount, balance_after, description, reference_id, status
  )
  VALUES (
    p_user_id, 'swap_out', -p_fcx_amount, v_new_balance,
    'Swap ' || p_fcx_amount || ' FCX → ' || upper(v_currency),
    v_swap_id::text, 'completed'
  );

  INSERT INTO public.wallet_audit_logs (user_id, action, details)
  VALUES (
    p_user_id,
    'swap_approved',
    jsonb_build_object(
      'swap_id', v_swap_id,
      'fcx_amount', p_fcx_amount,
      'estimated_usd', v_estimated_usd,
      'token_amount', v_token_amount,
      'target', v_currency,
      'target_price_usd', p_target_price_usd
    )
  );

  RETURN jsonb_build_object(
    'success', true,
    'swap', jsonb_build_object(
      'id', v_swap_id,
      'fcx_amount', p_fcx_amount,
      'fee', v_fee,
      'amount_after_fee', v_amount_after_fee,
      'exchange_rate', COALESCE(v_settings.exchange_rate_fcx_usd, 0.001),
      'estimated_usd', v_estimated_usd,
      'target_currency', v_currency,
      'target_price_usd', p_target_price_usd,
      'token_amount', v_token_amount,
      'status', 'approved'
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.execute_fcx_crypto_swap(uuid, numeric, text, numeric)
FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.execute_fcx_crypto_swap(uuid, numeric, text, numeric)
TO service_role;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260904070000_atomic_advertiser_deposit_credit.sql
-- -----------------------------------------------------------------------------
-- Claim and credit an advertiser deposit as one idempotent transaction.
--
-- The row lock serializes provider retries for the same deposit. A retry that
-- arrives after the first transaction commits sees the confirmed status and
-- returns success without changing the wallet again. Any exception rolls back
-- both the deposit status change and the wallet credit.
CREATE OR REPLACE FUNCTION public.credit_advertiser_deposit(
  p_deposit_id uuid,
  p_metadata jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_deposit public.advertiser_deposits%ROWTYPE;
  v_new_balance numeric(20,4);
BEGIN
  SELECT *
  INTO v_deposit
  FROM public.advertiser_deposits
  WHERE id = p_deposit_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'success', false,
      'error_code', 'deposit_not_found',
      'error', 'Deposit not found'
    );
  END IF;

  IF v_deposit.status = 'confirmed' THEN
    RETURN jsonb_build_object(
      'success', true,
      'already_processed', true,
      'deposit_id', v_deposit.id,
      'status', v_deposit.status
    );
  END IF;

  IF v_deposit.status <> 'pending' THEN
    RETURN jsonb_build_object(
      'success', false,
      'error_code', 'deposit_not_pending',
      'error', 'Deposit is no longer pending',
      'deposit_id', v_deposit.id,
      'status', v_deposit.status
    );
  END IF;

  UPDATE public.advertisers
  SET wallet_balance = ROUND(
        COALESCE(wallet_balance, 0) + v_deposit.amount_usd,
        4
      ),
      updated_at = now()
  WHERE id = v_deposit.advertiser_id
  RETURNING wallet_balance INTO v_new_balance;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Advertiser % not found for deposit %',
      v_deposit.advertiser_id,
      v_deposit.id;
  END IF;

  UPDATE public.advertiser_deposits
  SET status = 'confirmed',
      confirmed_at = now(),
      metadata = COALESCE(p_metadata, '{}'::jsonb)
  WHERE id = v_deposit.id;

  RETURN jsonb_build_object(
    'success', true,
    'already_processed', false,
    'deposit_id', v_deposit.id,
    'status', 'confirmed',
    'wallet_balance', v_new_balance
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.credit_advertiser_deposit(uuid, jsonb)
FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.credit_advertiser_deposit(uuid, jsonb)
TO service_role;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260905090000_task_submission_disputes.sql
-- -----------------------------------------------------------------------------
-- Participant dispute tracking for rejected task sessions.
-- Task sessions remain the canonical submission record and reward decisions
-- continue to run through the existing server-side verification functions.

CREATE TABLE IF NOT EXISTS public.task_disputes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  session_id uuid NOT NULL UNIQUE REFERENCES public.task_sessions(id) ON DELETE CASCADE,
  task_id uuid NOT NULL REFERENCES public.sponsored_tasks(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  reward_amount numeric NOT NULL CHECK (reward_amount >= 0),
  reason text NOT NULL CHECK (char_length(btrim(reason)) BETWEEN 10 AND 1000),
  evidence text CHECK (evidence IS NULL OR char_length(evidence) <= 2000),
  status text NOT NULL DEFAULT 'under_investigation'
    CHECK (status IN (
      'under_investigation',
      'waiting_for_advertiser',
      'escalated',
      'resolved_approved',
      'resolved_rejected',
      'closed'
    )),
  advertiser_response text,
  admin_response text,
  resolution text,
  evidence_reviewed_at timestamptz,
  advertiser_responded_at timestamptz,
  resolved_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_task_disputes_user_created
  ON public.task_disputes(user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_task_disputes_status_updated
  ON public.task_disputes(status, updated_at DESC);

ALTER TABLE public.task_disputes ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS task_disputes_select_own_or_staff ON public.task_disputes;
CREATE POLICY task_disputes_select_own_or_staff
  ON public.task_disputes
  FOR SELECT
  TO authenticated
  USING (
    user_id = auth.uid()
    OR EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid())
    OR EXISTS (
      SELECT 1
      FROM public.sponsored_tasks task
      JOIN public.advertisers advertiser ON advertiser.id = task.advertiser_id
      WHERE task.id = task_disputes.task_id
        AND advertiser.user_id = auth.uid()
    )
  );

REVOKE INSERT, UPDATE, DELETE ON public.task_disputes FROM anon, authenticated;
GRANT SELECT ON public.task_disputes TO authenticated;

CREATE OR REPLACE FUNCTION public.file_task_dispute(
  p_session_id uuid,
  p_reason text,
  p_evidence text DEFAULT NULL
) RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_session public.task_sessions%ROWTYPE;
  v_task public.sponsored_tasks%ROWTYPE;
  v_dispute public.task_disputes%ROWTYPE;
  v_reason text := btrim(COALESCE(p_reason, ''));
  v_evidence text := NULLIF(btrim(COALESCE(p_evidence, '')), '');
BEGIN
  IF v_user_id IS NULL THEN
    RETURN json_build_object('success', false, 'error_code', 'unauthorized', 'error', 'Authentication required');
  END IF;

  IF char_length(v_reason) < 10 OR char_length(v_reason) > 1000 THEN
    RETURN json_build_object('success', false, 'error_code', 'invalid_reason', 'error', 'Explain the dispute in 10 to 1000 characters');
  END IF;

  IF v_evidence IS NOT NULL AND char_length(v_evidence) > 2000 THEN
    RETURN json_build_object('success', false, 'error_code', 'invalid_evidence', 'error', 'Additional evidence must be 2000 characters or less');
  END IF;

  SELECT *
  INTO v_session
  FROM public.task_sessions
  WHERE id = p_session_id
    AND user_id = v_user_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error_code', 'not_found', 'error', 'Submission not found');
  END IF;

  IF v_session.status <> 'rejected' THEN
    RETURN json_build_object('success', false, 'error_code', 'not_eligible', 'error', 'Only rejected submissions can be disputed');
  END IF;

  IF COALESCE(v_session.updated_at, v_session.created_at) < now() - interval '7 days' THEN
    RETURN json_build_object('success', false, 'error_code', 'window_closed', 'error', 'The dispute window for this submission has closed');
  END IF;

  SELECT * INTO v_task
  FROM public.sponsored_tasks
  WHERE id = v_session.task_id;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error_code', 'task_not_found', 'error', 'Task is no longer available');
  END IF;

  SELECT * INTO v_dispute
  FROM public.task_disputes
  WHERE session_id = v_session.id;

  IF FOUND THEN
    RETURN json_build_object('success', true, 'existing', true, 'dispute', row_to_json(v_dispute));
  END IF;

  INSERT INTO public.task_disputes (
    session_id,
    task_id,
    user_id,
    reward_amount,
    reason,
    evidence
  )
  VALUES (
    v_session.id,
    v_session.task_id,
    v_user_id,
    v_task.reward_amount,
    v_reason,
    v_evidence
  )
  RETURNING * INTO v_dispute;

  RETURN json_build_object('success', true, 'existing', false, 'dispute', row_to_json(v_dispute));
END;
$function$;

REVOKE ALL ON FUNCTION public.file_task_dispute(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.file_task_dispute(uuid, text, text) TO authenticated;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260906000000_add_advertiser_task_policies.sql
-- -----------------------------------------------------------------------------
-- Add missing advertiser INSERT/UPDATE policies so advertisers can create and edit their own sponsored_tasks
-- Migration: 20260906000000_add_advertiser_task_policies.sql

BEGIN;

-- Ensure RLS is enabled (should already be)
ALTER TABLE IF EXISTS public.sponsored_tasks ENABLE ROW LEVEL SECURITY;

-- INSERT policy: allow authenticated users who have an advertiser row to insert tasks
DROP POLICY IF EXISTS advertiser_insert_tasks ON public.sponsored_tasks;
CREATE POLICY advertiser_insert_tasks
  ON public.sponsored_tasks
  FOR INSERT
  TO authenticated
  WITH CHECK (advertiser_id IN (SELECT id FROM public.advertisers WHERE user_id = auth.uid()));

-- UPDATE policy: allow advertisers to update their own tasks
DROP POLICY IF EXISTS advertiser_update_tasks ON public.sponsored_tasks;
CREATE POLICY advertiser_update_tasks
  ON public.sponsored_tasks
  FOR UPDATE
  TO authenticated
  USING (advertiser_id IN (SELECT id FROM public.advertisers WHERE user_id = auth.uid()))
  WITH CHECK (advertiser_id IN (SELECT id FROM public.advertisers WHERE user_id = auth.uid()));

-- SELECT policy for advertisers (if missing) — keep existing select behavior but ensure advertisers can read their own tasks
DROP POLICY IF EXISTS advertiser_select_own_tasks ON public.sponsored_tasks;
CREATE POLICY advertiser_select_own_tasks
  ON public.sponsored_tasks
  FOR SELECT
  TO authenticated
  USING (advertiser_id IN (SELECT id FROM public.advertisers WHERE user_id = auth.uid()));

COMMIT;


-- -----------------------------------------------------------------------------
-- 20260906100000_telegram_automatic_verification.sql
-- -----------------------------------------------------------------------------
-- Telegram Automatic Membership Verification
-- Adds support for automatic Telegram membership verification with bot access verification

-- Table to track Telegram bot access to chats/channels
CREATE TABLE IF NOT EXISTS public.telegram_chat_access (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  task_id uuid NOT NULL UNIQUE REFERENCES public.sponsored_tasks(id) ON DELETE CASCADE,
  chat_id text NOT NULL,
  chat_type text NOT NULL CHECK (chat_type IN ('private', 'group', 'supergroup', 'channel')),
  bot_has_access boolean NOT NULL DEFAULT false,
  access_verified_at timestamptz,
  access_error text,
  last_check_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_telegram_chat_access_task ON public.telegram_chat_access(task_id);
CREATE INDEX IF NOT EXISTS idx_telegram_chat_access_chat_id ON public.telegram_chat_access(chat_id);

ALTER TABLE public.telegram_chat_access ENABLE ROW LEVEL SECURITY;

-- Policy: Advertisers can see their own chat access
DROP POLICY IF EXISTS "telegram_chat_access_select_own_task" ON public.telegram_chat_access;
CREATE POLICY "telegram_chat_access_select_own_task" ON public.telegram_chat_access FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.sponsored_tasks t
      WHERE t.id = task_id
        AND (t.advertiser_id = auth.uid() OR EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid()))
    )
  );

-- Policy: Admins can see all chat access
DROP POLICY IF EXISTS "telegram_chat_access_select_admin" ON public.telegram_chat_access;
CREATE POLICY "telegram_chat_access_select_admin" ON public.telegram_chat_access FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid()));

-- Extended task_verification_attempts with Telegram-specific fields
-- (This table already exists, but we document expected Telegram fields here)
-- For Telegram verification: method='telegram_membership', submitted_data includes:
-- {
--   "telegram_user_id": <number>,
--   "telegram_chat_id": <string>,
--   "membership_status": "creator|administrator|member|restricted|left|kicked|unknown"
-- }

-- Add comments to document Telegram verification flow
COMMENT ON TABLE public.telegram_chat_access IS
  'Tracks Telegram bot access to chats/channels configured for automatic membership verification. '
  'Must verify bot has access before allowing automatic verification.';

COMMENT ON COLUMN public.telegram_chat_access.chat_id IS
  'Telegram chat ID (numeric with optional minus prefix) or channel username (@username). '
  'Used to configure getChatMember API calls.';

COMMENT ON COLUMN public.telegram_chat_access.bot_has_access IS
  'Whether the FaucetX verification bot can access this chat/channel. '
  'If false, automatic verification is not available for the task.';

COMMENT ON COLUMN public.telegram_chat_access.access_verified_at IS
  'Timestamp when bot access was last successfully verified via getChatMember API call.';

-- Create a view for verification status summary
CREATE OR REPLACE VIEW public.task_verification_status AS
SELECT
  s.id AS session_id,
  s.task_id,
  s.user_id,
  s.status,
  COUNT(CASE WHEN a.success = true THEN 1 END) AS successful_attempts,
  COUNT(CASE WHEN a.success = false THEN 1 END) AS failed_attempts,
  MAX(CASE WHEN a.success = true THEN a.created_at END) AS last_successful_at,
  MAX(CASE WHEN a.success = false THEN a.created_at END) AS last_failed_at,
  COALESCE(MAX(a.error_code) FILTER (WHERE a.success = false AND a.created_at > NOW() - INTERVAL '1 hour'), NULL) AS recent_error_code
FROM public.task_sessions s
LEFT JOIN public.task_verification_attempts a ON s.id = a.session_id
GROUP BY s.id, s.task_id, s.user_id, s.status;

COMMENT ON VIEW public.task_verification_status IS
  'Summary view of task verification attempts. Shows successful/failed attempt counts and most recent errors.';


-- -----------------------------------------------------------------------------
-- 20260906110000_task_reward_protection_atomic.sql
-- -----------------------------------------------------------------------------
-- Protection against duplicate task rewards and verification replay attacks
-- This migration adds comprehensive verification state tracking and protection

-- Add columns to track verification state and prevent duplicates
ALTER TABLE public.task_sessions
  ADD COLUMN IF NOT EXISTS verification_started_at timestamptz,
  ADD COLUMN IF NOT EXISTS verified_at timestamptz,
  ADD COLUMN IF NOT EXISTS rewarded_at timestamptz,
  ADD COLUMN IF NOT EXISTS reward_amount numeric(15, 2),
  ADD COLUMN IF NOT EXISTS reward_locked_at timestamptz;

-- Create index for tracking recent verification attempts to prevent replay
CREATE INDEX IF NOT EXISTS idx_task_verification_attempts_session_time
  ON public.task_verification_attempts(session_id, created_at DESC);

-- Create index to find duplicate attempts within time window
CREATE INDEX IF NOT EXISTS idx_task_verification_attempts_user_method_time
  ON public.task_verification_attempts(user_id, method, created_at DESC);

-- RPC Function: Protect against duplicate rewards - check if already completed
CREATE OR REPLACE FUNCTION public.check_task_already_completed(
  p_user_id uuid,
  p_task_id uuid,
  p_repeat_number integer DEFAULT 1
)
RETURNS TABLE (completed boolean, completion_id uuid, completed_at timestamptz)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
BEGIN
  RETURN QUERY
  SELECT
    tc.id IS NOT NULL as completed,
    tc.id as completion_id,
    tc.created_at as completed_at
  FROM public.task_completions tc
  WHERE tc.user_id = p_user_id
    AND tc.task_id = p_task_id
    AND tc.repeat_number = p_repeat_number
  LIMIT 1;
END;
$function$;

-- RPC Function: Lock reward for a session to prevent concurrent processing
CREATE OR REPLACE FUNCTION public.lock_task_reward(
  p_session_id uuid,
  p_reward_amount numeric
)
RETURNS TABLE (locked boolean, error_message text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_session public.task_sessions%ROWTYPE;
BEGIN
  -- Get session with FOR UPDATE to lock the row
  SELECT * INTO v_session FROM public.task_sessions
  WHERE id = p_session_id
  FOR UPDATE;

  IF v_session.id IS NULL THEN
    RETURN QUERY SELECT false::boolean, 'Session not found'::text;
    RETURN;
  END IF;

  IF v_session.rewarded_at IS NOT NULL THEN
    RETURN QUERY SELECT false::boolean, 'Task already rewarded'::text;
    RETURN;
  END IF;

  IF v_session.reward_locked_at IS NOT NULL THEN
    RETURN QUERY SELECT false::boolean, 'Reward already locked'::text;
    RETURN;
  END IF;

  -- Lock the reward
  UPDATE public.task_sessions
  SET reward_locked_at = now(), reward_amount = p_reward_amount, updated_at = now()
  WHERE id = p_session_id;

  RETURN QUERY SELECT true::boolean, null::text;
END;
$function$;

-- RPC Function: Record verification attempt with deduplication check
CREATE OR REPLACE FUNCTION public.record_verification_attempt(
  p_session_id uuid,
  p_user_id uuid,
  p_method text,
  p_submitted_data jsonb,
  p_success boolean,
  p_status text,
  p_error_code text,
  p_error text
)
RETURNS TABLE (attempt_id uuid, is_duplicate boolean, last_attempt_at timestamptz)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_last_attempt timestamptz;
  v_attempt_id uuid;
BEGIN
  -- Check if there was a verification attempt in the last 5 seconds
  SELECT created_at INTO v_last_attempt
  FROM public.task_verification_attempts
  WHERE session_id = p_session_id
    AND created_at > now() - INTERVAL '5 seconds'
  ORDER BY created_at DESC
  LIMIT 1;

  -- Insert the new attempt
  INSERT INTO public.task_verification_attempts (
    session_id, user_id, method, submitted_data, success, status, error_code, error
  ) VALUES (
    p_session_id, p_user_id, p_method, p_submitted_data, p_success, p_status, p_error_code, p_error
  ) RETURNING id INTO v_attempt_id;

  RETURN QUERY
  SELECT
    v_attempt_id,
    v_last_attempt IS NOT NULL as is_duplicate,
    v_last_attempt as last_attempt_at;
END;
$function$;

-- RPC Function: Atomic reward transaction - prevent double-crediting
CREATE OR REPLACE FUNCTION public.grant_task_reward_atomic(
  p_session_id uuid,
  p_user_id uuid,
  p_task_id uuid,
  p_reward_amount numeric,
  p_repeat_number integer DEFAULT 1
)
RETURNS TABLE (
  success boolean,
  completion_id uuid,
  error_message text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_session public.task_sessions%ROWTYPE;
  v_task public.sponsored_tasks%ROWTYPE;
  v_existing_completion uuid;
  v_completion_id uuid;
BEGIN
  -- Start transaction with highest isolation level
  SET TRANSACTION ISOLATION LEVEL SERIALIZABLE;

  -- Lock session first
  SELECT * INTO v_session FROM public.task_sessions
  WHERE id = p_session_id
  FOR UPDATE;

  IF v_session.id IS NULL THEN
    RETURN QUERY SELECT false, null::uuid, 'Session not found'::text;
    RETURN;
  END IF;

  -- Check if already rewarded
  IF v_session.rewarded_at IS NOT NULL THEN
    RETURN QUERY SELECT false, v_session.completion_id, 'Session already rewarded'::text;
    RETURN;
  END IF;

  -- Lock task to check spent/completed count
  SELECT * INTO v_task FROM public.sponsored_tasks
  WHERE id = p_task_id
  FOR UPDATE;

  -- Check if completion already exists (duplicate protection)
  SELECT id INTO v_existing_completion FROM public.task_completions
  WHERE user_id = p_user_id
    AND task_id = p_task_id
    AND repeat_number = p_repeat_number
  LIMIT 1;

  IF v_existing_completion IS NOT NULL THEN
    RETURN QUERY SELECT false, v_existing_completion, 'Task already completed for this repeat'::text;
    RETURN;
  END IF;

  -- Create completion entry - this is the source of truth
  INSERT INTO public.task_completions (
    user_id, task_id, reward_amount, verified, repeat_number
  ) VALUES (
    p_user_id, p_task_id, p_reward_amount, true, p_repeat_number
  ) RETURNING id INTO v_completion_id;

  -- Update session to mark as rewarded
  UPDATE public.task_sessions
  SET
    status = 'rewarded',
    completion_id = v_completion_id,
    rewarded_at = now(),
    updated_at = now()
  WHERE id = p_session_id;

  -- Update task spent amount and completion count
  UPDATE public.sponsored_tasks
  SET
    spent = spent + p_reward_amount,
    completed_count = completed_count + 1,
    updated_at = now()
  WHERE id = p_task_id;

  RETURN QUERY SELECT true, v_completion_id, null::text;

EXCEPTION WHEN unique_violation THEN
  -- Catch duplicate on task_completions unique constraint
  RETURN QUERY SELECT false, null::uuid, 'Task completion already recorded'::text;
WHEN serialization_failure THEN
  -- Catch concurrent modification under SERIALIZABLE isolation
  RETURN QUERY SELECT false, null::uuid, 'Concurrent modification detected. Please try again'::text;
END;
$function$;

-- Comment documenting the verification state machine
COMMENT ON TABLE public.task_sessions IS
  'Task completion sessions with state tracking: '
  'not_started → in_progress → verification → verified → rewarded '
  'or verification_failed → pending_review → verified → rewarded. '
  'Reward locking prevents concurrent verification processing.';

COMMENT ON TABLE public.task_verification_attempts IS
  'Audit trail of all verification attempts. Used for detecting replay attacks '
  'and duplicate verification requests within time windows.';


-- -----------------------------------------------------------------------------
-- 20260906120000_admin_user_supervision.sql
-- -----------------------------------------------------------------------------
ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS last_active_at timestamptz;

CREATE INDEX IF NOT EXISTS idx_profiles_last_active_at
  ON public.profiles(last_active_at DESC);

CREATE TABLE IF NOT EXISTS public.admin_user_notes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  admin_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE RESTRICT,
  note text NOT NULL CHECK (char_length(trim(note)) > 0),
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.admin_user_notes ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Admins read user notes" ON public.admin_user_notes;
CREATE POLICY "Admins read user notes" ON public.admin_user_notes
  FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid()));

CREATE OR REPLACE FUNCTION public.touch_user_activity()
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
  UPDATE public.profiles
  SET last_active_at = now()
  WHERE id = auth.uid();
$$;

CREATE OR REPLACE FUNCTION public.admin_set_user_status(
  p_user_id uuid,
  p_suspended boolean
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role text;
BEGIN
  SELECT role INTO v_role FROM public.admin_users WHERE user_id = auth.uid();
  IF v_role IS NULL OR v_role NOT IN ('admin', 'super_admin', 'moderator') THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  UPDATE public.profiles
  SET is_banned = p_suspended, updated_at = now()
  WHERE id = p_user_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'User not found'; END IF;

  INSERT INTO public.audit_logs(actor_id, action, target_type, target_id, details)
  VALUES (auth.uid(), CASE WHEN p_suspended THEN 'suspend_user' ELSE 'unsuspend_user' END,
    'profiles', p_user_id, jsonb_build_object('suspended', p_suspended));

  RETURN jsonb_build_object('success', true, 'is_banned', p_suspended);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_adjust_user_balance(
  p_user_id uuid,
  p_amount numeric,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role text;
  v_balance numeric;
  v_new_balance numeric;
BEGIN
  SELECT role INTO v_role FROM public.admin_users WHERE user_id = auth.uid();
  IF v_role IS NULL OR v_role NOT IN ('admin', 'super_admin', 'finance') THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;
  IF p_amount IS NULL OR p_amount = 0 OR char_length(trim(coalesce(p_reason, ''))) = 0 THEN
    RAISE EXCEPTION 'A non-zero amount and reason are required';
  END IF;

  SELECT wallet_balance INTO v_balance
  FROM public.profiles WHERE id = p_user_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'User not found'; END IF;
  v_new_balance := v_balance + p_amount;
  IF v_new_balance < 0 THEN RAISE EXCEPTION 'Adjustment exceeds current balance'; END IF;

  UPDATE public.profiles
  SET wallet_balance = v_new_balance, updated_at = now()
  WHERE id = p_user_id;

  INSERT INTO public.transactions(user_id, type, amount, balance_after, description, metadata)
  VALUES (p_user_id, 'adjustment', p_amount, v_new_balance, trim(p_reason),
    jsonb_build_object('admin_id', auth.uid(), 'reason', trim(p_reason)));

  INSERT INTO public.audit_logs(actor_id, action, target_type, target_id, details)
  VALUES (auth.uid(), 'adjust_user_balance', 'profiles', p_user_id,
    jsonb_build_object('amount', p_amount, 'reason', trim(p_reason)));

  RETURN jsonb_build_object('success', true, 'balance_after', v_new_balance);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_add_user_note(
  p_user_id uuid,
  p_note text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role text;
BEGIN
  SELECT role INTO v_role FROM public.admin_users WHERE user_id = auth.uid();
  IF v_role IS NULL OR v_role NOT IN ('admin', 'super_admin', 'moderator') THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;
  IF char_length(trim(coalesce(p_note, ''))) = 0 THEN
    RAISE EXCEPTION 'A note is required';
  END IF;

  INSERT INTO public.admin_user_notes(user_id, admin_id, note)
  VALUES (p_user_id, auth.uid(), trim(p_note));
  RETURN jsonb_build_object('success', true);
END;
$$;

REVOKE ALL ON FUNCTION public.touch_user_activity() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.touch_user_activity() TO authenticated;
REVOKE ALL ON FUNCTION public.admin_set_user_status(uuid, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_set_user_status(uuid, boolean) TO authenticated;
REVOKE ALL ON FUNCTION public.admin_adjust_user_balance(uuid, numeric, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_adjust_user_balance(uuid, numeric, text) TO authenticated;
REVOKE ALL ON FUNCTION public.admin_add_user_note(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_add_user_note(uuid, text) TO authenticated;


-- -----------------------------------------------------------------------------
-- 20260907090000_admin_user_read_policies.sql
-- -----------------------------------------------------------------------------
-- Admin Users supervision needs read-only access to user records and their
-- related activity. Mutations remain restricted to the existing RPCs.

DROP POLICY IF EXISTS "select_admin_profiles" ON public.profiles;
CREATE POLICY "select_admin_profiles" ON public.profiles
  FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1
    FROM public.admin_users
    WHERE user_id = auth.uid()
      AND role IN ('admin', 'super_admin', 'moderator', 'finance')
  ));

DROP POLICY IF EXISTS "select_admin_mining_sessions" ON public.mining_sessions;
CREATE POLICY "select_admin_mining_sessions" ON public.mining_sessions
  FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1
    FROM public.admin_users
    WHERE user_id = auth.uid()
      AND role IN ('admin', 'super_admin', 'moderator', 'finance')
  ));

DROP POLICY IF EXISTS "select_admin_ad_views" ON public.ad_views;
CREATE POLICY "select_admin_ad_views" ON public.ad_views
  FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1
    FROM public.admin_users
    WHERE user_id = auth.uid()
      AND role IN ('admin', 'super_admin', 'moderator', 'finance')
  ));

DROP POLICY IF EXISTS "select_admin_referrals" ON public.referrals;
CREATE POLICY "select_admin_referrals" ON public.referrals
  FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1
    FROM public.admin_users
    WHERE user_id = auth.uid()
      AND role IN ('admin', 'super_admin', 'moderator', 'finance')
  ));

DROP POLICY IF EXISTS "select_admin_transactions" ON public.transactions;
CREATE POLICY "select_admin_transactions" ON public.transactions
  FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1
    FROM public.admin_users
    WHERE user_id = auth.uid()
      AND role IN ('admin', 'super_admin', 'moderator', 'finance')
  ));

DROP POLICY IF EXISTS "select_admin_withdrawals" ON public.withdrawal_requests;
CREATE POLICY "select_admin_withdrawals" ON public.withdrawal_requests
  FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1
    FROM public.admin_users
    WHERE user_id = auth.uid()
      AND role IN ('admin', 'super_admin', 'moderator', 'finance')
  ));

-- STALE SNAPSHOT: This consolidated bundle is not replayed by Supabase.
-- The authoritative schema source is timestamped files in supabase/migrations/.
-- Do not use this file for a fresh database or remote migration repair.

DROP POLICY IF EXISTS "select_admin_crypto_swaps" ON public.crypto_swap_requests;
CREATE POLICY "select_admin_crypto_swaps" ON public.crypto_swap_requests
  FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1
    FROM public.admin_users
    WHERE user_id = auth.uid()
      AND role IN ('admin', 'super_admin', 'moderator', 'finance')
  ));

-- -----------------------------------------------------------------------------
-- 20260907100000_repair_task_banner_storage.sql
-- -----------------------------------------------------------------------------
-- Ensure task banner uploads remain available in projects where the original
-- storage migration was applied incompletely.
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
  'task-banners',
  'task-banners',
  true,
  5242880,
  ARRAY['image/jpeg', 'image/png', 'image/webp']
)
ON CONFLICT (id) DO UPDATE SET
  public = EXCLUDED.public,
  file_size_limit = EXCLUDED.file_size_limit,
  allowed_mime_types = EXCLUDED.allowed_mime_types;

DROP POLICY IF EXISTS "Public can view task banners" ON storage.objects;
CREATE POLICY "Public can view task banners"
  ON storage.objects FOR SELECT
  USING (bucket_id = 'task-banners');

DROP POLICY IF EXISTS "Creators can upload task banners" ON storage.objects;
CREATE POLICY "Creators can upload task banners"
  ON storage.objects FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id = 'task-banners'
    AND (
      (storage.foldername(name))[1] = auth.uid()::text
      OR EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid())
    )
  );

-- -----------------------------------------------------------------------------
-- 20260911090000_advertising_page_toggle.sql
-- -----------------------------------------------------------------------------
ALTER TABLE platform_settings
  ADD COLUMN IF NOT EXISTS advertising_enabled boolean NOT NULL DEFAULT true;

DROP VIEW IF EXISTS public_settings_view;

CREATE VIEW public_settings_view AS
  SELECT
    exchange_rate_fcx_usd,
    mining_duration_hours,
    base_mining_reward,
    ad_boost_multiplier,
    daily_bonus_base,
    daily_bonus_max,
    referral_reward_referrer,
    referral_reward_referred,
    min_withdrawal_fcx,
    withdrawal_fee_percent,
    max_mining_level,
    adsgram_enabled,
    monetag_enabled,
    adsgram_block_id,
    monetag_zone_id,
    monetag_sdk_url,
    max_ads_per_session,
    nowpayments_enabled,
    min_deposit_usd,
    platform_fee_percent,
    maintenance_mode,
    advertising_enabled,
    signup_bonus
  FROM platform_settings
  WHERE id = 1;

ALTER VIEW public_settings_view OWNER TO postgres;
GRANT SELECT ON public_settings_view TO anon, authenticated;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260912000000_complete_referral_system.sql
-- -----------------------------------------------------------------------------
-- Complete, configurable referral attribution, qualification, and reporting.

ALTER TABLE public.platform_settings
  ADD COLUMN IF NOT EXISTS referral_enabled boolean NOT NULL DEFAULT true,
  ADD COLUMN IF NOT EXISTS referral_reward_type text NOT NULL DEFAULT 'fixed',
  ADD COLUMN IF NOT EXISTS referral_reward_amount numeric(20,4) NOT NULL DEFAULT 0.5,
  ADD COLUMN IF NOT EXISTS referral_qualification_requirement text NOT NULL DEFAULT 'full_mining_ads',
  ADD COLUMN IF NOT EXISTS referral_max_reward numeric(20,4) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS referral_multi_level_enabled boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS referral_level_2_reward numeric(20,4) NOT NULL DEFAULT 0;

ALTER TABLE public.platform_settings
  DROP CONSTRAINT IF EXISTS platform_settings_referral_reward_type_check,
  DROP CONSTRAINT IF EXISTS platform_settings_referral_qualification_check;

ALTER TABLE public.platform_settings
  ADD CONSTRAINT platform_settings_referral_reward_type_check
    CHECK (referral_reward_type IN ('fixed', 'percentage')),
  ADD CONSTRAINT platform_settings_referral_qualification_check
    CHECK (referral_qualification_requirement IN ('first_earning', 'full_mining_ads', 'manual'));

UPDATE public.platform_settings
SET referral_reward_amount = referral_reward_referrer,
    referral_max_reward = COALESCE(referral_max_reward, 0)
WHERE id = 1;

ALTER TABLE public.referrals
  ADD COLUMN IF NOT EXISTS disqualified_at timestamptz,
  ADD COLUMN IF NOT EXISTS qualification_source_id uuid,
  ADD COLUMN IF NOT EXISTS qualification_source_type text,
  ADD COLUMN IF NOT EXISTS qualification_metadata jsonb;

ALTER TABLE public.referrals
  DROP CONSTRAINT IF EXISTS referrals_status_check;

UPDATE public.referrals SET status = 'active' WHERE status = 'completed';

ALTER TABLE public.referrals
  ADD CONSTRAINT referrals_status_check
    CHECK (status IN ('pending', 'active', 'disqualified'));

DROP INDEX IF EXISTS public.idx_referral_reward_transaction;
CREATE UNIQUE INDEX IF NOT EXISTS idx_referral_reward_transaction
  ON public.transactions (user_id, type, reference_id)
  WHERE type = 'referral' AND reference_id IS NOT NULL;

CREATE OR REPLACE FUNCTION public.process_referral(
  p_referred_id uuid,
  p_referral_identifier text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_referrer public.profiles%ROWTYPE;
  v_referred public.profiles%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_referral_id uuid;
  v_identifier text := NULLIF(btrim(p_referral_identifier), '');
BEGIN
  IF v_identifier IS NULL OR length(v_identifier) > 128 THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid referral link');
  END IF;

  SELECT * INTO v_settings FROM public.platform_settings WHERE id = 1;
  IF NOT COALESCE(v_settings.referral_enabled, true) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Referral program is inactive');
  END IF;

  SELECT * INTO v_referred FROM public.profiles WHERE id = p_referred_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Referred user not found');
  END IF;
  IF v_referred.referred_by IS NOT NULL
     OR EXISTS (SELECT 1 FROM public.referrals WHERE referred_id = p_referred_id) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Already referred');
  END IF;

  -- The signed Telegram start parameter may contain the canonical numeric ID.
  -- Legacy immutable referral codes remain valid during the rollout.
  SELECT * INTO v_referrer
  FROM public.profiles
  WHERE telegram_id::text = v_identifier
     OR referral_code = v_identifier
     OR id::text = v_identifier
  LIMIT 1
  FOR SHARE;

  IF NOT FOUND OR v_referrer.is_banned THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid referral link');
  END IF;
  IF v_referrer.id = p_referred_id THEN
    RETURN jsonb_build_object('success', false, 'error', 'Cannot refer yourself');
  END IF;

  UPDATE public.profiles SET referred_by = v_referrer.id WHERE id = p_referred_id;
  INSERT INTO public.referrals (
    referrer_id, referred_id, reward_amount, referrer_reward, referred_reward, status
  ) VALUES (
    v_referrer.id,
    p_referred_id,
    CASE WHEN v_settings.referral_reward_type = 'percentage'
      THEN GREATEST(v_settings.referral_reward_amount, 0)
      ELSE CASE WHEN v_settings.referral_max_reward > 0
        THEN LEAST(GREATEST(v_settings.referral_reward_amount, 0), v_settings.referral_max_reward)
        ELSE GREATEST(v_settings.referral_reward_amount, 0) END
    END,
    CASE WHEN v_settings.referral_reward_type = 'fixed'
      THEN CASE WHEN v_settings.referral_max_reward > 0
        THEN LEAST(GREATEST(v_settings.referral_reward_amount, 0), v_settings.referral_max_reward)
        ELSE GREATEST(v_settings.referral_reward_amount, 0) END
      ELSE 0
    END,
    0,
    'pending'
  )
  ON CONFLICT (referred_id) DO NOTHING
  RETURNING id INTO v_referral_id;

  IF v_referral_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Already referred');
  END IF;
  RETURN jsonb_build_object('success', true, 'referral_id', v_referral_id, 'referrer_id', v_referrer.id, 'status', 'pending');
END;
$function$;

CREATE OR REPLACE FUNCTION public.settle_referral_for_user(
  p_referred_id uuid,
  p_source_id uuid,
  p_source_type text,
  p_source_amount numeric DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_referral public.referrals%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_reward numeric(20,4);
  v_new_balance numeric(20,4);
  v_transaction_id uuid;
BEGIN
  SELECT * INTO v_settings FROM public.platform_settings WHERE id = 1;
  SELECT * INTO v_referral
  FROM public.referrals
  WHERE referred_id = p_referred_id AND status = 'pending'
  FOR UPDATE;
  IF NOT FOUND OR v_settings.referral_qualification_requirement = 'manual' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Referral is not eligible');
  END IF;

  IF v_settings.referral_qualification_requirement = 'full_mining_ads'
     AND p_source_type <> 'mining_session' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Qualification action is incomplete');
  END IF;

  IF v_settings.referral_reward_type = 'percentage' THEN
    v_reward := GREATEST(COALESCE(p_source_amount, 0), 0) * GREATEST(v_settings.referral_reward_amount, 0) / 100;
  ELSE
    v_reward := GREATEST(v_referral.referrer_reward, 0);
  END IF;
  IF COALESCE(v_settings.referral_max_reward, 0) > 0 THEN
    v_reward := LEAST(v_reward, v_settings.referral_max_reward);
  END IF;
  v_reward := GREATEST(v_reward, 0);

  SELECT wallet_balance INTO v_new_balance
  FROM public.profiles WHERE id = v_referral.referrer_id FOR UPDATE;
  IF v_new_balance IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Referrer wallet not found');
  END IF;
  v_new_balance := v_new_balance + v_reward;
  UPDATE public.profiles
  SET wallet_balance = v_new_balance,
      total_earned = total_earned + v_reward,
      referral_count = referral_count + 1,
      updated_at = now()
  WHERE id = v_referral.referrer_id;

  UPDATE public.referrals
  SET status = 'active', rewarded_at = now(), qualification_source_id = p_source_id,
      qualification_source_type = p_source_type,
      qualification_metadata = jsonb_build_object('source_amount', p_source_amount)
  WHERE id = v_referral.id;

  INSERT INTO public.transactions (
    user_id, type, amount, balance_after, description, reference_id, metadata
  ) VALUES (
    v_referral.referrer_id, 'referral', v_reward, v_new_balance,
    'Referral reward', v_referral.id,
    jsonb_build_object('referred_id', p_referred_id, 'qualification_source_id', p_source_id, 'qualification_source_type', p_source_type)
  )
  ON CONFLICT (user_id, type, reference_id) WHERE type = 'referral' AND reference_id IS NOT NULL DO NOTHING
  RETURNING id INTO v_transaction_id;

  IF COALESCE(v_settings.referral_multi_level_enabled, false) THEN
    DECLARE
      v_parent public.referrals%ROWTYPE;
      v_level_two_balance numeric(20,4);
    BEGIN
      SELECT parent.* INTO v_parent
      FROM public.referrals parent
      WHERE parent.referred_id = v_referral.referrer_id AND parent.status = 'active'
      FOR UPDATE;
      IF FOUND AND v_settings.referral_level_2_reward > 0 THEN
        SELECT wallet_balance INTO v_level_two_balance FROM public.profiles WHERE id = v_parent.referrer_id FOR UPDATE;
        UPDATE public.profiles SET wallet_balance = v_level_two_balance + v_settings.referral_level_2_reward,
          total_earned = total_earned + v_settings.referral_level_2_reward, updated_at = now()
        WHERE id = v_parent.referrer_id;
        INSERT INTO public.transactions (user_id, type, amount, balance_after, description, reference_id, metadata)
        VALUES (v_parent.referrer_id, 'referral', v_settings.referral_level_2_reward,
          v_level_two_balance + v_settings.referral_level_2_reward, 'Level 2 referral reward', v_referral.id,
          jsonb_build_object('level', 2, 'referred_id', p_referred_id, 'source_referral_id', v_referral.id))
        ON CONFLICT (user_id, type, reference_id) WHERE type = 'referral' AND reference_id IS NOT NULL DO NOTHING;
      END IF;
    END;
  END IF;

  RETURN jsonb_build_object('success', true, 'referral_id', v_referral.id, 'reward', v_reward, 'transaction_id', v_transaction_id);
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_referral_dashboard()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_profile public.profiles%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
BEGIN
  SELECT * INTO v_profile FROM public.profiles WHERE id = v_user_id;
  SELECT * INTO v_settings FROM public.platform_settings WHERE id = 1;
  RETURN jsonb_build_object(
    'total_referrals', (SELECT count(*) FROM public.referrals WHERE referrer_id = v_user_id),
    'active_referrals', (SELECT count(*) FROM public.referrals WHERE referrer_id = v_user_id AND status = 'active'),
    'pending_referrals', (SELECT count(*) FROM public.referrals WHERE referrer_id = v_user_id AND status = 'pending'),
    'disqualified_referrals', (SELECT count(*) FROM public.referrals WHERE referrer_id = v_user_id AND status = 'disqualified'),
    'fcx_earned', COALESCE((SELECT sum(amount) FROM public.transactions WHERE user_id = v_user_id AND type = 'referral'), 0),
    'referral_code', v_profile.referral_code,
    'referral_link', 'https://t.me/FaucetXbot/Rewards?startapp=ref_' || v_profile.telegram_id,
    'qualification_requirement', v_settings.referral_qualification_requirement,
    'reward_amount', v_settings.referral_reward_amount,
    'ledger', COALESCE((SELECT jsonb_agg(jsonb_build_object(
      'id', t.id, 'amount', t.amount, 'description', t.description, 'created_at', t.created_at,
      'source', COALESCE(p.first_name, p.username, 'Referral')
    ) ORDER BY t.created_at DESC) FROM public.transactions t
      LEFT JOIN public.profiles p ON p.id = (t.metadata->>'referred_id')::uuid
      WHERE t.user_id = v_user_id AND t.type = 'referral'), '[]'::jsonb),
    'referrals', COALESCE((SELECT jsonb_agg(jsonb_build_object(
      'id', r.id, 'referred_id', r.referred_id, 'first_name', p.first_name,
      'last_name', p.last_name, 'username', p.username, 'joined_at', r.created_at,
      'status', r.status, 'reward', CASE WHEN r.status = 'active' THEN r.referrer_reward ELSE 0 END
    ) ORDER BY r.created_at DESC) FROM public.referrals r JOIN public.profiles p ON p.id = r.referred_id
      WHERE r.referrer_id = v_user_id), '[]'::jsonb)
  );
END;
$function$;

DROP TRIGGER IF EXISTS transactions_settle_referral ON public.transactions;
DROP TRIGGER IF EXISTS mining_sessions_settle_referral ON public.mining_sessions;

CREATE OR REPLACE FUNCTION public.settle_referral_after_transaction()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $function$
DECLARE v_requirement text;
BEGIN
  SELECT referral_qualification_requirement INTO v_requirement FROM public.platform_settings WHERE id = 1;
  IF NEW.amount > 0 AND NEW.type IN ('mining', 'ad', 'task') AND v_requirement = 'first_earning' THEN
    PERFORM public.settle_referral_for_user(NEW.user_id, NEW.id, 'transaction', NEW.amount);
  END IF;
  RETURN NEW;
END;
$function$;

CREATE TRIGGER transactions_settle_referral
AFTER INSERT ON public.transactions FOR EACH ROW EXECUTE FUNCTION public.settle_referral_after_transaction();

CREATE OR REPLACE FUNCTION public.settle_referral_after_full_mining_ads()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $function$
DECLARE v_max_ads integer; v_requirement text;
BEGIN
  SELECT max_ads_per_session, referral_qualification_requirement INTO v_max_ads, v_requirement
  FROM public.platform_settings WHERE id = 1;
  IF v_requirement = 'full_mining_ads' AND v_max_ads > 0
     AND NEW.ads_watched >= v_max_ads AND OLD.ads_watched < v_max_ads THEN
    PERFORM public.settle_referral_for_user(NEW.user_id, NEW.id, 'mining_session', NEW.total_reward);
  END IF;
  RETURN NEW;
END;
$function$;

CREATE TRIGGER mining_sessions_settle_referral
AFTER UPDATE OF ads_watched ON public.mining_sessions
FOR EACH ROW WHEN (NEW.ads_watched > OLD.ads_watched)
EXECUTE FUNCTION public.settle_referral_after_full_mining_ads();

REVOKE EXECUTE ON FUNCTION public.process_referral(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.process_referral(uuid, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_referral_dashboard() TO authenticated;
REVOKE EXECUTE ON FUNCTION public.settle_referral_for_user(uuid, uuid, text, numeric) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.settle_referral_for_user(uuid, uuid, text, numeric) TO service_role;

CREATE OR REPLACE VIEW public.public_settings_view AS
SELECT exchange_rate_fcx_usd, mining_duration_hours, base_mining_reward, ad_boost_multiplier,
  daily_bonus_base, daily_bonus_max, referral_reward_referrer, referral_reward_referred,
  min_withdrawal_fcx, withdrawal_fee_percent, max_mining_level, adsgram_enabled, monetag_enabled,
  adsgram_block_id, monetag_zone_id, monetag_sdk_url, max_ads_per_session, nowpayments_enabled,
  min_deposit_usd, platform_fee_percent, maintenance_mode, advertising_enabled, signup_bonus,
  referral_enabled, referral_reward_type, referral_reward_amount, referral_qualification_requirement,
  referral_max_reward, referral_multi_level_enabled, referral_level_2_reward
FROM public.platform_settings WHERE id = 1;

ALTER VIEW public.public_settings_view OWNER TO postgres;
GRANT SELECT ON public.public_settings_view TO anon, authenticated;
NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260913000000_respect_enabled_ad_networks.sql
-- -----------------------------------------------------------------------------
-- Reward a mining ad once all currently enabled providers have verified it.
CREATE OR REPLACE FUNCTION public.verify_ad_view(p_ad_view_id uuid, p_provider text)
RETURNS jsonb AS $$
DECLARE
  v_ad public.ad_views%ROWTYPE;
  v_session public.mining_sessions%ROWTYPE;
  v_reward numeric(20,4);
  v_boost numeric(10,4);
  v_base numeric(20,4);
  v_max_ads int;
  v_current_ads int;
  v_adsgram_enabled boolean;
  v_monetag_enabled boolean;
  v_ready boolean;
BEGIN
  SELECT * INTO v_ad
  FROM public.ad_views
  WHERE id = p_ad_view_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Ad view not found');
  END IF;
  IF v_ad.user_id != auth.uid() THEN
    RETURN jsonb_build_object('success', false, 'error', 'Not your ad view');
  END IF;
  IF v_ad.rewarded THEN
    RETURN jsonb_build_object('success', false, 'error', 'Already rewarded');
  END IF;

  SELECT COALESCE(adsgram_enabled, false), COALESCE(monetag_enabled, false)
    INTO v_adsgram_enabled, v_monetag_enabled
  FROM public.platform_settings
  WHERE id = 1;

  IF NOT COALESCE(v_adsgram_enabled, false) AND NOT COALESCE(v_monetag_enabled, false) THEN
    RETURN jsonb_build_object('success', false, 'error', 'All ad networks unavailable');
  END IF;

  IF p_provider = 'adsgram' THEN
    IF NOT COALESCE(v_adsgram_enabled, false) THEN
      RETURN jsonb_build_object('success', false, 'error', 'Adsgram is disabled');
    END IF;
    UPDATE public.ad_views SET adsgram_verified = true WHERE id = p_ad_view_id;
  ELSIF p_provider = 'monetag' THEN
    IF NOT COALESCE(v_monetag_enabled, false) THEN
      RETURN jsonb_build_object('success', false, 'error', 'Monetag is disabled');
    END IF;
    UPDATE public.ad_views SET monetag_verified = true WHERE id = p_ad_view_id;
  ELSE
    RETURN jsonb_build_object('success', false, 'error', 'Invalid provider');
  END IF;

  SELECT * INTO v_ad FROM public.ad_views WHERE id = p_ad_view_id;

  v_ready := (v_adsgram_enabled AND v_ad.adsgram_verified)
    OR (v_monetag_enabled AND v_ad.monetag_verified);

  IF v_ready THEN
    SELECT ad_boost_multiplier, base_mining_reward, max_ads_per_session
      INTO v_boost, v_base, v_max_ads
    FROM public.platform_settings
    WHERE id = 1;

    IF v_ad.mining_session_id IS NOT NULL THEN
      SELECT * INTO v_session
      FROM public.mining_sessions
      WHERE id = v_ad.mining_session_id
      FOR UPDATE;
      IF NOT FOUND OR v_session.status <> 'active' THEN
        RETURN jsonb_build_object('success', false, 'error', 'Mining session is not active');
      END IF;
      v_current_ads := v_session.ads_watched;

      IF v_current_ads >= v_max_ads THEN
        RETURN jsonb_build_object('success', false, 'error', 'Maximum ads reached for this session');
      END IF;
    END IF;

    v_reward := v_boost * v_base;

    UPDATE public.ad_views
    SET rewarded = true, reward_amount = v_reward, verified_at = now()
    WHERE id = p_ad_view_id AND NOT rewarded;

    IF NOT FOUND THEN
      RETURN jsonb_build_object('success', false, 'error', 'Ad view was already rewarded');
    END IF;

    IF v_ad.mining_session_id IS NOT NULL THEN
      UPDATE public.mining_sessions
      SET ads_watched = ads_watched + 1,
          boost_multiplier = boost_multiplier + v_boost,
          total_reward = base_reward * (boost_multiplier + v_boost)
      WHERE id = v_ad.mining_session_id;
    END IF;

    UPDATE public.profiles
    SET total_ads_watched = COALESCE(total_ads_watched, 0) + 1
    WHERE id = v_ad.user_id;

    RETURN jsonb_build_object('success', true, 'rewarded', true, 'reward', v_reward);
  END IF;

  RETURN jsonb_build_object('success', true, 'rewarded', false, 'message', 'Waiting for enabled provider');
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20260913010000_repair_mining_ad_rewards.sql
-- -----------------------------------------------------------------------------
-- Make enabled ad providers award one mining boost per verified ad view.
CREATE OR REPLACE FUNCTION public.verify_ad_view(p_ad_view_id uuid, p_provider text)
RETURNS jsonb AS $$
DECLARE
  v_ad public.ad_views%ROWTYPE;
  v_session public.mining_sessions%ROWTYPE;
  v_reward numeric(20,4);
  v_boost numeric(10,4);
  v_base numeric(20,4);
  v_max_ads int;
  v_current_ads int;
  v_adsgram_enabled boolean;
  v_monetag_enabled boolean;
  v_ready boolean;
BEGIN
  SELECT * INTO v_ad
  FROM public.ad_views
  WHERE id = p_ad_view_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Ad view not found');
  END IF;
  IF v_ad.user_id != auth.uid() THEN
    RETURN jsonb_build_object('success', false, 'error', 'Not your ad view');
  END IF;
  IF v_ad.rewarded THEN
    RETURN jsonb_build_object('success', false, 'error', 'Already rewarded');
  END IF;

  SELECT COALESCE(adsgram_enabled, false), COALESCE(monetag_enabled, false)
    INTO v_adsgram_enabled, v_monetag_enabled
  FROM public.platform_settings
  WHERE id = 1;

  IF NOT v_adsgram_enabled AND NOT v_monetag_enabled THEN
    RETURN jsonb_build_object('success', false, 'error', 'All ad networks unavailable');
  END IF;

  IF p_provider = 'adsgram' THEN
    IF NOT v_adsgram_enabled THEN
      RETURN jsonb_build_object('success', false, 'error', 'Adsgram is disabled');
    END IF;
    UPDATE public.ad_views SET adsgram_verified = true WHERE id = p_ad_view_id;
  ELSIF p_provider = 'monetag' THEN
    IF NOT v_monetag_enabled THEN
      RETURN jsonb_build_object('success', false, 'error', 'Monetag is disabled');
    END IF;
    UPDATE public.ad_views SET monetag_verified = true WHERE id = p_ad_view_id;
  ELSE
    RETURN jsonb_build_object('success', false, 'error', 'Invalid provider');
  END IF;

  SELECT * INTO v_ad FROM public.ad_views WHERE id = p_ad_view_id;
  v_ready := (v_adsgram_enabled AND v_ad.adsgram_verified)
    OR (v_monetag_enabled AND v_ad.monetag_verified);

  IF v_ready THEN
    SELECT ad_boost_multiplier, base_mining_reward, max_ads_per_session
      INTO v_boost, v_base, v_max_ads
    FROM public.platform_settings
    WHERE id = 1;

    IF v_ad.mining_session_id IS NOT NULL THEN
      SELECT * INTO v_session
      FROM public.mining_sessions
      WHERE id = v_ad.mining_session_id
      FOR UPDATE;
      IF NOT FOUND OR v_session.status <> 'active' THEN
        RETURN jsonb_build_object('success', false, 'error', 'Mining session is not active');
      END IF;
      v_current_ads := v_session.ads_watched;

      IF v_current_ads >= v_max_ads THEN
        RETURN jsonb_build_object('success', false, 'error', 'Maximum ads reached for this session');
      END IF;
    END IF;

    v_reward := v_boost * v_base;

    UPDATE public.ad_views
    SET rewarded = true, reward_amount = v_reward, verified_at = now()
    WHERE id = p_ad_view_id AND NOT rewarded;

    IF NOT FOUND THEN
      RETURN jsonb_build_object('success', false, 'error', 'Ad view was already rewarded');
    END IF;

    IF v_ad.mining_session_id IS NOT NULL THEN
      UPDATE public.mining_sessions
      SET ads_watched = ads_watched + 1,
          boost_multiplier = boost_multiplier + v_boost,
          total_reward = base_reward * (boost_multiplier + v_boost)
      WHERE id = v_ad.mining_session_id;
    END IF;

    UPDATE public.profiles
    SET total_ads_watched = COALESCE(total_ads_watched, 0) + 1
    WHERE id = v_ad.user_id;

    RETURN jsonb_build_object('success', true, 'rewarded', true, 'reward', v_reward);
  END IF;

  RETURN jsonb_build_object('success', true, 'rewarded', false, 'message', 'Waiting for enabled provider');
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;
CREATE OR REPLACE FUNCTION public.verify_ad_view(
  p_ad_view_id uuid,
  p_provider text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ad public.ad_views%ROWTYPE;
  v_session public.mining_sessions%ROWTYPE;
  v_reward numeric(20,4);
  v_boost numeric(10,4);
  v_base numeric(20,4);
  v_max_ads int;
  v_current_ads int;
  v_adsgram_enabled boolean;
  v_monetag_enabled boolean;
  v_ready boolean;
BEGIN
  SELECT *
  INTO v_ad
  FROM public.ad_views
  WHERE id = p_ad_view_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'success', false,
      'error', 'Ad view not found'
    );
  END IF;

  IF v_ad.user_id != auth.uid() THEN
    RETURN jsonb_build_object(
      'success', false,
      'error', 'Not your ad view'
    );
  END IF;

  IF v_ad.rewarded THEN
    RETURN jsonb_build_object(
      'success', false,
      'error', 'Already rewarded'
    );
  END IF;

  SELECT
    COALESCE(adsgram_enabled, false),
    COALESCE(monetag_enabled, false)
  INTO
    v_adsgram_enabled,
    v_monetag_enabled
  FROM public.platform_settings
  WHERE id = 1;

  IF NOT v_adsgram_enabled AND NOT v_monetag_enabled THEN
    RETURN jsonb_build_object(
      'success', false,
      'error', 'All ad networks unavailable'
    );
  END IF;

  IF p_provider = 'adsgram' THEN
    IF NOT v_adsgram_enabled THEN
      RETURN jsonb_build_object(
        'success', false,
        'error', 'Adsgram is disabled'
      );
    END IF;

    UPDATE public.ad_views
    SET adsgram_verified = true
    WHERE id = p_ad_view_id;

  ELSIF p_provider = 'monetag' THEN
    IF NOT v_monetag_enabled THEN
      RETURN jsonb_build_object(
        'success', false,
        'error', 'Monetag is disabled'
      );
    END IF;

    UPDATE public.ad_views
    SET monetag_verified = true
    WHERE id = p_ad_view_id;

  ELSE
    RETURN jsonb_build_object(
      'success', false,
      'error', 'Invalid provider'
    );
  END IF;

  SELECT *
  INTO v_ad
  FROM public.ad_views
  WHERE id = p_ad_view_id;

  v_ready :=
    (v_adsgram_enabled AND v_ad.adsgram_verified)
    OR
    (v_monetag_enabled AND v_ad.monetag_verified);

  IF v_ready THEN
    SELECT
      ad_boost_multiplier,
      base_mining_reward,
      max_ads_per_session
    INTO
      v_boost,
      v_base,
      v_max_ads
    FROM public.platform_settings
    WHERE id = 1;

    IF v_ad.mining_session_id IS NOT NULL THEN
      SELECT *
      INTO v_session
      FROM public.mining_sessions
      WHERE id = v_ad.mining_session_id
      FOR UPDATE;

      IF NOT FOUND OR v_session.status <> 'active' THEN
        RETURN jsonb_build_object(
          'success', false,
          'error', 'Mining session is not active'
        );
      END IF;

      v_current_ads := v_session.ads_watched;

      IF v_current_ads >= v_max_ads THEN
        RETURN jsonb_build_object(
          'success', false,
          'error', 'Maximum ads reached for this session'
        );
      END IF;
    END IF;

    v_reward := v_boost * v_base;

    UPDATE public.ad_views
    SET
      rewarded = true,
      reward_amount = v_reward,
      verified_at = now()
    WHERE id = p_ad_view_id
      AND NOT rewarded;

    IF NOT FOUND THEN
      RETURN jsonb_build_object(
        'success', false,
        'error', 'Ad view was already rewarded'
      );
    END IF;

    IF v_ad.mining_session_id IS NOT NULL THEN
      UPDATE public.mining_sessions
      SET
        ads_watched = ads_watched + 1,
        boost_multiplier = boost_multiplier + v_boost,
        total_reward = base_reward * (boost_multiplier + v_boost)
      WHERE id = v_ad.mining_session_id;
    END IF;

    UPDATE public.profiles
    SET total_ads_watched = COALESCE(total_ads_watched, 0) + 1
    WHERE id = v_ad.user_id;

    RETURN jsonb_build_object(
      'success', true,
      'rewarded', true,
      'reward', v_reward
    );
  END IF;

  RETURN jsonb_build_object(
    'success', true,
    'rewarded', false,
    'message', 'Waiting for enabled provider'
  );
END;
$$;

REVOKE EXECUTE
ON FUNCTION public.verify_ad_view(uuid, text)
FROM PUBLIC;

GRANT EXECUTE
ON FUNCTION public.verify_ad_view(uuid, text)
TO authenticated;

NOTIFY pgrst, 'reload schema';
REVOKE EXECUTE ON FUNCTION public.verify_ad_view(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.verify_ad_view(uuid, text) TO authenticated;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260913020000_two_ad_mining_boost.sql
-- -----------------------------------------------------------------------------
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
SET search_path = public
AS $$
DECLARE
  v_ad public.ad_views%ROWTYPE;
  v_session public.mining_sessions%ROWTYPE;
  v_reward numeric(20,4);
  v_boost numeric(10,4);
  v_base numeric(20,4);
  v_max_ads integer;
  v_adsgram_enabled boolean;
  v_monetag_enabled boolean;
  v_completion_count integer;
BEGIN
  SELECT * INTO v_ad
  FROM public.ad_views
  WHERE id = p_ad_view_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Ad view not found');
  END IF;
  IF v_ad.user_id <> auth.uid() THEN
    RETURN jsonb_build_object('success', false, 'error', 'Not your ad view');
  END IF;
  IF v_ad.rewarded THEN
    RETURN jsonb_build_object('success', true, 'rewarded', true, 'reward', v_ad.reward_amount);
  END IF;
  IF v_ad.mining_session_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining reward ledger required');
  END IF;
  IF p_event_id IS NOT NULL AND p_event_id = ANY(COALESCE(v_ad.completion_event_ids, '{}'::text[])) THEN
    RETURN jsonb_build_object('success', true, 'rewarded', v_ad.rewarded, 'reward', v_ad.reward_amount, 'message', 'Ad event already verified');
  END IF;

  SELECT COALESCE(adsgram_enabled, false), COALESCE(monetag_enabled, false)
  INTO v_adsgram_enabled, v_monetag_enabled
  FROM public.platform_settings WHERE id = 1;

  IF p_provider = 'adsgram' AND NOT v_adsgram_enabled THEN
    RETURN jsonb_build_object('success', false, 'error', 'Adsgram is disabled');
  ELSIF p_provider = 'monetag' AND NOT v_monetag_enabled THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag is disabled');
  ELSIF p_provider NOT IN ('adsgram', 'monetag') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid provider');
  END IF;

  IF v_ad.completion_provider IS NOT NULL AND v_ad.completion_provider <> p_provider THEN
    RETURN jsonb_build_object('success', false, 'error', 'Ad provider sequence changed');
  END IF;

  v_completion_count := LEAST(COALESCE(v_ad.completion_count, 0) + 1, 2);
  UPDATE public.ad_views
  SET completion_count = v_completion_count,
      completion_provider = p_provider,
      completion_event_ids = CASE
        WHEN p_event_id IS NULL THEN completion_event_ids
        ELSE array_append(completion_event_ids, p_event_id)
      END,
      adsgram_verified = adsgram_verified OR p_provider = 'adsgram',
      monetag_verified = monetag_verified OR p_provider = 'monetag'
  WHERE id = p_ad_view_id;

  IF v_completion_count < 2 THEN
    RETURN jsonb_build_object('success', true, 'rewarded', false, 'message', 'Ad 1 of 2 verified');
  END IF;

  SELECT * INTO v_session
  FROM public.mining_sessions
  WHERE id = v_ad.mining_session_id
  FOR UPDATE;
  IF NOT FOUND OR v_session.status <> 'active' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining session is not active');
  END IF;

  SELECT ad_boost_multiplier, base_mining_reward, max_ads_per_session
  INTO v_boost, v_base, v_max_ads
  FROM public.platform_settings WHERE id = 1;
  IF v_session.ads_watched >= v_max_ads THEN
    RETURN jsonb_build_object('success', false, 'error', 'Maximum ads reached for this session');
  END IF;

  v_reward := v_boost * v_base;
  UPDATE public.ad_views
  SET rewarded = true, reward_amount = v_reward, verified_at = now()
  WHERE id = p_ad_view_id AND NOT rewarded;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', true, 'rewarded', true, 'reward', v_reward);
  END IF;

  UPDATE public.mining_sessions
  SET ads_watched = ads_wat  ALTER TABLE public.ad_views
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
  SET search_path = public
  AS $$
  DECLARE
    v_ad public.ad_views%ROWTYPE;
    v_session public.mining_sessions%ROWTYPE;
    v_reward numeric(20,4);
    v_boost numeric(10,4);
    v_base numeric(20,4);
    v_max_ads integer;
    v_adsgram_enabled boolean;
    v_monetag_enabled boolean;
    v_completion_count integer;
  BEGIN
    SELECT * INTO v_ad
    FROM public.ad_views
    WHERE id = p_ad_view_id
    FOR UPDATE;
  
    IF NOT FOUND THEN
      RETURN jsonb_build_object('success', false, 'error', 'Ad view not found');
    END IF;
  
    IF v_ad.user_id <> auth.uid() THEN
      RETURN jsonb_build_object('success', false, 'error', 'Not your ad view');
    END IF;
  
    IF v_ad.rewarded THEN
      RETURN jsonb_build_object(
        'success', true,
        'rewarded', true,
        'reward', v_ad.reward_amount
      );
    END IF;
  
    IF v_ad.mining_session_id IS NULL THEN
      RETURN jsonb_build_object(
        'success', false,
        'error', 'Mining reward ledger required'
      );
    END IF;
  
    IF p_event_id IS NOT NULL
       AND p_event_id = ANY(COALESCE(v_ad.completion_event_ids, '{}'::text[])) THEN
      RETURN jsonb_build_object(
        'success', true,
        'rewarded', v_ad.rewarded,
        'reward', v_ad.reward_amount,
        'message', 'Ad event already verified'
      );
    END IF;
  
    SELECT
      COALESCE(adsgram_enabled, false),
      COALESCE(monetag_enabled, false)
    INTO
      v_adsgram_enabled,
      v_monetag_enabled
    FROM public.platform_settings
    WHERE id = 1;
  
    IF p_provider = 'adsgram' AND NOT v_adsgram_enabled THEN
      RETURN jsonb_build_object(
        'success', false,
        'error', 'Adsgram is disabled'
      );
    ELSIF p_provider = 'monetag' AND NOT v_monetag_enabled THEN
      RETURN jsonb_build_object(
        'success', false,
        'error', 'Monetag is disabled'
      );
    ELSIF p_provider NOT IN ('adsgram', 'monetag') THEN
      RETURN jsonb_build_object(
        'success', false,
        'error', 'Invalid provider'
      );
    END IF;
  
    IF v_ad.completion_provider IS NOT NULL
       AND v_ad.completion_provider <> p_provider THEN
      RETURN jsonb_build_object(
        'success', false,
        'error', 'Ad provider sequence changed'
      );
    END IF;
  
    v_completion_count :=
      LEAST(COALESCE(v_ad.completion_count, 0) + 1, 2);
  
    UPDATE public.ad_views
    SET
      completion_count = v_completion_count,
      completion_provider = p_provider,
      completion_event_ids = CASE
        WHEN p_event_id IS NULL THEN completion_event_ids
        ELSE array_append(completion_event_ids, p_event_id)
      END,
      adsgram_verified =
        adsgram_verified OR p_provider = 'adsgram',
      monetag_verified =
        monetag_verified OR p_provider = 'monetag'
    WHERE id = p_ad_view_id;
  
    IF v_completion_count < 2 THEN
      RETURN jsonb_build_object(
        'success', true,
        'rewarded', false,
        'message', 'Ad 1 of 2 verified'
      );
    END IF;
  
    SELECT *
    INTO v_session
    FROM public.mining_sessions
    WHERE id = v_ad.mining_session_id
    FOR UPDATE;
  
    IF NOT FOUND OR v_session.status <> 'active' THEN
      RETURN jsonb_build_object(
        'success', false,
        'error', 'Mining session is not active'
      );
    END IF;
  
    SELECT
      ad_boost_multiplier,
      base_mining_reward,
      max_ads_per_session
    INTO
      v_boost,
      v_base,
      v_max_ads
    FROM public.platform_settings
    WHERE id = 1;
  
    IF v_session.ads_watched >= v_max_ads THEN
      RETURN jsonb_build_object(
        'success', false,
        'error', 'Maximum ads reached for this session'
      );
    END IF;
  
    v_reward := v_boost * v_base;
  
    UPDATE public.ad_views
    SET
      rewarded = true,
      reward_amount = v_reward,
      verified_at = now()
    WHERE id = p_ad_view_id
      AND NOT rewarded;
  
    IF NOT FOUND THEN
      RETURN jsonb_build_object(
        'success', true,
        'rewarded', true,
        'reward', v_reward
      );
    END IF;
  
    UPDATE public.mining_sessions
    SET
      ads_watched = ads_watched + 1,
      boost_multiplier = boost_multiplier + v_boost,
      total_reward = base_reward * (boost_multiplier + v_boost)
    WHERE id = v_ad.mining_session_id;
  
    UPDATE public.profiles
    SET total_ads_watched = COALESCE(total_ads_watched, 0) + 1
    WHERE id = v_ad.user_id;
  
    RETURN jsonb_build_object(
      'success', true,
      'rewarded', true,
      'reward', v_reward
    );
  END;
  $$;
  
  GRANT EXECUTE
  ON FUNCTION public.verify_ad_view(uuid, text, text)
  TO authenticated;
  
  NOTIFY pgrst, 'reload schema';ched + 1,
      boost_multiplier = boost_multiplier + v_boost,
      total_reward = base_reward * (boost_multiplier + v_boost)
  WHERE id = v_ad.mining_session_id;

  UPDATE public.profiles
  SET total_ads_watched = COALESCE(total_ads_watched, 0) + 1
  WHERE id = v_ad.user_id;

  RETURN jsonb_build_object('success', true, 'rewarded', true, 'reward', v_reward);
END;
$$;

GRANT EXECUTE ON FUNCTION public.verify_ad_view(uuid, text, text) TO authenticated;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260914090000_anti_abuse_risk_controls.sql
-- -----------------------------------------------------------------------------
-- Server-side anti-abuse controls. Raw IP addresses and device identifiers are never stored.
CREATE EXTENSION IF NOT EXISTS pgcrypto;

ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS risk_score integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS risk_level text NOT NULL DEFAULT 'normal',
  ADD COLUMN IF NOT EXISTS risk_reasons jsonb NOT NULL DEFAULT '[]'::jsonb,
  ADD COLUMN IF NOT EXISTS risk_updated_at timestamptz;

ALTER TABLE public.withdrawal_requests
  ADD COLUMN IF NOT EXISTS risk_review_required boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS risk_score_at_request integer,
  ADD COLUMN IF NOT EXISTS risk_reasons_at_request jsonb;

ALTER TABLE public.crypto_withdrawal_requests
  ADD COLUMN IF NOT EXISTS risk_review_required boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS risk_score_at_request integer,
  ADD COLUMN IF NOT EXISTS risk_reasons_at_request jsonb;

CREATE TABLE IF NOT EXISTS public.account_risk_contexts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  device_hash text,
  ip_hash text,
  event_type text NOT NULL CHECK (event_type IN ('auth', 'account_created', 'activity')),
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS account_risk_contexts_device_idx ON public.account_risk_contexts(device_hash, created_at DESC) WHERE device_hash IS NOT NULL;
CREATE INDEX IF NOT EXISTS account_risk_contexts_ip_idx ON public.account_risk_contexts(ip_hash, created_at DESC) WHERE ip_hash IS NOT NULL;
CREATE INDEX IF NOT EXISTS account_risk_contexts_user_idx ON public.account_risk_contexts(user_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.account_risk_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  event_type text NOT NULL,
  score_delta integer NOT NULL DEFAULT 0,
  details jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS account_risk_events_user_idx ON public.account_risk_events(user_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.account_risk_admin_actions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  admin_id uuid NOT NULL REFERENCES auth.users(id),
  user_id uuid NOT NULL REFERENCES public.profiles(id),
  action text NOT NULL,
  details jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.account_risk_contexts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.account_risk_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.account_risk_admin_actions ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION public.prevent_risk_record_mutation()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'Risk records are immutable';
END;
$$;
DROP TRIGGER IF EXISTS account_risk_contexts_immutable ON public.account_risk_contexts;
CREATE TRIGGER account_risk_contexts_immutable BEFORE UPDATE OR DELETE ON public.account_risk_contexts FOR EACH ROW EXECUTE FUNCTION public.prevent_risk_record_mutation();
DROP TRIGGER IF EXISTS account_risk_events_immutable ON public.account_risk_events;
CREATE TRIGGER account_risk_events_immutable BEFORE UPDATE OR DELETE ON public.account_risk_events FOR EACH ROW EXECUTE FUNCTION public.prevent_risk_record_mutation();
DROP TRIGGER IF EXISTS account_risk_admin_actions_immutable ON public.account_risk_admin_actions;
CREATE TRIGGER account_risk_admin_actions_immutable BEFORE UPDATE OR DELETE ON public.account_risk_admin_actions FOR EACH ROW EXECUTE FUNCTION public.prevent_risk_record_mutation();

CREATE OR REPLACE FUNCTION public.risk_level_for_score(p_score integer)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN p_score >= 80 THEN 'manual_review' WHEN p_score >= 60 THEN 'restricted' WHEN p_score >= 30 THEN 'monitor' ELSE 'normal' END
$$;

CREATE OR REPLACE FUNCTION public.refresh_account_risk(p_user_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_score integer := 0;
  v_reasons jsonb := '[]'::jsonb;
  v_device_accounts integer := 0;
  v_ip_accounts integer := 0;
  v_rapid_accounts integer := 0;
  v_failed integer := 0;
  v_referrals integer := 0;
  v_withdrawals integer := 0;
  v_level text;
BEGIN
  SELECT count(DISTINCT user_id) INTO v_device_accounts
  FROM account_risk_contexts c
  WHERE c.device_hash IS NOT NULL AND c.device_hash IN (
    SELECT device_hash FROM account_risk_contexts WHERE user_id = p_user_id AND device_hash IS NOT NULL
  );
  SELECT count(DISTINCT user_id) INTO v_ip_accounts
  FROM account_risk_contexts c
  WHERE c.ip_hash IS NOT NULL AND c.ip_hash IN (
    SELECT ip_hash FROM account_risk_contexts WHERE user_id = p_user_id AND ip_hash IS NOT NULL
  );
  SELECT count(*) INTO v_rapid_accounts
  FROM account_risk_contexts c
  WHERE c.user_id = p_user_id AND c.event_type = 'account_created' AND c.created_at > now() - interval '24 hours';
  SELECT count(*) INTO v_failed
  FROM task_verification_attempts WHERE user_id = p_user_id AND success = false AND created_at > now() - interval '7 days';
  SELECT count(*) INTO v_referrals
  FROM referrals WHERE referrer_id = p_user_id AND created_at > now() - interval '7 days';
  SELECT count(*) INTO v_withdrawals
  FROM withdrawal_requests WHERE user_id = p_user_id AND created_at > now() - interval '7 days';

  IF v_device_accounts > 1 THEN
    v_score := v_score + LEAST(45, (v_device_accounts - 1) * 20);
    v_reasons := v_reasons || jsonb_build_array(jsonb_build_object('code','shared_device','detail',v_device_accounts || ' accounts observed on one device signal'));
  END IF;
  IF v_ip_accounts > 3 THEN
    v_score := v_score + LEAST(20, (v_ip_accounts - 3) * 5);
    v_reasons := v_reasons || jsonb_build_array(jsonb_build_object('code','shared_ip_pattern','detail',v_ip_accounts || ' accounts observed on related IP signals'));
  END IF;
  IF v_rapid_accounts > 2 THEN
    v_score := v_score + LEAST(25, (v_rapid_accounts - 2) * 10);
    v_reasons := v_reasons || jsonb_build_array(jsonb_build_object('code','rapid_account_creation','detail',v_rapid_accounts || ' auth events in 24 hours'));
  END IF;
  IF v_failed > 3 THEN
    v_score := v_score + LEAST(20, (v_failed - 3) * 4);
    v_reasons := v_reasons || jsonb_build_array(jsonb_build_object('code','failed_verification','detail',v_failed || ' failed verification attempts in 7 days'));
  END IF;
  IF v_referrals > 10 THEN
    v_score := v_score + 15;
    v_reasons := v_reasons || jsonb_build_array(jsonb_build_object('code','referral_velocity','detail',v_referrals || ' referrals in 7 days'));
  END IF;
  IF v_withdrawals > 3 THEN
    v_score := v_score + 10;
    v_reasons := v_reasons || jsonb_build_array(jsonb_build_object('code','withdrawal_velocity','detail',v_withdrawals || ' withdrawals in 7 days'));
  END IF;
  v_score := LEAST(100, v_score);
  v_level := public.risk_level_for_score(v_score);

  UPDATE profiles SET risk_score = v_score, risk_level = v_level, risk_reasons = v_reasons, risk_updated_at = now(), updated_at = now() WHERE id = p_user_id;
  INSERT INTO account_risk_events(user_id, event_type, score_delta, details)
  VALUES (p_user_id, 'risk_snapshot', v_score, jsonb_build_object('score',v_score,'level',v_level,'reasons',v_reasons));
  RETURN jsonb_build_object('score',v_score,'level',v_level,'reasons',v_reasons);
END;
$$;

CREATE OR REPLACE FUNCTION public.record_account_risk_context(
  p_user_id uuid, p_device_hash text DEFAULT NULL, p_ip_hash text DEFAULT NULL, p_event_type text DEFAULT 'auth'
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF p_event_type NOT IN ('auth','account_created','activity') THEN RAISE EXCEPTION 'Invalid risk event'; END IF;
  INSERT INTO account_risk_contexts(user_id, device_hash, ip_hash, event_type)
  VALUES (p_user_id, nullif(left(p_device_hash,128),''), nullif(left(p_ip_hash,128),''), p_event_type);
  RETURN public.refresh_account_risk(p_user_id);
END;
$$;
REVOKE ALL ON FUNCTION public.record_account_risk_context(uuid,text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_account_risk_context(uuid,text,text,text) TO service_role;
REVOKE ALL ON FUNCTION public.refresh_account_risk(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.refresh_account_risk(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.get_admin_user_risk(p_user_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_role text; v_profile public.profiles%ROWTYPE;
BEGIN
  SELECT role INTO v_role FROM admin_users WHERE user_id = auth.uid();
  IF v_role IS NULL OR v_role NOT IN ('admin','super_admin','moderator','finance') THEN RAISE EXCEPTION 'Unauthorized'; END IF;
  SELECT * INTO v_profile FROM profiles WHERE id = p_user_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'User not found'; END IF;
  RETURN jsonb_build_object(
    'score',v_profile.risk_score,'level',v_profile.risk_level,'reasons',v_profile.risk_reasons,
    'created_at',v_profile.created_at,'failed_verifications',(SELECT count(*) FROM task_verification_attempts WHERE user_id=p_user_id AND success=false),
    'related_accounts',(SELECT coalesce(jsonb_agg(jsonb_build_object('user_id',p.id,'telegram_id',p.telegram_id,'created_at',p.created_at,'score',p.risk_score)),'[]'::jsonb) FROM profiles p WHERE p.id<>p_user_id AND EXISTS (SELECT 1 FROM account_risk_contexts a JOIN account_risk_contexts b ON a.device_hash=b.device_hash OR a.ip_hash=b.ip_hash WHERE a.user_id=p_user_id AND b.user_id=p.id AND ((a.device_hash IS NOT NULL AND a.device_hash=b.device_hash) OR (a.ip_hash IS NOT NULL AND a.ip_hash=b.ip_hash)))),
    'shared_device_count',(SELECT count(DISTINCT user_id) FROM account_risk_contexts c WHERE c.device_hash IN (SELECT device_hash FROM account_risk_contexts WHERE user_id=p_user_id AND device_hash IS NOT NULL)),
    'shared_ip_count',(SELECT count(DISTINCT user_id) FROM account_risk_contexts c WHERE c.ip_hash IN (SELECT ip_hash FROM account_risk_contexts WHERE user_id=p_user_id AND ip_hash IS NOT NULL)),
    'referral_count',(SELECT count(*) FROM referrals WHERE referrer_id=p_user_id OR referred_id=p_user_id),
    'withdrawal_risk_count',(SELECT count(*) FROM withdrawal_requests WHERE user_id=p_user_id AND risk_review_required)
  );
END;
$$;
REVOKE ALL ON FUNCTION public.get_admin_user_risk(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_admin_user_risk(uuid) TO authenticated;

-- Referral attribution remains one-shot and cannot create cycles.
CREATE OR REPLACE FUNCTION public.prevent_referral_cycle()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.referrer_id = NEW.referred_id THEN RAISE EXCEPTION 'Self-referrals are not allowed'; END IF;
  IF EXISTS (SELECT 1 FROM referrals r WHERE r.referrer_id = NEW.referred_id AND r.referred_id = NEW.referrer_id) THEN
    RAISE EXCEPTION 'Circular referrals are not allowed';
  END IF;
  IF EXISTS (SELECT 1 FROM referrals r WHERE r.referred_id = NEW.referred_id) THEN
    RAISE EXCEPTION 'Duplicate referral attribution';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS referrals_anti_abuse_guard ON public.referrals;
CREATE TRIGGER referrals_anti_abuse_guard BEFORE INSERT ON public.referrals FOR EACH ROW EXECUTE FUNCTION public.prevent_referral_cycle();

-- Rewards remain server-owned. Risk >= 60 cannot receive positive reward ledger entries.
CREATE OR REPLACE FUNCTION public.prevent_restricted_rewards()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_score integer;
BEGIN
  IF NEW.type IN ('mining','ad','task','bonus','referral') AND NEW.amount > 0 THEN
    SELECT risk_score INTO v_score FROM profiles WHERE id=NEW.user_id;
    IF COALESCE(v_score,0) >= 60 THEN RAISE EXCEPTION 'Reward is pending risk review'; END IF;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS transactions_risk_guard ON public.transactions;
CREATE TRIGGER transactions_risk_guard BEFORE INSERT ON public.transactions FOR EACH ROW EXECUTE FUNCTION public.prevent_restricted_rewards();

CREATE OR REPLACE FUNCTION public.flag_withdrawal_risk()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_score integer; v_reasons jsonb;
BEGIN
  SELECT risk_score, risk_reasons INTO v_score, v_reasons FROM profiles WHERE id=NEW.user_id;
  NEW.risk_score_at_request := COALESCE(v_score,0);
  NEW.risk_reasons_at_request := COALESCE(v_reasons,'[]'::jsonb);
  NEW.risk_review_required := COALESCE(v_score,0) >= 60;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS withdrawals_risk_guard ON public.withdrawal_requests;
CREATE TRIGGER withdrawals_risk_guard BEFORE INSERT ON public.withdrawal_requests FOR EACH ROW EXECUTE FUNCTION public.flag_withdrawal_risk();
DROP TRIGGER IF EXISTS crypto_withdrawals_risk_guard ON public.crypto_withdrawal_requests;
CREATE TRIGGER crypto_withdrawals_risk_guard BEFORE INSERT ON public.crypto_withdrawal_requests FOR EACH ROW EXECUTE FUNCTION public.flag_withdrawal_risk();

CREATE OR REPLACE FUNCTION public.prevent_unreviewed_withdrawal_completion()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.status IN ('approved','paid','completed') AND OLD.risk_review_required AND NEW.processed_by IS NULL THEN
    RAISE EXCEPTION 'Withdrawal requires manual risk review';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS withdrawal_review_guard ON public.withdrawal_requests;
CREATE TRIGGER withdrawal_review_guard BEFORE UPDATE ON public.withdrawal_requests FOR EACH ROW EXECUTE FUNCTION public.prevent_unreviewed_withdrawal_completion();
DROP TRIGGER IF EXISTS crypto_withdrawal_review_guard ON public.crypto_withdrawal_requests;
CREATE TRIGGER crypto_withdrawal_review_guard BEFORE UPDATE ON public.crypto_withdrawal_requests FOR EACH ROW EXECUTE FUNCTION public.prevent_unreviewed_withdrawal_completion();

REVOKE ALL ON public.account_risk_contexts, public.account_risk_events, public.account_risk_admin_actions FROM anon, authenticated;
NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20260916090000_rewarded_popup_ads.sql
-- -----------------------------------------------------------------------------
-- Monetag Rewarded Popup sessions and configurable Visit & Earn slots.
-- Client-side SDK callbacks are intentionally not treated as proof of completion.

ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS earned_balance numeric(20,4) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS promotional_balance numeric(20,4) NOT NULL DEFAULT 0;

ALTER TABLE public.transactions
  DROP CONSTRAINT IF EXISTS transactions_type_check;
ALTER TABLE public.transactions
  ADD CONSTRAINT transactions_type_check CHECK (type IN (
    'mining','ad','rewarded_popup','task','bonus','referral','withdrawal',
    'adjustment','deposit','penalty'
  ));

ALTER TABLE public.platform_settings
  ADD COLUMN IF NOT EXISTS rewarded_popup_enabled boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS rewarded_popup_global_cooldown_seconds integer NOT NULL DEFAULT 30,
  ADD COLUMN IF NOT EXISTS rewarded_popup_individual_cooldown_seconds integer NOT NULL DEFAULT 86400,
  ADD COLUMN IF NOT EXISTS rewarded_popup_default_reward numeric(20,4) NOT NULL DEFAULT 0.50,
  ADD COLUMN IF NOT EXISTS rewarded_popup_max_ads integer NOT NULL DEFAULT 5;

CREATE TABLE IF NOT EXISTS public.rewarded_popup_ads (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  slot_number integer NOT NULL UNIQUE CHECK (slot_number BETWEEN 1 AND 5),
  name text NOT NULL,
  description text,
  reward_amount numeric(20,4) NOT NULL DEFAULT 0.50 CHECK (reward_amount >= 0),
  active boolean NOT NULL DEFAULT true,
  sort_order integer NOT NULL DEFAULT 0,
  monetag_placement_id text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO public.rewarded_popup_ads (slot_number, name, description, reward_amount, sort_order)
VALUES
  (1, 'Visit & Earn #1', 'Watch a rewarded popup and earn FCX.', 0.50, 1),
  (2, 'Visit & Earn #2', 'Watch a rewarded popup and earn FCX.', 0.50, 2),
  (3, 'Visit & Earn #3', 'Watch a rewarded popup and earn FCX.', 0.50, 3),
  (4, 'Visit & Earn #4', 'Watch a rewarded popup and earn FCX.', 0.50, 4),
  (5, 'Visit & Earn #5', 'Watch a rewarded popup and earn FCX.', 0.50, 5)
ON CONFLICT (slot_number) DO NOTHING;

CREATE TABLE IF NOT EXISTS public.rewarded_popup_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  ad_id uuid NOT NULL REFERENCES public.rewarded_popup_ads(id) ON DELETE RESTRICT,
  status text NOT NULL DEFAULT 'STARTED' CHECK (status IN ('STARTED','PENDING','COMPLETED','REJECTED','EXPIRED')),
  started_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL,
  completed_at timestamptz,
  reward_amount numeric(20,4) NOT NULL CHECK (reward_amount >= 0),
  monetag_event_id text,
  idempotency_key uuid NOT NULL UNIQUE,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS rewarded_popup_sessions_user_idx ON public.rewarded_popup_sessions(user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS rewarded_popup_sessions_status_idx ON public.rewarded_popup_sessions(status, created_at DESC);
CREATE UNIQUE INDEX IF NOT EXISTS rewarded_popup_one_active_user_idx
  ON public.rewarded_popup_sessions(user_id)
  WHERE status IN ('STARTED','PENDING');

CREATE TABLE IF NOT EXISTS public.rewarded_popup_rewards (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  session_id uuid NOT NULL UNIQUE REFERENCES public.rewarded_popup_sessions(id) ON DELETE RESTRICT,
  ad_id uuid NOT NULL REFERENCES public.rewarded_popup_ads(id) ON DELETE RESTRICT,
  amount numeric(20,4) NOT NULL CHECK (amount > 0),
  balance_type text NOT NULL DEFAULT 'earned' CHECK (balance_type = 'earned'),
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS rewarded_popup_event_idx
  ON public.rewarded_popup_sessions(monetag_event_id)
  WHERE monetag_event_id IS NOT NULL;

ALTER TABLE public.rewarded_popup_ads ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.rewarded_popup_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.rewarded_popup_rewards ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS rewarded_popup_ads_read ON public.rewarded_popup_ads;
CREATE POLICY rewarded_popup_ads_read ON public.rewarded_popup_ads FOR SELECT TO authenticated USING (active OR EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid()));
DROP POLICY IF EXISTS rewarded_popup_sessions_read ON public.rewarded_popup_sessions;
CREATE POLICY rewarded_popup_sessions_read ON public.rewarded_popup_sessions FOR SELECT TO authenticated USING (user_id = auth.uid() OR EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid()));
DROP POLICY IF EXISTS rewarded_popup_rewards_read ON public.rewarded_popup_rewards;
CREATE POLICY rewarded_popup_rewards_read ON public.rewarded_popup_rewards FOR SELECT TO authenticated USING (user_id = auth.uid() OR EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid()));

CREATE OR REPLACE FUNCTION public.start_rewarded_popup_session(p_ad_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_user uuid := auth.uid();
  v_ad public.rewarded_popup_ads%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_last timestamptz;
  v_session public.rewarded_popup_sessions%ROWTYPE;
BEGIN
  IF v_user IS NULL THEN RETURN jsonb_build_object('success', false, 'error', 'Not authenticated'); END IF;
  SELECT * INTO v_settings FROM public.platform_settings WHERE id = 1;
  SELECT * INTO v_ad FROM public.rewarded_popup_ads WHERE id = p_ad_id AND active FOR SHARE;
  IF NOT FOUND OR NOT COALESCE(v_settings.rewarded_popup_enabled, false) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Rewarded Popup ads are unavailable');
  END IF;
  UPDATE public.rewarded_popup_sessions
  SET status = 'EXPIRED', updated_at = now()
  WHERE user_id = v_user AND status IN ('STARTED','PENDING') AND expires_at <= now();
  IF EXISTS (SELECT 1 FROM public.rewarded_popup_sessions WHERE user_id = v_user AND status IN ('STARTED','PENDING')) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Another ad session is already active');
  END IF;
  SELECT max(started_at) INTO v_last FROM public.rewarded_popup_sessions WHERE user_id = v_user;
  IF v_last IS NOT NULL AND v_last > now() - make_interval(secs => COALESCE(v_settings.rewarded_popup_global_cooldown_seconds, 30)) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Global cooldown is active', 'available_at', v_last + make_interval(secs => COALESCE(v_settings.rewarded_popup_global_cooldown_seconds, 30)));
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.rewarded_popup_sessions s
    WHERE s.user_id = v_user AND s.ad_id = v_ad.id AND s.status = 'COMPLETED'
      AND s.completed_at > now() - make_interval(secs => COALESCE(v_settings.rewarded_popup_individual_cooldown_seconds, 86400))
  ) THEN
    RETURN jsonb_build_object('success', false, 'error', 'This ad is on its individual cooldown');
  END IF;
  INSERT INTO public.rewarded_popup_sessions(user_id, ad_id, expires_at, reward_amount, idempotency_key)
  VALUES (v_user, v_ad.id, now() + interval '10 minutes', v_ad.reward_amount, gen_random_uuid())
  RETURNING * INTO v_session;
  RETURN jsonb_build_object('success', true, 'session_id', v_session.id, 'idempotency_key', v_session.idempotency_key, 'expires_at', v_session.expires_at);
END;
$$;

CREATE OR REPLACE FUNCTION public.reject_rewarded_popup_session(p_session_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  UPDATE public.rewarded_popup_sessions
  SET status = CASE WHEN expires_at <= now() THEN 'EXPIRED' ELSE 'REJECTED' END, updated_at = now()
  WHERE id = p_session_id AND user_id = auth.uid() AND status = 'STARTED';
  IF NOT FOUND THEN RETURN jsonb_build_object('success', false, 'error', 'Session is no longer active'); END IF;
  RETURN jsonb_build_object('success', true);
END;
$$;

-- The browser can report a correlation id, but this function deliberately keeps
-- the session pending until a trusted Monetag server callback is integrated.
CREATE OR REPLACE FUNCTION public.submit_rewarded_popup_event(p_session_id uuid, p_event_id text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_session public.rewarded_popup_sessions%ROWTYPE;
BEGIN
  SELECT * INTO v_session FROM public.rewarded_popup_sessions WHERE id = p_session_id AND user_id = auth.uid() FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success', false, 'error', 'Session not found'); END IF;
  IF v_session.status IN ('COMPLETED','REJECTED','EXPIRED') THEN RETURN jsonb_build_object('success', false, 'error', 'Session is not rewardable'); END IF;
  IF v_session.expires_at <= now() THEN UPDATE public.rewarded_popup_sessions SET status = 'EXPIRED', updated_at = now() WHERE id = v_session.id; RETURN jsonb_build_object('success', false, 'error', 'Session expired'); END IF;
  IF NULLIF(btrim(p_event_id), '') IS NULL OR length(p_event_id) > 256 THEN RETURN jsonb_build_object('success', false, 'error', 'Missing Monetag event correlation id'); END IF;
  UPDATE public.rewarded_popup_sessions SET status = 'PENDING', monetag_event_id = p_event_id, updated_at = now() WHERE id = v_session.id;
  RETURN jsonb_build_object('success', true, 'rewarded', false, 'status', 'PENDING', 'message', 'Completion is pending server verification');
EXCEPTION WHEN unique_violation THEN
  RETURN jsonb_build_object('success', false, 'error', 'Duplicate Monetag event');
END;
$$;

REVOKE ALL ON FUNCTION public.start_rewarded_popup_session(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.start_rewarded_popup_session(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.reject_rewarded_popup_session(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.reject_rewarded_popup_session(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.submit_rewarded_popup_event(uuid,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.submit_rewarded_popup_event(uuid,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.admin_update_rewarded_popup_settings(p_settings jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_role text;
BEGIN
  SELECT role INTO v_role FROM public.admin_users WHERE user_id = auth.uid();
  IF v_role IS NULL OR v_role NOT IN ('admin','super_admin','finance') THEN RAISE EXCEPTION 'Unauthorized'; END IF;
  UPDATE public.platform_settings SET
    rewarded_popup_enabled = COALESCE((p_settings->>'enabled')::boolean, rewarded_popup_enabled),
    rewarded_popup_global_cooldown_seconds = GREATEST(1, LEAST(86400, COALESCE((p_settings->>'global_cooldown_seconds')::integer, rewarded_popup_global_cooldown_seconds))),
    rewarded_popup_individual_cooldown_seconds = GREATEST(60, LEAST(2592000, COALESCE((p_settings->>'individual_cooldown_seconds')::integer, rewarded_popup_individual_cooldown_seconds))),
    rewarded_popup_default_reward = GREATEST(0, COALESCE((p_settings->>'default_reward')::numeric, rewarded_popup_default_reward)),
    rewarded_popup_max_ads = 5,
    updated_at = now()
  WHERE id = 1;
  RETURN jsonb_build_object('success', true);
END;
$$;
REVOKE ALL ON FUNCTION public.admin_update_rewarded_popup_settings(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_update_rewarded_popup_settings(jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.admin_update_rewarded_popup_slot(p_slot_id uuid, p_name text, p_description text, p_reward numeric, p_active boolean, p_sort_order integer, p_placement text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_role text;
BEGIN
  SELECT role INTO v_role FROM public.admin_users WHERE user_id = auth.uid();
  IF v_role IS NULL OR v_role NOT IN ('admin','super_admin','finance') THEN RAISE EXCEPTION 'Unauthorized'; END IF;
  UPDATE public.rewarded_popup_ads SET name = left(trim(p_name), 120), description = nullif(left(trim(coalesce(p_description, '')), 500), ''), reward_amount = GREATEST(0, p_reward), active = p_active, sort_order = p_sort_order, monetag_placement_id = nullif(left(trim(coalesce(p_placement, '')), 120), ''), updated_at = now() WHERE id = p_slot_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Slot not found'; END IF;
  RETURN jsonb_build_object('success', true);
END;
$$;
REVOKE ALL ON FUNCTION public.admin_update_rewarded_popup_slot(uuid,text,text,numeric,boolean,integer,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_update_rewarded_popup_slot(uuid,text,text,numeric,boolean,integer,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.admin_rewarded_popup_monitoring()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_role text; v_result jsonb;
BEGIN
  SELECT role INTO v_role FROM public.admin_users WHERE user_id = auth.uid();
  IF v_role IS NULL OR v_role NOT IN ('admin','super_admin','finance','moderator') THEN RAISE EXCEPTION 'Unauthorized'; END IF;
  SELECT jsonb_build_object(
    'total_sessions', count(*),
    'successful_rewards', count(*) FILTER (WHERE status = 'COMPLETED'),
    'pending_sessions', count(*) FILTER (WHERE status = 'PENDING'),
    'rejected_sessions', count(*) FILTER (WHERE status = 'REJECTED'),
    'expired_sessions', count(*) FILTER (WHERE status = 'EXPIRED'),
    'total_fcx_rewarded', coalesce(sum(reward_amount) FILTER (WHERE status = 'COMPLETED'), 0),
    'rewards_today', coalesce(sum(reward_amount) FILTER (WHERE status = 'COMPLETED' AND completed_at >= date_trunc('day', now())), 0),
    'rewards_this_week', coalesce(sum(reward_amount) FILTER (WHERE status = 'COMPLETED' AND completed_at >= date_trunc('week', now())), 0),
    'rewards_this_month', coalesce(sum(reward_amount) FILTER (WHERE status = 'COMPLETED' AND completed_at >= date_trunc('month', now())), 0),
    'unique_users', count(DISTINCT user_id),
    'slot_performance', coalesce((SELECT jsonb_agg(performance ORDER BY (performance->>'slot_number')::integer) FROM (SELECT jsonb_build_object('slot_number', a.slot_number, 'name', a.name, 'sessions', count(s.id), 'completed', count(s.id) FILTER (WHERE s.status = 'COMPLETED'), 'fcx_rewarded', coalesce(sum(s.reward_amount) FILTER (WHERE s.status = 'COMPLETED'), 0)) AS performance FROM public.rewarded_popup_ads a LEFT JOIN public.rewarded_popup_sessions s ON s.ad_id = a.id GROUP BY a.id) AS grouped_slots), '[]'::jsonb)
  ) INTO v_result
  FROM public.rewarded_popup_sessions;
  RETURN v_result;
END;
$$;
REVOKE ALL ON FUNCTION public.admin_rewarded_popup_monitoring() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_rewarded_popup_monitoring() TO authenticated;

CREATE OR REPLACE FUNCTION public.settle_rewarded_popup_postback(p_session_id uuid, p_event_id text, p_user_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_session public.rewarded_popup_sessions%ROWTYPE;
  v_profile public.profiles%ROWTYPE;
  v_new_earned numeric(20,4);
  v_new_wallet numeric(20,4);
BEGIN
  IF p_event_id IS NULL OR length(btrim(p_event_id)) = 0 OR length(p_event_id) > 256 THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid event id');
  END IF;
  SELECT * INTO v_session FROM public.rewarded_popup_sessions WHERE id = p_session_id FOR UPDATE;
  IF NOT FOUND OR v_session.user_id <> p_user_id THEN
    RETURN jsonb_build_object('success', false, 'error', 'Session not found');
  END IF;
  IF v_session.status = 'COMPLETED' THEN
    RETURN jsonb_build_object('success', true, 'rewarded', false, 'duplicate', true);
  END IF;
  IF v_session.status <> 'PENDING' OR v_session.expires_at <= now() THEN
    RETURN jsonb_build_object('success', false, 'error', 'Session is not pending verification');
  END IF;
  IF EXISTS (SELECT 1 FROM public.rewarded_popup_sessions WHERE monetag_event_id = p_event_id AND id <> v_session.id) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Event already used');
  END IF;

  SELECT * INTO v_profile FROM public.profiles WHERE id = v_session.user_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success', false, 'error', 'Profile not found'); END IF;
  v_new_earned := COALESCE(v_profile.earned_balance, 0) + v_session.reward_amount;
  v_new_wallet := COALESCE(v_profile.wallet_balance, 0) + v_session.reward_amount;
  UPDATE public.profiles
  SET earned_balance = v_new_earned,
      wallet_balance = v_new_wallet,
      total_earned = COALESCE(total_earned, 0) + v_session.reward_amount,
      updated_at = now()
  WHERE id = v_profile.id;
  INSERT INTO public.rewarded_popup_rewards(user_id, session_id, ad_id, amount, balance_type)
  VALUES (v_session.user_id, v_session.id, v_session.ad_id, v_session.reward_amount, 'earned');
  INSERT INTO public.transactions(user_id, type, amount, balance_after, description, reference_id, metadata)
  VALUES (v_session.user_id, 'rewarded_popup', v_session.reward_amount, v_new_wallet,
    'Rewarded Popup - Visit & Earn', v_session.id,
    jsonb_build_object('balance_type', 'earned', 'monetag_event_id', p_event_id, 'ad_id', v_session.ad_id));
  UPDATE public.rewarded_popup_sessions
  SET status = 'COMPLETED', monetag_event_id = p_event_id, completed_at = now(), updated_at = now()
  WHERE id = v_session.id;
  RETURN jsonb_build_object('success', true, 'rewarded', true, 'reward', v_session.reward_amount);
EXCEPTION WHEN unique_violation THEN
  RETURN jsonb_build_object('success', true, 'rewarded', false, 'duplicate', true);
END;
$$;
REVOKE ALL ON FUNCTION public.settle_rewarded_popup_postback(uuid,text,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.settle_rewarded_popup_postback(uuid,text,uuid) TO service_role;

DROP VIEW IF EXISTS public_settings_view;
CREATE VIEW public_settings_view AS
  SELECT exchange_rate_fcx_usd, mining_duration_hours, base_mining_reward, ad_boost_multiplier,
    daily_bonus_base, daily_bonus_max, referral_reward_referrer, referral_reward_referred,
    min_withdrawal_fcx, withdrawal_fee_percent, max_mining_level, adsgram_enabled, monetag_enabled,
    adsgram_block_id, monetag_zone_id, monetag_sdk_url, max_ads_per_session, nowpayments_enabled,
    min_deposit_usd, platform_fee_percent, maintenance_mode, advertising_enabled, signup_bonus,
    referral_enabled, referral_reward_type, referral_reward_amount, referral_qualification_requirement,
    referral_max_reward, referral_multi_level_enabled, referral_level_2_reward,
    rewarded_popup_enabled, rewarded_popup_global_cooldown_seconds,
    rewarded_popup_individual_cooldown_seconds, rewarded_popup_default_reward,
    rewarded_popup_max_ads
  FROM public.platform_settings WHERE id = 1;
ALTER VIEW public_settings_view OWNER TO postgres;
GRANT SELECT ON public_settings_view TO anon, authenticated;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260919000000_route_referral_earnings_to_earned_balance.sql
-- -----------------------------------------------------------------------------
-- Route referral rewards into the earned balance instead of the general wallet balance.
-- This keeps referral payouts aligned with withdrawable earnings and the Earned Balance UI.

CREATE OR REPLACE FUNCTION public.settle_referral_for_user(
  p_referred_id uuid,
  p_source_id uuid,
  p_source_type text,
  p_source_amount numeric DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_referral public.referrals%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_reward numeric(20,4);
  v_new_earned numeric(20,4);
  v_transaction_id uuid;
BEGIN
  SELECT * INTO v_settings FROM public.platform_settings WHERE id = 1;
  SELECT * INTO v_referral
  FROM public.referrals
  WHERE referred_id = p_referred_id AND status = 'pending'
  FOR UPDATE;
  IF NOT FOUND OR v_settings.referral_qualification_requirement = 'manual' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Referral is not eligible');
  END IF;

  IF v_settings.referral_qualification_requirement = 'full_mining_ads'
     AND p_source_type <> 'mining_session' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Qualification action is incomplete');
  END IF;

  IF v_settings.referral_reward_type = 'percentage' THEN
    v_reward := GREATEST(COALESCE(p_source_amount, 0), 0) * GREATEST(v_settings.referral_reward_amount, 0) / 100;
  ELSE
    v_reward := GREATEST(v_referral.referrer_reward, 0);
  END IF;
  IF COALESCE(v_settings.referral_max_reward, 0) > 0 THEN
    v_reward := LEAST(v_reward, v_settings.referral_max_reward);
  END IF;
  v_reward := GREATEST(v_reward, 0);

  SELECT earned_balance INTO v_new_earned
  FROM public.profiles WHERE id = v_referral.referrer_id FOR UPDATE;
  IF v_new_earned IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Referrer earned balance not found');
  END IF;
  v_new_earned := v_new_earned + v_reward;

  UPDATE public.profiles
  SET earned_balance = v_new_earned,
      total_earned = total_earned + v_reward,
      referral_count = referral_count + 1,
      updated_at = now()
  WHERE id = v_referral.referrer_id;

  UPDATE public.referrals
  SET status = 'active', rewarded_at = now(), qualification_source_id = p_source_id,
      qualification_source_type = p_source_type,
      qualification_metadata = jsonb_build_object('source_amount', p_source_amount)
  WHERE id = v_referral.id;

  INSERT INTO public.transactions (
    user_id, type, amount, balance_after, description, reference_id, metadata
  ) VALUES (
    v_referral.referrer_id, 'referral', v_reward, v_new_earned,
    'Referral reward', v_referral.id,
    jsonb_build_object('referred_id', p_referred_id, 'qualification_source_id', p_source_id, 'qualification_source_type', p_source_type)
  )
  ON CONFLICT (user_id, type, reference_id) WHERE type = 'referral' AND reference_id IS NOT NULL DO NOTHING
  RETURNING id INTO v_transaction_id;

  IF COALESCE(v_settings.referral_multi_level_enabled, false) THEN
    DECLARE
      v_parent public.referrals%ROWTYPE;
      v_level_two_earned numeric(20,4);
    BEGIN
      SELECT parent.* INTO v_parent
      FROM public.referrals parent
      WHERE parent.referred_id = v_referral.referrer_id AND parent.status = 'active'
      FOR UPDATE;
      IF FOUND AND v_settings.referral_level_2_reward > 0 THEN
        SELECT earned_balance INTO v_level_two_earned
        FROM public.profiles WHERE id = v_parent.referrer_id FOR UPDATE;
        UPDATE public.profiles
        SET earned_balance = v_level_two_earned + v_settings.referral_level_2_reward,
            total_earned = total_earned + v_settings.referral_level_2_reward,
            updated_at = now()
        WHERE id = v_parent.referrer_id;
        INSERT INTO public.transactions (user_id, type, amount, balance_after, description, reference_id, metadata)
        VALUES (v_parent.referrer_id, 'referral', v_settings.referral_level_2_reward,
          v_level_two_earned + v_settings.referral_level_2_reward, 'Level 2 referral reward', v_referral.id,
          jsonb_build_object('level', 2, 'referred_id', p_referred_id, 'source_referral_id', v_referral.id))
        ON CONFLICT (user_id, type, reference_id) WHERE type = 'referral' AND reference_id IS NOT NULL DO NOTHING;
      END IF;
    END;
  END IF;

  RETURN jsonb_build_object('success', true, 'referral_id', v_referral.id, 'reward', v_reward, 'transaction_id', v_transaction_id);
END;
$function$;

CREATE OR REPLACE FUNCTION public.settle_referral_after_full_mining_ads()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_max_ads integer;
  v_referral public.referrals%ROWTYPE;
  v_new_earned numeric(20, 4);
BEGIN
  SELECT max_ads_per_session
  INTO v_max_ads
  FROM public.platform_settings
  WHERE id = 1;

  IF v_max_ads IS NULL
     OR v_max_ads <= 0
     OR new.ads_watched < v_max_ads
     OR old.ads_watched >= v_max_ads THEN
    RETURN new;
  END IF;

  SELECT *
  INTO v_referral
  FROM public.referrals
  WHERE referred_id = new.user_id
    AND status = 'pending'
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN new;
  END IF;

  UPDATE public.profiles
  SET earned_balance = earned_balance + v_referral.referrer_reward,
      total_earned = total_earned + v_referral.referrer_reward,
      referral_count = referral_count + 1
  WHERE id = v_referral.referrer_id
  RETURNING earned_balance INTO v_new_earned;

  UPDATE public.referrals
  SET status = 'completed',
      rewarded_at = now()
  WHERE id = v_referral.id;

  INSERT INTO public.transactions (
    user_id,
    type,
    amount,
    balance_after,
    description,
    reference_id,
    metadata
  ) VALUES (
    v_referral.referrer_id,
    'referral',
    v_referral.referrer_reward,
    v_new_earned,
    'Referral reward: full mining ad boost completed',
    v_referral.id,
    jsonb_build_object(
      'referred_id', new.user_id,
      'mining_session_id', new.id,
      'required_ads', v_max_ads,
      'ads_watched', new.ads_watched
    )
  );

  RETURN new;
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.settle_referral_for_user(uuid, uuid, text, numeric) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.settle_referral_for_user(uuid, uuid, text, numeric) TO service_role;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20260920000000_expose_swap_settings.sql
-- -----------------------------------------------------------------------------
DROP VIEW IF EXISTS public.public_settings_view;

ALTER TABLE public.platform_settings
  ADD COLUMN IF NOT EXISTS rewarded_popup_enabled boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS rewarded_popup_global_cooldown_seconds integer NOT NULL DEFAULT 30,
  ADD COLUMN IF NOT EXISTS rewarded_popup_individual_cooldown_seconds integer NOT NULL DEFAULT 86400,
  ADD COLUMN IF NOT EXISTS rewarded_popup_default_reward numeric(20,4) NOT NULL DEFAULT 0.50,
  ADD COLUMN IF NOT EXISTS rewarded_popup_max_ads integer NOT NULL DEFAULT 5;

CREATE VIEW public.public_settings_view AS
SELECT exchange_rate_fcx_usd, mining_duration_hours, base_mining_reward, ad_boost_multiplier,
  daily_bonus_base, daily_bonus_max, referral_reward_referrer, referral_reward_referred,
  min_withdrawal_fcx, min_swap_fcx, max_daily_swap_fcx, swap_fee_percent,
  withdrawal_fee_percent, max_mining_level, adsgram_enabled, monetag_enabled,
  adsgram_block_id, monetag_zone_id, monetag_sdk_url, max_ads_per_session,
  nowpayments_enabled, min_deposit_usd, platform_fee_percent, maintenance_mode,
  advertising_enabled, signup_bonus, referral_enabled, referral_reward_type,
  referral_reward_amount, referral_qualification_requirement, referral_max_reward,
  referral_multi_level_enabled, referral_level_2_reward, rewarded_popup_enabled,
  rewarded_popup_global_cooldown_seconds, rewarded_popup_individual_cooldown_seconds,
  rewarded_popup_default_reward, rewarded_popup_max_ads
FROM public.platform_settings
WHERE id = 1;

ALTER VIEW public.public_settings_view OWNER TO postgres;
GRANT SELECT ON public.public_settings_view TO anon, authenticated;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260921000000_weekly_leaderboard_league.sql
-- -----------------------------------------------------------------------------
-- Weekly Leaderboard League
-- Scores are derived from the existing transactions ledger; financial balances are untouched.

ALTER TABLE public.platform_settings
  ADD COLUMN IF NOT EXISTS weekly_leaderboard_enabled boolean NOT NULL DEFAULT true,
  ADD COLUMN IF NOT EXISTS weekly_leaderboard_reward_pool numeric(20,4) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS weekly_leaderboard_first_reward numeric(20,4) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS weekly_leaderboard_second_reward numeric(20,4) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS weekly_leaderboard_third_reward numeric(20,4) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS weekly_leaderboard_4_10_reward numeric(20,4) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS weekly_leaderboard_participation_reward numeric(20,4) NOT NULL DEFAULT 0;

ALTER TABLE public.transactions
  ADD COLUMN IF NOT EXISTS ledger_status text NOT NULL DEFAULT 'confirmed',
  ADD COLUMN IF NOT EXISTS balance_type text NOT NULL DEFAULT 'earned',
  ADD COLUMN IF NOT EXISTS reversed_transaction_id uuid REFERENCES public.transactions(id);

ALTER TABLE public.transactions
  DROP CONSTRAINT IF EXISTS transactions_ledger_status_check,
  DROP CONSTRAINT IF EXISTS transactions_balance_type_check,
  DROP CONSTRAINT IF EXISTS transactions_type_check;
ALTER TABLE public.transactions
  ADD CONSTRAINT transactions_ledger_status_check CHECK (ledger_status IN ('pending', 'confirmed', 'reversed', 'rejected')),
  ADD CONSTRAINT transactions_balance_type_check CHECK (balance_type IN ('earned', 'promotional')),
  ADD CONSTRAINT transactions_type_check CHECK (type IN (
    'mining','ad','rewarded_popup','task','bonus','referral','withdrawal',
    'adjustment','deposit','penalty','leaderboard_reward'
  ));

-- Legacy reward types were written to the earning ledger and are earned by definition.
-- Bonus, transfer, deposit, withdrawal, penalty, and adjustment rows remain excluded.
UPDATE public.transactions
SET balance_type = CASE WHEN type = 'bonus' THEN 'promotional' ELSE 'earned' END
WHERE balance_type = 'earned';

CREATE INDEX IF NOT EXISTS transactions_weekly_leaderboard_idx
  ON public.transactions (created_at, user_id, type, ledger_status, balance_type)
  WHERE amount > 0;

CREATE TABLE IF NOT EXISTS public.weekly_leaderboard_periods (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  week_start date NOT NULL UNIQUE,
  week_end date NOT NULL,
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'closed')),
  closed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT weekly_leaderboard_period_dates CHECK (week_end = week_start + 6)
);

CREATE TABLE IF NOT EXISTS public.weekly_leaderboard_results (
  period_id uuid NOT NULL REFERENCES public.weekly_leaderboard_periods(id) ON DELETE RESTRICT,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  rank integer NOT NULL CHECK (rank > 0),
  weekly_earned numeric(20,4) NOT NULL CHECK (weekly_earned >= 0),
  display_name text,
  username text,
  photo_url text,
  reward_amount numeric(20,4) NOT NULL DEFAULT 0 CHECK (reward_amount >= 0),
  reward_transaction_id uuid,
  rewarded_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (period_id, user_id),
  UNIQUE (period_id, rank)
);

CREATE INDEX IF NOT EXISTS weekly_leaderboard_results_rank_idx
  ON public.weekly_leaderboard_results (period_id, rank);

ALTER TABLE public.weekly_leaderboard_periods ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.weekly_leaderboard_results ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS weekly_leaderboard_periods_read ON public.weekly_leaderboard_periods;
CREATE POLICY weekly_leaderboard_periods_read ON public.weekly_leaderboard_periods
  FOR SELECT TO anon, authenticated USING (true);
DROP POLICY IF EXISTS weekly_leaderboard_results_read ON public.weekly_leaderboard_results;
CREATE POLICY weekly_leaderboard_results_read ON public.weekly_leaderboard_results
  FOR SELECT TO anon, authenticated USING (true);

CREATE OR REPLACE FUNCTION public.weekly_leaderboard_week_start(p_at timestamptz DEFAULT now())
RETURNS date LANGUAGE sql IMMUTABLE SET search_path = public AS $$
  SELECT (p_at AT TIME ZONE 'UTC')::date
    - (EXTRACT(ISODOW FROM (p_at AT TIME ZONE 'UTC'))::integer - 1)
$$;

CREATE OR REPLACE FUNCTION public.ensure_weekly_leaderboard_period(p_week_start date DEFAULT NULL)
RETURNS public.weekly_leaderboard_periods
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_start date := COALESCE(p_week_start, public.weekly_leaderboard_week_start(now()));
  v_period public.weekly_leaderboard_periods%ROWTYPE;
BEGIN
  INSERT INTO public.weekly_leaderboard_periods (week_start, week_end)
  VALUES (v_start, v_start + 6)
  ON CONFLICT (week_start) DO NOTHING;
  SELECT * INTO v_period FROM public.weekly_leaderboard_periods WHERE week_start = v_start;
  RETURN v_period;
END;
$$;

CREATE OR REPLACE FUNCTION public.weekly_leaderboard_scores(p_week_start date)
RETURNS TABLE (user_id uuid, weekly_earned numeric)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  WITH eligible AS (
    SELECT DISTINCT ON (t.user_id, t.type, COALESCE(t.reference_id::text, t.id::text))
      t.user_id, t.amount
    FROM public.transactions t
    WHERE t.created_at >= p_week_start::timestamptz
      AND t.created_at < (p_week_start + 7)::timestamptz
      AND t.amount > 0
      AND t.type IN ('mining', 'ad', 'rewarded_popup', 'task', 'referral')
      AND t.ledger_status = 'confirmed'
      AND t.balance_type = 'earned'
      AND COALESCE(t.metadata->>'balance_type', 'earned') = 'earned'
      AND COALESCE(t.metadata->>'reversed', 'false') <> 'true'
      AND NOT EXISTS (
        SELECT 1
        FROM public.transactions reversal
        WHERE reversal.reversed_transaction_id = t.id
           OR reversal.metadata->>'reversal_of' = t.id::text
      )
    ORDER BY t.user_id, t.type, COALESCE(t.reference_id::text, t.id::text), t.created_at, t.id
  )
  SELECT e.user_id, sum(e.amount)::numeric(20,4)
  FROM eligible e
  GROUP BY e.user_id;
$$;

CREATE OR REPLACE FUNCTION public.get_weekly_leaderboard()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_start date := public.weekly_leaderboard_week_start(now());
  v_period public.weekly_leaderboard_periods%ROWTYPE;
  v_user uuid := auth.uid();
  v_current numeric := 0;
  v_rank bigint;
  v_next numeric;
  v_rows jsonb;
BEGIN
  v_period := public.ensure_weekly_leaderboard_period(v_start);
  SELECT weekly_earned INTO v_current FROM public.weekly_leaderboard_scores(v_start) WHERE user_id = v_user;
  SELECT count(*) + 1 INTO v_rank
  FROM public.weekly_leaderboard_scores(v_start) s
  WHERE s.weekly_earned > COALESCE(v_current, 0);
  SELECT min(s.weekly_earned) INTO v_next
  FROM public.weekly_leaderboard_scores(v_start) s
  WHERE s.weekly_earned > COALESCE(v_current, 0);
  SELECT COALESCE(jsonb_agg(row_to_json(r) ORDER BY r.rank), '[]'::jsonb) INTO v_rows
  FROM (
    SELECT row_number() OVER (ORDER BY s.weekly_earned DESC, s.user_id) AS rank,
      s.user_id, p.username, COALESCE(NULLIF(trim(concat_ws(' ', p.first_name, p.last_name)), ''), p.username, 'User') AS display_name,
      p.photo_url, s.weekly_earned
    FROM public.weekly_leaderboard_scores(v_start) s
    JOIN public.profiles p ON p.id = s.user_id
    WHERE NOT p.is_banned
    ORDER BY s.weekly_earned DESC, s.user_id
    LIMIT 10
  ) r;
  RETURN jsonb_build_object(
    'period_id', v_period.id, 'week_start', v_period.week_start, 'week_end', v_period.week_end,
    'top_users', v_rows, 'current_user_rank', v_rank,
    'current_user_weekly_earned', COALESCE(v_current, 0),
    'distance_to_next_rank', GREATEST(COALESCE(v_next, v_current, 0) - COALESCE(v_current, 0), 0)
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.settle_weekly_leaderboard_rewards(p_period_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_settings public.platform_settings%ROWTYPE;
  v_period public.weekly_leaderboard_periods%ROWTYPE;
  v_result public.weekly_leaderboard_results%ROWTYPE;
  v_reward numeric(20,4);
  v_paid numeric(20,4) := 0;
  v_balance numeric(20,4);
  v_transaction_id uuid;
BEGIN
  SELECT * INTO v_period FROM public.weekly_leaderboard_periods WHERE id = p_period_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success', false, 'error', 'Period not found'); END IF;
  SELECT * INTO v_settings FROM public.platform_settings WHERE id = 1;
  FOR v_result IN SELECT * FROM public.weekly_leaderboard_results WHERE period_id = p_period_id AND reward_transaction_id IS NULL ORDER BY rank FOR UPDATE LOOP
    v_reward := CASE
      WHEN v_result.rank = 1 THEN v_settings.weekly_leaderboard_first_reward
      WHEN v_result.rank = 2 THEN v_settings.weekly_leaderboard_second_reward
      WHEN v_result.rank = 3 THEN v_settings.weekly_leaderboard_third_reward
      WHEN v_result.rank BETWEEN 4 AND 10 THEN v_settings.weekly_leaderboard_4_10_reward
      ELSE 0
    END + COALESCE(v_settings.weekly_leaderboard_participation_reward, 0);
    v_reward := GREATEST(0, LEAST(v_reward, COALESCE(v_settings.weekly_leaderboard_reward_pool, 0) - v_paid));
    IF v_reward <= 0 THEN CONTINUE; END IF;
    SELECT promotional_balance INTO v_balance FROM public.profiles WHERE id = v_result.user_id FOR UPDATE;
    UPDATE public.profiles SET promotional_balance = COALESCE(v_balance, 0) + v_reward, updated_at = now() WHERE id = v_result.user_id;
    INSERT INTO public.transactions (user_id, type, amount, balance_after, description, reference_id, metadata, ledger_status, balance_type)
    VALUES (v_result.user_id, 'leaderboard_reward', v_reward, COALESCE(v_balance, 0) + v_reward,
      'Weekly leaderboard reward', v_period.id,
      jsonb_build_object('period_id', p_period_id, 'rank', v_result.rank, 'balance_type', 'promotional'), 'confirmed', 'promotional')
    RETURNING id INTO v_transaction_id;
    UPDATE public.weekly_leaderboard_results
    SET reward_amount = v_reward, reward_transaction_id = v_transaction_id, rewarded_at = now()
    WHERE period_id = p_period_id AND user_id = v_result.user_id;
    v_paid := v_paid + v_reward;
  END LOOP;
  RETURN jsonb_build_object('success', true, 'period_id', p_period_id, 'paid', v_paid);
END;
$$;

CREATE OR REPLACE FUNCTION public.rollover_weekly_leaderboard()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_start date := public.weekly_leaderboard_week_start(now());
  v_previous public.weekly_leaderboard_periods%ROWTYPE;
  v_current public.weekly_leaderboard_periods%ROWTYPE;
BEGIN
  v_previous := public.ensure_weekly_leaderboard_period(v_start - 7);
  INSERT INTO public.weekly_leaderboard_results (period_id, user_id, rank, weekly_earned, display_name, username, photo_url)
  SELECT v_previous.id, s.user_id, row_number() OVER (ORDER BY s.weekly_earned DESC, s.user_id), s.weekly_earned,
    COALESCE(NULLIF(trim(concat_ws(' ', p.first_name, p.last_name)), ''), p.username, 'User'), p.username, p.photo_url
  FROM public.weekly_leaderboard_scores(v_start - 7) s
  JOIN public.profiles p ON p.id = s.user_id
  WHERE NOT p.is_banned
  ON CONFLICT (period_id, user_id) DO NOTHING;
  UPDATE public.weekly_leaderboard_periods SET status = 'closed', closed_at = COALESCE(closed_at, now()) WHERE id = v_previous.id;
  PERFORM public.settle_weekly_leaderboard_rewards(v_previous.id);
  v_current := public.ensure_weekly_leaderboard_period(v_start);
  RETURN jsonb_build_object('closed_period_id', v_previous.id, 'current_period_id', v_current.id);
END;
$$;

REVOKE ALL ON FUNCTION public.weekly_leaderboard_week_start(timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.ensure_weekly_leaderboard_period(date) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.weekly_leaderboard_scores(date) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.settle_weekly_leaderboard_rewards(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.rollover_weekly_leaderboard() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_weekly_leaderboard() TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rollover_weekly_leaderboard() TO service_role;

SELECT public.ensure_weekly_leaderboard_period();

DO $$
BEGIN
  CREATE EXTENSION IF NOT EXISTS pg_cron;
  PERFORM cron.schedule('weekly-leaderboard-rollover', '5 0 * * 1', $cron$SELECT public.rollover_weekly_leaderboard();$cron$);
EXCEPTION WHEN duplicate_object THEN
  NULL;
END;
$$;

DROP VIEW IF EXISTS public.public_settings_view;
CREATE VIEW public.public_settings_view AS
SELECT exchange_rate_fcx_usd, mining_duration_hours, base_mining_reward, ad_boost_multiplier,
  daily_bonus_base, daily_bonus_max, referral_reward_referrer, referral_reward_referred,
  min_withdrawal_fcx, withdrawal_fee_percent, max_mining_level, adsgram_enabled, monetag_enabled,
  adsgram_block_id, monetag_zone_id, monetag_sdk_url, max_ads_per_session, nowpayments_enabled,
  min_deposit_usd, platform_fee_percent, maintenance_mode, advertising_enabled, signup_bonus,
  referral_enabled, referral_reward_type, referral_reward_amount, referral_qualification_requirement,
  referral_max_reward, referral_multi_level_enabled, referral_level_2_reward,
  rewarded_popup_enabled, rewarded_popup_global_cooldown_seconds, rewarded_popup_individual_cooldown_seconds,
  rewarded_popup_default_reward, rewarded_popup_max_ads, weekly_leaderboard_enabled
FROM public.platform_settings WHERE id = 1;
ALTER VIEW public.public_settings_view OWNER TO postgres;
GRANT SELECT ON public.public_settings_view TO anon, authenticated;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20260921010000_restore_weekly_leaderboard_settings_view.sql
-- -----------------------------------------------------------------------------
-- Restore weekly leaderboard settings after later migrations recreated public_settings_view.
DROP VIEW IF EXISTS public.public_settings_view;

CREATE VIEW public.public_settings_view AS
SELECT exchange_rate_fcx_usd, mining_duration_hours, base_mining_reward, ad_boost_multiplier,
  daily_bonus_base, daily_bonus_max, referral_reward_referrer, referral_reward_referred,
  min_withdrawal_fcx, min_swap_fcx, max_daily_swap_fcx, swap_fee_percent,
  withdrawal_fee_percent, max_mining_level, adsgram_enabled, monetag_enabled,
  adsgram_block_id, monetag_zone_id, monetag_sdk_url, max_ads_per_session,
  nowpayments_enabled, min_deposit_usd, platform_fee_percent, maintenance_mode,
  advertising_enabled, signup_bonus, referral_enabled, referral_reward_type,
  referral_reward_amount, referral_qualification_requirement, referral_max_reward,
  referral_multi_level_enabled, referral_level_2_reward, rewarded_popup_enabled,
  rewarded_popup_global_cooldown_seconds, rewarded_popup_individual_cooldown_seconds,
  rewarded_popup_default_reward, rewarded_popup_max_ads,
  weekly_leaderboard_enabled, weekly_leaderboard_reward_pool,
  weekly_leaderboard_first_reward, weekly_leaderboard_second_reward,
  weekly_leaderboard_third_reward, weekly_leaderboard_4_10_reward,
  weekly_leaderboard_participation_reward
FROM public.platform_settings
WHERE id = 1;

ALTER VIEW public.public_settings_view OWNER TO postgres;
GRANT SELECT ON public.public_settings_view TO anon, authenticated;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20260922000000_progressive_withdrawal_levels.sql
-- -----------------------------------------------------------------------------
-- Progressive withdrawal tiers with referral-gated upgrades and anti-abuse protection.
-- This migration is additive and safe for existing data: it does not reset balances,
-- referral history, or transaction history.

ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS withdrawal_level integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS last_successful_withdrawal_at timestamptz,
  ADD COLUMN IF NOT EXISTS next_withdrawal_available_at timestamptz,
  ADD COLUMN IF NOT EXISTS upgrade_required boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS withdrawal_level_updated_at timestamptz,
  ADD COLUMN IF NOT EXISTS successful_withdrawals_total integer NOT NULL DEFAULT 0;

ALTER TABLE public.profiles
  ADD CONSTRAINT profiles_withdrawal_level_check
  CHECK (withdrawal_level BETWEEN 0 AND 5);

CREATE TABLE IF NOT EXISTS public.withdrawal_level_settings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  level integer NOT NULL UNIQUE CHECK (level BETWEEN 0 AND 5),
  minimum_withdrawal numeric(20,4) NOT NULL CHECK (minimum_withdrawal > 0),
  withdrawals_before_upgrade integer NOT NULL CHECK (withdrawals_before_upgrade >= 1),
  required_active_referrals integer NOT NULL DEFAULT 0 CHECK (required_active_referrals >= 0),
  active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.user_withdrawal_levels (
  user_id uuid PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  current_level integer NOT NULL DEFAULT 0 CHECK (current_level BETWEEN 0 AND 5),
  successful_withdrawals_at_level integer NOT NULL DEFAULT 0,
  upgrade_required boolean NOT NULL DEFAULT false,
  level_unlocked_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.referral_relationships (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  referrer_user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  referred_user_id uuid NOT NULL UNIQUE REFERENCES public.profiles(id) ON DELETE CASCADE,
  source text NOT NULL DEFAULT 'startapp' CHECK (source IN ('startapp', 'manual', 'admin', 'legacy')),
  status text NOT NULL DEFAULT 'PENDING' CHECK (status IN ('PENDING', 'ACTIVE', 'REVOKED')),
  created_at timestamptz NOT NULL DEFAULT now(),
  qualified_at timestamptz,
  qualification_event_id uuid,
  reward_event_id uuid
);

CREATE TABLE IF NOT EXISTS public.withdrawal_level_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  from_level integer NOT NULL CHECK (from_level BETWEEN 0 AND 5),
  to_level integer NOT NULL CHECK (to_level BETWEEN 0 AND 5),
  reason text NOT NULL,
  admin_id uuid REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO public.withdrawal_level_settings (level, minimum_withdrawal, withdrawals_before_upgrade, required_active_referrals, active)
VALUES
  (0, 0.05, 5, 5, true),
  (1, 0.10, 5, 10, true),
  (2, 0.25, 5, 15, true),
  (3, 0.50, 5, 20, true),
  (4, 1.00, 5, 25, true),
  (5, 2.00, 999999, 0, true)
ON CONFLICT (level) DO NOTHING;

CREATE OR REPLACE FUNCTION public.ensure_user_withdrawal_state(p_user_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_profile public.profiles%ROWTYPE;
  v_row public.user_withdrawal_levels%ROWTYPE;
BEGIN
  SELECT * INTO v_profile FROM public.profiles WHERE id = p_user_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'User not found');
  END IF;

  IF v_profile.withdrawal_level IS NULL THEN
    UPDATE public.profiles SET withdrawal_level = 0, withdrawal_level_updated_at = now() WHERE id = p_user_id;
  END IF;

  INSERT INTO public.user_withdrawal_levels (user_id, current_level, successful_withdrawals_at_level, upgrade_required, level_unlocked_at, updated_at)
  VALUES (p_user_id, COALESCE(v_profile.withdrawal_level, 0), 0, false, now(), now())
  ON CONFLICT (user_id) DO NOTHING
  RETURNING * INTO v_row;

  IF v_row.user_id IS NULL THEN
    SELECT * INTO v_row FROM public.user_withdrawal_levels WHERE user_id = p_user_id;
  END IF;

  UPDATE public.user_withdrawal_levels
  SET current_level = COALESCE(v_profile.withdrawal_level, 0),
      updated_at = now()
  WHERE user_id = p_user_id AND current_level IS DISTINCT FROM COALESCE(v_profile.withdrawal_level, 0);

  RETURN jsonb_build_object(
    'success', true,
    'current_level', COALESCE(v_profile.withdrawal_level, 0),
    'user_level_row', jsonb_build_object(
      'user_id', p_user_id,
      'current_level', COALESCE(v_profile.withdrawal_level, 0),
      'successful_withdrawals_at_level', COALESCE(v_row.successful_withdrawals_at_level, 0),
      'upgrade_required', COALESCE(v_row.upgrade_required, false)
    )
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_user_withdrawal_summary(p_user_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
DECLARE
  v_profile public.profiles%ROWTYPE;
  v_level public.user_withdrawal_levels%ROWTYPE;
  v_settings public.withdrawal_level_settings%ROWTYPE;
  v_next_settings public.withdrawal_level_settings%ROWTYPE;
  v_active_referrals integer;
BEGIN
  SELECT * INTO v_profile FROM public.profiles WHERE id = p_user_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'User not found');
  END IF;

  PERFORM public.ensure_user_withdrawal_state(p_user_id);

  SELECT * INTO v_level FROM public.user_withdrawal_levels WHERE user_id = p_user_id;
  IF NOT FOUND THEN
    INSERT INTO public.user_withdrawal_levels(user_id, current_level, successful_withdrawals_at_level, upgrade_required, level_unlocked_at, updated_at)
    VALUES (p_user_id, COALESCE(v_profile.withdrawal_level,0), 0, false, now(), now())
    RETURNING * INTO v_level;
  END IF;

  SELECT * INTO v_settings
  FROM public.withdrawal_level_settings
  WHERE level = COALESCE(v_level.current_level, 0)
  ORDER BY level ASC
  LIMIT 1;

  SELECT * INTO v_next_settings
  FROM public.withdrawal_level_settings
  WHERE level = COALESCE(v_level.current_level, 0) + 1
  ORDER BY level ASC
  LIMIT 1;

  v_active_referrals := (
    SELECT count(*)
    FROM public.referral_relationships
    WHERE referrer_user_id = p_user_id AND status = 'ACTIVE'
  );

  RETURN jsonb_build_object(
    'success', true,
    'user_id', p_user_id,
    'current_level', COALESCE(v_level.current_level, 0),
    'minimum_withdrawal', COALESCE(v_settings.minimum_withdrawal, 0.05),
    'successful_withdrawals_at_level', COALESCE(v_level.successful_withdrawals_at_level, 0),
    'withdrawals_before_upgrade', COALESCE(v_settings.withdrawals_before_upgrade, 5),
    'required_active_referrals', COALESCE(v_next_settings.required_active_referrals, 0),
    'active_referrals', v_active_referrals,
    'next_level', CASE WHEN COALESCE(v_level.current_level, 0) < 5 THEN COALESCE(v_level.current_level, 0) + 1 ELSE NULL END,
    'upgrade_required', COALESCE(v_level.upgrade_required, false),
    'cooldown_until', v_profile.next_withdrawal_available_at,
    'last_successful_withdrawal_at', v_profile.last_successful_withdrawal_at
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_withdrawal_level_status(p_user_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_summary jsonb;
BEGIN
  SELECT public.get_user_withdrawal_summary(p_user_id) INTO v_summary;
  RETURN v_summary;
END;
$$;

CREATE OR REPLACE FUNCTION public.validate_withdrawal_gate(
  p_user_id uuid,
  p_amount numeric
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_profile public.profiles%ROWTYPE;
  v_level_row public.user_withdrawal_levels%ROWTYPE;
  v_level_setting public.withdrawal_level_settings%ROWTYPE;
  v_next_level_setting public.withdrawal_level_settings%ROWTYPE;
  v_active_referrals integer;
  v_now timestamptz := now();
BEGIN
  SELECT * INTO v_profile FROM public.profiles WHERE id = p_user_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'User not found');
  END IF;

  PERFORM public.ensure_user_withdrawal_state(p_user_id);
  SELECT * INTO v_level_row FROM public.user_withdrawal_levels WHERE user_id = p_user_id;
  SELECT * INTO v_level_setting FROM public.withdrawal_level_settings WHERE level = COALESCE(v_level_row.current_level, 0) ORDER BY level ASC LIMIT 1;
  SELECT * INTO v_next_level_setting FROM public.withdrawal_level_settings WHERE level = COALESCE(v_level_row.current_level, 0) + 1 ORDER BY level ASC LIMIT 1;

  v_active_referrals := (
    SELECT count(*)
    FROM public.referral_relationships
    WHERE referrer_user_id = p_user_id AND status = 'ACTIVE'
  );

  IF COALESCE(v_profile.is_banned, false) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Account is banned');
  END IF;

  IF p_amount IS NULL OR p_amount <= 0 THEN
    RETURN jsonb_build_object('success', false, 'error', 'Withdrawal amount must be greater than zero');
  END IF;

  IF COALESCE(v_level_setting.minimum_withdrawal, 0.05) > p_amount THEN
    RETURN jsonb_build_object('success', false, 'error', 'Minimum withdrawal is $' || trim(to_char(v_level_setting.minimum_withdrawal, 'FM9999990.00')));
  END IF;

  IF COALESCE(v_profile.earned_balance, 0) < p_amount THEN
    RETURN jsonb_build_object('success', false, 'error', 'Insufficient earned balance');
  END IF;

  IF v_profile.next_withdrawal_available_at IS NOT NULL AND v_now < v_profile.next_withdrawal_available_at THEN
    RETURN jsonb_build_object('success', false, 'error', 'Withdrawal cooldown active', 'available_at', v_profile.next_withdrawal_available_at);
  END IF;

  IF COALESCE(v_level_row.upgrade_required, false) AND COALESCE(v_level_row.current_level, 0) < 5 THEN
    RETURN jsonb_build_object('success', false, 'error', 'Withdrawal limit reached. Complete active referrals to unlock the next level', 'required_active_referrals', COALESCE(v_next_level_setting.required_active_referrals, 0));
  END IF;

  RETURN jsonb_build_object(
    'success', true,
    'current_level', COALESCE(v_level_row.current_level, 0),
    'minimum_withdrawal', COALESCE(v_level_setting.minimum_withdrawal, 0.05),
    'active_referrals', v_active_referrals,
    'required_active_referrals', COALESCE(v_next_level_setting.required_active_referrals, 0)
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.complete_level_upgrade_if_ready(p_user_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_level_row public.user_withdrawal_levels%ROWTYPE;
  v_settings public.withdrawal_level_settings%ROWTYPE;
  v_next_settings public.withdrawal_level_settings%ROWTYPE;
  v_active_referrals integer;
  v_next_level integer;
BEGIN
  SELECT * INTO v_level_row FROM public.user_withdrawal_levels WHERE user_id = p_user_id FOR UPDATE;
  IF NOT FOUND THEN
    PERFORM public.ensure_user_withdrawal_state(p_user_id);
    SELECT * INTO v_level_row FROM public.user_withdrawal_levels WHERE user_id = p_user_id;
  END IF;

  IF COALESCE(v_level_row.current_level, 0) >= 5 THEN
    UPDATE public.user_withdrawal_levels SET upgrade_required = false, updated_at = now() WHERE user_id = p_user_id;
    UPDATE public.profiles SET withdrawal_level = 5, withdrawal_level_updated_at = now() WHERE id = p_user_id;
    RETURN jsonb_build_object('success', true, 'upgraded', false, 'current_level', 5, 'reason', 'max_level');
  END IF;

  SELECT * INTO v_settings FROM public.withdrawal_level_settings WHERE level = COALESCE(v_level_row.current_level, 0) ORDER BY level ASC LIMIT 1;
  SELECT * INTO v_next_settings FROM public.withdrawal_level_settings WHERE level = COALESCE(v_level_row.current_level, 0) + 1 ORDER BY level ASC LIMIT 1;
  v_active_referrals := (
    SELECT count(*)
    FROM public.referral_relationships
    WHERE referrer_user_id = p_user_id AND status = 'ACTIVE'
  );

  v_next_level := COALESCE(v_level_row.current_level, 0) + 1;

  IF COALESCE(v_level_row.successful_withdrawals_at_level, 0) >= COALESCE(v_settings.withdrawals_before_upgrade, 5)
     AND COALESCE(v_active_referrals, 0) >= COALESCE(v_next_settings.required_active_referrals, 0) THEN
    UPDATE public.profiles SET withdrawal_level = v_next_level, withdrawal_level_updated_at = now() WHERE id = p_user_id;
    UPDATE public.user_withdrawal_levels
    SET current_level = v_next_level,
        successful_withdrawals_at_level = 0,
        upgrade_required = false,
        level_unlocked_at = now(),
        updated_at = now()
    WHERE user_id = p_user_id;
    INSERT INTO public.withdrawal_level_events(user_id, from_level, to_level, reason)
    VALUES (p_user_id, COALESCE(v_level_row.current_level,0), v_next_level, 'referral_upgrade');

    RETURN jsonb_build_object('success', true, 'upgraded', true, 'current_level', v_next_level);
  END IF;

  RETURN jsonb_build_object('success', true, 'upgraded', false, 'current_level', COALESCE(v_level_row.current_level, 0));
END;
$$;

CREATE OR REPLACE FUNCTION public.record_successful_withdrawal(
  p_user_id uuid,
  p_amount numeric,
  p_status text DEFAULT 'approved'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_level_row public.user_withdrawal_levels%ROWTYPE;
  v_settings public.withdrawal_level_settings%ROWTYPE;
  v_next_settings public.withdrawal_level_settings%ROWTYPE;
  v_profile public.profiles%ROWTYPE;
  v_new_count integer;
BEGIN
  SELECT * INTO v_profile FROM public.profiles WHERE id = p_user_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'User not found');
  END IF;

  PERFORM public.ensure_user_withdrawal_state(p_user_id);
  SELECT * INTO v_level_row FROM public.user_withdrawal_levels WHERE user_id = p_user_id FOR UPDATE;
  SELECT * INTO v_settings FROM public.withdrawal_level_settings WHERE level = COALESCE(v_level_row.current_level, 0) ORDER BY level ASC LIMIT 1;
  SELECT * INTO v_next_settings FROM public.withdrawal_level_settings WHERE level = COALESCE(v_level_row.current_level, 0) + 1 ORDER BY level ASC LIMIT 1;

  IF p_status NOT IN ('approved', 'paid', 'completed', 'success') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Withdrawal status does not qualify as successful');
  END IF;

  v_new_count := COALESCE(v_level_row.successful_withdrawals_at_level, 0) + 1;
  UPDATE public.user_withdrawal_levels
  SET successful_withdrawals_at_level = v_new_count,
      upgrade_required = CASE WHEN COALESCE(v_level_row.current_level,0) < 5 AND v_new_count >= COALESCE(v_settings.withdrawals_before_upgrade, 5) THEN true ELSE upgrade_required END,
      updated_at = now()
  WHERE user_id = p_user_id;

  UPDATE public.profiles
  SET last_successful_withdrawal_at = now(),
      next_withdrawal_available_at = now() + interval '24 hours',
      successful_withdrawals_total = COALESCE(successful_withdrawals_total,0) + 1,
      withdrawal_level_updated_at = now()
  WHERE id = p_user_id;

  IF COALESCE(v_level_row.current_level,0) < 5 AND v_new_count >= COALESCE(v_settings.withdrawals_before_upgrade, 5) THEN
    PERFORM public.complete_level_upgrade_if_ready(p_user_id);
  END IF;

  RETURN jsonb_build_object(
    'success', true,
    'current_level', COALESCE(v_level_row.current_level, 0),
    'successful_withdrawals_at_level', v_new_count,
    'withdrawals_before_upgrade', COALESCE(v_settings.withdrawals_before_upgrade, 5),
    'next_level_required_referrals', COALESCE(v_next_settings.required_active_referrals, 0),
    'next_withdrawal_available_at', now() + interval '24 hours'
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.request_withdrawal(
  p_amount_fcx numeric,
  p_currency text,
  p_wallet_address text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_profile public.profiles%ROWTYPE;
  v_gate jsonb;
  v_level public.user_withdrawal_levels%ROWTYPE;
  v_level_setting public.withdrawal_level_settings%ROWTYPE;
  v_fee_pct numeric(10,4);
  v_rate numeric(10,6);
  v_amount_usd numeric(20,4);
  v_fee_fcx numeric(20,4);
  v_net_fcx numeric(20,4);
  v_withdrawal_id uuid;
BEGIN
  IF v_user_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Authentication required');
  END IF;

  SELECT * INTO v_profile FROM public.profiles WHERE id = v_user_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Profile not found');
  END IF;

  PERFORM public.ensure_user_withdrawal_state(v_user_id);
  SELECT * INTO v_level FROM public.user_withdrawal_levels WHERE user_id = v_user_id;
  SELECT * INTO v_level_setting FROM public.withdrawal_level_settings WHERE level = COALESCE(v_level.current_level, 0) ORDER BY level ASC LIMIT 1;

  v_gate := public.validate_withdrawal_gate(v_user_id, p_amount_fcx);
  IF COALESCE((v_gate->>'success')::boolean, false) = false THEN
    RETURN v_gate;
  END IF;

  IF v_profile.is_banned THEN
    RETURN jsonb_build_object('success', false, 'error', 'Account is banned');
  END IF;

  SELECT exchange_rate_fcx_usd, withdrawal_fee_percent INTO v_rate, v_fee_pct FROM public.platform_settings WHERE id = 1;

  v_fee_fcx := p_amount_fcx * v_fee_pct / 100.0;
  v_net_fcx := p_amount_fcx - v_fee_fcx;
  v_amount_usd := v_net_fcx * v_rate;

  INSERT INTO public.withdrawal_requests (
    user_id,
    amount_fcx,
    amount_usd,
    currency,
    wallet_address,
    status,
    risk_review_required
  ) VALUES (
    v_user_id,
    p_amount_fcx,
    v_amount_usd,
    COALESCE(upper(nullif(btrim(p_currency), '')), 'USDT'),
    rtrim(nullif(btrim(p_wallet_address), ''), ' '),
    'pending',
    false
  ) RETURNING id INTO v_withdrawal_id;

  UPDATE public.profiles
  SET wallet_balance = wallet_balance - p_amount_fcx,
      updated_at = now()
  WHERE id = v_user_id;

  INSERT INTO public.transactions (
    user_id, type, amount, balance_after, description, reference_id, metadata
  ) VALUES (
    v_user_id,
    'withdrawal',
    -p_amount_fcx,
    (SELECT wallet_balance FROM public.profiles WHERE id = v_user_id),
    'Withdrawal request',
    v_withdrawal_id,
    jsonb_build_object('fee_fcx', v_fee_fcx, 'net_fcx', v_net_fcx, 'amount_usd', v_amount_usd, 'currency', p_currency)
  );

  RETURN jsonb_build_object(
    'success', true,
    'withdrawal_id', v_withdrawal_id,
    'amount_usd', v_amount_usd,
    'fee_fcx', v_fee_fcx,
    'level', COALESCE(v_level.current_level, 0),
    'minimum_withdrawal', COALESCE(v_level_setting.minimum_withdrawal, 0.05)
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_update_withdrawal_level_settings(p_settings jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role text;
  v_level integer;
  v_min numeric(20,4);
  v_upgrade_count integer;
  v_ref_count integer;
BEGIN
  SELECT role INTO v_role FROM public.admin_users WHERE user_id = auth.uid();
  IF v_role IS NULL OR v_role NOT IN ('admin','super_admin','finance') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;

  FOR v_level IN 0..5 LOOP
    v_min := COALESCE((p_settings->>('level_' || v_level || '_minimum_withdrawal'))::numeric, NULL);
    v_upgrade_count := COALESCE((p_settings->>('level_' || v_level || '_withdrawals_before_upgrade'))::integer, NULL);
    v_ref_count := COALESCE((p_settings->>('level_' || v_level || '_required_active_referrals'))::integer, NULL);

    IF v_level = 0 THEN
      UPDATE public.withdrawal_level_settings
      SET minimum_withdrawal = COALESCE(v_min, minimum_withdrawal),
          withdrawals_before_upgrade = CASE WHEN v_upgrade_count IS NOT NULL THEN GREATEST(1, v_upgrade_count) ELSE withdrawals_before_upgrade END,
          required_active_referrals = CASE WHEN v_ref_count IS NOT NULL THEN GREATEST(0, v_ref_count) ELSE required_active_referrals END,
          active = true,
          updated_at = now()
      WHERE level = v_level;
    ELSIF v_level = 5 THEN
      UPDATE public.withdrawal_level_settings
      SET minimum_withdrawal = COALESCE(v_min, minimum_withdrawal),
          withdrawals_before_upgrade = 999999,
          required_active_referrals = 0,
          active = true,
          updated_at = now()
      WHERE level = v_level;
    ELSE
      UPDATE public.withdrawal_level_settings
      SET minimum_withdrawal = COALESCE(v_min, minimum_withdrawal),
          withdrawals_before_upgrade = CASE WHEN v_upgrade_count IS NOT NULL THEN GREATEST(1, v_upgrade_count) ELSE withdrawals_before_upgrade END,
          required_active_referrals = CASE WHEN v_ref_count IS NOT NULL THEN GREATEST(0, v_ref_count) ELSE required_active_referrals END,
          active = true,
          updated_at = now()
      WHERE level = v_level;
    END IF;
  END LOOP;

  RETURN jsonb_build_object('success', true);
END;
$$;

REVOKE ALL ON FUNCTION public.request_withdrawal(numeric, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.request_withdrawal(numeric, text, text) TO authenticated;
REVOKE ALL ON FUNCTION public.admin_update_withdrawal_level_settings(jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_update_withdrawal_level_settings(jsonb) TO authenticated;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20260922010000_activate_progressive_withdrawal_integration.sql
-- -----------------------------------------------------------------------------
-- Connect progressive withdrawal levels to the existing referral and approval flows.

INSERT INTO public.referral_relationships (referrer_user_id, referred_user_id, source, status, created_at, qualified_at)
SELECT
  r.referrer_id,
  r.referred_id,
  'legacy',
  CASE WHEN r.status = 'active' THEN 'ACTIVE' ELSE 'PENDING' END,
  r.created_at,
  CASE WHEN r.status = 'active' THEN COALESCE(r.rewarded_at, r.created_at) ELSE NULL END
FROM public.referrals r
WHERE r.referrer_id IS NOT NULL
  AND r.referred_id IS NOT NULL
ON CONFLICT (referred_user_id) DO UPDATE
SET referrer_user_id = EXCLUDED.referrer_user_id,
    status = EXCLUDED.status,
    qualified_at = COALESCE(EXCLUDED.qualified_at, public.referral_relationships.qualified_at);

CREATE OR REPLACE FUNCTION public.sync_withdrawal_referral_relationship()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  INSERT INTO public.referral_relationships (
    referrer_user_id,
    referred_user_id,
    source,
    status,
    created_at,
    qualified_at
  ) VALUES (
    NEW.referrer_id,
    NEW.referred_id,
    'legacy',
    CASE WHEN NEW.status = 'active' THEN 'ACTIVE' ELSE 'PENDING' END,
    COALESCE(NEW.created_at, now()),
    CASE WHEN NEW.status = 'active' THEN COALESCE(NEW.rewarded_at, now()) ELSE NULL END
  )
  ON CONFLICT (referred_user_id) DO UPDATE
  SET referrer_user_id = EXCLUDED.referrer_user_id,
      status = EXCLUDED.status,
      qualified_at = COALESCE(EXCLUDED.qualified_at, public.referral_relationships.qualified_at);

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS sync_withdrawal_referral_relationship_trigger ON public.referrals;
CREATE TRIGGER sync_withdrawal_referral_relationship_trigger
AFTER INSERT OR UPDATE OF referrer_id, referred_id, status, rewarded_at ON public.referrals
FOR EACH ROW EXECUTE FUNCTION public.sync_withdrawal_referral_relationship();

CREATE OR REPLACE FUNCTION public.record_successful_fcx_withdrawal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.status IN ('approved', 'paid', 'completed')
     AND OLD.status IS DISTINCT FROM NEW.status
     AND NEW.processed_by IS NOT NULL THEN
    PERFORM public.record_successful_withdrawal(NEW.user_id, NEW.amount_fcx, NEW.status);
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS record_successful_fcx_withdrawal_trigger ON public.withdrawal_requests;
CREATE TRIGGER record_successful_fcx_withdrawal_trigger
AFTER UPDATE OF status ON public.withdrawal_requests
FOR EACH ROW EXECUTE FUNCTION public.record_successful_fcx_withdrawal();

CREATE OR REPLACE FUNCTION public.request_withdrawal(
  p_amount_fcx numeric,
  p_currency text,
  p_wallet_address text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_profile public.profiles%ROWTYPE;
  v_gate jsonb;
  v_level public.user_withdrawal_levels%ROWTYPE;
  v_level_setting public.withdrawal_level_settings%ROWTYPE;
  v_fee_pct numeric(10,4);
  v_rate numeric(10,6);
  v_amount_usd numeric(20,4);
  v_fee_fcx numeric(20,4);
  v_net_fcx numeric(20,4);
  v_withdrawal_id uuid;
BEGIN
  IF v_user_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Authentication required');
  END IF;

  SELECT * INTO v_profile FROM public.profiles WHERE id = v_user_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Profile not found');
  END IF;

  PERFORM public.ensure_user_withdrawal_state(v_user_id);
  SELECT * INTO v_level FROM public.user_withdrawal_levels WHERE user_id = v_user_id;
  SELECT * INTO v_level_setting FROM public.withdrawal_level_settings WHERE level = COALESCE(v_level.current_level, 0) ORDER BY level ASC LIMIT 1;

  v_gate := public.validate_withdrawal_gate(v_user_id, p_amount_fcx);
  IF COALESCE((v_gate->>'success')::boolean, false) = false THEN
    RETURN v_gate;
  END IF;

  SELECT exchange_rate_fcx_usd, withdrawal_fee_percent INTO v_rate, v_fee_pct
  FROM public.platform_settings WHERE id = 1;

  v_fee_fcx := p_amount_fcx * COALESCE(v_fee_pct, 0) / 100.0;
  v_net_fcx := p_amount_fcx - v_fee_fcx;
  v_amount_usd := v_net_fcx * COALESCE(v_rate, 0);

  INSERT INTO public.withdrawal_requests (
    user_id, amount_fcx, amount_usd, currency, wallet_address, status, risk_review_required
  ) VALUES (
    v_user_id,
    p_amount_fcx,
    v_amount_usd,
    COALESCE(upper(nullif(btrim(p_currency), '')), 'USDT'),
    nullif(btrim(p_wallet_address), ''),
    'pending',
    false
  ) RETURNING id INTO v_withdrawal_id;

  UPDATE public.profiles
  SET earned_balance = earned_balance - p_amount_fcx,
      updated_at = now()
  WHERE id = v_user_id;

  INSERT INTO public.transactions (
    user_id, type, amount, balance_after, description, reference_id, metadata
  ) VALUES (
    v_user_id,
    'withdrawal',
    -p_amount_fcx,
    (SELECT earned_balance FROM public.profiles WHERE id = v_user_id),
    'Withdrawal request',
    v_withdrawal_id,
    jsonb_build_object('fee_fcx', v_fee_fcx, 'net_fcx', v_net_fcx, 'amount_usd', v_amount_usd, 'currency', p_currency, 'balance_type', 'earned')
  );

  RETURN jsonb_build_object(
    'success', true,
    'withdrawal_id', v_withdrawal_id,
    'amount_usd', v_amount_usd,
    'fee_fcx', v_fee_fcx,
    'level', COALESCE(v_level.current_level, 0),
    'minimum_withdrawal', COALESCE(v_level_setting.minimum_withdrawal, 0.05)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.request_withdrawal(numeric, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.request_withdrawal(numeric, text, text) TO authenticated;
NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20260922020000_apply_levels_to_crypto_wallet_withdrawals.sql
-- -----------------------------------------------------------------------------
-- Apply progressive withdrawal controls to the crypto wallet path.
-- FCX remains an earned source balance and is never a wallet withdrawal coin.

CREATE OR REPLACE FUNCTION public.submit_withdrawal(
  p_user_id uuid,
  p_currency text,
  p_network text,
  p_amount numeric,
  p_address text
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_balance numeric;
  v_level public.user_withdrawal_levels%ROWTYPE;
  v_next_settings public.withdrawal_level_settings%ROWTYPE;
  v_profile public.profiles%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> p_user_id THEN
    RETURN json_build_object('success', false, 'error', 'Unauthorized withdrawal request');
  END IF;

  IF p_amount IS NULL OR p_amount <= 0 THEN
    RETURN json_build_object('success', false, 'error', 'Withdrawal amount must be greater than zero');
  END IF;

  IF upper(trim(p_currency)) NOT IN ('USDT', 'USDC', 'TON') THEN
    RETURN json_build_object('success', false, 'error', 'Only USDT, USDC, and TON can be withdrawn. FCX must be earned and swapped first');
  END IF;

  IF nullif(btrim(p_network), '') IS NULL OR nullif(btrim(p_address), '') IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'Network and wallet address are required');
  END IF;

  PERFORM public.ensure_user_withdrawal_state(p_user_id);
  SELECT * INTO v_profile FROM public.profiles WHERE id = p_user_id FOR UPDATE;
  SELECT * INTO v_level FROM public.user_withdrawal_levels WHERE user_id = p_user_id FOR UPDATE;
  SELECT * INTO v_next_settings
  FROM public.withdrawal_level_settings
  WHERE level = COALESCE(v_level.current_level, 0) + 1
  LIMIT 1;

  IF COALESCE(v_profile.is_banned, false) THEN
    RETURN json_build_object('success', false, 'error', 'Account is banned');
  END IF;

  IF v_profile.next_withdrawal_available_at IS NOT NULL
     AND now() < v_profile.next_withdrawal_available_at THEN
    RETURN json_build_object(
      'success', false,
      'error', 'Withdrawal cooldown active',
      'available_at', v_profile.next_withdrawal_available_at
    );
  END IF;

  IF COALESCE(v_level.upgrade_required, false)
     AND COALESCE(v_level.current_level, 0) < 5 THEN
    RETURN json_build_object(
      'success', false,
      'error', 'Withdrawal level upgrade required before another withdrawal',
      'required_active_referrals', COALESCE(v_next_settings.required_active_referrals, 0)
    );
  END IF;

  SELECT balance INTO v_balance
  FROM public.crypto_wallets
  WHERE user_id = p_user_id AND currency = upper(trim(p_currency))
  FOR UPDATE;

  IF v_balance IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'No ' || upper(trim(p_currency)) || ' wallet found');
  END IF;

  IF v_balance < p_amount THEN
    RETURN json_build_object('success', false, 'error', 'Insufficient ' || upper(trim(p_currency)) || ' balance');
  END IF;

  UPDATE public.crypto_wallets
  SET balance = balance - p_amount,
      updated_at = now()
  WHERE user_id = p_user_id AND currency = upper(trim(p_currency));

  INSERT INTO public.crypto_withdrawal_requests
    (user_id, currency, network, amount, wallet_address, status)
  VALUES
    (p_user_id, upper(trim(p_currency)), btrim(p_network), p_amount, btrim(p_address), 'pending');

  RETURN json_build_object(
    'success', true,
    'level', COALESCE(v_level.current_level, 0),
    'cooldown_until', v_profile.next_withdrawal_available_at
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.process_crypto_withdrawal(
  p_request_id uuid,
  p_status text,
  p_admin_id uuid,
  p_tx_hash text DEFAULT NULL,
  p_admin_note text DEFAULT NULL
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_request public.crypto_withdrawal_requests%ROWTYPE;
  v_new_balance numeric;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = p_admin_id) THEN
    RETURN json_build_object('success', false, 'error_code', 'unauthorized', 'error', 'Admin access required');
  END IF;

  IF p_status NOT IN ('completed', 'rejected') THEN
    RETURN json_build_object('success', false, 'error_code', 'invalid_status', 'error', 'Status must be completed or rejected');
  END IF;

  SELECT * INTO v_request
  FROM public.crypto_withdrawal_requests
  WHERE id = p_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error_code', 'not_found', 'error', 'Crypto withdrawal not found');
  END IF;

  IF v_request.status <> 'pending' THEN
    RETURN json_build_object('success', false, 'error_code', 'already_processed', 'error', 'Withdrawal was already processed', 'status', v_request.status);
  END IF;

  IF p_status = 'rejected' THEN
    UPDATE public.crypto_wallets
    SET balance = balance + v_request.amount, updated_at = now()
    WHERE user_id = v_request.user_id AND currency = v_request.currency
    RETURNING balance INTO v_new_balance;

    IF NOT FOUND THEN
      RETURN json_build_object('success', false, 'error_code', 'wallet_not_found', 'error', 'Crypto wallet could not be restored');
    END IF;
  END IF;

  UPDATE public.crypto_withdrawal_requests
  SET status = p_status,
      tx_hash = CASE WHEN p_status = 'completed' THEN nullif(btrim(p_tx_hash), '') ELSE NULL END,
      admin_note = nullif(btrim(p_admin_note), ''),
      processed_by = p_admin_id,
      processed_at = now()
  WHERE id = p_request_id;

  IF p_status = 'completed' THEN
    PERFORM public.record_successful_withdrawal(v_request.user_id, v_request.amount, 'completed');
  END IF;

  INSERT INTO public.wallet_audit_logs (user_id, action, details)
  VALUES (
    v_request.user_id,
    CASE WHEN p_status = 'rejected' THEN 'crypto_withdrawal_rejected' ELSE 'crypto_withdrawal_completed' END,
    jsonb_build_object(
      'withdrawal_id', v_request.id,
      'currency', v_request.currency,
      'amount', v_request.amount,
      'network', v_request.network,
      'admin_id', p_admin_id,
      'refunded_balance', CASE WHEN p_status = 'rejected' THEN v_new_balance ELSE NULL END
    )
  );

  RETURN json_build_object('success', true, 'status', p_status, 'withdrawal_id', p_request_id);
END;
$function$;

REVOKE ALL ON FUNCTION public.submit_withdrawal(uuid, text, text, numeric, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_withdrawal(uuid, text, text, numeric, text) TO authenticated;
REVOKE ALL ON FUNCTION public.process_crypto_withdrawal(uuid, text, uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.process_crypto_withdrawal(uuid, text, uuid, text, text) TO service_role;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20260922030000_provision_withdrawal_levels_for_all_users.sql
-- -----------------------------------------------------------------------------
-- Provision progressive withdrawal state for every existing and future user.
-- Existing referrals remain eligibility data; no user is exempt from the ladder.

UPDATE public.profiles
SET withdrawal_level = COALESCE(withdrawal_level, 0),
    upgrade_required = COALESCE(upgrade_required, false),
    successful_withdrawals_total = COALESCE(successful_withdrawals_total, 0),
    withdrawal_level_updated_at = COALESCE(withdrawal_level_updated_at, now())
WHERE withdrawal_level IS NULL
   OR upgrade_required IS NULL
   OR successful_withdrawals_total IS NULL
   OR withdrawal_level_updated_at IS NULL;

INSERT INTO public.user_withdrawal_levels (
  user_id,
  current_level,
  successful_withdrawals_at_level,
  upgrade_required,
  level_unlocked_at,
  updated_at
)
SELECT
  p.id,
  COALESCE(p.withdrawal_level, 0),
  0,
  false,
  COALESCE(p.withdrawal_level_updated_at, now()),
  now()
FROM public.profiles p
ON CONFLICT (user_id) DO NOTHING;

CREATE OR REPLACE FUNCTION public.provision_withdrawal_level_for_profile()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  INSERT INTO public.user_withdrawal_levels (
    user_id,
    current_level,
    successful_withdrawals_at_level,
    upgrade_required,
    level_unlocked_at,
    updated_at
  ) VALUES (
    NEW.id,
    0,
    0,
    false,
    now(),
    now()
  ) ON CONFLICT (user_id) DO NOTHING;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS provision_withdrawal_level_for_profile_trigger ON public.profiles;
CREATE TRIGGER provision_withdrawal_level_for_profile_trigger
AFTER INSERT ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.provision_withdrawal_level_for_profile();

-- This RPC may create missing state for safety, so it must be VOLATILE rather
-- than STABLE. All current rows are provisioned above; the fallback handles
-- profiles created during a rolling deployment.
CREATE OR REPLACE FUNCTION public.get_user_withdrawal_summary(p_user_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
VOLATILE
SET search_path = public
AS $$
DECLARE
  v_profile public.profiles%ROWTYPE;
  v_level public.user_withdrawal_levels%ROWTYPE;
  v_settings public.withdrawal_level_settings%ROWTYPE;
  v_next_settings public.withdrawal_level_settings%ROWTYPE;
  v_active_referrals integer;
BEGIN
  SELECT * INTO v_profile FROM public.profiles WHERE id = p_user_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'User not found');
  END IF;

  PERFORM public.ensure_user_withdrawal_state(p_user_id);
  SELECT * INTO v_level FROM public.user_withdrawal_levels WHERE user_id = p_user_id;

  SELECT * INTO v_settings
  FROM public.withdrawal_level_settings
  WHERE level = COALESCE(v_level.current_level, 0)
  LIMIT 1;

  SELECT * INTO v_next_settings
  FROM public.withdrawal_level_settings
  WHERE level = COALESCE(v_level.current_level, 0) + 1
  LIMIT 1;

  SELECT count(*) INTO v_active_referrals
  FROM public.referral_relationships
  WHERE referrer_user_id = p_user_id AND status = 'ACTIVE';

  RETURN jsonb_build_object(
    'success', true,
    'user_id', p_user_id,
    'current_level', COALESCE(v_level.current_level, 0),
    'minimum_withdrawal', COALESCE(v_settings.minimum_withdrawal, 0.05),
    'successful_withdrawals_at_level', COALESCE(v_level.successful_withdrawals_at_level, 0),
    'withdrawals_before_upgrade', COALESCE(v_settings.withdrawals_before_upgrade, 5),
    'required_active_referrals', COALESCE(v_next_settings.required_active_referrals, 0),
    'active_referrals', COALESCE(v_active_referrals, 0),
    'next_level', CASE WHEN COALESCE(v_level.current_level, 0) < 5 THEN COALESCE(v_level.current_level, 0) + 1 ELSE NULL END,
    'upgrade_required', COALESCE(v_level.upgrade_required, false),
    'cooldown_until', v_profile.next_withdrawal_available_at,
    'last_successful_withdrawal_at', v_profile.last_successful_withdrawal_at
  );
END;
$$;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20260922040000_authoritative_withdrawal_eligibility.sql
-- -----------------------------------------------------------------------------
-- Authoritative progressive withdrawal eligibility.
-- Additive only: no balances, users, or financial history are rewritten.

CREATE TABLE IF NOT EXISTS public.withdrawal_success_events (
  source text NOT NULL CHECK (source IN ('fcx', 'crypto', 'manual')),
  withdrawal_id uuid NOT NULL,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  amount numeric(24, 8) NOT NULL CHECK (amount > 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (source, withdrawal_id)
);

CREATE INDEX IF NOT EXISTS idx_withdrawal_success_events_user
  ON public.withdrawal_success_events(user_id, created_at DESC);

CREATE OR REPLACE FUNCTION public.get_withdrawal_eligibility(
  p_user_id uuid,
  p_currency text DEFAULT NULL,
  p_amount numeric DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
VOLATILE
SET search_path = public
AS $$
DECLARE
  v_profile public.profiles%ROWTYPE;
  v_level public.user_withdrawal_levels%ROWTYPE;
  v_current_settings public.withdrawal_level_settings%ROWTYPE;
  v_next_settings public.withdrawal_level_settings%ROWTYPE;
  v_active_referrals integer := 0;
  v_available numeric := 0;
  v_currency text := upper(nullif(trim(p_currency), ''));
  v_current_level integer := 0;
  v_minimum numeric;
  v_cooldown boolean := false;
  v_allowed boolean := true;
  v_reason text := NULL;
BEGIN
  SELECT * INTO v_profile
  FROM public.profiles
  WHERE id = p_user_id;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'allowed', false,
      'reason', 'User not found',
      'level', 0,
      'minimumWithdrawal', 0,
      'successfulWithdrawalsAtLevel', 0,
      'withdrawalsRequiredAtLevel', 0,
      'activeReferrals', 0,
      'activeReferralsRequiredForNextLevel', 0,
      'nextLevel', NULL,
      'cooldownActive', false,
      'nextWithdrawalAt', NULL,
      'earnedBalance', 0,
      'availableToWithdraw', 0
    );
  END IF;

  PERFORM public.ensure_user_withdrawal_state(p_user_id);
  PERFORM public.complete_level_upgrade_if_ready(p_user_id);

  SELECT * INTO v_level
  FROM public.user_withdrawal_levels
  WHERE user_id = p_user_id;

  v_current_level := COALESCE(v_level.current_level, 0);

  SELECT * INTO v_current_settings
  FROM public.withdrawal_level_settings
  WHERE level = v_current_level
  LIMIT 1;

  SELECT * INTO v_next_settings
  FROM public.withdrawal_level_settings
  WHERE level = v_current_level + 1
  LIMIT 1;

  SELECT count(*) INTO v_active_referrals
  FROM public.referral_relationships
  WHERE referrer_user_id = p_user_id
    AND status = 'ACTIVE';

  IF v_currency IS NOT NULL THEN
    IF v_currency NOT IN ('USDT', 'USDC', 'TON') THEN
      v_allowed := false;
      v_reason := 'Only USDT, USDC, and TON can be withdrawn';
    ELSE
      SELECT COALESCE(balance, 0) INTO v_available
      FROM public.crypto_wallets
      WHERE user_id = p_user_id AND currency = v_currency;
    END IF;
  END IF;

  v_minimum := COALESCE(v_current_settings.minimum_withdrawal, 0.05);
  v_cooldown := v_profile.next_withdrawal_available_at IS NOT NULL
    AND now() < v_profile.next_withdrawal_available_at;

  IF v_allowed AND COALESCE(v_profile.is_banned, false) THEN
    v_allowed := false;
    v_reason := 'Account is banned';
  ELSIF v_allowed AND v_cooldown THEN
    v_allowed := false;
    v_reason := 'Withdrawal cooldown active';
  ELSIF v_allowed
    AND COALESCE(v_level.upgrade_required, false)
    AND v_current_level < 5 THEN
    v_allowed := false;
    v_reason := format(
      'Complete %s more active referral(s) to unlock Level %s',
      GREATEST(0, COALESCE(v_next_settings.required_active_referrals, 0) - v_active_referrals),
      v_current_level + 1
    );
  ELSIF v_allowed AND p_amount IS NOT NULL AND p_amount < v_minimum THEN
    v_allowed := false;
    v_reason := format('Minimum withdrawal for Lv.%s is $%s', v_current_level, to_char(v_minimum, 'FM999999990.00'));
  ELSIF v_allowed AND p_amount IS NOT NULL AND v_currency IS NOT NULL AND v_available < p_amount THEN
    v_allowed := false;
    v_reason := format('Insufficient %s balance', v_currency);
  END IF;

  RETURN jsonb_build_object(
    'allowed', v_allowed,
    'reason', v_reason,
    'level', v_current_level,
    'minimumWithdrawal', v_minimum,
    'successfulWithdrawalsAtLevel', COALESCE(v_level.successful_withdrawals_at_level, 0),
    'withdrawalsRequiredAtLevel', COALESCE(v_current_settings.withdrawals_before_upgrade, 5),
    'activeReferrals', v_active_referrals,
    'activeReferralsRequiredForNextLevel', CASE WHEN v_current_level < 5 THEN COALESCE(v_next_settings.required_active_referrals, 0) ELSE 0 END,
    'nextLevel', CASE WHEN v_current_level < 5 THEN v_current_level + 1 ELSE NULL END,
    'cooldownActive', v_cooldown,
    'nextWithdrawalAt', v_profile.next_withdrawal_available_at,
    'earnedBalance', COALESCE(v_profile.earned_balance, 0),
    'availableToWithdraw', v_available
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.record_successful_withdrawal_once(
  p_user_id uuid,
  p_amount numeric,
  p_status text,
  p_source text,
  p_withdrawal_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_level public.user_withdrawal_levels%ROWTYPE;
  v_settings public.withdrawal_level_settings%ROWTYPE;
  v_new_count integer;
BEGIN
  IF p_status NOT IN ('approved', 'paid', 'completed', 'success') THEN
    RETURN jsonb_build_object('success', false, 'counted', false, 'reason', 'Non-final status');
  END IF;

  INSERT INTO public.withdrawal_success_events(source, withdrawal_id, user_id, amount)
  VALUES (p_source, p_withdrawal_id, p_user_id, p_amount)
  ON CONFLICT (source, withdrawal_id) DO NOTHING;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', true, 'counted', false, 'reason', 'Already counted');
  END IF;

  PERFORM public.ensure_user_withdrawal_state(p_user_id);
  SELECT * INTO v_level
  FROM public.user_withdrawal_levels
  WHERE user_id = p_user_id
  FOR UPDATE;

  SELECT * INTO v_settings
  FROM public.withdrawal_level_settings
  WHERE level = COALESCE(v_level.current_level, 0)
  LIMIT 1;

  v_new_count := COALESCE(v_level.successful_withdrawals_at_level, 0) + 1;

  UPDATE public.user_withdrawal_levels
  SET successful_withdrawals_at_level = v_new_count,
      upgrade_required = CASE
        WHEN current_level < 5 AND v_new_count >= COALESCE(v_settings.withdrawals_before_upgrade, 5)
        THEN true
        ELSE upgrade_required
      END,
      updated_at = now()
  WHERE user_id = p_user_id;

  UPDATE public.profiles
  SET last_successful_withdrawal_at = now(),
      next_withdrawal_available_at = now() + interval '24 hours',
      successful_withdrawals_total = COALESCE(successful_withdrawals_total, 0) + 1,
      withdrawal_level_updated_at = now()
  WHERE id = p_user_id;

  PERFORM public.complete_level_upgrade_if_ready(p_user_id);

  RETURN jsonb_build_object('success', true, 'counted', true, 'successfulWithdrawalsAtLevel', v_new_count);
END;
$$;

CREATE OR REPLACE FUNCTION public.record_successful_fcx_withdrawal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.status IN ('approved', 'paid', 'completed')
     AND OLD.status IS DISTINCT FROM NEW.status
     AND NEW.processed_by IS NOT NULL THEN
    PERFORM public.record_successful_withdrawal_once(
      NEW.user_id, NEW.amount_fcx, NEW.status, 'fcx', NEW.id
    );
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.submit_withdrawal(
  p_user_id uuid,
  p_currency text,
  p_network text,
  p_amount numeric,
  p_address text
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_eligibility jsonb;
  v_balance numeric;
  v_currency text := upper(trim(p_currency));
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> p_user_id THEN
    RETURN json_build_object('success', false, 'error', 'Unauthorized withdrawal request');
  END IF;

  IF p_amount IS NULL OR p_amount <= 0 THEN
    RETURN json_build_object('success', false, 'error', 'Withdrawal amount must be greater than zero');
  END IF;

  IF v_currency NOT IN ('USDT', 'USDC', 'TON') THEN
    RETURN json_build_object('success', false, 'error', 'Only USDT, USDC, and TON can be withdrawn. FCX must be swapped first');
  END IF;

  IF nullif(btrim(p_network), '') IS NULL OR nullif(btrim(p_address), '') IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'Network and wallet address are required');
  END IF;

  v_eligibility := public.get_withdrawal_eligibility(p_user_id, v_currency, p_amount);
  IF COALESCE((v_eligibility->>'allowed')::boolean, false) = false THEN
    RETURN json_build_object(
      'success', false,
      'error', COALESCE(v_eligibility->>'reason', 'Withdrawal is not available'),
      'eligibility', v_eligibility
    );
  END IF;

  SELECT balance INTO v_balance
  FROM public.crypto_wallets
  WHERE user_id = p_user_id AND currency = v_currency
  FOR UPDATE;

  IF v_balance IS NULL OR v_balance < p_amount THEN
    RETURN json_build_object('success', false, 'error', 'Insufficient ' || v_currency || ' balance');
  END IF;

  UPDATE public.crypto_wallets
  SET balance = balance - p_amount, updated_at = now()
  WHERE user_id = p_user_id AND currency = v_currency;

  INSERT INTO public.crypto_withdrawal_requests(user_id, currency, network, amount, wallet_address, status)
  VALUES (p_user_id, v_currency, btrim(p_network), p_amount, btrim(p_address), 'pending');

  RETURN json_build_object('success', true, 'eligibility', v_eligibility);
END;
$function$;

-- FCX is not a withdrawal coin. Keep the legacy RPC name available for old
-- clients, but make it fail closed instead of creating a direct-FCX payout.
CREATE OR REPLACE FUNCTION public.request_withdrawal(
  p_amount_fcx numeric,
  p_currency text,
  p_wallet_address text
)
RETURNS jsonb
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT jsonb_build_object(
    'success', false,
    'error', 'FCX cannot be withdrawn directly. Swap earned FCX into USDT, USDC, or TON first.'
  );
$$;

REVOKE ALL ON FUNCTION public.request_withdrawal(numeric, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.request_withdrawal(numeric, text, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.process_crypto_withdrawal(
  p_request_id uuid,
  p_status text,
  p_admin_id uuid,
  p_tx_hash text DEFAULT NULL,
  p_admin_note text DEFAULT NULL
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_request public.crypto_withdrawal_requests%ROWTYPE;
  v_new_balance numeric;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = p_admin_id) THEN
    RETURN json_build_object('success', false, 'error_code', 'unauthorized', 'error', 'Admin access required');
  END IF;
  IF p_status NOT IN ('completed', 'rejected') THEN
    RETURN json_build_object('success', false, 'error_code', 'invalid_status', 'error', 'Status must be completed or rejected');
  END IF;

  SELECT * INTO v_request FROM public.crypto_withdrawal_requests WHERE id = p_request_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error_code', 'not_found', 'error', 'Crypto withdrawal not found');
  END IF;
  IF v_request.status <> 'pending' THEN
    RETURN json_build_object('success', false, 'error_code', 'already_processed', 'error', 'Withdrawal was already processed', 'status', v_request.status);
  END IF;

  IF p_status = 'rejected' THEN
    UPDATE public.crypto_wallets
    SET balance = balance + v_request.amount, updated_at = now()
    WHERE user_id = v_request.user_id AND currency = v_request.currency
    RETURNING balance INTO v_new_balance;
    IF NOT FOUND THEN
      RETURN json_build_object('success', false, 'error_code', 'wallet_not_found', 'error', 'Crypto wallet could not be restored');
    END IF;
  END IF;

  UPDATE public.crypto_withdrawal_requests
  SET status = p_status,
      tx_hash = CASE WHEN p_status = 'completed' THEN nullif(btrim(p_tx_hash), '') ELSE NULL END,
      admin_note = nullif(btrim(p_admin_note), ''),
      processed_by = p_admin_id,
      processed_at = now()
  WHERE id = p_request_id;

  IF p_status = 'completed' THEN
    PERFORM public.record_successful_withdrawal_once(
      v_request.user_id, v_request.amount, 'completed', 'crypto', v_request.id
    );
  END IF;

  INSERT INTO public.wallet_audit_logs(user_id, action, details)
  VALUES (
    v_request.user_id,
    CASE WHEN p_status = 'rejected' THEN 'crypto_withdrawal_rejected' ELSE 'crypto_withdrawal_completed' END,
    jsonb_build_object('withdrawal_id', v_request.id, 'currency', v_request.currency, 'amount', v_request.amount, 'network', v_request.network, 'admin_id', p_admin_id, 'refunded_balance', CASE WHEN p_status = 'rejected' THEN v_new_balance ELSE NULL END)
  );

  RETURN json_build_object('success', true, 'status', p_status, 'withdrawal_id', p_request_id);
END;
$function$;

-- Ensure FCX conversion also consumes only earned balance. Existing values are
-- unchanged; this affects only future swaps.
CREATE OR REPLACE FUNCTION public.execute_fcx_crypto_swap(
  p_user_id uuid,
  p_fcx_amount numeric,
  p_target_currency text,
  p_target_price_usd numeric
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_settings record;
  v_balance numeric;
  v_daily_total numeric;
  v_currency text := lower(trim(p_target_currency));
  v_fee numeric;
  v_amount_after_fee numeric;
  v_estimated_usd numeric;
  v_token_amount numeric;
  v_new_balance numeric;
  v_swap_id uuid;
BEGIN
  IF p_fcx_amount IS NULL OR p_fcx_amount <= 0 THEN RAISE EXCEPTION 'Invalid FCX amount'; END IF;
  IF v_currency NOT IN ('usdt', 'usdc', 'ton') THEN RAISE EXCEPTION 'Target currency must be USDT, USDC, or TON'; END IF;
  IF p_target_price_usd IS NULL OR p_target_price_usd <= 0 THEN RAISE EXCEPTION 'Live target price is unavailable'; END IF;

  SELECT exchange_rate_fcx_usd, min_swap_fcx, max_daily_swap_fcx, swap_fee_percent INTO v_settings
  FROM public.platform_settings WHERE id = 1;
  IF NOT FOUND THEN RAISE EXCEPTION 'Platform settings not found'; END IF;
  IF p_fcx_amount < COALESCE(v_settings.min_swap_fcx, 100) THEN RAISE EXCEPTION 'Minimum swap is % FCX', COALESCE(v_settings.min_swap_fcx, 100); END IF;

  SELECT earned_balance INTO v_balance FROM public.profiles WHERE id = p_user_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Profile not found'; END IF;
  IF v_balance < p_fcx_amount THEN RAISE EXCEPTION 'Insufficient Earned Balance'; END IF;

  SELECT COALESCE(sum(fcx_amount), 0) INTO v_daily_total
  FROM public.swap_requests WHERE user_id = p_user_id AND status = 'approved' AND created_at >= date_trunc('day', now());
  IF v_daily_total + p_fcx_amount > COALESCE(v_settings.max_daily_swap_fcx, 10000) THEN RAISE EXCEPTION 'Daily swap limit is % FCX', COALESCE(v_settings.max_daily_swap_fcx, 10000); END IF;

  v_fee := p_fcx_amount * (COALESCE(v_settings.swap_fee_percent, 5) / 100);
  v_amount_after_fee := p_fcx_amount - v_fee;
  v_estimated_usd := v_amount_after_fee * COALESCE(v_settings.exchange_rate_fcx_usd, 0.001);
  v_token_amount := v_estimated_usd / p_target_price_usd;
  v_new_balance := v_balance - p_fcx_amount;

  UPDATE public.profiles SET earned_balance = v_new_balance, updated_at = now() WHERE id = p_user_id;
  INSERT INTO public.crypto_wallets(user_id, currency, balance) VALUES (p_user_id, upper(v_currency), v_token_amount)
  ON CONFLICT (user_id, currency) DO UPDATE SET balance = COALESCE(public.crypto_wallets.balance, 0) + EXCLUDED.balance, updated_at = now();
  INSERT INTO public.swap_requests(user_id, fcx_amount, fee, amount_after_fee, exchange_rate, estimated_usd, target_currency, target_price_usd, token_amount, status, processed_by, processed_at)
  VALUES (p_user_id, p_fcx_amount, v_fee, v_amount_after_fee, COALESCE(v_settings.exchange_rate_fcx_usd, 0.001), v_estimated_usd, v_currency, p_target_price_usd, v_token_amount, 'approved', p_user_id, now()) RETURNING id INTO v_swap_id;
  INSERT INTO public.fcx_transactions(user_id, type, amount, balance_after, description, reference_id, status)
  VALUES (p_user_id, 'swap_out', -p_fcx_amount, v_new_balance, 'Swap ' || p_fcx_amount || ' FCX → ' || upper(v_currency), v_swap_id::text, 'completed');
  INSERT INTO public.wallet_audit_logs(user_id, action, details)
  VALUES (p_user_id, 'swap_approved', jsonb_build_object('swap_id', v_swap_id, 'fcx_amount', p_fcx_amount, 'estimated_usd', v_estimated_usd, 'token_amount', v_token_amount, 'target', v_currency, 'target_price_usd', p_target_price_usd, 'balance_type', 'earned'));

  RETURN jsonb_build_object('success', true, 'swap', jsonb_build_object('id', v_swap_id, 'fcx_amount', p_fcx_amount, 'fee', v_fee, 'amount_after_fee', v_amount_after_fee, 'exchange_rate', COALESCE(v_settings.exchange_rate_fcx_usd, 0.001), 'estimated_usd', v_estimated_usd, 'target_currency', v_currency, 'target_price_usd', p_target_price_usd, 'token_amount', v_token_amount, 'status', 'approved'));
END;
$$;

REVOKE ALL ON FUNCTION public.get_withdrawal_eligibility(uuid, text, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_withdrawal_eligibility(uuid, text, numeric) TO authenticated, service_role;
NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20260922050000_add_withdrawal_level_maximums.sql
-- -----------------------------------------------------------------------------
-- Add per-level maximum withdrawal limits without changing existing balances or history.
-- Production default: each level's maximum equals its configured minimum.

ALTER TABLE public.withdrawal_level_settings
  ADD COLUMN IF NOT EXISTS maximum_withdrawal numeric(20,4);

UPDATE public.withdrawal_level_settings
SET maximum_withdrawal = minimum_withdrawal
WHERE maximum_withdrawal IS NULL;

ALTER TABLE public.withdrawal_level_settings
  ALTER COLUMN maximum_withdrawal SET NOT NULL;

ALTER TABLE public.withdrawal_level_settings
  DROP CONSTRAINT IF EXISTS withdrawal_level_settings_maximum_check;

ALTER TABLE public.withdrawal_level_settings
  ADD CONSTRAINT withdrawal_level_settings_maximum_check
  CHECK (maximum_withdrawal >= minimum_withdrawal);

CREATE OR REPLACE FUNCTION public.get_withdrawal_eligibility(
  p_user_id uuid,
  p_currency text DEFAULT NULL,
  p_amount numeric DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
VOLATILE
SET search_path = public
AS $$
DECLARE
  v_profile public.profiles%ROWTYPE;
  v_level public.user_withdrawal_levels%ROWTYPE;
  v_current_settings public.withdrawal_level_settings%ROWTYPE;
  v_next_settings public.withdrawal_level_settings%ROWTYPE;
  v_active_referrals integer := 0;
  v_available numeric := 0;
  v_currency text := upper(nullif(trim(p_currency), ''));
  v_current_level integer := 0;
  v_minimum numeric;
  v_maximum numeric;
  v_cooldown boolean := false;
  v_allowed boolean := true;
  v_reason text := NULL;
BEGIN
  SELECT * INTO v_profile FROM public.profiles WHERE id = p_user_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'allowed', false, 'reason', 'User not found', 'level', 0,
      'minimumWithdrawal', 0, 'maximumWithdrawal', 0,
      'successfulWithdrawalsAtLevel', 0, 'withdrawalsRequiredAtLevel', 0,
      'activeReferrals', 0, 'activeReferralsRequiredForNextLevel', 0,
      'nextLevel', NULL, 'cooldownActive', false, 'nextWithdrawalAt', NULL,
      'earnedBalance', 0, 'availableToWithdraw', 0
    );
  END IF;

  PERFORM public.ensure_user_withdrawal_state(p_user_id);
  PERFORM public.complete_level_upgrade_if_ready(p_user_id);

  SELECT * INTO v_level FROM public.user_withdrawal_levels WHERE user_id = p_user_id;
  v_current_level := COALESCE(v_level.current_level, 0);

  SELECT * INTO v_current_settings FROM public.withdrawal_level_settings WHERE level = v_current_level LIMIT 1;
  SELECT * INTO v_next_settings FROM public.withdrawal_level_settings WHERE level = v_current_level + 1 LIMIT 1;

  SELECT count(*) INTO v_active_referrals
  FROM public.referral_relationships
  WHERE referrer_user_id = p_user_id AND status = 'ACTIVE';

  IF v_currency IS NOT NULL THEN
    IF v_currency NOT IN ('USDT', 'USDC', 'TON') THEN
      v_allowed := false;
      v_reason := 'Only USDT, USDC, and TON can be withdrawn';
    ELSE
      SELECT COALESCE(balance, 0) INTO v_available
      FROM public.crypto_wallets
      WHERE user_id = p_user_id AND currency = v_currency;
    END IF;
  END IF;

  v_minimum := COALESCE(v_current_settings.minimum_withdrawal, 0.05);
  v_maximum := COALESCE(v_current_settings.maximum_withdrawal, v_minimum);
  v_cooldown := v_profile.next_withdrawal_available_at IS NOT NULL
    AND now() < v_profile.next_withdrawal_available_at;

  IF v_allowed AND COALESCE(v_profile.is_banned, false) THEN
    v_allowed := false; v_reason := 'Account is banned';
  ELSIF v_allowed AND v_cooldown THEN
    v_allowed := false; v_reason := 'Withdrawal cooldown active';
  ELSIF v_allowed AND COALESCE(v_level.upgrade_required, false) AND v_current_level < 5 THEN
    v_allowed := false;
    v_reason := format('Complete %s more active referral(s) to unlock Level %s', GREATEST(0, COALESCE(v_next_settings.required_active_referrals, 0) - v_active_referrals), v_current_level + 1);
  ELSIF v_allowed AND p_amount IS NOT NULL AND p_amount < v_minimum THEN
    v_allowed := false;
    v_reason := format('Minimum withdrawal for Lv.%s is $%s', v_current_level, to_char(v_minimum, 'FM999999990.00'));
  ELSIF v_allowed AND p_amount IS NOT NULL AND p_amount > v_maximum THEN
    v_allowed := false;
    v_reason := format('Maximum withdrawal for Lv.%s is $%s', v_current_level, to_char(v_maximum, 'FM999999990.00'));
  ELSIF v_allowed AND p_amount IS NOT NULL AND v_currency IS NOT NULL AND v_available < p_amount THEN
    v_allowed := false;
    v_reason := format('Insufficient %s balance', v_currency);
  END IF;

  RETURN jsonb_build_object(
    'allowed', v_allowed,
    'reason', v_reason,
    'level', v_current_level,
    'minimumWithdrawal', v_minimum,
    'maximumWithdrawal', v_maximum,
    'successfulWithdrawalsAtLevel', COALESCE(v_level.successful_withdrawals_at_level, 0),
    'withdrawalsRequiredAtLevel', COALESCE(v_current_settings.withdrawals_before_upgrade, 5),
    'activeReferrals', v_active_referrals,
    'activeReferralsRequiredForNextLevel', CASE WHEN v_current_level < 5 THEN COALESCE(v_next_settings.required_active_referrals, 0) ELSE 0 END,
    'nextLevel', CASE WHEN v_current_level < 5 THEN v_current_level + 1 ELSE NULL END,
    'cooldownActive', v_cooldown,
    'nextWithdrawalAt', v_profile.next_withdrawal_available_at,
    'earnedBalance', COALESCE(v_profile.earned_balance, 0),
    'availableToWithdraw', v_available
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.submit_withdrawal(
  p_user_id uuid,
  p_currency text,
  p_network text,
  p_amount numeric,
  p_address text
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_eligibility jsonb;
  v_balance numeric;
  v_currency text := upper(trim(p_currency));
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> p_user_id THEN
    RETURN json_build_object('success', false, 'error', 'Unauthorized withdrawal request');
  END IF;
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RETURN json_build_object('success', false, 'error', 'Withdrawal amount must be greater than zero');
  END IF;
  IF v_currency NOT IN ('USDT', 'USDC', 'TON') THEN
    RETURN json_build_object('success', false, 'error', 'Only USDT, USDC, and TON can be withdrawn. FCX must be swapped first');
  END IF;
  IF nullif(btrim(p_network), '') IS NULL OR nullif(btrim(p_address), '') IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'Network and wallet address are required');
  END IF;

  v_eligibility := public.get_withdrawal_eligibility(p_user_id, v_currency, p_amount);
  IF COALESCE((v_eligibility->>'allowed')::boolean, false) = false THEN
    RETURN json_build_object('success', false, 'error', COALESCE(v_eligibility->>'reason', 'Withdrawal is not available'), 'eligibility', v_eligibility);
  END IF;

  SELECT balance INTO v_balance
  FROM public.crypto_wallets
  WHERE user_id = p_user_id AND currency = v_currency
  FOR UPDATE;
  IF v_balance IS NULL OR v_balance < p_amount THEN
    RETURN json_build_object('success', false, 'error', 'Insufficient ' || v_currency || ' balance');
  END IF;

  UPDATE public.crypto_wallets SET balance = balance - p_amount, updated_at = now()
  WHERE user_id = p_user_id AND currency = v_currency;
  INSERT INTO public.crypto_withdrawal_requests(user_id, currency, network, amount, wallet_address, status)
  VALUES (p_user_id, v_currency, btrim(p_network), p_amount, btrim(p_address), 'pending');

  RETURN json_build_object('success', true, 'eligibility', v_eligibility);
END;
$function$;

REVOKE ALL ON FUNCTION public.get_withdrawal_eligibility(uuid, text, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_withdrawal_eligibility(uuid, text, numeric) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.submit_withdrawal(uuid, text, text, numeric, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_withdrawal(uuid, text, text, numeric, text) TO authenticated;
NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20260922060000_configure_successful_withdrawal_cooldown.sql
-- -----------------------------------------------------------------------------
-- Configure the successful-withdrawal cooldown as exactly 24 hours.
-- Additive and non-destructive: no balances or withdrawal records are changed.

ALTER TABLE public.withdrawal_level_settings
  ADD COLUMN IF NOT EXISTS cooldown_hours numeric(6,2) NOT NULL DEFAULT 24;

ALTER TABLE public.withdrawal_level_settings
  DROP CONSTRAINT IF EXISTS withdrawal_level_settings_cooldown_hours_check;

ALTER TABLE public.withdrawal_level_settings
  ADD CONSTRAINT withdrawal_level_settings_cooldown_hours_check
  CHECK (cooldown_hours > 0);

UPDATE public.withdrawal_level_settings
SET cooldown_hours = 24
WHERE cooldown_hours IS NULL OR cooldown_hours <= 0;

CREATE OR REPLACE FUNCTION public.get_withdrawal_eligibility(
  p_user_id uuid,
  p_currency text DEFAULT NULL,
  p_amount numeric DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
VOLATILE
SET search_path = public
AS $$
DECLARE
  v_profile public.profiles%ROWTYPE;
  v_level public.user_withdrawal_levels%ROWTYPE;
  v_current_settings public.withdrawal_level_settings%ROWTYPE;
  v_next_settings public.withdrawal_level_settings%ROWTYPE;
  v_active_referrals integer := 0;
  v_available numeric := 0;
  v_currency text := upper(nullif(trim(p_currency), ''));
  v_current_level integer := 0;
  v_minimum numeric;
  v_maximum numeric;
  v_cooldown boolean := false;
  v_allowed boolean := true;
  v_reason text := NULL;
BEGIN
  SELECT * INTO v_profile FROM public.profiles WHERE id = p_user_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('allowed', false, 'reason', 'User not found', 'level', 0, 'minimumWithdrawal', 0, 'maximumWithdrawal', 0, 'cooldownHours', 24, 'successfulWithdrawalsAtLevel', 0, 'withdrawalsRequiredAtLevel', 0, 'activeReferrals', 0, 'activeReferralsRequiredForNextLevel', 0, 'nextLevel', NULL, 'cooldownActive', false, 'nextWithdrawalAt', NULL, 'earnedBalance', 0, 'availableToWithdraw', 0);
  END IF;

  PERFORM public.ensure_user_withdrawal_state(p_user_id);
  PERFORM public.complete_level_upgrade_if_ready(p_user_id);
  SELECT * INTO v_level FROM public.user_withdrawal_levels WHERE user_id = p_user_id;
  v_current_level := COALESCE(v_level.current_level, 0);
  SELECT * INTO v_current_settings FROM public.withdrawal_level_settings WHERE level = v_current_level LIMIT 1;
  SELECT * INTO v_next_settings FROM public.withdrawal_level_settings WHERE level = v_current_level + 1 LIMIT 1;
  SELECT count(*) INTO v_active_referrals FROM public.referral_relationships WHERE referrer_user_id = p_user_id AND status = 'ACTIVE';

  IF v_currency IS NOT NULL THEN
    IF v_currency NOT IN ('USDT', 'USDC', 'TON') THEN
      v_allowed := false; v_reason := 'Only USDT, USDC, and TON can be withdrawn';
    ELSE
      SELECT COALESCE(balance, 0) INTO v_available FROM public.crypto_wallets WHERE user_id = p_user_id AND currency = v_currency;
    END IF;
  END IF;

  v_minimum := COALESCE(v_current_settings.minimum_withdrawal, 0.05);
  v_maximum := COALESCE(v_current_settings.maximum_withdrawal, v_minimum);
  v_cooldown := v_profile.next_withdrawal_available_at IS NOT NULL AND now() < v_profile.next_withdrawal_available_at;

  IF v_allowed AND COALESCE(v_profile.is_banned, false) THEN
    v_allowed := false; v_reason := 'Account is banned';
  ELSIF v_allowed AND v_cooldown THEN
    v_allowed := false; v_reason := 'Withdrawal cooldown active';
  ELSIF v_allowed AND COALESCE(v_level.upgrade_required, false) AND v_current_level < 5 THEN
    v_allowed := false; v_reason := format('Complete %s more active referral(s) to unlock Level %s', GREATEST(0, COALESCE(v_next_settings.required_active_referrals, 0) - v_active_referrals), v_current_level + 1);
  ELSIF v_allowed AND p_amount IS NOT NULL AND p_amount < v_minimum THEN
    v_allowed := false; v_reason := format('Minimum withdrawal for Lv.%s is $%s', v_current_level, to_char(v_minimum, 'FM999999990.00'));
  ELSIF v_allowed AND p_amount IS NOT NULL AND p_amount > v_maximum THEN
    v_allowed := false; v_reason := format('Maximum withdrawal for Lv.%s is $%s', v_current_level, to_char(v_maximum, 'FM999999990.00'));
  ELSIF v_allowed AND p_amount IS NOT NULL AND v_currency IS NOT NULL AND v_available < p_amount THEN
    v_allowed := false; v_reason := format('Insufficient %s balance', v_currency);
  END IF;

  RETURN jsonb_build_object(
    'allowed', v_allowed,
    'reason', v_reason,
    'level', v_current_level,
    'minimumWithdrawal', v_minimum,
    'maximumWithdrawal', v_maximum,
    'cooldownHours', COALESCE(v_current_settings.cooldown_hours, 24),
    'successfulWithdrawalsAtLevel', COALESCE(v_level.successful_withdrawals_at_level, 0),
    'withdrawalsRequiredAtLevel', COALESCE(v_current_settings.withdrawals_before_upgrade, 5),
    'activeReferrals', v_active_referrals,
    'activeReferralsRequiredForNextLevel', CASE WHEN v_current_level < 5 THEN COALESCE(v_next_settings.required_active_referrals, 0) ELSE 0 END,
    'nextLevel', CASE WHEN v_current_level < 5 THEN v_current_level + 1 ELSE NULL END,
    'cooldownActive', v_cooldown,
    'nextWithdrawalAt', v_profile.next_withdrawal_available_at,
    'earnedBalance', COALESCE(v_profile.earned_balance, 0),
    'availableToWithdraw', v_available
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.record_successful_withdrawal_once(
  p_user_id uuid,
  p_amount numeric,
  p_status text,
  p_source text,
  p_withdrawal_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_level public.user_withdrawal_levels%ROWTYPE;
  v_settings public.withdrawal_level_settings%ROWTYPE;
  v_new_count integer;
  v_cooldown interval;
BEGIN
  IF p_status NOT IN ('approved', 'paid', 'completed', 'success') THEN
    RETURN jsonb_build_object('success', false, 'counted', false, 'reason', 'Non-final status');
  END IF;

  INSERT INTO public.withdrawal_success_events(source, withdrawal_id, user_id, amount)
  VALUES (p_source, p_withdrawal_id, p_user_id, p_amount)
  ON CONFLICT (source, withdrawal_id) DO NOTHING;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', true, 'counted', false, 'reason', 'Already counted');
  END IF;

  PERFORM public.ensure_user_withdrawal_state(p_user_id);
  SELECT * INTO v_level FROM public.user_withdrawal_levels WHERE user_id = p_user_id FOR UPDATE;
  SELECT * INTO v_settings FROM public.withdrawal_level_settings WHERE level = COALESCE(v_level.current_level, 0) LIMIT 1;
  v_new_count := COALESCE(v_level.successful_withdrawals_at_level, 0) + 1;
  v_cooldown := make_interval(secs => (COALESCE(v_settings.cooldown_hours, 24) * 3600)::double precision);

  UPDATE public.user_withdrawal_levels
  SET successful_withdrawals_at_level = v_new_count,
      upgrade_required = CASE WHEN current_level < 5 AND v_new_count >= COALESCE(v_settings.withdrawals_before_upgrade, 5) THEN true ELSE upgrade_required END,
      updated_at = now()
  WHERE user_id = p_user_id;

  UPDATE public.profiles
  SET last_successful_withdrawal_at = now(),
      next_withdrawal_available_at = now() + v_cooldown,
      successful_withdrawals_total = COALESCE(successful_withdrawals_total, 0) + 1,
      withdrawal_level_updated_at = now()
  WHERE id = p_user_id;

  PERFORM public.complete_level_upgrade_if_ready(p_user_id);
  RETURN jsonb_build_object('success', true, 'counted', true, 'successfulWithdrawalsAtLevel', v_new_count, 'nextWithdrawalAt', now() + v_cooldown);
END;
$$;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20260922070000_global_submission_withdrawal_cooldown.sql
-- -----------------------------------------------------------------------------
-- Global 24-hour cooldown starts when a crypto withdrawal is submitted.
-- Additive and non-destructive: no balances, users, or withdrawal history are changed.

CREATE OR REPLACE FUNCTION public.submit_withdrawal(
  p_user_id uuid,
  p_currency text,
  p_network text,
  p_amount numeric,
  p_address text
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_eligibility jsonb;
  v_balance numeric;
  v_currency text := upper(trim(p_currency));
  v_next_withdrawal_at timestamptz;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> p_user_id THEN
    RETURN json_build_object('success', false, 'error', 'Unauthorized withdrawal request');
  END IF;
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RETURN json_build_object('success', false, 'error', 'Withdrawal amount must be greater than zero');
  END IF;
  IF v_currency NOT IN ('USDT', 'USDC', 'TON') THEN
    RETURN json_build_object('success', false, 'error', 'Only USDT, USDC, and TON can be withdrawn. FCX must be swapped first');
  END IF;
  IF nullif(btrim(p_network), '') IS NULL OR nullif(btrim(p_address), '') IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'Network and wallet address are required');
  END IF;

  -- Serialize all withdrawal attempts for this user. This makes the cooldown
  -- check and request creation one atomic operation under concurrent requests.
  PERFORM 1 FROM public.profiles WHERE id = p_user_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Profile not found');
  END IF;

  v_eligibility := public.get_withdrawal_eligibility(p_user_id, v_currency, p_amount);
  IF COALESCE((v_eligibility->>'allowed')::boolean, false) = false THEN
    RETURN json_build_object(
      'success', false,
      'error', COALESCE(v_eligibility->>'reason', 'Withdrawal is not available'),
      'eligibility', v_eligibility
    );
  END IF;

  SELECT balance INTO v_balance
  FROM public.crypto_wallets
  WHERE user_id = p_user_id AND currency = v_currency
  FOR UPDATE;
  IF v_balance IS NULL OR v_balance < p_amount THEN
    RETURN json_build_object('success', false, 'error', 'Insufficient ' || v_currency || ' balance');
  END IF;

  UPDATE public.crypto_wallets
  SET balance = balance - p_amount,
      updated_at = now()
  WHERE user_id = p_user_id AND currency = v_currency;

  INSERT INTO public.crypto_withdrawal_requests (
    user_id, currency, network, amount, wallet_address, status
  ) VALUES (
    p_user_id, v_currency, btrim(p_network), p_amount, btrim(p_address), 'pending'
  );

  -- This is the single global cooldown timestamp for every level and coin.
  -- It begins at submission time and uses PostgreSQL server time.
  v_next_withdrawal_at := now() + interval '24 hours';
  UPDATE public.profiles
  SET next_withdrawal_available_at = v_next_withdrawal_at,
      updated_at = now()
  WHERE id = p_user_id;

  RETURN json_build_object(
    'success', true,
    'nextWithdrawalAt', v_next_withdrawal_at,
    'eligibility', jsonb_set(v_eligibility, '{nextWithdrawalAt}', to_jsonb(v_next_withdrawal_at))
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.submit_withdrawal(uuid, text, text, numeric, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_withdrawal(uuid, text, text, numeric, text) TO authenticated;
NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20260922080000_preserve_submission_cooldown.sql
-- -----------------------------------------------------------------------------
-- Preserve the single submission-based global cooldown when an admin later
-- completes the withdrawal. Do not create a second cooldown origin.

CREATE OR REPLACE FUNCTION public.record_successful_withdrawal_once(
  p_user_id uuid,
  p_amount numeric,
  p_status text,
  p_source text,
  p_withdrawal_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_level public.user_withdrawal_levels%ROWTYPE;
  v_settings public.withdrawal_level_settings%ROWTYPE;
  v_new_count integer;
  v_cooldown interval;
BEGIN
  IF p_status NOT IN ('approved', 'paid', 'completed', 'success') THEN
    RETURN jsonb_build_object('success', false, 'counted', false, 'reason', 'Non-final status');
  END IF;

  INSERT INTO public.withdrawal_success_events(source, withdrawal_id, user_id, amount)
  VALUES (p_source, p_withdrawal_id, p_user_id, p_amount)
  ON CONFLICT (source, withdrawal_id) DO NOTHING;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', true, 'counted', false, 'reason', 'Already counted');
  END IF;

  PERFORM public.ensure_user_withdrawal_state(p_user_id);
  SELECT * INTO v_level FROM public.user_withdrawal_levels WHERE user_id = p_user_id FOR UPDATE;
  SELECT * INTO v_settings FROM public.withdrawal_level_settings WHERE level = COALESCE(v_level.current_level, 0) LIMIT 1;
  v_new_count := COALESCE(v_level.successful_withdrawals_at_level, 0) + 1;
  v_cooldown := make_interval(secs => (COALESCE(v_settings.cooldown_hours, 24) * 3600)::double precision);

  UPDATE public.user_withdrawal_levels
  SET successful_withdrawals_at_level = v_new_count,
      upgrade_required = CASE WHEN current_level < 5 AND v_new_count >= COALESCE(v_settings.withdrawals_before_upgrade, 5) THEN true ELSE upgrade_required END,
      updated_at = now()
  WHERE user_id = p_user_id;

  UPDATE public.profiles
  SET last_successful_withdrawal_at = now(),
      next_withdrawal_available_at = CASE
        WHEN next_withdrawal_available_at IS NULL OR next_withdrawal_available_at <= now()
        THEN now() + v_cooldown
        ELSE next_withdrawal_available_at
      END,
      successful_withdrawals_total = COALESCE(successful_withdrawals_total, 0) + 1,
      withdrawal_level_updated_at = now()
  WHERE id = p_user_id;

  PERFORM public.complete_level_upgrade_if_ready(p_user_id);
  RETURN jsonb_build_object('success', true, 'counted', true, 'successfulWithdrawalsAtLevel', v_new_count);
END;
$$;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20260922090000_fix_withdrawal_cooldown_interval.sql
-- -----------------------------------------------------------------------------
-- PostgreSQL's make_interval(hours => ...) requires an integer, while
-- cooldown_hours is numeric so fractional-hour settings remain supported.

CREATE OR REPLACE FUNCTION public.record_successful_withdrawal_once(
  p_user_id uuid,
  p_amount numeric,
  p_status text,
  p_source text,
  p_withdrawal_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_level public.user_withdrawal_levels%ROWTYPE;
  v_settings public.withdrawal_level_settings%ROWTYPE;
  v_new_count integer;
  v_cooldown interval;
BEGIN
  IF p_status NOT IN ('approved', 'paid', 'completed', 'success') THEN
    RETURN jsonb_build_object('success', false, 'counted', false, 'reason', 'Non-final status');
  END IF;

  INSERT INTO public.withdrawal_success_events(source, withdrawal_id, user_id, amount)
  VALUES (p_source, p_withdrawal_id, p_user_id, p_amount)
  ON CONFLICT (source, withdrawal_id) DO NOTHING;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', true, 'counted', false, 'reason', 'Already counted');
  END IF;

  PERFORM public.ensure_user_withdrawal_state(p_user_id);
  SELECT * INTO v_level FROM public.user_withdrawal_levels WHERE user_id = p_user_id FOR UPDATE;
  SELECT * INTO v_settings FROM public.withdrawal_level_settings WHERE level = COALESCE(v_level.current_level, 0) LIMIT 1;
  v_new_count := COALESCE(v_level.successful_withdrawals_at_level, 0) + 1;
  v_cooldown := make_interval(secs => (COALESCE(v_settings.cooldown_hours, 24) * 3600)::double precision);

  UPDATE public.user_withdrawal_levels
  SET successful_withdrawals_at_level = v_new_count,
      upgrade_required = CASE WHEN current_level < 5 AND v_new_count >= COALESCE(v_settings.withdrawals_before_upgrade, 5) THEN true ELSE upgrade_required END,
      updated_at = now()
  WHERE user_id = p_user_id;

  UPDATE public.profiles
  SET last_successful_withdrawal_at = now(),
      next_withdrawal_available_at = CASE
        WHEN next_withdrawal_available_at IS NULL OR next_withdrawal_available_at <= now()
        THEN now() + v_cooldown
        ELSE next_withdrawal_available_at
      END,
      successful_withdrawals_total = COALESCE(successful_withdrawals_total, 0) + 1,
      withdrawal_level_updated_at = now()
  WHERE id = p_user_id;

  PERFORM public.complete_level_upgrade_if_ready(p_user_id);
  RETURN jsonb_build_object('success', true, 'counted', true, 'successfulWithdrawalsAtLevel', v_new_count);
END;
$$;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260922100000_require_daily_mining_ads_for_withdrawal.sql
-- -----------------------------------------------------------------------------
-- Require the configured mining ad boost session before any crypto withdrawal.

CREATE OR REPLACE FUNCTION public.get_mining_boost_status(p_user_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
DECLARE
  v_max_ads integer;
  v_session public.mining_sessions%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> p_user_id THEN
    RETURN jsonb_build_object('completed', false, 'error', 'Unauthorized request');
  END IF;

  SELECT COALESCE(max_ads_per_session, 0)
  INTO v_max_ads
  FROM public.platform_settings
  LIMIT 1;

  SELECT *
  INTO v_session
  FROM public.mining_sessions
  WHERE user_id = p_user_id
    AND started_at >= date_trunc('day', now())
  ORDER BY started_at DESC
  LIMIT 1;

  RETURN jsonb_build_object(
    'completed', COALESCE(v_max_ads, 0) = 0 OR COALESCE(v_session.ads_watched, 0) >= COALESCE(v_max_ads, 0),
    'requiredAds', COALESCE(v_max_ads, 0),
    'completedAds', COALESCE(v_session.ads_watched, 0),
    'sessionId', v_session.id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_mining_boost_status(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_mining_boost_status(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.submit_withdrawal(
  p_user_id uuid,
  p_currency text,
  p_network text,
  p_amount numeric,
  p_address text
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_eligibility jsonb;
  v_mining_status jsonb;
  v_balance numeric;
  v_currency text := upper(trim(p_currency));
  v_next_withdrawal_at timestamptz;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> p_user_id THEN
    RETURN json_build_object('success', false, 'error', 'Unauthorized withdrawal request');
  END IF;
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RETURN json_build_object('success', false, 'error', 'Withdrawal amount must be greater than zero');
  END IF;
  IF v_currency NOT IN ('USDT', 'USDC', 'TON') THEN
    RETURN json_build_object('success', false, 'error', 'Only USDT, USDC, and TON can be withdrawn. FCX must be swapped first');
  END IF;
  IF nullif(btrim(p_network), '') IS NULL OR nullif(btrim(p_address), '') IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'Network and wallet address are required');
  END IF;

  PERFORM 1 FROM public.profiles WHERE id = p_user_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Profile not found');
  END IF;

  v_mining_status := public.get_mining_boost_status(p_user_id);
  IF COALESCE((v_mining_status->>'completed')::boolean, false) = false THEN
    RETURN json_build_object(
      'success', false,
      'error', 'Complete today''s mining ad boost session before withdrawing',
      'miningBoost', v_mining_status
    );
  END IF;

  v_eligibility := public.get_withdrawal_eligibility(p_user_id, v_currency, p_amount);
  IF COALESCE((v_eligibility->>'allowed')::boolean, false) = false THEN
    RETURN json_build_object(
      'success', false,
      'error', COALESCE(v_eligibility->>'reason', 'Withdrawal is not available'),
      'eligibility', v_eligibility
    );
  END IF;

  SELECT balance INTO v_balance
  FROM public.crypto_wallets
  WHERE user_id = p_user_id AND currency = v_currency
  FOR UPDATE;
  IF v_balance IS NULL OR v_balance < p_amount THEN
    RETURN json_build_object('success', false, 'error', 'Insufficient ' || v_currency || ' balance');
  END IF;

  UPDATE public.crypto_wallets
  SET balance = balance - p_amount, updated_at = now()
  WHERE user_id = p_user_id AND currency = v_currency;

  INSERT INTO public.crypto_withdrawal_requests (
    user_id, currency, network, amount, wallet_address, status
  ) VALUES (
    p_user_id, v_currency, btrim(p_network), p_amount, btrim(p_address), 'pending'
  );

  v_next_withdrawal_at := now() + interval '24 hours';
  UPDATE public.profiles
  SET next_withdrawal_available_at = v_next_withdrawal_at,
      updated_at = now()
  WHERE id = p_user_id;

  RETURN json_build_object(
    'success', true,
    'nextWithdrawalAt', v_next_withdrawal_at,
    'eligibility', jsonb_set(v_eligibility, '{nextWithdrawalAt}', to_jsonb(v_next_withdrawal_at))
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.submit_withdrawal(uuid, text, text, numeric, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_withdrawal(uuid, text, text, numeric, text) TO authenticated;
NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260922110000_admin_users_dashboard.sql
-- -----------------------------------------------------------------------------
-- Additive admin user dashboard support. Does not rewrite users, balances, withdrawals, or history.

CREATE INDEX IF NOT EXISTS idx_profiles_created_at_desc
  ON public.profiles(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_profiles_telegram_id
  ON public.profiles(telegram_id);
CREATE INDEX IF NOT EXISTS idx_profiles_username_lower
  ON public.profiles((lower(username)));
CREATE INDEX IF NOT EXISTS idx_profiles_faucetx_handle_lower
  ON public.profiles((lower(faucetx_handle)));
CREATE INDEX IF NOT EXISTS idx_profiles_risk_level
  ON public.profiles(risk_level);

CREATE OR REPLACE FUNCTION public.get_admin_user_statistics(
  p_admin_id uuid,
  p_weekly_since timestamptz,
  p_daily_since timestamptz
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
DECLARE
  v_role text;
  v_result jsonb;
BEGIN
  SELECT role INTO v_role FROM public.admin_users WHERE user_id = p_admin_id;
  IF v_role IS NULL OR v_role NOT IN ('admin', 'super_admin', 'moderator', 'finance') THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  SELECT jsonb_build_object(
    'total_users', count(*),
    'active_now', count(*) FILTER (WHERE last_active_at >= now() - interval '5 minutes'),
    'daily_active', count(*) FILTER (WHERE last_active_at >= p_daily_since),
    'weekly_active', count(*) FILTER (WHERE last_active_at >= p_weekly_since),
    'monthly_active', count(*) FILTER (WHERE last_active_at >= now() - interval '30 days'),
    'new_users_today', count(*) FILTER (WHERE created_at >= date_trunc('day', now() AT TIME ZONE 'UTC')),
    'suspended', count(*) FILTER (WHERE is_banned = true),
    'suspicious', count(*) FILTER (WHERE risk_level IN ('restricted', 'manual_review')),
    'verified', count(*) FILTER (WHERE is_verified = true),
    'earned_balance_total', coalesce(sum(earned_balance), 0),
    'promotional_balance_total', coalesce(sum(promotional_balance), 0)
  ) INTO v_result
  FROM public.profiles;

  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.get_admin_user_statistics(uuid, timestamptz, timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_admin_user_statistics(uuid, timestamptz, timestamptz) TO authenticated, service_role;

-- Keep the original three-argument RPC intact for existing callers. This overload
-- provides the balance-type-aware path used by the admin dashboard.
CREATE OR REPLACE FUNCTION public.admin_adjust_user_balance(
  p_user_id uuid,
  p_amount numeric,
  p_reason text,
  p_balance_type text DEFAULT 'promotional'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role text;
  v_profile public.profiles%ROWTYPE;
  v_before numeric;
  v_after numeric;
  v_wallet_after numeric;
BEGIN
  SELECT role INTO v_role FROM public.admin_users WHERE user_id = auth.uid();
  IF v_role IS NULL OR v_role NOT IN ('admin', 'super_admin', 'finance') THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;
  IF p_balance_type NOT IN ('earned', 'promotional') THEN
    RAISE EXCEPTION 'Balance type must be earned or promotional';
  END IF;
  IF p_amount IS NULL OR p_amount = 0 OR char_length(trim(coalesce(p_reason, ''))) = 0 THEN
    RAISE EXCEPTION 'A non-zero amount and reason are required';
  END IF;

  SELECT * INTO v_profile FROM public.profiles WHERE id = p_user_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'User not found'; END IF;

  v_before := CASE WHEN p_balance_type = 'earned' THEN coalesce(v_profile.earned_balance, 0) ELSE coalesce(v_profile.promotional_balance, 0) END;
  v_after := v_before + p_amount;
  IF v_after < 0 THEN RAISE EXCEPTION 'Adjustment exceeds current balance'; END IF;
  v_wallet_after := coalesce(v_profile.wallet_balance, 0) + p_amount;
  IF v_wallet_after < 0 THEN RAISE EXCEPTION 'Adjustment exceeds total balance'; END IF;

  IF p_balance_type = 'earned' THEN
    UPDATE public.profiles SET earned_balance = v_after, wallet_balance = v_wallet_after, updated_at = now() WHERE id = p_user_id;
  ELSE
    UPDATE public.profiles SET promotional_balance = v_after, wallet_balance = v_wallet_after, updated_at = now() WHERE id = p_user_id;
  END IF;

  INSERT INTO public.transactions(user_id, type, amount, balance_after, description, metadata)
  VALUES (p_user_id, 'adjustment', p_amount, v_wallet_after, trim(p_reason),
    jsonb_build_object('admin_id', auth.uid(), 'reason', trim(p_reason), 'balance_type', p_balance_type,
      'balance_before', v_before, 'balance_after', v_after));

  INSERT INTO public.audit_logs(actor_id, action, target_type, target_id, details)
  VALUES (auth.uid(), 'adjust_user_balance', 'profiles', p_user_id,
    jsonb_build_object('amount', p_amount, 'reason', trim(p_reason), 'balance_type', p_balance_type,
      'balance_before', v_before, 'balance_after', v_after, 'wallet_balance_after', v_wallet_after));

  RETURN jsonb_build_object('success', true, 'balance_type', p_balance_type,
    'balance_before', v_before, 'balance_after', v_after, 'wallet_balance_after', v_wallet_after);
END;
$$;

REVOKE ALL ON FUNCTION public.admin_adjust_user_balance(uuid, numeric, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_adjust_user_balance(uuid, numeric, text, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.admin_set_user_status(
  p_user_id uuid,
  p_suspended boolean,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role text;
  v_previous boolean;
BEGIN
  SELECT role INTO v_role FROM public.admin_users WHERE user_id = auth.uid();
  IF v_role IS NULL OR v_role NOT IN ('admin', 'super_admin', 'moderator') THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;
  IF char_length(trim(coalesce(p_reason, ''))) = 0 THEN
    RAISE EXCEPTION 'A suspension reason is required';
  END IF;

  SELECT is_banned INTO v_previous FROM public.profiles WHERE id = p_user_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'User not found'; END IF;

  UPDATE public.profiles SET is_banned = p_suspended, updated_at = now() WHERE id = p_user_id;
  INSERT INTO public.audit_logs(actor_id, action, target_type, target_id, details)
  VALUES (auth.uid(), CASE WHEN p_suspended THEN 'suspend_user' ELSE 'unsuspend_user' END,
    'profiles', p_user_id, jsonb_build_object('reason', trim(p_reason), 'previous_status', v_previous,
      'new_status', p_suspended));

  RETURN jsonb_build_object('success', true, 'is_banned', p_suspended);
END;
$$;

REVOKE ALL ON FUNCTION public.admin_set_user_status(uuid, boolean, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_set_user_status(uuid, boolean, text) TO authenticated;


-- -----------------------------------------------------------------------------
-- 20260922120000_fix_weekly_leaderboard_utc_and_rank.sql
-- -----------------------------------------------------------------------------
-- Keep the live weekly leaderboard calculation server-authoritative and
-- explicit about UTC boundaries. This migration only replaces functions.

CREATE OR REPLACE FUNCTION public.weekly_leaderboard_scores(p_week_start date)
RETURNS TABLE (user_id uuid, weekly_earned numeric)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  WITH eligible AS (
    SELECT DISTINCT ON (t.user_id, t.type, COALESCE(t.reference_id::text, t.id::text))
      t.user_id, t.amount
    FROM public.transactions t
    JOIN public.profiles p ON p.id = t.user_id AND NOT p.is_banned
    WHERE t.created_at >= (p_week_start::timestamp AT TIME ZONE 'UTC')
      AND t.created_at < ((p_week_start + 7)::timestamp AT TIME ZONE 'UTC')
      AND t.amount > 0
      AND t.type IN ('mining', 'ad', 'rewarded_popup', 'task', 'referral')
      AND t.ledger_status = 'confirmed'
      AND t.balance_type = 'earned'
      AND COALESCE(t.metadata->>'balance_type', 'earned') = 'earned'
      AND COALESCE(t.metadata->>'reversed', 'false') <> 'true'
      AND NOT EXISTS (
        SELECT 1
        FROM public.transactions reversal
        WHERE reversal.reversed_transaction_id = t.id
           OR reversal.metadata->>'reversal_of' = t.id::text
      )
    ORDER BY t.user_id, t.type, COALESCE(t.reference_id::text, t.id::text), t.created_at, t.id
  )
  SELECT e.user_id, sum(e.amount)::numeric(20,4)
  FROM eligible e
  GROUP BY e.user_id;
$$;

CREATE OR REPLACE FUNCTION public.get_weekly_leaderboard()
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_start date := public.weekly_leaderboard_week_start(now());
  v_period public.weekly_leaderboard_periods%ROWTYPE;
  v_user uuid := auth.uid();
  v_current numeric;
  v_rank bigint;
  v_next numeric;
  v_rows jsonb;
BEGIN
  v_period := public.ensure_weekly_leaderboard_period(v_start);
  SELECT weekly_earned INTO v_current
  FROM public.weekly_leaderboard_scores(v_start)
  WHERE user_id = v_user;

  IF v_current IS NOT NULL THEN
    SELECT count(*) + 1 INTO v_rank
    FROM public.weekly_leaderboard_scores(v_start) s
    WHERE s.weekly_earned > v_current;
    SELECT min(s.weekly_earned) INTO v_next
    FROM public.weekly_leaderboard_scores(v_start) s
    WHERE s.weekly_earned > v_current;
  END IF;

  SELECT COALESCE(jsonb_agg(row_to_json(r) ORDER BY r.rank), '[]'::jsonb) INTO v_rows
  FROM (
    SELECT row_number() OVER (ORDER BY s.weekly_earned DESC, s.user_id) AS rank,
      s.user_id, p.username,
      COALESCE(NULLIF(trim(concat_ws(' ', p.first_name, p.last_name)), ''), p.username, 'User') AS display_name,
      p.photo_url, s.weekly_earned
    FROM public.weekly_leaderboard_scores(v_start) s
    JOIN public.profiles p ON p.id = s.user_id
    ORDER BY s.weekly_earned DESC, s.user_id
    LIMIT 10
  ) r;

  RETURN jsonb_build_object(
    'period_id', v_period.id,
    'week_start', v_period.week_start,
    'week_end', v_period.week_end,
    'top_users', v_rows,
    'current_user_rank', v_rank,
    'current_user_weekly_earned', COALESCE(v_current, 0),
    'distance_to_next_rank', GREATEST(COALESCE(v_next, v_current, 0) - COALESCE(v_current, 0), 0)
  );
EXCEPTION WHEN OTHERS THEN
  RAISE LOG 'weekly leaderboard query failed: SQLSTATE %, error %', SQLSTATE, SQLERRM;
  RAISE;
END;
$$;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260922120001_create_survey_rewards.sql
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.survey_rewards (
  id uuid DEFAULT gen_random_uuid() PRIMARY KEY,
  telegram_id bigint NOT NULL,
  provider text NOT NULL DEFAULT 'cpx_research',
  transaction_id text NOT NULL,
  survey_id text,
  usd_reward numeric(10, 4) NOT NULL DEFAULT 0,
  fcx_reward numeric(20, 4) NOT NULL DEFAULT 0,
  status text NOT NULL DEFAULT 'completed'
    CHECK (status IN ('completed', 'reversed', 'pending')),
  completed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (provider, transaction_id)
);

CREATE INDEX IF NOT EXISTS idx_survey_rewards_telegram_id
  ON public.survey_rewards (telegram_id);
CREATE INDEX IF NOT EXISTS idx_survey_rewards_created_at
  ON public.survey_rewards (created_at DESC);

ALTER TABLE public.survey_rewards ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Users can view own survey rewards"
  ON public.survey_rewards FOR SELECT
  USING (
    telegram_id = (
      SELECT telegram_id FROM public.profiles WHERE id = auth.uid()
    )
  );

-- -----------------------------------------------------------------------------
-- 20260922130000_cpx_api_surveys.sql
-- -----------------------------------------------------------------------------
-- CPX Research API integration additions. Existing survey rewards are preserved.

ALTER TABLE public.platform_settings
  ADD COLUMN IF NOT EXISTS cpx_enabled boolean NOT NULL DEFAULT true,
  ADD COLUMN IF NOT EXISTS cpx_reward_share numeric(6,5) NOT NULL DEFAULT 0.60000,
  ADD COLUMN IF NOT EXISTS cpx_min_reward numeric(20,4) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS cpx_max_reward numeric(20,4) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS cpx_daily_reward_limit numeric(20,4) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS cpx_cache_seconds integer NOT NULL DEFAULT 120;

ALTER TABLE public.survey_rewards
  ADD COLUMN IF NOT EXISTS user_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS ext_user_id text,
  ADD COLUMN IF NOT EXISTS publisher_payout_usd numeric(20,8),
  ADD COLUMN IF NOT EXISTS reward_share numeric(6,5),
  ADD COLUMN IF NOT EXISTS fcx_value_at_time numeric(20,8),
  ADD COLUMN IF NOT EXISTS conversion_config_version text,
  ADD COLUMN IF NOT EXISTS provider_metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  ADD COLUMN IF NOT EXISTS reversed_at timestamptz,
  ADD COLUMN IF NOT EXISTS updated_at timestamptz NOT NULL DEFAULT now();

UPDATE public.survey_rewards sr
SET user_id = p.id,
    ext_user_id = COALESCE(sr.ext_user_id, p.id::text),
    updated_at = COALESCE(sr.completed_at, sr.created_at, now())
FROM public.profiles p
WHERE sr.user_id IS NULL AND p.telegram_id = sr.telegram_id;

CREATE INDEX IF NOT EXISTS survey_rewards_user_idx ON public.survey_rewards(user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS survey_rewards_ext_user_idx ON public.survey_rewards(ext_user_id);

CREATE TABLE IF NOT EXISTS public.cpx_survey_cache (
  user_id uuid PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  ext_user_id text NOT NULL,
  surveys jsonb NOT NULL DEFAULT '[]'::jsonb,
  fetched_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.cpx_survey_cache ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.cpx_survey_cache FROM anon, authenticated;

DROP VIEW IF EXISTS public.public_settings_view;
CREATE VIEW public.public_settings_view AS
SELECT exchange_rate_fcx_usd, mining_duration_hours, base_mining_reward, ad_boost_multiplier,
  daily_bonus_base, daily_bonus_max, referral_reward_referrer, referral_reward_referred,
  min_withdrawal_fcx, min_swap_fcx, max_daily_swap_fcx, swap_fee_percent,
  withdrawal_fee_percent, max_mining_level, adsgram_enabled, monetag_enabled,
  adsgram_block_id, monetag_zone_id, monetag_sdk_url, max_ads_per_session,
  nowpayments_enabled, min_deposit_usd, platform_fee_percent, maintenance_mode,
  advertising_enabled, signup_bonus, referral_enabled, referral_reward_type,
  referral_reward_amount, referral_qualification_requirement, referral_max_reward,
  referral_multi_level_enabled, referral_level_2_reward, rewarded_popup_enabled,
  rewarded_popup_global_cooldown_seconds, rewarded_popup_individual_cooldown_seconds,
  rewarded_popup_default_reward, rewarded_popup_max_ads, weekly_leaderboard_enabled,
  weekly_leaderboard_reward_pool, weekly_leaderboard_first_reward,
  weekly_leaderboard_second_reward, weekly_leaderboard_third_reward,
  weekly_leaderboard_4_10_reward, weekly_leaderboard_participation_reward,
  cpx_enabled, cpx_reward_share, cpx_min_reward, cpx_max_reward,
  cpx_daily_reward_limit, cpx_cache_seconds
FROM public.platform_settings WHERE id = 1;
ALTER VIEW public.public_settings_view OWNER TO postgres;
GRANT SELECT ON public.public_settings_view TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.settle_cpx_reward(
  p_transaction_id text, p_ext_user_id text, p_survey_id text,
  p_publisher_payout_usd numeric, p_reward_share numeric, p_fcx_value numeric,
  p_status text, p_provider_metadata jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_reward public.survey_rewards%ROWTYPE;
  v_profile public.profiles%ROWTYPE;
  v_amount numeric(20,4);
  v_new_earned numeric(20,4);
  v_new_wallet numeric(20,4);
  v_limit numeric(20,4);
  v_min numeric(20,4);
  v_max numeric(20,4);
  v_today numeric(20,4);
BEGIN
  IF p_transaction_id IS NULL OR length(trim(p_transaction_id)) = 0 OR length(p_transaction_id) > 256 THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid transaction id');
  END IF;
  IF p_status NOT IN ('complete', 'reversal') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unsupported CPX status');
  END IF;
  SELECT * INTO v_reward FROM public.survey_rewards
  WHERE provider = 'cpx_research' AND transaction_id = p_transaction_id FOR UPDATE;

  IF p_status = 'reversal' THEN
    IF NOT FOUND OR v_reward.status = 'reversed' THEN
      RETURN jsonb_build_object('success', true, 'duplicate', true);
    END IF;
    SELECT * INTO v_profile FROM public.profiles WHERE id = v_reward.user_id FOR UPDATE;
    IF NOT FOUND THEN RETURN jsonb_build_object('success', false, 'error', 'User not found'); END IF;
    v_amount := -COALESCE(v_reward.fcx_reward, 0);
    v_new_earned := COALESCE(v_profile.earned_balance, 0) + v_amount;
    v_new_wallet := COALESCE(v_profile.wallet_balance, 0) + v_amount;
    UPDATE public.profiles SET earned_balance = v_new_earned, wallet_balance = v_new_wallet, updated_at = now() WHERE id = v_profile.id;
    UPDATE public.survey_rewards SET status = 'reversed', reversed_at = now(), updated_at = now(), provider_metadata = COALESCE(provider_metadata, '{}'::jsonb) || COALESCE(p_provider_metadata, '{}'::jsonb) WHERE id = v_reward.id;
    INSERT INTO public.transactions(user_id, type, amount, balance_after, description, reference_id, metadata, ledger_status, balance_type, reversed_transaction_id)
    SELECT v_profile.id, 'adjustment', v_amount, v_new_wallet, 'CPX survey reward reversed', p_transaction_id, jsonb_build_object('provider', 'cpx_research', 'balance_type', 'earned', 'reversal_of', v_reward.id), 'confirmed', 'earned', t.id
    FROM public.transactions t WHERE t.reference_id = p_transaction_id AND t.amount > 0 AND t.type = 'task' ORDER BY t.created_at LIMIT 1;
    RETURN jsonb_build_object('success', true, 'reversed', true, 'amount', v_amount);
  END IF;

  IF FOUND THEN RETURN jsonb_build_object('success', true, 'duplicate', true); END IF;
  IF p_publisher_payout_usd IS NULL OR p_publisher_payout_usd <= 0 OR p_reward_share IS NULL OR p_reward_share < 0 OR p_fcx_value IS NULL OR p_fcx_value <= 0 THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid reward conversion');
  END IF;
  SELECT * INTO v_profile FROM public.profiles WHERE id = p_ext_user_id::uuid FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success', false, 'error', 'User not found'); END IF;
  v_amount := floor((p_publisher_payout_usd * p_reward_share) / p_fcx_value * 10000) / 10000;
  IF v_amount <= 0 THEN RETURN jsonb_build_object('success', false, 'error', 'Reward below minimum'); END IF;
  SELECT cpx_daily_reward_limit, cpx_min_reward, cpx_max_reward INTO v_limit, v_min, v_max FROM public.platform_settings WHERE id = 1;
  IF COALESCE(v_min, 0) > 0 AND v_amount < v_min THEN RETURN jsonb_build_object('success', false, 'error', 'Reward below minimum'); END IF;
  IF COALESCE(v_max, 0) > 0 AND v_amount > v_max THEN RETURN jsonb_build_object('success', false, 'error', 'Reward above maximum'); END IF;
  SELECT COALESCE(sum(fcx_reward), 0) INTO v_today FROM public.survey_rewards WHERE user_id = v_profile.id AND status = 'completed' AND created_at >= date_trunc('day', now());
  IF COALESCE(v_limit, 0) > 0 AND v_today + v_amount > v_limit THEN RETURN jsonb_build_object('success', false, 'error', 'Daily survey reward limit reached'); END IF;
  v_new_earned := COALESCE(v_profile.earned_balance, 0) + v_amount;
  v_new_wallet := COALESCE(v_profile.wallet_balance, 0) + v_amount;
  INSERT INTO public.survey_rewards(telegram_id, user_id, ext_user_id, provider, transaction_id, survey_id, usd_reward, publisher_payout_usd, reward_share, fcx_value_at_time, fcx_reward, status, completed_at, provider_metadata)
  VALUES (v_profile.telegram_id, v_profile.id, p_ext_user_id, 'cpx_research', p_transaction_id, NULLIF(p_survey_id, ''), p_publisher_payout_usd, p_publisher_payout_usd, p_reward_share, p_fcx_value, v_amount, 'completed', now(), COALESCE(p_provider_metadata, '{}'::jsonb));
  UPDATE public.profiles SET earned_balance = v_new_earned, wallet_balance = v_new_wallet, total_earned = COALESCE(total_earned, 0) + v_amount, updated_at = now() WHERE id = v_profile.id;
  INSERT INTO public.transactions(user_id, type, amount, balance_after, description, reference_id, metadata, ledger_status, balance_type)
  VALUES (v_profile.id, 'task', v_amount, v_new_wallet, 'Survey completed via CPX Research', p_transaction_id, jsonb_build_object('provider', 'cpx_research', 'survey_id', p_survey_id, 'publisher_payout_usd', p_publisher_payout_usd, 'reward_share', p_reward_share, 'fcx_value_at_time', p_fcx_value, 'balance_type', 'earned'), 'confirmed', 'earned');
  RETURN jsonb_build_object('success', true, 'rewarded', true, 'fcx_reward', v_amount);
EXCEPTION WHEN unique_violation THEN
  RETURN jsonb_build_object('success', true, 'duplicate', true);
WHEN invalid_text_representation THEN
  RETURN jsonb_build_object('success', false, 'error', 'Invalid user id');
END;
$$;
REVOKE ALL ON FUNCTION public.settle_cpx_reward(text,text,text,numeric,numeric,numeric,text,jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.settle_cpx_reward(text,text,text,numeric,numeric,numeric,text,jsonb) TO service_role;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260925100000_allow_mining_boost_sessions_crossing_midnight.sql
-- -----------------------------------------------------------------------------
-- A mining session may start before midnight and finish its configured boosts
-- after midnight. Treat that as today's completed session.

CREATE OR REPLACE FUNCTION public.get_mining_boost_status(p_user_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
DECLARE
  v_max_ads integer;
  v_session public.mining_sessions%ROWTYPE;
  v_last_boost_at timestamptz;
  v_started_today boolean := false;
  v_boosted_today boolean := false;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> p_user_id THEN
    RETURN jsonb_build_object('completed', false, 'error', 'Unauthorized request');
  END IF;

  SELECT COALESCE(max_ads_per_session, 0)
  INTO v_max_ads
  FROM public.platform_settings
  WHERE id = 1;

  SELECT *
  INTO v_session
  FROM public.mining_sessions
  WHERE user_id = p_user_id
  ORDER BY started_at DESC
  LIMIT 1;

  IF FOUND THEN
    v_started_today := v_session.started_at >= date_trunc('day', now());

    SELECT max(verified_at)
    INTO v_last_boost_at
    FROM public.ad_views
    WHERE mining_session_id = v_session.id
      AND rewarded = true;

    v_boosted_today := v_last_boost_at >= date_trunc('day', now());
  END IF;

  RETURN jsonb_build_object(
    'completed', COALESCE(v_max_ads, 0) = 0 OR (
      COALESCE(v_session.ads_watched, 0) >= COALESCE(v_max_ads, 0)
      AND (v_started_today OR v_boosted_today)
    ),
    'requiredAds', COALESCE(v_max_ads, 0),
    'completedAds', COALESCE(v_session.ads_watched, 0),
    'sessionId', v_session.id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_mining_boost_status(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_mining_boost_status(uuid) TO authenticated;
NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260927000000_telegram_mini_app_url_setting.sql
-- -----------------------------------------------------------------------------
ALTER TABLE public.platform_settings
  ADD COLUMN IF NOT EXISTS telegram_mini_app_url text NOT NULL DEFAULT 'https://faucet-x-rewards-nine.vercel.app/';

-- -----------------------------------------------------------------------------
-- 20260928100000_admin_user_activity_history.sql
-- -----------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_transactions_user_created_id_desc
  ON public.transactions (user_id, created_at DESC, id DESC);

CREATE OR REPLACE FUNCTION public.get_admin_user_activity(
  p_admin_id uuid,
  p_user_id uuid,
  p_page integer DEFAULT 1,
  p_limit integer DEFAULT 50,
  p_activity_type text DEFAULT 'all',
  p_balance_type text DEFAULT 'all',
  p_status text DEFAULT 'all',
  p_since timestamptz DEFAULT NULL,
  p_until timestamptz DEFAULT NULL,
  p_search text DEFAULT NULL,
  p_amount_sort text DEFAULT 'newest'
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role text;
  v_page integer := greatest(coalesce(p_page, 1), 1);
  v_limit integer := least(greatest(coalesce(p_limit, 50), 1), 50);
  v_activity text := lower(coalesce(p_activity_type, 'all'));
  v_balance text := lower(coalesce(p_balance_type, 'all'));
  v_status text := lower(coalesce(p_status, 'all'));
  v_amount_sort text := lower(coalesce(p_amount_sort, 'newest'));
  v_search text := left(trim(coalesce(p_search, '')), 100);
  v_total bigint;
  v_rows jsonb;
  v_summary jsonb;
BEGIN
  SELECT role INTO v_role
  FROM public.admin_users
  WHERE user_id = p_admin_id;

  IF v_role IS NULL OR v_role NOT IN ('admin', 'super_admin', 'moderator', 'finance') THEN
    RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = p_user_id) THEN
    RAISE EXCEPTION 'User not found' USING ERRCODE = 'P0002';
  END IF;
  IF v_balance NOT IN ('all', 'earned', 'promotional') THEN
    RAISE EXCEPTION 'Invalid balance filter' USING ERRCODE = '22023';
  END IF;
  IF v_activity NOT IN ('all', 'earnings', 'mining', 'ads', 'tasks', 'surveys', 'offerwalls', 'shortlinks', 'daily_rewards', 'streaks', 'referrals', 'faucetx_pay', 'leaderboard', 'withdrawals') THEN
    RAISE EXCEPTION 'Invalid activity filter' USING ERRCODE = '22023';
  END IF;
  IF v_status NOT IN ('all', 'completed', 'pending', 'failed', 'rejected', 'reversed', 'cancelled') THEN
    RAISE EXCEPTION 'Invalid status filter' USING ERRCODE = '22023';
  END IF;
  IF v_amount_sort NOT IN ('newest', 'highest', 'lowest') THEN
    RAISE EXCEPTION 'Invalid amount sort' USING ERRCODE = '22023';
  END IF;

  SELECT count(*) INTO v_total
  FROM public.transactions t
  WHERE t.user_id = p_user_id
    AND (v_balance = 'all' OR t.balance_type = v_balance)
    AND (p_since IS NULL OR t.created_at >= p_since)
    AND (p_until IS NULL OR t.created_at < p_until)
    AND (
      v_activity = 'all'
      OR (v_activity = 'earnings' AND (t.type IN ('mining', 'ad', 'rewarded_popup', 'task', 'bonus', 'referral', 'leaderboard_reward') OR t.reversed_transaction_id IS NOT NULL OR t.metadata->>'reversal_of' IS NOT NULL))
      OR (v_activity = 'mining' AND t.type = 'mining')
      OR (v_activity = 'ads' AND t.type IN ('ad', 'rewarded_popup'))
      OR (v_activity = 'tasks' AND t.type = 'task' AND lower(coalesce(t.metadata->>'provider', '')) NOT LIKE '%cpx%')
      OR (v_activity = 'surveys' AND t.type = 'task' AND lower(coalesce(t.metadata->>'provider', '')) LIKE '%cpx%')
      OR (v_activity = 'offerwalls' AND lower(coalesce(t.metadata->>'provider', '')) LIKE '%offer%')
      OR (v_activity = 'shortlinks' AND lower(coalesce(t.metadata->>'provider', '')) LIKE '%short%')
      OR (v_activity IN ('daily_rewards', 'streaks') AND t.type = 'bonus')
      OR (v_activity = 'referrals' AND t.type = 'referral')
      OR (v_activity = 'leaderboard' AND t.type = 'leaderboard_reward')
      OR (v_activity = 'withdrawals' AND t.type = 'withdrawal')
    )
    AND (
      v_status = 'all'
      OR (v_status = 'completed' AND t.ledger_status = 'confirmed')
      OR (v_status = 'pending' AND t.ledger_status = 'pending')
      OR (v_status IN ('failed', 'rejected') AND t.ledger_status = 'rejected')
      OR (v_status = 'reversed' AND (t.ledger_status = 'reversed' OR EXISTS (
        SELECT 1 FROM public.transactions r
        WHERE r.reversed_transaction_id = t.id OR r.metadata->>'reversal_of' = t.id::text
      )))
      OR (v_status = 'cancelled' AND lower(coalesce(t.metadata->>'status', '')) = 'cancelled')
    )
    AND (
      v_search = ''
      OR position(lower(v_search) IN lower(coalesce(t.description, ''))) > 0
      OR position(lower(v_search) IN t.id::text) > 0
      OR position(lower(v_search) IN coalesce(t.reference_id::text, '')) > 0
      OR position(lower(v_search) IN lower(coalesce(t.metadata::text, ''))) > 0
    );

  SELECT coalesce(jsonb_agg(page_row ORDER BY
    CASE WHEN v_amount_sort = 'highest' THEN amount END DESC,
    CASE WHEN v_amount_sort = 'lowest' THEN amount END ASC,
    created_at DESC, id DESC
  ), '[]'::jsonb)
  INTO v_rows
  FROM (
    SELECT
      safe_tx || jsonb_build_object(
        'reversals', coalesce((
          SELECT jsonb_agg(jsonb_build_object(
            'id', r.id,
            'amount', r.amount,
            'description', r.description,
            'ledger_status', r.ledger_status,
            'created_at', r.created_at,
            'reference_id', r.reference_id
          ) ORDER BY r.created_at ASC)
          FROM public.transactions r
          WHERE r.reversed_transaction_id = t.id OR r.metadata->>'reversal_of' = t.id::text
        ), '[]'::jsonb),
        'related_original', CASE WHEN t.reversed_transaction_id IS NOT NULL OR t.metadata->>'reversal_of' IS NOT NULL THEN (
          SELECT jsonb_build_object('id', original.id, 'amount', original.amount, 'description', original.description, 'ledger_status', original.ledger_status, 'created_at', original.created_at, 'reference_id', original.reference_id)
          FROM public.transactions original
          WHERE original.id = coalesce(t.reversed_transaction_id, nullif(t.metadata->>'reversal_of', '')::uuid)
          LIMIT 1
        ) ELSE NULL END
      ) AS page_row,
      t.created_at,
      t.id,
      t.amount
    FROM (
      SELECT
        tx.*,
        (to_jsonb(tx) - 'metadata') || jsonb_build_object(
          'metadata', coalesce(tx.metadata, '{}'::jsonb) - ARRAY[
            'token', 'secret', 'api_key', 'authorization', 'password',
            'adsgram_token', 'monetag_token', 'proof_url', 'init_data',
            'access_token', 'refresh_token', 'webhook_secret'
          ]::text[]
        ) AS safe_tx
      FROM public.transactions tx
      WHERE tx.user_id = p_user_id
        AND (v_balance = 'all' OR tx.balance_type = v_balance)
        AND (p_since IS NULL OR tx.created_at >= p_since)
        AND (p_until IS NULL OR tx.created_at < p_until)
        AND (
          v_activity = 'all'
          OR (v_activity = 'earnings' AND (tx.type IN ('mining', 'ad', 'rewarded_popup', 'task', 'bonus', 'referral', 'leaderboard_reward') OR tx.reversed_transaction_id IS NOT NULL OR tx.metadata->>'reversal_of' IS NOT NULL))
          OR (v_activity = 'mining' AND tx.type = 'mining')
          OR (v_activity = 'ads' AND tx.type IN ('ad', 'rewarded_popup'))
          OR (v_activity = 'tasks' AND tx.type = 'task' AND lower(coalesce(tx.metadata->>'provider', '')) NOT LIKE '%cpx%')
          OR (v_activity = 'surveys' AND tx.type = 'task' AND lower(coalesce(tx.metadata->>'provider', '')) LIKE '%cpx%')
          OR (v_activity = 'offerwalls' AND lower(coalesce(tx.metadata->>'provider', '')) LIKE '%offer%')
          OR (v_activity = 'shortlinks' AND lower(coalesce(tx.metadata->>'provider', '')) LIKE '%short%')
          OR (v_activity IN ('daily_rewards', 'streaks') AND tx.type = 'bonus')
          OR (v_activity = 'referrals' AND tx.type = 'referral')
          OR (v_activity = 'leaderboard' AND tx.type = 'leaderboard_reward')
          OR (v_activity = 'withdrawals' AND tx.type = 'withdrawal')
        )
        AND (
          v_status = 'all'
          OR (v_status = 'completed' AND tx.ledger_status = 'confirmed')
          OR (v_status = 'pending' AND tx.ledger_status = 'pending')
          OR (v_status IN ('failed', 'rejected') AND tx.ledger_status = 'rejected')
          OR (v_status = 'reversed' AND (tx.ledger_status = 'reversed' OR EXISTS (
            SELECT 1 FROM public.transactions r
            WHERE r.reversed_transaction_id = tx.id OR r.metadata->>'reversal_of' = tx.id::text
          )))
          OR (v_status = 'cancelled' AND lower(coalesce(tx.metadata->>'status', '')) = 'cancelled')
        )
        AND (
          v_search = ''
          OR position(lower(v_search) IN lower(coalesce(tx.description, ''))) > 0
          OR position(lower(v_search) IN tx.id::text) > 0
          OR position(lower(v_search) IN coalesce(tx.reference_id::text, '')) > 0
          OR position(lower(v_search) IN lower(coalesce(tx.metadata::text, ''))) > 0
        )
      ORDER BY
        CASE WHEN v_amount_sort = 'highest' THEN tx.amount END DESC,
        CASE WHEN v_amount_sort = 'lowest' THEN tx.amount END ASC,
        tx.created_at DESC,
        tx.id DESC
      LIMIT v_limit OFFSET (v_page - 1) * v_limit
    ) t
    CROSS JOIN LATERAL (SELECT t.safe_tx) sanitized
  ) rows_page;

  SELECT jsonb_build_object(
    'earned_balance', coalesce(p.earned_balance, 0),
    'promotional_balance', coalesce(p.promotional_balance, 0),
    'total_balance', coalesce(p.wallet_balance, 0),
    'lifetime_earned', coalesce((
      SELECT sum(t.amount)
      FROM public.transactions t
      WHERE t.user_id = p_user_id
        AND t.type IN ('mining', 'ad', 'rewarded_popup', 'task', 'referral', 'bonus', 'leaderboard_reward')
        AND t.amount > 0
        AND t.balance_type = 'earned'
        AND t.ledger_status = 'confirmed'
        AND coalesce(t.metadata->>'balance_type', 'earned') = 'earned'
        AND NOT EXISTS (
          SELECT 1 FROM public.transactions r
          WHERE r.reversed_transaction_id = t.id OR r.metadata->>'reversal_of' = t.id::text
        )
    ), 0),
    'this_week', coalesce((
      SELECT sum(t.amount) FROM public.transactions t
      WHERE t.user_id = p_user_id AND t.type IN ('mining', 'ad', 'rewarded_popup', 'task', 'referral', 'bonus', 'leaderboard_reward')
        AND t.amount > 0 AND t.balance_type = 'earned' AND t.ledger_status = 'confirmed'
        AND t.created_at >= (date_trunc('week', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC')
        AND NOT EXISTS (SELECT 1 FROM public.transactions r WHERE r.reversed_transaction_id = t.id OR r.metadata->>'reversal_of' = t.id::text)
    ), 0),
    'this_month', coalesce((
      SELECT sum(t.amount) FROM public.transactions t
      WHERE t.user_id = p_user_id AND t.type IN ('mining', 'ad', 'rewarded_popup', 'task', 'referral', 'bonus', 'leaderboard_reward')
        AND t.amount > 0 AND t.balance_type = 'earned' AND t.ledger_status = 'confirmed'
        AND t.created_at >= (date_trunc('month', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC')
        AND NOT EXISTS (SELECT 1 FROM public.transactions r WHERE r.reversed_transaction_id = t.id OR r.metadata->>'reversal_of' = t.id::text)
    ), 0),
    'today', coalesce((
      SELECT sum(t.amount) FROM public.transactions t
      WHERE t.user_id = p_user_id AND t.type IN ('mining', 'ad', 'rewarded_popup', 'task', 'referral', 'bonus', 'leaderboard_reward')
        AND t.amount > 0 AND t.balance_type = 'earned' AND t.ledger_status = 'confirmed'
        AND t.created_at >= (date_trunc('day', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC')
        AND NOT EXISTS (SELECT 1 FROM public.transactions r WHERE r.reversed_transaction_id = t.id OR r.metadata->>'reversal_of' = t.id::text)
    ), 0),
    'last_earning_at', (SELECT max(t.created_at) FROM public.transactions t WHERE t.user_id = p_user_id AND t.amount > 0 AND t.balance_type = 'earned' AND t.ledger_status = 'confirmed' AND t.type IN ('mining', 'ad', 'rewarded_popup', 'task', 'referral', 'bonus', 'leaderboard_reward')),
    'lifetime_withdrawn_fcx', coalesce((SELECT sum(w.amount_fcx) FROM public.withdrawal_requests w WHERE w.user_id = p_user_id AND w.status IN ('paid', 'approved')), 0),
    'lifetime_received', coalesce((SELECT sum(x.amount) FROM public.fcx_transactions x WHERE x.user_id = p_user_id AND x.type = 'transfer_in' AND x.status = 'completed' AND x.amount > 0), 0),
    'lifetime_sent', coalesce((SELECT -sum(x.amount) FROM public.fcx_transactions x WHERE x.user_id = p_user_id AND x.type = 'transfer_out' AND x.status = 'completed' AND x.amount < 0), 0),
    'last_withdrawal_at', greatest(
      (SELECT max(w.created_at) FROM public.withdrawal_requests w WHERE w.user_id = p_user_id),
      (SELECT max(w.created_at) FROM public.crypto_withdrawal_requests w WHERE w.user_id = p_user_id)
    ),
    'referrals', jsonb_build_object(
      'active', (SELECT count(*) FROM public.referral_relationships r WHERE r.referrer_user_id = p_user_id AND r.status = 'ACTIVE'),
      'pending', (SELECT count(*) FROM public.referral_relationships r WHERE r.referrer_user_id = p_user_id AND r.status = 'PENDING'),
      'revoked', (SELECT count(*) FROM public.referral_relationships r WHERE r.referrer_user_id = p_user_id AND r.status = 'REVOKED')
    ),
    'activity_counts', jsonb_build_object(
      'transactions', (SELECT count(*) FROM public.transactions t WHERE t.user_id = p_user_id),
      'mining_sessions', (SELECT count(*) FROM public.mining_sessions m WHERE m.user_id = p_user_id),
      'ads', (SELECT count(*) FROM public.ad_views a WHERE a.user_id = p_user_id),
      'tasks', (SELECT count(*) FROM public.task_completions c WHERE c.user_id = p_user_id),
      'surveys', (SELECT count(*) FROM public.transactions t WHERE t.user_id = p_user_id AND t.type = 'task' AND lower(coalesce(t.metadata->>'provider', '')) LIKE '%cpx%'),
      'daily_rewards', (SELECT count(*) FROM public.daily_bonuses b WHERE b.user_id = p_user_id),
      'referrals', (SELECT count(*) FROM public.referral_relationships r WHERE r.referrer_user_id = p_user_id),
      'withdrawals', (SELECT count(*) FROM public.withdrawal_requests w WHERE w.user_id = p_user_id) + (SELECT count(*) FROM public.crypto_withdrawal_requests w WHERE w.user_id = p_user_id),
      'account_activity', (SELECT count(*) FROM public.account_risk_contexts c WHERE c.user_id = p_user_id),
      'leaderboard', (SELECT count(*) FROM public.transactions t WHERE t.user_id = p_user_id AND t.type = 'leaderboard_reward'),
      'streaks', (SELECT count(*) FROM public.daily_bonuses b WHERE b.user_id = p_user_id),
      'faucetx_pay', (SELECT count(*) FROM public.fcx_transactions x WHERE x.user_id = p_user_id AND x.type IN ('transfer_in', 'transfer_out'))
    ),
    'source_breakdown', coalesce((
      SELECT jsonb_object_agg(source, jsonb_build_object('events', event_count, 'earned', amount))
      FROM (
        SELECT CASE
          WHEN t.type = 'mining' THEN 'mining'
          WHEN t.type IN ('ad', 'rewarded_popup') THEN 'ads'
          WHEN t.type = 'task' AND lower(coalesce(t.metadata->>'provider', '')) LIKE '%cpx%' THEN 'surveys'
          WHEN t.type = 'task' AND lower(coalesce(t.metadata->>'provider', '')) LIKE '%offer%' THEN 'offerwalls'
          WHEN t.type = 'task' AND lower(coalesce(t.metadata->>'provider', '')) LIKE '%short%' THEN 'shortlinks'
          WHEN t.type = 'task' THEN 'tasks'
          WHEN t.type = 'bonus' THEN 'daily_rewards'
          WHEN t.type = 'referral' THEN 'referrals'
          WHEN t.type = 'leaderboard_reward' THEN 'leaderboard'
          ELSE 'other'
        END AS source,
        count(*) AS event_count,
        sum(t.amount) AS amount
        FROM public.transactions t
        WHERE t.user_id = p_user_id
          AND t.type IN ('mining', 'ad', 'rewarded_popup', 'task', 'referral', 'bonus', 'leaderboard_reward')
          AND t.amount > 0 AND t.ledger_status = 'confirmed'
          AND coalesce(t.metadata->>'reversed', 'false') <> 'true'
          AND NOT EXISTS (SELECT 1 FROM public.transactions r WHERE r.reversed_transaction_id = t.id OR r.metadata->>'reversal_of' = t.id::text)
        GROUP BY source
      ) breakdown
    ), '{}'::jsonb),
    'last_active_at', p.last_active_at,
    'last_activity_at', greatest(
      (SELECT max(t.created_at) FROM public.transactions t WHERE t.user_id = p_user_id),
      (SELECT max(x.created_at) FROM public.fcx_transactions x WHERE x.user_id = p_user_id),
      (SELECT max(c.created_at) FROM public.account_risk_contexts c WHERE c.user_id = p_user_id)
    ),
    'last_login_at', (SELECT max(c.created_at) FROM public.account_risk_contexts c WHERE c.user_id = p_user_id AND c.event_type = 'auth'),
    'created_at', p.created_at
  ) INTO v_summary
  FROM public.profiles p
  WHERE p.id = p_user_id;

  RETURN jsonb_build_object(
    'page', v_page,
    'limit', v_limit,
    'total', v_total,
    'pages', ceil(v_total::numeric / v_limit)::integer,
    'rows', v_rows,
    'summary', v_summary
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_admin_user_activity(uuid, uuid, integer, integer, text, text, text, timestamptz, timestamptz, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_admin_user_activity(uuid, uuid, integer, integer, text, text, text, timestamptz, timestamptz, text, text) TO service_role;

-- -----------------------------------------------------------------------------
-- 20260928110000_fix_admin_user_activity_safe_tx_ambiguity.sql
-- -----------------------------------------------------------------------------
DO $$
DECLARE
  v_function_definition text;
  v_ambiguous_expression constant text := ' safe_tx || jsonb_build_object(';
BEGIN
  SELECT pg_get_functiondef(
    'public.get_admin_user_activity(uuid, uuid, integer, integer, text, text, text, timestamptz, timestamptz, text, text)'::regprocedure
  )
  INTO v_function_definition;

  IF position(v_ambiguous_expression IN v_function_definition) = 0 THEN
    IF position(' t.safe_tx || jsonb_build_object(' IN v_function_definition) > 0 THEN
      RETURN;
    END IF;
    RAISE EXCEPTION 'Expected safe_tx expression was not found in get_admin_user_activity';
  END IF;

  v_function_definition := replace(
    v_function_definition,
    v_ambiguous_expression,
    ' t.safe_tx || jsonb_build_object('
  );
  EXECUTE v_function_definition;
END;
$$;

-- -----------------------------------------------------------------------------
-- 20260928120000_lock_down_balance_writes.sql
-- -----------------------------------------------------------------------------
REVOKE INSERT, UPDATE ON TABLE public.profiles FROM PUBLIC, anon, authenticated;
GRANT UPDATE (faucetx_handle) ON TABLE public.profiles TO authenticated;

DROP POLICY IF EXISTS "insert_own_profile" ON public.profiles;

REVOKE INSERT, UPDATE ON TABLE public.mining_sessions FROM PUBLIC, anon, authenticated;
DROP POLICY IF EXISTS "insert_own_mining" ON public.mining_sessions;
DROP POLICY IF EXISTS "update_own_mining" ON public.mining_sessions;

CREATE OR REPLACE FUNCTION public.start_mining()
RETURNS public.mining_sessions
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_profile public.profiles%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_session public.mining_sessions%ROWTYPE;
  v_started_at timestamptz := now();
  v_base_reward numeric(20, 4);
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  SELECT * INTO v_profile
  FROM public.profiles
  WHERE id = v_user_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Profile not found';
  END IF;

  SELECT * INTO v_settings
  FROM public.platform_settings
  WHERE id = 1;
  IF NOT FOUND OR v_settings.mining_duration_hours <= 0 OR v_settings.base_mining_reward <= 0 THEN
    RAISE EXCEPTION 'Mining is not configured';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.mining_sessions
    WHERE user_id = v_user_id
      AND status IN ('active', 'completed')
      AND claimed_at IS NULL
  ) THEN
    RAISE EXCEPTION 'An unclaimed mining session already exists';
  END IF;

  v_base_reward := v_settings.base_mining_reward * coalesce(v_profile.mining_power, 1);
  IF v_base_reward <= 0 THEN
    RAISE EXCEPTION 'Invalid mining reward';
  END IF;

  INSERT INTO public.mining_sessions (
    user_id, started_at, ends_at, base_reward, boost_multiplier, total_reward,
    ads_watched, status
  ) VALUES (
    v_user_id,
    v_started_at,
    v_started_at + make_interval(secs => v_settings.mining_duration_hours * 3600),
    v_base_reward,
    1,
    v_base_reward,
    0,
    'active'
  )
  RETURNING * INTO v_session;

  RETURN v_session;
END;
$$;

CREATE OR REPLACE FUNCTION public.claim_mining(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_session public.mining_sessions%ROWTYPE;
  v_profile public.profiles%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_reward numeric(20, 4);
  v_max_base_reward numeric(20, 4);
  v_max_reward numeric(20, 4);
  v_new_balance numeric(20, 4);
BEGIN
  IF v_user_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;

  SELECT * INTO v_session
  FROM public.mining_sessions
  WHERE id = p_session_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Session not found');
  END IF;
  IF v_session.user_id <> v_user_id THEN
    RETURN jsonb_build_object('success', false, 'error', 'Not your session');
  END IF;
  IF v_session.status = 'claimed' OR v_session.claimed_at IS NOT NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Already claimed');
  END IF;
  IF v_session.status NOT IN ('active', 'completed') OR now() < v_session.ends_at THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining not finished');
  END IF;

  SELECT * INTO v_profile
  FROM public.profiles
  WHERE id = v_user_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Profile not found');
  END IF;

  SELECT * INTO v_settings
  FROM public.platform_settings
  WHERE id = 1;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining is not configured');
  END IF;

  v_max_base_reward := v_settings.base_mining_reward * coalesce(v_profile.mining_power, 1);
  v_max_reward := v_max_base_reward * (
    1 + coalesce(v_settings.max_ads_per_session, 0) * coalesce(v_settings.ad_boost_multiplier, 0)
  );
  v_reward := v_session.total_reward;

  IF v_session.base_reward <= 0
     OR v_session.base_reward > v_max_base_reward
     OR v_session.boost_multiplier < 1
     OR v_session.ads_watched < 0
     OR v_session.ads_watched > coalesce(v_settings.max_ads_per_session, 0)
    OR abs(v_session.total_reward - v_session.base_reward * v_session.boost_multiplier) > 0.0001
     OR v_reward <= 0
     OR v_reward > v_max_reward THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid mining reward');
  END IF;

  UPDATE public.mining_sessions
  SET status = 'claimed', claimed_at = now()
  WHERE id = p_session_id;

  UPDATE public.profiles
  SET earned_balance = coalesce(earned_balance, 0) + v_reward,
      total_earned = coalesce(total_earned, 0) + v_reward,
      total_mines = coalesce(total_mines, 0) + 1
  WHERE id = v_user_id
  RETURNING wallet_balance INTO v_new_balance;

  INSERT INTO public.transactions (
    user_id, type, amount, balance_after, balance_type, description, reference_id
  ) VALUES (
    v_user_id, 'mining', v_reward, v_new_balance, 'earned',
    'Mining reward claimed', p_session_id::text
  );

  RETURN jsonb_build_object('success', true, 'reward', v_reward, 'new_balance', v_new_balance);
END;
$$;

REVOKE ALL ON FUNCTION public.start_mining() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_mining() TO authenticated;
REVOKE ALL ON FUNCTION public.claim_mining(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.claim_mining(uuid) TO authenticated;

DO $$
BEGIN
  IF to_regprocedure('public.credit_fcx_balance(uuid,numeric,text,text,text,text,jsonb)') IS NOT NULL THEN
    EXECUTE 'REVOKE ALL ON FUNCTION public.credit_fcx_balance(uuid,numeric,text,text,text,text,jsonb) FROM PUBLIC, anon, authenticated';
    EXECUTE 'GRANT EXECUTE ON FUNCTION public.credit_fcx_balance(uuid,numeric,text,text,text,text,jsonb) TO service_role';
  END IF;
END;
$$;


-- -----------------------------------------------------------------------------
-- 20260928130000_lock_down_ad_view_writes.sql
-- -----------------------------------------------------------------------------
REVOKE INSERT, UPDATE ON TABLE public.ad_views FROM PUBLIC, anon, authenticated;
GRANT INSERT (user_id, mining_session_id, provider_order) ON TABLE public.ad_views TO authenticated;
DROP POLICY IF EXISTS "update_own_adviews" ON public.ad_views;

CREATE OR REPLACE FUNCTION public.enforce_ad_view_session_owner()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_session_user_id uuid;
BEGIN
  IF NEW.mining_session_id IS NULL THEN
    RAISE EXCEPTION 'A mining session is required';
  END IF;

  SELECT user_id INTO v_session_user_id
  FROM public.mining_sessions
  WHERE id = NEW.mining_session_id;

  IF v_session_user_id IS NULL OR v_session_user_id <> NEW.user_id THEN
    RAISE EXCEPTION 'Ad view must belong to the session owner';
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.enforce_ad_view_session_owner() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS ad_views_enforce_session_owner ON public.ad_views;
CREATE TRIGGER ad_views_enforce_session_owner
  BEFORE INSERT OR UPDATE OF user_id, mining_session_id ON public.ad_views
  FOR EACH ROW EXECUTE FUNCTION public.enforce_ad_view_session_owner();


-- -----------------------------------------------------------------------------
-- 20260928140000_lock_down_crypto_wallet_writes.sql
-- -----------------------------------------------------------------------------
REVOKE INSERT, UPDATE ON TABLE public.crypto_wallets FROM PUBLIC, anon, authenticated;


-- -----------------------------------------------------------------------------
-- 20260928150000_restrict_legacy_balance_rpcs.sql
-- -----------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.approve_swap(uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.approve_swap(uuid, uuid) TO service_role;

REVOKE ALL ON FUNCTION public.admin_update_profile(uuid, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_update_profile(uuid, jsonb) TO service_role;


-- -----------------------------------------------------------------------------
-- 20260928160000_safe_global_balance_reconciliation.sql
-- -----------------------------------------------------------------------------
-- Safe, service-role-only global reconciliation helpers.
-- These functions do not perform blind balance resets. They compute the exact
-- FCX delta and crypto wallet totals, and they only mutate the FCX profile
-- balance when an explicit apply flag is set by the service role.
-- Crypto wallet rows remain read-only in this migration because they represent
-- external wallet state and require a separate policy decision before any write.

CREATE OR REPLACE FUNCTION public.balance_reconciliation_report(p_user_id uuid DEFAULT NULL)
RETURNS TABLE (
  user_id uuid,
  profile_wallet_balance numeric,
  profile_earned_balance numeric,
  profile_promotional_balance numeric,
  ledger_confirmed_net numeric,
  wallet_delta numeric,
  crypto_wallet_total numeric,
  crypto_wallet_count integer,
  requires_review boolean
)
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
BEGIN
  RETURN QUERY
  WITH user_totals AS (
    SELECT
      p.id AS user_id,
      COALESCE(p.wallet_balance, 0) AS profile_wallet_balance,
      COALESCE(p.earned_balance, 0) AS profile_earned_balance,
      COALESCE(p.promotional_balance, 0) AS profile_promotional_balance,
      COALESCE(SUM(t.amount) FILTER (
        WHERE t.ledger_status = 'confirmed'
      ), 0) AS ledger_confirmed_net,
      COALESCE(SUM(cw.balance) FILTER (
        WHERE cw.currency IN ('USDT', 'USDC', 'TON')
      ), 0) AS crypto_wallet_total,
      COUNT(DISTINCT cw.id)::int AS crypto_wallet_count
    FROM public.profiles AS p
    LEFT JOIN public.transactions AS t
      ON t.user_id = p.id
     AND t.ledger_status = 'confirmed'
    LEFT JOIN public.crypto_wallets AS cw
      ON cw.user_id = p.id
    WHERE p_user_id IS NULL OR p.id = p_user_id
    GROUP BY
      p.id,
      p.wallet_balance,
      p.earned_balance,
      p.promotional_balance
  )
  SELECT
    user_id,
    profile_wallet_balance,
    profile_earned_balance,
    profile_promotional_balance,
    ledger_confirmed_net,
    profile_wallet_balance - ledger_confirmed_net AS wallet_delta,
    crypto_wallet_total,
    crypto_wallet_count,
    (ABS(profile_wallet_balance - ledger_confirmed_net) > 0.0001 OR crypto_wallet_count > 0) AS requires_review
  FROM user_totals
  ORDER BY ABS(profile_wallet_balance - ledger_confirmed_net) DESC, user_id;
END;
$$;

REVOKE ALL ON FUNCTION public.balance_reconciliation_report(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.balance_reconciliation_report(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.reconcile_global_balances(
  p_user_id uuid DEFAULT NULL,
  p_apply boolean DEFAULT false,
  p_reason text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role text;
  v_recon_count integer := 0;
  v_mismatch_count integer := 0;
  v_total_delta numeric := 0;
  v_updated_count integer := 0;
  v_crypto_total numeric := 0;
  v_crypto_rows integer := 0;
  v_reason text;
BEGIN
  v_role := current_setting('role', true);
  IF v_role IS NULL OR v_role <> 'service_role' THEN
    RAISE EXCEPTION 'This reconciliation endpoint is restricted to service_role';
  END IF;

  v_reason := trim(COALESCE(p_reason, ''));
  IF p_apply AND v_reason = '' THEN
    RAISE EXCEPTION 'A reason is required before applying any reconciliation update';
  END IF;

  WITH user_totals AS (
    SELECT
      p.id AS user_id,
      COALESCE(p.wallet_balance, 0) AS profile_wallet_balance,
      COALESCE(SUM(t.amount) FILTER (WHERE t.ledger_status = 'confirmed'), 0) AS ledger_confirmed_net,
      COALESCE(SUM(cw.balance) FILTER (WHERE cw.currency IN ('USDT', 'USDC', 'TON')), 0) AS crypto_wallet_total,
      COUNT(DISTINCT cw.id)::int AS crypto_wallet_count
    FROM public.profiles AS p
    LEFT JOIN public.transactions AS t
      ON t.user_id = p.id
     AND t.ledger_status = 'confirmed'
    LEFT JOIN public.crypto_wallets AS cw
      ON cw.user_id = p.id
    WHERE p_user_id IS NULL OR p.id = p_user_id
    GROUP BY p.id, p.wallet_balance
  )
  SELECT
    COUNT(*),
    COUNT(*) FILTER (WHERE ABS(profile_wallet_balance - ledger_confirmed_net) > 0.0001),
    COALESCE(SUM(profile_wallet_balance - ledger_confirmed_net), 0),
    COALESCE(SUM(crypto_wallet_total), 0),
    COALESCE(SUM(crypto_wallet_count), 0)
  INTO
    v_recon_count,
    v_mismatch_count,
    v_total_delta,
    v_crypto_total,
    v_crypto_rows
  FROM (
    SELECT
      profile_wallet_balance,
      ledger_confirmed_net,
      crypto_wallet_total,
      crypto_wallet_count
    FROM (
      SELECT
        p.id AS user_id,
        COALESCE(p.wallet_balance, 0) AS profile_wallet_balance,
        COALESCE(SUM(t.amount) FILTER (WHERE t.ledger_status = 'confirmed'), 0) AS ledger_confirmed_net,
        COALESCE(SUM(cw.balance) FILTER (WHERE cw.currency IN ('USDT', 'USDC', 'TON')), 0) AS crypto_wallet_total,
        COUNT(DISTINCT cw.id)::int AS crypto_wallet_count
      FROM public.profiles AS p
      LEFT JOIN public.transactions AS t
        ON t.user_id = p.id
       AND t.ledger_status = 'confirmed'
      LEFT JOIN public.crypto_wallets AS cw
        ON cw.user_id = p.id
      WHERE p_user_id IS NULL OR p.id = p_user_id
      GROUP BY p.id, p.wallet_balance
    ) AS scoped
  ) AS scoped_agg;

  IF p_apply THEN
    WITH expected AS (
      SELECT
        p.id AS user_id,
        COALESCE(SUM(t.amount) FILTER (WHERE t.ledger_status = 'confirmed'), 0) AS expected_wallet_balance
      FROM public.profiles AS p
      LEFT JOIN public.transactions AS t
        ON t.user_id = p.id
       AND t.ledger_status = 'confirmed'
      WHERE p_user_id IS NULL OR p.id = p_user_id
      GROUP BY p.id
    )
    UPDATE public.profiles AS p
    SET wallet_balance = e.expected_wallet_balance,
        updated_at = now()
    FROM expected AS e
    WHERE p.id = e.user_id
      AND ABS(COALESCE(p.wallet_balance, 0) - e.expected_wallet_balance) > 0.0001;

    GET DIAGNOSTICS v_updated_count = ROW_COUNT;
  END IF;

  RETURN jsonb_build_object(
    'dry_run', NOT p_apply,
    'apply', p_apply,
    'reason', v_reason,
    'users_analyzed', v_recon_count,
    'fcx_mismatches', v_mismatch_count,
    'fcx_total_delta', v_total_delta,
    'crypto_wallet_total', v_crypto_total,
    'crypto_wallet_rows', v_crypto_rows,
    'profiles_updated', v_updated_count,
    'warning', 'FCX profile balances are rewritten only when p_apply = true. Crypto wallet rows are reported but left untouched because they represent external wallet state and require an explicit policy before mutation.'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.reconcile_global_balances(uuid, boolean, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reconcile_global_balances(uuid, boolean, text) TO service_role;


-- -----------------------------------------------------------------------------
-- 20260928170000_balance_history_reconciliation.sql
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_user_balance_ledger_history(
  p_user_id uuid,
  p_limit integer DEFAULT 100
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role text;
  v_result jsonb;
  v_limit integer := least(greatest(coalesce(p_limit, 100), 1), 500);
BEGIN
  IF p_user_id IS NULL THEN
    RAISE EXCEPTION 'User ID is required' USING ERRCODE = '22023';
  END IF;

  IF auth.role() IS DISTINCT FROM 'service_role'
     AND auth.uid() IS DISTINCT FROM p_user_id THEN
    SELECT role INTO v_role
    FROM public.admin_users
    WHERE user_id = auth.uid();

    IF v_role IS NULL OR v_role NOT IN ('admin', 'super_admin', 'finance') THEN
      RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
    END IF;
  END IF;

  SELECT jsonb_build_object(
    'user_id', p.id,
    'balances', jsonb_build_object(
      'fcx', jsonb_build_object(
        'wallet', coalesce(p.wallet_balance, 0),
        'earned', coalesce(p.earned_balance, 0),
        'promotional', coalesce(p.promotional_balance, 0)
      ),
      'crypto', coalesce((
        SELECT jsonb_object_agg(w.currency, coalesce(w.balance, 0))
        FROM public.crypto_wallets w
        WHERE w.user_id = p.id
      ), '{}'::jsonb)
    ),
    'history', coalesce((
      SELECT jsonb_agg(to_jsonb(history_row) ORDER BY history_row.created_at DESC, history_row.entry_id DESC)
      FROM (
        SELECT *
        FROM (
          SELECT
            t.id::text AS entry_id,
            t.created_at,
            'FCX'::text AS asset,
            t.type AS entry_type,
            t.amount,
            t.ledger_status AS status,
            t.balance_type,
            t.reference_id::text AS reference_id,
            t.description
          FROM public.transactions t
          WHERE t.user_id = p.id

          UNION ALL

          SELECT
            x.id::text,
            x.created_at,
            'FCX'::text,
            x.type,
            x.amount,
            x.status,
            NULL::text,
            x.reference_id,
            x.description
          FROM public.fcx_transactions x
          WHERE x.user_id = p.id

          UNION ALL

          SELECT
            s.id::text,
            s.created_at,
            upper(s.target_currency),
            'swap_credit'::text,
            CASE WHEN s.status IN ('approved', 'completed') THEN coalesce(s.token_amount, 0) ELSE 0 END,
            s.status,
            NULL::text,
            s.id::text,
            'FCX swap crypto credit'::text
          FROM public.swap_requests s
          WHERE s.user_id = p.id

          UNION ALL

          SELECT
            w.id::text,
            w.created_at,
            w.currency,
            'crypto_withdrawal'::text,
            CASE WHEN w.status = 'rejected' THEN w.amount ELSE -w.amount END,
            w.status,
            NULL::text,
            w.id::text,
            'Crypto withdrawal'::text
          FROM public.crypto_withdrawal_requests w
          WHERE w.user_id = p.id
        ) all_history
        ORDER BY created_at DESC, entry_id DESC
        LIMIT v_limit
      ) history_row
    ), '[]'::jsonb)
  )
  INTO v_result
  FROM public.profiles p
  WHERE p.id = p_user_id;

  IF v_result IS NULL THEN
    RAISE EXCEPTION 'User not found' USING ERRCODE = 'P0002';
  END IF;

  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.get_user_balance_ledger_history(uuid, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_user_balance_ledger_history(uuid, integer) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.reconcile_global_balances(
  p_user_id uuid DEFAULT NULL,
  p_apply boolean DEFAULT false,
  p_reason text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role text;
  v_reason text := trim(coalesce(p_reason, ''));
  v_profiles jsonb;
  v_crypto jsonb;
  v_users_analyzed integer;
  v_profile_updates integer := 0;
  v_crypto_updates integer := 0;
  v_user record;
  v_wallet record;
  v_fcx_ledger_count bigint;
  v_fcx_expected numeric;
  v_crypto_expected numeric;
  v_crypto_current numeric;
  v_crypto_credit_count bigint;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'This reconciliation endpoint is restricted to service_role' USING ERRCODE = '42501';
  END IF;
  IF p_apply AND v_reason = '' THEN
    RAISE EXCEPTION 'A reason is required before applying reconciliation' USING ERRCODE = '22023';
  END IF;

  SELECT count(*) INTO v_users_analyzed
  FROM public.profiles p
  WHERE p_user_id IS NULL OR p.id = p_user_id;

  IF p_user_id IS NOT NULL AND v_users_analyzed = 0 THEN
    RAISE EXCEPTION 'User not found' USING ERRCODE = 'P0002';
  END IF;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'user_id', p.id,
    'current_fcx', coalesce(p.wallet_balance, 0),
    'ledger_fcx', coalesce((
      SELECT sum(t.amount) FROM public.transactions t
      WHERE t.user_id = p.id AND t.ledger_status = 'confirmed'
    ), 0) + coalesce((
      SELECT sum(x.amount) FROM public.fcx_transactions x
      WHERE x.user_id = p.id AND x.status = 'completed'
    ), 0),
    'fcx_delta', coalesce((
      SELECT sum(t.amount) FROM public.transactions t
      WHERE t.user_id = p.id AND t.ledger_status = 'confirmed'
    ), 0) + coalesce((
      SELECT sum(x.amount) FROM public.fcx_transactions x
      WHERE x.user_id = p.id AND x.status = 'completed'
    ), 0) - coalesce(p.wallet_balance, 0),
    'crypto', coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'currency', c.currency,
        'current_balance', c.current_balance,
        'ledger_balance', c.ledger_balance,
        'delta', c.ledger_balance - c.current_balance
      ) ORDER BY c.currency)
      FROM (
        SELECT
          currencies.currency,
          coalesce(w.balance, 0) AS current_balance,
          coalesce((
            SELECT sum(s.token_amount)
            FROM public.swap_requests s
            WHERE s.user_id = p.id
              AND upper(s.target_currency) = currencies.currency
              AND s.status IN ('approved', 'completed')
          ), 0) - coalesce((
            SELECT sum(r.amount)
            FROM public.crypto_withdrawal_requests r
            WHERE r.user_id = p.id
              AND upper(r.currency) = currencies.currency
              AND r.status <> 'rejected'
          ), 0) AS ledger_balance
        FROM (
          SELECT cw.currency FROM public.crypto_wallets cw WHERE cw.user_id = p.id
          UNION
          SELECT upper(s.target_currency) FROM public.swap_requests s WHERE s.user_id = p.id
          UNION
          SELECT upper(r.currency) FROM public.crypto_withdrawal_requests r WHERE r.user_id = p.id
        ) currencies
        LEFT JOIN public.crypto_wallets w
          ON w.user_id = p.id AND w.currency = currencies.currency
      ) c
    ), '[]'::jsonb)
  )), '[]'::jsonb)
  INTO v_profiles
  FROM public.profiles p
  WHERE p_user_id IS NULL OR p.id = p_user_id;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'currency', currency,
    'current_balance', current_balance,
    'ledger_balance', ledger_balance,
    'delta', ledger_balance - current_balance
  ) ORDER BY user_id, currency), '[]'::jsonb)
  INTO v_crypto
  FROM (
    SELECT
      p.id AS user_id,
      currencies.currency,
      coalesce(w.balance, 0) AS current_balance,
      coalesce((
        SELECT sum(s.token_amount)
        FROM public.swap_requests s
        WHERE s.user_id = p.id
          AND upper(s.target_currency) = currencies.currency
          AND s.status IN ('approved', 'completed')
      ), 0) - coalesce((
        SELECT sum(r.amount)
        FROM public.crypto_withdrawal_requests r
        WHERE r.user_id = p.id
          AND upper(r.currency) = currencies.currency
          AND r.status <> 'rejected'
      ), 0) AS ledger_balance
    FROM public.profiles p
    CROSS JOIN LATERAL (
      SELECT cw.currency FROM public.crypto_wallets cw WHERE cw.user_id = p.id
      UNION
      SELECT upper(s.target_currency) FROM public.swap_requests s WHERE s.user_id = p.id
      UNION
      SELECT upper(r.currency) FROM public.crypto_withdrawal_requests r WHERE r.user_id = p.id
    ) currencies
    LEFT JOIN public.crypto_wallets w
      ON w.user_id = p.id AND w.currency = currencies.currency
    WHERE p_user_id IS NULL OR p.id = p_user_id
  ) crypto_report;

  IF p_apply THEN
    FOR v_user IN
      SELECT p.id, coalesce(p.wallet_balance, 0) AS current_balance,
        coalesce((SELECT sum(t.amount) FROM public.transactions t WHERE t.user_id = p.id AND t.ledger_status = 'confirmed'), 0)
        + coalesce((SELECT sum(x.amount) FROM public.fcx_transactions x WHERE x.user_id = p.id AND x.status = 'completed'), 0) AS ledger_balance
      FROM public.profiles p
      WHERE p_user_id IS NULL OR p.id = p_user_id
      FOR UPDATE
    LOOP
      SELECT
        (SELECT count(*) FROM public.transactions t WHERE t.user_id = v_user.id AND t.ledger_status = 'confirmed')
        + (SELECT count(*) FROM public.fcx_transactions x WHERE x.user_id = v_user.id AND x.status = 'completed')
      INTO v_fcx_ledger_count;

      IF v_user.ledger_balance < 0 THEN
        RAISE EXCEPTION 'Cannot reconcile user %: FCX ledger balance is negative', v_user.id USING ERRCODE = '22023';
      END IF;
      IF v_user.current_balance <> 0 AND v_fcx_ledger_count = 0 THEN
        RAISE EXCEPTION 'Cannot reconcile user %: nonzero FCX balance has no supporting ledger history', v_user.id USING ERRCODE = '22023';
      END IF;

      PERFORM 1
      FROM public.crypto_wallets cw
      WHERE cw.user_id = v_user.id
      FOR UPDATE;

      FOR v_wallet IN
        SELECT currencies.currency, coalesce(w.balance, 0) AS current_balance
        FROM (
          SELECT cw.currency FROM public.crypto_wallets cw WHERE cw.user_id = v_user.id
          UNION
          SELECT upper(s.target_currency) FROM public.swap_requests s WHERE s.user_id = v_user.id
          UNION
          SELECT upper(r.currency) FROM public.crypto_withdrawal_requests r WHERE r.user_id = v_user.id
        ) currencies
        LEFT JOIN public.crypto_wallets w
          ON w.user_id = v_user.id AND w.currency = currencies.currency
      LOOP
        SELECT
          coalesce((SELECT sum(s.token_amount) FROM public.swap_requests s
            WHERE s.user_id = v_user.id AND upper(s.target_currency) = v_wallet.currency
              AND s.status IN ('approved', 'completed')), 0)
          - coalesce((SELECT sum(r.amount) FROM public.crypto_withdrawal_requests r
            WHERE r.user_id = v_user.id AND upper(r.currency) = v_wallet.currency
              AND r.status <> 'rejected'), 0),
          (SELECT count(*) FROM public.swap_requests s
            WHERE s.user_id = v_user.id AND upper(s.target_currency) = v_wallet.currency
              AND s.status IN ('approved', 'completed'))
        INTO v_crypto_expected, v_crypto_credit_count;

        IF v_crypto_expected < 0 THEN
          RAISE EXCEPTION 'Cannot reconcile user % %: crypto ledger balance is negative', v_user.id, v_wallet.currency USING ERRCODE = '22023';
        END IF;
        IF v_wallet.current_balance <> 0 AND v_crypto_credit_count = 0 THEN
          RAISE EXCEPTION 'Cannot reconcile user % %: nonzero crypto balance has no supporting ledger history', v_user.id, v_wallet.currency USING ERRCODE = '22023';
        END IF;
      END LOOP;
    END LOOP;

    FOR v_user IN
      SELECT p.id,
        coalesce(p.wallet_balance, 0) AS current_balance,
        coalesce((SELECT sum(t.amount) FROM public.transactions t WHERE t.user_id = p.id AND t.ledger_status = 'confirmed'), 0)
        + coalesce((SELECT sum(x.amount) FROM public.fcx_transactions x WHERE x.user_id = p.id AND x.status = 'completed'), 0) AS ledger_balance
      FROM public.profiles p
      WHERE p_user_id IS NULL OR p.id = p_user_id
    LOOP
      IF abs(v_user.ledger_balance - v_user.current_balance) > 0.00000001 THEN
        UPDATE public.profiles
        SET wallet_balance = v_user.ledger_balance, updated_at = now()
        WHERE id = v_user.id;
        v_profile_updates := v_profile_updates + 1;

        INSERT INTO public.wallet_audit_logs(user_id, action, details)
        VALUES (v_user.id, 'balance_reconciliation_fcx', jsonb_build_object(
          'before', v_user.current_balance,
          'after', v_user.ledger_balance,
          'delta', v_user.ledger_balance - v_user.current_balance,
          'reason', v_reason,
          'source', 'confirmed transactions + completed fcx_transactions'
        ));
      END IF;

      FOR v_wallet IN
        SELECT currencies.currency,
          coalesce(w.balance, 0) AS current_balance,
          coalesce((SELECT sum(s.token_amount) FROM public.swap_requests s
            WHERE s.user_id = v_user.id AND upper(s.target_currency) = currencies.currency
              AND s.status IN ('approved', 'completed')), 0)
          - coalesce((SELECT sum(r.amount) FROM public.crypto_withdrawal_requests r
            WHERE r.user_id = v_user.id AND upper(r.currency) = currencies.currency
              AND r.status <> 'rejected'), 0) AS ledger_balance
        FROM (
          SELECT cw.currency FROM public.crypto_wallets cw WHERE cw.user_id = v_user.id
          UNION
          SELECT upper(s.target_currency) FROM public.swap_requests s WHERE s.user_id = v_user.id
          UNION
          SELECT upper(r.currency) FROM public.crypto_withdrawal_requests r WHERE r.user_id = v_user.id
        ) currencies
        LEFT JOIN public.crypto_wallets w
          ON w.user_id = v_user.id AND w.currency = currencies.currency
      LOOP
        IF abs(v_wallet.ledger_balance - v_wallet.current_balance) > 0.00000001 THEN
          INSERT INTO public.crypto_wallets(user_id, currency, balance)
          VALUES (v_user.id, v_wallet.currency, v_wallet.ledger_balance)
          ON CONFLICT (user_id, currency) DO UPDATE
          SET balance = EXCLUDED.balance, updated_at = now();
          v_crypto_updates := v_crypto_updates + 1;

          INSERT INTO public.wallet_audit_logs(user_id, action, details)
          VALUES (v_user.id, 'balance_reconciliation_crypto', jsonb_build_object(
            'currency', v_wallet.currency,
            'before', v_wallet.current_balance,
            'after', v_wallet.ledger_balance,
            'delta', v_wallet.ledger_balance - v_wallet.current_balance,
            'reason', v_reason,
            'source', 'approved swaps - non-rejected crypto withdrawals'
          ));
        END IF;
      END LOOP;
    END LOOP;
  END IF;

  RETURN jsonb_build_object(
    'dry_run', NOT p_apply,
    'applied', p_apply,
    'reason', nullif(v_reason, ''),
    'users_analyzed', v_users_analyzed,
    'profile_updates', v_profile_updates,
    'crypto_wallet_updates', v_crypto_updates,
    'profiles', v_profiles,
    'crypto_wallets', v_crypto,
    'source_policy', jsonb_build_object(
      'fcx', 'confirmed public.transactions plus completed public.fcx_transactions',
      'crypto', 'approved/completed swap token_amount minus non-rejected crypto withdrawal amounts; rejected withdrawals are refunded and excluded from net debits'
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.reconcile_global_balances(uuid, boolean, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reconcile_global_balances(uuid, boolean, text) TO service_role;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20260928180000_admin_balance_deductions.sql
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_deduct_crypto_balance(
  p_user_id uuid,
  p_currency text,
  p_amount numeric,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_admin_id uuid := auth.uid();
  v_role text;
  v_currency text := upper(trim(coalesce(p_currency, '')));
  v_reason text := trim(coalesce(p_reason, ''));
  v_balance_before numeric;
  v_balance_after numeric;
BEGIN
  SELECT role INTO v_role
  FROM public.admin_users
  WHERE user_id = v_admin_id;

  IF v_role IS NULL OR v_role NOT IN ('admin', 'super_admin', 'finance') THEN
    RAISE EXCEPTION 'Unauthorized' USING ERRCODE = '42501';
  END IF;
  IF p_user_id IS NULL THEN
    RAISE EXCEPTION 'User ID is required' USING ERRCODE = '22023';
  END IF;
  IF v_currency NOT IN ('USDT', 'USDC', 'TON') THEN
    RAISE EXCEPTION 'Currency must be USDT, USDC, or TON' USING ERRCODE = '22023';
  END IF;
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'Deduction amount must be greater than zero' USING ERRCODE = '22023';
  END IF;
  IF v_reason = '' THEN
    RAISE EXCEPTION 'A reason is required' USING ERRCODE = '22023';
  END IF;

  SELECT balance INTO v_balance_before
  FROM public.crypto_wallets
  WHERE user_id = p_user_id AND currency = v_currency
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Crypto wallet not found' USING ERRCODE = 'P0002';
  END IF;
  IF v_balance_before < p_amount THEN
    RAISE EXCEPTION 'Deduction exceeds available % balance', v_currency USING ERRCODE = '22023';
  END IF;

  v_balance_after := v_balance_before - p_amount;

  UPDATE public.crypto_wallets
  SET balance = v_balance_after, updated_at = now()
  WHERE user_id = p_user_id AND currency = v_currency;

  INSERT INTO public.wallet_audit_logs(user_id, action, details)
  VALUES (
    p_user_id,
    'admin_crypto_balance_deduction',
    jsonb_build_object(
      'admin_id', v_admin_id,
      'currency', v_currency,
      'amount', -p_amount,
      'balance_before', v_balance_before,
      'balance_after', v_balance_after,
      'reason', v_reason
    )
  );

  RETURN jsonb_build_object(
    'success', true,
    'currency', v_currency,
    'amount_deducted', p_amount,
    'balance_before', v_balance_before,
    'balance_after', v_balance_after
  );
END;
$$;

REVOKE ALL ON FUNCTION public.admin_deduct_crypto_balance(uuid, text, numeric, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_deduct_crypto_balance(uuid, text, numeric, text) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.reconcile_global_balances(
  p_user_id uuid DEFAULT NULL,
  p_apply boolean DEFAULT false,
  p_reason text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_reason text := trim(coalesce(p_reason, ''));
  v_users_analyzed integer;
  v_profiles jsonb;
  v_crypto jsonb;
  v_profile_updates integer := 0;
  v_crypto_updates integer := 0;
  v_user record;
  v_wallet record;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'This reconciliation endpoint is restricted to service_role' USING ERRCODE = '42501';
  END IF;
  IF p_apply AND v_reason = '' THEN
    RAISE EXCEPTION 'A reason is required before applying reconciliation' USING ERRCODE = '22023';
  END IF;

  SELECT count(*) INTO v_users_analyzed
  FROM public.profiles p
  WHERE p_user_id IS NULL OR p.id = p_user_id;
  IF p_user_id IS NOT NULL AND v_users_analyzed = 0 THEN
    RAISE EXCEPTION 'User not found' USING ERRCODE = 'P0002';
  END IF;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'user_id', p.id,
    'current_fcx', coalesce(p.wallet_balance, 0),
    'ledger_fcx', f.ledger_balance,
    'fcx_delta', f.ledger_balance - coalesce(p.wallet_balance, 0),
    'crypto', coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'currency', c.currency,
        'current_balance', c.current_balance,
        'ledger_balance', c.ledger_balance,
        'delta', c.ledger_balance - c.current_balance
      ) ORDER BY c.currency)
      FROM (
        SELECT currencies.currency,
          coalesce(w.balance, 0) AS current_balance,
          coalesce((SELECT sum(s.token_amount) FROM public.swap_requests s
            WHERE s.user_id = p.id AND upper(s.target_currency) = currencies.currency
              AND s.status IN ('approved', 'completed')), 0)
          - coalesce((SELECT sum(r.amount) FROM public.crypto_withdrawal_requests r
            WHERE r.user_id = p.id AND upper(r.currency) = currencies.currency
              AND r.status <> 'rejected'), 0)
          + coalesce((SELECT sum((a.details->>'amount')::numeric) FROM public.wallet_audit_logs a
            WHERE a.user_id = p.id AND a.action = 'admin_crypto_balance_deduction'
              AND upper(a.details->>'currency') = currencies.currency), 0) AS ledger_balance
        FROM (
          SELECT cw.currency FROM public.crypto_wallets cw WHERE cw.user_id = p.id
          UNION SELECT upper(s.target_currency) FROM public.swap_requests s WHERE s.user_id = p.id
          UNION SELECT upper(r.currency) FROM public.crypto_withdrawal_requests r WHERE r.user_id = p.id
          UNION SELECT upper(a.details->>'currency') FROM public.wallet_audit_logs a
            WHERE a.user_id = p.id AND a.action = 'admin_crypto_balance_deduction'
        ) currencies
        LEFT JOIN public.crypto_wallets w ON w.user_id = p.id AND w.currency = currencies.currency
      ) c
    ), '[]'::jsonb)
  )), '[]'::jsonb)
  INTO v_profiles
  FROM public.profiles p
  CROSS JOIN LATERAL (
    SELECT coalesce((SELECT sum(t.amount) FROM public.transactions t
      WHERE t.user_id = p.id AND t.ledger_status = 'confirmed'), 0)
      + coalesce((SELECT sum(x.amount) FROM public.fcx_transactions x
        WHERE x.user_id = p.id AND x.status = 'completed'), 0) AS ledger_balance
  ) f
  WHERE p_user_id IS NULL OR p.id = p_user_id;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'user_id', c.user_id,
    'currency', c.currency,
    'current_balance', c.current_balance,
    'ledger_balance', c.ledger_balance,
    'delta', c.ledger_balance - c.current_balance
  ) ORDER BY c.user_id, c.currency), '[]'::jsonb)
  INTO v_crypto
  FROM (
    SELECT p.id AS user_id, currencies.currency,
      coalesce(w.balance, 0) AS current_balance,
      coalesce((SELECT sum(s.token_amount) FROM public.swap_requests s
        WHERE s.user_id = p.id AND upper(s.target_currency) = currencies.currency
          AND s.status IN ('approved', 'completed')), 0)
      - coalesce((SELECT sum(r.amount) FROM public.crypto_withdrawal_requests r
        WHERE r.user_id = p.id AND upper(r.currency) = currencies.currency
          AND r.status <> 'rejected'), 0)
      + coalesce((SELECT sum((a.details->>'amount')::numeric) FROM public.wallet_audit_logs a
        WHERE a.user_id = p.id AND a.action = 'admin_crypto_balance_deduction'
          AND upper(a.details->>'currency') = currencies.currency), 0) AS ledger_balance
    FROM public.profiles p
    CROSS JOIN LATERAL (
      SELECT cw.currency FROM public.crypto_wallets cw WHERE cw.user_id = p.id
      UNION SELECT upper(s.target_currency) FROM public.swap_requests s WHERE s.user_id = p.id
      UNION SELECT upper(r.currency) FROM public.crypto_withdrawal_requests r WHERE r.user_id = p.id
      UNION SELECT upper(a.details->>'currency') FROM public.wallet_audit_logs a
        WHERE a.user_id = p.id AND a.action = 'admin_crypto_balance_deduction'
    ) currencies
    LEFT JOIN public.crypto_wallets w ON w.user_id = p.id AND w.currency = currencies.currency
    WHERE p_user_id IS NULL OR p.id = p_user_id
  ) c;

  IF p_apply THEN
    FOR v_user IN
      SELECT p.id, coalesce(p.wallet_balance, 0) AS current_balance,
        coalesce((SELECT sum(t.amount) FROM public.transactions t
          WHERE t.user_id = p.id AND t.ledger_status = 'confirmed'), 0)
        + coalesce((SELECT sum(x.amount) FROM public.fcx_transactions x
          WHERE x.user_id = p.id AND x.status = 'completed'), 0) AS ledger_balance,
        (SELECT count(*) FROM public.transactions t
          WHERE t.user_id = p.id AND t.ledger_status = 'confirmed')
        + (SELECT count(*) FROM public.fcx_transactions x
          WHERE x.user_id = p.id AND x.status = 'completed') AS fcx_ledger_count
      FROM public.profiles p
      WHERE p_user_id IS NULL OR p.id = p_user_id
      FOR UPDATE
    LOOP
      IF v_user.ledger_balance < 0 THEN
        RAISE EXCEPTION 'Cannot reconcile user %: FCX ledger balance is negative', v_user.id USING ERRCODE = '22023';
      END IF;
      IF v_user.current_balance <> 0 AND v_user.fcx_ledger_count = 0 THEN
        RAISE EXCEPTION 'Cannot reconcile user %: nonzero FCX balance has no supporting ledger history', v_user.id USING ERRCODE = '22023';
      END IF;

      UPDATE public.profiles SET wallet_balance = v_user.ledger_balance, updated_at = now()
      WHERE id = v_user.id AND abs(coalesce(wallet_balance, 0) - v_user.ledger_balance) > 0.00000001;
      IF FOUND THEN
        v_profile_updates := v_profile_updates + 1;
        INSERT INTO public.wallet_audit_logs(user_id, action, details)
        VALUES (v_user.id, 'balance_reconciliation_fcx', jsonb_build_object(
          'before', v_user.current_balance, 'after', v_user.ledger_balance,
          'delta', v_user.ledger_balance - v_user.current_balance,
          'reason', v_reason, 'source', 'confirmed transactions + completed fcx_transactions'
        ));
      END IF;

      PERFORM 1 FROM public.crypto_wallets cw WHERE cw.user_id = v_user.id FOR UPDATE;
      FOR v_wallet IN
        SELECT currencies.currency, coalesce(w.balance, 0) AS current_balance,
          coalesce((SELECT sum(s.token_amount) FROM public.swap_requests s
            WHERE s.user_id = v_user.id AND upper(s.target_currency) = currencies.currency
              AND s.status IN ('approved', 'completed')), 0)
          - coalesce((SELECT sum(r.amount) FROM public.crypto_withdrawal_requests r
            WHERE r.user_id = v_user.id AND upper(r.currency) = currencies.currency
              AND r.status <> 'rejected'), 0)
          + coalesce((SELECT sum((a.details->>'amount')::numeric) FROM public.wallet_audit_logs a
            WHERE a.user_id = v_user.id AND a.action = 'admin_crypto_balance_deduction'
              AND upper(a.details->>'currency') = currencies.currency), 0) AS ledger_balance,
          (SELECT count(*) FROM public.swap_requests s
            WHERE s.user_id = v_user.id AND upper(s.target_currency) = currencies.currency
              AND s.status IN ('approved', 'completed'))
          + (SELECT count(*) FROM public.wallet_audit_logs a
            WHERE a.user_id = v_user.id AND a.action = 'admin_crypto_balance_deduction'
              AND upper(a.details->>'currency') = currencies.currency) AS history_count
        FROM (
          SELECT cw.currency FROM public.crypto_wallets cw WHERE cw.user_id = v_user.id
          UNION SELECT upper(s.target_currency) FROM public.swap_requests s WHERE s.user_id = v_user.id
          UNION SELECT upper(r.currency) FROM public.crypto_withdrawal_requests r WHERE r.user_id = v_user.id
          UNION SELECT upper(a.details->>'currency') FROM public.wallet_audit_logs a
            WHERE a.user_id = v_user.id AND a.action = 'admin_crypto_balance_deduction'
        ) currencies
        LEFT JOIN public.crypto_wallets w ON w.user_id = v_user.id AND w.currency = currencies.currency
      LOOP
        IF v_wallet.ledger_balance < 0 THEN
          RAISE EXCEPTION 'Cannot reconcile user % %: crypto ledger balance is negative', v_user.id, v_wallet.currency USING ERRCODE = '22023';
        END IF;
        IF v_wallet.current_balance <> 0 AND v_wallet.history_count = 0 THEN
          RAISE EXCEPTION 'Cannot reconcile user % %: nonzero crypto balance has no supporting credit or deduction history', v_user.id, v_wallet.currency USING ERRCODE = '22023';
        END IF;
        IF abs(v_wallet.ledger_balance - v_wallet.current_balance) > 0.00000001 THEN
          INSERT INTO public.crypto_wallets(user_id, currency, balance)
          VALUES (v_user.id, v_wallet.currency, v_wallet.ledger_balance)
          ON CONFLICT (user_id, currency) DO UPDATE
          SET balance = EXCLUDED.balance, updated_at = now();
          v_crypto_updates := v_crypto_updates + 1;
          INSERT INTO public.wallet_audit_logs(user_id, action, details)
          VALUES (v_user.id, 'balance_reconciliation_crypto', jsonb_build_object(
            'currency', v_wallet.currency, 'before', v_wallet.current_balance,
            'after', v_wallet.ledger_balance, 'delta', v_wallet.ledger_balance - v_wallet.current_balance,
            'reason', v_reason,
            'source', 'approved swaps - non-rejected withdrawals + admin crypto deductions'
          ));
        END IF;
      END LOOP;
    END LOOP;
  END IF;

  RETURN jsonb_build_object(
    'dry_run', NOT p_apply,
    'applied', p_apply,
    'reason', nullif(v_reason, ''),
    'users_analyzed', v_users_analyzed,
    'profile_updates', v_profile_updates,
    'crypto_wallet_updates', v_crypto_updates,
    'profiles', v_profiles,
    'crypto_wallets', v_crypto,
    'source_policy', jsonb_build_object(
      'fcx', 'confirmed public.transactions plus completed public.fcx_transactions',
      'crypto', 'approved/completed swap token_amount minus non-rejected crypto withdrawals plus signed admin_crypto_balance_deduction audit entries'
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.reconcile_global_balances(uuid, boolean, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reconcile_global_balances(uuid, boolean, text) TO service_role;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260929100000_admin_reset_user_progress.sql
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_reset_user_progress(
  p_user_id uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_admin_id uuid := auth.uid();
  v_role text;
  v_reason text := trim(coalesce(p_reason, ''));
  v_profile public.profiles%ROWTYPE;
BEGIN
  SELECT role INTO v_role
  FROM public.admin_users
  WHERE user_id = v_admin_id;

  IF v_role IS NULL OR v_role NOT IN ('admin', 'super_admin') THEN
    RAISE EXCEPTION 'Only admins and super admins can reset user progress' USING ERRCODE = '42501';
  END IF;
  IF p_user_id IS NULL THEN
    RAISE EXCEPTION 'User ID is required' USING ERRCODE = '22023';
  END IF;
  IF v_reason = '' THEN
    RAISE EXCEPTION 'A reason is required' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_profile
  FROM public.profiles
  WHERE id = p_user_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'User not found' USING ERRCODE = 'P0002';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.mining_sessions
    WHERE user_id = p_user_id
      AND status IN ('active', 'completed')
      AND claimed_at IS NULL
  ) THEN
    RAISE EXCEPTION 'User has an unclaimed mining session. Claim or expire it before resetting progress.' USING ERRCODE = '55000';
  END IF;

  UPDATE public.profiles
  SET mining_level = 1,
      mining_power = 1,
      total_mines = 0,
      total_ads_watched = 0,
      total_tasks_done = 0,
      referral_count = 0,
      streak_days = 0,
      last_bonus_date = NULL,
      updated_at = now()
  WHERE id = p_user_id;

  INSERT INTO public.audit_logs(actor_id, action, target_type, target_id, details)
  VALUES (
    v_admin_id,
    'admin_reset_user_progress',
    'profiles',
    p_user_id,
    jsonb_build_object(
      'reason', v_reason,
      'before', jsonb_build_object(
        'mining_level', v_profile.mining_level,
        'mining_power', v_profile.mining_power,
        'total_mines', v_profile.total_mines,
        'total_ads_watched', v_profile.total_ads_watched,
        'total_tasks_done', v_profile.total_tasks_done,
        'referral_count', v_profile.referral_count,
        'streak_days', v_profile.streak_days,
        'last_bonus_date', v_profile.last_bonus_date
      ),
      'after', jsonb_build_object(
        'mining_level', 1,
        'mining_power', 1,
        'total_mines', 0,
        'total_ads_watched', 0,
        'total_tasks_done', 0,
        'referral_count', 0,
        'streak_days', 0,
        'last_bonus_date', NULL
      ),
      'preserved', jsonb_build_array(
        'FCX and crypto balances',
        'financial ledgers and transactions',
        'task, mining, and referral history',
        'referral relationships',
        'withdrawal records'
      )
    )
  );

  RETURN jsonb_build_object(
    'success', true,
    'user_id', p_user_id,
    'reset_fields', jsonb_build_array(
      'mining_level', 'mining_power', 'total_mines', 'total_ads_watched',
      'total_tasks_done', 'referral_count', 'streak_days', 'last_bonus_date'
    ),
    'preserved_financial_data', true
  );
END;
$$;

REVOKE ALL ON FUNCTION public.admin_reset_user_progress(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_reset_user_progress(uuid, text) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20260929110000_admin_reset_user_progress_active_mining.sql
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_reset_user_progress(
  p_user_id uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_admin_id uuid := auth.uid();
  v_role text;
  v_reason text := trim(coalesce(p_reason, ''));
  v_profile public.profiles%ROWTYPE;
  v_has_unclaimed_mining boolean;
BEGIN
  SELECT role INTO v_role
  FROM public.admin_users
  WHERE user_id = v_admin_id;

  IF v_role IS NULL OR v_role NOT IN ('admin', 'super_admin') THEN
    RAISE EXCEPTION 'Only admins and super admins can reset user progress' USING ERRCODE = '42501';
  END IF;
  IF p_user_id IS NULL THEN
    RAISE EXCEPTION 'User ID is required' USING ERRCODE = '22023';
  END IF;
  IF v_reason = '' THEN
    RAISE EXCEPTION 'A reason is required' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_profile
  FROM public.profiles
  WHERE id = p_user_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'User not found' USING ERRCODE = 'P0002';
  END IF;

  SELECT EXISTS (
    SELECT 1
    FROM public.mining_sessions
    WHERE user_id = p_user_id
      AND status IN ('active', 'completed')
      AND claimed_at IS NULL
  ) INTO v_has_unclaimed_mining;

  UPDATE public.profiles
  SET mining_level = CASE WHEN v_has_unclaimed_mining THEN mining_level ELSE 1 END,
      mining_power = CASE WHEN v_has_unclaimed_mining THEN mining_power ELSE 1 END,
      total_mines = 0,
      total_ads_watched = 0,
      total_tasks_done = 0,
      referral_count = 0,
      streak_days = 0,
      last_bonus_date = NULL,
      updated_at = now()
  WHERE id = p_user_id;

  INSERT INTO public.audit_logs(actor_id, action, target_type, target_id, details)
  VALUES (
    v_admin_id,
    'admin_reset_user_progress',
    'profiles',
    p_user_id,
    jsonb_build_object(
      'reason', v_reason,
      'before', jsonb_build_object(
        'mining_level', v_profile.mining_level,
        'mining_power', v_profile.mining_power,
        'total_mines', v_profile.total_mines,
        'total_ads_watched', v_profile.total_ads_watched,
        'total_tasks_done', v_profile.total_tasks_done,
        'referral_count', v_profile.referral_count,
        'streak_days', v_profile.streak_days,
        'last_bonus_date', v_profile.last_bonus_date
      ),
      'after', jsonb_build_object(
        'mining_level', CASE WHEN v_has_unclaimed_mining THEN v_profile.mining_level ELSE 1 END,
        'mining_power', CASE WHEN v_has_unclaimed_mining THEN v_profile.mining_power ELSE 1 END,
        'total_mines', 0,
        'total_ads_watched', 0,
        'total_tasks_done', 0,
        'referral_count', 0,
        'streak_days', 0,
        'last_bonus_date', NULL
      ),
      'deferred_fields', CASE WHEN v_has_unclaimed_mining THEN jsonb_build_array('mining_level', 'mining_power') ELSE '[]'::jsonb END,
      'preserved', jsonb_build_array(
        'FCX and crypto balances',
        'financial ledgers and transactions',
        'task, mining, and referral history',
        'referral relationships',
        'withdrawal records'
      )
    )
  );

  RETURN jsonb_build_object(
    'success', true,
    'user_id', p_user_id,
    'reset_fields', CASE WHEN v_has_unclaimed_mining
      THEN jsonb_build_array('total_mines', 'total_ads_watched', 'total_tasks_done', 'referral_count', 'streak_days', 'last_bonus_date')
      ELSE jsonb_build_array('mining_level', 'mining_power', 'total_mines', 'total_ads_watched', 'total_tasks_done', 'referral_count', 'streak_days', 'last_bonus_date')
    END,
    'deferred_fields', CASE WHEN v_has_unclaimed_mining THEN jsonb_build_array('mining_level', 'mining_power') ELSE '[]'::jsonb END,
    'preserved_financial_data', true
  );
END;
$$;

REVOKE ALL ON FUNCTION public.admin_reset_user_progress(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_reset_user_progress(uuid, text) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20260930120000_fix_mining_claim_config_drift.sql
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.claim_mining(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_session public.mining_sessions%ROWTYPE;
  v_profile public.profiles%ROWTYPE;
  v_reward numeric(20, 4);
  v_new_earned_balance numeric(20, 4);
BEGIN
  IF v_user_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;

  SELECT * INTO v_session
  FROM public.mining_sessions
  WHERE id = p_session_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Session not found');
  END IF;
  IF v_session.user_id <> v_user_id THEN
    RETURN jsonb_build_object('success', false, 'error', 'Not your session');
  END IF;
  IF v_session.status = 'claimed' OR v_session.claimed_at IS NOT NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Already claimed');
  END IF;
  IF v_session.status NOT IN ('active', 'completed') OR now() < v_session.ends_at THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining not finished');
  END IF;

  SELECT * INTO v_profile
  FROM public.profiles
  WHERE id = v_user_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Profile not found');
  END IF;

  v_reward := v_session.total_reward;
  IF v_session.base_reward <= 0
     OR v_session.boost_multiplier < 1
     OR v_session.ads_watched < 0
     OR abs(v_session.total_reward - v_session.base_reward * v_session.boost_multiplier) > 0.0001
     OR v_reward <= 0 THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid mining reward');
  END IF;

  UPDATE public.mining_sessions
  SET status = 'claimed', claimed_at = now()
  WHERE id = p_session_id;

  UPDATE public.profiles
  SET earned_balance = coalesce(earned_balance, 0) + v_reward,
      total_earned = coalesce(total_earned, 0) + v_reward,
      total_mines = coalesce(total_mines, 0) + 1
  WHERE id = v_user_id
  RETURNING earned_balance INTO v_new_earned_balance;

  INSERT INTO public.transactions (
    user_id, type, amount, balance_after, balance_type, description, reference_id
  ) VALUES (
    v_user_id, 'mining', v_reward, v_new_earned_balance, 'earned',
    'Mining reward claimed', p_session_id::text
  );

  RETURN jsonb_build_object('success', true, 'reward', v_reward, 'new_balance', v_new_earned_balance);
END;
$$;

REVOKE ALL ON FUNCTION public.claim_mining(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.claim_mining(uuid) TO authenticated;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20260930130000_fix_mining_claim_reference_uuid.sql
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.claim_mining(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_session public.mining_sessions%ROWTYPE;
  v_profile public.profiles%ROWTYPE;
  v_reward numeric(20, 4);
  v_new_earned_balance numeric(20, 4);
BEGIN
  IF v_user_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;

  SELECT * INTO v_session
  FROM public.mining_sessions
  WHERE id = p_session_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Session not found');
  END IF;
  IF v_session.user_id <> v_user_id THEN
    RETURN jsonb_build_object('success', false, 'error', 'Not your session');
  END IF;
  IF v_session.status = 'claimed' OR v_session.claimed_at IS NOT NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Already claimed');
  END IF;
  IF v_session.status NOT IN ('active', 'completed') OR now() < v_session.ends_at THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining not finished');
  END IF;

  SELECT * INTO v_profile
  FROM public.profiles
  WHERE id = v_user_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Profile not found');
  END IF;

  v_reward := v_session.total_reward;
  IF v_session.base_reward <= 0
     OR v_session.boost_multiplier < 1
     OR v_session.ads_watched < 0
     OR abs(v_session.total_reward - v_session.base_reward * v_session.boost_multiplier) > 0.0001
     OR v_reward <= 0 THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid mining reward');
  END IF;

  UPDATE public.mining_sessions
  SET status = 'claimed', claimed_at = now()
  WHERE id = p_session_id;

  UPDATE public.profiles
  SET earned_balance = coalesce(earned_balance, 0) + v_reward,
      total_earned = coalesce(total_earned, 0) + v_reward,
      total_mines = coalesce(total_mines, 0) + 1
  WHERE id = v_user_id
  RETURNING earned_balance INTO v_new_earned_balance;

  INSERT INTO public.transactions (
    user_id, type, amount, balance_after, balance_type, description, reference_id
  ) VALUES (
    v_user_id, 'mining', v_reward, v_new_earned_balance, 'earned',
    'Mining reward claimed', p_session_id
  );

  RETURN jsonb_build_object('success', true, 'reward', v_reward, 'new_balance', v_new_earned_balance);
END;
$$;

REVOKE ALL ON FUNCTION public.claim_mining(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.claim_mining(uuid) TO authenticated;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20261002090000_telegram_channel_settings.sql
-- -----------------------------------------------------------------------------
ALTER TABLE public.platform_settings
  ADD COLUMN IF NOT EXISTS telegram_official_channel_url text NOT NULL DEFAULT 'https://t.me/FaucetX_officials',
  ADD COLUMN IF NOT EXISTS telegram_payment_channel_url text NOT NULL DEFAULT 'https://t.me/faucetx_pay';

CREATE OR REPLACE VIEW public.public_settings_view AS
SELECT exchange_rate_fcx_usd, mining_duration_hours, base_mining_reward, ad_boost_multiplier,
  daily_bonus_base, daily_bonus_max, referral_reward_referrer, referral_reward_referred,
  min_withdrawal_fcx, min_swap_fcx, max_daily_swap_fcx, swap_fee_percent,
  withdrawal_fee_percent, max_mining_level, adsgram_enabled, monetag_enabled,
  adsgram_block_id, monetag_zone_id, monetag_sdk_url, max_ads_per_session,
  nowpayments_enabled, min_deposit_usd, platform_fee_percent, maintenance_mode,
  advertising_enabled, signup_bonus, referral_enabled, referral_reward_type,
  referral_reward_amount, referral_qualification_requirement, referral_max_reward,
  referral_multi_level_enabled, referral_level_2_reward, rewarded_popup_enabled,
  rewarded_popup_global_cooldown_seconds, rewarded_popup_individual_cooldown_seconds,
  rewarded_popup_default_reward, rewarded_popup_max_ads, weekly_leaderboard_enabled,
  weekly_leaderboard_reward_pool, weekly_leaderboard_first_reward,
  weekly_leaderboard_second_reward, weekly_leaderboard_third_reward,
  weekly_leaderboard_4_10_reward, weekly_leaderboard_participation_reward,
  cpx_enabled, cpx_reward_share, cpx_min_reward, cpx_max_reward,
  cpx_daily_reward_limit, cpx_cache_seconds,
  telegram_official_channel_url, telegram_payment_channel_url
FROM public.platform_settings
WHERE id = 1;

ALTER VIEW public.public_settings_view OWNER TO postgres;
GRANT SELECT ON public.public_settings_view TO anon, authenticated;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20261003090000_optimize_weekly_leaderboard.sql
-- -----------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_transactions_reversed_transaction_id
  ON public.transactions (reversed_transaction_id)
  WHERE reversed_transaction_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_transactions_metadata_reversal_of
  ON public.transactions ((metadata->>'reversal_of'))
  WHERE metadata->>'reversal_of' IS NOT NULL;

CREATE OR REPLACE FUNCTION public.weekly_leaderboard_scores(p_week_start date)
RETURNS TABLE (user_id uuid, weekly_earned numeric)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  WITH eligible AS (
    SELECT DISTINCT ON (t.user_id, t.type, COALESCE(t.reference_id::text, t.id::text))
      t.user_id, t.amount
    FROM public.transactions t
    JOIN public.profiles p ON p.id = t.user_id AND NOT p.is_banned
    WHERE t.created_at >= (p_week_start::timestamp AT TIME ZONE 'UTC')
      AND t.created_at < ((p_week_start + 7)::timestamp AT TIME ZONE 'UTC')
      AND t.amount > 0
      AND t.type IN ('mining', 'ad', 'rewarded_popup', 'task', 'referral')
      AND t.ledger_status = 'confirmed'
      AND t.balance_type = 'earned'
      AND COALESCE(t.metadata->>'balance_type', 'earned') = 'earned'
      AND COALESCE(t.metadata->>'reversed', 'false') <> 'true'
      AND NOT EXISTS (
        SELECT 1
        FROM public.transactions reversal
        WHERE reversal.reversed_transaction_id = t.id
      )
      AND NOT EXISTS (
        SELECT 1
        FROM public.transactions reversal
        WHERE reversal.metadata->>'reversal_of' = t.id::text
      )
    ORDER BY t.user_id, t.type, COALESCE(t.reference_id::text, t.id::text), t.created_at, t.id
  )
  SELECT e.user_id, sum(e.amount)::numeric(20,4)
  FROM eligible e
  GROUP BY e.user_id;
$$;

CREATE OR REPLACE FUNCTION public.get_weekly_leaderboard()
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_start date := public.weekly_leaderboard_week_start(now());
  v_period public.weekly_leaderboard_periods%ROWTYPE;
  v_user uuid := auth.uid();
  v_current numeric;
  v_rank bigint;
  v_next numeric;
  v_rows jsonb;
BEGIN
  v_period := public.ensure_weekly_leaderboard_period(v_start);

  WITH scores AS MATERIALIZED (
    SELECT * FROM public.weekly_leaderboard_scores(v_start)
  ),
  current_score AS MATERIALIZED (
    SELECT weekly_earned FROM scores WHERE user_id = v_user
  ),
  ranked AS MATERIALIZED (
    SELECT row_number() OVER (ORDER BY s.weekly_earned DESC, s.user_id) AS rank,
      s.user_id, p.username,
      COALESCE(NULLIF(trim(concat_ws(' ', p.first_name, p.last_name)), ''), p.username, 'User') AS display_name,
      p.photo_url, s.weekly_earned
    FROM scores s
    JOIN public.profiles p ON p.id = s.user_id
  )
  SELECT
    (SELECT weekly_earned FROM current_score),
    (SELECT CASE
      WHEN cs.weekly_earned IS NULL THEN NULL::bigint
      ELSE (SELECT count(*) + 1 FROM scores s WHERE s.weekly_earned > cs.weekly_earned)
    END FROM current_score cs),
    (SELECT min(s.weekly_earned) FROM scores s WHERE s.weekly_earned > (SELECT weekly_earned FROM current_score)),
    (SELECT COALESCE(jsonb_agg(row_to_json(top_users) ORDER BY top_users.rank), '[]'::jsonb)
      FROM (SELECT * FROM ranked ORDER BY rank LIMIT 10) top_users)
  INTO v_current, v_rank, v_next, v_rows;

  RETURN jsonb_build_object(
    'period_id', v_period.id,
    'week_start', v_period.week_start,
    'week_end', v_period.week_end,
    'top_users', COALESCE(v_rows, '[]'::jsonb),
    'current_user_rank', v_rank,
    'current_user_weekly_earned', COALESCE(v_current, 0),
    'distance_to_next_rank', GREATEST(COALESCE(v_next, v_current, 0) - COALESCE(v_current, 0), 0)
  );
EXCEPTION WHEN OTHERS THEN
  RAISE LOG 'weekly leaderboard query failed: SQLSTATE %, error %', SQLSTATE, SQLERRM;
  RAISE;
END;
$$;

NOTIFY pgrst, 'reload schema';

-- -----------------------------------------------------------------------------
-- 20261003100000_two_ad_mining_reward_sessions.sql
-- -----------------------------------------------------------------------------
ALTER TABLE public.platform_settings
  ADD COLUMN IF NOT EXISTS mining_boost_enabled boolean NOT NULL DEFAULT true,
  ADD COLUMN IF NOT EXISTS mining_boost_reward numeric(20, 4) NOT NULL DEFAULT 1,
  ADD COLUMN IF NOT EXISTS mining_boost_adsgram_fallback_enabled boolean NOT NULL DEFAULT false;

ALTER TABLE public.platform_settings
  DROP CONSTRAINT IF EXISTS platform_settings_mining_boost_reward_check;
ALTER TABLE public.platform_settings
  ADD CONSTRAINT platform_settings_mining_boost_reward_check
  CHECK (mining_boost_reward >= 0 AND (NOT mining_boost_enabled OR mining_boost_reward > 0));

CREATE TABLE IF NOT EXISTS public.mining_boost_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  mining_session_id uuid NOT NULL REFERENCES public.mining_sessions(id) ON DELETE RESTRICT,
  adsgram_status text NOT NULL DEFAULT 'pending'
    CHECK (adsgram_status IN ('pending', 'completed', 'failed', 'unavailable', 'skipped')),
  monetag_status text NOT NULL DEFAULT 'pending'
    CHECK (monetag_status IN ('pending', 'completed', 'failed', 'unavailable', 'skipped')),
  reward_fcx numeric(20, 4) NOT NULL CHECK (reward_fcx > 0),
  fallback_enabled boolean NOT NULL DEFAULT false,
  completion_status text NOT NULL DEFAULT 'pending'
    CHECK (completion_status IN ('pending', 'completed', 'failed')),
  adsgram_event_id text,
  monetag_event_id text,
  monetag_started_at timestamptz,
  monetag_callback_received_at timestamptz,
  monetag_postback_received_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  completed_at timestamptz,
  UNIQUE (id, user_id)
);

CREATE INDEX IF NOT EXISTS mining_boost_sessions_user_history_idx
  ON public.mining_boost_sessions(user_id, created_at DESC);
CREATE UNIQUE INDEX IF NOT EXISTS mining_boost_sessions_one_pending_per_mining_session_idx
  ON public.mining_boost_sessions(mining_session_id)
  WHERE completion_status = 'pending';
CREATE UNIQUE INDEX IF NOT EXISTS mining_boost_sessions_one_completed_per_mining_session_idx
  ON public.mining_boost_sessions(mining_session_id)
  WHERE completion_status = 'completed';

ALTER TABLE public.mining_boost_sessions ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS mining_boost_sessions_read_own ON public.mining_boost_sessions;
CREATE POLICY mining_boost_sessions_read_own
  ON public.mining_boost_sessions
  FOR SELECT TO authenticated
  USING (
    user_id = auth.uid()
    OR EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid())
  );
REVOKE INSERT, UPDATE, DELETE ON public.mining_boost_sessions FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.mining_boost_sessions TO authenticated;

CREATE OR REPLACE FUNCTION public.start_mining_boost_session(p_mining_session_id uuid)
RETURNS public.mining_boost_sessions
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_mining public.mining_sessions%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_adsgram_status text;
  v_monetag_status text := 'pending';
  v_completion_status text := 'pending';
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  SELECT * INTO v_mining
  FROM public.mining_sessions
  WHERE id = p_mining_session_id AND user_id = v_user_id
  FOR UPDATE;
  IF NOT FOUND OR v_mining.status <> 'active' THEN
    RAISE EXCEPTION 'Mining session is not active';
  END IF;

  SELECT * INTO v_settings
  FROM public.platform_settings
  WHERE id = 1;
  IF NOT FOUND OR NOT v_settings.mining_boost_enabled THEN
    RAISE EXCEPTION 'Mining Boost is disabled';
  END IF;
  IF v_settings.mining_boost_reward <= 0 OR NOT v_settings.monetag_enabled THEN
    RAISE EXCEPTION 'Mining Boost is not configured';
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE mining_session_id = p_mining_session_id
    AND completion_status = 'completed'
  LIMIT 1;
  IF FOUND THEN
    RETURN v_boost;
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE mining_session_id = p_mining_session_id
    AND completion_status = 'pending'
  FOR UPDATE;
  IF FOUND THEN
    RETURN v_boost;
  END IF;

  v_adsgram_status := CASE
    WHEN COALESCE(v_settings.adsgram_enabled, false)
      AND NULLIF(btrim(COALESCE(v_settings.adsgram_block_id, '')), '') IS NOT NULL
      THEN 'pending'
    ELSE 'unavailable'
  END;

  IF v_adsgram_status <> 'pending' AND NOT v_settings.mining_boost_adsgram_fallback_enabled THEN
    v_monetag_status := 'skipped';
    v_completion_status := 'failed';
  END IF;

  INSERT INTO public.mining_boost_sessions (
    user_id,
    mining_session_id,
    adsgram_status,
    monetag_status,
    reward_fcx,
    fallback_enabled,
    completion_status
  ) VALUES (
    v_user_id,
    p_mining_session_id,
    v_adsgram_status,
    v_monetag_status,
    v_settings.mining_boost_reward,
    v_settings.mining_boost_adsgram_fallback_enabled,
    v_completion_status
  )
  RETURNING * INTO v_boost;

  RETURN v_boost;
END;
$$;

CREATE OR REPLACE FUNCTION public.settle_mining_boost_if_ready(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_profile public.profiles%ROWTYPE;
  v_new_balance numeric(20, 4);
BEGIN
  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status = 'completed' THEN
    RETURN jsonb_build_object('success', true, 'completed', true, 'duplicate', true, 'reward', v_boost.reward_fcx);
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR (
      v_boost.adsgram_status <> 'completed'
      AND NOT (
         v_boost.fallback_enabled
         AND v_boost.adsgram_status IN ('failed', 'unavailable')
      )
    )
    OR v_boost.monetag_callback_received_at IS NULL
    OR v_boost.monetag_postback_received_at IS NULL
    OR v_boost.monetag_status <> 'pending'
  THEN
    RETURN jsonb_build_object('success', true, 'completed', false, 'message', 'Monetag completion verification is pending');
  END IF;

  SELECT * INTO v_profile
  FROM public.profiles
  WHERE id = v_boost.user_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Profile not found');
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_status = 'completed',
      completion_status = 'completed',
      completed_at = now()
  WHERE id = v_boost.id;

  UPDATE public.profiles
  SET earned_balance = COALESCE(earned_balance, 0) + v_boost.reward_fcx,
      total_earned = COALESCE(total_earned, 0) + v_boost.reward_fcx,
      updated_at = now()
  WHERE id = v_boost.user_id
  RETURNING earned_balance INTO v_new_balance;

  INSERT INTO public.transactions (
    user_id, type, amount, balance_after, balance_type, description, reference_id, metadata
  ) VALUES (
    v_boost.user_id,
    'mining',
    v_boost.reward_fcx,
    v_new_balance,
    'earned',
    'Two-ad mining boost reward',
    v_boost.id::text,
    jsonb_build_object(
      'mining_session_id', v_boost.mining_session_id,
      'adsgram_status', v_boost.adsgram_status,
      'monetag_status', 'completed',
      'completion_status', 'completed'
    )
  );

  RETURN jsonb_build_object('success', true, 'completed', true, 'reward', v_boost.reward_fcx, 'earned_balance', v_new_balance);
END;
$$;

CREATE OR REPLACE FUNCTION public.record_mining_boost_adsgram_result(
  p_session_id uuid,
  p_status text,
  p_event_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;
  IF p_status NOT IN ('completed', 'failed', 'unavailable') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Adsgram status');
  END IF;
  IF p_event_id IS NOT NULL AND (length(p_event_id) = 0 OR length(p_event_id) > 256) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Adsgram event id');
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status <> 'pending' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session is no longer active');
  END IF;
  IF v_boost.adsgram_status <> 'pending' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Adsgram result was already recorded');
  END IF;

  UPDATE public.mining_boost_sessions
  SET adsgram_status = p_status,
      adsgram_event_id = p_event_id,
      monetag_status = CASE
        WHEN p_status = 'completed' OR fallback_enabled THEN 'pending'
        ELSE 'skipped'
      END,
      completion_status = CASE
        WHEN p_status = 'completed' OR fallback_enabled THEN 'pending'
        ELSE 'failed'
      END
  WHERE id = p_session_id
  RETURNING * INTO v_boost;

  RETURN jsonb_build_object(
    'success', true,
    'adsgram_status', v_boost.adsgram_status,
    'monetag_status', v_boost.monetag_status,
    'fallback_enabled', v_boost.fallback_enabled,
    'completion_status', v_boost.completion_status
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.record_mining_boost_monetag_callback(
  p_session_id uuid,
  p_status text,
  p_event_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;
  IF p_status NOT IN ('completed', 'failed', 'unavailable') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag status');
  END IF;
  IF p_event_id IS NOT NULL AND (length(p_event_id) = 0 OR length(p_event_id) > 256) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag event id');
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status = 'completed' THEN
    RETURN jsonb_build_object('success', true, 'completed', true, 'reward', v_boost.reward_fcx);
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.monetag_status <> 'pending'
    OR v_boost.monetag_started_at IS NULL
    OR (
      v_boost.adsgram_status <> 'completed'
      AND NOT (v_boost.fallback_enabled AND v_boost.adsgram_status IN ('failed', 'unavailable'))
    )
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag is out of order for this session');
  END IF;

  IF p_status = 'completed' THEN
    UPDATE public.mining_boost_sessions
    SET monetag_callback_received_at = COALESCE(monetag_callback_received_at, now()),
        monetag_event_id = COALESCE(p_event_id, monetag_event_id)
    WHERE id = p_session_id;
    SELECT public.settle_mining_boost_if_ready(p_session_id) INTO v_result;
    RETURN v_result;
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_status = p_status,
      completion_status = 'failed',
      monetag_event_id = COALESCE(p_event_id, monetag_event_id)
  WHERE id = p_session_id;
  RETURN jsonb_build_object('success', true, 'completed', false, 'completion_status', 'failed');
END;
$$;

CREATE OR REPLACE FUNCTION public.begin_mining_boost_monetag(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.monetag_status <> 'pending'
    OR v_boost.monetag_callback_received_at IS NOT NULL
    OR (
      v_boost.adsgram_status <> 'completed'
      AND NOT (v_boost.fallback_enabled AND v_boost.adsgram_status IN ('failed', 'unavailable'))
    )
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag is not ready for this session');
  END IF;
  IF v_boost.monetag_started_at IS NOT NULL THEN
    RETURN jsonb_build_object('success', true, 'started', false);
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_started_at = now()
  WHERE id = p_session_id;
  RETURN jsonb_build_object('success', true, 'started', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.settle_mining_boost_postback(
  p_session_id uuid,
  p_event_id text,
  p_reward_event_type text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_result jsonb;
BEGIN
  IF NULLIF(btrim(p_event_id), '') IS NULL OR length(p_event_id) > 256 THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag event id');
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status = 'completed' THEN
    RETURN jsonb_build_object('success', true, 'completed', true, 'duplicate', true, 'reward', v_boost.reward_fcx);
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.monetag_started_at IS NULL
    OR p_reward_event_type <> 'valued'
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag postback is not rewardable');
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_postback_received_at = COALESCE(monetag_postback_received_at, now()),
      monetag_event_id = COALESCE(p_event_id, monetag_event_id)
  WHERE id = p_session_id;
  SELECT public.settle_mining_boost_if_ready(p_session_id) INTO v_result;
  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.start_mining_boost_session(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_mining_boost_session(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.settle_mining_boost_if_ready(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.record_mining_boost_adsgram_result(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_mining_boost_adsgram_result(uuid, text, text) TO authenticated;
REVOKE ALL ON FUNCTION public.record_mining_boost_monetag_callback(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_mining_boost_monetag_callback(uuid, text, text) TO authenticated;
REVOKE ALL ON FUNCTION public.begin_mining_boost_monetag(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.begin_mining_boost_monetag(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.settle_mining_boost_postback(uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.settle_mining_boost_postback(uuid, text, text) TO service_role;

CREATE OR REPLACE VIEW public.public_settings_view AS
SELECT exchange_rate_fcx_usd, mining_duration_hours, base_mining_reward, ad_boost_multiplier,
  daily_bonus_base, daily_bonus_max, referral_reward_referrer, referral_reward_referred,
  min_withdrawal_fcx, min_swap_fcx, max_daily_swap_fcx, swap_fee_percent,
  withdrawal_fee_percent, max_mining_level, adsgram_enabled, monetag_enabled,
  adsgram_block_id, monetag_zone_id, monetag_sdk_url, max_ads_per_session,
  nowpayments_enabled, min_deposit_usd, platform_fee_percent, maintenance_mode,
  advertising_enabled, signup_bonus, referral_enabled, referral_reward_type,
  referral_reward_amount, referral_qualification_requirement, referral_max_reward,
  referral_multi_level_enabled, referral_level_2_reward, rewarded_popup_enabled,
  rewarded_popup_global_cooldown_seconds, rewarded_popup_individual_cooldown_seconds,
  rewarded_popup_default_reward, rewarded_popup_max_ads, weekly_leaderboard_enabled,
  weekly_leaderboard_reward_pool, weekly_leaderboard_first_reward,
  weekly_leaderboard_second_reward, weekly_leaderboard_third_reward,
  weekly_leaderboard_4_10_reward, weekly_leaderboard_participation_reward,
  cpx_enabled, cpx_reward_share, cpx_min_reward, cpx_max_reward,
  cpx_daily_reward_limit, cpx_cache_seconds,
  telegram_official_channel_url, telegram_payment_channel_url,
  mining_boost_enabled, mining_boost_reward, mining_boost_adsgram_fallback_enabled
FROM public.platform_settings
WHERE id = 1;

ALTER VIEW public.public_settings_view OWNER TO postgres;
GRANT SELECT ON public.public_settings_view TO anon, authenticated;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20261003110000_enable_mining_boost_by_default.sql
-- -----------------------------------------------------------------------------
ALTER TABLE public.platform_settings
  ALTER COLUMN mining_boost_enabled SET DEFAULT true;

UPDATE public.platform_settings
SET mining_boost_enabled = true
WHERE id = 1
  AND mining_boost_enabled = false;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20261003120000_remove_mining_boost_ad_functions.sql
-- -----------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.record_mining_boost_monetag_callback(uuid, text, text);
DROP FUNCTION IF EXISTS public.settle_mining_boost_postback(uuid, text, text);
DROP FUNCTION IF EXISTS public.record_mining_boost_adsgram_result(uuid, text, text);
DROP FUNCTION IF EXISTS public.begin_mining_boost_monetag(uuid);
DROP FUNCTION IF EXISTS public.start_mining_boost_session(uuid);
DROP FUNCTION IF EXISTS public.settle_mining_boost_if_ready(uuid);

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20261003130000_restore_two_ad_mining_boost.sql
-- -----------------------------------------------------------------------------
ALTER TABLE public.mining_boost_sessions
  ADD COLUMN IF NOT EXISTS adsgram_started_at timestamptz;

CREATE OR REPLACE FUNCTION public.start_mining_boost_session(p_mining_session_id uuid)
RETURNS public.mining_boost_sessions
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_mining public.mining_sessions%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_adsgram_status text;
  v_monetag_status text := 'pending';
  v_completion_status text := 'pending';
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  SELECT * INTO v_mining
  FROM public.mining_sessions
  WHERE id = p_mining_session_id AND user_id = v_user_id
  FOR UPDATE;
  IF NOT FOUND OR v_mining.status <> 'active' THEN
    RAISE EXCEPTION 'Mining session is not active';
  END IF;

  SELECT * INTO v_settings
  FROM public.platform_settings
  WHERE id = 1;
  IF NOT FOUND OR NOT COALESCE(v_settings.mining_boost_enabled, false) THEN
    RAISE EXCEPTION 'Mining Boost is disabled';
  END IF;
  IF COALESCE(v_settings.mining_boost_reward, 0) <= 0 THEN
    RAISE EXCEPTION 'Mining Boost reward is not configured';
  END IF;
  IF NOT COALESCE(v_settings.monetag_enabled, false)
    OR NULLIF(btrim(COALESCE(v_settings.monetag_zone_id, '')), '') IS NULL
    OR NULLIF(btrim(COALESCE(v_settings.monetag_sdk_url, '')), '') IS NULL
  THEN
    RAISE EXCEPTION 'Configure and enable Monetag in Economy settings';
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE mining_session_id = p_mining_session_id
  ORDER BY created_at DESC
  LIMIT 1
  FOR UPDATE;
  IF FOUND THEN
    RETURN v_boost;
  END IF;

  v_adsgram_status := CASE
    WHEN COALESCE(v_settings.adsgram_enabled, false)
      AND NULLIF(btrim(COALESCE(v_settings.adsgram_block_id, '')), '') IS NOT NULL
      THEN 'pending'
    ELSE 'unavailable'
  END;
  IF v_adsgram_status <> 'pending' AND NOT COALESCE(v_settings.mining_boost_adsgram_fallback_enabled, false) THEN
    v_monetag_status := 'skipped';
    v_completion_status := 'failed';
  END IF;

  INSERT INTO public.mining_boost_sessions (
    user_id, mining_session_id, adsgram_status, monetag_status,
    reward_fcx, fallback_enabled, completion_status
  ) VALUES (
    v_user_id, p_mining_session_id, v_adsgram_status, v_monetag_status,
    v_settings.mining_boost_reward,
    COALESCE(v_settings.mining_boost_adsgram_fallback_enabled, false),
    v_completion_status
  )
  RETURNING * INTO v_boost;
  RETURN v_boost;
END;
$$;

CREATE OR REPLACE FUNCTION public.settle_mining_boost_if_ready(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_profile public.profiles%ROWTYPE;
  v_new_balance numeric(20, 4);
BEGIN
  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status = 'completed' THEN
    RETURN jsonb_build_object('success', true, 'completed', true, 'duplicate', true, 'reward', v_boost.reward_fcx);
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR (
      v_boost.adsgram_status <> 'completed'
      AND NOT (v_boost.fallback_enabled AND v_boost.adsgram_status IN ('failed', 'unavailable'))
    )
    OR v_boost.monetag_started_at IS NULL
    OR v_boost.monetag_callback_received_at IS NULL
    OR v_boost.monetag_postback_received_at IS NULL
    OR v_boost.monetag_status <> 'pending'
  THEN
    RETURN jsonb_build_object('success', true, 'completed', false, 'message', 'Monetag completion verification is pending');
  END IF;

  SELECT * INTO v_profile
  FROM public.profiles
  WHERE id = v_boost.user_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Profile not found');
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_status = 'completed',
      completion_status = 'completed',
      completed_at = now()
  WHERE id = v_boost.id
    AND completion_status = 'pending';
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session was already settled');
  END IF;

  UPDATE public.profiles
  SET earned_balance = COALESCE(earned_balance, 0) + v_boost.reward_fcx,
      total_earned = COALESCE(total_earned, 0) + v_boost.reward_fcx,
      updated_at = now()
  WHERE id = v_boost.user_id
  RETURNING earned_balance INTO v_new_balance;

  INSERT INTO public.transactions (
    user_id, type, amount, balance_after, balance_type, description, reference_id, metadata
  ) VALUES (
    v_boost.user_id, 'mining', v_boost.reward_fcx, v_new_balance, 'earned',
    'Two-ad mining boost reward', v_boost.id::text,
    jsonb_build_object(
      'mining_session_id', v_boost.mining_session_id,
      'adsgram_status', v_boost.adsgram_status,
      'monetag_status', 'completed',
      'completion_status', 'completed'
    )
  );

  RETURN jsonb_build_object(
    'success', true, 'completed', true,
    'reward', v_boost.reward_fcx, 'earned_balance', v_new_balance
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.record_mining_boost_adsgram_result(
  p_session_id uuid,
  p_status text,
  p_event_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;
  IF p_status NOT IN ('completed', 'failed', 'unavailable') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Adsgram status');
  END IF;
  IF p_event_id IS NOT NULL AND (length(p_event_id) = 0 OR length(p_event_id) > 256) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Adsgram event id');
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status <> 'pending' OR v_boost.adsgram_status <> 'pending' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Adsgram result cannot be replayed');
  END IF;
  IF v_boost.adsgram_started_at IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Adsgram must be started before recording its result');
  END IF;

  UPDATE public.mining_boost_sessions
  SET adsgram_status = p_status,
      adsgram_event_id = p_event_id,
      monetag_status = CASE
        WHEN p_status = 'completed' OR fallback_enabled THEN 'pending'
        ELSE 'skipped'
      END,
      completion_status = CASE
        WHEN p_status = 'completed' OR fallback_enabled THEN 'pending'
        ELSE 'failed'
      END
  WHERE id = p_session_id
  RETURNING * INTO v_boost;

  RETURN jsonb_build_object(
    'success', true,
    'adsgram_status', v_boost.adsgram_status,
    'monetag_status', v_boost.monetag_status,
    'fallback_enabled', v_boost.fallback_enabled,
    'completion_status', v_boost.completion_status
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.begin_mining_boost_adsgram(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;
  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status <> 'pending' OR v_boost.adsgram_status <> 'pending' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Adsgram is not ready for this session');
  END IF;
  IF v_boost.adsgram_started_at IS NOT NULL THEN
    RETURN jsonb_build_object('success', true, 'started', false);
  END IF;

  UPDATE public.mining_boost_sessions
  SET adsgram_started_at = now()
  WHERE id = p_session_id;
  RETURN jsonb_build_object('success', true, 'started', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.begin_mining_boost_monetag(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;
  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.monetag_status <> 'pending'
    OR v_boost.monetag_started_at IS NOT NULL
    OR (
      v_boost.adsgram_status <> 'completed'
      AND NOT (v_boost.fallback_enabled AND v_boost.adsgram_status IN ('failed', 'unavailable'))
    )
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag is not ready for this session');
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_started_at = now()
  WHERE id = p_session_id;
  RETURN jsonb_build_object('success', true, 'started', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.record_mining_boost_monetag_callback(
  p_session_id uuid,
  p_status text,
  p_event_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;
  IF p_status NOT IN ('completed', 'failed', 'unavailable') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag status');
  END IF;
  IF p_event_id IS NOT NULL AND (length(p_event_id) = 0 OR length(p_event_id) > 256) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag event id');
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status = 'completed' THEN
    RETURN jsonb_build_object('success', true, 'completed', true, 'reward', v_boost.reward_fcx);
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.monetag_status <> 'pending'
    OR v_boost.monetag_started_at IS NULL
    OR (
      v_boost.adsgram_status <> 'completed'
      AND NOT (v_boost.fallback_enabled AND v_boost.adsgram_status IN ('failed', 'unavailable'))
    )
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag is out of order for this session');
  END IF;

  IF p_status = 'completed' THEN
    UPDATE public.mining_boost_sessions
    SET monetag_callback_received_at = COALESCE(monetag_callback_received_at, now()),
        monetag_event_id = COALESCE(p_event_id, monetag_event_id)
    WHERE id = p_session_id;
    SELECT public.settle_mining_boost_if_ready(p_session_id) INTO v_result;
    RETURN v_result;
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_status = p_status,
      completion_status = 'failed',
      monetag_event_id = COALESCE(p_event_id, monetag_event_id)
  WHERE id = p_session_id;
  RETURN jsonb_build_object('success', true, 'completed', false, 'completion_status', 'failed');
END;
$$;

CREATE OR REPLACE FUNCTION public.settle_mining_boost_postback(
  p_session_id uuid,
  p_event_id text,
  p_reward_event_type text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_result jsonb;
BEGIN
  IF NULLIF(btrim(p_event_id), '') IS NULL OR length(p_event_id) > 256 THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag event id');
  END IF;
  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status = 'completed' THEN
    RETURN jsonb_build_object('success', true, 'completed', true, 'duplicate', true, 'reward', v_boost.reward_fcx);
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.monetag_started_at IS NULL
    OR p_reward_event_type <> 'valued'
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag postback is not rewardable');
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_postback_received_at = COALESCE(monetag_postback_received_at, now()),
      monetag_event_id = COALESCE(p_event_id, monetag_event_id)
  WHERE id = p_session_id;
  SELECT public.settle_mining_boost_if_ready(p_session_id) INTO v_result;
  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.start_mining_boost_session(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_mining_boost_session(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.settle_mining_boost_if_ready(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.record_mining_boost_adsgram_result(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_mining_boost_adsgram_result(uuid, text, text) TO authenticated;
REVOKE ALL ON FUNCTION public.begin_mining_boost_adsgram(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.begin_mining_boost_adsgram(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.begin_mining_boost_monetag(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.begin_mining_boost_monetag(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.record_mining_boost_monetag_callback(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_mining_boost_monetag_callback(uuid, text, text) TO authenticated;
REVOKE ALL ON FUNCTION public.settle_mining_boost_postback(uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.settle_mining_boost_postback(uuid, text, text) TO service_role;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20261003140000_retry_unfinished_mining_boost_adsgram.sql
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.start_mining_boost_session(p_mining_session_id uuid)
RETURNS public.mining_boost_sessions
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_mining public.mining_sessions%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_adsgram_status text;
  v_monetag_status text;
  v_completion_status text;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  SELECT * INTO v_mining
  FROM public.mining_sessions
  WHERE id = p_mining_session_id AND user_id = v_user_id
  FOR UPDATE;
  IF NOT FOUND OR v_mining.status <> 'active' THEN
    RAISE EXCEPTION 'Mining session is not active';
  END IF;

  SELECT * INTO v_settings
  FROM public.platform_settings
  WHERE id = 1;
  IF NOT FOUND OR NOT COALESCE(v_settings.mining_boost_enabled, false) THEN
    RAISE EXCEPTION 'Mining Boost is disabled';
  END IF;
  IF COALESCE(v_settings.mining_boost_reward, 0) <= 0 THEN
    RAISE EXCEPTION 'Mining Boost reward is not configured';
  END IF;
  IF NOT COALESCE(v_settings.monetag_enabled, false)
    OR NULLIF(btrim(COALESCE(v_settings.monetag_zone_id, '')), '') IS NULL
    OR NULLIF(btrim(COALESCE(v_settings.monetag_sdk_url, '')), '') IS NULL
  THEN
    RAISE EXCEPTION 'Configure and enable Monetag in Economy settings';
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE mining_session_id = p_mining_session_id
  ORDER BY created_at DESC
  LIMIT 1
  FOR UPDATE;
  IF FOUND THEN
    IF v_boost.completion_status = 'failed'
      AND v_boost.monetag_started_at IS NULL
      AND v_boost.monetag_status = 'skipped'
      AND v_boost.adsgram_status IN ('failed', 'unavailable')
    THEN
      v_adsgram_status := CASE
        WHEN COALESCE(v_settings.adsgram_enabled, false)
          AND NULLIF(btrim(COALESCE(v_settings.adsgram_block_id, '')), '') IS NOT NULL
          THEN 'pending'
        ELSE 'unavailable'
      END;
      v_monetag_status := CASE
        WHEN v_adsgram_status = 'pending'
          OR COALESCE(v_settings.mining_boost_adsgram_fallback_enabled, false)
          THEN 'pending'
        ELSE 'skipped'
      END;
      v_completion_status := CASE
        WHEN v_monetag_status = 'pending' THEN 'pending'
        ELSE 'failed'
      END;

      UPDATE public.mining_boost_sessions
      SET adsgram_status = v_adsgram_status,
          adsgram_event_id = NULL,
          adsgram_started_at = NULL,
          monetag_status = v_monetag_status,
          fallback_enabled = COALESCE(v_settings.mining_boost_adsgram_fallback_enabled, false),
          completion_status = v_completion_status
      WHERE id = v_boost.id
      RETURNING * INTO v_boost;
    END IF;
    RETURN v_boost;
  END IF;

  v_adsgram_status := CASE
    WHEN COALESCE(v_settings.adsgram_enabled, false)
      AND NULLIF(btrim(COALESCE(v_settings.adsgram_block_id, '')), '') IS NOT NULL
      THEN 'pending'
    ELSE 'unavailable'
  END;
  v_monetag_status := CASE
    WHEN v_adsgram_status = 'pending'
      OR COALESCE(v_settings.mining_boost_adsgram_fallback_enabled, false)
      THEN 'pending'
    ELSE 'skipped'
  END;
  v_completion_status := CASE
    WHEN v_monetag_status = 'pending' THEN 'pending'
    ELSE 'failed'
  END;

  INSERT INTO public.mining_boost_sessions (
    user_id, mining_session_id, adsgram_status, monetag_status,
    reward_fcx, fallback_enabled, completion_status
  ) VALUES (
    v_user_id, p_mining_session_id, v_adsgram_status, v_monetag_status,
    v_settings.mining_boost_reward,
    COALESCE(v_settings.mining_boost_adsgram_fallback_enabled, false),
    v_completion_status
  )
  RETURNING * INTO v_boost;
  RETURN v_boost;
END;
$$;

REVOKE ALL ON FUNCTION public.start_mining_boost_session(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_mining_boost_session(uuid) TO authenticated;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20261003150000_monetag_only_mining_boost.sql
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.start_mining_boost_session(p_mining_session_id uuid)
RETURNS public.mining_boost_sessions
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_mining public.mining_sessions%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_boost public.mining_boost_sessions%ROWTYPE;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  SELECT * INTO v_mining
  FROM public.mining_sessions
  WHERE id = p_mining_session_id AND user_id = v_user_id
  FOR UPDATE;
  IF NOT FOUND OR v_mining.status <> 'active' THEN
    RAISE EXCEPTION 'Mining session is not active';
  END IF;

  SELECT * INTO v_settings
  FROM public.platform_settings
  WHERE id = 1;
  IF NOT FOUND OR NOT COALESCE(v_settings.mining_boost_enabled, false) THEN
    RAISE EXCEPTION 'Mining Boost is disabled';
  END IF;
  IF COALESCE(v_settings.mining_boost_reward, 0) <= 0 THEN
    RAISE EXCEPTION 'Mining Boost reward is not configured';
  END IF;
  IF NOT COALESCE(v_settings.monetag_enabled, false)
    OR NULLIF(btrim(COALESCE(v_settings.monetag_zone_id, '')), '') IS NULL
    OR NULLIF(btrim(COALESCE(v_settings.monetag_sdk_url, '')), '') IS NULL
  THEN
    RAISE EXCEPTION 'Configure and enable Monetag in Economy settings';
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE mining_session_id = p_mining_session_id
  ORDER BY created_at DESC
  LIMIT 1
  FOR UPDATE;
  IF FOUND THEN
    IF v_boost.completion_status <> 'completed'
      AND v_boost.monetag_started_at IS NULL
    THEN
      UPDATE public.mining_boost_sessions
      SET adsgram_status = 'skipped',
          adsgram_event_id = NULL,
          adsgram_started_at = NULL,
          monetag_status = 'pending',
          monetag_event_id = NULL,
          monetag_callback_received_at = NULL,
          monetag_postback_received_at = NULL,
          fallback_enabled = false,
          completion_status = 'pending',
          completed_at = NULL
      WHERE id = v_boost.id
      RETURNING * INTO v_boost;
    END IF;
    RETURN v_boost;
  END IF;

  INSERT INTO public.mining_boost_sessions (
    user_id, mining_session_id, adsgram_status, monetag_status,
    reward_fcx, fallback_enabled, completion_status
  ) VALUES (
    v_user_id, p_mining_session_id, 'skipped', 'pending',
    v_settings.mining_boost_reward, false, 'pending'
  )
  RETURNING * INTO v_boost;
  RETURN v_boost;
END;
$$;

CREATE OR REPLACE FUNCTION public.settle_mining_boost_if_ready(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_profile public.profiles%ROWTYPE;
  v_new_balance numeric(20, 4);
BEGIN
  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status = 'completed' THEN
    RETURN jsonb_build_object('success', true, 'completed', true, 'duplicate', true, 'reward', v_boost.reward_fcx);
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.monetag_started_at IS NULL
    OR v_boost.monetag_callback_received_at IS NULL
    OR v_boost.monetag_postback_received_at IS NULL
    OR v_boost.monetag_status <> 'pending'
  THEN
    RETURN jsonb_build_object('success', true, 'completed', false, 'message', 'Monetag completion verification is pending');
  END IF;

  SELECT * INTO v_profile
  FROM public.profiles
  WHERE id = v_boost.user_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Profile not found');
  END IF;

  UPDATE public.mining_boost_sessions
  SET adsgram_status = 'skipped',
      monetag_status = 'completed',
      completion_status = 'completed',
      completed_at = now()
  WHERE id = v_boost.id
    AND completion_status = 'pending';
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session was already settled');
  END IF;

  UPDATE public.profiles
  SET earned_balance = COALESCE(earned_balance, 0) + v_boost.reward_fcx,
      total_earned = COALESCE(total_earned, 0) + v_boost.reward_fcx,
      updated_at = now()
  WHERE id = v_boost.user_id
  RETURNING earned_balance INTO v_new_balance;

  INSERT INTO public.transactions (
    user_id, type, amount, balance_after, balance_type, description, reference_id, metadata
  ) VALUES (
    v_boost.user_id, 'mining', v_boost.reward_fcx, v_new_balance, 'earned',
    'Monetag mining boost reward', v_boost.id::text,
    jsonb_build_object(
      'mining_session_id', v_boost.mining_session_id,
      'adsgram_status', 'skipped',
      'monetag_status', 'completed',
      'completion_status', 'completed'
    )
  );

  RETURN jsonb_build_object(
    'success', true, 'completed', true,
    'reward', v_boost.reward_fcx, 'earned_balance', v_new_balance
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.begin_mining_boost_monetag(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;
  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.monetag_status <> 'pending'
    OR v_boost.monetag_started_at IS NOT NULL
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag is not ready for this session');
  END IF;

  UPDATE public.mining_boost_sessions
  SET adsgram_status = 'skipped',
      fallback_enabled = false,
      monetag_started_at = now()
  WHERE id = p_session_id;
  RETURN jsonb_build_object('success', true, 'started', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.record_mining_boost_monetag_callback(
  p_session_id uuid,
  p_status text,
  p_event_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;
  IF p_status NOT IN ('completed', 'failed', 'unavailable') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag status');
  END IF;
  IF p_event_id IS NOT NULL AND (length(p_event_id) = 0 OR length(p_event_id) > 256) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag event id');
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status = 'completed' THEN
    RETURN jsonb_build_object('success', true, 'completed', true, 'reward', v_boost.reward_fcx);
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.monetag_status <> 'pending'
    OR v_boost.monetag_started_at IS NULL
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag is out of order for this session');
  END IF;

  IF p_status = 'completed' THEN
    UPDATE public.mining_boost_sessions
    SET adsgram_status = 'skipped',
        monetag_callback_received_at = COALESCE(monetag_callback_received_at, now()),
        monetag_event_id = COALESCE(p_event_id, monetag_event_id)
    WHERE id = p_session_id;
    SELECT public.settle_mining_boost_if_ready(p_session_id) INTO v_result;
    RETURN v_result;
  END IF;

  UPDATE public.mining_boost_sessions
  SET adsgram_status = 'skipped',
      monetag_status = p_status,
      completion_status = 'failed',
      monetag_event_id = COALESCE(p_event_id, monetag_event_id)
  WHERE id = p_session_id;
  RETURN jsonb_build_object('success', true, 'completed', false, 'completion_status', 'failed');
END;
$$;

REVOKE ALL ON FUNCTION public.start_mining_boost_session(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_mining_boost_session(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.settle_mining_boost_if_ready(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.begin_mining_boost_monetag(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.begin_mining_boost_monetag(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.record_mining_boost_monetag_callback(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_mining_boost_monetag_callback(uuid, text, text) TO authenticated;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20261003160000_retry_failed_monetag_boost_attempts.sql
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.start_mining_boost_session(p_mining_session_id uuid)
RETURNS public.mining_boost_sessions
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_mining public.mining_sessions%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_reward numeric(20, 4);
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  SELECT * INTO v_mining
  FROM public.mining_sessions
  WHERE id = p_mining_session_id AND user_id = v_user_id
  FOR UPDATE;
  IF NOT FOUND OR v_mining.status <> 'active' THEN
    RAISE EXCEPTION 'Mining session is not active';
  END IF;

  SELECT * INTO v_settings
  FROM public.platform_settings
  WHERE id = 1;
  IF NOT FOUND OR NOT COALESCE(v_settings.mining_boost_enabled, false) THEN
    RAISE EXCEPTION 'Mining Boost is disabled';
  END IF;
  IF COALESCE(v_settings.mining_boost_reward, 0) <= 0 THEN
    RAISE EXCEPTION 'Mining Boost reward is not configured';
  END IF;
  IF NOT COALESCE(v_settings.monetag_enabled, false)
    OR NULLIF(btrim(COALESCE(v_settings.monetag_zone_id, '')), '') IS NULL
    OR NULLIF(btrim(COALESCE(v_settings.monetag_sdk_url, '')), '') IS NULL
  THEN
    RAISE EXCEPTION 'Configure and enable Monetag in Economy settings';
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE mining_session_id = p_mining_session_id
    AND completion_status = 'completed'
  ORDER BY created_at DESC
  LIMIT 1;
  IF FOUND THEN
    RETURN v_boost;
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE mining_session_id = p_mining_session_id
  ORDER BY created_at DESC
  LIMIT 1
  FOR UPDATE;
  IF FOUND THEN
    IF v_boost.completion_status = 'pending' THEN
      RETURN v_boost;
    END IF;
    IF v_boost.completion_status <> 'failed'
      OR (
        v_boost.monetag_started_at IS NOT NULL
        AND v_boost.monetag_status NOT IN ('failed', 'unavailable')
      )
    THEN
      RETURN v_boost;
    END IF;
    v_reward := v_boost.reward_fcx;
  ELSE
    v_reward := v_settings.mining_boost_reward;
  END IF;

  INSERT INTO public.mining_boost_sessions (
    user_id, mining_session_id, adsgram_status, monetag_status,
    reward_fcx, fallback_enabled, completion_status
  ) VALUES (
    v_user_id, p_mining_session_id, 'skipped', 'pending',
    v_reward, false, 'pending'
  )
  RETURNING * INTO v_boost;
  RETURN v_boost;
END;
$$;

CREATE OR REPLACE FUNCTION public.record_mining_boost_monetag_callback(
  p_session_id uuid,
  p_status text,
  p_event_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;
  IF p_status NOT IN ('completed', 'failed', 'unavailable') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag status');
  END IF;
  IF p_event_id IS NOT NULL AND (length(p_event_id) = 0 OR length(p_event_id) > 256) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag event id');
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status = 'completed' THEN
    RETURN jsonb_build_object('success', true, 'completed', true, 'reward', v_boost.reward_fcx);
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.monetag_status <> 'pending'
    OR v_boost.monetag_started_at IS NULL
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag is out of order for this session');
  END IF;

  IF p_status = 'completed' THEN
    UPDATE public.mining_boost_sessions
    SET adsgram_status = 'skipped',
        monetag_callback_received_at = COALESCE(monetag_callback_received_at, now()),
        monetag_event_id = COALESCE(p_event_id, monetag_event_id)
    WHERE id = p_session_id;
    SELECT public.settle_mining_boost_if_ready(p_session_id) INTO v_result;
    RETURN v_result;
  END IF;

  UPDATE public.mining_boost_sessions
  SET adsgram_status = 'skipped',
      monetag_status = p_status,
      completion_status = 'failed',
      monetag_callback_received_at = COALESCE(monetag_callback_received_at, now()),
      monetag_event_id = COALESCE(p_event_id, monetag_event_id)
  WHERE id = p_session_id;
  RETURN jsonb_build_object('success', true, 'completed', false, 'completion_status', 'failed');
END;
$$;

REVOKE ALL ON FUNCTION public.start_mining_boost_session(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_mining_boost_session(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.record_mining_boost_monetag_callback(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_mining_boost_monetag_callback(uuid, text, text) TO authenticated;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20261003170000_fail_unvalued_monetag_boost_postbacks.sql
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.settle_mining_boost_postback(
  p_session_id uuid,
  p_event_id text,
  p_reward_event_type text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_result jsonb;
BEGIN
  IF NULLIF(btrim(p_event_id), '') IS NULL OR length(p_event_id) > 256 THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag event id');
  END IF;
  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status = 'completed' THEN
    RETURN jsonb_build_object('success', true, 'completed', true, 'duplicate', true, 'reward', v_boost.reward_fcx);
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.monetag_started_at IS NULL
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag postback is not rewardable');
  END IF;

  IF p_reward_event_type IS DISTINCT FROM 'valued' THEN
    UPDATE public.mining_boost_sessions
    SET adsgram_status = 'skipped',
        monetag_status = 'failed',
        completion_status = 'failed',
        monetag_event_id = p_event_id,
        monetag_postback_received_at = COALESCE(monetag_postback_received_at, now())
    WHERE id = p_session_id;
    RETURN jsonb_build_object(
      'success', true,
      'completed', false,
      'completion_status', 'failed',
      'error', 'Monetag event was not valued'
    );
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_postback_received_at = COALESCE(monetag_postback_received_at, now()),
      monetag_event_id = COALESCE(p_event_id, monetag_event_id)
  WHERE id = p_session_id;
  SELECT public.settle_mining_boost_if_ready(p_session_id) INTO v_result;
  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.settle_mining_boost_postback(uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.settle_mining_boost_postback(uuid, text, text) TO service_role;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20261003180000_remove_mining_ad_features.sql
-- -----------------------------------------------------------------------------
UPDATE public.platform_settings
SET mining_boost_enabled = false,
    referral_qualification_requirement = CASE
      WHEN referral_qualification_requirement = 'full_mining_ads' THEN 'first_earning'
      ELSE referral_qualification_requirement
    END
WHERE id = 1;

ALTER TABLE public.platform_settings
  DROP CONSTRAINT IF EXISTS platform_settings_referral_qualification_check;
ALTER TABLE public.platform_settings
  ADD CONSTRAINT platform_settings_referral_qualification_check
  CHECK (referral_qualification_requirement IN ('first_earning', 'manual'));

DROP TRIGGER IF EXISTS mining_sessions_settle_referral ON public.mining_sessions;
DROP FUNCTION IF EXISTS public.settle_referral_after_full_mining_ads();

DROP FUNCTION IF EXISTS public.start_mining_boost_session(uuid);
DROP FUNCTION IF EXISTS public.settle_mining_boost_if_ready(uuid);
DROP FUNCTION IF EXISTS public.record_mining_boost_adsgram_result(uuid, text, text);
DROP FUNCTION IF EXISTS public.begin_mining_boost_adsgram(uuid);
DROP FUNCTION IF EXISTS public.begin_mining_boost_monetag(uuid);
DROP FUNCTION IF EXISTS public.record_mining_boost_monetag_callback(uuid, text, text);
DROP FUNCTION IF EXISTS public.settle_mining_boost_postback(uuid, text, text);
DROP FUNCTION IF EXISTS public.get_mining_boost_status(uuid);
DROP FUNCTION IF EXISTS public.verify_ad_view(uuid, text, text);
DROP FUNCTION IF EXISTS public.verify_ad_view(uuid, text);

REVOKE INSERT, UPDATE ON TABLE public.ad_views FROM PUBLIC, anon, authenticated;
REVOKE INSERT (user_id, mining_session_id, provider_order)
  ON TABLE public.ad_views FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.submit_withdrawal(
  p_user_id uuid,
  p_currency text,
  p_network text,
  p_amount numeric,
  p_address text
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_eligibility jsonb;
  v_balance numeric;
  v_currency text := upper(trim(p_currency));
  v_next_withdrawal_at timestamptz;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> p_user_id THEN
    RETURN json_build_object('success', false, 'error', 'Unauthorized withdrawal request');
  END IF;
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RETURN json_build_object('success', false, 'error', 'Withdrawal amount must be greater than zero');
  END IF;
  IF v_currency NOT IN ('USDT', 'USDC', 'TON') THEN
    RETURN json_build_object('success', false, 'error', 'Only USDT, USDC, and TON can be withdrawn. FCX must be swapped first');
  END IF;
  IF nullif(btrim(p_network), '') IS NULL OR nullif(btrim(p_address), '') IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'Network and wallet address are required');
  END IF;

  PERFORM 1 FROM public.profiles WHERE id = p_user_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Profile not found');
  END IF;

  v_eligibility := public.get_withdrawal_eligibility(p_user_id, v_currency, p_amount);
  IF COALESCE((v_eligibility->>'allowed')::boolean, false) = false THEN
    RETURN json_build_object(
      'success', false,
      'error', COALESCE(v_eligibility->>'reason', 'Withdrawal is not available'),
      'eligibility', v_eligibility
    );
  END IF;

  SELECT balance INTO v_balance
  FROM public.crypto_wallets
  WHERE user_id = p_user_id AND currency = v_currency
  FOR UPDATE;
  IF v_balance IS NULL OR v_balance < p_amount THEN
    RETURN json_build_object('success', false, 'error', 'Insufficient ' || v_currency || ' balance');
  END IF;

  UPDATE public.crypto_wallets
  SET balance = balance - p_amount,
      updated_at = now()
  WHERE user_id = p_user_id AND currency = v_currency;

  INSERT INTO public.crypto_withdrawal_requests (
    user_id, currency, network, amount, wallet_address, status
  ) VALUES (
    p_user_id, v_currency, btrim(p_network), p_amount, btrim(p_address), 'pending'
  );

  v_next_withdrawal_at := now() + interval '24 hours';
  UPDATE public.profiles
  SET next_withdrawal_available_at = v_next_withdrawal_at,
      updated_at = now()
  WHERE id = p_user_id;

  RETURN json_build_object(
    'success', true,
    'nextWithdrawalAt', v_next_withdrawal_at,
    'eligibility', jsonb_set(v_eligibility, '{nextWithdrawalAt}', to_jsonb(v_next_withdrawal_at))
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.submit_withdrawal(uuid, text, text, numeric, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_withdrawal(uuid, text, text, numeric, text) TO authenticated;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20261003190000_restore_paired_mining_ads.sql
-- -----------------------------------------------------------------------------
DROP INDEX IF EXISTS public.mining_boost_sessions_one_completed_per_mining_session_idx;

UPDATE public.platform_settings
SET mining_boost_enabled = true
WHERE id = 1
  AND COALESCE(mining_boost_reward, 0) > 0;

CREATE OR REPLACE FUNCTION public.start_mining_boost_session(p_mining_session_id uuid)
RETURNS public.mining_boost_sessions
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_mining public.mining_sessions%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_completed_count integer;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  SELECT * INTO v_mining
  FROM public.mining_sessions
  WHERE id = p_mining_session_id AND user_id = v_user_id
  FOR UPDATE;
  IF NOT FOUND OR v_mining.status <> 'active' THEN
    RAISE EXCEPTION 'Mining session is not active';
  END IF;

  SELECT * INTO v_settings
  FROM public.platform_settings
  WHERE id = 1;
  IF NOT FOUND OR NOT COALESCE(v_settings.mining_boost_enabled, false) THEN
    RAISE EXCEPTION 'Mining Boost is disabled';
  END IF;
  IF COALESCE(v_settings.mining_boost_reward, 0) <= 0 THEN
    RAISE EXCEPTION 'Mining Boost reward is not configured';
  END IF;
  IF COALESCE(v_settings.max_ads_per_session, 0) <= 0 THEN
    RAISE EXCEPTION 'Mining Boost ad limit has been reached';
  END IF;
  IF NOT COALESCE(v_settings.adsgram_enabled, false)
    OR NULLIF(btrim(COALESCE(v_settings.adsgram_block_id, '')), '') IS NULL
    OR NOT COALESCE(v_settings.monetag_enabled, false)
    OR NULLIF(btrim(COALESCE(v_settings.monetag_zone_id, '')), '') IS NULL
    OR NULLIF(btrim(COALESCE(v_settings.monetag_sdk_url, '')), '') IS NULL
  THEN
    RAISE EXCEPTION 'Configure and enable both Adsgram and Monetag in Economy settings';
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE mining_session_id = p_mining_session_id
    AND completion_status = 'pending'
  ORDER BY created_at DESC
  LIMIT 1
  FOR UPDATE;
  IF FOUND THEN
    RETURN v_boost;
  END IF;

  SELECT count(*)::integer INTO v_completed_count
  FROM public.mining_boost_sessions
  WHERE mining_session_id = p_mining_session_id
    AND completion_status = 'completed';
  IF v_completed_count >= v_settings.max_ads_per_session THEN
    RAISE EXCEPTION 'Mining Boost ad limit has been reached';
  END IF;

  INSERT INTO public.mining_boost_sessions (
    user_id, mining_session_id, adsgram_status, monetag_status,
    reward_fcx, fallback_enabled, completion_status
  ) VALUES (
    v_user_id, p_mining_session_id, 'pending', 'pending',
    v_settings.mining_boost_reward, false, 'pending'
  )
  RETURNING * INTO v_boost;
  RETURN v_boost;
END;
$$;

CREATE OR REPLACE FUNCTION public.settle_mining_boost_if_ready(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_profile public.profiles%ROWTYPE;
  v_new_balance numeric(20, 4);
BEGIN
  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status = 'completed' THEN
    RETURN jsonb_build_object('success', true, 'completed', true, 'duplicate', true, 'reward', v_boost.reward_fcx);
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.adsgram_status <> 'completed'
    OR v_boost.monetag_started_at IS NULL
    OR v_boost.monetag_callback_received_at IS NULL
    OR v_boost.monetag_status <> 'pending'
  THEN
    RETURN jsonb_build_object('success', true, 'completed', false, 'message', 'Monetag completion verification is pending');
  END IF;

  SELECT * INTO v_profile
  FROM public.profiles
  WHERE id = v_boost.user_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Profile not found');
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_status = 'completed',
      completion_status = 'completed',
      completed_at = now()
  WHERE id = v_boost.id
    AND completion_status = 'pending';
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session was already settled');
  END IF;

  UPDATE public.profiles
  SET earned_balance = COALESCE(earned_balance, 0) + v_boost.reward_fcx,
      total_earned = COALESCE(total_earned, 0) + v_boost.reward_fcx,
      updated_at = now()
  WHERE id = v_boost.user_id
  RETURNING earned_balance INTO v_new_balance;

  INSERT INTO public.transactions (
    user_id, type, amount, balance_after, balance_type, description, reference_id, metadata
  ) VALUES (
    v_boost.user_id, 'mining', v_boost.reward_fcx, v_new_balance, 'earned',
    'Adsgram and Monetag mining boost reward', v_boost.id::text,
    jsonb_build_object(
      'mining_session_id', v_boost.mining_session_id,
      'adsgram_status', 'completed',
      'monetag_status', 'completed',
      'completion_status', 'completed'
    )
  );

  RETURN jsonb_build_object(
    'success', true, 'completed', true,
    'reward', v_boost.reward_fcx, 'earned_balance', v_new_balance
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.begin_mining_boost_adsgram(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;
  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status <> 'pending' OR v_boost.adsgram_status <> 'pending' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Adsgram is not ready for this session');
  END IF;
  IF v_boost.adsgram_started_at IS NOT NULL THEN
    RETURN jsonb_build_object('success', true, 'started', false);
  END IF;

  UPDATE public.mining_boost_sessions
  SET adsgram_started_at = now()
  WHERE id = p_session_id;
  RETURN jsonb_build_object('success', true, 'started', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.record_mining_boost_adsgram_result(
  p_session_id uuid,
  p_status text,
  p_event_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;
  IF p_status NOT IN ('completed', 'failed', 'unavailable') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Adsgram status');
  END IF;
  IF p_event_id IS NOT NULL AND (length(p_event_id) = 0 OR length(p_event_id) > 256) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Adsgram event id');
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.adsgram_status <> 'pending'
    OR v_boost.adsgram_started_at IS NULL
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Adsgram result cannot be replayed');
  END IF;

  UPDATE public.mining_boost_sessions
  SET adsgram_status = p_status,
      adsgram_event_id = p_event_id,
      monetag_status = CASE WHEN p_status = 'completed' THEN 'pending' ELSE 'skipped' END,
      completion_status = CASE WHEN p_status = 'completed' THEN 'pending' ELSE 'failed' END
  WHERE id = p_session_id
  RETURNING * INTO v_boost;

  RETURN jsonb_build_object(
    'success', true,
    'adsgram_status', v_boost.adsgram_status,
    'monetag_status', v_boost.monetag_status,
    'fallback_enabled', false,
    'completion_status', v_boost.completion_status
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.begin_mining_boost_monetag(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;
  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.adsgram_status <> 'completed'
    OR v_boost.monetag_status <> 'pending'
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag is not ready for this session');
  END IF;
  IF v_boost.monetag_started_at IS NOT NULL THEN
    RETURN jsonb_build_object('success', true, 'started', false);
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_started_at = now()
  WHERE id = p_session_id;
  RETURN jsonb_build_object('success', true, 'started', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.record_mining_boost_monetag_callback(
  p_session_id uuid,
  p_status text,
  p_event_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;
  IF p_status NOT IN ('completed', 'failed', 'unavailable') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag status');
  END IF;
  IF p_event_id IS NOT NULL AND (length(p_event_id) = 0 OR length(p_event_id) > 256) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag event id');
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status = 'completed' THEN
    RETURN jsonb_build_object('success', true, 'completed', true, 'reward', v_boost.reward_fcx);
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.adsgram_status <> 'completed'
    OR v_boost.monetag_status <> 'pending'
    OR v_boost.monetag_started_at IS NULL
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag is out of order for this session');
  END IF;

  IF p_status = 'completed' THEN
    UPDATE public.mining_boost_sessions
    SET monetag_callback_received_at = COALESCE(monetag_callback_received_at, now()),
        monetag_event_id = COALESCE(p_event_id, monetag_event_id)
    WHERE id = p_session_id;
    SELECT public.settle_mining_boost_if_ready(p_session_id) INTO v_result;
    RETURN v_result;
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_status = p_status,
      completion_status = 'failed',
      monetag_event_id = COALESCE(p_event_id, monetag_event_id)
  WHERE id = p_session_id;
  RETURN jsonb_build_object('success', true, 'completed', false, 'completion_status', 'failed');
END;
$$;

CREATE OR REPLACE FUNCTION public.settle_mining_boost_postback(
  p_session_id uuid,
  p_event_id text,
  p_reward_event_type text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_result jsonb;
BEGIN
  IF NULLIF(btrim(p_event_id), '') IS NULL OR length(p_event_id) > 256 THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag event id');
  END IF;
  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status = 'completed' THEN
    RETURN jsonb_build_object('success', true, 'completed', true, 'duplicate', true, 'reward', v_boost.reward_fcx);
  END IF;
  IF v_boost.completion_status <> 'pending' OR v_boost.monetag_started_at IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag postback is not rewardable');
  END IF;
  IF p_reward_event_type IS DISTINCT FROM 'valued' THEN
    UPDATE public.mining_boost_sessions
    SET monetag_status = 'failed',
        completion_status = 'failed',
        monetag_event_id = p_event_id,
        monetag_postback_received_at = COALESCE(monetag_postback_received_at, now())
    WHERE id = p_session_id;
    RETURN jsonb_build_object('success', true, 'completed', false, 'completion_status', 'failed');
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_postback_received_at = COALESCE(monetag_postback_received_at, now()),
      monetag_event_id = COALESCE(p_event_id, monetag_event_id)
  WHERE id = p_session_id;
  SELECT public.settle_mining_boost_if_ready(p_session_id) INTO v_result;
  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.start_mining_boost_session(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_mining_boost_session(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.settle_mining_boost_if_ready(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.begin_mining_boost_adsgram(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.begin_mining_boost_adsgram(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.record_mining_boost_adsgram_result(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_mining_boost_adsgram_result(uuid, text, text) TO authenticated;
REVOKE ALL ON FUNCTION public.begin_mining_boost_monetag(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.begin_mining_boost_monetag(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.record_mining_boost_monetag_callback(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_mining_boost_monetag_callback(uuid, text, text) TO authenticated;
REVOKE ALL ON FUNCTION public.settle_mining_boost_postback(uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.settle_mining_boost_postback(uuid, text, text) TO service_role;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20261003200000_retry_stale_adsgram_boost.sql
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.begin_mining_boost_adsgram(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;
  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status <> 'pending' OR v_boost.adsgram_status <> 'pending' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Adsgram is not ready for this session');
  END IF;
  IF v_boost.adsgram_started_at IS NOT NULL
    AND v_boost.adsgram_started_at > now() - interval '2 minutes'
  THEN
    RETURN jsonb_build_object('success', true, 'started', false, 'retry_after', v_boost.adsgram_started_at + interval '2 minutes');
  END IF;

  UPDATE public.mining_boost_sessions
  SET adsgram_started_at = now()
  WHERE id = p_session_id;
  RETURN jsonb_build_object('success', true, 'started', true, 'resumed', v_boost.adsgram_started_at IS NOT NULL);
END;
$$;

REVOKE ALL ON FUNCTION public.begin_mining_boost_adsgram(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.begin_mining_boost_adsgram(uuid) TO authenticated;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20261004100000_settle_mining_boost_on_monetag_completion.sql
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.settle_mining_boost_if_ready(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_profile public.profiles%ROWTYPE;
  v_new_balance numeric(20, 4);
BEGIN
  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status = 'completed' THEN
    RETURN jsonb_build_object('success', true, 'completed', true, 'duplicate', true, 'reward', v_boost.reward_fcx);
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.adsgram_status <> 'completed'
    OR v_boost.monetag_started_at IS NULL
    OR v_boost.monetag_callback_received_at IS NULL
    OR v_boost.monetag_status <> 'pending'
  THEN
    RETURN jsonb_build_object('success', true, 'completed', false, 'message', 'Monetag completion callback is pending');
  END IF;

  SELECT * INTO v_profile
  FROM public.profiles
  WHERE id = v_boost.user_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Profile not found');
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_status = 'completed',
      completion_status = 'completed',
      completed_at = now()
  WHERE id = v_boost.id
    AND completion_status = 'pending';
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session was already settled');
  END IF;

  UPDATE public.profiles
  SET earned_balance = COALESCE(earned_balance, 0) + v_boost.reward_fcx,
      total_earned = COALESCE(total_earned, 0) + v_boost.reward_fcx,
      updated_at = now()
  WHERE id = v_boost.user_id
  RETURNING earned_balance INTO v_new_balance;

  INSERT INTO public.transactions (
    user_id, type, amount, balance_after, balance_type, description, reference_id, metadata
  ) VALUES (
    v_boost.user_id, 'mining', v_boost.reward_fcx, v_new_balance, 'earned',
    'Adsgram and Monetag mining boost reward', v_boost.id::text,
    jsonb_build_object(
      'mining_session_id', v_boost.mining_session_id,
      'adsgram_status', 'completed',
      'monetag_status', 'completed',
      'completion_status', 'completed'
    )
  );

  RETURN jsonb_build_object(
    'success', true,
    'completed', true,
    'reward', v_boost.reward_fcx,
    'earned_balance', v_new_balance
  );
END;
$$;

REVOKE ALL ON FUNCTION public.settle_mining_boost_if_ready(uuid) FROM PUBLIC, anon, authenticated;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20261004110000_retry_and_settle_monetag_boost.sql
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.begin_mining_boost_monetag(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.adsgram_status <> 'completed'
    OR v_boost.monetag_status <> 'pending'
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag is not ready for this session');
  END IF;
  IF v_boost.monetag_callback_received_at IS NOT NULL THEN
    RETURN jsonb_build_object('success', true, 'started', false, 'completion_recorded', true);
  END IF;
  IF v_boost.monetag_started_at IS NOT NULL
    AND v_boost.monetag_started_at > now() - interval '2 minutes'
  THEN
    RETURN jsonb_build_object(
      'success', true,
      'started', false,
      'retry_after', v_boost.monetag_started_at + interval '2 minutes'
    );
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_started_at = now()
  WHERE id = p_session_id;
  RETURN jsonb_build_object(
    'success', true,
    'started', true,
    'resumed', v_boost.monetag_started_at IS NOT NULL
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.record_mining_boost_monetag_callback(
  p_session_id uuid,
  p_status text,
  p_event_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;
  IF p_status NOT IN ('completed', 'failed', 'unavailable') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag status');
  END IF;
  IF p_event_id IS NOT NULL AND (length(p_event_id) = 0 OR length(p_event_id) > 256) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag event id');
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status = 'completed' THEN
    RETURN jsonb_build_object('success', true, 'completed', true, 'duplicate', true, 'reward', v_boost.reward_fcx);
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.adsgram_status <> 'completed'
    OR v_boost.monetag_status <> 'pending'
    OR v_boost.monetag_started_at IS NULL
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag is out of order for this session');
  END IF;

  IF p_status = 'completed' THEN
    UPDATE public.mining_boost_sessions
    SET monetag_callback_received_at = COALESCE(monetag_callback_received_at, now()),
        monetag_event_id = COALESCE(p_event_id, monetag_event_id)
    WHERE id = p_session_id;
    SELECT public.settle_mining_boost_if_ready(p_session_id) INTO v_result;
    RETURN v_result;
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_status = p_status,
      completion_status = 'failed',
      monetag_event_id = COALESCE(p_event_id, monetag_event_id)
  WHERE id = p_session_id;
  RETURN jsonb_build_object('success', true, 'completed', false, 'completion_status', 'failed');
END;
$$;

REVOKE ALL ON FUNCTION public.begin_mining_boost_monetag(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.begin_mining_boost_monetag(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.record_mining_boost_monetag_callback(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_mining_boost_monetag_callback(uuid, text, text) TO authenticated;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20261004120000_start_next_mining_boost_pair.sql
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.start_mining_boost_session(p_mining_session_id uuid)
RETURNS public.mining_boost_sessions
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_mining public.mining_sessions%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_completed_count integer;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  SELECT * INTO v_mining
  FROM public.mining_sessions
  WHERE id = p_mining_session_id AND user_id = v_user_id
  FOR UPDATE;
  IF NOT FOUND OR v_mining.status <> 'active' THEN
    RAISE EXCEPTION 'Mining session is not active';
  END IF;

  SELECT * INTO v_settings
  FROM public.platform_settings
  WHERE id = 1;
  IF NOT FOUND OR NOT COALESCE(v_settings.mining_boost_enabled, false) THEN
    RAISE EXCEPTION 'Mining Boost is disabled';
  END IF;
  IF COALESCE(v_settings.mining_boost_reward, 0) <= 0 THEN
    RAISE EXCEPTION 'Mining Boost reward is not configured';
  END IF;
  IF COALESCE(v_settings.max_ads_per_session, 0) <= 0 THEN
    RAISE EXCEPTION 'Mining Boost ad limit has been reached';
  END IF;
  IF NOT COALESCE(v_settings.adsgram_enabled, false)
    OR NULLIF(btrim(COALESCE(v_settings.adsgram_block_id, '')), '') IS NULL
    OR NOT COALESCE(v_settings.monetag_enabled, false)
    OR NULLIF(btrim(COALESCE(v_settings.monetag_zone_id, '')), '') IS NULL
    OR NULLIF(btrim(COALESCE(v_settings.monetag_sdk_url, '')), '') IS NULL
  THEN
    RAISE EXCEPTION 'Configure and enable both Adsgram and Monetag in Economy settings';
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE mining_session_id = p_mining_session_id
    AND completion_status = 'pending'
  ORDER BY created_at DESC
  LIMIT 1
  FOR UPDATE;
  IF FOUND THEN
    RETURN v_boost;
  END IF;

  SELECT count(*)::integer INTO v_completed_count
  FROM public.mining_boost_sessions
  WHERE mining_session_id = p_mining_session_id
    AND completion_status = 'completed';
  IF v_completed_count >= v_settings.max_ads_per_session THEN
    RAISE EXCEPTION 'Mining Boost ad limit has been reached';
  END IF;

  INSERT INTO public.mining_boost_sessions (
    user_id, mining_session_id, adsgram_status, monetag_status,
    reward_fcx, fallback_enabled, completion_status
  ) VALUES (
    v_user_id, p_mining_session_id, 'pending', 'pending',
    v_settings.mining_boost_reward, false, 'pending'
  )
  RETURNING * INTO v_boost;
  RETURN v_boost;
END;
$$;

REVOKE ALL ON FUNCTION public.start_mining_boost_session(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_mining_boost_session(uuid) TO authenticated;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20261004130000_atomic_monetag_mining_boost_credit.sql
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.record_mining_boost_monetag_callback(
  p_session_id uuid,
  p_status text,
  p_event_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_new_balance numeric(20, 4);
BEGIN
  IF v_user_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;
  IF p_status IS NULL OR p_status NOT IN ('completed', 'failed', 'unavailable') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag status');
  END IF;
  IF p_event_id IS NOT NULL AND (length(p_event_id) = 0 OR length(p_event_id) > 256) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag event id');
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = v_user_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status = 'completed' THEN
    RETURN jsonb_build_object(
      'success', true,
      'completed', true,
      'duplicate', true,
      'reward', v_boost.reward_fcx
    );
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.adsgram_status <> 'completed'
    OR v_boost.monetag_status <> 'pending'
    OR v_boost.monetag_started_at IS NULL
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag is out of order for this session');
  END IF;

  IF p_status <> 'completed' THEN
    UPDATE public.mining_boost_sessions
    SET monetag_status = p_status,
        completion_status = 'failed',
        monetag_event_id = COALESCE(p_event_id, monetag_event_id)
    WHERE id = p_session_id;
    RETURN jsonb_build_object('success', true, 'completed', false, 'completion_status', 'failed');
  END IF;

  PERFORM 1
  FROM public.profiles
  WHERE id = v_boost.user_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Profile not found');
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_status = 'completed',
      completion_status = 'completed',
      monetag_callback_received_at = COALESCE(monetag_callback_received_at, now()),
      monetag_event_id = COALESCE(p_event_id, monetag_event_id),
      completed_at = now()
  WHERE id = p_session_id
    AND completion_status = 'pending';
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session was already settled');
  END IF;

  UPDATE public.profiles
  SET earned_balance = COALESCE(earned_balance, 0) + v_boost.reward_fcx,
      total_earned = COALESCE(total_earned, 0) + v_boost.reward_fcx,
      updated_at = now()
  WHERE id = v_boost.user_id
  RETURNING earned_balance INTO v_new_balance;

  INSERT INTO public.transactions (
    user_id, type, amount, balance_after, balance_type, description, reference_id, metadata
  ) VALUES (
    v_boost.user_id, 'mining', v_boost.reward_fcx, v_new_balance, 'earned',
    'Adsgram and Monetag mining boost reward', v_boost.id::text,
    jsonb_build_object(
      'mining_session_id', v_boost.mining_session_id,
      'adsgram_status', 'completed',
      'monetag_status', 'completed',
      'completion_status', 'completed'
    )
  );

  RETURN jsonb_build_object(
    'success', true,
    'completed', true,
    'reward', v_boost.reward_fcx,
    'earned_balance', v_new_balance
  );
END;
$$;

REVOKE ALL ON FUNCTION public.record_mining_boost_monetag_callback(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_mining_boost_monetag_callback(uuid, text, text) TO authenticated;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20261004140000_tighten_mining_boost_settlement.sql
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.begin_mining_boost_monetag(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_boost public.mining_boost_sessions%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.adsgram_status <> 'completed'
    OR v_boost.adsgram_started_at IS NULL
    OR v_boost.monetag_status <> 'pending'
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag is not ready for this session');
  END IF;
  IF v_boost.monetag_callback_received_at IS NOT NULL THEN
    RETURN jsonb_build_object('success', true, 'started', false, 'completion_recorded', true);
  END IF;
  IF v_boost.monetag_started_at IS NOT NULL
    AND v_boost.monetag_started_at > now() - interval '2 minutes'
  THEN
    RETURN jsonb_build_object(
      'success', true,
      'started', false,
      'retry_after', v_boost.monetag_started_at + interval '2 minutes'
    );
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_started_at = now()
  WHERE id = p_session_id;
  RETURN jsonb_build_object(
    'success', true,
    'started', true,
    'resumed', v_boost.monetag_started_at IS NOT NULL
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.record_mining_boost_monetag_callback(
  p_session_id uuid,
  p_status text,
  p_event_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_new_balance numeric(20, 4);
BEGIN
  IF v_user_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;
  IF p_status IS NULL OR p_status NOT IN ('completed', 'failed', 'unavailable') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag status');
  END IF;
  IF p_event_id IS NOT NULL AND (length(p_event_id) = 0 OR length(p_event_id) > 256) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag event id');
  END IF;
  IF p_status = 'completed' AND p_event_id IS DISTINCT FROM p_session_id::text THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag completion is not bound to this session');
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = v_user_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF p_event_id IS NOT NULL AND p_event_id <> v_boost.id::text THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag event does not match this session');
  END IF;
  IF v_boost.completion_status = 'completed' THEN
    RETURN jsonb_build_object(
      'success', true,
      'completed', true,
      'duplicate', true,
      'reward', v_boost.reward_fcx
    );
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.adsgram_status <> 'completed'
    OR v_boost.adsgram_started_at IS NULL
    OR v_boost.monetag_status <> 'pending'
    OR v_boost.monetag_started_at IS NULL
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag is out of order for this session');
  END IF;

  IF p_status <> 'completed' THEN
    UPDATE public.mining_boost_sessions
    SET monetag_status = p_status,
        completion_status = 'failed',
        monetag_event_id = COALESCE(p_event_id, monetag_event_id)
    WHERE id = p_session_id;
    RETURN jsonb_build_object('success', true, 'completed', false, 'completion_status', 'failed');
  END IF;

  PERFORM 1
  FROM public.profiles
  WHERE id = v_boost.user_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Profile not found');
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_status = 'completed',
      completion_status = 'completed',
      monetag_callback_received_at = COALESCE(monetag_callback_received_at, now()),
      monetag_event_id = p_event_id,
      completed_at = now()
  WHERE id = p_session_id
    AND completion_status = 'pending';
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session was already settled');
  END IF;

  UPDATE public.profiles
  SET earned_balance = COALESCE(earned_balance, 0) + v_boost.reward_fcx,
      total_earned = COALESCE(total_earned, 0) + v_boost.reward_fcx,
      updated_at = now()
  WHERE id = v_boost.user_id
  RETURNING earned_balance INTO v_new_balance;

  INSERT INTO public.transactions (
    user_id, type, amount, balance_after, balance_type, description, reference_id, metadata
  ) VALUES (
    v_boost.user_id, 'mining', v_boost.reward_fcx, v_new_balance, 'earned',
    'Adsgram and Monetag mining boost reward', v_boost.id::text,
    jsonb_build_object(
      'mining_session_id', v_boost.mining_session_id,
      'adsgram_status', 'completed',
      'monetag_status', 'completed',
      'completion_status', 'completed'
    )
  );

  RETURN jsonb_build_object(
    'success', true,
    'completed', true,
    'reward', v_boost.reward_fcx,
    'earned_balance', v_new_balance
  );
END;
$$;

REVOKE ALL ON FUNCTION public.record_mining_boost_monetag_callback(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_mining_boost_monetag_callback(uuid, text, text) TO authenticated;
REVOKE ALL ON FUNCTION public.begin_mining_boost_monetag(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.begin_mining_boost_monetag(uuid) TO authenticated;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20261004150000_restore_per_ad_mining_multiplier.sql
-- -----------------------------------------------------------------------------
ALTER TABLE public.mining_boost_sessions
  ADD COLUMN IF NOT EXISTS boost_multiplier numeric(10, 4);

ALTER TABLE public.platform_settings
  DROP CONSTRAINT IF EXISTS platform_settings_mining_boost_reward_check;
ALTER TABLE public.platform_settings
  ADD CONSTRAINT platform_settings_mining_boost_reward_check
  CHECK (mining_boost_reward >= 0);

CREATE OR REPLACE FUNCTION public.start_mining_boost_session(p_mining_session_id uuid)
RETURNS public.mining_boost_sessions
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_mining public.mining_sessions%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_completed_count integer;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Unauthorized';
  END IF;

  SELECT * INTO v_mining
  FROM public.mining_sessions
  WHERE id = p_mining_session_id AND user_id = v_user_id
  FOR UPDATE;
  IF NOT FOUND OR v_mining.status <> 'active' OR v_mining.claimed_at IS NOT NULL THEN
    RAISE EXCEPTION 'Mining session is not active';
  END IF;

  SELECT * INTO v_settings
  FROM public.platform_settings
  WHERE id = 1;
  IF NOT FOUND OR NOT COALESCE(v_settings.mining_boost_enabled, false) THEN
    RAISE EXCEPTION 'Mining Boost is disabled';
  END IF;
  IF COALESCE(v_settings.ad_boost_multiplier, 0) <= 0 THEN
    RAISE EXCEPTION 'Mining Boost multiplier is not configured';
  END IF;
  IF COALESCE(v_settings.max_ads_per_session, 0) <= 0 THEN
    RAISE EXCEPTION 'Mining Boost ad limit has been reached';
  END IF;
  IF NOT COALESCE(v_settings.adsgram_enabled, false)
    OR NULLIF(btrim(COALESCE(v_settings.adsgram_block_id, '')), '') IS NULL
    OR NOT COALESCE(v_settings.monetag_enabled, false)
    OR NULLIF(btrim(COALESCE(v_settings.monetag_zone_id, '')), '') IS NULL
    OR NULLIF(btrim(COALESCE(v_settings.monetag_sdk_url, '')), '') IS NULL
  THEN
    RAISE EXCEPTION 'Configure and enable both Adsgram and Monetag in Economy settings';
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE mining_session_id = p_mining_session_id
    AND completion_status = 'pending'
  ORDER BY created_at DESC
  LIMIT 1
  FOR UPDATE;
  IF FOUND THEN
    RETURN v_boost;
  END IF;

  SELECT count(*)::integer INTO v_completed_count
  FROM public.mining_boost_sessions
  WHERE mining_session_id = p_mining_session_id
    AND completion_status = 'completed';
  IF GREATEST(COALESCE(v_mining.ads_watched, 0), v_completed_count) >= v_settings.max_ads_per_session THEN
    RAISE EXCEPTION 'Mining Boost ad limit has been reached';
  END IF;

  INSERT INTO public.mining_boost_sessions (
    user_id, mining_session_id, adsgram_status, monetag_status,
    reward_fcx, fallback_enabled, completion_status, boost_multiplier
  ) VALUES (
    v_user_id, p_mining_session_id, 'pending', 'pending',
    v_mining.base_reward * v_settings.ad_boost_multiplier,
    false, 'pending', v_settings.ad_boost_multiplier
  )
  RETURNING * INTO v_boost;

  RETURN v_boost;
END;
$$;

CREATE OR REPLACE FUNCTION public.record_mining_boost_monetag_callback(
  p_session_id uuid,
  p_status text,
  p_event_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_boost public.mining_boost_sessions%ROWTYPE;
  v_mining public.mining_sessions%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_new_balance numeric(20, 4);
  v_new_multiplier numeric(10, 4);
  v_completed_count integer;
BEGIN
  IF v_user_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;
  IF p_status IS NULL OR p_status NOT IN ('completed', 'failed', 'unavailable') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag status');
  END IF;
  IF p_event_id IS NOT NULL AND (length(p_event_id) = 0 OR length(p_event_id) > 256) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid Monetag event id');
  END IF;
  IF p_status = 'completed' AND p_event_id IS DISTINCT FROM p_session_id::text THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag completion is not bound to this session');
  END IF;

  SELECT * INTO v_boost
  FROM public.mining_boost_sessions
  WHERE id = p_session_id AND user_id = v_user_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
  END IF;
  IF p_event_id IS NOT NULL AND p_event_id <> v_boost.id::text THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag event does not match this session');
  END IF;
  IF v_boost.completion_status = 'completed' THEN
    RETURN jsonb_build_object(
      'success', true,
      'completed', true,
      'duplicate', true,
      'reward', v_boost.reward_fcx,
      'credited_to', CASE WHEN v_boost.boost_multiplier IS NULL THEN 'earned_balance' ELSE 'mining_reward' END
    );
  END IF;
  IF v_boost.completion_status <> 'pending'
    OR v_boost.adsgram_status <> 'completed'
    OR v_boost.adsgram_started_at IS NULL
    OR v_boost.monetag_status <> 'pending'
    OR v_boost.monetag_started_at IS NULL
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Monetag is out of order for this session');
  END IF;

  IF p_status <> 'completed' THEN
    UPDATE public.mining_boost_sessions
    SET monetag_status = p_status,
        completion_status = 'failed',
        monetag_event_id = COALESCE(p_event_id, monetag_event_id)
    WHERE id = p_session_id
      AND completion_status = 'pending'
      AND monetag_status = 'pending';
    IF NOT FOUND THEN
      RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session was already settled');
    END IF;
    RETURN jsonb_build_object('success', true, 'completed', false, 'completion_status', 'failed');
  END IF;

  IF v_boost.boost_multiplier IS NOT NULL THEN
    SELECT * INTO v_mining
    FROM public.mining_sessions
    WHERE id = v_boost.mining_session_id AND user_id = v_user_id
    FOR UPDATE;
    IF NOT FOUND OR v_mining.status <> 'active' OR v_mining.claimed_at IS NOT NULL THEN
      RETURN jsonb_build_object('success', false, 'error', 'Mining session is no longer active');
    END IF;

    SELECT * INTO v_boost
    FROM public.mining_boost_sessions
    WHERE id = p_session_id AND user_id = v_user_id
    FOR UPDATE;
    IF NOT FOUND THEN
      RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session not found');
    END IF;
    IF v_boost.completion_status = 'completed' THEN
      RETURN jsonb_build_object(
        'success', true,
        'completed', true,
        'duplicate', true,
        'reward', v_boost.reward_fcx,
        'credited_to', 'mining_reward'
      );
    END IF;
    IF v_boost.completion_status <> 'pending'
      OR v_boost.adsgram_status <> 'completed'
      OR v_boost.monetag_status <> 'pending'
      OR v_boost.monetag_started_at IS NULL
    THEN
      RETURN jsonb_build_object('success', false, 'error', 'Monetag is out of order for this session');
    END IF;

    SELECT * INTO v_settings
    FROM public.platform_settings
    WHERE id = 1;
    IF NOT FOUND OR v_boost.boost_multiplier <= 0
      OR abs(v_boost.reward_fcx - v_mining.base_reward * v_boost.boost_multiplier) > 0.0001
    THEN
      RETURN jsonb_build_object('success', false, 'error', 'Mining Boost no longer matches its configured multiplier');
    END IF;

    SELECT count(*)::integer INTO v_completed_count
    FROM public.mining_boost_sessions
    WHERE mining_session_id = v_boost.mining_session_id
      AND completion_status = 'completed';
    IF GREATEST(COALESCE(v_mining.ads_watched, 0), v_completed_count) >= COALESCE(v_settings.max_ads_per_session, 0) THEN
      RETURN jsonb_build_object('success', false, 'error', 'Mining Boost ad limit has been reached');
    END IF;
  END IF;

  UPDATE public.mining_boost_sessions
  SET monetag_status = 'completed',
      completion_status = 'completed',
      monetag_callback_received_at = COALESCE(monetag_callback_received_at, now()),
      monetag_event_id = p_event_id,
      completed_at = now()
  WHERE id = p_session_id
    AND completion_status = 'pending';
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost session was already settled');
  END IF;

  -- Finish legacy fixed-reward pairs already in progress during this rollout.
  IF v_boost.boost_multiplier IS NULL THEN
    UPDATE public.profiles
    SET earned_balance = COALESCE(earned_balance, 0) + v_boost.reward_fcx,
        total_earned = COALESCE(total_earned, 0) + v_boost.reward_fcx,
        updated_at = now()
    WHERE id = v_boost.user_id
    RETURNING earned_balance INTO v_new_balance;

    IF NOT FOUND THEN
      RETURN jsonb_build_object('success', false, 'error', 'Profile not found');
    END IF;

    INSERT INTO public.transactions (
      user_id, type, amount, balance_after, balance_type, description, reference_id, metadata
    ) VALUES (
      v_boost.user_id, 'mining', v_boost.reward_fcx, v_new_balance, 'earned',
      'Adsgram and Monetag mining boost reward', v_boost.id::text,
      jsonb_build_object(
        'mining_session_id', v_boost.mining_session_id,
        'adsgram_status', 'completed',
        'monetag_status', 'completed',
        'completion_status', 'completed'
      )
    );

    RETURN jsonb_build_object(
      'success', true,
      'completed', true,
      'reward', v_boost.reward_fcx,
      'earned_balance', v_new_balance,
      'credited_to', 'earned_balance'
    );
  END IF;

  v_new_multiplier := v_mining.boost_multiplier + v_boost.boost_multiplier;
  UPDATE public.mining_sessions
  SET ads_watched = ads_watched + 1,
      boost_multiplier = v_new_multiplier,
      total_reward = base_reward * v_new_multiplier
  WHERE id = v_mining.id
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

  RETURN jsonb_build_object(
    'success', true,
    'completed', true,
    'reward', v_boost.reward_fcx,
    'boost_multiplier', v_boost.boost_multiplier,
    'total_reward', v_mining.base_reward * v_new_multiplier,
    'credited_to', 'mining_reward'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.start_mining_boost_session(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_mining_boost_session(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.record_mining_boost_monetag_callback(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_mining_boost_monetag_callback(uuid, text, text) TO authenticated;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20261004160000_restore_ad_view_mining_boost.sql
-- -----------------------------------------------------------------------------
ALTER TABLE public.ad_views
  ADD COLUMN IF NOT EXISTS completion_count integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS completion_provider text,
  ADD COLUMN IF NOT EXISTS completion_event_ids text[] NOT NULL DEFAULT '{}';

UPDATE public.ad_views
SET provider_order = 'adsgram_then_monetag'
WHERE NOT rewarded
  AND completion_count = 1
  AND completion_provider = 'adsgram'
  AND provider_order = 'adsgram_twice';

DROP FUNCTION IF EXISTS public.verify_ad_view(uuid, text);

CREATE OR REPLACE FUNCTION public.verify_ad_view(
  p_ad_view_id uuid,
  p_provider text,
  p_event_id text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_ad public.ad_views%ROWTYPE;
  v_session public.mining_sessions%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_reward numeric(20, 4);
  v_new_multiplier numeric(10, 4);
  v_completion_count integer;
  v_expected_provider text;
BEGIN
  IF v_user_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;
  IF p_provider NOT IN ('adsgram', 'monetag') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid provider');
  END IF;
  IF p_event_id IS NULL OR length(p_event_id) = 0 OR length(p_event_id) > 256 THEN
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
      'success', true,
      'rewarded', true,
      'reward', v_ad.reward_amount,
      'duplicate', true
    );
  END IF;
  IF v_ad.mining_session_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining session required');
  END IF;
  IF v_ad.provider_order IS DISTINCT FROM 'adsgram_then_monetag' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid mining boost ad sequence');
  END IF;
  IF p_event_id = ANY(COALESCE(v_ad.completion_event_ids, '{}'::text[])) THEN
    RETURN jsonb_build_object(
      'success', true,
      'rewarded', false,
      'message', 'Ad event already verified'
    );
  END IF;
  IF COALESCE(v_ad.completion_count, 0) >= 2 THEN
    RETURN jsonb_build_object('success', false, 'error', 'Both ads in this pair were already verified');
  END IF;

  v_expected_provider := CASE COALESCE(v_ad.completion_count, 0)
    WHEN 0 THEN 'adsgram'
    WHEN 1 THEN 'monetag'
    ELSE NULL
  END;
  IF p_provider IS DISTINCT FROM v_expected_provider THEN
    RETURN jsonb_build_object(
      'success', false,
      'error', CASE
        WHEN v_expected_provider = 'monetag' THEN 'Adsgram must complete before Monetag'
        ELSE 'Adsgram must be the first provider in a mining boost pair'
      END
    );
  END IF;

  SELECT * INTO v_settings
  FROM public.platform_settings
  WHERE id = 1;
  IF NOT FOUND OR NOT COALESCE(v_settings.mining_boost_enabled, false) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost is disabled');
  END IF;
  IF NOT COALESCE(v_settings.adsgram_enabled, false)
    OR NULLIF(btrim(COALESCE(v_settings.adsgram_block_id, '')), '') IS NULL
    OR NOT COALESCE(v_settings.monetag_enabled, false)
    OR NULLIF(btrim(COALESCE(v_settings.monetag_zone_id, '')), '') IS NULL
    OR NULLIF(btrim(COALESCE(v_settings.monetag_sdk_url, '')), '') IS NULL
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Adsgram and Monetag must both be enabled and configured');
  END IF;
  IF COALESCE(v_settings.ad_boost_multiplier, 0) < 1
    OR v_settings.ad_boost_multiplier > 100
    OR COALESCE(v_settings.max_ads_per_session, 0) <= 0
  THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining Boost is not configured');
  END IF;

  SELECT * INTO v_session
  FROM public.mining_sessions
  WHERE id = v_ad.mining_session_id AND user_id = v_user_id
  FOR UPDATE;
  IF NOT FOUND OR v_session.status <> 'active' OR v_session.claimed_at IS NOT NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining session is not active');
  END IF;
  IF v_session.ads_watched >= v_settings.max_ads_per_session THEN
    RETURN jsonb_build_object('success', false, 'error', 'Maximum ads reached for this session');
  END IF;

  v_completion_count := COALESCE(v_ad.completion_count, 0) + 1;
  UPDATE public.ad_views
  SET completion_count = v_completion_count,
      completion_provider = p_provider,
      completion_event_ids = array_append(COALESCE(completion_event_ids, '{}'::text[]), p_event_id),
      adsgram_verified = adsgram_verified OR p_provider = 'adsgram',
      monetag_verified = monetag_verified OR p_provider = 'monetag'
  WHERE id = p_ad_view_id;

  IF v_completion_count < 2 THEN
    RETURN jsonb_build_object(
      'success', true,
      'rewarded', false,
      'completion_count', v_completion_count,
      'message', 'Ad 1 of 2 verified'
    );
  END IF;

  v_reward := v_session.base_reward * v_settings.ad_boost_multiplier;
  v_new_multiplier := v_session.boost_multiplier + v_settings.ad_boost_multiplier;
  IF v_session.base_reward <= 0 OR v_session.boost_multiplier < 1 OR v_reward <= 0 THEN
    RAISE EXCEPTION 'Mining reward configuration is invalid';
  END IF;

  UPDATE public.ad_views
  SET rewarded = true,
      reward_amount = v_reward,
      verified_at = now()
  WHERE id = p_ad_view_id AND NOT rewarded;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Ad pair was already rewarded');
  END IF;

  UPDATE public.mining_sessions
  SET ads_watched = ads_watched + 1,
      boost_multiplier = v_new_multiplier,
      total_reward = base_reward * v_new_multiplier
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
    'success', true,
    'rewarded', true,
    'completion_count', 2,
    'reward', v_reward,
    'boost_multiplier', v_settings.ad_boost_multiplier,
    'total_reward', v_session.base_reward * v_new_multiplier
  );
END;
$$;

REVOKE INSERT, UPDATE ON TABLE public.ad_views FROM PUBLIC, anon, authenticated;
GRANT INSERT (user_id, mining_session_id, provider_order) ON TABLE public.ad_views TO authenticated;
REVOKE ALL ON FUNCTION public.verify_ad_view(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.verify_ad_view(uuid, text, text) TO authenticated;
REVOKE ALL ON FUNCTION public.start_mining_boost_session(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.begin_mining_boost_adsgram(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.record_mining_boost_adsgram_result(uuid, text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.begin_mining_boost_monetag(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.record_mining_boost_monetag_callback(uuid, text, text) FROM PUBLIC, anon, authenticated;

NOTIFY pgrst, 'reload schema';


-- -----------------------------------------------------------------------------
-- 20261004170000_restore_withdrawal_mining_session_check.sql
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_mining_boost_status(p_user_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
STABLE
SET search_path = public
AS $$
DECLARE
  v_max_ads integer;
  v_completed_ads integer := 0;
  v_session public.mining_sessions%ROWTYPE;
  v_last_boost_at timestamptz;
  v_started_today boolean := false;
  v_boosted_today boolean := false;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> p_user_id THEN
    RETURN jsonb_build_object('completed', false, 'error', 'Unauthorized request');
  END IF;

  SELECT COALESCE(max_ads_per_session, 0)
  INTO v_max_ads
  FROM public.platform_settings
  WHERE id = 1;

  SELECT *
  INTO v_session
  FROM public.mining_sessions
  WHERE user_id = p_user_id
  ORDER BY started_at DESC
  LIMIT 1;

  IF FOUND THEN
    v_started_today := v_session.started_at >= date_trunc('day', now());

    SELECT
      GREATEST(
        COALESCE(v_session.ads_watched, 0),
        (count(*) FILTER (WHERE rewarded))::integer
      ),
      max(verified_at) FILTER (WHERE rewarded)
    INTO v_completed_ads, v_last_boost_at
    FROM public.ad_views
    WHERE mining_session_id = v_session.id;

    v_boosted_today := v_last_boost_at >= date_trunc('day', now());
  END IF;

  RETURN jsonb_build_object(
    'completed',
      COALESCE(v_max_ads, 0) = 0
      OR (
        COALESCE(v_completed_ads, 0) >= COALESCE(v_max_ads, 0)
        AND (v_started_today OR v_boosted_today)
      ),
    'requiredAds', COALESCE(v_max_ads, 0),
    'completedAds', COALESCE(v_completed_ads, 0),
    'sessionId', v_session.id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_mining_boost_status(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_mining_boost_status(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.submit_withdrawal(
  p_user_id uuid,
  p_currency text,
  p_network text,
  p_amount numeric,
  p_address text
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
  v_eligibility jsonb;
  v_mining_status jsonb;
  v_balance numeric;
  v_currency text := upper(trim(p_currency));
  v_next_withdrawal_at timestamptz;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> p_user_id THEN
    RETURN json_build_object('success', false, 'error', 'Unauthorized withdrawal request');
  END IF;
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RETURN json_build_object('success', false, 'error', 'Withdrawal amount must be greater than zero');
  END IF;
  IF v_currency NOT IN ('USDT', 'USDC', 'TON') THEN
    RETURN json_build_object('success', false, 'error', 'Only USDT, USDC, and TON can be withdrawn. FCX must be swapped first');
  END IF;
  IF nullif(btrim(p_network), '') IS NULL OR nullif(btrim(p_address), '') IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'Network and wallet address are required');
  END IF;

  PERFORM 1 FROM public.profiles WHERE id = p_user_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Profile not found');
  END IF;

  v_mining_status := public.get_mining_boost_status(p_user_id);
  IF COALESCE((v_mining_status->>'completed')::boolean, false) = false THEN
    RETURN json_build_object(
      'success', false,
      'error', 'Complete today''s mining ad boost session before withdrawing',
      'miningBoost', v_mining_status
    );
  END IF;

  v_eligibility := public.get_withdrawal_eligibility(p_user_id, v_currency, p_amount);
  IF COALESCE((v_eligibility->>'allowed')::boolean, false) = false THEN
    RETURN json_build_object(
      'success', false,
      'error', COALESCE(v_eligibility->>'reason', 'Withdrawal is not available'),
      'eligibility', v_eligibility
    );
  END IF;

  SELECT balance INTO v_balance
  FROM public.crypto_wallets
  WHERE user_id = p_user_id AND currency = v_currency
  FOR UPDATE;
  IF v_balance IS NULL OR v_balance < p_amount THEN
    RETURN json_build_object('success', false, 'error', 'Insufficient ' || v_currency || ' balance');
  END IF;

  UPDATE public.crypto_wallets
  SET balance = balance - p_amount, updated_at = now()
  WHERE user_id = p_user_id AND currency = v_currency;

  INSERT INTO public.crypto_withdrawal_requests (
    user_id, currency, network, amount, wallet_address, status
  ) VALUES (
    p_user_id, v_currency, btrim(p_network), p_amount, btrim(p_address), 'pending'
  );

  v_next_withdrawal_at := now() + interval '24 hours';
  UPDATE public.profiles
  SET next_withdrawal_available_at = v_next_withdrawal_at,
      updated_at = now()
  WHERE id = p_user_id;

  RETURN json_build_object(
    'success', true,
    'nextWithdrawalAt', v_next_withdrawal_at,
    'eligibility', jsonb_set(v_eligibility, '{nextWithdrawalAt}', to_jsonb(v_next_withdrawal_at))
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.submit_withdrawal(uuid, text, text, numeric, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_withdrawal(uuid, text, text, numeric, text) TO authenticated;

NOTIFY pgrst, 'reload schema';

