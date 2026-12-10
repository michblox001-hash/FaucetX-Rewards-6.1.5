import { createClient } from "npm:@supabase/supabase-js@2.57.4";
import {
  decryptSecret,
  encryptSecret,
  hmacSha256Hex,
  normalizeVerificationCode,
  parseTelegramBotLink,
  randomOpaqueToken,
  randomVerificationCode,
  sha256Hex,
  verifyBotCallbackSignature,
} from "../_shared/telegram-bot-campaign.ts";
import { notifyTelegramCampaignBudgetPause } from "../_shared/telegram-campaign-notification.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Allow-Headers": "Content-Type, Authorization, X-Client-Info, Apikey, X-FaucetX-Integration-Id, X-FaucetX-Timestamp, X-FaucetX-Signature",
};

const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? Deno.env.get("VITE_SUPABASE_URL");
const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
const encryptionKey = Deno.env.get("BOT_INTEGRATION_ENCRYPTION_KEY");
const telegramBotToken = Deno.env.get("TELEGRAM_BOT_TOKEN");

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

function object(value: unknown): JsonObject {
  return value && typeof value === "object" && !Array.isArray(value) ? value as JsonObject : {};
}

function text(value: unknown, maxLength = 1000): string | null {
  if (typeof value !== "string") return null;
  const clean = value.replace(/[\u0000-\u001f\u007f]/g, " ").trim();
  return clean && clean.length <= maxLength ? clean : null;
}

function statusError(message: string, status = 400) {
  return Object.assign(new Error(message), { status });
}

async function authenticateUser(req: Request) {
  const match = /^Bearer\s+(.+)$/i.exec(req.headers.get("Authorization") ?? "");
  if (!match) throw statusError("Bearer authentication is required.", 401);
  const { data, error } = await supabase.auth.getUser(match[1]);
  if (error || !data.user) throw statusError("Invalid or expired authentication token.", 401);
  return data.user;
}

async function requireAdvertiser(userId: string) {
  const { data, error } = await supabase.from("advertisers")
    .select("id,status")
    .eq("user_id", userId)
    .maybeSingle();
  if (error) throw new Error("Unable to validate advertiser ownership.");
  if (!data || data.status !== "active") throw statusError("An active advertiser account is required.", 403);
  return data;
}

async function requireAdmin(userId: string) {
  const { data, error } = await supabase.from("admin_users")
    .select("user_id").eq("user_id", userId).maybeSingle();
  if (error) throw new Error("Unable to validate administrator permissions.");
  if (!data) throw statusError("Administrator access required.", 403);
}

async function requireSuperAdmin(userId: string) {
  const { data, error } = await supabase.from("admin_users")
    .select("user_id").eq("user_id", userId).eq("role", "super_admin").maybeSingle();
  if (error) throw new Error("Unable to validate super administrator permissions.");
  if (!data) throw statusError("Super administrator access required.", 403);
}

async function requireCampaignIntegration(
  advertiserId: string,
  integrationId: string,
  botLink: NonNullable<ReturnType<typeof parseTelegramBotLink>>,
) {
  const { data: integration, error } = await supabase.from("telegram_bot_integrations")
    .select("id,bot_username,status,affiliate_tracking_status,last_tested_at")
    .eq("id", integrationId).eq("advertiser_id", advertiserId).maybeSingle();
  if (error) throw new Error("Unable to validate advertiser bot integration.");
  if (!integration || integration.status !== "active" ||
      integration.bot_username.toLowerCase() !== botLink.username.toLowerCase()) {
    throw statusError("Connect and verify this exact Telegram bot before submitting.", 409);
  }
  if (!integration.last_tested_at) {
    throw statusError("Run the authenticated integration test from your bot server before submitting.", 409);
  }
  if (botLink.affiliateReference && integration.affiliate_tracking_status !== "supported") {
    throw statusError("Affiliate tracking has not passed the integration setup check.", 409);
  }
  return integration;
}

async function telegramGetMe(token: string): Promise<{ id: number; username: string }> {
  let response: Response;
  try {
    response = await fetch(`https://api.telegram.org/bot${token}/getMe`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: "{}",
      signal: AbortSignal.timeout(8000),
    });
  } catch {
    throw statusError("Telegram is temporarily unavailable; integration identity was not verified.", 503);
  }
  const payload = object(await response.json().catch(() => null));
  const bot = object(payload.result);
  if (!response.ok || payload.ok !== true || !Number.isSafeInteger(bot.id) || typeof bot.username !== "string") {
    throw statusError("Telegram did not verify this bot token or bot identity.", 400);
  }
  return { id: Number(bot.id), username: bot.username };
}

async function rpc(name: string, args: JsonObject) {
  const { data, error } = await supabase.rpc(name, args);
  if (error) throw new Error(error.message);
  return data;
}

async function notifyPausedBotCampaignSession(
  sessionId: string,
  result: JsonObject,
): Promise<void> {
  if (result.paused_now !== true) return;
  const { data: session, error } = await supabase.from("task_sessions")
    .select("task_id")
    .eq("id", sessionId)
    .maybeSingle();
  if (error || !session) {
    console.error("Unable to resolve Bot campaign session for pause notification", { sessionId, error });
    return;
  }
  await notifyTelegramCampaignBudgetPause(
    supabase,
    telegramBotToken,
    session.task_id,
    result,
  );
}

function requireServiceRole(req: Request) {
  const match = /^Bearer\s+(.+)$/i.exec(req.headers.get("Authorization") ?? "");
  if (!serviceRoleKey || match?.[1] !== serviceRoleKey) {
    throw statusError("Service authentication required.", 401);
  }
}

