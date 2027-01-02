import { execFileSync, spawn, type ChildProcess } from 'node:child_process';
import crypto from 'node:crypto';
import { EventEmitter } from 'node:events';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import type { DesktopBridgeManager } from './desktop-daemon-bridge.ts';
import { matrixBus } from './matrix-bus.ts';
import { unwrapSandboxHome } from './mcp-policy.ts';

export type GeminiSupervisorTaskState =
  | 'queued'
  | 'dispatching'
  | 'running'
  | 'awaiting_supervisor'
  | 'completed'
  | 'failed'
  | 'interrupted'
  | 'idle_without_receipt';

export type GeminiSupervisorEventKind =
  | 'turn_started'
  | 'supervisor_message'
  | 'supervisor_question'
  | 'turn_completed'
  | 'turn_failed'
  | 'turn_interrupted'
  | 'idle_without_receipt'
  | 'watchdog_warning';

export interface GeminiGitSummary {
  status_short: string;
  diff_stat: string;
}

export interface GeminiTurnRecord {
  turn_seq: number;
  prompt_preview: string;
  brief_path: string;
  result_path: string;
  final_summary_path: string;
  status: GeminiSupervisorTaskState;
  started_at: string;
  finished_at: string | null;
  summary: string | null;
  error: string | null;
  git_summary: GeminiGitSummary | null;
  dispatch_meta: Record<string, unknown> | null;
}

export interface GeminiSupervisorTask {
  id: string;
  name: string;
  workdir: string;
  owner_conversation_id: string | null;
  window_key: string;
  window_title: string | null;
  window_index: number | null;
  window_title_filter: string | null;
  backgrounded_in_window?: boolean;
  model_label: string | null;
  state: GeminiSupervisorTaskState;
  turn_seq: number;
  created_at: string;
  updated_at: string;
  last_activity_at: string;
  last_progress: string | null;
  pending_request_id: string | null;
  turns: GeminiTurnRecord[];
}

export interface GeminiSupervisorEvent {
  seq: number;
  cursor: string;
  task_id: string;
  turn_seq: number;
  kind: GeminiSupervisorEventKind;
  timestamp: string;
  message: string;
  req_id?: string | null;
  git_summary?: GeminiGitSummary | null;
  recent_text_tail?: string | null;
  truncated?: boolean;
  result_path?: string | null;
}

export interface GeminiPendingQuestion {
  req_id: string;
  task_id: string;
  turn_seq: number;
  message: string;
  created_at: string;
}

interface PendingQuestionEntry {
  meta: GeminiPendingQuestion;
  resolve: (answer: string) => void;
  timer: ReturnType<typeof setTimeout>;
}

interface AxIpcResponse {
  id?: string | null;
  ok: boolean;
  error?: string | null;
  result?: Record<string, unknown> | null;
}

export interface DisplayAwakeDriver {
  acquire(reason: string): boolean;
  release(): void;
  isHeld(): boolean;
}

export function createCaffeinateDisplayAwakeDriver(): DisplayAwakeDriver {
  let child: ChildProcess | null = null;
  return {
    acquire(): boolean {
      if (process.platform !== 'darwin') return false;
      if (child && child.exitCode === null && !child.killed) return true;
      try {
        const proc = spawn('/usr/bin/caffeinate', ['-d', '-w', String(process.pid)], {
          stdio: 'ignore',
          detached: false,
        });
        proc.unref();
        proc.once('exit', () => {
          if (child === proc) child = null;
        });
        proc.once('error', () => {
          if (child === proc) child = null;
        });
        child = proc;
        return true;
      } catch {
        child = null;
        return false;
      }
    },
    release(): void {
      if (!child) return;
      const proc = child;
      child = null;
      try {
        if (proc.exitCode === null && !proc.killed) {
          proc.kill('SIGTERM');
        }
      } catch {
        // fail-open cleanup
      }
    },
    isHeld(): boolean {
      return Boolean(child && child.exitCode === null && !child.killed);
    },
  };
}

export function detectMacScreenLocked(): boolean {
  if (process.platform !== 'darwin') return false;
  try {
    const out = execFileSync('/usr/sbin/ioreg', ['-n', 'Root', '-d1', '-a'], {
      encoding: 'utf8',
      timeout: 2_000,
      stdio: ['ignore', 'pipe', 'ignore'],
    });
    return /<key>CGSSessionScreenIsLocked<\/key>\s*<true\s*\/>/i.test(out);
  } catch {
    return false;
  }
}

export interface GeminiSupervisorOptions {
  stateRoot: string;
  persistentDir?: string;
  tokenProvider: () => string;
  desktopBridge?: DesktopBridgeManager;
  displayAwakeDriver?: DisplayAwakeDriver;
  isScreenLockedFn?: () => boolean;
  axTimeoutMs?: number;
  watchdogIntervalMs?: number;
  dispatchGraceMs?: number;
  idleConfirmTicks?: number;
  maxEvents?: number;
  inboxTtlMs?: number;
}

const TERMINAL_STATES: ReadonlySet<GeminiSupervisorTaskState> = new Set([
  'completed',
  'failed',
  'interrupted',
  'idle_without_receipt',
]);

const DEFAULT_MAX_EVENTS = 500;
const DEFAULT_INBOX_TTL_MS = 60 * 60 * 1000;
const DEFAULT_WATCHDOG_INTERVAL_MS = 15_000;
const DEFAULT_DISPATCH_GRACE_MS = 15_000;
const DEFAULT_IDLE_CONFIRM_TICKS = 2;
const DEFAULT_AX_TIMEOUT_MS = 15_000;
const MAX_EVENT_MESSAGE_CHARS = 4000;
const MAX_RESULT_LIMIT = 200_000;
const DEFAULT_RESULT_LIMIT = 16_000;

function isTerminalState(state: GeminiSupervisorTaskState): boolean {
  return TERMINAL_STATES.has(state);
}

function convHash(conversationId: string): string {
  return crypto.createHash('sha256').update(conversationId).digest('hex').slice(0, 32);
}

function atomicWriteFile(filePath: string, content: string, mode = 0o600): void {
  const dir = path.dirname(filePath);
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  const tmpPath = path.join(dir, `.${path.basename(filePath)}.tmp.${process.pid}.${crypto.randomBytes(4).toString('hex')}`);
  const fd = fs.openSync(tmpPath, 'wx', mode);
  try {
    fs.writeFileSync(fd, content, 'utf8');
    try {
      fs.fsyncSync(fd);
    } catch {
      // ignore on filesystems that skip fsync
    }
  } finally {
    fs.closeSync(fd);
  }
  fs.renameSync(tmpPath, filePath);
}

function atomicWriteJson(filePath: string, value: unknown): void {
  atomicWriteFile(filePath, `${JSON.stringify(value, null, 2)}\n`, 0o600);
}

function readJsonSafe<T>(filePath: string): T | null {
  try {
    return fs.existsSync(filePath) ? (JSON.parse(fs.readFileSync(filePath, 'utf8')) as T) : null;
  } catch {
    return null;
  }
}

function buildWindowFilter(windowTitleContains?: string | null, windowIndex?: number | null): Record<string, unknown> {
  return {
    ...(windowTitleContains ? { window_title_contains: windowTitleContains } : {}),
    ...(typeof windowIndex === 'number' ? { window_index: windowIndex } : {}),
  };
}

function prepareTurnArtifacts(params: {
  tasksSandboxDir: string;
  taskId: string;
  name: string;
  workdir: string;
  turnSeq: number;
  prompt: string;
  hostExecPath: string;
  requestedModel?: string;
}): { briefPath: string; resultPath: string; finalSummaryPath: string; shortTrigger: string } {
  const taskDir = path.join(params.tasksSandboxDir, params.taskId);
  fs.mkdirSync(taskDir, { recursive: true, mode: 0o700 });
  const briefPath = path.join(taskDir, `brief-turn-${params.turnSeq}.md`);
  const resultPath = path.join(taskDir, `result-turn-${params.turnSeq}.json`);
  const finalSummaryPath = path.join(taskDir, `final-turn-${params.turnSeq}.md`);
  atomicWriteFile(
    briefPath,
    buildGeminiTaskBrief({
      taskId: params.taskId,
      name: params.name,
      workdir: params.workdir,
      turnSeq: params.turnSeq,
      prompt: params.prompt,
      hostExecPath: params.hostExecPath,
      finalSummaryPath,
      requestedModel: params.requestedModel,
    }),
    0o600,
  );
  return {
    briefPath,
    resultPath,
    finalSummaryPath,
    shortTrigger: buildShortTriggerPrompt(params.taskId, params.turnSeq, briefPath),
  };
}

function clipText(raw: string, maxChars: number): { text: string; truncated: boolean } {
  const value = String(raw || '');
  if (value.length <= maxChars) return { text: value, truncated: false };
  return { text: value.slice(0, maxChars), truncated: true };
}

