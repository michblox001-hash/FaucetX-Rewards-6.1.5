import assert from "node:assert/strict";
import test from "node:test";
import {
  telegramAdvertiserMenu,
  telegramMyAdsComingSoon,
  telegramMyAdsMenu,
} from "../src/lib/telegram-advertiser-menu.ts";
import { telegramBotUserReplyKeyboard } from "../src/lib/telegram-bot-admin-mode.ts";

test("Ads opens the advertiser welcome menu with New Ad and My Ads in one row", () => {
  const result = telegramAdvertiserMenu("📊 Ads");
  assert.ok(result);
  assert.match(result.text, /<b>📊 FaucetX Advertising<\/b>/);
  assert.match(result.text, /<i>Reach a wider audience/);
  assert.deepEqual(result.replyMarkup.keyboard[0], ["➕ New Ad", "📁 My Ads"]);
  assert.ok(result.replyMarkup.keyboard.flat().includes("🏠 Home"));
});

test("View Post is directly below Start Earning in the Telegram reply keyboard", () => {
  const startEarningRow = telegramBotUserReplyKeyboard.keyboard.findIndex((row) =>
    row.includes("💸 Start Earning"),
  );
  assert.ok(startEarningRow >= 0);
  assert.deepEqual(telegramBotUserReplyKeyboard.keyboard[startEarningRow + 1], ["📃 View Post"]);
});

test("New Ad exposes all categories in the requested compact rows", () => {
  const result = telegramAdvertiserMenu("➕ New Ad");
  assert.ok(result);
  assert.match(result.text, /<b>📢 Create an Advertisement<\/b>/);
  assert.match(result.text, /<i>Select the advertising format/);
  assert.deepEqual(result.replyMarkup.keyboard.slice(0, 4), [
    ["📣 New Chats Ad", "🤖 New Bot Ad"],
    ["📄 New Post Ad", "💻 New Surf Ad"],
    ["🎥 New Video Ad", "👨‍💻 New Micro Ad"],
    ["🖼️ New Banner Ad"],
  ]);
  assert.ok(result.replyMarkup.keyboard.flat().includes("🔙 Back to Ads"));
});

test("Chats navigation explains Channel and Group campaign entry points", () => {
  const chats = telegramAdvertiserMenu("📣 New Chats Ad");
  assert.ok(chats);
  assert.match(chats.text, /<b>📣 Telegram Chats Advertising<\/b>/);
  assert.match(chats.text, /<i>Promote a Telegram community/);
  assert.deepEqual(chats.replyMarkup.keyboard[0], ["📢 Channel", "👥 Group"]);
  assert.equal(telegramAdvertiserMenu("📢 New Chats Ad")?.text, chats.text);

  for (const [button, expected] of [
    ["📢 Channel", "Channel"],
    ["👥 Group", "Group"],
  ] as const) {
    const response = telegramAdvertiserMenu(button);
    assert.ok(response);
    assert.match(
      response.text,
      new RegExp(`<b>.*${expected} Advertising<\\/b>`),
    );
    assert.match(response.text, /<i>Create a campaign/);
    assert.ok(
      response.replyMarkup.keyboard.flat().includes("🔙 Back to New Chats Ad"),
    );
    assert.equal(
      telegramAdvertiserMenu("🔙 Back to New Chats Ad")?.text,
      chats.text,
    );
  }
});

test("Bot ad requests only a public link and unfinished categories remain coming soon", () => {
  const bot = telegramAdvertiserMenu("🤖 New Bot Ad");
  assert.ok(bot);
  assert.match(bot.text, /<b>🤖 Telegram Bot Advertising<\/b>/);
  assert.match(bot.text, /only your public Telegram Bot link/);
  assert.match(bot.text, /Never provide a bot token or integration secret/);
  assert.ok(bot.replyMarkup.keyboard.flat().includes("🔙 Back to New Ad"));

  const postAd = telegramAdvertiserMenu("📄 New Post Ad");
  assert.ok(postAd);
  assert.match(postAd.text, /<b>📄 Post Ad Advertising<\/b>/);
  assert.match(postAd.text, /verified views/);
  assert.match(postAd.text, /pending review/);
  assert.ok(postAd.replyMarkup.keyboard.flat().includes("🔙 Back to New Ad"));

  for (const [button, category] of [
    ["💻 New Surf Ad", "Surf"],
    ["🎥 New Video Ad", "Video"],
    ["👨‍💻 New Micro Ad", "Micro"],
    ["🖼️ New Banner Ad", "Banner"],
  ] as const) {
    const response = telegramAdvertiserMenu(button);
    assert.ok(response);
    assert.match(
      response.text,
      new RegExp(`<b>🚧 ${category} Advertising — Coming Soon<\\/b>`),
    );
    assert.match(
      response.text,
      /<i>We're working to bring this advertising option/,
    );
    assert.match(response.text, /<b>Thank you for your interest/);
    assert.ok(
      response.replyMarkup.keyboard.flat().includes("🔙 Back to New Ad"),
    );
    assert.equal(
      telegramAdvertiserMenu("🔙 Back to New Ad")?.text,
      telegramAdvertiserMenu("➕ New Ad")?.text,
    );
  }
});

test("all advertiser menu messages use the shared Telegram HTML message format", () => {
  const messages = [
    "📊 Ads",
    "➕ New Ad",
    "📣 New Chats Ad",
    "📢 Channel",
    "👥 Group",
    "🤖 New Bot Ad",
    "📄 New Post Ad",
    "💻 New Surf Ad",
    "🎥 New Video Ad",
    "👨‍💻 New Micro Ad",
    "🖼️ New Banner Ad",
  ].map((button) => telegramAdvertiserMenu(button)?.text);
  for (const text of messages) {
    assert.ok(text);
    assert.match(text, /<b>.+<\/b>/s);
    assert.match(text, /<i>.+<\/i>/s);
    assert.doesNotMatch(text, /\*\*|__[^_]/);
  }
});

test("My Ads does not fall back to fabricated campaign listings", () => {
  assert.equal(telegramAdvertiserMenu("📁 My Ads"), null);
  assert.equal(telegramAdvertiserMenu("📊 My Ads"), null);
});

test("My Ads categories use one common menu and keep unfinished categories distinct", () => {
  const myAds = telegramMyAdsMenu();
  assert.match(myAds.text, /<b>📊 My Advertising Campaigns<\/b>/);
  assert.deepEqual(myAds.replyMarkup.keyboard, [
    ["📣 My Chat Ads", "🤖 My Bot Ads"],
    ["📄 My Post Ads", "🖥️ My Surf Ads"],
    ["🎥 My Video Ads", "👨‍💻 My Micro Ads"],
    ["🖼️ My Banner Ads"],
    ["🏠 Home"],
  ]);
  const comingSoon = telegramMyAdsComingSoon("Video");
  assert.match(comingSoon.text, /<b>🚧 My Video Ads — Coming Soon<\/b>/);
  assert.deepEqual(comingSoon.replyMarkup, myAds.replyMarkup);
});

test("unknown text is not treated as an advertiser navigation action", () => {
  assert.equal(telegramAdvertiserMenu("some unexpected message"), null);
});
