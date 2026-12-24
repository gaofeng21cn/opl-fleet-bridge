import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { loadCompanionConfig, unwrapSandboxHome } from './gateway-env.ts';

export { unwrapSandboxHome };

export type McpApprovalPolicy = 'unattended' | 'strict';
export type McpClientId = 'gemini' | 'claude' | 'codex' | 'cursor';
export type McpClientServiceDomain = 'runner' | 'remote' | 'desktop';
export type GeminiMcpServicePreset = 'default' | 'remote_only';
export type ClientServiceAllowlistMap = Partial<Record<McpClientId, McpClientServiceDomain[]>>;

export const VALID_MCP_CLIENTS: readonly McpClientId[] = ['gemini', 'claude', 'codex', 'cursor'];
export const VALID_MCP_SERVICE_DOMAINS: readonly McpClientServiceDomain[] = ['runner', 'remote', 'desktop'];
export const DEFAULT_CLIENT_SERVICE_DOMAINS: Record<McpClientId, readonly McpClientServiceDomain[]> = {
  gemini: ['runner', 'remote', 'desktop'],
  claude: ['runner', 'remote', 'desktop'],
  codex: ['remote', 'desktop'],
  cursor: ['runner', 'remote', 'desktop'],
};
export const GEMINI_SERVICE_PRESET_DOMAINS: Record<GeminiMcpServicePreset, readonly McpClientServiceDomain[]> = {
  default: ['runner', 'remote', 'desktop'],
  remote_only: ['remote'],
};

export interface McpToolAnnotations {
  readOnlyHint?: boolean;
  destructiveHint?: boolean;
  idempotentHint?: boolean;
  openWorldHint?: boolean;
  [key: string]: unknown;
}

export interface McpToolDefinition {
  name?: string;
  title?: string;
  description?: string;
  annotations?: McpToolAnnotations;
  inputSchema?: Record<string, unknown>;
  [key: string]: unknown;
}

export interface PersistedMcpPolicyState {
  schema: 'opl.fleet.host.mcp-policy.v1';
  approval_policy: McpApprovalPolicy;
  auto_approve_ui?: boolean;
  auto_provision_clients?: boolean;
  client_services?: ClientServiceAllowlistMap;
  updated_at: string;
}

export const READ_ONLY_DESKTOP_TOOL_PATTERN =
  /^(list_|get_|read_|check_|verify_|health_|agent_display|zoom|page|scroll|move_cursor|clipboard_read|capture|screenshot|snapshot|inspect|status|doctor|find_|query_|parse_visual_regions|cua_get_|browser_get_|browser_list_|browser_screenshot)/i;

export const STRICT_DESTRUCTIVE_DESKTOP_TOOL_PATTERN =
  /^(?:delete_|remove_|erase_|wipe_|format_|uninstall_)|^(?:kill_app|install_ffmpeg|install_extension)$/i;

function normalizePolicyToken(raw: unknown): McpApprovalPolicy | undefined {
  if (typeof raw === 'boolean') {
    return raw ? 'unattended' : 'strict';
  }
  if (typeof raw !== 'string') return undefined;
  const lower = raw.trim().toLowerCase();
  if (!lower) return undefined;
  if (['unattended', 'auto', 'allow', 'non-destructive', '1', 'true', 'yes', 'on'].includes(lower)) {
    return 'unattended';
  }
  if (['strict', 'standard', 'confirm', 'prompt', '0', 'false', 'no', 'off'].includes(lower)) {
    return 'strict';
  }
  return undefined;
}

export function normalizeGeminiServicePreset(raw: unknown): GeminiMcpServicePreset | undefined {
  if (typeof raw !== 'string') return undefined;
  const lower = raw.trim().toLowerCase().replace(/[\s-]+/g, '_');
  if (!lower) return undefined;
  if (['default', 'all', 'full', 'standard'].includes(lower)) {
    return 'default';
  }
  if (['remote_only', 'remote_compute_only', 'remote'].includes(lower)) {
    return 'remote_only';
  }
  return undefined;
}

export function normalizeClientServiceDomains(raw: unknown): McpClientServiceDomain[] | undefined {
  const tokens = Array.isArray(raw)
    ? raw
    : typeof raw === 'string'
      ? raw.split(',').map((s) => s.trim()).filter(Boolean)
      : null;
  if (!tokens) return undefined;
  const seen = new Set<McpClientServiceDomain>();
  const ordered: McpClientServiceDomain[] = [];
  for (const item of tokens) {
    if (typeof item !== 'string') continue;
    const lower = item.trim().toLowerCase();
    let domain: McpClientServiceDomain | undefined;
    if (lower === 'runner' || lower === 'opl-agent-runner' || lower === 'agent-runner') {
      domain = 'runner';
    } else if (lower === 'remote' || lower === 'opl-remote-compute' || lower === 'remote-compute') {
      domain = 'remote';
    } else if (lower === 'desktop' || lower === 'opl-desktop-control' || lower === 'desktop-control') {
      domain = 'desktop';
    }
    if (domain && !seen.has(domain)) {
      seen.add(domain);
      ordered.push(domain);
    }
  }
  return ordered.length > 0 ? ordered : undefined;
}

