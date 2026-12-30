import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { setTimeout as delay } from "node:timers/promises";
import test from "node:test";
import type { ChildProcess, spawn } from "node:child_process";
import { createPowerGuard } from "../dist/power.js";

interface FakeSpawnRecord {
  command: string;
  args: string[];
  signals: (NodeJS.Signals | number | undefined)[];
  child: ChildProcess;
  emitExit: (code?: number | null, signal?: NodeJS.Signals | null) => void;
}

function makeFakeSpawner(options: { ignoreSigterm?: boolean; autoExitOnSigterm?: boolean } = {}) {
  const spawns: FakeSpawnRecord[] = [];
  const ignoreSigterm = options.ignoreSigterm ?? false;
  const autoExitOnSigterm = options.autoExitOnSigterm ?? !ignoreSigterm;

  const spawnImpl = ((command: string, args: readonly string[] = []) => {
    const emitter = new EventEmitter() as EventEmitter & {
      exitCode: number | null;
      signalCode: NodeJS.Signals | null;
      kill: (signal?: NodeJS.Signals | number) => boolean;
    };
    emitter.exitCode = null;
    emitter.signalCode = null;
    const record: FakeSpawnRecord = {
      command,
      args: [...args],
      signals: [],
      child: emitter as unknown as ChildProcess,
      emitExit(code = 0, signal = null) {
        if (emitter.exitCode !== null || emitter.signalCode !== null) return;
        emitter.exitCode = code;
        emitter.signalCode = signal;
        emitter.emit("exit", code, signal);
        emitter.emit("close", code, signal);
      },
    };
    emitter.kill = (signal?: NodeJS.Signals | number) => {
      record.signals.push(signal);
      if (signal === "SIGTERM" && autoExitOnSigterm) {
        queueMicrotask(() => record.emitExit(null, "SIGTERM"));
      } else if (signal === "SIGKILL") {
        queueMicrotask(() => record.emitExit(null, "SIGKILL"));
      }
      return true;
    };
    spawns.push(record);
    return emitter as unknown as ChildProcess;
  }) as unknown as typeof spawn;

  return { spawns, spawnImpl };
}

test("starts idle without spawning caffeinate and stays inactive on non-darwin or disabled", async () => {
  const darwin = makeFakeSpawner();
  const guard = createPowerGuard({ platform: "darwin", spawnImpl: darwin.spawnImpl, releaseGraceMs: 0 });
  assert.equal(guard.isActive(), false);
  assert.equal(guard.activeCount(), 0);
  assert.equal(darwin.spawns.length, 0);
  await guard.stop();

  const linux = makeFakeSpawner();
  const linuxGuard = createPowerGuard({ platform: "linux", spawnImpl: linux.spawnImpl, releaseGraceMs: 0 });
  linuxGuard.acquire("turn:codex:t1:1");
  assert.equal(linuxGuard.activeCount(), 1);
  assert.equal(linuxGuard.isActive(), true);
  assert.equal(linux.spawns.length, 0);
  await linuxGuard.stop();

  const disabled = makeFakeSpawner();
  const disabledGuard = createPowerGuard({
    platform: "darwin",
    disabled: true,
    spawnImpl: disabled.spawnImpl,
    releaseGraceMs: 0,
  });
  disabledGuard.acquire("turn:codex:t1:1");
  assert.equal(disabledGuard.activeCount(), 1);
  assert.equal(disabled.spawns.length, 0);
  await disabledGuard.stop();
});

test("acquire spawns caffeinate -i -w <pid> once and handles overlapping leases + SIGTERM grace stop", async () => {
  const fake = makeFakeSpawner();
  const guard = createPowerGuard({
    platform: "darwin",
    pid: 4242,
    releaseGraceMs: 40,
    sweepIntervalMs: 0,
    spawnImpl: fake.spawnImpl,
  });

  guard.acquire("turn:codex:t1:1");
  guard.acquire("turn:codex:t1:1"); // idempotent duplicate
  guard.acquire("turn:claude:t2:1");
  assert.equal(fake.spawns.length, 1);
  assert.equal(fake.spawns[0].command, "/usr/bin/caffeinate");
  assert.deepEqual(fake.spawns[0].args, ["-i", "-w", "4242"]);
  assert.equal(guard.activeCount(), 2);
  assert.equal(guard.isActive(), true);

  guard.release("turn:codex:t1:1");
  await delay(60);
  assert.equal(fake.spawns[0].signals.length, 0);
  assert.equal(guard.activeCount(), 1);

  guard.release("turn:claude:t2:1");
  assert.equal(guard.activeCount(), 0);
  assert.equal(guard.isActive(), false);
  // Still inside grace window.
  assert.equal(fake.spawns[0].signals.length, 0);

  await delay(65);
  assert.deepEqual(fake.spawns[0].signals, ["SIGTERM"]);
  await guard.stop();
});

