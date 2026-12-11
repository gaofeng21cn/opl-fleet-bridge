import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync, spawn } from 'node:child_process';
import type { ChildProcess } from 'node:child_process';
import { resolveBackendCommand, resolveExecutable } from './backends.ts';
import { resolveBackendGatewayOverrides } from './gateway-env.ts';
import { matrixBus } from './matrix-bus.ts';
import { classifyTaskCategory, extractFailureExcerpt } from './task-telemetry.ts';
import {
  CodexAppServerClient,
  formatThreadUri,
  normalizeThreadId,
} from './codex-app-server.ts';
import type {
  InterruptThreadOptions,
  ListThreadsOptions,
  ManageThreadOptions,
  ReadThreadOptions,
  SteerThreadOptions,
} from './codex-app-server.ts';

const DEFAULT_STATE_ROOT = process.env.OPL_BRIDGE_STATE_DIR || '/tmp/opl-gemini-companion';
const TAIL_MAX_BYTES = 64 * 1024;
const DEFAULT_MAX_CONCURRENT = 32;
const DEFAULT_MAX_HISTORY = 200;
const DEFAULT_CODEX_IDLE_TIMEOUT_MS = 120_000;
const DEFAULT_MAX_LOG_BYTES = 10 * 1024 * 1024;
const DEFAULT_JOB_TIMEOUT_SEC = 0;
const MAX_JOB_TIMEOUT_SEC = 86_400;

export interface GitSummary {
  status_short: string;
  diff_stat: string;
}

export type JobStatus = 'running' | 'completed' | 'failed' | 'cancelled' | 'timed_out' | 'interrupted';

export interface JobRecord {
  id: string;
  backend: string;
  transport: 'codex_app_server' | 'cli_subprocess';
  workdir: string;
  prompt_preview: string;
  sandbox: string | null;
  model: string | null;
  reasoning_effort: string | null;
  profile: string | null;
  thread_id: string | null;
  thread_uri: string | null;
  turn_id: string | null;
  status: JobStatus;
  pid: number | null;
  exit_code: number | null;
  signal: NodeJS.Signals | null;
  started_at: string;
  finished_at: string | null;
  timeout_sec?: number | null;
  auto_archive?: boolean;
  thread_archived?: boolean;
  log_path: string;
  meta_path: string;
  git_summary: GitSummary | null;
  error: string | null;
}

export interface JobPublicView {
  id: string;
  backend: string;
  transport: string;
  status: JobStatus;
  workdir: string;
  sandbox: string | null;
  model: string | null;
  reasoning_effort: string | null;
  thread_id: string | null;
  thread_uri: string | null;
  turn_id: string | null;
  pid: number | null;
  exit_code: number | null;
  elapsed_sec: number;
  idle_sec: number;
  log_bytes: number;
  timeout_sec: number | null;
  auto_archive?: boolean;
  thread_archived?: boolean;
  started_at: string;
  finished_at: string | null;
  git_summary: GitSummary | null;
  error: string | null;
  note?: string;
}

export interface StartJobOptions {
  backend: string;
  workdir: string;
  prompt: string;
  sandbox?: string;
  model?: string;
  reasoningEffort?: string;
  threadId?: string;
  profile?: string;
  extraArgs?: string[];
  timeoutSec?: number;
  autoArchive?: boolean;
}

export interface JobOutputResult {
  id: string;
  status: JobStatus;
  thread_id: string | null;
  thread_uri: string | null;
  turn_id: string | null;
  log_path: string;
  output: string;
  git_summary?: GitSummary | null;
}

interface AppServerRunnerState {
  client: CodexAppServerClient;
  interrupt: (() => Promise<void>) | null;
  interruptRequested: boolean;
}

function envPositiveInt(name: string, fallback: number): number {
  const raw = Number(process.env[name]);
  return Number.isInteger(raw) && raw > 0 ? raw : fallback;
}

function envNonNegativeInt(name: string, fallback: number): number {
  const raw = process.env[name];
  if (raw === undefined || raw === '') return fallback;
  const num = Number(raw);
  return Number.isInteger(num) && num >= 0 ? num : fallback;
}

function envBool(name: string, fallback: boolean): boolean {
  const raw = process.env[name];
  if (raw === undefined || raw === '') return fallback;
  const normalized = raw.trim().toLowerCase();
  if (normalized === '0' || normalized === 'false' || normalized === 'no' || normalized === 'off') {
    return false;
  }
  if (normalized === '1' || normalized === 'true' || normalized === 'yes' || normalized === 'on') {
    return true;
  }
  return fallback;
}

