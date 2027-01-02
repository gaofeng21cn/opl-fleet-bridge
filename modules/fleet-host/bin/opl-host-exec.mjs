#!/usr/bin/env node
/**
 * Universal zero-dependency File-Queue IPC CLI for OPL Fleet Host (`opl-agent-daemon`).
 * Designed to run inside sandboxed environments (such as Gemini `RequiresNetworkAccess: false`)
 * where outbound internet and `127.0.0.1` / Unix sockets are blocked, communicating strictly via
 * `/tmp/opl-gemini-companion/ipc/{req,res}` with automatic credential fallback from
 * `~/.local/state/opl-fleet/host`.
 */
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

export function unwrapUserHome(rawHome) {
  const trimmed = String(rawHome || '').trim();
  const match = /^(\/(?:Users|home)\/[^/]+)\/\.gemini(?:\/|$)/.exec(trimmed);
  return match ? match[1] : trimmed;
}

const STATE_ROOT = process.env.OPL_BRIDGE_STATE_DIR || '/tmp/opl-gemini-companion';
const REAL_HOME = unwrapUserHome(process.env.OPL_USER_HOME || process.env.HOME || os.homedir() || '');
const PERSISTENT_HOST_DIR =
  process.env.OPL_PERSISTENT_HOST_STATE_DIR && process.env.OPL_PERSISTENT_HOST_STATE_DIR !== 'off'
    ? process.env.OPL_PERSISTENT_HOST_STATE_DIR
    : REAL_HOME && !REAL_HOME.startsWith('/tmp') && !REAL_HOME.startsWith('/private/tmp')
      ? path.join(REAL_HOME, '.local', 'state', 'opl-fleet', 'host')
      : '';

const META_PATH = path.join(STATE_ROOT, 'daemon.json');
const TOKEN_PATH = path.join(STATE_ROOT, 'daemon.token');
const PERSISTENT_META_PATH = PERSISTENT_HOST_DIR ? path.join(PERSISTENT_HOST_DIR, 'daemon.json') : '';
const PERSISTENT_TOKEN_PATH = PERSISTENT_HOST_DIR ? path.join(PERSISTENT_HOST_DIR, 'daemon.token') : '';

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function readTokenFile(filePath) {
  if (!filePath || !fs.existsSync(filePath)) return null;
  try {
    const val = fs.readFileSync(filePath, 'utf8').trim();
    return val.length >= 32 ? val : null;
  } catch {
    return null;
  }
}

function resolveLiveToken(stateRoot = STATE_ROOT) {
  const hotTokenPath = path.join(stateRoot, 'daemon.token');
  const hotMetaPath = path.join(stateRoot, 'daemon.json');
  const usePersistent = path.resolve(stateRoot) === path.resolve('/tmp/opl-gemini-companion');
  const hotToken = readTokenFile(hotTokenPath);
  const persistentToken = usePersistent ? readTokenFile(PERSISTENT_TOKEN_PATH) : null;
  const token = hotToken || persistentToken;
  if (!token) return null;

  if (!hotToken && persistentToken) {
    try {
      fs.mkdirSync(stateRoot, { recursive: true, mode: 0o700 });
      fs.writeFileSync(hotTokenPath, `${token}\n`, { mode: 0o600 });
    } catch {
      // ignore
    }
  }
  const now = new Date();
  for (const p of [
    hotTokenPath,
    hotMetaPath,
    ...(usePersistent ? [PERSISTENT_TOKEN_PATH, PERSISTENT_META_PATH] : []),
  ]) {
    if (!p) continue;
    try {
      fs.utimesSync(p, now, now);
    } catch {
      // ignore
    }
  }
  return token;
}

export async function sendFileIpc(payload, { stateRoot = STATE_ROOT, timeoutMs = 120_000 } = {}) {
  const hotMeta = path.join(stateRoot, 'daemon.json');
  const usePersistent = path.resolve(stateRoot) === path.resolve('/tmp/opl-gemini-companion');
  const hasMeta =
    fs.existsSync(hotMeta) || (usePersistent && PERSISTENT_META_PATH && fs.existsSync(PERSISTENT_META_PATH));
  const token = resolveLiveToken(stateRoot);
  if (!hasMeta || !token) {
    throw new Error(
      `opl-agent-daemon state not found in ${stateRoot}${usePersistent && PERSISTENT_HOST_DIR ? ` or ${PERSISTENT_HOST_DIR}` : ''}. Ensure OPL Fleet Bridge is running.`,
    );
  }

  const reqDir = path.join(stateRoot, 'ipc', 'req');
  const resDir = path.join(stateRoot, 'ipc', 'res');
  fs.mkdirSync(reqDir, { recursive: true, mode: 0o700 });
  fs.mkdirSync(resDir, { recursive: true, mode: 0o700 });

  const reqId = `${Date.now().toString(36)}_${crypto.randomBytes(6).toString('hex')}`;
  const filename = `${reqId}.json`;
  const tmpPath = path.join(reqDir, `.${filename}.tmp`);
  const reqPath = path.join(reqDir, filename);
  const resPath = path.join(resDir, filename);

  fs.writeFileSync(tmpPath, JSON.stringify({ id: reqId, token, ...payload }), { mode: 0o600 });
  fs.renameSync(tmpPath, reqPath);

  const deadline = Date.now() + timeoutMs;
  try {
    while (Date.now() < deadline) {
      if (fs.existsSync(resPath)) {
        try {
          const parsed = JSON.parse(fs.readFileSync(resPath, 'utf8'));
          fs.rmSync(resPath, { force: true });
          return parsed;
        } catch {
          // wait one tick if atomic rename/write is settling
        }
      }
      await sleep(25);
    }
    throw new Error(`opl-agent-daemon file IPC timed out after ${timeoutMs}ms`);
  } finally {
    for (const p of [tmpPath, reqPath, resPath]) {
      try {
        fs.rmSync(p, { force: true });
      } catch {
        // ignore
      }
    }
  }
}

