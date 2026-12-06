import { createReadStream, watch, type FSWatcher } from "node:fs";
import { open, readdir, realpath, stat } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, isAbsolute, join, normalize } from "node:path";
import { fileURLToPath } from "node:url";
import { errorCode, privateDirectory, readPrivateJson, writePrivateJson } from "../runtime.js";
import { array, fields, string, threadNotFound } from "../types.js";
import type { CanonicalThread, ConversationTurn, Fields, HarnessDescriptor, ThreadQuery, TimelineItem } from "../types.js";
import { isInside } from "../workspace.js";
import { AdapterEvents, WORKSPACE_CAPABILITIES, queryThreads, threadFields, timestamp } from "./common.js";
import { lines, parseLine } from "./process.js";

const RECENT = 10 * 60_000;
const MAX_WATCHES = 32;
const MAX_TRANSCRIPT = 128 * 1024 * 1024;
const MAX_TURNS = 2000;
const SQLITE_SPECIFIER = "node:sqlite";
const running = /^(running|in_progress|inprogress|pending|streaming|started|executing)$/i;
const failed = /^(error|failed|aborted)$/i;
const BOILERPLATE_LINE = /^(?:#{1,6}\s*)?(?:user\s+prompt|user\s+request|会话上下文|context\s+summary|当前用户请求|current\s+user\s+request)\s*[:：]?$/i;
const LEADING_ROLE = /^(?:user|assistant|用户)\s*[:：]\s*/i;
const AGY_ARCHIVE_SCHEMA = "opl_link_antigravity_archive.v1";
const PROBE_TEXT_PATTERNS = [
  /ANTIGRAVITY_(?:FINAL_)?PROBE(?:_OK|_2)?/i,
  /\bHOOK_SMOKE_OK\b/i,
  /\bROUTE-OK\b/i,
  /\bAGY_(?:OK|NEON_OK|GEMINI_OK|CLAUDE_OK|ORCHESTRATOR_OK)\b/i,
  /\bOPL_GEMINI_OK\b/i,
  /\bFIRST_MODEL_STEP\b/i,
  /只回复\s*OK\s*两个字母/,
  /^只读联通自检/,
  /这是一次服务连通性测试/,
  /Isolated recovery (?:integration|acceptance) test/i,
  /This is an? (?:user-authorized )?isolated test/i,
  /你是\s*OPL Flow\s*的无状态逻辑项目总控轮次/,
  /Return ONLY (?:a )?JSON (?:object )?matching (?:the )?schema/i,
  /^\/plan\s+只输出\s+READY\b/i,
];
const PROBE_PATH_PATTERNS = [
  /\/antigravity-(?:probe|real-chain|chain-smoke|installed-recovery)-/i,
  /\/agy-route-check(?:\/|$|-)/i,
  /\/dist\/live-acceptance-/i,
  /\/dist\/release-local\/smoke-work(?:\/|$)/i,
];
export const safeSessionId = (id: string) => /^[A-Za-z0-9_][A-Za-z0-9_.-]{0,199}$/.test(id);
export function isAutomatedProbeThread(rawText: string, title = "", cwd = ""): boolean {
  const normalizedPath = cwd ? normalize(cwd).replace(/\\/g, "/").toLowerCase() : "";
  if (normalizedPath && PROBE_PATH_PATTERNS.some(pattern => pattern.test(normalizedPath))) return true;
  const combined = `${rawText}\n${title}`.trim();
  if (!combined) return false;
  if (PROBE_TEXT_PATTERNS.some(pattern => pattern.test(combined))) return true;
  const cleaned = sanitizeAntigravityText(combined);
  if (cleaned && PROBE_TEXT_PATTERNS.some(pattern => pattern.test(cleaned))) return true;
  if (normalizedPath && /^\/(?:private\/)?var\/folders\//.test(normalizedPath)
    && /^(?:\/plan\s+)?(?:reply with exactly|return only|use the read tool)\b/i.test(cleaned || combined)) {
    return true;
  }
  return false;
}
export function contentText(value: unknown): string {
  if (typeof value === "string") return value;
  return array(value).map(block => string(fields(block).text)).filter(Boolean).join("\n");
}

export function sanitizeAntigravityText(raw: string): string {
  if (!raw) return "";
  let text = raw.replace(/\r\n?/g, "\n");
  const requestMatch = /<USER_REQUEST>\s*([\s\S]*?)\s*<\/USER_REQUEST>/i.exec(text);
  if (requestMatch) {
    text = requestMatch[1];
  } else {
    text = text
      .replace(/<\/?(?:USER_REQUEST|ADDITIONAL_METADATA|USER_SETTINGS_CHANGE|CONTEXT_SUMMARY|SYSTEM_MESSAGE|system-reminder|available_skills|skill_content)[^>]*>/gi, "");
  }
  for (const tag of ["system-reminder", "available_skills", "skill_content", "ADDITIONAL_METADATA", "USER_SETTINGS_CHANGE", "CONTEXT_SUMMARY", "SYSTEM_MESSAGE"]) {
    text = text
      .replace(new RegExp(`<${tag}\\b[^>]*>[\\s\\S]*?<\\/${tag}>`, "gi"), "")
      .replace(new RegExp(`<${tag}\\b[^>]*>[\\s\\S]*$`, "gi"), "");
  }
  text = text
    .replace(/^.*The current local time is:.*$/gim, "")
    .replace(/^.*The user changed setting\b.*$/gim, "")
    .replace(/^.*Time sampled while preparing turn\b.*$/gim, "")
    .replace(/^.*Browser time zone for this request:.*$/gim, "")
    .replace(/^.*Elapsed since the preceding model-visible message:.*$/gim, "")
    .replace(/^(?:(?:user|用户)\s*[:：]\s*)?\[model changed:[^\]]*\]\s*$/gim, "")
    .replace(/^(?:以下是先前会话记录.*|The following information describes your current session:.*|Current working directory:.*|Current DSH .*|Current DeepSeek Harness .*|Approval prompts are disabled.*|You are the root agent.*|To message other agents.*|Use list_agents.*|Instructions from:.*|A skill is a reusable set of.*)$/gim, "");

  const kept: string[] = [];
  let skippingBoilerplate = true;
  for (const rawLine of text.split("\n")) {
    let line = rawLine.trimEnd();
    if (skippingBoilerplate) {
      const trimmed = line.trim();
      if (!trimmed || BOILERPLATE_LINE.test(trimmed)) continue;
      if (LEADING_ROLE.test(trimmed)) {
        line = trimmed.replace(LEADING_ROLE, "").trimStart();
        if (!line || BOILERPLATE_LINE.test(line)) continue;
      }
      skippingBoilerplate = false;
    }
    kept.push(line);
  }
  return kept.join("\n").trim();
}

