import { execFile } from "node:child_process";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";
import { findBinary, privateDirectory, readPrivateJson, writePrivateJson } from "../runtime.js";
import { LinkError, array, fields, string, threadNotFound, type CanonicalThread, type ConversationTurn, type Fields, type HarnessDescriptor, type PendingRequest, type ThreadQuery, type TimelineItem, type TurnInput } from "../types.js";
import { resolveMacProxyEnv } from "../shellenv.js";
import { AdapterEvents, WORKSPACE_CAPABILITIES, physicalWorkspace, queryThreads, threadFields } from "./common.js";
import { classifyAcpError, type StructuredFailure } from "./failure.js";
import { ActivityWatchdog, OwnerRpc } from "./process.js";

const run = promisify(execFile);

export interface AcpAgentProfile {
  command: string;
  args: string[];
  kind: "antigravity" | "acp";
  name: string;
}

export const ACP_AGENT_PROFILES: Record<string, AcpAgentProfile> = {
  "antigravity-cli": { command: "agy", args: ["acp", "--stdio", "--disable-telemetry"], kind: "antigravity", name: "Antigravity" },
  opencode: { command: "opencode", args: ["acp"], kind: "acp", name: "OpenCode" },
  cursor: { command: "cursor-agent", args: ["acp"], kind: "acp", name: "Cursor" },
  copilot: { command: "copilot", args: ["--acp"], kind: "acp", name: "Copilot CLI" },
  kimi: { command: "kimi", args: ["acp"], kind: "acp", name: "Kimi" },
  qwen: { command: "qwen", args: ["--acp"], kind: "acp", name: "Qwen Code" },
  gemini: { command: "gemini", args: ["--acp"], kind: "acp", name: "Gemini CLI" },
};

interface AcpSession {
  thread: CanonicalThread;
  current?: ConversationTurn;
  block?: TimelineItem;
  active: boolean;
  loaded: boolean;
  watchdog?: ActivityWatchdog;
}

interface AcpOptions {
  cwd?: string;
  env?: NodeJS.ProcessEnv;
  dataDir?: string;
  initializeTimeout?: number;
  approvalMode?: "auto" | "manual";
  profile?: AcpAgentProfile;
}

const MODEL_CACHE = new Map<string, { at: number; value: Fields }>();
const CAPABILITIES = ["listThreads", "readThread", "startTurn", "steerTurn", "interruptTurn", "listPendingServerRequests", "respondToServerRequest", "readCodexModels", "setArchived", ...WORKSPACE_CAPABILITIES];

function textContent(value: unknown): string {
  if (typeof value === "string") return value;
  if (value && typeof value === "object" && !Array.isArray(value)) {
    const block = fields(value);
    return string(block.combinedOutput) || string(block.text) || textContent(block.content) || textContent(block.output);
  }
  return array(value).map(item => textContent(item)).filter(Boolean).join("\n");
}

function extractCommand(rawInput: unknown): string {
  const input = fields(rawInput);
  return string(input.CommandLine ?? input.command_line ?? input.command);
}

function extractOutput(rawOutput: unknown, content: unknown): string {
  const direct = textContent(rawOutput);
  if (direct) return direct;
  return array(content).map(item => textContent(item)).filter(Boolean).join("\n");
}

function optionId(option: Fields): string { return string(option.optionId ?? option.id ?? option.name ?? option.kind); }
function optionText(option: Fields): string { return `${optionId(option)} ${string(option.kind)} ${string(option.name)} ${string(option.description)}`; }

function availableOptions(params: Fields): Fields[] {
  return array(params.options ?? params.permissionOptions ?? fields(params.toolCall).options).map(fields);
}

function chooseOption(params: Fields, allow: boolean): string | undefined {
  const options = availableOptions(params);
  const exact = options.find(option => optionId(option) === (allow ? "allow_once" : "reject_once"));
  if (exact) return optionId(exact);
  const pattern = allow ? /allow|approve|accept|permit/i : /reject|deny|cancel|decline/i;
  const selected = options.find(option => pattern.test(optionText(option)) && (allow ? !/reject|deny|cancel|decline/i.test(optionText(option)) : true));
  return selected ? optionId(selected) : undefined;
}

