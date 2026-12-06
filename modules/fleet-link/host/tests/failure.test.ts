import assert from "node:assert/strict";
import test from "node:test";
import {
  classifyAcpError,
  classifyClaudeResult,
  classifyCodexError,
  classifyTextFailure,
  isWriterLockConflict,
  redactSecrets,
  tailBytes,
} from "../dist/adapters/failure.js";

test("failure redaction keeps prose and removes credential-shaped values", () => {
  assert.equal(redactSecrets("basic authentication is enabled"), "basic authentication is enabled");
  assert.match(redactSecrets("sk-abcdefghijklmnopqrstuvwxyz"), /\[REDACTED\]/);
  assert.match(redactSecrets("Bearer abcdefghijklmnop"), /Bearer \[REDACTED\]/);
  assert.match(redactSecrets("api_key=secret-value token=another-secret"), /api_key=\[REDACTED\] token=\[REDACTED\]/);
  assert.match(redactSecrets("https://user:pass@example.test"), /https:\/\/\[REDACTED\]@example\.test/);
  assert.match(redactSecrets("0123456789abcdef0123456789abcdef0123456789"), /\[REDACTED\]/);
});

test("failure classification observes context, writer-lock conflicts, and numeric HTTP boundaries", () => {
  assert.equal(classifyTextFailure("token limit exceeded").kind, "CONTEXT_OVERFLOW");
  assert.equal(classifyTextFailure("402913 tokens remain").kind, "UNKNOWN");
  assert.equal(classifyTextFailure("HTTP 429 Too Many Requests").kind, "RATE_LIMIT");
  assert.equal(isWriterLockConflict("thread 01a2 already has an active writer"), true);
  const lockFailure = classifyCodexError({ ownerCode: -32600 }, "thread 01a2 already has an active writer");
  assert.equal(lockFailure.kind, "THREAD_LOCKED");
  assert.equal(lockFailure.httpStatus, 409);
  assert.equal(lockFailure.retryable, true);
  assert.equal(classifyCodexError({ type: "usageLimitExceeded", retryAfterSeconds: 4 }, "usage").kind, "QUOTA");
  assert.equal(classifyCodexError({ type: "responseStreamDisconnected" }, "stream").kind, "NETWORK");
  assert.equal(classifyClaudeResult({ terminal_reason: "prompt_too_long", is_error: false }, "").kind, "CONTEXT_OVERFLOW");
  assert.equal(classifyClaudeResult({ errors: ["No conversation found"] }, "").kind, "RESUME_REJECTED");
  assert.equal(classifyAcpError(-32000, "auth", "initialize").kind, "AUTH");
  assert.equal(classifyAcpError(-32002, "missing", "session/load").kind, "RESUME_REJECTED");
});

test("tailBytes keeps a UTF-8 boundary", () => {
  const value = tailBytes("前".repeat(1000), 7);
  assert.ok(Buffer.byteLength(value) <= 7);
  assert.doesNotThrow(() => Buffer.from(value, "utf8").toString("utf8"));
});
