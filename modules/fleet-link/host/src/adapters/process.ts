import { spawn, execFile, type ChildProcess, type ChildProcessWithoutNullStreams } from "node:child_process";
import { EventEmitter } from "node:events";
import { type Readable } from "node:stream";
import { setTimeout as delay } from "node:timers/promises";
import { promisify } from "node:util";
import { LinkError, fields, isRecord, type Fields } from "../types.js";
import { classifyTextFailure, redactSecrets, tailBytes, type StructuredFailure } from "./failure.js";

const run = promisify(execFile);
const stderrBuffers = new WeakMap<ChildProcess, string>();
const stderrListeners = new WeakSet<ChildProcess>();

export interface DescendantProcess {
  pid: number;
  ppid: number;
  startedAt: string;
  command: string;
}

function trackStderr(child: ChildProcess) {
  if (stderrListeners.has(child) || !child.stderr) return;
  stderrListeners.add(child);
  stderrBuffers.set(child, "");
  child.stderr.setEncoding("utf8");
  child.stderr.on("data", (chunk: string | Buffer) => {
    const current = stderrBuffers.get(child) ?? "";
    const next = current + (typeof chunk === "string" ? chunk : chunk.toString("utf8"));
    stderrBuffers.set(child, tailBytes(next, 8 * 1024));
  });
}

/** Return the redacted UTF-8-safe tail of a child process stderr buffer. */
export function stderrTail(child: ChildProcess): string {
  trackStderr(child);
  return tailBytes(redactSecrets(stderrBuffers.get(child) ?? ""), 2048);
}

function parsePs(output: string): DescendantProcess[] {
  const rows: DescendantProcess[] = [];
  for (const line of output.split("\n")) {
    const match = /^\s*(\d+)\s+(\d+)\s+(.{24})(?:\s+(.*))?$/.exec(line);
    if (!match) continue;
    rows.push({ pid: Number(match[1]), ppid: Number(match[2]), startedAt: match[3]!.trim(), command: match[4]?.trim() ?? "" });
  }
  return rows;
}

/** List live descendants on macOS and Linux. */
export async function sampleDescendants(rootPid: number): Promise<DescendantProcess[]> {
  if (process.platform === "win32" || !Number.isInteger(rootPid) || rootPid < 1) return [];
  const output = await Promise.resolve()
    .then(() => run("ps", ["-eo", "pid=,ppid=,lstart=,command="], { timeout: 1000, maxBuffer: 2 * 1024 * 1024 }))
    .then(value => value.stdout)
    .catch(() => "");
  const rows = parsePs(output);
  const byParent = new Map<number, DescendantProcess[]>();
  for (const row of rows) {
    const list = byParent.get(row.ppid) ?? [];
    list.push(row);
    byParent.set(row.ppid, list);
  }
  const result: DescendantProcess[] = [];
  const pending = [...(byParent.get(rootPid) ?? [])];
  const seen = new Set<number>();
  while (pending.length) {
    const row = pending.shift()!;
    if (seen.has(row.pid)) continue;
    seen.add(row.pid);
    result.push(row);
    pending.push(...(byParent.get(row.pid) ?? []));
  }
  return result;
}

function alive(pid: number): boolean {
  try { process.kill(pid, 0); return true; }
  catch (error) { return isRecord(error) && error.code !== "ESRCH"; }
}

function signal(pid: number, value: NodeJS.Signals) {
  try { process.kill(pid, value); } catch { /* The process already exited. */ }
}

/** Terminate a detached child process group and any descendants that escaped it. */
export async function killProcessTree(child: ChildProcess, trackedPids: Iterable<number> = []): Promise<void> {
  const rootPid = child.pid;
  if (!rootPid) return;
  const descendants = await sampleDescendants(rootPid);
  const pids = new Set<number>([...descendants.map(row => row.pid), ...trackedPids]);
  if (process.platform !== "win32") signal(-rootPid, "SIGTERM");
  signal(rootPid, "SIGTERM");
  for (const pid of pids) if (pid > 0 && pid !== process.pid) signal(pid, "SIGTERM");
  const deadline = Date.now() + 2000;
  while (Date.now() < deadline && (alive(rootPid) || [...pids].some(pid => alive(pid)))) await delay(50, undefined, { ref: false });
  if (process.platform !== "win32") signal(-rootPid, "SIGKILL");
  signal(rootPid, "SIGKILL");
  for (const pid of pids) if (pid > 0 && pid !== process.pid) signal(pid, "SIGKILL");
}

