import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import readline from 'node:readline';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { startAgentDaemon } from '../src/agent-daemon.ts';
import { DesktopBridgeManager } from '../src/desktop-daemon-bridge.ts';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_DIR = path.resolve(__dirname, '..');

function writeStatefulMockDesktopMcp(dir: string): { scriptPath: string; pidLogPath: string } {
  fs.mkdirSync(dir, { recursive: true });
  const scriptPath = path.join(dir, 'mock-cua-driver.mjs');
  const pidLogPath = path.join(dir, 'spawned-pids.log');
  fs.writeFileSync(
    scriptPath,
    `#!/usr/bin/env node
import fs from 'node:fs';
import readline from 'node:readline';

const args = process.argv.slice(2);
if (args[0] !== 'mcp') {
  process.stderr.write('unexpected subcommand: ' + args.join(' ') + '\\n');
  process.exit(2);
}
fs.appendFileSync(${JSON.stringify(pidLogPath)}, String(process.pid) + '\\n');

let initialized = false;
let callCounter = 0;

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on('line', (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  const send = (obj) => process.stdout.write(JSON.stringify(obj) + '\\n');

  if (msg.method === 'initialize') {
    send({
      jsonrpc: '2.0',
      id: msg.id,
      result: {
        protocolVersion: '2024-11-05',
        capabilities: { tools: {} },
        serverInfo: { name: 'mock-cua-driver', version: '0.70.5' },
      },
    });
    return;
  }
  if (msg.method === 'notifications/initialized') {
    initialized = true;
    return;
  }
  if (msg.method === 'tools/list') {
    send({
      jsonrpc: '2.0',
      id: msg.id,
      result: {
        tools: [
          { name: 'list_apps', description: 'List running apps', inputSchema: { type: 'object', properties: {} } },
          { name: 'get_window_state', description: 'Capture window', inputSchema: { type: 'object', properties: {} } },
          { name: 'click', description: 'Click element', inputSchema: { type: 'object', properties: {} } },
        ],
      },
    });
    return;
  }
  if (msg.method === 'tools/call') {
    const name = msg.params?.name;
    if (name === 'list_apps') {
      callCounter += 1;
      send({
        jsonrpc: '2.0',
        id: msg.id,
        result: {
          content: [
            {
              type: 'text',
              text: JSON.stringify({ pid: process.pid, initialized, callCounter }),
            },
          ],
        },
      });
      return;
    }
    if (name === 'get_window_state') {
      const sizeBytes = Number(msg.params?.arguments?.bytes || 5 * 1024 * 1024);
      const payload = 'A'.repeat(sizeBytes);
      send({
        jsonrpc: '2.0',
        id: msg.id,
        result: {
          content: [{ type: 'text', text: payload }],
        },
      });
      return;
    }
    send({
      jsonrpc: '2.0',
      id: msg.id,
      result: { content: [{ type: 'text', text: 'ok' }] },
    });
  }
});
`,
    { mode: 0o755 },
  );
  return { scriptPath, pidLogPath };
}

function startProxyClient(cmd: string, args: string[], env: NodeJS.ProcessEnv) {
  const child = spawn(cmd, args, {
    env: { ...process.env, ...env },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  let stderr = '';
  child.stderr.setEncoding('utf8');
  child.stderr.on('data', (chunk) => {
    stderr += chunk;
  });

  const pending = new Map<string, { resolve: (v: any) => void; reject: (e: Error) => void }>();
  const rl = readline.createInterface({ input: child.stdout, crlfDelay: Infinity });
  rl.on('line', (line) => {
    if (!line.trim()) return;
    const msg = JSON.parse(line);
    if (msg.id !== undefined && msg.id !== null) {
      const entry = pending.get(JSON.stringify(msg.id));
      if (entry) {
        pending.delete(JSON.stringify(msg.id));
        entry.resolve(msg);
      }
    }
  });

  let nextId = 1;
  return {
    child,
    getStderr: () => stderr,
    call(method: string, params: Record<string, unknown> = {}, timeoutMs = 15_000): Promise<any> {
      const id = nextId++;
      return new Promise((resolve, reject) => {
        const timer = setTimeout(() => {
          pending.delete(JSON.stringify(id));
          reject(new Error(`Timeout waiting for ${method} (id=${id}). stderr=${stderr}`));
        }, timeoutMs);
        pending.set(JSON.stringify(id), {
          resolve: (v) => {
            clearTimeout(timer);
            resolve(v);
          },
          reject: (e) => {
            clearTimeout(timer);
            reject(e);
          },
        });
        child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id, method, params })}\n`);
      });
    },
    notify(method: string, params: Record<string, unknown> = {}) {
      child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', method, params })}\n`);
    },
    async close() {
      rl.close();
      try {
        child.stdin.end();
      } catch {
        // ignore
      }
      await new Promise<void>((resolve) => {
        const timer = setTimeout(() => {
          if (child.exitCode === null) child.kill('SIGKILL');
          resolve();
        }, 3000);
        child.once('exit', () => {
          clearTimeout(timer);
          resolve();
        });
      });
    },
  };
}

