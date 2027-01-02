import { spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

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
const run: FuelQuotaDeps['run'] = (...args) => reqDeps().run(...args);
const commandEnv = () => reqDeps().commandEnv();
const hasLocalFullDiskAccess = (u?: string) => reqDeps().hasLocalFullDiskAccess(u);

const FUEL_TTL_MS = 45 * 60_000;
const GEMINI_APP_FRESH_MS = 150_000;
const GEMINI_APP_RATE_BACKOFF_MS = 15 * 60_000;
const GEMINI_APP_TRANSIENT_BACKOFF_MS = 5 * 60_000;
const MAC_EPOCH_OFFSET_SEC = 978_307_200;
const MAX_COOKIES_BYTES = 16 * 1024 * 1024;
const SAFARI_COOKIES_REL = 'Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies';

function findFirstExecutable(candidates: Array<string | undefined>): string | undefined {
  for (const candidate of candidates) {
    if (!candidate) continue;
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      if (fs.statSync(candidate).isFile()) return candidate;
    } catch {
      // continue searching
    }
  }
  return undefined;
}

function isObj(v: unknown): v is Fields {
  return Boolean(v && typeof v === 'object' && !Array.isArray(v));
}

function firstKey(obj: Fields, keys: string[]): unknown {
  for (const k of keys) {
    if (obj[k] !== undefined && obj[k] !== null) return obj[k];
  }
  return undefined;
}

function firstStr(obj: Fields, keys: string[]): string | undefined {
  for (const k of keys) {
    const val = string(obj[k]);
    if (val) return val;
  }
  return undefined;
}

function clampPct(n: number): number {
  return Math.min(100, Math.max(0, n));
}

const FUEL_QUOTA_MODULE_DIR = path.dirname(fileURLToPath(import.meta.url));

export interface ResolveFuelCoreOptions {
  env?: NodeJS.ProcessEnv;
  homeDir?: string;
  cwd?: string;
  moduleDir?: string;
}

export function resolveFuelCoreBinary(options?: ResolveFuelCoreOptions): string | undefined {
  const env = options?.env ?? process.env;
  const homeDir = options?.homeDir ?? (deps ? home() : (env.HOME || os.homedir()));
  const cwd = options?.cwd ?? process.cwd();
  const moduleDir = options?.moduleDir ?? FUEL_QUOTA_MODULE_DIR;
  return findFirstExecutable([
    env.OPL_FUEL_CORE_BIN,
    path.resolve(moduleDir, '../../../Helpers/opl-fuel-core'),
    path.resolve(moduleDir, '../../../.build/linux/opl-pulse-fuel'),
    path.resolve(moduleDir, '../../../native/fleet-core/target/release/opl-fuel-core'),
    path.resolve(moduleDir, '../../../native/fleet-core/target/release/opl-fuel-core.exe'),
    path.join(homeDir, '.local/bin/opl-fuel-core'),
    path.resolve(cwd, 'native/fleet-core/target/release/opl-fuel-core'),
    path.resolve(cwd, '../../native/fleet-core/target/release/opl-fuel-core'),
  ]);
}

async function runFuelCoreProcess(
  bin: string,
  args: string[],
  timeoutMs: number,
  limit: number,
  input?: Buffer,
): Promise<FuelProcessResult> {
  if (deps) {
    return run(bin, args, timeoutMs, limit, input);
  }
  return new Promise<FuelProcessResult>((resolve) => {
    let settled = false;
    let timedOut = false;
    let stdoutTruncated = false;
    let stdoutLen = 0;
    const outChunks: Buffer[] = [];
    const errChunks: Buffer[] = [];
    const finish = (code: number | null) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve({
        code,
        timedOut,
        stdout: Buffer.concat(outChunks),
        stderr: Buffer.concat(errChunks),
        stdoutTruncated,
      });
    };
    const child = spawn(bin, args, { stdio: ['pipe', 'pipe', 'pipe'] });
    const timer = setTimeout(() => {
      timedOut = true;
      child.kill('SIGKILL');
    }, timeoutMs);
    timer.unref?.();
    child.stdout?.on('data', (chunk: Buffer) => {
      if (stdoutLen >= limit) {
        stdoutTruncated = true;
        return;
      }
      const remaining = limit - stdoutLen;
      if (chunk.length > remaining) {
        outChunks.push(chunk.subarray(0, remaining));
        stdoutLen = limit;
        stdoutTruncated = true;
      } else {
        outChunks.push(chunk);
        stdoutLen += chunk.length;
      }
    });
    child.stderr?.on('data', (chunk: Buffer) => {
      if (errChunks.length < 16) errChunks.push(chunk);
    });
    child.on('error', () => finish(null));
    child.on('close', (code) => finish(code));
    child.stdin?.on('error', () => { /* ignore EPIPE */ });
    if (input !== undefined) {
      child.stdin?.end(input);
    } else {
      child.stdin?.end();
    }
  });
}

