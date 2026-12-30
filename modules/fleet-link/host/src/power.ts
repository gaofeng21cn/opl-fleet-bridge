import { spawn, type ChildProcess } from "node:child_process";

export interface PowerGuardOptions {
  platform?: NodeJS.Platform;
  disabled?: boolean;
  pid?: number;
  releaseGraceMs?: number;
  maxLeaseIdleMs?: number;
  sweepIntervalMs?: number;
  now?: () => number;
  spawnImpl?: typeof spawn;
}

export interface PowerGuard {
  acquire(key: string): void;
  touch(key: string): void;
  release(key: string): void;
  clearPrefix(prefix: string): void;
  activeCount(): number;
  isActive(): boolean;
  stop(): Promise<void>;
}

const DEFAULT_RELEASE_GRACE_MS = 15_000;
const DEFAULT_MAX_LEASE_IDLE_MS = 30 * 60 * 1000;
const DEFAULT_SWEEP_INTERVAL_MS = 60_000;
const CHILD_TERM_TIMEOUT_MS = 500;

export function createPowerGuard(options: PowerGuardOptions = {}): PowerGuard {
  const platform = options.platform ?? process.platform;
  const disabled = options.disabled ?? process.env.OPL_LINK_DISABLE_CAFFEINATE === "1";
  const canSpawn = platform === "darwin" && !disabled;
  const pid = options.pid ?? process.pid;
  const releaseGraceMs = options.releaseGraceMs ?? DEFAULT_RELEASE_GRACE_MS;
  const maxLeaseIdleMs = options.maxLeaseIdleMs ?? DEFAULT_MAX_LEASE_IDLE_MS;
  const sweepIntervalMs = options.sweepIntervalMs ?? DEFAULT_SWEEP_INTERVAL_MS;
  const now = options.now ?? Date.now;
  const spawnImpl = options.spawnImpl ?? spawn;

  const leases = new Map<string, number>();
  let activeChild: ChildProcess | undefined;
  let releaseGraceTimer: NodeJS.Timeout | undefined;
  let sweepTimer: NodeJS.Timeout | undefined;
  let killingPromise: Promise<void> | undefined;
  let stopped = false;

  const clearGraceTimer = () => {
    if (releaseGraceTimer) {
      clearTimeout(releaseGraceTimer);
      releaseGraceTimer = undefined;
    }
  };

  const clearSweepTimer = () => {
    if (sweepTimer) {
      clearInterval(sweepTimer);
      sweepTimer = undefined;
    }
  };

  const killChild = (): Promise<void> => {
    if (killingPromise) return killingPromise;
    const child = activeChild;
    if (!child || child.exitCode !== null || child.signalCode !== null) {
      activeChild = undefined;
      return Promise.resolve();
    }
    const promise = (async () => {
      const exited = new Promise<void>(resolve => {
        let settled = false;
        const done = () => {
          if (settled) return;
          settled = true;
          resolve();
        };
        child.once("close", done);
        child.once("exit", done);
      });
      try {
        child.kill("SIGTERM");
      } catch {
        if (activeChild === child) activeChild = undefined;
        return;
      }
      let timeoutHandle: NodeJS.Timeout | undefined;
      const timedOut = new Promise<void>(resolve => {
        timeoutHandle = setTimeout(resolve, CHILD_TERM_TIMEOUT_MS);
        timeoutHandle.unref?.();
      });
      await Promise.race([exited, timedOut]);
      if (timeoutHandle) clearTimeout(timeoutHandle);
      if (child.exitCode === null && child.signalCode === null) {
        try {
          child.kill("SIGKILL");
        } catch {
          // Child exited concurrently while escalating to SIGKILL.
        }
        let killWaitHandle: NodeJS.Timeout | undefined;
        const killTimedOut = new Promise<void>(resolve => {
          killWaitHandle = setTimeout(resolve, 100);
          killWaitHandle.unref?.();
        });
        await Promise.race([exited, killTimedOut]);
        if (killWaitHandle) clearTimeout(killWaitHandle);
      }
      if (activeChild === child) activeChild = undefined;
    })().finally(() => {
      killingPromise = undefined;
    });
    killingPromise = promise;
    return promise;
  };

  const ensureChild = () => {
    if (stopped || !canSpawn) return;
    if (activeChild && activeChild.exitCode === null && activeChild.signalCode === null) return;
    try {
      const child = spawnImpl("/usr/bin/caffeinate", ["-i", "-w", String(pid)], {
        stdio: "ignore",
        detached: false,
      });
      activeChild = child;
      child.on("error", () => {
        if (activeChild === child) activeChild = undefined;
      });
      child.once("exit", () => {
        if (activeChild === child) activeChild = undefined;
      });
    } catch {
      activeChild = undefined;
    }
  };

  const sweepStaleLeases = () => {
    if (stopped || maxLeaseIdleMs <= 0) return;
    const cutoff = now() - maxLeaseIdleMs;
    for (const [key, lastSeenAt] of leases) {
      if (lastSeenAt <= cutoff) {
        leases.delete(key);
      }
    }
    if (leases.size === 0) {
      clearGraceTimer();
      clearSweepTimer();
      void killChild();
    }
  };

  const ensureSweepTimer = () => {
    if (stopped || maxLeaseIdleMs <= 0 || sweepIntervalMs <= 0 || sweepTimer) return;
    sweepTimer = setInterval(sweepStaleLeases, sweepIntervalMs);
    sweepTimer.unref?.();
  };

  const scheduleStopIfIdle = () => {
    if (leases.size > 0) return;
    if (releaseGraceMs <= 0) {
      clearGraceTimer();
      clearSweepTimer();
      void killChild();
      return;
    }
    if (releaseGraceTimer) return;
    releaseGraceTimer = setTimeout(() => {
      releaseGraceTimer = undefined;
      if (stopped || leases.size > 0) return;
      clearSweepTimer();
      void killChild();
    }, releaseGraceMs);
    releaseGraceTimer.unref?.();
  };

  return {
    acquire(key: string) {
      if (stopped || !key) return;
      clearGraceTimer();
      leases.set(key, now());
      ensureSweepTimer();
      ensureChild();
    },

    touch(key: string) {
      if (stopped || !leases.has(key)) return;
      leases.set(key, now());
    },

    release(key: string) {
      if (!leases.delete(key)) return;
      scheduleStopIfIdle();
    },

    clearPrefix(prefix: string) {
      if (!prefix) return;
      let removed = false;
      for (const key of leases.keys()) {
        if (key.startsWith(prefix)) {
          leases.delete(key);
          removed = true;
        }
      }
      if (removed) scheduleStopIfIdle();
    },

    activeCount() {
      return leases.size;
    },

    isActive() {
      return !stopped && leases.size > 0;
    },

    async stop() {
      stopped = true;
      clearGraceTimer();
      clearSweepTimer();
      leases.clear();
      await killChild();
    },
  };
}
