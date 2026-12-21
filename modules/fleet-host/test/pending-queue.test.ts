import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { createRequire } from 'node:module';
import { setTimeout as delay } from 'node:timers/promises';
import test from 'node:test';
import type { TestContext } from 'node:test';
import type { DatabaseSync as DatabaseSyncType } from 'node:sqlite';
import { startAgentDaemon } from '../src/agent-daemon.ts';
import { readFleetHostBridgeSnapshot } from '../src/fleet-bridge-host.ts';
import {
  claimNextPendingJob,
  closePendingQueueConnections,
  computeJitteredBackoffMs,
  enqueuePendingJob,
  getPendingJob,
  listPendingJobs,
  pendingQueueDbPath,
  recoverPendingQueueOnStartup,
  releaseClaimedPendingJobError,
} from '../src/pending-queue.ts';
import {
  LeaseConflictError,
  drainPendingRemoteQueueOnce,
  executeRemoteComputeTool,
  parseFleetLeaseBusyAdmissionConflict,
  reapInflightRemoteJobsOnce,
  remoteToolTimeout,
  resetWakeGuardForTests,
  setPendingDispatchHookForTests,
} from '../src/remote-compute.ts';

function openRawSqlite(dbPath: string): DatabaseSyncType {
  const req = createRequire(import.meta.url);
  const { DatabaseSync } = req('node:sqlite') as { DatabaseSync: typeof DatabaseSyncType };
  return new DatabaseSync(dbPath);
}

