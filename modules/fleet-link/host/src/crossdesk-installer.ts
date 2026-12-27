import { execFile as execFileCallback } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { chmod, mkdir, open, readdir, readFile, rename, rm, stat } from "node:fs/promises";
import { dirname, join, posix as posixPath, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { gunzipSync, inflateRawSync, zstdDecompressSync } from "node:zlib";
import { errorCode, privateDirectory, readPrivateJson, writePrivateJson } from "./runtime.js";
import { isRecord, LinkError } from "./types.js";

const execFile = promisify(execFileCallback);

export const CROSSDESK_INSTALL_RECEIPT_SCHEMA = "opl_crossdesk_install_receipt.v1";
export const CROSSDESK_RUNTIME_MANIFEST_SCHEMA = "opl_crossdesk_runtime_manifest.v1";
export const DEFAULT_OPL_MIRROR_BASE = ["https:", "", "dl.medopl.com"].join("/");
const GITHUB_OPL_ORG_BASE = ["https:", "", "github.com", "gaofeng21cn"].join("/");

const MAX_ARCHIVE_BYTES = 96 * 1024 * 1024;
const MAX_UNCOMPRESSED_BYTES = 192 * 1024 * 1024;
const DEFAULT_HEADER_TIMEOUT_MS = 15_000;
const DEFAULT_TRANSFER_TIMEOUT_MS = 120_000;
const DEFAULT_LOCK_LEASE_MS = 45_000;
const DEFAULT_LOCK_RENEW_MS = 15_000;
const DEFAULT_BASE_BACKOFF_MS = 600;
const SHA256_HEX_RE = /^[0-9a-f]{64}$/i;

export type CrossDeskInstallState =
  | "not_installed"
  | "downloading"
  | "verifying"
  | "installed"
  | "failed";

export type CrossDeskPlatformKey = "darwin-arm64" | "darwin-x64" | "win32-x64";
export type CrossDeskArchiveFormat = "tar.zst" | "tar.gz" | "zip";

export interface CrossDeskArchiveCandidate {
  version: string;
  asset: string;
  format: CrossDeskArchiveFormat;
  binary: string;
  sha256: string;
  sizeBytes?: number;
  urls: string[];
}

export interface CrossDeskRuntimeManifestEntry {
  version?: string;
  asset: string;
  format?: CrossDeskArchiveFormat;
  binary: string;
  sha256: string;
  sizeBytes?: number;
  urls?: string[];
}

export interface CrossDeskRuntimeManifest {
  schema?: string;
  version?: string;
  platforms?: Partial<Record<CrossDeskPlatformKey, CrossDeskRuntimeManifestEntry>>;
}

export interface CrossDeskInstallReceipt {
  schema: typeof CROSSDESK_INSTALL_RECEIPT_SCHEMA;
  platformKey: CrossDeskPlatformKey;
  version: string;
  asset: string;
  sha256: string;
  slotId: string;
  binaryRelPath: string;
  sourceUrl: string;
  installedAt: string;
}

export interface CrossDeskInstallSnapshot {
  state: CrossDeskInstallState;
  epoch: number;
  progress?: number;
  downloadedBytes?: number;
  totalBytes?: number;
  binaryPath?: string;
  version?: string;
  sha256?: string;
  sourceUrl?: string;
  error?: string;
  updatedAt: string;
}

interface InstallLockRecord {
  pid: number;
  lockId: string;
  acquiredAtMs: number;
  leaseExpiresAtMs: number;
}

const UPSTREAM_FALLBACK_ENTRIES: Record<CrossDeskPlatformKey, {
  tag: string;
  asset: string;
  format: CrossDeskArchiveFormat;
  binary: string;
  sha256: string;
}> = {
  "darwin-arm64": {
    tag: "v0.1.0",
    asset: "opl-crossdesk-host-macos-arm64.tar.gz",
    format: "tar.gz",
    binary: "opl-crossdesk-host",
    sha256: "b97c79e829fb9bbeeab6cf71235251cee448a3c95194755c548b47354e29c091",
  },
  "darwin-x64": {
    tag: "v0.1.0",
    asset: "opl-crossdesk-host-macos-x64.tar.gz",
    format: "tar.gz",
    binary: "opl-crossdesk-host",
    sha256: "556f2d7c56ff01484ea6df28d659cf6dbc6f96d09f3a8ec8914e25d8c6f7a7fd",
  },
  "win32-x64": {
    tag: "v0.2.0",
    asset: "opl-crossdesk-host-windows-x64.zip",
    format: "zip",
    binary: "opl-crossdesk-host.exe",
    sha256: "d082dd53b5f23eab1dd4d8defe6668729ec32311c795c67f97f6f62ab11fe5da",
  },
};

function cleanStr(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

function isPidAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return errorCode(error) === "EPERM";
  }
}

export function resolveCrossDeskPlatformKey(
  platform: NodeJS.Platform = process.platform,
  arch: string = process.arch,
): CrossDeskPlatformKey | undefined {
  if (platform === "darwin") {
    if (arch === "arm64") return "darwin-arm64";
    if (arch === "x64") return "darwin-x64";
    return undefined;
  }
  if (platform === "win32") {
    if (arch === "x64" || arch === "arm64") return "win32-x64";
    return undefined;
  }
  return undefined;
}

function inferArchiveFormat(asset: string, explicit?: string): CrossDeskArchiveFormat {
  if (explicit === "tar.zst" || explicit === "tar.gz" || explicit === "zip") return explicit;
  const lower = asset.toLowerCase();
  if (lower.endsWith(".tar.zst") || lower.endsWith(".tzst")) return "tar.zst";
  if (lower.endsWith(".zip")) return "zip";
  return "tar.gz";
}

function normalizeMirrorBase(raw?: string): string {
  return (cleanStr(raw) ?? DEFAULT_OPL_MIRROR_BASE).replace(/\/+$/, "");
}

export async function loadCrossDeskRuntimeManifest(options: {
  manifestPath?: string;
  hostDir?: string;
  env?: NodeJS.ProcessEnv;
} = {}): Promise<CrossDeskRuntimeManifest | undefined> {
  const env = options.env ?? process.env;
  const baseDir = options.hostDir ?? dirname(fileURLToPath(import.meta.url));
  const candidates = [
    cleanStr(options.manifestPath),
    cleanStr(env.OPL_CROSSDESK_MANIFEST_PATH),
    resolve(baseDir, "..", "crossdesk-runtime-manifest.json"),
  ].filter((item): item is string => Boolean(item));

  for (const candidate of candidates) {
    try {
      const raw = await readFile(candidate, "utf8");
      const parsed: unknown = JSON.parse(raw);
      if (isRecord(parsed)) return parsed as CrossDeskRuntimeManifest;
    } catch {
      // Try next manifest path fail-open.
    }
  }
  return undefined;
}

