import assert from "node:assert/strict";
import { execFile, spawn } from "node:child_process";
import { once } from "node:events";
import { chmod, cp, mkdir, readFile, realpath, stat, symlink, writeFile } from "node:fs/promises";
import { createServer } from "node:net";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { DEFAULT_HOST_CONFIG, saveHostConfig } from "../dist/config.js";
import { invokeControl, invokePrivateSocket } from "../dist/control.js";
import { temporary } from "./helpers.ts";

const run = promisify(execFile);
const cli = fileURLToPath(new URL("../dist/cli.js", import.meta.url));

test("compiled daemon exposes owner-only IPC and a loopback pairing lifecycle", { timeout: 10_000 }, async t => {
  const directory = await temporary(t);
  const probe = createServer();
  await new Promise<void>(resolve => probe.listen(0, "127.0.0.1", resolve));
  const address = probe.address();
  assert.ok(address && typeof address === "object");
  const port = address.port;
  await new Promise<void>(resolve => probe.close(() => resolve()));

  const args = ["start", "--data-dir", directory, "--harnesses", "antigravity-desktop", "--local-only", "--direct-port", String(port)];
  const options = { cwd: directory, env: { ...process.env, ANTIGRAVITY_HOME: directory }, timeout: 5000 };
  const daemon = spawn(process.execPath, [cli, ...args], options);
  const exit = once(daemon, "close");
  t.after(async () => {
    if (daemon.exitCode === null && daemon.signalCode === null) daemon.kill();
    await exit;
  });
  daemon.stderr.resume();
  await Promise.race([
    once(daemon.stdout, "data"),
    exit.then(([code]) => { throw new Error("Host stopped before starting: " + code); })
  ]);
  async function command(...args: string[]) {
    const result = await run(process.execPath, [cli, ...args, "--data-dir", directory, "--json"], options);
    return JSON.parse(result.stdout);
  }
  const socket = await stat(join(directory, "control.sock"));
  assert.ok(socket.isSocket());
  assert.equal(socket.mode & 0o777, 0o600);
  const status = await command("status", "--live");
  assert.equal(status.running, true);
  assert.equal(status.appVersion, null);
  assert.equal(status.appBuild, null);
  assert.equal(status.relay.status, "disabled");
  assert.equal(status.relay.enabled, false);
  assert.equal(status.remoteEnabled, false);
  assert.deepEqual(status.powerGuard, { active: false, activeLeases: 0 });
  assert.deepEqual(status.harnesses.filter(item => item.enabled).map(item => item.id), ["antigravity-desktop"]);
  await assert.rejects(run(process.execPath, [cli, ...args], options), /already owns this data directory/);

  const pairing = await command("pair");
  const endpoint = new URL(pairing.endpoint);
  assert.equal(endpoint.hostname, "127.0.0.1");
  const response = await fetch(new URL("/api/link/claim", endpoint), { method: "POST", body: JSON.stringify({ code: pairing.code, deviceName: "Fixture phone" }) });
  assert.equal(response.status, 200);
  const claim = await response.json();
  const before = await command("devices");
  assert.equal(before.devices[0].id, claim.device.id);
  assert.equal(before.devices[0].tokenHash, undefined);
  await command("revoke", claim.device.id);
  assert.equal((await command("devices")).devices.length, 0);
  const bootstrap = await fetch(new URL("/api/link/bootstrap", endpoint), { headers: { authorization: "Bearer " + claim.token } });
  assert.equal(bootstrap.status, 401);
  await bootstrap.body?.cancel();
  daemon.kill();
  assert.deepEqual(await exit, [0, null]);
  const offline = await command("status");
  assert.equal(offline.running, false);
  assert.equal(offline.appVersion, null);
  assert.equal(offline.appBuild, null);
});

