import crypto from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import { getDaemonPaths } from './agent-daemon.ts';
import type { DaemonMeta, DaemonPaths, DaemonRpcResponse } from './agent-daemon.ts';

const DEFAULT_TIMEOUT_MS = 60_000;
const RETRYABLE_SOCKET_ERROR_CODES = new Set([
  'EPERM',
  'EACCES',
  'ENOENT',
  'ECONNREFUSED',
  'ENOTSOCK',
]);

interface SocketTransportError extends Error {
  retryableConnectError?: boolean;
  mayHaveRun?: boolean;
}

export interface DaemonRequestOptions {
  stateRoot?: string;
  timeoutMs?: number;
  forceTransport?: string;
  connectRetryMs?: number;
}

export type DaemonRequestResult =
  | {
      unavailable?: false;
      response: DaemonRpcResponse;
      transport: 'unix_socket' | 'file_ipc';
      daemonPid: number;
    }
  | {
      unavailable: true;
      error: string;
      mayHaveRun?: boolean;
    };

export interface DaemonPingResult {
  running: boolean;
  transport: 'unix_socket' | 'file_ipc' | null;
  pid: number | null;
  version?: string | null;
  started_at?: string | null;
  desktop_bridge?: boolean;
  http_mcp_url?: string | null;
  approval_policy?: string | null;
  error?: string | null;
}

interface DaemonContext {
  paths: DaemonPaths;
  meta: DaemonMeta;
  token: string;
}

function readJsonIfPresent<T>(filePath: string | null): T | null {
  if (!filePath) return null;
  try {
    return JSON.parse(fs.readFileSync(filePath, 'utf8')) as T;
  } catch {
    return null;
  }
}

function readTokenIfPresent(filePath: string | null): string | null {
  if (!filePath) return null;
  try {
    const val = fs.readFileSync(filePath, 'utf8').trim();
    return val.length >= 32 ? val : null;
  } catch {
    return null;
  }
}

function readDaemonContext(stateRoot: string): DaemonContext | null {
  const paths = getDaemonPaths(stateRoot);
  const meta =
    readJsonIfPresent<DaemonMeta>(paths.metaPath) ??
    readJsonIfPresent<DaemonMeta>(paths.persistentMetaPath);
  const token =
    readTokenIfPresent(paths.tokenPath) ??
    readTokenIfPresent(paths.persistentTokenPath);
  if (!meta?.pid || !token) return null;
  return { paths, meta, token };
}

function hasPersistedDaemonToken(paths: DaemonPaths): boolean {
  return Boolean(readTokenIfPresent(paths.tokenPath) ?? readTokenIfPresent(paths.persistentTokenPath));
}

export function peekDaemonPid(
  stateRoot: string = process.env.OPL_BRIDGE_STATE_DIR || '/tmp/opl-gemini-companion',
): number | null {
  const ctx = readDaemonContext(stateRoot);
  const pid = ctx?.meta?.pid;
  if (typeof pid !== 'number' || pid <= 0) return null;
  return isPidDead(pid) ? null : pid;
}

function resolveEffectiveConnectRetryMs(
  action: unknown,
  timeoutMs: number,
  explicitRetryMs?: number,
): number {
  let raw: number;
  if (typeof explicitRetryMs === 'number' && Number.isFinite(explicitRetryMs)) {
    raw = Math.max(0, Math.floor(explicitRetryMs));
  } else if (process.env.OPL_DAEMON_CONNECT_RETRY_MS !== undefined) {
    const parsed = Number(process.env.OPL_DAEMON_CONNECT_RETRY_MS);
    raw = Number.isFinite(parsed) ? Math.max(0, Math.floor(parsed)) : 0;
  } else if (action === 'ping') {
    raw = 0;
  } else {
    raw = 3000;
  }
  const budgetCap = timeoutMs > 0 ? Math.max(0, Math.floor(timeoutMs * 0.5)) : 3000;
  return Math.min(raw, budgetCap);
}

function isPidDead(pid: number): boolean {
  if (!Number.isSafeInteger(pid) || pid <= 0) return true;
  try {
    process.kill(pid, 0);
    return false;
  } catch (err) {
    // EPERM can mean the process exists outside this client's sandbox.
    return (err as NodeJS.ErrnoException).code === 'ESRCH';
  }
}

