import { redactStreamSecrets, type TaskCategory } from './task-telemetry.ts';

export type MatrixPaneLifecycle = 'spawning' | 'running' | 'lingering' | 'collapsing';
export type MatrixTerminalStatus = 'running' | 'completed' | 'failed' | 'timed_out' | 'cancelled';

export interface MatrixPaneSnapshot {
  paneId: string;
  executedOn: string;
  routeChannel: string;
  originCarrier: string;
  originContext: string | null;
  taskCategory: TaskCategory | string;
  commandSummary: string;
  lifecycle: MatrixPaneLifecycle;
  status: MatrixTerminalStatus;
  startedAt: string;
  finishedAt: string | null;
  exitCode: number | null;
  durationMs: number | null;
  peakRssMb: number | null;
  woken: boolean;
  pinned: boolean;
  docked: boolean;
  lingerFrozen: boolean;
  lingerTotalMs: number;
  lingerRemainingMs: number;
  lineCount: number;
  lines: string[];
}

export interface MatrixStartInput {
  paneId: string;
  executedOn: string;
  routeChannel?: string | null;
  originCarrier?: string | null;
  originContext?: string | null;
  taskCategory?: TaskCategory | string;
  commandSummary: string;
  startedAt?: string;
  woken?: boolean;
  initialLines?: string[];
}

export interface MatrixCompleteInput {
  paneId: string;
  status: Exclude<MatrixTerminalStatus, 'running'>;
  exitCode?: number | null;
  finishedAt?: string;
  durationMs?: number | null;
  peakRssMb?: number | null;
  lingerMsOverride?: number;
}

export type MatrixEventEnvelope =
  | {
      schema: 'opl_fleet_matrix_event.v1';
      type: 'snapshot';
      ts: string;
      panes: MatrixPaneSnapshot[];
      bridgeNodes: MatrixBridgeNodeBrief[];
      pendingQueue: MatrixPendingQueueBrief[];
      queuedTotal: number;
    }
  | {
      schema: 'opl_fleet_matrix_event.v1';
      type: 'pane_upsert';
      ts: string;
      pane: MatrixPaneSnapshot;
    }
  | {
      schema: 'opl_fleet_matrix_event.v1';
      type: 'pane_chunk';
      ts: string;
      paneId: string;
      stream: 'stdout' | 'stderr' | 'meta';
      chunk: string;
      lineCount: number;
    }
  | {
      schema: 'opl_fleet_matrix_event.v1';
      type: 'pane_remove';
      ts: string;
      paneId: string;
    }
  | {
      schema: 'opl_fleet_matrix_event.v1';
      type: 'bridge_nodes';
      ts: string;
      bridgeNodes: MatrixBridgeNodeBrief[];
    }
  | {
      schema: 'opl_fleet_matrix_event.v1';
      type: 'pending_queue';
      ts: string;
      pendingQueue: MatrixPendingQueueBrief[];
      queuedTotal: number;
    };

export interface MatrixBridgeNodeBrief {
  node_id: string;
  display_name: string;
  live_state: string;
  site?: string | null;
  network_tier?: string | null;
  hardware_summary?: string | null;
  active_lease_owner?: string | null;
  is_local?: boolean;
  max_slots?: number | null;
  used_slots?: number;
  available_slots?: number | null;
  exclusive_node_held?: boolean;
  held_exclusive_tags?: string[];
  exclusive_tags?: string[];
  active_lease_count?: number;
}

export interface MatrixPendingQueueBrief {
  queue_id: string;
  kind: 'remote_job_start' | 'remote_repo_job';
  target_host: string;
  priority: number;
  slots: number;
  exclusive_node: boolean;
  exclusive_tags: string[];
  state: 'queued' | 'claiming';
  wait_reason: string | null;
  summary: string;
  origin_carrier: string | null;
  origin_context: string | null;
  position?: number | null;
  created_at: string;
  expires_at: string;
}

export type MatrixActionType =
  | 'pin'
  | 'unpin'
  | 'freeze'
  | 'unfreeze'
  | 'dock'
  | 'undock'
  | 'dismiss'
  | 'clear_finished'
  | 'demo_swarm';

interface InternalPane extends MatrixPaneSnapshot {
  partialLine: string;
  lastTickMs: number;
  collapseTimer: ReturnType<typeof setTimeout> | null;
}

