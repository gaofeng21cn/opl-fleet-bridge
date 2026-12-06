import { spawn } from 'node:child_process';
import type { ChildProcessByStdio } from 'node:child_process';
import type { Readable, Writable } from 'node:stream';

const THREAD_URI_PREFIX = 'codex://threads/';

export type CodexSandboxMode = 'read-only' | 'workspace-write' | 'danger-full-access' | string;

export interface CodexAppServerClientOptions {
  binary: string;
  args?: string[];
  cwd: string;
  env?: NodeJS.ProcessEnv;
  requestTimeoutMs?: number;
  idleTimeoutMs?: number;
}

export interface CodexClientStats {
  running: boolean;
  pid: number | null;
  active_turns: number;
  spawn_count: number;
}

export interface CodexThreadSummary {
  thread_id: string | null;
  thread_uri: string | null;
  name: string | null;
  preview: string;
  cwd: string | null;
  status: string;
  active_flags: string[];
  model: string | null;
  reasoning_effort: string | null;
  source: string | null;
  ephemeral: boolean;
  git_branch: string | null;
  forked_from_id: string | null;
  parent_thread_id: string | null;
  created_at: string | null;
  updated_at: string | null;
  loaded?: boolean;
}

export interface CodexTurnSummary {
  turn_id: string | null;
  status: string | null;
  started_at: string | null;
  completed_at: string | null;
  duration_ms: number | null;
  error: string | null;
  items: Record<string, unknown>[];
}

export interface RunTurnOptions {
  workdir: string;
  prompt: string;
  threadId?: string | null;
  model?: string;
  reasoningEffort?: string;
  sandbox?: CodexSandboxMode;
  onLog?: (chunk: string) => void;
  onThreadBound?: (bound: {
    threadId: string;
    threadUri: string | null;
    turnId?: string | null;
  }) => void;
}

export interface RunTurnCompletion {
  threadId: string;
  threadUri: string | null;
  turnId: string | null;
  status: string;
  finalMessage: string;
}

export interface RunTurnHandle {
  threadId: string;
  threadUri: string | null;
  turnId: string | null;
  completion: Promise<RunTurnCompletion>;
  interrupt: () => Promise<void>;
}

export interface ListThreadsOptions {
  cwd?: string;
  limit?: number;
  cursor?: string;
  archived?: boolean;
  searchTerm?: string;
  sortKey?: string;
  sortDirection?: string;
  sourceKinds?: string[];
  includeLoaded?: boolean;
}

export interface ReadThreadOptions {
  includeTurns?: boolean;
  maxTurns?: number;
  maxCharsPerItem?: number;
}

export interface SteerThreadOptions {
  prompt?: string;
  expectedTurnId?: string | null;
}

export interface InterruptThreadOptions {
  turnId?: string | null;
}

export interface ManageThreadOptions {
  name?: string;
  cwd?: string;
  model?: string;
  sandbox?: string;
  lastTurnId?: string;
  beforeTurnId?: string;
}

interface PendingRpc {
  method: string;
  resolve: (value: Record<string, unknown>) => void;
  reject: (err: Error) => void;
  timer: ReturnType<typeof setTimeout>;
}

interface ServerEventMessage {
  id?: string | number;
  method?: string;
  params?: Record<string, unknown>;
  result?: Record<string, unknown>;
  error?: { code?: number; message?: string };
}

type EventListener = (msg: ServerEventMessage) => void;
type AppServerProcess = ChildProcessByStdio<Writable, Readable, Readable>;

export function normalizeThreadId(input: unknown): string | null {
  if (!input || typeof input !== 'string') return null;
  const trimmed = input.trim();
  if (!trimmed) return null;
  if (trimmed.startsWith(THREAD_URI_PREFIX)) {
    const rest = trimmed.slice(THREAD_URI_PREFIX.length).trim();
    return rest || null;
  }
  return trimmed;
}

export function formatThreadUri(threadId: unknown): string | null {
  const normalized = normalizeThreadId(threadId);
  return normalized ? `${THREAD_URI_PREFIX}${normalized}` : null;
}

function mapApprovalPolicy(sandbox: CodexSandboxMode | undefined): string {
  if (sandbox === 'danger-full-access') return 'never';
  return 'on-request';
}

function mapSandboxPolicy(
  sandbox: CodexSandboxMode | undefined,
  cwd: string,
): Record<string, unknown> {
  if (sandbox === 'read-only') {
    return { type: 'readOnly' };
  }
  if (sandbox === 'danger-full-access') {
    return { type: 'dangerFullAccess' };
  }
  return {
    type: 'workspaceWrite',
    writableRoots: [cwd],
    networkAccess: true,
  };
}

function truncateText(text: unknown, maxChars = 2000): string {
  if (typeof text !== 'string') return '';
  const limit = Math.max(100, Number(maxChars) || 2000);
  if (text.length <= limit) return text;
  return `${text.slice(0, limit)}… [truncated ${text.length - limit} chars]`;
}

function formatUnixSec(ts: unknown): string | null {
  if (typeof ts !== 'number' || !Number.isFinite(ts) || ts <= 0) return null;
  return new Date(ts * 1000).toISOString();
}

