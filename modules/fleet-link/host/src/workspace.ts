import { execFile } from "node:child_process";
import { constants, type Stats } from "node:fs";
import { lstat, open, opendir, realpath, stat } from "node:fs/promises";
import { basename, isAbsolute, join, relative, resolve, sep } from "node:path";
import { Readable } from "node:stream";
import { promisify } from "node:util";
import { errorCode, sha256 } from "./runtime.js";
import { LinkError } from "./types.js";

export const CHUNK_BYTES = 512 * 1024;
const MAX_DOWNLOAD = 256 * 1024 * 1024;
const MAX_PREVIEW = 256 * 1024;
const MAX_ENTRIES = 500;
const run = promisify(execFile);

export interface WorkspaceDownload { name: string; sizeBytes: number; stream: Readable; close(): Promise<void> }

export function isInside(root: string, target: string): boolean {
  const rel = relative(root, target);
  return rel !== ".." && !rel.startsWith(".." + sep) && !isAbsolute(rel);
}

export function normalizeRelativePath(value: unknown = ""): string {
  if (typeof value !== "string" || value.length > 4096 || /[\\\0:]/.test(value) ||
      value.startsWith("/") || value.split("/").includes("..")) {
    throw new LinkError("workspace_path_invalid", "Invalid relative workspace path");
  }
  return value.split("/").filter(part => part && part !== ".").join("/");
}

async function directory(workspace: string): Promise<string> {
  if (!isAbsolute(workspace)) throw new LinkError("thread_workspace_unavailable", "Conversation has no known workspace", 409);
  const root = await realpath(workspace).catch(() => "");
  if (!root || !(await stat(root)).isDirectory()) {
    throw new LinkError("thread_workspace_unavailable", "Conversation workspace is unavailable", 409);
  }
  return root;
}

async function contained(root: string, name: string): Promise<string> {
  const target = await realpath(resolve(root, name)).catch(() => {
    throw new LinkError("workspace_path_not_found", "Workspace path is unavailable", 404);
  });
  if (!isInside(root, target)) throw new LinkError("workspace_path_outside_root", "Path leaves the workspace", 403);
  return target;
}

async function openFile(root: string, name: string) {
  const target = await contained(root, name);
  const file = await open(target, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const info = await file.stat();
    const current = await realpath(target);
    const pathInfo = await lstat(current);
    if (!info.isFile() || !isInside(root, current) || info.dev !== pathInfo.dev || info.ino !== pathInfo.ino) {
      throw new LinkError("workspace_file_unavailable", "Workspace file changed or is unavailable", 409);
    }
    return { file, info };
  } catch (error) { await file.close(); throw error; }
}

function etag(info: Stats): string {
  return '"' + sha256([info.dev, info.ino, info.size, info.mtimeMs, info.ctimeMs].join(":")) + '"';
}

export class Workspace {
  constructor(readonly root: string, readonly threadId: string) {}
  async list(path?: string) {
    const relativePath = normalizeRelativePath(path);
    const root = await directory(this.root);
    const target = await contained(root, relativePath);
    const entries: { name: string; relativePath: string; kind: string; sizeBytes?: number }[] = [];
    let truncated = false;
    const listing = await opendir(target);
    for await (const entry of listing) {
      if (!entry.isFile() && !entry.isDirectory()) continue;
      if (entries.length === MAX_ENTRIES) { truncated = true; break; }
      const rel = [relativePath, entry.name].filter(Boolean).join("/");
      const info = entry.isFile() ? await lstat(join(target, entry.name)).catch(() => undefined) : undefined;
      entries.push({ name: entry.name, relativePath: rel, kind: entry.isDirectory() ? "directory" : "file", sizeBytes: info?.size });
    }
    entries.sort((a, b) => b.kind.localeCompare(a.kind) || a.name.localeCompare(b.name));
    return { schema: "opl_thread_workspace_listing.v1", threadId: this.threadId, relativePath, entries, truncated };
  }

