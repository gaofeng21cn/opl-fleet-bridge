import { execFileSync, spawn } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { delimiter, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("..", import.meta.url));
const home = homedir();
const win = process.platform === "win32";
const configDir = win
  ? join(process.env.LOCALAPPDATA || home, "OPLFleetBridge")
  : join(process.env.XDG_CONFIG_HOME || join(home, ".config"), "opl-fleet-bridge");
const config = process.env.OPL_FLEET_BRIDGE_MODULES ?? join(configDir, "modules.json");
const state = process.env.OPL_FLEET_BRIDGE_STATE_DIR ?? (win
  ? join(configDir, "state") : join(process.env.XDG_STATE_HOME || join(home, ".local", "state"), "opl-fleet", "bridge"));
const slots = join(state, "slots");
const childEnv = {
  ...process.env,
  OPL_FLEET_BRIDGE_EMBEDDED: "1",
  OPL_FLEET_BRIDGE_STATE_DIR: state,
  OPL_BRIDGE_STATE_DIR: process.env.OPL_BRIDGE_STATE_DIR || join(state, "host"),
  OPL_DAEMON_ALLOWED_ROOTS: process.env.OPL_DAEMON_ALLOWED_ROOTS || home,
  PYTHONPATH: process.env.PYTHONPATH || "",
};
if (process.env.OPL_FLEET_BRIDGE_NODE_IS_ELECTRON === "1") {
  childEnv.ELECTRON_RUN_AS_NODE = "1";
}
const node = process.execPath;
const pulse = process.env.OPL_BRIDGE_PULSE_BINARY || (win
  ? join(root, "windows", "runtime", "OPLFleetAgentProvider.exe")
  : join(root, ".build", "linux", "opl-pulse-fuel"));
if (!process.env.OPL_FUEL_CORE_BIN && !win && existsSync(pulse)) {
  childEnv.OPL_FUEL_CORE_BIN = pulse;
}

let cachedWslOplLinux = null;
let cachedWslProbeAt = 0;
function detectWslOplLinux() {
  if (!win) return false;
  const now = Date.now();
  if (cachedWslOplLinux !== null && (cachedWslOplLinux || now - cachedWslProbeAt < 15_000)) {
    return cachedWslOplLinux;
  }
  cachedWslProbeAt = now;
  try {
    const raw = execFileSync("wsl.exe", ["-l", "-q"], { windowsHide: true, timeout: 4000 });
    const text = raw.includes(0) ? raw.toString("utf16le") : raw.toString("utf8");
    const distros = text.split(/\r?\n/).map(line => line.replace(/^\uFEFF/, "").trim()).filter(Boolean);
    if (!distros.includes("OPL-Linux")) {
      cachedWslOplLinux = false;
      return false;
    }
    execFileSync("wsl.exe", ["--distribution", "OPL-Linux", "--user", "opl", "--exec", "test", "-x", "/usr/local/bin/node"], {
      windowsHide: true,
      timeout: 5000,
    });
    cachedWslOplLinux = true;
    return true;
  } catch {
    cachedWslOplLinux = false;
    return false;
  }
}

function toWslPath(windowsPath) {
  if (!win) return windowsPath;
  const normalized = windowsPath.replace(/\\/g, "/");
  const drive = /^([a-zA-Z]):\/(.*)$/.exec(normalized);
  if (drive) return `/mnt/${drive[1].toLowerCase()}/${drive[2]}`;
  return execFileSync("wsl.exe", ["--distribution", "OPL-Linux", "--exec", "/usr/bin/wslpath", "-a", "-u", windowsPath], {
    windowsHide: true,
    timeout: 4000,
    encoding: "utf8",
  }).trim();
}

const wslLinkCliPath = toWslPath(join(root, "modules", "fleet-link", "host", "dist", "cli.js"));
const wslLinkControlPath = toWslPath(join(root, "modules", "fleet-link", "host", "dist", "control.js"));
const wslFleetHostDir = toWslPath(join(root, "modules", "fleet-host"));
const inProcessPulse = win && process.env.OPL_FLEET_BRIDGE_INPROCESS_PULSE === "1";

