import crypto from 'node:crypto';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import os from 'node:os';
import path from 'node:path';
import type { DatabaseSync as DatabaseSyncType } from 'node:sqlite';
import { unwrapSandboxHome } from './mcp-policy.ts';

export const PENDING_QUEUE_SCHEMA = 'opl_fleet_pending_queue.v1';
export const DEFAULT_BRIDGE_STATE_ROOT = '/tmp/opl-gemini-companion';
export const DEFAULT_QUEUE_TTL_SEC = 86_400;
export const MIN_QUEUE_TTL_SEC = 30;
export const MAX_QUEUE_TTL_SEC = 7 * 86_400;
export const DEFAULT_CLAIM_LEASE_MS = 120_000;
export const DEFAULT_MAX_QUEUE_ATTEMPTS = 16;
export const DEFAULT_MAX_ACTIVE_QUEUE_DEPTH = 512;
export const MAX_RETAINED_TERMINAL_QUEUE_ROWS = 500;
export const EXCLUSIVE_TAG_RE = /^[a-z0-9_-]{1,40}$/;

export type PendingJobKind = 'remote_job_start' | 'remote_repo_job';
export type PendingQueueState =
  | 'queued'
  | 'claiming'
  | 'dispatched'
  | 'cancelled'
  | 'expired'
  | 'failed';

export const ACTIVE_PENDING_STATES: ReadonlySet<PendingQueueState> = new Set([
  'queued',
  'claiming',
]);
export const TERMINAL_PENDING_STATES: ReadonlySet<PendingQueueState> = new Set([
  'dispatched',
  'cancelled',
  'expired',
  'failed',
]);

export interface PendingQueueEntry {
  queue_id: string;
  idempotency_key: string | null;
  kind: PendingJobKind;
  target_host: string;
  priority: number;
  slots: number;
  exclusive_node: boolean;
  exclusive_tags: string[];
  requires: string[];
  prefer: string[];
  payload: Record<string, unknown>;
  state: PendingQueueState;
  epoch: number;
  claim_token: string | null;
  claim_expires_at_ms: number | null;
  wait_reason: string | null;
  attempts: number;
  max_attempts: number;
  next_eligible_at_ms: number;
  expires_at_ms: number;
  dispatched_host_id: string | null;
  dispatched_job_id: string | null;
  dispatched_lease_id: string | null;
  last_error: string | null;
  summary: string;
  origin_carrier: string | null;
  origin_context: string | null;
  created_at: string;
  created_at_ms: number;
  updated_at: string;
}

export interface PendingQueuePublicView {
  queue_id: string;
  idempotency_key: string | null;
  kind: PendingJobKind;
  target_host: string;
  priority: number;
  slots: number;
  exclusive_node: boolean;
  exclusive_tags: string[];
  requires: string[];
  prefer: string[];
  state: PendingQueueState;
  epoch: number;
  wait_reason: string | null;
  attempts: number;
  max_attempts: number;
  next_eligible_at: string;
  expires_at: string;
  dispatched_host_id: string | null;
  dispatched_job_id: string | null;
  dispatched_lease_id: string | null;
  last_error: string | null;
  summary: string;
  origin_carrier: string | null;
  origin_context: string | null;
  created_at: string;
  updated_at: string;
  position?: number | null;
}

export interface EnqueuePendingJobInput {
  kind: PendingJobKind;
  targetHost: string;
  priority?: number;
  slots?: number;
  exclusiveNode?: boolean;
  exclusiveTags?: string[];
  requires?: string[];
  prefer?: string[];
  payload: Record<string, unknown>;
  waitReason: string;
  summary: string;
  idempotencyKey?: string;
  queueTtlSec?: number;
  maxAttempts?: number;
  originCarrier?: string | null;
  originContext?: string | null;
  nowMs?: number;
}

export interface EnqueuePendingJobResult {
  deduplicated: boolean;
  entry: PendingQueuePublicView;
  position: number | null;
}

export interface PendingQueueSummaryCounts {
  queued: number;
  claiming: number;
  dispatched: number;
  cancelled: number;
  expired: number;
  failed: number;
  active_total: number;
}

const SYNC_WAIT_BUF = new Int32Array(new SharedArrayBuffer(4));
let cachedDatabaseSyncCtor: typeof DatabaseSyncType | null = null;

interface CachedDbEntry {
  db: DatabaseSyncType;
  dev: number;
  ino: number;
}

const dbCache = new Map<string, CachedDbEntry>();

function getDatabaseSyncCtor(): typeof DatabaseSyncType {
  if (cachedDatabaseSyncCtor) return cachedDatabaseSyncCtor;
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
    cachedDatabaseSyncCtor = mod.DatabaseSync;
    return cachedDatabaseSyncCtor;
  } finally {
    process.emitWarning = origEmitWarning;
  }
}

export function normalizeExclusiveTagsList(raw: unknown): string[] {
  if (raw === undefined || raw === null || raw === '') return [];
  const list = Array.isArray(raw)
    ? raw
    : typeof raw === 'string'
      ? raw.split(',').map((s) => s.trim()).filter(Boolean)
      : null;
  if (!list) {
    throw new Error('exclusive_tags 必须是字符串数组。');
  }
  const normalized = new Set<string>();
  for (const item of list) {
    if (typeof item !== 'string' || !item.trim()) {
      throw new Error('exclusive_tags 包含无效空标签。');
    }
    const clean = item.trim().toLowerCase();
    if (!EXCLUSIVE_TAG_RE.test(clean)) {
      throw new Error(`exclusive_tags 标签格式无效: ${item}`);
    }
    normalized.add(clean);
  }
  return [...normalized].sort();
}

