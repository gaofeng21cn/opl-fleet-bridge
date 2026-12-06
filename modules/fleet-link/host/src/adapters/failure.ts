import { fields, string, type Fields } from "../types.js";

export type FailureKind =
  | "AUTH"
  | "QUOTA"
  | "RATE_LIMIT"
  | "PROVIDER_ERROR"
  | "NETWORK"
  | "CONTEXT_OVERFLOW"
  | "RESUME_REJECTED"
  | "THREAD_LOCKED"
  | "MODEL_UNAVAILABLE"
  | "STALLED"
  | "TIMEOUT"
  | "AGENT_CRASHED"
  | "START_FAILED"
  | "UNKNOWN";

export interface StructuredFailure {
  kind: FailureKind;
  message: string;
  retryable: boolean;
  retryAfterSeconds?: number;
  hint: string;
  httpStatus?: number;
}

const retryable = new Set<FailureKind>([
  "QUOTA", "RATE_LIMIT", "PROVIDER_ERROR", "NETWORK", "THREAD_LOCKED", "MODEL_UNAVAILABLE", "STALLED", "TIMEOUT", "AGENT_CRASHED",
]);

export function isWriterLockConflict(text: string): boolean {
  return /(?:already has an active writer|thread-store conflict|this conversation is open in another|this is open in another app)/i.test(text);
}

function result(kind: FailureKind, message: string, options: Partial<Pick<StructuredFailure, "retryAfterSeconds" | "httpStatus">> = {}): StructuredFailure {
  const hints: Record<FailureKind, string> = {
    AUTH: "Check the Harness account or API credentials, then authenticate again. / 检查账号或 API 凭据后重新认证。",
    QUOTA: "Check the provider quota or billing status. / 检查服务商配额或计费状态。",
    RATE_LIMIT: "Wait for the provider retry window and try again. / 等待限流窗口结束后重试。",
    PROVIDER_ERROR: "Retry after checking the provider status. / 检查服务商状态后重试。",
    NETWORK: "Check network connectivity, proxy settings, and the provider endpoint. / 检查网络、代理和服务端点。",
    CONTEXT_OVERFLOW: "Shorten the prompt or start a fresh conversation. / 缩短提示词或新建会话。",
    RESUME_REJECTED: "The saved conversation cannot be resumed. Start a new conversation. / 保存的会话无法恢复，请新建会话。",
    THREAD_LOCKED: "This conversation is open in another Codex client on the computer. Close it there to retry, or branch into a new conversation. / 该对话正在电脑端其他 Codex 客户端中打开，请关闭电脑端对应窗口后重试，或分叉新分支继续。",
    MODEL_UNAVAILABLE: "Choose an available model or wait for the model to return. / 选择可用模型或等待模型恢复。",
    STALLED: "The Harness stopped making progress. Inspect its log and retry. / Harness 已停止进展，请检查日志后重试。",
    TIMEOUT: "The Harness exceeded its time limit. Retry or reduce the request. / Harness 超时，请重试或缩小请求。",
    AGENT_CRASHED: "The Harness process exited unexpectedly. Restart it and retry. / Harness 进程异常退出，请重启后重试。",
    START_FAILED: "The Harness could not start. Check installation and executable permissions. / Harness 无法启动，请检查安装和执行权限。",
    UNKNOWN: "Inspect the Harness diagnostics before retrying. / 请先检查 Harness 诊断信息。",
  };
  return { kind, message: redactSecrets(message || kind), retryable: retryable.has(kind), hint: hints[kind], ...options };
}

