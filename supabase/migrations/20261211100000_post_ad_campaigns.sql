ALTER TABLE public.campaigns
  DROP CONSTRAINT IF EXISTS campaigns_status_check,
  ADD CONSTRAINT campaigns_status_check CHECK (status IN (
    'draft', 'pending_approval', 'active', 'paused', 'completed', 'rejected'
  ));

ALTER TABLE public.admin_users
  DROP CONSTRAINT IF EXISTS admin_users_role_check,
  ADD CONSTRAINT admin_users_role_check CHECK (
    role IN ('admin', 'super_admin', 'moderator', 'finance', 'finance_admin', 'advertiser_reviewer')
  );

ALTER TABLE public.campaigns
  ADD COLUMN IF NOT EXISTS post_image_url text,
  ADD COLUMN IF NOT EXISTS post_ad_reward_fcx numeric(20,4),
  ADD COLUMN IF NOT EXISTS post_ad_view_seconds integer,
  ADD COLUMN IF NOT EXISTS post_ad_duration_days integer,
  ADD COLUMN IF NOT EXISTS post_ad_max_views integer,
  ADD COLUMN IF NOT EXISTS post_ad_view_cost_usd numeric(20,8),
  ADD COLUMN IF NOT EXISTS post_ad_refunded_usd numeric(20,4) NOT NULL DEFAULT 0;

ALTER TABLE public.campaigns
  DROP CONSTRAINT IF EXISTS campaigns_post_ad_fields_check,
  ADD CONSTRAINT campaigns_post_ad_fields_check CHECK (
    (post_ad_reward_fcx IS NULL AND post_ad_view_seconds IS NULL
      AND post_ad_duration_days IS NULL AND post_ad_max_views IS NULL AND post_ad_view_cost_usd IS NULL)
    OR (post_ad_reward_fcx > 0 AND budget > 0
      AND spent >= 0 AND spent <= budget
      AND completions >= 0 AND completions <= post_ad_max_views
      AND post_ad_refunded_usd BETWEEN 0 AND budget - spent
      AND post_ad_view_seconds BETWEEN 5 AND 3600
      AND post_ad_duration_days BETWEEN 1 AND 90
      AND post_ad_max_views > 0 AND post_ad_view_cost_usd > 0
    )
  );

CREATE TABLE IF NOT EXISTS private.post_ad_financial_ledger (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  campaign_id uuid NOT NULL REFERENCES public.campaigns(id) ON DELETE RESTRICT,
  task_id uuid NOT NULL REFERENCES public.sponsored_tasks(id) ON DELETE RESTRICT,
  advertiser_id uuid NOT NULL REFERENCES public.advertisers(id) ON DELETE RESTRICT,
  entry_type text NOT NULL CHECK (entry_type IN ('reservation', 'view_reward', 'refund')),
  amount_usd numeric(20,8) NOT NULL CHECK (amount_usd > 0),
  reference_id uuid,
  idempotency_key text NOT NULL UNIQUE,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);
DO $$
DECLARE
  v_missing_columns text;
BEGIN
  SELECT string_agg(required.column_name, ', ' ORDER BY required.column_name)
  INTO v_missing_columns
  FROM unnest(ARRAY[
    'id', 'campaign_id', 'task_id', 'advertiser_id', 'entry_type',
    'amount_usd', 'reference_id', 'idempotency_key', 'metadata', 'created_at'
  ]) AS required(column_name)
  WHERE NOT EXISTS (
    SELECT 1 FROM information_schema.columns c
    WHERE c.table_schema = 'private'
      AND c.table_name = 'post_ad_financial_ledger'
      AND c.column_name = required.column_name
  );
  IF v_missing_columns IS NOT NULL THEN
    RAISE EXCEPTION 'Incompatible private.post_ad_financial_ledger; missing columns: %', v_missing_columns;
  END IF;
END;
$$;
CREATE INDEX IF NOT EXISTS post_ad_financial_ledger_campaign_idx
  ON private.post_ad_financial_ledger(campaign_id, created_at DESC);
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint c
    WHERE c.conrelid = 'private.post_ad_financial_ledger'::regclass
      AND c.contype = 'u'
      AND (
        SELECT array_agg(a.attname ORDER BY key_column.ordinality)
        FROM unnest(c.conkey) WITH ORDINALITY AS key_column(attnum, ordinality)
        JOIN pg_attribute a
          ON a.attrelid = c.conrelid AND a.attnum = key_column.attnum
      ) = ARRAY['idempotency_key']::name[]
  ) THEN
    ALTER TABLE private.post_ad_financial_ledger
      ADD CONSTRAINT post_ad_financial_ledger_idempotency_key_key UNIQUE (idempotency_key);
  END IF;
END;
$$;
ALTER TABLE private.post_ad_financial_ledger ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.post_ad_financial_ledger FROM PUBLIC, anon, authenticated;
GRANT ALL ON private.post_ad_financial_ledger TO service_role;

CREATE TABLE IF NOT EXISTS private.post_ad_campaign_audit (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  campaign_id uuid NOT NULL REFERENCES public.campaigns(id) ON DELETE RESTRICT,
  task_id uuid NOT NULL REFERENCES public.sponsored_tasks(id) ON DELETE RESTRICT,
  admin_user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  action text NOT NULL CHECK (action IN ('approve', 'reject', 'pause', 'resume', 'refund')),
  reason text,
  created_at timestamptz NOT NULL DEFAULT now()
);
DO $$
DECLARE
  v_missing_columns text;
BEGIN
  SELECT string_agg(required.column_name, ', ' ORDER BY required.column_name)
  INTO v_missing_columns
  FROM unnest(ARRAY[
    'id', 'campaign_id', 'task_id', 'admin_user_id', 'action', 'reason', 'created_at'
  ]) AS required(column_name)
  WHERE NOT EXISTS (
    SELECT 1 FROM information_schema.columns c
    WHERE c.table_schema = 'private'
      AND c.table_name = 'post_ad_campaign_audit'
      AND c.column_name = required.column_name
  );
  IF v_missing_columns IS NOT NULL THEN
    RAISE EXCEPTION 'Incompatible private.post_ad_campaign_audit; missing columns: %', v_missing_columns;
  END IF;
END;
$$;
ALTER TABLE private.post_ad_campaign_audit
  DROP CONSTRAINT IF EXISTS post_ad_campaign_audit_action_check,
  ADD CONSTRAINT post_ad_campaign_audit_action_check
  CHECK (action IN ('approve', 'reject', 'pause', 'resume', 'refund'));
