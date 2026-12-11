import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { once } from "node:events";
import { readFile, stat, writeFile } from "node:fs/promises";
import { createServer as https } from "node:https";
import { join } from "node:path";
import test from "node:test";
import { getCACertificates, setDefaultCACertificates } from "node:tls";
import { WebSocketServer } from "ws";
import { mkdir } from "node:fs/promises";
import { authorizeLinkHost, CREDENTIAL_FILE, createLinkInternet, LINK_SERVICE_ORIGIN, loginGatewayForHost, relayOrigin, reuseLocalGatewayOrOplForHost } from "../dist/internet.js";
import { findOplBinary } from "../dist/runtime.js";
import { remoteRtc } from "../dist/vendor.js";
import { mockBinary, temporary } from "./helpers.ts";

test("Framework authorization uses private-file output and the expected identity request", async t => {
  const directory = await temporary(t);
  const fixture = await mockBinary(directory, "opl", [
    'const fs=require("node:fs");',
    'const args=process.argv.slice(2);',
    'if(args.slice(0,5).join(" ")!=="connect gateway authorize-companion --request-stdin --credential-file" || args[6]!=="--json") process.exit(1);',
    'const request=JSON.parse(fs.readFileSync(0,"utf8"));',
    'if(request.service!=="opl_link" || request.device.role!=="host" || !request.device.identityKey) process.exit(2);',
    'if ((fs.statSync(require("node:path").dirname(args[5])).mode&511)!==448) process.exit(3);',
    'fs.writeFileSync(args[5], JSON.stringify({ fixture: request.device.deviceId }), {flag:"wx", mode:384});'
  ].join("\n"));
  const result = await authorizeLinkHost({ deviceId: "fixture-id", name: "Fixture", publicKey: "fixture-key" },
    { ...process.env, OPL_LINK_OPL_BIN: fixture });
  assert.deepEqual(result, { fixture: "fixture-id" });
});

test("findOplBinary discovers OPL CLI in Framework runtime directories when omitted from PATH", async t => {
  const home = await temporary(t);
  const binDir = join(home, ".opl", "one-person-lab", "bin");
  await mkdir(binDir, { recursive: true });
  const fixture = await mockBinary(binDir, "opl", "process.exit(0);");
  const found = await findOplBinary({ PATH: "/usr/bin:/bin", HOME: home }, home, "darwin");
  assert.equal(found, fixture);
  assert.equal(await findOplBinary({ PATH: "" }), undefined);
});

test("authorizeLinkHost distinguishes auth errors from transient companion/daemon failures", async t => {
  const directory = await temporary(t);
  const transientFixture = await mockBinary(directory, "opl", [
    'process.stdout.write(JSON.stringify({ ok: false, code: 1, error: { code: "PROVIDER_INVOCATION_FAILED", reason_code: "companion_service_unavailable", message: "try later" } }));',
    'process.exit(1);'
  ].join("\n"));
  await assert.rejects(
    authorizeLinkHost({ deviceId: "fixture-id", name: "Fixture", publicKey: "fixture-key" },
      { ...process.env, OPL_LINK_OPL_BIN: transientFixture }),
    { code: "link_authorization_unavailable", httpStatus: 503 }
  );

  const authFixture = await mockBinary(directory, "opl", [
    'process.stdout.write(JSON.stringify({ ok: false, code: 1, error: { code: "PROVIDER_INVOCATION_FAILED", reason_code: "reauth_required", message: "sign in" } }));',
    'process.exit(1);'
  ].join("\n"));
  await assert.rejects(
    authorizeLinkHost({ deviceId: "fixture-id", name: "Fixture", publicKey: "fixture-key" },
      { ...process.env, OPL_LINK_OPL_BIN: authFixture }),
    { code: "link_account_required", httpStatus: 401 }
  );
});

