import { useEffect, useState, useCallback } from 'react';
import { ArrowLeft, Wallet, Plus, Megaphone, TrendingUp, Eye, MousePointerClick, CheckCircle2, CheckCircle, Clock, Building2, ListChecks, ChevronDown, Send, Users, X, Trash2 } from 'lucide-react';
import { useAuth } from '../lib/auth';
import { supabase } from '../lib/supabase';
import { formatUSD, formatUSDPricing, timeAgo } from '../lib/format';
import { FCXAmount } from '../components/FCXAmount';
import { apiUrl } from '../lib/apiBase';
import { haptic, hapticNotify } from '../lib/telegram';
import { GlassCard, StatCard, Badge, ProgressBar, EmptyState, SectionHeader } from '../components/ui';
import { SkeletonList } from '../components/ui/Skeleton';
import { Modal, showToast } from '../components/ui/Toast';
import { TaskEditorScreen } from './TaskEditorScreen';
import { PostAdCampaignEditor } from './PostAdCampaignEditor';
import { TelegramChannelCampaignEditor } from './TelegramChannelCampaignEditor';
import { getTaskBanner } from '../lib/tasks';
import type { AppView, Advertiser, Campaign, AdvertiserDeposit, CampaignEvent, SponsoredTask } from '../lib/types';

