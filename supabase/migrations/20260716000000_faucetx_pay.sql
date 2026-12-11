-- ============================================================================
-- FaucetX Pay - Database Migration
-- Tables, RPCs, and triggers for the premium wallet system
-- ============================================================================

-- ─── Profiles: Add FaucetX Pay fields ─────────────────────────────────────

ALTER TABLE profiles
  ADD COLUMN IF NOT EXISTS faucetx_handle text UNIQUE,
  ADD COLUMN IF NOT EXISTS is_verified boolean DEFAULT false,
  ADD COLUMN IF NOT EXISTS wallet_status text DEFAULT 'active' CHECK (wallet_status IN ('active', 'frozen', 'suspended')),
  ADD COLUMN IF NOT EXISTS daily_transfer_limit numeric(20,8) DEFAULT 50000,
  ADD COLUMN IF NOT EXISTS daily_transfer_used numeric(20,8) DEFAULT 0,
  ADD COLUMN IF NOT EXISTS total_earned numeric(20,8) DEFAULT 0;

-- ─── FCX Transactions ─────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS fcx_transactions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES profiles(id),
  type text NOT NULL CHECK (type IN (
    'transfer_in', 'transfer_out', 'swap_out', 'swap_refund',
    'deposit', 'withdrawal', 'mining', 'ad', 'task', 'bonus',
    'referral', 'adjustment', 'penalty', 'payment_request'
  )),
  amount numeric(20,8) NOT NULL,
  balance_after numeric(20,8) NOT NULL,
  description text,
  reference_id text,
  counterparty_id uuid REFERENCES profiles(id),
  counterparty_handle text,
  counterparty_name text,
  status text DEFAULT 'completed' CHECK (status IN ('completed', 'pending', 'failed')),
  note text,
  metadata jsonb,
  created_at timestamptz DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_fcx_tx_user ON fcx_transactions(user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_fcx_tx_ref ON fcx_transactions(reference_id);

-- ─── Crypto Wallets ───────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS crypto_wallets (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES profiles(id),
  currency text NOT NULL CHECK (currency IN ('USDT', 'USDC', 'TON')),
  wallet_address text,
  balance numeric(20,8) DEFAULT 0,
  is_active boolean DEFAULT true,
  created_at timestamptz DEFAULT now(),
  updated_at timestamptz DEFAULT now(),
  UNIQUE(user_id, currency)
);

-- ─── Swap Requests ─────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS swap_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES profiles(id),
  fcx_amount numeric(20,8) NOT NULL,
  fee numeric(20,8) NOT NULL,
  amount_after_fee numeric(20,8) NOT NULL,
  exchange_rate numeric(20,8) NOT NULL,
  estimated_usd numeric(20,8) NOT NULL,
  target_currency text NOT NULL CHECK (target_currency IN ('usdt', 'usdc')),
  status text DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected', 'completed')),
  processed_by uuid REFERENCES profiles(id),
  processed_at timestamptz,
  tx_hash text,
  created_at timestamptz DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_swap_user ON swap_requests(user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_swap_status ON swap_requests(status);

-- ─── Payment Requests ─────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS payment_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  requester_id uuid NOT NULL REFERENCES profiles(id),
  requester_handle text,
  requester_name text,
  sender_id uuid REFERENCES profiles(id),
  amount numeric(20,8) NOT NULL,
  note text,
  status text DEFAULT 'pending' CHECK (status IN ('pending', 'paid', 'cancelled', 'expired')),
  created_at timestamptz DEFAULT now(),
  paid_at timestamptz
);

-- ─── Wallet Contacts ──────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS wallet_contacts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES profiles(id),
  contact_user_id uuid NOT NULL REFERENCES profiles(id),
  contact_handle text,
  contact_display_name text,
  contact_photo_url text,
  is_favorite boolean DEFAULT false,
  last_interacted timestamptz,
  created_at timestamptz DEFAULT now(),
  UNIQUE(user_id, contact_user_id)
);

CREATE INDEX IF NOT EXISTS idx_contacts_user ON wallet_contacts(user_id);

-- ─── Audit Logs ───────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS wallet_audit_logs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid REFERENCES profiles(id),
  action text NOT NULL,
  details jsonb,
  ip_address text,
  created_at timestamptz DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_audit_user ON wallet_audit_logs(user_id, created_at DESC);

-- ─── Platform Settings: Add swap fields ──────────────────────────────────

ALTER TABLE platform_settings
  ADD COLUMN IF NOT EXISTS min_swap_fcx numeric(20,8) DEFAULT 100,
  ADD COLUMN IF NOT EXISTS max_daily_swap_fcx numeric(20,8) DEFAULT 10000,
  ADD COLUMN IF NOT EXISTS swap_fee_percent numeric(5,2) DEFAULT 5;

-- ============================================================================
-- RPC FUNCTIONS
-- ============================================================================

