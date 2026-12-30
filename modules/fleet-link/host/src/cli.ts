#!/usr/bin/env node
import { spawn } from "node:child_process";
import { lstat, readFile, realpath } from "node:fs/promises";
import { createServer as http, type Server } from "node:http";
import { createServer as https } from "node:https";
import { hostname, homedir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { setTimeout as delay } from "node:timers/promises";
import { AntigravityCliAdapter } from "./adapters/antigravity-cli.js";
import { AntigravityDesktopAdapter } from "./adapters/antigravity-desktop.js";
import { AcpAdapter } from "./adapters/acp.js";
import { ClaudeAdapter } from "./adapters/claude.js";
import { CodexAdapter } from "./adapters/codex.js";
import { DshAdapter } from "./adapters/dsh.js";
import { createLinkCompanion, EPHEMERAL_IDLE_TTL, isEphemeralDevice, projectDevice, readDeviceState } from "./companion.js";
import { SUPPORTED_HARNESS_IDS, loadHostConfig, normalizeHostConfig, saveHostConfig, type HostConfig } from "./config.js";
import { createControlServer, invokeControl, invokePrivateSocket } from "./control.js";
import {
  autoConfigureRustDesk,
  configureCrossDesk,
  configureRustDesk,
  DEFAULT_CROSSDESK_HOST,
  DEFAULT_CROSSDESK_PORT,
  normalizeDeskOrigin,
  readCrossDeskState,
  readCrossDeskStatus,
  readDesktopInfo,
  saveCrossDeskState,
  syncDesktopPersistent,
} from "./desktop.js";
import { CrossDeskSidecarManager, type CrossDeskSidecarMode } from "./crossdesk-sidecar.js";
import {
  CREDENTIAL_FILE,
  createLinkInternet,
  hasReusableLocalOplAuth,
  loginGatewayForHost,
  relayOrigin,
  reuseLocalGatewayOrOplForHost,
} from "./internet.js";
import type { LinkHandler } from "./loopback.js";
import { MultiHarnessRouter, ownerEventThreadId } from "./router.js";
import { errorCode } from "./runtime.js";
import { manageService, normalizeServicePath, stableNodeExecutable, type ServiceAction, type ServiceOptions } from "./service-manager.js";
import { array, fields, LinkError, required, string, type Fields, type OwnerEvent } from "./types.js";
import { resolveMacProxyEnv } from "./shellenv.js";
import { installHostProcessGuards } from "./process-guard.js";
import { createPowerGuard } from "./power.js";

const HARNESS_IDS: readonly string[] = SUPPORTED_HARNESS_IDS;
const SERVICE_ACTIONS = ["install", "uninstall", "start", "stop", "restart", "status"];
const OPL_APP_ACTIONS = ["showWindow", "hideWindow", "newTask", "openRuntime", "openThread", "checkForUpdates",
  "restart", "quit", "openLinkSettings"];
const HEARTBEAT_TTL = 10_000;
const isOffline = (error: unknown) => ["ENOENT", "ECONNREFUSED"].includes(errorCode(error) ?? "");

const help = [
  "Usage: opl-link-host <command> [options]",
  "",
  "  start [--data-dir PATH] [--harnesses IDS] [--relay ORIGIN] [--approval-mode auto|manual] [--local-only] [--direct-port PORT]",
  "  doctor [--data-dir PATH] [--json]",
  "  status [--data-dir PATH] [--json] [--live]",
  "  pair [--data-dir PATH] [--json]",
  "  devices [--data-dir PATH] [--json]",
  "  revoke DEVICE_ID [--data-dir PATH]",
  "  desktop status [--include-secret] [--data-dir PATH] [--json]",
  "  desktop configure --host HOST [--relay-host HOST] [--api URL] --key KEY [--password PWD | --generate-password] [--data-dir PATH] [--json]",
  "  desktop auto-configure [--install] [--rotate-password] [--elevate-password] [--desk-origin URL] [--data-dir PATH] [--json]",
  "  desktop crossdesk-configure [--host HOST] [--port PORT] [--device-id ID] [--force-host] [--data-dir PATH] [--json]",
  "  desktop crossdesk-status [--include-secret] [--data-dir PATH] [--json]",
  "  desktop crossdesk-start [--mode auto|embedded|legacy] [--rotate-password] [--host HOST] [--port PORT] [--data-dir PATH] [--json]",
  "  desktop crossdesk-stop [--data-dir PATH] [--json]",
  "  desktop sync-desk [--desk-origin URL] [--grant-token TOKEN] [--data-dir PATH] [--json]",
  "  service <install|uninstall|start|stop|restart|status> [start options]",
  "",
  "Harness IDs: " + HARNESS_IDS.join(", "),
  "Default data directory: ~/.opl-link-host",
  "With --local-only, --direct-port binds debug HTTP to 127.0.0.1.",
  "For direct HTTPS, set OPL_LINK_DIRECT_CERT, OPL_LINK_DIRECT_KEY and OPL_LINK_DIRECT_ORIGIN."
].join("\n");

function chooseHarnesses(value: string) {
  const ids = value === "" ? [] : value.split(",").map(id => id.trim());
  if (ids.some(id => !HARNESS_IDS.includes(id))) throw new LinkError("invalid_link_harness", "Choose supported Harness IDs");
  return [...new Set(ids)];
}
function crossdeskEndpointFromDeskOrigin(origin: string): { host: string; port: number } {
  try {
    const parsed = new URL(origin);
    const port = parsed.port ? Number.parseInt(parsed.port, 10) : DEFAULT_CROSSDESK_PORT;
    return {
      host: parsed.hostname || DEFAULT_CROSSDESK_HOST,
      port: Number.isInteger(port) && port > 0 && port <= 65535 ? port : DEFAULT_CROSSDESK_PORT,
    };
  } catch {
    return { host: DEFAULT_CROSSDESK_HOST, port: DEFAULT_CROSSDESK_PORT };
  }
}
function parseCrossDeskMode(value: unknown): CrossDeskSidecarMode {
  if (value === "auto" || value === "embedded" || value === "legacy") return value;
  throw new LinkError("invalid_link_request", "mode must be auto, embedded, or legacy");
}
function makeHarnesses(ids: string[], cwd: string, dataDir?: string, options: { env?: NodeJS.ProcessEnv; approvalMode?: "auto" | "manual" } = {}) {
  return ids.map(id => {
    if (id === "codex") return new CodexAdapter({ cwd, env: options.env, approvalMode: options.approvalMode });
    if (id === "antigravity-cli") return new AntigravityCliAdapter({ cwd, dataDir, env: options.env, approvalMode: options.approvalMode });
    if (id === "antigravity-desktop") return new AntigravityDesktopAdapter({ dataDir });
    if (id === "dsh") return new DshAdapter({ cwd, dataDir, env: options.env });
    if (id === "claude") return new ClaudeAdapter({ cwd, dataDir, env: options.env, approvalMode: options.approvalMode });
    return new AcpAdapter(id, { cwd, dataDir, env: options.env, approvalMode: options.approvalMode });
  });
}
async function detectedHarnesses(adapters: ReturnType<typeof makeHarnesses>, router: MultiHarnessRouter, offline = false) {
  const enabled = new Set(router.harnesses().filter(item => item.enabled).map(item => item.id));
  const found = await Promise.all(adapters.map(async adapter => {
    const { id } = adapter.descriptor();
    return [id, enabled.has(id) || adapter.descriptor().optional ? await (adapter as unknown as { detect?: () => Promise<Fields> }).detect?.() ?? {} : {}] as const;
  }));
  const byId = new Map(found);
  return router.harnesses().map(item => {
    const detected = byId.get(item.id) ?? {};
    return item.enabled ? { ...item, ...detected, ...(offline ? { online: false } : {}),
      ...(offline && item.id === "antigravity-desktop" && "found" in detected && detected.found
        ? { statusDetail: "Desktop transcript directory detected" } : {}) } : item;
  });
}
function portNumber(value: string | undefined) {
  if (value === undefined) return undefined;
  if (!/^\d+$/.test(value) || Number(value) < 1 || Number(value) > 65535) throw new LinkError("invalid_link_port", "Choose a valid direct port");
  return Number(value);
}

async function directListener(port: number | undefined, localOnly: boolean, handle: LinkHandler) {
  if (port === undefined) return;
  const key = process.env.OPL_LINK_DIRECT_KEY;
  const cert = process.env.OPL_LINK_DIRECT_CERT;
  const origin = process.env.OPL_LINK_DIRECT_ORIGIN;
  const listener: Parameters<typeof http>[1] = (req, res) => {
    void handle(req, res).catch(() => res.destroy());
  };
  let server: Server;
  let endpoint: string;
  let debugLoopback = false;
  let bind: string;
  if (key && cert && origin) {
    endpoint = relayOrigin(origin) + "/";
    server = https({ key: await readFile(key), cert: await readFile(cert) }, listener);
    bind = process.env.OPL_LINK_DIRECT_BIND || "0.0.0.0";
  } else {
    if (!localOnly || key || cert || origin) throw new LinkError("link_https_required", "Configure a trusted certificate, key and HTTPS origin for direct access");
    endpoint = "http://127.0.0.1:" + port + "/";
    bind = "127.0.0.1";
    debugLoopback = true;
    server = http(listener);
  }
  return { endpoint, debugLoopback,
    listen: () => new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(port, bind, () => { server.off("error", reject); resolve(); });
    }),
    close: async () => {
      const finished = new Promise<void>(resolve => server.close(() => resolve()));
      server.closeAllConnections();
      await finished;
    }
  };
}