ALTER TABLE private.post_ad_campaign_audit ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.post_ad_campaign_audit FROM PUBLIC, anon, authenticated;
GRANT ALL ON private.post_ad_campaign_audit TO service_role;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint c
    WHERE c.conrelid = 'public.task_sessions'::regclass
      AND c.contype = 'u'
      AND (
        SELECT array_agg(a.attname ORDER BY key_column.ordinality)
        FROM unnest(c.conkey) WITH ORDINALITY AS key_column(attnum, ordinality)
        JOIN pg_attribute a
          ON a.attrelid = c.conrelid AND a.attnum = key_column.attnum
      ) = ARRAY['user_id', 'task_id', 'repeat_number']::name[]
  ) THEN
    ALTER TABLE public.task_sessions
      ADD CONSTRAINT task_sessions_user_task_repeat_key
      UNIQUE (user_id, task_id, repeat_number);
  END IF;
END;
$$;

CREATE INDEX IF NOT EXISTS campaigns_post_ad_status_ends_at_idx
  ON public.campaigns(status, ends_at)
  WHERE post_ad_reward_fcx IS NOT NULL;
CREATE INDEX IF NOT EXISTS sponsored_tasks_post_ad_status_campaign_idx
  ON public.sponsored_tasks(status, campaign_id)
  WHERE task_config->'post_ad'->>'version' = '1';
CREATE INDEX IF NOT EXISTS task_sessions_post_ad_task_user_status_idx
  ON public.task_sessions(task_id, user_id, status);

CREATE OR REPLACE FUNCTION public.post_ad_has_permission(p_permission text)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog
AS $$
  SELECT COALESCE((
    SELECT CASE p_permission
      WHEN 'post_ad.campaign.approve' THEN au.role IN ('admin', 'super_admin', 'moderator', 'advertiser_reviewer')
      WHEN 'post_ad.campaign.pause_resume' THEN au.role IN ('admin', 'super_admin', 'moderator')
      WHEN 'post_ad.campaign.reject' THEN au.role IN ('admin', 'super_admin', 'moderator')
      WHEN 'post_ad.advertiser_refund' THEN au.role IN ('admin', 'super_admin', 'finance', 'finance_admin')
      WHEN 'post_ad.settlement.inspect' THEN au.role IN ('admin', 'super_admin', 'finance', 'finance_admin')
      WHEN 'post_ad.campaign.read' THEN au.role IN (
        'admin', 'super_admin', 'moderator', 'advertiser_reviewer', 'finance', 'finance_admin'
      )
      ELSE false
    END
    FROM public.admin_users au
    WHERE au.user_id = auth.uid()
  ), false)
$$;

CREATE OR REPLACE FUNCTION public.post_ad_is_completion(p_completion_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.task_completions tc
    JOIN public.sponsored_tasks t ON t.id = tc.task_id
    WHERE tc.id = p_completion_id
      AND t.task_config->'post_ad'->>'version' = '1'
  )
$$;

DROP POLICY IF EXISTS insert_own_advertiser ON public.advertisers;
DROP POLICY IF EXISTS update_own_advertiser ON public.advertisers;
CREATE POLICY update_own_advertiser ON public.advertisers FOR UPDATE TO authenticated
  USING (user_id = auth.uid())
  WITH CHECK (user_id = auth.uid());
REVOKE INSERT, UPDATE ON public.advertisers FROM PUBLIC, anon, authenticated;
REVOKE UPDATE (wallet_balance, total_spent, status, user_id)
  ON public.advertisers FROM PUBLIC, anon, authenticated;
GRANT UPDATE (company_name, contact_email) ON public.advertisers TO authenticated;

DROP POLICY IF EXISTS campaigns_select_admin ON public.campaigns;
CREATE POLICY campaigns_select_admin ON public.campaigns FOR SELECT TO authenticated
  USING (
    CASE
      WHEN post_ad_reward_fcx IS NOT NULL
        THEN public.post_ad_has_permission('post_ad.campaign.read')
      ELSE EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid())
    END
  );

DROP POLICY IF EXISTS "select_admin_transactions" ON public.transactions;
CREATE POLICY "select_admin_transactions" ON public.transactions
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.admin_users
      WHERE user_id = auth.uid()
        AND role IN ('admin', 'super_admin', 'moderator', 'finance', 'finance_admin')
    )
    AND (
      public.transactions.type <> 'task'
      OR NOT public.post_ad_is_completion(public.transactions.reference_id)
      OR public.post_ad_has_permission('post_ad.settlement.inspect')
    )
  );

DROP POLICY IF EXISTS task_sessions_select_own_or_admin ON public.task_sessions;
CREATE POLICY task_sessions_select_own_or_admin ON public.task_sessions FOR SELECT TO authenticated
  USING (
    user_id = auth.uid()
    OR (
      EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid())
      AND (
        NOT EXISTS (
          SELECT 1 FROM public.sponsored_tasks t
          WHERE t.id = public.task_sessions.task_id
            AND t.task_config->'post_ad'->>'version' = '1'
        )
        OR public.post_ad_has_permission('post_ad.settlement.inspect')
      )
    )
  );

DROP POLICY IF EXISTS task_completions_select_own_or_admin ON public.task_completions;
CREATE POLICY task_completions_select_own_or_admin ON public.task_completions FOR SELECT TO authenticated
  USING (
    user_id = auth.uid()
    OR (
      EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid())
      AND (
        NOT EXISTS (
          SELECT 1 FROM public.sponsored_tasks t
          WHERE t.id = public.task_completions.task_id
            AND t.task_config->'post_ad'->>'version' = '1'
        )
        OR public.post_ad_has_permission('post_ad.settlement.inspect')
      )
    )
  );

DROP POLICY IF EXISTS insert_own_campaigns ON public.campaigns;
CREATE POLICY insert_own_campaigns ON public.campaigns FOR INSERT TO authenticated
  WITH CHECK (
    advertiser_id IN (SELECT id FROM public.advertisers WHERE user_id = auth.uid())
    AND post_ad_reward_fcx IS NULL
  );

