import { execFile as execFileCallback } from "node:child_process";
import { randomBytes, randomUUID } from "node:crypto";
import { existsSync } from "node:fs";
import { mkdir, open, readFile, rename, rm, stat } from "node:fs/promises";
import { homedir, hostname, tmpdir } from "node:os";
import { dirname, join, posix as posixPath } from "node:path";
import { promisify } from "node:util";
import { findBinary, privateDirectory, readPrivateJson, writePrivateJson } from "./runtime.js";
import { LinkError, fields, isRecord, required } from "./types.js";
import type { CrossDeskInstallState } from "./crossdesk-installer.js";
import {
  DEFAULT_CROSSDESK_HOST,
  DEFAULT_CROSSDESK_PORT,
  detectLegacyCrossDesk,
  findBundledCrossDeskHostBinary,
  findCrossDeskBinary,
  isValidCrossDeskPassword,
  isWsl,
  readActiveWindowsServiceStatus,
  readCrossDeskIni,
  readCrossDeskSidecarStatusFile,
  resolveCrossDeskConfigPath,
  resolveCrossDeskSidecarDir,
  windowsPathToWsl,
  writeCrossDeskIni,
  type CrossDeskPermissions,
  type CrossDeskSidecarMode,
  type CrossDeskSidecarStatus,
} from "./crossdesk-sidecar.js";

export {
  DEFAULT_CROSSDESK_HOST,
  DEFAULT_CROSSDESK_PORT,
  findCrossDeskBinary,
  isWsl,
  resolveCrossDeskConfigPath,
  type CrossDeskInstallState,
  type CrossDeskPermissions,
  type CrossDeskSidecarMode,
  type CrossDeskSidecarStatus,
};

const execFile = promisify(execFileCallback);

export const DESKTOP_STATE_SCHEMA = "opl_link_desktop.v1";
export const DESKTOP_STATE_FILE = "desktop.json";
export const DEFAULT_DESK_ORIGIN = "https://desk.medopl.com";
export const DEFAULT_DESK_URL = DEFAULT_DESK_ORIGIN;

const DEVICE_ID_RE = /^[A-Za-z0-9_-]{6,32}$/;
const PASSWORD_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789";
const ADMIN_REFUSAL_RE = /administrative privileges required|requires elevation|permission denied|access is denied/i;

export interface DesktopConfigState {
  schema: typeof DESKTOP_STATE_SCHEMA;
  protocol: "rustdesk";
  serverHost: string;
  relayHost: string;
  apiServer: string;
  key: string;
  configString: string;
  deskUrl: string;
  deviceId?: string;
  password?: string;
  cliApplied?: boolean;
  tomlApplied?: boolean;
  passwordApplied?: boolean;
  configApplied?: boolean;
  autoConfigured?: boolean;
  rustdeskConfigPath?: string;
  linkHostId?: string;
  crossdeskEnabled?: boolean;
  crossdeskDeviceId?: string;
  crossdeskPassword?: string;
  crossdeskSidecarMode?: CrossDeskSidecarMode;
  deskSyncToken?: string;
  deskSyncTokenExpiresAt?: string;
  updatedAt: string;
}

export interface CrossDeskStatus {
  installed: boolean;
  selfHosted: boolean;
  enabled?: boolean;
  managed?: boolean;
  running?: boolean;
  connected?: boolean;
  legacyPreserved?: boolean;
  unattendedService?: boolean;
  installState?: CrossDeskInstallState;
  installProgress?: number;
  installError?: string;
  hasManagedPassword?: boolean;
  password?: string;
  permissions?: CrossDeskPermissions;
  serverHost?: string;
  serverPort?: number;
  configPath?: string;
  deviceId?: string;
}

export interface ConfigureCrossDeskResult {
  configured: true;
  preservedExistingHost?: boolean;
  installed: boolean;
  selfHosted: boolean;
  serverHost: string;
  serverPort: number;
  configPath: string;
  deviceId?: string;
  warnings: string[];
}

export interface DesktopInfo {
  available: boolean;
  protocol: "rustdesk";
  linkHostId?: string;
  crossdesk?: CrossDeskStatus;
  deviceId?: string;
  hostname: string;
  platform: string;
  serverHost?: string;
  relayHost?: string;
  apiServer?: string;
  serverKey?: string;
  deskUrl: string;
  configString?: string;
  hasManagedPassword: boolean;
  password?: string;
  configApplied: boolean;
  tomlApplied: boolean;
  passwordApplied: boolean;
  autoConfigured: boolean;
  rustdeskConfigPath?: string;
  reason?: string;
}

export interface ConfigureRustDeskResult {
  configured: true;
  alreadyConfigured?: boolean;
  installed?: boolean;
  protocol: "rustdesk";
  binaryFound: boolean;
  cliApplied: boolean;
  tomlApplied: boolean;
  passwordApplied: boolean;
  configApplied: boolean;
  hasManagedPassword: boolean;
  deviceId?: string;
  serverHost: string;
  relayHost: string;
  apiServer: string;
  serverKey: string;
  deskUrl: string;
  configString: string;
  stateFile: string;
  rustdeskConfigPath?: string;
  warnings: string[];
}

export interface ElevatePasswordResult {
  ok: boolean;
  cancelled?: boolean;
  warning?: string;
}

export interface DiscoveredPublicDeskConfig {
  host: string;
  relayHost: string;
  apiServer: string;
  key: string;
  encodedConfig: string;
  deskUrl: string;
}

export interface ParsedRustDesk2Config {
  rendezvousServer?: string;
  customRendezvousServer?: string;
  relayServer?: string;
  apiServer?: string;
  key?: string;
  verificationMethod?: string;
}

function cleanString(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  return trimmed ? trimmed : undefined;
}

function normalizeDeviceId(raw: unknown): string | undefined {
  const value = cleanString(raw);
  if (!value) return undefined;
  const lines = value.split(/\r?\n/).map(line => line.trim()).filter(Boolean);
  const candidate = lines.at(-1);
  return candidate && DEVICE_ID_RE.test(candidate) ? candidate : undefined;
}

function generateSafePassword(length = 16): string {
  const bytes = randomBytes(length * 2);
  let out = "";
  const limit = 256 - (256 % PASSWORD_ALPHABET.length);
  for (let i = 0; i < bytes.length && out.length < length; i++) {
    const byte = bytes[i];
    if (byte < limit) out += PASSWORD_ALPHABET[byte % PASSWORD_ALPHABET.length];
  }
  while (out.length < length) {
    out += PASSWORD_ALPHABET[randomBytes(1)[0] % PASSWORD_ALPHABET.length];
  }
  return out;
}

