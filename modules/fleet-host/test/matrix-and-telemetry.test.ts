import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import test from 'node:test';
import { startAgentDaemon } from '../src/agent-daemon.ts';
import { startCockpitMatrixRelay } from '../src/cockpit-matrix-relay.ts';
import { MatrixStreamBus, type MatrixEventEnvelope } from '../src/matrix-bus.ts';
import { computeBspRects } from '../src/matrix-ui.ts';
import { executeRemoteComputeTool } from '../src/remote-compute.ts';
import {
  classifyTaskCategory,
  extractFailureExcerpt,
  extractWorkerMetricsTrailer,
  inferAdvisoryPrefer,
  redactStreamSecrets,
} from '../src/task-telemetry.ts';
import { JobManager } from '../src/job-store.ts';

test('computeBspRects conserves 100% viewport area with zero overlap across 1..6 panes and aspect ratios', () => {
  assert.deepEqual(computeBspRects([]), []);

  for (const aspect of [16 / 9, 4 / 3, 9 / 16]) {
    for (let n = 1; n <= 6; n++) {
      const ids = Array.from({ length: n }, (_, i) => `pane-${i + 1}`);
      const rects = computeBspRects(ids, aspect);
      assert.equal(rects.length, n);
      assert.deepEqual(
        rects.map((r) => r.id),
        ids,
      );

      let areaSum = 0;
      for (const r of rects) {
        assert.ok(r.x >= 0 && r.y >= 0, `negative origin: ${JSON.stringify(r)}`);
        assert.ok(r.w > 0 && r.h > 0, `non-positive size: ${JSON.stringify(r)}`);
        assert.ok(r.x + r.w <= 100.01 && r.y + r.h <= 100.01, `out of bounds: ${JSON.stringify(r)}`);
        areaSum += r.w * r.h;
      }
      assert.ok(
        Math.abs(areaSum - 10_000) < 5,
        `expected total area ~10000 for n=${n}, aspect=${aspect}, got ${areaSum}`,
      );

      // Pairwise non-overlap check (allow 0.02 rounding epsilon on shared edges)
      for (let i = 0; i < rects.length; i++) {
        for (let j = i + 1; j < rects.length; j++) {
          const a = rects[i];
          const b = rects[j];
          const separated =
            a.x + a.w <= b.x + 0.02 ||
            b.x + b.w <= a.x + 0.02 ||
            a.y + a.h <= b.y + 0.02 ||
            b.y + b.h <= a.y + 0.02;
          assert.equal(separated, true, `overlap between ${JSON.stringify(a)} and ${JSON.stringify(b)}`);
        }
      }
    }
  }
});

test('task-telemetry classifies 10 buckets, infers advisory prefer, strips metrics trailer, and redacts secrets', () => {
  assert.equal(classifyTaskCategory('pytest -n auto tests/'), 'test');
  assert.equal(classifyTaskCategory('npm run typecheck && ruff check .'), 'lint_typecheck');
  assert.equal(classifyTaskCategory('swift build -c release'), 'build');
  assert.equal(classifyTaskCategory('docker buildx build -t app:v1 .'), 'docker_container');
  assert.equal(classifyTaskCategory('torchrun --nproc_per_node=1 train.py'), 'gpu_ml');
  assert.equal(classifyTaskCategory('ffmpeg -i in.mov out.mp4'), 'media_render');
  assert.equal(classifyTaskCategory('git status --short'), 'git_sync');
  assert.equal(classifyTaskCategory('gcloud compute instances list'), 'deploy_ops');
  assert.equal(classifyTaskCategory('uname -a'), 'probe_diag');
  assert.equal(classifyTaskCategory('python3 scripts/custom_etl.py'), 'general');

  assert.deepEqual(inferAdvisoryPrefer('torchrun eval.py'), ['gpu']);
  assert.deepEqual(inferAdvisoryPrefer('xcodebuild -scheme App'), ['apple-gui']);
  assert.deepEqual(inferAdvisoryPrefer('systemctl status nginx'), ['linux']);
  assert.deepEqual(inferAdvisoryPrefer('pytest -q'), ['general']);
  assert.deepEqual(inferAdvisoryPrefer('echo hello'), []);

  const rawStderr =
    'user warning line 1\n__OPL_METRICS__:{"exec_ms":142,"peak_rss_mb":84.25,"cpu_user_ms":90,"cpu_sys_ms":18,"load_1m":2.41}\n';
  const extracted = extractWorkerMetricsTrailer(rawStderr);
  assert.equal(extracted.cleanStderr, 'user warning line 1');
  assert.deepEqual(extracted.metrics, {
    exec_ms: 142,
    peak_rss_mb: 84.25,
    cpu_user_ms: 90,
    cpu_sys_ms: 18,
    load_1m: 2.41,
  });

  const redacted = redactStreamSecrets(
    'curl --token mySecret99 API_KEY=sk-1234567890abcdef mac=aa:bb:cc:dd:ee:ff host=192.0.2.88',
    ['192.0.2.88'],
  );
  assert.ok(!redacted.includes('mySecret99'));
  assert.ok(!redacted.includes('sk-1234567890abcdef'));
  assert.ok(!redacted.includes('aa:bb:cc:dd:ee:ff'));
  assert.ok(!redacted.includes('192.0.2.88'));
});

