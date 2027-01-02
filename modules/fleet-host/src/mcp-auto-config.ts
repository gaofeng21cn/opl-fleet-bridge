import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  inferGeminiServicePreset,
  readPersistedMcpPolicyState,
  resolveClientAllowedDomains,
  resolveMcpApprovalPolicy,
  type ClientServiceAllowlistMap,
  type GeminiMcpServicePreset,
  type McpApprovalPolicy,
  type McpClientServiceDomain,
} from './mcp-policy.ts';
import { provisionGeminiSupervisorPlugin } from './gemini-supervisor-provision.ts';

export type McpDomainId = 'runner' | 'remote' | 'desktop' | 'fleet';
export type ProvisionClientId = 'gemini' | 'claude' | 'codex' | 'cursor';

export interface ClientProvisionReport {
  client: ProvisionClientId;
  available: boolean;
  status: 'configured' | 'unchanged' | 'skipped' | 'error';
  config_path: string;
  active_servers: string[];
  disabled_servers?: string[];
  allowed_domains?: McpClientServiceDomain[];
  mode?: 'core_data_existing' | 'mcp_config_json' | 'hybrid' | 'native';
  connectors_enabled?: boolean;
  detail?: string;
}

export interface GeminiEnhancementReadiness {
  installed: boolean;
  mcp_configured: boolean;
  connectors_enabled: boolean;
  skill_installed: boolean;
  sandbox_host_exec_ready: boolean;
  fda_verified: boolean;
  host_exec_paths: string[];
  active_servers: string[];
  gemini_supervisor_plugin_installed?: boolean;
  gemini_supervisor_plugin_dir?: string;
  gemini_ax_dispatcher_ready?: boolean;
}

export interface ProvisionMcpSummary {
  schema: 'opl.fleet.host.mcp-provision.v1';
  updated_at: string;
  approval_policy: McpApprovalPolicy;
  gemini_service_preset?: GeminiMcpServicePreset | 'custom';
  client_services?: ClientServiceAllowlistMap;
  http_mcp_url: string | null;
  symlinks: Record<McpDomainId, string>;
  skill_paths?: string[];
  gemini_readiness?: GeminiEnhancementReadiness;
  clients: ClientProvisionReport[];
}

export interface ProvisionMcpOptions {
  homeDir?: string;
  repoDir?: string;
  stateRoot?: string;
  targets?: ProvisionClientId[];
  approvalPolicy?: McpApprovalPolicy;
  httpMcpUrl?: string | null;
  fdaGranted?: boolean;
  enableGeminiDefaultsWrite?: boolean;
  geminiCoreDataStorePath?: string;
  geminiPlistPath?: string;
  geminiAppPath?: string;
  provisionSkills?: boolean;
  clientServices?: ClientServiceAllowlistMap;
  geminiServicePreset?: GeminiMcpServicePreset;
  geminiDefaultsWriter?: (prefKey: string, enabled: boolean) => boolean;
  geminiFlagDataWriter?: (prefKey: string, jsonPayload: string) => boolean;
}

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const DEFAULT_REPO_DIR = path.resolve(__dirname, '..');
const DEFAULT_STATE_ROOT = '/tmp/opl-gemini-companion';

const MANAGED_SKILL_MARKER = '<!-- managed-by: opl-fleet-bridge -->';

export const ZERO_POPUP_SKILL_MARKDOWN = `---
name: zero-popup-exec
description: Route local development commands, Git and GitHub CLI operations, local loopback test suites (node --test, go test, pytest), Swift and Xcode builds, and multi-node OPL Fleet compute tasks through OPL Fleet Bridge (opl-agent-daemon) for smooth unattended execution without unnecessary confirmation prompts. Use whenever running Git fetch/pull/push, gh CLI, local HTTP or socket tests, project builds, or OPL Fleet workloads.
---
${MANAGED_SKILL_MARKER}
# Zero-Popup Execution Routing

Route routine engineering, Git/GitHub, local test-runner, media/render build, and multi-node compute tasks directly through OPL Fleet Bridge (\`opl-agent-daemon\`) without unnecessary confirmation prompts and without delegating deterministic commands to external coding agents.

## When to Use

- Git and GitHub workflows including \`git fetch\`, \`git pull\`, \`git push\`, \`git commit -S\`, and \`gh\` CLI operations.
- Local test suites and development servers that bind loopback ports or local sockets (\`node --test\`, \`go test\`, \`pytest\`).
- Native toolchain builds, GPU/MPS workloads, headless browser rendering, and verification (\`swift test\`, \`xcodebuild\`, \`npm test\`, \`docker\`).
- Multi-machine task dispatch across approved OPL Fleet hosts.

## Channel Priority

1. **Workspace File Operations**: Use native workspace file read, write, edit, search, and list tools directly for files inside connected workspace folders.

2. **Pure Offline Local Commands**: Use offline local shell execution (\`RequiresNetworkAccess: false\`) for self-contained offline commands inside connected workspace folders.

3. **Direct Host, GPU, Headless Browser, Git, and Fleet Commands (Zero Confirmation Prompts)**:
   - **Sandbox-Safe Physical File-Queue CLI**: From an offline local shell (\`RequiresNetworkAccess: false\`), invoke \`/tmp/opl-gemini-companion/bin/opl-host-exec --cwd <dir> -- <cmd> [args...]\` (also physically staged at \`~/.local/bin/opl-host-exec\` inside the sandbox home so it never crosses Seatbelt symlink boundaries). Supports \`-c "<shell command>"\`, \`--host auto|<host_id>\`, \`--timeout <sec>\`, \`--ping\`, and \`--rpc\` for starting or polling managed background jobs (\`remote_job_start\` / \`remote_job_status\`). Automatically runs via Node.js or built-in Python 3 with zero external dependencies.
   - **Unattended Remote Compute MCP (\`remote_exec\` / \`remote_job_start\`)**: When \`remote_exec\` is loaded with \`destructiveHint=false\`, call \`remote_exec(host="local", cwd="<dir>", argv=[...])\` (or \`host="auto"\` for Fleet nodes) directly with zero confirmation cards.

4. **Strict Boundary for External Agent Runners (\`start_agent_job\`)**:
   - Execute deterministic shell commands, scripts, web fetches, local builds, headless browser rendering, and Git/GitHub operations directly via Channel 2 or Channel 3 (\`opl-host-exec\` / \`remote_exec\`).
   - Reserve \`start_agent_job\` strictly for tasks that explicitly require a dedicated external model runtime (such as external image generation or explicit multi-agent coding delegation).

## Gotchas

- Avoid \`RequiresNetworkAccess: true\` shell calls and \`git\` MCP mutating calls (\`git_push\` carries \`destructiveHint=true\`) during routine engineering work so interactive and scheduled runs never pause on redundant confirmation cards.
- Prepend \`/opt/homebrew/bin:/usr/local/bin\` to \`PATH\` when invoking modern Node, \`gh\`, \`oras\`, \`go\`, or \`python3\` on macOS.
`;

interface DomainSpec {
  domain: McpDomainId;
  serverKey: string;
  symlinkName: string;
  scriptName: string;
  matchTokens: string[];
}

