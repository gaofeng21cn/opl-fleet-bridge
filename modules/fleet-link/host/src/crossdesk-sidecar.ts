import { execFile as execFileCallback, spawn, type ChildProcess } from "node:child_process";
import { randomBytes, randomUUID } from "node:crypto";
import { existsSync } from "node:fs";
import { mkdir, open, readFile, rename, rm, stat } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, join, posix as posixPath, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import {
  CrossDeskInstaller,
  readVerifiedCrossDeskInstallReceipt,
  resolveCrossDeskPlatformKey,
  type CrossDeskInstallerOptions,
  type CrossDeskInstallState,
} from "./crossdesk-installer.js";
import { errorCode, findBinary, privateDirectory } from "./runtime.js";
import { LinkError, required } from "./types.js";

const execFile = promisify(execFileCallback);

export const DEFAULT_CROSSDESK_HOST = "desk.medopl.com";
export const DEFAULT_CROSSDESK_PORT = 443;

const CROSSDESK_PASSWORD_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789";
const CROSSDESK_PASSWORD_RE = /^[A-Za-z0-9]{6}$/;
const DEVICE_ID_RE = /^[A-Za-z0-9_-]{6,32}$/;
const RESTART_DELAYS_MS = [2000, 5000, 15000, 30000, 60000];
const STATUS_POLL_FAST_MS = 1000;
const STATUS_POLL_STEADY_MS = 5000;

export type CrossDeskSidecarMode = "auto" | "embedded" | "legacy";

export interface CrossDeskPermissions {
  screenRecording?: boolean;
  accessibility?: boolean;
}

export interface CrossDeskSidecarStatus {
  managed: boolean;
  running: boolean;
  connected: boolean;
  legacyPreserved: boolean;
  unattendedService?: boolean;
  installState?: CrossDeskInstallState;
  installProgress?: number;
  installError?: string;
  deviceId?: string;
  serverHost?: string;
  serverPort?: number;
  hasManagedPassword: boolean;
  passwordApplied?: boolean;
  permissions?: CrossDeskPermissions;
  configPath?: string;
  binaryPath?: string;
  pid?: number;
  lastError?: string;
  updatedAt?: string;
}

export interface LegacyCrossDeskDetection {
  detected: boolean;
  binaryFound: boolean;
  hasCache: boolean;
  selfHosted: boolean;
  configPath: string;
  binaryPath?: string;
  serverHost?: string;
  serverPort?: number;
}

export interface ParsedCrossDeskIni {
  enableSelfHosted?: boolean;
  signalServerHost?: string;
  signalServerPort?: number;
}

export interface CrossDeskSidecarOptions {
  dataDir: string;
  serverHost?: string;
  serverPort?: number;
  mode?: CrossDeskSidecarMode;
  password?: string;
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
  arch?: string;
  appVersion?: string | null;
  home?: string;
  binaryOverride?: string | null;
  legacyBinaryOverride?: string | null;
  hostDir?: string;
  allowOnDemandDownload?: boolean;
  installerOptions?: Partial<CrossDeskInstallerOptions>;
  onReady?: (info: {
    deviceId: string;
    password: string;
    serverHost: string;
    serverPort: number;
  }) => void | Promise<void>;
}