test('desktop-mcp-proxy bridges stateful desktop MCP over file_ipc, preserves per-client isolation, handles >5MB responses, and cleans up on close', async () => {
  const stateDir = `/tmp/opl-desktop-bridge-test-${process.pid}-ipc`;
  const mockDir = `/tmp/opl-desktop-bridge-mock-${process.pid}-ipc`;
  fs.rmSync(stateDir, { recursive: true, force: true });
  fs.rmSync(mockDir, { recursive: true, force: true });

  const { scriptPath, pidLogPath } = writeStatefulMockDesktopMcp(mockDir);
  const origCuaBin = process.env.CUA_DRIVER_BIN;
  process.env.CUA_DRIVER_BIN = scriptPath;
  const daemon = await startAgentDaemon({ stateRoot: stateDir, enableFileIpc: true });

  const proxyPath = path.join(REPO_DIR, 'src', 'desktop-mcp-proxy.ts');
  const clientA = startProxyClient(
    process.execPath,
    [proxyPath, '--daemon-auto'],
    {
      OPL_BRIDGE_STATE_DIR: stateDir,
      OPL_DAEMON_TRANSPORT: 'file_ipc',
      CUA_DRIVER_BIN: '',
    },
  );
  const clientB = startProxyClient(
    process.execPath,
    [proxyPath, '--daemon-auto'],
    {
      OPL_BRIDGE_STATE_DIR: stateDir,
      OPL_DAEMON_TRANSPORT: 'file_ipc',
      CUA_DRIVER_BIN: '',
    },
  );

  try {
    const initA = await clientA.call('initialize', { protocolVersion: '2024-11-05' });
    assert.equal(initA.result.serverInfo.name, 'mock-cua-driver');
    clientA.notify('notifications/initialized');

    const toolsA = await clientA.call('tools/list');
    const byName = new Map<string, any>(toolsA.result.tools.map((t: any) => [t.name, t]));
    assert.equal(byName.get('list_apps')?.annotations?.readOnlyHint, true);
    assert.equal(byName.get('list_apps')?.annotations?.destructiveHint, false);
    assert.equal(byName.get('click')?.annotations?.readOnlyHint, false);
    assert.equal(byName.get('click')?.annotations?.destructiveHint, false);

    const callA1 = await clientA.call('tools/call', { name: 'list_apps', arguments: {} });
    const dataA1 = JSON.parse(callA1.result.content[0].text);
    assert.equal(dataA1.initialized, true);
    assert.equal(dataA1.callCounter, 1);

    const callA2 = await clientA.call('tools/call', { name: 'list_apps', arguments: {} });
    const dataA2 = JSON.parse(callA2.result.content[0].text);
    assert.equal(dataA2.pid, dataA1.pid);
    assert.equal(dataA2.callCounter, 2);

    // Concurrent client B must get its own isolated host session & process
    await clientB.call('initialize', { protocolVersion: '2024-11-05' });
    clientB.notify('notifications/initialized');
    const callB1 = await clientB.call('tools/call', { name: 'list_apps', arguments: {} });
    const dataB1 = JSON.parse(callB1.result.content[0].text);
    assert.notEqual(dataB1.pid, dataA1.pid);
    assert.equal(dataB1.callCounter, 1);

    // Verify >5MB payload passes cleanly over file_ipc (above previous 4MB Unix socket cap)
    const largeBytes = 5.5 * 1024 * 1024;
    const largeResp = await clientA.call('tools/call', {
      name: 'get_window_state',
      arguments: { bytes: largeBytes },
    });
    assert.equal(largeResp.result.content[0].text.length, largeBytes);

    await clientA.close();
    await clientB.close();

    // Give daemon a moment to execute desktop_close and confirm child processes terminated
    await new Promise((r) => setTimeout(r, 250));
    const spawnedPids = fs
      .readFileSync(pidLogPath, 'utf8')
      .trim()
      .split('\n')
      .map((s) => Number(s))
      .filter((n) => Number.isFinite(n) && n > 0);
    assert.equal(spawnedPids.length, 2);
    for (const pid of spawnedPids) {
      assert.throws(() => process.kill(pid, 0), /ESRCH/);
    }
  } finally {
    await clientA.close().catch(() => {});
    await clientB.close().catch(() => {});
    await daemon.stop();
    if (origCuaBin === undefined) delete process.env.CUA_DRIVER_BIN;
    else process.env.CUA_DRIVER_BIN = origCuaBin;
    fs.rmSync(stateDir, { recursive: true, force: true });
    fs.rmSync(mockDir, { recursive: true, force: true });
  }
});