const MAX_BUFFER_LINES = 500;
const MAX_ACTIVE_PANES = 24;
const DEFAULT_SUCCESS_LINGER_MS = 5_000;
const DEFAULT_FAILURE_LINGER_MS = 8_000;
const COLLAPSE_TRANSITION_MS = 360;
const LINGER_TICK_INTERVAL_MS = 200;

export class MatrixStreamBus {
  private panes = new Map<string, InternalPane>();
  private subscribers = new Set<(event: MatrixEventEnvelope) => void>();
  private bridgeNodes: MatrixBridgeNodeBrief[] = [];
  private pendingQueue: MatrixPendingQueueBrief[] = [];
  private queuedTotal = 0;
  private lingerTimer: ReturnType<typeof setInterval> | null = null;
  private demoTimers = new Set<ReturnType<typeof setTimeout>>();
  private subscriberWakeCallbacks = new Set<(subscriberCount: number) => void>();

  get subscriberCount(): number {
    return this.subscribers.size;
  }

  get activePaneCount(): number {
    return this.panes.size;
  }

  onSubscriberChange(cb: (count: number) => void): () => void {
    this.subscriberWakeCallbacks.add(cb);
    return () => {
      this.subscriberWakeCallbacks.delete(cb);
    };
  }

  subscribe(listener: (event: MatrixEventEnvelope) => void): () => void {
    const wasZero = this.subscribers.size === 0;
    this.subscribers.add(listener);
    listener({
      schema: 'opl_fleet_matrix_event.v1',
      type: 'snapshot',
      ts: new Date().toISOString(),
      panes: this.getSnapshotPanes(),
      bridgeNodes: this.bridgeNodes,
      pendingQueue: this.pendingQueue,
      queuedTotal: this.queuedTotal,
    });
    if (wasZero) {
      this.notifySubscriberChange();
    }
    return () => {
      this.subscribers.delete(listener);
      if (this.subscribers.size === 0) {
        this.notifySubscriberChange();
      }
    };
  }

  updateBridgeNodes(nodes: MatrixBridgeNodeBrief[]): void {
    this.bridgeNodes = nodes.slice(0, 24);
    if (this.subscribers.size > 0) {
      this.broadcast({
        schema: 'opl_fleet_matrix_event.v1',
        type: 'bridge_nodes',
        ts: new Date().toISOString(),
        bridgeNodes: this.bridgeNodes,
      });
    }
  }

  updatePendingQueue(items: MatrixPendingQueueBrief[], total?: number): void {
    this.pendingQueue = items.slice(0, 24);
    this.queuedTotal =
      typeof total === 'number' && Number.isFinite(total)
        ? Math.max(this.pendingQueue.length, Math.round(total))
        : this.pendingQueue.length;
    if (this.subscribers.size > 0) {
      this.broadcast({
        schema: 'opl_fleet_matrix_event.v1',
        type: 'pending_queue',
        ts: new Date().toISOString(),
        pendingQueue: this.pendingQueue,
        queuedTotal: this.queuedTotal,
      });
    }
  }

  getSnapshotPendingQueue(): { pendingQueue: MatrixPendingQueueBrief[]; queuedTotal: number } {
    return {
      pendingQueue: [...this.pendingQueue],
      queuedTotal: this.queuedTotal,
    };
  }

  getSnapshotPanes(): MatrixPaneSnapshot[] {
    return [...this.panes.values()].map((p) => this.publicPane(p));
  }