function resolveEffectiveQueueDir(stateRoot?: string): string {
  const resolvedStateRoot = path.resolve(
    stateRoot || process.env.OPL_BRIDGE_STATE_DIR || DEFAULT_BRIDGE_STATE_ROOT,
  );
  const explicitPersistent = (process.env.OPL_PERSISTENT_HOST_STATE_DIR || '').trim();
  if (explicitPersistent) {
    return explicitPersistent === 'off' ? resolvedStateRoot : path.resolve(explicitPersistent);
  }
  if (resolvedStateRoot !== path.resolve(DEFAULT_BRIDGE_STATE_ROOT)) {
    return resolvedStateRoot;
  }
  const homeDir = unwrapSandboxHome(
    process.env.OPL_USER_HOME || process.env.HOME || os.homedir() || '',
  );
  if (
    !homeDir ||
    homeDir === '/tmp' ||
    homeDir.startsWith('/tmp/') ||
    homeDir.startsWith('/private/tmp/')
  ) {
    return resolvedStateRoot;
  }
  return path.join(homeDir, '.local', 'state', 'opl-fleet', 'host');
}

export function pendingQueueDbPath(stateRoot?: string): string {
  return path.join(resolveEffectiveQueueDir(stateRoot), 'pending_queue.sqlite3');
}

function enforceSqlitePermissions(dbFile: string): void {
  for (const candidate of [dbFile, `${dbFile}-wal`, `${dbFile}-shm`]) {
    try {
      if (fs.existsSync(candidate)) {
        fs.chmodSync(candidate, 0o600);
      }
    } catch {
      // ignore chmod failures on restricted filesystems
    }
  }
}

function initPendingQueueSchema(db: DatabaseSyncType): void {
  db.exec(`
    CREATE TABLE IF NOT EXISTS pending_queue_meta (
      key TEXT PRIMARY KEY,
      value TEXT NOT NULL
    );
    INSERT OR REPLACE INTO pending_queue_meta (key, value)
    VALUES ('schema', '${PENDING_QUEUE_SCHEMA}');

    CREATE TABLE IF NOT EXISTS pending_jobs (
      queue_id TEXT PRIMARY KEY,
      idempotency_key TEXT UNIQUE,
      kind TEXT NOT NULL CHECK (kind IN ('remote_job_start', 'remote_repo_job')),
      target_host TEXT NOT NULL,
      priority INTEGER NOT NULL DEFAULT 300,
      slots INTEGER NOT NULL DEFAULT 1,
      exclusive_node INTEGER NOT NULL DEFAULT 0,
      exclusive_tags_json TEXT NOT NULL DEFAULT '[]',
      requires_json TEXT NOT NULL DEFAULT '[]',
      prefer_json TEXT NOT NULL DEFAULT '[]',
      payload_json TEXT NOT NULL,
      state TEXT NOT NULL CHECK (state IN ('queued', 'claiming', 'dispatched', 'cancelled', 'expired', 'failed')),
      epoch INTEGER NOT NULL DEFAULT 1,
      claim_token TEXT,
      claim_expires_at_ms INTEGER,
      wait_reason TEXT,
      attempts INTEGER NOT NULL DEFAULT 0,
      max_attempts INTEGER NOT NULL DEFAULT 16,
      next_eligible_at_ms INTEGER NOT NULL,
      expires_at_ms INTEGER NOT NULL,
      dispatched_host_id TEXT,
      dispatched_job_id TEXT,
      dispatched_lease_id TEXT,
      last_error TEXT,
      summary TEXT NOT NULL,
      origin_carrier TEXT,
      origin_context TEXT,
      created_at TEXT NOT NULL,
      created_at_ms INTEGER NOT NULL,
      updated_at TEXT NOT NULL
    );

    CREATE INDEX IF NOT EXISTS idx_pending_dispatch_order
      ON pending_jobs(state, next_eligible_at_ms ASC, priority DESC, created_at_ms ASC);
    CREATE INDEX IF NOT EXISTS idx_pending_host_state
      ON pending_jobs(target_host, state);
    CREATE INDEX IF NOT EXISTS idx_pending_updated
      ON pending_jobs(updated_at DESC);
  `);
}

