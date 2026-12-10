import { createClient } from "npm:@supabase/supabase-js@2.57.4";
import { classifyGroupStartMembership } from "../_shared/telegram-group-membership.ts";
import { hasValidInternalServiceSecret } from "../_shared/internal-service-auth.ts";
import { settleAfterTelegramMembershipCheck } from "../_shared/telegram-membership-settlement.ts";
import { notifyTelegramCampaignBudgetPause } from "../_shared/telegram-campaign-notification.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Allow-Headers": "Content-Type, Authorization, X-Client-Info, Apikey, X-FaucetX-Internal-Secret, X-FaucetX-Request-Id",
};

const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? Deno.env.get("VITE_SUPABASE_URL");
const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
const internalServiceSecret = Deno.env.get("FAUCETX_INTERNAL_SERVICE_SECRET");
const telegramBotToken = Deno.env.get("TELEGRAM_BOT_TOKEN");
const adminVerificationMaxAgeMs = 15 * 60 * 1000;

if (!supabaseUrl || !serviceRoleKey) {
  throw new Error("Missing SUPABASE_URL or SUPABASE_SERVICE_ROLE_KEY.");
}

const supabase = createClient(supabaseUrl, serviceRoleKey, {
  auth: { autoRefreshToken: false, persistSession: false },
});

type JsonObject = Record<string, unknown>;

function json(body: JsonObject, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}

function withRequestId(response: Response, requestId: string): Response {
  const headers = new Headers(response.headers);
  headers.set("X-FaucetX-Request-Id", requestId);
  return new Response(response.body, {
    status: response.status,
    statusText: response.statusText,
    headers,
  });
}

function safeDiagnosticText(value: unknown): string {
  if (typeof value !== "string") return "Campaign request failed.";
  let message = value.slice(0, 1000);
  for (const secret of [serviceRoleKey, internalServiceSecret, telegramBotToken]) {
    if (secret) message = message.split(secret).join("[REDACTED]");
  }
  return message
    .replace(/\bBearer\s+\S+/gi, "Bearer [REDACTED]")
    .replace(/\beyJ[A-Za-z0-9_-]*\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b/g, "[REDACTED TOKEN]")
    .replace(/((?:secret|token|password|api[_-]?key)\s*[=:]\s*)[^,\s;]+/gi, "$1[REDACTED]");
}

function text(value: unknown, maxLength = 1000): string | null {
  if (typeof value !== "string") return null;
  const clean = value.replace(/[\u0000-\u001f\u007f]/g, " ").trim().slice(0, maxLength);
  return clean || null;
}

function object(value: unknown): JsonObject {
  return value && typeof value === "object" && !Array.isArray(value) ? value as JsonObject : {};
}

function publicChannel(value: unknown): { username: string; url: string } | null {
  const candidate = text(value, 2048);
  if (!candidate) return null;
  const username = candidate.startsWith("@")
    ? candidate.slice(1)
    : (() => {
      try {
        const url = new URL(candidate.startsWith("t.me/") ? `https://${candidate}` : candidate);
        if (
          url.protocol !== "https:" ||
          url.hostname.toLowerCase() !== "t.me" ||
          url.username ||
          url.password ||
          url.search ||
          url.hash
        ) return null;
        const path = url.pathname.split("/").filter(Boolean);
        return path.length === 1 ? path[0] ?? null : null;
      } catch {
        return null;
      }
    })();
  if (!username || !/^[A-Za-z0-9_]{5,32}$/.test(username)) return null;
  return { username, url: `https://t.me/${username}` };
}

function telegramGroupTarget(value: unknown): { url: string; username: string | null; isPrivate: boolean } | null {
  const candidate = text(value, 2048);
  if (!candidate) return null;
  const publicGroup = publicChannel(candidate);
  if (publicGroup) return { ...publicGroup, isPrivate: false };
  try {
    const url = new URL(candidate.startsWith("t.me/") ? `https://${candidate}` : candidate);
    if (
      url.protocol !== "https:" ||
      url.hostname.toLowerCase() !== "t.me" ||
      url.username ||
      url.password ||
      url.search ||
      url.hash
    ) return null;
    const path = url.pathname.replace(/\/+$/, "");
    if (!/^\/(?:\+[A-Za-z0-9_-]{8,}|joinchat\/[A-Za-z0-9_-]{8,})$/.test(path)) return null;
    return { url: `https://t.me${path}`, username: null, isPrivate: true };
  } catch {
    return null;
  }
}