DROP POLICY IF EXISTS update_own_campaigns ON public.campaigns;
CREATE POLICY update_own_campaigns ON public.campaigns FOR UPDATE TO authenticated
  USING (
    advertiser_id IN (SELECT id FROM public.advertisers WHERE user_id = auth.uid())
    AND post_ad_reward_fcx IS NULL
  )
  WITH CHECK (
    advertiser_id IN (SELECT id FROM public.advertisers WHERE user_id = auth.uid())
    AND post_ad_reward_fcx IS NULL
  );

DROP POLICY IF EXISTS admin_insert_tasks ON public.sponsored_tasks;
CREATE POLICY admin_insert_tasks ON public.sponsored_tasks FOR INSERT TO authenticated
  WITH CHECK (
    EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid())
    AND task_config->'post_ad'->>'version' IS DISTINCT FROM '1'
  );

DROP POLICY IF EXISTS admin_update_tasks ON public.sponsored_tasks;
CREATE POLICY admin_update_tasks ON public.sponsored_tasks FOR UPDATE TO authenticated
  USING (
    EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid())
    AND task_config->'post_ad'->>'version' IS DISTINCT FROM '1'
  )
  WITH CHECK (
    EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid())
    AND task_config->'post_ad'->>'version' IS DISTINCT FROM '1'
  );

DROP POLICY IF EXISTS admin_delete_tasks ON public.sponsored_tasks;
CREATE POLICY admin_delete_tasks ON public.sponsored_tasks FOR DELETE TO authenticated
  USING (
    EXISTS (SELECT 1 FROM public.admin_users WHERE user_id = auth.uid())
    AND task_config->'post_ad'->>'version' IS DISTINCT FROM '1'
  );

DROP POLICY IF EXISTS advertiser_insert_tasks ON public.sponsored_tasks;
CREATE POLICY advertiser_insert_tasks ON public.sponsored_tasks FOR INSERT TO authenticated
  WITH CHECK (
    advertiser_id IN (SELECT id FROM public.advertisers WHERE user_id = auth.uid())
    AND task_config->'post_ad'->>'version' IS DISTINCT FROM '1'
  );

DROP POLICY IF EXISTS advertiser_update_tasks ON public.sponsored_tasks;
CREATE POLICY advertiser_update_tasks ON public.sponsored_tasks FOR UPDATE TO authenticated
  USING (
    advertiser_id IN (SELECT id FROM public.advertisers WHERE user_id = auth.uid())
    AND task_config->'post_ad'->>'version' IS DISTINCT FROM '1'
  )
  WITH CHECK (
    advertiser_id IN (SELECT id FROM public.advertisers WHERE user_id = auth.uid())
    AND task_config->'post_ad'->>'version' IS DISTINCT FROM '1'
  );

DROP POLICY IF EXISTS advertiser_delete_own_tasks ON public.sponsored_tasks;
CREATE POLICY advertiser_delete_own_tasks ON public.sponsored_tasks FOR DELETE TO authenticated
  USING (
    advertiser_id IN (SELECT id FROM public.advertisers WHERE user_id = auth.uid())
    AND task_config->'post_ad'->>'version' IS DISTINCT FROM '1'
  );

CREATE OR REPLACE FUNCTION private.post_ad_campaign_is_funded(p_campaign_id uuid, p_budget_usd numeric)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM private.post_ad_financial_ledger
    WHERE campaign_id = p_campaign_id
      AND entry_type = 'reservation'
      AND amount_usd = p_budget_usd
  )
$$;

CREATE OR REPLACE FUNCTION private.post_ad_campaign_payload(
  p_task public.sponsored_tasks,
  p_campaign public.campaigns
)
RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, public, private
AS $$
  SELECT jsonb_build_object(
    'campaign_id', p_campaign.id,
    'task_id', p_task.id,
    'title', p_task.title,
    'description', COALESCE(p_task.description, ''),
    'original_post_url', p_campaign.target_url,
    'post_image_url', p_campaign.post_image_url,
    'reward_fcx', p_campaign.post_ad_reward_fcx,
    'budget_usd', p_campaign.budget,
    'completed_views', p_task.completed_count,
    'max_views', p_campaign.post_ad_max_views,
    'remaining_views', GREATEST(0, p_campaign.post_ad_max_views - p_task.completed_count),
    'view_seconds', p_campaign.post_ad_view_seconds,
    'ends_at', p_campaign.ends_at
  )
$$;

CREATE OR REPLACE FUNCTION public.mark_task_action_opened(p_session_id uuid)
RETURNS json
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_session public.task_sessions%ROWTYPE;
BEGIN
  UPDATE public.task_sessions AS s
  SET action_opened_at = COALESCE(s.action_opened_at, now()), updated_at = now()
  WHERE s.id = p_session_id
    AND s.user_id = auth.uid()
    AND s.status = 'in_progress'
    AND EXISTS (
      SELECT 1 FROM public.sponsored_tasks t
      WHERE t.id = s.task_id
        AND t.task_config->'post_ad'->>'version' IS DISTINCT FROM '1'
    )
  RETURNING s.* INTO v_session;
  IF NOT FOUND THEN
    RETURN private.task_result(false, 'rejected', 0, NULL, 'Session cannot be opened', 'invalid_session');
  END IF;
  RETURN private.task_result(true, v_session.status, 0, NULL, NULL, NULL, false, false, v_session);
END;
$$;

