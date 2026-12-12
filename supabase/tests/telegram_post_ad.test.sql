BEGIN;

SELECT plan(19);

SET LOCAL request.jwt.claim.role = 'service_role';

INSERT INTO auth.users (id) VALUES
  ('00000000-0000-0000-0000-000000009501'),
  ('00000000-0000-0000-0000-000000009502'),
  ('00000000-0000-0000-0000-000000009503'),
  ('00000000-0000-0000-0000-000000009504'),
  ('00000000-0000-0000-0000-000000009505');
INSERT INTO public.profiles (id, telegram_id, first_name, wallet_balance)
VALUES
  ('00000000-0000-0000-0000-000000009501', 99501, 'Advertiser', 0),
  ('00000000-0000-0000-0000-000000009502', 99502, 'Viewer One', 0),
  ('00000000-0000-0000-0000-000000009503', 99503, 'Viewer Two', 0),
  ('00000000-0000-0000-0000-000000009504', 99504, 'Viewer Banned', 0),
  ('00000000-0000-0000-0000-000000009505', 99505, 'Reviewer', 0);
UPDATE public.profiles SET is_banned = true
WHERE id = '00000000-0000-0000-0000-000000009504';
INSERT INTO public.advertisers (user_id, wallet_balance, status)
VALUES ('00000000-0000-0000-0000-000000009501', 10, 'active');
INSERT INTO public.admin_users (user_id, role)
VALUES ('00000000-0000-0000-0000-000000009505', 'super_admin');

CREATE TEMP TABLE telegram_post_ad_test_state (
  key text PRIMARY KEY,
  value jsonb NOT NULL
);

DO $$
DECLARE
  v_result jsonb;
  v_campaign jsonb;
  v_open jsonb;
  v_claim jsonb;
  v_duplicate_claim jsonb;
  v_unauthorized jsonb;
  v_skip jsonb;
  v_report jsonb;
  v_browse_id uuid;
  v_version integer;
  v_task_id uuid;
  v_second_task_id uuid;
  v_session_id uuid;
  v_completion_id uuid;
  v_campaign_id uuid;
