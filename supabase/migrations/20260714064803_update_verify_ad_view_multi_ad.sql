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
