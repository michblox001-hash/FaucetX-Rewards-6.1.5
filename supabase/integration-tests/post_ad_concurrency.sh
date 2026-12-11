#!/usr/bin/env bash
set -euo pipefail

: "${POST_AD_TEST_DATABASE_URL:?Set this to a disposable local Development database URL}"
if ! command -v psql >/dev/null 2>&1; then
  echo "psql is required for the Post Ad concurrency integration test." >&2
  exit 2
fi

database_host=$(python3 -c 'from urllib.parse import urlparse; import sys; print(urlparse(sys.argv[1]).hostname or "")' "$POST_AD_TEST_DATABASE_URL")
case "$database_host" in
  localhost|127.0.0.1|::1) ;;
  *)
    echo "Refusing to run against a non-local database host." >&2
    exit 2
    ;;
esac

mapfile -t fixture_ids < <(python3 -c 'import uuid; print("\n".join(str(uuid.uuid4()) for _ in range(4)))')
advertiser_id=${fixture_ids[0]}
viewer_a_id=${fixture_ids[1]}
viewer_b_id=${fixture_ids[2]}
admin_id=${fixture_ids[3]}
title_a="Post Ad race same-session ${advertiser_id}"
title_b="Post Ad race last-view ${advertiser_id}"
work_dir=$(mktemp -d)

cleanup() {
  if ! psql "$POST_AD_TEST_DATABASE_URL" -Xq -v ON_ERROR_STOP=1 \
    -v advertiser_id="$advertiser_id" \
    -v viewer_a_id="$viewer_a_id" \
    -v viewer_b_id="$viewer_b_id" \
    -v admin_id="$admin_id" \
    -v title_a="$title_a" \
    -v title_b="$title_b" <<'SQL' >/dev/null
DELETE FROM public.transactions
WHERE user_id IN (:'viewer_a_id'::uuid, :'viewer_b_id'::uuid)
  AND reference_id IN (
    SELECT tc.id
    FROM public.task_completions tc
    JOIN public.sponsored_tasks t ON t.id = tc.task_id
    WHERE t.title IN (:'title_a', :'title_b')
  );
DELETE FROM public.task_sessions
WHERE task_id IN (
  SELECT id FROM public.sponsored_tasks WHERE title IN (:'title_a', :'title_b')
);
DELETE FROM public.task_completions
WHERE task_id IN (
  SELECT id FROM public.sponsored_tasks WHERE title IN (:'title_a', :'title_b')
);
DELETE FROM private.post_ad_financial_ledger
WHERE task_id IN (
  SELECT id FROM public.sponsored_tasks WHERE title IN (:'title_a', :'title_b')
);
DELETE FROM private.post_ad_campaign_audit
WHERE task_id IN (
  SELECT id FROM public.sponsored_tasks WHERE title IN (:'title_a', :'title_b')
);
DELETE FROM public.sponsored_tasks WHERE title IN (:'title_a', :'title_b');
DELETE FROM public.campaigns
WHERE name IN (:'title_a', :'title_b');
DELETE FROM public.advertisers WHERE user_id = :'advertiser_id'::uuid;
DELETE FROM public.admin_users WHERE user_id = :'admin_id'::uuid;
DELETE FROM public.profiles
WHERE id IN (:'advertiser_id'::uuid, :'viewer_a_id'::uuid, :'viewer_b_id'::uuid, :'admin_id'::uuid);
DELETE FROM auth.users
WHERE id IN (:'advertiser_id'::uuid, :'viewer_a_id'::uuid, :'viewer_b_id'::uuid, :'admin_id'::uuid);
SQL
  then
    echo "Could not clean up Post Ad concurrency fixtures; inspect the local test database." >&2
  fi
  rm -f "$work_dir/start_a" "$work_dir/start_b" "$work_dir/claim_a" "$work_dir/claim_b"
  rmdir "$work_dir" 2>/dev/null || true
}
trap cleanup EXIT

psql "$POST_AD_TEST_DATABASE_URL" -Xq -v ON_ERROR_STOP=1 \
  -v advertiser_id="$advertiser_id" \
  -v viewer_a_id="$viewer_a_id" \
  -v viewer_b_id="$viewer_b_id" \
  -v admin_id="$admin_id" \
  -v title_a="$title_a" \
  -v title_b="$title_b" <<'SQL'
BEGIN;
INSERT INTO auth.users (id) VALUES
  (:'advertiser_id'::uuid), (:'viewer_a_id'::uuid),
  (:'viewer_b_id'::uuid), (:'admin_id'::uuid);
