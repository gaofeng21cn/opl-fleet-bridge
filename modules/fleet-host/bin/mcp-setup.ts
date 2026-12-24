#!/usr/bin/env node
import fs from 'node:fs';
import path from 'node:path';
import { getDaemonPaths, type DaemonMeta } from '../src/agent-daemon.ts';
import { provisionMcpClients, type ProvisionClientId } from '../src/mcp-auto-config.ts';
import { DEFAULT_MCP_HTTP_PORT } from '../src/mcp-http-server.ts';
import {
  GEMINI_SERVICE_PRESET_DOMAINS,
  normalizeClientServiceDomains,
  normalizeGeminiServicePreset,
  writePersistedMcpPolicyState,
  type ClientServiceAllowlistMap,
  type GeminiMcpServicePreset,
  type McpApprovalPolicy,
  type McpClientServiceDomain,
} from '../src/mcp-policy.ts';
import { hasLocalFullDiskAccess } from '../src/remote-compute.ts';

const args = process.argv.slice(2);
let policy: McpApprovalPolicy | undefined;
let geminiPreset: GeminiMcpServicePreset | undefined;
let clientServicesPatch: Partial<Record<ProvisionClientId, McpClientServiceDomain[] | null>> | undefined;
let jsonOut = false;
let printHttp = false;
let targets: ProvisionClientId[] | undefined;

for (let i = 0; i < args.length; i++) {
  const arg = args[i];
  if (arg === '--json') {
    jsonOut = true;
  } else if (arg === '--print-http') {
    printHttp = true;
  } else if (arg === '--policy' && args[i + 1]) {
    const next = args[++i];
    if (next === 'unattended' || next === 'strict') {
      policy = next;
    }
  } else if (arg === '--clients' && args[i + 1]) {
    targets = args[++i]
      .split(',')
      .map((s) => s.trim() as ProvisionClientId)
      .filter((s): s is ProvisionClientId => ['gemini', 'claude', 'codex', 'cursor'].includes(s));
  } else if (arg === '--gemini-preset' && args[i + 1]) {
    const parsedPreset = normalizeGeminiServicePreset(args[++i]);
    if (parsedPreset) {
      geminiPreset = parsedPreset;
      clientServicesPatch = {
        ...(clientServicesPatch ?? {}),
        gemini: parsedPreset === 'default' ? null : [...GEMINI_SERVICE_PRESET_DOMAINS[parsedPreset]],
      };
    }
  } else if (arg === '--client-services' && args[i + 1]) {
    const rawSpec = args[++i];
    for (const part of rawSpec.split(';')) {
      const [rawClient, rawDomains] = part.split('=');
      const client = (rawClient || '').trim().toLowerCase() as ProvisionClientId;
      if (!['gemini', 'claude', 'codex', 'cursor'].includes(client)) continue;
      if ((rawDomains || '').trim().toLowerCase() === 'default') {
        clientServicesPatch = { ...(clientServicesPatch ?? {}), [client]: null };
      } else {
        const parsedDomains = normalizeClientServiceDomains(rawDomains);
        if (parsedDomains && parsedDomains.length > 0) {
          clientServicesPatch = { ...(clientServicesPatch ?? {}), [client]: parsedDomains };
        }
      }
    }
  }
}

const daemonPaths = getDaemonPaths();
let httpMcpUrl: string | null = null;
try {
  const meta = JSON.parse(fs.readFileSync(daemonPaths.metaPath, 'utf8')) as DaemonMeta;
  httpMcpUrl = meta.http_mcp_url ?? null;
} catch {
  // The daemon may not have started yet.
}

if (printHttp) {
  let token = '';
  for (const tokenPath of [daemonPaths.httpTokenPath, daemonPaths.persistentHttpTokenPath]) {
    if (!tokenPath) continue;
    try {
      token = fs.readFileSync(tokenPath, 'utf8').trim();
      if (token) break;
    } catch {
      // Try the other state location.
    }
  }
  if (!token) {
    console.error('未找到 mcp-http.token，请先启动 OPL Fleet Host。');
    process.exit(1);
  }
  console.log(JSON.stringify({
    http_mcp_url: httpMcpUrl ?? `http://127.0.0.1:${DEFAULT_MCP_HTTP_PORT}/mcp`,
    headers: { Authorization: `Bearer ${token}` },
  }, null, 2));
  process.exit(0);
}

if (policy || clientServicesPatch) {
  writePersistedMcpPolicyState({
    ...(policy ? { approval_policy: policy } : {}),
    ...(clientServicesPatch ? { client_services: clientServicesPatch } : {}),
  });
}

const explicitClientServices: ClientServiceAllowlistMap = {};
if (clientServicesPatch) {
  for (const [k, v] of Object.entries(clientServicesPatch)) {
    if (Array.isArray(v) && v.length > 0) {
      explicitClientServices[k as ProvisionClientId] = v;
    }
  }
}

const summary = provisionMcpClients({
  stateRoot: daemonPaths.stateRoot,
  fdaGranted: hasLocalFullDiskAccess(),
  httpMcpUrl,
  ...(policy ? { approvalPolicy: policy } : {}),
  ...(geminiPreset ? { geminiServicePreset: geminiPreset } : {}),
  ...(Object.keys(explicitClientServices).length > 0 ? { clientServices: explicitClientServices } : {}),
  ...(targets && targets.length > 0 ? { targets } : {}),
});

const summaryTempPath = `${daemonPaths.provisionSummaryPath}.tmp.${process.pid}`;
try {
  fs.mkdirSync(path.dirname(daemonPaths.provisionSummaryPath), { recursive: true, mode: 0o700 });
  fs.writeFileSync(summaryTempPath, `${JSON.stringify(summary, null, 2)}\n`, { mode: 0o600 });
  fs.renameSync(summaryTempPath, daemonPaths.provisionSummaryPath);
} catch {
  try { fs.rmSync(summaryTempPath, { force: true }); } catch { /* optional diagnostic state */ }
}

if (jsonOut) {
  process.stdout.write(`${JSON.stringify(summary, null, 2)}\n`);
} else {
  console.log(`=== OPL Fleet Host · MCP 自动配置 (${summary.approval_policy}) ===`);
  for (const c of summary.clients) {
    if (!c.available) {
      console.log(`- ${c.client.padEnd(8)} : SKIP (${c.detail || '未安装'})`);
      continue;
    }
    console.log(
      `- ${c.client.padEnd(8)} : ${c.status.toUpperCase()} -> ${c.config_path} [${c.active_servers.join(', ')}]${c.detail ? ` (${c.detail})` : ''}`,
    );
  }
}