  startPane(input: MatrixStartInput, dynamicSecrets: string[] = []): MatrixPaneSnapshot {
    this.evictOverflowIfNeeded();
    const existing = this.panes.get(input.paneId);
    if (existing?.collapseTimer) {
      clearTimeout(existing.collapseTimer);
    }
    const nowIso = input.startedAt || new Date().toISOString();
    const sanitizedSummary = redactStreamSecrets(input.commandSummary || 'task', dynamicSecrets).slice(0, 160);
    const initialLines = (input.initialLines ?? [])
      .map((l) => redactStreamSecrets(l, dynamicSecrets))
      .slice(-MAX_BUFFER_LINES);

    const pane: InternalPane = {
      paneId: input.paneId,
      executedOn: input.executedOn || 'local',
      routeChannel: input.routeChannel || 'local',
      originCarrier: input.originCarrier || 'cli',
      originContext: input.originContext ?? null,
      taskCategory: input.taskCategory || 'general',
      commandSummary: sanitizedSummary,
      lifecycle: initialLines.length > 0 ? 'running' : 'spawning',
      status: 'running',
      startedAt: nowIso,
      finishedAt: null,
      exitCode: null,
      durationMs: null,
      peakRssMb: null,
      woken: Boolean(input.woken),
      pinned: existing?.pinned ?? false,
      docked: existing?.docked ?? false,
      lingerFrozen: false,
      lingerTotalMs: DEFAULT_SUCCESS_LINGER_MS,
      lingerRemainingMs: DEFAULT_SUCCESS_LINGER_MS,
      lineCount: initialLines.length,
      lines: initialLines,
      partialLine: '',
      lastTickMs: Date.now(),
      collapseTimer: null,
    };

    this.panes.set(pane.paneId, pane);
    const snap = this.publicPane(pane);
    this.broadcast({
      schema: 'opl_fleet_matrix_event.v1',
      type: 'pane_upsert',
      ts: new Date().toISOString(),
      pane: snap,
    });
    return snap;
  }

  appendChunk(
    paneId: string,
    stream: 'stdout' | 'stderr' | 'meta',
    rawChunk: string,
    dynamicSecrets: string[] = [],
  ): void {
    if (!rawChunk) return;
    const pane = this.panes.get(paneId);
    if (!pane) return;
    const sanitized = redactStreamSecrets(rawChunk, dynamicSecrets);
    if (!sanitized) return;

    if (pane.lifecycle === 'spawning') {
      pane.lifecycle = 'running';
    }

    this.ingestLinesIntoRingBuffer(pane, sanitized);

    if (this.subscribers.size > 0) {
      this.broadcast({
        schema: 'opl_fleet_matrix_event.v1',
        type: 'pane_chunk',
        ts: new Date().toISOString(),
        paneId,
        stream,
        chunk: sanitized,
        lineCount: pane.lineCount,
      });
    }
  }

  completePane(input: MatrixCompleteInput): MatrixPaneSnapshot | null {
    const pane = this.panes.get(input.paneId);
    if (!pane) return null;

    if (pane.partialLine) {
      pane.lines.push(pane.partialLine);
      pane.lineCount += 1;
      pane.partialLine = '';
      if (pane.lines.length > MAX_BUFFER_LINES) {
        pane.lines.splice(0, pane.lines.length - MAX_BUFFER_LINES);
      }
    }

    const finIso = input.finishedAt || new Date().toISOString();
    const computedDur =
      input.durationMs ??
      Math.max(0, Date.parse(finIso) - Date.parse(pane.startedAt));
    const isOk = input.status === 'completed' && (input.exitCode === 0 || input.exitCode === null || input.exitCode === undefined);
    const lingerMs =
      input.lingerMsOverride ??
      (isOk ? DEFAULT_SUCCESS_LINGER_MS : DEFAULT_FAILURE_LINGER_MS);

    pane.status = input.status;
    pane.exitCode = input.exitCode ?? (isOk ? 0 : 1);
    pane.finishedAt = finIso;
    pane.durationMs = Number.isFinite(computedDur) ? computedDur : 0;
    if (typeof input.peakRssMb === 'number' && Number.isFinite(input.peakRssMb)) {
      pane.peakRssMb = input.peakRssMb;
    }
    pane.lifecycle = 'lingering';
    pane.lingerTotalMs = lingerMs;
    pane.lingerRemainingMs = lingerMs;
    pane.lastTickMs = Date.now();

    this.ensureLingerTicker();
    const snap = this.publicPane(pane);
    this.broadcast({
      schema: 'opl_fleet_matrix_event.v1',
      type: 'pane_upsert',
      ts: new Date().toISOString(),
      pane: snap,
    });
    return snap;
  }

