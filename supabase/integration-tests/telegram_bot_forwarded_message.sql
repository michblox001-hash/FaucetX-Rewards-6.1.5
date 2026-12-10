BEGIN;
SET LOCAL request.jwt.claim.role = 'service_role';

INSERT INTO auth.users (id) VALUES
  ('00000000-0000-0000-0000-000000000701'),
  ('00000000-0000-0000-0000-000000000702'),
  ('00000000-0000-0000-0000-000000000703'),
  ('00000000-0000-0000-0000-000000000704'),
  ('00000000-0000-0000-0000-000000000705');
INSERT INTO public.profiles (id, telegram_id) VALUES
  ('00000000-0000-0000-0000-000000000701', 100701),
  ('00000000-0000-0000-0000-000000000702', 100702),
  ('00000000-0000-0000-0000-000000000703', 100703),
  ('00000000-0000-0000-0000-000000000704', 100704),
  ('00000000-0000-0000-0000-000000000705', 100705);
INSERT INTO public.advertisers (user_id, wallet_balance, status)
VALUES ('00000000-0000-0000-0000-000000000701', 10, 'active');
INSERT INTO public.admin_users (user_id, role)
VALUES ('00000000-0000-0000-0000-000000000704', 'super_admin');

UPDATE public.platform_settings
SET telegram_channel_min_budget_usd = 0.01,
    telegram_channel_max_budget_usd = 1000,
    telegram_channel_min_participants = 1,
    telegram_channel_max_participants = 100,
    telegram_channel_global_cpc_usd = 0.02,
    telegram_channel_user_reward_usd = 0.01761,
    telegram_channel_base_commission_usd = 0.00239,
    telegram_bot_minimum_cpc_usd = 0.005,
    telegram_bot_platform_charge_usd = 0.001
WHERE id = 1;

DO $$
DECLARE
  v_created jsonb;
  v_approved jsonb;
  v_task_id uuid;
  v_session_one uuid;
  v_session_two uuid;
  v_session_three uuid;
  v_start_time timestamptz;
  v_result jsonb;
  v_completed_before integer;
  v_ledger_before integer;
  v_balance_before numeric;
  v_spent_before numeric;
  v_reward_credited numeric;
  v_expected_reward numeric;
  v_rejected boolean;