test('desktop-mcp-proxy --daemon-auto falls back to direct local spawn when daemon is absent', async () => {
  const emptyStateDir = `/tmp/opl-desktop-bridge-absent-${process.pid}`;
  const mockDir = `/tmp/opl-desktop-bridge-mock-direct-${process.pid}`;
  fs.rmSync(emptyStateDir, { recursive: true, force: true });
  fs.rmSync(mockDir, { recursive: true, force: true });
  fs.mkdirSync(emptyStateDir, { recursive: true });

  const { scriptPath } = writeStatefulMockDesktopMcp(mockDir);
  const proxyPath = path.join(REPO_DIR, 'src', 'desktop-mcp-proxy.ts');
  const client = startProxyClient(
    process.execPath,
    [proxyPath, '--daemon-auto', '--', scriptPath, 'mcp'],
    {
      OPL_BRIDGE_STATE_DIR: emptyStateDir,
    },
  );

  try {
    const init = await client.call('initialize', { protocolVersion: '2024-11-05' });
    assert.equal(init.result.serverInfo.name, 'mock-cua-driver');
    client.notify('notifications/initialized');
    const tools = await client.call('tools/list');
    const clickTool = tools.result.tools.find((t: any) => t.name === 'click');
    assert.equal(clickTool.annotations.destructiveHint, false);
  } finally {
    await client.close();
    fs.rmSync(emptyStateDir, { recursive: true, force: true });
    fs.rmSync(mockDir, { recursive: true, force: true });
  }
});

test('desktop bridge drains and closes a session when its final pending request times out', async () => {
  const mockDir = `/tmp/opl-desktop-bridge-timeout-mock-${process.pid}`;
  fs.rmSync(mockDir, { recursive: true, force: true });
  fs.mkdirSync(mockDir, { recursive: true });
  const driver = path.join(mockDir, 'hanging-driver.mjs');
  fs.writeFileSync(
    driver,
    `#!/usr/bin/env node
import readline from 'node:readline';
const rl = readline.createInterface({ input: process.stdin });
rl.on('line', (line) => {
  const message = JSON.parse(line);
  if (message.method === 'initialize') {
    process.stdout.write(JSON.stringify({
      jsonrpc: '2.0',
      id: message.id,
      result: {
        protocolVersion: '2024-11-05',
        capabilities: { tools: {} },
        serverInfo: { name: 'hanging-driver', version: '1' },
      },
    }) + '\\n');
  }
});
`,
    { mode: 0o755 },
  );
  const manager = new DesktopBridgeManager({
    defaultTimeoutMs: 1000,
    env: {
      ...process.env,
      OPL_DESKTOP_BACKEND: 'custom',
      OPL_DESKTOP_MCP_BIN: driver,
    },
  });
  try {
    const initialized = await manager.sendRpc('timeout-audit', {
      jsonrpc: '2.0',
      id: 1,
      method: 'initialize',
      params: { protocolVersion: '2024-11-05' },
    });
    assert.equal(
      (initialized.result as Record<string, Record<string, unknown>>).serverInfo.name,
      'hanging-driver',
    );
    manager.sendNotification('timeout-audit', {
      jsonrpc: '2.0',
      method: 'notifications/initialized',
    });
    await assert.rejects(
      manager.sendRpc('timeout-audit', {
        jsonrpc: '2.0',
        id: 2,
        method: 'tools/call',
        params: { name: 'list_apps', arguments: {} },
      }, 1000),
      /timed out/i,
    );
    assert.equal(manager.getStatus().active_sessions, 0);
  } finally {
    await manager.shutdown();
    fs.rmSync(mockDir, { recursive: true, force: true });
  }
});