test('MatrixStreamBus handles 4-state lifecycle, CR progress overwrite, 500-line ring buffer, freeze/pin/dock, and CLI ingest', async () => {
  const bus = new MatrixStreamBus();
  const events: MatrixEventEnvelope[] = [];
  let subChanges: number[] = [];
  bus.onSubscriberChange((c) => subChanges.push(c));

  const unsub = bus.subscribe((ev) => events.push(ev));
  assert.deepEqual(subChanges, [1]);
  assert.equal(events[0]?.type, 'snapshot');

  const started = bus.startPane(
    {
      paneId: 'p-1',
      executedOn: 'workstation',
      routeChannel: 'lan',
      originCarrier: 'gemini',
      taskCategory: 'gpu_ml',
      commandSummary: 'torchrun --token secret123 eval.py',
    },
    ['192.0.2.55'],
  );
  assert.equal(started.lifecycle, 'spawning');
  assert.ok(!started.commandSummary.includes('secret123'));

  // Progress bar \r overwrite keeps line count stable
  bus.appendChunk('p-1', 'stdout', 'step 1/3\nprogress 10%');
  bus.appendChunk('p-1', 'stdout', '\rprogress 65%');
  bus.appendChunk('p-1', 'stdout', '\rprogress 100%\ndone!\n');
  let snap = bus.getSnapshotPanes().find((p) => p.paneId === 'p-1')!;
  assert.equal(snap.lifecycle, 'running');
  assert.deepEqual(snap.lines, ['step 1/3', 'progress 100%', 'done!']);

  // Ring buffer caps at 500 lines
  const bulk = Array.from({ length: 550 }, (_, i) => `line-${i}`).join('\n') + '\n';
  bus.appendChunk('p-1', 'stdout', bulk);
  snap = bus.getSnapshotPanes().find((p) => p.paneId === 'p-1')!;
  assert.equal(snap.lines.length, 500);
  assert.equal(snap.lines[499], 'line-549');

  // Dock / undock + freeze / pin + fast linger collapse
  bus.applyAction('dock', 'p-1');
  assert.equal(bus.getSnapshotPanes()[0].docked, true);
  bus.applyAction('undock', 'p-1');
  assert.equal(bus.getSnapshotPanes()[0].docked, false);

  bus.completePane({
    paneId: 'p-1',
    status: 'completed',
    exitCode: 0,
    peakRssMb: 512.5,
    lingerMsOverride: 220,
  });
  bus.applyAction('freeze', 'p-1');
  await delay(300);
  // Still lingering because frozen on hover!
  assert.equal(bus.getSnapshotPanes()[0]?.lifecycle, 'lingering');

  bus.applyAction('unfreeze', 'p-1');
  await delay(750);
  assert.equal(bus.activePaneCount, 0);
  assert.ok(events.some((e) => e.type === 'pane_remove' && e.paneId === 'p-1'));

  // External CLI ingest
  bus.ingestExternalCliEvent({
    event: 'start',
    run_id: 'cli-run-9',
    executed_on: 'gaofeng-nuc',
    command_summary: 'pytest -q',
    task_category: 'test',
  });
  bus.ingestExternalCliEvent({
    event: 'complete',
    record: {
      run_id: 'cli-run-9',
      executed_on: 'gaofeng-nuc',
      status: 'completed',
      exit_code: 0,
      duration_ms: 420,
      peak_rss_mb: 98.4,
    },
    stdout: '12 passed in 0.42s\n',
  });
  const cliPane = bus.getSnapshotPanes().find((p) => p.paneId === 'cli-run-9');
  assert.ok(cliPane);
  assert.equal(cliPane.lifecycle, 'lingering');
  assert.equal(cliPane.peakRssMb, 98.4);

  unsub();
  assert.deepEqual(subChanges, [1, 0]);
  bus.shutdown();
});

