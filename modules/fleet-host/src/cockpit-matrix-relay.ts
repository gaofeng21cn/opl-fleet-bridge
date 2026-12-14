import os from 'node:os';
import { matrixBus, type MatrixEventEnvelope } from './matrix-bus.ts';

export interface CockpitMatrixRelayOptions {
  baseUrl?: string;
  token?: string;
  machineId?: string;
  batchMs?: number;
  maxBatchEvents?: number;
  maxBatchBytes?: number;
}

export interface RunningCockpitMatrixRelay {
  stop: () => void;
}

function sanitizeMachineId(raw: string): string {
  const cleaned = raw.trim().replace(/[^a-zA-Z0-9._-]+/g, '-').replace(/^-+|-+$/g, '');
  return (cleaned || 'opl-host').slice(0, 80);
}

export function startCockpitMatrixRelay(
  opts: CockpitMatrixRelayOptions = {},
): RunningCockpitMatrixRelay | null {
  if (process.env.OPL_COCKPIT_MATRIX_RELAY === '0') return null;

  const baseUrlRaw = (opts.baseUrl ?? process.env.OPL_COCKPIT_URL ?? '').trim().replace(/\/+$/, '');
  const token = (
    opts.token ??
    process.env.OPL_COCKPIT_PUSH_TOKEN ??
    process.env.AGENT_PUSH_TOKEN ??
    ''
  ).trim();
  if (!baseUrlRaw || !token) return null;

  let endpointUrl: string;
  try {
    const parsed = new URL(baseUrlRaw);
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') return null;
    const machineId = sanitizeMachineId(
      opts.machineId ?? process.env.OPL_COCKPIT_MACHINE_ID ?? os.hostname(),
    );
    endpointUrl = `${parsed.origin}/api/v1/agents/${encodeURIComponent(machineId)}/matrix`;
  } catch {
    return null;
  }

  const batchMs = Math.max(50, opts.batchMs ?? 250);
  const maxBatchEvents = Math.max(1, opts.maxBatchEvents ?? 32);
  const maxBatchBytes = Math.max(1024, opts.maxBatchBytes ?? 64 * 1024);

  let stopped = false;
  let flushTimer: ReturnType<typeof setTimeout> | null = null;
  let backoffUntil = 0;
  let failureCount = 0;
  let hasEmittedNonEmptySnapshot = false;
  const queue: string[] = [];

  function scheduleFlush(delayMs = batchMs): void {
    if (stopped || flushTimer || queue.length === 0) return;
    flushTimer = setTimeout(() => {
      flushTimer = null;
      void flush();
    }, delayMs);
    flushTimer.unref?.();
  }

  async function flush(): Promise<void> {
    if (stopped || queue.length === 0) return;
    const now = Date.now();
    if (now < backoffUntil) {
      scheduleFlush(Math.max(250, backoffUntil - now));
      return;
    }

    const batch: string[] = [];
    let byteCount = 16;
    while (queue.length > 0 && batch.length < maxBatchEvents) {
      const next = queue[0];
      if (batch.length > 0 && byteCount + next.length + 1 > maxBatchBytes) {
        break;
      }
      batch.push(queue.shift()!);
      byteCount += next.length + 1;
    }
    if (batch.length === 0) return;

    const payload = `{"events":[${batch.join(',')}]}`;
    try {
      const controller = new AbortController();
      const timeout = setTimeout(() => controller.abort(), 8000);
      timeout.unref?.();
      try {
        const response = await fetch(endpointUrl, {
          method: 'POST',
          headers: {
            Authorization: `Bearer ${token}`,
            'Content-Type': 'application/json',
          },
          body: payload,
          signal: controller.signal,
        });
        if (response.status === 404) {
          failureCount = Math.max(failureCount + 1, 4);
          backoffUntil = Date.now() + 60_000;
          return;
        }
        if (!response.ok) {
          throw new Error(`HTTP ${response.status}`);
        }
        const jsonBody = (await response.json().catch(() => null)) as { disabled?: boolean } | null;
        if (jsonBody?.disabled === true) {
          // Back off quietly for 60s when Gateway disables live stream; auto-recovers when re-enabled
          queue.length = 0;
          backoffUntil = Date.now() + 60_000;
          return;
        }
        failureCount = 0;
        backoffUntil = 0;
      } finally {
        clearTimeout(timeout);
      }
    } catch {
      failureCount += 1;
      const delay = Math.min(60_000, 5_000 * 2 ** Math.min(failureCount - 1, 3));
      backoffUntil = Date.now() + delay;
    }

    if (!stopped && queue.length > 0) {
      scheduleFlush(backoffUntil > Date.now() ? backoffUntil - Date.now() : 50);
    }
  }

  const unsubscribe = matrixBus.subscribe((event: MatrixEventEnvelope) => {
    if (stopped) return;
    if (event.type === 'bridge_nodes' || event.type === 'pending_queue') return;
    if (event.type === 'snapshot') {
      if (event.panes.length === 0 && !hasEmittedNonEmptySnapshot) return;
      hasEmittedNonEmptySnapshot = event.panes.length > 0;
    } else if (event.type === 'pane_upsert' || event.type === 'pane_chunk') {
      hasEmittedNonEmptySnapshot = true;
    }
    if (queue.length >= maxBatchEvents) {
      queue.shift();
    }
    queue.push(JSON.stringify(event));
    scheduleFlush();
  });

  return {
    stop: () => {
      if (stopped) return;
      stopped = true;
      unsubscribe();
      if (flushTimer) {
        clearTimeout(flushTimer);
        flushTimer = null;
      }
      queue.length = 0;
    },
  };
}
