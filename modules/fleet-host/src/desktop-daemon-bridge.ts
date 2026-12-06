import { spawn, type ChildProcessByStdio } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import readline from 'node:readline';
import type { Readable, Writable } from 'node:stream';

export interface DesktopBackendSpec {
  kind: 'custom' | 'cua' | 'dsh';
  command: string;
  args: string[];
}

export interface DesktopBridgeOptions {
  idleTtlMs?: number;
  maxSessions?: number;
  defaultTimeoutMs?: number;
  env?: NodeJS.ProcessEnv;
}

export interface DesktopBridgeStatus {
  active_sessions: number;
  backend: DesktopBackendSpec | null;
}

interface PendingRpc {
  resolve: (response: Record<string, unknown>) => void;
  reject: (error: Error) => void;
  timer: ReturnType<typeof setTimeout>;
}

interface DesktopSession {
  id: string;
  spec: DesktopBackendSpec;
  child: ChildProcessByStdio<Writable, Readable, Readable>;
  stdoutRl: readline.Interface;
  stderrRl: readline.Interface;
  stderrTail: string[];
  pending: Map<string, PendingRpc>;
  lastActiveAt: number;
  closed: boolean;
}

const DEFAULT_IDLE_TTL_MS = 15 * 60 * 1000;
const DEFAULT_MAX_SESSIONS = 16;
const DEFAULT_TIMEOUT_MS = 120_000;
const MAX_STDERR_TAIL_LINES = 25;

