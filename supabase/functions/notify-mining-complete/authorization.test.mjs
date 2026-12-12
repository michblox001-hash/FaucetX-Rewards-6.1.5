import assert from "node:assert/strict";
import { test } from "node:test";
import { hasValidCronAuthorization } from "./authorization.ts";

test("notification worker requires an exact bearer secret", () => {
  assert.equal(hasValidCronAuthorization(null, "secret"), false);
  assert.equal(hasValidCronAuthorization("Bearer wrong", "secret"), false);
  assert.equal(hasValidCronAuthorization("Bearer secret", undefined), false);
  assert.equal(hasValidCronAuthorization("Bearer secret", "secret"), true);
});

test("notification worker rejects malformed or oversized secrets", () => {
  assert.equal(hasValidCronAuthorization("Bearer ", "secret"), false);
  assert.equal(hasValidCronAuthorization("bearer secret", "secret"), false);
  assert.equal(hasValidCronAuthorization("Bearer secret", "  "), false);
  assert.equal(hasValidCronAuthorization("Bearer x", "x".repeat(4097)), false);
});