export async function resolveCrossDeskDownloadCandidates(options: {
  platform?: NodeJS.Platform;
  arch?: string;
  appVersion?: string | null;
  manifest?: CrossDeskRuntimeManifest;
  manifestPath?: string;
  hostDir?: string;
  mirrorBaseUrl?: string;
  includeUpstreamFallback?: boolean;
  env?: NodeJS.ProcessEnv;
} = {}): Promise<CrossDeskArchiveCandidate[]> {
  const env = options.env ?? process.env;
  const platformKey = resolveCrossDeskPlatformKey(options.platform, options.arch);
  if (!platformKey) return [];

  const mirrorBase = normalizeMirrorBase(options.mirrorBaseUrl ?? env.OPL_MIRROR_BASE_URL);
  const manifest = options.manifest ?? await loadCrossDeskRuntimeManifest({
    manifestPath: options.manifestPath,
    hostDir: options.hostDir,
    env,
  });

  const out: CrossDeskArchiveCandidate[] = [];
  const manifestEntry = manifest?.platforms?.[platformKey];
  if (
    manifestEntry
    && cleanStr(manifestEntry.asset)
    && cleanStr(manifestEntry.binary)
    && SHA256_HEX_RE.test(manifestEntry.sha256 ?? "")
  ) {
    const version = (cleanStr(manifestEntry.version) ?? cleanStr(manifest?.version) ?? cleanStr(options.appVersion) ?? "").replace(/^v/i, "");
    const asset = manifestEntry.asset.trim();
    const explicitUrls = Array.isArray(manifestEntry.urls)
      ? manifestEntry.urls.map(u => cleanStr(u)).filter((u): u is string => Boolean(u))
      : [];
    const defaultUrls = version
      ? [
        `${mirrorBase}/fleet-bridge-releases/v${version}/${asset}`,
        `${mirrorBase}/fleet-bridge-releases/download/v${version}/${asset}`,
        `${GITHUB_OPL_ORG_BASE}/opl-fleet-bridge/releases/download/v${version}/${asset}`,
      ]
      : [];
    const urls = [...new Set([...explicitUrls, ...defaultUrls])];
    if (urls.length > 0) {
      out.push({
        version: version ? `v${version}` : "manifest",
        asset,
        format: inferArchiveFormat(asset, manifestEntry.format),
        binary: manifestEntry.binary.trim(),
        sha256: manifestEntry.sha256.trim().toLowerCase(),
        ...(typeof manifestEntry.sizeBytes === "number" && Number.isSafeInteger(manifestEntry.sizeBytes) && manifestEntry.sizeBytes > 0
          ? { sizeBytes: manifestEntry.sizeBytes }
          : {}),
        urls,
      });
    }
  }

  if (options.includeUpstreamFallback !== false) {
    const fallback = UPSTREAM_FALLBACK_ENTRIES[platformKey];
    if (!out.some(item => item.sha256 === fallback.sha256)) {
      out.push({
        version: fallback.tag,
        asset: fallback.asset,
        format: fallback.format,
        binary: fallback.binary,
        sha256: fallback.sha256,
        urls: [
          `${mirrorBase}/crossdesk-host-releases/${fallback.tag}/${fallback.asset}`,
          `${GITHUB_OPL_ORG_BASE}/opl-crossdesk-host/releases/download/${fallback.tag}/${fallback.asset}`,
        ],
      });
    }
  }

  return out;
}

function sanitizeArchiveEntryPath(rawName: string): string | undefined {
  const cleaned = rawName.replace(/\\/g, "/").replace(/^\.\/+/, "").trim();
  if (!cleaned || cleaned.startsWith("/") || /^[A-Za-z]:/.test(cleaned)) return undefined;
  const norm = posixPath.normalize(cleaned);
  if (!norm || norm === "." || norm.startsWith("../") || norm === ".." || norm.includes("/../")) {
    return undefined;
  }
  if (norm.split("/").some(seg => seg === ".DS_Store" || seg.startsWith("._"))) {
    return undefined;
  }
  return norm;
}

async function writeExtractedFile(destRoot: string, relPosixPath: string, data: Buffer, executable: boolean): Promise<void> {
  const target = resolve(destRoot, ...relPosixPath.split("/"));
  const rootPrefix = resolve(destRoot) + sep;
  if (!target.startsWith(rootPrefix)) {
    throw new LinkError("crossdesk_archive_unsafe_path", `Rejected unsafe archive path: ${relPosixPath}`, 502);
  }
  await mkdir(dirname(target), { recursive: true, mode: 0o700 });
  const mode = executable ? 0o755 : 0o644;
  const tempPath = `${target}.${randomUUID()}.tmp`;
  try {
    const fh = await open(tempPath, "wx", mode);
    try {
      await fh.writeFile(data);
      await fh.sync();
    } finally {
      await fh.close();
    }
    await rename(tempPath, target);
    if (process.platform !== "win32" && executable) {
      await chmod(target, 0o755);
    }
  } finally {
    await rm(tempPath, { force: true }).catch(() => {});
  }
}

function parseOctalField(buf: Buffer, start: number, length: number): number {
  const raw = buf.subarray(start, start + length).toString("ascii").replace(/\0.*$/, "").trim();
  if (!raw) return 0;
  const parsed = Number.parseInt(raw, 8);
  return Number.isSafeInteger(parsed) && parsed >= 0 ? parsed : 0;
}

function parsePaxPath(paxPayload: Buffer): string | undefined {
  const text = paxPayload.toString("utf8");
  let idx = 0;
  while (idx < text.length) {
    const spaceIdx = text.indexOf(" ", idx);
    if (spaceIdx === -1) break;
    const len = Number.parseInt(text.slice(idx, spaceIdx), 10);
    if (!Number.isInteger(len) || len <= 0) break;
    const record = text.slice(spaceIdx + 1, idx + len - 1);
    idx += len;
    const eqIdx = record.indexOf("=");
    if (eqIdx !== -1 && record.slice(0, eqIdx) === "path") {
      return record.slice(eqIdx + 1);
    }
  }
  return undefined;
}

