import crypto from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { DesktopBridgeManager } from './desktop-daemon-bridge.ts';
import { buildRunnerTools } from './agent-runner-mcp.ts';
import { getRegisteredBackendIds } from './backends.ts';
import { JobManager } from './job-store.ts';
import { GeminiSupervisorManager } from './gemini-supervisor.ts';
import { startCockpitMatrixRelay, type RunningCockpitMatrixRelay } from './cockpit-matrix-relay.ts';
import { startWolRelay, type RunningWolRelay } from './wol-relay.ts';
import { matrixBus } from './matrix-bus.ts';
import {
  provisionMcpClients,
  stagePhysicalHostExecBundle,
  type ProvisionClientId,
} from './mcp-auto-config.ts';
import {
  DEFAULT_MCP_HTTP_PORT,
  startMcpHttpServer,
  type RunningMcpHttpServer,
} from './mcp-http-server.ts';
import {
  resolveMcpApprovalPolicy,
  unwrapSandboxHome,
  writePersistedMcpPolicyState,
  type McpApprovalPolicy,
} from './mcp-policy.ts';
import {
  closePendingQueueConnections,
  recoverPendingQueueOnStartup,
} from './pending-queue.ts';
import {
  drainPendingRemoteQueueOnce,
  executeRemoteComputeTool,
  hasLocalFullDiskAccess,
  probeFleetNodesForBridge,
  reapInflightRemoteJobsOnce,
  refreshFuelQuotaCacheOnce,
  remoteTools,
} from './remote-compute.ts';
import { executeRunnerTool } from './runner-core.ts';
import type { RunnerToolArgs } from './runner-core.ts';

export const DAEMON_VERSION = (() => {
  try {
    const pkg = JSON.parse(fs.readFileSync(new URL('../package.json', import.meta.url), 'utf8')) as { version?: unknown };
    return typeof pkg.version === 'string' && pkg.version.trim() ? pkg.version.trim() : '1.0.18';
  } catch {
    return '1.0.18';
  }
})();
const MAX_RPC_LINE_BYTES = 32 * 1024 * 1024;
export const DEFAULT_BRIDGE_STATE_DIR = '/tmp/opl-gemini-companion';
const DEFAULT_STATE_KEEPALIVE_MS = 60_000;

export interface DaemonPaths {
  stateRoot: string;
  socketPath: string;
  tokenPath: string;
  httpTokenPath: string;
  matrixViewTokenPath: string;
  metaPath: string;
  provisionSummaryPath: string;
  ipcDir: string;
  ipcReqDir: string;
  ipcResDir: string;
  persistentStateDir: string | null;
  persistentTokenPath: string | null;
  persistentHttpTokenPath: string | null;
  persistentMatrixViewTokenPath: string | null;
  persistentMetaPath: string | null;
}

export interface DaemonMeta {
  pid: number;
  version: string;
  started_at: string;
  socket_path: string | null;
  ipc_dir: string | null;
  allowed_roots: string | null;
  http_mcp_url?: string | null;
  approval_policy?: McpApprovalPolicy;
}

export interface DaemonRpcRequest {
  id?: string | number | null;
  token?: string;
  action?: string;
  profile?: 'remote' | 'runner' | 'fleet';
  name?: string;
  args?: RunnerToolArgs;
  session_id?: string;
  message?: Record<string, unknown>;
  timeout_ms?: number;
  approval_policy?: McpApprovalPolicy;
  auto_approve_ui?: boolean;
  targets?: ProvisionClientId[];
  force?: boolean;
}

export interface DaemonRpcResponse {
  id: string | number | null;
  ok: boolean;
  result?: unknown;
  error?: string;
}

export interface StartDaemonOptions {
  stateRoot?: string;
  persistentStateDir?: string | null;
  enableUnixSocket?: boolean;
  enableFileIpc?: boolean;
  enableHttpMcp?: boolean;
  httpHost?: string;
  httpPort?: number;
  autoProvisionMcp?: boolean;
  ipcPollMs?: number;
  stateKeepaliveMs?: number;
}

export interface RunningDaemon {
  meta: DaemonMeta;
  paths: DaemonPaths;
  token: string;
  httpToken: string;
  matrixViewToken: string;
  httpServer: RunningMcpHttpServer | null;
  jobManager: JobManager;
  geminiSupervisor: GeminiSupervisorManager;
  refreshStateFiles: () => void;
  stop: () => Promise<void>;
}

export function resolvePersistentHostStateDir(
  stateRoot: string = process.env.OPL_BRIDGE_STATE_DIR || DEFAULT_BRIDGE_STATE_DIR,
  overrideDir?: string | null,
): string | null {
  if (overrideDir !== undefined) {
    return overrideDir && overrideDir !== 'off' ? overrideDir : null;
  }
  const explicit = (process.env.OPL_PERSISTENT_HOST_STATE_DIR || '').trim();
  if (explicit) {
    return explicit === 'off' ? null : explicit;
  }
  if (path.resolve(stateRoot) !== path.resolve(DEFAULT_BRIDGE_STATE_DIR)) {
    return null;
  }
  const home = unwrapSandboxHome(
    process.env.OPL_USER_HOME || process.env.HOME || os.homedir() || '',
  );
  if (!home || home === '/tmp' || home.startsWith('/tmp/') || home.startsWith('/private/tmp/')) {
    return null;
  }
  return path.join(home, '.local', 'state', 'opl-fleet', 'host');
}

export function getDaemonPaths(
  stateRoot: string = process.env.OPL_BRIDGE_STATE_DIR || DEFAULT_BRIDGE_STATE_DIR,
  persistentOverride?: string | null,
): DaemonPaths {
  const ipcDir = path.join(stateRoot, 'ipc');
  const persistentStateDir = resolvePersistentHostStateDir(stateRoot, persistentOverride);
  return {
    stateRoot,
    socketPath: process.env.OPL_DAEMON_SOCKET || path.join(stateRoot, 'daemon.sock'),
    tokenPath: path.join(stateRoot, 'daemon.token'),
    httpTokenPath: path.join(stateRoot, 'mcp-http.token'),
    matrixViewTokenPath: path.join(stateRoot, 'matrix-view.token'),
    metaPath: path.join(stateRoot, 'daemon.json'),
    provisionSummaryPath: path.join(stateRoot, 'mcp-provision.json'),
    ipcDir,
    ipcReqDir: path.join(ipcDir, 'req'),
    ipcResDir: path.join(ipcDir, 'res'),
    persistentStateDir,
    persistentTokenPath: persistentStateDir ? path.join(persistentStateDir, 'daemon.token') : null,
    persistentHttpTokenPath: persistentStateDir ? path.join(persistentStateDir, 'mcp-http.token') : null,
    persistentMatrixViewTokenPath: persistentStateDir ? path.join(persistentStateDir, 'matrix-view.token') : null,
    persistentMetaPath: persistentStateDir ? path.join(persistentStateDir, 'daemon.json') : null,
  };
}

