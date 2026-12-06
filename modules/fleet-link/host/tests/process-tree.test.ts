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
  const watchdog = new ActivityWatchdog({ rootPid: process.pid, firstActivityMs: 12, idleMs: 12, toolMs: 12, checkIntervalMs: 3,
    onStall: snapshot => { reasons.push(snapshot.reason); } });
  t.after(() => watchdog.stop());
  await new Promise(resolve => setTimeout(resolve, 120));
  watchdog.markActivity();
  await new Promise(resolve => setTimeout(resolve, 120));
  watchdog.toolStarted("tool-1");
  await new Promise(resolve => setTimeout(resolve, 120));
  watchdog.toolEnded("tool-1");
  assert.ok(reasons.includes("first_activity"));
  assert.ok(reasons.includes("idle"));
  assert.ok(reasons.includes("tool"));
});