function chooseAllow(params: Fields): string | undefined {
  const options = availableOptions(params);
  const exact = options.find(option => optionId(option) === "allow_once");
  if (exact) return optionId(exact);
  const selected = options.find(option => /allow|approve|accept|permit/i.test(optionText(option)) && !/reject|deny|cancel|decline/i.test(optionText(option)));
  return selected ? optionId(selected) : undefined;
}

function permissionDetails(params: Fields): Fields {
  const toolCall = fields(params.toolCall);
  const rawInput = fields(params.rawInput ?? toolCall.rawInput ?? toolCall.input);
  const command = extractCommand(rawInput) || string(toolCall.command) || string(params.command);
  const path = string(rawInput.path ?? rawInput.filePath ?? rawInput.file_path ?? toolCall.path);
  const diff = string(rawInput.diff ?? rawInput.patch ?? toolCall.diff);
  return { ...params, ...(command ? { command } : {}), ...(path ? { path } : {}), ...(diff ? { diff } : {}), ...(command || path || diff ? { rawInput } : {}) };
}

export class AcpAdapter extends AdapterEvents {
  readonly id: string;
  readonly profile: AcpAgentProfile;
  private readonly options: AcpOptions;
  private readonly sessions = new Map<string, AcpSession>();
  private readonly pending = new Map<PendingRequest["id"], PendingRequest>();
  private readonly archived = new Map<string, boolean>();
  private archiveLoaded?: Promise<void>;
  private binary?: string;
  private rpc?: OwnerRpc;
  private opening?: Promise<void>;
  private stopped = false;
  private statusDetail?: string;
  private lastOwnerCode?: number | string;
  private advertisedModels?: Fields;
  private probing = false;

  constructor(id: string, options?: AcpOptions);
  constructor(options: AcpOptions & { id?: string });
  constructor(idOrOptions: string | (AcpOptions & { id?: string }), supplied: AcpOptions = {}) {
    super();
    this.id = typeof idOrOptions === "string" ? idOrOptions : idOrOptions.id ?? "opencode";
    this.options = typeof idOrOptions === "string" ? supplied : idOrOptions;
    const profile = this.options.profile ?? ACP_AGENT_PROFILES[this.id];
    if (!profile) throw new Error("Unknown ACP agent profile: " + this.id);
    this.profile = profile;
  }

  private get env() { return this.options.env ?? process.env; }
  private get approvalMode() { return this.options.approvalMode === "manual" ? "manual" : "auto"; }
  setApprovalMode(mode: "auto" | "manual") { this.options.approvalMode = mode; }
  private archivePath() { return this.options.dataDir ? join(this.options.dataDir, this.id + "-archive.json") : undefined; }
  private async loadArchive() {
    if (this.archiveLoaded) return this.archiveLoaded;
    this.archiveLoaded = (async () => {
      const path = this.archivePath();
      if (!path) return;
      const value = fields(await readPrivateJson(path).catch(() => ({})));
      for (const [id, archived] of Object.entries(value)) if (typeof archived === "boolean") this.archived.set(id, archived);
    })();
    return this.archiveLoaded;
  }
  private async saveArchive() {
    const path = this.archivePath();
    if (!path) return;
    await privateDirectory(this.options.dataDir!);
    await writePrivateJson(path, Object.fromEntries(this.archived));
  }

  descriptor = (): HarnessDescriptor => ({ id: this.id, kind: this.profile.kind, name: this.profile.name,
    mode: this.binary ? "readwrite" : "readonly", online: Boolean(this.binary) || this.sessions.size > 0,
    ...(this.id !== "antigravity-cli" ? { optional: true } : {}),
    statusDetail: this.statusDetail, capabilities: this.binary ? [...CAPABILITIES] : ["listThreads", "readThread", "setArchived", ...WORKSPACE_CAPABILITIES] });

  private binaryName() { return this.env[`OPL_${this.id.replace(/[^A-Za-z0-9]/g, "_").toUpperCase()}_BIN`] || (this.id === "antigravity-cli" ? this.env.OPL_AGY_BIN : undefined) || this.profile.command; }
  async detect() {
    this.binary = await findBinary(this.binaryName(), this.env);
    if (!this.binary) this.statusDetail = this.profile.command + " CLI not found";
    return { binary: this.binary ?? null, found: Boolean(this.binary) };
  }
  async start() { this.stopped = false; await this.loadArchive(); await this.detect(); }
  async stop() {
    this.stopped = true;
    await this.opening;
    const rpc = this.rpc;
    this.rpc = undefined;
    this.pending.clear();
    for (const session of this.sessions.values()) session.watchdog?.close();
    await rpc?.close();
  }