  applyAction(action: MatrixActionType, paneId?: string): { ok: boolean; activePanes: number } {
    if (action === 'demo_swarm') {
      this.triggerDemoSwarm();
      return { ok: true, activePanes: this.panes.size };
    }

    if (action === 'clear_finished') {
      for (const pane of [...this.panes.values()]) {
        if (pane.lifecycle === 'lingering' || pane.lifecycle === 'collapsing') {
          pane.pinned = false;
          this.beginCollapse(pane);
        }
      }
      return { ok: true, activePanes: this.panes.size };
    }

    if (!paneId) return { ok: false, activePanes: this.panes.size };
    const pane = this.panes.get(paneId);
    if (!pane) return { ok: false, activePanes: this.panes.size };

    switch (action) {
      case 'pin':
        pane.pinned = true;
        break;
      case 'unpin':
        pane.pinned = false;
        pane.lastTickMs = Date.now();
        if (pane.lifecycle === 'lingering') this.ensureLingerTicker();
        break;
      case 'freeze':
        pane.lingerFrozen = true;
        break;
      case 'unfreeze':
        pane.lingerFrozen = false;
        pane.lastTickMs = Date.now();
        if (pane.lifecycle === 'lingering') this.ensureLingerTicker();
        break;
      case 'dock':
        pane.docked = true;
        break;
      case 'undock':
        pane.docked = false;
        break;
      case 'dismiss':
        pane.pinned = false;
        this.beginCollapse(pane);
        return { ok: true, activePanes: this.panes.size };
    }

    this.broadcast({
      schema: 'opl_fleet_matrix_event.v1',
      type: 'pane_upsert',
      ts: new Date().toISOString(),
      pane: this.publicPane(pane),
    });
    return { ok: true, activePanes: this.panes.size };
  }

  ingestExternalCliEvent(payload: Record<string, unknown>): void {
    const ev = String(payload.event || '');
    if (ev === 'start') {
      const runId = String(payload.run_id || '').trim();
      if (!runId) return;
      this.startPane({
        paneId: runId,
        executedOn: String(payload.executed_on || 'local'),
        routeChannel: String(payload.route_channel || 'ssh'),
        originCarrier: String(payload.origin_carrier || 'opl-fleet'),
        taskCategory: String(payload.task_category || 'general'),
        commandSummary: String(payload.command_summary || 'opl-fleet run'),
        startedAt: typeof payload.started_at === 'string' ? payload.started_at : undefined,
        woken: Boolean(payload.woken),
      });
      this.appendChunk(runId, 'meta', `\x1b[38;5;48m[opl-fleet]\x1b[0m dispatching -> ${String(payload.executed_on || 'node')}...\n`);
      return;
    }

    if (ev === 'complete') {
      const rec =
        payload.record && typeof payload.record === 'object'
          ? (payload.record as Record<string, unknown>)
          : payload;
      const runId = String(rec.run_id || '').trim();
      if (!runId) return;
      if (!this.panes.has(runId)) {
        this.startPane({
          paneId: runId,
          executedOn: String(rec.executed_on || 'local'),
          routeChannel: String(rec.route_channel || 'ssh'),
          originCarrier: String(rec.origin_carrier || 'opl-fleet'),
          originContext: typeof rec.cwd_label === 'string' ? rec.cwd_label : null,
          taskCategory: String(rec.task_category || 'general'),
          commandSummary: String(rec.command_summary || 'opl-fleet run'),
          startedAt: typeof rec.started_at === 'string' ? rec.started_at : undefined,
          woken: Boolean(rec.woken),
        });
      }
      const stdout = typeof payload.stdout === 'string' ? payload.stdout : '';
      const stderr = typeof payload.stderr === 'string' ? payload.stderr : '';
      if (stdout) this.appendChunk(runId, 'stdout', stdout.endsWith('\n') ? stdout : `${stdout}\n`);
      if (stderr) this.appendChunk(runId, 'stderr', `\x1b[38;5;203m${stderr.endsWith('\n') ? stderr : `${stderr}\n`}\x1b[0m`);
      const rawStatus = String(rec.status || 'completed');
      const mappedStatus: Exclude<MatrixTerminalStatus, 'running'> =
        rawStatus === 'completed'
          ? 'completed'
          : rawStatus === 'timed_out'
            ? 'timed_out'
            : 'failed';
      this.completePane({
        paneId: runId,
        status: mappedStatus,
        exitCode: typeof rec.exit_code === 'number' ? rec.exit_code : mappedStatus === 'completed' ? 0 : 1,
        finishedAt: typeof rec.finished_at === 'string' ? rec.finished_at : undefined,
        durationMs: typeof rec.duration_ms === 'number' ? rec.duration_ms : undefined,
        peakRssMb: typeof rec.peak_rss_mb === 'number' ? rec.peak_rss_mb : null,
      });
    }
  }

