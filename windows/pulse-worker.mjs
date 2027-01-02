import { execFile } from "node:child_process";
import { existsSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { promisify } from "node:util";

const provider = process.argv[2];
const rustCandidate = provider ? join(dirname(provider), "opl-fuel-core.exe") : "";
const useRust = provider && (provider.endsWith("opl-fuel-core.exe") || provider.endsWith("opl-fuel-core"));
const executable = useRust ? provider : (rustCandidate && existsSync(rustCandidate) ? rustCandidate : provider);
const execArgs = executable === provider && !useRust
  ? ["--ref", "fleet.agent.telemetry.v1#local"]
  : ["scan-sessions"];
const run = promisify(execFile);
const slot = join(process.env.OPL_FLEET_BRIDGE_STATE_DIR, "slots", "agent.json");

async function collect() {
  try {
    const { stdout } = await run(executable, execArgs, { windowsHide: true, timeout: 10000 });
    const envelope = {
      schema: "opl.fleet.bridge.slot.v1", slotId: "agent", pid: process.pid,
      priority: 80, canLead: false, appName: "OPL Fleet Bridge",
      updatedAt: new Date().toISOString(), agent: JSON.parse(stdout),
    };
    const pending = `${slot}.${process.pid}.tmp`;
    writeFileSync(pending, JSON.stringify(envelope), { mode: 0o600 });
    renameSync(pending, slot);
  } catch (error) {
    console.error(`pulse-fuel: ${error.code ?? error.name}`);
  }
  setTimeout(collect, 3000);
}

await collect();