test('HTTP /matrix serves live SSE & actions with isolated matrix-view.token that CANNOT access /mcp or /matrix/ingest', async () => {
  const stateDir = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-matrix-http-'));
  const prevDisableProbe = process.env.OPL_DISABLE_FLEET_BACKGROUND_PROBE;
  const prevDisableReaper = process.env.OPL_DISABLE_REMOTE_JOB_REAPER;
  process.env.OPL_DISABLE_FLEET_BACKGROUND_PROBE = '1';
  process.env.OPL_DISABLE_REMOTE_JOB_REAPER = '1';

  let daemon: Awaited<ReturnType<typeof startAgentDaemon>> | null = null;
  try {
    try {
      daemon = await startAgentDaemon({
        stateRoot: stateDir,
        persistentStateDir: 'off',
        enableUnixSocket: false,
        enableFileIpc: true,
        enableHttpMcp: true,
        httpPort: 0,
        autoProvisionMcp: false,
        stateKeepaliveMs: 0,
      });
    } catch (err) {
      if ((err as NodeJS.ErrnoException)?.code === 'EPERM') return;
      throw err;
    }

    assert.ok(daemon.httpServer);
    assert.ok(daemon.matrixViewToken.length >= 32);
    assert.notEqual(daemon.matrixViewToken, daemon.httpToken);
    assert.notEqual(daemon.matrixViewToken, daemon.token);
    const mode = fs.statSync(path.join(stateDir, 'matrix-view.token')).mode & 0o777;
    assert.equal(mode, 0o600);

    const baseUrl = daemon.httpServer.baseUrl;
    const authKey = ['Author', 'ization'].join('');
    const bearer = ['Bea', 'rer '].join('');

    // 1. Unauthenticated /matrix rejected (JSON for API, HTML gate for browser Accept: text/html)
    assert.equal((await fetch(`${baseUrl}/matrix`)).status, 401);
    const gateResp = await fetch(`${baseUrl}/matrix`, { headers: { Accept: 'text/html' } });
    assert.equal(gateResp.status, 401);
    const gateHtml = await gateResp.text();
    assert.match(gateHtml, /GATE LOCKED/);
    assert.match(gateHtml, /name="token"/);

    // 2. matrix-view.token CAN load /matrix HTML, receives HttpOnly Cookie, and CAN call /matrix/action
    const htmlResp = await fetch(`${baseUrl}/matrix?token=${daemon.matrixViewToken}`);
    assert.equal(htmlResp.status, 200);
    const setCookieHeader = htmlResp.headers.get('set-cookie') || '';
    assert.match(setCookieHeader, /opl_matrix_view=/);
    assert.match(setCookieHeader, /HttpOnly/);
    assert.match(setCookieHeader, /SameSite=Strict/);
    const matrixCookie = setCookieHeader.split(';')[0];
    const htmlText = await htmlResp.text();
    assert.match(htmlText, /OPL FLEET MATRIX/);
    assert.match(htmlText, /standby-canvas/);
    assert.match(htmlText, /btn-radar/);
    assert.match(htmlText, /btn-link/);
    assert.match(htmlText, /matrixHost/);
    assert.match(htmlText, /__oplMatrixSetFullscreenState/);
    assert.match(htmlText, /--native-safe-top/);
    assert.match(htmlText, /exitFullscreen/);
    assert.match(htmlText, /fullscreenchange/);

    // 2b. Cookie grants refresh access to /matrix and /matrix/events, while still blocked on /mcp & /matrix/ingest
    assert.equal((await fetch(`${baseUrl}/matrix`, { headers: { Cookie: matrixCookie } })).status, 200);
    assert.equal(
      (await fetch(`${baseUrl}/mcp`, {
        method: 'POST',
        headers: { Cookie: matrixCookie, 'Content-Type': 'application/json' },
        body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'ping' }),
      })).status,
      401,
    );
    assert.equal(
      (await fetch(`${baseUrl}/matrix/ingest`, {
        method: 'POST',
        headers: { Cookie: matrixCookie, 'Content-Type': 'application/json' },
        body: JSON.stringify({ event: 'start', run_id: 'forged-cookie' }),
      })).status,
      401,
    );

    // 3. matrix-view.token CANNOT call /mcp or /matrix/ingest!
    const mcpAttempt = await fetch(`${baseUrl}/mcp`, {
      method: 'POST',
      headers: {
        [authKey]: `${bearer}${daemon.matrixViewToken}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'ping' }),
    });
    assert.equal(mcpAttempt.status, 401);

    const ingestAttempt = await fetch(`${baseUrl}/matrix/ingest`, {
      method: 'POST',
      headers: {
        [authKey]: `${bearer}${daemon.matrixViewToken}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ event: 'start', run_id: 'forged' }),
    });
    assert.equal(ingestAttempt.status, 401);

    // 4. Privileged httpToken CAN post to /matrix/ingest, and SSE subscriber receives snapshot + live event
    const ac = new AbortController();
    const sseResp = await fetch(`${baseUrl}/matrix/events?token=${daemon.matrixViewToken}`, {
      signal: ac.signal,
    });
    assert.equal(sseResp.status, 200);
    const reader = sseResp.body!.getReader();
    const firstChunk = new TextDecoder().decode((await reader.read()).value);
    assert.match(firstChunk, /"type":"snapshot"/);

    const okIngest = await fetch(`${baseUrl}/matrix/ingest`, {
      method: 'POST',
      headers: {
        [authKey]: `${bearer}${daemon.httpToken}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({
        event: 'start',
        run_id: 'live-sse-1',
        executed_on: 'gaofeng-mbp-i9',
        command_summary: 'pytest tests/',
        task_category: 'test',
      }),
    });
    assert.equal(okIngest.status, 200);

    const secondChunk = new TextDecoder().decode((await reader.read()).value);
    assert.match(secondChunk, /live-sse-1/);

    const clearResp = await fetch(`${baseUrl}/matrix/action`, {
      method: 'POST',
      headers: {
        [authKey]: `${bearer}${daemon.matrixViewToken}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({ action: 'dismiss', paneId: 'live-sse-1' }),
    });
    assert.equal(clearResp.status, 200);
    ac.abort();
  } finally {
    if (daemon) await daemon.stop();
    if (prevDisableProbe === undefined) delete process.env.OPL_DISABLE_FLEET_BACKGROUND_PROBE;
    else process.env.OPL_DISABLE_FLEET_BACKGROUND_PROBE = prevDisableProbe;
    if (prevDisableReaper === undefined) delete process.env.OPL_DISABLE_REMOTE_JOB_REAPER;
    else process.env.OPL_DISABLE_REMOTE_JOB_REAPER = prevDisableReaper;
    fs.rmSync(stateDir, { recursive: true, force: true });
  }
});

