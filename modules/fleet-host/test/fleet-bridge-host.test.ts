import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { EventEmitter } from 'node:events';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import {
  executeRemoteComputeTool,
  finalizeJobTerminalResponse,
  probeFleetNodesForBridge,
  reapInflightRemoteJobsOnce,
} from '../src/remote-compute.ts';
import {
  bridgeHostSnapshotPath,
  inflightJobsPath,
  readFleetHostBridgeSnapshot,
  readInflightRemoteJobs,
  recordBridgeDispatchAndNotify,
  registerInflightRemoteJob,
  unregisterInflightRemoteJob,
  withBridgeStateLock,
  writeFleetNodesToBridgeSnapshot,
} from '../src/fleet-bridge-host.ts';

test('tracks caller provenance, enforces graded L0/L1 notifications, probes without SSH storm, and reaps forgotten remote jobs', async (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-fleet-bridge-host-'));
  const stateDir = path.join(root, 'daemon-state');
  const fleetState = path.join(root, 'fleet-state');
  const remote = path.join(root, 'remote');
  const work = path.join(remote, 'workspace');
  const bin = path.join(root, 'bin');
  const fleetDir = path.join(root, 'instance', 'fleet');
  const routes = path.join(root, 'routes.json');
  const pointer = path.join(root, 'pointer.json');
  const config = path.join(root, 'config.json');
  const log = path.join(root, 'calls.log');

  for (const d of [stateDir, fleetState, work, bin, fleetDir]) fs.mkdirSync(d, { recursive: true });
  fs.writeFileSync(pointer, JSON.stringify({ path: path.dirname(fleetDir) }), { mode: 0o600 });
  fs.writeFileSync(path.join(fleetDir, 'nodes.json'), JSON.stringify({
    nodes: {
      'mac-mini': { approved: true, local: true, display_name: 'Mac mini', scheduling: { site: 'home', network_tier: 'lan', priority: 900 } },
      workstation: { approved: true, display_name: 'Workstation', labels: ['development', 'windows', 'wsl', 'gpu', 'hyperv', 'docker'], availability_policy: 'on_demand',
        scheduling: { site: 'home', network_tier: 'lan', priority: 850 } },
    },
  }), { mode: 0o600 });
  fs.writeFileSync(routes, JSON.stringify({
    routes: {
      'mac-mini': { local: true },
      workstation: {
        ssh: 'ws-ssh',
        lan_host: '192.0.2.88',
        lan_ssh: 'ws-lan',
        tailscale_host: 'ws-tail',
        power_control: { kind: 'wol', lan_probe_port: 2222, mac: '02:00:00:00:00:ff', sleep_command: 'systemctl suspend' },
      },
    },
  }), { mode: 0o600 });
  fs.writeFileSync(config, JSON.stringify({ remote_hosts: {} }), { mode: 0o600 });

  fs.writeFileSync(path.join(bin, 'ssh'), [
    '#!/bin/sh',
    'set -eu',
    '[ "$1" = "-o" ] && [ "$2" = "BatchMode=yes" ] && [ "$8" = "ServerAliveInterval=10" ] && [ "${10}" = "ServerAliveCountMax=3" ] || exit 97',
    'shift $(( $# - 2 ))',
    'printf "ssh %s\\n" "$1" >> "$OPL_TEST_LOG"',
    'cd "$OPL_REMOTE_HOME"',
    'exec /usr/bin/env HOME="$OPL_REMOTE_HOME" /bin/sh -c "$2"',
  ].join('\n'), { mode: 0o700 });
  fs.writeFileSync(path.join(bin, 'tailscale'), [
    '#!/bin/sh',
    'printf \'%s\\n\' \'{"Peer":{"p1":{"HostName":"ws-tail","Online":false}}}\'',
  ].join('\n'), { mode: 0o700 });
  const leaseFile = path.join(root, 'lease.json');
  fs.writeFileSync(path.join(bin, 'opl-fleet'), [
    '#!/usr/bin/env python3',
    'import json, os, sys',
    'args = sys.argv[1:]',
    'with open(os.environ["OPL_TEST_LOG"], "a") as out: out.write("opl-fleet " + " ".join(args) + "\\n")',
    'lf = ' + JSON.stringify(leaseFile),
    'if "lease" in args and "acquire" in args:',
    '    lease = {"node_id": "workstation", "lease_id": "lease-reap-1", "generation": 1, "nonce": "a"*32, "owner_task": "job1"}',
    '    with open(lf, "w") as f: json.dump(lease, f)',
    '    print(json.dumps({"lease": lease}))',
    'elif "lease" in args and "release" in args:',
    '    if os.path.exists(lf): os.remove(lf)',
    '    print("{}")',
    'elif "lease" in args and "show" in args:',
    '    leases = []',
    '    if os.path.exists(lf):',
    '        l = json.load(open(lf)); l["state"] = "active"; leases.append(l)',
    '    print(json.dumps({"leases": leases}))',
    'elif "run-record" in args:',
    '    print("{}")',
  ].join('\n'), { mode: 0o700 });

  let lanReachable = false;
  t.mock.method(net, 'createConnection', () => {
    const socket = Object.assign(new EventEmitter(), { destroy() {} });
    queueMicrotask(() => lanReachable ? socket.emit('connect') : socket.emit('error', new Error('offline')));
    return socket;
  });

  const envVars: Record<string, string | undefined> = {
    PATH: bin + path.delimiter + process.env.PATH,
    OPL_BRIDGE_STATE_DIR: stateDir,
    OPL_FLEET_STATE_ROOT: fleetState,
    OPL_USER_HOME: root,
    OPL_FLOW_INSTANCE_POINTER: pointer,
    OPL_FLEET_ROUTES_PATH: routes,
    OPL_COMPANION_CONFIG_PATH: config,
    OPL_REMOTE_HOME: remote,
    OPL_TEST_LOG: log,
  };
  const saved = Object.keys(envVars).map((k) => [k, process.env[k]] as const);
  for (const [k, v] of Object.entries(envVars)) process.env[k] = v;
  t.after(() => {
    for (const [k, v] of saved) {
      if (v === undefined) delete process.env[k];
      else process.env[k] = v;
    }
    fs.rmSync(root, { recursive: true, force: true });
  });

  // 1. Zero-SSH-storm background probe detects sleeping wakeable workstation without invoking ssh!
  const nodesOffline = await probeFleetNodesForBridge(stateDir);
  assert.equal(nodesOffline.find((n) => n.node_id === 'mac-mini')?.live_state, 'ready_lan');
  const wsSnap = nodesOffline.find((n) => n.node_id === 'workstation');
  assert.equal(wsSnap?.live_state, 'sleeping_wakeable');
  assert.deepEqual(wsSnap?.labels, ['development', 'windows', 'wsl', 'gpu', 'hyperv', 'docker']);
  assert.equal(wsSnap?.hardware_summary, 'development · windows · wsl · gpu · hyperv · docker');
  assert.equal(fs.existsSync(log) && fs.readFileSync(log, 'utf8').includes('ssh '), false);
  const liveProbes = JSON.parse(fs.readFileSync(path.join(fleetState, 'live_probes.json'), 'utf8'));
  assert.equal(liveProbes.nodes.workstation.online, false);

  // 2. Short synchronous remote_exec (<10s) records provenance in bridge stream, but stays L0 silent (no notification)!
  lanReachable = true;
  await executeRemoteComputeTool('remote_exec', {
    host: 'workstation',
    argv: ['printf', '%s', 'fast-ok'],
    cwd: '~/workspace',
    _origin_carrier: 'codex',
  });
  let snap = readFleetHostBridgeSnapshot(stateDir);
  assert.equal(snap.recent_dispatches.length, 1);
  assert.equal(snap.recent_dispatches[0].origin_carrier, 'codex');
  assert.equal(snap.recent_dispatches[0].origin_context, 'workspace');
  assert.equal(snap.recent_dispatches[0].route_channel, 'lan');
  assert.equal(snap.notifications.length, 0);

  // 3. Background remote_job_start emits L1 start notification, holds lease, and forgotten job is auto-reaped!
  const started = await executeRemoteComputeTool('remote_job_start', {
    host: 'workstation',
    command: 'printf job-reaped-ok',
    cwd: '~/workspace',
    acquire_lease: true,
    _origin_carrier: 'antigravity',
  }) as { job_id: string };
  assert.ok(started.job_id);
  assert.equal(fs.existsSync(leaseFile), true);

  snap = readFleetHostBridgeSnapshot(stateDir);
  assert.equal(snap.remote_running_jobs, 1);
  assert.ok(snap.notifications.some((n) => n.category === 'opl.fleet.dispatch.started'));

  // Wait briefly for detached worker command to finish, WITHOUT calling remote_job_status manually!
  const deadline = Date.now() + 4000;
  let reaped = 0;
  while (Date.now() < deadline && reaped === 0) {
    await delay(80);
    reaped = await reapInflightRemoteJobsOnce(stateDir);
  }
  assert.equal(reaped, 1);
  assert.equal(fs.existsSync(leaseFile), false, 'reaper must automatically release Fleet CAS lease');

  snap = readFleetHostBridgeSnapshot(stateDir);
  assert.equal(snap.remote_running_jobs, 0);
  assert.ok(snap.notifications.some((n) => n.category === 'opl.fleet.dispatch.finished' && n.title === '舰队任务已完成'));
  const callsLog = fs.readFileSync(log, 'utf8');
  assert.match(callsLog, /run-record .*--origin-carrier antigravity --origin-context workspace/);
});

