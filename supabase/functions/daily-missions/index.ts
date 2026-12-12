import { createClient } from "npm:@supabase/supabase-js@2.57.4";
import {
  ChannelVerificationError,
  isChannelMember,
  isValidChannelChatId,
  isWithinSignupWindow,
} from "./verification.ts";
import {
  attachSettledMissionHistory,
  type MissionClaimRecord,
  type MissionLedgerRecord,
} from "./mission-history.ts";
import { dailyMissionSettlementFailure } from "./settlement-errors.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Allow-Headers":
    "Content-Type, Authorization, X-Client-Info, Apikey",
};

const supabaseUrl =
  Deno.env.get("SUPABASE_URL") ?? Deno.env.get("VITE_SUPABASE_URL");
const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
const telegramBotToken = Deno.env.get("TELEGRAM_BOT_TOKEN");

if (!supabaseUrl || !serviceRoleKey) {
  throw new Error("Missing SUPABASE_URL or SUPABASE_SERVICE_ROLE_KEY.");
}

const supabase = createClient(supabaseUrl, serviceRoleKey, {
  auth: { autoRefreshToken: false, persistSession: false },
});

type JsonObject = Record<string, unknown>;
type TelegramResponse = {
  ok?: boolean;
  result?: JsonObject;
  description?: string;
};

function json(body: JsonObject, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...corsHeaders,
      "Content-Type": "application/json",
      "Cache-Control": "no-store",
    },
  });
}

function object(value: unknown): JsonObject | null {
  return value && typeof value === "object" && !Array.isArray(value)
    ? (value as JsonObject)
    : null;
}

function missionClaimRecords(value: unknown): MissionClaimRecord[] {
  if (!Array.isArray(value)) return [];
  return value.flatMap((item) => {
    const record = object(item);
    if (
      !record ||
      typeof record.id !== "string" ||
      typeof record.task_key !== "string" ||
      typeof record.period_key !== "string" ||
      (typeof record.reward_amount !== "number" &&
        typeof record.reward_amount !== "string") ||
      typeof record.created_at !== "string"
    ) {
      return [];
    }
    return [{
      id: record.id,
      task_key: record.task_key,
      period_key: record.period_key,
      reward_amount: record.reward_amount,
      created_at: record.created_at,
    }];
  });
}

function missionLedgerRecords(value: unknown): MissionLedgerRecord[] {
  if (!Array.isArray(value)) return [];
  return value.flatMap((item) => {
    const record = object(item);
    if (
      !record ||
      typeof record.reference_id !== "string" ||
      (typeof record.amount !== "number" &&
        typeof record.amount !== "string") ||
      typeof record.created_at !== "string" ||
      typeof record.ledger_status !== "string"
    ) {
      return [];
    }
    return [{
      reference_id: record.reference_id,
      amount: record.amount,
      created_at: record.created_at,
      ledger_status: record.ledger_status,
    }];
  });
}

function isAllowedVisitUrl(value: unknown): value is string {
  if (typeof value !== "string") return false;
  try {
    const url = new URL(value);
    return (
      url.protocol === "https:" &&
      url.hostname.toLowerCase() === "t.me" &&
      !url.username &&
      !url.password &&
      !url.search &&
      !url.hash &&
      /^\/faucetx_officials(?:\/\d{1,20})?\/?$/i.test(url.pathname)
    );
  } catch {
    return false;
  }
}

function webhookInfoIssue(webhook: JsonObject): string | null {
  const webhookUrl = typeof webhook.url === "string" ? webhook.url : "";
  if (!webhookUrl) {
    return "Telegram webhook is not registered. Configure the existing webhook for message_reaction updates.";
  }

  try {
    const url = new URL(webhookUrl);
    const publicAppUrl = Deno.env.get("PUBLIC_APP_URL");
    if (!publicAppUrl) {
      return "The expected public webhook origin is not configured for reaction verification.";
    }
    const expectedOrigin = new URL(publicAppUrl);
    if (
      expectedOrigin.protocol !== "https:" ||
      url.protocol !== "https:" ||
      url.origin !== expectedOrigin.origin ||
      url.pathname !== "/api/telegram/webhook" ||
      url.search ||
      url.hash
    ) {
      return "Telegram webhook does not match FaucetX's configured webhook endpoint.";
    }
  } catch {
    return "Telegram webhook URL or expected public app URL is invalid.";
  }

  const allowedUpdates = Array.isArray(webhook.allowed_updates)
    ? webhook.allowed_updates
    : [];
  if (!allowedUpdates.includes("message_reaction")) {
    return "Telegram webhook is not subscribed to message_reaction updates. Preserve its current URL and secret when configuring it.";
  }
  return null;
}

