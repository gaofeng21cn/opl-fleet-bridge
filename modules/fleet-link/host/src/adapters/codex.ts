import { homedir } from "node:os";
import { join } from "node:path";
import { connect } from "node:net";
import { execFile } from "node:child_process";
import { stat } from "node:fs/promises";
import { promisify } from "node:util";
import { findBinary } from "../runtime.js";
import { LinkError, array, fields, string, threadNotFound } from "../types.js";
import type { CanonicalThread, Fields, HarnessDescriptor, PendingRequest, ThreadQuery, TurnInput } from "../types.js";
import { AdapterEvents, WORKSPACE_CAPABILITIES, preferCanonicalThread, queryThreads, threadFields } from "./common.js";
import { OwnerRpc } from "./process.js";
import { classifyCodexError, isWriterLockConflict } from "./failure.js";
import {
  normalizeUpstreamModelId,
  queryUpstreamCatalog,
  resolveCodexUpstreamAccess,
  type UpstreamCatalogCache,
} from "./upstream-models.js";
import { resolveMacProxyEnv } from "../shellenv.js";

const run = promisify(execFile);

export const DEFAULT_IDLE_UNLOAD_MS = 15_000;
const UNLOAD_SETTLE_WAIT_MS = 65;
const LOCK_CONFLICT_MESSAGE = "该对话正在电脑端其他 Codex 客户端中打开，请关闭电脑端对应窗口后重试，或分叉新分支继续。";

const CAPABILITIES = [
  "listThreads", "readThread", "startTurn", "steerTurn", "interruptTurn", "releaseThread", "forkThread",
  "readCodexModels", "listPendingServerRequests", "respondToServerRequest", "renameThread", "setArchived",
  ...WORKSPACE_CAPABILITIES,
];

function supportsEffort(entry: Fields, targetEffort: string): boolean {
  const list = array(entry.supportedReasoningEfforts);
  if (list.length === 0) return true;
  return list.some(item => (typeof item === "string" ? item : string(fields(item).reasoningEffort ?? fields(item).effort)) === targetEffort);
}

export function applyConfiguredModelDefaults(rawModels: unknown, rawConfig: unknown): unknown {
  const rootCfg = fields(rawConfig);
  const nestedCfg = fields(rootCfg.config);
  const cfg = Object.keys(nestedCfg).length > 0 ? nestedCfg : rootCfg;
  const configuredModel = string(cfg.model);
  const configuredEffort = string(cfg.model_reasoning_effort ?? cfg.modelReasoningEffort);
  const result = fields(rawModels);
  const list = array(result.data).map(fields);
  if (!configuredModel && !configuredEffort) {
    if (list.length === 0 && "defaultModel" in result) {
      const cleaned = { ...result };
      delete cleaned.defaultModel;
      return cleaned;
    }
    return rawModels;
  }

  const matchedModel = Boolean(configuredModel && list.some(m => string(m.model) === configuredModel || string(m.id) === configuredModel));
  const hasExistingDefault = list.some(m => m.isDefault === true);
  const patchedData: Fields[] = list.map((entry, idx): Fields => {
    const isMatch = Boolean(configuredModel && (string(entry.model) === configuredModel || string(entry.id) === configuredModel));
    const promoteFallbackDefault = !matchedModel && !hasExistingDefault && idx === 0;
    const applyEffort = Boolean(configuredEffort && supportsEffort(entry, configuredEffort));
    return {
      ...entry,
      ...(matchedModel ? { isDefault: isMatch } : (promoteFallbackDefault ? { isDefault: true } : {})),
      ...(applyEffort ? { defaultReasoningEffort: configuredEffort } : {}),
    };
  });
  const fallbackDefaultEntry = patchedData.find(m => m.isDefault === true) ?? patchedData[0];
  const resolvedDefaultModel = matchedModel
    ? configuredModel
    : (fallbackDefaultEntry ? (string(fallbackDefaultEntry.model) || string(fallbackDefaultEntry.id)) : "");
  const out: Fields = { ...result, data: patchedData };
  if (resolvedDefaultModel) out.defaultModel = resolvedDefaultModel;
  else delete out.defaultModel;
  if (configuredEffort) out.defaultReasoningEffort = configuredEffort;
  return out;
}

