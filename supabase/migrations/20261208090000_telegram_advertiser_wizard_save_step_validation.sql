BEGIN;

CREATE OR REPLACE FUNCTION public.save_telegram_advertiser_wizard(
  p_profile_id uuid,
  p_telegram_user_id bigint,
  p_wizard_id uuid,
  p_expected_version integer,
  p_step text,
  p_draft jsonb
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private
AS $$
DECLARE
  v_row public.telegram_advertiser_wizards%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION 'Service authentication required'
      USING ERRCODE = '42501';
  END IF;

  IF p_step IS NULL OR p_step NOT IN (
    'title', 'description', 'destination_url', 'group_chat_id', 'instructions',
    'retention_hours', 'objective', 'action_description', 'integration_id',
    'budget_usd', 'cpc_usd', 'daily_budget_usd', 'countries', 'devices',
    'expires_at', 'verify_admin', 'review'
  ) THEN
    RAISE EXCEPTION 'Unsupported advertiser wizard step'
      USING ERRCODE = '22023';
  END IF;

  IF p_draft IS NULL OR jsonb_typeof(p_draft) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'Advertiser wizard data must be a JSON object'
      USING ERRCODE = '22023';
  END IF;

  UPDATE public.telegram_advertiser_wizards
  SET step = p_step,
      draft = p_draft,
      version = version + 1,
      expires_at = now() + interval '24 hours',
      updated_at = now()
  WHERE id = p_wizard_id
    AND profile_id = p_profile_id
    AND telegram_user_id = p_telegram_user_id
    AND status = 'collecting'
    AND expires_at > now()
    AND version = p_expected_version
  RETURNING * INTO v_row;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Wizard is expired, stale, or belongs to another user';
  END IF;

  RETURN jsonb_build_object(
    'success', true, 'wizard_id', v_row.id, 'step', v_row.step,
    'draft', v_row.draft, 'version', v_row.version, 'campaign_type', v_row.campaign_type
  );
END;
$$;

COMMIT;
