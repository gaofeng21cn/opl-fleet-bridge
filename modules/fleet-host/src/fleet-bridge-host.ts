import crypto from 'node:crypto';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import os from 'node:os';
import path from 'node:path';
import type { DatabaseSync as DatabaseSyncType } from 'node:sqlite';
import {
  matrixBus,
  type MatrixBridgeNodeBrief,
  type MatrixPendingQueueBrief,
} from './matrix-bus.ts';
import { listPendingJobs, pendingQueueDbPath } from './pending-queue.ts';
import type { TimeoutReason } from './task-telemetry.ts';

export interface BridgeDispatchRecord {
  run_id: string;
  origin_node: string;
  origin_carrier: string;
  origin_context: string | null;
  executed_on: string;
  route_channel: string | null;
  command_summary: string;
  status: 'started' | 'completed' | 'failed' | 'timed_out' | 'unknown';
  started_at: string;
  finished_at: string;
  duration_ms: number;
  exit_code: number | null;
  woken: boolean;
  fallback: boolean;
  timeout_reason?: TimeoutReason | null;
  failure_excerpt?: string | null;
  promoted_job_id?: string | null;
}

export interface BridgeNotificationEvent {
  id: string;
  category: 'opl.fleet.dispatch.started' | 'opl.fleet.dispatch.finished' | 'opl.fleet.power.fallback';
  title: string;
  subtitle?: string;
  body: string;
  created_at: string;
}

export interface InflightRemoteJobEntry {
  job_id: string;
  run_id?: string;
  kind?: 'exec' | 'job' | 'repo_sync' | 'repo_job';
  host_id: string;
  started_at: string;
  summary: string;
  cwd?: string;
  origin_node?: string;
  origin_carrier?: string;
  origin_context?: string;
  route_channel?: string | null;
  woken?: boolean;
  slots?: number;
  exclusive_node?: boolean;
  exclusive_tags?: string[];
  lease_id?: string;
}

export interface BridgeNodeLeaseBrief {
  lease_id: string;
  owner_task: string;
  slots: number;
  exclusive_node: boolean;
  exclusive_tags: string[];
}

export interface BridgeNodeSnapshot {
  node_id: string;
  display_name: string;
  site: string | null;
  network_tier: string | null;
  live_state: 'ready_lan' | 'ready_tailscale' | 'leased' | 'sleeping_wakeable' | 'drift' | 'offline';
  online_live_state?: 'ready_lan' | 'ready_tailscale' | null;
  hardware_summary: string | null;
  labels?: string[];
  cpu_cores?: number | null;
  memory_gb?: number | null;
  gpu_summary?: string | null;
  cpu_model?: string | null;
  active_lease_owner: StringOrNull;
  max_slots?: number | null;
  used_slots?: number;
  available_slots?: number | null;
  exclusive_node_held?: boolean;
  held_exclusive_tags?: string[];
  exclusive_tags?: string[];
  active_lease_count?: number;
  active_leases?: BridgeNodeLeaseBrief[];
  wake_capable: boolean;
  sleep_capable: boolean;
  is_local: boolean;
  priority: number;
}

type StringOrNull = string | null;

export type PendingQueueBrief = MatrixPendingQueueBrief;

export interface FleetHostBridgeSnapshot {
  schema: 'opl_fleet_host_bridge_snapshot.v1';
  updated_at: string;
  remote_running_jobs: number;
  remote_queued_jobs?: number;
  queued_jobs?: PendingQueueBrief[];
  nodes: BridgeNodeSnapshot[];
  recent_dispatches: BridgeDispatchRecord[];
  notifications: BridgeNotificationEvent[];
}

function defaultStateRoot(): string {
  return process.env.OPL_BRIDGE_STATE_DIR || '/tmp/opl-gemini-companion';
}

const heldStateLocks = new Set<string>();
const SYNC_SLEEP_BUF = new Int32Array(new SharedArrayBuffer(4));
let cachedLockDbCtor: typeof DatabaseSyncType | null = null;

