import { execFile } from "node:child_process";
import { existsSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);

export function createWindowsBridgeSync({
  root,
  stateDir,
  wslDistro = "OPL-Linux",
  hasWslOplLinux,
  linkCliDistPath,
  linkControlDistPath,
  log = message => console.error(`[bridge-sync] ${message}`),
}) {
  const slotsDir = join(stateDir, "slots");
  const actionsDir = join(stateDir, "actions");
  mkdirSync(slotsDir, { recursive: true });
  mkdirSync(actionsDir, { recursive: true });

  let pollingLink = false;
  let pollingHost = false;
  let handlingActions = false;

  const writeAtomicJson = (file, value) => {
    const tmp = `${file}.${process.pid}.${Date.now()}.tmp`;
    writeFileSync(tmp, JSON.stringify(value));
    renameSync(tmp, file);
  };

  async function invokeWslLinkControl(request) {
    const script = `
import { invokeControl } from '${linkControlDistPath.replace(/'/g, "\\'")}';
const req = JSON.parse(process.argv[1]);
const res = await invokeControl(process.env.OPL_LINK_HOST_DATA_DIR || '/home/opl/.opl-link-host', req, 15000);
process.stdout.write(JSON.stringify(res));
`.trim();
    const { stdout } = await execFileAsync("wsl.exe", [
      "--distribution", wslDistro,
      "--user", "opl",
      "--exec", "/usr/bin/env",
      "HOME=/home/opl",
      "OPL_LINK_HOST_DATA_DIR=/home/opl/.opl-link-host",
      "OPL_STATE_DIR=/home/opl/.local/state/opl",
      "PATH=/home/opl/.opl/one-person-lab/bin:/home/opl/.local/bin:/usr/local/bin:/usr/bin:/bin",
      "/usr/local/bin/node", "--input-type=module", "-e", script, JSON.stringify(request),
    ], { windowsHide: true, timeout: 20_000, maxBuffer: 2 * 1024 * 1024 });
    return JSON.parse(String(stdout || "null").trim());
  }

  async function invokeLocalLinkControl(request) {
    const { invokeControl } = await import(pathToFileURL(resolve(root, "modules/fleet-link/host/dist/control.js")).href);
    const dataDir = process.env.OPL_LINK_HOST_DATA_DIR || join(homedir(), ".opl-link-host");
    return invokeControl(dataDir, request, 15_000);
  }

  async function invokeLink(request) {
    return hasWslOplLinux() ? invokeWslLinkControl(request) : invokeLocalLinkControl(request);
  }

  async function syncLinkSlot() {
    if (pollingLink) return;
    pollingLink = true;
    try {
      const status = await invokeLink({ command: "status" });
      if (!status || status.running !== true) return;
      const devices = Array.isArray(status.devices)
        ? status.devices
        : ((await invokeLink({ command: "devices" }).catch(() => null))?.devices ?? []);
      writeAtomicJson(join(slotsDir, "link.json"), {
        schema: "opl.fleet.bridge.slot.v1",
        slotId: "link",
        pid: process.pid,
        priority: 90,
        canLead: false,
        appName: "OPL Fleet Bridge",
        updatedAt: new Date().toISOString(),
        link: {
          running: true,
          ready: status.ready !== false,
          hostName: status.hostName ?? null,
          remoteEnabled: Boolean(status.remoteEnabled),
          relay: status.relay ?? status.internet ?? null,
          account: status.account ?? null,
          pairedDevices: typeof status.pairedDevices === "number" ? status.pairedDevices : devices.length,
          devices,
          harnesses: Array.isArray(status.harnesses) ? status.harnesses : [],
          desktop: status.desktop ?? null,
          cliAvailable: true,
          linkCliPath: linkCliDistPath,
        },
      });
    } catch (error) {
      if (!String(error?.code ?? error?.message ?? "").includes("ENOENT")
        && !String(error?.message ?? "").includes("offline")) {
        // Ignore transient startup offline errors cleanly.
      }
    } finally {
      pollingLink = false;
    }
  }

  async function processLinkActions() {
    if (handlingActions || !existsSync(actionsDir)) return;
    handlingActions = true;
    try {
      const entries = readdirSync(actionsDir).filter(name => name.startsWith("link-") && name.endsWith(".json")).sort();
      for (const name of entries) {
        const fullPath = join(actionsDir, name);
        let cmd;
        try {
          cmd = JSON.parse(readFileSync(fullPath, "utf8"));
        } catch {
          rmSync(fullPath, { force: true });
          continue;
        }
        rmSync(fullPath, { force: true });
        if (!cmd || typeof cmd !== "object") continue;
        try {
          const action = String(cmd.action ?? "");
          const args = cmd.arguments && typeof cmd.arguments === "object" ? cmd.arguments : {};
          if (action === "pair") {
            const pair = await invokeLink({ command: "pair" });
            writeAtomicJson(join(slotsDir, "link-pairing.json"), {
              schema: "opl.fleet.link.pairing.v1",
              updatedAt: new Date().toISOString(),
              ...pair,
            });
          } else if (action === "enable_remote" || action === "enableRemote") {
            await invokeLink({ command: "enableRemote" });
          } else if (action === "disable_remote" || action === "disableRemote") {
            await invokeLink({ command: "disableRemote" });
          } else if (action === "reconnect_remote" || action === "reconnectRemote") {
            await invokeLink({ command: "reconnectRemote" });
          } else if (action === "revoke" && typeof args.id === "string") {
            await invokeLink({ command: "revoke", id: args.id });
          } else if (action === "set_harnesses" && Array.isArray(args.harnesses)) {
            await invokeLink({ command: "setHarnesses", harnesses: args.harnesses });
          } else if (action === "authorize_account" && typeof args.mode === "string") {
            await invokeLink({ command: "authorizeAccount", mode: args.mode });
          } else if (action === "enable_crossdesk" || action === "crossdeskStart") {
            await invokeLink({ command: "crossdeskStart", asyncInstall: true });
          } else if (action === "disable_crossdesk" || action === "crossdeskStop") {
            await invokeLink({ command: "crossdeskStop" });
          }
          await syncLinkSlot();
        } catch (error) {
          log(`action ${cmd?.action ?? "unknown"} failed: ${error?.message ?? error}`);
          writeAtomicJson(join(slotsDir, "link-action-error.json"), {
            updatedAt: new Date().toISOString(),
            action: cmd?.action ?? null,
            code: error?.code ?? "link_action_failed",
            message: String(error?.message ?? error),
          });
        }
      }
    } finally {
      handlingActions = false;
    }
  }

  async function syncHostSlot() {
    if (pollingHost || !hasWslOplLinux()) return;
    pollingHost = true;
    try {
      const dtoUncPath = "\\\\wsl.localhost\\OPL-Linux\\home\\opl\\.local\\state\\opl-fleet\\host\\fleet-bridge-host.json";
      if (!existsSync(dtoUncPath)) return;
      const dto = JSON.parse(readFileSync(dtoUncPath, "utf8"));
      writeAtomicJson(join(slotsDir, "host.json"), {
        schema: "opl.fleet.bridge.slot.v1",
        slotId: "host",
        pid: process.pid,
        priority: 70,
        canLead: false,
        appName: "OPL Fleet Bridge",
        updatedAt: new Date().toISOString(),
        host: dto,
      });
    } catch {
      // Optional telemetry mirror; fail-open if WSL host daemon is disabled or stopped.
    } finally {
      pollingHost = false;
    }
  }

  const actionTimer = setInterval(() => { void processLinkActions(); }, 350);
  const linkPollTimer = setInterval(() => { void syncLinkSlot(); }, 2500);
  const hostPollTimer = setInterval(() => { void syncHostSlot(); }, 5000);
  actionTimer.unref();
  linkPollTimer.unref();
  hostPollTimer.unref();

  async function shutdownWslLink() {
    if (!hasWslOplLinux()) return false;
    try {
      await invokeWslLinkControl({ command: "shutdown" });
      rmSync(join(slotsDir, "link.json"), { force: true });
      return true;
    } catch {
      rmSync(join(slotsDir, "link.json"), { force: true });
      return false;
    }
  }

  return {
    syncLinkSlot,
    syncHostSlot,
    shutdownWslLink,
    stop() {
      clearInterval(actionTimer);
      clearInterval(linkPollTimer);
      clearInterval(hostPollTimer);
    },
  };
}
