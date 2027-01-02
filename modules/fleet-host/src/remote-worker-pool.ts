import { spawn, type ChildProcessWithoutNullStreams } from 'node:child_process';
import { createInterface } from 'node:readline';

export interface PersistentWorkerResult {
  code: number | null;
  timedOut: boolean;
  missing: boolean;
  stdout: Buffer;
  stderr: Buffer;
  stdoutTruncated: boolean;
  stderrTruncated: boolean;
}

export interface PersistentWorkerHooks {
  onStdout?: (text: string) => void;
  onStderr?: (text: string) => void;
  stderrLimit?: number;
}

interface PendingCall {
  resolve: (result: PersistentWorkerResult) => void;
  reject: (err: Error) => void;
  timer: ReturnType<typeof setTimeout>;
  hooks?: PersistentWorkerHooks;
  outDecoder: TextDecoder | null;
  errDecoder: TextDecoder | null;
}

interface PoolSession {
  key: string;
  child: ChildProcessWithoutNullStreams;
  pending: Map<string, PendingCall>;
  lastUsedAt: number;
  idleTimer: ReturnType<typeof setTimeout> | null;
  closed: boolean;
  missingNative: boolean;
  stderrHead: string;
}

const DEFAULT_IDLE_TTL_MS = 120_000;
function setSessionRefState(session: PoolSession, active: boolean): void {
  const fn = active ? 'ref' : 'unref';
  (session.child as unknown as Record<string, (() => void) | undefined>)[fn]?.();
  (session.child.stdout as unknown as Record<string, (() => void) | undefined>)[fn]?.();
  (session.child.stderr as unknown as Record<string, (() => void) | undefined>)[fn]?.();
  (session.child.stdin as unknown as Record<string, (() => void) | undefined>)[fn]?.();
}

const NO_NATIVE_SENTINEL = '__OPL_NO_NATIVE_WORKER__';

export function isPersistentWorkerDisabled(): boolean {
  return process.env.OPL_DISABLE_PERSISTENT_WORKER === '1';
}

export class PersistentWorkerPool {
  private readonly sessions = new Map<string, PoolSession>();
  private readonly idleTtlMs: number;
  private reqSeq = 0;

  constructor(idleTtlMs = DEFAULT_IDLE_TTL_MS) {
    this.idleTtlMs = idleTtlMs;
  }

  public evict(key: string): void {
    const session = this.sessions.get(key);
    if (!session) return;
    this.sessions.delete(key);
    this.teardownSession(session, new Error(`Persistent worker session evicted: ${key}`));
  }

  public closeAll(): void {
    for (const [key, session] of this.sessions.entries()) {
      this.sessions.delete(key);
      this.teardownSession(session, new Error('Persistent worker pool closed.'));
    }
  }

  public activeSessionCount(): number {
    return this.sessions.size;
  }

