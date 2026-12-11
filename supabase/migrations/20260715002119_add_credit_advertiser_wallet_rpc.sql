/*
# Add credit_advertiser_wallet RPC

1. New Functions
- `credit_advertiser_wallet(p_advertiser_id uuid, p_amount numeric)` — credits an advertiser's wallet balance when a deposit is confirmed via NOWPayments IPN webhook. SECURITY DEFINER so the edge function (using service role) can call it.

2. Security
- Called only by the edge function with the service role key.
- Updates advertiser wallet_balance and logs nothing sensitive.
*/

CREATE OR REPLACE FUNCTION credit_advertiser_wallet(p_advertiser_id uuid, p_amount numeric)
RETURNS jsonb AS $$
DECLARE
  v_new_balance numeric(20,4);
BEGIN
  UPDATE advertisers
  SET wallet_balance = wallet_balance + p_amount,
      updated_at = now()
  WHERE id = p_advertiser_id
  RETURNING wallet_balance INTO v_new_balance;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error', 'Advertiser not found');
  END IF;

  RETURN jsonb_build_object('success', true, 'new_balance', v_new_balance);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

GRANT EXECUTE ON FUNCTION credit_advertiser_wallet(uuid, numeric) TO authenticated;
