BEGIN;

SELECT plan(12);

SET LOCAL ROLE postgres;
INSERT INTO auth.users (id) VALUES
  ('00000000-0000-0000-0000-000000009201'),
  ('00000000-0000-0000-0000-000000009202'),
  ('00000000-0000-0000-0000-000000009203'),
  ('00000000-0000-0000-0000-000000009204');
INSERT INTO public.profiles (id, telegram_id) VALUES
  ('00000000-0000-0000-0000-000000009201', 99201),
  ('00000000-0000-0000-0000-000000009202', 99202),
  ('00000000-0000-0000-0000-000000009203', 99203),
  ('00000000-0000-0000-0000-000000009204', 99204);
INSERT INTO public.admin_users (user_id, role) VALUES
  ('00000000-0000-0000-0000-000000009202', 'moderator'),
  ('00000000-0000-0000-0000-000000009203', 'finance'),
  ('00000000-0000-0000-0000-000000009204', 'super_admin');

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000009201', true);
SELECT ok(public.get_admin_role() IS NULL, 'ordinary users have no admin role');
SELECT is(
  public.admin_update_settings('{}'::jsonb)->>'error',
  'Unauthorized',
  'ordinary users cannot update admin settings'
);
SELECT is(
  public.admin_process_withdrawal(
    '00000000-0000-0000-0000-000000009299', 'approve'
  )->>'error',
  'Unauthorized',
  'ordinary users cannot process withdrawals'
);

SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000009202', true);
SELECT is(public.get_admin_role(), 'moderator', 'moderator role is recognized');
SELECT is(
  public.admin_update_settings('{}'::jsonb)->>'error',
  'Unauthorized',
  'moderators cannot update admin settings'
);
SELECT is(
  public.admin_process_withdrawal(
    '00000000-0000-0000-0000-000000009299', 'approve'
  )->>'error',
  'Unauthorized',
  'moderators cannot process withdrawals'
);

SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000009203', true);
SELECT is(public.get_admin_role(), 'finance', 'finance role is recognized');
SELECT is(
  public.admin_update_settings('{}'::jsonb)->>'success',
  'true',
  'finance admins can update admin settings'
);
SELECT is(
  public.admin_process_withdrawal(
    '00000000-0000-0000-0000-000000009299', 'approve'
  )->>'error',
  'Withdrawal not found',
  'finance admins pass authorization before withdrawal lookup'
);

SELECT set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-000000009204', true);
SELECT is(public.get_admin_role(), 'super_admin', 'super admin role is recognized');
SELECT is(
  public.admin_update_settings('{}'::jsonb)->>'success',
  'true',
  'super admins can update admin settings'
);
SELECT is(
  public.admin_process_withdrawal(
    '00000000-0000-0000-0000-000000009299', 'approve'
  )->>'error',
  'Withdrawal not found',
  'super admins pass authorization before withdrawal lookup'
);

SELECT * FROM finish();
ROLLBACK;