function cleanString(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

export function windowsPathToWsl(rawPath: string): string | undefined {
  const normalized = rawPath.trim().replace(/\\/g, "/");
  const match = /^([a-zA-Z]):\/(.*)$/.exec(normalized);
  if (match) return posixPath.join("/mnt", match[1].toLowerCase(), match[2]);
  if (normalized.startsWith("/")) return normalized;
  return undefined;
}

export function isWsl(platform: NodeJS.Platform = process.platform, env: NodeJS.ProcessEnv = process.env): boolean {
  if (platform !== "linux") return false;
  if (cleanString(env.WSL_DISTRO_NAME) || cleanString(env.WSL_INTEROP)) return true;
  if (env.OPL_DISABLE_WSL_PROBE === "1") return false;
  try {
    return existsSync("/proc/sys/fs/binfmt_misc/WSLInterop");
  } catch {
    return false;
  }
}

export function normalizeCrossDeskDeviceId(raw: unknown): string | undefined {
  const cleaned = cleanString(raw);
  if (!cleaned) return undefined;
  const compact = cleaned.replace(/\s+/g, "");
  return DEVICE_ID_RE.test(compact) ? compact : undefined;
}

export function isValidCrossDeskPassword(value: unknown): value is string {
  return typeof value === "string" && CROSSDESK_PASSWORD_RE.test(value);
}

/** Generate a 6-character ASCII alphanumeric password accepted by both opl-crossdesk-host and opl-desk. */
export function generateCrossDeskPassword(): string {
  const random = randomBytes(6);
  let out = "";
  for (let i = 0; i < 6; i += 1) {
    out += CROSSDESK_PASSWORD_ALPHABET[random[i]! % CROSSDESK_PASSWORD_ALPHABET.length];
  }
  return out;
}

/** Resolve CrossDesk config.ini path across macOS, Windows, WSL, and Linux. */
export async function resolveCrossDeskConfigPath(options: {
  platform?: NodeJS.Platform;
  env?: NodeJS.ProcessEnv;
  home?: string;
} = {}): Promise<string> {
  const platform = options.platform ?? process.platform;
  const env = options.env ?? process.env;
  const resolvedHome = options.home ?? (cleanString(env.HOME) || homedir());

  if (platform === "win32") {
    const localAppData = cleanString(env.LOCALAPPDATA) ?? join(resolvedHome, "AppData", "Local");
    return join(localAppData, "CrossDesk", "config.ini");
  }
  if (isWsl(platform, env)) {
    const overrideLocal = cleanString(env.OPL_WINDOWS_LOCALAPPDATA);
    const convertedOverride = overrideLocal ? windowsPathToWsl(overrideLocal) : undefined;
    if (convertedOverride) {
      return posixPath.join(convertedOverride, "CrossDesk", "config.ini");
    }
    try {
      const { stdout } = await execFile("cmd.exe", ["/c", "echo", "%LOCALAPPDATA%"], { timeout: 3000, windowsHide: true, env });
      const rawLocal = cleanString(stdout.split(/\r?\n/)[0]);
      if (rawLocal && !rawLocal.includes("%LOCALAPPDATA%")) {
        const wslLocal = windowsPathToWsl(rawLocal);
        if (wslLocal && existsSync(posixPath.dirname(wslLocal))) {
          return posixPath.join(wslLocal, "CrossDesk", "config.ini");
        }
      }
    } catch {
      // Fall back to Linux XDG cache path if cmd.exe is unavailable in WSL.
    }
  }
  const cacheHome = cleanString(env.XDG_CACHE_HOME) ?? join(resolvedHome, ".cache");
  return join(cacheHome, "CrossDesk", "config.ini");
}

/** Locate official CrossDesk desktop binary across macOS, Windows, WSL, and Linux PATH. */
export async function findCrossDeskBinary(options: {
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
} = {}): Promise<string | undefined> {
  const env = options.env ?? process.env;
  const platform = options.platform ?? process.platform;
  const explicit = cleanString(env.OPL_CROSSDESK_BIN);
  if (explicit) return findBinary(explicit, env);
  if (platform === "darwin") {
    const macBinary = await findBinary("/Applications/CrossDesk.app/Contents/MacOS/CrossDesk", env);
    if (macBinary) return macBinary;
  } else if (platform === "win32") {
    const winBinary = await findBinary("C:\\Program Files\\CrossDesk\\CrossDesk.exe", env);
    if (winBinary) return winBinary;
  } else if (isWsl(platform, env)) {
    const wslWinBin = "/mnt/c/Program Files/CrossDesk/CrossDesk.exe";
    try {
      if ((await stat(wslWinBin)).isFile()) return wslWinBin;
    } catch { /* Fall through to native PATH lookup. */ }
  }
  return findBinary("crossdesk", env);
}

export async function readCrossDeskIni(filePath: string): Promise<ParsedCrossDeskIni | undefined> {
  let content: string;
  try {
    content = await readFile(filePath, "utf8");
  } catch {
    return undefined;
  }
  const cleanContent = content.replace(/^\uFEFF/, "");
  const out: ParsedCrossDeskIni = {};
  let section = "";
  for (const rawLine of cleanContent.split(/\r?\n/)) {
    const trimmed = rawLine.trim();
    if (!trimmed || trimmed.startsWith("#") || trimmed.startsWith(";")) continue;
    const secMatch = /^\[([^\]]+)\]$/.exec(trimmed);
    if (secMatch) {
      section = secMatch[1].trim().toLowerCase();
      continue;
    }
    if (section && section !== "settings") continue;
    const eqIdx = trimmed.indexOf("=");
    if (eqIdx === -1) continue;
    const key = trimmed.slice(0, eqIdx).trim();
    const val = trimmed.slice(eqIdx + 1).trim();
    if (key === "enable_self_hosted") {
      out.enableSelfHosted = /^(true|1|yes)$/i.test(val);
    } else if (key === "signal_server_host" && val) {
      out.signalServerHost = val;
    } else if (key === "signal_server_port") {
      const parsedPort = Number.parseInt(val, 10);
      if (Number.isInteger(parsedPort) && parsedPort > 0 && parsedPort <= 65535) {
        out.signalServerPort = parsedPort;
      }
    }
  }
  return out;
}