async function reactionWebhookIssue(): Promise<string | null> {
  if (!telegramBotToken) {
    return "Telegram bot verification is not configured.";
  }
  const { data: settings, error: settingsError } = await supabase
    .from("platform_settings")
    .select(
      "daily_missions_enabled, daily_reaction_enabled, daily_reaction_webhook_ready, daily_reaction_chat_id, daily_reaction_post_id, daily_reaction_post_url",
    )
    .eq("id", 1)
    .maybeSingle();
  if (settingsError || !settings) {
    return "Reaction mission configuration could not be checked.";
  }
  if (
    !settings.daily_missions_enabled ||
    !settings.daily_reaction_enabled ||
    !settings.daily_reaction_webhook_ready
  ) {
    return "Reaction mission or its webhook readiness setting is disabled.";
  }
  const chatId =
    typeof settings.daily_reaction_chat_id === "string"
      ? settings.daily_reaction_chat_id
      : "";
  if (!/^-100\d{6,}$/.test(chatId)) {
    return "A numeric Telegram channel ID is not configured for reaction verification.";
  }
  const postId =
    typeof settings.daily_reaction_post_id === "string"
      ? settings.daily_reaction_post_id
      : "";
  const postUrl =
    typeof settings.daily_reaction_post_url === "string"
      ? settings.daily_reaction_post_url
      : "";
  try {
    const url = new URL(postUrl);
    if (
      !/^\d{1,20}$/.test(postId) ||
      url.protocol !== "https:" ||
      url.hostname.toLowerCase() !== "t.me" ||
      url.username ||
      url.password ||
      url.search ||
      url.hash ||
      url.pathname.replace(/\/$/, "").toLowerCase() !==
        `/faucetx_officials/${postId}`
    ) {
      return "The configured reaction post URL must match the official channel and target message ID.";
    }
  } catch {
    return "The configured reaction post URL is invalid.";
  }

  try {
    const webhook = await telegramRequest("getWebhookInfo", {});
    const webhookIssue = webhookInfoIssue(webhook);
    if (webhookIssue) return webhookIssue;

    const bot = await telegramRequest("getMe", {});
    const botId = Number(bot.id);
    if (!Number.isSafeInteger(botId)) {
      return "Telegram bot identity could not be verified.";
    }
    const [chat, botMember] = await Promise.all([
      telegramRequest("getChat", { chat_id: chatId }),
      telegramRequest("getChatMember", { chat_id: chatId, user_id: botId }),
    ]);
    if (
      chat.type !== "channel" ||
      typeof chat.username !== "string" ||
      chat.username.toLowerCase() !== "faucetx_officials"
    ) {
      return "Configured reaction chat is not the official FaucetX Telegram channel.";
    }
    if (botMember.status !== "administrator" && botMember.status !== "creator") {
      return "FaucetX bot must be an administrator in the reaction channel to receive reaction updates.";
    }
  } catch {
    return "Telegram could not confirm the webhook and channel permissions. Reaction verification is unavailable.";
  }
  return null;
}