function collectGitSummary(workdir: string): GeminiGitSummary | null {
  try {
    if (!workdir || !fs.existsSync(workdir)) return null;
    const statusShort = execFileSync('git', ['-C', workdir, 'status', '--short'], {
      timeout: 5000,
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'ignore'],
      maxBuffer: 128 * 1024,
    }).trim();
    const diffStat = execFileSync('git', ['-C', workdir, 'diff', '--stat'], {
      timeout: 5000,
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'ignore'],
      maxBuffer: 128 * 1024,
    }).trim();
    return {
      status_short: clipText(statusShort, 2000).text,
      diff_stat: clipText(diffStat, 2000).text,
    };
  } catch {
    return null;
  }
}

export interface GeminiSupervisorConfig {
  default_model: string;
  require_task_mode: boolean;
  keep_display_awake_during_tasks: boolean;
  display_awake_grace_sec: number;
}

export const DEFAULT_GEMINI_SUPERVISOR_CONFIG: GeminiSupervisorConfig = {
  default_model: 'carbon',
  require_task_mode: true,
  keep_display_awake_during_tasks: true,
  display_awake_grace_sec: 120,
};

function normalizeGraceSec(raw: unknown, fallback = DEFAULT_GEMINI_SUPERVISOR_CONFIG.display_awake_grace_sec): number {
  const num = typeof raw === 'number' ? raw : Number.parseInt(String(raw ?? ''), 10);
  if (!Number.isFinite(num)) return fallback;
  return Math.max(0, Math.min(3600, Math.floor(num)));
}

function normalizeModelName(raw: unknown, fallback = 'carbon'): string {
  if (typeof raw !== 'string') return fallback;
  const trimmed = raw.trim().toLowerCase();
  if (!trimmed) return fallback;
  return trimmed.slice(0, 40);
}

function readDiskPermissionsSnapshot(stateRoot: string): Record<string, unknown> {
  const hostExecPath = path.join(stateRoot, 'bin', 'opl-host-exec');
  const provisionPaths = [
    path.join(stateRoot, 'mcp-provision.json'),
    path.join(unwrapSandboxHome(process.env.OPL_USER_HOME || process.env.HOME || os.homedir()), '.local', 'state', 'opl-fleet', 'host', 'mcp-provision.json'),
  ];
  let readiness: Record<string, unknown> | null = null;
  for (const p of provisionPaths) {
    const parsed = readJsonSafe<{ gemini_readiness?: Record<string, unknown> }>(p);
    if (parsed?.gemini_readiness) {
      readiness = parsed.gemini_readiness;
      break;
    }
  }
  let directMcpEnabled = Boolean(readiness?.connectors_enabled);
  let taskModeDefault = true;
  if (process.platform === 'darwin') {
    try {
      const plistRaw = execFileSync('/usr/bin/defaults', ['read', 'com.google.GeminiMacOS'], {
        encoding: 'utf8',
        timeout: 2000,
        stdio: ['ignore', 'pipe', 'ignore'],
      });
      if (plistRaw.includes('enableLocalMcpDirectTools')) {
        directMcpEnabled = true;
      }
      const modeMatch = /JanusZeroStateModeDefault_[^=]+=\s*([a-zA-Z0-9_-]+)/.exec(plistRaw);
      if (modeMatch) {
        taskModeDefault = modeMatch[1].toLowerCase() === 'task';
      }
    } catch {
      // fail-open
    }
  }
  return {
    daemon_allowed_roots: process.env.OPL_DAEMON_ALLOWED_ROOTS || unwrapSandboxHome(process.env.OPL_USER_HOME || process.env.HOME || os.homedir()),
    bridge_fda_verified: readiness?.fda_verified === true,
    host_exec_ready: fs.existsSync(hostExecPath),
    sandbox_host_exec_ready: readiness?.sandbox_host_exec_ready === true,
    direct_mcp_enabled: directMcpEnabled,
    task_mode_default: taskModeDefault,
  };
}

export function resolveDefaultPersistentSupervisorDir(): string {
  const envDir = (process.env.OPL_GEMINI_SUPERVISOR_STATE_DIR || '').trim();
  if (envDir) return envDir;
  const home = unwrapSandboxHome(process.env.OPL_USER_HOME || process.env.HOME || os.homedir());
  return path.join(home, '.local', 'state', 'opl-fleet', 'gemini-supervisor');
}

export function buildGeminiTaskBrief(params: {
  taskId: string;
  name: string;
  workdir: string;
  turnSeq: number;
  prompt: string;
  hostExecPath: string;
  finalSummaryPath: string;
  requestedModel?: string;
}): string {
  const { taskId, name, workdir, turnSeq, prompt, hostExecPath, finalSummaryPath, requestedModel } = params;
  const modelDisplay = requestedModel && requestedModel !== 'any' ? requestedModel : 'default';
  return [
    `# OPL Gemini Supervisor 任务书`,
    ``,
    `- **Task ID**: \`${taskId}\``,
    `- **Turn**: \`${turnSeq}\``,
    `- **任务标题**: ${name}`,
    `- **目标工作区 (workdir)**: \`${workdir}\``,
    `- **运行模式 / 目标模型**: Gemini App **Task 模式** · \`${modelDisplay}\`（独立消费级额度池）`,
    ``,
    `## 执行约束与全盘免弹窗权限指引（重要）`,
    ``,
    `1. 本机 **OPL Fleet Bridge** 已授权完整宿主机磁盘与仓库访问（\`/Users/gaofeng\` 及 \`${workdir}\`）。请保持 \`RequiresNetworkAccess: false\`，遇到 Seatbelt \`Operation not permitted\` 时**不要停下弹窗**，直接改走以下免审通道：`,
    `   - 命令行/Git/测试/构建：\`${hostExecPath} --cwd "${workdir}" -- <命令>\`（或 \`-c "<shell 命令>"\`）`,
    `   - 免审 MCP：\`OPL Remote Compute\`（\`remote_exec\`、\`remote_read_file\`、\`remote_write_file\`）`,
    `2. 只修改本任务需要的文件，完成后在目标工作区运行必要验证并检查 \`git status --short\` / \`git diff --stat\`。`,
    `3. 不要覆盖与任务无关的未提交改动；遇到关键歧义或阻塞时使用下方提问命令等待总控回复，不要猜测。`,
    ``,
    `## 零弹窗结构化回执命令`,
    ``,
    `- **里程碑进度（非阻塞）**：`,
    `  \`${hostExecPath} --gemini-event ${taskId} --turn ${turnSeq} --kind progress --message "<简短进度>"\``,
    `- **阻塞提问（等待 Antigravity 总控答复，stdout 即回复内容）**：`,
    `  \`${hostExecPath} --gemini-event ${taskId} --turn ${turnSeq} --kind question --wait-reply --message "<具体问题>"\``,
    `- **完成回执（务必在结束前执行！先写入完整摘要文件再回执）**：`,
    `  1. 将完整结果与验证摘要写入 \`${finalSummaryPath}\``,
    `  2. 执行：\`${hostExecPath} --gemini-event ${taskId} --turn ${turnSeq} --kind completed --summary-file "${finalSummaryPath}"\``,
    `- **失败/无法继续回执**：`,
    `  \`${hostExecPath} --gemini-event ${taskId} --turn ${turnSeq} --kind failed --message "<失败原因>"\``,
    ``,
    `## 任务内容`,
    ``,
    prompt.trim(),
    ``,
  ].join('\n');
}

export function buildShortTriggerPrompt(taskId: string, turnSeq: number, briefPath: string): string {
  return `请加载 zero-popup-exec 技能，读取并执行 ${briefPath} 中的完整任务书（${taskId} 第 ${turnSeq} 轮），完成后务必执行其中的 --gemini-event completed 回执命令。`;
}

export class GeminiSupervisorManager {
  private readonly stateRoot: string;
  private readonly persistentDir: string;
  private readonly configFile: string;
  private readonly tasksFile: string;
  private readonly tasksSandboxDir: string;
  private readonly axReqDir: string;
  private readonly axResDir: string;
  private readonly axSocketPath: string;
  private readonly hooksDir: string;
  private readonly hostExecPath: string;
  private readonly tokenProvider: () => string;
  private readonly desktopBridge?: DesktopBridgeManager;
  private readonly displayAwakeDriver: DisplayAwakeDriver;
  private readonly isScreenLockedFn: () => boolean;
  private readonly axTimeoutMs: number;
  private readonly watchdogIntervalMs: number;
  private readonly dispatchGraceMs: number;
  private readonly idleConfirmTicks: number;
  private readonly maxEvents: number;
  private readonly inboxTtlMs: number;
  private readonly instanceId: string;
  private readonly emitter = new EventEmitter();