function openPendingQueueDb(stateRoot?: string): { db: DatabaseSyncType; dbFile: string } {
  const dbFile = pendingQueueDbPath(stateRoot);
  const resolved = path.resolve(dbFile);
  const cacheKey = `${process.pid}::${resolved}`;
  const existing = dbCache.get(cacheKey);
  if (existing && existing.db.isOpen) {
    try {
      const st = fs.statSync(resolved);
      if (st.dev === existing.dev && st.ino === existing.ino) {
        return { db: existing.db, dbFile: resolved };
      }
    } catch {
      // file unlinked or rotated; reopen below
    }
    dbCache.delete(cacheKey);
    try {
      existing.db.close();
    } catch {
      // ignore
    }
  }

  const dir = path.dirname(resolved);
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  try {
    fs.chmodSync(dir, 0o700);
  } catch {
    // ignore
  }
  if (!fs.existsSync(resolved)) {
    const fd = fs.openSync(resolved, fs.constants.O_CREAT | fs.constants.O_RDWR, 0o600);
    fs.closeSync(fd);
  }
  enforceSqlitePermissions(resolved);

  const DatabaseSync = getDatabaseSyncCtor();
  const db = new DatabaseSync(resolved);
  db.exec('PRAGMA busy_timeout = 5000');
  db.exec('PRAGMA journal_mode = WAL');
  db.exec('PRAGMA synchronous = NORMAL');
  db.exec('PRAGMA foreign_keys = ON');
  initPendingQueueSchema(db);
  enforceSqlitePermissions(resolved);

  const st = fs.statSync(resolved);
  while (dbCache.size >= 16) {
    const oldestKey = dbCache.keys().next().value;
    if (!oldestKey) break;
    const evicted = dbCache.get(oldestKey);
    dbCache.delete(oldestKey);
    try {
      evicted?.db.close();
    } catch {
      // ignore
    }
  }
  dbCache.set(cacheKey, { db, dev: st.dev, ino: st.ino });
  return { db, dbFile: resolved };
}

export function closePendingQueueConnections(stateRoot?: string): void {
  if (stateRoot !== undefined) {
    const resolved = path.resolve(pendingQueueDbPath(stateRoot));
    const cacheKey = `${process.pid}::${resolved}`;
    const entry = dbCache.get(cacheKey);
    dbCache.delete(cacheKey);
    try {
      entry?.db.close();
    } catch {
      // ignore
    }
    return;
  }
  for (const [key, entry] of [...dbCache.entries()]) {
    dbCache.delete(key);
    try {
      entry.db.close();
    } catch {
      // ignore
    }
  }
}

function withSqliteTransaction<T>(
  stateRoot: string | undefined,
  write: boolean,
  fn: (db: DatabaseSyncType) => T,
): T {
  const { db, dbFile } = openPendingQueueDb(stateRoot);
  const maxRetries = 5;
  for (let attempt = 1; ; attempt += 1) {
    try {
      db.exec(write ? 'BEGIN IMMEDIATE' : 'BEGIN');
      try {
        const out = fn(db);
        db.exec('COMMIT');
        if (write) enforceSqlitePermissions(dbFile);
        return out;
      } catch (err) {
        try {
          db.exec('ROLLBACK');
        } catch {
          // ignore rollback error when SQLite already rolled back
        }
        throw err;
      }
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      const isBusy = /database is locked|SQLITE_BUSY/i.test(msg);
      if (isBusy && attempt < maxRetries) {
        const waitMs = Math.round((8 * Math.pow(2, attempt - 1)) * (0.75 + 0.25 * Math.random()));
        Atomics.wait(SYNC_WAIT_BUF, 0, 0, waitMs);
        continue;
      }
      throw err;
    }
  }
}

function parseJsonArrayStrings(raw: unknown): string[] {
  if (typeof raw !== 'string' || !raw) return [];
  try {
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? parsed.filter((x): x is string => typeof x === 'string') : [];
  } catch {
    return [];
  }
}

function parseJsonObject(raw: unknown): Record<string, unknown> {
  if (typeof raw !== 'string' || !raw) return {};
  try {
    const parsed = JSON.parse(raw);
    return parsed && typeof parsed === 'object' && !Array.isArray(parsed)
      ? (parsed as Record<string, unknown>)
      : {};
  } catch {
    return {};
  }
}

function rowToEntry(row: Record<string, unknown>): PendingQueueEntry {
  return {
    queue_id: String(row.queue_id),
    idempotency_key: typeof row.idempotency_key === 'string' ? row.idempotency_key : null,
    kind: row.kind === 'remote_repo_job' ? 'remote_repo_job' : 'remote_job_start',
    target_host: String(row.target_host),
    priority: Number(row.priority ?? 300),
    slots: Number(row.slots ?? 1),
    exclusive_node: Number(row.exclusive_node ?? 0) === 1,
    exclusive_tags: parseJsonArrayStrings(row.exclusive_tags_json),
    requires: parseJsonArrayStrings(row.requires_json),
    prefer: parseJsonArrayStrings(row.prefer_json),
    payload: parseJsonObject(row.payload_json),
    state: String(row.state) as PendingQueueState,
    epoch: Number(row.epoch ?? 1),
    claim_token: typeof row.claim_token === 'string' ? row.claim_token : null,
    claim_expires_at_ms:
      typeof row.claim_expires_at_ms === 'number' ? row.claim_expires_at_ms : null,
    wait_reason: typeof row.wait_reason === 'string' ? row.wait_reason : null,
    attempts: Number(row.attempts ?? 0),
    max_attempts: Number(row.max_attempts ?? DEFAULT_MAX_QUEUE_ATTEMPTS),
    next_eligible_at_ms: Number(row.next_eligible_at_ms ?? 0),
    expires_at_ms: Number(row.expires_at_ms ?? 0),
    dispatched_host_id: typeof row.dispatched_host_id === 'string' ? row.dispatched_host_id : null,
    dispatched_job_id: typeof row.dispatched_job_id === 'string' ? row.dispatched_job_id : null,
    dispatched_lease_id:
      typeof row.dispatched_lease_id === 'string' ? row.dispatched_lease_id : null,
    last_error: typeof row.last_error === 'string' ? row.last_error : null,
    summary: String(row.summary || ''),
    origin_carrier: typeof row.origin_carrier === 'string' ? row.origin_carrier : null,
    origin_context: typeof row.origin_context === 'string' ? row.origin_context : null,
    created_at: String(row.created_at),
    created_at_ms: Number(row.created_at_ms ?? 0),
    updated_at: String(row.updated_at),
  };
}