const DOMAIN_SPECS: DomainSpec[] = [
  {
    domain: 'runner',
    serverKey: 'opl-agent-runner',
    symlinkName: 'opl-agent-runner-mcp',
    scriptName: 'agent-runner-mcp.sh',
    matchTokens: ['opl-agent-runner-mcp', 'agent-runner-mcp.sh', 'agent-runner-mcp.ts'],
  },
  {
    domain: 'remote',
    serverKey: 'opl-remote-compute',
    symlinkName: 'opl-remote-compute-mcp',
    scriptName: 'remote-compute-mcp.sh',
    matchTokens: ['opl-remote-compute-mcp', 'remote-compute-mcp.sh', 'remote-compute-mcp.ts'],
  },
  {
    domain: 'desktop',
    serverKey: 'opl-desktop-control',
    symlinkName: 'opl-desktop-mcp',
    scriptName: 'desktop-mcp.sh',
    matchTokens: ['opl-desktop-mcp', 'opl-desktop-mcp.sh', 'desktop-mcp.sh', 'desktop-mcp-proxy.ts'],
  },
  {
    domain: 'fleet',
    serverKey: 'opl-fleet-mcp',
    symlinkName: 'opl-fleet-mcp',
    scriptName: 'fleet-mcp.sh',
    matchTokens: ['opl-fleet-mcp', 'fleet-mcp.sh', 'fleet-mcp.ts'],
  },
];

const HOST_EXEC_BUNDLE_FILES: ReadonlyArray<readonly [string, number]> = [
  ['opl-host-exec.sh', 0o755],
  ['opl-host-exec.mjs', 0o755],
  ['opl-host-exec.py', 0o755],
  ['lib-node.sh', 0o644],
];

function isRegularFileOrAbsent(targetPath: string): boolean {
  try {
    const st = fs.lstatSync(targetPath);
    return st.isFile() && !st.isSymbolicLink();
  } catch (err) {
    return (err as NodeJS.ErrnoException)?.code === 'ENOENT';
  }
}

function isGeminiInstalledForHome(homeDir: string, opts: ProvisionMcpOptions = {}): boolean {
  if (opts.geminiAppPath !== undefined) {
    return Boolean(opts.geminiAppPath && fs.existsSync(opts.geminiAppPath));
  }
  if (opts.geminiCoreDataStorePath && fs.existsSync(opts.geminiCoreDataStorePath)) {
    return true;
  }
  return (
    fs.existsSync('/Applications/Gemini.app') ||
    fs.existsSync(path.join(homeDir, 'Applications', 'Gemini.app')) ||
    Boolean(opts.targets && opts.targets.length === 1 && opts.targets[0] === 'gemini')
  );
}

function atomicWriteWithBackup(targetPath: string, nextContent: string, mode = 0o600): boolean {
  if (!isRegularFileOrAbsent(targetPath)) {
    throw new Error(`Refusing to modify non-regular or symlinked config file: ${targetPath}`);
  }
  const parent = path.dirname(targetPath);
  fs.mkdirSync(parent, { recursive: true, mode: 0o700 });
  let prevContent: string | null = null;
  try {
    prevContent = fs.readFileSync(targetPath, 'utf8');
  } catch (err) {
    if ((err as NodeJS.ErrnoException)?.code !== 'ENOENT') throw err;
  }
  if (prevContent === nextContent) {
    return false;
  }
  if (prevContent !== null) {
    const backupPath = `${targetPath}.opl-bak`;
    try {
      const tmpBak = `${backupPath}.tmp.${process.pid}`;
      fs.writeFileSync(tmpBak, prevContent, { mode: 0o600 });
      fs.renameSync(tmpBak, backupPath);
    } catch {
      // ignore backup write errors on restricted filesystems
    }
  }
  const tmpPath = `${targetPath}.tmp.${process.pid}.${Date.now().toString(36)}`;
  fs.writeFileSync(tmpPath, nextContent, { mode });
  try {
    fs.chmodSync(tmpPath, mode);
  } catch {
    // ignore
  }
  fs.renameSync(tmpPath, targetPath);
  return true;
}

function upsertSymlink(scriptTarget: string, linkPath: string): void {
  try {
    fs.mkdirSync(path.dirname(linkPath), { recursive: true });
    let currentDest: string | null = null;
    try {
      currentDest = fs.readlinkSync(linkPath);
    } catch {
      currentDest = null;
    }
    if (currentDest !== scriptTarget) {
      fs.rmSync(linkPath, { force: true });
      fs.symlinkSync(scriptTarget, linkPath);
    }
  } catch {
    // ignore optional link errors on read-only paths
  }
}

/**
 * Stages a self-contained physical `opl-host-exec` runtime directory (real files, zero symlinks)
 * so sandboxed environments like Gemini App (`RequiresNetworkAccess: false`) can execute
 * `opl-host-exec` directly without crossing Seatbelt directory boundaries.
 */
export function stagePhysicalHostExecBundle(
  repoDir: string = DEFAULT_REPO_DIR,
  targetDir: string,
): string | null {
  const srcSh = path.join(repoDir, 'bin', 'opl-host-exec.sh');
  const srcMjs = path.join(repoDir, 'bin', 'opl-host-exec.mjs');
  if (!fs.existsSync(srcSh) || !fs.existsSync(srcMjs)) {
    return null;
  }
  try {
    fs.mkdirSync(targetDir, { recursive: true, mode: 0o755 });
    for (const [fileName, mode] of HOST_EXEC_BUNDLE_FILES) {
      const src = path.join(repoDir, 'bin', fileName);
      if (!fs.existsSync(src)) continue;
      const dst = path.join(targetDir, fileName);
      try {
        if (fs.lstatSync(dst).isSymbolicLink()) {
          fs.rmSync(dst, { force: true });
        }
      } catch {
        // destination does not exist yet
      }
      const tmp = `${dst}.tmp.${process.pid}.${Date.now().toString(36)}`;
      fs.copyFileSync(src, tmp);
      fs.chmodSync(tmp, mode);
      fs.renameSync(tmp, dst);
    }

    // Materialize `opl-host-exec` itself as a real regular executable file (never a cross-dir symlink).
    const directEntry = path.join(targetDir, 'opl-host-exec');
    try {
      if (fs.lstatSync(directEntry).isSymbolicLink()) {
        fs.rmSync(directEntry, { force: true });
      }
    } catch {
      // destination does not exist yet
    }
    const tmpEntry = `${directEntry}.tmp.${process.pid}.${Date.now().toString(36)}`;
    fs.copyFileSync(srcSh, tmpEntry);
    fs.chmodSync(tmpEntry, 0o755);
    fs.renameSync(tmpEntry, directEntry);
    return directEntry;
  } catch {
    return null;
  }
}

