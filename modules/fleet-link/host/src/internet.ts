import { spawn } from "node:child_process";
import { lstat, mkdtemp, rm } from "node:fs/promises";
import { hostname, tmpdir } from "node:os";
import { delimiter, dirname, join } from "node:path";
import WebSocket from "ws";
import { stopProcess } from "./adapters/process.js";
import type { LinkInternet } from "./companion.js";
import { LinkLoopback, type LinkHandler, type PeerContext } from "./loopback.js";
import type { PushDelivery } from "./push.js";
import { errorCode, findOplBinary, privateDirectory, readPrivateJson, writePrivateJson } from "./runtime.js";
import { LinkError, fields, string, type Fields } from "./types.js";
import { remoteHost, remoteRtc, type RemoteIdentity } from "./vendor.js";

export const LINK_SERVICE_ORIGIN = "https://link.medopl.com";
export const CREDENTIAL_FILE = "link-host-credentials.json";
const BINDING_FILE = "link-host-relay.json";
const SIGN_OUT_FILE = "signed-out.json";
const logger = { debug() {}, info() {}, warn() {}, error() {} };
const accountErrors = new Set(["link_account_required", "AUTH_REQUIRED", "AUTH_INVALID", "TOKEN_EXPIRED", "DEVICE_REVOKED", "MEMBERSHIP_REQUIRED"]);
const AUTH_FAILURE_REASONS = /reauth_required|auth_expired|not_connected|account_required|link_account_required|credential_missing|unauthorized/i;
type HostRuntime = Awaited<ReturnType<typeof remoteHost>>;

function parseCliFailureReason(stdoutText: string): string {
  const text = stdoutText.trim();
  if (!text) return "";
  try {
    const parsed = JSON.parse(text) as Record<string, unknown>;
    const err = isRecordLike(parsed.error) ? parsed.error : undefined;
    for (const candidate of [err?.reason_code, err?.code, parsed.reason_code, parsed.code]) {
      if (typeof candidate === "string" && candidate.trim()) return candidate.trim();
    }
  } catch { /* Non-JSON output is treated as non-auth transient/process failure. */ }
  return "";
}

