import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { array, fields, isRecord, string, type Fields } from "../types.js";

const OPL_GATEWAY_HOSTS = new Set(["gateway.medopl.com", "gflabtoken.cn"]);
const OFFICIAL_OPENAI_HOSTS = new Set(["api.openai.com", "chatgpt.com"]);
const OFFICIAL_GOOGLE_GEMINI_HOSTS = new Set(["generativelanguage.googleapis.com"]);

const UPSTREAM_MATCH_TTL_MS = 30_000;
const UPSTREAM_EMPTY_TTL_MS = 15_000;
const UPSTREAM_FAIL_OPEN_TTL_MS = 10_000;

export const AGY_NON_CHAT_MODEL_RE = /embedding|imagen|tts|veo|aqa|robotics|orchestrator/i;
const AGY_SUPPORTED_GATEWAY_GEMINI_RE = /^gemini-(?:[4-9]|\d{2,})(?:[.-]|$)/i;

export interface UpstreamAccess {
  active: boolean;
  isOplGateway: boolean;
  discoveryBaseUrl: string | null;
  apiKey: string | null;
  unauthenticatedGateway: boolean;
}

export interface UpstreamModelItem {
  id: string;
  displayName?: string;
}

export interface UpstreamCatalogDecision {
  mode: "intersect" | "empty" | "fail_open";
  ids: ReadonlySet<string>;
  items: ReadonlyArray<UpstreamModelItem>;
  expiresAt: number;
}

export type UpstreamCatalogCache = Map<string, UpstreamCatalogDecision>;

function nonEmpty(value: unknown): string | null {
  if (typeof value !== "string") return null;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : null;
}

function parseHostname(rawUrl: string | null): string | null {
  if (!rawUrl) return null;
  try {
    const parsed = new URL(rawUrl);
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") return null;
    return parsed.hostname.toLowerCase();
  } catch {
    return null;
  }
}

export function isOplGatewayBaseUrl(rawUrl: string | null | undefined): boolean {
  const host = parseHostname(nonEmpty(rawUrl));
  return Boolean(host && OPL_GATEWAY_HOSTS.has(host));
}

export function isOfficialOpenAiBaseUrl(rawUrl: string | null | undefined): boolean {
  const host = parseHostname(nonEmpty(rawUrl));
  return Boolean(host && OFFICIAL_OPENAI_HOSTS.has(host));
}

export function isOfficialGoogleGeminiBaseUrl(rawUrl: string | null | undefined): boolean {
  const host = parseHostname(nonEmpty(rawUrl));
  return Boolean(host && OFFICIAL_GOOGLE_GEMINI_HOSTS.has(host));
}