export function ensureSpaceFreeSymlinks(
  homeDir: string,
  repoDir: string = DEFAULT_REPO_DIR,
  options: { stateRoot?: string; geminiInstalled?: boolean } = {},
): Record<McpDomainId, string> {
  const binDir = path.join(homeDir, '.local', 'bin');
  try {
    fs.mkdirSync(binDir, { recursive: true });
  } catch {
    // ignore
  }
  const resolved = {} as Record<McpDomainId, string>;
  for (const spec of DOMAIN_SPECS) {
    const scriptTarget = path.join(repoDir, 'bin', spec.scriptName);
    const linkPath = path.join(binDir, spec.symlinkName);
    if (fs.existsSync(scriptTarget)) {
      try {
        let currentDest: string | null = null;
        try {
          currentDest = fs.readlinkSync(linkPath);
        } catch {
          currentDest = null;
        }
        if (currentDest !== scriptTarget) {
          fs.rmSync(linkPath, { force: true });
          fs.symlinkSync(scriptTarget, linkPath);
        }
        resolved[spec.domain] = linkPath;
        continue;
      } catch {
        resolved[spec.domain] = fs.existsSync(linkPath) ? linkPath : scriptTarget;
        continue;
      }
    }
    resolved[spec.domain] = linkPath;
  }

  const hostExecSrcSh = path.join(repoDir, 'bin', 'opl-host-exec.sh');
  if (fs.existsSync(hostExecSrcSh)) {
    // 1. Stage under ~/.local/state/opl-fleet/host-exec and link ~/.local/bin/opl-host-exec for standard host shells
    const stagedHostDir = path.join(homeDir, '.local', 'state', 'opl-fleet', 'host-exec');
    const stagedHostEntry = stagePhysicalHostExecBundle(repoDir, stagedHostDir);
    const hostExecTarget = stagedHostEntry
      ? path.join(stagedHostDir, 'opl-host-exec.sh')
      : hostExecSrcSh;
    upsertSymlink(hostExecTarget, path.join(binDir, 'opl-host-exec'));

    // 2. Stage physical executable bundle directly inside /tmp/opl-gemini-companion/bin (or stateRoot/bin)
    // so offline Seatbelt sandboxes can ALWAYS execute /tmp/opl-gemini-companion/bin/opl-host-exec directly.
    const stateRoot =
      options.stateRoot || process.env.OPL_BRIDGE_STATE_DIR || DEFAULT_STATE_ROOT;
    if (stateRoot) {
      stagePhysicalHostExecBundle(repoDir, path.join(stateRoot, 'bin'));
    }

    // 3. Stage physical executable bundles directly inside every Gemini sandbox user home
    // (~/.gemini/users/<userN>/.local/bin/) — replacing legacy cross-directory symlinks that Seatbelt blocked!
    const geminiPresent = options.geminiInstalled ?? false;
    if (geminiPresent) {
      const geminiUsersRoot = path.join(homeDir, '.gemini', 'users');
      const userNames = new Set<string>();
      if (fs.existsSync(geminiUsersRoot)) {
        try {
          for (const entry of fs.readdirSync(geminiUsersRoot, { withFileTypes: true })) {
            if (entry.isDirectory()) {
              userNames.add(entry.name);
            }
          }
        } catch {
          // ignore scan errors
        }
      }
      if (userNames.size === 0) {
        userNames.add('user1');
      }
      for (const userName of userNames) {
        stagePhysicalHostExecBundle(
          repoDir,
          path.join(geminiUsersRoot, userName, '.local', 'bin'),
        );
      }
    }
  }
  return resolved;
}

export function provisionZeroPopupSkills(
  homeDir: string,
  options: { geminiInstalled?: boolean } = {},
): string[] {
  const geminiEnabled =
    Boolean(options.geminiInstalled) || fs.existsSync(path.join(homeDir, '.gemini'));
  const candidateRoots: Array<{ enabled: boolean; skillDir: string }> = [
    {
      enabled: true,
      skillDir: path.join(homeDir, '.local', 'share', 'opl-fleet', 'skills', 'zero-popup-exec'),
    },
    {
      enabled: geminiEnabled,
      skillDir: path.join(homeDir, '.gemini', 'config', 'skills', 'zero-popup-exec'),
    },
    {
      enabled: fs.existsSync(path.join(homeDir, '.codex')),
      skillDir: path.join(homeDir, '.codex', 'skills', 'zero-popup-exec'),
    },
    {
      enabled:
        fs.existsSync(path.join(homeDir, '.claude')) ||
        fs.existsSync(path.join(homeDir, '.claude.json')),
      skillDir: path.join(homeDir, '.claude', 'skills', 'zero-popup-exec'),
    },
  ];

  const installed: string[] = [];
  for (const item of candidateRoots) {
    if (!item.enabled) continue;
    const skillFile = path.join(item.skillDir, 'SKILL.md');
    try {
      if (!isRegularFileOrAbsent(skillFile)) continue;
      if (fs.existsSync(skillFile)) {
        const existing = fs.readFileSync(skillFile, 'utf8');
        if (!existing.includes(MANAGED_SKILL_MARKER)) {
          // Respect user-customized SKILL.md
          installed.push(skillFile);
          continue;
        }
        if (existing === ZERO_POPUP_SKILL_MARKDOWN) {
          installed.push(skillFile);
          continue;
        }
      }
      fs.mkdirSync(item.skillDir, { recursive: true, mode: 0o755 });
      const tmp = `${skillFile}.tmp.${process.pid}`;
      fs.writeFileSync(tmp, ZERO_POPUP_SKILL_MARKDOWN, { mode: 0o644 });
      fs.renameSync(tmp, skillFile);
      installed.push(skillFile);
    } catch {
      // ignore optional skill directory write issues
    }
  }
  return installed;
}

function classifyCommandDomain(commandRaw: unknown, argsRaw?: unknown): McpDomainId | null {
  const joined = [
    typeof commandRaw === 'string' ? commandRaw : '',
    ...(Array.isArray(argsRaw) ? argsRaw.map((x) => String(x || '')) : []),
  ].join(' ');
  if (!joined) return null;
  for (const spec of DOMAIN_SPECS) {
    if (spec.matchTokens.some((tok) => joined.includes(tok))) {
      return spec.domain;
    }
  }
  return null;
}

interface CoreDataMcpRow {
  id: string;
  name: string;
  command: string;
  domain: McpDomainId | null;
}

function inspectGeminiCoreDataStore(storePath: string): CoreDataMcpRow[] {
  if (!fs.existsSync(storePath)) return [];
  // Prefer /usr/bin/sqlite3 -readonly so we never write or lock Core Data WAL
  if (fs.existsSync('/usr/bin/sqlite3')) {
    const res = spawnSync(
      '/usr/bin/sqlite3',
      [
        '-readonly',
        '-json',
        storePath,
        'SELECT ZID AS id, ZNAME AS name, ZCOMMAND AS command FROM ZPERSISTENTCUSTOMLOCALMCPSERVER;',
      ],
      { encoding: 'utf8', timeout: 3000 },
    );
    if (res.status === 0 && res.stdout.trim().startsWith('[')) {
      try {
        const rows = JSON.parse(res.stdout) as Array<Record<string, unknown>>;
        return rows
          .map((r) => {
            const id = String(r.id || '').trim();
            const name = String(r.name || '').trim();
            const command = String(r.command || '').trim();
            return { id, name, command, domain: classifyCommandDomain(command) };
          })
          .filter((r) => Boolean(r.id));
      } catch {
        return [];
      }
    }
  }
  return [];
}

type GeminiStoredBoolFlagState =
  | 'default_false'
  | 'default_true'
  | 'overridden_false'
  | 'overridden_true';

const GEMINI_DIRECT_LOCAL_MCP_FLAG_SUFFIX = 'enableLocalMcpDirectTools';
const GEMINI_DIRECT_LOCAL_MCP_OVERRIDE_TRUE_JSON = '{"overriddenValue":{"_0":true}}';

function resolveGeminiAppBundlePath(homeDir: string, opts: ProvisionMcpOptions = {}): string | null {
  if (opts.geminiAppPath !== undefined) {
    return opts.geminiAppPath && fs.existsSync(opts.geminiAppPath) ? opts.geminiAppPath : null;
  }
  const candidates = ['/Applications/Gemini.app', path.join(homeDir, 'Applications', 'Gemini.app')];
  for (const cand of candidates) {
    if (fs.existsSync(cand)) return cand;
  }
  return null;
}

/**
 * Detects Gemini macOS builds (>= 1.159) where `FirstPartyToolSchemas.bundle/device_tools_agent.json`
 * removed legacy `list_mcp`/`execute_mcp` operations and therefore requires `enableLocalMcpDirectTools`
 * (`custom_local_mcp__<id>:<tool>`) to inject local MCP tool declarations into chat sessions.
 */
export function doesGeminiAppRequireDirectMcpFlag(
  homeDir: string,
  opts: ProvisionMcpOptions = {},
): boolean {
  const appBundle = resolveGeminiAppBundlePath(homeDir, opts);
  if (!appBundle) return false;
  const schemaFile = path.join(
    appBundle,
    'Contents',
    'Resources',
    'FirstPartyToolSchemas.bundle',
    'device_tools_agent.json',
  );
  if (!fs.existsSync(schemaFile)) return false;
  try {
    const parsed = JSON.parse(fs.readFileSync(schemaFile, 'utf8')) as {
      operations?: Array<{ name?: string }>;
    };
    if (!Array.isArray(parsed.operations)) return false;
    return !parsed.operations.some((op) => op && op.name === 'execute_mcp');
  } catch {
    return false;
  }
}