async function resolveLocalHostId(stateRoot) {
  const resp = await sendFileIpc(
    { action: 'remote_tool', name: 'list_remote_hosts', args: { probe: false } },
    { stateRoot, timeoutMs: 8000 },
  );
  if (!resp?.ok) {
    throw new Error(resp?.error || 'Failed to query Fleet hosts from opl-agent-daemon.');
  }
  const hosts = Array.isArray(resp.result?.hosts) ? resp.result.hosts : [];
  const local = hosts.find((h) => h && h.is_local === true);
  if (local?.host_id) return local.host_id;
  if (hosts[0]?.host_id) return hosts[0].host_id;
  throw new Error('No approved local host found in OPL Fleet registry.');
}

function printUsage() {
  process.stderr.write(
    [
      'Usage:',
      '  opl-host-exec [--cwd <dir>] [--host <local|auto|host_id>] [--timeout <sec>] [--json] -- <cmd> [args...]',
      '  opl-host-exec [--cwd <dir>] [--host <local|auto|host_id>] [--timeout <sec>] [--json] -c "<shell command>"',
      '  opl-host-exec --ping',
      '  opl-host-exec --rpc \'<daemon-rpc-json>\'',
      '  opl-host-exec --gemini-event <taskId> --kind <progress|question|completed|failed> [--turn <N>] [--message <text>] [--summary-file <path>] [--wait-reply] [--timeout <sec>]',
    ].join('\n') + '\n',
  );
}

