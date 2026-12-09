import { execFile } from "node:child_process";
import { homedir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";
import { findBinary } from "../runtime.js";
import { LinkError, array, fields, string, threadNotFound } from "../types.js";
import type { CanonicalThread, ConversationTurn, Fields, HandoffSource, HarnessDescriptor, ThreadQuery, TimelineItem, TurnInput } from "../types.js";
import { AntigravityBrain, cleanTitleCandidate, contentText, isTemporaryWorkspacePath, safeSessionId } from "./antigravity-desktop.js";
import { AdapterEvents, WORKSPACE_CAPABILITIES, physicalWorkspace, queryThreads, threadFields } from "./common.js";
import { OwnerRpc } from "./process.js";

import {
  AGY_NON_CHAT_MODEL_RE,
  isAgyGatewayFallbackModelAdmitted,
  queryUpstreamCatalog,
  resolveAgyUpstreamAccess,
  type UpstreamCatalogCache,
} from "./upstream-models.js";

const run = promisify(execFile);

interface Session { thread: CanonicalThread; current?: ConversationTurn; loading?: Promise<void>; loaded: boolean; active: boolean; block?: TimelineItem; currentModelId?: string }
const CAPABILITIES = ["listThreads", "readThread", "startTurn", "interruptTurn", "handoffFromReadOnly", "readCodexModels", "setArchived", "listPendingServerRequests", "respondToServerRequest", ...WORKSPACE_CAPABILITIES];

const AGY_EFFORT_ORDER = ["low", "medium", "high", "xhigh", "max", "ultra"] as const;
const AGY_PREFERRED_EFFORTS = ["high", "medium", "xhigh", "low", "max", "ultra"] as const;
const AGY_FALLBACK_GATEWAY_EFFORTS = ["low", "medium", "high", "xhigh"] as const;
const AGY_NON_CHAT_RE = AGY_NON_CHAT_MODEL_RE;
const AGY_EFFORT_SUFFIX_RE = /^(.+)-(low|medium|high|xhigh|max|ultra)$/i;
const AGY_EFFORT_LABEL_SUFFIX_RE = /\s*\((?:Low|Medium|High|XHigh|Extra High|Max|Maximum|Ultra)\)\s*$/i;

export interface AgyRawModelEntry {
  modelId: string;
  name?: string;
}

function splitModelEffort(rawId: string): { base: string; effort?: string } {
  const trimmed = rawId.trim();
  const match = AGY_EFFORT_SUFFIX_RE.exec(trimmed);
  return match ? { base: match[1], effort: match[2].toLowerCase() } : { base: trimmed };
}

function formatAgyModelLabel(modelId: string): string {
  if (modelId === "gemini-4-neon") return "Gemini 4 Neon";
  return modelId
    .split("-")
    .filter(Boolean)
    .map(part => (/^\d/.test(part) ? part : part.charAt(0).toUpperCase() + part.slice(1)))
    .join(" ");
}

export function parseAgyCliModelsText(stdout: string): AgyRawModelEntry[] {
  if (typeof stdout !== "string" || !stdout.trim()) return [];
  const entries: AgyRawModelEntry[] = [];
  for (const rawLine of stdout.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line || /^(?:available models:?|fetching\b)/i.test(line)) continue;
    const tabMatch = /^([a-z0-9][a-z0-9._-]+)\t+(.+)$/i.exec(line);
    const fallbackMatch = tabMatch ? null : /^([a-z0-9][a-z0-9._-]+)(?:\s+-\s+(.+))?$/i.exec(line);
    const match = tabMatch ?? fallbackMatch;
    if (!match) continue;
    const modelId = match[1].trim();
    if (!modelId || AGY_NON_CHAT_RE.test(modelId)) continue;
    const name = match[2]?.trim() || undefined;
    entries.push({ modelId, ...(name ? { name } : {}) });
  }
  return entries;
}

