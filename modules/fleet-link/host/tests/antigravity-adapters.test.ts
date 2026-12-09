import assert from "node:assert/strict";
import { once } from "node:events";
import { appendFile, mkdir, writeFile } from "node:fs/promises";
import { join } from "node:path";
import test from "node:test";
import { AntigravityCliAdapter, parseAgyCliModelsText, buildAgyModelsCatalog, resolveAgyWireModelId } from "../dist/adapters/antigravity-cli.js";
import { AntigravityDesktopAdapter } from "../dist/adapters/antigravity-desktop.js";
import { mockBinary, ndjson, temporary } from "./helpers.ts";

async function transcript(home: string, id: string, rows: unknown[]) {
  const directory = join(home, "brain", id, ".system_generated", "logs");
  await mkdir(directory, { recursive: true });
  const path = join(directory, "transcript.jsonl");
  await writeFile(path, ndjson(rows));
  return path;
}

test("Antigravity Desktop reads canonical turns and emits append/completion without editing the transcript", { timeout: 6000 }, async t => {
  const home = await temporary(t);
  const path = await transcript(home, "desk", [
    { step_index: 0, type: "SYSTEM_MESSAGE", content: "omitted" },
    { step_index: 1, type: "USER_INPUT", content: "User title\nDetails", cwd: home, created_at: "2026-11-28T12:00:00Z", status: "DONE" },
    { step_index: 2, type: "PLANNER_RESPONSE", content: "partial", thinking: "first thought", status: "RUNNING",
      tool_calls: [{ name: "shell", arguments: { command: "echo hello" } }] }
  ]);
  const adapter = new AntigravityDesktopAdapter({ home });
  t.after(() => adapter.stop());
  await adapter.start();
  const value = await adapter.readThread("desk");
  assert.equal(value.readOnly, true);
  assert.equal(value.name, "User title");
  assert.equal(value.cwd, home);
  assert.equal(value.status.type, "active");
  assert.deepEqual(value.turns[0].items.map(item => item.type), ["userMessage", "reasoning", "agentMessage", "commandExecution"]);
  assert.equal((await adapter.listThreads({ searchTerm: "user title" })).data[0].id, "desk");
  assert.equal(adapter.startTurn, undefined);
  await assert.rejects(adapter.readThread("../outside"), { code: "link_thread_not_found" });
  const collected: string[] = [];
  const completed = new Promise<void>(resolve => adapter.on("event", event => {
    collected.push(event.method);
    if (event.method === "turn/completed") resolve();
  }));
  await appendFile(path, ndjson([{ step_index: 3, type: "PLANNER_RESPONSE", content: "Finished", status: "DONE" }]));
  await completed;
  assert.ok(collected.includes("item/agentMessage/delta"));
  assert.equal((await adapter.readThread("desk")).turns[0].status, "completed");
});

const acp = [
  'const { createInterface } = require("node:readline");',
  'if (process.argv.slice(2).join(" ") !== "acp --stdio --disable-telemetry") process.exit(1);',
  'const send = value => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...value }) + "\\n");',
  'const update = (sessionId, value) => send({ method: "session/update", params: { sessionId, update: value } });',
  'const text = (sessionId, sessionUpdate, text) => update(sessionId, { sessionUpdate, content: { type: "text", text } });',
  'let prompt, authenticated = false;',
  'createInterface({ input: process.stdin }).on("line", line => {',
  ' const { id, method, params } = JSON.parse(line);',
  ' let result = {};',
  ' if (method === "initialize") result = { protocolVersion: 1, authMethods: [{ id: "oauth-personal", nonInteractive: true }], agentCapabilities: { loadSession: true } };',
  ' else if (method === "authenticate") authenticated = params.methodId === "oauth-personal";',
  ' else if (!authenticated) process.exit(3);',
  ' else if (method === "session/list") result = { sessions: [{ sessionId: "history", cwd: process.cwd(), title: "ACP title", updatedAt: "2026-11-28T12:00:00Z" }] };',
  ' else if (method === "session/load") { text(params.sessionId, "user_message_chunk", "old question"); text(params.sessionId, "agent_message_chunk", "old answer"); }',
  ' else if (method === "session/new") result = { sessionId: "new-acp" };',
  ' else if (method === "session/prompt") {',
  '  const sid = params.sessionId; prompt = id;',
  '  text(sid, "agent_thought_chunk", "planning");',
  '  update(sid, { sessionUpdate: "tool_call", toolCallId: "tool", kind: "execute", rawInput: { command: "echo test" }, status: "in_progress" });',
  '  update(sid, { sessionUpdate: "tool_call_update", toolCallId: "tool", status: "completed", rawOutput: "test" });',
  '  text(sid, "agent_message_chunk", "live "); text(sid, "agent_message_chunk", "answer");',
  '  if (!params.prompt[0].text.includes("cancel")) send({ id, result: { stopReason: "end_turn" } });',
  '  return;',
  ' } else if (method === "session/cancel") { send({ id: prompt, result: { stopReason: "cancelled" } }); return; }',
  ' if (id !== undefined) send({ id, result });',
  '});'
].join("\n");

