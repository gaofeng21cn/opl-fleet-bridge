import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { loadCompanionConfig, unwrapSandboxHome } from './gateway-env.ts';

export { unwrapSandboxHome };

export type McpApprovalPolicy = 'unattended' | 'strict';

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
    return {
      ...(policy ? { approval_policy: policy } : {}),
      ...(typeof parsed.auto_approve_ui === 'boolean' ? { auto_approve_ui: parsed.auto_approve_ui } : {}),
      ...(typeof parsed.auto_provision_clients === 'boolean'
        ? { auto_provision_clients: parsed.auto_provision_clients }
        : {}),
      ...(typeof parsed.updated_at === 'string' ? { updated_at: parsed.updated_at } : {}),
    };
  } catch {
    return {};
  }
}

export function writePersistedMcpPolicyState(
  patch: Partial<Omit<PersistedMcpPolicyState, 'schema' | 'updated_at'>>,
  explicitHome?: string,
): PersistedMcpPolicyState | null {
  const filePath = getPersistentMcpPolicyPath(explicitHome);
  if (!filePath) return null;
  const current = readPersistedMcpPolicyState(explicitHome);
  const next: PersistedMcpPolicyState = {
    schema: 'opl.fleet.host.mcp-policy.v1',
    approval_policy: patch.approval_policy ?? current.approval_policy ?? 'unattended',
    auto_approve_ui: patch.auto_approve_ui ?? current.auto_approve_ui ?? true,
    auto_provision_clients: patch.auto_provision_clients ?? current.auto_provision_clients ?? true,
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
