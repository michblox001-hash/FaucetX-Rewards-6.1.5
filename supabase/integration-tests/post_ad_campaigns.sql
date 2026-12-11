BEGIN;
SET LOCAL request.jwt.claim.role = 'service_role';

INSERT INTO auth.users (id) VALUES
  ('00000000-0000-0000-0000-000000000811'),
  ('00000000-0000-0000-0000-000000000812'),
  ('00000000-0000-0000-0000-000000000813'),
  ('00000000-0000-0000-0000-000000000814'),
  ('00000000-0000-0000-0000-000000000815'),
  ('00000000-0000-0000-0000-000000000816');
INSERT INTO public.profiles (id, telegram_id) VALUES
  ('00000000-0000-0000-0000-000000000811', 100811),
  ('00000000-0000-0000-0000-000000000812', 100812),
  ('00000000-0000-0000-0000-000000000813', 100813),
  ('00000000-0000-0000-0000-000000000814', 100814),
  ('00000000-0000-0000-0000-000000000815', 100815),
  ('00000000-0000-0000-0000-000000000816', 100816);
INSERT INTO public.advertisers (user_id, wallet_balance, status)
VALUES ('00000000-0000-0000-0000-000000000811', 0.05, 'active');
INSERT INTO public.admin_users (user_id, role)
VALUES
  ('00000000-0000-0000-0000-000000000813', 'admin'),
  ('00000000-0000-0000-0000-000000000814', 'moderator'),
  ('00000000-0000-0000-0000-000000000815', 'finance_admin'),
  ('00000000-0000-0000-0000-000000000816', 'super_admin');
UPDATE public.platform_settings
SET minimum_campaign_budget_usd = 0.10, exchange_rate_fcx_usd = 0.001
WHERE id = 1;

DO $$
DECLARE
  v_result jsonb;
  v_campaign_id uuid;
  v_task_id uuid;
  v_session_id uuid;
  v_competing_session_id uuid;
  v_available jsonb;
  v_eligibility jsonb;
  v_claim jsonb;
  v_repeat_claim jsonb;
  v_completion_count integer;
  v_refund numeric;
  v_balance_before numeric;
