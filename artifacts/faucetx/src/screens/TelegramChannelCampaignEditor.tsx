import { useEffect, useMemo, useState } from 'react';
import { ArrowLeft, Check, ChevronLeft, ChevronRight, Copy, Globe, RefreshCw, Smartphone, Users } from 'lucide-react';
import { supabase } from '../lib/supabase';
import { formatUSD, formatUSDPricing } from '../lib/format';
import { showToast } from '../components/ui/Toast';
import type { Advertiser, PlatformSettings } from '../lib/types';
import {
  normalizePublicTelegramChannel,
  normalizeTelegramGroupTarget,
  campaignSubmissionFailureMessage,
  campaignBudgetMeetsMinimum,
  clearCampaignSubmissionRequestId,
  getCampaignSubmissionRequestId,
  quoteTelegramAdvertiserCampaign,
  quoteTelegramChannelCampaign,
} from '../lib/telegramChannelCampaign';

const COUNTRIES = [
  ['US', 'United States'], ['GB', 'United Kingdom'], ['IN', 'India'], ['NG', 'Nigeria'],
  ['BR', 'Brazil'], ['ID', 'Indonesia'], ['RU', 'Russia'], ['PH', 'Philippines'],
  ['VN', 'Vietnam'], ['TR', 'Turkey'], ['PK', 'Pakistan'], ['BD', 'Bangladesh'],
  ['EG', 'Egypt'], ['KE', 'Kenya'], ['GH', 'Ghana'], ['ZA', 'South Africa'],
  ['DE', 'Germany'], ['FR', 'France'], ['UA', 'Ukraine'], ['TH', 'Thailand'],
] as const;

const DEVICES = [
  { key: 'mobile', label: 'Mobile', icon: Smartphone },
  { key: 'desktop', label: 'Desktop', icon: Globe },
  { key: 'tablet', label: 'Tablet', icon: Users },
] as const;

const inputClass = 'w-full rounded-xl border border-white/10 bg-white/5 px-4 py-3 text-sm text-white outline-none placeholder:text-muted focus:border-brand-success/40';

interface BotIntegration {
  id: string;
  bot_username: string;
  status: string;
  affiliate_tracking_status: string;
  identity_verified_at: string;
  last_tested_at: string | null;
}

function normalizeBotUrl(value: string) {
  try {
    const url = new URL(value.trim());
    if (url.protocol !== 'https:' || url.hostname.toLowerCase() !== 't.me' || url.username || url.password || url.hash) return null;
    const path = url.pathname.split('/').filter(Boolean);
    if (path.length !== 1 || !/^[A-Za-z0-9_]{5,32}$/.test(path[0] ?? '')) return null;
    const params = [...url.searchParams.entries()];
    if (params.length > 1 || params.some(([key]) => key !== 'start')) return null;
    const affiliateReference = params[0]?.[1] ?? null;
    if (affiliateReference && !/^[A-Za-z0-9_-]{1,64}$/.test(affiliateReference)) return null;
    const username = path[0]!;
    return {
      username,
      url: `https://t.me/${username}${affiliateReference ? `?start=${affiliateReference}` : ''}`,
      affiliateReference,
    };
  } catch {
    return null;
  }
}

