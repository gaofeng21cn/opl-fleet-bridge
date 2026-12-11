import crypto from 'node:crypto';
import dgram from 'node:dgram';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { unwrapSandboxHome } from './gateway-env.ts';

export interface WolTargetConfig {
  mac: string;
  broadcast?: string;
  port?: number;
  probe_host?: string;
  ip?: string;
  probe_port?: number;
}

export interface WolRelayFileConfig {
  enabled?: boolean;
  site?: string;
  bind_host?: string;
  port?: number;
  targets_file?: string;
  token_file?: string;
  probe_timeout_ms?: number;
}

export interface WolRelayOptions {
  enabled?: boolean;
  homeDir?: string;
  configPath?: string;
  site?: string;
  bindHost?: string;
  port?: number;
  targetsFile?: string;
  tokenFile?: string;
  token?: string;
  probeTimeoutMs?: number;
  sendMagicPacket?: (packet: Buffer, broadcast: string, port: number) => Promise<void>;
  probeTcp?: (host: string, port: number, timeoutMs: number) => Promise<boolean>;
}

export interface RunningWolRelay {
  site: string;
  bindHost: string;
  port: number;
  stop: () => Promise<void>;
}

function readJsonFile(filePath: string): Record<string, unknown> | null {
  try {
    if (!fs.existsSync(filePath)) return null;
    const raw = JSON.parse(fs.readFileSync(filePath, 'utf8'));
    return raw && typeof raw === 'object' && !Array.isArray(raw) ? (raw as Record<string, unknown>) : null;
  } catch {
    return null;
  }
}

export function loadWolTargets(targetsFile: string): Record<string, WolTargetConfig> {
  const parsed = readJsonFile(targetsFile);
  if (!parsed) return {};
  const source =
    parsed.targets && typeof parsed.targets === 'object' && !Array.isArray(parsed.targets)
      ? (parsed.targets as Record<string, unknown>)
      : parsed;
  const targets: Record<string, WolTargetConfig> = {};
  for (const [name, rawEntry] of Object.entries(source)) {
    if (!rawEntry || typeof rawEntry !== 'object' || Array.isArray(rawEntry)) continue;
    const entry = rawEntry as Record<string, unknown>;
    const mac = typeof entry.mac === 'string' ? entry.mac.trim() : '';
    if (!mac) continue;
    targets[name] = {
      mac,
      ...(typeof entry.broadcast === 'string' && entry.broadcast.trim()
        ? { broadcast: entry.broadcast.trim() }
        : {}),
      ...(typeof entry.port === 'number' && Number.isInteger(entry.port) ? { port: entry.port } : {}),
      ...(typeof entry.probe_host === 'string' && entry.probe_host.trim()
        ? { probe_host: entry.probe_host.trim() }
        : {}),
      ...(typeof entry.ip === 'string' && entry.ip.trim() ? { ip: entry.ip.trim() } : {}),
      ...(typeof entry.probe_port === 'number' && Number.isInteger(entry.probe_port)
        ? { probe_port: entry.probe_port }
        : {}),
    };
  }
  return targets;
}

export function buildMagicPacket(mac: string): Buffer {
  const cleanHex = mac.trim().replace(/[:-]/g, '');
  if (!/^[0-9a-fA-F]{12}$/.test(cleanHex)) {
    throw new Error(`Invalid MAC address: ${mac}`);
  }
  const macBytes = Buffer.from(cleanHex, 'hex');
  const packet = Buffer.alloc(6 + 16 * 6, 0xff);
  for (let i = 0; i < 16; i += 1) {
    macBytes.copy(packet, 6 + i * 6);
  }
  return packet;
}

async function defaultSendMagicPacket(packet: Buffer, broadcast: string, port: number): Promise<void> {
  const socket = dgram.createSocket('udp4');
  try {
    await new Promise<void>((resolve, reject) => {
      socket.once('error', reject);
      socket.bind(0, () => {
        try {
          socket.setBroadcast(true);
          socket.send(packet, 0, packet.length, port, broadcast, (err) => {
            if (err) reject(err);
            else resolve();
          });
        } catch (err) {
          reject(err);
        }
      });
    });
  } finally {
    try {
      socket.close();
    } catch {
      // ignore close errors
    }
  }
}

export function defaultProbeTcp(host: string, port: number, timeoutMs: number): Promise<boolean> {
  return new Promise((resolve) => {
    const socket = net.createConnection({ host, port });
    let settled = false;
    const finish = (reachable: boolean) => {
      if (settled) return;
      settled = true;
      socket.destroy();
      resolve(reachable);
    };
    socket.setTimeout(timeoutMs);
    socket.once('connect', () => finish(true));
    socket.once('timeout', () => finish(false));
    socket.once('error', () => finish(false));
  });
}

function readToken(inlineToken: string | undefined, tokenFile: string): string {
  if (typeof inlineToken === 'string' && inlineToken.trim()) {
    return inlineToken.trim();
  }
  const envToken = (process.env.OPL_WOL_TOKEN ?? process.env.WOL_RELAY_TOKEN ?? '').trim();
  if (envToken) return envToken;
  try {
    return fs.readFileSync(tokenFile, 'utf8').trim();
  } catch {
    return '';
  }
}