function getLockDatabaseSyncCtor(): typeof DatabaseSyncType {
  if (cachedLockDbCtor) return cachedLockDbCtor;
  const req = createRequire(import.meta.url);
  const origEmitWarning = process.emitWarning;
  process.emitWarning = ((warning: string | Error, ...rest: unknown[]) => {
    const msg = typeof warning === 'string' ? warning : warning?.message || '';
    if (msg.includes('SQLite is an experimental feature')) {
      return;
    }
    return (origEmitWarning as (...args: unknown[]) => void).call(process, warning, ...rest);
  }) as typeof process.emitWarning;
  try {
    const mod = req('node:sqlite') as { DatabaseSync: typeof DatabaseSyncType };
    cachedLockDbCtor = mod.DatabaseSync;
    return cachedLockDbCtor;
  } finally {
    process.emitWarning = origEmitWarning;
  }
}

function isSqliteBusyError(err: unknown): boolean {
  const msg = err instanceof Error ? err.message : String(err);
  return /database is locked|SQLITE_BUSY/i.test(msg);
}

function enforceLockFilePermissions(dbPath: string): void {
  for (const suffix of ['', '-wal', '-shm']) {
    const candidate = `${dbPath}${suffix}`;
    try {
      if (fs.existsSync(candidate)) {
        fs.chmodSync(candidate, 0o600);
      }
    } catch {
      // ignore chmod failures on restricted filesystems
    }
  }
}

export function withBridgeStateLock<T>(stateRoot: string, fn: () => T, timeoutMs = 5000): T {
  const resolvedRoot = path.resolve(stateRoot || defaultStateRoot());
  if (heldStateLocks.has(resolvedRoot)) {
    return fn();
  }
  fs.mkdirSync(resolvedRoot, { recursive: true, mode: 0o700 });
  const lockDbPath = path.join(resolvedRoot, '.bridge-state.lock.sqlite');
  const waitBudgetMs = Math.max(100, timeoutMs);
  const deadline = Date.now() + waitBudgetMs;
  const DatabaseSync = getLockDatabaseSyncCtor();
  const db = new DatabaseSync(lockDbPath);
  let transactionStarted = false;

  try {
    enforceLockFilePermissions(lockDbPath);
    while (true) {
      const remainingMs = Math.max(1, deadline - Date.now());
      try {
        db.exec(`PRAGMA busy_timeout = ${remainingMs};`);
        db.exec('PRAGMA journal_mode = WAL;');
        db.exec('PRAGMA synchronous = NORMAL;');
        db.exec('PRAGMA foreign_keys = ON;');
        db.exec('CREATE TABLE IF NOT EXISTS lock_meta (id INTEGER PRIMARY KEY CHECK (id = 1));');
        db.exec('BEGIN IMMEDIATE;');
        transactionStarted = true;
        break;
      } catch (err) {
        if (!isSqliteBusyError(err)) {
          throw err;
        }
        if (Date.now() >= deadline) {
          throw new Error(`Timed out acquiring bridge state lock at ${lockDbPath} after ${waitBudgetMs}ms`, {
            cause: err,
          });
        }
        const sleepMs = Math.min(20, Math.max(5, deadline - Date.now()));
        Atomics.wait(SYNC_SLEEP_BUF, 0, 0, sleepMs);
      }
    }

    heldStateLocks.add(resolvedRoot);
    try {
      const result = fn();
      db.exec('COMMIT;');
      transactionStarted = false;
      enforceLockFilePermissions(lockDbPath);
      return result;
    } catch (err) {
      if (transactionStarted) {
        try {
          db.exec('ROLLBACK;');
        } catch {
          // ignore if SQLite already rolled back
        }
        transactionStarted = false;
      }
      throw err;
    } finally {
      heldStateLocks.delete(resolvedRoot);
    }
  } finally {
    if (transactionStarted) {
      try {
        db.exec('ROLLBACK;');
      } catch {
        // ignore
      }
    }
    try {
      db.close();
    } catch {
      // ignore close errors
    }
  }
}

