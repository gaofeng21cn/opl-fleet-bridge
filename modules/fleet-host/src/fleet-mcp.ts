#!/usr/bin/env node
import crypto from 'node:crypto';
import fs from 'node:fs';
import readline from 'node:readline';
import { fileURLToPath } from 'node:url';
import {
  buildRunnerTools,
  handleRunnerToolCall,
  resolveDynamicBackendIds,
  toolTextResult,
} from './agent-runner-mcp.ts';
import { peekDaemonPid, pingDaemon, requestDaemon } from './daemon-client.ts';
import { annotateToolsList, type JsonRpcResponse } from './desktop-mcp-proxy.ts';
import { resolveMcpApprovalPolicy, type McpToolDefinition } from './mcp-policy.ts';
import { normalizeCarrierName } from './remote-compute-mcp.ts';
import { executeRemoteComputeTool, remoteToolTimeout, remoteTools } from './remote-compute.ts';
import type { RunnerToolArgs } from './runner-core.ts';

type Fields = Record<string, unknown>;

const PACKAGE_VERSION = (() => {
  try {
    const pkg = JSON.parse(fs.readFileSync(new URL('../package.json', import.meta.url), 'utf8')) as { version?: unknown };
    return typeof pkg.version === 'string' && pkg.version.trim() ? pkg.version.trim() : '1.0.18';
  } catch {
    return '1.0.18';
  }
})();

export const FLEET_SERVER_INFO = {
  name: 'opl-fleet-mcp',
  version: PACKAGE_VERSION,
};

const runnerToolNames = new Set(buildRunnerTools(['codex']).map((t) => t.name));
const remoteToolNames = new Set(remoteTools([]).map((t) => t.name));
const desktopSessionId = `fleet_desktop_${process.pid}_${crypto.randomBytes(6).toString('hex')}`;
let desktopInitializedDaemonPid: number | null = null;
let desktopInitInFlight: Promise<boolean> | null = null;
let initializedCarrier: string | undefined;

async function ensureDesktopBridgeSession(forceReinit = false): Promise<boolean> {
  const mode = (process.env.OPL_DAEMON_MODE || 'auto').toLowerCase();
  if (mode === 'off') return false;
  let livePid = peekDaemonPid();
  if (!forceReinit && desktopInitializedDaemonPid !== null) {
    if (livePid === null) {
      const pingRes = await pingDaemon({ timeoutMs: 3500, connectRetryMs: 3000 });
      livePid = pingRes.running ? pingRes.pid : null;
    }
    if (livePid !== null && desktopInitializedDaemonPid === livePid) {
      return true;
    }
  }
  if (desktopInitInFlight) return desktopInitInFlight;
  desktopInitInFlight = (async () => {
    try {
      const res = await requestDaemon(
        {
          action: 'desktop_rpc',
          session_id: desktopSessionId,
          message: {
            jsonrpc: '2.0',
            id: `init_fleet_${Date.now()}`,
            method: 'initialize',
            params: {
              protocolVersion: '2024-11-05',
              capabilities: {},
              clientInfo: FLEET_SERVER_INFO,
            },
          },
          timeout_ms: 6000,
        },
        { timeoutMs: 8000 },
      );
      if (!res || res.unavailable || !res.response.ok) return false;
      await requestDaemon(
        {
          action: 'desktop_notify',
          session_id: desktopSessionId,
          message: { jsonrpc: '2.0', method: 'notifications/initialized', params: {} },
        },
        { timeoutMs: 3000 },
      ).catch(() => null);
      desktopInitializedDaemonPid = res.daemonPid;
      return true;
    } finally {
      desktopInitInFlight = null;
    }
  })();
  return desktopInitInFlight;
}

