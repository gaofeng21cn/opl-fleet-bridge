import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { executeRemoteComputeTool, resetWakeGuardForTests } from '../src/remote-compute.ts';

const testDir = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(testDir, '../../..');
const nativeTargetDir = path.join(repoRoot, 'native/fleet-core/target/release');
const hostExecBin = path.join(nativeTargetDir, 'opl-host-exec');
const remoteWorkerBin = path.join(nativeTargetDir, 'opl-remote-worker');
const runtimeBootstrapBin = path.join(nativeTargetDir, 'opl-runtime-bootstrap');

test('native Rust binaries opl-host-exec, opl-remote-worker, and opl-runtime-bootstrap exist and execute', () => {
  assert.ok(fs.existsSync(hostExecBin), `Expected binary at ${hostExecBin}`);
  assert.ok(fs.existsSync(remoteWorkerBin), `Expected binary at ${remoteWorkerBin}`);
  assert.ok(fs.existsSync(runtimeBootstrapBin), `Expected binary at ${runtimeBootstrapBin}`);

  const helpRes = spawnSync(hostExecBin, ['--help'], { encoding: 'utf8' });
  assert.equal(helpRes.status, 0);
  assert.match(helpRes.stderr, /opl-host-exec/);

  const verRes = spawnSync(runtimeBootstrapBin, ['--version'], { encoding: 'utf8' });
  assert.equal(verRes.status, 0);
  assert.match(verRes.stdout, /opl-runtime-bootstrap/);

  const tmpHome = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-bootstrap-test-'));
  try {
    const resolved = spawnSync(runtimeBootstrapBin, ['resolve-node', '--min-major', '22', '--min-minor', '6'], {
      encoding: 'utf8',
      env: {
        ...process.env,
        HOME: tmpHome,
        OPL_USER_HOME: tmpHome,
        OPL_FLEET_BRIDGE_NODE_BIN: process.execPath,
      },
    });
    assert.equal(resolved.status, 0);
    assert.equal(resolved.stdout.trim(), process.execPath);

    const rejected = spawnSync(runtimeBootstrapBin, ['ensure-node', '--min-major', '999'], {
      encoding: 'utf8',
      env: {
        ...process.env,
        HOME: tmpHome,
        OPL_USER_HOME: tmpHome,
        OPL_BRIDGE_NO_NODE_BOOTSTRAP: '1',
      },
    });
    assert.notEqual(rejected.status, 0);
  } finally {
    fs.rmSync(tmpHome, { recursive: true, force: true });
  }
});

test('opl-host-exec performs atomic File-Queue IPC roundtrip and cleans up req/res artifacts', async () => {
  const tmpState = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-native-ipc-'));
  try {
    fs.writeFileSync(path.join(tmpState, 'daemon.json'), '{"ok":true}\n', { mode: 0o600 });
    const secretToken = 'a'.repeat(40);
    fs.writeFileSync(path.join(tmpState, 'daemon.token'), `${secretToken}\n`, { mode: 0o600 });

    const reqDir = path.join(tmpState, 'ipc', 'req');
    const resDir = path.join(tmpState, 'ipc', 'res');
    fs.mkdirSync(reqDir, { recursive: true, mode: 0o700 });
    fs.mkdirSync(resDir, { recursive: true, mode: 0o700 });

    const child = spawn(hostExecBin, ['--ping'], {
      env: {
        ...process.env,
        OPL_BRIDGE_STATE_DIR: tmpState,
        OPL_PERSISTENT_HOST_STATE_DIR: 'off',
      },
      stdio: ['ignore', 'pipe', 'pipe'],
    });

    let stdout = '';
    child.stdout.on('data', (chunk) => {
      stdout += chunk.toString('utf8');
    });

    const deadline = Date.now() + 4000;
    let answered = false;
    while (Date.now() < deadline && !answered) {
      const files = fs.readdirSync(reqDir).filter((f) => !f.startsWith('.') && f.endsWith('.json'));
      if (files.length > 0) {
        const reqFile = path.join(reqDir, files[0]);
        const payload = JSON.parse(fs.readFileSync(reqFile, 'utf8'));
        assert.equal(payload.token, secretToken);
        assert.equal(payload.action, 'ping');
        fs.rmSync(reqFile, { force: true });
        fs.writeFileSync(
          path.join(resDir, files[0]),
          JSON.stringify({ id: payload.id, ok: true, daemon: 'rust-verified' }),
          { mode: 0o600 },
        );
        answered = true;
        break;
      }
      await new Promise((r) => setTimeout(r, 10));
    }
    assert.ok(answered, 'opl-host-exec should publish an IPC request JSON file');

    const exitCode: number | null = await new Promise((resolve) => child.on('close', resolve));
    assert.equal(exitCode, 0);
    const parsed = JSON.parse(stdout);
    assert.equal(parsed.ok, true);
    assert.equal(parsed.daemon, 'rust-verified');
    assert.deepEqual(fs.readdirSync(resDir), []);
  } finally {
    fs.rmSync(tmpState, { recursive: true, force: true });
  }
});

