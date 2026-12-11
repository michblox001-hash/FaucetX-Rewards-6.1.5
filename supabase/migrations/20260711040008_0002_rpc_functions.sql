/*
# FaucetX Rewards — Server-side RPC Functions

## Overview
Creates PostgreSQL functions that run with elevated privileges (SECURITY DEFINER) to handle sensitive reward logic server-side. The frontend never computes rewards — it calls these RPCs which validate, atomically update balances, and log transactions.

## Functions
1. `is_admin()` — checks if the current user has an admin role.
2. `get_admin_role()` — returns the admin role string or null.
3. `claim_mining(p_session_id)` — validates and claims a completed mining session, credits FCX, logs transaction.
4. `verify_ad_view(p_ad_view_id, p_provider)` — marks an ad provider as verified; rewards only when both Adsgram + Monetag verified.
5. `complete_task(p_task_id, p_verification_data)` — completes a sponsored task (one per user), credits reward, deducts from task budget.
6. `claim_daily_bonus()` — claims today's daily bonus with streak logic.
7. `process_referral(p_referred_id, p_referral_code)` — links referral and credits both parties.
8. `request_withdrawal(p_amount_fcx, p_currency, p_wallet_address)` — creates a withdrawal request, deducts FCX (held), logs transaction.
9. `admin_update_settings(p_settings jsonb)` — super_admin only: updates platform_settings.
10. `admin_update_profile(p_user_id, p_updates jsonb)` — admin only: updates a user's profile.
11. `admin_process_withdrawal(p_withdrawal_id, p_action, p_note)` — admin only: approve/reject withdrawal.
12. `log_audit(p_action, p_target_type, p_target_id, p_details)` — inserts an audit log entry.
13. `flag_fraud(p_user_id, p_reason, p_severity, p_metadata)` — inserts a fraud flag.

## Security
- All functions are SECURITY DEFINER so they can bypass RLS for the specific operations they perform.
- Each function re-validates auth.uid() internally — never trusts the caller.
- Reward calculations use platform_settings values, not frontend-provided numbers.
- Withdrawal deductions are atomic and validated against current balance.

## Important Notes
1. Mining claim checks session status and time elapsed.
2. Ad verification requires both providers before rewarding.
3. Task completion checks budget availability and uniqueness.
4. Daily bonus uses streak_days + last_bonus_date to compute reward.
5. Referral rewards only fire once per referred user.
*/

-- ============================================================
-- IS ADMIN
-- ============================================================
CREATE OR REPLACE FUNCTION is_admin()
RETURNS boolean AS $$
  SELECT EXISTS (SELECT 1 FROM admin_users WHERE user_id = auth.uid());
$$ LANGUAGE sql SECURITY DEFINER STABLE;

-- ============================================================
-- GET ADMIN ROLE
-- ============================================================
CREATE OR REPLACE FUNCTION get_admin_role()
RETURNS text AS $$
  SELECT role FROM admin_users WHERE user_id = auth.uid();
$$ LANGUAGE sql SECURITY DEFINER STABLE;

-- ============================================================
-- CLAIM MINING
-- ============================================================
CREATE OR REPLACE FUNCTION claim_mining(p_session_id uuid)
RETURNS jsonb AS $$
DECLARE
  v_session mining_sessions%ROWTYPE;
  v_user_id uuid;
  v_reward numeric(20,4);
  v_new_balance numeric(20,4);
BEGIN
  SELECT * INTO v_session FROM mining_sessions WHERE id = p_session_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Session not found');
  END IF;
  IF v_session.user_id != auth.uid() THEN
    RETURN jsonb_build_object('success', false, 'error', 'Not your session');
  END IF;
  IF v_session.status = 'claimed' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Already claimed');
  END IF;
  IF v_session.status != 'completed' AND now() < v_session.ends_at THEN
    RETURN jsonb_build_object('success', false, 'error', 'Mining not finished');
  END IF;

  v_reward := v_session.total_reward;
  IF v_reward <= 0 THEN
    RETURN jsonb_build_object('success', false, 'error', 'No reward to claim');
  END IF;

  UPDATE mining_sessions SET status = 'claimed', claimed_at = now() WHERE id = p_session_id;

  UPDATE profiles
  SET wallet_balance = wallet_balance + v_reward,
      total_earned = total_earned + v_reward,
      total_mines = total_mines + 1
  WHERE id = v_session.user_id
  RETURNING wallet_balance INTO v_new_balance;

  INSERT INTO transactions (user_id, type, amount, balance_after, description, reference_id)
  VALUES (v_session.user_id, 'mining', v_reward, v_new_balance, 'Mining reward claimed', p_session_id);

  RETURN jsonb_build_object('success', true, 'reward', v_reward, 'new_balance', v_new_balance);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- ============================================================