function summarizeThread(
  thread: Record<string, unknown> | null | undefined,
  loadedIds: Set<string> | null = null,
): CodexThreadSummary | null {
  if (!thread || typeof thread !== 'object') return null;
  const id = typeof thread.id === 'string' ? thread.id : null;
  const statusObj =
    thread.status && typeof thread.status === 'object'
      ? (thread.status as Record<string, unknown>)
      : null;
  const statusType =
    (typeof statusObj?.type === 'string' ? statusObj.type : null) ||
    (typeof thread.status === 'string' ? thread.status : 'unknown');
  const source =
    typeof thread.source === 'string'
      ? thread.source
      : thread.source && typeof thread.source === 'object'
        ? (Object.keys(thread.source as Record<string, unknown>)[0] ?? null)
        : null;
  const gitInfo =
    thread.gitInfo && typeof thread.gitInfo === 'object'
      ? (thread.gitInfo as Record<string, unknown>)
      : null;

  const summary: CodexThreadSummary = {
    thread_id: id,
    thread_uri: formatThreadUri(id),
    name: typeof thread.name === 'string' ? thread.name : null,
    preview: truncateText(thread.preview || '', 240),
    cwd: typeof thread.cwd === 'string' ? thread.cwd : null,
    status: statusType,
    active_flags: Array.isArray(statusObj?.activeFlags)
      ? (statusObj.activeFlags as string[])
      : [],
    model: typeof thread.model === 'string' ? thread.model : null,
    reasoning_effort:
      typeof thread.reasoningEffort === 'string' ? thread.reasoningEffort : null,
    source,
    ephemeral: Boolean(thread.ephemeral),
    git_branch: typeof gitInfo?.branch === 'string' ? gitInfo.branch : null,
    forked_from_id: typeof thread.forkedFromId === 'string' ? thread.forkedFromId : null,
    parent_thread_id:
      typeof thread.parentThreadId === 'string' ? thread.parentThreadId : null,
    created_at: formatUnixSec(thread.createdAt),
    updated_at: formatUnixSec(thread.updatedAt),
  };
  if (loadedIds instanceof Set && id) {
    summary.loaded = loadedIds.has(id);
  }
  return summary;
}

function extractUserInputText(content: unknown): string {
  if (!Array.isArray(content)) return '';
  return content
    .map((rawPart) => {
      if (!rawPart || typeof rawPart !== 'object') return '';
      const part = rawPart as Record<string, unknown>;
      if (part.type === 'text') return String(part.text || '');
      if (part.type === 'mention' || part.type === 'skill') {
        return `[${String(part.type)}:${String(part.name || part.path || '')}]`;
      }
      if (part.type === 'image' || part.type === 'localImage') {
        return `[${String(part.type)}:${String(part.path || part.url || '')}]`;
      }
      return `[${String(part.type)}]`;
    })
    .filter(Boolean)
    .join('\n');
}

function summarizeItem(
  rawItem: unknown,
  maxChars = 2000,
): Record<string, unknown> | null {
  if (!rawItem || typeof rawItem !== 'object') return null;
  const item = rawItem as Record<string, unknown>;
  const type = typeof item.type === 'string' ? item.type : 'unknown';
  switch (type) {
    case 'userMessage':
      return {
        id: item.id ?? null,
        type,
        text: truncateText(extractUserInputText(item.content), maxChars),
      };
    case 'agentMessage':
      return {
        id: item.id ?? null,
        type,
        phase: item.phase ?? null,
        text: truncateText(item.text || '', maxChars),
      };
    case 'plan':
      return {
        id: item.id ?? null,
        type,
        text: truncateText(item.text || '', maxChars),
      };
    case 'commandExecution':
      return {
        id: item.id ?? null,
        type,
        command: truncateText(item.command || '', 400),
        cwd: item.cwd ?? null,
        status: item.status ?? null,
        exit_code: item.exitCode ?? null,
        output: item.aggregatedOutput
          ? truncateText(item.aggregatedOutput, Math.min(maxChars, 1200))
          : null,
      };
    case 'fileChange':
      return {
        id: item.id ?? null,
        type,
        status: item.status ?? null,
        paths: Array.isArray(item.changes)
          ? (item.changes as Record<string, unknown>[])
              .map((c) => c.path)
              .filter(Boolean)
          : [],
      };
    case 'mcpToolCall': {
      const errObj =
        item.error && typeof item.error === 'object'
          ? (item.error as Record<string, unknown>)
          : null;
      return {
        id: item.id ?? null,
        type,
        server: item.server ?? null,
        tool: item.tool ?? null,
        status: item.status ?? null,
        error: errObj?.message ?? null,
      };
    }
    case 'reasoning':
      return {
        id: item.id ?? null,
        type,
        summary: Array.isArray(item.summary)
          ? truncateText((item.summary as string[]).join(' '), Math.min(maxChars, 800))
          : null,
      };
    default:
      return {
        id: item.id ?? null,
        type,
      };
  }
}

