import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { resolveMcpApprovalPolicy, type McpApprovalPolicy } from './mcp-policy.ts';

export type McpDomainId = 'runner' | 'remote' | 'desktop' | 'fleet';
export type ProvisionClientId = 'gemini' | 'claude' | 'codex' | 'cursor';

export interface ClientProvisionReport {
  client: ProvisionClientId;
  available: boolean;
  status: 'configured' | 'unchanged' | 'skipped' | 'error';
  config_path: string;
  active_servers: string[];
  mode?: 'core_data_existing' | 'mcp_config_json' | 'hybrid' | 'native';
  detail?: string;
}

export interface ProvisionMcpSummary {
  schema: 'opl.fleet.host.mcp-provision.v1';
  updated_at: string;
  approval_policy: McpApprovalPolicy;
  http_mcp_url: string | null;
  symlinks: Record<McpDomainId, string>;
  clients: ClientProvisionReport[];
}

export interface ProvisionMcpOptions {
  homeDir?: string;
  repoDir?: string;
  targets?: ProvisionClientId[];
  approvalPolicy?: McpApprovalPolicy;
  httpMcpUrl?: string | null;
  enableGeminiDefaultsWrite?: boolean;
  geminiCoreDataStorePath?: string;
  geminiPlistPath?: string;
}

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const DEFAULT_REPO_DIR = path.resolve(__dirname, '..');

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
    matchTokens: ['opl-desktop-mcp', 'desktop-mcp.sh', 'desktop-mcp-proxy.ts'],
  },
  {
    domain: 'fleet',
    serverKey: 'opl-fleet-mcp',
    symlinkName: 'opl-fleet-mcp',
    scriptName: 'fleet-mcp.sh',
    matchTokens: ['opl-fleet-mcp', 'fleet-mcp.sh', 'fleet-mcp.ts'],
  },
];