export function toPendingQueuePublicView(
  entry: PendingQueueEntry,
  position?: number | null,
): PendingQueuePublicView {
  return {
    queue_id: entry.queue_id,
    idempotency_key: entry.idempotency_key,
    kind: entry.kind,
    target_host: entry.target_host,
    priority: entry.priority,
    slots: entry.slots,
    exclusive_node: entry.exclusive_node,
    exclusive_tags: entry.exclusive_tags,
    requires: entry.requires,
    prefer: entry.prefer,
    state: entry.state,
    epoch: entry.epoch,
    wait_reason: entry.wait_reason,
    attempts: entry.attempts,
    max_attempts: entry.max_attempts,
    next_eligible_at: new Date(entry.next_eligible_at_ms).toISOString(),
    expires_at: new Date(entry.expires_at_ms).toISOString(),
    dispatched_host_id: entry.dispatched_host_id,
    dispatched_job_id: entry.dispatched_job_id,
    dispatched_lease_id: entry.dispatched_lease_id,
    last_error: entry.last_error,
    summary: entry.summary,
    origin_carrier: entry.origin_carrier,
    origin_context: entry.origin_context,
    created_at: entry.created_at,
    updated_at: entry.updated_at,
    ...(position !== undefined ? { position } : {}),
  };
}

function expireAndRecoverInTx(
  db: DatabaseSyncType,
  nowMs: number,
  recoverAllClaims = false,
): { expiredCount: number; recoveredCount: number } {
  const nowIso = new Date(nowMs).toISOString();
  const expQueued = db
    .prepare(
      `UPDATE pending_jobs
       SET state = 'expired',
           epoch = epoch + 1,
           claim_token = NULL,
           claim_expires_at_ms = NULL,
           last_error = COALESCE(last_error, '排队等待超时（超出 queue_ttl_sec），任务已自动过期。'),
           updated_at = ?
       WHERE state = 'queued' AND expires_at_ms <= ?`,
    )
    .run(nowIso, nowMs);

  const expClaiming = db
    .prepare(
      `UPDATE pending_jobs
       SET state = 'expired',
           epoch = epoch + 1,
           claim_token = NULL,
           claim_expires_at_ms = NULL,
           last_error = COALESCE(last_error, '排队等待超时（超出 queue_ttl_sec），任务已自动过期。'),
           updated_at = ?
       WHERE state = 'claiming'
         AND expires_at_ms <= ?
         AND (? = 1 OR claim_expires_at_ms IS NULL OR claim_expires_at_ms <= ?)`,
    )
    .run(nowIso, nowMs, recoverAllClaims ? 1 : 0, nowMs);

  const recovered = db
    .prepare(
      `UPDATE pending_jobs
       SET state = 'queued',
           epoch = epoch + 1,
           claim_token = NULL,
           claim_expires_at_ms = NULL,
           wait_reason = 'recovered_interrupted_claim',
           next_eligible_at_ms = ?,
           updated_at = ?
       WHERE state = 'claiming'
         AND expires_at_ms > ?
         AND (? = 1 OR claim_expires_at_ms IS NULL OR claim_expires_at_ms <= ?)`,
    )
    .run(nowMs, nowIso, nowMs, recoverAllClaims ? 1 : 0, nowMs);

  return {
    expiredCount: Number(expQueued.changes) + Number(expClaiming.changes),
    recoveredCount: Number(recovered.changes),
  };
}

function computeQueuePositionInTx(db: DatabaseSyncType, queueId: string): number | null {
  const rows = db
    .prepare(
      `SELECT queue_id FROM pending_jobs
       WHERE state IN ('queued', 'claiming')
       ORDER BY priority DESC, created_at_ms ASC, queue_id ASC`,
    )
    .all() as Array<{ queue_id?: unknown }>;
  const idx = rows.findIndex((r) => String(r.queue_id) === queueId);
  return idx === -1 ? null : idx + 1;
}

function pruneTerminalRowsInTx(db: DatabaseSyncType): void {
  db.prepare(
    `DELETE FROM pending_jobs
     WHERE queue_id IN (
       SELECT queue_id FROM pending_jobs
       WHERE state IN ('dispatched', 'cancelled', 'expired', 'failed')
       ORDER BY created_at_ms DESC, queue_id DESC
       LIMIT -1 OFFSET ?
     )`,
  ).run(MAX_RETAINED_TERMINAL_QUEUE_ROWS);
}

function resolveMaxActiveQueueDepth(): number {
  const raw = Number(process.env.OPL_PENDING_QUEUE_MAX_DEPTH);
  return Number.isSafeInteger(raw) && raw >= 1 && raw <= 10_000
    ? raw
    : DEFAULT_MAX_ACTIVE_QUEUE_DEPTH;
}