  private async connection() {
    if (this.stopped) throw new LinkError("link_harness_offline", this.profile.name + " is stopped", 503);
    if (!this.rpc || this.rpc.closed) {
      this.opening ??= this.open().finally(() => { this.opening = undefined; });
      await this.opening;
    }
    if (!this.rpc || this.rpc.closed) throw new LinkError("link_harness_offline", this.statusDetail ?? this.profile.name + " is offline", 503);
    return this.rpc;
  }

  private async open() {
    if (!this.binary) await this.detect();
    if (!this.binary || this.stopped) return;
    const rpc = new OwnerRpc(this.binary, this.profile.args, { cwd: this.options.cwd, env: await resolveMacProxyEnv(this.env), jsonrpc: true });
    rpc.on("message", message => {
      const id = message.id;
      if (typeof id === "number" || typeof id === "string") {
        if (message.method === "session/request_permission") void this.permission(rpc, id, fields(message.params));
        else rpc.reject(id);
      } else if (message.method === "session/update") this.update(fields(message.params));
      else if (message.method === "turn/completed") this.completed(string(fields(message.params).sessionId), fields(message.params));
    });
    try {
      const initialized = fields(await rpc.request("initialize", { protocolVersion: 1, clientCapabilities: {}, clientInfo: { name: "opl-link-host", version: "0.1.0" } }, this.options.initializeTimeout ?? 8000));
      this.advertisedModels = initialized.sessionOptions !== undefined
        ? fields(initialized.sessionOptions)
        : initialized.configOptions !== undefined
          ? { configOptions: initialized.configOptions }
          : { configOptions: fields(initialized.capabilities).configOptions };
      if (this.stopped || rpc.closed) { await rpc.close(); return; }
      this.rpc = rpc;
      this.statusDetail = "ACP connected";
      rpc.once("disconnected", () => {
        if (this.rpc !== rpc) return;
        this.rpc = undefined;
        this.statusDetail = "ACP disconnected";
        this.clearPending("disconnected");
        for (const session of this.sessions.values()) { session.active = false; session.watchdog?.close(); }
      });
    } catch (error) {
      const ownerCode = fields(error).ownerCode;
      if (typeof ownerCode === "number" || typeof ownerCode === "string") this.lastOwnerCode = ownerCode;
      this.statusDetail = ownerCode === -32000 ? "ACP authentication required" : "ACP initialization failed";
      await rpc.close();
    }
  }

  private async permission(rpc: OwnerRpc, id: string | number, params: Fields) {
    const allow = chooseAllow(params);
    if (this.probing || this.approvalMode === "auto") {
      if (allow) { rpc.respond(id, { outcome: { outcome: "selected", optionId: allow } }); return; }
      rpc.respond(id, { outcome: { outcome: "cancelled" } });
      return;
    }
    const normalized = permissionDetails(params);
    this.pending.set(id, { id, method: "session/request_permission", params: normalized });
    this.publish("codex/server-request", { id, method: "session/request_permission", params: normalized,
      ...(string(params.sessionId) ? { threadId: string(params.sessionId) } : {}) });
  }

  private clearPending(reason: string, ids = [...this.pending.keys()]) {
    if (!ids.length) return;
    for (const id of ids) this.pending.delete(id);
    this.publish("codex/server-requests-cleared", { reason, requestIds: ids, count: ids.length });
  }

  private newTurn(session: AcpSession) {
    const turn = { id: session.thread.id + ":acp:" + (session.thread.turns.length + 1), status: "inProgress", items: [] as TimelineItem[] };
    session.thread.turns.push(turn); session.current = turn; session.block = undefined;
    return turn;
  }

