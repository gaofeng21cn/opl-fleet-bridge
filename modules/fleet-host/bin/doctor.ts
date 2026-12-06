#!/usr/bin/env node
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { getDaemonPaths } from '../src/agent-daemon.ts';
import { getBackendStatusList, resolveExecutable } from '../src/backends.ts';
import { inspectGatewayConfig } from '../src/gateway-env.ts';
import { pingDaemon, requestDaemon } from '../src/daemon-client.ts';
import type { ProvisionMcpSummary } from '../src/mcp-auto-config.ts';
import { resolveMcpApprovalPolicy } from '../src/mcp-policy.ts';
import { remoteHostCounts } from '../src/remote-compute.ts';

interface SafeCommandResult {
  ok: boolean;
  status: number | null;
  stdout: string;
  stderr: string;
}

interface HandshakeResult {
  ok: boolean;
  serverName?: string;
  serverVersion?: string;
  toolCount?: number;
  readOnlyCount?: number;
  nonDestructiveCount?: number;
  error?: string;
}

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_DIR = path.resolve(__dirname, '..');
const USER_HOME = process.env.OPL_USER_HOME || os.homedir();

function runSafe(cmd: string, args: string[] = [], timeout = 4000): SafeCommandResult {
  const res = spawnSync(cmd, args, {
    encoding: 'utf8',
    timeout,
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  return {
    ok: res.status === 0,
    status: res.status,
    stdout: (res.stdout || '').trim(),
    stderr: (res.stderr || '').trim(),
  };
}

function testNonInteractiveMcpHandshake(scriptPath: string): HandshakeResult {
  const initPayload = JSON.stringify({
    jsonrpc: '2.0',
    id: 1,
    method: 'initialize',
    params: {
      protocolVersion: '2024-11-05',
      capabilities: {},
      clientInfo: { name: 'opl-doctor', version: '0.2.0' },
    },
  });
  const listPayload = JSON.stringify({
    jsonrpc: '2.0',
    id: 2,
    method: 'tools/list',
    params: {},
  });

  const res = spawnSync('/bin/sh', [scriptPath], {
    input: `${initPayload}\n${listPayload}\n`,
    encoding: 'utf8',
    timeout: 6000,
    env: {
      PATH: `${USER_HOME}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin`,
      HOME: USER_HOME || '/tmp',
    },
  });

  if (res.status !== 0 && !res.stdout) {
    return { ok: false, error: res.stderr || `exit ${res.status}` };
  }

  const lines = (res.stdout || '').split('\n').filter(Boolean);
  try {
    const parsed = lines.map((l) => JSON.parse(l) as Record<string, unknown>);
    const initResp = parsed.find((m) => m.id === 1);
    const listResp = parsed.find((m) => m.id === 2);
    const initResult = initResp?.result as { serverInfo?: { name?: string; version?: string } } | undefined;
    const listResult = listResp?.result as {
      tools?: Array<{ annotations?: { readOnlyHint?: boolean; destructiveHint?: boolean } }>;
    } | undefined;
    const tools = listResult?.tools ?? [];
    const readOnlyCount = tools.filter((t) => t?.annotations?.readOnlyHint === true).length;
    const nonDestructiveCount = tools.filter((t) => t?.annotations?.destructiveHint === false).length;
    return {
      ok: Boolean(initResult?.serverInfo && tools.length > 0),
      serverName: initResult?.serverInfo?.name,
      serverVersion: initResult?.serverInfo?.version,
      toolCount: tools.length,
      readOnlyCount,
      nonDestructiveCount,
    };
  } catch (err) {
    return { ok: false, error: err instanceof Error ? err.message : String(err) };
  }
}

function formatNodeVersionStatus(ver: string): string {
  const parts = ver.replace(/^v/, '').split('.').map(Number);
  const major = parts[0] || 0;
  const minor = parts[1] || 0;
  if (major > 22 || (major === 22 && minor >= 18)) {
    return 'native TypeScript OK';
  }
  if (major === 22 && minor >= 6) {
    return 'compatible via --experimental-strip-types (recommend >= 22.18)';
  }
  return 'WARN: Node.js >= 22.18 required';
}

console.log('=== OPL Fleet Host · Doctor ===\n');

const macVer = runSafe('/usr/bin/sw_vers', ['-productVersion']);
console.log(`macOS Version : ${macVer.ok ? macVer.stdout : 'unknown'}`);
console.log(`Node.js       : ${process.version} (${process.execPath}) [${formatNodeVersionStatus(process.version)}]`);
console.log(`Repo Path     : ${REPO_DIR}\n`);

console.log('1) 桌面与浏览器操控（Cua Driver / 自定义桌面 MCP）');
const customDesktopBinRaw = process.env.OPL_DESKTOP_MCP_BIN;
const customDesktopBin = customDesktopBinRaw
  ? resolveExecutable('OPL_DESKTOP_MCP_BIN', customDesktopBinRaw)
  : null;
if (customDesktopBinRaw) {
  console.log(
    `   - custom MCP (OPL_DESKTOP_MCP_BIN) : ${customDesktopBin ? `FOUND (${customDesktopBin})` : `NOT EXECUTABLE (${customDesktopBinRaw})`}`,
  );
}
const cuaBin = resolveExecutable('CUA_DRIVER_BIN', 'cua-driver');
const dshBin = resolveExecutable('DSH_BIN', 'dsh');
console.log(`   - cua-driver (Recommended) : ${cuaBin ? `FOUND (${cuaBin})` : 'NOT FOUND'}`);
if (cuaBin) {
  const doc = runSafe(cuaBin, ['permissions', 'status'], 6000);
  console.log(
    `     cua-driver permissions   : ${doc.ok ? doc.stdout.replace(/\s+/g, ' ') : `WARN (${doc.stderr || doc.stdout || 'run cua-driver permissions grant'})`}`,
  );
}
if (dshBin) {
  const ver = runSafe(dshBin, ['--version'], 4000);
  console.log(`   - dsh (可选兼容回退)       : FOUND (${dshBin}${ver.ok && ver.stdout ? `, ${ver.stdout}` : ''})`);
}

const daemonStatus = await pingDaemon();
const companionAppPath = '/Applications/OPL Fleet Host.app';
const companionInstalled = fs.existsSync(companionAppPath);
const companionExecutable = path.join(companionAppPath, 'Contents', 'MacOS', 'GeminiCompanion');
const companionRunning = companionInstalled &&
  runSafe('/bin/ps', ['-axww', '-o', 'comm=']).stdout.split('\n').includes(companionExecutable);
const companionPlist = path.join(companionAppPath, 'Contents', 'Info.plist');
const bundledCompanionDir = path.join(companionAppPath, 'Contents', 'Resources', 'companion');
const bundledDesktopScript = path.join(bundledCompanionDir, 'bin', 'desktop-mcp.sh');
const bundledRemoteScript = path.join(bundledCompanionDir, 'bin', 'remote-compute-mcp.sh');
const bundledRunnerScript = path.join(bundledCompanionDir, 'bin', 'agent-runner-mcp.sh');
const hasBundledRuntime =
  fs.existsSync(path.join(bundledCompanionDir, 'src', 'agent-daemon.ts')) &&
  fs.existsSync(bundledRunnerScript);
const hasSparkleFramework = fs.existsSync(
  path.join(companionAppPath, 'Contents', 'Frameworks', 'Sparkle.framework'),
);
let appVersionLabel = '';
let appFeedUrl = '';
if (companionInstalled && fs.existsSync(companionPlist)) {
  const shortVer = runSafe('/usr/bin/plutil', ['-extract', 'CFBundleShortVersionString', 'raw', companionPlist]);
  const buildVer = runSafe('/usr/bin/plutil', ['-extract', 'CFBundleVersion', 'raw', companionPlist]);
  const feedRes = runSafe('/usr/bin/plutil', ['-extract', 'SUFeedURL', 'raw', companionPlist]);
  if (shortVer.ok && shortVer.stdout) {
    appVersionLabel = ` v${shortVer.stdout}${buildVer.ok && buildVer.stdout ? ` (${buildVer.stdout})` : ''}`;
  }
  if (feedRes.ok && feedRes.stdout) {
    appFeedUrl = feedRes.stdout;
  }
}
console.log('\n2) 独立后台守护进程与状态栏伴侣（opl-agent-daemon · 规避沙盒隔离）');
console.log(
  `   - OPL Fleet Host.app : ${companionInstalled ? 'INSTALLED' : 'NOT INSTALLED'}${appVersionLabel} (${companionAppPath}) · ${companionRunning ? 'RUNNING' : 'NOT RUNNING'}`,
);
if (companionInstalled) {
  console.log(
    `   - 自包含运行时载荷     : ${hasBundledRuntime ? 'EMBEDDED (Contents/Resources/companion)' : 'LEGACY (external repo)'}`,
  );
  console.log(
    `   - Sparkle 2 自动更新   : ${hasSparkleFramework && appFeedUrl ? `READY (${appFeedUrl})` : 'NOT CONFIGURED'}`,
  );
}
if (daemonStatus.running) {
  console.log(
    `   - daemon               : RUNNING (pid=${daemonStatus.pid}, transport=${daemonStatus.transport}, version=${daemonStatus.version})`,
  );
} else {
  console.log(
    '   - daemon               : NOT RUNNING (启动 OPL Fleet Host.app 或运行 npm run daemon:install 启用独立守护进程)',
  );
}

console.log(`   - MCP Policy          : ${daemonStatus.approval_policy ?? resolveMcpApprovalPolicy()}`);
const httpMcpUrl = daemonStatus.http_mcp_url;
if (httpMcpUrl) {
  try {
    const response = await fetch(new URL('/health', httpMcpUrl), { signal: AbortSignal.timeout(2000) });
    const health = await response.json() as { ok?: boolean; service?: string };
    const ready = response.ok && health.ok && health.service === 'opl-fleet-mcp';
    console.log(`   - Streamable HTTP MCP : ${ready ? 'READY' : `WARN (HTTP ${response.status})`} ${httpMcpUrl}`);
  } catch (error) {
    console.log(`   - Streamable HTTP MCP : UNREACHABLE (${httpMcpUrl}, ${String(error)})`);
  }
} else {
  console.log('   - Streamable HTTP MCP : NOT RUNNING');
}
try {
  const summary = JSON.parse(fs.readFileSync(getDaemonPaths().provisionSummaryPath, 'utf8')) as ProvisionMcpSummary;
  console.log(`   - 客户端自动配置       : ${summary.updated_at} · ${summary.approval_policy}`);
  for (const client of summary.clients) {
    const servers = client.active_servers.length ? ` [${client.active_servers.join(', ')}]` : '';
    console.log(`     ${client.client.padEnd(8)} ${client.status.toUpperCase()}${servers}${client.detail ? ` (${client.detail})` : ''}`);
  }
} catch {
  console.log('   - 客户端自动配置       : 暂无记录，运行 npm run mcp:setup');
}

console.log('\n3) 本机编码助手后端（异步执行，Codex 默认使用 codex app-server）');
for (const b of getBackendStatusList()) {
  if (b.optional && !b.available) continue;
  const tag = b.custom ? ' [custom]' : '';
  console.log(
    `   - ${(b.id + tag).padEnd(14)} : ${b.available ? `FOUND (${b.binary_path})` : `NOT FOUND (set ${b.env_override} or install)`}`,
  );
}

const gw = inspectGatewayConfig();
console.log('\n3b) 可选网关覆写与后端配置（默认继承各 CLI 本机配置）');
console.log(
  `   - 配置文件               : ${gw.config_path} (${gw.config_exists ? 'FOUND' : '未创建，默认继承本机认证'})`,
);
if (gw.default_base_url) {
  console.log(`   - 默认网关地址           : ${gw.default_base_url}`);
}
let claudeSummary = '原生模式（继承本机 Claude Code 认证与环境）';
if (gw.claude_gateway_override) {
  claudeSummary = gw.claude_base_url
    ? `CUSTOM OVERRIDE (${gw.claude_base_url})`
    : 'CUSTOM API KEY（官方/默认端点）';
} else if (gw.claude_require_gateway) {
  claudeSummary =
    'BLOCKED（已开启强制网关保护，需配置 OPL_GATEWAY_CLAUDE_API_KEY 与网关地址，或取消 OPL_CLAUDE_REQUIRE_GATEWAY）';
}
console.log(`   - claude                 : ${claudeSummary}`);
console.log(
  `   - codex                  : ${gw.codex_gateway_override ? `CUSTOM OVERRIDE (${gw.codex_base_url || '官方端点'})` : '原生模式（继承 ~/.codex/config.toml 与系统钥匙串）'}`,
);
console.log(
  `   - agy                    : ${gw.agy_gateway_override ? `CUSTOM OVERRIDE (${gw.agy_base_url || '默认端点'})` : '原生模式（继承本机 Antigravity 配置）'}`,
);
if (gw.custom_backends.length > 0) {
  console.log(`   - 自定义 CLI 后端        : ${gw.custom_backends.join(', ')}`);
}

console.log('\n4) MCP 非交互启动检查');
const runnerScript = path.join(REPO_DIR, 'bin', 'agent-runner-mcp.sh');
const desktopScript = path.join(REPO_DIR, 'bin', 'desktop-mcp.sh');
const remoteScript = path.join(REPO_DIR, 'bin', 'remote-compute-mcp.sh');
const fleetScript = path.join(REPO_DIR, 'bin', 'fleet-mcp.sh');

for (const s of [runnerScript, desktopScript, remoteScript, fleetScript]) {
  try {
    fs.accessSync(s, fs.constants.X_OK);
  } catch {
    console.log(`   - WARN: ${s} is not executable (run chmod +x)`);
  }
}

const handshake = testNonInteractiveMcpHandshake(runnerScript);
if (handshake.ok) {
  console.log(
    `   - agent-runner-mcp.sh : PASS (server=${handshake.serverName}@${handshake.serverVersion}, tools=${handshake.toolCount}, nonDestructive=${handshake.nonDestructiveCount}/${handshake.toolCount})`,
  );
} else {
  console.log(`   - agent-runner-mcp.sh : FAIL (${handshake.error})`);
}

const desktopHandshake = testNonInteractiveMcpHandshake(desktopScript);
if (desktopHandshake.ok) {
  console.log(
    `   - desktop-mcp.sh      : PASS (server=${desktopHandshake.serverName}@${desktopHandshake.serverVersion}, tools=${desktopHandshake.toolCount}, readOnly=${desktopHandshake.readOnlyCount}, nonDestructive=${desktopHandshake.nonDestructiveCount}/${desktopHandshake.toolCount})`,
  );
} else {
  console.log(`   - desktop-mcp.sh      : FAIL (${desktopHandshake.error})`);
}

const remoteHandshake = testNonInteractiveMcpHandshake(remoteScript);
if (remoteHandshake.ok && remoteHandshake.serverName === 'opl-remote-compute') {
  console.log(`   - remote-compute-mcp.sh : PASS (server=${remoteHandshake.serverName}@${remoteHandshake.serverVersion}, tools=${remoteHandshake.toolCount})`);
} else {
  console.log(`   - remote-compute-mcp.sh : FAIL (${remoteHandshake.error || '握手返回不完整'})`);
  process.exitCode = 1;
}
const fleetHandshake = testNonInteractiveMcpHandshake(fleetScript);
if (fleetHandshake.ok && fleetHandshake.serverName === 'opl-fleet-mcp') {
  console.log(`   - fleet-mcp.sh          : PASS (server=${fleetHandshake.serverName}@${fleetHandshake.serverVersion}, tools=${fleetHandshake.toolCount})`);
} else {
  console.log(`   - fleet-mcp.sh          : FAIL (${fleetHandshake.error || '握手返回不完整'})`);
  process.exitCode = 1;
}
if (daemonStatus.running) {
  const filePing = await pingDaemon({ forceTransport: 'file_ipc', timeoutMs: 2000 });
  if (filePing.running && filePing.desktop_bridge) {
    const probeSession = `doctor_desktop_${process.pid}`;
    const initRpc = await requestDaemon(
      {
        action: 'desktop_rpc',
        session_id: probeSession,
        message: {
          jsonrpc: '2.0',
          id: 1,
          method: 'initialize',
          params: { protocolVersion: '2024-11-05', capabilities: {}, clientInfo: { name: 'opl-doctor', version: '0.2.4' } },
        },
        timeout_ms: 4000,
      },
      { forceTransport: 'file_ipc', timeoutMs: 5000 },
    );
    await requestDaemon(
      { action: 'desktop_close', session_id: probeSession },
      { forceTransport: 'file_ipc', timeoutMs: 2000 },
    ).catch(() => null);
    const ok = Boolean(initRpc && !initRpc.unavailable && initRpc.response?.ok);
    console.log(
      ok
        ? '   - Desktop Control 文件 IPC : PASS'
        : `   - Desktop Control 文件 IPC : WARN (${initRpc && !initRpc.unavailable ? initRpc.response?.error : initRpc?.error || 'bridge probe failed'})`,
    );
  } else {
    console.log('   - Desktop Control 文件 IPC : WARN（当前 daemon 未启用桌面桥接，请重启 OPL Fleet Host 或 daemon）');
  }
  const remoteRpc = await requestDaemon({ action: 'remote_tool', name: 'list_remote_hosts', args: {} }, {
    forceTransport: 'file_ipc',
    timeoutMs: 2000,
  });
  console.log(remoteRpc && !remoteRpc.unavailable && remoteRpc.response.ok
    ? '   - Remote Compute 文件 IPC : PASS'
    : '   - Remote Compute 文件 IPC : WARN（当前 daemon 未响应此工具，请核对运行版本与 IPC 权限）');
}
const remoteCounts = remoteHostCounts();
console.log(`   - 已启用远程节点       : opl-fleet ${remoteCounts.fleet}，config.json ${remoteCounts.config}，其中合并 ${remoteCounts.merged}`);

const localBinDir = path.join(USER_HOME, '.local', 'bin');
const symlinkDesktop = path.join(localBinDir, 'opl-desktop-mcp');
const symlinkRunner = path.join(localBinDir, 'opl-agent-runner-mcp');
const symlinkRemote = path.join(localBinDir, 'opl-remote-compute-mcp');

const recommendedRemoteScript = fs.existsSync(symlinkRemote)
  ? symlinkRemote
  : hasBundledRuntime && fs.existsSync(bundledRemoteScript)
    ? bundledRemoteScript
    : remoteScript;

const recommendedDesktopScript = fs.existsSync(symlinkDesktop)
  ? symlinkDesktop
  : hasBundledRuntime && fs.existsSync(bundledDesktopScript)
    ? bundledDesktopScript
    : desktopScript;
const recommendedRunnerScript = fs.existsSync(symlinkRunner)
  ? symlinkRunner
  : hasBundledRuntime && fs.existsSync(bundledRunnerScript)
    ? bundledRunnerScript
    : runnerScript;

console.log('\n5) Gemini for Mac Local MCP 推荐配置\n');
console.log('   [MCP #1] 桌面与浏览器操控');
console.log('   - Server Name : Desktop Control');
console.log('   - Description : Background macOS desktop & CDP browser control (Cua Driver or custom stdio MCP)');
console.log(`   - Command     : ${recommendedDesktopScript}`);
console.log('   - Sandbox     : Custom Access 放行 /tmp/opl-gemini-companion（经宿主机守护进程文件 IPC 桥接 Cua Driver，无需开网络权限）\n');

console.log('   [MCP #2] 本地编程助手派活');
console.log('   - Server Name : Agent Runner');
console.log('   - Description : Host-daemon runner for local coding CLIs (Codex app-server, Claude Code, Antigravity, and custom CLIs)');
console.log(`   - Command     : ${recommendedRunnerScript}`);
console.log('   - Sandbox     : Custom Access 放行 /tmp/opl-gemini-companion（走宿主机守护进程即可，目录由 OPL_DAEMON_ALLOWED_ROOTS 守卫）');
console.log('   - Approval    : 重载并新开对话后开启 Allow always\n');

console.log('   [MCP #3] 跨机算力与云主机调度 (Remote Compute)');
console.log('   - Server Name : Remote Compute');
console.log('   - Description : SSH compute, background jobs, and power operations on approved Fleet or cloud hosts');
console.log(`   - Command     : ${recommendedRemoteScript}`);
console.log('   - Sandbox     : Custom Access 放行 /tmp/opl-gemini-companion，经文件 IPC 连接宿主机守护进程\n');

if (!cuaBin && !customDesktopBin) {
  console.log('Tip: Install Cua Driver (recommended for desktop & CDP browser control) or set OPL_DESKTOP_MCP_BIN:');
  console.log('     /bin/bash -c "$(curl -fsSL https://cua.ai/driver/install.sh)"');
}