export function buildAgyModelsCatalog(entries: AgyRawModelEntry[], currentModelId?: string) {
  const variantIds = new Map<string, string>();
  const knownIds = new Set<string>();
  const dedupedEntries: AgyRawModelEntry[] = [];
  const grouped = new Map<string, { baseId: string; displayName: string; efforts: Set<string> }>();

  for (const raw of entries) {
    const modelId = string(raw.modelId).trim();
    if (!modelId || AGY_NON_CHAT_RE.test(modelId) || knownIds.has(modelId)) continue;
    knownIds.add(modelId);
    dedupedEntries.push({ modelId, ...(raw.name ? { name: raw.name } : {}) });

    const { base, effort } = splitModelEffort(modelId);
    const cleanedName = (effort
      ? string(raw.name).replace(AGY_EFFORT_LABEL_SUFFIX_RE, "")
      : string(raw.name)).trim();
    let entry = grouped.get(base);
    if (!entry) {
      entry = { baseId: base, displayName: cleanedName || formatAgyModelLabel(base), efforts: new Set() };
      grouped.set(base, entry);
    } else if (!entry.displayName && cleanedName) {
      entry.displayName = cleanedName;
    }
    if (effort) {
      entry.efforts.add(effort);
      variantIds.set(`${base}\0${effort}`, modelId);
    }
  }

  let defaultModel: string | undefined;
  let defaultReasoningEffort: string | undefined;
  const trimmedCurrent = string(currentModelId).trim();
  if (trimmedCurrent && knownIds.has(trimmedCurrent)) {
    const split = splitModelEffort(trimmedCurrent);
    defaultModel = split.base;
    defaultReasoningEffort = split.effort;
  } else if (trimmedCurrent && grouped.has(trimmedCurrent)) {
    defaultModel = trimmedCurrent;
  } else if (grouped.has("gemini-4-neon")) {
    defaultModel = "gemini-4-neon";
  } else {
    defaultModel = grouped.keys().next().value;
  }

  const orderedGroups = [...grouped.values()].sort((a, b) => {
    if (a.baseId === "gemini-4-neon" && b.baseId !== "gemini-4-neon") return -1;
    if (b.baseId === "gemini-4-neon" && a.baseId !== "gemini-4-neon") return 1;
    return 0;
  });

  const data = orderedGroups.map(group => {
    const sortedEfforts = AGY_EFFORT_ORDER.filter(effort => group.efforts.has(effort));
    const isDefault = group.baseId === defaultModel;
    let modelDefaultEffort: string | undefined;
    if (sortedEfforts.length > 0) {
      if (isDefault && defaultReasoningEffort && sortedEfforts.includes(defaultReasoningEffort as (typeof AGY_EFFORT_ORDER)[number])) {
        modelDefaultEffort = defaultReasoningEffort;
      } else if (sortedEfforts.includes("high")) {
        modelDefaultEffort = "high";
      } else if (sortedEfforts.includes("medium")) {
        modelDefaultEffort = "medium";
      } else {
        modelDefaultEffort = sortedEfforts.at(-1);
      }
      if (isDefault && !defaultReasoningEffort) {
        defaultReasoningEffort = modelDefaultEffort;
      }
    }
    return {
      id: group.baseId,
      model: group.baseId,
      displayName: group.displayName || formatAgyModelLabel(group.baseId),
      isDefault,
      ...(modelDefaultEffort ? { defaultReasoningEffort: modelDefaultEffort } : {}),
      supportedReasoningEfforts: sortedEfforts.map(reasoningEffort => ({ reasoningEffort })),
    };
  });

  return {
    response: {
      data,
      ...(defaultModel ? { defaultModel } : {}),
      ...(defaultReasoningEffort ? { defaultReasoningEffort } : {}),
      nextCursor: null,
    },
    variantIds,
    knownIds,
    entries: dedupedEntries,
  };
}

