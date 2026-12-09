import { execFile } from "node:child_process";
import { existsSync } from "node:fs";
import { mkdir, readFile, rm, writeFile } from "node:fs/promises";
import { homedir } from "node:os";
import { delimiter, dirname, join } from "node:path";
import { promisify } from "node:util";
import { errorCode, privateDirectory } from "./runtime.js";
import { LinkError } from "./types.js";

const run = promisify(execFile);
const LAUNCH_LABEL = "com.onepersonlab.link-host";
const SYSTEMD_UNIT = "opl-link-host.service";
const HOMEBREW_CELLAR_NODE = /^(\/opt\/homebrew|\/usr\/local)\/Cellar\/(node(?:@[^/]+)?)\/[^/]+\/bin\/node$/;
export type ServiceAction = "install" | "uninstall" | "start" | "stop" | "restart" | "status";
export interface ServiceOptions { node: string; cli: string; dataDir: string; args?: string[]; path?: string; cwd?: string }
export interface ServiceBehavior { deferStart?: boolean }

export function stableNodeExecutable(nodePath: string, exists: (path: string) => boolean = existsSync): string {
  const match = HOMEBREW_CELLAR_NODE.exec(nodePath);
  if (!match) return nodePath;
  const stable = `${match[1]}/opt/${match[2]}/bin/node`;
  return exists(stable) ? stable : nodePath;
}

export function isLaunchAgentRunning(printOutput: string): boolean {
  return /^\s*state\s*=\s*running\b/m.test(printOutput) && !/^\s*active count\s*=\s*0\b/m.test(printOutput);
}

export function normalizeServicePath(
  rawPath: string | undefined,
  home = homedir(),
  platform: NodeJS.Platform = process.platform
): string | undefined {
  if (platform === "win32") return rawPath;
  const existing = (rawPath ?? "").split(delimiter).filter(Boolean);
  const standard = [
    join(home, ".opl", "bin"),
    join(home, ".opl", "one-person-lab", "bin"),
    ...(platform === "darwin" ? [
      join(home, "Library", "Application Support", "OPL", "runtime", "current", "bin"),
      join(home, "Library", "Application Support", "opl-studio", "runtime", "current", "bin"),
    ] : []),
    join(home, ".local", "bin"),
    ...(platform === "darwin" ? ["/opt/homebrew/bin"] : []),
    "/usr/local/bin",
    "/usr/bin",
    "/bin",
  ];
  const seen = new Set<string>();
  const merged: string[] = [];
  for (const entry of [...existing, ...standard]) {
    if (!seen.has(entry)) {
      seen.add(entry);
      merged.push(entry);
    }
  }
  return merged.join(delimiter);
}

