import { supabase } from './supabase';
import type { Profile, TaskSession, TaskDispute, Transaction } from './types';

// ─── User Analytics ───────────────────────────────────────────────────────────

export async function getUserStatistics() {
  const today = new Date();
  const sevenDaysAgo = new Date(today.getTime() - 7 * 24 * 60 * 60 * 1000);
  const thirtyDaysAgo = new Date(today.getTime() - 30 * 24 * 60 * 60 * 1000);
  const twentyFourHoursAgo = new Date(today.getTime() - 24 * 60 * 60 * 1000);

  const [
    allUsersRes,
    newUsersRes,
    verifiedUsersRes,
    suspendedUsersRes,
    activeNowRes,
    activeWeekRes,
    activeMonthRes,
  ] = await Promise.all([
    supabase.from('profiles').select('id, wallet_balance, total_earned, last_active_at', { count: 'exact' }),
    supabase
      .from('profiles')
      .select('id', { count: 'exact' })
      .gte('created_at', thirtyDaysAgo.toISOString()),
    supabase
      .from('profiles')
      .select('id', { count: 'exact' })
      .eq('is_verified', true),
    supabase
      .from('profiles')
      .select('id', { count: 'exact' })
      .eq('is_banned', true),
    supabase
      .from('profiles')
      .select('id', { count: 'exact' })
      .gte('last_active_at', twentyFourHoursAgo.toISOString()),
    supabase
      .from('profiles')
      .select('id', { count: 'exact' })
      .gte('last_active_at', sevenDaysAgo.toISOString()),
    supabase
      .from('profiles')
      .select('id', { count: 'exact' })
      .gte('last_active_at', thirtyDaysAgo.toISOString()),
  ]);

  const allUsers = (allUsersRes.data as Profile[]) ?? [];
  const totalFcxHeld = allUsers.reduce((sum, u) => sum + (u.wallet_balance || 0), 0);
  const pendingRewardsRes = await supabase
    .from('task_sessions')
    .select('reward_amount')
    .in('status', ['pending_review', 'verified']);
  const totalEarned = allUsers.reduce((sum, u) => sum + (u.total_earned || 0), 0);
  const pendingRewards = (pendingRewardsRes.data as { reward_amount?: number }[] ?? [])
    .reduce((sum, row) => sum + (row.reward_amount || 0), 0);

  return {
    total_users: allUsersRes.count ?? 0,
    active_now: activeNowRes.count ?? 0,
    active_24h: activeNowRes.count ?? 0,
    active_7d: activeWeekRes.count ?? 0,
    active_30d: activeMonthRes.count ?? 0,
    new_users: newUsersRes.count ?? 0,
    verified_users: verifiedUsersRes.count ?? 0,
    suspended_users: suspendedUsersRes.count ?? 0,
    total_fcx_held: totalFcxHeld,
    total_fcx_earned: totalEarned,
    total_usd_balance: totalFcxHeld * 0.001,
    pending_fcx_rewards: pendingRewards,
  };
}

export async function getUserActivityStats(userId: string, days: number = 30) {
  const fromDate = new Date(Date.now() - days * 24 * 60 * 60 * 1000).toISOString();

  const [
    tasksCompletedRes,
    tasksRejectedRes,
    adsWatchedRes,
    transactionsRes,
    swapsRes,
    withdrawalsRes,
    referralsRes,
    miningRes,
    disputesRes,
  ] = await Promise.all([
    supabase
      .from('task_completions')
      .select('id', { count: 'exact' })
      .eq('user_id', userId)
      .gte('created_at', fromDate),
    supabase
      .from('task_sessions')
      .select('id', { count: 'exact' })
      .eq('user_id', userId)
      .eq('status', 'verification_failed')
      .gte('created_at', fromDate),
    supabase
      .from('ad_views')
      .select('id, reward_amount', { count: 'exact' })
      .eq('user_id', userId)
      .eq('rewarded', true)
      .gte('created_at', fromDate),
    supabase
      .from('transactions')
      .select('amount', { count: 'exact' })
      .eq('user_id', userId)
      .gte('created_at', fromDate),
    supabase
      .from('swap_requests')
      .select('id', { count: 'exact' })
      .eq('user_id', userId)
      .eq('status', 'completed')
      .gte('created_at', fromDate),
    supabase
      .from('withdrawal_requests')
      .select('id', { count: 'exact' })
      .eq('user_id', userId)
      .in('status', ['approved', 'paid'])
      .gte('created_at', fromDate),
    supabase
      .from('referrals')
      .select('id', { count: 'exact' })
      .eq('referrer_id', userId)
      .eq('status', 'completed')
      .gte('created_at', fromDate),
    supabase
      .from('mining_sessions')
      .select('id', { count: 'exact' })
      .eq('user_id', userId)
      .in('status', ['completed', 'claimed'])
      .gte('created_at', fromDate),
    supabase
      .from('task_disputes')
      .select('id', { count: 'exact' })
      .eq('user_id', userId)
      .gte('created_at', fromDate),
  ]);

  const adsData = (adsWatchedRes.data as any[]) ?? [];
  const adsEarned = adsData.reduce((sum, ad) => sum + (ad.reward_amount || 0), 0);

  return {
    tasks_completed: tasksCompletedRes.count ?? 0,
    tasks_rejected: tasksRejectedRes.count ?? 0,
    ads_watched: adsWatchedRes.count ?? 0,
    ads_earned: adsEarned,
    total_transactions: transactionsRes.count ?? 0,
    swaps_completed: swapsRes.count ?? 0,
    withdrawals_completed: withdrawalsRes.count ?? 0,
    referrals_completed: referralsRes.count ?? 0,
    mining_sessions: miningRes.count ?? 0,
    disputes_filed: disputesRes.count ?? 0,
  };
}

