import assert from "node:assert/strict";
import test from "node:test";
import { telegramBotUserReplyKeyboard } from "../src/lib/telegram-bot-admin-mode.ts";
import { telegramBotEarningReplyKeyboard } from "../src/lib/telegram-task-bot.ts";
import {
  telegramPostAdCallbackData,
  telegramPostAdCampaignCardText,
  telegramPostAdEntryAction,
  telegramPostAdPhotoCaption,
} from "../src/lib/telegram-post-ad.ts";

const campaign = {
  campaign_id: "00000000-0000-4000-8000-000000000101",
  task_id: "00000000-0000-4000-8000-000000000102",
  title: "<Sponsored post>",
  description: "Read this post about a new product.",
  original_post_url: "https://example.com/public-post",
  post_image_url: "https://example.com/post.jpg",
  reward_fcx: 25,
  reward_usd: 0.025,
  view_seconds: 30,
};

test("View Post is only on the Start Earning keyboard", () => {
  const mainButtons = telegramBotUserReplyKeyboard.keyboard.flat();
  const earningButtons = telegramBotEarningReplyKeyboard.keyboard.flat();
  assert.equal(mainButtons.includes("📃 View Post"), false);
  assert.equal(earningButtons.includes("📃 View Post"), true);
  assert.equal(earningButtons.includes("📢 Join chats"), true);
  assert.equal(earningButtons.includes("🤖 Message Bot"), true);
  assert.equal(earningButtons.includes("🏠 Home"), true);
});

test("View Post routes to bot browsing and New Post Ad keeps its advertiser setup", () => {
  assert.equal(telegramPostAdEntryAction("📃 View Post"), "browse");
  assert.equal(telegramPostAdEntryAction("📄 New Post Ad"), "advertiser_setup");
  assert.equal(telegramPostAdEntryAction("💸 Start Earning"), null);
});

test("Post Ad cards include the disclaimer, escaped campaign data, reward, USD and duration", () => {
  const text = telegramPostAdCampaignCardText(campaign);
  assert.match(text, /third-party advertisement/i);
  assert.match(text, /&lt;Sponsored post&gt;/);
  assert.match(text, /25 FCX \(≈ \$0\.0250 USD\)/);
  assert.match(text, /30 seconds/);
  assert.match(text, /Press 👁 View Post/);
  assert.match(text, /Press ✅ Viewed/);
  assert.doesNotMatch(text, /<Sponsored post>/);

  const photoCaption = telegramPostAdPhotoCaption(campaign);
  assert.match(photoCaption, /third-party advertisement/i);
  assert.match(photoCaption, /25 FCX/);
  assert.match(photoCaption, /30 seconds/);
  assert.ok(photoCaption.length <= 1024);
  const longTitle = telegramPostAdPhotoCaption({
    ...campaign,
    title: "Long title ".repeat(9).trim(),
  });
  assert.match(longTitle, new RegExp("Long title ".repeat(8).trim()));
  assert.ok(longTitle.length <= 1024);
});

test("Post Ad callback payloads stay within Telegram's callback data limit", () => {
  const id = "00000000-0000-4000-8000-000000000102";
  for (const action of ["view", "claim", "skip", "report", "again"]) {
    assert.ok(telegramPostAdCallbackData(action, id, 123456).length <= 64);
  }
  assert.ok(
    telegramPostAdCallbackData("reason", id, 123456, "inappropriate").length <= 64,
  );
});
