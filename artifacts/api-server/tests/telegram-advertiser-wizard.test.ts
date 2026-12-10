import assert from "node:assert/strict";
import test from "node:test";
import {
  nextTelegramAdvertiserStep,
  parseTelegramAdvertiserBotLink,
  parseTelegramAdvertiserCallback,
  parseTelegramAdvertiserResponse,
  parseTelegramAdvertiserSkipCallback,
  previousTelegramAdvertiserStep,
  skippedTelegramAdvertiserDraft,
  telegramAdvertiserSteps,
  campaignBudgetMeetsMinimum,
} from "../src/lib/telegram-advertiser-validation.ts";
import {
  telegramAdvertiserCampaignDashboard,
  telegramAdvertiserCampaignList,
  telegramAdvertiserAdminVerificationMessage,
  telegramAdvertiserReviewKeyboard,
  telegramAdvertiserSummary,
  insufficientAdvertisingBalanceMessage,
  minimumCampaignBudgetMessage,
} from "../src/lib/telegram-advertiser-format.ts";
import { handleTelegramAdvertiserCampaignCallback } from "../src/lib/telegram-advertiser-callback.ts";
import { parseTelegramBotLink } from "../../../supabase/functions/_shared/telegram-bot-campaign.ts";

test("campaign wizard validates destination, budget, retention and targeting inputs", () => {
  assert.deepEqual(parseTelegramAdvertiserResponse("destination_url", "https://t.me/ValidBot", "bot"), {
    key: "destination_url",
    value: "https://t.me/ValidBot",
  });
  assert.deepEqual(parseTelegramAdvertiserResponse("destination_url", "https://t.me/YourBotUsername", "bot"), {
    key: "destination_url",
    value: "https://t.me/YourBotUsername",
  });
  assert.match(String(parseTelegramAdvertiserResponse("destination_url", "@ValidBot", "bot")), /Bot link/);
  assert.deepEqual(parseTelegramAdvertiserResponse("countries", "us, gb"), {
    key: "countries",
    value: ["US", "GB"],
  });
  assert.match(String(parseTelegramAdvertiserResponse("countries", "USA")), /country codes/);
  assert.deepEqual(parseTelegramAdvertiserResponse("devices", "mobile,tablet"), {
    key: "devices",
    value: ["mobile", "tablet"],
  });
  assert.match(String(parseTelegramAdvertiserResponse("devices", "server")), /mobile, desktop/);
  assert.deepEqual(parseTelegramAdvertiserResponse("retention_hours", "48"), {
    key: "retention_hours",
    value: 48,
  });
  assert.match(String(parseTelegramAdvertiserResponse("retention_hours", "1.5")), /whole number/);
  assert.deepEqual(parseTelegramAdvertiserResponse("budget_usd", "12.5"), {
    key: "budget_usd",
    value: 12.5,
  });
  assert.match(String(parseTelegramAdvertiserResponse("budget_usd", "NaN")), /positive USD/);
  assert.deepEqual(parseTelegramAdvertiserResponse("cpc_usd", "0.005"), {
    key: "cpc_usd",
    value: 0.005,
  });
  assert.match(String(parseTelegramAdvertiserResponse("cpc_usd", "0.00499")), /at least \$0.00500/);
  assert.match(String(parseTelegramAdvertiserResponse("cpc_usd", "0.005001")), /five decimal places/);
  assert.deepEqual(parseTelegramAdvertiserResponse("daily_budget_usd", "No Daily Limit"), {
    key: "daily_budget_usd",
    value: null,
  });
  assert.deepEqual(parseTelegramAdvertiserResponse("daily_budget_usd", "2.50"), {
    key: "daily_budget_usd",
    value: 2.5,
  });
  assert.match(String(parseTelegramAdvertiserResponse("daily_budget_usd", "0")), /positive daily USD/);
  assert.match(String(parseTelegramAdvertiserResponse("expires_at", "2027-02-31")), /valid future date/);
  assert.match(String(parseTelegramAdvertiserResponse("countries", "none")), /2-letter country codes/);
  assert.match(String(parseTelegramAdvertiserResponse("devices", "none")), /mobile, desktop/);
  assert.match(String(parseTelegramAdvertiserResponse("expires_at", "none")), /YYYY-MM-DD/);
});