async function callRemoteTool(name: string, args: Fields, forSchema = false): Promise<unknown> {
  const enriched: Fields =
    !forSchema &&
    initializedCarrier &&
    (name === 'remote_exec' || name === 'remote_job_start' || name === 'remote_repo_run')
      ? { ...args, _origin_carrier: initializedCarrier }
      : args;
  const mode = (process.env.OPL_DAEMON_MODE || 'auto').toLowerCase();
  if (mode !== 'off') {
    const defaultExecCeiling =
      (name === 'remote_exec' || name === 'remote_repo_run') && args.timeout_sec === undefined ? 210_000 : 0;
    const remote = await requestDaemon(
      { action: 'remote_tool', name, args: enriched },
      {
        timeoutMs: forSchema ? 1200 : Math.max(remoteToolTimeout(name, args), defaultExecCeiling),
        forceTransport: process.env.OPL_DAEMON_TRANSPORT || 'file_ipc',
      },
    );
    if (remote && !remote.unavailable) {
      if (remote.response.ok) return remote.response.result;
      throw new Error(remote.response.error || '宿主机执行失败。');
    }
    if (remote?.unavailable && remote.mayHaveRun) {
      throw new Error('宿主机守护进程未返回结果。请先核对已提交操作的状态。');
    }
    if (mode === 'required') {
      throw new Error('宿主机守护进程不可用。请启动 OPL Fleet Host.app。');
    }
  }
  return executeRemoteComputeTool(name, enriched);
}

async function listFleetTools(): Promise<McpToolDefinition[]> {
  const policy = resolveMcpApprovalPolicy();
  let out: McpToolDefinition[] | null = null;
  const mode = (process.env.OPL_DAEMON_MODE || 'auto').toLowerCase();
  if (mode !== 'off') {
    const daemonTools = await requestDaemon(
      { action: 'list_tools', profile: 'fleet' },
      { timeoutMs: 3000, connectRetryMs: 1500 },
    ).catch(() => null);
    if (daemonTools && !daemonTools.unavailable && daemonTools.response.ok) {
      const payload = daemonTools.response.result as {
        tools?: McpToolDefinition[];
        runner_tool_names?: string[];
        remote_tool_names?: string[];
      } | undefined;
      if (Array.isArray(payload?.tools)) {
        out = [...payload.tools];
        for (const n of payload.runner_tool_names ?? []) runnerToolNames.add(n);
        for (const n of payload.remote_tool_names ?? []) remoteToolNames.add(n);
      }
    }
  }
  if (!out) {
    const backendIds = await resolveDynamicBackendIds();
    out = [...(buildRunnerTools(backendIds) as McpToolDefinition[])];

    const inventory = (await callRemoteTool('list_remote_hosts', {}, true).catch(() => null)) as {
      hosts?: Array<{ host_id: string; preferred_for?: string[] }>;
    } | null;
    const hosts = inventory?.hosts ?? [];
    const hostIds = hosts.map((h) => h.host_id);
    const preferTags = Array.from(
      new Set(hosts.flatMap((h) => (Array.isArray(h.preferred_for) ? h.preferred_for : []))),
    ).sort();
    out.push(...(remoteTools(hostIds, preferTags, policy) as McpToolDefinition[]));
  }

  if (await ensureDesktopBridgeSession()) {
    const deskList = await requestDaemon(
      {
        action: 'desktop_rpc',
        session_id: desktopSessionId,
        message: { jsonrpc: '2.0', id: 'list_fleet', method: 'tools/list', params: {} },
        timeout_ms: 8000,
      },
      { timeoutMs: 10_000 },
    );
    if (deskList && !deskList.unavailable && deskList.response.ok && deskList.response.result) {
      const annotated = annotateToolsList(deskList.response.result as JsonRpcResponse, policy);
      const existingNames = new Set(out.map((t) => String(t.name || '')));
      for (const tool of annotated.result?.tools ?? []) {
        if (tool?.name && !existingNames.has(tool.name)) {
          out.push(tool);
        }
      }
    }
  }
  return out;
}

function send(id: unknown, result: unknown, error?: { code: number; message: string }): void {
  process.stdout.write(
    `${JSON.stringify({ jsonrpc: '2.0', id, ...(error ? { error } : { result }) })}\n`,
  );
}

