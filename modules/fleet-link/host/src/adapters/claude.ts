import { randomUUID } from "node:crypto";
import { readdir, readFile, stat } from "node:fs/promises";
import { homedir } from "node:os";
import { basename, join } from "node:path";
import { findBinary, privateDirectory, readPrivateJson, writePrivateJson } from "../runtime.js";
import { resolveMacProxyEnv } from "../shellenv.js";
import { LinkError, array, fields, string, threadNotFound, type CanonicalThread, type ConversationTurn, type Fields, type HarnessDescriptor, type ThreadQuery, type TurnInput } from "../types.js";
import { AdapterEvents, WORKSPACE_CAPABILITIES, queryThreads, threadFields } from "./common.js";
import { classifyClaudeResult, type StructuredFailure } from "./failure.js";
import { killProcessTree, OwnerRpc } from "./process.js";

interface ClaudeOptions {
  home?: string;
  cwd?: string;
  env?: NodeJS.ProcessEnv;
  dataDir?: string;
  approvalMode?: "auto" | "manual";
}

interface ClaudeTurn {
  thread: CanonicalThread;
  turn: ConversationTurn;
  rpc: OwnerRpc;
  resumed: boolean;
  retryAttempted: boolean;
  toolCount: number;
  seenResult: boolean;
}

const CAPABILITIES = ["listThreads", "readThread", "startTurn", "interruptTurn", "readCodexModels", "setArchived", ...WORKSPACE_CAPABILITIES];
const MAX_FILES = 400;
const MAX_FILE_BYTES = 4 * 1024 * 1024;
const DEFAULT_MODELS = ["claude-sonnet-4-20250514", "claude-3-7-sonnet", "claude-3-5-sonnet", "claude-opus-4", "claude-3-5-haiku"];

function contentText(value: unknown): string {
  if (typeof value === "string") return value;
  return array(value).map(item => string(fields(item).text) || contentText(fields(item).content)).filter(Boolean).join("\n");
}

function timestamp(value: unknown): number {
  if (typeof value === "number" && Number.isFinite(value)) return value > 1e11 ? value / 1000 : value;
  if (typeof value === "string") { const parsed = Date.parse(value); if (Number.isFinite(parsed)) return parsed / 1000; }
  return 0;
}

function titleFrom(prompt: string, fallback: string) { return prompt.trim().split("\n", 1)[0]?.slice(0, 120) || fallback; }

export class ClaudeAdapter extends AdapterEvents {
  readonly home: string;
  readonly projects: string;
  private readonly options: ClaudeOptions;
  private readonly threads = new Map<string, CanonicalThread>();
  private readonly active = new Map<string, ClaudeTurn>();
  private readonly archived = new Map<string, boolean>();
  private archiveLoaded?: Promise<void>;
  private binary?: string;
  private projectsFound = false;
  private stopped = false;
  private statusDetail?: string;
  private models: Fields[] = [];

  constructor(options: ClaudeOptions = {}) {
    super();
    this.options = options;
    this.home = options.home ?? options.env?.HOME ?? homedir();
    this.projects = join(this.home, ".claude", "projects");
  }
  private get env() { return this.options.env ?? process.env; }
  private get approvalMode() { return this.options.approvalMode === "manual" ? "manual" : "auto"; }
  setApprovalMode(mode: "auto" | "manual") { this.options.approvalMode = mode; }
  private archivePath() { return this.options.dataDir ? join(this.options.dataDir, "claude-archive.json") : undefined; }
  private async loadArchive() {
    if (this.archiveLoaded) return this.archiveLoaded;
    this.archiveLoaded = (async () => {
      const path = this.archivePath(); if (!path) return;
      const value = fields(await readPrivateJson(path).catch(() => ({})));
      for (const [id, archived] of Object.entries(value)) if (typeof archived === "boolean") this.archived.set(id, archived);
    })();
    return this.archiveLoaded;
  }
  private async saveArchive() {
    const path = this.archivePath(); if (!path) return;
    await privateDirectory(this.options.dataDir!); await writePrivateJson(path, Object.fromEntries(this.archived));
  }
  descriptor = (): HarnessDescriptor => ({ id: "claude", kind: "claude", name: "Claude Code", mode: this.binary ? "readwrite" : "readonly",
    online: Boolean(this.binary) || this.projectsFound, optional: true, statusDetail: this.statusDetail,
    capabilities: this.binary ? [...CAPABILITIES] : ["listThreads", "readThread", "setArchived", ...WORKSPACE_CAPABILITIES] });

