import { execFile } from "node:child_process";
import { promisify } from "node:util";

const run = promisify(execFile);
let cached: { at: number; env: Record<string, string> } | undefined;

function clean(value: string) {
  return value.trim().replace(/^"|"$/g, "");
}

function parseList(output: string): string[] {
  const match = /ExceptionsList\s*:\s*\(([\s\S]*?)\)/m.exec(output);
  const values = match
    ? match[1]!.split(/[,\n]/)
    : output.match(/ExceptionsList\s*:\s*<array>[\s\S]*?\n([\s\S]*?)\n\s*\}/m)?.[1]?.split("\n") ?? [];
  return values.map(value => clean(value.replace(/^\s*\d+\s*:\s*/, ""))).filter(Boolean).map(value => value === "*.local" ? ".local" : value);
}

/** Parse `scutil --proxy` into environment variables. */
export function parseScutilProxy(output: string): Record<string, string> {
  const values: Record<string, string> = {};
  for (const line of output.split("\n")) {
    const match = /^\s*([A-Za-z]+)\s*:\s*(.*?)\s*$/.exec(line);
    if (match) values[match[1]!] = clean(match[2]!);
  }
  const env: Record<string, string> = {};
  const add = (upper: string, lower: string, scheme: string, enabled: string, host: string, port: string) => {
    if (values[enabled] !== "1" || !values[host]) return;
    const address = `${scheme}://${values[host]}${values[port] ? ":" + values[port] : ""}`;
    env[upper] = address;
    env[lower] = address;
  };
  add("HTTP_PROXY", "http_proxy", "http", "HTTPEnable", "HTTPProxy", "HTTPPort");
  add("HTTPS_PROXY", "https_proxy", "http", "HTTPSEnable", "HTTPSProxy", "HTTPSPort");
  add("ALL_PROXY", "all_proxy", "socks5", "SOCKSEnable", "SOCKSProxy", "SOCKSPort");
  const noProxy = new Set(["127.0.0.1", "localhost", "::1", ...parseList(output)]);
  env.NO_PROXY = [...noProxy].join(",");
  env.no_proxy = env.NO_PROXY;
  return env;
}

export async function resolveMacProxyEnv(baseEnv: NodeJS.ProcessEnv = process.env): Promise<NodeJS.ProcessEnv> {
  const merged = { ...baseEnv };
  if (process.platform !== "darwin" || baseEnv.OPL_LINK_DISABLE_SCUTIL_PROXY === "1") return merged;
  const now = Date.now();
  if (!cached || now - cached.at >= 5000) {
    const output = await run("/usr/sbin/scutil", ["--proxy"], { timeout: 1500, maxBuffer: 64 * 1024 }).then(value => value.stdout).catch(() => "");
    cached = { at: now, env: parseScutilProxy(String(output)) };
  }
  for (const [key, value] of Object.entries(cached.env)) if (merged[key] === undefined) merged[key] = value;
  return merged;
}