async function missionStatus(userId: string): Promise<JsonObject | null> {
  const { data, error } = await supabase.rpc("daily_mission_status", {
    p_user_id: userId,
  });
  if (error) {
    console.error("Daily mission status RPC failed", {
      code: error.code,
      message: error.message,
    });
    throw new Error("Unable to load daily mission status.");
  }
  const status = object(data);
  if (!status || !Array.isArray(status.missions)) return status;
  const baseMissions: unknown[] = status.missions;

  const adsgramMission = status.missions
    .map(object)
    .find((mission) => mission?.id === "adsgram_task");
  if (adsgramMission) {
    const { data: adsgramSettings, error: adsgramSettingsError } =
      await supabase
        .from("platform_settings")
        .select(
          "daily_missions_enabled, daily_adsgram_task_enabled, daily_adsgram_task_reward, daily_adsgram_task_daily_limit, adsgram_task_block_id",
        )
        .eq("id", 1)
        .maybeSingle();
    if (adsgramSettingsError || !adsgramSettings) {
      console.error("Adsgram task settings query failed", {
        code: adsgramSettingsError?.code,
        message: adsgramSettingsError?.message ??
          "Platform settings row was not found.",
      });
      throw new Error("Unable to load Adsgram Task configuration.");
    }

    const period = typeof adsgramMission.period === "string"
      ? adsgramMission.period
      : null;
    if (!period || !/^\d{4}-\d{2}-\d{2}$/.test(period)) {
      console.error("Adsgram task period is missing or invalid");
      throw new Error("Unable to determine the Adsgram Task period.");
    }

    const { data: adsgramCompletions, error: adsgramCompletionsError } =
      await supabase
        .from("adsgram_task_completions")
        .select("reward_amount,reward_claim_id")
        .eq("user_id", userId)
        .eq("period_date", period);
    if (adsgramCompletionsError) {
      console.error("Adsgram completion query failed", {
        code: adsgramCompletionsError.code,
        message: adsgramCompletionsError.message,
      });
      throw new Error("Unable to load Adsgram Task completion status.");
    }

    const completionCount = adsgramCompletions.length;
    const pendingReward = adsgramCompletions.reduce(
      (total, completion) => completion.reward_claim_id === null
        ? total + Number(completion.reward_amount)
        : total,
      0,
    );
    const totalReward = adsgramCompletions.reduce(
      (total, completion) => total + Number(completion.reward_amount),
      0,
    );
    const dailyLimit = Number(adsgramSettings.daily_adsgram_task_daily_limit);
    if (!Number.isInteger(dailyLimit) || dailyLimit < 1 || dailyLimit > 10) {
      console.error("Adsgram task daily limit is invalid");
      throw new Error("Unable to load Adsgram Task completion status.");
    }
    const configured =
      adsgramSettings.daily_missions_enabled === true &&
      adsgramSettings.daily_adsgram_task_enabled === true &&
      Number(adsgramSettings.daily_adsgram_task_reward) > 0 &&
      typeof adsgramSettings.adsgram_task_block_id === "string" &&
      adsgramSettings.adsgram_task_block_id.trim() !== "";
    const alreadyClaimed = completionCount >= dailyLimit && pendingReward <= 0;
    adsgramMission.completionCount = completionCount;
    adsgramMission.dailyLimit = dailyLimit;
    adsgramMission.remainingCompletions = Math.max(dailyLimit - completionCount, 0);
    adsgramMission.pendingReward = pendingReward;
    adsgramMission.rewardsClaimed = alreadyClaimed;
    adsgramMission.completedReward = alreadyClaimed ? totalReward : undefined;
    adsgramMission.status = alreadyClaimed
      ? "claimed"
      : configured
      ? completionCount > 0
        ? "in_progress"
        : "not_started"
      : "unavailable";
    adsgramMission.reason =
      alreadyClaimed
        ? null
        : !configured
        ? "Sponsored Task mission is not enabled or configured."
        : "Each server-confirmed Adsgram task session is credited to your wallet automatically.";
  }

  const reactionMission = status.missions
    .map(object)
    .find((mission) => mission?.id === "channel_reaction");
  if (
    reactionMission &&
    reactionMission.status !== "unavailable" &&
    reactionMission.status !== "claimed"
  ) {
    const issue = await reactionWebhookIssue();
    if (issue) {
      reactionMission.status = "unavailable";
      reactionMission.reason = issue;
    }
  }

  const { data: visitSettings, error: visitSettingsError } = await supabase
    .from("platform_settings")
    .select(
      "daily_missions_enabled, daily_channel_visit_enabled, daily_channel_visit_url, daily_channel_visit_reward, daily_channel_visit_duration_seconds",
    )
    .eq("id", 1)
    .maybeSingle();
  if (visitSettingsError || !visitSettings) {
    throw new Error("Unable to load channel visit mission settings.");
  }
  const periodValue = status.missions
    .map(object)
    .find((mission) => mission?.id === "mining_boost")?.period;
  if (
    typeof periodValue !== "string" ||
    !/^\d{4}-\d{2}-\d{2}$/.test(periodValue)
  ) {
    throw new Error("Daily UTC mission period is unavailable.");
  }
  const period = periodValue;
  const { data: visitClaim, error: visitClaimError } = await supabase
    .from("daily_mission_claims")
    .select("id")
    .eq("user_id", userId)
    .eq("task_key", "channel_visit")
    .eq("period_key", period)
    .maybeSingle();
  if (visitClaimError) {
    throw new Error("Unable to load channel visit claim status.");
  }
  const { data: visitSession, error: visitSessionError } = await supabase
    .from("daily_mission_visit_sessions")
    .select("started_at, cancelled_at")
    .eq("user_id", userId)
    .eq("period_key", period)
    .maybeSingle();
  if (visitSessionError) {
    throw new Error("Unable to load channel visit timer status.");
  }
  const visitReward = Number(visitSettings.daily_channel_visit_reward);
  const visitDurationSeconds = Number(
    visitSettings.daily_channel_visit_duration_seconds,
  );
  const visitMission: JsonObject = {
    id: "channel_visit",
    title: "Visit and React to a Post on FaucetX Official Channel",
    reward: visitReward,
    status: "not_started",
    period,
    visitUrl: visitSettings.daily_channel_visit_url,
    durationSeconds: visitDurationSeconds,
    remainingSeconds: null,
    reason: null,
  };
  if (
    !visitSettings.daily_missions_enabled ||
    !visitSettings.daily_channel_visit_enabled ||
    !Number.isFinite(visitReward) ||
    visitReward <= 0 ||
    !isAllowedVisitUrl(visitMission.visitUrl) ||
    !Number.isInteger(visitDurationSeconds) ||
    visitDurationSeconds < 5 ||
    visitDurationSeconds > 300
  ) {
    visitMission.status = "unavailable";
    visitMission.reason = "Channel visit mission is not configured.";
  } else if (visitClaim) {
    visitMission.status = "claimed";
  } else if (!visitSession || visitSession.cancelled_at) {
    visitMission.status = "not_started";
  } else {
    const deadline =
      new Date(visitSession.started_at).getTime() +
      visitDurationSeconds * 1000;
    const remainingSeconds = Math.max(
      0,
      Math.ceil((deadline - Date.now()) / 1000),
    );
    visitMission.remainingSeconds = remainingSeconds;
    visitMission.status = remainingSeconds === 0 ? "claimable" : "in_progress";
    if (remainingSeconds > 0) {
      visitMission.reason = "Remain on the channel until the timer finishes.";
    }
  }
  status.missions = [
    ...baseMissions.filter((mission) => object(mission)?.id !== "channel_visit"),
    visitMission,
  ];

  const now = new Date();
  const utcDayStart = new Date(
    Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate()),
  ).toISOString();
  const { data: missionClaims, error: missionClaimsError } = await supabase
    .from("daily_mission_claims")
    .select("id, task_key, period_key, reward_amount, created_at")
    .eq("user_id", userId)
    .or(
      `created_at.gte.${utcDayStart},and(task_key.eq.channel_follow,period_key.eq.lifetime),and(task_key.eq.referral_milestone,period_key.eq.lifetime)`,
    )
    .limit(50);
  if (missionClaimsError) {
    throw new Error("Unable to load daily mission completion history.");
  }
  const claimRecords = missionClaimRecords(missionClaims);
  let ledgerRecords: MissionLedgerRecord[] = [];
  if (claimRecords.length) {
    const { data: taskTransactions, error: taskTransactionsError } =
      await supabase
        .from("transactions")
        .select("reference_id, amount, created_at, ledger_status")
        .eq("user_id", userId)
        .eq("type", "task")
        .eq("ledger_status", "confirmed")
        .in(
          "reference_id",
          claimRecords.map((claim) => claim.id),
        );
    if (taskTransactionsError) {
      throw new Error("Unable to verify mission reward transactions.");
    }
    ledgerRecords = missionLedgerRecords(taskTransactions);
  }
  const currentMissions: JsonObject[] = (Array.isArray(status.missions)
    ? status.missions
    : [])
    .map(object)
    .filter((mission): mission is JsonObject => mission !== null);
  status.missions = attachSettledMissionHistory(
    currentMissions,
    claimRecords,
    ledgerRecords,
  );
  return status;
}