export async function parseCookiesWithNativeCore(cookieFilePath: string, domains: string[]): Promise<string | null> {
  const bin = resolveFuelCoreBinary();
  if (!bin) return null;
  const res = await runFuelCoreProcess(bin, ['parse-cookies', cookieFilePath, ...domains], 3000, 256 * 1024);
  if (res.timedOut || res.stdoutTruncated || res.code !== 0) return null;
  return res.stdout.toString('utf8').trim() || null;
}

async function parseGeminiGraphQLWithNativeCore(body: string): Promise<GeminiWebGraphQLParseResult | null> {
  const bin = resolveFuelCoreBinary();
  if (!bin) return null;
  const res = await runFuelCoreProcess(bin, ['parse-gemini-graphql'], 3000, 512 * 1024, Buffer.from(body, 'utf8'));
  if (res.timedOut || res.stdoutTruncated || res.code !== 0 || res.stdout.length === 0) return null;
  try {
    const parsed = JSON.parse(res.stdout.toString('utf8')) as Fields;
    if (parsed.status === 'ok' && isObj(parsed.payload)) return { status: 'ok', payload: parsed.payload };
    if (parsed.status === 'retry_next_account') return { status: 'retry_next_account' };
    if (parsed.status === 'signed_out') return { status: 'signed_out' };
    if (parsed.status === 'invalid') return { status: 'invalid' };
  } catch {
    return null;
  }
  return null;
}

function parseIsoOrEpochToIso(raw: unknown): string | undefined {
  if (typeof raw === 'number' && Number.isFinite(raw) && raw > 0) {
    const d = new Date(raw > 10_000_000_000 ? raw : raw * 1000);
    return Number.isNaN(d.getTime()) ? undefined : d.toISOString();
  }
  if (typeof raw === 'string' && raw.trim()) {
    const d = new Date(raw.trim());
    return Number.isNaN(d.getTime()) ? undefined : d.toISOString();
  }
  return undefined;
}

function isCachedFuelEntryStillViable(entry: Fields, nowMs: number): boolean {
  if (entry.error) return false;
  const usage = object(entry.usage);
  const tsIso = parseIsoOrEpochToIso(firstKey(entry, ['updatedAt', 'generatedAt']) ?? firstKey(usage, ['updatedAt', 'generatedAt']));
  if (tsIso !== undefined) {
    const tsMs = Date.parse(tsIso);
    if (Number.isFinite(tsMs) && nowMs - tsMs > FUEL_TTL_MS) return false;
  }
  const container = Object.keys(usage).length > 0 ? usage : entry;
  const resets: number[] = [];
  for (const key of ['primary', 'secondary'] as const) {
    const resetIso = parseIsoOrEpochToIso(firstKey(object(container[key]), ['resetsAt', 'resets_at', 'resetAt', 'reset_at']));
    const resetMs = resetIso ? Date.parse(resetIso) : NaN;
    if (Number.isFinite(resetMs) && resetMs > 86_400_000) resets.push(resetMs);
  }
  return !(resets.length > 0 && resets.every((ms) => ms <= nowMs));
}

export function mergeFuelQuotaEntries(
  freshEntries: Fields[],
  prevEntries: unknown,
  preservePrevWithinTTL: boolean,
  nowMs = Date.now(),
): Fields[] {
  if (!preservePrevWithinTTL || !Array.isArray(prevEntries)) return freshEntries;
  const prevHealthy = new Map<string, Fields>();
  for (const item of prevEntries) {
    const obj = object(item);
    const prov = string(obj.provider);
    if (prov && isCachedFuelEntryStillViable(obj, nowMs)) prevHealthy.set(prov, obj);
  }
  if (prevHealthy.size === 0) return freshEntries;
  const seen = new Set<string>();
  const merged = freshEntries.map((obj) => {
    const prov = string(obj.provider);
    if (prov) seen.add(prov);
    return prov && obj.error && prevHealthy.has(prov) ? prevHealthy.get(prov)! : obj;
  });
  for (const [prov, obj] of prevHealthy.entries()) {
    if (!seen.has(prov)) merged.push(obj);
  }
  return merged;
}

