#!/usr/bin/env bash
set -euo pipefail

: "${TELEGRAM_POST_AD_TEST_DATABASE_URL:?local test database URL is required}"

tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/faucetx-telegram-post-ad-concurrency.XXXXXX")
trap 'rm -rf -- "$tmp_dir"' EXIT

psql "$TELEGRAM_POST_AD_TEST_DATABASE_URL" -Xq -v ON_ERROR_STOP=1 <<'SQL'
INSERT INTO auth.users (id) VALUES
  ('00000000-0000-0000-0000-000000009601'),
  ('00000000-0000-0000-0000-000000009602'),
  ('00000000-0000-0000-0000-000000009603');
INSERT INTO public.profiles (id, telegram_id, first_name)
VALUES
  ('00000000-0000-0000-0000-000000009601', 99601, 'Concurrency Advertiser'),
  ('00000000-0000-0000-0000-000000009602', 99602, 'Concurrency Viewer'),
  ('00000000-0000-0000-0000-000000009603', 99603, 'Concurrency Admin');
INSERT INTO public.advertisers (user_id, wallet_balance, status)
VALUES ('00000000-0000-0000-0000-000000009601', 1, 'active');
INSERT INTO public.admin_users (user_id, role)
VALUES ('00000000-0000-0000-0000-000000009603', 'super_admin');
UPDATE public.platform_settings
SET minimum_campaign_budget_usd = 0.10, exchange_rate_fcx_usd = 0.001
WHERE id = 1;
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000009601', false);
SELECT public.create_post_ad_campaign(
  'Concurrent Telegram Post', 'Concurrency settlement integration test',
  'https://example.com/concurrent-telegram-post', NULL, 25, 0.10, 7
);
SQL

campaign_id=$(psql "$TELEGRAM_POST_AD_TEST_DATABASE_URL" -XAtq -v ON_ERROR_STOP=1 \
  -c "SELECT id FROM public.campaigns WHERE name = 'Concurrent Telegram Post' ORDER BY created_at DESC LIMIT 1")
task_id=$(psql "$TELEGRAM_POST_AD_TEST_DATABASE_URL" -XAtq -v ON_ERROR_STOP=1 \
  -c "SELECT id FROM public.sponsored_tasks WHERE campaign_id = '$campaign_id'::uuid")

psql "$TELEGRAM_POST_AD_TEST_DATABASE_URL" -Xq -v ON_ERROR_STOP=1 <<SQL
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000009603', false);
SELECT public.manage_post_ad_campaign('$task_id'::uuid, 'approve', NULL);
UPDATE public.campaigns SET post_ad_view_seconds = 5 WHERE id = '$campaign_id'::uuid;
UPDATE public.sponsored_tasks
SET task_config = jsonb_set(task_config, '{post_ad,view_seconds}', '5'::jsonb)
WHERE id = '$task_id'::uuid;
SQL

browse_values=$(
  psql "$TELEGRAM_POST_AD_TEST_DATABASE_URL" -XAtq -v ON_ERROR_STOP=1 \
    -c "SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000009602', false); SELECT (result->>'browse_id') || '|' || (result->>'version') FROM (SELECT public.telegram_post_ad_start(99602) AS result) started" | tail -n 1
)
IFS='|' read -r browse_id version <<<"$browse_values"

open_values=$(
  psql "$TELEGRAM_POST_AD_TEST_DATABASE_URL" -XAtq -v ON_ERROR_STOP=1 \
    -c "SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000009602', false); SELECT (result->>'version') || '|' || (result->>'session_id') FROM (SELECT public.telegram_post_ad_open(99602, '$browse_id'::uuid, $version) AS result) opened" | tail -n 1
)
IFS='|' read -r version session_id <<<"$open_values"

psql "$TELEGRAM_POST_AD_TEST_DATABASE_URL" -Xq -v ON_ERROR_STOP=1 <<SQL
UPDATE public.task_sessions
SET action_opened_at = now() - interval '7 seconds'
WHERE id = '$session_id'::uuid;
CREATE OR REPLACE FUNCTION private.telegram_post_ad_test_delay_claim()
RETURNS trigger LANGUAGE plpgsql AS \$\$
BEGIN
  IF NEW.version > OLD.version THEN PERFORM pg_sleep(2); END IF;
  RETURN NEW;
END
\$\$;
CREATE TRIGGER telegram_post_ad_test_delay_claim
BEFORE UPDATE ON private.telegram_post_ad_browse_sessions
FOR EACH ROW EXECUTE FUNCTION private.telegram_post_ad_test_delay_claim();
SQL

claim_sql="SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000009602', false); SELECT public.telegram_post_ad_claim(99602, '$browse_id'::uuid, $version)->>'success'"
psql "$TELEGRAM_POST_AD_TEST_DATABASE_URL" -XAtq -v ON_ERROR_STOP=1 \
  -c "$claim_sql" >"$tmp_dir/claim-one.json" &
pid_one=$!
psql "$TELEGRAM_POST_AD_TEST_DATABASE_URL" -XAtq -v ON_ERROR_STOP=1 \
  -c "$claim_sql" >"$tmp_dir/claim-two.json" &
pid_two=$!
wait "$pid_one"
wait "$pid_two"

success_count=$(grep -hxc true "$tmp_dir/claim-one.json" "$tmp_dir/claim-two.json" | awk '{total += $1} END {print total}')
failure_count=$(grep -hxc false "$tmp_dir/claim-one.json" "$tmp_dir/claim-two.json" | awk '{total += $1} END {print total}')
if [ "$success_count" -ne 1 ] || [ "$failure_count" -ne 1 ]; then
  echo "Concurrent Telegram claims did not produce exactly one settlement." >&2
  exit 1
fi

psql "$TELEGRAM_POST_AD_TEST_DATABASE_URL" -XAtq -v ON_ERROR_STOP=1 \
  -c "DROP TRIGGER telegram_post_ad_test_delay_claim ON private.telegram_post_ad_browse_sessions; DROP FUNCTION private.telegram_post_ad_test_delay_claim()"

settlement_result=$(
  psql "$TELEGRAM_POST_AD_TEST_DATABASE_URL" -XAtq -v ON_ERROR_STOP=1 \
    -c "SELECT (p.earned_balance = 25 AND t.completed_count = 1 AND c.spent <= c.budget AND (SELECT count(*) FROM private.post_ad_financial_ledger l WHERE l.campaign_id = c.id AND l.entry_type = 'view_reward') = 1) FROM public.profiles p CROSS JOIN public.campaigns c JOIN public.sponsored_tasks t ON t.campaign_id = c.id WHERE p.telegram_id = 99602 AND c.id = '$campaign_id'::uuid"
)
if [ "$settlement_result" != "t" ]; then
  echo "Concurrent Telegram claims violated reward, budget, or ledger invariants." >&2
  exit 1
fi

printf 'Concurrent Telegram Post Ad claim test passed.\n'