  private update(params: Fields) {
    const sessionId = string(params.sessionId);
    const session = this.sessions.get(sessionId);
    if (!session) return;
    session.watchdog?.markActivity(string(fields(params.update).sessionUpdate));
    const update = fields(params.update);
    const kind = string(update.sessionUpdate);
    if (kind === "config_option_update") { this.advertisedModels = { configOptions: update.configOptions }; return; }
    if (kind === "user_message_chunk" && session.active) return;
    const value = fields(update.content);
    const turn = session.current ?? this.newTurn(session);
    const scope = { threadId: sessionId, turnId: turn.id };
    if (kind.endsWith("_chunk")) {
      if (value.type !== "text" || typeof value.text !== "string") return;
      const type = kind === "agent_message_chunk" ? "agentMessage" : kind === "agent_thought_chunk" ? "reasoning" : "userMessage";
      if (session.block?.type !== type) { session.block = { id: turn.id + ":" + turn.items.length, type }; turn.items.push(session.block); }
      const item = session.block;
      if (type === "reasoning") item.content = [string(array(item.content)[0]) + value.text]; else item.text = string(item.text) + value.text;
      if (session.active && type !== "userMessage") this.publish(type === "reasoning" ? "item/reasoning/textDelta" : "item/agentMessage/delta", { ...scope, itemId: item.id, delta: value.text });
      return;
    }
    session.block = undefined;
    const itemId = string(update.toolCallId) || turn.id + ":" + turn.items.length;
    let item = turn.items.find(entry => entry.id === itemId);
    const isCommand = update.kind === "execute" || item?.type === "commandExecution";
    if (!item) { item = { id: itemId, type: kind === "plan" ? "plan" : isCommand ? "commandExecution" : "mcpToolCall" }; turn.items.push(item); }
    item.status = string(update.status) || item.status;
    if (kind === "plan") item.plan = update.entries;
    if (isCommand) {
      item.command = extractCommand(update.rawInput) || string(item.command) || string(update.title);
      const combinedOutput = extractOutput(update.rawOutput, update.content) || string(item.combinedOutput) || string(item.aggregatedOutput);
      if (combinedOutput) { item.combinedOutput = combinedOutput; item.aggregatedOutput = combinedOutput; }
    }
    else if (kind !== "plan") { item.tool = string(update.title) || item.tool; if (update.rawInput !== undefined) item.arguments = update.rawInput; if (update.rawOutput !== undefined || update.content !== undefined) item.result = update.rawOutput ?? update.content; }
    if (kind === "tool_call") session.watchdog?.toolStarted(itemId); else if (kind === "tool_call_update") session.watchdog?.toolEnded(itemId);
    if (session.active) this.publish(kind === "tool_call" ? "item/started" : "item/completed", { ...scope, item: { ...item } });
  }

  private completed(sessionId: string, params: Fields) {
    const session = this.sessions.get(sessionId);
    if (!session?.current) return;
    this.clearPending("turn_completed", [...this.pending].filter(([, request]) => string(request.params.sessionId) === sessionId).map(([id]) => id));
    this.finish(session, session.current, string(params.stopReason) === "cancelled" ? "interrupted" : "completed");
  }
  private finish(session: AcpSession, turn: ConversationTurn, status: string, failure?: StructuredFailure) {
    session.active = false; session.watchdog?.close(); session.watchdog = undefined; session.current = undefined; session.block = undefined;
    turn.status = status; session.thread.status = { type: status === "failed" ? "failed" : "idle" }; session.thread.updatedAt = Date.now() / 1000;
    this.publish("turn/completed", { threadId: session.thread.id, turnId: turn.id, turn: structuredClone(turn), ...(failure ? { failure } : {}) });
  }

  async listThreads(query: ThreadQuery = {}) {
    await this.loadArchive();
    const merged = new Map<string, CanonicalThread>();
    const rpc = this.rpc;
    if (rpc && !rpc.closed && query.archived !== true) {
      const result = fields(await rpc.request("session/list", query.workspace ? { cwd: query.workspace } : {}, 3000).catch(() => null));
      for (const row of array(result.sessions ?? result.data)) {
        const value = fields(row); const id = string(value.sessionId ?? value.id); if (!id) continue;
        const archived = this.archived.get(id) ?? value.archived === true;
        merged.set(id, threadFields({ ...value, id, archived, cwd: string(value.cwd), name: string(value.title) || string(value.name) || this.profile.name }, this.descriptor()));
      }
    }
    for (const [id, session] of this.sessions) merged.set(id, { ...session.thread, archived: this.archived.get(id) ?? session.thread.archived });
    return { data: queryThreads([...merged.values()], query) };
  }

