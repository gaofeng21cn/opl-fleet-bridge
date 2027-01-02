import { spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { setTimeout as delay } from 'node:timers/promises';
import http from 'node:http';
import https from 'node:https';
import { isIP } from 'node:net';
import net from 'node:net';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { getCompanionConfigPath } from './gateway-env.ts';
import {
  resolveMcpApprovalPolicy,
  resolveRemoteToolDestructiveHint,
  unwrapSandboxHome,
  type McpApprovalPolicy,
} from './mcp-policy.ts';
import { resolveExecutable } from './backends.ts';
import { matrixBus } from './matrix-bus.ts';
import { REMOTE_WORKER } from './remote-compute-worker.ts';
import {
  classifyTaskCategory,
  extractFailureExcerpt,
  extractWorkerMetricsTrailer,
  inferAdvisoryPrefer,
  resolveDefaultExecTimeoutSec,
  WORKER_METRICS_TRAILER_PREFIX,
  type TimeoutReason,
  type WorkerResourceMetrics,
} from './task-telemetry.ts';
import {
  overlayLiveNodeOccupancy,
  readInflightRemoteJobs,
  recordBridgeDispatchAndNotify,
  recordBridgeLeaseConflictNotification,
  refreshBridgeQueueCount,
  registerInflightRemoteJob,
  resolveOriginProvenance,
  toMatrixBridgeNodeBrief,
  unregisterInflightRemoteJob,
  writeFleetNodesToBridgeSnapshot,
  type BridgeNodeLeaseBrief,
  type BridgeNodeSnapshot,
} from './fleet-bridge-host.ts';
import {
  cancelPendingJob,
  claimNextPendingJob,
  closePendingQueueConnections,
  commitClaimedPendingJobDispatched,
  countActivePendingJobs,
  DEFAULT_QUEUE_TTL_SEC,
  enqueuePendingJob,
  getPendingJob,
  listPendingJobs,
  MAX_QUEUE_TTL_SEC,
  MIN_QUEUE_TTL_SEC,
  normalizeExclusiveTagsList,
  pendingQueueDbPath,
  releaseClaimedPendingJobBusy,
  releaseClaimedPendingJobError,
  type PendingQueueEntry,
  type PendingQueueState,
} from './pending-queue.ts';

type Fields = Record<string, unknown>;
type Source = 'opl_fleet' | 'companion_config' | 'merged';
type PowerKind = 'wol' | 'gcp_instance' | 'opl_fleet' | 'none';

interface Host {
  id: string;
  source: Source;
  isLocal: boolean;
  metadata: Fields;
  route: Fields;
  power: Fields;
  powerKind: PowerKind;
  fleetSleep: boolean;
  wakeTimeoutSec: number;
  wakeScope: string;
  roots?: string[];
}

interface WakeGuardRecord {
  scope: string;
  hostId: string;
  powerKind: PowerKind;
  startedAtMs: number;
  bootWindowUntilMs: number;
  inFlight: boolean;
  settledOnline: boolean;
}

const activeWakes = new Map<string, WakeGuardRecord>();

export type SlotConflictKind =
  | 'active_lease'
  | 'slot_capacity_exceeded'
  | 'exclusive_tag_conflict'
  | 'host_busy'
  | 'all_candidates_busy';

export class LeaseConflictError extends Error {
  readonly conflictKind: SlotConflictKind;
  readonly waitReason: string;
  readonly hostId: string | null;

  constructor(opts: {
    conflictKind: SlotConflictKind;
    waitReason: string;
    message: string;
    hostId?: string | null;
  }) {
    super(opts.message);
    this.name = 'LeaseConflictError';
    this.conflictKind = opts.conflictKind;
    this.waitReason = opts.waitReason;
    this.hostId = opts.hostId ?? null;
  }
}

const TRANSIENT_FLEET_BUSY_ADMISSION_REASONS = new Set([
  'busy',
  'interactive-busy',
  'interactive_busy',
]);

export function parseFleetLeaseBusyAdmissionConflict(
  detail: string,
  hostId: string,
): LeaseConflictError | null {
  const match = /lease admission rejected:\s*([^\r\n"'}]+)/i.exec(detail);
  if (!match) return null;
  const rawSegment = match[1].trim().replace(/[.;\])]+$/, '');
  if (!rawSegment) return null;
  const reasons = rawSegment.split(',').map((token) => token.trim().toLowerCase());
  if (
    reasons.length === 0 ||
    !reasons.every((reason) => TRANSIENT_FLEET_BUSY_ADMISSION_REASONS.has(reason))
  ) {
    return null;
  }
  const hasBusy = reasons.includes('busy');
  const waitReason = hasBusy ? 'host_busy' : 'host_interactive_busy';
  return new LeaseConflictError({
    conflictKind: 'host_busy',
    waitReason,
    hostId,
    message: hasBusy
      ? `目标主机 ${hostId} 当前负载繁忙（Fleet 租约繁忙保护），暂缓并发投递。`
      : `目标主机 ${hostId} 当前存在前台交互占用，暂缓并发投递。`,
  });
}

interface HostSlotPolicy {
  maxSlots: number | null;
  exclusiveTags: string[];
}

interface SlotSchedulingRequest {
  slots: number;
  slotsExplicit: boolean;
  exclusiveTags: string[];
  exclusiveTagsExplicit: boolean;
  exclusiveNode?: boolean;
  priority: number;
  priorityExplicit: boolean;
  queueIfBusy: boolean;
  idempotencyKey?: string;
  queueTtlSec: number;
}

interface LocalSlotReservation {
  key: string;
  token: string;
  hostId: string;
  slots: number;
  exclusiveNode: boolean;
  exclusiveTags: string[];
  createdAtMs: number;
  released: boolean;
}

const reservedInflightSlots = new Map<string, LocalSlotReservation[]>();
const STALE_SLOT_RESERVATION_MS = 5 * 60_000;

export type PendingDispatchTestHook = (
  entry: PendingQueueEntry,
  phase: 'after_claim' | 'after_spawn',
) => Promise<void> | void;

let pendingDispatchTestHook: PendingDispatchTestHook | null = null;

export function setPendingDispatchHookForTests(hook: PendingDispatchTestHook | null): void {
  pendingDispatchTestHook = hook;
}

const remoteNativeWorkerMissCache = new Map<string, number>();
const REMOTE_NATIVE_RETRY_TTL_MS = 5 * 60_000;
const REMOTE_NO_NATIVE_SENTINEL = '__OPL_NO_NATIVE_WORKER__';

export function resetWakeGuardForTests() {
  activeWakes.clear();
  reservedInflightSlots.clear();
  remoteNativeWorkerMissCache.clear();
  pendingDispatchTestHook = null;
  closePendingQueueConnections();
}

interface LeaseHandle {
  node_id: string;
  lease_id: string;
  generation: number;
  nonce: string;
  owner_task: string;
}

interface HostSelectionInfo {
  selected_by: 'opl_fleet' | 'registry_fallback' | 'explicit_host';
  score: number;
  selection_status: string;
  woken: boolean;
  wake_ms?: number;
  auto_prefer_applied?: boolean;
  effective_prefer?: string[];
}

interface RunStreamHooks {
  onStdout?: (chunk: string) => void;
  onStderr?: (chunk: string) => void;
  stderrLimit?: number;
}

const HOST_ID = /^[a-z0-9][a-z0-9._-]{0,62}$/i;
const SSH_ALIAS = /^[a-z0-9][a-z0-9._-]{0,119}$/i;
const MAX_OUTPUT = 262_144;
const SSH_FLAGS = [
  '-o',
  'BatchMode=yes',
  '-o',
  'ConnectTimeout=8',
  '-o',
  'ConnectionAttempts=1',
  '-o',
  'ServerAliveInterval=10',
  '-o',
  'ServerAliveCountMax=3',
  '-T',
];

function outerWorkerTimeoutMs(host: Host, innerTimeoutSec: number): number {
  return innerTimeoutSec * 1000 + (host.isLocal ? 5_000 : 12_000);
}

function object(value: unknown): Fields {
  return value && typeof value === 'object' && !Array.isArray(value) ? value as Fields : {};
}

function parseObject(json: string): Fields {
  try {
    return object(JSON.parse(json));
  } catch {
    return {};
  }
}

function readObject(file: string): Fields {
  try {
    return parseObject(fs.readFileSync(file, 'utf8'));
  } catch {
    return {};
  }
}

function home(): string {
  return unwrapSandboxHome(process.env.OPL_USER_HOME || process.env.HOME || os.homedir());
}

function expandHome(file: string): string {
  return file.startsWith('~/') ? path.join(home(), file.slice(2)) : file;
}

function string(value: unknown): string | undefined {
  return typeof value === 'string' && value.length && !value.includes('\0') ? value : undefined;
}

function strings(value: unknown): string[] | undefined {
  return Array.isArray(value) && value.every((item) => string(item) !== undefined) ? value : undefined;
}

function fleetPaths() {
  const configDir = path.join(home(), '.config', 'opl-flow');
  const pointerRaw = process.env.OPL_FLEET_INSTANCE_POINTER || process.env.OPL_FLOW_INSTANCE_POINTER;
  const routesRaw = process.env.OPL_FLEET_ROUTES_PATH || process.env.OPL_FLEET_ROUTES;
  const stateRaw = process.env.OPL_FLEET_STATE_ROOT || process.env.OPL_FLEET_STATE_DIR;
  const pointer = expandHome(pointerRaw || path.join(configDir, 'instance.json'));
  const routes = expandHome(routesRaw || path.join(configDir, 'fleet', 'routes.json'));
  const stateRoot = stateRaw ? expandHome(stateRaw) : undefined;
  return { pointer, routes, stateRoot };
}

function loadRegistry() {
  const { pointer, routes: routesPath } = fleetPaths();
  const instance = string(readObject(pointer).path);
  const nodes = instance ? object(readObject(path.join(expandHome(instance), 'fleet', 'nodes.json')).nodes) : {};
  const routes = object(readObject(routesPath).routes);
  const config = readObject(getCompanionConfigPath());
  const overrides = object(config.remote_hosts);
  const hosts = new Map<string, Host>();
  for (const id of new Set([...Object.keys(nodes), ...Object.keys(overrides)])) {
    if (!HOST_ID.test(id) || isIP(id)) continue;
    const node = object(Object.hasOwn(nodes, id) ? nodes[id] : undefined);
    const fleetRoute = object(Object.hasOwn(routes, id) ? routes[id] : undefined);
    const override = object(Object.hasOwn(overrides, id) ? overrides[id] : undefined);
    const fromFleet = node.approved === true;
    const hasOverride = Object.keys(override).length > 0;
    if (override.enabled === false ||
        (Object.hasOwn(nodes, id) && !fromFleet) || (!fromFleet && !hasOverride)) continue;

    const isLocal = node.local === true || fleetRoute.local === true || override.local === true;
    const route = { ...(fromFleet ? fleetRoute : {}), ...override };
    const power = object(override.power);
    const fleetPower = object(fleetRoute.power_control);
    const fleetSleep = !isLocal && fromFleet && Boolean(string(fleetPower.sleep_command));
    const powerKind = isLocal ? 'none'
      : power.kind === 'gcp_instance' ? 'gcp_instance'
      : power.kind === 'none' ? 'none'
      : fromFleet && fleetPower.kind === 'wol' ? 'wol'
      : fromFleet && (fleetSleep || string(fleetPower.kind)) ? 'opl_fleet'
      : 'none';
    const rawWakeTimeout = fleetPower.wake_timeout_seconds;
    const wakeTimeoutSec = typeof rawWakeTimeout === 'number'
      && Number.isSafeInteger(rawWakeTimeout)
      && rawWakeTimeout >= 10
      && rawWakeTimeout <= 600
      ? rawWakeTimeout
      : powerKind === 'wol'
        ? 90
        : 60;
    const roots = strings(override.allowed_remote_roots);
    if (override.allowed_remote_roots !== undefined && !roots) continue;
    hosts.set(id, {
      id,
      source: fromFleet ? (hasOverride ? 'merged' : 'opl_fleet') : 'companion_config',
      isLocal,
      metadata: { ...node, ...override, scheduling: { ...object(node.scheduling), ...object(override.scheduling) } },
      route,
      power,
      powerKind,
      fleetSleep,
      wakeTimeoutSec,
      wakeScope: routesPath,
      roots,
    });
  }
  if (hosts.size === 0 && process.env.OPL_DISABLE_AUTO_LOCAL_HOST !== '1') {
    const rawHost = (os.hostname() || '').split('.')[0].trim();
    const platformLabel = process.platform === 'darwin' ? 'macos' : process.platform;
    hosts.set('local', {
      id: 'local',
      source: 'companion_config',
      isLocal: true,
      metadata: {
        local: true,
        display_name: rawHost ? `${rawHost} (本机)` : 'Local Host (本机)',
        availability_policy: 'always_on',
        labels: [platformLabel, 'local'],
        scheduling: { network_tier: 'lan', preferred_for: ['general'], priority: 900 },
      },
      route: { local: true },
      power: {},
      powerKind: 'none',
      fleetSleep: false,
      wakeTimeoutSec: 60,
      wakeScope: routesPath,
    });
  }
  return { hosts, blacklist: object(config.remote_compute).command_blacklist };
}

function resolveHostSlotPolicy(host: Host): HostSlotPolicy {
  const scheduling = object(host.metadata.scheduling);
  const rawMax = scheduling.max_slots ?? host.metadata.max_slots;
  const maxSlots =
    typeof rawMax === 'number' && Number.isSafeInteger(rawMax) && rawMax >= 1 && rawMax <= 64
      ? rawMax
      : null;
  const rawTags = scheduling.exclusive_tags ?? host.metadata.exclusive_tags;
  let exclusiveTags: string[] = [];
  if (rawTags !== undefined && rawTags !== null) {
    try {
      exclusiveTags = normalizeExclusiveTagsList(rawTags);
    } catch {
      exclusiveTags = [];
    }
  }
  return { maxSlots, exclusiveTags };
}

function parseSlotAndQueueArgs(args: Fields, allowQueue: boolean): SlotSchedulingRequest {
  if (!allowQueue && args.queue_if_busy === true) {
    throw new Error('queue_if_busy 仅支持后台任务（remote_job_start 或 remote_repo_run mode="job"）。');
  }
  const slotsExplicit = args.slots !== undefined;
  const slots = slotsExplicit ? integer(args.slots, 1, 1, 64, 'slots') : 1;
  const exclusiveTagsExplicit = args.exclusive_tags !== undefined;
  const exclusiveTags = normalizeExclusiveTagsList(args.exclusive_tags);
  let exclusiveNode: boolean | undefined;
  if (args.exclusive_node !== undefined) {
    if (typeof args.exclusive_node !== 'boolean') {
      throw new Error('exclusive_node 必须是布尔值。');
    }
    exclusiveNode = args.exclusive_node;
  }
  const priorityExplicit = args.priority !== undefined;
  const priority = priorityExplicit ? integer(args.priority, 300, 0, 1000, 'priority') : 300;
  if (allowQueue && args.queue_if_busy !== undefined && typeof args.queue_if_busy !== 'boolean') {
    throw new Error('queue_if_busy 必须是布尔值。');
  }
  const queueIfBusy =
    allowQueue &&
    (args.queue_if_busy === true ||
      (args.queue_if_busy === undefined && process.env.OPL_REMOTE_QUEUE_IF_BUSY === '1'));
  const idempotencyKey = allowQueue ? optionalString(args.idempotency_key, 'idempotency_key') : undefined;
  if (idempotencyKey !== undefined && (idempotencyKey.length > 160 || /[\r\n\0]/.test(idempotencyKey))) {
    throw new Error('idempotency_key 长度不能超过 160 且不能包含控制字符。');
  }
  const queueTtlSec = allowQueue
    ? integer(args.queue_ttl_sec, DEFAULT_QUEUE_TTL_SEC, MIN_QUEUE_TTL_SEC, MAX_QUEUE_TTL_SEC, 'queue_ttl_sec')
    : DEFAULT_QUEUE_TTL_SEC;
  return {
    slots,
    slotsExplicit,
    exclusiveTags,
    exclusiveTagsExplicit,
    exclusiveNode,
    priority,
    priorityExplicit,
    queueIfBusy,
    idempotencyKey,
    queueTtlSec,
  };
}

function effectiveBridgeStateRoot(stateRoot?: string): string {
  return path.resolve(stateRoot || process.env.OPL_BRIDGE_STATE_DIR || '/tmp/opl-gemini-companion');
}

function shouldGateHostCapacity(
  host: Host,
  req: SlotSchedulingRequest,
  args: Fields,
  isBackgroundJob: boolean,
): boolean {
  const policy = resolveHostSlotPolicy(host);
  if (
    req.slotsExplicit ||
    req.exclusiveTagsExplicit ||
    req.exclusiveNode !== undefined ||
    req.queueIfBusy ||
    args.acquire_lease === true
  ) {
    return true;
  }
  if (
    isBackgroundJob &&
    (policy.maxSlots !== null ||
      policy.exclusiveTags.length > 0 ||
      (args.host === 'auto' && args.acquire_lease !== false))
  ) {
    return true;
  }
  return false;
}

function effectiveExclusiveTagsForHost(
  host: Host,
  req: SlotSchedulingRequest,
  requires: string[],
): string[] {
  const policy = resolveHostSlotPolicy(host);
  const policySet = new Set(policy.exclusiveTags);
  const merged = new Set<string>(req.exclusiveTags);
  for (const r of requires) {
    if (policySet.has(r)) merged.add(r);
  }
  return [...merged].sort();
}

function effectiveExclusiveNodeForHost(host: Host, req: SlotSchedulingRequest): boolean {
  if (req.exclusiveNode !== undefined) return req.exclusiveNode;
  const policy = resolveHostSlotPolicy(host);
  if (
    (policy.maxSlots !== null && policy.maxSlots > 1) ||
    req.slotsExplicit ||
    req.exclusiveTagsExplicit ||
    policy.exclusiveTags.length > 0 ||
    req.queueIfBusy
  ) {
    return false;
  }
  return true;
}

function assertStaticHostSlotCapacity(host: Host, req: SlotSchedulingRequest): number {
  const policy = resolveHostSlotPolicy(host);
  if (policy.maxSlots !== null) {
    if (req.slots > policy.maxSlots) {
      throw new Error(
        `请求的并发槽位数 (${req.slots}) 超过目标主机 ${host.id} 的最大槽位上限 (${policy.maxSlots})。`,
      );
    }
    return policy.maxSlots;
  }
  const effExcl = effectiveExclusiveNodeForHost(host, req);
  if (!effExcl && req.slots > 1) {
    throw new Error(
      `目标主机 ${host.id} 未配置多槽位上限（默认 1 槽位），无法分配请求的 ${req.slots} 个共享槽位。`,
    );
  }
  return effExcl ? Math.max(1, req.slots) : 1;
}

function collectActiveLocalHostAllocations(
  host: Host,
  stateRoot?: string,
): {
  persistedCount: number;
  allocations: Array<{ slots: number; exclusiveNode: boolean; exclusiveTags: string[] }>;
} {
  const resolvedRoot = effectiveBridgeStateRoot(stateRoot);
  const resKey = `${resolvedRoot}::${host.id}`;
  const nowMs = Date.now();
  const policy = resolveHostSlotPolicy(host);
  const defaultShared = policy.maxSlots !== null && policy.maxSlots > 1;

  const existingMem = reservedInflightSlots.get(resKey) ?? [];
  const liveMem = existingMem.filter(
    (item) => !item.released && nowMs - item.createdAtMs < STALE_SLOT_RESERVATION_MS,
  );
  if (liveMem.length !== existingMem.length) {
    if (liveMem.length) reservedInflightSlots.set(resKey, liveMem);
    else reservedInflightSlots.delete(resKey);
  }

  const persistedJobs = readInflightRemoteJobs(resolvedRoot).filter((item) => {
    if (item.host_id !== host.id) return false;
    if (item.kind === 'exec' || item.kind === 'repo_sync') {
      const ageMs = nowMs - Date.parse(item.started_at);
      if (Number.isFinite(ageMs) && ageMs > 12 * 60_000) return false;
      return Boolean(
        item.lease_id ||
          item.slots !== undefined ||
          item.exclusive_node !== undefined ||
          (item.exclusive_tags && item.exclusive_tags.length > 0),
      );
    }
    return true;
  });

  const allocations: Array<{ slots: number; exclusiveNode: boolean; exclusiveTags: string[] }> = [];
  for (const job of persistedJobs) {
    allocations.push({
      slots: typeof job.slots === 'number' && job.slots >= 1 ? job.slots : 1,
      exclusiveNode:
        job.exclusive_node !== undefined
          ? job.exclusive_node
          : defaultShared
            ? false
            : false,
      exclusiveTags: Array.isArray(job.exclusive_tags) ? job.exclusive_tags : [],
    });
  }
  for (const mem of liveMem) {
    allocations.push({
      slots: mem.slots,
      exclusiveNode: mem.exclusiveNode,
      exclusiveTags: mem.exclusiveTags,
    });
  }
  return { persistedCount: persistedJobs.length, allocations };
}

function evaluateLocalHostAdmission(
  host: Host,
  req: SlotSchedulingRequest,
  requires: string[],
  stateRoot?: string,
): {
  maxSlots: number;
  effectiveTags: string[];
  effectiveExclusiveNode: boolean;
  persistedCount: number;
  conflict: LeaseConflictError | null;
} {
  const maxSlots = assertStaticHostSlotCapacity(host, req);
  const effectiveTags = effectiveExclusiveTagsForHost(host, req, requires);
  const effectiveExclusiveNode = effectiveExclusiveNodeForHost(host, req);
  const { persistedCount, allocations } = collectActiveLocalHostAllocations(host, stateRoot);

  if (allocations.length > 0) {
    if (effectiveExclusiveNode || allocations.some((a) => a.exclusiveNode)) {
      return {
        maxSlots,
        effectiveTags,
        effectiveExclusiveNode,
        persistedCount,
        conflict: new LeaseConflictError({
          conflictKind: 'active_lease',
          waitReason: 'active_lease',
          hostId: host.id,
          message: '目标主机存在活动租约，拒绝并发占用。',
        }),
      };
    }
    const heldTags = new Set<string>();
    for (const a of allocations) {
      for (const t of a.exclusiveTags) heldTags.add(t);
    }
    const tagConflicts = effectiveTags.filter((t) => heldTags.has(t));
    if (tagConflicts.length > 0) {
      const joined = tagConflicts.join(',');
      return {
        maxSlots,
        effectiveTags,
        effectiveExclusiveNode,
        persistedCount,
        conflict: new LeaseConflictError({
          conflictKind: 'exclusive_tag_conflict',
          waitReason: `exclusive_tag_conflict:${joined}`,
          hostId: host.id,
          message: `目标主机 ${host.id} 存在活动租约互斥标签冲突 (${joined})，拒绝并发占用。`,
        }),
      };
    }
  }

  const usedSlots = allocations.reduce((acc, a) => acc + Math.max(1, a.slots), 0);
  if (usedSlots + req.slots > maxSlots) {
    return {
      maxSlots,
      effectiveTags,
      effectiveExclusiveNode,
      persistedCount,
      conflict: new LeaseConflictError({
        conflictKind: maxSlots === 1 ? 'active_lease' : 'slot_capacity_exceeded',
        waitReason: 'slot_capacity_exceeded',
        hostId: host.id,
        message:
          maxSlots === 1
            ? '目标主机存在活动租约，拒绝并发占用。'
            : `目标主机 ${host.id} 并发槽位已满 (${usedSlots}/${maxSlots}，存在活动租约占用)，拒绝超额并发占用。`,
      }),
    };
  }

  return {
    maxSlots,
    effectiveTags,
    effectiveExclusiveNode,
    persistedCount,
    conflict: null,
  };
}

function canHostAdmitLocally(
  host: Host,
  req: SlotSchedulingRequest,
  requires: string[],
  stateRoot?: string,
): boolean {
  try {
    const res = evaluateLocalHostAdmission(host, req, requires, stateRoot);
    return res.conflict === null;
  } catch {
    return false;
  }
}

function tryReserveLocalHostCapacitySync(
  host: Host,
  req: SlotSchedulingRequest,
  requires: string[],
  stateRoot?: string,
): { reservation: LocalSlotReservation; persistedCount: number } {
  const evalRes = evaluateLocalHostAdmission(host, req, requires, stateRoot);
  if (evalRes.conflict) {
    throw Object.assign(evalRes.conflict, { _persistedCount: evalRes.persistedCount });
  }
  const resolvedRoot = effectiveBridgeStateRoot(stateRoot);
  const resKey = `${resolvedRoot}::${host.id}`;
  const reservation: LocalSlotReservation = {
    key: resKey,
    token: randomBytes(8).toString('hex'),
    hostId: host.id,
    slots: req.slots,
    exclusiveNode: evalRes.effectiveExclusiveNode,
    exclusiveTags: evalRes.effectiveTags,
    createdAtMs: Date.now(),
    released: false,
  };
  const list = reservedInflightSlots.get(resKey) ?? [];
  list.push(reservation);
  reservedInflightSlots.set(resKey, list);
  return { reservation, persistedCount: evalRes.persistedCount };
}

function releaseLocalHostReservation(reservation: LocalSlotReservation | null | undefined): void {
  if (!reservation || reservation.released) return;
  reservation.released = true;
  const list = reservedInflightSlots.get(reservation.key);
  if (!list) return;
  const remaining = list.filter((item) => item.token !== reservation.token && !item.released);
  if (remaining.length > 0) reservedInflightSlots.set(reservation.key, remaining);
  else reservedInflightSlots.delete(reservation.key);
}

async function reserveLocalHostCapacity(
  host: Host,
  req: SlotSchedulingRequest,
  requires: string[],
  stateRoot?: string,
): Promise<LocalSlotReservation> {
  try {
    return tryReserveLocalHostCapacitySync(host, req, requires, stateRoot).reservation;
  } catch (err) {
    const persistedCount =
      err instanceof LeaseConflictError
        ? Number((err as LeaseConflictError & { _persistedCount?: number })._persistedCount ?? 0)
        : 0;
    if (err instanceof LeaseConflictError && persistedCount > 0) {
      const reaped = await reapInflightRemoteJobsOnce(stateRoot).catch(() => 0);
      if (reaped > 0) {
        return tryReserveLocalHostCapacitySync(host, req, requires, stateRoot).reservation;
      }
    }
    throw err;
  }
}

function hostSummary(host: Host) {
  const { id, source, isLocal, metadata, powerKind } = host;
  const scheduling = object(metadata.scheduling);
  const rawPriority = metadata.priority ?? scheduling.priority;
  const priority = typeof rawPriority === 'number' ? rawPriority : null;
  const slotPolicy = resolveHostSlotPolicy(host);
  return {
    host_id: id,
    source,
    is_local: isLocal,
    display_name: string(metadata.display_name) || id,
    tier: string(metadata.tier) || (isLocal ? 'tier1_host' : powerKind === 'gcp_instance' ? 'tier3_cloud_spot' : 'tier2_fleet'),
    availability_policy: string(metadata.availability_policy) ?? null,
    labels: strings(metadata.labels) ?? [],
    site: string(metadata.site ?? scheduling.site) ?? null,
    network_tier: string(metadata.network_tier ?? scheduling.network_tier) ?? (isLocal ? 'lan' : null),
    preferred_for: strings(metadata.preferred_for ?? scheduling.preferred_for) ?? [],
    priority,
    power_kind: powerKind,
    sleep_configured: host.fleetSleep && (powerKind === 'wol' || powerKind === 'opl_fleet'),
    ...(slotPolicy.maxSlots !== null ? { max_slots: slotPolicy.maxSlots } : {}),
    ...(slotPolicy.exclusiveTags.length > 0 ? { exclusive_tags: slotPolicy.exclusiveTags } : {}),
  };
}

interface ProcessResult {
  code: number | null;
  timedOut: boolean;
  missing: boolean;
  stdout: Buffer;
  stderr: Buffer;
  stdoutTruncated: boolean;
  stderrTruncated: boolean;
}

function commandEnv(): NodeJS.ProcessEnv {
  return {
    ...process.env,
    PATH: [process.env.PATH, path.join(home(), '.local/bin'), '/opt/homebrew/bin', '/usr/local/bin', '/usr/bin', '/bin']
      .filter(Boolean).join(path.delimiter),
  };
}

function run(
  executable: string,
  args: string[],
  timeoutMs: number,
  limit: number,
  input?: Buffer,
  env = commandEnv(),
  cwd?: string,
  hooks?: RunStreamHooks,
): Promise<ProcessResult> {
  return new Promise((resolve) => {
    const child = spawn(executable, args, { cwd, env, stdio: ['pipe', 'pipe', 'pipe'], detached: true });
    let timedOut = false;
    let missing = false;
    const capture = (stream: NodeJS.ReadableStream, maxBytes: number, onChunk?: (text: string) => void) => {
      const chunks: Buffer[] = [];
      let length = 0;
      let truncated = false;
      const decoder = onChunk ? new TextDecoder('utf-8', { ignoreBOM: true }) : null;
      stream.on('data', (chunk: Buffer) => {
        if (decoder && onChunk) {
          const decoded = decoder.decode(chunk, { stream: true });
          if (decoded) onChunk(decoded);
        }
        const remaining = maxBytes - length;
        if (chunk.length > remaining) truncated = true;
        if (remaining > 0) {
          const part = chunk.subarray(0, remaining);
          chunks.push(part);
          length += part.length;
        }
      });
      stream.once('end', () => {
        if (decoder && onChunk) {
          const tail = decoder.decode();
          if (tail) onChunk(tail);
        }
      });
      return { bytes: () => Buffer.concat(chunks, length), truncated: () => truncated };
    };
    const out = capture(child.stdout, limit, hooks?.onStdout);
    const err = capture(child.stderr, hooks?.stderrLimit ?? limit, hooks?.onStderr);
    child.once('error', () => { missing = true; });
    const timer = setTimeout(() => {
      timedOut = true;
      try {
        if (child.pid) process.kill(-child.pid, 'SIGKILL');
      } catch {
        child.kill('SIGKILL');
      }
      child.stdout.destroy();
      child.stderr.destroy();
      child.stdin.destroy();
    }, timeoutMs);
    child.stdin.on('error', () => { /* command may exit before consuming stdin */ });
    child.stdin.end(input);
    child.once('close', (code) => {
      clearTimeout(timer);
      resolve({ code, timedOut, missing, stdout: out.bytes(), stderr: err.bytes(),
        stdoutTruncated: out.truncated(), stderrTruncated: err.truncated() });
    });
  });
}

function tcpProbe(address: string, port: number, timeoutMs: number): Promise<boolean> {
  return new Promise((resolve) => {
    const socket = net.createConnection({ host: address, port });
    const finish = (online: boolean) => {
      clearTimeout(timer);
      socket.destroy();
      resolve(online);
    };
    const timer = setTimeout(() => finish(false), timeoutMs);
    socket.once('connect', () => finish(true));
    socket.once('error', () => finish(false));
  });
}

function sshAlias(value: unknown): string | undefined {
  const alias = string(value);
  return alias && SSH_ALIAS.test(alias) ? alias : undefined;
}

async function selectRoute(host: Host, timeoutMs = 1000) {
  const defaultAlias = sshAlias(host.route.ssh);
  const lanAlias = sshAlias(host.route.lan_ssh) || defaultAlias;
  const address = string(host.route.lan_host);
  const port = host.route.lan_probe_port ?? object(host.route.power_control).lan_probe_port;
  const probePort = typeof port === 'number' && Number.isInteger(port) && port > 0 && port <= 65535 ? port : 22;
  if (address && lanAlias && await tcpProbe(address, probePort, timeoutMs)) {
    return { alias: lanAlias, channel: 'lan' as const };
  }
  return { alias: defaultAlias, channel: defaultAlias ? 'tailscale_or_ssh' as const : null };
}

function resolveSshControlFlags(): string[] {
  if (process.env.OPL_SSH_CONTROL_MASTER === '0') return [];
  const uid = typeof process.getuid === 'function' ? process.getuid() : -1;
  if (uid < 0) return [];
  const dir = path.join('/tmp', `opl-ssh-${uid}`);
  // Keep ControlPath well under macOS 104-byte sun_path limit (103 usable bytes),
  // reserving 40 bytes for OpenSSH %C hash and 17 bytes for ".<16-char>" temp socket suffix.
  if (Buffer.byteLength(`${dir}/${'0'.repeat(40)}.${'0'.repeat(16)}`) > 103) return [];
  try {
    fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
    const st = fs.lstatSync(dir);
    if (st.isSymbolicLink() || !st.isDirectory() || st.uid !== uid) return [];
    if ((st.mode & 0o777) !== 0o700) {
      fs.chmodSync(dir, 0o700);
    }
  } catch {
    return [];
  }
  return [
    '-o', 'ControlMaster=auto',
    '-o', 'ControlPersist=120',
    '-o', `ControlPath=${dir}/%C`,
  ];
}

function ssh(alias: string, command: string, timeoutMs: number, limit: number, input?: Buffer, hooks?: RunStreamHooks) {
  return run('ssh', [...SSH_FLAGS, ...resolveSshControlFlags(), alias, command], timeoutMs, limit, input, commandEnv(), undefined, hooks);
}

async function probeSsh(host: Host, budgetMs = 5000) {
  if (host.isLocal) {
    return { online: true, channel: 'local' as const };
  }
  const deadline = Date.now() + budgetMs;
  const route = await selectRoute(host, Math.min(1000, budgetMs));
  const remaining = deadline - Date.now();
  const online = route.alias && remaining > 0 ? (await ssh(route.alias, 'true', remaining, 1024)).code === 0 : false;
  return { online, channel: route.channel };
}

async function readTailscale() {
  const result = await run('tailscale', ['status', '--json'], 3000, 2 * 1024 * 1024);
  if (result.code !== 0 || result.stdoutTruncated) return null;
  const payload = parseObject(result.stdout.toString());
  return Object.keys(payload).length ? [payload.Self, ...Object.values(object(payload.Peer))].map(object) : null;
}

function tailscalePeerInfo(host: Host, peers: Fields[] | null): { online: boolean | null; ip: string | null } {
  const name = string(host.route.tailscale_host)?.toLowerCase().replace(/\.$/, '');
  if (!name || !peers) return { online: null, ip: null };
  const shortTarget = name.split('.')[0];
  const matched = peers.find((peer) => {
    const candidates = [
      string(peer.HostName),
      string(peer.DNSName),
      string(peer.DNSName)?.split('.')[0],
    ]
      .filter((v): v is string => Boolean(v))
      .map((v) => v.toLowerCase().replace(/\.$/, ''));
    return candidates.includes(name) || (Boolean(shortTarget) && candidates.includes(shortTarget));
  });
  if (!matched) return { online: false, ip: null };
  const rawIps = strings(matched.TailscaleIPs) ?? [];
  const ip = rawIps.find((addr) => isIP(addr) === 4) ?? rawIps.find((addr) => isIP(addr) !== 0) ?? null;
  return { online: matched.Online === true, ip };
}

function tailscaleOnline(host: Host, peers: Fields[] | null): boolean | null {
  return tailscalePeerInfo(host, peers).online;
}

export function remoteHostCounts() {
  const hosts = [...loadRegistry().hosts.values()];
  return {
    fleet: hosts.filter((host) => host.source !== 'companion_config').length,
    config: hosts.filter((host) => host.source !== 'opl_fleet').length,
    merged: hosts.filter((host) => host.source === 'merged').length,
  };
}

export async function executeRemoteComputeTool(name: string, rawArgs: unknown = {}): Promise<unknown> {
  const args = object(rawArgs);
  const { hosts, blacklist } = loadRegistry();
  if (name === 'list_remote_hosts') {
    const entries = [...hosts.values()].sort((a, b) => a.id.localeCompare(b.id));
    if (args.probe !== true) return { hosts: entries.map(hostSummary) };
    const peers = await readTailscale();
    return { hosts: await Promise.all(entries.map(async (host) => ({
      ...hostSummary(host), ...await probeSsh(host), tailscale_online: tailscaleOnline(host, peers),
    }))) };
  }
  if (name === 'select_remote_host') {
    return selectRemoteHost(hosts, args);
  }
  if (name === 'remote_queue') {
    return executeRemoteQueueTool(args, hosts);
  }
  if (name === 'discover_fleet_nodes') {
    return executeFleetDiscoverTool(args);
  }
  if (name === 'fleet_dispatch_analytics') {
    return executeFleetAnalyticsTool(args);
  }
  if (name === 'remote_job_start') {
    const res = await dispatchRemoteJobStartWithQueue(hosts, args, blacklist);
    delete res._internal_host;
    delete res._internal_lease_handle;
    return res;
  }
  if (name === 'remote_repo_run') {
    const res = await dispatchRemoteRepoRunWithQueue(hosts, args, blacklist);
    delete res._internal_host;
    delete res._internal_lease_handle;
    return res;
  }
  const execRuntime: ExecRuntime = name === 'remote_exec' ? parseExecRuntime(args.runtime) : 'wsl';
  const execSlotReq = name === 'remote_exec' ? parseSlotAndQueueArgs(args, false) : undefined;
  const allowAuto = name === 'remote_exec';
  const targetLookupArgs: Fields =
    name === 'remote_exec' && execRuntime === 'windows' && args.host === 'auto'
      ? {
          ...args,
          requires: Array.from(
            new Set([
              ...(args.requires === undefined ? [] : stringList(args.requires, 'requires')),
              'windows',
              'wsl',
            ]),
          ),
        }
      : args;
  const { host, selection } = await resolveTargetHost(hosts, targetLookupArgs, allowAuto, execSlotReq);
  if (name === 'remote_host_power') return hostPower(host, args, hosts);

  const cwd = optionalString(args.cwd, 'cwd');
  const requires = targetLookupArgs.requires === undefined ? [] : stringList(targetLookupArgs.requires, 'requires');
  const explicitPrefer = args.prefer === undefined ? [] : stringList(args.prefer, 'prefer');
  const prefer = explicitPrefer.length ? explicitPrefer : (selection?.effective_prefer ?? []);
  const autoPreferApplied = explicitPrefer.length === 0 && Boolean(selection?.auto_prefer_applied);
  const hostSecrets = hostPrivateSecrets(host);

  if (name === 'remote_exec') {
    if (execRuntime === 'windows' && !hostSupportsWindowsRuntime(host)) {
      throw new Error(`目标主机 ${host.id} 不支持 runtime="windows"（需具备 windows / wsl 双轨能力）。`);
    }
    if (args.auto_promote_to_job !== undefined && typeof args.auto_promote_to_job !== 'boolean') {
      throw new Error('auto_promote_to_job 必须是布尔值。');
    }
    const argv = commandArguments(args, blacklist, true, execRuntime);
    const isWinDriveCwd = execRuntime === 'windows' && cwd !== undefined && /^[A-Za-z]:[\\/]/.test(cwd);
    if (isWinDriveCwd) {
      if (cwd.includes('..')) {
        throw new Error('Windows cwd 不允许包含 .. 路径段。');
      }
      if (host.roots !== undefined) {
        throw new Error('该主机配置了 allowed_remote_roots，runtime="windows" 请使用受控 WSL 路径或省略 cwd。');
      }
    }
    const workerCwd = isWinDriveCwd ? undefined : cwd;
    const encodedCommand =
      execRuntime === 'windows'
        ? buildWindowsPowerShellEncodedCommand(
            args,
            argv,
            isWinDriveCwd ? cwd : undefined,
            cwd === undefined && host.roots === undefined,
          )
        : undefined;
    const rawSummary = redactRouteText(host, summarizeCommand(args));
    const summary = execRuntime === 'windows' ? `[win] ${rawSummary}` : rawSummary;
    const taskCategory = classifyTaskCategory(rawSummary, { argv, cwd, prefer, requires });
    const hasExplicitTimeout = args.timeout_sec !== undefined;
    const timeout = hasExplicitTimeout
      ? integer(args.timeout_sec, 30, 1, 600, 'timeout_sec')
      : resolveDefaultExecTimeoutSec(taskCategory);
    const idleTimeout =
      args.idle_timeout_sec === undefined
        ? undefined
        : integer(args.idle_timeout_sec, 60, 1, 600, 'idle_timeout_sec');
    const promoteAfterExplicit =
      args.promote_after_sec === undefined
        ? undefined
        : integer(args.promote_after_sec, 30, 1, 600, 'promote_after_sec');
    const autoPromote =
      args.auto_promote_to_job === true ||
      (args.auto_promote_to_job === undefined && promoteAfterExplicit !== undefined);
    const promoteAfterSec =
      promoteAfterExplicit ?? (hasExplicitTimeout ? timeout : Math.min(30, timeout));
    const promotedJobTimeout =
      hasExplicitTimeout && timeout > promoteAfterSec ? timeout : undefined;
    const limit = integer(args.max_output_bytes, 32768, 1, MAX_OUTPUT, 'max_output_bytes');
    const slotReq = execSlotReq ?? parseSlotAndQueueArgs(args, false);
    const gatedExecCapacity = shouldGateHostCapacity(host, slotReq, args, false);
    if (gatedExecCapacity) {
      assertStaticHostSlotCapacity(host, slotReq);
    }
    const localExecReservation = gatedExecCapacity
      ? await reserveLocalHostCapacity(host, slotReq, requires)
      : null;
    let leaseSetup: { lease?: LeaseHandle; skippedReason?: string } = {};
    let leaseReleased: boolean | undefined;
    let leaseRetainedByJob = false;
    try {
      const leaseDefaultTtl = autoPromote
        ? Math.max(3600, (promotedJobTimeout ?? timeout) + 300)
        : Math.max(300, timeout + 120);
      leaseSetup = await maybeAcquireLease(
        host,
        args,
        leaseDefaultTtl,
        execRuntime === 'windows' ? 'rc-win-exec' : 'rc-exec',
        autoPromote && Boolean(selection),
        slotReq,
        requires,
      );
    } catch (err) {
      releaseLocalHostReservation(localExecReservation);
      throw err;
    }
    const recordExecCapacity = gatedExecCapacity || Boolean(leaseSetup.lease);
    const execEffectiveExclNode = effectiveExclusiveNodeForHost(host, slotReq);
    const execEffectiveTags = effectiveExclusiveTagsForHost(host, slotReq, requires);
    const startedAt = new Date().toISOString();
    const execRunId = 'rc-exec-' + randomBytes(6).toString('hex');
    const prov = resolveOriginProvenance(args);
    const trimmedCmd = rawSummary.trim();
    const isQuickProbe =
      !autoPromote &&
      execRuntime !== 'windows' &&
      (trimmedCmd === 'true' || trimmedCmd === 'pwd' || trimmedCmd === 'hostname' || trimmedCmd === 'uname -a' ||
        (trimmedCmd.startsWith('printf ') && /(-ok|job-done|probe|ping)/.test(trimmedCmd)));
    if (!isQuickProbe) {
      matrixBus.startPane(
        {
          paneId: execRunId,
          executedOn: host.id,
          routeChannel: host.isLocal ? 'local' : 'ssh',
          originCarrier: prov.originCarrier,
          originContext: prov.originContext || (cwd ? cwdBasename(cwd) : null),
          taskCategory,
          commandSummary: summary,
          startedAt,
          woken: selection?.woken === true,
        },
        hostSecrets,
      );
      registerInflightRemoteJob({
        job_id: execRunId,
        run_id: execRunId,
        kind: 'exec',
        host_id: host.id,
        started_at: startedAt,
        summary,
        cwd,
        origin_node: prov.originNode,
        origin_carrier: prov.originCarrier,
        origin_context: prov.originContext ?? undefined,
        route_channel: host.isLocal ? 'local' : null,
        woken: selection?.woken === true,
        ...(recordExecCapacity
          ? {
              slots: slotReq.slots,
              exclusive_node: execEffectiveExclNode,
              exclusive_tags: execEffectiveTags,
              ...(leaseSetup.lease ? { lease_id: leaseSetup.lease.lease_id } : {}),
            }
          : {}),
      });
      if (recordExecCapacity) {
        releaseLocalHostReservation(localExecReservation);
      }
      recordBridgeDispatchAndNotify(
        {
          run_id: execRunId,
          origin_node: prov.originNode,
          origin_carrier: prov.originCarrier,
          origin_context: prov.originContext || (cwd ? cwdBasename(cwd) : null),
          executed_on: host.id,
          route_channel: host.isLocal ? 'local' : null,
          command_summary: summary,
          status: 'started',
          started_at: startedAt,
          finished_at: startedAt,
          duration_ms: 0,
          exit_code: null,
          woken: selection?.woken === true,
          fallback: false,
        },
        { isBackgroundOrRepoJob: false },
      );
    }
    let recordedTerminal = false;
    let caughtExecErr: unknown;
    let stderrHold = '';
    const streamHooks: RunStreamHooks = {
      stderrLimit: limit + 4096,
      ...(isQuickProbe
        ? {}
        : {
            onStdout: (chunk) => matrixBus.appendChunk(execRunId, 'stdout', chunk, hostSecrets),
            onStderr: (chunk) => {
              stderrHold += chunk;
              const markerIdx = stderrHold.indexOf(WORKER_METRICS_TRAILER_PREFIX);
              if (markerIdx !== -1) {
                const before = stderrHold.slice(0, markerIdx);
                if (before) matrixBus.appendChunk(execRunId, 'stderr', before, hostSecrets);
                stderrHold = '';
                return;
              }
              const nlIdx = stderrHold.lastIndexOf('\n');
              if (nlIdx !== -1) {
                const emitPart = stderrHold.slice(0, nlIdx + 1);
                stderrHold = stderrHold.slice(nlIdx + 1);
                if (emitPart) matrixBus.appendChunk(execRunId, 'stderr', emitPart, hostSecrets);
              }
            },
          }),
    };
    try {
      if (autoPromote) {
        const candidateJobId = Date.now() + '-' + randomBytes(8).toString('hex');
        const streamLive = !isQuickProbe && matrixBus.subscriberCount > 0;
        const { value: promoRes, channel } = await workerJsonWithChannel(
          host,
          'exec_or_promote',
          {
            id: candidateJobId,
            argv,
            cwd: workerCwd,
            max_output_bytes: limit,
            promote_after: promoteAfterSec,
            started_at: startedAt,
            summary,
            stream_live: streamLive,
            ...(execRuntime === 'windows' ? { runtime: 'windows', encoded_command: encodedCommand } : {}),
            ...(leaseSetup.lease ? { lease: leaseSetup.lease } : {}),
            ...(promotedJobTimeout !== undefined ? { job_timeout: promotedJobTimeout } : {}),
            ...(idleTimeout !== undefined ? { idle_timeout: idleTimeout } : {}),
          },
          outerWorkerTimeoutMs(host, promoteAfterSec),
          streamLive ? (chunk) => matrixBus.appendChunk(execRunId, 'stdout', chunk, hostSecrets) : undefined,
        );
        if (promoRes.promoted === true) {
          const jobId = string(promoRes.job_id) || candidateJobId;
          const nextOffset = typeof promoRes.next_offset === 'number' ? promoRes.next_offset : 0;
          const stdoutSoFar = typeof promoRes.stdout === 'string' ? promoRes.stdout : '';
          const stderrSoFar = typeof promoRes.stderr === 'string' ? promoRes.stderr : '';
          leaseRetainedByJob = true;
          const promotedAt = new Date().toISOString();
          if (!isQuickProbe) {
            unregisterInflightRemoteJob(execRunId);
            matrixBus.removePane(execRunId);
          }
          matrixBus.startPane(
            {
              paneId: 'rc-job-' + jobId,
              executedOn: host.id,
              routeChannel: host.isLocal ? 'local' : 'job',
              originCarrier: prov.originCarrier,
              originContext: prov.originContext || (cwd ? cwdBasename(cwd) : null),
              taskCategory,
              commandSummary: summary,
              startedAt,
              woken: selection?.woken === true,
            },
            hostSecrets,
          );
          if (stdoutSoFar) matrixBus.appendChunk('rc-job-' + jobId, 'stdout', stdoutSoFar, hostSecrets);
          if (stderrSoFar) matrixBus.appendChunk('rc-job-' + jobId, 'stderr', stderrSoFar, hostSecrets);
          trackMatrixBackgroundJob(jobId, host.id, nextOffset);
          registerInflightRemoteJob({
            job_id: jobId,
            run_id: 'rc-job-' + jobId,
            kind: 'job',
            host_id: host.id,
            started_at: startedAt,
            summary,
            cwd,
            origin_node: prov.originNode,
            origin_carrier: prov.originCarrier,
            origin_context: prov.originContext ?? undefined,
            route_channel: channel,
            woken: selection?.woken === true,
            ...(recordExecCapacity
              ? {
                  slots: slotReq.slots,
                  exclusive_node: execEffectiveExclNode,
                  exclusive_tags: execEffectiveTags,
                }
              : {}),
            ...(leaseSetup.lease ? { lease_id: leaseSetup.lease.lease_id } : {}),
          });
          releaseLocalHostReservation(localExecReservation);
          recordedTerminal = true;
          await recordFleetRunHistory(host, {
            runId: 'rc-job-' + jobId,
            status: 'started',
            summary,
            cwd,
            exitCode: null,
            timedOut: false,
            startedAt,
            finishedAt: promotedAt,
            dispatchId: leaseSetup.lease?.lease_id,
            score: selection?.score,
            requires,
            prefer,
            autoPreferApplied,
            taskCategory,
            originNode: prov.originNode,
            originCarrier: prov.originCarrier,
            originContext: prov.originContext ?? undefined,
            routeChannel: channel,
            woken: selection?.woken === true,
            wakeMs: selection?.wake_ms,
            isBackgroundOrRepoJob: true,
            promotedJobId: jobId,
            removeRunId: execRunId,
          });
          return {
            host_id: host.id,
            channel,
            ...(args.runtime !== undefined || execRuntime === 'windows' ? { runtime: execRuntime } : {}),
            status: 'promoted_to_job',
            promoted_to_job: true,
            job_id: jobId,
            pid: typeof promoRes.pid === 'number' ? promoRes.pid : null,
            exit_code: null,
            timed_out: false,
            stdout: stdoutSoFar,
            stderr: stderrSoFar,
            next_offset: nextOffset,
            hint: `命令在 ${promoteAfterSec}s 同步窗口内仍在运行，已无缝转为后台任务 ${jobId}；请使用 remote_job_status(host="${host.id}", job_id="${jobId}") 轮询后续输出与终态。`,
            ...(selection ? { selection } : {}),
            ...(leaseSetup.lease ? { lease_id: leaseSetup.lease.lease_id, lease_retained_by_job: true } : {}),
            ...(leaseSetup.skippedReason ? { lease_skipped_reason: leaseSetup.skippedReason } : {}),
          };
        }
        const finishedAt = new Date().toISOString();
        const exitCode = typeof promoRes.exit_code === 'number' ? promoRes.exit_code : 1;
        const timedOut = promoRes.timed_out === true;
        const timeoutReason = timedOut
          ? ((string(promoRes.timeout_reason) as TimeoutReason | undefined) ?? 'exec_timeout')
          : undefined;
        const finalStatus = timedOut ? 'timed_out' : exitCode === 0 ? 'completed' : 'failed';
        const stdoutStr = typeof promoRes.stdout === 'string' ? promoRes.stdout : '';
        const stderrStr = typeof promoRes.stderr === 'string' ? promoRes.stderr : '';
        const stdoutTrunc = promoRes.stdout_truncated === true;
        const stderrTrunc = promoRes.stderr_truncated === true;
        const rawMetrics = object(promoRes.metrics);
        const promoMetrics: WorkerResourceMetrics = {
          ...(typeof rawMetrics.exec_ms === 'number' ? { exec_ms: rawMetrics.exec_ms } : {}),
          ...(typeof rawMetrics.peak_rss_mb === 'number' ? { peak_rss_mb: rawMetrics.peak_rss_mb } : {}),
          ...(typeof rawMetrics.cpu_user_ms === 'number' ? { cpu_user_ms: rawMetrics.cpu_user_ms } : {}),
          ...(typeof rawMetrics.cpu_sys_ms === 'number' ? { cpu_sys_ms: rawMetrics.cpu_sys_ms } : {}),
          ...(typeof rawMetrics.load_1m === 'number' ? { load_1m: rawMetrics.load_1m } : {}),
          ...(typeof rawMetrics.worker_timed_out === 'boolean' ? { worker_timed_out: rawMetrics.worker_timed_out } : {}),
          ...(timeoutReason ? { timeout_reason: timeoutReason } : {}),
        };
        if (!isQuickProbe) {
          if (!streamLive) {
            if (stdoutStr) matrixBus.appendChunk(execRunId, 'stdout', stdoutStr, hostSecrets);
            if (stderrStr) matrixBus.appendChunk(execRunId, 'stderr', stderrStr, hostSecrets);
          }
          unregisterInflightRemoteJob(execRunId);
          matrixBus.completePane({
            paneId: execRunId,
            status: finalStatus,
            exitCode,
            finishedAt,
            peakRssMb: promoMetrics.peak_rss_mb ?? null,
          });
        }
        recordedTerminal = true;
        const failureExcerpt =
          finalStatus === 'completed' ? null : extractFailureExcerpt(stderrStr, stdoutStr, hostSecrets);
        await recordFleetRunHistory(host, {
          runId: execRunId,
          status: finalStatus,
          summary,
          cwd,
          exitCode,
          timedOut,
          timeoutReason,
          failureExcerpt,
          startedAt,
          finishedAt,
          dispatchId: leaseSetup.lease?.lease_id,
          score: selection?.score,
          requires,
          prefer,
          autoPreferApplied,
          taskCategory,
          originNode: prov.originNode,
          originCarrier: prov.originCarrier,
          originContext: prov.originContext ?? undefined,
          routeChannel: channel,
          woken: selection?.woken === true,
          wakeMs: selection?.wake_ms,
          metrics: promoMetrics,
          isBackgroundOrRepoJob: false,
        });
        return {
          host_id: host.id,
          channel,
          exit_code: exitCode,
          ...(args.runtime !== undefined || execRuntime === 'windows' ? { runtime: execRuntime } : {}),
          promoted_to_job: false,
          timed_out: timedOut,
          ...(timeoutReason ? { timeout_reason: timeoutReason } : {}),
          stdout: stdoutStr,
          stderr: stderrStr,
          stdout_truncated: stdoutTrunc,
          stderr_truncated: stderrTrunc,
          ...(selection ? { selection } : {}),
          ...(leaseSetup.lease ? { lease_id: leaseSetup.lease.lease_id } : {}),
          ...(leaseSetup.skippedReason ? { lease_skipped_reason: leaseSetup.skippedReason } : {}),
          ...(leaseSetup.lease ? { lease_released: (leaseReleased = await releaseFleetLease(leaseSetup.lease)) } : {}),
        };
      }

      const { result, channel } = await runWorker(
        host,
        'exec',
        {
          argv,
          cwd: workerCwd,
          timeout,
          ...(idleTimeout !== undefined ? { idle_timeout: idleTimeout } : {}),
          emit_metrics: true,
          ...(execRuntime === 'windows' ? { runtime: 'windows', encoded_command: encodedCommand } : {}),
        },
        outerWorkerTimeoutMs(host, timeout),
        limit,
        undefined,
        streamHooks,
      );
      if (!isQuickProbe && stderrHold && !stderrHold.includes(WORKER_METRICS_TRAILER_PREFIX)) {
        matrixBus.appendChunk(execRunId, 'stderr', stderrHold, hostSecrets);
      }
      const rawFullStderr = result.stderr.toString('utf8');
      const { cleanStderr: strippedStderrStr, metrics, hasTrailer } =
        extractWorkerMetricsTrailer(rawFullStderr);
      const strippedStderrBuf = Buffer.from(strippedStderrStr, 'utf8');
      const stderrTruncated = strippedStderrBuf.length > limit;
      const boundedStderrBuf = stderrTruncated ? strippedStderrBuf.subarray(0, limit) : strippedStderrBuf;

      const finishedAt = new Date().toISOString();
      let timedOut = false;
      let timeoutReason: TimeoutReason | undefined;
      if (result.timedOut) {
        timedOut = true;
        timeoutReason = 'channel_timeout';
      } else if (hasTrailer) {
        if (metrics.worker_timed_out === true) {
          timedOut = true;
          timeoutReason = metrics.timeout_reason ?? 'exec_timeout';
        }
      } else if (result.code === 124) {
        timedOut = true;
        timeoutReason = 'exec_timeout';
      }
      const finalStatus = timedOut ? 'timed_out' : result.code === 0 ? 'completed' : 'failed';
      const stdoutStr = redactRouteText(host, textOutput(result.stdout, result.stdoutTruncated));
      const stderrStr =
        result.code === 255
          ? transportDiagnostic(host, boundedStderrBuf)
          : redactRouteText(host, textOutput(boundedStderrBuf, stderrTruncated));
      const failureExcerpt =
        finalStatus === 'completed'
          ? null
          : extractFailureExcerpt(stderrStr, stdoutStr, hostSecrets) ??
            (timedOut && timeoutReason === 'channel_timeout'
              ? '外层 SSH/进程通道响应超时，远端未在宽限窗口内回传终态。'
              : null);
      if (!isQuickProbe) {
        unregisterInflightRemoteJob(execRunId);
        matrixBus.completePane({
          paneId: execRunId,
          status: finalStatus,
          exitCode: result.code,
          finishedAt,
          peakRssMb: metrics.peak_rss_mb ?? null,
        });
      }
      recordedTerminal = true;
      await recordFleetRunHistory(host, {
        runId: execRunId,
        status: finalStatus,
        summary,
        cwd,
        exitCode: result.code,
        timedOut,
        timeoutReason,
        failureExcerpt,
        startedAt,
        finishedAt,
        dispatchId: leaseSetup.lease?.lease_id,
        score: selection?.score,
        requires,
        prefer,
        autoPreferApplied,
        taskCategory,
        originNode: prov.originNode,
        originCarrier: prov.originCarrier,
        originContext: prov.originContext ?? undefined,
        routeChannel: channel,
        woken: selection?.woken === true,
        wakeMs: selection?.wake_ms,
        metrics,
        isBackgroundOrRepoJob: false,
      });
      return {
        host_id: host.id,
        channel,
        exit_code: result.code,
        ...(args.runtime !== undefined || execRuntime === 'windows' ? { runtime: execRuntime } : {}),
        timed_out: timedOut,
        ...(timeoutReason ? { timeout_reason: timeoutReason } : {}),
        stdout: stdoutStr,
        stderr: stderrStr,
        stdout_truncated: result.stdoutTruncated,
        stderr_truncated: stderrTruncated,
        ...(selection ? { selection } : {}),
        ...(leaseSetup.lease ? { lease_id: leaseSetup.lease.lease_id } : {}),
        ...(leaseSetup.skippedReason ? { lease_skipped_reason: leaseSetup.skippedReason } : {}),
        ...(leaseSetup.lease ? { lease_released: (leaseReleased = await releaseFleetLease(leaseSetup.lease)) } : {}),
      };
    } catch (err) {
      caughtExecErr = err;
      throw err;
    } finally {
      if (!isQuickProbe && !recordedTerminal) {
        unregisterInflightRemoteJob(execRunId);
        const failAt = new Date().toISOString();
        const errMsg = caughtExecErr instanceof Error ? caughtExecErr.message : String(caughtExecErr ?? '');
        const isOuterTimeout = /远端操作超时/.test(errMsg);
        const failStatus = isOuterTimeout ? 'timed_out' : 'failed';
        const failReason: TimeoutReason | undefined = isOuterTimeout ? 'channel_timeout' : undefined;
        matrixBus.completePane({
          paneId: execRunId,
          status: failStatus,
          exitCode: isOuterTimeout ? null : 1,
          finishedAt: failAt,
        });
        recordBridgeDispatchAndNotify(
          {
            run_id: execRunId,
            origin_node: prov.originNode,
            origin_carrier: prov.originCarrier,
            origin_context: prov.originContext || (cwd ? cwdBasename(cwd) : null),
            executed_on: host.id,
            route_channel: host.isLocal ? 'local' : null,
            command_summary: summary,
            status: failStatus,
            started_at: startedAt,
            finished_at: failAt,
            duration_ms: Math.max(0, Date.parse(failAt) - Date.parse(startedAt)) || 0,
            exit_code: isOuterTimeout ? null : 1,
            woken: selection?.woken === true,
            fallback: false,
            ...(failReason ? { timeout_reason: failReason } : {}),
            failure_excerpt: extractFailureExcerpt(errMsg, '', hostSecrets),
          },
          { isBackgroundOrRepoJob: false },
        );
      }
      releaseLocalHostReservation(localExecReservation);
      if (leaseSetup.lease && !leaseRetainedByJob && leaseReleased === undefined) {
        await releaseFleetLease(leaseSetup.lease);
      }
      if (recordExecCapacity && !leaseRetainedByJob) {
        scheduleImmediatePendingQueueDrain();
      }
    }
  }
  if (name === 'remote_job_list') {
    return workerJson(host, 'list', { limit: integer(args.limit, 20, 1, 100, 'limit') });
  }
  if (name === 'remote_job_status' || name === 'remote_job_kill') {
    const id = string(args.job_id);
    if (!id || !/^[0-9]{13}-[0-9a-f]{16}$/.test(id)) throw new Error('job_id 格式无效。');
    const rawResponse = name === 'remote_job_kill'
      ? await workerJson(host, 'kill', { id })
      : await workerJson(host, 'status', {
          id,
          tail: integer(args.tail_bytes, 16384, 1, MAX_OUTPUT, 'tail_bytes'),
          offset: args.offset === undefined ? undefined : integer(args.offset, 0, 0, Number.MAX_SAFE_INTEGER, 'offset'),
        });
    return finalizeJobTerminalResponse(host, id, rawResponse);
  }
  if (name === 'remote_read_file') {
    const file = requiredString(args.path, 'path');
    const max = integer(args.max_bytes, 65536, 1, MAX_OUTPUT, 'max_bytes');
    const { result } = await runWorker(host, 'read', { path: file, max }, 30_000, max + 1);
    checkWorkerResult(host, result);
    if (result.stdout.includes(0)) throw new Error('文件含二进制 NUL 字节。');
    const truncated = result.stdoutTruncated || result.stdout.length > max;
    const bytes = result.stdout.subarray(0, max);
    let content: string;
    try {
      content = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(bytes, { stream: truncated });
    } catch {
      throw new Error('文件包含无效 UTF-8 数据。');
    }
    return { content, bytes_read: bytes.length, truncated };
  }
  if (name === 'remote_write_file') {
    const file = requiredString(args.path, 'path');
    if (typeof args.content !== 'string') throw new Error('content 必须是字符串。');
    const input = Buffer.from(args.content);
    if (args.append !== undefined && typeof args.append !== 'boolean') throw new Error('append 必须是布尔值。');
    const mode = optionalString(args.mode, 'mode');
    if (mode && !/^0?[0-7]{3}$/.test(mode)) throw new Error('mode 必须是八进制权限，如 0644。');
    const { result } = await runWorker(host, 'write', {
      path: file, append: args.append === true, mode: mode ? Number.parseInt(mode, 8) : undefined,
    }, 30_000, 1024, input);
    checkWorkerResult(host, result);
    return { written: true, bytes_written: input.length, append: args.append === true };
  }
  throw new Error('未知的 Remote Compute 工具。');
}

function requiredString(value: unknown, name: string): string {
  const result = string(value);
  if (!result) throw new Error(name + ' 必须是非空字符串且不能包含 NUL。');
  return result;
}

function optionalString(value: unknown, name: string): string | undefined {
  return value === undefined ? undefined : requiredString(value, name);
}

function integer(value: unknown, fallback: number, min: number, max: number, name: string): number {
  if (value === undefined) return fallback;
  if (typeof value !== 'number' || !Number.isSafeInteger(value) || value < min || value > max) {
    throw new Error(name + ' 必须是 ' + min + ' 到 ' + max + ' 之间的整数。');
  }
  return value;
}

type ExecRuntime = 'wsl' | 'windows';

function parseExecRuntime(value: unknown): ExecRuntime {
  if (value === undefined) return 'wsl';
  if (value === 'wsl' || value === 'windows') return value;
  throw new Error('runtime 必须是 "wsl" 或 "windows"。');
}

function hostSupportsWindowsRuntime(host: Host): boolean {
  if (host.metadata.windows_wsl_interop === true) return true;
  const labelSet = new Set(hostSummary(host).labels.map((item) => item.toLowerCase()));
  return labelSet.has('windows') && labelSet.has('wsl');
}

function cwdBasename(value: string): string {
  return path.win32.basename(value) || value;
}

function psSingleQuote(value: string): string {
  return "'" + value.replaceAll("'", "''") + "'";
}

function buildWindowsPowerShellEncodedCommand(
  args: Fields,
  argv: string[],
  winDriveCwd?: string,
  defaultUserProfileCwd = false,
): string {
  const lines: string[] = [
    "$ProgressPreference = 'SilentlyContinue'",
    '[Console]::InputEncoding = [System.Text.Encoding]::UTF8',
    '[Console]::OutputEncoding = [System.Text.Encoding]::UTF8',
    '$OutputEncoding = [System.Text.Encoding]::UTF8',
  ];
  if (winDriveCwd !== undefined) {
    lines.push(
      `try { Set-Location -LiteralPath ${psSingleQuote(winDriveCwd)} -ErrorAction Stop } catch { [Console]::Error.WriteLine($_); exit 125 }`,
    );
  } else if (defaultUserProfileCwd) {
    lines.push(
      'if ($env:USERPROFILE -and (Test-Path -LiteralPath $env:USERPROFILE)) { Set-Location -LiteralPath $env:USERPROFILE }',
    );
  }
  if (args.command !== undefined) {
    const scriptBody = requiredString(args.command, 'command');
    lines.push(
      '$global:LASTEXITCODE = 0',
      'try {',
      scriptBody,
      '  if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) { exit $LASTEXITCODE }',
      '} catch {',
      '  [Console]::Error.WriteLine($_)',
      '  exit 1',
      '}',
    );
  } else {
    const quotedInvocation = argv.map(psSingleQuote).join(' ');
    lines.push(
      '$global:LASTEXITCODE = 0',
      'try {',
      `  & ${quotedInvocation}`,
      '  if ($null -ne $LASTEXITCODE) { exit $LASTEXITCODE }',
      '  if (-not $?) { exit 1 }',
      '  exit 0',
      '} catch {',
      '  [Console]::Error.WriteLine($_)',
      '  exit 127',
      '}',
    );
  }
  const encoded = Buffer.from(lines.join('\n'), 'utf16le').toString('base64');
  if (encoded.length > 65_536) {
    throw new Error('远端 Windows PowerShell 编码命令过长。');
  }
  return encoded;
}

function commandArguments(
  args: Fields,
  blacklist: unknown,
  allowArgv: boolean,
  runtime: ExecRuntime = 'wsl',
): string[] {
  const shell = args.command !== undefined;
  if (shell === (args.argv !== undefined) || (!shell && !allowArgv)) {
    throw new Error(allowArgv ? '请提供 command 或 argv，两者选一。' : '请提供 command。');
  }
  let argv: string[];
  if (shell) {
    const cmdText = requiredString(args.command, 'command');
    argv = runtime === 'windows' ? ['powershell.exe', '-Command', cmdText] : ['bash', '-lc', cmdText];
  } else {
    const value = args.argv;
    if (!Array.isArray(value) || !string(value[0]) ||
        !value.every((part) => typeof part === 'string' && !part.includes('\0'))) {
      throw new Error('argv 必须是非空字符串数组，参数不能包含 NUL。');
    }
    argv = value;
  }
  const original = shell ? argv[2] : argv.join(' ');
  if (Buffer.byteLength(JSON.stringify(argv)) > 32 * 1024) throw new Error('远端命令参数过长。');
  // Catch direct, high-impact operations. Remote OS permissions are the execution boundary.
  const command = original.replace(/\\\r?\n/g, '').replace(/['"\\]/g, '').replace(/\r/g, ' ');
  const winCommand = original.replace(/`\r?\n/g, '').replace(/[`'"]/g, '').replace(/\r/g, ' ');
  const sensitive = /(?:^|[\s\/=])(?:authorized_keys2?|sshd_config(?:\.d)?)(?:$|[\s\/;&|<>])/i;
  const writer = /[>]|(?:^|[\s\/;|&])(?:tee|cp|mv|install|rm|truncate|sed|chmod|chown|chattr|unlink|ln|touch|dd|python[0-9.]*|perl|ruby|node)(?:\s|$)/i;
  const disk = /(?:^|[\s\/;|&()])(?:mkfs(?:\.[\w.-]+)?|mke2fs|newfs(?:_[\w]+)?|diskutil\s+(?:erase\w*|partitionDisk)|wipefs|blkdiscard|shred)(?=\s|$)/i;
  const rootMutation = /(?:^|[\s\/;|&()])(?:rm|chmod|chown|chgrp|rsync)\s+[^;&|\n]*?(?<=\s)(?:\/+(?:\.{1,2}\/+)*[.*?]*|\/+(?:etc|usr|bin|sbin|boot|System|Library)(?:\/[*?]*)?)(?=$|[\s;&|)])/i;
  const rawDisk = /\bof\s*=\s*\/dev\/(?!null\b|zero\b|stdout\b|stderr\b|fd\/)[^\s;&|]+|>\s*\/dev\/(?:r?disk|sd|vd|nvme|mmcblk|mapper\/)/i;
  const forkBomb = /(?:^|[;\s])(?:function\s+)?([:\w]+)\s*\(\s*\)\s*\{\s*\1\s*\|\s*\1\s*&/;
  const systemRoot = /^(?:\/+|\/+(?:etc|usr|bin|sbin|boot|System|Library)\/*)$/i;
  const winDisk = /(?:^|[\s;|&({])(?:format-volume|clear-disk|initialize-disk|format\.com|diskpart(?:\.exe)?|bcdedit(?:\.exe)?\s+\/delete\w*|wbadmin(?:\.exe)?\s+delete|vssadmin(?:\.exe)?\s+delete\s+shadows)(?=\s|$)|(?:^|[\s;|&({])format(?:\.com)?\s+[a-z]:/i;
  const winRootMutation = /(?:^|[\s;|&({])(?:remove-item|ri|rm|rmdir|rd|del|erase|takeown|icacls)\b[^;&|\n]*?(?<=\s)(?:[a-z]:[\\/](?:[*?]+)?|[a-z]:[\\/](?:windows|program\s+files(?:\s*\(x86\))?|system\s+volume\s+information)(?:[\\/][*?]*|[\\/]system32(?:[\\/][*?]*)?)?)(?=$|[\s;&|)])/i;
  const winRegMutation = /(?:^|[\s;|&({])reg(?:\.exe)?\s+delete\s+hklm\\(?:system|sam|security|software\\microsoft\\windows\s*nt)\b|(?:^|[\s;|&({])(?:remove-item|ri|rm|del)\b[^;&|\n]*?(?<=\s)hklm:[\\/](?:system|sam|security)\b/i;
  const winRawDisk = /\\\\\.\\physicaldrive\d+/i;
  const winSensitive = /(?:administrators_authorized_keys|programdata[\\/]ssh[\\/]sshd_config)/i;
  const winWriter = /[>]|(?:^|[\s;|&({])(?:set-content|add-content|out-file|copy-item|move-item|new-item|remove-item|icacls|takeown|tee-object|sc|ac|ni|cp|mv|rm|del|copy|move)(?:\s|$)/i;
  const direct = argv[0].split(/[\\/]/).at(-1)?.toLowerCase();
  if (disk.test(command) || rootMutation.test(command) || rawDisk.test(command) || forkBomb.test(command) ||
      winDisk.test(winCommand) || winRootMutation.test(winCommand) || winRegMutation.test(winCommand) || winRawDisk.test(winCommand) ||
      (sensitive.test(command) && writer.test(command)) ||
      (winSensitive.test(winCommand) && (writer.test(command) || winWriter.test(winCommand))) ||
      (!shell && direct && ['rm', 'chmod', 'chown', 'chgrp'].includes(direct) &&
        argv.slice(1).some((arg) => systemRoot.test(path.posix.normalize(arg))))) {
    throw new Error('远程命令触发内置高危操作拦截。');
  }
  if (blacklist !== undefined) {
    const patterns = strings(blacklist);
    if (!patterns) throw new Error('remote_compute.command_blacklist 必须是正则字符串数组。');
    let blocked: boolean;
    try {
      blocked = patterns.map((pattern) => new RegExp(pattern, 'u')).some((pattern) => pattern.test(original));
    } catch {
      throw new Error('remote_compute.command_blacklist 含无效正则。');
    }
    if (blocked) throw new Error('远程命令触发自定义黑名单。');
  }
  return argv;
}

function quote(value: string): string {
  return "'" + value.replaceAll("'", "'\\''") + "'";
}

function textOutput(value: Buffer, truncated: boolean): string {
  return new TextDecoder('utf-8', { ignoreBOM: true }).decode(value, { stream: truncated });
}

function hostPrivateSecrets(host: Host): string[] {
  const power = object(host.route.power_control);
  return [power.mac, power.broadcast, host.route.lan_host, host.route.tailscale_host, host.route.ssh, host.route.lan_ssh]
    .map(string)
    .filter((entry): entry is string => !!entry && (entry === power.mac || isIP(entry) !== 0));
}

function redactRouteText(host: Host, value: string): string {
  for (const secret of hostPrivateSecrets(host)) value = value.replaceAll(secret, '[redacted]');
  return value;
}

function localPythonExecutable(): string {
  for (const candidate of ['/opt/homebrew/bin/python3', '/usr/bin/python3']) {
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      if (fs.statSync(candidate).isFile()) return candidate;
    } catch {
      // try next python3 candidate
    }
  }
  return resolveExecutable('OPL_LOCAL_PYTHON_BIN', 'python3') || 'python3';
}

function isNativeWorkerDisabled(): boolean {
  for (const key of ['OPL_DISABLE_NATIVE_WORKER', 'OPL_FLEET_DISABLE_NATIVE_WORKER']) {
    const raw = (process.env[key] || '').trim().toLowerCase();
    if (raw === '1' || raw === 'true' || raw === 'yes') {
      return true;
    }
  }
  return false;
}

function localNativeWorkerExecutable(): string | undefined {
  if (isNativeWorkerDisabled()) {
    return undefined;
  }
  const explicit = string(process.env.OPL_NATIVE_WORKER_BIN);
  const moduleDir = path.dirname(new URL(import.meta.url).pathname);
  const bundledHelperCandidate = path.resolve(
    moduleDir,
    '../../../Helpers/opl-remote-worker',
  );
  const repoCandidate = path.resolve(
    moduleDir,
    '../../../native/fleet-core/target/release/opl-remote-worker',
  );
  const candidates = [
    ...(explicit ? [expandHome(explicit)] : []),
    bundledHelperCandidate,
    repoCandidate,
    path.join(home(), '.local/bin/opl-remote-worker'),
  ];
  for (const candidate of candidates) {
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      if (fs.statSync(candidate).isFile()) return candidate;
    } catch {
      // try next candidate
    }
  }
  return resolveExecutable('OPL_NATIVE_WORKER_BIN', 'opl-remote-worker') || undefined;
}

async function runWorker(
  host: Host,
  action: string,
  fields: Fields,
  timeoutMs: number,
  limit: number,
  input?: Buffer,
  hooks?: RunStreamHooks,
) {
  const options = JSON.stringify({ ...fields, roots: host.roots });
  const needsWorkerSource =
    action === 'start' ||
    action === 'exec_or_promote' ||
    (action === 'repo_run' && fields.mode === 'job');
  if (host.isLocal) {
    const localHome = home();
    const nativeWorker = action !== 'repo_run' ? localNativeWorkerExecutable() : undefined;
    if (nativeWorker) {
      const nativeRes = await run(
        nativeWorker,
        [action, options],
        timeoutMs,
        limit,
        input,
        { ...commandEnv(), HOME: localHome },
        localHome,
        hooks,
      );
      if (!nativeRes.missing) {
        return { result: nativeRes, channel: 'local' as const };
      }
    }
    const args = ['-c', REMOTE_WORKER, action, options];
    if (needsWorkerSource) args.push(REMOTE_WORKER);
    const result = await run(
      localPythonExecutable(),
      args,
      timeoutMs,
      limit,
      input,
      { ...commandEnv(), HOME: localHome },
      localHome,
      hooks,
    );
    if (result.missing) throw new Error('宿主机无法启动 python3。');
    return { result, channel: 'local' as const };
  }
  const route = await selectRoute(host);
  if (!route.alias) throw new Error('该主机没有可用的 SSH 路由。');

  if (action !== 'repo_run' && !isNativeWorkerDisabled()) {
    const lastMissAt = remoteNativeWorkerMissCache.get(host.id);
    if (lastMissAt === undefined || Date.now() - lastMissAt >= REMOTE_NATIVE_RETRY_TTL_MS) {
      const explicitRemoteBin = string(process.env.OPL_REMOTE_NATIVE_WORKER_PATH)?.trim();
      const remoteBinExpr = explicitRemoteBin
        ? quote(explicitRemoteBin)
        : '"$HOME/.local/bin/opl-remote-worker"';
      const nativeCommand = `if [ -x ${remoteBinExpr} ]; then exec ${remoteBinExpr} ${quote(action)} ${quote(options)}; else printf '${REMOTE_NO_NATIVE_SENTINEL}\\n' >&2; exit 127; fi`;
      if (Buffer.byteLength(nativeCommand) <= 120_000) {
        const nativeHooks: RunStreamHooks | undefined = hooks?.onStderr
          ? {
              ...hooks,
              onStderr: (chunk: string) => {
                if (chunk.includes(REMOTE_NO_NATIVE_SENTINEL)) return;
                hooks.onStderr!(chunk);
              },
            }
          : hooks;
        const nativeRes = await ssh(route.alias, nativeCommand, timeoutMs, limit, input, nativeHooks);
        if (nativeRes.missing) throw new Error('宿主机无法启动 ssh。');
        const missedNative =
          nativeRes.code === 127 &&
          nativeRes.stderr.toString('utf8').includes(REMOTE_NO_NATIVE_SENTINEL);
        if (!missedNative) {
          remoteNativeWorkerMissCache.delete(host.id);
          return { result: nativeRes, channel: route.channel };
        }
        remoteNativeWorkerMissCache.set(host.id, Date.now());
      }
    }
  }

  const script = ['python3', '-c', quote(REMOTE_WORKER), quote(action), quote(options)];
  if (needsWorkerSource) script.push(quote(REMOTE_WORKER));
  const command = script.join(' ');
  if (Buffer.byteLength(command) > 120_000) throw new Error('编码后的远端参数过长。');
  const result = await ssh(route.alias, command, timeoutMs, limit, input, hooks);
  if (result.missing) throw new Error('宿主机无法启动 ssh。');
  return { result, channel: route.channel };
}

function transportDiagnostic(host: Host, stderr: Buffer): string {
  const message = redactRouteText(host, stderr.toString().trim());
  if (message.startsWith('ssh:') || message.includes('host key') || message.includes('Permission denied (')) {
    return 'SSH 连接失败，请核对主机状态、信任记录和非交互认证。';
  }
  return message
    .replace(/\b(?:\d{1,3}\.){3}\d{1,3}\b/g, '[redacted]')
    .replace(/\b(?:[a-f0-9]{2}[:-]){5}[a-f0-9]{2}\b/gi, '[redacted]')
    .replace(/[a-f0-9:]*::[a-f0-9:]*|\b(?:[a-f0-9]{1,4}:){3,7}[a-f0-9]{1,4}\b/gi, (value) => isIP(value) ? '[redacted]' : value);
}

function checkWorkerResult(host: Host, result: ProcessResult): void {
  if (result.timedOut) throw new Error('远端操作超时，请先核对结果。');
  if (result.code !== 0) {
    throw new Error(transportDiagnostic(host, result.stderr) || '远端操作失败（退出码 ' + result.code + '）。');
  }
}

async function workerJsonWithChannel(
  host: Host,
  action: string,
  fields: Fields,
  timeoutMs = 30_000,
  onLiveChunk?: (chunk: string) => void,
): Promise<{ value: Fields; channel: 'local' | 'lan' | 'tailscale_or_ssh' | null }> {
  // JSON escapes can take up to six bytes per log byte, for each of two streams.
  const limit = action === 'status'
    ? Number(fields.tail) * 12 + 4096
    : (action === 'repo_run' && fields.mode === 'sync') || action === 'exec_or_promote'
      ? Number(fields.max_output_bytes || 32768) * 12 + 8192
      : 32_768;
  let liveBuf = '';
  const hooks: RunStreamHooks | undefined = onLiveChunk
    ? {
        stderrLimit: Math.max(limit, 131_072),
        onStderr: (chunk) => {
          liveBuf += chunk;
          let nl: number;
          while ((nl = liveBuf.indexOf('\n')) !== -1) {
            const line = liveBuf.slice(0, nl + 1);
            liveBuf = liveBuf.slice(nl + 1);
            if (line.startsWith('__OPL_LIVE__:')) {
              onLiveChunk(line.slice('__OPL_LIVE__:'.length));
            }
          }
        },
      }
    : undefined;
  const { result, channel } = await runWorker(host, action, fields, timeoutMs, limit, undefined, hooks);
  if (onLiveChunk && liveBuf.startsWith('__OPL_LIVE__:')) {
    onLiveChunk(liveBuf.slice('__OPL_LIVE__:'.length));
  }
  const cleanedStderr = onLiveChunk
    ? Buffer.from(
        result.stderr
          .toString('utf8')
          .split('\n')
          .filter((ln) => !ln.startsWith('__OPL_LIVE__:'))
          .join('\n'),
        'utf8',
      )
    : result.stderr;
  checkWorkerResult(host, { ...result, stderr: cleanedStderr });
  const value = parseObject(result.stdout.toString());
  if (result.stdoutTruncated || !Object.keys(value).length) throw new Error('远端任务响应无效。');
  for (const field of ['output', 'stdout', 'stderr']) {
    if (typeof value[field] === 'string') value[field] = redactRouteText(host, value[field]);
  }
  return { value, channel };
}

async function workerJson(
  host: Host,
  action: string,
  fields: Fields,
  timeoutMs = 30_000,
  onLiveChunk?: (chunk: string) => void,
): Promise<Fields> {
  const { value } = await workerJsonWithChannel(host, action, fields, timeoutMs, onLiveChunk);
  return value;
}

async function gcloud(host: Host, action: string, timeoutMs: number) {
  const { project, zone, instance } = host.power;
  if (![project, zone, instance].every((value) => typeof value === 'string' && /^[a-z0-9][a-z0-9:._-]{0,127}$/i.test(value))) {
    throw new Error('GCP 电源配置缺少有效的 project、zone 或 instance。');
  }
  const env = commandEnv();
  if (fs.existsSync('/opt/homebrew/bin/python3')) env.CLOUDSDK_PYTHON = '/opt/homebrew/bin/python3';
  const flags = action === 'describe' ? ['--format=value(status)'] : ['--quiet', ...(action === 'start' ? ['--async'] : [])];
  return run('gcloud', ['compute', 'instances', action, String(instance),
    '--project', String(project), '--zone', String(zone), ...flags], timeoutMs, 4096, undefined, env);
}

function fleetNativeExecutable(): string | undefined {
  // Respect explicit OPL_FLEET_BIN overrides (e.g. mocks in tests) and native opt-out.
  if (string(process.env.OPL_FLEET_BIN)) return undefined;
  const disableRaw = string(process.env.OPL_FLEET_DISABLE_NATIVE)?.trim().toLowerCase();
  if (disableRaw === '1' || disableRaw === 'true' || disableRaw === 'yes') return undefined;
  const pathDirs = (process.env.PATH || '').split(path.delimiter).filter(Boolean);
  const explicit = string(process.env.OPL_FLEET_CORE_BIN);
  const candidates = [
    ...(explicit ? [expandHome(explicit)] : []),
    path.join(home(), '.local/bin/opl-fleet-core'),
    ...pathDirs.map((dir) => path.join(dir, 'opl-fleet-core')),
  ];
  for (const candidate of candidates) {
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      if (fs.statSync(candidate).isFile()) return candidate;
    } catch {
      // ignore missing/non-executable candidates
    }
  }
  return undefined;
}

function fleetLeaseExecutable(): string | undefined {
  return fleetNativeExecutable() ?? fleetExecutable();
}

function fleetExecutable(): string | undefined {
  const pathDirs = (process.env.PATH || '').split(path.delimiter).filter(Boolean);
  const explicit = string(process.env.OPL_FLEET_BIN);
  const candidates = [
    ...(explicit ? [expandHome(explicit)] : []),
    path.join(home(), '.local/bin/opl-fleet'),
    ...pathDirs.map((dir) => path.join(dir, 'opl-fleet')),
  ];
  for (const candidate of candidates) {
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      if (fs.statSync(candidate).isFile()) return candidate;
    } catch {
      // ignore missing/non-executable candidates
    }
  }
  return undefined;
}

function summarizeCommand(args: Fields): string {
  const raw = typeof args.command === 'string'
    ? args.command
    : Array.isArray(args.argv)
      ? args.argv.join(' ')
      : '';
  const redacted = raw
    .replace(/(\s(?:--token|--api-key|--apikey|--password|--pass|--secret|--auth|--bearer|-t|-p)\s+)(\S+)/gi, '$1***')
    .replace(/(\b[A-Za-z0-9_.-]*(?:TOKEN|SECRET|PASSWORD|PASSWD|API_KEY|APIKEY|AUTH|BEARER)[A-Za-z0-9_.-]*=)(\S+)/gi, '$1***')
    .replace(/\b(?:sk-[A-Za-z0-9_-]{8,}|gh[pousr]_[A-Za-z0-9]{12,}|github_pat_[A-Za-z0-9_]{12,}|AKIA[0-9A-Z]{16})\b/g, '***')
    .trim();
  return redacted.length > 160 ? redacted.slice(0, 159) + '…' : redacted;
}

async function recordFleetRunHistory(host: Host, entry: {
  runId: string;
  status: 'completed' | 'failed' | 'started' | 'unknown' | 'timed_out';
  summary: string;
  cwd?: string;
  exitCode: number | null;
  timedOut: boolean;
  timeoutReason?: TimeoutReason;
  failureExcerpt?: string | null;
  promotedJobId?: string | null;
  removeRunId?: string;
  stateRoot?: string;
  startedAt: string;
  finishedAt: string;
  dispatchId?: string;
  score?: number;
  requires?: string[];
  prefer?: string[];
  autoPreferApplied?: boolean;
  taskCategory?: string;
  originNode?: string;
  originCarrier?: string;
  originContext?: string;
  routeChannel?: string | null;
  woken?: boolean;
  wakeMs?: number;
  metrics?: WorkerResourceMetrics;
  isBackgroundOrRepoJob?: boolean;
}): Promise<void> {
  const summary = redactRouteText(host, entry.summary) || 'remote-compute';
  const durationMs = Math.max(0, Date.parse(entry.finishedAt) - Date.parse(entry.startedAt)) || 0;
  recordBridgeDispatchAndNotify(
    {
      run_id: entry.runId,
      origin_node: entry.originNode || os.hostname().split('.')[0] || 'local',
      origin_carrier: entry.originCarrier || 'mcp',
      origin_context: entry.originContext || (entry.cwd ? cwdBasename(entry.cwd) : null),
      executed_on: host.id,
      route_channel: entry.routeChannel ?? null,
      command_summary: summary,
      status: entry.status,
      started_at: entry.startedAt,
      finished_at: entry.finishedAt,
      duration_ms: durationMs,
      exit_code: entry.exitCode,
      woken: entry.woken === true,
      fallback: false,
      ...(entry.timeoutReason ? { timeout_reason: entry.timeoutReason } : {}),
      ...(entry.failureExcerpt ? { failure_excerpt: entry.failureExcerpt } : {}),
      ...(entry.promotedJobId ? { promoted_job_id: entry.promotedJobId } : {}),
    },
    {
      stateRoot: entry.stateRoot,
      isBackgroundOrRepoJob: entry.isBackgroundOrRepoJob,
      removeRunId: entry.removeRunId,
    },
  );
  if (host.source === 'companion_config' || process.env.OPL_REMOTE_COMPUTE_RECORD_HISTORY === '0') return;
  const executable = fleetExecutable();
  if (!executable) return;
  const baseArgs: string[] = [
    ...fleetBaseArgs(),
    'run-record',
    '--run-id', entry.runId,
    '--executed-on', host.id,
    '--status', entry.status,
    '--source', 'remote-compute',
    '--command-summary', summary,
    '--started-at', entry.startedAt,
    '--finished-at', entry.finishedAt,
  ];
  if (entry.cwd) baseArgs.push('--cwd-label', cwdBasename(entry.cwd));
  if (entry.exitCode !== null && Number.isInteger(entry.exitCode)) baseArgs.push('--exit-code', String(entry.exitCode));
  if (entry.timedOut) baseArgs.push('--timed-out');
  const extraArgs: string[] = [];
  if (entry.dispatchId) extraArgs.push('--dispatch-id', entry.dispatchId);
  if (typeof entry.score === 'number' && Number.isSafeInteger(entry.score)) extraArgs.push('--score', String(entry.score));
  if (entry.requires?.length) extraArgs.push('--requires', entry.requires.join(','));
  if (entry.prefer?.length) extraArgs.push('--prefer', entry.prefer.join(','));
  if (entry.autoPreferApplied) extraArgs.push('--auto-prefer');
  if (entry.taskCategory) extraArgs.push('--task-category', entry.taskCategory);
  if (entry.originNode) extraArgs.push('--origin-node', entry.originNode);
  if (entry.originCarrier) extraArgs.push('--origin-carrier', entry.originCarrier);
  if (entry.originContext) extraArgs.push('--origin-context', entry.originContext);
  if (entry.routeChannel) extraArgs.push('--route-channel', entry.routeChannel);
  if (entry.woken) extraArgs.push('--woken');
  if (typeof entry.wakeMs === 'number' && Number.isFinite(entry.wakeMs) && entry.wakeMs > 0) {
    extraArgs.push('--wake-ms', String(Math.round(entry.wakeMs)));
  }
  if (entry.metrics) {
    const m = entry.metrics;
    if (typeof m.setup_ms === 'number' && Number.isFinite(m.setup_ms)) extraArgs.push('--setup-ms', String(Math.round(m.setup_ms)));
    if (typeof m.exec_ms === 'number' && Number.isFinite(m.exec_ms)) extraArgs.push('--exec-ms', String(Math.round(m.exec_ms)));
    if (typeof m.peak_rss_mb === 'number' && Number.isFinite(m.peak_rss_mb)) extraArgs.push('--peak-rss-mb', String(m.peak_rss_mb));
    if (typeof m.cpu_user_ms === 'number' && Number.isFinite(m.cpu_user_ms)) extraArgs.push('--cpu-user-ms', String(Math.round(m.cpu_user_ms)));
    if (typeof m.cpu_sys_ms === 'number' && Number.isFinite(m.cpu_sys_ms)) extraArgs.push('--cpu-sys-ms', String(Math.round(m.cpu_sys_ms)));
    if (typeof m.load_1m === 'number' && Number.isFinite(m.load_1m)) extraArgs.push('--load-1m', String(m.load_1m));
  }
  const env = { ...commandEnv(), PYTHONDONTWRITEBYTECODE: '1' };
  const result = await run(executable, [...baseArgs, ...extraArgs], 4000, 4096, undefined, env).catch(() => null);
  if (extraArgs.length && (!result || result.code !== 0)) {
    await run(executable, baseArgs, 4000, 4096, undefined, env).catch(() => null);
  }
}

function stringList(value: unknown, field: string): string[] {
  if (value === undefined) return [];
  const items = strings(value);
  if (!items) throw new Error(field + ' 必须是字符串数组。');
  return items.map((item) => item.trim().toLowerCase()).filter(Boolean);
}

function fallbackScoreHost(host: Host, prefer: string[], selectionStatus: string) {
  const summary = hostSummary(host);
  const preferred = new Set(summary.preferred_for.map((item) => item.toLowerCase()));
  const preferredMatch = Math.min(800, 400 * prefer.filter((tag) => preferred.has(tag)).length);
  const availabilityTier = selectionStatus === 'cloud' ? 200
    : summary.availability_policy === 'always_on' ? 280
    : 180;
  const networkLocality = summary.network_tier === 'lan' ? 120
    : summary.network_tier === 'wan' ? 40
    : 0;
  const priorityScore = typeof summary.priority === 'number' ? Math.round(summary.priority / 10) : 50;
  const score = preferredMatch + availabilityTier + networkLocality + priorityScore;
  return {
    ...summary,
    selection_status: selectionStatus,
    score,
    score_breakdown: {
      preferred_match: preferredMatch,
      availability_tier: availabilityTier,
      network_locality: networkLocality,
      node_priority: priorityScore,
    },
  };
}

function cloudMatchesRequirements(host: Host, requires: string[], gpuApi: string, minGpuMem: number, gpuModel?: string): boolean {
  const summary = hostSummary(host);
  const labelSet = new Set(summary.labels.map((item) => item.toLowerCase()));
  if (!requires.every((req) => labelSet.has(req))) return false;
  if (gpuApi !== 'any' && !labelSet.has(gpuApi) && !labelSet.has('gpu')) return false;
  if (minGpuMem > 0 && !labelSet.has('gpu') && !labelSet.has('cuda')) return false;
  if (gpuModel && !labelSet.has(gpuModel.toLowerCase())) return false;
  return true;
}

function fleetBaseArgs(opts: { includeInstance?: boolean } = {}): string[] {
  const args: string[] = [];
  const { pointer, routes, stateRoot } = fleetPaths();
  if (fs.existsSync(pointer)) args.push('--instance-pointer', pointer);
  if (opts.includeInstance !== false) {
    const instancePath = string(readObject(pointer).path);
    if (instancePath) args.push('--instance', expandHome(instancePath));
  }
  if (fs.existsSync(routes)) args.push('--routes', routes);
  if (stateRoot) args.push('--state-root', stateRoot);
  return args;
}

async function acquireFleetLease(host: Host, opts: {
  ownerTask: string;
  ownerRun: string;
  ttlSec: number;
  slotReq?: SlotSchedulingRequest;
  requires?: string[];
}): Promise<LeaseHandle> {
  const executable = fleetExecutable();
  if (!executable) throw new Error('宿主机未安装 opl-fleet，无法申请租约。');
  const slotReq = opts.slotReq;
  const policy = resolveHostSlotPolicy(host);
  const requires = opts.requires ?? [];
  const priority = slotReq?.priority ?? 300;
  const cliArgs = [
    ...fleetBaseArgs(),
    'lease', 'acquire', host.id,
    '--owner-task', opts.ownerTask,
    '--owner-thread', opts.ownerTask,
    '--owner-run', opts.ownerRun,
    '--workload-class', 'job',
    '--priority', String(priority),
    '--ttl-seconds', String(opts.ttlSec),
    '--allow-drifted',
    '--allow-interactive',
  ];
  const useSlotFlags =
    Boolean(slotReq) &&
    (slotReq!.slotsExplicit ||
      slotReq!.exclusiveTagsExplicit ||
      slotReq!.exclusiveNode !== undefined ||
      (policy.maxSlots !== null && policy.maxSlots > 1) ||
      policy.exclusiveTags.length > 0);
  if (useSlotFlags && slotReq) {
    if (slotReq.slotsExplicit || slotReq.slots > 1) {
      cliArgs.push('--slots', String(slotReq.slots));
    }
    const effExcl = effectiveExclusiveNodeForHost(host, slotReq);
    if (slotReq.exclusiveNode === true) {
      cliArgs.push('--exclusive-node');
    } else if (!effExcl) {
      cliArgs.push('--shared-node');
    }
    const effTags = effectiveExclusiveTagsForHost(host, slotReq, requires);
    if (effTags.length > 0) {
      cliArgs.push('--exclusive-tags', effTags.join(','));
    }
    if (requires.length > 0 && policy.exclusiveTags.length > 0) {
      cliArgs.push('--requires', requires.join(','));
    }
  }
  const env = { ...commandEnv(), PYTHONDONTWRITEBYTECODE: '1' };
  const result = await run(executable, cliArgs, 35_000, 65_536, undefined, env);
  if (result.timedOut) {
    throw new Error('获取 Fleet 租约超时，请检查主控与目标节点连通性。');
  }
  if (result.code === 0) {
    const payload = parseObject(result.stdout.toString());
    const lease = object(payload.lease);
    const leaseId = string(lease.lease_id);
    const nonce = string(lease.nonce);
    const ownerTask = string(lease.owner_task);
    const generation = typeof lease.generation === 'number' && Number.isSafeInteger(lease.generation)
      ? lease.generation : undefined;
    if (leaseId && nonce && ownerTask && generation !== undefined) {
      return { node_id: host.id, lease_id: leaseId, generation, nonce, owner_task: ownerTask };
    }
  }
  const detail = redactRouteText(host, (result.stderr.toString() + '\n' + result.stdout.toString()).trim());
  if (/exclusive tag conflict|exclusive_tag_conflict/i.test(detail)) {
    recordBridgeLeaseConflictNotification(host.id, '目标主机存在互斥标签租约冲突，已拦截并发占用。');
    throw new LeaseConflictError({
      conflictKind: 'exclusive_tag_conflict',
      waitReason: 'exclusive_tag_conflict',
      hostId: host.id,
      message: `目标主机 ${host.id} 存在活动租约互斥标签冲突，拒绝并发占用。`,
    });
  }
  if (/slot capacity exceeded|slot_capacity_exceeded/i.test(detail)) {
    recordBridgeLeaseConflictNotification(host.id, '目标主机并发槽位已满，已拦截并发占用。');
    throw new LeaseConflictError({
      conflictKind: 'slot_capacity_exceeded',
      waitReason: 'slot_capacity_exceeded',
      hostId: host.id,
      message: `目标主机 ${host.id} 并发槽位已满（存在活动租约），拒绝并发占用。`,
    });
  }
  if (/active lease|active_lease/i.test(detail)) {
    recordBridgeLeaseConflictNotification(host.id, '目标主机存在活动租约，已拦截并发占用。');
    throw new LeaseConflictError({
      conflictKind: 'active_lease',
      waitReason: 'active_lease',
      hostId: host.id,
      message: '目标主机存在活动租约，拒绝并发占用。',
    });
  }
  const busyAdmissionConflict = parseFleetLeaseBusyAdmissionConflict(detail, host.id);
  if (busyAdmissionConflict) {
    recordBridgeLeaseConflictNotification(
      host.id,
      busyAdmissionConflict.waitReason === 'host_interactive_busy'
        ? '目标主机当前存在交互占用，已暂缓并发投递。'
        : '目标主机当前负载繁忙，已暂缓并发投递。',
    );
    throw busyAdmissionConflict;
  }
  if (/lease admission rejected/i.test(detail)) {
    throw new Error('Fleet 租约准入未通过：' + detail);
  }
  throw new Error(detail ? '获取 Fleet 租约失败：' + detail : '获取 Fleet 租约失败。');
}

async function maybeAcquireLease(
  host: Host,
  args: Fields,
  defaultTtlSec: number,
  prefix: string,
  autoDefaultLease = false,
  slotReq?: SlotSchedulingRequest,
  requires?: string[],
): Promise<{ lease?: LeaseHandle; skippedReason?: string }> {
  if (args.acquire_lease !== undefined && typeof args.acquire_lease !== 'boolean') {
    throw new Error('acquire_lease 必须是布尔值。');
  }
  const ttl = integer(args.lease_ttl_sec, Math.max(60, Math.min(86_400, defaultTtlSec)), 60, 86_400, 'lease_ttl_sec');
  const explicit = args.acquire_lease === true;
  const autoDefault = args.acquire_lease === undefined && autoDefaultLease;
  if (!explicit && !autoDefault) return {};
  if (host.source === 'companion_config') return { skippedReason: 'non_fleet_host' };
  if (autoDefault && !fleetExecutable()) return { skippedReason: 'opl_fleet_unavailable' };
  const ownerTask = `${prefix}-${randomBytes(4).toString('hex')}`;
  try {
    const lease = await acquireFleetLease(host, {
      ownerTask,
      ownerRun: ownerTask,
      ttlSec: ttl,
      slotReq,
      requires,
    });
    return { lease };
  } catch (err) {
    const message = err instanceof Error ? err.message : '';
    if (
      err instanceof LeaseConflictError ||
      explicit ||
      /存在活动租约|Fleet 租约准入未通过/.test(message)
    ) {
      throw err;
    }
    return { skippedReason: 'auto_lease_skipped' };
  }
}

async function releaseFleetLease(lease: LeaseHandle): Promise<boolean> {
  const executable = fleetLeaseExecutable();
  if (!executable) return false;
  const cliArgs = [
    ...fleetBaseArgs(),
    'lease', 'release', lease.node_id,
    '--lease-id', lease.lease_id,
    '--generation', String(lease.generation),
    '--nonce', lease.nonce,
    '--owner-task', lease.owner_task,
  ];
  const env = { ...commandEnv(), PYTHONDONTWRITEBYTECODE: '1' };
  const result = await run(executable, cliArgs, 8_000, 16_384, undefined, env).catch(() => null);
  return result?.code === 0;
}

async function renewFleetLease(lease: LeaseHandle, ttlSec = 3600): Promise<LeaseHandle | null> {
  const executable = fleetLeaseExecutable();
  if (!executable) return null;
  const cliArgs = [
    ...fleetBaseArgs(),
    'lease', 'renew', lease.node_id,
    '--lease-id', lease.lease_id,
    '--generation', String(lease.generation),
    '--nonce', lease.nonce,
    '--owner-task', lease.owner_task,
    '--ttl-seconds', String(ttlSec),
  ];
  const env = { ...commandEnv(), PYTHONDONTWRITEBYTECODE: '1' };
  const result = await run(executable, cliArgs, 8_000, 16_384, undefined, env).catch(() => null);
  if (!result || result.code !== 0) return null;
  const payload = parseObject(result.stdout.toString());
  const next = parseLeaseHandle({ node_id: lease.node_id, ...object(payload.lease) });
  return next && next.lease_id === lease.lease_id ? next : null;
}

function parseLeaseHandle(raw: unknown): LeaseHandle | undefined {
  const obj = object(raw);
  const nodeId = string(obj.node_id);
  const leaseId = string(obj.lease_id);
  const nonce = string(obj.nonce);
  const ownerTask = string(obj.owner_task);
  const generation = typeof obj.generation === 'number' && Number.isSafeInteger(obj.generation)
    ? obj.generation : undefined;
  if (!nodeId || !leaseId || !nonce || !ownerTask || generation === undefined) return undefined;
  return { node_id: nodeId, lease_id: leaseId, generation, nonce, owner_task: ownerTask };
}

const finalizingTerminalJobs = new Map<string, Promise<Fields>>();
const finalizedTerminalJobKeys = new Set<string>();
const MAX_FINALIZED_JOB_CACHE = 2048;

function rememberFinalizedTerminalJob(key: string): void {
  finalizedTerminalJobKeys.add(key);
  while (finalizedTerminalJobKeys.size > MAX_FINALIZED_JOB_CACHE) {
    const oldest = finalizedTerminalJobKeys.values().next().value;
    if (!oldest) break;
    finalizedTerminalJobKeys.delete(oldest);
  }
}

export async function finalizeJobTerminalResponse(
  host: Host,
  id: string,
  rawResponse: Fields,
  stateRoot?: string,
  ackWorkerFn?: (host: Host, jobId: string) => Promise<unknown>,
): Promise<Fields> {
  const response: Fields = { ...rawResponse, host_id: host.id };
  const activeLease = parseLeaseHandle(response._active_lease);
  delete response._active_lease;
  const paneId = 'rc-job-' + id;
  const hostSecrets = hostPrivateSecrets(host);
  if (typeof response.output === 'string' && response.output && argsOffsetWasProvided(rawResponse)) {
    matrixBus.appendChunk(paneId, 'stdout', response.output, hostSecrets);
  }
  const hasTerminal = Object.hasOwn(response, '_terminal_event');
  const terminalEvent = object(response._terminal_event);
  delete response._terminal_event;
  if (!hasTerminal || response.status === 'running') {
    if (response.status === 'running' && activeLease) {
      response.lease_id = activeLease.lease_id;
      const renewed = await renewFleetLease(activeLease, 3600);
      response.lease_renewed = renewed !== null;
      if (renewed) {
        await workerJson(host, 'update_lease', {
          id,
          lease: renewed,
          previous_lease: activeLease,
        }).catch(() => null);
      }
    } else if (response.status !== 'running') {
      unregisterInflightRemoteJob(id, stateRoot);
      untrackMatrixBackgroundJob(id);
    }
    return response;
  }

  const dedupeKey = `${stateRoot ?? ''}::${host.id}::${id}`;
  const existingFlight = finalizingTerminalJobs.get(dedupeKey);
  if (existingFlight) {
    const settled = await existingFlight;
    if (settled.lease_released !== undefined) {
      response.lease_released = settled.lease_released;
    }
    if (settled.timeout_reason !== undefined && response.timeout_reason === undefined) {
      response.timeout_reason = settled.timeout_reason;
    }
    if (settled.timed_out !== undefined && response.timed_out === undefined) {
      response.timed_out = settled.timed_out;
    }
    return response;
  }

  if (finalizedTerminalJobKeys.has(dedupeKey)) {
    unregisterInflightRemoteJob(id, stateRoot);
    untrackMatrixBackgroundJob(id);
    const ackFn = ackWorkerFn ?? ((targetHost: Host, jobId: string) => workerJson(targetHost, 'ack_terminal', { id: jobId }, 8_000));
    await ackFn(host, id).catch(() => null);
    return response;
  }

  const runFinalization = (async (): Promise<Fields> => {
    const inflight = unregisterInflightRemoteJob(id, stateRoot);
    const finishedAt = string(terminalEvent.finished_at) ?? new Date().toISOString();
    const startedAt = string(terminalEvent.started_at) ?? inflight?.started_at ?? finishedAt;
    const summary = string(terminalEvent.summary) ?? inflight?.summary ?? `remote-job ${id}`;
    const cwd = string(terminalEvent.cwd) ?? inflight?.cwd;
    const exitCode = typeof response.exit_code === 'number' && Number.isInteger(response.exit_code)
      ? response.exit_code : null;
    const isTimedOut = response.status === 'timed_out' || response.timed_out === true;
    const terminalStatus: 'completed' | 'failed' | 'timed_out' =
      response.status === 'completed' ? 'completed' : isTimedOut ? 'timed_out' : 'failed';
    const timeoutReason: TimeoutReason | undefined = isTimedOut
      ? (((string(terminalEvent.timeout_reason) ?? string(response.timeout_reason)) as TimeoutReason | undefined) ??
        'exec_timeout')
      : undefined;
    if (timeoutReason && response.timeout_reason === undefined) {
      response.timeout_reason = timeoutReason;
    }
    if (isTimedOut && response.timed_out === undefined) {
      response.timed_out = true;
    }
    const failureExcerpt =
      terminalStatus === 'completed'
        ? null
        : extractFailureExcerpt(
            typeof response.stderr === 'string' ? response.stderr : '',
            typeof response.output === 'string' ? response.output : '',
            hostSecrets,
          );
    const lease = parseLeaseHandle(terminalEvent.lease);
    const rawMetrics = object(terminalEvent.metrics);
    const jobMetrics: WorkerResourceMetrics = {
      ...(typeof rawMetrics.exec_ms === 'number' ? { exec_ms: rawMetrics.exec_ms } : {}),
      ...(typeof rawMetrics.peak_rss_mb === 'number' ? { peak_rss_mb: rawMetrics.peak_rss_mb } : {}),
      ...(typeof rawMetrics.cpu_user_ms === 'number' ? { cpu_user_ms: rawMetrics.cpu_user_ms } : {}),
      ...(typeof rawMetrics.cpu_sys_ms === 'number' ? { cpu_sys_ms: rawMetrics.cpu_sys_ms } : {}),
      ...(typeof rawMetrics.load_1m === 'number' ? { load_1m: rawMetrics.load_1m } : {}),
      ...(typeof rawMetrics.worker_timed_out === 'boolean' ? { worker_timed_out: rawMetrics.worker_timed_out } : {}),
      ...(timeoutReason ? { timeout_reason: timeoutReason } : {}),
    };
    untrackMatrixBackgroundJob(id);
    matrixBus.completePane({
      paneId,
      status: terminalStatus,
      exitCode,
      finishedAt,
      peakRssMb: jobMetrics.peak_rss_mb ?? null,
    });
    await recordFleetRunHistory(host, {
      runId: 'rc-job-' + id,
      status: terminalStatus,
      summary,
      cwd,
      exitCode,
      timedOut: isTimedOut,
      timeoutReason,
      failureExcerpt,
      stateRoot,
      startedAt,
      finishedAt,
      dispatchId: lease?.lease_id,
      taskCategory: classifyTaskCategory(summary, { cwd }),
      originNode: inflight?.origin_node,
      originCarrier: inflight?.origin_carrier,
      originContext: inflight?.origin_context,
      routeChannel: inflight?.route_channel ?? null,
      woken: inflight?.woken === true,
      metrics: jobMetrics,
      isBackgroundOrRepoJob: true,
    });
    if (lease) {
      response.lease_released = await releaseFleetLease(lease);
    }
    rememberFinalizedTerminalJob(dedupeKey);
    const ackFn = ackWorkerFn ?? ((targetHost: Host, jobId: string) => workerJson(targetHost, 'ack_terminal', { id: jobId }, 8_000));
    await ackFn(host, id).catch(() => null);
    scheduleImmediatePendingQueueDrain(stateRoot);
    return response;
  })();

  finalizingTerminalJobs.set(dedupeKey, runFinalization);
  try {
    return await runFinalization;
  } finally {
    finalizingTerminalJobs.delete(dedupeKey);
  }
}


const ALLOWED_QUEUE_LIST_STATES: ReadonlySet<string> = new Set([
  'active',
  'queued',
  'claiming',
  'dispatched',
  'cancelled',
  'expired',
  'failed',
  'all',
]);

async function executeRemoteQueueTool(
  args: Fields,
  _hosts: Map<string, Host>,
  stateRoot?: string,
): Promise<Fields> {
  const action = requiredString(args.action, 'action');
  if (action === 'list') {
    const rawState = optionalString(args.state, 'state') ?? 'active';
    if (!ALLOWED_QUEUE_LIST_STATES.has(rawState)) {
      throw new Error(
        'state 必须是 active、queued、claiming、dispatched、cancelled、expired、failed 或 all。',
      );
    }
    const host = optionalString(args.host, 'host');
    const limit = integer(args.limit, 50, 1, 200, 'limit');
    const listed = listPendingJobs({
      stateRoot,
      state: rawState as PendingQueueState | 'active' | 'all',
      host,
      limit,
    });
    return { action: 'list', ...listed };
  }
  if (action === 'status') {
    const queueId = requiredString(args.queue_id, 'queue_id');
    const item = getPendingJob(queueId, stateRoot);
    if (!item) {
      throw new Error(`未找到排队任务: ${queueId}`);
    }
    let remoteJobInflight: boolean | undefined;
    if (item.dispatched_job_id) {
      remoteJobInflight = readInflightRemoteJobs(stateRoot).some(
        (j) => j.job_id === item.dispatched_job_id,
      );
    }
    return {
      action: 'status',
      item,
      ...(remoteJobInflight !== undefined ? { remote_job_inflight: remoteJobInflight } : {}),
    };
  }
  if (action === 'cancel') {
    const queueId = requiredString(args.queue_id, 'queue_id');
    const cancelled = cancelPendingJob(queueId, stateRoot);
    refreshBridgeQueueCount(stateRoot);
    return { action: 'cancel', ...cancelled };
  }
  if (action === 'drain') {
    const maxDispatches = integer(args.max_dispatches, 16, 1, 64, 'max_dispatches');
    const drained = await drainPendingRemoteQueueOnce(stateRoot, maxDispatches);
    const counts = listPendingJobs({ stateRoot, state: 'active', limit: 1 }).counts;
    return { action: 'drain', ...drained, counts };
  }
  throw new Error('action 必须是 list、status、cancel 或 drain。');
}

async function hasAnyStaticCapableOnlineHost(
  hosts: Map<string, Host>,
  args: Fields,
  slotReq: SlotSchedulingRequest,
): Promise<boolean> {
  const requires = args.requires === undefined ? [] : stringList(args.requires, 'requires');
  const gpuApi = optionalString(args.gpu_api, 'gpu_api') ?? 'any';
  const minGpuMem = integer(args.min_gpu_memory_gb, 0, 0, 1024, 'min_gpu_memory_gb');
  const gpuModel = optionalString(args.gpu_model, 'gpu_model');
  const includeOnDemand = args.include_on_demand !== false;
  const includeCloud = args.include_cloud !== false;
  const allowWake = args.allow_wake === true;

  for (const host of hosts.values()) {
    if (!includeCloud && host.source === 'companion_config') continue;
    if (!includeOnDemand && host.metadata.availability_policy === 'on_demand') continue;
    if (!cloudMatchesRequirements(host, requires, gpuApi, minGpuMem, gpuModel)) continue;
    try {
      assertStaticHostSlotCapacity(host, slotReq);
    } catch {
      continue;
    }
    if (host.isLocal) return true;
    if ((await probeSsh(host, 2500)).online) return true;
    if (allowWake && ['wol', 'gcp_instance'].includes(host.powerKind)) return true;
  }
  return false;
}

async function* resolveCandidateHostsForWorkload(
  hosts: Map<string, Host>,
  args: Fields,
  slotReq: SlotSchedulingRequest,
): AsyncGenerator<{ host: Host; selection?: HostSelectionInfo }> {
  const id = string(args.host);
  if (id !== 'auto') {
    yield await resolveTargetHost(hosts, args, true, slotReq);
    return;
  }
  if (args.allow_wake !== undefined && typeof args.allow_wake !== 'boolean') {
    throw new Error('allow_wake 必须是布尔值。');
  }
  const allowWake = args.allow_wake === true;
  const hasExplicitWakeWait = args.wake_wait_sec !== undefined;
  const requestedWakeWait = hasExplicitWakeWait
    ? integer(args.wake_wait_sec, 90, 0, 600, 'wake_wait_sec')
    : undefined;
  const ranked = await selectRemoteHost(hosts, {
    ...args,
    include_wakeable: allowWake || args.include_wakeable === true,
  });
  if (!ranked.candidates.length) {
    if (await hasAnyStaticCapableOnlineHost(hosts, args, slotReq)) {
      throw new LeaseConflictError({
        conflictKind: 'all_candidates_busy',
        waitReason: 'all_candidates_busy',
        message: '所有符合筛选条件的在线算力节点当前存在活动租约或并发槽位已满，拒绝并发占用。',
      });
    }
    throw new Error('没有符合筛选条件的可选远端主机。');
  }
  const onlineHostIds = new Set<string>();
  for (const candidate of ranked.candidates) {
    const host = hosts.get(candidate.host_id);
    if (!host) continue;
    const probe = await probeSsh(host, 4000);
    if (probe.online) {
      onlineHostIds.add(host.id);
      yield {
        host,
        selection: {
          selected_by: ranked.source,
          score: candidate.score,
          selection_status: string(candidate.selection_status) ?? 'online',
          woken: false,
          ...(ranked.auto_prefer_applied
            ? { auto_prefer_applied: true, effective_prefer: ranked.effective_prefer }
            : {}),
        },
      };
    }
  }
  if (!allowWake) {
    if (onlineHostIds.size > 0) {
      return;
    }
    throw new Error('所有候选远端主机当前离线（如需自动唤醒可传 allow_wake: true）。');
  }
  let yieldedWoken = false;
  for (const candidate of ranked.candidates) {
    const host = hosts.get(candidate.host_id);
    if (!host || onlineHostIds.has(host.id) || !['wol', 'gcp_instance'].includes(host.powerKind)) continue;
    const effectiveWait = requestedWakeWait ?? host.wakeTimeoutSec;
    let stopCascadeError: string | null = null;
    try {
      const wakeStartMs = Date.now();
      const woken = await hostPower(
        host,
        {
          action: 'wake',
          wait_sec: effectiveWait,
          ...(onlineHostIds.size > 0 ? { scale_out_busy_hosts: [...onlineHostIds] } : {}),
          ...(args.force !== undefined ? { force: args.force } : {}),
        },
        hosts,
      );
      const wokenOnline =
        ('online' in woken && woken.online === true) ||
        (effectiveWait === 0 && (await probeSsh(host, 4000)).online);
      if (wokenOnline) {
        yieldedWoken = true;
        yield {
          host,
          selection: {
            selected_by: ranked.source,
            score: candidate.score,
            selection_status: string(candidate.selection_status) ?? 'wakeable',
            woken: true,
            wake_ms: Math.max(0, Date.now() - wakeStartMs),
            ...(ranked.auto_prefer_applied
              ? { auto_prefer_applied: true, effective_prefer: ranked.effective_prefer }
              : {}),
          },
        };
        continue;
      }
      if (woken.skipped_reason) {
        stopCascadeError =
          string(woken.message) || `已阻止自动唤醒备用机 ${host.id}（${String(woken.skipped_reason)}）。`;
      } else if (woken.still_booting_possible === true) {
        stopCascadeError =
          string(woken.hint) ||
          `主机 ${host.id} 已发送 WoL 魔术包，可能仍在冷启动窗口内，请用 remote_host_power(action="status") 复查后再决定是否切换备用机。`;
      } else if ((await probeSsh(host, 3000)).online) {
        yieldedWoken = true;
        yield {
          host,
          selection: {
            selected_by: ranked.source,
            score: candidate.score,
            selection_status: string(candidate.selection_status) ?? 'wakeable',
            woken: true,
            wake_ms: Math.max(0, Date.now() - wakeStartMs),
            ...(ranked.auto_prefer_applied
              ? { auto_prefer_applied: true, effective_prefer: ranked.effective_prefer }
              : {}),
          },
        };
        continue;
      }
    } catch {
      // Try next wakeable candidate.
    }
    if (stopCascadeError) {
      throw new Error(stopCascadeError);
    }
  }
  if (onlineHostIds.size > 0 || yieldedWoken) {
    return;
  }
  throw new Error('自动选机未能唤醒在线的远端主机。');
}

async function startSingleRemoteJobOnHost(opts: {
  host: Host;
  selection?: HostSelectionInfo;
  args: Fields;
  slotReq: SlotSchedulingRequest;
  argv: string[];
  cwd?: string;
  requires: string[];
  explicitPrefer: string[];
  jobTimeoutSec?: number;
  jobIdleTimeoutSec?: number;
  stateRoot?: string;
}): Promise<Fields> {
  const { host, selection, args, slotReq, argv, cwd, requires, explicitPrefer, jobTimeoutSec, jobIdleTimeoutSec, stateRoot } = opts;
  const gatedCapacity = shouldGateHostCapacity(host, slotReq, args, true);
  if (gatedCapacity) {
    assertStaticHostSlotCapacity(host, slotReq);
  }
  const localReservation = gatedCapacity
    ? await reserveLocalHostCapacity(host, slotReq, requires, stateRoot)
    : null;
  try {
    const id = Date.now() + '-' + randomBytes(8).toString('hex');
    const startedAt = new Date().toISOString();
    const summary = redactRouteText(host, summarizeCommand(args));
    const prefer = explicitPrefer.length ? explicitPrefer : (selection?.effective_prefer ?? []);
    const autoPreferApplied = explicitPrefer.length === 0 && Boolean(selection?.auto_prefer_applied);
    const taskCategory = classifyTaskCategory(summary, { argv, cwd, prefer, requires });
    const defaultLeaseTtl = jobTimeoutSec ? Math.min(86_400, Math.max(3600, jobTimeoutSec + 300)) : 3600;
    const policy = resolveHostSlotPolicy(host);
    const autoDefaultLease =
      Boolean(selection) ||
      policy.maxSlots !== null ||
      policy.exclusiveTags.length > 0 ||
      slotReq.slotsExplicit ||
      slotReq.exclusiveTagsExplicit ||
      slotReq.exclusiveNode !== undefined ||
      slotReq.queueIfBusy;
    const leaseSetup = await maybeAcquireLease(
      host,
      args,
      defaultLeaseTtl,
      'rc-job-' + id,
      autoDefaultLease,
      slotReq,
      requires,
    );
    let response: Fields;
    let channel: 'local' | 'lan' | 'tailscale_or_ssh' | null = host.isLocal ? 'local' : null;
    try {
      const started = await workerJsonWithChannel(host, 'start', {
        id,
        argv,
        cwd,
        started_at: startedAt,
        summary,
        ...(leaseSetup.lease ? { lease: leaseSetup.lease } : {}),
        ...(jobTimeoutSec !== undefined ? { timeout: jobTimeoutSec } : {}),
        ...(jobIdleTimeoutSec !== undefined ? { idle_timeout: jobIdleTimeoutSec } : {}),
      });
      response = started.value;
      channel = started.channel;
    } catch (err) {
      if (leaseSetup.lease) await releaseFleetLease(leaseSetup.lease);
      throw err;
    }
    const recordCapacity = gatedCapacity || Boolean(leaseSetup.lease);
    const effExclNode = effectiveExclusiveNodeForHost(host, slotReq);
    const effTags = effectiveExclusiveTagsForHost(host, slotReq, requires);
    const hostSecrets = hostPrivateSecrets(host);
    const prov = resolveOriginProvenance(args);
    matrixBus.startPane(
      {
        paneId: 'rc-job-' + id,
        executedOn: host.id,
        routeChannel: host.isLocal ? 'local' : 'job',
        originCarrier: prov.originCarrier,
        originContext: prov.originContext || (cwd ? path.basename(cwd) : null),
        taskCategory,
        commandSummary: summary,
        startedAt,
        woken: selection?.woken === true,
      },
      hostSecrets,
    );
    trackMatrixBackgroundJob(id, host.id);
    registerInflightRemoteJob(
      {
        job_id: id,
        run_id: 'rc-job-' + id,
        kind: 'job',
        host_id: host.id,
        started_at: startedAt,
        summary,
        cwd,
        origin_node: prov.originNode,
        origin_carrier: prov.originCarrier,
        origin_context: prov.originContext ?? undefined,
        route_channel: channel,
        woken: selection?.woken === true,
        ...(recordCapacity
          ? {
              slots: slotReq.slots,
              exclusive_node: effExclNode,
              exclusive_tags: effTags,
            }
          : {}),
        ...(leaseSetup.lease ? { lease_id: leaseSetup.lease.lease_id } : {}),
      },
      stateRoot,
    );
    releaseLocalHostReservation(localReservation);
    await recordFleetRunHistory(host, {
      runId: 'rc-job-' + id,
      status: 'started',
      summary,
      cwd,
      exitCode: null,
      timedOut: false,
      stateRoot,
      startedAt,
      finishedAt: startedAt,
      dispatchId: leaseSetup.lease?.lease_id,
      score: selection?.score,
      requires,
      prefer,
      autoPreferApplied,
      taskCategory,
      originNode: prov.originNode,
      originCarrier: prov.originCarrier,
      originContext: prov.originContext ?? undefined,
      routeChannel: channel,
      woken: selection?.woken === true,
      wakeMs: selection?.wake_ms,
      isBackgroundOrRepoJob: true,
    });
    return {
      ...response,
      host_id: host.id,
      ...(slotReq.slotsExplicit || policy.maxSlots !== null ? { slots: slotReq.slots } : {}),
      ...(effTags.length > 0 && (slotReq.exclusiveTagsExplicit || policy.exclusiveTags.length > 0)
        ? { exclusive_tags: effTags }
        : {}),
      ...(jobTimeoutSec !== undefined ? { timeout_sec: jobTimeoutSec } : {}),
      ...(jobIdleTimeoutSec !== undefined ? { idle_timeout_sec: jobIdleTimeoutSec } : {}),
      ...(selection ? { selection } : {}),
      ...(leaseSetup.lease ? { lease_id: leaseSetup.lease.lease_id } : {}),
      ...(leaseSetup.skippedReason ? { lease_skipped_reason: leaseSetup.skippedReason } : {}),
      _internal_host: host,
      _internal_lease_handle: leaseSetup.lease,
    };
  } finally {
    releaseLocalHostReservation(localReservation);
  }
}

function buildQueuedJobResponse(enq: ReturnType<typeof enqueuePendingJob>, waitReason: string, extra: Fields = {}): Fields {
  return {
    ...extra,
    status: enq.entry.state,
    queued: enq.entry.state === 'queued' || enq.entry.state === 'claiming',
    deduplicated: enq.deduplicated,
    queue_id: enq.entry.queue_id,
    position: enq.position,
    target_host: enq.entry.target_host,
    slots: enq.entry.slots,
    exclusive_node: enq.entry.exclusive_node,
    exclusive_tags: enq.entry.exclusive_tags,
    priority: enq.entry.priority,
    wait_reason: enq.entry.wait_reason ?? waitReason,
    expires_at: enq.entry.expires_at,
    ...(enq.entry.dispatched_job_id
      ? { job_id: enq.entry.dispatched_job_id, host_id: enq.entry.dispatched_host_id }
      : {}),
    hint: `目标算力槽位当前繁忙（${enq.entry.wait_reason ?? waitReason}），已进入守护进程持久化队列 ${enq.entry.queue_id}，槽位释放后将自动后台投递；可用 remote_queue(action="status", queue_id="${enq.entry.queue_id}") 查询进度。`,
  };
}

async function dispatchRemoteJobStartWithQueue(
  hosts: Map<string, Host>,
  args: Fields,
  blacklist: unknown,
  stateRoot?: string,
  skipEnqueue = false,
): Promise<Fields> {
  const slotReq = parseSlotAndQueueArgs(args, true);
  const argv = commandArguments(args, blacklist, false);
  const cwd = optionalString(args.cwd, 'cwd');
  const requires = args.requires === undefined ? [] : stringList(args.requires, 'requires');
  const explicitPrefer = args.prefer === undefined ? [] : stringList(args.prefer, 'prefer');
  const jobTimeoutSec =
    args.timeout_sec === undefined
      ? undefined
      : integer(args.timeout_sec, 3600, 1, 86_400, 'timeout_sec');
  const jobIdleTimeoutSec =
    args.idle_timeout_sec === undefined
      ? undefined
      : integer(args.idle_timeout_sec, 600, 5, 86_400, 'idle_timeout_sec');

  const requestedHostId = string(args.host);
  if (requestedHostId !== 'auto') {
    const explicitHost =
      requestedHostId && HOST_ID.test(requestedHostId) && !isIP(requestedHostId)
        ? hosts.get(requestedHostId) ??
          (requestedHostId === 'local'
            ? [...hosts.values()].find((entry) => entry.isLocal)
            : undefined)
        : undefined;
    if (!explicitHost) throw new Error('host 必须是已批准且启用的 host_id。');
    if (shouldGateHostCapacity(explicitHost, slotReq, args, true)) {
      assertStaticHostSlotCapacity(explicitHost, slotReq);
    }
  }

  let lastConflict: LeaseConflictError | null = null;
  try {
    for await (const { host, selection } of resolveCandidateHostsForWorkload(hosts, args, slotReq)) {
      try {
        return await startSingleRemoteJobOnHost({
          host,
          selection,
          args,
          slotReq,
          argv,
          cwd,
          requires,
          explicitPrefer,
          jobTimeoutSec,
          jobIdleTimeoutSec,
          stateRoot,
        });
      } catch (err) {
        if (err instanceof LeaseConflictError) {
          lastConflict = err;
          continue;
        }
        throw err;
      }
    }
  } catch (err) {
    if (err instanceof LeaseConflictError) {
      lastConflict = err;
    } else {
      throw err;
    }
  }

  if (lastConflict) {
    if (slotReq.queueIfBusy && !skipEnqueue) {
      const prov = resolveOriginProvenance(args);
      const payload: Fields = { ...args };
      delete payload.idempotency_key;
      const enq = enqueuePendingJob(
        {
          kind: 'remote_job_start',
          targetHost: requestedHostId || 'auto',
          priority: slotReq.priority,
          slots: slotReq.slots,
          exclusiveNode: slotReq.exclusiveNode ?? false,
          exclusiveTags: slotReq.exclusiveTags,
          requires,
          prefer: explicitPrefer,
          payload,
          waitReason: lastConflict.waitReason,
          summary: summarizeCommand(args) || 'remote_job_start',
          idempotencyKey: slotReq.idempotencyKey,
          queueTtlSec: slotReq.queueTtlSec,
          originCarrier: prov.originCarrier,
          originContext: prov.originContext,
        },
        stateRoot,
      );
      refreshBridgeQueueCount(stateRoot);
      return buildQueuedJobResponse(enq, lastConflict.waitReason);
    }
    throw lastConflict;
  }
  throw new Error('没有符合筛选条件的可选远端主机。');
}

async function dispatchRemoteRepoRunWithQueue(
  hosts: Map<string, Host>,
  args: Fields,
  blacklist: unknown,
  stateRoot?: string,
  skipEnqueue = false,
): Promise<Fields> {
  const mode = optionalString(args.mode, 'mode') ?? 'sync';
  if (mode !== 'sync' && mode !== 'job') {
    throw new Error('mode 必须是 sync 或 job。');
  }
  const slotReq = parseSlotAndQueueArgs(args, mode === 'job');
  const repoName = requiredString(args.repo_name, 'repo_name');
  if (
    !/^[A-Za-z0-9][A-Za-z0-9._\/-]{0,120}$/.test(repoName) ||
    repoName.includes('..') ||
    repoName.includes('//') ||
    repoName.endsWith('/')
  ) {
    throw new Error('repo_name 格式无效。');
  }
  const gitRef = optionalString(args.git_ref, 'git_ref');
  if (
    gitRef !== undefined &&
    (!/^(?!-)[A-Za-z0-9._\/@^~-]{1,120}$/.test(gitRef) || gitRef.includes('..') || /\s/.test(gitRef))
  ) {
    throw new Error('git_ref 格式无效。');
  }
  const remoteUrl = optionalString(args.remote_url, 'remote_url');
  if (
    remoteUrl !== undefined &&
    !/^(?:https:\/\/|ssh:\/\/|git@[A-Za-z0-9._-]+:)[^\s\0]+$/.test(remoteUrl)
  ) {
    throw new Error('remote_url 格式无效。');
  }
  if (args.keep_worktree !== undefined && typeof args.keep_worktree !== 'boolean') {
    throw new Error('keep_worktree 必须是布尔值。');
  }
  optionalString(args.cwd, 'cwd');
  commandArguments(args, blacklist, true);
  if (mode === 'sync') {
    integer(args.timeout_sec, 120, 1, 600, 'timeout_sec');
  } else if (args.timeout_sec !== undefined) {
    integer(args.timeout_sec, 3600, 1, 86_400, 'timeout_sec');
  }
  if (args.idle_timeout_sec !== undefined) {
    if (mode === 'job') integer(args.idle_timeout_sec, 600, 5, 86_400, 'idle_timeout_sec');
    else integer(args.idle_timeout_sec, 60, 1, 600, 'idle_timeout_sec');
  }
  integer(args.max_output_bytes, 32768, 1, MAX_OUTPUT, 'max_output_bytes');
  const requires = args.requires === undefined ? [] : stringList(args.requires, 'requires');
  const explicitPrefer = args.prefer === undefined ? [] : stringList(args.prefer, 'prefer');

  const requestedHostId = string(args.host);
  if (requestedHostId !== 'auto') {
    const explicitHost =
      requestedHostId && HOST_ID.test(requestedHostId) && !isIP(requestedHostId)
        ? hosts.get(requestedHostId) ??
          (requestedHostId === 'local'
            ? [...hosts.values()].find((entry) => entry.isLocal)
            : undefined)
        : undefined;
    if (!explicitHost) throw new Error('host 必须是已批准且启用的 host_id。');
    if (shouldGateHostCapacity(explicitHost, slotReq, args, mode === 'job')) {
      assertStaticHostSlotCapacity(explicitHost, slotReq);
    }
  }

  let lastConflict: LeaseConflictError | null = null;
  try {
    for await (const { host, selection } of resolveCandidateHostsForWorkload(hosts, args, slotReq)) {
      try {
        return await executeRepoRun(host, args, blacklist, selection, slotReq, stateRoot);
      } catch (err) {
        if (err instanceof LeaseConflictError) {
          lastConflict = err;
          continue;
        }
        throw err;
      }
    }
  } catch (err) {
    if (err instanceof LeaseConflictError) {
      lastConflict = err;
    } else {
      throw err;
    }
  }

  if (lastConflict) {
    if (mode === 'job' && slotReq.queueIfBusy && !skipEnqueue) {
      const prov = resolveOriginProvenance(args, path.basename(repoName));
      const payload: Fields = { ...args, mode: 'job' };
      delete payload.idempotency_key;
      const enq = enqueuePendingJob(
        {
          kind: 'remote_repo_job',
          targetHost: requestedHostId || 'auto',
          priority: slotReq.priority,
          slots: slotReq.slots,
          exclusiveNode: slotReq.exclusiveNode ?? false,
          exclusiveTags: slotReq.exclusiveTags,
          requires,
          prefer: explicitPrefer,
          payload,
          waitReason: lastConflict.waitReason,
          summary: `${repoName}: ${summarizeCommand(args)}`.slice(0, 160),
          idempotencyKey: slotReq.idempotencyKey,
          queueTtlSec: slotReq.queueTtlSec,
          originCarrier: prov.originCarrier,
          originContext: prov.originContext,
        },
        stateRoot,
      );
      refreshBridgeQueueCount(stateRoot);
      return buildQueuedJobResponse(enq, lastConflict.waitReason, {
        repo_name: repoName,
        mode: 'job',
      });
    }
    throw lastConflict;
  }
  throw new Error('没有符合筛选条件的可选远端主机。');
}

async function resolveTargetHost(
  hosts: Map<string, Host>,
  args: Fields,
  allowAuto: boolean,
  slotReq?: SlotSchedulingRequest,
): Promise<{ host: Host; selection?: HostSelectionInfo }> {
  const id = string(args.host);
  if (args.allow_wake !== undefined && typeof args.allow_wake !== 'boolean') {
    throw new Error('allow_wake 必须是布尔值。');
  }
  const allowWake = args.allow_wake === true;
  const hasExplicitWakeWait = args.wake_wait_sec !== undefined;
  const requestedWakeWait = hasExplicitWakeWait ? integer(args.wake_wait_sec, 90, 0, 600, 'wake_wait_sec') : undefined;

  if (allowAuto && id === 'auto') {
    const ranked = await selectRemoteHost(hosts, {
      ...args,
      include_wakeable: allowWake || args.include_wakeable === true,
    });
    if (!ranked.candidates.length) {
      if (slotReq && (await hasAnyStaticCapableOnlineHost(hosts, args, slotReq))) {
        throw new LeaseConflictError({
          conflictKind: 'all_candidates_busy',
          waitReason: 'all_candidates_busy',
          message: '目标主机存在活动租约或并发槽位已满，拒绝并发占用。',
        });
      }
      throw new Error('没有符合筛选条件的可选远端主机。');
    }
    const requires = args.requires === undefined ? [] : stringList(args.requires, 'requires');
    const onlineHostIds = new Set<string>();
    let firstBusyOnline: { host: Host; selection: HostSelectionInfo } | null = null;
    for (const candidate of ranked.candidates) {
      const host = hosts.get(candidate.host_id);
      if (!host) continue;
      const probe = await probeSsh(host, 4000);
      if (probe.online) {
        onlineHostIds.add(host.id);
        const selection: HostSelectionInfo = {
          selected_by: ranked.source,
          score: candidate.score,
          selection_status: string(candidate.selection_status) ?? 'online',
          woken: false,
          ...(ranked.auto_prefer_applied ? { auto_prefer_applied: true, effective_prefer: ranked.effective_prefer } : {}),
        };
        if (
          slotReq &&
          shouldGateHostCapacity(host, slotReq, args, false) &&
          !canHostAdmitLocally(host, slotReq, requires)
        ) {
          if (!firstBusyOnline) firstBusyOnline = { host, selection };
          continue;
        }
        return { host, selection };
      }
    }
    if (allowWake) {
      for (const candidate of ranked.candidates) {
        const host = hosts.get(candidate.host_id);
        if (!host || onlineHostIds.has(host.id) || !['wol', 'gcp_instance'].includes(host.powerKind)) continue;
        const effectiveWait = requestedWakeWait ?? host.wakeTimeoutSec;
        let stopCascadeError: string | null = null;
        try {
          const wakeStartMs = Date.now();
          const woken = await hostPower(
            host,
            {
              action: 'wake',
              wait_sec: effectiveWait,
              ...(onlineHostIds.size > 0 ? { scale_out_busy_hosts: [...onlineHostIds] } : {}),
              ...(args.force !== undefined ? { force: args.force } : {}),
            },
            hosts,
          );
          const wokenOnline = ('online' in woken && woken.online === true)
            || (effectiveWait === 0 && (await probeSsh(host, 4000)).online);
          if (wokenOnline) {
            return {
              host,
              selection: {
                selected_by: ranked.source,
                score: candidate.score,
                selection_status: string(candidate.selection_status) ?? 'wakeable',
                woken: true,
                wake_ms: Math.max(0, Date.now() - wakeStartMs),
                ...(ranked.auto_prefer_applied ? { auto_prefer_applied: true, effective_prefer: ranked.effective_prefer } : {}),
              },
            };
          }
          if (woken.skipped_reason) {
            stopCascadeError = string(woken.message) || `已阻止自动唤醒备用机 ${host.id}（${String(woken.skipped_reason)}）。`;
          } else if (woken.still_booting_possible === true) {
            stopCascadeError = string(woken.hint)
              || `主机 ${host.id} 已发送 WoL 魔术包，可能仍在冷启动窗口内，请用 remote_host_power(action="status") 复查后再决定是否切换备用机。`;
          } else if ((await probeSsh(host, 3000)).online) {
            return {
              host,
              selection: {
                selected_by: ranked.source,
                score: candidate.score,
                selection_status: string(candidate.selection_status) ?? 'wakeable',
                woken: true,
                wake_ms: Math.max(0, Date.now() - wakeStartMs),
                ...(ranked.auto_prefer_applied ? { auto_prefer_applied: true, effective_prefer: ranked.effective_prefer } : {}),
              },
            };
          }
        } catch {
          // Try next wakeable candidate.
        }
        if (stopCascadeError) {
          throw new Error(stopCascadeError);
        }
      }
      if (firstBusyOnline) {
        return firstBusyOnline;
      }
      throw new Error('自动选机未能唤醒在线的远端主机。');
    }
    if (firstBusyOnline) {
      return firstBusyOnline;
    }
    throw new Error('所有候选远端主机当前离线（如需自动唤醒可传 allow_wake: true）。');
  }
  const host =
    id && HOST_ID.test(id) && !isIP(id)
      ? hosts.get(id) ?? (id === 'local' ? [...hosts.values()].find((entry) => entry.isLocal) : undefined)
      : undefined;
  if (!host) throw new Error('host 必须是已批准且启用的 host_id。');
  if (allowAuto && allowWake) {
    const probe = await probeSsh(host, 4000);
    if (probe.online) return { host };
    if (!['wol', 'gcp_instance'].includes(host.powerKind)) {
      throw new Error(`目标主机 ${host.id} 当前离线且未配置自动唤醒。`);
    }
    const effectiveWait = requestedWakeWait ?? host.wakeTimeoutSec;
    const wakeStartMs = Date.now();
    const woken = await hostPower(
      host,
      { action: 'wake', wait_sec: effectiveWait, ...(args.force !== undefined ? { force: args.force } : {}) },
      hosts,
    );
    const wokenOnline = ('online' in woken && woken.online === true)
      || (effectiveWait === 0 && (await probeSsh(host, 4000)).online);
    if (wokenOnline) {
      return {
        host,
        selection: {
          selected_by: 'explicit_host',
          score: 0,
          selection_status: 'wakeable',
          woken: true,
          wake_ms: Math.max(0, Date.now() - wakeStartMs),
        },
      };
    }
    if (woken.skipped_reason) {
      throw new Error(string(woken.message) || `已阻止唤醒 ${host.id}（${String(woken.skipped_reason)}）。`);
    }
    throw new Error(
      string(woken.hint)
      || `主机 ${host.id} 已发送唤醒指令但暂未就绪；请先用 remote_host_power(action="status") 复查，切勿顺手唤醒备用机。`,
    );
  }
  return { host };
}

async function executeRepoRun(
  host: Host,
  args: Fields,
  blacklist: unknown,
  selection?: HostSelectionInfo,
  providedSlotReq?: SlotSchedulingRequest,
  stateRoot?: string,
): Promise<Fields> {
  const repoName = requiredString(args.repo_name, 'repo_name');
  if (!/^[A-Za-z0-9][A-Za-z0-9._\/-]{0,120}$/.test(repoName) || repoName.includes('..') || repoName.includes('//') || repoName.endsWith('/')) {
    throw new Error('repo_name 格式无效。');
  }
  const gitRef = optionalString(args.git_ref, 'git_ref');
  if (gitRef !== undefined && (!/^(?!-)[A-Za-z0-9._\/@^~-]{1,120}$/.test(gitRef) || gitRef.includes('..') || /\s/.test(gitRef))) {
    throw new Error('git_ref 格式无效。');
  }
  const remoteUrl = optionalString(args.remote_url, 'remote_url');
  if (remoteUrl !== undefined && !/^(?:https:\/\/|ssh:\/\/|git@[A-Za-z0-9._-]+:)[^\s\0]+$/.test(remoteUrl)) {
    throw new Error('remote_url 格式无效。');
  }
  const mode = optionalString(args.mode, 'mode') ?? 'sync';
  if (mode !== 'sync' && mode !== 'job') {
    throw new Error('mode 必须是 sync 或 job。');
  }
  const slotReq = providedSlotReq ?? parseSlotAndQueueArgs(args, mode === 'job');
  if (args.keep_worktree !== undefined && typeof args.keep_worktree !== 'boolean') {
    throw new Error('keep_worktree 必须是布尔值。');
  }
  const keepWorktree = args.keep_worktree === true;
  const workspaceRoot = optionalString(args.cwd, 'cwd');
  const argv = commandArguments(args, blacklist, true);
  const timeout = mode === 'sync' ? integer(args.timeout_sec, 120, 1, 600, 'timeout_sec') : 120;
  const jobTimeoutSec =
    mode === 'job' && args.timeout_sec !== undefined
      ? integer(args.timeout_sec, 3600, 1, 86_400, 'timeout_sec')
      : undefined;
  const idleTimeout =
    args.idle_timeout_sec === undefined
      ? undefined
      : mode === 'job'
        ? integer(args.idle_timeout_sec, 600, 5, 86_400, 'idle_timeout_sec')
        : integer(args.idle_timeout_sec, 60, 1, 600, 'idle_timeout_sec');
  const limit = integer(args.max_output_bytes, 32768, 1, MAX_OUTPUT, 'max_output_bytes');
  const summary = redactRouteText(host, `${repoName}: ${summarizeCommand(args)}`);
  const startedAt = new Date().toISOString();
  const jobId = Date.now() + '-' + randomBytes(8).toString('hex');
  const defaultTtl =
    mode === 'job'
      ? jobTimeoutSec
        ? Math.min(86_400, Math.max(3600, jobTimeoutSec + 300))
        : 3600
      : Math.max(300, timeout + 180);
  const requires = args.requires === undefined ? [] : stringList(args.requires, 'requires');
  const explicitPrefer = args.prefer === undefined ? [] : stringList(args.prefer, 'prefer');
  const prefer = explicitPrefer.length ? explicitPrefer : (selection?.effective_prefer ?? []);
  const autoPreferApplied = explicitPrefer.length === 0 && Boolean(selection?.auto_prefer_applied);
  const taskCategory = classifyTaskCategory(summary, { argv, cwd: repoName, prefer, requires });
  const hostSecrets = hostPrivateSecrets(host);
  const gatedRepoCapacity = shouldGateHostCapacity(host, slotReq, args, mode === 'job');
  if (gatedRepoCapacity) {
    assertStaticHostSlotCapacity(host, slotReq);
  }
  const localRepoReservation = gatedRepoCapacity
    ? await reserveLocalHostCapacity(host, slotReq, requires, stateRoot)
    : null;
  const policy = resolveHostSlotPolicy(host);
  const autoDefaultLease =
    Boolean(selection) ||
    (mode === 'job' &&
      (policy.maxSlots !== null ||
        policy.exclusiveTags.length > 0 ||
        slotReq.slotsExplicit ||
        slotReq.exclusiveTagsExplicit ||
        slotReq.exclusiveNode !== undefined ||
        slotReq.queueIfBusy));
  let leaseSetup: { lease?: LeaseHandle; skippedReason?: string } = {};
  try {
    leaseSetup = await maybeAcquireLease(
      host,
      args,
      defaultTtl,
      mode === 'job' ? 'rc-repo-job-' + jobId : 'rc-repo',
      autoDefaultLease,
      slotReq,
      requires,
    );
  } catch (err) {
    releaseLocalHostReservation(localRepoReservation);
    throw err;
  }
  const recordRepoCapacity = gatedRepoCapacity || Boolean(leaseSetup.lease);
  const repoEffectiveExclNode = effectiveExclusiveNodeForHost(host, slotReq);
  const repoEffectiveTags = effectiveExclusiveTagsForHost(host, slotReq, requires);
  const workerTimeout = mode === 'job' ? 90_000 : (timeout + 60) * 1000;
  let leaseReleased: boolean | undefined;
  const syncRepoRunId = 'rc-repo-' + randomBytes(6).toString('hex');
  const provEarly = resolveOriginProvenance(args, path.basename(repoName));
  let repoSyncRecorded = false;
  if (mode === 'sync') {
    matrixBus.startPane(
      {
        paneId: syncRepoRunId,
        executedOn: host.id,
        routeChannel: host.isLocal ? 'local' : 'worktree',
        originCarrier: provEarly.originCarrier,
        originContext: provEarly.originContext || path.basename(repoName),
        taskCategory,
        commandSummary: summary,
        startedAt,
        woken: selection?.woken === true,
      },
      hostSecrets,
    );
    registerInflightRemoteJob(
      {
        job_id: syncRepoRunId,
        run_id: syncRepoRunId,
        kind: 'repo_sync',
        host_id: host.id,
        started_at: startedAt,
        summary,
        cwd: repoName,
        origin_node: provEarly.originNode,
        origin_carrier: provEarly.originCarrier,
        origin_context: provEarly.originContext ?? undefined,
        route_channel: host.isLocal ? 'local' : null,
        woken: selection?.woken === true,
        ...(recordRepoCapacity
          ? {
              slots: slotReq.slots,
              exclusive_node: repoEffectiveExclNode,
              exclusive_tags: repoEffectiveTags,
              ...(leaseSetup.lease ? { lease_id: leaseSetup.lease.lease_id } : {}),
            }
          : {}),
      },
      stateRoot,
    );
    if (recordRepoCapacity) {
      releaseLocalHostReservation(localRepoReservation);
    }
    recordBridgeDispatchAndNotify(
      {
        run_id: syncRepoRunId,
        origin_node: provEarly.originNode,
        origin_carrier: provEarly.originCarrier,
        origin_context: provEarly.originContext || path.basename(repoName),
        executed_on: host.id,
        route_channel: host.isLocal ? 'local' : null,
        command_summary: summary,
        status: 'started',
        started_at: startedAt,
        finished_at: startedAt,
        duration_ms: 0,
        exit_code: null,
        woken: selection?.woken === true,
        fallback: false,
      },
      { stateRoot, isBackgroundOrRepoJob: true },
    );
  }

  try {
    const streamLive = mode === 'sync' && matrixBus.subscriberCount > 0;
    const { value: response, channel } = await workerJsonWithChannel(
      host,
      'repo_run',
      {
        repo_name: repoName,
        git_ref: gitRef,
        remote_url: remoteUrl,
        workspace_root: workspaceRoot,
        mode,
        keep_worktree: keepWorktree,
        id: jobId,
        argv,
        timeout,
        ...(jobTimeoutSec !== undefined ? { job_timeout: jobTimeoutSec } : {}),
        ...(idleTimeout !== undefined ? { idle_timeout: idleTimeout } : {}),
        max_output_bytes: limit,
        started_at: startedAt,
        summary,
        stream_live: streamLive,
        ...(mode === 'job' && leaseSetup.lease ? { lease: leaseSetup.lease } : {}),
      },
      workerTimeout,
      streamLive ? (chunk) => matrixBus.appendChunk(syncRepoRunId, 'stdout', chunk, hostSecrets) : undefined,
    );
    const finishedAt = new Date().toISOString();
    const prov = resolveOriginProvenance(args, path.basename(repoName));
    if (mode === 'job') {
      matrixBus.startPane(
        {
          paneId: 'rc-job-' + jobId,
          executedOn: host.id,
          routeChannel: 'worktree-job',
          originCarrier: prov.originCarrier,
          originContext: prov.originContext || path.basename(repoName),
          taskCategory,
          commandSummary: summary,
          startedAt,
          woken: selection?.woken === true,
        },
        hostSecrets,
      );
      trackMatrixBackgroundJob(jobId, host.id);
      registerInflightRemoteJob(
        {
          job_id: jobId,
          run_id: 'rc-job-' + jobId,
          kind: 'repo_job',
          host_id: host.id,
          started_at: startedAt,
          summary,
          cwd: repoName,
          origin_node: prov.originNode,
          origin_carrier: prov.originCarrier,
          origin_context: prov.originContext ?? undefined,
          route_channel: channel,
          woken: selection?.woken === true,
          ...(recordRepoCapacity
            ? {
                slots: slotReq.slots,
                exclusive_node: repoEffectiveExclNode,
                exclusive_tags: repoEffectiveTags,
              }
            : {}),
          ...(leaseSetup.lease ? { lease_id: leaseSetup.lease.lease_id } : {}),
        },
        stateRoot,
      );
      releaseLocalHostReservation(localRepoReservation);
      await recordFleetRunHistory(host, {
        runId: 'rc-job-' + jobId,
        status: 'started',
        summary,
        cwd: repoName,
        exitCode: null,
        timedOut: false,
        stateRoot,
        startedAt,
        finishedAt: startedAt,
        dispatchId: leaseSetup.lease?.lease_id,
        score: selection?.score,
        requires,
        prefer,
        autoPreferApplied,
        taskCategory,
        originNode: prov.originNode,
        originCarrier: prov.originCarrier,
        originContext: prov.originContext ?? undefined,
        woken: selection?.woken === true,
        wakeMs: selection?.wake_ms,
        metrics: typeof response.setup_ms === 'number' ? { setup_ms: response.setup_ms } : undefined,
        isBackgroundOrRepoJob: true,
      });
      return {
        ...response,
        host_id: host.id,
        repo_name: repoName,
        mode,
        ...(slotReq.slotsExplicit || policy.maxSlots !== null ? { slots: slotReq.slots } : {}),
        ...(jobTimeoutSec !== undefined ? { timeout_sec: jobTimeoutSec } : {}),
        ...(idleTimeout !== undefined ? { idle_timeout_sec: idleTimeout } : {}),
        ...(selection ? { selection } : {}),
        ...(leaseSetup.lease ? { lease_id: leaseSetup.lease.lease_id } : {}),
        ...(leaseSetup.skippedReason ? { lease_skipped_reason: leaseSetup.skippedReason } : {}),
        _internal_host: host,
        _internal_lease_handle: leaseSetup.lease,
      };
    }
    const timedOut =
      response.timed_out === true ||
      (response.worker_timed_out === undefined && response.exit_code === 124);
    const timeoutReason: TimeoutReason | undefined = timedOut
      ? ((string(response.timeout_reason) as TimeoutReason | undefined) ?? 'exec_timeout')
      : undefined;
    const exitCode = typeof response.exit_code === 'number' ? response.exit_code : null;
    const finalStatus = timedOut ? 'timed_out' : exitCode === 0 ? 'completed' : 'failed';
    if (!streamLive) {
      if (typeof response.stdout === 'string' && response.stdout) {
        matrixBus.appendChunk(syncRepoRunId, 'stdout', response.stdout, hostSecrets);
      }
      if (typeof response.stderr === 'string' && response.stderr) {
        matrixBus.appendChunk(syncRepoRunId, 'stderr', response.stderr, hostSecrets);
      }
    }
    const repoMetrics: WorkerResourceMetrics = {
      ...(typeof response.setup_ms === 'number' ? { setup_ms: response.setup_ms } : {}),
      ...(typeof response.exec_ms === 'number' ? { exec_ms: response.exec_ms } : {}),
      ...(typeof response.peak_rss_mb === 'number' ? { peak_rss_mb: response.peak_rss_mb } : {}),
      ...(typeof response.cpu_user_ms === 'number' ? { cpu_user_ms: response.cpu_user_ms } : {}),
      ...(typeof response.cpu_sys_ms === 'number' ? { cpu_sys_ms: response.cpu_sys_ms } : {}),
      ...(typeof response.load_1m === 'number' ? { load_1m: response.load_1m } : {}),
      ...(typeof response.worker_timed_out === 'boolean' ? { worker_timed_out: response.worker_timed_out } : {}),
      ...(timeoutReason ? { timeout_reason: timeoutReason } : {}),
    };
    const failureExcerpt =
      finalStatus === 'completed'
        ? null
        : extractFailureExcerpt(
            typeof response.stderr === 'string' ? response.stderr : '',
            typeof response.stdout === 'string' ? response.stdout : '',
            hostSecrets,
          );
    unregisterInflightRemoteJob(syncRepoRunId, stateRoot);
    releaseLocalHostReservation(localRepoReservation);
    matrixBus.completePane({
      paneId: syncRepoRunId,
      status: finalStatus,
      exitCode,
      finishedAt,
      peakRssMb: repoMetrics.peak_rss_mb ?? null,
    });
    repoSyncRecorded = true;
    await recordFleetRunHistory(host, {
      runId: syncRepoRunId,
      status: finalStatus,
      summary,
      cwd: repoName,
      exitCode,
      timedOut,
      timeoutReason,
      failureExcerpt,
      stateRoot,
      startedAt,
      finishedAt,
      dispatchId: leaseSetup.lease?.lease_id,
      score: selection?.score,
      requires,
      prefer,
      autoPreferApplied,
      taskCategory,
      originNode: prov.originNode,
      originCarrier: prov.originCarrier,
      originContext: prov.originContext ?? undefined,
      woken: selection?.woken === true,
      wakeMs: selection?.wake_ms,
      metrics: repoMetrics,
      isBackgroundOrRepoJob: true,
    });
    if (leaseSetup.lease) {
      leaseReleased = await releaseFleetLease(leaseSetup.lease);
    }
    if (recordRepoCapacity) {
      scheduleImmediatePendingQueueDrain(stateRoot);
    }
    return {
      ...response,
      host_id: host.id,
      repo_name: repoName,
      mode,
      ...(timeoutReason && response.timeout_reason === undefined ? { timeout_reason: timeoutReason } : {}),
      ...(selection ? { selection } : {}),
      ...(leaseSetup.lease ? { lease_id: leaseSetup.lease.lease_id, lease_released: leaseReleased } : {}),
      ...(leaseSetup.skippedReason ? { lease_skipped_reason: leaseSetup.skippedReason } : {}),
    };
  } catch (err) {
    releaseLocalHostReservation(localRepoReservation);
    if (mode === 'sync' && !repoSyncRecorded) {
      unregisterInflightRemoteJob(syncRepoRunId, stateRoot);
      const failAt = new Date().toISOString();
      const errMsg = err instanceof Error ? err.message : String(err);
      const isOuterTimeout = /远端操作超时/.test(errMsg);
      const failStatus = isOuterTimeout ? 'timed_out' : 'failed';
      const failReason: TimeoutReason | undefined = isOuterTimeout ? 'channel_timeout' : undefined;
      matrixBus.completePane({
        paneId: syncRepoRunId,
        status: failStatus,
        exitCode: isOuterTimeout ? null : 1,
        finishedAt: failAt,
      });
      recordBridgeDispatchAndNotify(
        {
          run_id: syncRepoRunId,
          origin_node: provEarly.originNode,
          origin_carrier: provEarly.originCarrier,
          origin_context: provEarly.originContext || path.basename(repoName),
          executed_on: host.id,
          route_channel: host.isLocal ? 'local' : null,
          command_summary: summary,
          status: failStatus,
          started_at: startedAt,
          finished_at: failAt,
          duration_ms: Math.max(0, Date.parse(failAt) - Date.parse(startedAt)) || 0,
          exit_code: isOuterTimeout ? null : 1,
          woken: selection?.woken === true,
          fallback: false,
          ...(failReason ? { timeout_reason: failReason } : {}),
          failure_excerpt: extractFailureExcerpt(errMsg, '', hostSecrets),
        },
        { stateRoot, isBackgroundOrRepoJob: true },
      );
    }
    if (leaseSetup.lease) {
      await releaseFleetLease(leaseSetup.lease);
    }
    if (mode === 'sync' && recordRepoCapacity) {
      scheduleImmediatePendingQueueDrain(stateRoot);
    }
    throw err;
  }
}

async function selectRemoteHost(hosts: Map<string, Host>, args: Fields) {
  const slotReq = parseSlotAndQueueArgs({ ...args, queue_if_busy: undefined }, false);
  const requires = stringList(args.requires, 'requires');
  const explicitPrefer = stringList(args.prefer, 'prefer');
  const cmdHint = summarizeCommand(args);
  const inferredPrefer = explicitPrefer.length === 0 && (cmdHint || requires.length > 0)
    ? inferAdvisoryPrefer(cmdHint, { requires })
    : [];
  const prefer = explicitPrefer.length ? explicitPrefer : inferredPrefer;
  const autoPreferApplied = explicitPrefer.length === 0 && inferredPrefer.length > 0;
  const minMemoryGb = integer(args.min_memory_gb, 0, 0, 4096, 'min_memory_gb');
  const gpuApi = optionalString(args.gpu_api, 'gpu_api') ?? 'any';
  if (!['any', 'cuda', 'metal'].includes(gpuApi)) throw new Error('gpu_api 必须是 any、cuda 或 metal。');
  const minGpuMem = integer(args.min_gpu_memory_gb, 0, 0, 1024, 'min_gpu_memory_gb');
  const gpuModel = optionalString(args.gpu_model, 'gpu_model');
  const includeOnDemand = args.include_on_demand !== false;
  const includeWakeable = args.include_wakeable !== false;
  const includeCloud = args.include_cloud !== false;

  let usedFleet = false;
  const candidates: Array<Record<string, unknown> & { host_id: string; score: number }> = [];
  const fleetIds = new Set<string>();
  const executable = fleetExecutable();
  if (executable) {
    const cliArgs: string[] = [...fleetBaseArgs(), 'select'];
    if (requires.length) cliArgs.push('--requires', requires.join(','));
    if (prefer.length) cliArgs.push('--prefer', prefer.join(','));
    if (minMemoryGb > 0) cliArgs.push('--min-memory-gb', String(minMemoryGb));
    if (gpuApi !== 'any') cliArgs.push('--gpu-api', gpuApi);
    if (minGpuMem > 0) cliArgs.push('--min-gpu-memory-gb', String(minGpuMem));
    if (gpuModel) cliArgs.push('--gpu-model', gpuModel);
    if (slotReq.slotsExplicit) cliArgs.push('--slots', String(slotReq.slots));
    if (slotReq.exclusiveNode === true) cliArgs.push('--exclusive-node');
    if (slotReq.exclusiveTagsExplicit && slotReq.exclusiveTags.length > 0) {
      cliArgs.push('--exclusive-tags', slotReq.exclusiveTags.join(','));
    }
    if (includeOnDemand) cliArgs.push('--include-on-demand');
    if (includeWakeable) cliArgs.push('--include-wakeable');
    const env = { ...commandEnv(), PYTHONDONTWRITEBYTECODE: '1' };
    const result = await run(executable, cliArgs, 15_000, 512 * 1024, undefined, env).catch(() => null);
    if (result && result.code === 0 && !result.stdoutTruncated) {
      const payload = parseObject(result.stdout.toString());
      if (Array.isArray(payload.nodes)) {
        usedFleet = true;
        for (const item of payload.nodes) {
          const entry = object(item);
          const id = string(entry.node_id);
          const host = id ? hosts.get(id) : undefined;
          if (!host || host.source === 'companion_config') continue;
          try {
            assertStaticHostSlotCapacity(host, slotReq);
          } catch {
            continue;
          }
          fleetIds.add(host.id);
          const summary = hostSummary(host);
          const rawScore = typeof entry.score === 'number' ? entry.score : 0;
          const locallyBusy = !canHostAdmitLocally(host, slotReq, requires);
          candidates.push({
            ...summary,
            selection_status: string(entry.selection_status) ?? 'online',
            score: locallyBusy ? rawScore - 5000 : rawScore,
            score_breakdown: object(entry.score_breakdown),
            network_tier: string(entry.network_tier) ?? summary.network_tier,
            site: string(entry.site) ?? summary.site,
          });
        }
      }
    }
  }

  if (!usedFleet) {
    for (const host of hosts.values()) {
      if (host.source === 'companion_config') continue;
      if (!includeOnDemand && host.metadata.availability_policy === 'on_demand') continue;
      if (!cloudMatchesRequirements(host, requires, gpuApi, minGpuMem, gpuModel)) continue;
      try {
        assertStaticHostSlotCapacity(host, slotReq);
      } catch {
        continue;
      }
      const status = host.metadata.availability_policy === 'on_demand' ? 'on_demand_stale' : 'online';
      const scored = fallbackScoreHost(host, prefer, status);
      if (!canHostAdmitLocally(host, slotReq, requires)) {
        scored.score -= 5000;
      }
      candidates.push(scored);
    }
  }

  if (includeCloud) {
    for (const host of hosts.values()) {
      if (host.source !== 'companion_config' || fleetIds.has(host.id)) continue;
      if (!cloudMatchesRequirements(host, requires, gpuApi, minGpuMem, gpuModel)) continue;
      try {
        assertStaticHostSlotCapacity(host, slotReq);
      } catch {
        continue;
      }
      const scored = fallbackScoreHost(host, prefer, 'cloud');
      if (!canHostAdmitLocally(host, slotReq, requires)) {
        scored.score -= 5000;
      }
      candidates.push(scored);
    }
  }

  candidates.sort((a, b) => (b.score - a.score) || a.host_id.localeCompare(b.host_id));
  return {
    recommended_host_id: candidates[0]?.host_id ?? null,
    source: usedFleet ? ('opl_fleet' as const) : ('registry_fallback' as const),
    ...(autoPreferApplied ? { auto_prefer_applied: true, effective_prefer: prefer } : {}),
    candidates,
  };
}

async function executeFleetDiscoverTool(args: Fields): Promise<Fields> {
  const executable = fleetExecutable();
  if (!executable) {
    throw new Error('宿主机未安装 opl-fleet，无法执行节点自动发现。');
  }
  const cliArgs: string[] = [...fleetBaseArgs(), 'discover', '--json'];
  if (args.include_mdns === false) cliArgs.push('--no-mdns');
  if (args.sync_routes === true) cliArgs.push('--sync-routes');
  const approve = optionalString(args.approve, 'approve');
  if (approve) {
    if (!HOST_ID.test(approve) || isIP(approve)) throw new Error('approve 候选节点 ID 格式无效。');
    cliArgs.push('--approve', approve);
    const displayName = optionalString(args.display_name, 'display_name');
    if (displayName) cliArgs.push('--display-name', displayName);
    const site = optionalString(args.site, 'site');
    if (site) cliArgs.push('--site', site);
    const networkTier = optionalString(args.network_tier, 'network_tier');
    if (networkTier) cliArgs.push('--network-tier', networkTier);
    const availability = optionalString(args.availability, 'availability');
    if (availability) cliArgs.push('--availability', availability);
    const prefer = args.prefer === undefined ? [] : stringList(args.prefer, 'prefer');
    if (prefer.length) cliArgs.push('--prefer', prefer.join(','));
    const labels = args.labels === undefined ? [] : stringList(args.labels, 'labels');
    if (labels.length) cliArgs.push('--labels', labels.join(','));
    if (args.priority !== undefined) {
      cliArgs.push('--priority', String(integer(args.priority, 500, 1, 1000, 'priority')));
    }
    const sshAliasVal = optionalString(args.ssh_alias, 'ssh_alias');
    if (sshAliasVal) cliArgs.push('--ssh-alias', sshAliasVal);
  }
  const env = { ...commandEnv(), PYTHONDONTWRITEBYTECODE: '1' };
  const result = await run(executable, cliArgs, 20_000, 1024 * 1024, undefined, env);
  if (result.timedOut) throw new Error('opl-fleet discover 执行超时。');
  if (result.code !== 0) {
    const detail = (result.stderr.toString('utf8') || result.stdout.toString('utf8')).trim();
    throw new Error(detail ? `节点发现失败：${detail}` : `节点发现失败（退出码 ${result.code}）。`);
  }
  if (approve || args.sync_routes === true) {
    void probeFleetNodesForBridge().catch(() => {});
  }
  return parseObject(result.stdout.toString('utf8'));
}

async function executeFleetAnalyticsTool(args: Fields): Promise<Fields> {
  const executable = fleetExecutable();
  if (!executable) {
    throw new Error('宿主机未安装 opl-fleet，无法执行算力统计分析。');
  }
  const cliArgs: string[] = [...fleetBaseArgs(), 'analytics', '--json'];
  if (args.days !== undefined) {
    cliArgs.push('--days', String(integer(args.days, 30, 1, 3650, 'days')));
  }
  if (args.limit !== undefined) {
    cliArgs.push('--limit', String(integer(args.limit, 10000, 1, 100000, 'limit')));
  }
  if (args.include_archive === false) {
    cliArgs.push('--no-include-archive');
  }
  const env = { ...commandEnv(), PYTHONDONTWRITEBYTECODE: '1' };
  const result = await run(executable, cliArgs, 20_000, 2 * 1024 * 1024, undefined, env);
  if (result.timedOut) throw new Error('opl-fleet analytics 执行超时。');
  if (result.code !== 0) {
    const detail = (result.stderr.toString('utf8') || result.stdout.toString('utf8')).trim();
    throw new Error(detail ? `算力统计分析失败：${detail}` : `算力统计分析失败（退出码 ${result.code}）。`);
  }
  return parseObject(result.stdout.toString('utf8'));
}

function argsOffsetWasProvided(rawResponse: Fields): boolean {
  return typeof rawResponse.next_offset === 'number';
}

const matrixJobOffsets = new Map<string, { hostId: string; offset: number }>();
let matrixJobTailTimer: ReturnType<typeof setInterval> | null = null;
let matrixTailInFlight = false;

function trackMatrixBackgroundJob(jobId: string, hostId: string, initialOffset = 0): void {
  matrixJobOffsets.set(jobId, { hostId, offset: Math.max(0, initialOffset) });
  syncMatrixJobTailer();
}

function untrackMatrixBackgroundJob(jobId: string): void {
  matrixJobOffsets.delete(jobId);
  syncMatrixJobTailer();
}

function syncMatrixJobTailer(): void {
  const shouldRun = matrixBus.subscriberCount > 0 && matrixJobOffsets.size > 0;
  if (shouldRun && !matrixJobTailTimer) {
    matrixJobTailTimer = setInterval(() => {
      if (matrixTailInFlight) return;
      matrixTailInFlight = true;
      void tailMatrixBackgroundJobsOnce().finally(() => {
        matrixTailInFlight = false;
      });
    }, 1500);
    matrixJobTailTimer.unref?.();
  } else if (!shouldRun && matrixJobTailTimer) {
    clearInterval(matrixJobTailTimer);
    matrixJobTailTimer = null;
  }
}

matrixBus.onSubscriberChange(() => syncMatrixJobTailer());

async function tailMatrixBackgroundJobsOnce(): Promise<void> {
  if (matrixBus.subscriberCount === 0 || matrixJobOffsets.size === 0) {
    syncMatrixJobTailer();
    return;
  }
  const { hosts } = loadRegistry();
  for (const [jobId, cursor] of [...matrixJobOffsets.entries()]) {
    const host = hosts.get(cursor.hostId);
    if (!host) {
      matrixJobOffsets.delete(jobId);
      continue;
    }
    try {
      const raw = await workerJson(host, 'status', { id: jobId, tail: 16384, offset: cursor.offset }, 8000);
      if (typeof raw.next_offset === 'number' && raw.next_offset > cursor.offset) {
        cursor.offset = raw.next_offset;
      }
      const finalized = await finalizeJobTerminalResponse(host, jobId, raw);
      if (finalized.status !== 'running') {
        matrixJobOffsets.delete(jobId);
      }
    } catch {
      // ignore transient SSH hiccups during live tail
    }
  }
  syncMatrixJobTailer();
}

async function fleetPower(host: Host, action: 'wake' | 'sleep') {
  const executable = fleetExecutable();
  if (!executable) throw new Error('宿主机未安装 opl-fleet 电源控制。');
  const env = { ...commandEnv(), PYTHONDONTWRITEBYTECODE: '1' };
  const cliArgs = [
    ...fleetBaseArgs({ includeInstance: false }),
    'power',
    action,
    host.id,
    ...(action === 'wake' ? ['--wait', '0'] : []),
    '--json',
  ];
  const result = await run(executable, cliArgs, 25_000, 16_384, undefined, env);
  if (result.code === 0) return;
  const payload = parseObject(result.stdout.toString());
  const combined = [string(payload.message) || '', result.stderr.toString(), result.stdout.toString()].join('\n');
  if (payload.error_code === 'active_lease' || /active lease/i.test(combined)) {
    throw new Error('opl-fleet 拒绝休眠，主机存在活动租约。');
  }
  throw new Error(result.timedOut ? 'opl-fleet 电源操作超时，请先核对主机状态。'
    : 'opl-fleet 电源操作失败（退出码 ' + result.code + '）。');
}

async function waitForSsh(host: Host, seconds: number) {
  const deadline = Date.now() + seconds * 1000;
  let state: { online: boolean; channel: 'lan' | 'tailscale_or_ssh' | 'local' | null } = { online: false, channel: null };
  while (Date.now() < deadline) {
    state = await probeSsh(host, Math.min(4000, deadline - Date.now()));
    if (state.online) break;
    await delay(Math.max(0, Math.min(1500, deadline - Date.now())));
  }
  return state;
}

async function hostPower(host: Host, args: Fields, allHosts?: Map<string, Host>): Promise<Fields> {
  const { action } = args;
  if (action !== 'status' && action !== 'wake' && action !== 'stop') throw new Error('action 必须是 status、wake 或 stop。');
  if (args.force !== undefined && typeof args.force !== 'boolean') {
    throw new Error('force 必须是布尔值。');
  }
  const force = args.force === true;
  const wakeKey = `${host.wakeScope}::${host.id}`;
  const bootWindowSec = host.wakeTimeoutSec;
  const wait = args.wait_sec === undefined ? bootWindowSec : integer(args.wait_sec, bootWindowSec, 0, 600, 'wait_sec');
  const metadata = { host_id: host.id, action, power_kind: host.powerKind };
  const usesGcp = host.powerKind === 'gcp_instance';
  if (action === 'status') {
    const [sshStatus, peers, cloud] = await Promise.all([
      probeSsh(host), readTailscale(), usesGcp ? gcloud(host, 'describe', 12_000).catch(() => null) : null,
    ]);
    const rec = activeWakes.get(wakeKey);
    if (rec && sshStatus.online) {
      rec.settledOnline = true;
      rec.bootWindowUntilMs = Math.max(rec.bootWindowUntilMs, Date.now() + 30_000);
    }
    const cloudState = cloud?.stdout.toString().trim() ?? '';
    const cloudStatus = cloud?.code === 0 && /^[A-Z][A-Z_]{0,39}$/.test(cloudState) ? cloudState : null;
    return { ...metadata, ...sshStatus, tailscale_online: tailscaleOnline(host, peers),
      ...(usesGcp ? { gcp_status: cloudStatus, ...(cloudStatus ? {} : { warning: '无法从 gcloud 获取虚拟机状态。' }) } : {}),
    };
  }
  if (action === 'stop') {
    if (usesGcp) {
      const result = await gcloud(host, 'stop', 120_000);
      if (result.missing) throw new Error('宿主机无法启动 gcloud。');
      if (result.code !== 0) throw new Error(result.timedOut ? 'GCP 电源操作超时，请先查询状态。'
        : 'gcloud 电源操作失败（退出码 ' + result.code + '）。');
    } else if (host.fleetSleep && ['wol', 'opl_fleet'].includes(host.powerKind)) {
      await fleetPower(host, 'sleep');
    } else {
      throw new Error('该主机未配置此电源操作。');
    }
    activeWakes.delete(wakeKey);
    return { ...metadata, triggered: true };
  }
  if (!usesGcp && host.powerKind !== 'wol') {
    throw new Error('该主机未配置此电源操作。');
  }

  const now = Date.now();
  for (const [key, rec] of activeWakes.entries()) {
    if (!rec.inFlight && now >= rec.bootWindowUntilMs) {
      activeWakes.delete(key);
    }
  }

  const scaleOutBusySet = new Set(
    Array.isArray(args.scale_out_busy_hosts)
      ? args.scale_out_busy_hosts.filter((item): item is string => typeof item === 'string')
      : [],
  );

  if (host.powerKind === 'wol' && !force) {
    for (const other of activeWakes.values()) {
      if (other.scope !== host.wakeScope || other.hostId === host.id || other.powerKind !== 'wol') continue;
      const remainingBootWindowSec = Math.max(0, Math.ceil((other.bootWindowUntilMs - now) / 1000));
      if (other.inFlight) {
        return {
          ...metadata,
          triggered: false,
          online: false,
          skipped_reason: 'other_host_wake_in_progress',
          active_wake_host: other.hostId,
          ...(remainingBootWindowSec > 0 ? { remaining_boot_window_sec: remainingBootWindowSec } : {}),
          message: `主机 ${other.hostId} 正在执行 WoL 唤醒，已阻止同轮并行唤醒备用机 ${host.id}；请先等待原主机并做 status 复查（确需同时开启多台主机请显式传 force=true）。`,
        };
      }
      if (now < other.bootWindowUntilMs) {
        if (!other.settledOnline) {
          const otherHost = allHosts?.get(other.hostId);
          if (otherHost && (await probeSsh(otherHost, 3000)).online) {
            other.settledOnline = true;
          }
        }
        if (other.settledOnline) {
          if (scaleOutBusySet.has(other.hostId)) {
            continue;
          }
          return {
            ...metadata,
            triggered: false,
            online: false,
            skipped_reason: 'other_host_just_woke_online',
            active_wake_host: other.hostId,
            active_wake_online: true,
            message: `主目标主机 ${other.hostId} 刚刚唤醒并已在线，已阻止并发/顺手唤醒备用机 ${host.id}；若确需同时开启多台主机请显式传 force=true。`,
          };
        }
        return {
          ...metadata,
          triggered: false,
          online: false,
          skipped_reason: 'other_host_wake_boot_window',
          active_wake_host: other.hostId,
          active_wake_online: false,
          remaining_boot_window_sec: remainingBootWindowSec,
          message: `主机 ${other.hostId} 仍处于 WoL 冷启动窗口内（剩余约 ${remainingBootWindowSec}s），已阻止并行唤醒备用机 ${host.id}；请先等待并用 action="status" 复查原主机（确需同时开启多台主机请显式传 force=true）。`,
        };
      }
    }

    const existing = activeWakes.get(wakeKey);
    if (existing && (existing.inFlight || (wait > 0 && now < existing.bootWindowUntilMs))) {
      if (wait === 0) {
        return {
          ...metadata,
          triggered: false,
          already_waking: true,
          boot_window_sec: bootWindowSec,
          message: `主机 ${host.id} 已处于 WoL 冷启动窗口内，无需重复发送魔术包。`,
        };
      }
      const state = await waitForSsh(host, wait);
      if (state.online) {
        existing.settledOnline = true;
        existing.bootWindowUntilMs = Math.max(existing.bootWindowUntilMs, Date.now() + 30_000);
        return { ...metadata, triggered: false, already_waking: true, ...state, timed_out: false };
      }
      const remainingBootSec = Math.max(0, Math.ceil((existing.bootWindowUntilMs - Date.now()) / 1000));
      return {
        ...metadata,
        triggered: false,
        already_waking: true,
        ...state,
        timed_out: true,
        boot_window_sec: bootWindowSec,
        ...(remainingBootSec > 0
          ? {
              still_booting_possible: true,
              remaining_boot_window_sec: remainingBootSec,
              hint: `主机 ${host.id} 仍在 ${bootWindowSec}s 冷启动窗口内（剩余约 ${remainingBootSec}s），请用 remote_host_power(action="status") 复查，切勿顺手唤醒备用机。`,
            }
          : {}),
      };
    }
  }

  const record: WakeGuardRecord = {
    scope: host.wakeScope,
    hostId: host.id,
    powerKind: host.powerKind,
    startedAtMs: now,
    bootWindowUntilMs: now + Math.max(wait, bootWindowSec) * 1000,
    inFlight: true,
    settledOnline: false,
  };
  if (host.powerKind === 'wol') {
    activeWakes.set(wakeKey, record);
  }
  try {
    if (usesGcp) {
      const result = await gcloud(host, 'start', 25_000);
      if (result.missing) throw new Error('宿主机无法启动 gcloud。');
      if (result.code !== 0) throw new Error(result.timedOut ? 'GCP 电源操作超时，请先查询状态。'
        : 'gcloud 电源操作失败（退出码 ' + result.code + '）。');
    } else {
      await fleetPower(host, 'wake');
    }
  } catch (err) {
    if (host.powerKind === 'wol') activeWakes.delete(wakeKey);
    throw err;
  } finally {
    record.inFlight = false;
  }

  if (wait === 0) {
    return {
      ...metadata,
      triggered: true,
      ...(host.powerKind === 'wol' ? { boot_window_sec: bootWindowSec } : {}),
    };
  }
  const state = await waitForSsh(host, wait);
  if (state.online) {
    if (host.powerKind === 'wol') {
      record.settledOnline = true;
      record.bootWindowUntilMs = Math.max(record.bootWindowUntilMs, Date.now() + 30_000);
    }
    return { ...metadata, triggered: true, ...state, timed_out: false };
  }
  const remainingBootSec = host.powerKind === 'wol'
    ? Math.max(0, Math.ceil((record.bootWindowUntilMs - Date.now()) / 1000))
    : 0;
  return {
    ...metadata,
    triggered: true,
    ...state,
    timed_out: true,
    ...(host.powerKind === 'wol' ? { boot_window_sec: bootWindowSec } : {}),
    ...(remainingBootSec > 0
      ? {
          still_booting_possible: true,
          remaining_boot_window_sec: remainingBootSec,
          hint: `主机 ${host.id} 已发送 WoL 魔术包，可能仍在 ${bootWindowSec}s 冷启动窗口内（剩余约 ${remainingBootSec}s），请先用 remote_host_power(action="status") 复查，切勿并发唤醒备用机。`,
        }
      : {}),
  };
}

export function remoteToolTimeout(name: string, args: Fields): number {
  const wakeExtra = args.allow_wake === true
    ? (integer(args.wake_wait_sec, 90, 0, 600, 'wake_wait_sec') + 20) * 1000
    : 0;
  const autoLease =
    ((name === 'remote_repo_run' || name === 'remote_job_start') &&
      args.host === 'auto' &&
      args.acquire_lease !== false) ||
    ((name === 'remote_job_start' || (name === 'remote_repo_run' && args.mode === 'job')) &&
      args.queue_if_busy === true &&
      args.acquire_lease !== false);
  const leaseExtra = (args.acquire_lease === true || autoLease) ? 35_000 : 0;
  if (name === 'remote_exec') {
    if (
      args.auto_promote_to_job === true ||
      (args.auto_promote_to_job === undefined && args.promote_after_sec !== undefined)
    ) {
      const hasExplicitTimeout = args.timeout_sec !== undefined;
      const explicitTimeout = hasExplicitTimeout
        ? integer(args.timeout_sec, 30, 1, 600, 'timeout_sec')
        : 90;
      const promoteAfter =
        args.promote_after_sec !== undefined
          ? integer(args.promote_after_sec, 30, 1, 600, 'promote_after_sec')
          : hasExplicitTimeout
            ? explicitTimeout
            : Math.min(30, explicitTimeout);
      const autoPromoteLease = args.host === 'auto' && args.acquire_lease !== false ? 35_000 : 0;
      return (promoteAfter + 20) * 1000 + wakeExtra + Math.max(leaseExtra, autoPromoteLease);
    }
    const hasCmdOrArgv = args.command !== undefined || Array.isArray(args.argv);
    if (!hasCmdOrArgv) {
      return (integer(args.timeout_sec, 30, 1, 600, 'timeout_sec') + 15) * 1000 + wakeExtra + leaseExtra;
    }
    const effectiveSec =
      args.timeout_sec !== undefined
        ? integer(args.timeout_sec, 30, 1, 600, 'timeout_sec')
        : resolveDefaultExecTimeoutSec(
            classifyTaskCategory(summarizeCommand(args), {
              argv: strings(args.argv),
              cwd: string(args.cwd),
              prefer: Array.isArray(args.prefer) ? strings(args.prefer) : undefined,
              requires: Array.isArray(args.requires) ? strings(args.requires) : undefined,
            }),
          );
    return (effectiveSec + 20) * 1000 + wakeExtra + leaseExtra;
  }
  if (name === 'remote_repo_run') {
    const mode = args.mode === 'job' ? 'job' : 'sync';
    const base = mode === 'job' ? 105_000 : (integer(args.timeout_sec, 120, 1, 600, 'timeout_sec') + 75) * 1000;
    return base + wakeExtra + leaseExtra;
  }
  if (name === 'remote_job_start') return 40_000 + wakeExtra + leaseExtra;
  if (name === 'remote_host_power' && args.action === 'wake') {
    return (integer(args.wait_sec, 90, 0, 600, 'wait_sec') + 35) * 1000;
  }
  return name === 'remote_host_power' && args.action === 'stop' ? 130_000 : 40_000;
}

export function remoteTools(
  hostIds: string[],
  preferTags: string[] = [],
  policy: McpApprovalPolicy = resolveMcpApprovalPolicy(),
) {
  const host = {
    type: 'string', pattern: HOST_ID.source,
    ...(hostIds.length ? { enum: hostIds } : {}),
    description: hostIds.length ? '已批准且启用的 host_id。'
      : '已批准且启用的 host_id。请检查宿主 daemon、opl-fleet 注册表或 config.json 的 remote_hosts。',
  };
  const autoHost = {
    type: 'string', pattern: HOST_ID.source,
    ...(hostIds.length ? { enum: ['auto', ...hostIds] } : {}),
    description: '已批准且启用的 host_id，或传 "auto" 自动筛选最佳可用主机（支持下方的筛选参数、allow_wake 与 acquire_lease）。',
  };
  const text = { type: 'string' };
  const bool = { type: 'boolean' };
  const numeric = (minimum: number, maximum: number, fallback?: number) => ({
    type: 'integer', minimum, maximum, ...(fallback === undefined ? {} : { default: fallback }),
  });
  const requiresProp = {
    type: 'array',
    items: text,
    description: '必须满足的硬件或运行时特征（如 docker、x86_64、wsl、cuda、metal、tart、vmware、android-emulator）。',
  };
  const preferProp = {
    type: 'array',
    items: preferTags.length ? { type: 'string', enum: preferTags } : text,
    description: '可选负载偏好桶（如 general、linux、gpu、apple-gui；每命中一项在选机时加 400 分，留空则按综合在线与优先级选最佳节点）。',
  };
  const commandDesc = 'shell 命令字符串：默认由远端 bash -lc 执行；当 runtime="windows" 时作为 Windows PowerShell 脚本经 WSLInterop 执行（与 argv 二选一）。';
  const argvProp = { type: 'array', items: text, minItems: 1, description: '推荐：直接参数数组，绕过 shell 转义（runtime="windows" 时经 PowerShell 单引号字面量安全调用原生 Windows 程序；与 command 二选一）。' };
  const runtimeProp = {
    type: 'string',
    enum: ['wsl', 'windows'],
    default: 'wsl',
    description: '可选执行轨道：默认 "wsl"（POSIX / WSL2 Linux 默认主轨）；对 Windows+WSL2 双轨主机传 "windows" 时经 WSLInterop 安全调用 Windows PowerShell 并共用同一把单机 Fleet 租约。',
  };
  const slotProps: Fields = {
    slots: {
      type: 'integer',
      minimum: 1,
      maximum: 64,
      default: 1,
      description: '请求的并发资源槽位数（1–64，默认 1；节点按 max_slots 总容量准入）。',
    },
    exclusive_tags: {
      type: 'array',
      items: text,
      description: '可选互斥资源标签（如 tart、cuda-exclusive、hyper-v、gui-session；同节点不允许两个活动任务持有相同互斥标签）。',
    },
    exclusive_node: {
      type: 'boolean',
      description: '设为 true 时要求整机独占（无其他活动槽位才准入）；多槽位主机默认 false 允许共享槽位并发。',
    },
    priority: {
      type: 'integer',
      minimum: 0,
      maximum: 1000,
      default: 300,
      description: '租约与排队消费优先级（0–1000，数值越大越优先投递，默认 300）。',
    },
  };
  const queueProps: Fields = {
    queue_if_busy: {
      type: 'boolean',
      description: '设为 true 时，若目标主机（或 host="auto" 的所有匹配在线主机）槽位已满或存在互斥标签冲突，不报错退出，而是写入守护进程持久化等待队列并在槽位释放后自动投递。',
    },
    idempotency_key: {
      type: 'string',
      description: '可选排队幂等键（最长 160 字符）：重复提交相同键时直接返回已有排队/已投递记录，防止重复入队。',
    },
    queue_ttl_sec: {
      type: 'integer',
      minimum: MIN_QUEUE_TTL_SEC,
      maximum: MAX_QUEUE_TTL_SEC,
      default: DEFAULT_QUEUE_TTL_SEC,
      description: '排队等待最大存活秒数（超时未获得槽位将自动标记为 expired）。',
    },
  };
  const selectionProps: Fields = {
    requires: requiresProp,
    prefer: preferProp,
    min_memory_gb: numeric(0, 4096, 0),
    gpu_api: { type: 'string', enum: ['any', 'cuda', 'metal'] },
    min_gpu_memory_gb: numeric(0, 1024, 0),
    gpu_model: text,
    include_on_demand: bool,
    include_wakeable: bool,
    include_cloud: bool,
    allow_wake: bool,
    wake_wait_sec: { type: 'integer', minimum: 0, maximum: 600, default: 90, description: '允许自动唤醒时的等待秒数（省略时优先使用节点 wake_timeout_seconds，WoL 默认 90s）。' },
    force: { type: 'boolean', description: '仅在确需同时唤醒多台 WoL 主机时传 true；默认 false 会在前一台 WoL 主机冷启动窗口或刚上线时阻止并行唤醒备用机。' },
    acquire_lease: bool,
    lease_ttl_sec: numeric(60, 86400),
    ...slotProps,
  };
  function tool(name: string, description: string, readOnlyHint: boolean, destructiveHint: boolean,
    properties: Fields, required: string[] = ['host'], schema: Fields = {}, allowAutoHost = false) {
    const resolvedDestructive = resolveRemoteToolDestructiveHint(name, destructiveHint, policy);
    return {
      name, description, annotations: { readOnlyHint, destructiveHint: resolvedDestructive, openWorldHint: true },
      inputSchema: {
        type: 'object',
        properties: { ...(required.includes('host') ? { host: allowAutoHost ? autoHost : host } : {}), ...properties },
        required,
        ...schema,
      },
    };
  }

  return [
    tool('list_remote_hosts', '发现已批准的远端及宿主机算力，可选探测连通性与 Tailscale。', true, false, { probe: bool }, []),
    tool('select_remote_host', '基于能力、专长标签、并发槽位/互斥标签需求、内存/GPU 需求与网络局部性筛选并排序最佳远端算力节点（优先复用 opl-fleet 评分，不可用时回退本地注册表评分）。', true, false,
      {
        requires: requiresProp,
        prefer: preferProp,
        min_memory_gb: numeric(0, 4096, 0),
        gpu_api: { type: 'string', enum: ['any', 'cuda', 'metal'] },
        min_gpu_memory_gb: numeric(0, 1024, 0),
        gpu_model: text,
        include_on_demand: bool,
        include_wakeable: bool,
        include_cloud: bool,
        ...slotProps,
      }, []),
    tool('remote_host_power', '查询、唤醒或停止登记主机。stop 会停止 GCP 虚拟机或令 Fleet 主机休眠，先获得用户确认。WoL 主机冷启动一般需 40–90 秒（省略 wait_sec 时默认按节点 wake_timeout_seconds 即 90s 等待）；禁止同轮并发唤醒多台主机，也禁止在原主机冷启动超时后未等 status 复查就直接唤醒备用机（除非显式传 force=true）。',
      false, false, {
        action: { type: 'string', enum: ['status', 'wake', 'stop'] },
        wait_sec: { type: 'integer', minimum: 0, maximum: 600, default: 90, description: '唤醒后等待 SSH 就绪的秒数（省略时优先使用节点 wake_timeout_seconds，WoL 默认 90s）。' },
        force: { type: 'boolean', description: '仅在确需同时唤醒多台 WoL 主机时传 true；默认 false 会在前一台 WoL 主机冷启动窗口或刚上线时阻止并行唤醒备用机。' },
      }, ['host', 'action']),
    tool('remote_exec', '免弹窗在已批准目标节点或宿主机本机（传 host="local" 或本机 host_id）直接执行命令（含 git fetch/pull/push、gh CLI、联网请求、127.0.0.1 回环/Socket 测试、swift/xcodebuild 编译等，优先替代会触发确认弹窗的联网 Shell 或 git_push；远端经 SSH，本机直接在宿主机执行；Windows+WSL2 主机可通过 runtime="windows" 经 WSLInterop 调用原生 PowerShell 并共享单机租约）。提供 argv（推荐）或 command（二选一），支持自适应超时、idle_timeout_sec 输出保活、auto_promote_to_job 超时自动转后台、多槽位/互斥标签准入、host="auto" 一键选机与 allow_wake=true 自动唤醒。',
      false, true, {
        command: { type: 'string', description: commandDesc },
        argv: argvProp,
        runtime: runtimeProp,
        cwd: text,
        timeout_sec: { type: 'integer', minimum: 1, maximum: 600, description: '总墙钟超时秒数（省略时按任务类型自适应：探针/git 30s、常规/静态检查 90s、测试/构建/容器/部署 120s、GPU/媒体渲染 180s）。' },
        idle_timeout_sec: { type: 'integer', minimum: 1, maximum: 600, description: '可选静默超时秒数：stdout/stderr 持续有新输出期间自动续命，连续无输出达到该秒数才判定 idle_timeout（受 timeout_sec 总上限约束）。' },
        auto_promote_to_job: { type: 'boolean', description: '设为 true 时，若命令在同步等待窗口（promote_after_sec）内仍未结束，不强杀进程，而是无缝转为持久后台任务并返回 job_id。' },
        promote_after_sec: { type: 'integer', minimum: 1, maximum: 600, description: '配合 auto_promote_to_job 的同步等待秒数（到期未完自动转后台，省略时默认 min(30, timeout_sec)）。' },
        max_output_bytes: numeric(1, MAX_OUTPUT, 32768),
        ...selectionProps,
      }, ['host'], {}, true),
    tool('remote_job_start', '启动可在断连后继续运行的远端后台任务。支持并发槽位 slots / 互斥标签 exclusive_tags、忙时自动排队 queue_if_busy=true、timeout_sec / idle_timeout_sec、host="auto" 一键选机（默认自动申请并在结束/终止后释放 Fleet 租约）与 allow_wake=true 自动唤醒。', false, true,
      {
        command: { type: 'string', description: '要在后台启动的 shell 命令字符串。' },
        cwd: text,
        timeout_sec: { type: 'integer', minimum: 1, maximum: 86400, description: '可选后台任务总墙钟超时秒数（省略则不限总时长）。' },
        idle_timeout_sec: { type: 'integer', minimum: 5, maximum: 86400, description: '可选后台任务静默无输出超时秒数（日志持续增长期间自动续命）。' },
        ...selectionProps,
        ...queueProps,
      }, ['host', 'command'], {}, true),
    tool('remote_repo_run', '在远端隔离 git worktree 中执行指定 Git 引用的代码切片任务（fetch + detached worktree + sync 执行并自动清理，或 mode="job" 转后台任务并支持 queue_if_busy=true 忙时自动入队）；提供 argv（推荐）或 command（二选一），host="auto" 时默认自动申请并在完成后释放 Fleet 租约，显式 host 亦支持 allow_wake=true 自动唤醒。',
      false, true, {
        repo_name: text,
        git_ref: text,
        remote_url: text,
        mode: { type: 'string', enum: ['sync', 'job'] },
        keep_worktree: bool,
        command: { type: 'string', description: commandDesc },
        argv: argvProp,
        cwd: text,
        timeout_sec: numeric(1, 86400, 120),
        idle_timeout_sec: { type: 'integer', minimum: 1, maximum: 86400, description: '可选静默无输出超时秒数（sync 模式 1–600，job 模式 5–86400）。' },
        max_output_bytes: numeric(1, MAX_OUTPUT, 32768),
        ...selectionProps,
        ...queueProps,
      }, ['host', 'repo_name'], {}, true),
    tool('remote_queue', '查询、取消或主动触发消费守护进程持久化等待队列（pending_queue，用于 queue_if_busy=true 入队的远端后台任务）。', false, false,
      {
        action: {
          type: 'string',
          enum: ['list', 'status', 'cancel', 'drain'],
          description: '队列操作：list 列出排队记录与状态计数；status 查询单条 queue_id 进度及关联 job_id；cancel 取消排队任务；drain 立即触发一次空闲槽位投递。',
        },
        queue_id: {
          type: 'string',
          description: 'action="status" 或 "cancel" 时的排队任务 ID（如 q_...）。',
        },
        state: {
          type: 'string',
          enum: ['active', 'queued', 'claiming', 'dispatched', 'cancelled', 'expired', 'failed', 'all'],
          default: 'active',
          description: 'action="list" 时的状态过滤（默认 active，即 queued + claiming）。',
        },
        host: {
          type: 'string',
          description: 'action="list" 时的可选目标主机或已投递主机过滤（如 "auto" 或具体 host_id）。',
        },
        limit: numeric(1, 200, 50),
        max_dispatches: numeric(1, 64, 16),
      }, ['action']),
    tool('remote_job_status', '查看远端任务状态与日志，使用 next_offset 增量读取 stdout。任务终态时自动补录运行历史、释放关联租约并触发等待队列自动补位。', true, false,
      { job_id: text, tail_bytes: numeric(1, MAX_OUTPUT, 16384), offset: numeric(0, Number.MAX_SAFE_INTEGER) }, ['host', 'job_id']),
    tool('remote_job_kill', '先发送 TERM，再在宽限期后清理远端任务进程组，自动释放关联租约并触发等待队列补位。', false, false,
      { job_id: text }, ['host', 'job_id']),
    tool('remote_job_list', '列出该主机最近的远端后台任务。', true, false, { limit: numeric(1, 100, 20) }),
    tool('remote_read_file', '读取远端 UTF-8 文本，不经过 shell 转义。', true, false,
      { path: text, max_bytes: numeric(1, MAX_OUTPUT, 65536) }, ['host', 'path']),
    tool('remote_write_file', '经由 SSH stdin 原子写入或追加远端文本。mode 是八进制权限。', false, true,
      { path: text, content: text, append: bool, mode: text }, ['host', 'path', 'content']),
    tool('discover_fleet_nodes', '扫描 Tailscale Tailnet 与局域网 mDNS 算力节点，审计缺失路由（sync_routes=true 自动自愈），或一键批准候选机器入网（approve）。',
      false, false, {
        sync_routes: bool,
        approve: text,
        display_name: text,
        site: text,
        network_tier: text,
        availability: { type: 'string', enum: ['always_on', 'on_demand'] },
        prefer: preferProp,
        labels: { type: 'array', items: text },
        priority: numeric(1, 1000, 500),
        ssh_alias: text,
        include_mdns: bool,
      }, []),
    tool('fleet_dispatch_analytics', '统计分析 Fleet 任务投递账本：节点分担比、主控本机过载率、10 类任务 P50/P95 耗时、唤醒/建树开销、峰值内存与 Runner 扩容建议。',
      true, false, {
        days: numeric(1, 3650),
        limit: numeric(1, 100000, 10000),
        include_archive: bool,
      }, []),
  ];
}

/**
 * Zero-SSH-storm live node probe (merges single `tailscale status --json` + millisecond LAN TCP connect)
 * and publishes both `~/.local/state/opl-flow/fleet/live_probes.json` and `${stateRoot}/fleet-bridge-host.json`.
 */
interface NodeHardwareBrief {
  cpu_cores: number | null;
  memory_gb: number | null;
  gpu_summary: string | null;
  cpu_model: string | null;
}

function compactDiscreteGpuSummary(rawGpus: unknown[]): string | null {
  for (const item of rawGpus) {
    const gpu = object(item);
    const rawName = string(gpu.name)?.trim();
    if (!rawName) continue;
    // Skip integrated SoC / motherboard display adapters so only discrete/dedicated GPUs get a GPU badge
    if (/^apple\s+m\d/i.test(rawName)) continue;
    if (/\bintel\b.*\b(?:uhd|hd\s+graphics|iris)\b/i.test(rawName)) continue;
    if (/microsoft\s+basic\s+render|virtual\s+display|parsec|idd/i.test(rawName)) continue;

    let vramGb: number | null = null;
    if (typeof gpu.memory_bytes === 'number' && Number.isFinite(gpu.memory_bytes) && gpu.memory_bytes > 0) {
      vramGb = Math.max(1, Math.round(gpu.memory_bytes / (1024 ** 3)));
    } else if (typeof gpu.memory === 'string') {
      const m = gpu.memory.match(/(\d+(?:\.\d+)?)\s*g(?:i?b)?/i);
      if (m) vramGb = Math.max(1, Math.round(Number.parseFloat(m[1])));
    }
    const cleaned = rawName
      .replace(/^(?:NVIDIA\s+GeForce\s+|NVIDIA\s+|AMD\s+)/i, '')
      .replace(/\s+/g, ' ')
      .trim();
    return vramGb ? `${cleaned} ${vramGb}G` : cleaned;
  }
  return null;
}

function parseInventoryHardwareBrief(invRaw: unknown): NodeHardwareBrief | null {
  const inv = object(invRaw);
  const hw = object(inv.hardware);
  if (!Object.keys(hw).length) return null;
  const cpuModel = string(hw.cpu_model)?.trim() || null;
  const cpuCores = typeof hw.logical_cores === 'number' && Number.isFinite(hw.logical_cores) && hw.logical_cores > 0
    ? Math.round(hw.logical_cores)
    : null;
  const memoryGb = typeof hw.memory_bytes === 'number' && Number.isFinite(hw.memory_bytes) && hw.memory_bytes > 0
    ? Math.max(1, Math.round(hw.memory_bytes / (1024 ** 3)))
    : null;
  const gpuSummary = Array.isArray(hw.gpus) ? compactDiscreteGpuSummary(hw.gpus) : null;
  if (cpuCores === null && memoryGb === null && !gpuSummary && !cpuModel) return null;
  return { cpu_cores: cpuCores, memory_gb: memoryGb, gpu_summary: gpuSummary, cpu_model: cpuModel };
}

async function loadFleetHardwareBriefs(resolvedFleetState: string): Promise<Map<string, NodeHardwareBrief>> {
  const briefs = new Map<string, NodeHardwareBrief>();
  const cachePath = path.join(resolvedFleetState, 'assets_hardware_cache.json');
  let cacheFresh = false;
  try {
    const st = fs.statSync(cachePath);
    cacheFresh = Date.now() - st.mtimeMs < 30 * 60 * 1000;
    const cached = readObject(cachePath);
    for (const [nid, val] of Object.entries(object(cached.nodes))) {
      const entry = object(val);
      briefs.set(nid, {
        cpu_cores: typeof entry.cpu_cores === 'number' ? entry.cpu_cores : null,
        memory_gb: typeof entry.memory_gb === 'number' ? entry.memory_gb : null,
        gpu_summary: string(entry.gpu_summary) ?? null,
        cpu_model: string(entry.cpu_model) ?? null,
      });
    }
  } catch {
    // cache absent or unreadable
  }

  if (!cacheFresh) {
    const { pointer } = fleetPaths();
    const instanceRaw = string(readObject(pointer).path);
    const instanceDir = instanceRaw ? expandHome(instanceRaw) : undefined;
    if (instanceDir && fs.existsSync(path.join(instanceDir, '.git'))) {
      for (const gitRef of ['origin/state:ASSETS.json', 'state:ASSETS.json']) {
        const gitRes = await run('git', ['-C', instanceDir, 'show', gitRef], 2500, 4 * 1024 * 1024).catch(() => null);
        if (gitRes && gitRes.code === 0 && !gitRes.stdoutTruncated) {
          const catalog = parseObject(gitRes.stdout.toString('utf8'));
          if (Array.isArray(catalog.nodes)) {
            const serialized: Record<string, NodeHardwareBrief> = {};
            for (const rawNode of catalog.nodes) {
              const n = object(rawNode);
              const nid = string(n.node_id);
              const parsed = nid ? parseInventoryHardwareBrief(n.inventory) : null;
              if (nid && parsed) {
                briefs.set(nid, parsed);
                serialized[nid] = parsed;
              }
            }
            if (Object.keys(serialized).length > 0) {
              try {
                atomicWriteJsonFormatted(cachePath, { updated_at: new Date().toISOString(), nodes: serialized }, 0o600);
              } catch {
                // ignore cache write failure
              }
            }
            break;
          }
        }
      }
    }
  }

  // Always overlay real-time local inventory.json when available
  const localInvPath = path.join(resolvedFleetState, 'inventory.json');
  if (fs.existsSync(localInvPath)) {
    const localInv = readObject(localInvPath);
    const localId = string(localInv.node_id);
    const parsedLocal = parseInventoryHardwareBrief(localInv);
    if (localId && parsedLocal) {
      briefs.set(localId, parsedLocal);
    }
  }
  return briefs;
}

export async function probeFleetNodesForBridge(stateRoot?: string): Promise<BridgeNodeSnapshot[]> {
  const { hosts } = loadRegistry();
  const entries = [...hosts.values()].sort((a, b) => {
    const pa = typeof (a.metadata.priority ?? object(a.metadata.scheduling).priority) === 'number'
      ? Number(a.metadata.priority ?? object(a.metadata.scheduling).priority) : 500;
    const pb = typeof (b.metadata.priority ?? object(b.metadata.scheduling).priority) === 'number'
      ? Number(b.metadata.priority ?? object(b.metadata.scheduling).priority) : 500;
    return (pb - pa) || a.id.localeCompare(b.id);
  });
  const { stateRoot: explicitFleetState } = fleetPaths();
  const resolvedFleetState = explicitFleetState || path.join(home(), '.local/state/opl-flow/fleet');
  const [peers, hardwareBriefs] = await Promise.all([
    entries.length ? readTailscale() : Promise.resolve(null),
    entries.length ? loadFleetHardwareBriefs(resolvedFleetState) : Promise.resolve(new Map<string, NodeHardwareBrief>()),
  ]);
  const nowIso = new Date().toISOString();
  const liveProbesMap: Record<string, { online: boolean; channel: string | null; tailscale_online: boolean | null; probed_at: string }> = {};

  // Read active multi-slot leases if opl-fleet CLI is available
  const hostPolicies = new Map<string, HostSlotPolicy>();
  for (const host of entries) {
    hostPolicies.set(host.id, resolveHostSlotPolicy(host));
  }
  const leasesByNode = new Map<string, BridgeNodeLeaseBrief[]>();
  const executable = fleetLeaseExecutable();
  if (executable) {
    const res = await run(executable, [...fleetBaseArgs(), 'lease', 'show'], 4000, 65_536, undefined, {
      ...commandEnv(), PYTHONDONTWRITEBYTECODE: '1',
    }).catch(() => null);
    if (res && res.code === 0) {
      const parsed = parseObject(res.stdout.toString());
      if (Array.isArray(parsed.leases)) {
        parsed.leases.forEach((rawLease, idx) => {
          const l = object(rawLease);
          const nid = string(l.node_id);
          const owner = string(l.owner_task);
          if (!nid || !owner || (l.state !== 'active' && l.state !== 'leased')) return;
          const policy = hostPolicies.get(nid);
          const defaultExclusive = !policy || policy.maxSlots === null || policy.maxSlots <= 1;
          const slots =
            typeof l.slots === 'number' && Number.isSafeInteger(l.slots) && l.slots >= 1 ? l.slots : 1;
          const exclusiveNode =
            typeof l.exclusive_node === 'boolean' ? l.exclusive_node : defaultExclusive;
          const exclusiveTags = Array.isArray(l.exclusive_tags)
            ? l.exclusive_tags.filter((item): item is string => typeof item === 'string' && Boolean(item))
            : [];
          const list = leasesByNode.get(nid) ?? [];
          list.push({
            lease_id: string(l.lease_id) || `${nid}-lease-${idx}`,
            owner_task: owner,
            slots,
            exclusive_node: exclusiveNode,
            exclusive_tags: exclusiveTags,
          });
          leasesByNode.set(nid, list);
        });
      }
    }
  }

  const rawSnapshots: BridgeNodeSnapshot[] = await Promise.all(entries.map(async (host) => {
    const summary = hostSummary(host);
    const slotPolicy = hostPolicies.get(host.id) ?? resolveHostSlotPolicy(host);
    const effectiveMaxSlots = slotPolicy.maxSlots ?? 1;
    const tsPeer = tailscalePeerInfo(host, peers);
    const tsControlOnline = tsPeer.online;
    let lanOnline = false;
    const lanAddr = string(host.route.lan_host);
    const rawPort = host.route.lan_probe_port ?? object(host.route.power_control).lan_probe_port;
    const probePort = typeof rawPort === 'number' && Number.isInteger(rawPort) && rawPort > 0 && rawPort <= 65535 ? rawPort : 22;
    if (!host.isLocal && lanAddr) {
      lanOnline = await tcpProbe(lanAddr, probePort, 750);
    }
    // Guard against stale Tailscale Online=true when a machine just suspended (S3 / Modern Standby):
    // if Tailscale reports Online and provides a Tailscale IP, verify its SSH TCP port actually responds.
    let tsVerifiedOnline = tsControlOnline === true;
    if (!host.isLocal && !lanOnline && tsVerifiedOnline && tsPeer.ip) {
      tsVerifiedOnline = await tcpProbe(tsPeer.ip, probePort, 900);
    }
    const online = host.isLocal || lanOnline || tsVerifiedOnline;
    const channel = host.isLocal ? 'local' : lanOnline ? 'lan' : tsVerifiedOnline ? 'tailscale_or_ssh' : null;
    liveProbesMap[host.id] = {
      online,
      channel,
      tailscale_online: tsVerifiedOnline ? true : (tsControlOnline === null ? null : false),
      probed_at: nowIso,
    };
    const onlineLiveState: 'ready_lan' | 'ready_tailscale' | null = host.isLocal || lanOnline
      ? 'ready_lan'
      : tsVerifiedOnline
        ? 'ready_tailscale'
        : null;
    const wakeCapable = !host.isLocal && (host.powerKind === 'wol' || host.powerKind === 'gcp_instance');
    const baseLiveState: BridgeNodeSnapshot['live_state'] =
      onlineLiveState ?? (wakeCapable ? 'sleeping_wakeable' : 'offline');
    const hwBrief = hardwareBriefs.get(host.id) ?? parseInventoryHardwareBrief({ hardware: host.metadata.hardware });
    return {
      node_id: host.id,
      display_name: summary.display_name,
      site: summary.site,
      network_tier: summary.network_tier,
      live_state: baseLiveState,
      online_live_state: onlineLiveState,
      hardware_summary: summary.labels.join(' · ') || null,
      labels: summary.labels,
      cpu_cores: hwBrief?.cpu_cores ?? null,
      memory_gb: hwBrief?.memory_gb ?? null,
      gpu_summary: hwBrief?.gpu_summary ?? null,
      cpu_model: hwBrief?.cpu_model ?? null,
      active_lease_owner: null,
      max_slots: effectiveMaxSlots,
      used_slots: 0,
      available_slots: effectiveMaxSlots,
      exclusive_node_held: false,
      held_exclusive_tags: [],
      exclusive_tags: slotPolicy.exclusiveTags,
      active_lease_count: 0,
      active_leases: leasesByNode.get(host.id) ?? [],
      wake_capable: wakeCapable,
      sleep_capable: summary.sleep_configured,
      is_local: host.isLocal,
      priority: summary.priority ?? 500,
    };
  }));

  const activeInflight = readInflightRemoteJobs(stateRoot);
  const snapshots = overlayLiveNodeOccupancy(rawSnapshots, activeInflight);

  const liveProbesFile = entries.some((h) => h.source !== 'companion_config')
    ? path.join(resolvedFleetState, 'live_probes.json')
    : undefined;
  const savedSnap = writeFleetNodesToBridgeSnapshot(snapshots, liveProbesFile, liveProbesMap, stateRoot);
  const effectiveNodes = savedSnap?.nodes ?? snapshots;
  matrixBus.updateBridgeNodes(effectiveNodes.map(toMatrixBridgeNodeBrief));
  if (savedSnap) {
    matrixBus.updatePendingQueue(savedSnap.queued_jobs ?? [], savedSnap.remote_queued_jobs ?? 0);
  }
  return effectiveNodes;
}

/**
 * Background reaper for started remote jobs (`remote_job_start` / `remote_repo_run(mode="job")`).
 * Zero network traffic when no in-flight jobs exist.
 */
const activeReaperStateRoots = new Set<string>();
const STALE_UNRESOLVABLE_JOB_TTL_MS = 24 * 60 * 60 * 1000;

function closeUnresolvableInflightJob(
  item: ReturnType<typeof readInflightRemoteJobs>[number],
  reasonExcerpt: string,
  stateRoot?: string,
): void {
  unregisterInflightRemoteJob(item.job_id, stateRoot);
  untrackMatrixBackgroundJob(item.job_id);
  const runId = item.run_id || `rc-job-${item.job_id}`;
  const finishedAt = new Date().toISOString();
  matrixBus.completePane({
    paneId: runId,
    status: 'failed',
    exitCode: null,
    finishedAt,
  });
  recordBridgeDispatchAndNotify(
    {
      run_id: runId,
      origin_node: item.origin_node || os.hostname().split('.')[0] || 'local',
      origin_carrier: item.origin_carrier || 'mcp',
      origin_context: item.origin_context ?? (item.cwd ? cwdBasename(item.cwd) : null),
      executed_on: item.host_id,
      route_channel: item.route_channel ?? null,
      command_summary: item.summary,
      status: 'unknown',
      started_at: item.started_at,
      finished_at: finishedAt,
      duration_ms: Math.max(0, Date.parse(finishedAt) - Date.parse(item.started_at)) || 0,
      exit_code: null,
      woken: Boolean(item.woken),
      fallback: false,
      failure_excerpt: reasonExcerpt,
    },
    { stateRoot, isBackgroundOrRepoJob: true },
  );
}

export async function reapInflightRemoteJobsOnce(stateRoot?: string): Promise<number> {
  const jobs = readInflightRemoteJobs(stateRoot);
  if (!jobs.length) return 0;
  const lockKey = path.resolve(stateRoot || process.env.OPL_BRIDGE_STATE_DIR || '/tmp/opl-gemini-companion');
  if (activeReaperStateRoots.has(lockKey)) return 0;
  activeReaperStateRoots.add(lockKey);
  let reaped = 0;
  try {
    const { hosts } = loadRegistry();
    const nowMs = Date.now();
    for (const item of jobs) {
      if (item.kind === 'exec' || item.kind === 'repo_sync') {
        if (nowMs - Date.parse(item.started_at) > 12 * 60_000) {
          unregisterInflightRemoteJob(item.job_id, stateRoot);
          reaped += 1;
        }
        continue;
      }
      const host = hosts.get(item.host_id);
      if (!host) {
        closeUnresolvableInflightJob(item, '目标主机已从注册表移除或禁用，无法继续回收终态。', stateRoot);
        reaped += 1;
        continue;
      }
      try {
        const raw = await workerJson(host, 'status', { id: item.job_id, tail: 2048 }, 12_000);
        const finalized = await finalizeJobTerminalResponse(host, item.job_id, raw, stateRoot);
        if (finalized.status !== 'running') {
          reaped += 1;
        }
      } catch (err) {
        const msg = err instanceof Error ? err.message : String(err);
        const ageMs = nowMs - Date.parse(item.started_at);
        if (/找不到该远端任务/.test(msg)) {
          closeUnresolvableInflightJob(item, '远端任务目录已被清理，无法确认最终退出码。', stateRoot);
          reaped += 1;
        } else if (Number.isFinite(ageMs) && ageMs > STALE_UNRESOLVABLE_JOB_TTL_MS) {
          closeUnresolvableInflightJob(item, '远端后台任务失联超过 24 小时，已自动收口。', stateRoot);
          reaped += 1;
        }
        // Transient network hiccup within TTL; keep tracking until host responds.
      }
    }
    return reaped;
  } finally {
    activeReaperStateRoots.delete(lockKey);
    if (reaped > 0) {
      scheduleImmediatePendingQueueDrain(stateRoot);
    }
  }
}

export interface DrainPendingQueueSummary {
  claimed: number;
  dispatched: number;
  requeued_busy: number;
  failed: number;
  cancelled_rollbacks: number;
  dispatched_items: Array<{
    queue_id: string;
    host_id: string;
    job_id: string;
    lease_id: string | null;
  }>;
}

const activeQueueDrains = new Map<string, Promise<DrainPendingQueueSummary>>();
const pendingRedrainRoots = new Set<string>();

async function runPendingQueueDrainPass(
  resolvedRoot: string,
  maxDispatches: number,
  summary: DrainPendingQueueSummary,
): Promise<void> {
  if (!fs.existsSync(pendingQueueDbPath(resolvedRoot))) return;
  const excludedQueueIds = new Set<string>();

  while (summary.dispatched < maxDispatches) {
    const claimed = claimNextPendingJob({
      stateRoot: resolvedRoot,
      excludeQueueIds: excludedQueueIds,
    });
    if (!claimed || !claimed.claim_token) break;
    summary.claimed += 1;
    const claimToken = claimed.claim_token;

    try {
      if (pendingDispatchTestHook) {
        await pendingDispatchTestHook(claimed, 'after_claim');
      }
      const { hosts, blacklist } = loadRegistry();
      const dispatchArgs: Fields = {
        ...claimed.payload,
        host: claimed.target_host,
        slots: claimed.slots,
        priority: claimed.priority,
        ...(claimed.exclusive_tags.length > 0 ? { exclusive_tags: claimed.exclusive_tags } : {}),
        ...(claimed.exclusive_node ? { exclusive_node: true } : {}),
        queue_if_busy: false,
      };

      const started =
        claimed.kind === 'remote_repo_job'
          ? await dispatchRemoteRepoRunWithQueue(hosts, dispatchArgs, blacklist, resolvedRoot, true)
          : await dispatchRemoteJobStartWithQueue(hosts, dispatchArgs, blacklist, resolvedRoot, true);

      if (pendingDispatchTestHook) {
        await pendingDispatchTestHook(claimed, 'after_spawn');
      }

      const dispatchedHost = started._internal_host as Host | undefined;
      const dispatchedLease = started._internal_lease_handle as LeaseHandle | undefined;
      const dispatchedHostId = string(started.host_id) || claimed.target_host;
      const dispatchedJobId = string(started.job_id) || '';
      const leaseId = dispatchedLease?.lease_id ?? string(started.lease_id) ?? null;

      const committed = commitClaimedPendingJobDispatched(
        claimed.queue_id,
        claimToken,
        {
          hostId: dispatchedHostId,
          jobId: dispatchedJobId,
          leaseId,
        },
        resolvedRoot,
      );

      if (!committed.committed) {
        summary.cancelled_rollbacks += 1;
        const hostObj = dispatchedHost ?? hosts.get(dispatchedHostId);
        if (hostObj && dispatchedJobId) {
          const killRaw = await workerJson(hostObj, 'kill', { id: dispatchedJobId }, 15_000).catch(
            () => null,
          );
          if (killRaw) {
            await finalizeJobTerminalResponse(hostObj, dispatchedJobId, killRaw, resolvedRoot).catch(
              () => null,
            );
          } else {
            unregisterInflightRemoteJob(dispatchedJobId, resolvedRoot);
            untrackMatrixBackgroundJob(dispatchedJobId);
            if (dispatchedLease) {
              await releaseFleetLease(dispatchedLease).catch(() => false);
            }
          }
        } else if (dispatchedLease) {
          await releaseFleetLease(dispatchedLease).catch(() => false);
        }
        refreshBridgeQueueCount(resolvedRoot);
        continue;
      }

      summary.dispatched += 1;
      summary.dispatched_items.push({
        queue_id: claimed.queue_id,
        host_id: dispatchedHostId,
        job_id: dispatchedJobId,
        lease_id: leaseId,
      });
      refreshBridgeQueueCount(resolvedRoot);
    } catch (err) {
      excludedQueueIds.add(claimed.queue_id);
      if (err instanceof LeaseConflictError) {
        releaseClaimedPendingJobBusy(claimed.queue_id, claimToken, err.waitReason, resolvedRoot);
        summary.requeued_busy += 1;
      } else {
        const msg = err instanceof Error ? err.message : String(err);
        const nonRetryable =
          /高危操作拦截|自定义黑名单|格式无效|必须是|超过目标主机 .* 最大槽位上限|无法分配请求的 .* 共享槽位|没有符合筛选条件的可选远端主机|不支持 runtime/.test(
            msg,
          );
        releaseClaimedPendingJobError(
          claimed.queue_id,
          claimToken,
          {
            error: msg,
            retryable: !nonRetryable,
          },
          resolvedRoot,
        );
        summary.failed += 1;
        refreshBridgeQueueCount(resolvedRoot);
      }
    }
  }
}

export async function drainPendingRemoteQueueOnce(
  stateRoot?: string,
  maxDispatches = 16,
): Promise<DrainPendingQueueSummary> {
  const resolvedRoot = effectiveBridgeStateRoot(stateRoot);
  const existing = activeQueueDrains.get(resolvedRoot);
  if (existing) {
    pendingRedrainRoots.add(resolvedRoot);
    return existing;
  }

  const runLoop = (async (): Promise<DrainPendingQueueSummary> => {
    const summary: DrainPendingQueueSummary = {
      claimed: 0,
      dispatched: 0,
      requeued_busy: 0,
      failed: 0,
      cancelled_rollbacks: 0,
      dispatched_items: [],
    };
    do {
      pendingRedrainRoots.delete(resolvedRoot);
      await runPendingQueueDrainPass(resolvedRoot, maxDispatches, summary);
    } while (pendingRedrainRoots.has(resolvedRoot) && summary.dispatched < maxDispatches);
    return summary;
  })();

  activeQueueDrains.set(resolvedRoot, runLoop);
  try {
    return await runLoop;
  } finally {
    activeQueueDrains.delete(resolvedRoot);
  }
}

export function scheduleImmediatePendingQueueDrain(stateRoot?: string): void {
  const resolvedRoot = effectiveBridgeStateRoot(stateRoot);
  if (!fs.existsSync(pendingQueueDbPath(resolvedRoot))) return;
  if (countActivePendingJobs(resolvedRoot) === 0) return;
  setImmediate(() => {
    void drainPendingRemoteQueueOnce(resolvedRoot).catch(() => {});
  });
}

/**
 * Silent Full Disk Access check via `TCC.db` only (never touches Safari/Messages/Mail
 * or third-party app containers, preventing `kTCCServiceSystemPolicyAppDataDetailed` alerts).
 */
export function hasLocalFullDiskAccess(userHome = home()): boolean {
  if (process.platform !== 'darwin') return false;
  const candidates = [
    '/Library/Application Support/com.apple.TCC/TCC.db',
    path.join(userHome, 'Library/Application Support/com.apple.TCC/TCC.db'),
  ];
  for (const candidate of candidates) {
    try {
      if (!fs.existsSync(candidate)) continue;
      const fd = fs.openSync(candidate, fs.constants.O_RDONLY);
      fs.closeSync(fd);
      return true;
    } catch {
      // keep trying remaining candidates without throwing
    }
  }
  return false;
}

function isCachedFuelEntryStillViable(entry: Fields, nowMs: number): boolean {
  if (entry.error) return false;
  const usage = object(entry.usage);
  const tsIso = parseIsoOrEpochToIso(
    entry.updatedAt ?? entry.generatedAt ?? usage.updatedAt ?? usage.generatedAt,
  );
  if (tsIso !== undefined) {
    const tsMs = Date.parse(tsIso);
    if (Number.isFinite(tsMs) && nowMs - tsMs > 45 * 60_000) {
      return false;
    }
  }

  const container = Object.keys(usage).length > 0 ? usage : entry;
  const resetTimes: number[] = [];
  for (const key of ['primary', 'secondary'] as const) {
    const win = object(container[key]);
    const resetIso = parseIsoOrEpochToIso(
      win.resetsAt ?? win.resets_at ?? win.resetAt ?? win.reset_at,
    );
    if (!resetIso) continue;
    const resetMs = Date.parse(resetIso);
    if (Number.isFinite(resetMs) && resetMs > 86_400_000) {
      resetTimes.push(resetMs);
    }
  }
  if (resetTimes.length > 0 && resetTimes.every((resetMs) => resetMs <= nowMs)) {
    return false;
  }
  return true;
}

export function mergeFuelQuotaEntries(
  freshEntries: Fields[],
  prevEntries: unknown,
  preservePrevWithinTTL: boolean,
  nowMs = Date.now(),
): Fields[] {
  if (!preservePrevWithinTTL || !Array.isArray(prevEntries)) {
    return freshEntries;
  }
  const prevHealthy = new Map<string, Fields>();
  for (const item of prevEntries) {
    const obj = object(item);
    const prov = string(obj.provider);
    if (prov && isCachedFuelEntryStillViable(obj, nowMs)) {
      prevHealthy.set(prov, obj);
    }
  }
  if (prevHealthy.size === 0) return freshEntries;

  const seenProviders = new Set<string>();
  const merged = freshEntries.map((obj) => {
    const prov = string(obj.provider);
    if (prov) seenProviders.add(prov);
    if (prov && obj.error && prevHealthy.has(prov)) {
      return prevHealthy.get(prov)!;
    }
    return obj;
  });

  // Preserve any still-fresh healthy entry (such as `gemini` when `--provider gemini` timed out or returned empty)
  for (const [prov, obj] of prevHealthy.entries()) {
    if (!seenProviders.has(prov)) {
      merged.push(obj);
    }
  }
  return merged;
}

function parseIsoOrEpochToIso(raw: unknown): string | undefined {
  if (typeof raw === 'number' && Number.isFinite(raw) && raw > 0) {
    const ms = raw > 10_000_000_000 ? raw : raw * 1000;
    const d = new Date(ms);
    return Number.isNaN(d.getTime()) ? undefined : d.toISOString();
  }
  if (typeof raw === 'string') {
    const trimmed = raw.trim();
    if (!trimmed) return undefined;
    const d = new Date(trimmed);
    return Number.isNaN(d.getTime()) ? undefined : d.toISOString();
  }
  return undefined;
}

export function extractAntigravityQuotaSidecar(raw: unknown, nowISO = new Date().toISOString()): Fields | null {
  const root = object(raw);
  const responseObj = object(root.response);
  const commandData = object(object(root.command).data);
  const groupsRaw = Array.isArray(responseObj.groups)
    ? responseObj.groups
    : Array.isArray(commandData.groups)
      ? commandData.groups
      : Array.isArray(root.groups)
        ? root.groups
        : null;
  if (!groupsRaw || groupsRaw.length === 0) return null;

  interface ParsedBucket {
    groupName: string;
    bucketID: string;
    cadence: string;
    usedPercent: number;
    resetsAt?: string;
  }

  const buckets: ParsedBucket[] = [];
  for (const rawGroup of groupsRaw) {
    const group = object(rawGroup);
    const groupName = string(group.displayName) || string(group.name) || '';
    const rawBuckets = Array.isArray(group.buckets) ? group.buckets : [];
    for (const item of rawBuckets) {
      const b = object(item);
      const nestedRemaining = object(b.remaining);
      const rawFrac =
        b.remainingFraction ??
        b.remaining_fraction ??
        nestedRemaining.remainingFraction ??
        nestedRemaining.remaining_fraction;
      if (typeof rawFrac !== 'number' || !Number.isFinite(rawFrac)) continue;

      const clampedRemaining = Math.min(1, Math.max(0, rawFrac));
      const usedPercent = Math.min(100, Math.max(0, (1 - clampedRemaining) * 100));
      const bucketID = (string(b.bucketId) || string(b.id) || '').toLowerCase();
      const displayName = string(b.displayName) || string(b.name) || '';
      const rawWindow = (string(b.window) || '').toLowerCase();

      let cadence = rawWindow;
      if (
        rawWindow === '5h' ||
        rawWindow === 'five_hour' ||
        bucketID.includes('5h') ||
        /five hour|5 hour|session/i.test(displayName)
      ) {
        cadence = '5h';
      } else if (
        rawWindow === 'weekly' ||
        rawWindow === '7d' ||
        bucketID.includes('weekly') ||
        /weekly/i.test(displayName)
      ) {
        cadence = 'weekly';
      }

      const resetsAt = parseIsoOrEpochToIso(
        b.resetTime ?? b.reset_time ?? b.resetsAt ?? b.resets_at,
      );
      buckets.push({ groupName, bucketID, cadence, usedPercent, resetsAt });
    }
  }
  if (buckets.length === 0) return null;

  const pickBest = (cadence: string, preferredID: string): ParsedBucket | undefined => {
    const matching = buckets.filter((b) => b.cadence === cadence);
    if (matching.length === 0) return undefined;
    const exact = matching.find((b) => b.bucketID === preferredID);
    if (exact) return exact;
    const geminiPool = matching.filter(
      (b) => /gemini/i.test(b.groupName) || b.bucketID.includes('gemini'),
    );
    const pool = geminiPool.length > 0 ? geminiPool : matching;
    return pool.reduce((best, cur) => (cur.usedPercent > best.usedPercent ? cur : best));
  };

  const fiveHour = pickBest('5h', 'gemini-5h');
  const weekly = pickBest('weekly', 'gemini-weekly');
  if (!fiveHour && !weekly) return null;

  const toWindow = (bucket: ParsedBucket, windowMinutes: number): Fields => ({
    windowMinutes,
    usedPercent: bucket.usedPercent,
    ...(bucket.resetsAt ? { resetsAt: bucket.resetsAt } : {}),
  });

  const out: Fields = {
    schema: 'opl.fleet.fuel.sidecar.v1',
    provider: 'antigravity',
    updatedAt: nowISO,
  };
  if (fiveHour) out.primary = toWindow(fiveHour, 300);
  if (weekly) out.secondary = toWindow(weekly, 10_080);
  return out;
}

export function extractCodexOAuthQuotaSidecar(raw: unknown, nowISO = new Date().toISOString()): Fields | null {
  const root = object(raw);
  if (root.error !== undefined && root.error !== null && root.error !== '') return null;
  const rateLimitRaw = object(root.rate_limit ?? root.rateLimit);
  const rateLimit = Object.keys(rateLimitRaw).length > 0 ? rateLimitRaw : root;
  const nowMs = Date.parse(nowISO);

  const convertWindow = (winRaw: unknown, fallbackMinutes: number): Fields | undefined => {
    const w = object(winRaw);
    const used = w.used_percent ?? w.usedPercent;
    if (typeof used !== 'number' || !Number.isFinite(used)) return undefined;

    const rawSecs = w.limit_window_seconds ?? w.limitWindowSeconds;
    const rawMins = w.window_minutes ?? w.windowMinutes;
    const windowMinutes =
      typeof rawMins === 'number' && Number.isFinite(rawMins) && rawMins > 0
        ? Math.round(rawMins)
        : typeof rawSecs === 'number' && Number.isFinite(rawSecs) && rawSecs > 0
          ? Math.max(1, Math.round(rawSecs / 60))
          : fallbackMinutes;

    let resetsAt = parseIsoOrEpochToIso(w.resets_at ?? w.resetsAt ?? w.reset_at ?? w.resetAt);
    if (!resetsAt) {
      const afterSecs = w.resets_in_seconds ?? w.reset_after_seconds ?? w.resetAfterSeconds;
      if (typeof afterSecs === 'number' && Number.isFinite(afterSecs) && Number.isFinite(nowMs)) {
        resetsAt = new Date(nowMs + afterSecs * 1000).toISOString();
      }
    }

    return {
      windowMinutes,
      usedPercent: Math.min(100, Math.max(0, used)),
      ...(resetsAt ? { resetsAt } : {}),
    };
  };

  const primary = convertWindow(
    rateLimit.primary_window ?? rateLimit.primaryWindow ?? rateLimit.primary,
    300,
  );
  const secondary = convertWindow(
    rateLimit.secondary_window ?? rateLimit.secondaryWindow ?? rateLimit.secondary,
    10_080,
  );
  if (!primary && !secondary) return null;

  const planType = string(root.plan_type) || string(root.planType);
  const out: Fields = {
    schema: 'opl.fleet.fuel.sidecar.v1',
    provider: 'codex',
    updatedAt: nowISO,
  };
  if (planType) out.planType = planType;
  if (primary) out.primary = primary;
  if (secondary) out.secondary = secondary;
  return out;
}

export function parseSafariBinaryCookiesForDomains(
  buf: Buffer,
  domainSuffixes: string[],
  nowEpochSec = Date.now() / 1000,
): string | null {
  if (!Buffer.isBuffer(buf) || buf.length < 8) return null;
  if (buf.subarray(0, 4).toString('ascii') !== 'cook') return null;

  const numPages = buf.readUInt32BE(4);
  if (numPages === 0 || numPages > 4096 || 8 + numPages * 4 > buf.length) return null;

  const normalizedSuffixes = domainSuffixes
    .map((s) => s.trim().toLowerCase().replace(/^\.+/, ''))
    .filter(Boolean);
  if (normalizedSuffixes.length === 0) return null;

  const readCString = (start: number, limit: number): string => {
    if (start < 0 || start >= limit) return '';
    const end = buf.indexOf(0, start);
    const stop = end === -1 || end > limit ? limit : end;
    return buf.subarray(start, stop).toString('utf8');
  };

  const domainMatches = (rawDomain: string): number => {
    const norm = rawDomain.trim().toLowerCase().replace(/^\.+/, '');
    if (!norm || !normalizedSuffixes.includes(norm)) return -1;
    return norm.length;
  };

  const MAC_EPOCH_OFFSET_SEC = 978_307_200;
  const selected = new Map<string, { score: number; createdMac: number; value: string }>();
  let cursor = 8 + numPages * 4;

  for (let p = 0; p < numPages; p += 1) {
    const pageSize = buf.readUInt32BE(8 + p * 4);
    const pageStart = cursor;
    const pageEnd = pageStart + pageSize;
    cursor = pageEnd;
    if (pageSize < 8 || pageEnd > buf.length) return null;

    const numCookies = buf.readUInt32LE(pageStart + 4);
    if (numCookies > 8192 || 8 + numCookies * 4 > pageSize) continue;

    for (let c = 0; c < numCookies; c += 1) {
      const relOffset = buf.readUInt32LE(pageStart + 8 + c * 4);
      const co = pageStart + relOffset;
      if (co < pageStart || co + 56 > pageEnd) continue;

      const cookieSize = buf.readUInt32LE(co);
      const cookieEnd = cookieSize >= 56 && co + cookieSize <= pageEnd ? co + cookieSize : pageEnd;

      const expMac = buf.readDoubleLE(co + 40);
      if (Number.isFinite(expMac) && expMac > 0 && expMac + MAC_EPOCH_OFFSET_SEC < nowEpochSec) {
        continue;
      }
      const rawCreatedMac = buf.readDoubleLE(co + 48);
      const createdMac = Number.isFinite(rawCreatedMac) && rawCreatedMac > 0 ? rawCreatedMac : 0;

      const urlOff = co + buf.readUInt32LE(co + 16);
      const nameOff = co + buf.readUInt32LE(co + 20);
      const rawPathOff = buf.readUInt32LE(co + 24);
      const valueOff = co + buf.readUInt32LE(co + 28);

      const domain = readCString(urlOff, cookieEnd);
      const score = domainMatches(domain);
      if (score < 0) continue;

      const cookiePath =
        rawPathOff >= 56 && co + rawPathOff < cookieEnd
          ? readCString(co + rawPathOff, cookieEnd).trim()
          : '';
      if (
        cookiePath &&
        cookiePath !== '/' &&
        !cookiePath.startsWith('/_') &&
        !cookiePath.startsWith('/usage')
      ) {
        continue;
      }

      const name = readCString(nameOff, cookieEnd).trim();
      const value = readCString(valueOff, cookieEnd);
      if (!name || /[\r\n;=]/.test(name) || /[\r\n;]/.test(value)) continue;

      const prev = selected.get(name);
      if (!prev || score > prev.score || (score === prev.score && createdMac >= prev.createdMac)) {
        selected.set(name, { score, createdMac, value });
      }
    }
  }

  if (!selected.has('__Secure-1PSID') && !selected.has('SID')) {
    return null;
  }

  return Array.from(selected.entries())
    .map(([name, entry]) => `${name}=${entry.value}`)
    .join('; ');
}

function isLocalPidAlive(pid: number): boolean {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return (err as NodeJS.ErrnoException)?.code === 'EPERM';
  }
}

function writeFuelSidecarAtomically(cacheDir: string, fileName: string, payload: unknown): boolean {
  try {
    fs.mkdirSync(cacheDir, { recursive: true, mode: 0o700 });
    try {
      fs.chmodSync(cacheDir, 0o700);
    } catch {
      // ignore on restricted filesystems
    }
    const targetPath = path.join(cacheDir, fileName);
    const tmpPath = path.join(
      cacheDir,
      `.${fileName}.${process.pid}.${randomBytes(4).toString('hex')}.tmp`,
    );
    fs.writeFileSync(tmpPath, JSON.stringify(payload), { mode: 0o600 });
    fs.renameSync(tmpPath, targetPath);
    return true;
  } catch {
    return false;
  }
}

function queryLoopbackQuotaJson(
  scheme: 'http' | 'https',
  port: number,
  csrfToken: string | undefined,
  timeoutMs = 2000,
): Promise<unknown> {
  return new Promise((resolve) => {
    const body = JSON.stringify({
      metadata: { ideName: 'antigravity', extensionName: 'antigravity', locale: 'en' },
    });
    const headers: Record<string, string | number> = {
      'Content-Type': 'application/json',
      'Connect-Protocol-Version': '1',
      'Content-Length': Buffer.byteLength(body),
    };
    if (csrfToken) headers['X-Codeium-Csrf-Token'] = csrfToken;

    const req =
      scheme === 'https'
        ? https.request(
            {
              host: '127.0.0.1',
              port,
              path: '/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary',
              method: 'POST',
              headers,
              rejectUnauthorized: false,
              timeout: timeoutMs,
            },
            handleResponse,
          )
        : http.request(
            {
              host: '127.0.0.1',
              port,
              path: '/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary',
              method: 'POST',
              headers,
              timeout: timeoutMs,
            },
            handleResponse,
          );

    function handleResponse(res: http.IncomingMessage) {
      const chunks: Buffer[] = [];
      let total = 0;
      res.on('data', (chunk: Buffer) => {
        total += chunk.length;
        if (total <= 1024 * 1024) chunks.push(chunk);
      });
      res.on('end', () => {
        if (!res.statusCode || res.statusCode < 200 || res.statusCode >= 300) {
          resolve(null);
          return;
        }
        try {
          resolve(JSON.parse(Buffer.concat(chunks).toString('utf8')));
        } catch {
          resolve(null);
        }
      });
      res.on('error', () => resolve(null));
    }

    req.on('timeout', () => {
      req.destroy();
      resolve(null);
    });
    req.on('error', () => resolve(null));
    req.end(body);
  });
}

async function syncAntigravityNativeSidecar(userHome: string, cacheDir: string): Promise<boolean> {
  const daemonDirs = [
    path.join(userHome, '.gemini/antigravity/daemon'),
    path.join(userHome, '.gemini/antigravity-ide/daemon'),
  ];
  const hubEntries: Array<{ filePath: string; mtimeMs: number }> = [];
  for (const dir of daemonDirs) {
    try {
      for (const name of fs.readdirSync(dir)) {
        if (!name.startsWith('hub_') || !name.endsWith('.json')) continue;
        const filePath = path.join(dir, name);
        const st = fs.statSync(filePath);
        if (st.isFile() && st.size <= 65_536) {
          hubEntries.push({ filePath, mtimeMs: st.mtimeMs });
        }
      }
    } catch {
      // directory absent
    }
  }
  hubEntries.sort((a, b) => b.mtimeMs - a.mtimeMs);

  const nowISO = new Date().toISOString();
  for (const entry of hubEntries.slice(0, 4)) {
    try {
      const meta = object(JSON.parse(fs.readFileSync(entry.filePath, 'utf8')));
      const pid = typeof meta.pid === 'number' ? meta.pid : -1;
      if (!isLocalPidAlive(pid)) continue;
      const csrf = string(meta.csrfToken);
      const attempts: Array<{ scheme: 'https' | 'http'; port: number }> = [];
      if (typeof meta.httpsPort === 'number' && meta.httpsPort >= 1 && meta.httpsPort <= 65_535) {
        attempts.push({ scheme: 'https', port: meta.httpsPort });
      }
      if (typeof meta.httpPort === 'number' && meta.httpPort >= 1 && meta.httpPort <= 65_535) {
        attempts.push({ scheme: 'http', port: meta.httpPort });
      }
      for (const target of attempts) {
        const raw = await queryLoopbackQuotaJson(target.scheme, target.port, csrf);
        const sidecar = raw ? extractAntigravityQuotaSidecar(raw, nowISO) : null;
        if (sidecar && writeFuelSidecarAtomically(cacheDir, 'antigravity.json', sidecar)) {
          return true;
        }
      }
    } catch {
      // try next hub candidate
    }
  }

  const agyCandidates = [
    path.join(userHome, '.local/bin/agy'),
    '/opt/homebrew/bin/agy',
    '/usr/local/bin/agy',
    '/Applications/Antigravity.app/Contents/Resources/app/bin/agy',
  ];
  let agyBin: string | undefined;
  for (const candidate of agyCandidates) {
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      if (fs.statSync(candidate).isFile()) {
        agyBin = candidate;
        break;
      }
    } catch {
      // try next
    }
  }
  if (!agyBin) return false;

  const res = await run(
    agyBin,
    ['usage', '--json'],
    8_000,
    1024 * 1024,
    undefined,
    { ...commandEnv(), HOME: userHome, AGY_CLI_DISABLE_AUTO_UPDATE: 'true' },
    userHome,
  ).catch(() => null);
  if (!res || res.code !== 0 || res.timedOut || res.stdoutTruncated || !res.stdout.length) {
    return false;
  }
  try {
    const parsed = JSON.parse(res.stdout.toString('utf8'));
    const sidecar = extractAntigravityQuotaSidecar(parsed, new Date().toISOString());
    return sidecar ? writeFuelSidecarAtomically(cacheDir, 'antigravity.json', sidecar) : false;
  } catch {
    return false;
  }
}

async function syncCodexOAuthNativeSidecar(userHome: string, cacheDir: string): Promise<boolean> {
  const authPath = path.join(userHome, '.codex/auth.json');
  let accessToken: string | undefined;
  let accountId: string | undefined;
  try {
    const st = fs.statSync(authPath);
    if (!st.isFile() || st.size > 262_144) return false;
    const auth = object(JSON.parse(fs.readFileSync(authPath, 'utf8')));
    const tokens = object(auth.tokens);
    accessToken = string(tokens.access_token);
    accountId = string(tokens.account_id);
  } catch {
    return false;
  }
  if (!accessToken) return false;

  try {
    const headers: Record<string, string> = {
      Authorization: `Bearer ${accessToken}`,
      Accept: 'application/json',
      'User-Agent': 'codex-cli',
    };
    if (accountId) headers['ChatGPT-Account-Id'] = accountId;

    const resp = await fetch('https://chatgpt.com/backend-api/wham/usage', {
      method: 'GET',
      headers,
      signal: AbortSignal.timeout(8_000),
    });
    if (!resp.ok) return false;
    const raw = await resp.json();
    const sidecar = extractCodexOAuthQuotaSidecar(raw, new Date().toISOString());
    return sidecar ? writeFuelSidecarAtomically(cacheDir, 'codex.json', sidecar) : false;
  } catch {
    return false;
  }
}

export const GEMINI_WEB_GRAPHQL_QUERY_SIGNATURE =
  '2/5lDNmBrHIZkSoin7wYb4bP/STTnKMgWgTsrorauoKeg=';

export const GEMINI_WEB_GRAPHQL_VARIABLES = {
  includeUsageLimits: true,
  g1Request: { entrypoints: ['GEMINI_USAGE_SETTINGS_UPGRADE_BANNER'] },
  workspaceRequest: { recommendationsForSurfaceRequests: [] },
} as const;

export type GeminiWebGraphQLParseResult =
  | { status: 'ok'; payload: Fields }
  | { status: 'retry_next_account' }
  | { status: 'signed_out' }
  | { status: 'invalid' };

function extractBalancedJsonValues(raw: string): unknown[] {
  const values: unknown[] = [];
  const len = raw.length;
  let i = 0;
  while (i < len) {
    const ch = raw[i];
    if (ch !== '{' && ch !== '[') {
      i += 1;
      continue;
    }
    let depth = 0;
    let inString = false;
    let escaped = false;
    let end = -1;
    for (let j = i; j < len; j += 1) {
      const c = raw[j];
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (c === '\\') {
          escaped = true;
        } else if (c === '"') {
          inString = false;
        }
        continue;
      }
      if (c === '"') {
        inString = true;
      } else if (c === '{' || c === '[') {
        depth += 1;
      } else if (c === '}' || c === ']') {
        depth -= 1;
        if (depth === 0) {
          end = j + 1;
          break;
        }
      }
    }
    if (end === -1) break;
    try {
      values.push(JSON.parse(raw.slice(i, end)));
      i = end;
    } catch {
      i += 1;
    }
  }
  return values;
}

function extractGeminiGraphQLChunks(bodyText: string): Fields[] {
  const cleaned = bodyText.trim().replace(/^\)\]\}'\s*/, '');
  if (!cleaned) return [];

  const topValues: unknown[] = [];
  try {
    topValues.push(JSON.parse(cleaned));
  } catch {
    const strippedFrames = cleaned.replace(/(?:^|\r?\n)\)\]\}'\s*/g, '\n');
    topValues.push(...extractBalancedJsonValues(strippedFrames));
  }

  const chunks: Fields[] = [];
  const pushChunk = (candidate: unknown) => {
    if (!candidate || typeof candidate !== 'object' || Array.isArray(candidate)) return;
    const obj = candidate as Fields;
    chunks.push(obj);
    if (Array.isArray(obj.incremental)) {
      for (const inc of obj.incremental) {
        if (inc && typeof inc === 'object' && !Array.isArray(inc)) {
          chunks.push(inc as Fields);
        }
      }
    }
  };

  for (const val of topValues) {
    if (Array.isArray(val)) {
      for (const item of val) pushChunk(item);
    } else {
      pushChunk(val);
    }
  }
  return chunks;
}