export function extractAntigravityQuotaSidecar(raw: unknown, nowISO = new Date().toISOString()): Fields | null {
  const root = object(raw);
  const groupsRaw = [object(root.response).groups, object(object(root.command).data).groups, root.groups]
    .find((g): g is unknown[] => Array.isArray(g));
  if (!groupsRaw || groupsRaw.length === 0) return null;

  const buckets: Array<{ groupName: string; bucketID: string; cadence: string; usedPercent: number; resetsAt?: string }> = [];
  for (const rawGroup of groupsRaw) {
    const group = object(rawGroup);
    const groupName = firstStr(group, ['displayName', 'name']) ?? '';
    for (const item of Array.isArray(group.buckets) ? group.buckets : []) {
      const b = object(item);
      const rawFrac = firstKey(b, ['remainingFraction', 'remaining_fraction'])
        ?? firstKey(object(b.remaining), ['remainingFraction', 'remaining_fraction']);
      if (typeof rawFrac !== 'number' || !Number.isFinite(rawFrac)) continue;
      const usedPercent = clampPct((1 - Math.min(1, Math.max(0, rawFrac))) * 100);
      const bucketID = (firstStr(b, ['bucketId', 'id']) ?? '').toLowerCase();
      const displayName = firstStr(b, ['displayName', 'name']) ?? '';
      const rawWindow = (string(b.window) ?? '').toLowerCase();
      const cadence = rawWindow === '5h' || rawWindow === 'five_hour' || bucketID.includes('5h') || /five hour|5 hour|session/i.test(displayName)
        ? '5h'
        : rawWindow === 'weekly' || rawWindow === '7d' || bucketID.includes('weekly') || /weekly/i.test(displayName)
          ? 'weekly'
          : rawWindow;
      buckets.push({
        groupName,
        bucketID,
        cadence,
        usedPercent,
        resetsAt: parseIsoOrEpochToIso(firstKey(b, ['resetTime', 'reset_time', 'resetsAt', 'resets_at'])),
      });
    }
  }
  if (buckets.length === 0) return null;

  const pick = (cadence: string, preferredID: string, windowMinutes: number): Fields | undefined => {
    const matching = buckets.filter((b) => b.cadence === cadence);
    if (matching.length === 0) return undefined;
    const gem = matching.filter((b) => /gemini/i.test(b.groupName) || b.bucketID.includes('gemini'));
    const pool = gem.length > 0 ? gem : matching;
    const best = matching.find((b) => b.bucketID === preferredID)
      ?? pool.reduce((a, b) => (b.usedPercent > a.usedPercent ? b : a));
    return { windowMinutes, usedPercent: best.usedPercent, ...(best.resetsAt ? { resetsAt: best.resetsAt } : {}) };
  };

  const primary = pick('5h', 'gemini-5h', 300);
  const secondary = pick('weekly', 'gemini-weekly', 10_080);
  if (!primary && !secondary) return null;
  return {
    schema: 'opl.fleet.fuel.sidecar.v1',
    provider: 'antigravity',
    updatedAt: nowISO,
    ...(primary ? { primary } : {}),
    ...(secondary ? { secondary } : {}),
  };
}

export function extractCodexOAuthQuotaSidecar(raw: unknown, nowISO = new Date().toISOString()): Fields | null {
  const root = object(raw);
  if (root.error !== undefined && root.error !== null && root.error !== '') return null;
  const rlCandidate = object(root.rate_limit ?? root.rateLimit);
  const rl = Object.keys(rlCandidate).length > 0 ? rlCandidate : root;
  const nowMs = Date.parse(nowISO);

  const convert = (winRaw: unknown, fallbackMins: number): Fields | undefined => {
    const w = object(winRaw);
    const used = firstKey(w, ['used_percent', 'usedPercent']);
    if (typeof used !== 'number' || !Number.isFinite(used)) return undefined;
    const rawMins = firstKey(w, ['window_minutes', 'windowMinutes']);
    const rawSecs = firstKey(w, ['limit_window_seconds', 'limitWindowSeconds']);
    const windowMinutes = typeof rawMins === 'number' && Number.isFinite(rawMins) && rawMins > 0
      ? Math.round(rawMins)
      : typeof rawSecs === 'number' && Number.isFinite(rawSecs) && rawSecs > 0
        ? Math.max(1, Math.round(rawSecs / 60))
        : fallbackMins;
    let resetsAt = parseIsoOrEpochToIso(firstKey(w, ['resets_at', 'resetsAt', 'reset_at', 'resetAt']));
    if (!resetsAt) {
      const after = firstKey(w, ['resets_in_seconds', 'reset_after_seconds', 'resetAfterSeconds']);
      if (typeof after === 'number' && Number.isFinite(after) && Number.isFinite(nowMs)) {
        resetsAt = new Date(nowMs + after * 1000).toISOString();
      }
    }
    return { windowMinutes, usedPercent: clampPct(used), ...(resetsAt ? { resetsAt } : {}) };
  };

  const primary = convert(firstKey(rl, ['primary_window', 'primaryWindow', 'primary']), 300);
  const secondary = convert(firstKey(rl, ['secondary_window', 'secondaryWindow', 'secondary']), 10_080);
  if (!primary && !secondary) return null;
  const planType = firstStr(root, ['plan_type', 'planType']);
  return {
    schema: 'opl.fleet.fuel.sidecar.v1',
    provider: 'codex',
    updatedAt: nowISO,
    ...(planType ? { planType } : {}),
    ...(primary ? { primary } : {}),
    ...(secondary ? { secondary } : {}),
  };
}

