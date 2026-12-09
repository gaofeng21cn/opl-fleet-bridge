import { spawn } from "node:child_process";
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
const env = {
  ...process.env,
  OPL_FLEET_BRIDGE_EMBEDDED: "1",
  OPL_FLEET_BRIDGE_STATE_DIR: state,
  OPL_BRIDGE_STATE_DIR: process.env.OPL_BRIDGE_STATE_DIR || join(state, "host"),
  OPL_DAEMON_ALLOWED_ROOTS: process.env.OPL_DAEMON_ALLOWED_ROOTS || home,
  PYTHONPATH: [join(root, "windows", "gateway", "src"), process.env.PYTHONPATH].filter(Boolean).join(delimiter),
};
const python = process.env.OPL_BRIDGE_PYTHON || (win ? "python" : "python3");
const node = process.execPath;
const pulse = process.env.OPL_BRIDGE_PULSE_BINARY || (win
  ? join(root, "windows", "runtime", "OPLFleetAgentProvider.exe")
  : join(root, ".build", "linux", "opl-pulse-fuel"));
const plugins = {
  "pulse-fuel": win ? [node, [join(root, "windows", "pulse-worker.mjs"), pulse], "agent"] : [pulse, [], "agent"],
  "fleet-link": [node, [join(root, "modules", "fleet-link", "host", "dist", "cli.js"), "start"], "link"],
  gateway: [python, [join(root, "scripts", "gateway-worker.py")], "gateway"],
  "fleet-host": win
    ? ["wsl.exe", ["--exec", "/bin/sh", "-c",
        'cd "$(wslpath -u "$1")" && exec "$0" src/agent-daemon.ts',
        process.env.OPL_BRIDGE_WSL_NODE || "node", join(root, "modules", "fleet-host")], "host"]
    : [node, [join(root, "modules", "fleet-host", "src", "agent-daemon.ts")], "host"],
};

function defaultModules() {
  const markers = [
    join(home, ".local", "state", "opl-flow", "fleet"),
    join(home, ".local", "state", "opl-fleet", "host", "daemon.json"),
    join(home, ".config", "opl-flow", "instance.json"),
    join(home, "workspace", "opl-instance-gaofeng", "fleet", "nodes.json"),
  ];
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
    return Object.fromEntries(Object.keys(plugins).map(id => [id, typeof value[id] === "boolean" ? value[id] : true]));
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
const retry = new Map();
let stopping = false;
let stdin = "";
mkdirSync(slots, { recursive: true, mode: 0o700 });

function publishBridge() {
  const target = join(slots, "bridge.json");
  const pending = `${target}.${process.pid}.tmp`;
  writeFileSync(pending, JSON.stringify({
    schema: "opl.fleet.bridge.slot.v1", slotId: "bridge", pid: process.pid,
    priority: 200, canLead: true, appName: "OPL Fleet Bridge",
    updatedAt: new Date().toISOString(), version,
    enabledPlugins: Object.keys(plugins).filter(id => enabled[id]),
  }), { mode: 0o600 });
  renameSync(pending, target);
}

function reconcile() {
  if (stopping) return;
  enabled = readModules(enabled);
  for (const [id, [executable, args, slot]] of Object.entries(plugins)) {
    const current = children.get(id);
    if (!enabled[id]) {
      if (current && !current.killed) current.kill("SIGTERM");
      continue;
    }
    if (current || (retry.get(id) ?? 0) > Date.now()) continue;
    const child = spawn(executable, args, { env, cwd: root, stdio: ["ignore", "inherit", "inherit"], windowsHide: true });
    children.set(id, child);
    child.on("error", error => console.error(`${id}: ${error.message}`));
    child.once("close", (code, signal) => {
      children.delete(id);
      const path = join(slots, `${slot}.json`);
      if (existsSync(path)) {
        try {
          if (JSON.parse(readFileSync(path, "utf8")).pid === child.pid) rmSync(path, { force: true });
        } catch (error) {
          console.error(`${id}: ${error.message}`);
        }
      }
      if (enabled[id] && !stopping) {
        console.error(`${id}: exited (${code ?? signal ?? "spawn failure"})`);
        retry.set(id, Date.now() + 3000);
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
  process.stdin.pause();
  for (const child of children.values()) child.kill("SIGTERM");
  Promise.race([
    Promise.all([...children.values()].map(child => new Promise(resolve => child.once("close", resolve)))),
    new Promise(resolve => setTimeout(resolve, 10000).unref()),
  ]).then(() => {
    rmSync(join(slots, "bridge.json"), { force: true });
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