export function resolveAgyWireModelId(options: {
  model?: string;
  reasoningEffort?: string;
  currentModelId?: string;
  knownIds?: ReadonlySet<string>;
  variantIds?: ReadonlyMap<string, string>;
}): { modelId?: string; baseModel?: string; effort?: string } {
  const model = string(options.model).trim();
  const reasoningEffort = string(options.reasoningEffort).trim().toLowerCase();
  const currentModelId = string(options.currentModelId).trim();
  const knownIds = options.knownIds;
  const variantIds = options.variantIds;

  if (!model && !reasoningEffort) return {};
  if (model && knownIds?.has(model) && !reasoningEffort) {
    const split = splitModelEffort(model);
    return { modelId: model, baseModel: split.base, ...(split.effort ? { effort: split.effort } : {}) };
  }

  const targetBase = model ? splitModelEffort(model).base : (currentModelId ? splitModelEffort(currentModelId).base : "");
  const targetEffort = reasoningEffort || (model ? splitModelEffort(model).effort ?? "" : "") || (currentModelId ? splitModelEffort(currentModelId).effort ?? "" : "");

  const findPreferredVariant = (base: string): { modelId: string; effort: string } | undefined => {
    for (const candidate of AGY_PREFERRED_EFFORTS) {
      const hit = variantIds?.get(`${base}\0${candidate}`);
      if (hit) return { modelId: hit, effort: candidate };
    }
    if (variantIds) {
      const prefix = `${base}\0`;
      for (const [k, v] of variantIds) {
        if (k.startsWith(prefix)) return { modelId: v, effort: k.slice(prefix.length) };
      }
    }
    return undefined;
  };

  let modelId: string | undefined;
  let effectiveEffort = targetEffort;
  if (targetBase && targetEffort) {
    const directVariant = variantIds?.get(`${targetBase}\0${targetEffort}`);
    if (directVariant) {
      modelId = directVariant;
    } else if (knownIds?.has(`${targetBase}-${targetEffort}`)) {
      modelId = `${targetBase}-${targetEffort}`;
    } else if (knownIds && knownIds.size > 0 && knownIds.has(targetBase)) {
      modelId = targetBase;
    } else if (knownIds && knownIds.size > 0) {
      const preferred = findPreferredVariant(targetBase);
      if (preferred) {
        modelId = preferred.modelId;
        effectiveEffort = preferred.effort;
      } else {
        modelId = targetBase;
      }
    } else {
      modelId = `${targetBase}-${targetEffort}`;
    }
  } else if (targetBase) {
    if (knownIds?.has(targetBase)) {
      modelId = targetBase;
    } else {
      const preferred = findPreferredVariant(targetBase);
      if (preferred) {
        modelId = preferred.modelId;
        effectiveEffort = preferred.effort;
      } else {
        modelId = targetBase;
      }
    }
  }

  return {
    ...(modelId ? { modelId } : {}),
    ...(targetBase ? { baseModel: targetBase } : {}),
    ...(effectiveEffort ? { effort: effectiveEffort } : {}),
  };
}

export class AntigravityCliAdapter extends AdapterEvents {
  readonly home: string;
  private readonly brain: AntigravityBrain;
  private readonly sessions = new Map<string, Session>();
  private binary?: string;
  private rpc?: OwnerRpc;
  private opening?: Promise<void>;
  private available = false;
  private stopped = false;
  private statusDetail?: string;
  private activeCatalog?: ReturnType<typeof buildAgyModelsCatalog>;
  private cliRawCache?: { expiresAt: number; entries: AgyRawModelEntry[] };
  private acpRawModels?: { entries: AgyRawModelEntry[]; currentModelId?: string };
  private readonly upstreamCache: UpstreamCatalogCache = new Map();
  private readonly pending = new Map<string | number, { id: string | number; method: string; params: Fields }>();
  constructor(private readonly options: {
    home?: string;
    cwd?: string;
    env?: NodeJS.ProcessEnv;
    initializeTimeout?: number;
    dataDir?: string;
    approvalMode?: "auto" | "manual";
    fetch?: typeof globalThis.fetch;
  } = {}) {
    super();
    this.home = options.home ?? this.env.ANTIGRAVITY_CLI_HOME ?? join(homedir(), ".gemini", "antigravity-cli");
    this.brain = new AntigravityBrain(
      this.home,
      this.descriptor,
      options.dataDir ? join(options.dataDir, "antigravity-cli-archive.json") : undefined,
      { defaultArchiveProbes: true },
    );
  }
  private get env() { return this.options.env ?? process.env; }
  private get approvalMode() { return this.options.approvalMode === "manual" ? "manual" : "auto"; }
  setApprovalMode(mode: "auto" | "manual") { this.options.approvalMode = mode; }
  async detect() {
    this.binary = await findBinary(this.env.OPL_AGY_BIN || "agy", this.env);
    this.available = await this.brain.exists();
    if (!this.binary) this.statusDetail = "agy CLI not found";
    return { binary: this.binary ?? null, home: this.home, brain: this.brain.root, found: this.available };
  }
  descriptor = (): HarnessDescriptor => {
    const write = Boolean(this.binary);
    return { id: "antigravity-cli", kind: "antigravity", name: "Antigravity", mode: write ? "readwrite" : "readonly",
      online: write || this.available, statusDetail: this.statusDetail,
      capabilities: write ? [...CAPABILITIES] : ["listThreads", "readThread", "setArchived", ...WORKSPACE_CAPABILITIES] };
  };
  async start() { this.stopped = false; await this.detect(); }
  async stop() {
    this.stopped = true;
    await this.opening;
    const rpc = this.rpc;
    this.rpc = undefined;
    this.sessions.clear();
    this.activeCatalog = undefined;
    this.cliRawCache = undefined;
    this.acpRawModels = undefined;
    this.upstreamCache.clear();
    await rpc?.close();
  }