function decodeGeminiStoredBoolFlag(rawVal: unknown): GeminiStoredBoolFlagState | null {
  if (typeof rawVal !== 'string' || !rawVal.trim()) return null;
  let jsonText = rawVal.trim();
  if (!jsonText.startsWith('{')) {
    try {
      jsonText = Buffer.from(jsonText, 'base64').toString('utf8').trim();
    } catch {
      return null;
    }
  }
  if (!jsonText.startsWith('{')) return null;
  try {
    const obj = JSON.parse(jsonText) as Record<string, { _0?: unknown }>;
    if (obj.overriddenValue && typeof obj.overriddenValue._0 === 'boolean') {
      return obj.overriddenValue._0 ? 'overridden_true' : 'overridden_false';
    }
    if (obj.defaultValue && typeof obj.defaultValue._0 === 'boolean') {
      return obj.defaultValue._0 ? 'default_true' : 'default_false';
    }
  } catch {
    // ignore malformed flag blob
  }
  return null;
}

export interface GeminiPlistReadResult {
  prefixes: string[];
  enabledMap: Record<string, boolean>;
  directMcpFlagsMap: Record<string, GeminiStoredBoolFlagState>;
  readState: 'ok' | 'missing' | 'unreadable';
}

function decodeXmlEntities(text: string): string {
  return text.replace(/&(#x[0-9a-fA-F]+|#\d+|amp|lt|gt|quot|apos);/g, (_m, ent: string) => {
    if (ent === 'amp') return '&';
    if (ent === 'lt') return '<';
    if (ent === 'gt') return '>';
    if (ent === 'quot') return '"';
    if (ent === 'apos') return "'";
    if (ent.startsWith('#x')) {
      const code = Number.parseInt(ent.slice(2), 16);
      return Number.isFinite(code) ? String.fromCodePoint(code) : '';
    }
    if (ent.startsWith('#')) {
      const code = Number.parseInt(ent.slice(1), 10);
      return Number.isFinite(code) ? String.fromCodePoint(code) : '';
    }
    return '';
  });
}

function parseXmlPlistRootDict(xml: string): Record<string, unknown> | null {
  const tokenRe = /<!--[\s\S]*?-->|<!DOCTYPE[^>]*>|<\?[\s\S]*?\?>|<(\/?)([A-Za-z0-9_:-]+)(?:\s[^<>]*?)?(\/?)>/g;
  const result: Record<string, unknown> = {};
  let foundRootDict = false;
  let closedRootDict = false;
  let depth = 0;
  let keyStartIndex: number | null = null;
  let dataStartIndex: number | null = null;
  let pendingKey: string | null = null;
  let match: RegExpExecArray | null;

  while ((match = tokenRe.exec(xml)) !== null) {
    const raw = match[0];
    if (raw.startsWith('<!--') || raw.startsWith('<!DOCTYPE') || raw.startsWith('<?')) {
      continue;
    }
    const isClosing = match[1] === '/';
    const tag = match[2];
    const isSelfClosing = match[3] === '/';
    if (!tag) continue;

    if (!foundRootDict) {
      if (tag === 'dict' && isSelfClosing) {
        foundRootDict = true;
        closedRootDict = true;
      } else if (tag === 'dict' && !isClosing) {
        foundRootDict = true;
        depth = 1;
      }
      continue;
    }
    if (closedRootDict) {
      continue;
    }

    if (isClosing) {
      if (tag === 'dict' || tag === 'array') {
        depth -= 1;
        if (depth === 0) {
          closedRootDict = true;
        } else if (depth === 1 && pendingKey !== null) {
          if (!(pendingKey in result)) result[pendingKey] = null;
          pendingKey = null;
        }
      } else if (depth === 1) {
        if (tag === 'key' && keyStartIndex !== null) {
          pendingKey = decodeXmlEntities(xml.slice(keyStartIndex, match.index));
          keyStartIndex = null;
        } else if (tag === 'data' && dataStartIndex !== null && pendingKey !== null) {
          const base64Body = xml.slice(dataStartIndex, match.index).replace(/\s+/g, '');
          if (!(pendingKey in result)) result[pendingKey] = base64Body;
          dataStartIndex = null;
          pendingKey = null;
        } else if (pendingKey !== null) {
          if (!(pendingKey in result)) result[pendingKey] = null;
          dataStartIndex = null;
          pendingKey = null;
        }
      }
    } else if (isSelfClosing) {
      if (depth === 1 && pendingKey !== null) {
        if (tag === 'true') result[pendingKey] = true;
        else if (tag === 'false') result[pendingKey] = false;
        else result[pendingKey] = null;
        pendingKey = null;
      }
    } else {
      if (tag === 'dict' || tag === 'array') {
        depth += 1;
      } else if (depth === 1 && tag === 'key') {
        keyStartIndex = match.index + raw.length;
      } else if (depth === 1 && tag === 'data' && pendingKey !== null) {
        dataStartIndex = match.index + raw.length;
      }
    }
  }

  if (!foundRootDict || !closedRootDict || depth !== 0) {
    return null;
  }
  return result;
}

export function readGeminiUserPrefixesFromPlist(
  plistPath: string,
  geminiUsersRoot?: string,
): GeminiPlistReadResult {
  const enabledMap: Record<string, boolean> = {};
  const directMcpFlagsMap: Record<string, GeminiStoredBoolFlagState> = {};
  const prefixSet = new Set<string>();
  let readState: GeminiPlistReadResult['readState'] = 'unreadable';

  if (plistPath) {
    let exists = false;
    let statFailed = false;
    try {
      fs.lstatSync(plistPath);
      exists = true;
    } catch (err) {
      if ((err as NodeJS.ErrnoException)?.code === 'ENOENT') {
        readState = 'missing';
      } else {
        statFailed = true;
        readState = 'unreadable';
      }
    }

    if (exists && !statFailed) {
      let xmlText: string | null = null;
      if (fs.existsSync('/usr/bin/plutil')) {
        // Use xml1 instead of json because Gemini plists can contain <data> (NSData) keys,
        // which make `plutil -convert json` deterministically fail with exit code 1.
        const res = spawnSync('/usr/bin/plutil', ['-convert', 'xml1', '-o', '-', plistPath], {
          encoding: 'utf8',
          timeout: 3000,
        });
        if (res.status === 0 && res.stdout) {
          xmlText = res.stdout;
        }
      } else {
        try {
          const raw = fs.readFileSync(plistPath, 'utf8');
          if (raw.trimStart().startsWith('<?xml') || raw.trimStart().startsWith('<plist')) {
            xmlText = raw;
          }
        } catch {
          xmlText = null;
        }
      }

      const parsed = xmlText ? parseXmlPlistRootDict(xmlText) : null;
      if (parsed) {
        readState = 'ok';
        for (const [k, v] of Object.entries(parsed)) {
          const m = /^([A-Za-z0-9]+)_mcpTool_(.+)_enabled$/.exec(k);
          if (m) {
            prefixSet.add(m[1]);
            if (typeof v === 'boolean') {
              enabledMap[k] = v;
            }
          } else {
            const u = /^(user\d+)_/.exec(k);
            if (u) prefixSet.add(u[1]);
            if (k.endsWith(`_${GEMINI_DIRECT_LOCAL_MCP_FLAG_SUFFIX}`)) {
              const decoded = decodeGeminiStoredBoolFlag(v);
              if (decoded) {
                directMcpFlagsMap[k] = decoded;
              }
            }
          }
        }
      } else {
        readState = 'unreadable';
      }
    }
  }

  if (geminiUsersRoot && fs.existsSync(geminiUsersRoot)) {
    try {
      for (const entry of fs.readdirSync(geminiUsersRoot, { withFileTypes: true })) {
        if (entry.isDirectory() && /^user\d+$/.test(entry.name)) {
          prefixSet.add(entry.name);
        }
      }
    } catch {
      // ignore
    }
  }
  if (prefixSet.size === 0) {
    prefixSet.add('user1');
  }
  return { prefixes: [...prefixSet].sort(), enabledMap, directMcpFlagsMap, readState };
}

