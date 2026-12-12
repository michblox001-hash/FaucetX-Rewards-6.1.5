CREATE SCHEMA IF NOT EXISTS private;

CREATE TABLE IF NOT EXISTS private.fcx_transfer_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  sender_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  request_id uuid NOT NULL,
  recipient_id uuid,
  amount numeric(20,8),
  balance_type text,
  fee numeric(20,8),
  response jsonb,
  status text NOT NULL DEFAULT 'completed'
    CHECK (status IN ('completed')),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (sender_id, request_id)
);

CREATE INDEX IF NOT EXISTS idx_fcx_transfer_requests_sender_request
  ON private.fcx_transfer_requests(sender_id, request_id);

REVOKE ALL ON private.fcx_transfer_requests FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.fcx_transfer_v2(
  p_sender_id uuid,
  p_recipient_identifier text,
  p_is_telegram_id boolean,
  p_amount numeric,
  p_balance_type text,
  p_note text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
BEGIN
  RETURN public.fcx_transfer_v2(
    p_sender_id,
    p_recipient_identifier,
    p_is_telegram_id,
    p_amount,
    p_balance_type,
    p_note,
    gen_random_uuid()
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.fcx_transfer_v2(
  p_sender_id uuid,
  p_recipient_identifier text,
  p_is_telegram_id boolean,
  p_amount numeric,
  p_balance_type text,
  p_note text,
  p_request_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
DECLARE
  v_existing private.fcx_transfer_requests%ROWTYPE;
  v_recipient_id uuid;
  v_recipient_handle text;
  v_recipient_name text;
  v_sender public.profiles%ROWTYPE;
  v_recipient public.profiles%ROWTYPE;
  v_source_balance numeric(20,8);
  v_wallet_balance numeric(20,8);
  v_fee numeric(20,8);
  v_amount_after_fee numeric(20,8);
  v_tx_id uuid;
  v_sender_balance_after numeric(20,8);
  v_recipient_balance_after numeric(20,8);
BEGIN
  IF auth.role() <> 'service_role'
     AND (auth.uid() IS NULL OR auth.uid() <> p_sender_id) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unauthorized');
  END IF;

  IF p_sender_id IS NULL
     OR p_amount IS NULL
     OR p_amount <= 0
     OR p_amount > 100000
     OR p_balance_type NOT IN ('earned', 'promotional')
     OR p_is_telegram_id IS NULL
     OR p_recipient_identifier IS NULL
     OR btrim(p_recipient_identifier) = ''
     OR p_request_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid transfer arguments');
  END IF;

  PERFORM pg_advisory_xact_lock(
    hashtext(p_request_id::text),
    hashtext(p_sender_id::text)
  );

  SELECT * INTO v_existing
  FROM private.fcx_transfer_requests
  WHERE sender_id = p_sender_id AND request_id = p_request_id;

  IF FOUND THEN
    RETURN v_existing.response;
  END IF;

  IF p_is_telegram_id THEN
    IF p_recipient_identifier !~ '^[0-9]+$' THEN
      RETURN jsonb_build_object('success', false, 'error', 'Invalid recipient');
    END IF;
    SELECT id, faucetx_handle, COALESCE(first_name, username, 'User')
    INTO v_recipient_id, v_recipient_handle, v_recipient_name
    FROM public.profiles
    WHERE telegram_id = p_recipient_identifier::bigint
      AND is_banned = false
      AND COALESCE(wallet_status, 'active') = 'active';
  ELSE
    IF btrim(p_recipient_identifier) = '' THEN
      RETURN jsonb_build_object('success', false, 'error', 'Invalid recipient');
    END IF;
    SELECT id, faucetx_handle, COALESCE(first_name, username, 'User')
    INTO v_recipient_id, v_recipient_handle, v_recipient_name
    FROM public.profiles
    WHERE lower(faucetx_handle) = lower(btrim(p_recipient_identifier))
      AND is_banned = false
      AND COALESCE(wallet_status, 'active') = 'active';
  END IF;

  IF v_recipient_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error', 'Recipient not found or inactive');
  END IF;
  IF v_recipient_id = p_sender_id THEN
    RETURN jsonb_build_object('success', false, 'error', 'Cannot send to yourself');
  END IF;

  PERFORM 1
  FROM public.profiles
  WHERE id IN (p_sender_id, v_recipient_id)
  ORDER BY id
  FOR UPDATE;

  SELECT * INTO v_sender
  FROM public.profiles
  WHERE id = p_sender_id
  FOR UPDATE;

  IF NOT FOUND
     OR v_sender.is_banned
     OR COALESCE(v_sender.wallet_status, 'active') <> 'active' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Sender account is inactive');
  END IF;

  SELECT * INTO v_recipient
  FROM public.profiles
  WHERE id = v_recipient_id
  FOR UPDATE;

  v_wallet_balance := COALESCE(v_sender.wallet_balance, 0);
  IF p_balance_type = 'earned' THEN
    v_source_balance := COALESCE(v_sender.earned_balance, 0);
  ELSE
    v_source_balance := COALESCE(v_sender.promotional_balance, 0);
  END IF;

  IF v_source_balance < p_amount THEN
    RETURN jsonb_build_object('success', false, 'error', 'Insufficient balance',
      'balance_type', p_balance_type);
  END IF;
  IF v_wallet_balance < p_amount THEN
    RETURN jsonb_build_object('success', false, 'error', 'Wallet balance inconsistency');
  END IF;
  IF COALESCE(v_sender.daily_transfer_used, 0) + p_amount
     > COALESCE(v_sender.daily_transfer_limit, 0) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Daily transfer limit exceeded');
  END IF;

  v_fee := round(p_amount * 0.005, 8);
  v_amount_after_fee := round(p_amount - v_fee, 8);
  IF v_amount_after_fee <= 0 THEN
    RETURN jsonb_build_object('success', false, 'error', 'Invalid transfer amount');
  END IF;

  IF p_balance_type = 'earned' THEN
    UPDATE public.profiles
    SET earned_balance = COALESCE(earned_balance, 0) - p_amount,
        wallet_balance = COALESCE(wallet_balance, 0) - p_amount,
        daily_transfer_used = COALESCE(daily_transfer_used, 0) + p_amount,
        updated_at = now()
    WHERE id = p_sender_id
    RETURNING wallet_balance INTO v_sender_balance_after;

    UPDATE public.profiles
    SET earned_balance = COALESCE(earned_balance, 0) + v_amount_after_fee,
        wallet_balance = COALESCE(wallet_balance, 0) + v_amount_after_fee,
        total_earned = COALESCE(total_earned, 0) + v_amount_after_fee,
        updated_at = now()
    WHERE id = v_recipient_id
    RETURNING earned_balance INTO v_recipient_balance_after;
  ELSE
    UPDATE public.profiles
    SET promotional_balance = COALESCE(promotional_balance, 0) - p_amount,
        wallet_balance = COALESCE(wallet_balance, 0) - p_amount,
        daily_transfer_used = COALESCE(daily_transfer_used, 0) + p_amount,
        updated_at = now()
    WHERE id = p_sender_id
    RETURNING wallet_balance INTO v_sender_balance_after;

    UPDATE public.profiles
    SET promotional_balance = COALESCE(promotional_balance, 0) + v_amount_after_fee,
        wallet_balance = COALESCE(wallet_balance, 0) + v_amount_after_fee,
        updated_at = now()
    WHERE id = v_recipient_id
    RETURNING promotional_balance INTO v_recipient_balance_after;
  END IF;

  INSERT INTO public.fcx_transactions (
    user_id, type, amount, balance_after, description,
    counterparty_id, counterparty_handle, counterparty_name,
    note, status, reference_id
  )
  VALUES (
    p_sender_id, 'transfer_out', -p_amount, v_sender_balance_after,
    'Sent ' || p_balance_type || ' FCX to ' || v_recipient_name,
    v_recipient_id, v_recipient_handle, v_recipient_name,
    p_note, 'completed', p_request_id::text
  )
  RETURNING id INTO v_tx_id;

  INSERT INTO public.fcx_transactions (
    user_id, type, amount, balance_after, description,
    counterparty_id, counterparty_handle, counterparty_name,
    note, status, reference_id
  )
  VALUES (
    v_recipient_id, 'transfer_in', v_amount_after_fee,
    v_recipient_balance_after,
    'Received ' || p_balance_type || ' FCX from ' ||
      COALESCE(v_sender.first_name, v_sender.username, 'User'),
    p_sender_id,
    v_sender.faucetx_handle,
    COALESCE(v_sender.first_name, v_sender.username, 'User'),
    p_note, 'completed', v_tx_id::text
  );

  INSERT INTO public.wallet_audit_logs (
    user_id, action, details
  )
  VALUES (
    p_sender_id,
    'fcx_transfer',
    jsonb_build_object(
      'request_id', p_request_id,
      'recipient_id', v_recipient_id,
      'amount', p_amount,
      'fee', v_fee,
      'balance_type', p_balance_type,
      'transaction_id', v_tx_id
    )
  );

  v_existing.response := jsonb_build_object(
      'success', true,
      'transaction_id', v_tx_id::text,
      'request_id', p_request_id::text,
      'recipient_id', v_recipient_id,
      'recipient_handle', v_recipient_handle,
      'recipient_name', v_recipient_name,
      'sender_balance_after', v_sender_balance_after,
      'recipient_balance_after', v_recipient_balance_after,
      'balance_type', p_balance_type,
      'fee', v_fee
  );

  INSERT INTO private.fcx_transfer_requests (
    sender_id, request_id, recipient_id, amount, balance_type, fee, response
  )
  VALUES (
    p_sender_id, p_request_id, v_recipient_id, p_amount,
    p_balance_type, v_fee, v_existing.response
  );

  RETURN v_existing.response;
END;
$$;

CREATE OR REPLACE FUNCTION public.fcx_transfer_v2(
  p_sender_id uuid,
  p_recipient_identifier text,
  p_is_telegram_id boolean,
  p_amount numeric,
  p_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, private, auth, extensions, pg_temp
AS $$
BEGIN
  RETURN public.fcx_transfer_v2(
    p_sender_id,
    p_recipient_identifier,
    p_is_telegram_id,
    p_amount,
    'earned',
    p_note,
    gen_random_uuid()
  );
END;
$$;

REVOKE ALL ON FUNCTION public.fcx_transfer_v2(
  uuid, text, boolean, numeric, text
) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.fcx_transfer_v2(
  uuid, text, boolean, numeric, text, text
) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.fcx_transfer_v2(
  uuid, text, boolean, numeric, text, text, uuid
) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.fcx_transfer_v2(
  uuid, text, boolean, numeric, text
) TO service_role;

GRANT EXECUTE ON FUNCTION public.fcx_transfer_v2(
  uuid, text, boolean, numeric, text, text
) TO service_role;

GRANT EXECUTE ON FUNCTION public.fcx_transfer_v2(
  uuid, text, boolean, numeric, text, text, uuid
) TO service_role;

DO $$
BEGIN
  IF to_regprocedure('public.fcx_transfer(uuid,text,boolean,numeric,text)') IS NOT NULL THEN
    EXECUTE 'REVOKE ALL ON FUNCTION public.fcx_transfer(uuid,text,boolean,numeric,text) FROM PUBLIC, anon, authenticated';
  END IF;
  IF to_regprocedure('public.fcx_transfer(uuid,text,boolean,numeric,text,text)') IS NOT NULL THEN
    EXECUTE 'REVOKE ALL ON FUNCTION public.fcx_transfer(uuid,text,boolean,numeric,text,text) FROM PUBLIC, anon, authenticated';
  END IF;
END;
$$;
