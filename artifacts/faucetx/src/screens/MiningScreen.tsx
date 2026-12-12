import { useEffect, useState, useCallback } from 'react';
import { ArrowLeft, CheckCircle2, Clock3, Cpu, Flame, Gift, Pickaxe, ShieldCheck, Zap } from 'lucide-react';
import { useAuth } from '../lib/auth';
import { supabase } from '../lib/supabase';
import { formatFCX, formatTimeRemaining } from '../lib/format';
import { haptic, hapticNotify } from '../lib/telegram';
import { openMonetagDirectLink } from '../lib/monetag';
import {
  showAdsgramAd,
  showMonetagAd,
  waitForMonetagReady,
  configureAds,
  createAdEventId,
  type AdProvider,
} from '../lib/ads';
import { showToast } from '../components/ui/Toast';
import { FCXCoin } from '../components/FCXCoin';
import { FCXAmount } from '../components/FCXAmount';
import type { AppView, MiningSession, AdView, PlatformSettings } from '../lib/types';

const DAILY_BOOST_LIMIT = 6;
const BOOST_COOLDOWN_MS = 5 * 60 * 1000;
const DAILY_MINING_BOOST_RETURN_KEY = 'daily-mission-mining-boost-return';
const MINING_BOOST_SERVER_VERIFICATION_READY = false;
const statIconTints = {
  violet: 'bg-brand-violet/15 text-brand-violet',
  blue: 'bg-brand-blue/15 text-brand-blue',
  cyan: 'bg-brand-cyan/15 text-brand-cyan',
} as const;

