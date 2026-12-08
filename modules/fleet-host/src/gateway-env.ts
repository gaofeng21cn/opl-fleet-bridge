import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

export interface CustomBackendConfig {
  label?: string;
  description?: string;
  binary?: string;
  env_var?: string;
  args?: string[];
  extra_args?: string[];
  prompt_via?: 'arg' | 'stdin';
  model_flag?: string;
  profile_flag?: string;
  env?: Record<string, string>;
}

export interface RawGatewaySection {
  base_url?: string;
  baseUrl?: string;
  claude_api_key?: string;
  claudeApiKey?: string;
  claude_base_url?: string;
  claudeBaseUrl?: string;
  gemini_api_key?: string;
  geminiApiKey?: string;
  gemini_base_url?: string;
  geminiBaseUrl?: string;
  openai_api_key?: string;
  openaiApiKey?: string;
  openai_base_url?: string;
  openaiBaseUrl?: string;
  require_claude_gateway?: boolean;
  requireClaudeGateway?: boolean;
}

export interface RawMcpPolicySection {
  approval_policy?: 'unattended' | 'strict' | string;
  unattended?: boolean;
  http_enabled?: boolean;
  http_port?: number;
  http_host?: string;
  auto_provision?: boolean;
  auto_approve_ui?: boolean;
}

export interface RawCompanionConfigFile extends RawGatewaySection {
  gateway?: RawGatewaySection;
  mcp?: RawMcpPolicySection;
  unattended_mcp_hints?: boolean;
  claude?: {
    require_gateway?: boolean;
    requireGateway?: boolean;
  };
  backends?: Record<string, CustomBackendConfig>;
}

export interface ResolvedGatewayConfig {
  configPath: string;
  baseUrl: string | null;
  claude: {
    apiKey: string | null;
    baseUrl: string | null;
    requireGateway: boolean;
  };
  gemini: {
    apiKey: string | null;
    baseUrl: string | null;
  };
  openai: {
    apiKey: string | null;
    baseUrl: string | null;
  };
}

export interface BackendGatewayOverrides {
  env: Record<string, string>;
  extraArgs: string[];
}

export interface GatewayInspection {
  config_path: string;
  config_exists: boolean;
  default_base_url: string | null;
  claude_require_gateway: boolean;
  claude_gateway_override: boolean;
  claude_gateway_ready: boolean;
  claude_base_url: string | null;
  agy_gateway_override: boolean;
  agy_base_url: string | null;
  codex_gateway_override: boolean;
  codex_base_url: string | null;
  custom_backends: string[];
  claude_note: string;
  codex_note: string;
  dsh_note: string;
}

const BUILTIN_BACKEND_IDS = new Set(['codex', 'claude', 'agy', 'dsh', 'mock']);

export function unwrapSandboxHome(rawHome: string | undefined | null): string {
  const trimmed = String(rawHome || '').trim();
  const match = /^(\/(?:Users|home)\/[^/]+)\/\.gemini(?:\/|$)/.exec(trimmed);
  return match ? match[1] : trimmed;
}

export function getCompanionConfigPath(): string {
  if (process.env.OPL_COMPANION_CONFIG_PATH) {
    return process.env.OPL_COMPANION_CONFIG_PATH;
  }
  if (process.env.OPL_GATEWAY_CONFIG_PATH) {
    return process.env.OPL_GATEWAY_CONFIG_PATH;
  }
  const home = unwrapSandboxHome(process.env.OPL_USER_HOME || process.env.HOME || os.homedir());
  const preferredConfig = path.join(home, '.config', 'opl-gemini-companion', 'config.json');
  if (fs.existsSync(preferredConfig)) return preferredConfig;
  const legacyGateway = path.join(home, '.config', 'opl-gemini-companion', 'gateway.json');
  if (fs.existsSync(legacyGateway)) return legacyGateway;
  const legacyBridge = path.join(home, '.config', 'opl-gemini-mac-bridge', 'gateway.json');
  if (fs.existsSync(legacyBridge)) return legacyBridge;
  return preferredConfig;
}

export function getGatewayConfigPath(): string {
  return getCompanionConfigPath();
}

export function loadCompanionConfig(): RawCompanionConfigFile {
  const filePath = getCompanionConfigPath();
  try {
    const raw = fs.readFileSync(filePath, 'utf8');
    const parsed: unknown = JSON.parse(raw);
    return parsed && typeof parsed === 'object' ? (parsed as RawCompanionConfigFile) : {};
  } catch {
    return {};
  }
}

function nonEmptyString(value: unknown): string | null {
  if (typeof value !== 'string') return null;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : null;
}