test('publishes active and recent jobs while dropping only stale orphaned starts', (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-fleet-orphaned-jobs-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const old = new Date(Date.now() - 11 * 60_000).toISOString();
  const recent = new Date().toISOString();
  fs.writeFileSync(inflightJobsPath(root), JSON.stringify({ jobs: [{ job_id: 'active' }] }));
  fs.writeFileSync(bridgeHostSnapshotPath(root), JSON.stringify({
    remote_running_jobs: 2,
    recent_dispatches: [
      { run_id: 'rc-job-orphaned', status: 'started', started_at: old },
      { run_id: 'rc-job-active', status: 'started', started_at: old },
      { run_id: 'rc-job-recent', status: 'started', started_at: recent },
      { run_id: 'rc-job-finished', status: 'completed', started_at: old },
    ],
  }));

  writeFleetNodesToBridgeSnapshot([], undefined, {}, root);

  const snapshot = JSON.parse(fs.readFileSync(bridgeHostSnapshotPath(root), 'utf8'));
  assert.equal(snapshot.remote_running_jobs, 1);
  assert.deepEqual(snapshot.recent_dispatches.map((item: { run_id: string }) => item.run_id), [
    'rc-job-active', 'rc-job-recent', 'rc-job-finished',
  ]);
});

test('serializes bridge state mutations under lock and deduplicates two-phase terminal job acknowledgments', async (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-fleet-terminal-ack-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));

  const nowIso = new Date().toISOString();
  for (let i = 0; i < 12; i += 1) {
    registerInflightRemoteJob({
      job_id: `job-${i}`,
      host_id: 'workstation',
      summary: `task ${i}`,
      started_at: nowIso,
    }, root);
    recordBridgeDispatchAndNotify({
      run_id: `rc-job-job-${i}`,
      origin_node: 'local-mac',
      origin_carrier: 'mcp',
      origin_context: 'test',
      executed_on: 'workstation',
      route_channel: 'lan',
      command_summary: `task ${i}`,
      status: 'started',
      started_at: nowIso,
      finished_at: nowIso,
      duration_ms: 0,
      exit_code: null,
      woken: false,
      fallback: false,
    }, { stateRoot: root });
  }
  assert.equal(readInflightRemoteJobs(root).length, 12);

  const fakeHost = {
    id: 'workstation',
    name: 'Workstation',
    local: true,
    os: 'macos',
    arch: 'arm64',
    enabled: true,
    capabilities: [],
    specialties: [],
    route: {},
  } as unknown as Parameters<typeof finalizeJobTerminalResponse>[0];

  const ackedIds: string[] = [];
  const rawTerminal = {
    job_id: 'job-0',
    status: 'completed',
    exit_code: 0,
    output: 'done\n',
    stderr: '',
    _terminal_event: {
      started_at: nowIso,
      finished_at: new Date().toISOString(),
      summary: 'task 0',
      metrics: { exec_ms: 42 },
    },
  };

  const [r1, r2] = await Promise.all([
    finalizeJobTerminalResponse(fakeHost, 'job-0', rawTerminal, root, async (_h, jid) => {
      await delay(25);
      ackedIds.push(jid);
    }),
    finalizeJobTerminalResponse(fakeHost, 'job-0', rawTerminal, root, async (_h, jid) => {
      ackedIds.push(jid);
    }),
  ]);
  assert.equal(r1.status, 'completed');
  assert.equal(r2.status, 'completed');
  assert.deepEqual(ackedIds, ['job-0']);
  assert.equal(readInflightRemoteJobs(root).some((j) => j.job_id === 'job-0'), false);

  // Even if worker already acked (_terminal_event omitted on retry), non-running response clears leftover inflight entry
  await finalizeJobTerminalResponse(fakeHost, 'job-1', {
    job_id: 'job-1',
    status: 'completed',
    exit_code: 0,
  }, root, async () => null);
  assert.equal(readInflightRemoteJobs(root).some((j) => j.job_id === 'job-1'), false);
  unregisterInflightRemoteJob('job-2', root);
  assert.equal(readInflightRemoteJobs(root).length, 9);
});