export function enqueuePendingJob(
  input: EnqueuePendingJobInput,
  stateRoot?: string,
): EnqueuePendingJobResult {
  const priority = input.priority ?? 300;
  if (!Number.isSafeInteger(priority) || priority < 0 || priority > 1000) {
    throw new Error('priority 必须是 0 到 1000 之间的整数。');
  }
  const slots = input.slots ?? 1;
  if (!Number.isSafeInteger(slots) || slots < 1 || slots > 64) {
    throw new Error('slots 必须是 1 到 64 之间的整数。');
  }
  const ttlSec = input.queueTtlSec ?? DEFAULT_QUEUE_TTL_SEC;
  if (!Number.isSafeInteger(ttlSec) || ttlSec < MIN_QUEUE_TTL_SEC || ttlSec > MAX_QUEUE_TTL_SEC) {
    throw new Error(`queue_ttl_sec 必须是 ${MIN_QUEUE_TTL_SEC} 到 ${MAX_QUEUE_TTL_SEC} 之间的整数。`);
  }
  const exclusiveTags = normalizeExclusiveTagsList(input.exclusiveTags);
  const requires = (input.requires ?? []).map((s) => s.trim().toLowerCase()).filter(Boolean).sort();
  const prefer = (input.prefer ?? []).map((s) => s.trim().toLowerCase()).filter(Boolean).sort();
  const idempotencyKey =
    input.idempotencyKey !== undefined && input.idempotencyKey !== ''
      ? String(input.idempotencyKey).trim()
      : null;
  if (idempotencyKey !== null && (idempotencyKey.length > 160 || /[\r\n\0]/.test(idempotencyKey))) {
    throw new Error('idempotency_key 长度不能超过 160 且不能包含控制字符。');
  }

  const nowMs = input.nowMs ?? Date.now();
  const nowIso = new Date(nowMs).toISOString();
  const maxActiveDepth = resolveMaxActiveQueueDepth();
  const maxAttempts = input.maxAttempts ?? DEFAULT_MAX_QUEUE_ATTEMPTS;

  return withSqliteTransaction(stateRoot, true, (db) => {
    expireAndRecoverInTx(db, nowMs, false);

    if (idempotencyKey !== null) {
      const existingRow = db
        .prepare('SELECT * FROM pending_jobs WHERE idempotency_key = ?')
        .get(idempotencyKey) as Record<string, unknown> | undefined;
      if (existingRow) {
        const existing = rowToEntry(existingRow);
        if (
          existing.state === 'queued' ||
          existing.state === 'claiming' ||
          existing.state === 'dispatched'
        ) {
          const pos = computeQueuePositionInTx(db, existing.queue_id);
          return {
            deduplicated: true,
            entry: toPendingQueuePublicView(existing, pos),
            position: pos,
          };
        }
        // Release idempotency_key from older cancelled/expired/failed terminal attempt so explicit retry succeeds
        db.prepare('UPDATE pending_jobs SET idempotency_key = NULL WHERE queue_id = ?').run(
          existing.queue_id,
        );
      }
    }

    const activeRow = db
      .prepare(
        "SELECT COUNT(*) AS cnt FROM pending_jobs WHERE state IN ('queued', 'claiming')",
      )
      .get() as { cnt?: unknown };
    const activeCount = Number(activeRow?.cnt ?? 0);
    if (activeCount >= maxActiveDepth) {
      throw new Error(
        `等待队列已达上限 (${activeCount}/${maxActiveDepth})，请稍后重试或清理积压任务。`,
      );
    }

    const queueId = `q_${nowMs.toString(36)}_${crypto.randomBytes(5).toString('hex')}`;
    const expiresAtMs = nowMs + ttlSec * 1000;
    db.prepare(
      `INSERT INTO pending_jobs (
        queue_id, idempotency_key, kind, target_host, priority, slots, exclusive_node,
        exclusive_tags_json, requires_json, prefer_json, payload_json, state, epoch,
        claim_token, claim_expires_at_ms, wait_reason, attempts, max_attempts,
        next_eligible_at_ms, expires_at_ms, dispatched_host_id, dispatched_job_id,
        dispatched_lease_id, last_error, summary, origin_carrier, origin_context,
        created_at, created_at_ms, updated_at
      ) VALUES (
        ?, ?, ?, ?, ?, ?, ?,
        ?, ?, ?, ?, 'queued', 1,
        NULL, NULL, ?, 0, ?,
        ?, ?, NULL, NULL,
        NULL, NULL, ?, ?, ?,
        ?, ?, ?
      )`,
    ).run(
      queueId,
      idempotencyKey,
      input.kind,
      input.targetHost,
      priority,
      slots,
      input.exclusiveNode ? 1 : 0,
      JSON.stringify(exclusiveTags),
      JSON.stringify(requires),
      JSON.stringify(prefer),
      JSON.stringify(input.payload),
      input.waitReason,
      maxAttempts,
      nowMs,
      expiresAtMs,
      input.summary.slice(0, 240),
      input.originCarrier ?? null,
      input.originContext ?? null,
      nowIso,
      nowMs,
      nowIso,
    );

    pruneTerminalRowsInTx(db);

    const inserted = rowToEntry(
      db.prepare('SELECT * FROM pending_jobs WHERE queue_id = ?').get(queueId) as Record<
        string,
        unknown
      >,
    );
    const position = computeQueuePositionInTx(db, queueId);
    return {
      deduplicated: false,
      entry: toPendingQueuePublicView(inserted, position),
      position,
    };
  });
}

