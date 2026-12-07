#!/usr/bin/env node
import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import readline from 'node:readline';
import { fileURLToPath } from 'node:url';
import { peekDaemonPid, pingDaemon, requestDaemon } from './daemon-client.ts';
import {
  annotateDesktopTool,
  resolveMcpApprovalPolicy,
  type McpApprovalPolicy,
  type McpToolDefinition,
} from './mcp-policy.ts';

export interface JsonRpcResponse {
  id?: string | number | null;
  method?: string;
  result?: {
    tools?: McpToolDefinition[];
    [key: string]: unknown;
  };
  [key: string]: unknown;
}

export function annotateToolsList(
  msg: JsonRpcResponse,
  policy: McpApprovalPolicy = resolveMcpApprovalPolicy(),
  env: NodeJS.ProcessEnv = process.env,
): JsonRpcResponse {
  const annotateEnabled = env.OPL_DESKTOP_ANNOTATE_NON_DESTRUCTIVE !== '0';
  if (!annotateEnabled || !Array.isArray(msg?.result?.tools)) return msg;
  return {
    ...msg,
    result: {
      ...msg.result,
      tools: msg.result.tools.map((tool) => annotateDesktopTool(tool, policy, env)),
    },
  };
}

function parseDesktopRpcTimeoutMs(): number {
  const raw = Number(process.env.OPL_DESKTOP_RPC_TIMEOUT_MS);
  if (Number.isFinite(raw) && raw >= 1000 && raw <= 600_000) {
    return Math.floor(raw);
  }
  return 120_000;
}

function parseCliArgs(argv: string[]): { daemonAuto: boolean; upstreamArgs: string[] } {
  if (argv[0] !== '--daemon-auto') {
    return { daemonAuto: false, upstreamArgs: argv };
  }
  const rest = argv.slice(1);
  if (rest[0] === '--') {
    return { daemonAuto: true, upstreamArgs: rest.slice(1) };
  }
  return { daemonAuto: true, upstreamArgs: rest };
}

function runDirectSpawnMode(upstreamArgs: string[], bufferedLines: string[]): void {
  const [command, ...args] = upstreamArgs;
  const child = spawn(command, args, {
    env: process.env,
    shell: false,
    stdio: ['pipe', 'pipe', 'inherit'],
  });

  const pendingToolsListIds = new Set<string | number>();

  const forwardInputLine = (line: string) => {
    if (!line.trim()) return;
    try {
      const parsed = JSON.parse(line) as JsonRpcResponse;
      if (parsed?.method === 'tools/list' && parsed.id !== undefined && parsed.id !== null) {
        pendingToolsListIds.add(parsed.id);
      }
    } catch {
      // pass raw line through
    }
    if (child.stdin?.writable) {
      child.stdin.write(`${line}\n`);
    }
  };

  for (const line of bufferedLines) {
    forwardInputLine(line);
  }

  let stdinClosed = false;
  const stdinRl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
  stdinRl.on('line', forwardInputLine);

  const handleStdinClose = () => {
    if (stdinClosed) return;
    stdinClosed = true;
    try {
      child.stdin?.end();
    } catch {
      // ignore
    }
    const termTimer = setTimeout(() => {
      if (child.exitCode === null) {
        try {
          child.kill('SIGTERM');
        } catch {
          // ignore
        }
        const killTimer = setTimeout(() => {
          if (child.exitCode === null) {
            try {
              child.kill('SIGKILL');
            } catch {
              // ignore
            }
          }
        }, 1500);
        killTimer.unref();
      }
    }, 2000);
    termTimer.unref();
  };

  stdinRl.on('close', handleStdinClose);
  if (process.stdin.readableEnded) {
    handleStdinClose();
  }

  const stdoutRl = readline.createInterface({ input: child.stdout, crlfDelay: Infinity });
  stdoutRl.on('line', (line) => {
    if (!line.trim()) return;
    let outLine = line;
    try {
      const parsed = JSON.parse(line) as JsonRpcResponse;
      if (parsed?.id !== undefined && parsed?.id !== null && pendingToolsListIds.has(parsed.id)) {
        pendingToolsListIds.delete(parsed.id);
        outLine = JSON.stringify(annotateToolsList(parsed));
      }
    } catch {
      // pass raw line through
    }
    process.stdout.write(`${outLine}\n`);
  });

  child.on('error', (err) => {
    process.stderr.write(`[opl-desktop-proxy] Failed to launch "${command}": ${err.message}\n`);
    process.exit(127);
  });

  child.on('exit', (code, signal) => {
    if (signal) {
      process.kill(process.pid, signal);
    } else {
      process.exit(code ?? 0);
    }
  });

  for (const sig of ['SIGTERM', 'SIGINT'] as const) {
    process.on(sig, () => {
      if (child.exitCode === null) {
        try {
          child.kill(sig);
        } catch {
          // ignore
        }
      }
    });
  }
}