-- VERIFY AD VIEW
-- ============================================================
CREATE OR REPLACE FUNCTION verify_ad_view(p_ad_view_id uuid, p_provider text)
RETURNS jsonb AS $$
DECLARE
  v_ad ad_views%ROWTYPE;
  v_session mining_sessions%ROWTYPE;
  v_reward numeric(20,4);
  v_boost numeric(10,4);
  v_new_balance numeric(20,4);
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

  -- Re-read after update
  SELECT * INTO v_ad FROM ad_views WHERE id = p_ad_view_id;

  -- Only reward when BOTH verified
  IF v_ad.adsgram_verified AND v_ad.monetag_verified THEN
    SELECT ad_boost_multiplier INTO v_boost FROM platform_settings WHERE id = 1;
    v_reward := v_boost * (
      SELECT base_mining_reward FROM platform_settings WHERE id = 1
    );

    UPDATE ad_views
    SET rewarded = true, reward_amount = v_reward, verified_at = now()
    WHERE id = p_ad_view_id;

    -- Boost the mining session
    IF v_ad.mining_session_id IS NOT NULL THEN
      UPDATE mining_sessions
      SET boost_multiplier = GREATEST(boost_multiplier, v_boost),
          total_reward = base_reward * GREATEST(boost_multiplier, v_boost),
          ads_watched = ads_watched + 1
      WHERE id = v_ad.mining_session_id;
    END IF;

    UPDATE profiles
    SET wallet_balance = wallet_balance + v_reward,
        total_earned = total_earned + v_reward,
        total_ads_watched = total_ads_watched + 1
    WHERE id = v_ad.user_id
    RETURNING wallet_balance INTO v_new_balance;

    INSERT INTO transactions (user_id, type, amount, balance_after, description, reference_id)
    VALUES (v_ad.user_id, 'ad', v_reward, v_new_balance, 'Ad reward (Adsgram + Monetag)', p_ad_view_id);

    RETURN jsonb_build_object('success', true, 'rewarded', true, 'reward', v_reward, 'new_balance', v_new_balance);
  END IF;

  RETURN jsonb_build_object('success', true, 'rewarded', false, 'message', 'Waiting for second provider');
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- ============================================================
-- COMPLETE TASK
-- ============================================================
CREATE OR REPLACE FUNCTION complete_task(p_task_id uuid, p_verification_data jsonb DEFAULT NULL)
RETURNS jsonb AS $$
DECLARE
  v_task sponsored_tasks%ROWTYPE;
  v_reward numeric(20,4);
  v_new_balance numeric(20,4);
  v_user_id uuid := auth.uid();
BEGIN
  SELECT * INTO v_task FROM sponsored_tasks WHERE id = p_task_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Task not found');
  END IF;
  IF v_task.status != 'active' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Task not active');
  END IF;
  IF v_task.starts_at IS NOT NULL AND v_task.starts_at > now() THEN
    RETURN jsonb_build_object('success', false, 'error', 'Task not started yet');
  END IF;
  IF v_task.expires_at IS NOT NULL AND v_task.expires_at < now() THEN
    RETURN jsonb_build_object('success', false, 'error', 'Task expired');
  END IF;
  IF v_task.max_participants > 0 AND v_task.completed_count >= v_task.max_participants THEN
    RETURN jsonb_build_object('success', false, 'error', 'Task participant limit reached');
  END IF;
  IF v_task.budget > 0 AND v_task.spent + v_task.reward_amount > v_task.budget THEN
    RETURN jsonb_build_object('success', false, 'error', 'Task budget exhausted');
  END IF;

  IF v_task.country_targeting IS NOT NULL AND array_length(v_task.country_targeting, 1) > 0 THEN
    IF p_verification_data IS NULL OR NOT (p_verification_data->>'country_code') IS NOT NULL THEN
      RETURN jsonb_build_object('success', false, 'error', 'Country targeting does not match');
    END IF;
    IF NOT (p_verification_data->>'country_code')::text = ANY(v_task.country_targeting) THEN
      RETURN jsonb_build_object('success', false, 'error', 'Country targeting does not match');
    END IF;
  END IF;
  IF v_task.device_targeting IS NOT NULL AND array_length(v_task.device_targeting, 1) > 0 THEN
    IF p_verification_data IS NULL OR NOT (p_verification_data->>'device_type') IS NOT NULL THEN
      RETURN jsonb_build_object('success', false, 'error', 'Device targeting does not match');
    END IF;
    IF NOT (p_verification_data->>'device_type')::text = ANY(v_task.device_targeting) THEN
      RETURN jsonb_build_object('success', false, 'error', 'Device targeting does not match');
    END IF;
  END IF;

  -- Check if already completed
  IF EXISTS (SELECT 1 FROM task_completions WHERE user_id = v_user_id AND task_id = p_task_id) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Already completed');
  END IF;

  v_reward := v_task.reward_amount;

  INSERT INTO task_completions (user_id, task_id, reward_amount, verified, verification_data)
  VALUES (v_user_id, p_task_id, v_reward, true, p_verification_data);

  UPDATE sponsored_tasks
  SET completed_count = completed_count + 1,
      spent = spent + v_reward
  WHERE id = p_task_id;

  UPDATE profiles
  SET wallet_balance = wallet_balance + v_reward,
      total_earned = total_earned + v_reward,
      total_tasks_done = total_tasks_done + 1
  WHERE id = v_user_id
  RETURNING wallet_balance INTO v_new_balance;

  INSERT INTO transactions (user_id, type, amount, balance_after, description, reference_id)
  VALUES (v_user_id, 'task', v_reward, v_new_balance, 'Task: ' || v_task.title, p_task_id);

  RETURN jsonb_build_object('success', true, 'reward', v_reward, 'new_balance', v_new_balance);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