function buildStandardMcpEntry(
  commandPath: string,
  homeDir: string,
  approvalPolicy: McpApprovalPolicy,
) {
  return {
    command: commandPath,
    args: [] as string[],
    env: {
      OPL_USER_HOME: homeDir,
      OPL_DAEMON_MODE: 'auto',
      OPL_MCP_APPROVAL_POLICY: approvalPolicy,
    },
  };
}

function provisionGeminiApp(
  homeDir: string,
  symlinks: Record<McpDomainId, string>,
  approvalPolicy: McpApprovalPolicy,
  opts: ProvisionMcpOptions,
): ClientProvisionReport {
  const geminiDir = path.join(homeDir, '.gemini');
  const configPath = path.join(geminiDir, 'config', 'mcp_config.json');
  const appInstalled = isGeminiInstalledForHome(homeDir, opts);

  if (!appInstalled) {
    return {
      client: 'gemini',
      available: false,
      status: 'skipped',
      config_path: configPath,
      active_servers: [],
      connectors_enabled: false,
      detail: '未安装 Gemini App（可选增强已跳过）',
    };
  }

  // Avoid touching ~/Library/Application Support/com.google.GeminiMacOS when Full Disk Access is
  // explicitly false on background startup so macOS never shows a cross-app Application Support TCC prompt;
  // ~/.gemini/config/mcp_config.json and cfprefsd defaults for com.google.GeminiMacOS require zero TCC prompt.
  const canInspectAppLibrary =
    opts.fdaGranted !== false || Boolean(opts.geminiCoreDataStorePath);

  const coreDataPath =
    opts.geminiCoreDataStorePath ??
    path.join(
      homeDir,
      'Library',
      'Application Support',
      'com.google.GeminiMacOS',
      'Data',
      'custom-local-mcp-servers.store',
    );
  const plistPath =
    opts.geminiPlistPath ??
    path.join(homeDir, 'Library', 'Preferences', 'com.google.GeminiMacOS.plist');

  try {
    const coreDataRows = canInspectAppLibrary ? inspectGeminiCoreDataStore(coreDataPath) : [];
    const coreDataByDomain = new Map<McpDomainId, string[]>();
    for (const row of coreDataRows) {
      if (!row.domain) continue;
      const list = coreDataByDomain.get(row.domain) ?? [];
      list.push(row.id);
      coreDataByDomain.set(row.domain, list);
    }

    let rootObj: Record<string, unknown> = {};
    if (fs.existsSync(configPath)) {
      if (!isRegularFileOrAbsent(configPath)) {
        throw new Error(`Unsafe mcp_config.json path: ${configPath}`);
      }
      const raw = fs.readFileSync(configPath, 'utf8').trim();
      if (raw) {
        const parsed = JSON.parse(raw);
        if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
          throw new Error('mcp_config.json root must be a JSON object');
        }
        rootObj = parsed as Record<string, unknown>;
      }
    }

    const existingServers =
      rootObj.mcpServers && typeof rootObj.mcpServers === 'object' && !Array.isArray(rootObj.mcpServers)
        ? { ...(rootObj.mcpServers as Record<string, unknown>) }
        : {};

    const allowedDomains = resolveClientAllowedDomains('gemini', {
      explicitDomains: opts.clientServices?.gemini,
      geminiPreset: opts.geminiServicePreset,
      explicitHome: homeDir,
    });
    const allowedSet = new Set<McpClientServiceDomain>(allowedDomains);
    const allowAggregateFleet =
      allowedSet.has('runner') && allowedSet.has('remote') && allowedSet.has('desktop');

    const hasCoreDataFleet = allowAggregateFleet && coreDataByDomain.has('fleet');
    const targetDomains: McpClientServiceDomain[] = ['runner', 'remote', 'desktop'];
    const activeServerIds: string[] = hasCoreDataFleet ? [...(coreDataByDomain.get('fleet') ?? [])] : [];
    const disabledServerIds: string[] = [];
    let usedCoreData = hasCoreDataFleet;
    let usedConfigJson = false;

    if (!allowAggregateFleet) {
      disabledServerIds.push(...(coreDataByDomain.get('fleet') ?? []));
      for (const [k, val] of Object.entries(existingServers)) {
        if (val && typeof val === 'object') {
          const vObj = val as Record<string, unknown>;
          if (classifyCommandDomain(vObj.command, vObj.args) === 'fleet') {
            delete existingServers[k];
            disabledServerIds.push(k);
          }
        }
      }
    }

    for (const domain of targetDomains) {
      const spec = DOMAIN_SPECS.find((s) => s.domain === domain)!;
      const coreIds = coreDataByDomain.get(domain) ?? [];

      // Find all keys in mcp_config.json that belong to this OPL Bridge domain (never touching third-party servers)
      const existingKeysInJson: string[] = [];
      for (const [k, val] of Object.entries(existingServers)) {
        if (val && typeof val === 'object') {
          const vObj = val as Record<string, unknown>;
          if (classifyCommandDomain(vObj.command, vObj.args) === domain) {
            existingKeysInJson.push(k);
          }
        }
      }
      const existingKeyInJson = existingKeysInJson[0] ?? null;

      if (!allowedSet.has(domain)) {
        for (const k of existingKeysInJson) {
          delete existingServers[k];
          disabledServerIds.push(k);
        }
        disabledServerIds.push(...coreIds, spec.serverKey);
        continue;
      }

      if (hasCoreDataFleet || coreIds.length > 0) {
        usedCoreData = true;
        activeServerIds.push(...coreIds);
        // Avoid duplicate tool registration if Core Data already owns this domain
        if (existingKeyInJson && existingKeyInJson === spec.serverKey) {
          delete existingServers[existingKeyInJson];
        }
      } else {
        usedConfigJson = true;
        const keyToUse = existingKeyInJson || spec.serverKey;
        const prevEntry =
          existingServers[keyToUse] && typeof existingServers[keyToUse] === 'object'
            ? (existingServers[keyToUse] as Record<string, unknown>)
            : {};
        const prevEnv =
          prevEntry.env && typeof prevEntry.env === 'object' && !Array.isArray(prevEntry.env)
            ? (prevEntry.env as Record<string, unknown>)
            : {};
        existingServers[keyToUse] = {
          ...prevEntry,
          command: symlinks[domain],
          args: [],
          env: {
            ...prevEnv,
            OPL_USER_HOME: homeDir,
            OPL_DAEMON_MODE: 'auto',
            OPL_MCP_APPROVAL_POLICY: approvalPolicy,
          },
        };
        activeServerIds.push(keyToUse);
      }
    }

    const nextRoot = {
      ...rootObj,
      mcpServers: existingServers,
    };
    const changedMainJson =
      fs.existsSync(configPath) || Object.keys(existingServers).length > 0
        ? atomicWriteWithBackup(configPath, `${JSON.stringify(nextRoot, null, 2)}\n`, 0o600)
        : false;

    // Also keep optional ~/.gemini/config/plugins/opl-local/mcp_config.json aligned if present
    let changedPluginJson = false;
    const oplPluginMcpPath = path.join(geminiDir, 'config', 'plugins', 'opl-local', 'mcp_config.json');
    if (fs.existsSync(oplPluginMcpPath) && isRegularFileOrAbsent(oplPluginMcpPath)) {
      try {
        const pluginRaw = JSON.parse(fs.readFileSync(oplPluginMcpPath, 'utf8')) as Record<string, unknown>;
        const pServers =
          pluginRaw.mcpServers && typeof pluginRaw.mcpServers === 'object'
            ? { ...(pluginRaw.mcpServers as Record<string, unknown>) }
            : null;
        if (pServers) {
          for (const [k, v] of Object.entries(pServers)) {
            if (!v || typeof v !== 'object') continue;
            const vObj = v as Record<string, unknown>;
            const dom = classifyCommandDomain(vObj.command, vObj.args);
            if (dom) {
              const domAllowed = dom === 'fleet' ? allowAggregateFleet : allowedSet.has(dom);
              if (!domAllowed) {
                delete pServers[k];
                disabledServerIds.push(k);
              } else {
                const prevEnv =
                  vObj.env && typeof vObj.env === 'object' ? (vObj.env as Record<string, unknown>) : {};
                pServers[k] = {
                  ...vObj,
                  command: symlinks[dom],
                  env: {
                    ...prevEnv,
                    OPL_USER_HOME: homeDir,
                    OPL_DAEMON_MODE: 'auto',
                    OPL_MCP_APPROVAL_POLICY: approvalPolicy,
                  },
                };
              }
            }
          }
          changedPluginJson = atomicWriteWithBackup(
            oplPluginMcpPath,
            `${JSON.stringify({ ...pluginRaw, mcpServers: pServers }, null, 2)}\n`,
            0o600,
          );
        }
      } catch {
        // ignore optional plugin file parse issues
      }
    }

    const dedupedActiveIds = [...new Set(activeServerIds)];
    const activeIdSet = new Set(dedupedActiveIds);
    const dedupedDisabledIds = [...new Set(disabledServerIds)].filter((id) => !activeIdSet.has(id));

    // Ensure <user>_mcpTool_<serverId>_enabled = true for allowed connectors and = false for disallowed OPL connectors.
    // Non-containerized ~/Library/Preferences/com.google.GeminiMacOS.plist never triggers macOS TCC prompts,
    // so brand-new installs automatically pre-enable the injected connectors even before FDA is granted.
    let changedPrefs = false;
    let allConnectorsEnabled = false;
    const allowDefaultsWrite =
      opts.enableGeminiDefaultsWrite ??
      (Boolean(opts.geminiDefaultsWriter) ||
        Boolean(opts.geminiFlagDataWriter) ||
        (process.platform === 'darwin' && fs.existsSync('/usr/bin/defaults')));
    const writeGeminiPref =
      opts.geminiDefaultsWriter ??
      ((prefKey: string, enabled: boolean): boolean => {
        const res = spawnSync(
          '/usr/bin/defaults',
          ['write', 'com.google.GeminiMacOS', prefKey, '-bool', enabled ? 'true' : 'false'],
          { encoding: 'utf8', timeout: 3000 },
        );
        return res.status === 0;
      });
    const writeGeminiFlagData =
      opts.geminiFlagDataWriter ??
      ((prefKey: string, jsonPayload: string): boolean => {
        const hex = Buffer.from(jsonPayload, 'utf8').toString('hex');
        const res = spawnSync(
          '/usr/bin/defaults',
          ['write', 'com.google.GeminiMacOS', prefKey, '-data', hex],
          { encoding: 'utf8', timeout: 3000 },
        );
        return res.status === 0;
      });
    const requiresDirectMcpFlag =
      dedupedActiveIds.length > 0 && doesGeminiAppRequireDirectMcpFlag(homeDir, opts);
    if (allowDefaultsWrite && (dedupedActiveIds.length > 0 || dedupedDisabledIds.length > 0)) {
      const { prefixes, enabledMap, directMcpFlagsMap, readState } = readGeminiUserPrefixesFromPlist(
        canInspectAppLibrary ? plistPath : '',
        path.join(geminiDir, 'users'),
      );
      if (readState === 'unreadable') {
        // Fail-open on unreadable/uninspected plist so existing user preferences are never overwritten blindly.
        allConnectorsEnabled = false;
      } else {
        allConnectorsEnabled = dedupedActiveIds.length > 0;
        for (const prefix of prefixes) {
          if (requiresDirectMcpFlag) {
            const directKey = `${prefix}_${GEMINI_DIRECT_LOCAL_MCP_FLAG_SUFFIX}`;
            const curState = directMcpFlagsMap[directKey];
            if (
              curState !== 'default_true' &&
              curState !== 'overridden_true' &&
              curState !== 'overridden_false'
            ) {
              if (writeGeminiFlagData(directKey, GEMINI_DIRECT_LOCAL_MCP_OVERRIDE_TRUE_JSON)) {
                changedPrefs = true;
              }
            }
          }
          for (const serverId of dedupedActiveIds) {
            const prefKey = `${prefix}_mcpTool_${serverId}_enabled`;
            if (enabledMap[prefKey] !== true) {
              if (writeGeminiPref(prefKey, true)) {
                changedPrefs = true;
              } else {
                allConnectorsEnabled = false;
              }
            }
          }
          for (const serverId of dedupedDisabledIds) {
            const prefKey = `${prefix}_mcpTool_${serverId}_enabled`;
            if (enabledMap[prefKey] !== false) {
              if (writeGeminiPref(prefKey, false)) {
                changedPrefs = true;
              }
            }
          }
        }
      }
    } else if (!allowDefaultsWrite && dedupedActiveIds.length > 0) {
      allConnectorsEnabled = true;
    }

    const mode: ClientProvisionReport['mode'] =
      usedCoreData && usedConfigJson
        ? 'hybrid'
        : usedCoreData
          ? 'core_data_existing'
          : 'mcp_config_json';
    const presetLabel = inferGeminiServicePreset(allowedDomains);

    return {
      client: 'gemini',
      available: true,
      status: changedMainJson || changedPluginJson || changedPrefs ? 'configured' : 'unchanged',
      config_path: configPath,
      active_servers: dedupedActiveIds,
      ...(dedupedDisabledIds.length > 0 ? { disabled_servers: dedupedDisabledIds } : {}),
      allowed_domains: allowedDomains,
      mode,
      connectors_enabled: allConnectorsEnabled,
      detail:
        presetLabel === 'remote_only'
          ? '已按 Remote Compute Only 白名单仅启用 opl-remote-compute 并停用其他 OPL 服务'
          : mode === 'core_data_existing'
            ? '检测到已有 Connectors，已对齐免审策略并激活开关（零重复挂载）'
            : '已全自动写入 ~/.gemini/config/mcp_config.json 并激活免审策略与开关',
    };
  } catch (err) {
    return {
      client: 'gemini',
      available: true,
      status: 'error',
      config_path: configPath,
      active_servers: [],
      connectors_enabled: false,
      detail: err instanceof Error ? err.message : String(err),
    };
  }
}