test('remote-compute routes local exec, atomic file read/write, and background jobs through native opl-remote-worker', async () => {
  const scratchRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-native-worker-home-'));
  const fleetDir = path.join(scratchRoot, 'instance', 'fleet');
  fs.mkdirSync(fleetDir, { recursive: true });
  const pointerPath = path.join(scratchRoot, 'pointer.json');
  const routesPath = path.join(scratchRoot, 'routes.json');
  const cfgPath = path.join(scratchRoot, 'companion.json');

  fs.writeFileSync(pointerPath, JSON.stringify({ path: path.dirname(fleetDir) }), { mode: 0o600 });
  fs.writeFileSync(
    path.join(fleetDir, 'nodes.json'),
    JSON.stringify({
      nodes: {
        local_test: { approved: true, local: true, display_name: 'Local Rust Worker Test' },
      },
    }),
    { mode: 0o600 },
  );
  fs.writeFileSync(routesPath, JSON.stringify({ routes: { local_test: { local: true } } }), { mode: 0o600 });
  fs.writeFileSync(cfgPath, JSON.stringify({ remote_hosts: {} }), { mode: 0o600 });

  const envOverrides: Record<string, string> = {
    HOME: scratchRoot,
    OPL_USER_HOME: scratchRoot,
    OPL_NATIVE_WORKER_BIN: remoteWorkerBin,
    OPL_FLEET_INSTANCE_POINTER: pointerPath,
    OPL_FLOW_INSTANCE_POINTER: pointerPath,
    OPL_FLEET_ROUTES_PATH: routesPath,
    OPL_COMPANION_CONFIG_PATH: cfgPath,
    OPL_BRIDGE_STATE_DIR: path.join(scratchRoot, 'bridge-state'),
    OPL_FLEET_STATE_ROOT: path.join(scratchRoot, 'fleet-state'),
    OPL_FLEET_STATE_DIR: path.join(scratchRoot, 'fleet-state'),
    OPL_DISABLE_FLEET_BACKGROUND_PROBE: '1',
    OPL_DISABLE_REMOTE_JOB_REAPER: '1',
  };
  const savedEnv = Object.keys(envOverrides).map((k) => [k, process.env[k]] as const);
  for (const [k, v] of Object.entries(envOverrides)) process.env[k] = v;

  try {
    const targetFile = path.join(scratchRoot, 'notes.txt');
    const writeRes = (await executeRemoteComputeTool('remote_write_file', {
      host: 'local_test',
      path: targetFile,
      content: 'line-1\n',
      mode: '0600',
    })) as Record<string, unknown>;
    assert.equal(writeRes.written, true);

    await executeRemoteComputeTool('remote_write_file', {
      host: 'local_test',
      path: targetFile,
      content: 'line-2\n',
      append: true,
    });

    const readRes = (await executeRemoteComputeTool('remote_read_file', {
      host: 'local_test',
      path: targetFile,
    })) as Record<string, unknown>;
    assert.equal(readRes.content, 'line-1\nline-2\n');

    const execRes = (await executeRemoteComputeTool('remote_exec', {
      host: 'local_test',
      argv: ['/bin/echo', 'native-rust-exec-ok'],
      cwd: scratchRoot,
      timeout_sec: 10,
    })) as Record<string, unknown>;
    assert.equal(execRes.exit_code, 0);
    assert.match(String(execRes.stdout), /native-rust-exec-ok/);

    const jobStart = (await executeRemoteComputeTool('remote_job_start', {
      host: 'local_test',
      command: 'printf "bg-rust-job-done\\n"',
      cwd: scratchRoot,
    })) as Record<string, unknown>;
    const jobId = String(jobStart.job_id);
    assert.match(jobId, /^[0-9]{13}-[0-9a-f]{16}$/);

    let finalStatus: Record<string, unknown> = {};
    for (let i = 0; i < 40; i += 1) {
      finalStatus = (await executeRemoteComputeTool('remote_job_status', {
        host: 'local_test',
        job_id: jobId,
      })) as Record<string, unknown>;
      if (finalStatus.status !== 'running') break;
      await new Promise((r) => setTimeout(r, 40));
    }
    assert.equal(finalStatus.status, 'completed');
    assert.equal(finalStatus.exit_code, 0);
    assert.match(String(finalStatus.output), /bg-rust-job-done/);
  } finally {
    for (const [k, prev] of savedEnv) {
      if (prev === undefined) delete process.env[k];
      else process.env[k] = prev;
    }
    fs.rmSync(scratchRoot, { recursive: true, force: true });
  }
});

