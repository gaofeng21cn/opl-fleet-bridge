import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {
  loadCompanionConfig,
  resolveBackendGatewayOverrides,
} from './gateway-env.ts';
import type { CustomBackendConfig } from './gateway-env.ts';

const REAL_HOME = process.env.OPL_USER_HOME || os.homedir();
const CUSTOM_BACKEND_ID_RE = /^[a-z0-9][a-z0-9_-]{0,39}$/i;

export type BuiltinBackendId = 'codex' | 'claude' | 'agy' | 'dsh';
export type BackendId = BuiltinBackendId | 'mock' | string;

export interface BackendCommandParams {
  workdir: string;
  prompt: string;
  sandbox?: string;
  model?: string;
  reasoningEffort?: string;
  profile?: string;
  extraArgs?: string[];
}

export interface BuildCommandInput extends BackendCommandParams {
  binary: string;
}

export interface ResolvedBackendCommand {
  binary: string;
  args: string[];
  cwd: string;
  stdin?: string;
  env?: Record<string, string>;
}

export interface BackendDefinition {
  id: string;
  label: string;
  envVar: string;
  binaryName: string;
  description: string;
  custom?: boolean;
  optional?: boolean;
  buildCommand(input: BuildCommandInput): ResolvedBackendCommand;
}

export interface BackendStatus {
  id: string;
  label: string;
  description: string;
  available: boolean;
  binary_path: string | null;
  env_override: string;
  custom?: boolean;
  optional?: boolean;
}

function expandHome(targetPath: string): string {
  if (targetPath === '~') return REAL_HOME;
  if (targetPath.startsWith('~/')) return path.join(REAL_HOME, targetPath.slice(2));
  return targetPath;
}

function candidatePathsFor(name: string, extraCandidates: string[] = []): string[] {
  const expanded = expandHome(name);
  if (path.isAbsolute(expanded) || expanded.includes('/')) {
    return [path.resolve(expanded), ...extraCandidates];
  }

  const homes = new Set([REAL_HOME, os.homedir()].filter(Boolean));
  const candidates: string[] = [];

  for (const h of homes) {
    candidates.push(
      path.join(h, '.local', 'bin', name),
      path.join(h, '.npm-global', 'bin', name),
      path.join(h, '.volta', 'bin', name),
      path.join(h, '.asdf', 'shims', name),
      path.join(h, 'bin', name),
    );
  }

  candidates.push(
    `/opt/homebrew/bin/${name}`,
    `/usr/local/bin/${name}`,
    ...extraCandidates,
  );

  const pathDirs = (process.env.PATH || '').split(':').filter(Boolean);
  for (const dir of pathDirs) {
    candidates.push(path.join(dir, name));
  }

  return [...new Set(candidates)];
}

function isExecutable(filePath: string): boolean {
  try {
    fs.accessSync(filePath, fs.constants.X_OK);
    const stat = fs.statSync(filePath);
    return stat.isFile();
  } catch {
    return false;
  }
}

export function resolveExecutable(
  envVar: string,
  name: string,
  extraCandidates: string[] = [],
): string | null {
  const fromEnv = envVar ? process.env[envVar] : undefined;
  if (fromEnv) {
    const expandedEnv = expandHome(fromEnv);
    if (isExecutable(expandedEnv)) {
      return expandedEnv;
    }
  }

  for (const candidate of candidatePathsFor(name, extraCandidates)) {
    if (isExecutable(candidate)) {
      return candidate;
    }
  }
  return null;
}