async function createTelegramWizardIntegrationChallenge(req: Request, body: JsonObject): Promise<Response> {
  requireServiceRole(req);
  const telegramId = Number(body.telegram_user_id);
  if (!Number.isSafeInteger(telegramId) || telegramId <= 0) {
    return json({ success: false, error: "Telegram identity is required." }, 400);
  }
  const { data: profile, error: profileError } = await supabase.from("profiles")
    .select("id").eq("telegram_id", telegramId).maybeSingle();
  if (profileError) throw new Error("Unable to resolve the linked Telegram account.");
  if (!profile) throw statusError("Link this Telegram account to FaucetX first.", 403);
  await requireAdvertiser(profile.id);
  const challenge = randomOpaqueToken(32);
  const result = object(await rpc("create_telegram_bot_integration_challenge", {
    p_user_id: profile.id,
    p_challenge_hash: await sha256Hex(challenge),
  }));
  if (typeof result.expires_at !== "string") {
    throw new Error("Unable to create the Bot integration setup challenge.");
  }
  return json({
    success: true,
    challenge,
    expires_at: result.expires_at,
    connect_endpoint: `${supabaseUrl}/functions/v1/telegram-bot-campaign`,
  });
}

async function persistedWizardBotCampaign(taskId: string, advertiserId: string, duplicate: boolean) {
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
    .eq("campaign_type", "bot")
    .maybeSingle();
  if (campaignError || !campaign) {
    throw new Error("FaucetX could not confirm Bot campaign ownership. Check My Ads before retrying.");
  }
  if (!duplicate && task.status !== "pending_approval") {
    throw new Error("Campaign was created in an unexpected state. Contact FaucetX support before retrying.");
  }
  return { task_id: task.id, status: task.status, campaign_type: "bot" };
}

async function submitTelegramWizard(req: Request, body: JsonObject): Promise<Response> {
  requireServiceRole(req);
  const telegramId = Number(body.telegram_user_id);
  const wizardId = text(body.wizard_id, 64);
  if (!Number.isSafeInteger(telegramId) || telegramId <= 0 || !wizardId) {
    return json({ success: false, error: "Telegram identity and wizard are required." }, 400);
  }
  const { data: profile, error: profileError } = await supabase.from("profiles")
    .select("id").eq("telegram_id", telegramId).maybeSingle();
  if (profileError) throw new Error("Unable to resolve the linked Telegram account.");
  if (!profile) throw statusError("Link this Telegram account to FaucetX before submitting.", 403);
  const advertiser = await requireAdvertiser(profile.id);
  const { data: wizard, error: wizardError } = await supabase.from("telegram_advertiser_wizards")
    .select("id,campaign_type,draft,status,step,version")
    .eq("id", wizardId).eq("profile_id", profile.id)
    .eq("telegram_user_id", telegramId).maybeSingle();
  if (wizardError) throw new Error("Unable to load campaign draft.");
  if (!wizard || wizard.campaign_type !== "bot" || !wizard.draft || typeof wizard.draft !== "object") {
    return json({ success: false, error: "Bot campaign draft not found." }, 404);
  }
  if (wizard.status === "submitted") {
    try {
      const data = object(await rpc("submit_telegram_advertiser_wizard", {
        p_profile_id: profile.id,
        p_telegram_user_id: telegramId,
        p_wizard_id: wizardId,
        p_verified_chat_id: null,
        p_verified_destination_url: null,
        p_bot_username: null,
        p_affiliate_tracking_status: null,
      }));
      if (data.success !== true || typeof data.task_id !== "string") {
        return json({ success: false, error: "The saved Bot campaign submission is unavailable." }, 409);
      }
      const persisted = await persistedWizardBotCampaign(data.task_id, advertiser.id, true);
      return json({ success: true, duplicate: true, ...persisted });
    } catch {
      return json({ success: false, error: "Unable to retrieve the saved Bot campaign submission." }, 409);
    }
  }
  if (wizard.status !== "collecting") {
    return json({ success: false, error: "Campaign draft is no longer active." }, 409);
  }
  const requestVersion = Number(body.wizard_version);
  if (wizard.step !== "review" || !Number.isSafeInteger(requestVersion) || requestVersion !== wizard.version) {
    return json({ success: false, error: "This Bot campaign review has expired. Reopen the latest draft before submitting." }, 409);
  }
  const draft = object(wizard.draft);
  const botLink = parseTelegramBotLink(draft.destination_url);
  if (!botLink || draft.objective !== "start_bot") {
    return json({ success: false, error: "A valid public Bot link and the supported start_bot objective are required." }, 400);
  }
  let data: JsonObject;
  try {
    data = object(await rpc("submit_telegram_advertiser_wizard", {
      p_profile_id: profile.id,
      p_telegram_user_id: telegramId,
      p_wizard_id: wizardId,
      p_verified_chat_id: null,
      p_verified_destination_url: botLink.url,
      p_bot_username: botLink.username,
      p_affiliate_tracking_status: "not_configured",
    }));
  } catch {
    return json({
      success: false,
      error: "FaucetX could not submit this Bot campaign. Check its required fields, configured budget and advertiser balance, then retry. Your draft is unchanged.",
    }, 409);
  }
  if (data.success !== true || typeof data.task_id !== "string") {
    return json({
      success: false,
      error: "FaucetX could not confirm the Bot campaign submission. Your draft is unchanged.",
    }, 409);
  }
  const persisted = await persistedWizardBotCampaign(
    data.task_id,
    advertiser.id,
    data.duplicate === true,
  );
  return json({ success: true, ...persisted });
}

interface IntegrationCredential {
  integration_id: string;
  bot_id: number;
  bot_username: string;
  status: string;
  secret: string;
}