test("Channel and Group budget thresholds follow the current economy setting", () => {
  for (const minimum of [0.1, 1]) {
    assert.equal(campaignBudgetMeetsMinimum(0.05, minimum), false);
    assert.equal(campaignBudgetMeetsMinimum(0.09, minimum), false);
    assert.equal(campaignBudgetMeetsMinimum(0.1, minimum), minimum === 0.1);
    assert.equal(campaignBudgetMeetsMinimum(1, minimum), true);
  }
  assert.equal(campaignBudgetMeetsMinimum(1, 0), false);
  assert.equal(campaignBudgetMeetsMinimum(Number.NaN, 0.1), false);
});

test("Bot destinations accept only canonical Bot links and normalize the username", () => {
  assert.deepEqual(parseTelegramAdvertiserBotLink("https://t.me/ValidBot?start=abc_1"), {
    username: "ValidBot",
    url: "https://t.me/ValidBot?start=abc_1",
  });
  for (const value of [
    "https://t.me/+InviteCode123",
    "https://example.com/ValidBot",
    "https://t.me/ValidBot/extra",
    "https://t.me/ValidBot?start=",
    "https://t.me:8443/ValidBot",
    "not a url",
  ]) {
    assert.equal(parseTelegramAdvertiserBotLink(value), null, value);
    assert.match(String(parseTelegramAdvertiserResponse("destination_url", value, "bot")), /Only a Telegram Bot link/);
  }
  assert.equal(parseTelegramBotLink("https://t.me/+InviteCode123"), null);
  assert.equal(parseTelegramBotLink("https://example.com/ValidBot"), null);
  assert.equal(parseTelegramBotLink("https://t.me:8443/ValidBot"), null);
  assert.equal(parseTelegramBotLink("https://t.me/ValidBot")?.username, "ValidBot");
  assert.equal(parseTelegramBotLink("https://t.me/YourBotUsername")?.username, "YourBotUsername");
});

test("optional wizard skips save explicit no-retention and unrestricted targeting values", () => {
  assert.deepEqual(skippedTelegramAdvertiserDraft("retention_hours", { retention_hours: 12 }), {
    retention_hours: null,
    retention_required: false,
  });
  assert.deepEqual(skippedTelegramAdvertiserDraft("countries", { countries: ["US"] }), { countries: [] });
  assert.deepEqual(skippedTelegramAdvertiserDraft("devices", { devices: ["mobile"] }), { devices: [] });
  assert.deepEqual(skippedTelegramAdvertiserDraft("expires_at", { expires_at: "2027-01-01" }), { expires_at: null });
  assert.deepEqual(skippedTelegramAdvertiserDraft("daily_budget_usd", { daily_budget_usd: 2 }), { daily_budget_usd: null });
  assert.equal(skippedTelegramAdvertiserDraft("title", {}), null);
});

test("Skip callbacks are compact and reject malformed or unknown actions", () => {
  const wizardId = "01234567-89ab-cdef-0123-456789abcdef";
  assert.deepEqual(parseTelegramAdvertiserSkipCallback(`adw:${wizardId}:42:r`), {
    wizardId,
    version: 42,
    step: "retention_hours",
  });
  assert.equal(parseTelegramAdvertiserSkipCallback(`adw:${wizardId}:42:x`), null);
  assert.equal(parseTelegramAdvertiserSkipCallback(`adw:${wizardId}:42:r:extra`), null);
});