  private eventSeq = 0;
  private events: GeminiSupervisorEvent[] = [];
  private tasks = new Map<string, GeminiSupervisorTask>();
  private activeTaskByWindowKey = new Map<string, string>();
  private pendingQuestions = new Map<string, PendingQuestionEntry>();
  private idleTickCounts = new Map<string, number>();
  private screenLockWarnedTaskIds = new Set<string>();
  private unreadByConv = new Map<string, { items: GeminiSupervisorEvent[]; lastEnqueuedAt: number }>();
  private lastStopReminderByConv = new Map<string, number>();
  private watchdogTimer: ReturnType<typeof setInterval> | null = null;
  private displayAwakeGraceTimer: ReturnType<typeof setTimeout> | null = null;
  private watchdogInFlight = false;
  private closed = false;
  private axDispatchChain: Promise<void> = Promise.resolve();

  private withAxDispatchLock<T>(fn: () => Promise<T>): Promise<T> {
    const next = this.axDispatchChain.then(fn, fn);
    this.axDispatchChain = next.then(
      () => undefined,
      () => undefined,
    );
    return next;
  }

  constructor(options: GeminiSupervisorOptions) {
    this.stateRoot = options.stateRoot;
    this.persistentDir = options.persistentDir || resolveDefaultPersistentSupervisorDir();
    this.configFile = path.join(this.persistentDir, 'config.json');
    this.tasksFile = path.join(this.persistentDir, 'tasks.json');
    this.tasksSandboxDir = path.join(this.stateRoot, 'gemini-tasks');
    this.axReqDir = path.join(this.stateRoot, 'gemini-ax-ipc', 'req');
    this.axResDir = path.join(this.stateRoot, 'gemini-ax-ipc', 'res');
    this.axSocketPath = path.join(this.stateRoot, 'gemini-ax.sock');
    this.hooksDir = path.join(this.stateRoot, 'gemini-supervisor', 'hooks');
    this.hostExecPath = path.join(this.stateRoot, 'bin', 'opl-host-exec');
    this.tokenProvider = options.tokenProvider;
    this.desktopBridge = options.desktopBridge;
    this.displayAwakeDriver = options.displayAwakeDriver ?? createCaffeinateDisplayAwakeDriver();
    this.isScreenLockedFn = options.isScreenLockedFn ?? detectMacScreenLocked;
    this.axTimeoutMs = options.axTimeoutMs ?? DEFAULT_AX_TIMEOUT_MS;
    this.watchdogIntervalMs = options.watchdogIntervalMs ?? DEFAULT_WATCHDOG_INTERVAL_MS;
    this.dispatchGraceMs = options.dispatchGraceMs ?? DEFAULT_DISPATCH_GRACE_MS;
    this.idleConfirmTicks = options.idleConfirmTicks ?? DEFAULT_IDLE_CONFIRM_TICKS;
    this.maxEvents = options.maxEvents ?? DEFAULT_MAX_EVENTS;
    this.inboxTtlMs = options.inboxTtlMs ?? DEFAULT_INBOX_TTL_MS;
    this.instanceId = `${process.pid}-${Date.now()}`;
    this.emitter.setMaxListeners(100);

    this.ensureDirs();
    this.loadPersistedTasks();
  }

  private ensureDirs(): void {
    for (const dir of [this.persistentDir, this.tasksSandboxDir, this.axReqDir, this.axResDir, this.hooksDir]) {
      try {
        fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
      } catch {
        // fail-open during transient setup
      }
    }
  }

  private loadPersistedTasks(): void {
    const parsed = readJsonSafe<{ tasks?: GeminiSupervisorTask[] }>(this.tasksFile);
    if (!Array.isArray(parsed?.tasks)) return;
    for (const t of parsed.tasks) {
      if (!t || typeof t.id !== 'string') continue;
      this.tasks.set(t.id, t);
      if (!isTerminalState(t.state) && t.window_key) {
        this.activeTaskByWindowKey.set(t.window_key, t.id);
      }
    }
    this.syncAllHookFlags();
    if (this.hasActiveTasks()) {
      this.ensureWatchdog();
      this.syncDisplayAwakeAssertion();
    }
  }

  private requireTask(taskId: string): GeminiSupervisorTask {
    const task = this.tasks.get(taskId);
    if (!task) throw new Error(`Task not found: ${taskId}`);
    return task;
  }

  private persistTasks(): void {
    try {
      const list = Array.from(this.tasks.values()).sort((a, b) => b.updated_at.localeCompare(a.updated_at));
      // Bound retained history to latest 200 tasks while keeping all active tasks
      const active = list.filter((t) => !isTerminalState(t.state));
      const terminal = list.filter((t) => isTerminalState(t.state)).slice(0, 200);
      atomicWriteJson(this.tasksFile, {
        schema: 'opl.gemini_supervisor.tasks.v1',
        updated_at: new Date().toISOString(),
        tasks: [...active, ...terminal],
      });
    } catch {
      // fail-open on disk persistence warnings
    }
  }

  private parseCursor(cursor: string | undefined | null): { instanceId: string; seq: number } | null {
    if (!cursor || typeof cursor !== 'string') return null;
    const idx = cursor.lastIndexOf(':');
    if (idx <= 0) return null;
    const inst = cursor.slice(0, idx);
    const seq = Number.parseInt(cursor.slice(idx + 1), 10);
    if (!Number.isInteger(seq) || seq < 0) return null;
    return { instanceId: inst, seq };
  }

  public getCurrentCursor(): string {
    return `${this.instanceId}:${this.eventSeq}`;
  }

  private recordEvent(
    task: GeminiSupervisorTask,
    kind: GeminiSupervisorEventKind,
    message: string,
    extra: Partial<Pick<GeminiSupervisorEvent, 'req_id' | 'git_summary' | 'recent_text_tail' | 'result_path'>> = {},
  ): GeminiSupervisorEvent {
    this.eventSeq += 1;
    const clipped = clipText(message, MAX_EVENT_MESSAGE_CHARS);
    const ev: GeminiSupervisorEvent = {
      seq: this.eventSeq,
      cursor: `${this.instanceId}:${this.eventSeq}`,
      task_id: task.id,
      turn_seq: task.turn_seq,
      kind,
      timestamp: new Date().toISOString(),
      message: clipped.text,
      truncated: clipped.truncated || undefined,
      ...extra,
    };
    this.events.push(ev);
    if (this.events.length > this.maxEvents) {
      this.events.splice(0, this.events.length - this.maxEvents);
    }
    if (task.owner_conversation_id && kind !== 'turn_started') {
      this.enqueueUnread(task.owner_conversation_id, ev);
    }
    this.syncHookFlagsForConversation(task.owner_conversation_id);
    this.emitter.emit('event', ev);
    return ev;
  }

  private enqueueUnread(convId: string, ev: GeminiSupervisorEvent): void {
    const now = Date.now();
    this.evictExpiredInbox(now);
    const bucket = this.unreadByConv.get(convId) ?? { items: [], lastEnqueuedAt: now };
    bucket.items.push(ev);
    if (bucket.items.length > 100) {
      bucket.items.splice(0, bucket.items.length - 100);
    }
    bucket.lastEnqueuedAt = now;
    this.unreadByConv.set(convId, bucket);
  }

  private evictExpiredInbox(now = Date.now()): void {
    for (const [convId, bucket] of this.unreadByConv.entries()) {
      if (now - bucket.lastEnqueuedAt > this.inboxTtlMs) {
        this.unreadByConv.delete(convId);
        this.syncHookFlagsForConversation(convId);
      }
    }
  }

  private syncAllHookFlags(): void {
    const convs = new Set<string>();
    for (const t of this.tasks.values()) {
      if (t.owner_conversation_id) convs.add(t.owner_conversation_id);
    }
    for (const convId of this.unreadByConv.keys()) {
      convs.add(convId);
    }
    for (const convId of convs) {
      this.syncHookFlagsForConversation(convId);
    }
  }

  private syncHookFlagsForConversation(convId: string | null): void {
    if (!convId) return;
    try {
      fs.mkdirSync(this.hooksDir, { recursive: true, mode: 0o700 });
      const key = convHash(convId);
      const unreadPath = path.join(this.hooksDir, `unread-${key}.flag`);
      const activePath = path.join(this.hooksDir, `active-${key}.flag`);
      const hasUnread = (this.unreadByConv.get(convId)?.items.length ?? 0) > 0
        || this.countPendingQuestionsForConv(convId) > 0;
      const hasActive = this.getActiveTaskCountForConv(convId) > 0;
      if (hasUnread) {
        atomicWriteFile(unreadPath, '1\n', 0o600);
      } else {
        fs.rmSync(unreadPath, { force: true });
      }
      if (hasActive) {
        atomicWriteFile(activePath, '1\n', 0o600);
      } else {
        fs.rmSync(activePath, { force: true });
      }
    } catch {
      // fail-open
    }
  }