function resolveEffectiveAutoArchive(
  useCodexAppServer: boolean,
  normalizedThreadId: string | null,
  autoArchive?: boolean,
): boolean {
  if (!useCodexAppServer) return false;
  if (typeof autoArchive === 'boolean') return autoArchive;
  if (normalizedThreadId) return false;
  return envBool('OPL_CODEX_AUTO_ARCHIVE', true);
}

function resolveEffectiveTimeoutSec(timeoutSec?: number): number | null {
  if (timeoutSec === undefined || timeoutSec === null) {
    const def = envNonNegativeInt('OPL_BRIDGE_DEFAULT_TIMEOUT_SEC', DEFAULT_JOB_TIMEOUT_SEC);
    return def > 0 ? Math.max(5, Math.min(def, MAX_JOB_TIMEOUT_SEC)) : null;
  }
  const num = Number(timeoutSec);
  if (!Number.isFinite(num) || num <= 0) return null;
  return Math.max(5, Math.min(Math.round(num), MAX_JOB_TIMEOUT_SEC));
}

function ensureJobsDir(stateRoot: string, jobsDir: string): void {
  fs.mkdirSync(stateRoot, { recursive: true, mode: 0o700 });
  fs.mkdirSync(jobsDir, { recursive: true, mode: 0o700 });
  for (const dirPath of [stateRoot, jobsDir]) {
    try {
      fs.chmodSync(dirPath, 0o700);
    } catch {
      // ignore chmod failures on non-owned temp paths
    }
  }
}

interface CappedLogWriter {
  write: (chunk: Buffer | string) => void;
  end: () => void;
}

function createCappedLogWriter(logPath: string, maxBytes: number): CappedLogWriter {
  const stream = fs.createWriteStream(logPath, { flags: 'a', mode: 0o600 });
  try {
    fs.chmodSync(logPath, 0o600);
  } catch {
    // ignore
  }
  let writtenBytes = 0;
  try {
    writtenBytes = fs.statSync(logPath).size;
  } catch {
    writtenBytes = 0;
  }
  let truncated = false;
  return {
    write(chunk: Buffer | string) {
      if (truncated) return;
      const bytes = typeof chunk === 'string' ? Buffer.byteLength(chunk, 'utf8') : chunk.length;
      if (writtenBytes + bytes > maxBytes) {
        truncated = true;
        stream.write(`\n[opl-companion] log truncated after ${maxBytes} bytes\n`);
        return;
      }
      writtenBytes += bytes;
      stream.write(chunk);
    },
    end() {
      stream.end();
    },
  };
}

function isPidAlive(pid: number | null): boolean {
  if (typeof pid !== 'number' || !Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return (err as NodeJS.ErrnoException)?.code === 'EPERM';
  }
}

function safeGitSummary(workdir: string): GitSummary | null {
  try {
    const inside = execFileSync('/usr/bin/git', ['-C', workdir, 'rev-parse', '--is-inside-work-tree'], {
      encoding: 'utf8',
      timeout: 3000,
      stdio: ['ignore', 'pipe', 'ignore'],
    }).trim();
    if (inside !== 'true') return null;

    const status = execFileSync('/usr/bin/git', ['-C', workdir, 'status', '--short'], {
      encoding: 'utf8',
      timeout: 3000,
      stdio: ['ignore', 'pipe', 'ignore'],
    }).trim();

    const diffStat = execFileSync('/usr/bin/git', ['-C', workdir, 'diff', '--stat'], {
      encoding: 'utf8',
      timeout: 3000,
      stdio: ['ignore', 'pipe', 'ignore'],
    }).trim();

    return {
      status_short: status || '(clean)',
      diff_stat: diffStat || '(no unstaged diff)',
    };
  } catch {
    return null;
  }
}

export class JobManager {
  stateRoot: string;
  jobsDir: string;
  maxConcurrent: number;
  maxHistory: number;
  codexIdleTimeoutMs: number;
  jobs: Map<string, JobRecord>;
  children: Map<string, ChildProcess>;
  appServerRunners: Map<string, AppServerRunnerState>;
  timers: Map<string, ReturnType<typeof setTimeout>>;
  sharedCodexClient: CodexAppServerClient | null;