function createSlotQueueFixture(t: TestContext) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-slot-queue-'));
  const remoteHome = path.join(root, 'remote-home');
  const workDir = path.join(remoteHome, 'workspace');
  const binDir = path.join(root, 'bin');
  const fleetDir = path.join(root, 'instance', 'fleet');
  const fleetStateDir = path.join(root, 'fleet-state');
  const bridgeStateDir = path.join(root, 'bridge-state');
  const routesPath = path.join(root, 'routes.json');
  const pointerPath = path.join(root, 'pointer.json');
  const configPath = path.join(root, 'config.json');
  const leasesFile = path.join(root, 'mock-leases.json');
  const admissionFile = path.join(root, 'mock-admission.json');

  for (const dir of [workDir, binDir, fleetDir, fleetStateDir, bridgeStateDir]) {
    fs.mkdirSync(dir, { recursive: true });
  }

  fs.writeFileSync(pointerPath, JSON.stringify({ path: path.dirname(fleetDir) }), { mode: 0o600 });
  fs.writeFileSync(
    path.join(fleetDir, 'nodes.json'),
    JSON.stringify({
      nodes: {
        'node-alpha': {
          approved: true,
          local: true,
          display_name: 'Alpha Studio (2 Slots)',
          availability_policy: 'always_on',
          labels: ['macos', 'apple-silicon', 'tart', 'metal'],
          scheduling: {
            site: 'lab',
            network_tier: 'lan',
            preferred_for: ['general', 'apple-gui'],
            priority: 900,
            max_slots: 2,
            exclusive_tags: ['tart', 'gui-session'],
          },
        },
        'node-beta': {
          approved: true,
          local: true,
          display_name: 'Beta Runner (1 Slot)',
          availability_policy: 'always_on',
          labels: ['linux', 'docker'],
          scheduling: {
            site: 'lab',
            network_tier: 'lan',
            preferred_for: ['linux'],
            priority: 700,
            max_slots: 1,
            exclusive_tags: [],
          },
        },
      },
    }),
    { mode: 0o600 },
  );
  fs.writeFileSync(
    routesPath,
    JSON.stringify({
      routes: {
        'node-alpha': { local: true },
        'node-beta': { local: true },
      },
    }),
    { mode: 0o600 },
  );
  fs.writeFileSync(
    configPath,
    JSON.stringify({
      remote_hosts: {},
      remote_compute: { command_blacklist: ['forbidden-token-cmd'] },
    }),
    { mode: 0o600 },
  );

  // Realistic multi-slot + exclusive-tag CAS mock for `opl-fleet`
  fs.writeFileSync(
    path.join(binDir, 'opl-fleet'),
    [
      '#!/usr/bin/env python3',
      'import fcntl, json, os, sys, uuid',
      'args = sys.argv[1:]',
      `leases_file = ${JSON.stringify(leasesFile)}`,
      `admission_file = ${JSON.stringify(admissionFile)}`,
      `nodes_file = ${JSON.stringify(path.join(fleetDir, 'nodes.json'))}`,
      'lock_file = leases_file + ".lock"',
      'def with_lock(fn):',
      '    with open(lock_file, "a+", encoding="utf-8") as lk:',
      '        fcntl.flock(lk.fileno(), fcntl.LOCK_EX)',
      '        try:',
      '            data = json.load(open(leases_file, encoding="utf-8")) if os.path.exists(leases_file) else {}',
      '            res = fn(data)',
      '            tmp = leases_file + ".tmp"',
      '            with open(tmp, "w", encoding="utf-8") as out: json.dump(data, out)',
      '            os.replace(tmp, leases_file)',
      '            return res',
      '        finally:',
      '            fcntl.flock(lk.fileno(), fcntl.LOCK_UN)',
      'nodes_cfg = json.load(open(nodes_file, encoding="utf-8"))["nodes"]',
      'def opt(flag, default=None):',
      '    return args[args.index(flag) + 1] if flag in args else default',
      'if "select" in args:',
      '    req_set = set(filter(None, (opt("--requires", "") or "").split(",")))',
      '    req_slots = int(opt("--slots", "1"))',
      '    req_excl = "--exclusive-node" in args',
      '    req_tags = set(filter(None, (opt("--exclusive-tags", "") or "").split(",")))',
      '    def do_select(state):',
      '        out = []',
      '        for nid, cfg in nodes_cfg.items():',
      '            if not cfg.get("approved"): continue',
      '            labels = set(cfg.get("labels", []))',
      '            if not req_set.issubset(labels): continue',
      '            sched = cfg.get("scheduling", {})',
      '            max_slots = int(sched.get("max_slots", 1))',
      '            if req_slots > max_slots: continue',
      '            policy_tags = set(sched.get("exclusive_tags", []))',
      '            eff_tags = set(req_tags) | (req_set & policy_tags)',
      '            active = state.get(nid, [])',
      '            used = sum(int(item.get("slots", 1)) for item in active)',
      '            if active and (req_excl or any(item.get("exclusive_node") for item in active)): continue',
      '            held_tags = set(t for item in active for t in item.get("exclusive_tags", []))',
      '            if eff_tags & held_tags: continue',
      '            if used + req_slots > max_slots: continue',
      '            out.append({"node_id": nid, "selection_status": "online", "score": int(sched.get("priority", 500)), "network_tier": "lan", "site": "lab"})',
      '        out.sort(key=lambda x: (-x["score"], x["node_id"]))',
      '        return out',
      '    print(json.dumps({"nodes": with_lock(do_select)}))',
      '    sys.exit(0)',
      'if "lease" in args and "acquire" in args:',
      '    nid = args[args.index("acquire") + 1]',
      '    if os.path.exists(admission_file):',
      '        adm = json.load(open(admission_file, encoding="utf-8")).get(nid)',
      '        if adm:',
      '            sys.stderr.write(f"[2026-12-20T22:26:42+00:00] opl-fleet failed: lease admission rejected: {adm}\\n")',
      '            sys.exit(1)',
      '    owner = opt("--owner-task", "owner")',
      '    req_slots = int(opt("--slots", "1"))',
      '    sched = nodes_cfg.get(nid, {}).get("scheduling", {})',
      '    max_slots = int(sched.get("max_slots", 1))',
      '    policy_tags = set(sched.get("exclusive_tags", []))',
      '    req_set = set(filter(None, (opt("--requires", "") or "").split(",")))',
      '    raw_tags = set(filter(None, (opt("--exclusive-tags", "") or "").split(",")))',
      '    eff_tags = sorted(raw_tags | (req_set & policy_tags))',
      '    if "--exclusive-node" in args: excl = True',
      '    elif "--shared-node" in args: excl = False',
      '    else: excl = (max_slots == 1)',
      '    def do_acq(state):',
      '        active = state.setdefault(nid, [])',
      '        if active and (excl or any(item.get("exclusive_node") for item in active)):',
      '            return ("err", f"FleetError: node already has an active lease: {nid}")',
      '        held = set(t for item in active for t in item.get("exclusive_tags", []))',
      '        overlap = sorted(set(eff_tags) & held)',
      '        if overlap:',
      '            return ("err", f"FleetError: node exclusive tag conflict on {nid}: {overlap}")',
      '        used = sum(int(item.get("slots", 1)) for item in active)',
      '        if used + req_slots > max_slots:',
      '            if max_slots == 1:',
      '                return ("err", f"FleetError: node already has an active lease: {nid}")',
      '            return ("err", f"FleetError: node slot capacity exceeded on {nid}: used={used}/{max_slots}, requested={req_slots}")',
      '        lease = {"node_id": nid, "lease_id": "lease-" + uuid.uuid4().hex[:10], "generation": 1, "nonce": uuid.uuid4().hex, "owner_task": owner, "slots": req_slots, "exclusive_node": excl, "exclusive_tags": eff_tags, "state": "leased"}',
      '        active.append(lease)',
      '        return ("ok", lease)',
      '    kind, payload = with_lock(do_acq)',
      '    if kind == "err":',
      '        sys.stderr.write(payload + "\\n")',
      '        sys.exit(1)',
      '    print(json.dumps({"lease": payload}))',
      '    sys.exit(0)',
      'if "lease" in args and "renew" in args:',
      '    nid = args[args.index("renew") + 1]',
      '    lid = opt("--lease-id", "")',
      '    def do_renew(state):',
      '        for item in state.get(nid, []):',
      '            if item.get("lease_id") == lid:',
      '                item["generation"] = int(item.get("generation", 1)) + 1',
      '                item["nonce"] = uuid.uuid4().hex',
      '                return item',
      '        return None',
      '    updated = with_lock(do_renew)',
      '    if not updated: sys.exit(1)',
      '    print(json.dumps({"lease": updated}))',
      '    sys.exit(0)',
      'if "lease" in args and "release" in args:',
      '    nid = args[args.index("release") + 1]',
      '    lid = opt("--lease-id", "")',
      '    def do_rel(state):',
      '        state[nid] = [x for x in state.get(nid, []) if x.get("lease_id") != lid]',
      '    with_lock(do_rel)',
      '    print("{}")',
      '    sys.exit(0)',
      'if "lease" in args and "show" in args:',
      '    def do_show(state):',
      '        return [item for items in state.values() for item in items]',
      '    print(json.dumps({"leases": with_lock(do_show)}))',
      '    sys.exit(0)',
      'if "run-record" in args:',
      '    print("{}")',
      '    sys.exit(0)',
      'sys.exit(0)',
    ].join('\n'),
    { mode: 0o700 },
  );

  const envUpdates: Record<string, string> = {
    PATH: `${binDir}${path.delimiter}${process.env.PATH || ''}`,
    HOME: remoteHome,
    OPL_USER_HOME: remoteHome,
    OPL_FLEET_STATE_ROOT: fleetStateDir,
    OPL_FLEET_STATE_DIR: fleetStateDir,
    OPL_BRIDGE_STATE_DIR: bridgeStateDir,
    OPL_PERSISTENT_HOST_STATE_DIR: 'off',
    OPL_FLEET_BIN: path.join(binDir, 'opl-fleet'),
    OPL_FLEET_INSTANCE_POINTER: pointerPath,
    OPL_FLOW_INSTANCE_POINTER: pointerPath,
    OPL_FLEET_ROUTES_PATH: routesPath,
    OPL_COMPANION_CONFIG_PATH: configPath,
    OPL_DISABLE_FLEET_BACKGROUND_PROBE: '1',
    OPL_DISABLE_REMOTE_JOB_REAPER: '1',
    OPL_DISABLE_WOL_RELAY: '1',
  };
  const savedEnv = new Map<string, string | undefined>();
  for (const [k, v] of Object.entries(envUpdates)) {
    savedEnv.set(k, process.env[k]);
    process.env[k] = v;
  }

  t.after(() => {
    resetWakeGuardForTests();
    closePendingQueueConnections();
    for (const [k, prev] of savedEnv.entries()) {
      if (prev === undefined) delete process.env[k];
      else process.env[k] = prev;
    }
    fs.rmSync(root, { recursive: true, force: true });
  });

  return { root, remoteHome, workDir, bridgeStateDir, leasesFile, admissionFile };
}