async function getIntegrationCredential(integrationId: string): Promise<IntegrationCredential> {
  const result = object(await rpc("get_telegram_bot_integration_credential", {
    p_integration_id: integrationId,
  }));
  if (
    typeof result.encrypted_secret !== "string" ||
    typeof result.nonce !== "string" ||
    typeof result.bot_id !== "number" ||
    typeof result.bot_username !== "string" ||
    result.status !== "active"
  ) throw statusError("Advertiser bot integration is unavailable.", 403);
  if (!encryptionKey) throw new Error("BOT_INTEGRATION_ENCRYPTION_KEY is not configured.");
  const secret = await decryptSecret(result.encrypted_secret, result.nonce, encryptionKey);
  return {
    integration_id: String(result.integration_id),
    bot_id: result.bot_id,
    bot_username: result.bot_username,
    status: String(result.status),
    secret,
  };
}

async function integrationAuth(req: Request) {
  const integrationId = text(req.headers.get("X-FaucetX-Integration-Id"), 64);
  const match = /^Bearer\s+(.+)$/i.exec(req.headers.get("Authorization") ?? "");
  if (!integrationId || !match) throw statusError("Integration authentication is required.", 401);
  const credential = await getIntegrationCredential(integrationId);
  const expectedHash = await sha256Hex(credential.secret);
  const suppliedHash = await sha256Hex(match[1]);
  if (expectedHash.length !== suppliedHash.length) throw statusError("Invalid integration credentials.", 401);
  let mismatch = 0;
  for (let index = 0; index < expectedHash.length; index += 1) {
    mismatch |= expectedHash.charCodeAt(index) ^ suppliedHash.charCodeAt(index);
  }
  if (mismatch !== 0) throw statusError("Invalid integration credentials.", 401);
  const rate = await rpc("consume_telegram_bot_api_rate_limit", {
    p_integration_id: integrationId,
    p_limit: 60,
  });
  if (rate !== true) throw statusError("Integration rate limit exceeded.", 429);
  return { integrationId, credential };
}