export async function writeCrossDeskIni(
  filePath: string,
  { serverHost, serverPort, selfHosted = true }: { serverHost: string; serverPort: number; selfHosted?: boolean },
): Promise<void> {
  const existing = await readFile(filePath, "utf8").catch(() => "");
  const cleanHost = serverHost.replace(/[\r\n\0]/g, "").trim();
  const hasBom = existing.startsWith("\uFEFF");
  const rawBody = hasBom ? existing.slice(1) : existing;
  const lines = rawBody ? rawBody.replace(/\r\n/g, "\n").split("\n") : [];
  while (lines.length > 0 && lines.at(-1) === "") lines.pop();

  const managed = new Map<string, string>([
    ["enable_self_hosted", selfHosted ? "true" : "false"],
    ["signal_server_host", cleanHost],
    ["signal_server_port", String(serverPort)],
  ]);

  const settingsStart = lines.findIndex(line => line.trim().toLowerCase() === "[settings]");
  let nextLines: string[];
  if (settingsStart === -1) {
    nextLines = [
      ...lines,
      ...(lines.length > 0 ? [""] : []),
      "[Settings]",
      ...Array.from(managed.entries()).map(([k, v]) => `${k} = ${v}`),
    ];
  } else {
    let settingsEnd = lines.findIndex((line, idx) => idx > settingsStart && /^\[[^\]]+\]\s*$/.test(line.trim()));
    if (settingsEnd === -1) settingsEnd = lines.length;
    const seen = new Set<string>();
    const before = lines.slice(0, settingsStart + 1);
    const body = lines.slice(settingsStart + 1, settingsEnd).map(line => {
      const eqIdx = line.indexOf("=");
      if (eqIdx === -1) return line;
      const key = line.slice(0, eqIdx).trim();
      if (managed.has(key)) {
        seen.add(key);
        return `${key} = ${managed.get(key)}`;
      }
      return line;
    });
    while (body.length > 0 && body.at(-1) === "") body.pop();
    for (const [k, v] of managed.entries()) {
      if (!seen.has(k)) body.push(`${k} = ${v}`);
    }
    const after = lines.slice(settingsEnd);
    nextLines = [...before, ...body, ...(after.length > 0 ? ["", ...after] : [])];
  }

  const output = (hasBom ? "\uFEFF" : "") + nextLines.join("\n") + "\n";
  await mkdir(dirname(filePath), { recursive: true, mode: 0o700 });
  const tempPath = `${filePath}.${randomUUID()}.tmp`;
  try {
    const file = await open(tempPath, "wx", 0o600);
    try {
      await file.writeFile(output, "utf8");
      await file.sync();
    } finally {
      await file.close();
    }
    await rename(tempPath, filePath);
  } finally {
    await rm(tempPath, { force: true });
  }
}

export function resolveCrossDeskSidecarDir(dataDir: string): string {
  return join(dataDir, "crossdesk-host");
}

const WINDOWS_UNATTENDED_STATUS_MAX_AGE_MS = 60_000;

/** Resolve Windows SYSTEM service unattended host directory across native win32 and WSL2. */
export function resolveWindowsUnattendedHostDir(options: {
  platform?: NodeJS.Platform;
  env?: NodeJS.ProcessEnv;
} = {}): string | undefined {
  const platform = options.platform ?? process.platform;
  const env = options.env ?? process.env;
  if (platform === "win32") {
    const programData = cleanString(env.OPL_WINDOWS_PROGRAMDATA) ?? cleanString(env.PROGRAMDATA) ?? "C:\\ProgramData";
    return join(programData, "CrossDeskUnattended", "host");
  }
  if (isWsl(platform, env)) {
    const override = cleanString(env.OPL_WINDOWS_PROGRAMDATA);
    const converted = override ? windowsPathToWsl(override) : undefined;
    if (converted) return posixPath.join(converted, "CrossDeskUnattended", "host");
    if (existsSync("/mnt/c/ProgramData")) {
      return "/mnt/c/ProgramData/CrossDeskUnattended/host";
    }
  }
  return undefined;
}

/** Read an active Windows SYSTEM unattended CrossDesk service status fail-open. */
export async function readActiveWindowsServiceStatus(options: {
  platform?: NodeJS.Platform;
  env?: NodeJS.ProcessEnv;
  nowMs?: number;
} = {}): Promise<{ dir: string; status: ParsedSidecarStatusFile } | undefined> {
  const platform = options.platform ?? process.platform;
  const dir = resolveWindowsUnattendedHostDir({ platform, env: options.env });
  if (!dir) return undefined;
  const parsed = await readCrossDeskSidecarStatusFile(dir, { checkPid: platform === "win32" });
  if (!parsed || parsed.unattendedService !== true || parsed.running !== true) {
    return undefined;
  }
  if (parsed.updatedAt) {
    const updatedMs = Date.parse(parsed.updatedAt);
    const nowMs = options.nowMs ?? Date.now();
    if (Number.isFinite(updatedMs) && nowMs - updatedMs > WINDOWS_UNATTENDED_STATUS_MAX_AGE_MS) {
      return undefined;
    }
  }
  return { dir, status: parsed };
}

function ancestorDirs(startDir: string, depth = 6): string[] {
  const dirs: string[] = [];
  let current = resolve(startDir);
  for (let i = 0; i < depth; i += 1) {
    dirs.push(current);
    const parent = dirname(current);
    if (parent === current) break;
    current = parent;
  }
  return dirs;
}