function atomicWritePrivateJson(targetPath: string, data: unknown): void {
  const dir = path.dirname(targetPath);
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  const tmpPath = `${targetPath}.tmp.${process.pid}.${crypto.randomBytes(4).toString('hex')}`;
  const fd = fs.openSync(tmpPath, fs.constants.O_CREAT | fs.constants.O_EXCL | fs.constants.O_WRONLY, 0o600);
  try {
    fs.writeFileSync(fd, JSON.stringify(data, null, 2), 'utf8');
    try {
      fs.fchmodSync(fd, 0o600);
    } catch {
      // ignore
    }
    fs.fsyncSync(fd);
  } finally {
    fs.closeSync(fd);
  }
  fs.renameSync(tmpPath, targetPath);
}

function readJsonFile<T>(targetPath: string, fallback: T): T {
  try {
    return JSON.parse(fs.readFileSync(targetPath, 'utf8')) as T;
  } catch {
    return fallback;
  }
}

export function bridgeHostSnapshotPath(stateRoot = defaultStateRoot()): string {
  return path.join(stateRoot, 'fleet-bridge-host.json');
}

export function inflightJobsPath(stateRoot = defaultStateRoot()): string {
  return path.join(stateRoot, 'inflight-remote-jobs.json');
}

function canonicalRunId(entry: InflightRemoteJobEntry): string {
  return entry.run_id || `rc-job-${entry.job_id}`;
}

function readActivePendingQueueProjection(stateRoot: string): {
  count: number;
  items: PendingQueueBrief[];
} {
  try {
    if (!fs.existsSync(pendingQueueDbPath(stateRoot))) {
      return { count: 0, items: [] };
    }
    const listed = listPendingJobs({ stateRoot, state: 'active', limit: 24 });
    const items: PendingQueueBrief[] = listed.items
      .filter((item): item is typeof item & { state: 'queued' | 'claiming' } =>
        item.state === 'queued' || item.state === 'claiming',
      )
      .map((item) => ({
        queue_id: item.queue_id,
        kind: item.kind,
        target_host: item.target_host,
        priority: item.priority,
        slots: item.slots,
        exclusive_node: item.exclusive_node,
        exclusive_tags: item.exclusive_tags,
        state: item.state,
        wait_reason: item.wait_reason,
        summary: item.summary,
        origin_carrier: item.origin_carrier,
        origin_context: item.origin_context,
        position: item.position,
        created_at: item.created_at,
        expires_at: item.expires_at,
      }));
    return {
      count: listed.counts.queued + listed.counts.claiming,
      items,
    };
  } catch {
    return { count: 0, items: [] };
  }
}