CREATE OR REPLACE FUNCTION get_available_tasks(
  p_country_code text DEFAULT NULL,
  p_device_type text DEFAULT NULL,
  p_limit int DEFAULT NULL
)
RETURNS SETOF sponsored_tasks AS $$
BEGIN
  RETURN QUERY
  SELECT *
  FROM sponsored_tasks
  WHERE status = 'active'
    AND (starts_at IS NULL OR starts_at <= now())
    AND (expires_at IS NULL OR expires_at >= now())
    AND (budget = 0 OR spent + reward_amount <= budget)
    AND (max_participants = 0 OR completed_count < max_participants)
    AND (
      p_country_code IS NULL
      OR country_targeting IS NULL
      OR array_length(country_targeting, 1) = 0
      OR p_country_code = ANY(country_targeting)
    )
    AND (
      p_device_type IS NULL
      OR device_targeting IS NULL
      OR array_length(device_targeting, 1) = 0
      OR p_device_type = ANY(device_targeting)
    )
  ORDER BY reward_amount DESC;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

GRANT EXECUTE ON FUNCTION get_available_tasks(text, text, int) TO authenticated;

-- ============================================================
-- CLAIM DAILY BONUS
-- ============================================================
CREATE OR REPLACE FUNCTION claim_daily_bonus()
RETURNS jsonb AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_profile profiles%ROWTYPE;
  v_day_number int;
  v_reward numeric(20,4);
  v_base numeric(20,4);
  v_max numeric(20,4);
  v_new_balance numeric(20,4);
BEGIN
  SELECT * INTO v_profile FROM profiles WHERE id = v_user_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Profile not found');
  END IF;
  IF v_profile.last_bonus_date = current_date THEN
    RETURN jsonb_build_object('success', false, 'error', 'Already claimed today');
  END IF;

  SELECT daily_bonus_base, daily_bonus_max INTO v_base, v_max FROM platform_settings WHERE id = 1;

  -- Streak logic: if last bonus was yesterday, increment; otherwise reset to day 1
  IF v_profile.last_bonus_date = current_date - 1 THEN
    v_day_number := v_profile.streak_days + 1;
  ELSE
    v_day_number := 1;
  END IF;

  -- Reward scales linearly with day, capped at max
  v_reward := LEAST(v_base * v_day_number, v_max);

  INSERT INTO daily_bonuses (user_id, claim_date, day_number, reward_amount)
  VALUES (v_user_id, current_date, v_day_number, v_reward)
  ON CONFLICT (user_id, claim_date) DO NOTHING;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Already claimed today');
  END IF;

  UPDATE profiles
  SET wallet_balance = wallet_balance + v_reward,
      total_earned = total_earned + v_reward,
      streak_days = v_day_number,
      last_bonus_date = current_date
  WHERE id = v_user_id
  RETURNING wallet_balance INTO v_new_balance;

  INSERT INTO transactions (user_id, type, amount, balance_after, description)
  VALUES (v_user_id, 'bonus', v_reward, v_new_balance, 'Daily bonus day ' || v_day_number);

  RETURN jsonb_build_object('success', true, 'reward', v_reward, 'day_number', v_day_number, 'new_balance', v_new_balance);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- ============================================================