function sanitizeTomlSingleQuoted(value: string): string {
  return value.replace(/['\r\n\0]/g, "");
}

function stripTomlQuotes(raw: string): string {
  const trimmed = raw.trim();
  if ((trimmed.startsWith("'") && trimmed.endsWith("'")) || (trimmed.startsWith('"') && trimmed.endsWith('"'))) {
    return trimmed.slice(1, -1);
  }
  return trimmed;
}

export async function resolveRustDeskConfigDir(options: {
  platform?: NodeJS.Platform;
  env?: NodeJS.ProcessEnv;
  home?: string;
} = {}): Promise<string> {
  const platform = options.platform ?? process.platform;
  const env = options.env ?? process.env;
  const resolvedHome = options.home ?? (cleanString(env.HOME) || homedir());

  if (platform === "darwin") {
    return join(resolvedHome, "Library", "Preferences", "com.carriez.RustDesk");
  }
  if (platform === "win32") {
    const appData = cleanString(env.APPDATA) ?? join(resolvedHome, "AppData", "Roaming");
    return join(appData, "RustDesk", "config");
  }
  if (isWsl(platform, env)) {
    const overrideAppData = cleanString(env.OPL_WINDOWS_APPDATA);
    const convertedOverride = overrideAppData ? windowsPathToWsl(overrideAppData) : undefined;
    if (convertedOverride) {
      return posixPath.join(convertedOverride, "RustDesk", "config");
    }
    try {
      const { stdout } = await execFile("cmd.exe", ["/c", "echo", "%APPDATA%"], { timeout: 3000, windowsHide: true, env });
      const rawAppData = cleanString(stdout.split(/\r?\n/)[0]);
      if (rawAppData && !rawAppData.includes("%APPDATA%")) {
        const wslAppData = windowsPathToWsl(rawAppData);
        if (wslAppData && existsSync(posixPath.dirname(wslAppData))) {
          return posixPath.join(wslAppData, "RustDesk", "config");
        }
      }
    } catch {
      // Fall back to Linux XDG config path if cmd.exe is unavailable in WSL.
    }
  }
  const configHome = cleanString(env.XDG_CONFIG_HOME) ?? join(resolvedHome, ".config");
  return join(configHome, "rustdesk");
}

async function resolveTomlPaths(options: {
  platform?: NodeJS.Platform;
  env?: NodeJS.ProcessEnv;
  home?: string;
} = {}): Promise<{ primaryToml: string; networkToml: string; configDir: string }> {
  const configDir = await resolveRustDeskConfigDir(options);
  return {
    configDir,
    primaryToml: join(configDir, "RustDesk.toml"),
    networkToml: join(configDir, "RustDesk2.toml"),
  };
}

/** Parse key fields from RustDesk2.toml fail-open without touching secrets. */
export async function readRustDesk2Config(filePath: string): Promise<ParsedRustDesk2Config | undefined> {
  let content: string;
  try {
    content = await readFile(filePath, "utf8");
  } catch {
    return undefined;
  }
  const result: ParsedRustDesk2Config = {};
  let section = "";
  for (const rawLine of content.split(/\r?\n/)) {
    const trimmed = rawLine.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    const secMatch = /^\[([^\]]+)\]$/.exec(trimmed);
    if (secMatch) {
      section = secMatch[1].trim().toLowerCase();
      continue;
    }
    const kv = /^([A-Za-z0-9_-]+)\s*=\s*(.+)$/.exec(trimmed);
    if (!kv) continue;
    const key = kv[1];
    const value = stripTomlQuotes(kv[2]);
    if (!section && key === "rendezvous_server") {
      result.rendezvousServer = value;
    } else if (section === "options") {
      if (key === "custom-rendezvous-server") result.customRendezvousServer = value;
      else if (key === "relay-server") result.relayServer = value;
      else if (key === "api-server") result.apiServer = value;
      else if (key === "key") result.key = value;
      else if (key === "verification-method") result.verificationMethod = value;
    }
  }
  return result;
}

/** Atomically upsert managed server/API/key fields in RustDesk2.toml while preserving unrelated keys & sections. */
export async function writeRustDesk2Config(
  filePath: string,
  {
    serverHost,
    relayHost,
    apiServer,
    key,
    verificationMethod = "use-both-passwords",
  }: {
    serverHost: string;
    relayHost: string;
    apiServer: string;
    key: string;
    verificationMethod?: string;
  },
): Promise<void> {
  const existing = await readFile(filePath, "utf8").catch(() => "");
  const cleanHost = sanitizeTomlSingleQuoted(serverHost.trim());
  const cleanRelay = sanitizeTomlSingleQuoted((relayHost || serverHost).trim());
  const cleanApi = sanitizeTomlSingleQuoted(apiServer.trim());
  const cleanKey = sanitizeTomlSingleQuoted(key.trim());
  const cleanVerif = sanitizeTomlSingleQuoted(verificationMethod.trim() || "use-both-passwords");

  const lines = existing ? existing.replace(/\r\n/g, "\n").split("\n") : [];
  while (lines.length > 0 && lines.at(-1) === "") lines.pop();

  const firstSectionIdx = lines.findIndex(line => /^\[[^\]]+\]\s*$/.test(line.trim()));
  const topLines = firstSectionIdx === -1 ? [...lines] : lines.slice(0, firstSectionIdx);
  const restLines = firstSectionIdx === -1 ? [] : lines.slice(firstSectionIdx);

  let foundRendezvous = false;
  let hasNatType = false;
  let hasSerial = false;
  const nextTopLines = topLines.map(line => {
    const trimmed = line.trim();
    const kv = /^([A-Za-z0-9_-]+)\s*=/.exec(trimmed);
    if (!kv) return line;
    if (kv[1] === "rendezvous_server") {
      foundRendezvous = true;
      return `rendezvous_server = '${cleanHost}:21116'`;
    }
    if (kv[1] === "nat_type") hasNatType = true;
    if (kv[1] === "serial") hasSerial = true;
    return line;
  });
  if (!foundRendezvous) nextTopLines.unshift(`rendezvous_server = '${cleanHost}:21116'`);
  if (!hasNatType) nextTopLines.push("nat_type = 1");
  if (!hasSerial) nextTopLines.push("serial = 0");

  const managedOptions: Array<[string, string]> = [
    ["custom-rendezvous-server", `'${cleanHost}'`],
    ["relay-server", `'${cleanRelay}'`],
    ["api-server", `'${cleanApi}'`],
    ["key", `'${cleanKey}'`],
    ["verification-method", `'${cleanVerif}'`],
  ];
  const managedMap = new Map(managedOptions);

  const optionsStart = restLines.findIndex(line => line.trim().toLowerCase() === "[options]");
  let nextRestLines: string[];
  if (optionsStart === -1) {
    nextRestLines = [
      ...restLines,
      ...(restLines.length > 0 ? [""] : []),
      "[options]",
      ...managedOptions.map(([k, v]) => `${k} = ${v}`),
    ];
  } else {
    let optionsEnd = restLines.findIndex((line, idx) => idx > optionsStart && /^\[[^\]]+\]\s*$/.test(line.trim()));
    if (optionsEnd === -1) optionsEnd = restLines.length;
    const seen = new Set<string>();
    const before = restLines.slice(0, optionsStart + 1);
    const body = restLines.slice(optionsStart + 1, optionsEnd).map(line => {
      const kv = /^([A-Za-z0-9_-]+)\s*=/.exec(line.trim());
      if (kv && managedMap.has(kv[1])) {
        seen.add(kv[1]);
        return `${kv[1]} = ${managedMap.get(kv[1])}`;
      }
      return line;
    });
    while (body.length > 0 && body.at(-1) === "") body.pop();
    for (const [k, v] of managedOptions) {
      if (!seen.has(k)) body.push(`${k} = ${v}`);
    }
    const after = restLines.slice(optionsEnd);
    nextRestLines = [...before, ...body, ...(after.length > 0 ? ["", ...after] : [])];
  }

  const output = [...nextTopLines, "", ...nextRestLines].join("\n") + "\n";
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

/** Encode RustDesk server config JSON into reversed unpadded base64 format. */
export function encodeRustDeskConfig({
  host,
  relayHost,
  apiServer,
  key,
}: {
  host: string;
  relayHost?: string;
  apiServer?: string;
  key?: string;
}): string {
  const cleanHost = required(host, "host", 253).trim();
  const cleanRelay = cleanString(relayHost) ?? cleanHost;
  const cleanApi = cleanString(apiServer) ?? `https://${cleanHost}`;
  const cleanKey = cleanString(key);
  const payload: Record<string, string> = {
    host: cleanHost,
    relay: cleanRelay,
    api: cleanApi,
    ...(cleanKey ? { key: cleanKey } : {}),
  };
  const b64 = Buffer.from(JSON.stringify(payload), "utf8").toString("base64").replace(/=+$/g, "");
  return Array.from(b64).reverse().join("");
}

/** Locate RustDesk desktop binary across macOS, Windows, WSL, and Linux PATH. */
export async function findRustDeskBinary(options: {
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
} = {}): Promise<string | undefined> {
  const env = options.env ?? process.env;
  const platform = options.platform ?? process.platform;
  const explicit = cleanString(env.OPL_RUSTDESK_BIN);
  if (explicit) return findBinary(explicit, env);
  if (platform === "darwin") {
    const macBinary = await findBinary("/Applications/RustDesk.app/Contents/MacOS/RustDesk", env);
    if (macBinary) return macBinary;
  } else if (platform === "win32") {
    const winBinary = await findBinary("C:\\Program Files\\RustDesk\\rustdesk.exe", env);
    if (winBinary) return winBinary;
  } else if (isWsl(platform, env)) {
    const wslWinBin = "/mnt/c/Program Files/RustDesk/rustdesk.exe";
    try {
      if ((await stat(wslWinBin)).isFile()) return wslWinBin;
    } catch { /* Fall through to native PATH lookup. */ }
  }
  return findBinary("rustdesk", env);
}

async function runRustDeskCli(
  binary: string,
  args: string[],
  env: NodeJS.ProcessEnv,
): Promise<{ ok: boolean; requiresAdmin: boolean; stdout: string; code?: string }> {
  try {
    const { stdout, stderr } = await execFile(binary, args, { timeout: 8000, windowsHide: true, env });
    const combined = `${stdout ?? ""}\n${stderr ?? ""}`;
    if (ADMIN_REFUSAL_RE.test(combined)) {
      return { ok: false, requiresAdmin: true, stdout: stdout ?? "", code: "EACCES" };
    }
    return { ok: true, requiresAdmin: false, stdout: stdout ?? "" };
  } catch (error) {
    const errRec = isRecord(error) ? error : {};
    const combined = `${typeof errRec.stdout === "string" ? errRec.stdout : ""}\n${typeof errRec.stderr === "string" ? errRec.stderr : ""}`;
    const requiresAdmin = ADMIN_REFUSAL_RE.test(combined);
    const code = typeof errRec.code === "string" || typeof errRec.code === "number" ? String(errRec.code) : "unknown";
    return { ok: false, requiresAdmin, stdout: "", code };
  }
}