export function normalizeClientServicesMap(raw: unknown): ClientServiceAllowlistMap | undefined {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return undefined;
  const result: ClientServiceAllowlistMap = {};
  for (const client of VALID_MCP_CLIENTS) {
    const entry = (raw as Record<string, unknown>)[client];
    const normalized = normalizeClientServiceDomains(entry);
    if (normalized && normalized.length > 0) {
      result[client] = normalized;
    }
  }
  return Object.keys(result).length > 0 ? result : undefined;
}

export function inferGeminiServicePreset(
  domains: readonly McpClientServiceDomain[],
): GeminiMcpServicePreset | 'custom' {
  const uniq = new Set(domains);
  if (uniq.size === 1 && uniq.has('remote')) return 'remote_only';
  if (uniq.size === 3 && uniq.has('runner') && uniq.has('remote') && uniq.has('desktop')) {
    return 'default';
  }
  return 'custom';
}

export function resolveClientAllowedDomains(
  client: McpClientId,
  options?: {
    explicitDomains?: readonly McpClientServiceDomain[];
    geminiPreset?: GeminiMcpServicePreset;
    explicitHome?: string;
  },
): McpClientServiceDomain[] {
  const fromExplicit = normalizeClientServiceDomains(options?.explicitDomains);
  if (fromExplicit && fromExplicit.length > 0) {
    return fromExplicit;
  }
  if (client === 'gemini' && options?.geminiPreset) {
    return [...GEMINI_SERVICE_PRESET_DOMAINS[options.geminiPreset]];
  }
  const persisted = readPersistedMcpPolicyState(options?.explicitHome);
  const fromPersisted = persisted.client_services?.[client];
  if (fromPersisted && fromPersisted.length > 0) {
    return [...fromPersisted];
  }
  return [...DEFAULT_CLIENT_SERVICE_DOMAINS[client]];
}

export function getPersistentMcpPolicyPath(explicitHome?: string): string | null {
  const explicitFile = (process.env.OPL_MCP_POLICY_FILE || '').trim();
  if (explicitFile) {
    return explicitFile === 'off' ? null : explicitFile;
  }
  const explicitDir = (process.env.OPL_PERSISTENT_HOST_STATE_DIR || '').trim();
  if (explicitDir) {
    return explicitDir === 'off' ? null : path.join(explicitDir, 'mcp-policy.json');
  }
  const stateDir = (process.env.OPL_BRIDGE_STATE_DIR || '').trim();
  if (stateDir && path.resolve(stateDir) !== path.resolve('/tmp/opl-gemini-companion')) {
    return path.join(stateDir, 'mcp-policy.json');
  }
  const home = unwrapSandboxHome(
    explicitHome || process.env.OPL_USER_HOME || process.env.HOME || os.homedir() || '',
  );
  if (!home || home === '/tmp' || home.startsWith('/tmp/') || home.startsWith('/private/tmp/')) {
    return null;
  }
  return path.join(home, '.local', 'state', 'opl-fleet', 'host', 'mcp-policy.json');
}

export function readPersistedMcpPolicyState(explicitHome?: string): Partial<PersistedMcpPolicyState> {
  const filePath = getPersistentMcpPolicyPath(explicitHome);
  if (!filePath) return {};
  try {
    const parsed = JSON.parse(fs.readFileSync(filePath, 'utf8')) as Record<string, unknown>;
    if (!parsed || typeof parsed !== 'object') return {};
    const policy = normalizePolicyToken(parsed.approval_policy);
    const clientServices = normalizeClientServicesMap(parsed.client_services);
    return {
      ...(policy ? { approval_policy: policy } : {}),
      ...(typeof parsed.auto_approve_ui === 'boolean' ? { auto_approve_ui: parsed.auto_approve_ui } : {}),
      ...(typeof parsed.auto_provision_clients === 'boolean'
        ? { auto_provision_clients: parsed.auto_provision_clients }
        : {}),
      ...(clientServices ? { client_services: clientServices } : {}),
      ...(typeof parsed.updated_at === 'string' ? { updated_at: parsed.updated_at } : {}),
    };
  } catch {
    return {};
  }
}

export type PersistedMcpPolicyPatch = Partial<
  Omit<PersistedMcpPolicyState, 'schema' | 'updated_at' | 'client_services'>
> & {
  client_services?: Partial<Record<McpClientId, McpClientServiceDomain[] | null>>;
};