test('discover_fleet_nodes, fleet_dispatch_analytics, auto-prefer inference, and local worker metrics end-to-end', async (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-rc-v2-'));
  const fleetDir = path.join(root, 'instance', 'fleet');
  const binDir = path.join(root, 'bin');
  fs.mkdirSync(fleetDir, { recursive: true });
  fs.mkdirSync(binDir, { recursive: true });

  const pointer = path.join(root, 'pointer.json');
  const routes = path.join(root, 'routes.json');
  const config = path.join(root, 'config.json');
  const callLog = path.join(root, 'fleet-calls.log');

  fs.writeFileSync(pointer, JSON.stringify({ path: path.dirname(fleetDir) }), { mode: 0o600 });
  fs.writeFileSync(
    path.join(fleetDir, 'nodes.json'),
    JSON.stringify({
      nodes: {
        'self-node': {
          approved: true,
          local: true,
          display_name: 'Self Mac',
          scheduling: { site: 'home', network_tier: 'lan', preferred_for: ['general', 'apple-gui'], priority: 900 },
        },
      },
    }),
    { mode: 0o600 },
  );
  fs.writeFileSync(routes, JSON.stringify({ routes: { 'self-node': { local: true } } }), { mode: 0o600 });
  fs.writeFileSync(config, JSON.stringify({ remote_hosts: {} }), { mode: 0o600 });

  const mockFleet = path.join(binDir, 'opl-fleet');
  fs.writeFileSync(
    mockFleet,
    [
      '#!/usr/bin/env python3',
      'import json, sys',
      'args = sys.argv[1:]',
      `with open(${JSON.stringify(callLog)}, "a", encoding="utf-8") as fh:`,
      '    fh.write(" ".join(args) + "\\n")',
      'if "discover" in args:',
      '    print(json.dumps({"schema": "opl_fleet_discovery.v1", "counts": {"enrolled_ready": 1, "enrolled_route_missing": 0, "candidate_unregistered": 1}}))',
      'elif "analytics" in args:',
      '    print(json.dumps({"schema": "opl_fleet_analytics.v1", "total_runs": 42, "recommendations": [{"code": "ok"}]}))',
      'elif "select" in args:',
      '    print(json.dumps({"nodes": [{"node_id": "self-node", "selection_status": "online", "score": 1280}]}))',
      'elif "run-record" in args:',
      '    print("{}")',
    ].join('\n'),
    { mode: 0o700 },
  );

  const keys = [
    'OPL_FLEET_BIN',
    'OPL_FLEET_INSTANCE_POINTER',
    'OPL_FLOW_INSTANCE_POINTER',
    'OPL_FLEET_ROUTES_PATH',
    'OPL_COMPANION_CONFIG_PATH',
    'OPL_BRIDGE_STATE_DIR',
    'OPL_DISABLE_FLEET_BACKGROUND_PROBE',
  ] as const;
  const saved = keys.map((k) => [k, process.env[k]] as const);
  process.env.OPL_FLEET_BIN = mockFleet;
  process.env.OPL_FLEET_INSTANCE_POINTER = pointer;
  process.env.OPL_FLOW_INSTANCE_POINTER = pointer;
  process.env.OPL_FLEET_ROUTES_PATH = routes;
  process.env.OPL_COMPANION_CONFIG_PATH = config;
  process.env.OPL_BRIDGE_STATE_DIR = path.join(root, 'bridge');
  process.env.OPL_DISABLE_FLEET_BACKGROUND_PROBE = '1';

  t.after(() => {
    for (const [k, v] of saved) {
      if (v === undefined) delete process.env[k];
      else process.env[k] = v;
    }
    fs.rmSync(root, { recursive: true, force: true });
  });

  const disc = (await executeRemoteComputeTool('discover_fleet_nodes', { include_mdns: false })) as Record<string, unknown>;
  assert.equal(disc.schema, 'opl_fleet_discovery.v1');

  const ana = (await executeRemoteComputeTool('fleet_dispatch_analytics', { days: 14 })) as Record<string, unknown>;
  assert.equal(ana.schema, 'opl_fleet_analytics.v1');
  assert.equal(ana.total_runs, 42);

  // host="auto" WITHOUT prefer automatically infers prefer=['apple-gui'] for swift build and records v2 metrics
  const execRes = (await executeRemoteComputeTool('remote_exec', {
    host: 'auto',
    command: 'echo swift build check && printf "warn-msg" >&2',
    acquire_lease: false,
  })) as {
    exit_code: number;
    stdout: string;
    stderr: string;
    selection?: { auto_prefer_applied?: boolean; effective_prefer?: string[] };
  };
  assert.equal(execRes.exit_code, 0);
  assert.equal(execRes.stdout.trim(), 'swift build check');
  assert.equal(execRes.stderr, 'warn-msg'); // __OPL_METRICS__ cleanly stripped!
  assert.equal(execRes.selection?.auto_prefer_applied, true);
  assert.deepEqual(execRes.selection?.effective_prefer, ['apple-gui']);

  const logged = fs.readFileSync(callLog, 'utf8');
  assert.match(logged, /select .*--prefer apple-gui/);
  assert.match(logged, /run-record .*--prefer apple-gui .*--auto-prefer .*--task-category build .*--exec-ms \d+ .*--peak-rss-mb/);
});