/** Pure-Node USTAR/PAX tar extractor with path-traversal and size-cap enforcement. */
export async function extractTarBuffer(tarBytes: Buffer, destDir: string, binaryName: string): Promise<string> {
  let offset = 0;
  let totalWritten = 0;
  let nextPaxPath: string | undefined;
  let nextLongName: string | undefined;
  let foundBinaryRel: string | undefined;

  while (offset + 512 <= tarBytes.length) {
    const header = tarBytes.subarray(offset, offset + 512);
    offset += 512;

    let allZero = true;
    for (let i = 0; i < 512; i += 1) {
      if (header[i] !== 0) {
        allZero = false;
        break;
      }
    }
    if (allZero) continue;

    const nameField = header.subarray(0, 100).toString("utf8").replace(/\0.*$/, "");
    const prefixField = header.subarray(345, 500).toString("utf8").replace(/\0.*$/, "");
    const size = parseOctalField(header, 124, 12);
    const mode = parseOctalField(header, 100, 8);
    const typeFlag = header[156] === 0 ? "0" : String.fromCharCode(header[156]!);

    if (offset + size > tarBytes.length) {
      throw new LinkError("crossdesk_archive_corrupt", "Truncated tar archive entry", 502);
    }
    const payload = tarBytes.subarray(offset, offset + size);
    offset += Math.ceil(size / 512) * 512;

    if (typeFlag === "x") {
      nextPaxPath = parsePaxPath(payload);
      continue;
    }
    if (typeFlag === "g") {
      continue;
    }
    if (typeFlag === "L") {
      nextLongName = payload.toString("utf8").replace(/\0.*$/, "");
      continue;
    }

    const rawPath = nextPaxPath ?? nextLongName ?? (prefixField ? `${prefixField}/${nameField}` : nameField);
    nextPaxPath = undefined;
    nextLongName = undefined;

    if (typeFlag === "5") {
      const safeDir = sanitizeArchiveEntryPath(rawPath.replace(/\/+$/, ""));
      if (safeDir) {
        await mkdir(resolve(destDir, ...safeDir.split("/")), { recursive: true, mode: 0o700 });
      }
      continue;
    }

    if (typeFlag !== "0") {
      continue;
    }

    const safeRel = sanitizeArchiveEntryPath(rawPath);
    if (!safeRel) continue;

    totalWritten += payload.length;
    if (totalWritten > MAX_UNCOMPRESSED_BYTES) {
      throw new LinkError("crossdesk_archive_too_large", "Extracted CrossDesk archive exceeded safety size cap", 502);
    }

    const baseName = posixPath.basename(safeRel);
    const isExe = baseName === binaryName || (mode & 0o111) !== 0 || baseName.endsWith(".exe") || baseName.endsWith(".dll");
    await writeExtractedFile(destDir, safeRel, payload, isExe);
    if (baseName.toLowerCase() === binaryName.toLowerCase()) {
      foundBinaryRel = safeRel;
    }
  }

  if (!foundBinaryRel) {
    throw new LinkError("crossdesk_binary_missing_in_archive", `Archive did not contain expected binary ${binaryName}`, 502);
  }
  return foundBinaryRel;
}

/** Pure-Node Central-Directory ZIP extractor supporting Store (0) and Deflate (8). */
export async function extractZipBuffer(zipBytes: Buffer, destDir: string, binaryName: string): Promise<string> {
  let eocdOffset = -1;
  const minEocdSearch = Math.max(0, zipBytes.length - 65558);
  for (let i = zipBytes.length - 22; i >= minEocdSearch; i -= 1) {
    if (zipBytes.readUInt32LE(i) === 0x06054b50) {
      eocdOffset = i;
      break;
    }
  }
  if (eocdOffset === -1) {
    throw new LinkError("crossdesk_archive_corrupt", "Invalid ZIP archive (missing End of Central Directory)", 502);
  }

  const totalEntries = zipBytes.readUInt16LE(eocdOffset + 10);
  const cdSize = zipBytes.readUInt32LE(eocdOffset + 12);
  const cdOffset = zipBytes.readUInt32LE(eocdOffset + 16);
  if (totalEntries === 0xffff || cdOffset === 0xffffffff || cdOffset + cdSize > zipBytes.length) {
    throw new LinkError("crossdesk_archive_corrupt", "Unsupported or truncated ZIP Central Directory", 502);
  }

  let ptr = cdOffset;
  let totalWritten = 0;
  let foundBinaryRel: string | undefined;

  for (let idx = 0; idx < totalEntries; idx += 1) {
    if (ptr + 46 > zipBytes.length || zipBytes.readUInt32LE(ptr) !== 0x02014b50) {
      throw new LinkError("crossdesk_archive_corrupt", "Corrupt ZIP Central Directory entry", 502);
    }
    const method = zipBytes.readUInt16LE(ptr + 10);
    const compSize = zipBytes.readUInt32LE(ptr + 20);
    const uncompSize = zipBytes.readUInt32LE(ptr + 24);
    const nameLen = zipBytes.readUInt16LE(ptr + 28);
    const extraLen = zipBytes.readUInt16LE(ptr + 30);
    const commentLen = zipBytes.readUInt16LE(ptr + 32);
    const localHeaderOffset = zipBytes.readUInt32LE(ptr + 42);

    const rawName = zipBytes.subarray(ptr + 46, ptr + 46 + nameLen).toString("utf8");
    ptr += 46 + nameLen + extraLen + commentLen;

    if (rawName.endsWith("/") || rawName.endsWith("\\")) {
      const safeDir = sanitizeArchiveEntryPath(rawName.replace(/[\\/]+$/, ""));
      if (safeDir) {
        await mkdir(resolve(destDir, ...safeDir.split("/")), { recursive: true, mode: 0o700 });
      }
      continue;
    }

    const safeRel = sanitizeArchiveEntryPath(rawName);
    if (!safeRel) continue;

    if (localHeaderOffset + 30 > zipBytes.length || zipBytes.readUInt32LE(localHeaderOffset) !== 0x04034b50) {
      throw new LinkError("crossdesk_archive_corrupt", "Corrupt ZIP Local File Header", 502);
    }
    const localNameLen = zipBytes.readUInt16LE(localHeaderOffset + 26);
    const localExtraLen = zipBytes.readUInt16LE(localHeaderOffset + 28);
    const dataStart = localHeaderOffset + 30 + localNameLen + localExtraLen;
    if (dataStart + compSize > zipBytes.length) {
      throw new LinkError("crossdesk_archive_corrupt", "Truncated ZIP entry payload", 502);
    }
    if (uncompSize > MAX_UNCOMPRESSED_BYTES || totalWritten + uncompSize > MAX_UNCOMPRESSED_BYTES) {
      throw new LinkError("crossdesk_archive_too_large", "Extracted ZIP archive exceeded safety size cap", 502);
    }

    const compSlice = zipBytes.subarray(dataStart, dataStart + compSize);
    let data: Buffer;
    if (method === 0) {
      data = Buffer.from(compSlice);
    } else if (method === 8) {
      data = inflateRawSync(compSlice, { maxOutputLength: MAX_UNCOMPRESSED_BYTES - totalWritten });
    } else {
      throw new LinkError("crossdesk_archive_unsupported_method", `Unsupported ZIP compression method ${method}`, 502);
    }

    if (data.length !== uncompSize) {
      throw new LinkError("crossdesk_archive_corrupt", `ZIP uncompressed size mismatch for ${safeRel}`, 502);
    }
    totalWritten += data.length;

    const baseName = posixPath.basename(safeRel);
    const isExe = baseName.toLowerCase() === binaryName.toLowerCase()
      || baseName.toLowerCase().endsWith(".exe")
      || baseName.toLowerCase().endsWith(".dll");
    await writeExtractedFile(destDir, safeRel, data, isExe);
    if (baseName.toLowerCase() === binaryName.toLowerCase()) {
      foundBinaryRel = safeRel;
    }
  }

  if (!foundBinaryRel) {
    throw new LinkError("crossdesk_binary_missing_in_archive", `ZIP archive did not contain expected binary ${binaryName}`, 502);
  }
  return foundBinaryRel;
}