/** Bound each NDJSON record even when a sender never writes a newline. */
export async function* lines(stream: Readable, maxLine = 16 * 1024 * 1024): AsyncGenerator<string> {
  let parts: Buffer[] = [];
  let size = 0;
  for await (const value of stream) {
    const chunk = Buffer.isBuffer(value) ? value : Buffer.from(value);
    let start = 0;
    while (start < chunk.length) {
      const newline = chunk.indexOf(10, start);
      const part = chunk.subarray(start, newline === -1 ? chunk.length : newline);
      size += part.length;
      if (size > maxLine) throw new LinkError("link_agent_output_overflow", "Harness output exceeded the per-record limit", 502);
      if (part.length) parts.push(part);
      if (newline === -1) break;
      yield Buffer.concat(parts, size).toString("utf8").trimEnd();
      parts = [];
      size = 0;
      start = newline + 1;
    }
  }
  if (size) yield Buffer.concat(parts, size).toString("utf8").trimEnd();
}

export function parseLine(line: string): Fields | undefined {
  try { const value: unknown = JSON.parse(line); if (isRecord(value)) return value; }
  catch { /* An in-progress record or a non-protocol stdout line. */ }
}

export async function stopProcess(process: ChildProcessWithoutNullStreams) {
  if (process.exitCode !== null || process.signalCode !== null || !process.pid) return;
  const closed = new Promise<void>(resolve => process.once("close", () => resolve()));
  await killProcessTree(process);
  await Promise.race([closed, delay(1000, undefined, { ref: false })]);
}

export interface ActivityWatchdogSnapshot {
  reason: "first_activity" | "idle" | "tool";
  liveDescendants: DescendantProcess[];
  descendants: DescendantProcess[];
  stderrTail: string;
}

export interface ActivityWatchdogOptions {
  rootPid?: number;
  child?: ChildProcess;
  firstActivityMs?: number;
  idleMs?: number;
  toolMs?: number;
  checkIntervalMs?: number;
  stderrTail?: () => string;
  onStall?: (snapshot: ActivityWatchdogSnapshot) => void | Promise<void>;
}

export class ActivityWatchdog extends EventEmitter {
  private readonly rootPid: number;
  private readonly options: Required<Pick<ActivityWatchdogOptions, "firstActivityMs" | "idleMs" | "toolMs" | "checkIntervalMs">> & ActivityWatchdogOptions;
  private readonly startedAt = Date.now();
  private lastActivity?: number;
  private readonly tools = new Map<string, number>();
  private timer?: NodeJS.Timeout;
  private reported = new Set<string>();

  constructor(rootPid: number, options?: ActivityWatchdogOptions);
  constructor(options: ActivityWatchdogOptions);
  constructor(rootPidOrOptions: number | ActivityWatchdogOptions, supplied: ActivityWatchdogOptions = {}) {
    super();
    const options = typeof rootPidOrOptions === "number" ? supplied : rootPidOrOptions;
    this.rootPid = typeof rootPidOrOptions === "number" ? rootPidOrOptions : options.rootPid ?? options.child?.pid ?? 0;
    this.options = { firstActivityMs: 180_000, idleMs: 900_000, toolMs: 7_200_000, checkIntervalMs: 10_000, ...options };
    this.start();
  }

  start() {
    if (this.timer) return this;
    if ([this.options.firstActivityMs, this.options.idleMs, this.options.toolMs].some(value => value > 0) && this.options.checkIntervalMs > 0) {
      this.timer = setInterval(() => { void this.check(); }, this.options.checkIntervalMs);
      this.timer.unref();
    }
    return this;
  }

  markActivity(text?: string) {
    if (text && /reconnecting|retry(?:ing|able)?/i.test(text)) return;
    this.lastActivity = Date.now();
    this.reported.clear();
  }
  toolStarted(id: string) { this.tools.set(id, Date.now()); this.markActivity(); }
  toolEnded(id: string) { this.tools.delete(id); this.reported.delete("tool:" + id); this.markActivity(); }

  private async check() {
    const now = Date.now();
    let reason: ActivityWatchdogSnapshot["reason"] | undefined;
    let reportKey = "";
    if (this.options.firstActivityMs > 0 && !this.lastActivity && now - this.startedAt >= this.options.firstActivityMs) {
      reason = "first_activity"; reportKey = reason;
    } else {
      for (const [id, started] of this.tools) {
        if (this.options.toolMs > 0 && now - started >= this.options.toolMs) { reason = "tool"; reportKey = "tool:" + id; break; }
      }
      if (!reason && this.options.idleMs > 0 && this.lastActivity !== undefined && now - this.lastActivity >= this.options.idleMs) {
        reason = "idle"; reportKey = reason;
      }
    }
    if (!reason || this.reported.has(reportKey)) return;
    this.reported.add(reportKey);
    const liveDescendants = await sampleDescendants(this.rootPid);
    const rawTail = this.options.stderrTail?.() ?? (this.options.child ? stderrTail(this.options.child) : "");
    const snapshot: ActivityWatchdogSnapshot = { reason, liveDescendants, descendants: liveDescendants, stderrTail: tailBytes(redactSecrets(rawTail), 2048) };
    this.emit("stall", snapshot);
    await this.options.onStall?.(snapshot);
  }

  stop() { if (this.timer) clearInterval(this.timer); this.timer = undefined; }
  close() { this.stop(); }
}

