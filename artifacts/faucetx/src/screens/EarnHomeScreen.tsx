import { useEffect, useState, useCallback } from 'react';
import {
  Menu, Bell, RefreshCw, Flame, Crown, BarChart2,
  Gamepad2, CheckSquare, ChevronRight, Gift, ExternalLink,
  ListChecks, Star, Zap, Link as LinkIcon, MousePointerClick,
  Wallet, Activity, TrendingUp, ChevronDown, ChevronUp, ClipboardList,
  type LucideIcon
} from 'lucide-react';
import { useAuth } from '../lib/auth';
import { supabase } from '../lib/supabase';
import { formatFCX } from '../lib/format';
import { FCXAmount } from '../components/FCXAmount';
import { fetchAvailableTasks, detectCountryCode, detectDeviceType } from '../lib/tasks';
import { haptic, hapticNotify } from '../lib/telegram';
import { openMonetagDirectLink } from '../lib/monetag';
import { showToast } from '../components/ui/Toast';
import { SkeletonCard } from '../components/ui/Skeleton';
import { AnimatePresence, motion } from 'framer-motion';
import { EarnSidebar } from './EarnSidebar';
import type { AppView, SponsoredTask } from '../lib/types';

function getGreeting() {
  const hour = new Date().getHours();
  if (hour < 12) return 'Good Morning';
  if (hour < 18) return 'Good Afternoon';
  return 'Good Evening';
}

const EARN_OPTIONS: {
  id: string;
  title: string;
  desc: string;
  icon: LucideIcon;
  image: string | null;
  view: string;
  rewardText: string;
  soon: boolean;
  trending: boolean;
}[] = [
  { id: 'earn-tasks',   title: 'Tasks',         desc: 'Complete simple tasks and earn',    icon: ClipboardList, image: '/earn-icons/tasks.png',        view: 'earn-tasks',    rewardText: '100',      soon: false, trending: false },
  { id: 'surveys',      title: 'Surveys',        desc: 'Earn from market research surveys', icon: BarChart2, image: '/earn-icons/surveys.png',      view: 'surveys',       rewardText: '~320',     soon: false, trending: false },
  { id: 'games',        title: 'Games',          desc: 'Play games and earn big rewards',   icon: Gamepad2, image: '/earn-icons/offerwalls.png',   view: 'games',         rewardText: 'Up to 200',soon: true,  trending: false },
  { id: 'offerwalls',   title: 'Offers',         desc: 'Browse Offerwall.me offers',        icon: Gift, image: '/earn-icons/games.png',        view: 'offerwalls',    rewardText: 'Variable', soon: false, trending: false },
  { id: 'shortlinks',   title: 'Shortlinks',     desc: 'Complete provider shortlinks',      icon: LinkIcon, image: '/earn-icons/paid-clicks.png',  view: 'shortlinks',    rewardText: 'Variable', soon: false, trending: false },
  { id: 'paid-clicks',  title: 'Click Ads',      desc: 'View rewarded ads and PTC ads',     icon: MousePointerClick, image: '/earn-icons/shortlinks.png',   view: 'paid-clicks',   rewardText: 'Variable', soon: false, trending: false },
  { id: 'bonus',        title: 'Daily Streak',   desc: 'Maintain your streak and earn more',icon: Flame, image: '/earn-icons/daily-streak.png', view: 'bonus',         rewardText: '150',      soon: false, trending: false },
  { id: 'hourly-crown', title: 'Hourly Crown',   desc: 'Claim your crown every hour',       icon: Crown, image: null,                           view: 'hourly-crown',  rewardText: '50',       soon: true,  trending: false },
];