async function extractVerifiedArchive(
  archiveBytes: Buffer,
  format: CrossDeskArchiveFormat,
  destDir: string,
  binaryName: string,
): Promise<string> {
  if (format === "tar.zst") {
    const tarBytes = zstdDecompressSync(archiveBytes, { maxOutputLength: MAX_UNCOMPRESSED_BYTES });
    return extractTarBuffer(tarBytes, destDir, binaryName);
  }
  if (format === "tar.gz") {
    const tarBytes = gunzipSync(archiveBytes, { maxOutputLength: MAX_UNCOMPRESSED_BYTES });
    return extractTarBuffer(tarBytes, destDir, binaryName);
  }
  return extractZipBuffer(archiveBytes, destDir, binaryName);
}

export function resolveCrossDeskInstallReceiptPath(sidecarDir: string): string {
  return join(sidecarDir, "install-receipt.json");
}

export function resolveCrossDeskRuntimeRoot(sidecarDir: string): string {
  return join(sidecarDir, "runtime");
}

/** Read and validate an existing CrossDesk install receipt without touching network. */
export async function readVerifiedCrossDeskInstallReceipt(
  sidecarDir: string,
  options: { platformKey?: CrossDeskPlatformKey } = {},
): Promise<{ receipt: CrossDeskInstallReceipt; binaryPath: string } | undefined> {
  const receiptPath = resolveCrossDeskInstallReceiptPath(sidecarDir);
  let raw: unknown;
  try {
    raw = await readPrivateJson(receiptPath, 32 * 1024);
  } catch {
    return undefined;
  }
  if (!isRecord(raw) || raw.schema !== CROSSDESK_INSTALL_RECEIPT_SCHEMA) return undefined;
  const platformKey = cleanStr(raw.platformKey) as CrossDeskPlatformKey | undefined;
  if (!platformKey || (options.platformKey && platformKey !== options.platformKey)) return undefined;
  const slotId = cleanStr(raw.slotId);
  const binaryRelPath = cleanStr(raw.binaryRelPath);
  const sha256 = cleanStr(raw.sha256);
  const version = cleanStr(raw.version) ?? "unknown";
  const asset = cleanStr(raw.asset) ?? "";
  const sourceUrl = cleanStr(raw.sourceUrl) ?? "";
  const installedAt = cleanStr(raw.installedAt) ?? "";
  if (!slotId || !/^[0-9a-f]{12,64}$/i.test(slotId) || !binaryRelPath || !sha256 || !SHA256_HEX_RE.test(sha256)) {
    return undefined;
  }
  const safeRel = sanitizeArchiveEntryPath(binaryRelPath);
  if (!safeRel) return undefined;

  const slotDir = join(resolveCrossDeskRuntimeRoot(sidecarDir), slotId);
  const binaryPath = resolve(slotDir, ...safeRel.split("/"));
  if (!binaryPath.startsWith(resolve(slotDir) + sep)) return undefined;
  try {
    const info = await stat(binaryPath);
    if (!info.isFile() || info.size <= 0) return undefined;
  } catch {
    return undefined;
  }

  return {
    receipt: {
      schema: CROSSDESK_INSTALL_RECEIPT_SCHEMA,
      platformKey,
      version,
      asset,
      sha256: sha256.toLowerCase(),
      slotId,
      binaryRelPath: safeRel,
      sourceUrl,
      installedAt,
    },
    binaryPath,
  };
}

function parseRetryAfterMs(headerValue: string | null, nowMs: number): number | undefined {
  if (!headerValue) return undefined;
  const trimmed = headerValue.trim();
  if (/^\d+$/.test(trimmed)) {
    return Math.min(15_000, Math.max(0, Number.parseInt(trimmed, 10) * 1000));
  }
  const parsedDate = Date.parse(trimmed);
  if (Number.isFinite(parsedDate)) {
    return Math.min(15_000, Math.max(0, parsedDate - nowMs));
  }
  return undefined;
}

function computeJitteredBackoffMs(attempt: number, baseMs: number, randomFn: () => number): number {
  const exp = Math.min(8_000, baseMs * Math.pow(2, attempt));
  const jitterFactor = 0.75 + 0.25 * Math.min(1, Math.max(0, randomFn()));
  return Math.round(exp * jitterFactor);
}

async function abortableSleep(ms: number, signal: AbortSignal): Promise<void> {
  if (ms <= 0) return;
  signal.throwIfAborted();
  await new Promise<void>((resolveSleep, rejectSleep) => {
    const onAbort = () => {
      clearTimeout(timer);
      rejectSleep(signal.reason ?? new Error("Aborted"));
    };
    const timer = setTimeout(() => {
      signal.removeEventListener("abort", onAbort);
      resolveSleep();
    }, ms);
    timer.unref?.();
    signal.addEventListener("abort", onAbort, { once: true });
  });
}

export interface CrossDeskInstallerOptions {
  sidecarDir: string;
  platform?: NodeJS.Platform;
  arch?: string;
  appVersion?: string | null;
  hostDir?: string;
  manifest?: CrossDeskRuntimeManifest;
  manifestPath?: string;
  mirrorBaseUrl?: string;
  includeUpstreamFallback?: boolean;
  env?: NodeJS.ProcessEnv;
  fetchImplementation?: typeof fetch;
  verifyBinaryExecution?: boolean;
  probeBinary?: (binaryPath: string, signal: AbortSignal) => Promise<string>;
  headerTimeoutMs?: number;
  transferTimeoutMs?: number;
  lockLeaseMs?: number;
  lockRenewMs?: number;
  baseBackoffMs?: number;
  maxAttemptsPerUrl?: number;
  checkLockPid?: boolean;
  now?: () => number;
  random?: () => number;
  onStateChange?: (snapshot: CrossDeskInstallSnapshot) => void;
}