  constructor(
    stateRoot: string = process.env.OPL_BRIDGE_STATE_DIR || DEFAULT_STATE_ROOT,
  ) {
    this.stateRoot = stateRoot;
    this.jobsDir = path.join(stateRoot, 'jobs');
    ensureJobsDir(this.stateRoot, this.jobsDir);
    this.maxConcurrent = envPositiveInt('OPL_BRIDGE_MAX_CONCURRENT', DEFAULT_MAX_CONCURRENT);
    this.maxHistory = envPositiveInt('OPL_BRIDGE_MAX_HISTORY', DEFAULT_MAX_HISTORY);
    this.codexIdleTimeoutMs = envPositiveInt(
      'OPL_CODEX_IDLE_TIMEOUT_MS',
      DEFAULT_CODEX_IDLE_TIMEOUT_MS,
    );
    this.jobs = new Map();
    this.children = new Map();
    this.appServerRunners = new Map();
    this.timers = new Map();
    this.sharedCodexClient = null;
    this._loadPersistedJobs();
    this._pruneHistory();
  }

  _loadPersistedJobs(): void {
    let files: string[] = [];
    try {
      files = fs.readdirSync(this.jobsDir).filter((name) => name.endsWith('.json'));
    } catch {
      return;
    }
    for (const file of files) {
      try {
        const raw = fs.readFileSync(path.join(this.jobsDir, file), 'utf8');
        const job = JSON.parse(raw) as JobRecord;
        if (!job?.id) continue;
        if (
          job.status === 'running' &&
          (job.transport === 'codex_app_server' || !isPidAlive(job.pid))
        ) {
          job.status = 'interrupted';
          job.finished_at = job.finished_at || new Date().toISOString();
          job.error =
            job.error ||
            (job.transport === 'codex_app_server'
              ? 'Codex app-server RPC stream detached across daemon restart.'
              : 'Process exited while MCP server was offline.');
          this._persistMeta(job);
        }
        this.jobs.set(job.id, job);
      } catch {
        // ignore malformed metadata files
      }
    }
  }

  _pruneHistory(): void {
    const finished = [...this.jobs.values()]
      .filter((j) => j.status !== 'running')
      .sort((a, b) => (a.started_at < b.started_at ? 1 : -1));

    if (finished.length <= this.maxHistory) return;
    const stale = finished.slice(this.maxHistory);
    for (const job of stale) {
      this.jobs.delete(job.id);
      for (const filePath of [job.meta_path, job.log_path]) {
        if (!filePath) continue;
        try {
          fs.rmSync(filePath, { force: true });
        } catch {
          // ignore cleanup failure
        }
      }
    }
  }

  _runningCount(): number {
    let count = 0;
    for (const job of this.jobs.values()) {
      if (job.status === 'running') count += 1;
    }
    return count;
  }

  _getChildEnv(): NodeJS.ProcessEnv {
    return {
      ...process.env,
      PATH: `/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:${process.env.PATH || ''}`,
    };
  }

  _getSharedCodexClient(childEnv?: NodeJS.ProcessEnv): CodexAppServerClient {
    if (this.sharedCodexClient) return this.sharedCodexClient;
    const binary = resolveExecutable('CODEX_BIN', 'codex');
    if (!binary) {
      throw new Error(
        'Backend "codex" binary ("codex") was not found. Install it or set CODEX_BIN to its absolute path.',
      );
    }
    const appServerArgs = process.env.CODEX_APP_SERVER_ARGS
      ? process.env.CODEX_APP_SERVER_ARGS.split(' ').filter(Boolean)
      : ['app-server'];
    const gateway = resolveBackendGatewayOverrides('codex');

    this.sharedCodexClient = new CodexAppServerClient({
      binary,
      args: appServerArgs,
      cwd: process.env.OPL_USER_HOME || os.homedir() || '/tmp',
      env: { ...(childEnv || this._getChildEnv()), ...gateway.env },
      idleTimeoutMs: this.codexIdleTimeoutMs,
    });
    return this.sharedCodexClient;
  }

  async listCodexThreads(options: ListThreadsOptions = {}) {
    const client = this._getSharedCodexClient();
    const result = await client.listThreads(options);
    const activeByThread = new Map<string, string>();
    for (const job of this.jobs.values()) {
      if (job.status === 'running' && job.thread_id) {
        activeByThread.set(job.thread_id, job.id);
      }
    }
    return {
      ...result,
      threads: result.threads.map((t) => ({
        ...t,
        active_bridge_job_id: t.thread_id ? (activeByThread.get(t.thread_id) ?? null) : null,
      })),
    };
  }

