/*
# Add NOWPayments IPN secret + expose API key in admin RPC

1. Changes
- Add `nowpayments_ip_secret` text column to `platform_settings` for IPN webhook verification.
- Update `admin_update_settings` RPC to accept `nowpayments_api_key` and `nowpayments_ip_secret`.
- Update `public_settings_view` to expose `nowpayments_api_key` (needed by edge function via service role, not exposed to frontend — the view is already non-public for sensitive columns, but we keep api_key out of the view for frontend safety; the edge function reads directly from the table).
- Actually, `nowpayments_api_key` should NOT be in the public view (it's a secret). The edge function uses the service role key to read it directly from `platform_settings`. We only add the column and update the admin RPC.

2. Security
- `nowpayments_ip_secret` is a server-side secret used by the edge function to verify IPN callbacks.
- Neither `nowpayments_api_key` nor `nowpayments_ip_secret` are exposed in `public_settings_view`.
- `admin_update_settings` is already restricted to admin/super_admin/finance roles.
*/

ALTER TABLE platform_settings
  ADD COLUMN IF NOT EXISTS nowpayments_ip_secret text;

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
    adsgram_block_id = COALESCE((p_settings->>'adsgram_block_id')::text, adsgram_block_id),
    monetag_zone_id = COALESCE((p_settings->>'monetag_zone_id')::text, monetag_zone_id),
    monetag_sdk_url = COALESCE((p_settings->>'monetag_sdk_url')::text, monetag_sdk_url),
    max_ads_per_session = COALESCE((p_settings->>'max_ads_per_session')::int, max_ads_per_session),
    nowpayments_enabled = COALESCE((p_settings->>'nowpayments_enabled')::boolean, nowpayments_enabled),
    nowpayments_api_key = COALESCE((p_settings->>'nowpayments_api_key')::text, nowpayments_api_key),
    nowpayments_ip_secret = COALESCE((p_settings->>'nowpayments_ip_secret')::text, nowpayments_ip_secret),
    min_deposit_usd = COALESCE((p_settings->>'min_deposit_usd')::numeric, min_deposit_usd),
    platform_fee_percent = COALESCE((p_settings->>'platform_fee_percent')::numeric, platform_fee_percent),
    maintenance_mode = COALESCE((p_settings->>'maintenance_mode')::boolean, maintenance_mode),
    signup_bonus = COALESCE((p_settings->>'signup_bonus')::numeric, signup_bonus)
  WHERE id = 1;

  PERFORM log_audit('update_settings', 'platform_settings', NULL, p_settings);

  RETURN jsonb_build_object('success', true);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;