INSERT INTO public.profiles (id, telegram_id) VALUES
  (:'advertiser_id'::uuid, 900000001),
  (:'viewer_a_id'::uuid, 900000002),
  (:'viewer_b_id'::uuid, 900000003),
  (:'admin_id'::uuid, 900000004);
INSERT INTO public.advertisers (user_id, wallet_balance, status)
VALUES (:'advertiser_id'::uuid, 1000000000, 'active');
INSERT INTO public.admin_users (user_id, role)
VALUES (:'admin_id'::uuid, 'super_admin');

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', :'advertiser_id', true);
SELECT set_config('post_ad.test.title_a', :'title_a', true);
SELECT set_config('post_ad.test.title_b', :'title_b', true);
DO $$
DECLARE
  v_budget numeric;
  v_reward numeric;
  v_rate numeric;
  v_result jsonb;
BEGIN
  SELECT GREATEST(0.10, minimum_campaign_budget_usd), exchange_rate_fcx_usd
  INTO v_budget, v_rate
  FROM public.platform_settings WHERE id = 1;
  IF v_rate IS NULL OR v_rate <= 0 THEN
    RAISE EXCEPTION 'Exchange rate is not configured';
  END IF;
  v_reward := round(v_budget / v_rate, 4);
  IF v_reward <= 0 OR v_reward > 1000000000000 THEN
    RAISE EXCEPTION 'Configured price cannot produce a one-view test campaign';
  END IF;
  v_result := public.create_post_ad_campaign(
    current_setting('post_ad.test.title_a'), 'Concurrency integration fixture',
    'https://example.com/post-ad-race-a', NULL, v_reward, v_budget, 1
  );
  IF v_result->>'success' <> 'true' THEN
    RAISE EXCEPTION 'Could not create first fixture campaign: %', v_result;
  END IF;
  v_result := public.create_post_ad_campaign(
    current_setting('post_ad.test.title_b'), 'Concurrency integration fixture',
    'https://example.com/post-ad-race-b', NULL, v_reward, v_budget, 1
  );
  IF v_result->>'success' <> 'true' THEN
    RAISE EXCEPTION 'Could not create second fixture campaign: %', v_result;
  END IF;
END;
$$;
RESET ROLE;

UPDATE public.campaigns
SET post_ad_view_seconds = 5, post_ad_max_views = 1
WHERE name IN (:'title_a', :'title_b');
UPDATE public.sponsored_tasks
SET target_count = 1, max_participants = 1
WHERE title IN (:'title_a', :'title_b');

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', :'admin_id', true);
DO $$
DECLARE
  v_task record;
  v_result jsonb;
BEGIN
  FOR v_task IN
    SELECT id FROM public.sponsored_tasks
    WHERE title IN (
      current_setting('post_ad.test.title_a'),
      current_setting('post_ad.test.title_b')
    )
  LOOP
    v_result := public.manage_post_ad_campaign(v_task.id, 'approve', NULL);
    IF v_result->>'success' <> 'true' THEN
      RAISE EXCEPTION 'Could not approve concurrency fixture: %', v_result;
    END IF;
  END LOOP;
END;
$$;
COMMIT;
SQL

task_a=$(psql "$POST_AD_TEST_DATABASE_URL" -XAtq -v ON_ERROR_STOP=1 \
  -c "SELECT id FROM public.sponsored_tasks WHERE title = '$title_a'")
task_b=$(psql "$POST_AD_TEST_DATABASE_URL" -XAtq -v ON_ERROR_STOP=1 \
  -c "SELECT id FROM public.sponsored_tasks WHERE title = '$title_b'")

rpc() {
  local user_id=$1
  local expression=$2
  psql "$POST_AD_TEST_DATABASE_URL" -XAtq -v ON_ERROR_STOP=1 \
    -c "BEGIN; SET LOCAL ROLE authenticated; SELECT set_config('request.jwt.claim.sub', '$user_id', true); SELECT $expression; COMMIT;"
}

rpc "$viewer_a_id" "public.start_post_ad_view_session('$task_a'::uuid)" >"$work_dir/start_a" &
start_a_pid=$!
rpc "$viewer_a_id" "public.start_post_ad_view_session('$task_a'::uuid)" >"$work_dir/start_b" &
start_b_pid=$!
wait "$start_a_pid"
wait "$start_b_pid"

start_a=$(tail -n 1 "$work_dir/start_a")
start_b=$(tail -n 1 "$work_dir/start_b")
session_a=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["session_id"])' <<<"$start_a")
session_b=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["session_id"])' <<<"$start_b")
if [ "$session_a" != "$session_b" ]; then
  echo "Concurrent start requests created different sessions." >&2
  exit 1