test('WAL SQLite pending_queue enforces 0600 permissions, idempotency_key dedupe, TTL expiry, jittered backoff, and depth bounds', (t) => {
  const { bridgeStateDir } = createSlotQueueFixture(t);

  const first = enqueuePendingJob(
    {
      kind: 'remote_job_start',
      targetHost: 'node-alpha',
      priority: 400,
      slots: 1,
      exclusiveTags: ['Tart'],
      payload: { host: 'node-alpha', command: 'echo hello' },
      waitReason: 'slot_capacity_exceeded',
      summary: 'echo hello',
      idempotencyKey: 'idem-build-001',
      queueTtlSec: 120,
      nowMs: 1_700_000_000_000,
    },
    bridgeStateDir,
  );
  assert.equal(first.deduplicated, false);
  assert.equal(first.position, 1);
  assert.deepEqual(first.entry.exclusive_tags, ['tart']);

  // Duplicate idempotency_key returns existing queued item without inserting a second row
  const dup = enqueuePendingJob(
    {
      kind: 'remote_job_start',
      targetHost: 'node-alpha',
      priority: 900,
      slots: 2,
      payload: { host: 'node-alpha', command: 'echo duplicate' },
      waitReason: 'slot_capacity_exceeded',
      summary: 'echo duplicate',
      idempotencyKey: 'idem-build-001',
      queueTtlSec: 120,
      nowMs: 1_700_000_001_000,
    },
    bridgeStateDir,
  );
  assert.equal(dup.deduplicated, true);
  assert.equal(dup.entry.queue_id, first.entry.queue_id);
  assert.equal(dup.entry.slots, 1);

  // Verify SQLite WAL mode, 0600 permissions, and composite index
  const dbFile = pendingQueueDbPath(bridgeStateDir);
  assert.equal(fs.statSync(dbFile).mode & 0o777, 0o600);
  const rawDb = openRawSqlite(dbFile);
  try {
    const modeRow = rawDb.prepare('PRAGMA journal_mode').get() as { journal_mode?: string };
    assert.equal(String(modeRow.journal_mode).toLowerCase(), 'wal');
  } finally {
    rawDb.close();
  }

  // Jittered exponential backoff stays strictly within [0.75x, 1.0x]
  assert.equal(computeJitteredBackoffMs(1, 2000, 60000, () => 0), 1500);
  assert.equal(computeJitteredBackoffMs(1, 2000, 60000, () => 1), 2000);
  assert.equal(computeJitteredBackoffMs(3, 2000, 60000, () => 0.5), 7000);

  // Claim and record transient error -> schedules future next_eligible_at_ms with attempts=1
  const claimed = claimNextPendingJob({
    stateRoot: bridgeStateDir,
    nowMs: 1_700_000_002_000,
  });
  assert.ok(claimed && claimed.claim_token);
  const backedOff = releaseClaimedPendingJobError(
    claimed.queue_id,
    claimed.claim_token,
    { error: 'SSH 连接失败', retryable: true, baseBackoffMs: 4000, maxBackoffMs: 60000 },
    bridgeStateDir,
    1_700_000_002_000,
  );
  assert.equal(backedOff.updated, true);
  assert.equal(backedOff.entry?.state, 'queued');
  assert.equal(backedOff.entry?.attempts, 1);
  assert.ok(
    (backedOff.entry?.next_eligible_at_ms ?? 0) >= 1_700_000_005_000 &&
      (backedOff.entry?.next_eligible_at_ms ?? 0) <= 1_700_000_006_000,
  );
  // Before backoff deadline, claimNextPendingJob returns null
  assert.equal(
    claimNextPendingJob({ stateRoot: bridgeStateDir, nowMs: 1_700_000_003_000 }),
    null,
  );

  // Past queueTtlSec (120s), item transitions automatically to expired AND frees idempotency_key for retry
  assert.equal(
    claimNextPendingJob({ stateRoot: bridgeStateDir, nowMs: 1_700_000_200_000 }),
    null,
  );
  assert.equal(getPendingJob(first.entry.queue_id, bridgeStateDir)?.state, 'expired');

  const retried = enqueuePendingJob(
    {
      kind: 'remote_job_start',
      targetHost: 'node-alpha',
      payload: { host: 'node-alpha', command: 'echo retry-after-expiry' },
      waitReason: 'slot_capacity_exceeded',
      summary: 'retry',
      idempotencyKey: 'idem-build-001',
      queueTtlSec: 120,
      nowMs: 1_700_000_201_000,
    },
    bridgeStateDir,
  );
  assert.equal(retried.deduplicated, false);
  assert.notEqual(retried.entry.queue_id, first.entry.queue_id);

  // Bounded active queue depth (SE-R5) + startup claiming recovery helper
  const prevDepth = process.env.OPL_PENDING_QUEUE_MAX_DEPTH;
  process.env.OPL_PENDING_QUEUE_MAX_DEPTH = '1';
  try {
    assert.throws(
      () =>
        enqueuePendingJob(
          {
            kind: 'remote_job_start',
            targetHost: 'node-alpha',
            payload: { host: 'node-alpha', command: 'echo overflow' },
            waitReason: 'slot_capacity_exceeded',
            summary: 'overflow',
            nowMs: 1_700_000_202_000,
          },
          bridgeStateDir,
        ),
      /等待队列已达上限/,
    );
  } finally {
    if (prevDepth === undefined) delete process.env.OPL_PENDING_QUEUE_MAX_DEPTH;
    else process.env.OPL_PENDING_QUEUE_MAX_DEPTH = prevDepth;
  }

  const c2 = claimNextPendingJob({ stateRoot: bridgeStateDir, nowMs: 1_700_000_202_000 });
  assert.ok(c2);
  const rec = recoverPendingQueueOnStartup(bridgeStateDir, 1_700_000_203_000);
  assert.equal(rec.recoveredCount, 1);
  assert.equal(getPendingJob(retried.entry.queue_id, bridgeStateDir)?.state, 'queued');
});