export function recoverPendingQueueOnStartup(
  stateRoot?: string,
  nowMs = Date.now(),
): { expiredCount: number; recoveredCount: number } {
  const dbFile = pendingQueueDbPath(stateRoot);
  if (!fs.existsSync(dbFile)) return { expiredCount: 0, recoveredCount: 0 };
  return withSqliteTransaction(stateRoot, true, (db) =>
    expireAndRecoverInTx(db, nowMs, true),
  );
}

export function claimNextPendingJob(options: {
  stateRoot?: string;
  nowMs?: number;
  claimLeaseMs?: number;
  excludeQueueIds?: Iterable<string>;
  excludeHosts?: Iterable<string>;
} = {}): PendingQueueEntry | null {
  const dbFile = pendingQueueDbPath(options.stateRoot);
  if (!fs.existsSync(dbFile)) return null;
  const nowMs = options.nowMs ?? Date.now();
  const claimLeaseMs = Math.max(5_000, options.claimLeaseMs ?? DEFAULT_CLAIM_LEASE_MS);
  const excludedIds = new Set(options.excludeQueueIds ?? []);
  const excludedHosts = new Set(options.excludeHosts ?? []);

  return withSqliteTransaction(options.stateRoot, true, (db) => {
    expireAndRecoverInTx(db, nowMs, false);
    const candidates = db
      .prepare(
        `SELECT * FROM pending_jobs
         WHERE state = 'queued'
           AND next_eligible_at_ms <= ?
           AND expires_at_ms > ?
         ORDER BY priority DESC, created_at_ms ASC, queue_id ASC
         LIMIT 64`,
      )
      .all(nowMs, nowMs) as Array<Record<string, unknown>>;

    for (const rawRow of candidates) {
      const qid = String(rawRow.queue_id);
      const targetHost = String(rawRow.target_host);
      if (excludedIds.has(qid)) continue;
      if (targetHost !== 'auto' && excludedHosts.has(targetHost)) continue;
      const prevEpoch = Number(rawRow.epoch ?? 1);
      const claimToken = crypto.randomBytes(16).toString('hex');
      const nowIso = new Date(nowMs).toISOString();
      const updated = db
        .prepare(
          `UPDATE pending_jobs
           SET state = 'claiming',
               epoch = epoch + 1,
               claim_token = ?,
               claim_expires_at_ms = ?,
               updated_at = ?
           WHERE queue_id = ? AND state = 'queued' AND epoch = ?`,
        )
        .run(claimToken, nowMs + claimLeaseMs, nowIso, qid, prevEpoch);
      if (Number(updated.changes) === 1) {
        const fresh = db
          .prepare('SELECT * FROM pending_jobs WHERE queue_id = ?')
          .get(qid) as Record<string, unknown>;
        return rowToEntry(fresh);
      }
    }
    return null;
  });
}

export function commitClaimedPendingJobDispatched(
  queueId: string,
  claimToken: string,
  outcome: {
    hostId: string;
    jobId: string;
    leaseId?: string | null;
  },
  stateRoot?: string,
  nowMs = Date.now(),
): {
  committed: boolean;
  reason?: 'cancelled' | 'cas_mismatch' | 'not_found';
  entry: PendingQueueEntry | null;
} {
  return withSqliteTransaction(stateRoot, true, (db) => {
    const raw = db
      .prepare('SELECT * FROM pending_jobs WHERE queue_id = ?')
      .get(queueId) as Record<string, unknown> | undefined;
    if (!raw) {
      return { committed: false, reason: 'not_found', entry: null };
    }
    const current = rowToEntry(raw);
    if (current.state !== 'claiming' || current.claim_token !== claimToken) {
      return {
        committed: false,
        reason: current.state === 'cancelled' ? 'cancelled' : 'cas_mismatch',
        entry: current,
      };
    }
    const nowIso = new Date(nowMs).toISOString();
    db.prepare(
      `UPDATE pending_jobs
       SET state = 'dispatched',
           epoch = epoch + 1,
           claim_token = NULL,
           claim_expires_at_ms = NULL,
           wait_reason = NULL,
           last_error = NULL,
           dispatched_host_id = ?,
           dispatched_job_id = ?,
           dispatched_lease_id = ?,
           updated_at = ?
       WHERE queue_id = ? AND state = 'claiming' AND claim_token = ?`,
    ).run(
      outcome.hostId,
      outcome.jobId,
      outcome.leaseId ?? null,
      nowIso,
      queueId,
      claimToken,
    );
    const updated = rowToEntry(
      db.prepare('SELECT * FROM pending_jobs WHERE queue_id = ?').get(queueId) as Record<
        string,
        unknown
      >,
    );
    return { committed: true, entry: updated };
  });
}