function summarizeTurn(rawTurn: unknown, maxChars = 2000): CodexTurnSummary | null {
  if (!rawTurn || typeof rawTurn !== 'object') return null;
  const turn = rawTurn as Record<string, unknown>;
  const rawItems = Array.isArray(turn.items) ? turn.items : [];
  const errObj =
    turn.error && typeof turn.error === 'object'
      ? (turn.error as Record<string, unknown>)
      : null;
  return {
    turn_id: typeof turn.id === 'string' ? turn.id : null,
    status: typeof turn.status === 'string' ? turn.status : null,
    started_at: formatUnixSec(turn.startedAt),
    completed_at: formatUnixSec(turn.completedAt),
    duration_ms: typeof turn.durationMs === 'number' ? turn.durationMs : null,
    error: typeof errObj?.message === 'string' ? errObj.message : null,
    items: rawItems
      .map((it) => summarizeItem(it, maxChars))
      .filter((it): it is Record<string, unknown> => it !== null),
  };
}

function findActiveTurn(turns: unknown): Record<string, unknown> | null {
  if (!Array.isArray(turns)) return null;
  for (let i = turns.length - 1; i >= 0; i -= 1) {
    const turn = turns[i] as Record<string, unknown> | undefined;
    if (turn?.status === 'inProgress') return turn;
  }
  return null;
}

export class CodexAppServerClient {
  binary: string;
  args: string[];
  cwd: string;
  env: NodeJS.ProcessEnv;
  requestTimeoutMs: number;
  idleTimeoutMs: number;
  process: AppServerProcess | null;
  startPromise: Promise<void> | null;
  nextId: number;
  pending: Map<number, PendingRpc>;
  stderrTail: string;
  eventListeners: Set<EventListener>;
  activeCount: number;
  idleTimer: ReturnType<typeof setTimeout> | null;
  spawnCount: number;
  threadSandboxModes: Map<string, CodexSandboxMode>;
  threadActiveCounts: Map<string, number>;

  constructor({
    binary,
    args = ['app-server'],
    cwd,
    env,
    requestTimeoutMs = 45_000,
    idleTimeoutMs = 120_000,
  }: CodexAppServerClientOptions) {
    this.binary = binary;
    this.args = args;
    this.cwd = cwd;
    this.env = env || process.env;
    this.requestTimeoutMs = requestTimeoutMs;
    this.idleTimeoutMs = Math.max(0, Number(idleTimeoutMs) || 0);
    this.process = null;
    this.startPromise = null;
    this.nextId = 1;
    this.pending = new Map();
    this.stderrTail = '';
    this.eventListeners = new Set();
    this.activeCount = 0;
    this.idleTimer = null;
    this.spawnCount = 0;
    this.threadSandboxModes = new Map();
    this.threadActiveCounts = new Map();
  }

  onEvent(listener: EventListener): () => void {
    this.eventListeners.add(listener);
    return () => {
      this.eventListeners.delete(listener);
    };
  }

  getStats(): CodexClientStats {
    return {
      running: Boolean(this.process && this.process.exitCode === null),
      pid: this.process?.pid ?? null,
      active_turns: this.activeCount,
      spawn_count: this.spawnCount,
    };
  }

  _clearIdleTimer(): void {
    if (this.idleTimer) {
      clearTimeout(this.idleTimer);
      this.idleTimer = null;
    }
  }

  _scheduleIdleReap(): void {
    this._clearIdleTimer();
    if (this.idleTimeoutMs <= 0 || this.activeCount > 0 || !this.process) return;
    this.idleTimer = setTimeout(() => {
      this.idleTimer = null;
      if (this.activeCount === 0 && this.process) {
        void this.close();
      }
    }, this.idleTimeoutMs);
    this.idleTimer.unref();
  }

  async start(): Promise<void> {
    this._clearIdleTimer();
    if (this.process && this.process.exitCode === null && !this.startPromise) {
      return;
    }
    if (this.startPromise) {
      return this.startPromise;
    }
    this.startPromise = this._spawnAndInitialize();
    try {
      await this.startPromise;
    } finally {
      this.startPromise = null;
    }
  }