function stripTrailingV1(url: string | null | undefined): string | null {
  const clean = nonEmptyString(url);
  if (!clean) return null;
  return clean.replace(/\/+$/, '').replace(/\/v1$/i, '');
}

function ensureTrailingV1(url: string | null | undefined): string | null {
  const clean = nonEmptyString(url);
  if (!clean) return null;
  const trimmed = clean.replace(/\/+$/, '');
  return /\/v1$/i.test(trimmed) ? trimmed : `${trimmed}/v1`;
}

function parseOptionalBoolEnv(raw: string | undefined): boolean | undefined {
  if (typeof raw !== 'string') return undefined;
  const normalized = raw.trim().toLowerCase();
  if (normalized === '1' || normalized === 'true') return true;
  if (normalized === '0' || normalized === 'false') return false;
  return undefined;
}

function resolveClaudeRequireGateway(fileCfg: RawCompanionConfigFile): boolean {
  const explicitRequire = parseOptionalBoolEnv(process.env.OPL_CLAUDE_REQUIRE_GATEWAY);
  if (explicitRequire !== undefined) return explicitRequire;

  const legacyAllowNonGateway = parseOptionalBoolEnv(process.env.OPL_CLAUDE_ALLOW_NON_GATEWAY);
  if (legacyAllowNonGateway !== undefined) return !legacyAllowNonGateway;

  const gw = fileCfg.gateway;
  const fromFile =
    gw?.require_claude_gateway ??
    gw?.requireClaudeGateway ??
    fileCfg.require_claude_gateway ??
    fileCfg.requireClaudeGateway ??
    fileCfg.claude?.require_gateway ??
    fileCfg.claude?.requireGateway;
  return fromFile === true;
}

function pickGatewayString(
  envValue: string | undefined,
  gw: RawGatewaySection | undefined,
  fileCfg: RawCompanionConfigFile,
  snakeKey: keyof RawGatewaySection,
  camelKey: keyof RawGatewaySection,
): string | null {
  return (
    nonEmptyString(envValue) ||
    nonEmptyString(gw?.[snakeKey]) ||
    nonEmptyString(gw?.[camelKey]) ||
    nonEmptyString(fileCfg[snakeKey]) ||
    nonEmptyString(fileCfg[camelKey]) ||
    null
  );
}

export function resolveGatewayConfig(): ResolvedGatewayConfig {
  const fileCfg = loadCompanionConfig();
  const gw = fileCfg.gateway;

  const baseUrl = pickGatewayString(
    process.env.OPL_GATEWAY_BASE_URL,
    gw,
    fileCfg,
    'base_url',
    'baseUrl',
  );

  const claudeKey =
    pickGatewayString(
      process.env.OPL_GATEWAY_CLAUDE_API_KEY,
      gw,
      fileCfg,
      'claude_api_key',
      'claudeApiKey',
    ) ||
    (nonEmptyString(process.env.ANTHROPIC_BASE_URL) && nonEmptyString(process.env.ANTHROPIC_API_KEY)
      ? nonEmptyString(process.env.ANTHROPIC_API_KEY)
      : null);

  const claudeBaseUrl = stripTrailingV1(
    pickGatewayString(
      process.env.OPL_GATEWAY_CLAUDE_BASE_URL,
      gw,
      fileCfg,
      'claude_base_url',
      'claudeBaseUrl',
    ) ||
      nonEmptyString(process.env.ANTHROPIC_BASE_URL) ||
      baseUrl,
  );

  const geminiKey = pickGatewayString(
    process.env.OPL_GATEWAY_GEMINI_API_KEY,
    gw,
    fileCfg,
    'gemini_api_key',
    'geminiApiKey',
  );

  const geminiBaseUrl = stripTrailingV1(
    pickGatewayString(
      process.env.OPL_GATEWAY_GEMINI_BASE_URL,
      gw,
      fileCfg,
      'gemini_base_url',
      'geminiBaseUrl',
    ) || baseUrl,
  );

  const openaiKey = pickGatewayString(
    process.env.OPL_GATEWAY_OPENAI_API_KEY,
    gw,
    fileCfg,
    'openai_api_key',
    'openaiApiKey',
  );

  const openaiBaseUrl = ensureTrailingV1(
    pickGatewayString(
      process.env.OPL_GATEWAY_OPENAI_BASE_URL,
      gw,
      fileCfg,
      'openai_base_url',
      'openaiBaseUrl',
    ) || baseUrl,
  );

  return {
    configPath: getCompanionConfigPath(),
    baseUrl,
    claude: {
      apiKey: claudeKey,
      baseUrl: claudeBaseUrl,
      requireGateway: resolveClaudeRequireGateway(fileCfg),
    },
    gemini: {
      apiKey: geminiKey,
      baseUrl: geminiBaseUrl,
    },
    openai: {
      apiKey: openaiKey,
      baseUrl: openaiBaseUrl,
    },
  };
}