-- ─── fcx_transfer: Atomic FCX transfer between users ──────────────────────

CREATE OR REPLACE FUNCTION fcx_transfer(
  p_sender_id uuid,
  p_recipient_identifier text,
  p_is_telegram_id boolean,
  p_amount numeric,
  p_note text DEFAULT NULL
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
  v_recipient_id uuid;
  v_recipient_handle text;
  v_recipient_name text;
  v_sender_balance numeric;
  v_fee numeric;
  v_amount_after_fee numeric;
  v_tx_id uuid;
BEGIN
  -- Find recipient
  IF p_is_telegram_id THEN
    SELECT id, faucetx_handle, COALESCE(first_name, username, 'User')
    INTO v_recipient_id, v_recipient_handle, v_recipient_name
    FROM profiles
    WHERE telegram_id = p_recipient_identifier::bigint
    AND is_banned = false
    AND wallet_status = 'active';
  ELSE
    SELECT id, faucetx_handle, COALESCE(first_name, username, 'User')
    INTO v_recipient_id, v_recipient_handle, v_recipient_name
    FROM profiles
    WHERE LOWER(faucetx_handle) = LOWER(p_recipient_identifier)
    AND is_banned = false
    AND wallet_status = 'active';
  END IF;

  IF v_recipient_id IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'Recipient not found or inactive');
  END IF;

  IF v_recipient_id = p_sender_id THEN
    RETURN json_build_object('success', false, 'error', 'Cannot send to yourself');
  END IF;

  -- Check sender balance and status
  SELECT wallet_balance INTO v_sender_balance
  FROM profiles WHERE id = p_sender_id;

  IF v_sender_balance < p_amount THEN
    RETURN json_build_object('success', false, 'error', 'Insufficient balance');
  END IF;

  -- Check daily limit
  IF EXISTS (
    SELECT 1 FROM profiles
    WHERE id = p_sender_id
    AND daily_transfer_used + p_amount > daily_transfer_limit
  ) THEN
    RETURN json_build_object('success', false, 'error', 'Daily transfer limit exceeded');
  END IF;

  -- Calculate fee (0.5% for transfers)
  v_fee := p_amount * 0.005;
  v_amount_after_fee := p_amount - v_fee;

  -- Execute transfer
  UPDATE profiles SET
    wallet_balance = wallet_balance - p_amount,
    daily_transfer_used = daily_transfer_used + p_amount,
    updated_at = now()
  WHERE id = p_sender_id;

  UPDATE profiles SET
    wallet_balance = wallet_balance + v_amount_after_fee,
    updated_at = now()
  WHERE id = v_recipient_id;

  -- Create transaction record for sender
  INSERT INTO fcx_transactions (user_id, type, amount, balance_after, description, counterparty_id, counterparty_handle, counterparty_name, note, status, reference_id)
  VALUES (p_sender_id, 'transfer_out', -p_amount,
    (SELECT wallet_balance FROM profiles WHERE id = p_sender_id),
    'Sent to ' || v_recipient_name, v_recipient_id, v_recipient_handle, v_recipient_name, p_note, 'completed',
    gen_random_uuid()::text
  )
  RETURNING id INTO v_tx_id;

  -- Create transaction record for recipient
  INSERT INTO fcx_transactions (user_id, type, amount, balance_after, description, counterparty_id, counterparty_handle, counterparty_name, note, status, reference_id)
  VALUES (v_recipient_id, 'transfer_in', v_amount_after_fee,
    (SELECT wallet_balance FROM profiles WHERE id = v_recipient_id),
    'Received from ' || (SELECT COALESCE(first_name, username, 'User') FROM profiles WHERE id = p_sender_id),
    p_sender_id, (SELECT faucetx_handle FROM profiles WHERE id = p_sender_id),
    (SELECT COALESCE(first_name, username, 'User') FROM profiles WHERE id = p_sender_id),
    p_note, 'completed', v_tx_id::text
  );

  -- Audit log
  INSERT INTO wallet_audit_logs (user_id, action, details)
  VALUES (p_sender_id, 'fcx_transfer_out', jsonb_build_object(
    'recipient_id', v_recipient_id, 'amount', p_amount, 'fee', v_fee, 'tx_id', v_tx_id
  ));
  INSERT INTO wallet_audit_logs (user_id, action, details)
  VALUES (v_recipient_id, 'fcx_transfer_in', jsonb_build_object(
    'sender_id', p_sender_id, 'amount', v_amount_after_fee, 'tx_id', v_tx_id
  ));

  -- Update total_earned for recipient
  UPDATE profiles SET total_earned = total_earned + v_amount_after_fee
  WHERE id = v_recipient_id;

  RETURN json_build_object(
    'success', true,
    'transaction_id', v_tx_id::text,
    'recipient_id', v_recipient_id,
    'recipient_handle', v_recipient_handle,
    'recipient_name', v_recipient_name,
    'sender_balance_after', (SELECT wallet_balance FROM profiles WHERE id = p_sender_id),
    'fee', v_fee
  );