CREATE OR REPLACE FUNCTION public.create_post_ad_campaign(
  p_title text,
  p_description text,
  p_original_post_url text,
  p_post_image_url text,
  p_reward_fcx numeric,
  p_budget_usd numeric,
  p_duration_days integer
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_advertiser public.advertisers%ROWTYPE;
  v_settings public.platform_settings%ROWTYPE;
  v_campaign_id uuid;
  v_task_id uuid;
  v_view_cost numeric(20,8);
  v_max_view_count numeric;
  v_max_views integer;
  v_reserved numeric(20,4);
  v_title text := btrim(COALESCE(p_title, ''));
  v_description text := btrim(COALESCE(p_description, ''));
  v_post_url text := btrim(COALESCE(p_original_post_url, ''));
  v_image_url text := nullif(btrim(COALESCE(p_post_image_url, '')), '');
BEGIN
  IF v_user_id IS NULL THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'unauthorized', 'error', 'Authentication required');
  END IF;
  IF length(v_title) NOT BETWEEN 3 AND 100
     OR length(v_description) NOT BETWEEN 10 AND 2000 THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'invalid_fields', 'error', 'Title and description are required');
  END IF;
  IF v_post_url !~ '^https://([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,}([/?#][^[:space:]]*)?$'
     OR v_post_url ~* '^https://(localhost|127\.|10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)' THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'invalid_url', 'error', 'Enter a supported public HTTPS post URL');
  END IF;
  IF v_image_url IS NOT NULL AND (
       v_image_url !~ '^https://([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,}([/?#][^[:space:]]*)?$'
       OR v_image_url ~* '^https://(localhost|127\.|10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)'
     ) THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'invalid_image_url', 'error', 'Post image must use a supported public HTTPS URL');
  END IF;
  IF p_reward_fcx IS NULL OR p_reward_fcx <= 0 OR p_reward_fcx > 1000000000000
     OR p_reward_fcx <> round(p_reward_fcx, 4)
     OR p_budget_usd IS NULL OR p_budget_usd <= 0 OR p_budget_usd > 1000000000
     OR p_budget_usd <> round(p_budget_usd, 4)
     OR p_duration_days IS NULL OR p_duration_days NOT BETWEEN 1 AND 90 THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'invalid_campaign_values', 'error', 'Reward, budget, or duration is invalid');
  END IF;

  SELECT * INTO v_advertiser FROM public.advertisers
  WHERE user_id = v_user_id AND status = 'active' FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'advertiser_unavailable', 'error', 'Active advertiser account not found');
  END IF;
  SELECT * INTO v_settings FROM public.platform_settings WHERE id = 1 FOR SHARE;
  IF NOT FOUND OR v_settings.exchange_rate_fcx_usd <= 0 THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'pricing_unavailable', 'error', 'Campaign pricing is unavailable');
  END IF;
  IF p_budget_usd < v_settings.minimum_campaign_budget_usd THEN
    RETURN jsonb_build_object(
      'success', false, 'error_code', 'minimum_campaign_budget_not_met',
      'minimum_budget_usd', v_settings.minimum_campaign_budget_usd
    );
  END IF;
  IF v_advertiser.wallet_balance < p_budget_usd THEN
    RETURN jsonb_build_object(
      'success', false, 'error_code', 'insufficient_advertising_balance',
      'available_advertising_balance_usd', v_advertiser.wallet_balance,
      'shortfall_usd', p_budget_usd - v_advertiser.wallet_balance
    );
  END IF;

  v_view_cost := round(p_reward_fcx * v_settings.exchange_rate_fcx_usd, 4);
  IF v_view_cost <= 0 THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'budget_below_view_cost', 'error', 'Budget must cover at least one completed view');
  END IF;
  v_max_view_count := floor(p_budget_usd / v_view_cost);
  IF v_max_view_count < 1 OR v_max_view_count > 2147483647 THEN
    RETURN jsonb_build_object('success', false, 'error_code', 'budget_below_view_cost', 'error', 'Budget must cover a supported number of completed views');
  END IF;
  v_max_views := v_max_view_count::integer;
  v_reserved := p_budget_usd::numeric(20,4);

  UPDATE public.advertisers
  SET wallet_balance = wallet_balance - v_reserved, updated_at = now()
  WHERE id = v_advertiser.id;

  INSERT INTO public.campaigns (
    advertiser_id, name, description, budget, spent, reward_per_action, action_type,
    target_url, status, starts_at, ends_at, post_image_url, post_ad_reward_fcx,
    post_ad_view_seconds, post_ad_duration_days, post_ad_max_views, post_ad_view_cost_usd
  ) VALUES (
    v_advertiser.id, v_title, v_description, v_reserved, 0, p_reward_fcx,
    'complete', v_post_url, 'pending_approval', now(),
    NULL, v_image_url, p_reward_fcx,
    30, p_duration_days, v_max_views, v_view_cost
  ) RETURNING id INTO v_campaign_id;

  INSERT INTO public.sponsored_tasks (
    advertiser_id, campaign_id, title, description, category, url, banner_image,
    reward_amount, task_type, target_count, max_participants, completed_count,
    budget, spent, status, verification_method, instructions, task_config,
    starts_at, expires_at
  ) VALUES (
    v_advertiser.id, v_campaign_id, v_title, v_description, 'website_visit',
    v_post_url, v_image_url, p_reward_fcx, 'visit', v_max_views, v_max_views, 0,
    p_reward_fcx * v_max_views, 0, 'pending_approval', 'automatic',
    'Open the original post and view it for at least 30 seconds.',
    jsonb_build_object(
      'version', 1, 'experience', 'watch_earn', 'platform', 'post_ad', 'subcategory', 'post',
      'post_ad', jsonb_build_object(
        'version', 1, 'original_post_url', v_post_url, 'post_image_url', v_image_url,
        'view_seconds', 30
      ),
      'verification', jsonb_build_object('method', 'post_ad_server_only'),
      'reward', jsonb_build_object('allow_repeats', false)
    ),
    now(), NULL
  ) RETURNING id INTO v_task_id;

  INSERT INTO private.post_ad_financial_ledger (
    campaign_id, task_id, advertiser_id, entry_type, amount_usd, idempotency_key, metadata
  ) VALUES (
    v_campaign_id, v_task_id, v_advertiser.id, 'reservation', v_reserved,
    'post-ad-reservation:' || v_campaign_id::text,
    jsonb_build_object('budget_usd', v_reserved, 'max_views', v_max_views)
  );
  RETURN jsonb_build_object(
    'success', true, 'campaign_id', v_campaign_id, 'task_id', v_task_id,
    'max_views', v_max_views, 'reward_cost_fcx', p_reward_fcx * v_max_views,
    'expected_end_at', now() + make_interval(days => p_duration_days)
  );
END;
$$;

CREATE OR REPLACE FUNCTION private.finish_post_ad_campaign(p_task_id uuid)
RETURNS numeric
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_task public.sponsored_tasks%ROWTYPE;
  v_campaign public.campaigns%ROWTYPE;
  v_refund numeric(20,4);
