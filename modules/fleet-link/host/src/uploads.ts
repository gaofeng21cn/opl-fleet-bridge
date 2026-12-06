import { randomUUID } from "node:crypto";
import { mkdir, open, readFile, readdir, rename, rm, stat } from "node:fs/promises";
import { basename, extname, join } from "node:path";
import { errorCode, privateDirectory, sha256, stableJson } from "./runtime.js";
import { LinkError, fields, required, string, type Fields } from "./types.js";
import { CHUNK_BYTES } from "./workspace.js";

const TTL = 600_000;
const MAX_FILE = 10 * 1024 * 1024;
const MAX_ATTACHMENTS = 5;
const STAGED_TTL = 24 * 60 * 60_000;
const invalidUpload = () => new LinkError("invalid_link_upload", "Invalid upload metadata or bytes");
export interface UploadScope { harnessId: string; threadId?: string; cwd: string }
interface Upload {
  id: string; deviceId: string; requestKey: string; signature: string; path: string; name: string; mimeType: string;
  size: number; digest: string; expiresAt: number; receivedBytes: number; status: "uploading" | "complete" | "failed";
  scope: UploadScope; chunks: Map<number, string>;
}
const projection = ({ id, size, expiresAt, receivedBytes, status }: Upload) => ({ id, size, receivedBytes, status, expiresAt: new Date(expiresAt).toISOString() });

function name(value: unknown) {
  const filename = required(value, "name", 180);
  if (filename.startsWith(".") || /[\\/:]/.test(filename) || basename(filename) !== filename) throw invalidUpload();
  return filename;
}

function decode(value: unknown, limit = CHUNK_BYTES) {
  if (typeof value !== "string" || value.length > Math.ceil(limit / 3) * 4) throw invalidUpload();
  const bytes = Buffer.from(value, "base64");
  if (!bytes.length || bytes.length > limit || bytes.toString("base64") !== value) throw invalidUpload();
  return bytes;
}

/** Serializes short file operations so revocation and repeat offsets have one owner. */
export class LinkUploads {
  private readonly uploads = new Map<string, Upload>();
  private readonly requests = new Map<string, string>();
  private queue: Promise<unknown> = Promise.resolve();
  private readonly timer: NodeJS.Timeout;
  private closed = false;
  private constructor(private readonly root: string, private readonly now: () => number) {
    this.timer = setInterval(() => { void this.serial(() => this.sweep()).catch(() => {}); }, 30_000);
    this.timer.unref();
  }

  static async open(root: string, now: () => number) {
    await privateDirectory(root);
    await privateDirectory(join(root, "staged"));
    // Upload receipts are process scoped. Incomplete files from a past daemon
    // cannot be claimed and can be removed before admitting requests.
    for (const item of await readdir(root)) if (/^[a-f0-9-]{36}\.part$/.test(item)) await rm(join(root, item), { force: true });
    return new LinkUploads(root, now);
  }
  private serial<T>(action: () => Promise<T>): Promise<T> {
    if (this.closed) return Promise.reject(new LinkError("link_host_closed", "Host is closing", 503));
    const operation = this.queue.then(action);
    this.queue = operation.catch(() => {});
    return operation;
  }
  private get(deviceId: string, id: string) {
    const upload = this.uploads.get(id);
    if (!upload || upload.deviceId !== deviceId || upload.expiresAt <= this.now()) {
      throw new LinkError("link_upload_not_found", "Upload expired or is unavailable", 404);
    }
    return upload;
  }
  private async delete(upload: Upload) {
    await rm(upload.path, { force: true });
    this.uploads.delete(upload.id);
    this.requests.delete(upload.requestKey);
  }
  private async sweep() {
    for (const upload of this.uploads.values()) if (upload.expiresAt <= this.now()) await this.delete(upload);
    for (const entry of await readdir(join(this.root, "staged"), { withFileTypes: true })) {
      if (!entry.isDirectory() || !/^[a-f0-9-]{36}$/.test(entry.name)) continue;
      const path = join(this.root, "staged", entry.name);
      const info = await stat(path).catch(() => undefined);
      if (info && this.now() - info.mtimeMs > STAGED_TTL) await rm(path, { recursive: true, force: true });
    }
  }
  create(deviceId: string, payload: Fields, scope: UploadScope) {
    return this.serial(async () => {
      if (Object.keys(payload).some(key => !["requestId", "harnessId", "threadId", "forkFromThreadId", "cwd", "name", "mimeType", "size", "sha256"].includes(key))) throw invalidUpload();
      const requestId = required(payload.requestId, "requestId", 128);
      if (!/^[A-Za-z0-9_-]{16,128}$/.test(requestId)) throw invalidUpload();
      const filename = name(payload.name);
      const mimeType = required(payload.mimeType, "mimeType", 160);
      const size = payload.size;
      const digest = string(payload.sha256).toLowerCase();
      if (typeof size !== "number" || !Number.isSafeInteger(size) || size < 1 || size > MAX_FILE || !/^[a-f0-9]{64}$/.test(digest)) throw invalidUpload();
      const requestKey = deviceId + ":" + requestId;
      const signature = sha256(stableJson({ filename, mimeType, size, digest, scope }));
      const previous = this.requests.get(requestKey);
      if (previous) {
        const item = this.get(deviceId, previous);
        if (item.signature !== signature) throw new LinkError("link_request_conflict", "Upload request ID was reused", 409);
        return projection(item);
      }
      if (this.uploads.size >= 64 || [...this.uploads.values()].filter(item => item.deviceId === deviceId).length >= 10) {
        throw new LinkError("link_upload_limit", "Finish or remove existing uploads", 429);
      }
      const id = randomUUID();
      const path = join(this.root, id + ".part");
      await (await open(path, "wx", 0o600)).close();
      const upload: Upload = { id, deviceId, requestKey, signature, path, name: filename, mimeType, size, digest,
        expiresAt: this.now() + TTL, receivedBytes: 0, status: "uploading", scope, chunks: new Map() };
      this.uploads.set(id, upload);
      this.requests.set(requestKey, id);
      return projection(upload);
    });
  }
  inspect(deviceId: string, id: string) { return projection(this.get(deviceId, id)); }
  append(deviceId: string, id: string, payload: Fields) {
    return this.serial(async () => {
      const item = this.get(deviceId, id);
      const offset = payload.offset;
      if (typeof offset !== "number" || !Number.isSafeInteger(offset) || offset < 0 || Object.keys(payload).some(key => key !== "offset" && key !== "base64")) throw invalidUpload();
      const bytes = decode(payload.base64);
      const digest = sha256(bytes);
      if (item.status === "failed") throw new LinkError("link_upload_checksum_mismatch", "Upload checksum did not match", 409);
      if (item.chunks.get(offset) === digest) return projection(item);
      if (item.status !== "uploading" || offset !== item.receivedBytes || offset + bytes.length > item.size || item.chunks.size >= 1024) {
        throw new LinkError("link_upload_offset_conflict", "Chunk does not follow the existing upload", 409);
      }
      const file = await open(item.path, "r+");
      try {
        let written = 0;
        while (written < bytes.length) {
          const result = await file.write(bytes, written, bytes.length - written, offset + written);
          if (!result.bytesWritten) throw new Error("Upload write stopped");
          written += result.bytesWritten;
        }
      } catch (error) { await file.truncate(offset); throw error; }
      finally { await file.close(); }
      item.chunks.set(offset, digest);
      item.receivedBytes += bytes.length;
      if (item.receivedBytes === item.size) {
        item.status = sha256(await readFile(item.path)) === item.digest ? "complete" : "failed";
        if (item.status === "failed") throw new LinkError("link_upload_checksum_mismatch", "Upload checksum did not match", 409);
      }
      return projection(item);
    });
  }
  remove(device: string, id: string) {
    return this.serial(async () => { await this.delete(this.get(device, id)); return { id, removed: true }; });
  }
  revoke(deviceId: string) {
    return this.serial(async () => { for (const item of this.uploads.values()) if (item.deviceId === deviceId) await this.delete(item); });
  }

