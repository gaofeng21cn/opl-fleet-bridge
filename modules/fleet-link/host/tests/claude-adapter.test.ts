import assert from "node:assert/strict";
import { mkdir, writeFile } from "node:fs/promises";
import { join } from "node:path";
import test from "node:test";
import { ClaudeAdapter } from "../dist/adapters/claude.js";
import { mockBinary, ndjson, temporary } from "./helpers.ts";

const fakeClaude = [
  'const { createInterface } = require("node:readline");',
  'const fs = require("node:fs");',
  'if (process.argv.includes("--version")) { console.log("claude 1.2.3"); process.exit(0); }',
  'if (process.env.ARG_LOG) fs.appendFileSync(process.env.ARG_LOG, JSON.stringify(process.argv.slice(2)) + "\\n");',
  'const send = value => process.stdout.write(JSON.stringify(value) + "\\n");',
  'const resumed = process.argv.includes("--resume"); const mode = process.env.CLAUDE_TEST_MODE || "normal";',
  'const rl = createInterface({ input: process.stdin });',
  'rl.on("line", line => {',
  '  if (!JSON.parse(line).type) return;',
  '  if (mode === "resume-reject" && resumed) { send({ type: "result", is_error: true, errors: ["No conversation found"] }); setTimeout(() => process.exit(0), 10); return; }',
  '  send({ type: "system", subtype: "init", models: ["claude-test"] });',
  '  if (mode === "resume-tool") send({ type: "assistant", message: { content: [{ type: "tool_use", id: "tool-1", name: "Bash", input: { command: "echo test" } }] } });',
  '  send({ type: "stream_event", parent_tool_use_id: null, event: { type: "content_block_delta", delta: { type: "text_delta", text: "main " } } });',
  '  send({ type: "stream_event", parent_tool_use_id: "subagent-1", event: { type: "content_block_delta", delta: { type: "text_delta", text: "hidden" } } });',
  '  if (mode === "resume-tool" && resumed) { send({ type: "result", is_error: true, errors: ["No conversation found"] }); setTimeout(() => process.exit(0), 10); return; }',
  '  send({ type: "assistant", message: { content: [{ type: "text", text: "answer" }, { type: "tool_use", id: "tool-2", name: "Bash", input: { command: "echo hi" } }] } });',
  '  send({ type: "tool_result", tool_use_id: "tool-2", content: "hi" });',
  '  send({ type: "result", is_error: mode === "prompt-long", terminal_reason: mode === "prompt-long" ? "prompt_too_long" : undefined });',
  '  setTimeout(() => process.exit(0), 10);',
  '});'
].join("\n");

test("Claude Code parses stream-json and applies auto/manual permission flags", { timeout: 6000 }, async t => {
  const home = await temporary(t); const log = join(home, "args.log");
  const binary = await mockBinary(home, "claude", fakeClaude);
  const auto = new ClaudeAdapter({ home, cwd: home, env: { ...process.env, OPL_CLAUDE_BIN: binary, ARG_LOG: log } });
  t.after(() => auto.stop()); await auto.start();
  const completed = new Promise<Record<string, unknown>>(resolve => auto.on("event", event => { if (event.method === "turn/completed") resolve(event.params); }));
  const receipt = await auto.startTurn({ cwd: home, prompt: "hello" }); const result = await completed;
  assert.equal(receipt.threadId.startsWith("claude-"), true);
  assert.equal((result.turn as Record<string, unknown>).status, "completed");
  const thread = await auto.readThread(receipt.threadId);
  assert.equal(thread.turns[0].items.some(item => String(item.text).includes("hidden")), false);
  assert.equal(thread.turns[0].items.some(item => String(item.text).includes("main")), true);
  const manual = new ClaudeAdapter({ home, cwd: home, approvalMode: "manual", env: { ...process.env, OPL_CLAUDE_BIN: binary, ARG_LOG: log } });
  t.after(() => manual.stop()); await manual.start(); const manualDone = new Promise<void>(resolve => manual.on("event", event => { if (event.method === "turn/completed") resolve(); }));
  await manual.startTurn({ cwd: home, prompt: "manual" }); await manualDone;
  const args = (await (await import("node:fs/promises")).readFile(log, "utf8")).trim().split("\n").map(line => JSON.parse(line) as string[]);
  assert.equal(args[0].includes("--dangerously-skip-permissions"), true);
  assert.equal(args[1].includes("--dangerously-skip-permissions"), false);
  const long = new ClaudeAdapter({ home, cwd: home, env: { ...process.env, OPL_CLAUDE_BIN: binary, CLAUDE_TEST_MODE: "prompt-long" } });
  t.after(() => long.stop()); await long.start();
  const longDone = new Promise<Record<string, unknown>>(resolve => long.on("event", event => { if (event.method === "turn/completed") resolve(event.params); }));
  await long.startTurn({ cwd: home, prompt: "too long" }); const longResult = await longDone;
  assert.equal((longResult.failure as Record<string, unknown>).kind, "CONTEXT_OVERFLOW");
});