export async function isLiveSocket(path: string): Promise<boolean> {
  if (!(await stat(path).catch(() => undefined))?.isSocket()) return false;
  return new Promise(resolve => {
    const socket = connect(path);
    const finish = (live: boolean) => { socket.destroy(); resolve(live); };
    socket.setTimeout(500, () => finish(false));
    socket.once("connect", () => finish(true));
    socket.once("error", () => finish(false));
  });
}

export class CodexAdapter extends AdapterEvents {
  readonly home: string;
  readonly socket: string;
  private binary?: string;
  private rpc?: OwnerRpc;
  private opening?: Promise<void>;
  private reconnectTimer?: NodeJS.Timeout;
  private stopped = false;
  private statusDetail?: string;
  private stateDbOnlySupported = true;
  private activeClientCount?: number;
  private readonly pending = new Map<PendingRequest["id"], PendingRequest>();
  private readonly archived = new Map<string, boolean>();
  private readonly subscribed = new Set<string>();
  private readonly activeTurns = new Map<string, Set<string>>();
  private readonly inFlight = new Map<string, number>();
  private readonly idleTimers = new Map<string, NodeJS.Timeout>();
  private readonly unsubscribing = new Set<string>();
  private readonly unsubscribeInFlight = new Map<string, Promise<void>>();
  private readonly closedWaiters = new Map<string, Set<() => void>>();
  private readonly upstreamCache: UpstreamCatalogCache = new Map();

  constructor(private readonly options: {
    env?: NodeJS.ProcessEnv;
    cwd?: string;
    home?: string;
    initializeTimeout?: number;
    approvalMode?: "auto" | "manual";
    idleUnloadMs?: number;
    fetch?: typeof globalThis.fetch;
  } = {}) {
    super();
    this.home = options.home ?? this.env.CODEX_HOME ?? join(homedir(), ".codex");
    this.socket = join(this.home, "app-server-control", "app-server-control.sock");
  }
  private get env() { return this.options.env ?? process.env; }
  private get approvalMode() { return this.options.approvalMode === "manual" ? "manual" : "auto"; }
  private get idleUnloadMs() { return Math.max(0, this.options.idleUnloadMs ?? DEFAULT_IDLE_UNLOAD_MS); }

  setApprovalMode(mode: "auto" | "manual") { this.options.approvalMode = mode; }

  setActiveClientCount(count: number) {
    this.activeClientCount = Math.max(0, Math.trunc(count));
    if (this.activeClientCount === 0) {
      for (const threadId of [...this.subscribed]) {
        this.scheduleOrReleaseIfIdle(threadId, true);
      }
    }
  }

  async detect() {
    this.binary = await findBinary(this.env.OPL_CODEX_BIN || "codex", this.env);
    if (!this.binary) this.statusDetail = "codex CLI not found";
    return { binary: this.binary ?? null, home: this.home, sharedSocketLive: this.binary ? await isLiveSocket(this.socket) : false };
  }
  descriptor = (): HarnessDescriptor => ({ id: "codex", kind: "codex", name: "Codex", mode: "readwrite",
    online: this.rpc?.closed === false, statusDetail: this.statusDetail, capabilities: this.binary ? [...CAPABILITIES] : [] });