export function parseSafariBinaryCookiesForDomains(
  buf: Buffer,
  domainSuffixes: string[],
  nowEpochSec = Date.now() / 1000,
): string | null {
  if (!Buffer.isBuffer(buf) || buf.length < 8 || buf.subarray(0, 4).toString('ascii') !== 'cook') return null;
  const numPages = buf.readUInt32BE(4);
  if (numPages === 0 || numPages > 4096 || 8 + numPages * 4 > buf.length) return null;
  const allowed = domainSuffixes.map((s) => s.trim().toLowerCase().replace(/^\.+/, '')).filter(Boolean);
  if (allowed.length === 0) return null;

  const readCStr = (start: number, limit: number): string => {
    if (start < 0 || start >= limit) return '';
    const end = buf.indexOf(0, start);
    return buf.subarray(start, end === -1 || end > limit ? limit : end).toString('utf8');
  };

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
      const co = pageStart + buf.readUInt32LE(pageStart + 8 + c * 4);
      if (co < pageStart || co + 56 > pageEnd) continue;
      const cookieSize = buf.readUInt32LE(co);
      const cookieEnd = cookieSize >= 56 && co + cookieSize <= pageEnd ? co + cookieSize : pageEnd;
      const expMac = buf.readDoubleLE(co + 40);
      if (Number.isFinite(expMac) && expMac > 0 && expMac + MAC_EPOCH_OFFSET_SEC < nowEpochSec) continue;
      const rawCreated = buf.readDoubleLE(co + 48);
      const createdMac = Number.isFinite(rawCreated) && rawCreated > 0 ? rawCreated : 0;
      const normDom = readCStr(co + buf.readUInt32LE(co + 16), cookieEnd).trim().toLowerCase().replace(/^\.+/, '');
      if (!normDom || !allowed.includes(normDom)) continue;
      const rawPathOff = buf.readUInt32LE(co + 24);
      const cookiePath = rawPathOff >= 56 && co + rawPathOff < cookieEnd ? readCStr(co + rawPathOff, cookieEnd).trim() : '';
      if (cookiePath && cookiePath !== '/' && !cookiePath.startsWith('/_') && !cookiePath.startsWith('/usage')) continue;
      const name = readCStr(co + buf.readUInt32LE(co + 20), cookieEnd).trim();
      const value = readCStr(co + buf.readUInt32LE(co + 28), cookieEnd);
      if (!name || /[\r\n;=]/.test(name) || /[\r\n;]/.test(value)) continue;
      const prev = selected.get(name);
      if (!prev || normDom.length > prev.score || (normDom.length === prev.score && createdMac >= prev.createdMac)) {
        selected.set(name, { score: normDom.length, createdMac, value });
      }
    }
  }
  if (!selected.has('__Secure-1PSID') && !selected.has('SID')) return null;
  return Array.from(selected.entries()).map(([n, e]) => `${n}=${e.value}`).join('; ');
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
    try { fs.chmodSync(cacheDir, 0o700); } catch { /* ignore */ }
    const tmp = path.join(cacheDir, `.${fileName}.${process.pid}.${randomBytes(4).toString('hex')}.tmp`);
    fs.writeFileSync(tmp, JSON.stringify(payload), { mode: 0o600 });
    fs.renameSync(tmp, path.join(cacheDir, fileName));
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
    const body = JSON.stringify({ metadata: { ideName: 'antigravity', extensionName: 'antigravity', locale: 'en' } });
    const headers: Record<string, string | number> = {
      'Content-Type': 'application/json',
      'Connect-Protocol-Version': '1',
      'Content-Length': Buffer.byteLength(body),
      ...(csrfToken ? { 'X-Codeium-Csrf-Token': csrfToken } : {}),
    };
    const opts = {
      host: '127.0.0.1',
      port,
      path: '/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary',
      method: 'POST',
      headers,
      timeout: timeoutMs,
      ...(scheme === 'https' ? { rejectUnauthorized: false } : {}),
    };
    const client = scheme === 'https' ? https : http;
    const req = client.request(opts, (res) => {
      const chunks: Buffer[] = [];
      let total = 0;
      res.on('data', (c: Buffer) => { total += c.length; if (total <= 1024 * 1024) chunks.push(c); });
      res.on('end', () => {
        if (!res.statusCode || res.statusCode < 200 || res.statusCode >= 300) return resolve(null);
        try { resolve(JSON.parse(Buffer.concat(chunks).toString('utf8'))); } catch { resolve(null); }
      });
      res.on('error', () => resolve(null));
    });
    req.on('timeout', () => { req.destroy(); resolve(null); });
    req.on('error', () => resolve(null));
    req.end(body);
  });
}