test("Claude Code retries a rejected resume before tools and preserves the failure after tool execution", { timeout: 8000 }, async t => {
  const home = await temporary(t); const log = join(home, "args.log"); const binary = await mockBinary(home, "claude", fakeClaude);
  const project = join(home, ".claude", "projects", "demo"); await mkdir(project, { recursive: true });
  for (const id of ["old-session", "old-session-2"]) await writeFile(join(project, id + ".jsonl"), ndjson([{ type: "user", sessionId: id, cwd: home, message: { role: "user", content: "old" } }]));
  const adapter = new ClaudeAdapter({ home, cwd: home, env: { ...process.env, OPL_CLAUDE_BIN: binary, ARG_LOG: log, CLAUDE_TEST_MODE: "resume-reject" } });
  t.after(() => adapter.stop()); await adapter.start();
  const done = new Promise<Record<string, unknown>>(resolve => adapter.on("event", event => { if (event.method === "turn/completed") resolve(event.params); }));
  await adapter.startTurn({ threadId: "old-session", prompt: "continue" }).catch(() => {});
  const result = await done; assert.equal((result.turn as Record<string, unknown>).status, "completed");
  const args = (await (await import("node:fs/promises")).readFile(log, "utf8")).trim().split("\n").map(line => JSON.parse(line) as string[]);
  assert.equal(args.some(row => row.includes("--resume")), true); assert.equal(args.length >= 2, true);

  const noRetry = new ClaudeAdapter({ home, cwd: home, env: { ...process.env, OPL_CLAUDE_BIN: binary, ARG_LOG: log, CLAUDE_TEST_MODE: "resume-tool" } });
  t.after(() => noRetry.stop()); await noRetry.start();
  const failed = new Promise<Record<string, unknown>>(resolve => noRetry.on("event", event => { if (event.method === "turn/completed") resolve(event.params); }));
  await noRetry.startTurn({ threadId: "old-session-2", prompt: "continue" }); const failure = await failed;
  assert.equal((failure.turn as Record<string, unknown>).status, "failed");
});

test("Claude Code reads bounded JSONL project history", async t => {
  const home = await temporary(t); const project = join(home, ".claude", "projects", "demo"); await mkdir(project, { recursive: true });
  await writeFile(join(project, "session.jsonl"), ndjson([
    { type: "user", sessionId: "history-session", cwd: project, timestamp: "2026-12-01T00:00:00Z", message: { role: "user", content: "Read this project" } },
    { type: "assistant", sessionId: "history-session", timestamp: "2026-12-01T00:01:00Z", message: { role: "assistant", content: [{ type: "text", text: "History answer" }] } },
  ]));
  const adapter = new ClaudeAdapter({ home, env: { PATH: home } }); await adapter.start(); t.after(() => adapter.stop());
  const thread = await adapter.readThread("history-session"); assert.equal(thread.name, "Read this project"); assert.match(thread.preview, /History answer/);
});
