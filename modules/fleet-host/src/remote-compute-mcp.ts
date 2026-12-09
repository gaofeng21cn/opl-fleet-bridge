import fs from 'node:fs';
import readline from 'node:readline';
import { fileURLToPath } from 'node:url';
import { requestDaemon } from './daemon-client.ts';
import { executeRemoteComputeTool, remoteToolTimeout, remoteTools } from './remote-compute.ts';

type Fields = Record<string, unknown>;
const PACKAGE_VERSION = (() => {
  try {
    const pkg = JSON.parse(fs.readFileSync(new URL('../package.json', import.meta.url), 'utf8')) as { version?: unknown };
    return typeof pkg.version === 'string' && pkg.version.trim() ? pkg.version.trim() : '1.0.18';
  } catch {
    return '1.0.18';
  }
})();
export const serverInfo = { name: 'opl-remote-compute', version: PACKAGE_VERSION };
let initializedClientCarrier: string | undefined;

export function normalizeCarrierName(raw: unknown): string | undefined {
  if (typeof raw !== 'string' || !raw.trim()) return undefined;
  const lower = raw.trim().toLowerCase();
  if (lower.includes('codex')) return 'codex';
  if (lower.includes('antigravity') || lower === 'agy') return 'antigravity';
  if (lower.includes('gemini')) return 'gemini';
  if (lower.includes('claude')) return 'claude';
  if (lower.includes('opl') || lower.includes('studio')) return 'opl-app';
  return lower.replace(/[^a-z0-9._-]/g, '-').slice(0, 32) || undefined;
}

async function call(name: string, args: Fields, forSchema = false) {
  const enrichedArgs: Fields = (
    !forSchema &&
    initializedClientCarrier &&
    (name === 'remote_exec' || name === 'remote_job_start' || name === 'remote_repo_run')
  )
    ? { ...args, _origin_carrier: initializedClientCarrier }
    : args;
  const mode = (process.env.OPL_DAEMON_MODE || 'auto').toLowerCase();
  if (mode !== 'off') {
    const defaultExecCeiling =
      (name === 'remote_exec' || name === 'remote_repo_run') && args.timeout_sec === undefined ? 210_000 : 0;
    const remote = await requestDaemon({ action: 'remote_tool', name, args: enrichedArgs }, {
      timeoutMs: forSchema ? 1200 : Math.max(remoteToolTimeout(name, args), defaultExecCeiling),
      forceTransport: process.env.OPL_DAEMON_TRANSPORT || 'file_ipc',
    });
    if (remote && !remote.unavailable) {
      if (remote.response.ok) return remote.response.result;
      throw new Error(remote.response.error || '宿主机执行失败。');
    }
    if (remote?.unavailable && remote.mayHaveRun) {
      throw new Error('宿主机守护进程未返回结果。请先核对已提交操作的状态。');
    }
    if (mode === 'required' || remote?.unavailable) {
      throw new Error('宿主机守护进程不可用。请启动 OPL Fleet Host（OPL Fleet Host）或 opl-agent-daemon，并检查文件 IPC 权限。');
    }
  }
  return executeRemoteComputeTool(name, enrichedArgs);
}

function send(id: unknown, result: unknown, error?: { code: number; message: string }) {
  process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id, ...(error ? { error } : { result }) }) + '\n');
}

async function handle(line: string) {
  let request: { id?: unknown; jsonrpc?: unknown; method?: unknown; params?: Fields };
  try {
    request = JSON.parse(line);
  } catch {
    send(null, null, { code: -32700, message: 'Parse error' });
    return;
  }
  if (!request || request.jsonrpc !== '2.0' || typeof request.method !== 'string') {
    send(null, null, { code: -32600, message: 'Invalid Request' });
    return;
  }
  const { id, params } = request;
  if (id === undefined) return;

  switch (request.method) {
    case 'initialize': {
      const clientInfo = params?.clientInfo && typeof params.clientInfo === 'object'
        ? params.clientInfo as Fields
        : undefined;
      initializedClientCarrier = normalizeCarrierName(clientInfo?.name) || normalizeCarrierName(process.env.OPL_ORIGIN_CARRIER);
      return send(id, {
        protocolVersion: ['2024-11-05', '2025-03-26', '2025-06-18', '2025-11-25'].includes(String(params?.protocolVersion))
          ? params?.protocolVersion : '2024-11-05',
        capabilities: { tools: {} },
        serverInfo,
      });
    }
    case 'ping':
      return send(id, {});
    case 'tools/list': {
      const mode = (process.env.OPL_DAEMON_MODE || 'auto').toLowerCase();
      if (mode !== 'off') {
        const daemonTools = await requestDaemon(
          { action: 'list_tools', profile: 'remote' },
          {
            timeoutMs: 3000,
            connectRetryMs: 1500,
            forceTransport: process.env.OPL_DAEMON_TRANSPORT || 'file_ipc',
          },
        ).catch(() => null);
        if (daemonTools && !daemonTools.unavailable && daemonTools.response.ok) {
          const payload = daemonTools.response.result as { tools?: unknown[] } | undefined;
          if (Array.isArray(payload?.tools)) {
            return send(id, { tools: payload.tools });
          }
        }
      }
      const inventory = await call('list_remote_hosts', {}, true).catch(() => null) as {
        hosts?: { host_id: string; preferred_for?: string[] }[];
      } | null;
      const hosts = inventory?.hosts ?? [];
      const hostIds = hosts.map(({ host_id }) => host_id);
      const preferTags = Array.from(new Set(
        hosts.flatMap(({ preferred_for }) => Array.isArray(preferred_for) ? preferred_for : []),
      )).sort();
      return send(id, { tools: remoteTools(hostIds, preferTags) });
    }
    case 'tools/call': {
      try {
        const result = await call(String(params?.name ?? ''), (params?.arguments || {}) as Fields);
        return send(id, { content: [{ type: 'text', text: JSON.stringify(result) }] });
      } catch (err) {
        const error = err instanceof Error ? err.message : '远端操作失败。';
        return send(id, { isError: true, content: [{ type: 'text', text: JSON.stringify({ error }) }] });
      }
    }
    default:
      return send(id, null, { code: -32601, message: 'Method not found' });
  }
}

function isExecutedDirectly(): boolean {
  if (!process.argv[1]) return false;
  try {
    return fs.realpathSync(process.argv[1]) === fs.realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
}

if (isExecutedDirectly()) {
  const reader = readline.createInterface({ input: process.stdin, terminal: false, crlfDelay: Infinity });
  reader.on('line', (line) => {
    if (line.trim()) void handle(line);
  });
}