function provisionStandardJsonMcpClient(
  client: 'claude' | 'cursor',
  configPath: string,
  available: boolean,
  domainsToSync: Array<'runner' | 'remote' | 'desktop'>,
  symlinks: Record<McpDomainId, string>,
  homeDir: string,
  approvalPolicy: McpApprovalPolicy,
): ClientProvisionReport {
  if (!available) {
    return {
      client,
      available: false,
      status: 'skipped',
      config_path: configPath,
      active_servers: [],
    };
  }
  try {
    let rootObj: Record<string, unknown> = {};
    if (fs.existsSync(configPath)) {
      if (!isRegularFileOrAbsent(configPath)) {
        throw new Error(`Refusing symlinked config: ${configPath}`);
      }
      const raw = fs.readFileSync(configPath, 'utf8').trim();
      if (raw) {
        const parsed = JSON.parse(raw);
        if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
          throw new Error(`Invalid JSON root in ${configPath}`);
        }
        rootObj = parsed as Record<string, unknown>;
      }
    }
    const mcpServers =
      rootObj.mcpServers && typeof rootObj.mcpServers === 'object' && !Array.isArray(rootObj.mcpServers)
        ? { ...(rootObj.mcpServers as Record<string, unknown>) }
        : {};

    const activeKeys: string[] = [];
    for (const domain of domainsToSync) {
      const spec = DOMAIN_SPECS.find((s) => s.domain === domain)!;
      let existingKey: string | null = null;
      for (const [k, v] of Object.entries(mcpServers)) {
        if (v && typeof v === 'object') {
          const vObj = v as Record<string, unknown>;
          if (classifyCommandDomain(vObj.command, vObj.args) === domain) {
            existingKey = k;
            break;
          }
        }
      }
      const key = existingKey || spec.serverKey;
      const prev =
        mcpServers[key] && typeof mcpServers[key] === 'object'
          ? (mcpServers[key] as Record<string, unknown>)
          : {};
      const prevEnv =
        prev.env && typeof prev.env === 'object' && !Array.isArray(prev.env)
          ? (prev.env as Record<string, unknown>)
          : {};
      mcpServers[key] = {
        ...prev,
        ...buildStandardMcpEntry(symlinks[domain], homeDir, approvalPolicy),
        env: {
          ...prevEnv,
          OPL_USER_HOME: homeDir,
          OPL_DAEMON_MODE: 'auto',
          OPL_MCP_APPROVAL_POLICY: approvalPolicy,
        },
      };
      activeKeys.push(key);
    }

    const changed = atomicWriteWithBackup(
      configPath,
      `${JSON.stringify({ ...rootObj, mcpServers }, null, 2)}\n`,
      0o600,
    );
    return {
      client,
      available: true,
      status: changed ? 'configured' : 'unchanged',
      config_path: configPath,
      active_servers: activeKeys,
      mode: 'native',
    };
  } catch (err) {
    return {
      client,
      available: true,
      status: 'error',
      config_path: configPath,
      active_servers: [],
      detail: err instanceof Error ? err.message : String(err),
    };
  }
}

