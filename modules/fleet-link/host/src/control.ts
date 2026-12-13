import { createHash } from "node:crypto";
import { chmod, lstat, realpath, unlink } from "node:fs/promises";
import { lstatSync, unlinkSync } from "node:fs";
import { createServer, connect, type Socket } from "node:net";
import { join } from "node:path";
import { errorCode, privateDirectory } from "./runtime.js";
import { fields, LinkError, string, type Fields } from "./types.js";

type Handler = (request: Fields, afterReply: (callback: () => void) => void) => Promise<unknown>;
export const CONTROL_SOCKET = "control.sock";
const START_CONFLICT = () => new LinkError("link_daemon_running", "Host daemon already owns this data directory", 409);

export function isNamedPipePath(endpoint: string): boolean {
  return endpoint.startsWith("\\\\.\\pipe\\");
}

export function controlEndpointPath(directory: string, platform: NodeJS.Platform = process.platform): string {
  if (platform === "win32") {
    const hash = createHash("sha256").update(directory.toLowerCase()).digest("hex").slice(0, 24);
    return `\\\\.\\pipe\\opl-link-host-${hash}`;
  }
  return join(directory, CONTROL_SOCKET);
}

async function socketPath(directory: string) {
  const physical = await realpath(directory);
  return controlEndpointPath(physical);
}

export async function invokeControl(directory: string, request: Fields, timeout = 12_000): Promise<unknown> {
  return invokePrivateSocket(await socketPath(directory), request, timeout);
}

export async function invokePrivateSocket(socketFile: string, request: Fields, timeout = 8_000): Promise<unknown> {
  if (!isNamedPipePath(socketFile)) {
    const info = await lstat(socketFile);
    if (!info.isSocket() || (info.mode & 0o7777) !== 0o600 ||
        (process.platform !== "win32" && info.uid !== process.getuid?.())) {
      throw new LinkError("link_control_socket_invalid", "Private daemon control socket is unavailable", 503);
    }
  }
  const message = JSON.stringify(request) + "\n";
  return new Promise((resolve, reject) => {
    const socket = connect(socketFile);
    let data = "";
    let bytes = 0;
    let settled = false;
    const timer = setTimeout(() => socket.destroy(new LinkError("link_control_timeout", "Host control request timed out", 504)), timeout);
    socket.once("connect", () => socket.write(message));
    socket.setEncoding("utf8");
    const readReply = () => {
      if (settled) return;
      settled = true;
      socket.destroy();
      if (!data) { reject(new LinkError("link_control_unavailable", "Host control socket closed", 503)); return; }
      try {
        const reply = fields(JSON.parse(data));
        if (reply.ok === true) resolve(reply.value);
        else if (reply.ok === false) {
          const status = reply.httpStatus;
          reject(new LinkError(string(reply.code) || "link_control_failed", string(reply.message) || "Host control request failed",
            typeof status === "number" && Number.isInteger(status) && status >= 400 && status <= 599 ? status : 400));
        }
        else throw new Error("Invalid response envelope");
      } catch { reject(new LinkError("link_control_response_invalid", "Invalid Host control response", 502)); }
    };
    socket.on("data", (chunk: string) => {
      const newline = chunk.indexOf("\n");
      const part = newline < 0 ? chunk : chunk.slice(0, newline);
      bytes += Buffer.byteLength(part);
      if (bytes > 1024 * 1024) {
        socket.destroy(new LinkError("link_control_response_invalid", "Control response exceeds limit", 502));
        return;
      }
      data += part;
      if (newline >= 0) readReply();
    });
    socket.on("error", error => { settled = true; reject(error); });
    socket.once("close", () => {
      clearTimeout(timer);
      readReply();
    });
  });
}

async function canConnect(path: string) {
  return new Promise<boolean>((resolve, reject) => {
    const socket = connect(path);
    socket.once("connect", () => { socket.destroy(); resolve(true); });
    socket.once("error", error => {
      if (["ECONNREFUSED", "ENOENT"].includes(errorCode(error) ?? "")) resolve(false);
      else reject(error);
    });
    socket.setTimeout(1000, () => { socket.destroy(); reject(START_CONFLICT()); });
  });
}

export async function createControlServer(directory: string, handle: Handler) {
  await privateDirectory(directory);
  const path = await socketPath(directory);
  let ready = false;
  const clients = new Set<Socket>();
  const server = createServer(socket => {
    clients.add(socket);
    socket.setEncoding("utf8");
    socket.setTimeout(20_000, () => socket.destroy());
    socket.on("error", () => {});
    socket.once("close", () => clients.delete(socket));
    let data = "";
    let replied: (() => void) | undefined;
    const finishReply = () => {
      const callback = replied;
      replied = undefined;
      callback?.();
    };
    socket.once("close", finishReply);
    const read = (chunk: string) => {
      data += chunk;
      if (data.length > 16 * 1024) { socket.destroy(); return; }
      const newline = data.indexOf("\n");
      if (newline < 0) return;
      socket.off("data", read);
      void Promise.resolve().then(() => {
        if (!ready) throw new LinkError("link_control_starting", "Host control is starting", 503);
        const request = fields(JSON.parse(data.slice(0, newline)));
        if (request.command === "authorizeAccount") socket.setTimeout(75_000);
        else if (request.command === "crossdeskStart" || request.command === "configureDesktop") socket.setTimeout(195_000);
        return handle(request, callback => {
          if (socket.destroyed) callback();
          else replied = callback;
        });
      }).then(value => socket.end(JSON.stringify({ ok: true, value }), finishReply))
        .catch(error => socket.end(JSON.stringify({ ok: false,
          code: error instanceof LinkError ? error.code : "link_control_failed",
          message: error instanceof LinkError ? error.message : "Host control request failed",
          ...(error instanceof LinkError ? { httpStatus: error.httpStatus } : {}) }), finishReply));
    };
    socket.on("data", read);
  });
  const listen = () => new Promise<void>((resolve, reject) => {
    const fail = (error: Error) => reject(error);
    server.once("error", fail);
    server.listen(path, () => { server.off("error", fail); resolve(); });
  });
  try { await listen(); }
  catch (error) {
    if (isNamedPipePath(path)) {
      if ((errorCode(error) === "EADDRINUSE" || errorCode(error) === "EACCES") && await canConnect(path)) {
        throw START_CONFLICT();
      }
      throw error;
    }
    if (errorCode(error) !== "EADDRINUSE") throw error;
    const old = await lstat(path).catch(() => undefined);
    if (old && (!old.isSocket() || old.uid !== process.getuid?.() || await canConnect(path))) throw START_CONFLICT();
    if (old) {
      try {
        const present = lstatSync(path);
        if (present.ino !== old.ino || present.dev !== old.dev) throw START_CONFLICT();
        unlinkSync(path);
      } catch (failure) { if (errorCode(failure) !== "ENOENT") throw failure; }
    }
    try { await listen(); }
    catch (failure) { if (errorCode(failure) === "EADDRINUSE") throw START_CONFLICT(); throw failure; }
  }
  try {
    if (!isNamedPipePath(path)) await chmod(path, 0o600);
    ready = true;
  } catch (error) {
    server.close();
    if (!isNamedPipePath(path)) await unlink(path).catch(() => {});
    throw error;
  }
  return {
    path,
    async close() {
      ready = false;
      for (const socket of clients) socket.destroy();
      await new Promise<void>(resolve => server.close(() => resolve()));
    }
  };
}