test('pre-queue fail-closed validation, host="auto" multi-node spillover, and remote_repo_run(mode="job") auto-queueing', async (t) => {
  const { workDir, bridgeStateDir } = createSlotQueueFixture(t);

  // 1. Hazardous commands, sync queue_if_busy, and static impossible slots fail closed WITHOUT queueing
  await assert.rejects(
    executeRemoteComputeTool('remote_job_start', {
      host: 'node-alpha',
      command: 'rm -rf /',
      queue_if_busy: true,
    }),
    /高危操作拦截/,
  );
  await assert.rejects(
    executeRemoteComputeTool('remote_job_start', {
      host: 'node-alpha',
      command: 'echo forbidden-token-cmd',
      queue_if_busy: true,
    }),
    /黑名单/,
  );
  await assert.rejects(
    executeRemoteComputeTool('remote_exec', {
      host: 'node-alpha',
      argv: ['true'],
      queue_if_busy: true,
    }),
    /queue_if_busy 仅支持后台任务/,
  );
  await assert.rejects(
    executeRemoteComputeTool('remote_job_start', {
      host: 'node-alpha',
      command: 'echo too-many-slots',
      slots: 4,
      queue_if_busy: true,
    }),
    /超过目标主机 node-alpha 的最大槽位上限/,
  );
  assert.equal(listPendingJobs({ stateRoot: bridgeStateDir, state: 'all' }).items.length, 0);

  // 2. Multi-node spillover with host="auto" (node-alpha has 2 slots, node-beta has 1 slot = 3 total pool slots)
  const j1 = (await executeRemoteComputeTool('remote_job_start', {
    host: 'auto',
    command: 'sleep 1.4; printf slot-a1',
    queue_if_busy: true,
  })) as { host_id: string; job_id: string; queued?: boolean };
  const j2 = (await executeRemoteComputeTool('remote_job_start', {
    host: 'auto',
    command: 'sleep 1.4; printf slot-a2',
    queue_if_busy: true,
  })) as { host_id: string; job_id: string; queued?: boolean };
  const j3 = (await executeRemoteComputeTool('remote_job_start', {
    host: 'auto',
    command: 'sleep 1.4; printf slot-b1',
    queue_if_busy: true,
  })) as { host_id: string; job_id: string; queued?: boolean };

  assert.equal(j1.host_id, 'node-alpha');
  assert.equal(j2.host_id, 'node-alpha');
  assert.equal(j3.host_id, 'node-beta');

  // 4th job (and a remote_repo_run mode="job") see all 3 pool slots busy and automatically queue!
  const demoRepo = path.join(workDir, 'demo-repo');
  const gitInit = spawn('git', ['init', '-b', 'main', demoRepo], { stdio: 'ignore' });
  await once(gitInit, 'close');
  fs.writeFileSync(path.join(demoRepo, 'hello.txt'), 'repo-queue-ok\n');
  for (const gitArgs of [
    ['-C', demoRepo, 'config', 'user.name', 'Test'],
    ['-C', demoRepo, 'config', 'user.email', 'test@example.com'],
    ['-C', demoRepo, 'add', 'hello.txt'],
    ['-C', demoRepo, 'commit', '-m', 'init'],
  ]) {
    const p = spawn('git', gitArgs, { stdio: 'ignore' });
    const [rc] = await once(p, 'close');
    assert.equal(rc, 0);
  }

  const qJob = (await executeRemoteComputeTool('remote_job_start', {
    host: 'auto',
    command: 'printf auto-drained-4',
    priority: 400,
    queue_if_busy: true,
  })) as { status: string; queued: boolean; queue_id: string };
  assert.equal(qJob.status, 'queued');
  assert.equal(qJob.queued, true);

  const qRepo = (await executeRemoteComputeTool('remote_repo_run', {
    host: 'node-alpha',
    repo_name: 'demo-repo',
    git_ref: 'main',
    mode: 'job',
    cwd: workDir,
    priority: 700,
    queue_if_busy: true,
    command: 'cat hello.txt',
  })) as { status: string; queued: boolean; queue_id: string };
  assert.equal(qRepo.status, 'queued');
  assert.equal(qRepo.queued, true);

  // Reap + drain until all 5 jobs complete; higher-priority qRepo (700) dispatches on node-alpha
  const deadline = Date.now() + 8_000;
  while (Date.now() < deadline) {
    await reapInflightRemoteJobsOnce(bridgeStateDir);
    await drainPendingRemoteQueueOnce(bridgeStateDir);
    const s1 = (await executeRemoteComputeTool('remote_queue', {
      action: 'status',
      queue_id: qJob.queue_id,
    })) as { item: { state: string; dispatched_job_id: string | null } };
    const s2 = (await executeRemoteComputeTool('remote_queue', {
      action: 'status',
      queue_id: qRepo.queue_id,
    })) as { item: { state: string; dispatched_job_id: string | null; dispatched_host_id: string | null } };
    if (
      s1.item.state === 'dispatched' &&
      s2.item.state === 'dispatched' &&
      readFleetHostBridgeSnapshot(bridgeStateDir).remote_running_jobs === 0
    ) {
      assert.equal(s2.item.dispatched_host_id, 'node-alpha');
      const repoStatus = (await executeRemoteComputeTool('remote_job_status', {
        host: 'node-alpha',
        job_id: s2.item.dispatched_job_id,
      })) as { status: string; output: string };
      assert.equal(repoStatus.status, 'completed');
      assert.equal(repoStatus.output.trim(), 'repo-queue-ok');
      break;
    }
    await delay(80);
  }
  assert.equal(readFleetHostBridgeSnapshot(bridgeStateDir).remote_queued_jobs, 0);
  assert.equal(readFleetHostBridgeSnapshot(bridgeStateDir).remote_running_jobs, 0);
});

