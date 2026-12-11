-- Admin Users supervision needs read-only access to user records and their
-- related activity. Mutations remain restricted to the existing RPCs.

DROP POLICY IF EXISTS "select_admin_profiles" ON public.profiles;
CREATE POLICY "select_admin_profiles" ON public.profiles
  FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1
    FROM public.admin_users
    WHERE user_id = auth.uid()
      AND role IN ('admin', 'super_admin', 'moderator', 'finance')
  ));

DROP POLICY IF EXISTS "select_admin_mining_sessions" ON public.mining_sessions;
CREATE POLICY "select_admin_mining_sessions" ON public.mining_sessions
  FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1
    FROM public.admin_users
    WHERE user_id = auth.uid()
      AND role IN ('admin', 'super_admin', 'moderator', 'finance')
  ));

DROP POLICY IF EXISTS "select_admin_ad_views" ON public.ad_views;
CREATE POLICY "select_admin_ad_views" ON public.ad_views
  FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1
    FROM public.admin_users
    WHERE user_id = auth.uid()
      AND role IN ('admin', 'super_admin', 'moderator', 'finance')
  ));

DROP POLICY IF EXISTS "select_admin_referrals" ON public.referrals;
CREATE POLICY "select_admin_referrals" ON public.referrals
  FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1
    FROM public.admin_users
    WHERE user_id = auth.uid()
      AND role IN ('admin', 'super_admin', 'moderator', 'finance')
  ));

DROP POLICY IF EXISTS "select_admin_transactions" ON public.transactions;
CREATE POLICY "select_admin_transactions" ON public.transactions
  FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1
    FROM public.admin_users
    WHERE user_id = auth.uid()
      AND role IN ('admin', 'super_admin', 'moderator', 'finance')
  ));

DROP POLICY IF EXISTS "select_admin_withdrawals" ON public.withdrawal_requests;
CREATE POLICY "select_admin_withdrawals" ON public.withdrawal_requests
  FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1
    FROM public.admin_users
    WHERE user_id = auth.uid()
      AND role IN ('admin', 'super_admin', 'moderator', 'finance')
  ));

DROP POLICY IF EXISTS "select_admin_crypto_swaps" ON public.swap_requests;
CREATE POLICY "select_admin_crypto_swaps" ON public.swap_requests
  FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1
    FROM public.admin_users
    WHERE user_id = auth.uid()
      AND role IN ('admin', 'super_admin', 'moderator', 'finance')
  ));