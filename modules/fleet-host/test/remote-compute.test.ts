import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { EventEmitter, once } from 'node:events';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import test from 'node:test';
import type { TestContext } from 'node:test';
import {
  executeRemoteComputeTool,
  extractAntigravityQuotaSidecar,
  extractCodexOAuthQuotaSidecar,
  GEMINI_WEB_GRAPHQL_QUERY_SIGNATURE,
  GEMINI_WEB_GRAPHQL_VARIABLES,
  mergeFuelQuotaEntries,
  parseGeminiWebGraphQLResponse,
  parseSafariBinaryCookiesForDomains,
  reapInflightRemoteJobsOnce,
  refreshFuelQuotaCacheOnce,
  remoteTools,
  remoteToolTimeout,
  resetGeminiAppBackoffForTests,
  resetWakeGuardForTests,
} from '../src/remote-compute.ts';
import {
  readFleetHostBridgeSnapshot,
  registerInflightRemoteJob,
} from '../src/fleet-bridge-host.ts';

const repo = path.resolve(import.meta.dirname, '..');
const fleetId = 'workstation';
const cloudId = 'gcp-tw-spot';
const address = '192.0.2.34';
const mac = '02:00:00:00:00:ab';

function fixture(t: TestContext) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-remote-'));
  const remote = path.join(root, 'remote');
  const work = path.join(remote, 'workspace');
  const bin = path.join(root, 'bin');
  const fleet = path.join(root, 'instance', 'fleet');
  const routes = path.join(root, 'routes.json');
  const pointer = path.join(root, 'pointer.json');
  const config = path.join(root, 'config.json');
  const log = path.join(root, 'calls');
  for (const dir of [work, bin, fleet]) fs.mkdirSync(dir, { recursive: true });
  const writeJson = (file: string, value: unknown) => fs.writeFileSync(file, JSON.stringify(value), { mode: 0o600 });
  writeJson(pointer, { path: path.dirname(fleet), future_pointer: true });
  writeJson(path.join(fleet, 'nodes.json'), {
    nodes: {
      [fleetId]: { approved: true, display_name: 'Fleet Workstation', availability_policy: 'on_demand',
        labels: ['linux', 'gpu'], scheduling: { site: 'home', network_tier: 'lan', preferred_for: ['gpu'], priority: 800 } },
      'disabled-mac': { approved: true },
      'self-node': { approved: true },
      'local-node': { approved: true, local: true },
      unapproved: { approved: false },
    },
    future_nodes: [],
  });
  writeJson(routes, { routes: {
    [fleetId]: { ssh: 'default-route', lan_host: address, lan_ssh: 'lan-route', tailscale_host: 'workstation-tail',
      power_control: { kind: 'wol', lan_probe_port: 2222, mac, broadcast: '192.0.2.255', sleep_command: 'fixture' },
      future_route: { api_key: 'secret-from-route' } },
    'self-node': { local: true },
    'route-without-approval': { ssh: 'unknown-route' },
  } });
  writeJson(config, {
    remote_hosts: {
      [fleetId]: { display_name: 'GPU Workstation', allowed_remote_roots: ['~/workspace'], future_option: 1 },
      [cloudId]: { display_name: 'Taiwan Spot', ssh: 'cloud-route', tier: 'tier3_cloud_spot',
        power: { kind: 'gcp_instance', project: 'example-project', zone: 'asia-east1-b', instance: 'example-spot' } },
      'disabled-mac': { enabled: false },
      unapproved: { ssh: 'another-route' },
      [address]: { ssh: 'raw-ip' },
    },
    remote_compute: { command_blacklist: ['fixture-blocked'] },
  });
  const writeExecutable = (name: string, script: string) =>
    fs.writeFileSync(path.join(bin, name), '#!/bin/sh\nset -eu\n' + script, { mode: 0o700 });
  writeExecutable('ssh', [
    '[ "$1" = "-o" ] && [ "$2" = "BatchMode=yes" ] && [ "$4" = "ConnectTimeout=8" ] && [ "$8" = "ServerAliveInterval=10" ] && [ "${10}" = "ServerAliveCountMax=3" ] || exit 97',
    'shift $(( $# - 2 ))',
    'printf "ssh %s\\n" "$1" >> "$OPL_TEST_REMOTE_LOG"',
    'cd "$OPL_TEST_REMOTE_HOME"',
    'exec /usr/bin/env HOME="$OPL_TEST_REMOTE_HOME" /bin/sh -c "$2"',
  ].join('\n'));
  writeExecutable('tailscale', 'printf \'%s\\n\' \'{"Peer":{"opaque":{"HostName":"workstation-tail","Online":true}}}\'');
  writeExecutable('gcloud', [
    'printf "gcloud %s python=%s path=%s\\n" "$*" "${CLOUDSDK_PYTHON:-}" "$PATH" >> "$OPL_TEST_REMOTE_LOG"',
    'if [ "$3" = describe ]; then printf "RUNNING\\n"; fi',
  ].join('\n'));
  fs.writeFileSync(path.join(bin, 'opl-fleet'), [
    '#!/usr/bin/env python3',
    'import json, os, sys',
    'args = sys.argv[1:]',
    'if "power" in args:',
    '    idx = args.index("power")',
    '    action = args[idx + 1]',
    '    node = args[idx + 2]',
    '    assert "--routes" in args and "--json" in args',
    '    routes_path = args[args.index("--routes") + 1]',
    '    with open(routes_path, encoding="utf-8") as fh:',
    '        routes = json.load(fh)["routes"]',
    '    if action == "wake":',
    '        assert routes[node]["power_control"]["kind"] == "wol"',
    '        assert args[args.index("--wait") + 1] == "0"',
    '        with open(os.environ["OPL_TEST_REMOTE_LOG"], "a", encoding="utf-8") as out:',
    '            out.write(f"fleet wake {node}\\n")',
    '        print(json.dumps({"ok": True, "node_id": node}))',
    '        sys.exit(0)',
    '    if action == "sleep":',
    '        assert routes[node]["power_control"]["sleep_command"]',
    '        print(json.dumps({"schema": "opl_fleet_error.v1", "ok": False, "error_code": "active_lease", "message": "refusing sleep while active lease exists"}))',
    '        sys.exit(1)',
    'sys.exit(98)',
  ].join('\n'), { mode: 0o700 });
  const env = {
    ...process.env,
    PATH: bin + path.delimiter + process.env.PATH,
    HOME: root,
    OPL_USER_HOME: root,
    OPL_FLEET_STATE_ROOT: path.join(root, 'fleet-state'),
    OPL_FLEET_STATE_DIR: path.join(root, 'fleet-state'),
    OPL_BRIDGE_STATE_DIR: path.join(root, 'bridge-state'),
    OPL_FLEET_BIN: path.join(bin, 'opl-fleet'),
    OPL_FLEET_INSTANCE_POINTER: pointer,
    OPL_DISABLE_FLEET_BACKGROUND_PROBE: '1',
    OPL_DISABLE_REMOTE_JOB_REAPER: '1',
    OPL_FLOW_INSTANCE_POINTER: pointer,
    OPL_FLEET_ROUTES_PATH: routes,
    OPL_COMPANION_CONFIG_PATH: config,
    OPL_TEST_REMOTE_HOME: remote,
    OPL_TEST_REMOTE_LOG: log,
    CLOUDSDK_PYTHON: '/fixture/system-python',
  };
  const envNames = ['PATH', 'HOME', 'OPL_USER_HOME', 'OPL_FLEET_STATE_ROOT', 'OPL_FLEET_STATE_DIR',
    'OPL_BRIDGE_STATE_DIR', 'OPL_FLEET_BIN', 'OPL_FLEET_INSTANCE_POINTER',
    'OPL_DISABLE_FLEET_BACKGROUND_PROBE', 'OPL_DISABLE_REMOTE_JOB_REAPER', 'OPL_FLOW_INSTANCE_POINTER', 'OPL_FLEET_ROUTES_PATH',
    'OPL_COMPANION_CONFIG_PATH', 'OPL_TEST_REMOTE_HOME', 'OPL_TEST_REMOTE_LOG', 'CLOUDSDK_PYTHON'] as const;
  const previous = envNames.map((key) => [key, process.env[key]] as const);
  for (const key of envNames) process.env[key] = env[key];
  t.after(() => {
    resetWakeGuardForTests();
    for (const [key, value] of previous) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
    fs.rmSync(root, { recursive: true, force: true });
  });
  return { root, remote, work, bin, log, env };
}

function mockLan(t: TestContext, isOnline: () => boolean) {
  t.mock.method(net, 'createConnection', (options: net.NetConnectOpts) => {
    assert.deepEqual(options, { host: address, port: 2222 });
    const socket = Object.assign(new EventEmitter(), { destroy() {} });
    queueMicrotask(() => isOnline() ? socket.emit('connect') : socket.emit('error', new Error('offline')));
    return socket;
  });
}

async function remoteCall<T>(name: string, args: Record<string, unknown> = {}) {
  return await executeRemoteComputeTool(name, args) as T;
}

test('loads approved OPL Fleet nodes, merges optional overrides and keeps routes private', async (t) => {
  fixture(t);
  const data = await remoteCall<{ hosts: unknown[] }>('list_remote_hosts', { future: 'ignored' });
  assert.deepEqual(data.hosts, [
    { host_id: cloudId, source: 'companion_config', is_local: false, display_name: 'Taiwan Spot', tier: 'tier3_cloud_spot',
      availability_policy: null, labels: [], site: null, network_tier: null, preferred_for: [], priority: null,
      power_kind: 'gcp_instance', sleep_configured: false },
    { host_id: 'local-node', source: 'opl_fleet', is_local: true, display_name: 'local-node', tier: 'tier1_host',
      availability_policy: null, labels: [], site: null, network_tier: 'lan', preferred_for: [], priority: null,
      power_kind: 'none', sleep_configured: false },
    { host_id: 'self-node', source: 'opl_fleet', is_local: true, display_name: 'self-node', tier: 'tier1_host',
      availability_policy: null, labels: [], site: null, network_tier: 'lan', preferred_for: [], priority: null,
      power_kind: 'none', sleep_configured: false },
    { host_id: fleetId, source: 'merged', is_local: false, display_name: 'GPU Workstation', tier: 'tier2_fleet',
      availability_policy: 'on_demand', labels: ['linux', 'gpu'], site: 'home', network_tier: 'lan',
      preferred_for: ['gpu'], priority: 800, power_kind: 'wol', sleep_configured: true },
  ]);
  for (const privateValue of [address, mac, '192.0.2.255', 'secret-from-route', 'lan-route', 'workstation-tail']) {
    assert.ok(!JSON.stringify(data).includes(privateValue));
  }
  for (const host of [address, 'missing', 'unapproved', 'disabled-mac', '-oProxyCommand', 'route-without-approval']) {
    await assert.rejects(remoteCall('remote_exec', { host, argv: ['true'] }), /host_id/);
  }
});

test('uses LAN TCP reachability for route selection, then falls back to SSH', async (t) => {
  const { log } = fixture(t);
  let lanOnline = true;
  mockLan(t, () => lanOnline);
  const listing = await remoteCall<{ hosts: Record<string, unknown>[] }>('list_remote_hosts', { probe: true });
  const workstation = listing.hosts.find((host) => host.host_id === fleetId);
  assert.equal(workstation?.online, true);
  assert.equal(workstation?.channel, 'lan');
  assert.equal(workstation?.tailscale_online, true);
  assert.match(fs.readFileSync(log, 'utf8'), /^ssh lan-route$/m);
  lanOnline = false;
  const result = await remoteCall<{ channel: string }>('remote_exec', { host: fleetId, argv: ['true'], cwd: '~/workspace' });
  assert.equal(result.channel, 'tailscale_or_ssh');
  assert.match(fs.readFileSync(log, 'utf8'), /^ssh default-route$/m);
});

test('exec preserves argv, returns exit codes, bounds time/output and rejects hazardous commands', async (t) => {
  const { log } = fixture(t);
  const literal = "第一行 'quote' `tick` $value\nsecond; false";
  const run = (args: Record<string, unknown>) => remoteCall<Record<string, unknown>>('remote_exec', { host: cloudId, ...args });
  const direct = await run({ argv: ['printf', '%s', literal] });
  assert.equal(direct.stdout, literal);
  assert.equal(direct.exit_code, 0);
  const nonzero = await run({ command: "printf '0123456789'; printf 'abcdef' >&2; exit 7", max_output_bytes: 4 });
  assert.equal(nonzero.exit_code, 7);
  assert.equal(nonzero.stdout, '0123');
  assert.equal(nonzero.stderr, 'abcd');
  assert.equal(nonzero.stdout_truncated, true);
  assert.equal(nonzero.stderr_truncated, true);
  const timestamp = Date.now();
  const timeout = await run({ command: 'sleep 20', timeout_sec: 1 });
  assert.equal(timeout.timed_out, true);
  assert.ok(Date.now() - timestamp < 4000);
  const before = fs.readFileSync(log, 'utf8');
  for (const command of ['rm -rf /', 'rm /etc', 'sudo mkfs.ext4 /dev/example', 'dd if=/dev/zero of=/dev/example',
    'echo fixture > ~/.ssh/authorized_keys', 'tee /etc/sshd_config', ':(){ :|:& };:', 'echo fixture-blocked']) {
    await assert.rejects(run({ command }), /拦截|黑名单/);
    await assert.rejects(remoteCall('remote_job_start', { host: cloudId, command }), /拦截|黑名单/);
  }
  await assert.rejects(run({ argv: ['rm', '-rf', '/tmp/..'] }), /拦截/);
  assert.equal(fs.readFileSync(log, 'utf8'), before);
});

test('starts persistent jobs, reads byte offsets, lists jobs and stops the process group', async (t) => {
  const { remote } = fixture(t);
  const jobsRoot = path.join(remote, '.opl-remote-jobs');
  const list = () => remoteCall<{ jobs: { job_id: string }[] }>('remote_job_list', { host: cloudId });
  assert.deepEqual((await list()).jobs, []);
  assert.equal(fs.existsSync(jobsRoot), false);
  const expired = path.join(jobsRoot, '1000000000000-0000000000000001');
  fs.mkdirSync(expired, { recursive: true });
  const exitFile = path.join(expired, 'exit_code');
  fs.writeFileSync(exitFile, '0');
  const eightDaysAgo = new Date(Date.now() - 8 * 86400_000);
  fs.utimesSync(exitFile, eightDaysAgo, eightDaysAgo);
  const job = await remoteCall<{ job_id: string; pid: number }>('remote_job_start', {
    host: cloudId, command: "printf '前半'; sleep 2; printf '后半'; printf 'stderr' >&2",
  });
  assert.ok(job.pid > 1);
  const args = { host: cloudId, job_id: job.job_id };
  const jobs = await list();
  assert.ok(jobs.jobs.some((entry) => entry.job_id === job.job_id));
  assert.ok(fs.existsSync(path.join(remote, '.opl-remote-jobs', job.job_id, 'meta.json')));
  type Status = { status: string; output: string; stderr: string; next_offset: number; exit_code: number | null };
  const first = await remoteCall<Status>('remote_job_status', { ...args, offset: 0, tail_bytes: 6 });
  assert.equal(first.output, '前半');
  assert.equal(first.next_offset, 6);
  let later: Status;
  const deadline = Date.now() + 5000;
  do {
    await delay(70);
    later = await remoteCall<Status>('remote_job_status', { ...args, offset: first.next_offset });
  } while (later.status === 'running' && Date.now() < deadline);
  assert.equal(later.status, 'completed');
  assert.equal(later.exit_code, 0);
  assert.equal(later.output, '后半');
  assert.equal(later.stderr, 'stderr');
  assert.equal(later.next_offset, 12);
  assert.equal(fs.existsSync(expired), false);

  const long = await remoteCall<{ job_id: string; pid: number }>('remote_job_start', {
    host: cloudId, command: 'sleep 25 & wait',
  });
  const killed = await remoteCall<Status>('remote_job_kill', { host: cloudId, job_id: long.job_id });
  assert.equal(killed.status, 'failed');
  assert.ok(killed.exit_code && killed.exit_code >= 128);
  await assert.rejects(remoteCall('remote_job_status', { host: cloudId, job_id: '../bad' }), /job_id/);
});