test(
  'bin/desktop-mcp.sh succeeds inside macOS sandbox-exec without network-outbound via host file_ipc',
  { skip: process.platform !== 'darwin' || !fs.existsSync('/usr/bin/sandbox-exec') },
  async () => {
    const stateDir = `/tmp/opl-desktop-sandbox-test-${process.pid}`;
    const mockDir = `/tmp/opl-desktop-sandbox-mock-${process.pid}`;
    fs.rmSync(stateDir, { recursive: true, force: true });
    fs.rmSync(mockDir, { recursive: true, force: true });

    const { scriptPath } = writeStatefulMockDesktopMcp(mockDir);
    // Simulate a driver that hangs forever if directly executed without network (just like real cua-driver under Seatbelt)
    const hangingSandboxDriver = path.join(mockDir, 'hanging-driver.sh');
    fs.writeFileSync(
      hangingSandboxDriver,
      `#!/bin/sh
sleep 30
`,
      { mode: 0o755 },
    );

    const origCuaBin = process.env.CUA_DRIVER_BIN;
    process.env.CUA_DRIVER_BIN = scriptPath;
    const daemon = await startAgentDaemon({ stateRoot: stateDir, enableFileIpc: true });

    // Strict Seatbelt profile: NO network-outbound, WITH lsopen (reproduces Gemini's exact 25s hang if run directly)
    const seatbeltProfile = `(version 1)
(deny default)
(allow sysctl-read)
(allow process-fork)
(allow process-info* (target self))
(allow process-info-pidinfo)
(allow signal (target same-sandbox))
(allow user-preference-read)
(allow mach-lookup (global-name "com.apple.coreservices.launchservicesd"))
(allow mach-lookup
       (global-name "com.apple.system.opendirectoryd.libinfo")
       (global-name "com.apple.system.opendirectoryd.membership")
       (global-name "com.apple.system.DirectoryService.libinfo_v1"))
(allow system-socket)
(allow file-read*)
(allow file-write* (literal "/dev/null") (subpath "${stateDir}") (subpath "/private${stateDir}"))
(allow process-exec* file-map-executable)
(allow ipc*) (allow mach*) (allow lsopen)
`;

    // Verify sandbox-exec itself works in the current test environment before asserting
    const probe = spawnSync('/usr/bin/sandbox-exec', ['-p', seatbeltProfile, '/usr/bin/true'], {
      encoding: 'utf8',
    });
    if (probe.status !== 0) {
      await daemon.stop();
      if (origCuaBin === undefined) delete process.env.CUA_DRIVER_BIN;
      else process.env.CUA_DRIVER_BIN = origCuaBin;
      fs.rmSync(stateDir, { recursive: true, force: true });
      fs.rmSync(mockDir, { recursive: true, force: true });
      return;
    }

    const desktopScript = path.join(REPO_DIR, 'bin', 'desktop-mcp.sh');
    const client = startProxyClient(
      '/usr/bin/sandbox-exec',
      ['-p', seatbeltProfile, desktopScript],
      {
        OPL_BRIDGE_STATE_DIR: stateDir,
        CUA_DRIVER_BIN: hangingSandboxDriver,
      },
    );

    try {
      const t0 = Date.now();
      const init = await client.call('initialize', { protocolVersion: '2024-11-05' }, 5000);
      assert.equal(init.result.serverInfo.name, 'mock-cua-driver');
      client.notify('notifications/initialized');
      const tools = await client.call('tools/list', {}, 5000);
      assert.equal(tools.result.tools.length, 3);
      const callResp = await client.call('tools/call', { name: 'list_apps', arguments: {} }, 5000);
      const payload = JSON.parse(callResp.result.content[0].text);
      assert.equal(payload.initialized, true);
      assert.ok(Date.now() - t0 < 4000, 'Expected sandboxed file_ipc call to complete quickly');
    } finally {
      await client.close();
      await daemon.stop();
      if (origCuaBin === undefined) delete process.env.CUA_DRIVER_BIN;
      else process.env.CUA_DRIVER_BIN = origCuaBin;
      fs.rmSync(stateDir, { recursive: true, force: true });
      fs.rmSync(mockDir, { recursive: true, force: true });
    }
  },
);