export function AdvertiserScreen({ onNavigate }: { onNavigate: (v: AppView) => void }) {
  const { profile, settings } = useAuth();
  const [advertiser, setAdvertiser] = useState<Advertiser | null>(null);
  const [campaigns, setCampaigns] = useState<Campaign[]>([]);
  const [deposits, setDeposits] = useState<AdvertiserDeposit[]>([]);
  const [events, setEvents] = useState<CampaignEvent[]>([]);
  const [loading, setLoading] = useState(true);
  const [tab, setTab] = useState<'overview' | 'deposit' | 'campaigns' | 'tasks' | 'analytics'>('overview');
  const [showCreateCampaign, setShowCreateCampaign] = useState(false);
  const [showRegister, setShowRegister] = useState(false);
  const [showTaskEditor, setShowTaskEditor] = useState(false);
  const [showPostAdEditor, setShowPostAdEditor] = useState(false);
  const [telegramCampaignEditorType, setTelegramCampaignEditorType] = useState<'channel' | 'group' | 'bot' | null>(null);
  const [selectedTask, setSelectedTask] = useState<SponsoredTask | null>(null);
  const [tasks, setTasks] = useState<SponsoredTask[]>([]);
  const [channelCampaigns, setChannelCampaigns] = useState<Record<string, {
    budget_usd: number;
    reserved_budget_usd: number;
    spent_usd: number;
    released_usd: number;
    retention_hours: number;
    retention_required?: boolean;
    rejection_reason: string | null;
    pricing_snapshot: Record<string, unknown> | null;
  }>>({});

  const load = useCallback(async () => {
    if (!profile) return;
    const { data: adv } = await supabase
      .from('advertisers')
      .select('*')
      .eq('user_id', profile.id)
      .maybeSingle();
    setAdvertiser(adv as Advertiser | null);

    if (adv) {
      const [campRes, depRes, evtRes, taskRes] = await Promise.all([
        supabase.from('campaigns').select('*').eq('advertiser_id', adv.id).order('created_at', { ascending: false }),
        supabase.from('advertiser_deposits').select('*').eq('advertiser_id', adv.id).order('created_at', { ascending: false }),
        supabase.from('campaign_events').select('*').in('campaign_id',
          (await supabase.from('campaigns').select('id').eq('advertiser_id', adv.id)).data?.map((c) => c.id) ?? []
        ).order('created_at', { ascending: false }).limit(20),
        supabase.from('sponsored_tasks').select('*').eq('advertiser_id', adv.id).order('created_at', { ascending: false }),
      ]);
      setCampaigns((campRes.data as Campaign[]) ?? []);
      setDeposits((depRes.data as AdvertiserDeposit[]) ?? []);
      setEvents((evtRes.data as CampaignEvent[]) ?? []);
      const loadedTasks = (taskRes.data as SponsoredTask[]) ?? [];
      setTasks(loadedTasks);
      const channelTaskIds = loadedTasks
        .filter((task) => task.task_config?.channel_campaign?.version === 1)
        .map((task) => task.id);
      if (channelTaskIds.length) {
        const { data: channelData, error: channelError } = await supabase
          .from('telegram_channel_campaigns')
          .select('task_id,budget_usd,reserved_budget_usd,spent_usd,released_usd,retention_hours,retention_required,rejection_reason,pricing_snapshot')
          .in('task_id', channelTaskIds);
        if (channelError) {
          showToast('error', 'Campaign accounting unavailable', channelError.message);
          setChannelCampaigns({});
        } else {
          setChannelCampaigns(Object.fromEntries((channelData ?? []).map((item) => [
            item.task_id,
            {
              budget_usd: Number(item.budget_usd),
              reserved_budget_usd: Number(item.reserved_budget_usd),
              spent_usd: Number(item.spent_usd),
              released_usd: Number(item.released_usd),
              retention_hours: item.retention_hours,
              retention_required: item.retention_required,
              rejection_reason: item.rejection_reason,
              pricing_snapshot: item.pricing_snapshot as Record<string, unknown> | null,
            },
          ])));
        }
      } else {
        setChannelCampaigns({});
      }
    }
    setLoading(false);
  }, [profile]);

  useEffect(() => {
    load();
  }, [load]);

  useEffect(() => {
    if (advertiser && new URLSearchParams(window.location.search).get('view') === 'post-ad') {
      setShowPostAdEditor(true);
      const currentUrl = new URL(window.location.href);
      currentUrl.searchParams.delete('view');
      window.history.replaceState(window.history.state, '', currentUrl);
    }
  }, [advertiser]);

  async function registerAdvertiser(company: string, email: string) {
    if (!profile) return;
    haptic('medium');
    try {
      const { data, error } = await supabase
        .from('advertisers')
        .insert({ user_id: profile.id, company_name: company, contact_email: email, status: 'active' })
        .select('*')
        .single();
      if (error) throw error;
      setAdvertiser(data as Advertiser);
      hapticNotify('success');
      showToast('success', 'Registered!', 'Your advertiser account is active.');
      setShowRegister(false);
      await load();
    } catch {
      hapticNotify('error');
      showToast('error', 'Registration Failed', 'Please try again.');
    }
  }

  async function createCampaign(name: string, budget: number, reward: number, url: string, actionType: string) {
    if (!advertiser) return;
    haptic('medium');
    try {
      const { error } = await supabase.from('campaigns').insert({
        advertiser_id: advertiser.id,
        name,
        budget,
        reward_per_action: reward,
        action_type: actionType,
        target_url: url,
        status: 'draft',
      });
      if (error) throw error;
      hapticNotify('success');
      showToast('success', 'Campaign Created', 'Your campaign is saved as draft.');
      setShowCreateCampaign(false);
      await load();
    } catch {
      hapticNotify('error');
      showToast('error', 'Failed', 'Could not create campaign.');
    }
  }

  async function toggleCampaign(campaign: Campaign) {
    haptic('light');
    const newStatus = campaign.status === 'active' ? 'paused' : 'active';
    await supabase.from('campaigns').update({ status: newStatus }).eq('id', campaign.id);
    await load();
    showToast('info', 'Campaign Updated', `Campaign is now ${newStatus}.`);
  }

  async function deleteTask(task: SponsoredTask) {
    if (!window.confirm(`Delete "${task.title}"?\n\nThis permanently removes the task and any completion records.`)) return;
    haptic('medium');
    const { error } = await supabase.from('sponsored_tasks').delete().eq('id', task.id);
    if (error) {
      hapticNotify('error');
      showToast('error', 'Delete failed', error.message);
      return;
    }
    setTasks((current) => current.filter((item) => item.id !== task.id));
    hapticNotify('success');
    showToast('success', 'Task deleted', 'The sponsored task was permanently removed.');
  }

  async function requestDeposit(amount: number, method: string, payCurrency?: string): Promise<Record<string, unknown> | null> {
    if (!advertiser) return null;
    haptic('medium');
    try {
      const session = (await supabase.auth.getSession()).data.session;
      if (!session) throw new Error('Not authenticated');
      const response = await fetch(apiUrl('/api/advertiser/deposit'), {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Authorization: `Bearer ${session.access_token}`,
        },
        body: JSON.stringify({ amount, paymentMethod: method, payCurrency }),
      });
      const data = await response.json();
      if (response.status === 429 && data.locked) {
        hapticNotify('warning');
        showToast('warning', 'Address still active', data.error || 'Wait for the current address lock to expire.');
        return data;
      }
      if (!response.ok || data.error) throw new Error(data.error || 'Deposit failed');
      hapticNotify('success');
      showToast('success', 'Deposit Address Ready', 'Scan the QR code or copy the address to send crypto.');
      await load();
      return data;
    } catch (err) {
      hapticNotify('error');
      showToast('error', 'Deposit Failed', err instanceof Error ? err.message : 'Please try again.');
      return null;
    }
  }

  if (loading) return <SkeletonList count={4} />;

  if (!advertiser) {
    return (
      <div className="space-y-6 pb-4">
        <button onClick={() => onNavigate('profile')} className="w-10 h-10 rounded-full bg-white/5 border border-white/10 flex items-center justify-center active:scale-95 transition-all text-white">
          <ArrowLeft className="w-5 h-5" />
        </button>
        <div className="text-center py-10 px-4">
          <div className="w-24 h-24 mx-auto mb-6 rounded-full bg-brand-success/10 flex items-center justify-center border-2 border-brand-success/35 ">
            <Building2 className="w-10 h-10 text-brand-success" />
          </div>
          <h1 className="text-3xl font-extrabold text-white mb-3 tracking-tight">Business Dashboard</h1>
          <p className="text-base text-muted max-w-sm mx-auto mb-8 font-medium leading-relaxed">
            Create high-converting reward campaigns and reach an active Web3 audience instantly.
          </p>
          <button onClick={() => setShowRegister(true)} className="w-full py-4 rounded-xl bg-brand-success/15 text-white font-bold text-lg active:scale-95 transition-all  ">
            Create Advertiser Account
          </button>
        </div>
        <RegisterModal open={showRegister} onClose={() => setShowRegister(false)} onRegister={registerAdvertiser} />
      </div>
    );
  }

  if (telegramCampaignEditorType) {
    return (
      <TelegramChannelCampaignEditor
        advertiser={advertiser}
        settings={settings}
        campaignType={telegramCampaignEditorType}
        onBack={() => setTelegramCampaignEditorType(null)}
        onSaved={() => { setTelegramCampaignEditorType(null); void load(); }}
      />
    );
  }

  const tabs = [
    { key: 'overview' as const, label: 'Overview' },
    { key: 'campaigns' as const, label: 'Campaigns' },
    { key: 'tasks' as const, label: 'Tasks' },
    { key: 'deposit' as const, label: 'Add Funds' },
    { key: 'analytics' as const, label: 'Data' },
  ];

  return (
    <div className="space-y-5 pb-4">
      <div className="flex items-center gap-4">
        <button onClick={() => onNavigate('profile')} className="w-10 h-10 rounded-full bg-white/5 border border-white/10 flex items-center justify-center active:scale-95 transition-all text-white">
          <ArrowLeft className="w-5 h-5" />
        </button>
        <div>
          <h1 className="text-xl font-bold text-white tracking-tight">Ad Manager</h1>
          <p className="text-sm font-bold text-muted uppercase tracking-widest">{advertiser.company_name}</p>
        </div>
      </div>

      {/* Modern Pill Tabs */}
      <div className="flex gap-2 overflow-x-auto pb-2 scrollbar-hide -mx-4 px-4">
        {tabs.map((t) => (
          <button
            key={t.key}
            onClick={() => { haptic('light'); setTab(t.key); }}
            className={`px-5 py-2.5 rounded-full text-sm font-bold capitalize transition-all whitespace-nowrap border ${
              tab === t.key 
                ? 'bg-brand-success/15 border-brand-success/35 text-white'
                : 'bg-white/5 border-white/10 text-muted hover:bg-white/10'
            }`}
          >
            {t.label}
          </button>
        ))}
      </div>

      {tab === 'overview' && (
        <div className="space-y-4">
          <div className="relative overflow-hidden rounded-[24px]  from-success-600 to-success-500 p-6   text-white">
            <div className="absolute top-0 right-0 w-48 h-48 bg-white/20 rounded-full blur-3xl pointer-events-none mix-blend-overlay" />
            <p className="text-xs font-bold uppercase tracking-widest opacity-80 mb-2">Available Budget</p>
            <div className="flex items-baseline gap-2 mb-4">
              <span className="text-4xl font-extrabold tracking-tight">{formatUSD(advertiser.wallet_balance)}</span>
            </div>
            <button onClick={() => setTab('deposit')} className="w-full py-3 rounded-xl bg-white text-brand-success font-bold flex items-center justify-center gap-2 active:scale-95 transition-transform">
              <Plus className="w-5 h-5" /> Add Funds
            </button>
          </div>

          <div className="grid grid-cols-2 gap-3">
            <StatCard icon={<Megaphone className="w-5 h-5" />} label="Campaigns" value={campaigns.length.toString()} color="fcx" />
            <StatCard icon={<TrendingUp className="w-5 h-5" />} label="Total Spent" value={formatUSD(advertiser.total_spent)} color="accent" />
            <StatCard icon={<Eye className="w-5 h-5" />} label="Impressions" value={campaigns.reduce((s, c) => s + c.impressions, 0).toString()} color="success" />
            <StatCard icon={<CheckCircle2 className="w-5 h-5" />} label="Conversions" value={campaigns.reduce((s, c) => s + c.completions, 0).toString()} color="warning" />
          </div>
        </div>
      )}

      {tab === 'deposit' && (
        <DepositTab advertiser={advertiser} deposits={deposits} settings={settings} onDeposit={requestDeposit} />
      )}

      {tab === 'campaigns' && (
        <div className="space-y-4">
          <button onClick={() => setShowPostAdEditor(true)} className="w-full rounded-xl border border-brand-violet/25 bg-brand-violet/10 py-4 font-bold text-white transition-transform active:scale-95">
            <Eye className="mr-2 inline h-5 w-5" /> Create Post Ad
          </button>
          <button onClick={() => setTelegramCampaignEditorType('channel')} className="w-full rounded-xl border border-brand-success/25 bg-brand-success/10 py-4 font-bold text-white transition-transform active:scale-95">
            <Send className="mr-2 inline h-5 w-5" /> Create Telegram Channel Campaign
          </button>
          <button onClick={() => setTelegramCampaignEditorType('group')} className="w-full rounded-xl border border-brand-success/25 bg-brand-success/10 py-4 font-bold text-white transition-transform active:scale-95">
            <Users className="mr-2 inline h-5 w-5" /> Create Telegram Group Campaign
          </button>
          <button onClick={() => setTelegramCampaignEditorType('bot')} className="w-full rounded-xl border border-brand-success/25 bg-brand-success/10 py-4 font-bold text-white transition-transform active:scale-95">
            <Send className="mr-2 inline h-5 w-5" /> Create Telegram Bot Campaign
          </button>
          <button onClick={() => setShowCreateCampaign(true)} className="w-full py-4 rounded-xl bg-brand-success/15 text-white font-bold flex items-center justify-center gap-2 active:scale-95 transition-transform  ">
            <Plus className="w-5 h-5" /> New Campaign
          </button>
          {campaigns.filter((campaign) => campaign.post_ad_reward_fcx == null).length === 0 ? (
            <EmptyState icon={<Megaphone className="w-8 h-8" />} title="No Campaigns" message="Create your first campaign." />
          ) : (
            <div className="space-y-3">
              {campaigns.filter((campaign) => campaign.post_ad_reward_fcx == null).map((camp) => (
                <CampaignCard key={camp.id} campaign={camp} onToggle={() => toggleCampaign(camp)} />
              ))}
            </div>
          )}
        </div>
      )}

      {tab === 'analytics' && (
        <div className="space-y-4">
          <div className="grid grid-cols-3 gap-2">
            <div className="glass-card-dark p-3 flex flex-col items-center justify-center text-center">
              <span className="text-xl font-extrabold text-brand-cyan">{campaigns.reduce((s, c) => s + c.impressions, 0)}</span>
              <span className="text-[10px] font-bold text-muted uppercase mt-1">Views</span>
            </div>
            <div className="glass-card-dark p-3 flex flex-col items-center justify-center text-center">
              <span className="text-xl font-extrabold text-brand-violet">{campaigns.reduce((s, c) => s + c.clicks, 0)}</span>
              <span className="text-[10px] font-bold text-muted uppercase mt-1">Clicks</span>
            </div>
            <div className="glass-card-dark p-3 flex flex-col items-center justify-center text-center">
              <span className="text-xl font-extrabold text-brand-success">{campaigns.reduce((s, c) => s + c.completions, 0)}</span>
              <span className="text-[10px] font-bold text-muted uppercase mt-1">Conv</span>
            </div>
          </div>
          <div>
            <h3 className="text-lg font-bold text-white mb-3">Event Feed</h3>
            {events.length === 0 ? (
              <GlassCard className="text-center py-6"><p className="text-sm text-muted">No events yet</p></GlassCard>
            ) : (
              <div className="space-y-2">
                {events.map((evt) => (
                  <GlassCard key={evt.id} className="flex items-center gap-4 py-3 px-4">
                    <div className={`w-10 h-10 rounded-full flex items-center justify-center border ${
                      evt.event_type === 'complete' ? 'bg-brand-success/10 border-brand-success/35 text-brand-success' :
                      evt.event_type === 'click' ? 'bg-brand-violet/15 border-violetLine text-brand-violet' :
                      'bg-brand-violet/15 border-cardLine text-brand-violet'
                    }`}>
                      {evt.event_type === 'complete' ? <CheckCircle2 className="w-5 h-5" /> :
                       evt.event_type === 'click' ? <MousePointerClick className="w-5 h-5" /> :
                       <Eye className="w-5 h-5" />}
                    </div>
                    <div className="flex-1">
                      <p className="text-sm font-bold text-white capitalize">{evt.event_type}</p>
                      <p className="text-xs font-medium text-muted">{timeAgo(evt.created_at)}</p>
                    </div>
                  </GlassCard>
                ))}
              </div>
            )}
          </div>
        </div>
      )}

      {tab === 'tasks' && (
        <div className="space-y-4">
          <button onClick={() => setShowPostAdEditor(true)} className="w-full rounded-xl border border-brand-violet/25 bg-brand-violet/10 py-4 font-bold text-white transition-transform active:scale-95">
            <Eye className="mr-2 inline h-5 w-5" /> New Post Ad
          </button>
          <button onClick={() => { setSelectedTask(null); setShowTaskEditor(true); }} className="w-full py-4 rounded-xl bg-brand-success/15 text-white font-bold flex items-center justify-center gap-2 active:scale-95 transition-transform  ">
            <Plus className="w-5 h-5" /> New Task
          </button>
          {tasks.length === 0 ? (
            <EmptyState icon={<ListChecks className="w-8 h-8" />} title="No Tasks" message="Create tasks to reward users." />
          ) : (
            <div className="space-y-3">
              {tasks.map((task) => (
                <TaskCard
                  key={task.id}
                  task={task}
                  channelCampaign={channelCampaigns[task.id]}
                  postCampaign={campaigns.find((campaign) => campaign.id === task.campaign_id)}
                  onEdit={() => { setSelectedTask(task); setShowTaskEditor(true); }}
                  onDelete={() => deleteTask(task)}
                />
              ))}
            </div>
          )}
        </div>
      )}

      {showTaskEditor && advertiser && (
        <div className="fixed inset-0 z-[60] bg-app overflow-y-auto p-4 animate-fade-in">
          <TaskEditorScreen
            advertiser={advertiser}
            task={selectedTask ?? undefined}
            onBack={() => { setShowTaskEditor(false); setSelectedTask(null); }}
            onSaved={() => { setShowTaskEditor(false); setSelectedTask(null); load(); }}
          />
        </div>
      )}
      {showPostAdEditor && advertiser && (
        <div className="fixed inset-0 z-[70] overflow-y-auto bg-ink animate-fade-in">
          <PostAdCampaignEditor
            advertiser={advertiser}
            settings={settings}
            onBack={() => setShowPostAdEditor(false)}
            onSaved={() => { setShowPostAdEditor(false); void load(); }}
          />
        </div>
      )}

      <CreateCampaignModal open={showCreateCampaign} onClose={() => setShowCreateCampaign(false)} onCreate={createCampaign} />
    </div>
  );
}