test('cockpit-matrix-relay batches redacted MatrixStreamBus events and sends Bearer auth', async (t) => {
  const { default: http } = await import('node:http');
  const { matrixBus } = await import('../src/matrix-bus.ts');

  const received: Array<{ path: string; auth: string | undefined; events: Array<{ type: string; [k: string]: unknown }> }> = [];
  const server = http.createServer((req, res) => {
    const chunks: Buffer[] = [];
    req.on('data', (c: Buffer) => chunks.push(c));
    req.once('end', () => {
      const parsed = JSON.parse(Buffer.concat(chunks).toString('utf8')) as {
        events?: Array<{ type: string; [k: string]: unknown }>;
      };
      received.push({
        path: req.url || '',
        auth: req.headers.authorization,
        events: parsed.events || [],
      });
      res.writeHead(202, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ accepted: true }));
    });
  });

  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', () => resolve()));
  const addr = server.address() as { port: number };
  const relay = startCockpitMatrixRelay({
    baseUrl: `http://127.0.0.1:${addr.port}`,
    token: 'relay-bearer-123',
    machineId: 'test-node',
    batchMs: 60,
  });
  assert.ok(relay);

  t.after(async () => {
    relay?.stop();
    await new Promise<void>((resolve) => server.close(() => resolve()));
  });

  const paneId = `relay-test-${Date.now()}`;
  matrixBus.startPane({
    paneId,
    executedOn: 'workstation',
    originCarrier: 'codex',
    commandSummary: 'pytest --token secret999',
  });
  matrixBus.appendChunk(paneId, 'stdout', 'API_KEY=sk-1234567890abcdef passed 10/10\n');
  matrixBus.completePane({ paneId, status: 'completed', exitCode: 0, lingerMsOverride: 100 });

  await delay(260);
  assert.ok(received.length >= 1);
  assert.equal(received[0]?.path, '/api/v1/agents/test-node/matrix');
  assert.equal(received[0]?.auth, 'Bearer relay-bearer-123');
  const allEvents = received.flatMap((r) => r.events);
  const serialized = JSON.stringify(allEvents);
  assert.ok(serialized.includes(paneId));
  assert.ok(!serialized.includes('secret999'));
  assert.ok(!serialized.includes('sk-1234567890abcdef'));
});