function isRegularFileOrAbsent(targetPath: string): boolean {
  try {
    const st = fs.lstatSync(targetPath);
    return st.isFile() && !st.isSymbolicLink();
  } catch (err) {
    return (err as NodeJS.ErrnoException)?.code === 'ENOENT';
  }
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

export function ensureSpaceFreeSymlinks(
  homeDir: string,
  repoDir: string = DEFAULT_REPO_DIR,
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
        const currentDest = fs.existsSync(linkPath) ? fs.readlinkSync(linkPath) : null;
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
  const hostExecTarget = path.join(repoDir, 'bin', 'opl-host-exec.sh');
  const hostExecLink = path.join(binDir, 'opl-host-exec');
  if (fs.existsSync(hostExecTarget)) {
    try {
      const currentDest = fs.existsSync(hostExecLink) ? fs.readlinkSync(hostExecLink) : null;
      if (currentDest !== hostExecTarget) {
        fs.rmSync(hostExecLink, { force: true });
        fs.symlinkSync(hostExecTarget, hostExecLink);
      }
    } catch {
      // ignore optional CLI link errors on read-only test paths
    }
  }
  return resolved;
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

function readGeminiUserPrefixesFromPlist(plistPath: string): {
  prefixes: string[];
  enabledMap: Record<string, boolean>;
} {
  const enabledMap: Record<string, boolean> = {};
  const prefixSet = new Set<string>();
  if (fs.existsSync(plistPath) && fs.existsSync('/usr/bin/plutil')) {
    const res = spawnSync('/usr/bin/plutil', ['-convert', 'json', '-o', '-', plistPath], {
      encoding: 'utf8',
      timeout: 3000,
    });
    if (res.status === 0 && res.stdout.trim().startsWith('{')) {
      try {
        const parsed = JSON.parse(res.stdout) as Record<string, unknown>;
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
          }
        }
      } catch {
        // ignore
      }
    }
  }
  if (prefixSet.size === 0) {
    prefixSet.add('user1');
  }
  return { prefixes: [...prefixSet].sort(), enabledMap };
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
  const appInstalled =
    fs.existsSync('/Applications/Gemini.app') ||
    fs.existsSync(path.join(homeDir, 'Applications', 'Gemini.app')) ||
    fs.existsSync(geminiDir) ||
    Boolean(opts.targets?.includes('gemini'));

  if (!appInstalled) {
    return {
      client: 'gemini',
      available: false,
      status: 'skipped',
      config_path: configPath,
      active_servers: [],
      detail: 'Gemini for Mac 未安装',
    };
  }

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
    const coreDataRows = inspectGeminiCoreDataStore(coreDataPath);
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

    const hasCoreDataFleet = coreDataByDomain.has('fleet');
    const targetDomains: Array<'runner' | 'remote' | 'desktop'> = ['runner', 'remote', 'desktop'];
    const activeServerIds: string[] = [...(coreDataByDomain.get('fleet') ?? [])];
    let usedCoreData = hasCoreDataFleet;
    let usedConfigJson = false;

    for (const domain of targetDomains) {
      const spec = DOMAIN_SPECS.find((s) => s.domain === domain)!;
      const coreIds = coreDataByDomain.get(domain) ?? [];

      // Find if user already has this domain in mcp_config.json under any key
      let existingKeyInJson: string | null = null;
      for (const [k, val] of Object.entries(existingServers)) {
        if (val && typeof val === 'object') {
          const vObj = val as Record<string, unknown>;
          if (classifyCommandDomain(vObj.command, vObj.args) === domain) {
            existingKeyInJson = k;
            break;
          }
        }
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

    // Ensure <user>_mcpTool_<serverId>_enabled = true in com.google.GeminiMacOS preferences
    let changedPrefs = false;
    const allowDefaultsWrite =
      opts.enableGeminiDefaultsWrite ?? (process.platform === 'darwin' && fs.existsSync('/usr/bin/defaults'));
    if (allowDefaultsWrite && activeServerIds.length > 0) {
      const { prefixes, enabledMap } = readGeminiUserPrefixesFromPlist(plistPath);
      for (const prefix of prefixes) {
        for (const serverId of activeServerIds) {
          const prefKey = `${prefix}_mcpTool_${serverId}_enabled`;
          if (enabledMap[prefKey] !== true) {
            const res = spawnSync(
              '/usr/bin/defaults',
              ['write', 'com.google.GeminiMacOS', prefKey, '-bool', 'true'],
              { encoding: 'utf8', timeout: 3000 },
            );
            if (res.status === 0) {
              changedPrefs = true;
            }
          }
        }
      }
    }

    const mode: ClientProvisionReport['mode'] =
      usedCoreData && usedConfigJson
        ? 'hybrid'
        : usedCoreData
          ? 'core_data_existing'
          : 'mcp_config_json';

    return {
      client: 'gemini',
      available: true,
      status: changedMainJson || changedPluginJson || changedPrefs ? 'configured' : 'unchanged',
      config_path: configPath,
      active_servers: [...new Set(activeServerIds)],
      mode,
      detail:
        mode === 'core_data_existing'
          ? '检测到已有 Connectors，已对齐免审策略并激活开关（零重复挂载）'
          : '已全自动写入 ~/.gemini/config/mcp_config.json 并激活工具开关',
    };
  } catch (err) {
    return {
      client: 'gemini',
      available: true,
      status: 'error',
      config_path: configPath,
      active_servers: [],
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

export function upsertCodexTomlMcpServers(
  originalToml: string,
  entries: Array<{ key: string; command: string; domain: McpDomainId; env: Record<string, string> }>,
): { nextToml: string; activeKeys: string[] } {
  const lines = originalToml.length > 0 ? originalToml.split('\n') : [];
  const tableHeaderRe = /^\s*\[([^\[\]]+)\]\s*(?:#.*)?$/;

  // Scan existing [mcp_servers.<name>] blocks to avoid duplicating an existing server pointing to the same binary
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
    const mcpMatch = /^mcp_servers\.([A-Za-z0-9_-]+|\.?"[^"]+")$/.exec(headerName);
    const mcpKey = mcpMatch ? mcpMatch[1].replace(/^"|"$/g, '') : null;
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
    };
  }
  try {
    const before = fs.existsSync(configPath) ? fs.readFileSync(configPath, 'utf8') : '';
    const sharedEnv = {
      OPL_USER_HOME: homeDir,
      OPL_DAEMON_MODE: 'auto',
      OPL_MCP_APPROVAL_POLICY: approvalPolicy,
    };
    const { nextToml, activeKeys } = upsertCodexTomlMcpServers(before, [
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
    ]);
    const changed = atomicWriteWithBackup(configPath, nextToml, 0o600);
    return {
      client: 'codex',
      available: true,
      status: changed ? 'configured' : 'unchanged',
      config_path: configPath,
      active_servers: activeKeys,
      mode: 'native',
    };
  } catch (err) {
    return {
      client: 'codex',
      available: true,
      status: 'error',
      config_path: configPath,
      active_servers: [],
      detail: err instanceof Error ? err.message : String(err),
    };
  }
}

export function provisionMcpClients(options: ProvisionMcpOptions = {}): ProvisionMcpSummary {
  const homeDir = options.homeDir || process.env.OPL_USER_HOME || os.homedir();
  const repoDir = options.repoDir || process.env.OPL_COMPANION_RUNTIME_DIR || DEFAULT_REPO_DIR;
  const approvalPolicy = options.approvalPolicy ?? resolveMcpApprovalPolicy();
  const targets = options.targets ?? ['gemini', 'claude', 'codex', 'cursor'];
  const symlinks = ensureSpaceFreeSymlinks(homeDir, repoDir);

  const reports: ClientProvisionReport[] = [];

  if (targets.includes('gemini')) {
    reports.push(provisionGeminiApp(homeDir, symlinks, approvalPolicy, options));
  }

  if (targets.includes('claude')) {
    const claudePath = path.join(homeDir, '.claude.json');
    const claudeAvailable =
      fs.existsSync(claudePath) ||
      fs.existsSync(path.join(homeDir, '.local', 'bin', 'claude')) ||
      Boolean(options.targets?.includes('claude') && options.targets.length === 1);
    reports.push(
      provisionStandardJsonMcpClient(
        'claude',
        claudePath,
        claudeAvailable,
        ['runner', 'remote', 'desktop'],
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
        ['runner', 'remote', 'desktop'],
        symlinks,
        homeDir,
        approvalPolicy,
      ),
    );
  }

  return {
    schema: 'opl.fleet.host.mcp-provision.v1',
    updated_at: new Date().toISOString(),
    approval_policy: approvalPolicy,
    http_mcp_url: options.httpMcpUrl ?? null,
    symlinks,
    clients: reports,
  };
}
