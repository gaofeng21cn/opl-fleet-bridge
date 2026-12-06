import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { mkdir, symlink, writeFile } from "node:fs/promises";
import { join } from "node:path";
import test, { type TestContext } from "node:test";
import { createLinkCompanion, type LinkInternet } from "../dist/companion.js";
import { LinkLoopback, LINK_VIRTUAL_PORT } from "../dist/loopback.js";
import { MultiHarnessRouter } from "../dist/router.js";
import { temporary, thread } from "./helpers.ts";

const peer = { connectionId: "test-link", peerDeviceId: "fixture-client", peerIdentityKey: "fixture-client-key" };
const hostId = "fixture-relay-host";
const internet: LinkInternet = {
  identityDescriptor: () => ({ deviceId: hostId }),
  status: () => ({ status: "ready" }),
  isRemoteAccessEnabled: () => true,
  createInvitation: async () => ({
    serverUrl: "https://relay.example.test", accountScope: "fixture-scope", hostDeviceId: hostId,
    hostIdentityKey: Buffer.alloc(32, 1).toString("base64url"), enrollmentToken: "fixture-invitation",
    expiresAt: Date.now() + 120_000,
  }),
  verifyAccountGrant: async context => assert.deepEqual(context, peer),
  revoke: async () => {},
};

async function fixture(t: TestContext) {
  const directory = await temporary(t);
  const cwd = join(directory, "workspace");
  await mkdir(cwd);
  const conversation = thread("fixture-thread", cwd);
  let mutations = 0;
  const harness = Object.assign(new EventEmitter(), {
    descriptor: () => ({ id: "codex", kind: "codex" as const, name: "Codex", mode: "readwrite" as const, online: true, capabilities: [] }),
    start: async () => {},
    stop: async () => {},
    listThreads: async () => ({ data: [conversation] }),
    readThread: async () => conversation,
    startTurn: async () => { mutations++; return { accepted: true as const, threadId: conversation.id, turnId: "fixture-turn" }; },
  });
  const companion = await createLinkCompanion({
    hostCore: new MultiHarnessRouter([harness], cwd), dataDir: join(directory, "host-data"), internet, hostName: "Verified Host",
  });
  const loop = new LinkLoopback({ context: peer, handle: companion.handle });
  const unrelated = new LinkLoopback({ context: { ...peer, peerIdentityKey: "unrelated-key" }, handle: companion.handle });
  t.after(async () => { loop.closeAll(); unrelated.closeAll(); await companion.close(); });
  return { companion, loop, unrelated, directory, cwd, threadId: conversation.id, mutations: () => mutations };
}

async function request(loop: LinkLoopback, path: string, options: { token?: string; body?: unknown } = {}) {
  const id = crypto.randomUUID();
  const headers: [string, string][] = [];
  if (options.token) headers.push(["authorization", "Bearer " + options.token]);
  if (options.body !== undefined) headers.push(["content-type", "application/json"]);
  const head = await loop.call({
    op: "http.open", id, port: LINK_VIRTUAL_PORT, path, method: options.body === undefined ? "GET" : "POST", headers,
    ...(options.body === undefined ? {} : { body: Buffer.from(JSON.stringify(options.body)).toString("base64") }),
  });
  const chunks: Buffer[] = [];
  while (true) {
    const part = await loop.call({ op: "http.read", id });
    if (part.done) break;
    chunks.push(Buffer.from(part.data, "base64"));
  }
  return { status: head.status, body: Buffer.concat(chunks).toString("utf8") };
}

async function claimAccount(loop: LinkLoopback) {
  const response = await request(loop, "/api/link/account/claim", { body: { deviceName: "Test client" } });
  assert.equal(response.status, 200);
  return JSON.parse(response.body);
}

test("remote claims and bootstrap report the Noise Host identity", async t => {
  const { companion, loop } = await fixture(t);
  const pairing = await companion.createPairing();
  const qrClaim = await request(loop, "/api/link/claim", { body: { code: pairing.code, deviceName: "Test client" } });
  assert.equal(qrClaim.status, 200);
  assert.equal(JSON.parse(qrClaim.body).host.id, pairing.hostDeviceId);
  const claim = await claimAccount(loop);
  assert.equal(claim.host.id, hostId);
  const bootstrap = await request(loop, "/api/link/bootstrap", { token: claim.token });
  assert.equal(bootstrap.status, 200);
  assert.deepEqual(JSON.parse(bootstrap.body).host, claim.host);
});

test("Companion denies requests from an unrelated peer or without a device bearer", async t => {
  const { loop, unrelated, threadId, mutations } = await fixture(t);
  const { token } = await claimAccount(loop);
  const body = { method: "startTurn", requestId: crypto.randomUUID(), payload: { threadId, prompt: "fixture" } };
  assert.equal((await request(unrelated, "/api/link/invoke", { token, body })).status, 401);
  assert.equal((await request(loop, "/api/link/invoke", { body })).status, 401);
  assert.equal(mutations(), 0);
});

test("file routes reject traversal and out-of-workspace symlinks", async t => {
  const { loop, cwd, directory, threadId } = await fixture(t);
  const { token } = await claimAccount(loop);
  const outside = join(directory, "outside.txt");
  await writeFile(outside, "fixture outside workspace");
  await symlink(outside, join(cwd, "escape.txt"));
  await writeFile(join(cwd, "inside.txt"), "fixture inside workspace");

  const download = (path: string) => request(loop, "/api/link/download?threadId=" + threadId + "&relativePath=" + path, { token });
  assert.equal((await download("inside.txt")).body, "fixture inside workspace");
  assert.equal((await download("../outside.txt")).status, 400);
  assert.equal((await download("%2e%2e%2foutside.txt")).status, 400);
  assert.equal((await download("escape.txt")).status, 403);
  const upload = await request(loop, "/api/link/uploads", { token, body: {
    threadId, requestId: crypto.randomUUID(), name: "../outside.txt", mimeType: "text/plain", size: 1, sha256: "0".repeat(64),
  } });
  assert.equal(upload.status, 400);
  assert.equal(JSON.parse(upload.body).error.code, "invalid_link_upload");
});