type AssetCategory = 'crypto' | 'stablecoin';

interface CryptoAsset {
  code: string;      // NOWPayments pay_currency code
  symbol: string;    // Display symbol
  label: string;
  network?: string;  // Display network for stablecoins
}

const CRYPTO_ASSETS: CryptoAsset[] = [
  { code: 'btc', symbol: 'BTC', label: 'Bitcoin' },
  { code: 'eth', symbol: 'ETH', label: 'Ethereum' },
  { code: 'ltc', symbol: 'LTC', label: 'Litecoin' },
  { code: 'bch', symbol: 'BCH', label: 'Bitcoin Cash' },
  { code: 'xrp', symbol: 'XRP', label: 'Ripple' },
  { code: 'doge', symbol: 'DOGE', label: 'Dogecoin' },
  { code: 'trx', symbol: 'TRX', label: 'Tron' },
  { code: 'bnb', symbol: 'BNB', label: 'Binance Coin' },
  { code: 'sol', symbol: 'SOL', label: 'Solana' },
  { code: 'ada', symbol: 'ADA', label: 'Cardano' },
  { code: 'matic', symbol: 'MATIC', label: 'Polygon' },
];

const STABLECOIN_ASSETS: CryptoAsset[] = [
  { code: 'usdttrc20', symbol: 'USDT', label: 'Tether', network: 'TRC20' },
  { code: 'usdterc20', symbol: 'USDT', label: 'Tether', network: 'ERC20' },
  { code: 'usdtbep20', symbol: 'USDT', label: 'Tether', network: 'BEP20' },
  { code: 'usdctrc20', symbol: 'USDC', label: 'USD Coin', network: 'TRC20' },
  { code: 'usdcerc20', symbol: 'USDC', label: 'USD Coin', network: 'ERC20' },
  { code: 'dai', symbol: 'DAI', label: 'Dai', network: 'ERC20' },
];

