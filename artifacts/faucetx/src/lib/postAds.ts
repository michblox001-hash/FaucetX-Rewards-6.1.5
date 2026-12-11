import { supabase } from './supabase';
import { estimatePostAdViews, parsePostAdUrl } from './postAdValidation';
import type { PostAdCampaign, PostAdViewSession } from './types';
export { estimatePostAdViews, parsePostAdUrl } from './postAdValidation';

type JsonRecord = Record<string, unknown>;

function isRecord(value: unknown): value is JsonRecord {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function parseCampaign(value: unknown): PostAdCampaign {
  if (!isRecord(value)) throw new Error('The Post Ad service returned invalid campaign data.');
  if (
    typeof value.campaign_id !== 'string' ||
    typeof value.task_id !== 'string' ||
    typeof value.title !== 'string' ||
    typeof value.description !== 'string' ||
    typeof value.original_post_url !== 'string'
  ) throw new Error('The Post Ad service returned incomplete campaign data.');
  if (
    typeof value.reward_fcx !== 'number' || !Number.isFinite(value.reward_fcx) ||
    typeof value.budget_usd !== 'number' || !Number.isFinite(value.budget_usd) ||
    typeof value.completed_views !== 'number' || !Number.isFinite(value.completed_views) ||
    typeof value.max_views !== 'number' || !Number.isFinite(value.max_views) ||
    typeof value.remaining_views !== 'number' || !Number.isFinite(value.remaining_views) ||
    typeof value.view_seconds !== 'number' || !Number.isFinite(value.view_seconds)
  ) throw new Error('The Post Ad service returned invalid campaign statistics.');
  if (typeof value.title !== 'string' || typeof value.description !== 'string') {
    throw new Error('The Post Ad service returned incomplete campaign data.');
  }
  if (value.post_image_url !== null && typeof value.post_image_url !== 'string') {
    throw new Error('The Post Ad service returned an invalid image URL.');
  }
  if (value.ends_at !== null && typeof value.ends_at !== 'string') {
    throw new Error('The Post Ad service returned an invalid campaign end date.');
  }
  return {
    campaign_id: value.campaign_id,
    task_id: value.task_id,
    title: value.title,
    description: value.description,
    original_post_url: value.original_post_url,
    post_image_url: value.post_image_url,
    reward_fcx: value.reward_fcx,
    budget_usd: value.budget_usd,
    completed_views: value.completed_views,
    max_views: value.max_views,
    remaining_views: value.remaining_views,
    view_seconds: value.view_seconds,
    ends_at: value.ends_at,
  };
}

export async function fetchAvailablePostAds(): Promise<PostAdCampaign[]> {
  const { data, error } = await supabase.rpc('get_available_post_ads');
  if (error) throw error;
  if (!Array.isArray(data)) throw new Error('The Post Ad service returned an invalid campaign list.');
  return data.map(parseCampaign);
}

export async function startPostAdViewSession(taskId: string): Promise<PostAdViewSession> {
  const { data, error } = await supabase.rpc('start_post_ad_view_session', { p_task_id: taskId });
  if (error) throw error;
  if (!isRecord(data) || data.success !== true || typeof data.session_id !== 'string') {
    throw new Error(isRecord(data) && typeof data.error === 'string' ? data.error : 'Unable to start this Post Ad.');
  }
  return { ...parseCampaign(data), session_id: data.session_id, status: typeof data.status === 'string' ? data.status : 'in_progress' };
}

export async function openPostAdView(sessionId: string): Promise<string> {
  const { data, error } = await supabase.rpc('open_post_ad_view', { p_session_id: sessionId });
  if (error) throw error;
  if (!isRecord(data) || data.success !== true || typeof data.original_post_url !== 'string') {
    throw new Error(isRecord(data) && typeof data.error === 'string' ? data.error : 'Unable to open the sponsored post.');
  }
  const url = parsePostAdUrl(data.original_post_url);
  if (!url) throw new Error('The sponsored post URL is not safe to open.');
  return url;
}

export async function checkPostAdViewEligibility(sessionId: string) {
  const { data, error } = await supabase.rpc('check_post_ad_view_eligibility', { p_session_id: sessionId });
  if (error) throw error;
  if (!isRecord(data) || typeof data.eligible !== 'boolean' || typeof data.remaining_seconds !== 'number') {
    throw new Error('The Post Ad service returned invalid viewing eligibility.');
  }
  return { eligible: data.eligible, remainingSeconds: Math.max(0, Math.ceil(data.remaining_seconds)) };
}

export async function claimPostAdViewReward(sessionId: string) {
  const { data, error } = await supabase.rpc('claim_post_ad_view_reward', { p_session_id: sessionId });
  if (error) throw error;
  if (!isRecord(data) || typeof data.success !== 'boolean') {
    throw new Error('The Post Ad service returned an invalid claim response.');
  }
  if (data.success !== true) {
    throw new Error(typeof data.error === 'string' ? data.error : 'This view is not eligible for a reward.');
  }
  if (typeof data.reward_fcx !== 'number' || typeof data.earned_balance !== 'number' || typeof data.settlement_reference !== 'string') {
    throw new Error('The Post Ad service returned incomplete settlement details.');
  }
  return {
    rewardFcx: data.reward_fcx,
    earnedBalance: data.earned_balance,
    settlementReference: data.settlement_reference,
  };
}