  private getOrCreateSession(
    key: string,
    executable: string,
    args: string[],
    env: NodeJS.ProcessEnv,
    cwd?: string,
  ): PoolSession {
    const existing = this.sessions.get(key);
    if (existing && !existing.closed && existing.child.exitCode === null && !existing.child.killed) {
      if (existing.idleTimer) {
        clearTimeout(existing.idleTimer);
        existing.idleTimer = null;
      }
      existing.lastUsedAt = Date.now();
      return existing;
    }
    if (existing) {
      this.sessions.delete(key);
      this.teardownSession(existing, new Error('Stale persistent worker session replaced.'));
    }

    const child = spawn(executable, args, {
      cwd,
      env,
      stdio: ['pipe', 'pipe', 'pipe'],
    }) as ChildProcessWithoutNullStreams;

    const session: PoolSession = {
      key,
      child,
      pending: new Map(),
      lastUsedAt: Date.now(),
      idleTimer: null,
      closed: false,
      missingNative: false,
      stderrHead: '',
    };

    const rl = createInterface({ input: child.stdout, crlfDelay: Infinity });
    rl.on('line', (line) => {
      if (!line.trim()) return;
      let frame: Record<string, unknown>;
      try {
        frame = JSON.parse(line) as Record<string, unknown>;
      } catch {
        return;
      }
      const id = typeof frame.id === 'string' ? frame.id : '';
      const entry = session.pending.get(id);
      if (!entry) return;

      if (frame.event === 'stdout' || frame.event === 'stderr') {
        const b64 = typeof frame.data_b64 === 'string' ? frame.data_b64 : '';
        if (b64) {
          const chunk = Buffer.from(b64, 'base64');
          if (frame.event === 'stdout' && entry.hooks?.onStdout && entry.outDecoder) {
            const txt = entry.outDecoder.decode(chunk, { stream: true });
            if (txt) entry.hooks.onStdout(txt);
          } else if (frame.event === 'stderr' && entry.hooks?.onStderr && entry.errDecoder) {
            const txt = entry.errDecoder.decode(chunk, { stream: true });
            if (txt && !txt.includes(NO_NATIVE_SENTINEL)) entry.hooks.onStderr(txt);
          }
        }
        return;
      }

      session.pending.delete(id);
      clearTimeout(entry.timer);
      if (entry.hooks?.onStdout && entry.outDecoder) {
        const tail = entry.outDecoder.decode();
        if (tail) entry.hooks.onStdout(tail);
      }
      if (entry.hooks?.onStderr && entry.errDecoder) {
        const tail = entry.errDecoder.decode();
        if (tail && !tail.includes(NO_NATIVE_SENTINEL)) entry.hooks.onStderr(tail);
      }
      const stdout = typeof frame.stdout_b64 === 'string' && frame.stdout_b64
        ? Buffer.from(frame.stdout_b64, 'base64')
        : Buffer.alloc(0);
      const stderr = typeof frame.stderr_b64 === 'string' && frame.stderr_b64
        ? Buffer.from(frame.stderr_b64, 'base64')
        : Buffer.alloc(0);
      const exitCode = typeof frame.exit_code === 'number' ? frame.exit_code : 0;
      entry.resolve({
        code: exitCode,
        timedOut: false,
        missing: false,
        stdout,
        stderr,
        stdoutTruncated: frame.stdout_truncated === true,
        stderrTruncated: frame.stderr_truncated === true,
      });
      if (session.pending.size === 0) {
        setSessionRefState(session, false);
      }
      this.scheduleIdleClose(session);
    });

    child.stderr.on('data', (chunk: Buffer) => {
      if (session.stderrHead.length < 4096) {
        session.stderrHead += chunk.toString('utf8');
      }
      if (session.stderrHead.includes(NO_NATIVE_SENTINEL)) {
        session.missingNative = true;
      }
    });

    const handleClose = (code: number | null, err?: Error) => {
      if (session.closed) return;
      session.closed = true;
      if (this.sessions.get(key) === session) {
        this.sessions.delete(key);
      }
      if (session.idleTimer) {
        clearTimeout(session.idleTimer);
        session.idleTimer = null;
      }
      rl.close();
      const missingNative =
        session.missingNative || (code === 127 && session.stderrHead.includes(NO_NATIVE_SENTINEL));
      const missingExe = Boolean(err && (err as NodeJS.ErrnoException).code === 'ENOENT');
      for (const [id, entry] of session.pending.entries()) {
        session.pending.delete(id);
        clearTimeout(entry.timer);
        if (missingNative || missingExe) {
          entry.resolve({
            code: missingNative ? 127 : null,
            timedOut: false,
            missing: missingExe,
            stdout: Buffer.alloc(0),
            stderr: Buffer.from(session.stderrHead || (err?.message ?? '')),
            stdoutTruncated: false,
            stderrTruncated: false,
          });
        } else {
          entry.reject(err ?? new Error(`Persistent worker closed unexpectedly (code=${code ?? 'null'})`));
        }
      }
    };

    child.once('error', (err) => handleClose(null, err));
    child.once('close', (code) => handleClose(code));
    child.stdin.on('error', () => {
      // ignore EPIPE on abrupt remote shutdown; close listener handles pending calls
    });
    setSessionRefState(session, false);

    this.sessions.set(key, session);
    return session;
  }

