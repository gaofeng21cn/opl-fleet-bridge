import assert from "node:assert/strict";
import test, { type TestContext } from "node:test";
import { randomUUID } from "node:crypto";
import { mkdir, readFile, stat } from "node:fs/promises";
import { join } from "node:path";
import { createLinkCompanion, type LinkInternet } from "../dist/companion.js";
import { LinkLoopback, LINK_VIRTUAL_PORT } from "../dist/loopback.js";
import { MultiHarnessRouter } from "../dist/router.js";
import { generatePushKeyPair, openPushPayload } from "../dist/push-crypto.js";
import type { PushDelivery } from "../dist/push.js";
import { temporary } from "./helpers.ts";

const peer = { connectionId: "push-test-connection", peerDeviceId: "push-test-phone", peerIdentityKey: "push-test-key" };
const remoteHostId = "push-test-remote-host";

async function fixture(t: TestContext) {
  const cwd = await temporary(t);
  const dataDir = join(cwd, "private-data");
  await mkdir(dataDir, { mode: 0o700 });
  const deliveries: PushDelivery[] = [];
  const internet: LinkInternet = {
    identityDescriptor: () => ({ deviceId: remoteHostId }),
    status: () => ({ status: "ready", enabled: true }), isRemoteAccessEnabled: () => true,
    createInvitation: async () => { throw new Error("Unexpected invitation request"); },
    verifyAccountGrant: async () => {}, revoke: async () => {},
    sendPush: async value => { deliveries.push(value); },
  };
  const hostCore = new MultiHarnessRouter([], cwd);
  const companion = await createLinkCompanion({ hostCore, dataDir, internet, hostName: "fixture" });
  const loop = new LinkLoopback({ context: peer, handle: (...args) => companion.handle(...args) });
  t.after(async () => { loop.closeAll(); await companion.close(); });
  const call = async (method: string, path: string, value?: unknown, token?: string) => {
    const id = randomUUID();
    const head = await loop.call({ op: "http.open", id, port: LINK_VIRTUAL_PORT, method, path: "/api/link" + path,
      headers: [...(token ? [["authorization", "Bearer " + token]] : []), ...(value === undefined ? [] : [["content-type", "application/json"]])],
      ...(value === undefined ? {} : { body: Buffer.from(JSON.stringify(value)).toString("base64") }) });
    const chunks: Buffer[] = [];
    while (true) {
      const part = await loop.call({ op: "http.read", id });
      if (part.done) break;
      chunks.push(Buffer.from(part.data, "base64"));
    }
    return { status: head.status, json: chunks.length ? JSON.parse(Buffer.concat(chunks).toString("utf8")) : undefined };
  };
  const claim = await call("POST", "/account/claim", { deviceName: "iPhone" });
  assert.equal(claim.status, 200);
  return { dataDir, deliveries, companion, hostCore, loop, call, deviceId: claim.json.device.id, token: claim.json.token as string };
}

test("registers and removes a private per-device HPKE push binding", async t => {
  const app = await fixture(t);
  const keys = generatePushKeyPair();
  const request = { apnsToken: "ab".repeat(32), publicKey: keys.publicKey.toString("base64url"), sandbox: true, bundleId: "com.onepersonlab.link" };
  assert.equal((await app.call("POST", "/push/register", request)).status, 401);
  assert.equal((await app.call("POST", "/push/register", { ...request, publicKey: "invalid" }, app.token)).status, 400);
  const registered = await app.call("POST", "/push/register", request, app.token);
  assert.deepEqual(registered, { status: 200, json: { registered: true } });
  const statePath = join(app.dataDir, "link-host-push.json");
  const stateFile = await stat(statePath);
  assert.equal(stateFile.mode & 0o777, 0o600);
  const state = JSON.parse(await readFile(statePath, "utf8"));
  assert.equal(state.devices[app.deviceId].apnsToken, request.apnsToken);
  assert.equal((await app.call("DELETE", "/push/register", undefined, app.token)).json.registered, false);
  assert.deepEqual(JSON.parse(await readFile(statePath, "utf8")).devices, {});
});

test("seals durable completion only while all Companion SSE subscribers are offline", async t => {
  const app = await fixture(t);
  const keys = generatePushKeyPair();
  await app.call("POST", "/push/register", { apnsToken: "cd".repeat(32), publicKey: keys.publicKey.toString("base64url") }, app.token);
  const streamId = randomUUID();
  await app.loop.call({ op: "http.open", id: streamId, port: LINK_VIRTUAL_PORT, method: "GET", path: "/api/link/events",
    headers: [["authorization", "Bearer " + app.token], ["accept", "text/event-stream"]] });
  await app.loop.call({ op: "http.read", id: streamId });
  app.hostCore.emit("event", { method: "turn/completed", params: { threadId: "thread-online", turnId: "turn-online" } });
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(app.deliveries.length, 0);
  await app.loop.call({ op: "close", id: streamId });
  app.hostCore.emit("event", { method: "turn/completed", params: { threadId: "thread-offline", turnId: "turn-offline" } });
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(app.deliveries.length, 1);
  const delivery = app.deliveries[0]!;
  assert.equal(delivery.v, 1);
  assert.equal(delivery.apnsToken, "cd".repeat(32));
  const plaintext = openPushPayload(delivery.enc, delivery.ct, keys.privateKey).toString("utf8");
  assert.deepEqual(JSON.parse(plaintext), {
    v: 1, type: "turn/completed", hostId: remoteHostId, threadId: "thread-offline", turnId: "turn-offline",
    title: "OPL Link", body: "任务已完成",
  });
});

test("also seals server requests with an opaque request identifier", async t => {
  const app = await fixture(t);
  const keys = generatePushKeyPair();
  await app.call("POST", "/push/register", { apnsToken: "ef".repeat(32), publicKey: keys.publicKey.toString("base64url") }, app.token);
  app.hostCore.emit("event", { method: "codex/server-request", params: { id: "request-1", method: "permission", threadId: "thread-approval" } });
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(app.deliveries.length, 1);
  const delivery = app.deliveries[0]!;
  const plaintext = JSON.parse(openPushPayload(delivery.enc, delivery.ct, keys.privateKey).toString("utf8"));
  assert.equal(plaintext.type, "codex/server-request");
  assert.equal(plaintext.requestId, "request-1");
  assert.equal(plaintext.body, "任务等待你的确认");
});
