import { execFile as execFileCallback } from "node:child_process";
import { randomBytes } from "node:crypto";
import { readFile } from "node:fs/promises";
import { homedir, hostname } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";
import { findBinary, privateDirectory, readPrivateJson, writePrivateJson } from "./runtime.js";
import { LinkError, isRecord, required } from "./types.js";

const execFile = promisify(execFileCallback);

export const DESKTOP_STATE_SCHEMA = "opl_link_desktop.v1";
export const DESKTOP_STATE_FILE = "desktop.json";
export const DEFAULT_DESK_URL = "https://desk.medopl.com";

const DEVICE_ID_RE = /^[A-Za-z0-9_-]{6,32}$/;
const PASSWORD_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789";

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
  updatedAt: string;
}

export interface DesktopInfo {
  available: boolean;
  protocol: "rustdesk";
  deviceId?: string;
  hostname: string;
  platform: string;
  serverHost?: string;
  relayHost?: string;
  apiServer?: string;
  deskUrl: string;
  configString?: string;
  hasManagedPassword: boolean;
  password?: string;
  reason?: string;
}

export interface ConfigureRustDeskResult {
  configured: true;
  protocol: "rustdesk";
  binaryFound: boolean;
  cliApplied: boolean;
  passwordApplied: boolean;
  hasManagedPassword: boolean;
  deviceId?: string;
  serverHost: string;
  relayHost: string;
  apiServer: string;
  deskUrl: string;
  configString: string;
  stateFile: string;
  warnings: string[];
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

function tomlConfigPaths(platform: NodeJS.Platform, env: NodeJS.ProcessEnv, home?: string): string[] {
  const resolvedHome = home ?? (env.HOME?.trim() || homedir());
  if (platform === "darwin") {
    return [join(resolvedHome, "Library", "Preferences", "com.carriez.RustDesk", "RustDesk.toml")];
  }
  if (platform === "win32") {
    const appData = env.APPDATA?.trim() || join(resolvedHome, "AppData", "Roaming");
    return [join(appData, "RustDesk", "config", "RustDesk.toml")];
  }
  const configHome = env.XDG_CONFIG_HOME?.trim() || join(resolvedHome, ".config");
  return [join(configHome, "rustdesk", "RustDesk.toml")];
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

/** Locate RustDesk desktop binary across macOS, Windows, and Linux PATH. */
export async function findRustDeskBinary(options: {
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
} = {}): Promise<string | undefined> {
  const env = options.env ?? process.env;
  const platform = options.platform ?? process.platform;
  const explicit = cleanString(env.OPL_RUSTDESK_BIN);
  if (explicit) {
    const found = await findBinary(explicit, env);
    if (found) return found;
  }
  if (platform === "darwin") {
    const macBinary = await findBinary("/Applications/RustDesk.app/Contents/MacOS/RustDesk", env);
    if (macBinary) return macBinary;
  } else if (platform === "win32") {
    const winBinary = await findBinary("C:\\Program Files\\RustDesk\\rustdesk.exe", env);
    if (winBinary) return winBinary;
  }
  return findBinary("rustdesk", env);
}

async function readRustDeskDeviceId(
  binary: string | undefined,
  options: { env?: NodeJS.ProcessEnv; platform?: NodeJS.Platform; home?: string } = {},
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
  for (const configPath of tomlConfigPaths(platform, env, options.home)) {
    try {
      const content = await readFile(configPath, "utf8");
      const match = /(?:^|\r?\n)\s*id\s*=\s*['"]([A-Za-z0-9_-]{6,32})['"]/.exec(content);
      if (match?.[1]) return match[1];
    } catch {
      // Fail-open when RustDesk.toml does not exist yet.
    }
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

/** Read host RustDesk desktop info fail-open for Noise RPC and local CLI status. */
export async function readDesktopInfo({
  dataDir,
  includeSecret = false,
  hostName = hostname(),
  env = process.env,
  platform = process.platform,
  binaryOverride,
  home,
}: {
  dataDir: string;
  includeSecret?: boolean;
  hostName?: string;
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
  binaryOverride?: string | null;
  home?: string;
}): Promise<DesktopInfo> {
  const stored = await readStoredDesktopState(dataDir);
  const binary = binaryOverride !== undefined ? cleanString(binaryOverride) : await findRustDeskBinary({ env, platform });
  const liveId = await readRustDeskDeviceId(binary, { env, platform, home });
  const deviceId = liveId ?? normalizeDeviceId(stored?.deviceId);
  const available = Boolean(binary || deviceId);

  const serverHost = cleanString(stored?.serverHost);
  const relayHost = cleanString(stored?.relayHost);
  const apiServer = cleanString(stored?.apiServer);
  const key = cleanString(stored?.key);
  const deskUrl = cleanString(stored?.deskUrl) ?? DEFAULT_DESK_URL;
  const configString = cleanString(stored?.configString)
    ?? (serverHost && key ? encodeRustDeskConfig({ host: serverHost, relayHost, apiServer, key }) : undefined);

  const storedPassword = typeof stored?.password === "string" && stored.password.length > 0 ? stored.password : undefined;
  const hasManagedPassword = Boolean(storedPassword);

  return {
    available,
    protocol: "rustdesk",
    ...(deviceId ? { deviceId } : {}),
    hostname: hostName,
    platform,
    ...(serverHost ? { serverHost } : {}),
    ...(relayHost ? { relayHost } : {}),
    ...(apiServer ? { apiServer } : {}),
    deskUrl,
    ...(configString ? { configString } : {}),
    hasManagedPassword,
    ...(includeSecret && storedPassword ? { password: storedPassword } : {}),
    ...(!available ? { reason: "RustDesk is not installed on this host" } : {}),
  };
}

/** Configure local RustDesk server/password settings and persist private desktop state (0600). */
export async function configureRustDesk({
  dataDir,
  host: hostInput,
  relayHost: relayHostInput,
  apiServer: apiServerInput,
  key: keyInput,
  password: passwordInput,
  generatePassword = false,
  env = process.env,
  platform = process.platform,
  binaryOverride,
  home,
}: {
  dataDir: string;
  host: string;
  relayHost?: string;
  apiServer?: string;
  key: string;
  password?: string;
  generatePassword?: boolean;
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
  binaryOverride?: string | null;
  home?: string;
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

  const binary = binaryOverride !== undefined ? cleanString(binaryOverride) : await findRustDeskBinary({ env, platform });
  const warnings: string[] = [];
  let cliApplied = false;
  let passwordApplied = false;

  if (!binary) {
    warnings.push("RustDesk binary not found; saved OPL Link desktop configuration only");
  } else {
    try {
      await execFile(binary, ["--config", configString], { timeout: 8000, windowsHide: true, env });
      cliApplied = true;
    } catch (error) {
      const code = error && typeof error === "object" && "code" in error ? String((error as { code?: unknown }).code) : "unknown";
      warnings.push(`Failed to apply RustDesk server config via CLI (code: ${code})`);
    }
    if (requestedPassword) {
      try {
        await execFile(binary, ["--password", requestedPassword], { timeout: 8000, windowsHide: true, env });
        passwordApplied = true;
      } catch (error) {
        // Never include command args or error message text that might echo the password.
        const code = error && typeof error === "object" && "code" in error ? String((error as { code?: unknown }).code) : "unknown";
        warnings.push(`Failed to apply RustDesk password via CLI (code: ${code})`);
      }
    }
  }

  const liveId = await readRustDeskDeviceId(binary, { env, platform, home });
  const deviceId = liveId ?? normalizeDeviceId(stored?.deviceId);
  if (binary && !deviceId) {
    warnings.push("RustDesk device ID is not available yet; open RustDesk once to initialize its local ID");
  }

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
    updatedAt: new Date().toISOString(),
  };

  await privateDirectory(dataDir);
  await writePrivateJson(stateFile, nextState);

  return {
    configured: true,
    protocol: "rustdesk",
    binaryFound: Boolean(binary),
    cliApplied,
    passwordApplied,
    hasManagedPassword: Boolean(finalPassword),
    ...(deviceId ? { deviceId } : {}),
    serverHost,
    relayHost,
    apiServer,
    deskUrl: DEFAULT_DESK_URL,
    configString,
    stateFile,
    warnings,
  };
}