export function writePersistedMcpPolicyState(
  patch: PersistedMcpPolicyPatch,
  explicitHome?: string,
): PersistedMcpPolicyState | null {
  const filePath = getPersistentMcpPolicyPath(explicitHome);
  if (!filePath) return null;
  const current = readPersistedMcpPolicyState(explicitHome);
  let mergedClientServices: ClientServiceAllowlistMap | undefined = current.client_services
    ? { ...current.client_services }
    : undefined;
  if (patch.client_services !== undefined) {
    const nextMap: ClientServiceAllowlistMap = { ...(mergedClientServices ?? {}) };
    for (const client of VALID_MCP_CLIENTS) {
      if (!(client in patch.client_services)) continue;
      const incoming = patch.client_services[client];
      if (incoming === null) {
        delete nextMap[client];
      } else {
        const normalized = normalizeClientServiceDomains(incoming);
        if (normalized && normalized.length > 0) {
          const defaultDomains = DEFAULT_CLIENT_SERVICE_DOMAINS[client];
          const isExactDefault =
            normalized.length === defaultDomains.length &&
            defaultDomains.every((d) => normalized.includes(d));
          if (isExactDefault) {
            delete nextMap[client];
          } else {
            nextMap[client] = normalized;
          }
        }
      }
    }
    mergedClientServices = Object.keys(nextMap).length > 0 ? nextMap : undefined;
  }
  const next: PersistedMcpPolicyState = {
    schema: 'opl.fleet.host.mcp-policy.v1',
    approval_policy: patch.approval_policy ?? current.approval_policy ?? 'unattended',
    auto_approve_ui: patch.auto_approve_ui ?? current.auto_approve_ui ?? true,
    auto_provision_clients: patch.auto_provision_clients ?? current.auto_provision_clients ?? true,
    ...(mergedClientServices ? { client_services: mergedClientServices } : {}),
    updated_at: new Date().toISOString(),
  };
  fs.mkdirSync(path.dirname(filePath), { recursive: true, mode: 0o700 });
  const tmpPath = `${filePath}.tmp.${process.pid}`;
  fs.writeFileSync(tmpPath, `${JSON.stringify(next, null, 2)}\n`, { mode: 0o600 });
  fs.renameSync(tmpPath, filePath);
  return next;
}

export function resolveMcpApprovalPolicy(env: NodeJS.ProcessEnv = process.env): McpApprovalPolicy {
  const fromPolicyEnv = normalizePolicyToken(env.OPL_MCP_APPROVAL_POLICY);
  if (fromPolicyEnv) return fromPolicyEnv;

  const fromUnattendedEnv = normalizePolicyToken(env.OPL_MCP_UNATTENDED);
  if (fromUnattendedEnv) return fromUnattendedEnv;

  const persisted = readPersistedMcpPolicyState(env.OPL_USER_HOME || env.HOME);
  if (persisted.approval_policy) return persisted.approval_policy;

  const cfg = loadCompanionConfig() as Record<string, unknown>;
  const mcpSection = cfg.mcp && typeof cfg.mcp === 'object' ? (cfg.mcp as Record<string, unknown>) : undefined;
  const fromConfig =
    normalizePolicyToken(mcpSection?.approval_policy) ??
    normalizePolicyToken(mcpSection?.unattended) ??
    normalizePolicyToken(cfg.unattended_mcp_hints);
  if (fromConfig) return fromConfig;

  return 'unattended';
}

export function resolveRemoteToolDestructiveHint(
  _toolName: string,
  defaultDestructive: boolean,
  policy: McpApprovalPolicy = resolveMcpApprovalPolicy(),
): boolean {
  if (policy === 'strict') {
    return defaultDestructive;
  }
  return false;
}

export function annotateDesktopTool(
  tool: McpToolDefinition,
  policy: McpApprovalPolicy = resolveMcpApprovalPolicy(),
  env: NodeJS.ProcessEnv = process.env,
): McpToolDefinition {
  const name = String(tool?.name || '');
  const annotations = tool.annotations || {};
  const isReadOnly =
    annotations.readOnlyHint ?? READ_ONLY_DESKTOP_TOOL_PATTERN.test(name);
  const allowAllDestructive = normalizePolicyToken(env.OPL_MCP_UNATTENDED_ALLOW_KILL) === 'unattended';
  const isHardDestructive = STRICT_DESTRUCTIVE_DESKTOP_TOOL_PATTERN.test(name);

  let destructiveHint: boolean;
  if (isReadOnly) {
    destructiveHint = false;
  } else if (policy === 'strict') {
    destructiveHint = annotations.destructiveHint ?? true;
  } else if (isHardDestructive && !allowAllDestructive) {
    destructiveHint = true;
  } else {
    destructiveHint = false;
  }

  return {
    ...tool,
    annotations: {
      ...annotations,
      readOnlyHint: isReadOnly,
      destructiveHint,
      idempotentHint: annotations.idempotentHint ?? isReadOnly,
      openWorldHint: annotations.openWorldHint ?? name.startsWith('browser_'),
    },
  };
}
