ALTER TABLE public.fcx_transactions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.crypto_wallets ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payment_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.swap_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.wallet_audit_logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.wallet_contacts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.referral_relationships ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.user_withdrawal_levels ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.withdrawal_level_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.withdrawal_level_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.withdrawal_success_events ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE
  public.fcx_transactions,
  public.crypto_wallets,
  public.payment_requests,
  public.swap_requests,
  public.wallet_audit_logs,
  public.wallet_contacts,
  public.referral_relationships,
  public.user_withdrawal_levels,
  public.withdrawal_level_events,
  public.withdrawal_level_settings,
  public.withdrawal_success_events
FROM PUBLIC, anon, authenticated;

GRANT SELECT ON TABLE public.fcx_transactions, public.crypto_wallets,
  public.swap_requests TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.wallet_contacts TO authenticated;
GRANT SELECT, INSERT ON TABLE public.payment_requests TO authenticated;
GRANT UPDATE (status, paid_at) ON TABLE public.payment_requests TO authenticated;

DROP POLICY IF EXISTS fcx_transactions_select_own ON public.fcx_transactions;
CREATE POLICY fcx_transactions_select_own ON public.fcx_transactions
  FOR SELECT TO authenticated USING (user_id = auth.uid());

DROP POLICY IF EXISTS crypto_wallets_select_own ON public.crypto_wallets;
CREATE POLICY crypto_wallets_select_own ON public.crypto_wallets
  FOR SELECT TO authenticated USING (user_id = auth.uid());

DROP POLICY IF EXISTS swap_requests_select_own ON public.swap_requests;
CREATE POLICY swap_requests_select_own ON public.swap_requests
  FOR SELECT TO authenticated USING (user_id = auth.uid());

DROP POLICY IF EXISTS payment_requests_select_participant ON public.payment_requests;
CREATE POLICY payment_requests_select_participant ON public.payment_requests
  FOR SELECT TO authenticated
  USING (requester_id = auth.uid() OR sender_id = auth.uid());

DROP POLICY IF EXISTS payment_requests_insert_requester ON public.payment_requests;
CREATE POLICY payment_requests_insert_requester ON public.payment_requests
  FOR INSERT TO authenticated WITH CHECK (requester_id = auth.uid());

DROP POLICY IF EXISTS payment_requests_pay_sender ON public.payment_requests;
CREATE POLICY payment_requests_pay_sender ON public.payment_requests
  FOR UPDATE TO authenticated
  USING (sender_id = auth.uid() AND status = 'pending')
  WITH CHECK (sender_id = auth.uid() AND status = 'paid');

DROP POLICY IF EXISTS wallet_contacts_manage_own ON public.wallet_contacts;
CREATE POLICY wallet_contacts_manage_own ON public.wallet_contacts
  FOR ALL TO authenticated
  USING (user_id = auth.uid())
  WITH CHECK (user_id = auth.uid());

REVOKE ALL ON FUNCTION public.admin_process_withdrawal(uuid, text, text)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_process_withdrawal(uuid, text, text)
  TO authenticated;
REVOKE ALL ON FUNCTION public.admin_update_settings(jsonb)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_update_settings(jsonb)
  TO authenticated;
REVOKE ALL ON FUNCTION public.claim_daily_bonus()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.claim_daily_bonus()
  TO authenticated;
REVOKE ALL ON FUNCTION public.get_admin_role()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_admin_role()
  TO authenticated;
REVOKE ALL ON FUNCTION public.is_admin()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_admin()
  TO authenticated;

REVOKE ALL ON FUNCTION public.approve_swap(uuid, uuid),
  public.check_daily_transfer_limit(uuid),
  public.cleanup_expired_payment_requests(),
  public.credit_advertiser_wallet(uuid, numeric),
  public.flag_fraud(uuid, text, text, jsonb),
  public.get_wallet_summary(uuid),
  public.log_audit(text, text, uuid, jsonb),
  public.reset_daily_transfer_limits()
FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.approve_swap(uuid, uuid),
  public.check_daily_transfer_limit(uuid),
  public.cleanup_expired_payment_requests(),
  public.credit_advertiser_wallet(uuid, numeric),
  public.flag_fraud(uuid, text, text, jsonb),
  public.get_wallet_summary(uuid),
  public.log_audit(text, text, uuid, jsonb),
  public.reset_daily_transfer_limits()
TO service_role;

DO $$
BEGIN
  IF to_regprocedure('public.fcx_transfer(uuid,text,boolean,numeric,text)') IS NOT NULL THEN
    EXECUTE 'REVOKE ALL ON FUNCTION public.fcx_transfer(uuid,text,boolean,numeric,text) FROM PUBLIC, anon, authenticated';
    EXECUTE 'GRANT EXECUTE ON FUNCTION public.fcx_transfer(uuid,text,boolean,numeric,text) TO service_role';
  END IF;
END;
$$;

DO $$
DECLARE
  v_function record;
BEGIN
  PERFORM set_config('search_path', 'pg_catalog', true);
  FOR v_function IN
    SELECT p.oid::regprocedure AS signature
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE p.prosecdef AND n.nspname IN ('public', 'private')
  LOOP
    EXECUTE format(
      'ALTER FUNCTION %s SET search_path = pg_catalog, public, private, auth, extensions, pg_temp',
      v_function.signature
    );
  END LOOP;
END;
$$;