BEGIN
  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000811', true);

  v_result := public.create_post_ad_campaign('', '', 'https://example.com/post', NULL, 25, 0.2, 7);
  IF v_result->>'error_code' <> 'invalid_fields' THEN
    RAISE EXCEPTION 'Missing Post Ad fields were accepted';
  END IF;
  v_result := public.create_post_ad_campaign('Test post', 'Campaign description', 'http://example.com/post', NULL, 25, 0.2, 7);
  IF v_result->>'error_code' <> 'invalid_url' THEN
    RAISE EXCEPTION 'Non-HTTPS original post URL was accepted';
  END IF;
  v_result := public.create_post_ad_campaign('Test post', 'Campaign description', 'https://example.com/post', NULL, 25, 0.05, 7);
  IF v_result->>'error_code' <> 'minimum_campaign_budget_not_met'
     OR (v_result->>'minimum_budget_usd')::numeric <> 0.10 THEN
    RAISE EXCEPTION 'Configured minimum campaign budget was not enforced';
  END IF;
  v_result := public.create_post_ad_campaign('Test post', 'Campaign description', 'https://example.com/post', NULL, 25, 0.2, 7);
  IF v_result->>'error_code' <> 'insufficient_advertising_balance'
     OR (v_result->>'shortfall_usd')::numeric <> 0.15 THEN
    RAISE EXCEPTION 'Insufficient advertising balance was not rejected with the shortfall';
  END IF;
  IF (SELECT count(*) FROM public.campaigns WHERE advertiser_id = (
        SELECT id FROM public.advertisers WHERE user_id = '00000000-0000-0000-0000-000000000811'
      )) <> 0 THEN
    RAISE EXCEPTION 'Rejected campaign submissions left campaign records';
  END IF;

  UPDATE public.advertisers SET wallet_balance = 1
  WHERE user_id = '00000000-0000-0000-0000-000000000811';
  v_result := public.create_post_ad_campaign(
    'Approved post', 'A public sponsored post for the integration test',
    'https://example.com/post/approved', 'https://example.com/post.jpg', 25, 0.2, 7
  );
  IF v_result->>'success' <> 'true' OR (v_result->>'max_views')::integer <> 8 THEN
    RAISE EXCEPTION 'Valid campaign creation failed';
  END IF;
  v_campaign_id := (v_result->>'campaign_id')::uuid;
  v_task_id := (v_result->>'task_id')::uuid;
  IF (SELECT wallet_balance FROM public.advertisers
      WHERE user_id = '00000000-0000-0000-0000-000000000811') <> 0.8 THEN
    RAISE EXCEPTION 'Campaign budget was not reserved from the advertiser balance';
  END IF;
  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000812', true);
  IF EXISTS (SELECT 1 FROM public.get_available_post_ads()) THEN
    RAISE EXCEPTION 'Pending campaign was visible before admin approval';
  END IF;
  v_result := public.start_post_ad_view_session(v_task_id);
  IF v_result->>'success' <> 'false' THEN
    RAISE EXCEPTION 'Pending campaign allowed a viewing session';
  END IF;

  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000812', true);
  IF public.post_ad_has_permission('post_ad.settlement.inspect') IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'Ordinary user received a privileged Post Ad permission';
  END IF;
  FOREACH v_result IN ARRAY ARRAY[
    public.manage_post_ad_campaign(v_task_id, 'approve', NULL),
    public.manage_post_ad_campaign(v_task_id, 'reject', 'unauthorized rejection'),
    public.manage_post_ad_campaign(v_task_id, 'pause', NULL),
    public.manage_post_ad_campaign(v_task_id, 'resume', NULL)
  ] LOOP
    IF v_result->>'success' <> 'false' THEN
      RAISE EXCEPTION 'Ordinary user performed Post Ad admin operation: %', v_result;
    END IF;
  END LOOP;
  v_result := public.refund_post_ad_campaign(v_task_id);
  IF v_result->>'success' <> 'false' THEN
    RAISE EXCEPTION 'Ordinary user invoked the Post Ad refund RPC';
  END IF;
  BEGIN
    PERFORM public.get_post_ad_admin_details(v_task_id);
    RAISE EXCEPTION 'Unauthorized user read Post Ad settlement details';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM = 'Unauthorized user read Post Ad settlement details' THEN RAISE; END IF;
  END;

  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000814', true);
  v_result := public.manage_post_ad_campaign(v_task_id, 'approve', NULL);
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Moderator could not approve campaign'; END IF;
  v_result := public.manage_post_ad_campaign(v_task_id, 'pause', NULL);
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Moderator could not pause campaign'; END IF;
  v_result := public.manage_post_ad_campaign(v_task_id, 'resume', NULL);
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Moderator could not resume campaign'; END IF;
  v_result := public.manage_post_ad_campaign(v_task_id, 'reject', 'moderator must not refund');
  IF v_result->>'success' <> 'false' THEN RAISE EXCEPTION 'Moderator triggered a rejection refund'; END IF;
  BEGIN
    PERFORM public.get_post_ad_admin_details(v_task_id);
    RAISE EXCEPTION 'Moderator inspected Post Ad settlements';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM = 'Moderator inspected Post Ad settlements' THEN RAISE; END IF;
  END;

  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000815', true);
  FOREACH v_result IN ARRAY ARRAY[
    public.manage_post_ad_campaign(v_task_id, 'approve', NULL),
    public.manage_post_ad_campaign(v_task_id, 'reject', 'finance role must not review'),
    public.manage_post_ad_campaign(v_task_id, 'pause', NULL),
    public.manage_post_ad_campaign(v_task_id, 'resume', NULL)
  ] LOOP
    IF v_result->>'success' <> 'false' THEN
      RAISE EXCEPTION 'Finance admin performed campaign review operation: %', v_result;
    END IF;
  END LOOP;
  v_result := public.get_post_ad_admin_details(v_task_id);
  IF v_result->>'claim_count' <> '0' THEN
    RAISE EXCEPTION 'Finance admin settlement inspection returned unexpected claims';
  END IF;

  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000813', true);
  v_result := public.manage_post_ad_campaign(v_task_id, 'pause', NULL);
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Admin could not pause campaign'; END IF;
  v_result := public.manage_post_ad_campaign(v_task_id, 'resume', NULL);
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Admin could not resume campaign'; END IF;

  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000816', true);
  IF public.post_ad_has_permission('admin_post_ad_settlement') IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'Unknown permission name granted access to a super admin';
  END IF;
  v_result := public.manage_post_ad_campaign(v_task_id, 'pause', NULL);
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Super admin could not pause campaign'; END IF;
  v_result := public.manage_post_ad_campaign(v_task_id, 'resume', NULL);
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Super admin could not resume campaign'; END IF;
  v_result := public.get_post_ad_admin_details(v_task_id);
  IF v_result->>'claim_count' <> '0' THEN
    RAISE EXCEPTION 'Super admin settlement inspection returned unexpected claims';
  END IF;
  v_result := public.manage_post_ad_campaign(v_task_id, 'approve', NULL);
  IF v_result->>'success' <> 'false'
     OR (SELECT wallet_balance FROM public.advertisers
         WHERE user_id = '00000000-0000-0000-0000-000000000811') <> 0.8
     OR (SELECT count(*) FROM private.post_ad_financial_ledger
         WHERE campaign_id = v_campaign_id AND entry_type = 'reservation') <> 1 THEN
    RAISE EXCEPTION 'Repeated approval created a second funding reservation';
  END IF;

  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000813', true);
  v_result := public.manage_post_ad_campaign(v_task_id, 'pause', NULL);
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Admin could not pause campaign'; END IF;
  v_result := public.manage_post_ad_campaign(v_task_id, 'resume', NULL);
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Admin could not resume campaign'; END IF;

  UPDATE public.campaigns SET post_ad_view_seconds = 5, post_ad_max_views = 1
  WHERE id = v_campaign_id;
  UPDATE public.sponsored_tasks
  SET task_config = jsonb_set(task_config, '{post_ad,view_seconds}', '5'::jsonb)
  WHERE id = v_task_id;

  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000812', true);
  SELECT campaign
  INTO v_available
  FROM public.get_available_post_ads() AS ads(campaign)
  LIMIT 1;
  IF v_available->>'task_id' <> v_task_id::text THEN
    RAISE EXCEPTION 'Approved and funded campaign was not available to users';
  END IF;
  v_result := public.start_post_ad_view_session(v_task_id);
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'View session could not be created'; END IF;
  v_session_id := (v_result->>'session_id')::uuid;
  IF public.start_post_ad_view_session(v_task_id)->>'session_id' <> v_session_id::text THEN
    RAISE EXCEPTION 'Starting again did not return the existing view session';
  END IF;
  v_result := public.complete_task(v_task_id, '{}'::jsonb);
  IF v_result->>'success' <> 'false' THEN
    RAISE EXCEPTION 'Generic task completion bypassed the Post Ad view flow';
  END IF;
  v_result := public.mark_task_action_opened(v_session_id);
  IF v_result->>'success' <> 'false'
     OR (SELECT action_opened_at FROM public.task_sessions WHERE id = v_session_id) IS NOT NULL THEN
    RAISE EXCEPTION 'Generic task action opened the Post Ad viewing timer';
  END IF;
  v_result := public.verify_task_session(v_session_id, '{}'::jsonb);
  IF v_result->>'success' <> 'false' THEN
    RAISE EXCEPTION 'Generic task verification bypassed the Post Ad view flow';
  END IF;
  v_result := public.start_post_ad_view_session(v_task_id);
  IF v_result->>'success' <> 'true' THEN
    RAISE EXCEPTION 'Post Ad session could not recover from rejected generic verification';
  END IF;
  v_result := public.mark_task_action_opened(v_session_id);
  IF v_result->>'success' <> 'false'
     OR (SELECT action_opened_at FROM public.task_sessions WHERE id = v_session_id) IS NOT NULL THEN
    RAISE EXCEPTION 'Generic task action opened a recovered Post Ad viewing timer';
  END IF;
  v_result := public.open_post_ad_view(v_session_id);
  IF v_result->>'success' <> 'true'
     OR v_result->>'original_post_url' <> 'https://example.com/post/approved' THEN
    RAISE EXCEPTION 'Original post URL was not returned for the authenticated session';
  END IF;
  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000816', true);
  v_result := public.start_post_ad_view_session(v_task_id);
  IF v_result->>'success' <> 'true' THEN
    RAISE EXCEPTION 'Second user could not compete for the last available view';
  END IF;
  v_competing_session_id := (v_result->>'session_id')::uuid;
  PERFORM public.open_post_ad_view(v_competing_session_id);
  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000812', true);
  v_eligibility := public.check_post_ad_view_eligibility(v_session_id);
  IF (v_eligibility->>'eligible')::boolean THEN
    RAISE EXCEPTION 'View became eligible before the server-side duration elapsed';
  END IF;
  v_claim := public.claim_post_ad_view_reward(v_session_id);
  IF v_claim->>'success' <> 'false' THEN
    RAISE EXCEPTION 'Early reward claim was accepted';
  END IF;
  UPDATE public.task_sessions
  SET action_opened_at = clock_timestamp() - interval '6 seconds'
  WHERE id = v_session_id;
  v_eligibility := public.check_post_ad_view_eligibility(v_session_id);
  IF NOT (v_eligibility->>'eligible')::boolean THEN
    RAISE EXCEPTION 'View did not become eligible after the required server duration';
  END IF;
  v_claim := public.claim_post_ad_view_reward(v_session_id);
  IF v_claim->>'success' <> 'true'
     OR (v_claim->>'reward_fcx')::numeric <> 25
     OR (v_claim->>'earned_balance')::numeric <> 25
     OR v_claim->>'settlement_reference' IS NULL THEN
    RAISE EXCEPTION 'Post Ad reward did not settle to Earned Balance';
  END IF;
  v_repeat_claim := public.claim_post_ad_view_reward(v_session_id);
  IF v_repeat_claim->>'settlement_reference' <> v_claim->>'settlement_reference' THEN
    RAISE EXCEPTION 'Duplicate claim was not idempotent';
  END IF;
  IF (SELECT earned_balance FROM public.profiles WHERE id = '00000000-0000-0000-0000-000000000812') <> 25
     OR (SELECT wallet_balance FROM public.profiles WHERE id = '00000000-0000-0000-0000-000000000812') <> 25 THEN
    RAISE EXCEPTION 'Earned and wallet balances do not match the settled reward';
  END IF;
  SELECT count(*) INTO v_completion_count FROM public.task_completions
  WHERE task_id = v_task_id AND user_id = '00000000-0000-0000-0000-000000000812';
  IF v_completion_count <> 1 THEN RAISE EXCEPTION 'Duplicate user/campaign claim was recorded'; END IF;
  IF (SELECT status FROM public.campaigns WHERE id = v_campaign_id) <> 'completed'
     OR (SELECT status FROM public.sponsored_tasks WHERE id = v_task_id) <> 'completed' THEN
    RAISE EXCEPTION 'Campaign did not auto-complete at the view target';
  END IF;
  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000816', true);
  v_result := public.claim_post_ad_view_reward(v_competing_session_id);
  IF v_result->>'success' <> 'false' THEN
    RAISE EXCEPTION 'A second user claimed after the final campaign view was awarded';
  END IF;
  SELECT post_ad_refunded_usd INTO v_refund FROM public.campaigns WHERE id = v_campaign_id;
  IF v_refund <> 0.175 THEN RAISE EXCEPTION 'Unused campaign funds were not refunded at completion'; END IF;

  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000813', true);
  v_result := public.get_post_ad_admin_details(v_task_id);
  IF jsonb_array_length(v_result->'claims') <> 1
     OR v_result->'claims'->0->>'settlement_reference' <> v_claim->>'settlement_reference' THEN
    RAISE EXCEPTION 'Admin settlement details did not include the completed claim';
  END IF;

  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000811', true);
  v_result := public.create_post_ad_campaign(
    'Budget exhausted post', 'A sponsored post for budget exhaustion testing',
    'https://example.com/post/budget', NULL, 100, 0.1, 7
  );
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Budget exhaustion campaign creation failed'; END IF;
  v_task_id := (v_result->>'task_id')::uuid;
  v_campaign_id := (v_result->>'campaign_id')::uuid;
  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000813', true);
  v_result := public.manage_post_ad_campaign(v_task_id, 'approve', NULL);
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Budget exhaustion campaign approval failed'; END IF;
  UPDATE public.campaigns SET post_ad_view_seconds = 5 WHERE id = v_campaign_id;
  UPDATE public.sponsored_tasks
  SET task_config = jsonb_set(task_config, '{post_ad,view_seconds}', '5'::jsonb)
  WHERE id = v_task_id;

  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000812', true);
  v_result := public.start_post_ad_view_session(v_task_id);
  IF v_result->>'success' <> 'true' THEN
    RAISE EXCEPTION 'Budget exhaustion view session could not be created: %', v_result;
  END IF;
  v_session_id := (v_result->>'session_id')::uuid;
  PERFORM public.open_post_ad_view(v_session_id);
  UPDATE public.task_sessions
  SET action_opened_at = clock_timestamp() - interval '6 seconds'
  WHERE id = v_session_id;
  v_claim := public.claim_post_ad_view_reward(v_session_id);
  IF v_claim->>'success' <> 'true'
     OR (SELECT status FROM public.campaigns WHERE id = v_campaign_id) <> 'completed'
     OR (SELECT status FROM public.sponsored_tasks WHERE id = v_task_id) <> 'completed'
     OR (SELECT spent FROM public.campaigns WHERE id = v_campaign_id) <> 0.1
     OR (SELECT post_ad_refunded_usd FROM public.campaigns WHERE id = v_campaign_id) <> 0 THEN
    RAISE EXCEPTION 'Budget exhaustion failed: claim %, campaign status %, task status %, spent %, refunded %, view cost %',
      v_claim,
      (SELECT status FROM public.campaigns WHERE id = v_campaign_id),
      (SELECT status FROM public.sponsored_tasks WHERE id = v_task_id),
      (SELECT spent FROM public.campaigns WHERE id = v_campaign_id),
      (SELECT post_ad_refunded_usd FROM public.campaigns WHERE id = v_campaign_id),
      (SELECT post_ad_view_cost_usd FROM public.campaigns WHERE id = v_campaign_id);
  END IF;

  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000811', true);
  v_result := public.create_post_ad_campaign(
    'Rejected post', 'A second public sponsored post for rejection testing',
    'https://example.com/post/rejected', NULL, 25, 0.1, 7
  );
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Second valid campaign creation failed'; END IF;
  v_task_id := (v_result->>'task_id')::uuid;
  v_campaign_id := (v_result->>'campaign_id')::uuid;
  SELECT wallet_balance INTO v_balance_before
  FROM public.advertisers WHERE user_id = '00000000-0000-0000-0000-000000000811';
  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000814', true);
  v_result := public.manage_post_ad_campaign(v_task_id, 'reject', 'moderator cannot refund');
  IF v_result->>'success' <> 'true'
     OR (SELECT status FROM public.campaigns WHERE id = v_campaign_id) <> 'rejected' THEN
    RAISE EXCEPTION 'Moderator could not reject the pending campaign';
  END IF;
  IF (SELECT status FROM public.campaigns WHERE id = v_campaign_id) <> 'rejected'
     OR (SELECT post_ad_refunded_usd FROM public.campaigns WHERE id = v_campaign_id) <> 0
     OR (SELECT wallet_balance FROM public.advertisers
         WHERE user_id = '00000000-0000-0000-0000-000000000811') <> v_balance_before THEN
    RAISE EXCEPTION 'Moderator rejection improperly refunded advertiser funds';
  END IF;
  v_result := public.refund_post_ad_campaign(v_task_id);
  IF v_result->>'success' <> 'false' THEN
    RAISE EXCEPTION 'Moderator invoked the Post Ad refund RPC';
  END IF;
  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000815', true);
  v_result := public.manage_post_ad_campaign(v_task_id, 'reject', 'finance cannot review');
  IF v_result->>'success' <> 'false'
     OR (SELECT status FROM public.campaigns WHERE id = v_campaign_id) <> 'rejected' THEN
    RAISE EXCEPTION 'Finance admin rejection changed campaign state or reserved funds';
  END IF;
  v_result := public.refund_post_ad_campaign(v_task_id);
  IF v_result->>'success' <> 'true'
     OR (v_result->>'refund_usd')::numeric <> 0.1
     OR v_result->>'already_refunded' <> 'false' THEN
    RAISE EXCEPTION 'Finance admin could not refund the rejected campaign';
  END IF;
  v_result := public.refund_post_ad_campaign(v_task_id);
  IF v_result->>'success' <> 'true'
     OR (v_result->>'refund_usd')::numeric <> 0
     OR v_result->>'already_refunded' <> 'true' THEN
    RAISE EXCEPTION 'Repeated refund was not idempotent';
  END IF;
  IF (SELECT wallet_balance FROM public.advertisers
      WHERE user_id = '00000000-0000-0000-0000-000000000811') <> v_balance_before + 0.1
     OR (SELECT count(*) FROM private.post_ad_financial_ledger
         WHERE campaign_id = v_campaign_id AND entry_type = 'refund') <> 1 THEN
    RAISE EXCEPTION 'Refund credited the advertiser more than once';
  END IF;
  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000816', true);
  v_result := public.refund_post_ad_campaign(v_task_id);
  IF v_result->>'success' <> 'true' OR v_result->>'already_refunded' <> 'true' THEN
    RAISE EXCEPTION 'Super admin could not confirm an already-completed refund';
  END IF;
  IF (SELECT status FROM public.campaigns WHERE id = v_campaign_id) <> 'rejected'
     OR (SELECT status FROM public.sponsored_tasks WHERE id = v_task_id) <> 'rejected'
     OR (SELECT post_ad_refunded_usd FROM public.campaigns WHERE id = v_campaign_id) <> 0.1 THEN
    RAISE EXCEPTION 'Campaign rejection and refund did not preserve the rejected status';
  END IF;

  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000811', true);
  v_result := public.create_post_ad_campaign(
    'Expired post', 'A sponsored post for campaign expiration testing',
    'https://example.com/post/expired', NULL, 25, 0.1, 7
  );
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Expiration campaign creation failed'; END IF;
  v_task_id := (v_result->>'task_id')::uuid;
  v_campaign_id := (v_result->>'campaign_id')::uuid;
  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000816', true);
  v_result := public.manage_post_ad_campaign(v_task_id, 'approve', NULL);
  IF v_result->>'success' <> 'true' THEN RAISE EXCEPTION 'Expiration campaign approval failed'; END IF;
  UPDATE public.campaigns SET ends_at = now() - interval '1 second' WHERE id = v_campaign_id;
  UPDATE public.sponsored_tasks SET expires_at = now() - interval '1 second' WHERE id = v_task_id;
  PERFORM set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000812', true);
  PERFORM * FROM public.get_available_post_ads();
  IF (SELECT status FROM public.campaigns WHERE id = v_campaign_id) <> 'completed'
     OR (SELECT status FROM public.sponsored_tasks WHERE id = v_task_id) <> 'completed'
     OR (SELECT post_ad_refunded_usd FROM public.campaigns WHERE id = v_campaign_id) <> 0.1 THEN
    RAISE EXCEPTION 'Expired campaign did not complete and refund remaining budget';
  END IF;