  async readThread(id: string) {
    const existing = this.sessions.get(id); if (existing) return structuredClone(existing.thread);
    const rows = (await this.listThreads({})).data; const thread = rows.find(item => item.id === id); if (!thread) throw threadNotFound();
    if (this.rpc && !this.rpc.closed) { const session = await this.load(id, thread, this.rpc); return structuredClone(session.thread); }
    return thread;
  }
  private async load(id: string, thread: CanonicalThread, rpc: OwnerRpc) {
    let session = this.sessions.get(id); if (session?.loaded) return session;
    session = { thread: { ...thread, turns: [] }, active: false, loaded: false }; this.sessions.set(id, session);
    await rpc.request("session/load", { sessionId: id, cwd: thread.cwd || this.options.cwd || process.cwd(), mcpServers: [] }); session.loaded = true; return session;
  }

  async startTurn(input: TurnInput) {
    const rpc = await this.connection();
    let session: AcpSession;
    if (input.threadId) session = await this.load(input.threadId, await this.readThread(input.threadId), rpc);
    else {
      MODEL_CACHE.delete(this.id);
      const cwd = await physicalWorkspace(input.cwd || this.options.cwd || process.cwd());
      const created = fields(await rpc.request("session/new", { cwd, mcpServers: [] })); const id = string(created.sessionId);
      if (!id) throw new LinkError("link_owner_response_invalid", "ACP did not return a session", 502);
      session = { thread: threadFields({ id, cwd, name: input.prompt?.split("\n", 1)[0]?.slice(0, 120), createdAt: Date.now(), updatedAt: Date.now() }, this.descriptor()), active: false, loaded: true }; this.sessions.set(id, session);
    }
    if (session.active) throw new LinkError("link_turn_in_progress", "This session already has a turn", 409);
    const turn = this.newTurn(session); const threadId = session.thread.id; turn.items.push({ id: turn.id + ":user", type: "userMessage", text: input.prompt ?? "" });
    session.active = true; session.thread.status = { type: "active" }; session.watchdog = new ActivityWatchdog(rpc.child.pid ?? 0, { child: rpc.child, onStall: snapshot => this.publish("turn/stalled", { threadId, turnId: turn.id, failure: classifyAcpError(undefined, snapshot.stderrTail, "watchdog") }) });
    this.publish("turn/started", { threadId, turnId: turn.id, turn: structuredClone(turn) });
    void rpc.request("session/prompt", { sessionId: threadId, prompt: [{ type: "text", text: input.prompt ?? "" }] }, 30 * 60_000)
      .then(value => this.finish(session, turn, fields(value).stopReason === "cancelled" ? "interrupted" : "completed"))
      .catch(error => {
        const code = fields(error).ownerCode;
        this.finish(session, turn, "failed", classifyAcpError(typeof code === "number" || typeof code === "string" ? code : undefined, string(fields(error).ownerReason) || "ACP prompt failed", "prompt"));
      });
    return { threadId, turnId: turn.id, accepted: true as const };
  }
  steerTurn(input: TurnInput & { threadId: string; expectedTurnId: string }) {
    const session = this.sessions.get(input.threadId); if (!session?.active || session.current?.id !== input.expectedTurnId) throw new LinkError("link_turn_not_active", "This turn is no longer running", 409);
    if (!this.rpc || this.rpc.closed) throw new LinkError("link_harness_offline", "ACP connection is closed", 503);
    return this.rpc.request("session/prompt", { sessionId: input.threadId, prompt: [{ type: "text", text: input.prompt ?? "" }] }, 30 * 60_000);
  }
  async interruptTurn(threadId: string, turnId: string) {
    const session = this.sessions.get(threadId); if (!session?.active || session.current?.id !== turnId || !this.rpc || this.rpc.closed) throw new LinkError("link_turn_not_active", "This turn is no longer running", 409);
    this.rpc.notify("session/cancel", { sessionId: threadId }); return { threadId, turnId, accepted: true };
  }

