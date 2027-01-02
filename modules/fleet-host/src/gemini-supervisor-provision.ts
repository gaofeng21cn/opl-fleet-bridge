import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const DEFAULT_REPO_DIR = path.resolve(__dirname, '..');
const MANAGED_MARKER_FILE = '.opl-managed-plugin.json';

export interface GeminiSupervisorProvisionResult {
  installed: boolean;
  plugin_dir: string;
  version: string;
  files_updated: number;
  ax_dispatcher_ready: boolean;
}

export interface GeminiSupervisorProvisionOptions {
  repoDir?: string;
  stateRoot?: string;
  geminiInstalled?: boolean;
  sourcePluginDir?: string;
}

function readDispatcherReady(homeDir: string): boolean {
  const statePath = path.join(
    homeDir,
    '.local',
    'state',
    'opl-fleet',
    'host',
    'gemini-dispatcher-state.json',
  );
  try {
    if (!fs.existsSync(statePath)) return false;
    const parsed = JSON.parse(fs.readFileSync(statePath, 'utf8')) as {
      is_running?: boolean;
      accessibility_trusted?: boolean;
    };
    return parsed.is_running === true && parsed.accessibility_trusted === true;
  } catch {
    return false;
  }
}

function listFilesRelative(rootDir: string, prefix = ''): string[] {
  const entries = fs.readdirSync(rootDir, { withFileTypes: true });
  const results: string[] = [];
  for (const entry of entries) {
    const rel = prefix ? path.join(prefix, entry.name) : entry.name;
    const full = path.join(rootDir, entry.name);
    if (entry.isDirectory()) {
      results.push(...listFilesRelative(full, rel));
    } else if (entry.isFile()) {
      results.push(rel);
    }
  }
  return results.sort();
}

function atomicCopyFile(srcPath: string, dstPath: string, mode: number): void {
  fs.mkdirSync(path.dirname(dstPath), { recursive: true, mode: 0o755 });
  const tmpPath = `${dstPath}.tmp.${process.pid}`;
  fs.copyFileSync(srcPath, tmpPath);
  fs.chmodSync(tmpPath, mode);
  fs.renameSync(tmpPath, dstPath);
}

/**
 * Installs/updates the bundled `gemini-supervisor` Antigravity plugin into
 * `~/.gemini/config/plugins/gemini-supervisor/` without ever modifying
 * `~/.gemini/config/config.json`. Respects user-owned overrides when the
 * target directory exists without our `.opl-managed-plugin.json` marker.
 */
export function provisionGeminiSupervisorPlugin(
  homeDir: string = process.env.OPL_USER_HOME || os.homedir(),
  options: GeminiSupervisorProvisionOptions = {},
): GeminiSupervisorProvisionResult {
  const repoDir = options.repoDir || DEFAULT_REPO_DIR;
  const sourceDir = options.sourcePluginDir || path.join(repoDir, 'plugins', 'gemini-supervisor');
  const pluginDir = path.join(homeDir, '.gemini', 'config', 'plugins', 'gemini-supervisor');
  const axDispatcherReady = readDispatcherReady(homeDir);

  if (options.geminiInstalled === false || !fs.existsSync(sourceDir)) {
    return {
      installed: fs.existsSync(path.join(pluginDir, 'plugin.json')),
      plugin_dir: pluginDir,
      version: '',
      files_updated: 0,
      ax_dispatcher_ready: axDispatcherReady,
    };
  }

  let version = '0.0.0';
  try {
    const manifest = JSON.parse(fs.readFileSync(path.join(sourceDir, 'plugin.json'), 'utf8')) as {
      version?: unknown;
    };
    if (typeof manifest.version === 'string' && manifest.version.trim()) {
      version = manifest.version.trim();
    }
  } catch {
    return {
      installed: false,
      plugin_dir: pluginDir,
      version,
      files_updated: 0,
      ax_dispatcher_ready: axDispatcherReady,
    };
  }

  const markerPath = path.join(pluginDir, MANAGED_MARKER_FILE);
  if (fs.existsSync(pluginDir) && !fs.existsSync(markerPath)) {
    // Respect a manually managed/user-authored plugin directory with the same name.
    return {
      installed: fs.existsSync(path.join(pluginDir, 'plugin.json')),
      plugin_dir: pluginDir,
      version,
      files_updated: 0,
      ax_dispatcher_ready: axDispatcherReady,
    };
  }

  fs.mkdirSync(pluginDir, { recursive: true, mode: 0o755 });
  const relFiles = listFilesRelative(sourceDir);
  let filesUpdated = 0;

  for (const rel of relFiles) {
    const src = path.join(sourceDir, rel);
    const dst = path.join(pluginDir, rel);
    const srcBuf = fs.readFileSync(src);
    const mode = rel.endsWith('.mjs') ? 0o755 : 0o644;
    let needsWrite = true;
    if (fs.existsSync(dst)) {
      try {
        const dstBuf = fs.readFileSync(dst);
        const dstMode = fs.statSync(dst).mode & 0o777;
        if (srcBuf.equals(dstBuf) && dstMode === mode) {
          needsWrite = false;
        }
      } catch {
        needsWrite = true;
      }
    }
    if (needsWrite) {
      atomicCopyFile(src, dst, mode);
      filesUpdated += 1;
    }
  }

  const markerPayload = `${JSON.stringify({ managed_by: 'opl-fleet-bridge', version, files: relFiles }, null, 2)}\n`;
  let updateMarker = true;
  if (fs.existsSync(markerPath)) {
    try {
      if (fs.readFileSync(markerPath, 'utf8') === markerPayload) {
        updateMarker = false;
      }
    } catch {
      updateMarker = true;
    }
  }
  if (updateMarker) {
    const tmpMarker = `${markerPath}.tmp.${process.pid}`;
    fs.writeFileSync(tmpMarker, markerPayload, { mode: 0o644 });
    fs.renameSync(tmpMarker, markerPath);
  }

  return {
    installed: fs.existsSync(path.join(pluginDir, 'plugin.json')),
    plugin_dir: pluginDir,
    version,
    files_updated: filesUpdated,
    ax_dispatcher_ready: axDispatcherReady,
  };
}
