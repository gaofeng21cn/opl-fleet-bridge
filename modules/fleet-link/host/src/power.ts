import { spawn, type ChildProcess } from "node:child_process";

export interface PowerGuard { stop(): Promise<void> }

export function startPowerGuard(): PowerGuard {
  if (process.platform !== "darwin" || process.env.OPL_LINK_DISABLE_CAFFEINATE === "1") return { stop: async () => {} };
  let child: ChildProcess | undefined;
  try {
    child = spawn("/usr/bin/caffeinate", ["-i", "-w", String(process.pid)], { stdio: "ignore", detached: false });
  } catch { return { stop: async () => {} }; }
  child.on("error", () => {});
  return { stop: async () => {
    if (!child || child.exitCode !== null || child.signalCode !== null) return;
    const closed = new Promise<void>(resolve => child!.once("close", () => resolve()));
    try { child.kill("SIGTERM"); } catch { return; }
    await Promise.race([closed, new Promise<void>(resolve => setTimeout(resolve, 500))]);
    if (child.exitCode === null && child.signalCode === null) {
      try { child.kill("SIGKILL"); } catch { /* The guard exited while stopping. */ }
    }
  } };
}