export function overlayLiveNodeOccupancy(
  nodes: BridgeNodeSnapshot[],
  activeInflight: InflightRemoteJobEntry[],
): BridgeNodeSnapshot[] {
  return nodes.map((node) => {
    const localJobs = activeInflight.filter((j) => {
      if (j.host_id !== node.node_id) return false;
      if (j.kind === 'exec' || j.kind === 'repo_sync') {
        return Boolean(
          j.lease_id ||
            j.slots !== undefined ||
            j.exclusive_node !== undefined ||
            (j.exclusive_tags && j.exclusive_tags.length > 0),
        );
      }
      return true;
    });

    if (!Array.isArray(node.active_leases) && localJobs.length === 0 && node.max_slots === undefined) {
      return node;
    }

    const effectiveMax =
      typeof node.max_slots === 'number' && Number.isSafeInteger(node.max_slots) && node.max_slots >= 1
        ? node.max_slots
        : 1;
    const defaultShared = effectiveMax > 1;
    const inflightLeaseIds = new Set(
      localJobs.map((j) => j.lease_id).filter((id): id is string => Boolean(id)),
    );
    const externalLeases = (node.active_leases ?? []).filter(
      (l) => !inflightLeaseIds.has(l.lease_id),
    );

    const owners: string[] = [];
    let usedSlots = 0;
    let exclusiveNodeHeld = false;
    const heldTags = new Set<string>();

    for (const l of externalLeases) {
      if (l.owner_task) owners.push(l.owner_task);
      usedSlots += typeof l.slots === 'number' && l.slots >= 1 ? l.slots : 1;
      if (l.exclusive_node) exclusiveNodeHeld = true;
      for (const t of l.exclusive_tags ?? []) {
        if (typeof t === 'string' && t) heldTags.add(t);
      }
    }

    for (const j of localJobs) {
      owners.push(j.run_id || j.job_id);
      usedSlots += typeof j.slots === 'number' && j.slots >= 1 ? j.slots : 1;
      const jobExclusive =
        j.exclusive_node !== undefined ? j.exclusive_node : !defaultShared;
      if (jobExclusive) exclusiveNodeHeld = true;
      for (const t of j.exclusive_tags ?? []) {
        if (typeof t === 'string' && t) heldTags.add(t);
      }
    }

    const onlineBase: 'ready_lan' | 'ready_tailscale' | null =
      node.online_live_state !== undefined
        ? node.online_live_state
        : node.live_state === 'ready_lan' || node.live_state === 'ready_tailscale'
          ? node.live_state
          : node.is_local
            ? 'ready_lan'
            : node.live_state === 'leased'
              ? node.network_tier === 'wan'
                ? 'ready_tailscale'
                : 'ready_lan'
              : null;

    const isFullyOccupied = exclusiveNodeHeld || usedSlots >= effectiveMax;
    const nextLiveState: BridgeNodeSnapshot['live_state'] = isFullyOccupied
      ? 'leased'
      : onlineBase ?? node.live_state;
    const ownerSummary =
      owners.length === 0
        ? null
        : owners.length === 1
          ? owners[0]
          : `${owners[0]} (+${owners.length - 1})`;

    return {
      ...node,
      live_state: nextLiveState,
      online_live_state: onlineBase,
      active_lease_owner: ownerSummary,
      max_slots: effectiveMax,
      used_slots: usedSlots,
      available_slots: exclusiveNodeHeld ? 0 : Math.max(0, effectiveMax - usedSlots),
      exclusive_node_held: exclusiveNodeHeld,
      held_exclusive_tags: [...heldTags].sort(),
      active_lease_count: externalLeases.length + localJobs.length,
    };
  });
}

export function toMatrixBridgeNodeBrief(n: BridgeNodeSnapshot): MatrixBridgeNodeBrief {
  return {
    node_id: n.node_id,
    display_name: n.display_name,
    live_state: n.live_state,
    site: n.site,
    network_tier: n.network_tier,
    hardware_summary: n.hardware_summary,
    active_lease_owner: n.active_lease_owner,
    is_local: n.is_local,
    max_slots: n.max_slots ?? null,
    used_slots: n.used_slots ?? 0,
    available_slots: n.available_slots ?? null,
    exclusive_node_held: Boolean(n.exclusive_node_held),
    held_exclusive_tags: Array.isArray(n.held_exclusive_tags) ? n.held_exclusive_tags : [],
    exclusive_tags: Array.isArray(n.exclusive_tags) ? n.exclusive_tags : [],
    active_lease_count: n.active_lease_count ?? 0,
  };
}

function maybeSyncMatrixFromSnapshot(
  snap: FleetHostBridgeSnapshot,
  stateRoot: string,
  opts: { syncNodes?: boolean; syncQueue?: boolean } = {},
): void {
  if (path.resolve(stateRoot) !== path.resolve(defaultStateRoot())) return;
  if (opts.syncNodes && snap.nodes.length > 0) {
    matrixBus.updateBridgeNodes(snap.nodes.map(toMatrixBridgeNodeBrief));
  }
  if (opts.syncQueue) {
    matrixBus.updatePendingQueue(snap.queued_jobs ?? [], snap.remote_queued_jobs ?? 0);
  }
}