  async _spawnAndInitialize(): Promise<void> {
    const child = spawn(this.binary, this.args, {
      cwd: this.cwd,
      env: this.env,
      shell: false,
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    this.process = child;
    this.spawnCount += 1;
    this.stderrTail = '';

    child.stderr.setEncoding('utf8');
    child.stderr.on('data', (chunk: string) => {
      this.stderrTail = `${this.stderrTail}${chunk}`.slice(-8000);
      this._emit({ method: 'opl/stderr', params: { text: chunk } });
    });

    child.stdout.setEncoding('utf8');
    let buffered = '';
    child.stdout.on('data', (chunk: string) => {
      buffered += chunk;
      let idx: number;
      while ((idx = buffered.indexOf('\n')) !== -1) {
        const line = buffered.slice(0, idx);
        buffered = buffered.slice(idx + 1);
        this._consumeLine(line, child);
      }
    });
    child.stdout.on('end', () => {
      if (buffered.trim()) this._consumeLine(buffered, child);
      buffered = '';
    });

    child.once('error', (err) => {
      if (this.process === child) this.process = null;
      this._failAll(new Error(`Unable to start codex app-server: ${err.message}`));
    });
    child.once('exit', (code, signal) => {
      if (this.process === child) {
        this.process = null;
      }
      this._clearIdleTimer();
      this._failAll(
        new Error(
          `codex app-server exited (${signal ?? code ?? 'unknown'})${
            this.stderrTail ? `: ${this.stderrTail.slice(-400)}` : ''
          }`,
        ),
      );
      this._emit({ method: 'opl/exit', params: { code, signal } });
    });

    await this.request('initialize', {
      clientInfo: {
        name: 'opl-fleet-host',
        title: 'OPL Fleet Host',
        version: '0.2.0',
      },
      capabilities: {
        experimentalApi: true,
      },
    });
    this.notify('initialized');
  }

  request(
    method: string,
    params: Record<string, unknown> = {},
    timeoutMs: number = this.requestTimeoutMs,
  ): Promise<Record<string, unknown>> {
    if (!this.process?.stdin?.writable) {
      return Promise.reject(new Error('codex app-server stdin is unavailable'));
    }
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`codex app-server request timed out: ${method}`));
      }, timeoutMs);
      this.pending.set(id, { method, resolve, reject, timer });
      this._write({ id, method, params });
    });
  }

  notify(method: string, params?: Record<string, unknown>): void {
    this._write(params === undefined ? { method } : { method, params });
  }

  async runTurn({
    workdir,
    prompt,
    threadId,
    model,
    reasoningEffort,
    sandbox = 'workspace-write',
    onLog,
    onThreadBound,
  }: RunTurnOptions): Promise<RunTurnHandle> {
    this._clearIdleTimer();
    this.activeCount += 1;
    let released = false;
    const releaseSlot = () => {
      if (released) return;
      released = true;
      this.activeCount = Math.max(0, this.activeCount - 1);
      if (this.activeCount === 0) {
        this._scheduleIdleReap();
      }
    };

    try {
      await this.start();
      let activeThreadId = normalizeThreadId(threadId);
      const approvalPolicy = mapApprovalPolicy(sandbox);
      const sandboxPolicy = mapSandboxPolicy(sandbox, workdir);

      if (activeThreadId) {
        const resumed = await this.request('thread/resume', { threadId: activeThreadId });
        const resumedThread = resumed?.thread as Record<string, unknown> | undefined;
        activeThreadId =
          (typeof resumedThread?.id === 'string' ? resumedThread.id : null) || activeThreadId;
        onLog?.(`[codex app-server] resumed thread ${formatThreadUri(activeThreadId)}\n`);
      } else {
        const started = await this.request('thread/start', {
          cwd: workdir,
          ephemeral: false,
          historyMode: 'legacy',
          approvalPolicy,
          sandbox: sandbox || 'workspace-write',
          ...(model ? { model } : {}),
        });
        const startedThread = started?.thread as Record<string, unknown> | undefined;
        activeThreadId = typeof startedThread?.id === 'string' ? startedThread.id : null;
        if (!activeThreadId) {
          throw new Error('codex app-server thread/start returned no thread id');
        }
        onLog?.(`[codex app-server] started thread ${formatThreadUri(activeThreadId)}\n`);
      }

      const boundThreadId = activeThreadId;
      const threadUri = formatThreadUri(boundThreadId);
      this.threadSandboxModes.set(boundThreadId, sandbox);
      this.threadActiveCounts.set(
        boundThreadId,
        (this.threadActiveCounts.get(boundThreadId) ?? 0) + 1,
      );
      onThreadBound?.({ threadId: boundThreadId, threadUri });

      let activeTurnId: string | null = null;
      let finalMessage = '';
      let settled = false;
      let runCleaned = false;
      let offEvent: (() => void) | null = null;
      const streamedAgentItemIds = new Set<string>();
      let hasStreamedAnyDelta = false;

      const cleanupRun = (unsubscribeIfLast: boolean) => {
        if (runCleaned) return;
        runCleaned = true;
        offEvent?.();
        offEvent = null;
        const prev = this.threadActiveCounts.get(boundThreadId) ?? 0;
        const next = Math.max(0, prev - 1);
        if (next === 0) {
          this.threadActiveCounts.delete(boundThreadId);
          this.threadSandboxModes.delete(boundThreadId);
          if (unsubscribeIfLast && this.process?.stdin?.writable) {
            void this.request('thread/unsubscribe', { threadId: boundThreadId }, 3000).catch(
              () => {},
            );
          }
        } else {
          this.threadActiveCounts.set(boundThreadId, next);
        }
        releaseSlot();
      };

      const matchesEvent = (params: Record<string, unknown>): boolean => {
        const turnObj = params.turn as Record<string, unknown> | undefined;
        const threadObj = params.thread as Record<string, unknown> | undefined;
        const evTurnId =
          (typeof params.turnId === 'string' ? params.turnId : null) ||
          (typeof turnObj?.id === 'string' ? turnObj.id : null);
        const evThreadId =
          (typeof params.threadId === 'string' ? params.threadId : null) ||
          (typeof threadObj?.id === 'string' ? threadObj.id : null);
        if (activeTurnId && evTurnId) return evTurnId === activeTurnId;
        if (evThreadId) return evThreadId === boundThreadId;
        // Fallback for older/minimal servers that omit both IDs only when single-active
        return this.activeCount <= 1;
      };

      const completion = new Promise<RunTurnCompletion>((resolve, reject) => {
        offEvent = this.onEvent((msg) => {
          if (settled) return;
          const method = msg?.method;
          const params = msg?.params || {};

          if (method === 'opl/stderr' && typeof params.text === 'string') {
            if (this.activeCount <= 1) onLog?.(params.text);
            return;
          }
          if (method === 'opl/approval') {
            if (params.threadId === boundThreadId || (!params.threadId && this.activeCount <= 1)) {
              onLog?.(
                `[codex app-server] approval ${String(params.requestMethod || '')}: ${String(params.decision || '')}\n`,
              );
            }
            return;
          }
          if (method === 'opl/exit') {
            settled = true;
            cleanupRun(false);
            reject(
              new Error(
                `codex app-server exited before turn completed (${String(params.signal ?? params.code ?? 'unknown')})`,
              ),
            );
            return;
          }
          if (method === 'item/agentMessage/delta' && typeof params.delta === 'string') {
            if (!matchesEvent(params)) return;
            hasStreamedAnyDelta = true;
            if (typeof params.itemId === 'string' && params.itemId) {
              streamedAgentItemIds.add(params.itemId);
            }
            finalMessage += params.delta;
            onLog?.(params.delta);
            return;
          }
          if (method === 'item/started') {
            const itemObj = params.item as Record<string, unknown> | undefined;
            if (itemObj?.type === 'commandExecution' && matchesEvent(params)) {
              const cmd = truncateText(itemObj.command || '', 180);
              if (cmd) onLog?.(`[codex app-server] run: ${cmd}\n`);
            }
            return;
          }
          if (method === 'item/completed') {
            const itemObj = params.item as Record<string, unknown> | undefined;
            if (!itemObj || !matchesEvent(params)) return;
            if (itemObj.type === 'agentMessage') {
              const itemId = typeof itemObj.id === 'string' ? itemObj.id : '';
              const alreadyStreamed = itemId ? streamedAgentItemIds.has(itemId) : hasStreamedAnyDelta;
              const contentArr = Array.isArray(itemObj.content)
                ? (itemObj.content as Record<string, unknown>[])
                : [];
              const text =
                (typeof itemObj.text === 'string' ? itemObj.text : '') ||
                contentArr.map((c) => String(c.text || '')).join('');
              if (text && !alreadyStreamed) {
                finalMessage = finalMessage ? `${finalMessage}\n${text}` : text;
                onLog?.(`${text}\n`);
              } else if (alreadyStreamed && finalMessage && !finalMessage.endsWith('\n')) {
                onLog?.('\n');
              }
            } else if (itemObj.type === 'commandExecution') {
              const cmd = truncateText(itemObj.command || '', 180);
              const status = typeof itemObj.status === 'string' ? itemObj.status : 'done';
              const exitCode = itemObj.exitCode ?? '?';
              onLog?.(`[codex app-server] cmd (${status}, exit=${String(exitCode)}): ${cmd}\n`);
            } else if (itemObj.type === 'fileChange') {
              const paths = Array.isArray(itemObj.changes)
                ? (itemObj.changes as Record<string, unknown>[])
                    .map((c) => String(c.path || ''))
                    .filter(Boolean)
                    .join(', ')
                : '';
              const status = typeof itemObj.status === 'string' ? itemObj.status : 'applied';
              if (paths) {
                onLog?.(`[codex app-server] files (${status}): ${truncateText(paths, 300)}\n`);
              }
            }
            return;
          }
          if (method === 'turn/completed') {
            if (!matchesEvent(params)) return;
            const completedTurn = (params.turn || {}) as Record<string, unknown>;
            settled = true;
            cleanupRun(true);
            const status =
              typeof completedTurn.status === 'string' ? completedTurn.status : 'completed';
            const completedTurnId =
              (typeof completedTurn.id === 'string' ? completedTurn.id : null) || activeTurnId;
            onLog?.(`\n[codex app-server] turn ${completedTurnId || ''} ${status}\n`);
            if (status === 'failed' || status === 'error') {
              const errObj = completedTurn.error as Record<string, unknown> | undefined;
              reject(
                new Error(
                  (typeof errObj?.message === 'string' ? errObj.message : null) ||
                    `Codex turn failed (${status})`,
                ),
              );
            } else {
              resolve({
                threadId: boundThreadId,
                threadUri,
                turnId: completedTurnId,
                status,
                finalMessage: finalMessage.trim(),
              });
            }
          }
        });
      });

      let turnResp: Record<string, unknown>;
      try {
        turnResp = await this.request('turn/start', {
          threadId: boundThreadId,
          cwd: workdir,
          input: [{ type: 'text', text: prompt }],
          approvalPolicy,
          sandboxPolicy,
          ...(model ? { model } : {}),
          ...(reasoningEffort ? { effort: reasoningEffort } : {}),
        });
      } catch (startErr) {
        settled = true;
        completion.catch(() => {});
        cleanupRun(true);
        throw startErr;
      }
      const turnObj = turnResp?.turn as Record<string, unknown> | undefined;
      activeTurnId = typeof turnObj?.id === 'string' ? turnObj.id : null;
      onThreadBound?.({ threadId: boundThreadId, threadUri, turnId: activeTurnId });

      return {
        threadId: boundThreadId,
        threadUri,
        turnId: activeTurnId,
        completion,
        interrupt: async () => {
          if (boundThreadId && activeTurnId && this.process?.stdin?.writable) {
            try {
              await this.request(
                'turn/interrupt',
                { threadId: boundThreadId, turnId: activeTurnId },
                5000,
              );
            } catch {
              // ignore interrupt failure
            }
          }
        },
      };
    } catch (err) {
      releaseSlot();
      throw err;
    }
  }

  async _withServer<T>(fn: () => Promise<T>): Promise<T> {
    this._clearIdleTimer();
    this.activeCount += 1;
    try {
      await this.start();
      return await fn();
    } finally {
      this.activeCount = Math.max(0, this.activeCount - 1);
      if (this.activeCount === 0) {
        this._scheduleIdleReap();
      }
    }
  }

  async listLoadedThreads({
    cursor,
    limit,
  }: { cursor?: string; limit?: number } = {}): Promise<{
    thread_ids: string[];
    thread_uris: (string | null)[];
    next_cursor: string | null;
  }> {
    return this._withServer(async () => {
      const params: Record<string, unknown> = {};
      if (cursor) params.cursor = cursor;
      if (typeof limit === 'number' && Number.isInteger(limit) && limit > 0) params.limit = limit;
      const resp = await this.request('thread/loaded/list', params);
      const ids = Array.isArray(resp?.data) ? (resp.data as string[]) : [];
      return {
        thread_ids: ids,
        thread_uris: ids.map((id) => formatThreadUri(id)),
        next_cursor: typeof resp?.nextCursor === 'string' ? resp.nextCursor : null,
      };
    });
  }

  async listThreads({
    cwd,
    limit = 20,
    cursor,
    archived,
    searchTerm,
    sortKey,
    sortDirection,
    sourceKinds,
    includeLoaded = true,
  }: ListThreadsOptions = {}): Promise<{
    threads: CodexThreadSummary[];
    next_cursor: string | null;
    backwards_cursor: string | null;
    loaded_thread_ids: string[] | null;
    server_pid: number | null;
  }> {
    return this._withServer(async () => {
      const params: Record<string, unknown> = {};
      if (cwd !== undefined && cwd !== null && cwd !== '') params.cwd = cwd;
      if (typeof limit === 'number' && Number.isInteger(limit) && limit > 0) params.limit = limit;
      if (cursor) params.cursor = cursor;
      if (typeof archived === 'boolean') params.archived = archived;
      if (searchTerm) params.searchTerm = searchTerm;
      if (sortKey) params.sortKey = sortKey;
      if (sortDirection) params.sortDirection = sortDirection;
      if (Array.isArray(sourceKinds) && sourceKinds.length > 0) params.sourceKinds = sourceKinds;

      const resp = await this.request('thread/list', params);
      let loadedIds: Set<string> | null = null;
      if (includeLoaded) {
        try {
          const loadedResp = await this.request('thread/loaded/list', {});
          loadedIds = new Set(Array.isArray(loadedResp?.data) ? (loadedResp.data as string[]) : []);
        } catch {
          loadedIds = null;
        }
      }

      const rawThreads = Array.isArray(resp?.data)
        ? (resp.data as Record<string, unknown>[])
        : [];
      const threads = rawThreads
        .map((t) => summarizeThread(t, loadedIds))
        .filter((t): t is CodexThreadSummary => t !== null);
      return {
        threads,
        next_cursor: typeof resp?.nextCursor === 'string' ? resp.nextCursor : null,
        backwards_cursor:
          typeof resp?.backwardsCursor === 'string' ? resp.backwardsCursor : null,
        loaded_thread_ids: loadedIds ? [...loadedIds] : null,
        server_pid: this.process?.pid ?? null,
      };
    });
  }

  async readThread(
    threadId: string,
    { includeTurns = true, maxTurns = 10, maxCharsPerItem = 2000 }: ReadThreadOptions = {},
  ): Promise<{
    thread: CodexThreadSummary | null;
    active_turn_id: string | null;
    total_turns: number;
    turns: CodexTurnSummary[];
    server_pid: number | null;
  }> {
    const normalized = normalizeThreadId(threadId);
    if (!normalized) {
      throw new Error('thread_id must be a non-empty Codex thread ID or codex://threads/<id> URI.');
    }
    return this._withServer(async () => {
      const resp = await this.request('thread/read', {
        threadId: normalized,
        includeTurns: Boolean(includeTurns),
      });
      const thread = resp?.thread as Record<string, unknown> | undefined;
      if (!thread) {
        throw new Error(`Codex thread not found: ${normalized}`);
      }

      let rawTurns: unknown[] = Array.isArray(thread.turns) ? thread.turns : [];
      if (includeTurns && rawTurns.length === 0) {
        try {
          const paged = await this.request('thread/turns/list', {
            threadId: normalized,
            limit: Math.max(1, Math.min(Number(maxTurns) || 10, 50)),
            sortDirection: 'desc',
            itemsView: 'full',
          });
          if (Array.isArray(paged?.data) && paged.data.length > 0) {
            rawTurns = [...paged.data].reverse();
          }
        } catch {
          // Older codex app-server versions may not implement thread/turns/list
        }
      }

      const activeTurn = findActiveTurn(rawTurns);
      const limit = Math.max(1, Math.min(Number(maxTurns) || 10, 50));
      const sliced = includeTurns ? rawTurns.slice(-limit) : [];
      return {
        thread: summarizeThread(thread),
        active_turn_id: typeof activeTurn?.id === 'string' ? activeTurn.id : null,
        total_turns: rawTurns.length,
        turns: sliced
          .map((turn) => summarizeTurn(turn, maxCharsPerItem))
          .filter((turn): turn is CodexTurnSummary => turn !== null),
        server_pid: this.process?.pid ?? null,
      };
    });
  }

  async steerThread(
    threadId: string,
    { prompt, expectedTurnId }: SteerThreadOptions = {},
  ): Promise<{
    thread_id: string;
    thread_uri: string | null;
    turn_id: string;
    steered: boolean;
    server_pid: number | null;
  }> {
    const normalized = normalizeThreadId(threadId);
    if (!normalized) {
      throw new Error('thread_id must be a non-empty Codex thread ID or codex://threads/<id> URI.');
    }
    if (!prompt || typeof prompt !== 'string' || !prompt.trim()) {
      throw new Error('prompt must be a non-empty string.');
    }
    return this._withServer(async () => {
      let targetTurnId = expectedTurnId || null;
      if (!targetTurnId) {
        targetTurnId = await this._resolveActiveTurnId(normalized);
      }
      if (!targetTurnId) {
        throw new Error(
          `No active in-progress turn found on thread ${formatThreadUri(normalized)}. If the thread is idle, use start_agent_job with thread_id to start a new turn.`,
        );
      }
      const resp = await this.request('turn/steer', {
        threadId: normalized,
        expectedTurnId: targetTurnId,
        input: [{ type: 'text', text: prompt }],
      });
      return {
        thread_id: normalized,
        thread_uri: formatThreadUri(normalized),
        turn_id: (typeof resp?.turnId === 'string' ? resp.turnId : null) || targetTurnId,
        steered: true,
        server_pid: this.process?.pid ?? null,
      };
    });
  }

  async interruptThread(
    threadId: string,
    { turnId }: InterruptThreadOptions = {},
  ): Promise<{
    thread_id: string;
    thread_uri: string | null;
    turn_id: string;
    interrupted: boolean;
    server_pid: number | null;
  }> {
    const normalized = normalizeThreadId(threadId);
    if (!normalized) {
      throw new Error('thread_id must be a non-empty Codex thread ID or codex://threads/<id> URI.');
    }
    return this._withServer(async () => {
      let targetTurnId = turnId || null;
      if (!targetTurnId) {
        targetTurnId = await this._resolveActiveTurnId(normalized);
      }
      if (!targetTurnId) {
        throw new Error(
          `No active in-progress turn found on thread ${formatThreadUri(normalized)} to interrupt.`,
        );
      }
      await this.request('turn/interrupt', {
        threadId: normalized,
        turnId: targetTurnId,
      });
      return {
        thread_id: normalized,
        thread_uri: formatThreadUri(normalized),
        turn_id: targetTurnId,
        interrupted: true,
        server_pid: this.process?.pid ?? null,
      };
    });
  }

  async manageThread(
    action: string,
    threadId: string,
    options: ManageThreadOptions = {},
  ): Promise<Record<string, unknown>> {
    const normalized = normalizeThreadId(threadId);
    if (!normalized) {
      throw new Error('thread_id must be a non-empty Codex thread ID or codex://threads/<id> URI.');
    }
    return this._withServer(async () => {
      switch (action) {
        case 'rename': {
          const name = typeof options.name === 'string' ? options.name.trim() : '';
          if (!name) throw new Error('name must be a non-empty string for action="rename".');
          await this.request('thread/name/set', { threadId: normalized, name });
          return {
            action,
            thread_id: normalized,
            thread_uri: formatThreadUri(normalized),
            name,
            ok: true,
            server_pid: this.process?.pid ?? null,
          };
        }
        case 'archive': {
          await this.request('thread/archive', { threadId: normalized });
          return {
            action,
            thread_id: normalized,
            thread_uri: formatThreadUri(normalized),
            archived: true,
            ok: true,
            server_pid: this.process?.pid ?? null,
          };
        }
        case 'unarchive': {
          await this.request('thread/unarchive', { threadId: normalized });
          return {
            action,
            thread_id: normalized,
            thread_uri: formatThreadUri(normalized),
            archived: false,
            ok: true,
            server_pid: this.process?.pid ?? null,
          };
        }
        case 'fork': {
          const forkParams: Record<string, unknown> = {
            threadId: normalized,
            excludeTurns: true,
            ...(options.cwd ? { cwd: options.cwd } : {}),
            ...(options.model ? { model: options.model } : {}),
            ...(options.sandbox ? { sandbox: options.sandbox } : {}),
            ...(options.lastTurnId ? { lastTurnId: options.lastTurnId } : {}),
            ...(options.beforeTurnId ? { beforeTurnId: options.beforeTurnId } : {}),
          };
          const resp = await this.request('thread/fork', forkParams);
          const forked = (resp?.thread || {}) as Record<string, unknown>;
          return {
            action,
            source_thread_id: normalized,
            source_thread_uri: formatThreadUri(normalized),
            forked_thread: forked.id ? summarizeThread(forked) : null,
            ok: true,
            server_pid: this.process?.pid ?? null,
          };
        }
        case 'unsubscribe': {
          await this.request('thread/unsubscribe', { threadId: normalized });
          return {
            action,
            thread_id: normalized,
            thread_uri: formatThreadUri(normalized),
            unsubscribed: true,
            ok: true,
            server_pid: this.process?.pid ?? null,
          };
        }
        default:
          throw new Error(
            `Unsupported thread action: "${action}". Expected one of: rename, archive, unarchive, fork, unsubscribe.`,
          );
      }
    });
  }

  async _resolveActiveTurnId(normalizedThreadId: string): Promise<string | null> {
    const resp = await this.request('thread/read', {
      threadId: normalizedThreadId,
      includeTurns: true,
    });
    const threadObj = resp?.thread as Record<string, unknown> | undefined;
    let turns: unknown[] = Array.isArray(threadObj?.turns) ? threadObj.turns : [];
    if (turns.length === 0) {
      try {
        const paged = await this.request('thread/turns/list', {
          threadId: normalizedThreadId,
          limit: 5,
          sortDirection: 'desc',
          itemsView: 'notLoaded',
        });
        if (Array.isArray(paged?.data)) turns = paged.data;
      } catch {
        // ignore if unsupported
      }
    }
    const active = findActiveTurn(turns);
    return typeof active?.id === 'string' ? active.id : null;
  }

  async close(): Promise<void> {
    this._clearIdleTimer();
    const child = this.process;
    this.process = null;
    this.startPromise = null;
    this._failAll(new Error('codex app-server client closed'));
    if (!child || child.exitCode !== null) return;
    try {
      child.stdin.end();
    } catch {
      // ignore
    }
    await new Promise<void>((resolve) => {
      const t1 = setTimeout(() => {
        if (child.exitCode === null) {
          try {
            child.kill('SIGTERM');
          } catch {
            // ignore
          }
        }
      }, 250);
      const t2 = setTimeout(() => {
        if (child.exitCode === null) {
          try {
            child.kill('SIGKILL');
          } catch {
            // ignore
          }
        }
        resolve();
      }, 1500);
      t1.unref();
      t2.unref();
      child.once('exit', () => {
        clearTimeout(t1);
        clearTimeout(t2);
        resolve();
      });
    });
  }

  _write(frame: Record<string, unknown>): void {
    if (!this.process?.stdin?.writable) return;
    this.process.stdin.write(`${JSON.stringify(frame)}\n`);
  }

  _consumeLine(line: string, child: AppServerProcess): void {
    if (this.process !== child) return;
    const trimmed = line.trim();
    if (!trimmed) return;
    let msg: ServerEventMessage;
    try {
      msg = JSON.parse(trimmed) as ServerEventMessage;
    } catch {
      return;
    }

    if (typeof msg.id === 'number' && !msg.method) {
      const pending = this.pending.get(msg.id);
      if (!pending) return;
      this.pending.delete(msg.id);
      clearTimeout(pending.timer);
      if (msg.error) {
        pending.reject(
          new Error(
            `codex app-server ${pending.method} failed: ${msg.error.message || JSON.stringify(msg.error)}`,
          ),
        );
      } else {
        pending.resolve(msg.result ?? {});
      }
      return;
    }

    if (msg.id !== undefined && msg.method) {
      this._handleServerRequest(msg);
      return;
    }

    this._emit(msg);
  }

  _handleServerRequest(msg: ServerEventMessage): void {
    this._emit(msg);
    const method = String(msg.method || '');
    const reqParams = (msg.params || {}) as Record<string, unknown>;
    const threadId = normalizeThreadId(reqParams.threadId ?? reqParams.conversationId);
    const sandbox = threadId ? this.threadSandboxModes.get(threadId) : undefined;
    const isReadOnly = sandbox === 'read-only';

    let result: Record<string, unknown> | null = null;
    if (
      method === 'item/commandExecution/requestApproval' ||
      method === 'item/fileChange/requestApproval'
    ) {
      result = { decision: isReadOnly ? 'decline' : 'accept' };
    } else if (method === 'item/permissions/requestApproval') {
      result = {
        permissions: isReadOnly ? {} : ((reqParams.permissions as Record<string, unknown>) ?? {}),
        scope: 'turn',
      };
    } else if (method === 'execCommandApproval' || method === 'applyPatchApproval') {
      result = {
        decision: isReadOnly ? { denied: { rejection: 'Read-only sandbox mode' } } : 'approved',
      };
    } else if (method.includes('approval') || method.includes('Approval')) {
      result = { decision: isReadOnly ? 'decline' : 'accept' };
    }

    if (result) {
      this._emit({
        method: 'opl/approval',
        params: {
          threadId,
          requestMethod: method,
          decision: isReadOnly ? 'declined' : 'accepted',
        },
      });
      this._write({ id: msg.id, result });
    } else {
      this._write({ id: msg.id, result: {} });
    }
  }

  _emit(msg: ServerEventMessage): void {
    for (const listener of this.eventListeners) {
      try {
        listener(msg);
      } catch {
        // ignore listener errors
      }
    }
  }

  _failAll(err: Error): void {
    for (const pending of this.pending.values()) {
      clearTimeout(pending.timer);
      pending.reject(err);
    }
    this.pending.clear();
  }
}