function normalizeGeminiPoolType(pool: Fields): string {
  return (
    string(pool.poolType) ||
    string(pool.pool_type) ||
    string(pool.budgetPoolType) ||
    string(pool.budget_pool_type) ||
    string(pool.type) ||
    ''
  ).toUpperCase();
}

function extractGeminiPoolUsedPercent(pool: Fields): number | undefined {
  const directPct = pool.usedPercent ?? pool.used_percent;
  const fracOrPct = pool.percentageUsed ?? pool.pct_used;
  if (typeof directPct === 'number' && Number.isFinite(directPct) && directPct >= 0) {
    return Math.min(100, Math.max(0, directPct));
  }
  if (typeof fracOrPct === 'number' && Number.isFinite(fracOrPct) && fracOrPct >= 0) {
    const scaled = fracOrPct <= 1.0 ? fracOrPct * 100 : fracOrPct;
    return Math.min(100, Math.max(0, scaled));
  }
  return undefined;
}

function collectGeminiUsagePoolsFromData(
  node: unknown,
  sink: Fields[],
  depth = 0,
): void {
  if (!node || typeof node !== 'object' || Array.isArray(node) || depth > 8) return;
  const obj = node as Fields;
  if (Object.hasOwn(obj, 'getUsageInfo')) {
    const rawUsage = obj.getUsageInfo;
    if (rawUsage && typeof rawUsage === 'object' && !Array.isArray(rawUsage)) {
      const rawPools = (rawUsage as Fields).pools;
      if (Array.isArray(rawPools)) {
        for (const item of rawPools) {
          if (item && typeof item === 'object' && !Array.isArray(item)) {
            sink.push(item as Fields);
          }
        }
      }
    }
  }
  for (const [key, child] of Object.entries(obj)) {
    if (key === 'pools' || key === 'errors') continue;
    if (child && typeof child === 'object' && !Array.isArray(child)) {
      collectGeminiUsagePoolsFromData(child, sink, depth + 1);
    }
  }
}