export function syncMatrixStateFromBridgeSnapshot(stateRoot = defaultStateRoot()): void {
  try {
    const hasSnap = fs.existsSync(bridgeHostSnapshotPath(stateRoot));
    const hasQueue = fs.existsSync(pendingQueueDbPath(stateRoot));
    if (!hasSnap && !hasQueue) return;
    const snap = readFleetHostBridgeSnapshot(stateRoot);
    if (hasSnap && snap.nodes.length > 0) {
      matrixBus.updateBridgeNodes(snap.nodes.map(toMatrixBridgeNodeBrief));
    }
    if (hasQueue) {
      matrixBus.updatePendingQueue(snap.queued_jobs ?? [], snap.remote_queued_jobs ?? 0);
    }
  } catch {
    // ignore
  }
}

export function readFleetHostBridgeSnapshot(stateRoot = defaultStateRoot()): FleetHostBridgeSnapshot {
  const empty: FleetHostBridgeSnapshot = {
    schema: 'opl_fleet_host_bridge_snapshot.v1',
    updated_at: new Date().toISOString(),
    remote_running_jobs: 0,
    remote_queued_jobs: 0,
    queued_jobs: [],
    nodes: [],
    recent_dispatches: [],
    notifications: [],
  };
  const loaded = readJsonFile<Partial<FleetHostBridgeSnapshot>>(bridgeHostSnapshotPath(stateRoot), empty);
  const nowMs = Date.now();
  const rawInflight = readInflightRemoteJobs(stateRoot);
  // Prune any orphaned synchronous exec/repo_sync entry older than 12 minutes whose caller process vanished
  const activeInflight = rawInflight.filter((entry) => {
    if (entry.kind === 'exec' || entry.kind === 'repo_sync') {
      const ageMs = nowMs - Date.parse(entry.started_at);
      if (Number.isFinite(ageMs) && ageMs > 12 * 60_000) return false;
    }
    return true;
  });
  const inflightByRunId = new Map<string, InflightRemoteJobEntry>();
  for (const entry of activeInflight) {
    inflightByRunId.set(canonicalRunId(entry), entry);
  }

  const jobCutoff = nowMs - 10 * 60_000;
  const syncCutoff = nowMs - 5_000;
  const recent = Array.isArray(loaded.recent_dispatches) ? loaded.recent_dispatches : [];
  const filteredDispatches = recent.filter((item) => {
    if (item.status !== 'started') return true;
    if (inflightByRunId.has(item.run_id)) return true;
    if (item.run_id.startsWith('rc-exec-') || item.run_id.startsWith('rc-repo-')) {
      return Date.parse(item.started_at) >= syncCutoff;
    }
    if (item.run_id.startsWith('rc-job-')) {
      return Date.parse(item.started_at) >= jobCutoff;
    }
    return true;
  });

  // Ensure every active in-flight entry is guaranteed to appear as a visible `started` record
  const existingRunIds = new Set(filteredDispatches.map((d) => d.run_id));
  const synthesized: BridgeDispatchRecord[] = [];
  for (const [runId, job] of inflightByRunId.entries()) {
    if (existingRunIds.has(runId)) continue;
    synthesized.push({
      run_id: runId,
      origin_node: job.origin_node || localNodeLabel(),
      origin_carrier: job.origin_carrier || 'mcp',
      origin_context: job.origin_context ?? (job.cwd ? path.basename(job.cwd) : null),
      executed_on: job.host_id,
      route_channel: job.route_channel ?? null,
      command_summary: job.summary,
      status: 'started',
      started_at: job.started_at,
      finished_at: job.started_at,
      duration_ms: 0,
      exit_code: null,
      woken: Boolean(job.woken),
      fallback: false,
    });
  }

  const mergedDispatches = [...synthesized, ...filteredDispatches];
  const queueProjection = readActivePendingQueueProjection(stateRoot);
  const rawNodes = Array.isArray(loaded.nodes) ? loaded.nodes : [];
  const projectedNodes = overlayLiveNodeOccupancy(rawNodes, activeInflight);

  return {
    schema: 'opl_fleet_host_bridge_snapshot.v1',
    updated_at: typeof loaded.updated_at === 'string' ? loaded.updated_at : empty.updated_at,
    remote_running_jobs: activeInflight.length,
    remote_queued_jobs: queueProjection.count,
    queued_jobs: queueProjection.items,
    nodes: projectedNodes,
    recent_dispatches: mergedDispatches,
    notifications: Array.isArray(loaded.notifications) ? loaded.notifications : [],
  };
}