END;
$$;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000814', true);
DO $$
DECLARE
  v_task_id uuid;
  v_rows integer;
BEGIN
  SELECT id INTO v_task_id
  FROM public.sponsored_tasks
  WHERE task_config->'post_ad'->>'version' = '1'
  ORDER BY created_at
  LIMIT 1;
  SELECT count(*) INTO v_rows
  FROM public.task_completions
  WHERE task_id = v_task_id;
  IF v_rows <> 0 THEN RAISE EXCEPTION 'Moderator read Post Ad task completions directly'; END IF;
  SELECT count(*) INTO v_rows
  FROM public.task_sessions
  WHERE task_id = v_task_id;
  IF v_rows <> 0 THEN RAISE EXCEPTION 'Moderator read Post Ad sessions directly'; END IF;
  SELECT count(*) INTO v_rows
  FROM public.transactions tx
  JOIN public.task_completions tc ON tc.id = tx.reference_id
  WHERE tc.task_id = v_task_id AND tx.type = 'task';
  IF v_rows <> 0 THEN RAISE EXCEPTION 'Moderator read Post Ad settlement transactions directly'; END IF;
END;
$$;

RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000811', true);
DO $$
DECLARE
  v_task_id uuid;
  v_campaign_id uuid;
  v_rows integer;