export function parseGeminiWebGraphQLResponse(
  bodyText: string,
  nowISO = new Date().toISOString(),
): GeminiWebGraphQLParseResult {
  const chunks = extractGeminiGraphQLChunks(bodyText);
  if (chunks.length === 0) return { status: 'invalid' };

  const viewerChunks = chunks.filter((item) => Object.hasOwn(object(item.data), 'viewer'));
  const hasDeferredViewerPath = chunks.some(
    (item) => Array.isArray(item.path) && item.path[0] === 'viewer',
  );
  if (viewerChunks.length === 0 && !hasDeferredViewerPath) {
    return { status: 'invalid' };
  }

  const viewers: Fields[] = [];
  for (const vc of viewerChunks) {
    const rawViewer = object(vc.data).viewer;
    if (rawViewer === null) {
      return { status: 'signed_out' };
    }
    if (!rawViewer || typeof rawViewer !== 'object' || Array.isArray(rawViewer)) {
      return { status: 'invalid' };
    }
    viewers.push(rawViewer as Fields);
  }

  const rawPools: Fields[] = [];
  for (const chunk of chunks) {
    const dataObj = object(chunk.data);
    collectGeminiUsagePoolsFromData(dataObj, rawPools);
    if (
      Array.isArray(chunk.path) &&
      chunk.path.some((seg) => seg === 'getUsageInfo') &&
      Array.isArray(dataObj.pools)
    ) {
      for (const item of dataObj.pools) {
        if (item && typeof item === 'object' && !Array.isArray(item)) {
          rawPools.push(item as Fields);
        }
      }
    }
  }

  const pools: Fields[] = [];
  const seenTypedPools = new Set<string>();
  for (const pool of rawPools) {
    const normType = normalizeGeminiPoolType(pool);
    const hasPct = extractGeminiPoolUsedPercent(pool) !== undefined;
    if (normType && hasPct) {
      if (seenTypedPools.has(normType)) continue;
      seenTypedPools.add(normType);
    }
    pools.push(pool);
  }

  const convertPoolWindow = (
    targetTokens: string[],
    windowMinutes: number,
  ): Fields | undefined => {
    const matched = pools.find((pool) => {
      const rawType = normalizeGeminiPoolType(pool);
      return targetTokens.some((tok) => rawType === tok || rawType.includes(tok));
    });
    if (!matched) return undefined;

    const usedPercent = extractGeminiPoolUsedPercent(matched);
    if (usedPercent === undefined) return undefined;

    const gxu = object(matched.gxu);
    const resetsAt = parseIsoOrEpochToIso(
      gxu.windowRefreshesAt ??
        gxu.window_refreshes_at ??
        matched.windowRefreshesAt ??
        matched.window_refreshes_at ??
        matched.resetsAt ??
        matched.resets_at,
    );
    return {
      windowMinutes,
      usedPercent,
      ...(resetsAt ? { resetsAt } : {}),
    };
  };

  const primary = convertPoolWindow(['GXU_FIVE_HOURLY', '5H'], 300);
  const secondary = convertPoolWindow(['GXU_WEEKLY', 'WEEKLY'], 10_080);
  if (primary || secondary) {
    const payload: Fields = {
      schema: 'opl.fleet.fuel.sidecar.v1',
      provider: 'gemini_app',
      updatedAt: nowISO,
      pools,
    };
    if (primary) payload.primary = primary;
    if (secondary) payload.secondary = secondary;
    return { status: 'ok', payload };
  }

  const usageErrors: Fields[] = [];
  for (const chunk of chunks) {
    if (!Array.isArray(chunk.errors)) continue;
    for (const rawErr of chunk.errors) {
      const err = object(rawErr);
      if (Array.isArray(err.path) && err.path.some((seg) => seg === 'getUsageInfo')) {
        usageErrors.push(err);
      }
    }
  }
  if (
    usageErrors.length > 0 &&
    usageErrors.every((err) => {
      const code = object(object(err.extensions).status).code;
      return code === 7 || code === 16;
    })
  ) {
    return { status: 'retry_next_account' };
  }

  if (
    viewers.length > 0 &&
    viewers.every(
      (v) =>
        Object.hasOwn(v, 'if_can_see_usage_limits') &&
        v.if_can_see_usage_limits === null &&
        !Object.hasOwn(v, 'rpcs'),
    )
  ) {
    return { status: 'retry_next_account' };
  }

  return { status: 'invalid' };
}