export async function getDetailedUserProfile(userId: string) {
  const [
    profileRes,
    tasksRes,
    sessionsRes,
    transactionsRes,
    disputesRes,
    referralsRes,
    withdrawalsRes,
    swapsRes,
  ] = await Promise.all([
    supabase.from('profiles').select('*').eq('id', userId).single(),
    supabase
      .from('task_completions')
      .select('*, sponsored_tasks(id, title, reward_amount)')
      .eq('user_id', userId)
      .order('created_at', { ascending: false })
      .limit(10),
    supabase
      .from('task_sessions')
      .select('*')
      .eq('user_id', userId)
      .order('created_at', { ascending: false })
      .limit(20),
    supabase
      .from('transactions')
      .select('*')
      .eq('user_id', userId)
      .order('created_at', { ascending: false })
      .limit(50),
    supabase
      .from('task_disputes')
      .select('*')
      .eq('user_id', userId)
      .order('created_at', { ascending: false })
      .limit(10),
    supabase
      .from('referrals')
      .select('*')
      .eq('referrer_id', userId)
      .order('created_at', { ascending: false })
      .limit(20),
    supabase
      .from('withdrawal_requests')
      .select('*')
      .eq('user_id', userId)
      .order('created_at', { ascending: false })
      .limit(20),
    supabase
      .from('swap_requests')
      .select('*')
      .eq('user_id', userId)
      .order('created_at', { ascending: false })
      .limit(20),
  ]);

  return {
    profile: profileRes.data,
    tasks: tasksRes.data,
    sessions: sessionsRes.data,
    transactions: transactionsRes.data,
    disputes: disputesRes.data,
    referrals: referralsRes.data,
    withdrawals: withdrawalsRes.data,
    swaps: swapsRes.data,
  };
}

export async function getActivityTimeline(userId: string, limit: number = 50) {
  // Get all activity types and merge them into a single timeline
  const [
    tasksRes,
    sessionsRes,
    transactionsRes,
    disputesRes,
    withdrawalsRes,
    swapsRes,
  ] = await Promise.all([
    supabase
      .from('task_completions')
      .select('id, created_at, verified')
      .eq('user_id', userId)
      .order('created_at', { ascending: false }),
    supabase
      .from('task_sessions')
      .select('id, status, created_at, verified_at, rewarded_at')
      .eq('user_id', userId)
      .order('created_at', { ascending: false }),
    supabase
      .from('transactions')
      .select('id, type, amount, created_at')
      .eq('user_id', userId)
      .order('created_at', { ascending: false }),
    supabase
      .from('task_disputes')
      .select('id, status, created_at')
      .eq('user_id', userId)
      .order('created_at', { ascending: false }),
    supabase
      .from('withdrawal_requests')
      .select('id, status, created_at')
      .eq('user_id', userId)
      .order('created_at', { ascending: false }),
    supabase
      .from('swap_requests')
      .select('id, status, created_at')
      .eq('user_id', userId)
      .order('created_at', { ascending: false }),
  ]);

  // Merge and sort all events
  const events: any[] = [];

  (tasksRes.data || []).forEach((task: any) => {
    events.push({
      type: 'task_completed',
      timestamp: task.created_at,
      data: task,
    });
  });

  (sessionsRes.data || []).forEach((session: any) => {
    if (session.verified_at) {
      events.push({
        type: 'task_verified',
        timestamp: session.verified_at,
        data: session,
      });
    }
    if (session.rewarded_at) {
      events.push({
        type: 'reward_credited',
        timestamp: session.rewarded_at,
        data: session,
      });
    }
  });

  (transactionsRes.data || []).forEach((tx: any) => {
    events.push({
      type: `transaction_${tx.type}`,
      timestamp: tx.created_at,
      data: tx,
    });
  });

  (disputesRes.data || []).forEach((dispute: any) => {
    events.push({
      type: 'dispute_filed',
      timestamp: dispute.created_at,
      data: dispute,
    });
  });

  (withdrawalsRes.data || []).forEach((wd: any) => {
    events.push({
      type: 'withdrawal_requested',
      timestamp: wd.created_at,
      data: wd,
    });
  });

  (swapsRes.data || []).forEach((swap: any) => {
    events.push({
      type: 'swap_completed',
      timestamp: swap.created_at,
      data: swap,
    });
  });

  return events
    .sort((a, b) => new Date(b.timestamp).getTime() - new Date(a.timestamp).getTime())
    .slice(0, limit);
}