const DEPOSIT_ADDRESS_LOCK_MS = 15 * 60 * 1000;

function formatCurrencyDisplay(asset: CryptoAsset): string {
  return asset.network ? `${asset.symbol} (${asset.network})` : asset.symbol;
}

function displayCurrencyForCode(code: unknown): string {
  const normalized = String(code ?? '').toLowerCase();
  const asset = [...CRYPTO_ASSETS, ...STABLECOIN_ASSETS].find((item) => item.code === normalized);
  return asset ? formatCurrencyDisplay(asset) : normalized.toUpperCase();
}

function DepositTab({ advertiser, deposits, settings, onDeposit }: any) {
  const [amount, setAmount] = useState('');
  const [category, setCategory] = useState<AssetCategory>('stablecoin');
  const [selectedAsset, setSelectedAsset] = useState<CryptoAsset>(STABLECOIN_ASSETS[0]);
  const [depositing, setDepositing] = useState(false);
  const [activeDeposit, setActiveDeposit] = useState<Record<string, unknown> | null>(null);
  const [dismissedDepositId, setDismissedDepositId] = useState<string | null>(null);
  const [copied, setCopied] = useState(false);
  const [copiedAmount, setCopiedAmount] = useState(false);
  const [pending, setPending] = useState(false);
  const [lockSecondsRemaining, setLockSecondsRemaining] = useState(0);

  const assetOptions = category === 'crypto' ? CRYPTO_ASSETS : STABLECOIN_ASSETS;
  const minDeposit = settings?.min_deposit_usd ?? 5;

  // Reset selected asset when category changes
  useEffect(() => {
    setSelectedAsset(assetOptions[0]);
  }, [category]);

  useEffect(() => {
    if (activeDeposit) return;
    const latestLockedDeposit = (deposits as AdvertiserDeposit[]).find((deposit) => {
      if (deposit.payment_method !== 'crypto' || !deposit.pay_address) return false;
      const metadata = deposit.metadata ?? {};
      const storedExpiry = Date.parse(String(metadata.lock_expires_at ?? ''));
      const fallbackExpiry = Date.parse(deposit.created_at) + DEPOSIT_ADDRESS_LOCK_MS;
      const lockExpiry = Number.isFinite(storedExpiry) ? storedExpiry : fallbackExpiry;
      return lockExpiry > Date.now();
    });
    if (!latestLockedDeposit) return;

    const metadata = latestLockedDeposit.metadata ?? {};
    const storedExpiry = Date.parse(String(metadata.lock_expires_at ?? ''));
    const fallbackExpiry = Date.parse(latestLockedDeposit.created_at) + DEPOSIT_ADDRESS_LOCK_MS;
    const lockExpiresAt = new Date(Number.isFinite(storedExpiry) ? storedExpiry : fallbackExpiry).toISOString();
    setActiveDeposit({
      deposit_id: latestLockedDeposit.id,
      amount_usd: latestLockedDeposit.amount_usd,
      payment_method: latestLockedDeposit.payment_method,
      pay_address: latestLockedDeposit.pay_address,
      pay_amount: metadata.pay_amount ?? null,
      pay_currency: latestLockedDeposit.pay_currency,
      qr_code: metadata.qr_code ?? null,
      status: latestLockedDeposit.status,
      lock_expires_at: lockExpiresAt,
      display_currency: displayCurrencyForCode(latestLockedDeposit.pay_currency),
    });
    setPending(latestLockedDeposit.status === 'pending');
  }, [activeDeposit, deposits]);

  useEffect(() => {
    const lockExpiresAt = Date.parse(String(activeDeposit?.lock_expires_at ?? ''));
    if (!Number.isFinite(lockExpiresAt)) {
      setLockSecondsRemaining(0);
      return;
    }

    const updateCountdown = () => {
      setLockSecondsRemaining(Math.max(0, Math.ceil((lockExpiresAt - Date.now()) / 1000)));
    };
    updateCountdown();
    const interval = setInterval(updateCountdown, 1000);
    return () => clearInterval(interval);
  }, [activeDeposit?.lock_expires_at]);

  // Poll for deposit confirmation
  useEffect(() => {
    if (!activeDeposit?.deposit_id || activeDeposit.status === 'confirmed' || activeDeposit.status === 'failed') return;
    const id = activeDeposit.deposit_id as string;
    const interval = setInterval(async () => {
      const { data } = await supabase
        .from('advertiser_deposits')
        .select('status')
        .eq('id', id)
        .single();
      const status = (data as any)?.status;
      if (status === 'confirmed') {
        setPending(false);
        setActiveDeposit((prev) => ({ ...prev!, status: 'confirmed' }));
        hapticNotify('success');
        showToast('success', 'Deposit Confirmed', 'Your ad wallet has been credited.');
        clearInterval(interval);
      } else if (status === 'failed') {
        setPending(false);
        setActiveDeposit((prev) => ({ ...prev!, status: 'failed' }));
        showToast('error', 'Deposit Failed', 'The payment was not completed.');
        clearInterval(interval);
      }
    }, 5000);
    return () => clearInterval(interval);
  }, [activeDeposit?.deposit_id, activeDeposit?.status]);

  async function handleDeposit() {
    const amt = parseFloat(amount) || 0;
    if (amt < minDeposit) {
      showToast('warning', 'Below Minimum', `Minimum deposit is $${minDeposit}.`);
      return;
    }
    setDepositing(true);
    const result = await onDeposit(amt, 'crypto', selectedAsset.code);
    setDepositing(false);
    if (result) {
      setActiveDeposit({
        ...result,
        display_currency: displayCurrencyForCode(result.pay_currency ?? selectedAsset.code),
      });
      setPending(result.status ? result.status === 'pending' : true);
    }
  }

  function copyAddress() {
    const addr = activeDeposit?.pay_address as string;
    if (!addr) return;
    navigator.clipboard.writeText(addr);
    setCopied(true);
    haptic('light');
    showToast('success', 'Copied', 'Deposit address copied to clipboard');
    setTimeout(() => setCopied(false), 2500);
  }

  function copyAmount() {
    const amt = activeDeposit?.pay_amount;
    if (!amt) return;
    navigator.clipboard.writeText(String(amt));
    setCopiedAmount(true);
    haptic('light');
    setTimeout(() => setCopiedAmount(false), 2500);
  }

  const displayCurrency = (activeDeposit?.display_currency as string) || (activeDeposit?.pay_currency as string) || '';
  const lockMinutes = Math.floor(lockSecondsRemaining / 60);
  const lockSeconds = lockSecondsRemaining % 60;
  const lockCountdown = `${lockMinutes}:${lockSeconds.toString().padStart(2, '0')}`;

  return (
    <div className="space-y-4">
      {/* Deposit form — hidden once address is generated */}
      {!activeDeposit && (
        <GlassCard className="p-6 space-y-5">
          <div>
            <label className="text-xs font-bold text-muted uppercase tracking-widest block mb-2">
              Amount (USD)
            </label>
            <div className="relative">
              <span className="absolute left-4 top-1/2 -translate-y-1/2 text-muted font-bold text-lg">$</span>
              <input
                type="number"
                value={amount}
                onChange={(e) => setAmount(e.target.value)}
                placeholder={minDeposit.toString()}
                min={minDeposit}
                className="w-full pl-9 pr-4 py-4 rounded-xl bg-card border border-white/10 focus:border-brand-success/35 outline-none text-white font-bold text-xl"
              />
            </div>
            <p className="text-xs text-muted mt-1.5">Minimum deposit: ${minDeposit}</p>
          </div>

          <div>
            <label className="text-xs font-bold text-muted uppercase tracking-widest block mb-2">Asset Type</label>
            <div className="flex gap-2 p-1 bg-card rounded-xl border border-white/10">
              {(['stablecoin', 'crypto'] as AssetCategory[]).map((cat) => (
                <button
                  key={cat}
                  onClick={() => { haptic('light'); setCategory(cat); }}
                  className={`flex-1 py-2 rounded-lg text-xs font-bold transition-all ${
                    category === cat
                      ? 'bg-brand-success/15 text-white '
                      : 'text-muted hover:text-white'
                  }`}
                >
                  {cat === 'stablecoin' ? 'Stablecoins' : 'Crypto'}
                </button>
              ))}
            </div>
          </div>

          <div>
            <label className="text-xs font-bold text-muted uppercase tracking-widest block mb-2">
              {category === 'stablecoin' ? 'Stablecoin & Network' : 'Cryptocurrency'}
            </label>
            <div className="relative">
              <select
                value={selectedAsset.code}
                onChange={(e) => {
                  const asset = assetOptions.find((a) => a.code === e.target.value);
                  if (asset) { haptic('light'); setSelectedAsset(asset); }
                }}
                className="w-full appearance-none px-4 py-3 rounded-xl bg-card border border-white/10 focus:border-brand-success/35 outline-none text-white font-bold text-sm pr-10"
              >
                {assetOptions.map((asset) => (
                  <option key={asset.code} value={asset.code}>
                    {formatCurrencyDisplay(asset)} — {asset.label}
                  </option>
                ))}
              </select>
              <ChevronDown className="w-4 h-4 text-muted absolute right-4 top-1/2 -translate-y-1/2 pointer-events-none" />
            </div>
          </div>

          <button
            onClick={handleDeposit}
            disabled={depositing || !amount || parseFloat(amount) < minDeposit}
            className="w-full py-4 rounded-xl bg-brand-success/15 text-white font-bold text-lg active:scale-95 transition-all disabled:opacity-50 disabled:cursor-not-allowed  "
          >
            {depositing ? 'Generating address…' : `Generate ${formatCurrencyDisplay(selectedAsset)} Address`}
          </button>
        </GlassCard>
      )}

      {/* Active deposit — address + QR shown in-app */}
      {activeDeposit && (
        <GlassCard className="p-6 space-y-5">
          <div className="flex items-center justify-between">
            <div>
              <h3 className="text-lg font-bold text-white">
                Send {displayCurrency}
              </h3>
              <p className="text-xs text-muted mt-0.5">≈ {formatUSD(activeDeposit.amount_usd as number)}</p>
            </div>
            {activeDeposit.status === 'confirmed' ? (
              <Badge color="success">Confirmed ✓</Badge>
            ) : activeDeposit.status === 'failed' ? (
              <Badge color="error">Failed</Badge>
            ) : (
              <span className="flex items-center gap-1.5 text-xs font-bold text-brand-violet">
                <span className="w-2 h-2 rounded-full bg-brand-violet/15 animate-pulse" /> Awaiting payment
              </span>
            )}
          </div>

          {/* QR code */}
          {!!activeDeposit.qr_code && activeDeposit.status !== 'confirmed' && (
            <div className="flex justify-center">
              <div className="bg-white p-3 rounded-2xl ">
                <img src={activeDeposit.qr_code as string} alt="Deposit QR" className="w-52 h-52" />
              </div>
            </div>
          )}

          {/* Amount to send */}
          {!!activeDeposit.pay_amount && activeDeposit.status !== 'confirmed' && (
            <div>
              <p className="text-xs font-bold text-muted uppercase tracking-widest mb-1.5">Send exactly</p>
              <div className="bg-card rounded-xl p-4 border border-white/10 flex items-center justify-between gap-3">
                <span className="text-white font-bold text-lg">
                  {activeDeposit.pay_amount as number} <span className="text-brand-success text-sm">{displayCurrency}</span>
                </span>
                <button
                  onClick={copyAmount}
                  className="shrink-0 w-9 h-9 rounded-lg bg-white/10 flex items-center justify-center active:scale-90 transition-transform"
                >
                  {copiedAmount ? <CheckCircle className="w-4 h-4 text-brand-success" /> : <Wallet className="w-4 h-4 text-muted" />}
                </button>
              </div>
            </div>
          )}

          {/* Address */}
          {!!activeDeposit.pay_address && activeDeposit.status !== 'confirmed' && (
            <div>
              <p className="text-xs font-bold text-muted uppercase tracking-widest mb-1.5">To address</p>
              <div className="bg-card rounded-xl p-4 border border-white/10 break-all text-xs font-mono text-white leading-relaxed">
                {activeDeposit.pay_address as string}
              </div>
              <button
                onClick={copyAddress}
                className="w-full mt-2 py-3 rounded-xl bg-brand-success/10 border border-brand-success/35 text-brand-success font-bold text-sm flex items-center justify-center gap-2 active:scale-95 transition-all"
              >
                {copied ? <CheckCircle className="w-4 h-4" /> : <Wallet className="w-4 h-4" />}
                {copied ? 'Copied!' : 'Copy Address'}
              </button>
            </div>
          )}

          <p className="text-xs text-muted text-center leading-relaxed">
            {activeDeposit.status === 'confirmed'
              ? 'Your ad wallet has been credited. You can now run campaigns.'
              : `Send only ${displayCurrency} to this address. Confirmed automatically after network confirmation.`}
          </p>

          {lockSecondsRemaining > 0 && (
            <div className="rounded-xl border border-violetLine/20 bg-brand-violet/10 px-4 py-3 text-center">
              <p className="text-xs font-bold uppercase tracking-widest text-brand-violet">Address locked</p>
              <p className="mt-1 text-2xl font-extrabold tabular-nums text-white">{lockCountdown}</p>
              <p className="mt-1 text-xs text-muted">You can generate another address when this timer ends.</p>
            </div>
          )}

          {/* New deposit button */}
          <button
            onClick={() => {
              setDismissedDepositId(String(activeDeposit.deposit_id ?? ''));
              setActiveDeposit(null);
              setPending(false);
              setAmount('');
            }}
            disabled={lockSecondsRemaining > 0}
            className="w-full py-3 rounded-xl bg-white/5 border border-white/10 text-muted font-bold text-sm active:scale-95 transition-all disabled:opacity-50 disabled:cursor-not-allowed disabled:active:scale-100"
          >
            {lockSecondsRemaining > 0 ? `New address available in ${lockCountdown}` : 'Make another deposit'}
          </button>
        </GlassCard>
      )}

      {/* Deposit history */}
      <div>
        <h3 className="text-lg font-bold text-white mb-3">Deposit History</h3>
        {deposits.length === 0 ? (
          <GlassCard className="text-center p-6">
            <span className="text-muted font-medium text-sm">No deposits yet</span>
          </GlassCard>
        ) : (
          <div className="space-y-3">
            {deposits.map((dep: any) => (
              <GlassCard key={dep.id} className="flex items-center justify-between p-4">
                <div className="flex items-center gap-4">
                  <div className="w-10 h-10 rounded-full bg-white/5 flex items-center justify-center text-white">
                    <Wallet className="w-5 h-5" />
                  </div>
                  <div>
                    <p className="text-base font-bold text-white">{formatUSD(dep.amount_usd)}</p>
                    <p className="text-xs font-medium text-muted uppercase mt-0.5">
                      {dep.payment_method === 'card' ? 'Card' : (dep.pay_currency || 'Crypto')} • {timeAgo(dep.created_at)}
                    </p>
                  </div>
                </div>
                <Badge color={dep.status === 'confirmed' ? 'success' : dep.status === 'failed' ? 'error' : 'warning'}>
                  {dep.status}
                </Badge>
              </GlassCard>
            ))}
          </div>
        )}
      </div>
    </div>
  );
}