  async readCodexThread(threadId: string, options: ReadThreadOptions = {}) {
    const client = this._getSharedCodexClient();
    const result = await client.readThread(threadId, options);
    const normalized = result.thread?.thread_id || normalizeThreadId(threadId);
    const trackedJobs = [...this.jobs.values()]
      .filter((j) => j.thread_id === normalized)
      .sort((a, b) => (a.started_at < b.started_at ? 1 : -1))
      .slice(0, 10)
      .map((j) => this._publicView(j));
    return {
      ...result,
      tracked_jobs: trackedJobs,
    };
  }

  async steerCodexThread(
    threadId: string,
    { prompt, expectedTurnId }: SteerThreadOptions = {},
  ) {
    const client = this._getSharedCodexClient();
    const normalized = normalizeThreadId(threadId);
    let resolvedTurnId = expectedTurnId || null;
    if (!resolvedTurnId && normalized) {
      const runningJob = [...this.jobs.values()].find(
        (j) => j.status === 'running' && j.thread_id === normalized && j.turn_id,
      );
      if (runningJob) resolvedTurnId = runningJob.turn_id;
    }
    return client.steerThread(threadId, { prompt, expectedTurnId: resolvedTurnId });
  }

  async interruptCodexThread(threadId: string, { turnId }: InterruptThreadOptions = {}) {
    const client = this._getSharedCodexClient();
    const normalized = normalizeThreadId(threadId);
    const runningJob = normalized
      ? [...this.jobs.values()].find((j) => j.status === 'running' && j.thread_id === normalized)
      : null;
    if (runningJob) {
      const runner = this.appServerRunners.get(runningJob.id);
      if (runner) runner.interruptRequested = true;
    }
    const resolvedTurnId = turnId || runningJob?.turn_id || null;
    const result = await client.interruptThread(threadId, { turnId: resolvedTurnId });
    if (runningJob && runningJob.status === 'running') {
      runningJob.status = 'cancelled';
      runningJob.finished_at = new Date().toISOString();
      this._clearTimer(runningJob.id);
      this._persistMeta(runningJob);
    }
    return {
      ...result,
      cancelled_bridge_job_id: runningJob?.id ?? null,
    };
  }

  async manageCodexThread(
    action: string,
    threadId: string,
    options: ManageThreadOptions = {},
  ) {
    const client = this._getSharedCodexClient();
    return client.manageThread(action, threadId, options);
  }