async function main(argv) {
  let host = 'local';
  let cwd = process.cwd();
  let explicitCwd = false;
  let timeoutSec;
  let shellCommand;
  let rawRpc;
  let pingOnly = false;
  let jsonOutput = false;
  let geminiEventTaskId;
  let geminiEventKind;
  let geminiEventTurn;
  let geminiEventMessage;
  let geminiEventSummaryFile;
  let geminiEventWaitReply = false;
  let cmdArgv = [];

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--') {
      cmdArgv = argv.slice(i + 1);
      break;
    }
    if (arg === '--help' || arg === '-h') {
      printUsage();
      process.exit(0);
    }
    if (arg === '--ping') {
      pingOnly = true;
      continue;
    }
    if (arg === '--json') {
      jsonOutput = true;
      continue;
    }
    if (arg === '--host' && i + 1 < argv.length) {
      host = argv[++i];
      continue;
    }
    if (arg === '--cwd' && i + 1 < argv.length) {
      cwd = argv[++i];
      explicitCwd = true;
      continue;
    }
    if ((arg === '--timeout' || arg === '--timeout-sec') && i + 1 < argv.length) {
      timeoutSec = Number.parseInt(argv[++i], 10);
      continue;
    }
    if ((arg === '-c' || arg === '--command') && i + 1 < argv.length) {
      shellCommand = argv[++i];
      continue;
    }
    if (arg === '--rpc' && i + 1 < argv.length) {
      rawRpc = argv[++i];
      continue;
    }
    if (arg === '--gemini-event' && i + 1 < argv.length) {
      geminiEventTaskId = argv[++i];
      continue;
    }
    if (arg === '--kind' && i + 1 < argv.length) {
      geminiEventKind = argv[++i];
      continue;
    }
    if (arg === '--turn' && i + 1 < argv.length) {
      geminiEventTurn = Number.parseInt(argv[++i], 10);
      continue;
    }
    if (arg === '--message' && i + 1 < argv.length) {
      geminiEventMessage = argv[++i];
      continue;
    }
    if (arg === '--summary-file' && i + 1 < argv.length) {
      geminiEventSummaryFile = argv[++i];
      continue;
    }
    if (arg === '--wait-reply') {
      geminiEventWaitReply = true;
      continue;
    }
    // Convenience: treat first non-flag argument and everything after it as argv command
    if (!arg.startsWith('-')) {
      cmdArgv = argv.slice(i);
      break;
    }
    throw new Error(`Unknown option: ${arg}`);
  }

  const stateRoot = process.env.OPL_BRIDGE_STATE_DIR || STATE_ROOT;

  if (pingOnly) {
    const resp = await sendFileIpc({ action: 'ping' }, { stateRoot, timeoutMs: 5000 });
    process.stdout.write(`${JSON.stringify(resp, null, 2)}\n`);
    process.exit(resp?.ok ? 0 : 1);
  }

  if (rawRpc !== undefined) {
    const payload = rawRpc === '-' ? JSON.parse(fs.readFileSync(0, 'utf8')) : JSON.parse(rawRpc);
    const timeoutMs = Math.max(5000, (Number(timeoutSec) || 120) * 1000 + 15_000);
    const resp = await sendFileIpc(payload, { stateRoot, timeoutMs });
    process.stdout.write(`${JSON.stringify(resp, null, 2)}\n`);
    process.exit(resp?.ok ? 0 : 1);
  }

  if (geminiEventTaskId) {
    const kind = geminiEventKind || 'progress';
    const effectiveTimeoutSec = Number.isInteger(timeoutSec) && timeoutSec > 0
      ? timeoutSec
      : geminiEventWaitReply
        ? 3600
        : 60;
    const ipcTimeoutMs = Math.max(15_000, effectiveTimeoutSec * 1000 + 15_000);
    const resp = await sendFileIpc(
      {
        action: 'gemini_supervisor_callback',
        args: {
          task_id: geminiEventTaskId,
          ...(Number.isInteger(geminiEventTurn) && geminiEventTurn > 0 ? { turn_seq: geminiEventTurn } : {}),
          kind,
          ...(geminiEventMessage !== undefined ? { message: geminiEventMessage } : {}),
          ...(geminiEventSummaryFile ? { summary_file: geminiEventSummaryFile } : {}),
          wait_reply: geminiEventWaitReply,
          timeout_sec: effectiveTimeoutSec,
        },
      },
      { stateRoot, timeoutMs: ipcTimeoutMs },
    );
    if (!resp?.ok) {
      if (jsonOutput) {
        process.stdout.write(`${JSON.stringify(resp, null, 2)}\n`);
      } else {
        process.stderr.write(`[opl-host-exec] ${resp?.error || 'Gemini supervisor callback failed.'}\n`);
      }
      process.exit(1);
    }
    if (jsonOutput) {
      process.stdout.write(`${JSON.stringify(resp.result || {}, null, 2)}\n`);
    } else if (geminiEventWaitReply && typeof resp.result?.answer === 'string') {
      process.stdout.write(`${resp.result.answer}\n`);
    } else {
      process.stdout.write(`${JSON.stringify(resp.result || { ok: true })}\n`);
    }
    process.exit(0);
  }

  if (shellCommand === undefined && cmdArgv.length === 0) {
    printUsage();
    process.exit(2);
  }

  const resolvedHost = !host || host === 'local' ? await resolveLocalHostId(stateRoot) : host;
  // Default cwd on local host if current directory is outside sandbox home
  const effectiveCwd = explicitCwd
    ? cwd
    : resolvedHost !== 'auto' && cwd && !cwd.includes('/.gemini/users/')
      ? cwd
      : REAL_HOME || undefined;

  const execArgs = {
    host: resolvedHost,
    ...(effectiveCwd ? { cwd: effectiveCwd } : {}),
    ...(Number.isInteger(timeoutSec) && timeoutSec > 0 ? { timeout_sec: timeoutSec } : {}),
    ...(shellCommand !== undefined ? { command: shellCommand } : { argv: cmdArgv }),
  };

  const ipcTimeoutMs = Math.max(30_000, ((Number.isInteger(timeoutSec) && timeoutSec > 0 ? timeoutSec : 180) + 25) * 1000);
  const resp = await sendFileIpc(
    {
      action: 'remote_tool',
      name: 'remote_exec',
      args: execArgs,
    },
    { stateRoot, timeoutMs: ipcTimeoutMs },
  );

  if (!resp?.ok) {
    if (jsonOutput) {
      process.stdout.write(`${JSON.stringify(resp, null, 2)}\n`);
    } else {
      process.stderr.write(`[opl-host-exec] ${resp?.error || 'Execution failed.'}\n`);
    }
    process.exit(1);
  }

  const res = resp.result || {};
  if (jsonOutput) {
    process.stdout.write(`${JSON.stringify(res, null, 2)}\n`);
  } else {
    if (typeof res.stdout === 'string' && res.stdout.length > 0) {
      process.stdout.write(res.stdout);
      if (!res.stdout.endsWith('\n')) process.stdout.write('\n');
    }
    if (typeof res.stderr === 'string' && res.stderr.length > 0) {
      process.stderr.write(res.stderr);
      if (!res.stderr.endsWith('\n')) process.stderr.write('\n');
    }
  }
  const code = typeof res.exit_code === 'number' ? res.exit_code : res.timed_out ? 124 : 0;
  process.exit(code);
}

if (import.meta.url === `file://${process.argv[1]}` || (process.argv[1] && fs.realpathSync(process.argv[1]) === fs.realpathSync(new URL(import.meta.url)))) {
  main(process.argv.slice(2)).catch((err) => {
    process.stderr.write(`[opl-host-exec] ${err instanceof Error ? err.message : String(err)}\n`);
    process.exit(1);
  });
}