function argumentsFor(options: ServiceOptions) {
  return [options.node, options.cli, "start", "--data-dir", options.dataDir, ...options.args ?? []];
}
function xml(value: string) {
  return value.replace(/[<>&"']/g, char => ({ "<": "&lt;", ">": "&gt;", "&": "&amp;", '"': "&quot;", "'": "&apos;" })[char]!);
}
function unit(value: string) {
  if (value.includes("\0")) throw new Error("NUL is invalid in a service argument");
  return '"' + value.replace(/([\\"])/g, "\\$1").replaceAll("%", "%%").replaceAll("$", () => "$$")
    .replaceAll("\n", "\\n").replaceAll("\r", "\\r").replaceAll("\t", "\\t") + '"';
}

export function launchAgentPlist(options: ServiceOptions) {
  const args = argumentsFor(options).map(value => "    <string>" + xml(value) + "</string>").join("\n");
  const log = xml(join(options.dataDir, "host.log"));
  return [
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
    '<plist version="1.0">', "<dict>",
    "  <key>Label</key><string>" + LAUNCH_LABEL + "</string>",
    "  <key>ProgramArguments</key>", "  <array>", args, "  </array>",
    ...(options.path ? ["  <key>EnvironmentVariables</key>", "  <dict><key>PATH</key><string>" + xml(options.path) + "</string></dict>"] : []),
    ...(options.cwd ? ["  <key>WorkingDirectory</key><string>" + xml(options.cwd) + "</string>"] : []),
    "  <key>StandardOutPath</key><string>" + log + "</string>",
    "  <key>StandardErrorPath</key><string>" + log + "</string>",
    "  <key>RunAtLoad</key><true/>", "  <key>KeepAlive</key><true/>",
    "  <key>ProcessType</key><string>Background</string>",
    "</dict>", "</plist>", ""
  ].join("\n");
}

export function systemdServiceUnit(options: ServiceOptions) {
  const cwd = options.cwd;
  if (cwd && (!cwd.startsWith("/") || /[\r\n\0]/.test(cwd) || cwd.endsWith("\\"))) {
    throw new LinkError("invalid_link_workspace", "Choose an absolute service working directory");
  }
  return [
    "[Unit]", "Description=OPL Link Host", "After=network-online.target", "",
    "[Service]", "Type=simple", "ExecStart=" + argumentsFor(options).map(unit).join(" "),
    ...(options.path ? ["Environment=" + unit("PATH=" + options.path).replaceAll("$$", () => "$")] : []),
    ...(cwd ? ["WorkingDirectory=" + cwd.replaceAll("%", "%%")] : []),
    "Restart=on-failure", "RestartSec=3s", "UMask=0077", "", "[Install]", "WantedBy=default.target", ""
  ].join("\n");
}

export async function manageService(
  action: ServiceAction,
  options: ServiceOptions,
  platform = process.platform,
  home = homedir(),
  behavior: ServiceBehavior = {}
) {
  if (platform === "win32" && action === "status") {
    return { file: null, installed: false, active: false, platform: "win32" };
  }
  if (platform !== "darwin" && platform !== "linux") throw new LinkError("link_platform_unsupported", "Service management supports macOS and Linux");
  const mac = platform === "darwin";
  const file = mac ? join(home, "Library", "LaunchAgents", LAUNCH_LABEL + ".plist")
    : join(process.env.XDG_CONFIG_HOME || join(home, ".config"), "systemd", "user", SYSTEMD_UNIT);
  const domain = "gui/" + process.getuid?.();
  const target = domain + "/" + LAUNCH_LABEL;
  const control = (...args: string[]) => run(mac ? "launchctl" : "systemctl", mac ? args : ["--user", ...args], { timeout: 15_000 });
  const present = () => readFile(file, "utf8").catch(error => { if (errorCode(error) === "ENOENT") return undefined; throw error; });
  const registered = async () => mac && await control("print", target).then(() => true, () => false);
  const start = async () => {
    if (!await present()) throw new LinkError("link_service_not_installed", "Install the user service first", 404);
    if (!mac) { await control("start", SYSTEMD_UNIT); return; }
    if (!await registered()) await control("bootstrap", domain, file);
    else await control("kickstart", target);
  };
  if (action === "install") {
    const value = mac ? launchAgentPlist(options) : systemdServiceUnit(options);
    const existing = await present();
    if (existing !== undefined && existing !== value) throw new LinkError("link_service_config_conflict", "Uninstall the existing service before changing its configuration", 409);
    if (mac) await privateDirectory(options.dataDir);
    await mkdir(dirname(file), { recursive: true });
    if (existing === undefined) await writeFile(file, value, { mode: 0o600, flag: "wx" });
    if (behavior.deferStart) {
      if (!mac) {
        await control("daemon-reload");
        await control("enable", SYSTEMD_UNIT);
      }
      return { file, installed: true, handoff: true };
    }
    if (mac) await start();
    else { await control("daemon-reload"); await control("enable", "--now", SYSTEMD_UNIT); }
    return { file, installed: true };
  }
  if (action === "status") {
    const installed = await present() !== undefined;
    if (!installed) return { file, installed, active: false };
    if (mac) {
      const active = await control("print", target).then(({ stdout }) => isLaunchAgentRunning(stdout), () => false);
      return { file, installed, active };
    }
    return { file, installed, active: await control("is-active", "--quiet", SYSTEMD_UNIT).then(() => true, () => false) };
  }
  if (action === "uninstall") {
    if (!await present()) return { file, installed: false };
    if (mac) { if (await registered()) await control("bootout", target); }
    else await control("disable", "--now", SYSTEMD_UNIT);
    await rm(file);
    if (!mac) await control("daemon-reload");
    return { file, installed: false };
  }
  if (action === "start") await start();
  else if (action === "stop") {
    if (!mac) await control("stop", SYSTEMD_UNIT);
    else if (await registered()) await control("bootout", target);
  } else if (!mac) await control("restart", SYSTEMD_UNIT);
  else if (await registered()) await control("kickstart", "-k", target);
  else await start();
  return { file, action };
}

