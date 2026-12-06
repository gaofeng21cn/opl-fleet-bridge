import type { IncomingHttpHeaders } from "node:http";
import { PassThrough, Readable, type Writable } from "node:stream";
import { remoteHost, remoteLoopback } from "./vendor.js";

export const LINK_VIRTUAL_PORT = 43177;
const ORIGIN = "http://127.0.0.1:" + LINK_VIRTUAL_PORT;
const SAFE_HEADERS = new Set(["authorization", "content-type", "accept", "if-match", "accept-encoding", "last-event-id"]);
const MAX_READ = 64 * 1024;
const MAX_RESPONSE = 64 * 1024 * 1024;
type Value = string | number | string[];
export interface PeerContext { connectionId: string; peerDeviceId: string; peerIdentityKey: string }
export interface LinkRequest extends Readable { url?: string; method?: string; headers: IncomingHttpHeaders }
export interface LinkResponse extends Writable {
  headersSent: boolean;
  writeHead(status: number, headers?: Record<string, Value>): this;
}
export type LinkHandler = (request: LinkRequest, response: LinkResponse, context?: PeerContext) => Promise<void>;

class VirtualResponse extends PassThrough implements LinkResponse {
  headersSent = false;
  private finishHead!: (head: { status: number; headers: [string, string][] }) => void;
  readonly head = new Promise<{ status: number; headers: [string, string][] }>((resolve, reject) => {
    this.finishHead = resolve;
    this.once("error", reject);
  });
  constructor() { super({ highWaterMark: 1024 * 1024 }); }
  writeHead(status: number, headers: Record<string, Value> = {}) {
    if (this.headersSent) throw new Error("Response already started");
    this.headersSent = true;
    this.finishHead({ status, headers: Object.entries(headers).map(([key, value]) => [key, String(value)]) });
    return this;
  }
}
interface Handle { req: LinkRequest; res: VirtualResponse; touched: number; total: number; reading: boolean }

/** Minimal in-process byte carrier. Paths never resolve to an actual HTTP listener. */
export class LinkLoopback {
  private readonly handles = new Map<string, Handle>();
  private readonly timer: NodeJS.Timeout;
  private closed = false;
  constructor(private readonly options: { context: PeerContext; handle: LinkHandler; idleMs?: number }) {
    this.timer = setInterval(() => {
      for (const [id, handle] of this.handles) if (Date.now() - handle.touched > 60_000) this.close(id);
    }, 10_000);
    this.timer.unref();
  }
  async call(input: unknown) {
    const [{ RpcError }, { loopbackRequestSchema }] = await Promise.all([remoteHost(), remoteLoopback()]);
    if (this.closed) throw new RpcError("TRANSPORT_CLOSED", "Connection closed");
    const parsed = loopbackRequestSchema.safeParse(input);
    if (!parsed.success) throw new RpcError("INVALID_MESSAGE", "Invalid loopback request");
    const value = parsed.data;
    if (value.op === "close") { this.close(value.id); return { closed: true }; }
    if (value.op === "http.open") {
      const target = new URL(value.path, ORIGIN);
      if (value.port !== LINK_VIRTUAL_PORT || target.origin !== ORIGIN || !target.pathname.startsWith("/api/link/") ||
        /^\/api\/link\/(?:pair|devices)(?:\/|$)/.test(target.pathname)) {
        throw new RpcError("LOOPBACK_PORT_DENIED", "Only Link companion routes are available");
      }
      if (this.handles.has(value.id)) throw new RpcError("REQUEST_CONFLICT", "Request handle is already in use");
      if (this.handles.size >= 16) throw new RpcError("RATE_LIMITED", "Too many active requests");
      const bytes = Buffer.from(value.body ?? "", "base64");
      if (bytes.length > 1024 * 1024) throw new RpcError("REQUEST_TOO_LARGE", "Use attachment chunks");
      const headers: IncomingHttpHeaders = { host: "127.0.0.1:" + LINK_VIRTUAL_PORT };
      for (const [key, entry] of value.headers) {
        const name = key.toLowerCase();
        if (!SAFE_HEADERS.has(name) || headers[name] !== undefined) throw new RpcError("INVALID_MESSAGE", "Unsupported or duplicate request header");
        headers[name] = entry;
      }
      const req = Object.assign(Readable.from(bytes.length ? [bytes] : [], { autoDestroy: false }), {
        url: target.pathname + target.search, method: value.method, headers
      });
      const res = new VirtualResponse();
      this.handles.set(value.id, { req, res, touched: Date.now(), total: 0, reading: false });
      void Promise.resolve().then(() => this.options.handle(req, res, this.options.context))
        .catch(() => res.destroy(new Error("Link request failed")));
      let timer: NodeJS.Timeout | undefined;
      try {
        return await Promise.race([res.head, new Promise<never>((_, reject) => {
          timer = setTimeout(() => reject(new Error("Timed out")), 20_000);
        })]);
      } catch {
        this.close(value.id);
        throw new RpcError("LOOPBACK_UNAVAILABLE", "Host did not finish the request. Refresh its state.");
      } finally { clearTimeout(timer); }
    }
    if (value.op !== "http.read") throw new RpcError("METHOD_NOT_FOUND", "Only Link HTTP requests are available");
    const item = this.handles.get(value.id);
    if (!item) throw new RpcError("LOOPBACK_CLOSED", "Request closed; refresh the host state");
    if (item.reading) throw new RpcError("REQUEST_CONFLICT", "Only one read may be pending");
    item.touched = Date.now();
    item.reading = true;
    try {
      const res = item.res;
      if (!res.readableLength && !res.readableEnded && !res.destroyed) await this.waitForData(res);
      if (this.handles.get(value.id) !== item || res.destroyed && !res.readableEnded) throw new Error("Closed");
      const chunk = res.read(Math.min(res.readableLength || MAX_READ, MAX_READ)) as Buffer | null;
      item.total += chunk?.length ?? 0;
      if (item.total > MAX_RESPONSE) throw new Error("Response too large");
      const done = !chunk && (res.readableEnded || res.destroyed || res.writableFinished);
      if (done) this.close(value.id);
      return { data: chunk?.toString("base64") ?? "", done };
    } catch {
      this.close(value.id);
      throw new RpcError("LOOPBACK_READ_FAILED", "Response closed; refresh the canonical state");
    } finally { item.reading = false; }
  }
  private waitForData(res: VirtualResponse) {
    return new Promise<void>((resolve, reject) => {
      const ready = () => finish();
      const failed = () => finish(new Error("Closed"));
      const timer = setTimeout(() => finish(new Error("Idle")), this.options.idleMs ?? 20_000);
      function finish(error?: Error) {
        clearTimeout(timer);
        res.off("readable", ready).off("end", ready).off("close", ready).off("error", failed);
        if (error) reject(error); else resolve();
      }
      res.once("readable", ready).once("end", ready).once("close", ready).once("error", failed);
    });
  }
  close(id: string) {
    const item = this.handles.get(id);
    this.handles.delete(id);
    item?.req.destroy();
    item?.res.destroy();
  }
  closeAll() {
    this.closed = true;
    clearInterval(this.timer);
    for (const id of this.handles.keys()) this.close(id);
  }
}

