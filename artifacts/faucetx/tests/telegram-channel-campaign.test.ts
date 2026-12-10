import assert from 'node:assert/strict';
import test from 'node:test';
import {
  normalizePublicTelegramChannel,
  normalizeTelegramGroupTarget,
  campaignSubmissionFailureMessage,
  campaignBudgetMeetsMinimum,
  clearCampaignSubmissionRequestId,
  getCampaignSubmissionRequestId,
  quoteTelegramAdvertiserCampaign,
  quoteTelegramChannelCampaign,
} from '../src/lib/telegramChannelCampaign.ts';
import { classifyGroupStartMembership } from '../../../supabase/functions/_shared/telegram-group-membership.ts';
import { formatUSDPricing } from '../src/lib/format.ts';

const pricing = {
  telegram_channel_global_cpc_usd: 0.00799,
  telegram_channel_user_reward_usd: 0.0056,
  telegram_channel_base_commission_usd: 0.00239,
  telegram_channel_geography_surcharge_usd: 0.0015,
  telegram_channel_min_participants: 100,
  telegram_channel_max_participants: 100_000,
  exchange_rate_fcx_usd: 0.001,
};

test('accepts public Telegram channel usernames and links only', () => {
  assert.deepEqual(normalizePublicTelegramChannel('@faucetx_channel'), {
    username: 'faucetx_channel',
    url: 'https://t.me/faucetx_channel',
  });
  assert.deepEqual(normalizePublicTelegramChannel('https://t.me/faucetx_channel'), {
    username: 'faucetx_channel',
    url: 'https://t.me/faucetx_channel',
  });
  assert.equal(normalizePublicTelegramChannel('https://t.me/+privateInvite'), null);
  assert.equal(normalizePublicTelegramChannel('https://t.me/channel/123'), null);
  assert.equal(normalizePublicTelegramChannel('https://example.com/channel'), null);
});

test('accepts public group links and private Telegram invite formats only', () => {
  assert.deepEqual(normalizeTelegramGroupTarget('https://t.me/faucetx_group'), {
    kind: 'public',
    username: 'faucetx_group',
    url: 'https://t.me/faucetx_group',
    isPrivate: false,
  });
  assert.deepEqual(normalizeTelegramGroupTarget('https://t.me/+InviteHash_123'), {
    kind: 'private',
    username: null,
    url: 'https://t.me/+InviteHash_123',
    isPrivate: true,
  });
  assert.deepEqual(normalizeTelegramGroupTarget('https://t.me/joinchat/InviteHash_123'), {
    kind: 'private',
    username: null,
    url: 'https://t.me/joinchat/InviteHash_123',
    isPrivate: true,
  });
  assert.equal(normalizeTelegramGroupTarget('https://example.com/group'), null);
  assert.equal(normalizeTelegramGroupTarget('https://t.me/+short'), null);
});

test('only Telegram-confirmed nonmembers pass the group start precheck', () => {
  assert.deepEqual(classifyGroupStartMembership('left'), { eligible: true, evidence: 'left' });
  assert.deepEqual(classifyGroupStartMembership('kicked'), { eligible: true, evidence: 'kicked' });
  assert.deepEqual(classifyGroupStartMembership('restricted', false), {
    eligible: true,
    evidence: 'restricted_not_member',
  });
  assert.equal(classifyGroupStartMembership('member').eligible, false);
  assert.equal(classifyGroupStartMembership('restricted', true).eligible, false);
  assert.equal(classifyGroupStartMembership('unknown', false).reason, 'unavailable');
});

test('calculates worldwide pricing and the participant cap from budget', () => {
  const quote = quoteTelegramChannelCampaign(pricing, 7.99, false);
  assert.equal(quote.cpcUsd, 0.00799);
  assert.equal(quote.userRewardUsd + quote.baseCommissionUsd, quote.cpcUsd);
  assert.equal(quote.commissionUsd, 0.00239);
  assert.equal(quote.maxParticipants, 1000);
  assert.equal(quote.rewardFcx, 5.6);
});

test('charges one geography surcharge per completion regardless of country count', () => {
  const quote = quoteTelegramChannelCampaign(pricing, 9.49, true);
  assert.equal(quote.cpcUsd, 0.00949);
  assert.equal(quote.userRewardUsd + quote.commissionUsd, quote.cpcUsd);
  assert.equal(quote.commissionUsd, 0.00389);
  assert.equal(quote.maxParticipants, 1000);
});

test('displays fractional CPC pricing without rounding away the configured precision', () => {
  assert.equal(formatUSDPricing(0.00799), '$0.00799');
  assert.equal(formatUSDPricing(0.00949), '$0.00949');
  assert.equal(formatUSDPricing(0.0056), '$0.00560');
});

