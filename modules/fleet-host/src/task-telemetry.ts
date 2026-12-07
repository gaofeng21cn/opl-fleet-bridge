export const TASK_CATEGORIES = [
  'test',
  'build',
  'lint_typecheck',
  'git_sync',
  'docker_container',
  'gpu_ml',
  'media_render',
  'deploy_ops',
  'probe_diag',
  'general',
] as const;

export type TaskCategory = (typeof TASK_CATEGORIES)[number];

export type TimeoutReason = 'exec_timeout' | 'idle_timeout' | 'channel_timeout';

export interface ClassifyTaskOptions {
  argv?: string[];
  cwd?: string;
  prefer?: string[];
  requires?: string[];
  explicitCategory?: string;
}

export function classifyTaskCategory(
  commandSummary = '',
  opts: ClassifyTaskOptions = {},
): TaskCategory {
  if (opts.explicitCategory) {
    const norm = opts.explicitCategory.trim().toLowerCase().replaceAll('-', '_') as TaskCategory;
    if ((TASK_CATEGORIES as readonly string[]).includes(norm)) {
      return norm;
    }
  }

  const joinedArgv = Array.isArray(opts.argv) ? opts.argv.join(' ') : '';
  const text = `${commandSummary} ${joinedArgv}`.toLowerCase();
  const reqSet = new Set((opts.requires ?? []).map((x) => x.toLowerCase()));
  const prefSet = new Set((opts.prefer ?? []).map((x) => x.toLowerCase()));
  const cwdText = String(opts.cwd ?? '').toLowerCase();

  if (
    reqSet.has('cuda') ||
    reqSet.has('gpu') ||
    prefSet.has('gpu') ||
    /\b(nvidia-smi|nvcc|torchrun|pytorch|vllm|ollama|llama-cli|mlx_lm|comfyui|diffusers|train\.py)\b/.test(text)
  ) {
    return 'gpu_ml';
  }

  if (
    /\b(ffmpeg|ffprobe|blender|magick|imagemagick|remotion|yt-dlp|whisper|kokoro|tts)\b/.test(text) ||
    cwdText.includes('视频')
  ) {
    return 'media_render';
  }

  if (
    reqSet.has('docker') ||
    /\b(docker|podman|orbstack|kubectl|helm|nerdctl|docker-compose|buildx)\b/.test(text)
  ) {
    return 'docker_container';
  }

  if (
    /\b(pytest|unittest|vitest|jest|playwright|cypress|ctest|go\s+test|cargo\s+test|swift\s+test|flutter\s+test)\b|--test\b|\b(?:npm|pnpm|yarn)\s+(?:run\s+)?test\b/.test(
      text,
    )
  ) {
    return 'test';
  }

  if (
    /\b(tsc|typecheck|mypy|pyright|ruff|eslint|biome|flake8|clippy|golangci-lint|shellcheck|swiftlint)\b/.test(
      text,
    )
  ) {
    return 'lint_typecheck';
  }

  if (
    /\b(xcodebuild|swift\s+build|cargo\s+build|go\s+build|vite\s+build|next\s+build|webpack|esbuild|tsup|gradle|gradlew|mvn|cmake|ninja|make|build-app\.sh|build-dmg\.sh|build-macos-app\.sh)\b|\b(?:npm|pnpm|yarn)\s+run\s+build\b/.test(
      text,
    )
  ) {
    return 'build';
  }

  if (
    /\b(deploy|systemctl|launchctl|ansible|terraform|pulumi|gcloud|aws\s+|rsync\s+|scp\s+|opl-fleet-cockpit-deploy|gh\s+release)\b/.test(
      text,
    )
  ) {
    return 'deploy_ops';
  }

  if (
    /^\s*(?:[a-z0-9._/-]+:\s*)?git\s+(?:status|fetch|pull|push|worktree|rev-parse|diff|log|clone|checkout)\b/.test(
      text,
    )
  ) {
    return 'git_sync';
  }

  if (
    /^\s*(?:[a-z0-9._/-]+:\s*)?(?:true|uname|hostname|whoami|uptime|df|free|ps|ls|pwd|sw_vers|system_profiler|tailscale\s+status|opl-fleet\s+(?:status|doctor|inventory|nodes))\b/.test(
      text,
    )
  ) {
    return 'probe_diag';
  }

  return 'general';
}