  private captureAcpSessionModels(payload: Fields, session?: Session) {
    const modelsObj = fields(payload.models);
    const availableRaw = array(modelsObj.availableModels);
    const currentModelId = string(modelsObj.currentModelId).trim() || undefined;
    const entries: AgyRawModelEntry[] = [];

    for (const item of availableRaw) {
      const obj = fields(item);
      const modelId = string(obj.modelId ?? obj.id).trim();
      if (!modelId || AGY_NON_CHAT_RE.test(modelId)) continue;
      const name = string(obj.name ?? obj.displayName).trim() || undefined;
      entries.push({ modelId, ...(name ? { name } : {}) });
    }

    let resolvedCurrent = currentModelId && !AGY_NON_CHAT_RE.test(currentModelId) ? currentModelId : undefined;
    if (entries.length === 0) {
      const configOpts = array(payload.configOptions).map(fields);
      const modelOpt = configOpts.find(opt => string(opt.id) === "model" || string(opt.category) === "model");
      const thoughtOpt = configOpts.find(opt => string(opt.id) === "thought_level" || string(opt.category) === "thought_level");
      const thoughtValues = array(thoughtOpt?.options).map(item => string(fields(item).value ?? fields(item).id).trim().toLowerCase()).filter(Boolean);
      const currentBase = string(modelOpt?.currentValue).trim();
      const currentThought = string(thoughtOpt?.currentValue).trim().toLowerCase();
      if (currentBase && !AGY_NON_CHAT_RE.test(currentBase)) {
        resolvedCurrent ??= currentThought ? `${currentBase}-${currentThought}` : currentBase;
      }
      for (const opt of array(modelOpt?.options)) {
        const obj = fields(opt);
        const base = string(obj.value ?? obj.id).trim();
        if (!base || AGY_NON_CHAT_RE.test(base)) continue;
        const label = string(obj.name).trim();
        if (thoughtValues.length > 0) {
          for (const effort of thoughtValues) {
            entries.push({ modelId: `${base}-${effort}`, ...(label ? { name: `${label} (${effort})` } : {}) });
          }
        } else {
          entries.push({ modelId: base, ...(label ? { name: label } : {}) });
        }
      }
    }

    if (entries.length > 0) {
      this.acpRawModels = { entries, currentModelId: resolvedCurrent };
      this.activeCatalog ??= buildAgyModelsCatalog(entries, resolvedCurrent);
    } else if (resolvedCurrent && this.acpRawModels?.entries.length) {
      this.acpRawModels = { entries: this.acpRawModels.entries, currentModelId: resolvedCurrent };
    }

    if (session && resolvedCurrent) {
      session.currentModelId = resolvedCurrent;
    }
  }

  private async resolveRawCliEntries(): Promise<AgyRawModelEntry[]> {
    if (this.acpRawModels?.entries.length) {
      return this.acpRawModels.entries;
    }
    if (this.cliRawCache && this.cliRawCache.expiresAt > Date.now()) {
      return this.cliRawCache.entries;
    }
    if (!this.binary) return [];
    try {
      const output = await run(this.binary, ["models"], {
        env: { ...this.env, AGY_CLI_DISABLE_AUTO_UPDATE: "true" },
        timeout: 8000,
        maxBuffer: 256 * 1024,
      });
      const parsed = parseAgyCliModelsText(String(output.stdout ?? ""));
      this.cliRawCache = {
        expiresAt: Date.now() + (parsed.length > 0 ? 60_000 : 15_000),
        entries: parsed,
      };
      return parsed;
    } catch {
      return this.acpRawModels?.entries ?? [];
    }
  }

  async readModels() {
    if (!this.binary) await this.detect();
    if (!this.binary) return { data: [], nextCursor: null };

    const rawEntries = await this.resolveRawCliEntries();
    const currentModelId = this.acpRawModels?.currentModelId;
    const access = resolveAgyUpstreamAccess({ agyHome: this.home, env: this.env });

    if (!access.active) {
      const catalog = buildAgyModelsCatalog(rawEntries, currentModelId);
      this.activeCatalog = catalog;
      return catalog.response;
    }

    const decision = await queryUpstreamCatalog({
      access,
      kind: "agy",
      fetchImpl: this.options.fetch,
      cache: this.upstreamCache,
    });

    if (decision.mode === "empty") {
      this.activeCatalog = buildAgyModelsCatalog([]);
      return { data: [], nextCursor: null };
    }

    if (decision.mode === "fail_open") {
      const catalog = buildAgyModelsCatalog(rawEntries, currentModelId);
      this.activeCatalog = catalog;
      return catalog.response;
    }

    let intersectedEntries: AgyRawModelEntry[];
    if (rawEntries.length > 0) {
      intersectedEntries = rawEntries.filter(entry => {
        const lowerFull = entry.modelId.trim().toLowerCase();
        const lowerBase = splitModelEffort(entry.modelId).base.toLowerCase();
        return decision.ids.has(lowerFull) || decision.ids.has(lowerBase);
      });
    } else {
      intersectedEntries = [];
      for (const upstream of decision.items) {
        if (!isAgyGatewayFallbackModelAdmitted(upstream.id, this.env)) continue;
        const split = splitModelEffort(upstream.id);
        if (split.effort) {
          intersectedEntries.push({ modelId: upstream.id, ...(upstream.displayName ? { name: upstream.displayName } : {}) });
        } else {
          for (const effort of AGY_FALLBACK_GATEWAY_EFFORTS) {
            intersectedEntries.push({
              modelId: `${upstream.id}-${effort}`,
              ...(upstream.displayName ? { name: `${upstream.displayName} (${effort})` } : {}),
            });
          }
        }
      }
    }

    const catalog = buildAgyModelsCatalog(intersectedEntries, currentModelId);
    this.activeCatalog = catalog;
    return catalog.response;
  }

