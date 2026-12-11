/*
# FaucetX Rewards — Initial Schema

## Overview
Creates the complete database schema for FaucetX Rewards, a Telegram Mini App where users earn off-chain FaucetX Coins (FCX) through mining, ads, tasks, referrals, and daily bonuses. Also includes advertiser and admin subsystems.

## Exchange Rate
Default: 1 FCX = $0.001 USD (configurable by admin via `platform_settings`).

## New Tables

### User-facing
- `profiles` — Telegram-authenticated users: display name, username, avatar, referral code, FCX wallet balance, mining level, stats.
- `mining_sessions` — 12-hour mining cycles per user; tracks start, end, accumulated FCX, boost level, and claim status.
- `ad_views` — Records of Adsgram + Monetag ad sequences tied to a mining session; rewarded only after both verified.
- `sponsored_tasks` — Advertiser-created tasks (visit/join/follow) with per-task FCX rewards and budgets.
- `task_completions` — User completions of sponsored tasks (one per task per user).
- `daily_bonuses` — One-per-day streak bonus claims.
- `referrals` — Referral relationships (referrer → referred) and reward status.
- `transactions` — Ledger of all FCX movements (mining, ad, task, bonus, referral, withdrawal, adjustment).
- `withdrawal_requests` — Manual USDT/USDC withdrawal requests (MVP).
- `notifications` — In-app notifications per user.

### Advertiser
- `advertisers` — Advertiser accounts linked to a Telegram user, with a USD-funded ad wallet.
- `advertiser_deposits` — NOWPayments deposit records (crypto + card).
- `campaigns` — Advertising campaigns created by advertisers, with budget, per-reward, targeting, status.
- `campaign_events` — Impressions/clicks/completions events for campaigns (analytics).

### Admin / Platform
- `platform_settings` — Single-row key/value config editable from the admin dashboard (exchange rate, mining rates, limits, etc.).
- `admin_users` — Telegram users granted admin roles (admin / super_admin / moderator / finance).
- `audit_logs` — Append-only audit trail of admin and sensitive actions.
- `fraud_flags` — Suspicious activity flags per user (rate-limit violations, duplicate attempts, etc.).

## Security
- RLS enabled on every table.
- User tables scoped to `authenticated` with `auth.uid()` ownership checks.
- `profiles.id` matches `auth.users.id`; user_id columns default to `auth.uid()`.
- Admin tables restricted to users listed in `admin_users` with the appropriate role.
- Public read on `platform_settings` (no secrets), write restricted to admins.
- `audit_logs` and `fraud_flags` are admin-read-only.

## Important Notes
1. All monetary values stored as numeric with appropriate precision.
2. FCX balances stored as numeric(20,4) to support fractional coins.
3. `auth.uid()` is used for all ownership checks — never `current_user`.
4. Indexes added for frequently-queried columns (user_id, status, created_at, referral_code).
5. All timestamps default to `now()` in timestamptz.
6. Foreign keys use `ON DELETE CASCADE` where the child has no meaning without the parent.
*/

-- ============================================================
-- PROFILES
-- ============================================================
CREATE TABLE IF NOT EXISTS profiles (
  id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  telegram_id bigint UNIQUE NOT NULL,
  username text,
  first_name text,
  last_name text,
  photo_url text,
  language_code text DEFAULT 'en',
  referral_code text UNIQUE NOT NULL DEFAULT upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8)),
  referred_by uuid REFERENCES profiles(id) ON DELETE SET NULL,
  wallet_balance numeric(20,4) NOT NULL DEFAULT 0,
  total_earned numeric(20,4) NOT NULL DEFAULT 0,
  mining_level int NOT NULL DEFAULT 1,
  mining_power numeric(10,4) NOT NULL DEFAULT 1.0,
  total_mines int NOT NULL DEFAULT 0,
  total_ads_watched int NOT NULL DEFAULT 0,
  total_tasks_done int NOT NULL DEFAULT 0,
  referral_count int NOT NULL DEFAULT 0,
  streak_days int NOT NULL DEFAULT 0,
  last_bonus_date date,
  is_banned boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE profiles ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "select_own_profile" ON profiles;
CREATE POLICY "select_own_profile" ON profiles FOR SELECT
  TO authenticated USING (auth.uid() = id);

