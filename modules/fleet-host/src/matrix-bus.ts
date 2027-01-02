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
  | { schema: 'opl_fleet_matrix_event.v1'; type: 'pane_upsert'; ts: string; pane: MatrixPaneSnapshot }
  | {
      schema: 'opl_fleet_matrix_event.v1';
      type: 'pane_chunk';
      ts: string;
      paneId: string;
      stream: 'stdout' | 'stderr' | 'meta';
      chunk: string;
      lineCount: number;
    }
  | { schema: 'opl_fleet_matrix_event.v1'; type: 'pane_remove'; ts: string; paneId: string }
  | { schema: 'opl_fleet_matrix_event.v1'; type: 'bridge_nodes'; ts: string; bridgeNodes: MatrixBridgeNodeBrief[] }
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
    listener(this.envelope({
      type: 'snapshot',
      panes: this.getSnapshotPanes(),
      bridgeNodes: this.bridgeNodes,
      pendingQueue: this.pendingQueue,
      queuedTotal: this.queuedTotal,
    }));
    if (wasZero) this.notifySubscriberChange();
    return () => {
      this.subscribers.delete(listener);
      if (this.subscribers.size === 0) this.notifySubscriberChange();
    };
  }

  updateBridgeNodes(nodes: MatrixBridgeNodeBrief[]): void {
    this.bridgeNodes = nodes.slice(0, 24);
    this.emit({ type: 'bridge_nodes', bridgeNodes: this.bridgeNodes });
  }

  updatePendingQueue(items: MatrixPendingQueueBrief[], total?: number): void {
    this.pendingQueue = items.slice(0, 24);
    this.queuedTotal = typeof total === 'number' && Number.isFinite(total)
      ? Math.max(this.pendingQueue.length, Math.round(total))
      : this.pendingQueue.length;
    this.emit({ type: 'pending_queue', pendingQueue: this.pendingQueue, queuedTotal: this.queuedTotal });
  }

  getSnapshotPendingQueue(): { pendingQueue: MatrixPendingQueueBrief[]; queuedTotal: number } {
    return { pendingQueue: [...this.pendingQueue], queuedTotal: this.queuedTotal };
  }

  getSnapshotPanes(): MatrixPaneSnapshot[] {
    return [...this.panes.values()].map((p) => this.publicPane(p));
  }

  startPane(input: MatrixStartInput, dynamicSecrets: string[] = []): MatrixPaneSnapshot {
    this.evictOverflowIfNeeded();
    const existing = this.panes.get(input.paneId);
    if (existing?.collapseTimer) clearTimeout(existing.collapseTimer);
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
      commandSummary: redactStreamSecrets(input.commandSummary || 'task', dynamicSecrets).slice(0, 160),
      lifecycle: initialLines.length > 0 ? 'running' : 'spawning',
      status: 'running',
      startedAt: input.startedAt || new Date().toISOString(),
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
    this.emit({ type: 'pane_upsert', pane: snap });
    return snap;
  }

  appendChunk(
    paneId: string,
    stream: 'stdout' | 'stderr' | 'meta',
    rawChunk: string,
    dynamicSecrets: string[] = [],
  ): void {
    const pane = rawChunk ? this.panes.get(paneId) : undefined;
    if (!pane) return;
    const sanitized = redactStreamSecrets(rawChunk, dynamicSecrets);
    if (!sanitized) return;
    if (pane.lifecycle === 'spawning') pane.lifecycle = 'running';
    this.ingestLinesIntoRingBuffer(pane, sanitized);
    this.emit({ type: 'pane_chunk', paneId, stream, chunk: sanitized, lineCount: pane.lineCount });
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
    const dur = input.durationMs ?? Math.max(0, Date.parse(finIso) - Date.parse(pane.startedAt));
    const isOk = input.status === 'completed' && (input.exitCode == null || input.exitCode === 0);
    const lingerMs = input.lingerMsOverride ?? (isOk ? DEFAULT_SUCCESS_LINGER_MS : DEFAULT_FAILURE_LINGER_MS);
    Object.assign(pane, {
      status: input.status,
      exitCode: input.exitCode ?? (isOk ? 0 : 1),
      finishedAt: finIso,
      durationMs: Number.isFinite(dur) ? dur : 0,
      lifecycle: 'lingering' as MatrixPaneLifecycle,
      lingerTotalMs: lingerMs,
      lingerRemainingMs: lingerMs,
      lastTickMs: Date.now(),
    });
    if (typeof input.peakRssMb === 'number' && Number.isFinite(input.peakRssMb)) {
      pane.peakRssMb = input.peakRssMb;
    }
    this.ensureLingerTicker();
    const snap = this.publicPane(pane);
    this.emit({ type: 'pane_upsert', pane: snap });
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
    const pane = paneId ? this.panes.get(paneId) : undefined;
    if (!pane) return { ok: false, activePanes: this.panes.size };
    if (action === 'dismiss') {
      pane.pinned = false;
      this.beginCollapse(pane);
      return { ok: true, activePanes: this.panes.size };
    }
    if (action === 'pin') pane.pinned = true;
    else if (action === 'dock') pane.docked = true;
    else if (action === 'undock') pane.docked = false;
    else if (action === 'freeze') pane.lingerFrozen = true;
    else if (action === 'unpin' || action === 'unfreeze') {
      if (action === 'unpin') pane.pinned = false;
      else pane.lingerFrozen = false;
      pane.lastTickMs = Date.now();
      if (pane.lifecycle === 'lingering') this.ensureLingerTicker();
    }
    this.emit({ type: 'pane_upsert', pane: this.publicPane(pane) });
    return { ok: true, activePanes: this.panes.size };
  }

  ingestExternalCliEvent(payload: Record<string, unknown>): void {
    const ev = String(payload.event || '');
    const rec = ev === 'complete' && payload.record && typeof payload.record === 'object'
      ? (payload.record as Record<string, unknown>)
      : payload;
    const runId = String(rec.run_id || '').trim();
    if (!runId || (ev !== 'start' && ev !== 'complete')) return;
    if (ev === 'start' || !this.panes.has(runId)) {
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
    if (ev === 'start') {
      const target = String(rec.executed_on || 'node');
      this.appendChunk(runId, 'meta', `\x1b[38;5;48m[opl-fleet]\x1b[0m dispatching -> ${target}...\n`);
      return;
    }
    const ensureNl = (s: string) => (s.endsWith('\n') ? s : `${s}\n`);
    if (typeof payload.stdout === 'string' && payload.stdout) {
      this.appendChunk(runId, 'stdout', ensureNl(payload.stdout));
    }
    if (typeof payload.stderr === 'string' && payload.stderr) {
      this.appendChunk(runId, 'stderr', `\x1b[38;5;203m${ensureNl(payload.stderr)}\x1b[0m`);
    }
    const rawStatus = String(rec.status || 'completed');
    const status: Exclude<MatrixTerminalStatus, 'running'> =
      rawStatus === 'completed' ? 'completed' : rawStatus === 'timed_out' ? 'timed_out' : 'failed';
    this.completePane({
      paneId: runId,
      status,
      exitCode: typeof rec.exit_code === 'number' ? rec.exit_code : status === 'completed' ? 0 : 1,
      finishedAt: typeof rec.finished_at === 'string' ? rec.finished_at : undefined,
      durationMs: typeof rec.duration_ms === 'number' ? rec.duration_ms : undefined,
      peakRssMb: typeof rec.peak_rss_mb === 'number' ? rec.peak_rss_mb : null,
    });
  }

  triggerDemoSwarm(): void {
    const batch = `demo-${Date.now().toString(36)}`;
    const scenarios: Array<{
      delayMs: number; id: string; node: string; channel: string; carrier: string;
      category: TaskCategory; cmd: string; woken?: boolean;
      frames: Array<[number, 'stdout' | 'stderr', string]>;
      doneAt: number; status: Exclude<MatrixTerminalStatus, 'running'>; exitCode: number; rss: number;
    }> = [
      {
        delayMs: 0, id: `${batch}-1`, node: 'gaofeng-mbp-i9', channel: 'lan', carrier: 'gemini',
        category: 'test', cmd: 'opl-flow: pytest -n auto tests/test_opl_fleet.py',
        frames: [
          [180, 'stdout', '\x1b[1;36m=== test session starts ===\x1b[0m\npytest-8.4, xdist-3.6 (8 workers)\n'],
          [620, 'stdout', 'gw0..gw3 [180]\n\x1b[32m........................................\x1b[0m [ 40%]\n'],
          [1350, 'stdout', '\x1b[32m........................................\x1b[0m [ 80%]\n'],
          [2100, 'stdout', '\x1b[32m....................\x1b[0m [100%]\n\x1b[1;32m180 passed in 1.92s\x1b[0m\n'],
        ],
        doneAt: 2300, status: 'completed', exitCode: 0, rss: 312.4,
      },
      {
        delayMs: 320, id: `${batch}-2`, node: 'gaofeng-workstation', channel: 'lan', carrier: 'codex',
        category: 'gpu_ml', cmd: 'med-vqa: torchrun --nproc_per_node=1 eval_latents.py --fp16', woken: true,
        frames: [
          [550, 'stdout', '\x1b[38;5;214m[WoL] Workstation awake in 1.8s (LAN 1GbE)\x1b[0m\n[CUDA] RTX 4090 (sm_89)\n'],
          [1100, 'stdout', 'Evaluating batches:  25% [32/128] 61.2it/s'],
          [1650, 'stdout', '\rEvaluating batches:  68% [87/128] 64.8it/s'],
          [2350, 'stdout', '\rEvaluating batches: 100% [128/128] 66.4it/s\n\x1b[1;32mAUROC=0.9482 F1=0.9130\x1b[0m\n'],
        ],
        doneAt: 2700, status: 'completed', exitCode: 0, rss: 4280.0,
      },
      {
        delayMs: 680, id: `${batch}-3`, node: 'gaofeng-mini-m5pro', channel: 'local', carrier: 'gemini',
        category: 'build', cmd: 'opl-fleet-host: swift build -c release --product OPLFleetHost',
        frames: [
          [950, 'stdout', 'Building for production... (arm64-apple-macosx15.0)\n'],
          [1550, 'stdout', '[5/9] Compiling GeminiCompanion MenuBarApp.swift\n[8/9] Linking OPLFleetHost\n'],
          [2450, 'stdout', '\x1b[1;32mBuild complete!\x1b[0m (1.77s)\n'],
        ],
        doneAt: 2650, status: 'completed', exitCode: 0, rss: 486.2,
      },
      {
        delayMs: 1050, id: `${batch}-4`, node: 'gaofeng-nuc', channel: 'lan', carrier: 'antigravity',
        category: 'docker_container', cmd: 'opl-hub: docker buildx build --platform linux/amd64 -t hub:canary .',
        frames: [
          [1300, 'stdout', '\x1b[34m#1 load Dockerfile\x1b[0m\n\x1b[34m#4 COPY package.json tsconfig.json ./\x1b[0m CACHED\n'],
          [1950, 'stdout', '\x1b[34m#6 RUN npm ci --omit=dev && npm run typecheck\x1b[0m\n'],
          [2800, 'stderr', '\x1b[1;31msrc/routes/webhook.ts(42,19): error TS2345\x1b[0m\nexit code: 2\n'],
        ],
        doneAt: 3050, status: 'failed', exitCode: 2, rss: 612.0,
      },
      {
        delayMs: 1400, id: `${batch}-5`, node: 'gaofeng-mbp-m4max', channel: 'tailscale_or_ssh',
        carrier: 'codex', category: 'media_render', cmd: 'science-video: ffmpeg -y -i ep69_master.mov -c:v libx264 out.mp4',
        frames: [
          [1700, 'stdout', 'Input #0 ep69_master.mov: 00:01:42.00, 1080x1920, 60 fps\n'],
          [2300, 'stdout', 'frame= 2840 fps=412 q=21.0 speed=6.87x'],
          [3150, 'stdout', '\rframe= 6120 fps=428 q=-1.0 speed=7.13x\n\x1b[1;32m[SHA-256] verified\x1b[0m\n'],
        ],
        doneAt: 3350, status: 'completed', exitCode: 0, rss: 924.5,
      },
    ];
    for (const sc of scenarios) {
      this.scheduleDemoTimer(() => this.startPane({
        paneId: sc.id, executedOn: sc.node, routeChannel: sc.channel, originCarrier: sc.carrier,
        taskCategory: sc.category, commandSummary: sc.cmd, woken: sc.woken,
      }), sc.delayMs);
      for (const [at, stream, text] of sc.frames) {
        this.scheduleDemoTimer(() => this.appendChunk(sc.id, stream, text), at);
      }
      this.scheduleDemoTimer(() => this.completePane({
        paneId: sc.id, status: sc.status, exitCode: sc.exitCode, peakRssMb: sc.rss,
      }), sc.doneAt);
    }
  }

  removePane(paneId: string): boolean {
    const existing = this.panes.get(paneId);
    if (!existing) return false;
    if (existing.collapseTimer) clearTimeout(existing.collapseTimer);
    this.panes.delete(paneId);
    this.emit({ type: 'pane_remove', paneId });
    return true;
  }

  shutdown(): void {
    if (this.lingerTimer) {
      clearInterval(this.lingerTimer);
      this.lingerTimer = null;
    }
    for (const t of this.demoTimers) clearTimeout(t);
    this.demoTimers.clear();
    for (const p of this.panes.values()) if (p.collapseTimer) clearTimeout(p.collapseTimer);
    this.panes.clear();
    this.subscribers.clear();
  }

  private scheduleDemoTimer(fn: () => void, ms: number): void {
    const t = setTimeout(() => { this.demoTimers.delete(t); fn(); }, ms);
    t.unref?.();
    this.demoTimers.add(t);
  }

  private notifySubscriberChange(): void {
    for (const cb of this.subscriberWakeCallbacks) {
      try { cb(this.subscribers.size); } catch { /* ignore */ }
    }
  }

  private evictOverflowIfNeeded(): void {
    if (this.panes.size < MAX_ACTIVE_PANES) return;
    const candidate = [...this.panes.values()].find(
      (p) => !p.pinned && (p.lifecycle === 'lingering' || p.lifecycle === 'collapsing'),
    );
    const evictId = candidate?.paneId ?? this.panes.keys().next().value;
    if (evictId) this.removePane(evictId);
  }

  private ingestLinesIntoRingBuffer(pane: InternalPane, text: string): void {
    const segments = (pane.partialLine + text.replace(/\r\n/g, '\n')).split('\n');
    pane.partialLine = segments.pop() ?? '';
    for (const seg of segments) {
      const cr = seg.split('\r');
      const eff = cr[cr.length - 1];
      if (cr.length > 1 && seg.startsWith('\r') && pane.lines.length > 0) pane.lines[pane.lines.length - 1] = eff;
      else { pane.lines.push(eff); pane.lineCount += 1; }
    }
    if (pane.partialLine.startsWith('\r') && pane.lines.length > 0) {
      const cr = pane.partialLine.split('\r');
      pane.lines[pane.lines.length - 1] = cr[cr.length - 1];
      pane.partialLine = '';
    }
    if (pane.lines.length > MAX_BUFFER_LINES) pane.lines.splice(0, pane.lines.length - MAX_BUFFER_LINES);
  }

  private ensureLingerTicker(): void {
    if (this.lingerTimer) return;
    this.lingerTimer = setInterval(() => {
      const now = Date.now();
      let any = false;
      for (const pane of [...this.panes.values()]) {
        if (pane.lifecycle !== 'lingering') continue;
        any = true;
        if (pane.pinned || pane.lingerFrozen) { pane.lastTickMs = now; continue; }
        pane.lingerRemainingMs = Math.max(0, pane.lingerRemainingMs - Math.max(0, now - pane.lastTickMs));
        pane.lastTickMs = now;
        if (pane.lingerRemainingMs <= 0) this.beginCollapse(pane);
      }
      if (!any && this.lingerTimer) { clearInterval(this.lingerTimer); this.lingerTimer = null; }
    }, LINGER_TICK_INTERVAL_MS);
    this.lingerTimer.unref?.();
  }

  private beginCollapse(pane: InternalPane): void {
    if (pane.lifecycle === 'collapsing') return;
    pane.lifecycle = 'collapsing';
    pane.lingerRemainingMs = 0;
    this.emit({ type: 'pane_upsert', pane: this.publicPane(pane) });
    pane.collapseTimer = setTimeout(() => { this.removePane(pane.paneId); }, COLLAPSE_TRANSITION_MS);
    pane.collapseTimer.unref?.();
  }

  private publicPane(pane: InternalPane): MatrixPaneSnapshot {
    const { partialLine, lastTickMs: _lt, collapseTimer: _ct, lines, ...rest } = pane;
    return { ...rest, lines: partialLine ? [...lines, partialLine].slice(-MAX_BUFFER_LINES) : [...lines] };
  }

  private envelope(body: Record<string, unknown>): MatrixEventEnvelope {
    return { schema: 'opl_fleet_matrix_event.v1', ts: new Date().toISOString(), ...body } as MatrixEventEnvelope;
  }

  private emit(body: Record<string, unknown>): void {
    if (this.subscribers.size === 0) return;
    const ev = this.envelope(body);
    for (const listener of this.subscribers) {
      try { listener(ev); } catch { /* ignore */ }
    }
  }
}

export const matrixBus = new MatrixStreamBus();