function isRecordLike(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

export function relayOrigin(value: string) {
  let url: URL;
  try { url = new URL(value); } catch { throw new LinkError("invalid_link_relay", "Choose a trusted HTTPS Relay origin"); }
  if (url.protocol !== "https:" || url.username || url.password || url.pathname !== "/" || url.search || url.hash) {
    throw new LinkError("invalid_link_relay", "Choose a trusted HTTPS Relay origin");
  }
  return url.origin;
}

/** The Framework CLI writes secrets to an exclusive 0600 file. */
export async function authorizeLinkHost(identity: RemoteIdentity, env: NodeJS.ProcessEnv = process.env, signal?: AbortSignal) {
  const binary = await findOplBinary(env);
  if (!binary) throw new LinkError("link_account_required", "Sign in with OPL or provide private Relay credentials", 401);
  const directory = await mkdtemp(join(tmpdir(), "opl-link-authorize-"));
  const output = join(directory, "credentials.json");
  try {
    signal?.throwIfAborted();
    const pathParts = [dirname(binary), dirname(process.execPath), ...(env.PATH ?? "").split(delimiter)].filter(Boolean);
    const childEnv: NodeJS.ProcessEnv = { ...env, PATH: [...new Set(pathParts)].join(delimiter) };
    const child = spawn(binary, ["connect", "gateway", "authorize-companion", "--request-stdin", "--credential-file", output, "--json"],
      { env: childEnv, stdio: "pipe", windowsHide: true });
    const completion = new Promise<number | null>(resolve => {
      child.once("error", () => resolve(null));
      child.once("close", code => resolve(code));
    });
    const stdoutChunks: Buffer[] = [];
    let stdoutBytes = 0;
    child.stdout.on("data", (chunk: Buffer) => {
      if (stdoutBytes >= 8192) return;
      const slice = chunk.subarray(0, 8192 - stdoutBytes);
      stdoutChunks.push(slice);
      stdoutBytes += slice.length;
    });
    child.stderr.resume();
    child.stdin.on("error", () => {});
    child.stdin.end(JSON.stringify({ service: "opl_link", device: identityDescriptor(identity) }));
    const stop = () => { void stopProcess(child); };
    const timeout = setTimeout(stop, 60_000);
    signal?.addEventListener("abort", stop, { once: true });
    let exitCode: number | null;
    try {
      exitCode = await completion;
    } finally { clearTimeout(timeout); signal?.removeEventListener("abort", stop); }
    if (exitCode !== 0) {
      const reason = parseCliFailureReason(Buffer.concat(stdoutChunks).toString("utf8"));
      if (AUTH_FAILURE_REASONS.test(reason)) {
        throw new LinkError("link_account_required", "OPL Gateway could not authorize this Host", 401);
      }
      throw new LinkError("link_authorization_unavailable", "OPL Gateway authorization could not complete right now. Try again.", 503);
    }
    return await readPrivateJson(output, 16 * 1024);
  } finally { await rm(directory, { recursive: true, force: true }); }
}

function identityDescriptor(identity: RemoteIdentity) {
  return { deviceId: identity.deviceId, name: identity.name, role: "host" as const,
    platform: process.platform, identityKey: identity.publicKey, clientVersion: "0.1.0" };
}

function bearer(value: unknown): value is string { return typeof value === "string" && /^[!-~]{1,8192}$/.test(value); }
function accountScope(value: unknown): value is string { return typeof value === "string" && /^[A-Za-z0-9_-]{43}$/.test(value); }
function checkBinding(value: Fields, origin: string, identity: RemoteIdentity) {
  return value.serverUrl === origin && value.deviceId === identity.deviceId && value.identityKey === identity.publicKey && accountScope(value.accountScope);
}
function readEnrollment(raw: unknown, origin: string, identity: RemoteIdentity) {
  const value = fields(raw);
  const { accessToken, accessTokenExpiresAt, refreshToken, refreshTokenExpiresAt } = value;
  if (value.schema !== "opl_link_remote_credentials.v1" || value.role !== "host" || !checkBinding(value, origin, identity) ||
      !bearer(accessToken) || accessToken.length < 16 || !bearer(refreshToken) || refreshToken.length < 16 ||
      typeof accessTokenExpiresAt !== "number" || !Number.isSafeInteger(accessTokenExpiresAt) || accessTokenExpiresAt <= 0 ||
      typeof refreshTokenExpiresAt !== "number" || !Number.isSafeInteger(refreshTokenExpiresAt) ||
      refreshTokenExpiresAt <= Date.now() || refreshTokenExpiresAt <= accessTokenExpiresAt) {
    throw new LinkError("link_credentials_invalid", "Relay credentials did not match the Host identity or origin", 503);
  }
  const scope = value.accountScope as string;
  const binding = { serverUrl: origin, deviceId: identity.deviceId, identityKey: identity.publicKey, accountScope: scope };
  const tokens = { accessToken, accessTokenExpiresAt, refreshToken, refreshTokenExpiresAt };
  return { scope, binding,
    record: { schema: "opl_link_remote_credentials.v1" as const, role: "host" as const, ...binding, ...tokens },
    credentials: { serverUrl: origin, deviceId: identity.deviceId, authorizationMethod: "account" as const,
      ...tokens } };
}

export async function requestDeskServiceGrant({
  accessToken,
  cloudOrigin = "https://cloud.medopl.com",
  fetchImplementation = fetch,
}: {
  accessToken: string;
  cloudOrigin?: string;
  fetchImplementation?: typeof fetch;
}): Promise<{ grantToken: string; origin?: string } | undefined> {
  if (!bearer(accessToken)) return undefined;
  const url = new URL("/api/v2/client/service-grant", cloudOrigin).href;
  try {
    const response = await fetchImplementation(url, {
      method: "POST",
      redirect: "error",
      signal: AbortSignal.timeout(8_000),
      headers: {
        accept: "application/json",
        "content-type": "application/json",
        authorization: "Bearer " + accessToken,
      },
      body: JSON.stringify({ service: "opl_desk", scope: "device:sync" }),
    });
    if (response.redirected || (response.status >= 300 && response.status < 400) || (response.url && response.url !== url)) {
      await response.body?.cancel().catch(() => {});
      return undefined;
    }
    const data = fields(await response.json().catch(() => undefined));
    if (!response.ok || data.service !== "opl_desk" || data.enabled !== true || !bearer(data.grant_token)) {
      return undefined;
    }
    const grantedOrigin = string(data.origin).trim();
    return {
      grantToken: data.grant_token,
      ...(grantedOrigin ? { origin: grantedOrigin } : {}),
    };
  } catch {
    return undefined;
  }
}

export async function hasReusableLocalOplAuth(
  env: NodeJS.ProcessEnv = process.env,
  home?: string,
): Promise<boolean> {
  return Boolean(await findOplBinary(env, home));
}

export async function enrollLinkHostWithGatewayToken(options: {
  accessToken: string;
  identity: RemoteIdentity;
  relayOrigin?: string;
  fetchImplementation?: typeof fetch;
  includeDeskGrant?: boolean;
}) {
  const origin = relayOrigin(options.relayOrigin ?? LINK_SERVICE_ORIGIN);
  const transport = options.fetchImplementation ?? fetch;
  const gateway = "https://gateway.medopl.com/api/v1/auth/";
  const cloud = "https://cloud.medopl.com/api/v2/client/service-grant";
  const requiredAccount = () => new LinkError("link_account_required", "Sign in to an active OPL Gateway account", 401);
  const invalidAuth = () => new LinkError("link_auth_invalid", "OPL Gateway could not verify the sign-in or enrollment", 401);
  const notEntitled = () => new LinkError("link_service_not_entitled", "This OPL account is not authorized for the selected Link Relay", 403);

  async function call(url: string, failure: () => LinkError, body?: Fields, token?: string) {
    try {
      const response = await transport(url, { method: body ? "POST" : "GET", redirect: "error", signal: AbortSignal.timeout(8_000),
        headers: { accept: "application/json", ...(body ? { "content-type": "application/json" } : {}),
          ...(token ? { authorization: "Bearer " + token } : {}) },
        ...(body ? { body: JSON.stringify(body) } : {}) });
      if (response.redirected || (response.status >= 300 && response.status < 400) || (response.url && response.url !== url)) {
        await response.body?.cancel().catch(() => {});
        throw failure();
      }
      return { response, data: fields(await response.json().catch(() => undefined)) };
    } catch { throw failure(); }
  }

  const accessToken = options.accessToken;
  if (!bearer(accessToken)) throw invalidAuth();
  const me = await call(gateway + "me", requiredAccount, undefined, accessToken);
  const profile = fields(me.data.data);
  const id = typeof profile.id === "number" && Number.isSafeInteger(profile.id) && profile.id > 0
    ? String(profile.id) : string(profile.id).trim();
  const accountEmail = string(profile.email).trim();
  if (!me.response.ok || me.data.code !== 0 || profile.status !== "active" || !id || !accountEmail) throw requiredAccount();
  const allowLegacyFallback = origin === LINK_SERVICE_ORIGIN || Boolean(options.fetchImplementation);
  let grant: { response: Response; data: Fields } | undefined;
  try {
    grant = await call(cloud, notEntitled, { service: "link_relay", scope: "device:enroll" }, accessToken);
  } catch (error) {
    if (!allowLegacyFallback) throw error;
  }
  let grantToken: string;
  if (!grant || grant.response.status === 404 || grant.response.status >= 500) {
    if (!allowLegacyFallback) throw notEntitled();
    grantToken = accessToken;
  } else {
    const value = grant.data;
    if (grant.response.status === 401) throw invalidAuth();
    if (!grant.response.ok || value.service !== "link_relay" || value.enabled !== true || value.actor_id !== id ||
        value.origin !== origin || !bearer(value.grant_token)) throw notEntitled();
    grantToken = value.grant_token;
  }
  const enrollment = await call(origin + "/api/v1/devices/register", invalidAuth, { v: 1, device: identityDescriptor(options.identity) }, grantToken);
  if (enrollment.response.status === 403) throw notEntitled();
  if (!enrollment.response.ok) throw invalidAuth();
  try {
    const { record } = readEnrollment({ ...enrollment.data, schema: "opl_link_remote_credentials.v1", role: "host",
      deviceId: options.identity.deviceId, identityKey: options.identity.publicKey }, origin, options.identity);
    if (record.accessTokenExpiresAt <= Date.now()) throw invalidAuth();
    const deskGrant = options.includeDeskGrant
      ? await requestDeskServiceGrant({
          accessToken,
          cloudOrigin: new URL(cloud).origin,
          fetchImplementation: transport,
        }).catch(() => undefined)
      : undefined;
    return {
      status: "signed_in" as const,
      email: accountEmail,
      credentials: record,
      ...(deskGrant ? { deskGrantToken: deskGrant.grantToken, ...(deskGrant.origin ? { deskGrantOrigin: deskGrant.origin } : {}) } : {}),
    };
  } catch { throw invalidAuth(); }
}

export async function reuseLocalGatewayOrOplForHost(options: {
  identity: RemoteIdentity;
  accessToken?: string;
  relayOrigin?: string;
  env?: NodeJS.ProcessEnv;
  fetchImplementation?: typeof fetch;
  includeDeskGrant?: boolean;
}): Promise<{
  status: "signed_in";
  email?: string;
  credentials: unknown;
  deskGrantToken?: string;
  deskGrantOrigin?: string;
}> {
  if (bearer(options.accessToken)) {
    return await enrollLinkHostWithGatewayToken({
      accessToken: options.accessToken,
      identity: options.identity,
      relayOrigin: options.relayOrigin,
      fetchImplementation: options.fetchImplementation,
      includeDeskGrant: options.includeDeskGrant,
    });
  }
  const credentials = await authorizeLinkHost(options.identity, options.env ?? process.env);
  return { status: "signed_in", credentials };
}

export async function loginGatewayForHost(options: {
  email?: string; password?: string; tempToken?: string; totpCode?: string; identity: RemoteIdentity;
  relayOrigin?: string; fetchImplementation?: typeof fetch; includeDeskGrant?: boolean; includeGatewaySession?: boolean;
}) {
  const transport = options.fetchImplementation ?? fetch;
  const gateway = "https://gateway.medopl.com/api/v1/auth/";
  const requiredAccount = () => new LinkError("link_account_required", "Sign in to an active OPL Gateway account", 401);
  const invalidAuth = () => new LinkError("link_auth_invalid", "OPL Gateway could not verify the sign-in or enrollment", 401);

  async function call(url: string, failure: () => LinkError, body?: Fields) {
    try {
      const response = await transport(url, { method: body ? "POST" : "GET", redirect: "error", signal: AbortSignal.timeout(8_000),
        headers: { accept: "application/json", ...(body ? { "content-type": "application/json" } : {}) },
        ...(body ? { body: JSON.stringify(body) } : {}) });
      if (response.redirected || (response.status >= 300 && response.status < 400) || (response.url && response.url !== url)) {
        await response.body?.cancel().catch(() => {});
        throw failure();
      }
      return { response, data: fields(await response.json().catch(() => undefined)) };
    } catch { throw failure(); }
  }
  const tempToken = options.tempToken;
  const email = options.email?.trim();
  if (tempToken !== undefined ? !bearer(tempToken) || !options.totpCode?.trim() : !email || !options.password) throw requiredAccount();
  const login = await call(gateway + (tempToken ? "login/2fa" : "login"), invalidAuth,
    tempToken ? { temp_token: tempToken, totp_code: options.totpCode!.trim() } : { email, password: options.password });
  if (!login.response.ok || login.data.code !== 0) throw invalidAuth();
  const session = fields(login.data.data);
  if (!tempToken && session.requires_2fa === true) {
    if (!bearer(session.temp_token)) throw invalidAuth();
    return { status: "verification_required" as const, tempToken: session.temp_token };
  }
  if (!bearer(session.access_token)) throw invalidAuth();
  const accessToken = session.access_token;
  const refreshToken = bearer(session.refresh_token)
    ? session.refresh_token
    : (bearer(session.refreshToken) ? session.refreshToken : undefined);
  const enrolled = await enrollLinkHostWithGatewayToken({
    accessToken,
    identity: options.identity,
    relayOrigin: options.relayOrigin,
    fetchImplementation: options.fetchImplementation,
    includeDeskGrant: options.includeDeskGrant,
  });
  if (!options.includeGatewaySession) {
    return enrolled;
  }
  return {
    ...enrolled,
    gatewayAccessToken: accessToken,
    ...(refreshToken ? { gatewayRefreshToken: refreshToken } : {}),
  };
}

export async function createLinkInternet({ dataDir, handle, origin = LINK_SERVICE_ORIGIN, env = process.env,
  hostName = hostname(), enabled = true, fetchImplementation = fetch, rtcFactoryProvider, authorize = authorizeLinkHost }: {
  dataDir: string; handle: LinkHandler; origin?: string; env?: NodeJS.ProcessEnv; hostName?: string;
  enabled?: boolean; fetchImplementation?: typeof fetch; rtcFactoryProvider?: () => Promise<unknown>;
  authorize?: (identity: RemoteIdentity, env: NodeJS.ProcessEnv, signal?: AbortSignal) => Promise<unknown>;
}) {
  const service = relayOrigin(origin);
  await privateDirectory(dataDir);
  const directory = join(dataDir, "remote");
  await privateDirectory(directory);
  const upstream = await remoteHost();
  const identities = new upstream.IdentityStore({ directory, role: "host" });
  const credentials = new upstream.ServerCredentialStore(directory);
  const identity = await identities.loadOrCreate(hostName);
  const bindingPath = join(dataDir, BINDING_FILE);
  const enrollmentPath = join(dataDir, CREDENTIAL_FILE);
  const signOutPath = join(directory, SIGN_OUT_FILE);
  let signedOut = (await readOptional(signOutPath)) !== undefined;
  let scope: string | undefined;
  let api: InstanceType<HostRuntime["HostServerApi"]> | undefined;
  let controller: InstanceType<HostRuntime["ConnectionController"]> | undefined;
  let connection: InstanceType<HostRuntime["HostServerConnection"]> | undefined;
  let published = false;
  let closed = false;
  let reasonCode: string | undefined;
  let publication: Promise<void> | undefined;
  let enrollmentAttempt: AbortController | undefined;
  let lifecycle = Promise.resolve();
  let timer: NodeJS.Timeout | undefined;

  const available = () => enabled && !closed && !signedOut && scope !== undefined && connection?.isOnline() === true;
  function status(): ReturnType<LinkInternet["status"]> & { enabled: boolean } {
    if (closed) return { status: "disabled", enabled: false };
    if (signedOut && (enabled || reasonCode === "link_account_required")) {
      return { status: "account_required", reasonCode: "link_account_required", enabled };
    }
    if (!enabled) return { status: "disabled", enabled: false };
    const reason = reasonCode ?? connection?.lastError();
    return { enabled, status: reason && accountErrors.has(reason) ? "account_required" :
      reason ? "error" : available() ? "ready" : connection?.isReconnecting() ? "reconnecting" : "connecting",
    ...(reason ? { reasonCode: reason } : {}) };
  }
  async function readOptional(path: string) {
    return await readPrivateJson(path, 16 * 1024).catch(error => { if (errorCode(error) === "ENOENT") return undefined; throw error; });
  }
  async function enroll(signal: AbortSignal) {
    if (signedOut) throw new LinkError("link_account_required", "Sign in to an OPL account to connect this Host", 401);
    const binding = fields(await readOptional(bindingPath));
    const saved = await credentials.load(service, identity.deviceId);
    if (checkBinding(binding, service, identity) && saved && saved.refreshTokenExpiresAt > Date.now()) {
      return binding.accountScope as string;
    }
    const persisted = await readOptional(enrollmentPath);
    // Framework sends the Gateway credential only to its compiled-in OPL service.
    let initial = persisted;
    if (initial === undefined && service === LINK_SERVICE_ORIGIN) {
      signal.throwIfAborted();
      let cancel!: () => void;
      const cancelled = new Promise<never>((_, reject) => { cancel = () => reject(signal.reason); });
      signal.addEventListener("abort", cancel, { once: true });
      try { initial = await Promise.race([authorize(identity, env, signal), cancelled]); }
      finally { signal.removeEventListener("abort", cancel); }
    }
    if (initial === undefined) throw new LinkError("link_account_required", "Provide credentials bound to this Relay origin", 401);
    signal.throwIfAborted();
    const enrollment = readEnrollment(initial, service, identity);
    await credentials.save(enrollment.credentials);
    await writePrivateJson(bindingPath, enrollment.binding);
    return enrollment.scope;
  }

  function scopedFetch(input: Parameters<typeof fetch>[0], init: RequestInit = {}) {
    const url = new URL(input instanceof URL ? input.href : typeof input === "string" ? input : input.url);
    if (!scope || url.origin !== service || !url.pathname.startsWith("/api/v1/")) throw new LinkError("link_service_origin_rejected", "Untrusted Relay origin", 403);
    const headers = new Headers(init.headers);
    headers.set("X-OPL-Account", scope);
    return fetchImplementation(input, { ...init, headers, redirect: "error" });
  }
  async function request(path: string, method = "GET", body?: Fields, timeout = 8000) {
    const current = api;
    if (!current) throw new LinkError("link_account_required", "Relay is unavailable", 503);
    const signal = AbortSignal.timeout(timeout);
    const token = (await current.authenticate(identity)).accessToken;
    signal.throwIfAborted();
    if (current !== api) throw new LinkError("link_service_unavailable", "Relay connection changed", 503);
    const response = await scopedFetch(service + path, { method, signal,
      headers: { authorization: "Bearer " + token, "content-type": "application/json" },
      ...(body ? { body: JSON.stringify(body) } : {}) });
    if (!response.ok) {
      await response.body?.cancel().catch(() => {});
      if (response.status === 401 || response.status === 403 || response.status === 404) {
        throw new LinkError("link_device_unauthorized", "Relay denied this device or grant", 403);
      }
      throw new LinkError("link_service_unavailable", "Relay request failed", 503);
    }
    if (response.status === 204) {
      await response.body?.cancel().catch(() => {});
      return {};
    }
    return fields(await response.json());
  }

  async function sendPush(delivery: PushDelivery) {
    if (!enabled || closed || signedOut || !scope || !api) return;
    await request("/api/v1/link/push/send", "POST", delivery);
  }

  function publish() {
    if (!available() || published || publication) return publication;
    const current = connection;
    const attempt = request("/api/v1/link/account/host", "PUT", { enabled: true }, 8_000)
      .then(() => { if (connection === current && available()) { published = true; reasonCode = undefined; } })
      .catch(() => {})
      .finally(() => { if (publication === attempt) publication = undefined; });
    publication = attempt;
    return attempt;
  }
  async function begin() {
    if (!enabled || closed || signedOut || connection) return;
    const attempt = new AbortController();
    enrollmentAttempt = attempt;
    try {
      scope = await enroll(attempt.signal);
      if (closed || attempt.signal.aborted) return;
      const classes = upstream;
      api = new classes.HostServerApi(service, credentials, scopedFetch, "host", []);
      api.bindIdentity(identity);
      class LinkRouter extends classes.RpcRouter {
        handle(message: Parameters<InstanceType<HostRuntime["RpcRouter"]>["handle"]>[0]) {
          if (message.type !== "rpc.request" || message.payload?.method !== "loopback.call") {
            return super.handle({ ...message, payload: { ...message.payload, method: "opl.link.unavailable", params: {} } });
          }
          return super.handle(message);
        }
      }
      controller = new classes.ConnectionController(identities,
        context => new LinkRouter(32, logger, undefined, undefined, () => [], undefined, undefined, new LinkLoopback({ context, handle })), logger);
      const config = classes.resolveConfig({ enabled: true, role: "host", serverUrl: service, httpServerAllowlist: [],
        forceRelay: false, rotatePinnedPeerKey: false, reconnect: true, terminal: { enabled: false },
        remoteTools: { enabled: false }, hostControl: { enabled: false }, loopback: { ports: [] }, codex: { enabled: false }, cursor: { enabled: false } });
      const expected = "wss://" + new URL(service).host;
      const socket = (target: string) => {
        if (new URL(target).origin !== expected) throw new LinkError("link_service_origin_rejected", "Untrusted Relay origin", 403);
        return new WebSocket(target, { headers: { "X-OPL-Account": scope! }, perMessageDeflate: false,
          followRedirects: false, handshakeTimeout: 5_000 });
      };
      const rtc = rtcFactoryProvider ?? (async () => {
        const mod = await remoteRtc();
        return (await mod.loadWeriftFactory?.({ routeTargets: [service] })) ?? mod.loadNodeRtcFactory({ routeTargets: [service] });
      });
      connection = new classes.HostServerConnection(config, identity, identities, api, controller, logger, socket, rtc, () => []);
      reasonCode = undefined;
      connection.start();
      void publish();
      timer = setInterval(publish, 1000);
      timer.unref();
    } catch (error) {
      if (!attempt.signal.aborted) reasonCode = errorCode(error) ?? "link_connection_failed";
      await stopConnection(false);
    } finally { enrollmentAttempt = undefined; }
  }
  function transition(run: () => Promise<void>) {
    const result = lifecycle.then(run);
    lifecycle = result.catch(() => {});
    return result;
  }
  function start() { return transition(begin); }

  async function verifyAccountGrant(peer: PeerContext) {
    if (!available()) throw new LinkError("link_device_unauthorized", "Account discovery is unavailable", 403);
    if (!published) await publish();
    if (!available() || !published) throw new LinkError("link_device_unauthorized", "Account discovery is unavailable", 403);
    const result = await request("/api/v1/link/account/grants/" + encodeURIComponent(peer.peerDeviceId));
    if (!available() || result.authorized !== true || result.identityKey !== peer.peerIdentityKey) {
      throw new LinkError("link_device_unauthorized", "Relay did not grant this phone access", 403);
    }
  }

  async function createInvitation() {
    if (!scope || !available()) throw new LinkError("link_host_connecting", "Relay is unavailable. Check Host status.", 409);
    const result = await request("/api/v1/link/invitations", "POST", { ttlSeconds: 120 });
    const expiresAt = result.expiresAt;
    const enrollmentToken = string(result.enrollmentToken);
    if (!enrollmentToken || typeof expiresAt !== "number" || !Number.isSafeInteger(expiresAt) || expiresAt <= Date.now()) {
      throw new LinkError("link_invitation_invalid", "Relay did not return a fresh invitation", 502);
    }
    return { serverUrl: service, accountScope: scope, hostDeviceId: identity.deviceId, hostIdentityKey: identity.publicKey, enrollmentToken, expiresAt };
  }
  async function revoke(id: string) {
    await controller?.revoke(id);
    await request("/api/v1/link/devices/" + encodeURIComponent(id), "DELETE");
  }
  async function stopConnection(withdraw: boolean) {
    clearInterval(timer);
    timer = undefined;
    if (withdraw && connection?.isOnline()) {
      const signal = AbortSignal.timeout(1_500);
      let expire!: () => void;
      const budget = new Promise<void>(resolve => { expire = resolve; });
      signal.addEventListener("abort", expire, { once: true });
      try {
        await Promise.race([publication, budget]);
        await Promise.race([request("/api/v1/link/account/host", "PUT", { enabled: false }, 1_500).catch(() => {}), budget]);
      } finally { signal.removeEventListener("abort", expire); }
    }
    api?.close();
    const stopped = connection?.stop();
    const closing = controller?.close();
    api = undefined;
    controller = undefined;
    connection = undefined;
    published = false;
    publication = undefined;
    scope = undefined;
    await Promise.allSettled([stopped, closing]);
  }
  function enable() {
    return transition(async () => {
      if (closed) return;
      enabled = true;
      await begin();
      await publish();
    });
  }
  function disable() {
    enrollmentAttempt?.abort();
    return transition(async () => {
      enabled = false;
      await stopConnection(true);
      reasonCode = undefined;
    });
  }
  function reconnect() {
    return transition(async () => {
      if (!enabled || closed) return;
      if (!available() || connection?.lastError()) await stopConnection(false);
      await begin();
      await publish();
    });
  }
  async function installEnrollment(raw: unknown) {
    const enrollment = readEnrollment(raw, service, identity);
    enrollmentAttempt?.abort();
    await transition(async () => {
      if (closed) throw new LinkError("link_service_unavailable", "Relay is closing", 503);
      await stopConnection(true);
      await credentials.withRefreshLock(async () => {
        // A missing binding makes the enrollment file authoritative on recovery.
        await rm(bindingPath, { force: true });
        await writePrivateJson(enrollmentPath, enrollment.record);
        await credentials.save(enrollment.credentials);
        await writePrivateJson(bindingPath, enrollment.binding);
      });
      await rm(signOutPath, { force: true });
      signedOut = false;
      reasonCode = undefined;
      await begin();
      await publish();
    });
  }
  function signOut() {
    enrollmentAttempt?.abort();
    return transition(async () => {
      // Explicit sign-out survives a restart even when the Framework CLI is still signed in.
      await writePrivateJson(signOutPath, { signedOut: true });
      signedOut = true;
      await stopConnection(true);
      await credentials.withRefreshLock(async () => {
        await rm(enrollmentPath, { force: true });
        await rm(bindingPath, { force: true });
        await credentials.clear();
      });
      reasonCode = "link_account_required";
    });
  }
  async function accountStatus() {
    const file = await lstat(enrollmentPath).catch(() => undefined);
    const credentialFilePresent = file?.isFile() === true;
    const oplCliAvailable = Boolean(await findOplBinary(env));
    if (signedOut) return { signedIn: false, credentialFilePresent, oplCliAvailable };
    const signedIn = await (async () => {
      try {
        const binding = fields(await readOptional(bindingPath));
        const saved = await credentials.load(service, identity.deviceId);
        if (checkBinding(binding, service, identity) && saved && saved.refreshTokenExpiresAt > Date.now()) return true;
        return Boolean(readEnrollment(await readOptional(enrollmentPath), service, identity));
      } catch { return false; }
    })();
    return { signedIn, credentialFilePresent, oplCliAvailable };
  }
  function close() {
    closed = true;
    enrollmentAttempt?.abort();
    return transition(() => stopConnection(false));
  }
  return { start, close, status, isEnabled: () => enabled && !closed, isRemoteAccessEnabled: available,
    enable, disable, reconnect, identityDescriptor: () => identityDescriptor(identity), installEnrollment, signOut, accountStatus,
    verifyAccountGrant, createInvitation, revoke, sendPush };
}