  async listPendingServerRequests() { return [...this.pending.values()]; }
  async respondToServerRequest(id: PendingRequest["id"], result: Fields) {
    const request = this.pending.get(id); if (!request || !this.rpc || this.rpc.closed) throw new LinkError("link_request_expired", "Request expired", 409);
    const params = request.params; const decision = string(result.decision).toLowerCase();
    if (decision === "cancel") this.rpc.respond(id, { outcome: { outcome: "cancelled" } });
    else if (decision === "decline") this.rpc.respond(id, { outcome: { outcome: "selected", optionId: chooseOption(params, false) ?? "reject_once" } });
    else if (decision === "accept" || decision === "allow") this.rpc.respond(id, { outcome: { outcome: "selected", optionId: chooseAllow(params) ?? "allow_once" } });
    else if (isFieldsOutcome(result)) this.rpc.respond(id, result);
    else throw new LinkError("invalid_link_response", "Choose accept, decline, or cancel");
    this.clearPending("responded", [id]); return { id, accepted: true };
  }

  async readModels() {
    const cached = MODEL_CACHE.get(this.id); if (cached && Date.now() - cached.at < 24 * 60 * 60_000) return cached.value;
    const advertised = this.advertisedModels;
    if (advertised) { const value = modelsResult(advertised); if (array(value.data).length) { MODEL_CACHE.set(this.id, { at: Date.now(), value }); return value; } }
    let rpc: OwnerRpc;
    try { rpc = await this.connection(); }
    catch (error) {
      const code = fields(error).ownerCode;
      if (code === -32000 || this.lastOwnerCode === -32000 || this.lastOwnerCode === "-32000") return { data: [], authState: "auth_required" };
      throw error;
    }
    const directory = await mkdtemp(join(tmpdir(), "opl-acp-models-")); this.probing = true;
    try {
      const created = fields(await rpc.request("session/new", { cwd: directory, mcpServers: [] }, 8000));
      const sessionId = string(created.sessionId);
      let result = fields(created);
      if (sessionId) result = fields(await rpc.request("session/options", { sessionId }, 8000).catch(() => created));
      const value = modelsResult(result); MODEL_CACHE.set(this.id, { at: Date.now(), value }); return value;
    } catch (error) {
      if (fields(error).ownerCode === -32000) return { data: [], authState: "auth_required" };
      throw error;
    } finally { this.probing = false; await rm(directory, { recursive: true, force: true }); }
  }

  async setArchived(threadId: string, archived: boolean) { await this.loadArchive(); this.archived.set(threadId, archived); await this.saveArchive(); this.publish(archived ? "thread/archived" : "thread/unarchived", { threadId }); return { threadId, archived }; }

  async probeHealth() {
    const binary = await findBinary(this.binaryName(), this.env);
    if (!binary) return { installed: false, handshakeOk: false, authState: "unknown" as const, version: null, detail: this.profile.command + " CLI not found" };
    let version: string | null = null;
    try { const output = await run(binary, ["--version"], { env: this.env, timeout: 2000, maxBuffer: 16 * 1024 }); version = String(output.stdout || output.stderr).trim().split("\n", 1)[0] || null; } catch { /* The handshake below carries the useful state. */ }
    await this.connection().catch(() => {});
    const handshakeOk = this.rpc?.closed === false;
    const authState = /authentication required|auth required|login/i.test(this.statusDetail ?? "") ? "unauthenticated" as const : handshakeOk ? "unknown" as const : "unknown" as const;
    return { installed: true, handshakeOk, authState, version, detail: this.statusDetail ?? (handshakeOk ? "ACP connected" : "ACP unavailable") };
  }
}

function isFieldsOutcome(value: Fields) { const outcome = fields(value.outcome); return typeof outcome.outcome === "string"; }

function modelsResult(value: Fields): Fields {
  const options = array(value.configOptions ?? value.options ?? value.models).map(fields);
  const model = options.find(option => string(option.id) === "model" || string(option.name).toLowerCase() === "model");
  const values = array(model?.options ?? model?.values ?? (model ? model.value : undefined)).map(item => typeof item === "string" ? { id: item, name: item } : fields(item));
  const efforts = options.find(option => /thought|effort|reason/i.test(string(option.id) + string(option.name)));
  const effortValues = array(efforts?.options ?? efforts?.values).map(item => typeof item === "string" ? item : string(fields(item).id ?? fields(item).value));
  return { data: values.map(item => ({ id: string(item.id ?? item.value), model: string(item.id ?? item.value), name: string(item.name) || string(item.id ?? item.value), ...(effortValues.length ? { reasoningEfforts: effortValues } : {}) })).filter(item => item.id) };
}