function isExecutableFile(targetPath: string): boolean {
  if (!targetPath) return false;
  try {
    const stat = fs.statSync(targetPath);
    if (!stat.isFile()) return false;
    fs.accessSync(targetPath, fs.constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

function buildHostSearchPath(env: NodeJS.ProcessEnv): string {
  const userHome = env.OPL_USER_HOME || env.HOME || os.homedir();
  const baseParts = [
    `${userHome}/.local/bin`,
    '/opt/homebrew/bin',
    '/usr/local/bin',
    '/usr/bin',
    '/bin',
  ];
  const extraParts = (env.PATH || '').split(':').filter(Boolean);
  const seen = new Set<string>();
  const ordered: string[] = [];
  for (const part of [...baseParts, ...extraParts]) {
    if (!seen.has(part)) {
      seen.add(part);
      ordered.push(part);
    }
  }
  return ordered.join(':');
}

function resolveExecutable(nameOrPath: string | undefined, env: NodeJS.ProcessEnv): string | null {
  const raw = (nameOrPath || '').trim();
  if (!raw) return null;
  if (raw.includes('/')) {
    return isExecutableFile(raw) ? raw : null;
  }
  for (const dir of buildHostSearchPath(env).split(':')) {
    if (!dir) continue;
    const candidate = path.join(dir, raw);
    if (isExecutableFile(candidate)) {
      return candidate;
    }
  }
  return null;
}

function firstExecutable(candidates: Array<string | undefined>, env: NodeJS.ProcessEnv): string | null {
  for (const cand of candidates) {
    const resolved = resolveExecutable(cand, env);
    if (resolved) return resolved;
  }
  return null;
}

function splitArgs(raw: string | undefined): string[] {
  const trimmed = (raw || '').trim();
  if (!trimmed) return [];
  return trimmed.split(/\s+/).filter(Boolean);
}

/**
 * Resolves the host-side desktop MCP binary strictly from host environment
 * variables and trusted host paths (never accepting arbitrary paths from clients).
 */
export function resolveHostDesktopBackend(env: NodeJS.ProcessEnv = process.env): DesktopBackendSpec | null {
  const userHome = env.OPL_USER_HOME || env.HOME || os.homedir();
  const preferred = (env.OPL_DESKTOP_BACKEND || 'auto').trim().toLowerCase();
  const customBin = (env.OPL_DESKTOP_MCP_BIN || '').trim();

  if (preferred === 'custom' || (preferred === 'auto' && customBin)) {
    const resolvedCustom = resolveExecutable(customBin, env);
    if (!resolvedCustom) return null;
    return {
      kind: 'custom',
      command: resolvedCustom,
      args: splitArgs(env.OPL_DESKTOP_MCP_ARGS),
    };
  }

  if (preferred === 'cua' || preferred === 'auto') {
    const cuaBin = firstExecutable(
      [
        env.CUA_DRIVER_BIN,
        path.join(userHome, '.local', 'bin', 'cua-driver'),
        '/Applications/CuaDriver.app/Contents/MacOS/cua-driver',
        '/opt/homebrew/bin/cua-driver',
        '/usr/local/bin/cua-driver',
        'cua-driver',
      ],
      env,
    );
    if (cuaBin) {
      const args = ['mcp'];
      if (env.OPL_CUA_DIRECT === '1') {
        args.push('--direct');
        if (env.OPL_CUA_GRANT_EXISTING_PROFILE === '1' || env.OPL_CUA_FORCE_GRANT === '1') {
          args.push('--grant', 'existing-profile');
        }
      }
      return { kind: 'cua', command: cuaBin, args };
    }
    if (preferred === 'cua') return null;
  }

  if (preferred === 'dsh' || preferred === 'auto') {
    const dshBin = firstExecutable(
      [
        env.DSH_BIN,
        path.join(userHome, '.local', 'bin', 'dsh'),
        '/opt/homebrew/bin/dsh',
        '/usr/local/bin/dsh',
        'dsh',
      ],
      env,
    );
    if (dshBin) {
      return {
        kind: 'dsh',
        command: dshBin,
        args: ['--profile', env.OPL_DSH_CUA_PROFILE || 'cua-mcp'],
      };
    }
  }

  return null;
}

/**
 * Manages stateful host-side desktop MCP child sessions keyed by client session_id
 * so sandboxed MCP proxies can forward JSON-RPC calls over file-queue IPC.
 */
export class DesktopBridgeManager {
  private readonly sessions = new Map<string, DesktopSession>();
  private readonly idleTtlMs: number;
  private readonly maxSessions: number;
  private readonly defaultTimeoutMs: number;
  private readonly hostEnv: NodeJS.ProcessEnv;
  private reaperTimer: ReturnType<typeof setInterval> | null = null;

  constructor(options: DesktopBridgeOptions = {}) {
    this.idleTtlMs = options.idleTtlMs ?? DEFAULT_IDLE_TTL_MS;
    this.maxSessions = options.maxSessions ?? DEFAULT_MAX_SESSIONS;
    this.defaultTimeoutMs = options.defaultTimeoutMs ?? DEFAULT_TIMEOUT_MS;
    this.hostEnv = options.env ?? process.env;
    this.reaperTimer = setInterval(() => this.reapIdleSessions(), 60_000);
    this.reaperTimer.unref();
  }

  getStatus(): DesktopBridgeStatus {
    let backend: DesktopBackendSpec | null = null;
    try {
      backend = resolveHostDesktopBackend(this.hostEnv);
    } catch {
      backend = null;
    }
    return {
      active_sessions: this.sessions.size,
      backend,
    };
  }

  async sendRpc(
    sessionId: string,
    message: Record<string, unknown>,
    timeoutMs: number = this.defaultTimeoutMs,
  ): Promise<Record<string, unknown>> {
    const cleanSessionId = validateSessionId(sessionId);
    if (!message || typeof message !== 'object' || message.id === undefined || message.id === null) {
      throw new Error('desktop_rpc requires a JSON-RPC message with a non-null id.');
    }

    const session = this.ensureSession(cleanSessionId);
    const key = JSON.stringify(message.id);
    if (session.pending.has(key)) {
      throw new Error(`Duplicate in-flight JSON-RPC id: ${key}`);
    }

    session.lastActiveAt = Date.now();
    const effectiveTimeout = Math.max(1000, Math.min(timeoutMs, 600_000));

    return new Promise<Record<string, unknown>>((resolve, reject) => {
      const timer = setTimeout(() => {
        session.pending.delete(key);
        if (session.pending.size === 0) {
          this.teardownSession(session, `Desktop MCP request timed out after ${effectiveTimeout}ms`);
        }
        reject(new Error(`Desktop MCP request timed out after ${effectiveTimeout}ms`));
      }, effectiveTimeout);

      session.pending.set(key, {
        resolve: (resp) => {
          clearTimeout(timer);
          session.lastActiveAt = Date.now();
          resolve(resp);
        },
        reject: (err) => {
          clearTimeout(timer);
          reject(err);
        },
        timer,
      });

      const payloadLine = `${JSON.stringify(message)}\n`;
      try {
        if (!session.child.stdin.writable) {
          throw new Error('Desktop MCP stdin is not writable.');
        }
        session.child.stdin.write(payloadLine, (writeErr) => {
          if (writeErr) {
            const pendingEntry = session.pending.get(key);
            if (pendingEntry) {
              session.pending.delete(key);
              pendingEntry.reject(
                new Error(`Failed writing to desktop MCP stdin: ${writeErr.message}`),
              );
            }
          }
        });
      } catch (err) {
        session.pending.delete(key);
        clearTimeout(timer);
        reject(err instanceof Error ? err : new Error(String(err)));
      }
    });
  }

  sendNotification(
    sessionId: string,
    message: Record<string, unknown>,
  ): { accepted: boolean } {
    const cleanSessionId = validateSessionId(sessionId);
    if (!message || typeof message !== 'object') {
      throw new Error('desktop_notify requires a JSON-RPC notification object.');
    }
    const session = this.ensureSession(cleanSessionId);
    session.lastActiveAt = Date.now();
    if (!session.child.stdin.writable) {
      throw new Error('Desktop MCP stdin is not writable.');
    }
    session.child.stdin.write(`${JSON.stringify(message)}\n`, () => {
      // Ignore broken pipe on fire-and-forget notifications if child exited concurrently.
    });
    return { accepted: true };
  }

  closeSession(sessionId: string): { closed: boolean } {
    const cleanSessionId = validateSessionId(sessionId);
    const session = this.sessions.get(cleanSessionId);
    if (!session) {
      return { closed: false };
    }
    this.teardownSession(session, 'Desktop session closed.');
    return { closed: true };
  }

  async shutdown(): Promise<void> {
    if (this.reaperTimer) {
      clearInterval(this.reaperTimer);
      this.reaperTimer = null;
    }
    const active = Array.from(this.sessions.values());
    for (const session of active) {
      this.teardownSession(session, 'Host daemon shutting down.');
    }
  }

  private ensureSession(sessionId: string): DesktopSession {
    const existing = this.sessions.get(sessionId);
    if (existing && !existing.closed && existing.child.exitCode === null) {
      return existing;
    }
    if (existing) {
      this.teardownSession(existing, 'Replacing exited desktop session.');
    }

    if (this.sessions.size >= this.maxSessions) {
      this.evictOldestIdleSession();
    }
    if (this.sessions.size >= this.maxSessions) {
      throw new Error(`Too many active desktop MCP sessions (max ${this.maxSessions}).`);
    }

    const spec = resolveHostDesktopBackend(this.hostEnv);
    if (!spec) {
      throw new Error(
        'No desktop MCP driver found on host. Install cua-driver (recommended) or set OPL_DESKTOP_MCP_BIN.',
      );
    }

    const childEnv: NodeJS.ProcessEnv = {
      ...this.hostEnv,
      PATH: buildHostSearchPath(this.hostEnv),
    };
    const child = spawn(spec.command, spec.args, {
      env: childEnv,
      shell: false,
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    child.stdin.on('error', () => {
      // Prevent uncaught EPIPE from crashing the host daemon if child exits mid-write.
    });

    const stderrTail: string[] = [];
    const stdoutRl = readline.createInterface({ input: child.stdout, crlfDelay: Infinity });
    const stderrRl = readline.createInterface({ input: child.stderr, crlfDelay: Infinity });

    const session: DesktopSession = {
      id: sessionId,
      spec,
      child,
      stdoutRl,
      stderrRl,
      stderrTail,
      pending: new Map(),
      lastActiveAt: Date.now(),
      closed: false,
    };

    this.sessions.set(sessionId, session);

    stderrRl.on('line', (line) => {
      if (!line.trim()) return;
      stderrTail.push(line);
      if (stderrTail.length > MAX_STDERR_TAIL_LINES) {
        stderrTail.shift();
      }
    });

    stdoutRl.on('line', (line) => {
      if (!line.trim()) return;
      let parsed: Record<string, unknown>;
      try {
        parsed = JSON.parse(line) as Record<string, unknown>;
      } catch {
        return;
      }
      if (parsed.id === undefined || parsed.id === null) {
        return;
      }
      const key = JSON.stringify(parsed.id);
      const pending = session.pending.get(key);
      if (!pending) return;
      session.pending.delete(key);
      pending.resolve(parsed);
    });

    const failPendingOnExit = (reason: string) => {
      if (session.closed) return;
      session.closed = true;
      if (this.sessions.get(sessionId) === session) {
        this.sessions.delete(sessionId);
      }
      const tail = stderrTail.length > 0 ? ` | stderr: ${stderrTail.join(' ; ')}` : '';
      const err = new Error(`${reason}${tail}`);
      for (const [key, pending] of session.pending.entries()) {
        session.pending.delete(key);
        pending.reject(err);
      }
      try {
        stdoutRl.close();
        stderrRl.close();
      } catch {
        // ignore
      }
    };

    child.once('error', (err) => {
      failPendingOnExit(`Failed to launch desktop MCP "${spec.command}": ${err.message}`);
    });

    child.once('exit', (code, signal) => {
      const desc = signal ? `signal ${signal}` : `code ${code ?? 0}`;
      failPendingOnExit(`Desktop MCP "${spec.command}" exited (${desc})`);
    });

    return session;
  }

  private teardownSession(session: DesktopSession, reason: string): void {
    session.closed = true;
    if (this.sessions.get(session.id) === session) {
      this.sessions.delete(session.id);
    }
    const err = new Error(reason);
    for (const [key, pending] of session.pending.entries()) {
      session.pending.delete(key);
      pending.reject(err);
    }
    try {
      session.stdoutRl.close();
      session.stderrRl.close();
    } catch {
      // ignore
    }
    try {
      session.child.stdin.end();
    } catch {
      // ignore
    }
    if (session.child.exitCode === null) {
      try {
        session.child.kill('SIGTERM');
      } catch {
        // ignore
      }
      const killTimer = setTimeout(() => {
        if (session.child.exitCode === null) {
          try {
            session.child.kill('SIGKILL');
          } catch {
            // ignore
          }
        }
      }, 1500);
      killTimer.unref();
    }
  }

  private evictOldestIdleSession(): void {
    let oldest: DesktopSession | null = null;
    for (const session of this.sessions.values()) {
      if (session.pending.size > 0) continue;
      if (!oldest || session.lastActiveAt < oldest.lastActiveAt) {
        oldest = session;
      }
    }
    if (oldest) {
      this.teardownSession(oldest, 'Evicted idle desktop MCP session.');
    }
  }

  private reapIdleSessions(): void {
    const now = Date.now();
    for (const session of Array.from(this.sessions.values())) {
      if (session.pending.size === 0 && now - session.lastActiveAt >= this.idleTtlMs) {
        this.teardownSession(session, 'Desktop MCP session expired after idle TTL.');
      }
    }
  }
}

function validateSessionId(sessionId: string): string {
  const trimmed = typeof sessionId === 'string' ? sessionId.trim() : '';
  if (!trimmed || trimmed.length > 128 || !/^[A-Za-z0-9._:-]+$/.test(trimmed)) {
    throw new Error('Invalid desktop bridge session_id.');
  }
  return trimmed;
}