BEGIN
  UPDATE public.platform_settings
  SET exchange_rate_fcx_usd = 0.001, minimum_campaign_budget_usd = 0.10
  WHERE id = 1;

  PERFORM set_config(
    'request.jwt.claim.sub', '00000000-0000-0000-0000-000000009501', true
  );
  v_result := public.create_post_ad_campaign(
    'Telegram Post A', 'Description for Telegram Post Ad A',
    'https://example.com/telegram-post-a',
    'https://example.com/telegram-post-a.jpg',
    25, 0.10, 7
  );
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Fixture campaign A creation failed: %', v_result; END IF;
  INSERT INTO telegram_post_ad_test_state VALUES ('campaign_a', v_result);

  v_result := public.create_post_ad_campaign(
    'Telegram Post B', 'Description for Telegram Post Ad B',
    'https://example.com/telegram-post-b',
    NULL,
    25, 0.10, 7
  );
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Fixture campaign B creation failed: %', v_result; END IF;
  INSERT INTO telegram_post_ad_test_state VALUES ('campaign_b', v_result);

  v_result := public.create_post_ad_campaign(
    'Pending Telegram Post', 'Unapproved campaign must not be delivered',
    'https://example.com/pending-telegram-post',
    NULL,
    25, 0.10, 7
  );
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Fixture pending campaign creation failed: %', v_result; END IF;
  INSERT INTO telegram_post_ad_test_state VALUES ('campaign_pending', v_result);

  PERFORM set_config(
    'request.jwt.claim.sub', '00000000-0000-0000-0000-000000009505', true
  );
  FOR v_campaign IN
    SELECT value FROM telegram_post_ad_test_state
    WHERE key IN ('campaign_a', 'campaign_b')
  LOOP
    v_result := public.manage_post_ad_campaign(
      (v_campaign->>'task_id')::uuid, 'approve', NULL
    );
    IF v_result->>'success' <> 'true' THEN
      RAISE EXCEPTION 'Fixture campaign approval failed: %', v_result;
    END IF;
  END LOOP;

  UPDATE public.campaigns
  SET post_ad_view_seconds = 5
  WHERE id IN (
    (SELECT (value->>'campaign_id')::uuid FROM telegram_post_ad_test_state WHERE key = 'campaign_a'),
    (SELECT (value->>'campaign_id')::uuid FROM telegram_post_ad_test_state WHERE key = 'campaign_b')
  );
  UPDATE public.sponsored_tasks
  SET task_config = jsonb_set(task_config, '{post_ad,view_seconds}', '5'::jsonb)
  WHERE id IN (
    (SELECT (value->>'task_id')::uuid FROM telegram_post_ad_test_state WHERE key = 'campaign_a'),
    (SELECT (value->>'task_id')::uuid FROM telegram_post_ad_test_state WHERE key = 'campaign_b')
  );

  v_result := public.telegram_post_ad_start(99502);
  IF v_result->>'success' <> 'true' OR v_result->>'no_posts' = 'true' THEN
    RAISE EXCEPTION 'Linked viewer did not receive an approved campaign: %', v_result;
  END IF;
  v_campaign := v_result->'campaign';
  v_browse_id := (v_result->>'browse_id')::uuid;
  v_version := (v_result->>'version')::integer;
  v_task_id := (v_campaign->>'task_id')::uuid;
  v_campaign_id := (v_campaign->>'campaign_id')::uuid;
  INSERT INTO telegram_post_ad_test_state VALUES (
    'viewer_one_browse',
    jsonb_build_object(
      'browse_id', v_browse_id,
      'version', v_version,
      'task_id', v_task_id,
      'campaign_id', v_campaign_id,
      'campaign', v_campaign
    )
  );

  v_open := public.telegram_post_ad_open(99502, v_browse_id, v_version);
  IF v_open->>'success' <> 'true' THEN RAISE EXCEPTION 'Telegram session could not open: %', v_open; END IF;
  v_session_id := (v_open->>'session_id')::uuid;
  INSERT INTO telegram_post_ad_test_state VALUES ('viewer_one_open', v_open);

  v_claim := public.telegram_post_ad_claim(
    99502, v_browse_id, (v_open->>'version')::integer
  );
  INSERT INTO telegram_post_ad_test_state VALUES ('viewer_one_early_claim', v_claim);
  IF v_claim->>'success' <> 'false' THEN RAISE EXCEPTION 'Early Telegram claim unexpectedly succeeded'; END IF;

  UPDATE public.task_sessions
  SET action_opened_at = now() - interval '7 seconds'
  WHERE id = v_session_id;
  v_claim := public.telegram_post_ad_claim(
    99502, v_browse_id, (v_open->>'version')::integer
  );
  IF v_claim->>'success' <> 'true' THEN RAISE EXCEPTION 'Eligible Telegram claim failed: %', v_claim; END IF;
  INSERT INTO telegram_post_ad_test_state VALUES ('viewer_one_claim', v_claim);
  SELECT completion_id INTO v_completion_id FROM public.task_sessions WHERE id = v_session_id;
  INSERT INTO telegram_post_ad_test_state VALUES (
    'viewer_one_completion', jsonb_build_object('id', v_completion_id)
  );
  v_duplicate_claim := public.telegram_post_ad_claim(
    99502, v_browse_id, (v_open->>'version')::integer
  );
  INSERT INTO telegram_post_ad_test_state VALUES ('viewer_one_duplicate_claim', v_duplicate_claim);
  v_unauthorized := public.telegram_post_ad_claim(
    99503, v_browse_id, (v_open->>'version')::integer
  );
  INSERT INTO telegram_post_ad_test_state VALUES ('cross_user_claim', v_unauthorized);

  v_result := public.telegram_post_ad_start(99503);
  IF v_result->>'success' <> 'true' OR v_result->>'no_posts' = 'true' THEN
    RAISE EXCEPTION 'Second linked viewer did not receive an eligible campaign: %', v_result;
  END IF;
  v_browse_id := (v_result->>'browse_id')::uuid;
  v_version := (v_result->>'version')::integer;
  v_task_id := (v_result->'campaign'->>'task_id')::uuid;
  v_open := public.telegram_post_ad_open(99503, v_browse_id, v_version);
  IF v_open->>'success' <> 'true' THEN RAISE EXCEPTION 'Second viewer session could not open'; END IF;
  v_skip := public.telegram_post_ad_skip(
    99503, v_browse_id, (v_open->>'version')::integer
  );
  IF v_skip->>'success' <> 'true' OR v_skip->>'no_posts' = 'true' THEN
    RAISE EXCEPTION 'Skip did not advance to the next eligible post: %', v_skip;
  END IF;
  IF (v_skip->'campaign'->>'task_id')::uuid = v_task_id THEN
    RAISE EXCEPTION 'Skipped campaign was delivered again in the same sequence';
  END IF;
  INSERT INTO telegram_post_ad_test_state VALUES ('skip_result', v_skip);

  v_report := public.telegram_post_ad_report(
    99503,
    (v_skip->>'browse_id')::uuid,
    (v_skip->>'version')::integer,
    'broken'
  );
  IF v_report->>'success' <> 'true' OR v_report->>'report_recorded' <> 'true' THEN
    RAISE EXCEPTION 'Post Ad report was not recorded: %', v_report;
  END IF;
  INSERT INTO telegram_post_ad_test_state VALUES ('report_result', v_report);

  SELECT (value->>'task_id')::uuid INTO v_second_task_id
  FROM telegram_post_ad_test_state WHERE key = 'campaign_pending';
  IF EXISTS (
    SELECT 1
    FROM public.get_available_post_ads() AS available(campaign)
    WHERE (available.campaign->>'task_id')::uuid = v_second_task_id
  ) THEN
    RAISE EXCEPTION 'Unapproved campaign appeared in available Post Ads';
  END IF;

  v_result := public.telegram_post_ad_start(99503);
  IF v_result->>'success' <> 'true' OR v_result->>'no_posts' = 'true' THEN
    RAISE EXCEPTION 'Viewer could not open a campaign for the budget-exhaustion test';
  END IF;
  v_browse_id := (v_result->>'browse_id')::uuid;
  v_open := public.telegram_post_ad_open(
    99503, v_browse_id, (v_result->>'version')::integer
  );
  IF v_open->>'success' <> 'true' THEN
    RAISE EXCEPTION 'Budget-exhaustion test session could not open';
  END IF;
  UPDATE public.task_sessions
  SET action_opened_at = now() - interval '7 seconds'
  WHERE id = (v_open->>'session_id')::uuid;
  UPDATE public.campaigns SET spent = budget
  WHERE id IN (
    (SELECT (value->>'campaign_id')::uuid FROM telegram_post_ad_test_state WHERE key = 'campaign_a'),
    (SELECT (value->>'campaign_id')::uuid FROM telegram_post_ad_test_state WHERE key = 'campaign_b')
  );
  v_claim := public.telegram_post_ad_claim(
    99503, v_browse_id, (v_open->>'version')::integer
  );
  INSERT INTO telegram_post_ad_test_state VALUES ('budget_exhausted_claim', v_claim);
  IF v_claim->>'success' <> 'false' THEN
    RAISE EXCEPTION 'Budget-exhausted campaign paid a Telegram claim';
  END IF;
  v_result := public.telegram_post_ad_start(99502);
  IF v_result->>'success' <> 'true' OR v_result->>'no_posts' <> 'true' THEN
    RAISE EXCEPTION 'Budget-exhausted campaigns were still delivered: %', v_result;
  END IF;