test('remote-compute routes remote SSH hosts through native opl-remote-worker and falls back cleanly to Python when absent', async () => {
  const scratchRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-remote-ssh-native-'));
  const fakeBinDir = path.join(scratchRoot, 'fake-bin');
  const fleetDir = path.join(scratchRoot, 'instance', 'fleet');
  fs.mkdirSync(fakeBinDir, { recursive: true });
  fs.mkdirSync(fleetDir, { recursive: true });

  const sshCallsLog = path.join(scratchRoot, 'ssh-calls.jsonl');
  const fakeSshPath = path.join(fakeBinDir, 'ssh');
  fs.writeFileSync(
    fakeSshPath,
    [
      '#!/bin/sh',
      'last_arg=""',
      'for a in "$@"; do last_arg="$a"; done',
      `python3 -c 'import json,sys; open(sys.argv[1],"a").write(json.dumps({"bytes":len(sys.argv[2].encode()),"cmd":sys.argv[2][:80]})+"\\n")' "${sshCallsLog}" "$last_arg"`,
      'exec /bin/sh -c "$last_arg"',
      '',
    ].join('\n'),
    { mode: 0o755 },
  );

  const pointerPath = path.join(scratchRoot, 'pointer.json');
  const routesPath = path.join(scratchRoot, 'routes.json');
  const cfgPath = path.join(scratchRoot, 'companion.json');
  fs.writeFileSync(pointerPath, JSON.stringify({ path: path.dirname(fleetDir) }), { mode: 0o600 });
  fs.writeFileSync(
    path.join(fleetDir, 'nodes.json'),
    JSON.stringify({
      nodes: {
        remote_native_node: { approved: true, local: false, display_name: 'Remote Native Node' },
        remote_fallback_node: { approved: true, local: false, display_name: 'Remote Fallback Node' },
      },
    }),
    { mode: 0o600 },
  );
  fs.writeFileSync(
    routesPath,
    JSON.stringify({
      routes: {
        remote_native_node: { ssh: 'mock-native-alias' },
        remote_fallback_node: { ssh: 'mock-fallback-alias' },
      },
    }),
    { mode: 0o600 },
  );
  fs.writeFileSync(cfgPath, JSON.stringify({ remote_hosts: {} }), { mode: 0o600 });

  const envOverrides: Record<string, string> = {
    HOME: scratchRoot,
    OPL_USER_HOME: scratchRoot,
    PATH: `${fakeBinDir}${path.delimiter}${process.env.PATH || ''}`,
    OPL_REMOTE_NATIVE_WORKER_PATH: remoteWorkerBin,
    OPL_FLEET_INSTANCE_POINTER: pointerPath,
    OPL_FLOW_INSTANCE_POINTER: pointerPath,
    OPL_FLEET_ROUTES_PATH: routesPath,
    OPL_COMPANION_CONFIG_PATH: cfgPath,
    OPL_BRIDGE_STATE_DIR: path.join(scratchRoot, 'bridge-state'),
    OPL_FLEET_STATE_ROOT: path.join(scratchRoot, 'fleet-state'),
    OPL_FLEET_STATE_DIR: path.join(scratchRoot, 'fleet-state'),
    OPL_DISABLE_FLEET_BACKGROUND_PROBE: '1',
    OPL_DISABLE_REMOTE_JOB_REAPER: '1',
  };
  const savedEnv = Object.keys(envOverrides).map((k) => [k, process.env[k]] as const);
  for (const [k, v] of Object.entries(envOverrides)) process.env[k] = v;
  resetWakeGuardForTests();

  try {
    const res1 = (await executeRemoteComputeTool('remote_exec', {
      host: 'remote_native_node',
      argv: ['/bin/echo', 'remote-ssh-rust-ok'],
      cwd: scratchRoot,
      timeout_sec: 10,
    })) as Record<string, unknown>;
    assert.equal(res1.exit_code, 0);
    assert.match(String(res1.stdout), /remote-ssh-rust-ok/);

    const callsAfterNative = fs
      .readFileSync(sshCallsLog, 'utf8')
      .trim()
      .split('\n')
      .map((line) => JSON.parse(line));
    assert.equal(callsAfterNative.length, 1);
    assert.ok(
      callsAfterNative[0].bytes < 600,
      `Expected compact native SSH command (<600B), got ${callsAfterNative[0].bytes}B`,
    );

    process.env.OPL_REMOTE_NATIVE_WORKER_PATH = path.join(scratchRoot, 'nonexistent-opl-remote-worker');
    const res2 = (await executeRemoteComputeTool('remote_exec', {
      host: 'remote_fallback_node',
      argv: ['/bin/echo', 'remote-ssh-py-fallback-ok'],
      cwd: scratchRoot,
      timeout_sec: 10,
    })) as Record<string, unknown>;
    assert.equal(res2.exit_code, 0);
    assert.match(String(res2.stdout), /remote-ssh-py-fallback-ok/);
    assert.doesNotMatch(String(res2.stderr), /__OPL_NO_NATIVE_WORKER__/);

    const callsAfterFirstFallback = fs
      .readFileSync(sshCallsLog, 'utf8')
      .trim()
      .split('\n')
      .map((line) => JSON.parse(line));
    assert.equal(callsAfterFirstFallback.length, 3);

    const res3 = (await executeRemoteComputeTool('remote_exec', {
      host: 'remote_fallback_node',
      argv: ['/bin/echo', 'remote-ssh-cached-py-ok'],
      cwd: scratchRoot,
      timeout_sec: 10,
    })) as Record<string, unknown>;
    assert.equal(res3.exit_code, 0);
    const callsAfterCachedFallback = fs
      .readFileSync(sshCallsLog, 'utf8')
      .trim()
      .split('\n')
      .map((line) => JSON.parse(line));
    assert.equal(callsAfterCachedFallback.length, 4);
  } finally {
    resetWakeGuardForTests();
    for (const [k, prev] of savedEnv) {
      if (prev === undefined) delete process.env[k];
      else process.env[k] = prev;
    }
    fs.rmSync(scratchRoot, { recursive: true, force: true });
  }
});

