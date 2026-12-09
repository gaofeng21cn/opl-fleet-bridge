import assert from "node:assert/strict";
import { Readable } from "node:stream";
import test from "node:test";
import { ActivityWatchdog, lines } from "../dist/adapters/process.js";

test("lines reports output overflow instead of dropping a record", async () => {
  const stream = Readable.from(["12345"]);
  await assert.rejects((async () => { for await (const _line of lines(stream, 4)) {} })(), { code: "link_agent_output_overflow" });
});

test("ActivityWatchdog reports first activity, idle, and tool windows", async t => {
  const reasons: string[] = [];
  let notify = () => {};
  const watchdog = new ActivityWatchdog({ rootPid: process.pid, firstActivityMs: 12, idleMs: 12, toolMs: 12, checkIntervalMs: 3,
    onStall: snapshot => {
      reasons.push(snapshot.reason);
      notify();
    } });
  t.after(() => watchdog.stop());
  const waitForReason = async (target: string, timeoutMs = 2000) => {
    const deadline = Date.now() + timeoutMs;
    while (!reasons.includes(target)) {
      const remaining = deadline - Date.now();
      if (remaining <= 0) {
        assert.fail(`Timed out waiting for watchdog reason "${target}", saw: ${JSON.stringify(reasons)}`);
      }
      await new Promise<void>(resolve => {
        const timer = setTimeout(resolve, Math.min(20, remaining));
        notify = () => {
          clearTimeout(timer);
          resolve();
        };
      });
    }
  };
  await waitForReason("first_activity");
  watchdog.markActivity();
  await waitForReason("idle");
  watchdog.toolStarted("tool-1");
  await waitForReason("tool");
  watchdog.toolEnded("tool-1");
  assert.ok(reasons.includes("first_activity"));
  assert.ok(reasons.includes("idle"));
  assert.ok(reasons.includes("tool"));
});

