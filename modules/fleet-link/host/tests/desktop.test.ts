import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomBytes, randomUUID } from "node:crypto";
import { EventEmitter } from "node:events";
import { chmod, mkdir, readFile, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { gunzipSync } from "node:zlib";
import { createLinkCompanion, type LinkInternet } from "../dist/companion.js";
import { configureRustDesk, DESKTOP_STATE_FILE, encodeRustDeskConfig, readDesktopInfo } from "../dist/desktop.js";
import { LinkLoopback, LINK_VIRTUAL_PORT } from "../dist/loopback.js";
import { MultiHarnessRouter, validatePayload } from "../dist/router.js";
import { temporary } from "./helpers.ts";

const run = promisify(execFile);
const cliPath = fileURLToPath(new URL("../dist/cli.js", import.meta.url));
const peer = { connectionId: "conn", peerDeviceId: "phone", peerIdentityKey: "phone-key" };
const internet: LinkInternet = {
  identityDescriptor: () => ({ deviceId: "host" }),
  status: () => ({ status: "ready" }),
  isRemoteAccessEnabled: () => true,
  createInvitation: async () => ({
    serverUrl: "https://relay.example",
    accountScope: "test-scope",
    hostDeviceId: "host",
    hostIdentityKey: randomBytes(32).toString("base64url"),
    enrollmentToken: "test-invitation",
    expiresAt: Date.now() + 120_000,
  }),
  verifyAccountGrant: async context => { assert.deepEqual(context, peer); },
  revoke: async () => {},
};

class MinimalHarness extends EventEmitter {
  descriptor = () => ({ id: "codex", kind: "codex" as const, name: "Codex", mode: "readwrite" as const, online: true, capabilities: [] });
  async start() {}
  async stop() {}
  async listThreads() { return { data: [] }; }
  async readThread(): Promise<never> { throw new Error("unused"); }
}

async function http(loop: LinkLoopback, method: string, path: string, payload?: unknown, token?: string) {
  const id = randomUUID();
  const headers = token ? [["authorization", "Bearer " + token]] : [];
  const head = await loop.call({
    op: "http.open",
    id,
    port: LINK_VIRTUAL_PORT,
    method,
    path: "/api/link" + path,
    headers,
    ...(payload === undefined ? {} : { body: Buffer.from(JSON.stringify(payload)).toString("base64") }),
  });
  const chunks: Buffer[] = [];
  for (;;) {
    const part = await loop.call({ op: "http.read", id });
    if (part.done) break;
    chunks.push(Buffer.from(part.data, "base64"));
  }
  const responseHeaders = Object.fromEntries(head.headers);
  const buffer = Buffer.concat(chunks);
  const body = responseHeaders["content-encoding"] === "gzip" ? gunzipSync(buffer) : buffer;
  return {
    status: head.status,
    json: responseHeaders["content-type"]?.includes("json") ? JSON.parse(body.toString()) : undefined,
  };
}

async function createFakeRustDeskBinary(dir: string, deviceId = "123456789") {
  const binPath = join(dir, "fake-rustdesk");
  const logPath = join(dir, "fake-rustdesk.log");
  const script = `#!/bin/sh
if [ "$1" = "--get-id" ]; then
  printf '%s\\n' '${deviceId}'
  exit 0
fi
printf '%s\\n' "$*" >> "${logPath}"
exit 0
`;
  await writeFile(binPath, script, { mode: 0o755 });
  await chmod(binPath, 0o755);
  return { binPath, logPath };
}

test("encodeRustDeskConfig produces unpadded reversed base64 of compact JSON", () => {
  const key = "ywZMxqwxIDZqwf18QM3L2gb2Xtb6yA83UVpjO7pL52I=";
  const encoded = encodeRustDeskConfig({
    host: "desk.medopl.com",
    relayHost: "desk.medopl.com",
    apiServer: "https://desk.medopl.com",
    key,
  });
  assert.ok(!encoded.includes("="), "config string must strip base64 padding");
  const decodedJson = Buffer.from(Array.from(encoded).reverse().join(""), "base64").toString("utf8");
  assert.equal(
    decodedJson,
    JSON.stringify({
      host: "desk.medopl.com",
      relay: "desk.medopl.com",
      api: "https://desk.medopl.com",
      key,
    }),
  );
});

test("readDesktopInfo fails open cleanly when RustDesk is missing and no state exists", async t => {
  const dir = await temporary(t);
  const dataDir = join(dir, "data");
  await mkdir(dataDir, { mode: 0o700 });

  const info = await readDesktopInfo({
    dataDir,
    binaryOverride: null,
    home: dir,
    env: {},
    hostName: "mac-studio",
  });
  assert.equal(info.available, false);
  assert.equal(info.protocol, "rustdesk");
  assert.equal(info.hostname, "mac-studio");
  assert.equal(info.deskUrl, "https://desk.medopl.com");
  assert.equal(info.hasManagedPassword, false);
  assert.equal(info.password, undefined);
  assert.ok(info.reason);
});

test("configureRustDesk invokes CLI, writes 0600 desktop.json, and omits password from return summary", async t => {
  const dir = await temporary(t);
  const dataDir = join(dir, "data");
  await mkdir(dataDir, { mode: 0o700 });
  const { binPath, logPath } = await createFakeRustDeskBinary(dir, "987654321");

  const summary = await configureRustDesk({
    dataDir,
    host: "desk.medopl.com",
    relayHost: "desk.medopl.com",
    apiServer: "https://desk.medopl.com",
    key: "test-pub-key",
    generatePassword: true,
    binaryOverride: binPath,
    home: dir,
  });

  assert.equal(summary.configured, true);
  assert.equal(summary.binaryFound, true);
  assert.equal(summary.cliApplied, true);
  assert.equal(summary.passwordApplied, true);
  assert.equal(summary.hasManagedPassword, true);
  assert.equal(summary.deviceId, "987654321");
  assert.equal("password" in summary, false);

  const statePath = join(dataDir, DESKTOP_STATE_FILE);
  const st = await stat(statePath);
  assert.equal(st.mode & 0o777, 0o600);
  const stored = JSON.parse(await readFile(statePath, "utf8")) as { password?: string; configString?: string; deviceId?: string };
  assert.ok(stored.password && stored.password.length >= 16);
  assert.equal(stored.deviceId, "987654321");
  assert.equal(stored.configString, summary.configString);

  const log = await readFile(logPath, "utf8");
  assert.match(log, new RegExp(`--config ${summary.configString}`));
  assert.match(log, new RegExp(`--password ${stored.password}`));

  const redacted = await readDesktopInfo({ dataDir, includeSecret: false, binaryOverride: binPath, home: dir });
  assert.equal(redacted.hasManagedPassword, true);
  assert.equal(redacted.password, undefined);

  const revealed = await readDesktopInfo({ dataDir, includeSecret: true, binaryOverride: binPath, home: dir });
  assert.equal(revealed.password, stored.password);
});

test("Noise loopback exposes desktopBridge capability and gates secret disclosure on includeSecret", async t => {
  const dir = await temporary(t);
  const dataDir = join(dir, "data");
  await mkdir(dataDir, { mode: 0o700 });
  const { binPath } = await createFakeRustDeskBinary(dir, "555666777");

  const prevBin = process.env.OPL_RUSTDESK_BIN;
  process.env.OPL_RUSTDESK_BIN = binPath;
  t.after(() => {
    if (prevBin === undefined) delete process.env.OPL_RUSTDESK_BIN;
    else process.env.OPL_RUSTDESK_BIN = prevBin;
  });

  await configureRustDesk({
    dataDir,
    host: "desk.medopl.com",
    key: "test-pub-key",
    password: "SecretPass99",
    binaryOverride: binPath,
    home: dir,
  });

  const router = new MultiHarnessRouter([new MinimalHarness()], dir);
  const companion = await createLinkCompanion({ hostCore: router, dataDir, internet, hostName: "m5-pro" });
  const loop = new LinkLoopback({ context: peer, handle: (...args) => companion.handle(...args) });
  t.after(async () => {
    loop.closeAll();
    await companion.close();
  });

  const pairing = await companion.createPairing();
  const claim = await http(loop, "POST", "/claim", { code: pairing.code, deviceName: "Test phone" });
  const token = claim.json.token as string;

  const bootstrap = await http(loop, "GET", "/bootstrap", undefined, token);
  assert.ok(bootstrap.json.capabilities.includes("desktopBridge"));
  assert.ok(bootstrap.json.capabilities.includes("readDesktopInfo"));

  const withoutSecret = await http(loop, "POST", "/invoke", { method: "readDesktopInfo", payload: { includeSecret: false } }, token);
  assert.equal(withoutSecret.status, 200);
  assert.equal(withoutSecret.json.result.available, true);
  assert.equal(withoutSecret.json.result.deviceId, "555666777");
  assert.equal(withoutSecret.json.result.hasManagedPassword, true);
  assert.equal(withoutSecret.json.result.password, undefined);

  const withSecret = await http(loop, "POST", "/invoke", { method: "readDesktopInfo", payload: { includeSecret: true } }, token);
  assert.equal(withSecret.status, 200);
  assert.equal(withSecret.json.result.password, "SecretPass99");
});

test("validatePayload rejects non-boolean includeSecret and unexpected keys on readDesktopInfo", () => {
  assert.doesNotThrow(() => validatePayload("readDesktopInfo", {}));
  assert.doesNotThrow(() => validatePayload("readDesktopInfo", { includeSecret: true }));
  assert.throws(() => validatePayload("readDesktopInfo", { includeSecret: "yes" }), { code: "invalid_link_request" });
  assert.throws(() => validatePayload("readDesktopInfo", { unknownKey: 1 }), { code: "link_method_payload_rejected" });
});

test("CLI desktop configure and status commands work end-to-end without leaking password", async t => {
  const dir = await temporary(t);
  const dataDir = join(dir, "data");
  await mkdir(dataDir, { mode: 0o700 });
  const { binPath } = await createFakeRustDeskBinary(dir, "444333222");

  const configureOut = await run(
    process.execPath,
    [
      cliPath,
      "desktop",
      "configure",
      "--data-dir",
      dataDir,
      "--host",
      "desk.medopl.com",
      "--relay-host",
      "desk.medopl.com",
      "--api",
      "https://desk.medopl.com",
      "--key",
      "test-pub-key",
      "--password",
      "DoNotPrintThisPassword",
      "--json",
    ],
    { env: { ...process.env, OPL_RUSTDESK_BIN: binPath } },
  );
  assert.equal(configureOut.stdout.includes("DoNotPrintThisPassword"), false);
  const configured = JSON.parse(configureOut.stdout) as { configured: boolean; deviceId: string; hasManagedPassword: boolean };
  assert.equal(configured.configured, true);
  assert.equal(configured.deviceId, "444333222");
  assert.equal(configured.hasManagedPassword, true);

  const statusOut = await run(
    process.execPath,
    [cliPath, "desktop", "status", "--data-dir", dataDir, "--json"],
    { env: { ...process.env, OPL_RUSTDESK_BIN: binPath } },
  );
  assert.equal(statusOut.stdout.includes("DoNotPrintThisPassword"), false);
  const statusJson = JSON.parse(statusOut.stdout) as { available: boolean; deviceId: string; password?: string };
  assert.equal(statusJson.available, true);
  assert.equal(statusJson.deviceId, "444333222");
  assert.equal(statusJson.password, undefined);
});