BEGIN
  SELECT * INTO v_task FROM public.sponsored_tasks WHERE id = p_task_id FOR UPDATE;
  IF NOT FOUND OR v_task.campaign_id IS NULL
     OR v_task.task_config->'post_ad'->>'version' IS DISTINCT FROM '1' THEN
    RETURN 0;
  END IF;
  SELECT * INTO v_campaign FROM public.campaigns
  WHERE id = v_task.campaign_id FOR UPDATE;
  IF NOT FOUND OR v_campaign.status = 'completed' THEN
    RETURN 0;
  END IF;
  v_refund := GREATEST(
    0,
    v_campaign.budget - v_campaign.spent - COALESCE(v_campaign.post_ad_refunded_usd, 0)
  )::numeric(20,4);
  IF v_refund > 0 THEN
    UPDATE public.advertisers
    SET wallet_balance = wallet_balance + v_refund, updated_at = now()
    WHERE id = v_campaign.advertiser_id;
    UPDATE public.campaigns
    SET post_ad_refunded_usd = post_ad_refunded_usd + v_refund,
        status = CASE WHEN status = 'rejected' THEN 'rejected' ELSE 'completed' END,
        updated_at = now()
    WHERE id = v_campaign.id;
    INSERT INTO private.post_ad_financial_ledger (
      campaign_id, task_id, advertiser_id, entry_type, amount_usd, idempotency_key, metadata
    ) VALUES (
      v_campaign.id, v_task.id, v_campaign.advertiser_id, 'refund', v_refund,
      'post-ad-refund:' || v_campaign.id::text,
      jsonb_build_object('reason', 'campaign_finished')
    ) ON CONFLICT (idempotency_key) DO NOTHING;
  ELSE
    UPDATE public.campaigns SET status = 'completed', updated_at = now()
    WHERE id = v_campaign.id AND status <> 'rejected';
  END IF;
  UPDATE public.sponsored_tasks SET status = 'completed', updated_at = now()
  WHERE id = v_task.id AND status NOT IN ('rejected', 'cancelled');
  RETURN v_refund;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_available_post_ads()
RETURNS SETOF jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_expired record;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  FOR v_expired IN
    SELECT t.id
    FROM public.sponsored_tasks t
    JOIN public.campaigns c ON c.id = t.campaign_id
    WHERE t.task_config->'post_ad'->>'version' = '1'
      AND c.status IN ('active', 'paused')
      AND (c.ends_at <= now() OR t.completed_count >= c.post_ad_max_views
        OR c.budget - c.spent < c.post_ad_view_cost_usd)
    FOR UPDATE OF t, c SKIP LOCKED
  LOOP
    PERFORM private.finish_post_ad_campaign(v_expired.id);
  END LOOP;
  RETURN QUERY
  SELECT private.post_ad_campaign_payload(t, c)
  FROM public.sponsored_tasks t
  JOIN public.campaigns c ON c.id = t.campaign_id
  WHERE t.task_config->'post_ad'->>'version' = '1'
    AND t.status = 'active' AND c.status = 'active'
    AND (t.expires_at IS NULL OR t.expires_at > now())
    AND c.starts_at <= now() AND (c.ends_at IS NULL OR c.ends_at > now())
    AND t.completed_count < c.post_ad_max_views
    AND c.budget - c.spent >= c.post_ad_view_cost_usd
    AND private.post_ad_campaign_is_funded(c.id, c.budget)
  ORDER BY c.created_at ASC;
END;
$$;

