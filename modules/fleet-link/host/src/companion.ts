import { randomBytes, randomUUID } from "node:crypto";
import { realpath } from "node:fs/promises";
import { hostname } from "node:os";
import { join } from "node:path";
import { pipeline } from "node:stream/promises";
import { promisify } from "node:util";
import { gzip } from "node:zlib";
import type { LinkHandler, LinkRequest, LinkResponse, PeerContext } from "./loopback.js";
import { parsePushRegistration, pushPlaintext, PushRegistrations, sealPushDelivery, type PushDelivery } from "./push.js";
import { autoConfigureRustDesk, DEFAULT_DESK_ORIGIN, readDesktopInfo, type CrossDeskSidecarStatus } from "./desktop.js";
import { LINK_METHODS, MUTATIONS, type LinkMethod, type MultiHarnessRouter, ownerEventThreadId, validatePayload } from "./router.js";
import { errorCode, privateDirectory, readPrivateJson, sha256, stableJson, writePrivateJson } from "./runtime.js";
import { LinkUploads, type UploadScope } from "./uploads.js";
import { LinkError, array, fields, isRecord, required, string, type Fields, type OwnerEvent } from "./types.js";
import { CHUNK_BYTES } from "./workspace.js";

export { LINK_METHODS } from "./router.js";
export const LINK_SCHEMA = "opl_link_studio_wire.v2";
export const DEVICE_STATE = "link-host-devices.json";
const ALL_FEATURES = ["readThreadWindow", "readThreadSlim", "gzipResponse", "multiHarness", "streamingDrafts", "resumableEvents", "e2eePush", "forkThread", "desktopBridge", "desktopAutoConfigure"];
const PAIR_TTL = 120_000;
const DEVICE_TTL = 30 * 24 * 60 * 60_000;
export const EPHEMERAL_IDLE_TTL = 30_000;
const MAX_RESPONSE = 64 * 1024 * 1024;
const MAX_BODY = 70 * 1024 * 1024;
const compress = promisify(gzip);
const MUTATION_METHODS = new Set<string>(MUTATIONS);
const unauthenticated = () => new LinkError("link_device_unauthorized", "Pair this phone again", 401);
export interface LinkInternet {
  identityDescriptor(): { deviceId: string };
  status(): { status: string; reasonCode?: string; enabled?: boolean };
  isRemoteAccessEnabled(): boolean;
  createInvitation(): Promise<{ serverUrl: string; accountScope: string; hostDeviceId: string; hostIdentityKey: string; enrollmentToken: string; expiresAt: number }>;
  verifyAccountGrant(context: PeerContext): Promise<void>;
  revoke(deviceId: string): Promise<void>;
  sendPush?(delivery: PushDelivery): Promise<void>;
}
interface Device {
  id: string; name: string; createdAt: string; lastSeenAt: string; expiresAt: string; tokenHash: string;
  remotePeerId?: string; remotePeerKey?: string; revokedAt?: string; ephemeral?: boolean;
}
interface Reservation { hash: string; result?: Promise<unknown>; unknown?: boolean }
interface Stream { device: Device; timer?: NodeJS.Timeout; bytes: number; events: boolean; partial?: boolean }
interface DurableEvent extends OwnerEvent { seq: number }
interface DraftState {
  threadId: string;
  turnId: string;
  itemId?: string;
  text: string;
  reasoning: string;
  timer?: NodeJS.Timeout;
}
interface Pairing { expiresAt: number; remote: boolean }
interface State { schema: "opl_link_host_devices.v1"; hostId: string; devices: Device[]; operations: { key: string; hash: string }[] }

export function isEphemeralDevice(device: Pick<Device, "name" | "ephemeral">): boolean {
  return device.ephemeral === true || device.name.trim().toLowerCase() === "opl link web";
}

export const projectDevice = ({ tokenHash: _, remotePeerKey: __, ...device }: Device, connected?: boolean): Omit<Device, "tokenHash" | "remotePeerKey"> & { connected?: boolean } => (
  connected === undefined ? device : { ...device, connected }
);

async function readJson(req: LinkRequest, max = 16 * 1024): Promise<Fields> {
  const chunks: Buffer[] = [];
  let size = 0;
  for await (const chunk of req.iterator({ destroyOnReturn: false })) {
    const bytes = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
    size += bytes.length;
    if (size > max) { req.resume(); throw new LinkError("link_request_too_large", "Request exceeds the size limit", 413); }
    chunks.push(bytes);
  }
  try {
    const value: unknown = JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}");
    if (isRecord(value)) return value;
  } catch { /* Caller must supply a JSON object. */ }
  throw new LinkError("invalid_link_request", "Invalid JSON request");
}

export async function sendJson(res: LinkResponse, status: number, value: unknown, req?: LinkRequest) {
  let bytes = Buffer.from(JSON.stringify(value));
  if (bytes.length > MAX_RESPONSE) throw new LinkError("link_response_too_large", "Read a smaller conversation window", 413);
  const headers: Record<string, string | number> = { "content-type": "application/json; charset=utf-8",
    "cache-control": "no-store", "x-content-type-options": "nosniff" };
  if (req && bytes.length > 1024) {
    headers.vary = "Accept-Encoding";
    const accepts = (req.headers["accept-encoding"] ?? "").split(",").some(entry => {
      const [coding, ...params] = entry.trim().toLowerCase().split(";");
      return coding.trim() === "gzip" && !params.some(param => /^\s*q\s*=\s*0(?:\.0*)?\s*$/.test(param));
    });
    if (accepts) { bytes = Buffer.from(await compress(bytes)); headers["content-encoding"] = "gzip"; }
  }
  headers["content-length"] = bytes.length;
  res.writeHead(status, headers);
  res.end(bytes);
}