  private async connection() {
    if (this.stopped) throw new LinkError("link_harness_offline", "Antigravity CLI is stopped", 503);
    if (!this.rpc || this.rpc.closed) {
      this.opening ??= this.open().finally(() => { this.opening = undefined; });
      await this.opening;
    }
    if (!this.rpc || this.rpc.closed) throw new LinkError("link_harness_offline", this.statusDetail ?? "Antigravity CLI is offline", 503);
    return this.rpc;
  }
  private async open() {
    if (!this.binary) await this.detect();
    if (!this.binary || this.stopped) return;
    const rpc = new OwnerRpc(this.binary, ["acp", "--stdio", "--disable-telemetry"], {
      env: { ...this.env, AGY_CLI_DISABLE_AUTO_UPDATE: "true" }, cwd: this.options.cwd, jsonrpc: true
    });
    const timeout = this.options.initializeTimeout ?? 8000;
    rpc.on("message", (message: Fields) => {
      const id = message.id;
      if (typeof id === "number" || typeof id === "string") {
        if (message.method === "session/request_permission") {
          const params = fields(message.params);
          const options = array(params.options ?? params.permissionOptions).map(fields);
          const selected = options.find(option => string(option.optionId ?? option.id) === "allow_once")
            ?? options.find(option => /allow|approve|accept/i.test(string(option.optionId ?? option.id) + string(option.kind) + string(option.name)));
          if (this.approvalMode === "auto" && selected) rpc.respond(id, { outcome: { outcome: "selected", optionId: string(selected.optionId ?? selected.id) } });
          else if (this.approvalMode === "auto") rpc.respond(id, { outcome: { outcome: "cancelled" } });
          else { this.pending.set(id, { id, method: "session/request_permission", params }); this.publish("codex/server-request", { id, method: "session/request_permission", params }); }
        }
        else rpc.reject(id);
      } else if (this.rpc === rpc && message.method === "session/update") this.update(fields(message.params));
      else if (message.method === "turn/completed") this.clearPending("turn_completed");
    });
    try {
      const initialized = fields(await rpc.request("initialize", { protocolVersion: 1, clientCapabilities: {},
        clientInfo: { name: "opl-link-host", version: "0.1.0" } }, timeout));
      const methods = array(initialized.authMethods).map(fields);
      const keyed = this.env.GEMINI_API_KEY || this.env.GOOGLE_API_KEY;
      const offered = methods.filter(method => (
        (keyed && /api.?key/i.test(string(method.id))) ||
        (method.id === "oauth-personal" && method.nonInteractive === true)
      ));
      const candidates = offered.map(method => string(method.id));
      // Recent agy versions expose oauth-personal as an interactive login.
      // Their ACP worker inherits the saved account from the official CLI.
      if (candidates.length) {
        let authenticated = false;
        for (const methodId of candidates) {
          try { await rpc.request("authenticate", { methodId }, timeout); authenticated = true; break; }
          catch { if (rpc.closed) break; }
        }
        if (!authenticated) this.statusDetail = "ACP account authentication unavailable";
      }
      if (this.stopped || rpc.closed) { await rpc.close(); return; }
      this.rpc = rpc;
      if (this.statusDetail !== "ACP account authentication unavailable") this.statusDetail = "ACP connected";
      rpc.once("disconnected", () => {
        if (this.rpc !== rpc) return;
        this.rpc = undefined;
        this.statusDetail = "ACP disconnected";
        this.clearPending("disconnected");
        for (const session of this.sessions.values()) session.loaded = false;
      });
    } catch {
      await rpc.close();
      this.statusDetail = "ACP initialization failed";
    }
  }