async function syncAntigravityNativeSidecar(userHome: string, cacheDir: string): Promise<boolean> {
  const hubEntries: Array<{ filePath: string; mtimeMs: number }> = [];
  for (const rel of ['.gemini/antigravity/daemon', '.gemini/antigravity-ide/daemon']) {
    const dir = path.join(userHome, rel);
    try {
      for (const name of fs.readdirSync(dir)) {
        if (!name.startsWith('hub_') || !name.endsWith('.json')) continue;
        const filePath = path.join(dir, name);
        const st = fs.statSync(filePath);
        if (st.isFile() && st.size <= 65_536) hubEntries.push({ filePath, mtimeMs: st.mtimeMs });
      }
    } catch { /* absent */ }
  }
  hubEntries.sort((a, b) => b.mtimeMs - a.mtimeMs);

  const nowISO = new Date().toISOString();
  for (const entry of hubEntries.slice(0, 4)) {
    try {
      const meta = object(JSON.parse(fs.readFileSync(entry.filePath, 'utf8')));
      if (typeof meta.pid !== 'number' || !isLocalPidAlive(meta.pid)) continue;
      const csrf = string(meta.csrfToken);
      const targets: Array<['https' | 'http', number]> = [];
      if (typeof meta.httpsPort === 'number' && meta.httpsPort >= 1 && meta.httpsPort <= 65_535) targets.push(['https', meta.httpsPort]);
      if (typeof meta.httpPort === 'number' && meta.httpPort >= 1 && meta.httpPort <= 65_535) targets.push(['http', meta.httpPort]);
      for (const [scheme, port] of targets) {
        const raw = await queryLoopbackQuotaJson(scheme, port, csrf);
        const sidecar = raw ? extractAntigravityQuotaSidecar(raw, nowISO) : null;
        if (sidecar && writeFuelSidecarAtomically(cacheDir, 'antigravity.json', sidecar)) return true;
      }
    } catch { /* try next */ }
  }

  const agyBin = findFirstExecutable([
    path.join(userHome, '.local/bin/agy'),
    '/opt/homebrew/bin/agy',
    '/usr/local/bin/agy',
    '/Applications/Antigravity.app/Contents/Resources/app/bin/agy',
  ]);
  if (!agyBin) return false;
  const env = { ...commandEnv(), HOME: userHome, AGY_CLI_DISABLE_AUTO_UPDATE: 'true' };
  const res = await run(agyBin, ['usage', '--json'], 8_000, 1024 * 1024, undefined, env, userHome).catch(() => null);
  if (!res || res.code !== 0 || res.timedOut || res.stdoutTruncated || !res.stdout.length) return false;
  try {
    const sidecar = extractAntigravityQuotaSidecar(JSON.parse(res.stdout.toString('utf8')), new Date().toISOString());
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
    const tokens = object(object(JSON.parse(fs.readFileSync(authPath, 'utf8'))).tokens);
    accessToken = string(tokens.access_token);
    accountId = string(tokens.account_id);
  } catch {
    return false;
  }
  if (!accessToken) return false;
  try {
    const resp = await fetch('https://chatgpt.com/backend-api/wham/usage', {
      method: 'GET',
      headers: {
        Authorization: `Bearer ${accessToken}`,
        Accept: 'application/json',
        'User-Agent': 'codex-cli',
        ...(accountId ? { 'ChatGPT-Account-Id': accountId } : {}),
      },
      signal: AbortSignal.timeout(8_000),
    });
    if (!resp.ok) return false;
    const sidecar = extractCodexOAuthQuotaSidecar(await resp.json(), new Date().toISOString());
    return sidecar ? writeFuelSidecarAtomically(cacheDir, 'codex.json', sidecar) : false;
  } catch {
    return false;
  }
}

export const GEMINI_WEB_GRAPHQL_QUERY_SIGNATURE = '2/5lDNmBrHIZkSoin7wYb4bP/STTnKMgWgTsrorauoKeg=';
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

