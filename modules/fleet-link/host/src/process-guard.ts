/**
 * Process-level safety guards for long-running `opl-link-host` daemons.
 *
 * Node 26's bundled `undici` HTTP/2 pool can emit an asynchronous
 * `InformationalError` (`code: "UND_ERR_INFO"`, `"socket idle timeout"`) on
 * `ClientHttp2Stream` shortly after short-lived HTTP/2 requests settle. Keeping
 * that benign stream-level info event from tearing down the entire host daemon
 * prevents avoidable relay disconnects, while genuine fatal exceptions still exit
 * promptly so external supervisors can restart cleanly.
 */

export interface ProcessGuardOptions {
  log?: (message: string) => void;
  onFatal?: (error: unknown) => void;
  throttleMs?: number;
  target?: Pick<NodeJS.Process, "on" | "off">;
}

function errorFields(error: unknown): {
  code?: unknown;
  name?: unknown;
  message?: unknown;
  stack?: unknown;
  cause?: unknown;
} | null {
  if (typeof error !== "object" || error === null) return null;
  return error as {
    code?: unknown;
    name?: unknown;
    message?: unknown;
    stack?: unknown;
    cause?: unknown;
  };
}

export function isBenignUndiciIdleError(error: unknown, depth = 0): boolean {
  if (depth > 4) return false;
  const record = errorFields(error);
  if (!record) return false;

  const code = typeof record.code === "string" ? record.code : "";
  const name = typeof record.name === "string" ? record.name : "";
  const message = typeof record.message === "string" ? record.message : "";
  const stack = typeof record.stack === "string" ? record.stack : "";

  if (
    code === "UND_ERR_INFO" &&
    (name === "InformationalError" ||
      /socket idle timeout|idle timeout/i.test(message) ||
      /onHttp2SessionIdleTimeout|ClientHttp2Stream|undici/i.test(stack))
  ) {
    return true;
  }

  return record.cause !== undefined ? isBenignUndiciIdleError(record.cause, depth + 1) : false;
}

export function installHostProcessGuards(options: ProcessGuardOptions = {}): () => void {
  const target = options.target ?? process;
  const log = options.log ?? ((message: string) => console.error(message));
  const throttleMs = options.throttleMs ?? 5_000;
  let lastBenignLogAt = -Infinity;
  let disposed = false;

  const fatalFallback = (error: unknown) => {
    log(error instanceof Error ? error.stack || error.message : String(error));
    process.exitCode = 1;
    process.exit(1);
  };

  const logBenign = (error: unknown) => {
    const now = Date.now();
    if (now - lastBenignLogAt < throttleMs) return;
    lastBenignLogAt = now;
    const message = error instanceof Error ? error.message : String(errorFields(error)?.message ?? error);
    log(`[opl-link-host] Ignored transient undici HTTP/2 idle stream error (UND_ERR_INFO): ${message}`);
  };

  const onUncaughtException = (error: unknown) => {
    if (isBenignUndiciIdleError(error)) {
      logBenign(error);
      return;
    }
    dispose();
    if (options.onFatal) {
      log(error instanceof Error ? error.stack || error.message : String(error));
      options.onFatal(error);
      return;
    }
    fatalFallback(error);
  };

  const onUnhandledRejection = (reason: unknown) => {
    if (isBenignUndiciIdleError(reason)) {
      logBenign(reason);
      return;
    }
    dispose();
    if (options.onFatal) {
      log(reason instanceof Error ? reason.stack || reason.message : String(reason));
      options.onFatal(reason);
      return;
    }
    fatalFallback(reason);
  };

  const dispose = () => {
    if (disposed) return;
    disposed = true;
    target.off("uncaughtException", onUncaughtException);
    target.off("unhandledRejection", onUnhandledRejection);
  };

  target.on("uncaughtException", onUncaughtException);
  target.on("unhandledRejection", onUnhandledRejection);
  return dispose;
}