test("escalates SIGTERM to SIGKILL if caffeinate ignores SIGTERM", async () => {
  const fake = makeFakeSpawner({ ignoreSigterm: true });
  const guard = createPowerGuard({
    platform: "darwin",
    pid: 9001,
    releaseGraceMs: 0,
    sweepIntervalMs: 0,
    spawnImpl: fake.spawnImpl,
  });

  guard.acquire("turn:codex:t1:1");
  await guard.stop();
  assert.deepEqual(fake.spawns[0].signals, ["SIGTERM", "SIGKILL"]);
});

test("re-acquiring during release grace cancels shutdown without respawning caffeinate", async () => {
  const fake = makeFakeSpawner();
  const guard = createPowerGuard({
    platform: "darwin",
    pid: 1234,
    releaseGraceMs: 60,
    sweepIntervalMs: 0,
    spawnImpl: fake.spawnImpl,
  });

  guard.acquire("turn:codex:t1:1");
  guard.release("turn:codex:t1:1");
  await delay(20);
  guard.acquire("turn:codex:t1:2");
  await delay(70);
  assert.equal(fake.spawns.length, 1);
  assert.equal(fake.spawns[0].signals.length, 0);
  assert.equal(guard.activeCount(), 1);

  await guard.stop();
  assert.deepEqual(fake.spawns[0].signals, ["SIGTERM"]);
});

test("touch extends active lease, unknown touch is ignored, and stale leaked leases auto-evict", async () => {
  let clock = 1_000;
  const fake = makeFakeSpawner();
  const guard = createPowerGuard({
    platform: "darwin",
    pid: 777,
    releaseGraceMs: 0,
    maxLeaseIdleMs: 100,
    sweepIntervalMs: 25,
    now: () => clock,
    spawnImpl: fake.spawnImpl,
  });

  guard.touch("turn:codex:unknown:1");
  assert.equal(guard.activeCount(), 0);
  assert.equal(fake.spawns.length, 0);

  guard.acquire("turn:codex:t1:1");
  clock = 1_060;
  guard.touch("turn:codex:t1:1");
  clock = 1_120; // only 60ms since last touch, still alive
  await delay(40);
  assert.equal(guard.activeCount(), 1);
  assert.equal(fake.spawns[0].signals.length, 0);

  clock = 1_200; // 140ms since last touch >= 100ms stale cutoff
  await delay(45);
  assert.equal(guard.activeCount(), 0);
  assert.equal(guard.isActive(), false);
  assert.deepEqual(fake.spawns[0].signals, ["SIGTERM"]);

  await guard.stop();
});

test("clearPrefix only clears matching harness leases and stop seals late acquires", async () => {
  const fake = makeFakeSpawner();
  const guard = createPowerGuard({
    platform: "darwin",
    pid: 555,
    releaseGraceMs: 0,
    sweepIntervalMs: 0,
    spawnImpl: fake.spawnImpl,
  });

  guard.acquire("turn:codex:t1:1");
  guard.acquire("turn:codex:t2:1");
  guard.acquire("turn:claude:t3:1");
  guard.clearPrefix("turn:codex:");
  assert.equal(guard.activeCount(), 1);
  assert.equal(fake.spawns[0].signals.length, 0);

  await guard.stop();
  assert.equal(guard.activeCount(), 0);
  assert.equal(guard.isActive(), false);
  assert.deepEqual(fake.spawns[0].signals, ["SIGTERM"]);

  // Terminal seal: late acquire after stop must not spawn.
  guard.acquire("turn:codex:late:1");
  assert.equal(guard.activeCount(), 0);
  assert.equal(guard.isActive(), false);
  assert.equal(fake.spawns.length, 1);
});