async function telegram(method: string, params: JsonObject): Promise<JsonObject> {
  if (!telegramBotToken) throw new Error("FaucetX Telegram verification is not configured.");
  let response: Response;
  try {
    response = await fetch(`https://api.telegram.org/bot${telegramBotToken}/${method}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(params),
      signal: AbortSignal.timeout(8000),
    });
  } catch {
    throw new Error("Telegram is temporarily unavailable. Please try again.");
  }
  const payload = await response.json().catch(() => null) as JsonObject | null;
  if (!response.ok || payload?.ok !== true) {
    const errorCode = Number(payload?.error_code);
    const description = text(payload?.description, 500);
    const appError = (message: string) => Object.assign(new Error(message), {
      status: errorCode === 400 || errorCode === 403 ? 400 : response.status || 502,
      code: Number.isFinite(errorCode) ? String(errorCode) : undefined,
      stage: "telegram_api",
      action: method,
      telegram_description: description ?? undefined,
    });
    if (method === "getChat") {
      throw appError("FaucetX cannot access that Telegram chat. Check the destination and make sure the chat is available.");
    }
    if (method === "getChatMember" && (errorCode === 400 || errorCode === 403)) {
      throw appError("FaucetX cannot inspect membership in that chat. Check the destination and add the bot as an administrator.");
    }
    throw appError("Telegram is temporarily unavailable. Please try again.");
  }
  return object(payload.result);
}

async function verifyBotAdmin(channel: { username: string; url: string }) {
  const chat = await telegram("getChat", { chat_id: `@${channel.username}` });
  if (chat.type !== "channel") throw new Error("The Telegram destination must be a public channel.");
  const actualUsername = text(chat.username, 32);
  if (!actualUsername || actualUsername.toLowerCase() !== channel.username.toLowerCase()) {
    throw new Error("Telegram did not resolve the requested public channel.");
  }
  const bot = await telegram("getMe", {});
  if (!Number.isInteger(bot.id)) throw new Error("FaucetX verification bot identity could not be verified.");
  const membership = await telegram("getChatMember", {
    chat_id: chat.id,
    user_id: bot.id,
  });
  const status = text(membership.status, 32);
  if (status !== "administrator" && status !== "creator") {
    throw new Error("Add the FaucetX verification bot to the channel as an administrator before submitting.");
  }
  return {
    chatId: String(chat.id),
    botStatus: status,
  };
}

async function verifyBotGroupAdmin(chatId: string) {
  if (!/^-?\d{5,20}$/.test(chatId)) {
    throw new Error("Enter the numeric Telegram group ID so bot access can be verified.");
  }
  const chat = await telegram("getChat", { chat_id: chatId });
  if (chat.type !== "group" && chat.type !== "supergroup") {
    throw new Error("The Telegram destination must be a group or supergroup.");
  }
  const bot = await telegram("getMe", {});
  if (!Number.isInteger(bot.id)) throw new Error("FaucetX verification bot identity could not be verified.");
  const membership = await telegram("getChatMember", { chat_id: chat.id, user_id: bot.id });
  const status = text(membership.status, 32);
  if (status !== "creator" && status !== "administrator") {
    throw new Error("Add the FaucetX verification bot as a group administrator before submitting.");
  }
  return {
    chatId: String(chat.id),
    chatType: chat.type,
    username: text(chat.username, 32),
    inviteLink: text(chat.invite_link, 2048),
    botStatus: status,
  };
}

async function authorize(req: Request) {
  const match = /^Bearer\s+(.+)$/i.exec(req.headers.get("Authorization") ?? "");
  if (!match) throw Object.assign(new Error("Bearer authentication is required."), { status: 401 });
  const { data, error } = await supabase.auth.getUser(match[1]);
  if (error || !data.user) throw Object.assign(new Error("Invalid or expired authentication token."), { status: 401 });
  return data.user;
}

async function requireInternalService(req: Request) {
  const valid = await hasValidInternalServiceSecret(req, internalServiceSecret);
  console.info(JSON.stringify({
    event: "telegram_campaign_internal_authentication",
    request_id: req.headers.get("x-faucetx-request-id"),
    internal_secret_configured: Boolean(internalServiceSecret?.trim()),
    internal_secret_header_present: Boolean(req.headers.get("x-faucetx-internal-secret")?.trim()),
    authenticated: valid,
  }));
  if (!valid) {
    throw Object.assign(new Error("Internal service authentication required."), { status: 401 });
  }
}

async function telegramWizardIdentity(telegramId: number): Promise<{
  profileId: string;
  advertiserId: string;
  adminTest: false;
}>;
async function telegramWizardIdentity(telegramId: number, allowAdminTest: true): Promise<{
  profileId: string;
  advertiserId: string | null;
  adminTest: boolean;
}>;
async function telegramWizardIdentity(telegramId: number, allowAdminTest = false) {
  const { data: profile, error: profileError } = await supabase.from("profiles")
    .select("id").eq("telegram_id", telegramId).maybeSingle();
  if (profileError) throw Object.assign(new Error(profileError.message), {
    code: profileError.code,
    database_code: profileError.code,
    database_message: profileError.message,
    stage: "profile_lookup",
  });
  if (!profile) throw Object.assign(new Error("Link this Telegram account to FaucetX before submitting."), { status: 403 });
  const { data: advertiser, error: advertiserError } = await supabase.from("advertisers")
    .select("id,status").eq("user_id", profile.id).maybeSingle();
  if (advertiserError) throw Object.assign(new Error(advertiserError.message), {
    code: advertiserError.code,
    database_code: advertiserError.code,
    database_message: advertiserError.message,
    stage: "advertiser_lookup",
  });
  let adminTest = false;
  if (allowAdminTest) {
    const { data: adminState, error: adminStateError } = await supabase.rpc(
      "telegram_bot_admin_state_for_user",
      { p_telegram_user_id: telegramId },
    );
    if (adminStateError || !adminState || typeof adminState !== "object" ||
        Array.isArray(adminState) ||
        typeof adminState["is_primary"] !== "boolean" ||
        typeof adminState["mode_enabled"] !== "boolean") {
      throw Object.assign(new Error("Unable to verify Bot Admin Mode for campaign verification."), {
        stage: "bot_admin_authorization",
      });
    }
    adminTest = adminState["is_primary"] && adminState["mode_enabled"];
  }
  if ((!advertiser || advertiser.status !== "active") && !adminTest) {
    throw Object.assign(new Error("An active advertiser account is required."), { status: 403 });
  }
  if (allowAdminTest) {
    return {
      profileId: profile.id as string,
      advertiserId: advertiser?.status === "active" ? advertiser.id as string : null,
      adminTest,
    };
  }
  return {
    profileId: profile.id as string,
    advertiserId: advertiser!.id as string,
    adminTest: false,
  };
}

async function verifyTelegramWizardAdmin(req: Request, body: JsonObject): Promise<Response> {
  await requireInternalService(req);
  const telegramId = Number(body.telegram_user_id);
  const wizardId = text(body.wizard_id, 64);
  if (!Number.isSafeInteger(telegramId) || telegramId <= 0 || !wizardId) {
    return json({ success: false, error: "Telegram identity and campaign draft are required." }, 400);
  }
  const identity = await telegramWizardIdentity(telegramId, true);
  const { data: wizard, error } = await supabase.from("telegram_advertiser_wizards")
    .select("id,campaign_type,draft,status,step,version,expires_at,admin_test_mode")
    .eq("id", wizardId)
    .eq("profile_id", identity.profileId)
    .eq("telegram_user_id", telegramId)
    .eq("status", "collecting")
    .maybeSingle();
  if (error) throw new Error("Unable to load campaign draft.");
  if (!wizard || Boolean(wizard.admin_test_mode) !== identity.adminTest ||
      new Date(wizard.expires_at).getTime() <= Date.now() ||
      !["channel", "group"].includes(wizard.campaign_type) ||
      wizard.step !== "verify_admin" || !wizard.draft || typeof wizard.draft !== "object") {
    return json({ success: false, error: "This channel or group draft is not awaiting administrator verification." }, 409);
  }

  const draft = object(wizard.draft);
  const destination = wizard.campaign_type === "group"
    ? telegramGroupTarget(draft.destination_url)
    : publicChannel(draft.destination_url);
  if (!destination) {
    return json({ success: false, error: "The campaign destination is invalid. Return to setup and correct it." }, 400);
  }

  let verified: { chatId: string; botStatus: string; username?: string | null };
  if (wizard.campaign_type === "group") {
    const groupId = text(draft.group_chat_id, 32);
    if (!groupId) return json({ success: false, error: "A numeric group ID is required." }, 400);
    const group = await verifyBotGroupAdmin(groupId);
    if (
      "isPrivate" in destination && !destination.isPrivate &&
      (!destination.username || group.username?.toLowerCase() !== destination.username.toLowerCase())
    ) {
      return json({ success: false, error: "The public group link does not match the group ID entered in setup." }, 400);
    }
    if (
      "isPrivate" in destination && destination.isPrivate &&
      (!group.inviteLink || telegramGroupTarget(group.inviteLink)?.url !== destination.url)
    ) {
      return json({ success: false, error: "FaucetX could not confirm that private invite link belongs to the verified group. Use the group's primary invite link or its public link." }, 400);
    }
    verified = group;
  } else {
    if (!("username" in destination) || !destination.username) {
      return json({ success: false, error: "Channel campaigns require a public channel link." }, 400);
    }
    verified = await verifyBotAdmin({
      username: destination.username,
      url: destination.url,
    });
  }

  const { data: unchanged, error: recheckError } = await supabase.from("telegram_advertiser_wizards")
    .select("id")
    .eq("id", wizardId)
    .eq("profile_id", identity.profileId)
    .eq("telegram_user_id", telegramId)
    .eq("status", "collecting")
    .eq("step", "verify_admin")
    .eq("version", wizard.version)
    .gt("expires_at", new Date().toISOString())
    .maybeSingle();
  if (recheckError) throw new Error("Unable to confirm the campaign draft is unchanged.");
  if (!unchanged) {
    return json({ success: false, error: "Campaign setup changed during verification. Please verify again." }, 409);
  }
  return json({
    success: true,
    verified_chat_id: verified.chatId,
    verified_destination_url: destination.url,
    wizard_version: wizard.version,
    verified_at: new Date().toISOString(),
  });
}

async function telegramWizardBotIdentity(req: Request, body: JsonObject): Promise<Response> {
  try {
    await requireInternalService(req);
  } catch (error) {
    throw Object.assign(error instanceof Error ? error : new Error("Internal service authentication required."), {
      stage: "internal_authentication",
    });
  }
  const telegramId = Number(body.telegram_user_id);
  const wizardId = text(body.wizard_id, 64);
  if (!Number.isSafeInteger(telegramId) || telegramId <= 0 || !wizardId) {
    return json({ success: false, error: "Telegram identity and campaign draft are required." }, 400);
  }
  const identity = await telegramWizardIdentity(telegramId);
  const stage = "draft_lookup";
  const { data: wizard, error } = await supabase.from("telegram_advertiser_wizards")
    .select("id")
    .eq("id", wizardId)
    .eq("profile_id", identity.profileId)
    .eq("telegram_user_id", telegramId)
    .in("campaign_type", ["channel", "group"])
    .eq("status", "collecting")
    .eq("step", "verify_admin")
    .gt("expires_at", new Date().toISOString())
    .maybeSingle();
  if (error) throw Object.assign(new Error(error.message), {
    code: error.code,
    database_code: error.code,
    database_message: error.message,
    stage,
  });
  if (!wizard) {
    return json({ success: false, error: "This campaign is not awaiting administrator verification." }, 409);
  }
  const bot = await telegram("getMe", {});
  const username = text(bot.username, 32);
  if (!username || !/^[A-Za-z0-9_]{5,32}$/.test(username)) {
    return json({ success: false, error: "FaucetX verification bot identity is temporarily unavailable." }, 503);
  }
  return json({ success: true, bot_username: username });
}

async function persistedWizardCampaign(
  taskId: string,
  advertiserId: string,
  campaignType: "channel" | "group",
  duplicate: boolean,
) {
  const { data: task, error: taskError } = await supabase.from("sponsored_tasks")
    .select("id,advertiser_id,status")
    .eq("id", taskId)
    .eq("advertiser_id", advertiserId)
    .maybeSingle();
  if (taskError || !task) {
    throw new Error("FaucetX could not confirm the campaign record. Check My Ads before retrying to avoid a duplicate submission.");
  }
  const { data: campaign, error: campaignError } = await supabase.from("telegram_channel_campaigns")
    .select("task_id,advertiser_id,campaign_type")
    .eq("task_id", taskId)
    .eq("advertiser_id", advertiserId)
    .maybeSingle();
  if (campaignError || !campaign || campaign.campaign_type !== campaignType) {
    throw new Error("FaucetX could not confirm the campaign type and ownership. Check My Ads before retrying.");
  }
  if (!duplicate && task.status !== "pending_approval") {
    throw new Error("Campaign was created in an unexpected state. Contact FaucetX support before retrying.");
  }
  return { task_id: task.id, status: task.status, campaign_type: campaign.campaign_type };
}

async function submitTelegramWizard(req: Request, body: JsonObject): Promise<Response> {
  await requireInternalService(req);
  const telegramId = Number(body.telegram_user_id);
  const wizardId = text(body.wizard_id, 64);
  if (!Number.isSafeInteger(telegramId) || telegramId <= 0 || !wizardId) {
    return json({ success: false, error: "Telegram identity and wizard are required." }, 400);
  }
  const identity = await telegramWizardIdentity(telegramId);
  const { data: wizard, error: wizardError } = await supabase.from("telegram_advertiser_wizards")
    .select("id,campaign_type,draft,status,step,version,expires_at")
    .eq("id", wizardId).eq("profile_id", identity.profileId)
    .eq("telegram_user_id", telegramId).maybeSingle();
  if (wizardError) throw new Error("Unable to load campaign draft.");
  if (!wizard || !["channel", "group"].includes(wizard.campaign_type) || !wizard.draft || typeof wizard.draft !== "object") {
    return json({ success: false, error: "Channel or group campaign draft not found." }, 404);
  }
  if (wizard.status === "submitted") {
    const { data, error } = await supabase.rpc("submit_telegram_advertiser_wizard", {
      p_profile_id: identity.profileId,
      p_telegram_user_id: telegramId,
      p_wizard_id: wizardId,
      p_verified_chat_id: null,
      p_verified_destination_url: null,
      p_bot_username: null,
      p_affiliate_tracking_status: null,
    });
    if (error) {
      return json({ success: false, error: "Unable to retrieve campaign submission status." }, 409);
    }
    const result = object(data);
    if (result.success !== true || typeof result.task_id !== "string") {
      return json({ success: false, error: "The saved campaign submission is unavailable." }, 409);
    }
    const persisted = await persistedWizardCampaign(
      result.task_id,
      identity.advertiserId,
      wizard.campaign_type,
      true,
    );
    return json({ success: true, duplicate: true, ...persisted });
  }
  if (wizard.status !== "collecting") {
    return json({ success: false, error: "Campaign draft is no longer active." }, 409);
  }
  if (new Date(wizard.expires_at).getTime() <= Date.now()) {
    return json({ success: false, error: "Campaign draft has expired. Resume or recreate it from My Ads." }, 409);
  }
  const requestVersion = Number(body.wizard_version);
  if (wizard.step !== "review" || !Number.isSafeInteger(requestVersion) || requestVersion !== wizard.version) {
    return json({ success: false, error: "This campaign review has expired. Reopen the latest draft before submitting." }, 409);
  }
  const draft = object(wizard.draft);
  const destination = wizard.campaign_type === "group"
    ? telegramGroupTarget(draft.destination_url)
    : publicChannel(draft.destination_url);
  if (!destination) {
    return json({ success: false, error: "The campaign destination link is invalid." }, 400);
  }
  const title = text(draft.title, 80);
  const description = text(draft.description, 300);
  const instructions = text(draft.instructions, 1000);
  const budget = Number(draft.budget_usd);
  if (!title || title.length < 3 || !description || description.length < 10 ||
      !instructions || instructions.length < 3 || !Number.isFinite(budget) || budget <= 0) {
    return json({ success: false, error: "Complete the campaign title, description, instructions, and budget before submitting." }, 400);
  }
  const verification = object(draft.admin_verification);
  const verifiedAt = typeof verification.verified_at === "string"
    ? Date.parse(verification.verified_at)
    : NaN;
  if (
    verification.wizard_id !== wizardId ||
    verification.wizard_version !== wizard.version ||
    verification.destination_url !== destination.url ||
    !Number.isFinite(verifiedAt) ||
    Date.now() - verifiedAt > adminVerificationMaxAgeMs ||
    verifiedAt > Date.now() + 30_000 ||
    (wizard.campaign_type === "group" && verification.group_chat_id !== draft.group_chat_id)
  ) {
    return json({ success: false, error: "Verify the FaucetX bot administrator status again before submitting." }, 409);
  }
  let verifiedChatId: string;
  if (wizard.campaign_type === "group") {
    const requestedChatId = text(draft.group_chat_id, 32);
    if (!requestedChatId) return json({ success: false, error: "A numeric group chat ID is required." }, 400);
    const verified = await verifyBotGroupAdmin(requestedChatId);
    if (
      destination && "isPrivate" in destination && !destination.isPrivate &&
      (!destination.username || verified.username?.toLowerCase() !== destination.username.toLowerCase())
    ) {
      return json({ success: false, error: "The public group URL does not match the verified group ID." }, 400);
    }
    if (
      destination && "isPrivate" in destination && destination.isPrivate &&
      (!verified.inviteLink || telegramGroupTarget(verified.inviteLink)?.url !== destination.url)
    ) {
      return json({ success: false, error: "The private invite link no longer matches the verified group. Verify the destination again." }, 409);
    }
    verifiedChatId = verified.chatId;
  } else {
    if (!("username" in destination) || !destination.username) {
      return json({ success: false, error: "Channel campaigns require a public channel link." }, 400);
    }
    const verified = await verifyBotAdmin({ username: destination.username, url: destination.url });
    verifiedChatId = verified.chatId;
  }
  if (verification.chat_id !== verifiedChatId) {
    return json({ success: false, error: "The verified Telegram destination has changed. Verify the bot again." }, 409);
  }
  const { data, error } = await supabase.rpc("submit_telegram_advertiser_wizard", {
    p_profile_id: identity.profileId,
    p_telegram_user_id: telegramId,
    p_wizard_id: wizardId,
    p_verified_chat_id: verifiedChatId,
    p_verified_destination_url: destination.url,
    p_bot_username: null,
    p_affiliate_tracking_status: null,
  });
  if (error) {
    return json({
      success: false,
      error: "FaucetX could not submit this campaign. Check the required fields, configured budget and advertiser balance, then retry. Your draft is unchanged.",
    }, 409);
  }
  const result = object(data);
  if (
    result.success === false &&
    result.error_code === "minimum_campaign_budget_not_met" &&
    Number.isFinite(Number(result.minimum_campaign_budget_usd)) &&
    Number.isFinite(Number(result.entered_budget_usd))
  ) {
    return json({
      success: false,
      error_code: result.error_code,
      minimum_campaign_budget_usd: Number(result.minimum_campaign_budget_usd),
      entered_budget_usd: Number(result.entered_budget_usd),
    });
  }
  if (
    result.success === false &&
    result.error_code === "insufficient_advertising_balance" &&
    Number.isFinite(Number(result.required_campaign_budget_usd)) &&
    Number.isFinite(Number(result.available_advertising_balance_usd))
  ) {
    return json({
      success: false,
      error_code: result.error_code,
      required_campaign_budget_usd: Number(result.required_campaign_budget_usd),
      available_advertising_balance_usd: Number(result.available_advertising_balance_usd),
    });
  }
  if (result.success !== true || typeof result.task_id !== "string") {
    return json({
      success: false,
      error: "FaucetX could not confirm the campaign submission. Your draft is unchanged.",
    }, 409);
  }
  const persisted = await persistedWizardCampaign(
    result.task_id,
    identity.advertiserId,
    wizard.campaign_type,
    result.duplicate === true,
  );
  return json({ success: true, ...persisted });
}

async function requireAdmin(userId: string) {
  const { data, error } = await supabase.from("admin_users").select("user_id").eq("user_id", userId).maybeSingle();
  if (error) throw new Error("Unable to validate administrator permissions.");
  if (!data) throw Object.assign(new Error("Administrator access required."), { status: 403 });
}

async function requireSuperAdmin(userId: string) {
  const { data, error } = await supabase.from("admin_users")
    .select("user_id").eq("user_id", userId).eq("role", "super_admin").maybeSingle();
  if (error) throw new Error("Unable to validate super administrator permissions.");
  if (!data) throw Object.assign(new Error("Super administrator access required."), { status: 403 });
}

async function taskAndCampaign(taskId: string) {
  const { data: task, error: taskError } = await supabase.from("sponsored_tasks")
    .select("id, title, status, task_config, expires_at")
    .eq("id", taskId)
    .maybeSingle();
  if (taskError) throw new Error("Unable to load Telegram Channel campaign.");
  if (!task || object(object(task.task_config).channel_campaign).version !== 1) {
    throw Object.assign(new Error("Telegram Channel campaign not found."), { status: 404 });
  }
  const { data: campaign, error: campaignError } = await supabase.from("telegram_channel_campaigns")
    .select("task_id, channel_url, channel_chat_id, retention_hours, retention_required, pricing_snapshot,campaign_type,bot_integration_id,verification_method,funding_source")
    .eq("task_id", taskId)
    .maybeSingle();
  if (campaignError) throw new Error("Unable to load Telegram Channel campaign configuration.");
  if (!campaign) throw new Error("Telegram Channel campaign configuration is missing.");
  return { task, campaign };
}

async function memberStatus(chatId: string, userId: number) {
  const result = await telegram("getChatMember", { chat_id: chatId, user_id: userId });
  const status = text(result.status, 32);
  return {
    status: status === "creator" || status === "administrator" || status === "member"
      ? status
      : status ?? "unknown",
    isMember: result.is_member === true,
  };
}

async function verifySessionMembership(
  userId: string,
  sessionId: string,
  action: "verify_initial" | "verify_retention",
): Promise<Response> {
  const { data: session, error: sessionError } = await supabase.from("task_sessions")
    .select("id, task_id, user_id, status, retention_deadline")
    .eq("id", sessionId)
    .maybeSingle();
  if (sessionError) throw new Error("Unable to load task participation.");
  if (!session || session.user_id !== userId) {
    return json({ success: false, error: "Task session not found." }, 404);
  }
  const { task, campaign } = await taskAndCampaign(session.task_id);
  if (!["channel", "group"].includes(campaign.campaign_type) || task.status !== "active") {
    return json({ success: false, error: "This campaign is no longer available." }, 409);
  }

  const { data: profile, error: profileError } = await supabase.from("profiles")
    .select("telegram_id")
    .eq("id", userId)
    .maybeSingle();
  if (profileError) throw new Error("Unable to load your verified Telegram account.");
  if (!profile?.telegram_id) {
    return json({
      success: false,
      error: `Link a verified Telegram account before checking ${campaign.campaign_type} membership.`,
    }, 409);
  }

  if (action === "verify_initial") {
    const result = await memberStatus(campaign.channel_chat_id, profile.telegram_id);
    const status = result.status;
    if (!["creator", "administrator", "member"].includes(status)) {
      const { error } = await supabase.from("task_verification_attempts").insert({
        session_id: session.id,
        user_id: userId,
        method: `telegram_${campaign.campaign_type}_initial_membership`,
        submitted_data: { membership_status: status },
        success: false,
        status: "not_joined",
        error_code: "not_joined",
        error: `Join the Telegram ${campaign.campaign_type} before verifying membership.`,
      });
      if (error) throw new Error("Unable to record the membership check.");
      return json({
        success: false,
        status: session.status,
        error_code: "not_joined",
        error: `Join the Telegram ${campaign.campaign_type} before verifying membership.`,
      }, 409);
    }

    const { data, error } = await supabase.rpc("record_telegram_channel_membership", {
      p_session_id: session.id,
      p_user_id: userId,
      p_chat_id: campaign.channel_chat_id,
      p_membership_status: status,
    });
    if (error) throw new Error(error.message);
    const instantSettlement = await settleAfterTelegramMembershipCheck(
      campaign.retention_required !== false,
      () => memberStatus(campaign.channel_chat_id, profile.telegram_id),
      async (membershipStatus) => {
        const { data: settlement, error: settlementError } = await supabase.rpc(
          "settle_telegram_channel_campaign_participation",
          {
            p_session_id: session.id,
            p_user_id: userId,
            p_membership_status: membershipStatus,
          },
        );
        if (settlementError) throw new Error(settlementError.message);
        return object(settlement);
      },
    );
    if (instantSettlement) {
      await notifyTelegramCampaignBudgetPause(
        supabase,
        telegramBotToken,
        session.task_id,
        instantSettlement,
      );
      return json(instantSettlement);
    }
    return json(object(data));
  }

  const { data: serverNowData, error: timeError } = await supabase.rpc("get_task_server_time");
  if (timeError) throw new Error("Unable to read the server clock.");
  const serverNow = new Date(String(serverNowData));
  const deadline = session.retention_deadline ? new Date(session.retention_deadline) : null;
  if (!deadline || !Number.isFinite(deadline.getTime())) {
    return json({ success: false, error: "Initial membership verification is required first." }, 409);
  }
  if (serverNow < deadline) {
    return json({
      success: false,
      status: session.status,
      error_code: "retention_pending",
      retention_deadline: deadline.toISOString(),
      server_now: serverNow.toISOString(),
      error: "The channel retention period has not ended yet.",
    }, 409);
  }

  const status = await memberStatus(campaign.channel_chat_id, profile.telegram_id);
  const { data, error } = await supabase.rpc("settle_telegram_channel_campaign_participation", {
    p_session_id: session.id,
    p_user_id: userId,
    p_membership_status: status.status,
  });
  if (error) throw new Error(error.message);
  const settlement = object(data);
  await notifyTelegramCampaignBudgetPause(
    supabase,
    telegramBotToken,
    session.task_id,
    settlement,
  );
  return json(settlement);
}

Deno.serve(async (req: Request) => {
  const suppliedRequestId = req.headers.get("x-faucetx-request-id");
  const requestId = suppliedRequestId && /^[0-9a-f-]{36}$/i.test(suppliedRequestId)
    ? suppliedRequestId
    : crypto.randomUUID();
  if (req.method === "OPTIONS") return withRequestId(new Response(null, { status: 204, headers: corsHeaders }), requestId);
  if (req.method !== "POST") {
    return withRequestId(json({ success: false, error: "Method not allowed.", request_id: requestId }, 405), requestId);
  }

  let body: JsonObject;
  try {
    const parsed: unknown = await req.json();
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) throw new Error("invalid");
    body = parsed as JsonObject;
  } catch {
    return withRequestId(json({
      success: false,
      error: "Invalid JSON request body.",
      request_id: requestId,
      stage: "request_validation",
    }, 400), requestId);
  }

  let action = text(body.action, 32) ?? "unknown";
  let stage = "action_dispatch";
  try {
    if (action === "telegram_wizard_bot_identity") {
      stage = "internal_authentication";
      console.info(JSON.stringify({ event: "telegram_campaign_internal_action_started", request_id: requestId, action, stage }));
      stage = "bot_identity_retrieval";
      const response = await telegramWizardBotIdentity(req, body);
      console.info(JSON.stringify({ event: "telegram_campaign_internal_action_completed", request_id: requestId, action, stage, http_status: response.status }));
      return withRequestId(response, requestId);
    }
    if (action === "telegram_verify_wizard_admin") {
      stage = "internal_authentication";
      console.info(JSON.stringify({ event: "telegram_campaign_internal_action_started", request_id: requestId, action, stage }));
      stage = "administrator_verification";
      const response = await verifyTelegramWizardAdmin(req, body);
      console.info(JSON.stringify({ event: "telegram_campaign_internal_action_completed", request_id: requestId, action, stage, http_status: response.status }));
      return withRequestId(response, requestId);
    }
    if (action === "telegram_wizard_submit") {
      stage = "internal_authentication";
      console.info(JSON.stringify({ event: "telegram_campaign_internal_action_started", request_id: requestId, action, stage }));
      stage = "campaign_submission";
      const response = await submitTelegramWizard(req, body);
      console.info(JSON.stringify({ event: "telegram_campaign_internal_action_completed", request_id: requestId, action, stage, http_status: response.status }));
      return withRequestId(response, requestId);
    }
    if (action === "telegram_verify_initial" || action === "telegram_verify_retention") {
      stage = "internal_authentication";
      await requireInternalService(req);
      const telegramUserId = text(body.telegram_user_id, 20);
      const sessionId = text(body.session_id, 64);
      if (!telegramUserId || !/^[0-9]{1,20}$/.test(telegramUserId)) {
        return json({ success: false, error: "A valid Telegram identity is required." }, 400);
      }
      if (!sessionId || !/^[0-9a-f-]{36}$/i.test(sessionId)) {
        return json({ success: false, error: "A valid task session is required." }, 400);
      }
      const { data: profile, error: profileError } = await supabase.from("profiles")
        .select("id, telegram_id")
        .eq("telegram_id", telegramUserId)
        .maybeSingle();
      if (profileError) throw new Error("Unable to validate the linked Telegram identity.");
      if (!profile || String(profile.telegram_id) !== telegramUserId) {
        return json({ success: false, error: "Link a FaucetX profile first." }, 404);
      }
      const verified = await verifySessionMembership(
        profile.id,
        sessionId,
        action === "telegram_verify_initial" ? "verify_initial" : "verify_retention",
      );
      if (verified.status >= 400) {
        return withRequestId(json({
          ...object(await verified.json()),
          request_id: requestId,
          action,
          stage: "membership_verification",
        }, verified.status), requestId);
      }
      return withRequestId(verified, requestId);
    }

    const user = await authorize(req);

    if (action === "admin_sponsor_context") {
      await requireSuperAdmin(user.id);
      const { data, error } = await supabase.rpc("get_admin_telegram_campaign_sponsor_context", {
        p_admin_user_id: user.id,
      });
      if (error) throw new Error(error.message);
      return json({ success: true, ...object(data) });
    }

    if (action === "admin_sponsor_fund_adjust") {
      await requireSuperAdmin(user.id);
      const amount = Number(body.amount_usd);
      const operation = text(body.fund_action, 16);
      const reference = text(body.reference, 128);
      const reason = text(body.reason, 500);
      if (!Number.isFinite(amount) || !operation || !reference || !reason) {
        return json({ success: false, error: "Action, amount, treasury reference, and reason are required." }, 400);
      }
      const { data, error } = await supabase.rpc("adjust_admin_telegram_campaign_sponsor_fund", {
        p_admin_user_id: user.id,
        p_action: operation,
        p_amount_usd: amount,
        p_reference: reference,
        p_reason: reason,
      });
      if (error) throw new Error(error.message);
      return json(object(data));
    }

    if (action === "submit" || action === "submit_group" || action === "admin_submit") {
      const adminSponsored = action === "admin_submit";
      if (adminSponsored) await requireSuperAdmin(user.id);
      const submissionRequestId = adminSponsored ? null : text(body.submission_request_id, 36);
      if (!adminSponsored && !submissionRequestId?.match(/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i)) {
        return json({ success: false, error: "A valid campaign submission request ID is required." }, 400);
      }
      const campaignType = adminSponsored
        ? text(body.campaign_type, 16)
        : action === "submit_group" ? "group" : "channel";
      if (campaignType !== "channel" && campaignType !== "group") {
        return json({ success: false, error: "Choose a Channel or Group campaign." }, 400);
      }
      const groupTarget = campaignType === "group" ? telegramGroupTarget(body.channel_url) : null;
      const channelTarget = campaignType === "channel" ? publicChannel(body.channel_url) : null;
      const destinationUrl = groupTarget?.url ?? channelTarget?.url;
      if (!destinationUrl) {
        return json({
          success: false,
          error: campaignType === "group"
            ? "Use a public https://t.me/groupname link or private https://t.me/+invitehash link."
            : "Use a public Telegram channel username or https://t.me/channel link.",
        }, 400);
      }
      const title = text(body.title, 80);
      const description = text(body.description, 300);
      const instructions = text(body.instructions, 1000);
      const retentionHours = Number(body.retention_hours);
      const budgetUsd = Number(body.budget_usd);
      const advertiserCpcUsd = adminSponsored ? null : Number(body.cpc_usd);
      const dailyBudgetUsd = adminSponsored || body.daily_budget_usd == null
        ? null
        : Number(body.daily_budget_usd);
      const countries = body.country_targeting ?? [];
      const devices = body.device_targeting ?? [];
      const endDate = body.expires_at ? text(body.expires_at, 64) : null;
      if (!title || title.length < 3 || !description || description.length < 10 || !instructions || instructions.length < 3) {
        return json({ success: false, error: "Campaign title, description, and instructions are required." }, 400);
      }
      if (!Number.isInteger(retentionHours) || !Number.isFinite(budgetUsd) || budgetUsd <= 0) {
        return json({ success: false, error: "A positive budget and whole-hour retention period are required." }, 400);
      }
      if (!adminSponsored) {
        const { data: budgetSettings, error: budgetSettingsError } = await supabase
          .from("platform_settings")
          .select("minimum_campaign_budget_usd")
          .eq("id", 1)
          .maybeSingle();
        if (budgetSettingsError || !budgetSettings) {
          throw new Error("Unable to load the current minimum campaign budget.");
        }
        const minimumBudget = Number(budgetSettings.minimum_campaign_budget_usd);
        if (!Number.isFinite(minimumBudget) || minimumBudget <= 0) {
          throw new Error("The current minimum campaign budget is unavailable.");
        }
        if (budgetUsd < minimumBudget) {
          return json({
            success: false,
            error_code: "minimum_campaign_budget_not_met",
            minimum_campaign_budget_usd: minimumBudget,
            entered_budget_usd: budgetUsd,
          });
        }
      }
      if (!adminSponsored && (
        advertiserCpcUsd === null ||
        !Number.isFinite(advertiserCpcUsd) ||
        advertiserCpcUsd < 0.005 ||
        Math.abs(advertiserCpcUsd * 100_000 - Math.round(advertiserCpcUsd * 100_000)) >= 1e-7
      )) {
        return json({ success: false, error: "Advertiser CPC must be at least $0.005 with up to five decimal places." }, 400);
      }
      if (!adminSponsored && dailyBudgetUsd !== null && (
        !Number.isFinite(dailyBudgetUsd) ||
        dailyBudgetUsd <= 0 ||
        dailyBudgetUsd > budgetUsd ||
        Math.abs(dailyBudgetUsd * 100_000_000 - Math.round(dailyBudgetUsd * 100_000_000)) >= 1e-6
      )) {
        return json({ success: false, error: "Daily budget must be positive, have at most eight decimal places, and not exceed total budget." }, 400);
      }
      if (
        !Array.isArray(countries) || countries.length > 250 ||
        countries.some((country) => typeof country !== "string" || !/^[A-Z]{2}$/.test(country))
      ) {
        return json({ success: false, error: "Country targeting contains invalid country codes." }, 400);
      }
      if (
        !Array.isArray(devices) || devices.length > 3 ||
        devices.some((device) => !["mobile", "desktop", "tablet"].includes(String(device)))
      ) {
        return json({ success: false, error: "Device targeting contains unsupported options." }, 400);
      }
      if (!adminSponsored) {
        const { data: pricing, error: pricingError } = await supabase.from("platform_settings")
          .select("telegram_chat_minimum_cpc_usd,telegram_chat_platform_charge_usd,telegram_channel_geography_surcharge_usd")
          .eq("id", 1)
          .maybeSingle();
        if (pricingError) throw new Error("Unable to validate current Telegram campaign pricing.");
        if (!pricing) throw new Error("Telegram campaign pricing settings are unavailable.");
        const minimumCpc = Math.max(0.005, Number(pricing.telegram_chat_minimum_cpc_usd));
        const platformCharge = Number(pricing.telegram_chat_platform_charge_usd);
        const geographySurcharge = Array.isArray(countries) && countries.length > 0
          ? Number(pricing.telegram_channel_geography_surcharge_usd)
          : 0;
        if (
          advertiserCpcUsd === null ||
          advertiserCpcUsd < minimumCpc ||
          !Number.isFinite(platformCharge) ||
          platformCharge < 0 ||
          platformCharge >= advertiserCpcUsd
        ) {
          return json({ success: false, error: "Advertiser CPC is below the configured campaign minimum or platform charge." }, 400);
        }
        if (dailyBudgetUsd !== null && dailyBudgetUsd < advertiserCpcUsd + geographySurcharge) {
          return json({ success: false, error: "Daily budget must cover at least one verified completion at the selected CPC." }, 400);
        }
      }
      let expiresAt: string | null = null;
      if (endDate) {
        const parsedEndDate = new Date(endDate);
        if (!Number.isFinite(parsedEndDate.getTime()) || parsedEndDate.getTime() <= Date.now()) {
          return json({ success: false, error: "Campaign end date must be in the future." }, 400);
        }
        expiresAt = parsedEndDate.toISOString();
      }
      const verifiedGroup = campaignType === "group"
        ? await verifyBotGroupAdmin(text(body.group_chat_id, 32) ?? "")
        : null;
      const verifiedChannelTarget = campaignType === "channel" ? publicChannel(body.channel_url) : null;
      const verifiedChannel = verifiedChannelTarget ? await verifyBotAdmin(verifiedChannelTarget) : null;
      if (
        groupTarget &&
        !groupTarget.isPrivate &&
        (
          !groupTarget.username ||
          verifiedGroup?.username?.toLowerCase() !== groupTarget.username.toLowerCase()
        )
      ) {
        return json({ success: false, error: "The public group URL does not match the verified group ID." }, 400);
      }
      const chatId = verifiedGroup?.chatId ?? verifiedChannel?.chatId;
      if (!chatId) throw new Error("Telegram group or channel could not be verified.");
      const rpcName = adminSponsored
        ? "create_admin_sponsored_telegram_campaign"
        : "submit_telegram_campaign_idempotent";
      const rpcArgs = adminSponsored ? {
        p_admin_user_id: user.id,
        p_campaign_type: campaignType,
        p_title: title,
        p_description: description,
        p_destination_url: destinationUrl,
        p_chat_id: chatId,
        p_instructions: instructions,
        p_retention_hours: retentionHours,
        p_budget_usd: budgetUsd,
        p_country_targeting: countries,
        p_device_targeting: devices,
        p_expires_at: expiresAt,
      } : {
          p_request_id: submissionRequestId,
          p_campaign_type: campaignType,
          p_advertiser_user_id: user.id,
          p_title: title,
          p_description: description,
          p_destination_url: destinationUrl,
          p_chat_id: chatId,
          p_instructions: instructions,
          p_retention_hours: retentionHours,
          p_retention_required: true,
          p_budget_usd: budgetUsd,
          p_advertiser_cpc_usd: advertiserCpcUsd,
          p_daily_budget_usd: dailyBudgetUsd,
          p_country_targeting: countries,
          p_device_targeting: devices,
          p_expires_at: expiresAt,
        };
      const { data, error } = await supabase.rpc(rpcName, rpcArgs);
      if (error) throw new Error(error.message);
      return json(object(data));
    }

    if (action === "manage") {
      const taskId = text(body.task_id, 64);
      const managementAction = text(body.management_action, 16);
      if (!taskId || !managementAction) return json({ success: false, error: "Campaign and action are required." }, 400);
      await requireAdmin(user.id);
      const { campaign } = await taskAndCampaign(taskId);
      const platformSponsored = campaign.funding_source === "platform_sponsored";
      if (platformSponsored) await requireSuperAdmin(user.id);
      if (managementAction === "approve") {
        if (campaign.campaign_type === "bot") {
          if (
            campaign.verification_method !== "forwarded_message" &&
            !campaign.bot_integration_id
          ) throw new Error("Campaign bot integration is missing.");
          const { data, error } = await supabase.rpc(
            platformSponsored
              ? "approve_admin_sponsored_telegram_bot_campaign"
              : "approve_telegram_bot_campaign",
            {
            p_task_id: taskId,
            p_admin_user_id: user.id,
            p_integration_id: campaign.bot_integration_id ?? null,
            },
          );
          if (error) throw new Error(error.message);
          return json(object(data));
        }
        let botStatus: string;
        let botChatId: string;
        if (campaign.campaign_type === "group") {
          const group = await verifyBotGroupAdmin(campaign.channel_chat_id);
          botChatId = group.chatId;
          botStatus = group.botStatus;
        } else {
          const channel = publicChannel(campaign.channel_url);
          if (!channel) throw new Error("Campaign channel URL is invalid.");
          const verified = await verifyBotAdmin(channel);
          botChatId = verified.chatId;
          botStatus = verified.botStatus;
        }
        const { data, error } = await supabase.rpc(
          platformSponsored
            ? "approve_admin_sponsored_telegram_campaign"
            : "approve_telegram_channel_campaign",
          {
          p_task_id: taskId,
          p_admin_user_id: user.id,
          p_verified_chat_id: botChatId,
          p_bot_status: botStatus,
          },
        );
        if (error) throw new Error(error.message);
        return json(object(data));
      }
      if (managementAction === "resume") {
        if (
          campaign.campaign_type === "bot" &&
          campaign.verification_method !== "forwarded_message"
        ) {
          const { data, error } = await supabase.from("telegram_bot_integrations")
            .select("id,status,last_tested_at")
            .eq("id", campaign.bot_integration_id)
            .maybeSingle();
          if (error) throw new Error("Unable to validate advertiser bot integration.");
          if (!data || data.status !== "active" || !data.last_tested_at) {
            throw new Error("Advertiser bot integration must be active and tested before resuming.");
          }
        } else if (campaign.campaign_type === "group") {
          if (!campaign.channel_chat_id) throw new Error("Campaign group chat ID is missing.");
          await verifyBotGroupAdmin(campaign.channel_chat_id);
        } else {
          const channel = publicChannel(campaign.channel_url);
          if (!channel) throw new Error("Campaign channel URL is invalid.");
          await verifyBotAdmin(channel);
        }
      }
      if (!["reject", "pause", "resume", "cancel"].includes(managementAction)) {
        return json({ success: false, error: "Unsupported campaign action." }, 400);
      }
      const { data, error } = await supabase.rpc("manage_telegram_channel_campaign", {
        p_task_id: taskId,
        p_admin_user_id: user.id,
        p_action: managementAction,
        p_reason: text(body.reason, 500),
      });
      if (error) throw new Error(error.message);
      return json(object(data));
    }

    if (action === "verify_initial" || action === "verify_retention") {
      const sessionId = text(body.session_id, 64);
      if (!sessionId) return json({ success: false, error: "Task session is required." }, 400);
      return await verifySessionMembership(
        user.id,
        sessionId,
        action,
      );
    }

    if (action === "start_group") {
      const taskId = text(body.task_id, 64);
      if (!taskId) return json({ success: false, error: "Group campaign ID is required." }, 400);
      const { task, campaign } = await taskAndCampaign(taskId);
      if (campaign.campaign_type !== "group" || task.status !== "active") {
        return json({ success: false, error: "This group campaign is not available." }, 409);
      }
      const { data: profile, error: profileError } = await supabase.from("profiles")
        .select("telegram_id")
        .eq("id", user.id)
        .maybeSingle();
      if (profileError) throw new Error("Unable to load your verified Telegram account.");
      if (!profile?.telegram_id) {
        return json({ success: false, error: "Link a verified Telegram account before starting a group campaign." }, 409);
      }
      const currentMembership = await memberStatus(campaign.channel_chat_id, profile.telegram_id);
      const eligibility = classifyGroupStartMembership(
        currentMembership.status,
        currentMembership.isMember,
      );
      if (!eligibility.eligible) {
        if (eligibility.reason === "unavailable") {
          return json({
            success: false,
            error_code: "membership_unavailable",
            error: "Telegram could not reliably confirm that you are not a group member.",
          }, 503);
        }
        return json({
          success: false,
          error_code: "already_group_member",
          error: "You are already a member of this group and are not eligible to start its new-member task.",
        }, 409);
      }
      const { data, error } = await supabase.rpc("start_telegram_group_campaign_participation", {
        p_user_id: user.id,
        p_task_id: taskId,
        p_country_code: text(body.country_code, 2),
        p_device_type: text(body.device_type, 16),
        p_membership_precheck: eligibility.evidence,
      });
      if (error) throw new Error(error.message);
      return json(object(data));
    }

    if (action === "expire_campaigns") {
      await requireAdmin(user.id);
      const { data, error } = await supabase.rpc("manage_expired_telegram_channel_campaigns");
      if (error) throw new Error(error.message);
      return json({ success: true, expired: data });
    }

    return withRequestId(json({ success: false, error: "Unsupported action.", request_id: requestId, action }, 400), requestId);
  } catch (error) {
    const status = error && typeof error === "object" && "status" in error
      && typeof error.status === "number" ? error.status : 500;
    const record = error && typeof error === "object" ? error as Record<string, unknown> : {};
    const errorMessage = safeDiagnosticText(error instanceof Error ? error.message : "Campaign request failed.");
    const databaseCode = typeof record["database_code"] === "string" ? record["database_code"] : undefined;
    const databaseMessage = typeof record["database_message"] === "string"
      ? safeDiagnosticText(record["database_message"])
      : undefined;
    const telegramDescription = typeof record["telegram_description"] === "string"
      ? safeDiagnosticText(record["telegram_description"])
      : undefined;
    const errorCode = typeof record["code"] === "string" ? record["code"] : undefined;
    console.error(JSON.stringify({
      event: "telegram_campaign_internal_action_failed",
      request_id: requestId,
      action,
      stage: typeof record["stage"] === "string" ? record["stage"] : stage,
      function_name: "telegram-channel-campaign",
      http_status: status,
      error: errorMessage,
      ...(errorCode ? { error_code: errorCode } : {}),
      ...(databaseCode ? { database_error_code: databaseCode } : {}),
    }));
    return withRequestId(json({
      success: false,
      error: errorMessage,
      ...(errorCode ? { code: errorCode } : {}),
      ...(databaseCode ? { database_code: databaseCode } : {}),
      ...(databaseMessage ? { database_message: databaseMessage } : {}),
      ...(telegramDescription ? { telegram_description: telegramDescription } : {}),
      request_id: requestId,
      action,
      stage: typeof record["stage"] === "string" ? record["stage"] : stage,
    }, status), requestId);
  }
});