  async preview(path: string) {
    const relativePath = normalizeRelativePath(path);
    const { file, info } = await openFile(await directory(this.root), relativePath);
    try {
      const buffer = Buffer.alloc(Math.min(info.size, MAX_PREVIEW));
      const { bytesRead } = await file.read(buffer, 0, buffer.length, 0);
      let text = "";
      let binary = buffer.subarray(0, bytesRead).includes(0);
      if (!binary) {
        try { text = new TextDecoder("utf-8", { fatal: true }).decode(buffer.subarray(0, bytesRead), { stream: info.size > bytesRead }); }
        catch { binary = true; }
      }
      return { schema: "opl_thread_workspace_file.v1", threadId: this.threadId, relativePath, sizeBytes: info.size,
        name: basename(relativePath), content: text, encoding: binary ? "binary" : "utf-8", binary, truncated: info.size > bytesRead };
    } finally { await file.close(); }
  }

  async readBytes(path: string, offset: number, length: number, ifMatch?: string) {
    if (!Number.isSafeInteger(offset) || offset < 0 || !Number.isSafeInteger(length) || length < 1 || length > CHUNK_BYTES) {
      throw new LinkError("invalid_link_download", "Invalid download range");
    }
    if (offset > 0 && !ifMatch) throw new LinkError("workspace_file_version_required", "Continue the download with its ETag", 412);
    const { file, info } = await openFile(await directory(this.root), normalizeRelativePath(path));
    try {
      if (info.size > MAX_DOWNLOAD) throw new LinkError("workspace_download_too_large", "File exceeds 256 MiB", 413);
      const tag = etag(info);
      if (ifMatch && ifMatch !== tag) throw new LinkError("workspace_file_changed", "File changed during download", 412);
      if (offset > info.size) throw new LinkError("invalid_link_download", "Range exceeds the file", 416);
      const bytes = Buffer.alloc(Math.min(length, info.size - offset));
      const { bytesRead } = await file.read(bytes, 0, bytes.length, offset);
      if (tag !== etag(await file.stat()) || bytesRead !== bytes.length) {
        throw new LinkError("workspace_file_changed", "File changed during download", 412);
      }
      return { data: bytes, etag: tag, offset, sizeBytes: info.size, eof: offset + bytesRead === info.size };
    } finally { await file.close(); }
  }

  async download(path: string): Promise<WorkspaceDownload> {
    const relativePath = normalizeRelativePath(path);
    const { file, info } = await openFile(await directory(this.root), relativePath);
    if (info.size > MAX_DOWNLOAD) {
      await file.close();
      throw new LinkError("workspace_download_too_large", "File exceeds 256 MiB", 413);
    }
    const stream = info.size ? file.createReadStream({ start: 0, end: info.size - 1 }) : Readable.from([]);
    return { name: basename(relativePath), sizeBytes: info.size, stream, close: () => file.close() };
  }

  async git() {
    const threadId = this.threadId;
    const root = await directory(this.root);
    const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !key.startsWith("GIT_")));
    const git = async (...args: string[]) => (await run("git", ["--no-pager", "-c", "core.fsmonitor=false",
      "-c", "core.hooksPath=" + (process.platform === "win32" ? "NUL" : "/dev/null"), ...args], {
      cwd: root, env: { ...env, GIT_OPTIONAL_LOCKS: "0", GIT_TERMINAL_PROMPT: "0" }, timeout: 5000, maxBuffer: 1024 * 1024
    })).stdout;
    try {
      const top = (await git("rev-parse", "--show-toplevel")).trim();
      if (await realpath(top) !== root) return { threadId, status: "unavailable", reason: "workspace_is_not_repository_root" };
      const diff = ["--no-ext-diff", "--no-textconv", "--no-color", "--no-renames", "--", "."];
      const [status, branch, stagedDiff, unstagedDiff] = await Promise.all([
        git("status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignore-submodules=all"),
        git("branch", "--show-current"), git("diff", "--cached", ...diff), git("diff", ...diff)
      ]);
      const records = status.split("\0");
      const files = [];
      for (let i = 0; i < records.length && files.length < MAX_ENTRIES; i++) {
        const row = records[i];
        if (!row) continue;
        files.push({ path: row.slice(3), index: row[0], workingTree: row[1],
          originalPath: /^[RC]/.test(row) ? records[++i] : undefined });
      }
      return { threadId, status: "available", branch: branch.trim() || "(detached HEAD)", files, stagedDiff, unstagedDiff };
    } catch (error) { return { threadId, status: "unavailable", reason: errorCode(error) === "ENOENT" ? "git_not_installed" : "git_read_failed_or_not_repository" }; }
  }
}

