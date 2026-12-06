#!/usr/bin/env node
import fs from 'node:fs';
import path from 'node:path';
import { resolveExecutable } from '../src/backends.ts';
import { resolveBackendGatewayOverrides } from '../src/gateway-env.ts';
import {
  CodexAppServerClient,
  formatThreadUri,
  normalizeThreadId,
} from '../src/codex-app-server.ts';

interface CliOptions {
  thread: string | null;
  cwd: string;
  model: string | null;
  effort: string | null;
  sandbox: string;
  message: string | null;
  messageFile: string | null;
  wait: boolean;
}

function parseArgs(argv: string[]): CliOptions {
  const opts: CliOptions = {
    thread: null,
    cwd: process.cwd(),
    model: null,
    effort: null,
    sandbox: 'read-only',
    message: null,
    messageFile: null,
    wait: true,
  };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--thread' && argv[i + 1]) opts.thread = argv[++i];
    else if (arg === '--cwd' && argv[i + 1]) opts.cwd = argv[++i];
    else if (arg === '--model' && argv[i + 1]) opts.model = argv[++i];
    else if (arg === '--effort' && argv[i + 1]) opts.effort = argv[++i];
    else if (arg === '--sandbox' && argv[i + 1]) opts.sandbox = argv[++i];
    else if (arg === '--message' && argv[i + 1]) opts.message = argv[++i];
    else if (arg === '--message-file' && argv[i + 1]) opts.messageFile = argv[++i];
    else if (arg === '--no-wait') opts.wait = false;
  }
  return opts;
}

async function main(): Promise<void> {
  const opts = parseArgs(process.argv.slice(2));
  const prompt = opts.messageFile
    ? fs.readFileSync(path.resolve(opts.messageFile), 'utf8').trim()
    : (opts.message || '').trim();

  if (!prompt) {
    console.error(
      'Usage: codex-thread-sync.ts --thread <id|codex://threads/id> --cwd <dir> (--message <text> | --message-file <path>)',
    );
    process.exit(2);
  }

  const binary = resolveExecutable('CODEX_BIN', 'codex');
  if (!binary) {
    console.error('Error: codex executable not found. Set CODEX_BIN or install codex.');
    process.exit(1);
  }

  const gateway = resolveBackendGatewayOverrides('codex');
  const env: NodeJS.ProcessEnv = {
    ...process.env,
    PATH: `/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:${process.env.PATH || ''}`,
    ...gateway.env,
  };
  const extraArgs = process.env.CODEX_APP_SERVER_ARGS
    ? process.env.CODEX_APP_SERVER_ARGS.split(' ').filter(Boolean)
    : ['app-server'];

  const client = new CodexAppServerClient({
    binary,
    args: extraArgs,
    cwd: path.resolve(opts.cwd),
    env,
  });

  try {
    const run = await client.runTurn({
      workdir: path.resolve(opts.cwd),
      prompt,
      threadId: normalizeThreadId(opts.thread),
      model: opts.model || undefined,
      reasoningEffort: opts.effort || undefined,
      sandbox: opts.sandbox,
      onLog: (chunk) => process.stderr.write(chunk),
    });

    if (!opts.wait) {
      console.log(
        JSON.stringify(
          {
            thread_id: run.threadId,
            thread_uri: formatThreadUri(run.threadId),
            turn_id: run.turnId,
            status: 'submitted',
          },
          null,
          2,
        ),
      );
      return;
    }

    const result = await run.completion;
    console.log(
      JSON.stringify(
        {
          thread_id: result.threadId,
          thread_uri: result.threadUri,
          turn_id: result.turnId,
          status: result.status,
          final_message: result.finalMessage,
        },
        null,
        2,
      ),
    );
  } finally {
    await client.close();
  }
}

main().catch((err: unknown) => {
  console.error(err instanceof Error ? err.message : String(err));
  process.exit(1);
});