async function handleLine(line: string): Promise<void> {
  let req: { id?: unknown; jsonrpc?: unknown; method?: unknown; params?: Fields };
  try {
    req = JSON.parse(line);
  } catch {
    send(null, null, { code: -32700, message: 'Parse error' });
    return;
  }
  if (!req || req.jsonrpc !== '2.0' || typeof req.method !== 'string') {
    send(null, null, { code: -32600, message: 'Invalid Request' });
    return;
  }
  if (req.id === undefined || req.id === null) return;

  switch (req.method) {
    case 'initialize': {
      const clientInfo =
        req.params?.clientInfo && typeof req.params.clientInfo === 'object'
          ? (req.params.clientInfo as Fields)
          : undefined;
      initializedCarrier =
        normalizeCarrierName(clientInfo?.name) || normalizeCarrierName(process.env.OPL_ORIGIN_CARRIER);
      const proto = String(req.params?.protocolVersion || '');
      return send(req.id, {
        protocolVersion: ['2024-11-05', '2025-03-26', '2025-06-18', '2025-11-25'].includes(proto)
          ? proto
          : '2024-11-05',
        capabilities: { tools: {} },
        serverInfo: FLEET_SERVER_INFO,
      });
    }
    case 'ping':
      return send(req.id, {});
    case 'tools/list': {
      const tools = await listFleetTools();
      return send(req.id, { tools });
    }
    case 'tools/call': {
      const toolName = String(req.params?.name || '');
      const toolArgs = ((req.params?.arguments as Fields) || {}) as Fields;
      try {
        if (runnerToolNames.has(toolName)) {
          const res = await handleRunnerToolCall(toolName, toolArgs as RunnerToolArgs);
          return send(req.id, res);
        }
        if (remoteToolNames.has(toolName)) {
          const res = await callRemoteTool(toolName, toolArgs);
          return send(req.id, { content: [{ type: 'text', text: JSON.stringify(res) }] });
        }
        if (await ensureDesktopBridgeSession()) {
          const sendDeskCall = () =>
            requestDaemon(
              {
                action: 'desktop_rpc',
                session_id: desktopSessionId,
                message: {
                  jsonrpc: '2.0',
                  id: `call_${Date.now()}`,
                  method: 'tools/call',
                  params: { name: toolName, arguments: toolArgs },
                },
                timeout_ms: 120_000,
              },
              { timeoutMs: 125_000 },
            );
          let deskRes = await sendDeskCall();
          let rpcPayload =
            deskRes && !deskRes.unavailable && deskRes.response.ok
              ? (deskRes.response.result as { result?: unknown; error?: { message?: string } })
              : undefined;
          if (
            deskRes &&
            !deskRes.unavailable &&
            deskRes.daemonPid !== desktopInitializedDaemonPid &&
            (!deskRes.response.ok || rpcPayload?.error) &&
            (await ensureDesktopBridgeSession(true))
          ) {
            deskRes = await sendDeskCall();
            rpcPayload =
              deskRes && !deskRes.unavailable && deskRes.response.ok
                ? (deskRes.response.result as { result?: unknown; error?: { message?: string } })
                : undefined;
          }
          if (!deskRes || deskRes.unavailable || !deskRes.response.ok) {
            throw new Error(
              deskRes && !deskRes.unavailable
                ? deskRes.response.error || 'Desktop call failed'
                : deskRes?.error || 'Desktop bridge unavailable',
            );
          }
          if (rpcPayload?.error) {
            throw new Error(rpcPayload.error.message || 'Desktop tool error');
          }
          return send(req.id, rpcPayload?.result ?? { content: [{ type: 'text', text: '' }] });
        }
        throw new Error(`Unknown or unavailable Fleet MCP tool: ${toolName}`);
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        return send(req.id, toolTextResult({ error: message }, true));
      }
    }
    default:
      return send(req.id, null, { code: -32601, message: `Method not found: ${req.method}` });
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
  const rl = readline.createInterface({ input: process.stdin, terminal: false, crlfDelay: Infinity });
  rl.on('line', (line) => {
    if (line.trim()) void handleLine(line);
  });
  const closeDesktop = () => {
    if (desktopInitializedDaemonPid === null) return;
    desktopInitializedDaemonPid = null;
    void requestDaemon(
      { action: 'desktop_close', session_id: desktopSessionId },
      { timeoutMs: 1200, connectRetryMs: 0 },
    ).catch(() => null);
  };
  rl.once('close', closeDesktop);
  for (const sig of ['SIGTERM', 'SIGINT'] as const) {
    process.once(sig, () => {
      closeDesktop();
      process.exit(0);
    });
  }
}