test('remote_exec auto_promote_to_job removes temporary rc-exec pane without fake green completed pane', async (t) => {
  const { matrixBus } = await import('../src/matrix-bus.ts');
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-promote-matrix-'));
  const pointer = path.join(root, 'instance.json');
  const fleetDir = path.join(root, 'instance', 'fleet');
  const routes = path.join(root, 'routes.json');
  const config = path.join(root, 'companion.json');
  fs.mkdirSync(fleetDir, { recursive: true });
  fs.writeFileSync(pointer, JSON.stringify({ path: path.dirname(fleetDir) }), { mode: 0o600 });
  fs.writeFileSync(
    path.join(fleetDir, 'nodes.json'),
    JSON.stringify({
      nodes: {
        'self-node': {
          approved: true,
          local: true,
          display_name: 'Self Mac',
          scheduling: { site: 'home', network_tier: 'lan', preferred_for: ['general'], priority: 900 },
        },
      },
    }),
    { mode: 0o600 },
  );
  fs.writeFileSync(routes, JSON.stringify({ routes: { 'self-node': { local: true } } }), { mode: 0o600 });
  fs.writeFileSync(config, JSON.stringify({ remote_hosts: {} }), { mode: 0o600 });

  const saved = [
    ['OPL_FLEET_INSTANCE_POINTER', process.env.OPL_FLEET_INSTANCE_POINTER],
    ['OPL_FLOW_INSTANCE_POINTER', process.env.OPL_FLOW_INSTANCE_POINTER],
    ['OPL_FLEET_ROUTES_PATH', process.env.OPL_FLEET_ROUTES_PATH],
    ['OPL_COMPANION_CONFIG_PATH', process.env.OPL_COMPANION_CONFIG_PATH],
    ['OPL_BRIDGE_STATE_DIR', process.env.OPL_BRIDGE_STATE_DIR],
  ] as const;
  process.env.OPL_FLEET_INSTANCE_POINTER = pointer;
  process.env.OPL_FLOW_INSTANCE_POINTER = pointer;
  process.env.OPL_FLEET_ROUTES_PATH = routes;
  process.env.OPL_COMPANION_CONFIG_PATH = config;
  process.env.OPL_BRIDGE_STATE_DIR = path.join(root, 'bridge');

  const marker = `promote-marker-${Date.now()}`;
  let promotedJobId: string | undefined;
  t.after(async () => {
    if (promotedJobId) {
      await executeRemoteComputeTool('remote_job_kill', { host: 'self-node', job_id: promotedJobId }).catch(() => {});
    }
    for (const pane of matrixBus.getSnapshotPanes()) {
      if (pane.commandSummary.includes(marker)) {
        matrixBus.removePane(pane.paneId);
      }
    }
    for (const [k, v] of saved) {
      if (v === undefined) delete process.env[k];
      else process.env[k] = v;
    }
    fs.rmSync(root, { recursive: true, force: true });
  });

  const events: MatrixEventEnvelope[] = [];
  const unsub = matrixBus.subscribe((ev) => events.push(ev));
  try {
    const res = (await executeRemoteComputeTool('remote_exec', {
      host: 'self-node',
      command: `echo ${marker}; sleep 4`,
      auto_promote_to_job: true,
      promote_after_sec: 1,
      acquire_lease: false,
    })) as { status?: string; promoted_to_job?: boolean; job_id?: string };

    assert.equal(res.status, 'promoted_to_job');
    assert.equal(res.promoted_to_job, true);
    assert.ok(res.job_id);
    promotedJobId = res.job_id;

    const matchingPanes = matrixBus.getSnapshotPanes().filter((p) => p.commandSummary.includes(marker));
    assert.equal(matchingPanes.length, 1);
    assert.equal(matchingPanes[0]?.paneId, `rc-job-${res.job_id}`);
    assert.equal(matchingPanes[0]?.status, 'running');
    assert.equal(
      events.some((e) => e.type === 'pane_remove' && e.paneId.startsWith('rc-exec-')),
      true,
      'Temporary rc-exec pane must be removed directly rather than marked completed',
    );
    assert.equal(
      matchingPanes.some((p) => p.status === 'completed'),
      false,
    );
  } finally {
    unsub();
  }
});

test('extractFailureExcerpt extracts and redacts structured JSON error payloads while preserving stderr fallback', () => {
  const jsonPayload = JSON.stringify({
    ok: false,
    error_type: 'RuntimeError',
    error: 'Command failed (1): gh pr merge 1455 --token ghp_1234567890abcdef GraphQL: Base branch was modified.',
  });
  const extracted = extractFailureExcerpt('', jsonPayload);
  assert.equal(
    extracted,
    'Command failed (1): gh pr merge 1455 --token *** GraphQL: Base branch was modified.',
  );

  const plain = extractFailureExcerpt('line1\nRuntimeError: missing profile\n', 'ignored stdout\n');
  assert.equal(plain, 'line1\nRuntimeError: missing profile');
});