test("Relay credentials stay bound to the requested identity, private directory and HTTPS origin", async t => {
  const directory = await temporary(t);
  assert.throws(() => relayOrigin("http://relay.example"), { code: "invalid_link_relay" });
  assert.throws(() => relayOrigin("https://relay.example/base"), { code: "invalid_link_relay" });
  await writeFile(join(directory, CREDENTIAL_FILE), JSON.stringify({
    schema: "opl_link_remote_credentials.v1", serverUrl: "https://wrong.example", role: "host",
    accountScope: randomBytes(32).toString("base64url"), deviceId: "another-device", identityKey: "different"
  }), { mode: 0o600 });
  let attempted = false;
  const internet = await createLinkInternet({ dataDir: directory, origin: "https://relay.example", hostName: "Fixture",
    handle: async () => {}, fetchImplementation: async () => { attempted = true; throw Error("unexpected network"); } });
  t.after(() => internet.close());
  await internet.start();
  assert.deepEqual(internet.status(), { status: "error", reasonCode: "link_credentials_invalid", enabled: true });
  assert.equal(internet.isRemoteAccessEnabled(), false);
  assert.equal(attempted, false);
  const key = join(directory, "remote", "device.key");
  assert.equal((await stat(key)).mode & 0o777, 0o600);
  assert.ok((await readFile(key)).length > 0);
  const rtc = await remoteRtc();
  const factory = await rtc.loadNodeRtcFactory({ routeTargets: [] });
  assert.equal(typeof factory?.create, "function");
});

const identity = { deviceId: "host-device", publicKey: "host-public-key", name: "Fixture" };
const profile = { id: 42, email: "fixture@example.test", status: "active" };
const gatewayToken = "gateway-access-token";
const grantToken = "relay-enrollment-grant";
const tokens = () => ({ accessToken: "relay-access-token", refreshToken: "relay-refresh-token",
  accessTokenExpiresAt: Date.now() + 60_000, refreshTokenExpiresAt: Date.now() + 120_000 });
const accountScope = randomBytes(32).toString("base64url");

function gatewayFixture({ origin = LINK_SERVICE_ORIGIN, fallback = false, grantStatus, grantError = false,
  actor = "42", grantOrigin = origin, registerOrigin = origin,
  registerScope = accountScope, redirect = false, inactive = false, expired = false } = {} as {
  origin?: string; fallback?: boolean; grantStatus?: number; grantError?: boolean; actor?: string;
  grantOrigin?: string; registerOrigin?: string; registerScope?: string; redirect?: boolean; inactive?: boolean; expired?: boolean;
}) {
  const calls: string[] = [];
  const issued = tokens();
  const authorization = (init?: RequestInit) => new Headers(init?.headers).get("authorization");
  const login = (init?: RequestInit) => JSON.parse(String(init?.body));
  const fetchImplementation: typeof fetch = async (input, init) => {
    const url = String(input);
    calls.push(url);
    assert.equal(init?.redirect, "error");
    switch (url) {
      case "https://gateway.medopl.com/api/v1/auth/login":
        assert.equal(init?.method, "POST");
        assert.deepEqual(login(init), { email: "fixture@example.test", password: "fixture password" });
        assert.equal(authorization(init), null);
        if (redirect) return Response.redirect("https://outside.example.test");
        return Response.json({ code: 0, data: { requires_2fa: true, temp_token: "verification-token" } });
      case "https://gateway.medopl.com/api/v1/auth/login/2fa":
        assert.deepEqual(login(init), { temp_token: "verification-token", totp_code: "012345" });
        return Response.json({ code: 0, data: { access_token: gatewayToken } });
      case "https://gateway.medopl.com/api/v1/auth/me":
        assert.equal(init?.method, "GET");
        assert.equal(authorization(init), "Bearer " + gatewayToken);
        return Response.json({ code: 0, data: { ...profile, status: inactive ? "blocked" : "active" } });
      case "https://cloud.medopl.com/api/v2/client/service-grant":
        assert.equal(authorization(init), "Bearer " + gatewayToken);
        assert.deepEqual(login(init), { service: "link_relay", scope: "device:enroll" });
        if (grantError) throw new Error("timeout");
        if (grantStatus !== undefined) return Response.json({ error: "unavailable" }, { status: grantStatus });
        return fallback ? Response.json({ error: "unknown_service" }, { status: 404 }) :
          Response.json({ service: "link_relay", enabled: true, actor_id: actor, origin: grantOrigin, grant_token: grantToken });
      case origin + "/api/v1/devices/register":
        assert.equal(authorization(init), "Bearer " + (fallback || grantError || (grantStatus !== undefined && (grantStatus === 404 || grantStatus >= 500)) ? gatewayToken : grantToken));
        assert.deepEqual(login(init), { v: 1, device: { deviceId: identity.deviceId, name: identity.name, role: "host",
          identityKey: identity.publicKey, platform: process.platform, clientVersion: "0.1.0" } });
        return Response.json({ ...issued, ...(expired ? { accessTokenExpiresAt: Date.now() - 1 } : {}),
          accountScope: registerScope, serverUrl: registerOrigin });
      default: assert.fail("Unexpected endpoint");
    }
  };
  return { calls, fetchImplementation, issued };
}