function readCustomBackendOverrides(
  fileCfg: RawCompanionConfigFile,
  backendId: string,
): BackendGatewayOverrides {
  const entry = fileCfg.backends?.[backendId];
  if (!entry || typeof entry !== 'object') {
    return { env: {}, extraArgs: [] };
  }
  const env: Record<string, string> = {};
  if (entry.env && typeof entry.env === 'object') {
    for (const [key, val] of Object.entries(entry.env)) {
      if (typeof val === 'string') {
        env[key] = val;
      }
    }
  }
  const extraArgs = Array.isArray(entry.extra_args)
    ? entry.extra_args.filter((arg): arg is string => typeof arg === 'string')
    : [];
  return { env, extraArgs };
}

/**
 * Resolve optional API gateway / environment overrides and extra CLI flags per backend.
 * By default, every CLI inherits its native local authentication and configuration.
 */
export function resolveBackendGatewayOverrides(backendId: string): BackendGatewayOverrides {
  const fileCfg = loadCompanionConfig();
  const cfg = resolveGatewayConfig();
  const providerEnv: Record<string, string> = {};
  const providerExtraArgs: string[] = [];

  if (backendId === 'claude') {
    if (cfg.claude.requireGateway && (!cfg.claude.apiKey || !cfg.claude.baseUrl)) {
      throw new Error(
        `Claude Code (claude) has require_gateway enabled, but no custom gateway API key and base URL were configured. ` +
          `Set OPL_GATEWAY_CLAUDE_API_KEY and OPL_GATEWAY_BASE_URL (or configure ${cfg.configPath}), ` +
          `or unset OPL_CLAUDE_REQUIRE_GATEWAY to use local Claude Code auth.`,
      );
    }
    if (cfg.claude.apiKey) {
      providerEnv.ANTHROPIC_API_KEY = cfg.claude.apiKey;
      if (cfg.claude.baseUrl) {
        providerEnv.ANTHROPIC_BASE_URL = cfg.claude.baseUrl;
        providerEnv.CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = '1';
      }
    }
  } else if (backendId === 'agy') {
    if (cfg.gemini.apiKey) {
      providerEnv.GEMINI_API_KEY = cfg.gemini.apiKey;
      providerEnv.AGY_CLI_DISABLE_AUTO_UPDATE = 'true';
      if (cfg.gemini.baseUrl) {
        providerEnv.GOOGLE_GEMINI_BASE_URL = cfg.gemini.baseUrl;
      }
      providerExtraArgs.push('--settings', '{"modelProvider":"gemini"}');
    }
  } else if (backendId === 'codex') {
    if (cfg.openai.apiKey) {
      providerEnv.OPENAI_API_KEY = cfg.openai.apiKey;
      if (cfg.openai.baseUrl) {
        providerEnv.OPENAI_BASE_URL = cfg.openai.baseUrl;
      }
    }
  }

  const custom = readCustomBackendOverrides(fileCfg, backendId);
  return {
    env: {
      ...providerEnv,
      ...custom.env,
    },
    extraArgs: [...providerExtraArgs, ...custom.extraArgs],
  };
}

export function inspectGatewayConfig(): GatewayInspection {
  const fileCfg = loadCompanionConfig();
  const cfg = resolveGatewayConfig();
  const customBackends =
    fileCfg.backends && typeof fileCfg.backends === 'object'
      ? Object.entries(fileCfg.backends)
          .filter(
            ([id, def]) =>
              !BUILTIN_BACKEND_IDS.has(id) &&
              Boolean(def && typeof def === 'object' && nonEmptyString(def.binary)),
          )
          .map(([id]) => id)
      : [];

  return {
    config_path: cfg.configPath,
    config_exists: fs.existsSync(cfg.configPath),
    default_base_url: cfg.baseUrl,
    claude_require_gateway: cfg.claude.requireGateway,
    claude_gateway_override: Boolean(cfg.claude.apiKey),
    claude_gateway_ready: Boolean(cfg.claude.apiKey && cfg.claude.baseUrl),
    claude_base_url: cfg.claude.baseUrl,
    agy_gateway_override: Boolean(cfg.gemini.apiKey),
    agy_base_url: cfg.gemini.baseUrl,
    codex_gateway_override: Boolean(cfg.openai.apiKey),
    codex_base_url: cfg.openai.baseUrl,
    custom_backends: customBackends,
    claude_note: 'Inherits local Claude Code authentication/environment by default',
    codex_note: 'Inherits ~/.codex/config.toml and system credentials when override is unset',
    dsh_note: 'Optional backend; inherits ~/.dsh credentials when installed',
  };
}