export const BACKENDS: Record<BuiltinBackendId, BackendDefinition> = {
  codex: {
    id: 'codex',
    label: 'OpenAI Codex (codex app-server)',
    envVar: 'CODEX_BIN',
    binaryName: 'codex',
    description:
      'Persistent Codex thread automation via `codex app-server` (visible in Codex Desktop; supports resuming `codex://threads/<id>` and `reasoning_effort`). Set OPL_CODEX_MODE=exec to fall back to `codex exec`.',
    buildCommand({ binary, prompt, workdir, sandbox, model, reasoningEffort, extraArgs }) {
      const effectiveSandbox = sandbox || 'workspace-write';
      const args = ['exec', '--cd', workdir, '--sandbox', effectiveSandbox];
      if (model) {
        args.push('--model', model);
      }
      if (reasoningEffort) {
        args.push('-c', `model_reasoning_effort="${reasoningEffort}"`);
      }
      if (Array.isArray(extraArgs) && extraArgs.length > 0) {
        args.push(...extraArgs);
      }
      args.push(prompt);
      return { binary, args, cwd: workdir };
    },
  },
  claude: {
    id: 'claude',
    label: 'Claude Code CLI (claude -p)',
    envVar: 'CLAUDE_BIN',
    binaryName: 'claude',
    description:
      'Non-interactive coding & analysis via Claude Code (`claude -p`). Inherits local Claude auth and config by default.',
    buildCommand({ binary, prompt, workdir, model, extraArgs }) {
      const args = ['-p', prompt, '--output-format', 'text'];
      if (model) {
        args.push('--model', model);
      }
      if (Array.isArray(extraArgs) && extraArgs.length > 0) {
        args.push(...extraArgs);
      }
      return { binary, args, cwd: workdir };
    },
  },
  agy: {
    id: 'agy',
    label: 'Antigravity CLI (agy)',
    envVar: 'AGY_BIN',
    binaryName: 'agy',
    description: 'Non-interactive engineering runner via Antigravity CLI (`agy`).',
    buildCommand({ binary, prompt, workdir, model, extraArgs }) {
      const args = [`--print=${prompt}`, '--output-format', 'text'];
      if (model) {
        args.push('--model', model);
      }
      if (Array.isArray(extraArgs) && extraArgs.length > 0) {
        args.push(...extraArgs);
      }
      return { binary, args, cwd: workdir };
    },
  },
  dsh: {
    id: 'dsh',
    label: 'DeepSeek Harness CLI (dsh --profile headless)',
    envVar: 'DSH_BIN',
    binaryName: 'dsh',
    optional: true,
    description:
      'Optional DeepSeek Harness CLI runner via `dsh --profile <profile> -` (defaults to `headless`, override via `profile` or `OPL_DSH_AGENT_PROFILE`).',
    buildCommand({ binary, prompt, workdir, profile, extraArgs }) {
      const targetProfile = profile || process.env.OPL_DSH_AGENT_PROFILE || 'headless';
      const args = ['--profile', targetProfile];
      if (Array.isArray(extraArgs) && extraArgs.length > 0) {
        args.push(...extraArgs);
      }
      args.push('-');
      return { binary, args, cwd: workdir, stdin: prompt };
    },
  },
};

function defaultEnvVarForCustomBackend(id: string): string {
  return `OPL_BACKEND_${id.toUpperCase().replace(/[^A-Z0-9]/g, '_')}_BIN`;
}

function buildCustomCommand(
  cfg: CustomBackendConfig,
  input: BuildCommandInput,
): ResolvedBackendCommand {
  const promptVia = cfg.prompt_via === 'stdin' ? 'stdin' : 'arg';
  const rawTemplate = Array.isArray(cfg.args)
    ? cfg.args.filter((item): item is string => typeof item === 'string')
    : promptVia === 'stdin'
      ? []
      : ['{{prompt}}'];

  let usedModelPlaceholder = false;
  let usedProfilePlaceholder = false;
  const args: string[] = [];

  for (const token of rawTemplate) {
    if (token.includes('{{model}}')) {
      usedModelPlaceholder = true;
      if (!input.model && token.trim() === '{{model}}') {
        continue;
      }
    }
    if (token.includes('{{profile}}')) {
      usedProfilePlaceholder = true;
      if (!input.profile && token.trim() === '{{profile}}') {
        continue;
      }
    }
    const expanded = token
      .replaceAll('{{prompt}}', input.prompt)
      .replaceAll('{{workdir}}', input.workdir)
      .replaceAll('{{model}}', input.model || '')
      .replaceAll('{{profile}}', input.profile || '')
      .replaceAll('{{sandbox}}', input.sandbox || '');
    args.push(expanded);
  }

  if (cfg.model_flag && input.model && !usedModelPlaceholder) {
    args.push(cfg.model_flag, input.model);
  }
  if (cfg.profile_flag && input.profile && !usedProfilePlaceholder) {
    args.push(cfg.profile_flag, input.profile);
  }
  if (Array.isArray(input.extraArgs) && input.extraArgs.length > 0) {
    args.push(...input.extraArgs);
  }

  return promptVia === 'stdin'
    ? { binary: input.binary, args, cwd: input.workdir, stdin: input.prompt }
    : { binary: input.binary, args, cwd: input.workdir };
}