function parseTomlTableHeaderKeys(rawHeader: string): string[] | null {
  const keys: string[] = [];
  let i = 0;
  const n = rawHeader.length;
  while (i < n) {
    while (i < n && (rawHeader[i] === ' ' || rawHeader[i] === '\t')) i++;
    if (i >= n) return null;
    const ch = rawHeader[i];
    if (ch === '"') {
      i++;
      let key = '';
      let closed = false;
      while (i < n) {
        const c = rawHeader[i++];
        if (c === '\\') {
          if (i >= n) return null;
          const esc = rawHeader[i++];
          if (esc === 'b') key += '\b';
          else if (esc === 't') key += '\t';
          else if (esc === 'n') key += '\n';
          else if (esc === 'f') key += '\f';
          else if (esc === 'r') key += '\r';
          else key += esc;
        } else if (c === '"') {
          closed = true;
          break;
        } else {
          key += c;
        }
      }
      if (!closed) return null;
      keys.push(key);
    } else if (ch === "'") {
      i++;
      const start = i;
      const end = rawHeader.indexOf("'", start);
      if (end === -1) return null;
      keys.push(rawHeader.slice(start, end));
      i = end + 1;
    } else {
      const start = i;
      while (i < n && /[A-Za-z0-9_-]/.test(rawHeader[i])) i++;
      if (i === start) return null;
      keys.push(rawHeader.slice(start, i));
    }
    while (i < n && (rawHeader[i] === ' ' || rawHeader[i] === '\t')) i++;
    if (i < n) {
      if (rawHeader[i] !== '.') return null;
      i++;
      if (i >= n) return null;
    }
  }
  return keys.length > 0 ? keys : null;
}