/**
 * Single-writer explicit state machine (`SM-R1..SM-R4`) managing on-demand download,
 * SHA-256 verification, atomic slot promotion, executable readback, and stale-slot reaping
 * for `opl-crossdesk-host`.
 */
export class CrossDeskInstaller {
  readonly sidecarDir: string;
  private readonly platform: NodeJS.Platform;
  private readonly arch: string;
  private readonly env: NodeJS.ProcessEnv;
  private readonly fetchImpl: typeof fetch;
  private readonly headerTimeoutMs: number;
  private readonly transferTimeoutMs: number;
  private readonly lockLeaseMs: number;
  private readonly lockRenewMs: number;
  private readonly baseBackoffMs: number;
  private readonly maxAttemptsPerUrl: number;
  private readonly checkLockPid: boolean;
  private readonly now: () => number;
  private readonly random: () => number;
  private readonly options: CrossDeskInstallerOptions;

  private epoch = 0;
  private state: CrossDeskInstallState = "not_installed";
  private progress?: number;
  private downloadedBytes?: number;
  private totalBytes?: number;
  private binaryPath?: string;
  private version?: string;
  private sha256?: string;
  private sourceUrl?: string;
  private error?: string;
  private updatedAt: string;

  private inFlight?: { epoch: number; promise: Promise<string>; abort: AbortController };

  constructor(options: CrossDeskInstallerOptions) {
    this.options = options;
    this.sidecarDir = options.sidecarDir;
    this.platform = options.platform ?? process.platform;
    this.arch = options.arch ?? process.arch;
    this.env = options.env ?? process.env;
    this.fetchImpl = options.fetchImplementation ?? fetch;
    this.headerTimeoutMs = options.headerTimeoutMs ?? DEFAULT_HEADER_TIMEOUT_MS;
    this.transferTimeoutMs = options.transferTimeoutMs ?? DEFAULT_TRANSFER_TIMEOUT_MS;
    this.lockLeaseMs = options.lockLeaseMs ?? DEFAULT_LOCK_LEASE_MS;
    this.lockRenewMs = options.lockRenewMs ?? DEFAULT_LOCK_RENEW_MS;
    this.baseBackoffMs = options.baseBackoffMs ?? DEFAULT_BASE_BACKOFF_MS;
    this.maxAttemptsPerUrl = Math.max(1, options.maxAttemptsPerUrl ?? 2);
    this.checkLockPid = options.checkLockPid !== false;
    this.now = options.now ?? (() => Date.now());
    this.random = options.random ?? (() => Math.random());
    this.updatedAt = new Date(this.now()).toISOString();
  }

  snapshot(): CrossDeskInstallSnapshot {
    return {
      state: this.state,
      epoch: this.epoch,
      ...(this.progress !== undefined ? { progress: this.progress } : {}),
      ...(this.downloadedBytes !== undefined ? { downloadedBytes: this.downloadedBytes } : {}),
      ...(this.totalBytes !== undefined ? { totalBytes: this.totalBytes } : {}),
      ...(this.binaryPath ? { binaryPath: this.binaryPath } : {}),
      ...(this.version ? { version: this.version } : {}),
      ...(this.sha256 ? { sha256: this.sha256 } : {}),
      ...(this.sourceUrl ? { sourceUrl: this.sourceUrl } : {}),
      ...(this.error ? { error: this.error } : {}),
      updatedAt: this.updatedAt,
    };
  }

  /** Inspect disk receipt without downloading; preserves active `downloading`/`verifying`/`failed` state. */
  async refreshFromDisk(): Promise<CrossDeskInstallSnapshot> {
    if (this.state === "downloading" || this.state === "verifying") {
      return this.snapshot();
    }
    const platformKey = resolveCrossDeskPlatformKey(this.platform, this.arch);
    const verified = await readVerifiedCrossDeskInstallReceipt(this.sidecarDir, {
      ...(platformKey ? { platformKey } : {}),
    });
    if (verified) {
      this.state = "installed";
      this.progress = 100;
      this.binaryPath = verified.binaryPath;
      this.version = verified.receipt.version;
      this.sha256 = verified.receipt.sha256;
      this.sourceUrl = verified.receipt.sourceUrl || undefined;
      this.error = undefined;
      this.updatedAt = new Date(this.now()).toISOString();
    } else if (this.state === "installed") {
      this.state = "not_installed";
      this.progress = undefined;
      this.binaryPath = undefined;
      this.version = undefined;
      this.sha256 = undefined;
      this.sourceUrl = undefined;
      this.updatedAt = new Date(this.now()).toISOString();
    }
    return this.snapshot();
  }

  /** Monotonically advance `epoch`, abort any in-flight download, and seal against late callbacks (`SM-R1`). */
  async cancel(): Promise<CrossDeskInstallSnapshot> {
    this.epoch += 1;
    const active = this.inFlight;
    this.inFlight = undefined;
    if (active) {
      active.abort.abort(new LinkError("crossdesk_install_cancelled", "CrossDesk download was cancelled", 499));
      await active.promise.catch(() => {});
    }
    const platformKey = resolveCrossDeskPlatformKey(this.platform, this.arch);
    const verified = await readVerifiedCrossDeskInstallReceipt(this.sidecarDir, {
      ...(platformKey ? { platformKey } : {}),
    });
    if (verified) {
      this.state = "installed";
      this.progress = 100;
      this.binaryPath = verified.binaryPath;
      this.version = verified.receipt.version;
      this.sha256 = verified.receipt.sha256;
      this.error = undefined;
    } else {
      this.state = "not_installed";
      this.progress = undefined;
      this.downloadedBytes = undefined;
      this.totalBytes = undefined;
      this.binaryPath = undefined;
      this.error = undefined;
    }
    this.updatedAt = new Date(this.now()).toISOString();
    this.options.onStateChange?.(this.snapshot());
    return this.snapshot();
  }

