import type { PlatformSettings } from './types';

type ChannelPricingSettings = Pick<
  PlatformSettings,
  | 'telegram_channel_global_cpc_usd'
  | 'telegram_channel_user_reward_usd'
  | 'telegram_channel_base_commission_usd'
  | 'telegram_channel_geography_surcharge_usd'
  | 'telegram_channel_min_participants'
  | 'telegram_channel_max_participants'
  | 'exchange_rate_fcx_usd'
>;

type AdvertiserPricingSettings = Pick<
  PlatformSettings,
  | 'telegram_chat_minimum_cpc_usd'
  | 'telegram_chat_platform_charge_usd'
  | 'telegram_bot_minimum_cpc_usd'
  | 'telegram_bot_platform_charge_usd'
  | 'telegram_channel_geography_surcharge_usd'
  | 'telegram_channel_min_participants'
  | 'telegram_channel_max_participants'
  | 'exchange_rate_fcx_usd'
>;

export function normalizePublicTelegramChannel(value: string) {
  const candidate = value.trim();
  let username = candidate.startsWith('@') ? candidate.slice(1) : '';
  if (!username) {
    try {
      const url = new URL(candidate.startsWith('t.me/') ? `https://${candidate}` : candidate);
      if (
        url.protocol !== 'https:' ||
        url.hostname.toLowerCase() !== 't.me' ||
        url.username ||
        url.password ||
        url.search ||
        url.hash
      ) return null;
      const path = url.pathname.split('/').filter(Boolean);
      if (path.length !== 1) return null;
      username = path[0] ?? '';
    } catch {
      return null;
    }
  }
  if (!/^[A-Za-z0-9_]{5,32}$/.test(username)) return null;
  return { username, url: `https://t.me/${username}` };
}

export function normalizeTelegramGroupTarget(value: string):
  | { kind: 'public'; username: string; url: string; isPrivate: false }
  | { kind: 'private'; username: null; url: string; isPrivate: true }
  | null {
  const candidate = value.trim();
  const publicTarget = normalizePublicTelegramChannel(candidate);
  if (publicTarget) {
    return {
      kind: 'public' as const,
      username: publicTarget.username,
      url: publicTarget.url,
      isPrivate: false,
    };
  }
  try {
    const url = new URL(candidate.startsWith('t.me/') ? `https://${candidate}` : candidate);
    if (
      url.protocol !== 'https:' ||
      url.hostname.toLowerCase() !== 't.me' ||
      url.username ||
      url.password ||
      url.search ||
      url.hash
    ) return null;
    const invitePath = url.pathname.replace(/\/+$/, '');
    if (!/^\/(?:\+[A-Za-z0-9_-]{8,}|joinchat\/[A-Za-z0-9_-]{8,})$/.test(invitePath)) return null;
    return { kind: 'private' as const, username: null, url: `https://t.me${invitePath}`, isPrivate: true };
  } catch {
    return null;
  }
}

export function quoteTelegramChannelCampaign(
  settings: ChannelPricingSettings,
  budgetUsd: number,
  targeted: boolean,
) {
  const usdUnit = 100_000_000;
  const userRewardUsd = Math.round(settings.telegram_channel_user_reward_usd * usdUnit) / usdUnit;
  const baseCommissionUsd = Math.round(settings.telegram_channel_base_commission_usd * usdUnit) / usdUnit;
  const geographySurchargeUsd = targeted
    ? Math.round(settings.telegram_channel_geography_surcharge_usd * usdUnit) / usdUnit
    : 0;
  const cpcUnits = Math.round(settings.telegram_channel_global_cpc_usd * usdUnit)
    + (targeted ? Math.round(settings.telegram_channel_geography_surcharge_usd * usdUnit) : 0);
  const cpcUsd = cpcUnits / usdUnit;
  const budgetUnits = Math.round(budgetUsd * 100_000_000);
  const maxParticipants = budgetUnits > 0 && cpcUnits > 0
    ? Math.min(settings.telegram_channel_max_participants, Math.floor(budgetUnits / cpcUnits))
    : 0;
  const rewardFcx = settings.exchange_rate_fcx_usd > 0
    ? Math.round((settings.telegram_channel_user_reward_usd / settings.exchange_rate_fcx_usd) * 10_000) / 10_000
    : 0;
  const commissionUsd = (
    Math.round(settings.telegram_channel_base_commission_usd * usdUnit)
    + (targeted ? Math.round(settings.telegram_channel_geography_surcharge_usd * usdUnit) : 0)
  ) / usdUnit;
  return {
    cpcUsd,
    userRewardUsd,
    baseCommissionUsd,
    geographySurchargeUsd,
    commissionUsd,
    maxParticipants,
    totalParticipantCostUsd: (maxParticipants * cpcUnits) / 100_000_000,
    unallocatedBudgetUsd: Math.max(0, budgetUsd - (maxParticipants * cpcUnits) / 100_000_000),
    rewardFcx,
    withinParticipantLimits: maxParticipants >= settings.telegram_channel_min_participants
      && maxParticipants <= settings.telegram_channel_max_participants,
  };
}

