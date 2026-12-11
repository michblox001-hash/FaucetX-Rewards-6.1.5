-- ─── Migration 002: Add TON swap support + crypto withdrawal requests ───────

-- 1. Drop and recreate the CHECK constraint on swap_requests to include 'ton'
ALTER TABLE swap_requests
  DROP CONSTRAINT IF EXISTS swap_requests_target_currency_check;

ALTER TABLE swap_requests
  ADD CONSTRAINT swap_requests_target_currency_check
  CHECK (target_currency IN ('usdt', 'usdc', 'ton'));

-- 2. crypto_withdrawal_requests — stores user requests to withdraw crypto to
--    an external wallet. Admin processes and sends on-chain manually.
CREATE TABLE IF NOT EXISTS crypto_withdrawal_requests (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id       uuid NOT NULL REFERENCES profiles(id),
  currency      text NOT NULL CHECK (currency IN ('USDT', 'USDC', 'TON')),
  network       text NOT NULL,          -- e.g. 'bep20', 'trc20', 'polygon', 'ton'
  amount        numeric(20, 8) NOT NULL CHECK (amount > 0),
  wallet_address text NOT NULL,
  status        text NOT NULL DEFAULT 'pending'
                  CHECK (status IN ('pending', 'processing', 'completed', 'rejected')),
  tx_hash       text,
  admin_note    text,
  processed_by  uuid REFERENCES profiles(id),
  processed_at  timestamptz,
  created_at    timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_cwr_user
  ON crypto_withdrawal_requests(user_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_cwr_status
  ON crypto_withdrawal_requests(status);

-- RLS
ALTER TABLE crypto_withdrawal_requests ENABLE ROW LEVEL SECURITY;

CREATE POLICY "Users read own withdrawal requests"
  ON crypto_withdrawal_requests FOR SELECT
  USING (auth.uid() = user_id);

CREATE POLICY "Users insert own withdrawal requests"
  ON crypto_withdrawal_requests FOR INSERT
  WITH CHECK (auth.uid() = user_id);

-- 3. submit_withdrawal: atomically deduct crypto balance + create request row
CREATE OR REPLACE FUNCTION submit_withdrawal(
  p_user_id     uuid,
  p_currency    text,
  p_network     text,
  p_amount      numeric,
  p_address     text
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_balance numeric;
BEGIN
  IF auth.uid() IS NULL OR auth.uid() <> p_user_id THEN
    RETURN json_build_object('success', false, 'error', 'Unauthorized withdrawal request');
  END IF;

  IF p_amount IS NULL OR p_amount <= 0 THEN
    RETURN json_build_object('success', false, 'error', 'Withdrawal amount must be greater than zero');
  END IF;

  IF p_currency NOT IN ('USDT', 'USDC', 'TON') THEN
    RETURN json_build_object('success', false, 'error', 'Unsupported withdrawal currency');
  END IF;

  IF nullif(btrim(p_network), '') IS NULL OR nullif(btrim(p_address), '') IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'Network and wallet address are required');
  END IF;

  -- Lock the wallet row
  SELECT balance INTO v_balance
  FROM crypto_wallets
  WHERE user_id = p_user_id AND currency = p_currency
  FOR UPDATE;

  IF v_balance IS NULL THEN
    RETURN json_build_object('success', false, 'error', 'No ' || p_currency || ' wallet found');
  END IF;

  IF v_balance < p_amount THEN
    RETURN json_build_object('success', false, 'error', 'Insufficient ' || p_currency || ' balance');
  END IF;

  -- Deduct balance immediately (held pending admin payout)
  UPDATE crypto_wallets
  SET balance = balance - p_amount,
      updated_at = now()
  WHERE user_id = p_user_id AND currency = p_currency;

  -- Create withdrawal request
  INSERT INTO crypto_withdrawal_requests
    (user_id, currency, network, amount, wallet_address, status)
  VALUES
    (p_user_id, p_currency, btrim(p_network), p_amount, btrim(p_address), 'pending');

  RETURN json_build_object('success', true);
END;
$$;

REVOKE ALL ON FUNCTION submit_withdrawal(uuid, text, text, numeric, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION submit_withdrawal(uuid, text, text, numeric, text) FROM anon;
GRANT EXECUTE ON FUNCTION submit_withdrawal(uuid, text, text, numeric, text) TO authenticated;

-- Process an admin decision atomically. The request lock makes repeated or
-- concurrent decisions harmless, and rejected requests refund the exact
-- amount that was held by submit_withdrawal.
CREATE OR REPLACE FUNCTION process_crypto_withdrawal(
  p_request_id uuid,
  p_status text,
  p_admin_id uuid,
  p_tx_hash text DEFAULT NULL,
  p_admin_note text DEFAULT NULL
)
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_request crypto_withdrawal_requests%ROWTYPE;
  v_new_balance numeric;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM admin_users WHERE user_id = p_admin_id
  ) THEN
    RETURN json_build_object('success', false, 'error_code', 'unauthorized', 'error', 'Admin access required');
  END IF;

  IF p_status NOT IN ('completed', 'rejected') THEN
    RETURN json_build_object('success', false, 'error_code', 'invalid_status', 'error', 'Status must be completed or rejected');
  END IF;

  SELECT *
  INTO v_request
  FROM crypto_withdrawal_requests
  WHERE id = p_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN json_build_object('success', false, 'error_code', 'not_found', 'error', 'Crypto withdrawal not found');
  END IF;

  IF v_request.status <> 'pending' THEN
    RETURN json_build_object(
      'success', false,
      'error_code', 'already_processed',
      'error', 'Withdrawal was already processed',
      'status', v_request.status
    );
  END IF;

  IF p_status = 'rejected' THEN
    UPDATE crypto_wallets
    SET balance = balance + v_request.amount,
        updated_at = now()
    WHERE user_id = v_request.user_id
      AND currency = v_request.currency
    RETURNING balance INTO v_new_balance;

    IF NOT FOUND THEN
      RETURN json_build_object(
        'success', false,
        'error_code', 'wallet_not_found',
        'error', 'Crypto wallet could not be restored'
      );
    END IF;
  END IF;

  UPDATE crypto_withdrawal_requests
  SET status = p_status,
      tx_hash = CASE WHEN p_status = 'completed' THEN nullif(btrim(p_tx_hash), '') ELSE NULL END,
      admin_note = nullif(btrim(p_admin_note), ''),
      processed_by = p_admin_id,
      processed_at = now()
  WHERE id = p_request_id;

  INSERT INTO wallet_audit_logs (user_id, action, details)
  VALUES (
    v_request.user_id,
    CASE WHEN p_status = 'rejected' THEN 'crypto_withdrawal_rejected' ELSE 'crypto_withdrawal_completed' END,
    jsonb_build_object(
      'withdrawal_id', v_request.id,
      'currency', v_request.currency,
      'amount', v_request.amount,
      'network', v_request.network,
      'admin_id', p_admin_id,
      'refunded_balance', CASE WHEN p_status = 'rejected' THEN v_new_balance ELSE NULL END
    )
  );

  RETURN json_build_object('success', true, 'status', p_status, 'withdrawal_id', p_request_id);
END;
$$;

REVOKE ALL ON FUNCTION process_crypto_withdrawal(uuid, text, uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION process_crypto_withdrawal(uuid, text, uuid, text, text) TO service_role;

NOTIFY pgrst, 'reload schema';
