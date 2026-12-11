import assert from 'node:assert/strict';
import test from 'node:test';
import { estimatePostAdViews, parsePostAdUrl } from '../src/lib/postAdValidation.ts';

test('Post Ad URLs accept public HTTPS domains and reject unsafe or unsupported formats', () => {
  assert.equal(parsePostAdUrl(' https://example.com/posts/123?source=faucetx '), 'https://example.com/posts/123?source=faucetx');
  for (const url of [
    'http://example.com/post',
    'https://localhost/post',
    'https://192.168.1.2/post',
    'https://user:pass@example.com/post',
    'https://example.com:8443/post',
    'javascript:alert(1)',
    'not a URL',
  ]) {
    assert.equal(parsePostAdUrl(url), null, url);
  }
});

test('Post Ad view estimates use the four-decimal USD reward cost and cap to budget', () => {
  assert.deepEqual(estimatePostAdViews(1.01, 25, 0.001), {
    maxViews: 40,
    rewardCostFcx: 1000,
    estimatedCostUsd: 1,
  });
  assert.deepEqual(estimatePostAdViews(0.01, 25, 0.001), {
    maxViews: 0,
    rewardCostFcx: 0,
    estimatedCostUsd: 0,
  });
});