  startJob({
    backend,
    workdir,
    prompt,
    sandbox,
    model,
    reasoningEffort,
    threadId,
    profile,
    extraArgs,
    timeoutSec,
    autoArchive,
  }: StartJobOptions): JobPublicView {
    if (!workdir || !path.isAbsolute(workdir)) {
      throw new Error('workdir must be an absolute path.');
    }
    if (!fs.existsSync(workdir) || !fs.statSync(workdir).isDirectory()) {
      throw new Error(`workdir does not exist or is not a directory: ${workdir}`);
    }
    if (!prompt || typeof prompt !== 'string' || !prompt.trim()) {
      throw new Error('prompt must be a non-empty string.');
    }

    const activeNow = this._runningCount();
    if (activeNow >= this.maxConcurrent) {
      throw new Error(
        `Concurrent job limit reached (${activeNow}/${this.maxConcurrent}). Wait for a job to finish or raise OPL_BRIDGE_MAX_CONCURRENT.`,
      );
    }

    const useCodexAppServer = backend === 'codex' && process.env.OPL_CODEX_MODE !== 'exec';
    const id = `job_${Date.now().toString(36)}_${crypto.randomBytes(3).toString('hex')}`;
    const logPath = path.join(this.jobsDir, `${id}.log`);
    const metaPath = path.join(this.jobsDir, `${id}.json`);
    const normalizedThreadId = normalizeThreadId(threadId);

    const effectiveTimeoutSec = resolveEffectiveTimeoutSec(timeoutSec);
    const effectiveTimeoutMs = effectiveTimeoutSec === null ? null : effectiveTimeoutSec * 1000;
    const effectiveAutoArchive = resolveEffectiveAutoArchive(
      useCodexAppServer,
      normalizedThreadId,
      autoArchive,
    );

    const job: JobRecord = {
      id,
      backend,
      transport: useCodexAppServer ? 'codex_app_server' : 'cli_subprocess',
      workdir,
      prompt_preview: prompt.slice(0, 160),
      sandbox: sandbox || (backend === 'codex' ? 'workspace-write' : null),
      model: model || null,
      reasoning_effort: reasoningEffort || null,
      profile:
        profile || (backend === 'dsh' ? process.env.OPL_DSH_AGENT_PROFILE || 'headless' : null),
      thread_id: normalizedThreadId,
      thread_uri: formatThreadUri(normalizedThreadId),
      turn_id: null,
      status: 'running',
      pid: null,
      exit_code: null,
      signal: null,
      started_at: new Date().toISOString(),
      finished_at: null,
      timeout_sec: effectiveTimeoutSec,
      auto_archive: effectiveAutoArchive,
      thread_archived: false,
      log_path: logPath,
      meta_path: metaPath,
      git_summary: null,
      error: null,
    };

    const childEnv = this._getChildEnv();

    if (useCodexAppServer) {
      return this._startCodexAppServerJob({
        job,
        prompt,
        childEnv,
        effectiveTimeoutMs,
      });
    }

    const cmd = resolveBackendCommand(backend, {
      workdir,
      prompt,
      sandbox,
      model,
      reasoningEffort,
      profile,
      extraArgs,
    });

    const maxLogBytes = envPositiveInt('OPL_BRIDGE_MAX_LOG_BYTES', DEFAULT_MAX_LOG_BYTES);
    const logStream = createCappedLogWriter(logPath, maxLogBytes);
    const tailLimitChars = 8192;
    let stdoutTail = '';
    let stderrTail = '';
    const appendTail = (prev: string, text: string): string => {
      const combined = prev + text;
      return combined.length > tailLimitChars ? combined.slice(-tailLimitChars) : combined;
    };
    const child = spawn(cmd.binary, cmd.args, {
      cwd: cmd.cwd,
      env: { ...childEnv, ...(cmd.env || {}) },
      shell: false,
      stdio: [typeof cmd.stdin === 'string' ? 'pipe' : 'ignore', 'pipe', 'pipe'],
    });

    job.pid = child.pid ?? null;
    this.jobs.set(id, job);
    this.children.set(id, child);
    this._persistMeta(job);

    const localNodeName = os.hostname().split('.')[0] || 'local';
    matrixBus.startPane({
      paneId: id,
      executedOn: localNodeName,
      routeChannel: 'agent_runner',
      originCarrier: backend,
      originContext: path.basename(workdir),
      taskCategory: classifyTaskCategory(job.prompt_preview, { cwd: workdir }),
      commandSummary: `[${backend}] ${job.prompt_preview}`,
      startedAt: job.started_at,
    });

    child.stdout?.on('data', (chunk: Buffer | string) => {
      const text = typeof chunk === 'string' ? chunk : chunk.toString('utf8');
      stdoutTail = appendTail(stdoutTail, text);
      logStream.write(chunk);
      matrixBus.appendChunk(id, 'stdout', text);
    });
    child.stderr?.on('data', (chunk: Buffer | string) => {
      const text = typeof chunk === 'string' ? chunk : chunk.toString('utf8');
      stderrTail = appendTail(stderrTail, text);
      logStream.write(chunk);
      matrixBus.appendChunk(id, 'stderr', text);
    });
    if (typeof cmd.stdin === 'string') {
      child.stdin?.end(cmd.stdin);
    }

    if (effectiveTimeoutMs !== null) {
      const timer = setTimeout(() => {
        if (job.status === 'running') {
          job.status = 'timed_out';
          job.error = `Exceeded timeout of ${effectiveTimeoutMs / 1000}s`;
          this._terminateChild(id, child);
        }
      }, effectiveTimeoutMs);
      this.timers.set(id, timer);
    }

    child.on('error', (err) => {
      this._clearTimer(id);
      job.status = 'failed';
      job.error = err.message;
      job.finished_at = new Date().toISOString();
      logStream.write(`\n[opl-companion error] ${err.message}\n`);
      matrixBus.appendChunk(id, 'stderr', `\n[opl-companion error] ${err.message}\n`);
      matrixBus.completePane({ paneId: id, status: 'failed', exitCode: 1, finishedAt: job.finished_at });
      logStream.end();
      this.children.delete(id);
      this._persistMeta(job);
      this._pruneHistory();
    });

    child.on('close', (code, signal) => {
      this._clearTimer(id);
      job.exit_code = code;
      job.signal = signal;
      job.finished_at = new Date().toISOString();
      if (job.status === 'running') {
        job.status = code === 0 ? 'completed' : 'failed';
      }
      if ((job.status === 'failed' || job.status === 'timed_out') && !job.error) {
        const excerpt = extractFailureExcerpt(stderrTail, stdoutTail);
        if (excerpt) {
          job.error = excerpt;
        } else if (signal) {
          job.error = `Process terminated by signal ${signal}`;
        }
      }
      const termStatus =
        job.status === 'completed'
          ? 'completed'
          : job.status === 'timed_out'
            ? 'timed_out'
            : job.status === 'cancelled'
              ? 'cancelled'
              : 'failed';
      matrixBus.completePane({ paneId: id, status: termStatus, exitCode: code, finishedAt: job.finished_at });
      job.git_summary = safeGitSummary(job.workdir);
      logStream.end();
      this.children.delete(id);
      this._persistMeta(job);
      this._pruneHistory();
    });

    return this._publicView(job);
  }