async function handleUserAction(action: string, body: JsonObject, req: Request): Promise<Response> {
  const user = await authenticateUser(req);

  if (action === "admin_sponsor_context") {
    await requireSuperAdmin(user.id);
    return json(object(await rpc("get_admin_telegram_campaign_sponsor_context", {
      p_admin_user_id: user.id,
    })));
  }

  if (action === "create_integration_challenge") {
    let advertiserId: string;
    if (body.admin_sponsored === true) {
      await requireSuperAdmin(user.id);
      const sponsor = object(await rpc("get_admin_telegram_campaign_sponsor_context", {
        p_admin_user_id: user.id,
      }));
      if (typeof sponsor.advertiser_id !== "string") {
        throw new Error("Platform sponsor advertiser account is unavailable.");
      }
      advertiserId = sponsor.advertiser_id;
    } else {
      const advertiser = await requireAdvertiser(user.id);
      advertiserId = advertiser.id;
    }
    const challenge = randomOpaqueToken(32);
    const result = object(await rpc("create_telegram_bot_integration_challenge", {
      p_user_id: user.id,
      p_challenge_hash: await sha256Hex(challenge),
    }));
    return json({
      success: true,
      challenge,
      expires_at: result.expires_at,
      connect_endpoint: `${supabaseUrl}/functions/v1/telegram-bot-campaign`,
      advertiser_id: advertiserId,
    });
  }

  if (action === "integration_status") {
    let advertiserId: string;
    if (body.admin_sponsored === true) {
      await requireSuperAdmin(user.id);
      const sponsor = object(await rpc("get_admin_telegram_campaign_sponsor_context", {
        p_admin_user_id: user.id,
      }));
      if (typeof sponsor.advertiser_id !== "string") {
        throw new Error("Platform sponsor advertiser account is unavailable.");
      }
      advertiserId = sponsor.advertiser_id;
    } else {
      const advertiser = await requireAdvertiser(user.id);
      advertiserId = advertiser.id;
    }
    const { data, error } = await supabase.from("telegram_bot_integrations")
      .select("id,bot_username,status,affiliate_tracking_status,identity_verified_at,last_tested_at,created_at")
      .eq("advertiser_id", advertiserId)
      .order("created_at", { ascending: false });
    if (error) throw new Error("Unable to load Telegram Bot integration status.");
    return json({ success: true, integrations: data ?? [] });
  }

  if (action === "submit" || action === "admin_submit") {
    const adminSponsored = action === "admin_submit";
    if (adminSponsored) {
      await requireSuperAdmin(user.id);
      const sponsor = object(await rpc("get_admin_telegram_campaign_sponsor_context", {
        p_admin_user_id: user.id,
      }));
      if (typeof sponsor.advertiser_id !== "string") {
        throw new Error("Platform sponsor advertiser account is unavailable.");
      }
    } else {
      await requireAdvertiser(user.id);
    }
    const title = text(body.title, 80);
    const description = text(body.description, 300);
    const instructions = text(body.instructions, 1000);
    const botLink = parseTelegramBotLink(body.bot_url);
    const objective = text(body.objective, 32);
    const budget = Number(body.budget_usd);
    const advertiserCpcUsd = adminSponsored ? null : Number(body.cpc_usd);
    const dailyBudgetUsd = adminSponsored || body.daily_budget_usd == null
      ? null
      : Number(body.daily_budget_usd);
    const countries = body.country_targeting ?? [];
    const devices = body.device_targeting ?? [];
    if (!title || title.length < 3 || !description || description.length < 10 || !instructions || instructions.length < 3) {
      return json({ success: false, error: "Campaign title, description, and instructions are required." }, 400);
    }
    if (!botLink || objective !== "start_bot") {
      return json({ success: false, error: "Choose a valid public advertiser Bot link and the supported start_bot objective." }, 400);
    }
    if (!Number.isFinite(budget) || budget <= 0 ||
      Math.abs(budget * 100_000_000 - Math.round(budget * 100_000_000)) >= 1e-6 ||
      !Array.isArray(countries) || countries.length > 250 ||
      countries.some((country) => typeof country !== "string" || !/^[A-Z]{2}$/.test(country)) ||
      !Array.isArray(devices) || devices.length > 3 ||
      devices.some((device) => !["mobile", "desktop", "tablet"].includes(String(device)))) {
      return json({ success: false, error: "Budget or targeting settings are invalid." }, 400);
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
      dailyBudgetUsd > budget ||
      Math.abs(dailyBudgetUsd * 100_000_000 - Math.round(dailyBudgetUsd * 100_000_000)) >= 1e-6
    )) {
      return json({ success: false, error: "Daily budget must be positive, have at most eight decimal places, and not exceed total budget." }, 400);
    }
    if (!adminSponsored) {
      const { data: pricing, error: pricingError } = await supabase.from("platform_settings")
        .select("telegram_bot_minimum_cpc_usd,telegram_bot_platform_charge_usd,telegram_channel_geography_surcharge_usd")
        .eq("id", 1)
        .maybeSingle();
      if (pricingError) throw new Error("Unable to validate current Telegram Bot campaign pricing.");
      if (!pricing) throw new Error("Telegram Bot campaign pricing settings are unavailable.");
      const minimumCpc = Math.max(0.005, Number(pricing.telegram_bot_minimum_cpc_usd));
      const platformCharge = Number(pricing.telegram_bot_platform_charge_usd);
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
    const expiresAt = body.expires_at ? text(body.expires_at, 64) : null;
    if (body.expires_at && (!expiresAt || !Number.isFinite(Date.parse(expiresAt)) || Date.parse(expiresAt) <= Date.now())) {
      return json({ success: false, error: "Campaign end date must be in the future." }, 400);
    }
    const { data, error } = await supabase.rpc(
      adminSponsored
        ? "create_admin_sponsored_telegram_bot_campaign"
        : "create_telegram_bot_campaign_priced",
      {
      ...(adminSponsored
        ? { p_admin_user_id: user.id }
        : { p_advertiser_user_id: user.id }),
      p_integration_id: null,
      p_title: title,
      p_description: description,
      p_bot_url: botLink.url,
      p_bot_username: botLink.username,
      p_instructions: instructions,
      p_objective: objective,
      p_action_description: null,
      p_affiliate_tracking_status: "not_configured",
      p_budget_usd: budget,
      ...(!adminSponsored ? {
        p_advertiser_cpc_usd: advertiserCpcUsd,
        p_daily_budget_usd: dailyBudgetUsd,
      } : {}),
      p_country_targeting: countries,
      p_device_targeting: devices,
      p_expires_at: expiresAt,
      },
    );
    if (error) throw new Error(error.message);
    return json(object(data));
  }

  if (action === "start") {
    const taskId = text(body.task_id, 64);
    if (!taskId) return json({ success: false, error: "Campaign ID is required." }, 400);
    const { data: profile, error: profileError } = await supabase.from("profiles")
      .select("telegram_id").eq("id", user.id).maybeSingle();
    if (profileError) throw new Error("Unable to load linked Telegram identity.");
    if (profile?.telegram_id === null || profile?.telegram_id === undefined) {
      return json({ success: false, error: "Link your Telegram account before starting Bot campaigns." }, 409);
    }
    const telegramUserId = String(profile.telegram_id);
    if (!/^[0-9]{1,20}$/.test(telegramUserId)) {
      return json({ success: false, error: "Your linked Telegram identity is invalid." }, 409);
    }
    const { data: campaign, error: campaignError } = await supabase
      .from("telegram_channel_campaigns")
      .select("verification_method")
      .eq("task_id", taskId)
      .eq("campaign_type", "bot")
      .maybeSingle();
    if (campaignError) throw new Error("Unable to load Bot campaign verification settings.");
    if (!campaign) return json({ success: false, error: "Bot campaign was not found." }, 404);
    if (campaign.verification_method === "forwarded_message") {
      const result = object(await rpc("start_telegram_bot_forwarded_campaign_session", {
        p_user_id: user.id,
        p_task_id: taskId,
        p_country_code: text(body.country_code, 2) || null,
        p_device_type: text(body.device_type, 16) || null,
        p_telegram_user_id: telegramUserId,
      }));
      if (result.success !== true || typeof result.session_id !== "string") {
        return json({
          success: false,
          error: typeof result.error === "string" ? result.error : "Could not start this campaign.",
          error_code: result.error_code,
        }, 409);
      }
      return json({
        success: true,
        session_id: result.session_id,
        expires_at: result.expires_at,
        bot_url: result.bot_url,
        bot_username: result.bot_username,
        verification_method: "forwarded_message",
        status: "created",
      });
    }
    const referralToken = randomOpaqueToken(24);
    const code = randomVerificationCode();
    if (!encryptionKey) throw new Error("BOT_INTEGRATION_ENCRYPTION_KEY is not configured.");
    const encryptedToken = await encryptSecret(referralToken, encryptionKey);
    const encryptedCode = await encryptSecret(code, encryptionKey);
    const result = object(await rpc("start_telegram_bot_campaign_session", {
      p_user_id: user.id,
      p_task_id: taskId,
      p_country_code: text(body.country_code, 2) || null,
      p_device_type: text(body.device_type, 16) || null,
      p_telegram_user_id: telegramUserId,
      p_referral_token_hash: await sha256Hex(referralToken),
      p_referral_token_ciphertext: encryptedToken.ciphertext,
      p_referral_token_nonce: encryptedToken.nonce,
      p_verification_code_hash: await hmacSha256Hex(encryptionKey, code),
      p_verification_code_ciphertext: encryptedCode.ciphertext,
      p_verification_code_nonce: encryptedCode.nonce,
    }));
    if (result.success !== true || typeof result.session_id !== "string") {
      return json({
        success: false,
        error: typeof result.error === "string" ? result.error : "Could not start this campaign.",
        error_code: result.error_code,
      }, 409);
    }
    const botUsername = text(result.bot_username, 32);
    if (!botUsername || !/^[A-Za-z0-9_]{5,32}$/.test(botUsername)) {
      throw new Error("Advertiser bot identity is invalid.");
    }
    return json({
      success: true,
      session_id: result.session_id,
      expires_at: result.expires_at,
      bot_url: `https://t.me/${botUsername}?start=${referralToken}`,
      bot_username: botUsername,
      objective: result.objective,
      action_description: result.action_description,
      status: "created",
    });
  }

  if (action === "resume") {
    const sessionId = text(body.session_id, 64);
    if (!sessionId) return json({ success: false, error: "Task session is required." }, 400);
    const result = object(await rpc("get_telegram_bot_campaign_session", {
      p_user_id: user.id,
      p_session_id: sessionId,
    }));
    if (result.verification_method === "forwarded_message") {
      const expiresAt = typeof result.expires_at === "string"
        ? Date.parse(result.expires_at)
        : NaN;
      if (
        result.campaign_status !== "active" ||
        !Number.isFinite(expiresAt) ||
        expiresAt <= Date.now() ||
        ["expired", "rejected", "rewarded", "verified"].includes(String(result.status)) ||
        !["in_progress", "verification", "verification_failed"].includes(String(result.task_session_status)) ||
        typeof result.bot_url !== "string"
      ) {
        return json({ success: false, error: "This Bot campaign session is no longer active." }, 409);
      }
      return json({
        success: true,
        session_id: result.session_id,
        expires_at: result.expires_at,
        bot_url: result.bot_url,
        bot_username: result.bot_username,
        verification_method: "forwarded_message",
        status: result.status,
        task_session_status: result.task_session_status,
      });
    }
    if (result.campaign_status !== "active" || typeof result.expires_at !== "string" ||
      ["expired", "rejected", "rewarded", "verified"].includes(String(result.status)) ||
      !["in_progress", "verification", "verification_failed"].includes(String(result.task_session_status)) ||
      typeof result.integration_id !== "string" ||
      typeof result.referral_token_ciphertext !== "string" || typeof result.referral_token_nonce !== "string") {
      return json({ success: false, error: "This Bot campaign session is no longer active." }, 409);
    }
    const credential = await getIntegrationCredential(result.integration_id);
    if (credential.status !== "active") return json({ success: false, error: "The advertiser bot integration is inactive." }, 409);
    if (!encryptionKey) throw new Error("BOT_INTEGRATION_ENCRYPTION_KEY is not configured.");
    const token = await decryptSecret(
      result.referral_token_ciphertext,
      result.referral_token_nonce,
      encryptionKey,
    );
    return json({
      success: true,
      session_id: result.session_id,
      expires_at: result.expires_at,
      bot_url: `https://t.me/${text(result.bot_username, 32)}?start=${token}`,
      bot_username: result.bot_username,
      objective: result.objective,
      action_description: result.action_description,
      status: result.status,
      task_session_status: result.task_session_status,
      attempts_remaining: result.attempts_remaining,
    });
  }
  if (action === "submit_code") {
    const sessionId = text(body.session_id, 64);
    const code = normalizeVerificationCode(body.code);
    if (!sessionId) return json({ success: false, error: "Task session is required." }, 400);
    const session = object(await rpc("get_telegram_bot_campaign_session", {
      p_user_id: user.id,
      p_session_id: sessionId,
    }));
    if (session.verification_method === "forwarded_message") {
      return json({
        success: false,
        status: "pending",
        error_code: "forwarded_message_required",
        error: "Forward an actual message from the advertiser's bot instead of entering a code.",
      }, 409);
    }
    if (!code) return json({ success: false, error: "Enter the verification code in FX-XXXXXX format." }, 400);
    if (!encryptionKey) throw new Error("BOT_INTEGRATION_ENCRYPTION_KEY is not configured.");
    const result = object(await rpc("submit_telegram_bot_campaign_code", {
      p_session_id: sessionId,
      p_user_id: user.id,
      p_code_hash: await hmacSha256Hex(encryptionKey, code),
    }));
    await notifyPausedBotCampaignSession(sessionId, result);
    return json(result, result.success === false ? 409 : 200);
  }

  if (action === "manage_integration") {
    await requireAdmin(user.id);
    const integrationId = text(body.integration_id, 64);
    const integrationAction = text(body.integration_action, 16);
    if (!integrationId || !["suspend", "resume", "revoke"].includes(integrationAction ?? "")) {
      return json({ success: false, error: "Integration and valid administrator action are required." }, 400);
    }
    const { data: existingIntegration, error: lookupError } = await supabase.from("telegram_bot_integrations")
      .select("id,status").eq("id", integrationId).maybeSingle();
    if (lookupError) throw new Error("Unable to load advertiser bot integration.");
    if (!existingIntegration) return json({ success: false, error: "Bot integration was not found." }, 404);
    const { data: sponsoredCampaign, error: campaignLookupError } = await supabase
      .from("telegram_channel_campaigns")
      .select("task_id")
      .eq("bot_integration_id", integrationId)
      .eq("funding_source", "platform_sponsored")
      .limit(1)
      .maybeSingle();
    if (campaignLookupError) throw new Error("Unable to validate sponsored integration ownership.");
    if (sponsoredCampaign) await requireSuperAdmin(user.id);
    if (existingIntegration.status === "revoked" && integrationAction !== "revoke") {
      return json({ success: false, error: "Revoked integrations cannot be restored." }, 409);
    }
    if (integrationAction === "resume" && existingIntegration.status !== "suspended") {
      return json({ success: false, error: "Only suspended integrations can be resumed." }, 409);
    }
    const nextStatus = integrationAction === "suspend" ? "suspended"
      : integrationAction === "revoke" ? "revoked" : "active";
    const { error } = await supabase.from("telegram_bot_integrations")
      .update({ status: nextStatus, updated_at: new Date().toISOString() })
      .eq("id", integrationId);
    if (error) throw new Error("Unable to update advertiser bot integration.");
    return json({ success: true, status: nextStatus });
  }

  if (action === "bot_participants") {
    await requireAdmin(user.id);
    const taskId = text(body.task_id, 64);
    if (!taskId) return json({ success: false, error: "Campaign ID is required." }, 400);
    const participants = await rpc("get_telegram_bot_campaign_admin_sessions", {
      p_admin_user_id: user.id,
      p_task_id: taskId,
    });
    return json({ success: true, participants });
  }

  return json({ success: false, error: "Unsupported user action." }, 400);
}