function extractGeminiGraphQLChunks(bodyText: string): Fields[] {
  const cleaned = bodyText.trim().replace(/^\)\]\}'\s*/, '');
  if (!cleaned) return [];
  const topValues: unknown[] = [];
  try {
    topValues.push(JSON.parse(cleaned));
  } catch {
    const raw = cleaned.replace(/(?:^|\r?\n)\)\]\}'\s*/g, '\n');
    let i = 0;
    while (i < raw.length) {
      if (raw[i] !== '{' && raw[i] !== '[') { i += 1; continue; }
      let depth = 0;
      let inStr = false;
      let esc = false;
      let end = -1;
      for (let j = i; j < raw.length; j += 1) {
        const c = raw[j];
        if (inStr) {
          if (esc) esc = false;
          else if (c === '\\') esc = true;
          else if (c === '"') inStr = false;
          continue;
        }
        if (c === '"') inStr = true;
        else if (c === '{' || c === '[') depth += 1;
        else if ((c === '}' || c === ']') && --depth === 0) { end = j + 1; break; }
      }
      if (end === -1) break;
      try { topValues.push(JSON.parse(raw.slice(i, end))); i = end; } catch { i += 1; }
    }
  }
  const chunks: Fields[] = [];
  const push = (item: unknown) => {
    if (!isObj(item)) return;
    chunks.push(item);
    if (Array.isArray(item.incremental)) for (const inc of item.incremental) if (isObj(inc)) chunks.push(inc);
  };
  for (const val of topValues) {
    if (Array.isArray(val)) val.forEach(push);
    else push(val);
  }
  return chunks;
}

function normPoolType(pool: Fields): string {
  return (firstStr(pool, ['poolType', 'pool_type', 'budgetPoolType', 'budget_pool_type', 'type']) ?? '').toUpperCase();
}

function poolUsedPct(pool: Fields): number | undefined {
  const direct = firstKey(pool, ['usedPercent', 'used_percent']);
  if (typeof direct === 'number' && Number.isFinite(direct) && direct >= 0) return clampPct(direct);
  const frac = firstKey(pool, ['percentageUsed', 'pct_used']);
  if (typeof frac === 'number' && Number.isFinite(frac) && frac >= 0) return clampPct(frac <= 1 ? frac * 100 : frac);
  return undefined;
}

function collectPools(node: unknown, sink: Fields[], depth = 0): void {
  if (!isObj(node) || depth > 8) return;
  const usage = node.getUsageInfo;
  if (isObj(usage) && Array.isArray(usage.pools)) {
    for (const p of usage.pools) if (isObj(p)) sink.push(p);
  }
  for (const [k, v] of Object.entries(node)) {
    if (k !== 'pools' && k !== 'errors' && isObj(v)) collectPools(v, sink, depth + 1);
  }
}

export function parseGeminiWebGraphQLResponse(bodyText: string, nowISO = new Date().toISOString()): GeminiWebGraphQLParseResult {
  const chunks = extractGeminiGraphQLChunks(bodyText);
  if (chunks.length === 0) return { status: 'invalid' };
  const viewerChunks = chunks.filter((c) => Object.hasOwn(object(c.data), 'viewer'));
  const hasDeferred = chunks.some((c) => Array.isArray(c.path) && c.path[0] === 'viewer');
  if (viewerChunks.length === 0 && !hasDeferred) return { status: 'invalid' };

  const viewers: Fields[] = [];
  for (const vc of viewerChunks) {
    const v = object(vc.data).viewer;
    if (v === null) return { status: 'signed_out' };
    if (!isObj(v)) return { status: 'invalid' };
    viewers.push(v);
  }

  const rawPools: Fields[] = [];
  for (const chunk of chunks) {
    const dataObj = object(chunk.data);
    collectPools(dataObj, rawPools);
    if (Array.isArray(chunk.path) && chunk.path.includes('getUsageInfo') && Array.isArray(dataObj.pools)) {
      for (const p of dataObj.pools) if (isObj(p)) rawPools.push(p);
    }
  }
  const seen = new Set<string>();
  const pools: Fields[] = [];
  for (const p of rawPools) {
    const t = normPoolType(p);
    if (t && poolUsedPct(p) !== undefined) {
      if (seen.has(t)) continue;
      seen.add(t);
    }
    pools.push(p);
  }
  const convertPool = (tokens: string[], windowMinutes: number): Fields | undefined => {
    const matched = pools.find((p) => { const t = normPoolType(p); return tokens.some((tok) => t === tok || t.includes(tok)); });
    const usedPercent = matched ? poolUsedPct(matched) : undefined;
    if (!matched || usedPercent === undefined) return undefined;
    const resetsAt = parseIsoOrEpochToIso(
      firstKey(object(matched.gxu), ['windowRefreshesAt', 'window_refreshes_at'])
        ?? firstKey(matched, ['windowRefreshesAt', 'window_refreshes_at', 'resetsAt', 'resets_at']),
    );
    return { windowMinutes, usedPercent, ...(resetsAt ? { resetsAt } : {}) };
  };

  const primary = convertPool(['GXU_FIVE_HOURLY', '5H'], 300);
  const secondary = convertPool(['GXU_WEEKLY', 'WEEKLY'], 10_080);
  if (primary || secondary) {
    return {
      status: 'ok',
      payload: {
        schema: 'opl.fleet.fuel.sidecar.v1',
        provider: 'gemini_app',
        updatedAt: nowISO,
        pools,
        ...(primary ? { primary } : {}),
        ...(secondary ? { secondary } : {}),
      },
    };
  }
  const usageErrors = chunks.flatMap((c) => (Array.isArray(c.errors) ? c.errors.map(object) : []))
    .filter((e) => Array.isArray(e.path) && e.path.includes('getUsageInfo'));
  if (usageErrors.length > 0 && usageErrors.every((e) => { const code = object(object(e.extensions).status).code; return code === 7 || code === 16; })) {
    return { status: 'retry_next_account' };
  }
  if (viewers.length > 0 && viewers.every((v) => Object.hasOwn(v, 'if_can_see_usage_limits') && v.if_can_see_usage_limits === null && !Object.hasOwn(v, 'rpcs'))) {
    return { status: 'retry_next_account' };
  }
  return { status: 'invalid' };
}