  _startCodexAppServerJob({
    job,
    prompt,
    childEnv,
    effectiveTimeoutMs,
  }: {
    job: JobRecord;
    prompt: string;
    childEnv: NodeJS.ProcessEnv;
    effectiveTimeoutMs: number | null;
  }): JobPublicView {
    const client = this._getSharedCodexClient(childEnv);
    const maxLogBytes = envPositiveInt('OPL_BRIDGE_MAX_LOG_BYTES', DEFAULT_MAX_LOG_BYTES);
    const logStream = createCappedLogWriter(job.log_path, maxLogBytes);

    const runnerState: AppServerRunnerState = { client, interrupt: null, interruptRequested: false };
    this.jobs.set(job.id, job);
    this.appServerRunners.set(job.id, runnerState);
    this._persistMeta(job);

    const localNodeName = os.hostname().split('.')[0] || 'local';
    matrixBus.startPane({
      paneId: job.id,
      executedOn: localNodeName,
      routeChannel: 'codex_app_server',
      originCarrier: 'codex',
      originContext: path.basename(job.workdir),
      taskCategory: classifyTaskCategory(job.prompt_preview, { cwd: job.workdir }),
      commandSummary: `[codex] ${job.prompt_preview}`,
      startedAt: job.started_at,
    });

    if (effectiveTimeoutMs !== null) {
      const timer = setTimeout(() => {
        if (job.status === 'running') {
          job.status = 'timed_out';
          job.error = `Exceeded timeout of ${effectiveTimeoutMs / 1000}s`;
          void this._interruptAppServerRunner(job.id);
        }
      }, effectiveTimeoutMs);
      this.timers.set(job.id, timer);
    }

    void (async () => {
      try {
        const run = await client.runTurn({
          workdir: job.workdir,
          prompt,
          threadId: job.thread_id,
          model: job.model || undefined,
          reasoningEffort: job.reasoning_effort || undefined,
          sandbox: job.sandbox || 'workspace-write',
          onLog: (chunk) => {
            logStream.write(chunk);
            matrixBus.appendChunk(job.id, 'stdout', typeof chunk === 'string' ? chunk : String(chunk));
          },
          onThreadBound: ({ threadId, threadUri, turnId }) => {
            if (client.process?.pid) job.pid = client.process.pid;
            if (threadId) job.thread_id = threadId;
            if (threadUri) job.thread_uri = threadUri;
            if (turnId) job.turn_id = turnId;
            this._persistMeta(job);
          },
        });
        runnerState.interrupt = run.interrupt;
        if (client.process?.pid) job.pid = client.process.pid;
        this._persistMeta(job);
        if (runnerState.interruptRequested || job.status !== 'running') {
          await run.interrupt().catch(() => {});
        }

        const completed = await run.completion;
        if (completed.threadId) job.thread_id = completed.threadId;
        if (completed.threadUri) job.thread_uri = completed.threadUri;
        if (completed.turnId) job.turn_id = completed.turnId;
        if (
          job.status === 'running' &&
          completed.status !== 'interrupted' &&
          job.auto_archive &&
          job.thread_id
        ) {
          const hasOtherRunningOnThread = [...this.jobs.values()].some(
            (other) => other.id !== job.id && other.status === 'running' && other.thread_id === job.thread_id,
          );
          if (!hasOtherRunningOnThread) {
            let archiveTimer: NodeJS.Timeout | undefined;
            try {
              await Promise.race([
                client.manageThread('archive', job.thread_id),
                new Promise<never>((_, reject) => {
                  archiveTimer = setTimeout(
                    () => reject(new Error('thread/archive timed out after 3000ms')),
                    3000,
                  );
                  archiveTimer.unref();
                }),
              ]);
              job.thread_archived = true;
              logStream.write(
                `[opl-companion] auto-archived thread ${job.thread_uri || job.thread_id}\n`,
              );
            } catch (archiveErr) {
              job.thread_archived = false;
              const archiveMsg =
                archiveErr instanceof Error ? archiveErr.message : String(archiveErr);
              logStream.write(`[opl-companion warn] auto-archive failed: ${archiveMsg}\n`);
            } finally {
              if (archiveTimer) clearTimeout(archiveTimer);
            }
          }
        }
        if (job.status === 'running') {
          job.status = completed.status === 'interrupted' ? 'cancelled' : 'completed';
          job.exit_code = 0;
        }
        job.finished_at = new Date().toISOString();
        this._persistMeta(job);
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        if (job.status === 'running') {
          job.status = 'failed';
          job.exit_code = 1;
          job.error = message;
        }
        job.finished_at = new Date().toISOString();
        logStream.write(`\n[opl-companion error] ${message}\n`);
        this._persistMeta(job);
      } finally {
        this._clearTimer(job.id);
        job.finished_at = job.finished_at || new Date().toISOString();
        const termStatus =
          job.status === 'completed'
            ? 'completed'
            : job.status === 'timed_out'
              ? 'timed_out'
              : job.status === 'cancelled'
                ? 'cancelled'
                : 'failed';
        matrixBus.completePane({
          paneId: job.id,
          status: termStatus,
          exitCode: job.exit_code,
          finishedAt: job.finished_at,
        });
        job.git_summary = safeGitSummary(job.workdir);
        this.appServerRunners.delete(job.id);
        logStream.end();
        this._persistMeta(job);
        this._pruneHistory();
      }
    })();

    return this._publicView(job);
  }

