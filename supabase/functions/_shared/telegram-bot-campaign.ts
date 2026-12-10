const REFERRAL_ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-';
const CODE_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

function bytesToHex(bytes: Uint8Array): string {
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, '0')).join('');
}

function bytesToBase64(bytes: Uint8Array): string {
  let binary = '';
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary);
}

function base64ToBytes(value: string): Uint8Array {
  const binary = atob(value);
  return Uint8Array.from(binary, (char) => char.charCodeAt(0));
}

function toArrayBuffer(bytes: Uint8Array): ArrayBuffer {
  const buffer = new ArrayBuffer(bytes.byteLength);
  new Uint8Array(buffer).set(bytes);
  return buffer;
}

export function randomOpaqueToken(length = 24): string {
  const values = new Uint8Array(length);
  crypto.getRandomValues(values);
  return Array.from(values, (value) => REFERRAL_ALPHABET[value % REFERRAL_ALPHABET.length]).join('');
}

export function randomVerificationCode(): string {
  const code: string[] = [];
  const buffer = new Uint8Array(32);
  while (code.length < 6) {
    crypto.getRandomValues(buffer);
    for (const value of buffer) {
      const max = 256 - (256 % CODE_ALPHABET.length);
      if (value >= max) continue;
      code.push(CODE_ALPHABET[value % CODE_ALPHABET.length]);
      if (code.length === 6) break;
    }
  }
  return `FX-${code.join('')}`;
}

export async function sha256Hex(value: string): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(value));
  return bytesToHex(new Uint8Array(digest));
}

export async function hmacSha256Hex(keyBase64: string, value: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    'raw',
    toArrayBuffer(base64ToBytes(keyBase64)),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const signature = await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(value));
  return bytesToHex(new Uint8Array(signature));
}

export function normalizeVerificationCode(value: unknown): string | null {
  if (typeof value !== 'string') return null;
  const normalized = value.trim().toUpperCase();
  return /^FX-[A-HJ-NP-Z2-9]{6}$/.test(normalized) ? normalized : null;
}

export function parseTelegramBotLink(value: unknown): {
  username: string;
  url: string;
  affiliateReference: string | null;
} | null {
  if (typeof value !== 'string' || value.length > 512) return null;
  try {
    const url = new URL(value.trim());
    if (
      url.protocol !== 'https:' ||
      url.hostname.toLowerCase() !== 't.me' ||
      url.port ||
      url.username ||
      url.password ||
      url.hash
    ) return null;
    const path = url.pathname.split('/').filter(Boolean);
    if (
      path.length !== 1 ||
      !/^[A-Za-z0-9_]{5,32}$/.test(path[0] ?? '')
    ) return null;
    const entries = Array.from(url.searchParams.entries());
    if (entries.some(([key]) => key !== 'start') || entries.length > 1) return null;
    const affiliateReference = entries[0]?.[1] ?? null;
    if (entries.length === 1 && !affiliateReference) return null;
    if (affiliateReference && !/^[A-Za-z0-9_-]{1,64}$/.test(affiliateReference)) return null;
    const username = path[0]!;
    return {
      username,
      url: `https://t.me/${username}${affiliateReference ? `?start=${affiliateReference}` : ''}`,
      affiliateReference,
    };
  } catch {
    return null;
  }
}

export async function encryptSecret(
  secret: string,
  encryptionKeyBase64: string,
): Promise<{ ciphertext: string; nonce: string }> {
  const keyBytes = base64ToBytes(encryptionKeyBase64);
  if (keyBytes.length !== 32) throw new Error('BOT_INTEGRATION_ENCRYPTION_KEY must decode to 32 bytes.');
  const key = await crypto.subtle.importKey('raw', toArrayBuffer(keyBytes), 'AES-GCM', false, ['encrypt']);
  const nonce = crypto.getRandomValues(new Uint8Array(12));
  const ciphertext = await crypto.subtle.encrypt(
    { name: 'AES-GCM', iv: toArrayBuffer(nonce) },
    key,
    new TextEncoder().encode(secret),
  );
  return {
    ciphertext: bytesToBase64(new Uint8Array(ciphertext)),
    nonce: bytesToBase64(nonce),
  };
}

export async function decryptSecret(
  ciphertextBase64: string,
  nonceBase64: string,
  encryptionKeyBase64: string,
): Promise<string> {
  const keyBytes = base64ToBytes(encryptionKeyBase64);
  if (keyBytes.length !== 32) throw new Error('BOT_INTEGRATION_ENCRYPTION_KEY must decode to 32 bytes.');
  const key = await crypto.subtle.importKey('raw', toArrayBuffer(keyBytes), 'AES-GCM', false, ['decrypt']);
  const plaintext = await crypto.subtle.decrypt(
    { name: 'AES-GCM', iv: toArrayBuffer(base64ToBytes(nonceBase64)) },
    key,
    toArrayBuffer(base64ToBytes(ciphertextBase64)),
  );
  return new TextDecoder().decode(plaintext);
}

export async function signBotCallback(secret: string, timestamp: string, rawBody: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const signature = await crypto.subtle.sign(
    'HMAC',
    key,
    new TextEncoder().encode(`${timestamp}.${rawBody}`),
  );
  return bytesToHex(new Uint8Array(signature));
}

export async function verifyBotCallbackSignature(
  secret: string,
  timestamp: string,
  rawBody: string,
  signature: string,
  nowSeconds = Math.floor(Date.now() / 1000),
): Promise<boolean> {
  if (!/^[0-9]{10}$/.test(timestamp) || !/^[a-f0-9]{64}$/i.test(signature)) return false;
  const timestampSeconds = Number(timestamp);
  if (!Number.isSafeInteger(timestampSeconds) || Math.abs(nowSeconds - timestampSeconds) > 300) return false;
  const expected = await signBotCallback(secret, timestamp, rawBody);
  const expectedBytes = new TextEncoder().encode(expected.toLowerCase());
  const suppliedBytes = new TextEncoder().encode(signature.toLowerCase());
  let mismatch = expectedBytes.length ^ suppliedBytes.length;
  for (let index = 0; index < expectedBytes.length; index += 1) {
    mismatch |= expectedBytes[index]! ^ (suppliedBytes[index] ?? 0);
  }
  return mismatch === 0;
}