  stage(deviceId: string, attachments: unknown, scope: UploadScope) {
    if (attachments === undefined || Array.isArray(attachments) && !attachments.length) return Promise.resolve({ inputs: [] as Fields[], discard: async () => {} });
    if (!Array.isArray(attachments) || attachments.length > MAX_ATTACHMENTS) throw new LinkError("link_attachment_limit", "Attach at most five files");
    return this.serial(async () => {
      const group = join(this.root, "staged", randomUUID());
      await mkdir(group, { mode: 0o700 });
      const discard = () => rm(group, { recursive: true, force: true });
      const inputs: Fields[] = [];
      const handled = new Set<string>();
      const staged: { upload: Upload; path: string }[] = [];
      try {
        for (const raw of attachments) {
          const item = fields(raw);
          const id = item.uploadId;
          const upload = typeof id === "string" ? this.get(deviceId, id) : undefined;
          if (upload && (Object.keys(item).length !== 1 || upload.status !== "complete" || stableJson(upload.scope) !== stableJson(scope))) {
            throw new LinkError("link_upload_scope_mismatch", "Upload belongs to a different device or conversation", 403);
          }
          if (!upload && Object.keys(item).some(key => !["name", "mimeType", "base64"].includes(key))) throw invalidUpload();
          const filename = upload?.name ?? name(item.name);
          if (handled.has(filename)) throw new LinkError("invalid_link_attachment", "Attachment names must be distinct");
          handled.add(filename);
          const path = join(group, filename);
          if (upload) {
            await rename(upload.path, path);
            staged.push({ upload, path });
          } else {
            const file = await open(path, "wx", 0o600);
            try { await file.writeFile(decode(item.base64, MAX_FILE)); }
            finally { await file.close(); }
          }
          const image = [".png", ".jpg", ".jpeg", ".gif", ".webp"].includes(extname(filename).toLowerCase());
          inputs.push(image ? { type: "localImage", path } : { type: "mention", name: filename, path });
        }
        for (const { upload } of staged) {
          this.uploads.delete(upload.id);
          this.requests.delete(upload.requestKey);
        }
        return { inputs, discard };
      } catch (error) {
        for (const { upload, path } of staged) {
          await rename(path, upload.path).catch(renameError => { if (errorCode(renameError) !== "ENOENT") throw renameError; });
        }
        await discard();
        throw error;
      }
    });
  }
  async close() {
    this.closed = true;
    clearInterval(this.timer);
    await this.queue;
    for (const item of this.uploads.values()) await this.delete(item);
  }
}

