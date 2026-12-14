import crypto from 'node:crypto';
import http from 'node:http';
import { buildRunnerTools, toolTextResult } from './agent-runner-mcp.ts';
import { getRegisteredBackendIds } from './backends.ts';
import type { DesktopBridgeManager } from './desktop-daemon-bridge.ts';
import { annotateToolsList, type JsonRpcResponse } from './desktop-mcp-proxy.ts';
import type { JobManager } from './job-store.ts';
import { syncMatrixStateFromBridgeSnapshot } from './fleet-bridge-host.ts';
import { matrixBus, type MatrixActionType } from './matrix-bus.ts';
import { renderMatrixAuthHtml, renderMatrixHtml } from './matrix-ui.ts';
import { resolveMcpApprovalPolicy, type McpToolDefinition } from './mcp-policy.ts';
import { normalizeCarrierName } from './remote-compute-mcp.ts';
import { executeRemoteComputeTool, remoteTools } from './remote-compute.ts';
import { executeRunnerTool, type RunnerToolArgs } from './runner-core.ts';

export type HttpMcpProfile = 'fleet' | 'runner' | 'remote' | 'desktop';

interface JsonRpcRequest {
  jsonrpc?: string;
  id?: string | number | null;
  method?: string;
  params?: Record<string, unknown>;
}

interface HttpSessionEntry {
  sessionId: string;
  profile: HttpMcpProfile;
  carrier?: string;
  desktopInitialized: boolean;
  expiresAt: number;
}

export interface StartMcpHttpServerOptions {
  host?: string;
  port?: number;
  tokens: string[];
  matrixViewTokens?: string[];
  jobManager: JobManager;
  desktopBridge: DesktopBridgeManager;
  version?: string;
  allowRemoteHost?: boolean;
}

export interface RunningMcpHttpServer {
  host: string;
  port: number;
  baseUrl: string;
  mcpUrl: string;
  stop: () => Promise<void>;
}

export const DEFAULT_MCP_HTTP_PORT = 38475;
const SESSION_HEADER = 'mcp-session-id';
const SESSION_TTL_MS = 60 * 60 * 1000;
const MAX_SESSIONS = 512;
const MAX_HTTP_BODY_BYTES = 16 * 1024 * 1024;
const SUPPORTED_PROTOCOLS = new Set(['2024-11-05', '2025-03-26', '2025-06-18', '2025-11-25']);

const RUNNER_TOOL_NAMES = new Set(buildRunnerTools(['codex']).map((t) => t.name));
const REMOTE_TOOL_NAMES = new Set(remoteTools([]).map((t) => t.name));

function safeTokenMatch(candidate: string, allowedTokens: string[]): boolean {
  const candBuf = Buffer.from(candidate);
  for (const expected of allowedTokens) {
    if (!expected) continue;
    const expBuf = Buffer.from(expected);
    if (candBuf.length === expBuf.length && crypto.timingSafeEqual(candBuf, expBuf)) {
      return true;
    }
  }
  return false;
}

function isAllowedLoopbackHost(hostHeader: string | undefined, allowRemoteHost: boolean): boolean {
  if (allowRemoteHost) return true;
  if (!hostHeader) return true;
  const bare = hostHeader.trim().toLowerCase().replace(/:\d+$/, '');
  return bare === '127.0.0.1' || bare === 'localhost' || bare === '[::1]' || bare === '::1';
}

function setCorsHeaders(res: http.ServerResponse): void {
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Methods', 'GET, POST, DELETE, OPTIONS');
  res.setHeader(
    'Access-Control-Allow-Headers',
    'Authorization, Content-Type, Accept, MCP-Protocol-Version, Mcp-Session-Id',
  );
  res.setHeader('Access-Control-Expose-Headers', 'WWW-Authenticate, Mcp-Session-Id');
  res.setHeader('Cache-Control', 'no-store');
}

function resolveProfileFromPath(pathname: string): HttpMcpProfile | null {
  const clean = pathname.replace(/\/+$/, '') || '/';
  if (clean === '/mcp' || clean === '/mcp/fleet') return 'fleet';
  if (clean === '/mcp/runner' || clean === '/mcp/agent-runner') return 'runner';
  if (clean === '/mcp/remote' || clean === '/mcp/remote-compute') return 'remote';
  if (clean === '/mcp/desktop' || clean === '/mcp/desktop-control') return 'desktop';
  return null;
}