function verifyBearer(authHeader: string | undefined, expectedToken: string): { ok: true } | { ok: false; status: number; error: string } {
  if (!expectedToken) {
    return { ok: false, status: 503, error: 'wol_relay_token_missing' };
  }
  const header = (authHeader ?? '').trim();
  const spaceIdx = header.indexOf(' ');
  if (spaceIdx <= 0 || header.slice(0, spaceIdx).toLowerCase() !== 'bearer') {
    return { ok: false, status: 401, error: 'unauthorized' };
  }
  const provided = header.slice(spaceIdx + 1).trim();
  if (!provided) {
    return { ok: false, status: 401, error: 'unauthorized' };
  }
  const expectedDigest = crypto.createHash('sha256').update(expectedToken, 'utf8').digest();
  const providedDigest = crypto.createHash('sha256').update(provided, 'utf8').digest();
  if (!crypto.timingSafeEqual(expectedDigest, providedDigest)) {
    return { ok: false, status: 401, error: 'unauthorized' };
  }
  return { ok: true };
}

function sendJson(res: http.ServerResponse, status: number, body: unknown): void {
  const payload = Buffer.from(JSON.stringify(body), 'utf8');
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': payload.length,
    'Cache-Control': 'no-store',
  });
  res.end(payload);
}

function resolveEnabled(opts: WolRelayOptions, fileCfg: WolRelayFileConfig): boolean {
  if (opts.enabled !== undefined) return opts.enabled;
  if (process.env.OPL_DISABLE_WOL_RELAY === '1') return false;
  const envEnabled = process.env.OPL_WOL_RELAY_ENABLED;
  if (envEnabled !== undefined) {
    const clean = envEnabled.trim().toLowerCase();
    return clean === '1' || clean === 'true' || clean === 'yes';
  }
  return fileCfg.enabled === true;
}