async function monetagTaskStatus(userId: string): Promise<JsonObject> {
  const { data, error } = await supabase.rpc("monetag_daily_task_status", {
    p_user_id: userId,
  });
  if (error) {
    console.error("Monetag daily task status RPC failed", {
      code: error.code,
      message: error.message,
    });
    throw new Error("Unable to load Monetag task status.");
  }
  const result = object(data);
  if (!result) throw new Error("Monetag task status was invalid.");
  return result;
}

function isSessionId(value: unknown): value is string {
  return typeof value === "string" &&
    /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i
      .test(value);
}

async function telegramRequest(
  method: string,
  body: JsonObject,
): Promise<JsonObject> {
  if (!telegramBotToken)
    throw new Error("Telegram bot verification is not configured.");
  const response = await fetch(
    `https://api.telegram.org/bot${telegramBotToken}/${method}`,
    {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(10000),
    },
  );
  const result = (await response
    .json()
    .catch(() => null)) as TelegramResponse | null;
  if (!response.ok || !result?.ok || !result.result) {
    throw new Error(
      result?.description ?? `Telegram ${method} request failed.`,
    );
  }
  return result.result;
}

async function recordFollowVerification(
  userId: string,
  verified: boolean,
  evidence: JsonObject,
) {
  const { data, error } = await supabase.rpc(
    "record_daily_mission_verification",
    {
      p_user_id: userId,
      p_verified: verified,
      p_evidence: evidence,
    },
  );
  if (error)
    throw new Error("Unable to record Telegram membership verification.");
  const result = object(data);
  if (result?.success !== true || result.verified !== verified) {
    throw new Error("Unable to record Telegram membership verification.");
  }
  return result;
}