  async detect() {
    this.binary = await findBinary(this.env.OPL_CLAUDE_BIN || "claude", this.env);
    this.projectsFound = (await stat(this.projects).catch(() => undefined))?.isDirectory() === true;
    if (!this.binary && !this.projectsFound) this.statusDetail = "claude CLI and local projects not found";
    else if (!this.binary) this.statusDetail = "Claude Code CLI not found, local history available";
    return { binary: this.binary ?? null, found: this.projectsFound, home: this.projects };
  }
  async start() { this.stopped = false; await this.loadArchive(); await this.detect(); }
  async stop() {
    this.stopped = true;
    const active = [...this.active.values()]; this.active.clear();
    await Promise.all(active.map(async current => { await killProcessTree(current.rpc.child); await current.rpc.close(); }));
  }

  private async historyFiles(): Promise<string[]> {
    const files: string[] = [];
    const walk = async (directory: string): Promise<void> => {
      if (files.length >= MAX_FILES) return;
      const entries = await readdir(directory, { withFileTypes: true }).catch(() => []);
      for (const entry of entries) {
        if (files.length >= MAX_FILES) break;
        const path = join(directory, entry.name);
        if (entry.isDirectory()) { if (entry.name === "subagents" || entry.name.startsWith("agent-")) continue; await walk(path); }
        else if (entry.isFile() && entry.name.endsWith(".jsonl") && !entry.name.startsWith("agent-")) files.push(path);
      }
    };
    await walk(this.projects); return files;
  }

  private async parseHistory(path: string): Promise<CanonicalThread | undefined> {
    const info = await stat(path).catch(() => undefined); if (!info?.isFile() || info.size > MAX_FILE_BYTES) return undefined;
    const raw = await readFile(path, "utf8").catch(() => "");
    const rows = raw.split("\n").slice(0, 20_000).map(line => { try { const value: unknown = JSON.parse(line); return fields(value); } catch { return {}; } }).filter(row => Object.keys(row).length);
    if (!rows.length) return undefined;
    const first = rows.find(row => string(row.sessionId) || string(fields(row.message).role) === "user") ?? rows[0];
    const id = string(first.sessionId) || basename(path, ".jsonl"); if (!id || id.startsWith("agent-")) return undefined;
    const cwd = string(first.cwd) || string(first.workspace) || string(fields(first.message).cwd) || this.options.cwd || this.home;
    const turns: ConversationTurn[] = [];
    let current: ConversationTurn | undefined;
    let preview = "";
    let title = "Claude Code";
    let createdAt = timestamp(first.timestamp) || info.birthtimeMs / 1000;
    for (const row of rows) {
      const type = string(row.type); const message = fields(row.message); const role = string(message.role) || type;
      const text = contentText(message.content ?? row.content ?? row.text);
      if (role === "user" || type === "user") { current = { id: `${id}:turn:${turns.length + 1}`, status: "completed", items: [{ id: `${id}:user:${turns.length + 1}`, type: "userMessage", text }] }; turns.push(current); if (text && title === "Claude Code") title = titleFrom(text, title); }
      else if (role === "assistant" || type === "assistant") { if (!current) { current = { id: `${id}:turn:${turns.length + 1}`, status: "completed", items: [] }; turns.push(current); } if (text) { current.items.push({ id: `${current.id}:assistant:${current.items.length}`, type: "agentMessage", text }); preview = text.slice(-500); } }
      if (text && !preview) preview = text.slice(-500);
      const at = timestamp(row.timestamp); if (at) createdAt = Math.min(createdAt || at, at);
    }
    const updatedAt = rows.reduce((latest, row) => Math.max(latest, timestamp(row.timestamp)), createdAt);
    return threadFields({ id, name: title, title, preview, cwd, workspace: cwd, createdAt, updatedAt, turns, archived: this.archived.get(id) === true }, this.descriptor());
  }

  async listThreads(query: ThreadQuery = {}) {
    await this.loadArchive();
    const files = await this.historyFiles(); const rows = await Promise.all(files.map(path => this.parseHistory(path)));
    const merged = new Map<string, CanonicalThread>();
    for (const row of rows) if (row) merged.set(row.id, row);
    for (const [id, thread] of this.threads) merged.set(id, { ...thread, archived: this.archived.get(id) ?? thread.archived });
    return { data: queryThreads([...merged.values()], query) };
  }
  async readThread(id: string) {
    const active = this.active.get(id); if (active) return structuredClone(active.thread);
    const cached = this.threads.get(id); if (cached) return structuredClone(cached);
    const found = (await this.listThreads({})).data.find(thread => thread.id === id); if (!found) throw threadNotFound();
    this.threads.set(id, found); return structuredClone(found);
  }

