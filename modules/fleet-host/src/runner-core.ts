import fs from 'node:fs';
import path from 'node:path';
import { getBackendStatusList } from './backends.ts';
import type { JobManager } from './job-store.ts';

export interface RunnerToolOptions {
  allowedRoots?: string[];
}

export type RunnerToolArgs = Record<string, unknown>;

function parseAllowedRoots(raw: string | undefined = process.env.OPL_DAEMON_ALLOWED_ROOTS): string[] {
  if (!raw || typeof raw !== 'string') return [];
  return raw
    .split(':')
    .map((entry) => entry.trim())
    .filter(Boolean)
    .map((entry) => {
      try {
        return fs.realpathSync(entry);
      } catch {
        return path.resolve(entry);
      }
    });
}

export function assertAllowedWorkdir(
  workdir: string | undefined,
  allowedRoots: string[] = parseAllowedRoots(),
): void {
  if (!workdir || allowedRoots.length === 0) return;
  let resolved: string;
  try {
    resolved = fs.realpathSync(workdir);
  } catch {
    resolved = path.resolve(workdir);
  }
  const ok = allowedRoots.some(
    (root) => resolved === root || resolved.startsWith(`${root}${path.sep}`),
  );
  if (!ok) {
    throw new Error(
      `workdir "${workdir}" is outside allowed daemon roots (${allowedRoots.join(', ')}). Update OPL_DAEMON_ALLOWED_ROOTS to permit it.`,
    );
  }
}

export async function executeRunnerTool(
  jobManager: JobManager,
  name: string,
  args: RunnerToolArgs = {},
  { allowedRoots }: RunnerToolOptions = {},
): Promise<unknown> {
  const roots = allowedRoots ?? parseAllowedRoots();
  switch (name) {
    case 'list_backends':
      return { backends: getBackendStatusList() };
    case 'start_agent_job':
      assertAllowedWorkdir(args.workdir as string | undefined, roots);
      return jobManager.startJob({
        backend: args.backend as string,
        workdir: args.workdir as string,
        prompt: args.prompt as string,
        sandbox: args.sandbox as string | undefined,
        model: args.model as string | undefined,
        reasoningEffort: args.reasoning_effort as string | undefined,
        threadId: args.thread_id as string | undefined,
        profile: args.profile as string | undefined,
        timeoutSec: args.timeout_sec as number | undefined,
        autoArchive: typeof args.auto_archive === 'boolean' ? args.auto_archive : undefined,
      });
    case 'get_job_status':
      return jobManager.getJobStatus(
        args.job_id as string,
        (args.tail_lines as number | undefined) ?? 30,
      );
    case 'get_job_output':
      return jobManager.getJobOutput(args.job_id as string, {
        tailLines: (args.tail_lines as number | undefined) ?? 200,
        includeGitDiff: Boolean(args.include_git_diff),
      });
    case 'list_jobs':
      return { jobs: jobManager.listJobs((args.limit as number | undefined) ?? 20) };
    case 'cancel_job':
      return jobManager.cancelJob(args.job_id as string);
    case 'codex_list_threads':
      return jobManager.listCodexThreads({
        cwd: args.cwd as string | undefined,
        searchTerm: args.search as string | undefined,
        archived: args.archived as boolean | undefined,
        limit: (args.limit as number | undefined) ?? 20,
        cursor: args.cursor as string | undefined,
        sortKey: args.sort_key as string | undefined,
        sortDirection: args.sort_direction as string | undefined,
        includeLoaded: (args.include_loaded as boolean | undefined) ?? true,
      });
    case 'codex_read_thread':
      return jobManager.readCodexThread(args.thread_id as string, {
        includeTurns: (args.include_turns as boolean | undefined) ?? true,
        maxTurns: (args.max_turns as number | undefined) ?? 10,
        maxCharsPerItem: (args.max_chars_per_item as number | undefined) ?? 2000,
      });
    case 'codex_steer_thread':
      return jobManager.steerCodexThread(args.thread_id as string, {
        prompt: args.prompt as string,
        expectedTurnId: args.expected_turn_id as string | undefined,
      });
    case 'codex_interrupt_thread':
      return jobManager.interruptCodexThread(args.thread_id as string, {
        turnId: args.turn_id as string | undefined,
      });
    case 'codex_manage_thread':
      if (args.action === 'fork' && typeof args.cwd === 'string') {
        assertAllowedWorkdir(args.cwd, roots);
      }
      return jobManager.manageCodexThread(args.action as string, args.thread_id as string, {
        name: args.name as string | undefined,
        cwd: args.cwd as string | undefined,
        model: args.model as string | undefined,
        sandbox: args.sandbox as string | undefined,
        lastTurnId: args.last_turn_id as string | undefined,
        beforeTurnId: args.before_turn_id as string | undefined,
      });
    default:
      throw new Error(`Unknown tool: ${name}`);
  }
}