BEGIN
  SELECT t.id, t.campaign_id INTO v_task_id, v_campaign_id
  FROM public.sponsored_tasks t
  WHERE t.advertiser_id = (
    SELECT id FROM public.advertisers WHERE user_id = '00000000-0000-0000-0000-000000000811'
  )
    AND t.task_config->'post_ad'->>'version' = '1'
  ORDER BY t.created_at
  LIMIT 1;
  UPDATE public.sponsored_tasks SET status = 'active' WHERE id = v_task_id;
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows <> 0 THEN RAISE EXCEPTION 'Advertiser changed Post Ad task status directly'; END IF;
  UPDATE public.campaigns SET status = 'active' WHERE id = v_campaign_id;
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows <> 0 THEN RAISE EXCEPTION 'Advertiser changed Post Ad campaign status directly'; END IF;
  DELETE FROM public.sponsored_tasks WHERE id = v_task_id;
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows <> 0 THEN RAISE EXCEPTION 'Advertiser deleted a Post Ad task directly'; END IF;

  BEGIN
    UPDATE public.advertisers SET wallet_balance = wallet_balance + 10
    WHERE user_id = auth.uid();
    RAISE EXCEPTION 'Advertiser changed advertising balance directly';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;

  BEGIN
    INSERT INTO public.campaigns (
      advertiser_id, name, description, budget, reward_per_action, action_type,
      target_url, status, post_ad_reward_fcx, post_ad_view_seconds,
      post_ad_duration_days, post_ad_max_views, post_ad_view_cost_usd
    )
    VALUES (
      (SELECT id FROM public.advertisers WHERE user_id = auth.uid()),
      'Directly inserted Post Ad', 'Must be rejected by RLS', 0.10, 25, 'complete',
      'https://example.com/direct', 'pending_approval', 25, 30, 7, 1, 0.025
    );
    RAISE EXCEPTION 'Advertiser inserted a Post Ad campaign directly';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
  BEGIN
    INSERT INTO public.sponsored_tasks (
      advertiser_id, campaign_id, title, description, category, url, reward_amount,
      task_type, target_count, max_participants, budget, status, verification_method,
      task_config
    )
    SELECT advertiser_id, campaign_id, title, description, category, url, reward_amount,
      task_type, target_count, max_participants, budget, status, verification_method,
      task_config
    FROM public.sponsored_tasks
    WHERE id = v_task_id;
    RAISE EXCEPTION 'Advertiser inserted a Post Ad task directly';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