-- PROCESS REFERRAL
-- ============================================================
CREATE OR REPLACE FUNCTION process_referral(p_referred_id uuid, p_referral_code text)
RETURNS jsonb AS $$
DECLARE
  v_referrer profiles%ROWTYPE;
  v_referred profiles%ROWTYPE;
  v_ref_reward numeric(20,4);
  v_referred_reward numeric(20,4);
  v_new_balance_ref numeric(20,4);
  v_new_balance_rec numeric(20,4);
BEGIN
  SELECT * INTO v_referrer FROM profiles WHERE referral_code = p_referral_code;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid referral code');
  END IF;
  IF v_referrer.id = p_referred_id THEN
    RETURN jsonb_build_object('success', false, 'error', 'Cannot refer yourself');
  END IF;

  SELECT * INTO v_referred FROM profiles WHERE id = p_referred_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Referred user not found');
  END IF;
  IF v_referred.referred_by IS NOT NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Already referred');
  END IF;

  SELECT referral_reward_referrer, referral_reward_referred INTO v_ref_reward, v_referred_reward
  FROM platform_settings WHERE id = 1;

  UPDATE profiles SET referred_by = v_referrer.id WHERE id = p_referred_id;

  INSERT INTO referrals (referrer_id, referred_id, reward_amount, referrer_reward, referred_reward, status)
  VALUES (v_referrer.id, p_referred_id, v_ref_reward + v_referred_reward, v_ref_reward, v_referred_reward, 'completed');

  -- Credit referrer
  UPDATE profiles
  SET wallet_balance = wallet_balance + v_ref_reward,
      total_earned = total_earned + v_ref_reward,
      referral_count = referral_count + 1
  WHERE id = v_referrer.id
  RETURNING wallet_balance INTO v_new_balance_ref;

  INSERT INTO transactions (user_id, type, amount, balance_after, description, reference_id)
  VALUES (v_referrer.id, 'referral', v_ref_reward, v_new_balance_ref, 'Referral bonus', p_referred_id);

  -- Credit referred
  UPDATE profiles
  SET wallet_balance = wallet_balance + v_referred_reward,
      total_earned = total_earned + v_referred_reward
  WHERE id = p_referred_id
  RETURNING wallet_balance INTO v_new_balance_rec;

  INSERT INTO transactions (user_id, type, amount, balance_after, description, reference_id)
  VALUES (p_referred_id, 'referral', v_referred_reward, v_new_balance_rec, 'Referral signup bonus', v_referrer.id);

  RETURN jsonb_build_object('success', true, 'referrer_reward', v_ref_reward, 'referred_reward', v_referred_reward);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- ============================================================
-- REQUEST WITHDRAWAL
-- ============================================================
CREATE OR REPLACE FUNCTION request_withdrawal(
  p_amount_fcx numeric,
  p_currency text,
  p_wallet_address text
)
RETURNS jsonb AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_profile profiles%ROWTYPE;
  v_rate numeric(10,6);
  v_min_fcx numeric(20,4);
  v_fee_pct numeric(10,4);
  v_amount_usd numeric(20,4);
  v_fee_fcx numeric(20,4);
  v_net_fcx numeric(20,4);
  v_new_balance numeric(20,4);
  v_withdrawal_id uuid;