test("review callback actions keep submission and draft saving separate", () => {
  const wizardId = "01234567-89ab-cdef-0123-456789abcdef";
  const keyboard = telegramAdvertiserReviewKeyboard(wizardId, 42);
  assert.equal(keyboard.inline_keyboard.length, 1);
  assert.deepEqual(keyboard.inline_keyboard[0]?.map((button) => button.text), [
    "🚀 Submit Campaign",
    "💾 Save as Draft",
  ]);
  assert.deepEqual(
    keyboard.inline_keyboard[0]?.map((button) => button.callback_data),
    [`adw:${wizardId}:42:submit`, `adw:${wizardId}:42:draft`],
  );
  assert.deepEqual(parseTelegramAdvertiserCallback(`adw:${wizardId}:42:submit`), {
    wizardId,
    version: 42,
    action: "submit",
  });
  assert.deepEqual(parseTelegramAdvertiserCallback(`adw:${wizardId}:42:draft`), {
    wizardId,
    version: 42,
    action: "draft",
  });
  assert.equal(parseTelegramAdvertiserCallback(`adw:${wizardId}:42:submit:again`), null);
});

test("admin verification prompt uses and safely escapes the configured FaucetX bot identity", () => {
  const prompt = telegramAdvertiserAdminVerificationMessage("FaucetX_Bot");
  assert.match(prompt, /<code>@FaucetX_Bot<\/code>/);
  assert.match(prompt, /membership status/);
  assert.match(prompt, /does not need permission to post/);
  assert.match(telegramAdvertiserAdminVerificationMessage("<bot>"), /&lt;bot&gt;/);
});

test("minimum campaign budget messages use current configured and entered amounts", () => {
  for (const [minimum, entered, accepted] of [
    [0.1, 0.05, false],
    [0.1, 0.09, false],
    [0.1, 0.1, true],
    [0.1, 1, true],
    [1, 0.99, false],
    [1, 1, true],
  ] as const) {
    const message = minimumCampaignBudgetMessage(minimum, entered);
    assert.equal(campaignBudgetMeetsMinimum(entered, minimum), accepted);
    assert.ok(message.includes("MINIMUM CAMPAIGN BUDGET NOT MET"));
    assert.ok(message.includes(`minimum campaign budget is $${minimum.toFixed(2)} USD`));
    assert.ok(message.includes(`Your entered budget: $${entered.toFixed(2)} USD`));
  }
});

test("insufficient-balance message is emitted only for an authoritative shortfall and formats cents", () => {
  for (const [available, additional] of [[0, "7.99"], [3, "4.99"]] as const) {
    const message = insufficientAdvertisingBalanceMessage(7.99, available);
    assert.ok(message);
    assert.ok(message.includes(`Additional amount required: $${additional} USD`));
    assert.ok(message.includes("Required campaign budget: $7.99 USD"));
  }
  assert.equal(insufficientAdvertisingBalanceMessage(7.99, 7.99), null);
  assert.equal(insufficientAdvertisingBalanceMessage(7.99, 10), null);
  assert.equal(insufficientAdvertisingBalanceMessage(Number.NaN, 0), null);
});