  private countPendingQuestionsForConv(convId: string): number {
    let count = 0;
    for (const entry of this.pendingQuestions.values()) {
      if (this.tasks.get(entry.meta.task_id)?.owner_conversation_id === convId) count += 1;
    }
    return count;
  }

  private getActiveTaskCountForConv(convId: string): number {
    let count = 0;
    for (const t of this.tasks.values()) {
      if (t.owner_conversation_id === convId && !isTerminalState(t.state)) {
        count += 1;
      }
    }
    return count;
  }

  private hasActiveTasks(): boolean {
    for (const t of this.tasks.values()) {
      if (!isTerminalState(t.state)) return true;
    }
    return false;
  }

  private resolveWindowKey(params: {
    windowTitleContains?: string;
    windowIndex?: number;
    observedTitle?: string | null;
    observedIndex?: number | null;
  }): string {
    if (params.windowTitleContains?.trim()) {
      return `title:${params.windowTitleContains.trim().toLowerCase()}`;
    }
    if (typeof params.windowIndex === 'number') {
      return `idx:${params.windowIndex}`;
    }
    if (typeof params.observedIndex === 'number') {
      return `idx:${params.observedIndex}`;
    }
    if (params.observedTitle) {
      return `title:${params.observedTitle.toLowerCase()}`;
    }
    return 'default';
  }