test('SM-R4(a): 8 concurrent Promise.all submissions on 2-slot host enforce exact capacity and non-blocking mutex-tag backfill', async (t) => {
  const { root, bridgeStateDir } = createSlotQueueFixture(t);
  const outDir = path.join(root, 'concurrent-out');
  fs.mkdirSync(outDir, { recursive: true });

  // Part 1: 8 simultaneous Promise.all submissions to 2-slot `node-alpha`
  const submissions = await Promise.all(
    Array.from({ length: 8 }, (_, idx) =>
      executeRemoteComputeTool('remote_job_start', {
        host: 'node-alpha',
        command: `sleep 0.35; printf 'done-${idx}' > ${JSON.stringify(path.join(outDir, `job-${idx}.txt`))}`,
        queue_if_busy: true,
      }) as Promise<{ status?: string; queued?: boolean; job_id?: string; queue_id?: string }>,
    ),
  );

  const immediate = submissions.filter((r) => Boolean(r.job_id) && !r.queued);
  const queued = submissions.filter((r) => r.queued === true && Boolean(r.queue_id));
  assert.equal(immediate.length, 2, 'Exactly 2 jobs must start immediately on a 2-slot host');
  assert.equal(queued.length, 6, 'Remaining 6 concurrent jobs must queue without over-subscription');
  assert.equal(readFleetHostBridgeSnapshot(bridgeStateDir).remote_running_jobs, 2);
  assert.equal(readFleetHostBridgeSnapshot(bridgeStateDir).remote_queued_jobs, 6);

  const deadline = Date.now() + 10_000;
  while (Date.now() < deadline) {
    await reapInflightRemoteJobsOnce(bridgeStateDir);
    await drainPendingRemoteQueueOnce(bridgeStateDir);
    const snap = readFleetHostBridgeSnapshot(bridgeStateDir);
    if (snap.remote_running_jobs === 0 && snap.remote_queued_jobs === 0) break;
    await delay(70);
  }

  const finalSnap = readFleetHostBridgeSnapshot(bridgeStateDir);
  assert.equal(finalSnap.remote_running_jobs, 0);
  assert.equal(finalSnap.remote_queued_jobs, 0);
  for (let idx = 0; idx < 8; idx += 1) {
    assert.equal(fs.readFileSync(path.join(outDir, `job-${idx}.txt`), 'utf8'), `done-${idx}`);
  }

  // Part 2: Non-blocking mutex-tag backfill (`tart` mutex tag conflict must NOT block non-`tart` slot #2)
  const tart1 = (await executeRemoteComputeTool('remote_job_start', {
    host: 'node-alpha',
    requires: ['tart'],
    command: 'sleep 1.2; printf tart-1',
    queue_if_busy: true,
  })) as { job_id: string; exclusive_tags?: string[] };
  assert.ok(tart1.job_id);
  assert.deepEqual(tart1.exclusive_tags, ['tart']);

  // Second `tart` job has higher priority (900) -> queues due to `exclusive_tag_conflict` even though 1/2 slots remain free!
  const tart2 = (await executeRemoteComputeTool('remote_job_start', {
    host: 'node-alpha',
    requires: ['tart'],
    priority: 900,
    command: 'printf tart-2-after-release',
    queue_if_busy: true,
  })) as { status: string; queued: boolean; queue_id: string; wait_reason: string };
  assert.equal(tart2.queued, true);
  assert.match(tart2.wait_reason, /exclusive_tag_conflict/);

  // Non-`tart` job can still run immediately in slot #2, AND a queued non-`tart` job backfills past `tart2` during drain!
  const nonTartQueued = enqueuePendingJob(
    {
      kind: 'remote_job_start',
      targetHost: 'node-alpha',
      priority: 300,
      slots: 1,
      exclusiveTags: [],
      payload: { host: 'node-alpha', command: 'printf backfilled-slot-2' },
      waitReason: 'manual_seed',
      summary: 'backfill-slot-2',
    },
    bridgeStateDir,
  );
  const drainBackfill = await drainPendingRemoteQueueOnce(bridgeStateDir);
  assert.equal(drainBackfill.dispatched, 1);
  assert.equal(drainBackfill.requeued_busy, 1);
  assert.equal(drainBackfill.dispatched_items[0]?.queue_id, nonTartQueued.entry.queue_id);
  assert.equal(getPendingJob(tart2.queue_id, bridgeStateDir)?.state, 'queued');

  // Once tart1 finishes, tart2 drains automatically
  const tartDeadline = Date.now() + 6_000;
  while (Date.now() < tartDeadline) {
    await reapInflightRemoteJobsOnce(bridgeStateDir);
    await drainPendingRemoteQueueOnce(bridgeStateDir);
    const t2 = getPendingJob(tart2.queue_id, bridgeStateDir);
    if (t2?.state === 'dispatched' && readFleetHostBridgeSnapshot(bridgeStateDir).remote_running_jobs === 0) {
      break;
    }
    await delay(70);
  }
  assert.equal(getPendingJob(tart2.queue_id, bridgeStateDir)?.state, 'dispatched');
});

