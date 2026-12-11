import { useEffect, useMemo, useState } from 'react';
import { ArrowLeft, CalendarDays, CheckCircle2, ExternalLink, Eye, Image as ImageIcon, LoaderCircle, ShieldCheck } from 'lucide-react';
import type { ReactNode } from 'react';
import { FCXAmount } from '../components/FCXAmount';
import { showToast } from '../components/ui/Toast';
import { formatFCX, formatUSD } from '../lib/format';
import { haptic, hapticNotify } from '../lib/telegram';
import { estimatePostAdViews, parsePostAdUrl } from '../lib/postAds';
import { supabase } from '../lib/supabase';
import type { Advertiser, PlatformSettings } from '../lib/types';

type Props = {
  advertiser: Advertiser;
  settings: PlatformSettings | null;
  onBack: () => void;
  onSaved: () => void;
};

type CampaignResult = {
  success: boolean;
  error?: string;
  error_code?: string;
  minimum_budget_usd?: number;
  available_advertising_balance_usd?: number;
  shortfall_usd?: number;
  max_views?: number;
};

function isRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

export function PostAdCampaignEditor({ advertiser, settings, onBack, onSaved }: Props) {
  const [title, setTitle] = useState('');
  const [description, setDescription] = useState('');
  const [postUrl, setPostUrl] = useState('');
  const [imageUrl, setImageUrl] = useState('');
  const [reward, setReward] = useState('');
  const [budget, setBudget] = useState('');
  const [durationDays, setDurationDays] = useState('7');
  const [minimumBudget, setMinimumBudget] = useState(Number(settings?.minimum_campaign_budget_usd) || 0);
  const [usdPerFcx, setUsdPerFcx] = useState(Number(settings?.exchange_rate_fcx_usd) || 0);
  const [loadingSettings, setLoadingSettings] = useState(true);
  const [submitting, setSubmitting] = useState(false);

  useEffect(() => {
    let active = true;
    async function loadSettings() {
      const { data, error } = await supabase
        .from('platform_settings')
        .select('minimum_campaign_budget_usd,exchange_rate_fcx_usd')
        .limit(1)
        .maybeSingle();
      if (!active) return;
      if (error || !data) {
        console.error('Unable to load Post Ad budget settings', error);
        showToast('error', 'Campaign settings unavailable', 'The current minimum budget and exchange rate could not be loaded.');
      } else {
        const min = Number(data.minimum_campaign_budget_usd);
        const rate = Number(data.exchange_rate_fcx_usd);
        setMinimumBudget(Number.isFinite(min) ? min : 0);
        setUsdPerFcx(Number.isFinite(rate) ? rate : 0);
      }
      setLoadingSettings(false);
    }
    void loadSettings();
    return () => { active = false; };
  }, []);

  const rewardFcx = Number(reward);
  const budgetUsd = Number(budget);
  const duration = Number(durationDays);
  const estimate = useMemo(
    () => estimatePostAdViews(budgetUsd, rewardFcx, usdPerFcx),
    [budgetUsd, rewardFcx, usdPerFcx],
  );
  const normalizedPostUrl = parsePostAdUrl(postUrl);
  const normalizedImageUrl = imageUrl.trim() ? parsePostAdUrl(imageUrl) : null;
  const shortfall = Math.max(0, budgetUsd - Number(advertiser.wallet_balance));
  const expectedEnd = Number.isInteger(duration) && duration > 0
    ? new Date(Date.now() + duration * 24 * 60 * 60 * 1000)
    : null;
  const settingsReady = !loadingSettings && minimumBudget > 0 && usdPerFcx > 0;
  const valid = title.trim().length >= 3
    && description.trim().length >= 10
    && Boolean(normalizedPostUrl)
    && (!imageUrl.trim() || Boolean(normalizedImageUrl))
    && Number.isFinite(rewardFcx) && rewardFcx > 0
    && rewardFcx === Number(rewardFcx.toFixed(4))
    && Number.isFinite(budgetUsd) && budgetUsd >= minimumBudget
    && budgetUsd === Number(budgetUsd.toFixed(4))
    && Number.isInteger(duration) && duration >= 1 && duration <= 90
    && estimate.maxViews > 0;

  async function submit() {
    if (!settingsReady) {
      showToast('error', 'Campaign settings unavailable', 'Refresh the page and try again.');
      return;
    }
    if (!valid) {
      showToast('error', 'Check the campaign details', budgetUsd > 0 && budgetUsd < minimumBudget
        ? `The minimum campaign budget is ${formatUSD(minimumBudget)}.`
        : 'Enter a valid title, description, HTTPS post URL, reward, budget, and duration.');
      return;
    }
    if (budgetUsd > Number(advertiser.wallet_balance)) {
      const available = Number(advertiser.wallet_balance);
      const missing = budgetUsd - available;
      showToast(
        'error',
        'Insufficient advertising balance',
        `Your campaign requires ${formatUSD(budgetUsd)}, but your available advertising balance is ${formatUSD(available)}. Please add ${formatUSD(missing)} to continue.`,
      );
      return;
    }

    setSubmitting(true);
    haptic('medium');
    try {
      const { data, error } = await supabase.rpc('create_post_ad_campaign', {
        p_title: title.trim(),
        p_description: description.trim(),
        p_original_post_url: normalizedPostUrl,
        p_post_image_url: normalizedImageUrl,
        p_reward_fcx: rewardFcx,
        p_budget_usd: budgetUsd,
        p_duration_days: duration,
      });
      if (error) throw error;
      if (!isRecord(data) || typeof data.success !== 'boolean') {
        throw new Error('The Post Ad service returned an invalid response.');
      }
      if (data.success !== true) {
        if (data.error_code === 'minimum_campaign_budget_not_met') {
          const currentMinimum = Number(data.minimum_budget_usd);
          throw new Error(`The minimum campaign budget is ${formatUSD(Number.isFinite(currentMinimum) && currentMinimum > 0 ? currentMinimum : minimumBudget)}.`);
        }
        if (data.error_code === 'insufficient_advertising_balance') {
          const available = Number(data.available_advertising_balance_usd ?? advertiser.wallet_balance);
          const missing = Number(data.shortfall_usd ?? Math.max(0, budgetUsd - available));
          throw new Error(`Insufficient advertising balance. Your campaign requires ${formatUSD(budgetUsd)}, but your available advertising balance is ${formatUSD(available)}. Please add ${formatUSD(missing)} to continue.`);
        }
        throw new Error(typeof data.error === 'string' ? data.error : 'The campaign could not be submitted.');
      }
      hapticNotify('success');
      showToast('success', 'Post Ad submitted', 'Your campaign is funded and pending admin approval. It will appear in View Post after approval.');
      onSaved();
    } catch (error) {
      hapticNotify('error');
      showToast('error', 'Submission failed', error instanceof Error ? error.message : 'The campaign could not be submitted.');
    } finally {
      setSubmitting(false);
    }
  }

  return (
    <main className="min-h-[100dvh] bg-ink px-4 pb-8 pt-5 text-white sm:px-6">
      <div className="mx-auto max-w-2xl space-y-5">
        <header className="flex items-center gap-3">
          <button type="button" onClick={onBack} aria-label="Back to Ads" className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl border border-cardLine bg-card text-white">
            <ArrowLeft className="h-4 w-4" />
          </button>
          <div>
            <p className="text-[10px] font-bold uppercase tracking-[0.2em] text-muted">Campaign builder</p>
            <h1 className="text-2xl font-extrabold tracking-tight">New Post Ad</h1>
          </div>
        </header>

        <section className="rounded-2xl border border-cardLine bg-card p-4 sm:p-5">
          <p className="text-sm leading-6 text-muted">Promote a public post and reward users for a verified view. Funds are reserved from your existing advertising balance; campaigns go live only after admin approval.</p>
        </section>

        <section className="space-y-4 rounded-2xl border border-cardLine bg-card p-4 sm:p-5">
          <Field label="Ad Title">
            <input value={title} onChange={(event) => setTitle(event.target.value)} maxLength={100} placeholder="A clear campaign title" className="input-field" />
          </Field>
          <Field label="Post Description">
            <textarea value={description} onChange={(event) => setDescription(event.target.value)} maxLength={2000} rows={4} placeholder="Describe the post and what users will see" className="input-field resize-y" />
          </Field>
          <Field label="Original Post URL">
            <div className="relative">
              <ExternalLink className="pointer-events-none absolute left-3 top-3.5 h-4 w-4 text-muted" />
              <input value={postUrl} onChange={(event) => setPostUrl(event.target.value)} inputMode="url" type="url" placeholder="https://example.com/post" className="input-field pl-10" />
            </div>
            {postUrl.trim() && !normalizedPostUrl && <p className="mt-1 text-xs text-red-300">Enter a public HTTPS URL with a valid host.</p>}
          </Field>
          <Field label="Post Image (optional)">
            <div className="relative">
              <ImageIcon className="pointer-events-none absolute left-3 top-3.5 h-4 w-4 text-muted" />
              <input value={imageUrl} onChange={(event) => setImageUrl(event.target.value)} inputMode="url" type="url" placeholder="https://example.com/image.jpg" className="input-field pl-10" />
            </div>
            {imageUrl.trim() && !normalizedImageUrl && <p className="mt-1 text-xs text-red-300">Image must use a valid HTTPS URL.</p>}
          </Field>
          <div className="grid gap-4 sm:grid-cols-2">
            <Field label="Reward per Completed View (FCX)">
              <input value={reward} onChange={(event) => setReward(event.target.value)} inputMode="decimal" type="number" min="0.0001" step="0.0001" placeholder="25" className="input-field" />
            </Field>
            <Field label="Total Advertising Budget (USD)">
              <input value={budget} onChange={(event) => setBudget(event.target.value)} inputMode="decimal" type="number" min={minimumBudget || undefined} step="0.0001" placeholder={minimumBudget > 0 ? minimumBudget.toFixed(2) : '10.00'} className="input-field" />
            </Field>
          </div>
          {minimumBudget > 0 && (
            <p className="text-xs text-muted">Minimum campaign budget: <span className="font-semibold text-white">{formatUSD(minimumBudget)}</span></p>
          )}
          {budgetUsd > 0 && budgetUsd < minimumBudget && minimumBudget > 0 && (
            <p role="alert" className="rounded-xl border border-red-300/20 bg-red-400/5 p-3 text-sm text-red-200">Your budget is below the current minimum of {formatUSD(minimumBudget)}.</p>
          )}
          {shortfall > 0 && budgetUsd > 0 && (
            <p role="alert" className="rounded-xl border border-amber-300/20 bg-amber-400/5 p-3 text-sm text-amber-100">
              Insufficient advertising balance. Your campaign requires {formatUSD(budgetUsd)}, but your available advertising balance is {formatUSD(advertiser.wallet_balance)}. Please add {formatUSD(shortfall)} to continue.
            </p>
          )}
          <Field label="Campaign Duration">
            <select value={durationDays} onChange={(event) => setDurationDays(event.target.value)} className="input-field">
              {[1, 3, 7, 14, 30, 60, 90].map((days) => <option key={days} value={days}>{days} {days === 1 ? 'day' : 'days'}</option>)}
            </select>
          </Field>
        </section>

        <section className="space-y-4 rounded-2xl border border-violetLine/20 bg-card p-4 sm:p-5">
          <div className="flex items-center gap-2"><Eye className="h-4 w-4 text-brand-violet" /><h2 className="font-bold text-white">Live campaign summary</h2></div>
          <div className="grid grid-cols-2 gap-3">
            <Summary label="Maximum payable views" value={estimate.maxViews > 0 ? estimate.maxViews.toLocaleString() : '—'} />
            <Summary label="Estimated total reward cost" value={estimate.rewardCostFcx > 0 ? `${formatFCX(estimate.rewardCostFcx)} FCX` : '—'} />
            <Summary label="Estimated budget used" value={estimate.estimatedCostUsd > 0 ? formatUSD(estimate.estimatedCostUsd) : '—'} />
            <Summary label="Campaign duration" value={`${durationDays} days`} />
          </div>
          {expectedEnd && <p className="flex items-center gap-2 text-xs text-muted"><CalendarDays className="h-4 w-4 text-brand-cyan" /> Expected end after approval: {expectedEnd.toLocaleString()}</p>}
          {estimate.maxViews === 0 && rewardFcx > 0 && budgetUsd > 0 && usdPerFcx > 0 && (
            <p role="alert" className="text-xs text-amber-200">The budget must cover at least one completed view at this reward rate.</p>
          )}
          <p className="flex items-start gap-2 text-xs leading-5 text-muted"><ShieldCheck className="mt-0.5 h-4 w-4 shrink-0 text-brand-success" />Reward eligibility is confirmed server-side. Submitted campaigns remain hidden from users until an administrator approves them.</p>
        </section>

        <button type="button" onClick={() => void submit()} disabled={!settingsReady || !valid || shortfall > 0 || submitting} className="flex min-h-12 w-full items-center justify-center gap-2 rounded-xl bg-btn px-4 text-sm font-bold text-white disabled:cursor-not-allowed disabled:opacity-40">
          {submitting || loadingSettings ? <LoaderCircle className="h-4 w-4 animate-spin" /> : <CheckCircle2 className="h-4 w-4" />}
          {submitting ? 'Submitting…' : loadingSettings ? 'Loading campaign settings…' : 'Submit for Approval'}
        </button>
      </div>
    </main>
  );
}

function Field({ label, children }: { label: string; children: ReactNode }) {
  return <label className="block space-y-2"><span className="text-xs font-bold uppercase tracking-wider text-muted">{label}</span>{children}</label>;
}

function Summary({ label, value }: { label: string; value: string }) {
  return <div className="rounded-xl border border-white/5 bg-ink/60 p-3"><p className="text-[11px] text-muted">{label}</p><p className="mt-1 text-sm font-bold text-white">{value}</p></div>;
}