function CampaignCard({ campaign, onToggle }: any) {
  const isAct = campaign.status === 'active';
  return (
    <GlassCard className="p-5">
      <div className="flex justify-between items-start mb-4">
        <div>
          <h3 className="text-lg font-bold text-white leading-tight mb-1">{campaign.name}</h3>
          <span className="text-xs font-bold text-muted uppercase tracking-wider">{campaign.action_type}</span>
        </div>
        <Badge color={isAct ? 'success' : 'neutral'}>{campaign.status}</Badge>
      </div>
      
      <div className="grid grid-cols-3 gap-2 mb-5 text-center">
        <div className="bg-card rounded-xl py-2"><p className="text-sm font-bold text-white">{campaign.impressions}</p><p className="text-[10px] font-bold text-muted uppercase tracking-widest mt-0.5">Views</p></div>
        <div className="bg-card rounded-xl py-2"><p className="text-sm font-bold text-white">{campaign.clicks}</p><p className="text-[10px] font-bold text-muted uppercase tracking-widest mt-0.5">Clicks</p></div>
        <div className="bg-card rounded-xl py-2"><p className="text-sm font-bold text-white">{campaign.completions}</p><p className="text-[10px] font-bold text-muted uppercase tracking-widest mt-0.5">Conv</p></div>
      </div>

      <div className="mb-4">
        <div className="flex justify-between text-xs font-bold text-muted mb-2 uppercase tracking-widest">
          <span>Spent {formatUSD(campaign.spent)}</span>
          <span>Max {formatUSD(campaign.budget)}</span>
        </div>
        <ProgressBar value={campaign.spent} max={campaign.budget} color="success" />
      </div>

      <button onClick={onToggle} className={`w-full py-3 rounded-xl font-bold transition-all border ${isAct ? 'bg-brand-violet/10 border-violetLine/30 text-brand-violet' : 'bg-brand-success/15 text-white border-brand-success/35  '}`}>
        {isAct ? 'Pause Campaign' : 'Activate Campaign'}
      </button>
    </GlassCard>
  );
}