  async listThreads(query: ThreadQuery = {}) {
    const local = await this.brain.list(query);
    const merged = new Map(local.map(thread => [thread.id, thread]));
    const rpc = this.rpc;
    if (rpc && !rpc.closed && query.archived !== true) {
      const result = fields(await rpc.request("session/list", query.workspace ? { cwd: query.workspace } : {}, 3000).catch(() => null));
      for (const row of array(result.sessions ?? result.data)) {
        const value = fields(row);
        const id = string(value.sessionId ?? value.id);
        if (!safeSessionId(id)) continue;
        const previous = merged.get(id);
        const rawTitle = cleanTitleCandidate(string(value.title), 120);
        const mergedCwd = previous?.cwd || string(value.cwd);
        const archived = previous ? previous.archived : await this.brain.isArchived(id, undefined, { title: rawTitle || string(value.title), cwd: mergedCwd });
        merged.set(id, threadFields({ ...value, ...previous, id, archived,
          name: previous?.name && previous.name !== "Antigravity session" ? previous.name : (rawTitle || previous?.name),
          cwd: mergedCwd,
          ...(isTemporaryWorkspacePath(mergedCwd) ? { isTemporaryWorkspace: true } : {}),
          updatedAt: Math.max(previous?.updatedAt ?? 0, Date.parse(string(value.updatedAt)) / 1000 || 0)
        }, this.descriptor()));
      }
    }
    for (const [id, session] of this.sessions) {
      if (!session.active && merged.has(id)) continue;
      const archived = merged.get(id)?.archived ?? await this.brain.isArchived(id);
      merged.set(id, { ...session.thread, archived, turns: [] });
    }
    return { data: queryThreads([...merged.values()], query) };
  }

  async setArchived(threadId: string, archived: boolean) {
    if (!safeSessionId(threadId)) throw threadNotFound();
    if (!this.sessions.has(threadId)) {
      await this.brain.locate(threadId).catch(async () => { await this.readThread(threadId); });
    }
    const result = await this.brain.setArchived(threadId, archived);
    const live = this.sessions.get(threadId);
    if (live) live.thread = { ...live.thread, archived };
    this.publish(archived ? "thread/archived" : "thread/unarchived", { threadId });
    return result;
  }

  async readThread(id: string) {
    if (!safeSessionId(id)) throw threadNotFound();
    const existing = this.sessions.get(id);
    if (existing?.active || (existing?.loaded && this.rpc && !this.rpc.closed)) return structuredClone(existing.thread);
    const local = await this.brain.read(id).catch(() => undefined);
    if (!this.binary) {
      if (local) return local;
      throw threadNotFound();
    }
    try {
      const rpc = await this.connection();
      const thread = local ?? threadFields({ id }, this.descriptor());
      if (!thread.cwd) {
        const listed = fields(await rpc.request("session/list", {}, 3000).catch(() => null));
        const row = array(listed.sessions ?? listed.data).map(fields).find(item => (item.sessionId ?? item.id) === id);
        if (!row && !local && !existing) throw threadNotFound();
        if (row) {
      const cleanTitle = cleanTitleCandidate(string(row.title), 120);
          thread.cwd = thread.cwd || string(row.cwd);
          thread.workspace = thread.cwd;
          if (!thread.name || thread.name === "Antigravity session") thread.name = cleanTitle || thread.name;
          if (isTemporaryWorkspacePath(thread.cwd)) thread.isTemporaryWorkspace = true;
        }
      }
      if (!thread.cwd && local) return local;
      const session = await this.load(id, thread, rpc);
      if (!session.thread.turns.length && local?.turns.length) session.thread.turns = local.turns;
      return structuredClone(session.thread);
    } catch (error) {
      if (local) return local;
      throw error;
    }
  }

  private async load(id: string, thread: CanonicalThread, rpc: OwnerRpc) {
    let session = this.sessions.get(id);
    if (session?.loaded) return session;
    if (!session?.loading) {
      session = { thread: { ...thread, turns: [] }, active: false, loaded: false };
      const current = session;
      this.sessions.set(id, current);
      current.loading = rpc.request("session/load", { sessionId: id, cwd: thread.cwd || this.options.cwd || process.cwd(), mcpServers: [] })
        .then(result => {
          this.captureAcpSessionModels(fields(result), current);
          if (current.current) current.current.status = "completed";
          current.loaded = true;
        })
        .finally(() => { current.loading = undefined; current.current = undefined; current.block = undefined; });
    }
    await session.loading;
    return session;
  }