test('formats only authoritative minimum-budget and insufficient-balance outcomes', () => {
  const belowMinimum = campaignSubmissionFailureMessage({
    error_code: 'minimum_campaign_budget_not_met',
    minimum_campaign_budget_usd: 0.1,
    entered_budget_usd: 0.05,
  });
  assert.match(belowMinimum ?? '', /minimum campaign budget is \$0\.10 USD/);
  assert.match(belowMinimum ?? '', /Your entered budget: \$0\.05 USD/);

  const cases = [
    [0, '$7.99'],
    [3, '$4.99'],
  ] as const;
  for (const [available, shortfall] of cases) {
    const message = campaignSubmissionFailureMessage({
      error_code: 'insufficient_advertising_balance',
      required_campaign_budget_usd: 7.99,
      available_advertising_balance_usd: available,
    });
    assert.ok(message?.includes(`Additional amount required: ${shortfall} USD`));
  }
  assert.equal(campaignSubmissionFailureMessage({
    error_code: 'insufficient_advertising_balance',
    required_campaign_budget_usd: 7.99,
    available_advertising_balance_usd: 7.99,
  }), null);
  assert.equal(campaignSubmissionFailureMessage({
    error_code: 'insufficient_advertising_balance',
    required_campaign_budget_usd: 7.99,
    available_advertising_balance_usd: 10,
  }), null);
  assert.equal(campaignSubmissionFailureMessage({
    error_code: 'database_error',
    required_campaign_budget_usd: 7.99,
    available_advertising_balance_usd: 0,
  }), null);
});

test('budget minimum validation accepts the boundary and uses updated settings', () => {
  assert.equal(campaignBudgetMeetsMinimum(0.05, 0.1), false);
  assert.equal(campaignBudgetMeetsMinimum(0.09, 0.1), false);
  assert.equal(campaignBudgetMeetsMinimum(0.1, 0.1), true);
  assert.equal(campaignBudgetMeetsMinimum(1, 0.1), true);
  assert.equal(campaignBudgetMeetsMinimum(0.99, 1), false);
  assert.equal(campaignBudgetMeetsMinimum(1, 1), true);
  assert.equal(campaignBudgetMeetsMinimum(1, Number.NaN), false);
});

test('campaign submission request IDs are stable for retries and rotate when inputs change', async () => {
  const entries = new Map<string, string>();
  const storage = {
    getItem: (key: string) => entries.get(key) ?? null,
    setItem: (key: string, value: string) => entries.set(key, value),
    removeItem: (key: string) => entries.delete(key),
  };
  const first = await getCampaignSubmissionRequestId('advertiser:channel', { budget_usd: 7.99 }, storage);
  const retry = await getCampaignSubmissionRequestId('advertiser:channel', { budget_usd: 7.99 }, storage);
  assert.equal(retry, first);

  const changed = await getCampaignSubmissionRequestId('advertiser:channel', { budget_usd: 8.00 }, storage);
  assert.notEqual(changed, first);
  clearCampaignSubmissionRequestId('advertiser:channel', storage);
  assert.equal(entries.size, 0);
});

test('reports budgets below the configured participant minimum as invalid', () => {
  const quote = quoteTelegramChannelCampaign(pricing, 0.5, false);
  assert.equal(quote.maxParticipants, 62);
  assert.equal(quote.withinParticipantLimits, false);
});

test('quotes advertiser CPC, separate Bot pricing, and one geography surcharge', () => {
  const settings = {
    telegram_chat_minimum_cpc_usd: 0.005,
    telegram_chat_platform_charge_usd: 0.001,
    telegram_bot_minimum_cpc_usd: 0.006,
    telegram_bot_platform_charge_usd: 0.002,
    telegram_channel_geography_surcharge_usd: 0.0015,
    telegram_channel_min_participants: 1,
    telegram_channel_max_participants: 100_000,
    exchange_rate_fcx_usd: 0.001,
  };
  const quote = quoteTelegramAdvertiserCampaign(settings, 1, true, 'bot', 0.008);
  assert.equal(quote.minimumCpcUsd, 0.006);
  assert.equal(quote.advertiserCpcUsd, 0.008);
  assert.equal(quote.platformChargeUsd, 0.002);
  assert.equal(quote.participantRewardUsd, 0.006);
  assert.equal(quote.geographySurchargeUsd, 0.0015);
  assert.equal(quote.targetedCostUsd, 0.0095);
  assert.equal(quote.maxParticipants, 105);
  assert.equal(quote.withinParticipantLimits, true);
  assert.equal(
    quoteTelegramAdvertiserCampaign(settings, 1, false, 'bot', 0.005).withinParticipantLimits,
    false,
  );
});