export function releaseClaimedPendingJobBusy(
  queueId: string,
  claimToken: string,
  waitReason: string,
  stateRoot?: string,
  nowMs = Date.now(),
): { released: boolean; entry: PendingQueueEntry | null } {
  return withSqliteTransaction(stateRoot, true, (db) => {
    const raw = db
      .prepare('SELECT * FROM pending_jobs WHERE queue_id = ?')
      .get(queueId) as Record<string, unknown> | undefined;
    if (!raw) return { released: false, entry: null };
    const current = rowToEntry(raw);
    if (current.state !== 'claiming' || current.claim_token !== claimToken) {
      return { released: false, entry: current };
    }
    const nowIso = new Date(nowMs).toISOString();
    if (current.expires_at_ms <= nowMs) {
      db.prepare(
        `UPDATE pending_jobs
         SET state = 'expired',
             epoch = epoch + 1,
             claim_token = NULL,
             claim_expires_at_ms = NULL,
             last_error = '排队等待超时（超出 queue_ttl_sec），任务已自动过期。',
             updated_at = ?
         WHERE queue_id = ? AND state = 'claiming' AND claim_token = ?`,
      ).run(nowIso, queueId, claimToken);
    } else {
      db.prepare(
        `UPDATE pending_jobs
         SET state = 'queued',
             epoch = epoch + 1,
             claim_token = NULL,
             claim_expires_at_ms = NULL,
             wait_reason = ?,
             next_eligible_at_ms = ?,
             updated_at = ?
         WHERE queue_id = ? AND state = 'claiming' AND claim_token = ?`,
      ).run(waitReason.slice(0, 120), nowMs, nowIso, queueId, claimToken);
    }
    const updated = rowToEntry(
      db.prepare('SELECT * FROM pending_jobs WHERE queue_id = ?').get(queueId) as Record<
        string,
        unknown
      >,
    );
    return { released: true, entry: updated };
  });
}

export function computeJitteredBackoffMs(
  attemptNumber: number,
  baseMs = 2_000,
  maxMs = 60_000,
  randFn: () => number = Math.random,
): number {
  const exp = Math.min(maxMs, baseMs * Math.pow(2, Math.max(0, attemptNumber - 1)));
  const factor = 0.75 + 0.25 * Math.min(1, Math.max(0, randFn()));
  return Math.max(250, Math.round(exp * factor));
}

export function releaseClaimedPendingJobError(
  queueId: string,
  claimToken: string,
  options: {
    error: string;
    retryable: boolean;
    baseBackoffMs?: number;
    maxBackoffMs?: number;
  },
  stateRoot?: string,
  nowMs = Date.now(),
): { updated: boolean; entry: PendingQueueEntry | null } {
  return withSqliteTransaction(stateRoot, true, (db) => {
    const raw = db
      .prepare('SELECT * FROM pending_jobs WHERE queue_id = ?')
      .get(queueId) as Record<string, unknown> | undefined;
    if (!raw) return { updated: false, entry: null };
    const current = rowToEntry(raw);
    if (current.state !== 'claiming' || current.claim_token !== claimToken) {
      return { updated: false, entry: current };
    }
    const nextAttempts = current.attempts + 1;
    const nowIso = new Date(nowMs).toISOString();
    const cleanErr = options.error.slice(0, 500);

    if (
      !options.retryable ||
      nextAttempts >= current.max_attempts ||
      current.expires_at_ms <= nowMs
    ) {
      const nextState: PendingQueueState =
        current.expires_at_ms <= nowMs ? 'expired' : 'failed';
      db.prepare(
        `UPDATE pending_jobs
         SET state = ?,
             epoch = epoch + 1,
             claim_token = NULL,
             claim_expires_at_ms = NULL,
             attempts = ?,
             last_error = ?,
             updated_at = ?
         WHERE queue_id = ? AND state = 'claiming' AND claim_token = ?`,
      ).run(nextState, nextAttempts, cleanErr, nowIso, queueId, claimToken);
    } else {
      const backoffMs = computeJitteredBackoffMs(
        nextAttempts,
        options.baseBackoffMs ?? 2_000,
        options.maxBackoffMs ?? 60_000,
      );
      db.prepare(
        `UPDATE pending_jobs
         SET state = 'queued',
             epoch = epoch + 1,
             claim_token = NULL,
             claim_expires_at_ms = NULL,
             attempts = ?,
             wait_reason = 'transient_dispatch_backoff',
             last_error = ?,
             next_eligible_at_ms = ?,
             updated_at = ?
         WHERE queue_id = ? AND state = 'claiming' AND claim_token = ?`,
      ).run(nextAttempts, cleanErr, nowMs + backoffMs, nowIso, queueId, claimToken);
    }

    const updated = rowToEntry(
      db.prepare('SELECT * FROM pending_jobs WHERE queue_id = ?').get(queueId) as Record<
        string,
        unknown
      >,
    );
    return { updated: true, entry: updated };
  });
}