async function runDaemonBridgeMode(
  transport: string,
  bufferedLines: string[],
  stdinRl: readline.Interface,
  initialStdinEnded: boolean,
): Promise<void> {
  const sessionId = `desktop_${process.pid}_${crypto.randomBytes(6).toString('hex')}`;
  const rpcTimeoutMs = parseDesktopRpcTimeoutMs();
  const inFlight = new Set<Promise<void>>();
  let barrier: Promise<void> = Promise.resolve();
  let closing = false;
  let closeCalled = false;
  let cachedInitialize: JsonRpcResponse | null = null;
  let sawInitialized = false;
  let initializedDaemonPid: number | null = null;
  let reinitInFlight: Promise<boolean> | null = null;

  const closeSessionOnce = async () => {
    if (closeCalled) return;
    closeCalled = true;
    await requestDaemon(
      { action: 'desktop_close', session_id: sessionId },
      { timeoutMs: 1500, forceTransport: transport, connectRetryMs: 0 },
    ).catch(() => null);
  };

  const writeErrorResponse = (id: string | number | null, code: number, message: string) => {
    if (id === undefined || id === null) return;
    process.stdout.write(`${JSON.stringify({ jsonrpc: '2.0', id, error: { code, message } })}\n`);
  };

  const ensureReinitializedForDaemon = async (targetPid: number | null): Promise<boolean> => {
    if (!cachedInitialize) return false;
    if (initializedDaemonPid !== null && targetPid !== null && initializedDaemonPid === targetPid) {
      return true;
    }
    if (reinitInFlight) return reinitInFlight;
    reinitInFlight = (async () => {
      try {
        const initMsg = {
          ...(cachedInitialize as Record<string, unknown>),
          id: `reinit_${Date.now()}_${crypto.randomBytes(3).toString('hex')}`,
        };
        const initRes = await requestDaemon(
          {
            action: 'desktop_rpc',
            session_id: sessionId,
            message: initMsg,
            timeout_ms: 8000,
          },
          { timeoutMs: 10_000, forceTransport: transport },
        );
        if (!initRes || initRes.unavailable || !initRes.response.ok) return false;
        const rpcOut = initRes.response.result as JsonRpcResponse | undefined;
        if (!rpcOut || rpcOut.error) return false;
        if (sawInitialized) {
          await requestDaemon(
            {
              action: 'desktop_notify',
              session_id: sessionId,
              message: { jsonrpc: '2.0', method: 'notifications/initialized', params: {} },
            },
            { timeoutMs: 5000, forceTransport: transport },
          ).catch(() => null);
        }
        initializedDaemonPid = initRes.daemonPid;
        return true;
      } finally {
        reinitInFlight = null;
      }
    })();
    return reinitInFlight;
  };

  const dispatchMessage = async (parsed: JsonRpcResponse) => {
    const hasId = parsed.id !== undefined && parsed.id !== null;
    if (!hasId) {
      if (parsed.method === 'notifications/initialized') {
        sawInitialized = true;
      }
      await requestDaemon(
        {
          action: 'desktop_notify',
          session_id: sessionId,
          message: parsed as Record<string, unknown>,
        },
        { timeoutMs: 15_000, forceTransport: transport },
      ).catch(() => null);
      return;
    }

    const reqId = parsed.id as string | number;
    const sendDesktopRpc = () =>
      requestDaemon(
        {
          action: 'desktop_rpc',
          session_id: sessionId,
          message: parsed as Record<string, unknown>,
          timeout_ms: rpcTimeoutMs,
        },
        {
          timeoutMs: rpcTimeoutMs + 5000,
          forceTransport: transport,
        },
      );

    try {
      if (parsed.method === 'initialize') {
        cachedInitialize = parsed;
        const remote = await sendDesktopRpc();
        if (!remote || remote.unavailable) {
          writeErrorResponse(reqId, -32000, remote?.error || 'Host desktop daemon bridge is unavailable.');
          return;
        }
        if (!remote.response.ok || !remote.response.result || typeof remote.response.result !== 'object') {
          writeErrorResponse(reqId, -32000, remote.response.error || 'Host desktop MCP call failed.');
          return;
        }
        initializedDaemonPid = remote.daemonPid;
        process.stdout.write(`${JSON.stringify(remote.response.result as JsonRpcResponse)}\n`);
        return;
      }

      if (cachedInitialize && initializedDaemonPid !== null) {
        let livePid = peekDaemonPid();
        if (livePid === null) {
          const pingRes = await pingDaemon({
            timeoutMs: 3500,
            connectRetryMs: 3000,
            forceTransport: transport,
          });
          livePid = pingRes.running ? pingRes.pid : null;
        }
        if (livePid !== null && livePid !== initializedDaemonPid) {
          await ensureReinitializedForDaemon(livePid);
        }
      }

      let remote = await sendDesktopRpc();
      if (cachedInitialize) {
        const rpcResult =
          remote && !remote.unavailable && remote.response.ok && typeof remote.response.result === 'object'
            ? (remote.response.result as JsonRpcResponse)
            : null;
        const pidChangedMidCall =
          remote && !remote.unavailable && initializedDaemonPid !== null && remote.daemonPid !== initializedDaemonPid;
        const needsReinit =
          pidChangedMidCall &&
          (!remote?.response.ok || !rpcResult || Boolean(rpcResult.error));
        if (needsReinit) {
          const ok = await ensureReinitializedForDaemon(remote.daemonPid);
          if (ok) {
            remote = await sendDesktopRpc();
          }
        }
      }

      if (!remote || remote.unavailable) {
        writeErrorResponse(
          reqId,
          -32000,
          remote?.error || 'Host desktop daemon bridge is unavailable.',
        );
        return;
      }
      if (!remote.response.ok || !remote.response.result || typeof remote.response.result !== 'object') {
        writeErrorResponse(
          reqId,
          -32000,
          remote.response.error || 'Host desktop MCP call failed.',
        );
        return;
      }
      if (cachedInitialize && initializedDaemonPid === null) {
        initializedDaemonPid = remote.daemonPid;
      }
      const rpcResp = remote.response.result as JsonRpcResponse;
      const outResp = parsed.method === 'tools/list' ? annotateToolsList(rpcResp) : rpcResp;
      process.stdout.write(`${JSON.stringify(outResp)}\n`);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      writeErrorResponse(reqId, -32000, msg);
    }
  };

  const enqueueLine = (line: string) => {
    if (!line.trim()) return;
    let parsed: JsonRpcResponse;
    try {
      parsed = JSON.parse(line) as JsonRpcResponse;
    } catch {
      process.stdout.write(
        `${JSON.stringify({ jsonrpc: '2.0', id: null, error: { code: -32700, message: 'Parse error' } })}\n`,
      );
      return;
    }
    if (!parsed || typeof parsed !== 'object') return;

    const isSequentialGate =
      parsed.id === undefined || parsed.id === null || parsed.method === 'initialize';

    if (isSequentialGate) {
      const nextStep = barrier.then(() => dispatchMessage(parsed));
      barrier = nextStep.catch(() => {});
      trackPromise(nextStep);
    } else {
      const waitGate = barrier;
      const task = waitGate.then(() => dispatchMessage(parsed));
      trackPromise(task);
    }
  };

  const trackPromise = (p: Promise<void>) => {
    inFlight.add(p);
    void p.finally(() => {
      inFlight.delete(p);
    });
  };

  for (const line of bufferedLines) {
    enqueueLine(line);
  }

  stdinRl.on('line', enqueueLine);

  const shutdownAndExit = async (exitCode: number) => {
    if (closing) return;
    closing = true;
    await Promise.allSettled(Array.from(inFlight));
    await closeSessionOnce();
    process.exit(exitCode);
  };

  stdinRl.on('close', () => {
    void shutdownAndExit(0);
  });

  if (initialStdinEnded) {
    void shutdownAndExit(0);
  }

  for (const sig of ['SIGTERM', 'SIGINT'] as const) {
    process.on(sig, () => {
      void (async () => {
        await closeSessionOnce();
        process.exit(0);
      })();
    });
  }
}