BEGIN
  v_rejected := false;
  BEGIN
    PERFORM public.create_telegram_bot_campaign_priced(
      '00000000-0000-0000-0000-000000000701', NULL,
      'Malformed Bot link', 'Link validation test',
      'https://t.me/../ForwardProofBot', 'ForwardProofBot',
      'Start the bot and forward its message', 'start_bot', NULL,
      'not_configured', 1, 0.02, NULL, ARRAY[]::text[], ARRAY[]::text[], NULL
    );
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'Malformed advertiser Bot link was accepted'; END IF;

  v_rejected := false;
  BEGIN
    PERFORM public.create_telegram_bot_campaign_priced(
      '00000000-0000-0000-0000-000000000701', NULL,
      'Underfunded campaign', 'Funding validation test',
      'https://t.me/ForwardProofBot', 'ForwardProofBot',
      'Start the bot and forward its message', 'start_bot', NULL,
      'not_configured', 1, 10.01, NULL, ARRAY[]::text[], ARRAY[]::text[], NULL
    );
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'Campaign exceeding advertiser balance was accepted'; END IF;

  v_rejected := false;
  BEGIN
    PERFORM public.create_telegram_bot_campaign_priced(
      '00000000-0000-0000-0000-000000000701', NULL,
      'Below-minimum campaign', 'Budget validation test',
      'https://t.me/ForwardProofBot', 'ForwardProofBot',
      'Start the bot and forward its message', 'start_bot', NULL,
      'not_configured', 1, 0.005, NULL, ARRAY[]::text[], ARRAY[]::text[], NULL
    );
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'Campaign below the configured minimum budget was accepted'; END IF;

  v_created := public.create_telegram_bot_campaign_priced(
    '00000000-0000-0000-0000-000000000701',
    NULL,
    'Forwarded proof integration test',
    'Verify a forwarded message from the public advertiser bot',
    'https://t.me/ForwardProofBot',
    'ForwardProofBot',
    'Start the bot and forward its message',
    'start_bot',
    NULL,
    'not_configured',
    1,
    0.02,
    NULL,
    ARRAY[]::text[],
    ARRAY[]::text[],
    NULL
  );
  IF v_created->>'verification_method' IS DISTINCT FROM 'forwarded_message'
     OR (v_created->>'success')::boolean IS NOT TRUE THEN
    RAISE EXCEPTION 'New Bot campaign was not created with forwarded-message verification';
  END IF;
  v_task_id := (v_created->>'task_id')::uuid;
  IF EXISTS (
    SELECT 1 FROM public.telegram_channel_campaigns
    WHERE task_id = v_task_id
      AND (bot_integration_id IS NOT NULL OR channel_chat_id IS NOT NULL OR bot_telegram_id IS NOT NULL)
  ) THEN
    RAISE EXCEPTION 'New forwarded-message campaign fabricated integration identity';
  END IF;

  v_approved := public.approve_telegram_bot_campaign(
    v_task_id,
    '00000000-0000-0000-0000-000000000704',
    NULL
  );
  IF v_approved->>'status' IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'Forwarded-message campaign approval failed';
  END IF;

  v_result := public.start_telegram_bot_forwarded_campaign_session(
    '00000000-0000-0000-0000-000000000702',
    v_task_id,
    NULL,
    NULL,
    '100702'
  );
  v_session_one := (v_result->>'session_id')::uuid;
  SELECT started_at INTO v_start_time FROM public.task_sessions WHERE id = v_session_one;
  v_result := public.verify_telegram_bot_forwarded_message(
    v_session_one,
    '00000000-0000-0000-0000-000000000702',
    '100702',
    9000001,
    9001,
    'user',
    800001,
    true,
    'ForwardProofBot',
    v_start_time + interval '1 second'
  );
  IF v_result->>'status' IS DISTINCT FROM 'rewarded'
     OR (v_result->>'success')::boolean IS NOT TRUE
     OR (v_result->>'proof_verified')::boolean IS NOT TRUE
     OR (v_result->>'reward')::numeric <= 0 THEN
    RAISE EXCEPTION 'Valid forwarded proof did not settle the campaign reward: %', v_result;
  END IF;
  IF (SELECT bot_telegram_id FROM public.telegram_channel_campaigns
      WHERE task_id = v_task_id) <> 800001 THEN
    RAISE EXCEPTION 'Original advertiser Bot ID was not atomically pinned';
  END IF;
  v_reward_credited := (v_result->>'reward')::numeric;
  SELECT (pricing_snapshot->>'reward_fcx')::numeric INTO v_expected_reward
  FROM public.telegram_channel_campaigns WHERE task_id = v_task_id;
  IF (SELECT spent_usd FROM public.telegram_channel_campaigns
      WHERE task_id = v_task_id) <> 0.02
     OR (SELECT total_spent FROM public.advertisers
         WHERE user_id = '00000000-0000-0000-0000-000000000701') <> 0.02
     OR v_reward_credited IS DISTINCT FROM v_expected_reward
     OR (SELECT reward_amount FROM public.task_completions
         WHERE task_id = v_task_id AND user_id = '00000000-0000-0000-0000-000000000702') <> v_expected_reward
     OR (SELECT count(*) FROM public.telegram_channel_campaign_ledger
         WHERE task_id = v_task_id AND session_id = v_session_one
           AND entry_type IN ('user_reward', 'base_commission')) <> 2
     OR (SELECT count(*) FROM public.telegram_channel_campaign_ledger
         WHERE task_id = v_task_id AND entry_type = 'reservation') <> 1
     OR (SELECT sum(amount_usd) FROM public.telegram_channel_campaign_ledger
         WHERE task_id = v_task_id AND session_id = v_session_one
           AND entry_type IN ('user_reward', 'base_commission', 'geography_surcharge')) <> 0.02
     OR (SELECT count(*) FROM public.task_completions
         WHERE task_id = v_task_id AND user_id = '00000000-0000-0000-0000-000000000702') <> 1 THEN
    RAISE EXCEPTION 'Forwarded proof financial settlement did not match the campaign pricing snapshot';
  END IF;

  SELECT wallet_balance INTO v_balance_before FROM public.profiles
  WHERE id = '00000000-0000-0000-0000-000000000702';
  SELECT spent_usd INTO v_spent_before FROM public.telegram_channel_campaigns
  WHERE task_id = v_task_id;
  SELECT count(*) INTO v_ledger_before FROM public.telegram_channel_campaign_ledger
  WHERE task_id = v_task_id;
  v_result := public.verify_telegram_bot_forwarded_message(
    v_session_one,
    '00000000-0000-0000-0000-000000000702',
    '100702',
    9000001,
    9001,
    'user',
    800001,
    true,
    'ForwardProofBot',
    v_start_time + interval '1 second'
  );
  IF v_result->>'status' IS DISTINCT FROM 'rewarded'
     OR (v_result->>'already_processed')::boolean IS NOT TRUE
     OR (v_result->>'reward')::numeric IS DISTINCT FROM v_reward_credited
     OR (v_result->>'new_balance')::numeric IS DISTINCT FROM v_balance_before
     OR (SELECT wallet_balance FROM public.profiles
         WHERE id = '00000000-0000-0000-0000-000000000702') <> v_balance_before
     OR (SELECT spent_usd FROM public.telegram_channel_campaigns
         WHERE task_id = v_task_id) <> v_spent_before
     OR (SELECT count(*) FROM public.telegram_channel_campaign_ledger
         WHERE task_id = v_task_id) <> v_ledger_before THEN
    RAISE EXCEPTION 'Duplicate Telegram update caused a second reward or financial entry';
  END IF;
  v_result := public.verify_telegram_bot_forwarded_message(
    v_session_one,
    '00000000-0000-0000-0000-000000000702',
    '100702',
    9000012,
    9012,
    'user',
    800001,
    false,
    'ForwardProofBot',
    v_start_time + interval '1 second'
  );
  IF v_result->>'error_code' IS DISTINCT FROM 'session_already_completed'
     OR (SELECT wallet_balance FROM public.profiles
         WHERE id = '00000000-0000-0000-0000-000000000702') <> v_balance_before
     OR (SELECT spent_usd FROM public.telegram_channel_campaigns
         WHERE task_id = v_task_id) <> v_spent_before
     OR (SELECT count(*) FROM public.telegram_channel_campaign_ledger
         WHERE task_id = v_task_id) <> v_ledger_before THEN
    RAISE EXCEPTION 'A new invalid proof after settlement received a success response or changed financial state';
  END IF;

  v_result := public.start_telegram_bot_forwarded_campaign_session(
    '00000000-0000-0000-0000-000000000703',
    v_task_id,
    NULL,
    NULL,
    '100703'
  );
  v_session_two := (v_result->>'session_id')::uuid;
  SELECT started_at INTO v_start_time FROM public.task_sessions WHERE id = v_session_two;
  v_result := public.verify_telegram_bot_forwarded_message(
    v_session_two,
    '00000000-0000-0000-0000-000000000703',
    '100703',
    9000002,
    9002,
    'user',
    800001,
    true,
    'WrongUsername',
    v_start_time + interval '1 second'
  );
  IF v_result->>'error_code' IS DISTINCT FROM 'wrong_username' THEN
    RAISE EXCEPTION 'Wrong advertiser Bot username was accepted';
  END IF;
  v_result := public.verify_telegram_bot_forwarded_message(
    v_session_two,
    '00000000-0000-0000-0000-000000000703',
    '100703',
    9000001,
    9010,
    'user',
    800001,
    true,
    'ForwardProofBot',
    v_start_time + interval '1 second'
  );
  IF v_result->>'error_code' IS DISTINCT FROM 'duplicate_update' THEN
    RAISE EXCEPTION 'A duplicate Telegram update was accepted in another task session';
  END IF;
  v_result := public.verify_telegram_bot_forwarded_message(
    v_session_two,
    '00000000-0000-0000-0000-000000000703',
    '100703',
    9000003,
    9003,
    'user',
    800002,
    true,
    'ForwardProofBot',
    v_start_time + interval '1 second'
  );
  IF v_result->>'error_code' IS DISTINCT FROM 'wrong_bot_id' THEN
    RAISE EXCEPTION 'A second Bot ID was accepted after identity pinning';
  END IF;
  v_result := public.verify_telegram_bot_forwarded_message(
    v_session_two,
    '00000000-0000-0000-0000-000000000703',
    '100703',
    9000004,
    9004,
    'user',
    800001,
    false,
    'ForwardProofBot',
    v_start_time + interval '1 second'
  );
  IF v_result->>'error_code' IS DISTINCT FROM 'origin_not_bot' THEN
    RAISE EXCEPTION 'A forward from an ordinary user was accepted';
  END IF;
  v_result := public.verify_telegram_bot_forwarded_message(
    v_session_two,
    '00000000-0000-0000-0000-000000000703',
    '100703',
    9000005,
    9005,
    'hidden_user',
    800001,
    true,
    'ForwardProofBot',
    v_start_time + interval '1 second'
  );
  IF v_result->>'error_code' IS DISTINCT FROM 'unsupported_origin' THEN
    RAISE EXCEPTION 'A hidden-user origin was accepted';
  END IF;
  v_result := public.verify_telegram_bot_forwarded_message(
    v_session_two,
    '00000000-0000-0000-0000-000000000703',
    '100703',
    9000008,
    9008,
    'chat',
    800001,
    true,
    'ForwardProofBot',
    v_start_time + interval '1 second'
  );
  IF v_result->>'error_code' IS DISTINCT FROM 'unsupported_origin' THEN
    RAISE EXCEPTION 'A chat-origin forward was accepted';
  END IF;
  v_result := public.verify_telegram_bot_forwarded_message(
    v_session_two,
    '00000000-0000-0000-0000-000000000703',
    '100703',
    9000009,
    9009,
    'channel',
    800001,
    true,
    'ForwardProofBot',
    v_start_time + interval '1 second'
  );
  IF v_result->>'error_code' IS DISTINCT FROM 'unsupported_origin' THEN
    RAISE EXCEPTION 'A channel-origin forward was accepted';
  END IF;
  v_result := public.verify_telegram_bot_forwarded_message(
    v_session_two,
    '00000000-0000-0000-0000-000000000702',
    '100702',
    9000010,
    9010,
    'user',
    800001,
    true,
    'ForwardProofBot',
    v_start_time + interval '1 second'
  );
  IF v_result->>'error_code' IS DISTINCT FROM 'wrong_participant' THEN
    RAISE EXCEPTION 'A different FaucetX participant was able to use this session';
  END IF;
  v_result := public.verify_telegram_bot_forwarded_message(
    v_session_two,
    '00000000-0000-0000-0000-000000000703',
    '100703',
    9000006,
    9006,
    'user',
    800001,
    true,
    'ForwardProofBot',
    v_start_time - interval '1 second'
  );
  IF v_result->>'error_code' IS DISTINCT FROM 'message_before_session' THEN
    RAISE EXCEPTION 'A Bot message created before the task session was accepted';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.task_completions
    WHERE task_id = v_task_id AND user_id = '00000000-0000-0000-0000-000000000703'
  ) THEN
    RAISE EXCEPTION 'Invalid proof created a task completion';
  END IF;

  v_rejected := false;
  BEGIN
    PERFORM public.submit_telegram_bot_campaign_code(
      v_session_two,
      '00000000-0000-0000-0000-000000000703',
      repeat('a', 64)
    );
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  IF NOT v_rejected THEN
    RAISE EXCEPTION 'Code verification was not disabled for a forwarded-message campaign';
  END IF;

  UPDATE private.telegram_bot_campaign_sessions
  SET expires_at = now() - interval '1 second'
  WHERE session_id = v_session_two;
  UPDATE public.task_sessions
  SET expires_at = now() - interval '1 second'
  WHERE id = v_session_two;
  v_result := public.verify_telegram_bot_forwarded_message(
    v_session_two,
    '00000000-0000-0000-0000-000000000703',
    '100703',
    9000007,
    9007,
    'user',
    800001,
    true,
    'ForwardProofBot',
    v_start_time + interval '1 second'
  );
  IF v_result->>'error_code' IS DISTINCT FROM 'expired' THEN
    RAISE EXCEPTION 'An expired forwarded-message session was accepted';
  END IF;

  v_result := public.start_telegram_bot_forwarded_campaign_session(
    '00000000-0000-0000-0000-000000000705',
    v_task_id,
    NULL,
    NULL,
    '100705'
  );
  v_session_three := (v_result->>'session_id')::uuid;
  PERFORM set_config('app.telegram_channel_campaign_rpc', 'on', true);
  UPDATE public.sponsored_tasks SET status = 'paused' WHERE id = v_task_id;
  UPDATE public.telegram_channel_campaigns
  SET pause_reason = 'manual' WHERE task_id = v_task_id;
  SELECT started_at INTO v_start_time FROM public.task_sessions WHERE id = v_session_three;
  v_result := public.verify_telegram_bot_forwarded_message(
    v_session_three,
    '00000000-0000-0000-0000-000000000705',
    '100705',
    9000011,
    9011,
    'user',
    800001,
    true,
    'ForwardProofBot',
    v_start_time + interval '1 second'
  );
  IF v_result->>'error_code' IS DISTINCT FROM 'campaign_inactive'
     OR EXISTS (
       SELECT 1 FROM public.task_completions
       WHERE task_id = v_task_id AND user_id = '00000000-0000-0000-0000-000000000705'
     ) THEN
    RAISE EXCEPTION 'A paused campaign awarded a forwarded-message reward';
  END IF;
END
$$;

ROLLBACK;