export function TelegramChannelCampaignEditor({
  advertiser,
  settings,
  campaignType = 'channel',
  sponsoredMode = false,
  sponsorAvailableUsd = 0,
  onBack,
  onSaved,
}: {
  advertiser?: Advertiser;
  settings: PlatformSettings | null;
  campaignType?: 'channel' | 'group' | 'bot';
  sponsoredMode?: boolean;
  sponsorAvailableUsd?: number;
  onBack: () => void;
  onSaved: () => void;
}) {
  const [step, setStep] = useState(0);
  const [title, setTitle] = useState('');
  const [description, setDescription] = useState('');
  const [channel, setChannel] = useState('');
  const [botUrl, setBotUrl] = useState('');
  const [botObjective, setBotObjective] = useState<'start_bot' | 'complete_interaction' | 'advertiser_action'>('start_bot');
  const [botAction, setBotAction] = useState('');
  const [integrations, setIntegrations] = useState<BotIntegration[]>([]);
  const [integrationId, setIntegrationId] = useState('');
  const [setupChallenge, setSetupChallenge] = useState<{ value: string; expiresAt: string; endpoint: string } | null>(null);
  const [loadingIntegrations, setLoadingIntegrations] = useState(false);
  const [groupChatId, setGroupChatId] = useState('');
  const [instructions, setInstructions] = useState('');
  const [retention, setRetention] = useState(settings?.telegram_channel_default_retention_hours ?? 48);
  const [budget, setBudget] = useState('');
  const [advertiserCpc, setAdvertiserCpc] = useState('0.00500');
  const [dailyBudget, setDailyBudget] = useState('');
  const [countries, setCountries] = useState<string[]>([]);
  const [devices, setDevices] = useState<string[]>([]);
  const [endsAt, setEndsAt] = useState('');
  const [acknowledged, setAcknowledged] = useState(false);
  const [submitting, setSubmitting] = useState(false);
  const [errorMessage, setErrorMessage] = useState<string | null>(null);

  const parsedBudget = Number(budget);
  const isBotCampaign = campaignType === 'bot';
  const parsedAdvertiserCpc = Number(advertiserCpc);
  const parsedDailyBudget = dailyBudget.trim() ? Number(dailyBudget) : null;
  const quote = useMemo(() => {
    if (!settings) return null;
    if (sponsoredMode) {
      const sponsoredQuote = quoteTelegramChannelCampaign(settings, parsedBudget, countries.length > 0);
      return {
        ...sponsoredQuote,
        minimumCpcUsd: settings.telegram_channel_global_cpc_usd,
        advertiserCpcUsd: settings.telegram_channel_global_cpc_usd,
        participantRewardUsd: sponsoredQuote.userRewardUsd,
        platformChargeUsd: sponsoredQuote.baseCommissionUsd,
        targetedCostUsd: sponsoredQuote.cpcUsd,
      };
    }
    return quoteTelegramAdvertiserCampaign(
      settings,
      parsedBudget,
      countries.length > 0,
      isBotCampaign ? 'bot' : 'chat',
      parsedAdvertiserCpc,
    );
  }, [settings, sponsoredMode, parsedBudget, countries.length, isBotCampaign, parsedAdvertiserCpc]);
  const normalizedBot = isBotCampaign ? normalizeBotUrl(botUrl) : null;
  const normalizedChannel = campaignType === 'group'
    ? normalizeTelegramGroupTarget(channel)
    : (() => {
      const publicChannel = normalizePublicTelegramChannel(channel);
      return publicChannel
        ? { ...publicChannel, kind: 'public' as const, isPrivate: false as const }
        : null;
    })();
  const minBudget = settings
    ? !sponsoredMode && !isBotCampaign
      ? settings.minimum_campaign_budget_usd
      : settings.telegram_channel_min_budget_usd
    : 0;
  const maxBudget = settings?.telegram_channel_max_budget_usd ?? 0;
  const minRetention = settings?.telegram_channel_min_retention_hours ?? 1;
  const maxRetention = settings?.telegram_channel_max_retention_hours ?? 720;
  const minimumCpc = settings
    ? Math.max(0.005, isBotCampaign
      ? settings.telegram_bot_minimum_cpc_usd
      : settings.telegram_chat_minimum_cpc_usd)
    : 0.005;
  const availableBudget = sponsoredMode ? sponsorAvailableUsd : advertiser?.wallet_balance ?? 0;
  const formErrors = [
    title.trim().length < 3 || title.trim().length > 80 ? 'Campaign title must be 3–80 characters.' : null,
    description.trim().length < 10 || description.trim().length > 300 ? 'Description must be 10–300 characters.' : null,
    !(isBotCampaign ? normalizedBot : normalizedChannel) ? isBotCampaign
      ? 'Enter a supported https://t.me/botname URL, optionally with one start affiliate value.'
      : campaignType === 'group'
        ? 'Enter a public Telegram group URL or a Telegram private invite link.'
        : 'Enter a public Telegram channel username or https://t.me/channel URL.' : null,
    campaignType === 'group' && !/^-100\d{5,15}$/.test(groupChatId.trim())
      ? 'Enter the group’s numeric Telegram chat ID (it usually starts with -100).' : null,
    instructions.trim().length < 3 || instructions.trim().length > 1000 ? 'Instructions must be 3–1,000 characters.' : null,
    retention < minRetention || retention > maxRetention ? `Retention must be ${minRetention}–${maxRetention} hours.` : null,
    settings && !campaignBudgetMeetsMinimum(parsedBudget, minBudget)
      ? `⚠️ MINIMUM CAMPAIGN BUDGET NOT MET\n\nThe minimum campaign budget is $${minBudget.toFixed(2)} USD.\n\nYour entered budget: $${(Number.isFinite(parsedBudget) ? parsedBudget : 0).toFixed(2)} USD.\n\nPlease enter a campaign budget of at least $${minBudget.toFixed(2)} USD to continue.`
      : settings && parsedBudget > maxBudget
        ? `Budget cannot exceed ${formatUSD(maxBudget)}.`
        : null,
    !sponsoredMode && (!Number.isFinite(parsedAdvertiserCpc) ||
      parsedAdvertiserCpc < minimumCpc ||
      !/^\d+(?:\.\d{1,5})?$/.test(advertiserCpc.trim()))
      ? `Advertiser CPC must be at least ${formatUSDPricing(minimumCpc)} with up to five decimal places.` : null,
    !quote?.withinParticipantLimits ? 'Budget does not meet the configured participant limits.' : null,
    !sponsoredMode && parsedDailyBudget !== null &&
      (!Number.isFinite(parsedDailyBudget) || parsedDailyBudget <= 0 ||
        parsedDailyBudget > parsedBudget ||
        parsedDailyBudget < (quote?.targetedCostUsd ?? Number.POSITIVE_INFINITY) ||
        !/^\d+(?:\.\d{1,8})?$/.test(dailyBudget.trim()))
      ? 'Daily budget must cover one completion and cannot exceed the total budget. Leave it blank for no daily limit.' : null,
    sponsoredMode && parsedBudget > availableBudget
      ? 'Budget exceeds the available platform sponsor pool balance.' : null,
    endsAt && Date.parse(endsAt) <= Date.now() ? 'Campaign end date must be in the future.' : null,
  ].filter((message): message is string => Boolean(message));

  const selectedIntegration = integrations.find((item) => item.id === integrationId);
  const integrationReady = selectedIntegration?.status === 'active' && Boolean(selectedIntegration.last_tested_at);
  const steps = isBotCampaign
    ? ['Campaign type & details', 'Bot integration', 'Budget', 'Targeting', 'Review']
    : ['Campaign details', 'Reward & budget', 'Targeting', 'Review'];

  async function refreshIntegrations() {
    setLoadingIntegrations(true);
    try {
      const { data, error } = await supabase.functions.invoke('telegram-bot-campaign', {
        body: { action: 'integration_status', admin_sponsored: sponsoredMode },
      });
      if (error) throw new Error(error.message || 'Could not load integrations.');
      const result = data as { success?: boolean; integrations?: BotIntegration[]; error?: string } | null;
      if (result?.success !== true) throw new Error(result?.error || 'Could not load integrations.');
      const loaded = result.integrations ?? [];
      setIntegrations(loaded);
      if (!loaded.some((item) => item.id === integrationId && item.status === 'active')) {
        setIntegrationId(loaded.find((item) => item.status === 'active')?.id ?? '');
      }
    } catch (error) {
      const message = error instanceof Error ? error.message : 'Could not load integrations.';
      setErrorMessage(message);
      showToast('error', 'Integration status unavailable', message);
    } finally {
      setLoadingIntegrations(false);
    }
  }

  useEffect(() => {
    if (isBotCampaign) void refreshIntegrations();
  }, [isBotCampaign]);

  useEffect(() => {
    if (Number(advertiserCpc) < minimumCpc) setAdvertiserCpc(minimumCpc.toFixed(5));
  }, [minimumCpc, advertiserCpc]);

  async function createIntegrationChallenge() {
    setErrorMessage(null);
    try {
      const { data, error } = await supabase.functions.invoke('telegram-bot-campaign', {
        body: { action: 'create_integration_challenge', admin_sponsored: sponsoredMode },
      });
      if (error) throw new Error(error.message || 'Could not create setup challenge.');
      const result = data as { success?: boolean; challenge?: string; expires_at?: string; connect_endpoint?: string; error?: string } | null;
      if (result?.success !== true || !result.challenge || !result.expires_at || !result.connect_endpoint) {
        throw new Error(result?.error || 'Could not create setup challenge.');
      }
      setSetupChallenge({ value: result.challenge, expiresAt: result.expires_at, endpoint: result.connect_endpoint });
    } catch (error) {
      const message = error instanceof Error ? error.message : 'Could not create setup challenge.';
      setErrorMessage(message);
      showToast('error', 'Integration setup unavailable', message);
    }
  }

  async function copyText(value: string) {
    try {
      await navigator.clipboard.writeText(value);
      showToast('success', 'Copied', 'Value copied to clipboard.');
    } catch {
      showToast('error', 'Copy failed', 'Select and copy the value manually.');
    }
  }

  function toggle(items: string[], setItems: (value: string[]) => void, value: string) {
    setItems(items.includes(value) ? items.filter((item) => item !== value) : [...items, value]);
  }

  async function submit() {
    if (!settings || formErrors.length || !acknowledged) {
      setErrorMessage(formErrors[0] ?? (!acknowledged ? 'Confirm the verification requirements before submitting.' : 'Pricing settings are unavailable.'));
      return;
    }
    setSubmitting(true);
    setErrorMessage(null);
    try {
      const requestBody: Record<string, unknown> = {
        action: sponsoredMode ? 'admin_submit' : isBotCampaign ? 'submit' : campaignType === 'group' ? 'submit_group' : 'submit',
        campaign_type: campaignType,
        title: title.trim(),
        description: description.trim(),
        channel_url: normalizedChannel?.url,
        bot_url: normalizedBot?.url,
        objective: botObjective,
        action_description: botAction.trim(),
        integration_id: integrationId,
        affiliate_tracking_supported: selectedIntegration?.affiliate_tracking_status === 'supported',
        group_chat_id: campaignType === 'group' ? groupChatId.trim() : undefined,
        instructions: instructions.trim(),
        retention_hours: retention,
        budget_usd: parsedBudget,
        ...(sponsoredMode ? {} : {
          cpc_usd: parsedAdvertiserCpc,
          daily_budget_usd: parsedDailyBudget,
        }),
        country_targeting: countries,
        device_targeting: devices,
        expires_at: endsAt ? new Date(endsAt).toISOString() : null,
      };
      const submissionScope = `${advertiser?.id ?? 'current'}:${campaignType}`;
      if (!isBotCampaign && !sponsoredMode) {
        requestBody.submission_request_id = await getCampaignSubmissionRequestId(submissionScope, requestBody);
      }
      const { data, error } = await supabase.functions.invoke(
        isBotCampaign ? 'telegram-bot-campaign' : 'telegram-channel-campaign',
        {
          body: requestBody,
        },
      );
      if (error) throw new Error(error.message || 'Campaign submission failed.');
      const result = data && typeof data === 'object' ? data as Record<string, unknown> : {};
      if (result.success !== true) {
        if (!isBotCampaign && !sponsoredMode) clearCampaignSubmissionRequestId(submissionScope);
        const authoritativeFailure = campaignSubmissionFailureMessage(result);
        if (authoritativeFailure) throw new Error(authoritativeFailure);
        throw new Error(typeof result.error === 'string' ? result.error : 'Campaign submission failed.');
      }
      if (!isBotCampaign && !sponsoredMode) clearCampaignSubmissionRequestId(submissionScope);
      showToast(
        'success',
        result.duplicate === true ? 'Campaign already submitted' : 'Submitted for review',
        result.duplicate === true
          ? 'This campaign was already submitted. Check My Ads for its current status.'
          : sponsoredMode
          ? `The campaign will go live after an administrator verifies the ${campaignType} and approves it. The budget will be reserved from the platform sponsor pool.`
          : `The campaign will go live after an administrator verifies the ${campaignType} and approves it.`,
      );
      onSaved();
    } catch (error) {
      const message = error instanceof Error ? error.message : 'Campaign submission failed.';
      const guidance = !isBotCampaign && !sponsoredMode
        ? `${message}\n\nIf the submission status is unclear, check My Ads before retrying. Retrying unchanged details reuses the same request ID.`
        : message;
      setErrorMessage(guidance);
      showToast('error', 'Campaign not submitted', guidance);
    } finally {
      setSubmitting(false);
    }
  }

  const budgetStep = isBotCampaign ? 2 : 1;
  const targetingStep = isBotCampaign ? 3 : 2;
  const reviewStep = isBotCampaign ? 4 : 3;
  const canContinue = step === 0
    ? title.trim().length >= 3
      && description.trim().length >= 10
    && Boolean(isBotCampaign ? normalizedBot : normalizedChannel)
      && (campaignType !== 'group' || /^-?\d{5,20}$/.test(groupChatId.trim()))
      && instructions.trim().length >= 3
    && (!isBotCampaign || botObjective !== 'advertiser_action' || botAction.trim().length >= 3)
      && (isBotCampaign || (retention >= minRetention && retention <= maxRetention))
    : isBotCampaign && step === 1
    ? integrationReady && normalizedBot?.username.toLowerCase() === selectedIntegration?.bot_username.toLowerCase()
    : step === budgetStep
      ? Boolean(quote?.withinParticipantLimits) && parsedBudget >= minBudget &&
        parsedBudget <= maxBudget && parsedBudget <= availableBudget &&
        (sponsoredMode || (parsedAdvertiserCpc >= minimumCpc &&
          (parsedDailyBudget === null || (
            Number.isFinite(parsedDailyBudget) && parsedDailyBudget <= parsedBudget &&
            parsedDailyBudget >= (quote?.targetedCostUsd ?? Number.POSITIVE_INFINITY)
          ))))
      : true;

  return (
    <div className="fixed inset-0 z-[70] overflow-y-auto bg-app p-4 pb-10">
      <div className="mx-auto max-w-2xl space-y-5">
        <header className="flex items-center gap-3">
          <button onClick={onBack} aria-label="Back to advertiser campaigns" className="flex h-10 w-10 items-center justify-center rounded-full border border-white/10 bg-white/5 text-white">
            <ArrowLeft className="h-5 w-5" />
          </button>
          <div className="min-w-0 flex-1">
            <p className="text-[10px] font-bold uppercase tracking-[.18em] text-brand-success">Telegram {campaignType === 'group' ? 'Group' : campaignType === 'bot' ? 'Bot' : 'Channel'}</p>
            <h1 className="text-xl font-extrabold text-white">{sponsoredMode ? 'Create FaucetX Sponsored campaign' : 'Create member campaign'}</h1>
          </div>
          <span className="text-xs font-semibold text-muted">{step + 1} / {steps.length}</span>
        </header>

        <div className="flex gap-1" aria-label="Campaign creation steps">
          {steps.map((label, index) => (
            <div key={label} className={`h-1.5 flex-1 rounded-full ${index <= step ? 'bg-brand-success' : 'bg-white/10'}`} />
          ))}
        </div>
        <p className="text-sm font-bold text-white">{steps[step]}</p>

        {step === 0 && (
          <section className="space-y-4 rounded-2xl border border-white/10 bg-card p-4">
            <label className="block space-y-1.5 text-xs font-semibold text-muted">
              Campaign title
              <input value={title} onChange={(event) => setTitle(event.target.value)} maxLength={80} className={inputClass} placeholder="Join our official channel" />
            </label>
            <label className="block space-y-1.5 text-xs font-semibold text-muted">
              Description
              <textarea value={description} onChange={(event) => setDescription(event.target.value)} maxLength={300} rows={3} className={inputClass} placeholder="Tell people what your channel covers." />
            </label>
            <label className="block space-y-1.5 text-xs font-semibold text-muted">
              {isBotCampaign ? 'Advertiser Telegram bot or affiliate link' : campaignType === 'group' ? 'Telegram group URL or invite link' : 'Public Telegram channel'}
              <input
                value={isBotCampaign ? botUrl : channel}
                onChange={(event) => isBotCampaign ? setBotUrl(event.target.value) : setChannel(event.target.value)}
                className={inputClass}
                placeholder={isBotCampaign ? 'https://t.me/YourBot or https://t.me/YourBot?start=affiliate' : campaignType === 'group' ? 'https://t.me/groupname or https://t.me/+invitehash' : '@yourchannel or https://t.me/yourchannel'}
              />
              <span className="block text-[11px] font-normal text-muted">
                {isBotCampaign
                  ? 'Only one optional start affiliate value is supported. It is stored server-side and passed to your bot integration after the FaucetX start token is exchanged.'
                  : campaignType === 'group'
                  ? 'Public group: https://t.me/groupname · Private group: https://t.me/+invitehash. Only Telegram links are accepted.'
                  : 'Private invite links and non-Telegram destinations are not supported.'}
              </span>
            </label>
            {isBotCampaign && (
              <>
                <label className="block space-y-1.5 text-xs font-semibold text-muted">
                  Required user interaction
                  <select value={botObjective} onChange={(event) => setBotObjective(event.target.value as typeof botObjective)} className={inputClass}>
                    <option value="start_bot">Start Bot</option>
                    <option value="complete_interaction">Complete Bot Interaction</option>
                    <option value="advertiser_action">Complete Advertiser-Defined Action</option>
                  </select>
                </label>
                {botObjective === 'advertiser_action' && (
                  <label className="block space-y-1.5 text-xs font-semibold text-muted">
                    Describe the required action
                    <textarea value={botAction} onChange={(event) => setBotAction(event.target.value)} maxLength={500} rows={3} className={inputClass} placeholder="Describe an action your bot integration can confirm." />
                  </label>
                )}
              </>
            )}
            {campaignType === 'group' && (
              <>
                <label className="block space-y-1.5 text-xs font-semibold text-muted">
                  Telegram group chat ID
                  <input value={groupChatId} onChange={(event) => setGroupChatId(event.target.value)} inputMode="numeric" className={inputClass} placeholder="-1001234567890" />
                  <span className="block text-[11px] font-normal text-muted">The Bot API cannot resolve a private invite link to a chat. Enter the numeric group ID so we can verify the group and bot access.</span>
                </label>
                {normalizedChannel?.kind === 'private' && (
                  <p className="rounded-xl border border-amber-400/20 bg-amber-400/5 p-3 text-xs leading-5 text-muted">
                    Telegram does not provide an API to validate an invite link without using it. We validate its format and verify bot access to the supplied group; confirm the invite is active before submitting.
                  </p>
                )}
              </>
            )}
            <label className="block space-y-1.5 text-xs font-semibold text-muted">
              Task instructions
              <textarea value={instructions} onChange={(event) => setInstructions(event.target.value)} maxLength={1000} rows={4} className={inputClass} placeholder="1. Open the channel. 2. Join and remain a member until the retention period is over." />
            </label>
            {!isBotCampaign && (
              <label className="block space-y-1.5 text-xs font-semibold text-muted">
                Subscriber retention (hours)
                <input type="number" min={minRetention} max={maxRetention} step={1} value={retention} onChange={(event) => setRetention(Number(event.target.value))} className={inputClass} />
                <span className="block text-[11px] font-normal text-muted">Default: {settings?.telegram_channel_default_retention_hours ?? 48} hours. Allowed: {minRetention}–{maxRetention} hours.</span>
              </label>
            )}
            <label className="block space-y-1.5 text-xs font-semibold text-muted">
              End date (optional)
              <input type="datetime-local" value={endsAt} onChange={(event) => setEndsAt(event.target.value)} className={inputClass} />
            </label>
            {!isBotCampaign && <div className="rounded-xl border border-brand-success/20 bg-brand-success/5 p-3 text-xs leading-5 text-muted">
              <p className="font-bold text-white">Verification bot requirement</p>
              <p className="mt-1">Before submission, add the FaucetX verification bot to this {campaignType} as an administrator. The server verifies its access before review and again at approval.</p>
            </div>}
          </section>
        )}

        {isBotCampaign && step === 1 && (
          <section className="space-y-4 rounded-2xl border border-white/10 bg-card p-4">
            <div className="flex items-center justify-between gap-3">
              <div>
                <p className="text-sm font-bold text-white">Advertiser bot integration</p>
                <p className="mt-1 text-xs leading-5 text-muted">FaucetX cannot inspect another bot’s messages. Your bot server must implement the documented exchange and signed callback protocol.</p>
              </div>
              <button type="button" onClick={() => void refreshIntegrations()} disabled={loadingIntegrations} aria-label="Refresh integration status" className="rounded-lg border border-white/10 p-2 text-muted disabled:opacity-50">
                <RefreshCw className={`h-4 w-4 ${loadingIntegrations ? 'animate-spin' : ''}`} />
              </button>
            </div>
            {integrations.length > 0 && (
              <label className="block space-y-1.5 text-xs font-semibold text-muted">
                Connected advertiser bot
                <select value={integrationId} onChange={(event) => setIntegrationId(event.target.value)} className={inputClass}>
                  <option value="">Select a verified bot</option>
                  {integrations.map((integration) => (
                    <option key={integration.id} value={integration.id}>
                      @{integration.bot_username} — {integration.status}{integration.last_tested_at ? ', tested' : ', test required'}
                    </option>
                  ))}
                </select>
              </label>
            )}
            {selectedIntegration && (
              <p className={`rounded-xl border p-3 text-xs ${integrationReady ? 'border-brand-success/25 bg-brand-success/5 text-white' : 'border-amber-400/20 bg-amber-400/5 text-muted'}`}>
                @{selectedIntegration.bot_username}: identity {selectedIntegration.status}. {selectedIntegration.last_tested_at ? `Integration tested ${new Date(selectedIntegration.last_tested_at).toLocaleString()}.` : 'Run the authenticated integration test from your bot server, then refresh this status.'}
              </p>
            )}
            <button type="button" onClick={() => void createIntegrationChallenge()} className="w-full rounded-xl border border-brand-success/25 bg-brand-success/10 py-3 text-sm font-bold text-white">
              Create one-time integration setup challenge
            </button>
            {setupChallenge && (
              <div className="space-y-2 rounded-xl border border-white/10 bg-white/[0.03] p-3 text-xs text-muted">
                <p>Give this one-time challenge to your bot developer. The bot token and integration secret must be sent from your own backend, never entered in FaucetX.</p>
                <p className="break-all font-mono text-white">{setupChallenge.value}</p>
                <button type="button" onClick={() => void copyText(setupChallenge.value)} className="inline-flex items-center gap-1 rounded-lg border border-white/10 px-3 py-2 text-white"><Copy className="h-3.5 w-3.5" /> Copy challenge</button>
                <p>Expires {new Date(setupChallenge.expiresAt).toLocaleString()}. Callback endpoint: <span className="break-all font-mono">{setupChallenge.endpoint}</span></p>
                <p>Integration protocol: <a className="underline" href="/docs/telegram-bot-campaign-integration.md" target="_blank" rel="noreferrer">developer setup and callback instructions</a>.</p>
              </div>
            )}
            {normalizedBot?.affiliateReference && (
              <p className="rounded-xl border border-amber-400/20 bg-amber-400/5 p-3 text-xs leading-5 text-muted">
                Affiliate attribution is not replaced or truncated. Your integration must apply the original start reference returned by FaucetX; select an integration configured for affiliate support.
              </p>
            )}
          </section>
        )}

        {step === (isBotCampaign ? 2 : 1) && (
          <section className="space-y-4 rounded-2xl border border-white/10 bg-card p-4">
            <label className="block space-y-1.5 text-xs font-semibold text-muted">
              Campaign budget (USD)
              <input type="number" min={minBudget} max={maxBudget} step="0.00001" value={budget} onChange={(event) => setBudget(event.target.value)} className={inputClass} placeholder={minBudget.toString()} />
              <span className="block text-[11px] font-normal text-muted">
                Available {sponsoredMode ? 'platform sponsor pool' : 'advertiser balance'}: {formatUSD(availableBudget)} · range {formatUSD(minBudget)}–{formatUSD(maxBudget)}
              </span>
            </label>
            {!sponsoredMode && (
              <>
                <label className="block space-y-1.5 text-xs font-semibold text-muted">
                  Advertiser CPC per verified completion (USD)
                  <input
                    type="number"
                    min={minimumCpc}
                    step="0.00001"
                    value={advertiserCpc}
                    onChange={(event) => setAdvertiserCpc(event.target.value)}
                    className={inputClass}
                  />
                  <span className="block text-[11px] font-normal text-muted">
                    Minimum {formatUSDPricing(minimumCpc)} · platform charge {formatUSDPricing(quote?.platformChargeUsd ?? 0)} · participant reward equals CPC minus platform charge.
                  </span>
                </label>
                <label className="block space-y-1.5 text-xs font-semibold text-muted">
                  Daily spending limit (USD, optional)
                  <input
                    type="number"
                    min={quote?.targetedCostUsd ?? 0}
                    max={parsedBudget}
                    step="0.00000001"
                    value={dailyBudget}
                    onChange={(event) => setDailyBudget(event.target.value)}
                    className={inputClass}
                    placeholder="No daily limit"
                  />
                  <span className="block text-[11px] font-normal text-muted">
                    Leave blank for no daily limit. A limit must cover at least one completion and resets at 00:00 UTC.
                  </span>
                </label>
              </>
            )}
            {quote && (
              <div className="space-y-2 rounded-xl border border-white/10 bg-white/[0.03] p-4 text-sm">
                <PricingLine label="Participant reward / completion" value={`${formatUSDPricing(quote.participantRewardUsd)} · ${quote.rewardFcx.toLocaleString()} FCX`} />
                <PricingLine label="Platform charge / completion" value={formatUSDPricing(quote.platformChargeUsd)} />
                {quote.geographySurchargeUsd > 0 && <PricingLine label="Geography surcharge" value={formatUSDPricing(quote.geographySurchargeUsd)} />}
                <PricingLine label={sponsoredMode ? 'FaucetX sponsored CPC' : 'Advertiser CPC'} value={formatUSDPricing(quote.advertiserCpcUsd)} strong />
                <PricingLine label="Targeted campaign cost" value={formatUSDPricing(quote.targetedCostUsd)} />
                <PricingLine label="Maximum participants" value={quote.maxParticipants.toLocaleString()} />
                <PricingLine label="Allocated at maximum delivery" value={formatUSD(quote.totalParticipantCostUsd)} />
                <PricingLine label="Budget held for the campaign" value={formatUSD(parsedBudget)} />
                {!sponsoredMode && <PricingLine label="Daily limit" value={parsedDailyBudget === null ? 'No daily limit' : `${formatUSD(parsedDailyBudget)} · resets 00:00 UTC`} />}
                <p className="pt-1 text-[11px] leading-5 text-muted">
                  {sponsoredMode
                    ? 'The full budget is reserved from the platform sponsor pool on approval. User rewards, FaucetX commission, and unused-fund releases are recorded against that pool.'
                    : 'The full budget is reserved on approval. Unspent funds are returned when the campaign completes, expires, or is cancelled. There is no separate checkout fee.'}
                </p>
              </div>
            )}
          </section>
        )}

        {step === (isBotCampaign ? 3 : 2) && (
          <section className="space-y-5 rounded-2xl border border-white/10 bg-card p-4">
            <div>
              <p className="text-sm font-bold text-white">Audience geography</p>
              <p className="mt-1 text-xs text-muted">{sponsoredMode ? 'Worldwide uses the configured sponsored CPC.' : 'Worldwide uses your selected CPC.'} Selecting any countries adds one geography surcharge per verified subscriber, not per country.</p>
            </div>
            <div className="flex flex-wrap gap-2">
              {COUNTRIES.map(([code, name]) => (
                <button key={code} type="button" onClick={() => toggle(countries, setCountries, code)} className={`rounded-full border px-3 py-1.5 text-xs font-semibold ${countries.includes(code) ? 'border-brand-success/40 bg-brand-success/15 text-white' : 'border-white/10 bg-white/5 text-muted'}`}>
                  {name}
                </button>
              ))}
            </div>
            <p className="text-xs text-muted">{countries.length ? `Targeting ${countries.length} selected ${countries.length === 1 ? 'country' : 'countries'}` : 'Worldwide — no geography surcharge'}</p>
            <div>
              <p className="text-sm font-bold text-white">Supported devices</p>
              <p className="mt-1 text-xs text-muted">Optional device targeting. No device surcharge applies.</p>
            </div>
            <div className="grid grid-cols-3 gap-2">
              {DEVICES.map(({ key, label, icon: Icon }) => (
                <button key={key} type="button" onClick={() => toggle(devices, setDevices, key)} className={`flex items-center justify-center gap-2 rounded-xl border px-2 py-3 text-xs font-semibold ${devices.includes(key) ? 'border-brand-success/40 bg-brand-success/15 text-white' : 'border-white/10 bg-white/5 text-muted'}`}>
                  <Icon className="h-4 w-4" />{label}
                </button>
              ))}
            </div>
          </section>
        )}

        {step === (isBotCampaign ? 4 : 3) && (
          <section className="space-y-4 rounded-2xl border border-white/10 bg-card p-4">
            <ReviewLine label="Campaign" value={title.trim()} />
            <ReviewLine label={isBotCampaign ? 'Advertiser bot link' : campaignType === 'group' ? 'Group / invite link' : 'Channel'} value={isBotCampaign ? normalizedBot?.url ?? 'Invalid destination' : normalizedChannel?.url ?? 'Invalid destination'} />
            {isBotCampaign && (
              <>
                <ReviewLine label="Bot username" value={`@${normalizedBot?.username ?? ''}`} />
                <ReviewLine label="Required interaction" value={botObjective.replaceAll('_', ' ')} />
                {botObjective === 'advertiser_action' && <ReviewLine label="Advertiser action" value={botAction.trim()} />}
                <ReviewLine label="Integration status" value={integrationReady ? `@${selectedIntegration?.bot_username} · verified and tested` : 'Not ready'} />
                <ReviewLine label="Verification" value="Unique 10-minute code plus authenticated server callback; both are required." />
                <ReviewLine label="Affiliate attribution" value={normalizedBot?.affiliateReference ? 'Original reference is passed to the verified bot integration.' : 'No affiliate start reference'} />
              </>
            )}
            {campaignType === 'group' && <ReviewLine label="Group chat ID" value={groupChatId.trim()} />}
            <ReviewLine label="Description" value={description.trim()} />
            <ReviewLine label="Instructions" value={instructions.trim()} />
            <ReviewLine label="Audience" value={countries.length ? countries.join(', ') : 'Worldwide'} />
            <ReviewLine label="Devices" value={devices.length ? devices.join(', ') : 'All supported devices'} />
            {!isBotCampaign && <ReviewLine label="Retention period" value={`${retention} hours`} />}
            <ReviewLine label="Participant reward per completion" value={`${formatUSDPricing(quote?.participantRewardUsd ?? 0)} · ${quote?.rewardFcx.toLocaleString() ?? '0'} FCX`} />
            <ReviewLine label="Platform charge per completion" value={formatUSDPricing(quote?.platformChargeUsd ?? 0)} />
            <ReviewLine label="Geography surcharge" value={formatUSDPricing(quote?.geographySurchargeUsd ?? 0)} />
            <ReviewLine label={sponsoredMode ? 'FaucetX Sponsored CPC' : 'Advertiser CPC'} value={formatUSDPricing(quote?.advertiserCpcUsd ?? 0)} />
            <ReviewLine label="Targeted campaign cost" value={formatUSDPricing(quote?.targetedCostUsd ?? 0)} />
            {!sponsoredMode && <ReviewLine label="Daily spending limit" value={parsedDailyBudget === null ? 'No daily limit' : `${formatUSD(parsedDailyBudget)} · resets at 00:00 UTC`} />}
            <ReviewLine label="Maximum participants" value={quote?.maxParticipants.toLocaleString() ?? '0'} />
            <ReviewLine label={sponsoredMode ? 'Platform pool reservation' : 'Total budget reserved'} value={formatUSD(parsedBudget)} />
            {endsAt && <ReviewLine label="Campaign ends" value={new Date(endsAt).toLocaleString()} />}
            <label className="flex items-start gap-3 rounded-xl border border-brand-success/25 bg-brand-success/5 p-3 text-xs leading-5 text-muted">
              <input type="checkbox" checked={acknowledged} onChange={(event) => setAcknowledged(event.target.checked)} className="mt-0.5 accent-emerald-500" />
              <span>{isBotCampaign
                ? 'I confirm my bot integration will apply any original affiliate reference and send a signed callback only after the specified interaction has occurred. FaucetX validates my authenticated assertion; it cannot independently inspect my bot’s private messages or verify arbitrary business outcomes.'
                : `I confirm the campaign details and understand the FaucetX verification bot must remain an administrator of my ${campaignType} for membership and retention checks. Rewards are paid only after the retention period and a server-side membership recheck. For groups, existing members are checked at task start; Telegram cannot reveal whether a currently non-member belonged in the past. Private invite links are format-checked but Telegram does not let the bot confirm link validity, so I confirm the link belongs to this group and is active.`}</span>
            </label>
            {formErrors.length > 0 && <p role="alert" className="text-xs text-red-300">{formErrors[0]}</p>}
            {errorMessage && <p role="alert" className="text-xs text-red-300">{errorMessage}</p>}
          </section>
        )}

        <div className="flex gap-3">
          {step > 0 && (
            <button type="button" onClick={() => { setErrorMessage(null); setStep((current) => current - 1); }} className="flex-1 rounded-xl border border-white/10 bg-white/5 py-3 font-bold text-white">
              <ChevronLeft className="mr-1 inline h-4 w-4" />Back
            </button>
          )}
          {step < (isBotCampaign ? 4 : 3) ? (
            <button type="button" disabled={!canContinue} onClick={() => { setErrorMessage(null); setStep((current) => current + 1); }} className="flex-1 rounded-xl bg-brand-success/20 py-3 font-bold text-white disabled:opacity-40">
              Continue<ChevronRight className="ml-1 inline h-4 w-4" />
            </button>
          ) : (
            <button type="button" disabled={submitting || !acknowledged || formErrors.length > 0} onClick={() => void submit()} className="flex-1 rounded-xl bg-brand-success/20 py-3 font-bold text-white disabled:opacity-40">
              <Check className="mr-1 inline h-4 w-4" />{submitting ? 'Submitting…' : 'Confirm & submit for review'}
            </button>
          )}
        </div>
        {step === (isBotCampaign ? 4 : 3) && !errorMessage && settings && !formErrors.length && <p className="text-center text-[11px] text-muted">{isBotCampaign ? 'Submission checks the active advertiser integration. The campaign remains pending administrator approval.' : 'Submission checks live bot administrator access. The campaign remains pending review until an administrator approves it.'}</p>}
      </div>
    </div>
  );
}

function PricingLine({ label, value, strong = false }: { label: string; value: string; strong?: boolean }) {
  return <div className={`flex items-center justify-between gap-3 ${strong ? 'border-t border-white/10 pt-2 font-bold text-white' : 'text-muted'}`}><span>{label}</span><span className="text-right">{value}</span></div>;
}

function ReviewLine({ label, value }: { label: string; value: string }) {
  return <div className="grid grid-cols-[minmax(110px,0.7fr)_minmax(0,1.3fr)] gap-3 border-b border-white/[0.06] pb-2 text-xs">
    <span className="text-muted">{label}</span><span className="break-words text-right font-semibold text-white">{value}</span>
  </div>;
}