async function handleIntegrationAction(action: string, body: JsonObject, req: Request): Promise<Response> {
  const { integrationId, credential } = await integrationAuth(req);

  if (action === "exchange") {
    const token = text(body.start_token, 64);
    const telegramUserId = text(body.telegram_user_id, 20);
    if (!token || !/^[A-Za-z0-9_-]{16,64}$/.test(token) || !telegramUserId || !/^[0-9]{1,20}$/.test(telegramUserId)) {
      return json({ success: false, error: "Start token and Telegram update user ID are required." }, 400);
    }
    const data = object(await rpc("exchange_telegram_bot_start_token", {
      p_integration_id: integrationId,
      p_telegram_user_id: telegramUserId,
      p_referral_token_hash: await sha256Hex(token),
    }));
    if (data.success !== true || typeof data.verification_code_ciphertext !== "string" ||
      typeof data.verification_code_nonce !== "string") {
      return json({ success: false, error: "This FaucetX start token is invalid or expired." }, 409);
    }
    if (!encryptionKey) throw new Error("BOT_INTEGRATION_ENCRYPTION_KEY is not configured.");
    const verificationCode = await decryptSecret(
      data.verification_code_ciphertext,
      data.verification_code_nonce,
      encryptionKey,
    );
    return json({
      success: true,
      verification_code: verificationCode,
      campaign_id: data.task_id,
      objective: data.objective,
      action_description: data.action_description,
      expires_at: data.expires_at,
      affiliate_reference: data.affiliate_reference,
      session_reference: token,
    });
  }

  if (action === "test") {
    const tested = await rpc("mark_telegram_bot_integration_tested", { p_integration_id: integrationId });
    if (tested !== true) return json({ success: false, error: "Integration is inactive." }, 409);
    return json({ success: true, bot_id: credential.bot_id, bot_username: credential.bot_username });
  }

  return json({ success: false, error: "Unsupported authenticated bot action." }, 400);
}