const GEMINI_APP_SIDECAR_FRESH_WINDOW_MS = 150_000;
const GEMINI_APP_RATE_LIMIT_BACKOFF_MS = 15 * 60_000;
const GEMINI_APP_TRANSIENT_BACKOFF_MS = 5 * 60_000;
const geminiAppBackoffByCacheDir = new Map<
  string,
  { untilMs: number; sourceFingerprint: string }
>();

export function resetGeminiAppBackoffForTests(cacheDir?: string): void {
  if (cacheDir) {
    geminiAppBackoffByCacheDir.delete(cacheDir);
  } else {
    geminiAppBackoffByCacheDir.clear();
  }
}

function resolveGeminiAppCookieFingerprint(userHome: string, fdaGranted: boolean): string {
  const explicitHeaderFile = process.env.OPL_GEMINI_APP_HEADER_FILE?.trim();
  const headerPath =
    explicitHeaderFile || path.join(userHome, '.config/opl-fleet/gemini-app-header.txt');
  try {
    const st = fs.statSync(headerPath);
    if (st.isFile() && st.size > 0) {
      return `header:${st.mtimeMs}:${st.size}`;
    }
  } catch {
    // optional header file absent
  }

  if (fdaGranted) {
    const safariCookiesPath = path.join(
      userHome,
      'Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies',
    );
    try {
      const st = fs.statSync(safariCookiesPath);
      if (st.isFile() && st.size > 0 && st.size <= 16 * 1024 * 1024) {
        return `safari:${st.mtimeMs}:${st.size}`;
      }
    } catch {
      // ignore missing/unreadable Safari cookies
    }
  }
  return 'none';
}