  async startTurn(input: TurnInput) {
    if (!this.binary) throw new LinkError("link_harness_readonly", "Claude Code is read-only on this Host", 403);
    const existing = input.threadId ? await this.readThread(input.threadId) : undefined;
    const threadId = existing?.id ?? "claude-" + randomUUID();
    const thread = existing ?? threadFields({ id: threadId, name: titleFrom(input.prompt ?? "", "Claude Code"), cwd: input.cwd ?? this.options.cwd ?? process.cwd(), createdAt: Date.now(), updatedAt: Date.now(), turns: [] }, this.descriptor());
    const turn: ConversationTurn = { id: `${threadId}:turn:${thread.turns.length + 1}`, status: "inProgress", items: [{ id: `${threadId}:user:${thread.turns.length + 1}`, type: "userMessage", text: input.prompt ?? "" }] };
    thread.turns.push(turn); thread.status = { type: "active" }; thread.updatedAt = Date.now() / 1000; this.threads.set(threadId, thread);
    const args = ["-p", "--output-format", "stream-json", "--input-format", "stream-json", "--verbose", "--include-partial-messages", ...(existing ? ["--resume", existing.id] : []), ...(this.approvalMode === "auto" ? ["--dangerously-skip-permissions"] : [])];
    const env = await resolveMacProxyEnv(this.env);
    const current = this.spawnTurn(thread, turn, input.prompt ?? "", args, Boolean(existing), env);
    this.active.set(threadId, current); this.publish("turn/started", { threadId, turnId: turn.id, turn: structuredClone(turn) });
    current.rpc.send({ type: "user", message: { role: "user", content: input.prompt ?? "" } });
    return { threadId, turnId: turn.id, accepted: true as const };
  }

  private spawnTurn(thread: CanonicalThread, turn: ConversationTurn, prompt: string, args: string[], resumed: boolean, env: NodeJS.ProcessEnv = this.env): ClaudeTurn {
    const rpc = new OwnerRpc(this.binary!, args, { cwd: thread.cwd || this.options.cwd, env });
    const current: ClaudeTurn = { thread, turn, rpc, resumed, retryAttempted: false, toolCount: 0, seenResult: false };
    rpc.on("record", record => this.record(current, fields(record), prompt));
    rpc.once("disconnected", () => { if (this.active.get(thread.id) === current && !current.seenResult) this.finish(current, undefined, classifyClaudeResult({ is_error: true }, rpc.stderrTail())); });
    return current;
  }

  private record(current: ClaudeTurn, record: Fields, prompt: string) {
    if (this.active.get(current.thread.id) !== current || this.stopped) return;
    const parent = string(record.parent_tool_use_id) || string(fields(record.event).parent_tool_use_id) || string(fields(fields(record.event).delta).parent_tool_use_id);
    const type = string(record.type); const event = fields(record.event);
    if (type === "stream_event") {
      const eventType = string(event.type); const delta = fields(event.delta);
      if (eventType === "content_block_delta" && string(delta.type) === "text_delta" && !parent) {
        const text = string(delta.text); if (text) { this.appendAgentText(current.turn, text); this.publish("item/agentMessage/delta", { threadId: current.thread.id, turnId: current.turn.id, itemId: current.turn.items.at(-1)?.id, delta: text }); }
      }
      return;
    }
    if (type === "system" && string(record.subtype) === "init") {
      this.models = array(record.models).map(item => typeof item === "string" ? { id: item, model: item, name: item } : fields(item)); return;
    }
    if (type === "assistant") { this.assistant(current, record); return; }
    if (type === "tool_result") { this.toolResult(current, record); return; }
    if (type === "result") {
      current.seenResult = true; const failure = record.is_error === true || string(record.terminal_reason) === "prompt_too_long" || Boolean(record.api_error_status) ? classifyClaudeResult(record, current.rpc.stderrTail()) : undefined;
      if (failure?.kind === "RESUME_REJECTED" && current.resumed && current.toolCount === 0 && !current.retryAttempted) { void this.retryFresh(current, prompt); return; }
      this.finish(current, string(record.subtype) === "cancelled" ? undefined : record, failure); return;
    }
  }