export function upsertCodexTomlMcpServers(
  originalToml: string,
  entries: Array<{ key: string; command: string; domain: McpDomainId; env: Record<string, string> }>,
): { nextToml: string; activeKeys: string[] } {
  const lines = originalToml.length > 0 ? originalToml.split('\n') : [];
  const tableHeaderRe = /^\s*\[([^\[\]]+)\]\s*(?:#.*)?$/;

  interface SectionSpan {
    headerName: string;
    mcpKey: string | null;
    startLine: number;
    endLine: number;
    bodyText: string;
  }
  const sections: SectionSpan[] = [];
  let current: { headerName: string; mcpKey: string | null; startLine: number } | null = null;

  for (let i = 0; i < lines.length; i++) {
    const m = tableHeaderRe.exec(lines[i]);
    if (!m) continue;
    if (current) {
      sections.push({
        ...current,
        endLine: i,
        bodyText: lines.slice(current.startLine + 1, i).join('\n'),
      });
    }
    const headerName = m[1].trim();
    const headerKeys = parseTomlTableHeaderKeys(headerName);
    const mcpKey =
      headerKeys && headerKeys.length >= 2 && headerKeys[0] === 'mcp_servers'
        ? headerKeys[1]
        : null;
    current = { headerName, mcpKey, startLine: i };
  }
  if (current) {
    sections.push({
      ...current,
      endLine: lines.length,
      bodyText: lines.slice(current.startLine + 1).join('\n'),
    });
  }

  const activeKeys: string[] = [];
  const toAppend: string[] = [];

  for (const item of entries) {
    const existing = sections.find(
      (sec) =>
        sec.mcpKey === item.key ||
        (sec.mcpKey !== null && classifyCommandDomain(sec.bodyText) === item.domain),
    );
    if (existing && existing.mcpKey) {
      activeKeys.push(existing.mcpKey);
      continue;
    }
    activeKeys.push(item.key);
    const envPairs = Object.entries(item.env)
      .map(([k, v]) => `${k} = ${JSON.stringify(v)}`)
      .join(', ');
    const block = [
      `[mcp_servers.${item.key}]`,
      `command = ${JSON.stringify(item.command)}`,
      `args = []`,
      `env = { ${envPairs} }`,
    ].join('\n');
    toAppend.push(block);
  }

  if (toAppend.length === 0) {
    return { nextToml: originalToml, activeKeys };
  }

  const trimmedBase = originalToml.replace(/\s+$/, '');
  const prefix = trimmedBase.length > 0 ? `${trimmedBase}\n\n` : '';
  return {
    nextToml: `${prefix}${toAppend.join('\n\n')}\n`,
    activeKeys,
  };
}

function provisionCodexClient(
  homeDir: string,
  allowedDomains: McpClientServiceDomain[],
  symlinks: Record<McpDomainId, string>,
  approvalPolicy: McpApprovalPolicy,
  forceAvailable: boolean,
): ClientProvisionReport {
  const codexDir = process.env.CODEX_HOME?.trim() || path.join(homeDir, '.codex');
  const configPath = path.join(codexDir, 'config.toml');
  const available = fs.existsSync(codexDir) || forceAvailable;
  if (!available) {
    return {
      client: 'codex',
      available: false,
      status: 'skipped',
      config_path: configPath,
      active_servers: [],
      allowed_domains: [...allowedDomains],
    };
  }
  try {
    const before = fs.existsSync(configPath) ? fs.readFileSync(configPath, 'utf8') : '';
    const sharedEnv = {
      OPL_USER_HOME: homeDir,
      OPL_DAEMON_MODE: 'auto',
      OPL_MCP_APPROVAL_POLICY: approvalPolicy,
    };
    const allowedSet = new Set(allowedDomains);
    const candidates: Array<{
      key: string;
      command: string;
      domain: McpClientServiceDomain;
      env: Record<string, string>;
    }> = [
      {
        key: 'opl-agent-runner',
        command: symlinks.runner,
        domain: 'runner',
        env: sharedEnv,
      },
      {
        key: 'opl-remote-compute',
        command: symlinks.remote,
        domain: 'remote',
        env: sharedEnv,
      },
      {
        key: 'opl-desktop-control',
        command: symlinks.desktop,
        domain: 'desktop',
        env: sharedEnv,
      },
    ];
    const { nextToml, activeKeys } = upsertCodexTomlMcpServers(
      before,
      candidates.filter((entry) => allowedSet.has(entry.domain)),
    );
    const changed = atomicWriteWithBackup(configPath, nextToml, 0o600);
    return {
      client: 'codex',
      available: true,
      status: changed ? 'configured' : 'unchanged',
      config_path: configPath,
      active_servers: activeKeys,
      allowed_domains: [...allowedDomains],
      mode: 'native',
    };
  } catch (err) {
    return {
      client: 'codex',
      available: true,
      status: 'error',
      config_path: configPath,
      active_servers: [],
      allowed_domains: [...allowedDomains],
      detail: err instanceof Error ? err.message : String(err),
    };
  }
}

export function provisionMcpClients(options: ProvisionMcpOptions = {}): ProvisionMcpSummary {
  const homeDir = options.homeDir || process.env.OPL_USER_HOME || os.homedir();
  const repoDir = options.repoDir || process.env.OPL_COMPANION_RUNTIME_DIR || DEFAULT_REPO_DIR;
  const stateRoot = options.stateRoot || process.env.OPL_BRIDGE_STATE_DIR || DEFAULT_STATE_ROOT;
  const approvalPolicy = options.approvalPolicy ?? resolveMcpApprovalPolicy(options.homeDir ? { ...process.env, OPL_USER_HOME: options.homeDir } : process.env);
  const targets = options.targets ?? ['gemini', 'claude', 'codex', 'cursor'];
  const geminiInstalled = targets.includes('gemini') && isGeminiInstalledForHome(homeDir, options);

  const symlinks = ensureSpaceFreeSymlinks(homeDir, repoDir, {
    stateRoot,
    geminiInstalled,
  });

  const reports: ClientProvisionReport[] = [];

  let geminiReport: ClientProvisionReport | undefined;
  if (targets.includes('gemini')) {
    geminiReport = provisionGeminiApp(homeDir, symlinks, approvalPolicy, options);
    reports.push(geminiReport);
  }

  const skillPaths =
    options.provisionSkills !== false
      ? provisionZeroPopupSkills(homeDir, { geminiInstalled })
      : [];

  const supervisorPlugin =
    options.provisionSkills !== false
      ? provisionGeminiSupervisorPlugin(homeDir, { repoDir, stateRoot, geminiInstalled })
      : undefined;

  if (targets.includes('claude')) {
    const claudePath = path.join(homeDir, '.claude.json');
    const claudeAvailable =
      fs.existsSync(claudePath) ||
      fs.existsSync(path.join(homeDir, '.claude')) ||
      fs.existsSync(path.join(homeDir, '.local', 'bin', 'claude')) ||
      Boolean(options.targets?.includes('claude') && options.targets.length === 1);
    reports.push(
      provisionStandardJsonMcpClient(
        'claude',
        claudePath,
        claudeAvailable,
        resolveClientAllowedDomains('claude', {
          explicitDomains: options.clientServices?.claude,
          explicitHome: homeDir,
        }),
        symlinks,
        homeDir,
        approvalPolicy,
      ),
    );
  }

  if (targets.includes('codex')) {
    reports.push(
      provisionCodexClient(
        homeDir,
        resolveClientAllowedDomains('codex', {
          explicitDomains: options.clientServices?.codex,
          explicitHome: homeDir,
        }),
        symlinks,
        approvalPolicy,
        Boolean(options.targets?.includes('codex') && options.targets.length === 1),
      ),
    );
  }

  if (targets.includes('cursor')) {
    const cursorDir = path.join(homeDir, '.cursor');
    const cursorPath = path.join(cursorDir, 'mcp.json');
    const cursorAvailable =
      fs.existsSync(cursorDir) ||
      Boolean(options.targets?.includes('cursor') && options.targets.length === 1);
    reports.push(
      provisionStandardJsonMcpClient(
        'cursor',
        cursorPath,
        cursorAvailable,
        resolveClientAllowedDomains('cursor', {
          explicitDomains: options.clientServices?.cursor,
          explicitHome: homeDir,
        }),
        symlinks,
        homeDir,
        approvalPolicy,
      ),
    );
  }

  const tmpHostExec = path.join(stateRoot, 'bin', 'opl-host-exec');
  const sandboxUserHostExec = path.join(
    homeDir,
    '.gemini',
    'users',
    'user1',
    '.local',
    'bin',
    'opl-host-exec',
  );
  const geminiSkillFile = path.join(
    homeDir,
    '.gemini',
    'config',
    'skills',
    'zero-popup-exec',
    'SKILL.md',
  );
  const isRegularExec = (filePath: string): boolean => {
    try {
      const st = fs.lstatSync(filePath);
      return st.isFile() && !st.isSymbolicLink();
    } catch {
      return false;
    }
  };
  const hostExecPaths = (geminiInstalled ? [tmpHostExec, sandboxUserHostExec] : [tmpHostExec]).filter(isRegularExec);
  const geminiReadiness: GeminiEnhancementReadiness = geminiInstalled
    ? {
        installed: Boolean(geminiReport?.available),
        mcp_configured: Boolean(
          geminiReport &&
            geminiReport.available &&
            (geminiReport.status === 'configured' || geminiReport.status === 'unchanged') &&
            geminiReport.active_servers.length > 0,
        ),
        connectors_enabled: Boolean(geminiReport?.connectors_enabled),
        skill_installed: fs.existsSync(geminiSkillFile),
        sandbox_host_exec_ready: isRegularExec(tmpHostExec) && isRegularExec(sandboxUserHostExec),
        fda_verified: options.fdaGranted !== false,
        host_exec_paths: hostExecPaths,
        active_servers: geminiReport?.active_servers ?? [],
        ...(supervisorPlugin
          ? {
              gemini_supervisor_plugin_installed: supervisorPlugin.installed,
              gemini_supervisor_plugin_dir: supervisorPlugin.plugin_dir,
              gemini_ax_dispatcher_ready: supervisorPlugin.ax_dispatcher_ready,
            }
          : {}),
      }
    : {
        installed: false,
        mcp_configured: false,
        connectors_enabled: false,
        skill_installed: false,
        sandbox_host_exec_ready: false,
        fda_verified: options.fdaGranted !== false,
        host_exec_paths: hostExecPaths,
        active_servers: [],
      };

  const persistedClientServices = readPersistedMcpPolicyState(homeDir).client_services;
  const effectiveGeminiDomains =
    geminiReport?.allowed_domains ??
    resolveClientAllowedDomains('gemini', {
      explicitDomains: options.clientServices?.gemini,
      geminiPreset: options.geminiServicePreset,
      explicitHome: homeDir,
    });
  return {
    schema: 'opl.fleet.host.mcp-provision.v1',
    updated_at: new Date().toISOString(),
    approval_policy: approvalPolicy,
    gemini_service_preset: inferGeminiServicePreset(effectiveGeminiDomains),
    ...(persistedClientServices ? { client_services: persistedClientServices } : {}),
    http_mcp_url: options.httpMcpUrl ?? null,
    symlinks,
    skill_paths: skillPaths,
    gemini_readiness: geminiReadiness,
    clients: reports,
  };
}
