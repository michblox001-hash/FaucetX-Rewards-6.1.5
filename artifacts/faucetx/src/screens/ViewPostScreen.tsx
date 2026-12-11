import { useCallback, useEffect, useState } from 'react';
import { ArrowLeft, CheckCircle2, Clock3, ExternalLink, Eye, Image as ImageIcon, RefreshCw, ShieldCheck } from 'lucide-react';
import { FCXAmount } from '../components/FCXAmount';
import { showToast } from '../components/ui/Toast';
import { useAuth } from '../lib/auth';
import { formatFCX } from '../lib/format';
import { haptic, hapticNotify } from '../lib/telegram';
import {
  checkPostAdViewEligibility,
  claimPostAdViewReward,
  fetchAvailablePostAds,
  openPostAdView,
  startPostAdViewSession,
} from '../lib/postAds';
import type { AppView, PostAdCampaign, PostAdViewSession } from '../lib/types';

export function ViewPostScreen({ onNavigate }: { onNavigate: (view: AppView) => void }) {
  const { refreshProfile } = useAuth();
  const [campaigns, setCampaigns] = useState<PostAdCampaign[]>([]);
  const [selected, setSelected] = useState<PostAdViewSession | null>(null);
  const [loading, setLoading] = useState(true);
  const [busy, setBusy] = useState(false);
  const [postOpened, setPostOpened] = useState(false);
  const [eligible, setEligible] = useState(false);
  const [remainingSeconds, setRemainingSeconds] = useState<number | null>(null);

  const load = useCallback(async () => {
    setLoading(true);
    try {
      setCampaigns(await fetchAvailablePostAds());
    } catch (error) {
      console.error('Unable to load Post Ads', error);
      showToast('error', 'View Post unavailable', 'Could not load sponsored posts. Please try again.');
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => { void load(); }, [load]);

  const checkEligibility = useCallback(async (sessionId: string, notify = false) => {
    try {
      const result = await checkPostAdViewEligibility(sessionId);
      setEligible(result.eligible);
      setRemainingSeconds(result.remainingSeconds);
      if (result.eligible && notify) {
        hapticNotify('success');
        showToast('success', 'View confirmed', 'Your post view is ready to claim.');
      }
    } catch (error) {
      console.error('Unable to check Post Ad eligibility', error);
      if (notify) showToast('error', 'Could not verify view', 'Please try checking again.');
    }
  }, []);

  useEffect(() => {
    if (!selected || !postOpened) return;
    const refreshEligibility = () => { void checkEligibility(selected.session_id); };
    const intervalId = window.setInterval(refreshEligibility, 3000);
    window.addEventListener('focus', refreshEligibility);
    refreshEligibility();
    return () => {
      window.clearInterval(intervalId);
      window.removeEventListener('focus', refreshEligibility);
    };
  }, [selected, postOpened, checkEligibility]);

  async function begin(campaign: PostAdCampaign) {
    setBusy(true);
    haptic('medium');
    try {
      const session = await startPostAdViewSession(campaign.task_id);
      setSelected(session);
      setPostOpened(false);
      setEligible(false);
      setRemainingSeconds(null);
    } catch (error) {
      showToast('error', 'Unable to start Post Ad', error instanceof Error ? error.message : 'Please try again.');
      hapticNotify('error');
    } finally {
      setBusy(false);
    }
  }

  async function openPost() {
    if (!selected || busy) return;
    const postWindow = window.open('about:blank', '_blank');
    if (!postWindow) {
      showToast('warning', 'Allow pop-ups to continue', 'Enable pop-ups for FaucetX, then open the post again.');
      return;
    }
    setBusy(true);
    try {
      const postUrl = await openPostAdView(selected.session_id);
      postWindow.opener = null;
      postWindow.location.replace(postUrl);
      setPostOpened(true);
      setEligible(false);
      setRemainingSeconds(selected.view_seconds);
    } catch (error) {
      postWindow.close();
      showToast('error', 'Unable to open post', error instanceof Error ? error.message : 'Please try again.');
      hapticNotify('error');
    } finally {
      setBusy(false);
    }
  }

  async function claimReward() {
    if (!selected || !eligible || busy) return;
    setBusy(true);
    haptic('medium');
    try {
      const result = await claimPostAdViewReward(selected.session_id);
      hapticNotify('success');
      showToast('success', 'Reward claimed', `+${formatFCX(result.rewardFcx)} FCX added to your Earned Balance.`);
      setSelected(null);
      setPostOpened(false);
      setEligible(false);
      setRemainingSeconds(null);
      await Promise.all([load(), refreshProfile()]);
    } catch (error) {
      hapticNotify('error');
      showToast('error', 'Claim unavailable', error instanceof Error ? error.message : 'Your view could not be claimed.');
      await load();
    } finally {
      setBusy(false);
    }
  }

  if (selected) {
    return (
      <main className="min-h-[100dvh] bg-ink px-4 pb-8 pt-5 text-white sm:px-6">
        <div className="mx-auto max-w-2xl space-y-5">
          <header className="flex items-center gap-3">
            <button type="button" onClick={() => { setSelected(null); setPostOpened(false); void load(); }} aria-label="Back to available posts" className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl border border-cardLine bg-card text-white">
              <ArrowLeft className="h-4 w-4" />
            </button>
            <div className="min-w-0 flex-1">
              <p className="text-[10px] font-bold uppercase tracking-[0.2em] text-muted">Sponsored post</p>
              <h1 className="truncate text-lg font-bold">{selected.title}</h1>
            </div>
            <FCXAmount amount={selected.reward_fcx} size={14} prefix="+" className="shrink-0 font-bold text-brand-violet" />
          </header>

          <article className="overflow-hidden rounded-2xl border border-cardLine bg-card">
            {selected.post_image_url ? (
              <img src={selected.post_image_url} alt="" className="aspect-[16/9] w-full object-cover" />
            ) : (
              <div className="flex aspect-[16/9] items-center justify-center bg-cardRaised text-brand-violet"><ImageIcon className="h-10 w-10" /></div>
            )}
            <div className="space-y-4 p-5">
              <div>
                <h2 className="text-xl font-bold text-white">{selected.title}</h2>
                <p className="mt-2 whitespace-pre-wrap text-sm leading-6 text-muted">{selected.description}</p>
              </div>
              <div className="grid grid-cols-2 gap-3">
                <div className="rounded-xl border border-violetLine/20 bg-brand-violet/10 p-3">
                  <p className="text-[11px] text-muted">Reward</p>
                  <FCXAmount amount={selected.reward_fcx} size={18} prefix="+" className="mt-1 font-bold text-white" />
                </div>
                <div className="rounded-xl border border-white/10 bg-white/[0.03] p-3">
                  <p className="text-[11px] text-muted">Required view</p>
                  <p className="mt-1 flex items-center gap-1.5 text-sm font-bold text-white"><Clock3 className="h-4 w-4 text-brand-cyan" />{selected.view_seconds} seconds</p>
                </div>
              </div>

              {!postOpened ? (
                <button type="button" disabled={busy} onClick={() => void openPost()} className="flex min-h-12 w-full items-center justify-center gap-2 rounded-xl bg-btn px-4 text-sm font-bold text-white disabled:opacity-50">
                  <ExternalLink className="h-4 w-4" /> {busy ? 'Preparing post…' : 'Open Post'}
                </button>
              ) : (
                <div className="space-y-3">
                  <div className={`rounded-xl border p-3 text-sm ${eligible ? 'border-brand-success/30 bg-brand-success/10 text-brand-success' : 'border-cardLine bg-white/[0.03] text-muted'}`}>
                    {eligible ? (
                      <span className="flex items-center gap-2"><CheckCircle2 className="h-4 w-4" /> View verified. You can claim your reward.</span>
                    ) : remainingSeconds !== null ? (
                      <span className="flex items-center gap-2"><Clock3 className="h-4 w-4 text-brand-cyan" /> Return after viewing the post. Eligibility is checked securely by FaucetX{remainingSeconds > 0 ? ` · ${remainingSeconds}s remaining` : ''}.</span>
                    ) : (
                      <span className="flex items-center gap-2"><ShieldCheck className="h-4 w-4 text-brand-cyan" /> Checking your viewing session with FaucetX…</span>
                    )}
                  </div>
                  {!eligible && (
                    <button type="button" onClick={() => void checkEligibility(selected.session_id, true)} disabled={busy} className="flex min-h-11 w-full items-center justify-center gap-2 rounded-xl border border-cardLine bg-card px-4 text-sm font-semibold text-white disabled:opacity-50">
                      <RefreshCw className="h-4 w-4" /> Check view
                    </button>
                  )}
                  <button type="button" disabled={!eligible || busy} onClick={() => void claimReward()} className="flex min-h-12 w-full items-center justify-center gap-2 rounded-xl bg-brand-success/20 px-4 text-sm font-bold text-brand-success disabled:cursor-not-allowed disabled:opacity-40">
                    <Eye className="h-4 w-4" /> {busy ? 'Claiming…' : `Claim ${formatFCX(selected.reward_fcx)} FCX`}
                  </button>
                </div>
              )}
            </div>
          </article>
        </div>
      </main>
    );
  }

  return (
    <main className="min-h-[100dvh] bg-ink px-4 pb-8 pt-5 text-white sm:px-6">
      <div className="mx-auto max-w-2xl space-y-5">
        <header className="flex items-center gap-3">
          <button type="button" onClick={() => onNavigate('tasks')} aria-label="Back to Earn" className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl border border-cardLine bg-card text-white">
            <ArrowLeft className="h-4 w-4" />
          </button>
          <div className="min-w-0 flex-1">
            <p className="text-[10px] font-bold uppercase tracking-[0.2em] text-muted">Earn FCX</p>
            <h1 className="text-2xl font-extrabold tracking-tight">View Post</h1>
          </div>
          <button type="button" onClick={() => void load()} disabled={loading} aria-label="Refresh posts" className="flex h-10 w-10 items-center justify-center rounded-xl border border-cardLine bg-card text-white disabled:opacity-50">
            <RefreshCw className={`h-4 w-4 ${loading ? 'animate-spin' : ''}`} />
          </button>
        </header>

        <section className="rounded-2xl border border-cardLine bg-card p-4 sm:p-5">
          <div className="flex items-start gap-3">
            <div className="flex h-11 w-11 shrink-0 items-center justify-center rounded-xl bg-brand-violet/15 text-brand-violet"><Eye className="h-5 w-5" /></div>
            <div>
              <h2 className="font-bold text-white">Sponsored posts</h2>
              <p className="mt-1 text-sm leading-5 text-muted">Open a post, view it for the required time, then claim your FCX reward. FaucetX confirms eligibility on the server.</p>
            </div>
          </div>
        </section>

        {loading ? (
          <div className="space-y-3" aria-label="Loading posts" aria-busy="true">
            {[0, 1, 2].map((item) => <div key={item} className="h-36 animate-pulse rounded-2xl border border-cardLine bg-card" />)}
          </div>
        ) : campaigns.length === 0 ? (
          <section className="rounded-2xl border border-cardLine bg-card px-5 py-10 text-center">
            <Eye className="mx-auto h-8 w-8 text-muted" />
            <h2 className="mt-3 font-bold text-white">No posts available</h2>
            <p className="mt-1 text-sm text-muted">Check back later for new sponsored posts.</p>
          </section>
        ) : (
          <div className="space-y-3">
            {campaigns.map((campaign) => (
              <article key={campaign.campaign_id} className="overflow-hidden rounded-2xl border border-cardLine bg-card">
                {campaign.post_image_url && <img src={campaign.post_image_url} alt="" loading="lazy" className="aspect-[16/9] w-full object-cover" />}
                <div className="space-y-3 p-4">
                  <div>
                    <h2 className="font-bold text-white">{campaign.title}</h2>
                    <p className="mt-1 line-clamp-3 whitespace-pre-wrap text-sm leading-5 text-muted">{campaign.description}</p>
                  </div>
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <FCXAmount amount={campaign.reward_fcx} size={17} prefix="+" className="font-bold text-brand-violet" />
                    {campaign.remaining_views > 0 && campaign.remaining_views < campaign.max_views && (
                      <span className="text-xs text-muted">{campaign.remaining_views.toLocaleString()} views left</span>
                    )}
                  </div>
                  <button type="button" disabled={busy} onClick={() => void begin(campaign)} className="flex min-h-11 w-full items-center justify-center gap-2 rounded-xl bg-btn px-4 text-sm font-bold text-white disabled:opacity-50">
                    {busy ? 'Starting…' : 'Open Post'} <ExternalLink className="h-4 w-4" />
                  </button>
                </div>
              </article>
            ))}
          </div>
        )}
      </div>
    </main>
  );
}