function TaskCard({
  task,
  channelCampaign,
  postCampaign,
  onEdit,
  onDelete,
}: {
  task: SponsoredTask;
  channelCampaign: {
    budget_usd: number;
    reserved_budget_usd: number;
    spent_usd: number;
    released_usd: number;
    retention_hours: number;
    retention_required?: boolean;
    rejection_reason: string | null;
    pricing_snapshot: Record<string, unknown> | null;
  } | undefined;
  postCampaign: Campaign | undefined;
  onEdit: () => void;
  onDelete: () => void;
}) {
  const isTelegramCampaign = task.task_config?.channel_campaign?.version === 1;
  const isPostAd = postCampaign?.post_ad_reward_fcx != null;
  const campaignType = task.task_config?.channel_campaign?.campaign_type ?? 'channel';
  return (
    <GlassCard className="p-5">
      {getTaskBanner(task) && (
        <img src={getTaskBanner(task) ?? undefined} alt="" className="mb-4 aspect-[2/1] w-full rounded-xl object-cover" />
      )}
      <div className="flex justify-between items-start mb-3 gap-3">
        <div className="flex-1 pr-4">
          <h3 className="text-base font-bold text-white leading-tight mb-1 truncate">{task.title}</h3>
          <span className="text-xs font-bold text-muted uppercase tracking-wider">{isPostAd ? 'Post Ad Campaign' : isTelegramCampaign ? `Telegram ${campaignType} Campaign` : task.category.replace('_', ' ')}</span>
        </div>
        <div className="flex items-center gap-2">
          {!isTelegramCampaign && !isPostAd && <button
            onClick={onEdit}
            className="px-3 py-2 rounded-xl bg-white/5 border border-white/10 text-xs font-bold text-white/80 hover:bg-white/10 transition-all"
          >
            Edit
          </button>}
          {!isTelegramCampaign && !isPostAd && <button
            onClick={onDelete}
            className="px-3 py-2 rounded-xl bg-brand-violet/10 border border-violetLine/20 text-xs font-bold text-brand-violet hover:bg-brand-violet/20 transition-all"
            aria-label={`Delete ${task.title}`}
          >
            <Trash2 className="w-3.5 h-3.5" />
          </button>}
          <Badge color={task.status === 'active' ? 'success' : 'neutral'}>{task.status}</Badge>
        </div>
      </div>
      {isTelegramCampaign && channelCampaign && (
        <div className="mb-3 space-y-1 rounded-xl border border-white/5 bg-card p-3 text-xs text-muted">
          <p>Channel: <a className="text-brand-cyan underline" href={task.url ?? undefined} target="_blank" rel="noreferrer">{task.url}</a></p>
          <p>Retention: {channelCampaign.retention_required === false ? 'None — instant after membership verification' : `${channelCampaign.retention_hours} hours`} · Participants: {task.completed_count}/{task.max_participants}</p>
          <p>Campaign budget: {formatUSD(channelCampaign.budget_usd)} · Reserved: {formatUSD(channelCampaign.reserved_budget_usd)}</p>
          <p>Spent: {formatUSD(channelCampaign.spent_usd)} · Released: {formatUSD(channelCampaign.released_usd)}</p>
          {channelCampaign.pricing_snapshot && (
            <p>Approved CPC: {formatUSDPricing(Number(channelCampaign.pricing_snapshot.targeted_cpc_usd ?? 0))}</p>
          )}
          {channelCampaign.rejection_reason && <p className="text-red-300">Rejection reason: {channelCampaign.rejection_reason}</p>}
        </div>
      )}
      {isPostAd && postCampaign && (
        <div className="mb-3 space-y-1 rounded-xl border border-white/5 bg-card p-3 text-xs text-muted">
          <p>Advertising budget: {formatUSD(postCampaign.budget)} · Spent: {formatUSD(postCampaign.spent)} · Refunded: {formatUSD(postCampaign.post_ad_refunded_usd ?? 0)}</p>
          <p>Completed views: {task.completed_count}/{postCampaign.post_ad_max_views ?? task.max_participants} · Remaining views: {Math.max(0, (postCampaign.post_ad_max_views ?? task.max_participants) - task.completed_count)}</p>
          <p>Campaign duration: {postCampaign.status === 'pending_approval'
            ? `${postCampaign.post_ad_duration_days ?? 7} days after approval`
            : `${new Date(postCampaign.starts_at).toLocaleDateString()} – ${postCampaign.ends_at ? new Date(postCampaign.ends_at).toLocaleDateString() : 'No end date'}`}</p>
          <p>Required view: {postCampaign.post_ad_view_seconds ?? 30} seconds</p>
        </div>
      )}
      <div className="flex items-center justify-between text-sm bg-card rounded-xl p-3 mb-3 border border-white/5">
        <span className="font-bold text-muted">Reward:</span>
        <FCXAmount amount={task.reward_amount} size={14} className="font-extrabold text-brand-violet" />
      </div>
      <ProgressBar value={task.spent} max={task.budget} color="success" className="mb-2" />
      <p className="text-right text-[10px] font-bold text-muted uppercase tracking-widest">{task.completed_count} Done</p>
    </GlassCard>
  );
}

