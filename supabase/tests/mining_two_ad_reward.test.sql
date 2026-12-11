BEGIN;
SELECT plan(14);

SET LOCAL ROLE postgres;

INSERT INTO auth.users (id) VALUES
  ('00000000-0000-0000-0000-000000009101'),
  ('00000000-0000-0000-0000-000000009102');
INSERT INTO public.profiles (id, telegram_id) VALUES
  ('00000000-0000-0000-0000-000000009101', 99101),
  ('00000000-0000-0000-0000-000000009102', 99102);

UPDATE public.platform_settings
SET adsgram_enabled = true,
    adsgram_block_id = 'local-test-block',
    monetag_enabled = true,
    monetag_zone_id = 'local-test-zone',
    monetag_sdk_url = 'https://example.com/monetag.js',
    mining_boost_enabled = true,
    ad_boost_multiplier = 2,
    max_ads_per_session = 1
WHERE id = 1;

INSERT INTO public.mining_sessions (
  id, user_id, ends_at, base_reward, boost_multiplier, total_reward, status
) VALUES
  ('00000000-0000-0000-0000-000000009111',
   '00000000-0000-0000-0000-000000009101',
   now() + interval '12 hours', 10, 1, 10, 'active'),
  ('00000000-0000-0000-0000-000000009112',
   '00000000-0000-0000-0000-000000009101',
   now() + interval '12 hours', 10, 1, 10, 'claimed');

INSERT INTO public.ad_views (id, user_id, mining_session_id, provider_order) VALUES
  ('00000000-0000-0000-0000-000000009121',
   '00000000-0000-0000-0000-000000009101',
   '00000000-0000-0000-0000-000000009111', 'adsgram_then_monetag'),
  ('00000000-0000-0000-0000-000000009122',
   '00000000-0000-0000-0000-000000009101',
   '00000000-0000-0000-0000-000000009111', 'adsgram_then_monetag'),
  ('00000000-0000-0000-0000-000000009123',
   '00000000-0000-0000-0000-000000009101',
   '00000000-0000-0000-0000-000000009112', 'adsgram_then_monetag');

SET LOCAL ROLE authenticated;
SELECT set_config(
  'request.jwt.claim.sub', '00000000-0000-0000-0000-000000009101', true
);

SELECT ok(
  (public.verify_ad_view(
    '00000000-0000-0000-0000-000000009121', 'unknown', 'invalid-provider'
  )->>'success') = 'false',
  'unsupported providers are rejected'
);
SELECT ok(
  (public.verify_ad_view(
    '00000000-0000-0000-0000-000000009121', 'monetag', 'out-of-order'
  )->>'success') = 'false',
  'Monetag cannot settle before Adsgram'
);
SELECT public.verify_ad_view(
  '00000000-0000-0000-0000-000000009121', 'adsgram', 'adsgram-event-1'
);
SELECT ok(
  (SELECT NOT rewarded AND completion_count = 1 AND adsgram_verified
   FROM public.ad_views WHERE id = '00000000-0000-0000-0000-000000009121'),
  'the first Adsgram event is recorded without settling a reward'
);
SELECT ok(
  (public.verify_ad_view(
    '00000000-0000-0000-0000-000000009121', 'adsgram', 'adsgram-event-1'
  )->>'rewarded') = 'false'
  AND (SELECT completion_count = 1 FROM public.ad_views
       WHERE id = '00000000-0000-0000-0000-000000009121'),
  'a duplicate provider event does not advance completion'
);
SELECT ok(
  (public.verify_ad_view(
    '00000000-0000-0000-0000-000000009121', 'adsgram', 'second-adsgram-event'
  )->>'success') = 'false',
  'the second event must come from the expected provider'
);
SELECT ok(
  (public.verify_ad_view(
    '00000000-0000-0000-0000-000000009121', 'monetag', 'monetag-event-1'
  )->>'rewarded') = 'true',
  'the valid two-provider sequence settles'
);
SELECT is(
  (SELECT reward_amount FROM public.ad_views
   WHERE id = '00000000-0000-0000-0000-000000009121'),
  20::numeric,
  'the pair writes one reward amount to the ad-view ledger'
);
SELECT ok(
  (SELECT completion_count = 2 AND cardinality(completion_event_ids) = 2
   FROM public.ad_views WHERE id = '00000000-0000-0000-0000-000000009121'),
  'both unique provider events are retained'
);
SELECT ok(
  (SELECT ads_watched = 1 AND boost_multiplier = 3 AND total_reward = 30
   FROM public.mining_sessions
   WHERE id = '00000000-0000-0000-0000-000000009111'),
  'the mining session reward ledger is updated exactly once'
);
SELECT is(
  (SELECT total_ads_watched FROM public.profiles
   WHERE id = '00000000-0000-0000-0000-000000009101'),
  1,
  'the profile ad counter is incremented once'
);
SELECT ok(
  (SELECT wallet_balance = 0 AND earned_balance = 0 FROM public.profiles
   WHERE id = '00000000-0000-0000-0000-000000009101')
  AND NOT EXISTS (
    SELECT 1 FROM public.transactions
    WHERE reference_id = '00000000-0000-0000-0000-000000009121'
  ),
  'mining rewards stay pending in the mining ledger until claim'
);
SELECT ok(
  (public.verify_ad_view(
    '00000000-0000-0000-0000-000000009121', 'monetag', 'monetag-event-1'
  )->>'duplicate') = 'true'
  AND (SELECT ads_watched = 1 FROM public.mining_sessions
       WHERE id = '00000000-0000-0000-0000-000000009111'),
  'a repeated completed pair cannot settle twice'
);
SELECT ok(
  (public.verify_ad_view(
    '00000000-0000-0000-0000-000000009122', 'adsgram', 'over-limit'
  )->>'success') = 'false'
  AND (SELECT completion_count = 0 FROM public.ad_views
       WHERE id = '00000000-0000-0000-0000-000000009122'),
  'the per-session maximum rejects another ad pair'
);
SELECT ok(
  (public.verify_ad_view(
    '00000000-0000-0000-0000-000000009123', 'adsgram', 'inactive-session'
  )->>'success') = 'false'
  AND (SELECT completion_count = 0 FROM public.ad_views
       WHERE id = '00000000-0000-0000-0000-000000009123'),
  'claimed mining sessions cannot accept ad events'
);

SELECT * FROM finish();
ROLLBACK;