test("bundled status keeps the running version after the app files are replaced", { timeout: 10_000 }, async t => {
  const directory = await temporary(t);
  const bundle = join(directory, "host");
  const dataDir = join(directory, "data");
  await mkdir(bundle);
  await cp(new URL("../dist", import.meta.url), join(bundle, "dist"), { recursive: true });
  await symlink(fileURLToPath(new URL("../node_modules", import.meta.url)), join(bundle, "node_modules"), "dir");
  await writeFile(join(bundle, "package.json"), JSON.stringify({ type: "module" }));
  const buildInfo = join(bundle, "build-info.json");
  await writeFile(buildInfo, JSON.stringify({ appVersion: "0.2.0", appBuild: "2" }));
  const bundledCLI = join(bundle, "dist", "cli.js");
  const args = ["--data-dir", dataDir, "--harnesses=", "--local-only"];
  const daemon = spawn(process.execPath, [bundledCLI, "start", ...args], { cwd: directory });
  const exit = once(daemon, "close");
  t.after(async () => {
    if (daemon.exitCode === null && daemon.signalCode === null) daemon.kill();
    await exit;
  });
  daemon.stderr.resume();
  await Promise.race([
    once(daemon.stdout, "data"),
    exit.then(([code]) => { throw new Error("Host stopped before starting: " + code); })
  ]);
  await writeFile(buildInfo, JSON.stringify({ appVersion: "0.2.1", appBuild: "3" }));
  const ipc = await invokeControl(dataDir, { command: "status" });
  assert.equal(ipc.appVersion, "0.2.0");
  assert.equal(ipc.appBuild, "2");
  const status = async () => JSON.parse((await run(process.execPath, [bundledCLI, "status", ...args, "--json"])).stdout);
  const live = await status();
  assert.equal(live.appVersion, "0.2.0");
  assert.equal(live.appBuild, "2");
  await invokeControl(dataDir, { command: "shutdown" });
  assert.deepEqual(await exit, [0, null]);
  const offline = await status();
  assert.equal(offline.running, false);
  assert.equal(offline.appVersion, "0.2.1");
  assert.equal(offline.appBuild, "3");
});