export function resolveDefaultExecTimeoutSec(category: TaskCategory): number {
  switch (category) {
    case 'probe_diag':
    case 'git_sync':
      return 30;
    case 'general':
    case 'lint_typecheck':
      return 90;
    case 'test':
    case 'build':
    case 'docker_container':
    case 'deploy_ops':
      return 120;
    case 'gpu_ml':
    case 'media_render':
      return 180;
  }
}

export function inferAdvisoryPrefer(
  commandSummary = '',
  opts: { argv?: string[]; requires?: string[] } = {},
): string[] {
  const joinedArgv = Array.isArray(opts.argv) ? opts.argv.join(' ') : '';
  const text = `${commandSummary} ${joinedArgv}`.toLowerCase();
  const reqSet = new Set((opts.requires ?? []).map((x) => x.toLowerCase()));

  if (
    reqSet.has('cuda') ||
    reqSet.has('gpu') ||
    /\b(nvidia-smi|nvcc|torchrun|vllm|cuda|pytorch)\b/.test(text)
  ) {
    return ['gpu'];
  }
  if (
    reqSet.has('macos') ||
    reqSet.has('apple-silicon') ||
    reqSet.has('mac-gui') ||
    reqSet.has('mac-signing') ||
    reqSet.has('tart') ||
    /\b(xcodebuild|xcrun|codesign|notarytool|swift\s+build|swift\s+test|tart\s+)\b/.test(text)
  ) {
    return ['apple-gui'];
  }
  if (
    reqSet.has('wsl') ||
    reqSet.has('windows') ||
    reqSet.has('linux') ||
    /\b(apt-get|systemctl|wsl\.exe|powershell)\b/.test(text)
  ) {
    return ['linux'];
  }
  const cat = classifyTaskCategory(commandSummary, { argv: opts.argv, requires: opts.requires });
  if (cat === 'test' || cat === 'lint_typecheck' || cat === 'docker_container' || cat === 'build') {
    return ['general'];
  }
  return [];
}

export interface WorkerResourceMetrics {
  setup_ms?: number;
  exec_ms?: number;
  peak_rss_mb?: number;
  cpu_user_ms?: number;
  cpu_sys_ms?: number;
  load_1m?: number;
  worker_timed_out?: boolean;
  timeout_reason?: TimeoutReason;
}

export const WORKER_METRICS_TRAILER_PREFIX = '__OPL_METRICS__:';

const VALID_TIMEOUT_REASONS = new Set<TimeoutReason>([
  'exec_timeout',
  'idle_timeout',
  'channel_timeout',
]);

export function extractWorkerMetricsTrailer(stderrText: string): {
  cleanStderr: string;
  metrics: WorkerResourceMetrics;
  hasTrailer: boolean;
} {
  const idx = stderrText.lastIndexOf(WORKER_METRICS_TRAILER_PREFIX);
  if (idx === -1) {
    return { cleanStderr: stderrText, metrics: {}, hasTrailer: false };
  }
  const before = stderrText.slice(0, idx).replace(/\n+$/, '');
  const tail = stderrText.slice(idx + WORKER_METRICS_TRAILER_PREFIX.length);
  const newlineIdx = tail.indexOf('\n');
  const jsonSlice = (newlineIdx === -1 ? tail : tail.slice(0, newlineIdx)).trim();
  const restAfter = newlineIdx === -1 ? '' : tail.slice(newlineIdx + 1);
  try {
    const parsed = JSON.parse(jsonSlice) as Record<string, unknown>;
    const metrics: WorkerResourceMetrics = {};
    for (const intKey of ['setup_ms', 'exec_ms', 'cpu_user_ms', 'cpu_sys_ms'] as const) {
      const val = parsed[intKey];
      if (typeof val === 'number' && Number.isFinite(val) && val >= 0) {
        metrics[intKey] = Math.round(val);
      }
    }
    for (const floatKey of ['peak_rss_mb', 'load_1m'] as const) {
      const val = parsed[floatKey];
      if (typeof val === 'number' && Number.isFinite(val) && val >= 0) {
        metrics[floatKey] = Math.round(val * 100) / 100;
      }
    }
    if (typeof parsed.worker_timed_out === 'boolean') {
      metrics.worker_timed_out = parsed.worker_timed_out;
    }
    if (
      typeof parsed.timeout_reason === 'string' &&
      VALID_TIMEOUT_REASONS.has(parsed.timeout_reason as TimeoutReason)
    ) {
      metrics.timeout_reason = parsed.timeout_reason as TimeoutReason;
    }
    const combinedClean = restAfter ? (before ? `${before}\n${restAfter}` : restAfter) : before;
    return { cleanStderr: combinedClean, metrics, hasTrailer: true };
  } catch {
    return { cleanStderr: stderrText, metrics: {}, hasTrailer: false };
  }
}