function fsyncAndRename(tmpPath: string, content: string, targetPath: string): void {
  let fd: number | null = null;
  try {
    fd = fs.openSync(tmpPath, 'w', 0o600);
    fs.writeFileSync(fd, content, 'utf8');
    fs.fsyncSync(fd);
    fs.closeSync(fd);
    fd = null;
    try {
      fs.chmodSync(tmpPath, 0o600);
    } catch {
      // ignore
    }
    fs.renameSync(tmpPath, targetPath);
  } catch (err) {
    if (fd !== null) {
      try {
        fs.closeSync(fd);
      } catch {
        // ignore
      }
    }
    fs.rmSync(tmpPath, { force: true });
    throw err;
  }
}

function atomicWriteText(targetPath: string, content: string): void {
  const tmpPath = `${targetPath}.tmp.${process.pid}.${crypto.randomBytes(4).toString('hex')}`;
  fsyncAndRename(tmpPath, content, targetPath);
}

function readValidToken(filePath: string | null): string | null {
  if (!filePath) return null;
  try {
    const raw = fs.readFileSync(filePath, 'utf8').trim();
    return raw.length >= 32 ? raw : null;
  } catch {
    return null;
  }
}

function ensureTokenPair(
  stateTokenPath: string,
  persistentTokenPath: string | null,
  persistentStateDir: string | null,
): string {
  const token =
    readValidToken(persistentTokenPath) ??
    readValidToken(stateTokenPath) ??
    crypto.randomBytes(32).toString('hex');
  atomicWriteText(stateTokenPath, `${token}\n`);
  if (persistentStateDir && persistentTokenPath) {
    try {
      fs.mkdirSync(persistentStateDir, { recursive: true, mode: 0o700 });
      assertSafeOwnedDirectory(persistentStateDir);
      try {
        fs.chmodSync(persistentStateDir, 0o700);
      } catch {
        // ignore
      }
      atomicWriteText(persistentTokenPath, `${token}\n`);
    } catch {
      // keep /tmp mirror active even if persistent home dir is read-only in a restricted environment
    }
  }
  return token;
}

function safeTokenEqual(provided: unknown, expected: string): boolean {
  if (typeof provided !== 'string' || typeof expected !== 'string') return false;
  const a = Buffer.from(provided);
  const b = Buffer.from(expected);
  if (a.length !== b.length) return false;
  return crypto.timingSafeEqual(a, b);
}

function atomicWriteJson(targetPath: string, data: unknown): void {
  const tmpPath = `${targetPath}.tmp.${process.pid}.${crypto.randomBytes(4).toString('hex')}`;
  fsyncAndRename(tmpPath, JSON.stringify(data), targetPath);
}

const IPC_STALE_FILE_TTL_MS = 10 * 60 * 1000;
const IPC_INFLIGHT_RE = /^(.+\.json)\.inflight\.(\d+)$/;

function isPidAlive(pid: number): boolean {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return (err as NodeJS.ErrnoException)?.code === 'EPERM';
  }
}

async function probeLiveUnixSocket(socketPath: string, timeoutMs = 250): Promise<boolean> {
  try {
    fs.lstatSync(socketPath);
  } catch {
    return false;
  }
  return new Promise<boolean>((resolve) => {
    let settled = false;
    const finish = (alive: boolean) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try {
        probe.destroy();
      } catch {
        // ignore
      }
      resolve(alive);
    };
    const probe = net.createConnection(socketPath);
    const timer = setTimeout(() => finish(false), timeoutMs);
    timer.unref();
    probe.once('connect', () => finish(true));
    probe.once('error', () => finish(false));
  });
}

function recoverOrphanedInflightRequests(
  ipcReqDir: string,
  ipcResDir: string,
  maxAgeMs = IPC_STALE_FILE_TTL_MS,
): void {
  const now = Date.now();
  let entries: string[];
  try {
    entries = fs.readdirSync(ipcReqDir);
  } catch {
    return;
  }
  for (const name of entries) {
    const match = IPC_INFLIGHT_RE.exec(name);
    if (!match) continue;
    const [, reqName, pidRaw] = match;
    const ownerPid = Number(pidRaw);
    const inflightPath = path.join(ipcReqDir, name);
    const reqPath = path.join(ipcReqDir, reqName);
    const resPath = path.join(ipcResDir, reqName);
    try {
      if (fs.existsSync(resPath)) {
        fs.rmSync(inflightPath, { force: true });
        continue;
      }
      if (ownerPid !== process.pid && isPidAlive(ownerPid)) {
        continue;
      }
      const st = fs.lstatSync(inflightPath);
      if (now - st.mtimeMs >= maxAgeMs) {
        fs.rmSync(inflightPath, { force: true });
        continue;
      }
      if (!fs.existsSync(reqPath)) {
        fs.renameSync(inflightPath, reqPath);
      } else {
        fs.rmSync(inflightPath, { force: true });
      }
    } catch {
      // ignore concurrent recovery/unlink
    }
  }
}

function assertSafeOwnedDirectory(dirPath: string): void {
  const stat = fs.lstatSync(dirPath);
  if (stat.isSymbolicLink() || !stat.isDirectory()) {
    throw new Error(`Unsafe daemon state directory (must be a real directory): ${dirPath}`);
  }
  if (typeof process.getuid === 'function' && stat.uid !== process.getuid()) {
    throw new Error(`Unsafe daemon state directory owner (uid ${stat.uid} !== ${process.getuid()}): ${dirPath}`);
  }
}