function resolvePluginSpec(id) {
  const useWslOplLinux = win && detectWslOplLinux();
  if (id === "pulse-fuel") {
    if (inProcessPulse) return null;
    return win
      ? [node, [join(root, "windows", "pulse-worker.mjs"), pulse], "agent"]
      : [pulse, ["--slot-daemon"], "agent"];
  }
  if (id === "fleet-link") {
    if (useWslOplLinux && process.env.OPL_FLEET_BRIDGE_WINDOWS_LINK_NATIVE !== "1") {
      return [
        "wsl.exe",
        [
          "--distribution", "OPL-Linux",
          "--user", "opl",
          "--exec", "/usr/bin/env",
          "HOME=/home/opl",
          "OPL_LINK_HOST_DATA_DIR=/home/opl/.opl-link-host",
          "OPL_STATE_DIR=/home/opl/.local/state/opl",
          "OPL_CODEX_HOME=/home/opl/.codex",
          "OPL_WORKSPACE_ROOT=/home/opl/code",
          "PATH=/home/opl/.opl/one-person-lab/bin:/home/opl/.local/bin:/usr/local/bin:/usr/bin:/bin",
          "/usr/local/bin/node", wslLinkCliPath, "start",
        ],
        "link",
      ];
    }
    return [node, [join(root, "modules", "fleet-link", "host", "dist", "cli.js"), "start"], "link"];
  }
  if (id === "gateway") {
    if (win) return [node, [join(root, "windows", "gateway-worker.mjs")], "gateway"];
    return [node, [join(root, "scripts", "gateway-catalog-sync.mjs"), "--watch"], "gateway"];
  }
  if (id === "fleet-host") {
    if (win) {
      const distroArgs = useWslOplLinux ? ["--distribution", "OPL-Linux", "--user", "opl"] : [];
      const wslNode = useWslOplLinux ? "/usr/local/bin/node" : (process.env.OPL_BRIDGE_WSL_NODE || "node");
      return [
        "wsl.exe",
        [
          ...distroArgs,
          "--exec", "/bin/sh", "-c",
          'cd "$1" && HOME="${HOME:-/home/opl}" OPL_STATE_DIR="${OPL_STATE_DIR:-$HOME/.local/state/opl}" OPL_BRIDGE_STATE_DIR="${OPL_BRIDGE_STATE_DIR:-$HOME/.local/state/opl-fleet/host}" PATH="$HOME/.opl/one-person-lab/bin:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH" exec "$0" src/agent-daemon.ts',
          wslNode, wslFleetHostDir,
        ],
        "host",
      ];
    }
    return [node, [join(root, "modules", "fleet-host", "src", "agent-daemon.ts")], "host"];
  }
  return null;
}

const pluginIds = ["pulse-fuel", "fleet-link", "gateway", "fleet-host"];

function defaultModules() {
  const markers = [
    join(home, ".local", "state", "opl-flow", "fleet"),
    join(home, ".local", "state", "opl-fleet", "host", "daemon.json"),
    join(home, ".config", "opl-flow", "instance.json"),
    join(home, "workspace", "opl-instance-gaofeng", "fleet", "nodes.json"),
  ];
  if (win) markers.push("\\\\wsl.localhost\\OPL-Linux\\home\\opl\\.local\\state\\opl-flow\\fleet");
  if (!win) {
    markers.push(
      "/tmp/opl-gemini-companion/daemon.json",
      join(home, ".gemini"),
      join(home, ".codex"),
      join(home, ".claude"),
      join(home, ".claude.json"),
      join(home, ".cursor"),
    );
  }
  const hostEnabled = process.env.OPL_FLEET_BRIDGE_ENABLE_HOST === "0"
    ? false
    : (process.env.OPL_FLEET_BRIDGE_ENABLE_HOST === "1" || markers.some(path => existsSync(path)));
  return {
    "pulse-fuel": true,
    "fleet-link": true,
    gateway: true,
    "fleet-host": hostEnabled,
  };
}

function readModules(fallback) {
  try {
    const value = JSON.parse(readFileSync(config, "utf8"));
    if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error("expected a JSON object");
    return Object.fromEntries(pluginIds.map(id => [id, typeof value[id] === "boolean" ? value[id] : true]));
  } catch (error) {
    if (error.code !== "ENOENT" && !readModules.reported) console.error(`${config}: ${error.message}`);
    readModules.reported = error.code !== "ENOENT";
    return error.code === "ENOENT" ? defaultModules() : fallback;
  }
}

let enabled = readModules(defaultModules());
const version = JSON.parse(readFileSync(join(root, "product-version.json"), "utf8")).version;
if (process.argv.includes("--version")) {
  console.log(`OPL Fleet Bridge v${version}`);
  process.exit(0);
}
if (process.argv.includes("--status")) {
  console.log(JSON.stringify({ config, state, enabled }, null, 2));
  process.exit(0);
}
if (process.argv.includes("--help")) {
  console.log("opl-fleet-bridge [--status | --version]");
  process.exit(0);
}