  getJobStatus(jobId: string, tailLines = 30): JobPublicView & { output_tail: string } {
    const job = this.jobs.get(jobId);
    if (!job) {
      throw new Error(`Job not found: ${jobId}`);
    }
    return {
      ...this._publicView(job),
      output_tail: this._readTail(job.log_path, tailLines),
    };
  }

  getJobOutput(
    jobId: string,
    { tailLines = 200, includeGitDiff = false }: { tailLines?: number; includeGitDiff?: boolean } = {},
  ): JobOutputResult {
    const job = this.jobs.get(jobId);
    if (!job) {
      throw new Error(`Job not found: ${jobId}`);
    }
    const result: JobOutputResult = {
      id: job.id,
      status: job.status,
      thread_id: job.thread_id || null,
      thread_uri: job.thread_uri || null,
      turn_id: job.turn_id || null,
      log_path: job.log_path,
      output: this._readTail(job.log_path, tailLines),
    };
    if (includeGitDiff) {
      result.git_summary = job.git_summary || safeGitSummary(job.workdir);
    }
    return result;
  }

  listJobs(limit = 20): JobPublicView[] {
    return [...this.jobs.values()]
      .sort((a, b) => (a.started_at < b.started_at ? 1 : -1))
      .slice(0, limit)
      .map((j) => this._publicView(j));
  }

  cancelJob(jobId: string): JobPublicView {
    const job = this.jobs.get(jobId);
    if (!job) {
      throw new Error(`Job not found: ${jobId}`);
    }
    if (job.status !== 'running') {
      return { ...this._publicView(job), note: `Job already in state "${job.status}".` };
    }
    job.status = 'cancelled';
    job.finished_at = new Date().toISOString();
    this._clearTimer(jobId);
    if (this.appServerRunners.has(jobId)) {
      void this._interruptAppServerRunner(jobId);
    } else {
      const child = this.children.get(jobId);
      if (child) {
        this._terminateChild(jobId, child);
      }
    }
    this._persistMeta(job);
    return this._publicView(job);
  }

  async _interruptAppServerRunner(jobId: string): Promise<void> {
    const runner = this.appServerRunners.get(jobId);
    if (!runner) return;
    runner.interruptRequested = true;
    try {
      await runner.interrupt?.();
    } catch {
      // ignore
    }
  }