/** Locate an installed on-demand or bundled headless `opl-crossdesk-host` binary without touching network. */
export async function findBundledCrossDeskHostBinary(options: {
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
  arch?: string;
  hostDir?: string;
  dataDir?: string;
} = {}): Promise<string | undefined> {
  const env = options.env ?? process.env;
  const platform = options.platform ?? process.platform;
  const exeName = platform === "win32" ? "opl-crossdesk-host.exe" : "opl-crossdesk-host";

  const explicit = cleanString(env.OPL_CROSSDESK_HOST_BIN);
  if (explicit) {
    const found = await findBinary(explicit, env);
    if (found) return found;
  }

  if (options.dataDir) {
    const platformKey = resolveCrossDeskPlatformKey(platform, options.arch ?? process.arch);
    const verified = await readVerifiedCrossDeskInstallReceipt(
      resolveCrossDeskSidecarDir(options.dataDir),
      { ...(platformKey ? { platformKey } : {}) },
    );
    if (verified?.binaryPath) {
      const found = await findBinary(verified.binaryPath, env);
      if (found) return found;
    }
  }

  const startDirs = options.hostDir
    ? [options.hostDir]
    : [
      dirname(process.execPath),
      dirname(fileURLToPath(import.meta.url)),
    ];
  const candidateRelatives = platform === "win32"
    ? [
      join("helpers", "crossdesk-host", exeName),
      join("Helpers", "crossdesk-host", exeName),
      join("Helpers", exeName),
    ]
    : [
      join("Helpers", exeName),
      join("Contents", "Helpers", exeName),
      join("helpers", "crossdesk-host", exeName),
    ];

  const seen = new Set<string>();
  for (const base of startDirs) {
    for (const dir of ancestorDirs(base)) {
      for (const rel of candidateRelatives) {
        const candidate = join(dir, rel);
        if (seen.has(candidate)) continue;
        seen.add(candidate);
        const found = await findBinary(candidate, env);
        if (found) return found;
      }
    }
  }

  return findBinary(exeName, env);
}

/** Detect an existing official CrossDesk installation without reading secrets or mutating files. */
export async function detectLegacyCrossDesk(options: {
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
  home?: string;
  binaryOverride?: string | null;
} = {}): Promise<LegacyCrossDeskDetection> {
  const env = options.env ?? process.env;
  const platform = options.platform ?? process.platform;
  const [configPath, binary] = await Promise.all([
    resolveCrossDeskConfigPath({ platform, env, home: options.home }),
    options.binaryOverride !== undefined
      ? Promise.resolve(cleanString(options.binaryOverride))
      : findCrossDeskBinary({ env, platform }),
  ]);
  const stockDir = dirname(configPath);
  const [ini, directCache, nestedCache] = await Promise.all([
    readCrossDeskIni(configPath),
    stat(join(stockDir, "secure_cache_v3.enc")).then(info => info.isFile()).catch(() => false),
    stat(join(stockDir, "cache", "secure_cache_v3.enc")).then(info => info.isFile()).catch(() => false),
  ]);
  const hasCache = directCache || nestedCache;
  const selfHosted = ini?.enableSelfHosted === true;
  return {
    detected: Boolean(binary || hasCache || selfHosted),
    binaryFound: Boolean(binary),
    hasCache,
    selfHosted,
    configPath,
    ...(binary ? { binaryPath: binary } : {}),
    ...(ini?.signalServerHost ? { serverHost: ini.signalServerHost } : {}),
    ...(ini?.signalServerPort ? { serverPort: ini.signalServerPort } : {}),
  };
}

function isPidAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return errorCode(error) === "EPERM";
  }
}

export interface ParsedSidecarStatusFile {
  running?: boolean;
  connected?: boolean;
  unattendedService?: boolean;
  deviceId?: string;
  serverHost?: string;
  serverPort?: number;
  hasPassword?: boolean;
  passwordApplied?: boolean;
  permissions?: CrossDeskPermissions;
  pid?: number;
  lastError?: string;
  updatedAt?: string;
}