  private scheduleIdleClose(session: PoolSession): void {
    if (session.closed || session.pending.size > 0 || this.idleTtlMs <= 0) return;
    if (session.idleTimer) clearTimeout(session.idleTimer);
    session.lastUsedAt = Date.now();
    session.idleTimer = setTimeout(() => {
      if (!session.closed && session.pending.size === 0) {
        this.evict(session.key);
      }
    }, this.idleTtlMs);
    session.idleTimer.unref();
  }

  private teardownSession(session: PoolSession, reason: Error): void {
    if (session.closed) return;
    session.closed = true;
    if (session.idleTimer) {
      clearTimeout(session.idleTimer);
      session.idleTimer = null;
    }
    for (const [id, entry] of session.pending.entries()) {
      session.pending.delete(id);
      clearTimeout(entry.timer);
      entry.reject(reason);
    }
    try {
      session.child.stdin.end(`${JSON.stringify({ id: '_shutdown', action: 'shutdown' })}\n`);
    } catch {
      // ignore
    }
    const killTimer = setTimeout(() => {
      try {
        session.child.kill('SIGTERM');
      } catch {
        // ignore
      }
    }, 300);
    killTimer.unref();
  }

  public async call(params: {
    key: string;
    executable: string;
    args: string[];
    env: NodeJS.ProcessEnv;
    cwd?: string;
    action: string;
    options: Record<string, unknown>;
    timeoutMs: number;
    limit: number;
    input?: Buffer;
    hooks?: PersistentWorkerHooks;
  }): Promise<PersistentWorkerResult> {
    const session = this.getOrCreateSession(
      params.key,
      params.executable,
      params.args,
      params.env,
      params.cwd,
    );
    const id = `r${++this.reqSeq}`;
    const stream = Boolean(params.hooks?.onStdout || params.hooks?.onStderr);
    const payload: Record<string, unknown> = {
      id,
      action: params.action,
      options: params.options,
      limit: params.limit,
      stderr_limit: params.hooks?.stderrLimit ?? params.limit,
      stream,
    };
    if (params.input && params.input.length > 0) {
      payload.input_b64 = params.input.toString('base64');
    }

    return new Promise<PersistentWorkerResult>((resolve, reject) => {
      const timer = setTimeout(() => {
        session.pending.delete(id);
        this.evict(params.key);
        resolve({
          code: 124,
          timedOut: true,
          missing: false,
          stdout: Buffer.alloc(0),
          stderr: Buffer.from('Persistent worker RPC timed out.'),
          stdoutTruncated: false,
          stderrTruncated: false,
        });
      }, Math.max(1000, params.timeoutMs));
      timer.unref();

      session.pending.set(id, {
        resolve,
        reject,
        timer,
        hooks: params.hooks,
        outDecoder: params.hooks?.onStdout ? new TextDecoder('utf-8', { ignoreBOM: true }) : null,
        errDecoder: params.hooks?.onStderr ? new TextDecoder('utf-8', { ignoreBOM: true }) : null,
      });
      setSessionRefState(session, true);
      (timer as unknown as { ref?: () => void }).ref?.();

      try {
        session.child.stdin.write(`${JSON.stringify(payload)}\n`);
      } catch (err) {
        session.pending.delete(id);
        clearTimeout(timer);
        this.evict(params.key);
        reject(err instanceof Error ? err : new Error(String(err)));
      }
    });
  }
}

export const sharedPersistentWorkerPool = new PersistentWorkerPool();