  private sendAxUnixSocket(rawBody: string, timeoutMs: number): Promise<AxIpcResponse | null> {
    if (!fs.existsSync(this.axSocketPath)) return Promise.resolve(null);
    return new Promise((resolve) => {
      const sock = net.createConnection({ path: this.axSocketPath });
      let settled = false;
      const chunks: Buffer[] = [];
      const finish = (value: AxIpcResponse | null) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        sock.destroy();
        resolve(value);
      };
      const timer = setTimeout(() => finish(null), timeoutMs);
      timer.unref?.();
      sock.once('error', () => finish(null));
      sock.once('connect', () => {
        sock.write(`${rawBody}\n`);
      });
      sock.on('data', (rawChunk) => {
        const chunk = Buffer.isBuffer(rawChunk) ? rawChunk : Buffer.from(rawChunk);
        chunks.push(chunk);
        if (chunk.indexOf(0x0a) !== -1) {
          try {
            const text = Buffer.concat(chunks).toString('utf8').split('\n', 1)[0];
            finish(JSON.parse(text) as AxIpcResponse);
          } catch {
            finish(null);
          }
        }
      });
      sock.once('end', () => {
        try {
          const text = Buffer.concat(chunks).toString('utf8').trim();
          finish(text ? (JSON.parse(text) as AxIpcResponse) : null);
        } catch {
          finish(null);
        }
      });
    });
  }

  private async sendAxIpc(payload: Record<string, unknown>, timeoutMs = this.axTimeoutMs): Promise<AxIpcResponse> {
    const reqId = `${Date.now().toString(36)}_${crypto.randomBytes(6).toString('hex')}`;
    const body = JSON.stringify({ id: reqId, token: this.tokenProvider(), ...payload });

    // Fast path: 0600 Unix domain socket (<0.2ms RTT, zero disk churn).
    const udsResp = await this.sendAxUnixSocket(body, timeoutMs);
    if (udsResp) return udsResp;

    // Fallback path: atomic file queue for legacy bridges or unit-test harnesses.
    this.ensureDirs();
    const filename = `${reqId}.json`;
    const tmpPath = path.join(this.axReqDir, `.${filename}.tmp`);
    const reqPath = path.join(this.axReqDir, filename);
    const resPath = path.join(this.axResDir, filename);

    fs.writeFileSync(tmpPath, body, { mode: 0o600 });
    fs.renameSync(tmpPath, reqPath);

    return new Promise<AxIpcResponse>((resolve) => {
      const deadline = Date.now() + timeoutMs;
      let done = false;
      const cleanup = () => {
        for (const p of [tmpPath, reqPath, resPath]) {
          try {
            fs.rmSync(p, { force: true });
          } catch {
            // ignore
          }
        }
      };
      const finish = (resp: AxIpcResponse) => {
        if (done) return;
        done = true;
        clearTimeout(timer);
        cleanup();
        resolve(resp);
      };
      let backoffMs = 15;
      let timer: ReturnType<typeof setTimeout>;
      const poll = () => {
        if (this.closed) {
          finish({ id: reqId, ok: false, error: 'daemon_closing' });
          return;
        }
        if (fs.existsSync(resPath)) {
          try {
            const parsed = JSON.parse(fs.readFileSync(resPath, 'utf8')) as AxIpcResponse;
            finish(parsed);
            return;
          } catch {
            // wait one tick
          }
        }
        if (Date.now() >= deadline) {
          finish({ id: reqId, ok: false, error: 'ax_dispatcher_timeout' });
          return;
        }
        backoffMs = Math.min(200, Math.round(backoffMs * 1.5));
        timer = setTimeout(poll, backoffMs);
        timer.unref?.();
      };
      timer = setTimeout(poll, backoffMs);
      timer.unref?.();
    });
  }

  public getConfig(): GeminiSupervisorConfig {
    const parsed = readJsonSafe<Partial<GeminiSupervisorConfig>>(this.configFile);
    return {
      default_model: normalizeModelName(parsed?.default_model, DEFAULT_GEMINI_SUPERVISOR_CONFIG.default_model),
      require_task_mode:
        typeof parsed?.require_task_mode === 'boolean'
          ? parsed.require_task_mode
          : DEFAULT_GEMINI_SUPERVISOR_CONFIG.require_task_mode,
      keep_display_awake_during_tasks:
        typeof parsed?.keep_display_awake_during_tasks === 'boolean'
          ? parsed.keep_display_awake_during_tasks
          : DEFAULT_GEMINI_SUPERVISOR_CONFIG.keep_display_awake_during_tasks,
      display_awake_grace_sec: normalizeGraceSec(
        parsed?.display_awake_grace_sec,
        DEFAULT_GEMINI_SUPERVISOR_CONFIG.display_awake_grace_sec,
      ),
    };
  }

  public updateConfig(params: {
    defaultModel?: string;
    requireTaskMode?: boolean;
    keepDisplayAwakeDuringTasks?: boolean;
    displayAwakeGraceSec?: number;
  }): GeminiSupervisorConfig {
    const current = this.getConfig();
    const next: GeminiSupervisorConfig = {
      default_model:
        params.defaultModel !== undefined
          ? normalizeModelName(params.defaultModel, current.default_model)
          : current.default_model,
      require_task_mode:
        typeof params.requireTaskMode === 'boolean'
          ? params.requireTaskMode
          : current.require_task_mode,
      keep_display_awake_during_tasks:
        typeof params.keepDisplayAwakeDuringTasks === 'boolean'
          ? params.keepDisplayAwakeDuringTasks
          : current.keep_display_awake_during_tasks,
      display_awake_grace_sec:
        params.displayAwakeGraceSec !== undefined
          ? normalizeGraceSec(params.displayAwakeGraceSec, current.display_awake_grace_sec)
          : current.display_awake_grace_sec,
    };
    this.ensureDirs();
    atomicWriteJson(this.configFile, next);
    this.syncDisplayAwakeAssertion({ immediateRelease: !next.keep_display_awake_during_tasks });
    return next;
  }

  private clearDisplayAwakeGraceTimer(): void {
    if (this.displayAwakeGraceTimer) {
      clearTimeout(this.displayAwakeGraceTimer);
      this.displayAwakeGraceTimer = null;
    }
  }

  private syncDisplayAwakeAssertion(options: { immediateRelease?: boolean } = {}): void {
    if (this.closed) {
      this.clearDisplayAwakeGraceTimer();
      this.displayAwakeDriver.release();
      return;
    }
    const cfg = this.getConfig();
    if (!cfg.keep_display_awake_during_tasks) {
      this.clearDisplayAwakeGraceTimer();
      this.displayAwakeDriver.release();
      return;
    }
    if (this.hasActiveTasks()) {
      this.clearDisplayAwakeGraceTimer();
      this.displayAwakeDriver.acquire('OPL Fleet Bridge: keep display awake during Gemini.app task');
      return;
    }
    if (options.immediateRelease || cfg.display_awake_grace_sec <= 0) {
      this.clearDisplayAwakeGraceTimer();
      this.displayAwakeDriver.release();
      return;
    }
    if (!this.displayAwakeGraceTimer && this.displayAwakeDriver.isHeld()) {
      this.displayAwakeGraceTimer = setTimeout(() => {
        this.displayAwakeGraceTimer = null;
        if (this.closed || !this.hasActiveTasks() || !this.getConfig().keep_display_awake_during_tasks) {
          this.displayAwakeDriver.release();
        }
      }, cfg.display_awake_grace_sec * 1000);
      this.displayAwakeGraceTimer.unref?.();
    }
  }

  public async inspect(options: { includeControls?: boolean } = {}): Promise<Record<string, unknown>> {
    const config = this.getConfig();
    const diskPermissions = readDiskPermissionsSnapshot(this.stateRoot);
    const resp = await this.sendAxIpc(
      {
        action: 'inspect',
        ...(options.includeControls ? { include_controls: true } : {}),
      },
      Math.min(this.axTimeoutMs, 10_000),
    );
    if (!resp.ok) {
      return {
        ax_dispatcher_online: false,
        display_awake_held: this.displayAwakeDriver.isHeld(),
        error: resp.error || 'ax_dispatcher_unavailable',
        config,
        disk_permissions: diskPermissions,
        windows: [],
      };
    }
    return {
      ax_dispatcher_online: true,
      display_awake_held: this.displayAwakeDriver.isHeld(),
      config,
      disk_permissions: diskPermissions,
      ...(resp.result || {}),
    };
  }

  public async startTask(params: {
    workdir: string;
    prompt: string;
    name?: string;
    ownerConversationId?: string | null;
    windowTitleContains?: string;
    windowIndex?: number;
    newChat?: boolean;
    allowCuaFallback?: boolean;
    model?: string;
    requireTaskMode?: boolean;
  }): Promise<Record<string, unknown>> {
    const cfg = this.getConfig();
    const requestedModel = normalizeModelName(params.model, cfg.default_model);
    const requireTaskMode =
      typeof params.requireTaskMode === 'boolean' ? params.requireTaskMode : cfg.require_task_mode;
    const workdir = path.resolve(params.workdir || process.cwd());
    if (!fs.existsSync(workdir)) {
      throw new Error(`workdir does not exist: ${workdir}`);
    }
    const prompt = String(params.prompt || '').trim();
    if (!prompt) {
      throw new Error('prompt is required');
    }

    return this.withAxDispatchLock(async () => {
      const requestedKey = this.resolveWindowKey({
        windowTitleContains: params.windowTitleContains,
        windowIndex: params.windowIndex,
      });
      if (!params.newChat) {
        const busyTaskId = this.activeTaskByWindowKey.get(requestedKey);
        if (busyTaskId) {
          const existing = this.tasks.get(busyTaskId);
          if (existing && !isTerminalState(existing.state)) {
            throw new Error(`Target Gemini.app window slot "${requestedKey}" is busy with active task ${busyTaskId}`);
          }
          this.activeTaskByWindowKey.delete(requestedKey);
        }
      }

      const taskId = `gem_${Date.now().toString(36)}_${crypto.randomBytes(3).toString('hex')}`;
      const name = (params.name || prompt.split('\n')[0] || taskId).trim().slice(0, 80);
      const turnSeq = 1;
      const { briefPath, resultPath, finalSummaryPath, shortTrigger } = prepareTurnArtifacts({
        tasksSandboxDir: this.tasksSandboxDir,
        taskId,
        name,
        workdir,
        turnSeq,
        prompt,
        hostExecPath: this.hostExecPath,
        requestedModel,
      });
      const nowIso = new Date().toISOString();
      const task: GeminiSupervisorTask = {
        id: taskId,
        name,
        workdir,
        owner_conversation_id: params.ownerConversationId || null,
        window_key: requestedKey,
        window_title: null,
        window_index: typeof params.windowIndex === 'number' ? params.windowIndex : null,
        window_title_filter: params.windowTitleContains?.trim() || null,
        backgrounded_in_window: false,
        model_label: null,
        state: 'dispatching',
        turn_seq: turnSeq,
        created_at: nowIso,
        updated_at: nowIso,
        last_activity_at: nowIso,
        last_progress: null,
        pending_request_id: null,
        turns: [
          {
            turn_seq: turnSeq,
            prompt_preview: clipText(prompt, 240).text,
            brief_path: briefPath,
            result_path: resultPath,
            final_summary_path: finalSummaryPath,
            status: 'dispatching',
            started_at: nowIso,
            finished_at: null,
            summary: null,
            error: null,
            git_summary: null,
            dispatch_meta: null,
          },
        ],
      };

      const dispatchResp = await this.dispatchTriggerWithFallback({
        shortTrigger,
        windowTitleContains: params.windowTitleContains,
        windowIndex: params.windowIndex,
        newChat: Boolean(params.newChat),
        allowCuaFallback: Boolean(params.allowCuaFallback),
        model: requestedModel,
        requireTaskMode,
      });

      if (!dispatchResp.ok) {
        const failIso = new Date().toISOString();
        task.state = 'failed';
        task.updated_at = failIso;
        task.turns[0].status = 'failed';
        task.turns[0].finished_at = failIso;
        task.turns[0].error = dispatchResp.error || 'dispatch_failed';
        task.turns[0].dispatch_meta = dispatchResp.result ?? null;
        this.tasks.set(taskId, task);
        this.persistTasks();
        const err = new Error(dispatchResp.error || 'dispatch_failed') as Error & { diagnostic?: unknown };
        err.diagnostic = dispatchResp.result ?? null;
        throw err;
      }

      const resObj = dispatchResp.result || {};
      const observedIdx = typeof resObj.window_index === 'number' ? resObj.window_index : null;
      const observedTitle = typeof resObj.window_title === 'string' ? resObj.window_title : null;
      const finalWindowKey = this.resolveWindowKey({
        windowTitleContains: params.windowTitleContains,
        windowIndex: params.windowIndex,
        observedIndex: observedIdx,
        observedTitle,
      });
      const prevByFinal = this.activeTaskByWindowKey.get(finalWindowKey);
      if (prevByFinal && prevByFinal !== taskId) {
        const prevTask = this.tasks.get(prevByFinal);
        if (prevTask && !isTerminalState(prevTask.state)) {
          if (!params.newChat) {
            throw new Error(`Resolved Gemini.app window "${finalWindowKey}" already occupied by ${prevByFinal}`);
          }
          prevTask.backgrounded_in_window = true;
          prevTask.updated_at = new Date().toISOString();
          this.idleTickCounts.delete(prevTask.id);
        }
      }

      task.state = 'running';
      task.window_key = finalWindowKey;
      task.window_index = observedIdx;
      task.window_title = observedTitle;
      task.backgrounded_in_window = false;
      task.model_label = typeof resObj.model_label === 'string' ? resObj.model_label : null;
      task.updated_at = new Date().toISOString();
      task.last_activity_at = task.updated_at;
      task.turns[0].status = 'running';
      task.turns[0].dispatch_meta = resObj;
      this.tasks.set(taskId, task);
      this.activeTaskByWindowKey.set(finalWindowKey, taskId);
      this.idleTickCounts.delete(taskId);
      this.screenLockWarnedTaskIds.delete(taskId);

      const startEvent = this.recordEvent(task, 'turn_started', `Dispatched ${name} to Gemini.app`);
      this.persistTasks();
      this.ensureWatchdog();
      this.syncDisplayAwakeAssertion();

      try {
        matrixBus.startPane({
          paneId: `gemini:${taskId}:t${turnSeq}`,
          executedOn: 'local-gemini-app',
          routeChannel: 'ax-dispatcher',
          originCarrier: 'antigravity',
          originContext: task.owner_conversation_id,
          taskCategory: 'agent',
          commandSummary: `[gemini-app] ${name}`,
          initialLines: [`brief: ${briefPath}`],
        });
      } catch {
        // fail-open telemetry
      }

      return {
        task_id: taskId,
        turn_seq: turnSeq,
        state: task.state,
        cursor: startEvent.cursor,
        window_key: task.window_key,
        window_index: task.window_index,
        window_title: task.window_title,
        backgrounded_in_window: false,
        model_label: task.model_label,
        brief_path: briefPath,
        dispatch: resObj,
      };
    });
  }

  public async sendFollowUp(params: {
    taskId: string;
    prompt: string;
    ownerConversationId?: string | null;
    allowCuaFallback?: boolean;
  }): Promise<Record<string, unknown>> {
    const task = this.requireTask(params.taskId);
    if (!isTerminalState(task.state)) {
      throw new Error(`Task ${task.id} is still ${task.state}; wait or interrupt before sending a follow-up turn`);
    }
    const prompt = String(params.prompt || '').trim();
    if (!prompt) {
      throw new Error('prompt is required');
    }
    if (params.ownerConversationId) {
      task.owner_conversation_id = params.ownerConversationId;
    }

    return this.withAxDispatchLock(async () => {
      const busyId = this.activeTaskByWindowKey.get(task.window_key);
      if (busyId && busyId !== task.id) {
        const other = this.tasks.get(busyId);
        if (other && !isTerminalState(other.state)) {
          throw new Error(`Window slot "${task.window_key}" is busy with task ${busyId}`);
        }
      }

      const nextTurn = task.turn_seq + 1;
      const { briefPath, resultPath, finalSummaryPath, shortTrigger } = prepareTurnArtifacts({
        tasksSandboxDir: this.tasksSandboxDir,
        taskId: task.id,
        name: task.name,
        workdir: task.workdir,
        turnSeq: nextTurn,
        prompt,
        hostExecPath: this.hostExecPath,
      });
      const dispatchResp = await this.dispatchTriggerWithFallback({
        shortTrigger,
        windowTitleContains: task.window_title_filter ?? task.window_title ?? undefined,
        windowIndex: task.window_index ?? undefined,
        newChat: false,
        allowCuaFallback: Boolean(params.allowCuaFallback),
      });

      if (!dispatchResp.ok) {
        const err = new Error(dispatchResp.error || 'dispatch_failed') as Error & { diagnostic?: unknown };
        err.diagnostic = dispatchResp.result ?? null;
        throw err;
      }

      const nowIso = new Date().toISOString();
      task.turn_seq = nextTurn;
      task.state = 'running';
      task.backgrounded_in_window = false;
      task.updated_at = nowIso;
      task.last_activity_at = nowIso;
      task.last_progress = null;
      task.pending_request_id = null;
      task.turns.push({
        turn_seq: nextTurn,
        prompt_preview: clipText(prompt, 240).text,
        brief_path: briefPath,
        result_path: resultPath,
        final_summary_path: finalSummaryPath,
        status: 'running',
        started_at: nowIso,
        finished_at: null,
        summary: null,
        error: null,
        git_summary: null,
        dispatch_meta: dispatchResp.result ?? null,
      });
      this.activeTaskByWindowKey.set(task.window_key, task.id);
      this.idleTickCounts.delete(task.id);
      this.screenLockWarnedTaskIds.delete(task.id);
      const ev = this.recordEvent(task, 'turn_started', `Dispatched follow-up turn ${nextTurn}`);
      this.persistTasks();
      this.ensureWatchdog();
      this.syncDisplayAwakeAssertion();

      return {
        task_id: task.id,
        turn_seq: nextTurn,
        state: task.state,
        cursor: ev.cursor,
        brief_path: briefPath,
        dispatch: dispatchResp.result ?? null,
      };
    });
  }

  private async dispatchTriggerWithFallback(params: {
    shortTrigger: string;
    windowTitleContains?: string;
    windowIndex?: number;
    newChat: boolean;
    allowCuaFallback: boolean;
    model?: string;
    requireTaskMode?: boolean;
  }): Promise<AxIpcResponse> {
    const primary = await this.sendAxIpc({
      action: 'dispatch_prompt',
      prompt: params.shortTrigger,
      ...buildWindowFilter(params.windowTitleContains, params.windowIndex),
      new_chat: params.newChat,
      require_idle: true,
      ...(params.model ? { model: params.model } : {}),
      require_task_mode: params.requireTaskMode !== false,
    });

    if (primary.ok || primary.error !== 'ax_write_unverified' || !params.allowCuaFallback) {
      return primary;
    }

    // Tier-2 fallback hook: keep diagnostics clean and fail-closed unless a cua-driver offscreen
    // implementation is explicitly available and succeeds without stealing focus.
    const cuaAvailable = this.desktopBridge?.getStatus?.()?.backend?.kind === 'cua';
    return {
      id: primary.id ?? null,
      ok: false,
      error: 'ax_write_unverified',
      result: {
        ...(primary.result || {}),
        cua_fallback_available: cuaAvailable,
        cua_fallback_attempted: false,
      },
    };
  }

  public async handleCallback(params: {
    taskId: string;
    turnSeq?: number;
    kind: 'progress' | 'question' | 'completed' | 'failed';
    message?: string;
    summaryFile?: string;
    waitReply?: boolean;
    timeoutSec?: number;
  }): Promise<Record<string, unknown>> {
    const task = this.requireTask(params.taskId);
    const turnSeq = typeof params.turnSeq === 'number' && Number.isInteger(params.turnSeq)
      ? params.turnSeq
      : task.turn_seq;
    const turn = task.turns.find((t) => t.turn_seq === turnSeq);
    if (!turn) {
      throw new Error(`Turn ${turnSeq} not found for task ${task.id}`);
    }
    if (turnSeq !== task.turn_seq || isTerminalState(task.state)) {
      return {
        accepted: false,
        ignored_reason: turnSeq !== task.turn_seq ? 'stale_turn' : 'already_terminal',
        state: task.state,
        turn_seq: task.turn_seq,
      };
    }

    const nowIso = new Date().toISOString();
    task.updated_at = nowIso;
    task.last_activity_at = nowIso;
    this.idleTickCounts.delete(task.id);

    let fullText = String(params.message || '');
    if (params.summaryFile && typeof params.summaryFile === 'string') {
      try {
        fullText = fs.readFileSync(params.summaryFile, 'utf8');
      } catch (err) {
        if (!fullText) {
          fullText = `[failed to read summary_file: ${err instanceof Error ? err.message : String(err)}]`;
        }
      }
    }

    if (params.kind === 'progress') {
      task.last_progress = clipText(fullText, 500).text;
      this.recordEvent(task, 'supervisor_message', fullText);
      this.persistTasks();
      return { accepted: true, state: task.state, turn_seq: task.turn_seq };
    }

    if (params.kind === 'question') {
      const reqId = `greq_${Date.now().toString(36)}_${crypto.randomBytes(3).toString('hex')}`;
      task.state = 'awaiting_supervisor';
      task.pending_request_id = reqId;
      turn.status = 'awaiting_supervisor';
      const meta: GeminiPendingQuestion = {
        req_id: reqId,
        task_id: task.id,
        turn_seq: task.turn_seq,
        message: clipText(fullText, MAX_EVENT_MESSAGE_CHARS).text,
        created_at: nowIso,
      };
      if (!params.waitReply) {
        this.recordEvent(task, 'supervisor_question', fullText, { req_id: reqId });
        this.persistTasks();
        return { accepted: true, req_id: reqId, state: task.state };
      }

      const waitMs = Math.max(5_000, Math.min((params.timeoutSec || 3600) * 1000, 86_400_000));
      const answerPromise = new Promise<string>((resolve) => {
        const timer = setTimeout(() => {
          this.pendingQuestions.delete(reqId);
          if (task.pending_request_id === reqId && task.state === 'awaiting_supervisor') {
            task.pending_request_id = null;
            task.state = 'running';
            turn.status = 'running';
            this.persistTasks();
          }
          resolve('[TIMEOUT: supervisor did not reply in time]');
        }, waitMs);
        timer.unref?.();
        this.pendingQuestions.set(reqId, { meta, resolve, timer });
      });
      this.recordEvent(task, 'supervisor_question', fullText, { req_id: reqId });
      this.persistTasks();
      const answer = await answerPromise;
      return { accepted: true, req_id: reqId, answer };
    }

    // Terminal callbacks: completed | failed
    const gitSummary = collectGitSummary(task.workdir);
    const terminalState: GeminiSupervisorTaskState = params.kind === 'completed' ? 'completed' : 'failed';
    turn.status = terminalState;
    turn.finished_at = nowIso;
    turn.summary = fullText;
    turn.error = params.kind === 'failed' ? clipText(fullText, 1000).text : null;
    turn.git_summary = gitSummary;
    atomicWriteJson(turn.result_path, {
      task_id: task.id,
      name: task.name,
      workdir: task.workdir,
      turn_seq: turn.turn_seq,
      status: terminalState,
      started_at: turn.started_at,
      finished_at: nowIso,
      summary: fullText,
      error: turn.error,
      git_summary: gitSummary,
    });

    this.sealTaskTerminal(task, terminalState, fullText, {
      git_summary: gitSummary,
      result_path: turn.result_path,
    });
    return {
      accepted: true,
      task_id: task.id,
      turn_seq: task.turn_seq,
      state: terminalState,
      result_path: turn.result_path,
      git_summary: gitSummary,
    };
  }

  private sealTaskTerminal(
    task: GeminiSupervisorTask,
    terminalState: Extract<GeminiSupervisorTaskState, 'completed' | 'failed' | 'interrupted' | 'idle_without_receipt'>,
    message: string,
    extra: Partial<Pick<GeminiSupervisorEvent, 'git_summary' | 'recent_text_tail' | 'result_path'>> = {},
  ): GeminiSupervisorEvent {
    const nowIso = new Date().toISOString();
    task.state = terminalState;
    task.updated_at = nowIso;
    task.last_activity_at = nowIso;
    const currentTurn = task.turns[task.turns.length - 1];
    if (currentTurn && !currentTurn.finished_at) {
      currentTurn.status = terminalState;
      currentTurn.finished_at = nowIso;
      if (terminalState === 'completed') currentTurn.summary = message;
      else currentTurn.error = message;
    }

    if (task.pending_request_id) {
      const pending = this.pendingQuestions.get(task.pending_request_id);
      if (pending) {
        clearTimeout(pending.timer);
        this.pendingQuestions.delete(task.pending_request_id);
        pending.resolve(`[TASK_${terminalState.toUpperCase()}]`);
      }
      task.pending_request_id = null;
    }

    if (this.activeTaskByWindowKey.get(task.window_key) === task.id) {
      this.activeTaskByWindowKey.delete(task.window_key);
    }
    this.idleTickCounts.delete(task.id);
    this.screenLockWarnedTaskIds.delete(task.id);

    const kindMap: Record<typeof terminalState, GeminiSupervisorEventKind> = {
      completed: 'turn_completed',
      failed: 'turn_failed',
      interrupted: 'turn_interrupted',
      idle_without_receipt: 'idle_without_receipt',
    };
    const ev = this.recordEvent(task, kindMap[terminalState], message, extra);
    this.persistTasks();

    try {
      matrixBus.completePane({
        paneId: `gemini:${task.id}:t${task.turn_seq}`,
        status: terminalState === 'completed' ? 'completed' : terminalState === 'interrupted' ? 'cancelled' : 'failed',
        exitCode: terminalState === 'completed' ? 0 : 1,
        finishedAt: nowIso,
      });
    } catch {
      // fail-open telemetry
    }

    if (!this.hasActiveTasks() && this.watchdogTimer) {
      clearInterval(this.watchdogTimer);
      this.watchdogTimer = null;
    }
    this.syncDisplayAwakeAssertion();
    return ev;
  }

  public respondToQuestion(params: { reqId: string; answer: string }): Record<string, unknown> {
    const entry = this.pendingQuestions.get(params.reqId);
    if (!entry) {
      throw new Error(`Pending question not found or expired: ${params.reqId}`);
    }
    clearTimeout(entry.timer);
    this.pendingQuestions.delete(params.reqId);
    const task = this.tasks.get(entry.meta.task_id);
    if (task) {
      task.pending_request_id = null;
      if (task.state === 'awaiting_supervisor') {
        task.state = 'running';
        const turn = task.turns[task.turns.length - 1];
        if (turn && turn.turn_seq === entry.meta.turn_seq) {
          turn.status = 'running';
        }
      }
      task.updated_at = new Date().toISOString();
      this.syncHookFlagsForConversation(task.owner_conversation_id);
      this.persistTasks();
    }
    const answerText = String(params.answer ?? '');
    entry.resolve(answerText);
    return {
      ok: true,
      req_id: params.reqId,
      task_id: entry.meta.task_id,
      turn_seq: entry.meta.turn_seq,
    };
  }

  public async interruptTask(taskId: string): Promise<Record<string, unknown>> {
    const task = this.requireTask(taskId);
    if (isTerminalState(task.state)) {
      return { ok: true, already_terminal: true, state: task.state };
    }
    const isBackgrounded =
      task.backgrounded_in_window === true ||
      (Boolean(task.window_key) && this.activeTaskByWindowKey.get(task.window_key) !== task.id);
    let axInterruptOk = false;
    let axInterruptError: string | null = null;
    if (!isBackgrounded) {
      const axResp = await this.sendAxIpc({
        action: 'interrupt',
        ...buildWindowFilter(task.window_title_filter, task.window_index),
      }, 10_000);
      axInterruptOk = axResp.ok;
      axInterruptError = axResp.error ?? null;
    }
    const gitSummary = collectGitSummary(task.workdir);
    const ev = this.sealTaskTerminal(task, 'interrupted', 'Interrupted by supervisor', {
      git_summary: gitSummary,
    });
    return {
      ok: true,
      task_id: task.id,
      state: task.state,
      cursor: ev.cursor,
      ax_interrupt_ok: axInterruptOk,
      ax_interrupt_error: axInterruptError,
      ...(isBackgrounded ? { ax_interrupt_skipped_reason: 'backgrounded_in_window' } : {}),
    };
  }

  public getTaskStatus(taskId: string): Record<string, unknown> {
    const task = this.requireTask(taskId);
    const latestTurn = task.turns[task.turns.length - 1];
    return {
      task_id: task.id,
      name: task.name,
      workdir: task.workdir,
      state: task.state,
      turn_seq: task.turn_seq,
      window_key: task.window_key,
      window_index: task.window_index,
      window_title: task.window_title,
      backgrounded_in_window: Boolean(task.backgrounded_in_window),
      model_label: task.model_label,
      owner_conversation_id: task.owner_conversation_id,
      last_progress: task.last_progress,
      pending_request_id: task.pending_request_id,
      created_at: task.created_at,
      updated_at: task.updated_at,
      last_activity_at: task.last_activity_at,
      latest_turn: latestTurn,
      cursor: this.getCurrentCursor(),
    };
  }

  public listTasks(limit = 20): Record<string, unknown> {
    const max = Math.max(1, Math.min(limit, 100));
    const list = Array.from(this.tasks.values())
      .sort((a, b) => b.updated_at.localeCompare(a.updated_at))
      .slice(0, max)
      .map((t) => ({
        task_id: t.id,
        name: t.name,
        workdir: t.workdir,
        state: t.state,
        turn_seq: t.turn_seq,
        window_title: t.window_title,
        backgrounded_in_window: Boolean(t.backgrounded_in_window),
        model_label: t.model_label,
        pending_request_id: t.pending_request_id,
        updated_at: t.updated_at,
      }));
    return { tasks: list, cursor: this.getCurrentCursor() };
  }

  public getResult(params: {
    taskId: string;
    turnSeq?: number;
    offset?: number;
    limit?: number;
  }): Record<string, unknown> {
    const task = this.requireTask(params.taskId);
    const turnSeq = typeof params.turnSeq === 'number' ? params.turnSeq : task.turn_seq;
    const turn = task.turns.find((t) => t.turn_seq === turnSeq);
    if (!turn) throw new Error(`Turn ${turnSeq} not found for task ${task.id}`);
    const fullText = String(turn.summary ?? turn.error ?? '');
    const codePoints = Array.from(fullText);
    const offset = Math.max(0, params.offset ?? 0);
    const limit = Math.max(1, Math.min(params.limit ?? DEFAULT_RESULT_LIMIT, MAX_RESULT_LIMIT));
    const slice = codePoints.slice(offset, offset + limit).join('');
    const nextOffset = offset + slice.length;
    return {
      task_id: task.id,
      turn_seq: turn.turn_seq,
      status: turn.status,
      result_path: turn.result_path,
      git_summary: turn.git_summary,
      offset,
      limit,
      total_chars: codePoints.length,
      has_more: offset + limit < codePoints.length,
      next_offset: nextOffset,
      text: slice,
    };
  }

  public getInbox(params: { conversationId?: string | null; ack?: boolean }): Record<string, unknown> {
    this.evictExpiredInbox();
    const convId = params.conversationId || null;
    const items: GeminiSupervisorEvent[] = [];
    if (convId) {
      const bucket = this.unreadByConv.get(convId);
      if (bucket) {
        items.push(...bucket.items);
        if (params.ack !== false) {
          this.unreadByConv.delete(convId);
        }
      }
      this.syncHookFlagsForConversation(convId);
    } else {
      for (const [k, bucket] of this.unreadByConv.entries()) {
        items.push(...bucket.items);
        if (params.ack !== false) {
          this.unreadByConv.delete(k);
          this.syncHookFlagsForConversation(k);
        }
      }
    }
    const pending = Array.from(this.pendingQuestions.values())
      .filter((entry) => !convId || this.tasks.get(entry.meta.task_id)?.owner_conversation_id === convId)
      .map((entry) => entry.meta);
    return {
      items,
      pending_requests: pending,
      cursor: this.getCurrentCursor(),
    };
  }

  public pollHook(params: {
    conversationId: string;
    hookEventName: 'PreInvocation' | 'Stop';
    fullyIdle?: boolean;
  }): Record<string, unknown> {
    this.evictExpiredInbox();
    const convId = String(params.conversationId || '').trim();
    if (!convId) return { action: 'none' };
    const unreadCount = this.unreadByConv.get(convId)?.items.length ?? 0;
    const pendingCount = this.countPendingQuestionsForConv(convId);
    const activeCount = this.getActiveTaskCountForConv(convId);

    if (params.hookEventName === 'PreInvocation') {
      if (unreadCount > 0 || pendingCount > 0) {
        return {
          action: 'inject',
          unread: unreadCount,
          pending: pendingCount,
          running: activeCount,
        };
      }
      return { action: 'none' };
    }

    if (unreadCount > 0 || pendingCount > 0) {
      return {
        action: 'stop_continue_inbox',
        unread: unreadCount,
        pending: pendingCount,
        running: activeCount,
      };
    }
    if (activeCount > 0 && params.fullyIdle === true) {
      const now = Date.now();
      const last = this.lastStopReminderByConv.get(convId) ?? 0;
      if (now - last > 30_000) {
        this.lastStopReminderByConv.set(convId, now);
        return { action: 'stop_continue_wait', running: activeCount };
      }
    }
    return { action: 'none' };
  }

  public async waitForTask(params: {
    taskId: string;
    afterCursor?: string | null;
    events?: 'critical' | 'milestone';
    timeoutSec?: number;
    stallTimeoutSec?: number;
  }): Promise<Record<string, unknown>> {
    const task = this.requireTask(params.taskId);
    const eventFilter = params.events === 'milestone' ? 'milestone' : 'critical';

    const matchesFilter = (ev: GeminiSupervisorEvent): boolean => {
      if (ev.task_id !== task.id) return false;
      if (ev.kind === 'turn_started') return false;
      if (eventFilter === 'critical' && ev.kind === 'supervisor_message') return false;
      return true;
    };

    const parsedCursor = this.parseCursor(params.afterCursor);
    if (params.afterCursor && (!parsedCursor || parsedCursor.instanceId !== this.instanceId)) {
      return {
        wakeup: 'cursor_gap',
        task_id: task.id,
        state: task.state,
        next_cursor: this.getCurrentCursor(),
        note: 'Daemon instance changed or cursor invalid; inspect status/result.',
      };
    }

    const sinceSeq = parsedCursor?.seq ?? 0;
    if (parsedCursor && this.events.length > 0 && parsedCursor.seq < this.events[0].seq - 1) {
      return {
        wakeup: 'cursor_gap',
        task_id: task.id,
        state: task.state,
        next_cursor: this.getCurrentCursor(),
        note: 'Event ring buffer rotated; inspect status/result.',
      };
    }

    const backlog = this.events.find((ev) => ev.seq > sinceSeq && matchesFilter(ev));
    if (backlog) {
      return this.formatWaitWakeup(task, backlog);
    }

    if (isTerminalState(task.state)) {
      const latestTurn = task.turns[task.turns.length - 1];
      return {
        wakeup:
          task.state === 'completed'
            ? 'turn_completed'
            : task.state === 'interrupted'
              ? 'turn_interrupted'
              : task.state === 'idle_without_receipt'
                ? 'idle_without_receipt'
                : 'turn_failed',
        task_id: task.id,
        turn_seq: task.turn_seq,
        state: task.state,
        message: clipText(latestTurn?.summary ?? latestTurn?.error ?? '', MAX_EVENT_MESSAGE_CHARS).text,
        git_summary: latestTurn?.git_summary ?? null,
        result_path: latestTurn?.result_path ?? null,
        next_cursor: this.getCurrentCursor(),
      };
    }

    return new Promise<Record<string, unknown>>((resolve) => {
      let done = false;
      let maxTimer: ReturnType<typeof setTimeout> | null = null;
      let stallTimer: ReturnType<typeof setTimeout> | null = null;

      const cleanup = () => {
        this.emitter.off('event', onEvent);
        if (maxTimer) clearTimeout(maxTimer);
        if (stallTimer) clearTimeout(stallTimer);
      };

      const finish = (payload: Record<string, unknown>) => {
        if (done) return;
        done = true;
        cleanup();
        resolve(payload);
      };

      const onEvent = (ev: GeminiSupervisorEvent) => {
        if (ev.task_id === task.id && stallTimer && (params.stallTimeoutSec ?? 0) > 0) {
          clearTimeout(stallTimer);
          stallTimer = setTimeout(onStallTimeout, (params.stallTimeoutSec ?? 0) * 1000);
          stallTimer.unref?.();
        }
        if (matchesFilter(ev)) {
          finish(this.formatWaitWakeup(task, ev));
        }
      };

      const onStallTimeout = () => {
        finish({
          wakeup: 'timeout',
          timeout_reason: 'stall',
          task_id: task.id,
          turn_seq: task.turn_seq,
          state: task.state,
          next_cursor: this.getCurrentCursor(),
        });
      };

      this.emitter.on('event', onEvent);

      if (typeof params.timeoutSec === 'number' && params.timeoutSec > 0) {
        maxTimer = setTimeout(() => {
          finish({
            wakeup: 'timeout',
            timeout_reason: 'max_wait',
            task_id: task.id,
            turn_seq: task.turn_seq,
            state: task.state,
            next_cursor: this.getCurrentCursor(),
          });
        }, params.timeoutSec * 1000);
        maxTimer.unref?.();
      }
      if (typeof params.stallTimeoutSec === 'number' && params.stallTimeoutSec > 0) {
        stallTimer = setTimeout(onStallTimeout, params.stallTimeoutSec * 1000);
        stallTimer.unref?.();
      }
    });
  }

  private formatWaitWakeup(task: GeminiSupervisorTask, ev: GeminiSupervisorEvent): Record<string, unknown> {
    const requests = ev.req_id ? [this.pendingQuestions.get(ev.req_id)?.meta].filter(Boolean) : [];
    return {
      wakeup: ev.kind,
      task_id: task.id,
      turn_seq: ev.turn_seq,
      state: task.state,
      message: ev.message,
      truncated: ev.truncated ?? false,
      requests,
      git_summary: ev.git_summary ?? null,
      recent_text_tail: ev.recent_text_tail ?? null,
      result_path: ev.result_path ?? null,
      next_cursor: ev.cursor,
    };
  }

  private ensureWatchdog(): void {
    if (this.watchdogTimer || this.closed || this.watchdogIntervalMs <= 0) return;
    this.watchdogTimer = setInterval(() => {
      void this.runWatchdogCycle();
    }, this.watchdogIntervalMs);
    this.watchdogTimer.unref?.();
  }

  public async runWatchdogCycle(): Promise<void> {
    if (this.closed || this.watchdogInFlight) return;
    const runningTasks = Array.from(this.tasks.values()).filter((t) => t.state === 'running');
    if (runningTasks.length === 0) return;
    this.watchdogInFlight = true;
    try {
      const now = Date.now();
      for (const task of runningTasks) {
        if (this.closed || task.state !== 'running') continue;
        if (
          task.backgrounded_in_window === true ||
          (Boolean(task.window_key) && this.activeTaskByWindowKey.get(task.window_key) !== task.id)
        ) {
          this.idleTickCounts.delete(task.id);
          continue;
        }
        const turnStartedMs = Date.parse(task.turns[task.turns.length - 1]?.started_at || task.updated_at);
        if (Number.isFinite(turnStartedMs) && now - turnStartedMs < this.dispatchGraceMs) {
          continue;
        }
        const check = await this.sendAxIpc(
          { action: 'check_idle', ...buildWindowFilter(task.window_title_filter, task.window_index) },
          5000,
        );
        const reportedLocked = check.result?.screen_locked === true;
        if (!check.ok || !check.result) {
          if (reportedLocked || this.isScreenLockedFn()) {
            this.handleWatchdogScreenLocked(task);
          }
          continue;
        }
        const stopFound = check.result.stop_button_found === true;
        if (reportedLocked || (!stopFound && this.isScreenLockedFn())) {
          this.handleWatchdogScreenLocked(task);
          continue;
        }
        this.screenLockWarnedTaskIds.delete(task.id);
        if (stopFound) {
          this.idleTickCounts.delete(task.id);
          continue;
        }
        const ticks = (this.idleTickCounts.get(task.id) ?? 0) + 1;
        this.idleTickCounts.set(task.id, ticks);
        if (ticks >= this.idleConfirmTicks && task.state === 'running') {
          const tail = typeof check.result.recent_text_tail === 'string' ? check.result.recent_text_tail : '';
          const gitSummary = collectGitSummary(task.workdir);
          const turn = task.turns[task.turns.length - 1];
          if (turn) {
            turn.git_summary = gitSummary;
            turn.summary = tail || null;
          }
          this.sealTaskTerminal(
            task,
            'idle_without_receipt',
            'Gemini.app window returned idle without calling --gemini-event completed/failed callback.',
            { git_summary: gitSummary, recent_text_tail: tail },
          );
        }
      }
    } finally {
      this.watchdogInFlight = false;
    }
  }

  private handleWatchdogScreenLocked(task: GeminiSupervisorTask): void {
    this.idleTickCounts.delete(task.id);
    if (!this.screenLockWarnedTaskIds.has(task.id)) {
      this.screenLockWarnedTaskIds.add(task.id);
      this.recordEvent(
        task,
        'watchdog_warning',
        'macOS screen is locked; pausing AX idle detection while background task continues.',
      );
    }
  }

  public shutdown(): void {
    this.closed = true;
    this.clearDisplayAwakeGraceTimer();
    this.displayAwakeDriver.release();
    if (this.watchdogTimer) {
      clearInterval(this.watchdogTimer);
      this.watchdogTimer = null;
    }
    for (const [reqId, entry] of this.pendingQuestions.entries()) {
      clearTimeout(entry.timer);
      entry.resolve('[DAEMON_SHUTDOWN]');
      this.pendingQuestions.delete(reqId);
    }
    this.emitter.removeAllListeners();
  }
}