test("Gateway login handles two-factor verification and returns only bound Relay credentials", async () => {
  const origin = "https://relay.example.test";
  const { calls, fetchImplementation, issued } = gatewayFixture({ origin });
  const result = await loginGatewayForHost({ email: " fixture@example.test ", password: "fixture password", identity,
    relayOrigin: origin + "/", fetchImplementation });
  assert.deepEqual(result, { status: "verification_required", tempToken: "verification-token" });
  assert.equal(calls.length, 1);
  const enrolled = await loginGatewayForHost({ tempToken: result.tempToken, totpCode: "012345", identity, relayOrigin: origin, fetchImplementation });
  assert.deepEqual(enrolled, { status: "signed_in", email: profile.email, credentials: {
    schema: "opl_link_remote_credentials.v1", role: "host", accountScope, serverUrl: origin,
    deviceId: identity.deviceId, identityKey: identity.publicKey, ...issued
  } });
  assert.equal(calls.length, 5);
});

test("Peer Gateway SSO token reuse and includeGatewaySession return synchronized Link enrollment", async () => {
  const origin = "https://relay.example.test";
  const { calls, fetchImplementation, issued } = gatewayFixture({ origin });
  const reused = await reuseLocalGatewayOrOplForHost({
    accessToken: gatewayToken,
    identity,
    relayOrigin: origin,
    fetchImplementation,
  });
  assert.deepEqual(reused, {
    status: "signed_in",
    email: profile.email,
    credentials: {
      schema: "opl_link_remote_credentials.v1",
      role: "host",
      accountScope,
      serverUrl: origin,
      deviceId: identity.deviceId,
      identityKey: identity.publicKey,
      ...issued,
    },
  });
  assert.equal(calls.length, 3);

  const withGatewaySession = await loginGatewayForHost({
    tempToken: "verification-token",
    totpCode: "012345",
    identity,
    relayOrigin: origin,
    fetchImplementation,
    includeGatewaySession: true,
  });
  assert.equal(withGatewaySession.status, "signed_in");
  assert.equal("gatewayAccessToken" in withGatewaySession && withGatewaySession.gatewayAccessToken, gatewayToken);
});

test("Gateway login supports legacy, 5xx and timeout fallback and rejects explicit denial or invalid responses", async () => {
  const verify = (fixture: ReturnType<typeof gatewayFixture>) => loginGatewayForHost({ tempToken: "verification-token",
    totpCode: "012345", identity, fetchImplementation: fixture.fetchImplementation });
  assert.equal((await verify(gatewayFixture({ fallback: true }))).status, "signed_in");
  assert.equal((await verify(gatewayFixture({ grantStatus: 503 }))).status, "signed_in");
  assert.equal((await verify(gatewayFixture({ grantError: true }))).status, "signed_in");
  await assert.rejects(verify(gatewayFixture({ grantStatus: 403 })), { code: "link_service_not_entitled", httpStatus: 403 });
  for (const options of [{ actor: "43" }, { grantOrigin: "https://elsewhere.example" }]) {
    const fixture = gatewayFixture(options);
    await assert.rejects(verify(fixture), { code: "link_service_not_entitled", httpStatus: 403 });
    assert.equal(fixture.calls.length, 3);
  }
  await assert.rejects(verify(gatewayFixture({ inactive: true })), { code: "link_account_required" });
  for (const options of [{ registerOrigin: "https://elsewhere.example" }, { registerScope: "invalid" }, { expired: true }]) {
    await assert.rejects(verify(gatewayFixture(options)), { code: "link_auth_invalid" });
  }
  const fixture = gatewayFixture({ redirect: true });
  await assert.rejects(loginGatewayForHost({ email: profile.email, password: "fixture password", identity,
    fetchImplementation: fixture.fetchImplementation }), { code: "link_auth_invalid" });
  assert.equal(fixture.calls.length, 1);
});