test('projects multi-slot partial vs full occupancy, held exclusive_tags, lease deduplication, and active pending_queue items without creating sqlite on read-only snapshots', async (t) => {
  const { enqueuePendingJob, pendingQueueDbPath, closePendingQueueConnections } = await import('../src/pending-queue.ts');
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-bridge-multislot-'));
  const stateDir = path.join(root, 'daemon-state');
  const fleetState = path.join(root, 'fleet-state');
  const bin = path.join(root, 'bin');
  const fleetDir = path.join(root, 'instance', 'fleet');
  const routes = path.join(root, 'routes.json');
  const pointer = path.join(root, 'pointer.json');
  const config = path.join(root, 'config.json');
  const leasesFile = path.join(root, 'leases.json');

  for (const d of [stateDir, fleetState, bin, fleetDir]) fs.mkdirSync(d, { recursive: true });
  fs.writeFileSync(pointer, JSON.stringify({ path: path.dirname(fleetDir) }), { mode: 0o600 });
  fs.writeFileSync(
    path.join(fleetDir, 'nodes.json'),
    JSON.stringify({
      nodes: {
        'node-alpha': {
          approved: true,
          local: true,
          display_name: 'Node Alpha',
          labels: ['macos', 'tart', 'docker'],
          scheduling: {
            site: 'lab',
            network_tier: 'lan',
            priority: 920,
            max_slots: 2,
            exclusive_tags: ['tart'],
          },
        },
      },
    }),
    { mode: 0o600 },
  );
  fs.writeFileSync(routes, JSON.stringify({ routes: { 'node-alpha': { local: true } } }), { mode: 0o600 });
  fs.writeFileSync(config, JSON.stringify({ remote_hosts: {} }), { mode: 0o600 });
  fs.writeFileSync(leasesFile, JSON.stringify([]), { mode: 0o600 });

  fs.writeFileSync(
    path.join(bin, 'tailscale'),
    ['#!/bin/sh', 'printf \'%s\\n\' \'{"Peer":{}}\''].join('\n'),
    { mode: 0o700 },
  );
  fs.writeFileSync(
    path.join(bin, 'opl-fleet'),
    [
      '#!/usr/bin/env python3',
      'import json, sys',
      'args = sys.argv[1:]',
      'if "lease" in args and "show" in args:',
      `    leases = json.load(open(${JSON.stringify(leasesFile)}))`,
      '    print(json.dumps({"leases": leases}))',
      'else:',
      '    print("{}")',
    ].join('\n'),
    { mode: 0o700 },
  );

  const envVars: Record<string, string | undefined> = {
    PATH: bin + path.delimiter + process.env.PATH,
    OPL_BRIDGE_STATE_DIR: stateDir,
    OPL_FLEET_STATE_ROOT: fleetState,
    OPL_USER_HOME: root,
    OPL_FLOW_INSTANCE_POINTER: pointer,
    OPL_FLEET_INSTANCE_POINTER: pointer,
    OPL_FLEET_ROUTES_PATH: routes,
    OPL_COMPANION_CONFIG_PATH: config,
  };
  const saved = Object.keys(envVars).map((k) => [k, process.env[k]] as const);
  for (const [k, v] of Object.entries(envVars)) process.env[k] = v;
  t.after(() => {
    closePendingQueueConnections();
    for (const [k, v] of saved) {
      if (v === undefined) delete process.env[k];
      else process.env[k] = v;
    }
    fs.rmSync(root, { recursive: true, force: true });
  });

  // Read-only snapshot before any queue activity must NOT create pending-queue.sqlite
  const initialSnap = readFleetHostBridgeSnapshot(stateDir);
  assert.equal(initialSnap.remote_queued_jobs, 0);
  assert.deepEqual(initialSnap.queued_jobs, []);
  assert.equal(fs.existsSync(pendingQueueDbPath(stateDir)), false);

  // 1. Idle 2-slot node reports 0/2 used, 2 available, ready_lan
  let probed = await probeFleetNodesForBridge(stateDir);
  assert.equal(probed[0]?.live_state, 'ready_lan');
  assert.equal(probed[0]?.max_slots, 2);
  assert.equal(probed[0]?.used_slots, 0);
  assert.equal(probed[0]?.available_slots, 2);
  assert.deepEqual(probed[0]?.exclusive_tags, ['tart']);

  // 2. One shared 1-slot lease holding mutex tag 'tart' keeps node ready_lan (1/2 available)
  fs.writeFileSync(
    leasesFile,
    JSON.stringify([
      {
        node_id: 'node-alpha',
        lease_id: 'lease-slot-1',
        owner_task: 'rc-job-tart-1',
        state: 'active',
        slots: 1,
        exclusive_node: false,
        exclusive_tags: ['tart'],
      },
    ]),
  );
  registerInflightRemoteJob(
    {
      job_id: 'tart-1',
      run_id: 'rc-job-tart-1',
      kind: 'job',
      host_id: 'node-alpha',
      started_at: new Date().toISOString(),
      summary: 'tart run macos-ci',
      slots: 1,
      exclusive_node: false,
      exclusive_tags: ['tart'],
      lease_id: 'lease-slot-1',
    },
    stateDir,
  );
  probed = await probeFleetNodesForBridge(stateDir);
  assert.equal(probed[0]?.live_state, 'ready_lan');
  assert.equal(probed[0]?.used_slots, 1, 'overlapping lease_id and inflight job must be deduplicated');
  assert.equal(probed[0]?.available_slots, 1);
  assert.deepEqual(probed[0]?.held_exclusive_tags, ['tart']);
  assert.equal(probed[0]?.active_lease_count, 1);

  // 3. Starting a 2nd 1-slot job immediately projects 2/2 full -> live_state='leased' even before next probe
  registerInflightRemoteJob(
    {
      job_id: 'build-2',
      run_id: 'rc-job-build-2',
      kind: 'job',
      host_id: 'node-alpha',
      started_at: new Date().toISOString(),
      summary: 'swift test',
      slots: 1,
      exclusive_node: false,
      exclusive_tags: [],
      lease_id: 'lease-slot-2',
    },
    stateDir,
  );
  let snap = readFleetHostBridgeSnapshot(stateDir);
  assert.equal(snap.nodes[0]?.live_state, 'leased');
  assert.equal(snap.nodes[0]?.used_slots, 2);
  assert.equal(snap.nodes[0]?.available_slots, 0);
  assert.equal(snap.nodes[0]?.active_lease_count, 2);
  assert.match(snap.nodes[0]?.active_lease_owner || '', /\(\+1\)$/);

  // 4. Unregistering tart-1 immediately drops back to 1/2 ready_lan and clears 'tart' mutex tag
  unregisterInflightRemoteJob('tart-1', stateDir);
  snap = readFleetHostBridgeSnapshot(stateDir);
  assert.equal(snap.nodes[0]?.live_state, 'ready_lan');
  assert.equal(snap.nodes[0]?.used_slots, 1);
  assert.equal(snap.nodes[0]?.available_slots, 1);
  assert.deepEqual(snap.nodes[0]?.held_exclusive_tags, []);

  // 5. Enqueued job projects cleanly into queued_jobs brief
  const enq = enqueuePendingJob(
    {
      kind: 'remote_job_start',
      targetHost: 'node-alpha',
      priority: 450,
      slots: 2,
      exclusiveNode: false,
      exclusiveTags: ['tart'],
      requires: ['tart'],
      prefer: [],
      payload: { host: 'node-alpha', command: 'tart clone vm-base vm-test' },
      waitReason: 'slot_capacity_exceeded',
      summary: 'tart clone vm-base vm-test',
      originCarrier: 'gemini',
      originContext: 'ci',
    },
    stateDir,
  );
  snap = readFleetHostBridgeSnapshot(stateDir);
  assert.equal(snap.remote_queued_jobs, 1);
  assert.equal(snap.queued_jobs?.length, 1);
  assert.equal(snap.queued_jobs?.[0]?.queue_id, enq.entry.queue_id);
  assert.equal(snap.queued_jobs?.[0]?.slots, 2);
  assert.deepEqual(snap.queued_jobs?.[0]?.exclusive_tags, ['tart']);
  assert.equal(snap.queued_jobs?.[0]?.wait_reason, 'slot_capacity_exceeded');
  assert.equal(snap.queued_jobs?.[0]?.position, 1);
});