  triggerDemoSwarm(): void {
    const batch = `demo-${Date.now().toString(36)}`;
    const scenarios: Array<{
      delayMs: number;
      id: string;
      node: string;
      channel: string;
      carrier: string;
      category: TaskCategory;
      cmd: string;
      woken?: boolean;
      frames: Array<{ at: number; stream: 'stdout' | 'stderr'; text: string }>;
      doneAt: number;
      status: Exclude<MatrixTerminalStatus, 'running'>;
      exitCode: number;
      rss: number;
    }> = [
      {
        delayMs: 0,
        id: `${batch}-1`,
        node: 'gaofeng-mbp-i9',
        channel: 'lan',
        carrier: 'gemini',
        category: 'test',
        cmd: 'opl-flow: pytest -n auto tests/test_opl_fleet.py',
        frames: [
          { at: 180, stream: 'stdout', text: '\x1b[1;36m============================= test session starts ==============================\x1b[0m\nplatform darwin -- Python 3.12.13, pytest-8.4, xdist-3.6 (8 workers)\n' },
          { at: 620, stream: 'stdout', text: 'gw0 [180] / gw1 [180] / gw2 [180] / gw3 [180]\n\x1b[32m........................................................................\x1b[0m [ 40%]\n' },
          { at: 1350, stream: 'stdout', text: '\x1b[32m........................................................................\x1b[0m [ 80%]\n' },
          { at: 2100, stream: 'stdout', text: '\x1b[32m....................................\x1b[0m                                     [100%]\n\x1b[1;32m180 passed in 1.92s\x1b[0m\n' },
        ],
        doneAt: 2300,
        status: 'completed',
        exitCode: 0,
        rss: 312.4,
      },
      {
        delayMs: 320,
        id: `${batch}-2`,
        node: 'gaofeng-workstation',
        channel: 'lan',
        carrier: 'codex',
        category: 'gpu_ml',
        cmd: 'med-vqa: torchrun --nproc_per_node=1 eval_latents.py --fp16',
        woken: true,
        frames: [
          { at: 550, stream: 'stdout', text: '\x1b[38;5;214m[WoL] Magic packet -> RTX 4090 Workstation awake in 1.8s (LAN 1GbE)\x1b[0m\n[CUDA] Device 0: NVIDIA GeForce RTX 4090 (24564 MiB, sm_89)\n' },
          { at: 1100, stream: 'stdout', text: 'Evaluating batches:  25%|██▌       | 32/128 [00:00<00:01, 61.2it/s]' },
          { at: 1650, stream: 'stdout', text: '\rEvaluating batches:  68%|██████▊   | 87/128 [00:01<00:00, 64.8it/s]' },
          { at: 2350, stream: 'stdout', text: '\rEvaluating batches: 100%|██████████| 128/128 [00:01<00:00, 66.4it/s]\n\x1b[1;32m✓ AUROC=0.9482  F1=0.9130  VRAM_Peak=14.2GB\x1b[0m\n' },
        ],
        doneAt: 2700,
        status: 'completed',
        exitCode: 0,
        rss: 4280.0,
      },
      {
        delayMs: 680,
        id: `${batch}-3`,
        node: 'gaofeng-mini-m5pro',
        channel: 'local',
        carrier: 'gemini',
        category: 'build',
        cmd: 'opl-fleet-host: swift build -c release --product OPLFleetHost',
        frames: [
          { at: 950, stream: 'stdout', text: 'Building for production... (arm64-apple-macosx15.0)\n[1/9] Compiling OPLFleetBridgeKit FleetBridgeElection.swift\n' },
          { at: 1550, stream: 'stdout', text: '[5/9] Compiling GeminiCompanion MenuBarApp.swift\n[8/9] Linking OPLFleetHost\n' },
          { at: 2450, stream: 'stdout', text: '\x1b[1;32mBuild complete!\x1b[0m (1.77s)\n' },
        ],
        doneAt: 2650,
        status: 'completed',
        exitCode: 0,
        rss: 486.2,
      },
      {
        delayMs: 1050,
        id: `${batch}-4`,
        node: 'gaofeng-nuc',
        channel: 'lan',
        carrier: 'antigravity',
        category: 'docker_container',
        cmd: 'opl-hub: docker buildx build --platform linux/amd64 -t hub:canary .',
        frames: [
          { at: 1300, stream: 'stdout', text: '\x1b[34m#1 [internal] load build definition from Dockerfile\x1b[0m\n\x1b[34m#4 [2/5] COPY package.json tsconfig.json ./\x1b[0m CACHED\n' },
          { at: 1950, stream: 'stdout', text: '\x1b[34m#6 [4/5] RUN npm ci --omit=dev && npm run typecheck\x1b[0m\n' },
          { at: 2800, stream: 'stderr', text: '\x1b[1;31msrc/routes/webhook.ts(42,19): error TS2345: Argument of type "string | undefined" is not assignable to parameter of type "string".\x1b[0m\nERROR: process "/bin/sh -c npm run typecheck" did not complete successfully: exit code: 2\n' },
        ],
        doneAt: 3050,
        status: 'failed',
        exitCode: 2,
        rss: 612.0,
      },
      {
        delayMs: 1400,
        id: `${batch}-5`,
        node: 'gaofeng-mbp-m4max',
        channel: 'tailscale_or_ssh',
        carrier: 'codex',
        category: 'media_render',
        cmd: 'science-video: ffmpeg -y -i ep69_master.mov -c:v libx264 -crf 18 out.mp4',
        frames: [
          { at: 1700, stream: 'stdout', text: 'Input #0, mov,mp4, from "ep69_master.mov": Duration: 00:01:42.00, 1080x1920, 60 fps\n' },
          { at: 2300, stream: 'stdout', text: 'frame= 2840 fps=412 q=21.0 size=   18432kB time=00:00:47.33 bitrate=3190.4kbits/s speed=6.87x' },
          { at: 3150, stream: 'stdout', text: '\rframe= 6120 fps=428 q=-1.0 Lsize=   41290kB time=00:01:42.00 bitrate=3316.1kbits/s speed=7.13x\n\x1b[1;32m[SHA-256] e3b0c44298fc1c149afbf4c8996fb924... verified ✓\x1b[0m\n' },
        ],
        doneAt: 3350,
        status: 'completed',
        exitCode: 0,
        rss: 924.5,
      },
    ];

    for (const sc of scenarios) {
      this.scheduleDemoTimer(() => {
        this.startPane({
          paneId: sc.id,
          executedOn: sc.node,
          routeChannel: sc.channel,
          originCarrier: sc.carrier,
          taskCategory: sc.category,
          commandSummary: sc.cmd,
          woken: sc.woken,
        });
      }, sc.delayMs);

      for (const fr of sc.frames) {
        this.scheduleDemoTimer(() => {
          this.appendChunk(sc.id, fr.stream, fr.text);
        }, fr.at);
      }

      this.scheduleDemoTimer(() => {
        this.completePane({
          paneId: sc.id,
          status: sc.status,
          exitCode: sc.exitCode,
          peakRssMb: sc.rss,
        });
      }, sc.doneAt);
    }
  }