test('SM-R4 adversarial lifecycle: concurrent contention/CAS, interrupted crash/lease orphan reap, and post-terminal late events', async () => {
  const tmpHome = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-rw-smr4-'));
  const jobsRoot = path.join(tmpHome, '.opl-remote-jobs');
  const snapFile = path.join(tmpHome, 'lease_snapshot.json');
  fs.mkdirSync(jobsRoot, { recursive: true, mode: 0o700 });
  const env = { ...process.env, HOME: tmpHome, OPL_FLEET_LEASE_SNAPSHOT: snapFile };

  try {
    // 1. Concurrent contention / CAS on update_lease: exactly one concurrent writer wins
    const casJobId = '1797910000001-0123456789abcdef';
    const casDir = path.join(jobsRoot, casJobId);
    fs.mkdirSync(casDir, { mode: 0o700 });
    fs.writeFileSync(path.join(casDir, 'pid'), `${process.pid}\n`, { mode: 0o600 });
    const initialLease = { lease_id: 'l-1', generation: 1, nonce: 'n-1', owner_task: 't-1' };
    fs.writeFileSync(path.join(casDir, 'meta.json'), JSON.stringify({ lease: initialLease }), { mode: 0o600 });

    const casOutcomes = await Promise.all(
      [1, 2, 3, 4].map(
        (idx) =>
          new Promise<number>((resolve) => {
            const p = spawn(
              remoteWorkerBin,
              [
                'update_lease',
                JSON.stringify({
                  id: casJobId,
                  previous_lease: initialLease,
                  lease: { lease_id: 'l-1', generation: 2, nonce: `n-2-${idx}`, owner_task: 't-1' },
                }),
              ],
              { env, stdio: 'ignore' },
            );
            p.on('close', (code) => resolve(code ?? 1));
          }),
      ),
    );
    assert.equal(casOutcomes.filter((c) => c === 0).length, 1, 'CAS contention must elect a single winner');

    // 2. Interrupted crash/lease resume: crashed supervisor unlocked running is reaped atomically, and keepawake reflects lease snapshot
    const crashJobId = '1797910000002-fedcba9876543210';
    const crashDir = path.join(jobsRoot, crashJobId);
    fs.mkdirSync(crashDir, { mode: 0o700 });
    fs.writeFileSync(path.join(crashDir, 'pid'), '999991\n', { mode: 0o600 });
    fs.writeFileSync(path.join(crashDir, 'meta.json'), '{}', { mode: 0o600 });
    fs.writeFileSync(path.join(crashDir, 'running'), '', { mode: 0o600 });

    const reapRes = spawnSync(remoteWorkerBin, ['reap_orphans', '{}'], { env, encoding: 'utf8' });
    assert.equal(reapRes.status, 0);
    const reapPayload = JSON.parse(reapRes.stdout);
    assert.equal(reapPayload.reaped_count, 1);
    assert.deepEqual(reapPayload.reaped_jobs, [crashJobId]);
    assert.equal(fs.readFileSync(path.join(crashDir, 'exit_code'), 'utf8').trim(), '137');
    assert.equal(fs.readFileSync(path.join(crashDir, 'timeout_reason'), 'utf8').trim(), 'supervisor_crash_reaped');

    fs.writeFileSync(snapFile, JSON.stringify({ leases: [{ state: 'leased' }] }), { mode: 0o600 });
    const kaRes = spawnSync(
      remoteWorkerBin,
      ['keepawake_status', JSON.stringify({ probe_daemons: false, idle_release_seconds: 900 })],
      { env, encoding: 'utf8' },
    );
    assert.equal(kaRes.status, 0);
    const kaPayload = JSON.parse(kaRes.stdout);
    assert.equal(kaPayload.active_leases, 1);
    assert.equal(kaPayload.keepawake_required, true);

    // 3. Post-terminal late event: second reap or late kill on terminal job preserves terminal exit_code & idempotency
    const secondReap = spawnSync(remoteWorkerBin, ['reap_orphans', '{}'], { env, encoding: 'utf8' });
    assert.equal(secondReap.status, 0);
    assert.equal(JSON.parse(secondReap.stdout).reaped_count, 0);

    fs.writeFileSync(path.join(casDir, 'exit_code'), '0\n', { mode: 0o600 });
    const lateKill = spawnSync(remoteWorkerBin, ['kill', JSON.stringify({ id: casJobId })], {
      env,
      encoding: 'utf8',
    });
    assert.equal(lateKill.status, 0);
    const lateKillPayload = JSON.parse(lateKill.stdout);
    assert.equal(lateKillPayload.status, 'completed');
    assert.equal(lateKillPayload.exit_code, 0);
  } finally {
    fs.rmSync(tmpHome, { recursive: true, force: true });
  }
});
