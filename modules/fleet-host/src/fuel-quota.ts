import { spawnSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import path from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';

export type FuelFields = Record<string, unknown>;

export interface FuelProcessResult {
  code: number | null;
  timedOut: boolean;
  stdout: Buffer;
  stderr: Buffer;
  stdoutTruncated: boolean;
}

export interface FuelQuotaDeps {
  home: () => string;
  object: (value: unknown) => FuelFields;
  string: (value: unknown) => string | undefined;
  array: (value: unknown) => unknown[];
  run: (
    executable: string,
    args: string[],
    timeoutMs: number,
    limit: number,
    input?: Buffer,
    env?: NodeJS.ProcessEnv,
    cwd?: string,
  ) => Promise<FuelProcessResult>;
  commandEnv: () => NodeJS.ProcessEnv;
  hasLocalFullDiskAccess: (userHome?: string) => boolean;
}

let deps: FuelQuotaDeps | null = null;
export function configureFuelQuotaDeps(next: FuelQuotaDeps): void {
  deps = next;
}
function reqDeps(): FuelQuotaDeps {
  if (!deps) throw new Error('fuel-quota deps not initialized');
  return deps;
}
type Fields = FuelFields;
const home = () => reqDeps().home();
const object = (v: unknown) => reqDeps().object(v);
const string = (v: unknown) => reqDeps().string(v);
const array = (v: unknown) => reqDeps().array(v);
const run: FuelQuotaDeps['run'] = (...args) => reqDeps().run(...args);
const commandEnv = () => reqDeps().commandEnv();
const hasLocalFullDiskAccess = (u?: string) => reqDeps().hasLocalFullDiskAccess(u);

export function resolveFuelCoreBinary(): string | undefined {
  const explicit = process.env.OPL_FUEL_CORE_BIN;
  const candidates = [
    ...(explicit ? [explicit] : []),
    path.join(home(), '.local/bin/opl-fuel-core'),
    path.resolve(process.cwd(), 'native/fleet-core/target/release/opl-fuel-core'),
    path.resolve(process.cwd(), '../../native/fleet-core/target/release/opl-fuel-core'),
  ];
  for (const candidate of candidates) {
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      if (fs.statSync(candidate).isFile()) return candidate;
    } catch {
      // continue searching
    }
  }
  return undefined;
}

export function parseCookiesWithNativeCore(cookieFilePath: string, domains: string[]): string | null {
  const bin = resolveFuelCoreBinary();
  if (!bin) return null;
  const res = spawnSync(bin, ['parse-cookies', cookieFilePath, ...domains], {
    encoding: 'utf8',
    timeout: 3000,
    maxBuffer: 256 * 1024,
  });
  if (res.status !== 0) return null;
  const out = (res.stdout || '').trim();
  return out || null;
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
        cookieHeader = parseCookiesWithNativeCore(safariCookiesPath, [
          'google.com',
          'gemini.google.com',
        ]);
        if (!cookieHeader) {
          cookieHeader = parseSafariBinaryCookiesForDomains(
            fs.readFileSync(safariCookiesPath),
            ['google.com', 'gemini.google.com'],
          );
        }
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