export interface RefreshFuelQuotaOptions {
  force?: boolean;
}

async function syncGeminiAppNativeSidecar(
  userHome: string,
  cacheDir: string,
  fdaGranted: boolean,
  options?: RefreshFuelQuotaOptions,
): Promise<boolean> {
  const force = options?.force === true;
  const nowMs = Date.now();
  const sourceFingerprint = resolveGeminiAppCookieFingerprint(userHome, fdaGranted);
  const existingBackoff = geminiAppBackoffByCacheDir.get(cacheDir);
  if (existingBackoff) {
    if (!force && existingBackoff.sourceFingerprint === sourceFingerprint && nowMs < existingBackoff.untilMs) {
      return false;
    }
    geminiAppBackoffByCacheDir.delete(cacheDir);
  }

  const sidecarFile = path.join(cacheDir, 'gemini_app.json');
  if (!force) {
    try {
      const existingStat = fs.statSync(sidecarFile);
      const ageMs = nowMs - existingStat.mtimeMs;
      if (
        existingStat.isFile() &&
        existingStat.size > 0 &&
        ageMs >= -5_000 &&
        ageMs < GEMINI_APP_SIDECAR_FRESH_WINDOW_MS
      ) {
        return true;
      }
    } catch {
      // sidecar absent; proceed to fetch
    }
  }

  const setBackoff = (ms: number): false => {
    geminiAppBackoffByCacheDir.set(cacheDir, {
      untilMs: Date.now() + ms,
      sourceFingerprint,
    });
    return false;
  };

  const explicitHeaderFile = process.env.OPL_GEMINI_APP_HEADER_FILE?.trim();
  const headerPath = explicitHeaderFile || path.join(userHome, '.config/opl-fleet/gemini-app-header.txt');
  let cookieHeader: string | null = null;
  try {
    if (fs.existsSync(headerPath) && fs.statSync(headerPath).isFile()) {
      const text = fs.readFileSync(headerPath, 'utf8').trim();
      if (text) cookieHeader = text;
    }
  } catch {
    // ignore unreadable optional header file
  }

  if (!cookieHeader && fdaGranted) {
    const safariCookiesPath = path.join(
      userHome,
      'Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies',
    );
    try {
      const st = fs.statSync(safariCookiesPath);
      if (st.isFile() && st.size <= 16 * 1024 * 1024) {
        cookieHeader = parseSafariBinaryCookiesForDomains(
          fs.readFileSync(safariCookiesPath),
          ['google.com', 'gemini.google.com'],
        );
        if (!cookieHeader) {
          console.error('[fuel-sync] gemini_app: no_safari_google_session');
        }
      }
    } catch (err) {
      const code = (err as NodeJS.ErrnoException)?.code;
      if (code && code !== 'ENOENT') {
        console.error(`[fuel-sync] gemini_app: safari_read_${code}`);
      }
    }
  }
  if (!cookieHeader) return false;

  const queryString = new URLSearchParams({
    query_signature: GEMINI_WEB_GRAPHQL_QUERY_SIGNATURE,
    variables: JSON.stringify(GEMINI_WEB_GRAPHQL_VARIABLES),
  }).toString();

  for (const prefix of ['', '/u/1', '/u/2', '/u/3']) {
    const url = `https://gemini.google.com${prefix}/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery?${queryString}`;
    try {
      const resp = await fetch(url, {
        method: 'GET',
        redirect: 'manual',
        headers: {
          Cookie: cookieHeader,
          Accept: 'application/json',
          Origin: 'https://gemini.google.com',
          Referer: 'https://gemini.google.com/usage',
          'User-Agent':
            'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15',
        },
        signal: AbortSignal.timeout(10_000),
      });

      if (resp.status >= 300 && resp.status < 400) {
        const location = resp.headers.get('location') || '';
        if (/^https:\/\/(?:www\.)?google\.com\/sorry(?:\/|[?#]|$)/i.test(location)) {
          console.error('[fuel-sync] gemini_app: verification_required');
          return setBackoff(GEMINI_APP_RATE_LIMIT_BACKOFF_MS);
        }
        if (/^https:\/\/accounts\.google\.com(?:\/|$)/i.test(location)) {
          console.error('[fuel-sync] gemini_app: signed_out_redirect');
          return setBackoff(GEMINI_APP_TRANSIENT_BACKOFF_MS);
        }
        console.error(`[fuel-sync] gemini_app: http_${resp.status}`);
        return setBackoff(GEMINI_APP_TRANSIENT_BACKOFF_MS);
      }

      if (resp.status === 429) {
        console.error('[fuel-sync] gemini_app: http_429');
        return setBackoff(GEMINI_APP_RATE_LIMIT_BACKOFF_MS);
      }

      if (resp.status === 401 || resp.status === 403 || resp.status !== 200) {
        console.error(`[fuel-sync] gemini_app: http_${resp.status}`);
        return setBackoff(GEMINI_APP_TRANSIENT_BACKOFF_MS);
      }

      const body = await resp.text();
      if (body.trimStart().startsWith('<')) {
        console.error('[fuel-sync] gemini_app: html_login_page');
        return setBackoff(GEMINI_APP_TRANSIENT_BACKOFF_MS);
      }

      const result = parseGeminiWebGraphQLResponse(body);
      if (result.status === 'ok') {
        geminiAppBackoffByCacheDir.delete(cacheDir);
        return writeFuelSidecarAtomically(cacheDir, 'gemini_app.json', result.payload);
      }
      if (result.status === 'retry_next_account') {
        continue;
      }
      if (result.status === 'signed_out') {
        console.error('[fuel-sync] gemini_app: viewer_null');
        return setBackoff(GEMINI_APP_TRANSIENT_BACKOFF_MS);
      }
      console.error('[fuel-sync] gemini_app: no_pools');
      return setBackoff(GEMINI_APP_TRANSIENT_BACKOFF_MS);
    } catch (err) {
      console.error(`[fuel-sync] gemini_app: fetch_${(err as Error)?.name || 'error'}`);
      return setBackoff(GEMINI_APP_TRANSIENT_BACKOFF_MS);
    }
  }

  console.error('[fuel-sync] gemini_app: retry_exhausted');
  return setBackoff(GEMINI_APP_TRANSIENT_BACKOFF_MS);
}

/**
 * Fail-open background sync for `~/.local/state/opl-fleet/fuel-plugins/{antigravity,codex,gemini_app}.json`
 * (native protocol collectors first, with optional `codexbar` cache merge fallback).
 */
export async function refreshFuelQuotaCacheOnce(
  userHome = home(),
  options?: RefreshFuelQuotaOptions,
): Promise<boolean> {
  const cacheDir = path.join(userHome, '.local/state/opl-fleet/fuel-plugins');
  const fdaGranted = hasLocalFullDiskAccess(userHome);

  const [agyOk, codexOk, geminiOk] = await Promise.all([
    syncAntigravityNativeSidecar(userHome, cacheDir).catch(() => false),
    syncCodexOAuthNativeSidecar(userHome, cacheDir).catch(() => false),
    syncGeminiAppNativeSidecar(userHome, cacheDir, fdaGranted, options).catch(() => false),
  ]);

  const nativeSucceeded = new Set<string>();
  if (agyOk) nativeSucceeded.add('antigravity');
  if (codexOk) nativeSucceeded.add('codex');
  if (geminiOk) nativeSucceeded.add('gemini_app');

  const candidates = [
    '/opt/homebrew/bin/codexbar',
    '/usr/local/bin/codexbar',
    path.join(userHome, '.local/bin/codexbar'),
    '/Applications/CodexBar.app/Contents/Helpers/CodexBarCLI',
  ];
  let codexbarBin: string | undefined;
  for (const candidate of candidates) {
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      if (fs.statSync(candidate).isFile()) {
        codexbarBin = candidate;
        break;
      }
    } catch {
      // try next candidate
    }
  }
  if (!codexbarBin) {
    return nativeSucceeded.size > 0;
  }

  const providers: string[] = [];
  if (!nativeSucceeded.has('codex')) providers.push('codex');
  if (!nativeSucceeded.has('antigravity')) providers.push('antigravity');
  if (fdaGranted && !nativeSucceeded.has('gemini_app')) providers.push('gemini');
  if (providers.length === 0) {
    return nativeSucceeded.size > 0;
  }

  const freshEntries: Fields[] = [];
  for (const provider of providers) {
    const timeoutMs = provider === 'gemini' ? 22_000 : 12_000;
    const res = await run(
      codexbarBin,
      ['usage', '--format', 'json', '--provider', provider],
      timeoutMs,
      2 * 1024 * 1024,
      undefined,
      { ...commandEnv(), HOME: userHome, AGY_CLI_DISABLE_AUTO_UPDATE: 'true' },
      userHome,
    ).catch(() => null);
    if (!res || res.stdoutTruncated || !res.stdout.length) continue;

    try {
      const parsed = JSON.parse(res.stdout.toString('utf8'));
      if (Array.isArray(parsed)) {
        for (const item of parsed) {
          const obj = object(item);
          if (Object.keys(obj).length) freshEntries.push(obj);
        }
      } else {
        const obj = object(parsed);
        if (Object.keys(obj).length) freshEntries.push(obj);
      }
    } catch {
      // ignore invalid provider JSON output
    }
  }
  if (freshEntries.length === 0) {
    return nativeSucceeded.size > 0;
  }

  const cachePath = path.join(cacheDir, '.codexbar-cli-cache.json');
  let mergedEntries = freshEntries;
  try {
    const st = fs.statSync(cachePath);
    const withinTTL = Date.now() - st.mtimeMs < 45 * 60 * 1000;
    if (withinTTL) {
      const prev = JSON.parse(fs.readFileSync(cachePath, 'utf8'));
      mergedEntries = mergeFuelQuotaEntries(freshEntries, prev, true);
    }
  } catch {
    // ignore missing or unreadable prior cache
  }

  const codexbarWritten = writeFuelSidecarAtomically(cacheDir, '.codexbar-cli-cache.json', mergedEntries);
  return nativeSucceeded.size > 0 || codexbarWritten;
}

const CANONICAL_NODE_ID = /^[a-z0-9][a-z0-9._-]{0,62}$/;

function renameKeyPreservingOrder(source: Fields, oldKey: string, newKey: string, nextValue?: unknown): Fields {
  const out: Fields = {};
  for (const [key, val] of Object.entries(source)) {
    if (key === oldKey) {
      out[newKey] = nextValue === undefined ? val : nextValue;
    } else {
      out[key] = val;
    }
  }
  return out;
}

function atomicWriteJsonFormatted(targetPath: string, data: unknown, defaultMode: number): void {
  let mode = defaultMode;
  try {
    mode = fs.statSync(targetPath).mode & 0o777;
  } catch {
    // use defaultMode for newly created file
  }
  fs.mkdirSync(path.dirname(targetPath), { recursive: true });
  const tmpPath = `${targetPath}.tmp.${process.pid}.${randomBytes(4).toString('hex')}`;
  fs.writeFileSync(tmpPath, JSON.stringify(data, null, 2) + '\n', { mode });
  try {
    fs.chmodSync(tmpPath, mode);
  } catch {
    // ignore chmod failures on restricted filesystems
  }
  fs.renameSync(tmpPath, targetPath);
}

export interface UpdateFleetNodeIdentityResult {
  node_id: string;
  previous_node_id: string;
  display_name: string;
  renamed_id: boolean;
  updated_files: string[];
}

/**
 * Tailscale-style atomic node identity editor (`display_name` + canonical `node_id`).
 * Synchronizes local Fleet SSOT (`nodes.json`, `fleet.json`, `development-environment.json`,
 * `workspace-profiles.json`), local SSH routing (`routes.json`), `config.json` overrides,
 * and `inventory.json`, then refreshes the Bridge snapshot immediately.
 */
export async function updateFleetNodeIdentity(
  rawArgs: unknown,
  stateRoot?: string,
): Promise<UpdateFleetNodeIdentityResult> {
  const args = object(rawArgs);
  const oldId = string(args.node_id)?.trim() ?? '';
  if (!oldId || !HOST_ID.test(oldId) || isIP(oldId)) {
    throw new Error('原节点 ID 无效。');
  }
  const requestedIdRaw = string(args.new_node_id)?.trim();
  const newId = requestedIdRaw ? requestedIdRaw.toLowerCase() : oldId;
  if (!CANONICAL_NODE_ID.test(newId) || isIP(newId)) {
    throw new Error('新节点 ID 需以小写字母或数字开头，仅含 a-z、0-9、.、_、-（最长 63 位且非 IP）。');
  }

  let cleanDisplayName: string | undefined;
  if (args.display_name !== undefined) {
    const rawName = string(args.display_name)?.replace(/[\u0000-\u001F\u007F]/g, '').trim() ?? '';
    if (!rawName || rawName.length > 64) {
      throw new Error('显示名称不能为空，且长度不能超过 64 个字符。');
    }
    cleanDisplayName = rawName;
  }

  const { pointer, routes: routesPath, stateRoot: explicitFleetState } = fleetPaths();
  const instanceRaw = string(readObject(pointer).path);
  const instanceDir = instanceRaw ? expandHome(instanceRaw) : undefined;
  const nodesPath = instanceDir ? path.join(instanceDir, 'fleet', 'nodes.json') : undefined;
  const configPath = getCompanionConfigPath();

  const nodesDoc = nodesPath && fs.existsSync(nodesPath) ? readObject(nodesPath) : null;
  const nodesMap = nodesDoc ? object(nodesDoc.nodes) : {};
  const routesDoc = fs.existsSync(routesPath) ? readObject(routesPath) : null;
  const routesMap = routesDoc ? object(routesDoc.routes) : {};
  const configDoc = fs.existsSync(configPath) ? readObject(configPath) : null;
  const remoteHostsMap = configDoc ? object(configDoc.remote_hosts) : {};

  const inNodes = Object.hasOwn(nodesMap, oldId);
  const inConfig = Object.hasOwn(remoteHostsMap, oldId);
  if (!inNodes && !inConfig) {
    throw new Error(`未找到节点 ${oldId}。`);
  }

  const renamedId = newId !== oldId;
  if (renamedId) {
    if (Object.hasOwn(nodesMap, newId) || Object.hasOwn(routesMap, newId) || Object.hasOwn(remoteHostsMap, newId)) {
      throw new Error(`目标节点 ID "${newId}" 已存在，请避免重名冲突。`);
    }
    const executable = fleetExecutable();
    if (executable && inNodes) {
      const leaseRes = await run(executable, [...fleetBaseArgs(), 'lease', 'show'], 4000, 65_536, undefined, {
        ...commandEnv(),
        PYTHONDONTWRITEBYTECODE: '1',
      }).catch(() => null);
      if (leaseRes && leaseRes.code === 0) {
        const parsed = parseObject(leaseRes.stdout.toString());
        const hasActiveLease = Array.isArray(parsed.leases) && parsed.leases.some((item) => {
          const l = object(item);
          return string(l.node_id) === oldId && (l.state === 'active' || l.state === 'leased');
        });
        if (hasActiveLease) {
          throw new Error('该节点当前存在活动租约，请等待任务释放后再修改节点 ID。');
        }
      }
    }
  }

  const currentDisplay =
    string(object(nodesMap[oldId]).display_name) ||
    string(object(remoteHostsMap[oldId]).display_name) ||
    oldId;
  const finalDisplayName = cleanDisplayName ?? currentDisplay;
  const updatedFiles: string[] = [];

  // 1. Update ${instance}/fleet/nodes.json
  if (nodesPath && nodesDoc && inNodes) {
    const nextNodeEntry: Fields = {
      ...object(nodesMap[oldId]),
      display_name: finalDisplayName,
    };
    const nextDoc: Fields = {
      ...nodesDoc,
      nodes: renameKeyPreservingOrder(nodesMap, oldId, newId, nextNodeEntry),
    };
    if (renamedId) {
      if (nextDoc.flagship_node_id === oldId) {
        nextDoc.flagship_node_id = newId;
      }
      if (Array.isArray(nextDoc.desired_unregistered)) {
        nextDoc.desired_unregistered = nextDoc.desired_unregistered.map((id) => (id === oldId ? newId : id));
      }
      if (nextDoc.runner_roles && typeof nextDoc.runner_roles === 'object' && !Array.isArray(nextDoc.runner_roles)) {
        const nextRoles: Fields = {};
        for (const [role, arr] of Object.entries(object(nextDoc.runner_roles))) {
          nextRoles[role] = Array.isArray(arr) ? arr.map((id) => (id === oldId ? newId : id)) : arr;
        }
        nextDoc.runner_roles = nextRoles;
      }
      if (nextDoc.runner_bindings && typeof nextDoc.runner_bindings === 'object' && !Array.isArray(nextDoc.runner_bindings)) {
        const nextBindings: Fields = {};
        for (const [role, rawBinding] of Object.entries(object(nextDoc.runner_bindings))) {
          const binding = object(rawBinding);
          nextBindings[role] = binding.node_id === oldId ? { ...binding, node_id: newId } : rawBinding;
        }
        nextDoc.runner_bindings = nextBindings;
      }
    }
    atomicWriteJsonFormatted(nodesPath, nextDoc, 0o644);
    updatedFiles.push(nodesPath);
  }

  // 2. Update sibling Fleet SSOT contracts when node_id changes
  if (renamedId && instanceDir) {
    const fleetJsonPath = path.join(instanceDir, 'fleet', 'fleet.json');
    if (fs.existsSync(fleetJsonPath)) {
      const fleetDoc = readObject(fleetJsonPath);
      const wp = object(fleetDoc.workflow_projection);
      if (wp.flagship_node_id === oldId) {
        fleetDoc.workflow_projection = { ...wp, flagship_node_id: newId };
        atomicWriteJsonFormatted(fleetJsonPath, fleetDoc, 0o644);
        updatedFiles.push(fleetJsonPath);
      }
    }

    const devEnvPath = path.join(instanceDir, 'fleet', 'development-environment.json');
    if (fs.existsSync(devEnvPath)) {
      const devDoc = readObject(devEnvPath);
      const macos = object(devDoc.macos);
      const hb = object(macos.homebrew_profiles);
      const profiles = object(hb.profiles);
      let changed = false;
      const nextProfiles: Fields = {};
      for (const [profKey, rawProf] of Object.entries(profiles)) {
        const prof = object(rawProf);
        if (Array.isArray(prof.node_ids) && prof.node_ids.includes(oldId)) {
          changed = true;
          nextProfiles[profKey] = {
            ...prof,
            node_ids: prof.node_ids.map((id) => (id === oldId ? newId : id)),
          };
        } else {
          nextProfiles[profKey] = rawProf;
        }
      }
      if (changed) {
        devDoc.macos = {
          ...macos,
          homebrew_profiles: { ...hb, profiles: nextProfiles },
        };
        atomicWriteJsonFormatted(devEnvPath, devDoc, 0o644);
        updatedFiles.push(devEnvPath);
      }
    }

    const wsProfilesPath = path.join(instanceDir, 'fleet', 'workspace-profiles.json');
    if (fs.existsSync(wsProfilesPath)) {
      const wsDoc = readObject(wsProfilesPath);
      const profiles = object(wsDoc.profiles);
      let changed = false;
      const nextProfiles: Fields = {};
      for (const [profKey, rawProf] of Object.entries(profiles)) {
        const prof = object(rawProf);
        if (Array.isArray(prof.node_ids) && prof.node_ids.includes(oldId)) {
          changed = true;
          nextProfiles[profKey] = {
            ...prof,
            node_ids: prof.node_ids.map((id) => (id === oldId ? newId : id)),
          };
        } else {
          nextProfiles[profKey] = rawProf;
        }
      }
      if (changed) {
        wsDoc.profiles = nextProfiles;
        atomicWriteJsonFormatted(wsProfilesPath, wsDoc, 0o644);
        updatedFiles.push(wsProfilesPath);
      }
    }
  }

  // 3. Update ~/.config/opl-flow/fleet/routes.json
  if (renamedId && routesDoc && Object.hasOwn(routesMap, oldId)) {
    const nextRoutesDoc: Fields = {
      ...routesDoc,
      routes: renameKeyPreservingOrder(routesMap, oldId, newId),
    };
    atomicWriteJsonFormatted(routesPath, nextRoutesDoc, 0o600);
    updatedFiles.push(routesPath);
  }

  // 4. Update ~/.config/opl-gemini-companion/config.json if host override exists
  if (configDoc && inConfig) {
    const prevOverride = object(remoteHostsMap[oldId]);
    const nextOverride: Fields = { ...prevOverride };
    if (!inNodes || Object.hasOwn(prevOverride, 'display_name')) {
      nextOverride.display_name = finalDisplayName;
    }
    const nextConfigDoc: Fields = {
      ...configDoc,
      remote_hosts: renameKeyPreservingOrder(remoteHostsMap, oldId, newId, nextOverride),
    };
    atomicWriteJsonFormatted(configPath, nextConfigDoc, 0o600);
    updatedFiles.push(configPath);
  }

  // 5. Update local self-inventory node_id if renaming local host
  if (renamedId) {
    const resolvedFleetState = explicitFleetState || path.join(home(), '.local/state/opl-flow/fleet');
    const inventoryPath = path.join(resolvedFleetState, 'inventory.json');
    if (fs.existsSync(inventoryPath)) {
      const invDoc = readObject(inventoryPath);
      if (invDoc.node_id === oldId) {
        invDoc.node_id = newId;
        atomicWriteJsonFormatted(inventoryPath, invDoc, 0o600);
        updatedFiles.push(inventoryPath);
      }
    }
  }

  if (process.env.OPL_SKIP_BRIDGE_PROBE_ON_IDENTITY_UPDATE !== '1') {
    await probeFleetNodesForBridge(stateRoot).catch(() => {});
  }

  return {
    node_id: newId,
    previous_node_id: oldId,
    display_name: finalDisplayName,
    renamed_id: renamedId,
    updated_files: updatedFiles,
  };
}
