import assert from "node:assert/strict";
import test from "node:test";
import { collectThreadArtifactsSummary, computeThreadRevision, projectThreadForLink, readSingleThreadItem, slimTimelineItem } from "../dist/projection.js";
import { thread } from "./helpers.ts";

test("wire v2 hashes canonical fields and pages by stable turn identity", () => {
  const value = { ...thread("fixture"), turns: Array.from({ length: 21 }, (_, index) => ({
    id: "turn-" + index, status: "completed", items: [{ id: "msg", type: "agentMessage", text: "answer " + index }]
  })) };
  const revision = computeThreadRevision(value);
  assert.match(revision, /^[0-9a-f]{24}$/);
  const reordered = structuredClone(value);
  reordered.turns[0].items[0] = { text: "answer 0", type: "agentMessage", id: "msg" };
  assert.equal(computeThreadRevision(reordered), revision);
  reordered.turns[0].items[0].text = "different answer";
  assert.notEqual(computeThreadRevision(reordered), revision);
  assert.deepEqual(projectThreadForLink(value, { ifRevision: revision }), { id: "fixture", threadId: "fixture", revision, unchanged: true, totalTurns: 21 });
  assert.deepEqual(projectThreadForLink(value, { tailTurns: 3, slim: true }).turns, value.turns.slice(-3));
  assert.deepEqual(projectThreadForLink(value, { beforeTurnId: "turn-18", tailTurns: 3, ifRevision: revision }).turns, value.turns.slice(15, 18));
  assert.deepEqual(projectThreadForLink(value, { afterTurnId: "turn-18" }).turns, value.turns.slice(18));
  assert.equal(projectThreadForLink(value, { afterTurnId: "unknown" }).oldestTurnId, "turn-6");
  assert.throws(() => projectThreadForLink(value, { beforeTurnId: "missing" }), { code: "link_turn_not_found" });
  assert.throws(() => projectThreadForLink(value, { beforeTurnId: "a", afterTurnId: "b" }), { code: "invalid_link_request" });
});

test("short commands, full messages and approval diffs survive mobile slimming", () => {
  const message = { id: "a", type: "agentMessage", text: "答".repeat(100_000) };
  const user = { id: "u", type: "userMessage", content: [{ type: "text", text: "u".repeat(80_000) }] };
  assert.deepEqual(slimTimelineItem(message), message);
  assert.deepEqual(slimTimelineItem(user), user);
  assert.equal(slimTimelineItem({ ...message, text: "a".repeat(524289) }).text.length, 524288);
  const command = "c".repeat(400);
  const exec = { id: "cmd", type: "commandExecution", command, commandActions: [{ type: "unknown" }], aggregatedOutput: "Ɫ".repeat(10_000) };
  const brief = slimTimelineItem(exec);
  assert.equal(brief.command, command);
  assert.equal(brief.truncated, true);
  assert.equal(brief.fullBytes, Buffer.byteLength(exec.aggregatedOutput));
  assert.ok(!Object.hasOwn(brief, "commandActions"));
  assert.ok(!Object.hasOwn(slimTimelineItem({ ...exec, command: "x".repeat(401), aggregatedOutput: "ok" }), "commandActions"));
  const long = slimTimelineItem({ ...exec, command: "x".repeat(4000) });
  assert.ok(long.command.length + long.aggregatedOutput.length < 1700);
  const diff = "界".repeat(21845) + "\n";
  assert.equal(Buffer.byteLength(diff), 65536);
  const change = { id: "edit", type: "fileChange", changes: [{ path: "src/file.ts", diff }] };
  assert.deepEqual(slimTimelineItem(change, { turnStatus: "inProgress" }), change);
  assert.deepEqual(slimTimelineItem({ ...change, status: "pending" }).changes, change.changes);
  assert.equal(slimTimelineItem(change, { turnStatus: "completed" }).truncated, true);
  const mixed = slimTimelineItem({ ...change, changes: [...change.changes, { path: "extra", diff: diff + "界" }] }, { turnStatus: "inProgress" });
  assert.equal(mixed.changes[0].diff, diff);
  assert.ok(mixed.changes[1].diff.length < diff.length);
});

test("artifact paths and exact item drill-down use the full conversation", () => {
  const item = { id: "diff", type: "fileChange", changes: [
    { path: "/work/src/main.ts", diff: "x".repeat(10_000) }, { path: "../outside", diff: "" }
  ] };
  const answer = { id: "answer", type: "agentMessage", text: "[changed](src/main.ts) [output](<out/report final.pdf>#page) [notes](notes.md#top) [remote](https://example.org) [outside](/private/file)" };
  const value = { ...thread("fixture"), turns: [{ id: "a", status: "completed", items: [item, answer] }] };
  assert.deepEqual(collectThreadArtifactsSummary(value), [{ relativePath: "src/main.ts", kind: "changed" }, { relativePath: "notes.md", kind: "referenced" }]);
  assert.deepEqual(readSingleThreadItem(value, { turnId: "a", itemId: "diff" }).item, item);
  assert.throws(() => readSingleThreadItem(value, { turnId: "a", itemId: "missing" }), { code: "link_item_not_found", httpStatus: 404 });
  const huge = { id: "huge", type: "agentMessage", text: "\0".repeat(10 * 1024 * 1024) };
  const result = readSingleThreadItem({ ...value, turns: [{ ...value.turns[0], items: [huge] }] }, { turnId: "a", itemId: huge.id });
  assert.equal(result.truncated, true);
  assert.ok(result.fullBytes > 8 * 1024 * 1024);
  assert.ok(Buffer.byteLength(JSON.stringify(result.item)) <= 8 * 1024 * 1024);
});