test("campaign summary is HTML-formatted, escapes advertiser content, and marks optional fields", () => {
  const wizard = {
    id: "01234567-89ab-cdef-0123-456789abcdef",
    step: "review",
    version: 3,
    campaign_type: "channel" as const,
    draft: {},
  };
  const escaped = telegramAdvertiserSummary(wizard, {
    title: '<Sale & "Save">',
    description: "A useful description <script>alert(1)</script>",
    destination_url: "https://t.me/Shop?start=a&b",
    instructions: "Join <b>our channel</b>",
    budget_usd: 25,
    retention_required: false,
    countries: [],
    devices: [],
    expires_at: null,
  });
  assert.match(escaped, /<b>🔎 Channel campaign review<\/b>/);
  assert.match(escaped, /<b>Campaign title:<\/b> &lt;Sale &amp; &quot;Save&quot;&gt;/);
  assert.match(escaped, /&lt;script&gt;alert\(1\)&lt;\/script&gt;/);
  assert.match(escaped, /https:\/\/t\.me\/Shop\?start=a&amp;b/);
  assert.match(escaped, /No retention requirement — reward after successful membership verification/);
  assert.match(escaped, /<b>Geography:<\/b> Worldwide/);
  assert.match(escaped, /<b>Devices:<\/b> All supported devices/);
  assert.match(escaped, /<b>Expiry:<\/b> No scheduled end date/);
  assert.doesNotMatch(escaped, /<script>|<b>our channel<\/b>/);

  const botSummary = telegramAdvertiserSummary(
    { ...wizard, campaign_type: "bot" },
    {
      title: "Bot campaign",
      description: "Promote our bot",
      destination_url: "https://t.me/ShopBot",
      instructions: "Start the bot",
      objective: "start_bot",
      budget_usd: 10,
    },
  );
  assert.match(botSummary, /<b>Objective:<\/b> start_bot/);
  assert.doesNotMatch(botSummary, /Integration|secret|token/i);
  assert.doesNotMatch(botSummary, /Retention:/);

  const groupSummary = telegramAdvertiserSummary(
    { ...wizard, campaign_type: "group" },
    {
      title: "Community group",
      description: "Promote our community",
      destination_url: "https://t.me/Community",
      group_chat_id: "-10012345",
      instructions: "Join the group",
      retention_hours: 24,
      countries: ["US", "GB"],
      devices: ["mobile"],
      budget_usd: 40,
      expires_at: "2027-01-02T23:59:59.000Z",
    },
  );
  assert.match(groupSummary, /<b>Group ID:<\/b> <code>-10012345<\/code>/);
  assert.match(groupSummary, /<b>Retention:<\/b> 24 hours/);
  assert.match(groupSummary, /<b>Geography:<\/b> US, GB/);
  assert.match(groupSummary, /<b>Devices:<\/b> mobile/);
  assert.match(groupSummary, /<b>Expiry:<\/b> 2027-01-02 UTC/);
});

test("My Ads shows a truthful empty state and escapes campaign details/status", () => {
  const empty = telegramAdvertiserCampaignList([], []);
  assert.match(empty, /<b>📁 My Ads<\/b>/);
  assert.match(empty, /no campaigns in this category yet/);

  const list = telegramAdvertiserCampaignList(
    [{
      task_id: "task-1",
      campaign_type: "channel",
      budget_usd: 25,
      retention_hours: 12,
      channel_url: "https://t.me/Promo?start=a&b",
    }],
    [{
      id: "task-1",
      title: "<Promo & Win>",
      status: "pending_approval",
      created_at: "2026-12-01T10:00:00.000Z",
    }],
  );
  assert.match(list, /&lt;Promo &amp; Win&gt;/);
  assert.match(list, /<b>Status:<\/b> Pending approval/);
  assert.match(list, /<b>Budget:<\/b> \$25 USD/);
  assert.match(list, /<b>Retention:<\/b> 12 hours/);
  assert.match(list, /start=a&amp;b/);
  assert.doesNotMatch(list, /<Promo|<b>Win/);
});