const children = new Map();
const startedAt = new Map();
const crashCounts = new Map();
const retry = new Map();
const RESTART_BACKOFF_MS = [2000, 5000, 10000, 20000, 30000];
const STABLE_UPTIME_MS = 60_000;
const shutdownSent = new Set();
let stopping = false;
let stdin = "";
mkdirSync(slots, { recursive: true, mode: 0o700 });

let windowsBridgeSync = null;
if (win) {
  const { createWindowsBridgeSync } = await import(new URL("../windows/link-bridge-sync.mjs", import.meta.url));
  windowsBridgeSync = createWindowsBridgeSync({
    root,
    stateDir: state,
    hasWslOplLinux: detectWslOplLinux,
    linkCliDistPath: wslLinkCliPath,
    linkControlDistPath: wslLinkControlPath,
  });
}

function publishBridge() {
  const target = join(slots, "bridge.json");
  const pending = `${target}.${process.pid}.tmp`;
  writeFileSync(pending, JSON.stringify({
    schema: "opl.fleet.bridge.slot.v1", slotId: "bridge", pid: process.pid,
    priority: 200, canLead: true, appName: "OPL Fleet Bridge",
    updatedAt: new Date().toISOString(), version,
    enabledPlugins: pluginIds.filter(id => enabled[id]),
  }), { mode: 0o600 });
  renameSync(pending, target);
}

function reconcile() {
  if (stopping) return;
  enabled = readModules(enabled);
  for (const id of pluginIds) {
    const spec = resolvePluginSpec(id);
    const current = children.get(id);
    if (!enabled[id] || !spec) {
      crashCounts.delete(id);
      if (id === "fleet-link" && win && detectWslOplLinux() && !shutdownSent.has(id)) {
        shutdownSent.add(id);
        void windowsBridgeSync?.shutdownWslLink?.();
      }
      if (current && !current.killed) current.kill("SIGTERM");
      continue;
    }
    shutdownSent.delete(id);
    const [executable, args, slot] = spec;
    if (current || (retry.get(id) ?? 0) > Date.now()) continue;
    const child = spawn(executable, args, { env: childEnv, cwd: root, stdio: ["ignore", "inherit", "inherit"], windowsHide: true });
    children.set(id, child);
    startedAt.set(id, Date.now());
    child.on("error", error => console.error(`${id}: ${error.message}`));
    child.once("close", (code, signal) => {
      children.delete(id);
      const uptimeMs = Date.now() - (startedAt.get(id) ?? Date.now());
      startedAt.delete(id);
      const path = join(slots, `${slot}.json`);
      if (existsSync(path)) {
        try {
          if (JSON.parse(readFileSync(path, "utf8")).pid === child.pid) rmSync(path, { force: true });
        } catch (error) {
          console.error(`${id}: ${error.message}`);
        }
      }
      if (enabled[id] && !stopping) {
        const nextCrashes = uptimeMs >= STABLE_UPTIME_MS ? 1 : (crashCounts.get(id) ?? 0) + 1;
        crashCounts.set(id, nextCrashes);
        const delayMs = RESTART_BACKOFF_MS[Math.min(nextCrashes - 1, RESTART_BACKOFF_MS.length - 1)];
        console.error(`${id}: exited (${code ?? signal ?? "spawn failure"}), restarting in ${Math.round(delayMs / 1000)}s`);
        retry.set(id, Date.now() + delayMs);
      }
    });
  }
  try { publishBridge(); } catch (error) { console.error(error.message); }
}

const timer = setInterval(reconcile, 1500);
function stop() {
  if (stopping) return;
  stopping = true;
  clearInterval(timer);
  windowsBridgeSync?.stop?.();
  process.stdin.pause();
  const stopTasks = [...children.values()].map(child => new Promise(resolve => child.once("close", resolve)));
  if (win && detectWslOplLinux() && windowsBridgeSync?.shutdownWslLink) {
    stopTasks.push(windowsBridgeSync.shutdownWslLink().catch(() => {}));
  }
  for (const child of children.values()) child.kill("SIGTERM");
  Promise.race([
    Promise.all(stopTasks),
    new Promise(resolve => setTimeout(resolve, 10000).unref()),
  ]).then(() => {
    rmSync(join(slots, "bridge.json"), { force: true });
    rmSync(join(slots, "link.json"), { force: true });
    process.exit(0);
  });
}
process.on("SIGTERM", stop);
process.on("SIGINT", stop);
if (process.argv.includes("--parent-stdin")) {
  process.stdin.setEncoding("utf8");
  process.stdin.on("data", chunk => {
    stdin += chunk;
    if (stdin.includes("\n")) stop();
  });
  process.stdin.on("end", stop);
}
reconcile();
