import assert from "node:assert/strict";
import test from "node:test";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { EventEmitter } from "node:events";
import { mkdir } from "node:fs/promises";
import { join } from "node:path";
import {
  createLinkCompanion,
  LINK_SCHEMA,
  LINK_VIRTUAL_PORT,
  LinkError,
  LinkLoopback,
  MultiHarnessRouter,
  type LinkInternet,
} from "../dist/embedded.js";
import { temporary, thread } from "./helpers.ts";

class MockHarness extends EventEmitter {
  readonly id: string;
  readonly items: ReturnType<typeof thread>[];
  readonly starts: Record<string, unknown>[] = [];
  constructor(id: string, items: ReturnType<typeof thread>[]) {
    super();
    this.id = id;
    this.items = items;
  }
  descriptor = () => ({
    id: this.id,
    kind: this.id.startsWith("antigravity") ? "antigravity" as const : "codex" as const,
    name: this.id === "codex" ? "Codex" : "Antigravity",
    mode: "readwrite" as const,
    online: true,
    capabilities: [
      "listThreads", "readThread", "startTurn", "interruptTurn",
      ...(this.id === "codex" ? ["forkThread", "steerTurn"] : []),
      "readCodexModels", "renameThread", "setArchived",
    ],
  });
  async start() {}
  async stop() {}
  async listThreads() { return { data: this.items }; }
  async readThread(id: string) {
    const row = this.items.find(item => item.id === id);
    if (!row) throw new LinkError("link_thread_not_found", "missing", 404);
    return row;
  }
  async startTurn(input: Record<string, unknown>) {
    this.starts.push(input);
    return { threadId: String(input.threadId || `${this.id}-new`), turnId: `${this.id}-turn-1`, accepted: true as const };
  }
  async readModels() {
    return { data: [{ id: this.id === "codex" ? "gpt-5" : "gemini-4-neon" }] };
  }
}

async function callLoop(loop: LinkLoopback, method: string, path: string, payload?: unknown, token?: string) {
  const id = randomUUID();
  const headers: [string, string][] = [...(token ? [["authorization", "Bearer " + token]] : [])];
  const head = await loop.call({
    op: "http.open", id, port: LINK_VIRTUAL_PORT, method, path: "/api/link" + path, headers,
    ...(payload === undefined ? {} : { body: Buffer.from(JSON.stringify(payload)).toString("base64") }),
  });
  const chunks: Buffer[] = [];
  for (;;) {
    const part = await loop.call({ op: "http.read", id });
    if (part.done) break;
    chunks.push(Buffer.from(part.data, "base64"));
  }
  const body = Buffer.concat(chunks);
  return { status: head.status, json: JSON.parse(body.toString()) as Record<string, any> };
}