async function verifyCurrentChannelMembership(
  userId: string,
  telegramId: number,
  createdAt: string,
) {
  const { data: settings, error: settingsError } = await supabase
    .from("platform_settings")
    .select(
      "daily_missions_enabled, daily_follow_enabled, daily_follow_chat_id, daily_follow_signup_window_days, telegram_official_channel_url",
    )
    .eq("id", 1)
    .maybeSingle();
  if (settingsError) {
    throw new ChannelVerificationError(
      "verification_error",
      "Unable to load channel verification settings.",
    );
  }
  if (!settings?.daily_missions_enabled || !settings.daily_follow_enabled) {
    throw new ChannelVerificationError(
      "configuration_error",
      "Channel follow mission is disabled.",
    );
  }
  if (
    !isWithinSignupWindow(
      createdAt,
      Number(settings.daily_follow_signup_window_days),
    )
  ) {
    throw new ChannelVerificationError(
      "expired_eligibility",
      "This account is outside the channel follow eligibility window.",
    );
  }
  const configuredChatId =
    typeof settings.daily_follow_chat_id === "string"
      ? settings.daily_follow_chat_id
      : "";
  const chatId = configuredChatId.trim();
  if (!isValidChannelChatId(chatId) || chatId !== configuredChatId) {
    throw new ChannelVerificationError(
      "configuration_error",
      "Target Telegram channel is not configured correctly.",
    );
  }
  if (!telegramBotToken) {
    throw new ChannelVerificationError(
      "configuration_error",
      "Telegram bot verification is not configured.",
    );
  }

  let bot: JsonObject;
  try {
    bot = await telegramRequest("getMe", {});
  } catch {
    throw new ChannelVerificationError(
      "configuration_error",
      "Telegram bot configuration could not be verified.",
    );
  }
  const botId = Number(bot.id);
  if (!Number.isSafeInteger(botId)) {
    throw new ChannelVerificationError(
      "configuration_error",
      "Telegram bot identity could not be verified.",
    );
  }

  let chat: JsonObject;
  let botMember: JsonObject;
  try {
    [chat, botMember] = await Promise.all([
      telegramRequest("getChat", { chat_id: chatId }),
      telegramRequest("getChatMember", { chat_id: chatId, user_id: botId }),
    ]);
  } catch {
    throw new ChannelVerificationError(
      "configuration_error",
      "FaucetX bot must be an administrator in the configured channel.",
    );
  }
  if (chat.type !== "channel") {
    throw new ChannelVerificationError(
      "configuration_error",
      "Configured Telegram chat is not a channel.",
    );
  }
  if (botMember.status !== "administrator" && botMember.status !== "creator") {
    throw new ChannelVerificationError(
      "configuration_error",
      "FaucetX bot must be an administrator in the configured channel.",
    );
  }

  let member: JsonObject;
  try {
    member = await telegramRequest("getChatMember", {
      chat_id: chatId,
      user_id: telegramId,
    });
  } catch {
    throw new ChannelVerificationError(
      "verification_error",
      "Telegram could not verify this account's channel membership. Try again.",
    );
  }
  const verified = isChannelMember(member);
  const evidence: JsonObject = {
    chat_id: chatId,
    membership_status:
      typeof member.status === "string" ? member.status : "unknown",
    checked_at: new Date().toISOString(),
  };
  await recordFollowVerification(userId, verified, evidence);
  return {
    verified,
    reason: verified
      ? null
      : "Join the configured FaucetX channel before verifying.",
  };
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS")
    return new Response(null, { status: 204, headers: corsHeaders });
  if (req.method !== "POST")
    return json({ success: false, error: "Method not allowed" }, 405);

  const authorization = req.headers.get("Authorization") ?? "";
  const match = /^Bearer\s+(.+)$/i.exec(authorization);
  if (!match)
    return json({ success: false, error: "Authentication is required." }, 401);

  const { data: authData, error: authError } = await supabase.auth.getUser(
    match[1],
  );
  if (authError || !authData.user)
    return json(
      { success: false, error: "Invalid or expired authentication token." },
      401,
    );

  const body = object(await req.json().catch(() => null));
  const action = body?.action;
  if (
    action !== "status" &&
    action !== "verify_channel" &&
    action !== "verify_reaction" &&
    action !== "start_visit" &&
    action !== "cancel_visit" &&
    action !== "claim" &&
    action !== "prepare_monetag" &&
    action !== "open_monetag" &&
    action !== "claim_monetag"
  ) {
    return json(
      { success: false, error: "Unsupported daily mission action." },
      400,
    );
  }

  const userId = authData.user.id;
  const { data: profile, error: profileError } = await supabase
    .from("profiles")
    .select("id, telegram_id, is_banned, risk_level, risk_score, created_at")
    .eq("id", userId)
    .maybeSingle();
  if (profileError)
    return json(
      { success: false, error: "Unable to load authenticated profile." },
      500,
    );
  const telegramId = Number(profile?.telegram_id);
  const hasVerifiedTelegramId =
    profile?.telegram_id !== null &&
    profile?.telegram_id !== undefined &&
    Number.isSafeInteger(telegramId) &&
    telegramId > 0;
  if (
    !profile ||
    profile.is_banned ||
    profile.risk_level === "restricted" ||
    profile.risk_level === "manual_review"
  ) {
    return json(
      {
        success: false,
        error: "Authenticated FaucetX account is unavailable for missions.",
      },
      403,
    );
  }

  try {
    if (action === "verify_channel") {
      if (!hasVerifiedTelegramId) {
        return json({
          success: false,
          code: "configuration_error",
          error:
            "Link a verified Telegram account before checking channel membership.",
        });
      }
      try {
        const result = await verifyCurrentChannelMembership(
          userId,
          telegramId,
          profile.created_at,
        );
        if (!result.verified) {
          return json({
            success: false,
            verified: false,
            code: "not_member",
            error: result.reason ?? "Channel membership was not verified.",
          });
        }
        const status = await missionStatus(userId);
        return json({ success: true, verified: true, status });
      } catch (error) {
        if (error instanceof ChannelVerificationError) {
          return json({
            success: false,
            code: error.code,
            error: error.message,
          });
        }
        throw error;
      }
    }

    if (action === "status") {
      const status = await missionStatus(userId);
      if (!status) {
        return json({
          success: false,
          error: "Daily mission status response was invalid.",
        });
      }
      if (hasVerifiedTelegramId) {
        const monetagStatus = await monetagTaskStatus(userId);
        status.monetagTask = monetagStatus;
        if (Number(profile.risk_score) >= 60) {
          status.monetagTask = {
            ...monetagStatus,
            status: "unavailable",
            reason:
              "This reward is pending account risk review. Please contact support.",
          };
        }
      } else {
        status.monetagTask = {
          success: true,
          status: "unavailable",
          reason: "Link a verified Telegram account to use the Monetag task.",
        };
      }
      return json(status);
    }

    if (
      action === "prepare_monetag" ||
      action === "open_monetag" ||
      action === "claim_monetag"
    ) {
      const sessionId = body?.sessionId;
      if (!hasVerifiedTelegramId) {
        return json({
          success: false,
          code: "telegram_required",
          error: "Link a verified Telegram account before starting this task.",
        }, 403);
      }
      if (Number(profile.risk_score) >= 60) {
        return json({
          success: false,
          code: "risk_review",
          error:
            "This reward is pending account risk review. Please contact support.",
        }, 403);
      }
      const rpcName = action === "prepare_monetag"
        ? "start_monetag_daily_task"
        : action === "open_monetag"
        ? "open_monetag_daily_task"
        : "claim_monetag_daily_task";
      let rpcArgs: { p_user_id: string; p_session_id?: string } = {
        p_user_id: userId,
      };
      if (action !== "prepare_monetag") {
        if (!isSessionId(sessionId)) {
          return json({
            success: false,
            code: "invalid_session",
            error: "The Monetag task session is invalid.",
          }, 400);
        }
        rpcArgs = { p_user_id: userId, p_session_id: sessionId };
      }
      const { data, error } = await supabase.rpc(rpcName, rpcArgs);
      if (error) {
        console.error("Monetag daily task action failed", {
          action,
          code: error.code,
          message: error.message,
        });
        if (error.message === "Reward is pending risk review") {
          return json({
            success: false,
            code: "risk_review",
            error:
              "This reward is pending account risk review. Please contact support.",
          }, 403);
        }
        throw new Error("Unable to process the Monetag task.");
      }
      const outcome = object(data);
      if (!outcome) throw new Error("Monetag task action returned an invalid response.");
      if (outcome.success !== true) {
        const messages: Record<string, string> = {
          account_unavailable: "Your account is not eligible for this task.",
          task_unavailable: "The Monetag sponsored task is disabled or not configured.",
          invalid_task_limit: "The Monetag daily limit is invalid. Contact support.",
          daily_limit: "The daily sponsored task limit has been reached.",
          cooldown: "Please wait for the three-minute task cooldown to finish.",
          unknown_session: "This Monetag task session could not be found.",
          expired: "This Monetag task session expired. Start a new session to retry.",
          not_verified: "Monetag has not verified this session yet.",
        };
        outcome.error = messages[String(outcome.code)] ??
          "The Monetag task could not be completed.";
      }
      return json(outcome);
    }

    if (action === "start_visit" || action === "cancel_visit") {
      const { data, error } = await supabase.rpc(
        action === "start_visit"
          ? "start_daily_channel_visit"
          : "cancel_daily_channel_visit",
        { p_user_id: userId },
      );
      if (error) {
        throw new Error(
          action === "start_visit"
            ? "Unable to start the channel visit mission."
            : "Unable to cancel the channel visit mission.",
        );
      }
      const result = object(data);
      if (!result) {
        throw new Error("Channel visit action returned an invalid response.");
      }
      return json(result);
    }

    if (action === "verify_reaction") {
      if (!hasVerifiedTelegramId) {
        return json({
          success: false,
          code: "configuration_error",
          error:
            "Link a verified Telegram account before verifying a channel reaction.",
        });
      }

      const status = await missionStatus(userId);
      const missions = Array.isArray(status?.missions)
        ? status.missions.map(object).filter((mission) => mission !== null)
        : [];
      const reactionMission = missions.find(
        (mission) => mission?.id === "channel_reaction",
      );
      if (!reactionMission) {
        return json({
          success: false,
          code: "configuration_error",
          error: "Channel reaction mission status is unavailable.",
        });
      }
      if (reactionMission.status === "claimed") {
        return json({
          success: true,
          verified: true,
          alreadyCompleted: true,
          status,
        });
      }
      if (reactionMission.status === "claimable") {
        return json({ success: true, verified: true, status });
      }
      return json({
        success: false,
        verified: false,
        code:
          reactionMission.status === "unavailable"
            ? "configuration_error"
            : "not_reacted",
        error:
          typeof reactionMission.reason === "string"
            ? reactionMission.reason
            : "The required reaction has not been confirmed for this post.",
        status,
      });
    }

    const verificationErrors: JsonObject[] = [];
    const { data: followSettings, error: followSettingsError } = await supabase
      .from("platform_settings")
      .select(
        "daily_missions_enabled, daily_follow_enabled, daily_follow_signup_window_days",
      )
      .eq("id", 1)
      .maybeSingle();
    if (followSettingsError)
      throw new Error("Unable to load channel verification settings.");
    const withinSignupWindow =
      followSettings &&
      new Date(profile.created_at).getTime() >=
        Date.now() -
          Number(followSettings.daily_follow_signup_window_days) *
            24 *
            60 *
            60 *
            1000;
    if (
      followSettings?.daily_missions_enabled &&
      followSettings.daily_follow_enabled &&
      withinSignupWindow
    ) {
      if (!hasVerifiedTelegramId) {
        verificationErrors.push({
          id: "channel_follow",
          reason:
            "Link a verified Telegram account before checking channel membership.",
        });
      } else {
        try {
          await verifyCurrentChannelMembership(
            userId,
            telegramId,
            profile.created_at,
          );
        } catch (error) {
          verificationErrors.push({
            id: "channel_follow",
            reason:
              error instanceof Error
                ? error.message
                : "Telegram membership could not be verified.",
          });
        }
      }
    }

    const reactionWebhookReady = (await reactionWebhookIssue()) === null;
    const { data, error } = await supabase.rpc("claim_daily_missions", {
      p_user_id: userId,
      p_reaction_webhook_ready: reactionWebhookReady,
    });
    if (error) {
      const failure = dailyMissionSettlementFailure(error.code);
      console.error("Daily mission settlement RPC failed", {
        category: failure.category,
        databaseCode: error.code ?? "unknown",
      });
      return json(
        {
          success: false,
          code: failure.code,
          error: failure.message,
        },
        failure.httpStatus,
      );
    }
    const result = object(data);
    if (!result)
      throw new Error("Daily mission settlement returned an invalid response.");
    if (verificationErrors.length)
      result.verificationErrors = verificationErrors;

    const { data: monetagSettings, error: monetagSettingsError } =
      await supabase
        .from("platform_settings")
        .select("daily_missions_enabled, daily_monetag_task_enabled")
        .eq("id", 1)
        .maybeSingle();
    if (monetagSettingsError) {
      console.error("Monetag task settings lookup failed during daily claim", {
        code: monetagSettingsError.code,
        message: monetagSettingsError.message,
      });
      const existingErrors = Array.isArray(result.verificationErrors)
        ? result.verificationErrors
        : [];
      result.verificationErrors = [
        ...existingErrors,
        {
          id: "monetag_task",
          reason: "Monetag reward settings could not be checked. Refresh and try again.",
        },
      ];
    } else if (
      monetagSettings?.daily_missions_enabled === true &&
      monetagSettings.daily_monetag_task_enabled === true
    ) {
      const { data: monetagStatusData, error: monetagStatusError } =
        await supabase.rpc("monetag_daily_task_status", {
          p_user_id: userId,
        });
      if (monetagStatusError) {
        console.error("Monetag task status RPC failed during daily claim", {
          code: monetagStatusError.code,
          message: monetagStatusError.message,
        });
        const existingErrors = Array.isArray(result.verificationErrors)
          ? result.verificationErrors
          : [];
        result.verificationErrors = [
          ...existingErrors,
          {
            id: "monetag_task",
            reason: "Monetag reward eligibility could not be checked. Refresh and try again.",
          },
        ];
      } else if (object(monetagStatusData)?.status === "reward_available") {
        const { data: monetagData, error: monetagError } = await supabase.rpc(
          "claim_monetag_daily_task_rewards",
          { p_user_id: userId },
        );
        if (monetagError) {
          console.error("Monetag reward claim RPC failed during daily claim", {
            code: monetagError.code,
            message: monetagError.message,
          });
          const existingErrors = Array.isArray(result.verificationErrors)
            ? result.verificationErrors
            : [];
          result.verificationErrors = [
            ...existingErrors,
            {
              id: "monetag_task",
              reason: "Monetag rewards could not be claimed. Refresh and try again.",
            },
          ];
        } else {
          const monetagResult = object(monetagData);
          const monetagReward = Number(monetagResult?.totalReward);
          if (
            monetagResult?.success === true &&
            Number.isFinite(monetagReward) &&
            monetagReward > 0
          ) {
            const existingClaims = Array.isArray(result.claims)
              ? result.claims
              : [];
            result.claims = [
              ...existingClaims,
              { id: "monetag_task", reward: monetagReward },
            ];
            const currentTotal = Number(result.totalReward);
            result.totalReward =
              (Number.isFinite(currentTotal) ? currentTotal : 0) +
              monetagReward;
          } else if (
            monetagResult?.success !== true &&
            monetagResult?.code !== "already_claimed"
          ) {
            const existingErrors = Array.isArray(result.verificationErrors)
              ? result.verificationErrors
              : [];
            result.verificationErrors = [
              ...existingErrors,
              {
                id: "monetag_task",
                reason: monetagResult?.code === "not_ready"
                  ? "Monetag progress is not complete yet. Refresh and try again after reaching the daily target."
                  : "Monetag rewards could not be claimed. Refresh and try again.",
              },
            ];
          }
        }
      } else if (body?.monetagClaimRequested === true) {
        const monetagStatus = object(monetagStatusData);
        const status = monetagStatus?.status;
        const completionCount = Number(monetagStatus?.completionCount ?? 0);
        const dailyLimit = Number(monetagStatus?.dailyLimit ?? 0);
        const reason = typeof monetagStatus?.reason === "string"
          ? monetagStatus.reason
          : status === "verification_pending"
            ? "Monetag verification is still pending. Try again after the server confirms the task."
            : status === "available" &&
                Number.isInteger(completionCount) &&
                Number.isInteger(dailyLimit) &&
                dailyLimit > 0
              ? `Monetag progress is ${completionCount}/${dailyLimit}. Complete the remaining verified sessions to unlock the reward.`
              : status === "completed"
                ? "Today's Monetag task rewards have already been claimed."
                : "Monetag rewards are not currently ready. Refresh the task status and try again.";
        const existingErrors = Array.isArray(result.verificationErrors)
          ? result.verificationErrors
          : [];
        result.verificationErrors = [
          ...existingErrors,
          { id: "monetag_task", reason },
        ];
      }
    }

    return json(result);
  } catch (error) {
    return json(
      {
        success: false,
        error:
          error instanceof Error
            ? error.message
            : "Daily mission request failed.",
      },
      500,
    );
  }
});