export function normalizeUpstreamModelId(raw: unknown): string {
  return string(raw).replace(/^models\//i, "").trim().toLowerCase();
}

export function isAgyGatewayFallbackModelAdmitted(modelId: string, env?: NodeJS.ProcessEnv): boolean {
  const normalized = string(modelId).replace(/^models\//i, "").trim();
  if (!normalized || !/^gemini(?:-|$)/i.test(normalized)) return false;
  if (AGY_NON_CHAT_MODEL_RE.test(normalized)) return false;
  if (env?.OPL_AGY_ALLOW_LEGACY_MODELS === "1") return true;
  return AGY_SUPPORTED_GATEWAY_GEMINI_RE.test(normalized);
}

function stripTomlComment(line: string): string {
  let quote: '"' | "'" | null = null;
  let escaped = false;
  for (let i = 0; i < line.length; i += 1) {
    const ch = line[i];
    if (quote === '"') {
      if (escaped) escaped = false;
      else if (ch === "\\") escaped = true;
      else if (ch === '"') quote = null;
      continue;
    }
    if (quote === "'") {
      if (ch === "'") quote = null;
      continue;
    }
    if (ch === '"' || ch === "'") {
      quote = ch;
    } else if (ch === "#") {
      return line.slice(0, i);
    }
  }
  return line;
}

function unquoteTomlString(raw: string): string | null {
  const trimmed = raw.trim();
  if (trimmed.length >= 2 && trimmed.startsWith('"') && trimmed.endsWith('"')) {
    try {
      return JSON.parse(trimmed) as string;
    } catch {
      return trimmed.slice(1, -1);
    }
  }
  if (trimmed.length >= 2 && trimmed.startsWith("'") && trimmed.endsWith("'")) {
    return trimmed.slice(1, -1);
  }
  return null;
}

function parseTomlKey(raw: string): string | null {
  const trimmed = raw.trim();
  if (trimmed.startsWith('"') || trimmed.startsWith("'")) {
    return unquoteTomlString(trimmed);
  }
  return /^[A-Za-z0-9_-]+$/.test(trimmed) ? trimmed : null;
}

export interface ParsedCodexProviderConfig {
  base_url?: string;
  experimental_bearer_token?: string;
  env_key?: string;
  name?: string;
  requires_openai_auth?: boolean;
}

export interface ParsedCodexConfig {
  model_provider: string | null;
  model_providers: Record<string, ParsedCodexProviderConfig>;
}

export function parseCodexConfigMinimal(tomlText: string): ParsedCodexConfig {
  const result: ParsedCodexConfig = {
    model_provider: null,
    model_providers: {},
  };
  if (!tomlText.trim()) return result;

  let currentProvider: string | null = null;
  let inOtherTable = false;

  for (const rawLine of tomlText.split(/\r?\n/)) {
    const clean = stripTomlComment(rawLine).trim();
    if (!clean) continue;

    if (clean.startsWith("[")) {
      const headerMatch = /^\[\s*([^\]]+?)\s*\]$/.exec(clean);
      if (!headerMatch) {
        currentProvider = null;
        inOtherTable = true;
        continue;
      }
      const header = headerMatch[1].trim();
      const providerMatch = /^model_providers\.(.+)$/.exec(header);
      if (providerMatch) {
        const providerId = parseTomlKey(providerMatch[1]);
        if (providerId) {
          currentProvider = providerId;
          inOtherTable = false;
          result.model_providers[providerId] ??= {};
          continue;
        }
      }
      currentProvider = null;
      inOtherTable = true;
      continue;
    }

    const eqIndex = clean.indexOf("=");
    if (eqIndex <= 0) continue;
    const key = parseTomlKey(clean.slice(0, eqIndex));
    if (!key) continue;
    const rawValue = clean.slice(eqIndex + 1).trim();

    if (!currentProvider && !inOtherTable) {
      if (key === "model_provider") {
        const str = unquoteTomlString(rawValue);
        if (str) result.model_provider = str;
      }
      continue;
    }

    if (currentProvider) {
      const target = result.model_providers[currentProvider];
      if (key === "requires_openai_auth") {
        if (rawValue === "true") target.requires_openai_auth = true;
        else if (rawValue === "false") target.requires_openai_auth = false;
      } else if (key === "base_url" || key === "experimental_bearer_token" || key === "env_key" || key === "name") {
        const str = unquoteTomlString(rawValue);
        if (str !== null) target[key] = str;
      }
    }
  }

  return result;
}

function readJsonSafe(filePath: string): Fields | null {
  try {
    const parsed: unknown = JSON.parse(readFileSync(filePath, "utf8"));
    return isRecord(parsed) ? parsed : null;
  } catch {
    return null;
  }
}

function extractRpcCodexProvider(rpcConfig: unknown): {
  providerId: string | null;
  provider: ParsedCodexProviderConfig | null;
} {
  const rootCfg = fields(rpcConfig);
  const nestedCfg = fields(rootCfg.config);
  const cfg = Object.keys(nestedCfg).length > 0 ? nestedCfg : rootCfg;
  const providerId = nonEmpty(cfg.model_provider ?? cfg.modelProvider);
  const providersMap = fields(cfg.model_providers ?? cfg.modelProviders);
  if (!providerId || !isRecord(providersMap[providerId])) {
    return { providerId, provider: null };
  }
  const raw = fields(providersMap[providerId]);
  return {
    providerId,
    provider: {
      base_url: nonEmpty(raw.base_url ?? raw.baseUrl) ?? undefined,
      experimental_bearer_token: nonEmpty(raw.experimental_bearer_token ?? raw.experimentalBearerToken) ?? undefined,
      env_key: nonEmpty(raw.env_key ?? raw.envKey) ?? undefined,
      name: nonEmpty(raw.name) ?? undefined,
      requires_openai_auth: typeof raw.requires_openai_auth === "boolean" ? raw.requires_openai_auth : undefined,
    },
  };
}

export function resolveCodexUpstreamAccess(options: {
  codexHome: string;
  env?: NodeJS.ProcessEnv;
  rpcConfig?: unknown;
}): UpstreamAccess {
  const env = options.env ?? process.env;
  let configText = "";
  try {
    configText = readFileSync(join(options.codexHome, "config.toml"), "utf8");
  } catch {
    configText = "";
  }
  const parsedToml = parseCodexConfigMinimal(configText);
  const rpc = extractRpcCodexProvider(options.rpcConfig);
  const auth = readJsonSafe(join(options.codexHome, "auth.json"));

  const envApiKey = nonEmpty(env.OPL_CODEX_API_KEY)
    ?? nonEmpty(env.CODEX_API_KEY)
    ?? nonEmpty(env.OPENAI_API_KEY);
  const authApiKey = nonEmpty(auth?.OPENAI_API_KEY);

  const selectedProviderId = parsedToml.model_provider ?? rpc.providerId;
  const selectedProvider = (selectedProviderId && Object.hasOwn(parsedToml.model_providers, selectedProviderId)
    ? parsedToml.model_providers[selectedProviderId]
    : null) ?? rpc.provider;

  if (selectedProviderId && selectedProvider) {
    const rawUrl = nonEmpty(selectedProvider.base_url)?.replace(/\/+$/, "") ?? null;
    if (rawUrl && parseHostname(rawUrl) && !isOfficialOpenAiBaseUrl(rawUrl)) {
      const envKeyName = nonEmpty(selectedProvider.env_key);
      const providerEnvKey = envKeyName ? nonEmpty(env[envKeyName]) : null;
      const apiKey = nonEmpty(selectedProvider.experimental_bearer_token)
        ?? providerEnvKey
        ?? authApiKey
        ?? envApiKey;
      const isOplGateway = isOplGatewayBaseUrl(rawUrl);
      return {
        active: true,
        isOplGateway,
        discoveryBaseUrl: rawUrl,
        apiKey,
        unauthenticatedGateway: Boolean(isOplGateway && !apiKey),
      };
    }
  }

  const envBaseUrl = (nonEmpty(env.OPL_CODEX_BASE_URL) ?? nonEmpty(env.OPENAI_BASE_URL))?.replace(/\/+$/, "") ?? null;
  if (envBaseUrl && parseHostname(envBaseUrl) && !isOfficialOpenAiBaseUrl(envBaseUrl)) {
    const apiKey = authApiKey ?? envApiKey;
    const isOplGateway = isOplGatewayBaseUrl(envBaseUrl);
    return {
      active: true,
      isOplGateway,
      discoveryBaseUrl: envBaseUrl,
      apiKey,
      unauthenticatedGateway: Boolean(isOplGateway && !apiKey),
    };
  }

  return {
    active: false,
    isOplGateway: false,
    discoveryBaseUrl: null,
    apiKey: null,
    unauthenticatedGateway: false,
  };
}

function readAgySettingsGateway(agyHome: string, env: NodeJS.ProcessEnv): { baseUrl: string | null; apiKey: string | null } {
  const candidates: string[] = [];
  const geminiHome = nonEmpty(env.GEMINI_HOME);
  if (geminiHome) {
    candidates.push(join(geminiHome, ".gemini", "settings.json"), join(geminiHome, "settings.json"));
  }
  candidates.push(join(agyHome, "settings.json"));

  for (const filePath of candidates) {
    const doc = readJsonSafe(filePath);
    if (!doc) continue;
    const nestedEnv = fields(doc.env);
    const baseUrl = nonEmpty(nestedEnv.GOOGLE_GEMINI_BASE_URL)
      ?? nonEmpty(nestedEnv.GEMINI_BASE_URL)
      ?? nonEmpty(doc.googleGeminiBaseUrl)
      ?? nonEmpty(doc.geminiBaseUrl)
      ?? nonEmpty(doc.baseUrl);
    const apiKey = nonEmpty(nestedEnv.GEMINI_API_KEY)
      ?? nonEmpty(nestedEnv.GOOGLE_API_KEY)
      ?? nonEmpty(doc.geminiApiKey)
      ?? nonEmpty(doc.apiKey);
    if (baseUrl || apiKey) {
      return { baseUrl, apiKey };
    }
  }
  return { baseUrl: null, apiKey: null };
}

export function resolveAgyUpstreamAccess(options: {
  agyHome: string;
  env?: NodeJS.ProcessEnv;
}): UpstreamAccess {
  const env = options.env ?? process.env;
  const fromSettings = readAgySettingsGateway(options.agyHome, env);
  const rawBaseUrl = nonEmpty(env.GOOGLE_GEMINI_BASE_URL)
    ?? nonEmpty(env.GEMINI_BASE_URL)
    ?? fromSettings.baseUrl;
  const apiKey = nonEmpty(env.GEMINI_API_KEY)
    ?? nonEmpty(env.GOOGLE_API_KEY)
    ?? fromSettings.apiKey;

  if (!rawBaseUrl || !parseHostname(rawBaseUrl) || isOfficialGoogleGeminiBaseUrl(rawBaseUrl)) {
    return {
      active: false,
      isOplGateway: false,
      discoveryBaseUrl: null,
      apiKey: null,
      unauthenticatedGateway: false,
    };
  }

  const normalizedUrl = rawBaseUrl.replace(/\/+$/, "").replace(/\/(v1beta|v1)$/i, "");
  const isOplGateway = isOplGatewayBaseUrl(normalizedUrl);
  return {
    active: true,
    isOplGateway,
    discoveryBaseUrl: normalizedUrl,
    apiKey,
    unauthenticatedGateway: Boolean(isOplGateway && !apiKey),
  };
}

function candidateModelsUrls(baseUrl: string, kind: "codex" | "agy"): string[] {
  const trimmed = baseUrl.replace(/\/+$/, "");
  if (kind === "codex") {
    if (/\/(v1|v1beta)$/i.test(trimmed)) return [`${trimmed}/models`];
    return [`${trimmed}/v1/models`, `${trimmed}/models`];
  }
  if (/\/(v1beta|v1)$/i.test(trimmed)) return [`${trimmed}/models`];
  return [`${trimmed}/v1beta/models`, `${trimmed}/v1/models`, `${trimmed}/models`];
}

export async function queryUpstreamCatalog(options: {
  access: UpstreamAccess;
  kind: "codex" | "agy";
  fetchImpl?: typeof globalThis.fetch;
  cache?: UpstreamCatalogCache;
}): Promise<UpstreamCatalogDecision> {
  const { access, kind } = options;
  const fetchImpl = options.fetchImpl ?? globalThis.fetch;
  if (!access.active) {
    return { mode: "fail_open", ids: new Set(), items: [], expiresAt: 0 };
  }
  if (access.unauthenticatedGateway) {
    return { mode: "empty", ids: new Set(), items: [], expiresAt: 0 };
  }
  if (!access.discoveryBaseUrl || typeof fetchImpl !== "function") {
    return { mode: "fail_open", ids: new Set(), items: [], expiresAt: 0 };
  }

  const keyHash = access.apiKey
    ? createHash("sha256").update(access.apiKey).digest("hex").slice(0, 16)
    : "nokey";
  const cacheKey = `${kind}::${access.discoveryBaseUrl}::${keyHash}`;
  const now = Date.now();
  const cached = options.cache?.get(cacheKey);
  if (cached && cached.expiresAt > now) {
    return cached;
  }

  const headers: Record<string, string> = {};
  if (access.apiKey) {
    headers.Authorization = `Bearer ${access.apiKey}`;
    if (kind === "agy") {
      headers["x-goog-api-key"] = access.apiKey;
    }
  }

  const urls = candidateModelsUrls(access.discoveryBaseUrl, kind);
  for (const url of urls) {
    try {
      const res = await fetchImpl(url, {
        method: "GET",
        headers,
        signal: AbortSignal.timeout(3_500),
      });
      if (res?.ok) {
        const payload = fields(await res.json());
        const hasDataList = Array.isArray(payload.data);
        const hasModelsList = Array.isArray(payload.models);
        if (hasDataList || hasModelsList) {
          const rawList = hasDataList ? array(payload.data) : array(payload.models);
          const ids = new Set<string>();
          const items: UpstreamModelItem[] = [];
          for (const rawItem of rawList) {
            const obj = fields(rawItem);
            const rawId = string(obj.id || obj.model || obj.name).replace(/^models\//i, "").trim();
            const norm = rawId.toLowerCase();
            if (!norm) continue;
            if (!ids.has(norm)) {
              ids.add(norm);
              const displayName = string(obj.displayName).trim() || undefined;
              items.push({ id: rawId, ...(displayName ? { displayName } : {}) });
            }
          }
          if (ids.size > 0) {
            const decision: UpstreamCatalogDecision = {
              mode: "intersect",
              ids,
              items,
              expiresAt: Date.now() + UPSTREAM_MATCH_TTL_MS,
            };
            options.cache?.set(cacheKey, decision);
            return decision;
          }
          if (access.isOplGateway) {
            const decision: UpstreamCatalogDecision = {
              mode: "empty",
              ids: new Set(),
              items: [],
              expiresAt: Date.now() + UPSTREAM_EMPTY_TTL_MS,
            };
            options.cache?.set(cacheKey, decision);
            return decision;
          }
        }
      } else if ((res?.status === 401 || res?.status === 403) && access.isOplGateway) {
        const decision: UpstreamCatalogDecision = {
          mode: "empty",
          ids: new Set(),
          items: [],
          expiresAt: Date.now() + UPSTREAM_EMPTY_TTL_MS,
        };
        options.cache?.set(cacheKey, decision);
        return decision;
      }
    } catch {
      // Fail-open on network timeouts or transient errors.
    }
  }

  const fallback: UpstreamCatalogDecision = {
    mode: "fail_open",
    ids: new Set(),
    items: [],
    expiresAt: Date.now() + UPSTREAM_FAIL_OPEN_TTL_MS,
  };
  options.cache?.set(cacheKey, fallback);
  return fallback;
}