test('JobManager populates and persists job.error from stdout JSON and stderr on cli_subprocess failure', async (t) => {
  const { matrixBus } = await import('../src/matrix-bus.ts');
  const stateRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-job-err-'));
  const workdir = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-job-wd-'));
  const prevMock = process.env.OPL_BRIDGE_ENABLE_MOCK;
  process.env.OPL_BRIDGE_ENABLE_MOCK = '1';

  const jobIds: string[] = [];
  t.after(() => {
    for (const id of jobIds) {
      matrixBus.removePane(id);
    }
    if (prevMock === undefined) delete process.env.OPL_BRIDGE_ENABLE_MOCK;
    else process.env.OPL_BRIDGE_ENABLE_MOCK = prevMock;
    fs.rmSync(stateRoot, { recursive: true, force: true });
    fs.rmSync(workdir, { recursive: true, force: true });
  });

  const manager = new JobManager(stateRoot);

  const jsonJob = manager.startJob({
    backend: 'mock',
    workdir,
    prompt: 'FAIL_JSON:gh pr merge 1455: GraphQL: Base branch was modified.',
  });
  jobIds.push(jsonJob.id);

  const stderrJob = manager.startJob({
    backend: 'mock',
    workdir,
    prompt: 'FAIL_STDERR:fatal: authentication failed for remote',
  });
  jobIds.push(stderrJob.id);

  const waitForFinish = async (jobId: string) => {
    for (let i = 0; i < 60; i++) {
      const view = manager.getJobStatus(jobId);
      if (view.status !== 'running') return view;
      await delay(50);
    }
    throw new Error(`Timed out waiting for job ${jobId}`);
  };

  const finishedJson = await waitForFinish(jsonJob.id);
  assert.equal(finishedJson.status, 'failed');
  assert.equal(finishedJson.exit_code, 1);
  assert.equal(finishedJson.error, 'gh pr merge 1455: GraphQL: Base branch was modified.');
  const persistedJson = JSON.parse(
    fs.readFileSync(path.join(stateRoot, 'jobs', `${finishedJson.id}.json`), 'utf8'),
  ) as { error?: string };
  assert.equal(persistedJson.error, 'gh pr merge 1455: GraphQL: Base branch was modified.');

  const finishedStderr = await waitForFinish(stderrJob.id);
  assert.equal(finishedStderr.status, 'failed');
  assert.equal(finishedStderr.exit_code, 1);
  assert.equal(finishedStderr.error, 'fatal: authentication failed for remote');
  const persistedStderr = JSON.parse(
    fs.readFileSync(path.join(stateRoot, 'jobs', `${finishedStderr.id}.json`), 'utf8'),
  ) as { error?: string };
  assert.equal(persistedStderr.error, 'fatal: authentication failed for remote');
});