  private transition(
    expectedEpoch: number,
    nextState: CrossDeskInstallState,
    patch: {
      progress?: number;
      downloadedBytes?: number;
      totalBytes?: number;
      binaryPath?: string;
      version?: string;
      sha256?: string;
      sourceUrl?: string;
      error?: string;
    } = {},
  ): boolean {
    if (expectedEpoch !== this.epoch) {
      return false;
    }
    this.state = nextState;
    this.progress = patch.progress;
    this.downloadedBytes = patch.downloadedBytes;
    this.totalBytes = patch.totalBytes;
    if (patch.binaryPath !== undefined) this.binaryPath = patch.binaryPath || undefined;
    if (patch.version !== undefined) this.version = patch.version || undefined;
    if (patch.sha256 !== undefined) this.sha256 = patch.sha256 || undefined;
    if (patch.sourceUrl !== undefined) this.sourceUrl = patch.sourceUrl || undefined;
    this.error = patch.error;
    this.updatedAt = new Date(this.now()).toISOString();
    this.options.onStateChange?.(this.snapshot());
    return true;
  }

  /**
   * Ensure a SHA-256-verified `opl-crossdesk-host` binary is installed and executable.
   * Coalesces concurrent in-process callers and enforces cross-process exclusive lock + lease renewal.
   */
  async ensureInstalled(): Promise<string> {
    if (this.inFlight && this.inFlight.epoch === this.epoch) {
      return this.inFlight.promise;
    }

    const platformKey = resolveCrossDeskPlatformKey(this.platform, this.arch);
    if (!platformKey) {
      throw new LinkError(
        "crossdesk_platform_unsupported",
        `On-demand CrossDesk host download is not supported on ${this.platform}-${this.arch}`,
        501,
      );
    }

    this.epoch += 1;
    const runEpoch = this.epoch;
    const abort = new AbortController();

    const promise = (async () => {
      const existing = await readVerifiedCrossDeskInstallReceipt(this.sidecarDir, { platformKey });
      if (existing) {
        this.transition(runEpoch, "installed", {
          progress: 100,
          binaryPath: existing.binaryPath,
          version: existing.receipt.version,
          sha256: existing.receipt.sha256,
          sourceUrl: existing.receipt.sourceUrl,
        });
        return existing.binaryPath;
      }
      this.transition(runEpoch, "downloading", { progress: 0 });
      return this.runInstallFlow(runEpoch, platformKey, abort.signal);
    })().finally(() => {
      if (this.inFlight?.epoch === runEpoch) {
        this.inFlight = undefined;
      }
    });
    this.inFlight = { epoch: runEpoch, promise, abort };
    return promise;
  }

  private lockFilePath(): string {
    return join(this.sidecarDir, "install.lock");
  }

  private async writeLockAtomically(record: InstallLockRecord): Promise<void> {
    const lockPath = this.lockFilePath();
    const tempPath = `${lockPath}.${randomUUID()}.tmp`;
    try {
      const fh = await open(tempPath, "wx", 0o600);
      try {
        await fh.writeFile(`${JSON.stringify(record)}\n`, "utf8");
        await fh.sync();
      } finally {
        await fh.close();
      }
      await rename(tempPath, lockPath);
    } finally {
      await rm(tempPath, { force: true }).catch(() => {});
    }
  }

  private async readLockRecord(): Promise<InstallLockRecord | undefined> {
    try {
      const raw = await readFile(this.lockFilePath(), "utf8");
      const parsed: unknown = JSON.parse(raw);
      if (!isRecord(parsed)) return undefined;
      const pid = typeof parsed.pid === "number" && Number.isInteger(parsed.pid) ? parsed.pid : undefined;
      const lockId = cleanStr(parsed.lockId);
      const acquiredAtMs = typeof parsed.acquiredAtMs === "number" ? parsed.acquiredAtMs : undefined;
      const leaseExpiresAtMs = typeof parsed.leaseExpiresAtMs === "number" ? parsed.leaseExpiresAtMs : undefined;
      if (!pid || !lockId || acquiredAtMs === undefined || leaseExpiresAtMs === undefined) return undefined;
      return { pid, lockId, acquiredAtMs, leaseExpiresAtMs };
    } catch {
      return undefined;
    }
  }

  private async acquireExclusiveLock(): Promise<{ lockId: string; release: () => Promise<void> }> {
    await privateDirectory(this.sidecarDir);
    const lockPath = this.lockFilePath();
    const lockId = randomUUID();
    const nowMs = this.now();
    const nextRecord: InstallLockRecord = {
      pid: process.pid,
      lockId,
      acquiredAtMs: nowMs,
      leaseExpiresAtMs: nowMs + this.lockLeaseMs,
    };

    try {
      const fh = await open(lockPath, "wx", 0o600);
      try {
        await fh.writeFile(`${JSON.stringify(nextRecord)}\n`, "utf8");
        await fh.sync();
      } finally {
        await fh.close();
      }
    } catch (error) {
      if (errorCode(error) !== "EEXIST") throw error;
      const current = await this.readLockRecord();
      const checkNow = this.now();
      const holderAlive = current
        ? (this.checkLockPid ? (current.pid === process.pid || isPidAlive(current.pid)) : true)
        : false;
      if (current && holderAlive && checkNow < current.leaseExpiresAtMs) {
        throw new LinkError(
          "crossdesk_install_busy",
          `Another CrossDesk installer holds exclusive lock ${current.lockId}`,
          409,
        );
      }
      // Stale lease or crashed holder: preempt via atomic temp + fsync + rename and verify CAS ownership.
      await this.writeLockAtomically(nextRecord);
      const readback = await this.readLockRecord();
      if (readback?.lockId !== lockId) {
        throw new LinkError("crossdesk_install_busy", "Lost exclusive lock preemption race", 409);
      }
    }

    let released = false;
    let inFlightRenewal: Promise<void> | undefined;
    const renewTimer = setInterval(() => {
      if (released || inFlightRenewal) return;
      const renewal = (async () => {
        const current = await this.readLockRecord();
        if (released || current?.lockId !== lockId) return;
        const t = this.now();
        if (released) return;
        await this.writeLockAtomically({
          ...nextRecord,
          leaseExpiresAtMs: t + this.lockLeaseMs,
        }).catch(() => {});
      })().finally(() => {
        if (inFlightRenewal === renewal) {
          inFlightRenewal = undefined;
        }
      });
      inFlightRenewal = renewal;
    }, this.lockRenewMs);
    renewTimer.unref?.();

    return {
      lockId,
      release: async () => {
        if (released) return;
        released = true;
        clearInterval(renewTimer);
        if (inFlightRenewal) {
          await inFlightRenewal.catch(() => {});
        }
        const current = await this.readLockRecord();
        if (current?.lockId === lockId) {
          await rm(lockPath, { force: true }).catch(() => {});
        }
      },
    };
  }

