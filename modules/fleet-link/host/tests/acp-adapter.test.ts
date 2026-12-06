import assert from "node:assert/strict";
import test from "node:test";
import { AcpAdapter } from "../dist/adapters/acp.js";
import { mockBinary, temporary } from "./helpers.ts";

const fakeAcp = [
  'const { createInterface } = require("node:readline");',
  'const send = value => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...value }) + "\\n");',
  'const rl = createInterface({ input: process.stdin }); let seq = 0;',
  'rl.on("line", line => {',
  ' const msg = JSON.parse(line); const { id, method, params = {} } = msg;',
  ' if (method === "initialize") { send({ id, result: { configOptions: [{ id: "model", options: [{ id: "acp-model", name: "ACP Model" }] }, { id: "thought_level", options: [{ id: "low" }, { id: "high" }] }] } }); return; }',
  ' if (method === "session/new") { send({ id, result: { sessionId: "acp-session" } }); return; }',
  ' if (method === "session/load") { send({ id, result: {} }); return; }',
  ' if (method === "session/prompt") {',
  '   send({ id: 700 + (++seq), method: "session/request_permission", params: { sessionId: params.sessionId, options: [{ optionId: "allow_once", kind: "allow" }, { optionId: "reject_once", kind: "reject" }], toolCall: { rawInput: { CommandLine: "echo acp", path: "notes.txt", diff: "@@" }, rawOutput: { content: [{ text: "combined output" }] } } } });',
  '   const finish = () => send({ id, result: { stopReason: "end_turn" } });',
  '   if (params.prompt?.[0]?.text === "follow-up") setTimeout(finish, 15); else setTimeout(finish, 30);',
  '   return;',
  ' }',
  ' if (method === "session/options") { send({ id, result: { configOptions: [{ id: "model", options: [{ id: "probe-model" }] }] } }); return; }',
  ' if (id !== undefined) send({ id, result: {} });',
  '});'
].join("\n");

test("ACP auto mode selects allow_once and returns models", { timeout: 6000 }, async t => {
  const home = await temporary(t);
  const binary = await mockBinary(home, "opencode", fakeAcp);
  const adapter = new AcpAdapter("opencode", { cwd: home, env: { ...process.env, OPL_OPENCODE_BIN: binary } });
  t.after(() => adapter.stop());
  await adapter.start();
  const events: { method: string; params: Record<string, unknown> }[] = [];
  adapter.on("event", event => events.push(event));
  const completed = new Promise<void>(resolve => adapter.on("event", event => { if (event.method === "turn/completed") resolve(); }));
  const receipt = await adapter.startTurn({ cwd: home, prompt: "hello" });
  await completed;
  assert.equal(receipt.threadId, "acp-session");
  assert.equal((await adapter.listPendingServerRequests()).length, 0);
  assert.equal((await adapter.readModels()).data[0].id, "acp-model");
  assert.ok(events.some(event => event.method === "turn/started"));
});

test("ACP manual mode publishes a normalized permission request and maps approval", { timeout: 6000 }, async t => {
  const home = await temporary(t);
  const binary = await mockBinary(home, "opencode", fakeAcp);
  const adapter = new AcpAdapter("opencode", { cwd: home, approvalMode: "manual", env: { ...process.env, OPL_OPENCODE_BIN: binary } });
  t.after(() => adapter.stop());
  await adapter.start();
  const request = new Promise<Record<string, unknown>>(resolve => adapter.on("event", event => { if (event.method === "codex/server-request") resolve(event.params); }));
  const completed = new Promise<void>(resolve => adapter.on("event", event => { if (event.method === "turn/completed") resolve(); }));
  await adapter.startTurn({ cwd: home, prompt: "manual" });
  const envelope = await request;
  assert.equal(envelope.method, "session/request_permission");
  assert.equal((envelope.params as Record<string, unknown>).command, "echo acp");
  const pending = await adapter.listPendingServerRequests();
  assert.equal(pending.length, 1);
  await adapter.respondToServerRequest(pending[0].id, { decision: "accept" });
  await completed;
  assert.equal((await adapter.listPendingServerRequests()).length, 0);
});

test("ACP steerTurn sends an in-place session/prompt", { timeout: 6000 }, async t => {
  const home = await temporary(t);
  const binary = await mockBinary(home, "opencode", fakeAcp);
  const adapter = new AcpAdapter("opencode", { cwd: home, env: { ...process.env, OPL_OPENCODE_BIN: binary } });
  t.after(() => adapter.stop());
  await adapter.start();
  const receipt = await adapter.startTurn({ cwd: home, prompt: "hello" });
  await adapter.steerTurn({ threadId: receipt.threadId, expectedTurnId: receipt.turnId, prompt: "follow-up" });
  assert.equal(receipt.threadId, "acp-session");
});

test("ACP model probe reports authentication required for -32000", { timeout: 6000 }, async t => {
  const home = await temporary(t);
  const binary = await mockBinary(home, "opencode", [
    'const { createInterface } = require("node:readline");',
    'process.stdin.on("data", value => { const msg = JSON.parse(String(value)); if (msg.id) process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: msg.id, error: { code: -32000, message: "login required" } }) + "\\n"); });'
  ].join("\n"));
  const adapter = new AcpAdapter("opencode", { cwd: home, env: { ...process.env, OPL_OPENCODE_BIN: binary } });
  t.after(() => adapter.stop()); await adapter.start();
  const models = await adapter.readModels();
  assert.equal(models.authState, "auth_required");
});

test("ACP execute updates extract combinedOutput", { timeout: 6000 }, async t => {
  const home = await temporary(t);
  const script = [
    'const { createInterface } = require("node:readline");',
    'const send = value => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...value }) + "\\n");',
    'createInterface({ input: process.stdin }).on("line", line => {',
    ' const { id, method, params = {} } = JSON.parse(line);',
    ' if (method === "initialize") return send({ id, result: { configOptions: [] } });',
    ' if (method === "session/new") return send({ id, result: { sessionId: "acp-cmd" } });',
    ' if (method === "session/prompt") {',
    '   send({ method: "session/update", params: { sessionId: params.sessionId, update: { sessionUpdate: "tool_call", toolCallId: "cmd-1", kind: "execute", status: "inProgress", rawInput: { CommandLine: "uname -a" } } } });',
    '   send({ method: "session/update", params: { sessionId: params.sessionId, update: { sessionUpdate: "tool_call_update", toolCallId: "cmd-1", kind: "execute", status: "completed", rawOutput: { combinedOutput: "Darwin arm64" } } } });',
    '   return setTimeout(() => send({ id, result: { stopReason: "end_turn" } }), 15);',
    ' }',
    '});'
  ].join("\n");
  const binary = await mockBinary(home, "opencode", script);
  const adapter = new AcpAdapter("opencode", { cwd: home, env: { ...process.env, OPL_OPENCODE_BIN: binary } });
  t.after(() => adapter.stop());
  await adapter.start();
  const completed = new Promise<void>(resolve => adapter.on("event", event => { if (event.method === "turn/completed") resolve(); }));
  const receipt = await adapter.startTurn({ cwd: home, prompt: "run uname" });
  await completed;
  const thread = await adapter.readThread(receipt.threadId);
  const cmdItem = thread.turns.at(-1)?.items.find(item => item.id === "cmd-1");
  assert.equal(cmdItem?.combinedOutput, "Darwin arm64");
  assert.equal(cmdItem?.aggregatedOutput, "Darwin arm64");
});