function sendViaUnixSocket(
  socketPath: string,
  payload: Record<string, unknown>,
  timeoutMs: number,
): Promise<DaemonRpcResponse> {
  return new Promise((resolve, reject) => {
    const conn = net.createConnection({ path: socketPath });
    let settled = false;
    let connected = false;
    let payloadWritten = false;
    let buf = '';

    const finish = (err: Error | null, value?: DaemonRpcResponse) => {
      if (settled) return;
      settled = true;
      if (timer) clearTimeout(timer);
      try {
        conn.destroy();
      } catch {
        // ignore
      }
      if (err) reject(err);
      else resolve(value as DaemonRpcResponse);
    };

    const timer =
      timeoutMs > 0
        ? setTimeout(() => {
            finish(Object.assign(new Error(`Daemon Unix socket request timed out after ${timeoutMs}ms`), { mayHaveRun: payloadWritten }));
          }, timeoutMs)
        : null;

    conn.setEncoding('utf8');
    conn.once('error', (err) => {
      const sockErr = err as NodeJS.ErrnoException & SocketTransportError;
      const code = sockErr?.code || '';
      sockErr.retryableConnectError =
        !payloadWritten && !connected && RETRYABLE_SOCKET_ERROR_CODES.has(code);
      sockErr.mayHaveRun = payloadWritten;
      finish(sockErr);
    });
    conn.once('connect', () => {
      connected = true;
      payloadWritten = true;
      conn.write(`${JSON.stringify(payload)}\n`);
    });
    conn.on('data', (chunk: string) => {
      buf += chunk;
      const idx = buf.indexOf('\n');
      if (idx === -1) return;
      const line = buf.slice(0, idx).trim();
      try {
        finish(null, JSON.parse(line) as DaemonRpcResponse);
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        finish(Object.assign(new Error(`Invalid JSON from daemon socket: ${message}`), { mayHaveRun: payloadWritten }));
      }
    });
    conn.once('end', () => {
      if (!settled) {
        finish(Object.assign(new Error('Daemon closed Unix socket before responding'), { mayHaveRun: payloadWritten }));
      }
    });
  });
}

function sendViaFileIpc(
  paths: DaemonPaths,
  payload: Record<string, unknown>,
  timeoutMs: number,
): Promise<DaemonRpcResponse> {
  return new Promise((resolve, reject) => {
    const reqId = `${Date.now().toString(36)}_${crypto.randomBytes(6).toString('hex')}`;
    const filename = `${reqId}.json`;
    const tmpPath = path.join(paths.ipcReqDir, `.${filename}.tmp`);
    const reqPath = path.join(paths.ipcReqDir, filename);
    const resPath = path.join(paths.ipcResDir, filename);

    try {
      fs.writeFileSync(tmpPath, JSON.stringify(payload), { mode: 0o600 });
      fs.renameSync(tmpPath, reqPath);
    } catch (err) {
      reject(err);
      return;
    }

    let settled = false;
    let timer: ReturnType<typeof setTimeout> | null = null;
    let backoffMs = 15;
    const maxBackoffMs = 250;
    const deadline = timeoutMs > 0 ? Date.now() + timeoutMs : Number.POSITIVE_INFINITY;

    const cleanup = () => {
      for (const p of [reqPath, resPath, tmpPath]) {
        try {
          fs.rmSync(p, { force: true });
        } catch {
          // ignore
        }
      }
    };

    const scheduleNext = () => {
      if (settled) return;
      const remaining = deadline - Date.now();
      const delay = Number.isFinite(remaining) ? Math.max(1, Math.min(backoffMs, remaining)) : backoffMs;
      backoffMs = Math.min(maxBackoffMs, Math.round(backoffMs * 1.5));
      timer = setTimeout(poll, delay);
    };

    const poll = () => {
      if (settled) return;
      if (fs.existsSync(resPath)) {
        try {
          const raw = fs.readFileSync(resPath, 'utf8');
          const parsed = JSON.parse(raw) as DaemonRpcResponse;
          settled = true;
          if (timer) clearTimeout(timer);
          cleanup();
          resolve(parsed);
          return;
        } catch {
          // wait one more tick if rename/write is settling
        }
      }
      if (Date.now() >= deadline) {
        settled = true;
        if (timer) clearTimeout(timer);
        cleanup();
        reject(Object.assign(new Error(`Daemon file IPC request timed out after ${timeoutMs}ms`), { mayHaveRun: true }));
        return;
      }
      scheduleNext();
    };

    poll();
  });
}