END;
$$;

-- ─── approve_swap: Admin approves a swap request ──────────────────────────

CREATE OR REPLACE FUNCTION approve_swap(
  p_swap_id uuid,
  p_admin_id uuid
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
  v_swap record;
  v_user_id uuid;
BEGIN
  SELECT * INTO v_swap FROM swap_requests WHERE id = p_swap_id;
  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error', 'Swap not found');
  END IF;

  IF v_swap.status != 'pending' THEN
    RETURN json_build_object('success', false, 'error', 'Swap already processed');
  END IF;

  v_user_id := v_swap.user_id;

  -- Deduct FCX
  UPDATE profiles SET
    wallet_balance = wallet_balance - v_swap.fcx_amount,
    updated_at = now()
  WHERE id = v_user_id;

  -- Update swap status
  UPDATE swap_requests SET
    status = 'approved',
    processed_by = p_admin_id,
    processed_at = now()
  WHERE id = p_swap_id;

  -- Create FCX transaction
  INSERT INTO fcx_transactions (user_id, type, amount, balance_after, description, reference_id, status)
  VALUES (v_user_id, 'swap_out', -v_swap.fcx_amount,
    (SELECT wallet_balance FROM profiles WHERE id = v_user_id),
    'Swap ' || v_swap.fcx_amount || ' FCX → ' || UPPER(v_swap.target_currency),
    p_swap_id::text, 'completed'
  );

  -- Credit crypto wallet (recorded as pending — admin processes externally)
  INSERT INTO crypto_wallets (user_id, currency, balance)
  VALUES (v_user_id, UPPER(v_swap.target_currency), v_swap.estimated_usd)
  ON CONFLICT (user_id, currency) DO UPDATE SET
    balance = crypto_wallets.balance + v_swap.estimated_usd,
    updated_at = now();

  -- Audit
  INSERT INTO wallet_audit_logs (user_id, action, details)
  VALUES (v_user_id, 'swap_approved', jsonb_build_object(
    'swap_id', p_swap_id, 'fcx_amount', v_swap.fcx_amount,
    'estimated_usd', v_swap.estimated_usd, 'target', v_swap.target_currency
  ));

  RETURN json_build_object('success', true, 'swap_id', p_swap_id);
END;
$$;

-- ─── check_daily_transfer_limit: Helper for rate limiting ─────────────────

CREATE OR REPLACE FUNCTION check_daily_transfer_limit(p_user_id uuid)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
  v_used numeric;
  v_limit numeric;
BEGIN
  SELECT daily_transfer_used, daily_transfer_limit
  INTO v_used, v_limit
  FROM profiles WHERE id = p_user_id;

  RETURN json_build_object(
    'used', v_used,
    'limit', v_limit,
    'remaining', v_limit - v_used
  );
END;
$$;

-- ─── get_wallet_summary: Returns full wallet state ────────────────────────

CREATE OR REPLACE FUNCTION get_wallet_summary(p_user_id uuid)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
DECLARE
  v_profile record;
  v_earnings json;
BEGIN
  SELECT * INTO v_profile FROM profiles WHERE id = p_user_id;

  SELECT json_build_object(
    'today', COALESCE((SELECT SUM(amount) FROM fcx_transactions
      WHERE user_id = p_user_id AND amount > 0
      AND created_at >= CURRENT_DATE), 0),
    'weekly', COALESCE((SELECT SUM(amount) FROM fcx_transactions
      WHERE user_id = p_user_id AND amount > 0
      AND created_at >= date_trunc('week', CURRENT_DATE)), 0),
    'monthly', COALESCE((SELECT SUM(amount) FROM fcx_transactions
      WHERE user_id = p_user_id AND amount > 0
      AND created_at >= date_trunc('month', CURRENT_DATE)), 0)
  ) INTO v_earnings;

  RETURN json_build_object(
    'balance', v_profile.wallet_balance,
    'handle', v_profile.faucetx_handle,
    'is_verified', v_profile.is_verified,
    'wallet_status', v_profile.wallet_status,
    'daily_used', v_profile.daily_transfer_used,
    'daily_limit', v_profile.daily_transfer_limit,
    'earnings', v_earnings,
    'total_earned', v_profile.total_earned
  );
END;
$$;

-- ─── cleanup_expired_payment_requests ─────────────────────────────────────

CREATE OR REPLACE FUNCTION cleanup_expired_payment_requests()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
BEGIN
  UPDATE payment_requests
  SET status = 'expired'
  WHERE status = 'pending'
  AND created_at < now() - interval '7 days';
END;
$$;

-- ─── Reset daily transfer limits (run via cron) ───────────────────────────

CREATE OR REPLACE FUNCTION reset_daily_transfer_limits()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
AS $$
BEGIN
  UPDATE profiles SET daily_transfer_used = 0;
END;
$$;
