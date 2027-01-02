import { execFile as execFileCallback } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync } from "node:fs";
import { chmod, mkdir, open, readFile, rename, rm, stat } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, join, posix as posixPath } from "node:path";
import { promisify } from "node:util";
import { errorCode, findBinary } from "./runtime.js";

const execFile = promisify(execFileCallback);

export function cleanString(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

export function isPidAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return errorCode(error) === "EPERM";
  }
}

export async function atomicWriteFile(
  filePath: string,
  content: string | Buffer,
  options: { mode?: number; dirMode?: number; ensureExecOnPosix?: boolean } = {},
): Promise<void> {
  const mode = options.mode ?? 0o600;
  await mkdir(dirname(filePath), { recursive: true, mode: options.dirMode ?? 0o700 });
  const tempPath = `${filePath}.${randomUUID()}.tmp`;
  try {
    const fh = await open(tempPath, "wx", mode);
    try {
      if (typeof content === "string") await fh.writeFile(content, "utf8");
      else await fh.writeFile(content);
      await fh.sync();
    } finally {
      await fh.close();
    }
    await rename(tempPath, filePath);
    if (options.ensureExecOnPosix && process.platform !== "win32") {
      await chmod(filePath, mode);
    }
  } finally {
    await rm(tempPath, { force: true }).catch(() => {});
  }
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

export async function resolvePlatformConfigPath(options: {
  platform?: NodeJS.Platform;
  env?: NodeJS.ProcessEnv;
  home?: string;
  macParts?: string[];
  winEnvKey: string;
  winFallbackParts: string[];
  winSubParts: string[];
  wslOverrideEnv: string;
  xdgEnvKey: string;
  xdgFallbackRel: string;
  linuxSubParts: string[];
}): Promise<string> {
  const platform = options.platform ?? process.platform;
  const env = options.env ?? process.env;
  const resolvedHome = options.home ?? (cleanString(env.HOME) || homedir());

  if (platform === "darwin" && options.macParts) {
    return join(resolvedHome, ...options.macParts);
  }
  if (platform === "win32") {
    const root = cleanString(env[options.winEnvKey]) ?? join(resolvedHome, ...options.winFallbackParts);
    return join(root, ...options.winSubParts);
  }
  if (isWsl(platform, env)) {
    const override = cleanString(env[options.wslOverrideEnv]);
    const converted = override ? windowsPathToWsl(override) : undefined;
    if (converted) return posixPath.join(converted, ...options.winSubParts);
    const token = `%${options.winEnvKey}%`;
    try {
      const { stdout } = await execFile("cmd.exe", ["/c", "echo", token], { timeout: 3000, windowsHide: true, env });
      const rawRoot = cleanString(stdout.split(/\r?\n/)[0]);
      if (rawRoot && !rawRoot.includes(token)) {
        const wslRoot = windowsPathToWsl(rawRoot);
        if (wslRoot && existsSync(posixPath.dirname(wslRoot))) {
          return posixPath.join(wslRoot, ...options.winSubParts);
        }
      }
    } catch {
      // Fall back to Linux XDG path when cmd.exe is unavailable in WSL.
    }
  }
  const xdgRoot = cleanString(env[options.xdgEnvKey]) ?? join(resolvedHome, options.xdgFallbackRel);
  return join(xdgRoot, ...options.linuxSubParts);
}

export async function findDesktopBinary(options: {
  env?: NodeJS.ProcessEnv;
  platform?: NodeJS.Platform;
  explicitEnvKey: string;
  macPath: string;
  winPath: string;
  wslPath: string;
  binName: string;
}): Promise<string | undefined> {
  const env = options.env ?? process.env;
  const platform = options.platform ?? process.platform;
  const explicit = cleanString(env[options.explicitEnvKey]);
  if (explicit) return findBinary(explicit, env);
  if (platform === "darwin") {
    const macBinary = await findBinary(options.macPath, env);
    if (macBinary) return macBinary;
  } else if (platform === "win32") {
    const winBinary = await findBinary(options.winPath, env);
    if (winBinary) return winBinary;
  } else if (isWsl(platform, env)) {
    try {
      if ((await stat(options.wslPath)).isFile()) return options.wslPath;
    } catch {
      // Fall through to native PATH lookup.
    }
  }
  return findBinary(options.binName, env);
}

export async function upsertIniSectionFile(
  filePath: string,
  options: {
    sectionHeader: string;
    managedEntries: Array<[string, string]>;
    extractKey: (line: string) => string | undefined;
    transformTopLines?: (topLines: string[]) => string[];
    preserveBom?: boolean;
  },
): Promise<void> {
  const existing = await readFile(filePath, "utf8").catch(() => "");
  const hasBom = Boolean(options.preserveBom && existing.startsWith("\uFEFF"));
  const rawBody = hasBom ? existing.slice(1) : existing;
  const lines = rawBody ? rawBody.replace(/\r\n/g, "\n").split("\n") : [];
  while (lines.length > 0 && lines.at(-1) === "") lines.pop();

  let topLines: string[];
  let restLines: string[];
  if (options.transformTopLines) {
    const firstSec = lines.findIndex(line => /^\[[^\]]+\]\s*$/.test(line.trim()));
    topLines = options.transformTopLines(firstSec === -1 ? [...lines] : lines.slice(0, firstSec));
    restLines = firstSec === -1 ? [] : lines.slice(firstSec);
  } else {
    topLines = [];
    restLines = lines;
  }

  const managed = new Map(options.managedEntries);
  const targetHeader = options.sectionHeader.toLowerCase();
  const sectionStart = restLines.findIndex(line => line.trim().toLowerCase() === targetHeader);
  let nextRestLines: string[];
  if (sectionStart === -1) {
    nextRestLines = [
      ...restLines,
      ...(restLines.length > 0 ? [""] : []),
      options.sectionHeader,
      ...options.managedEntries.map(([k, v]) => `${k} = ${v}`),
    ];
  } else {
    let sectionEnd = restLines.findIndex((line, idx) => idx > sectionStart && /^\[[^\]]+\]\s*$/.test(line.trim()));
    if (sectionEnd === -1) sectionEnd = restLines.length;
    const seen = new Set<string>();
    const before = restLines.slice(0, sectionStart + 1);
    const body = restLines.slice(sectionStart + 1, sectionEnd).map(line => {
      const key = options.extractKey(line);
      if (key && managed.has(key)) {
        seen.add(key);
        return `${key} = ${managed.get(key)}`;
      }
      return line;
    });
    while (body.length > 0 && body.at(-1) === "") body.pop();
    for (const [k, v] of options.managedEntries) {
      if (!seen.has(k)) body.push(`${k} = ${v}`);
    }
    const after = restLines.slice(sectionEnd);
    nextRestLines = [...before, ...body, ...(after.length > 0 ? ["", ...after] : [])];
  }

  const combined = options.transformTopLines ? [...topLines, "", ...nextRestLines] : nextRestLines;
  const output = (hasBom ? "\uFEFF" : "") + combined.join("\n") + "\n";
  await atomicWriteFile(filePath, output);
}
