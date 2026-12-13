import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { EventEmitter } from "node:events";
import { chmod, mkdir, readFile, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";
import test from "node:test";
import { createLinkCompanion, type LinkInternet } from "../dist/companion.js";
import {
  CrossDeskSidecarManager,
  generateCrossDeskPassword,
  isValidCrossDeskPassword,
  resolveCrossDeskConfigPath,
} from "../dist/crossdesk-sidecar.js";
import { readCrossDeskStatus, readDesktopInfo, saveCrossDeskState, syncDesktopToDesk } from "../dist/desktop.js";
import { requestDeskServiceGrant } from "../dist/internet.js";
import { LinkLoopback, LINK_VIRTUAL_PORT } from "../dist/loopback.js";
import { MultiHarnessRouter } from "../dist/router.js";
import { temporary } from "./helpers.ts";

class MinimalHarness extends EventEmitter {
  descriptor = () => ({ id: "codex", kind: "codex" as const, name: "Codex", mode: "readwrite" as const, online: true, capabilities: [] });
  async start() {}
  async stop() {}
  async listThreads() { return { data: [] }; }
  async readThread(): Promise<never> { throw new Error("unused"); }
}

const peer = { connectionId: "conn", peerDeviceId: "phone", peerIdentityKey: "phone-key" };
const internet: LinkInternet = {
  identityDescriptor: () => ({ deviceId: "link-host-sidecar-01" }),
  status: () => ({ status: "ready" }),
  isRemoteAccessEnabled: () => true,
  createInvitation: async () => ({
    serverUrl: "https://relay.example",
    accountScope: "test-scope",
    hostDeviceId: "link-host-sidecar-01",
    hostIdentityKey: randomBytes(32).toString("base64url"),
    enrollmentToken: "test-invitation",
    expiresAt: Date.now() + 120_000,
  }),
  verifyAccountGrant: async () => {},
  revoke: async () => {},
};

async function createFakeSidecarBinary(dir: string, deviceId = "889900112") {
  const binPath = join(dir, "fake-opl-crossdesk-host");
  const argsFile = join(dir, "captured-args.txt");
  const pwdFile = join(dir, "captured-stdin-pwd.txt");
  const script = `#!/usr/bin/env node
const fs = require("node:fs");
const args = process.argv.slice(2);
if (args.includes("--version")) {
  process.stdout.write("v0.1.0\\n");
  process.exit(0);
}
fs.writeFileSync(${JSON.stringify(argsFile)}, JSON.stringify(args));
let statusFile = "";
for (let i = 0; i < args.length; i += 1) {
  if (args[i] === "--status-file" && args[i + 1]) statusFile = args[i + 1];
}
let stdinData = "";
process.stdin.setEncoding("utf8");
process.stdin.on("data", chunk => { stdinData += chunk; });
process.stdin.on("end", () => {
  const pwd = stdinData.trim();
  fs.writeFileSync(${JSON.stringify(pwdFile)}, pwd);
  const payload = {
    ok: true,
    running: true,
    connected: true,
    deviceId: ${JSON.stringify(deviceId)},
    serverHost: "desk.medopl.com",
    serverPort: 443,
    selfHosted: true,
    hasPassword: pwd.length === 6,
    passwordApplied: true,
    pid: process.pid,
    permissions: { screenRecording: true, accessibility: false },
    updatedAt: new Date().toISOString()
  };
  if (statusFile) fs.writeFileSync(statusFile, JSON.stringify(payload));
});
const keepAlive = setInterval(() => {}, 5000);
process.on("SIGTERM", () => {
  clearInterval(keepAlive);
  if (statusFile && fs.existsSync(statusFile)) {
    const cur = JSON.parse(fs.readFileSync(statusFile, "utf8"));
    fs.writeFileSync(statusFile, JSON.stringify({ ...cur, running: false, connected: false }));
  }
  process.exit(0);
});
`;
  await writeFile(binPath, script, { mode: 0o755 });
  await chmod(binPath, 0o755);
  return { binPath, argsFile, pwdFile };
}

test("generateCrossDeskPassword returns strictly 6 ASCII alphanumeric chars", () => {
  for (let i = 0; i < 20; i += 1) {
    const pwd = generateCrossDeskPassword();
    assert.equal(pwd.length, 6);
    assert.equal(isValidCrossDeskPassword(pwd), true);
  }
  assert.equal(isValidCrossDeskPassword("Ab12Cd"), true);
  assert.equal(isValidCrossDeskPassword("short"), false);
  assert.equal(isValidCrossDeskPassword("toolong1"), false);
  assert.equal(isValidCrossDeskPassword("Ab12!@"), false);
});

test("CrossDeskSidecarManager preserves legacy CrossDesk non-destructively in auto mode", async t => {
  const dir = await temporary(t);
  const dataDir = join(dir, "data");
  await mkdir(dataDir, { mode: 0o700 });
  const { binPath, argsFile } = await createFakeSidecarBinary(dir);

  const legacyIniPath = await resolveCrossDeskConfigPath({ platform: "darwin", env: { ...process.env, HOME: dir }, home: dir });
  const legacyDir = join(legacyIniPath, "..");
  await mkdir(legacyDir, { recursive: true, mode: 0o700 });
  const cacheFile = join(legacyDir, "secure_cache_v3.enc");
  await writeFile(cacheFile, "LEGACY-DO-NOT-TOUCH", "utf8");
  const originalIni = "[Settings]\nenable_self_hosted = true\nsignal_server_host = crossdesk.medopl.com\nsignal_server_port = 443\n";
  await writeFile(legacyIniPath, originalIni, "utf8");

  const manager = new CrossDeskSidecarManager({
    dataDir,
    mode: "auto",
    platform: "darwin",
    home: dir,
    env: { ...process.env, HOME: dir, PATH: "" },
    binaryOverride: binPath,
    legacyBinaryOverride: null,
  });
  t.after(async () => { await manager.stop(); });

  const started = await manager.start();
  assert.equal(started.legacyPreserved, true);
  assert.equal(started.managed, false);
  assert.equal(started.running, false);

  await assert.rejects(() => stat(argsFile));
  assert.equal(await readFile(cacheFile, "utf8"), "LEGACY-DO-NOT-TOUCH");
  assert.equal(await readFile(legacyIniPath, "utf8"), originalIni);

  const cdStatus = await readCrossDeskStatus({
    dataDir,
    platform: "darwin",
    home: dir,
    env: { ...process.env, HOME: dir, PATH: "" },
    sidecarStatus: started,
    binaryOverride: null,
    sidecarBinaryOverride: binPath,
  });
  assert.equal(cdStatus.legacyPreserved, true);
  assert.equal(cdStatus.managed, false);
  assert.equal(cdStatus.serverHost, "crossdesk.medopl.com");
});

test("CrossDeskSidecarManager spawns sidecar with stdin secret, triggers onReady, and redacts secrets by default", async t => {
  const dir = await temporary(t);
  const dataDir = join(dir, "data");
  await mkdir(dataDir, { mode: 0o700 });
  const { binPath, argsFile, pwdFile } = await createFakeSidecarBinary(dir, "889900112");

  let readyEvent: { deviceId: string; password: string; serverHost: string; serverPort: number } | undefined;
  let resolveReady!: () => void;
  const readyPromise = new Promise<void>(resolve => { resolveReady = resolve; });

  const env: NodeJS.ProcessEnv = { ...process.env, HOME: dir, XDG_CACHE_HOME: join(dir, ".xdg-empty"), PATH: process.env.PATH ?? "" };
  const manager = new CrossDeskSidecarManager({
    dataDir,
    mode: "embedded",
    platform: "darwin",
    home: dir,
    env,
    binaryOverride: binPath,
    legacyBinaryOverride: null,
    onReady: async info => {
      readyEvent = info;
      await saveCrossDeskState(dataDir, {
        crossdeskDeviceId: info.deviceId,
        crossdeskPassword: info.password,
        linkHostId: "link-host-sidecar-01",
      });
      resolveReady();
    },
  });
  t.after(async () => { await manager.stop(); });

  const initial = await manager.start();
  assert.equal(initial.managed, true);
  assert.equal(initial.running, true);
  assert.equal(initial.legacyPreserved, false);

  await Promise.race([
    readyPromise,
    new Promise<never>((_, reject) => setTimeout(() => reject(new Error("Timed out waiting for sidecar onReady")), 5000)),
  ]);

  assert.ok(readyEvent);
  assert.equal(readyEvent.deviceId, "889900112");
  assert.equal(isValidCrossDeskPassword(readyEvent.password), true);

  const capturedArgs = JSON.parse(await readFile(argsFile, "utf8")) as string[];
  assert.ok(capturedArgs.includes("--password-stdin"));
  assert.equal(capturedArgs.includes(readyEvent.password), false, "Password must never appear in argv");
  assert.equal(await readFile(pwdFile, "utf8"), readyEvent.password);

  const liveStatus = await manager.status();
  assert.equal(liveStatus.connected, true);
  assert.deepEqual(liveStatus.permissions, { screenRecording: true, accessibility: false });

  // Companion readDesktopInfo must redact password unless includeSecret: true
  const router = new MultiHarnessRouter([new MinimalHarness()], dir, []);
  const companion = await createLinkCompanion({
    hostCore: router,
    dataDir,
    internet,
    hostName: "mac-studio",
    getCrossDeskSidecarStatus: () => manager.status(),
    getCrossDeskPassword: () => manager.getManagedPassword(),
  });
  const loop = new LinkLoopback({ context: peer, handle: (...args) => companion.handle(...args) });
  t.after(async () => {
    loop.closeAll();
    await companion.close();
  });

  const pairing = await companion.createPairing();
  const claimId = randomUUID();
  const claim = await loop.call({
    op: "http.open",
    id: claimId,
    port: LINK_VIRTUAL_PORT,
    method: "POST",
    path: "/api/link/claim",
    headers: [],
    body: Buffer.from(JSON.stringify({ code: pairing.code, deviceName: "Test phone" })).toString("base64"),
  });
  const claimChunks: Buffer[] = [];
  for (;;) {
    const part = await loop.call({ op: "http.read", id: claimId });
    if (part.done) break;
    claimChunks.push(Buffer.from(part.data, "base64"));
  }
  assert.equal(claim.status, 200);
  const token = JSON.parse(Buffer.concat(claimChunks).toString("utf8")).token as string;

  async function invoke(payload: unknown) {
    const id = randomUUID();
    const head = await loop.call({
      op: "http.open",
      id,
      port: LINK_VIRTUAL_PORT,
      method: "POST",
      path: "/api/link/invoke",
      headers: [["authorization", `Bearer ${token}`]],
      body: Buffer.from(JSON.stringify(payload)).toString("base64"),
    });
    const parts: Buffer[] = [];
    for (;;) {
      const part = await loop.call({ op: "http.read", id });
      if (part.done) break;
      parts.push(Buffer.from(part.data, "base64"));
    }
    return { status: head.status, json: JSON.parse(Buffer.concat(parts).toString("utf8")) };
  }

  const redactedRpc = await invoke({ method: "readDesktopInfo", requestId: "r1", payload: {} });
  assert.equal(redactedRpc.status, 200);
  assert.equal(redactedRpc.json.result.crossdesk.managed, true);
  assert.equal(redactedRpc.json.result.crossdesk.connected, true);
  assert.equal(redactedRpc.json.result.crossdesk.deviceId, "889900112");
  assert.equal(redactedRpc.json.result.crossdesk.hasManagedPassword, true);
  assert.equal(redactedRpc.json.result.crossdesk.password, undefined);

  const secretRpc = await invoke({ method: "readDesktopInfo", requestId: "r2", payload: { includeSecret: true } });
  assert.equal(secretRpc.status, 200);
  assert.equal(secretRpc.json.result.crossdesk.password, readyEvent.password);

  const directRedacted = await readDesktopInfo({
    dataDir,
    includeSecret: false,
    sidecarStatus: liveStatus,
    sidecarPassword: manager.getManagedPassword(),
  });
  assert.equal(directRedacted.crossdesk?.password, undefined);

  const stopped = await manager.stop();
  assert.equal(stopped.running, false);
  assert.equal(stopped.connected, false);
});

test("requestDeskServiceGrant and syncDesktopToDesk exchange Ed25519 grant and sync fail-open", async () => {
  let grantReqBody: Record<string, unknown> | undefined;
  let syncReqBody: Record<string, unknown> | undefined;
  let syncAuthHeader = "";

  const mockFetch: typeof fetch = async (input, init) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
    if (url === "https://cloud.medopl.com/api/v2/client/service-grant") {
      grantReqBody = JSON.parse(String(init?.body ?? "{}"));
      return new Response(JSON.stringify({
        service: "opl_desk",
        enabled: true,
        origin: "https://desk.medopl.com",
        grant_token: "hdr.payload.sig",
      }), { status: 200, headers: { "content-type": "application/json" } });
    }
    if (url === "https://desk.medopl.com/api/devices/sync-link-host") {
      syncAuthHeader = new Headers(init?.headers).get("authorization") ?? "";
      syncReqBody = JSON.parse(String(init?.body ?? "{}"));
      return new Response(JSON.stringify({ ok: true, matched: false }), { status: 200, headers: { "content-type": "application/json" } });
    }
    return new Response("not found", { status: 404 });
  };

  const grant = await requestDeskServiceGrant({ accessToken: "gw-token-123", fetchImplementation: mockFetch });
  assert.deepEqual(grantReqBody, { service: "opl_desk", scope: "device:sync" });
  assert.deepEqual(grant, { grantToken: "hdr.payload.sig", origin: "https://desk.medopl.com" });

  const syncRes = await syncDesktopToDesk({
    deskOrigin: grant!.origin,
    grantToken: grant!.grantToken,
    linkHostId: "host-abc",
    alias: "My Mac",
    hostname: "my-mac.local",
    platform: "darwin",
    crossdeskId: "889900112",
    crossdeskPassword: "Ab12Cd",
    fetchImplementation: mockFetch,
  });
  assert.equal(syncRes.synced, true);
  assert.equal(syncAuthHeader, "Bearer hdr.payload.sig");
  assert.deepEqual(syncReqBody, {
    target_device_id: "",
    link_host_id: "host-abc",
    alias: "My Mac",
    hostname: "my-mac.local",
    platform: "darwin",
    crossdesk_id: "889900112",
    crossdesk_password: "Ab12Cd",
    rustdesk_id: "",
    rustdesk_password: null,
    create_if_missing: true,
  });

  // Fail-open when server returns 500 or network throws
  const failingFetch: typeof fetch = async () => new Response(JSON.stringify({ detail: "boom" }), { status: 500 });
  const failed = await syncDesktopToDesk({
    grantToken: "hdr.payload.sig",
    crossdeskId: "889900112",
    fetchImplementation: failingFetch,
  });
  assert.equal(failed.synced, false);
  assert.equal(failed.status, 500);
});