export function localNodeLabel(): string {
  const raw = os.hostname().split('.')[0] || 'local-host';
  return raw.replace(/[^A-Za-z0-9._-]/g, '-').slice(0, 64);
}

export function resolveOriginProvenance(args: Record<string, unknown>, fallbackContext?: string): {
  originNode: string;
  originCarrier: string;
  originContext: string | null;
} {
  const rawCarrier = typeof args._origin_carrier === 'string' && args._origin_carrier.trim()
    ? args._origin_carrier.trim()
    : (process.env.OPL_ORIGIN_CARRIER || (process.env.CODEX_THREAD_ID ? 'codex' : process.env.GEMINI_WORKSPACE_DIR ? 'gemini' : 'mcp'));
  const originCarrier = rawCarrier.replace(/[^A-Za-z0-9._-]/g, '-').slice(0, 32) || 'mcp';
  const rawCtx = fallbackContext
    || (typeof args.repo_name === 'string' ? path.basename(args.repo_name) : undefined)
    || (typeof args.cwd === 'string' ? path.basename(args.cwd) : undefined)
    || process.env.OPL_ORIGIN_CONTEXT;
  const originContext = rawCtx
    ? rawCtx.replace(/[^A-Za-z0-9._:@/-]/g, '-').slice(0, 80) || null
    : null;
  return {
    originNode: localNodeLabel(),
    originCarrier,
    originContext,
  };
}

function timeoutNotificationTitle(reason?: TimeoutReason | null): string {
  switch (reason) {
    case 'channel_timeout':
      return '舰队任务通道超时';
    case 'idle_timeout':
      return '舰队任务静默超时';
    default:
      return '舰队任务执行超时';
  }
}