export function redactStreamSecrets(raw: string, dynamicSecrets: string[] = []): string {
  if (!raw) return '';
  let out = raw;
  for (const secret of dynamicSecrets) {
    if (secret && secret.length >= 4) {
      out = out.replaceAll(secret, '[redacted]');
    }
  }
  return out
    .replace(
      /(\s(?:--token|--api-key|--apikey|--password|--pass|--secret|--auth|--bearer|-t|-p)\s+)(\S+)/gi,
      '$1***',
    )
    .replace(
      /(\b[A-Za-z0-9_.-]*(?:TOKEN|SECRET|PASSWORD|PASSWD|API_KEY|APIKEY|AUTH|BEARER)[A-Za-z0-9_.-]*=)(\S+)/gi,
      '$1***',
    )
    .replace(
      /\b(?:sk-[A-Za-z0-9_-]{8,}|gh[pousr]_[A-Za-z0-9]{12,}|github_pat_[A-Za-z0-9_]{12,}|AKIA[0-9A-Z]{16})\b/g,
      '***',
    )
    .replace(/\b(?:[a-f0-9]{2}[:-]){5}[a-f0-9]{2}\b/gi, '[redacted-mac]');
}

const GENERIC_TIMEOUT_BANNERS = new Set([
  '远端命令已超时。',
  '远端命令因长时间无输出已静默超时。',
]);

function extractStructuredJsonError(raw: string): string | null {
  const trimmed = raw.trim();
  if (!trimmed.startsWith('{') || !trimmed.endsWith('}') || trimmed.length > 32_768) {
    return null;
  }
  try {
    const parsed = JSON.parse(trimmed) as unknown;
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      return null;
    }
    const obj = parsed as Record<string, unknown>;
    if (typeof obj.error === 'string' && obj.error.trim()) {
      return obj.error.trim();
    }
    if (obj.error && typeof obj.error === 'object' && !Array.isArray(obj.error)) {
      const nestedMsg = (obj.error as Record<string, unknown>).message;
      if (typeof nestedMsg === 'string' && nestedMsg.trim()) {
        return nestedMsg.trim();
      }
    }
    if (obj.ok === false && typeof obj.message === 'string' && obj.message.trim()) {
      return obj.message.trim();
    }
    return null;
  } catch {
    return null;
  }
}

export function extractFailureExcerpt(
  stderrText: string,
  stdoutText = '',
  dynamicSecrets: string[] = [],
): string | null {
  const stripAnsiAndFilter = (raw: string): string[] => {
    if (!raw) return [];
    const noAnsi = raw
      .replace(/\x1b\[[0-9;?]*[ -/]*[@-~]/g, '')
      .replace(/\x1b\][^\x07]*(?:\x07|\x1b\\)/g, '')
      .replace(/\r\n/g, '\n')
      .replace(/\r/g, '\n');
    return redactStreamSecrets(noAnsi, dynamicSecrets)
      .split('\n')
      .map((line) => line.trim())
      .filter(
        (line) =>
          line.length > 0 &&
          !line.startsWith(WORKER_METRICS_TRAILER_PREFIX) &&
          !line.startsWith('__OPL_LIVE__:'),
      );
  };

  const structuredError =
    extractStructuredJsonError(stderrText) ?? extractStructuredJsonError(stdoutText);
  if (structuredError) {
    const structuredLines = stripAnsiAndFilter(structuredError).slice(-3);
    if (structuredLines.length > 0) {
      const joined = structuredLines.join('\n').trim();
      if (joined) {
        return joined.length > 240 ? `${joined.slice(0, 239)}…` : joined;
      }
    }
  }

  const errLinesAll = stripAnsiAndFilter(stderrText);
  const errSpecific = errLinesAll.filter((line) => !GENERIC_TIMEOUT_BANNERS.has(line));
  const chosenLines =
    errSpecific.length > 0
      ? errSpecific.slice(-3)
      : (() => {
          const outLines = stripAnsiAndFilter(stdoutText);
          if (outLines.length > 0) return outLines.slice(-2);
          return errLinesAll.slice(-2);
        })();

  if (chosenLines.length === 0) return null;
  const joined = chosenLines.join('\n').trim();
  if (!joined) return null;
  return joined.length > 240 ? `${joined.slice(0, 239)}…` : joined;
}