export async function startWolRelay(opts: WolRelayOptions = {}): Promise<RunningWolRelay | null> {
  const realHome = opts.homeDir ?? unwrapSandboxHome(os.homedir());
  const deskConfigDir = path.join(realHome, '.config', 'opl-desk');
  const configPath =
    opts.configPath ?? process.env.OPL_WOL_RELAY_CONFIG ?? path.join(deskConfigDir, 'wol-relay.json');
  const rawCfg = readJsonFile(configPath);
  const fileCfg: WolRelayFileConfig = rawCfg
    ? {
        enabled: rawCfg.enabled === true,
        site: typeof rawCfg.site === 'string' ? rawCfg.site : undefined,
        bind_host: typeof rawCfg.bind_host === 'string' ? rawCfg.bind_host : undefined,
        port: typeof rawCfg.port === 'number' ? rawCfg.port : undefined,
        targets_file: typeof rawCfg.targets_file === 'string' ? rawCfg.targets_file : undefined,
        token_file: typeof rawCfg.token_file === 'string' ? rawCfg.token_file : undefined,
        probe_timeout_ms: typeof rawCfg.probe_timeout_ms === 'number' ? rawCfg.probe_timeout_ms : undefined,
      }
    : {};

  if (!resolveEnabled(opts, fileCfg)) {
    return null;
  }

  const site =
    (opts.site ?? process.env.OPL_WOL_RELAY_SITE ?? fileCfg.site ?? 'home').trim() || 'home';
  const bindHost =
    (
      opts.bindHost ??
      process.env.OPL_WOL_RELAY_BIND_HOST ??
      process.env.OPL_WOL_BIND_HOST ??
      fileCfg.bind_host ??
      '127.0.0.1'
    ).trim() || '127.0.0.1';
  const envPortRaw = process.env.OPL_WOL_RELAY_PORT ?? process.env.OPL_WOL_PORT;
  const parsedEnvPort =
    envPortRaw !== undefined && /^\d+$/.test(envPortRaw.trim()) ? Number(envPortRaw.trim()) : undefined;
  const rawPort = opts.port ?? parsedEnvPort ?? fileCfg.port ?? 18791;
  const port = Number.isInteger(rawPort) && rawPort >= 0 && rawPort <= 65535 ? rawPort : 18791;

  const targetsFile =
    opts.targetsFile ??
    process.env.OPL_WOL_RELAY_TARGETS_FILE ??
    process.env.OPL_WOL_TARGETS_FILE ??
    fileCfg.targets_file ??
    path.join(deskConfigDir, 'wol-targets.json');
  const tokenFile =
    opts.tokenFile ??
    process.env.OPL_WOL_RELAY_TOKEN_FILE ??
    process.env.OPL_WOL_TOKEN_FILE ??
    fileCfg.token_file ??
    path.join(deskConfigDir, 'wol-relay.token');

  const rawTimeout =
    opts.probeTimeoutMs ??
    (process.env.OPL_WOL_RELAY_PROBE_TIMEOUT_MS ? Number(process.env.OPL_WOL_RELAY_PROBE_TIMEOUT_MS) : undefined) ??
    fileCfg.probe_timeout_ms ??
    1500;
  const probeTimeoutMs = Number.isFinite(rawTimeout)
    ? Math.max(200, Math.min(10_000, Math.round(rawTimeout)))
    : 1500;

  const sendMagic = opts.sendMagicPacket ?? defaultSendMagicPacket;
  const probeTcp = opts.probeTcp ?? defaultProbeTcp;
  const sockets = new Set<net.Socket>();

  const server = http.createServer(async (req, res) => {
    try {
      const url = new URL(req.url ?? '/', 'http://127.0.0.1');
      let pathname: string;
      try {
        pathname = decodeURIComponent(url.pathname);
      } catch {
        sendJson(res, 400, { ok: false, error: 'invalid_path' });
        return;
      }

      if (req.method === 'GET' && pathname === '/healthz') {
        const targets = loadWolTargets(targetsFile);
        sendJson(res, 200, {
          ok: true,
          relay: 'opl-fleet-bridge',
          site,
          targets: Object.keys(targets),
        });
        return;
      }

      if (req.method === 'GET' && pathname.startsWith('/status/')) {
        const auth = verifyBearer(req.headers.authorization, readToken(opts.token, tokenFile));
        if (!auth.ok) {
          sendJson(res, auth.status, { ok: false, error: auth.error });
          return;
        }
        const targetName = pathname.slice('/status/'.length).trim();
        const targets = loadWolTargets(targetsFile);
        const target = targetName && Object.hasOwn(targets, targetName) ? targets[targetName] : undefined;
        if (!target) {
          sendJson(res, 404, { ok: false, error: 'unknown_target', target: targetName });
          return;
        }
        const probeHost = (target.probe_host ?? target.ip ?? '').trim();
        const probePort =
          typeof target.probe_port === 'number' && target.probe_port > 0 && target.probe_port <= 65535
            ? target.probe_port
            : 22;
        const reachable = probeHost ? await probeTcp(probeHost, probePort, probeTimeoutMs) : false;
        sendJson(res, 200, {
          ok: true,
          target: targetName,
          site,
          reachable,
          probe_host: probeHost,
          probe_port: probePort,
        });
        return;
      }

      if (req.method === 'POST' && pathname.startsWith('/wake/')) {
        const auth = verifyBearer(req.headers.authorization, readToken(opts.token, tokenFile));
        if (!auth.ok) {
          sendJson(res, auth.status, { ok: false, error: auth.error });
          return;
        }
        const targetName = pathname.slice('/wake/'.length).trim();
        const targets = loadWolTargets(targetsFile);
        const target = targetName && Object.hasOwn(targets, targetName) ? targets[targetName] : undefined;
        if (!target) {
          sendJson(res, 404, { ok: false, error: 'unknown_target', target: targetName });
          return;
        }
        let packet: Buffer;
        try {
          packet = buildMagicPacket(target.mac);
        } catch (err) {
          sendJson(res, 400, {
            ok: false,
            error: err instanceof Error ? err.message : 'invalid_mac',
          });
          return;
        }
        const broadcast = (target.broadcast ?? '255.255.255.255').trim() || '255.255.255.255';
        const wakePort =
          typeof target.port === 'number' && target.port > 0 && target.port <= 65535 ? target.port : 9;
        await sendMagic(packet, broadcast, wakePort);
        sendJson(res, 200, {
          ok: true,
          target: targetName,
          site,
          mac: target.mac,
          broadcast,
          port: wakePort,
          relay: 'opl-fleet-bridge',
        });
        return;
      }

      sendJson(res, 404, { ok: false, error: 'not_found' });
    } catch (err) {
      if (!res.headersSent) {
        sendJson(res, 500, {
          ok: false,
          error: err instanceof Error ? err.message : 'wol_relay_error',
        });
      } else {
        res.destroy();
      }
    }
  });

  server.on('connection', (socket) => {
    sockets.add(socket);
    socket.once('close', () => sockets.delete(socket));
  });

  try {
    await new Promise<void>((resolve, reject) => {
      const onError = (err: Error) => {
        server.off('listening', onListening);
        reject(err);
      };
      const onListening = () => {
        server.off('error', onError);
        resolve();
      };
      server.once('error', onError);
      server.once('listening', onListening);
      server.listen(port, bindHost);
    });
  } catch (err) {
    process.stderr.write(
      `[opl-wol-relay] failed to listen on ${bindHost}:${port}: ${err instanceof Error ? err.message : String(err)}\n`,
    );
    try {
      server.close();
    } catch {
      // ignore
    }
    return null;
  }

  const addr = server.address();
  const actualPort = addr && typeof addr === 'object' ? addr.port : port;
  return {
    site,
    bindHost,
    port: actualPort,
    stop: async () => {
      for (const socket of sockets) {
        try {
          socket.destroy();
        } catch {
          // ignore
        }
      }
      sockets.clear();
      await new Promise<void>((resolve) => server.close(() => resolve()));
    },
  };
}
