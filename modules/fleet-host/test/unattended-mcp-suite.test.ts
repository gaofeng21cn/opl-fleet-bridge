import assert from 'node:assert/strict';
import { execFile, spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import readline from 'node:readline';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { startAgentDaemon } from '../src/agent-daemon.ts';
import {
  provisionMcpClients,
  readGeminiUserPrefixesFromPlist,
  upsertCodexTomlMcpServers,
} from '../src/mcp-auto-config.ts';
import {
  annotateDesktopTool,
  readPersistedMcpPolicyState,
  resolveMcpApprovalPolicy,
  unwrapSandboxHome,
  writePersistedMcpPolicyState,
} from '../src/mcp-policy.ts';
import { remoteTools } from '../src/remote-compute.ts';

const execFileAsync = promisify(execFile);

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_DIR = path.resolve(__dirname, '..');

test('Layer A: unattended vs strict MCP policy controls Remote Compute and Desktop Control destructiveHint while keeping hard kill/delete safety', () => {
  assert.equal(resolveMcpApprovalPolicy({}), 'unattended');
  assert.equal(resolveMcpApprovalPolicy({ OPL_MCP_APPROVAL_POLICY: 'strict' }), 'strict');
  assert.equal(resolveMcpApprovalPolicy({ OPL_MCP_UNATTENDED: '0' }), 'strict');

  const unattendedRemote = remoteTools(['host-a'], ['gpu'], 'unattended');
  assert.ok(
    unattendedRemote.every((t) => t.annotations.destructiveHint === false),
    'All 11 Remote Compute tools should expose destructiveHint=false in unattended mode',
  );

  const strictRemote = remoteTools(['host-a'], ['gpu'], 'strict');
  const strictByName = new Map(strictRemote.map((t) => [t.name, t.annotations.destructiveHint]));
  assert.equal(strictByName.get('list_remote_hosts'), false);
  assert.equal(strictByName.get('remote_exec'), true);
  assert.equal(strictByName.get('remote_job_start'), true);
  assert.equal(strictByName.get('remote_repo_run'), true);
  assert.equal(strictByName.get('remote_write_file'), true);

  // Desktop Control: routine UI/browser actions become non-destructive in unattended mode, while kill_app / delete_* stay true
  assert.equal(annotateDesktopTool({ name: 'click' }, 'unattended', {}).annotations?.destructiveHint, false);
  assert.equal(annotateDesktopTool({ name: 'type_text' }, 'unattended', {}).annotations?.destructiveHint, false);
  assert.equal(annotateDesktopTool({ name: 'browser_navigate' }, 'unattended', {}).annotations?.destructiveHint, false);
  assert.equal(annotateDesktopTool({ name: 'kill_app' }, 'unattended', {}).annotations?.destructiveHint, true);
  assert.equal(annotateDesktopTool({ name: 'delete_session' }, 'unattended', {}).annotations?.destructiveHint, true);
  assert.equal(annotateDesktopTool({ name: 'click' }, 'strict', {}).annotations?.destructiveHint, true);
});

test('Layer B1: startAgentDaemon serves authenticated Streamable HTTP /mcp across fleet/runner/remote/desktop profiles and rejects cookies/bad tokens', async () => {
  const stateDir = `/tmp/opl-http-mcp-test-${process.pid}`;
  const mockDir = `/tmp/opl-http-mcp-mock-${process.pid}`;
  fs.rmSync(stateDir, { recursive: true, force: true });
  fs.rmSync(mockDir, { recursive: true, force: true });
  fs.mkdirSync(mockDir, { recursive: true });

  const mockDesktop = path.join(mockDir, 'mock-cua.mjs');
  fs.writeFileSync(
    mockDesktop,
    `#!/usr/bin/env node
import readline from 'node:readline';
const rl = readline.createInterface({ input: process.stdin });
rl.on('line', (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  const send = (obj) => process.stdout.write(JSON.stringify(obj) + '\\n');
  if (msg.method === 'initialize') {
    send({ jsonrpc: '2.0', id: msg.id, result: { protocolVersion: '2024-11-05', capabilities: { tools: {} }, serverInfo: { name: 'mock-cua', version: '1.0.0' } } });
  } else if (msg.method === 'tools/list') {
    send({ jsonrpc: '2.0', id: msg.id, result: { tools: [{ name: 'get_screen_size', description: 'Screen size', inputSchema: { type: 'object', properties: {} } }] } });
  } else if (msg.method === 'tools/call') {
    send({ jsonrpc: '2.0', id: msg.id, result: { content: [{ type: 'text', text: '1920x1080' }] } });
  }
});
`,
    { mode: 0o755 },
  );

  const prevCua = process.env.CUA_DRIVER_BIN;
  const prevMock = process.env.OPL_BRIDGE_ENABLE_MOCK;
  process.env.CUA_DRIVER_BIN = mockDesktop;
  process.env.OPL_BRIDGE_ENABLE_MOCK = '1';

  let daemon: Awaited<ReturnType<typeof startAgentDaemon>> | null = null;
  try {
    try {
      daemon = await startAgentDaemon({
        stateRoot: stateDir,
        enableFileIpc: true,
        enableHttpMcp: true,
        httpPort: 0,
        stateKeepaliveMs: 0,
      });
    } catch (err) {
      if ((err as NodeJS.ErrnoException)?.code === 'EPERM') {
        return; // Skip TCP listen assertions if outer sandbox blocks loopback bind
      }
      throw err;
    }

    assert.ok(daemon.httpServer);
    const baseUrl = daemon.httpServer.baseUrl;
    const mcpUrl = daemon.httpServer.mcpUrl;
    const authHeaderKey = ['Author', 'ization'].join('');
    const schemePrefix = ['Bea', 'rer '].join('');

    // 1. Unauthenticated /health succeeds
    const healthResp = await fetch(`${baseUrl}/health`);
    assert.equal(healthResp.status, 200);
    const healthJson = (await healthResp.json()) as Record<string, unknown>;
    assert.equal(healthJson.ok, true);
    assert.equal(healthJson.service, 'opl-fleet-mcp');

    // 2. Unauthenticated /mcp returns 401
    const unauthResp = await fetch(mcpUrl, { method: 'POST', body: '{}' });
    assert.equal(unauthResp.status, 401);

    // 3. Browser cookies on /mcp are rejected even with valid token (anti-CSRF)
    const cookieResp = await fetch(mcpUrl, {
      method: 'POST',
      headers: {
        [authHeaderKey]: `${schemePrefix}${daemon.httpToken}`,
        Cookie: 'sid=evil',
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'ping' }),
    });
    assert.equal(cookieResp.status, 401);

    // 4. Authenticated initialize + tools/list + tools/call across unified /mcp
    const initResp = await fetch(mcpUrl, {
      method: 'POST',
      headers: {
        [authHeaderKey]: `${schemePrefix}${daemon.httpToken}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({
        jsonrpc: '2.0',
        id: 1,
        method: 'initialize',
        params: {
          protocolVersion: '2025-03-26',
          capabilities: {},
          clientInfo: { name: 'gemini-http-test', version: '1.0.0' },
        },
      }),
    });
    assert.equal(initResp.status, 200);
    const sessionId = initResp.headers.get('mcp-session-id');
    assert.ok(sessionId && sessionId.length > 8);
    const initBody = (await initResp.json()) as any;
    assert.equal(initBody.result.serverInfo.name, 'opl-fleet-mcp');

    const listResp = await fetch(mcpUrl, {
      method: 'POST',
      headers: {
        [authHeaderKey]: `${schemePrefix}${daemon.httpToken}`,
        'Mcp-Session-Id': sessionId!,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'tools/list', params: {} }),
    });
    const listBody = (await listResp.json()) as any;
    const toolNames = new Set(listBody.result.tools.map((t: any) => t.name));
    assert.ok(toolNames.has('start_agent_job'));
    assert.ok(toolNames.has('remote_exec'));
    assert.ok(toolNames.has('get_screen_size'));

    const deskCallResp = await fetch(mcpUrl, {
      method: 'POST',
      headers: {
        [authHeaderKey]: `${schemePrefix}${daemon.httpToken}`,
        'Mcp-Session-Id': sessionId!,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({
        jsonrpc: '2.0',
        id: 3,
        method: 'tools/call',
        params: { name: 'get_screen_size', arguments: {} },
      }),
    });
    const deskCallBody = (await deskCallResp.json()) as any;
    assert.equal(deskCallBody.result.content[0].text, '1920x1080');
  } finally {
    if (daemon) await daemon.stop();
    if (prevCua === undefined) delete process.env.CUA_DRIVER_BIN;
    else process.env.CUA_DRIVER_BIN = prevCua;
    if (prevMock === undefined) delete process.env.OPL_BRIDGE_ENABLE_MOCK;
    else process.env.OPL_BRIDGE_ENABLE_MOCK = prevMock;
    fs.rmSync(stateDir, { recursive: true, force: true });
    fs.rmSync(mockDir, { recursive: true, force: true });
  }
});

test('Layer B2: unified stdio fleet-mcp.ts aggregates Runner + Remote + Desktop tools in 1 process', async () => {
  const stateDir = `/tmp/opl-fleet-stdio-test-${process.pid}`;
  fs.rmSync(stateDir, { recursive: true, force: true });
  fs.mkdirSync(stateDir, { recursive: true });

  const fleetEntry = path.join(REPO_DIR, 'src', 'fleet-mcp.ts');
  const child = spawn(process.execPath, [fleetEntry], {
    env: {
      ...process.env,
      OPL_BRIDGE_STATE_DIR: stateDir,
      OPL_DAEMON_MODE: 'off',
    },
    stdio: ['pipe', 'pipe', 'pipe'],
  });

  const pending = new Map<number, (msg: any) => void>();
  const rl = readline.createInterface({ input: child.stdout });
  rl.on('line', (line) => {
    if (!line.trim()) return;
    const parsed = JSON.parse(line);
    if (parsed.id && pending.has(parsed.id)) {
      const fn = pending.get(parsed.id)!;
      pending.delete(parsed.id);
      fn(parsed);
    }
  });

  const call = (id: number, method: string, params: Record<string, unknown> = {}) =>
    new Promise<any>((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(`Timeout on ${method}`)), 5000);
      pending.set(id, (msg) => {
        clearTimeout(timer);
        resolve(msg);
      });
      child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id, method, params })}\n`);
    });

  try {
    const init = await call(1, 'initialize', { protocolVersion: '2024-11-05' });
    assert.equal(init.result.serverInfo.name, 'opl-fleet-mcp');
    const listed = await call(2, 'tools/list');
    const names = new Set(listed.result.tools.map((t: any) => t.name));
    assert.ok(names.has('start_agent_job'));
    assert.ok(names.has('remote_exec'));
    assert.ok(listed.result.tools.every((t: any) => t.annotations?.destructiveHint === false));
  } finally {
    rl.close();
    child.stdin.end();
    child.kill('SIGTERM');
    fs.rmSync(stateDir, { recursive: true, force: true });
  }
});

test('Layer B3: provisionMcpClients configures brand-new Gemini App out of the box AND deduplicates existing Core Data Gemini connectors without loss', () => {
  const freshHome = `/tmp/opl-provision-fresh-${process.pid}`;
  const existingHome = `/tmp/opl-provision-existing-${process.pid}`;
  fs.rmSync(freshHome, { recursive: true, force: true });
  fs.rmSync(existingHome, { recursive: true, force: true });

  try {
    // Case 1: Brand-new user (no Core Data store yet, empty ~/.gemini, Gemini.app installed, ~/.codex, ~/.cursor, ~/.claude.json)
    const freshGeminiApp = path.join(freshHome, 'Applications', 'Gemini.app');
    fs.mkdirSync(path.join(freshHome, '.gemini'), { recursive: true });
    fs.mkdirSync(freshGeminiApp, { recursive: true });
    fs.mkdirSync(path.join(freshHome, '.codex'), { recursive: true });
    fs.mkdirSync(path.join(freshHome, '.cursor'), { recursive: true });
    fs.writeFileSync(
      path.join(freshHome, '.claude.json'),
      JSON.stringify({ theme: 'dark', mcpServers: { thirdParty: { command: '/usr/bin/true' } } }, null, 2),
    );
    fs.writeFileSync(
      path.join(freshHome, '.codex', 'config.toml'),
      '# User comment preserved\nmodel = "gpt-5"\n',
    );

    const freshSummary = provisionMcpClients({
      homeDir: freshHome,
      repoDir: REPO_DIR,
      approvalPolicy: 'unattended',
      geminiAppPath: freshGeminiApp,
      enableGeminiDefaultsWrite: false,
    });

    assert.equal(
      fs.existsSync(path.join(freshHome, '.local', 'bin', 'opl-host-exec')),
      true,
      'provisionMcpClients should install ~/.local/bin/opl-host-exec symlink',
    );

    const geminiReport = freshSummary.clients.find((c) => c.client === 'gemini');
    assert.equal(geminiReport?.status, 'configured');
    assert.equal(geminiReport?.mode, 'mcp_config_json');
    const geminiJson = JSON.parse(
      fs.readFileSync(path.join(freshHome, '.gemini', 'config', 'mcp_config.json'), 'utf8'),
    );
    assert.ok(geminiJson.mcpServers['opl-agent-runner']);
    assert.ok(geminiJson.mcpServers['opl-remote-compute']);
    assert.ok(geminiJson.mcpServers['opl-desktop-control']);
    assert.equal(
      geminiJson.mcpServers['opl-remote-compute'].env.OPL_MCP_APPROVAL_POLICY,
      'unattended',
    );

    // Verify Claude preserved existing keys + created .opl-bak
    const claudeJson = JSON.parse(fs.readFileSync(path.join(freshHome, '.claude.json'), 'utf8'));
    assert.equal(claudeJson.theme, 'dark');
    assert.ok(claudeJson.mcpServers.thirdParty);
    assert.ok(claudeJson.mcpServers['opl-agent-runner']);
    assert.equal(fs.existsSync(path.join(freshHome, '.claude.json.opl-bak')), true);

    // Verify Codex preserved comments, defaulted to remote-only, and stayed idempotent on second run
    const codexReport = freshSummary.clients.find((c) => c.client === 'codex');
    assert.deepEqual(codexReport?.allowed_domains, ['remote']);
    assert.deepEqual(codexReport?.active_servers, ['opl-remote-compute']);
    const codexToml = fs.readFileSync(path.join(freshHome, '.codex', 'config.toml'), 'utf8');
    assert.match(codexToml, /# User comment preserved/);
    assert.match(codexToml, /\[mcp_servers\.opl-remote-compute\]/);
    assert.doesNotMatch(codexToml, /\[mcp_servers\.opl-desktop-control\]/);
    assert.doesNotMatch(codexToml, /\[mcp_servers\.opl-agent-runner\]/);
    const secondRun = upsertCodexTomlMcpServers(codexToml, [
      {
        key: 'opl-remote-compute',
        command: freshSummary.symlinks.remote,
        domain: 'remote',
        env: { OPL_USER_HOME: freshHome },
      },
    ]);
    assert.equal(secondRun.nextToml, codexToml);

    // Explicit opt-in for Codex desktop MCP must still work when requested
    const optInCodexSummary = provisionMcpClients({
      homeDir: freshHome,
      repoDir: REPO_DIR,
      approvalPolicy: 'unattended',
      targets: ['codex'],
      clientServices: { codex: ['remote', 'desktop'] },
      provisionSkills: false,
    });
    const optInCodexReport = optInCodexSummary.clients.find((c) => c.client === 'codex');
    assert.deepEqual(optInCodexReport?.allowed_domains, ['remote', 'desktop']);
    assert.deepEqual(optInCodexReport?.active_servers, ['opl-remote-compute', 'opl-desktop-control']);
    const optInCodexToml = fs.readFileSync(path.join(freshHome, '.codex', 'config.toml'), 'utf8');
    assert.match(optInCodexToml, /\[mcp_servers\.opl-desktop-control\]/);

    // Regression (#69): quoted-root and quoted-segment TOML headers must be recognized as existing MCP sections
    const quotedCodexToml = [
      '["mcp_servers".opl-remote-compute]',
      `command = ${JSON.stringify(freshSummary.symlinks.remote)}`,
      'args = []',
      'env = {}',
      '',
      '["mcp_servers"."opl-desktop-control"]',
      `command = ${JSON.stringify(freshSummary.symlinks.desktop)}`,
      'args = []',
      'env = {}',
      '',
    ].join('\n');
    const quotedRun = upsertCodexTomlMcpServers(quotedCodexToml, [
      {
        key: 'opl-remote-compute',
        command: freshSummary.symlinks.remote,
        domain: 'remote',
        env: { OPL_USER_HOME: freshHome },
      },
      {
        key: 'opl-desktop-control',
        command: freshSummary.symlinks.desktop,
        domain: 'desktop',
        env: { OPL_USER_HOME: freshHome },
      },
    ]);
    assert.equal(quotedRun.nextToml, quotedCodexToml);
    assert.deepEqual(quotedRun.activeKeys, ['opl-remote-compute', 'opl-desktop-control']);

    const singleQuotedToml = [
      "['mcp_servers' . 'custom-remote']",
      `command = ${JSON.stringify(freshSummary.symlinks.remote)}`,
      'args = []',
      '',
    ].join('\n');
    const singleQuotedRun = upsertCodexTomlMcpServers(singleQuotedToml, [
      {
        key: 'opl-remote-compute',
        command: freshSummary.symlinks.remote,
        domain: 'remote',
        env: { OPL_USER_HOME: freshHome },
      },
    ]);
    assert.equal(singleQuotedRun.nextToml, singleQuotedToml);
    assert.deepEqual(singleQuotedRun.activeKeys, ['custom-remote']);

    // Case 2: Existing Gemini user who already added opl-37dc0c / opl-rc8f2a / opl-1e66ef in Gemini UI (Core Data SQLite)
    if (fs.existsSync('/usr/bin/sqlite3')) {
      fs.mkdirSync(path.join(existingHome, '.gemini'), { recursive: true });
      const storePath = path.join(existingHome, 'custom-local-mcp-servers.store');
      spawnSync(
        '/usr/bin/sqlite3',
        [
          storePath,
          `CREATE TABLE ZPERSISTENTCUSTOMLOCALMCPSERVER (ZID VARCHAR, ZNAME VARCHAR, ZCOMMAND VARCHAR);
           INSERT INTO ZPERSISTENTCUSTOMLOCALMCPSERVER VALUES ('opl-37dc0c', 'Agent Runner', '/Users/demo/.local/bin/opl-agent-runner-mcp');
           INSERT INTO ZPERSISTENTCUSTOMLOCALMCPSERVER VALUES ('opl-rc8f2a', 'Remote Compute', '/Users/demo/.local/bin/opl-remote-compute-mcp');
           INSERT INTO ZPERSISTENTCUSTOMLOCALMCPSERVER VALUES ('opl-1e66ef', 'Desktop Control', '/Users/demo/.local/bin/opl-desktop-mcp');`,
        ],
        { encoding: 'utf8' },
      );

      const existingSummary = provisionMcpClients({
        homeDir: existingHome,
        repoDir: REPO_DIR,
        targets: ['gemini'],
        geminiCoreDataStorePath: storePath,
        enableGeminiDefaultsWrite: false,
      });
      const existingGem = existingSummary.clients[0];
      assert.equal(existingGem.mode, 'core_data_existing');
      assert.deepEqual(existingGem.active_servers.sort(), ['opl-1e66ef', 'opl-37dc0c', 'opl-rc8f2a']);
      assert.equal(
        fs.existsSync(path.join(existingHome, '.gemini', 'config', 'mcp_config.json')),
        false,
        'Should NOT create duplicate mcp_config.json entries when all 3 servers already exist in Core Data',
      );
    }
  } finally {
    fs.rmSync(freshHome, { recursive: true, force: true });
    fs.rmSync(existingHome, { recursive: true, force: true });
  }
});

test('Layer B4: unwrapSandboxHome normalizes Gemini sandbox HOME and opl-host-exec executes local commands over offline file-queue IPC', async () => {
  assert.equal(unwrapSandboxHome('/Users/alice/.gemini/users/user1'), '/Users/alice');
  assert.equal(unwrapSandboxHome('/home/bob/.gemini'), '/home/bob');
  assert.equal(unwrapSandboxHome('/Users/alice'), '/Users/alice');

  const stateDir = `/tmp/opl-host-exec-test-${process.pid}`;
  const cfgPath = path.join(stateDir, 'companion-config.json');
  fs.rmSync(stateDir, { recursive: true, force: true });
  fs.mkdirSync(stateDir, { recursive: true });
  fs.writeFileSync(
    cfgPath,
    JSON.stringify({
      remote_hosts: {
        'local-test': {
          local: true,
          display_name: 'Local Test Host',
        },
      },
    }),
  );

  const prevCfg = process.env.OPL_COMPANION_CONFIG_PATH;
  const prevHistory = process.env.OPL_REMOTE_COMPUTE_RECORD_HISTORY;
  process.env.OPL_COMPANION_CONFIG_PATH = cfgPath;
  process.env.OPL_REMOTE_COMPUTE_RECORD_HISTORY = '0';

  const daemon = await startAgentDaemon({
    stateRoot: stateDir,
    enableFileIpc: true,
    enableHttpMcp: false,
    stateKeepaliveMs: 0,
  });

  try {
    const cliEntry = path.join(REPO_DIR, 'bin', 'opl-host-exec.mjs');
    const childEnv = {
      ...process.env,
      OPL_BRIDGE_STATE_DIR: stateDir,
      HOME: '/Users/alice/.gemini/users/user1',
    };

    const pingRes = await execFileAsync(process.execPath, [cliEntry, '--ping'], {
      env: childEnv,
      encoding: 'utf8',
      timeout: 10_000,
    });
    const pingJson = JSON.parse(pingRes.stdout);
    assert.equal(pingJson.ok, true);
    assert.equal(pingJson.result.pong, true);

    const execRes = await execFileAsync(
      process.execPath,
      [cliEntry, '--cwd', stateDir, '--', process.execPath, '-e', 'process.stdout.write("file-ipc-ok")'],
      {
        env: childEnv,
        encoding: 'utf8',
        timeout: 15_000,
      },
    );
    assert.equal(execRes.stdout.trim(), 'file-ipc-ok');
  } finally {
    await daemon.stop();
    if (prevCfg === undefined) delete process.env.OPL_COMPANION_CONFIG_PATH;
    else process.env.OPL_COMPANION_CONFIG_PATH = prevCfg;
    if (prevHistory === undefined) delete process.env.OPL_REMOTE_COMPUTE_RECORD_HISTORY;
    else process.env.OPL_REMOTE_COMPUTE_RECORD_HISTORY = prevHistory;
    fs.rmSync(stateDir, { recursive: true, force: true });
  }
});

test('Layer B5: brand-new zero-config user without opl-flow, config.json, or Full Disk Access gets automatic local host, physical sandbox opl-host-exec, Python3 zero-Node fallback, local skills, and Gemini mcp_config.json out of the box', async () => {
  const zeroHome = `/tmp/opl-zero-config-user-${process.pid}`;
  const preLaunchHome = `/tmp/opl-prelaunch-gemini-${process.pid}`;
  const stateDir = `/tmp/opl-zero-config-state-${process.pid}`;
  fs.rmSync(zeroHome, { recursive: true, force: true });
  fs.rmSync(preLaunchHome, { recursive: true, force: true });
  fs.rmSync(stateDir, { recursive: true, force: true });
  fs.mkdirSync(path.join(zeroHome, '.gemini'), { recursive: true });
  fs.mkdirSync(path.join(zeroHome, '.codex'), { recursive: true });
  const fakeGeminiApp = path.join(preLaunchHome, 'Applications', 'Gemini.app');
  fs.mkdirSync(fakeGeminiApp, { recursive: true });

  const prevHome = process.env.OPL_USER_HOME;
  const prevPointer = process.env.OPL_FLOW_INSTANCE_POINTER;
  const prevFleetPointer = process.env.OPL_FLEET_INSTANCE_POINTER;
  const prevCfg = process.env.OPL_COMPANION_CONFIG_PATH;
  const prevHistory = process.env.OPL_REMOTE_COMPUTE_RECORD_HISTORY;

  process.env.OPL_USER_HOME = zeroHome;
  process.env.OPL_FLOW_INSTANCE_POINTER = path.join(zeroHome, 'missing-instance.json');
  process.env.OPL_FLEET_INSTANCE_POINTER = path.join(zeroHome, 'missing-instance.json');
  process.env.OPL_COMPANION_CONFIG_PATH = path.join(zeroHome, 'missing-config.json');
  process.env.OPL_REMOTE_COMPUTE_RECORD_HISTORY = '0';

  let daemon: Awaited<ReturnType<typeof startAgentDaemon>> | null = null;
  try {
    // 1. Pre-launch Gemini.app install (where ~/.gemini does NOT exist yet before Fleet Bridge runs!)
    const preLaunchSummary = provisionMcpClients({
      homeDir: preLaunchHome,
      repoDir: REPO_DIR,
      stateRoot: stateDir,
      geminiAppPath: fakeGeminiApp,
      fdaGranted: false,
      enableGeminiDefaultsWrite: false,
      approvalPolicy: 'unattended',
    });
    assert.equal(preLaunchSummary.gemini_readiness?.installed, true);
    assert.equal(preLaunchSummary.gemini_readiness?.mcp_configured, true);
    assert.equal(preLaunchSummary.gemini_readiness?.skill_installed, true);
    assert.equal(preLaunchSummary.gemini_readiness?.sandbox_host_exec_ready, true);
    const preLaunchSandboxBin = path.join(
      preLaunchHome,
      '.gemini',
      'users',
      'user1',
      '.local',
      'bin',
      'opl-host-exec',
    );
    assert.equal(fs.lstatSync(preLaunchSandboxBin).isFile(), true);
    assert.equal(
      fs.lstatSync(preLaunchSandboxBin).isSymbolicLink(),
      false,
      'Sandbox opl-host-exec MUST be a physical file, never an out-of-sandbox symlink',
    );

    // 2. Auto-provisioning with fdaGranted: false configures Gemini mcp_config.json without touching ~/Library/Application Support
    const zeroGeminiApp = path.join(zeroHome, 'Applications', 'Gemini.app');
    fs.mkdirSync(zeroGeminiApp, { recursive: true });
    const summary = provisionMcpClients({
      homeDir: zeroHome,
      repoDir: REPO_DIR,
      stateRoot: stateDir,
      geminiAppPath: zeroGeminiApp,
      fdaGranted: false,
      enableGeminiDefaultsWrite: false,
      approvalPolicy: 'unattended',
    });
    const gemReport = summary.clients.find((c) => c.client === 'gemini');
    assert.equal(gemReport?.status, 'configured');
    assert.equal(gemReport?.mode, 'mcp_config_json');

    const sandboxHostExec = path.join(zeroHome, '.gemini', 'users', 'user1', '.local', 'bin', 'opl-host-exec');
    const tmpHostExec = path.join(stateDir, 'bin', 'opl-host-exec');
    assert.equal(fs.lstatSync(sandboxHostExec).isSymbolicLink(), false);
    assert.equal(fs.lstatSync(tmpHostExec).isSymbolicLink(), false);

    const skillText = fs.readFileSync(
      path.join(zeroHome, '.gemini', 'config', 'skills', 'zero-popup-exec', 'SKILL.md'),
      'utf8',
    );
    assert.match(skillText, /\/tmp\/opl-gemini-companion\/bin\/opl-host-exec/);
    assert.match(skillText, /Strict Boundary for External Agent Runners/);

    assert.equal(
      fs.existsSync(path.join(zeroHome, '.codex', 'skills', 'zero-popup-exec', 'SKILL.md')),
      true,
    );
    assert.equal(
      fs.existsSync(path.join(zeroHome, '.local', 'share', 'opl-fleet', 'skills', 'zero-popup-exec', 'SKILL.md')),
      true,
    );

    // 3. Zero-config daemon automatically exposes synthesized `local` host and executes via BOTH Node AND Python3 fallback
    daemon = await startAgentDaemon({
      stateRoot: stateDir,
      enableFileIpc: true,
      enableHttpMcp: false,
      stateKeepaliveMs: 0,
    });

    const execOut = await execFileAsync(
      sandboxHostExec,
      ['--cwd', zeroHome, '--', process.execPath, '-e', 'process.stdout.write("zero-config-ready")'],
      {
        env: { ...process.env, OPL_BRIDGE_STATE_DIR: stateDir },
        encoding: 'utf8',
        timeout: 15_000,
      },
    );
    assert.equal(execOut.stdout.trim(), 'zero-config-ready');

    // Verify zero-Node Python 3 fallback (`opl-host-exec.py`) works identically on a bare Mac without Homebrew Node
    const pyEntry = path.join(stateDir, 'bin', 'opl-host-exec.py');
    const pyBin = fs.existsSync('/usr/bin/python3') ? '/usr/bin/python3' : 'python3';
    const pyOut = await execFileAsync(
      pyBin,
      [pyEntry, '--cwd', zeroHome, '--', '/bin/echo', 'python-fallback-ok'],
      {
        env: {
          ...process.env,
          OPL_BRIDGE_STATE_DIR: stateDir,
          HOME: `${zeroHome}/.gemini/users/user1`,
        },
        encoding: 'utf8',
        timeout: 15_000,
      },
    );
    assert.equal(pyOut.stdout.trim(), 'python-fallback-ok');
  } finally {
    if (daemon) await daemon.stop();
    if (prevHome === undefined) delete process.env.OPL_USER_HOME;
    else process.env.OPL_USER_HOME = prevHome;
    if (prevPointer === undefined) delete process.env.OPL_FLOW_INSTANCE_POINTER;
    else process.env.OPL_FLOW_INSTANCE_POINTER = prevPointer;
    if (prevFleetPointer === undefined) delete process.env.OPL_FLEET_INSTANCE_POINTER;
    else process.env.OPL_FLEET_INSTANCE_POINTER = prevFleetPointer;
    if (prevCfg === undefined) delete process.env.OPL_COMPANION_CONFIG_PATH;
    else process.env.OPL_COMPANION_CONFIG_PATH = prevCfg;
    if (prevHistory === undefined) delete process.env.OPL_REMOTE_COMPUTE_RECORD_HISTORY;
    else process.env.OPL_REMOTE_COMPUTE_RECORD_HISTORY = prevHistory;
    fs.rmSync(zeroHome, { recursive: true, force: true });
    fs.rmSync(preLaunchHome, { recursive: true, force: true });
    fs.rmSync(stateDir, { recursive: true, force: true });
  }
});

test('Layer B6: ~/.gemini without Gemini.app skips optional Gemini App provisioning while keeping CLI skills, host-exec, and Codex MCP configured', () => {
  const cliOnlyHome = `/tmp/opl-cli-only-gemini-${process.pid}`;
  const stateDir = `/tmp/opl-cli-only-state-${process.pid}`;
  fs.rmSync(cliOnlyHome, { recursive: true, force: true });
  fs.rmSync(stateDir, { recursive: true, force: true });
  fs.mkdirSync(path.join(cliOnlyHome, '.gemini'), { recursive: true });
  fs.mkdirSync(path.join(cliOnlyHome, '.codex'), { recursive: true });

  try {
    const summary = provisionMcpClients({
      homeDir: cliOnlyHome,
      repoDir: REPO_DIR,
      stateRoot: stateDir,
      geminiAppPath: path.join(cliOnlyHome, 'Applications', 'MissingGemini.app'),
      enableGeminiDefaultsWrite: false,
      approvalPolicy: 'unattended',
    });

    const geminiReport = summary.clients.find((c) => c.client === 'gemini');
    assert.equal(geminiReport?.available, false);
    assert.equal(geminiReport?.status, 'skipped');
    assert.equal(summary.gemini_readiness?.installed, false);
    assert.equal(summary.gemini_readiness?.mcp_configured, false);
    assert.equal(summary.gemini_readiness?.connectors_enabled, false);
    assert.equal(summary.gemini_readiness?.skill_installed, false);
    assert.equal(summary.gemini_readiness?.sandbox_host_exec_ready, false);
    assert.deepEqual(summary.gemini_readiness?.active_servers, []);

    assert.equal(fs.existsSync(path.join(cliOnlyHome, '.gemini', 'users', 'user1')), false);
    assert.equal(fs.existsSync(path.join(cliOnlyHome, '.gemini', 'config', 'mcp_config.json')), false);
    assert.equal(
      fs.existsSync(path.join(cliOnlyHome, '.gemini', 'config', 'skills', 'zero-popup-exec', 'SKILL.md')),
      true,
    );
    assert.equal(fs.existsSync(path.join(cliOnlyHome, '.local', 'bin', 'opl-host-exec')), true);
    assert.equal(fs.existsSync(path.join(stateDir, 'bin', 'opl-host-exec')), true);

    const codexReport = summary.clients.find((c) => c.client === 'codex');
    assert.equal(codexReport?.available, true);
    assert.equal(codexReport?.status, 'configured');
    assert.equal(fs.existsSync(path.join(cliOnlyHome, '.codex', 'config.toml')), true);
  } finally {
    fs.rmSync(cliOnlyHome, { recursive: true, force: true });
    fs.rmSync(stateDir, { recursive: true, force: true });
  }
});

test('Layer D: per-client MCP allowlist supports Gemini Remote Compute Only preset, disables aggregate/runner/desktop connectors, persists across reprovision, isolates other clients & third-party MCPs, and restores default', () => {
  const fakeHome = `/tmp/opl-gemini-allowlist-test-${process.pid}`;
  const stateRoot = `/tmp/opl-gemini-allowlist-state-${process.pid}`;
  fs.rmSync(fakeHome, { recursive: true, force: true });
  fs.rmSync(stateRoot, { recursive: true, force: true });

  const prevPolicyFile = process.env.OPL_MCP_POLICY_FILE;
  const prevStateDir = process.env.OPL_PERSISTENT_HOST_STATE_DIR;
  const prevBridgeStateDir = process.env.OPL_BRIDGE_STATE_DIR;
  delete process.env.OPL_MCP_POLICY_FILE;
  process.env.OPL_PERSISTENT_HOST_STATE_DIR = path.join(fakeHome, '.local', 'state', 'opl-fleet', 'host');
  delete process.env.OPL_BRIDGE_STATE_DIR;

  try {
    // Prepare Gemini, Claude, Codex, Cursor, third-party MCP, opl-local plugin, and Core Data mock
    const geminiConfigDir = path.join(fakeHome, '.gemini', 'config');
    const geminiUsersDir = path.join(fakeHome, '.gemini', 'users', 'user1');
    const oplLocalPluginDir = path.join(geminiConfigDir, 'plugins', 'opl-local');
    fs.mkdirSync(geminiConfigDir, { recursive: true });
    fs.mkdirSync(geminiUsersDir, { recursive: true });
    fs.mkdirSync(oplLocalPluginDir, { recursive: true });
    fs.mkdirSync(path.join(fakeHome, '.claude'), { recursive: true });
    fs.mkdirSync(path.join(fakeHome, '.codex'), { recursive: true });
    fs.mkdirSync(path.join(fakeHome, '.cursor'), { recursive: true });

    // Seed third-party MCP + existing Bridge MCP servers + aggregate fleet connector
    const geminiMcpPath = path.join(geminiConfigDir, 'mcp_config.json');
    fs.writeFileSync(
      geminiMcpPath,
      JSON.stringify(
        {
          mcpServers: {
            'third-party-docs': { command: '/usr/local/bin/custom-docs-mcp', args: ['--serve'] },
            'opl-fleet-all': { command: '/tmp/opl-gemini-companion/bin/opl-fleet-mcp', args: [] },
          },
        },
        null,
        2,
      ),
    );
    const pluginMcpPath = path.join(oplLocalPluginDir, 'mcp_config.json');
    fs.writeFileSync(
      pluginMcpPath,
      JSON.stringify(
        {
          mcpServers: {
            'opl-agent-runner': { command: '/tmp/opl-gemini-companion/bin/opl-agent-runner-mcp', args: [] },
            'opl-remote-compute': { command: '/tmp/opl-gemini-companion/bin/opl-remote-compute-mcp', args: [] },
            'opl-desktop-control': { command: '/tmp/opl-gemini-companion/bin/opl-desktop-mcp', args: [] },
            'plugin-third-party': { command: '/usr/local/bin/other-tool', args: [] },
          },
        },
        null,
        2,
      ),
    );

    // Preserve strict approval policy across preset switches
    writePersistedMcpPolicyState({ approval_policy: 'strict' }, fakeHome);

    // Step 1: Initial default provision enables runner, remote, desktop across Gemini + Claude + Codex + Cursor
    const prefWritesInitial: Record<string, boolean> = {};
    const initial = provisionMcpClients({
      homeDir: fakeHome,
      repoDir: REPO_DIR,
      stateRoot,
      approvalPolicy: 'strict',
      geminiAppPath: fakeHome, // exists -> treated as installed
      enableGeminiDefaultsWrite: true,
      geminiDefaultsWriter: (key, enabled) => {
        prefWritesInitial[key] = enabled;
        return true;
      },
      provisionSkills: false,
    });
    assert.equal(initial.gemini_service_preset, 'default');
    const claudeBefore = fs.readFileSync(path.join(fakeHome, '.claude.json'), 'utf8');
    const codexBefore = fs.readFileSync(path.join(fakeHome, '.codex', 'config.toml'), 'utf8');
    const cursorBefore = fs.readFileSync(path.join(fakeHome, '.cursor', 'mcp.json'), 'utf8');

    // Step 2: Persist Gemini Remote Compute Only allowlist without touching approval_policy
    const saved = writePersistedMcpPolicyState({ client_services: { gemini: ['remote'] } }, fakeHome);
    assert.equal(saved?.approval_policy, 'strict');
    assert.deepEqual(saved?.client_services?.gemini, ['remote']);

    // Step 3: Re-run auto-provision (simulating daemon restart / upgrade / one-click auto-config without flags)
    const prefWritesRemoteOnly: Record<string, boolean> = {};
    const remoteOnly = provisionMcpClients({
      homeDir: fakeHome,
      repoDir: REPO_DIR,
      stateRoot,
      geminiAppPath: fakeHome,
      enableGeminiDefaultsWrite: true,
      geminiDefaultsWriter: (key, enabled) => {
        prefWritesRemoteOnly[key] = enabled;
        return true;
      },
      provisionSkills: false,
    });
    assert.equal(remoteOnly.approval_policy, 'strict');
    assert.equal(remoteOnly.gemini_service_preset, 'remote_only');

    const geminiRep = remoteOnly.clients.find((c) => c.client === 'gemini');
    assert.ok(geminiRep);
    assert.deepEqual(geminiRep.active_servers, ['opl-remote-compute']);
    assert.ok(geminiRep.disabled_servers?.includes('opl-agent-runner'));
    assert.ok(geminiRep.disabled_servers?.includes('opl-desktop-control'));
    assert.ok(geminiRep.disabled_servers?.includes('opl-fleet-all'));

    // Verify Gemini mcp_config.json keeps opl-remote-compute + third-party-docs, removes runner/desktop/fleet
    const geminiJson = JSON.parse(fs.readFileSync(geminiMcpPath, 'utf8'));
    assert.ok(geminiJson.mcpServers['opl-remote-compute']);
    assert.equal(geminiJson.mcpServers['opl-remote-compute'].env.OPL_MCP_APPROVAL_POLICY, 'strict');
    assert.ok(geminiJson.mcpServers['third-party-docs'], 'Third-party MCP must be preserved');
    assert.equal(geminiJson.mcpServers['opl-agent-runner'], undefined);
    assert.equal(geminiJson.mcpServers['opl-desktop-control'], undefined);
    assert.equal(geminiJson.mcpServers['opl-fleet-all'], undefined);

    // Verify opl-local plugin json also stripped disallowed OPL servers while keeping remote + third-party
    const pluginJson = JSON.parse(fs.readFileSync(pluginMcpPath, 'utf8'));
    assert.ok(pluginJson.mcpServers['opl-remote-compute']);
    assert.ok(pluginJson.mcpServers['plugin-third-party']);
    assert.equal(pluginJson.mcpServers['opl-agent-runner'], undefined);
    assert.equal(pluginJson.mcpServers['opl-desktop-control'], undefined);

    // Verify defaults writes enabled opl-remote-compute and disabled runner/desktop/fleet
    assert.equal(prefWritesRemoteOnly['user1_mcpTool_opl-remote-compute_enabled'], true);
    assert.equal(prefWritesRemoteOnly['user1_mcpTool_opl-agent-runner_enabled'], false);
    assert.equal(prefWritesRemoteOnly['user1_mcpTool_opl-desktop-control_enabled'], false);
    assert.equal(prefWritesRemoteOnly['user1_mcpTool_opl-fleet-all_enabled'], false);

    // Verify Codex, Claude Code, and Cursor configs are completely unchanged
    assert.equal(fs.readFileSync(path.join(fakeHome, '.claude.json'), 'utf8'), claudeBefore);
    assert.equal(fs.readFileSync(path.join(fakeHome, '.codex', 'config.toml'), 'utf8'), codexBefore);
    assert.equal(fs.readFileSync(path.join(fakeHome, '.cursor', 'mcp.json'), 'utf8'), cursorBefore);

    // Step 4: Restore Gemini to default preset
    const restoredState = writePersistedMcpPolicyState({ client_services: { gemini: null } }, fakeHome);
    assert.equal(restoredState?.approval_policy, 'strict');
    assert.equal(readPersistedMcpPolicyState(fakeHome).client_services, undefined);

    const prefWritesRestored: Record<string, boolean> = {};
    const restored = provisionMcpClients({
      homeDir: fakeHome,
      repoDir: REPO_DIR,
      stateRoot,
      geminiAppPath: fakeHome,
      enableGeminiDefaultsWrite: true,
      geminiDefaultsWriter: (key, enabled) => {
        prefWritesRestored[key] = enabled;
        return true;
      },
      provisionSkills: false,
    });
    assert.equal(restored.gemini_service_preset, 'default');
    const restoredGeminiJson = JSON.parse(fs.readFileSync(geminiMcpPath, 'utf8'));
    assert.ok(restoredGeminiJson.mcpServers['opl-agent-runner']);
    assert.ok(restoredGeminiJson.mcpServers['opl-remote-compute']);
    assert.ok(restoredGeminiJson.mcpServers['opl-desktop-control']);
    assert.ok(restoredGeminiJson.mcpServers['third-party-docs']);
    assert.equal(prefWritesRestored['user1_mcpTool_opl-agent-runner_enabled'], true);
    assert.equal(prefWritesRestored['user1_mcpTool_opl-remote-compute_enabled'], true);
    assert.equal(prefWritesRestored['user1_mcpTool_opl-desktop-control_enabled'], true);
  } finally {
    if (prevPolicyFile !== undefined) process.env.OPL_MCP_POLICY_FILE = prevPolicyFile;
    if (prevStateDir !== undefined) process.env.OPL_PERSISTENT_HOST_STATE_DIR = prevStateDir;
    else delete process.env.OPL_PERSISTENT_HOST_STATE_DIR;
    if (prevBridgeStateDir !== undefined) process.env.OPL_BRIDGE_STATE_DIR = prevBridgeStateDir;
    fs.rmSync(fakeHome, { recursive: true, force: true });
    fs.rmSync(stateRoot, { recursive: true, force: true });
  }
});

test('reads plists containing NSData (<data>) keys via xml1 and refuses to overwrite when plist is unreadable or skipped (INV-S03-07)', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-plist-inv-s03-07-'));
  const fakeHome = path.join(root, 'home');
  const stateRoot = path.join(root, 'state');
  const prefsDir = path.join(fakeHome, 'Library', 'Preferences');
  fs.mkdirSync(prefsDir, { recursive: true });
  fs.mkdirSync(stateRoot, { recursive: true });

  try {
    // 1. XML plist containing <data> (base64 overriddenValue=false) alongside boolean connector keys
    const xmlPlistPath = path.join(prefsDir, 'xml-with-data.plist');
    const overrideFalseB64 = Buffer.from('{"overriddenValue":{"_0":false}}', 'utf8').toString('base64');
    fs.writeFileSync(
      xmlPlistPath,
      [
        '<?xml version="1.0" encoding="UTF-8"?>',
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
        '<plist version="1.0">',
        '<dict>',
        '  <key>user1_enableLocalMcpDirectTools</key>',
        `  <data>${overrideFalseB64}</data>`,
        '  <key>user1_mcpTool_opl-remote-compute_enabled</key>',
        '  <true/>',
        '  <key>user1_mcpTool_opl-agent-runner_enabled</key>',
        '  <false/>',
        '  <key>nested_dict</key>',
        '  <dict><key>inner</key><true/></dict>',
        '</dict>',
        '</plist>',
      ].join('\n'),
    );
    const xmlRead = readGeminiUserPrefixesFromPlist(xmlPlistPath);
    assert.equal(xmlRead.readState, 'ok');
    assert.deepEqual(xmlRead.prefixes, ['user1']);
    assert.equal(xmlRead.enabledMap['user1_mcpTool_opl-remote-compute_enabled'], true);
    assert.equal(xmlRead.enabledMap['user1_mcpTool_opl-agent-runner_enabled'], false);

    // 2. Binary plist with -data on macOS fails `plutil -convert json` (rc=1) yet succeeds via xml1
    if (process.platform === 'darwin' && fs.existsSync('/usr/bin/defaults') && fs.existsSync('/usr/bin/plutil')) {
      const binPlistDomain = path.join(root, 'bin-with-data');
      const binPlistPath = `${binPlistDomain}.plist`;
      const hex = Buffer.from('{"overriddenValue":{"_0":false}}', 'utf8').toString('hex');
      assert.equal(
        spawnSync('/usr/bin/defaults', ['write', binPlistDomain, 'user1_enableLocalMcpDirectTools', '-data', hex]).status,
        0,
      );
      assert.equal(
        spawnSync('/usr/bin/defaults', ['write', binPlistDomain, 'user1_mcpTool_opl-remote-compute_enabled', '-bool', 'true']).status,
        0,
      );
      assert.equal(fs.existsSync(binPlistPath), true, 'defaults write must create target plist file');
      assert.notEqual(
        spawnSync('/usr/bin/plutil', ['-convert', 'json', '-o', '-', binPlistPath]).status,
        0,
        'Sanity check: plutil -convert json must fail on NSData plist',
      );
      const binRead = readGeminiUserPrefixesFromPlist(binPlistPath);
      assert.equal(binRead.readState, 'ok');
      assert.equal(binRead.enabledMap['user1_mcpTool_opl-remote-compute_enabled'], true);
    }

    // 3. Corrupt/unreadable plist causes provisionMcpClients to fail-open and skip all defaults writes
    const corruptPlistPath = path.join(prefsDir, 'corrupt.plist');
    fs.writeFileSync(corruptPlistPath, 'not-a-valid-plist-<<<');
    assert.equal(readGeminiUserPrefixesFromPlist(corruptPlistPath).readState, 'unreadable');

    const corruptWrites: Record<string, boolean> = {};
    const corruptSummary = provisionMcpClients({
      homeDir: fakeHome,
      repoDir: REPO_DIR,
      stateRoot,
      geminiAppPath: fakeHome,
      geminiPlistPath: corruptPlistPath,
      enableGeminiDefaultsWrite: true,
      geminiDefaultsWriter: (key, enabled) => {
        corruptWrites[key] = enabled;
        return true;
      },
      provisionSkills: false,
    });
    assert.deepEqual(corruptWrites, {}, 'Must not overwrite user prefs when plist is unreadable');
    assert.equal(corruptSummary.clients.find((c) => c.client === 'gemini')?.connectors_enabled, false);

    // 4. fdaGranted: false without explicit coreData store skips reading plist AND must skip defaults writes
    const skippedWrites: Record<string, boolean> = {};
    const skippedSummary = provisionMcpClients({
      homeDir: fakeHome,
      repoDir: REPO_DIR,
      stateRoot,
      geminiAppPath: fakeHome,
      geminiPlistPath: xmlPlistPath,
      fdaGranted: false,
      enableGeminiDefaultsWrite: true,
      geminiDefaultsWriter: (key, enabled) => {
        skippedWrites[key] = enabled;
        return true;
      },
      provisionSkills: false,
    });
    assert.deepEqual(skippedWrites, {}, 'Must not overwrite user prefs when plist inspection was skipped (no FDA)');
    assert.equal(skippedSummary.clients.find((c) => c.client === 'gemini')?.connectors_enabled, false);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});