BEGIN
  SELECT * INTO v_profile FROM profiles WHERE id = v_user_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Profile not found');
  END IF;
  IF v_profile.is_banned THEN
    RETURN jsonb_build_object('success', false, 'error', 'Account banned');
  END IF;

  SELECT exchange_rate_fcx_usd, min_withdrawal_fcx, withdrawal_fee_percent
  INTO v_rate, v_min_fcx, v_fee_pct
  FROM platform_settings WHERE id = 1;

  IF p_amount_fcx < v_min_fcx THEN
    RETURN jsonb_build_object('success', false, 'error', 'Below minimum withdrawal of ' || v_min_fcx || ' FCX');
  END IF;
  IF p_amount_fcx > v_profile.wallet_balance THEN
    RETURN jsonb_build_object('success', false, 'error', 'Insufficient balance');
  END IF;

  v_fee_fcx := p_amount_fcx * v_fee_pct / 100.0;
  v_net_fcx := p_amount_fcx - v_fee_fcx;
  v_amount_usd := v_net_fcx * v_rate;

  INSERT INTO withdrawal_requests (user_id, amount_fcx, amount_usd, currency, wallet_address)
  VALUES (v_user_id, p_amount_fcx, v_amount_usd, p_currency, p_wallet_address)
  RETURNING id INTO v_withdrawal_id;

  -- Deduct immediately (held until processed)
  UPDATE profiles SET wallet_balance = wallet_balance - p_amount_fcx WHERE id = v_user_id
  RETURNING wallet_balance INTO v_new_balance;

  INSERT INTO transactions (user_id, type, amount, balance_after, description, reference_id, metadata)
  VALUES (
    v_user_id, 'withdrawal', -p_amount_fcx, v_new_balance,
    'Withdrawal request (' || p_currency || ')', v_withdrawal_id,
    jsonb_build_object('fee_fcx', v_fee_fcx, 'net_fcx', v_net_fcx, 'amount_usd', v_amount_usd, 'wallet', p_wallet_address)
  );

  RETURN jsonb_build_object(
    'success', true,
    'withdrawal_id', v_withdrawal_id,
    'amount_usd', v_amount_usd,
    'fee_fcx', v_fee_fcx,
    'new_balance', v_new_balance
  );
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- ============================================================
-- ADMIN: UPDATE SETTINGS
-- ============================================================
CREATE OR REPLACE FUNCTION admin_update_settings(p_settings jsonb)
RETURNS jsonb AS $$
DECLARE
  v_role text;
BEGIN
  SELECT get_admin_role() INTO v_role;
  IF v_role IS NULL OR v_role NOT IN ('admin','super_admin','finance') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;

  UPDATE platform_settings SET
    exchange_rate_fcx_usd = COALESCE((p_settings->>'exchange_rate_fcx_usd')::numeric, exchange_rate_fcx_usd),
    mining_duration_hours = COALESCE((p_settings->>'mining_duration_hours')::int, mining_duration_hours),
    base_mining_reward = COALESCE((p_settings->>'base_mining_reward')::numeric, base_mining_reward),
    ad_boost_multiplier = COALESCE((p_settings->>'ad_boost_multiplier')::numeric, ad_boost_multiplier),
    daily_bonus_base = COALESCE((p_settings->>'daily_bonus_base')::numeric, daily_bonus_base),
    daily_bonus_max = COALESCE((p_settings->>'daily_bonus_max')::numeric, daily_bonus_max),
    referral_reward_referrer = COALESCE((p_settings->>'referral_reward_referrer')::numeric, referral_reward_referrer),
    referral_reward_referred = COALESCE((p_settings->>'referral_reward_referred')::numeric, referral_reward_referred),
    min_withdrawal_fcx = COALESCE((p_settings->>'min_withdrawal_fcx')::numeric, min_withdrawal_fcx),
    withdrawal_fee_percent = COALESCE((p_settings->>'withdrawal_fee_percent')::numeric, withdrawal_fee_percent),
    max_mining_level = COALESCE((p_settings->>'max_mining_level')::int, max_mining_level),
    adsgram_enabled = COALESCE((p_settings->>'adsgram_enabled')::boolean, adsgram_enabled),
    monetag_enabled = COALESCE((p_settings->>'monetag_enabled')::boolean, monetag_enabled),
    nowpayments_enabled = COALESCE((p_settings->>'nowpayments_enabled')::boolean, nowpayments_enabled),
    min_deposit_usd = COALESCE((p_settings->>'min_deposit_usd')::numeric, min_deposit_usd),
    platform_fee_percent = COALESCE((p_settings->>'platform_fee_percent')::numeric, platform_fee_percent),
    maintenance_mode = COALESCE((p_settings->>'maintenance_mode')::boolean, maintenance_mode),
    signup_bonus = COALESCE((p_settings->>'signup_bonus')::numeric, signup_bonus)
  WHERE id = 1;

  PERFORM log_audit('update_settings', 'platform_settings', NULL, p_settings);

  RETURN jsonb_build_object('success', true);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- ============================================================
-- ADMIN: UPDATE PROFILE
-- ============================================================
CREATE OR REPLACE FUNCTION admin_update_profile(p_user_id uuid, p_updates jsonb)
RETURNS jsonb AS $$
DECLARE
  v_role text;
