import type { z } from "zod";
import type WebSocket from "ws";
import type { LinkLoopback, PeerContext } from "./loopback.js";
import type { Fields } from "./types.js";

export interface RemoteIdentity { deviceId: string; publicKey: string; name: string }
export interface RemoteCredentials {
  serverUrl: string; deviceId: string; authorizationMethod: "account";
  accessToken: string; accessTokenExpiresAt: number; refreshToken: string; refreshTokenExpiresAt: number;
}
interface IdentityStore {
  loadOrCreate(name: string): Promise<RemoteIdentity>;
  loadExisting(): Promise<RemoteIdentity | undefined>;
}
interface CredentialStore {
  load(origin: string, id: string): Promise<RemoteCredentials | undefined>;
  save(credentials: RemoteCredentials): Promise<RemoteCredentials>;
  clear(): Promise<void>;
  withRefreshLock<T>(operation: () => Promise<T>): Promise<T>;
}
interface HostApi {
  bindIdentity(identity: RemoteIdentity): void;
  authenticate(identity: RemoteIdentity): Promise<RemoteCredentials>;
  close(): void;
}
interface Controller { close(): Promise<void>; revoke(id: string): Promise<void> }
interface Connection {
  start(): void;
  stop(): Promise<void>;
  isOnline(): boolean;
  isReconnecting(): boolean;
  lastError(): string | undefined;
}
interface Router { handle(message: RemoteMessage): Promise<unknown> }
interface RemoteMessage { type: string; payload?: Fields }
type Logger = Record<"debug" | "info" | "warn" | "error", (...args: unknown[]) => void>;
interface HostModule {
  IdentityStore: new (options: { directory: string; role: "host" }) => IdentityStore;
  ServerCredentialStore: new (directory: string) => CredentialStore;
  HostServerApi: new (origin: string, store: CredentialStore, transport: typeof fetch, role: "host", allowlist: string[]) => HostApi;
  ConnectionController: new (identity: IdentityStore, createRouter: (context: PeerContext) => Router, logger: Logger) => Controller;
  HostServerConnection: new (config: Fields, identity: RemoteIdentity, identities: IdentityStore, api: HostApi,
    controller: Controller, logger: Logger, socket: (url: string) => WebSocket, rtc: () => Promise<unknown>, capabilities: () => string[]) => Connection;
  RpcRouter: new (max: number, logger: Logger, ...handlers: [undefined, undefined, () => string[], undefined, undefined, LinkLoopback]) => Router;
  RpcError: new (code: string, message: string) => Error & { code: string };
  resolveConfig(config: Fields): Fields;
}
type LoopbackInput =
  | { op: "http.open"; id: string; port: number; path: string; method: string; headers: [string, string][]; body?: string }
  | { op: "http.read" | "close" | "ws.read" | "ws.open" | "ws.send"; id: string }
  | { op: "describe" };

// src/ and dist/ are sibling directories of vendor/. The pinned bundles stay byte-identical.
const vendor = new URL("../vendor/dsh-remote/", import.meta.url);
export const remoteHost = () => import(new URL("host.mjs", vendor).href) as Promise<HostModule>;
export const remoteLoopback = () => import(new URL("loopback.mjs", vendor).href) as Promise<{ loopbackRequestSchema: z.ZodType<LoopbackInput> }>;
export const remoteRtc = () => import(new URL("rtc.mjs", vendor).href) as Promise<{
  loadNodeRtcFactory(options: { routeTargets: string[] }): Promise<unknown>;
  loadWeriftFactory(options: { routeTargets: string[] }): Promise<unknown>;
}>;