function profileServerInfo(profile: HttpMcpProfile, version: string) {
  switch (profile) {
    case 'runner':
      return { name: 'opl-agent-runner', version };
    case 'remote':
      return { name: 'opl-remote-compute', version };
    case 'desktop':
      return { name: 'opl-desktop-control', version };
    default:
      return { name: 'opl-fleet-mcp', version };
  }
}

function readRequestBody(req: http.IncomingMessage): Promise<Buffer> {
  return new Promise((resolve, reject) => {
    const chunks: Buffer[] = [];
    let total = 0;
    req.on('data', (chunk: Buffer) => {
      total += chunk.length;
      if (total > MAX_HTTP_BODY_BYTES) {
        reject(new Error('HTTP body exceeds maximum size'));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.once('end', () => resolve(Buffer.concat(chunks, total)));
    req.once('error', reject);
  });
}

const VALID_MATRIX_ACTIONS = new Set<MatrixActionType>([
  'pin',
  'unpin',
  'freeze',
  'unfreeze',
  'dock',
  'undock',
  'dismiss',
  'clear_finished',
  'demo_swarm',
]);

export async function startMcpHttpServer({
  host = '127.0.0.1',
  port = DEFAULT_MCP_HTTP_PORT,
  tokens,
  matrixViewTokens = [],
  jobManager,
  desktopBridge,
  version = '0.3.7',
  allowRemoteHost = process.env.OPL_MCP_HTTP_ALLOW_REMOTE_HOST === '1',
}: StartMcpHttpServerOptions): Promise<RunningMcpHttpServer> {
  const allowedMatrixViewTokens = [...matrixViewTokens, ...tokens].filter(Boolean);
  const sessions = new Map<string, HttpSessionEntry>();
  const activeSseResponses = new Set<http.ServerResponse>();
  const activeSseTimers = new Set<ReturnType<typeof setInterval>>();

  function trackSseConnection(
    req: http.IncomingMessage,
    res: http.ServerResponse,
    extraCleanup?: () => void,
  ): void {
    activeSseResponses.add(res);
    const timer = setInterval(() => {
      if (!res.writableEnded && !res.destroyed) {
        try {
          res.write(': keepalive\n\n');
        } catch {
          // ignore write error on closing connection
        }
      }
    }, 15_000);
    timer.unref();
    activeSseTimers.add(timer);

    let cleaned = false;
    const cleanup = () => {
      if (cleaned) return;
      cleaned = true;
      clearInterval(timer);
      activeSseTimers.delete(timer);
      activeSseResponses.delete(res);
      try {
        extraCleanup?.();
      } catch {
        // ignore
      }
    };
    req.once('close', cleanup);
    res.once('close', cleanup);
  }

  function pruneSessions(): void {
    const now = Date.now();
    for (const [sid, entry] of sessions) {
      if (entry.expiresAt <= now) {
        sessions.delete(sid);
        if (entry.desktopInitialized) {
          desktopBridge.closeSession(`http_${sid}`);
        }
      }
    }
    while (sessions.size >= MAX_SESSIONS) {
      const oldestKey = sessions.keys().next().value;
      if (!oldestKey) break;
      const evicted = sessions.get(oldestKey);
      sessions.delete(oldestKey);
      if (evicted?.desktopInitialized) {
        desktopBridge.closeSession(`http_${oldestKey}`);
      }
    }
  }

  function createSession(profile: HttpMcpProfile, carrier?: string): HttpSessionEntry {
    pruneSessions();
    const sessionId = crypto.randomUUID();
    const entry: HttpSessionEntry = {
      sessionId,
      profile,
      carrier,
      desktopInitialized: false,
      expiresAt: Date.now() + SESSION_TTL_MS,
    };
    sessions.set(sessionId, entry);
    return entry;
  }

  function getOrCreateSession(
    suppliedId: string | undefined,
    profile: HttpMcpProfile,
  ): HttpSessionEntry {
    if (suppliedId) {
      const found = sessions.get(suppliedId);
      if (found && found.expiresAt > Date.now()) {
        found.expiresAt = Date.now() + SESSION_TTL_MS;
        return found;
      }
    }
    return createSession(profile);
  }

  async function ensureDesktopInitialized(entry: HttpSessionEntry): Promise<boolean> {
    if (entry.desktopInitialized) return true;
    if (!desktopBridge.getStatus().backend) return false;
    const dSid = `http_${entry.sessionId}`;
    await desktopBridge.sendRpc(
      dSid,
      {
        jsonrpc: '2.0',
        id: 'init_1',
        method: 'initialize',
        params: {
          protocolVersion: '2024-11-05',
          capabilities: {},
          clientInfo: { name: 'opl-fleet-http', version },
        },
      },
      8000,
    );
    desktopBridge.sendNotification(dSid, {
      jsonrpc: '2.0',
      method: 'notifications/initialized',
      params: {},
    });
    entry.desktopInitialized = true;
    return true;
  }

  async function listProfileTools(
    profile: HttpMcpProfile,
    session: HttpSessionEntry,
  ): Promise<McpToolDefinition[]> {
    const policy = resolveMcpApprovalPolicy();
    const out: McpToolDefinition[] = [];

    if (profile === 'fleet' || profile === 'runner') {
      const backendIds = getRegisteredBackendIds();
      out.push(...(buildRunnerTools(backendIds) as McpToolDefinition[]));
    }

    if (profile === 'fleet' || profile === 'remote') {
      const inventory = (await executeRemoteComputeTool('list_remote_hosts', {}).catch(() => null)) as {
        hosts?: Array<{ host_id: string; preferred_for?: string[] }>;
      } | null;
      const hosts = inventory?.hosts ?? [];
      const hostIds = hosts.map((h) => h.host_id);
      const preferTags = Array.from(
        new Set(hosts.flatMap((h) => (Array.isArray(h.preferred_for) ? h.preferred_for : []))),
      ).sort();
      out.push(...(remoteTools(hostIds, preferTags, policy) as McpToolDefinition[]));
    }

    if (profile === 'fleet' || profile === 'desktop') {
      try {
        if (await ensureDesktopInitialized(session)) {
          const raw = (await desktopBridge.sendRpc(
            `http_${session.sessionId}`,
            { jsonrpc: '2.0', id: 'list_1', method: 'tools/list', params: {} },
            10_000,
          )) as JsonRpcResponse;
          const annotated = annotateToolsList(raw, policy);
          const existingNames = new Set(out.map((t) => String(t.name || '')));
          for (const tool of annotated.result?.tools ?? []) {
            if (tool?.name && !existingNames.has(tool.name)) {
              out.push(tool);
            }
          }
        } else if (profile === 'desktop') {
          throw new Error('Desktop driver (cua-driver) is not available on this host.');
        }
      } catch (err) {
        if (profile === 'desktop') throw err;
      }
    }

    return out;
  }

  async function callProfileTool(
    profile: HttpMcpProfile,
    session: HttpSessionEntry,
    toolName: string,
    toolArgs: Record<string, unknown>,
  ): Promise<unknown> {
    if ((profile === 'fleet' || profile === 'runner') && RUNNER_TOOL_NAMES.has(toolName)) {
      const data = await executeRunnerTool(jobManager, toolName, toolArgs as RunnerToolArgs);
      if (toolName === 'list_backends' && data && typeof data === 'object') {
        return toolTextResult({
          ...(data as Record<string, unknown>),
          execution_mode: 'daemon_http',
          daemon_pid: process.pid,
        });
      }
      return toolTextResult(data);
    }

    if ((profile === 'fleet' || profile === 'remote') && REMOTE_TOOL_NAMES.has(toolName)) {
      const enriched =
        session.carrier &&
        (toolName === 'remote_exec' || toolName === 'remote_job_start' || toolName === 'remote_repo_run')
          ? { ...toolArgs, _origin_carrier: session.carrier }
          : toolArgs;
      const data = await executeRemoteComputeTool(toolName, enriched);
      return { content: [{ type: 'text', text: JSON.stringify(data) }] };
    }

    if (profile === 'fleet' || profile === 'desktop') {
      const ok = await ensureDesktopInitialized(session);
      if (!ok) {
        throw new Error('Desktop driver (cua-driver) is not available on this host.');
      }
      const rpcResp = (await desktopBridge.sendRpc(`http_${session.sessionId}`, {
        jsonrpc: '2.0',
        id: `call_${Date.now()}`,
        method: 'tools/call',
        params: { name: toolName, arguments: toolArgs },
      })) as { result?: unknown; error?: { message?: string } };
      if (rpcResp.error) {
        throw new Error(rpcResp.error.message || 'Desktop MCP call failed');
      }
      return rpcResp.result ?? { content: [{ type: 'text', text: '' }] };
    }

    throw new Error(`Unknown tool "${toolName}" for profile "${profile}".`);
  }

  async function handleSingleJsonRpc(
    profile: HttpMcpProfile,
    suppliedSid: string | undefined,
    rawMsg: unknown,
  ): Promise<{ reply: Record<string, unknown> | null; issuedSessionId?: string }> {
    if (!rawMsg || typeof rawMsg !== 'object' || Array.isArray(rawMsg)) {
      return {
        reply: { jsonrpc: '2.0', id: null, error: { code: -32600, message: 'Invalid Request' } },
      };
    }
    const msg = rawMsg as JsonRpcRequest;
    if (msg.jsonrpc !== '2.0' || typeof msg.method !== 'string') {
      return {
        reply: {
          jsonrpc: '2.0',
          id: msg.id ?? null,
          error: { code: -32600, message: 'Invalid Request' },
        },
      };
    }

    // JSON-RPC notifications return HTTP 202 with no JSON-RPC reply
    if (msg.id === undefined || msg.id === null) {
      return { reply: null };
    }

    if (msg.method === 'initialize') {
      const clientInfo =
        msg.params?.clientInfo && typeof msg.params.clientInfo === 'object'
          ? (msg.params.clientInfo as Record<string, unknown>)
          : undefined;
      const carrier =
        normalizeCarrierName(clientInfo?.name) || normalizeCarrierName(process.env.OPL_ORIGIN_CARRIER);
      const created = createSession(profile, carrier);
      const requestedProto = String(msg.params?.protocolVersion || '');
      const protocolVersion = SUPPORTED_PROTOCOLS.has(requestedProto) ? requestedProto : '2025-03-26';
      return {
        issuedSessionId: created.sessionId,
        reply: {
          jsonrpc: '2.0',
          id: msg.id,
          result: {
            protocolVersion,
            capabilities: { tools: {} },
            serverInfo: profileServerInfo(profile, version),
          },
        },
      };
    }

    if (msg.method === 'ping') {
      return { reply: { jsonrpc: '2.0', id: msg.id, result: {} } };
    }

    const session = getOrCreateSession(suppliedSid, profile);

    if (msg.method === 'tools/list') {
      try {
        const tools = await listProfileTools(profile, session);
        return {
          reply: { jsonrpc: '2.0', id: msg.id, result: { tools } },
        };
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        return {
          reply: { jsonrpc: '2.0', id: msg.id, error: { code: -32603, message } },
        };
      }
    }

    if (msg.method === 'tools/call') {
      const params =
        msg.params && typeof msg.params === 'object'
          ? (msg.params as Record<string, unknown>)
          : {};
      const toolName = String(params.name || '').trim();
      const toolArgs =
        params.arguments && typeof params.arguments === 'object' && !Array.isArray(params.arguments)
          ? (params.arguments as Record<string, unknown>)
          : {};
      if (!toolName) {
        return {
          reply: {
            jsonrpc: '2.0',
            id: msg.id,
            error: { code: -32602, message: 'Missing tool name' },
          },
        };
      }
      try {
        const result = await callProfileTool(profile, session, toolName, toolArgs);
        return { reply: { jsonrpc: '2.0', id: msg.id, result } };
      } catch (err) {
        const message = err instanceof Error ? err.message : String(err);
        return {
          reply: {
            jsonrpc: '2.0',
            id: msg.id,
            result: toolTextResult({ error: message }, true),
          },
        };
      }
    }

    return {
      reply: {
        jsonrpc: '2.0',
        id: msg.id,
        error: { code: -32601, message: `Method not found: ${msg.method}` },
      },
    };
  }

  function authenticate(req: http.IncomingMessage, res: http.ServerResponse): boolean {
    if (!isAllowedLoopbackHost(req.headers.host, allowRemoteHost)) {
      res.writeHead(403, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ ok: false, error: 'Forbidden Host header' }));
      return false;
    }
    if (req.headers.cookie) {
      res.setHeader('WWW-Authenticate', 'Bearer realm="opl-fleet-mcp"');
      res.writeHead(401, { 'Content-Type': 'application/json' });
      res.end(
        JSON.stringify({
          ok: false,
          error: 'Browser cookies are rejected on /mcp; use Authorization: Bearer <token>',
        }),
      );
      return false;
    }
    const authHeader = req.headers.authorization;
    if (typeof authHeader !== 'string') {
      res.setHeader('WWW-Authenticate', 'Bearer realm="opl-fleet-mcp"');
      res.writeHead(401, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ ok: false, error: 'Missing Authorization: Bearer <token>' }));
      return false;
    }
    const idx = authHeader.indexOf(' ');
    if (idx === -1 || authHeader.slice(0, idx).toLowerCase() !== 'bearer') {
      res.setHeader('WWW-Authenticate', 'Bearer realm="opl-fleet-mcp"');
      res.writeHead(401, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ ok: false, error: 'Expected Bearer scheme' }));
      return false;
    }
    const rawToken = authHeader.slice(idx + 1).trim();
    if (!rawToken || !safeTokenMatch(rawToken, tokens)) {
      res.setHeader('WWW-Authenticate', 'Bearer realm="opl-fleet-mcp", error="invalid_token"');
      res.writeHead(401, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ ok: false, error: 'Invalid Bearer token' }));
      return false;
    }
    return true;
  }

  const server = http.createServer(async (req, res) => {
    setCorsHeaders(res);
    const urlObj = new URL(req.url || '/', `http://${req.headers.host || '127.0.0.1'}`);

    if (req.method === 'OPTIONS') {
      res.writeHead(204);
      res.end();
      return;
    }

    if (urlObj.pathname === '/matrix' || urlObj.pathname.startsWith('/matrix/')) {
      if (!isAllowedLoopbackHost(req.headers.host, allowRemoteHost)) {
        res.writeHead(403, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ ok: false, error: 'Forbidden Host header' }));
        return;
      }

      const extractMatrixCookieToken = (): string => {
        const rawCookie = req.headers.cookie;
        if (typeof rawCookie !== 'string' || !rawCookie) return '';
        for (const part of rawCookie.split(';')) {
          const idx = part.indexOf('=');
          if (idx === -1) continue;
          if (part.slice(0, idx).trim() === 'opl_matrix_view') {
            const rawVal = part.slice(idx + 1).trim();
            try {
              return decodeURIComponent(rawVal);
            } catch {
              return rawVal;
            }
          }
        }
        return '';
      };

      const extractMatrixToken = (allowQuery: boolean): { token: string; fromQuery: boolean } => {
        const authHeader = req.headers.authorization;
        if (typeof authHeader === 'string') {
          const idx = authHeader.indexOf(' ');
          if (idx !== -1 && authHeader.slice(0, idx).toLowerCase() === 'bearer') {
            return { token: authHeader.slice(idx + 1).trim(), fromQuery: false };
          }
        }
        if (allowQuery) {
          const qTok = (urlObj.searchParams.get('token') || '').trim();
          if (qTok) return { token: qTok, fromQuery: true };
        }
        const cTok = extractMatrixCookieToken();
        return { token: cTok, fromQuery: false };
      };

      if (req.method === 'POST' && urlObj.pathname === '/matrix/ingest') {
        if (!authenticate(req, res)) return;
        try {
          const buf = await readRequestBody(req);
          const payload = JSON.parse(buf.toString('utf8')) as Record<string, unknown>;
          matrixBus.ingestExternalCliEvent(payload);
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ ok: true }));
        } catch {
          res.writeHead(400, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ ok: false, error: 'Invalid ingest JSON' }));
        }
        return;
      }

      const { token: suppliedMatrixTok, fromQuery: matrixTokFromQuery } = extractMatrixToken(req.method === 'GET');
      if (!suppliedMatrixTok || !safeTokenMatch(suppliedMatrixTok, allowedMatrixViewTokens)) {
        const wantsHtml = req.method === 'GET'
          && urlObj.pathname === '/matrix'
          && String(req.headers.accept || '').includes('text/html');
        if (wantsHtml) {
          res.writeHead(401, {
            'Content-Type': 'text/html; charset=utf-8',
            'Cache-Control': 'no-store',
          });
          res.end(renderMatrixAuthHtml({ version }));
        } else {
          res.writeHead(401, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ ok: false, error: 'Unauthorized Matrix token' }));
        }
        return;
      }

      if (req.method === 'GET' && urlObj.pathname === '/matrix') {
        const headers: Record<string, string> = {
          'Content-Type': 'text/html; charset=utf-8',
          'Cache-Control': 'no-store',
        };
        if (matrixTokFromQuery) {
          headers['Set-Cookie'] = `opl_matrix_view=${encodeURIComponent(suppliedMatrixTok)}; HttpOnly; SameSite=Strict; Path=/matrix`;
        }
        res.writeHead(200, headers);
        res.end(renderMatrixHtml({ version }));
        return;
      }

      if (req.method === 'GET' && urlObj.pathname === '/matrix/events') {
        syncMatrixStateFromBridgeSnapshot();
        res.writeHead(200, {
          'Content-Type': 'text/event-stream; charset=utf-8',
          Connection: 'keep-alive',
          'Cache-Control': 'no-cache, no-store',
        });
        const unsubscribe = matrixBus.subscribe((event) => {
          if (!res.writableEnded && !res.destroyed) {
            res.write(`data: ${JSON.stringify(event)}\n\n`);
          }
        });
        trackSseConnection(req, res, unsubscribe);
        return;
      }

      if (req.method === 'POST' && urlObj.pathname === '/matrix/action') {
        try {
          const buf = await readRequestBody(req);
          const body = JSON.parse(buf.toString('utf8')) as {
            action?: string;
            paneId?: string;
            queueId?: string;
          };
          const rawAction = String(body.action || '');
          if (rawAction === 'drain_queue') {
            const drained = await executeRemoteComputeTool('remote_queue', { action: 'drain' });
            res.writeHead(200, { 'Content-Type': 'application/json' });
            res.end(JSON.stringify({ ok: true, result: drained }));
            return;
          }
          if (rawAction === 'cancel_queued') {
            const queueId = typeof body.queueId === 'string' ? body.queueId.trim() : '';
            if (!/^q_[a-z0-9_-]{4,64}$/i.test(queueId)) {
              res.writeHead(400, { 'Content-Type': 'application/json' });
              res.end(JSON.stringify({ ok: false, error: 'Invalid queueId' }));
              return;
            }
            const cancelled = await executeRemoteComputeTool('remote_queue', {
              action: 'cancel',
              queue_id: queueId,
            });
            res.writeHead(200, { 'Content-Type': 'application/json' });
            res.end(JSON.stringify({ ok: true, result: cancelled }));
            return;
          }
          const action = rawAction as MatrixActionType;
          if (!VALID_MATRIX_ACTIONS.has(action)) {
            res.writeHead(400, { 'Content-Type': 'application/json' });
            res.end(JSON.stringify({ ok: false, error: 'Unsupported Matrix action' }));
            return;
          }
          const applied = matrixBus.applyAction(
            action,
            typeof body.paneId === 'string' ? body.paneId : undefined,
          );
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify(applied));
        } catch (err) {
          res.writeHead(400, { 'Content-Type': 'application/json' });
          res.end(
            JSON.stringify({
              ok: false,
              error: err instanceof Error ? err.message : 'Invalid action payload',
            }),
          );
        }
        return;
      }

      res.writeHead(404, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ ok: false, error: 'Not Found' }));
      return;
    }

    if (req.method === 'GET' && urlObj.pathname === '/health') {
      if (!isAllowedLoopbackHost(req.headers.host, allowRemoteHost)) {
        res.writeHead(403, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ ok: false }));
        return;
      }
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(
        JSON.stringify({
          ok: true,
          service: 'opl-fleet-mcp',
          version,
          approval_policy: resolveMcpApprovalPolicy(),
          profiles: ['fleet', 'runner', 'remote', 'desktop'],
        }),
      );
      return;
    }

    const profile = resolveProfileFromPath(urlObj.pathname);
    if (!profile) {
      res.writeHead(404, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ ok: false, error: 'Not Found' }));
      return;
    }

    if (!authenticate(req, res)) return;

    const rawSid = req.headers[SESSION_HEADER];
    const suppliedSid = (Array.isArray(rawSid) ? rawSid[0] : rawSid)?.trim() || undefined;

    if (req.method === 'GET') {
      res.writeHead(200, {
        'Content-Type': 'text/event-stream',
        Connection: 'keep-alive',
        'Cache-Control': 'no-cache, no-store',
      });
      res.write(': keepalive\n\n');
      trackSseConnection(req, res);
      return;
    }

    if (req.method === 'DELETE') {
      if (suppliedSid) {
        const removed = sessions.get(suppliedSid);
        sessions.delete(suppliedSid);
        if (removed?.desktopInitialized) {
          desktopBridge.closeSession(`http_${suppliedSid}`);
        }
      }
      res.writeHead(204);
      res.end();
      return;
    }

    if (req.method !== 'POST') {
      res.writeHead(405, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ ok: false, error: 'Method Not Allowed' }));
      return;
    }

    let parsedBody: unknown;
    try {
      const buf = await readRequestBody(req);
      parsedBody = JSON.parse(buf.toString('utf8'));
    } catch {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(
        JSON.stringify({
          jsonrpc: '2.0',
          id: null,
          error: { code: -32700, message: 'Parse error' },
        }),
      );
      return;
    }

    if (Array.isArray(parsedBody)) {
      if (parsedBody.length === 0 || parsedBody.length > 32) {
        res.writeHead(400, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ ok: false, error: 'Invalid JSON-RPC batch size' }));
        return;
      }
      const replies: Record<string, unknown>[] = [];
      let issuedSid: string | undefined;
      for (const item of parsedBody) {
        const out = await handleSingleJsonRpc(profile, issuedSid || suppliedSid, item);
        if (out.issuedSessionId) issuedSid = out.issuedSessionId;
        if (out.reply) replies.push(out.reply);
      }
      const finalSid = issuedSid || suppliedSid;
      if (finalSid) res.setHeader('Mcp-Session-Id', finalSid);
      if (replies.length === 0) {
        res.writeHead(202);
        res.end();
        return;
      }
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify(replies));
      return;
    }

    const out = await handleSingleJsonRpc(profile, suppliedSid, parsedBody);
    const finalSid = out.issuedSessionId || suppliedSid;
    if (finalSid) res.setHeader('Mcp-Session-Id', finalSid);
    if (!out.reply) {
      res.writeHead(202);
      res.end();
      return;
    }
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify(out.reply));
  });

  await new Promise<void>((resolve, reject) => {
    server.once('error', reject);
    server.listen(port, host, () => {
      server.off('error', reject);
      resolve();
    });
  });

  const addr = server.address();
  const boundPort = typeof addr === 'object' && addr ? addr.port : port;
  const baseUrl = `http://${host}:${boundPort}`;

  return {
    host,
    port: boundPort,
    baseUrl,
    mcpUrl: `${baseUrl}/mcp`,
    stop: async () => {
      for (const [sid, entry] of sessions) {
        if (entry.desktopInitialized) {
          desktopBridge.closeSession(`http_${sid}`);
        }
      }
      sessions.clear();
      for (const timer of activeSseTimers) {
        clearInterval(timer);
      }
      activeSseTimers.clear();
      for (const res of activeSseResponses) {
        try {
          if (!res.writableEnded) res.end();
          res.destroy();
        } catch {
          // ignore
        }
      }
      activeSseResponses.clear();

      await Promise.race([
        new Promise<void>((resolve) => {
          server.close(() => resolve());
          server.closeIdleConnections?.();
          server.closeAllConnections?.();
        }),
        new Promise<void>((resolve) => {
          const t = setTimeout(resolve, 1500);
          t.unref();
        }),
      ]);
    },
  };
}