function firstSnippet(text: string, maxLen: number): string {
  for (const rawLine of text.split("\n")) {
    const cleaned = rawLine.replace(/^#+\s*/, "").replace(/\s+/g, " ").trim();
    if (!cleaned || BOILERPLATE_LINE.test(cleaned) || /^["'“”‘’.,:;!?-]+$/.test(cleaned)) continue;
    return cleaned.slice(0, maxLen).trim();
  }
  return "";
}

export function cleanTitleCandidate(raw: string | undefined, maxLen = 120): string {
  if (!raw) return "";
  const currentReq = /(?:^|\n)(?:当前用户请求|Current user request)\s*[:：]\s*\n([\s\S]+?)(?:<\/USER_REQUEST>|$)/i.exec(raw);
  const preferred = currentReq ? sanitizeAntigravityText(currentReq[1]) : "";
  if (preferred) {
    const snippet = firstSnippet(preferred, maxLen);
    if (snippet && !/^(?:继续|ok|yes|好|收到)$/i.test(snippet)) return snippet;
  }
  const sanitized = sanitizeAntigravityText(raw);
  return firstSnippet(sanitized || raw, maxLen);
}

export function isTemporaryWorkspacePath(cwd: string): boolean {
  if (!cwd) return false;
  const lower = normalize(cwd).replace(/\\/g, "/").toLowerCase();
  return lower === "/tmp" || lower.startsWith("/tmp/") || lower === "/private/tmp" || lower.startsWith("/private/tmp/")
    || lower === "/var/folders" || lower.startsWith("/var/folders/")
    || lower === "/private/var/folders" || lower.startsWith("/private/var/folders/")
    || lower.includes("/.opl-scratch")
    || lower.includes("/antigravity-probe-")
    || lower.includes("/antigravity-real-chain-")
    || lower.includes("/antigravity-chain-smoke-")
    || lower.includes("/antigravity-installed-recovery-")
    || lower.includes("/agy-route-check")
    || /^\/(?:users|home)\/[^/]+\/documents\/codex(?:\/|$)/.test(lower);
}

function parseWorkspaceUris(raw: unknown): string {
  if (typeof raw !== "string" || !raw.trim()) return "";
  const parseUri = (candidate: string): string => {
    const trimmed = candidate.trim();
    if (trimmed.startsWith("file://")) {
      try {
        const fsPath = fileURLToPath(trimmed);
        return isAbsolute(fsPath) ? normalize(fsPath) : "";
      } catch { return ""; }
    }
    return isAbsolute(trimmed) ? normalize(trimmed) : "";
  };
  if (raw.trim().startsWith("[")) {
    try {
      const list = JSON.parse(raw);
      if (Array.isArray(list)) {
        for (const item of list) {
          if (typeof item === "string") {
            const parsed = parseUri(item);
            if (parsed) return parsed;
          }
        }
      }
    } catch { /* fallback below */ }
  }
  return parseUri(raw);
}

interface SummaryRecord {
  title: string;
  preview: string;
  workspace: string;
  isChild: boolean;
  archived: boolean;
}

interface AnnotationRecord {
  title: string;
  archived?: boolean;
  stamp: string;
}

interface SummaryIndex {
  stamp: string;
  rows: Map<string, SummaryRecord>;
}

interface SqliteDbLike {
  exec(sql: string): void;
  prepare(sql: string): { all(): Fields[] };
  close(): void;
}
type DatabaseSyncCtor = new (path: string, options?: { readOnly?: boolean }) => SqliteDbLike;

function activity(step: Fields) {
  if (step.type === "ERROR_MESSAGE" || failed.test(string(step.status))) return "failed";
  if (running.test(string(step.status))) return "inProgress";
  return step.type === "USER_INPUT" ? "inProgress" : "completed";
}

function toolItem(call: Fields, id: string): TimelineItem {
  const fn = fields(call.function);
  const name = string(call.name) || string(fn.name) || string(call.tool) || "Tool";
  const args = call.arguments ?? fn.arguments ?? call.input;
  let command = string(fields(args).command);
  if (typeof args === "string") command ||= string(fields(parseLine(args)).command);
  return command ? { id, type: "commandExecution", command, aggregatedOutput: contentText(call.output ?? call.result) }
    : { id, type: "mcpToolCall", tool: name, arguments: args, result: call.result ?? call.output };
}

/** Read owner artifacts without opening the desktop database or modifying its history. */
export class AntigravityBrain {
  private readonly cache = new Map<string, { stamp: string; thread: CanonicalThread }>();
  private summaryCache?: SummaryIndex;
  private readonly archivedOverrides = new Map<string, boolean>();
  private archiveLoaded = false;
  private archiveVersion = 0;
  private archiveWrite = Promise.resolve();
  constructor(
    readonly home: string,
    private readonly descriptor: () => HarnessDescriptor,
    private readonly archivePath?: string,
    private readonly options: { defaultArchiveProbes?: boolean } = {},
  ) {}
  get root() { return join(this.home, "brain"); }
  async exists() { return (await stat(this.root).catch(() => undefined))?.isDirectory() === true; }
  private async loadArchiveOverrides() {
    if (this.archiveLoaded) return;
    this.archiveLoaded = true;
    if (!this.archivePath) return;
    const raw = await readPrivateJson(this.archivePath, 256 * 1024).catch(error => {
      if (errorCode(error) === "ENOENT") return undefined;
      return undefined;
    });
    const overrides = fields(fields(raw).overrides);
    for (const [id, flag] of Object.entries(overrides)) {
      if (safeSessionId(id) && typeof flag === "boolean") this.archivedOverrides.set(id, flag);
    }
  }
  private async persistArchiveOverrides() {
    if (!this.archivePath) return;
    await privateDirectory(dirname(this.archivePath));
    const sorted = Object.fromEntries([...this.archivedOverrides.entries()].sort(([a], [b]) => a.localeCompare(b)));
    await writePrivateJson(this.archivePath, { schema: AGY_ARCHIVE_SCHEMA, overrides: sorted });
  }
  private effectiveArchived(id: string, annotationArchived: boolean | undefined, summaryArchived: boolean, probeDefaultArchived = false): boolean {
    const override = this.archivedOverrides.get(id);
    if (override !== undefined) return override;
    if (annotationArchived !== undefined) return annotationArchived;
    if (summaryArchived) return true;
    return Boolean(this.options.defaultArchiveProbes && probeDefaultArchived);
  }
  async setArchived(id: string, archived: boolean) {
    if (!safeSessionId(id)) throw threadNotFound();
    await this.loadArchiveOverrides();
    this.archivedOverrides.set(id, archived);
    this.archiveVersion++;
    this.archiveWrite = this.archiveWrite.catch(() => {}).then(() => this.persistArchiveOverrides());
    await this.archiveWrite;
    return { threadId: id, archived };
  }
  private async loadSummaryIndex(): Promise<SummaryIndex> {
    const dbPath = join(this.home, "conversation_summaries.db");
    const dbStat = await stat(dbPath).catch(() => undefined);
    if (!dbStat?.isFile()) return { stamp: "none", rows: new Map() };
    const walStat = await stat(dbPath + "-wal").catch(() => undefined);
    const stamp = [dbStat.ino, dbStat.mtimeMs, dbStat.size, walStat?.mtimeMs ?? 0, walStat?.size ?? 0].join(":");
    if (this.summaryCache && this.summaryCache.stamp === stamp) {
      return this.summaryCache;
    }
    const rows = new Map<string, SummaryRecord>();
    let db: SqliteDbLike | undefined;
    try {
      const mod = await import(SQLITE_SPECIFIER) as { DatabaseSync?: DatabaseSyncCtor };
      if (!mod.DatabaseSync) throw new Error("DatabaseSync unavailable");
      db = new mod.DatabaseSync(dbPath, { readOnly: true });
      db.exec("PRAGMA busy_timeout = 200;");
      const ftsArchived = new Set<string>();
      try {
        const archivedRows = db.prepare(
          "SELECT conversation_id FROM conversations_fts WHERE archived = 1 GROUP BY conversation_id"
        ).all();
        for (const row of archivedRows) {
          const id = string(row.conversation_id);
          if (safeSessionId(id)) ftsArchived.add(id);
        }
      } catch {
        // Ignore when SQLite index lacks conversations_fts.
      }
      const parentChildIds = new Set<string>();
      try {
        const cols = db.prepare("PRAGMA table_info(conversation_parents)").all().map(col => string(col.name));
        const childCol = cols.includes("conversation_id")
          ? "conversation_id"
          : cols.includes("child_conversation_id")
            ? "child_conversation_id"
            : "";
        if (childCol) {
          const parentRows = db.prepare(`SELECT ${childCol} AS cid FROM conversation_parents`).all();
          for (const row of parentRows) {
            const cid = string(row.cid);
            if (safeSessionId(cid)) parentChildIds.add(cid);
          }
        }
      } catch {
        // Ignore when SQLite index lacks conversation_parents.
      }
      const list = db.prepare(
        "SELECT conversation_id, title, preview, workspace_uris, parent_conversation_id, nesting_depth FROM conversation_summaries"
      ).all();
      for (const row of list) {
        const id = string(row.conversation_id);
        if (!safeSessionId(id)) continue;
        rows.set(id, {
          title: cleanTitleCandidate(string(row.title), 120),
          preview: cleanTitleCandidate(string(row.preview), 180),
          workspace: parseWorkspaceUris(row.workspace_uris),
          isChild: Boolean(string(row.parent_conversation_id).trim()) || Number(row.nesting_depth) > 0 || parentChildIds.has(id),
          archived: ftsArchived.has(id),
        });
      }
      for (const id of parentChildIds) {
        if (!rows.has(id)) {
          rows.set(id, { title: "", preview: "", workspace: "", isChild: true, archived: false });
        }
      }
      for (const id of ftsArchived) {
        if (!rows.has(id)) {
          rows.set(id, { title: "", preview: "", workspace: "", isChild: false, archived: true });
        }
      }
    } catch {
      // Fallback gracefully when node:sqlite is unavailable or DB is transiently busy.
    } finally {
      try { db?.close(); } catch { /* ignore */ }
    }
    const index = { stamp, rows };
    this.summaryCache = index;
    return index;
  }
  private async readAnnotation(id: string): Promise<AnnotationRecord> {
    if (!safeSessionId(id)) return { title: "", stamp: "0" };
    const annRoot = await realpath(join(this.home, "annotations")).catch(() => "");
    if (!annRoot) return { title: "", stamp: "0" };
    const annFile = await realpath(join(annRoot, id + ".pbtxt")).catch(() => "");
    if (!annFile || !isInside(annRoot, annFile)) return { title: "", stamp: "0" };
    const info = await stat(annFile).catch(() => undefined);
    if (!info?.isFile()) return { title: "", stamp: "0" };
    let fh;
    try {
      fh = await open(annFile, "r");
      const buf = Buffer.alloc(Math.min(info.size, 4096));
      const { bytesRead } = await fh.read(buf, 0, buf.length, 0);
      const raw = buf.toString("utf8", 0, bytesRead);
      const metadata = raw.replace(/"(?:[^"\\]|\\.)*(?:"|$)/g, '""');
      const archMatch = /(?:^|\s)archived\s*:\s*(true|false)\b/i.exec(metadata);
      const archived = archMatch ? archMatch[1].toLowerCase() === "true" : undefined;
      const m = /(?:^|\s)title\s*:\s*"((?:[^"\\]|\\.)*)"/.exec(raw);
      if (!m) return { title: "", ...(archived !== undefined ? { archived } : {}), stamp: String(info.mtimeMs) };
      const unescaped = m[1].replace(/\\(["\\ntr])/g, (_, ch: string) => (
        ch === "n" ? "\n" : ch === "t" ? "\t" : ch === "r" ? " " : ch
      ));
      return {
        title: cleanTitleCandidate(unescaped, 120),
        ...(archived !== undefined ? { archived } : {}),
        stamp: String(info.mtimeMs),
      };
    } catch {
      return { title: "", stamp: "0" };
    } finally {
      await fh?.close().catch(() => {});
    }
  }
  async isArchived(id: string, preloadedSummaries?: SummaryIndex, hint?: { title?: string; cwd?: string }): Promise<boolean> {
    await this.loadArchiveOverrides();
    const summaries = preloadedSummaries ?? await this.loadSummaryIndex();
    const summary = summaries.rows.get(id);
    const annotation = await this.readAnnotation(id);
    const probeDefault = Boolean(this.options.defaultArchiveProbes)
      && isAutomatedProbeThread(hint?.title || summary?.preview || "", annotation.title || summary?.title || hint?.title || "", hint?.cwd || summary?.workspace || "");
    return this.effectiveArchived(id, annotation.archived, summary?.archived === true, probeDefault);
  }
  async locate(id: string) {
    if (!safeSessionId(id)) throw threadNotFound();
    const root = await realpath(this.root).catch(() => "");
    if (!root) throw threadNotFound();
    const session = await realpath(join(root, id)).catch(() => "");
    if (!session || session === root || !isInside(root, session)) throw threadNotFound();
    for (const candidate of [join(session, ".system_generated", "logs", "transcript.jsonl"), join(session, "transcript.jsonl")]) {
      const file = await realpath(candidate).catch(() => "");
      if (!file || !isInside(session, file)) continue;
      const info = await stat(file).catch(() => undefined);
      if (info?.isFile()) return { file, info, session };
    }
    throw threadNotFound();
  }
  async entries() {
    const entries = await readdir(this.root, { withFileTypes: true }).catch(() => []);
    const result: { id: string; updated: number }[] = [];
    for (const entry of entries) {
      if (!entry.isDirectory() || !safeSessionId(entry.name)) continue;
      const found = await this.locate(entry.name).catch(() => undefined);
      if (found) result.push({ id: entry.name, updated: found.info.mtimeMs });
    }
    return result.sort((a, b) => b.updated - a.updated);
  }
  async list(query: ThreadQuery = {}) {
    await this.loadArchiveOverrides();
    const rows: CanonicalThread[] = [];
    const summaries = await this.loadSummaryIndex();
    for (const { id } of await this.entries()) {
      const summary = summaries.rows.get(id);
      if (summary?.isChild) continue;
      const annotation = await this.readAnnotation(id);
      const summaryArchived = summary?.archived === true;
      const hasExplicitArchived = this.archivedOverrides.has(id) || annotation.archived !== undefined || summaryArchived;
      if (!this.options.defaultArchiveProbes || hasExplicitArchived) {
        const archived = this.effectiveArchived(id, annotation.archived, summaryArchived);
        if (query.archived !== undefined && archived !== query.archived) continue;
      }
      const thread = await this.read(id, false, summaries, annotation).catch(() => undefined);
      if (!thread) continue;
      if (query.archived !== undefined && thread.archived !== query.archived) continue;
      rows.push(thread);
      if (queryThreads(rows, query).length >= (query.limit ?? 100)) break;
    }
    return queryThreads(rows, query);
  }
  async read(id: string, includeTurns = true, preloadedSummaries?: SummaryIndex, preloadedAnnotation?: AnnotationRecord): Promise<CanonicalThread> {
    await this.loadArchiveOverrides();
    const { file, info, session } = await this.locate(id);
    const summaries = preloadedSummaries ?? await this.loadSummaryIndex();
    const summary = summaries.rows.get(id);
    const annotation = preloadedAnnotation ?? await this.readAnnotation(id);
    const old = Date.now() - info.mtimeMs > RECENT;
    const stamp = [info.ino, info.mtimeMs, info.size, old, summaries.stamp, annotation.stamp, this.archiveVersion, this.options.defaultArchiveProbes ? "1" : "0"].join(":");
    const previous = this.cache.get(id);
    if (!includeTurns && previous?.stamp === stamp) return { ...previous.thread, readOnly: this.descriptor().mode === "readonly" };
    const turns: ConversationTurn[] = [];
    let current: ConversationTurn | undefined;
    let firstRawUserInput = "", userSnippet = "", assistantSnippet = "", workspace = "";
    let createdAt = 0, updatedAt = 0, index = 0, state = "completed";
    const stream = createReadStream(file, { end: Math.min(info.size, MAX_TRANSCRIPT) - Number(info.size > 0) });
    for await (const line of lines(stream)) {
      const step = parseLine(line);
      if (!step || !["USER_INPUT", "PLANNER_RESPONSE", "ERROR_MESSAGE", "CHECKPOINT"].includes(string(step.type))) continue;
      index++;
      const stepId = String(step.step_index ?? step.id ?? index);
      const rawText = contentText(step.content ?? step.text ?? step.message);
      if (step.type === "USER_INPUT" && !firstRawUserInput) firstRawUserInput = rawText;
      const cleanText = step.type === "USER_INPUT" ? sanitizeAntigravityText(rawText) : rawText;
      const displayText = step.type === "USER_INPUT" ? (cleanText || rawText) : rawText;
      const time = timestamp(step.created_at ?? step.createdAt);
      if (time) { createdAt ||= time; updatedAt = Math.max(time, updatedAt); }
      const cwd = string(step.workspace ?? step.cwd ?? step.workspace_path ?? fields(step.metadata).workspace);
      if (isAbsolute(cwd)) workspace ||= cwd;
      if (step.type === "CHECKPOINT") continue;
      state = activity(step);
      if (step.type === "USER_INPUT" && !userSnippet) userSnippet = firstSnippet(cleanText, 160);
      if (step.type === "PLANNER_RESPONSE" && !assistantSnippet) assistantSnippet = firstSnippet(cleanText, 160);
      if (!includeTurns) continue;
      if (step.type === "USER_INPUT" || !current) {
        if (current?.status === "inProgress") current.status = "completed";
        current = { id: id + ":" + stepId, status: "inProgress", items: [] };
        turns.push(current);
        if (turns.length > MAX_TURNS) turns.shift();
      }
      const thinking = contentText(step.thinking);
      if (thinking) current.items.push({ id: stepId + ":reasoning", type: "reasoning", content: [thinking] });
      if (displayText) current.items.push({ id: stepId + ":message", type: step.type === "USER_INPUT" ? "userMessage" : "agentMessage", text: displayText });
      for (const [offset, raw] of array(step.tool_calls).entries()) {
        current.items.push(toolItem(fields(raw), stepId + ":tool:" + offset));
      }
      current.status = state;
    }
    let taskTitle = "";
    if (!annotation.title && !summary?.title && !userSnippet) {
      const artifact = await realpath(join(session, "task.md")).catch(() => "");
      const artifactInfo = artifact && isInside(session, artifact) ? await stat(artifact).catch(() => undefined) : undefined;
      if (artifactInfo?.isFile()) {
        for await (const line of lines(createReadStream(artifact, { end: 4095 }), 4096)) {
          if (line.trim()) { taskTitle = cleanTitleCandidate(line, 120); break; }
        }
      }
    }
    if (old && state === "inProgress") {
      state = "interrupted";
      if (current) current.status = state;
    }
    const resolvedTitle = annotation.title || summary?.title || userSnippet.slice(0, 120) || summary?.preview.slice(0, 120) || taskTitle || "Antigravity session";
    const resolvedPreview = [userSnippet, summary?.preview, assistantSnippet].find(c => Boolean(c) && c !== resolvedTitle) ?? "";
    const resolvedCwd = workspace || summary?.workspace || "";
    const probeDefault = Boolean(this.options.defaultArchiveProbes)
      && isAutomatedProbeThread(firstRawUserInput || summary?.preview || "", resolvedTitle, resolvedCwd);
    const archived = this.effectiveArchived(id, annotation.archived, summary?.archived === true, probeDefault);
    const thread = threadFields({
      id,
      name: resolvedTitle,
      preview: resolvedPreview,
      cwd: resolvedCwd,
      archived,
      ...(isTemporaryWorkspacePath(resolvedCwd) ? { isTemporaryWorkspace: true } : {}),
      createdAt: createdAt || info.birthtimeMs / 1000,
      updatedAt: Math.max(updatedAt, info.mtimeMs / 1000),
      status: { type: state === "inProgress" ? "active" : state === "failed" ? "failed" : "idle" },
      turns,
      ...(info.size > MAX_TRANSCRIPT ? { transcriptTruncated: true } : {})
    }, this.descriptor());
    if (this.cache.size >= 512) this.cache.delete(this.cache.keys().next().value!);
    this.cache.set(id, { stamp, thread: { ...thread, turns: [] } });
    return thread;
  }
}

export class AntigravityDesktopAdapter extends AdapterEvents {
  readonly home: string;
  private online = false;
  private timer?: NodeJS.Timeout;
  private stopped = false;
  private readonly watched = new Map<string, { watcher?: FSWatcher; poll?: NodeJS.Timeout; lastSize?: number; lastMtimeMs?: number; thread?: CanonicalThread; timer?: NodeJS.Timeout; pinned: boolean; file: string; busy?: boolean }>();
  private readonly brain: AntigravityBrain;

  constructor(options: { env?: NodeJS.ProcessEnv; home?: string; dataDir?: string } = {}) {
    super();
    this.home = options.home ?? (options.env ?? process.env).ANTIGRAVITY_HOME ?? join(homedir(), ".gemini", "antigravity");
    this.brain = new AntigravityBrain(
      this.home,
      this.descriptor,
      options.dataDir ? join(options.dataDir, "antigravity-desktop-archive.json") : undefined,
    );
  }
  async detect() { return { home: this.home, brain: this.brain.root, found: await this.brain.exists() }; }
  descriptor = (): HarnessDescriptor => ({ id: "antigravity-desktop", kind: "antigravity", name: "Antigravity",
    mode: "readonly", online: this.online, statusDetail: this.online ? "Desktop transcript reader" : "Antigravity desktop brain not found",
    capabilities: ["listThreads", "readThread", "setArchived", ...WORKSPACE_CAPABILITIES] });

  async start() {
    this.stopped = false;
    await this.refreshWatches();
    this.timer ??= setInterval(() => { void this.refreshWatches().catch(() => {}); }, 15_000);
    this.timer.unref();
  }
  async stop() {
    this.stopped = true;
    clearInterval(this.timer);
    this.timer = undefined;
    for (const id of this.watched.keys()) this.unwatch(id);
    this.online = false;
  }
  async listThreads(query?: ThreadQuery) { return { data: await this.brain.list(query) }; }
  async readThread(id: string) {
    const thread = await this.brain.read(id);
    await this.observe(id, true, thread);
    return thread;
  }
  async setArchived(threadId: string, archived: boolean) {
    await this.brain.locate(threadId);
    const result = await this.brain.setArchived(threadId, archived);
    const entry = this.watched.get(threadId);
    if (entry?.thread) entry.thread = { ...entry.thread, archived };
    this.publish(archived ? "thread/archived" : "thread/unarchived", { threadId });
    return result;
  }

  private unwatch(id: string) {
    const current = this.watched.get(id);
    if (!current) return;
    this.watched.delete(id);
    clearTimeout(current.timer);
    clearInterval(current.poll);
    current.watcher?.close();
  }
  private async refreshWatches() {
    const online = await this.brain.exists();
    if (this.stopped) return;
    this.online = online;
    if (!online) return;
    const ids = (await this.brain.entries()).filter(entry => Date.now() - entry.updated <= RECENT).slice(0, MAX_WATCHES).map(entry => entry.id);
    for (const [id, value] of this.watched) if (!value.pinned && !ids.includes(id)) this.unwatch(id);
    for (const id of ids) await this.observe(id, false);
  }
  private async observe(id: string, pinned: boolean, thread?: CanonicalThread) {
    const existing = this.watched.get(id);
    if (existing) { existing.pinned ||= pinned; existing.thread ??= thread; return; }
    if (this.watched.size >= MAX_WATCHES && !pinned) return;
    const located = await this.brain.locate(id).catch(() => undefined);
    if (!located || this.stopped || this.watched.has(id)) return;
    if (this.watched.size >= MAX_WATCHES) this.unwatch(this.watched.keys().next().value!);
    let watcher: FSWatcher | undefined;
    try {
      watcher = watch(dirname(located.file), { persistent: false }, () => this.schedule(id));
    } catch { /* Stat fallback below handles restricted filesystems. */ }
    const value: { watcher?: FSWatcher; poll?: NodeJS.Timeout; lastSize?: number; lastMtimeMs?: number; thread?: CanonicalThread; timer?: NodeJS.Timeout; pinned: boolean; file: string; busy?: boolean } = {
      watcher,
      lastSize: located.info.size,
      lastMtimeMs: located.info.mtimeMs,
      thread,
      pinned,
      file: located.file,
    };
    const poll = setInterval(() => {
      void stat(value.file).then(info => {
        if (info.size !== value.lastSize || info.mtimeMs !== value.lastMtimeMs) {
          value.lastSize = info.size;
          value.lastMtimeMs = info.mtimeMs;
          this.schedule(id);
        }
      }).catch(() => {});
    }, 400);
    poll.unref();
    value.poll = poll;
    this.watched.set(id, value);
    watcher?.once("error", () => { watcher?.close(); value.watcher = undefined; });
    if (!thread) void this.brain.read(id).then(initial => {
      const current = this.watched.get(id);
      if (current === value) current.thread ??= initial;
    }).catch(() => {});
  }
  private schedule(id: string) {
    const current = this.watched.get(id);
    if (!current) return;
    clearTimeout(current.timer);
    current.timer = setTimeout(() => {
      if (current.busy) { this.schedule(id); return; }
      current.busy = true;
      void this.update(id).catch(() => {}).finally(() => { current.busy = false; });
    }, 100);
    current.timer.unref();
  }
  private async update(id: string) {
    const current = this.watched.get(id);
    if (!current) return;
    const next = await this.brain.read(id);
    if (this.watched.get(id) !== current || this.stopped) return;
    const previous = current.thread;
    current.thread = next;
    const turn = next.turns.at(-1);
    if (!turn) return;
    const old = previous?.turns.find(value => value.id === turn.id);
    const params = { threadId: id, turnId: turn.id };
    if (!old) this.publish("turn/started", { ...params, turn: { ...turn, status: "inProgress", items: [] } });
    for (const item of turn.items) {
      const before = old?.items.find(value => value.id === item.id);
      if (item.type !== "agentMessage" || item.text === before?.text || typeof item.text !== "string") continue;
      const prior = string(before?.text);
      if (item.text.startsWith(prior)) this.publish("item/agentMessage/delta", { ...params, itemId: item.id, delta: item.text.slice(prior.length) });
      else this.publish("item/completed", { ...params, item });
    }
    if (turn.status !== "inProgress" && (old?.status !== turn.status || JSON.stringify(old.items) !== JSON.stringify(turn.items))) {
      this.publish("turn/completed", { ...params, turn });
    }
  }
}