interface Config {
  directory: string; saved: HostConfig; overrides: Partial<HostConfig>; localOnly: boolean; port?: number;
  service: ServiceOptions;
}
interface Heartbeat { pid: number; lastSeenAt: number }
interface MenuBarState extends Heartbeat { singleIconCooperation: boolean; hidden: boolean }
interface RecentThread { id: string; title: string; name: string; workspace?: string; status?: string }
interface OplAppState extends Heartbeat {
  runningCount: number; windowVisible: boolean; recentThreads: RecentThread[]; bridgeSocket?: string;
}
const RAW_SESSION_ID_RE = /^(?:[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}|(?:thread|session|conv|task)[-_:\s]+[0-9a-f]{6,}(?:-[0-9a-f-]{4,})?)$/i;
const WRAPPER_LINE_RE = /^(?:#{1,6}\s*)?(?:user\s+prompt|user\s+request|会话上下文|context\s+summary|当前用户请求|current\s+user\s+request)\s*[:：]?$/i;
const HIDDEN_TAG_NAMES = [
  "system-reminder", "available_skills", "skill_content", "ADDITIONAL_METADATA",
  "USER_SETTINGS_CHANGE", "CONTEXT_SUMMARY", "SYSTEM_MESSAGE", "proposed_plan", "task_notification"
];
export function cleanRecentThreadTitle(raw: unknown, threadId = ""): string {
  const source = string(raw);
  if (!source) return "";
  let text = source.replace(/\r\n?/g, "\n");
  const requestMatch = /<USER_REQUEST>\s*([\s\S]*?)\s*<\/USER_REQUEST>/i.exec(text);
  if (requestMatch) text = requestMatch[1];
  for (const tag of HIDDEN_TAG_NAMES) {
    text = text
      .replace(new RegExp(`<${tag}\\b[^>]*>[\\s\\S]*?<\\/${tag}>`, "gi"), "")
      .replace(new RegExp(`<${tag}\\b[^>]*>[\\s\\S]*$`, "gi"), "");
  }
  text = text
    .replace(new RegExp(`<\\/?(?:USER_REQUEST|${HIDDEN_TAG_NAMES.join("|")})[^>]*>`, "gi"), "")
    .replace(/^.*(?:The current local time is:|The user changed setting\b|Time sampled while preparing turn\b|Browser time zone for this request:|Elapsed since the preceding model-visible message:)[^\n]*$/gim, "")
    .replace(/^(?:(?:user|用户)\s*[:：]\s*)?\[model changed:[^\]]*\]\s*$/gim, "");
  for (const rawLine of text.split("\n")) {
    const cleaned = rawLine
      .replace(/^(?:user|assistant|用户)\s*[:：]\s*/i, "")
      .replace(/^#+\s*/, "")
      .replace(/\s+/g, " ")
      .trim();
    if (!cleaned || WRAPPER_LINE_RE.test(cleaned) || /^["'“”‘’.,:;!?-]+$/.test(cleaned)) continue;
    if ((threadId && cleaned.toLowerCase() === threadId.trim().toLowerCase()) || RAW_SESSION_ID_RE.test(cleaned)) continue;
    return cleaned.slice(0, 256);
  }
  return "";
}
function isAlive(state: Heartbeat | undefined): boolean {
  if (!state || Date.now() - state.lastSeenAt > HEARTBEAT_TTL) return false;
  try { process.kill(state.pid, 0); } catch (error) { return errorCode(error) !== "ESRCH"; }
  return true;
}
function heartbeatPid(value: unknown) {
  if (typeof value !== "number" || !Number.isInteger(value) || value < 1 || value > 0x7fffffff) {
    throw new LinkError("invalid_link_request", "pid is invalid");
  }
  return value;
}
function recentThreads(value: unknown): RecentThread[] {
  if (value === undefined) return [];
  if (!Array.isArray(value)) throw new LinkError("invalid_link_request", "recentThreads is invalid");
  return value.slice(0, 16).map(raw => {
    const entry = fields(raw);
    const id = required(entry.id, "threadId");
    const cleanTitle = cleanRecentThreadTitle(entry.title, id);
    const cleanName = cleanRecentThreadTitle(entry.name, id);
    const fallback = cleanRecentThreadTitle(entry.preview ?? entry.summary ?? entry.displayName ?? entry.subject, id);
    const title = cleanTitle || cleanName || fallback;
    const name = cleanName || title;
    const workspace = (string(entry.workspace) || string(entry.cwd)).trim().slice(0, 512);
    const status = string(entry.status);
    return {
      id,
      title,
      name,
      ...(workspace ? { workspace } : {}),
      ...(status ? { status } : {})
    };
  });
}
async function validateBridgeSocket(directory: string, value: unknown) {
  if (value === undefined || value === "") return;
  const socket = required(value, "bridgeSocket", 4096);
  const expected = join(await realpath(directory), "opl-app-bridge.sock");
  if (await realpath(socket).catch(() => undefined) !== expected) {
    throw new LinkError("link_opl_app_bridge_invalid", "Use the OPL App bridge socket in the Host data directory", 403);
  }
  return expected;
}
async function serviceSummary(options: ServiceOptions) {
  if (process.platform !== "darwin" && process.platform !== "linux") return { installed: false, active: false };
  return manageService("status", options);
}
async function offlineAccountStatus(directory: string) {
  const credential = await lstat(join(directory, CREDENTIAL_FILE)).catch(() => undefined);
  return { signedIn: false, credentialFilePresent: credential?.isFile() === true,
    oplCliAvailable: await hasReusableLocalOplAuth() };
}

async function readBuildInfo() {
  const path = new URL("../build-info.json", import.meta.url);
  const info = await readFile(path, "utf8").then(value => fields(JSON.parse(value))).catch(() => ({} as Fields));
  return { appVersion: string(info.appVersion) || null, appBuild: string(info.appBuild) || null };
}

async function start(config: Config) {
  const uninstallGuards = installHostProcessGuards();
  // Keep the running code's version even when an app update replaces its files on disk.
  const buildInfo = await readBuildInfo();
  const cwd = process.cwd();
  let settings = { ...config.saved, ...config.overrides };
  const shellEnv = await resolveMacProxyEnv();
  const powerGuard = createPowerGuard();
  const adapters = makeHarnesses([...HARNESS_IDS], cwd, config.directory, { env: shellEnv, approvalMode: settings.approvalMode });
  const router = new MultiHarnessRouter(adapters, cwd, settings.enabledHarnesses);
  const turnPowerKey = (harnessId: string, threadId: string, turnId: string) =>
    `turn:${harnessId || "unknown"}:${threadId}:${turnId || "active"}`;
  const onRouterPowerEvent = (event: OwnerEvent) => {
    const harnessId = string(event.params.harnessId);
    // Passive read-only desktop watcher tracks local desktop chats and cannot run remote turns.
    if (harnessId === "antigravity-desktop") return;
    if (event.method === "harnesses/changed") {
      for (const raw of array(event.params.harnesses)) {
        const harness = fields(raw);
        const id = string(harness.id);
        if (id && (harness.enabled === false || harness.online === false)) {
          powerGuard.clearPrefix(`turn:${id}:`);
        }
      }
      return;
    }
    const threadId = ownerEventThreadId(event);
    if (!threadId) return;
    const turnId = string(event.params.turnId)
      || string(fields(event.params.turn).id)
      || string(fields(event.params.turn).turnId)
      || string(fields(event.params.params).turnId);
    const key = turnPowerKey(harnessId, threadId, turnId);
    switch (event.method) {
      case "turn/started":
        powerGuard.acquire(key);
        break;
      case "item/started":
      case "item/completed":
      case "item/agentMessage/delta":
      case "item/reasoning/textDelta":
        powerGuard.touch(key);
        break;
      case "turn/completed":
        powerGuard.release(key);
        if (!turnId) {
          powerGuard.clearPrefix(`turn:${harnessId || "unknown"}:${threadId}:`);
        } else {
          powerGuard.release(turnPowerKey(harnessId, threadId, ""));
        }
        break;
      default:
        break;
    }
  };
  router.on("event", onRouterPowerEvent);
  const hostName = process.env.OPL_LINK_HOST_NAME || hostname();
  let menuBarState: MenuBarState | undefined;
  let oplAppState: OplAppState | undefined;
  const threadMetaCache = new Map<string, { title: string; workspace?: string; cachedAt: number }>();
  let hydratingRecentThreads: Promise<void> | undefined;
  let lastThreadListHydrateAt = 0;
  let companion: Awaited<ReturnType<typeof createLinkCompanion>> | undefined;
  let direct: Awaited<ReturnType<typeof directListener>>;
  let internet: Awaited<ReturnType<typeof createLinkInternet>> | undefined;
  let stopping = false;
  let handoffServiceAction: "start" | "restart" | undefined;
  let live = false;
  let mutations = Promise.resolve();
  let wake!: () => void;
  const finished = new Promise<void>(resolve => { wake = resolve; });
  const signal = () => { stopping = true; wake(); };
  process.once("SIGTERM", signal);
  process.once("SIGINT", signal);
  const handle: LinkHandler = async (req, res, peer) => {
    if (!companion || stopping) { res.writeHead(503); res.end(); return; }
    await companion.handle(req, res, peer);
  };
  const remoteEnabled = () => !config.localOnly && settings.remoteEnabled;
  const relayStatus = () => ({ origin: settings.relayOrigin, ...(internet?.status() ?? { status: "disabled", enabled: false }) });
  const accountStatus = async () => ({ ...(await (internet?.accountStatus() ?? offlineAccountStatus(config.directory))),
    ...(settings.accountEmail ? { email: settings.accountEmail } : {}) });
  const applyCachedThreadMeta = (items: RecentThread[]): RecentThread[] => items.map(item => {
    if (item.title) return item;
    const cached = threadMetaCache.get(item.id);
    if (!cached) return item;
    const nextWorkspace = item.workspace || cached.workspace;
    return {
      ...item,
      ...(cached.title ? { title: cached.title, name: item.name || cached.title } : {}),
      ...(nextWorkspace ? { workspace: nextWorkspace } : {})
    };
  });
  const maybeHydrateRecentThreads = () => {
    if (stopping || !live || hydratingRecentThreads || !oplAppState) return;
    const now = Date.now();
    const missingIds = oplAppState.recentThreads
      .filter(item => !item.title)
      .map(item => item.id)
      .filter(id => {
        const cached = threadMetaCache.get(id);
        return !cached || (now - cached.cachedAt > (cached.title ? 60_000 : 12_000));
      });
    if (missingIds.length === 0) return;
    hydratingRecentThreads = (async () => {
      try {
        if (now - lastThreadListHydrateAt > 5_000) {
          lastThreadListHydrateAt = now;
          const listed = await router.listThreads({ archived: false, limit: 40 }).catch(() => ({ data: [] }));
          const stamp = Date.now();
          for (const thread of listed.data) {
            const resolved = cleanRecentThreadTitle(thread.name, thread.id) || cleanRecentThreadTitle(thread.preview, thread.id);
            const workspace = (thread.workspace || thread.cwd || "").trim().slice(0, 512) || undefined;
            if (resolved || workspace) {
              threadMetaCache.set(thread.id, { title: resolved, workspace, cachedAt: stamp });
            }
          }
        }
        for (const id of missingIds.slice(0, 4)) {
          if (stopping || threadMetaCache.get(id)?.title) continue;
          try {
            const thread = await router.readThread(id);
            let resolved = cleanRecentThreadTitle(thread.name, thread.id) || cleanRecentThreadTitle(thread.preview, thread.id);
            if (!resolved && Array.isArray(thread.turns)) {
              for (const turn of thread.turns) {
                for (const item of Array.isArray(turn?.items) ? turn.items : []) {
                  if (item?.type === "userMessage") {
                    resolved = cleanRecentThreadTitle(item.text, thread.id);
                    if (resolved) break;
                  }
                }
                if (resolved) break;
              }
            }
            const workspace = (thread.workspace || thread.cwd || "").trim().slice(0, 512) || undefined;
            threadMetaCache.set(id, { title: resolved, workspace, cachedAt: Date.now() });
          } catch {
            threadMetaCache.set(id, { title: "", cachedAt: Date.now() });
          }
        }
        if (threadMetaCache.size > 500) {
          for (const key of [...threadMetaCache.keys()].slice(0, 200)) threadMetaCache.delete(key);
        }
        if (oplAppState) {
          oplAppState = { ...oplAppState, recentThreads: applyCachedThreadMeta(oplAppState.recentThreads) };
        }
      } finally {
        hydratingRecentThreads = undefined;
      }
    })();
  };
  const menuBarSummary = () => {
    if (!isAlive(menuBarState)) menuBarState = undefined;
    return { active: Boolean(menuBarState), singleIconCooperation: menuBarState?.singleIconCooperation ?? settings.singleIconCooperation,
      hidden: menuBarState?.hidden ?? false, ...(menuBarState ? { pid: menuBarState.pid } : {}) };
  };
  const oplAppSummary = () => {
    if (!isAlive(oplAppState)) oplAppState = undefined;
    return { connected: Boolean(oplAppState), runningCount: oplAppState?.runningCount ?? 0,
      windowVisible: oplAppState?.windowVisible ?? false,
      recentThreads: oplAppState ? applyCachedThreadMeta(oplAppState.recentThreads) : [],
      ...(oplAppState ? { pid: oplAppState.pid } : {}) };
  };
  async function updateSettings(patch: Partial<HostConfig>) {
    config.saved = await saveHostConfig(config.directory, { ...config.saved, ...patch });
    settings = normalizeHostConfig({ ...settings, ...patch });
    if (patch.approvalMode !== undefined) for (const adapter of adapters) {
      const configurable = adapter as unknown as { setApprovalMode?: (mode: "auto" | "manual") => void };
      configurable.setApprovalMode?.(patch.approvalMode);
    }
  }
  function mutate(work: () => Promise<unknown>) {
    const result = mutations.then(() => {
      if (stopping) throw new LinkError("link_control_starting", "Host control is stopping", 503);
      return work();
    });
    mutations = result.then(() => {}, () => {});
    return result;
  }
  async function authorizeAccount(request: Fields) {
    if (request.mode === "sign_out") {
      await internet?.signOut();
      await updateSettings({ accountEmail: undefined });
      return { status: "signed_out" };
    }
    if (!internet) throw new LinkError("link_remote_disabled", "Restart the Host without local-only mode to authorize an account", 503);
    const descriptor = internet.identityDescriptor();
    const identity = { deviceId: descriptor.deviceId, name: descriptor.name, publicKey: descriptor.identityKey };
    if (request.mode === "reuse_opl") {
      const reused = await reuseLocalGatewayOrOplForHost({
        identity,
        accessToken: typeof request.accessToken === "string" ? request.accessToken : undefined,
        relayOrigin: settings.relayOrigin,
        includeDeskGrant: true,
      });
      await internet.installEnrollment(reused.credentials);
      await updateSettings({
        remoteEnabled: true,
        ...(reused.email ? { accountEmail: reused.email } : {}),
      });
      await internet.enable();
      if (reused.deskGrantToken) {
        pendingDeskGrant = {
          token: reused.deskGrantToken,
          expiresAt: Date.now() + 110_000,
          ...(reused.deskGrantOrigin ? { origin: reused.deskGrantOrigin } : {}),
        };
      }
      return {
        status: "signed_in",
        ...(reused.email ? { email: reused.email } : {}),
        account: await accountStatus(),
        relay: relayStatus(),
        remoteEnabled: remoteEnabled(),
      };
    }
    if (request.mode !== "gateway_login" && request.mode !== "gateway_2fa") {
      throw new LinkError("invalid_link_control", "Choose an account authorization mode");
    }
    const login = await loginGatewayForHost({ identity, relayOrigin: settings.relayOrigin, includeDeskGrant: true, includeGatewaySession: true,
      ...(request.mode === "gateway_login" ? { email: string(request.email), password: string(request.password) } :
        { tempToken: string(request.tempToken), totpCode: string(request.totpCode) }) });
    if (login.status === "verification_required") return login;
    await internet.installEnrollment(login.credentials);
    await updateSettings({ remoteEnabled: true, accountEmail: login.email });
    await internet.enable();
    if (login.deskGrantToken) {
      pendingDeskGrant = {
        token: login.deskGrantToken,
        expiresAt: Date.now() + 110_000,
        ...(login.deskGrantOrigin ? { origin: login.deskGrantOrigin } : {}),
      };
    }
    return {
      status: "signed_in",
      email: login.email,
      ...("gatewayAccessToken" in login && login.gatewayAccessToken ? { gatewayAccessToken: login.gatewayAccessToken } : {}),
      ...("gatewayRefreshToken" in login && login.gatewayRefreshToken ? { gatewayRefreshToken: login.gatewayRefreshToken } : {}),
    };
  }
  let pendingDeskGrant: { token: string; expiresAt: number; origin?: string } | undefined;
  let crossdeskSidecar: CrossDeskSidecarManager | undefined;
  if (!config.localOnly) {
    const savedCd = await readCrossDeskState(config.directory).catch(() => undefined);
    const endpoint = crossdeskEndpointFromDeskOrigin(settings.deskOrigin);
    crossdeskSidecar = new CrossDeskSidecarManager({
      dataDir: config.directory,
      serverHost: endpoint.host,
      serverPort: endpoint.port,
      mode: savedCd?.mode ?? "auto",
      password: savedCd?.password,
      appVersion: buildInfo.appVersion,
      allowOnDemandDownload: false,
      onReady: async ({ deviceId, password }) => {
        await saveCrossDeskState(config.directory, {
          crossdeskEnabled: true,
          crossdeskDeviceId: deviceId,
          crossdeskPassword: password,
          linkHostId: internet?.identityDescriptor().deviceId,
        }).catch(() => {});
        void triggerDeskSilentSync({ crossdeskId: deviceId, crossdeskPassword: password });
      },
    });
  }
  let deskSyncInFlight: Promise<Awaited<ReturnType<typeof syncDesktopPersistent>> | undefined> | undefined;
  const triggerDeskSilentSync = (override?: { crossdeskId?: string; crossdeskPassword?: string; deskOrigin?: string; grantToken?: string }) => {
    if (stopping || config.localOnly || !settings.desktopAutoConfigure) return Promise.resolve(undefined);
    const activeGrant = pendingDeskGrant && Date.now() < pendingDeskGrant.expiresAt ? pendingDeskGrant : undefined;
    if (deskSyncInFlight) return deskSyncInFlight;
    deskSyncInFlight = (async () => {
      const sidecarStatus = await crossdeskSidecar?.status().catch(() => undefined);
      const linkHostId = internet?.identityDescriptor().deviceId;
      const info = await readDesktopInfo({
        dataDir: config.directory,
        includeSecret: true,
        hostName,
        linkHostId,
        sidecarStatus,
        sidecarPassword: crossdeskSidecar?.getManagedPassword(),
      });
      const targetCrossdeskId = override?.crossdeskId ?? info.crossdesk?.deviceId;
      const targetCrossdeskPwd = override?.crossdeskPassword ?? info.crossdesk?.password;
      const targetRustdeskId = info.deviceId;
      if (!targetCrossdeskId && !targetRustdeskId) return undefined;
      return syncDesktopPersistent({
        dataDir: config.directory,
        deskOrigin: override?.deskOrigin ?? activeGrant?.origin ?? settings.deskOrigin,
        grantToken: override?.grantToken ?? activeGrant?.token,
        linkHostId: info.linkHostId,
        alias: hostName,
        hostname: hostName,
        platform: process.platform,
        crossdeskId: targetCrossdeskId,
        crossdeskPassword: targetCrossdeskPwd,
        rustdeskId: targetRustdeskId,
        rustdeskPassword: info.password,
      });
    })().catch(() => undefined).finally(() => {
      deskSyncInFlight = undefined;
    });
    return deskSyncInFlight;
  };
  let desktopSyncInFlight: Promise<unknown> | undefined;
  const triggerBackgroundDesktopSync = () => {
    if (stopping || config.localOnly || !settings.desktopAutoConfigure) return;
    if (desktopSyncInFlight) return desktopSyncInFlight;
    desktopSyncInFlight = (async () => {
      if (crossdeskSidecar) {
        const savedCd = await readCrossDeskState(config.directory).catch(() => undefined);
        const hasLocalRuntime = await crossdeskSidecar.hasLocalRuntimeAvailable().catch(() => false);
        // Never auto-download opl-crossdesk-host on daemon boot unless the user explicitly enabled Remote Desktop.
        if (savedCd?.enabled === true || (savedCd?.enabled === undefined && hasLocalRuntime)) {
          await crossdeskSidecar.start({
            downloadIfMissing: savedCd?.enabled === true,
          }).catch(() => {});
          const managedPwd = crossdeskSidecar.getManagedPassword();
          const linkHostId = internet?.identityDescriptor().deviceId;
          if (managedPwd || linkHostId) {
            await saveCrossDeskState(config.directory, {
              ...(managedPwd ? { crossdeskPassword: managedPwd } : {}),
              ...(linkHostId ? { linkHostId } : {}),
            }).catch(() => {});
          }
        }
      }
      await autoConfigureRustDesk({
        dataDir: config.directory,
        deskOrigin: settings.deskOrigin,
        installIfMissing: false,
      }).catch(() => {});
      await triggerDeskSilentSync();
    })().catch(() => {}).finally(() => {
      desktopSyncInFlight = undefined;
    });
    return desktopSyncInFlight;
  };
  let control: Awaited<ReturnType<typeof createControlServer>> | undefined;
  try {
    control = await createControlServer(config.directory, async (request, afterReply) => {
      if (!companion || stopping) throw new LinkError("link_control_starting", "Host control is starting", 503);
      switch (request.command) {
        case "status": {
          const [harnesses, account, service, sidecarStatus] = await Promise.all([
            detectedHarnesses(adapters, router), accountStatus(), serviceSummary(config.service),
            crossdeskSidecar?.status().catch(() => undefined) ?? Promise.resolve(undefined),
          ]);
          const desktop = await readDesktopInfo({
            dataDir: config.directory,
            includeSecret: false,
            hostName,
            linkHostId: internet?.identityDescriptor().deviceId,
            sidecarStatus,
            sidecarPassword: crossdeskSidecar?.getManagedPassword(),
          }).catch(() => undefined);
          const { devices } = companion.readDevices();
          return { running: true, ready: live, pid: process.pid, dataDir: config.directory, cwd, hostName, ...buildInfo,
            direct: direct?.endpoint ?? null, remoteEnabled: remoteEnabled(), relay: relayStatus(), config: settings,
            powerGuard: { active: powerGuard.isActive(), activeLeases: powerGuard.activeCount() },
            account, pairedDevices: devices.length, devices, harnesses, service, desktop, menuBar: menuBarSummary(), oplApp: oplAppSummary() };
        }
        case "pair": return companion.createPairing();
        case "devices": return companion.readDevices();
        case "revoke": return companion.revokeDevice(required(request.id, "deviceId"));
        case "enableRemote": return mutate(async () => {
          await updateSettings({ remoteEnabled: true });
          await internet?.enable();
          return { relay: relayStatus(), remoteEnabled: remoteEnabled() };
        });
        case "disableRemote": return mutate(async () => {
          await updateSettings({ remoteEnabled: false });
          await internet?.disable();
          return { relay: relayStatus(), remoteEnabled: remoteEnabled() };
        });
        case "reconnectRemote": return mutate(async () => {
          if (!settings.remoteEnabled) {
            await updateSettings({ remoteEnabled: true });
            await internet?.enable();
          } else await internet?.reconnect();
          return { relay: relayStatus() };
        });
        case "setHarnesses": return mutate(async () => {
          const list = request.harnesses;
          if (!Array.isArray(list) || list.some(id => typeof id !== "string" || !HARNESS_IDS.includes(id))) {
            throw new LinkError("invalid_link_harness", "Choose an array of supported Harness IDs");
          }
          const ids: string[] = [...new Set(list)];
          await updateSettings({ enabledHarnesses: ids });
          await router.setEnabledHarnesses(ids);
          return { harnesses: router.harnesses(), enabledHarnesses: settings.enabledHarnesses };
        });
        case "setPreferences": return mutate(async () => {
          const value = request.singleIconCooperation;
          if (value !== undefined && typeof value !== "boolean") throw new LinkError("invalid_link_request", "singleIconCooperation is invalid");
          const approvalMode = request.approvalMode;
          if (approvalMode !== undefined && approvalMode !== "auto" && approvalMode !== "manual") throw new LinkError("invalid_link_request", "approvalMode is invalid");
          const desktopAutoConfigure = request.desktopAutoConfigure;
          if (desktopAutoConfigure !== undefined && typeof desktopAutoConfigure !== "boolean") throw new LinkError("invalid_link_request", "desktopAutoConfigure is invalid");
          if (value !== undefined) await updateSettings({ singleIconCooperation: value });
          if (approvalMode !== undefined) await updateSettings({ approvalMode });
          if (desktopAutoConfigure !== undefined) await updateSettings({ desktopAutoConfigure });
          return { config: settings };
        });
        case "configureDesktop": return mutate(async () => {
          const rawOrigin = request.deskOrigin === undefined ? settings.deskOrigin : relayOrigin(required(request.deskOrigin, "deskOrigin", 256));
          return autoConfigureRustDesk({
            dataDir: config.directory,
            deskOrigin: rawOrigin,
            installIfMissing: request.installIfMissing === true,
            rotatePassword: request.rotatePassword === true,
            elevatePassword: request.elevatePassword === true,
          });
        });
        case "authorizeAccount": return mutate(async () => {
          const authRes = await authorizeAccount(request);
          if (fields(authRes).status === "signed_in") {
            void triggerBackgroundDesktopSync();
            void triggerDeskSilentSync();
          }
          return authRes;
        });
        case "crossdeskStatus": {
          const sidecarStatus = await crossdeskSidecar?.status().catch(() => undefined);
          return readCrossDeskStatus({
            dataDir: config.directory,
            includeSecret: request.includeSecret === true,
            sidecarStatus,
            sidecarPassword: crossdeskSidecar?.getManagedPassword(),
          });
        }
        case "crossdeskStart": return mutate(async () => {
          if (!crossdeskSidecar) {
            throw new LinkError("link_remote_disabled", "Restart the Host without local-only mode to manage CrossDesk sidecar", 503);
          }
          const mode = request.mode !== undefined ? parseCrossDeskMode(request.mode) : undefined;
          const serverHost = request.host !== undefined ? required(request.host, "host", 253).trim() : undefined;
          const serverPort = request.port !== undefined ? portNumber(String(request.port)) : undefined;
          const rotatePassword = request.rotatePassword === true;
          const asyncInstall = request.asyncInstall === true;
          await saveCrossDeskState(config.directory, {
            crossdeskEnabled: true,
            ...(mode ? { crossdeskSidecarMode: mode } : {}),
            linkHostId: internet?.identityDescriptor().deviceId,
          });
          const started = asyncInstall
            ? await crossdeskSidecar.startAsync({ mode, serverHost, serverPort, rotatePassword })
            : await crossdeskSidecar.start({ mode, serverHost, serverPort, rotatePassword, downloadIfMissing: true });
          const managedPwd = crossdeskSidecar.getManagedPassword();
          if (managedPwd || started.deviceId) {
            await saveCrossDeskState(config.directory, {
              crossdeskEnabled: true,
              ...(mode ? { crossdeskSidecarMode: mode } : {}),
              ...(managedPwd ? { crossdeskPassword: managedPwd } : {}),
              ...(started.deviceId ? { crossdeskDeviceId: started.deviceId } : {}),
              linkHostId: internet?.identityDescriptor().deviceId,
            });
          }
          if (started.connected && started.deviceId && managedPwd) {
            void triggerDeskSilentSync({ crossdeskId: started.deviceId, crossdeskPassword: managedPwd });
          }
          return readCrossDeskStatus({
            dataDir: config.directory,
            includeSecret: false,
            sidecarStatus: started,
            sidecarPassword: managedPwd,
          });
        });
        case "crossdeskStop": return mutate(async () => {
          await saveCrossDeskState(config.directory, { crossdeskEnabled: false });
          const stopped = crossdeskSidecar ? await crossdeskSidecar.stop() : undefined;
          return readCrossDeskStatus({
            dataDir: config.directory,
            includeSecret: false,
            sidecarStatus: stopped,
            sidecarPassword: crossdeskSidecar?.getManagedPassword(),
          });
        });
        case "syncDesk": {
          const rawOrigin = request.deskOrigin === undefined ? undefined : normalizeDeskOrigin(required(request.deskOrigin, "deskOrigin", 256));
          const grantToken = typeof request.grantToken === "string" && request.grantToken.trim() ? request.grantToken.trim() : undefined;
          const res = await triggerDeskSilentSync({
            ...(rawOrigin ? { deskOrigin: rawOrigin } : {}),
            ...(grantToken ? { grantToken } : {}),
          });
          return res ?? { synced: false, warning: "Desk sync skipped (disabled or missing device IDs)", usedStoredSyncToken: false, issuedSyncToken: false };
        }
        case "serviceAction": {
          const action = string(request.action) as ServiceAction;
          if (!SERVICE_ACTIONS.includes(action)) throw new LinkError("invalid_link_control", "Choose a service action");
          const svc = action === "status" ? undefined : await serviceSummary(config.service);
          if (action === "install" && !svc?.active) {
            return mutate(async () => {
              const installed = await manageService("install", config.service, process.platform, homedir(), { deferStart: true });
              handoffServiceAction = "start";
              stopping = true;
              afterReply(wake);
              return installed;
            });
          }
          if (action === "restart" && svc?.installed && !svc.active) {
            return mutate(async () => {
              handoffServiceAction = "restart";
              stopping = true;
              afterReply(wake);
              return { action, accepted: true, handoff: true };
            });
          }
          if (["stop", "restart", "uninstall"].includes(action) && svc?.active) {
            // A managed daemon cannot report the result of an action that stops its own process.
            afterReply(() => {
              const child = spawn(config.service.node, [config.service.cli, "service", action, "--data-dir", config.directory],
                { detached: true, stdio: "ignore" });
              child.on("error", () => console.error("Could not start the OPL Link service command"));
              child.unref();
            });
            return { action, accepted: true };
          }
          return manageService(action, config.service);
        }
        case "menubarHeartbeat":
          menuBarState = { pid: heartbeatPid(request.pid), lastSeenAt: Date.now(),
            singleIconCooperation: typeof request.singleIconCooperation === "boolean" ? request.singleIconCooperation : settings.singleIconCooperation,
            hidden: request.hidden === true };
          return { ok: true, config: settings, oplApp: oplAppSummary() };
        case "oplAppHeartbeat": {
          const pid = heartbeatPid(request.pid);
          const bridgeSocket = await validateBridgeSocket(config.directory, request.bridgeSocket);
          oplAppState = { pid, bridgeSocket, lastSeenAt: Date.now(), windowVisible: request.windowVisible === true,
            runningCount: typeof request.runningCount === "number" && Number.isSafeInteger(request.runningCount) && request.runningCount >= 0
              ? request.runningCount : 0, recentThreads: applyCachedThreadMeta(recentThreads(request.recentThreads)) };
          maybeHydrateRecentThreads();
          return { ok: true, config: settings, menuBar: menuBarSummary() };
        }
        case "oplAppDisconnect":
          oplAppState = undefined;
          return { ok: true };
        case "oplAppAction": {
          const action = string(request.action);
          if (!OPL_APP_ACTIONS.includes(action)) throw new LinkError("invalid_link_control", "Unknown OPL App action");
          const threadId = request.threadId === undefined ? undefined : required(request.threadId, "threadId");
          const app = oplAppSummary().connected ? oplAppState : undefined;
          const offline = () => new LinkError("link_opl_app_offline", "Open OPL App to perform this action", 503);
          if (!app?.bridgeSocket) throw offline();
          const socket = await validateBridgeSocket(config.directory, app.bridgeSocket).catch(() => { throw offline(); });
          if (!socket || !isAlive(oplAppState) || oplAppState?.pid !== app.pid || oplAppState.bridgeSocket !== socket) throw offline();
          return invokePrivateSocket(socket, { action, ...(threadId ? { threadId } : {}) }).catch(error => {
            if (isOffline(error)) throw offline();
            throw error;
          });
        }
        case "shutdown":
          stopping = true;
          afterReply(wake);
          return { ok: true, stopping: true };
        default: throw new LinkError("invalid_link_control", "Unknown control command");
      }
    });
    direct = await directListener(config.port, config.localOnly, handle);
    if (!config.localOnly) internet = await createLinkInternet({ dataDir: config.directory, origin: settings.relayOrigin, handle,
      hostName, enabled: remoteEnabled() });
    companion = await createLinkCompanion({
      hostCore: router,
      dataDir: config.directory,
      direct,
      internet,
      hostName,
      deskOrigin: settings.deskOrigin,
      getCrossDeskSidecarStatus: crossdeskSidecar ? () => crossdeskSidecar!.status() : undefined,
      getCrossDeskPassword: crossdeskSidecar ? () => crossdeskSidecar!.getManagedPassword() : undefined,
      startCrossDeskSidecar: crossdeskSidecar
        ? async opts => {
          await saveCrossDeskState(config.directory, {
            crossdeskEnabled: true,
            linkHostId: internet?.identityDescriptor().deviceId,
          }).catch(() => {});
          return crossdeskSidecar!.start({ rotatePassword: opts?.rotatePassword, downloadIfMissing: true });
        }
        : undefined,
    });
    if (stopping) return;
    await direct?.listen();
    void internet?.start().catch(() => {});
    await router.start();
    live = true;
    void triggerBackgroundDesktopSync();
    const deskSyncTimer = setInterval(() => {
      void triggerDeskSilentSync();
    }, 6 * 60 * 60 * 1000);
    deskSyncTimer.unref();
    if (!stopping) console.log("OPL Link Host is running. Owner control socket: " + control.path);
    try {
      await finished;
    } finally {
      clearInterval(deskSyncTimer);
    }
  } finally {
    stopping = true;
    uninstallGuards();
    process.off("SIGTERM", signal);
    process.off("SIGINT", signal);
    router.off("event", onRouterPowerEvent);
    const results = await Promise.allSettled([control?.close(), direct?.close(), companion?.close(), internet?.close(), router.stop(), powerGuard.stop(), crossdeskSidecar?.stop()]);
    const failure = results.find(result => result.status === "rejected");
    if (failure?.status === "rejected") throw failure.reason;
  }
  if (handoffServiceAction) {
    const child = spawn(config.service.node, [config.service.cli, "service", handoffServiceAction, "--data-dir", config.directory],
      { detached: true, stdio: "ignore" });
    child.on("error", () => console.error("Could not hand off OPL Link Host to system service manager"));
    child.unref();
  }
}

async function status(config: Config, live: boolean) {
  for (let attempt = 0; attempt < (live ? 10 : 1); attempt++) {
    try {
      const running = fields(await invokeControl(config.directory, { command: "status" }));
      return { appVersion: null, appBuild: null, ...running };
    }
    catch (error) {
      if (!isOffline(error) && !["link_control_starting", "link_control_socket_invalid"].includes(errorCode(error) ?? "")) throw error;
      if (live && attempt < 9) { await delay(100); continue; }
      if (live) throw new LinkError("link_daemon_not_running", "No running Host daemon was found", 503);
    }
  }
  const cwd = process.cwd();
  const settings = { ...config.saved, ...config.overrides };
  const adapters = makeHarnesses([...HARNESS_IDS], cwd, config.directory);
  const router = new MultiHarnessRouter(adapters, cwd, settings.enabledHarnesses);
  const hostName = process.env.OPL_LINK_HOST_NAME || hostname();
  const [state, harnesses, service, account, buildInfo, desktop] = await Promise.all([
    readDeviceState(config.directory), detectedHarnesses(adapters, router, true), serviceSummary(config.service),
    offlineAccountStatus(config.directory), readBuildInfo(),
    readDesktopInfo({ dataDir: config.directory, includeSecret: false, hostName }).catch(() => undefined)
  ]);
  const remoteEnabled = !config.localOnly && settings.remoteEnabled;
  const nowMs = Date.now();
  const devices = state?.devices
    .filter(device => !device.revokedAt && Date.parse(device.expiresAt) > nowMs
      && !(isEphemeralDevice(device) && nowMs - Date.parse(device.lastSeenAt) > EPHEMERAL_IDLE_TTL))
    .map(device => projectDevice(device, false)) ?? [];
  return { running: false, ready: false, dataDir: config.directory, cwd, hostName, ...buildInfo,
    direct: null, remoteEnabled, config: settings, service, account: {
    ...account, ...(settings.accountEmail ? { email: settings.accountEmail } : {})
  }, relay: { origin: settings.relayOrigin, status: remoteEnabled ? "stopped" : "disabled",
    enabled: remoteEnabled, credentialFilePresent: account.credentialFilePresent },
  pairedDevices: devices.length, devices, harnesses, desktop };
}

async function probeRelay(origin: string, enabled: boolean) {
  if (!enabled) return { reachable: false, detail: "Remote relay disabled" };
  try {
    const response = await fetch(new URL("/healthz", origin), { method: "GET", redirect: "manual", signal: AbortSignal.timeout(1500) });
    await response.body?.cancel().catch(() => {});
    return { reachable: response.ok, status: response.status, detail: response.ok ? "Relay reachable" : "Relay returned HTTP " + response.status };
  } catch (error) {
    return { reachable: false, detail: error instanceof Error ? error.message : "Relay unreachable" };
  }
}

async function doctor(config: Config) {
  const settings = normalizeHostConfig({ ...config.saved, ...config.overrides });
  const issues: string[] = [];
  const directoryInfo = await lstat(config.directory).catch(() => undefined);
  const dataDir = {
    path: config.directory,
    exists: Boolean(directoryInfo),
    permissions: directoryInfo ? (directoryInfo.mode & 0o777).toString(8).padStart(3, "0") : null,
    ownerOnly: Boolean(directoryInfo?.isDirectory() && (directoryInfo.mode & 0o777) === 0o700),
  };
  if (!dataDir.exists) issues.push("Host data directory does not exist");
  else if (!directoryInfo?.isDirectory() || !dataDir.ownerOnly) issues.push("Host data directory must be an owner-only 0700 directory");

  const credentialInfo = await lstat(join(config.directory, CREDENTIAL_FILE)).catch(() => undefined);
  const account = { ...(await offlineAccountStatus(config.directory)), credentialPrivate: Boolean(credentialInfo?.isFile() && (credentialInfo.mode & 0o777) === 0o600) };
  const remoteEnabled = !config.localOnly && settings.remoteEnabled;
  const relay = { origin: settings.relayOrigin, enabled: remoteEnabled, credentialsPresent: account.credentialFilePresent,
    ...(await probeRelay(settings.relayOrigin, remoteEnabled)) };
  if (remoteEnabled && !account.credentialFilePresent) issues.push("Relay credentials are missing");
  if (account.credentialFilePresent && !account.credentialPrivate) issues.push("Relay credentials must be stored in a private 0600 file");
  if (remoteEnabled && relay.reachable === false && account.credentialFilePresent) issues.push("Relay is unreachable");

  const service = await serviceSummary(config.service);
  let hostRunning = false;
  try { hostRunning = Boolean(fields(await invokeControl(config.directory, { command: "status" })).running); } catch { /* Host may be stopped. */ }
  const serviceFile = string(fields(service).file) || undefined;
  const serviceMatches = service.installed && serviceFile
    ? (await readFile(serviceFile, "utf8").catch(() => "")).includes(config.directory)
    : false;
  const splitBrain = serviceMatches && Boolean(service.active) !== hostRunning;
  if (splitBrain) issues.push("Service state and running Host state disagree");

  const shellEnv = await resolveMacProxyEnv();
  const proxy = process.platform === "darwin"
    ? { detected: Boolean(shellEnv.HTTP_PROXY || shellEnv.HTTPS_PROXY || shellEnv.ALL_PROXY), disabled: process.env.OPL_LINK_DISABLE_SCUTIL_PROXY === "1" }
    : { detected: false, disabled: true, detail: "macOS proxy detection not applicable" };
  const adapters = makeHarnesses([...HARNESS_IDS], process.cwd(), config.directory, { env: shellEnv, approvalMode: settings.approvalMode });
  const enabled = new Set(settings.enabledHarnesses);
  const harnesses = await Promise.all(adapters.map(async adapter => {
    const descriptor = adapter.descriptor();
    if (!enabled.has(descriptor.id)) return { id: descriptor.id, installed: false, handshakeOk: false, authState: "disabled", remediation: "Enable this Harness in Host settings" };
    const probe = (adapter as unknown as { probeHealth?: () => Promise<Fields> }).probeHealth;
    if (probe) {
      const health = await probe.call(adapter);
      const remediation = health.installed && health.handshakeOk ? null : health.detail;
      if ((!descriptor.optional || health.installed) && (!health.installed || !health.handshakeOk)) issues.push(`${descriptor.id}: ${health.detail}`);
      return { id: descriptor.id, ...health, remediation };
    }
    const detected: Fields = await (adapter as unknown as { detect(): Promise<Fields> }).detect().catch(() => ({} as Fields));
    const installed = Boolean(detected.binary || detected.found || detected.home);
    const handshakeOk = Boolean(adapter.descriptor().online);
    const remediation = installed && handshakeOk ? null : (string(detected.statusDetail) || descriptor.statusDetail || "Install or start this Harness");
    if (!installed || !handshakeOk) issues.push(`${descriptor.id}: ${remediation}`);
    return { id: descriptor.id, installed, handshakeOk, authState: "unknown", version: null, detail: remediation, remediation };
  }));
  await Promise.allSettled(adapters.map(adapter => adapter.stop()));
  return { healthy: issues.length === 0, issues, dataDir, account, relay, service: { ...service, hostRunning, splitBrain }, proxy, harnesses };
}

export async function main(args = process.argv.slice(2)) {
  const { values, positionals } = parseArgs({ args, allowPositionals: true, options: {
    help: { type: "boolean", short: "h" }, json: { type: "boolean" }, live: { type: "boolean" },
    "data-dir": { type: "string" }, harnesses: { type: "string" }, relay: { type: "string" },
    "local-only": { type: "boolean" }, "direct-port": { type: "string" }, "approval-mode": { type: "string" },
    host: { type: "string" }, "relay-host": { type: "string" }, api: { type: "string" },
    key: { type: "string" }, password: { type: "string" }, "generate-password": { type: "boolean" },
    install: { type: "boolean" }, "rotate-password": { type: "boolean" }, "elevate-password": { type: "boolean" }, "desk-origin": { type: "string" },
    port: { type: "string" }, "device-id": { type: "string" }, "force-host": { type: "boolean" },
    mode: { type: "string" }, "include-secret": { type: "boolean" }, "grant-token": { type: "string" }
  } });
  const [command, argument, ...extra] = positionals;
  if (!command || command === "help" || values.help) { console.log(help); return; }
  if (extra.length || (argument && command !== "service" && command !== "revoke" && command !== "desktop")) throw new LinkError("invalid_link_cli", "Unexpected argument");
  const directory = resolve(values["data-dir"] ?? process.env.OPL_LINK_HOST_DATA_DIR ?? join(homedir(), ".opl-link-host"));
  const localOnly = Boolean(values["local-only"]);
  const port = portNumber(values["direct-port"]);
  const enabledHarnesses = values.harnesses === undefined ? undefined : chooseHarnesses(values.harnesses);
  const origin = values.relay === undefined ? undefined : relayOrigin(values.relay);
  const approvalValue = values["approval-mode"] === undefined ? undefined : String(values["approval-mode"]);
  if (approvalValue !== undefined && approvalValue !== "auto" && approvalValue !== "manual") throw new LinkError("invalid_link_cli", "Choose approval mode auto or manual");
  const approvalMode: "auto" | "manual" | undefined = approvalValue as "auto" | "manual" | undefined;
  const overrides = { ...(enabledHarnesses ? { enabledHarnesses } : {}), ...(origin ? { relayOrigin: origin } : {}), ...(approvalMode ? { approvalMode } : {}) };
  const service: ServiceOptions = { node: stableNodeExecutable(process.execPath), cli: fileURLToPath(import.meta.url), dataDir: directory,
    cwd: process.cwd(), path: normalizeServicePath(process.env.PATH), args: [
      ...(enabledHarnesses ? ["--harnesses", enabledHarnesses.join(",")] : []), ...(origin ? ["--relay", origin] : []),
      ...(approvalMode ? ["--approval-mode", approvalMode] : []),
      ...(localOnly ? ["--local-only"] : []), ...(port === undefined ? [] : ["--direct-port", String(port)])
    ] };
  const json = (value: unknown) => console.log(JSON.stringify(value, null, 2));
  const control = (command: string, data = {}) => invokeControl(directory, { command, ...data }).catch(error => {
    if (isOffline(error)) throw new LinkError("link_daemon_not_running", "Start the OPL Link Host daemon first", 503);
    throw error;
  });
  switch (command) {
    case "start": await start({ directory, saved: await loadHostConfig(directory), overrides, localOnly, port, service }); return;
    case "doctor": {
      const result = await doctor({ directory, saved: await loadHostConfig(directory), overrides, localOnly, port, service });
      if (values.json) json(result);
      else {
        console.log("OPL Link Host doctor " + (result.healthy ? "healthy" : "action required"));
        for (const issue of result.issues) console.log("- " + issue);
      }
      process.exitCode = result.healthy ? 0 : 1;
      return;
    }
    case "status": {
      const result = fields(await status({ directory, saved: await loadHostConfig(directory), overrides, localOnly, port, service }, Boolean(values.live)));
      if (values.json) json(result);
      else {
        console.log("OPL Link Host " + (result.running ? "running" : "stopped"));
        if (result.appVersion || result.appBuild) console.log("App version " + (result.appVersion ?? "unknown") + " · build " + (result.appBuild ?? "unknown"));
        console.log("Relay " + fields(result.relay).status + " · paired devices " + result.pairedDevices);
        for (const item of Array.isArray(result.harnesses) ? result.harnesses : []) {
          console.log(item.id + "  " + item.mode + "  " + (item.statusDetail ?? item.binary ?? item.home));
        }
      }
      return;
    }
    case "pair": {
      const pairing = fields(await control("pair"));
      if (values.json) json(pairing);
      else {
        console.log(String(pairing.pairingURL));
        console.log("Host fingerprint " + pairing.hostFingerprint);
        console.log("Expires " + pairing.expiresAt);
      }
      return;
    }
    case "devices": {
      const value = fields(await control("devices"));
      if (values.json) json(value);
      else for (const device of Array.isArray(value.devices) ? value.devices : []) console.log(device.id + "\t" + device.name);
      return;
    }
    case "revoke": json(await control("revoke", { id: required(argument, "deviceId") })); return;
    case "desktop": {
      if (argument === "status") {
        const includeSecret = Boolean(values["include-secret"]);
        const liveDesktop = !includeSecret
          ? fields(await invokeControl(directory, { command: "status" }).catch(() => undefined)).desktop
          : undefined;
        const info = (liveDesktop ?? await readDesktopInfo({ dataDir: directory, includeSecret })) as Awaited<ReturnType<typeof readDesktopInfo>>;
        if (values.json) json(info);
        else {
          console.log("RustDesk " + (info.available ? "available" : "unavailable") + (info.deviceId ? " · ID " + info.deviceId : ""));
          if (info.serverHost) console.log("Server " + info.serverHost + (info.apiServer ? " · API " + info.apiServer : ""));
          console.log("Managed password " + (info.hasManagedPassword ? "configured" : "none"));
          if (info.crossdesk) {
            const role = info.crossdesk.managed
              ? (info.crossdesk.connected ? "sidecar connected" : info.crossdesk.running ? "sidecar starting" : "sidecar stopped")
              : info.crossdesk.legacyPreserved
                ? "legacy preserved"
                : info.crossdesk.installed ? "installed" : "not-installed";
            console.log(
              "CrossDesk "
              + role
              + (info.crossdesk.selfHosted && info.crossdesk.serverHost ? ` · ${info.crossdesk.serverHost}:${info.crossdesk.serverPort ?? 443}` : "")
              + (info.crossdesk.deviceId ? ` · ID ${info.crossdesk.deviceId}` : ""),
            );
          }
          if (info.reason) console.log("Note: " + info.reason);
        }
        return;
      }
      if (argument === "configure") {
        if (values.password !== undefined && values["generate-password"]) {
          throw new LinkError("invalid_link_cli", "Choose either --password or --generate-password");
        }
        const host = required(values.host, "host", 253);
        const key = required(values.key, "key", 256);
        const result = await configureRustDesk({
          dataDir: directory,
          host,
          relayHost: values["relay-host"],
          apiServer: values.api,
          key,
          password: values.password,
          generatePassword: Boolean(values["generate-password"]),
        });
        if (values.json) json(result);
        else {
          console.log("Configured RustDesk for " + result.serverHost + (result.deviceId ? " · ID " + result.deviceId : ""));
          console.log("State saved to " + result.stateFile);
          for (const warning of result.warnings) console.log("Warning: " + warning);
        }
        return;
      }
      if (argument === "auto-configure") {
        const saved = await loadHostConfig(directory);
        const deskOriginValue = values["desk-origin"] === undefined
          ? saved.deskOrigin
          : relayOrigin(required(values["desk-origin"], "desk-origin", 256));
        const result = await autoConfigureRustDesk({
          dataDir: directory,
          deskOrigin: deskOriginValue,
          installIfMissing: Boolean(values.install),
          rotatePassword: Boolean(values["rotate-password"]),
          elevatePassword: Boolean(values["elevate-password"]),
        });
        if (values.json) json(result);
        else {
          console.log(
            (result.alreadyConfigured ? "RustDesk already configured for " : "Auto-configured RustDesk for ")
            + result.serverHost
            + (result.deviceId ? " · ID " + result.deviceId : ""),
          );
          if (result.rustdeskConfigPath) console.log("RustDesk2.toml: " + result.rustdeskConfigPath);
          console.log("State saved to " + result.stateFile);
          for (const warning of result.warnings) console.log("Warning: " + warning);
        }
        return;
      }
      if (argument === "crossdesk-configure") {
        const hostValue = values.host === undefined ? DEFAULT_CROSSDESK_HOST : required(values.host, "host", 253);
        const portValue = values.port === undefined ? DEFAULT_CROSSDESK_PORT : portNumber(values.port)!;
        const result = await configureCrossDesk({
          dataDir: directory,
          serverHost: hostValue,
          serverPort: portValue,
          ...(values["device-id"] !== undefined ? { deviceId: required(values["device-id"], "device-id", 32) } : {}),
          forceHost: Boolean(values["force-host"]),
        });
        if (values.json) json(result);
        else {
          console.log(
            (result.preservedExistingHost ? "Preserved existing CrossDesk server " : "Configured CrossDesk for ")
            + `${result.serverHost}:${result.serverPort}`
            + (result.deviceId ? ` · ID ${result.deviceId}` : ""),
          );
          console.log("config.ini: " + result.configPath);
          for (const warning of result.warnings) console.log("Warning: " + warning);
        }
        return;
      }
      if (argument === "crossdesk-status") {
        const includeSecret = Boolean(values["include-secret"]);
        const liveStatus = await invokeControl(directory, { command: "crossdeskStatus", includeSecret }).catch(() => undefined);
        const result = (liveStatus ?? await readCrossDeskStatus({ dataDir: directory, includeSecret })) as Awaited<ReturnType<typeof readCrossDeskStatus>>;
        if (values.json) json(result);
        else {
          const stateLabel = result.managed
            ? (result.connected ? "sidecar connected" : result.running ? "sidecar running" : "sidecar stopped")
            : result.legacyPreserved ? "legacy preserved" : result.installed ? "installed" : "not-installed";
          console.log(
            "CrossDesk " + stateLabel
            + (result.serverHost ? ` · ${result.serverHost}:${result.serverPort ?? 443}` : "")
            + (result.deviceId ? ` · ID ${result.deviceId}` : ""),
          );
          if (includeSecret && result.password) console.log("CrossDesk password: " + result.password);
        }
        return;
      }
      if (argument === "crossdesk-start") {
        const mode = values.mode !== undefined ? parseCrossDeskMode(values.mode) : undefined;
        const portValue = values.port !== undefined ? portNumber(values.port)! : undefined;
        const liveStarted = await invokeControl(directory, {
          command: "crossdeskStart",
          ...(mode ? { mode } : {}),
          ...(values.host !== undefined ? { host: required(values.host, "host", 253) } : {}),
          ...(portValue !== undefined ? { port: portValue } : {}),
          ...(values["rotate-password"] ? { rotatePassword: true } : {}),
        }, 195_000).catch(error => {
          if (isOffline(error)) return undefined;
          throw error;
        });
        if (liveStarted) {
          if (values.json) json(liveStarted);
          else {
            const st = fields(liveStarted);
            console.log("CrossDesk sidecar " + (st.legacyPreserved ? "preserved legacy install" : st.running ? "started" : "not running") + (st.deviceId ? ` · ID ${st.deviceId}` : ""));
          }
          return;
        }
        await saveCrossDeskState(directory, {
          crossdeskEnabled: true,
          ...(mode ? { crossdeskSidecarMode: mode } : {}),
        });
        const offline = await readCrossDeskStatus({ dataDir: directory, includeSecret: false });
        const result = { ...offline, daemonRunning: false, note: "Host daemon is not running; start the Host daemon to supervise the CrossDesk sidecar" };
        if (values.json) json(result);
        else {
          console.log(result.note);
        }
        return;
      }
      if (argument === "crossdesk-stop") {
        const liveStopped = await invokeControl(directory, { command: "crossdeskStop" }).catch(error => {
          if (isOffline(error)) return undefined;
          throw error;
        });
        if (!liveStopped) {
          await saveCrossDeskState(directory, { crossdeskEnabled: false });
        }
        const result = (liveStopped ?? await readCrossDeskStatus({ dataDir: directory, includeSecret: false })) as Awaited<ReturnType<typeof readCrossDeskStatus>>;
        if (values.json) json(result);
        else console.log("CrossDesk sidecar " + (result.running ? "running" : "stopped"));
        return;
      }
      if (argument === "sync-desk") {
        const saved = await loadHostConfig(directory);
        const deskOriginValue = values["desk-origin"] === undefined
          ? saved.deskOrigin
          : normalizeDeskOrigin(required(values["desk-origin"], "desk-origin", 256));
        const grantToken = typeof values["grant-token"] === "string" && values["grant-token"].trim()
          ? values["grant-token"].trim()
          : undefined;
        const liveSync = await invokeControl(directory, {
          command: "syncDesk",
          deskOrigin: deskOriginValue,
          ...(grantToken ? { grantToken } : {}),
        }).catch(error => {
          if (isOffline(error)) return undefined;
          throw error;
        });
        let result: Record<string, unknown>;
        if (liveSync && typeof liveSync === "object") {
          result = liveSync as Record<string, unknown>;
        } else {
          const info = await readDesktopInfo({ dataDir: directory, includeSecret: true });
          const syncRes = await syncDesktopPersistent({
            dataDir: directory,
            deskOrigin: deskOriginValue,
            grantToken,
            linkHostId: info.linkHostId,
            hostname: info.hostname ?? hostname(),
            platform: info.platform ?? process.platform,
            crossdeskId: info.crossdesk?.deviceId,
            crossdeskPassword: info.crossdesk?.password,
            rustdeskId: info.deviceId,
            rustdeskPassword: info.password,
          });
          result = {
            ...syncRes,
            linkHostId: info.linkHostId ?? null,
            crossdeskId: info.crossdesk?.deviceId ?? null,
            rustdeskId: info.deviceId ?? null,
          };
        }
        if (values.json) json(result);
        else {
          console.log(
            result.synced
              ? `Synced host credentials to OPL Desk${result.fleetNodeId ? ` (${String(result.fleetNodeId)})` : ""}`
              : `Desk sync skipped: ${String(result.warning ?? "not configured")}`,
          );
        }
        return;
      }
      throw new LinkError("invalid_link_cli", "Choose desktop status, desktop configure, desktop auto-configure, desktop crossdesk-configure, desktop crossdesk-status, desktop crossdesk-start, desktop crossdesk-stop, or desktop sync-desk");
    }
    case "service": {
      if (!argument || !SERVICE_ACTIONS.includes(argument)) throw new LinkError("invalid_link_cli", "Choose a service action");
      json(await manageService(argument as ServiceAction, service));
      return;
    }
    default: throw new LinkError("invalid_link_cli", "Unknown command. Use --help.");
  }
}

if (process.argv[1] && await realpath(process.argv[1]).catch(() => "") === await realpath(fileURLToPath(import.meta.url)).catch(() => "")) {
  try { await main(); }
  catch (error) {
    console.error(error instanceof Error ? error.message : "OPL Link Host failed");
    process.exitCode = 1;
  }
}