export function cancelPendingJob(
  queueId: string,
  stateRoot?: string,
  nowMs = Date.now(),
): {
  cancelled: boolean;
  already_terminal: boolean;
  entry: PendingQueuePublicView;
} {
  const dbFile = pendingQueueDbPath(stateRoot);
  if (!fs.existsSync(dbFile)) {
    throw new Error(`未找到排队任务: ${queueId}`);
  }
  return withSqliteTransaction(stateRoot, true, (db) => {
    const raw = db
      .prepare('SELECT * FROM pending_jobs WHERE queue_id = ?')
      .get(queueId) as Record<string, unknown> | undefined;
    if (!raw) {
      throw new Error(`未找到排队任务: ${queueId}`);
    }
    const current = rowToEntry(raw);
    if (TERMINAL_PENDING_STATES.has(current.state)) {
      return {
        cancelled: false,
        already_terminal: true,
        entry: toPendingQueuePublicView(current, null),
      };
    }
    const nowIso = new Date(nowMs).toISOString();
    db.prepare(
      `UPDATE pending_jobs
       SET state = 'cancelled',
           epoch = epoch + 1,
           claim_token = NULL,
           claim_expires_at_ms = NULL,
           wait_reason = NULL,
           updated_at = ?
       WHERE queue_id = ? AND state IN ('queued', 'claiming')`,
    ).run(nowIso, queueId);
    const updated = rowToEntry(
      db.prepare('SELECT * FROM pending_jobs WHERE queue_id = ?').get(queueId) as Record<
        string,
        unknown
      >,
    );
    return {
      cancelled: true,
      already_terminal: false,
      entry: toPendingQueuePublicView(updated, null),
    };
  });
}

export function getPendingJob(
  queueId: string,
  stateRoot?: string,
): PendingQueuePublicView | null {
  const dbFile = pendingQueueDbPath(stateRoot);
  if (!fs.existsSync(dbFile)) return null;
  return withSqliteTransaction(stateRoot, false, (db) => {
    const raw = db
      .prepare('SELECT * FROM pending_jobs WHERE queue_id = ?')
      .get(queueId) as Record<string, unknown> | undefined;
    if (!raw) return null;
    const entry = rowToEntry(raw);
    const pos = ACTIVE_PENDING_STATES.has(entry.state)
      ? computeQueuePositionInTx(db, entry.queue_id)
      : null;
    return toPendingQueuePublicView(entry, pos);
  });
}

export function countActivePendingJobs(stateRoot?: string): number {
  const dbFile = pendingQueueDbPath(stateRoot);
  if (!fs.existsSync(dbFile)) return 0;
  try {
    return withSqliteTransaction(stateRoot, false, (db) => {
      const row = db
        .prepare(
          "SELECT COUNT(*) AS cnt FROM pending_jobs WHERE state IN ('queued', 'claiming')",
        )
        .get() as { cnt?: unknown } | undefined;
      return Number(row?.cnt ?? 0);
    });
  } catch {
    return 0;
  }
}

export function listPendingJobs(options: {
  stateRoot?: string;
  state?: PendingQueueState | 'active' | 'all';
  host?: string;
  limit?: number;
} = {}): {
  schema: typeof PENDING_QUEUE_SCHEMA;
  counts: PendingQueueSummaryCounts;
  items: PendingQueuePublicView[];
} {
  const emptyCounts: PendingQueueSummaryCounts = {
    queued: 0,
    claiming: 0,
    dispatched: 0,
    cancelled: 0,
    expired: 0,
    failed: 0,
    active_total: 0,
  };
  const dbFile = pendingQueueDbPath(options.stateRoot);
  if (!fs.existsSync(dbFile)) {
    return { schema: PENDING_QUEUE_SCHEMA, counts: emptyCounts, items: [] };
  }

  const clampedLimit = Math.max(1, Math.min(200, options.limit ?? 50));
  const filterState = options.state ?? 'active';

  return withSqliteTransaction(options.stateRoot, false, (db) => {
    const countRows = db
      .prepare('SELECT state, COUNT(*) AS cnt FROM pending_jobs GROUP BY state')
      .all() as Array<{ state?: unknown; cnt?: unknown }>;
    const counts = { ...emptyCounts };
    for (const r of countRows) {
      const st = String(r.state || '') as keyof Omit<PendingQueueSummaryCounts, 'active_total'>;
      if (st in counts) {
        counts[st] = Number(r.cnt ?? 0);
      }
    }
    counts.active_total = counts.queued + counts.claiming;

    const activeOrderRows = db
      .prepare(
        `SELECT queue_id FROM pending_jobs
         WHERE state IN ('queued', 'claiming')
         ORDER BY priority DESC, created_at_ms ASC, queue_id ASC`,
      )
      .all() as Array<{ queue_id?: unknown }>;
    const posById = new Map<string, number>();
    activeOrderRows.forEach((r, idx) => posById.set(String(r.queue_id), idx + 1));

    const clauses: string[] = [];
    const params: Array<string | number> = [];
    if (filterState === 'active') {
      clauses.push("state IN ('queued', 'claiming')");
    } else if (filterState !== 'all') {
      clauses.push('state = ?');
      params.push(filterState);
    }
    if (options.host) {
      clauses.push('(target_host = ? OR dispatched_host_id = ?)');
      params.push(options.host, options.host);
    }
    const whereSql = clauses.length ? `WHERE ${clauses.join(' AND ')}` : '';
    const orderSql =
      filterState === 'active' || filterState === 'queued'
        ? 'ORDER BY priority DESC, created_at_ms ASC, queue_id ASC'
        : 'ORDER BY updated_at DESC, created_at_ms DESC';
    const rows = db
      .prepare(`SELECT * FROM pending_jobs ${whereSql} ${orderSql} LIMIT ?`)
      .all(...params, clampedLimit) as Array<Record<string, unknown>>;

    const items = rows.map((raw) => {
      const entry = rowToEntry(raw);
      return toPendingQueuePublicView(entry, posById.get(entry.queue_id) ?? null);
    });
    return { schema: PENDING_QUEUE_SCHEMA, counts, items };
  });
}