  shutdown(): void {
    if (this.lingerTimer) {
      clearInterval(this.lingerTimer);
      this.lingerTimer = null;
    }
    for (const t of this.demoTimers) {
      clearTimeout(t);
    }
    this.demoTimers.clear();
    for (const p of this.panes.values()) {
      if (p.collapseTimer) clearTimeout(p.collapseTimer);
    }
    this.panes.clear();
    this.subscribers.clear();
  }

  private scheduleDemoTimer(fn: () => void, ms: number): void {
    const t = setTimeout(() => {
      this.demoTimers.delete(t);
      fn();
    }, ms);
    t.unref?.();
    this.demoTimers.add(t);
  }

  private notifySubscriberChange(): void {
    const count = this.subscribers.size;
    for (const cb of this.subscriberWakeCallbacks) {
      try {
        cb(count);
      } catch {
        // ignore listener errors
      }
    }
  }

  private evictOverflowIfNeeded(): void {
    if (this.panes.size < MAX_ACTIVE_PANES) return;
    const candidates = [...this.panes.values()].filter(
      (p) => !p.pinned && (p.lifecycle === 'lingering' || p.lifecycle === 'collapsing'),
    );
    if (candidates.length > 0) {
      this.removePaneImmediately(candidates[0].paneId);
      return;
    }
    const oldest = this.panes.keys().next().value;
    if (oldest) {
      this.removePaneImmediately(oldest);
    }
  }