function resolveConfiguredRegistry(): Map<string, BackendDefinition> {
  const registry = new Map<string, BackendDefinition>();
  for (const def of Object.values(BACKENDS)) {
    registry.set(def.id, def);
  }

  const cfgBackends = loadCompanionConfig().backends;
  if (!cfgBackends || typeof cfgBackends !== 'object') {
    return registry;
  }

  for (const [id, rawDef] of Object.entries(cfgBackends)) {
    if (!CUSTOM_BACKEND_ID_RE.test(id) || id === 'mock') continue;
    if (!rawDef || typeof rawDef !== 'object') continue;

    const existing = registry.get(id);
    if (existing) {
      const overrideBinary =
        typeof rawDef.binary === 'string' && rawDef.binary.trim()
          ? rawDef.binary.trim()
          : existing.binaryName;
      const overrideLabel =
        typeof rawDef.label === 'string' && rawDef.label.trim()
          ? rawDef.label.trim()
          : existing.label;
      const overrideDesc =
        typeof rawDef.description === 'string' && rawDef.description.trim()
          ? rawDef.description.trim()
          : existing.description;
      const overrideEnvVar =
        typeof rawDef.env_var === 'string' && rawDef.env_var.trim()
          ? rawDef.env_var.trim()
          : existing.envVar;

      registry.set(id, {
        ...existing,
        label: overrideLabel,
        description: overrideDesc,
        binaryName: overrideBinary,
        envVar: overrideEnvVar,
      });
      continue;
    }

    const binaryName = typeof rawDef.binary === 'string' ? rawDef.binary.trim() : '';
    if (!binaryName) continue;

    registry.set(id, {
      id,
      label:
        typeof rawDef.label === 'string' && rawDef.label.trim()
          ? rawDef.label.trim()
          : `Custom CLI (${id})`,
      envVar:
        typeof rawDef.env_var === 'string' && rawDef.env_var.trim()
          ? rawDef.env_var.trim()
          : defaultEnvVarForCustomBackend(id),
      binaryName,
      description:
        typeof rawDef.description === 'string' && rawDef.description.trim()
          ? rawDef.description.trim()
          : `Custom CLI runner (${binaryName})`,
      custom: true,
      buildCommand: (input) => buildCustomCommand(rawDef, input),
    });
  }

  return registry;
}

export function getRegisteredBackendIds(): string[] {
  const ids = [...resolveConfiguredRegistry().keys()];
  if (process.env.OPL_BRIDGE_ENABLE_MOCK === '1') {
    ids.push('mock');
  }
  return ids;
}

export function getBackendStatusList(): BackendStatus[] {
  const registry = resolveConfiguredRegistry();
  const list: BackendStatus[] = [...registry.values()].map((b) => {
    const resolved = resolveExecutable(b.envVar, b.binaryName);
    return {
      id: b.id,
      label: b.label,
      description: b.description,
      available: Boolean(resolved),
      binary_path: resolved,
      env_override: b.envVar,
      ...(b.custom ? { custom: true } : {}),
      ...(b.optional ? { optional: true } : {}),
    };
  });

  if (process.env.OPL_BRIDGE_ENABLE_MOCK === '1') {
    list.push({
      id: 'mock',
      label: 'Mock Test Backend',
      description: 'Internal test backend enabled via OPL_BRIDGE_ENABLE_MOCK=1.',
      available: true,
      binary_path: process.execPath,
      env_override: 'OPL_BRIDGE_ENABLE_MOCK',
    });
  }

  return list;
}

export function resolveBackendCommand(
  backendId: string,
  params: BackendCommandParams,
): ResolvedBackendCommand {
  if (backendId === 'mock' && process.env.OPL_BRIDGE_ENABLE_MOCK === '1') {
    const mode = params.prompt.startsWith('SLEEP:')
      ? Number(params.prompt.split(':')[1]) || 5
      : 0;
    let script: string;
    if (params.prompt.startsWith('FAIL_JSON:')) {
      script = `console.log(JSON.stringify({ ok: false, error_type: "RuntimeError", error: (process.env.MOCK_PROMPT || "").slice(10) })); process.exit(1);`;
    } else if (params.prompt.startsWith('FAIL_STDERR:')) {
      script = `console.error((process.env.MOCK_PROMPT || "").slice(12)); process.exit(1);`;
    } else if (mode > 0) {
      script = `console.log("mock started"); setTimeout(() => { console.log("mock done"); }, ${mode * 1000});`;
    } else {
      script = `console.log("mock echo: " + process.env.MOCK_PROMPT);`;
    }
    return {
      binary: process.execPath,
      args: ['-e', script],
      cwd: params.workdir,
      env: { MOCK_PROMPT: params.prompt },
    };
  }

  const registry = resolveConfiguredRegistry();
  const backend = registry.get(backendId);
  if (!backend) {
    throw new Error(
      `Unsupported backend "${backendId}". Supported: ${[...registry.keys()].join(', ')}`,
    );
  }

  const binary = resolveExecutable(backend.envVar, backend.binaryName);
  if (!binary) {
    throw new Error(
      `Backend "${backendId}" binary ("${backend.binaryName}") was not found. ` +
        `Install it or set ${backend.envVar} to its absolute path.`,
    );
  }

  const gateway = resolveBackendGatewayOverrides(backendId);
  const mergedExtraArgs = [
    ...(gateway.extraArgs || []),
    ...(Array.isArray(params.extraArgs) ? params.extraArgs : []),
  ];
  const cmd = backend.buildCommand({
    binary,
    ...params,
    extraArgs: mergedExtraArgs,
  });
  return {
    ...cmd,
    env: {
      ...(gateway.env || {}),
      ...(cmd.env || {}),
    },
  };
}