/** Read `<sidecarDir>/status.json` fail-open. */
export async function readCrossDeskSidecarStatusFile(
  sidecarDir: string,
  options: { checkPid?: boolean } = {},
): Promise<ParsedSidecarStatusFile | undefined> {
  const statusFile = join(sidecarDir, "status.json");
  let raw: string;
  try {
    const info = await stat(statusFile);
    if (!info.isFile() || info.size > 64 * 1024) return undefined;
    raw = await readFile(statusFile, "utf8");
  } catch {
    return undefined;
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return undefined;
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return undefined;
  const record = parsed as Record<string, unknown>;
  const pid = typeof record.pid === "number" && Number.isInteger(record.pid) && record.pid > 0 ? record.pid : undefined;
  let running = typeof record.running === "boolean" ? record.running : undefined;
  let connected = typeof record.connected === "boolean" ? record.connected : undefined;
  if (options.checkPid !== false && running && pid !== undefined && !isPidAlive(pid)) {
    running = false;
    connected = false;
  }
  let permissions: CrossDeskPermissions | undefined;
  if (record.permissions && typeof record.permissions === "object" && !Array.isArray(record.permissions)) {
    const p = record.permissions as Record<string, unknown>;
    permissions = {
      ...(typeof p.screenRecording === "boolean" ? { screenRecording: p.screenRecording } : {}),
      ...(typeof p.accessibility === "boolean" ? { accessibility: p.accessibility } : {}),
    };
  }
  const serverPort = typeof record.serverPort === "number" && Number.isInteger(record.serverPort) && record.serverPort > 0 && record.serverPort <= 65535
    ? record.serverPort
    : undefined;
  return {
    ...(running !== undefined ? { running } : {}),
    ...(connected !== undefined ? { connected } : {}),
    ...(typeof record.unattendedService === "boolean" ? { unattendedService: record.unattendedService } : {}),
    ...(normalizeCrossDeskDeviceId(record.deviceId) ? { deviceId: normalizeCrossDeskDeviceId(record.deviceId) } : {}),
    ...(cleanString(record.serverHost) ? { serverHost: cleanString(record.serverHost) } : {}),
    ...(serverPort !== undefined ? { serverPort } : {}),
    ...(typeof record.hasPassword === "boolean" ? { hasPassword: record.hasPassword } : {}),
    ...(typeof record.passwordApplied === "boolean" ? { passwordApplied: record.passwordApplied } : {}),
    ...(permissions ? { permissions } : {}),
    ...(pid !== undefined ? { pid } : {}),
    ...(cleanString(record.lastError) ? { lastError: cleanString(record.lastError) } : {}),
    ...(cleanString(record.updatedAt) ? { updatedAt: cleanString(record.updatedAt) } : {}),
  };
}

/** Supervise the isolated headless `opl-crossdesk-host` process cleanly without touching legacy CrossDesk installs. */
export class CrossDeskSidecarManager {
  readonly dataDir: string;
  readonly sidecarDir: string;
  readonly statusFile: string;
  readonly installer: CrossDeskInstaller;
  private serverHost: string;
  private serverPort: number;
  private mode: CrossDeskSidecarMode;
  private password?: string;
  private readonly env: NodeJS.ProcessEnv;
  private readonly platform: NodeJS.Platform;
  private readonly arch: string;
  private readonly home?: string;
  private readonly binaryOverride?: string | null;
  private readonly legacyBinaryOverride?: string | null;
  private readonly hostDir?: string;
  private readonly allowOnDemandDownload: boolean;
  private readonly onReady?: CrossDeskSidecarOptions["onReady"];

  private child?: ChildProcess;
  private started = false;
  private stopping = false;
  private legacyPreserved = false;
  private externalServiceDir?: string;
  private binaryPath?: string;
  private lastError?: string;
  private lastStatusFile?: ParsedSidecarStatusFile;
  private lastReadyKey?: string;
  private restartTimer?: NodeJS.Timeout;
  private pollTimer?: NodeJS.Timeout;
  private restartAttempts = 0;
  private connectedSinceMs?: number;
  private lifecycle: Promise<void> = Promise.resolve();

  constructor(options: CrossDeskSidecarOptions) {
    this.dataDir = options.dataDir;
    this.sidecarDir = resolveCrossDeskSidecarDir(options.dataDir);
    this.statusFile = join(this.sidecarDir, "status.json");
    this.serverHost = required(options.serverHost ?? DEFAULT_CROSSDESK_HOST, "serverHost", 253).trim();
    this.serverPort = options.serverPort ?? DEFAULT_CROSSDESK_PORT;
    if (!Number.isInteger(this.serverPort) || this.serverPort < 1 || this.serverPort > 65535) {
      throw new LinkError("invalid_link_request", "serverPort must be between 1 and 65535");
    }
    this.mode = options.mode ?? "auto";
    this.password = isValidCrossDeskPassword(options.password) ? options.password : undefined;
    this.env = options.env ?? process.env;
    this.platform = options.platform ?? process.platform;
    this.arch = options.arch ?? process.arch;
    this.home = options.home;
    this.binaryOverride = options.binaryOverride;
    this.legacyBinaryOverride = options.legacyBinaryOverride;
    this.hostDir = options.hostDir;
    this.allowOnDemandDownload = options.allowOnDemandDownload ?? (options.binaryOverride === undefined);
    this.onReady = options.onReady;
    this.installer = new CrossDeskInstaller({
      sidecarDir: this.sidecarDir,
      platform: this.platform,
      arch: this.arch,
      appVersion: options.appVersion,
      hostDir: this.hostDir,
      env: this.env,
      ...options.installerOptions,
    });
  }

  getManagedPassword(): string | undefined {
    return this.password;
  }

  /** Check whether a local runtime binary or active Windows service already exists without downloading. */
  async hasLocalRuntimeAvailable(): Promise<boolean> {
    const winService = await readActiveWindowsServiceStatus({ platform: this.platform, env: this.env });
    if (winService) return true;
    if (this.binaryOverride !== undefined) {
      return cleanString(this.binaryOverride)
        ? Boolean(await findBinary(cleanString(this.binaryOverride)!, this.env))
        : false;
    }
    const localBin = await findBundledCrossDeskHostBinary({
      env: this.env,
      platform: this.platform,
      arch: this.arch,
      hostDir: this.hostDir,
      dataDir: this.dataDir,
    });
    return Boolean(localBin);
  }

  private isChildRunning(): boolean {
    return Boolean(this.child && this.child.exitCode === null && this.child.signalCode === null);
  }

  private serialize<T>(work: () => Promise<T>): Promise<T> {
    const next = this.lifecycle.then(work, work);
    this.lifecycle = next.then(() => {}, () => {});
    return next;
  }

  async start(override?: {
    mode?: CrossDeskSidecarMode;
    serverHost?: string;
    serverPort?: number;
    password?: string;
    rotatePassword?: boolean;
    downloadIfMissing?: boolean;
  }): Promise<CrossDeskSidecarStatus> {
    return this.serialize(() => this.startInternal(override));
  }

  /**
   * Kick off on-demand installation + sidecar startup asynchronously in the daemon's single-flight
   * queue so UI buttons immediately transition to `downloading` without blocking IPC.
   */
  async startAsync(override?: {
    mode?: CrossDeskSidecarMode;
    serverHost?: string;
    serverPort?: number;
    password?: string;
    rotatePassword?: boolean;
  }): Promise<CrossDeskSidecarStatus> {
    if (await this.hasLocalRuntimeAvailable()) {
      return this.start({ ...override, downloadIfMissing: false });
    }
    this.stopping = false;
    // Start single-flight download immediately so `installer.snapshot()` transitions to `downloading` synchronously.
    void this.installer.ensureInstalled().catch(() => {});
    void this.start({ ...override, downloadIfMissing: true }).catch(() => {});
    return this.buildStatus();
  }

  private async startInternal(override?: {
    mode?: CrossDeskSidecarMode;
    serverHost?: string;
    serverPort?: number;
    password?: string;
    rotatePassword?: boolean;
    downloadIfMissing?: boolean;
  }): Promise<CrossDeskSidecarStatus> {
    const nextMode = override?.mode ?? this.mode;
    const nextHost = override?.serverHost !== undefined
      ? required(override.serverHost, "serverHost", 253).trim()
      : this.serverHost;
    const nextPort = override?.serverPort ?? this.serverPort;
    if (!Number.isInteger(nextPort) || nextPort < 1 || nextPort > 65535) {
      throw new LinkError("invalid_link_request", "serverPort must be between 1 and 65535");
    }

    this.stopping = false;
    if (nextMode !== "legacy") {
      const winService = await readActiveWindowsServiceStatus({ platform: this.platform, env: this.env });
      if (winService) {
        if (this.isChildRunning()) {
          await this.stopChild();
        }
        this.clearTimers();
        this.mode = nextMode;
        this.serverHost = nextHost;
        this.serverPort = nextPort;
        if (override?.rotatePassword) {
          this.password = generateCrossDeskPassword();
        } else if (isValidCrossDeskPassword(override?.password)) {
          this.password = override!.password;
        }
        this.externalServiceDir = winService.dir;
        this.legacyPreserved = false;
        this.started = true;
        this.lastError = undefined;
        await this.refreshStatusFile();
        this.schedulePoll(this.lastStatusFile?.connected ? STATUS_POLL_STEADY_MS : STATUS_POLL_FAST_MS);
        return this.buildStatus();
      }
    }
    this.externalServiceDir = undefined;

    const nextPassword = override?.rotatePassword
      ? generateCrossDeskPassword()
      : isValidCrossDeskPassword(override?.password)
        ? override!.password
        : isValidCrossDeskPassword(this.password)
          ? this.password
          : generateCrossDeskPassword();

    const changedConfig =
      nextMode !== this.mode
      || nextHost !== this.serverHost
      || nextPort !== this.serverPort
      || nextPassword !== this.password;

    this.mode = nextMode;
    this.serverHost = nextHost;
    this.serverPort = nextPort;
    this.password = nextPassword;
    this.stopping = false;

    if (this.isChildRunning()) {
      if (!changedConfig) return this.buildStatus();
      await this.stopChild();
    }
    this.clearTimers();

    if (this.mode === "legacy") {
      this.started = false;
      this.legacyPreserved = true;
      this.lastError = undefined;
      return this.buildStatus();
    }

    if (this.mode === "auto") {
      const legacy = await detectLegacyCrossDesk({
        env: this.env,
        platform: this.platform,
        home: this.home,
        binaryOverride: this.legacyBinaryOverride,
      });
      if (legacy.detected) {
        this.started = false;
        this.legacyPreserved = true;
        this.lastError = undefined;
        return this.buildStatus();
      }
    }

    this.legacyPreserved = false;
    let binary = this.binaryOverride !== undefined
      ? (cleanString(this.binaryOverride)
        ? await findBinary(cleanString(this.binaryOverride)!, this.env)
        : undefined)
      : await findBundledCrossDeskHostBinary({
        env: this.env,
        platform: this.platform,
        arch: this.arch,
        hostDir: this.hostDir,
        dataDir: this.dataDir,
      });

    const shouldDownload = !binary
      && this.binaryOverride === undefined
      && (override?.downloadIfMissing ?? this.allowOnDemandDownload);
    if (shouldDownload && !this.stopping) {
      try {
        binary = await this.installer.ensureInstalled();
      } catch (error) {
        this.binaryPath = undefined;
        this.started = false;
        this.lastError = error instanceof Error ? error.message : "Failed to download CrossDesk runtime";
        return this.buildStatus();
      }
    }

    if (this.stopping) {
      this.started = false;
      return this.buildStatus();
    }

    this.binaryPath = binary;
    if (!binary) {
      this.started = false;
      this.lastError = this.binaryOverride !== undefined
        ? "Bundled opl-crossdesk-host binary not found"
        : "opl-crossdesk-host is not installed yet; enable Remote Desktop to download it on demand";
      return this.buildStatus();
    }

    this.started = true;
    this.lastError = undefined;
    await this.spawnChild(binary, nextPassword);
    return this.buildStatus();
  }

  private async spawnChild(binary: string, password: string): Promise<void> {
    if (this.stopping || !this.started) return;
    await privateDirectory(this.dataDir);
    await privateDirectory(this.sidecarDir);

    const args = [
      "--data-dir", this.sidecarDir,
      "--server", `${this.serverHost}:${this.serverPort}`,
      "--password-stdin",
      "--status-file", this.statusFile,
    ];

    const child = spawn(binary, args, {
      env: this.env,
      stdio: ["pipe", "ignore", "pipe"],
      windowsHide: true,
    });
    this.child = child;

    let stderrTail = "";
    child.stderr?.on("data", (chunk: Buffer) => {
      stderrTail = (stderrTail + chunk.toString("utf8")).slice(-1024);
    });
    child.stdin?.on("error", () => {});
    try {
      child.stdin?.end(`${password}\n`, "utf8");
    } catch { /* Handled via error listener / exit code. */ }

    child.once("error", error => {
      if (this.child === child) this.child = undefined;
      this.lastError = error.message;
      this.scheduleRestart();
    });

    child.once("exit", (code, signal) => {
      if (this.child === child) this.child = undefined;
      this.clearPollTimer();
      const tail = stderrTail.trim();
      if (!this.stopping && (code !== 0 || signal)) {
        this.lastError = tail || `opl-crossdesk-host exited (${signal ?? code ?? "unknown"})`;
      }
      if (!this.stopping && this.started) {
        this.scheduleRestart();
      }
    });

    await this.refreshStatusFile();
    this.schedulePoll(STATUS_POLL_FAST_MS);
  }

  private schedulePoll(ms: number): void {
    this.clearPollTimer();
    if (this.stopping || (!this.isChildRunning() && !this.externalServiceDir)) return;
    this.pollTimer = setTimeout(() => {
      void this.pollLoop();
    }, ms);
    this.pollTimer.unref?.();
  }

  private async pollLoop(): Promise<void> {
    if (this.stopping || (!this.isChildRunning() && !this.externalServiceDir)) return;
    await this.refreshStatusFile();
    const isConnected = this.lastStatusFile?.connected === true;
    if (isConnected) {
      if (this.connectedSinceMs === undefined) this.connectedSinceMs = Date.now();
      else if (Date.now() - this.connectedSinceMs >= 5000) this.restartAttempts = 0;
    } else {
      this.connectedSinceMs = undefined;
    }
    this.schedulePoll(isConnected ? STATUS_POLL_STEADY_MS : STATUS_POLL_FAST_MS);
  }

  private async refreshStatusFile(): Promise<void> {
    let parsed: ParsedSidecarStatusFile | undefined;
    if (this.externalServiceDir) {
      const winService = await readActiveWindowsServiceStatus({ platform: this.platform, env: this.env });
      if (winService) {
        this.externalServiceDir = winService.dir;
        parsed = winService.status;
      } else {
        parsed = await readCrossDeskSidecarStatusFile(this.externalServiceDir, { checkPid: this.platform === "win32" });
      }
    } else {
      parsed = await readCrossDeskSidecarStatusFile(this.sidecarDir, { checkPid: false });
    }
    if (!parsed) return;
    this.lastStatusFile = parsed;
    if (parsed.lastError) this.lastError = parsed.lastError;
    else if (parsed.connected) this.lastError = undefined;

    if (
      parsed.connected === true
      && parsed.deviceId
      && parsed.passwordApplied !== false
      && this.password
    ) {
      const readyKey = `${parsed.deviceId}:${this.password}:${parsed.serverHost ?? this.serverHost}:${parsed.serverPort ?? this.serverPort}`;
      if (readyKey !== this.lastReadyKey) {
        this.lastReadyKey = readyKey;
        if (this.onReady) {
          void Promise.resolve(this.onReady({
            deviceId: parsed.deviceId,
            password: this.password,
            serverHost: parsed.serverHost ?? this.serverHost,
            serverPort: parsed.serverPort ?? this.serverPort,
          })).catch(() => {});
        }
      }
    }
  }

  private scheduleRestart(): void {
    if (this.stopping || !this.started || !this.binaryPath || !this.password) return;
    if (this.restartTimer) return;
    const delayMs = RESTART_DELAYS_MS[Math.min(this.restartAttempts, RESTART_DELAYS_MS.length - 1)]!;
    this.restartAttempts += 1;
    this.connectedSinceMs = undefined;
    this.restartTimer = setTimeout(() => {
      this.restartTimer = undefined;
      if (!this.stopping && this.started && this.binaryPath && this.password) {
        void this.serialize(() => this.spawnChild(this.binaryPath!, this.password!));
      }
    }, delayMs);
    this.restartTimer.unref?.();
  }

  private clearPollTimer(): void {
    if (this.pollTimer) {
      clearTimeout(this.pollTimer);
      this.pollTimer = undefined;
    }
  }

  private clearTimers(): void {
    this.clearPollTimer();
    if (this.restartTimer) {
      clearTimeout(this.restartTimer);
      this.restartTimer = undefined;
    }
  }

  private async stopChild(): Promise<void> {
    this.clearTimers();
    const child = this.child;
    if (!child || child.exitCode !== null || child.signalCode !== null) {
      this.child = undefined;
      return;
    }
    await new Promise<void>(resolveStop => {
      let finished = false;
      const done = () => {
        if (finished) return;
        finished = true;
        clearTimeout(killTimer);
        if (this.child === child) this.child = undefined;
        resolveStop();
      };
      child.once("exit", done);
      child.once("close", done);
      try {
        child.kill(this.platform === "win32" ? undefined : "SIGTERM");
      } catch {
        done();
        return;
      }
      const killTimer = setTimeout(() => {
        try {
          child.kill("SIGKILL");
        } catch {
          done();
        }
      }, 5000);
      killTimer.unref?.();
    });
  }

  async stop(): Promise<CrossDeskSidecarStatus> {
    this.stopping = true;
    this.started = false;
    this.clearTimers();
    await this.installer.cancel();
    return this.serialize(async () => {
      await this.stopChild();
      await this.refreshStatusFile();
      return this.buildStatus();
    });
  }

  async status(): Promise<CrossDeskSidecarStatus> {
    await Promise.all([
      this.refreshStatusFile(),
      this.installer.refreshFromDisk(),
    ]);
    return this.buildStatus();
  }

  private buildStatus(): CrossDeskSidecarStatus {
    const serviceActive = Boolean(
      this.externalServiceDir
      && this.lastStatusFile?.unattendedService === true
      && this.lastStatusFile?.running === true,
    );
    const installSnap = this.installer.snapshot();
    const effectiveBinaryPath = this.binaryPath ?? installSnap.binaryPath;
    const installState: CrossDeskInstallState = serviceActive || effectiveBinaryPath
      ? "installed"
      : installSnap.state;
    const running = serviceActive || this.isChildRunning();
    const managed = !this.legacyPreserved && Boolean(serviceActive || effectiveBinaryPath || running || this.lastStatusFile);
    const connected = running && this.lastStatusFile?.connected === true;
    const configPath = this.externalServiceDir ? join(this.externalServiceDir, "config.ini") : join(this.sidecarDir, "config.ini");
    const effectiveError = this.lastError ?? installSnap.error;
    return {
      managed,
      running,
      connected,
      legacyPreserved: this.legacyPreserved,
      ...(serviceActive ? { unattendedService: true } : {}),
      installState,
      ...(installSnap.progress !== undefined ? { installProgress: installSnap.progress } : {}),
      ...(installSnap.error ? { installError: installSnap.error } : {}),
      ...(this.lastStatusFile?.deviceId ? { deviceId: this.lastStatusFile.deviceId } : {}),
      serverHost: this.lastStatusFile?.serverHost ?? this.serverHost,
      serverPort: this.lastStatusFile?.serverPort ?? this.serverPort,
      hasManagedPassword: Boolean(this.password || this.lastStatusFile?.hasPassword),
      ...(this.lastStatusFile?.passwordApplied !== undefined ? { passwordApplied: this.lastStatusFile.passwordApplied } : {}),
      ...(this.lastStatusFile?.permissions ? { permissions: this.lastStatusFile.permissions } : {}),
      ...(managed ? { configPath } : {}),
      ...(effectiveBinaryPath ? { binaryPath: effectiveBinaryPath } : {}),
      ...(running && this.child?.pid ? { pid: this.child.pid } : this.lastStatusFile?.pid ? { pid: this.lastStatusFile.pid } : {}),
      ...(effectiveError ? { lastError: effectiveError } : {}),
      ...(this.lastStatusFile?.updatedAt ? { updatedAt: this.lastStatusFile.updatedAt } : {}),
    };
  }
}