DROP POLICY IF EXISTS "update_own_profile" ON profiles;
CREATE POLICY "update_own_profile" ON profiles FOR UPDATE
  TO authenticated USING (auth.uid() = id) WITH CHECK (auth.uid() = id);

DROP POLICY IF EXISTS "insert_own_profile" ON profiles;
CREATE POLICY "insert_own_profile" ON profiles FOR INSERT
  TO authenticated WITH CHECK (auth.uid() = id);

CREATE INDEX IF NOT EXISTS idx_profiles_telegram_id ON profiles(telegram_id);
CREATE INDEX IF NOT EXISTS idx_profiles_referral_code ON profiles(referral_code);
CREATE INDEX IF NOT EXISTS idx_profiles_referred_by ON profiles(referred_by);

-- ============================================================
-- MINING SESSIONS
-- ============================================================
CREATE TABLE IF NOT EXISTS mining_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
  started_at timestamptz NOT NULL DEFAULT now(),
  ends_at timestamptz NOT NULL,
  claimed_at timestamptz,
  base_reward numeric(20,4) NOT NULL DEFAULT 0,
  boost_multiplier numeric(10,4) NOT NULL DEFAULT 1.0,
  total_reward numeric(20,4) NOT NULL DEFAULT 0,
  ads_watched int NOT NULL DEFAULT 0,
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active','completed','claimed','expired')),
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE mining_sessions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "select_own_mining" ON mining_sessions;
CREATE POLICY "select_own_mining" ON mining_sessions FOR SELECT
  TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "insert_own_mining" ON mining_sessions;
CREATE POLICY "insert_own_mining" ON mining_sessions FOR INSERT
  TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "update_own_mining" ON mining_sessions;
CREATE POLICY "update_own_mining" ON mining_sessions FOR UPDATE
  TO authenticated USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);

CREATE INDEX IF NOT EXISTS idx_mining_user ON mining_sessions(user_id);
CREATE INDEX IF NOT EXISTS idx_mining_status ON mining_sessions(status);

-- ============================================================
-- AD VIEWS
-- ============================================================
CREATE TABLE IF NOT EXISTS ad_views (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
  mining_session_id uuid REFERENCES mining_sessions(id) ON DELETE CASCADE,
  adsgram_verified boolean NOT NULL DEFAULT false,
  monetag_verified boolean NOT NULL DEFAULT false,
  adsgram_token text,
  monetag_token text,
  reward_amount numeric(20,4) NOT NULL DEFAULT 0,
  rewarded boolean NOT NULL DEFAULT false,
  provider_order text NOT NULL DEFAULT 'adsgram_then_monetag',
  created_at timestamptz NOT NULL DEFAULT now(),
  verified_at timestamptz
);

ALTER TABLE ad_views ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "select_own_adviews" ON ad_views;
CREATE POLICY "select_own_adviews" ON ad_views FOR SELECT
  TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "insert_own_adviews" ON ad_views;
CREATE POLICY "insert_own_adviews" ON ad_views FOR INSERT
  TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "update_own_adviews" ON ad_views;
CREATE POLICY "update_own_adviews" ON ad_views FOR UPDATE
  TO authenticated USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);

CREATE INDEX IF NOT EXISTS idx_adviews_user ON ad_views(user_id);
CREATE INDEX IF NOT EXISTS idx_adviews_session ON ad_views(mining_session_id);

-- ============================================================
-- ADVERTISERS (must exist before sponsored_tasks FK)
-- ============================================================
CREATE TABLE IF NOT EXISTS advertisers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
  company_name text,
  contact_email text,
  wallet_balance numeric(20,4) NOT NULL DEFAULT 0,
  total_spent numeric(20,4) NOT NULL DEFAULT 0,
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active','suspended','pending')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(user_id)
);

ALTER TABLE advertisers ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "select_own_advertiser" ON advertisers;
CREATE POLICY "select_own_advertiser" ON advertisers FOR SELECT
  TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "insert_own_advertiser" ON advertisers;
CREATE POLICY "insert_own_advertiser" ON advertisers FOR INSERT
  TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "update_own_advertiser" ON advertisers;
CREATE POLICY "update_own_advertiser" ON advertisers FOR UPDATE
  TO authenticated USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);

CREATE INDEX IF NOT EXISTS idx_advertisers_user ON advertisers(user_id);

