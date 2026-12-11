import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { randomBytes, randomUUID } from "node:crypto";
import { EventEmitter } from "node:events";
import { chmod, mkdir, readFile, stat, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { gunzipSync } from "node:zlib";
import { createLinkCompanion, type LinkInternet } from "../dist/companion.js";
import {
  autoConfigureRustDesk,
  configureCrossDesk,
  configureRustDesk,
  DESKTOP_STATE_FILE,
  encodeRustDeskConfig,
  issueDeskSyncToken,
  readCrossDeskStatus,
  readDeskSyncToken,
  readDesktopInfo,
  readLocalFleetNodeMetadata,
  readRustDesk2Config,
  saveCrossDeskState,
  syncDesktopPersistent,
  writeRustDesk2Config,
} from "../dist/desktop.js";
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

test("writeRustDesk2Config preserves unrelated keys/sections and writes 0600 TOML", async t => {
  const dir = await temporary(t);
  const tomlPath = join(dir, "config", "RustDesk2.toml");
  await mkdir(join(dir, "config"), { recursive: true });
  await writeFile(
    tomlPath,
    [
      "local_ip_addr = '192.168.1.9'",
      "rendezvous_server = 'old.example:21116'",
      "",
      "[options]",
      "allow-remote-config-modification = 'Y'",
      "key = 'old-key'",
      "",
      "[ui]",
      "theme = 'dark'",
      "",
    ].join("\n"),
    "utf8",
  );

  await writeRustDesk2Config(tomlPath, {
    serverHost: "desk.medopl.com",
    relayHost: "desk.medopl.com",
    apiServer: "https://desk.medopl.com",
    key: "NEW_PUB_KEY=",
  });

  const st = await stat(tomlPath);
  assert.equal(st.mode & 0o777, 0o600);
  const raw = await readFile(tomlPath, "utf8");
  assert.match(raw, /local_ip_addr = '192\.168\.1\.9'/);
  assert.match(raw, /allow-remote-config-modification = 'Y'/);
  assert.match(raw, /\[ui\]\ntheme = 'dark'/);

  const parsed = await readRustDesk2Config(tomlPath);
  assert.equal(parsed?.rendezvousServer, "desk.medopl.com:21116");
  assert.equal(parsed?.customRendezvousServer, "desk.medopl.com");
  assert.equal(parsed?.relayServer, "desk.medopl.com");
  assert.equal(parsed?.apiServer, "https://desk.medopl.com");
  assert.equal(parsed?.key, "NEW_PUB_KEY=");
  assert.equal(parsed?.verificationMethod, "use-both-passwords");
});

test("configureRustDesk detects admin-privilege refusal despite exit 0 while still applying RustDesk2.toml", async t => {
  const dir = await temporary(t);
  const dataDir = join(dir, "data");
  await mkdir(dataDir, { mode: 0o700 });
  const binPath = join(dir, "admin-refusal-rustdesk");
  await writeFile(
    binPath,
    `#!/bin/sh
if [ "$1" = "--get-id" ]; then
  printf '777888999\\n'
  exit 0
fi
printf 'Installation and administrative privileges required!\\n'
exit 0
`,
    { mode: 0o755 },
  );
  await chmod(binPath, 0o755);

  const res = await configureRustDesk({
    dataDir,
    host: "desk.medopl.com",
    key: "PUBKEY_XYZ",
    password: "SuperSecretPassword99",
    binaryOverride: binPath,
    home: dir,
    platform: "darwin",
  });

  assert.equal(res.cliApplied, false);
  assert.equal(res.passwordApplied, false);
  assert.equal(res.tomlApplied, true);
  assert.equal(res.configApplied, true);
  assert.ok(res.rustdeskConfigPath?.endsWith("RustDesk2.toml"));
  assert.equal(res.warnings.some(w => /administrator privileges/i.test(w)), true);
  assert.equal(res.warnings.join("\n").includes("SuperSecretPassword99"), false);

  const info = await readDesktopInfo({ dataDir, includeSecret: false, binaryOverride: binPath, home: dir, platform: "darwin" });
  assert.equal(info.configApplied, true);
  assert.equal(info.tomlApplied, true);
  assert.equal(info.passwordApplied, false);
  assert.equal(info.serverHost, "desk.medopl.com");
  assert.equal(info.serverKey, "PUBKEY_XYZ");
});

test("autoConfigureRustDesk supports elevatePassword on macOS and short-circuits once applied", async t => {
  const dir = await temporary(t);
  const dataDir = join(dir, "data");
  await mkdir(dataDir, { mode: 0o700 });
  const binPath = join(dir, "admin-refusal-rustdesk");
  await writeFile(
    binPath,
    `#!/bin/sh
if [ "$1" = "--get-id" ]; then
  printf '888999000\\n'
  exit 0
fi
printf 'Installation and administrative privileges required!\\n'
exit 0
`,
    { mode: 0o755 },
  );
  await chmod(binPath, 0o755);

  const pubKey = "ywZMxqwxIDZqwf18QM3L2gb2Xtb6yA83UVpjO7pL52I=";
  const encoded = encodeRustDeskConfig({
    host: "desk.medopl.com",
    relayHost: "desk.medopl.com",
    apiServer: "https://desk.medopl.com",
    key: pubKey,
  });
  const server = createServer((req, res) => {
    if (req.url === "/api/rustdesk/public-config") {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({
        ok: true,
        configured: true,
        host: "desk.medopl.com",
        relay: "desk.medopl.com",
        api_server: "https://desk.medopl.com",
        key: pubKey,
        encoded_config: encoded,
      }));
      return;
    }
    res.writeHead(404);
    res.end();
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  t.after(() => server.close());
  const addr = server.address();
  assert.ok(addr && typeof addr === "object");
  const deskOrigin = `http://127.0.0.1:${addr.port}`;

  let elevateCalls = 0;
  const cancelled = await autoConfigureRustDesk({
    dataDir,
    deskOrigin,
    elevatePassword: true,
    platform: "darwin",
    binaryOverride: binPath,
    home: dir,
    elevateImplementation: async () => {
      elevateCalls++;
      return {
        ok: false,
        cancelled: true,
        warning: "Administrator authorization was cancelled; server config is active via RustDesk2.toml, permanent password remains pending",
      };
    },
  });
  assert.equal(elevateCalls, 1);
  assert.equal(cancelled.tomlApplied, true);
  assert.equal(cancelled.passwordApplied, false);
  assert.equal(cancelled.serverKey, pubKey);
  assert.equal(cancelled.warnings.some(w => /cancelled/i.test(w)), true);

  const applied = await autoConfigureRustDesk({
    dataDir,
    deskOrigin,
    elevatePassword: true,
    platform: "darwin",
    binaryOverride: binPath,
    home: dir,
    elevateImplementation: async ({ password }) => {
      elevateCalls++;
      assert.ok(password.length >= 6);
      return { ok: true };
    },
  });
  assert.equal(elevateCalls, 2);
  assert.equal(applied.tomlApplied, true);
  assert.equal(applied.passwordApplied, true);
  assert.equal(applied.alreadyConfigured, undefined);

  const idempotent = await autoConfigureRustDesk({
    dataDir,
    deskOrigin,
    elevatePassword: true,
    platform: "darwin",
    binaryOverride: binPath,
    home: dir,
    elevateImplementation: async () => {
      elevateCalls++;
      return { ok: true };
    },
  });
  assert.equal(elevateCalls, 2);
  assert.equal(idempotent.alreadyConfigured, true);
  assert.equal(idempotent.passwordApplied, true);
  assert.equal(idempotent.serverKey, pubKey);
});

test("autoConfigureRustDesk discovers public config, optionally installs, and stays idempotent", async t => {
  const dir = await temporary(t);
  const dataDir = join(dir, "data");
  await mkdir(dataDir, { mode: 0o700 });
  const { binPath } = await createFakeRustDeskBinary(dir, "666555444");

  const pubKey = "ywZMxqwxIDZqwf18QM3L2gb2Xtb6yA83UVpjO7pL52I=";
  const encoded = encodeRustDeskConfig({
    host: "desk.medopl.com",
    relayHost: "desk.medopl.com",
    apiServer: "https://desk.medopl.com",
    key: pubKey,
  });

  const server = createServer((req, res) => {
    if (req.url === "/api/rustdesk/public-config") {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({
        ok: true,
        configured: true,
        host: "desk.medopl.com",
        relay: "desk.medopl.com",
        api_server: "https://desk.medopl.com",
        key: pubKey,
        encoded_config: encoded,
      }));
      return;
    }
    res.writeHead(404);
    res.end();
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  t.after(() => server.close());
  const addr = server.address();
  assert.ok(addr && typeof addr === "object");
  const deskOrigin = `http://127.0.0.1:${addr.port}`;

  let binaryInstalled = false;
  let installCalls = 0;
  const prevBin = process.env.OPL_RUSTDESK_BIN;
  const prevHome = process.env.HOME;
  const prevXdg = process.env.XDG_CONFIG_HOME;
  const prevAppData = process.env.APPDATA;
  process.env.OPL_RUSTDESK_BIN = join(dir, "not-yet-installed");
  process.env.HOME = dir;
  process.env.XDG_CONFIG_HOME = join(dir, ".config");
  process.env.APPDATA = join(dir, "AppData", "Roaming");
  t.after(() => {
    if (prevBin === undefined) delete process.env.OPL_RUSTDESK_BIN;
    else process.env.OPL_RUSTDESK_BIN = prevBin;
    if (prevHome === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome;
    if (prevXdg === undefined) delete process.env.XDG_CONFIG_HOME;
    else process.env.XDG_CONFIG_HOME = prevXdg;
    if (prevAppData === undefined) delete process.env.APPDATA;
    else process.env.APPDATA = prevAppData;
  });

  const first = await autoConfigureRustDesk({
    dataDir,
    deskOrigin,
    installIfMissing: true,
    home: dir,
    installImplementation: async () => {
      installCalls++;
      binaryInstalled = true;
      process.env.OPL_RUSTDESK_BIN = binPath;
      return { installed: true };
    },
  });
  assert.equal(installCalls, 1);
  assert.equal(binaryInstalled, true);
  assert.equal(first.installed, true);
  assert.equal(first.deviceId, "666555444");
  assert.equal(first.tomlApplied, true);
  assert.equal(first.configApplied, true);

  const second = await autoConfigureRustDesk({
    dataDir,
    deskOrigin,
    installIfMissing: true,
    home: dir,
  });
  assert.equal(installCalls, 1);
  assert.equal(second.alreadyConfigured, true);
  assert.equal(second.installed, false);

  // Also verify Noise loopback configureDesktop works even when no harnesses are enabled
  const router = new MultiHarnessRouter([new MinimalHarness()], dir, []);
  const companion = await createLinkCompanion({ hostCore: router, dataDir, internet, hostName: "m5-pro", deskOrigin });
  const loop = new LinkLoopback({ context: peer, handle: (...args) => companion.handle(...args) });
  t.after(async () => {
    loop.closeAll();
    await companion.close();
  });
  const pairing = await companion.createPairing();
  const claim = await http(loop, "POST", "/claim", { code: pairing.code, deviceName: "Test phone" });
  const token = claim.json.token as string;
  const bootstrap = await http(loop, "GET", "/bootstrap", undefined, token);
  assert.ok(bootstrap.json.capabilities.includes("desktopAutoConfigure"));
  assert.ok(bootstrap.json.capabilities.includes("configureDesktop"));

  const rpcRes = await http(loop, "POST", "/invoke", {
    method: "configureDesktop",
    requestId: "req_configure_desktop_01",
    payload: { installIfMissing: true },
  }, token);
  assert.equal(rpcRes.status, 200);
  assert.equal(rpcRes.json.result.configured, true);
  assert.equal(rpcRes.json.result.info.deviceId, "666555444");
  assert.equal(rpcRes.json.result.info.configApplied, true);
  assert.equal(typeof rpcRes.json.result.info.linkHostId, "string");
  assert.ok(rpcRes.json.result.info.linkHostId.length > 0);
  assert.equal(typeof rpcRes.json.result.info.crossdesk?.installed, "boolean");
});

test("configureCrossDesk and readCrossDeskStatus configure config.ini while preserving existing self-hosted server by default", async t => {
  const dir = await temporary(t);
  const dataDir = join(dir, "data");
  await mkdir(dataDir, { mode: 0o700 });
  const fakeCrossDesk = join(dir, "CrossDesk");
  await writeFile(fakeCrossDesk, "#!/bin/sh\nexit 0\n", { mode: 0o755 });

  // Initial configuration writes desk.medopl.com:443
  const initial = await configureCrossDesk({
    dataDir,
    deviceId: "504739572",
    platform: "darwin",
    home: dir,
    binaryOverride: fakeCrossDesk,
  });
  assert.equal(initial.configured, true);
  assert.equal(initial.preservedExistingHost, undefined);
  assert.equal(initial.serverHost, "desk.medopl.com");
  assert.equal(initial.serverPort, 443);
  assert.equal(initial.deviceId, "504739572");

  const status = await readCrossDeskStatus({ dataDir, platform: "darwin", home: dir, binaryOverride: fakeCrossDesk });
  assert.equal(status.installed, true);
  assert.equal(status.selfHosted, true);
  assert.equal(status.serverHost, "desk.medopl.com");
  assert.equal(status.serverPort, 443);
  assert.equal(status.deviceId, "504739572");

  // Simulate legacy crossdesk.medopl.com INI while preserving unrelated keys
  await writeFile(
    status.configPath!,
    "\uFEFF[Settings]\nlanguage = 10\nenable_self_hosted = true\nsignal_server_host = crossdesk.medopl.com\nsignal_server_port = 443\n",
    "utf8",
  );
  const preserved = await configureCrossDesk({
    dataDir,
    serverHost: "desk.medopl.com",
    platform: "darwin",
    home: dir,
    binaryOverride: fakeCrossDesk,
  });
  assert.equal(preserved.preservedExistingHost, true);
  assert.equal(preserved.serverHost, "crossdesk.medopl.com");
  assert.equal(preserved.warnings.some(w => /Preserved existing CrossDesk self-hosted server/i.test(w)), true);

  const forced = await configureCrossDesk({
    dataDir,
    serverHost: "desk.medopl.com",
    forceHost: true,
    platform: "darwin",
    home: dir,
    binaryOverride: fakeCrossDesk,
  });
  assert.equal(forced.preservedExistingHost, undefined);
  assert.equal(forced.serverHost, "desk.medopl.com");
  const updatedIni = await readFile(status.configPath!, "utf8");
  assert.match(updatedIni, /language = 10/);
  assert.match(updatedIni, /signal_server_host = desk\.medopl\.com/);
});

test("configureRustDesk preserves stored CrossDesk sidecar metadata and password", async t => {
  const dir = await temporary(t);
  const dataDir = join(dir, "data");
  await mkdir(dataDir, { mode: 0o700 });
  const { binPath } = await createFakeRustDeskBinary(dir, "998877665");

  const { saveCrossDeskState, readCrossDeskState } = await import("../dist/desktop.js");
  await saveCrossDeskState(dataDir, {
    linkHostId: "link-host-preserve-01",
    crossdeskDeviceId: "504739572",
    crossdeskPassword: "Cd34Ef",
    crossdeskSidecarMode: "embedded",
  });

  await configureRustDesk({
    dataDir,
    host: "desk.medopl.com",
    key: "ywZMxqwxIDZqwf18QM3L2gb2Xtb6yA83UVpjO7pL52I=",
    password: "RustDeskPassword1!",
    platform: "darwin",
    home: dir,
    binaryOverride: binPath,
  });

  const preserved = await readCrossDeskState(dataDir);
  assert.equal(preserved.linkHostId, "link-host-preserve-01");
  assert.equal(preserved.deviceId, "504739572");
  assert.equal(preserved.password, "Cd34Ef");
  assert.equal(preserved.mode, "embedded");
});

test("readLocalFleetNodeMetadata, issueDeskSyncToken, and syncDesktopPersistent reuse 0600 deskSyncToken and recover on 401", async t => {
  const dir = await temporary(t);
  const homeDir = join(dir, "home");
  const dataDir = join(dir, "link-host");
  await mkdir(join(homeDir, ".config", "opl-fleet"), { recursive: true });
  await writeFile(
    join(homeDir, ".config", "opl-fleet", "node.json"),
    JSON.stringify({ fleet_node_id: "gaofeng-workstation", site: "home", hardware_summary: "RTX 4090 · Windows" }),
  );

  const meta = await readLocalFleetNodeMetadata({ home: homeDir, env: {} });
  assert.equal(meta.fleetNodeId, "gaofeng-workstation");
  assert.equal(meta.site, "home");
  assert.equal(meta.hardwareSummary, "RTX 4090 · Windows");

  const calls: Array<{ url: string; auth?: string; body: any }> = [];
  let rejectSyncToken = false;
  let tokenCounter = 0;
  const server = createServer(async (req, res) => {
    const chunks: Buffer[] = [];
    for await (const c of req) chunks.push(c);
    const body = chunks.length ? JSON.parse(Buffer.concat(chunks).toString("utf8")) : undefined;
    calls.push({ url: req.url ?? "", auth: req.headers.authorization, body });
    res.setHeader("content-type", "application/json");
    if (req.url === "/api/devices/issue-sync-token") {
      tokenCounter += 1;
      res.end(JSON.stringify({ ok: true, sync_token: `rdtk_persistent_${tokenCounter}`, expires_in: 30 * 86400 }));
      return;
    }
    if (req.url === "/api/devices/sync-link-host") {
      if (rejectSyncToken && req.headers.authorization === "Bearer rdtk_persistent_1") {
        res.statusCode = 401;
        res.end(JSON.stringify({ detail: "expired" }));
        return;
      }
      res.end(JSON.stringify({ ok: true, matched: true, device_id: "772590003" }));
      return;
    }
    res.statusCode = 404;
    res.end("{}");
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise<void>(resolve => server.close(() => resolve())));
  const addr = server.address();
  const deskOrigin = `http://127.0.0.1:${typeof addr === "object" && addr ? addr.port : 0}`;

  // 1. Initial sync with short-lived grant exchanges for rdtk_persistent_1 and sends Fleet metadata
  const first = await syncDesktopPersistent({
    dataDir,
    deskOrigin,
    grantToken: "grant-jwt-1",
    linkHostId: "lh-ws-1",
    crossdeskId: "772590003",
    crossdeskPassword: "Secret12",
    home: homeDir,
    env: {},
  });
  assert.equal(first.synced, true);
  assert.equal(first.issuedSyncToken, true);
  assert.equal(first.usedStoredSyncToken, true);
  assert.equal(first.fleetNodeId, "gaofeng-workstation");
  assert.equal(first.site, "home");
  assert.equal(calls[0]?.url, "/api/devices/issue-sync-token");
  assert.equal(calls[1]?.auth, "Bearer rdtk_persistent_1");
  assert.equal(calls[1]?.body.fleet_node_id, "gaofeng-workstation");
  assert.equal(calls[1]?.body.site, "home");

  // Save CrossDesk state afterward -> must preserve deskSyncToken inside 0600 desktop.json
  await saveCrossDeskState(dataDir, { crossdeskDeviceId: "772590003", crossdeskPassword: "Secret12" });
  const storedAfterSave = await readDeskSyncToken(dataDir);
  assert.equal(storedAfterSave?.token, "rdtk_persistent_1");
  const mode = (await stat(join(dataDir, DESKTOP_STATE_FILE))).mode & 0o777;
  assert.equal(mode, 0o600);

  // 2. Subsequent sync without grantToken reuses stored rdtk_persistent_1
  const second = await syncDesktopPersistent({
    dataDir,
    deskOrigin,
    linkHostId: "lh-ws-1",
    crossdeskId: "772590003",
    crossdeskPassword: "Secret12",
    home: homeDir,
    env: {},
  });
  assert.equal(second.synced, true);
  assert.equal(second.usedStoredSyncToken, true);
  assert.equal(second.issuedSyncToken, false);
  assert.equal(calls.length, 3);
  assert.equal(calls[2]?.auth, "Bearer rdtk_persistent_1");

  // 3. Stale stored token triggers 401 -> clears and re-issues rdtk_persistent_2 when grant is provided
  rejectSyncToken = true;
  const recovered = await syncDesktopPersistent({
    dataDir,
    deskOrigin,
    grantToken: "grant-jwt-2",
    linkHostId: "lh-ws-1",
    crossdeskId: "772590003",
    crossdeskPassword: "Secret12",
    home: homeDir,
    env: {},
  });
  assert.equal(recovered.synced, true);
  assert.equal(recovered.issuedSyncToken, true);
  assert.equal((await readDeskSyncToken(dataDir))?.token, "rdtk_persistent_2");

  // 4. Smoke test CLI `desktop sync-desk` without printing secret tokens/passwords
  const cliRes = await run(process.execPath, [cliPath, "desktop", "sync-desk", "--desk-origin", deskOrigin, "--data-dir", dataDir, "--json"], {
    env: { ...process.env, HOME: homeDir, OPL_FLEET_NODE_ID: "gaofeng-workstation", OPL_FLEET_SITE: "home" },
  });
  assert.ok(!cliRes.stdout.includes("rdtk_persistent"), "Must not print sync token");
  assert.ok(!cliRes.stdout.includes("Secret12"), "Must not print CrossDesk password");
  const parsedCli = JSON.parse(cliRes.stdout) as { synced: boolean; crossdeskId: string };
  assert.equal(parsedCli.synced, true);
  assert.equal(parsedCli.crossdeskId, "772590003");
});