  async start() {
    this.stopped = false;
    await this.ensureStarted();
  }
  private async ensureStarted() {
    if (this.stopped || this.rpc?.closed === false) return;
    this.opening ??= this.open().finally(() => { this.opening = undefined; });
    await this.opening;
  }
  private async open() {
    const { binary, sharedSocketLive } = await this.detect();
    if (!binary || this.stopped) return;
    const unloadArgs = ["-c", "thread_unload_delay_secs=0"];
    const modes = sharedSocketLive
      ? [["proxy", "--sock", this.socket, ...unloadArgs], ["--stdio", ...unloadArgs]]
      : [["--stdio", ...unloadArgs]];
    for (const args of modes) {
      const current = new OwnerRpc(binary, ["app-server", ...args], {
        env: await resolveMacProxyEnv({ ...this.env, CODEX_HOME: this.home }), cwd: this.options.cwd
      });
      try {
        await current.request("initialize", { clientInfo: { name: "opl-link-host", title: "OPL Link Host", version: "0.1.0" },
          capabilities: { experimentalApi: true } }, this.options.initializeTimeout ?? 5000);
        current.notify("initialized");
        if (this.stopped) { await current.close(); return; }
      } catch { await current.close(); continue; }
      this.rpc = current;
      this.stateDbOnlySupported = true;
      this.statusDetail = args[0] === "proxy" ? "Shared app-server proxy" : "App-server stdio";
      current.on("message", (message: Fields) => { if (this.rpc === current) this.message(message); });
      current.once("disconnected", () => {
        if (this.rpc !== current) return;
        this.rpc = undefined;
        this.resetLeaseState();
        this.clearRequests("disconnected");
        this.statusDetail = "Codex app-server disconnected";
        this.scheduleReconnect();
      });
      return;
    }
    this.statusDetail = "Codex app-server initialization failed";
    this.scheduleReconnect();
  }
  private scheduleReconnect() {
    if (this.stopped || this.reconnectTimer) return;
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = undefined;
      void this.ensureStarted().catch(() => this.scheduleReconnect());
    }, 5000);
    this.reconnectTimer.unref();
  }
  async stop() {
    this.stopped = true;
    clearTimeout(this.reconnectTimer);
    this.reconnectTimer = undefined;
    await this.opening;
    this.resetLeaseState();
    const current = this.rpc;
    this.rpc = undefined;
    this.pending.clear();
    this.upstreamCache.clear();
    await current?.close();
  }

  private resetLeaseState() {
    for (const timer of this.idleTimers.values()) clearTimeout(timer);
    this.idleTimers.clear();
    this.subscribed.clear();
    this.activeTurns.clear();
    this.inFlight.clear();
    this.unsubscribing.clear();
    this.unsubscribeInFlight.clear();
    for (const waiters of this.closedWaiters.values()) {
      for (const resolve of waiters) resolve();
    }
    this.closedWaiters.clear();
  }

  private addInFlight(threadId: string) {
    if (!threadId) return;
    this.inFlight.set(threadId, (this.inFlight.get(threadId) ?? 0) + 1);
    this.cancelIdleRelease(threadId);
  }

  private removeInFlight(threadId: string) {
    if (!threadId) return;
    const next = (this.inFlight.get(threadId) ?? 0) - 1;
    if (next > 0) this.inFlight.set(threadId, next);
    else this.inFlight.delete(threadId);
  }

  private markTurnActive(threadId: string, turnId: string) {
    if (!threadId) return;
    let turns = this.activeTurns.get(threadId);
    if (!turns) {
      turns = new Set();
      this.activeTurns.set(threadId, turns);
    }
    turns.add(turnId || "__active__");
    this.cancelIdleRelease(threadId);
  }

  private markTurnCompleted(threadId: string, turnId?: string) {
    if (!threadId) return;
    if (!turnId) {
      this.activeTurns.delete(threadId);
      return;
    }
    const turns = this.activeTurns.get(threadId);
    if (!turns) return;
    turns.delete(turnId);
    turns.delete("__active__");
    if (turns.size === 0) this.activeTurns.delete(threadId);
  }

  private hasPendingRequestForThread(threadId: string): boolean {
    if (!threadId) return false;
    for (const req of this.pending.values()) {
      if (string(req.params.threadId) === threadId) return true;
    }
    return false;
  }

  private isThreadBusy(threadId: string): boolean {
    if (!threadId) return false;
    return (this.inFlight.get(threadId) ?? 0) > 0
      || (this.activeTurns.get(threadId)?.size ?? 0) > 0
      || this.hasPendingRequestForThread(threadId);
  }

  private cancelIdleRelease(threadId: string) {
    const existing = this.idleTimers.get(threadId);
    if (existing) {
      clearTimeout(existing);
      this.idleTimers.delete(threadId);
    }
  }

  private notifyThreadClosed(threadId: string) {
    const waiters = this.closedWaiters.get(threadId);
    if (!waiters) return;
    this.closedWaiters.delete(threadId);
    for (const resolve of waiters) resolve();
  }

  private waitForThreadClosedOrSettle(threadId: string, maxMs = UNLOAD_SETTLE_WAIT_MS): Promise<void> {
    if (!this.rpc || this.rpc.closed || maxMs <= 0) return Promise.resolve();
    return new Promise(resolve => {
      let waiters = this.closedWaiters.get(threadId);
      if (!waiters) {
        waiters = new Set();
        this.closedWaiters.set(threadId, waiters);
      }
      const done = () => {
        clearTimeout(timer);
        waiters?.delete(done);
        if (waiters?.size === 0) this.closedWaiters.delete(threadId);
        resolve();
      };
      const timer = setTimeout(done, maxMs);
      timer.unref();
      waiters.add(done);
    });
  }

  private scheduleOrReleaseIfIdle(threadId: string, immediate = false) {
    if (!threadId || this.stopped || !this.rpc || this.rpc.closed || !this.subscribed.has(threadId)) {
      this.cancelIdleRelease(threadId);
      return;
    }
    if (this.isThreadBusy(threadId)) {
      this.cancelIdleRelease(threadId);
      return;
    }
    const noActiveViewers = this.activeClientCount === 0;
    if (immediate || noActiveViewers || this.idleUnloadMs <= 0) {
      this.cancelIdleRelease(threadId);
      void this.unsubscribeThread(threadId);
      return;
    }
    this.cancelIdleRelease(threadId);
    const timer = setTimeout(() => {
      this.idleTimers.delete(threadId);
      if (!this.stopped && this.subscribed.has(threadId) && !this.isThreadBusy(threadId)) {
        void this.unsubscribeThread(threadId);
      }
    }, this.idleUnloadMs);
    timer.unref();
    this.idleTimers.set(threadId, timer);
  }

  private unsubscribeThread(threadId: string): Promise<void> {
    const existing = this.unsubscribeInFlight.get(threadId);
    if (existing) return existing;
    if (!threadId || !this.subscribed.has(threadId) || this.isThreadBusy(threadId) || !this.rpc || this.rpc.closed) {
      return Promise.resolve();
    }
    this.cancelIdleRelease(threadId);
    this.subscribed.delete(threadId);
    this.unsubscribing.add(threadId);
    const rpc = this.rpc;
    const task = (async () => {
      const closedSignal = this.waitForThreadClosedOrSettle(threadId);
      try {
        const res = fields(await rpc.request("thread/unsubscribe", { threadId }, 5000));
        const status = string(res.status);
        if (status === "unsubscribed") {
          await closedSignal;
        }
      } catch {
        // Ignore if connection closed or server does not require explicit unsubscribe.
      } finally {
        this.notifyThreadClosed(threadId);
        this.unsubscribing.delete(threadId);
      }
    })().finally(() => {
      if (this.unsubscribeInFlight.get(threadId) === task) {
        this.unsubscribeInFlight.delete(threadId);
      }
    });
    this.unsubscribeInFlight.set(threadId, task);
    return task;
  }

  async releaseThread(threadId?: string): Promise<{ released: string[] }> {
    const targets = threadId
      ? (this.subscribed.has(threadId) ? [threadId] : [])
      : [...this.subscribed];
    const released: string[] = [];
    for (const id of targets) {
      if (this.isThreadBusy(id)) continue;
      await this.unsubscribeThread(id);
      released.push(id);
    }
    return { released };
  }

  private message(message: Fields) {
    const method = string(message.method);
    const params = fields(message.params);
    const threadId = string(params.threadId) || string(fields(params.thread).id);
    if (typeof message.id === "string" || typeof message.id === "number") {
      const enrichedParams = { ...params, ...(threadId ? { threadId } : {}) };
      this.pending.set(message.id, { id: message.id, method, params: enrichedParams });
      if (threadId) this.cancelIdleRelease(threadId);
      this.publish("codex/server-request", { id: message.id, method, params: enrichedParams });
      return;
    }
    if (method === "serverRequest/resolved" && (typeof params.requestId === "string" || typeof params.requestId === "number")) {
      const resolvedReq = this.pending.get(params.requestId);
      const targetThreadId = threadId || string(resolvedReq?.params.threadId);
      this.clearRequests("resolved", [params.requestId], targetThreadId);
      if (targetThreadId) this.scheduleOrReleaseIfIdle(targetThreadId);
      return;
    }
    if (method === "turn/started" && threadId) {
      const turnId = string(fields(params.turn).id) || string(params.turnId);
      this.markTurnActive(threadId, turnId);
    }
    if (method === "turn/completed") {
      const rawTurnId = fields(params.turn).id ?? params.turnId;
      const turnId = string(rawTurnId);
      const ids = [...this.pending.values()].filter(request => request.params.threadId === threadId &&
        request.params.turnId === rawTurnId).map(request => request.id);
      this.clearRequests("turn_completed", ids, threadId);
      if (threadId) {
        this.markTurnCompleted(threadId, turnId || undefined);
        this.scheduleOrReleaseIfIdle(threadId);
      }
    }
    if (method === "thread/status/changed" && threadId) {
      const statusObj = fields(params.status);
      const statusType = string(statusObj.type);
      const activeFlags = array(statusObj.activeFlags);
      if (statusType === "notLoaded") {
        this.activeTurns.delete(threadId);
        this.subscribed.delete(threadId);
        this.cancelIdleRelease(threadId);
        if (this.unsubscribing.has(threadId)) return;
      } else if ((statusType === "idle" || statusType === "systemError") && activeFlags.length === 0) {
        this.activeTurns.delete(threadId);
        this.scheduleOrReleaseIfIdle(threadId);
      } else if (statusType === "active") {
        this.cancelIdleRelease(threadId);
      }
    }
    if (method === "thread/closed" && threadId) {
      this.activeTurns.delete(threadId);
      this.subscribed.delete(threadId);
      this.cancelIdleRelease(threadId);
      this.notifyThreadClosed(threadId);
      if (this.unsubscribing.delete(threadId)) return;
    }
    if (method === "thread/archived") {
      this.archived.set(threadId, true);
      if (threadId) {
        this.activeTurns.delete(threadId);
        this.subscribed.delete(threadId);
        this.cancelIdleRelease(threadId);
      }
    }
    if (method === "thread/unarchived") this.archived.set(threadId, false);
    const retrying = params.willRetry === true || fields(params.errorInfo).willRetry === true || /reconnecting|retrying/i.test(string(params.message));
    const turn = fields(params.turn);
    const failed = string(turn.status).toLowerCase() === "failed" || params.isError === true || params.error !== undefined;
    const failure = !retrying && failed
      ? classifyCodexError(params.errorInfo ?? params.error ?? params, string(params.message) || string(params.error))
      : undefined;
    if (threadId || failure || /error|failed/i.test(method)) this.publish(method, { ...params, ...(threadId ? { threadId } : {}), ...(failure ? { failure } : {}) });
  }

  private clearRequests(reason: string, ids = [...this.pending.keys()], threadId?: string) {
    if (!ids.length) return;
    for (const id of ids) this.pending.delete(id);
    this.publish("codex/server-requests-cleared", { reason, count: ids.length, requestIds: ids, threadId });
    // iOS clears its projection on this event. Re-emit requests the owner still holds.
    for (const request of this.pending.values()) this.publish("codex/server-request", { ...request });
  }

  private async request(method: string, params?: Fields) {
    await this.ensureStarted();
    if (!this.rpc) throw new LinkError("link_harness_offline", this.statusDetail ?? "Codex is offline", 503);
    try { return await this.rpc.request(method, params); }
    catch (error) {
      const entry = fields(error);
      const message = string(entry.ownerReason) || string(entry.message) || method + " failed";
      const failure = classifyCodexError({ ...entry, ...(method === "thread/resume" ? { resume: true } : {}) }, message);
      if (failure.kind === "THREAD_LOCKED" || isWriterLockConflict(message)) {
        throw Object.assign(new LinkError("link_thread_locked", LOCK_CONFLICT_MESSAGE, 409), {
          ownerCode: entry.ownerCode,
          ownerReason: message,
          failure,
        });
      }
      throw Object.assign(error instanceof Error ? error : new LinkError("link_owner_rejected", message, 502), { failure });
    }
  }
  private async listThreadPage(params: Fields) {
    if (!this.stateDbOnlySupported) return this.request("thread/list", params);
    try {
      return await this.request("thread/list", { ...params, useStateDbOnly: true });
    } catch (error) {
      const err = fields(error);
      const reason = typeof err.ownerReason === "string" ? err.ownerReason : "";
      if (err.ownerCode === -32602 || /invalid params|unknown field|useStateDbOnly/i.test(reason)) {
        this.stateDbOnlySupported = false;
        return this.request("thread/list", params);
      }
      throw error;
    }
  }
  async listThreads(query: ThreadQuery = {}) {
    const limit = query.limit ?? 100;
    const byId = new Map<string, CanonicalThread>();
    for (const archived of query.archived === undefined ? [false, true] : [query.archived]) {
      let cursor: string | undefined;
      const seenForBucket = new Set<string>();
      for (let page = 0; page < 5 && seenForBucket.size < limit; page++) {
        const result = fields(await this.listThreadPage({
          archived, limit, cursor, sortKey: "updated_at",
          ...(query.searchTerm ? { searchTerm: query.searchTerm } : {}), ...(query.workspace ? { cwd: query.workspace } : {}),
        }));
        const rows = array(result.data)
          .map(thread => threadFields({ ...fields(thread), archived }, this.descriptor()))
          .filter(thread => thread.id);
        for (const thread of queryThreads(rows, { ...query, archived, limit: Number.MAX_SAFE_INTEGER })) {
          const existing = byId.get(thread.id);
          byId.set(thread.id, existing ? preferCanonicalThread(existing, thread) : thread);
          seenForBucket.add(thread.id);
        }
        const next = string(result.nextCursor);
        if (!next || next === cursor) break;
        cursor = next;
      }
    }
    for (const thread of byId.values()) this.archived.set(thread.id, thread.archived);
    return { data: queryThreads([...byId.values()], query) };
  }
  async readThread(threadId: string) {
    let reply;
    try { reply = fields(await this.request("thread/read", { threadId, includeTurns: true })); }
    catch (error) {
      const reason = fields(error).ownerReason;
      if (typeof reason === "string" && /not found|unknown thread|no rollout|does not exist|invalid thread id/i.test(reason)) throw threadNotFound();
      if (typeof reason === "string" && /not materialized/i.test(reason)) {
        reply = fields(await this.request("thread/read", { threadId, includeTurns: false }));
      } else throw error;
    }
    const raw = fields(reply.thread);
    if (raw.id !== threadId) throw threadNotFound();
    return threadFields({ ...raw, archived: raw.archived ?? this.archived.get(threadId) }, this.descriptor());
  }
  private inputs(input: TurnInput) {
    return [...(input.prompt ? [{ type: "text", text: input.prompt, text_elements: [] }] : []), ...input.inputs ?? []];
  }
  async startTurn(input: TurnInput) {
    if (input.threadId && input.forkFromThreadId) {
      throw new LinkError("invalid_link_request", "Provide either threadId or forkFromThreadId");
    }
    const lockTarget = input.threadId || input.forkFromThreadId;
    if (lockTarget) {
      await this.unsubscribeInFlight.get(lockTarget)?.catch(() => {});
    }
    let threadId = input.threadId;
    let trackedInFlightId = "";
    if (threadId) {
      trackedInFlightId = threadId;
      this.addInFlight(trackedInFlightId);
    }
    try {
      if (threadId) {
        this.cancelIdleRelease(threadId);
        await this.request("thread/resume", { threadId });
        this.subscribed.add(threadId);
      } else if (input.forkFromThreadId) {
        const forked = fields(await this.request("thread/fork", { threadId: input.forkFromThreadId, excludeTurns: true }));
        threadId = string(fields(forked.thread).id);
        if (threadId) {
          this.subscribed.add(threadId);
          trackedInFlightId = threadId;
          this.addInFlight(trackedInFlightId);
        }
      } else {
        threadId = string(fields(fields(await this.request("thread/start", {
          cwd: input.cwd ?? this.options.cwd,
          sandbox: this.approvalMode === "manual" ? "workspace-write" : "danger-full-access",
          approvalPolicy: this.approvalMode === "manual" ? "on-request" : "never",
        })).thread).id);
        if (threadId) {
          this.subscribed.add(threadId);
          trackedInFlightId = threadId;
          this.addInFlight(trackedInFlightId);
        }
      }
      if (!threadId) throw new LinkError("invalid_app_server_response", "Codex did not return a conversation", 502);
      const turn = fields(fields(await this.request("turn/start", {
        threadId,
        input: this.inputs(input),
        model: input.model,
        effort: input.reasoningEffort,
      })).turn);
      const turnId = string(turn.id);
      if (!turnId) throw new LinkError("invalid_app_server_response", "Codex did not confirm the turn", 502);
      this.markTurnActive(threadId, turnId);
      return { threadId, turnId, accepted: true as const };
    } finally {
      if (trackedInFlightId) this.removeInFlight(trackedInFlightId);
      if (threadId && this.subscribed.has(threadId) && !this.isThreadBusy(threadId)) {
        this.scheduleOrReleaseIfIdle(threadId);
      }
    }
  }
  steerTurn(input: TurnInput & { threadId: string; expectedTurnId: string }) {
    this.cancelIdleRelease(input.threadId);
    return this.request("turn/steer", { threadId: input.threadId, expectedTurnId: input.expectedTurnId, input: this.inputs(input) });
  }
  interruptTurn(threadId: string, turnId: string) { return this.request("turn/interrupt", { threadId, turnId }); }
  async readModels() {
    const [models, config] = await Promise.all([
      this.request("model/list", { limit: 100 }),
      this.request("config/read", {}).catch(() => null),
    ]);
    const access = resolveCodexUpstreamAccess({
      codexHome: this.home,
      env: this.env,
      rpcConfig: config,
    });
    let filteredModels: unknown = models;
    if (access.active) {
      const decision = await queryUpstreamCatalog({
        access,
        kind: "codex",
        fetchImpl: this.options.fetch,
        cache: this.upstreamCache,
      });
      const root = fields(models);
      if (decision.mode === "empty") {
        filteredModels = { ...root, data: [] };
      } else if (decision.mode === "intersect") {
        const rows = array(root.data).map(fields).filter(row => {
          const id = normalizeUpstreamModelId(row.id);
          const model = normalizeUpstreamModelId(row.model);
          return Boolean((id && decision.ids.has(id)) || (model && decision.ids.has(model)));
        });
        filteredModels = { ...root, data: rows };
      }
    }
    return applyConfiguredModelDefaults(filteredModels, config);
  }
  async renameThread(threadId: string, name: string) {
    await this.request("thread/name/set", { threadId, name }); return { threadId, name };
  }
  async setArchived(threadId: string, archived: boolean) {
    await this.request(archived ? "thread/archive" : "thread/unarchive", { threadId });
    this.archived.set(threadId, archived);
    if (archived) {
      this.activeTurns.delete(threadId);
      this.subscribed.delete(threadId);
      this.cancelIdleRelease(threadId);
    }
    return { threadId, archived };
  }
  async listPendingServerRequests() { return [...this.pending.values()]; }
  async respondToServerRequest(id: PendingRequest["id"], result: Fields) {
    const existing = this.pending.get(id);
    if (!this.rpc || !existing) throw new LinkError("link_request_expired", "Request expired", 409);
    const threadId = string(existing.params.threadId);
    this.rpc.respond(id, result);
    this.clearRequests("responded", [id], threadId || undefined);
    if (threadId) this.scheduleOrReleaseIfIdle(threadId);
    return { id, accepted: true };
  }

  async probeHealth() {
    const binary = await findBinary(this.env.OPL_CODEX_BIN || "codex", this.env);
    if (!binary) return { installed: false, handshakeOk: false, authState: "unknown" as const, version: null, detail: "codex CLI not found" };
    let version: string | null = null;
    try {
      const output = await run(binary, ["--version"], { env: this.env, timeout: 2000, maxBuffer: 16 * 1024 });
      version = String(output.stdout || output.stderr).trim().split("\n", 1)[0] || null;
    } catch { /* Health still reports installation and handshake state. */ }
    await this.ensureStarted().catch(() => {});
    const handshakeOk = this.rpc?.closed === false;
    const detail = this.statusDetail ?? (handshakeOk ? "Codex app-server connected" : "Codex app-server unavailable");
    const authState = /auth|credential|login/i.test(detail) && !handshakeOk ? "unauthenticated" as const : "unknown" as const;
    return { installed: true, handshakeOk, authState, version, detail };
  }
}