test("Relay settings enable and disable without stopping the Host and sign-out removes only credentials", async t => {
  const directory = await temporary(t);
  let autoAuthorizations = 0;
  const options = { dataDir: directory, handle: async () => {}, enabled: false, origin: "https://127.0.0.1:1",
    env: { PATH: "" }, authorize: async () => { autoAuthorizations++; } };
  const internet = await createLinkInternet(options);
  t.after(() => internet.close());
  await internet.start();
  assert.deepEqual(internet.status(), { status: "disabled", enabled: false });
  await internet.reconnect();
  assert.equal(internet.isEnabled(), false);
  await internet.enable();
  const accountRequired = { status: "account_required", reasonCode: "link_account_required", enabled: true };
  assert.deepEqual(internet.status(), accountRequired);
  await internet.disable();
  assert.deepEqual(internet.status(), { status: "disabled", enabled: false });
  const descriptor = internet.identityDescriptor();
  assert.equal(descriptor.role, "host");
  assert.equal(descriptor.platform, process.platform);
  assert.equal(descriptor.clientVersion, "0.1.0");
  const creds = { schema: "opl_link_remote_credentials.v1", role: "host", accountScope, serverUrl: options.origin,
    deviceId: descriptor.deviceId, identityKey: descriptor.identityKey, ...tokens() };
  await assert.rejects(internet.installEnrollment({ ...creds, identityKey: "different-key" }), { code: "link_credentials_invalid" });
  await internet.installEnrollment({ ...creds, password: "never persist unknown fields" });
  assert.equal((await stat(join(directory, CREDENTIAL_FILE))).mode & 0o777, 0o600);
  assert.deepEqual(JSON.parse(await readFile(join(directory, CREDENTIAL_FILE), "utf8")), creds);
  assert.deepEqual(await internet.accountStatus(), { signedIn: true, credentialFilePresent: true, oplCliAvailable: false });
  await internet.enable();
  assert.equal(internet.status().enabled, true);
  await internet.signOut();
  assert.deepEqual(internet.status(), accountRequired);
  assert.deepEqual(await internet.accountStatus(), { signedIn: false, credentialFilePresent: false, oplCliAvailable: false });
  for (const file of [CREDENTIAL_FILE, "link-host-relay.json", "remote/server-credentials.json"]) {
    await assert.rejects(stat(join(directory, file)), { code: "ENOENT" });
  }
  await internet.close();
  const restarted = await createLinkInternet({ ...options, origin: LINK_SERVICE_ORIGIN, enabled: true });
  t.after(() => restarted.close());
  await restarted.start();
  await restarted.reconnect();
  assert.equal(autoAuthorizations, 0);
  assert.deepEqual(restarted.status(), accountRequired);
  assert.deepEqual(restarted.identityDescriptor(), descriptor);
});