export class OwnerRpc extends EventEmitter {
  readonly child: ChildProcessWithoutNullStreams;
  closed = false;
  private nextId = 0;
  private readonly pending = new Map<number, { resolve(value: unknown): void; reject(error: Error): void; timer: NodeJS.Timeout }>();
  private cleanup?: Promise<void>;

  constructor(binary: string, args: string[], options: { cwd?: string; env?: NodeJS.ProcessEnv; jsonrpc?: boolean } = {}) {
    super();
    this.child = spawn(binary, args, { cwd: options.cwd, env: options.env, stdio: "pipe", windowsHide: true, detached: process.platform !== "win32" });
    trackStderr(this.child);
    this.version = options.jsonrpc ? { jsonrpc: "2.0" } : {};
    this.child.stdin.on("error", () => this.disconnect(classifyTextFailure("Harness stdin failed to write")));
    this.child.once("error", () => this.disconnect(classifyTextFailure("Harness process failed to start")));
    this.child.once("exit", (code, signalCode) => {
      const failure = code === 0 && !signalCode ? undefined : classifyTextFailure(stderrTail(this.child) || (signalCode ? `process signal ${signalCode}` : "process exited"));
      this.disconnect(failure);
      void this.scheduleCleanup();
    });
    this.child.once("close", () => { void this.scheduleCleanup(); });
    void this.consume().catch(() => this.disconnect());
  }
  private readonly version: Fields;

  stderrTail() { return stderrTail(this.child); }

  private async scheduleCleanup() {
    if (this.cleanup) return this.cleanup;
    this.cleanup = new Promise<void>(resolve => {
      const timer = setTimeout(resolve, 2000);
      timer.unref();
    }).then(async () => {
      this.child.stdout.destroy();
      this.child.stderr.destroy();
      await killProcessTree(this.child);
    });
    return this.cleanup;
  }

  private async consume() {
    try {
      for await (const line of lines(this.child.stdout, 64 * 1024 * 1024)) {
        if (this.closed) return;
        const message = parseLine(line);
        if (!message) continue;
        if (typeof message.method === "string") { this.emit("message", message); continue; }
        if (typeof message.id !== "number") { this.emit("record", message); continue; }
        const entry = this.pending.get(message.id);
        if (!entry) continue;
        this.pending.delete(message.id);
        clearTimeout(entry.timer);
        if (message.error) {
          const error = fields(message.error);
          const reason = typeof error.message === "string" ? error.message : "";
          const rejected = new LinkError("link_owner_rejected", "Harness rejected the request", 502);
          const failure = classifyTextFailure(reason);
          entry.reject(Object.assign(rejected, { ownerCode: error.code, ownerReason: reason, failure }));
        } else entry.resolve(message.result);
      }
    } catch (error) {
      if (error instanceof LinkError && error.code === "link_agent_output_overflow") {
        await killProcessTree(this.child);
        this.disconnect(Object.assign(classifyTextFailure(error.message), { kind: "AGENT_CRASHED" as const }));
      } else this.disconnect();
      return;
    }
    this.disconnect();
  }

  private write(message: Fields) {
    if (this.closed) throw new LinkError("link_harness_offline", "Harness connection closed", 503);
    this.child.stdin.write(JSON.stringify({ ...this.version, ...message }) + "\n");
  }
  request(method: string, params: Fields = {}, timeout = 15_000): Promise<unknown> {
    const id = ++this.nextId;
    return new Promise((resolve, reject) => {
      if (this.closed) { reject(new LinkError("link_harness_offline", "Harness connection closed", 503)); return; }
      const timer = setTimeout(() => { this.pending.delete(id); reject(Object.assign(new LinkError("link_owner_timeout", "Harness response timed out", 504), { failure: classifyTextFailure("timeout") as StructuredFailure })); }, timeout);
      this.pending.set(id, { resolve, reject, timer });
      try { this.write({ id, method, params }); }
      catch (error) { clearTimeout(timer); this.pending.delete(id); reject(error); }
    });
  }
  notify(method: string, params?: Fields) { this.write({ method, params }); }
  /** Write a non-JSON-RPC record to an owner that uses newline-delimited JSON. */
  send(value: Fields) {
    if (this.closed) throw new LinkError("link_harness_offline", "Harness connection closed", 503);
    this.child.stdin.write(JSON.stringify(value) + "\n");
  }
  respond(id: string | number, result: Fields) { this.write({ id, result }); }
  reject(id: string | number) { this.write({ id, error: { code: -32601, message: "Client method unavailable" } }); }

  private disconnect(failure?: StructuredFailure) {
    if (this.closed) return;
    this.closed = true;
    for (const { timer, reject } of this.pending.values()) {
      clearTimeout(timer);
      const error = new LinkError("link_harness_offline", "Harness connection closed", 503);
      reject(failure ? Object.assign(error, { failure }) : error);
    }
    this.pending.clear();
    this.emit("disconnected");
  }
  async close() { this.disconnect(); await stopProcess(this.child); }
}