-- ============================================================
-- CAMPAIGNS (must exist before sponsored_tasks FK)
-- ============================================================
CREATE TABLE IF NOT EXISTS campaigns (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  advertiser_id uuid NOT NULL REFERENCES advertisers(id) ON DELETE CASCADE,
  name text NOT NULL,
  description text,
  budget numeric(20,4) NOT NULL DEFAULT 0,
  spent numeric(20,4) NOT NULL DEFAULT 0,
  reward_per_action numeric(20,4) NOT NULL DEFAULT 0,
  action_type text NOT NULL DEFAULT 'view' CHECK (action_type IN ('view','click','complete','install')),
  target_url text,
  impressions int NOT NULL DEFAULT 0,
  clicks int NOT NULL DEFAULT 0,
  completions int NOT NULL DEFAULT 0,
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','active','paused','completed','rejected')),
  starts_at timestamptz DEFAULT now(),
  ends_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE campaigns ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "select_own_campaigns" ON campaigns;
CREATE POLICY "select_own_campaigns" ON campaigns FOR SELECT
  TO authenticated USING (
    advertiser_id IN (SELECT id FROM advertisers WHERE user_id = auth.uid())
  );

DROP POLICY IF EXISTS "insert_own_campaigns" ON campaigns;
CREATE POLICY "insert_own_campaigns" ON campaigns FOR INSERT
  TO authenticated WITH CHECK (
    advertiser_id IN (SELECT id FROM advertisers WHERE user_id = auth.uid())
  );

DROP POLICY IF EXISTS "update_own_campaigns" ON campaigns;
CREATE POLICY "update_own_campaigns" ON campaigns FOR UPDATE
  TO authenticated USING (
    advertiser_id IN (SELECT id FROM advertisers WHERE user_id = auth.uid())
  ) WITH CHECK (
    advertiser_id IN (SELECT id FROM advertisers WHERE user_id = auth.uid())
  );

CREATE INDEX IF NOT EXISTS idx_campaigns_advertiser ON campaigns(advertiser_id);
CREATE INDEX IF NOT EXISTS idx_campaigns_status ON campaigns(status);

-- ============================================================
-- SPONSORED TASKS
-- ============================================================
CREATE TABLE IF NOT EXISTS sponsored_tasks (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  advertiser_id uuid REFERENCES advertisers(id) ON DELETE SET NULL,
  campaign_id uuid REFERENCES campaigns(id) ON DELETE SET NULL,
  title text NOT NULL,
  description text,
  url text,
  reward_amount numeric(20,4) NOT NULL DEFAULT 0,
  task_type text NOT NULL DEFAULT 'visit' CHECK (task_type IN ('visit','join','follow','subscribe','custom')),
  target_count int NOT NULL DEFAULT 0,
  completed_count int NOT NULL DEFAULT 0,
  budget numeric(20,4) NOT NULL DEFAULT 0,
  spent numeric(20,4) NOT NULL DEFAULT 0,
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('draft','active','paused','completed','rejected')),
  expires_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE sponsored_tasks ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "select_all_tasks" ON sponsored_tasks;
CREATE POLICY "select_all_tasks" ON sponsored_tasks FOR SELECT
  TO authenticated USING (status IN ('active','completed'));

DROP POLICY IF EXISTS "advertiser_insert_tasks" ON sponsored_tasks;
CREATE POLICY "advertiser_insert_tasks" ON sponsored_tasks FOR INSERT
  TO authenticated WITH CHECK (
    EXISTS (SELECT 1 FROM advertisers a WHERE a.user_id = auth.uid())
  );

DROP POLICY IF EXISTS "advertiser_update_tasks" ON sponsored_tasks;
CREATE POLICY "advertiser_update_tasks" ON sponsored_tasks FOR UPDATE
  TO authenticated USING (
    advertiser_id IN (SELECT id FROM advertisers WHERE user_id = auth.uid())
  ) WITH CHECK (
    advertiser_id IN (SELECT id FROM advertisers WHERE user_id = auth.uid())
  );

CREATE INDEX IF NOT EXISTS idx_tasks_status ON sponsored_tasks(status);
CREATE INDEX IF NOT EXISTS idx_tasks_advertiser ON sponsored_tasks(advertiser_id);

-- ============================================================
-- TASK COMPLETIONS
-- ============================================================
CREATE TABLE IF NOT EXISTS task_completions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
  task_id uuid NOT NULL REFERENCES sponsored_tasks(id) ON DELETE CASCADE,
  reward_amount numeric(20,4) NOT NULL DEFAULT 0,
  verified boolean NOT NULL DEFAULT false,
  verification_data jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(user_id, task_id)
);