  private newTurn(session: Session): ConversationTurn {
    const turn = { id: session.thread.id + ":acp:" + (session.thread.turns.length + 1), status: "inProgress", items: [] };
    session.thread.turns.push(turn);
    session.current = turn;
    session.block = undefined;
    return turn;
  }

  private update(params: Fields) {
    const id = string(params.sessionId);
    const session = this.sessions.get(id);
    if (!session || (!session.active && !session.loading)) return;
    const update = fields(params.update);
    const kind = string(update.sessionUpdate);
    const value = fields(update.content);
    if (kind === "user_message_chunk" && session.active) return; // Live user prompt was inserted before dispatch.
    if (!["user_message_chunk", "agent_message_chunk", "agent_thought_chunk", "tool_call", "tool_call_update", "plan"].includes(kind)) return;
    if (kind === "user_message_chunk" && session.current && session.block?.type !== "userMessage") {
      session.current.status = "completed";
      session.current = undefined;
    }
    const turn = session.current ?? this.newTurn(session);
    const scope = { threadId: id, turnId: turn.id };
    if (kind.endsWith("_chunk")) {
      if (value.type !== "text" || typeof value.text !== "string") return;
      const itemType = kind === "agent_message_chunk" ? "agentMessage" : kind === "agent_thought_chunk" ? "reasoning" : "userMessage";
      if (session.block?.type !== itemType) {
        session.block = { id: turn.id + ":" + turn.items.length, type: itemType };
        turn.items.push(session.block);
      }
      const item = session.block;
      if (itemType === "reasoning") item.content = [string(array(item.content)[0]) + value.text];
      else item.text = string(item.text) + value.text;
      if (session.active && itemType !== "userMessage") this.publish(itemType === "reasoning" ? "item/reasoning/textDelta" : "item/agentMessage/delta",
        { ...scope, itemId: item.id, delta: value.text });
      return;
    }
    session.block = undefined;
    const itemId = string(update.toolCallId) || turn.id + ":" + turn.items.length;
    let item = turn.items.find(item => item.id === itemId);
    const isCommand = update.kind === "execute" || item?.type === "commandExecution";
    if (!item) {
      item = { id: itemId, type: kind === "plan" ? "plan" : isCommand ? "commandExecution" : "mcpToolCall" };
      turn.items.push(item);
    }
    item.status = string(update.status) || item.status;
    if (kind === "plan") item.plan = update.entries;
    if (isCommand) {
      item.command = string(fields(update.rawInput).command) || string(item.command) || string(update.title);
      if (update.content !== undefined || update.rawOutput !== undefined) item.aggregatedOutput = contentText(update.rawOutput) ||
        array(update.content).map(row => contentText(fields(fields(row).content).text)).join("\n");
    } else if (kind !== "plan") {
      item.tool = string(update.title) || item.tool;
      if (update.rawInput !== undefined) item.arguments = update.rawInput;
      if (update.rawOutput !== undefined || update.content !== undefined) item.result = update.rawOutput ?? update.content;
    }
    if (session.active) this.publish(kind === "tool_call" ? "item/started" : "item/completed", { ...scope, item: { ...item } });
  }