export function quoteTelegramAdvertiserCampaign(
  settings: AdvertiserPricingSettings,
  budgetUsd: number,
  targeted: boolean,
  campaignType: 'chat' | 'bot',
  advertiserCpcUsd: number,
) {
  const usdUnit = 100_000_000;
  const minimumCpcUsd = campaignType === 'bot'
    ? settings.telegram_bot_minimum_cpc_usd
    : settings.telegram_chat_minimum_cpc_usd;
  const platformChargeUsd = campaignType === 'bot'
    ? settings.telegram_bot_platform_charge_usd
    : settings.telegram_chat_platform_charge_usd;
  const participantRewardUsd = advertiserCpcUsd - platformChargeUsd;
  const geographySurchargeUsd = targeted
    ? settings.telegram_channel_geography_surcharge_usd
    : 0;
  const targetedCostUsd = advertiserCpcUsd + geographySurchargeUsd;
  const targetedCostUnits = Math.round(targetedCostUsd * usdUnit);
  const budgetUnits = Math.round(budgetUsd * usdUnit);
  const maxParticipants = budgetUnits > 0 && targetedCostUnits > 0
    ? Math.min(settings.telegram_channel_max_participants, Math.floor(budgetUnits / targetedCostUnits))
    : 0;
  const rewardFcx = settings.exchange_rate_fcx_usd > 0
    ? Math.round((participantRewardUsd / settings.exchange_rate_fcx_usd) * 10_000) / 10_000
    : 0;
  return {
    minimumCpcUsd,
    advertiserCpcUsd,
    participantRewardUsd,
    platformChargeUsd,
    geographySurchargeUsd,
    targetedCostUsd,
    maxParticipants,
    totalParticipantCostUsd: (maxParticipants * targetedCostUnits) / usdUnit,
    rewardFcx,
    withinParticipantLimits: advertiserCpcUsd >= Math.max(0.005, minimumCpcUsd)
      && advertiserCpcUsd <= 1_000_000
      && Math.abs(advertiserCpcUsd * 100_000 - Math.round(advertiserCpcUsd * 100_000)) < 1e-7
      && platformChargeUsd < advertiserCpcUsd
      && participantRewardUsd > 0
      && maxParticipants >= settings.telegram_channel_min_participants
      && maxParticipants <= settings.telegram_channel_max_participants,
  };
}

export function campaignSubmissionFailureMessage(
  result: Record<string, unknown>,
): string | null {
  const code = result.error_code;
  if (code === 'minimum_campaign_budget_not_met') {
    const minimum = Number(result.minimum_campaign_budget_usd);
    const entered = Number(result.entered_budget_usd);
    if (!Number.isFinite(minimum) || minimum <= 0 || !Number.isFinite(entered) || entered < 0) return null;
    return [
      '⚠️ MINIMUM CAMPAIGN BUDGET NOT MET',
      '',
      `The minimum campaign budget is $${minimum.toFixed(2)} USD.`,
      '',
      `Your entered budget: $${entered.toFixed(2)} USD.`,
      '',
      `Please enter a campaign budget of at least $${minimum.toFixed(2)} USD to continue.`,
    ].join('\n');
  }

  if (code === 'insufficient_advertising_balance') {
    const required = Number(result.required_campaign_budget_usd);
    const available = Number(result.available_advertising_balance_usd);
    if (!Number.isFinite(required) || !Number.isFinite(available) || required <= available || available < 0) return null;
    const additional = required - available;
    return [
      '⚠️ INSUFFICIENT ADVERTISING BALANCE',
      '',
      'Your advertising balance is insufficient to fund this campaign.',
      '',
      `Required campaign budget: $${required.toFixed(2)} USD`,
      `Available advertising balance: $${available.toFixed(2)} USD`,
      `Additional amount required: $${additional.toFixed(2)} USD`,
      '',
      `Please recharge your Advertising Balance with at least $${additional.toFixed(2)} USD and try submitting your campaign again.`,
    ].join('\n');
  }
  return null;
}

export function campaignBudgetMeetsMinimum(budget: number, minimum: number): boolean {
  return Number.isFinite(budget) && Number.isFinite(minimum) && minimum > 0 && budget >= minimum;
}

type SubmissionStorage = Pick<Storage, 'getItem' | 'setItem' | 'removeItem'>;

export async function getCampaignSubmissionRequestId(
  scope: string,
  payload: unknown,
  storage: SubmissionStorage = window.sessionStorage,
): Promise<string> {
  const serialized = JSON.stringify({ scope, payload });
  if (serialized === undefined) throw new Error('Unable to prepare a safe campaign submission request.');
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(serialized));
  const fingerprint = [...new Uint8Array(digest)]
    .map((byte) => byte.toString(16).padStart(2, '0'))
    .join('');
  const storageKey = `faucetx:telegram-campaign-submission:${scope}`;
  const existing = storage.getItem(storageKey);
  if (existing) {
    try {
      const saved = JSON.parse(existing) as { fingerprint?: unknown; requestId?: unknown };
      if (
        saved.fingerprint === fingerprint &&
        typeof saved.requestId === 'string' &&
        /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(saved.requestId)
      ) {
        return saved.requestId;
      }
    } catch {
      storage.removeItem(storageKey);
    }
  }
  const requestId = crypto.randomUUID();
  storage.setItem(storageKey, JSON.stringify({ fingerprint, requestId }));
  return requestId;
}

export function clearCampaignSubmissionRequestId(
  scope: string,
  storage: SubmissionStorage = window.sessionStorage,
): void {
  storage.removeItem(`faucetx:telegram-campaign-submission:${scope}`);
}