test("CrossDeskSidecarManager adopts active Windows SYSTEM unattended service across WSL2 without spawning a child", async t => {
  const dir = await temporary(t);
  const dataDir = join(dir, "data");
  await mkdir(dataDir, { mode: 0o700 });
  const programDataDir = join(dir, "ProgramData");
  const unattendedHostDir = join(programDataDir, "CrossDeskUnattended", "host");
  await mkdir(unattendedHostDir, { recursive: true });
  await writeFile(
    join(unattendedHostDir, "status.json"),
    JSON.stringify({
      ok: true,
      running: true,
      connected: true,
      unattendedService: true,
      deviceId: "772590003",
      serverHost: "desk.medopl.com",
      serverPort: 443,
      selfHosted: true,
      hasPassword: true,
      passwordApplied: true,
      pid: 4242,
      permissions: { screenRecording: true, accessibility: true },
      updatedAt: new Date().toISOString(),
    }),
    "utf8",
  );

  const { binPath, argsFile } = await createFakeSidecarBinary(dir, "999999999");
  const manager = new CrossDeskSidecarManager({
    dataDir,
    mode: "auto",
    platform: "linux",
    env: {
      WSL_DISTRO_NAME: "OPL-Linux",
      OPL_WINDOWS_PROGRAMDATA: programDataDir,
    },
    binaryOverride: binPath,
    legacyBinaryOverride: null,
  });
  t.after(async () => { await manager.stop(); });

  const started = await manager.start();
  assert.equal(started.managed, true);
  assert.equal(started.unattendedService, true);
  assert.equal(started.running, true);
  assert.equal(started.connected, true);
  assert.equal(started.legacyPreserved, false);
  assert.equal(started.deviceId, "772590003");
  assert.equal(started.serverHost, "desk.medopl.com");
  await assert.rejects(() => stat(argsFile), "Must not spawn duplicate child when Windows service is running");

  const deskInfo = await readCrossDeskStatus({
    dataDir,
    platform: "linux",
    env: {
      WSL_DISTRO_NAME: "OPL-Linux",
      OPL_WINDOWS_PROGRAMDATA: programDataDir,
    },
    binaryOverride: null,
    sidecarBinaryOverride: binPath,
  });
  assert.equal(deskInfo.unattendedService, true);
  assert.equal(deskInfo.connected, true);
  assert.equal(deskInfo.deviceId, "772590003");
});