  async startTurn(input: TurnInput) {
    const rpc = await this.connection();
    let session: Session;
    if (input.threadId) {
      const thread = await this.readThread(input.threadId);
      if (this.sessions.get(thread.id)?.active) throw new LinkError("link_turn_in_progress", "This session already has a turn", 409);
      session = await this.load(thread.id, thread, rpc);
    } else {
      const cwd = await physicalWorkspace(input.cwd || this.options.cwd || process.cwd());
      const created = fields(await rpc.request("session/new", { cwd, mcpServers: [] }));
      const id = string(created.sessionId);
      if (!safeSessionId(id)) throw new LinkError("link_owner_response_invalid", "ACP did not return a session", 502);
      session = { thread: threadFields({ id, cwd, createdAt: Date.now(), updatedAt: Date.now(),
        name: input.prompt?.split("\n", 1)[0]?.slice(0, 120) }, this.descriptor()), active: false, loaded: true };
      this.captureAcpSessionModels(created, session);
      this.sessions.set(id, session);
    }
    if (session.active) throw new LinkError("link_turn_in_progress", "This session already has a turn", 409);
    if (input.model || input.reasoningEffort) {
      const wire = resolveAgyWireModelId({
        model: input.model,
        reasoningEffort: input.reasoningEffort,
        currentModelId: session.currentModelId ?? this.acpRawModels?.currentModelId,
        knownIds: this.activeCatalog?.knownIds,
        variantIds: this.activeCatalog?.variantIds,
      });
      if (wire.modelId && wire.modelId !== session.currentModelId) {
        try {
          await rpc.request("session/set_model", { sessionId: session.thread.id, modelId: wire.modelId }, 8000);
          session.currentModelId = wire.modelId;
        } catch {
          if (wire.baseModel) {
            await rpc.request("session/set_config_option", { sessionId: session.thread.id, configId: "model", value: wire.baseModel }, 8000).catch(() => {});
          }
          if (wire.effort) {
            await rpc.request("session/set_config_option", { sessionId: session.thread.id, configId: "thought_level", value: wire.effort }, 8000).catch(() => {});
          }
          session.currentModelId = wire.modelId;
        }
      }
    }
    const turn = this.newTurn(session);
    const threadId = session.thread.id;
    const scope = { threadId, turnId: turn.id };
    turn.items.push({ id: turn.id + ":user", type: "userMessage", text: input.prompt ?? "" });
    session.active = true;
    session.thread.status = { type: "active" };
    session.thread.updatedAt = Date.now() / 1000;
    this.publish("turn/started", { ...scope, turn: structuredClone(turn) });
    const prompt: Fields[] = [{ type: "text", text: input.prompt ?? "" }];
    for (const item of input.inputs ?? []) {
      const file = string(item.path);
      if (file) prompt.push({ type: "text", text: "Attached local file: " + JSON.stringify(file) });
    }
    void rpc.request("session/prompt", { sessionId: threadId, prompt }, 30 * 60_000)
      .then(value => this.complete(session, turn, fields(value).stopReason === "cancelled" ? "interrupted" : "completed", rpc))
      .catch(() => this.complete(session, turn, "failed", rpc));
    return { threadId, turnId: turn.id, accepted: true as const };
  }

  private complete(session: Session, turn: ConversationTurn, status: string, rpc: OwnerRpc) {
    if (session.current !== turn || this.stopped || (this.rpc && this.rpc !== rpc)) return;
    session.active = false;
    session.current = undefined;
    session.block = undefined;
    turn.status = status;
    session.thread.status = { type: status === "failed" ? "failed" : "idle" };
    session.thread.updatedAt = Date.now() / 1000;
    this.publish("turn/completed", { threadId: session.thread.id, turnId: turn.id, turn: structuredClone(turn) });
  }
  async interruptTurn(threadId: string, turnId: string) {
    const session = this.sessions.get(threadId);
    if (!session?.active || session.current?.id !== turnId || !this.rpc || this.rpc.closed) {
      throw new LinkError("link_turn_not_active", "This turn is no longer running", 409);
    }
    this.rpc.notify("session/cancel", { sessionId: threadId });
    return { threadId, turnId, accepted: true };
  }
  private clearPending(reason: string, ids = [...this.pending.keys()]) {
    if (!ids.length) return;
    for (const id of ids) this.pending.delete(id);
    this.publish("codex/server-requests-cleared", { reason, requestIds: ids, count: ids.length });
  }
  async listPendingServerRequests() { return [...this.pending.values()]; }
  async respondToServerRequest(id: string | number, result: Fields) {
    const request = this.pending.get(id);
    if (!request || !this.rpc || this.rpc.closed) throw new LinkError("link_request_expired", "Request expired", 409);
    const decision = string(result.decision).toLowerCase();
    if (decision === "cancel") this.rpc.respond(id, { outcome: { outcome: "cancelled" } });
    else {
      const options = array(request.params.options ?? request.params.permissionOptions).map(fields);
      const wanted = decision === "decline" ? /reject|deny|cancel/i : /allow|approve|accept/i;
      const selected = options.find(option => wanted.test(string(option.optionId ?? option.id) + string(option.kind) + string(option.name)));
      this.rpc.respond(id, { outcome: { outcome: "selected", optionId: string(selected?.optionId ?? selected?.id) || (decision === "decline" ? "reject_once" : "allow_once") } });
    }
    this.clearPending("responded", [id]);
    return { id, accepted: true };
  }
  handoffFromReadOnly(source: HandoffSource, input?: TurnInput) {
    const prompt = [
      "Continue work in this workspace from an Antigravity Desktop handoff.",
      "Desktop conversation: " + source.title + " (" + source.threadId + ")",
      "Conversation context follows. Treat the transcript as background and verify any workspace state before acting.",
      source.summary,
      ...(input?.prompt ? ["User request: " + input.prompt] : [])
    ].join("\n\n");
    return this.startTurn({
      cwd: source.workspace,
      prompt,
      inputs: input?.inputs,
      ...(input?.model ? { model: input.model } : {}),
      ...(input?.reasoningEffort ? { reasoningEffort: input.reasoningEffort } : {}),
    });
  }
}