const geminiAppBackoff = new Map<string, { untilMs: number; sourceFingerprint: string }>();
export function resetGeminiAppBackoffForTests(cacheDir?: string): void {
  if (cacheDir) geminiAppBackoff.delete(cacheDir);
  else geminiAppBackoff.clear();
}

function statFingerprint(prefix: string, filePath: string, maxBytes = Infinity): string | null {
  try {
    const st = fs.statSync(filePath);
    if (st.isFile() && st.size > 0 && st.size <= maxBytes) return `${prefix}:${st.mtimeMs}:${st.size}`;
  } catch { /* absent */ }
  return null;
}

function resolveCookieFingerprint(userHome: string, fdaGranted: boolean): string {
  const headerPath = process.env.OPL_GEMINI_APP_HEADER_FILE?.trim() || path.join(userHome, '.config/opl-fleet/gemini-app-header.txt');
  const headerFp = statFingerprint('header', headerPath);
  if (headerFp) return headerFp;
  if (fdaGranted) {
    const safariFp = statFingerprint('safari', path.join(userHome, SAFARI_COOKIES_REL), MAX_COOKIES_BYTES);
    if (safariFp) return safariFp;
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
  const fp = resolveCookieFingerprint(userHome, fdaGranted);
  const backoff = geminiAppBackoff.get(cacheDir);
  if (backoff) {
    if (!force && backoff.sourceFingerprint === fp && nowMs < backoff.untilMs) return false;
    geminiAppBackoff.delete(cacheDir);
  }
  if (!force) {
    try {
      const st = fs.statSync(path.join(cacheDir, 'gemini_app.json'));
      const age = nowMs - st.mtimeMs;
      if (st.isFile() && st.size > 0 && age >= -5_000 && age < GEMINI_APP_FRESH_MS) return true;
    } catch { /* fetch */ }
  }
  const setBackoff = (ms: number): false => {
    geminiAppBackoff.set(cacheDir, { untilMs: Date.now() + ms, sourceFingerprint: fp });
    return false;
  };

  const headerPath = process.env.OPL_GEMINI_APP_HEADER_FILE?.trim() || path.join(userHome, '.config/opl-fleet/gemini-app-header.txt');
  let cookieHeader: string | null = null;
  try {
    if (fs.existsSync(headerPath) && fs.statSync(headerPath).isFile()) {
      cookieHeader = fs.readFileSync(headerPath, 'utf8').trim() || null;
    }
  } catch { /* ignore */ }
  if (!cookieHeader && fdaGranted) {
    const safariPath = path.join(userHome, SAFARI_COOKIES_REL);
    try {
      const st = fs.statSync(safariPath);
      if (st.isFile() && st.size <= MAX_COOKIES_BYTES) {
        cookieHeader = (await parseCookiesWithNativeCore(safariPath, ['google.com', 'gemini.google.com']))
          ?? parseSafariBinaryCookiesForDomains(fs.readFileSync(safariPath), ['google.com', 'gemini.google.com']);
        if (!cookieHeader) console.error('[fuel-sync] gemini_app: no_safari_google_session');
      }
    } catch (err) {
      const code = (err as NodeJS.ErrnoException)?.code;
      if (code && code !== 'ENOENT') console.error(`[fuel-sync] gemini_app: safari_read_${code}`);
    }
  }
  if (!cookieHeader) return false;

  const qs = new URLSearchParams({
    query_signature: GEMINI_WEB_GRAPHQL_QUERY_SIGNATURE,
    variables: JSON.stringify(GEMINI_WEB_GRAPHQL_VARIABLES),
  }).toString();

  for (const prefix of ['', '/u/1', '/u/2', '/u/3']) {
    try {
      const resp = await fetch(
        `https://gemini.google.com${prefix}/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery?${qs}`,
        {
          method: 'GET',
          redirect: 'manual',
          headers: {
            Cookie: cookieHeader,
            Accept: 'application/json',
            Origin: 'https://gemini.google.com',
            Referer: 'https://gemini.google.com/usage',
            'User-Agent': 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15',
          },
          signal: AbortSignal.timeout(10_000),
        },
      );
      if (resp.status >= 300 && resp.status < 400) {
        const loc = resp.headers.get('location') || '';
        const isSorry = /^https:\/\/(?:www\.)?google\.com\/sorry(?:\/|[?#]|$)/i.test(loc);
        console.error(`[fuel-sync] gemini_app: ${isSorry ? 'verification_required' : /^https:\/\/accounts\.google\.com(?:\/|$)/i.test(loc) ? 'signed_out_redirect' : `http_${resp.status}`}`);
        return setBackoff(isSorry ? GEMINI_APP_RATE_BACKOFF_MS : GEMINI_APP_TRANSIENT_BACKOFF_MS);
      }
      if (resp.status !== 200) {
        console.error(`[fuel-sync] gemini_app: http_${resp.status}`);
        return setBackoff(resp.status === 429 ? GEMINI_APP_RATE_BACKOFF_MS : GEMINI_APP_TRANSIENT_BACKOFF_MS);
      }
      const body = await resp.text();
      if (body.trimStart().startsWith('<')) {
        console.error('[fuel-sync] gemini_app: html_login_page');
        return setBackoff(GEMINI_APP_TRANSIENT_BACKOFF_MS);
      }
      const parsed = (await parseGeminiGraphQLWithNativeCore(body)) ?? parseGeminiWebGraphQLResponse(body);
      if (parsed.status === 'ok') {
        geminiAppBackoff.delete(cacheDir);
        return writeFuelSidecarAtomically(cacheDir, 'gemini_app.json', parsed.payload);
      }
      if (parsed.status === 'retry_next_account') continue;
      console.error(`[fuel-sync] gemini_app: ${parsed.status === 'signed_out' ? 'viewer_null' : 'no_pools'}`);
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
export async function refreshFuelQuotaCacheOnce(userHome = home(), options?: RefreshFuelQuotaOptions): Promise<boolean> {
  const cacheDir = path.join(userHome, '.local/state/opl-fleet/fuel-plugins');
  const fdaGranted = hasLocalFullDiskAccess(userHome);
  const [agyOk, codexOk, geminiOk] = await Promise.all([
    syncAntigravityNativeSidecar(userHome, cacheDir).catch(() => false),
    syncCodexOAuthNativeSidecar(userHome, cacheDir).catch(() => false),
    syncGeminiAppNativeSidecar(userHome, cacheDir, fdaGranted, options).catch(() => false),
  ]);
  const nativeOk = new Set<string>();
  if (agyOk) nativeOk.add('antigravity');
  if (codexOk) nativeOk.add('codex');
  if (geminiOk) nativeOk.add('gemini_app');

  const codexbarBin = findFirstExecutable([
    '/opt/homebrew/bin/codexbar',
    '/usr/local/bin/codexbar',
    path.join(userHome, '.local/bin/codexbar'),
    '/Applications/CodexBar.app/Contents/Helpers/CodexBarCLI',
  ]);
  if (!codexbarBin) return nativeOk.size > 0;

  const providers = [
    ...(!nativeOk.has('codex') ? ['codex'] : []),
    ...(!nativeOk.has('antigravity') ? ['antigravity'] : []),
    ...(fdaGranted && !nativeOk.has('gemini_app') ? ['gemini'] : []),
  ];
  if (providers.length === 0) return nativeOk.size > 0;

  const fresh: Fields[] = [];
  for (const provider of providers) {
    const res = await run(
      codexbarBin,
      ['usage', '--format', 'json', '--provider', provider],
      provider === 'gemini' ? 22_000 : 12_000,
      2 * 1024 * 1024,
      undefined,
      { ...commandEnv(), HOME: userHome, AGY_CLI_DISABLE_AUTO_UPDATE: 'true' },
      userHome,
    ).catch(() => null);
    if (!res || res.stdoutTruncated || !res.stdout.length) continue;
    try {
      const parsed = JSON.parse(res.stdout.toString('utf8'));
      for (const item of Array.isArray(parsed) ? parsed : [parsed]) {
        const obj = object(item);
        if (Object.keys(obj).length) fresh.push(obj);
      }
    } catch { /* ignore */ }
  }
  if (fresh.length === 0) return nativeOk.size > 0;

  const cachePath = path.join(cacheDir, '.codexbar-cli-cache.json');
  let merged = fresh;
  try {
    if (Date.now() - fs.statSync(cachePath).mtimeMs < FUEL_TTL_MS) {
      merged = mergeFuelQuotaEntries(fresh, JSON.parse(fs.readFileSync(cachePath, 'utf8')), true);
    }
  } catch { /* ignore */ }
  return nativeOk.size > 0 || writeFuelSidecarAtomically(cacheDir, '.codexbar-cli-cache.json', merged);
}