export async function readDeviceState(dataDir: string): Promise<State | undefined> {
  let value: unknown;
  try { value = await readPrivateJson(join(dataDir, DEVICE_STATE)); }
  catch (error) { if (errorCode(error) === "ENOENT") return; throw error; }
  if (!isRecord(value) || value.schema !== "opl_link_host_devices.v1" || typeof value.hostId !== "string" ||
      !Array.isArray(value.devices) || !Array.isArray(value.operations) ||
      value.devices.some(device => !isRecord(device) || typeof device.id !== "string" ||
        !/^[a-f0-9]{64}$/.test(string(device.tokenHash)) || !Number.isFinite(Date.parse(string(device.expiresAt)))) ||
      value.operations.some(entry => !isRecord(entry) || typeof entry.key !== "string" || !/^[a-f0-9]{64}$/.test(string(entry.hash)))) {
    throw new LinkError("link_device_state_invalid", "Host device state could not be verified", 503);
  }
  return value as unknown as State;
}

export interface DirectChannelOptions {
  endpoint: string;
  debugLoopback?: boolean;
}
export function normalizeEndpointUrl(raw: string, debugLoopback = false): URL {
  let endpoint: URL;
  try { endpoint = new URL(raw); } catch {
    throw new LinkError("link_https_required", "Direct access requires a trusted HTTPS origin");
  }
  const trailing = endpoint.pathname.replace(/\/+$/, "");
  endpoint.pathname = trailing ? trailing + "/" : "/";
  if (endpoint.username || endpoint.password || endpoint.search || endpoint.hash || endpoint.pathname !== "/" ||
    (endpoint.protocol !== "https:" && !(debugLoopback === true && endpoint.protocol === "http:" &&
      ["127.0.0.1", "::1", "[::1]", "localhost", "::ffff:127.0.0.1"].includes(endpoint.hostname)))) {
    throw new LinkError("link_https_required", "Direct access requires a trusted HTTPS origin");
  }
  return endpoint;
}

