import assert from 'node:assert/strict';
import test from 'node:test';
import {
  decryptSecret,
  encryptSecret,
  normalizeVerificationCode,
  parseTelegramBotLink,
  randomOpaqueToken,
  randomVerificationCode,
  signBotCallback,
  verifyBotCallbackSignature,
} from '../../../supabase/functions/_shared/telegram-bot-campaign.ts';

test('accepts supported Telegram bot URLs and retains one affiliate value', () => {
  assert.deepEqual(parseTelegramBotLink('https://t.me/RewardsBot'), {
    username: 'RewardsBot',
    url: 'https://t.me/RewardsBot',
    affiliateReference: null,
  });
  assert.deepEqual(parseTelegramBotLink('https://t.me/RewardsBot?start=partner_123'), {
    username: 'RewardsBot',
    url: 'https://t.me/RewardsBot?start=partner_123',
    affiliateReference: 'partner_123',
  });
  assert.equal(parseTelegramBotLink('https://t.me/YourBotUsername')?.username, 'YourBotUsername');
});

test('rejects unsupported, ambiguous, or overlong Telegram links', () => {
  assert.equal(parseTelegramBotLink('http://t.me/RewardsBot'), null);
  assert.equal(parseTelegramBotLink('https://t.me/RewardsBot?start=a&start=b'), null);
  assert.equal(parseTelegramBotLink('https://t.me/RewardsBot?start='), null);
  assert.equal(parseTelegramBotLink('https://t.me/RewardsBot?startapp=partner'), null);
  assert.equal(parseTelegramBotLink('https://example.com/RewardsBot'), null);
  assert.equal(parseTelegramBotLink(`https://t.me/RewardsBot?start=${'a'.repeat(65)}`), null);
});

test('generates opaque Telegram-compatible tokens and normalizes codes', () => {
  const referralToken = randomOpaqueToken(24);
  assert.match(referralToken, /^[A-Za-z0-9_-]{24}$/);
  assert.ok(referralToken.length <= 64);

  const code = randomVerificationCode();
  assert.match(code, /^FX-[A-HJ-NP-Z2-9]{6}$/);
  assert.equal(normalizeVerificationCode(code.toLowerCase()), code);
  assert.equal(normalizeVerificationCode('FX-ABC'), null);
});

test('authenticates callback signatures and rejects replay-window timestamps', async () => {
  const secret = 'a'.repeat(64);
  const timestamp = '1794590000';
  const body = '{"action":"callback","event_id":"event-12345678"}';
  const signature = await signBotCallback(secret, timestamp, body);
  assert.equal(await verifyBotCallbackSignature(secret, timestamp, body, signature, 1794590000), true);
  assert.equal(await verifyBotCallbackSignature(secret, timestamp, `${body} `, signature, 1794590000), false);
  assert.equal(await verifyBotCallbackSignature(secret, timestamp, body, signature, 1794590400), false);
  assert.equal(await verifyBotCallbackSignature(secret, timestamp, body, '0'.repeat(64), 1794590000), false);
});

test('encrypts credentials and verification codes with AES-GCM', async () => {
  const key = Buffer.alloc(32, 7).toString('base64');
  const encrypted = await encryptSecret('FX-ABCD23', key);
  assert.notEqual(encrypted.ciphertext, 'FX-ABCD23');
  assert.equal(await decryptSecret(encrypted.ciphertext, encrypted.nonce, key), 'FX-ABCD23');
  await assert.rejects(() => decryptSecret(encrypted.ciphertext, encrypted.nonce, Buffer.alloc(32, 8).toString('base64')));
});