  _terminateChild(jobId: string, child: ChildProcess): void {
    try {
      child.kill('SIGTERM');
    } catch {
      return;
    }
    const killTimer = setTimeout(() => {
      if (this.children.has(jobId)) {
        try {
          child.kill('SIGKILL');
        } catch {
          // ignore
        }
      }
    }, 3000);
    killTimer.unref();
  }

  _clearTimer(jobId: string): void {
    const t = this.timers.get(jobId);
    if (t) {
      clearTimeout(t);
      this.timers.delete(jobId);
    }
  }

  _readTail(logPath: string, maxLines: number, maxBytes: number = TAIL_MAX_BYTES): string {
    let fd: number | null = null;
    try {
      fd = fs.openSync(logPath, 'r');
      const { size } = fs.fstatSync(fd);
      if (size === 0) return '';
      const readLen = Math.min(size, maxBytes);
      const start = Math.max(0, size - readLen);
      const buf = Buffer.allocUnsafe(readLen);
      fs.readSync(fd, buf, 0, readLen, start);
      const content = buf.toString('utf8');
      const lines = content.split('\n');
      const clamped = Math.max(1, Math.min(Number(maxLines) || 50, 1000));
      return lines.slice(-clamped).join('\n').trim();
    } catch {
      return '';
    } finally {
      if (fd !== null) {
        try {
          fs.closeSync(fd);
        } catch {
          // ignore
        }
      }
    }
  }

  _persistMeta(job: JobRecord): void {
    try {
      const tmpPath = `${job.meta_path}.tmp.${process.pid}.${crypto.randomBytes(4).toString('hex')}`;
      fs.writeFileSync(tmpPath, JSON.stringify(job, null, 2), { encoding: 'utf8', mode: 0o600 });
      fs.renameSync(tmpPath, job.meta_path);
    } catch {
      // ignore disk write issues
    }
  }

  async shutdown(): Promise<void> {
    for (const timer of this.timers.values()) {
      clearTimeout(timer);
    }
    this.timers.clear();

    const now = new Date().toISOString();
    const interruptPromises: Promise<void>[] = [];
    for (const job of this.jobs.values()) {
      if (job.status === 'running') {
        job.status = 'interrupted';
        job.finished_at = now;
        job.error = job.error || 'Daemon shutting down.';
        this._persistMeta(job);
      }
    }
    for (const jobId of [...this.appServerRunners.keys()]) {
      interruptPromises.push(this._interruptAppServerRunner(jobId));
    }
    for (const [jobId, child] of this.children.entries()) {
      this._terminateChild(jobId, child);
    }
    await Promise.allSettled(interruptPromises);
    if (this.sharedCodexClient) {
      try {
        await this.sharedCodexClient.close();
      } catch {
        // ignore
      }
    }
  }

  _publicView(job: JobRecord): JobPublicView {
    const endMs = job.finished_at ? Date.parse(job.finished_at) : Date.now();
    const elapsedSec = Math.max(0, Math.round((endMs - Date.parse(job.started_at)) / 1000));
    let logBytes = 0;
    let idleSec = job.status === 'running' ? elapsedSec : 0;
    try {
      const st = fs.statSync(job.log_path);
      logBytes = st.size;
      if (job.status === 'running' && st.size > 0) {
        idleSec = Math.max(0, Math.round((Date.now() - st.mtimeMs) / 1000));
      }
    } catch {
      // Log file may not exist yet or was pruned.
    }
    return {
      id: job.id,
      backend: job.backend,
      transport: job.transport || 'cli_subprocess',
      status: job.status,
      workdir: job.workdir,
      sandbox: job.sandbox,
      model: job.model,
      reasoning_effort: job.reasoning_effort || null,
      thread_id: job.thread_id || null,
      thread_uri: job.thread_uri || null,
      turn_id: job.turn_id || null,
      pid: job.pid,
      exit_code: job.exit_code,
      elapsed_sec: elapsedSec,
      idle_sec: idleSec,
      log_bytes: logBytes,
      timeout_sec: job.timeout_sec ?? null,
      auto_archive: Boolean(job.auto_archive),
      thread_archived: Boolean(job.thread_archived),
      started_at: job.started_at,
      finished_at: job.finished_at,
      git_summary: job.git_summary,
      error: job.error,
    };
  }
}