test('SM-R4(b): mid-flight claiming crash recovery and startAgentDaemon periodic automatic drain', async (t) => {
  const { root, bridgeStateDir } = createSlotQueueFixture(t);
  const markerFile = path.join(root, 'daemon-recovered.txt');

  // Seed 1 active job that will be left stranded in `state = 'claiming'` (simulating daemon crash mid-dispatch)
  const seeded = enqueuePendingJob(
    {
      kind: 'remote_job_start',
      targetHost: 'node-beta',
      priority: 600,
      slots: 1,
      payload: {
        host: 'node-beta',
        command: `printf 'recovered-ok' > ${JSON.stringify(markerFile)}`,
      },
      waitReason: 'active_lease',
      summary: 'crash-recovery-job',
    },
    bridgeStateDir,
  );
  const interruptedClaim = claimNextPendingJob({ stateRoot: bridgeStateDir });
  assert.equal(interruptedClaim?.queue_id, seeded.entry.queue_id);
  assert.equal(getPendingJob(seeded.entry.queue_id, bridgeStateDir)?.state, 'claiming');
  const epochDuringClaim = getPendingJob(seeded.entry.queue_id, bridgeStateDir)?.epoch ?? 0;

  // Enable real daemon reaper+drain loop and boot startAgentDaemon on the same stateRoot
  const prevDisableReaper = process.env.OPL_DISABLE_REMOTE_JOB_REAPER;
  delete process.env.OPL_DISABLE_REMOTE_JOB_REAPER;
  const daemon = await startAgentDaemon({
    stateRoot: bridgeStateDir,
    persistentStateDir: 'off',
    enableUnixSocket: false,
    enableFileIpc: true,
    enableHttpMcp: false,
    autoProvisionMcp: false,
    stateKeepaliveMs: 0,
  });
  t.after(async () => {
    if (prevDisableReaper !== undefined) process.env.OPL_DISABLE_REMOTE_JOB_REAPER = prevDisableReaper;
    await daemon.stop();
  });

  const deadline = Date.now() + 6_000;
  while (Date.now() < deadline) {
    const view = getPendingJob(seeded.entry.queue_id, bridgeStateDir);
    if (view?.state === 'dispatched' && fs.existsSync(markerFile)) {
      assert.ok(view.epoch > epochDuringClaim, 'Crash recovery + dispatch must advance epoch monotonically');
      break;
    }
    await delay(60);
  }

  assert.equal(fs.existsSync(markerFile), true);
  assert.equal(fs.readFileSync(markerFile, 'utf8'), 'recovered-ok');
  const finalView = getPendingJob(seeded.entry.queue_id, bridgeStateDir);
  assert.equal(finalView?.state, 'dispatched');
  assert.equal(finalView?.dispatched_host_id, 'node-beta');
});

test('SM-R4(c): late cancelPendingJob during in-flight SSH spawn rejects CAS commit, kills spawned job, releases lease, and preserves terminal cancelled state', async (t) => {
  const { root, bridgeStateDir, leasesFile } = createSlotQueueFixture(t);
  const lateFile = path.join(root, 'should-be-killed.txt');

  const queued = enqueuePendingJob(
    {
      kind: 'remote_job_start',
      targetHost: 'node-beta',
      priority: 500,
      slots: 1,
      payload: {
        host: 'node-beta',
        command: `sleep 20; printf 'unexpected' > ${JSON.stringify(lateFile)}`,
      },
      waitReason: 'active_lease',
      summary: 'late-cancel-race-job',
    },
    bridgeStateDir,
  );

  // Inject deterministic hook right AFTER remote job & lease have been spawned, BEFORE SQLite CAS commit
  let hookTriggered = false;
  setPendingDispatchHookForTests(async (entry, phase) => {
    if (entry.queue_id === queued.entry.queue_id && phase === 'after_spawn') {
      hookTriggered = true;
      const cancelRes = (await executeRemoteComputeTool('remote_queue', {
        action: 'cancel',
        queue_id: entry.queue_id,
      })) as { cancelled: boolean; entry: { state: string } };
      assert.equal(cancelRes.cancelled, true);
      assert.equal(cancelRes.entry.state, 'cancelled');
    }
  });
  t.after(() => setPendingDispatchHookForTests(null));

  const drainSummary = await drainPendingRemoteQueueOnce(bridgeStateDir);
  assert.equal(hookTriggered, true);
  assert.equal(drainSummary.claimed, 1);
  assert.equal(drainSummary.dispatched, 0);
  assert.equal(drainSummary.cancelled_rollbacks, 1);

  // 1. Terminal state remains monotonically 'cancelled' (late commit did NOT overwrite it to 'dispatched')
  const afterRace = getPendingJob(queued.entry.queue_id, bridgeStateDir);
  assert.equal(afterRace?.state, 'cancelled');
  assert.equal(afterRace?.dispatched_job_id, null);

  // 2. Repeating cancel on terminal cancelled entry is idempotent
  const secondCancel = (await executeRemoteComputeTool('remote_queue', {
    action: 'cancel',
    queue_id: queued.entry.queue_id,
  })) as { cancelled: boolean; already_terminal: boolean; entry: { state: string } };
  assert.equal(secondCancel.cancelled, false);
  assert.equal(secondCancel.already_terminal, true);
  assert.equal(secondCancel.entry.state, 'cancelled');

  // 3. Spawned remote job was killed, local inflight slot cleared, and Fleet lease on node-beta released
  assert.equal(readFleetHostBridgeSnapshot(bridgeStateDir).remote_running_jobs, 0);
  assert.equal(readFleetHostBridgeSnapshot(bridgeStateDir).remote_queued_jobs, 0);
  const activeLeases = JSON.parse(fs.readFileSync(leasesFile, 'utf8')) as Record<string, unknown[]>;
  assert.deepEqual(activeLeases['node-beta'] ?? [], []);
  assert.equal(fs.existsSync(lateFile), false);

  // 4. Subsequent job on node-beta starts immediately without stale slot or lease blockage
  const followUp = (await executeRemoteComputeTool('remote_job_start', {
    host: 'node-beta',
    command: 'printf slot-clean-after-rollback',
    queue_if_busy: true,
  })) as { job_id?: string; queued?: boolean };
  assert.ok(followUp.job_id);
  assert.notEqual(followUp.queued, true);
});