export function recordBridgeDispatchAndNotify(
  record: BridgeDispatchRecord,
  opts: {
    stateRoot?: string;
    isBackgroundOrRepoJob?: boolean;
    notifyWakeOrFallback?: string;
    removeRunId?: string;
  } = {},
): void {
  const stateRoot = opts.stateRoot || defaultStateRoot();
  try {
    withBridgeStateLock(stateRoot, () => {
      const snap = readFleetHostBridgeSnapshot(stateRoot);
      const others = snap.recent_dispatches.filter(
        (item) => item.run_id !== record.run_id && (!opts.removeRunId || item.run_id !== opts.removeRunId),
      );
      const combined = [record, ...others];
      const startedRecords = combined.filter((item) => item.status === 'started');
      const finishedRecords = combined.filter((item) => item.status !== 'started').slice(0, 25);
      snap.recent_dispatches = [...startedRecords, ...finishedRecords];

      const notifications = [...snap.notifications];
      const originText = record.origin_context
        ? `${record.origin_carrier}(${record.origin_context})`
        : record.origin_carrier;

      // Graded Notification Rules:
      // L0: Short sync remote_exec (< 10_000ms) with no wake/fallback stays silent in notification center!
      // L1: Wake/fallback, background/repo job start, long sync exec (>= 10_000ms), or terminal job completion/failure.
      if (record.woken || opts.notifyWakeOrFallback) {
        notifications.unshift({
          id: `wake-${record.run_id}`,
          category: 'opl.fleet.power.fallback',
          title: record.woken ? '已自动唤醒算力节点' : '算力选机通道回退',
          subtitle: `${originText} → ${record.executed_on}`,
          body: opts.notifyWakeOrFallback || record.command_summary,
          created_at: new Date().toISOString(),
        });
      }

      if (record.status === 'started' && opts.isBackgroundOrRepoJob) {
        notifications.unshift({
          id: `start-${record.run_id}`,
          category: 'opl.fleet.dispatch.started',
          title: record.promoted_job_id ? '同步长任务已自动转入后台' : '舰队后台任务已投递',
          subtitle: `${originText} → ${record.executed_on}`,
          body: record.command_summary,
          created_at: record.started_at,
        });
      } else if (record.status !== 'started' && (opts.isBackgroundOrRepoJob || record.duration_ms >= 10_000 || record.status === 'failed' || record.status === 'timed_out')) {
        const ok = record.status === 'completed';
        const sec = (record.duration_ms / 1000).toFixed(1);
        notifications.unshift({
          id: `done-${record.run_id}-${record.status}`,
          category: 'opl.fleet.dispatch.finished',
          title: ok
            ? '舰队任务已完成'
            : record.status === 'timed_out'
              ? timeoutNotificationTitle(record.timeout_reason)
              : '舰队任务执行失败',
          subtitle: `${originText} → ${record.executed_on} (${sec}s)`,
          body: record.failure_excerpt
            ? `${record.command_summary}\n${record.failure_excerpt.split('\n')[0]}`
            : record.command_summary,
          created_at: record.finished_at,
        });
      }

      // Deduplicate notification IDs and cap at 30
      const seen = new Set<string>();
      snap.notifications = notifications.filter((n) => {
        if (seen.has(n.id)) return false;
        seen.add(n.id);
        return true;
      }).slice(0, 30);

      snap.remote_running_jobs = readInflightRemoteJobs(stateRoot).length;
      snap.updated_at = new Date().toISOString();
      atomicWritePrivateJson(bridgeHostSnapshotPath(stateRoot), snap);
    });
  } catch {
    // Bridge telemetry must never fail a primary remote compute operation.
  }
}

export function recordBridgeLeaseConflictNotification(
  hostId: string,
  summary: string,
  stateRoot = defaultStateRoot(),
): void {
  try {
    withBridgeStateLock(stateRoot, () => {
      const snap = readFleetHostBridgeSnapshot(stateRoot);
      const id = `lease-conflict-${hostId}-${Math.floor(Date.now() / 10_000)}`;
      if (!snap.notifications.some((n) => n.id === id)) {
        snap.notifications = [
          {
            id,
            category: 'opl.fleet.power.fallback' as const,
            title: '算力节点存在活动租约',
            subtitle: hostId,
            body: summary || '目标主机正在执行其他受保护租约任务，已拒绝并发占用。',
            created_at: new Date().toISOString(),
          },
          ...snap.notifications,
        ].slice(0, 30);
        snap.updated_at = new Date().toISOString();
        atomicWritePrivateJson(bridgeHostSnapshotPath(stateRoot), snap);
      }
    });
  } catch {
    // ignore
  }
}

// MARK: - In-Flight Remote Job Registry & Reaper

export function readInflightRemoteJobs(stateRoot = defaultStateRoot()): InflightRemoteJobEntry[] {
  const loaded = readJsonFile<{ jobs?: InflightRemoteJobEntry[] }>(inflightJobsPath(stateRoot), {});
  return Array.isArray(loaded.jobs) ? loaded.jobs : [];
}