test('streams exact text, atomically appends and rejects sensitive paths, escapes and NUL files', async (t) => {
  const { work, remote } = fixture(t);
  mockLan(t, () => false);
  const target = "~/workspace/file 'quote' $ variable.txt";
  const args = { host: fleetId, path: target };
  const first = "\ufeff首行\r\n'quoted' \"double\" `ticks` $(literal) \\\n末行";
  const second = '\n尾部';
  await remoteCall('remote_write_file', { ...args, content: first, mode: '0640' });
  await remoteCall('remote_write_file', { ...args, content: second, append: true });
  const read = await remoteCall<{ content: string; bytes_read: number }>('remote_read_file', args);
  assert.equal(read.content, first + second);
  assert.equal(read.bytes_read, Buffer.byteLength(first + second));
  assert.equal(fs.statSync(path.join(work, path.basename(target))).mode & 0o777, 0o640);
  fs.writeFileSync(path.join(work, 'binary'), Buffer.from([1, 0, 2]));
  await assert.rejects(remoteCall('remote_read_file', { ...args, path: '~/workspace/binary' }), /NUL/);
  fs.mkdirSync(path.join(remote, '.ssh'));
  const keys = path.join(remote, '.ssh', 'authorized_keys');
  fs.writeFileSync(keys, 'existing');
  fs.symlinkSync(keys, path.join(work, 'symlink-file'));
  fs.symlinkSync(remote, path.join(work, 'symlink-dir'));
  for (const file of ['~/.ssh/authorized_keys', '/etc/sshd_config', '/etc/ssh/sshd_config', '~/workspace/symlink-file',
    '~/workspace/symlink-dir/.ssh/authorized_keys']) {
    await assert.rejects(remoteCall('remote_write_file', { ...args, path: file, content: 'changed' }), /敏感路径|符号链接/);
  }
  assert.equal(fs.readFileSync(keys, 'utf8'), 'existing');
  await assert.rejects(remoteCall('remote_read_file', { ...args, path: '~/workspace/../.ssh/authorized_keys' }), /allowed_remote_roots/);
  const defaultCwd = await remoteCall<{ exit_code: number; stdout: string }>('remote_exec', { host: fleetId, argv: ['pwd'] });
  assert.equal(defaultCwd.exit_code, 0);
  assert.equal(defaultCwd.stdout.trim(), fs.realpathSync(work));
  const exec = await remoteCall<{ exit_code: number; stderr: string }>('remote_exec', { host: fleetId, argv: ['pwd'], cwd: '~' });
  assert.equal(exec.exit_code, 125);
  assert.match(exec.stderr, /allowed_remote_roots/);
});

test('uses non-interactive gcloud with Homebrew Python and delegates Fleet power and lease checks', async (t) => {
  const { log } = fixture(t);
  mockLan(t, () => false);
  const power = (host: string, action: string, wait_sec = 1) => remoteCall<Record<string, unknown>>('remote_host_power', { host, action, wait_sec });
  const state = await power(cloudId, 'status');
  assert.equal(state.gcp_status, 'RUNNING');
  assert.equal(state.online, true);
  assert.equal((await power(cloudId, 'wake')).online, true);
  assert.equal((await power(cloudId, 'stop')).triggered, true);
  assert.equal((await power(fleetId, 'wake', 0)).triggered, true);
  await assert.rejects(power(fleetId, 'stop'), /活动租约/);
  const calls = fs.readFileSync(log, 'utf8');
  assert.match(calls, /compute instances describe example-spot --project example-project --zone asia-east1-b --format=value\(status\)/);
  assert.match(calls, /instances start .* --quiet --async/);
  assert.match(calls, /instances stop .* --quiet/);
  const python = fs.existsSync('/opt/homebrew/bin/python3') ? '/opt/homebrew/bin/python3' : '/fixture/system-python';
  assert.ok(calls.includes('python=' + python + ' path='));
  assert.match(calls, /path=.*\/opt\/homebrew\/bin/);
  assert.match(calls, /^fleet wake workstation$/m);
});