test("embedded link-host supports android platform, disabled desktopBridge, direct pairing, clearRemoteDevices, and dual harnesses", async t => {
  const cwd = await temporary(t);
  const dataDir = join(cwd, "data");
  await mkdir(dataDir, { mode: 0o700 });
  const peer = { connectionId: "conn-1", peerDeviceId: "phone-1", peerIdentityKey: "phone-key-1" };
  let revokedId = "";
  const internet: LinkInternet = {
    identityDescriptor: () => ({ deviceId: "host-embedded-1" }),
    status: () => ({ status: "ready", enabled: true }),
    isRemoteAccessEnabled: () => true,
    createInvitation: async () => ({
      serverUrl: "https://link.medopl.com",
      accountScope: "s".repeat(43),
      hostDeviceId: "host-embedded-1",
      hostIdentityKey: randomBytes(32).toString("base64url"),
      enrollmentToken: "enroll-1",
      expiresAt: Date.now() + 120_000,
    }),
    verifyAccountGrant: async context => { assert.deepEqual(context, peer); },
    revoke: async id => { revokedId = id; },
  };
  const codex = new MockHarness("codex", [thread("codex-t1", cwd, 10)]);
  const agy = new MockHarness("antigravity-cli", [thread("agy:t2", cwd, 20)]);
  const router = new MultiHarnessRouter([codex, agy], cwd);

  const companion = await createLinkCompanion({
    hostCore: router,
    dataDir,
    internet,
    hostName: "Android Tablet",
    platform: "android",
    enableDesktopBridge: false,
    allowDirectEndpoint: true,
    assertDirectChannel: () => {},
  });
  t.after(async () => { await companion.close(); });

  assert.equal(companion.host.platform, "android");
  assert.equal(companion.capabilities.includes("desktopBridge"), false);
  assert.ok(companion.capabilities.includes("multiHarness"));
  assert.ok(companion.capabilities.includes("streamingDrafts"));
  assert.ok(companion.capabilities.includes("resumableEvents"));

  // Explicit direct endpoint pairing works even when managed Relay internet is enabled
  const directPairing = await companion.createPairing({ endpoint: "http://127.0.0.1:4321" });
  assert.equal(directPairing.schema, LINK_SCHEMA);
  assert.equal(directPairing.endpoint, "http://127.0.0.1:4321/");

  // Direct channel claim & bootstrap
  const directLoop = new LinkLoopback({
    context: peer,
    handle: (...args) => companion.handle(...args),
  });
  t.after(() => directLoop.closeAll());

  const claimed = await callLoop(directLoop, "POST", "/account/claim", { deviceName: "My iPhone" });
  assert.equal(claimed.status, 200);
  const token = claimed.json.token as string;

  const bootstrap = await callLoop(directLoop, "GET", "/bootstrap", undefined, token);
  assert.equal(bootstrap.status, 200);
  assert.equal(bootstrap.json.host.platform, "android");
  assert.equal(bootstrap.json.capabilities.includes("desktopBridge"), false);
  assert.deepEqual(bootstrap.json.harnesses.map((h: any) => h.id), ["codex", "antigravity-cli"]);

  // desktopBridge readDesktopInfo must be rejected
  const denied = await callLoop(directLoop, "POST", "/invoke", { method: "readDesktopInfo", payload: {} }, token);
  assert.equal(denied.status, 403);
  assert.equal(denied.json.error.code, "link_desktop_bridge_unavailable");

  // Multi-harness turns & readModels fallback when codex disabled
  const agyTurn = await callLoop(directLoop, "POST", "/invoke", {
    requestId: randomUUID(),
    method: "startTurn",
    payload: { harnessId: "antigravity-cli", prompt: "hello agy" },
  }, token);
  assert.equal(agyTurn.status, 200);
  assert.equal(agy.starts.length, 1);

  await router.setEnabledHarnesses(["antigravity-cli"]);
  const models = await callLoop(directLoop, "POST", "/invoke", { method: "readCodexModels", payload: {} }, token);
  assert.equal(models.status, 200);
  assert.equal(models.json.result.data[0].id, "gemini-4-neon");

  // Upload completion uses standard "complete" status
  const payloadBytes = Buffer.from("hello unified upload");
  const upload = await callLoop(directLoop, "POST", "/uploads", {
    requestId: randomUUID(),
    harnessId: "antigravity-cli",
    name: "doc.txt",
    mimeType: "text/plain",
    size: payloadBytes.length,
    sha256: createHash("sha256").update(payloadBytes).digest("hex"),
  }, token);
  assert.equal(upload.status, 200);
  const put = await callLoop(directLoop, "PUT", `/uploads/${upload.json.id}`, {
    offset: 0,
    base64: payloadBytes.toString("base64"),
  }, token);
  assert.equal(put.status, 200);
  assert.equal(put.json.status, "complete");

  // revokeDevice supports object signature & clearRemoteDevices clears account-bound devices
  await companion.clearRemoteDevices({ accountOnly: true });
  assert.equal(companion.readDevices().devices.length, 0);

  const codePair = await companion.createPairing();
  const reClaimed = await callLoop(directLoop, "POST", "/claim", { code: codePair.code, deviceName: "Second Phone" });
  assert.equal(reClaimed.status, 200);
  await companion.revokeDevice({ id: reClaimed.json.device.id }, { revokeRelay: true });
  assert.equal(revokedId, peer.peerDeviceId);
});