async function handleConnect(body: JsonObject): Promise<Response> {
  const challenge = text(body.challenge, 64);
  const botToken = text(body.bot_token, 512);
  const integrationSecret = text(body.integration_secret, 256);
  const affiliateTrackingStatus = text(body.affiliate_tracking_status, 16) ?? "not_configured";
  if (
    !challenge || !botToken || !integrationSecret ||
    new TextEncoder().encode(integrationSecret).length < 32 ||
    !["supported", "unsupported", "not_configured"].includes(affiliateTrackingStatus)
  ) {
    return json({ success: false, error: "A valid challenge, bot token, 32-byte integration secret, and affiliate status are required." }, 400);
  }
  if (!encryptionKey) throw new Error("BOT_INTEGRATION_ENCRYPTION_KEY is not configured.");
  const bot = await telegramGetMe(botToken);
  const encrypted = await encryptSecret(integrationSecret, encryptionKey);
  const result = object(await rpc("register_telegram_bot_integration", {
    p_challenge_hash: await sha256Hex(challenge),
    p_bot_id: bot.id,
    p_bot_username: bot.username,
    p_affiliate_tracking_status: affiliateTrackingStatus,
    p_encrypted_secret: encrypted.ciphertext,
    p_secret_nonce: encrypted.nonce,
  }));
  if (result.success !== true) return json({ success: false, error: "Bot integration could not be registered." }, 409);
  return json({
    success: true,
    integration_id: result.integration_id,
    bot_username: bot.username,
    callback_endpoint: `${supabaseUrl}/functions/v1/telegram-bot-campaign`,
    secret_configured: true,
    webhook_changed: false,
  });
}