function formatCooldown(milliseconds: number): string {
  const seconds = Math.ceil(milliseconds / 1000);
  return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, '0')}`;
}

export function MiningScreen({ onNavigate }: { onNavigate: (v: AppView) => void }) {
  const { profile, settings, refreshProfile } = useAuth();
  const [launchedFromDailyMission] = useState(() => {
    if (typeof window === 'undefined') return false;
    try {
      const launched =
        window.sessionStorage.getItem(DAILY_MINING_BOOST_RETURN_KEY) === '1';
      if (launched) window.sessionStorage.removeItem(DAILY_MINING_BOOST_RETURN_KEY);
      return launched;
    } catch {
      return false;
    }
  });
  const [session, setSession] = useState<MiningSession | null>(null);
  const [adViews, setAdViews] = useState<AdView[]>([]);
  const [loading, setLoading] = useState(true);
  const [starting, setStarting] = useState(false);
  const [claiming, setClaiming] = useState(false);
  const [watchingAd, setWatchingAd] = useState(false);
  const [adStep, setAdStep] = useState<'idle' | 'adsgram' | 'monetag' | 'done'>('idle');
  const [dailyBoosts, setDailyBoosts] = useState<{ count: number; lastSuccessAt: string | null } | null>(null);
  const [dailyBoostError, setDailyBoostError] = useState(false);
  const [boostSuccess, setBoostSuccess] = useState(false);
  const [, setTick] = useState(0);

  const loadDailyBoosts = useCallback(async () => {
    if (!profile) return;
    const now = new Date();
    const utcMidnight = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate()));
    try {
      const [dailyResult, cooldownResult] = await Promise.all([
        supabase
          .from('ad_views')
          .select('id', { count: 'exact', head: true })
          .eq('user_id', profile.id)
          .eq('rewarded', true)
          .gte('verified_at', utcMidnight.toISOString()),
        supabase
          .from('ad_views')
          .select('verified_at')
          .eq('user_id', profile.id)
          .eq('rewarded', true)
          .gte('verified_at', new Date(Date.now() - BOOST_COOLDOWN_MS).toISOString())
          .order('verified_at', { ascending: false })
          .limit(1),
      ]);

      if (dailyResult.error || cooldownResult.error || dailyResult.count === null) {
        console.error('Could not load daily mining boost progress:', dailyResult.error ?? cooldownResult.error);
        setDailyBoostError(true);
        return;
      }

      setDailyBoosts({
        count: dailyResult.count,
        lastSuccessAt: cooldownResult.data?.[0]?.verified_at ?? null,
      });
      setDailyBoostError(false);
    } catch (error) {
      console.error('Could not load daily mining boost progress:', error);
      setDailyBoostError(true);
    }
  }, [profile]);

  const loadSession = useCallback(async () => {
    if (!profile) return;
    const { data, error } = await supabase
      .from('mining_sessions')
      .select('*')
      .eq('user_id', profile.id)
      .order('created_at', { ascending: false })
      .limit(1)
      .maybeSingle();
    if (error) throw error;
    setSession(data as MiningSession | null);

    if (data && (data as MiningSession).status === 'active') {
      const { data: adData, error: adError } = await supabase
        .from('ad_views')
        .select('*')
        .eq('mining_session_id', (data as MiningSession).id)
        .order('created_at', { ascending: true });
      if (adError) throw adError;
      setAdViews((adData as AdView[]) ?? []);
    } else {
      setAdViews([]);
    }
    setLoading(false);
  }, [profile]);

  useEffect(() => {
    loadSession().catch((error: unknown) => {
      const reason = error instanceof Error ? error.message : 'Unable to load your mining session.';
      showToast('error', 'Mining Load Failed', reason);
      setLoading(false);
    });
  }, [loadSession]);

  useEffect(() => {
    const interval = setInterval(() => setTick((t) => t + 1), 1000);
    return () => clearInterval(interval);
  }, []);

  useEffect(() => {
    void loadDailyBoosts();
  }, [loadDailyBoosts]);

  useEffect(() => {
    if (!profile) return;
    const now = new Date();
    const nextUtcMidnight = Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate() + 1);
    const timeout = window.setTimeout(() => { void loadDailyBoosts(); }, nextUtcMidnight - now.getTime() + 100);
    return () => window.clearTimeout(timeout);
  }, [loadDailyBoosts, profile]);

  useEffect(() => {
    if (!boostSuccess) return;
    const timeout = window.setTimeout(() => setBoostSuccess(false), 1400);
    return () => window.clearTimeout(timeout);
  }, [boostSuccess]);

  async function startMining() {
    if (!profile || !settings) return;
    setStarting(true);
    haptic('medium');
    try {
      const { data, error } = await supabase.rpc('start_mining');
      if (error) throw error;
      setSession(data as MiningSession);
      setAdViews([]);
      hapticNotify('success');
      openMonetagDirectLink();
      showToast('success', 'Mining Started!', `Come back in ${settings.mining_duration_hours} hours to claim your FCX.`);
      supabase.functions.invoke('send-bot-message', {
        body: { text: `⛏️ <b>Mining Started!</b>\n\nCome back in <b>${settings.mining_duration_hours} hours</b> to claim your FCX.\n\n💡 Watch ads in the app to boost your reward!` },
      }).catch(() => {});
    } catch {
      hapticNotify('error');
      showToast('error', 'Failed to Start', 'Please try again.');
    } finally {
      setStarting(false);
    }
  }

  async function watchAd() {
    if (!profile || !session || !settings || settings.mining_boost_enabled === false) return;
    if (!MINING_BOOST_SERVER_VERIFICATION_READY) {
      showToast(
        'info',
        'Mining Boost Unavailable',
        'Mining boosts are paused until ad completions can be verified by the provider server.',
      );
      return;
    }
    const maxAds = settings.max_ads_per_session;
    if (maxAds <= 0) {
      showToast('info', 'Boosts Unavailable', 'No mining ad boost pairs are configured.');
      return;
    }
    if (session.ads_watched >= maxAds) {
      showToast('info', 'Max Ads Reached', `You've already watched ${maxAds} ads for this session.`);
      return;
    }

    setWatchingAd(true);
    haptic('medium');

    try {
      const { data: freshSettings, error: settingsError } = await supabase
        .from('public_settings_view')
        .select('adsgram_enabled, adsgram_block_id, monetag_enabled, monetag_zone_id, monetag_sdk_url')
        .maybeSingle();
      if (settingsError || !freshSettings) throw new Error('Unable to load ad settings');

      const adSettings = freshSettings as Pick<PlatformSettings, 'adsgram_enabled' | 'adsgram_block_id' | 'monetag_enabled' | 'monetag_zone_id' | 'monetag_sdk_url'>;
      configureAds(adSettings);

      if (
        adSettings.adsgram_enabled !== true
        || !adSettings.adsgram_block_id?.trim()
        || adSettings.monetag_enabled !== true
        || !adSettings.monetag_zone_id?.trim()
        || !adSettings.monetag_sdk_url?.trim()
      ) {
        showToast('info', 'Mining Boost Unavailable', 'Enable and configure both Adsgram and Monetag to use mining boosts.');
        return;
      }
      const pendingAdView = [...adViews]
        .reverse()
        .find((view) =>
          !view.rewarded
          && view.completion_count < 2
          && view.provider_order === 'adsgram_then_monetag'
        );
      let currentAdView: AdView;
      if (pendingAdView) {
        currentAdView = pendingAdView;
      } else {
        const { data: newAdView, error: insertError } = await supabase
          .from('ad_views')
          .insert({
            user_id: profile.id,
            mining_session_id: session.id,
            provider_order: 'adsgram_then_monetag',
          })
          .select('*')
          .single();
        if (insertError) throw insertError;
        const insertedAdView = newAdView as AdView;
        currentAdView = insertedAdView;
        setAdViews((views) => [...views, insertedAdView]);
      }
      const isResuming = currentAdView.completion_count === 1;
      const verifyProviderAd = async (provider: AdProvider, eventId: string) => {
        const verification = await supabase.rpc('verify_ad_view', {
          p_ad_view_id: currentAdView.id,
          p_provider: provider,
          p_event_id: eventId,
        });
        if (verification.error) throw verification.error;
        const result = verification.data as {
          success?: boolean;
          rewarded?: boolean;
          reward?: number;
          completion_count?: number;
          error?: string;
          message?: string;
        };
        if (result?.success === false) throw new Error(result.error || result.message || 'Ad verification was rejected');
        if (typeof result.completion_count === 'number') {
          currentAdView = {
            ...currentAdView,
            completion_count: result.completion_count,
            completion_provider: provider,
            completion_event_ids: [...currentAdView.completion_event_ids, eventId],
            adsgram_verified: currentAdView.adsgram_verified || provider === 'adsgram',
            monetag_verified: currentAdView.monetag_verified || provider === 'monetag',
            rewarded: result.rewarded === true,
            reward_amount: Number(result.reward ?? currentAdView.reward_amount),
          };
          setAdViews((views) => views.map((view) => view.id === currentAdView.id ? currentAdView : view));
        }
        return result;
      };

      if (!isResuming) {
        setAdStep('adsgram');
        haptic('light');
        if (import.meta.env.DEV) console.debug('[Ads] Attempting Adsgram ad 1 of 2');
        const firstEventId = createAdEventId();
        if (!await showAdsgramAd()) {
          showToast('info', 'Adsgram Unavailable', 'No Adsgram ad could be loaded right now. Your boost was not charged; please retry in a moment.');
          return;
        }
        const firstVerification = await verifyProviderAd('adsgram', firstEventId);
        if (firstVerification.rewarded) {
          await loadSession();
          throw new Error('This ad pair was already rewarded.');
        }
        try {
          await loadSession();
        } catch (error) {
          console.error('Could not refresh mining progress after the first ad:', error);
        }
      }

      setAdStep('monetag');
      haptic('light');
      if (import.meta.env.DEV) console.debug('[Ads] Attempting Monetag ad 2 of 2');
      if (!await waitForMonetagReady(30000)) {
        showToast('info', 'Monetag Unavailable', 'Adsgram is complete and saved. Tap Watch Ads again to automatically resume with Monetag.');
        return;
      }
      const secondEventId = createAdEventId();
      if (!await showMonetagAd(secondEventId)) {
        showToast('info', 'Monetag Unavailable', 'Adsgram is complete and saved. Tap Watch Ads again to automatically resume with Monetag.');
        return;
      }
      const result = await verifyProviderAd('monetag', secondEventId);

      setAdStep('done');
      hapticNotify('success');

      if (result?.rewarded) {
        setBoostSuccess(true);
        const remaining = maxAds - (session.ads_watched + 1);
        const reward = Number(result.reward ?? 0);
        showToast(
          'success',
          'Mining Boost Activated',
          `+${formatFCX(reward)} FCX added to this mining session.${remaining > 0 ? ` ${remaining} boost pair${remaining > 1 ? 's' : ''} remaining.` : ' All boost pairs used!'}`,
        );
        try {
          await Promise.all([loadSession(), refreshProfile(), loadDailyBoosts()]);
        } catch (error) {
          const reason = error instanceof Error ? error.message : 'Please reopen Mining to refresh.';
          showToast('warning', 'Boost Complete', `Your boost was recorded, but the screen could not refresh: ${reason}`);
        }
        if (launchedFromDailyMission) {
          showToast(
            'success',
            'Daily Task Ready',
            'Your verified Mining Boost is ready for its separate Daily Task reward.',
          );
          onNavigate('home');
        }
      } else {
        await loadSession();
        showToast('info', 'Ad Verified', result?.message || 'The mining boost is still being verified.');
      }
    } catch (error) {
      hapticNotify('error');
      const reason = error instanceof Error ? error.message : 'Could not verify ad. Please try again.';
      showToast('error', 'Ad Failed', reason);
    } finally {
      setWatchingAd(false);
      setTimeout(() => setAdStep('idle'), 2000);
    }
  }

  async function claimMining() {
    if (!session) return;
    setClaiming(true);
    haptic('medium');
    try {
      const { data: latestSession, error: sessionError } = await supabase
        .from('mining_sessions')
        .select('*')
        .eq('id', session.id)
        .eq('user_id', profile!.id)
        .maybeSingle();
      if (sessionError) throw sessionError;
      if (!latestSession) throw new Error('Mining session not found. Please refresh and try again.');

      const { data, error } = await supabase.rpc('claim_mining', { p_session_id: latestSession.id });
      if (error) throw error;
      if (data?.success) {
        hapticNotify('success');
        openMonetagDirectLink();
        showToast('success', 'Mining Claimed!', `+${formatFCX(data.reward)} FCX added to your Earned Balance.`);
        const rewardFCX = formatFCX(Number(data.reward));
        supabase.functions.invoke('send-bot-message', {
          body: { text: `💰 <b>Mining Claimed!</b>\n\n+<b>${rewardFCX} FCX</b> added to your Earned Balance.\n\n🔄 Start a new mining session to keep earning!` },
        }).catch(() => {});
        await refreshProfile();
        await loadSession();
      } else {
        hapticNotify('warning');
        showToast('warning', 'Cannot Claim', data?.error || 'Mining not ready yet.');
      }
    } catch (error) {
      hapticNotify('error');
      const reason = error instanceof Error ? error.message : 'Please try again.';
      showToast('error', 'Claim Failed', reason);
    } finally {
      setClaiming(false);
    }
  }

  if (loading || !profile || !settings) {
    return (
      <div className="min-h-[100dvh] space-y-4 bg-ink bg-app-bg px-4 pt-5 pb-28">
        <div className="skeleton h-14 rounded-2xl" />
        <div className="skeleton h-[440px] rounded-[28px]" />
        <div className="skeleton h-36 rounded-[24px]" />
        <div className="grid grid-cols-2 gap-3">
          <div className="skeleton h-28 rounded-2xl" />
          <div className="skeleton h-28 rounded-2xl" />
        </div>
      </div>
    );
  }

  const isActive = session?.status === 'active';
  const isCompleted = session && (session.status === 'completed' || (session.status === 'active' && Date.now() >= new Date(session.ends_at).getTime()));
  const isClaimed = session?.status === 'claimed';
  const elapsed = session ? Date.now() - new Date(session.started_at).getTime() : 0;
  const totalDur = session ? new Date(session.ends_at).getTime() - new Date(session.started_at).getTime() : 0;
  const miningProgress = totalDur > 0 ? Math.min(100, (elapsed / totalDur) * 100) : 0;
  const maxAds = settings.max_ads_per_session;
  const adsWatched = session?.ads_watched ?? 0;
  const adsRemaining = Math.max(0, maxAds - adsWatched);
  const dailyProgress = dailyBoosts ? Math.min(100, (dailyBoosts.count / DAILY_BOOST_LIMIT) * 100) : 0;
  const cooldownRemaining = dailyBoosts?.lastSuccessAt
    ? Math.max(0, new Date(dailyBoosts.lastSuccessAt).getTime() + BOOST_COOLDOWN_MS - Date.now())
    : 0;
  const statusLabel = isCompleted
    ? 'REWARD READY'
    : isActive
      ? 'MINING LIVE'
      : isClaimed || !session
        ? 'READY TO MINE'
        : 'SESSION ENDED';

  return (
    <main className="min-h-[100dvh] space-y-3.5 bg-ink bg-app-bg px-4 pt-5 pb-28">
      <header className="flex items-center gap-3">
        <button
          onClick={() => { haptic('light'); onNavigate('home'); }}
          className="flex size-12 shrink-0 items-center justify-center rounded-2xl border border-cardLine bg-card text-white transition-colors hover:bg-cardRaised"
          aria-label="Back to home"
        >
          <ArrowLeft className="size-5" />
        </button>
        <div className="min-w-0 flex-1">
          <p className="text-[11px] font-bold tracking-[.14em] text-muted">FAUCETX / MINING</p>
          <h1 className="text-[22px] font-extrabold leading-tight text-white">FCX Mining</h1>
        </div>
        <div className={`inline-flex shrink-0 items-center gap-1.5 rounded-full border px-2.5 py-2 text-[10px] font-extrabold tracking-wider sm:text-[11px] ${isActive && !isCompleted ? 'border-brand-success/35 bg-brand-success/15 text-brand-success' : isCompleted ? 'border-brand-blue/35 bg-brand-blue/15 text-brand-blue' : 'border-cardLine bg-card text-muted'}`}>
          <span className={`size-[7px] rounded-full ${isActive && !isCompleted ? 'bg-brand-success motion-safe:animate-dot' : isCompleted ? 'bg-brand-blue' : 'bg-muted'}`} />
          {statusLabel}
        </div>
      </header>

      <section className={`rounded-[28px] border border-tealLine bg-gradient-to-b from-tealCard to-mining-deep p-4 pt-[18px] ${boostSuccess ? 'shadow-[0_0_34px_rgb(34_199_240_/_28%)]' : ''}`}>
        <div className="flex items-start justify-between gap-2">
          <div className="min-w-0">
            <p className="text-[11px] font-bold tracking-[.14em] text-muted">PROOF-VERIFIED REWARDS</p>
            <h2 className="text-[22px] font-extrabold leading-tight text-white">
              {isCompleted ? 'Core charged.' : isActive ? 'The core is running.' : isClaimed ? 'Ready for another run?' : !session ? 'Power up your FCX.' : 'Session ended.'}
            </h2>
          </div>
          <div className="inline-flex shrink-0 items-center gap-1.5 rounded-xl border border-cardLine bg-cardRaised px-2 py-2 text-[9px] font-bold tracking-wider text-muted sm:px-2.5 sm:text-[10px]">
            <ShieldCheck className="size-3.5" />
            SERVER VERIFIED
          </div>
        </div>

        <div className="relative mt-1.5 h-[250px] overflow-visible" role="img" aria-label="Animated FCX mining core">
          <div className="pointer-events-none absolute inset-0" aria-hidden="true">
            <div className="absolute left-1/2 top-1/2 grid size-[150px] -translate-x-1/2 -translate-y-1/2 place-items-center">
              <div className="size-full rounded-full border-[1.5px] border-brand-cyan motion-safe:animate-ripple will-change-transform" />
            </div>
            <div className="absolute left-1/2 top-1/2 grid size-[150px] -translate-x-1/2 -translate-y-1/2 place-items-center">
              <div className="size-full rounded-full border-[1.5px] border-brand-violet motion-safe:animate-ripple [animation-delay:1.5s] will-change-transform" />
            </div>
            <div className="absolute left-1/2 top-1/2 grid size-[215px] -translate-x-1/2 -translate-y-1/2 place-items-center">
              <div className="relative size-full rounded-full border border-dashed border-mining-orbit/30 motion-safe:animate-spin-slow will-change-transform">
                <span className="absolute left-1/2 top-0 size-2 -translate-x-1/2 rounded-full bg-brand-cyan shadow-[0_0_12px_rgb(34_199_240_/_85%)]" />
                <span className="absolute bottom-[18%] right-[4%] size-1.5 rounded-full bg-brand-violet shadow-[0_0_12px_rgb(139_92_246_/_85%)]" />
              </div>
            </div>
            <div className="absolute left-1/2 top-1/2 grid size-[260px] -translate-x-1/2 -translate-y-1/2 place-items-center">
              <div className="relative size-full rounded-full border border-dashed border-mining-orbit/30 motion-safe:animate-spin-rev will-change-transform">
                <span className="absolute left-[18%] top-[15%] size-[7px] rounded-full bg-brand-blue shadow-[0_0_12px_rgb(79_139_255_/_85%)]" />
                <span className="absolute bottom-[12%] right-[24%] size-[5px] rounded-full bg-brand-cyan shadow-[0_0_12px_rgb(34_199_240_/_85%)]" />
              </div>
            </div>
            <div className="absolute left-1/2 top-1/2 grid size-[142px] -translate-x-1/2 -translate-y-1/2 place-items-center">
              <div className="flex size-full items-center justify-center rounded-full border border-mining-core-line bg-mining-core motion-safe:animate-core will-change-transform">
                <FCXCoin size={88} />
              </div>
            </div>
            <Pickaxe className="absolute left-[62%] top-[6%] size-14 origin-[15%_90%] text-mining-ice motion-safe:animate-pick" />
            <span className="absolute left-[44%] top-[48%] text-[13px] font-extrabold text-mining-token opacity-0 motion-safe:animate-token motion-reduce:opacity-100">+0.01</span>
            <span className="absolute left-[30%] top-[44%] text-[13px] font-extrabold text-mining-token opacity-0 motion-safe:animate-token motion-reduce:opacity-100 [animation-delay:1.2s]">+0.01</span>
            <span className="absolute left-[56%] top-[44%] text-[13px] font-extrabold text-mining-token opacity-0 motion-safe:animate-token motion-reduce:opacity-100 [animation-delay:2.4s]">+0.01</span>
          </div>
        </div>

        <div className="space-y-2.5">
          {isActive && !isCompleted ? (
            <>
              <p className="text-center text-[11px] font-bold tracking-[.2em] text-muted">TIME REMAINING</p>
              <div className="text-center text-[44px] font-extrabold leading-none tracking-tight tabular-nums text-white">
                {formatTimeRemaining(session.ends_at).split(/(:)/).map((part, index) => part === ':'
                  ? <span key={index} className="motion-safe:animate-blink">:</span>
                  : part)}
              </div>
              <div
                className="relative h-2 overflow-hidden rounded-full bg-white/10"
                role="progressbar"
                aria-label="Mining session progress"
                aria-valuemin={0}
                aria-valuemax={100}
                aria-valuenow={Math.round(miningProgress)}
              >
                <span className="relative block h-full overflow-hidden rounded-full bg-gradient-to-r from-brand-blue to-brand-cyan" style={{ width: `${miningProgress}%` }}>
                  <span className="absolute inset-y-0 left-0 w-[35%] bg-gradient-to-r from-transparent via-white/55 to-transparent motion-safe:animate-shimmer" />
                </span>
              </div>
              <div className="flex items-center justify-between text-[13px] font-semibold text-muted">
                <span>Session progress</span>
                <span>{Math.round(miningProgress)}%</span>
              </div>
              <div className="flex items-center justify-between gap-3 rounded-2xl border border-cardLine bg-cardRaised px-3.5 py-3">
                <span className="text-sm text-muted">Current session reward</span>
                <FCXAmount amount={session.total_reward} size={18} className="text-xl font-extrabold text-white" symbolClassName="text-sm text-brand-cyan" />
              </div>
              {session.boost_multiplier > 1 && (
                <div className="flex items-center justify-center gap-1.5 text-xs font-bold text-brand-violet"><Flame className="size-3.5" /> {session.boost_multiplier.toFixed(1)}× boost applied</div>
              )}
            </>
          ) : isCompleted ? (
            <>
              <p className="text-center text-[11px] font-bold tracking-[.2em] text-muted">MINING COMPLETE</p>
              <div className="flex justify-center">
                <FCXAmount amount={session.total_reward} size={26} className="text-3xl font-extrabold text-white" symbolClassName="text-lg font-bold text-muted" />
              </div>
              <p className="text-center text-sm text-muted">Your verified session reward is ready to claim.</p>
            </>
          ) : session && !isClaimed ? (
            <>
              <p className="text-center text-[11px] font-bold tracking-[.2em] text-muted">SESSION STATUS</p>
              <div className="text-center text-[44px] font-extrabold leading-none tracking-tight text-white">Expired</div>
              <p className="text-center text-sm text-muted">This session is no longer active.</p>
            </>
          ) : (
            <>
              <p className="text-center text-[11px] font-bold tracking-[.2em] text-muted">MINING CYCLE</p>
              <div className="text-center text-[32px] font-extrabold leading-none tracking-tight text-white">{settings.mining_duration_hours} hours</div>
              <p className="text-center text-sm text-muted">Start a session to begin your configured mining cycle.</p>
              <div className="flex items-center justify-between gap-3 rounded-2xl border border-cardLine bg-cardRaised px-3.5 py-3">
                <span className="text-sm text-muted">Configured base reward</span>
                <FCXAmount amount={settings.base_mining_reward * profile.mining_power} size={18} className="text-xl font-extrabold text-white" symbolClassName="text-sm text-brand-cyan" />
              </div>
            </>
          )}
        </div>
      </section>

      <section className="rounded-[28px] border border-tealLine bg-gradient-to-b from-tealCard to-mining-deep p-4">
        {isActive && !isCompleted ? (
          <div className="space-y-3">
            {maxAds <= 0 ? (
              <div className="rounded-[18px] border border-cardLine bg-cardRaised p-4 text-center text-sm font-semibold text-muted">No mining ad boost pairs are configured.</div>
            ) : adsRemaining === 0 ? (
              <div className="flex items-center justify-center gap-2 rounded-[18px] border border-cardLine bg-cardRaised p-4 text-sm font-bold text-brand-success">
                <CheckCircle2 className="size-5" />
                <span>Session boost limit reached</span>
                <small className="text-muted">{session.boost_multiplier.toFixed(1)}× multiplier</small>
              </div>
            ) : (
              <>
                <button onClick={watchAd} disabled={watchingAd || !settings.mining_boost_enabled || !MINING_BOOST_SERVER_VERIFICATION_READY} className="flex h-[60px] w-full items-center justify-between rounded-[18px] bg-btn px-4 text-xl font-bold text-white disabled:cursor-not-allowed disabled:opacity-50">
                  <span className="flex min-w-0 items-center gap-3">
                    {watchingAd ? <span className="size-5 rounded-full border-2 border-white/35 border-t-white motion-safe:animate-spin" aria-hidden="true" /> : <Zap className="size-5 shrink-0" fill="currentColor" />}
                    <span>{watchingAd ? 'Verifying boost…' : 'Boost mining'}</span>
                  </span>
                  {!watchingAd && <span className="rounded-xl bg-white/20 px-3 py-1.5 text-sm">+{settings.ad_boost_multiplier}×</span>}
                </button>
                {(!settings.mining_boost_enabled || !MINING_BOOST_SERVER_VERIFICATION_READY) && <p className="text-center text-xs text-muted">Mining boosts are paused until ad completions can be verified by the provider server.</p>}
              </>
            )}
            {watchingAd && (
              <div className="flex items-center justify-center gap-3 text-xs font-bold text-muted" role="status" aria-live="polite">
                <span className={`flex items-center gap-1.5 ${adStep === 'adsgram' ? 'text-brand-cyan' : adStep === 'done' ? 'text-brand-success' : ''}`}>
                  {adStep === 'adsgram' ? <span className="size-4 rounded-full border-2 border-current/35 border-t-current motion-safe:animate-spin" /> : adStep === 'done' ? <CheckCircle2 className="size-[15px]" /> : <span className="grid size-4 place-items-center rounded-full border border-current">1</span>}
                  Adsgram
                </span>
                <span className="h-px w-8 bg-cardLine" />
                <span className={`flex items-center gap-1.5 ${adStep === 'monetag' ? 'text-brand-cyan' : adStep === 'done' ? 'text-brand-success' : ''}`}>
                  {adStep === 'monetag' ? <span className="size-4 rounded-full border-2 border-current/35 border-t-current motion-safe:animate-spin" /> : adStep === 'done' ? <CheckCircle2 className="size-[15px]" /> : <span className="grid size-4 place-items-center rounded-full border border-current">2</span>}
                  Monetag
                </span>
              </div>
            )}
            <p className="text-center text-xs text-muted">
              {maxAds <= 0
                ? 'No mining ad boost pairs are configured.'
                : adsRemaining > 0
                ? `${adsRemaining} of ${maxAds} session boost${maxAds === 1 ? '' : 's'} remaining · Ads are verified before rewards apply`
                : 'Session boost limit reached'}
            </p>
          </div>
        ) : isCompleted ? (
          <button onClick={claimMining} disabled={claiming} className="flex h-[60px] w-full items-center justify-between rounded-[18px] bg-btn px-4 text-xl font-bold text-white disabled:cursor-not-allowed disabled:opacity-50">
            <span className="flex items-center gap-3">{claiming ? <span className="size-5 rounded-full border-2 border-white/35 border-t-white motion-safe:animate-spin" aria-hidden="true" /> : <Gift className="size-5" />}
            <span>{claiming ? 'Claiming reward…' : 'Claim verified reward'}</span>
            </span>
          </button>
        ) : !session || isClaimed ? (
          <button onClick={startMining} disabled={starting} className="flex h-[60px] w-full items-center justify-between rounded-[18px] bg-btn px-4 text-xl font-bold text-white disabled:cursor-not-allowed disabled:opacity-50">
            <span className="flex items-center gap-3">{starting ? <span className="size-5 rounded-full border-2 border-white/35 border-t-white motion-safe:animate-spin" aria-hidden="true" /> : <Pickaxe className="size-5" />}
            <span>{starting ? 'Starting session…' : 'Start mining'}</span>
            </span>
            {!starting && <span className="rounded-xl bg-white/20 px-3 py-1.5 text-sm">GO <span aria-hidden="true">→</span></span>}
          </button>
        ) : null}
        <div className="mt-4 flex items-center justify-between gap-2 border-t border-tealLine pt-3 text-[10px] font-bold tracking-widest text-muted sm:text-[11px]">
          <span className="inline-flex min-w-0 items-center gap-2">
            <span className={`size-[7px] shrink-0 rounded-full ${isActive && !isCompleted ? 'bg-brand-cyan motion-safe:animate-dot' : 'bg-muted'}`} />
            {isCompleted ? 'Reward ready to claim' : isActive ? 'Mining session live' : isClaimed ? 'Session claimed' : session ? 'Session ended' : 'Awaiting mining session'}
          </span>
          <span className="shrink-0">FCX · {settings.mining_duration_hours}H CYCLE</span>
        </div>
      </section>

      <section className="mt-3 grid grid-cols-2 gap-2.5" aria-label="Mining statistics">
        <article className="min-w-0 rounded-[22px] border border-tealLine bg-tealCard p-3.5">
          <div className={`mb-2 flex size-10 items-center justify-center rounded-xl ${statIconTints.violet}`}><Cpu className="size-[19px]" /></div>
          <p className="text-sm font-semibold text-muted">Mining power</p>
          <strong className="text-[28px] font-extrabold leading-none text-white">{profile.mining_power.toFixed(1)}<span className="text-[15px] text-muted">×</span></strong>
          <span className="mt-1 block text-xs text-muted">Level {profile.mining_level} rig</span>
        </article>
        <article className="min-w-0 rounded-[22px] border border-tealLine bg-tealCard p-3.5">
          <div className={`mb-2 flex size-10 items-center justify-center rounded-xl ${statIconTints.blue}`}><Zap className="size-[18px]" /></div>
          <p className="text-sm font-semibold text-muted">Session boosts</p>
          <strong className="text-[28px] font-extrabold leading-none text-white">{adsWatched}<span className="text-[15px] text-muted"> / {maxAds}</span></strong>
          <span className="mt-1 block text-xs text-muted">Verified ad pairs</span>
        </article>
        <article className="min-w-0 rounded-[22px] border border-tealLine bg-tealCard p-3.5">
          <div className={`mb-2 flex size-10 items-center justify-center rounded-xl ${statIconTints.cyan}`}><FCXCoin size={20} /></div>
          <p className="text-sm font-semibold text-muted">Session reward</p>
          <strong className="text-[28px] font-extrabold leading-none text-white">{session ? formatFCX(session.total_reward) : '—'}</strong>
          <span className="mt-1 block text-xs text-muted">{session ? 'FCX in this session' : 'No active session'}</span>
        </article>
        <article className="min-w-0 rounded-[22px] border border-tealLine bg-tealCard p-3.5">
          <div className={`mb-2 flex size-10 items-center justify-center rounded-xl ${statIconTints.violet}`}><Pickaxe className="size-[19px]" /></div>
          <p className="text-sm font-semibold text-muted">Total mines</p>
          <strong className="text-[28px] font-extrabold leading-none text-white">{profile.total_mines.toLocaleString('en-US')}</strong>
          <span className="mt-1 block text-xs text-muted">Completed sessions</span>
        </article>
      </section>

      <section className="rounded-[22px] border border-cardLine bg-card px-4 py-3.5">
        <div className="flex items-center justify-between gap-3">
          <div className="min-w-0">
            <p className="text-[11px] font-bold tracking-[.14em] text-muted">TRACKER · UTC</p>
            <h2 className="mt-1 text-xl font-extrabold text-white">{dailyBoosts ? `${dailyBoosts.count} sessions today` : 'Verified sessions today'}</h2>
          </div>
          <div className="shrink-0 text-[26px] font-extrabold text-brand-cyan">{dailyBoosts ? `${dailyBoosts.count}/${DAILY_BOOST_LIMIT}` : '—/6'}</div>
        </div>
        <div
          className="mt-3 h-[7px] overflow-hidden rounded-full bg-white/10"
          role="progressbar"
          aria-label="Daily verified boost session progress"
          aria-valuemin={0}
          aria-valuemax={DAILY_BOOST_LIMIT}
          aria-valuenow={dailyBoosts ? Math.min(dailyBoosts.count, DAILY_BOOST_LIMIT) : 0}
        >
          <span className="block h-full rounded-full bg-gradient-to-r from-brand-violet to-brand-cyan" style={{ width: `${dailyProgress}%` }} />
        </div>
        <div className="mt-2 flex flex-wrap items-center justify-between gap-2 text-xs leading-relaxed text-muted">
          {dailyBoostError ? (
            <span className="text-brand-violet" role="status">Daily progress could not be loaded.</span>
          ) : dailyBoosts ? (
            <span>{dailyBoosts.count >= DAILY_BOOST_LIMIT ? 'Daily boost limit reached' : `${DAILY_BOOST_LIMIT - dailyBoosts.count} successful boost${DAILY_BOOST_LIMIT - dailyBoosts.count === 1 ? '' : 's'} available today`}</span>
          ) : (
            <span>Loading verified session count…</span>
          )}
          <span className={`inline-flex shrink-0 items-center gap-1 font-bold ${cooldownRemaining > 0 ? 'text-brand-violet' : 'text-muted'}`}>
            <Clock3 className="size-3.5" />
            {dailyBoostError ? 'Cooldown unavailable' : !dailyBoosts ? 'Loading cooldown' : cooldownRemaining > 0 ? `Cooldown ${formatCooldown(cooldownRemaining)}` : 'Cooldown complete'}
          </span>
        </div>
        <div className="my-3 h-px bg-cardLine" />
        <div className="flex items-center gap-2.5">
          <div className="flex size-[34px] shrink-0 items-center justify-center rounded-xl border border-brand-cyan/20 bg-brand-cyan/10 text-brand-cyan"><Zap className="size-4" /></div>
          <div className="min-w-0 flex-1">
            <strong className="block text-xs font-bold text-white">Current mining session</strong>
            <p className="mt-0.5 text-xs leading-relaxed text-muted">{maxAds > 0 ? `${adsWatched} of ${maxAds} successful boost${maxAds === 1 ? '' : 's'} recorded` : 'No boost pairs are configured for this session'}</p>
          </div>
          <span className="shrink-0 rounded-lg border border-brand-cyan/20 bg-brand-cyan/10 px-2 py-1 text-xs font-extrabold tabular-nums text-brand-cyan">{adsWatched}/{maxAds}</span>
        </div>
      </section>

    </main>
  );
}