export async function createLinkCompanion({
  hostCore, dataDir, now = Date.now, heartbeatMs = 15_000, ephemeralIdleMs = EPHEMERAL_IDLE_TTL,
  direct, internet, hostName = hostname(), platform = process.platform,
  enableDesktopBridge = true, allowDirectEndpoint = false, assertDirectChannel,
  deskOrigin = DEFAULT_DESK_ORIGIN, fetchImplementation = fetch,
  getCrossDeskSidecarStatus, getCrossDeskPassword, startCrossDeskSidecar,
}: {
  hostCore: MultiHarnessRouter; dataDir: string; now?: () => number; heartbeatMs?: number; ephemeralIdleMs?: number;
  direct?: DirectChannelOptions; internet?: LinkInternet; hostName?: string; platform?: string;
  enableDesktopBridge?: boolean; allowDirectEndpoint?: boolean;
  assertDirectChannel?: (req: LinkRequest) => void;
  deskOrigin?: string; fetchImplementation?: typeof fetch;
  getCrossDeskSidecarStatus?: () => Promise<CrossDeskSidecarStatus | undefined>;
  getCrossDeskPassword?: () => string | undefined;
  startCrossDeskSidecar?: (options?: { rotatePassword?: boolean }) => Promise<CrossDeskSidecarStatus | undefined>;
}) {
  await privateDirectory(dataDir);
  const state = await readDeviceState(dataDir);
  const host = { id: state?.hostId ?? randomUUID(), name: hostName, platform: platform || process.platform };
  const remoteHost = internet && { ...host, id: internet.identityDescriptor().deviceId };
  const endpoint = direct ? normalizeEndpointUrl(direct.endpoint, direct.debugLoopback === true) : undefined;
  const devices = new Map<string, Device>(state?.devices.map(device => [device.id, device]));
  const operations = new Map<string, Reservation>(state?.operations.map(entry => [entry.key, { hash: entry.hash, unknown: true }]));
  const pairs = new Map<string, Pairing>();
  const accountClaims = new Map<string, Promise<unknown>>();
  const streams = new Map<LinkResponse, Stream>();
  const durableEvents: DurableEvent[] = [];
  const drafts = new Map<string, DraftState>();
  const cleanupTimers = new Map<string, NodeJS.Timeout>();
  const pushRegistrations = await PushRegistrations.open(dataDir);
  const uploads = await LinkUploads.open(join(dataDir, "uploads"), now);
  const capabilities = [
    ...LINK_METHODS,
    ...(enableDesktopBridge ? ALL_FEATURES : ALL_FEATURES.filter(item => item !== "desktopBridge" && item !== "desktopAutoConfigure")),
  ];
  let closed = false;
  let writes: Promise<void> = Promise.resolve();
  let latestSeq = 0;

  const durableMethods = new Set([
    "turn/started", "turn/completed", "turn/stalled", "item/started", "item/completed",
    "harnesses/changed", "codex/server-request", "codex/server-requests-cleared",
  ]);
  const isDurable = (method: string) => durableMethods.has(method) || method.startsWith("thread/");
  const draftKey = (threadId: string, turnId: string) => threadId + "\u0000" + turnId;
  const turnIdFrom = (event: OwnerEvent) => string(event.params.turnId) || string(fields(event.params.turn).id) ||
    string(fields(event.params.turn).turnId) || string(fields(event.params.params).turnId);
  const oldestSeq = () => durableEvents[0]?.seq ?? 0;

  function rememberDurable(event: OwnerEvent): DurableEvent {
    const durable: DurableEvent = { ...event, seq: ++latestSeq };
    durableEvents.push(durable);
    if (durableEvents.length > 2000) durableEvents.shift();
    return durable;
  }

  function draftFrame(state: DraftState, whole: boolean, clear = false) {
    return "data: " + JSON.stringify({ seq: 0, method: "agent/draft", params: {
      threadId: state.threadId, turnId: state.turnId, ...(state.itemId ? { itemId: state.itemId } : {}),
      text: clear ? "" : state.text, reasoning: clear ? "" : state.reasoning, whole, ...(clear ? { clear: true } : {})
    } }) + "\n\n";
  }

  function emitDraft(state: DraftState, whole: boolean, clear = false) {
    const data = draftFrame(state, whole, clear);
    for (const [res, stream] of streams) {
      if (!stream.events || !stream.partial) continue;
      if (!deviceActive(stream.device)) { closeStream(res, true); continue; }
      frame(res, data);
    }
  }

  function flushDraft(key: string, whole = false) {
    const state = drafts.get(key);
    if (!state) return;
    if (state.timer) { clearTimeout(state.timer); state.timer = undefined; }
    if (state.text || state.reasoning) emitDraft(state, whole);
  }

  function scheduleDraft(state: DraftState) {
    if (state.timer) return;
    state.timer = setTimeout(() => {
      state.timer = undefined;
      if (drafts.get(draftKey(state.threadId, state.turnId)) === state) emitDraft(state, false);
    }, 100);
    state.timer.unref();
  }

  function clearDraft(threadId: string, turnId: string) {
    const key = draftKey(threadId, turnId);
    const state = drafts.get(key) ?? { threadId, turnId, text: "", reasoning: "" };
    flushDraft(key, true);
    if (state.timer) clearTimeout(state.timer);
    emitDraft(state, true, true);
    drafts.delete(key);
  }

  function updateDraft(event: OwnerEvent) {
    const threadId = ownerEventThreadId(event), turnId = turnIdFrom(event);
    if (!threadId || !turnId) return;
    const key = draftKey(threadId, turnId);
    let state = drafts.get(key);
    if (!state) { state = { threadId, turnId, text: "", reasoning: "" }; drafts.set(key, state); }
    const itemId = string(event.params.itemId);
    if (itemId) state.itemId = itemId;
    const delta = string(event.params.delta);
    if (event.method === "item/agentMessage/delta") state.text += delta;
    else state.reasoning += delta;
    scheduleDraft(state);
  }

  function seedDraft(event: OwnerEvent) {
    if (event.method !== "turn/started") return;
    const threadId = ownerEventThreadId(event), turn = fields(event.params.turn), turnId = turnIdFrom(event);
    if (!threadId || !turnId) return;
    const state: DraftState = { threadId, turnId, text: "", reasoning: "" };
    for (const raw of array(turn.items)) {
      const item = fields(raw), type = string(item.type);
      if (type === "agentMessage") { state.itemId = string(item.id) || state.itemId; state.text += string(item.text); }
      if (type === "reasoning") state.reasoning += array(item.summary).map(value => string(fields(value).text)).join("\n") || array(item.content).map(value => string(fields(value).text)).join("\n");
    }
    drafts.set(draftKey(threadId, turnId), state);
  }

  function persist() {
    const data: State = { schema: "opl_link_host_devices.v1", hostId: host.id, devices: [...devices.values()].map(device => ({ ...device })),
      operations: [...operations].map(([key, value]) => ({ key, hash: value.hash })) };
    writes = writes.catch(() => {}).then(() => writePrivateJson(join(dataDir, DEVICE_STATE), data));
    return writes;
  }
  function isDeviceConnected(id: string) {
    for (const [res, stream] of streams) {
      if (stream.events && stream.device.id === id && !res.destroyed && !res.writableEnded) return true;
    }
    return false;
  }
  function cancelCleanup(id: string) {
    const timer = cleanupTimers.get(id);
    if (timer) { clearTimeout(timer); cleanupTimers.delete(id); }
  }
  function removeDeviceRecord(id: string) {
    cancelCleanup(id);
    if (!devices.delete(id)) return false;
    void pushRegistrations.update(id).catch(() => {});
    for (const key of operations.keys()) if (key.startsWith(id + ":")) operations.delete(key);
    return true;
  }
  function pruneStaleEphemeralDevices(): boolean {
    let pruned = false;
    const cutoff = now() - ephemeralIdleMs;
    for (const [id, device] of devices) {
      if (device.revokedAt || !isEphemeralDevice(device) || isDeviceConnected(id)) continue;
      const lastSeen = Date.parse(device.lastSeenAt);
      if (!Number.isFinite(lastSeen) || lastSeen <= cutoff) {
        if (removeDeviceRecord(id)) pruned = true;
      }
    }
    return pruned;
  }
  function scheduleEphemeralCleanup(device: Device) {
    if (closed || !isEphemeralDevice(device) || isDeviceConnected(device.id)) return;
    cancelCleanup(device.id);
    const timer = setTimeout(() => {
      cleanupTimers.delete(device.id);
      if (closed) return;
      const current = devices.get(device.id);
      if (!current || current.revokedAt || isDeviceConnected(device.id)) return;
      const lastSeen = Date.parse(current.lastSeenAt);
      if (Number.isFinite(lastSeen) && now() - lastSeen < ephemeralIdleMs) {
        scheduleEphemeralCleanup(current);
        return;
      }
      if (removeDeviceRecord(device.id)) void persist().catch(() => {});
    }, Math.max(50, ephemeralIdleMs));
    timer.unref();
    cleanupTimers.set(device.id, timer);
  }
  const prunedOnStart = pruneStaleEphemeralDevices();
  try { if (!state || prunedOnStart) await persist(); }
  catch (error) { await uploads.close(); throw error; }

  function deviceActive(device: Device) {
    return !device.revokedAt && Date.parse(device.expiresAt) > now() && devices.get(device.id)?.tokenHash === device.tokenHash;
  }
  function authenticate(req: LinkRequest, peer?: PeerContext) {
    const token = /^Bearer ([A-Za-z0-9_-]{43})$/.exec(req.headers.authorization ?? "")?.[1];
    const hash = token ? sha256(token) : "";
    const device = [...devices.values()].find(value => value.tokenHash === hash && deviceActive(value));
    if (!device || (device.remotePeerId ? !peer || (internet && !internet.isRemoteAccessEnabled()) ||
      peer.peerDeviceId !== device.remotePeerId || peer.peerIdentityKey !== device.remotePeerKey : peer)) throw unauthenticated();
    device.lastSeenAt = new Date(now()).toISOString();
    cancelCleanup(device.id);
    return device;
  }
  async function createPairing(options?: { endpoint?: string }) {
    if (closed) throw new LinkError("link_host_closed", "Host is closing", 503);
    for (const [key, pair] of pairs) if (pair.expiresAt <= now()) pairs.delete(key);
    if (pairs.size >= 16) throw new LinkError("link_pairing_limit", "Wait for a pairing code to expire", 429);
    const explicitEndpoint = options?.endpoint !== undefined
      ? normalizeEndpointUrl(options.endpoint, allowDirectEndpoint || direct?.debugLoopback === true)
      : undefined;
    const directTarget = explicitEndpoint ?? endpoint;
    const invitation = !directTarget && internet ? await internet.createInvitation() : undefined;
    if (!directTarget && !invitation) throw new LinkError("link_pairing_unavailable", "Enable Relay or configure a direct listener", 409);
    if (closed || pairs.size >= 16) throw new LinkError("link_pairing_unavailable", "Pairing is unavailable", 409);
    const expiresAtMs = Math.min(now() + PAIR_TTL, invitation?.expiresAt ?? Infinity);
    const code = randomBytes(32).toString("base64url");
    const expiresAt = new Date(expiresAtMs).toISOString();
    const url = new URL("opllink://pair");
    const values = invitation ? { serverUrl: invitation.serverUrl, accountScope: invitation.accountScope,
      hostDeviceId: invitation.hostDeviceId, hostIdentityKey: invitation.hostIdentityKey, enrollmentToken: invitation.enrollmentToken, code, expiresAt }
      : { endpoint: directTarget!.href, code };
    for (const [key, value] of Object.entries(values)) url.searchParams.set(key, value);
    pairs.set(sha256(code), { expiresAt: expiresAtMs, remote: Boolean(invitation) });
    const digest = invitation ? sha256(Buffer.from(invitation.hostIdentityKey, "base64url")) : sha256(host.id);
    const hostFingerprint = digest.slice(0, 16).toUpperCase().match(/.{4}/g)!.join(" ");
    return { schema: LINK_SCHEMA, ...values, expiresAt, hostFingerprint, pairingURL: url.href };
  }

  async function issueDevice(name: string, peer?: PeerContext, prior?: Device) {
    pruneStaleEphemeralDevices();
    for (const [id, device] of devices) {
      if (id !== prior?.id && !deviceActive(device) && !device.revokedAt) {
        removeDeviceRecord(id);
      }
    }
    if (!prior && [...devices.values()].filter(device => deviceActive(device)).length >= 32) {
      throw new LinkError("link_device_limit", "Remove an unused device first", 409);
    }
    const token = randomBytes(32).toString("base64url");
    const date = new Date(now()).toISOString();
    const ephemeral = isEphemeralDevice({ name, ephemeral: prior?.ephemeral });
    const device: Device = { id: prior?.id ?? randomUUID(), name, createdAt: prior?.createdAt ?? date, lastSeenAt: date,
      expiresAt: new Date(now() + DEVICE_TTL).toISOString(), tokenHash: sha256(token),
      ...(ephemeral ? { ephemeral: true } : {}),
      ...(peer ? { remotePeerId: peer.peerDeviceId, remotePeerKey: peer.peerIdentityKey } : {}) };
    devices.set(device.id, device);
    if (ephemeral) scheduleEphemeralCleanup(device);
    if (prior) for (const [res, stream] of streams) if (stream.device === prior) closeStream(res, true);
    try { await persist(); }
    catch (error) { if (prior) devices.set(prior.id, prior); else devices.delete(device.id); throw error; }
    return { schema: LINK_SCHEMA, host: peer && remoteHost ? remoteHost : host, device: projectDevice(device), token, expiresAt: device.expiresAt };
  }
  function claim(payload: Fields, peer?: PeerContext) {
    const key = sha256(required(payload.code, "code", 128));
    const pair = pairs.get(key);
    if (!pair || pair.expiresAt <= now()) { pairs.delete(key); throw new LinkError("link_pairing_expired", "Generate a fresh pairing code", 410); }
    if (pair.remote !== Boolean(peer) || (peer && internet && !internet.isRemoteAccessEnabled())) throw unauthenticated();
    const name = required(payload.deviceName, "deviceName", 80);
    pairs.delete(key);
    return issueDevice(name, peer);
  }
  function accountClaim(payload: Fields, peer?: PeerContext) {
    if (!peer || !internet) throw unauthenticated();
    if (Object.keys(payload).some(key => key !== "deviceName")) throw new LinkError("invalid_link_request", "Only the phone name is accepted");
    const name = required(payload.deviceName, "deviceName", 80);
    const key = peer.peerDeviceId + ":" + peer.peerIdentityKey;
    const pending = accountClaims.get(key);
    if (pending) return pending;
    const operation = (async () => {
      await internet.verifyAccountGrant(peer);
      if (closed || !internet.isRemoteAccessEnabled()) throw unauthenticated();
      const prior = [...devices.values()].find(device => device.remotePeerId === peer.peerDeviceId && device.remotePeerKey === peer.peerIdentityKey);
      if (prior?.revokedAt) throw unauthenticated();
      return issueDevice(name, peer, prior);
    })().finally(() => { accountClaims.delete(key); });
    accountClaims.set(key, operation);
    return operation;
  }

  function activeEventStreamCount() {
    let count = 0;
    for (const [res, stream] of streams) {
      if (stream.events && deviceActive(stream.device) && !res.destroyed && !res.writableEnded) count++;
    }
    return count;
  }
  hostCore.setActiveClientCount(0);

  function closeStream(res: LinkResponse, abort = false) {
    const stream = streams.get(res);
    if (!stream) return;
    clearInterval(stream.timer);
    streams.delete(res);
    if (abort) res.destroy();
    if (stream.events) {
      hostCore.setActiveClientCount(activeEventStreamCount());
      if (!closed && deviceActive(stream.device)) {
        scheduleEphemeralCleanup(stream.device);
      }
    }
  }
  async function revokeDevice(idOrPayload: string | { id: string }, relayOrOptions: boolean | { revokeRelay?: boolean } = true) {
    const id = typeof idOrPayload === "string" ? idOrPayload : required(idOrPayload.id, "id");
    const relay = typeof relayOrOptions === "boolean" ? relayOrOptions : relayOrOptions?.revokeRelay !== false;
    const device = devices.get(id);
    if (!device) return { id, revoked: true };
    cancelCleanup(id);
    device.revokedAt = new Date(now()).toISOString();
    for (const [res, stream] of streams) if (stream.device.id === id) closeStream(res, true);
    for (const key of operations.keys()) if (key.startsWith(id + ":")) operations.delete(key);
    await persist();
    await pushRegistrations.update(id);
    await uploads.revoke(id);
    if (relay && device.remotePeerId) await internet?.revoke(device.remotePeerId);
    return { id, revoked: true };
  }
  async function clearRemoteDevices({ accountOnly = false }: { accountOnly?: boolean } = {}) {
    const targets = [...devices.values()].filter(device => device.remotePeerId && !device.revokedAt && (!accountOnly || device.remotePeerKey));
    for (const device of targets) {
      for (const [res, stream] of streams) if (stream.device.id === device.id) closeStream(res, true);
      await uploads.revoke(device.id);
      removeDeviceRecord(device.id);
    }
    if (targets.length > 0) await persist();
  }
  function readDevices() {
    if (pruneStaleEphemeralDevices()) void persist().catch(() => {});
    const active = [...devices.values()]
      .filter(device => deviceActive(device))
      .map(device => projectDevice(device, isDeviceConnected(device.id)))
      .sort((a, b) => Number(Boolean(b.connected)) - Number(Boolean(a.connected)) || (Date.parse(b.lastSeenAt) - Date.parse(a.lastSeenAt)));
    return { schema: LINK_SCHEMA, host, endpoint: endpoint?.href ?? null, internet: internet?.status() ?? { status: "disabled", enabled: false },
      devices: active };
  }

  async function scope(payload: Fields, harnessId: string): Promise<UploadScope> {
    const threadId = string(payload.threadId) || string(payload.forkFromThreadId);
    const canonical = threadId
      ? await hostCore.readThread(threadId, harnessId)
      : payload.handoffFrom !== undefined ? await hostCore.readThread(required(fields(payload.handoffFrom).threadId, "threadId"),
        required(fields(payload.handoffFrom).harnessId, "harnessId")) : undefined;
    let cwd = "";
    if (canonical) {
      cwd = await realpath(canonical.workspace || canonical.cwd).catch(() => "");
    } else if (payload.cwd !== undefined) {
      cwd = (await hostCore.isAllowedWorkspace(required(payload.cwd, "cwd", 4096))) ?? "";
    } else {
      cwd = await realpath(hostCore.cwd).catch(() => "");
    }
    if (!cwd) {
      throw new LinkError("invalid_link_workspace", "Choose an existing project workspace or the host workspace", 403);
    }
    return { harnessId, threadId: threadId || undefined, cwd };
  }
  async function dispatch(method: LinkMethod, payload: Fields, device: Device) {
    if (method === "readDesktopInfo") {
      if (!enableDesktopBridge) {
        throw new LinkError("link_desktop_bridge_unavailable", "Desktop bridge is unavailable on this host", 403);
      }
      const sidecarStatus = await getCrossDeskSidecarStatus?.();
      return readDesktopInfo({
        dataDir,
        includeSecret: payload.includeSecret === true,
        hostName: host.name,
        linkHostId: remoteHost?.id ?? host.id,
        sidecarStatus,
        sidecarPassword: getCrossDeskPassword?.(),
      });
    }
    if (method === "configureDesktop") {
      if (!enableDesktopBridge) {
        throw new LinkError("link_desktop_bridge_unavailable", "Desktop bridge is unavailable on this host", 403);
      }
      const [configured, startedSidecar] = await Promise.all([
        autoConfigureRustDesk({
          dataDir,
          deskOrigin,
          installIfMissing: payload.installIfMissing === true,
          rotatePassword: payload.rotatePassword === true,
          fetchImplementation,
        }),
        payload.installIfMissing === true && startCrossDeskSidecar
          ? startCrossDeskSidecar({ rotatePassword: payload.rotatePassword === true }).catch(() => undefined)
          : Promise.resolve(undefined),
      ]);
      if (!deviceActive(device)) throw unauthenticated();
      const sidecarStatus = startedSidecar ?? await getCrossDeskSidecarStatus?.();
      const info = await readDesktopInfo({
        dataDir,
        includeSecret: true,
        hostName: host.name,
        linkHostId: remoteHost?.id ?? host.id,
        sidecarStatus,
        sidecarPassword: getCrossDeskPassword?.(),
      });
      return { ...configured, info };
    }
    if (!MUTATION_METHODS.has(method)) return hostCore.invoke(method, payload);
    const adapter = await hostCore.approveTarget(method, payload);
    if (!deviceActive(device)) throw unauthenticated();
    if (!Array.isArray(payload.attachments) || payload.attachments.length === 0) {
      if (payload.attachments !== undefined && !Array.isArray(payload.attachments)) throw new LinkError("invalid_link_attachment", "Attachments must be an array");
      return hostCore.invoke(method, payload, undefined, adapter);
    }
    const target = await scope(payload, adapter.descriptor().id);
    if (!deviceActive(device)) throw unauthenticated();
    const { inputs, discard } = await uploads.stage(device.id, payload.attachments, target);
    if (!deviceActive(device)) { await discard(); throw unauthenticated(); }
    // An owner may still be using the staged paths after a failed response.
    return hostCore.invoke(method, payload, inputs, adapter);
  }
  async function invoke(device: Device, request: Fields) {
    if (Object.keys(request).some(key => !["method", "payload", "requestId"].includes(key)) ||
      !LINK_METHODS.includes(request.method as LinkMethod) || request.payload !== undefined && !isRecord(request.payload)) {
      throw new LinkError("link_method_rejected", "This method is unavailable to OPL Link", 403);
    }
    const method = request.method as LinkMethod;
    const payload = fields(request.payload);
    validatePayload(method, payload);
    if (!MUTATION_METHODS.has(method)) return dispatch(method, payload, device);
    const id = required(request.requestId, "requestId", 128);
    if (!/^[A-Za-z0-9_-]{16,128}$/.test(id)) throw new LinkError("invalid_link_request_id", "Use a unique request ID");
    const key = device.id + ":" + id;
    const hash = sha256(stableJson({ method, payload }));
    const existing = operations.get(key);
    if (existing) {
      if (existing.hash !== hash) throw new LinkError("link_request_conflict", "Request ID was used for another action", 409);
      if (existing.unknown || !existing.result) throw new LinkError("link_outcome_unknown", "Read the conversation before retrying", 409);
      return existing.result;
    }
    if (operations.size >= 10_000) throw new LinkError("link_operation_limit", "Host operation limit reached", 429);
    const entry: Reservation = { hash };
    operations.set(key, entry);
    entry.result = persist().then(() => {
      if (closed || !deviceActive(device)) throw unauthenticated();
      return dispatch(method, payload, device);
    });
    void entry.result.catch(() => { entry.unknown = true; });
    return entry.result;
  }

  function frame(res: LinkResponse, event: string) {
    const stream = streams.get(res);
    if (!stream) return;
    const size = Buffer.byteLength(event);
    stream.bytes += size;
    if (size > 1024 * 1024 || stream.bytes > MAX_RESPONSE || !res.write(event)) {
      closeStream(res);
      res.end();
    }
  }
  function parseAfterSeq(req: LinkRequest): number {
    const target = new URL(req.url ?? "/", "http://localhost");
    const header = req.headers["last-event-id"];
    const raw = target.searchParams.get("afterSeq") ?? (typeof header === "string" ? header : undefined);
    if (raw === null || raw === undefined || raw === "") return 0;
    if (!/^\d+$/.test(raw) || !Number.isSafeInteger(Number(raw))) throw new LinkError("invalid_link_request", "afterSeq is invalid");
    return Number(raw);
  }

  function events(res: LinkResponse, device: Device, req: LinkRequest) {
    const target = new URL(req.url ?? "/", "http://localhost");
    const afterSeq = parseAfterSeq(req);
    const partial = target.searchParams.get("partial") === "1";
    const oldest = oldestSeq();
    const streamReset = afterSeq > 0 && (afterSeq > latestSeq || (oldest > 0 && afterSeq < oldest - 1));
    const replay = !streamReset && afterSeq > 0 ? durableEvents.filter(event => event.seq > afterSeq) : [];
    cancelCleanup(device.id);
    res.writeHead(200, { "content-type": "text/event-stream; charset=utf-8", "cache-control": "no-cache, no-transform", "x-accel-buffering": "no" });
    const timer = setInterval(() => {
      if (!deviceActive(device)) { closeStream(res); res.end(); }
      else {
        device.lastSeenAt = new Date(now()).toISOString();
        frame(res, ": heartbeat\n\n");
      }
    }, heartbeatMs);
    timer.unref();
    streams.set(res, { device, timer, bytes: 0, events: true, partial });
    hostCore.setActiveClientCount(activeEventStreamCount());
    res.once("close", () => closeStream(res));
    frame(res, "data: " + JSON.stringify({ method: "host/ready", params: {
      host, capabilities, harnesses: hostCore.harnesses(), latestSeq,
      ...(streamReset ? { streamReset: true, oldestSeq: oldest } : {})
    } }) + "\n\n");
    for (const event of replay) {
      if (partial && (event.method === "item/agentMessage/delta" || event.method === "item/reasoning/textDelta")) continue;
      frame(res, "id: " + event.seq + "\n" + "data: " + JSON.stringify(event) + "\n\n");
    }
    if (partial) {
      for (const state of drafts.values()) if (state.text || state.reasoning) frame(res, draftFrame(state, true));
    }
  }
  const onEvent = (event: OwnerEvent) => {
    if (event.method === "item/agentMessage/delta" || event.method === "item/reasoning/textDelta") updateDraft(event);
    if (event.method === "turn/started") seedDraft(event);
    const threadId = ownerEventThreadId(event), turnId = turnIdFrom(event);
    const hasSubscriber = [...streams].some(([res, stream]) => stream.events && deviceActive(stream.device) &&
      !res.destroyed && !res.writableEnded);
    if (event.method === "turn/completed" && threadId && turnId) clearDraft(threadId, turnId);
    const durable = isDurable(event.method) ? rememberDurable(event) : undefined;
    const data = durable ? "id: " + durable.seq + "\n" + "data: " + JSON.stringify(durable) + "\n\n" : "data: " + JSON.stringify(event) + "\n\n";
    for (const [res, stream] of streams) {
      if (!deviceActive(stream.device)) closeStream(res, true);
      else if (stream.events && !(stream.partial && (event.method === "item/agentMessage/delta" || event.method === "item/reasoning/textDelta"))) frame(res, data);
    }
    if (durable && !hasSubscriber && internet?.sendPush && internet.status().enabled !== false) {
      const plaintext = pushPlaintext(durable, remoteHost?.id ?? host.id, threadId, turnId);
      if (plaintext) for (const [id, registration] of pushRegistrations.entries()) {
        const device = devices.get(id);
        if (!device || !deviceActive(device)) continue;
        try { void internet.sendPush(sealPushDelivery(plaintext, registration)).catch(() => {}); }
        catch { /* Push is best-effort and must not interrupt the owner event stream. */ }
      }
    }
  };
  hostCore.on("event", onEvent);

  function assertChannel(req: LinkRequest, peer?: PeerContext) {
    if (peer) {
      if (!peer.connectionId || !peer.peerDeviceId || !peer.peerIdentityKey) throw unauthenticated();
      return;
    }
    if (assertDirectChannel) {
      assertDirectChannel(req);
      return;
    }
    const socket = (req as LinkRequest & { socket?: { encrypted?: boolean; remoteAddress?: string } }).socket;
    if (!endpoint || (!socket?.encrypted && !(direct?.debugLoopback && socket?.remoteAddress === "127.0.0.1"))) {
      throw new LinkError("link_https_required", "OPL Link requires a trusted HTTPS or Noise connection", 403);
    }
    if (req.headers.origin && req.headers.origin !== endpoint.origin) throw new LinkError("link_origin_rejected", "Untrusted request origin", 403);
  }

  async function download(req: LinkRequest, res: LinkResponse, target: URL, device: Device) {
    if (req.method === "GET") {
      const query = target.searchParams;
      if ([...query.keys()].some(key => !["threadId", "harnessId", "relativePath", "offset", "length"].includes(key))) {
        throw new LinkError("invalid_link_download", "Invalid file request");
      }
      const { workspace } = await hostCore.workspace(required(query.get("threadId"), "threadId"), query.get("harnessId") ?? undefined);
      const file = await workspace.readBytes(required(query.get("relativePath"), "relativePath", 4096),
        Number(query.get("offset") ?? 0), Number(query.get("length") ?? CHUNK_BYTES), req.headers["if-match"]);
      if (!deviceActive(device)) throw unauthenticated();
      res.writeHead(200, { "content-type": "application/octet-stream", "content-length": file.data.length,
        etag: file.etag, "x-opl-file-size": file.sizeBytes, "x-opl-file-offset": file.offset,
        "x-opl-file-eof": String(file.eof), "cache-control": "no-store", "x-content-type-options": "nosniff" });
      res.end(file.data);
      return;
    }
    const payload = await readJson(req);
    if (Object.keys(payload).some(key => !["threadId", "harnessId", "relativePath"].includes(key))) {
      throw new LinkError("invalid_link_download", "Invalid file request");
    }
    const file = await hostCore.download(required(payload.threadId, "threadId"), required(payload.relativePath, "relativePath", 4096), string(payload.harnessId) || undefined);
    try {
      if (!deviceActive(device)) throw unauthenticated();
      streams.set(res, { device, events: false, bytes: 0 });
      res.writeHead(200, { "content-type": "application/octet-stream", "content-length": file.sizeBytes,
        "content-disposition": "attachment; filename*=UTF-8''" + encodeURIComponent(file.name).replace(/['()*]/g, c => "%" + c.charCodeAt(0).toString(16)),
        "cache-control": "no-store", "x-content-type-options": "nosniff" });
      await pipeline(file.stream, res);
    } finally { closeStream(res); await file.close(); }
  }

  const handle: LinkHandler = async (req, res, peer) => {
    let suffix = "";
    const json = (value: unknown) => sendJson(res, 200, value, req);
    try {
      if (closed) throw new LinkError("link_host_closed", "Host is closing", 503);
      assertChannel(req, peer);
      const target = new URL(req.url ?? "/", "http://localhost");
      if (!target.pathname.startsWith("/api/link/")) throw new LinkError("link_endpoint_not_found", "Unknown companion route", 404);
      suffix = target.pathname.slice("/api/link".length);
      if (suffix === "/claim" && req.method === "POST") { await json(await claim(await readJson(req), peer)); return; }
      if (suffix === "/account/claim" && req.method === "POST") { await json(await accountClaim(await readJson(req), peer)); return; }
      const device = authenticate(req, peer);
      if (suffix === "/bootstrap" && req.method === "GET") {
        await json({ schema: LINK_SCHEMA, host: peer && remoteHost ? remoteHost : host, cwd: hostCore.cwd, device: projectDevice(device), capabilities, harnesses: hostCore.harnesses() });
        return;
      }
      if (suffix === "/invoke" && req.method === "POST") {
        await json({ result: await invoke(device, await readJson(req, MAX_BODY)) });
        return;
      }
      if (suffix === "/disconnect" && req.method === "POST") { await json(await revokeDevice(device.id, false)); return; }
      if (suffix === "/push/register" && (req.method === "POST" || req.method === "DELETE")) {
        const registration = req.method === "POST" ? parsePushRegistration(await readJson(req)) : undefined;
        await pushRegistrations.update(device.id, registration, () => {
          if (closed || !deviceActive(device)) throw unauthenticated();
        });
        await json({ registered: registration !== undefined });
        return;
      }
      if (suffix === "/events" && req.method === "GET") { events(res, device, req); return; }
      if (suffix === "/download" && (req.method === "GET" || req.method === "POST")) {
        await download(req, res, target, device); return;
      }
      if (suffix === "/uploads" && req.method === "POST") {
        const payload = await readJson(req);
        const adapter = await hostCore.approveTarget("startTurn", payload);
        const target = await scope(payload, adapter.descriptor().id);
        if (!deviceActive(device)) throw unauthenticated();
        await json(await uploads.create(device.id, payload, target));
        return;
      }
      const uploadId = /^\/uploads\/([a-f0-9-]{36})$/.exec(suffix)?.[1];
      if (uploadId && req.method === "GET") { await json(uploads.inspect(device.id, uploadId)); return; }
      if (uploadId && req.method === "PUT") {
        const payload = await readJson(req, 720 * 1024);
        if (!deviceActive(device)) throw unauthenticated();
        await json(await uploads.append(device.id, uploadId, payload)); return;
      }
      if (uploadId && req.method === "DELETE") { await json(await uploads.remove(device.id, uploadId)); return; }
      throw new LinkError("link_endpoint_not_found", "Unknown companion route", 404);
    } catch (error) {
      if (res.headersSent || res.destroyed) { res.destroy(); return; }
      const failure = error instanceof LinkError ? error : new LinkError("link_host_error", "Host could not complete the request", 500);
      await sendJson(res, failure.httpStatus, { error: { code: failure.code, message: failure.message, details: {} } },
        suffix === "/events" || suffix === "/download" ? undefined : req);
    }
  };

  async function close() {
    closed = true;
    pairs.clear();
    for (const timer of cleanupTimers.values()) clearTimeout(timer);
    cleanupTimers.clear();
    hostCore.off("event", onEvent);
    for (const state of drafts.values()) if (state.timer) clearTimeout(state.timer);
    drafts.clear();
    for (const res of streams.keys()) closeStream(res, true);
    await Promise.all([...accountClaims.values()].map(claim => claim.catch(() => {})));
    await uploads.close();
    await pushRegistrations.close();
    await writes.catch(() => {});
  }
  return { host, capabilities, handle, createPairing, readDevices, revokeDevice, clearRemoteDevices, close };
}