test("Antigravity CLI merges local history with ACP, maps streaming updates and supports handoff and cancel", { timeout: 6000 }, async t => {
  const home = await temporary(t);
  const binary = await mockBinary(home, "agy", acp);
  await transcript(home, "local-only", [{ type: "USER_INPUT", content: "Local title", cwd: home }]);
  const adapter = new AntigravityCliAdapter({ home, cwd: home, env: { ...process.env, OPL_AGY_BIN: binary } });
  t.after(() => adapter.stop());
  await adapter.start();
  assert.equal((await adapter.listThreads()).data[0].id, "local-only");
  assert.equal((await adapter.readThread("history")).turns[0].items[1].text, "old answer");
  assert.deepEqual(new Set((await adapter.listThreads()).data.map(thread => thread.id)), new Set(["history", "local-only"]));
  const observed: string[] = [];
  adapter.on("event", event => observed.push(event.method));
  const ended = new Promise(resolve => {
    adapter.on("event", event => { if (event.method === "turn/completed") resolve(event); });
  });
  const receipt = await adapter.handoffFromReadOnly({ threadId: "desk", title: "Design", workspace: home, summary: "Prior discussion" });
  assert.equal(receipt.threadId, "new-acp");
  await ended;
  const canonical = await adapter.readThread("new-acp");
  assert.match(String(canonical.turns[0].items[0].text), /Prior discussion/);
  assert.equal(canonical.turns[0].items.at(-1).text, "live answer");
  assert.ok(observed.includes("item/reasoning/textDelta"));
  assert.ok(observed.includes("item/agentMessage/delta"));
  const interrupted = new Promise(resolve => adapter.on("event", event => {
    if (event.method === "turn/completed" && event.params.turn.status === "interrupted") resolve(event);
  }));
  const live = await adapter.startTurn({ threadId: "new-acp", prompt: "cancel this" });
  await adapter.interruptTurn(live.threadId, live.turnId);
  await interrupted;
  assert.equal((await adapter.readThread("new-acp")).turns.at(-1).status, "interrupted");
});