function RegisterModal({ open, onClose, onRegister }: any) {
  const [company, setCompany] = useState('');
  const [email, setEmail] = useState('');
  return (
    <Modal open={open} onClose={onClose} title="Advertiser Profile">
      <div className="space-y-4">
        <div>
          <label className="text-xs font-bold text-muted uppercase tracking-widest block mb-2">Company Name</label>
          <input value={company} onChange={(e) => setCompany(e.target.value)} placeholder="Acme Corp" className="w-full px-5 py-4 rounded-xl bg-white/5 border border-white/10 text-white font-bold placeholder-[var(--color-muted)]/50 focus:border-brand-success/35 outline-none transition-all" />
        </div>
        <div>
          <label className="text-xs font-bold text-muted uppercase tracking-widest block mb-2">Email</label>
          <input type="email" value={email} onChange={(e) => setEmail(e.target.value)} placeholder="you@company.com" className="w-full px-5 py-4 rounded-xl bg-white/5 border border-white/10 text-white font-bold placeholder-[var(--color-muted)]/50 focus:border-brand-success/35 outline-none transition-all" />
        </div>
        <button onClick={() => onRegister(company, email)} disabled={!company || !email} className="w-full py-4 rounded-xl bg-brand-success/15 text-white font-bold text-lg active:scale-95 transition-all mt-4">
          Complete Registration
        </button>
      </div>
    </Modal>
  );
}