/** Prompt macOS administrator authorization once to persist permanent password via RustDesk CLI. */
export async function applyRustDeskPasswordElevated({
  binary,
  password,
  env = process.env,
  platform = process.platform,
}: {
  binary: string;
  password: string;
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
}): Promise<ElevatePasswordResult> {
  if (platform !== "darwin") {
    return {
      ok: false,
      warning: "Interactive password elevation is only supported on macOS; set permanent password in RustDesk Settings -> Security",
    };
  }
  const tmpPath = join(tmpdir(), `opl-rd-pwd-${randomUUID()}.tmp`);
  const script = [
    "on run argv",
    "  set tmpFile to item 1 of argv",
    "  set rdBin to item 2 of argv",
    "  set innerCmd to \"pwd=$(cat \\\"$1\\\") && rm -f \\\"$1\\\" && exec \\\"$2\\\" --password \\\"$pwd\\\"\"",
    "  set shellCmd to \"/bin/sh -c \" & quoted form of innerCmd & \" _ \" & quoted form of tmpFile & \" \" & quoted form of rdBin",
    "  do shell script shellCmd with administrator privileges with prompt \"OPL Fleet Link 需要一次性管理员授权，以将托管连接码写入本机 RustDesk 固定密码。\"",
    "end run",
  ].join("\n");

  try {
    const file = await open(tmpPath, "wx", 0o600);
    try {
      await file.writeFile(password, "utf8");
      await file.sync();
    } finally {
      await file.close();
    }

    const { stdout, stderr } = await execFile("/usr/bin/osascript", ["-e", script, tmpPath, binary], {
      timeout: 60_000,
      env,
    });
    const combined = `${stdout ?? ""}\n${stderr ?? ""}`;
    if (ADMIN_REFUSAL_RE.test(combined)) {
      return {
        ok: false,
        warning: "RustDesk CLI still requires administrator privileges; confirm permanent password in RustDesk Settings -> Security",
      };
    }
    return { ok: true };
  } catch (error) {
    const errRec = isRecord(error) ? error : {};
    const combined = `${typeof errRec.message === "string" ? errRec.message : ""}\n${typeof errRec.stderr === "string" ? errRec.stderr : ""}`;
    if (/-128\b|user cancel|canceled/i.test(combined)) {
      return {
        ok: false,
        cancelled: true,
        warning: "Administrator authorization was cancelled; server config is active via RustDesk2.toml, permanent password remains pending",
      };
    }
    return {
      ok: false,
      warning: "Elevated RustDesk password update failed; set/confirm permanent password in RustDesk Settings -> Security",
    };
  } finally {
    await rm(tmpPath, { force: true });
  }
}

