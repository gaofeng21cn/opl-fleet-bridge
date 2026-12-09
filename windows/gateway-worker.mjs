import { execFile } from "node:child_process";
import { existsSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);
const home = homedir();
const configDir = join(process.env.LOCALAPPDATA || join(home, "AppData", "Local"), "OPLFleetBridge");
const stateDir = process.env.OPL_FLEET_BRIDGE_STATE_DIR || join(configDir, "state");
const slotsDir = join(stateDir, "slots");
const actionsDir = join(stateDir, "actions");
const codexManagerDir = join(process.env.LOCALAPPDATA || join(home, "AppData", "Local"), "CodexModelManager");
const cmmConfigPath = process.env.OPL_BRIDGE_GATEWAY_CONFIG || join(codexManagerDir, "config.json");
const cmmGatewayStatePath = join(codexManagerDir, "gateway-state.json");
const wslDistro = "OPL-Linux";
const wslOplBin = "/home/opl/.opl/one-person-lab/bin/opl";
const pythonCmd = process.env.OPL_BRIDGE_PYTHON || "python";
let refreshing = false;

function readJsonSafe(file) {
  try {
    return JSON.parse(readFileSync(file, "utf8"));
  } catch {
    return null;
  }
}

function writeSlot(payload) {
  mkdirSync(slotsDir, { recursive: true });
  const target = join(slotsDir, "gateway.json");
  const tmp = `${target}.${process.pid}.tmp`;
  writeFileSync(tmp, JSON.stringify({
    schema: "opl.fleet.bridge.slot.v1",
    slotId: "gateway",
    pid: process.pid,
    priority: 40,
    canLead: false,
    appName: "OPL Fleet Bridge",
    updatedAt: new Date().toISOString(),
    gateway: payload,
  }));
  renameSync(tmp, target);
}

async function readWslGatewayStatus() {
  try {
    const { stdout } = await execFileAsync("wsl.exe", [
      "--distribution", wslDistro,
      "--user", "opl",
      "--exec", "/usr/bin/env",
      "HOME=/home/opl",
      "OPL_STATE_DIR=/home/opl/.local/state/opl",
      "PATH=/home/opl/.opl/one-person-lab/bin:/home/opl/.local/bin:/usr/local/bin:/usr/bin:/bin",
      wslOplBin, "connect", "gateway", "status", "--json"
    ], { windowsHide: true, timeout: 12_000, maxBuffer: 2 * 1024 * 1024 });
    const parsed = JSON.parse(String(stdout || "{}").trim());
    const gw = parsed.gateway ?? parsed.account ?? parsed;
    const status = String(gw.status ?? parsed.status ?? "unknown");
    const signedIn = status === "connected" || status === "ready" || status === "signed_in" || Boolean(gw.signed_in ?? gw.signedIn ?? gw.email);
    const email = gw.email ?? gw.account?.email ?? null;
    const displayName = gw.display_name ?? gw.displayName ?? gw.account?.displayName ?? null;
    const rawBalance = gw.balance_usd ?? gw.balanceUsd ?? gw.balance ?? gw.wallet?.balance;
    const balanceText = gw.balance_text ?? gw.balanceText ?? (typeof rawBalance === "number" ? `$${rawBalance.toFixed(2)}` : (typeof rawBalance === "string" ? rawBalance : null));
    const groups = Array.isArray(gw.groups) ? gw.groups.map(item => String(item.name ?? item.id ?? item)) : [];
    const routingTargets = [];
    if (gw.codex_configured || parsed.codex_configured || signedIn) routingTargets.push("Codex");
    if (gw.agy_configured || parsed.agy_configured) routingTargets.push("Antigravity");
    if (gw.claude_configured || parsed.claude_configured) routingTargets.push("Claude Code");
    return {
      source: "wsl",
      status: signedIn ? "ready" : status,
      signedIn,
      email,
      displayName,
      balanceText,
      groups,
      routingTargets,
      lastError: null,
    };
  } catch (error) {
    return { source: "wsl", error: error.code ?? error.message };
  }
}

async function maybeSyncPythonCodexModelManager() {
  if (!existsSync(cmmConfigPath)) return null;
  try {
    await execFileAsync(pythonCmd, ["-m", "codex_model_manager", "--config", cmmConfigPath, "sync"], {
      windowsHide: true,
      timeout: 30_000,
    });
    return null;
  } catch (error) {
    if (error?.code === "ENOENT") return null;
    return error?.code ? `目录同步失败 (${error.code})` : "目录同步失败";
  }
}

async function refreshGatewaySlot() {
  if (refreshing) return;
  refreshing = true;
  try {
    const syncError = await maybeSyncPythonCodexModelManager();
    const wslStatus = await readWslGatewayStatus();
    if (wslStatus && !wslStatus.error) {
      writeSlot({ ...wslStatus, lastError: syncError, lastSyncedAt: new Date().toISOString() });
      return;
    }
    const localState = readJsonSafe(cmmGatewayStatePath);
    if (localState) {
      const signedIn = Boolean(localState.signedIn ?? localState.signed_in ?? localState.email);
      writeSlot({
        source: "local",
        status: signedIn ? "ready" : (localState.status ?? "waiting"),
        signedIn,
        email: localState.email ?? null,
        displayName: localState.displayName ?? localState.display_name ?? null,
        balanceText: localState.balanceText ?? localState.balance_text ?? null,
        groups: Array.isArray(localState.groups) ? localState.groups : [],
        routingTargets: ["Codex", "Antigravity"],
        lastError: syncError,
        lastSyncedAt: new Date().toISOString(),
      });
      return;
    }
    writeSlot({
      source: "none",
      status: existsSync(cmmConfigPath) && !syncError ? "ready" : "waiting",
      signedIn: false,
      email: null,
      displayName: null,
      balanceText: null,
      groups: [],
      routingTargets: [],
      lastError: syncError,
      lastSyncedAt: new Date().toISOString(),
    });
  } finally {
    refreshing = false;
  }
}

function processGatewayActions() {
  if (!existsSync(actionsDir)) return;
  for (const name of readdirSync(actionsDir)) {
    if (!name.startsWith("gateway-") || !name.endsWith(".json")) continue;
    const fullPath = join(actionsDir, name);
    const cmd = readJsonSafe(fullPath);
    rmSync(fullPath, { force: true });
    if (cmd?.action === "sync") {
      void refreshGatewaySlot();
    }
  }
}

mkdirSync(slotsDir, { recursive: true });
mkdirSync(actionsDir, { recursive: true });
await refreshGatewaySlot();
setInterval(() => { processGatewayActions(); }, 500).unref();
setInterval(() => { void refreshGatewaySlot(); }, 15_000);