function sweepStaleIpcFiles(dirPath: string, maxAgeMs = IPC_STALE_FILE_TTL_MS): void {
  const now = Date.now();
  let entries: string[];
  try {
    entries = fs.readdirSync(dirPath);
  } catch {
    return;
  }
  for (const name of entries) {
    const inflightMatch = IPC_INFLIGHT_RE.exec(name);
    if (!name.endsWith('.json') && !name.includes('.tmp') && !inflightMatch) continue;
    if (inflightMatch) {
      const ownerPid = Number(inflightMatch[2]);
      if (ownerPid === process.pid || isPidAlive(ownerPid)) continue;
    }
    const fullPath = path.join(dirPath, name);
    try {
      const st = fs.lstatSync(fullPath);
      if (now - st.mtimeMs >= maxAgeMs) {
        fs.rmSync(fullPath, { force: true });
      }
    } catch {
      // ignore concurrent unlink
    }
  }
}

export async function startAgentDaemon({
  stateRoot = process.env.OPL_BRIDGE_STATE_DIR || DEFAULT_BRIDGE_STATE_DIR,
  persistentStateDir,
  enableUnixSocket = process.env.OPL_DAEMON_DISABLE_UNIX_SOCKET !== '1',
  enableFileIpc = process.env.OPL_DAEMON_DISABLE_FILE_IPC !== '1',
  enableHttpMcp,
  httpHost = process.env.OPL_MCP_HTTP_HOST || '127.0.0.1',
  httpPort,
  autoProvisionMcp,
  ipcPollMs = 40,
  stateKeepaliveMs = DEFAULT_STATE_KEEPALIVE_MS,
}: StartDaemonOptions = {}): Promise<RunningDaemon> {
  delete process.env.OPL_FLEET_BRIDGE_EMBEDDED;
  delete process.env.OPL_FLEET_BRIDGE_PARENT_PID;
  const paths = getDaemonPaths(stateRoot, persistentStateDir);
  fs.mkdirSync(paths.stateRoot, { recursive: true, mode: 0o700 });
  assertSafeOwnedDirectory(paths.stateRoot);
  fs.mkdirSync(paths.ipcReqDir, { recursive: true, mode: 0o700 });
  fs.mkdirSync(paths.ipcResDir, { recursive: true, mode: 0o700 });
  for (const dirPath of [paths.stateRoot, paths.ipcDir, paths.ipcReqDir, paths.ipcResDir]) {
    assertSafeOwnedDirectory(dirPath);
    try {
      fs.chmodSync(dirPath, 0o700);
    } catch {
      // ignore
    }
    assertSafeOwnedDirectory(dirPath);
  }
  if (enableUnixSocket) {
    const socketLive = await probeLiveUnixSocket(paths.socketPath);
    if (socketLive) {
      const conflictErr = new Error(
        `Active opl-agent-daemon already listening on Unix socket: ${paths.socketPath}`,
      ) as NodeJS.ErrnoException;
      conflictErr.code = 'EADDRINUSE';
      throw conflictErr;
    }
  }
  if (enableFileIpc) {
    recoverOrphanedInflightRequests(paths.ipcReqDir, paths.ipcResDir);
  }
  sweepStaleIpcFiles(paths.ipcReqDir);
  sweepStaleIpcFiles(paths.ipcResDir);
  try {
    recoverPendingQueueOnStartup(paths.stateRoot);
  } catch {
    // fail-open if pending queue recovery hits transient filesystem contention
  }

  const token = ensureTokenPair(paths.tokenPath, paths.persistentTokenPath, paths.persistentStateDir);
  const httpToken = ensureTokenPair(
    paths.httpTokenPath,
    paths.persistentHttpTokenPath,
    paths.persistentStateDir,
  );
  const matrixViewToken = ensureTokenPair(
    paths.matrixViewTokenPath,
    paths.persistentMatrixViewTokenPath,
    paths.persistentStateDir,
  );
  const jobManager = new JobManager(stateRoot);
  const desktopBridge = new DesktopBridgeManager();
  const geminiSupervisor = new GeminiSupervisorManager({
    stateRoot: paths.stateRoot,
    persistentDir: paths.persistentStateDir
      ? path.join(path.dirname(paths.persistentStateDir), 'gemini-supervisor')
      : path.join(paths.stateRoot, 'gemini-supervisor'),
    tokenProvider: () => token,
    desktopBridge,
  });
  const startedAt = new Date().toISOString();

  const isDefaultProductionState = path.resolve(stateRoot) === path.resolve(DEFAULT_BRIDGE_STATE_DIR);
  const envPortRaw = (process.env.OPL_MCP_HTTP_PORT || '').trim();
  const resolvedHttpPort =
    httpPort !== undefined
      ? httpPort
      : envPortRaw !== ''
        ? Number(envPortRaw)
        : DEFAULT_MCP_HTTP_PORT;
  const shouldStartHttpMcp =
    enableHttpMcp !== undefined
      ? enableHttpMcp
      : process.env.OPL_DISABLE_HTTP_MCP === '1'
        ? false
        : httpPort !== undefined || envPortRaw !== '' || isDefaultProductionState;

  let httpServer: RunningMcpHttpServer | null = null;
  if (shouldStartHttpMcp && Number.isFinite(resolvedHttpPort) && resolvedHttpPort >= 0) {
    try {
      httpServer = await startMcpHttpServer({
        host: httpHost,
        port: resolvedHttpPort,
        tokens: [httpToken, token],
        matrixViewTokens: [matrixViewToken],
        jobManager,
        desktopBridge,
        version: DAEMON_VERSION,
      });
    } catch (err) {
      const code = (err as NodeJS.ErrnoException)?.code;
      if (enableHttpMcp === true || httpPort !== undefined) {
        throw err;
      }
      process.stderr.write(
        `[opl-agent-daemon] HTTP MCP server skipped (${code || (err instanceof Error ? err.message : String(err))}).\n`,
      );
    }
  }

  function runAutoProvisionOnce(options?: {
    approvalPolicy?: McpApprovalPolicy;
    targets?: ProvisionClientId[];
    fdaGranted?: boolean;
  }) {
    const resolvedFda =
      options?.fdaGranted !== undefined ? options.fdaGranted : hasLocalFullDiskAccess();
    const summary = provisionMcpClients({
      stateRoot: paths.stateRoot,
      approvalPolicy: options?.approvalPolicy ?? resolveMcpApprovalPolicy(),
      httpMcpUrl: httpServer?.mcpUrl ?? null,
      fdaGranted: resolvedFda,
      ...(options?.targets ? { targets: options.targets } : {}),
    });
    try {
      atomicWriteJson(paths.provisionSummaryPath, summary);
      if (paths.persistentStateDir) {
        atomicWriteJson(path.join(paths.persistentStateDir, 'mcp-provision.json'), summary);
      }
    } catch {
      // ignore summary persistence issues
    }
    return summary;
  }

  async function handleRpc(req: DaemonRpcRequest): Promise<DaemonRpcResponse> {
    if (!req || typeof req !== 'object') {
      return { id: null, ok: false, error: 'Invalid request payload.' };
    }
    if (!safeTokenEqual(req.token, token)) {
      return { id: req.id ?? null, ok: false, error: 'Unauthorized daemon token.' };
    }
    if (req.action === 'ping') {
      return {
        id: req.id ?? null,
        ok: true,
        result: {
          pong: true,
          pid: process.pid,
          version: DAEMON_VERSION,
          started_at: startedAt,
          desktop_bridge: true,
          http_mcp_url: httpServer?.mcpUrl ?? null,
          approval_policy: resolveMcpApprovalPolicy(),
          desktop: desktopBridge.getStatus(),
          codex: jobManager.sharedCodexClient?.getStats?.() ?? null,
        },
      };
    }
    if (req.action === 'list_tools') {
      try {
        const profile = req.profile === 'runner' || req.profile === 'remote' ? req.profile : 'fleet';
        const policy = resolveMcpApprovalPolicy();
        const tools: Array<Record<string, unknown>> = [];
        const runnerToolNames: string[] = [];
        const remoteToolNames: string[] = [];
        if (profile === 'runner' || profile === 'fleet') {
          const rTools = buildRunnerTools(getRegisteredBackendIds());
          for (const t of rTools) {
            runnerToolNames.push(t.name);
            tools.push(t as unknown as Record<string, unknown>);
          }
        }
        if (profile === 'remote' || profile === 'fleet') {
          const inventory = (await executeRemoteComputeTool('list_remote_hosts', {}).catch(() => null)) as {
            hosts?: Array<{ host_id: string; preferred_for?: string[] }>;
          } | null;
          const hosts = inventory?.hosts ?? [];
          const hostIds = hosts.map((h) => h.host_id);
          const preferTags = Array.from(
            new Set(hosts.flatMap((h) => (Array.isArray(h.preferred_for) ? h.preferred_for : []))),
          ).sort();
          const remTools = remoteTools(hostIds, preferTags, policy);
          for (const t of remTools) {
            remoteToolNames.push(t.name);
            tools.push(t as unknown as Record<string, unknown>);
          }
        }
        return {
          id: req.id ?? null,
          ok: true,
          result: {
            tools,
            version: DAEMON_VERSION,
            runner_tool_names: runnerToolNames,
            remote_tool_names: remoteToolNames,
          },
        };
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        return { id: req.id ?? null, ok: false, error: message };
      }
    }
    if (req.action === 'refresh_fuel_quota') {
      try {
        const refreshed = await refreshFuelQuotaCacheOnce(undefined, {
          force: req.force !== false,
        });
        return { id: req.id ?? null, ok: true, result: { refreshed } };
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        return { id: req.id ?? null, ok: false, error: message };
      }
    }
    if (req.action === 'provision_mcp') {
      try {
        const summary = runAutoProvisionOnce({
          approvalPolicy: req.approval_policy,
          targets: req.targets,
        });
        return { id: req.id ?? null, ok: true, result: summary };
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        return { id: req.id ?? null, ok: false, error: message };
      }
    }
    if (req.action === 'set_mcp_policy') {
      try {
        const persisted = writePersistedMcpPolicyState({
          ...(req.approval_policy ? { approval_policy: req.approval_policy } : {}),
          ...(typeof req.auto_approve_ui === 'boolean' ? { auto_approve_ui: req.auto_approve_ui } : {}),
        });
        meta.approval_policy = resolveMcpApprovalPolicy();
        refreshStateFiles();
        const provision =
          req.approval_policy && isDefaultProductionState
            ? runAutoProvisionOnce({ approvalPolicy: req.approval_policy })
            : null;
        return {
          id: req.id ?? null,
          ok: true,
          result: { policy: persisted, approval_policy: meta.approval_policy, provision },
        };
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        return { id: req.id ?? null, ok: false, error: message };
      }
    }
    if (req.action === 'desktop_rpc') {
      try {
        const result = await desktopBridge.sendRpc(
          String(req.session_id || ''),
          (req.message || {}) as Record<string, unknown>,
          typeof req.timeout_ms === 'number' ? req.timeout_ms : undefined,
        );
        return { id: req.id ?? null, ok: true, result };
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        return { id: req.id ?? null, ok: false, error: message };
      }
    }
    if (req.action === 'desktop_notify') {
      try {
        const result = desktopBridge.sendNotification(
          String(req.session_id || ''),
          (req.message || {}) as Record<string, unknown>,
        );
        return { id: req.id ?? null, ok: true, result };
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        return { id: req.id ?? null, ok: false, error: message };
      }
    }
    if (req.action === 'desktop_close') {
      try {
        const result = desktopBridge.closeSession(String(req.session_id || ''));
        return { id: req.id ?? null, ok: true, result };
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        return { id: req.id ?? null, ok: false, error: message };
      }
    }
    if (req.action === 'gemini_supervisor_inspect') {
      try {
        const args = (req.args || {}) as Record<string, unknown>;
        const result = await geminiSupervisor.inspect({
          includeControls: args.include_controls === true,
        });
        return { id: req.id ?? null, ok: true, result };
      } catch (err) {
        return { id: req.id ?? null, ok: false, error: err instanceof Error ? err.message : String(err) };
      }
    }
    if (req.action === 'gemini_supervisor_config') {
      try {
        const args = (req.args || {}) as Record<string, unknown>;
        const hasUpdate = typeof args.default_model === 'string' || typeof args.require_task_mode === 'boolean';
        const result = hasUpdate
          ? geminiSupervisor.updateConfig({
              defaultModel: typeof args.default_model === 'string' ? args.default_model : undefined,
              requireTaskMode: typeof args.require_task_mode === 'boolean' ? args.require_task_mode : undefined,
            })
          : geminiSupervisor.getConfig();
        return { id: req.id ?? null, ok: true, result };
      } catch (err) {
        return { id: req.id ?? null, ok: false, error: err instanceof Error ? err.message : String(err) };
      }
    }
    if (req.action === 'gemini_supervisor_start') {
      try {
        const args = (req.args || {}) as Record<string, unknown>;
        const result = await geminiSupervisor.startTask({
          workdir: String(args.workdir || process.cwd()),
          prompt: String(args.prompt || ''),
          name: typeof args.name === 'string' ? args.name : undefined,
          ownerConversationId: typeof args.owner_conversation_id === 'string' ? args.owner_conversation_id : null,
          windowTitleContains: typeof args.window_title_contains === 'string' ? args.window_title_contains : undefined,
          windowIndex: typeof args.window_index === 'number' ? args.window_index : undefined,
          newChat: args.new_chat === true,
          allowCuaFallback: args.allow_cua_fallback === true,
          model: typeof args.model === 'string' ? args.model : undefined,
          requireTaskMode: typeof args.require_task_mode === 'boolean' ? args.require_task_mode : undefined,
        });
        return { id: req.id ?? null, ok: true, result };
      } catch (err) {
        const msg = err instanceof Error ? err.message : String(err);
        const diag = (err as { diagnostic?: unknown })?.diagnostic;
        return {
          id: req.id ?? null,
          ok: false,
          error: diag ? `${msg} :: ${JSON.stringify(diag)}` : msg,
          ...(diag !== undefined ? { result: { diagnostic: diag } } : {}),
        };
      }
    }
    if (req.action === 'gemini_supervisor_send') {
      try {
        const args = (req.args || {}) as Record<string, unknown>;
        const result = await geminiSupervisor.sendFollowUp({
          taskId: String(args.task_id || ''),
          prompt: String(args.prompt || ''),
          ownerConversationId: typeof args.owner_conversation_id === 'string' ? args.owner_conversation_id : null,
          allowCuaFallback: args.allow_cua_fallback === true,
        });
        return { id: req.id ?? null, ok: true, result };
      } catch (err) {
        return { id: req.id ?? null, ok: false, error: err instanceof Error ? err.message : String(err) };
      }
    }
    if (req.action === 'gemini_supervisor_wait') {
      try {
        const args = (req.args || {}) as Record<string, unknown>;
        const result = await geminiSupervisor.waitForTask({
          taskId: String(args.task_id || ''),
          afterCursor: typeof args.after_cursor === 'string' ? args.after_cursor : null,
          events: args.events === 'milestone' ? 'milestone' : 'critical',
          timeoutSec: typeof args.timeout_sec === 'number' ? args.timeout_sec : 0,
          stallTimeoutSec: typeof args.stall_timeout_sec === 'number' ? args.stall_timeout_sec : 0,
        });
        return { id: req.id ?? null, ok: true, result };
      } catch (err) {
        return { id: req.id ?? null, ok: false, error: err instanceof Error ? err.message : String(err) };
      }
    }
    if (req.action === 'gemini_supervisor_inbox') {
      try {
        const args = (req.args || {}) as Record<string, unknown>;
        const result = geminiSupervisor.getInbox({
          conversationId: typeof args.conversation_id === 'string' ? args.conversation_id : null,
          ack: args.ack !== false,
        });
        return { id: req.id ?? null, ok: true, result };
      } catch (err) {
        return { id: req.id ?? null, ok: false, error: err instanceof Error ? err.message : String(err) };
      }
    }
    if (req.action === 'gemini_supervisor_respond') {
      try {
        const args = (req.args || {}) as Record<string, unknown>;
        const result = geminiSupervisor.respondToQuestion({
          reqId: String(args.req_id || ''),
          answer: String(args.answer ?? ''),
        });
        return { id: req.id ?? null, ok: true, result };
      } catch (err) {
        return { id: req.id ?? null, ok: false, error: err instanceof Error ? err.message : String(err) };
      }
    }
    if (req.action === 'gemini_supervisor_interrupt') {
      try {
        const args = (req.args || {}) as Record<string, unknown>;
        const result = await geminiSupervisor.interruptTask(String(args.task_id || ''));
        return { id: req.id ?? null, ok: true, result };
      } catch (err) {
        return { id: req.id ?? null, ok: false, error: err instanceof Error ? err.message : String(err) };
      }
    }
    if (req.action === 'gemini_supervisor_status') {
      try {
        const args = (req.args || {}) as Record<string, unknown>;
        const result = geminiSupervisor.getTaskStatus(String(args.task_id || ''));
        return { id: req.id ?? null, ok: true, result };
      } catch (err) {
        return { id: req.id ?? null, ok: false, error: err instanceof Error ? err.message : String(err) };
      }
    }
    if (req.action === 'gemini_supervisor_tasks') {
      try {
        const args = (req.args || {}) as Record<string, unknown>;
        const result = geminiSupervisor.listTasks(typeof args.limit === 'number' ? args.limit : 20);
        return { id: req.id ?? null, ok: true, result };
      } catch (err) {
        return { id: req.id ?? null, ok: false, error: err instanceof Error ? err.message : String(err) };
      }
    }
    if (req.action === 'gemini_supervisor_result') {
      try {
        const args = (req.args || {}) as Record<string, unknown>;
        const result = geminiSupervisor.getResult({
          taskId: String(args.task_id || ''),
          turnSeq: typeof args.turn_seq === 'number' ? args.turn_seq : undefined,
          offset: typeof args.offset === 'number' ? args.offset : 0,
          limit: typeof args.limit === 'number' ? args.limit : undefined,
        });
        return { id: req.id ?? null, ok: true, result };
      } catch (err) {
        return { id: req.id ?? null, ok: false, error: err instanceof Error ? err.message : String(err) };
      }
    }
    if (req.action === 'gemini_supervisor_callback') {
      try {
        const args = (req.args || {}) as Record<string, unknown>;
        const rawKind = String(args.kind || 'progress');
        const kind = (['progress', 'question', 'completed', 'failed'].includes(rawKind) ? rawKind : 'progress') as
          | 'progress'
          | 'question'
          | 'completed'
          | 'failed';
        const result = await geminiSupervisor.handleCallback({
          taskId: String(args.task_id || ''),
          turnSeq: typeof args.turn_seq === 'number' ? args.turn_seq : undefined,
          kind,
          message: typeof args.message === 'string' ? args.message : undefined,
          summaryFile: typeof args.summary_file === 'string' ? args.summary_file : undefined,
          waitReply: args.wait_reply === true,
          timeoutSec: typeof args.timeout_sec === 'number' ? args.timeout_sec : undefined,
        });
        return { id: req.id ?? null, ok: true, result };
      } catch (err) {
        return { id: req.id ?? null, ok: false, error: err instanceof Error ? err.message : String(err) };
      }
    }
    if (req.action === 'gemini_supervisor_hook_poll') {
      try {
        const args = (req.args || {}) as Record<string, unknown>;
        const eventName = args.hook_event_name === 'Stop' ? 'Stop' : 'PreInvocation';
        const result = geminiSupervisor.pollHook({
          conversationId: String(args.conversation_id || ''),
          hookEventName: eventName,
          fullyIdle: args.fully_idle === true,
        });
        return { id: req.id ?? null, ok: true, result };
      } catch {
        return { id: req.id ?? null, ok: true, result: { action: 'none' } };
      }
    }
    if (req.action === 'tool' || req.action === 'remote_tool') {
      try {
        const result = req.action === 'remote_tool'
          ? await executeRemoteComputeTool(String(req.name || ''), req.args || {})
          : await executeRunnerTool(jobManager, String(req.name || ''), req.args || {});
        if (req.action === 'remote_tool' && (req.name === 'remote_host_power' || req.name === 'remote_job_start' || req.name === 'remote_repo_run' || req.name === 'remote_queue')) {
          void probeFleetNodesForBridge(paths.stateRoot).catch(() => {});
        }
        return { id: req.id ?? null, ok: true, result };
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        return { id: req.id ?? null, ok: false, error: message };
      }
    }
    return { id: req.id ?? null, ok: false, error: `Unknown daemon action: ${req.action}` };
  }

  let server: net.Server | null = null;
  let socketActive = false;
  const activeUnixConns = new Set<net.Socket>();
  if (enableUnixSocket) {
    try {
      fs.rmSync(paths.socketPath, { force: true });
    } catch {
      // ignore
    }
    const unixServer = net.createServer((conn) => {
      activeUnixConns.add(conn);
      conn.once('close', () => {
        activeUnixConns.delete(conn);
      });
      conn.setEncoding('utf8');
      conn.on('error', () => {
        // ignore broken client connections
      });
      let buf = '';
      conn.on('data', (chunk: string) => {
        buf += chunk;
        if (Buffer.byteLength(buf, 'utf8') > MAX_RPC_LINE_BYTES) {
          if (!conn.destroyed && conn.writable) {
            conn.end(
              `${JSON.stringify({ id: null, ok: false, error: 'Request payload too large' })}\n`,
            );
          } else {
            conn.destroy();
          }
          buf = '';
          return;
        }
        let idx: number;
        while ((idx = buf.indexOf('\n')) !== -1) {
          const line = buf.slice(0, idx).trim();
          buf = buf.slice(idx + 1);
          if (!line) continue;
          void (async () => {
            let req: DaemonRpcRequest;
            try {
              req = JSON.parse(line) as DaemonRpcRequest;
            } catch {
              if (!conn.destroyed && conn.writable) {
                conn.write(`${JSON.stringify({ id: null, ok: false, error: 'Invalid JSON' })}\n`);
              }
              return;
            }
            const resp = await handleRpc(req);
            if (!conn.destroyed && conn.writable) {
              conn.write(`${JSON.stringify(resp)}\n`);
            }
          })();
        }
      });
    });
    server = unixServer;

    try {
      await new Promise<void>((resolve, reject) => {
        unixServer.once('error', reject);
        unixServer.listen(paths.socketPath, () => {
          unixServer.off('error', reject);
          resolve();
        });
      });
      try {
        fs.chmodSync(paths.socketPath, 0o600);
      } catch {
        // ignore
      }
      socketActive = true;
      unixServer.on('error', () => {
        socketActive = false;
        syncIpcPolling();
      });
      unixServer.on('close', () => {
        socketActive = false;
        syncIpcPolling();
      });
    } catch (err) {
      server = null;
      const errCode = (err as NodeJS.ErrnoException)?.code;
      if (!enableFileIpc || (errCode !== 'EPERM' && errCode !== 'EACCES')) {
        if (httpServer) await httpServer.stop().catch(() => {});
        throw err;
      }
      process.stderr.write(
        `[opl-agent-daemon] Unix socket unavailable (${errCode}); running in file-queue IPC mode.\n`,
      );
    }
  }

  const inflightFiles = new Set<string>();
  let ipcWatcher: fs.FSWatcher | null = null;
  let ipcTimer: ReturnType<typeof setInterval> | null = null;
  let ipcPollActiveIntervalMs: number | null = null;
  let closed = false;

  const syncIpcPolling = () => {
    if (!enableFileIpc || closed) {
      if (ipcTimer) {
        clearInterval(ipcTimer);
        ipcTimer = null;
        ipcPollActiveIntervalMs = null;
      }
      return;
    }
    // Disable the 40ms synchronous readdirSync poller whenever Unix socket transport
    // is active and fs.watch is healthy; piggyback safety sweeps on the 120s GC timer.
    const desiredIntervalMs =
      socketActive && ipcWatcher !== null
        ? null
        : ipcWatcher !== null || socketActive
          ? Math.max(ipcPollMs, 250)
          : ipcPollMs;
    if (desiredIntervalMs === ipcPollActiveIntervalMs) {
      if (ipcTimer && socketActive) {
        ipcTimer.unref();
      }
      return;
    }
    if (ipcTimer) {
      clearInterval(ipcTimer);
      ipcTimer = null;
    }
    ipcPollActiveIntervalMs = desiredIntervalMs;
    if (desiredIntervalMs !== null) {
      ipcTimer = setInterval(scanFileQueue, desiredIntervalMs);
      if (socketActive) {
        ipcTimer.unref();
      }
    }
  };

  const scanFileQueue = () => {
    let entries: string[];
    try {
      entries = fs.readdirSync(paths.ipcReqDir);
    } catch {
      return;
    }
    for (const entry of entries) {
      if (!entry.endsWith('.json') || inflightFiles.has(entry)) continue;
      const reqPath = path.join(paths.ipcReqDir, entry);
      const inflightPath = `${reqPath}.inflight.${process.pid}`;
      const resPath = path.join(paths.ipcResDir, entry);
      try {
        fs.renameSync(reqPath, inflightPath);
      } catch {
        continue;
      }
      inflightFiles.add(entry);
      void (async () => {
        try {
          const raw = fs.readFileSync(inflightPath, 'utf8');
          let req: DaemonRpcRequest;
          try {
            req = JSON.parse(raw) as DaemonRpcRequest;
          } catch {
            atomicWriteJson(resPath, { id: null, ok: false, error: 'Invalid JSON' });
            fs.rmSync(inflightPath, { force: true });
            return;
          }
          let resp: DaemonRpcResponse;
          try {
            resp = await handleRpc(req);
          } catch (err) {
            resp = {
              id: req?.id ?? null,
              ok: false,
              error: err instanceof Error ? err.message : String(err),
            };
          }
          atomicWriteJson(resPath, resp);
          fs.rmSync(inflightPath, { force: true });
        } catch {
          // Keep inflightPath intact if resPath write failed so recovery replays safely.
        } finally {
          inflightFiles.delete(entry);
        }
      })();
    }
  };

  let ipcGcTimer: ReturnType<typeof setInterval> | null = null;
  if (enableFileIpc) {
    try {
      ipcWatcher = fs.watch(paths.ipcReqDir, () => scanFileQueue());
      ipcWatcher.on('error', () => {
        const failed = ipcWatcher;
        ipcWatcher = null;
        if (failed) {
          try {
            failed.close();
          } catch {
            // ignore
          }
        }
        syncIpcPolling();
      });
    } catch {
      ipcWatcher = null;
    }
    syncIpcPolling();
    ipcGcTimer = setInterval(() => {
      scanFileQueue();
      recoverOrphanedInflightRequests(paths.ipcReqDir, paths.ipcResDir);
      sweepStaleIpcFiles(paths.ipcReqDir);
      sweepStaleIpcFiles(paths.ipcResDir);
    }, 120_000);
    ipcGcTimer.unref();
    scanFileQueue();
  }

  const meta: DaemonMeta = {
    pid: process.pid,
    version: DAEMON_VERSION,
    started_at: startedAt,
    socket_path: socketActive ? paths.socketPath : null,
    ipc_dir: enableFileIpc ? paths.ipcDir : null,
    allowed_roots: process.env.OPL_DAEMON_ALLOWED_ROOTS || null,
    http_mcp_url: httpServer?.mcpUrl ?? null,
    approval_policy: resolveMcpApprovalPolicy(),
  };

  function refreshStateFiles(): void {
    if (closed) return;
    meta.approval_policy = resolveMcpApprovalPolicy();
    const now = new Date();
    try {
      fs.mkdirSync(paths.stateRoot, { recursive: true, mode: 0o700 });
      fs.mkdirSync(paths.ipcReqDir, { recursive: true, mode: 0o700 });
      fs.mkdirSync(paths.ipcResDir, { recursive: true, mode: 0o700 });
      for (const dirPath of [paths.stateRoot, paths.ipcDir, paths.ipcReqDir, paths.ipcResDir]) {
        assertSafeOwnedDirectory(dirPath);
        try {
          fs.chmodSync(dirPath, 0o700);
        } catch {
          // ignore
        }
      }
      if (readValidToken(paths.tokenPath) !== token) {
        atomicWriteText(paths.tokenPath, `${token}\n`);
      }
      if (readValidToken(paths.httpTokenPath) !== httpToken) {
        atomicWriteText(paths.httpTokenPath, `${httpToken}\n`);
      }
      if (readValidToken(paths.matrixViewTokenPath) !== matrixViewToken) {
        atomicWriteText(paths.matrixViewTokenPath, `${matrixViewToken}\n`);
      }
      const hotHostExec = path.join(paths.stateRoot, 'bin', 'opl-host-exec');
      const hotHostExecMjs = path.join(paths.stateRoot, 'bin', 'opl-host-exec.mjs');
      let hostExecOutdated = !fs.existsSync(hotHostExec);
      if (!hostExecOutdated) {
        try {
          hostExecOutdated = !fs.readFileSync(hotHostExecMjs, 'utf8').includes('--gemini-event');
        } catch {
          hostExecOutdated = true;
        }
      }
      if (hostExecOutdated) {
        stagePhysicalHostExecBundle(undefined, path.join(paths.stateRoot, 'bin'));
      }
      atomicWriteJson(paths.metaPath, meta);
      if (paths.persistentStateDir && paths.persistentTokenPath && paths.persistentMetaPath) {
        fs.mkdirSync(paths.persistentStateDir, { recursive: true, mode: 0o700 });
        assertSafeOwnedDirectory(paths.persistentStateDir);
        try {
          fs.chmodSync(paths.persistentStateDir, 0o700);
        } catch {
          // ignore
        }
        if (readValidToken(paths.persistentTokenPath) !== token) {
          atomicWriteText(paths.persistentTokenPath, `${token}\n`);
        }
        if (
          paths.persistentHttpTokenPath &&
          readValidToken(paths.persistentHttpTokenPath) !== httpToken
        ) {
          atomicWriteText(paths.persistentHttpTokenPath, `${httpToken}\n`);
        }
        if (
          paths.persistentMatrixViewTokenPath &&
          readValidToken(paths.persistentMatrixViewTokenPath) !== matrixViewToken
        ) {
          atomicWriteText(paths.persistentMatrixViewTokenPath, `${matrixViewToken}\n`);
        }
        atomicWriteJson(paths.persistentMetaPath, meta);
      }
    } catch {
      // ignore transient filesystem errors during background keepalive
    }
    for (const target of [
      paths.stateRoot,
      paths.ipcDir,
      paths.ipcReqDir,
      paths.ipcResDir,
      paths.tokenPath,
      paths.httpTokenPath,
      paths.matrixViewTokenPath,
      paths.metaPath,
      paths.persistentStateDir,
      paths.persistentTokenPath,
      paths.persistentHttpTokenPath,
      paths.persistentMatrixViewTokenPath,
      paths.persistentMetaPath,
    ]) {
      if (!target) continue;
      try {
        fs.utimesSync(target, now, now);
      } catch {
        // ignore
      }
    }
  }

  refreshStateFiles();

  const shouldAutoProvision =
    autoProvisionMcp !== undefined
      ? autoProvisionMcp
      : isDefaultProductionState && process.env.OPL_AUTO_PROVISION_MCP !== '0';
  if (shouldAutoProvision) {
    setImmediate(() => {
      if (closed) return;
      try {
        const fdaGranted = hasLocalFullDiskAccess();
        runAutoProvisionOnce({
          targets: ['gemini', 'claude', 'codex', 'cursor'],
          fdaGranted,
        });
      } catch {
        // never crash daemon on optional client config provisioning
      }
    });
  }

  let stateKeepaliveTimer: ReturnType<typeof setInterval> | null = null;
  if (stateKeepaliveMs > 0) {
    stateKeepaliveTimer = setInterval(refreshStateFiles, stateKeepaliveMs);
    stateKeepaliveTimer.unref();
  }

  let fleetProbeTimer: ReturnType<typeof setInterval> | null = null;
  let fuelCacheTimer: ReturnType<typeof setInterval> | null = null;
  let remoteReaperTimer: ReturnType<typeof setInterval> | null = null;
  let cockpitRelay: RunningCockpitMatrixRelay | null = null;
  try {
    cockpitRelay = startCockpitMatrixRelay();
  } catch {
    cockpitRelay = null;
  }
  let wolRelay: RunningWolRelay | null = null;
  if (process.env.OPL_DISABLE_WOL_RELAY !== '1') {
    try {
      wolRelay = await startWolRelay();
    } catch {
      wolRelay = null;
    }
  }
  if (process.env.OPL_DISABLE_FLEET_BACKGROUND_PROBE !== '1') {
    void probeFleetNodesForBridge(paths.stateRoot).catch(() => {});
    void refreshFuelQuotaCacheOnce().catch(() => {});
    fleetProbeTimer = setInterval(() => {
      void probeFleetNodesForBridge(paths.stateRoot).catch(() => {});
    }, 45_000);
    fleetProbeTimer.unref();
    fuelCacheTimer = setInterval(() => {
      void refreshFuelQuotaCacheOnce().catch(() => {});
    }, 180_000);
    fuelCacheTimer.unref();
  }
  let reaperCycleInFlight = false;
  const runReapAndDrainCycle = async () => {
    if (closed || reaperCycleInFlight) return;
    reaperCycleInFlight = true;
    try {
      await reapInflightRemoteJobsOnce(paths.stateRoot).catch(() => {});
      await drainPendingRemoteQueueOnce(paths.stateRoot).catch(() => {});
    } finally {
      reaperCycleInFlight = false;
    }
  };
  if (process.env.OPL_DISABLE_REMOTE_JOB_REAPER !== '1') {
    void runReapAndDrainCycle();
    remoteReaperTimer = setInterval(() => {
      void runReapAndDrainCycle();
    }, 5_000);
    remoteReaperTimer.unref();
  }

  async function stop(): Promise<void> {
    if (closed) return;
    closed = true;
    if (stateKeepaliveTimer) clearInterval(stateKeepaliveTimer);
    if (ipcTimer) clearInterval(ipcTimer);
    if (ipcGcTimer) clearInterval(ipcGcTimer);
    if (fleetProbeTimer) clearInterval(fleetProbeTimer);
    if (fuelCacheTimer) clearInterval(fuelCacheTimer);
    if (remoteReaperTimer) clearInterval(remoteReaperTimer);
    if (ipcWatcher) {
      try {
        ipcWatcher.close();
      } catch {
        // ignore
      }
    }
    if (httpServer) {
      try {
        await httpServer.stop();
      } catch {
        // ignore
      }
    }
    if (server) {
      const closingServer = server;
      for (const conn of activeUnixConns) {
        try {
          conn.destroy();
        } catch {
          // ignore
        }
      }
      activeUnixConns.clear();
      await Promise.race([
        new Promise<void>((resolve) => closingServer.close(() => resolve())),
        new Promise<void>((resolve) => {
          const t = setTimeout(resolve, 1500);
          t.unref();
        }),
      ]);
    }
    geminiSupervisor.shutdown();
    try {
      await desktopBridge.shutdown();
    } catch {
      // ignore
    }
    cockpitRelay?.stop();
    if (wolRelay) {
      await wolRelay.stop().catch(() => {});
    }
    matrixBus.shutdown();
    closePendingQueueConnections(paths.stateRoot);
    try {
      await jobManager.shutdown();
    } catch {
      // ignore
    }

    const ownsDiskMetaFile = (metaFilePath: string | null): boolean => {
      if (!metaFilePath) return false;
      try {
        const raw = fs.readFileSync(metaFilePath, 'utf8');
        const diskMeta = JSON.parse(raw) as { pid?: unknown };
        if (typeof diskMeta?.pid === 'number' && diskMeta.pid !== process.pid) {
          return false;
        }
      } catch {
        // File missing or corrupt -> safe to clean up if owned
      }
      return true;
    };

    const canRemoveMeta = ownsDiskMetaFile(paths.metaPath);
    const canRemovePersistentMeta = ownsDiskMetaFile(paths.persistentMetaPath);
    if (canRemoveMeta) {
      for (const filePath of [paths.socketPath, paths.metaPath]) {
        if (!filePath) continue;
        try {
          fs.rmSync(filePath, { force: true });
        } catch {
          // ignore
        }
      }
    }
    if (canRemovePersistentMeta && paths.persistentMetaPath) {
      try {
        fs.rmSync(paths.persistentMetaPath, { force: true });
      } catch {
        // ignore
      }
    }
  }

  return {
    meta,
    paths,
    token,
    httpToken,
    matrixViewToken,
    httpServer,
    jobManager,
    geminiSupervisor,
    refreshStateFiles,
    stop,
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const daemon = await startAgentDaemon();
  process.stderr.write(
    `[opl-agent-daemon] listening pid=${daemon.meta.pid} socket=${daemon.meta.socket_path || 'disabled'} ipc=${daemon.meta.ipc_dir || 'disabled'} http=${daemon.meta.http_mcp_url || 'disabled'} policy=${daemon.meta.approval_policy}\n`,
  );

  const shutdown = async (signal: string) => {
    process.stderr.write(`[opl-agent-daemon] received ${signal}, shutting down...\n`);
    const forceExit = setTimeout(() => {
      process.stderr.write(`[opl-agent-daemon] shutdown watchdog timed out, exiting cleanly.\n`);
      process.exit(0);
    }, 4000);
    forceExit.unref();
    await daemon.stop();
    clearTimeout(forceExit);
    process.exit(0);
  };
  process.once('SIGINT', () => void shutdown('SIGINT'));
  process.once('SIGTERM', () => void shutdown('SIGTERM'));
}