export function registerInflightRemoteJob(entry: InflightRemoteJobEntry, stateRoot = defaultStateRoot()): void {
  try {
    withBridgeStateLock(stateRoot, () => {
      const current = readInflightRemoteJobs(stateRoot).filter((j) => j.job_id !== entry.job_id);
      current.push(entry);
      atomicWritePrivateJson(inflightJobsPath(stateRoot), { jobs: current });
      const snap = readFleetHostBridgeSnapshot(stateRoot);
      snap.remote_running_jobs = current.length;
      snap.updated_at = new Date().toISOString();
      atomicWritePrivateJson(bridgeHostSnapshotPath(stateRoot), snap);
      maybeSyncMatrixFromSnapshot(snap, stateRoot, { syncNodes: true });
    });
  } catch {
    // ignore
  }
}

export function unregisterInflightRemoteJob(jobId: string, stateRoot = defaultStateRoot()): InflightRemoteJobEntry | undefined {
  try {
    return withBridgeStateLock(stateRoot, () => {
      const current = readInflightRemoteJobs(stateRoot);
      const matched = current.find((j) => j.job_id === jobId);
      const remaining = current.filter((j) => j.job_id !== jobId);
      if (remaining.length !== current.length) {
        atomicWritePrivateJson(inflightJobsPath(stateRoot), { jobs: remaining });
        if (matched?.lease_id) {
          const loaded = readJsonFile<Partial<FleetHostBridgeSnapshot>>(bridgeHostSnapshotPath(stateRoot), {});
          if (Array.isArray(loaded.nodes)) {
            const prunedNodes = loaded.nodes.map((node) => {
              if (node.node_id !== matched.host_id || !Array.isArray(node.active_leases)) return node;
              return {
                ...node,
                active_leases: node.active_leases.filter((l) => l.lease_id !== matched.lease_id),
              };
            });
            atomicWritePrivateJson(bridgeHostSnapshotPath(stateRoot), {
              ...loaded,
              nodes: prunedNodes,
            });
          }
        }
        const snap = readFleetHostBridgeSnapshot(stateRoot);
        snap.remote_running_jobs = remaining.length;
        snap.updated_at = new Date().toISOString();
        atomicWritePrivateJson(bridgeHostSnapshotPath(stateRoot), snap);
        maybeSyncMatrixFromSnapshot(snap, stateRoot, { syncNodes: true });
      }
      return matched;
    });
  } catch {
    return undefined;
  }
}

export function writeFleetNodesToBridgeSnapshot(
  nodes: BridgeNodeSnapshot[],
  liveProbesFile: string | undefined,
  liveProbesMap: Record<string, { online: boolean; channel: string | null; tailscale_online: boolean | null; probed_at: string }>,
  stateRoot = defaultStateRoot(),
): FleetHostBridgeSnapshot | null {
  try {
    if (liveProbesFile) {
      atomicWritePrivateJson(liveProbesFile, {
        schema: 'opl_fleet_live_probes.v1',
        updated_at: new Date().toISOString(),
        nodes: liveProbesMap,
      });
    }
    return withBridgeStateLock(stateRoot, () => {
      const activeInflight = readInflightRemoteJobs(stateRoot);
      const projectedNodes = overlayLiveNodeOccupancy(nodes, activeInflight);
      const snap = readFleetHostBridgeSnapshot(stateRoot);
      snap.nodes = projectedNodes;
      snap.remote_running_jobs = activeInflight.length;
      snap.updated_at = new Date().toISOString();
      atomicWritePrivateJson(bridgeHostSnapshotPath(stateRoot), snap);
      return snap;
    });
  } catch {
    return null;
  }
}

export function refreshBridgeQueueCount(stateRoot = defaultStateRoot()): void {
  try {
    withBridgeStateLock(stateRoot, () => {
      const snap = readFleetHostBridgeSnapshot(stateRoot);
      snap.remote_running_jobs = readInflightRemoteJobs(stateRoot).length;
      snap.updated_at = new Date().toISOString();
      atomicWritePrivateJson(bridgeHostSnapshotPath(stateRoot), snap);
      maybeSyncMatrixFromSnapshot(snap, stateRoot, { syncQueue: true });
    });
  } catch {
    // ignore
  }
}