/** Redact common credential forms while preserving ordinary prose such as "basic authentication". */
export function redactSecrets(text: string): string {
  let value = text;
  value = value.replace(/\bsk-[A-Za-z0-9_-]+\b/g, "[REDACTED]");
  value = value.replace(/\bBearer\s+[A-Za-z0-9._~+/=-]+/gi, "Bearer [REDACTED]");
  value = value.replace(/\bapi[_-]?key\s*[=:]\s*["']?[^\s&,"']+/gi, match => match.replace(/([=:]\s*["']?)([^\s&,"']+)$/i, "$1[REDACTED]"));
  value = value.replace(/\btoken\s*[=:]\s*["']?[^\s&,"']+/gi, match => match.replace(/([=:]\s*["']?)([^\s&,"']+)$/i, "$1[REDACTED]"));
  value = value.replace(/(https?:\/\/)[^\s/@:]+:[^\s/@]+@/gi, "$1[REDACTED]@");
  value = value.replace(/\b[A-Fa-f0-9]{40,}\b/g, "[REDACTED]");
  value = value.replace(/\b[A-Za-z0-9+/_=-]{40,}\b/g, "[REDACTED]");
  return value;
}

export function tailBytes(text: string, maxBytes = 2048): string {
  if (maxBytes <= 0) return "";
  const bytes = Buffer.from(text, "utf8");
  if (bytes.byteLength <= maxBytes) return text;
  let start = bytes.byteLength - maxBytes;
  while (start < bytes.byteLength && (bytes[start]! & 0xc0) === 0x80) start++;
  return bytes.subarray(start).toString("utf8");
}

function describe(value: unknown): string {
  if (typeof value === "string") return value;
  try { return JSON.stringify(value) ?? ""; } catch { return ""; }
}

function statusOf(info: Fields): number | undefined {
  for (const value of [info.httpStatus, info.status, info.statusCode, fields(info.error).status, fields(info.error).statusCode]) {
    if (typeof value === "number" && Number.isInteger(value) && value >= 100 && value <= 599) return value;
    if (typeof value === "string" && /^\d{3}$/.test(value)) return Number(value);
  }
  return undefined;
}

function retryAfter(info: Fields): number | undefined {
  for (const value of [info.retryAfterSeconds, info.retry_after_seconds, fields(info.error).retryAfterSeconds]) {
    if (typeof value === "number" && Number.isFinite(value) && value >= 0) return value;
  }
  return undefined;
}

function has(value: string, pattern: RegExp): boolean { return pattern.test(value); }

export function classifyTextFailure(text: string): StructuredFailure {
  const message = redactSecrets(text).trim() || "Harness request failed";
  const status = /(?:^|[^0-9])([45][0-9]{2})(?:[^0-9]|$)/.exec(text)?.[1];
  const numericStatus = status ? Number(status) : undefined;

  if (isWriterLockConflict(text)) {
    return result("THREAD_LOCKED", message, { httpStatus: 409 });
  }
  // Keep context before quota because providers often describe context as a token limit.
  if (has(text, /context(?:\s+window)?\s+(?:exceed|limit|length|too\s+long)|prompt\s+too\s+long|maximum\s+context|(?:maximum|max)\s+tokens?|token\s+(?:limit|budget)|too\s+many\s+tokens|context_window_exceeded/i)) {
    return result("CONTEXT_OVERFLOW", message, numericStatus ? { httpStatus: numericStatus } : {});
  }
  if (has(text, /no conversation found|thread(?:_|\s)?(?:not[_ ]found|does not exist)|(?:resume|load)(?:_|\s)?(?:not[_ ]found|rejected|unavailable)|no rollout/i)) {
    return result("RESUME_REJECTED", message, numericStatus ? { httpStatus: numericStatus } : {});
  }
  if (numericStatus === 401 || numericStatus === 403 || has(text, /unauthori[sz]ed|invalid\s+(?:api|access)\s*key|authentication\s+failed|login\s+required/i)) {
    return result("AUTH", message, numericStatus ? { httpStatus: numericStatus } : {});
  }
  if (numericStatus === 429 || has(text, /(?:rate|request)\s*limit(?:ed)?|too\s+many\s+requests|slow\s+down/i)) {
    const seconds = /retry[- ]after[^0-9]*(\d+)/i.exec(text)?.[1];
    return result("RATE_LIMIT", message, { ...(numericStatus ? { httpStatus: numericStatus } : {}), ...(seconds ? { retryAfterSeconds: Number(seconds) } : {}) });
  }
  if (numericStatus === 402 || has(text, /usage\s+limit|quota|credit(?:s)?\s+exhaust|billing\s+(?:limit|issue)|insufficient\s+balance/i)) {
    return result("QUOTA", message, numericStatus ? { httpStatus: numericStatus } : {});
  }
  if (has(text, /model[^\n]*(?:unavailable|not found|does not exist|unsupported)|unknown\s+model|model_not_found/i)) return result("MODEL_UNAVAILABLE", message);
  if (numericStatus !== undefined && numericStatus >= 500 || has(text, /server\s+(?:error|overloaded)|internal\s+server|bad\s+gateway|provider\s+error/i)) {
    return result("PROVIDER_ERROR", message, numericStatus ? { httpStatus: numericStatus } : {});
  }
  if (has(text, /timed?\s*out|timeout|deadline exceeded/i)) return result("TIMEOUT", message);
  if (has(text, /stalled|no progress|watchdog/i)) return result("STALLED", message);
  if (has(text, /connection|network|socket|dns|econn|fetch failed|stream disconnected|broken pipe/i)) return result("NETWORK", message);
  if (has(text, /crash(?:ed)?|segmentation fault|signal\s+(?:sig)?(?:term|kill|abrt)|output overflow|process exited/i)) return result("AGENT_CRASHED", message);
  if (has(text, /spawn|executable|enoent|could not start|failed to start/i)) return result("START_FAILED", message);
  return result("UNKNOWN", message, numericStatus ? { httpStatus: numericStatus } : {});
}

export function classifyCodexError(errorInfo: unknown, message: string): StructuredFailure {
  const info = fields(errorInfo);
  const combined = `${describe(errorInfo)} ${message}`;
  const status = statusOf(info);
  const retry = retryAfter(info);
  if (isWriterLockConflict(combined)) return result("THREAD_LOCKED", message, { httpStatus: 409 });
  if (has(combined, /contextWindowExceeded|context_window_exceeded/i)) return result("CONTEXT_OVERFLOW", message, { ...(status ? { httpStatus: status } : {}) });
  if (has(combined, /usageLimitExceeded/i)) return result("QUOTA", message, { ...(status ? { httpStatus: status } : {}), ...(retry !== undefined ? { retryAfterSeconds: retry } : {}) });
  if (has(combined, /rateLimitExceeded/i)) return result("RATE_LIMIT", message, { ...(status ? { httpStatus: status } : {}), ...(retry !== undefined ? { retryAfterSeconds: retry } : {}) });
  if (has(combined, /serverOverloaded|internalServerError/i)) return result("PROVIDER_ERROR", message, { ...(status ? { httpStatus: status } : {}) });
  if (has(combined, /unauthorized/i)) return result("AUTH", message, { ...(status ? { httpStatus: status } : {}) });
  if (has(combined, /badRequest/i)) return classifyTextFailure(message);
  if (has(combined, /httpConnectionFailed|responseStreamDisconnected|responseTooManyFailedAttempts/i)) return result("NETWORK", message, { ...(status ? { httpStatus: status } : {}) });
  if (has(combined, /thread(?:_|\s)?(?:not[_ ]found|does not exist)|resume(?:_|\s)?(?:not[_ ]found|rejected)|no rollout/i)) return result("RESUME_REJECTED", message, { ...(status ? { httpStatus: status } : {}) });
  if (status === 401 || status === 403) return result("AUTH", message, { httpStatus: status });
  if (status === 429) return result("RATE_LIMIT", message, { httpStatus: status, ...(retry !== undefined ? { retryAfterSeconds: retry } : {}) });
  if (status === 402) return result("QUOTA", message, { httpStatus: status });
  if (status !== undefined && status >= 500) return result("PROVIDER_ERROR", message, { httpStatus: status });
  return classifyTextFailure(message || combined);
}

export function classifyClaudeResult(resultObj: unknown, stderrTail: string): StructuredFailure {
  const value = fields(resultObj);
  const message = string(value.message) || string(value.error) || stderrTail || "Claude execution failed";
  if (string(value.terminal_reason) === "prompt_too_long") return result("CONTEXT_OVERFLOW", message);
  const statusValue = value.api_error_status;
  const status = typeof statusValue === "number" ? statusValue : typeof statusValue === "string" && /^\d+$/.test(statusValue) ? Number(statusValue) : undefined;
  if (status !== undefined) return classifyTextFailure(`${message} HTTP ${status}`);
  if (string(value.subtype) === "error_during_execution") return classifyTextFailure(`${message} ${stderrTail}`);
  const errors = Array.isArray(value.errors) ? value.errors.map(describe).join(" ") : "";
  if (/no conversation found/i.test(errors)) return result("RESUME_REJECTED", errors || message);
  if (value.is_error === true) return classifyTextFailure(`${message} ${errors} ${stderrTail}`);
  return classifyTextFailure(stderrTail || message);
}

export function classifyAcpError(code: number | string | undefined, message: string, phase = ""): StructuredFailure {
  const numeric = typeof code === "string" ? Number(code) : code;
  if (numeric === -32000) return result("AUTH", message);
  if (numeric === -32002 && /load|resume|session/i.test(phase)) return result("RESUME_REJECTED", message);
  return classifyTextFailure(message);
}

export function failureFromError(error: unknown, fallback = "Harness request failed"): StructuredFailure {
  const value = fields(error);
  return classifyTextFailure(string(value.message) || fallback);
}