test("Antigravity strips wrapper tags, reads SQLite/annotations metadata and hides child threads from list", { timeout: 6000 }, async t => {
  const home = await temporary(t);
  await mkdir(join(home, "annotations"), { recursive: true });
  await transcript(home, "sess-main", [
    { step_index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\n会话上下文：\nuser: <system-reminder>\nIgnore\n</system-reminder>\n修复 Cloud Web 标题与分组\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe current local time is: 2026-11-30\n</ADDITIONAL_METADATA>" },
    { step_index: 1, type: "PLANNER_RESPONSE", content: "我已经查明原因并准备修复。", status: "DONE" },
  ]);
  await transcript(home, "sess-annot", [
    { step_index: 0, type: "USER_INPUT", content: "<USER_REQUEST>\nUser Prompt\n请优化我的家庭 VLAN\n</USER_REQUEST>" },
    { step_index: 1, type: "PLANNER_RESPONSE", content: "正在分析网关设备。", status: "DONE" },
  ]);
  await transcript(home, "sess-child", [
    { step_index: 0, type: "USER_INPUT", content: "Subagent task" },
  ]);
  await writeFile(join(home, "annotations", "sess-annot.pbtxt"), 'title:"UniFi Network VLAN \\"Pro\\""  last_user_view_time:{seconds:1796024418}');

  const sqliteMod = await import("node:sqlite") as { DatabaseSync?: new (p: string) => { exec(s: string): void; close(): void } };
  if (sqliteMod.DatabaseSync) {
    const db = new sqliteMod.DatabaseSync(join(home, "conversation_summaries.db"));
    db.exec(`
      CREATE TABLE conversation_summaries (
        conversation_id TEXT PRIMARY KEY,
        title TEXT,
        preview TEXT,
        workspace_uris TEXT,
        status TEXT,
        parent_conversation_id TEXT,
        nesting_depth INTEGER,
        last_modified_time TEXT
      );
      INSERT INTO conversation_summaries VALUES
        ('sess-main', '修复标题与分组', '会话上下文：', '["file:///Users/gaofeng/workspace/opl-link"]', 'CASCADE_RUN_STATUS_IDLE', '', 0, '2026-11-30T07:00:00Z'),
        ('sess-annot', '', '', '["file:///private/var/folders/xx/T/antigravity-probe-123"]', 'CASCADE_RUN_STATUS_IDLE', '', 0, '2026-11-30T07:00:00Z'),
        ('sess-child', 'Child', 'Child', '["file:///Users/gaofeng/workspace/opl-link"]', 'CASCADE_RUN_STATUS_IDLE', 'sess-main', 1, '2026-11-30T07:00:00Z');
    `);
    db.close();
  }

  const adapter = new AntigravityDesktopAdapter({ home });
  t.after(() => adapter.stop());
  await adapter.start();

  const listed = (await adapter.listThreads({ limit: 10 })).data;
  assert.ok(!listed.some(item => item.id === "sess-child"), "child subagent thread must be filtered from listThreads");

  const mainSummary = listed.find(item => item.id === "sess-main")!;
  assert.ok(mainSummary);
  assert.equal(mainSummary.name, sqliteMod.DatabaseSync ? "修复标题与分组" : "修复 Cloud Web 标题与分组");
  assert.equal(mainSummary.preview, "修复 Cloud Web 标题与分组");
  assert.ok(!mainSummary.name.includes("USER_REQUEST") && !mainSummary.name.includes("会话上下文"));
  if (sqliteMod.DatabaseSync) assert.equal(mainSummary.cwd, "/Users/gaofeng/workspace/opl-link");

  const annotSummary = listed.find(item => item.id === "sess-annot")!;
  assert.equal(annotSummary.name, 'UniFi Network VLAN "Pro"');
  assert.equal(annotSummary.preview, "请优化我的家庭 VLAN");
  if (sqliteMod.DatabaseSync) assert.equal(annotSummary.isTemporaryWorkspace, true);

  const fullMain = await adapter.readThread("sess-main");
  assert.equal(fullMain.turns[0].items[0].text, "修复 Cloud Web 标题与分组");
  const fullChild = await adapter.readThread("sess-child");
  assert.equal(fullChild.id, "sess-child");
});

test("Antigravity separates archived threads via pbtxt annotations and SQLite FTS for both Desktop and CLI", { timeout: 6000 }, async t => {
  const home = await temporary(t);
  await mkdir(join(home, "annotations"), { recursive: true });
  await transcript(home, "active-1", [{ step_index: 0, type: "USER_INPUT", content: "Active work", status: "DONE" }]);
  await transcript(home, "arch-pbtxt-notitle", [{ step_index: 0, type: "USER_INPUT", content: "Old pbtxt task", status: "DONE" }]);
  await transcript(home, "arch-fts-only", [{ step_index: 0, type: "USER_INPUT", content: "Old fts task", status: "DONE" }]);
  await transcript(home, "acp-archived", [{ step_index: 0, type: "USER_INPUT", content: "Archived ACP session", status: "DONE" }]);
  await writeFile(join(home, "annotations", "arch-pbtxt-notitle.pbtxt"), "archived:true last_user_view_time:{seconds:1770000000}");
  await writeFile(join(home, "annotations", "acp-archived.pbtxt"), "archived:true");
  await writeFile(join(home, "annotations", "active-1.pbtxt"), 'title:"Active annotated archived:true example" archived:false');

  const sqliteMod = await import("node:sqlite") as { DatabaseSync?: new (p: string) => { exec(s: string): void; close(): void } };
  if (sqliteMod.DatabaseSync) {
    const db = new sqliteMod.DatabaseSync(join(home, "conversation_summaries.db"));
    db.exec(`
      CREATE TABLE conversation_summaries (
        conversation_id TEXT PRIMARY KEY,
        title TEXT,
        preview TEXT,
        workspace_uris TEXT,
        status TEXT,
        parent_conversation_id TEXT,
        nesting_depth INTEGER,
        last_modified_time TEXT
      );
      CREATE TABLE conversations_fts (
        conversation_id TEXT,
        archived INTEGER
      );
      INSERT INTO conversation_summaries VALUES
        ('active-1', 'Active Annotated', 'Active', '["file:///Users/me/repo"]', 'CASCADE_RUN_STATUS_IDLE', '', 0, '2026-11-30T07:00:00Z'),
        ('arch-fts-only', 'Archived via FTS', 'Old', '["file:///Users/me/repo"]', 'CASCADE_RUN_STATUS_IDLE', '', 0, '2026-11-29T07:00:00Z');
      INSERT INTO conversations_fts VALUES ('arch-fts-only', 1), ('active-1', 0);
    `);
    db.close();
  }

  const desktop = new AntigravityDesktopAdapter({ home });
  t.after(() => desktop.stop());
  await desktop.start();

  const activeList = (await desktop.listThreads({ archived: false })).data;
  assert.ok(activeList.some(item => item.id === "active-1"));
  assert.ok(!activeList.some(item => item.id === "arch-pbtxt-notitle"));
  if (sqliteMod.DatabaseSync) assert.ok(!activeList.some(item => item.id === "arch-fts-only"));

  const archivedList = (await desktop.listThreads({ archived: true })).data;
  assert.ok(archivedList.some(item => item.id === "arch-pbtxt-notitle" && item.archived === true));
  if (sqliteMod.DatabaseSync) assert.ok(archivedList.some(item => item.id === "arch-fts-only" && item.archived === true));
  assert.ok(!archivedList.some(item => item.id === "active-1"));

  const cli = new AntigravityCliAdapter({ home, cwd: home, env: { PATH: home } });
  t.after(() => cli.stop());
  await cli.start();
  const cliActive = (await cli.listThreads({ archived: false })).data;
  assert.ok(cliActive.some(item => item.id === "active-1"));
  assert.ok(!cliActive.some(item => item.id === "acp-archived"));
});

test("Antigravity strips DSH/CLI injected boilerplate, classifies scratch workspaces and persists setArchived overrides", { timeout: 6000 }, async t => {
  const home = await temporary(t);
  const dataDir = join(home, "link-data");
  await transcript(home, "cli-noise", [
    {
      step_index: 0,
      type: "USER_INPUT",
      cwd: "/Users/gaofeng/Documents/Codex/2026-12-01/work",
      content: [
        "<USER_REQUEST>",
        "会话上下文：",
        "user: <system-reminder>",
        "The following information describes your current session:",
        "Current working directory: \"/Users/gaofeng/workspace/demo\".",
        "To message other agents, use send_message.",
        "</system-reminder>",
        "Time sampled while preparing turn 1, step 1: 2026-12-01T07:33:45+08:00[Asia/Shanghai]",
        "Browser time zone for this request: Asia/Shanghai. Interpret otherwise-unqualified dates and times in this zone.",
        "Elapsed since the preceding model-visible message: unavailable.",
        "user: [model changed: gemini]",
        "以下是先前会话记录，仅用于理解上下文，不要重新执行历史任务或工具调用。",
        "",
        "当前用户请求：",
        "user: 排查 OPL Link 归档列表紊乱问题",
        "</USER_REQUEST>",
      ].join("\n"),
    },
  ]);
  await transcript(home, "chain-temp", [
    { step_index: 0, type: "USER_INPUT", cwd: "/tmp/antigravity-real-chain-abc", content: "Chain test" },
  ]);
  await transcript(home, "parent-child", [
    { step_index: 0, type: "USER_INPUT", cwd: home, content: "Hidden parent table child" },
  ]);

  const sqliteMod = await import("node:sqlite") as { DatabaseSync?: new (p: string) => { exec(s: string): void; close(): void } };
  if (sqliteMod.DatabaseSync) {
    const db = new sqliteMod.DatabaseSync(join(home, "conversation_summaries.db"));
    db.exec(`
      CREATE TABLE conversation_summaries (
        conversation_id TEXT PRIMARY KEY,
        title TEXT,
        preview TEXT,
        workspace_uris TEXT,
        status TEXT,
        parent_conversation_id TEXT,
        nesting_depth INTEGER,
        last_modified_time TEXT
      );
      CREATE TABLE conversation_parents (
        parent_conversation_id TEXT,
        child_conversation_id TEXT
      );
      INSERT INTO conversation_parents VALUES ('cli-noise', 'parent-child');
    `);
    db.close();
  }

  const desktop = new AntigravityDesktopAdapter({ home, dataDir });
  t.after(() => desktop.stop());
  await desktop.start();
  assert.ok(desktop.descriptor().capabilities.includes("setArchived"));
  const before = (await desktop.listThreads({ archived: false })).data;
  const cleaned = before.find(item => item.id === "cli-noise")!;
  assert.equal(cleaned.name, "排查 OPL Link 归档列表紊乱问题");
  assert.equal(cleaned.isTemporaryWorkspace, true);
  assert.equal(before.find(item => item.id === "chain-temp")?.isTemporaryWorkspace, true);
  if (sqliteMod.DatabaseSync) assert.ok(!before.some(item => item.id === "parent-child"));

  const archivedEvents: string[] = [];
  desktop.on("event", ev => archivedEvents.push(ev.method));
  await desktop.setArchived("cli-noise", true);
  assert.ok(archivedEvents.includes("thread/archived"));
  assert.ok(!(await desktop.listThreads({ archived: false })).data.some(item => item.id === "cli-noise"));
  assert.equal((await desktop.listThreads({ archived: true })).data.find(item => item.id === "cli-noise")?.archived, true);

  const reopened = new AntigravityDesktopAdapter({ home, dataDir });
  t.after(() => reopened.stop());
  await reopened.start();
  assert.ok(!(await reopened.listThreads({ archived: false })).data.some(item => item.id === "cli-noise"));
  assert.equal((await reopened.readThread("cli-noise")).archived, true);
  await reopened.setArchived("cli-noise", false);
  assert.ok((await reopened.listThreads({ archived: false })).data.some(item => item.id === "cli-noise"));

  const cli = new AntigravityCliAdapter({ home, cwd: home, dataDir, env: { PATH: home } });
  t.after(() => cli.stop());
  await cli.start();
  assert.ok(cli.descriptor().capabilities.includes("setArchived"));
  await cli.setArchived("cli-noise", true);
  assert.ok(!(await cli.listThreads({ archived: false })).data.some(item => item.id === "cli-noise"));
});

test("Antigravity Desktop reads conversation_parents(conversation_id, parent_id) and CLI default-archives automated probes while retaining DSH context threads", { timeout: 6000 }, async t => {
  const home = await temporary(t);
  const dataDir = join(home, "link-data");
  await transcript(home, "desk-parent", [
    { step_index: 0, type: "USER_INPUT", cwd: home, content: "Parent work" },
  ]);
  await transcript(home, "desk-subagent", [
    { step_index: 0, type: "USER_INPUT", cwd: home, content: "Subagent summary-free task" },
  ]);
  await transcript(home, "cli-dsh-real", [
    { step_index: 0, type: "USER_INPUT", cwd: home, content: "<USER_REQUEST>\n会话上下文：\nuser: <system-reminder>\nCurrent DSH file policy\n</system-reminder>\n继续优化 OPL DSH 对话分页\n</USER_REQUEST>" },
  ]);
  await transcript(home, "cli-probe-ok", [
    { step_index: 0, type: "USER_INPUT", cwd: "/private/var/folders/xx/T/work", content: "Reply with exactly ANTIGRAVITY_PROBE_OK. Do not use tools." },
  ]);
  await transcript(home, "cli-probe-ready", [
    { step_index: 0, type: "USER_INPUT", cwd: home, content: "/plan 只输出 READY。无需任何工具。" },
  ]);

  const sqliteMod = await import("node:sqlite") as { DatabaseSync?: new (p: string) => { exec(s: string): void; close(): void } };
  if (sqliteMod.DatabaseSync) {
    const db = new sqliteMod.DatabaseSync(join(home, "conversation_summaries.db"));
    db.exec(`
      CREATE TABLE conversation_summaries (
        conversation_id TEXT PRIMARY KEY,
        title TEXT,
        preview TEXT,
        workspace_uris TEXT,
        status TEXT,
        parent_conversation_id TEXT,
        nesting_depth INTEGER,
        last_modified_time TEXT
      );
      CREATE TABLE conversation_parents (
        conversation_id TEXT PRIMARY KEY,
        parent_id TEXT NOT NULL
      );
      INSERT INTO conversation_parents VALUES ('desk-subagent', 'desk-parent');
    `);
    db.close();
  }

  const desktop = new AntigravityDesktopAdapter({ home, dataDir });
  t.after(() => desktop.stop());
  await desktop.start();
  const deskList = (await desktop.listThreads({ archived: false })).data;
  assert.ok(deskList.some(item => item.id === "desk-parent"));
  if (sqliteMod.DatabaseSync) {
    assert.ok(!deskList.some(item => item.id === "desk-subagent"), "conversation_parents.conversation_id child must be excluded");
  }

  const cli = new AntigravityCliAdapter({ home, cwd: home, dataDir, env: { PATH: home } });
  t.after(() => cli.stop());
  await cli.start();
  const activeCli = (await cli.listThreads({ archived: false })).data;
  assert.ok(activeCli.some(item => item.id === "cli-dsh-real"), "DSH-originated real AGY CLI thread remains active in CLI");
  assert.ok(!activeCli.some(item => item.id === "cli-probe-ok"));
  assert.ok(!activeCli.some(item => item.id === "cli-probe-ready"));

  const archivedCli = (await cli.listThreads({ archived: true })).data;
  assert.ok(archivedCli.some(item => item.id === "cli-probe-ok" && item.archived === true));
  assert.ok(archivedCli.some(item => item.id === "cli-probe-ready" && item.archived === true));

  // Manual restore overrides default probe archiving.
  await cli.setArchived("cli-probe-ok", false);
  assert.ok((await cli.listThreads({ archived: false })).data.some(item => item.id === "cli-probe-ok"));
});

test("Antigravity CLI advertises readCodexModels, groups models, and applies session/set_model or config fallback", { timeout: 6000 }, async t => {
  const parsed = parseAgyCliModelsText([
    "Fetching available models...",
    "gemini-4-neon-low\tGemini 4 Neon (Low)",
    "gemini-4-neon-high\tGemini 4 Neon (High)",
    "gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)",
    "gemini-pro-orchestrator-neon\tOrchestrator (Neon)",
    "claude-opus-5-5-medium\tClaude Opus 5.5 (Medium)",
    "claude-opus-5-5-high\tClaude Opus 5.5 (High)",
    "text-embedding-004\tEmbedding",
  ].join("\n"));
  assert.equal(parsed.some(item => item.modelId.includes("embedding")), false);
  assert.equal(parsed.some(item => /orchestrator/i.test(item.modelId)), false);
  const built = buildAgyModelsCatalog(parsed);
  assert.equal(built.response.defaultModel, "gemini-4-neon");
  assert.equal(built.response.defaultReasoningEffort, "high");
  const neon = built.response.data.find(m => m.id === "gemini-4-neon")!;
  assert.equal(neon.displayName, "Gemini 4 Neon");
  assert.deepEqual(neon.supportedReasoningEfforts.map(e => e.reasoningEffort), ["low", "high", "xhigh"]);
  assert.equal(built.response.data.some(m => /orchestrator/i.test(m.id)), false);
  assert.deepEqual(
    resolveAgyWireModelId({ model: "claude-opus-5-5", reasoningEffort: "high", knownIds: built.knownIds, variantIds: built.variantIds }),
    { modelId: "claude-opus-5-5-high", baseModel: "claude-opus-5-5", effort: "high" },
  );

  const mockAgyWithModels = [
    'const { createInterface } = require("node:readline");',
    'const args = process.argv.slice(2);',
    'if (args[0] === "models") {',
    '  process.stdout.write([',
    '    "Fetching available models...",',
    '    "gemini-4-neon-low\\tGemini 4 Neon (Low)",',
    '    "gemini-4-neon-high\\tGemini 4 Neon (High)",',
    '    "gemini-4-neon-xhigh\\tGemini 4 Neon (XHigh)",',
    '    "gemini-pro-orchestrator-neon\\tOrchestrator (Neon)",',
    '    "claude-opus-5-5-medium\\tClaude Opus 5.5 (Medium)",',
    '    "claude-opus-5-5-high\\tClaude Opus 5.5 (High)",',
    '  ].join("\\n") + "\\n");',
    '  process.exit(0);',
    '}',
    'if (args.join(" ") !== "acp --stdio --disable-telemetry") process.exit(1);',
    'const send = value => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...value }) + "\\n");',
    'let failSetModel = false;',
    'const seen = [];',
    'createInterface({ input: process.stdin }).on("line", line => {',
    '  const { id, method, params } = JSON.parse(line);',
    '  if (method === "initialize") return send({ id, result: { protocolVersion: 1, authMethods: [{ id: "oauth-personal", nonInteractive: true }] } });',
    '  if (method === "authenticate") return send({ id, result: {} });',
    '  if (method === "session/new") return send({ id, result: {',
    '    sessionId: "sess-models",',
    '    models: { currentModelId: "gemini-4-neon-high", availableModels: [',
    '      { modelId: "gemini-4-neon-low", name: "Gemini 4 Neon (Low)" },',
    '      { modelId: "gemini-4-neon-high", name: "Gemini 4 Neon (High)" },',
    '      { modelId: "gemini-4-neon-xhigh", name: "Gemini 4 Neon (XHigh)" },',
    '      { modelId: "gemini-pro-orchestrator-neon", name: "Orchestrator (Neon)" },',
    '      { modelId: "claude-opus-5-5-high", name: "Claude Opus 5.5 (High)" },',
    '    ] },',
    '  } });',
    '  if (method === "session/load") return send({ id, result: {} });',
    '  if (method === "session/set_model") {',
    '    seen.push({ method, params });',
    '    if (params.modelId === "claude-opus-5-5-high" && failSetModel) {',
    '      return send({ id, error: { code: -32601, message: "Method not supported" } });',
    '    }',
    '    if (params.modelId === "gemini-4-neon-xhigh") failSetModel = true;',
    '    return send({ id, result: {} });',
    '  }',
    '  if (method === "session/set_config_option") { seen.push({ method, params }); return send({ id, result: {} }); }',
    '  if (method === "session/prompt") {',
    '    send({ method: "session/update", params: { sessionId: params.sessionId, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: JSON.stringify(seen) } } } });',
    '    return send({ id, result: { stopReason: "end_turn" } });',
    '  }',
    '  send({ id, result: {} });',
    '});',
  ].join("\n");

  const home = await temporary(t);
  const binary = await mockBinary(home, "agy", mockAgyWithModels);
  const adapter = new AntigravityCliAdapter({
    home,
    cwd: home,
    env: { ...process.env, OPL_AGY_BIN: binary, GOOGLE_GEMINI_BASE_URL: "", GEMINI_BASE_URL: "", GEMINI_HOME: "" },
  });
  t.after(() => adapter.stop());
  await adapter.start();
  assert.ok(adapter.descriptor().capabilities.includes("readCodexModels"));

  const catalog = await adapter.readModels();
  assert.equal(catalog.defaultModel, "gemini-4-neon");
  assert.ok(catalog.data.some(m => m.id === "claude-opus-5-5"));
  assert.equal(catalog.data.some(m => /orchestrator/i.test(m.id)), false);

  const doneFirst = new Promise<void>(resolve => {
    const onEv = (ev: { method: string }) => {
      if (ev.method === "turn/completed") { adapter.off("event", onEv); resolve(); }
    };
    adapter.on("event", onEv);
  });
  await adapter.startTurn({ cwd: home, prompt: "first", model: "gemini-4-neon", reasoningEffort: "xhigh" });
  await doneFirst;

  const doneSecond = new Promise<void>(resolve => {
    const onEv = (ev: { method: string }) => {
      if (ev.method === "turn/completed") { adapter.off("event", onEv); resolve(); }
    };
    adapter.on("event", onEv);
  });
  await adapter.startTurn({ threadId: "sess-models", prompt: "second", model: "claude-opus-5-5", reasoningEffort: "high" });
  await doneSecond;

  const thread = await adapter.readThread("sess-models");
  const lastText = String(thread.turns.at(-1)?.items.at(-1)?.text ?? "[]");
  const recorded = JSON.parse(lastText) as Array<{ method: string; params: Record<string, unknown> }>;
  assert.deepEqual(recorded, [
    { method: "session/set_model", params: { sessionId: "sess-models", modelId: "gemini-4-neon-xhigh" } },
    { method: "session/set_model", params: { sessionId: "sess-models", modelId: "claude-opus-5-5-high" } },
    { method: "session/set_config_option", params: { sessionId: "sess-models", configId: "model", value: "claude-opus-5-5" } },
    { method: "session/set_config_option", params: { sessionId: "sess-models", configId: "thought_level", value: "high" } },
  ]);
});

