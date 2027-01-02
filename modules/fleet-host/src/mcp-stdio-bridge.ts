import fs from 'node:fs';
import readline from 'node:readline';
import { fileURLToPath } from 'node:url';

export type JsonRpcFields = Record<string, unknown>;

export const SUPPORTED_MCP_PROTOCOLS = ['2024-11-05', '2025-03-26', '2025-06-18', '2025-11-25'];

export function readPackageVersion(metaUrl: string, fallback = '1.0.18'): string {
  try {
    const pkg = JSON.parse(fs.readFileSync(new URL('../package.json', metaUrl), 'utf8')) as {
      version?: unknown;
    };
    return typeof pkg.version === 'string' && pkg.version.trim() ? pkg.version.trim() : fallback;
  } catch {
    return fallback;
  }
}

export function isExecutedDirectly(metaUrl: string): boolean {
  if (!process.argv[1]) return false;
  try {
    return fs.realpathSync(process.argv[1]) === fs.realpathSync(fileURLToPath(metaUrl));
  } catch {
    return false;
  }
}

export function normalizeCarrierName(raw: unknown): string | undefined {
  if (typeof raw !== 'string' || !raw.trim()) return undefined;
  const lower = raw.trim().toLowerCase();
  if (lower.includes('codex')) return 'codex';
  if (lower.includes('antigravity') || lower === 'agy') return 'antigravity';
  if (lower.includes('gemini')) return 'gemini';
  if (lower.includes('claude')) return 'claude';
  if (lower.includes('opl') || lower.includes('studio')) return 'opl-app';
  return lower.replace(/[^a-z0-9._-]/g, '-').slice(0, 32) || undefined;
}

export function negotiateProtocolVersion(raw: unknown): string {
  const proto = String(raw ?? '');
  return SUPPORTED_MCP_PROTOCOLS.includes(proto) ? proto : '2024-11-05';
}

export function sendJsonRpc(
  id: unknown,
  result: unknown,
  error?: { code: number; message: string },
): void {
  process.stdout.write(
    `${JSON.stringify({ jsonrpc: '2.0', id, ...(error ? { error } : { result }) })}\n`,
  );
}

export function startMcpStdioLoop(handler: (line: string) => Promise<void> | void): readline.Interface {
  const reader = readline.createInterface({
    input: process.stdin,
    terminal: false,
    crlfDelay: Infinity,
  });
  reader.on('line', (line) => {
    if (line.trim()) void handler(line);
  });
  return reader;
}