  private async cleanupStaleStagingDirs(): Promise<void> {
    const entries = await readdir(this.sidecarDir, { withFileTypes: true }).catch(() => []);
    for (const entry of entries) {
      if (entry.name.startsWith("staging-") || entry.name.endsWith(".archive.tmp")) {
        await rm(join(this.sidecarDir, entry.name), { recursive: true, force: true }).catch(() => {});
      }
    }
  }

  private async reapObsoleteRuntimeSlots(keepSlotId: string): Promise<void> {
    const runtimeRoot = resolveCrossDeskRuntimeRoot(this.sidecarDir);
    const entries = await readdir(runtimeRoot, { withFileTypes: true }).catch(() => []);
    for (const entry of entries) {
      if (entry.name === keepSlotId) continue;
      await rm(join(runtimeRoot, entry.name), { recursive: true, force: true }).catch(() => {});
    }
  }

  private async defaultProbeBinary(binaryPath: string, signal: AbortSignal): Promise<string> {
    if (this.options.verifyBinaryExecution === false) return "verified";
    const { stdout, stderr } = await execFile(binaryPath, ["--version"], {
      timeout: 8_000,
      windowsHide: true,
      signal,
      env: this.env,
    });
    const combined = `${stdout ?? ""}\n${stderr ?? ""}`.trim();
    return combined.split(/\r?\n/)[0]?.trim() || "verified";
  }

  private async downloadFromUrl(
    url: string,
    expectedSizeBytes: number | undefined,
    runEpoch: number,
    signal: AbortSignal,
  ): Promise<{ bytes: Buffer; sha256: string }> {
    signal.throwIfAborted();
    if (runEpoch !== this.epoch) {
      throw new LinkError("crossdesk_install_superseded", "Superseded by newer install epoch", 409);
    }

    const headerAbort = new AbortController();
    const headerTimer = setTimeout(() => {
      headerAbort.abort(new LinkError("crossdesk_download_header_timeout", `Header timeout fetching ${url}`, 504));
    }, this.headerTimeoutMs);
    headerTimer.unref?.();

    const transferAbort = new AbortController();
    const transferTimer = setTimeout(() => {
      transferAbort.abort(new LinkError("crossdesk_download_transfer_timeout", `Transfer timeout fetching ${url}`, 504));
    }, this.transferTimeoutMs);
    transferTimer.unref?.();

    const combinedSignal = AbortSignal.any([signal, headerAbort.signal, transferAbort.signal]);
    try {
      const response = await this.fetchImpl(url, {
        method: "GET",
        redirect: "follow",
        signal: combinedSignal,
        headers: { "user-agent": "opl-fleet-bridge-crossdesk-installer/1.0" },
      });
      clearTimeout(headerTimer);

      if (!response.ok) {
        const retryAfterMs = parseRetryAfterMs(response.headers.get("retry-after"), this.now());
        await response.body?.cancel().catch(() => {});
        const err = new LinkError(
          `crossdesk_http_${response.status}`,
          `HTTP ${response.status} from ${url}`,
          response.status,
        ) as LinkError & { retryable?: boolean; retryAfterMs?: number };
        err.retryable = response.status === 429 || response.status >= 500;
        err.retryAfterMs = retryAfterMs;
        throw err;
      }

      const contentLenHeader = response.headers.get("content-length");
      const contentLen = contentLenHeader && /^\d+$/.test(contentLenHeader)
        ? Number.parseInt(contentLenHeader, 10)
        : undefined;
      const totalBytes = expectedSizeBytes ?? contentLen;
      if (totalBytes !== undefined && totalBytes > MAX_ARCHIVE_BYTES) {
        await response.body?.cancel().catch(() => {});
        throw new LinkError("crossdesk_archive_too_large", "Remote CrossDesk archive exceeds max allowed size", 502);
      }

      const hasher = createHash("sha256");
      const chunks: Buffer[] = [];
      let downloaded = 0;

      if (response.body) {
        for await (const rawChunk of response.body as unknown as AsyncIterable<Uint8Array>) {
          combinedSignal.throwIfAborted();
          if (runEpoch !== this.epoch) {
            throw new LinkError("crossdesk_install_superseded", "Superseded by newer install epoch", 409);
          }
          const buf = Buffer.from(rawChunk);
          downloaded += buf.length;
          if (downloaded > MAX_ARCHIVE_BYTES || (expectedSizeBytes !== undefined && downloaded > expectedSizeBytes)) {
            throw new LinkError("crossdesk_archive_too_large", "Downloaded bytes exceeded expected size", 502);
          }
          hasher.update(buf);
          chunks.push(buf);
          const pct = totalBytes && totalBytes > 0
            ? Math.min(90, Math.max(1, Math.round((downloaded / totalBytes) * 90)))
            : undefined;
          this.transition(runEpoch, "downloading", {
            progress: pct,
            downloadedBytes: downloaded,
            totalBytes,
            sourceUrl: url,
          });
        }
      } else {
        const buf = Buffer.from(await response.arrayBuffer());
        downloaded = buf.length;
        if (downloaded > MAX_ARCHIVE_BYTES) {
          throw new LinkError("crossdesk_archive_too_large", "Downloaded bytes exceeded max cap", 502);
        }
        hasher.update(buf);
        chunks.push(buf);
      }

      if (expectedSizeBytes !== undefined && downloaded !== expectedSizeBytes) {
        throw new LinkError(
          "crossdesk_size_mismatch",
          `Downloaded byte length ${downloaded} did not match pinned size ${expectedSizeBytes}`,
          502,
        );
      }

      return {
        bytes: Buffer.concat(chunks, downloaded),
        sha256: hasher.digest("hex").toLowerCase(),
      };
    } finally {
      clearTimeout(headerTimer);
      clearTimeout(transferTimer);
    }
  }

