BEGIN;
SET LOCAL request.jwt.claim.role = 'service_role';

INSERT INTO auth.users (id)
VALUES ('00000000-0000-0000-0000-000000000702');
INSERT INTO public.profiles (id, telegram_id)
VALUES ('00000000-0000-0000-0000-000000000702', 100702);
INSERT INTO public.advertisers (user_id, wallet_balance, status)
VALUES ('00000000-0000-0000-0000-000000000702', 10, 'active');
UPDATE public.platform_settings
SET minimum_campaign_budget_usd = 0.10,
    telegram_channel_max_budget_usd = 1000,
    telegram_channel_min_participants = 20,
    telegram_chat_minimum_cpc_usd = 0.005,
    telegram_chat_platform_charge_usd = 0.001,
    telegram_channel_geography_surcharge_usd = 0
WHERE id = 1;

DO $$
DECLARE
  v_result jsonb;
  v_wizard_id uuid;
  v_before_count bigint;
  v_before_balance numeric;
  v_campaign_count_before_submit bigint;
  v_task_id uuid;
BEGIN
  IF (SELECT minimum_campaign_budget_usd FROM public.platform_settings WHERE id = 1) <> 0.10 THEN
    RAISE EXCEPTION 'Default minimum campaign budget is not $0.10';
  END IF;
  BEGIN
    UPDATE public.platform_settings SET minimum_campaign_budget_usd = 0 WHERE id = 1;
    RAISE EXCEPTION 'Non-positive minimum campaign budget was accepted';
  EXCEPTION WHEN check_violation THEN
    NULL;
  END;

  SELECT wallet_balance INTO v_before_balance
  FROM public.advertisers
  WHERE user_id = '00000000-0000-0000-0000-000000000702';
  SELECT count(*) INTO v_before_count
  FROM public.telegram_channel_campaigns
  WHERE advertiser_id = (
    SELECT id FROM public.advertisers
    WHERE user_id = '00000000-0000-0000-0000-000000000702'
  );

  v_result := public.create_telegram_channel_campaign_priced(
    '00000000-0000-0000-0000-000000000702', 'Minimum test channel',
    'Minimum budget integration test campaign', 'https://t.me/BudgetTest',
    '@BudgetTest', 'Join the test channel', 24, true, 0.05, 0.005,
    NULL, ARRAY[]::text[], ARRAY[]::text[], NULL
  );
  IF v_result->>'error_code' <> 'minimum_campaign_budget_not_met'
     OR (SELECT count(*) FROM public.telegram_channel_campaigns
         WHERE advertiser_id = (
           SELECT id FROM public.advertisers
           WHERE user_id = '00000000-0000-0000-0000-000000000702'
         )) <> v_before_count THEN
    RAISE EXCEPTION '$0.05 channel budget was not rejected without creating a campaign';
  END IF;

  v_result := public.create_telegram_group_campaign_priced(
    '00000000-0000-0000-0000-000000000702', 'Minimum test group',
    'Minimum budget integration test campaign', 'https://t.me/BudgetGroup',
    '-1001234567890', 'Join the test group', 24, true, 0.09, 0.005,
    NULL, ARRAY[]::text[], ARRAY[]::text[], NULL
  );
  IF v_result->>'error_code' <> 'minimum_campaign_budget_not_met'
     OR (SELECT count(*) FROM public.telegram_channel_campaigns
         WHERE advertiser_id = (
           SELECT id FROM public.advertisers
           WHERE user_id = '00000000-0000-0000-0000-000000000702'
         )) <> v_before_count THEN
    RAISE EXCEPTION '$0.09 group budget was not rejected without creating a campaign';
  END IF;

  v_result := public.create_telegram_channel_campaign_priced(
    '00000000-0000-0000-0000-000000000702', 'Minimum test channel',
    'Minimum budget integration test campaign', 'https://t.me/BudgetTest',
    '@BudgetTest', 'Join the test channel', 24, true, 0.10, 0.005,
    NULL, ARRAY[]::text[], ARRAY[]::text[], NULL
  );
  IF v_result->>'success' <> 'true'
     OR (v_result->>'max_participants')::integer <> 20 THEN
    RAISE EXCEPTION '$0.10 channel budget did not support the configured 20 completions';
  END IF;

  v_result := public.create_telegram_group_campaign_priced(
    '00000000-0000-0000-0000-000000000702', 'Minimum test group',
    'Minimum budget integration test campaign', 'https://t.me/BudgetGroup',
    '-1001234567890', 'Join the test group', 24, true, 0.10, 0.005,
    NULL, ARRAY[]::text[], ARRAY[]::text[], NULL
  );
  IF v_result->>'success' <> 'true' THEN
    RAISE EXCEPTION '$0.10 group budget was not accepted';
  END IF;
  IF (SELECT wallet_balance FROM public.advertisers
      WHERE user_id = '00000000-0000-0000-0000-000000000702') <> v_before_balance THEN
    RAISE EXCEPTION 'Campaign creation changed the advertiser balance';
  END IF;

  UPDATE public.platform_settings SET minimum_campaign_budget_usd = 1 WHERE id = 1;
  v_result := public.create_telegram_channel_campaign_priced(
    '00000000-0000-0000-0000-000000000702', 'Raised minimum channel',
    'Minimum budget integration test campaign', 'https://t.me/BudgetTest',
    '@BudgetTest', 'Join the test channel', 24, true, 0.10, 0.005,
    NULL, ARRAY[]::text[], ARRAY[]::text[], NULL
  );
  IF v_result->>'error_code' <> 'minimum_campaign_budget_not_met'
     OR (v_result->>'minimum_campaign_budget_usd')::numeric <> 1 THEN
    RAISE EXCEPTION 'Campaign creation did not use the updated economy setting';
  END IF;
  v_result := public.create_telegram_channel_campaign_priced(
    '00000000-0000-0000-0000-000000000702', 'Raised minimum channel',
    'Minimum budget integration test campaign', 'https://t.me/BudgetTest',
    '@BudgetTest', 'Join the test channel', 24, true, 1, 0.005,
    NULL, ARRAY[]::text[], ARRAY[]::text[], NULL
  );
  IF v_result->>'success' <> 'true' THEN
    RAISE EXCEPTION '$1.00 campaign was not accepted at the configured minimum';
  END IF;

  UPDATE public.platform_settings SET minimum_campaign_budget_usd = 0.10 WHERE id = 1;

  SELECT count(*) INTO v_campaign_count_before_submit
  FROM public.telegram_channel_campaigns
  WHERE advertiser_id = (
    SELECT id FROM public.advertisers
    WHERE user_id = '00000000-0000-0000-0000-000000000702'
  );
  v_result := public.submit_telegram_campaign_idempotent(
    '00000000-0000-0000-0000-000000000703', 'channel',
    '00000000-0000-0000-0000-000000000702', 'Idempotent channel',
    'Idempotent channel integration test', 'https://t.me/IdemChannel',
    '@IdemChannel', 'Join the test channel', 24, true, 0.10, 0.005,
    NULL, ARRAY[]::text[], ARRAY[]::text[], NULL
  );
  v_task_id := (v_result->>'task_id')::uuid;
  IF v_result->>'success' <> 'true' OR v_task_id IS NULL THEN
    RAISE EXCEPTION 'Channel idempotent submission did not create its campaign';
  END IF;
  v_result := public.submit_telegram_campaign_idempotent(
    '00000000-0000-0000-0000-000000000703', 'channel',
    '00000000-0000-0000-0000-000000000702', 'Idempotent channel',
    'Idempotent channel integration test', 'https://t.me/IdemChannel',
    '@IdemChannel', 'Join the test channel', 24, true, 0.10, 0.005,
    NULL, ARRAY[]::text[], ARRAY[]::text[], NULL
  );
  IF v_result->>'success' <> 'true'
     OR v_result->>'duplicate' <> 'true'
     OR (v_result->>'task_id')::uuid <> v_task_id
     OR (SELECT count(*) FROM public.telegram_channel_campaigns
         WHERE advertiser_id = (
           SELECT id FROM public.advertisers
           WHERE user_id = '00000000-0000-0000-0000-000000000702'
         )) <> v_campaign_count_before_submit + 1 THEN
    RAISE EXCEPTION 'Repeated channel submission created a duplicate campaign';
  END IF;

  v_result := public.submit_telegram_campaign_idempotent(
    '00000000-0000-0000-0000-000000000704', 'group',
    '00000000-0000-0000-0000-000000000702', 'Idempotent group',
    'Idempotent group integration test', 'https://t.me/IdemGroup',
    '-1001234567890', 'Join the test group', 24, true, 0.10, 0.005,
    NULL, ARRAY[]::text[], ARRAY[]::text[], NULL
  );
  v_task_id := (v_result->>'task_id')::uuid;
  IF v_result->>'success' <> 'true' OR v_task_id IS NULL THEN
    RAISE EXCEPTION 'Group idempotent submission did not create its campaign';
  END IF;
  v_result := public.submit_telegram_campaign_idempotent(
    '00000000-0000-0000-0000-000000000704', 'group',
    '00000000-0000-0000-0000-000000000702', 'Idempotent group',
    'Idempotent group integration test', 'https://t.me/IdemGroup',
    '-1001234567890', 'Join the test group', 24, true, 0.10, 0.005,
    NULL, ARRAY[]::text[], ARRAY[]::text[], NULL
  );
  IF v_result->>'success' <> 'true'
     OR v_result->>'duplicate' <> 'true'
     OR (v_result->>'task_id')::uuid <> v_task_id THEN
    RAISE EXCEPTION 'Repeated group submission did not return the existing campaign';
  END IF;

  v_result := public.start_telegram_advertiser_wizard(
    '00000000-0000-0000-0000-000000000702', 100702, 'channel'
  );
  v_wizard_id := (v_result->>'wizard_id')::uuid;
  v_result := public.save_telegram_advertiser_wizard(
    '00000000-0000-0000-0000-000000000702', 100702, v_wizard_id, 0,
    'cpc_usd', '{"budget_usd":0.05}'::jsonb
  );
  IF v_result->>'error_code' <> 'minimum_campaign_budget_not_met' THEN
    RAISE EXCEPTION 'Wizard progress save did not reject a below-minimum budget';
  END IF;
  IF (SELECT version FROM public.telegram_advertiser_wizards WHERE id = v_wizard_id) <> 0 THEN
    RAISE EXCEPTION 'Rejected budget changed the saved wizard version';
  END IF;

  UPDATE public.platform_settings SET minimum_campaign_budget_usd = 1 WHERE id = 1;
  v_result := public.save_telegram_advertiser_wizard(
    '00000000-0000-0000-0000-000000000702', 100702, v_wizard_id, 0,
    'cpc_usd', '{"budget_usd":0.50}'::jsonb
  );
  IF v_result->>'error_code' <> 'minimum_campaign_budget_not_met'
     OR (v_result->>'minimum_campaign_budget_usd')::numeric <> 1 THEN
    RAISE EXCEPTION 'Wizard save did not immediately enforce the updated budget setting';
  END IF;
  UPDATE public.platform_settings SET minimum_campaign_budget_usd = 0.10 WHERE id = 1;

  UPDATE public.telegram_advertiser_wizards
  SET step = 'review', draft = '{"budget_usd":0.05}'::jsonb
  WHERE id = v_wizard_id;
  v_result := public.save_telegram_advertiser_wizard_as_draft(
    '00000000-0000-0000-0000-000000000702', 100702, v_wizard_id, 0
  );
  IF v_result->>'error_code' <> 'minimum_campaign_budget_not_met'
     OR (SELECT status FROM public.telegram_advertiser_wizards WHERE id = v_wizard_id) <> 'collecting' THEN
    RAISE EXCEPTION 'Rejected draft save changed the wizard status';
  END IF;

  BEGIN
    PERFORM public.save_telegram_advertiser_wizard(
      '00000000-0000-0000-0000-000000000702', 100702, v_wizard_id, 0,
      'unsupported_step', '{}'::jsonb
    );
    RAISE EXCEPTION 'Unsupported wizard step was accepted';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;
  BEGIN
    PERFORM public.save_telegram_advertiser_wizard(
      '00000000-0000-0000-0000-000000000702', 100702, v_wizard_id, 0,
      'title', NULL::jsonb
    );
    RAISE EXCEPTION 'Invalid wizard JSON was accepted';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    NULL;
  END;

  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  BEGIN
    PERFORM public.save_telegram_advertiser_wizard(
      '00000000-0000-0000-0000-000000000702', 100702, v_wizard_id, 0,
      'title', '{}'::jsonb
    );
    RAISE EXCEPTION 'Non-service caller was accepted';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;
  PERFORM set_config('request.jwt.claim.role', 'service_role', true);

  UPDATE public.telegram_advertiser_wizards
  SET step = 'review',
      draft = '{"budget_usd":7.99,"cpc_usd":0.005,"countries":[],"devices":[]}'::jsonb,
      version = 1
  WHERE id = v_wizard_id;
  UPDATE public.advertisers SET wallet_balance = 3
  WHERE user_id = '00000000-0000-0000-0000-000000000702';
  v_result := public.submit_telegram_advertiser_wizard(
    '00000000-0000-0000-0000-000000000702', 100702, v_wizard_id,
    NULL, NULL, NULL, NULL
  );
  IF v_result->>'error_code' <> 'insufficient_advertising_balance'
     OR (v_result->>'required_campaign_budget_usd')::numeric <> 7.99
     OR (v_result->>'available_advertising_balance_usd')::numeric <> 3 THEN
    RAISE EXCEPTION 'Submission did not report the authoritative advertising shortfall';
  END IF;
  IF (SELECT wallet_balance FROM public.advertisers
      WHERE user_id = '00000000-0000-0000-0000-000000000702') <> 3
     OR (SELECT status FROM public.telegram_advertiser_wizards
         WHERE id = v_wizard_id) <> 'collecting' THEN
    RAISE EXCEPTION 'Failed submission changed advertiser funds or discarded its draft';
  END IF;

  UPDATE public.advertisers SET wallet_balance = 10
  WHERE user_id = '00000000-0000-0000-0000-000000000702';
  UPDATE public.telegram_advertiser_wizards
  SET draft = jsonb_build_object(
    'title', 'Wizard minimum test',
    'description', 'Campaign for wizard submission testing',
    'destination_url', 'https://t.me/BudgetTest',
    'instructions', 'Join the test channel',
    'retention_hours', 24,
    'retention_required', true,
    'budget_usd', 7.99,
    'cpc_usd', 0.005,
    'daily_budget_usd', NULL,
    'countries', '[]'::jsonb,
    'devices', '[]'::jsonb,
    'admin_verification', jsonb_build_object(
      'wizard_id', v_wizard_id,
      'wizard_version', 1,
      'chat_id', '@BudgetTest',
      'destination_url', 'https://t.me/BudgetTest'
    )
  )
  WHERE id = v_wizard_id;
  SELECT count(*) INTO v_campaign_count_before_submit
  FROM public.telegram_channel_campaigns
  WHERE advertiser_id = (
    SELECT id FROM public.advertisers
    WHERE user_id = '00000000-0000-0000-0000-000000000702'
  );
  v_result := public.submit_telegram_advertiser_wizard(
    '00000000-0000-0000-0000-000000000702', 100702, v_wizard_id,
    '@BudgetTest', 'https://t.me/BudgetTest', NULL, NULL
  );
  IF v_result->>'success' <> 'true' THEN
    RAISE EXCEPTION 'Funded wizard submission failed: %', v_result;
  END IF;
  v_task_id := (v_result->>'task_id')::uuid;
  v_result := public.submit_telegram_advertiser_wizard(
    '00000000-0000-0000-0000-000000000702', 100702, v_wizard_id,
    NULL, NULL, NULL, NULL
  );
  IF v_result->>'duplicate' <> 'true' OR (v_result->>'task_id')::uuid <> v_task_id THEN
    RAISE EXCEPTION 'Repeated wizard submission did not return the existing campaign';
  END IF;
  IF (SELECT count(*) FROM public.telegram_channel_campaigns
      WHERE advertiser_id = (
        SELECT id FROM public.advertisers
        WHERE user_id = '00000000-0000-0000-0000-000000000702'
      )) <> v_campaign_count_before_submit + 1
     OR (SELECT wallet_balance FROM public.advertisers
         WHERE user_id = '00000000-0000-0000-0000-000000000702') <> 10
     OR (SELECT count(*) FROM public.telegram_channel_campaign_ledger
         WHERE task_id = v_task_id AND entry_type = 'reservation') <> 0 THEN
    RAISE EXCEPTION 'Wizard retry duplicated campaign creation or reserved advertiser funds';
  END IF;
  IF (SELECT count(*) FROM public.telegram_channel_campaigns
      WHERE advertiser_id = (
        SELECT id FROM public.advertisers
        WHERE user_id = '00000000-0000-0000-0000-000000000702'
      )) < v_before_count + 3 THEN
    RAISE EXCEPTION 'Successful Channel/Group minimum campaigns were not persisted';
  END IF;
END
$$;

ROLLBACK;