export async function requestDaemon(
  payload: Record<string, unknown>,
  {
    stateRoot = process.env.OPL_BRIDGE_STATE_DIR || '/tmp/opl-gemini-companion',
    timeoutMs = DEFAULT_TIMEOUT_MS,
    forceTransport = process.env.OPL_DAEMON_TRANSPORT || 'auto',
    connectRetryMs,
  }: DaemonRequestOptions = {},
): Promise<DaemonRequestResult | null> {
  const paths = getDaemonPaths(stateRoot);
  const effectiveRetryMs = resolveEffectiveConnectRetryMs(payload.action, timeoutMs, connectRetryMs);
  const allowRestartWait = effectiveRetryMs > 0 && hasPersistedDaemonToken(paths);
  const retryDeadline = allowRestartWait ? Date.now() + effectiveRetryMs : 0;
  const checkLiveness =
    payload.action === 'tool' ||
    payload.action === 'remote_tool' ||
    payload.action === 'ping' ||
    payload.action === 'list_tools' ||
    payload.action === 'provision_mcp' ||
    payload.action === 'set_mcp_policy' ||
    payload.action === 'desktop_rpc' ||
    payload.action === 'desktop_notify' ||
    payload.action === 'desktop_close';

  const tryUnix = forceTransport === 'auto' || forceTransport === 'unix_socket';
  const tryFile = forceTransport === 'auto' || forceTransport === 'file_ipc';
  let lastError: Error | null = null;

  while (true) {
    const ctx = readDaemonContext(stateRoot);
    if (!ctx) {
      if (allowRestartWait && Date.now() < retryDeadline) {
        await new Promise((resolve) => setTimeout(resolve, 120));
        continue;
      }
      if (lastError) {
        return { unavailable: true, error: lastError.message, mayHaveRun: false };
      }
      return null;
    }

    if (checkLiveness && isPidDead(ctx.meta.pid)) {
      if (allowRestartWait && Date.now() < retryDeadline) {
        await new Promise((resolve) => setTimeout(resolve, 120));
        continue;
      }
      if (lastError) {
        return { unavailable: true, error: lastError.message, mayHaveRun: false };
      }
      return null;
    }

    const fullPayload = {
      id: crypto.randomBytes(6).toString('hex'),
      token: ctx.token,
      ...payload,
    };

    let unixFailedRetryably = false;
    if (tryUnix && ctx.meta.socket_path) {
      try {
        const response = await sendViaUnixSocket(ctx.meta.socket_path, fullPayload, timeoutMs);
        return { response, transport: 'unix_socket', daemonPid: ctx.meta.pid };
      } catch (err) {
        lastError = err instanceof Error ? err : new Error(String(err));
        const sockErr = err as SocketTransportError;
        const retryable = Boolean(sockErr?.retryableConnectError);
        // Never replay already-sent requests on timeout/disconnect to prevent duplicate job execution.
        if (!retryable) {
          return { unavailable: true, error: lastError.message, mayHaveRun: sockErr.mayHaveRun };
        }
        unixFailedRetryably = true;
      }
    }

    if (tryFile && ctx.meta.ipc_dir) {
      try {
        const response = await sendViaFileIpc(ctx.paths, fullPayload, timeoutMs);
        return { response, transport: 'file_ipc', daemonPid: ctx.meta.pid };
      } catch (err) {
        lastError = err instanceof Error ? err : new Error(String(err));
        const fileErr = err as SocketTransportError;
        return { unavailable: true, error: lastError.message, mayHaveRun: fileErr.mayHaveRun };
      }
    }

    if (unixFailedRetryably && allowRestartWait && Date.now() < retryDeadline) {
      await new Promise((resolve) => setTimeout(resolve, 120));
      continue;
    }

    if (lastError) {
      return { unavailable: true, error: lastError.message, mayHaveRun: (lastError as SocketTransportError).mayHaveRun };
    }
    return null;
  }
}

export async function pingDaemon(options: DaemonRequestOptions = {}): Promise<DaemonPingResult> {
  const res = await requestDaemon(
    { action: 'ping' },
    { ...options, timeoutMs: options.timeoutMs ?? 2000 },
  );
  if (!res || res.unavailable || !res.response?.ok) {
    return {
      running: false,
      transport: null,
      pid: null,
      error: res?.unavailable ? res.error : (res?.response?.error ?? null),
    };
  }
  const pingResult = (res.response.result ?? {}) as {
    pid?: number;
    version?: string;
    started_at?: string;
    desktop_bridge?: boolean;
    http_mcp_url?: string | null;
    approval_policy?: string | null;
  };
  return {
    running: true,
    transport: res.transport,
    pid: pingResult.pid ?? res.daemonPid ?? null,
    version: pingResult.version ?? null,
    started_at: pingResult.started_at ?? null,
    desktop_bridge: Boolean(pingResult.desktop_bridge),
    http_mcp_url: pingResult.http_mcp_url ?? null,
    approval_policy: pingResult.approval_policy ?? null,
  };
}
