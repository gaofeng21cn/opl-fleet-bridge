import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import test from "node:test";
import { installHostProcessGuards, isBenignUndiciIdleError } from "../dist/process-guard.js";

test("isBenignUndiciIdleError matches Node 26 undici HTTP/2 idle timeout errors and causes", () => {
  const err = Object.assign(new Error("socket idle timeout"), {
    name: "InformationalError",
    code: "UND_ERR_INFO",
    stack: [
      "InformationalError: socket idle timeout",
      "    at Timeout.onHttp2SessionIdleTimeout [as _onTimeout] (node:internal/deps/undici/undici:9083:19)",
      "Emitted 'error' event on ClientHttp2Stream instance at:",
    ].join("\n"),
  });
  assert.equal(isBenignUndiciIdleError(err), true);

  const wrapped = new Error("outer wrapper", { cause: err });
  assert.equal(isBenignUndiciIdleError(wrapped), true);

  assert.equal(isBenignUndiciIdleError(new Error("boom")), false);
  assert.equal(isBenignUndiciIdleError(Object.assign(new Error("reset"), { code: "ECONNRESET" })), false);
  assert.equal(isBenignUndiciIdleError(Object.assign(new Error("other info"), { code: "UND_ERR_INFO" })), false);
  assert.equal(isBenignUndiciIdleError(null), false);
  assert.equal(isBenignUndiciIdleError(undefined), false);
});

test("installHostProcessGuards suppresses benign UND_ERR_INFO exceptions/rejections and forwards fatal errors", () => {
  const target = new EventEmitter() as unknown as NodeJS.Process;
  const logs: string[] = [];
  const fatals: unknown[] = [];

  const dispose = installHostProcessGuards({
    target,
    log: message => logs.push(message),
    onFatal: error => fatals.push(error),
    throttleMs: 60_000,
  });

  const benignA = Object.assign(new Error("socket idle timeout"), {
    name: "InformationalError",
    code: "UND_ERR_INFO",
  });
  const benignB = Object.assign(new Error("socket idle timeout"), {
    name: "InformationalError",
    code: "UND_ERR_INFO",
  });

  (target as unknown as EventEmitter).emit("uncaughtException", benignA);
  (target as unknown as EventEmitter).emit("unhandledRejection", benignB, Promise.resolve());
  assert.equal(fatals.length, 0);
  assert.equal(logs.length, 1);
  assert.match(logs[0]!, /UND_ERR_INFO/);

  const fatal = new Error("real fatal failure");
  (target as unknown as EventEmitter).emit("uncaughtException", fatal);
  assert.deepEqual(fatals, [fatal]);
  assert.equal((target as unknown as EventEmitter).listenerCount("uncaughtException"), 0);
  assert.equal((target as unknown as EventEmitter).listenerCount("unhandledRejection"), 0);

  // Calling dispose twice is idempotent.
  dispose();
});

test("installHostProcessGuards forwards non-benign unhandledRejection and dispose removes listeners", () => {
  const target = new EventEmitter() as unknown as NodeJS.Process;
  const logs: string[] = [];
  const fatals: unknown[] = [];

  const dispose = installHostProcessGuards({
    target,
    log: message => logs.push(message),
    onFatal: error => fatals.push(error),
  });

  assert.equal((target as unknown as EventEmitter).listenerCount("uncaughtException"), 1);
  assert.equal((target as unknown as EventEmitter).listenerCount("unhandledRejection"), 1);

  const reason = Object.assign(new Error("bad token"), { code: "AUTH_FATAL" });
  (target as unknown as EventEmitter).emit("unhandledRejection", reason, Promise.resolve());
  assert.deepEqual(fatals, [reason]);
  assert.equal((target as unknown as EventEmitter).listenerCount("uncaughtException"), 0);
  assert.equal((target as unknown as EventEmitter).listenerCount("unhandledRejection"), 0);

  dispose();

  const dispose2 = installHostProcessGuards({ target, onFatal: () => {} });
  assert.equal((target as unknown as EventEmitter).listenerCount("uncaughtException"), 1);
  dispose2();
  assert.equal((target as unknown as EventEmitter).listenerCount("uncaughtException"), 0);
  assert.equal((target as unknown as EventEmitter).listenerCount("unhandledRejection"), 0);
});