  private ingestLinesIntoRingBuffer(pane: InternalPane, text: string): void {
    const combined = pane.partialLine + text.replace(/\r\n/g, '\n');
    const segments = combined.split('\n');
    pane.partialLine = segments.pop() ?? '';

    for (const rawSeg of segments) {
      const crParts = rawSeg.split('\r');
      const effective = crParts[crParts.length - 1];
      if (crParts.length > 1 && rawSeg.startsWith('\r') && pane.lines.length > 0) {
        pane.lines[pane.lines.length - 1] = effective;
      } else {
        pane.lines.push(effective);
        pane.lineCount += 1;
      }
    }

    if (pane.partialLine.includes('\r')) {
      const crParts = pane.partialLine.split('\r');
      const tail = crParts[crParts.length - 1];
      if (pane.lines.length > 0 && pane.partialLine.startsWith('\r')) {
        pane.lines[pane.lines.length - 1] = tail;
        pane.partialLine = '';
      }
    }

    if (pane.lines.length > MAX_BUFFER_LINES) {
      pane.lines.splice(0, pane.lines.length - MAX_BUFFER_LINES);
    }
  }

  private ensureLingerTicker(): void {
    if (this.lingerTimer) return;
    this.lingerTimer = setInterval(() => {
      const now = Date.now();
      let anyLingering = false;
      for (const pane of [...this.panes.values()]) {
        if (pane.lifecycle !== 'lingering') continue;
        anyLingering = true;
        if (pane.pinned || pane.lingerFrozen) {
          pane.lastTickMs = now;
          continue;
        }
        const elapsed = Math.max(0, now - pane.lastTickMs);
        pane.lastTickMs = now;
        pane.lingerRemainingMs = Math.max(0, pane.lingerRemainingMs - elapsed);
        if (pane.lingerRemainingMs <= 0) {
          this.beginCollapse(pane);
        }
      }
      if (!anyLingering && this.lingerTimer) {
        clearInterval(this.lingerTimer);
        this.lingerTimer = null;
      }
    }, LINGER_TICK_INTERVAL_MS);
    this.lingerTimer.unref?.();
  }

  private beginCollapse(pane: InternalPane): void {
    if (pane.lifecycle === 'collapsing') return;
    pane.lifecycle = 'collapsing';
    pane.lingerRemainingMs = 0;
    this.broadcast({
      schema: 'opl_fleet_matrix_event.v1',
      type: 'pane_upsert',
      ts: new Date().toISOString(),
      pane: this.publicPane(pane),
    });
    pane.collapseTimer = setTimeout(() => {
      this.removePaneImmediately(pane.paneId);
    }, COLLAPSE_TRANSITION_MS);
    pane.collapseTimer.unref?.();
  }

  removePane(paneId: string): boolean {
    return this.removePaneImmediately(paneId);
  }

  private removePaneImmediately(paneId: string): boolean {
    const existing = this.panes.get(paneId);
    if (!existing) return false;
    if (existing.collapseTimer) clearTimeout(existing.collapseTimer);
    this.panes.delete(paneId);
    this.broadcast({
      schema: 'opl_fleet_matrix_event.v1',
      type: 'pane_remove',
      ts: new Date().toISOString(),
      paneId,
    });
    return true;
  }

  private publicPane(pane: InternalPane): MatrixPaneSnapshot {
    const lines = pane.partialLine ? [...pane.lines, pane.partialLine].slice(-MAX_BUFFER_LINES) : [...pane.lines];
    return {
      paneId: pane.paneId,
      executedOn: pane.executedOn,
      routeChannel: pane.routeChannel,
      originCarrier: pane.originCarrier,
      originContext: pane.originContext,
      taskCategory: pane.taskCategory,
      commandSummary: pane.commandSummary,
      lifecycle: pane.lifecycle,
      status: pane.status,
      startedAt: pane.startedAt,
      finishedAt: pane.finishedAt,
      exitCode: pane.exitCode,
      durationMs: pane.durationMs,
      peakRssMb: pane.peakRssMb,
      woken: pane.woken,
      pinned: pane.pinned,
      docked: pane.docked,
      lingerFrozen: pane.lingerFrozen,
      lingerTotalMs: pane.lingerTotalMs,
      lingerRemainingMs: pane.lingerRemainingMs,
      lineCount: pane.lineCount,
      lines,
    };
  }

  private broadcast(event: MatrixEventEnvelope): void {
    if (this.subscribers.size === 0) return;
    for (const listener of this.subscribers) {
      try {
        listener(event);
      } catch {
        // ignore broken subscriber
      }
    }
  }
}

export const matrixBus = new MatrixStreamBus();