  private async runInstallFlow(
    runEpoch: number,
    platformKey: CrossDeskPlatformKey,
    signal: AbortSignal,
  ): Promise<string> {
    let lock: Awaited<ReturnType<CrossDeskInstaller["acquireExclusiveLock"]>> | undefined;
    let stagingDir: string | undefined;
    try {
      lock = await this.acquireExclusiveLock();
      signal.throwIfAborted();
      if (runEpoch !== this.epoch) {
        throw new LinkError("crossdesk_install_superseded", "Superseded before download start", 409);
      }

      // Re-check receipt inside the exclusive lock in case a previous holder just finished committing.
      const afterLockExisting = await readVerifiedCrossDeskInstallReceipt(this.sidecarDir, { platformKey });
      if (afterLockExisting) {
        this.transition(runEpoch, "installed", {
          progress: 100,
          binaryPath: afterLockExisting.binaryPath,
          version: afterLockExisting.receipt.version,
          sha256: afterLockExisting.receipt.sha256,
          sourceUrl: afterLockExisting.receipt.sourceUrl,
        });
        return afterLockExisting.binaryPath;
      }

      await this.cleanupStaleStagingDirs();

      const candidates = await resolveCrossDeskDownloadCandidates({
        platform: this.platform,
        arch: this.arch,
        appVersion: this.options.appVersion,
        manifest: this.options.manifest,
        manifestPath: this.options.manifestPath,
        hostDir: this.options.hostDir,
        mirrorBaseUrl: this.options.mirrorBaseUrl,
        includeUpstreamFallback: this.options.includeUpstreamFallback,
        env: this.env,
      });
      if (candidates.length === 0) {
        throw new LinkError("crossdesk_manifest_empty", `No verified CrossDesk package configured for ${platformKey}`, 503);
      }

      let downloadedArchive: {
        bytes: Buffer;
        sha256: string;
        sourceUrl: string;
        candidate: CrossDeskArchiveCandidate;
      } | undefined;
      const attemptErrors: string[] = [];

      outer: for (const candidate of candidates) {
        for (const url of candidate.urls) {
          for (let attempt = 0; attempt < this.maxAttemptsPerUrl; attempt += 1) {
            signal.throwIfAborted();
            if (runEpoch !== this.epoch) {
              throw new LinkError("crossdesk_install_superseded", "Superseded during candidate loop", 409);
            }
            try {
              const res = await this.downloadFromUrl(url, candidate.sizeBytes, runEpoch, signal);
              if (res.sha256 !== candidate.sha256.toLowerCase()) {
                throw new LinkError(
                  "crossdesk_sha256_mismatch",
                  `SHA-256 mismatch from ${url} (expected ${candidate.sha256}, got ${res.sha256})`,
                  502,
                );
              }
              downloadedArchive = {
                bytes: res.bytes,
                sha256: res.sha256,
                sourceUrl: url,
                candidate,
              };
              break outer;
            } catch (error) {
              if (signal.aborted || runEpoch !== this.epoch) throw error;
              const msg = error instanceof Error ? error.message : String(error);
              attemptErrors.push(msg);
              const retryable = error instanceof LinkError
                ? Boolean((error as LinkError & { retryable?: boolean }).retryable)
                  || error.code === "crossdesk_download_header_timeout"
                  || error.code === "crossdesk_download_transfer_timeout"
                : true;
              if (!retryable || attempt + 1 >= this.maxAttemptsPerUrl) {
                break;
              }
              const retryAfter = (error as { retryAfterMs?: number }).retryAfterMs;
              const sleepMs = retryAfter ?? computeJitteredBackoffMs(attempt, this.baseBackoffMs, this.random);
              await abortableSleep(sleepMs, signal);
            }
          }
        }
      }

      if (!downloadedArchive) {
        throw new LinkError(
          "crossdesk_download_failed",
          `Failed to download verified opl-crossdesk-host: ${attemptErrors.at(-1) ?? "all mirrors unreachable"}`,
          503,
        );
      }

      signal.throwIfAborted();
      if (!this.transition(runEpoch, "verifying", {
        progress: 95,
        sha256: downloadedArchive.sha256,
        sourceUrl: downloadedArchive.sourceUrl,
      })) {
        throw new LinkError("crossdesk_install_superseded", "Superseded before archive extraction", 409);
      }

      stagingDir = join(this.sidecarDir, `staging-${randomUUID()}`);
      await mkdir(stagingDir, { recursive: true, mode: 0o700 });
      const binaryRelPath = await extractVerifiedArchive(
        downloadedArchive.bytes,
        downloadedArchive.candidate.format,
        stagingDir,
        downloadedArchive.candidate.binary,
      );

      const stagedBinaryPath = resolve(stagingDir, ...binaryRelPath.split("/"));
      const probeFn = this.options.probeBinary ?? ((bin, sig) => this.defaultProbeBinary(bin, sig));
      const probedVersion = await probeFn(stagedBinaryPath, signal);

      signal.throwIfAborted();
      if (runEpoch !== this.epoch) {
        throw new LinkError("crossdesk_install_superseded", "Superseded after binary probe", 409);
      }

      // Verify we still own the exclusive lock before committing slot & receipt (`SM-R2` CAS).
      const lockCheck = await this.readLockRecord();
      if (lockCheck?.lockId !== lock.lockId) {
        throw new LinkError("crossdesk_install_lock_lost", "Lost exclusive install lock before commit", 409);
      }

      const slotId = downloadedArchive.sha256.slice(0, 16);
      const runtimeRoot = resolveCrossDeskRuntimeRoot(this.sidecarDir);
      await mkdir(runtimeRoot, { recursive: true, mode: 0o700 });
      const slotDir = join(runtimeRoot, slotId);
      await rm(slotDir, { recursive: true, force: true });
      await rename(stagingDir, slotDir);
      stagingDir = undefined;

      const receipt: CrossDeskInstallReceipt = {
        schema: CROSSDESK_INSTALL_RECEIPT_SCHEMA,
        platformKey,
        version: probedVersion || downloadedArchive.candidate.version,
        asset: downloadedArchive.candidate.asset,
        sha256: downloadedArchive.sha256,
        slotId,
        binaryRelPath,
        sourceUrl: downloadedArchive.sourceUrl,
        installedAt: new Date(this.now()).toISOString(),
      };
      await writePrivateJson(resolveCrossDeskInstallReceiptPath(this.sidecarDir), receipt);

      // `SM-R3`: Read back receipt and target binary on disk BEFORE transitioning to `installed` or reaping old slots.
      const readback = await readVerifiedCrossDeskInstallReceipt(this.sidecarDir, { platformKey });
      if (!readback || readback.receipt.sha256 !== downloadedArchive.sha256) {
        throw new LinkError("crossdesk_receipt_readback_failed", "Install receipt readback verification failed", 500);
      }

      await this.reapObsoleteRuntimeSlots(slotId);

      if (!this.transition(runEpoch, "installed", {
        progress: 100,
        binaryPath: readback.binaryPath,
        version: readback.receipt.version,
        sha256: readback.receipt.sha256,
        sourceUrl: readback.receipt.sourceUrl,
      })) {
        throw new LinkError("crossdesk_install_superseded", "Superseded at terminal transition", 409);
      }

      return readback.binaryPath;
    } catch (error) {
      if (stagingDir) {
        await rm(stagingDir, { recursive: true, force: true }).catch(() => {});
      }
      const message = error instanceof Error ? error.message : "Failed to install CrossDesk runtime";
      this.transition(runEpoch, "failed", { error: message });
      throw error;
    } finally {
      await lock?.release();
    }
  }
}