test('withBridgeStateLock enforces multi-process mutual exclusion, fails closed on timeout/error, and auto-releases on SIGKILL (INV-S03-08)', async (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-bridge-lock-adversarial-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));

  const counterPath = path.join(root, 'counter.json');
  fs.writeFileSync(counterPath, JSON.stringify({ count: 0, maxConcurrent: 0, active: 0 }));
  const modulePath = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../src/fleet-bridge-host.ts');
  const helperScript = path.join(root, 'worker.mjs');
  fs.writeFileSync(
    helperScript,
    [
      'import fs from "node:fs";',
      `import { withBridgeStateLock } from ${JSON.stringify(modulePath)};`,
      'const mode = process.argv[2];',
      'const stateRoot = process.argv[3];',
      'const counterFile = process.argv[4];',
      'const iterations = Number(process.argv[5] || "1");',
      'const sleepBuf = new Int32Array(new SharedArrayBuffer(4));',
      'if (mode === "inc") {',
      '  for (let i = 0; i < iterations; i += 1) {',
      '    withBridgeStateLock(stateRoot, () => {',
      '      const data = JSON.parse(fs.readFileSync(counterFile, "utf8"));',
      '      data.active += 1;',
      '      if (data.active > data.maxConcurrent) data.maxConcurrent = data.active;',
      '      fs.writeFileSync(counterFile, JSON.stringify(data));',
      '      Atomics.wait(sleepBuf, 0, 0, 12);',
      '      const next = JSON.parse(fs.readFileSync(counterFile, "utf8"));',
      '      next.count += 1;',
      '      next.active -= 1;',
      '      fs.writeFileSync(counterFile, JSON.stringify(next));',
      '    }, 5000);',
      '  }',
      '} else if (mode === "hold") {',
      '  const holdMs = Number(process.argv[5] || "1200");',
      '  withBridgeStateLock(stateRoot, () => {',
      '    console.log("LOCKED");',
      '    Atomics.wait(sleepBuf, 0, 0, holdMs);',
      '  }, 5000);',
      '}',
    ].join('\n'),
  );

  // 1. Multi-process contention: 4 workers x 5 increments must produce count=20 and maxConcurrent=1
  const workers = Array.from({ length: 4 }, () =>
    new Promise<void>((resolve, reject) => {
      const child = spawn(process.execPath, [helperScript, 'inc', root, counterPath, '5'], {
        stdio: ['ignore', 'pipe', 'pipe'],
      });
      let stderr = '';
      child.stderr.on('data', (chunk) => {
        stderr += String(chunk);
      });
      child.on('error', reject);
      child.on('exit', (code) => {
        if (code === 0) resolve();
        else reject(new Error(`worker exited with ${code}: ${stderr}`));
      });
    }),
  );
  await Promise.all(workers);
  const afterRace = JSON.parse(fs.readFileSync(counterPath, 'utf8')) as {
    count: number;
    maxConcurrent: number;
    active: number;
  };
  assert.equal(afterRace.count, 20, 'no lost updates allowed across concurrent processes');
  assert.equal(afterRace.maxConcurrent, 1, 'critical section must remain strictly mutually exclusive');
  assert.equal(afterRace.active, 0);

  // 2. Timeout fails closed: never executes fn() unlocked
  const holder = spawn(process.execPath, [helperScript, 'hold', root, counterPath, '1200'], {
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  await new Promise<void>((resolve, reject) => {
    let out = '';
    holder.stdout.on('data', (chunk) => {
      out += String(chunk);
      if (out.includes('LOCKED')) resolve();
    });
    holder.on('error', reject);
    holder.on('exit', (code) => {
      if (!out.includes('LOCKED')) reject(new Error(`holder exited early: ${code}`));
    });
  });

  let ranUnlocked = false;
  assert.throws(
    () => {
      withBridgeStateLock(
        root,
        () => {
          ranUnlocked = true;
        },
        200,
      );
    },
    /Timed out acquiring bridge state lock/i,
  );
  assert.equal(ranUnlocked, false, 'timeout must NEVER fail-open into critical section');

  // 3. SIGKILL auto-releases kernel SQLite lock immediately with zero stale lock deadlock
  holder.kill('SIGKILL');
  await new Promise<void>((resolve) => holder.once('exit', () => resolve()));
  let ranAfterCrash = false;
  withBridgeStateLock(
    root,
    () => {
      ranAfterCrash = true;
    },
    1000,
  );
  assert.equal(ranAfterCrash, true, 'lock must auto-release immediately after holder SIGKILL');

  // 4. Non-EEXIST open failure (stateRoot is a regular file) fails closed
  const fileAsRoot = path.join(root, 'not-a-directory');
  fs.writeFileSync(fileAsRoot, 'file');
  let ranOnError = false;
  assert.throws(() => {
    withBridgeStateLock(
      fileAsRoot,
      () => {
        ranOnError = true;
      },
      200,
    );
  });
  assert.equal(ranOnError, false, 'filesystem lock errors must fail closed');
});