async function handleCallback(req: Request, rawBody: string, body: JsonObject): Promise<Response> {
  const integrationId = text(req.headers.get("X-FaucetX-Integration-Id"), 64);
  const timestamp = text(req.headers.get("X-FaucetX-Timestamp"), 10);
  const signature = text(req.headers.get("X-FaucetX-Signature"), 128);
  if (!integrationId || !timestamp || !signature) {
    return json({ success: false, error: "Signed callback headers are required." }, 401);
  }
  const credential = await getIntegrationCredential(integrationId);
  const rate = await rpc("consume_telegram_bot_api_rate_limit", {
    p_integration_id: integrationId,
    p_limit: 60,
  });
  if (rate !== true) return json({ success: false, error: "Integration rate limit exceeded." }, 429);
  const validSignature = await verifyBotCallbackSignature(
    credential.secret,
    timestamp,
    rawBody,
    signature,
  );
  if (!validSignature) {
    await rpc("audit_telegram_bot_callback_security_event", {
      p_integration_id: integrationId,
      p_outcome: "invalid_signature",
      p_event_id: text(body.event_id, 128),
      p_timestamp: timestamp,
    });
    return json({ success: false, error: "Callback signature is invalid or expired." }, 401);
  }
  const sessionReference = text(body.session_reference, 64);
  const telegramUserId = text(body.telegram_user_id, 20);
  const eventId = text(body.event_id, 128);
  const eventType = text(body.event, 48);
  const botId = text(body.bot_id, 20);
  const campaignId = text(body.campaign_id, 64);
  if (
    !sessionReference || !/^[A-Za-z0-9_-]{16,64}$/.test(sessionReference) ||
    !telegramUserId || !/^[0-9]{1,20}$/.test(telegramUserId) ||
    !eventId || !/^[A-Za-z0-9._:-]{8,128}$/.test(eventId) ||
    !eventType || !["bot_start_verified", "interaction_completed", "advertiser_action_completed"].includes(eventType) ||
    !botId || !/^[0-9]{1,20}$/.test(botId) ||
    !campaignId || !/^[0-9a-f-]{36}$/i.test(campaignId)
  ) {
    await rpc("audit_telegram_bot_callback_security_event", {
      p_integration_id: integrationId,
      p_outcome: "invalid_payload",
      p_event_id: eventId,
      p_timestamp: timestamp,
    });
    return json({ success: false, error: "Callback event fields are invalid." }, 400);
  }
  if (BigInt(botId) !== BigInt(credential.bot_id)) {
    await rpc("audit_telegram_bot_callback_security_event", {
      p_integration_id: integrationId,
      p_outcome: "wrong_bot",
      p_event_id: eventId,
      p_timestamp: timestamp,
    });
    return json({ success: false, error: "Callback bot identity does not match the registered integration." }, 403);
  }
  const result = object(await rpc("record_telegram_bot_campaign_callback", {
    p_integration_id: integrationId,
    p_referral_token_hash: await sha256Hex(sessionReference),
    p_event_id: eventId,
    p_event_type: eventType,
    p_bot_id: botId,
    p_telegram_user_id: telegramUserId,
    p_campaign_id: campaignId,
  }));
  await notifyTelegramCampaignBudgetPause(supabase, telegramBotToken, campaignId, result);
  return json(result, result.success === false ? 409 : 200);
}