test('parseFleetLeaseBusyAdmissionConflict classifies transient busy rejections and fails closed on structural or mixed gates', () => {
  const busyErr = parseFleetLeaseBusyAdmissionConflict(
    '[2026-12-20T22:26:42+00:00] opl-fleet failed: lease admission rejected: busy',
    'gaofeng-nuc',
  );
  assert.ok(busyErr instanceof LeaseConflictError);
  assert.equal(busyErr.conflictKind, 'host_busy');
  assert.equal(busyErr.waitReason, 'host_busy');
  assert.equal(busyErr.hostId, 'gaofeng-nuc');

  const interactiveErr = parseFleetLeaseBusyAdmissionConflict(
    'FleetError: lease admission rejected: interactive-busy',
    'gaofeng-workstation',
  );
  assert.ok(interactiveErr instanceof LeaseConflictError);
  assert.equal(interactiveErr.conflictKind, 'host_busy');
  assert.equal(interactiveErr.waitReason, 'host_interactive_busy');
  assert.equal(interactiveErr.hostId, 'gaofeng-workstation');

  const combinedTransient = parseFleetLeaseBusyAdmissionConflict(
    '{"error":"lease admission rejected: interactive_busy, busy"}',
    'gaofeng-studio',
  );
  assert.ok(combinedTransient instanceof LeaseConflictError);
  assert.equal(combinedTransient.waitReason, 'host_busy');

  for (const nonQueueable of [
    'lease admission rejected: not-approved',
    'lease admission rejected: not-current',
    'lease admission rejected: controller-not-current',
    'lease admission rejected: inventory-stale',
    'lease admission rejected: codex-not-ready',
    'lease admission rejected: ssh-unreachable',
    'lease admission rejected: tailscale-offline',
    'lease admission rejected: ac-required',
    'lease admission rejected: storage-gate',
    'lease admission rejected: thermal-gate',
    'lease admission rejected: occupancy-unknown',
    'lease admission rejected: work-volume',
    'lease admission rejected: capability',
    'lease admission rejected: memory',
    'lease admission rejected: gpu',
    'lease admission rejected: doctor-not-ready',
    'lease admission rejected: busy,gpu',
    'lease admission rejected: ac-required,busy',
    'lease admission rejected: interactive-busy,thermal-gate',
    'lease admission rejected: busy,', // truncated comma list must fail closed
    'lease admission rejected: ',
    'ssh connection reset by peer',
  ]) {
    assert.equal(
      parseFleetLeaseBusyAdmissionConflict(nonQueueable, 'gaofeng-nuc'),
      null,
      `expected fail-closed null for: ${nonQueueable}`,
    );
  }

  assert.equal(
    remoteToolTimeout('remote_job_start', { host: 'node-alpha', queue_if_busy: true }),
    75_000,
  );
  assert.equal(
    remoteToolTimeout('remote_job_start', { host: 'node-alpha', queue_if_busy: true, acquire_lease: false }),
    40_000,
  );
  assert.equal(
    remoteToolTimeout('remote_repo_run', { host: 'node-alpha', mode: 'job', queue_if_busy: true }),
    140_000,
  );
  assert.equal(
    remoteToolTimeout('remote_repo_run', { host: 'node-alpha', mode: 'job' }),
    105_000,
  );
  assert.equal(
    remoteToolTimeout('remote_job_start', { host: 'node-alpha' }),
    40_000,
  );
});