  private appendAgentText(turn: ConversationTurn, text: string) { const last = turn.items.at(-1); if (last?.type === "agentMessage") last.text = string(last.text) + text; else turn.items.push({ id: `${turn.id}:assistant:${turn.items.length}`, type: "agentMessage", text }); }
  private assistant(current: ClaudeTurn, record: Fields) {
    for (const block of array(fields(record.message).content ?? record.content)) {
      const value = fields(block); const type = string(value.type);
      if (type === "text") { const text = string(value.text); if (text) this.appendAgentText(current.turn, text); }
      else if (type === "tool_use") { const id = string(value.id) || `${current.turn.id}:tool:${current.toolCount + 1}`; current.toolCount++; current.turn.items.push({ id, type: "mcpToolCall", tool: string(value.name), arguments: value.input, status: "inProgress" }); this.publish("item/started", { threadId: current.thread.id, turnId: current.turn.id, item: current.turn.items.at(-1) }); }
    }
  }
  private toolResult(current: ClaudeTurn, record: Fields) {
    const id = string(record.tool_use_id); const item = current.turn.items.find(entry => entry.id === id); if (item) { item.result = record.content; item.status = "completed"; this.publish("item/completed", { threadId: current.thread.id, turnId: current.turn.id, item }); }
  }
  private async retryFresh(current: ClaudeTurn, prompt: string) {
    current.retryAttempted = true; await killProcessTree(current.rpc.child); await current.rpc.close();
    const args = ["-p", "--output-format", "stream-json", "--input-format", "stream-json", "--verbose", "--include-partial-messages", ...(this.approvalMode === "auto" ? ["--dangerously-skip-permissions"] : [])];
    const env = await resolveMacProxyEnv(this.env);
    const replacement = this.spawnTurn(current.thread, current.turn, prompt, args, false, env); replacement.retryAttempted = true; this.active.set(current.thread.id, replacement);
    replacement.rpc.send({ type: "user", message: { role: "user", content: `[OPL Link] Earlier context could not be restored; workspace files remain intact. Continue from the current workspace.\n\n${prompt}` } });
  }
  private finish(current: ClaudeTurn, result: Fields | undefined, failure?: StructuredFailure) {
    if (this.active.get(current.thread.id) !== current) return;
    this.active.delete(current.thread.id); current.turn.status = failure ? "failed" : "completed"; current.thread.status = { type: failure ? "failed" : "idle" }; current.thread.updatedAt = Date.now() / 1000;
    this.publish("turn/completed", { threadId: current.thread.id, turnId: current.turn.id, turn: structuredClone(current.turn), ...(failure ? { failure } : {}), ...(result?.usage ? { usage: result.usage } : {}) });
  }
  async interruptTurn(threadId: string, turnId: string) { const current = this.active.get(threadId); if (!current || current.turn.id !== turnId) throw new LinkError("link_turn_not_active", "This turn is no longer running", 409); await killProcessTree(current.rpc.child); this.finish(current, undefined); return { threadId, turnId, accepted: true }; }
  async readModels() { return { data: this.models.length ? this.models : DEFAULT_MODELS.map(model => ({ id: model, model, name: model })) }; }
  async setArchived(threadId: string, archived: boolean) { await this.loadArchive(); this.archived.set(threadId, archived); await this.saveArchive(); const thread = this.threads.get(threadId); if (thread) thread.archived = archived; this.publish(archived ? "thread/archived" : "thread/unarchived", { threadId }); return { threadId, archived }; }
  async probeHealth() {
    const binary = await findBinary(this.env.OPL_CLAUDE_BIN || "claude", this.env);
    if (!binary) return { installed: false, handshakeOk: false, authState: "unknown" as const, version: null, detail: "claude CLI not found" };
    let version: string | null = null; try { const output = await import("node:child_process").then(module => new Promise<string>(resolve => module.execFile(binary, ["--version"], { env: this.env, timeout: 2000 }, (_error, stdout, stderr) => resolve(String(stdout || stderr))))); version = versionLine(output); } catch { /* Keep installation evidence. */ }
    return { installed: true, handshakeOk: true, authState: "unknown" as const, version, detail: "Claude Code CLI available" };
  }
}

function versionLine(value: string) { return value.trim().split("\n", 1)[0] || null; }