async function readRustDeskDeviceId(
  binary: string | undefined,
  options: { env?: NodeJS.ProcessEnv; platform?: NodeJS.Platform; home?: string; primaryToml?: string } = {},
): Promise<string | undefined> {
  const env = options.env ?? process.env;
  const platform = options.platform ?? process.platform;
  if (binary) {
    try {
      const { stdout } = await execFile(binary, ["--get-id"], { timeout: 4000, windowsHide: true, env });
      const parsed = normalizeDeviceId(stdout);
      if (parsed) return parsed;
    } catch {
      // Fall back to RustDesk.toml when CLI invocation fails or daemon is not initialized yet.
    }
  }
  const tomlPath = options.primaryToml ?? (await resolveTomlPaths({ platform, env, home: options.home })).primaryToml;
  try {
    const content = await readFile(tomlPath, "utf8");
    const match = /(?:^|\r?\n)\s*id\s*=\s*['"]([A-Za-z0-9_-]{6,32})['"]/.exec(content);
    if (match?.[1]) return match[1];
  } catch {
    // Fail-open when RustDesk.toml does not exist yet.
  }
  return undefined;
}

async function readStoredDesktopState(dataDir: string): Promise<Partial<DesktopConfigState> | undefined> {
  try {
    const raw = await readPrivateJson(join(dataDir, DESKTOP_STATE_FILE), 64 * 1024);
    if (isRecord(raw)) return raw as Partial<DesktopConfigState>;
  } catch {
    // Fail-open when desktop.json is missing or invalid; fresh configuration will rewrite it.
  }
  return undefined;
}

/** Validate and normalize an HTTPS (or loopback HTTP) OPL Desk origin. */
export function normalizeDeskOrigin(raw: string): string {
  let parsed: URL;
  try {
    parsed = new URL(raw.trim());
  } catch {
    throw new LinkError("invalid_desk_origin", "Desk origin must be a valid HTTPS URL");
  }
  const isLoopback = parsed.protocol === "http:" && ["127.0.0.1", "localhost", "[::1]"].includes(parsed.hostname);
  if ((parsed.protocol !== "https:" && !isLoopback) || parsed.username || parsed.password || parsed.pathname !== "/" || parsed.search || parsed.hash) {
    throw new LinkError("invalid_desk_origin", "Desk origin must use HTTPS");
  }
  return parsed.origin;
}

/** Fetch public unauthenticated server/relay/API/key configuration from OPL Desk. */
export async function fetchDeskPublicConfig(
  deskOrigin = DEFAULT_DESK_ORIGIN,
  fetchImplementation: typeof fetch = fetch,
): Promise<DiscoveredPublicDeskConfig> {
  let parsed: URL;
  try {
    parsed = new URL(deskOrigin);
  } catch {
    throw new LinkError("invalid_desk_origin", "Desk origin must be a valid HTTPS URL");
  }
  const isLoopback = parsed.protocol === "http:" && ["127.0.0.1", "localhost"].includes(parsed.hostname);
  if (parsed.protocol !== "https:" && !isLoopback) {
    throw new LinkError("invalid_desk_origin", "Desk origin must use HTTPS");
  }
  const endpoint = new URL("/api/rustdesk/public-config", parsed.origin).href;
  let response: Response;
  try {
    response = await fetchImplementation(endpoint, {
      method: "GET",
      redirect: "error",
      headers: { accept: "application/json" },
      signal: AbortSignal.timeout(8_000),
    });
  } catch {
    throw new LinkError("desk_public_config_unreachable", "Failed to reach OPL Desk public config endpoint", 503);
  }
  if (!response.ok) {
    await response.body?.cancel().catch(() => {});
    throw new LinkError("desk_public_config_unavailable", `OPL Desk public config returned HTTP ${response.status}`, 503);
  }
  const data = fields(await response.json().catch(() => undefined));
  const host = cleanString(data.host);
  const key = cleanString(data.key);
  if (data.ok !== true || data.configured !== true || !host || !key) {
    throw new LinkError("desk_public_config_unconfigured", "OPL Desk RustDesk server is not configured", 503);
  }
  const relayHost = cleanString(data.relay) ?? host;
  const apiServer = cleanString(data.api_server) ?? parsed.origin;
  const encodedConfig = cleanString(data.encoded_config) ?? encodeRustDeskConfig({ host, relayHost, apiServer, key });
  const deskUrl = parsed.origin;
  return { host, relayHost, apiServer, key, encodedConfig, deskUrl };
}

/** Attempt non-interactive RustDesk installation via Homebrew (macOS) or winget (Windows/WSL). */
export async function installRustDeskBinary(options: {
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
} = {}): Promise<{ installed: boolean; warning?: string }> {
  const env = options.env ?? process.env;
  const platform = options.platform ?? process.platform;

  if (platform === "darwin") {
    const brew = await findBinary("brew", env)
      ?? await findBinary("/opt/homebrew/bin/brew", env)
      ?? await findBinary("/usr/local/bin/brew", env);
    if (!brew) {
      return { installed: false, warning: "Homebrew is unavailable; install RustDesk manually from https://rustdesk.com" };
    }
    try {
      await execFile(brew, ["install", "--cask", "rustdesk"], {
        timeout: 180_000,
        env: { ...env, HOMEBREW_NO_AUTO_UPDATE: "1" },
      });
      return { installed: true };
    } catch {
      return { installed: false, warning: "Homebrew could not install RustDesk automatically" };
    }
  }

  if (platform === "win32" || isWsl(platform, env)) {
    const wingetName = platform === "win32" ? "winget" : "winget.exe";
    const winget = await findBinary(wingetName, env);
    if (!winget) {
      return { installed: false, warning: "winget is unavailable; install RustDesk manually from https://rustdesk.com" };
    }
    try {
      await execFile(
        winget,
        ["install", "--id", "RustDesk.RustDesk", "-e", "--silent", "--accept-package-agreements", "--accept-source-agreements"],
        { timeout: 180_000, windowsHide: true, env },
      );
      return { installed: true };
    } catch {
      return { installed: false, warning: "winget could not install RustDesk automatically" };
    }
  }

  return { installed: false, warning: "Automatic RustDesk installation is unavailable on this Linux distribution" };
}

/** Read CrossDesk metadata from private desktop.json (0600) fail-open. */
export async function readCrossDeskState(dataDir: string): Promise<{
  linkHostId?: string;
  enabled?: boolean;
  deviceId?: string;
  password?: string;
  mode?: CrossDeskSidecarMode;
}> {
  const stored = await readStoredDesktopState(dataDir);
  return {
    linkHostId: cleanString(stored?.linkHostId),
    ...(typeof stored?.crossdeskEnabled === "boolean" ? { enabled: stored.crossdeskEnabled } : {}),
    deviceId: normalizeDeviceId(stored?.crossdeskDeviceId),
    password: isValidCrossDeskPassword(stored?.crossdeskPassword) ? stored!.crossdeskPassword : undefined,
    mode: stored?.crossdeskSidecarMode === "auto" || stored?.crossdeskSidecarMode === "embedded" || stored?.crossdeskSidecarMode === "legacy"
      ? stored.crossdeskSidecarMode
      : undefined,
  };
}

/** Merge CrossDesk metadata into private desktop.json (0600) without clobbering RustDesk fields. */
export async function saveCrossDeskState(
  dataDir: string,
  patch: {
    linkHostId?: string;
    crossdeskEnabled?: boolean;
    crossdeskDeviceId?: string;
    crossdeskPassword?: string;
    crossdeskSidecarMode?: CrossDeskSidecarMode;
  },
): Promise<void> {
  const stored = await readStoredDesktopState(dataDir);
  const stateFile = join(dataDir, DESKTOP_STATE_FILE);
  const linkHostId = cleanString(patch.linkHostId) ?? cleanString(stored?.linkHostId);
  const crossdeskEnabled = typeof patch.crossdeskEnabled === "boolean"
    ? patch.crossdeskEnabled
    : typeof stored?.crossdeskEnabled === "boolean"
      ? stored.crossdeskEnabled
      : undefined;
  const crossdeskDeviceId = normalizeDeviceId(patch.crossdeskDeviceId) ?? normalizeDeviceId(stored?.crossdeskDeviceId);
  const crossdeskPassword = isValidCrossDeskPassword(patch.crossdeskPassword)
    ? patch.crossdeskPassword
    : isValidCrossDeskPassword(stored?.crossdeskPassword)
      ? stored!.crossdeskPassword
      : undefined;
  const crossdeskSidecarMode = patch.crossdeskSidecarMode ?? stored?.crossdeskSidecarMode;

  const nextState: DesktopConfigState = {
    schema: DESKTOP_STATE_SCHEMA,
    protocol: "rustdesk",
    serverHost: cleanString(stored?.serverHost) ?? DEFAULT_CROSSDESK_HOST,
    relayHost: cleanString(stored?.relayHost) ?? DEFAULT_CROSSDESK_HOST,
    apiServer: cleanString(stored?.apiServer) ?? DEFAULT_DESK_ORIGIN,
    key: cleanString(stored?.key) ?? "",
    configString: cleanString(stored?.configString) ?? "",
    deskUrl: cleanString(stored?.deskUrl) ?? DEFAULT_DESK_URL,
    ...(stored?.deviceId ? { deviceId: stored.deviceId } : {}),
    ...(typeof stored?.password === "string" && stored.password ? { password: stored.password } : {}),
    ...(stored?.cliApplied !== undefined ? { cliApplied: stored.cliApplied } : {}),
    ...(stored?.tomlApplied !== undefined ? { tomlApplied: stored.tomlApplied } : {}),
    ...(stored?.passwordApplied !== undefined ? { passwordApplied: stored.passwordApplied } : {}),
    ...(stored?.configApplied !== undefined ? { configApplied: stored.configApplied } : {}),
    ...(stored?.autoConfigured !== undefined ? { autoConfigured: stored.autoConfigured } : {}),
    ...(stored?.rustdeskConfigPath ? { rustdeskConfigPath: stored.rustdeskConfigPath } : {}),
    ...(linkHostId ? { linkHostId } : {}),
    ...(crossdeskEnabled !== undefined ? { crossdeskEnabled } : {}),
    ...(crossdeskDeviceId ? { crossdeskDeviceId } : {}),
    ...(crossdeskPassword ? { crossdeskPassword } : {}),
    ...(crossdeskSidecarMode ? { crossdeskSidecarMode } : {}),
    ...(cleanString(stored?.deskSyncToken) ? { deskSyncToken: cleanString(stored?.deskSyncToken) } : {}),
    ...(cleanString(stored?.deskSyncTokenExpiresAt) ? { deskSyncTokenExpiresAt: cleanString(stored?.deskSyncTokenExpiresAt) } : {}),
    updatedAt: new Date().toISOString(),
  };
  await privateDirectory(dataDir);
  await writePrivateJson(stateFile, nextState);
}

/** Read local CrossDesk self-hosted and sidecar status fail-open. */
export async function readCrossDeskStatus({
  dataDir,
  includeSecret = false,
  sidecarStatus,
  sidecarPassword,
  env = process.env,
  platform = process.platform,
  home,
  binaryOverride,
  sidecarBinaryOverride,
}: {
  dataDir?: string;
  includeSecret?: boolean;
  sidecarStatus?: CrossDeskSidecarStatus;
  sidecarPassword?: string;
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
  home?: string;
  binaryOverride?: string | null;
  sidecarBinaryOverride?: string | null;
} = {}): Promise<CrossDeskStatus> {
  const [configPath, binary, bundledBinary, stored, rawDiskSidecar, winService] = await Promise.all([
    resolveCrossDeskConfigPath({ platform, env, home }),
    binaryOverride !== undefined ? Promise.resolve(cleanString(binaryOverride)) : findCrossDeskBinary({ env, platform }),
    sidecarBinaryOverride !== undefined
      ? Promise.resolve(cleanString(sidecarBinaryOverride))
      : findBundledCrossDeskHostBinary({ env, platform, dataDir }),
    dataDir ? readStoredDesktopState(dataDir) : Promise.resolve(undefined),
    !sidecarStatus && dataDir
      ? readCrossDeskSidecarStatusFile(resolveCrossDeskSidecarDir(dataDir))
      : Promise.resolve(undefined),
    !sidecarStatus ? readActiveWindowsServiceStatus({ platform, env }) : Promise.resolve(undefined),
  ]);
  const diskSidecar = rawDiskSidecar ?? winService?.status;
  const [ini, legacy] = await Promise.all([
    readCrossDeskIni(configPath),
    detectLegacyCrossDesk({ env, platform, home, binaryOverride }),
  ]);
  const storedPassword = isValidCrossDeskPassword(sidecarPassword)
    ? sidecarPassword
    : isValidCrossDeskPassword(stored?.crossdeskPassword)
      ? stored!.crossdeskPassword
      : undefined;
  const hasManagedPassword = Boolean(sidecarStatus?.hasManagedPassword || diskSidecar?.hasPassword || storedPassword);
  const storedDeviceId = normalizeDeviceId(stored?.crossdeskDeviceId);
  const storedEnabled = typeof stored?.crossdeskEnabled === "boolean" ? stored.crossdeskEnabled : undefined;
  const resolvedInstallState: CrossDeskInstallState = sidecarStatus?.installState
    ?? (Boolean(binary || bundledBinary || winService) ? "installed" : "not_installed");

  const sidecarActive = Boolean(
    sidecarStatus?.managed
    || (!sidecarStatus?.legacyPreserved && diskSidecar && (diskSidecar.running || diskSidecar.deviceId)),
  );

  if (sidecarActive) {
    const running = sidecarStatus ? sidecarStatus.running : Boolean(diskSidecar?.running);
    const connected = sidecarStatus ? sidecarStatus.connected : Boolean(diskSidecar?.running && diskSidecar?.connected);
    const unattendedService = Boolean(sidecarStatus?.unattendedService || diskSidecar?.unattendedService);
    const deviceId = normalizeDeviceId(sidecarStatus?.deviceId ?? diskSidecar?.deviceId) ?? storedDeviceId;
    const serverHost = sidecarStatus?.serverHost ?? diskSidecar?.serverHost ?? DEFAULT_CROSSDESK_HOST;
    const serverPort = sidecarStatus?.serverPort ?? diskSidecar?.serverPort ?? DEFAULT_CROSSDESK_PORT;
    const permissions = sidecarStatus?.permissions ?? diskSidecar?.permissions;
    const sidecarConfigPath = sidecarStatus?.configPath
      ?? (winService ? join(winService.dir, "config.ini") : undefined)
      ?? (dataDir ? join(resolveCrossDeskSidecarDir(dataDir), "config.ini") : undefined);
    return {
      installed: true,
      selfHosted: true,
      enabled: storedEnabled ?? true,
      managed: true,
      running,
      connected,
      legacyPreserved: false,
      ...(unattendedService ? { unattendedService: true } : {}),
      installState: "installed",
      ...(sidecarStatus?.installProgress !== undefined ? { installProgress: sidecarStatus.installProgress } : {}),
      ...(sidecarStatus?.installError ? { installError: sidecarStatus.installError } : {}),
      hasManagedPassword,
      ...(includeSecret && storedPassword ? { password: storedPassword } : {}),
      ...(permissions ? { permissions } : {}),
      serverHost,
      serverPort,
      ...(sidecarConfigPath ? { configPath: sidecarConfigPath } : {}),
      ...(deviceId ? { deviceId } : {}),
    };
  }

  const legacyPreserved = Boolean(sidecarStatus?.legacyPreserved || legacy.detected);
  return {
    installed: Boolean(binary || bundledBinary),
    selfHosted: ini?.enableSelfHosted === true,
    ...(storedEnabled !== undefined ? { enabled: storedEnabled } : {}),
    managed: false,
    ...(sidecarStatus?.running !== undefined ? { running: sidecarStatus.running } : {}),
    ...(sidecarStatus?.connected !== undefined ? { connected: sidecarStatus.connected } : {}),
    ...(legacyPreserved ? { legacyPreserved: true } : {}),
    installState: resolvedInstallState,
    ...(sidecarStatus?.installProgress !== undefined ? { installProgress: sidecarStatus.installProgress } : {}),
    ...(sidecarStatus?.installError ? { installError: sidecarStatus.installError } : {}),
    hasManagedPassword,
    ...(includeSecret && storedPassword ? { password: storedPassword } : {}),
    ...(sidecarStatus?.permissions ?? diskSidecar?.permissions
      ? { permissions: sidecarStatus?.permissions ?? diskSidecar?.permissions }
      : {}),
    ...(ini?.signalServerHost ? { serverHost: ini.signalServerHost } : {}),
    ...(ini?.signalServerPort ? { serverPort: ini.signalServerPort } : {}),
    ...(ini ? { configPath } : {}),
    ...(storedDeviceId ? { deviceId: storedDeviceId } : {}),
  };
}

/** Configure local CrossDesk self-hosted settings while preserving existing self-hosted servers unless forceHost=true. */
export async function configureCrossDesk({
  dataDir,
  serverHost = DEFAULT_CROSSDESK_HOST,
  serverPort = DEFAULT_CROSSDESK_PORT,
  deviceId: deviceIdInput,
  forceHost = false,
  env = process.env,
  platform = process.platform,
  home,
  binaryOverride,
}: {
  dataDir: string;
  serverHost?: string;
  serverPort?: number;
  deviceId?: string;
  forceHost?: boolean;
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
  home?: string;
  binaryOverride?: string | null;
}): Promise<ConfigureCrossDeskResult> {
  const cleanHost = required(serverHost, "host", 253).trim();
  if (!Number.isInteger(serverPort) || serverPort < 1 || serverPort > 65535) {
    throw new LinkError("invalid_link_request", "port must be between 1 and 65535");
  }
  const cleanDeviceId = deviceIdInput !== undefined ? normalizeDeviceId(deviceIdInput) : undefined;
  if (deviceIdInput !== undefined && !cleanDeviceId) {
    throw new LinkError("invalid_link_request", "deviceId must be 6-32 alphanumeric characters");
  }

  const [configPath, binary, stored] = await Promise.all([
    resolveCrossDeskConfigPath({ platform, env, home }),
    binaryOverride !== undefined ? Promise.resolve(cleanString(binaryOverride)) : findCrossDeskBinary({ env, platform }),
    readStoredDesktopState(dataDir),
  ]);
  const existingIni = await readCrossDeskIni(configPath);
  const warnings: string[] = [];

  let effectiveHost = cleanHost;
  let effectivePort = serverPort;
  let preservedExistingHost = false;

  if (!forceHost && existingIni?.enableSelfHosted === true && existingIni.signalServerHost) {
    effectiveHost = existingIni.signalServerHost;
    effectivePort = existingIni.signalServerPort ?? serverPort;
    preservedExistingHost = true;
    if (effectiveHost !== cleanHost || effectivePort !== serverPort) {
      warnings.push(
        `Preserved existing CrossDesk self-hosted server ${effectiveHost}:${effectivePort} to avoid regenerating device ID; pass --force-host to switch`,
      );
    }
  } else {
    await writeCrossDeskIni(configPath, { serverHost: effectiveHost, serverPort: effectivePort, selfHosted: true });
  }

  if (cleanDeviceId) {
    const stateFile = join(dataDir, DESKTOP_STATE_FILE);
    const nextState: DesktopConfigState = {
      schema: DESKTOP_STATE_SCHEMA,
      protocol: "rustdesk",
      serverHost: cleanString(stored?.serverHost) ?? DEFAULT_CROSSDESK_HOST,
      relayHost: cleanString(stored?.relayHost) ?? DEFAULT_CROSSDESK_HOST,
      apiServer: cleanString(stored?.apiServer) ?? DEFAULT_DESK_ORIGIN,
      key: cleanString(stored?.key) ?? "",
      configString: cleanString(stored?.configString) ?? "",
      deskUrl: cleanString(stored?.deskUrl) ?? DEFAULT_DESK_URL,
      ...(stored?.deviceId ? { deviceId: stored.deviceId } : {}),
      ...(typeof stored?.password === "string" && stored.password ? { password: stored.password } : {}),
      ...(stored?.cliApplied !== undefined ? { cliApplied: stored.cliApplied } : {}),
      ...(stored?.tomlApplied !== undefined ? { tomlApplied: stored.tomlApplied } : {}),
      ...(stored?.passwordApplied !== undefined ? { passwordApplied: stored.passwordApplied } : {}),
      ...(stored?.configApplied !== undefined ? { configApplied: stored.configApplied } : {}),
      ...(stored?.autoConfigured !== undefined ? { autoConfigured: stored.autoConfigured } : {}),
      ...(stored?.rustdeskConfigPath ? { rustdeskConfigPath: stored.rustdeskConfigPath } : {}),
      ...(stored?.linkHostId ? { linkHostId: stored.linkHostId } : {}),
      ...(typeof stored?.crossdeskEnabled === "boolean" ? { crossdeskEnabled: stored.crossdeskEnabled } : {}),
      crossdeskDeviceId: cleanDeviceId,
      ...(isValidCrossDeskPassword(stored?.crossdeskPassword) ? { crossdeskPassword: stored!.crossdeskPassword } : {}),
      ...(stored?.crossdeskSidecarMode ? { crossdeskSidecarMode: stored.crossdeskSidecarMode } : {}),
      ...(cleanString(stored?.deskSyncToken) ? { deskSyncToken: cleanString(stored?.deskSyncToken) } : {}),
      ...(cleanString(stored?.deskSyncTokenExpiresAt) ? { deskSyncTokenExpiresAt: cleanString(stored?.deskSyncTokenExpiresAt) } : {}),
      updatedAt: new Date().toISOString(),
    };
    await privateDirectory(dataDir);
    await writePrivateJson(stateFile, nextState);
  }

  const effectiveDeviceId = cleanDeviceId ?? normalizeDeviceId(stored?.crossdeskDeviceId);
  if (!binary) {
    warnings.push("CrossDesk binary not found; saved configuration only");
  }

  return {
    configured: true,
    ...(preservedExistingHost ? { preservedExistingHost: true } : {}),
    installed: Boolean(binary),
    selfHosted: true,
    serverHost: effectiveHost,
    serverPort: effectivePort,
    configPath,
    ...(effectiveDeviceId ? { deviceId: effectiveDeviceId } : {}),
    warnings,
  };
}

/** Read host RustDesk desktop info fail-open for Noise RPC and local CLI status. */
export async function readDesktopInfo({
  dataDir,
  includeSecret = false,
  hostName = hostname(),
  linkHostId,
  sidecarStatus,
  sidecarPassword,
  env = process.env,
  platform = process.platform,
  binaryOverride,
  home,
}: {
  dataDir: string;
  includeSecret?: boolean;
  hostName?: string;
  linkHostId?: string;
  sidecarStatus?: CrossDeskSidecarStatus;
  sidecarPassword?: string;
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
  binaryOverride?: string | null;
  home?: string;
}): Promise<DesktopInfo> {
  const [stored, paths, binary, crossdesk] = await Promise.all([
    readStoredDesktopState(dataDir),
    resolveTomlPaths({ platform, env, home }),
    binaryOverride !== undefined ? Promise.resolve(cleanString(binaryOverride)) : findRustDeskBinary({ env, platform }),
    readCrossDeskStatus({ dataDir, includeSecret, sidecarStatus, sidecarPassword, env, platform, home }),
  ]);
  const [liveId, liveToml] = await Promise.all([
    readRustDeskDeviceId(binary, { env, platform, home, primaryToml: paths.primaryToml }),
    readRustDesk2Config(paths.networkToml),
  ]);
  const deviceId = liveId ?? normalizeDeviceId(stored?.deviceId);
  const resolvedLinkHostId = cleanString(linkHostId) ?? cleanString(stored?.linkHostId);
  const available = Boolean(binary || deviceId);

  const serverHost = cleanString(liveToml?.customRendezvousServer) ?? cleanString(stored?.serverHost);
  const relayHost = cleanString(liveToml?.relayServer) ?? cleanString(stored?.relayHost);
  const apiServer = cleanString(liveToml?.apiServer) ?? cleanString(stored?.apiServer);
  const key = cleanString(liveToml?.key) ?? cleanString(stored?.key);
  const deskUrl = cleanString(stored?.deskUrl) ?? DEFAULT_DESK_URL;
  const configString = serverHost && key
    ? encodeRustDeskConfig({ host: serverHost, relayHost, apiServer, key })
    : cleanString(stored?.configString);

  const tomlApplied = Boolean(liveToml?.customRendezvousServer && liveToml?.key);
  const cliApplied = stored?.cliApplied === true;
  const passwordApplied = stored?.passwordApplied === true;
  const configApplied = tomlApplied || cliApplied || stored?.configApplied === true;
  const autoConfigured = stored?.autoConfigured === true;

  const storedPassword = typeof stored?.password === "string" && stored.password.length > 0 ? stored.password : undefined;
  const hasManagedPassword = Boolean(storedPassword);

  return {
    available,
    protocol: "rustdesk",
    ...(resolvedLinkHostId ? { linkHostId: resolvedLinkHostId } : {}),
    crossdesk,
    ...(deviceId ? { deviceId } : {}),
    hostname: hostName,
    platform,
    ...(serverHost ? { serverHost } : {}),
    ...(relayHost ? { relayHost } : {}),
    ...(apiServer ? { apiServer } : {}),
    ...(key ? { serverKey: key } : {}),
    deskUrl,
    ...(configString ? { configString } : {}),
    hasManagedPassword,
    ...(includeSecret && storedPassword ? { password: storedPassword } : {}),
    configApplied,
    tomlApplied,
    passwordApplied,
    autoConfigured,
    ...(tomlApplied || stored?.rustdeskConfigPath ? { rustdeskConfigPath: paths.networkToml } : {}),
    ...(!available ? { reason: "RustDesk is not installed on this host" } : {}),
  };
}

/** Configure local RustDesk via RustDesk2.toml + honest CLI verification and persist private state (0600). */
export async function configureRustDesk({
  dataDir,
  host: hostInput,
  relayHost: relayHostInput,
  apiServer: apiServerInput,
  key: keyInput,
  password: passwordInput,
  generatePassword = false,
  autoConfigured = false,
  installed = false,
  elevatePassword = false,
  env = process.env,
  platform = process.platform,
  binaryOverride,
  home,
  elevateImplementation,
}: {
  dataDir: string;
  host: string;
  relayHost?: string;
  apiServer?: string;
  key: string;
  password?: string;
  generatePassword?: boolean;
  autoConfigured?: boolean;
  installed?: boolean;
  elevatePassword?: boolean;
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
  binaryOverride?: string | null;
  home?: string;
  elevateImplementation?: (options: {
    binary: string;
    password: string;
    env: NodeJS.ProcessEnv;
    platform: NodeJS.Platform;
  }) => Promise<ElevatePasswordResult>;
}): Promise<ConfigureRustDeskResult> {
  const serverHost = required(hostInput, "host", 253).trim();
  const key = required(keyInput, "key", 256).trim();
  const relayHost = cleanString(relayHostInput) ?? serverHost;
  const apiServer = cleanString(apiServerInput) ?? `https://${serverHost}`;
  let parsedApi: URL;
  try {
    parsedApi = new URL(apiServer);
  } catch {
    throw new LinkError("invalid_link_request", "api must be a valid HTTP or HTTPS URL");
  }
  if (parsedApi.protocol !== "https:" && parsedApi.protocol !== "http:") {
    throw new LinkError("invalid_link_request", "api must use http or https");
  }

  let requestedPassword: string | undefined;
  if (passwordInput !== undefined) {
    if (typeof passwordInput !== "string" || passwordInput.length < 6 || passwordInput.length > 64 || /[\r\n\0]/.test(passwordInput)) {
      throw new LinkError("invalid_link_request", "password must be 6-64 characters without control characters");
    }
    requestedPassword = passwordInput;
  } else if (generatePassword) {
    requestedPassword = generateSafePassword(16);
  }

  const stored = await readStoredDesktopState(dataDir);
  const existingPassword = typeof stored?.password === "string" && stored.password.length >= 6 ? stored.password : undefined;
  const finalPassword = requestedPassword ?? existingPassword;
  const configString = encodeRustDeskConfig({ host: serverHost, relayHost, apiServer, key });

  const paths = await resolveTomlPaths({ platform, env, home });
  const binary = binaryOverride !== undefined ? cleanString(binaryOverride) : await findRustDeskBinary({ env, platform });
  const warnings: string[] = [];
  let tomlApplied = false;
  let cliApplied = false;
  let passwordApplied = stored?.passwordApplied === true && !requestedPassword;

  try {
    await writeRustDesk2Config(paths.networkToml, { serverHost, relayHost, apiServer, key });
    tomlApplied = true;
  } catch {
    warnings.push("Failed to write user RustDesk2.toml configuration file");
  }

  if (!binary) {
    warnings.push("RustDesk binary not found; saved OPL Link desktop configuration only");
  } else {
    const cfgRes = await runRustDeskCli(binary, ["--config", configString], env);
    cliApplied = cfgRes.ok;
    if (!cfgRes.ok && !tomlApplied) {
      warnings.push(
        cfgRes.requiresAdmin
          ? "RustDesk CLI requires administrator privileges and RustDesk2.toml could not be written"
          : `Failed to apply RustDesk server config via CLI (code: ${cfgRes.code ?? "unknown"})`,
      );
    }

    const passwordToApply = requestedPassword ?? (elevatePassword && !passwordApplied ? finalPassword : undefined);
    if (passwordToApply) {
      const pwdRes = await runRustDeskCli(binary, ["--password", passwordToApply], env);
      if (pwdRes.ok) {
        passwordApplied = true;
      } else if (pwdRes.requiresAdmin && elevatePassword && platform === "darwin") {
        const elevator = elevateImplementation ?? applyRustDeskPasswordElevated;
        const elev = await elevator({ binary, password: passwordToApply, env, platform });
        if (elev.ok) {
          passwordApplied = true;
        } else {
          passwordApplied = false;
          warnings.push(elev.warning ?? "Failed to apply elevated RustDesk password");
        }
      } else if (requestedPassword) {
        passwordApplied = false;
        // Never include command args or error message text that might echo the password.
        warnings.push(
          pwdRes.requiresAdmin
            ? "RustDesk CLI requires administrator privileges to apply permanent password; server config is active via RustDesk2.toml, set/confirm permanent password in RustDesk Settings -> Security or login with OPL Cloud"
            : `Failed to apply RustDesk password via CLI (code: ${pwdRes.code ?? "unknown"})`,
        );
      }
    }
  }

  const liveId = await readRustDeskDeviceId(binary, { env, platform, home, primaryToml: paths.primaryToml });
  const deviceId = liveId ?? normalizeDeviceId(stored?.deviceId);
  if (binary && !deviceId) {
    warnings.push("RustDesk device ID is not available yet; open RustDesk once to initialize its local ID");
  }

  const configApplied = tomlApplied || cliApplied;
  const stateFile = join(dataDir, DESKTOP_STATE_FILE);
  const nextState: DesktopConfigState = {
    schema: DESKTOP_STATE_SCHEMA,
    protocol: "rustdesk",
    serverHost,
    relayHost,
    apiServer,
    key,
    configString,
    deskUrl: DEFAULT_DESK_URL,
    ...(deviceId ? { deviceId } : {}),
    ...(finalPassword ? { password: finalPassword } : {}),
    cliApplied,
    tomlApplied,
    passwordApplied,
    configApplied,
    autoConfigured,
    ...(tomlApplied ? { rustdeskConfigPath: paths.networkToml } : {}),
    ...(stored?.linkHostId ? { linkHostId: stored.linkHostId } : {}),
    ...(typeof stored?.crossdeskEnabled === "boolean" ? { crossdeskEnabled: stored.crossdeskEnabled } : {}),
    ...(stored?.crossdeskDeviceId ? { crossdeskDeviceId: stored.crossdeskDeviceId } : {}),
    ...(isValidCrossDeskPassword(stored?.crossdeskPassword) ? { crossdeskPassword: stored!.crossdeskPassword } : {}),
    ...(stored?.crossdeskSidecarMode ? { crossdeskSidecarMode: stored.crossdeskSidecarMode } : {}),
    ...(cleanString(stored?.deskSyncToken) ? { deskSyncToken: cleanString(stored?.deskSyncToken) } : {}),
    ...(cleanString(stored?.deskSyncTokenExpiresAt) ? { deskSyncTokenExpiresAt: cleanString(stored?.deskSyncTokenExpiresAt) } : {}),
    updatedAt: new Date().toISOString(),
  };

  await privateDirectory(dataDir);
  await writePrivateJson(stateFile, nextState);

  return {
    configured: true,
    ...(installed ? { installed: true } : {}),
    protocol: "rustdesk",
    binaryFound: Boolean(binary),
    cliApplied,
    tomlApplied,
    passwordApplied,
    configApplied,
    hasManagedPassword: Boolean(finalPassword),
    ...(deviceId ? { deviceId } : {}),
    serverHost,
    relayHost,
    apiServer,
    serverKey: key,
    deskUrl: DEFAULT_DESK_URL,
    configString,
    stateFile,
    ...(tomlApplied ? { rustdeskConfigPath: paths.networkToml } : {}),
    warnings,
  };
}

/** Zero-arg turnkey auto-configuration: discover OPL Desk public config, install if requested, and sync idempotently. */
export async function autoConfigureRustDesk({
  dataDir,
  deskOrigin = DEFAULT_DESK_ORIGIN,
  installIfMissing = false,
  rotatePassword = false,
  elevatePassword = false,
  env = process.env,
  platform = process.platform,
  home,
  binaryOverride,
  fetchImplementation = fetch,
  installImplementation,
  elevateImplementation,
}: {
  dataDir: string;
  deskOrigin?: string;
  installIfMissing?: boolean;
  rotatePassword?: boolean;
  elevatePassword?: boolean;
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
  home?: string;
  binaryOverride?: string | null;
  fetchImplementation?: typeof fetch;
  installImplementation?: (options: { env: NodeJS.ProcessEnv; platform: NodeJS.Platform }) => Promise<{ installed: boolean; warning?: string }>;
  elevateImplementation?: (options: {
    binary: string;
    password: string;
    env: NodeJS.ProcessEnv;
    platform: NodeJS.Platform;
  }) => Promise<ElevatePasswordResult>;
}): Promise<ConfigureRustDeskResult> {
  const discovered = await fetchDeskPublicConfig(deskOrigin, fetchImplementation);
  const paths = await resolveTomlPaths({ platform, env, home });

  let binary = binaryOverride !== undefined ? cleanString(binaryOverride) : await findRustDeskBinary({ env, platform });
  let installed = false;
  const preWarnings: string[] = [];

  if (!binary && installIfMissing) {
    const installer = installImplementation ?? (opts => installRustDeskBinary(opts));
    const outcome = await installer({ env, platform });
    installed = outcome.installed;
    if (outcome.warning) preWarnings.push(outcome.warning);
    if (binaryOverride === undefined) {
      binary = await findRustDeskBinary({ env, platform });
    }
  }

  const [stored, liveToml, liveId] = await Promise.all([
    readStoredDesktopState(dataDir),
    readRustDesk2Config(paths.networkToml),
    readRustDeskDeviceId(binary, { env, platform, home, primaryToml: paths.primaryToml }),
  ]);

  const tomlMatches = Boolean(
    liveToml
    && liveToml.customRendezvousServer === discovered.host
    && liveToml.relayServer === discovered.relayHost
    && liveToml.apiServer === discovered.apiServer
    && liveToml.key === discovered.key,
  );
  const hasStoredPassword = typeof stored?.password === "string" && stored.password.length >= 6;
  const deviceId = liveId ?? normalizeDeviceId(stored?.deviceId);

  if (
    binary
    && deviceId
    && tomlMatches
    && stored?.configString === discovered.encodedConfig
    && hasStoredPassword
    && !rotatePassword
    && (!elevatePassword || stored?.passwordApplied === true)
  ) {
    return {
      configured: true,
      alreadyConfigured: true,
      installed: false,
      protocol: "rustdesk",
      binaryFound: true,
      cliApplied: stored?.cliApplied === true,
      tomlApplied: true,
      passwordApplied: stored?.passwordApplied === true,
      configApplied: true,
      hasManagedPassword: true,
      deviceId,
      serverHost: discovered.host,
      relayHost: discovered.relayHost,
      apiServer: discovered.apiServer,
      serverKey: discovered.key,
      deskUrl: DEFAULT_DESK_URL,
      configString: discovered.encodedConfig,
      stateFile: join(dataDir, DESKTOP_STATE_FILE),
      rustdeskConfigPath: paths.networkToml,
      warnings: preWarnings,
    };
  }

  const result = await configureRustDesk({
    dataDir,
    host: discovered.host,
    relayHost: discovered.relayHost,
    apiServer: discovered.apiServer,
    key: discovered.key,
    generatePassword: rotatePassword || !hasStoredPassword,
    autoConfigured: true,
    installed,
    elevatePassword,
    env,
    platform,
    binaryOverride: binary ?? null,
    home,
    elevateImplementation,
  });

  if (preWarnings.length > 0) {
    return { ...result, warnings: [...preWarnings, ...result.warnings] };
  }
  return result;
}

export interface LocalFleetNodeMetadata {
  fleetNodeId?: string;
  site?: string;
  hardwareSummary?: string;
}

/** Read local OPL Fleet node identity metadata (~/.config/opl-fleet/node.json or env) fail-open. */
export async function readLocalFleetNodeMetadata({
  env = process.env,
  home,
}: {
  env?: NodeJS.ProcessEnv;
  home?: string;
} = {}): Promise<LocalFleetNodeMetadata> {
  const userHome = cleanString(home) ?? cleanString(env.HOME) ?? homedir();
  let fileRecord: Record<string, unknown> | undefined;
  try {
    const rawText = await readFile(join(userHome, ".config", "opl-fleet", "node.json"), "utf8");
    const raw: unknown = JSON.parse(rawText);
    if (isRecord(raw)) fileRecord = raw;
  } catch {
    // Fail-open when ~/.config/opl-fleet/node.json is absent or unreadable.
  }
  const sched = fileRecord && isRecord(fileRecord.scheduling) ? fileRecord.scheduling : undefined;
  const fleetNodeId = cleanString(env.OPL_FLEET_NODE_ID)
    ?? cleanString(fileRecord?.fleet_node_id)
    ?? cleanString(fileRecord?.fleetNodeId)
    ?? cleanString(fileRecord?.node_id)
    ?? cleanString(fileRecord?.id)
    ?? cleanString(hostname());
  const site = cleanString(env.OPL_FLEET_SITE)
    ?? cleanString(fileRecord?.site)
    ?? cleanString(sched?.site);
  const hardwareSummary = cleanString(env.OPL_FLEET_HARDWARE_SUMMARY)
    ?? cleanString(fileRecord?.hardware_summary)
    ?? cleanString(fileRecord?.hardwareSummary)
    ?? cleanString(fileRecord?.display_name);
  return {
    ...(fleetNodeId ? { fleetNodeId } : {}),
    ...(site ? { site } : {}),
    ...(hardwareSummary ? { hardwareSummary } : {}),
  };
}

/** Persist or clear private long-lived OPL Desk sync token inside desktop.json (0600). */
export async function saveDeskSyncToken(
  dataDir: string,
  patch: { token: string | null; expiresAt?: string; deskUrl?: string },
): Promise<void> {
  const stored = await readStoredDesktopState(dataDir);
  const stateFile = join(dataDir, DESKTOP_STATE_FILE);
  const nextToken = patch.token === null ? undefined : cleanString(patch.token);
  const nextExp = patch.token === null ? undefined : cleanString(patch.expiresAt);
  const nextState: DesktopConfigState = {
    schema: DESKTOP_STATE_SCHEMA,
    protocol: "rustdesk",
    serverHost: cleanString(stored?.serverHost) ?? DEFAULT_CROSSDESK_HOST,
    relayHost: cleanString(stored?.relayHost) ?? DEFAULT_CROSSDESK_HOST,
    apiServer: cleanString(stored?.apiServer) ?? DEFAULT_DESK_ORIGIN,
    key: cleanString(stored?.key) ?? "",
    configString: cleanString(stored?.configString) ?? "",
    deskUrl: cleanString(patch.deskUrl) ?? cleanString(stored?.deskUrl) ?? DEFAULT_DESK_URL,
    ...(stored?.deviceId ? { deviceId: stored.deviceId } : {}),
    ...(typeof stored?.password === "string" && stored.password ? { password: stored.password } : {}),
    ...(stored?.cliApplied !== undefined ? { cliApplied: stored.cliApplied } : {}),
    ...(stored?.tomlApplied !== undefined ? { tomlApplied: stored.tomlApplied } : {}),
    ...(stored?.passwordApplied !== undefined ? { passwordApplied: stored.passwordApplied } : {}),
    ...(stored?.configApplied !== undefined ? { configApplied: stored.configApplied } : {}),
    ...(stored?.autoConfigured !== undefined ? { autoConfigured: stored.autoConfigured } : {}),
    ...(stored?.rustdeskConfigPath ? { rustdeskConfigPath: stored.rustdeskConfigPath } : {}),
    ...(stored?.linkHostId ? { linkHostId: stored.linkHostId } : {}),
    ...(typeof stored?.crossdeskEnabled === "boolean" ? { crossdeskEnabled: stored.crossdeskEnabled } : {}),
    ...(stored?.crossdeskDeviceId ? { crossdeskDeviceId: stored.crossdeskDeviceId } : {}),
    ...(isValidCrossDeskPassword(stored?.crossdeskPassword) ? { crossdeskPassword: stored!.crossdeskPassword } : {}),
    ...(stored?.crossdeskSidecarMode ? { crossdeskSidecarMode: stored.crossdeskSidecarMode } : {}),
    ...(nextToken ? { deskSyncToken: nextToken } : {}),
    ...(nextToken && nextExp ? { deskSyncTokenExpiresAt: nextExp } : {}),
    updatedAt: new Date().toISOString(),
  };
  await privateDirectory(dataDir);
  await writePrivateJson(stateFile, nextState);
}

export async function readDeskSyncToken(dataDir: string): Promise<{ token: string; expiresAtMs?: number } | undefined> {
  const stored = await readStoredDesktopState(dataDir);
  const token = cleanString(stored?.deskSyncToken);
  if (!token) return undefined;
  const rawExp = cleanString(stored?.deskSyncTokenExpiresAt);
  const expMs = rawExp ? Date.parse(rawExp) : Number.NaN;
  if (Number.isFinite(expMs) && expMs <= Date.now()) {
    return undefined;
  }
  return {
    token,
    ...(Number.isFinite(expMs) ? { expiresAtMs: expMs } : {}),
  };
}

/** Exchange an ephemeral Cloud grant (or active token) for a persistent headless OPL Desk sync token. */
export async function issueDeskSyncToken({
  deskOrigin = DEFAULT_DESK_ORIGIN,
  grantToken,
  linkHostId,
  hostname: machineHostname,
  platform: machinePlatform = process.platform,
  fetchImplementation = fetch,
}: {
  deskOrigin?: string;
  grantToken: string;
  linkHostId?: string;
  hostname?: string;
  platform?: string;
  fetchImplementation?: typeof fetch;
}): Promise<{ token: string; expiresAt?: string } | null> {
  const cleanGrant = cleanString(grantToken);
  if (!cleanGrant) return null;
  let parsedOrigin: URL;
  try {
    parsedOrigin = new URL(deskOrigin);
  } catch {
    return null;
  }
  if (parsedOrigin.protocol !== "https:" && parsedOrigin.protocol !== "http:") return null;
  try {
    const response = await fetchImplementation(parsedOrigin.origin + "/api/devices/issue-sync-token", {
      method: "POST",
      redirect: "error",
      signal: AbortSignal.timeout(8_000),
      headers: {
        accept: "application/json",
        "content-type": "application/json",
        authorization: "Bearer " + cleanGrant,
      },
      body: JSON.stringify({
        link_host_id: cleanString(linkHostId) ?? "",
        hostname: cleanString(machineHostname) ?? hostname(),
        platform: cleanString(machinePlatform) ?? process.platform,
      }),
    });
    const data = await response.json().catch(() => undefined);
    await response.body?.cancel().catch(() => {});
    if (!response.ok || !isRecord(data)) return null;
    const token = cleanString(data.sync_token);
    if (!token) return null;
    const expiresIn = typeof data.expires_in === "number" && Number.isFinite(data.expires_in) && data.expires_in > 0
      ? data.expires_in
      : undefined;
    return {
      token,
      ...(expiresIn ? { expiresAt: new Date(Date.now() + expiresIn * 1000).toISOString() } : {}),
    };
  } catch {
    return null;
  }
}

/** Fail-open silent synchronization of CrossDesk / RustDesk host credentials to OPL Desk using a Cloud service grant or persistent sync token. */
export async function syncDesktopToDesk({
  deskOrigin = DEFAULT_DESK_ORIGIN,
  grantToken,
  linkHostId,
  fleetNodeId,
  site,
  hardwareSummary,
  alias,
  hostname: machineHostname,
  platform: machinePlatform = process.platform,
  crossdeskId,
  crossdeskPassword,
  rustdeskId,
  rustdeskPassword,
  fetchImplementation = fetch,
}: {
  deskOrigin?: string;
  grantToken?: string;
  linkHostId?: string;
  fleetNodeId?: string;
  site?: string;
  hardwareSummary?: string;
  alias?: string;
  hostname?: string;
  platform?: string;
  crossdeskId?: string;
  crossdeskPassword?: string;
  rustdeskId?: string;
  rustdeskPassword?: string;
  fetchImplementation?: typeof fetch;
}): Promise<{ synced: boolean; matched?: boolean; status?: number; warning?: string }> {
  const token = cleanString(grantToken);
  const cleanCdId = normalizeDeviceId(crossdeskId) ?? "";
  const cleanRdId = normalizeDeviceId(rustdeskId) ?? "";
  if (!token) {
    return { synced: false, warning: "No opl_desk grant token available" };
  }
  if (!cleanCdId && !cleanRdId) {
    return { synced: false, warning: "No CrossDesk or RustDesk device ID available to sync" };
  }
  let parsedOrigin: URL;
  try {
    parsedOrigin = new URL(deskOrigin);
  } catch {
    return { synced: false, warning: "Invalid deskOrigin URL" };
  }
  if (parsedOrigin.protocol !== "https:" && parsedOrigin.protocol !== "http:") {
    return { synced: false, warning: "Invalid deskOrigin protocol" };
  }
  const cleanFleetId = cleanString(fleetNodeId);
  const cleanSite = cleanString(site);
  const cleanHardware = cleanString(hardwareSummary);
  const body = {
    target_device_id: "",
    link_host_id: cleanString(linkHostId) ?? "",
    ...(cleanFleetId ? { fleet_node_id: cleanFleetId } : {}),
    ...(cleanSite ? { site: cleanSite } : {}),
    ...(cleanHardware ? { hardware_summary: cleanHardware } : {}),
    alias: cleanString(alias) ?? "",
    hostname: cleanString(machineHostname) ?? hostname(),
    platform: cleanString(machinePlatform) ?? process.platform,
    crossdesk_id: cleanCdId,
    crossdesk_password: isValidCrossDeskPassword(crossdeskPassword) ? crossdeskPassword : null,
    rustdesk_id: cleanRdId,
    rustdesk_password: cleanString(rustdeskPassword) ?? null,
    create_if_missing: true,
  };
  try {
    const response = await fetchImplementation(parsedOrigin.origin + "/api/devices/sync-link-host", {
      method: "POST",
      redirect: "error",
      signal: AbortSignal.timeout(8_000),
      headers: {
        accept: "application/json",
        "content-type": "application/json",
        authorization: "Bearer " + token,
      },
      body: JSON.stringify(body),
    });
    const data = await response.json().catch(() => undefined);
    await response.body?.cancel().catch(() => {});
    if (!response.ok) {
      return { synced: false, status: response.status, warning: `Desk sync returned HTTP ${response.status}` };
    }
    const record = isRecord(data) ? data : {};
    return {
      synced: true,
      matched: record.matched === true,
      status: response.status,
    };
  } catch (error) {
    return {
      synced: false,
      warning: error instanceof Error ? error.message : "Desk sync request failed",
    };
  }
}

/** Sync host desktop credentials to OPL Desk using persisted sync token fallback & fail-open Fleet metadata. */
export async function syncDesktopPersistent({
  dataDir,
  deskOrigin = DEFAULT_DESK_ORIGIN,
  grantToken,
  linkHostId,
  alias,
  hostname: machineHostname,
  platform: machinePlatform = process.platform,
  crossdeskId,
  crossdeskPassword,
  rustdeskId,
  rustdeskPassword,
  env = process.env,
  home,
  fetchImplementation = fetch,
}: {
  dataDir: string;
  deskOrigin?: string;
  grantToken?: string;
  linkHostId?: string;
  alias?: string;
  hostname?: string;
  platform?: string;
  crossdeskId?: string;
  crossdeskPassword?: string;
  rustdeskId?: string;
  rustdeskPassword?: string;
  env?: NodeJS.ProcessEnv;
  home?: string;
  fetchImplementation?: typeof fetch;
}): Promise<{
  synced: boolean;
  matched?: boolean;
  status?: number;
  warning?: string;
  usedStoredSyncToken: boolean;
  issuedSyncToken: boolean;
  fleetNodeId?: string;
  site?: string;
}> {
  const cleanGrant = cleanString(grantToken);
  const fleetMeta = await readLocalFleetNodeMetadata({ env, home });
  const effectiveHostname = cleanString(machineHostname) ?? fleetMeta.fleetNodeId ?? hostname();
  let stored = await readDeskSyncToken(dataDir);
  let issuedSyncToken = false;

  const needsRenewal = !stored
    || (stored.expiresAtMs !== undefined && stored.expiresAtMs - Date.now() <= 24 * 60 * 60 * 1000);
  if (cleanGrant && needsRenewal) {
    const issued = await issueDeskSyncToken({
      deskOrigin,
      grantToken: cleanGrant,
      linkHostId,
      hostname: effectiveHostname,
      platform: machinePlatform,
      fetchImplementation,
    });
    if (issued) {
      await saveDeskSyncToken(dataDir, { token: issued.token, expiresAt: issued.expiresAt, deskUrl: deskOrigin });
      stored = { token: issued.token };
      issuedSyncToken = true;
    }
  }

  let authToken = stored?.token ?? cleanGrant;
  let usedStoredSyncToken = Boolean(stored?.token && authToken === stored.token);
  if (!authToken) {
    return {
      synced: false,
      warning: "No opl_desk grant token or stored deskSyncToken available",
      usedStoredSyncToken: false,
      issuedSyncToken,
      ...(fleetMeta.fleetNodeId ? { fleetNodeId: fleetMeta.fleetNodeId } : {}),
      ...(fleetMeta.site ? { site: fleetMeta.site } : {}),
    };
  }

  let res = await syncDesktopToDesk({
    deskOrigin,
    grantToken: authToken,
    linkHostId,
    fleetNodeId: fleetMeta.fleetNodeId,
    site: fleetMeta.site,
    hardwareSummary: fleetMeta.hardwareSummary,
    alias,
    hostname: effectiveHostname,
    platform: machinePlatform,
    crossdeskId,
    crossdeskPassword,
    rustdeskId,
    rustdeskPassword,
    fetchImplementation,
  });

  if (usedStoredSyncToken && !res.synced && res.status === 401) {
    await saveDeskSyncToken(dataDir, { token: null });
    if (cleanGrant) {
      const reissued = await issueDeskSyncToken({
        deskOrigin,
        grantToken: cleanGrant,
        linkHostId,
        hostname: effectiveHostname,
        platform: machinePlatform,
        fetchImplementation,
      });
      if (reissued) {
        await saveDeskSyncToken(dataDir, { token: reissued.token, expiresAt: reissued.expiresAt, deskUrl: deskOrigin });
        issuedSyncToken = true;
        authToken = reissued.token;
        usedStoredSyncToken = true;
      } else {
        authToken = cleanGrant;
        usedStoredSyncToken = false;
      }
      res = await syncDesktopToDesk({
        deskOrigin,
        grantToken: authToken,
        linkHostId,
        fleetNodeId: fleetMeta.fleetNodeId,
        site: fleetMeta.site,
        hardwareSummary: fleetMeta.hardwareSummary,
        alias,
        hostname: effectiveHostname,
        platform: machinePlatform,
        crossdeskId,
        crossdeskPassword,
        rustdeskId,
        rustdeskPassword,
        fetchImplementation,
      });
    }
  }

  return {
    ...res,
    usedStoredSyncToken,
    issuedSyncToken,
    ...(fleetMeta.fleetNodeId ? { fleetNodeId: fleetMeta.fleetNodeId } : {}),
    ...(fleetMeta.site ? { site: fleetMeta.site } : {}),
  };
}