test("campaign dashboard shows live budget statistics and exactly four management buttons", () => {
  const dashboard = telegramAdvertiserCampaignDashboard(
    {
      task_id: "01234567-89ab-cdef-0123-456789abcdef",
      campaign_type: "group",
      budget_usd: 20,
      reserved_budget_usd: 20,
      spent_usd: 5,
      released_usd: 0,
      daily_budget_usd: 4,
      pause_reason: "daily_limit",
      live_pricing: {
        advertiser_cpc_usd: 0.006,
        participant_reward_usd: 0.004,
        platform_charge_usd: 0.002,
        geography_surcharge_usd: 0.0015,
      },
      retention_hours: 24,
      channel_url: "https://t.me/community",
    },
    {
      id: "01234567-89ab-cdef-0123-456789abcdef",
      title: "<Community>",
      status: "paused",
      created_at: "2026-12-01T10:00:00.000Z",
      expires_at: null,
      completed_count: 7,
    },
    { today_spent_usd: 4, today_completions: 3, total_completions: 7 },
  );
  assert.match(dashboard.text, /&lt;Community&gt;/);
  assert.match(dashboard.text, /Remaining:<\/b> \$15\.00000/);
  assert.match(dashboard.text, /Today's spend:<\/b> \$4\.00000/);
  assert.match(dashboard.text, /Today's verified completions:<\/b> 3 · <b>Total:<\/b> 7/);
  assert.match(dashboard.text, /daily limit/);
  assert.equal(dashboard.replyMarkup.inline_keyboard.length, 2);
  assert.deepEqual(
    dashboard.replyMarkup.inline_keyboard.flat().map((button) => button.text),
    ["⏯ Pause / Resume", "✏️ Edit", "💰 Add Funds", "🗑 Delete"],
  );
});

test("campaign Telegram callbacks dispatch all four dashboard actions for the callback owner", async () => {
  const taskId = "01234567-89ab-cdef-0123-456789abcdef";
  const telegramId = 100722;
  const linked = {
    profileId: "owner-profile",
    advertiserId: "owner-advertiser",
  };
  const actions: Array<{ telegramId: number; taskId: string; action: string }> = [];
  const messages: Array<{ text: string; replyMarkup?: { inline_keyboard: Array<Array<{ text: string; callback_data?: string }>> } }> = [];
  let refreshed = 0;
  const dependencies = {
    identity: async (userId: number) => userId === telegramId ? linked : null,
    manage: async (_linked: typeof linked, userId: number, campaignId: string, action: string) => {
      actions.push({ telegramId: userId, taskId: campaignId, action });
      if (action === "toggle") return { success: true, status: "paused" };
      if (action === "fund_prompt") {
        return {
          success: true,
          status: "awaiting_amount",
          request_id: "fund-request",
          campaign_balance_usd: 0.1,
          advertising_balance_usd: 5,
        };
      }
      if (action === "edit_prompt") {
        return { success: true, status: "awaiting_value", request_id: "edit-request" };
      }
      return { success: true, status: "deleted", refunded_usd: 0.5 };
    },
    sendMessage: async (_chatId: number | string, text: string, options?: { replyMarkup?: { inline_keyboard: Array<Array<{ text: string; callback_data?: string }>> } }) => {
      messages.push({ text, replyMarkup: options?.replyMarkup });
      return true;
    },
    refresh: async () => { refreshed += 1; },
    cancelAction: async () => {},
  };
  const callback = (id: string, data: string) => ({
    id,
    from: { id: telegramId },
    data,
    message: { chat: { id: telegramId, type: "private" } },
  });

  assert.equal(await handleTelegramAdvertiserCampaignCallback(
    callback("callback-toggle", `tcm:${taskId}:toggle`),
    dependencies,
  ), true);
  assert.equal(await handleTelegramAdvertiserCampaignCallback(
    callback("callback-fund", `tcm:${taskId}:fund`),
    dependencies,
  ), true);
  assert.equal(await handleTelegramAdvertiserCampaignCallback(
    callback("callback-edit", `tcm:${taskId}:edit:cpc`),
    dependencies,
  ), true);
  assert.equal(await handleTelegramAdvertiserCampaignCallback(
    callback("callback-delete", `tcm:${taskId}:delete`),
    dependencies,
  ), true);
  assert.equal(await handleTelegramAdvertiserCampaignCallback(
    callback("callback-delete-confirm", `tcm:${taskId}:delete_confirm`),
    dependencies,
  ), true);

  assert.deepEqual(actions.map(({ action }) => action), [
    "toggle", "fund_prompt", "edit_prompt", "delete_confirm",
  ]);
  assert.ok(actions.every((action) => action.telegramId === telegramId && action.taskId === taskId));
  assert.equal(refreshed, 2);
  assert.match(messages[1]!.text, /Available Advertising Balance/);
  assert.deepEqual(messages[3]!.replyMarkup?.inline_keyboard[0]?.map((button) => button.text), [
    "🗑 Confirm Delete",
    "Cancel",
  ]);
  assert.match(messages[4]!.text, /Refunded to Advertising Balance/);
});

test("campaign callback refuses management when the Telegram identity has no active advertiser", async () => {
  let managed = false;
  const messages: string[] = [];
  const handled = await handleTelegramAdvertiserCampaignCallback(
    {
      id: "callback-unlinked",
      from: { id: 100723 },
      data: "tcm:01234567-89ab-cdef-0123-456789abcdef:fund",
      message: { chat: { id: 100723, type: "private" } },
    },
    {
      identity: async () => null,
      manage: async () => {
        managed = true;
        return {};
      },
      sendMessage: async (_chatId, text) => {
        messages.push(text);
        return true;
      },
      refresh: async () => {},
      cancelAction: async () => {},
    },
  );
  assert.equal(handled, true);
  assert.equal(managed, false);
  assert.match(messages[0]!, /Link your account/);
});

test("channel and group wizards collect separate destination requirements", () => {
  assert.equal(nextTelegramAdvertiserStep("channel", "destination_url"), "instructions");
  assert.equal(nextTelegramAdvertiserStep("group", "destination_url"), "group_chat_id");
  assert.equal(nextTelegramAdvertiserStep("group", "group_chat_id"), "instructions");
  assert.equal(nextTelegramAdvertiserStep("channel", "expires_at"), "verify_admin");
  assert.equal(nextTelegramAdvertiserStep("group", "expires_at"), "verify_admin");
  assert.equal(previousTelegramAdvertiserStep("channel", "review"), "verify_admin");
});

test("channel and group progress from skipped end date through administrator verification", () => {
  for (const campaignType of ["channel", "group"] as const) {
    const withoutEndDate = skippedTelegramAdvertiserDraft("expires_at", {
      destination_url: "https://t.me/faucetxcommunity",
      group_chat_id: "-1001234567890",
      expires_at: "2027-01-01",
    });
    assert.ok(withoutEndDate);
    assert.equal(withoutEndDate.expires_at, null);
    assert.equal(nextTelegramAdvertiserStep(campaignType, "expires_at"), "verify_admin");
    assert.equal(nextTelegramAdvertiserStep(campaignType, "verify_admin"), "review");
  }
});

test("resume callback stays bound to its campaign draft ID and version", () => {
  const wizardId = "01234567-89ab-cdef-0123-456789abcdef";
  assert.deepEqual(parseTelegramAdvertiserCallback(`adw:${wizardId}:8:resume`), {
    wizardId,
    version: 8,
    action: "resume",
  });
});

test("New Bot campaigns only collect a public bot link and support start_bot", () => {
  assert.deepEqual(telegramAdvertiserSteps.bot, [
    "title",
    "description",
    "destination_url",
    "instructions",
    "objective",
    "budget_usd",
    "cpc_usd",
    "daily_budget_usd",
    "countries",
    "devices",
    "expires_at",
    "review",
  ]);
  assert.equal(nextTelegramAdvertiserStep("bot", "objective"), "budget_usd");
  assert.equal(previousTelegramAdvertiserStep("bot", "budget_usd"), "objective");
  assert.deepEqual(parseTelegramAdvertiserResponse("objective", "start_bot"), {
    key: "objective",
    value: "start_bot",
  });
  for (const unsupported of ["complete_interaction", "advertiser_action"]) {
    assert.match(
      String(parseTelegramAdvertiserResponse("objective", unsupported)),
      /only supported Bot campaign objective is start_bot/i,
    );
  }
});