export function EarnHomeScreen({ onNavigate }: { onNavigate: (v: AppView) => void }) {
  const { profile, refreshProfile } = useAuth();
  const [sidebarOpen, setSidebarOpen] = useState(false);
  const [loading, setLoading] = useState(true);
  const [refreshing, setRefreshing] = useState(false);
  const [todayEarnings, setTodayEarnings] = useState(0);
  const [todayActivities, setTodayActivities] = useState(0);
  const [latestTasks, setLatestTasks] = useState<SponsoredTask[]>([]);
  const [completions, setCompletions] = useState<Set<string>>(new Set());
  const [unreadCount, setUnreadCount] = useState(0);
  const [claimingStreak, setClaimingStreak] = useState(false);
  const [showAllEarn, setShowAllEarn] = useState(false);

  const load = useCallback(async () => {
    if (!profile) return;
    const today = new Date().toISOString().slice(0, 10);

    const countryCode = detectCountryCode();
    const deviceType = detectDeviceType();

    try {
      const [txRes, activitiesRes, tasksRes, compRes, notifRes] = await Promise.all([
        supabase
          .from('transactions')
          .select('amount')
          .eq('user_id', profile.id)
          .gte('created_at', `${today}T00:00:00`)
          .in('type', ['mining', 'ad', 'task', 'bonus', 'referral']),
        supabase
          .from('task_completions')
          .select('id', { count: 'exact', head: true })
          .eq('user_id', profile.id)
          .gte('created_at', `${today}T00:00:00`),
        fetchAvailableTasks(countryCode, deviceType, 3),
        supabase
          .from('task_completions')
          .select('task_id')
          .eq('user_id', profile.id),
        supabase
          .from('notifications')
          .select('id', { count: 'exact', head: true })
          .eq('user_id', profile.id)
          .eq('is_read', false),
      ]);

      const earned = (txRes.data ?? []).reduce((sum, t) => sum + (t.amount ?? 0), 0);
      setTodayEarnings(earned);
      setTodayActivities(activitiesRes.count ?? 0);
      setLatestTasks((tasksRes as SponsoredTask[]) ?? []);
      setCompletions(new Set((compRes.data ?? []).map((c: any) => c.task_id)));
      setUnreadCount(notifRes.count ?? 0);
    } catch (error) {
      console.error('Failed to load earn home data', error);
      showToast('error', 'Unable to load earn page', 'Please try again later.');
    } finally {
      setLoading(false);
    }
  }, [profile]);

  useEffect(() => { load(); }, [load]);

  async function handleRefresh() {
    setRefreshing(true);
    haptic('light');
    await Promise.all([load(), refreshProfile()]);
    setRefreshing(false);
  }

  async function claimStreak() {
    if (claimingStreak) return;
    setClaimingStreak(true);
    haptic('medium');
    try {
      const { data, error } = await supabase.rpc('claim_daily_bonus');
      if (error) throw error;
      if (data?.success) {
        hapticNotify('success');
        openMonetagDirectLink();
        showToast('success', 'Streak Claimed!', `+${formatFCX(data.reward)} FCX earned!`);
        await Promise.all([load(), refreshProfile()]);
      } else {
        hapticNotify('warning');
        showToast('warning', 'Already Claimed', data?.error || 'Come back tomorrow!');
      }
    } catch {
      hapticNotify('error');
      showToast('error', 'Claim Failed', 'Please try again.');
    } finally {
      setClaimingStreak(false);
    }
  }

  if (!profile) return null;

  const streakDays = profile.streak_days ?? 0;
  const claimedToday = profile.last_bonus_date === new Date().toISOString().slice(0, 10);
  const streakDots = Array.from({ length: 7 }, (_, i) => i < (streakDays % 7 || (claimedToday ? 7 : 0)));

  return (
    <div className="min-h-[100dvh] bg-ink pb-28 font-sans text-muted">
      <AnimatePresence>
        {sidebarOpen && (
          <EarnSidebar
            profile={profile}
            currentView="tasks"
            onClose={() => setSidebarOpen(false)}
            onNavigate={onNavigate}
          />
        )}
      </AnimatePresence>

      {/* Header */}
      <div className="sticky top-0 z-40 flex items-center justify-between border-b border-cardLine bg-ink/95 px-4 py-3 backdrop-blur-xl">
        <button
          onClick={() => { haptic('light'); setSidebarOpen(true); }}
          className="flex h-11 w-11 items-center justify-center rounded-full border border-cardLine bg-card transition-transform active:scale-95"
        >
          <Menu size={18} color="white" />
        </button>

        <span className="text-lg font-extrabold tracking-tight text-white">FaucetX</span>

        <div className="flex items-center gap-2">
          <div className="flex items-center rounded-full border border-cardLine bg-card px-3 py-1.5">
             <FCXAmount amount={profile.wallet_balance} size={13} className="text-xs font-bold tracking-wide text-brand-cyan" />
          </div>
          <button
            onClick={() => { haptic('light'); onNavigate('notifications'); }}
            className="relative flex h-11 w-11 items-center justify-center rounded-full border border-cardLine bg-card transition-transform active:scale-95"
          >
            <Bell size={16} color="white" />
            {unreadCount > 0 && (
              <span className="absolute top-0 right-0 w-3 h-3 rounded-full bg-btn border-2 border-card" />
            )}
          </button>
        </div>
      </div>

      <div className="px-4 pt-6">
        {loading ? (
          <div className="space-y-4">
            <SkeletonCard lines={2} />
            <SkeletonCard lines={4} />
            <SkeletonCard lines={3} />
          </div>
        ) : (
          <>
            {/* Greeting */}
            <div className="mb-6">
              <h1 className="mb-1 text-xl font-bold text-white">
                {getGreeting()}, {profile.first_name || `@${profile.username}`}
              </h1>
              <p className="text-sm text-muted">Continue earning FCX from surveys, games and offerwalls.</p>
            </div>

            {/* Stats Grid */}
            <div className="grid grid-cols-2 gap-3 mb-8">
              {/* Today's Earnings */}
              <div className="bg-card border border-cardLine rounded-2xl p-4 flex flex-col justify-between">
                <div className="flex items-center gap-2 mb-3">
                  <TrendingUp size={16} color="var(--color-brand-cyan)" />
                  <span className="text-muted text-xs font-semibold">Today's Earnings</span>
                </div>
                <div className="flex items-end gap-1.5">
                   <FCXAmount amount={todayEarnings} size={18} className="text-white text-xl font-bold leading-none" symbolClassName="text-brand-violet text-[10px] font-bold" />
                </div>
              </div>
              {/* Available FCX */}
              <div className="bg-card border border-cardLine rounded-2xl p-4 flex flex-col justify-between">
                <div className="flex items-center gap-2 mb-3">
                  <Wallet size={16} color="var(--color-brand-cyan)" />
                  <span className="text-muted text-xs font-semibold">Available FCX</span>
                </div>
                <div className="flex items-end gap-1.5">
                   <FCXAmount amount={profile.wallet_balance} size={18} className="text-white text-xl font-bold leading-none" symbolClassName="text-brand-violet text-[10px] font-bold" />
                </div>
              </div>
              {/* Activities */}
              <div className="bg-card border border-cardLine rounded-2xl p-4 flex flex-col justify-between">
                <div className="flex items-center gap-2 mb-3">
                  <Activity size={16} color="var(--color-brand-cyan)" />
                  <span className="text-muted text-xs font-semibold">Activities</span>
                </div>
                <div className="flex items-end gap-1.5">
                  <span className="text-white text-xl font-bold leading-none">{todayActivities}</span>
                  <span className="text-muted text-[10px] font-semibold pb-0.5">done</span>
                </div>
              </div>
              {/* Daily Streak */}
              <div className="bg-card border border-cardLine rounded-2xl p-4 flex flex-col justify-between">
                <div className="flex items-center gap-2 mb-3">
                  <Flame size={16} color="var(--color-brand-cyan)" />
                  <span className="text-muted text-xs font-semibold">Daily Streak</span>
                </div>
                <div className="flex items-end gap-1.5">
                  <span className="text-white text-xl font-bold leading-none">{streakDays}</span>
                  <span className="text-muted text-[10px] font-semibold pb-0.5">days</span>
                </div>
              </div>
            </div>

            {/* Daily Rewards Section with Image */}
            <motion.div
              whileTap={{ scale: claimedToday ? 1 : 0.99 }}
              className="relative bg-card border border-cardLine rounded-2xl p-0 mb-8 overflow-hidden flex flex-col"
            >
              {/* Daily Rewards Image */}
              <div className="w-full aspect-[2/1] bg-cardRaised overflow-hidden">
                <img 
                  src="/earn-icons/daily-rewards-banner.png"
                  alt="Daily Rewards" 
                  className="w-full h-full object-cover"
                />
              </div>

              {/* Rewards Info Section */}
              <div className="p-5 flex flex-col gap-4">
                <div className="flex justify-between items-start">
                  <div>
                    <h3 className="text-white font-bold text-base mb-1">Daily Streak</h3>
                    <p className="text-muted text-xs">Maintain your streak for bonuses</p>
                  </div>
                  <div className="bg-ink border border-cardLine px-2.5 py-1 rounded-lg flex items-center gap-1.5">
                    <Flame size={14} color="var(--color-muted)" />
                    <span className="text-white font-bold text-xs">{streakDays}</span>
                  </div>
                </div>

                <div className="flex justify-between items-center gap-1.5">
                  {streakDots.map((filled, i) => (
                    <div key={i} className={`h-1.5 flex-1 rounded-full ${filled ? 'bg-btn' : 'bg-cardLine'}`} />
                  ))}
                </div>

                <button
                  onClick={claimStreak}
                  disabled={claimedToday || claimingStreak}
                  className={`w-full py-3 rounded-xl font-bold text-sm flex items-center justify-center transition-all ${
                    claimedToday
                      ? 'bg-ink border border-cardLine text-brand-cyan'
                      : 'bg-btn text-white hover:bg-btn active:scale-[0.98]'
                  }`}
                >
                  {claimedToday ? 'Claimed ✓' : claimingStreak ? 'Claiming...' : 'Claim'}
                </button>
              </div>
            </motion.div>

            {/* Continue Earning */}
            <div className="mb-8">
              <div className="flex items-center justify-between mb-3 px-1">
                <h3 className="text-white font-bold text-sm">Continue Earning</h3>
                <button
                  onClick={() => { haptic('light'); setShowAllEarn(v => !v); }}
                  className="flex items-center gap-1 text-brand-violet text-xs font-bold active:opacity-70 transition-opacity"
                >
                  {showAllEarn ? 'Show less' : 'View all'}
                  {showAllEarn ? <ChevronUp size={13} /> : <ChevronDown size={13} />}
                </button>
              </div>
              <div className="mb-3 grid gap-2">
                <button
                  type="button"
                  onClick={() => { haptic('light'); onNavigate('earn-tasks'); }}
                  className="flex min-h-12 items-center justify-center gap-2 rounded-xl bg-btn px-4 text-sm font-bold text-white transition active:scale-[0.98]"
                >
                  <ClipboardList size={16} /> Start Earning
                </button>
                <button
                  type="button"
                  onClick={() => { haptic('light'); onNavigate('view-post'); }}
                  className="flex min-h-12 items-center justify-center gap-2 rounded-xl border border-cardLine bg-card px-4 text-sm font-bold text-white transition hover:bg-cardRaised active:scale-[0.98]"
                >
                  <span aria-hidden="true">📃</span> View Post
                </button>
              </div>

              {/* Shared card renderer */}
              {(() => {
                const opts = showAllEarn ? EARN_OPTIONS : EARN_OPTIONS.slice(0, 4);
                const grid = (
                  <div className="grid grid-cols-2 gap-3">
                    {opts.map((opt, idx) => (
                      <motion.button
                        key={opt.id}
                        initial={{ opacity: 0, scale: 0.95 }}
                        animate={{ opacity: 1, scale: 1 }}
                        transition={{ delay: idx * 0.04 }}
                        whileTap={{ scale: opt.soon ? 1 : 0.96 }}
                        onClick={() => {
                          if (!opt.soon) { haptic('light'); onNavigate(opt.view as AppView); }
                        }}
                        className={`relative flex flex-col items-start overflow-hidden rounded-tile border border-cardLine bg-card text-left ${
                          opt.soon ? 'opacity-70 cursor-default' : 'cursor-pointer active:border-cardLine transition-colors'
                        }`}
                      >
                        {/* Full-bleed image */}
                        <div className="w-full aspect-square overflow-hidden bg-ink">
                          {opt.image
                            ? <img src={opt.image} alt={opt.title} className="w-full h-full object-cover" />
                            : <div className="flex h-full w-full items-center justify-center"><opt.icon size={28} className="text-brand-cyan" /></div>
                          }
                        </div>

                        {/* Name + reward row */}
                        <div className="w-full px-3 py-2.5">
                          <div className="flex items-center gap-1.5 flex-wrap mb-0.5">
                            <span className="text-sm font-bold leading-tight text-white">{opt.title}</span>
                            {opt.trending && todayEarnings > 0 && (
                              <span className="rounded-md border border-cardLine/30 bg-brand-violet/10 px-1.5 py-0.5 text-brand-violet"><Flame size={10} /></span>
                            )}
                            {opt.soon && (
                              <span className="bg-cardLine text-muted text-[9px] font-bold px-1.5 py-0.5 rounded-md leading-none">Soon</span>
                            )}
                          </div>
                          <span className={`text-xs font-bold ${opt.soon ? 'text-muted' : 'text-brand-violet'}`}>
                            {opt.rewardText} FCX
                          </span>
                        </div>
                      </motion.button>
                    ))}
                  </div>
                );
                return showAllEarn ? (
                  <AnimatePresence>
                    <motion.div
                      initial={{ opacity: 0, height: 0 }}
                      animate={{ opacity: 1, height: 'auto' }}
                      exit={{ opacity: 0, height: 0 }}
                      transition={{ duration: 0.22 }}
                      className="overflow-hidden"
                    >
                      {grid}
                    </motion.div>
                  </AnimatePresence>
                ) : grid;
              })()}
            </div>

            {/* Latest Tasks */}
            <div className="mb-8">
              <div className="flex justify-between items-center mb-3 px-1">
                <h3 className="text-white font-bold text-sm">Latest Tasks</h3>
              </div>
              {latestTasks.length > 0 ? (
                <div className="flex flex-col gap-3">
                  {latestTasks.map((task, idx) => {
                    const done = completions.has(task.id);
                    return (
                      <motion.button
                        key={task.id}
                        initial={{ opacity: 0, x: -10 }}
                        animate={{ opacity: 1, x: 0 }}
                        transition={{ delay: idx * 0.05 }}
                        whileTap={{ scale: 0.98 }}
                        onClick={() => { haptic('light'); onNavigate('earn-tasks'); }}
                        className="bg-card border border-cardLine rounded-2xl p-4 flex items-center gap-4 text-left active:bg-cardLine/50 transition-colors"
                      >
                        <div className="w-11 h-11 rounded-full bg-ink border border-cardLine flex items-center justify-center flex-shrink-0">
                          <TaskIcon type={task.task_type} done={done} />
                        </div>
                        <div className="flex-1 min-w-0">
                          <p className="text-white font-bold text-sm truncate mb-0.5">{task.title}</p>
                          <p className="text-muted text-xs capitalize">{task.task_type.replace('_', ' ')}</p>
                        </div>
                        <div className="flex flex-col items-end gap-1.5 flex-shrink-0 pl-2">
                          <FCXAmount amount={task.reward_amount} size={14} prefix="+" className="text-brand-violet font-bold text-sm" />
                          <ChevronRight size={14} color="var(--color-muted)" />
                        </div>
                      </motion.button>
                    );
                  })}
                </div>
              ) : (
                <div className="bg-card border border-cardLine rounded-2xl p-6 flex flex-col items-center justify-center text-center">
                  <p className="text-muted text-sm mb-4">No opportunities right now</p>
                  <button 
                    onClick={handleRefresh}
                    className="text-white text-xs font-bold border border-cardLine bg-ink px-4 py-2.5 rounded-xl active:scale-95 transition-transform flex items-center gap-2 hover:bg-card"
                  >
                    <RefreshCw size={14} className={refreshing ? 'animate-spin' : ''} />
                    Refresh
                  </button>
                </div>
              )}
            </div>

            {/* Recent Activity Placeholder */}
            <div className="bg-card border border-cardLine rounded-2xl p-4 flex items-center justify-between mb-4">
              <div className="flex items-center gap-3">
                <div className="w-9 h-9 rounded-full bg-ink border border-cardLine flex items-center justify-center">
                  <Activity size={14} color="var(--color-brand-cyan)" />
                </div>
                <span className="text-white text-sm font-bold">Recent Activity</span>
              </div>
              <button 
                onClick={() => { haptic('light'); onNavigate('rewards-history'); }}
                className="text-brand-violet text-xs font-bold py-1 px-2 active:opacity-70 transition-opacity"
              >
                View activity →
              </button>
            </div>
            
          </>
        )}
      </div>
    </div>
  );
}

function TaskIcon({ type, done }: { type: string; done: boolean }) {
  if (done) return <span className="text-brand-cyan text-lg font-bold">✓</span>;
  switch (type) {
    case 'visit':     return <ExternalLink size={18} color="var(--color-brand-cyan)" />;
    case 'join':      return <ListChecks size={18} color="var(--color-brand-cyan)" />;
    case 'follow':    return <Star size={18} color="var(--color-brand-cyan)" />;
    case 'subscribe': return <Zap size={18} color="var(--color-brand-cyan)" />;
    default:          return <ListChecks size={18} color="var(--color-brand-cyan)" />;
  }
}
