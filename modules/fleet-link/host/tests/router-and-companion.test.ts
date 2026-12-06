import assert from "node:assert/strict";
import test from "node:test";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { EventEmitter } from "node:events";
import { mkdir, readFile, stat, symlink, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { gunzipSync } from "node:zlib";
import { createLinkCompanion, type LinkInternet } from "../dist/companion.js";
import { LinkLoopback, LINK_VIRTUAL_PORT } from "../dist/loopback.js";
import { MultiHarnessRouter } from "../dist/router.js";
import { LinkError } from "../dist/types.js";
import { temporary, thread } from "./helpers.ts";

const peer = { connectionId: "conn", peerDeviceId: "phone", peerIdentityKey: "phone-key" };
const internet: LinkInternet = {
  identityDescriptor: () => ({ deviceId: "host" }),
  status: () => ({ status: "ready" }), isRemoteAccessEnabled: () => true,
  createInvitation: async () => ({ serverUrl: "https://relay.example", accountScope: "test-scope", hostDeviceId: "host",
    hostIdentityKey: randomBytes(32).toString("base64url"), enrollmentToken: "test-invitation", expiresAt: Date.now() + 120_000 }),
  verifyAccountGrant: async context => { assert.deepEqual(context, peer); },
  revoke: async () => {}
};

class Harness extends EventEmitter {
  reads: string[] = [];
  mutations = 0;
  starts = 0;
  stops = 0;
  lastInput?: Record<string, unknown>;
  readonly id: string;
  readonly items: ReturnType<typeof thread>[];
  readonly readonly: boolean;
  readonly degraded: boolean;
  constructor(id: string, items: ReturnType<typeof thread>[], readonlyMode = false, degraded = false) {
    super();
    this.id = id;
    this.items = items;
    this.readonly = readonlyMode;
    this.degraded = degraded;
  }
  descriptor = () => ({ id: this.id, kind: this.id.startsWith("antigravity") ? "antigravity" : this.id,
    name: this.id, mode: this.readonly ? "readonly" : "readwrite", online: true, capabilities: [] });
  async start() { this.starts++; }
  async stop() { this.stops++; }
  async listThreads() {
    if (this.degraded) throw Error("fixture offline");
    return { data: this.items };
  }
  async readThread(id: string) {
    this.reads.push(id);
    const row = this.items.find(item => item.id === id);
    if (!row) throw new LinkError("link_thread_not_found", "missing", 404);
    return row;
  }
  async renameThread(id: string, name: string) { this.mutations++; return { threadId: id, name }; }
  async startTurn(input: Record<string, unknown>) { this.lastInput = input; this.mutations++; return { threadId: "new", turnId: "turn", accepted: true }; }
  async handoffFromReadOnly(input: Record<string, unknown>) { this.lastInput = input; return { threadId: "handed-off", turnId: "agy-turn" }; }
}

test("Harness selection controls adapter lifecycle, cached reads, requests, and events", async t => {
  const cwd = await temporary(t);
  const codex = new Harness("codex", [thread("codex-1", cwd, 1)]);
  const dsh = new Harness("dsh", [thread("dsh-1", cwd, 2)]);
  const router = new MultiHarnessRouter([codex, dsh], cwd, ["codex"]);
  await router.start();
  assert.equal(codex.starts, 1);
  assert.equal(dsh.starts, 0);
  assert.equal((await router.readThread("codex-1")).harnessId, "codex");
  codex.emit("event", { method: "codex/server-request", params: { id: "approval", threadId: "codex-1" } });
  const events: unknown[] = [];
  router.on("event", event => events.push(event));
  await assert.rejects(router.setEnabledHarnesses(["unknown"]), { code: "invalid_link_harness" });
  await router.setEnabledHarnesses(["dsh"]);
  assert.equal(codex.stops, 1);
  assert.equal(dsh.starts, 1);
  assert.deepEqual(router.harnesses()[0], { ...codex.descriptor(), enabled: false, online: false, statusDetail: "Disabled in host settings" });
  codex.emit("event", { method: "turn/completed", params: { threadId: "codex-1" } });
  assert.deepEqual(events, [{ method: "harnesses/changed", params: { harnesses: router.harnesses() } }]);
  assert.deepEqual((await router.listThreads()).data.map(item => item.id), ["dsh-1"]);
  await assert.rejects(router.readThread("codex-1"), { code: "link_thread_not_found" });
  const disabled = { code: "link_harness_disabled", httpStatus: 403 };
  await assert.rejects(router.readThread("codex-1", "codex"), disabled);
  await assert.rejects(router.listThreads({ harnessId: "codex" }), disabled);
  await assert.rejects(router.invoke("readCodexModels"), disabled);
  await assert.rejects(router.invoke("listPendingServerRequests", { harnessId: "codex" }), disabled);
  await assert.rejects(router.approveTarget("renameThread", { harnessId: "codex" }), disabled);
  await router.setEnabledHarnesses([]);
  assert.equal(dsh.stops, 1);
  assert.deepEqual((await router.listThreads()).data, []);
  await router.setEnabledHarnesses(["codex"]);
  assert.equal(codex.starts, 2);
  assert.equal((await router.readThread("codex-1")).harnessId, "codex");
  await router.stop();
});

async function http(loop: LinkLoopback, method: string, path: string, payload?: unknown, token?: string, encoding?: string) {
  const id = randomUUID();
  const headers = [...(token ? [["authorization", "Bearer " + token]] : []), ...(encoding ? [["accept-encoding", encoding]] : [])];
  const head = await loop.call({ op: "http.open", id, port: LINK_VIRTUAL_PORT, method, path: "/api/link" + path, headers,
    ...(payload === undefined ? {} : { body: Buffer.from(JSON.stringify(payload)).toString("base64") }) });
  const chunks: Buffer[] = [];
  for (;;) {
    const part = await loop.call({ op: "http.read", id });
    if (part.done) break;
    const bytes = Buffer.from(part.data, "base64");
    assert.ok(bytes.length <= 65536);
    chunks.push(bytes);
  }
  const responseHeaders = Object.fromEntries(head.headers);
  const buffer = Buffer.concat(chunks);
  const body = responseHeaders["content-encoding"] === "gzip" ? gunzipSync(buffer) : buffer;
  return { status: head.status, headers: responseHeaders, bytes: body, chunks: chunks.length,
    json: responseHeaders["content-type"]?.includes("json") ? JSON.parse(body.toString()) : undefined };
}

test("router isolates degraded owners, probes Codex first and guards read-only writes", async t => {
  const cwd = await temporary(t);
  const codex = new Harness("codex", [thread("codex-1", cwd, 2)]);
  const cli = new Harness("antigravity-cli", [thread("cli-1", cwd, 3)]);
  const desktop = new Harness("antigravity-desktop", [thread("desk-1", cwd, 4)], true);
  const dsh = new Harness("dsh", [thread("dsh-1", cwd, 1)], false, true);
  const router = new MultiHarnessRouter([desktop, dsh, codex, cli], cwd);
  assert.equal((await router.readThread("desk-1")).harnessId, "antigravity-desktop");
  assert.deepEqual(codex.reads, ["desk-1"]);
  assert.deepEqual(cli.reads, ["desk-1"]);
  assert.deepEqual((await router.listThreads()).data.map(value => value.id), ["desk-1", "cli-1", "codex-1"]);
  assert.equal((await router.listThreads({ harnessId: "antigravity-cli" })).data[0].id, "cli-1");
  await assert.rejects(router.invoke("renameThread", { threadId: "desk-1", name: "test" }), { code: "link_harness_readonly", httpStatus: 403 });
  await assert.rejects(router.invoke("startTurn", { harnessId: "antigravity-desktop", threadId: "desk-1", prompt: "test" }), { code: "link_harness_readonly" });
  await assert.rejects(router.invoke("respondToServerRequest", { harnessId: "antigravity-desktop", id: 1, response: {} }), { code: "link_harness_readonly" });
  assert.equal(desktop.mutations, 0);
  const handoff = await router.invoke("startTurn", { handoffFrom: { harnessId: "antigravity-desktop", threadId: "desk-1" } });
  assert.equal(handoff.threadId, "handed-off");
  assert.equal(cli.lastInput?.workspace, cwd);
  const events: unknown[] = [];
  router.on("event", event => events.push(event));
  desktop.emit("event", { method: "turn/completed", params: { threadId: "desk-1" } });
  assert.deepEqual(events, [{ method: "turn/completed", params: { threadId: "desk-1", harnessId: "antigravity-desktop" } }]);
});

test("every Harness can browse, preview, download and inspect canonical cwd", async t => {
  const cwd = await temporary(t);
  await writeFile(join(cwd, "notes.txt"), "hello world");
  await symlink("/etc/passwd", join(cwd, "outside"));
  const ids = ["codex", "antigravity-cli", "antigravity-desktop", "dsh"];
  const router = new MultiHarnessRouter(ids.map(id => new Harness(id, [{ ...thread(id, cwd), workspace: "" }], id.endsWith("desktop"))), cwd);
  for (const harnessId of ids) {
    const request = { threadId: harnessId, harnessId };
    const listed = await router.invoke("listThreadWorkspace", request);
    assert.deepEqual(listed.entries.map(entry => entry.name), ["notes.txt"]);
    assert.equal((await router.invoke("readThreadWorkspaceFile", { ...request, relativePath: "notes.txt" })).content, "hello world");
    assert.equal((await router.invoke("readThreadWorkspaceGit", request)).threadId, harnessId);
    const file = await router.download(harnessId, "notes.txt", harnessId);
    const bytes: Buffer[] = [];
    for await (const chunk of file.stream) bytes.push(chunk);
    await file.close();
    assert.equal(Buffer.concat(bytes).toString(), "hello world");
    await assert.rejects(router.invoke("readThreadWorkspaceFile", { ...request, relativePath: "outside" }), { code: "workspace_path_outside_root" });
  }
});

test("Noise loopback routes gzip in chunks, raw ranges, upload integrity and durable non-replay", async t => {
  const cwd = await temporary(t);
  const dataDir = join(cwd, "data");
  await mkdir(dataDir, { mode: 0o700 });
  const large = randomBytes(170_000).toString("base64");
  const codex = new Harness("codex", [{ ...thread("sys", cwd), preview: large }]);
  const desktop = new Harness("antigravity-desktop", [thread("desk", cwd, 2)], true);
  const router = new MultiHarnessRouter([codex, desktop], cwd);
  let companion = await createLinkCompanion({ hostCore: router, dataDir, internet, hostName: "fixture" });
  const loop = new LinkLoopback({ context: peer, handle: (...args) => companion.handle(...args) });
  t.after(async () => { loop.closeAll(); await companion.close(); });
  const pairing = await companion.createPairing();
  const pairUrl = new URL(pairing.pairingURL);
  assert.equal([...pairUrl.searchParams.keys()].length, 7);
  assert.match(pairing.hostFingerprint, /^(?:[0-9A-F]{4} ){3}[0-9A-F]{4}$/);
  const claim = await http(loop, "POST", "/claim", { code: pairing.code, deviceName: "Test phone" });
  assert.equal(claim.status, 200);
  assert.equal((await http(loop, "POST", "/claim", { code: pairing.code, deviceName: "Other" })).status, 410);
  const token = claim.json.token;
  const statePath = join(dataDir, "link-host-devices.json");
  assert.ok(!(await readFile(statePath, "utf8")).includes(token));
  assert.equal((await stat(statePath)).mode & 0o777, 0o600);
  const bootstrap = await http(loop, "GET", "/bootstrap", undefined, token);
  assert.equal(bootstrap.json.schema, "opl_link_studio_wire.v2");
  assert.ok(bootstrap.json.capabilities.includes("multiHarness"));
  assert.equal(bootstrap.json.harnesses[1].mode, "readonly");
  const wrongPeer = new LinkLoopback({ context: { ...peer, peerIdentityKey: "another-key" }, handle: companion.handle });
  t.after(() => wrongPeer.closeAll());
  assert.equal((await http(wrongPeer, "GET", "/bootstrap", undefined, token)).status, 401);
  await assert.rejects(loop.call({ op: "http.open", id: randomUUID(), port: LINK_VIRTUAL_PORT, method: "GET",
    path: "/api/link/a/../devices", headers: [] }), { code: "LOOPBACK_PORT_DENIED" });
  const listed = await http(loop, "POST", "/invoke", { method: "listThreads" }, token, "br, gzip");
  assert.equal(listed.headers["content-encoding"], "gzip");
  assert.equal(listed.headers.vary, "Accept-Encoding");
  assert.ok(listed.chunks > 1);
  assert.equal(listed.json.result.data[1].preview, large);
  assert.equal((await http(loop, "POST", "/invoke", { method: "listThreads" }, token, "gzip;q=0")).headers["content-encoding"], undefined);
  const eventId = randomUUID();
  const eventHead = await loop.call({ op: "http.open", id: eventId, port: LINK_VIRTUAL_PORT, method: "GET",
    path: "/api/link/events", headers: [["authorization", "Bearer " + token], ["accept-encoding", "gzip"]] });
  assert.ok(!Object.fromEntries(eventHead.headers)["content-encoding"]);
  const ready = await loop.call({ op: "http.read", id: eventId });
  assert.match(Buffer.from(ready.data, "base64").toString(), /host\/ready.*harnesses/);
  await loop.call({ op: "close", id: eventId });
  const readonly = await http(loop, "POST", "/invoke", { method: "renameThread", requestId: randomUUID(), payload: { threadId: "desk", name: "edit" } }, token);
  assert.equal(readonly.status, 403);
  assert.equal(readonly.json.error.code, "link_harness_readonly");

  const bytes = Buffer.from("upload bytes");
  const request = { requestId: randomUUID(), threadId: "sys", name: "attachment.txt", mimeType: "text/plain",
    size: bytes.length, sha256: createHash("sha256").update(bytes).digest("hex") };
  const upload = await http(loop, "POST", "/uploads", request, token);
  const path = "/uploads/" + upload.json.id;
  const chunk = { offset: 0, base64: bytes.toString("base64") };
  assert.equal((await http(loop, "PUT", path, chunk, token)).json.status, "complete");
  assert.equal((await http(loop, "PUT", path, chunk, token)).json.receivedBytes, bytes.length);
  const write = { method: "startTurn", requestId: randomUUID(), payload: { threadId: "sys", prompt: "test", attachments: [{ uploadId: upload.json.id }] } };
  const result = await http(loop, "POST", "/invoke", write, token);
  assert.equal(result.status, 200);
  assert.equal(await readFile(codex.lastInput?.inputs[0].path, "utf8"), "upload bytes");
  assert.deepEqual((await http(loop, "POST", "/invoke", write, token)).json, result.json);
  assert.equal(codex.mutations, 1);
  const conflict = await http(loop, "POST", "/invoke", { ...write, payload: { ...write.payload, prompt: "changed" } }, token);
  assert.equal(conflict.json.error.code, "link_request_conflict");

  await writeFile(join(cwd, "range.txt"), "123456");
  const range = "/download?threadId=desk&harnessId=antigravity-desktop&relativePath=range.txt";
  const first = await http(loop, "GET", range + "&length=2", undefined, token, "gzip");
  assert.equal(first.headers["content-encoding"], undefined);
  assert.equal(first.bytes.toString(), "12");
  assert.ok(first.headers.etag);
  assert.equal((await http(loop, "GET", range + "&offset=2&length=2", undefined, token)).status, 412);

  await companion.close();
  companion = await createLinkCompanion({ hostCore: router, dataDir, internet, hostName: "fixture" });
  const restarted = await http(loop, "POST", "/invoke", write, token);
  assert.equal(restarted.json.error.code, "link_outcome_unknown");
  assert.equal(codex.mutations, 1);
  await companion.revokeDevice(claim.json.device.id);
  assert.equal((await http(loop, "GET", "/bootstrap", undefined, token)).status, 401);
});

test("ephemeral Web sessions track live connection state and auto-prune after disconnect", async t => {
  const cwd = await temporary(t);
  const dataDir = join(cwd, "data");
  await mkdir(dataDir, { mode: 0o700 });
  let clock = 1_700_000_000_000;
  const router = new MultiHarnessRouter([new Harness("codex", [])], cwd);
  const companion = await createLinkCompanion({
    hostCore: router,
    dataDir,
    internet,
    hostName: "fixture",
    now: () => clock,
    ephemeralIdleMs: 120,
  });
  const loop = new LinkLoopback({ context: peer, handle: (...args) => companion.handle(...args) });
  t.after(async () => { loop.closeAll(); await companion.close(); });

  const webClaim = await http(loop, "POST", "/account/claim", { deviceName: "OPL Link Web" });
  assert.equal(webClaim.status, 200);
  const token = webClaim.json.token;

  const eventId = randomUUID();
  await loop.call({ op: "http.open", id: eventId, port: LINK_VIRTUAL_PORT, method: "GET",
    path: "/api/link/events", headers: [["authorization", "Bearer " + token]] });
  await loop.call({ op: "http.read", id: eventId });

  const whileConnected = companion.readDevices().devices;
  assert.equal(whileConnected.length, 1);
  assert.equal(whileConnected[0].name, "OPL Link Web");
  assert.equal(whileConnected[0].connected, true);

  await loop.call({ op: "close", id: eventId });
  assert.equal(companion.readDevices().devices[0]?.connected, false);

  clock += 200;
  assert.equal(companion.readDevices().devices.length, 0);
});

test("router admits readonly setArchived by capability and restricts new-thread cwd to host or known non-temp projects", async t => {
  const root = await temporary(t);
  const hostCwd = join(root, "host-root");
  const knownProject = join(root, "proj-alpha");
  const unknownDir = join(root, "other-dir");
  const probeTemp = join(root, "antigravity-probe-xyz");
  const dataDir = join(root, "data");
  await Promise.all([
    mkdir(hostCwd, { recursive: true }),
    mkdir(knownProject, { recursive: true }),
    mkdir(unknownDir, { recursive: true }),
    mkdir(probeTemp, { recursive: true }),
    mkdir(dataDir, { mode: 0o700 }),
  ]);

  let archivedState = false;
  const readonlyWithArchive = Object.assign(new Harness("antigravity-desktop", [thread("desk-arch", knownProject, 4)], true), {
    descriptor: () => ({ id: "antigravity-desktop", kind: "antigravity" as const, name: "Antigravity", mode: "readonly" as const, online: true, capabilities: ["listThreads", "readThread", "setArchived"] }),
    async setArchived(id: string, archived: boolean) { archivedState = archived; return { threadId: id, archived }; },
  });
  const readonlyNoArchive = new Harness("custom-ro", [thread("ro-1", hostCwd, 2)], true);
  const codex = new Harness("codex", [thread("codex-proj", knownProject, 3), thread("codex-temp", probeTemp, 1)]);
  const router = new MultiHarnessRouter([codex, readonlyWithArchive, readonlyNoArchive], hostCwd, undefined, {
    // Allow synthetic non-probe dirs in the test tempdir while still enforcing probe/system blocks.
    isTemporaryWorkspace: path => path.includes("/antigravity-probe-"),
  });

  const archRes = await router.invoke("setArchived", { threadId: "desk-arch", harnessId: "antigravity-desktop", archived: true, confirmed: true });
  assert.deepEqual(archRes, { threadId: "desk-arch", archived: true });
  assert.equal(archivedState, true);
  await assert.rejects(router.invoke("setArchived", { threadId: "ro-1", harnessId: "custom-ro", archived: true, confirmed: true }), { code: "link_harness_readonly" });

  assert.equal(await router.isAllowedWorkspace(knownProject), await import("node:fs/promises").then(fs => fs.realpath(knownProject)));
  const resolvedUnknownDir = await import("node:fs/promises").then(fs => fs.realpath(unknownDir));
  assert.equal(await router.isAllowedWorkspace(unknownDir), resolvedUnknownDir);
  assert.equal(await router.isAllowedWorkspace(probeTemp), null);
  assert.equal(await router.isAllowedWorkspace("/etc"), null);

  await router.invoke("startTurn", { harnessId: "codex", cwd: knownProject, prompt: "in project" });
  assert.equal(codex.lastInput?.cwd, await import("node:fs/promises").then(fs => fs.realpath(knownProject)));
  await router.invoke("startTurn", { harnessId: "codex", cwd: unknownDir, prompt: "any valid dir" });
  assert.equal(codex.lastInput?.cwd, resolvedUnknownDir);
  await assert.rejects(router.invoke("startTurn", { harnessId: "codex", cwd: "/etc", prompt: "bad cwd" }), { code: "invalid_link_workspace", httpStatus: 403 });

  const companion = await createLinkCompanion({ hostCore: router, dataDir, internet, hostName: "fixture" });
  const loop = new LinkLoopback({ context: peer, handle: (...args) => companion.handle(...args) });
  t.after(async () => { loop.closeAll(); await companion.close(); });
  const token = (await http(loop, "POST", "/account/claim", { deviceName: "Test phone" })).json.token;
  const bytes = Buffer.from("hello proj");
  const goodUpload = await http(loop, "POST", "/uploads", {
    requestId: randomUUID(), harnessId: "codex", cwd: knownProject, name: "a.txt", mimeType: "text/plain",
    size: bytes.length, sha256: createHash("sha256").update(bytes).digest("hex"),
  }, token);
  assert.equal(goodUpload.status, 200);
  const allowedUpload = await http(loop, "POST", "/uploads", {
    requestId: randomUUID(), harnessId: "codex", cwd: unknownDir, name: "a.txt", mimeType: "text/plain",
    size: bytes.length, sha256: createHash("sha256").update(bytes).digest("hex"),
  }, token);
  assert.equal(allowedUpload.status, 200);
  const blockedUpload = await http(loop, "POST", "/uploads", {
    requestId: randomUUID(), harnessId: "codex", cwd: "/etc", name: "a.txt", mimeType: "text/plain",
    size: bytes.length, sha256: createHash("sha256").update(bytes).digest("hex"),
  }, token);
  assert.equal(blockedUpload.status, 403);
});

test("event stream assigns seq, resumes from the ring, coalesces partial drafts, and preserves failures", async t => {
  const cwd = await temporary(t);
  const dataDir = join(cwd, "data");
  await mkdir(dataDir, { mode: 0o700 });
  const codex = new Harness("codex", [thread("thread", cwd)]);
  const router = new MultiHarnessRouter([codex], cwd);
  const companion = await createLinkCompanion({ hostCore: router, dataDir, internet, hostName: "fixture" });
  const loop = new LinkLoopback({ context: peer, handle: (...args) => companion.handle(...args) });
  t.after(async () => { loop.closeAll(); await companion.close(); });
  const token = (await http(loop, "POST", "/account/claim", { deviceName: "Test phone" })).json.token;
  const open = async (path: string) => {
    const id = randomUUID();
    const head = await loop.call({ op: "http.open", id, port: LINK_VIRTUAL_PORT, method: "GET", path: "/api/link" + path,
      headers: [["authorization", "Bearer " + token], ["accept", "text/event-stream"]] });
    assert.equal(head.status, 200);
    return id;
  };
  const read = async (id: string) => Buffer.from((await loop.call({ op: "http.read", id })).data, "base64").toString();
  const payloads = (value: string) => [...value.matchAll(/data: (.+)\n\n/g)].map(match => JSON.parse(match[1]) as Record<string, any>);
  const ready = JSON.parse((await read(await open("/events"))).match(/data: (.+)\n\n/)![1]);
  assert.equal(ready.params.latestSeq, 0);
  assert.ok(ready.params.capabilities.includes("streamingDrafts"));

  const legacyID = await open("/events");
  await read(legacyID);
  codex.emit("event", { method: "turn/started", params: { threadId: "thread", turnId: "turn", turn: { id: "turn", status: "inProgress", items: [] } } });
  const started = await read(legacyID);
  assert.match(started, /id: 1\n/);
  assert.equal(JSON.parse(started.match(/data: (.+)\n\n/)![1]).seq, 1);
  codex.emit("event", { method: "item/agentMessage/delta", params: { threadId: "thread", turnId: "turn", itemId: "message", delta: "甲" } });
  const rawDelta = await read(legacyID);
  assert.doesNotMatch(rawDelta, /id:/);
  assert.equal(JSON.parse(rawDelta.match(/data: (.+)\n\n/)![1]).params.delta, "甲");

  await new Promise(resolve => setTimeout(resolve, 120));
  const partialID = await open("/events?partial=1");
  const partialReady = await read(partialID);
  assert.match(partialReady, /host\/ready/);
  const initialFrames = payloads(partialReady);
  const initialDraft = initialFrames.find(frame => frame.method === "agent/draft") ?? payloads(await read(partialID)).find(frame => frame.method === "agent/draft");
  assert.equal(initialDraft?.params.whole, true);
  codex.emit("event", { method: "item/agentMessage/delta", params: { threadId: "thread", turnId: "turn", itemId: "message", delta: "乙" } });
  assert.match(await read(legacyID), /item\/agentMessage\/delta/);
  await new Promise(resolve => setTimeout(resolve, 120));
  const draft = JSON.parse((await read(partialID)).match(/data: (.+)\n\n/)![1]);
  assert.equal(draft.method, "agent/draft");
  assert.equal(draft.seq, 0);
  assert.equal(draft.params.text, "甲乙");
  codex.emit("event", { method: "turn/completed", params: { threadId: "thread", turnId: "turn", turn: { id: "turn", status: "failed", items: [] }, failure: { kind: "TIMEOUT", hint: "重试", recoverable: true } } });
  const completionFrames = payloads(await read(partialID));
  const moreCompletionFrames = completionFrames.some(frame => frame.params?.clear === true) && completionFrames.some(frame => frame.method === "turn/completed") ? [] : payloads(await read(partialID));
  const clear = [...completionFrames, ...moreCompletionFrames].find(frame => frame.params?.clear === true)!;
  const completed = [...completionFrames, ...moreCompletionFrames].find(frame => frame.method === "turn/completed")!;
  assert.equal(clear.method, "agent/draft");
  assert.equal(clear.params.clear, true);
  assert.equal(completed.seq, 2);
  assert.equal(completed.params.failure.kind, "TIMEOUT");
  await loop.call({ op: "close", id: legacyID });
  await loop.call({ op: "close", id: partialID });

  for (let index = 0; index < 2001; index++) {
    codex.emit("event", { method: "item/started", params: { threadId: "thread", turnId: "ring", item: { id: "item-" + index, type: "commandExecution" } } });
  }
  const resetID = await open("/events?afterSeq=1");
  const reset = JSON.parse((await read(resetID)).match(/data: (.+)\n\n/)![1]);
  assert.equal(reset.params.streamReset, true);
  assert.ok(reset.params.oldestSeq > 1);
  const latest = reset.params.latestSeq;
  await loop.call({ op: "close", id: resetID });
  const replayID = await open("/events?afterSeq=" + (latest - 1));
  const replayFrames = payloads(await read(replayID));
  const replay = replayFrames.find(frame => frame.seq === latest) ?? payloads(await read(replayID)).find(frame => frame.seq === latest)!;
  assert.equal(replay.seq, latest);
  await loop.call({ op: "close", id: replayID });
});

test("companion tracks active event streams, routes releaseThread, and stages attachments for forkFromThreadId", async t => {
  const cwd = await temporary(t);
  const dataDir = join(cwd, "data");
  await mkdir(dataDir, { mode: 0o700 });
  const counts: number[] = [];
  const released: Array<string | undefined> = [];
  const codex = Object.assign(new Harness("codex", [thread("locked-thread", cwd)]), {
    setActiveClientCount(count: number) { counts.push(count); },
    async releaseThread(threadId?: string) { released.push(threadId); return { released: [threadId ?? "all"] }; },
  });
  const router = new MultiHarnessRouter([codex], cwd);
  const companion = await createLinkCompanion({ hostCore: router, dataDir, internet, hostName: "fixture" });
  const loop = new LinkLoopback({ context: peer, handle: (...args) => companion.handle(...args) });
  t.after(async () => { loop.closeAll(); await companion.close(); });

  const token = (await http(loop, "POST", "/account/claim", { deviceName: "Test phone" })).json.token;
  const bootstrap = await http(loop, "GET", "/bootstrap", undefined, token);
  assert.ok(bootstrap.json.capabilities.includes("releaseThread"));
  assert.ok(bootstrap.json.capabilities.includes("forkThread"));

  const eventId = randomUUID();
  await loop.call({ op: "http.open", id: eventId, port: LINK_VIRTUAL_PORT, method: "GET",
    path: "/api/link/events", headers: [["authorization", "Bearer " + token], ["accept", "text/event-stream"]] });
  await loop.call({ op: "http.read", id: eventId });
  assert.deepEqual(counts, [0, 1]);

  const rel = await http(loop, "POST", "/invoke", { method: "releaseThread", payload: { threadId: "locked-thread" } }, token);
  assert.equal(rel.status, 200);
  assert.deepEqual(released, ["locked-thread"]);

  const bytes = Buffer.from("fork attachment");
  const upload = await http(loop, "POST", "/uploads", {
    requestId: randomUUID(), threadId: "locked-thread", name: "note.txt", mimeType: "text/plain",
    size: bytes.length, sha256: createHash("sha256").update(bytes).digest("hex"),
  }, token);
  assert.equal((await http(loop, "PUT", "/uploads/" + upload.json.id, { offset: 0, base64: bytes.toString("base64") }, token)).json.status, "complete");

  const forked = await http(loop, "POST", "/invoke", {
    method: "startTurn",
    requestId: randomUUID(),
    payload: { forkFromThreadId: "locked-thread", prompt: "continue on branch", attachments: [{ uploadId: upload.json.id }] },
  }, token);
  assert.equal(forked.status, 200);
  assert.equal(codex.lastInput?.forkFromThreadId, "locked-thread");
  assert.equal(await readFile(codex.lastInput?.inputs[0].path, "utf8"), "fork attachment");

  await loop.call({ op: "close", id: eventId });
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(counts, [0, 1, 0]);
});