END;
$$;

RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000812', true);
DO $$
BEGIN
  BEGIN
    INSERT INTO public.advertisers (user_id, wallet_balance, status)
    VALUES (auth.uid(), 100, 'active');
    RAISE EXCEPTION 'User created a funded advertiser account directly';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
END;
$$;

RESET ROLE;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000000813', true);
DO $$
DECLARE
  v_task_id uuid;
  v_campaign_id uuid;
  v_rows integer;
BEGIN
  SELECT t.id, t.campaign_id INTO v_task_id, v_campaign_id
  FROM public.sponsored_tasks t
  WHERE t.task_config->'post_ad'->>'version' = '1'
  ORDER BY t.created_at
  LIMIT 1;
  UPDATE public.sponsored_tasks SET status = 'paused' WHERE id = v_task_id;
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows <> 0 THEN RAISE EXCEPTION 'Admin changed Post Ad task status directly'; END IF;
  DELETE FROM public.sponsored_tasks WHERE id = v_task_id;
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows <> 0 THEN RAISE EXCEPTION 'Admin deleted a Post Ad task directly'; END IF;
  BEGIN
    INSERT INTO public.sponsored_tasks (
      advertiser_id, campaign_id, title, description, category, url, reward_amount,
      task_type, target_count, max_participants, budget, status, verification_method,
      task_config
    )
    SELECT advertiser_id, campaign_id, title, description, category, url, reward_amount,
      task_type, target_count, max_participants, budget, status, verification_method,
      task_config
    FROM public.sponsored_tasks
    WHERE id = v_task_id;
    RAISE EXCEPTION 'Admin inserted a Post Ad task directly';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
  BEGIN
    UPDATE public.task_sessions SET status = 'rewarded' WHERE task_id = v_task_id;
    RAISE EXCEPTION 'Admin changed task sessions directly';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
END;
$$;

ROLLBACK;