function CreateCampaignModal({ open, onClose, onCreate }: any) {
  const [name, setName] = useState('');
  const [budget, setBudget] = useState('');
  const [reward, setReward] = useState('');
  const [url, setUrl] = useState('');
  const [actionType, setActionType] = useState('view');

  return (
    <Modal open={open} onClose={onClose} title="New Campaign">
      <div className="space-y-4">
        <div>
          <label className="text-xs font-bold text-muted uppercase tracking-widest block mb-2">Name</label>
          <input value={name} onChange={(e) => setName(e.target.value)} className="w-full px-4 py-3 rounded-xl bg-white/5 border border-white/10 text-white font-bold outline-none" />
        </div>
        <div className="grid grid-cols-2 gap-3">
          <div>
            <label className="text-xs font-bold text-muted uppercase tracking-widest block mb-2">Budget ($)</label>
            <input type="number" value={budget} onChange={(e) => setBudget(e.target.value)} className="w-full px-4 py-3 rounded-xl bg-white/5 border border-white/10 text-white font-bold outline-none" />
          </div>
          <div>
            <label className="text-xs font-bold text-muted uppercase tracking-widest block mb-2">Reward (FCX)</label>
            <input type="number" value={reward} onChange={(e) => setReward(e.target.value)} className="w-full px-4 py-3 rounded-xl bg-white/5 border border-white/10 text-white font-bold outline-none" />
          </div>
        </div>
        <div>
          <label className="text-xs font-bold text-muted uppercase tracking-widest block mb-2">URL</label>
          <input value={url} onChange={(e) => setUrl(e.target.value)} className="w-full px-4 py-3 rounded-xl bg-white/5 border border-white/10 text-white font-bold outline-none" />
        </div>
        <div>
          <label className="text-xs font-bold text-muted uppercase tracking-widest block mb-2">Type</label>
          <div className="grid grid-cols-2 gap-2">
            {['view', 'click', 'complete', 'install'].map(t => (
              <button key={t} onClick={() => setActionType(t)} className={`py-2 rounded-lg font-bold text-xs uppercase tracking-wider border ${actionType === t ? 'bg-brand-success/15 text-white border-brand-success/35' : 'bg-white/5 text-muted border-white/10'}`}>{t}</button>
            ))}
          </div>
        </div>
        <button onClick={() => onCreate(name, parseFloat(budget)||0, parseFloat(reward)||0, url, actionType)} className="w-full py-4 rounded-xl bg-brand-success/15 text-white font-bold text-lg mt-4">
          Save Draft
        </button>
      </div>
    </Modal>
  );
}