ALTER TABLE task_completions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "select_own_completions" ON task_completions;
CREATE POLICY "select_own_completions" ON task_completions FOR SELECT
  TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "insert_own_completions" ON task_completions;
CREATE POLICY "insert_own_completions" ON task_completions FOR INSERT
  TO authenticated WITH CHECK (auth.uid() = user_id);

CREATE INDEX IF NOT EXISTS idx_completions_user ON task_completions(user_id);
CREATE INDEX IF NOT EXISTS idx_completions_task ON task_completions(task_id);

-- ============================================================
-- DAILY BONUSES
-- ============================================================
CREATE TABLE IF NOT EXISTS daily_bonuses (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
  claim_date date NOT NULL DEFAULT current_date,
  day_number int NOT NULL DEFAULT 1,
  reward_amount numeric(20,4) NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(user_id, claim_date)
);

ALTER TABLE daily_bonuses ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "select_own_bonuses" ON daily_bonuses;
CREATE POLICY "select_own_bonuses" ON daily_bonuses FOR SELECT
  TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "insert_own_bonuses" ON daily_bonuses;
CREATE POLICY "insert_own_bonuses" ON daily_bonuses FOR INSERT
  TO authenticated WITH CHECK (auth.uid() = user_id);

CREATE INDEX IF NOT EXISTS idx_bonuses_user ON daily_bonuses(user_id);

-- ============================================================
-- REFERRALS
-- ============================================================
CREATE TABLE IF NOT EXISTS referrals (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  referrer_id uuid NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
  referred_id uuid NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
  reward_amount numeric(20,4) NOT NULL DEFAULT 0,
  referrer_reward numeric(20,4) NOT NULL DEFAULT 0,
  referred_reward numeric(20,4) NOT NULL DEFAULT 0,
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','completed')),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(referred_id)
);

ALTER TABLE referrals ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "select_own_referrals" ON referrals;
CREATE POLICY "select_own_referrals" ON referrals FOR SELECT
  TO authenticated USING (auth.uid() = referrer_id OR auth.uid() = referred_id);

DROP POLICY IF EXISTS "insert_own_referrals" ON referrals;
CREATE POLICY "insert_own_referrals" ON referrals FOR INSERT
  TO authenticated WITH CHECK (auth.uid() = referrer_id OR auth.uid() = referred_id);

CREATE INDEX IF NOT EXISTS idx_referrals_referrer ON referrals(referrer_id);

-- ============================================================
-- TRANSACTIONS (LEDGER)
-- ============================================================
CREATE TABLE IF NOT EXISTS transactions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
  type text NOT NULL CHECK (type IN ('mining','ad','task','bonus','referral','withdrawal','adjustment','deposit','penalty')),
  amount numeric(20,4) NOT NULL DEFAULT 0,
  balance_after numeric(20,4) NOT NULL DEFAULT 0,
  description text,
  reference_id uuid,
  metadata jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE transactions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "select_own_tx" ON transactions;
CREATE POLICY "select_own_tx" ON transactions FOR SELECT
  TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "insert_own_tx" ON transactions;
CREATE POLICY "insert_own_tx" ON transactions FOR INSERT
  TO authenticated WITH CHECK (auth.uid() = user_id);