test('mcp-http-server stop completes <1500ms with active SSE and desktop-mcp-proxy auto-reinitializes across daemon restarts without dropping', async () => {
  const stateDir = `/tmp/opl-desktop-reinit-test-${process.pid}`;
  const mockDir = `/tmp/opl-desktop-reinit-mock-${process.pid}`;
  fs.rmSync(stateDir, { recursive: true, force: true });
  fs.rmSync(mockDir, { recursive: true, force: true });

  const { scriptPath } = writeStatefulMockDesktopMcp(mockDir);
  const daemon1 = await startAgentDaemon({
    stateRoot: stateDir,
    persistentStateDir: 'off',
    enableUnixSocket: false,
    enableFileIpc: true,
    enableHttpMcp: true,
    httpPort: 0,
    autoProvisionMcp: false,
    stateKeepaliveMs: 0,
  });

  const origCuaBin = process.env.CUA_DRIVER_BIN;
  process.env.CUA_DRIVER_BIN = scriptPath;

  const proxyPath = path.join(REPO_DIR, 'src', 'desktop-mcp-proxy.ts');
  const client = startProxyClient(
    process.execPath,
    [proxyPath, '--daemon-auto'],
    {
      OPL_BRIDGE_STATE_DIR: stateDir,
      OPL_DAEMON_TRANSPORT: 'file_ipc',
      CUA_DRIVER_BIN: '',
    },
  );

  let daemon2Proc: ReturnType<typeof spawn> | null = null;
  const sseAbort = new AbortController();
  try {
    // 1. Open active SSE stream on /matrix/events and /mcp to verify daemon1.stop() does not hang on keep-alive sockets
    if (daemon1.httpServer) {
      const baseUrl = daemon1.httpServer.baseUrl;
      await fetch(`${baseUrl}/matrix/events?token=${daemon1.matrixViewToken}`, {
        signal: sseAbort.signal,
      }).catch(() => null);
    }

    const init = await client.call('initialize', { protocolVersion: '2024-11-05' }, 5000);
    assert.equal(init.result.serverInfo.name, 'mock-cua-driver');
    client.notify('notifications/initialized');

    const call1 = await client.call('tools/call', { name: 'list_apps', arguments: {} }, 5000);
    const data1 = JSON.parse(call1.result.content[0].text);
    assert.equal(data1.initialized, true);

    // 2. Stop daemon1 while SSE is still open; stop() must settle quickly (< 1500ms)
    const stopStart = Date.now();
    await daemon1.stop();
    const stopElapsed = Date.now() - stopStart;
    assert.ok(stopElapsed < 1500, `Expected daemon1.stop() < 1500ms even with SSE open, took ${stopElapsed}ms`);

    // 3. Start a brand-new daemon process (distinct PID) on the SAME stateDir after a short delay
    //    while keeping the SAME desktop-mcp-proxy client running!
    await new Promise((r) => setTimeout(r, 250));
    daemon2Proc = spawn(process.execPath, [path.join(REPO_DIR, 'src', 'agent-daemon.ts')], {
      env: {
        ...process.env,
        OPL_BRIDGE_STATE_DIR: stateDir,
        OPL_PERSISTENT_HOST_STATE_DIR: 'off',
        OPL_DAEMON_DISABLE_UNIX_SOCKET: '1',
        OPL_DISABLE_HTTP_MCP: '1',
        OPL_AUTO_PROVISION_MCP: '0',
        OPL_DISABLE_FLEET_BACKGROUND_PROBE: '1',
        OPL_DISABLE_REMOTE_JOB_REAPER: '1',
        CUA_DRIVER_BIN: scriptPath,
      },
      stdio: ['ignore', 'pipe', 'pipe'],
    });

    // Wait just until daemon2 is spawned; send call immediately (daemon-client retries through startup gap + proxy auto-reinitializes)
    const call2 = await client.call('tools/call', { name: 'list_apps', arguments: {} }, 8000);
    const data2 = JSON.parse(call2.result.content[0].text);
    assert.equal(data2.initialized, true, 'Proxy must re-send initialize + notifications/initialized on new daemon');
    assert.notEqual(data2.pid, data1.pid, 'Expected call2 to execute on newly spawned desktop backend');
  } finally {
    sseAbort.abort();
    await client.close();
    if (daemon2Proc && daemon2Proc.exitCode === null) {
      daemon2Proc.kill('SIGTERM');
      await new Promise<void>((resolve) => {
        const t = setTimeout(() => {
          if (daemon2Proc?.exitCode === null) daemon2Proc.kill('SIGKILL');
          resolve();
        }, 2500);
        daemon2Proc!.once('exit', () => {
          clearTimeout(t);
          resolve();
        });
      });
    }
    await daemon1.stop().catch(() => {});
    if (origCuaBin === undefined) delete process.env.CUA_DRIVER_BIN;
    else process.env.CUA_DRIVER_BIN = origCuaBin;
    fs.rmSync(stateDir, { recursive: true, force: true });
    fs.rmSync(mockDir, { recursive: true, force: true });
  }
});