fi

rpc "$viewer_a_id" "public.open_post_ad_view('$session_a'::uuid)" >/dev/null
sleep 5.2
rpc "$viewer_a_id" "public.claim_post_ad_view_reward('$session_a'::uuid)" >"$work_dir/claim_a" &
claim_a_pid=$!
rpc "$viewer_a_id" "public.claim_post_ad_view_reward('$session_a'::uuid)" >"$work_dir/claim_b" &
claim_b_pid=$!
wait "$claim_a_pid"
wait "$claim_b_pid"

claim_a=$(tail -n 1 "$work_dir/claim_a")
claim_b=$(tail -n 1 "$work_dir/claim_b")
python3 -c '
import json,sys
a=json.loads(sys.argv[1]); b=json.loads(sys.argv[2])
assert a["success"] is True and b["success"] is True
assert a["settlement_reference"] == b["settlement_reference"]
' "$claim_a" "$claim_b"

session_a=$(rpc "$viewer_a_id" "public.start_post_ad_view_session('$task_b'::uuid)" | tail -n 1 | python3 -c 'import json,sys; print(json.load(sys.stdin)["session_id"])')
session_b=$(rpc "$viewer_b_id" "public.start_post_ad_view_session('$task_b'::uuid)" | tail -n 1 | python3 -c 'import json,sys; print(json.load(sys.stdin)["session_id"])')
rpc "$viewer_a_id" "public.open_post_ad_view('$session_a'::uuid)" >/dev/null
rpc "$viewer_b_id" "public.open_post_ad_view('$session_b'::uuid)" >/dev/null
sleep 5.2
rpc "$viewer_a_id" "public.claim_post_ad_view_reward('$session_a'::uuid)" >"$work_dir/claim_a" &
claim_a_pid=$!
rpc "$viewer_b_id" "public.claim_post_ad_view_reward('$session_b'::uuid)" >"$work_dir/claim_b" &
claim_b_pid=$!
wait "$claim_a_pid"
wait "$claim_b_pid"

claim_a=$(tail -n 1 "$work_dir/claim_a")
claim_b=$(tail -n 1 "$work_dir/claim_b")
python3 -c '
import json,sys
a=json.loads(sys.argv[1]); b=json.loads(sys.argv[2])
assert sum(bool(r["success"]) for r in (a,b)) == 1
' "$claim_a" "$claim_b"

completion_count=$(psql "$POST_AD_TEST_DATABASE_URL" -XAtq -v ON_ERROR_STOP=1 \
  -c "SELECT count(*) FROM public.task_completions WHERE task_id = '$task_b'::uuid")
if [ "$completion_count" != "1" ]; then
  echo "Concurrent last-view claims did not produce exactly one completion." >&2
  exit 1
fi

settlement_checks=$(psql "$POST_AD_TEST_DATABASE_URL" -XAtq -v ON_ERROR_STOP=1 \
  -c "SELECT
    (SELECT count(*) = 1 FROM public.task_completions WHERE task_id = '$task_a'::uuid AND user_id = '$viewer_a_id'::uuid)
    AND (SELECT count(*) = 1 FROM public.transactions tx JOIN public.task_completions tc ON tc.id = tx.reference_id
         WHERE tc.task_id = '$task_a'::uuid AND tx.type = 'task')
    AND (SELECT count(*) = 1 FROM private.post_ad_financial_ledger
         WHERE task_id = '$task_a'::uuid AND entry_type = 'view_reward')
    AND (SELECT count(*) = 1 FROM private.post_ad_financial_ledger
         WHERE task_id = '$task_b'::uuid AND entry_type = 'view_reward')
    AND (SELECT count(*) = 0 FROM public.campaigns
         WHERE name IN ('$title_a', '$title_b') AND spent > budget)
    AND (SELECT spent = budget AND post_ad_refunded_usd = 0
         FROM public.campaigns WHERE name = '$title_b')
    AND (SELECT sum(earned_balance) = 2 * (SELECT reward_amount FROM public.sponsored_tasks WHERE id = '$task_a'::uuid)
         FROM public.profiles WHERE id IN ('$viewer_a_id'::uuid, '$viewer_b_id'::uuid))")
if [ "$settlement_checks" != "t" ]; then
  echo "Concurrent settlements produced duplicate or inconsistent rewards." >&2
  exit 1
fi

echo "Post Ad concurrent start, duplicate-claim, and last-view tests passed."