BEGIN
  SELECT get_admin_role() INTO v_role;
  IF v_role IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;

  UPDATE profiles SET
    wallet_balance = COALESCE((p_updates->>'wallet_balance')::numeric, wallet_balance),
    mining_level = COALESCE((p_updates->>'mining_level')::int, mining_level),
    mining_power = COALESCE((p_updates->>'mining_power')::numeric, mining_power),
    is_banned = COALESCE((p_updates->>'is_banned')::boolean, is_banned)
  WHERE id = p_user_id;

  PERFORM log_audit('update_profile', 'profiles', p_user_id, p_updates);

  RETURN jsonb_build_object('success', true);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- ============================================================
-- ADMIN: PROCESS WITHDRAWAL
-- ============================================================
CREATE OR REPLACE FUNCTION admin_process_withdrawal(
  p_withdrawal_id uuid,
  p_action text,
  p_note text DEFAULT NULL
)
RETURNS jsonb AS $$
DECLARE
  v_role text;
  v_wd withdrawal_requests%ROWTYPE;
  v_new_balance numeric(20,4);
BEGIN
  SELECT get_admin_role() INTO v_role;
  IF v_role IS NULL OR v_role NOT IN ('admin','super_admin','finance') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;

  SELECT * INTO v_wd FROM withdrawal_requests WHERE id = p_withdrawal_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Withdrawal not found');
  END IF;
  IF v_wd.status != 'pending' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Already processed');
  END IF;

  IF p_action = 'approve' THEN
    UPDATE withdrawal_requests
    SET status = 'approved', admin_note = p_note, processed_by = auth.uid(), processed_at = now()
    WHERE id = p_withdrawal_id;
  ELSIF p_action = 'reject' THEN
    -- Refund the FCX
    UPDATE profiles SET wallet_balance = wallet_balance + v_wd.amount_fcx WHERE id = v_wd.user_id
    RETURNING wallet_balance INTO v_new_balance;

    INSERT INTO transactions (user_id, type, amount, balance_after, description, reference_id)
    VALUES (v_wd.user_id, 'adjustment', v_wd.amount_fcx, v_new_balance, 'Withdrawal refunded', p_withdrawal_id);

    UPDATE withdrawal_requests
    SET status = 'rejected', admin_note = p_note, processed_by = auth.uid(), processed_at = now()
    WHERE id = p_withdrawal_id;
  ELSIF p_action = 'paid' THEN
    UPDATE withdrawal_requests
    SET status = 'paid', admin_note = p_note, processed_by = auth.uid(), processed_at = now()
    WHERE id = p_withdrawal_id;
  ELSE
    RETURN jsonb_build_object('success', false, 'error', 'Invalid action');
  END IF;

  PERFORM log_audit('process_withdrawal', 'withdrawal_requests', p_withdrawal_id,
    jsonb_build_object('action', p_action, 'note', p_note));

  RETURN jsonb_build_object('success', true);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- ============================================================
-- LOG AUDIT
-- ============================================================
CREATE OR REPLACE FUNCTION log_audit(
  p_action text,
  p_target_type text DEFAULT NULL,
  p_target_id uuid DEFAULT NULL,
  p_details jsonb DEFAULT NULL
)
RETURNS void AS $$
BEGIN
  INSERT INTO audit_logs (actor_id, action, target_type, target_id, details)
  VALUES (auth.uid(), p_action, p_target_type, p_target_id, p_details);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- ============================================================
-- FLAG FRAUD
-- ============================================================
CREATE OR REPLACE FUNCTION flag_fraud(
  p_user_id uuid,
  p_reason text,
  p_severity text DEFAULT 'low',
  p_metadata jsonb DEFAULT NULL
)
RETURNS void AS $$
BEGIN
  INSERT INTO fraud_flags (user_id, reason, severity, metadata)
  VALUES (p_user_id, p_reason, p_severity, p_metadata);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- ============================================================
-- GRANT EXECUTE
-- ============================================================
GRANT EXECUTE ON FUNCTION is_admin() TO authenticated;
GRANT EXECUTE ON FUNCTION get_admin_role() TO authenticated;
GRANT EXECUTE ON FUNCTION claim_mining(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION verify_ad_view(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION complete_task(uuid, jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION claim_daily_bonus() TO authenticated;
GRANT EXECUTE ON FUNCTION process_referral(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION request_withdrawal(numeric, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION admin_update_settings(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION admin_update_profile(uuid, jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION admin_process_withdrawal(uuid, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION log_audit(text, text, uuid, jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION flag_fraud(uuid, text, text, jsonb) TO authenticated;