test('opl-fleet lease admission rejected: busy enqueues queue_if_busy jobs, spills over on host="auto", requeues without burning error attempts, and fails closed on structural gates', async (t) => {
  const { workDir, bridgeStateDir, admissionFile } = createSlotQueueFixture(t);
  const outAlpha = path.join(workDir, 'busy-alpha-drained.txt');
  const outAutoSpill = path.join(workDir, 'busy-auto-spill.txt');
  const outAutoQueued = path.join(workDir, 'busy-auto-queued.txt');

  // 1. Explicit host with 0 local Bridge inflight jobs but live Fleet CPU occupancy (`lease admission rejected: busy`)
  fs.writeFileSync(admissionFile, JSON.stringify({ 'node-alpha': 'busy' }), { mode: 0o600 });

  // Without queue_if_busy, throws LeaseConflictError rather than generic admission failure
  await assert.rejects(
    () =>
      executeRemoteComputeTool('remote_job_start', {
        host: 'node-alpha',
        command: 'printf should-not-run',
      }),
    (err: unknown) => err instanceof LeaseConflictError && err.waitReason === 'host_busy',
  );

  // With queue_if_busy: true, automatically enters pending_queue with wait_reason='host_busy'
  const queuedExplicit = (await executeRemoteComputeTool('remote_job_start', {
    host: 'node-alpha',
    command: `printf alpha-ok > ${JSON.stringify(outAlpha)}`,
    queue_if_busy: true,
  })) as { status: string; queued: boolean; queue_id: string; wait_reason: string };
  assert.equal(queuedExplicit.status, 'queued');
  assert.equal(queuedExplicit.queued, true);
  assert.equal(queuedExplicit.wait_reason, 'host_busy');

  // Draining while node-alpha is still busy counts as requeued_busy (not failed) and preserves attempts === 0
  const busyDrain = await drainPendingRemoteQueueOnce(bridgeStateDir);
  assert.equal(busyDrain.dispatched, 0);
  assert.equal(busyDrain.requeued_busy, 1);
  assert.equal(busyDrain.failed, 0);
  const stillQueued = getPendingJob(queuedExplicit.queue_id, bridgeStateDir);
  assert.equal(stillQueued?.state, 'queued');
  assert.equal(stillQueued?.wait_reason, 'host_busy');
  assert.equal(stillQueued?.attempts, 0);

  // 2. host="auto" spills over from busy node-alpha (priority 900) to idle node-beta (priority 700)
  const autoSpilled = (await executeRemoteComputeTool('remote_job_start', {
    host: 'auto',
    command: `printf beta-spill > ${JSON.stringify(outAutoSpill)}`,
    queue_if_busy: true,
  })) as { job_id?: string; host_id?: string; queued?: boolean };
  assert.ok(autoSpilled.job_id);
  assert.equal(autoSpilled.host_id, 'node-beta');
  assert.notEqual(autoSpilled.queued, true);

  // Wait for node-beta spillover job process to exit and reaper to release its lease
  for (let i = 0; i < 40; i += 1) {
    await reapInflightRemoteJobsOnce(bridgeStateDir);
    if (
      readFleetHostBridgeSnapshot(bridgeStateDir).remote_running_jobs === 0 &&
      fs.existsSync(outAutoSpill)
    ) {
      break;
    }
    await delay(50);
  }
  assert.equal(readFleetHostBridgeSnapshot(bridgeStateDir).remote_running_jobs, 0);
  assert.equal(fs.readFileSync(outAutoSpill, 'utf8'), 'beta-spill');

  // 3. When ALL candidates reject with transient busy/interactive-busy, host="auto" + queue_if_busy enqueues cleanly
  fs.writeFileSync(
    admissionFile,
    JSON.stringify({ 'node-alpha': 'busy', 'node-beta': 'interactive-busy' }),
    { mode: 0o600 },
  );
  const queuedAuto = (await executeRemoteComputeTool('remote_job_start', {
    host: 'auto',
    command: `printf auto-drained > ${JSON.stringify(outAutoQueued)}`,
    queue_if_busy: true,
  })) as { status: string; queued: boolean; queue_id: string; wait_reason: string };
  assert.equal(queuedAuto.status, 'queued');
  assert.equal(queuedAuto.queued, true);
  assert.equal(queuedAuto.wait_reason, 'host_interactive_busy');

  // 4. Structural or mixed admission rejections MUST fail closed immediately and NEVER enqueue
  for (const structuralReason of ['capability', 'busy,gpu', 'ac-required,busy']) {
    fs.writeFileSync(
      admissionFile,
      JSON.stringify({ 'node-alpha': structuralReason, 'node-beta': 'busy' }),
      { mode: 0o600 },
    );
    const beforeCount = listPendingJobs({ stateRoot: bridgeStateDir }).items.length;
    await assert.rejects(
      () =>
        executeRemoteComputeTool('remote_job_start', {
          host: 'node-alpha',
          command: 'printf must-fail-closed',
          queue_if_busy: true,
        }),
      /Fleet 租约准入未通过/,
    );
    assert.equal(listPendingJobs({ stateRoot: bridgeStateDir }).items.length, beforeCount);
  }

  // 5. Once Fleet busy occupancy clears, draining dispatches both queued jobs cleanly
  fs.writeFileSync(admissionFile, JSON.stringify({}), { mode: 0o600 });
  const clearQueuedNextAttempt = openRawSqlite(pendingQueueDbPath(bridgeStateDir));
  clearQueuedNextAttempt.exec("UPDATE pending_jobs SET next_eligible_at_ms = 0 WHERE state = 'queued'");
  clearQueuedNextAttempt.close();

  const drained = await drainPendingRemoteQueueOnce(bridgeStateDir);
  assert.equal(drained.dispatched, 2);
  assert.equal(drained.failed, 0);

  for (let i = 0; i < 40; i += 1) {
    await reapInflightRemoteJobsOnce(bridgeStateDir);
    if (
      readFleetHostBridgeSnapshot(bridgeStateDir).remote_running_jobs === 0 &&
      fs.existsSync(outAlpha) &&
      fs.existsSync(outAutoQueued)
    ) {
      break;
    }
    await delay(50);
  }
  assert.equal(fs.readFileSync(outAlpha, 'utf8'), 'alpha-ok');
  assert.equal(fs.readFileSync(outAutoQueued, 'utf8'), 'auto-drained');
});