async function handleTelegramTaskAction(
  action: string,
  body: JsonObject,
  req: Request,
): Promise<Response> {
  if (req.headers.get("Authorization") !== `Bearer ${serviceRoleKey}`) {
    return json({ success: false, error: "Service authentication required." }, 401);
  }
  const telegramUserId = text(body.telegram_user_id, 20);
  if (!telegramUserId || !/^[0-9]{1,20}$/.test(telegramUserId)) {
    return json({ success: false, error: "A valid Telegram identity is required." }, 400);
  }
  const { data: profile, error: profileError } = await supabase.from("profiles")
    .select("id,telegram_id")
    .eq("telegram_id", telegramUserId)
    .maybeSingle();
  if (profileError) throw new Error("Unable to validate the linked Telegram identity.");
  if (!profile || String(profile.telegram_id) !== telegramUserId) {
    return json({ success: false, error: "Link a FaucetX profile first." }, 404);
  }

  if (action === "telegram_start") {
    const taskId = text(body.task_id, 64);
    if (!taskId || !/^[0-9a-f-]{36}$/i.test(taskId)) {
      return json({ success: false, error: "A valid Bot campaign is required." }, 400);
    }
    const { data: campaign, error: campaignError } = await supabase
      .from("telegram_channel_campaigns")
      .select("verification_method")
      .eq("task_id", taskId)
      .eq("campaign_type", "bot")
      .maybeSingle();
    if (campaignError) throw new Error("Unable to load Bot campaign verification settings.");
    if (!campaign) return json({ success: false, error: "Bot campaign was not found." }, 404);
    if (campaign.verification_method === "forwarded_message") {
      const result = object(await rpc("start_telegram_bot_forwarded_campaign_session", {
        p_user_id: profile.id,
        p_task_id: taskId,
        p_country_code: text(body.country_code, 2) || null,
        p_device_type: text(body.device_type, 16) || null,
        p_telegram_user_id: telegramUserId,
      }));
      if (result.success !== true || typeof result.session_id !== "string") {
        return json({
          success: false,
          error: typeof result.error === "string" ? result.error : "Could not start this campaign.",
          error_code: result.error_code,
        }, 409);
      }
      return json({
        success: true,
        session_id: result.session_id,
        expires_at: result.expires_at,
        bot_url: result.bot_url,
        bot_username: result.bot_username,
        verification_method: "forwarded_message",
        status: "created",
      });
    }
    const referralToken = randomOpaqueToken(24);
    const code = randomVerificationCode();
    if (!encryptionKey) throw new Error("BOT_INTEGRATION_ENCRYPTION_KEY is not configured.");
    const encryptedToken = await encryptSecret(referralToken, encryptionKey);
    const encryptedCode = await encryptSecret(code, encryptionKey);
    const result = object(await rpc("start_telegram_bot_campaign_session", {
      p_user_id: profile.id,
      p_task_id: taskId,
      p_country_code: null,
      p_device_type: null,
      p_telegram_user_id: telegramUserId,
      p_referral_token_hash: await sha256Hex(referralToken),
      p_referral_token_ciphertext: encryptedToken.ciphertext,
      p_referral_token_nonce: encryptedToken.nonce,
      p_verification_code_hash: await hmacSha256Hex(encryptionKey, code),
      p_verification_code_ciphertext: encryptedCode.ciphertext,
      p_verification_code_nonce: encryptedCode.nonce,
    }));
    if (result.success !== true || typeof result.session_id !== "string") {
      return json({
        success: false,
        error: typeof result.error === "string" ? result.error : "Could not start this campaign.",
        error_code: result.error_code,
      }, 409);
    }
    const botUsername = text(result.bot_username, 32);
    if (!botUsername || !/^[A-Za-z0-9_]{5,32}$/.test(botUsername)) {
      throw new Error("Advertiser bot identity is invalid.");
    }
    return json({
      success: true,
      session_id: result.session_id,
      expires_at: result.expires_at,
      bot_url: `https://t.me/${botUsername}?start=${referralToken}`,
      bot_username: botUsername,
      objective: result.objective,
      action_description: result.action_description,
      status: "created",
    });
  }

  if (action === "telegram_resume") {
    const sessionId = text(body.session_id, 64);
    if (!sessionId || !/^[0-9a-f-]{36}$/i.test(sessionId)) {
      return json({ success: false, error: "A valid task session is required." }, 400);
    }
    const result = object(await rpc("get_telegram_bot_campaign_session", {
      p_user_id: profile.id,
      p_session_id: sessionId,
    }));
    const expiresAt = typeof result.expires_at === "string" ? Date.parse(result.expires_at) : NaN;
    if (result.verification_method === "forwarded_message") {
      if (
        result.campaign_status !== "active" ||
        !Number.isFinite(expiresAt) ||
        expiresAt <= Date.now() ||
        ["expired", "rejected", "rewarded", "verified"].includes(String(result.status)) ||
        !["in_progress", "verification", "verification_failed"].includes(String(result.task_session_status)) ||
        typeof result.bot_url !== "string"
      ) {
        return json({ success: false, error: "This Bot campaign session is no longer active." }, 409);
      }
      return json({
        success: true,
        session_id: result.session_id,
        expires_at: result.expires_at,
        bot_url: result.bot_url,
        bot_username: result.bot_username,
        verification_method: "forwarded_message",
        status: result.status,
        task_session_status: result.task_session_status,
      });
    }
    if (result.campaign_status !== "active" || !Number.isFinite(expiresAt) ||
      expiresAt <= Date.now() ||
      ["expired", "rejected", "rewarded", "verified"].includes(String(result.status)) ||
      !["in_progress", "verification", "verification_failed"].includes(String(result.task_session_status)) ||
      typeof result.integration_id !== "string" ||
      typeof result.referral_token_ciphertext !== "string" || typeof result.referral_token_nonce !== "string") {
      return json({ success: false, error: "This Bot campaign session is no longer active." }, 409);
    }
    await getIntegrationCredential(result.integration_id);
    if (!encryptionKey) throw new Error("BOT_INTEGRATION_ENCRYPTION_KEY is not configured.");
    const token = await decryptSecret(
      result.referral_token_ciphertext,
      result.referral_token_nonce,
      encryptionKey,
    );
    const botUsername = text(result.bot_username, 32);
    if (!botUsername || !/^[A-Za-z0-9_]{5,32}$/.test(botUsername)) {
      throw new Error("Advertiser bot identity is invalid.");
    }
    return json({
      success: true,
      session_id: result.session_id,
      expires_at: result.expires_at,
      bot_url: `https://t.me/${botUsername}?start=${token}`,
      bot_username: botUsername,
      objective: result.objective,
      action_description: result.action_description,
      status: result.status,
      task_session_status: result.task_session_status,
      attempts_remaining: result.attempts_remaining,
    });
  }

  const sessionId = text(body.session_id, 64);
  const code = normalizeVerificationCode(body.code);
  if (!sessionId || !/^[0-9a-f-]{36}$/i.test(sessionId)) {
    return json({ success: false, error: "Enter the verification code in FX-XXXXXX format." }, 400);
  }
  const session = object(await rpc("get_telegram_bot_campaign_session", {
    p_user_id: profile.id,
    p_session_id: sessionId,
  }));
  if (session.verification_method === "forwarded_message") {
    return json({
      success: false,
      status: "pending",
      error_code: "forwarded_message_required",
      error: "Forward an actual message from the advertiser's bot instead of entering a code.",
    }, 409);
  }
  if (!code) return json({ success: false, error: "Enter the verification code in FX-XXXXXX format." }, 400);
  if (!encryptionKey) throw new Error("BOT_INTEGRATION_ENCRYPTION_KEY is not configured.");
  const result = object(await rpc("submit_telegram_bot_campaign_code", {
    p_session_id: sessionId,
    p_user_id: profile.id,
    p_code_hash: await hmacSha256Hex(encryptionKey, code),
  }));
  await notifyPausedBotCampaignSession(sessionId, result);
  return json(result);
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: corsHeaders });
  if (req.method !== "POST") return json({ success: false, error: "Method not allowed." }, 405);

  let rawBody: string;
  let body: JsonObject;
  try {
    rawBody = await req.text();
    if (rawBody.length > 32_768) return json({ success: false, error: "Request body is too large." }, 413);
    const parsed: unknown = JSON.parse(rawBody);
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) throw new Error("Invalid body");
    body = parsed as JsonObject;
  } catch {
    return json({ success: false, error: "Invalid JSON request body." }, 400);
  }

  try {
    const action = text(body.action, 32);
    if (action === "telegram_create_integration_challenge") {
      return await createTelegramWizardIntegrationChallenge(req, body);
    }
    if (action === "telegram_wizard_submit") {
      return await submitTelegramWizard(req, body);
    }
    if (action === "connect") return await handleConnect(body);
    if (action === "callback") return await handleCallback(req, rawBody, body);
    if (action && ["telegram_start", "telegram_resume", "telegram_submit_code"].includes(action)) {
      return await handleTelegramTaskAction(action, body, req);
    }
    if (action === "exchange" || action === "test") return await handleIntegrationAction(action, body, req);
    if (!action) return json({ success: false, error: "Action is required." }, 400);
    return await handleUserAction(action, body, req);
  } catch (error) {
    const status = Number((error as { status?: number }).status) || 500;
    const message = error instanceof Error ? error.message : "Telegram Bot campaign request failed.";
    return json({ success: false, error: message }, status);
  }
});