test("compiled daemon persists settings, coordinates both apps, and shuts down after replying", { timeout: 15_000 }, async t => {
  const directory = await realpath(await temporary(t));
  await saveHostConfig(directory, { ...DEFAULT_HOST_CONFIG, relayOrigin: "https://relay.example.test",
    enabledHarnesses: [], remoteEnabled: false, accountEmail: "host@example.test" });
  const args = ["start", "--data-dir", directory, "--relay", "https://override.example.test"];
  const options = { cwd: directory, env: { ...process.env, OPL_LINK_HOST_NAME: "Fixture Mac", ANTIGRAVITY_HOME: directory }, timeout: 5000 };
  const daemon = spawn(process.execPath, [cli, ...args], options);
  const exit = once(daemon, "close");
  t.after(async () => {
    if (daemon.exitCode === null && daemon.signalCode === null) daemon.kill();
    await exit;
  });
  daemon.stderr.resume();
  await Promise.race([once(daemon.stdout, "data"), exit.then(([code]) => { throw new Error("Host stopped before starting: " + code); })]);
  const ipc = (command: string, data = {}) => invokeControl(directory, { command, ...data });
  const status = await ipc("status");
  assert.equal(status.pid, daemon.pid);
  assert.equal(status.running && status.ready, true);
  assert.equal(status.hostName, "Fixture Mac");
  assert.deepEqual(status.relay, { origin: "https://override.example.test", status: "disabled", enabled: false });
  assert.equal(status.account.email, "h***@example.test");
  assert.equal(status.account.signedIn, false);
  assert.deepEqual(status.devices, []);
  assert.equal(status.pairedDevices, 0);
  assert.equal(status.harnesses.length, 4);
  assert.equal(status.harnesses.every(item => !item.enabled && !item.online), true);
  assert.equal(typeof (await ipc("serviceAction", { action: "status" })).installed, "boolean");
  await assert.rejects(ipc("serviceAction", { action: "unknown" }), { code: "invalid_link_control" });
  assert.deepEqual(await ipc("enableRemote"), { remoteEnabled: true,
    relay: { origin: "https://override.example.test", status: "account_required", reasonCode: "link_account_required", enabled: true } });
  assert.equal((await ipc("disableRemote")).relay.enabled, false);
  assert.equal((await ipc("status")).pid, daemon.pid);
  assert.equal((await ipc("reconnectRemote")).relay.enabled, true);
  assert.equal((await ipc("status")).remoteEnabled, true);
  assert.deepEqual(await ipc("authorizeAccount", { mode: "sign_out" }), { status: "signed_out" });
  assert.equal((await ipc("status")).account.email, undefined);
  await assert.rejects(ipc("setHarnesses", { harnesses: "codex" }), { code: "invalid_link_harness" });
  await assert.rejects(ipc("setHarnesses", { harnesses: ["unknown"] }), { code: "invalid_link_harness" });
  assert.deepEqual((await ipc("setHarnesses", { harnesses: ["antigravity-desktop", "antigravity-desktop"] })).enabledHarnesses,
    ["antigravity-desktop"]);
  assert.deepEqual((await ipc("setHarnesses", { harnesses: [] })).enabledHarnesses, []);
  assert.equal((await ipc("setPreferences", { singleIconCooperation: false })).config.singleIconCooperation, false);
  assert.equal((await ipc("menubarHeartbeat", { pid: process.pid, hidden: true })).oplApp.connected, false);

  const bridgeSocket = join(directory, "opl-app-bridge.sock");
  const forwarded: unknown[] = [];
  const bridge = createServer(socket => {
    let input = "";
    socket.setEncoding("utf8");
    socket.on("data", chunk => {
      input += chunk;
      if (!input.endsWith("\n")) return;
      forwarded.push(JSON.parse(input));
      socket.end(JSON.stringify({ ok: true, value: { delivered: true } }));
    });
  });
  await new Promise<void>(resolve => bridge.listen(bridgeSocket, resolve));
  t.after(() => new Promise<void>(resolve => bridge.close(() => resolve())));
  await chmod(bridgeSocket, 0o600);
  await assert.rejects(ipc("oplAppHeartbeat", { pid: process.pid, bridgeSocket: directory }), { code: "link_opl_app_bridge_invalid" });
  const recentThreads = [
    { id: "thread-a", name: "Recent task", status: "running" },
    { id: "thread-b", title: "Another task" },
    { id: "thread-c", title: "Full title", name: "Short name", status: "done" },
    { id: "01a243ec-eef7-75e0-940d-37eb60e01e97", title: "01a243ec-eef7-75e0-940d-37eb60e01e97", preview: "<USER_REQUEST>\n菜单显示对话名称\n</USER_REQUEST>", workspace: "/Users/example/opl-link", status: "active" }
  ];
  const app = await ipc("oplAppHeartbeat", { pid: process.pid, runningCount: 1, windowVisible: true, recentThreads, bridgeSocket });
  assert.deepEqual(app.menuBar, { active: true, singleIconCooperation: false, hidden: true, pid: process.pid });
  const active = await ipc("status");
  assert.deepEqual(active.oplApp, { connected: true, runningCount: 1, windowVisible: true, pid: process.pid,
    recentThreads: [
      { ...recentThreads[0], title: "Recent task" },
      { ...recentThreads[1], name: "Another task" },
      recentThreads[2],
      { id: "01a243ec-eef7-75e0-940d-37eb60e01e97", title: "菜单显示对话名称", name: "菜单显示对话名称", workspace: "/Users/example/opl-link", status: "active" }
    ] });
  assert.deepEqual((await ipc("menubarHeartbeat", { pid: process.pid, singleIconCooperation: true })).oplApp, active.oplApp);
  assert.deepEqual(await ipc("oplAppAction", { action: "openThread", threadId: "thread-a", ignored: "discard" }), { delivered: true });
  assert.deepEqual(await ipc("oplAppAction", { action: "showWindow" }), { delivered: true });
  assert.deepEqual(forwarded, [{ action: "openThread", threadId: "thread-a" }, { action: "showWindow" }]);
  await assert.rejects(ipc("oplAppAction", { action: "unknown" }), { code: "invalid_link_control" });
  const alias = join(directory, "socket-alias");
  await symlink(bridgeSocket, alias);
  await assert.rejects(invokePrivateSocket(alias, {}), { code: "link_control_socket_invalid", httpStatus: 503 });
  await chmod(bridgeSocket, 0o640);
  await assert.rejects(ipc("oplAppAction", { action: "showWindow" }), { code: "link_control_socket_invalid", httpStatus: 503 });
  assert.deepEqual(await ipc("oplAppDisconnect"), { ok: true });
  assert.equal((await ipc("status")).oplApp.connected, false);
  await assert.rejects(ipc("oplAppAction", { action: "showWindow" }), { code: "link_opl_app_offline", httpStatus: 503 });
  assert.deepEqual(await ipc("shutdown"), { ok: true, stopping: true });
  assert.deepEqual(await exit, [0, null]);
  const saved = JSON.parse(await readFile(join(directory, "config.json"), "utf8"));
  assert.deepEqual(saved, { ...DEFAULT_HOST_CONFIG, remoteEnabled: true, enabledHarnesses: [],
    relayOrigin: "https://relay.example.test", singleIconCooperation: false });
  const output = await run(process.execPath, [cli, "status", "--data-dir", directory, "--json"], options);
  const offline = JSON.parse(output.stdout);
  assert.equal(offline.running, false);
  assert.equal(offline.remoteEnabled, true);
  assert.equal(offline.relay.status, "stopped");
  assert.deepEqual(offline.config, saved);
  assert.deepEqual(offline.devices, []);
  assert.equal(typeof offline.service.active, "boolean");
});