CREATE OR REPLACE FUNCTION public.start_post_ad_view_session(p_task_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_task public.sponsored_tasks%ROWTYPE;
  v_campaign public.campaigns%ROWTYPE;
  v_session public.task_sessions%ROWTYPE;
BEGIN
  IF v_user_id IS NULL THEN RETURN jsonb_build_object('success', false, 'error', 'Authentication required'); END IF;
  SELECT * INTO v_task FROM public.sponsored_tasks WHERE id = p_task_id FOR UPDATE;
  IF NOT FOUND OR v_task.task_config->'post_ad'->>'version' IS DISTINCT FROM '1' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Post Ad is unavailable');
  END IF;
  SELECT * INTO v_campaign FROM public.campaigns WHERE id = v_task.campaign_id FOR UPDATE;
  IF NOT FOUND OR v_task.status <> 'active' OR v_campaign.status <> 'active'
     OR (v_campaign.ends_at IS NOT NULL AND v_campaign.ends_at <= now())
     OR v_task.completed_count >= v_campaign.post_ad_max_views
     OR v_campaign.budget - v_campaign.spent < v_campaign.post_ad_view_cost_usd
     OR NOT private.post_ad_campaign_is_funded(v_campaign.id, v_campaign.budget) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Post Ad is no longer available');
  END IF;
  IF EXISTS (SELECT 1 FROM public.task_completions WHERE task_id = p_task_id AND user_id = v_user_id) THEN
    RETURN jsonb_build_object('success', false, 'error', 'You have already claimed this Post Ad');
  END IF;
  SELECT * INTO v_session FROM public.task_sessions
  WHERE task_id = p_task_id AND user_id = v_user_id AND repeat_number = 1 FOR UPDATE;
  IF FOUND AND v_session.status NOT IN ('in_progress', 'verification_failed', 'expired') THEN
    RETURN jsonb_build_object('success', false, 'error', 'This Post Ad session is no longer available');
  END IF;
  IF NOT FOUND THEN
    INSERT INTO public.task_sessions (task_id, user_id, repeat_number, expires_at)
    VALUES (p_task_id, v_user_id, 1, LEAST(
      COALESCE(v_task.expires_at, now() + interval '24 hours'),
      now() + interval '24 hours'
    ))
    ON CONFLICT (user_id, task_id, repeat_number) DO NOTHING
    RETURNING * INTO v_session;
    IF NOT FOUND THEN
      SELECT * INTO v_session FROM public.task_sessions
      WHERE task_id = p_task_id AND user_id = v_user_id AND repeat_number = 1
      FOR UPDATE;
    END IF;
  END IF;
  IF v_session.status IN ('verification_failed', 'expired') THEN
    UPDATE public.task_sessions
    SET status = 'in_progress', action_opened_at = NULL, verification_data = '{}'::jsonb,
        expires_at = LEAST(COALESCE(v_task.expires_at, now() + interval '24 hours'), now() + interval '24 hours'),
        last_error = NULL, last_error_code = NULL, updated_at = now()
    WHERE id = v_session.id RETURNING * INTO v_session;
  END IF;
  RETURN private.post_ad_campaign_payload(v_task, v_campaign)
    || jsonb_build_object('success', true, 'session_id', v_session.id, 'status', v_session.status);
END;
$$;

CREATE OR REPLACE FUNCTION public.open_post_ad_view(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_session public.task_sessions%ROWTYPE;
  v_task public.sponsored_tasks%ROWTYPE;
  v_campaign public.campaigns%ROWTYPE;
BEGIN
  IF v_user_id IS NULL THEN RETURN jsonb_build_object('success', false, 'error', 'Authentication required'); END IF;
  SELECT * INTO v_session FROM public.task_sessions
  WHERE id = p_session_id AND user_id = v_user_id FOR UPDATE;
  IF NOT FOUND OR v_session.status <> 'in_progress' THEN
    RETURN jsonb_build_object('success', false, 'error', 'View session is unavailable');
  END IF;
  SELECT * INTO v_task FROM public.sponsored_tasks WHERE id = v_session.task_id FOR UPDATE;
  SELECT * INTO v_campaign FROM public.campaigns WHERE id = v_task.campaign_id FOR UPDATE;
  IF NOT FOUND OR v_task.task_config->'post_ad'->>'version' IS DISTINCT FROM '1'
     OR v_task.status <> 'active' OR v_campaign.status <> 'active'
     OR (v_campaign.ends_at IS NOT NULL AND v_campaign.ends_at <= now())
     OR v_session.expires_at <= now()
     OR NOT private.post_ad_campaign_is_funded(v_campaign.id, v_campaign.budget) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Post Ad is no longer available');
  END IF;
  UPDATE public.task_sessions
  SET action_opened_at = now(),
      verification_data = COALESCE(verification_data, '{}'::jsonb)
        || jsonb_build_object('post_ad_campaign_id', v_campaign.id),
      updated_at = now()
  WHERE id = v_session.id RETURNING * INTO v_session;
  RETURN jsonb_build_object('success', true, 'original_post_url', v_campaign.target_url);
END;
$$;

CREATE OR REPLACE FUNCTION public.check_post_ad_view_eligibility(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_session public.task_sessions%ROWTYPE;
  v_task public.sponsored_tasks%ROWTYPE;
  v_campaign public.campaigns%ROWTYPE;
  v_remaining numeric;
BEGIN
  IF v_user_id IS NULL THEN RETURN jsonb_build_object('eligible', false, 'remaining_seconds', 0); END IF;
  SELECT * INTO v_session FROM public.task_sessions
  WHERE id = p_session_id AND user_id = v_user_id;
  IF NOT FOUND OR v_session.status <> 'in_progress'
     OR v_session.action_opened_at IS NULL OR v_session.expires_at <= now() THEN
    RETURN jsonb_build_object('eligible', false, 'remaining_seconds', 0);
  END IF;
  SELECT * INTO v_task FROM public.sponsored_tasks WHERE id = v_session.task_id;
  SELECT * INTO v_campaign FROM public.campaigns WHERE id = v_task.campaign_id;
  IF NOT FOUND OR v_task.task_config->'post_ad'->>'version' IS DISTINCT FROM '1'
     OR v_task.status <> 'active' OR v_campaign.status <> 'active'
     OR (v_campaign.ends_at IS NOT NULL AND v_campaign.ends_at <= now())
     OR NOT private.post_ad_campaign_is_funded(v_campaign.id, v_campaign.budget) THEN
    RETURN jsonb_build_object('eligible', false, 'remaining_seconds', 0);
  END IF;
  v_remaining := GREATEST(
    0,
    v_campaign.post_ad_view_seconds - extract(epoch FROM (now() - v_session.action_opened_at))
  );
  RETURN jsonb_build_object('eligible', v_remaining <= 0, 'remaining_seconds', ceil(v_remaining));
END;
$$;

CREATE OR REPLACE FUNCTION public.claim_post_ad_view_reward(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_session public.task_sessions%ROWTYPE;
  v_task public.sponsored_tasks%ROWTYPE;
  v_campaign public.campaigns%ROWTYPE;
  v_result json;
  v_completion_id uuid;
  v_transaction_id uuid;
  v_earned_balance numeric(20,4);
  v_reward numeric(20,4);
  v_view_cost numeric(20,8);
BEGIN
  IF v_user_id IS NULL THEN RETURN jsonb_build_object('success', false, 'error', 'Authentication required'); END IF;
  SELECT * INTO v_session FROM public.task_sessions
  WHERE id = p_session_id AND user_id = v_user_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success', false, 'error', 'View session not found'); END IF;
  IF v_session.status = 'rewarded' THEN
    SELECT id, reward_amount INTO v_completion_id, v_reward
    FROM public.task_completions WHERE id = v_session.completion_id;
    SELECT id INTO v_transaction_id FROM public.transactions
    WHERE reference_id = v_completion_id AND type = 'task' ORDER BY created_at DESC LIMIT 1;
    SELECT earned_balance INTO v_earned_balance FROM public.profiles WHERE id = v_user_id;
    RETURN jsonb_build_object(
      'success', true, 'reward_fcx', v_reward, 'earned_balance', v_earned_balance,
      'settlement_reference', v_transaction_id
    );
  END IF;
  IF v_session.status <> 'in_progress' OR v_session.action_opened_at IS NULL
     OR v_session.expires_at <= now()
     OR now() < v_session.action_opened_at + interval '1 second' THEN
    RETURN jsonb_build_object('success', false, 'error', 'View session is not eligible');
  END IF;

  SELECT * INTO v_task FROM public.sponsored_tasks WHERE id = v_session.task_id FOR UPDATE;
  SELECT * INTO v_campaign FROM public.campaigns WHERE id = v_task.campaign_id FOR UPDATE;
  IF NOT FOUND OR v_task.task_config->'post_ad'->>'version' IS DISTINCT FROM '1'
     OR v_task.status <> 'active' OR v_campaign.status <> 'active'
     OR (v_campaign.ends_at IS NOT NULL AND v_campaign.ends_at <= now())
     OR NOT private.post_ad_campaign_is_funded(v_campaign.id, v_campaign.budget) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Post Ad is no longer available');
  END IF;
  IF now() < v_session.action_opened_at + make_interval(secs => v_campaign.post_ad_view_seconds) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Required viewing duration has not elapsed');
  END IF;
  v_reward := v_campaign.post_ad_reward_fcx;
  v_view_cost := v_campaign.post_ad_view_cost_usd;
  IF v_task.completed_count >= v_campaign.post_ad_max_views
     OR v_campaign.budget - v_campaign.spent < v_view_cost THEN
    PERFORM private.finish_post_ad_campaign(v_task.id);
    RETURN jsonb_build_object('success', false, 'error', 'Post Ad budget or view target is exhausted');
  END IF;
  IF EXISTS (SELECT 1 FROM public.task_completions WHERE task_id = v_task.id AND user_id = v_user_id) THEN
    RETURN jsonb_build_object('success', false, 'error', 'You have already claimed this Post Ad');
  END IF;

  UPDATE public.task_sessions
  SET status = 'verified', verified_at = now(),
      verification_data = COALESCE(verification_data, '{}'::jsonb)
        || jsonb_build_object('post_ad_view_seconds', v_campaign.post_ad_view_seconds),
      updated_at = now()
  WHERE id = v_session.id;
  v_result := private.finalize_task_session(v_session.id);
  IF COALESCE((v_result->>'success')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Post Ad reward settlement failed: %',
      COALESCE(v_result->>'error', 'unknown settlement error');
  END IF;
  SELECT completion_id INTO v_completion_id FROM public.task_sessions WHERE id = v_session.id;
  UPDATE public.profiles
  SET earned_balance = COALESCE(earned_balance, 0) + v_reward, updated_at = now()
  WHERE id = v_user_id RETURNING earned_balance INTO v_earned_balance;

  UPDATE public.campaigns
  SET spent = spent + v_view_cost, completions = completions + 1, updated_at = now()
  WHERE id = v_campaign.id;
  UPDATE public.advertisers
  SET total_spent = total_spent + v_view_cost, updated_at = now()
  WHERE id = v_campaign.advertiser_id;
  INSERT INTO private.post_ad_financial_ledger (
    campaign_id, task_id, advertiser_id, entry_type, amount_usd, reference_id,
    idempotency_key, metadata
  ) VALUES (
    v_campaign.id, v_task.id, v_campaign.advertiser_id, 'view_reward', v_view_cost,
    v_completion_id, 'post-ad-view:' || v_completion_id::text,
    jsonb_build_object('user_id', v_user_id, 'reward_fcx', v_reward)
  ) ON CONFLICT (idempotency_key) DO NOTHING;
  SELECT id INTO v_transaction_id FROM public.transactions
  WHERE reference_id = v_completion_id AND type = 'task'
  ORDER BY created_at DESC LIMIT 1;
  IF v_task.completed_count + 1 >= v_campaign.post_ad_max_views
     OR v_campaign.budget - (v_campaign.spent + v_view_cost) < v_view_cost THEN
    PERFORM private.finish_post_ad_campaign(v_task.id);
  END IF;
  RETURN jsonb_build_object(
    'success', true, 'reward_fcx', v_reward, 'earned_balance', v_earned_balance,
    'settlement_reference', v_transaction_id
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.manage_post_ad_campaign(
  p_task_id uuid,
  p_action text,
  p_reason text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_admin uuid := auth.uid();
  v_task public.sponsored_tasks%ROWTYPE;
  v_campaign public.campaigns%ROWTYPE;
BEGIN
  IF v_admin IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.admin_users WHERE user_id = v_admin
  ) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Administrator authorization required');
  END IF;
  IF p_action IS NULL OR p_action NOT IN ('approve', 'reject', 'pause', 'resume') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Unsupported campaign action');
  END IF;
  IF p_action = 'approve'
     AND NOT public.post_ad_has_permission('post_ad.campaign.approve') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Campaign approval permission required');
  ELSIF p_action IN ('pause', 'resume')
     AND NOT public.post_ad_has_permission('post_ad.campaign.pause_resume') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Campaign management permission required');
  ELSIF p_action = 'reject'
     AND NOT public.post_ad_has_permission('post_ad.campaign.reject') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Campaign rejection permission required');
  END IF;
  SELECT * INTO v_task FROM public.sponsored_tasks WHERE id = p_task_id FOR UPDATE;
  IF NOT FOUND OR v_task.task_config->'post_ad'->>'version' IS DISTINCT FROM '1' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Post Ad campaign not found');
  END IF;
  SELECT * INTO v_campaign FROM public.campaigns WHERE id = v_task.campaign_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success', false, 'error', 'Campaign record not found'); END IF;

  IF p_action = 'approve' AND v_task.status = 'pending_approval'
     AND v_campaign.status = 'pending_approval'
     AND v_campaign.budget - v_campaign.spent - v_campaign.post_ad_refunded_usd >= v_campaign.post_ad_view_cost_usd
     AND private.post_ad_campaign_is_funded(v_campaign.id, v_campaign.budget) THEN
    UPDATE public.sponsored_tasks SET status = 'active', starts_at = now(), updated_at = now() WHERE id = v_task.id;
    UPDATE public.campaigns
    SET status = 'active', starts_at = now(),
        ends_at = now() + make_interval(days => v_campaign.post_ad_duration_days),
        updated_at = now()
    WHERE id = v_campaign.id;
    UPDATE public.sponsored_tasks
    SET starts_at = now(), expires_at = now() + make_interval(days => v_campaign.post_ad_duration_days),
        updated_at = now()
    WHERE id = v_task.id;
  ELSIF p_action = 'reject' AND v_task.status = 'pending_approval'
        AND length(btrim(COALESCE(p_reason, ''))) > 0 THEN
    UPDATE public.sponsored_tasks SET status = 'rejected', updated_at = now() WHERE id = v_task.id;
    UPDATE public.campaigns SET status = 'rejected', updated_at = now() WHERE id = v_campaign.id;
  ELSIF p_action = 'pause' AND v_task.status = 'active' AND v_campaign.status = 'active' THEN
    UPDATE public.sponsored_tasks SET status = 'paused', updated_at = now() WHERE id = v_task.id;
    UPDATE public.campaigns SET status = 'paused', updated_at = now() WHERE id = v_campaign.id;
    UPDATE public.task_sessions
    SET status = 'expired', last_error = 'Campaign paused', last_error_code = 'campaign_paused',
        updated_at = now()
    WHERE task_id = v_task.id AND status = 'in_progress';
  ELSIF p_action = 'resume' AND v_task.status = 'paused' AND v_campaign.status = 'paused'
        AND v_campaign.ends_at > now()
        AND v_task.completed_count < v_campaign.post_ad_max_views
        AND v_campaign.budget - v_campaign.spent >= v_campaign.post_ad_view_cost_usd THEN
    UPDATE public.sponsored_tasks SET status = 'active', updated_at = now() WHERE id = v_task.id;
    UPDATE public.campaigns SET status = 'active', updated_at = now() WHERE id = v_campaign.id;
  ELSE
    RETURN jsonb_build_object('success', false, 'error', 'Campaign cannot perform this action in its current state');
  END IF;

  INSERT INTO private.post_ad_campaign_audit(campaign_id, task_id, admin_user_id, action, reason)
  VALUES (v_campaign.id, v_task.id, v_admin, p_action, nullif(btrim(p_reason), ''));
  RETURN jsonb_build_object('success', true, 'action', p_action);
END;
$$;

CREATE OR REPLACE FUNCTION public.refund_post_ad_campaign(p_task_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_admin uuid := auth.uid();
  v_task public.sponsored_tasks%ROWTYPE;
  v_campaign public.campaigns%ROWTYPE;
  v_expected_refund numeric(20,4);
  v_refund numeric(20,4);
  v_available_balance numeric(20,4);
BEGIN
  IF v_admin IS NULL
     OR NOT public.post_ad_has_permission('post_ad.advertiser_refund') THEN
    RETURN jsonb_build_object('success', false, 'error', 'Advertiser refund permission required');
  END IF;
  SELECT * INTO v_task FROM public.sponsored_tasks WHERE id = p_task_id FOR UPDATE;
  IF NOT FOUND OR v_task.task_config->'post_ad'->>'version' IS DISTINCT FROM '1'
     OR v_task.status <> 'rejected' THEN
    RETURN jsonb_build_object('success', false, 'error', 'Only rejected Post Ad campaigns can be refunded');
  END IF;
  SELECT * INTO v_campaign FROM public.campaigns WHERE id = v_task.campaign_id FOR UPDATE;
  IF NOT FOUND OR v_campaign.status <> 'rejected'
     OR NOT private.post_ad_campaign_is_funded(v_campaign.id, v_campaign.budget) THEN
    RETURN jsonb_build_object('success', false, 'error', 'Rejected campaign reservation is unavailable');
  END IF;
  v_expected_refund := GREATEST(
    0,
    v_campaign.budget - v_campaign.spent - COALESCE(v_campaign.post_ad_refunded_usd, 0)
  )::numeric(20,4);
  v_refund := private.finish_post_ad_campaign(v_task.id);
  IF v_expected_refund > 0 THEN
    INSERT INTO private.post_ad_campaign_audit(campaign_id, task_id, admin_user_id, action, reason)
    VALUES (v_campaign.id, v_task.id, v_admin, 'refund', 'Rejected campaign reservation refunded');
  END IF;
  SELECT wallet_balance INTO v_available_balance
  FROM public.advertisers WHERE id = v_campaign.advertiser_id;
  RETURN jsonb_build_object(
    'success', true,
    'refund_usd', v_refund,
    'already_refunded', v_expected_refund = 0,
    'available_advertising_balance_usd', v_available_balance
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_post_ad_admin_details(p_task_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public, private
AS $$
DECLARE
  v_task public.sponsored_tasks%ROWTYPE;
  v_campaign public.campaigns%ROWTYPE;
  v_claims jsonb;
  v_claim_count bigint;
BEGIN
  IF auth.uid() IS NULL
     OR NOT public.post_ad_has_permission('post_ad.settlement.inspect') THEN
    RAISE EXCEPTION 'Post Ad settlement inspection permission required';
  END IF;
  SELECT * INTO v_task FROM public.sponsored_tasks WHERE id = p_task_id;
  IF NOT FOUND OR v_task.task_config->'post_ad'->>'version' IS DISTINCT FROM '1' THEN
    RAISE EXCEPTION 'Post Ad campaign not found';
  END IF;
  SELECT * INTO v_campaign FROM public.campaigns WHERE id = v_task.campaign_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Campaign record not found'; END IF;
  SELECT count(*) INTO v_claim_count
  FROM public.task_completions tc
  JOIN public.transactions tx ON tx.reference_id = tc.id AND tx.type = 'task'
  WHERE tc.task_id = p_task_id;
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'user_id', recent.user_id,
    'reward_fcx', recent.reward_amount,
    'settlement_reference', recent.transaction_id,
    'settled_at', recent.settled_at
  ) ORDER BY recent.settled_at DESC), '[]'::jsonb)
  INTO v_claims
  FROM (
    SELECT tc.user_id, tc.reward_amount, tc.id, tc.created_at, tx.id AS transaction_id, tx.created_at AS settled_at
    FROM public.task_completions tc
    JOIN public.transactions tx ON tx.reference_id = tc.id AND tx.type = 'task'
    WHERE tc.task_id = p_task_id
    ORDER BY tx.created_at DESC
    LIMIT 50
  ) recent;
  RETURN jsonb_build_object(
    'campaign', jsonb_build_object(
      'campaign_id', v_campaign.id,
      'original_post_url', v_campaign.target_url,
      'post_image_url', v_campaign.post_image_url,
      'budget_usd', v_campaign.budget,
      'spent_usd', v_campaign.spent,
      'refunded_usd', v_campaign.post_ad_refunded_usd,
      'reward_fcx', v_campaign.post_ad_reward_fcx,
      'view_seconds', v_campaign.post_ad_view_seconds,
      'duration_days', v_campaign.post_ad_duration_days,
      'max_views', v_campaign.post_ad_max_views,
      'completed_views', v_task.completed_count,
      'ends_at', v_campaign.ends_at
    ),
    'claim_count', v_claim_count,
    'claims', v_claims
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_post_ad_campaign(text, text, text, text, numeric, numeric, integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_available_post_ads() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.start_post_ad_view_session(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.open_post_ad_view(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.check_post_ad_view_eligibility(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.claim_post_ad_view_reward(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.manage_post_ad_campaign(uuid, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.refund_post_ad_campaign(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_post_ad_admin_details(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION private.post_ad_campaign_payload(public.sponsored_tasks, public.campaigns) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.post_ad_campaign_is_funded(uuid, numeric) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.finish_post_ad_campaign(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.post_ad_has_permission(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_ad_has_permission(text) TO authenticated;
REVOKE ALL ON FUNCTION public.post_ad_is_completion(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_ad_is_completion(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_post_ad_campaign(text, text, text, text, numeric, numeric, integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_available_post_ads() TO authenticated;
GRANT EXECUTE ON FUNCTION public.start_post_ad_view_session(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.open_post_ad_view(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.check_post_ad_view_eligibility(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.claim_post_ad_view_reward(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.manage_post_ad_campaign(uuid, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.refund_post_ad_campaign(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_post_ad_admin_details(uuid) TO authenticated;

NOTIFY pgrst, 'reload schema';