test('standalone MCP uses the daemon registry and executes SSH through file IPC', async (t) => {
  const { root, env, log } = fixture(t);
  const stateDir = path.join(root, 'daemon');
  const daemon = spawn(process.execPath, [path.join(repo, 'src', 'agent-daemon.ts')], {
    env: { ...env, OPL_BRIDGE_STATE_DIR: stateDir, OPL_DAEMON_DISABLE_UNIX_SOCKET: '1' },
    stdio: ['ignore', 'ignore', 'pipe'],
  });
  t.after(async () => {
    if (daemon.exitCode === null && daemon.signalCode === null) {
      const exited = once(daemon, 'exit');
      daemon.kill('SIGTERM');
      await exited;
    }
  });
  const meta = path.join(stateDir, 'daemon.json');
  const deadline = Date.now() + 5000;
  while (!fs.existsSync(meta) && Date.now() < deadline) await delay(25);
  assert.ok(fs.existsSync(meta));
  assert.equal(JSON.parse(fs.readFileSync(meta, 'utf8')).socket_path, null);

  const launcher = path.join(repo, 'bin', 'remote-compute-mcp.sh');
  const mcp = spawn('/bin/sh', ['-c', 'exec "$1"', 'mcp', launcher], {
    env: { ...process.env, OPL_BRIDGE_STATE_DIR: stateDir, OPL_DAEMON_MODE: 'required', OPL_DAEMON_TRANSPORT: 'file_ipc',
      OPL_FLOW_INSTANCE_POINTER: '/inaccessible-in-mcp', OPL_COMPANION_CONFIG_PATH: '/inaccessible-in-mcp' },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  t.after(() => { if (mcp.exitCode === null) mcp.kill('SIGTERM'); });
  let stdout = '';
  let stderr = '';
  mcp.stdout.setEncoding('utf8').on('data', (data: string) => { stdout += data; });
  mcp.stderr.setEncoding('utf8').on('data', (data: string) => { stderr += data; });
  const requests = [
    { id: 1, method: 'initialize', params: { protocolVersion: '2024-11-05' } },
    { id: 2, method: 'tools/list' },
    { id: 3, method: 'tools/call', params: { name: 'remote_exec', arguments: { host: cloudId, argv: ['printf', '%s', 'file-ipc'] } } },
  ];
  mcp.stdin.end(requests.map((request) => JSON.stringify({ jsonrpc: '2.0', ...request })).join('\n') + '\n');
  const [code] = await once(mcp, 'close');
  assert.equal(code, 0, stderr);
  const messages = stdout.trim().split('\n').map((line) => JSON.parse(line));
  const expectedVersion = JSON.parse(fs.readFileSync(path.join(repo, 'package.json'), 'utf8')).version as string;
  assert.deepEqual(messages.find((m) => m.id === 1).result.serverInfo, { name: 'opl-remote-compute', version: expectedVersion });
  const tools = messages.find((m) => m.id === 2).result.tools as Array<{ name: string; inputSchema: { properties: { host?: { enum: string[] } } } }>;
  assert.equal(tools.length, 14);
  assert.ok(tools.some((tool) => tool.name === 'remote_queue'));
  assert.deepEqual(tools.find((tool) => tool.name === 'remote_exec')?.inputSchema.properties.host?.enum, ['auto', cloudId, 'local-node', 'self-node', fleetId]);
  assert.deepEqual(tools.find((tool) => tool.name === 'remote_repo_run')?.inputSchema.properties.host?.enum, ['auto', cloudId, 'local-node', 'self-node', fleetId]);
  const result = messages.find((m) => m.id === 3).result;
  assert.equal(result.isError, undefined, JSON.stringify(result));
  assert.equal(JSON.parse(result.content[0].text).stdout, 'file-ipc');
  assert.match(fs.readFileSync(log, 'utf8'), /ssh cloud-route/);
});

test('select_remote_host ranks via opl-fleet and falls back cleanly while recording sanitized run history', async (t) => {
  const { bin, log, remote } = fixture(t);
  mockLan(t, () => true);

  // 1. Default fixture has opl-fleet returning exit 98 -> triggers registry_fallback + fail-open history
  const fallback = await remoteCall<{
    recommended_host_id: string | null;
    source: string;
    candidates: Array<{ host_id: string; score: number }>;
  }>('select_remote_host', { prefer: ['gpu'], requires: ['linux'] });
  assert.equal(fallback.source, 'registry_fallback');
  assert.equal(fallback.recommended_host_id, fleetId);
  assert.ok(!JSON.stringify(fallback).includes(address));
  assert.ok(!JSON.stringify(fallback).includes(mac));

  // Verify fail-open: remote_exec still succeeds even when opl-fleet run-record returns 98
  const okExec = await remoteCall<{ exit_code: number }>('remote_exec', { host: fleetId, argv: ['true'] });
  assert.equal(okExec.exit_code, 0);

  // 2. Mock smart opl-fleet binary supporting both select and run-record
  fs.writeFileSync(path.join(bin, 'opl-fleet'), [
    '#!/usr/bin/env python3',
    'import json, os, sys',
    'args = sys.argv[1:]',
    'with open(os.environ["OPL_TEST_REMOTE_LOG"], "a") as out:',
    '    out.write("opl-fleet " + " ".join(args) + "\\n")',
    'if "select" in args:',
    '    print(json.dumps({"nodes": [{"node_id": "workstation", "selection_status": "online_drifted", "score": 640, "score_breakdown": {"preferred_match": 400}, "network_tier": "lan", "site": "home"}, {"node_id": "self-node", "selection_status": "online", "score": 999}]}))',
    'elif "run-record" in args:',
    '    pass',
  ].join('\n'), { mode: 0o700 });

  const selected = await remoteCall<{
    recommended_host_id: string | null;
    source: string;
    candidates: Array<{ host_id: string; selection_status: string; score: number }>;
  }>('select_remote_host', { prefer: ['gpu'], include_cloud: true });
  assert.equal(selected.source, 'opl_fleet');
  assert.equal(selected.recommended_host_id, 'self-node');
  assert.equal(selected.candidates.some((entry) => entry.host_id === 'self-node'), true);
  assert.equal(selected.candidates.find((entry) => entry.host_id === fleetId)?.selection_status, 'online_drifted');

  // Verify userspace PATH enrichment in REMOTE_WORKER for argv execution (e.g. ~/.local/bin, ~/.orbstack/bin)
  const remoteLocalBin = path.join(remote, '.local', 'bin');
  fs.mkdirSync(remoteLocalBin, { recursive: true });
  fs.writeFileSync(path.join(remoteLocalBin, 'opl-remote-smoke-tool'), '#!/bin/sh\necho userspace-bin-ok\n', { mode: 0o700 });
  const userspaceOk = await remoteCall<{ exit_code: number; stdout: string }>('remote_exec', {
    host: fleetId,
    argv: ['opl-remote-smoke-tool'],
  });
  assert.equal(userspaceOk.exit_code, 0);
  assert.equal(userspaceOk.stdout, 'userspace-bin-ok\n');

  // Verify run-record is invoked with redacted command summary
  await remoteCall('remote_exec', {
    host: fleetId,
    command: 'echo ok --token secret999 API_KEY=topsecret',
  });
  await remoteCall('remote_job_start', {
    host: fleetId,
    command: 'pytest -q --api-key anothersecret',
  });
  const calls = fs.readFileSync(log, 'utf8');
  assert.match(calls, /opl-fleet .* run-record .*--executed-on workstation --status completed --source remote-compute/);
  assert.match(calls, /opl-fleet .* run-record .*--executed-on workstation --status started --source remote-compute/);
  assert.ok(!calls.includes('secret999'));
  assert.ok(!calls.includes('topsecret'));
  assert.ok(!calls.includes('anothersecret'));
  assert.ok(fs.existsSync(path.join(remote, '.opl-remote-jobs')));
});

test('resolves userspace PATH, records terminal job history once, coordinates leases, routes host=auto and runs repo worktree slices', async (t) => {
  const { bin, log, remote, work } = fixture(t);
  let lanOnline = true;
  mockLan(t, () => lanOnline);

  // 1. Userspace ~/.local/bin PATH enrichment works for argv in remote_exec and remote_job_start
  const localBin = path.join(remote, '.local', 'bin');
  fs.mkdirSync(localBin, { recursive: true });
  fs.writeFileSync(path.join(localBin, 'opl-smoke-uv'), '#!/bin/sh\necho uv-smoke-9.9\n', { mode: 0o700 });
  const uvRes = await remoteCall<{ exit_code: number; stdout: string }>('remote_exec', {
    host: fleetId,
    argv: ['opl-smoke-uv'],
  });
  assert.equal(uvRes.exit_code, 0);
  assert.equal(uvRes.stdout.trim(), 'uv-smoke-9.9');

  // 2. Smart opl-fleet mock supporting select, lease acquire/release, and run-record
  const leaseStateFile = path.join(path.dirname(log), 'active-lease.json');
  const leaseRenewLog = path.join(path.dirname(log), 'lease-renew.json');
  fs.writeFileSync(bin + '/opl-fleet', [
    '#!/usr/bin/env python3',
    'import json, os, sys',
    'args = sys.argv[1:]',
    'with open(os.environ["OPL_TEST_REMOTE_LOG"], "a") as out:',
    '    out.write("opl-fleet " + " ".join(args) + "\\n")',
    'state_file = ' + JSON.stringify(leaseStateFile),
    'if "select" in args:',
    '    print(json.dumps({"nodes": [{"node_id": "workstation", "selection_status": "online_drifted", "score": 760, "network_tier": "lan", "site": "home"}]}))',
    'elif "lease" in args and "acquire" in args:',
    '    if os.path.exists(state_file):',
    '        sys.stderr.write("FleetError: node already has an active lease\\n")',
    '        sys.exit(1)',
    '    node = args[args.index("acquire") + 1]',
    '    owner = args[args.index("--owner-task") + 1]',
    '    lease = {"node_id": node, "lease_id": "lease-uuid-123", "generation": 1, "nonce": "0"*32, "owner_task": owner}',
    '    with open(state_file, "w") as f: json.dump(lease, f)',
    '    print(json.dumps({"lease": lease}))',
    'elif "renew" in args:',
    '    with open(state_file) as f: lease = json.load(f)',
    '    lease["generation"] += 1',
    '    lease["nonce"] = "1"*32',
    '    with open(state_file, "w") as f: json.dump(lease, f)',
    '    with open(' + JSON.stringify(leaseRenewLog) + ', "w") as f: json.dump(lease, f)',
    '    print(json.dumps({"lease": lease}))',
    'elif "lease" in args and "release" in args:',
    '    if os.path.exists(state_file): os.remove(state_file)',
    '    print("{}")',
    'elif "power" in args and "wake" in args:',
    '    node = args[args.index("wake") + 1]',
    '    assert "--routes" in args and "--json" in args and "--wait" in args',
    '    with open(os.environ["OPL_TEST_REMOTE_LOG"], "a") as out: out.write("fleet wake " + node + "\\n")',
    '    print(json.dumps({"ok": True, "node_id": node}))',
    'elif "power" in args and "sleep" in args:',
    '    print(json.dumps({"schema": "opl_fleet_error.v1", "ok": False, "error_code": "active_lease", "message": "refusing sleep while active lease exists"}))',
    '    sys.exit(1)',
    'elif "run-record" in args:',
    '    print("{}")',
  ].join('\n'), { mode: 0o700 });

  // 3. host="auto" with acquire_lease acquires and releases lease and detects ~/.local/bin
  const autoRes = await remoteCall<{
    host_id: string;
    stdout: string;
    lease_id?: string;
    lease_released?: boolean;
    selection?: { selected_by: string; woken: boolean };
  }>('remote_exec', {
    host: 'auto',
    requires: ['linux'],
    prefer: ['gpu'],
    argv: ['opl-smoke-uv'],
    acquire_lease: true,
  });
  assert.equal(autoRes.host_id, fleetId);
  assert.equal(autoRes.stdout.trim(), 'uv-smoke-9.9');
  assert.equal(autoRes.lease_id, 'lease-uuid-123');
  assert.equal(autoRes.lease_released, true);
  assert.equal(autoRes.selection?.selected_by, 'opl_fleet');
  assert.equal(autoRes.selection?.woken, false);
  assert.equal(fs.existsSync(leaseStateFile), false);

  // 4. Async job terminal-state sync fires ONCE and auto-releases held lease without leaking nonce
  const jobStart = await remoteCall<{ job_id: string; host_id: string; lease_id?: string; nonce?: string }>('remote_job_start', {
    host: 'auto',
    prefer: ['gpu'],
    command: 'sleep 1; opl-smoke-uv',
    acquire_lease: true,
    lease_ttl_sec: 120,
  });
  assert.equal(jobStart.host_id, fleetId);
  assert.equal(jobStart.lease_id, 'lease-uuid-123');
  assert.equal(jobStart.nonce, undefined);
  assert.equal(fs.existsSync(leaseStateFile), true);

  // Concurrent second acquire_lease fails closed while job holds lease
  await assert.rejects(
    remoteCall('remote_exec', { host: fleetId, argv: ['true'], acquire_lease: true }),
    /活动租约/,
  );

  // Wait for job completion and poll status twice
  let jobStatus: { status: string; exit_code: number | null; output: string; lease_released?: boolean };
  const deadline = Date.now() + 5000;
  do {
    await delay(60);
    jobStatus = await remoteCall('remote_job_status', { host: fleetId, job_id: jobStart.job_id });
  } while (jobStatus.status === 'running' && Date.now() < deadline);
  assert.equal(jobStatus.status, 'completed');
  assert.equal(jobStatus.exit_code, 0);
  assert.equal(jobStatus.output.trim(), 'uv-smoke-9.9');
  assert.equal(jobStatus.lease_released, true);
  assert.equal(fs.existsSync(leaseStateFile), false);
  const renewedLease = JSON.parse(fs.readFileSync(leaseRenewLog, 'utf8')) as {
    generation: number;
    nonce: string;
  };
  assert.ok(renewedLease.generation >= 2);
  assert.equal(renewedLease.nonce, '1'.repeat(32));

  const callsBeforeSecondPoll = fs.readFileSync(log, 'utf8');
  const terminalRecordsBefore = (callsBeforeSecondPoll.match(/run-record .* --status completed/g) || []).length;
  const secondPoll = await remoteCall<{ status: string; lease_released?: boolean }>('remote_job_status', {
    host: fleetId, job_id: jobStart.job_id,
  });
  assert.equal(secondPoll.status, 'completed');
  assert.equal(secondPoll.lease_released, undefined);
  const callsAfterSecondPoll = fs.readFileSync(log, 'utf8');
  const terminalRecordsAfter = (callsAfterSecondPoll.match(/run-record .* --status completed/g) || []).length;
  assert.equal(terminalRecordsAfter, terminalRecordsBefore);

  // 5. remote_job_kill releases lease and records failed terminal history
  const killJob = await remoteCall<{ job_id: string; lease_id?: string }>('remote_job_start', {
    host: fleetId,
    command: 'sleep 25 & wait',
    acquire_lease: true,
  });
  const killed = await remoteCall<{ status: string; lease_released?: boolean }>('remote_job_kill', {
    host: fleetId, job_id: killJob.job_id,
  });
  assert.equal(killed.status, 'failed');
  assert.equal(killed.lease_released, true);
  assert.equal(fs.existsSync(leaseStateFile), false);

  // 6. host="auto" with offline node and allow_wake=true wakes and executes
  lanOnline = false;
  fs.writeFileSync(path.join(bin, 'ssh'), [
    '#!/bin/sh',
    'set -eu',
    '[ "$1" = "-o" ] && [ "$2" = "BatchMode=yes" ] && [ "$4" = "ConnectTimeout=8" ] && [ "$8" = "ServerAliveInterval=10" ] && [ "${10}" = "ServerAliveCountMax=3" ] || exit 97',
    'shift $(( $# - 2 ))',
    'if [ "$2" = "true" ]; then',
    '  grep -q "^fleet wake workstation$" "$OPL_TEST_REMOTE_LOG" || exit 255',
    'fi',
    'printf "ssh %s\\n" "$1" >> "$OPL_TEST_REMOTE_LOG"',
    'cd "$OPL_TEST_REMOTE_HOME"',
    'exec /usr/bin/env HOME="$OPL_TEST_REMOTE_HOME" /bin/sh -c "$2"',
  ].join('\n'), { mode: 0o700 });
  const wokenExec = await remoteCall<{ host_id: string; stdout: string; selection?: { woken: boolean } }>('remote_exec', {
    host: 'auto',
    prefer: ['gpu'],
    include_cloud: false,
    allow_wake: true,
    wake_wait_sec: 5,
    argv: ['printf', '%s', 'woke-up'],
  });
  assert.equal(wokenExec.host_id, fleetId);
  assert.equal(wokenExec.stdout, 'woke-up');
  assert.equal(wokenExec.selection?.woken, true);

  // 7. remote_repo_run runs in isolated detached worktree (sync cleans up; job keeps worktree)
  const demoRepo = path.join(work, 'demo-repo');
  const gitInit = spawn('git', ['init', '-b', 'main', demoRepo], { stdio: 'ignore' });
  await once(gitInit, 'close');
  fs.writeFileSync(path.join(demoRepo, 'README.md'), 'hello-worktree\n');
  for (const args of [
    ['-C', demoRepo, 'config', 'user.name', 'Test'],
    ['-C', demoRepo, 'config', 'user.email', 'test@example.com'],
    ['-C', demoRepo, 'add', 'README.md'],
    ['-C', demoRepo, 'commit', '-m', 'init'],
  ]) {
    const p = spawn('git', args, { stdio: 'ignore' });
    const [rc] = await once(p, 'close');
    assert.equal(rc, 0);
  }
  // Dirty file in base repo must NOT affect isolated worktree execution
  fs.writeFileSync(path.join(demoRepo, 'DIRTY.txt'), 'uncommitted');

  const repoSync = await remoteCall<{
    host_id: string;
    commit: string;
    worktree_path: string;
    worktree_cleaned: boolean;
    exit_code: number;
    stdout: string;
    lease_released?: boolean;
  }>('remote_repo_run', {
    host: fleetId,
    repo_name: 'demo-repo',
    git_ref: 'main',
    mode: 'sync',
    acquire_lease: true,
    command: 'cat README.md; test ! -e DIRTY.txt && echo clean-slice',
  });
  assert.equal(repoSync.host_id, fleetId);
  assert.match(repoSync.commit, /^[0-9a-f]{40}$/);
  assert.equal(repoSync.exit_code, 0);
  assert.match(repoSync.stdout, /hello-worktree/);
  assert.match(repoSync.stdout, /clean-slice/);
  assert.equal(repoSync.worktree_cleaned, true);
  assert.equal(fs.existsSync(repoSync.worktree_path), false);
  assert.equal(repoSync.lease_released, true);

  const repoJob = await remoteCall<{
    job_id: string;
    commit: string;
    worktree_path: string;
    worktree_cleaned: boolean;
  }>('remote_repo_run', {
    host: fleetId,
    repo_name: 'demo-repo',
    mode: 'job',
    command: 'opl-smoke-uv',
  });
  assert.match(repoJob.commit, /^[0-9a-f]{40}$/);
  assert.equal(repoJob.worktree_cleaned, false);
  assert.equal(fs.existsSync(repoJob.worktree_path), true);
  let repoJobStatus: { status: string; output: string };
  const repoDeadline = Date.now() + 5000;
  do {
    await delay(60);
    repoJobStatus = await remoteCall('remote_job_status', { host: fleetId, job_id: repoJob.job_id });
  } while (repoJobStatus.status === 'running' && Date.now() < repoDeadline);
  assert.equal(repoJobStatus.status, 'completed');
  assert.equal(repoJobStatus.output.trim(), 'uv-smoke-9.9');

  await assert.rejects(
    remoteCall('remote_repo_run', { host: fleetId, repo_name: '../escape', argv: ['true'] }),
    /repo_name/,
  );

  // Verify lease acquisition overhead is included in daemon timeout budgets
  assert.equal(remoteToolTimeout('remote_exec', { acquire_lease: true }), 80_000);
  assert.equal(remoteToolTimeout('remote_job_start', { acquire_lease: true }), 75_000);
  assert.equal(remoteToolTimeout('remote_job_start', { host: 'auto' }), 75_000);
  assert.equal(remoteToolTimeout('remote_job_start', { host: 'auto', acquire_lease: false }), 40_000);
  assert.equal(remoteToolTimeout('remote_repo_run', { mode: 'sync', timeout_sec: 120, acquire_lease: true }), 230_000);
  assert.equal(remoteToolTimeout('remote_repo_run', { host: 'auto', mode: 'sync', timeout_sec: 120 }), 230_000);

  // 8. remote_repo_run with host="auto" auto-acquires & releases Fleet lease by default and logs selection metadata
  const autoRepoRun = await remoteCall<{
    host_id: string;
    exit_code: number;
    stdout: string;
    lease_id?: string;
    lease_released?: boolean;
  }>('remote_repo_run', {
    host: 'auto',
    repo_name: 'demo-repo',
    git_ref: 'main',
    prefer: ['gpu'],
    requires: ['linux'],
    mode: 'sync',
    command: 'echo auto-repo-lease-ok',
  });
  assert.equal(autoRepoRun.host_id, fleetId);
  assert.equal(autoRepoRun.exit_code, 0);
  assert.match(autoRepoRun.stdout, /auto-repo-lease-ok/);
  assert.equal(autoRepoRun.lease_id, 'lease-uuid-123');
  assert.equal(autoRepoRun.lease_released, true);
  assert.equal(fs.existsSync(leaseStateFile), false);
  const logAfterAutoRepo = fs.readFileSync(log, 'utf8');
  assert.match(logAfterAutoRepo, /run-record .*--dispatch-id lease-uuid-123 --score 760 --requires linux --prefer gpu/);

  // 9. Older opl-fleet rejecting extended run-record options falls back cleanly to base flags
  fs.writeFileSync(bin + '/opl-fleet', [
    '#!/usr/bin/env python3',
    'import os, sys',
    'args = sys.argv[1:]',
    'with open(os.environ["OPL_TEST_REMOTE_LOG"], "a") as out:',
    '    out.write("compat-fleet " + " ".join(args) + "\\n")',
    'if "run-record" in args and "--dispatch-id" in args:',
    '    sys.stderr.write("No such option: --dispatch-id\\n")',
    '    sys.exit(2)',
  ].join('\n'), { mode: 0o700 });
  const compatExec = await remoteCall<{ exit_code: number; stdout: string }>('remote_exec', {
    host: fleetId,
    prefer: ['gpu'],
    argv: ['printf', '%s', 'compat-ok'],
  });
  assert.equal(compatExec.exit_code, 0);
  assert.equal(compatExec.stdout, 'compat-ok');
  const compatCalls = fs.readFileSync(log, 'utf8');
  assert.match(compatCalls, /compat-fleet .*run-record .*--prefer gpu/);
  assert.match(compatCalls, /compat-fleet (?!.*--dispatch-id).*run-record .*--executed-on workstation/);
});

test('remoteTools schema avoids top-level combinators and MCP tools/list exposes sorted prefer enum', async (t) => {
  const { root, bin } = fixture(t);
  const directTools = remoteTools(['workstation', 'mbp-i9'], ['general', 'gpu', 'linux']);
  for (const tool of directTools) {
    assert.equal('oneOf' in tool.inputSchema, false, `${tool.name} must not define top-level oneOf`);
    assert.equal('anyOf' in tool.inputSchema, false, `${tool.name} must not define top-level anyOf`);
    assert.equal('allOf' in tool.inputSchema, false, `${tool.name} must not define top-level allOf`);
    const props = tool.inputSchema.properties as Record<string, { items?: { enum?: string[] } }>;
    if (props.prefer) {
      assert.deepEqual(props.prefer.items?.enum, ['general', 'gpu', 'linux']);
    }
  }

  // Test real stdio MCP handshake with multi-node preferred_for aggregation (OPL_DAEMON_MODE=off)
  const nodesFile = path.join(root, 'instance', 'fleet', 'nodes.json');
  const nodesData = JSON.parse(fs.readFileSync(nodesFile, 'utf8')) as { nodes: Record<string, Record<string, unknown>> };
  nodesData.nodes['mbp-i9'] = {
    approved: true,
    display_name: 'i9',
    availability_policy: 'always_on',
    labels: ['intel'],
    scheduling: { site: 'home', network_tier: 'lan', preferred_for: ['general', 'gpu'], priority: 700 },
  };
  fs.writeFileSync(nodesFile, JSON.stringify(nodesData), { mode: 0o600 });

  const mcp = spawn(process.execPath, ['--experimental-strip-types', path.join(repo, 'src', 'remote-compute-mcp.ts')], {
    cwd: repo,
    env: { ...process.env, OPL_DAEMON_MODE: 'off', PATH: bin + path.delimiter + process.env.PATH },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  let stdout = '';
  let stderr = '';
  mcp.stdout.on('data', (chunk: Buffer) => { stdout += chunk.toString(); });
  mcp.stderr.on('data', (chunk: Buffer) => { stderr += chunk.toString(); });
  mcp.stdin.write(JSON.stringify({
    jsonrpc: '2.0',
    id: 1,
    method: 'tools/list',
    params: {},
  }) + '\n');
  mcp.stdin.end();
  const [code] = await once(mcp, 'close');
  assert.equal(code, 0, stderr);
  const reply = JSON.parse(stdout.trim()) as {
    result: {
      tools: Array<{
        name: string;
        inputSchema: Record<string, unknown> & { properties: Record<string, { items?: { enum?: string[] } }> };
      }>;
    };
  };
  const repoTool = reply.result.tools.find((entry) => entry.name === 'remote_repo_run');
  assert.ok(repoTool);
  assert.equal('oneOf' in repoTool.inputSchema, false);
  assert.deepEqual(repoTool.inputSchema.properties.prefer.items?.enum, ['general', 'gpu']);
});

test('approved local host executes directly via python3 without ssh and rejects sleep/wake', async (t) => {
  const { root, bin, log } = fixture(t);

  const probe = await remoteCall<{ hosts: Array<Record<string, unknown>> }>('list_remote_hosts', { probe: true });
  const selfNode = probe.hosts.find((entry) => entry.host_id === 'self-node');
  assert.equal(selfNode?.is_local, true);
  assert.equal(selfNode?.online, true);
  assert.equal(selfNode?.channel, 'local');

  // Reset log after probing non-local hosts so we verify self-node operations never touch ssh
  fs.rmSync(log, { force: true });

  const execRes = await remoteCall<{ host_id: string; channel: string; exit_code: number; stdout: string }>(
    'remote_exec',
    { host: 'self-node', argv: ['pwd'] },
  );
  assert.equal(execRes.host_id, 'self-node');
  assert.equal(execRes.channel, 'local');
  assert.equal(execRes.exit_code, 0);
  assert.equal(fs.realpathSync(execRes.stdout.trim()), fs.realpathSync(root));

  // Verify high-risk guardrails still apply to local host execution
  await assert.rejects(
    remoteCall('remote_exec', { host: 'self-node', command: 'rm -rf /etc' }),
    /高危/,
  );

  // Verify file write/read and background jobs run directly on local host
  await remoteCall('remote_write_file', { host: 'self-node', path: '~/local-note.txt', content: 'host-ok' });
  const readRes = await remoteCall<{ content: string }>('remote_read_file', { host: 'self-node', path: '~/local-note.txt' });
  assert.equal(readRes.content, 'host-ok');

  const started = await remoteCall<{ job_id: string }>('remote_job_start', {
    host: 'self-node',
    command: 'printf local-job-done',
  });
  let statusRes: { status: string; output: string } = { status: 'running', output: '' };
  for (let i = 0; i < 40; i += 1) {
    statusRes = await remoteCall('remote_job_status', { host: 'self-node', job_id: started.job_id });
    if (statusRes.status !== 'running') break;
    await delay(50);
  }
  assert.equal(statusRes.status, 'completed');
  assert.equal(statusRes.output, 'local-job-done');

  // Power status works, while wake/stop are blocked for local host safety
  const powerStatus = await remoteCall<{ online: boolean; channel: string; power_kind: string }>(
    'remote_host_power',
    { host: 'self-node', action: 'status' },
  );
  assert.equal(powerStatus.online, true);
  assert.equal(powerStatus.channel, 'local');
  assert.equal(powerStatus.power_kind, 'none');
  await assert.rejects(remoteCall('remote_host_power', { host: 'self-node', action: 'stop' }), /未配置此电源操作/);
  await assert.rejects(remoteCall('remote_host_power', { host: 'self-node', action: 'wake' }), /未配置此电源操作/);

  // host="auto" chooses local host when opl-fleet select ranks it #1
  fs.writeFileSync(path.join(bin, 'opl-fleet'), [
    '#!/usr/bin/env python3',
    'import json, sys',
    'args = sys.argv[1:]',
    'if "select" in args:',
    '    print(json.dumps({"nodes": [{"node_id": "self-node", "selection_status": "online", "score": 1100, "network_tier": "lan"}]}))',
    'elif "run-record" in args:',
    '    print("{}")',
  ].join('\n'), { mode: 0o700 });

  const autoLocal = await remoteCall<{ host_id: string; channel: string; stdout: string }>(
    'remote_exec',
    { host: 'auto', prefer: ['apple-gui'], argv: ['printf', '%s', 'auto-host-ok'], acquire_lease: false },
  );
  assert.equal(autoLocal.host_id, 'self-node');
  assert.equal(autoLocal.channel, 'local');
  assert.equal(autoLocal.stdout, 'auto-host-ok');

  // Confirm self-node probe/exec/file/job never invoked ssh
  const sshLog = fs.existsSync(log) ? fs.readFileSync(log, 'utf8') : '';
  assert.equal(sshLog.includes('ssh '), false);
});

test('space-free symlink launcher resolves companion repo even across symlinked paths with spaces', async (t) => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-symlink-test-'));
  t.after(() => fs.rmSync(tmpDir, { recursive: true, force: true }));

  const spacedBundle = path.join(tmpDir, 'OPL Fleet Host.app', 'Contents', 'Resources');
  fs.mkdirSync(spacedBundle, { recursive: true });
  const spacedRepoLink = path.join(spacedBundle, 'companion');
  fs.symlinkSync(repo, spacedRepoLink);

  const spaceFreeBin = path.join(tmpDir, 'opl-remote-compute-mcp');
  fs.symlinkSync(path.join(spacedRepoLink, 'bin', 'remote-compute-mcp.sh'), spaceFreeBin);

  const mcp = spawn(spaceFreeBin, [], {
    cwd: tmpDir,
    env: { ...process.env, OPL_DAEMON_MODE: 'off' },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  let stdout = '';
  let stderr = '';
  mcp.stdout.on('data', (chunk: Buffer) => { stdout += chunk.toString(); });
  mcp.stderr.on('data', (chunk: Buffer) => { stderr += chunk.toString(); });
  mcp.stdin.write(JSON.stringify({
    jsonrpc: '2.0',
    id: 1,
    method: 'initialize',
    params: { protocolVersion: '2024-11-05', capabilities: {}, clientInfo: { name: 'symlink-test', version: '1' } },
  }) + '\n');
  mcp.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'tools/list', params: {} }) + '\n');
  mcp.stdin.end();
  const [code] = await once(mcp, 'close');
  assert.equal(code, 0, stderr);
  const lines = stdout.trim().split('\n').map((line) => JSON.parse(line));
  assert.equal(lines[0].result.serverInfo.name, 'opl-remote-compute');
  assert.equal(lines[1].result.tools.length, 14);
});

test('update_lease applies only when the previous generation and nonce still match', async (t) => {
  const { remote } = fixture(t);
  const jobsRoot = path.join(remote, '.opl-remote-jobs');
  const jobId = '1700000000000-0123456789abcdef';
  const directory = path.join(jobsRoot, jobId);
  fs.mkdirSync(directory, { recursive: true });
  fs.writeFileSync(path.join(directory, 'pid'), String(process.pid));
  fs.writeFileSync(path.join(directory, 'running'), '');
  const previous = {
    node_id: fleetId,
    lease_id: 'lease-cas-1',
    generation: 1,
    nonce: '0'.repeat(32),
    owner_task: 'audit-cas',
  };
  const next = { ...previous, generation: 2, nonce: '1'.repeat(32) };
  fs.writeFileSync(
    path.join(directory, 'meta.json'),
    JSON.stringify({ lease: previous }),
    { mode: 0o600 },
  );
  const workerSource = (await import('../src/remote-compute-worker.ts')).REMOTE_WORKER;
  const worker = (action: string, options: Record<string, unknown>) => {
    const result = spawnSync('python3', ['-c', workerSource, action, JSON.stringify(options)], {
      env: { ...process.env, HOME: remote, OPL_USER_HOME: remote },
      encoding: 'utf8',
    });
    return { code: result.status, stdout: result.stdout, stderr: result.stderr };
  };

  const stale = worker('update_lease', {
    id: jobId,
    lease: next,
    previous_lease: { ...previous, generation: 0 },
  });
  assert.notEqual(stale.code, 0);
  assert.match(stale.stderr, /租约已被并发更新/);

  const applied = worker('update_lease', {
    id: jobId,
    lease: next,
    previous_lease: previous,
  });
  assert.equal(applied.code, 0, applied.stderr);
  assert.deepEqual(JSON.parse(fs.readFileSync(path.join(directory, 'meta.json'), 'utf8')).lease, next);
});

test('supports explicit allow_wake=true and blocks concurrent or cascade WoL wakes during boot window', async (t) => {
  resetWakeGuardForTests();
  t.after(resetWakeGuardForTests);
  const { root, remote, bin, log } = fixture(t);
  const secondId = 'nuc-3090';
  const secondIp = '192.0.2.35';
  const pointer = process.env.OPL_FLOW_INSTANCE_POINTER!;
  const instanceRoot = JSON.parse(fs.readFileSync(pointer, 'utf8')).path as string;
  const nodesPath = path.join(instanceRoot, 'fleet', 'nodes.json');
  const nodesJson = JSON.parse(fs.readFileSync(nodesPath, 'utf8'));
  nodesJson.nodes[secondId] = {
    approved: true,
    display_name: 'RTX 3090 NUC',
    availability_policy: 'on_demand',
    labels: ['linux', 'gpu'],
    scheduling: { site: 'home', network_tier: 'lan', preferred_for: ['gpu'], priority: 550 },
  };
  fs.writeFileSync(nodesPath, JSON.stringify(nodesJson), { mode: 0o600 });

  const routesPath = process.env.OPL_FLEET_ROUTES_PATH!;
  const routesJson = JSON.parse(fs.readFileSync(routesPath, 'utf8'));
  routesJson.routes[fleetId].power_control.wake_timeout_seconds = 90;
  routesJson.routes[secondId] = {
    ssh: 'nuc-default',
    lan_host: secondIp,
    lan_ssh: 'nuc-lan',
    tailscale_host: 'nuc-tail',
    power_control: {
      kind: 'wol',
      lan_probe_port: 2222,
      mac: '02:00:00:00:00:ac',
      broadcast: '192.0.2.255',
      wake_timeout_seconds: 90,
      sleep_command: 'fixture',
    },
  };
  fs.writeFileSync(routesPath, JSON.stringify(routesJson), { mode: 0o600 });

  let wsOnline = false;
  let nucOnline = false;
  t.mock.method(net, 'createConnection', (options: net.NetConnectOpts) => {
    const targetHost = typeof options === 'object' && 'host' in options ? options.host : '';
    const socket = Object.assign(new EventEmitter(), { destroy() {} });
    const online = targetHost === address ? wsOnline : targetHost === secondIp ? nucOnline : false;
    queueMicrotask(() => (online ? socket.emit('connect') : socket.emit('error', new Error('offline'))));
    return socket;
  });

  fs.writeFileSync(path.join(bin, 'ssh'), [
    '#!/bin/sh',
    'set -eu',
    '[ "$8" = "ServerAliveInterval=10" ] && [ "${10}" = "ServerAliveCountMax=3" ] || exit 97',
    'shift $(( $# - 2 ))',
    'alias="$1"',
    'cmd="$2"',
    'if [ "$cmd" = "true" ]; then',
    '  case "$alias" in',
    '    lan-route|default-route) grep -q "^allow-ws-ssh$" "$OPL_TEST_REMOTE_LOG" || exit 255 ;;',
    '    nuc-lan|nuc-default) grep -q "^allow-nuc-ssh$" "$OPL_TEST_REMOTE_LOG" || exit 255 ;;',
    '    *) exit 255 ;;',
    '  esac',
    'fi',
    'printf "ssh %s\\n" "$alias" >> "$OPL_TEST_REMOTE_LOG"',
    'cd "$OPL_TEST_REMOTE_HOME"',
    'exec /usr/bin/env HOME="$OPL_TEST_REMOTE_HOME" /bin/sh -c "$cmd"',
  ].join('\n'), { mode: 0o700 });

  fs.writeFileSync(path.join(bin, 'opl-fleet'), [
    '#!/usr/bin/env python3',
    'import json, os, sys, time',
    'args = sys.argv[1:]',
    'if "power" in args:',
    '    idx = args.index("power")',
    '    action, node = args[idx + 1], args[idx + 2]',
    '    if action == "wake":',
    '        if os.environ.get("OPL_TEST_SLOW_WAKE") == "1":',
    '            time.sleep(0.25)',
    '        with open(os.environ["OPL_TEST_REMOTE_LOG"], "a", encoding="utf-8") as out:',
    '            out.write(f"fleet wake {node}\\n")',
    '            if os.environ.get("OPL_TEST_WAKE_ONLINE") == "1" and node == "workstation":',
    '                out.write("allow-ws-ssh\\n")',
    '        print(json.dumps({"ok": True, "node_id": node}))',
    '        sys.exit(0)',
    'if "select" in args:',
    '    print(json.dumps({"nodes": [',
    '        {"node_id": "workstation", "selection_status": "wakeable", "score": 850, "network_tier": "lan", "site": "home"},',
    '        {"node_id": "nuc-3090", "selection_status": "wakeable", "score": 550, "network_tier": "lan", "site": "home"},',
    '    ]}))',
    '    sys.exit(0)',
    'if "run-record" in args:',
    '    print("{}")',
    '    sys.exit(0)',
    'sys.exit(98)',
  ].join('\n'), { mode: 0o700 });

  // 1) remoteToolTimeout accounts for allow_wake on explicit host and 90s WoL default
  assert.equal(remoteToolTimeout('remote_exec', { host: fleetId, allow_wake: true }), 155_000);
  assert.equal(remoteToolTimeout('remote_host_power', { host: fleetId, action: 'wake' }), 125_000);

  // 2) Short wake timeout on host A puts host A into 90s cold-boot window and blocks backup host B
  const timedOutWake = await remoteCall<Record<string, unknown>>('remote_host_power', {
    host: fleetId,
    action: 'wake',
    wait_sec: 1,
  });
  assert.equal(timedOutWake.triggered, true);
  assert.equal(timedOutWake.timed_out, true);
  assert.equal(timedOutWake.still_booting_possible, true);

  const blockedBackup = await remoteCall<Record<string, unknown>>('remote_host_power', {
    host: secondId,
    action: 'wake',
    wait_sec: 0,
  });
  assert.equal(blockedBackup.triggered, false);
  assert.equal(blockedBackup.skipped_reason, 'other_host_wake_boot_window');
  assert.equal(blockedBackup.active_wake_host, fleetId);

  // 3) host="auto" must NOT cascade to nuc-3090 while workstation is still in cold-boot window
  await assert.rejects(
    remoteCall('remote_exec', {
      host: 'auto',
      prefer: ['gpu'],
      include_cloud: false,
      allow_wake: true,
      wake_wait_sec: 1,
      argv: ['true'],
    }),
    /冷启动窗口|status/,
  );
  assert.doesNotMatch(fs.readFileSync(log, 'utf8'), /fleet wake nuc-3090/);

  // 4) Once host A comes online, backup host B is still blocked as other_host_just_woke_online unless force=true
  wsOnline = true;
  fs.appendFileSync(log, 'allow-ws-ssh\n');
  const statusA = await remoteCall<{ online: boolean }>('remote_host_power', { host: fleetId, action: 'status' });
  assert.equal(statusA.online, true);

  const blockedAfterOnline = await remoteCall<Record<string, unknown>>('remote_host_power', {
    host: secondId,
    action: 'wake',
    wait_sec: 0,
  });
  assert.equal(blockedAfterOnline.triggered, false);
  assert.equal(blockedAfterOnline.skipped_reason, 'other_host_just_woke_online');
  assert.doesNotMatch(fs.readFileSync(log, 'utf8'), /fleet wake nuc-3090/);

  // 5) force=true overrides the guard when explicitly requested
  const forcedBackup = await remoteCall<Record<string, unknown>>('remote_host_power', {
    host: secondId,
    action: 'wake',
    wait_sec: 0,
    force: true,
  });
  assert.equal(forcedBackup.triggered, true);
  assert.match(fs.readFileSync(log, 'utf8'), /fleet wake nuc-3090/);

  // 6) Explicit host remote_exec with allow_wake=true wakes offline node and runs command
  resetWakeGuardForTests();
  wsOnline = false;
  nucOnline = false;
  fs.writeFileSync(log, '');
  process.env.OPL_TEST_WAKE_ONLINE = '1';
  t.after(() => { delete process.env.OPL_TEST_WAKE_ONLINE; });
  const explicitWake = await remoteCall<{ host_id: string; stdout: string; selection?: { selected_by: string; woken: boolean } }>('remote_exec', {
    host: fleetId,
    allow_wake: true,
    wake_wait_sec: 5,
    argv: ['printf', '%s', 'explicit-woke'],
  });
  delete process.env.OPL_TEST_WAKE_ONLINE;
  assert.equal(explicitWake.host_id, fleetId);
  assert.equal(explicitWake.stdout, 'explicit-woke');
  assert.equal(explicitWake.selection?.selected_by, 'explicit_host');
  assert.equal(explicitWake.selection?.woken, true);
  assert.match(fs.readFileSync(log, 'utf8'), /^fleet wake workstation$/m);

  // 7) Same-turn parallel Promise.all wakes only trigger primary host and skip secondary with other_host_wake_in_progress
  resetWakeGuardForTests();
  fs.writeFileSync(log, '');
  process.env.OPL_TEST_SLOW_WAKE = '1';
  t.after(() => { delete process.env.OPL_TEST_SLOW_WAKE; });
  const [p1, p2] = await Promise.all([
    remoteCall<Record<string, unknown>>('remote_host_power', { host: fleetId, action: 'wake', wait_sec: 0 }),
    remoteCall<Record<string, unknown>>('remote_host_power', { host: secondId, action: 'wake', wait_sec: 0 }),
  ]);
  assert.equal(p1.triggered, true);
  assert.equal(p2.triggered, false);
  assert.equal(p2.skipped_reason, 'other_host_wake_in_progress');
  const wakeLines = fs.readFileSync(log, 'utf8').split('\n').filter((line) => line.startsWith('fleet wake '));
  assert.deepEqual(wakeLines, [`fleet wake ${fleetId}`]);
  assert.ok(fs.existsSync(root));
  assert.ok(fs.existsSync(remote));
});

test('mergeFuelQuotaEntries preserves healthy cached gemini when refresh omits or errors it within TTL', () => {
  const prevHealthy = [
    { provider: 'codex', source: 'oauth', primary: { usedPercent: 0 } },
    { provider: 'gemini', source: 'Gemini app', primary: { usedPercent: 45 } },
  ];

  // Case 1: --provider gemini timed out / returned empty stdout so only codex & antigravity exist in freshEntries
  const omitted = mergeFuelQuotaEntries(
    [
      { provider: 'codex', source: 'oauth', primary: { usedPercent: 1 } },
      { provider: 'antigravity', source: 'cli', primary: { usedPercent: 12 } },
    ],
    prevHealthy,
    true,
  );
  assert.deepEqual(omitted.map((e) => e.provider), ['codex', 'antigravity', 'gemini']);
  assert.deepEqual(omitted.find((e) => e.provider === 'gemini')?.primary, { usedPercent: 45 });

  // Case 2: --provider gemini returned an error object
  const errored = mergeFuelQuotaEntries(
    [
      { provider: 'codex', source: 'oauth', primary: { usedPercent: 1 } },
      { provider: 'gemini', error: 'timeout' },
    ],
    prevHealthy,
    true,
  );
  assert.deepEqual(errored.find((e) => e.provider === 'gemini')?.primary, { usedPercent: 45 });

  // Case 3: fresh healthy gemini replaces previous entry cleanly
  const refreshed = mergeFuelQuotaEntries(
    [
      { provider: 'codex', source: 'oauth', primary: { usedPercent: 1 } },
      { provider: 'gemini', source: 'Gemini app', primary: { usedPercent: 60 } },
    ],
    prevHealthy,
    true,
  );
  assert.deepEqual(refreshed.find((e) => e.provider === 'gemini')?.primary, { usedPercent: 60 });
});

test('remote_exec supports optional runtime="windows" via WSLInterop PowerShell, enforces Windows guards, and shares single-host Fleet leases with WSL', async (t) => {
  const { root, bin, log } = fixture(t);
  mockLan(t, () => true);

  // 1. Schema exposes runtime: 'wsl' | 'windows' (default 'wsl') on remote_exec
  const execTool = remoteTools(['workstation']).find((tool) => tool.name === 'remote_exec');
  assert.ok(execTool);
  assert.deepEqual((execTool.inputSchema.properties as Record<string, unknown>).runtime, {
    type: 'string',
    enum: ['wsl', 'windows'],
    default: 'wsl',
    description: '可选执行轨道：默认 "wsl"（POSIX / WSL2 Linux 默认主轨）；对 Windows+WSL2 双轨主机传 "windows" 时经 WSLInterop 安全调用 Windows PowerShell 并共用同一把单机 Fleet 租约。',
  });

  // Invalid runtime value fails closed
  await assert.rejects(
    remoteCall('remote_exec', { host: fleetId, runtime: 'cmd', argv: ['true'] }),
    /runtime 必须是 "wsl" 或 "windows"/,
  );

  // Non-Windows/WSL hosts reject runtime="windows"
  await assert.rejects(
    remoteCall('remote_exec', { host: 'self-node', runtime: 'windows', command: 'Write-Output ok' }),
    /不支持 runtime="windows"/,
  );
  await assert.rejects(
    remoteCall('remote_exec', { host: cloudId, runtime: 'windows', command: 'Write-Output ok' }),
    /不支持 runtime="windows"/,
  );

  // 2. Register dual-track Windows+WSL2 nodes:
  //    - `workstation` (has allowed_remote_roots: ['~/workspace']) upgraded to labels ['windows', 'wsl', 'gpu']
  //    - `win-nuc` (no allowed_remote_roots, supports raw C:\ cwd) with labels ['windows', 'wsl', 'gpu']
  //    - `linux-high` (higher priority 950, pure Linux without windows/wsl) to verify host="auto" + runtime="windows" skips it
  const pointer = process.env.OPL_FLOW_INSTANCE_POINTER!;
  const instanceRoot = JSON.parse(fs.readFileSync(pointer, 'utf8')).path as string;
  const nodesPath = path.join(instanceRoot, 'fleet', 'nodes.json');
  const nodesJson = JSON.parse(fs.readFileSync(nodesPath, 'utf8'));
  nodesJson.nodes[fleetId].labels = ['development', 'windows', 'wsl', 'gpu'];
  nodesJson.nodes['win-nuc'] = {
    approved: true,
    display_name: 'RTX 3090 NUC',
    availability_policy: 'on_demand',
    labels: ['development', 'windows', 'wsl', 'gpu'],
    scheduling: { site: 'home', network_tier: 'lan', preferred_for: ['gpu'], priority: 550 },
  };
  nodesJson.nodes['linux-high'] = {
    approved: true,
    display_name: 'Pure Linux Box',
    availability_policy: 'always_on',
    labels: ['linux', 'gpu'],
    scheduling: { site: 'home', network_tier: 'lan', preferred_for: ['gpu'], priority: 950 },
  };
  fs.writeFileSync(nodesPath, JSON.stringify(nodesJson), { mode: 0o600 });

  const routesPath = process.env.OPL_FLEET_ROUTES_PATH!;
  const routesJson = JSON.parse(fs.readFileSync(routesPath, 'utf8'));
  routesJson.routes['win-nuc'] = { ssh: 'win-nuc-route' };
  routesJson.routes['linux-high'] = { ssh: 'linux-high-route' };
  fs.writeFileSync(routesPath, JSON.stringify(routesJson), { mode: 0o600 });

  // 3. Install mock powershell.exe in bin/ that validates flags and decodes UTF-16LE -EncodedCommand
  const psLog = path.join(root, 'ps-calls.log');
  fs.writeFileSync(path.join(bin, 'powershell.exe'), [
    '#!/usr/bin/env python3',
    'import base64, json, os, re, sys',
    'args = sys.argv[1:]',
    'expected = ["-NoLogo", "-NoProfile", "-NonInteractive", "-InputFormat", "Text", "-OutputFormat", "Text", "-EncodedCommand"]',
    'assert args[:8] == expected, f"unexpected powershell flags: {args}"',
    'decoded = base64.b64decode(args[8]).decode("utf-16-le")',
    'with open(' + JSON.stringify(psLog) + ', "a", encoding="utf-8") as fh:',
    '    fh.write("=== PS CALL ===\\n" + decoded + "\\n")',
    'assert "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8" in decoded',
    'if "MOCK_WIN_SCRIPT_UTF8" in decoded:',
    '    m = re.search(r"Set-Location -LiteralPath \'([^\']+)\'", decoded)',
    '    loc = m.group(1) if m else os.getcwd()',
    '    sys.stdout.write(f"中文PowerShell输出 cwd={loc}\\n")',
    '    sys.stderr.write("ps-warn-line\\n")',
    '    sys.exit(6)',
    'm_argv = re.search(r"^\\s*& (.+)$", decoded, re.M)',
    'if m_argv:',
    '    sys.stdout.write("ARGV_LINE=" + m_argv.group(1))',
    '    sys.exit(0)',
    'sys.stdout.write("ps-ok\\n")',
    'sys.exit(0)',
  ].join('\n'), { mode: 0o700 });

  // 4. Default runtime="wsl" omits runtime when not requested, echoes runtime="wsl" when explicit
  const defaultWsl = await remoteCall<Record<string, unknown>>('remote_exec', {
    host: 'win-nuc',
    argv: ['printf', '%s', 'wsl-default'],
  });
  assert.equal(defaultWsl.stdout, 'wsl-default');
  assert.equal(defaultWsl.runtime, undefined);

  const explicitWsl = await remoteCall<Record<string, unknown>>('remote_exec', {
    host: 'win-nuc',
    runtime: 'wsl',
    argv: ['printf', '%s', 'wsl-explicit'],
  });
  assert.equal(explicitWsl.stdout, 'wsl-explicit');
  assert.equal(explicitWsl.runtime, 'wsl');

  // 5. runtime="windows" with PowerShell script + Windows C:\ cwd + UTF-8 Chinese output + exit code
  const winCmd = await remoteCall<{
    host_id: string;
    runtime?: string;
    exit_code: number;
    stdout: string;
    stderr: string;
  }>('remote_exec', {
    host: 'win-nuc',
    runtime: 'windows',
    cwd: 'C:\\Users\\gaofeng\\builds',
    command: '# MOCK_WIN_SCRIPT_UTF8\nWrite-Output "test"',
  });
  assert.equal(winCmd.host_id, 'win-nuc');
  assert.equal(winCmd.runtime, 'windows');
  assert.equal(winCmd.exit_code, 6);
  assert.equal(winCmd.stdout, '中文PowerShell输出 cwd=C:\\Users\\gaofeng\\builds\n');
  assert.equal(winCmd.stderr.trim(), 'ps-warn-line');

  // 6. runtime="windows" with argv single-quote literal escaping (blocks $env / $() / ' injection)
  const winArgv = await remoteCall<{
    exit_code: number;
    stdout: string;
    runtime?: string;
  }>('remote_exec', {
    host: 'win-nuc',
    runtime: 'windows',
    argv: ['C:\\Tools\\demo.exe', "quote'test", '$env:TOP_SECRET', '$(Invoke-Expression evil)'],
  });
  assert.equal(winArgv.exit_code, 0);
  assert.equal(winArgv.runtime, 'windows');
  assert.equal(
    winArgv.stdout,
    "ARGV_LINE='C:\\Tools\\demo.exe' 'quote''test' '$env:TOP_SECRET' '$(Invoke-Expression evil)'",
  );

  // 7. allowed_remote_roots confinement on runtime="windows"
  await assert.rejects(
    remoteCall('remote_exec', {
      host: fleetId,
      runtime: 'windows',
      cwd: 'C:\\Users\\gaofeng',
      command: 'Write-Output blocked',
    }),
    /allowed_remote_roots/,
  );
  await assert.rejects(
    remoteCall('remote_exec', {
      host: 'win-nuc',
      runtime: 'windows',
      cwd: 'C:\\Users\\..\\Windows',
      command: 'Write-Output blocked',
    }),
    /\.\./,
  );
  const confinedWinOk = await remoteCall<{ exit_code: number; stdout: string }>('remote_exec', {
    host: fleetId,
    runtime: 'windows',
    cwd: '~/workspace',
    command: 'Write-Output ok',
  });
  assert.equal(confinedWinOk.exit_code, 0);
  assert.equal(confinedWinOk.stdout, 'ps-ok\n');

  // 8. Windows destructive command guard blocks hazardous PowerShell/CMD operations before SSH
  const sshLogBeforeGuard = fs.readFileSync(log, 'utf8');
  for (const badWinCmd of [
    'Format-Volume -DriveLetter C -FileSystem NTFS',
    'format C: /q',
    'Clear-Disk -Number 0 -RemoveData',
    'diskpart /s wipe.txt',
    'bcdedit /delete {current}',
    'Remove-Item -Recurse -Force C:\\Windows',
    'Remove-Item C:\\ -Recurse -Force',
    'del /f /s /q C:\\Windows\\System32\\*',
    'reg delete HKLM\\SYSTEM\\CurrentControlSet /f',
    'Remove-Item HKLM:\\SAM -Recurse',
    '"wipe" | Out-File \\\\.\\PhysicalDrive0',
    'Set-Content C:\\ProgramData\\ssh\\administrators_authorized_keys "ssh-ed25519 AAAA"',
  ]) {
    await assert.rejects(
      remoteCall('remote_exec', { host: 'win-nuc', runtime: 'windows', command: badWinCmd }),
      /拦截/,
      `expected Windows destructive guard to block: ${badWinCmd}`,
    );
  }
  assert.equal(fs.readFileSync(log, 'utf8'), sshLogBeforeGuard);

  // Legitimate format/temp/registry-read commands are NOT falsely blocked
  const safeWin = await remoteCall<{ exit_code: number }>('remote_exec', {
    host: 'win-nuc',
    runtime: 'windows',
    command: 'Get-Process | Format-Table; Remove-Item C:\\Users\\gaofeng\\AppData\\Local\\Temp\\cache.tmp; Get-ItemProperty HKLM:\\SYSTEM\\CurrentControlSet',
  });
  assert.equal(safeWin.exit_code, 0);

  // 9. host="auto" with runtime="windows":
  //    (a) Registry fallback skips higher-priority linux-high (950) and selects dual-track workstation (800)
  const autoFallbackWin = await remoteCall<{ host_id: string; runtime?: string; selection?: { selected_by: string } }>('remote_exec', {
    host: 'auto',
    runtime: 'windows',
    prefer: ['gpu'],
    cwd: '~/workspace',
    command: 'Write-Output ok',
  });
  assert.equal(autoFallbackWin.host_id, fleetId);
  assert.equal(autoFallbackWin.runtime, 'windows');
  assert.equal(autoFallbackWin.selection?.selected_by, 'registry_fallback');

  //    (b) Smart opl-fleet mock verifies --requires includes windows,wsl and enforces single-host CAS lease across WSL & Windows tracks
  const leaseStateFile = path.join(root, 'dual-track-lease.json');
  fs.writeFileSync(path.join(bin, 'opl-fleet'), [
    '#!/usr/bin/env python3',
    'import json, os, sys',
    'args = sys.argv[1:]',
    'with open(os.environ["OPL_TEST_REMOTE_LOG"], "a", encoding="utf-8") as out:',
    '    out.write("opl-fleet " + " ".join(args) + "\\n")',
    'state_file = ' + JSON.stringify(leaseStateFile),
    'if "select" in args:',
    '    req = args[args.index("--requires") + 1] if "--requires" in args else ""',
    '    req_set = set(req.split(",")) if req else set()',
    '    if {"windows", "wsl"}.issubset(req_set):',
    '        print(json.dumps({"nodes": [{"node_id": "win-nuc", "selection_status": "online", "score": 910, "network_tier": "lan", "site": "home"}]}))',
    '    else:',
    '        print(json.dumps({"nodes": [{"node_id": "linux-high", "selection_status": "online", "score": 990, "network_tier": "lan", "site": "home"}]}))',
    'elif "lease" in args and "acquire" in args:',
    '    node = args[args.index("acquire") + 1]',
    '    if os.path.exists(state_file):',
    '        existing = json.load(open(state_file, encoding="utf-8"))',
    '        if existing.get("node_id") == node:',
    '            sys.stderr.write("FleetError: node already has an active lease\\n")',
    '            sys.exit(1)',
    '    owner = args[args.index("--owner-task") + 1]',
    '    lease = {"node_id": node, "lease_id": "lease-dual-track-1", "generation": 1, "nonce": "a"*32, "owner_task": owner}',
    '    with open(state_file, "w", encoding="utf-8") as fh: json.dump(lease, fh)',
    '    print(json.dumps({"lease": lease}))',
    'elif "renew" in args:',
    '    lease = json.load(open(state_file, encoding="utf-8"))',
    '    lease["generation"] += 1',
    '    with open(state_file, "w", encoding="utf-8") as fh: json.dump(lease, fh)',
    '    print(json.dumps({"lease": lease}))',
    'elif "lease" in args and "release" in args:',
    '    if os.path.exists(state_file): os.remove(state_file)',
    '    print("{}")',
    'elif "run-record" in args:',
    '    print("{}")',
  ].join('\n'), { mode: 0o700 });

  // Hold a WSL background job lease on win-nuc
  const wslJob = await remoteCall<{ job_id: string; lease_id?: string }>('remote_job_start', {
    host: 'win-nuc',
    command: 'sleep 1; printf wsl-job-done',
    acquire_lease: true,
  });
  assert.equal(wslJob.lease_id, 'lease-dual-track-1');
  assert.equal(fs.existsSync(leaseStateFile), true);

  // Concurrent runtime="windows" with acquire_lease=true on the SAME physical machine is blocked by the WSL lease!
  await assert.rejects(
    remoteCall('remote_exec', {
      host: 'auto',
      runtime: 'windows',
      acquire_lease: true,
      command: 'Write-Output should-wait',
    }),
    /活动租约/,
  );

  // Wait for WSL job to complete and release lease
  let wslStatus: { status: string; lease_released?: boolean } = { status: 'running' };
  const waitDeadline = Date.now() + 5000;
  while (wslStatus.status === 'running' && Date.now() < waitDeadline) {
    await delay(60);
    wslStatus = await remoteCall('remote_job_status', { host: 'win-nuc', job_id: wslJob.job_id });
  }
  assert.equal(wslStatus.status, 'completed');
  assert.equal(wslStatus.lease_released, true);
  assert.equal(fs.existsSync(leaseStateFile), false);

  // Now runtime="windows" with host="auto" + acquire_lease=true acquires and releases the shared lease cleanly
  const winAfterRelease = await remoteCall<{
    host_id: string;
    runtime?: string;
    lease_id?: string;
    lease_released?: boolean;
    stdout: string;
  }>('remote_exec', {
    host: 'auto',
    runtime: 'windows',
    acquire_lease: true,
    cwd: 'C:\\Projects\\DemoApp',
    command: 'Write-Output ok',
  });
  assert.equal(winAfterRelease.host_id, 'win-nuc');
  assert.equal(winAfterRelease.runtime, 'windows');
  assert.equal(winAfterRelease.lease_id, 'lease-dual-track-1');
  assert.equal(winAfterRelease.lease_released, true);
  assert.equal(winAfterRelease.stdout, 'ps-ok\n');

  const finalFleetLog = fs.readFileSync(log, 'utf8');
  assert.match(finalFleetLog, /opl-fleet .*select --requires windows,wsl/);
  assert.match(finalFleetLog, /run-record .*--executed-on win-nuc --status completed .*--command-summary \[win\] Write-Output ok .*--cwd-label DemoApp/);
});

test('P0+P1+P2: accurate exit-124 vs worker timeout, SIGTERM grace, category defaults, idle_timeout_sec, auto_promote_to_job, and reaper diagnostics', async (t) => {
  const { root, remote, bin } = fixture(t);
  const bridgeState = process.env.OPL_BRIDGE_STATE_DIR!;
  mockLan(t, () => true);

  // 1. Category-aware default timeout budgets in remoteToolTimeout (while explicit timeout_sec wins)
  assert.equal(remoteToolTimeout('remote_exec', { command: 'uname -a' }), 50_000); // probe_diag: 30s + 20s
  assert.equal(remoteToolTimeout('remote_exec', { command: 'git status' }), 50_000); // git_sync: 30s + 20s
  assert.equal(remoteToolTimeout('remote_exec', { command: 'python3 verify.py' }), 110_000); // general: 90s + 20s
  assert.equal(remoteToolTimeout('remote_exec', { command: 'npm test' }), 140_000); // test: 120s + 20s
  assert.equal(remoteToolTimeout('remote_exec', { command: 'ffmpeg -i a.mp4 b.mp4' }), 200_000); // media_render: 180s + 20s
  assert.equal(remoteToolTimeout('remote_exec', { command: 'ffmpeg -i a.mp4 b.mp4', timeout_sec: 45 }), 65_000);

  // 2. Command exiting with status 124 on its own is NOT misclassified as timed_out
  const own124 = await remoteCall<{
    exit_code: number;
    timed_out: boolean;
    timeout_reason?: string;
    stderr: string;
  }>('remote_exec', {
    host: cloudId,
    command: 'printf "custom-subtool-124 token=sk-secret123456789\n" >&2; exit 124',
  });
  assert.equal(own124.exit_code, 124);
  assert.equal(own124.timed_out, false);
  assert.equal(own124.timeout_reason, undefined);
  let snap = readFleetHostBridgeSnapshot(bridgeState);
  assert.equal(snap.recent_dispatches[0].status, 'failed');
  assert.equal(snap.recent_dispatches[0].timeout_reason, undefined);
  assert.match(snap.recent_dispatches[0].failure_excerpt || '', /custom-subtool-124/);
  assert.doesNotMatch(snap.recent_dispatches[0].failure_excerpt || '', /sk-secret123456789/);

  // 3. Genuine exec_timeout sends SIGTERM grace before SIGKILL so trap cleanup runs
  const cleanupMarker = path.join(remote, 'sigterm-grace.marker');
  const graceTimeout = await remoteCall<{
    exit_code: number;
    timed_out: boolean;
    timeout_reason?: string;
  }>('remote_exec', {
    host: cloudId,
    timeout_sec: 1,
    command: `python3 -c 'import signal, sys, time, pathlib; signal.signal(signal.SIGTERM, lambda *_: (pathlib.Path(${JSON.stringify(cleanupMarker)}).write_text("cleaned"), sys.exit(0))); time.sleep(10)'`,
  });
  assert.equal(graceTimeout.timed_out, true);
  assert.equal(graceTimeout.timeout_reason, 'exec_timeout');
  assert.equal(graceTimeout.exit_code, 124);
  assert.equal(fs.readFileSync(cleanupMarker, 'utf8'), 'cleaned');
  snap = readFleetHostBridgeSnapshot(bridgeState);
  assert.equal(snap.recent_dispatches[0].status, 'timed_out');
  assert.equal(snap.recent_dispatches[0].timeout_reason, 'exec_timeout');

  // 4. idle_timeout_sec keeps streaming command alive past idle window, while silent hang fails fast as idle_timeout
  const activeStream = await remoteCall<{
    exit_code: number;
    timed_out: boolean;
    stdout: string;
  }>('remote_exec', {
    host: cloudId,
    timeout_sec: 10,
    idle_timeout_sec: 1,
    command: "python3 -c 'import sys, time\nfor i in range(4):\n sys.stdout.write(f\"tick-{i}\\n\"); sys.stdout.flush(); time.sleep(0.45)'",
  });
  assert.equal(activeStream.timed_out, false);
  assert.equal(activeStream.exit_code, 0);
  assert.match(activeStream.stdout, /tick-3/);

  const tIdle0 = Date.now();
  const silentHang = await remoteCall<{
    exit_code: number;
    timed_out: boolean;
    timeout_reason?: string;
  }>('remote_exec', {
    host: cloudId,
    timeout_sec: 15,
    idle_timeout_sec: 1,
    command: 'printf "stuck-after-init\n" >&2; sleep 15',
  });
  assert.equal(silentHang.timed_out, true);
  assert.equal(silentHang.timeout_reason, 'idle_timeout');
  assert.ok(Date.now() - tIdle0 < 5_000, 'idle_timeout should abort silent hang well before 15s wall timeout');
  snap = readFleetHostBridgeSnapshot(bridgeState);
  assert.equal(snap.recent_dispatches[0].status, 'timed_out');
  assert.equal(snap.recent_dispatches[0].timeout_reason, 'idle_timeout');
  assert.equal(snap.recent_dispatches[0].failure_excerpt, 'stuck-after-init');

  // 5. auto_promote_to_job: fast sync command finishes inline; longer command promotes seamlessly with lease retention
  const leaseFile = path.join(root, 'promote-lease.json');
  fs.writeFileSync(path.join(bin, 'opl-fleet'), [
    '#!/usr/bin/env python3',
    'import json, os, sys',
    'args = sys.argv[1:]',
    'lf = ' + JSON.stringify(leaseFile),
    'if "lease" in args and "acquire" in args:',
    '    node = args[args.index("acquire") + 1]',
    '    owner = args[args.index("--owner-task") + 1]',
    '    lease = {"node_id": node, "lease_id": "lease-promo-1", "generation": 1, "nonce": "b"*32, "owner_task": owner}',
    '    with open(lf, "w") as f: json.dump(lease, f)',
    '    print(json.dumps({"lease": lease}))',
    'elif "renew" in args:',
    '    lease = json.load(open(lf))',
    '    lease["generation"] += 1',
    '    with open(lf, "w") as f: json.dump(lease, f)',
    '    print(json.dumps({"lease": lease}))',
    'elif "lease" in args and "release" in args:',
    '    if os.path.exists(lf): os.remove(lf)',
    '    print("{}")',
    'elif "run-record" in args:',
    '    print("{}")',
  ].join('\n'), { mode: 0o700 });

  const fastSync = await remoteCall<{
    exit_code: number;
    promoted_to_job: boolean;
    stdout: string;
    lease_released?: boolean;
  }>('remote_exec', {
    host: fleetId,
    cwd: '~/workspace',
    auto_promote_to_job: true,
    promote_after_sec: 3,
    acquire_lease: true,
    argv: ['printf', '%s', 'fast-inline-ok'],
  });
  assert.equal(fastSync.promoted_to_job, false);
  assert.equal(fastSync.exit_code, 0);
  assert.equal(fastSync.stdout, 'fast-inline-ok');
  assert.equal(fastSync.lease_released, true);
  assert.equal(fs.existsSync(leaseFile), false);

  const promoted = await remoteCall<{
    status: string;
    promoted_to_job: boolean;
    job_id: string;
    timed_out: boolean;
    exit_code: number | null;
    lease_retained_by_job?: boolean;
    stdout: string;
  }>('remote_exec', {
    host: fleetId,
    cwd: '~/workspace',
    auto_promote_to_job: true,
    promote_after_sec: 1,
    acquire_lease: true,
    command: 'printf "stage-1\n"; sleep 1.6; printf "stage-2-done\n"',
  });
  assert.equal(promoted.status, 'promoted_to_job');
  assert.equal(promoted.promoted_to_job, true);
  assert.equal(promoted.timed_out, false);
  assert.equal(promoted.exit_code, null);
  assert.equal(promoted.lease_retained_by_job, true);
  assert.equal(fs.existsSync(leaseFile), true, 'promoted background job must retain Fleet lease');

  snap = readFleetHostBridgeSnapshot(bridgeState);
  assert.equal(snap.remote_running_jobs, 1);
  assert.equal(snap.recent_dispatches[0].run_id, `rc-job-${promoted.job_id}`);
  assert.equal(snap.recent_dispatches[0].status, 'started');
  assert.equal(snap.recent_dispatches[0].promoted_job_id, promoted.job_id);
  assert.equal(snap.recent_dispatches.some((d) => d.run_id.startsWith('rc-exec-') && d.status === 'started'), false);

  let reapedCount = 0;
  const reapDeadline = Date.now() + 4500;
  while (reapedCount === 0 && Date.now() < reapDeadline) {
    await delay(100);
    reapedCount = await reapInflightRemoteJobsOnce(bridgeState);
  }
  assert.equal(reapedCount, 1);
  assert.equal(fs.existsSync(leaseFile), false, 'reaper must release lease after promoted job completes');
  snap = readFleetHostBridgeSnapshot(bridgeState);
  assert.equal(snap.remote_running_jobs, 0);
  assert.equal(snap.recent_dispatches.find((d) => d.run_id === `rc-job-${promoted.job_id}`)?.status, 'completed');

  // 6. remote_job_start optional timeout_sec + reaper closeout of timed-out and missing jobs
  const timedBgJob = await remoteCall<{ job_id: string }>('remote_job_start', {
    host: cloudId,
    timeout_sec: 1,
    command: 'printf "bg-stuck-step\n" >&2; sleep 10',
  });
  let timedBgReaped = 0;
  const bgDeadline = Date.now() + 4500;
  while (timedBgReaped === 0 && Date.now() < bgDeadline) {
    await delay(100);
    timedBgReaped = await reapInflightRemoteJobsOnce(bridgeState);
  }
  assert.equal(timedBgReaped, 1);
  snap = readFleetHostBridgeSnapshot(bridgeState);
  const bgRec = snap.recent_dispatches.find((d) => d.run_id === `rc-job-${timedBgJob.job_id}`);
  assert.equal(bgRec?.status, 'timed_out');
  assert.equal(bgRec?.timeout_reason, 'exec_timeout');
  assert.equal(bgRec?.failure_excerpt, 'bg-stuck-step');

  // Missing job directory on target host closes out as unknown instead of staying stuck
  const missingJobId = '1700000000000-deadbeefdeadbeef';
  registerInflightRemoteJob(
    {
      job_id: missingJobId,
      run_id: `rc-job-${missingJobId}`,
      kind: 'job',
      host_id: cloudId,
      started_at: new Date().toISOString(),
      summary: 'vanished-job',
    },
    bridgeState,
  );
  const missingReaped = await reapInflightRemoteJobsOnce(bridgeState);
  assert.equal(missingReaped, 1);
  snap = readFleetHostBridgeSnapshot(bridgeState);
  assert.equal(snap.remote_running_jobs, 0);
  const vanishedRec = snap.recent_dispatches.find((d) => d.run_id === `rc-job-${missingJobId}`);
  assert.equal(vanishedRec?.status, 'unknown');
  assert.match(vanishedRec?.failure_excerpt || '', /清理/);
});

test('native quota extractors, Safari cookie parser, and refreshFuelQuotaCacheOnce work without codexbar', async (t) => {
  // 1. extractAntigravityQuotaSidecar handles both RetrieveUserQuotaSummary & `agy usage --json`
  const fromHub = extractAntigravityQuotaSidecar(
    {
      response: {
        groups: [
          {
            displayName: 'Gemini Models',
            buckets: [
              { bucketId: 'gemini-weekly', window: 'weekly', remainingFraction: 0.72, resetTime: '2026-12-13T00:07:41Z' },
              { bucketId: 'gemini-5h', window: '5h', remainingFraction: 0.84, resetTime: '2026-12-07T11:07:41Z' },
            ],
          },
        ],
      },
    },
    '2026-12-07T08:00:00Z',
  );
  assert.ok(fromHub);
  assert.equal(fromHub.provider, 'antigravity');
  assert.ok(Math.abs((fromHub.primary as { usedPercent: number }).usedPercent - 16) < 0.01);
  assert.ok(Math.abs((fromHub.secondary as { usedPercent: number }).usedPercent - 28) < 0.01);

  const fromAgyCli = extractAntigravityQuotaSidecar(
    {
      command: {
        name: 'usage',
        data: {
          groups: [
            {
              name: 'Gemini Models',
              buckets: [
                { id: 'gemini-weekly', window: 'weekly', remaining_fraction: 0.65, reset_time: '2026-12-13T00:07:41Z' },
                { id: 'gemini-5h', window: '5h', remaining_fraction: 0.9, reset_time: '2026-12-07T11:07:41Z' },
              ],
            },
          ],
        },
      },
    },
    '2026-12-07T08:00:00Z',
  );
  assert.ok(fromAgyCli);
  assert.ok(Math.abs((fromAgyCli.primary as { usedPercent: number }).usedPercent - 10) < 0.01);
  assert.ok(Math.abs((fromAgyCli.secondary as { usedPercent: number }).usedPercent - 35) < 0.01);

  // 2. extractCodexOAuthQuotaSidecar converts wham/usage payload cleanly
  const fromCodex = extractCodexOAuthQuotaSidecar(
    {
      plan_type: 'plus',
      rate_limit: {
        primary_window: { used_percent: 12, limit_window_seconds: 18000, reset_at: 1796650724 },
        secondary_window: { used_percent: 34, limit_window_seconds: 604800, reset_after_seconds: 3600 },
      },
    },
    '2026-12-07T08:00:00Z',
  );
  assert.ok(fromCodex);
  assert.equal(fromCodex.provider, 'codex');
  assert.equal(fromCodex.planType, 'plus');
  assert.equal((fromCodex.primary as { windowMinutes: number }).windowMinutes, 300);
  assert.equal((fromCodex.primary as { usedPercent: number }).usedPercent, 12);
  assert.equal((fromCodex.secondary as { windowMinutes: number }).windowMinutes, 10_080);
  assert.equal((fromCodex.secondary as { usedPercent: number }).usedPercent, 34);

  // 3. parseSafariBinaryCookiesForDomains filters target domains, path, expiry & picks newest creationDate
  const MAC_EPOCH_OFFSET_SEC = 978_307_200;
  const fixedNowUnix = 1_796_632_000;
  const buildCookieRecord = (
    domain: string,
    name: string,
    value: string,
    opts?: { cookiePath?: string; expUnix?: number; createdUnix?: number },
  ): Buffer => {
    const header = Buffer.alloc(56);
    header.writeUInt32LE(0, 8);
    if (opts?.expUnix !== undefined) {
      header.writeDoubleLE(opts.expUnix - MAC_EPOCH_OFFSET_SEC, 40);
    }
    if (opts?.createdUnix !== undefined) {
      header.writeDoubleLE(opts.createdUnix - MAC_EPOCH_OFFSET_SEC, 48);
    }
    const domainBuf = Buffer.from(`${domain}\0`, 'utf8');
    const nameBuf = Buffer.from(`${name}\0`, 'utf8');
    const pathBuf = Buffer.from(`${opts?.cookiePath ?? '/'}\0`, 'utf8');
    const valueBuf = Buffer.from(`${value}\0`, 'utf8');
    const urlOff = 56;
    const nameOff = urlOff + domainBuf.length;
    const pathOff = nameOff + nameBuf.length;
    const valOff = pathOff + pathBuf.length;
    const totalSize = valOff + valueBuf.length;
    header.writeUInt32LE(totalSize, 0);
    header.writeUInt32LE(urlOff, 16);
    header.writeUInt32LE(nameOff, 20);
    header.writeUInt32LE(pathOff, 24);
    header.writeUInt32LE(valOff, 28);
    return Buffer.concat([header, domainBuf, nameBuf, pathBuf, valueBuf]);
  };
  const buildPage = (records: Buffer[]): Buffer => {
    const hdr = Buffer.alloc(8 + records.length * 4);
    hdr.writeUInt32BE(0x00000100, 0);
    hdr.writeUInt32LE(records.length, 4);
    let offset = hdr.length;
    for (let i = 0; i < records.length; i += 1) {
      hdr.writeUInt32LE(offset, 8 + i * 4);
      offset += records[i].length;
    }
    return Buffer.concat([hdr, ...records, Buffer.alloc(4)]);
  };
  const page = buildPage([
    buildCookieRecord('.google.com', 'SID', 'sid-old', { expUnix: fixedNowUnix + 3600, createdUnix: fixedNowUnix - 200 }),
    buildCookieRecord('.google.com', 'SID', 'sid-val', { expUnix: fixedNowUnix + 3600, createdUnix: fixedNowUnix - 50 }),
    buildCookieRecord('.google.com', 'SID', 'sid-expired', { expUnix: fixedNowUnix - 10, createdUnix: fixedNowUnix + 100 }),
    buildCookieRecord('.google.com', 'SID', 'sid-accounts', { cookiePath: '/accounts', expUnix: fixedNowUnix + 3600, createdUnix: fixedNowUnix + 200 }),
    buildCookieRecord('accounts.google.com', 'SID', 'sid-foreign-accounts', { expUnix: fixedNowUnix + 3600, createdUnix: fixedNowUnix + 300 }),
    buildCookieRecord('mail.google.com', 'OSID', 'osid-mail', { expUnix: fixedNowUnix + 3600, createdUnix: fixedNowUnix + 300 }),
    buildCookieRecord('console.cloud.google.com', '__Secure-1PSID', 'psid-console', { expUnix: fixedNowUnix + 3600, createdUnix: fixedNowUnix + 300 }),
    buildCookieRecord('gemini.google.com', '__Secure-1PSID', 'psid-val', { cookiePath: '/usage' }),
    buildCookieRecord('.example.com', 'TRACKING', 'nope'),
  ]);
  const binaryCookies = Buffer.concat([
    Buffer.from('cook', 'ascii'),
    (() => {
      const meta = Buffer.alloc(8);
      meta.writeUInt32BE(1, 0);
      meta.writeUInt32BE(page.length, 4);
      return meta;
    })(),
    page,
  ]);
  assert.equal(
    parseSafariBinaryCookiesForDomains(binaryCookies, ['google.com', 'gemini.google.com'], fixedNowUnix),
    'SID=sid-val; __Secure-1PSID=psid-val',
  );
  assert.equal(parseSafariBinaryCookiesForDomains(binaryCookies, ['unmatched.org'], fixedNowUnix), null);

  // 4. refreshFuelQuotaCacheOnce succeeds without `codexbar` using `~/.local/bin/agy` mock
  const tmpHome = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-fuel-native-'));
  t.after(() => fs.rmSync(tmpHome, { recursive: true, force: true }));
  const localBin = path.join(tmpHome, '.local/bin');
  fs.mkdirSync(localBin, { recursive: true });
  const mockAgy = path.join(localBin, 'agy');
  fs.writeFileSync(
    mockAgy,
    `#!/bin/sh
if [ "$1" = "usage" ] && [ "$2" = "--json" ]; then
  printf '%s' '{"command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.8,"reset_time":"2026-12-07T11:07:41Z"},{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.7,"reset_time":"2026-12-13T00:07:41Z"}]}]}}}'
  exit 0
fi
exit 1
`,
    { mode: 0o755 },
  );

  const ok = await refreshFuelQuotaCacheOnce(tmpHome);
  assert.equal(ok, true);
  const sidecarPath = path.join(tmpHome, '.local/state/opl-fleet/fuel-plugins/antigravity.json');
  assert.equal(fs.existsSync(sidecarPath), true);
  assert.equal(fs.statSync(sidecarPath).mode & 0o777, 0o600);
  const written = JSON.parse(fs.readFileSync(sidecarPath, 'utf8'));
  assert.equal(written.provider, 'antigravity');
  assert.ok(Math.abs(written.primary.usedPercent - 20) < 0.01);
  assert.ok(Math.abs(written.secondary.usedPercent - 30) < 0.01);

  // 5. parseGeminiWebGraphQLResponse handles )]}' JSON array, poolType, retry_next_account (7/16), and signed_out
  const gqlOkBody = `)]}'\n${JSON.stringify([
    {
      data: {
        viewer: {
          rpcs: {
            getUsageInfo: {
              subscriptionTier: 'TIER1',
              pools: [
                { poolType: 'GXU_FIVE_HOURLY', percentageUsed: 0.24, gxu: { windowRefreshesAt: '2026-12-07T11:00:00Z' } },
                { poolType: 'GXU_WEEKLY', percentageUsed: 0.54, gxu: { windowRefreshesAt: '2026-12-13T00:00:00Z' } },
              ],
            },
          },
        },
      },
    },
  ])}`;
  const parsedOk = parseGeminiWebGraphQLResponse(gqlOkBody, '2026-12-07T09:00:00Z');
  assert.equal(parsedOk.status, 'ok');
  if (parsedOk.status === 'ok') {
    assert.equal(parsedOk.payload.provider, 'gemini_app');
    assert.ok(Math.abs((parsedOk.payload.primary as { usedPercent: number }).usedPercent - 24) < 0.01);
    assert.ok(Math.abs((parsedOk.payload.secondary as { usedPercent: number }).usedPercent - 54) < 0.01);
  }

  const gqlRetryBody = `)]}'\n${JSON.stringify([
    {
      data: { viewer: { rpcs: { getUsageInfo: null } } },
      errors: [{ path: ['viewer', 'rpcs', 'getUsageInfo'], extensions: { status: { code: 7 } } }],
    },
  ])}`;
  assert.equal(parseGeminiWebGraphQLResponse(gqlRetryBody).status, 'retry_next_account');

  const gqlSignedOutBody = `)]}'\n${JSON.stringify([{ data: { viewer: null } }])}`;
  assert.equal(parseGeminiWebGraphQLResponse(gqlSignedOutBody).status, 'signed_out');
});

test('Gemini Web GraphQL v2 signature, includeUsageLimits, @defer chunks, expired cache eviction, and sync-gemini-app-quota.py parity', () => {
  assert.equal(
    GEMINI_WEB_GRAPHQL_QUERY_SIGNATURE,
    '2/5lDNmBrHIZkSoin7wYb4bP/STTnKMgWgTsrorauoKeg=',
  );
  assert.equal(GEMINI_WEB_GRAPHQL_VARIABLES.includeUsageLimits, true);

  // 1. New inline `viewer.if_can_see_usage_limits.rpcs.getUsageInfo` + duplicated `if_extra_usage_enabled` pools
  const inlineV2Body = JSON.stringify([
    {
      data: {
        viewer: {
          if_can_see_usage_limits: {
            rpcs: {
              getUsageInfo: {
                subscriptionTier: 'TIER1',
                pools: [
                  { poolType: 'GXU_FIVE_HOURLY', percentageUsed: 0.18, gxu: { windowRefreshesAt: '2026-12-10T04:00:00Z' } },
                  { poolType: 'GXU_WEEKLY', percentageUsed: 0.41, gxu: { windowRefreshesAt: '2026-12-15T00:00:00Z' } },
                ],
              },
            },
            if_extra_usage_enabled: {
              __typename: 'Viewer',
              rpcs: {
                getUsageInfo: {
                  subscriptionTier: 'TIER1',
                  pools: [
                    { poolType: 'GXU_FIVE_HOURLY', percentageUsed: 0.18, gxu: { windowRefreshesAt: '2026-12-10T04:00:00Z' } },
                    { poolType: 'GXU_WEEKLY', percentageUsed: 0.41, gxu: { windowRefreshesAt: '2026-12-15T00:00:00Z' } },
                  ],
                },
              },
            },
          },
        },
      },
      path: [],
    },
  ]);
  const parsedInlineV2 = parseGeminiWebGraphQLResponse(inlineV2Body, '2026-12-10T00:00:00Z');
  assert.equal(parsedInlineV2.status, 'ok');
  if (parsedInlineV2.status === 'ok') {
    assert.equal((parsedInlineV2.payload.pools as unknown[]).length, 2);
    assert.ok(Math.abs((parsedInlineV2.payload.primary as { usedPercent: number }).usedPercent - 18) < 0.01);
    assert.ok(Math.abs((parsedInlineV2.payload.secondary as { usedPercent: number }).usedPercent - 41) < 0.01);
  }

  // 2. `@defer` chunked response (root chunk + deferred ViewerRpcs chunk + standard `incremental` chunk)
  const deferredBody = `)]}'\n${JSON.stringify([
    {
      data: {
        viewer: {
          if_can_see_usage_limits: {
            rpcs: { id: 'ViewerRpcs__viewer_rpcs_v1' },
          },
        },
      },
      path: [],
    },
    {
      data: {
        __typename: 'ViewerRpcs',
        getUsageInfo: {
          subscriptionTier: 'TIER1',
          pools: [
            { poolType: 'GXU_FIVE_HOURLY', percentageUsed: 0.32, gxu: { windowRefreshesAt: '2026-12-10T05:00:00Z' } },
          ],
        },
      },
      path: [
        'viewer',
        'if_can_see_usage_limits',
        'rpcs',
        '__defer__:0:UsagePage_usageLimitsViewer$defer$UsageLimitsSection_rpcs',
      ],
    },
    {
      incremental: [
        {
          data: {
            pools: [
              { poolType: 'GXU_WEEKLY', percentageUsed: 0.63, gxu: { windowRefreshesAt: '2026-12-16T00:00:00Z' } },
            ],
          },
          path: ['viewer', 'if_can_see_usage_limits', 'rpcs', 'getUsageInfo', '__defer__:1:pools'],
        },
      ],
      hasNext: false,
    },
  ])}`;
  const parsedDeferred = parseGeminiWebGraphQLResponse(deferredBody, '2026-12-10T00:00:00Z');
  assert.equal(parsedDeferred.status, 'ok');
  if (parsedDeferred.status === 'ok') {
    assert.ok(Math.abs((parsedDeferred.payload.primary as { usedPercent: number }).usedPercent - 32) < 0.01);
    assert.ok(Math.abs((parsedDeferred.payload.secondary as { usedPercent: number }).usedPercent - 63) < 0.01);
  }

  // 3. New error path & Dasher `if_can_see_usage_limits: null` trigger `retry_next_account`
  const v2PermDeniedBody = JSON.stringify([
    {
      data: {
        viewer: {
          if_can_see_usage_limits: {
            rpcs: { getUsageInfo: null },
            if_extra_usage_enabled: { rpcs: { getUsageInfo: null } },
          },
        },
      },
      errors: [
        {
          path: ['viewer', 'if_can_see_usage_limits', 'rpcs', 'getUsageInfo'],
          extensions: { status: { code: 7 } },
        },
        {
          path: ['viewer', 'if_can_see_usage_limits', 'if_extra_usage_enabled', 'rpcs', 'getUsageInfo'],
          extensions: { status: { code: 7 } },
        },
      ],
      path: [],
    },
  ]);
  assert.equal(parseGeminiWebGraphQLResponse(v2PermDeniedBody).status, 'retry_next_account');

  const dasherNullLimitsBody = JSON.stringify([
    { data: { viewer: { if_can_see_usage_limits: null } }, path: [] },
  ]);
  assert.equal(parseGeminiWebGraphQLResponse(dasherNullLimitsBody).status, 'retry_next_account');

  // 4. mergeFuelQuotaEntries drops prior entries whose windows have ALL expired or whose updatedAt is stale
  const nowMs = Date.parse('2026-12-10T00:00:00Z');
  const expiredGeminiPrev = [
    {
      provider: 'gemini',
      source: 'Gemini app',
      usage: {
        updatedAt: '2026-12-07T04:46:51Z',
        primary: { windowMinutes: 300, usedPercent: 24, resetsAt: '2026-12-07T08:36:39Z' },
        secondary: { windowMinutes: 10080, usedPercent: 54.73, resetsAt: '2026-12-08T18:36:39Z' },
      },
    },
  ];
  const mergedAfterExpiry = mergeFuelQuotaEntries(
    [{ provider: 'codex', source: 'oauth', primary: { usedPercent: 3 } }],
    expiredGeminiPrev,
    true,
    nowMs,
  );
  assert.deepEqual(mergedAfterExpiry.map((e) => e.provider), ['codex']);

  // 5. sync-gemini-app-quota.py parity (v2 signature, includeUsageLimits, @defer, /u/0 -> /u/1 retry & legacy compat)
  const pyScript = path.resolve(repo, '..', 'pulse-fuel', 'scripts', 'sync-gemini-app-quota.py');
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-py-gemini-sync-'));
  try {
    const headerFile = path.join(tmpDir, 'header.txt');
    const outDir = path.join(tmpDir, 'fuel-plugins');
    fs.writeFileSync(headerFile, 'SID=sid-test; __Secure-1PSID=psid-test', { mode: 0o600 });

    const pyTest = spawnSync(
      'python3',
      [
        '-c',
        [
          'import importlib.util, io, json, os, urllib.parse, urllib.request',
          `spec = importlib.util.spec_from_file_location("sync_mod", ${JSON.stringify(pyScript)})`,
          'mod = importlib.util.module_from_spec(spec)',
          'spec.loader.exec_module(mod)',
          'assert mod.QUERY_ID == "2/5lDNmBrHIZkSoin7wYb4bP/STTnKMgWgTsrorauoKeg="',
          'assert mod.VARIABLES.get("includeUsageLimits") is True',
          '# Legacy format compatibility',
          'st_leg, pay_leg = mod.parse_gemini_graphql_response(")]}' + "'" + '\\n" + json.dumps([{"data":{"viewer":{"rpcs":{"getUsageInfo":{"pools":[{"poolType":"GXU_FIVE_HOURLY","percentageUsed":0.25,"gxu":{"windowRefreshesAt":"2026-12-10T05:00:00Z"}}]}}}}}]), "2026-12-10T00:00:00Z")',
          'assert st_leg == "ok" and abs(pay_leg["primary"]["usedPercent"] - 25.0) < 0.01',
          '# Mock opener verifying /u/0 retry -> /u/1 @defer success',
          'seen_urls = []',
          'class FakeResp:',
          '    def __init__(self, body): self.status = 200; self._b = body.encode("utf-8")',
          '    def read(self): return self._b',
          '    def __enter__(self): return self',
          '    def __exit__(self, *a): return False',
          'class FakeOpener:',
          '    def open(self, req, timeout=8):',
          '        seen_urls.append(req.full_url)',
          '        parsed_u = urllib.parse.urlparse(req.full_url)',
          '        qs = urllib.parse.parse_qs(parsed_u.query)',
          '        assert qs["query_signature"][0] == mod.QUERY_ID',
          '        assert json.loads(qs["variables"][0])["includeUsageLimits"] is True',
          '        if "/u/1/" not in parsed_u.path:',
          `            return FakeResp(${JSON.stringify(v2PermDeniedBody)})`,
          `        return FakeResp(${JSON.stringify(deferredBody)})`,
          'urllib.request.build_opener = lambda *a: FakeOpener()',
          'assert mod.main() == 0',
          'assert len(seen_urls) == 2 and "/u/1/" in seen_urls[1]',
        ].join('\n'),
      ],
      {
        env: {
          ...process.env,
          OPL_GEMINI_APP_HEADER_FILE: headerFile,
          OPL_FLEET_FUEL_PLUGIN_DIR: outDir,
        },
        encoding: 'utf8',
      },
    );
    assert.equal(pyTest.status, 0, pyTest.stderr || pyTest.stdout);
    const pySidecar = path.join(outDir, 'gemini_app.json');
    assert.equal(fs.existsSync(pySidecar), true);
    assert.equal(fs.statSync(pySidecar).mode & 0o777, 0o600);
    const pyWritten = JSON.parse(fs.readFileSync(pySidecar, 'utf8'));
    assert.equal(pyWritten.provider, 'gemini_app');
    assert.ok(Math.abs(pyWritten.primary.usedPercent - 32) < 0.01);
    assert.ok(Math.abs(pyWritten.secondary.usedPercent - 63) < 0.01);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('host=auto with allow_wake=true scales out to wake offline secondary CUDA host when online primary holds gpu-exclusive', async (t) => {
  resetWakeGuardForTests();
  t.after(resetWakeGuardForTests);
  const { bin } = fixture(t);
  const secondId = 'nuc-3090';
  const secondIp = '192.0.2.35';
  const pointer = process.env.OPL_FLOW_INSTANCE_POINTER!;
  const instanceRoot = JSON.parse(fs.readFileSync(pointer, 'utf8')).path as string;
  const nodesPath = path.join(instanceRoot, 'fleet', 'nodes.json');
  const nodesJson = JSON.parse(fs.readFileSync(nodesPath, 'utf8'));
  nodesJson.nodes[fleetId].labels = ['linux', 'gpu', 'cuda'];
  nodesJson.nodes[fleetId].scheduling = {
    site: 'home',
    network_tier: 'lan',
    preferred_for: ['gpu'],
    priority: 850,
    max_slots: 4,
    exclusive_tags: ['gpu-exclusive'],
  };
  nodesJson.nodes[secondId] = {
    approved: true,
    display_name: 'RTX 3090 NUC',
    availability_policy: 'on_demand',
    labels: ['linux', 'gpu', 'cuda'],
    scheduling: {
      site: 'home',
      network_tier: 'lan',
      preferred_for: ['gpu'],
      priority: 550,
      max_slots: 2,
      exclusive_tags: ['gpu-exclusive'],
    },
  };
  fs.writeFileSync(nodesPath, JSON.stringify(nodesJson), { mode: 0o600 });

  const routesPath = process.env.OPL_FLEET_ROUTES_PATH!;
  const routesJson = JSON.parse(fs.readFileSync(routesPath, 'utf8'));
  routesJson.routes[fleetId].power_control.wake_timeout_seconds = 30;
  routesJson.routes[secondId] = {
    ssh: 'nuc-default',
    lan_host: secondIp,
    lan_ssh: 'nuc-lan',
    tailscale_host: 'nuc-tail',
    power_control: {
      kind: 'wol',
      lan_probe_port: 2222,
      mac: '02:00:00:00:00:ac',
      broadcast: '192.0.2.255',
      wake_timeout_seconds: 30,
      sleep_command: 'fixture',
    },
  };
  fs.writeFileSync(routesPath, JSON.stringify(routesJson), { mode: 0o600 });

  let wsOnline = false;
  let nucOnline = false;
  t.mock.method(net, 'createConnection', (options: net.NetConnectOpts) => {
    const targetHost = typeof options === 'object' && 'host' in options ? options.host : '';
    const socket = Object.assign(new EventEmitter(), { destroy() {} });
    const online = targetHost === address ? wsOnline : targetHost === secondIp ? nucOnline : false;
    queueMicrotask(() => (online ? socket.emit('connect') : socket.emit('error', new Error('offline'))));
    return socket;
  });

  fs.writeFileSync(
    path.join(bin, 'ssh'),
    [
      '#!/bin/sh',
      'set -eu',
      'shift $(( $# - 2 ))',
      'alias="$1"',
      'cmd="$2"',
      'if [ "$cmd" = "true" ]; then',
      '  case "$alias" in',
      '    lan-route|default-route) grep -q "^allow-ws-ssh$" "$OPL_TEST_REMOTE_LOG" || exit 255 ;;',
      '    nuc-lan|nuc-default) grep -q "^allow-nuc-ssh$" "$OPL_TEST_REMOTE_LOG" || exit 255 ;;',
      '    *) exit 255 ;;',
      '  esac',
      'fi',
      'printf "ssh %s\\n" "$alias" >> "$OPL_TEST_REMOTE_LOG"',
      'cd "$OPL_TEST_REMOTE_HOME"',
      'exec /usr/bin/env HOME="$OPL_TEST_REMOTE_HOME" /bin/sh -c "$cmd"',
    ].join('\n'),
    { mode: 0o700 },
  );

  const leaseStatePath = path.join(instanceRoot, 'active-leases.json');
  fs.writeFileSync(leaseStatePath, '{}', { mode: 0o600 });
  fs.writeFileSync(
    path.join(bin, 'opl-fleet'),
    [
      '#!/usr/bin/env python3',
      'import json, os, sys',
      'args = sys.argv[1:]',
      'lp = ' + JSON.stringify(leaseStatePath),
      'leases = json.load(open(lp)) if os.path.exists(lp) else {}',
      'if "power" in args:',
      '    idx = args.index("power")',
      '    action, node = args[idx + 1], args[idx + 2]',
      '    if action == "wake":',
      '        with open(os.environ["OPL_TEST_REMOTE_LOG"], "a", encoding="utf-8") as out:',
      '            out.write(f"fleet wake {node}\\n")',
      '            if node == "workstation": out.write("allow-ws-ssh\\n")',
      '            if node == "nuc-3090": out.write("allow-nuc-ssh\\n")',
      '        print(json.dumps({"ok": True, "node_id": node}))',
      '        sys.exit(0)',
      'if "select" in args:',
      '    print(json.dumps({"nodes": [',
      '        {"node_id": "workstation", "selection_status": "online", "score": 850, "network_tier": "lan", "site": "home"},',
      '        {"node_id": "nuc-3090", "selection_status": "wakeable", "score": 550, "network_tier": "lan", "site": "home"},',
      '    ]}))',
      '    sys.exit(0)',
      'if "lease" in args and "acquire" in args:',
      '    node = args[args.index("acquire") + 1]',
      '    owner = args[args.index("--owner-task") + 1]',
      '    if node in leases:',
      '        sys.stderr.write(f"exclusive_tag_conflict: gpu-exclusive held on {node}\\n")',
      '        sys.exit(1)',
      '    rec = {"node_id": node, "lease_id": f"lease-{node}", "generation": 1, "nonce": "c"*32, "owner_task": owner}',
      '    leases[node] = rec',
      '    json.dump(leases, open(lp, "w"))',
      '    print(json.dumps({"lease": rec}))',
      '    sys.exit(0)',
      'if "lease" in args and "release" in args:',
      '    node = args[args.index("release") + 1]',
      '    leases.pop(node, None)',
      '    json.dump(leases, open(lp, "w"))',
      '    print("{}")',
      '    sys.exit(0)',
      'if "run-record" in args:',
      '    print("{}")',
      '    sys.exit(0)',
      'sys.exit(98)',
    ].join('\n'),
    { mode: 0o700 },
  );

  // Job 1 wakes primary workstation (4090) and holds gpu-exclusive
  setTimeout(() => {
    wsOnline = true;
  }, 50);
  const job1 = await remoteCall<{
    host_id: string;
    job_id: string;
    lease_id?: string;
    selection?: { woken?: boolean };
  }>('remote_job_start', {
    host: 'auto',
    gpu_api: 'cuda',
    allow_wake: true,
    wake_wait_sec: 5,
    slots: 1,
    exclusive_tags: ['gpu-exclusive'],
    command: 'sleep 2',
  });
  assert.equal(job1.host_id, fleetId);
  assert.equal(job1.selection?.woken, true);
  assert.equal(job1.lease_id, 'lease-workstation');

  // Job 2 arrives while workstation is online + recently woken + saturated on gpu-exclusive:
  // must automatically scale out, wake offline nuc-3090, and acquire lease-nuc-3090!
  setTimeout(() => {
    nucOnline = true;
  }, 50);
  const job2 = await remoteCall<{
    host_id: string;
    job_id: string;
    lease_id?: string;
    selection?: { woken?: boolean };
  }>('remote_job_start', {
    host: 'auto',
    gpu_api: 'cuda',
    allow_wake: true,
    wake_wait_sec: 5,
    slots: 1,
    exclusive_tags: ['gpu-exclusive'],
    command: 'printf "nuc-3090-scaled-out\\n"',
  });
  assert.equal(job2.host_id, secondId);
  assert.equal(job2.selection?.woken, true);
  assert.equal(job2.lease_id, 'lease-nuc-3090');

  await remoteCall('remote_job_kill', { host: fleetId, job_id: job1.job_id });
  await remoteCall('remote_job_kill', { host: secondId, job_id: job2.job_id });
});

test('refreshFuelQuotaCacheOnce invalidates Gemini App backoff on cookie mtime update and supports force refresh', async (t) => {
  resetGeminiAppBackoffForTests();
  const tmpHome = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-gemini-refresh-'));
  const cfgDir = path.join(tmpHome, '.config/opl-fleet');
  fs.mkdirSync(cfgDir, { recursive: true });
  const headerFile = path.join(cfgDir, 'gemini-app-header.txt');
  fs.writeFileSync(headerFile, 'SID=expired-session; __Secure-1PSID=expired-psid\n', 'utf8');
  const t0 = new Date('2026-12-26T05:00:00Z');
  fs.utimesSync(headerFile, t0, t0);

  const prevFetch = globalThis.fetch;
  const prevHeaderEnv = process.env.OPL_GEMINI_APP_HEADER_FILE;
  delete process.env.OPL_GEMINI_APP_HEADER_FILE;

  let geminiFetchCalls = 0;
  let mode: 'signed_out' | 'ok_initial' | 'ok_forced' = 'signed_out';
  const resets5h = new Date(Date.now() + 3 * 3600_000).toISOString();
  const resets7d = new Date(Date.now() + 5 * 86_400_000).toISOString();

  globalThis.fetch = (async (input: string | URL | Request) => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.toString() : input.url;
    if (!url.includes('GEMINI_WEB_GRAPHQL')) {
      return new Response('not found', { status: 404 });
    }
    geminiFetchCalls += 1;
    if (mode === 'signed_out') {
      return new Response(JSON.stringify([{ data: { viewer: null }, path: [] }]), {
        status: 200,
        headers: { 'content-type': 'application/json' },
      });
    }
    const used5h = mode === 'ok_forced' ? 0.12 : 0.25;
    const used7d = mode === 'ok_forced' ? 0.34 : 0.22;
    return new Response(
      JSON.stringify([
        {
          data: {
            viewer: {
              if_can_see_usage_limits: {
                rpcs: {
                  getUsageInfo: {
                    pools: [
                      {
                        poolType: 'GXU_FIVE_HOURLY',
                        percentageUsed: used5h,
                        gxu: { windowRefreshesAt: resets5h },
                      },
                      {
                        poolType: 'GXU_WEEKLY',
                        percentageUsed: used7d,
                        gxu: { windowRefreshesAt: resets7d },
                      },
                    ],
                  },
                },
              },
            },
          },
          path: [],
        },
      ]),
      {
        status: 200,
        headers: { 'content-type': 'application/json' },
      },
    );
  }) as typeof globalThis.fetch;

  t.after(() => {
    globalThis.fetch = prevFetch;
    if (prevHeaderEnv === undefined) {
      delete process.env.OPL_GEMINI_APP_HEADER_FILE;
    } else {
      process.env.OPL_GEMINI_APP_HEADER_FILE = prevHeaderEnv;
    }
    resetGeminiAppBackoffForTests();
    fs.rmSync(tmpHome, { recursive: true, force: true });
  });

  // 1. Expired cookie enters backoff; immediate retry with unchanged mtime skips network
  await refreshFuelQuotaCacheOnce(tmpHome);
  assert.equal(geminiFetchCalls, 1);
  const sidecarPath = path.join(tmpHome, '.local/state/opl-fleet/fuel-plugins/gemini_app.json');
  assert.equal(fs.existsSync(sidecarPath), false);

  await refreshFuelQuotaCacheOnce(tmpHome);
  assert.equal(geminiFetchCalls, 1);

  // 2. Updating cookie file mtime/size immediately breaks backoff without waiting 5 minutes
  mode = 'ok_initial';
  fs.writeFileSync(
    headerFile,
    'SID=fresh-session; __Secure-1PSID=fresh-psid; __Secure-1PSIDTS=fresh-ts\n',
    'utf8',
  );
  const t1 = new Date('2026-12-26T05:01:00Z');
  fs.utimesSync(headerFile, t1, t1);

  const refreshedAfterLogin = await refreshFuelQuotaCacheOnce(tmpHome);
  assert.equal(refreshedAfterLogin, true);
  assert.equal(geminiFetchCalls, 2);
  assert.equal(fs.existsSync(sidecarPath), true);
  const initialSidecar = JSON.parse(fs.readFileSync(sidecarPath, 'utf8'));
  assert.ok(Math.abs(initialSidecar.primary.usedPercent - 25) < 0.01);

  // 3. Routine poll within 150s fresh window skips network, while { force: true } re-fetches immediately
  mode = 'ok_forced';
  await refreshFuelQuotaCacheOnce(tmpHome);
  assert.equal(geminiFetchCalls, 2);

  const forcedOk = await refreshFuelQuotaCacheOnce(tmpHome, { force: true });
  assert.equal(forcedOk, true);
  assert.equal(geminiFetchCalls, 3);
  const forcedSidecar = JSON.parse(fs.readFileSync(sidecarPath, 'utf8'));
  assert.ok(Math.abs(forcedSidecar.primary.usedPercent - 12) < 0.01);
  assert.ok(Math.abs(forcedSidecar.secondary.usedPercent - 34) < 0.01);
});