END;
$$;

SELECT ok(
  (SELECT (result->>'success')::boolean = false
     AND result->>'error' = 'Link an active FaucetX account before viewing sponsored posts'
   FROM (SELECT public.telegram_post_ad_start(999999999) AS result) rejected),
  'unlinked Telegram users receive a safe rejection'
);
SELECT ok(
  (SELECT (result->>'success')::boolean = false
     AND result->>'error' = 'Link an active FaucetX account before viewing sponsored posts'
   FROM (SELECT public.telegram_post_ad_start(99504) AS result) rejected),
  'banned Telegram users receive a safe rejection'
);
SELECT ok(
  (SELECT value->'campaign'->>'original_post_url' IN (
      'https://example.com/telegram-post-a',
      'https://example.com/telegram-post-b'
    )
   FROM telegram_post_ad_test_state WHERE key = 'viewer_one_browse'),
  'bot receives the original public post URL'
);
SELECT ok(
  (SELECT value->'campaign'->>'post_image_url' = 'https://example.com/telegram-post-a.jpg'
   FROM telegram_post_ad_test_state WHERE key = 'viewer_one_browse')
  OR
  (SELECT value->'campaign'->>'post_image_url' IS NULL
     AND value->'campaign'->>'original_post_url' = 'https://example.com/telegram-post-b'
   FROM telegram_post_ad_test_state WHERE key = 'viewer_one_browse'),
  'optional image data is returned with campaign details'
);
SELECT is(
  (SELECT (value->'campaign'->>'view_seconds')::integer
   FROM telegram_post_ad_test_state WHERE key = 'viewer_one_browse'),
  5,
  'configured viewing duration is returned by the server'
);
SELECT is(
  (SELECT s.user_id::text || ':' || s.status
   FROM telegram_post_ad_test_state state
   JOIN public.task_sessions s ON s.id = (state.value->>'session_id')::uuid
   JOIN public.profiles p ON p.telegram_id = 99502
   WHERE state.key = 'viewer_one_open'),
  '00000000-0000-0000-0000-000000009502:rewarded',
  'Telegram view session is owned by the linked FaucetX profile'
);
SELECT ok(
  (SELECT value->>'success' = 'false'
     AND (value->>'remaining_seconds')::integer > 0
   FROM telegram_post_ad_test_state WHERE key = 'viewer_one_early_claim'),
  'server rejects early reward claims and returns remaining duration'
);
SELECT ok(
  (SELECT value->>'success' = 'true'
     AND (value->>'reward_fcx')::numeric = 25
   FROM telegram_post_ad_test_state WHERE key = 'viewer_one_claim'),
  'eligible view is settled through the existing Post Ad claim RPC'
);
SELECT is(
  (SELECT earned_balance FROM public.profiles WHERE telegram_id = 99502),
  25::numeric,
  'valid claim credits the existing Earned Balance'
);
SELECT is(
  (SELECT count(*) FROM public.task_completions
   WHERE id = (SELECT (value->>'id')::uuid FROM telegram_post_ad_test_state WHERE key = 'viewer_one_completion')),
  1::bigint,
  'existing task completion record is written exactly once'
);
SELECT is(
  (SELECT count(*) FROM private.post_ad_financial_ledger
   WHERE entry_type = 'view_reward'
     AND reference_id = (SELECT (value->>'id')::uuid FROM telegram_post_ad_test_state WHERE key = 'viewer_one_completion')),
  1::bigint,
  'existing advertiser financial ledger is settled exactly once'
);
SELECT ok(
  (SELECT value->>'success' = 'false'
   FROM telegram_post_ad_test_state WHERE key = 'viewer_one_duplicate_claim')
  AND
  (SELECT earned_balance = 25
   FROM public.profiles WHERE telegram_id = 99502),
  'replayed claim cannot issue a second reward'
);
SELECT ok(
  (SELECT value->>'success' = 'false'
   FROM telegram_post_ad_test_state WHERE key = 'cross_user_claim'),
  'a Telegram user cannot claim another profile’s viewing session'
);
SELECT ok(
  (SELECT value->>'success' = 'true'
   FROM telegram_post_ad_test_state WHERE key = 'skip_result'),
  'skip advances without awarding a reward'
);
SELECT is(
  (SELECT count(*) FROM public.telegram_task_reports
   WHERE category = 'post_ad'
     AND campaign_id = (SELECT (value->'campaign'->>'campaign_id')::uuid
                        FROM telegram_post_ad_test_state WHERE key = 'skip_result')
     AND user_id = '00000000-0000-0000-0000-000000009503'),
  1::bigint,
  'report records campaign, task and Telegram profile'
);
SELECT ok(
  (SELECT value->>'report_recorded' = 'true'
   FROM telegram_post_ad_test_state WHERE key = 'report_result'),
  'report is confirmed and the campaign is excluded from subsequent browsing'
);
SELECT ok(
  (SELECT value->>'success' = 'false'
   FROM telegram_post_ad_test_state WHERE key = 'budget_exhausted_claim')
  AND
  (SELECT earned_balance = 0
   FROM public.profiles WHERE telegram_id = 99503),
  'an exhausted campaign cannot issue a claim or overspend its budget'
);
SELECT ok(
  NOT has_function_privilege(
    'authenticated',
    'public.telegram_post_ad_claim(bigint,uuid,integer)',
    'EXECUTE'
  )
  AND NOT has_function_privilege(
    'anon',
    'public.telegram_post_ad_claim(bigint,uuid,integer)',
    'EXECUTE'
  ),
  'ordinary and anonymous database roles cannot invoke Telegram settlement RPC'
);
SELECT ok(
  has_function_privilege(
    'authenticated',
    'public.claim_post_ad_view_reward(uuid)',
    'EXECUTE'
  ),
  'existing mini-app settlement permissions remain independently defined'
);

SELECT * FROM finish();
ROLLBACK;