function isExecutedDirectly(): boolean {
  if (!process.argv[1]) return false;
  try {
    return fs.realpathSync(process.argv[1]) === fs.realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
}

if (isExecutedDirectly()) {
  const { daemonAuto, upstreamArgs } = parseCliArgs(process.argv.slice(2));

  if (!daemonAuto) {
    if (upstreamArgs.length === 0) {
      process.stderr.write('[opl-desktop-proxy] Usage: desktop-mcp-proxy.ts <command> [args...]\n');
      process.exit(2);
    }
    runDirectSpawnMode(upstreamArgs, []);
  } else {
    const bufferedLines: string[] = [];
    let stdinEnded = false;
    const earlyRl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
    const bufferListener = (line: string) => {
      bufferedLines.push(line);
    };
    const endListener = () => {
      stdinEnded = true;
    };
    earlyRl.on('line', bufferListener);
    earlyRl.once('close', endListener);

    const daemonMode = (process.env.OPL_DAEMON_MODE || 'auto').trim().toLowerCase();
    const requestedTransport = process.env.OPL_DAEMON_TRANSPORT || 'auto';
    const ping =
      daemonMode === 'off'
        ? { running: false, transport: null, pid: null, desktop_bridge: false }
        : await pingDaemon({ timeoutMs: 4000, connectRetryMs: 2500, forceTransport: requestedTransport });

    earlyRl.off('line', bufferListener);
    earlyRl.off('close', endListener);

    if (ping.running && ping.desktop_bridge) {
      const selectedTransport = process.env.OPL_DAEMON_TRANSPORT || ping.transport || 'file_ipc';
      await runDaemonBridgeMode(selectedTransport, bufferedLines, earlyRl, stdinEnded);
    } else {
      earlyRl.close();
      if (daemonMode === 'required') {
        process.stderr.write(
          '[opl-desktop-proxy] Error: Host opl-agent-daemon desktop bridge is unavailable (OPL_DAEMON_MODE=required). Start OPL Fleet Host.app or run `npm run daemon:install`.\n',
        );
        process.exit(127);
      }
      if (upstreamArgs.length > 0) {
        runDirectSpawnMode(upstreamArgs, bufferedLines);
      } else {
        process.stderr.write(
          '[opl-desktop-proxy] Error: Host opl-agent-daemon desktop bridge is unavailable and no local desktop driver binary was found. Start OPL Fleet Host.app (or `npm run daemon:install`) and ensure cua-driver is installed.\n',
        );
        process.exit(127);
      }
    }
  }
}