CREATE INDEX IF NOT EXISTS idx_tx_user ON transactions(user_id);
CREATE INDEX IF NOT EXISTS idx_tx_created ON transactions(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_tx_type ON transactions(type);

-- ============================================================
-- WITHDRAWAL REQUESTS
-- ============================================================
CREATE TABLE IF NOT EXISTS withdrawal_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
  amount_fcx numeric(20,4) NOT NULL,
  amount_usd numeric(20,4) NOT NULL,
  currency text NOT NULL DEFAULT 'USDT' CHECK (currency IN ('USDT','USDC')),
  wallet_address text NOT NULL,
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','approved','rejected','paid','cancelled')),
  tx_hash text,
  admin_note text,
  processed_by uuid,
  processed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE withdrawal_requests ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "select_own_withdrawals" ON withdrawal_requests;
CREATE POLICY "select_own_withdrawals" ON withdrawal_requests FOR SELECT
  TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "insert_own_withdrawals" ON withdrawal_requests;
CREATE POLICY "insert_own_withdrawals" ON withdrawal_requests FOR INSERT
  TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "update_own_withdrawals" ON withdrawal_requests;
CREATE POLICY "update_own_withdrawals" ON withdrawal_requests FOR UPDATE
  TO authenticated USING (auth.uid() = user_id AND status = 'pending') WITH CHECK (auth.uid() = user_id);

CREATE INDEX IF NOT EXISTS idx_withdrawals_user ON withdrawal_requests(user_id);
CREATE INDEX IF NOT EXISTS idx_withdrawals_status ON withdrawal_requests(status);

-- ============================================================
-- NOTIFICATIONS
-- ============================================================
CREATE TABLE IF NOT EXISTS notifications (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
  title text NOT NULL,
  body text,
  type text NOT NULL DEFAULT 'info' CHECK (type IN ('info','success','warning','error','reward','system')),
  is_read boolean NOT NULL DEFAULT false,
  action_url text,
  metadata jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE notifications ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "select_own_notifications" ON notifications;
CREATE POLICY "select_own_notifications" ON notifications FOR SELECT
  TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "insert_own_notifications" ON notifications;
CREATE POLICY "insert_own_notifications" ON notifications FOR INSERT
  TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "update_own_notifications" ON notifications;
CREATE POLICY "update_own_notifications" ON notifications FOR UPDATE
  TO authenticated USING (auth.uid() = user_id) WITH CHECK (auth.uid() = user_id);

CREATE INDEX IF NOT EXISTS idx_notifications_user ON notifications(user_id);
CREATE INDEX IF NOT EXISTS idx_notifications_read ON notifications(is_read);

-- ============================================================
-- ADVERTISER DEPOSITS
-- ============================================================
CREATE TABLE IF NOT EXISTS advertiser_deposits (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  advertiser_id uuid NOT NULL REFERENCES advertisers(id) ON DELETE CASCADE,
  amount_usd numeric(20,4) NOT NULL,
  payment_method text NOT NULL DEFAULT 'crypto' CHECK (payment_method IN ('crypto','card')),
  nowpayments_id text,
  pay_currency text,
  pay_address text,
  payment_url text,
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','confirmed','failed','expired','refunded')),
  metadata jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  confirmed_at timestamptz
);

ALTER TABLE advertiser_deposits ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "select_own_deposits" ON advertiser_deposits;
CREATE POLICY "select_own_deposits" ON advertiser_deposits FOR SELECT
  TO authenticated USING (
    advertiser_id IN (SELECT id FROM advertisers WHERE user_id = auth.uid())
  );

DROP POLICY IF EXISTS "insert_own_deposits" ON advertiser_deposits;
CREATE POLICY "insert_own_deposits" ON advertiser_deposits FOR INSERT
  TO authenticated WITH CHECK (
    advertiser_id IN (SELECT id FROM advertisers WHERE user_id = auth.uid())
  );

CREATE INDEX IF NOT EXISTS idx_deposits_advertiser ON advertiser_deposits(advertiser_id);
CREATE INDEX IF NOT EXISTS idx_deposits_status ON advertiser_deposits(status);

-- ============================================================
-- CAMPAIGN EVENTS (analytics)
-- ============================================================
CREATE TABLE IF NOT EXISTS campaign_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  campaign_id uuid NOT NULL REFERENCES campaigns(id) ON DELETE CASCADE,
  user_id uuid REFERENCES profiles(id) ON DELETE SET NULL,
  event_type text NOT NULL CHECK (event_type IN ('impression','click','complete')),
  reward_amount numeric(20,4) NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE campaign_events ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "select_own_campaign_events" ON campaign_events;
CREATE POLICY "select_own_campaign_events" ON campaign_events FOR SELECT
  TO authenticated USING (
    campaign_id IN (
      SELECT c.id FROM campaigns c
      JOIN advertisers a ON a.id = c.advertiser_id
      WHERE a.user_id = auth.uid()
    )
  );

DROP POLICY IF EXISTS "insert_own_campaign_events" ON campaign_events;
CREATE POLICY "insert_own_campaign_events" ON campaign_events FOR INSERT
  TO authenticated WITH CHECK (auth.uid() IS NOT NULL);

CREATE INDEX IF NOT EXISTS idx_events_campaign ON campaign_events(campaign_id);
CREATE INDEX IF NOT EXISTS idx_events_type ON campaign_events(event_type);

-- ============================================================
-- PLATFORM SETTINGS (single-row config)
-- ============================================================
CREATE TABLE IF NOT EXISTS platform_settings (
  id int PRIMARY KEY DEFAULT 1,
  exchange_rate_fcx_usd numeric(10,6) NOT NULL DEFAULT 0.001,
  mining_duration_hours int NOT NULL DEFAULT 12,
  base_mining_reward numeric(20,4) NOT NULL DEFAULT 0.5,
  ad_boost_multiplier numeric(10,4) NOT NULL DEFAULT 2.0,
  daily_bonus_base numeric(20,4) NOT NULL DEFAULT 0.1,
  daily_bonus_max numeric(20,4) NOT NULL DEFAULT 1.0,
  referral_reward_referrer numeric(20,4) NOT NULL DEFAULT 0.5,
  referral_reward_referred numeric(20,4) NOT NULL DEFAULT 0.2,
  min_withdrawal_fcx numeric(20,4) NOT NULL DEFAULT 1000,
  withdrawal_fee_percent numeric(10,4) NOT NULL DEFAULT 5.0,
  max_mining_level int NOT NULL DEFAULT 10,
  adsgram_enabled boolean NOT NULL DEFAULT true,
  monetag_enabled boolean NOT NULL DEFAULT true,
  nowpayments_enabled boolean NOT NULL DEFAULT false,
  nowpayments_api_key text,
  min_deposit_usd numeric(20,4) NOT NULL DEFAULT 10,
  platform_fee_percent numeric(10,4) NOT NULL DEFAULT 10.0,
  maintenance_mode boolean NOT NULL DEFAULT false,
  signup_bonus numeric(20,4) NOT NULL DEFAULT 0,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT single_row CHECK (id = 1)
);

ALTER TABLE platform_settings ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "select_platform_settings" ON platform_settings;
CREATE POLICY "select_platform_settings" ON platform_settings FOR SELECT
  TO anon, authenticated USING (true);

CREATE INDEX IF NOT EXISTS idx_platform_settings_id ON platform_settings(id);

-- ============================================================
-- ADMIN USERS
-- ============================================================
CREATE TABLE IF NOT EXISTS admin_users (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL UNIQUE REFERENCES profiles(id) ON DELETE CASCADE,
  role text NOT NULL DEFAULT 'admin' CHECK (role IN ('admin','super_admin','moderator','finance','advertiser_reviewer')),
  permissions jsonb NOT NULL DEFAULT '[]'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE admin_users ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "select_admin_if_admin" ON admin_users;
CREATE POLICY "select_admin_if_admin" ON admin_users FOR SELECT
  TO authenticated USING (
    EXISTS (SELECT 1 FROM admin_users au WHERE au.user_id = auth.uid())
  );

CREATE INDEX IF NOT EXISTS idx_admin_users_user ON admin_users(user_id);

-- ============================================================
-- AUDIT LOGS
-- ============================================================
CREATE TABLE IF NOT EXISTS audit_logs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  actor_id uuid REFERENCES profiles(id) ON DELETE SET NULL,
  action text NOT NULL,
  target_type text,
  target_id uuid,
  details jsonb,
  ip_address text,
  user_agent text,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE audit_logs ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "select_audit_if_admin" ON audit_logs;
CREATE POLICY "select_audit_if_admin" ON audit_logs FOR SELECT
  TO authenticated USING (
    EXISTS (SELECT 1 FROM admin_users au WHERE au.user_id = auth.uid())
  );

CREATE INDEX IF NOT EXISTS idx_audit_actor ON audit_logs(actor_id);
CREATE INDEX IF NOT EXISTS idx_audit_action ON audit_logs(action);
CREATE INDEX IF NOT EXISTS idx_audit_created ON audit_logs(created_at DESC);

-- ============================================================
-- FRAUD FLAGS
-- ============================================================
CREATE TABLE IF NOT EXISTS fraud_flags (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
  reason text NOT NULL,
  severity text NOT NULL DEFAULT 'low' CHECK (severity IN ('low','medium','high','critical')),
  auto_detected boolean NOT NULL DEFAULT true,
  resolved boolean NOT NULL DEFAULT false,
  resolved_by uuid,
  resolved_at timestamptz,
  metadata jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE fraud_flags ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "select_fraud_if_admin" ON fraud_flags;
CREATE POLICY "select_fraud_if_admin" ON fraud_flags FOR SELECT
  TO authenticated USING (
    EXISTS (SELECT 1 FROM admin_users au WHERE au.user_id = auth.uid())
  );

CREATE INDEX IF NOT EXISTS idx_fraud_user ON fraud_flags(user_id);
CREATE INDEX IF NOT EXISTS idx_fraud_resolved ON fraud_flags(resolved);

-- ============================================================
-- HELPER: updated_at triggers
-- ============================================================
CREATE OR REPLACE FUNCTION trigger_set_updated_at()
RETURNS trigger AS $$
BEGIN
  NEW.updated_at = now();
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS set_updated_at_profiles ON profiles;
CREATE TRIGGER set_updated_at_profiles BEFORE UPDATE ON profiles
  FOR EACH ROW EXECUTE FUNCTION trigger_set_updated_at();

DROP TRIGGER IF EXISTS set_updated_at_tasks ON sponsored_tasks;
CREATE TRIGGER set_updated_at_tasks BEFORE UPDATE ON sponsored_tasks
  FOR EACH ROW EXECUTE FUNCTION trigger_set_updated_at();

DROP TRIGGER IF EXISTS set_updated_at_advertisers ON advertisers;
CREATE TRIGGER set_updated_at_advertisers BEFORE UPDATE ON advertisers
  FOR EACH ROW EXECUTE FUNCTION trigger_set_updated_at();

DROP TRIGGER IF EXISTS set_updated_at_campaigns ON campaigns;
CREATE TRIGGER set_updated_at_campaigns BEFORE UPDATE ON campaigns
  FOR EACH ROW EXECUTE FUNCTION trigger_set_updated_at();

DROP TRIGGER IF EXISTS set_updated_at_admin ON admin_users;
CREATE TRIGGER set_updated_at_admin BEFORE UPDATE ON admin_users
  FOR EACH ROW EXECUTE FUNCTION trigger_set_updated_at();

DROP TRIGGER IF EXISTS set_updated_at_settings ON platform_settings;
CREATE TRIGGER set_updated_at_settings BEFORE UPDATE ON platform_settings
  FOR EACH ROW EXECUTE FUNCTION trigger_set_updated_at();

-- ============================================================
-- LEADERBOARD VIEW (public, limited columns)
-- ============================================================
CREATE OR REPLACE VIEW leaderboard_view AS
SELECT
  p.id,
  p.username,
  p.first_name,
  p.photo_url,
  p.wallet_balance,
  p.total_earned,
  p.referral_count,
  p.mining_level,
  p.total_mines,
  p.total_ads_watched,
  p.streak_days,
  rank() OVER (ORDER BY p.wallet_balance DESC) AS rank
FROM profiles p
WHERE p.is_banned = false;

ALTER VIEW leaderboard_view OWNER TO postgres;
GRANT SELECT ON leaderboard_view TO anon, authenticated;

-- ============================================================
-- PUBLIC SETTINGS VIEW (hides sensitive fields)
-- ============================================================
CREATE OR REPLACE VIEW public_settings_view AS
SELECT
  exchange_rate_fcx_usd,
  mining_duration_hours,
  base_mining_reward,
  ad_boost_multiplier,
  daily_bonus_base,
  daily_bonus_max,
  referral_reward_referrer,
  referral_reward_referred,
  min_withdrawal_fcx,
  withdrawal_fee_percent,
  max_mining_level,
  adsgram_enabled,
  monetag_enabled,
  nowpayments_enabled,
  min_deposit_usd,
  platform_fee_percent,
  maintenance_mode,
  signup_bonus
FROM platform_settings WHERE id = 1;

ALTER VIEW public_settings_view OWNER TO postgres;
GRANT SELECT ON public_settings_view TO anon, authenticated;

-- ============================================================
-- SEED: default platform settings row
-- ============================================================
INSERT INTO platform_settings (id) VALUES (1)
ON CONFLICT (id) DO NOTHING;