export async function getRiskSignals(userId: string) {
  const now = new Date();
  const lastHour = new Date(now.getTime() - 60 * 60 * 1000).toISOString();
  const lastDay = new Date(now.getTime() - 24 * 60 * 60 * 1000).toISOString();
  const lastWeek = new Date(now.getTime() - 7 * 24 * 60 * 60 * 1000).toISOString();

  const [
    rapidTasksRes,
    failedVerificationsRes,
    multipleDisputesRes,
    largeWithdrawalRes,
    suspiciousSwapRes,
  ] = await Promise.all([
    supabase
      .from('task_completions')
      .select('id', { count: 'exact' })
      .eq('user_id', userId)
      .gte('created_at', lastHour),
    supabase
      .from('task_sessions')
      .select('id', { count: 'exact' })
      .eq('user_id', userId)
      .eq('status', 'verification_failed')
      .gte('created_at', lastDay),
    supabase
      .from('task_disputes')
      .select('id', { count: 'exact' })
      .eq('user_id', userId)
      .gte('created_at', lastWeek),
    supabase
      .from('withdrawal_requests')
      .select('amount_fcx')
      .eq('user_id', userId)
      .in('status', ['pending', 'approved'])
      .order('created_at', { ascending: false })
      .limit(1),
    supabase
      .from('swap_requests')
      .select('fcx_amount')
      .eq('user_id', userId)
      .eq('status', 'pending')
      .order('created_at', { ascending: false })
      .limit(1),
  ]);

  const signals: string[] = [];

  if ((rapidTasksRes.count ?? 0) > 5) {
    signals.push('Rapid task completion in last hour');
  }

  if ((failedVerificationsRes.count ?? 0) > 3) {
    signals.push('Multiple failed verification attempts');
  }

  if ((multipleDisputesRes.count ?? 0) > 2) {
    signals.push('Multiple disputes filed recently');
  }

  const largeWithdrawal = (largeWithdrawalRes.data?.[0]?.amount_fcx ?? 0) as number;
  if (largeWithdrawal > 10000) {
    signals.push('Unusually large withdrawal pending');
  }

  const largeSwap = (suspiciousSwapRes.data?.[0]?.fcx_amount ?? 0) as number;
  if (largeSwap > 5000) {
    signals.push('Unusual swap amount pending');
  }

  return signals;
}

export async function getUserRisk(userId: string) {
  const { data, error } = await supabase.rpc('get_admin_user_risk', { p_user_id: userId });
  if (error) throw error;
  return data as {
    score: number;
    level: string;
    reasons: Array<{ code: string; detail: string }>;
    created_at: string;
    failed_verifications: number;
    related_accounts: Array<{ user_id: string; telegram_id: number; created_at: string; score: number }>;
    shared_device_count: number;
    shared_ip_count: number;
    referral_count: number;
    withdrawal_risk_count: number;
  };
}

export async function getUserActivityOverTime(days: number = 30) {
  // Aggregate daily activity
  const dates: Record<string, any> = {};

  for (let i = 0; i < days; i++) {
    const date = new Date(Date.now() - (days - i) * 24 * 60 * 60 * 1000)
      .toISOString()
      .split('T')[0];
    dates[date] = {
      date,
      tasks: 0,
      ads: 0,
      users_active: 0,
      transactions: 0,
    };
  }

  const fromDate = new Date(Date.now() - days * 24 * 60 * 60 * 1000).toISOString();

  const [tasksRes, adsRes, profilesRes, txRes] = await Promise.all([
    supabase
      .from('task_completions')
      .select('created_at')
      .gte('created_at', fromDate),
    supabase
      .from('ad_views')
      .select('created_at')
      .gte('created_at', fromDate),
    supabase
      .from('profiles')
      .select('last_active_at')
      .gte('last_active_at', fromDate),
    supabase
      .from('transactions')
      .select('created_at')
      .gte('created_at', fromDate),
  ]);

  (tasksRes.data || []).forEach((task: any) => {
    const date = task.created_at.split('T')[0];
    if (dates[date]) dates[date].tasks += 1;
  });

  (adsRes.data || []).forEach((ad: any) => {
    const date = ad.created_at.split('T')[0];
    if (dates[date]) dates[date].ads += 1;
  });

  (profilesRes.data || []).forEach((profile: any) => {
    if (!profile.last_active_at) return;
    const date = profile.last_active_at.split('T')[0];
    if (dates[date]) dates[date].users_active += 1;
  });

  (txRes.data || []).forEach((tx: any) => {
    const date = tx.created_at.split('T')[0];
    if (dates[date]) dates[date].transactions += 1;
  });

  return Object.values(dates);
}