test("Relay lifecycle publishes and withdraws the Host over the live control connection", { timeout: 12_000 }, async t => {
  const directory = await temporary(t);
  const key = join(directory, "relay.key");
  const certificate = join(directory, "relay.pem");
  execFileSync("openssl", ["req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=127.0.0.1",
    "-addext", "subjectAltName=IP:127.0.0.1", "-keyout", key, "-out", certificate], { stdio: "ignore" });
  const cert = await readFile(certificate, "utf8");
  const trusted = getCACertificates("default");
  setDefaultCACertificates([...trusted, cert]);
  const server = https({ key: await readFile(key), cert });
  const relay = new WebSocketServer({ server });
  t.after(() => {
    setDefaultCACertificates(trusted);
    for (const client of relay.clients) client.terminate();
    relay.close();
    server.close();
  });
  relay.on("connection", (socket, request) => {
    assert.equal(request.headers["x-opl-account"], accountScope);
    socket.once("message", data => {
      const hello = JSON.parse(data.toString());
      assert.equal(hello.type, "hello");
      socket.send(JSON.stringify({ v: 1, id: "ack", timestamp: Date.now(), type: "hello.ack", payload: { protocol: 1, serverVersion: "fixture",
        connectionSessionId: "session", heartbeatIntervalMs: 3_000, maxControlFrameBytes: 65_536,
        maxRelayFrameBytes: 65_536, capabilities: ["transport.relay"] } }));
    });
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const origin = "https://127.0.0.1:" + (server.address() as { port: number }).port;
  const publications: boolean[] = [];
  let didPublish = () => {};
  const nextPublication = () => new Promise<void>(resolve => { didPublish = resolve; });
  const internet = await createLinkInternet({ dataDir: directory, origin, enabled: false, handle: async () => {},
    rtcFactoryProvider: async () => undefined, fetchImplementation: async (input, init) => {
      assert.equal(String(input), origin + "/api/v1/link/account/host");
      assert.equal(init?.method, "PUT");
      assert.equal(init?.redirect, "error");
      assert.equal(new Headers(init?.headers).get("authorization"), "Bearer relay-access-token");
      assert.equal(new Headers(init?.headers).get("x-opl-account"), accountScope);
      publications.push(JSON.parse(String(init?.body)).enabled);
      didPublish();
      return new Response(null, { status: 204 });
    } });
  t.after(() => internet.close());
  const descriptor = internet.identityDescriptor();
  await internet.installEnrollment({ schema: "opl_link_remote_credentials.v1", role: "host", serverUrl: origin, accountScope,
    deviceId: descriptor.deviceId, identityKey: descriptor.identityKey, ...tokens() });
  const first = nextPublication();
  await internet.enable();
  await first;
  assert.deepEqual(internet.status(), { status: "ready", enabled: true });
  await internet.disable();
  assert.deepEqual(publications, [true, false]);
  assert.deepEqual(internet.status(), { status: "disabled", enabled: false });
  const second = nextPublication();
  await internet.enable();
  await second;
  await internet.signOut();
  assert.deepEqual(publications, [true, false, true, false]);
  assert.deepEqual(internet.status(), { status: "account_required", reasonCode: "link_account_required", enabled: true });
});

test("verifyAccountGrant awaits in-flight account host publication before checking peer grant", { timeout: 12_000 }, async t => {
  const directory = await temporary(t);
  const key = join(directory, "relay.key");
  const certificate = join(directory, "relay.pem");
  execFileSync("openssl", ["req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=127.0.0.1",
    "-addext", "subjectAltName=IP:127.0.0.1", "-keyout", key, "-out", certificate], { stdio: "ignore" });
  const cert = await readFile(certificate, "utf8");
  const trusted = getCACertificates("default");
  setDefaultCACertificates([...trusted, cert]);
  const server = https({ key: await readFile(key), cert });
  const relay = new WebSocketServer({ server });
  t.after(() => {
    setDefaultCACertificates(trusted);
    for (const client of relay.clients) client.terminate();
    relay.close();
    server.close();
  });
  let acked!: () => void;
  const hostOnline = new Promise<void>(resolve => { acked = resolve; });
  relay.on("connection", socket => {
    socket.once("message", () => {
      socket.send(JSON.stringify({ v: 1, id: "ack", timestamp: Date.now(), type: "hello.ack", payload: { protocol: 1, serverVersion: "fixture",
        connectionSessionId: "session", heartbeatIntervalMs: 3_000, maxControlFrameBytes: 65_536,
        maxRelayFrameBytes: 65_536, capabilities: ["transport.relay"] } }));
      setImmediate(acked);
    });
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const origin = "https://127.0.0.1:" + (server.address() as { port: number }).port;
  const seenCalls: string[] = [];
  let releasePublish!: () => void;
  const publishPending = new Promise<void>(resolve => { releasePublish = resolve; });
  let publishStarted!: () => void;
  const waitForPublishStart = new Promise<void>(resolve => { publishStarted = resolve; });
  const peerKey = randomBytes(32).toString("base64url");
  const internet = await createLinkInternet({ dataDir: directory, origin, enabled: false, handle: async () => {},
    rtcFactoryProvider: async () => undefined, fetchImplementation: async (input, init) => {
      const url = new URL(String(input));
      seenCalls.push(`${init?.method ?? "GET"} ${url.pathname}`);
      if (url.pathname === "/api/v1/link/account/host" && init?.method === "PUT") {
        const body = JSON.parse(String(init.body));
        if (body.enabled === true) {
          publishStarted();
          await publishPending;
        }
        return new Response(null, { status: 204 });
      }
      if (url.pathname === "/api/v1/link/account/grants/browser-peer-1") {
        return Response.json({ authorized: true, identityKey: peerKey });
      }
      return new Response(null, { status: 404 });
    } });
  t.after(() => internet.close());
  const descriptor = internet.identityDescriptor();
  await internet.installEnrollment({ schema: "opl_link_remote_credentials.v1", role: "host", serverUrl: origin, accountScope,
    deviceId: descriptor.deviceId, identityKey: descriptor.identityKey, ...tokens() });
  const enabling = internet.enable();
  await hostOnline;
  await waitForPublishStart;
  const verifyPromise = internet.verifyAccountGrant({ peerDeviceId: "browser-peer-1", peerIdentityKey: peerKey });
  releasePublish();
  await Promise.all([enabling, verifyPromise]);
  assert.deepEqual(seenCalls, [
    "PUT /api/v1/link/account/host",
    "GET /api/v1/link/account/grants/browser-peer-1"
  ]);
});