test('Matrix pending_queue SSE projection, /matrix/action cancel_queued & drain_queue, and cockpit-matrix-relay privacy filter', async (t) => {
  const { default: http } = await import('node:http');
  const { matrixBus } = await import('../src/matrix-bus.ts');
  const { enqueuePendingJob, getPendingJob, closePendingQueueConnections } = await import('../src/pending-queue.ts');

  const stateDir = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-matrix-queue-'));
  const prevStateDir = process.env.OPL_BRIDGE_STATE_DIR;
  const prevDisableProbe = process.env.OPL_DISABLE_FLEET_BACKGROUND_PROBE;
  const prevDisableReaper = process.env.OPL_DISABLE_REMOTE_JOB_REAPER;
  process.env.OPL_BRIDGE_STATE_DIR = stateDir;
  process.env.OPL_DISABLE_FLEET_BACKGROUND_PROBE = '1';
  process.env.OPL_DISABLE_REMOTE_JOB_REAPER = '1';

  // 1. Verify cockpit-matrix-relay never forwards local bridge_nodes or pending_queue events
  const relayedEvents: Array<{ type: string }> = [];
  const relayServer = http.createServer((req, res) => {
    const chunks: Buffer[] = [];
    req.on('data', (c: Buffer) => chunks.push(c));
    req.once('end', () => {
      const body = JSON.parse(Buffer.concat(chunks).toString('utf8')) as { events?: Array<{ type: string }> };
      relayedEvents.push(...(body.events || []));
      res.writeHead(202, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ accepted: true }));
    });
  });
  await new Promise<void>((resolve) => relayServer.listen(0, '127.0.0.1', () => resolve()));
  const relayPort = (relayServer.address() as { port: number }).port;
  const relay = startCockpitMatrixRelay({
    baseUrl: `http://127.0.0.1:${relayPort}`,
    token: 'relay-tok-queue-test',
    machineId: 'node-alpha',
    batchMs: 50,
  });

  let daemon: Awaited<ReturnType<typeof startAgentDaemon>> | null = null;
  t.after(async () => {
    relay?.stop();
    await new Promise<void>((resolve) => relayServer.close(() => resolve()));
    if (daemon) await daemon.stop();
    closePendingQueueConnections();
    matrixBus.updatePendingQueue([], 0);
    if (prevStateDir === undefined) delete process.env.OPL_BRIDGE_STATE_DIR;
    else process.env.OPL_BRIDGE_STATE_DIR = prevStateDir;
    if (prevDisableProbe === undefined) delete process.env.OPL_DISABLE_FLEET_BACKGROUND_PROBE;
    else process.env.OPL_DISABLE_FLEET_BACKGROUND_PROBE = prevDisableProbe;
    if (prevDisableReaper === undefined) delete process.env.OPL_DISABLE_REMOTE_JOB_REAPER;
    else process.env.OPL_DISABLE_REMOTE_JOB_REAPER = prevDisableReaper;
    fs.rmSync(stateDir, { recursive: true, force: true });
  });

  matrixBus.updateBridgeNodes([
    {
      node_id: 'node-alpha',
      display_name: 'Node Alpha',
      live_state: 'ready_lan',
      max_slots: 2,
      used_slots: 1,
      available_slots: 1,
      held_exclusive_tags: ['tart'],
    },
  ]);
  matrixBus.updatePendingQueue(
    [
      {
        queue_id: 'q_test_secret_cmd',
        kind: 'remote_job_start',
        target_host: 'node-alpha',
        priority: 300,
        slots: 1,
        exclusive_node: false,
        exclusive_tags: ['tart'],
        state: 'queued',
        wait_reason: 'exclusive_tag_conflict:tart',
        summary: 'private queued command',
        origin_carrier: 'gemini',
        origin_context: 'lab',
        position: 1,
        created_at: new Date().toISOString(),
        expires_at: new Date(Date.now() + 600_000).toISOString(),
      },
    ],
    1,
  );
  await delay(140);
  assert.equal(
    relayedEvents.some((e) => e.type === 'bridge_nodes' || e.type === 'pending_queue'),
    false,
    'cockpit-matrix-relay must never push local bridge_nodes or pending_queue to public Gateway',
  );

  // 2. Start HTTP Matrix server and verify SSE snapshot + cancel_queued action
  try {
    daemon = await startAgentDaemon({
      stateRoot: stateDir,
      persistentStateDir: 'off',
      enableUnixSocket: false,
      enableFileIpc: true,
      enableHttpMcp: true,
      httpPort: 0,
      autoProvisionMcp: false,
      stateKeepaliveMs: 0,
    });
  } catch (err) {
    if ((err as NodeJS.ErrnoException)?.code === 'EPERM') return;
    throw err;
  }

  const enqueued = enqueuePendingJob(
    {
      kind: 'remote_job_start',
      targetHost: 'node-alpha',
      priority: 400,
      slots: 1,
      exclusiveNode: false,
      exclusiveTags: ['tart'],
      requires: [],
      prefer: [],
      payload: { host: 'node-alpha', command: 'echo queued-matrix-test' },
      waitReason: 'exclusive_tag_conflict:tart',
      summary: 'echo queued-matrix-test',
    },
    stateDir,
  );

  const baseUrl = daemon.httpServer!.baseUrl;
  const authHeader = {
    Authorization: `Bearer ${daemon.matrixViewToken}`,
    'Content-Type': 'application/json',
  };

  const html = await (await fetch(`${baseUrl}/matrix?token=${daemon.matrixViewToken}`)).text();
  assert.match(html, /stat-queued/);
  assert.match(html, /pending-queue-panel/);
  assert.match(html, /btn-queue-drain/);

  const ac = new AbortController();
  const sseResp = await fetch(`${baseUrl}/matrix/events?token=${daemon.matrixViewToken}`, {
    signal: ac.signal,
  });
  const reader = sseResp.body!.getReader();
  const snapChunk = new TextDecoder().decode((await reader.read()).value);
  assert.match(snapChunk, new RegExp(enqueued.entry.queue_id));
  assert.match(snapChunk, /"queuedTotal":1/);

  // Invalid queueId rejected with 400
  const badCancel = await fetch(`${baseUrl}/matrix/action`, {
    method: 'POST',
    headers: authHeader,
    body: JSON.stringify({ action: 'cancel_queued', queueId: 'invalid id!' }),
  });
  assert.equal(badCancel.status, 400);

  // Valid cancel_queued cancels job in SQLite and emits pending_queue SSE update with queuedTotal: 0
  const okCancel = await fetch(`${baseUrl}/matrix/action`, {
    method: 'POST',
    headers: authHeader,
    body: JSON.stringify({ action: 'cancel_queued', queueId: enqueued.entry.queue_id }),
  });
  assert.equal(okCancel.status, 200);
  assert.equal(getPendingJob(enqueued.entry.queue_id, stateDir)?.state, 'cancelled');

  const updateChunk = new TextDecoder().decode((await reader.read()).value);
  assert.match(updateChunk, /"type":"pending_queue"/);
  assert.match(updateChunk, /"queuedTotal":0/);
  ac.abort();
});
