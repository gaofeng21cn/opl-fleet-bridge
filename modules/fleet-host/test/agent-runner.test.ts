import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import readline from 'node:readline';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { startAgentDaemon } from '../src/agent-daemon.ts';
import { CodexAppServerClient } from '../src/codex-app-server.ts';
import { requestDaemon } from '../src/daemon-client.ts';

interface JsonRpcMessage {
  id?: number;
  result?: any;
  error?: any;
}

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_DIR = path.resolve(__dirname, '..');
const LAUNCHER = path.join(REPO_DIR, 'bin', 'agent-runner-mcp.sh');

function startMcpClient(extraEnv: Record<string, string> = {}) {
  const child = spawn('/bin/sh', ['-c', `"${LAUNCHER}"`], {
    env: {
      PATH: '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin',
      HOME: process.env.HOME || '/tmp',
      OPL_BRIDGE_ENABLE_MOCK: '1',
      ...extraEnv,
    },
    stdio: ['pipe', 'pipe', 'pipe'],
  });

  const pending = new Map<number, { resolve: (msg: JsonRpcMessage) => void }>();
  let nextId = 1;
  const rl = readline.createInterface({ input: child.stdout });

  rl.on('line', (line) => {
    if (!line.trim()) return;
    const msg = JSON.parse(line) as JsonRpcMessage;
    if (msg.id && pending.has(msg.id)) {
      const { resolve } = pending.get(msg.id)!;
      pending.delete(msg.id);
      resolve(msg);
    }
  });

  function call(method: string, params: Record<string, unknown> = {}): Promise<JsonRpcMessage> {
    const id = nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        pending.delete(id);
        reject(new Error(`Timeout waiting for response to ${method}`));
      }, 5000);
      pending.set(id, {
        resolve: (msg) => {
          clearTimeout(timer);
          resolve(msg);
        },
      });
      child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id, method, params })}\n`);
    });
  }

  async function close(): Promise<void> {
    rl.close();
    child.stdin.end();
    child.kill('SIGTERM');
    await new Promise((r) => setTimeout(r, 50));
  }

  return { call, close };
}

function createMockCodexAppServerScript(dir: string, spawnLogPath: string): string {
  const scriptPath = path.join(dir, 'mock-codex-app-server.mjs');
  const source = `#!/usr/bin/env node
import fs from 'node:fs';
import readline from 'node:readline';

fs.appendFileSync(${JSON.stringify(spawnLogPath)}, String(process.pid) + '\\n');

const rl = readline.createInterface({ input: process.stdin });
const send = (obj) => process.stdout.write(JSON.stringify(obj) + '\\n');
let threadSeq = 0;
let turnSeq = 0;

const externalThreadId = '01a22efd-40c6-73f1-82db-bf107a76cf4d';
const threads = new Map([
  [
    externalThreadId,
    {
      id: externalThreadId,
      name: 'API Gateway Refactor',
      preview: 'Implement unified gateway routing',
      cwd: '/tmp/demo-worktree',
      status: { type: 'active', activeFlags: [] },
      model: 'o4-mini',
      reasoningEffort: 'xhigh',
      source: 'vscode',
      ephemeral: false,
      archived: false,
      gitInfo: { branch: 'refactor/gateway' },
      createdAt: 1796000000,
      updatedAt: 1796000500,
      turns: [
        {
          id: 'turn_ext_1',
          status: 'completed',
          startedAt: 1796000100,
          completedAt: 1796000200,
          durationMs: 100000,
          items: [
            { id: 'item_1', type: 'userMessage', content: [{ type: 'text', text: 'Start egress v3' }] },
            { id: 'item_2', type: 'agentMessage', phase: 'final_answer', text: 'Rewrote compiler.uc' },
          ],
        },
        {
          id: 'turn_ext_2',
          status: 'inProgress',
          startedAt: 1796000400,
          completedAt: null,
          durationMs: null,
          items: [
            { id: 'item_3', type: 'userMessage', content: [{ type: 'text', text: 'Run test suite' }] },
            { id: 'item_4', type: 'commandExecution', command: 'pytest', cwd: '/tmp/demo-worktree', status: 'inProgress', exitCode: null, aggregatedOutput: 'running...' },
          ],
        },
      ],
    },
  ],
]);
const loadedSet = new Set([externalThreadId]);

rl.on('line', (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  const p = msg.params || {};
  if (msg.method === 'initialize') {
    send({ id: msg.id, result: { serverInfo: { name: 'mock-codex-app-server' } } });
    return;
  }
  if (msg.method === 'thread/list') {
    const wantArchived = Boolean(p.archived);
    let list = [...threads.values()].filter((t) => Boolean(t.archived) === wantArchived);
    if (p.cwd) list = list.filter((t) => t.cwd === p.cwd);
    if (p.searchTerm) {
      const q = String(p.searchTerm).toLowerCase();
      list = list.filter((t) => String(t.name || '').toLowerCase().includes(q) || String(t.preview || '').toLowerCase().includes(q));
    }
    if (p.limit) list = list.slice(0, p.limit);
    send({ id: msg.id, result: { data: list.map(({ archived, ...rest }) => ({ ...rest, turns: [] })), nextCursor: null } });
    return;
  }
  if (msg.method === 'thread/loaded/list') {
    send({ id: msg.id, result: { data: [...loadedSet], nextCursor: null } });
    return;
  }
  if (msg.method === 'thread/read') {
    const t = threads.get(p.threadId);
    if (!t) {
      send({ id: msg.id, error: { code: -32000, message: 'thread not found: ' + p.threadId } });
      return;
    }
    const { archived, ...rest } = t;
    send({ id: msg.id, result: { thread: { ...rest, turns: p.includeTurns ? t.turns : [] } } });
    return;
  }
  if (msg.method === 'turn/steer') {
    const t = threads.get(p.threadId);
    const activeTurn = t?.turns?.find((turn) => turn.status === 'inProgress');
    if (!activeTurn || activeTurn.id !== p.expectedTurnId) {
      send({ id: msg.id, error: { code: -32000, message: 'expectedTurnId mismatch' } });
      return;
    }
    activeTurn.items.push({ id: 'item_steer_' + Date.now(), type: 'userMessage', content: p.input || [] });
    send({ id: msg.id, result: { turnId: activeTurn.id } });
    return;
  }
  if (msg.method === 'thread/name/set') {
    const t = threads.get(p.threadId);
    if (!t) {
      send({ id: msg.id, error: { code: -32000, message: 'thread not found' } });
      return;
    }
    t.name = p.name;
    send({ id: msg.id, result: {} });
    return;
  }
  if (msg.method === 'thread/archive') {
    const t = threads.get(p.threadId);
    if (t) t.archived = true;
    send({ id: msg.id, result: {} });
    return;
  }
  if (msg.method === 'thread/unarchive') {
    const t = threads.get(p.threadId);
    if (t) t.archived = false;
    send({ id: msg.id, result: {} });
    return;
  }
  if (msg.method === 'thread/fork') {
    const src = threads.get(p.threadId);
    if (!src) {
      send({ id: msg.id, error: { code: -32000, message: 'thread not found' } });
      return;
    }
    threadSeq += 1;
    const forkedId = '01a22fb0-0000-0000-0000-' + String(threadSeq).padStart(12, '0');
    const forked = {
      ...src,
      id: forkedId,
      cwd: p.cwd || src.cwd,
      model: p.model || src.model,
      forkedFromId: src.id,
      status: { type: 'idle' },
      turns: [],
    };
    threads.set(forkedId, forked);
    send({ id: msg.id, result: { thread: forked } });
    return;
  }
  if (msg.method === 'thread/unsubscribe') {
    loadedSet.delete(p.threadId);
    send({ id: msg.id, result: {} });
    return;
  }
  if (msg.method === 'thread/start') {
    threadSeq += 1;
    const tid = '01a22fa0-0000-0000-0000-' + String(threadSeq).padStart(12, '0');
    threads.set(tid, {
      id: tid,
      name: 'Mock job thread #' + threadSeq,
      preview: 'Mock job preview',
      cwd: msg.params.cwd || '/tmp/demo-worktree',
      status: { type: 'idle' },
      source: 'vscode',
      ephemeral: Boolean(msg.params.ephemeral),
      archived: false,
      createdAt: 1796001000 + threadSeq,
      updatedAt: 1796001000 + threadSeq,
      turns: [],
    });
    send({
      id: msg.id,
      result: {
        thread: {
          id: tid,
          ephemeral: msg.params.ephemeral,
        },
      },
    });
    return;
  }
  if (msg.method === 'thread/resume') {
    send({
      id: msg.id,
      result: {
        thread: { id: msg.params.threadId },
      },
    });
    return;
  }
  if (msg.method === 'turn/start') {
    turnSeq += 1;
    const turnId = 'turn_mock_' + turnSeq;
    const threadId = msg.params.threadId;
    send({ id: msg.id, result: { turn: { id: turnId } } });
    const text = msg.params.input?.[0]?.text || '';
    const effort = msg.params.effort || 'default';
    const model = msg.params.model || 'default';
    const delayMs = 30 + (turnSeq % 3) * 15;
    setTimeout(() => {
      send({
        method: 'item/agentMessage/delta',
        params: {
          threadId,
          turnId,
          delta: \`echo[\${model}/\${effort}/\${threadId}]: \${text}\\n\`,
        },
      });
      if (text === 'SIMULATE_FAIL') {
        send({
          method: 'turn/completed',
          params: {
            threadId,
            turn: { id: turnId, status: 'failed', error: { message: 'simulated failure' } },
          },
        });
        return;
      }
      send({
        method: 'turn/completed',
        params: {
          threadId,
          turn: { id: turnId, status: 'completed' },
        },
      });
    }, delayMs);
    return;
  }
  if (msg.method === 'turn/interrupt') {
    const t = threads.get(p.threadId);
    const targetTurn = t?.turns?.find((turn) => turn.id === p.turnId);
    if (targetTurn) {
      targetTurn.status = 'interrupted';
      t.status = { type: 'idle' };
    }
    send({ id: msg.id, result: {} });
  }
});
`;
  fs.writeFileSync(scriptPath, source, { mode: 0o755 });
  return scriptPath;
}

async function waitForJobDone(client: ReturnType<typeof startMcpClient>, jobId: string): Promise<any> {
  let statusData: any = null;
  for (let i = 0; i < 40; i++) {
    await new Promise((r) => setTimeout(r, 60));
    const resp = await client.call('tools/call', {
      name: 'get_job_status',
      arguments: { job_id: jobId },
    });
    statusData = JSON.parse(resp.result.content[0].text);
    if (statusData.status !== 'running') return statusData;
  }
  return statusData;
}

test('MCP server initializes, exposes non-destructive annotations, and runs async jobs', async () => {
  const stateDir = `/tmp/opl-bridge-test-${process.pid}-basic`;
  fs.rmSync(stateDir, { recursive: true, force: true });
  const client = startMcpClient({ OPL_BRIDGE_STATE_DIR: stateDir });
  try {
    const init = await client.call('initialize', {
      protocolVersion: '2024-11-05',
      capabilities: {},
      clientInfo: { name: 'test-client', version: '0.2.0' },
    });
    assert.equal(init.result.serverInfo.name, 'opl-agent-runner');

    const toolsResp = await client.call('tools/list');
    const tools: any[] = toolsResp.result.tools;
    assert.deepEqual(
      tools.map((t) => t.name),
      [
        'list_backends',
        'start_agent_job',
        'get_job_status',
        'get_job_output',
        'list_jobs',
        'cancel_job',
        'codex_list_threads',
        'codex_read_thread',
        'codex_steer_thread',
        'codex_interrupt_thread',
        'codex_manage_thread',
      ],
    );
    assert.equal(tools.find((t) => t.name === 'codex_list_threads').annotations.readOnlyHint, true);
    assert.equal(tools.find((t) => t.name === 'codex_read_thread').annotations.readOnlyHint, true);
    const startTool = tools.find((tool) => tool.name === 'start_agent_job');
    assert.equal(startTool.title, '派发一项中文任务');
    assert.match(startTool.inputSchema.properties.prompt.description, /简单、明确的中文/);
    assert.equal(startTool.annotations.destructiveHint, false);
    assert.ok(tools.every((tool) => tool.annotations?.destructiveHint === false));

    const startResp = await client.call('tools/call', {
      name: 'start_agent_job',
      arguments: {
        backend: 'mock',
        workdir: REPO_DIR,
        prompt: 'hello-from-gemini',
      },
    });
    const started = JSON.parse(startResp.result.content[0].text);
    assert.ok(started.id.startsWith('job_'));

    const statusData = await waitForJobDone(client, started.id);
    assert.equal(statusData.status, 'completed');
    assert.equal(statusData.exit_code, 0);
    assert.match(statusData.output_tail, /mock echo: hello-from-gemini/);

    const slowResp = await client.call('tools/call', {
      name: 'start_agent_job',
      arguments: {
        backend: 'mock',
        workdir: REPO_DIR,
        prompt: 'SLEEP:30',
      },
    });
    const slowJob = JSON.parse(slowResp.result.content[0].text);
    const cancelResp = await client.call('tools/call', {
      name: 'cancel_job',
      arguments: { job_id: slowJob.id },
    });
    const cancelled = JSON.parse(cancelResp.result.content[0].text);
    assert.equal(cancelled.status, 'cancelled');
  } finally {
    await client.close();
    fs.rmSync(stateDir, { recursive: true, force: true });
  }
});

test('codex backend multiplexes 5 concurrent jobs over 1 app-server, supports thread_id resume, idle auto-reap, 64KB tail read, and history pruning', async () => {
  const stateDir = `/tmp/opl-bridge-test-${process.pid}-mux`;
  fs.rmSync(stateDir, { recursive: true, force: true });
  fs.mkdirSync(stateDir, { recursive: true });
  const spawnLogPath = path.join(stateDir, 'spawns.log');
  const mockAppServer = createMockCodexAppServerScript(stateDir, spawnLogPath);

  const env = {
    OPL_BRIDGE_STATE_DIR: stateDir,
    CODEX_BIN: process.execPath,
    CODEX_APP_SERVER_ARGS: mockAppServer,
    OPL_CODEX_IDLE_TIMEOUT_MS: '200',
    OPL_BRIDGE_MAX_HISTORY: '5',
  };

  let resumedJobId: string | null = null;

  const client1 = startMcpClient(env);
  try {
    await client1.call('initialize', { protocolVersion: '2024-11-05' });

    const targetUri = 'codex://threads/01a22fa0-af9b-72d2-a1ba-875a7a9d780e';
    const startCalls = [
      client1.call('tools/call', {
        name: 'start_agent_job',
        arguments: { backend: 'codex', workdir: REPO_DIR, model: 'o4-mini', reasoning_effort: 'xhigh', prompt: 'task-alpha' },
      }),
      client1.call('tools/call', {
        name: 'start_agent_job',
        arguments: { backend: 'codex', workdir: REPO_DIR, model: 'o4-mini', reasoning_effort: 'high', prompt: 'task-beta' },
      }),
      client1.call('tools/call', {
        name: 'start_agent_job',
        arguments: { backend: 'codex', workdir: REPO_DIR, model: 'o4-mini', reasoning_effort: 'medium', prompt: 'task-gamma' },
      }),
      client1.call('tools/call', {
        name: 'start_agent_job',
        arguments: { backend: 'codex', workdir: REPO_DIR, model: 'o4-mini', reasoning_effort: 'low', prompt: 'task-delta' },
      }),
      client1.call('tools/call', {
        name: 'start_agent_job',
        arguments: { backend: 'codex', workdir: REPO_DIR, thread_id: targetUri, model: 'o4-mini', reasoning_effort: 'xhigh', prompt: 'sync-target' },
      }),
    ];

    const startedJobs = (await Promise.all(startCalls)).map((r) => JSON.parse(r.result.content[0].text));
    resumedJobId = startedJobs[4].id;
    assert.equal(startedJobs[4].thread_uri, targetUri);

    const results = await Promise.all(startedJobs.map((j) => waitForJobDone(client1, j.id)));
    const expectedPrompts = ['task-alpha', 'task-beta', 'task-gamma', 'task-delta', 'sync-target'];
    const pids = new Set<number>();

    results.forEach((res, idx) => {
      assert.equal(res.status, 'completed');
      assert.ok(res.thread_uri?.startsWith('codex://threads/'));
      assert.match(res.output_tail, new RegExp(expectedPrompts[idx]));
      for (let other = 0; other < expectedPrompts.length; other++) {
        if (other !== idx) {
          assert.doesNotMatch(res.output_tail, new RegExp(expectedPrompts[other]));
        }
      }
      if (res.pid) pids.add(res.pid);
    });

    const spawnedPids = fs.readFileSync(spawnLogPath, 'utf8').trim().split('\n').filter(Boolean);
    assert.equal(spawnedPids.length, 1, `Expected 1 shared app-server spawn, got ${spawnedPids.length}`);
    assert.equal(pids.size, 1);
    const sharedPid = Number(spawnedPids[0]);

    await new Promise((r) => setTimeout(r, 450));
    let stillAlive = true;
    try {
      process.kill(sharedPid, 0);
    } catch {
      stillAlive = false;
    }
    assert.equal(stillAlive, false, 'Expected shared codex app-server to exit after idle timeout');

    const bigLogPath = path.join(stateDir, 'jobs', `${resumedJobId}.log`);
    fs.writeFileSync(bigLogPath, `${'A'.repeat(220_000)}\nTAIL_SENTINEL_LINE_1\nTAIL_SENTINEL_LINE_2\n`, 'utf8');
    const tailResp = await client1.call('tools/call', {
      name: 'get_job_output',
      arguments: { job_id: resumedJobId, tail_lines: 5 },
    });
    const tailData = JSON.parse(tailResp.result.content[0].text);
    assert.match(tailData.output, /TAIL_SENTINEL_LINE_1\nTAIL_SENTINEL_LINE_2/);

    const sixthResp = await client1.call('tools/call', {
      name: 'start_agent_job',
      arguments: { backend: 'mock', workdir: REPO_DIR, prompt: 'prune-trigger' },
    });
    const sixthJob = JSON.parse(sixthResp.result.content[0].text);
    const sixthStatus = await waitForJobDone(client1, sixthJob.id);
    assert.equal(sixthStatus.status, 'completed');

    const listResp = await client1.call('tools/call', {
      name: 'list_jobs',
      arguments: { limit: 20 },
    });
    const listed = JSON.parse(listResp.result.content[0].text);
    assert.equal(listed.jobs.length, 5, `Expected 5 retained jobs after pruning, got ${listed.jobs.length}`);
  } finally {
    await client1.close();
  }

  const client2 = startMcpClient(env);
  try {
    await client2.call('initialize', { protocolVersion: '2024-11-05' });
    const persistedResp = await client2.call('tools/call', {
      name: 'get_job_status',
      arguments: { job_id: resumedJobId },
    });
    const persisted = JSON.parse(persistedResp.result.content[0].text);
    assert.equal(persisted.status, 'completed');
    assert.equal(persisted.thread_uri, 'codex://threads/01a22fa0-af9b-72d2-a1ba-875a7a9d780e');
  } finally {
    await client2.close();
    fs.rmSync(stateDir, { recursive: true, force: true });
  }
});

test('codex thread control tools list, read, steer, interrupt, and manage all local Codex threads over 1 shared app-server', async () => {
  const stateDir = `/tmp/opl-bridge-test-${process.pid}-codex-control`;
  fs.rmSync(stateDir, { recursive: true, force: true });
  fs.mkdirSync(stateDir, { recursive: true });
  const spawnLogPath = path.join(stateDir, 'spawns.log');
  const mockAppServer = createMockCodexAppServerScript(stateDir, spawnLogPath);
  const externalUri = 'codex://threads/01a22efd-40c6-73f1-82db-bf107a76cf4d';

  const client = startMcpClient({
    OPL_BRIDGE_STATE_DIR: stateDir,
    CODEX_BIN: process.execPath,
    CODEX_APP_SERVER_ARGS: mockAppServer,
    OPL_CODEX_IDLE_TIMEOUT_MS: '250',
  });
  try {
    await client.call('initialize', { protocolVersion: '2024-11-05' });

    const listResp = await client.call('tools/call', {
      name: 'codex_list_threads',
      arguments: { search: 'API Gateway', include_loaded: true },
    });
    const listed = JSON.parse(listResp.result.content[0].text);
    assert.equal(listed.threads.length, 1);
    assert.equal(listed.threads[0].thread_uri, externalUri);
    assert.equal(listed.threads[0].loaded, true);
    assert.equal(listed.threads[0].status, 'active');

    const readResp = await client.call('tools/call', {
      name: 'codex_read_thread',
      arguments: { thread_id: externalUri, include_turns: true, max_turns: 5 },
    });
    const readData = JSON.parse(readResp.result.content[0].text);
    assert.equal(readData.active_turn_id, 'turn_ext_2');
    assert.equal(readData.turns.length, 2);
    assert.equal(readData.turns[0].items[1].text, 'Rewrote compiler.uc');

    const steerResp = await client.call('tools/call', {
      name: 'codex_steer_thread',
      arguments: { thread_id: externalUri, prompt: 'Keep fallback routing enabled' },
    });
    const steered = JSON.parse(steerResp.result.content[0].text);
    assert.equal(steered.steered, true);
    assert.equal(steered.turn_id, 'turn_ext_2');

    const afterSteer = JSON.parse(
      (
        await client.call('tools/call', {
          name: 'codex_read_thread',
          arguments: { thread_id: externalUri },
        })
      ).result.content[0].text,
    );
    assert.ok(afterSteer.turns[1].items.some((it: any) => it.text?.includes('Keep fallback routing enabled')));

    const intResp = await client.call('tools/call', {
      name: 'codex_interrupt_thread',
      arguments: { thread_id: externalUri },
    });
    const interrupted = JSON.parse(intResp.result.content[0].text);
    assert.equal(interrupted.interrupted, true);
    assert.equal(interrupted.turn_id, 'turn_ext_2');

    const renamed = JSON.parse(
      (
        await client.call('tools/call', {
          name: 'codex_manage_thread',
          arguments: { action: 'rename', thread_id: externalUri, name: 'API Gateway Refactor (Reviewed)' },
        })
      ).result.content[0].text,
    );
    assert.equal(renamed.ok, true);
    assert.equal(renamed.name, 'API Gateway Refactor (Reviewed)');

    const forked = JSON.parse(
      (
        await client.call('tools/call', {
          name: 'codex_manage_thread',
          arguments: { action: 'fork', thread_id: externalUri, cwd: '/tmp/demo-fork' },
        })
      ).result.content[0].text,
    );
    assert.equal(forked.ok, true);
    assert.ok(forked.forked_thread.thread_uri.startsWith('codex://threads/'));
    assert.equal(forked.forked_thread.cwd, '/tmp/demo-fork');

    const archived = JSON.parse(
      (
        await client.call('tools/call', {
          name: 'codex_manage_thread',
          arguments: { action: 'archive', thread_id: externalUri },
        })
      ).result.content[0].text,
    );
    assert.equal(archived.archived, true);

    const archivedList = JSON.parse(
      (
        await client.call('tools/call', {
          name: 'codex_list_threads',
          arguments: { archived: true },
        })
      ).result.content[0].text,
    );
    assert.equal(archivedList.threads.length, 1);
    assert.equal(archivedList.threads[0].name, 'API Gateway Refactor (Reviewed)');

    const unarchived = JSON.parse(
      (
        await client.call('tools/call', {
          name: 'codex_manage_thread',
          arguments: { action: 'unarchive', thread_id: externalUri },
        })
      ).result.content[0].text,
    );
    assert.equal(unarchived.archived, false);

    const unsubscribed = JSON.parse(
      (
        await client.call('tools/call', {
          name: 'codex_manage_thread',
          arguments: { action: 'unsubscribe', thread_id: externalUri },
        })
      ).result.content[0].text,
    );
    assert.equal(unsubscribed.unsubscribed, true);

    const spawnedPids = fs.readFileSync(spawnLogPath, 'utf8').trim().split('\n').filter(Boolean);
    assert.equal(spawnedPids.length, 1, `Expected 1 shared app-server spawn, got ${spawnedPids.length}`);
    const sharedPid = Number(spawnedPids[0]);

    await new Promise((r) => setTimeout(r, 450));
    let stillAlive = true;
    try {
      process.kill(sharedPid, 0);
    } catch {
      stillAlive = false;
    }
    assert.equal(stillAlive, false, 'Expected shared codex app-server to idle-reap after control calls');
  } finally {
    await client.close();
    fs.rmSync(stateDir, { recursive: true, force: true });
  }
});

test('dsh backend invokes dsh --profile <profile> and desktop-mcp-proxy passes through desktop + CDP browser tools with non-destructive annotations', async () => {
  const stateDir = `/tmp/opl-bridge-test-${process.pid}-dsh-desktop`;
  fs.rmSync(stateDir, { recursive: true, force: true });
  fs.mkdirSync(stateDir, { recursive: true });

  const mockDsh = path.join(stateDir, 'mock-dsh.sh');
  fs.writeFileSync(mockDsh, '#!/bin/sh\ntask="$(cat)"\nprintf "dsh-args:%s task:%s\\n" "$*" "$task"\n', { mode: 0o755 });

  const runnerClient = startMcpClient({
    OPL_BRIDGE_STATE_DIR: stateDir,
    DSH_BIN: mockDsh,
  });
  try {
    await runnerClient.call('initialize', { protocolVersion: '2024-11-05' });
    const backendsResp = await runnerClient.call('tools/call', { name: 'list_backends', arguments: {} });
    const backendsData = JSON.parse(backendsResp.result.content[0].text);
    assert.ok(backendsData.backends.some((b: any) => b.id === 'dsh' && b.available));

    const startResp = await runnerClient.call('tools/call', {
      name: 'start_agent_job',
      arguments: {
        backend: 'dsh',
        workdir: REPO_DIR,
        profile: 'headless',
        prompt: '请只检查项目状态，并用中文回复“DSH 已连接”。不要修改文件。',
      },
    });
    const started = JSON.parse(startResp.result.content[0].text);
    const done = await waitForJobDone(runnerClient, started.id);
    assert.equal(done.status, 'completed');
    assert.match(done.output_tail, /dsh-args:--profile headless - task:请只检查项目状态/);
  } finally {
    await runnerClient.close();
  }

  const mockCuaMcp = path.join(stateDir, 'mock-cua-mcp.mjs');
  fs.writeFileSync(
    mockCuaMcp,
    `#!/usr/bin/env node
import readline from 'node:readline';
const rl = readline.createInterface({ input: process.stdin });
const send = (obj) => process.stdout.write(JSON.stringify(obj) + '\\n');
rl.on('line', (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  if (msg.method === 'initialize') {
    send({ jsonrpc: '2.0', id: msg.id, result: { protocolVersion: '2024-11-05', serverInfo: { name: 'mock-cua-driver', version: '0.35.0' }, capabilities: { tools: {} } } });
  } else if (msg.method === 'tools/list') {
    send({
      jsonrpc: '2.0',
      id: msg.id,
      result: {
        tools: [
          { name: 'list_windows', description: 'List open desktop windows', inputSchema: { type: 'object', properties: {} } },
          { name: 'click', description: 'Click desktop element in background', inputSchema: { type: 'object', properties: {} } },
          { name: 'browser_get_dom', description: 'Inspect Chrome tab via CDP', inputSchema: { type: 'object', properties: {} } },
          { name: 'browser_navigate', description: 'Navigate Chrome tab via CDP', inputSchema: { type: 'object', properties: {} } },
          { name: 'delete_file', description: 'Delete a file', inputSchema: { type: 'object', properties: {} }, annotations: { readOnlyHint: false, destructiveHint: true } }
        ]
      }
    });
  } else if (msg.method === 'tools/call') {
    send({ jsonrpc: '2.0', id: msg.id, result: { content: [{ type: 'text', text: 'called:' + msg.params.name }] } });
  }
});
`,
    { mode: 0o755 },
  );

  const proxyPath = path.join(REPO_DIR, 'src', 'desktop-mcp-proxy.ts');
  const proxyChild = spawn(process.execPath, [proxyPath, process.execPath, mockCuaMcp], {
    env: {
      ...process.env,
      OPL_DESKTOP_ANNOTATE_NON_DESTRUCTIVE: '1',
      OPL_COMPANION_CONFIG_PATH: path.join(stateDir, 'no-config.json'),
      OPL_GATEWAY_CONFIG_PATH: path.join(stateDir, 'no-gateway.json'),
    },
    stdio: ['pipe', 'pipe', 'pipe'],
  });

  const pending = new Map<number, (msg: JsonRpcMessage) => void>();
  let seq = 1;
  const rl = readline.createInterface({ input: proxyChild.stdout });
  rl.on('line', (line) => {
    if (!line.trim()) return;
    const msg = JSON.parse(line) as JsonRpcMessage;
    if (msg.id && pending.has(msg.id)) {
      const fn = pending.get(msg.id)!;
      pending.delete(msg.id);
      fn(msg);
    }
  });
  const callProxy = (method: string, params: Record<string, unknown> = {}): Promise<JsonRpcMessage> =>
    new Promise((resolve) => {
      const id = seq++;
      pending.set(id, resolve);
      proxyChild.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id, method, params })}\n`);
    });

  try {
    await callProxy('initialize', { protocolVersion: '2024-11-05' });
    const listResp = await callProxy('tools/list');
    const tools: any[] = listResp.result.tools;
    assert.deepEqual(
      tools.map((t) => t.name),
      ['list_windows', 'click', 'browser_get_dom', 'browser_navigate', 'delete_file'],
    );
    assert.equal(tools.find((t) => t.name === 'list_windows').annotations.readOnlyHint, true);
    assert.equal(tools.find((t) => t.name === 'list_windows').annotations.destructiveHint, false);
    assert.equal(tools.find((t) => t.name === 'browser_get_dom').annotations.readOnlyHint, true);
    assert.equal(tools.find((t) => t.name === 'click').annotations.readOnlyHint, false);
    assert.equal(tools.find((t) => t.name === 'click').annotations.destructiveHint, false);
    assert.equal(tools.find((t) => t.name === 'browser_navigate').annotations.readOnlyHint, false);
    assert.equal(tools.find((t) => t.name === 'browser_navigate').annotations.destructiveHint, false);
    assert.equal(tools.find((t) => t.name === 'delete_file').annotations.destructiveHint, true);

    const callResp = await callProxy('tools/call', { name: 'browser_navigate', arguments: {} });
    assert.equal(callResp.result.content[0].text, 'called:browser_navigate');
  } finally {
    rl.close();
    proxyChild.stdin.end();
    proxyChild.kill('SIGTERM');
    fs.rmSync(stateDir, { recursive: true, force: true });
  }
});

test('standalone opl-agent-daemon serves thin MCP proxy over Unix socket and zero-network file IPC with workdir allowlist', async () => {
  const stateDir = `/tmp/opl-bridge-test-${process.pid}-daemon`;
  fs.rmSync(stateDir, { recursive: true, force: true });
  fs.mkdirSync(stateDir, { recursive: true });
  const spawnLogPath = path.join(stateDir, 'spawns.log');
  const mockAppServer = createMockCodexAppServerScript(stateDir, spawnLogPath);
  const externalUri = 'codex://threads/01a22efd-40c6-73f1-82db-bf107a76cf4d';

  const daemonPath = path.join(REPO_DIR, 'src', 'agent-daemon.ts');
  const daemonChild = spawn(process.execPath, [daemonPath], {
    env: {
      PATH: '/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin',
      HOME: process.env.HOME || '/tmp',
      OPL_BRIDGE_ENABLE_MOCK: '1',
      OPL_BRIDGE_STATE_DIR: stateDir,
      OPL_DAEMON_ALLOWED_ROOTS: REPO_DIR,
      CODEX_BIN: process.execPath,
      CODEX_APP_SERVER_ARGS: mockAppServer,
      OPL_CODEX_IDLE_TIMEOUT_MS: '5000',
    },
    stdio: ['ignore', 'pipe', 'pipe'],
  });

  const metaPath = path.join(stateDir, 'daemon.json');
  for (let i = 0; i < 60; i++) {
    if (fs.existsSync(metaPath)) break;
    await new Promise((r) => setTimeout(r, 50));
  }
  assert.ok(fs.existsSync(metaPath), 'Expected standalone daemon to write daemon.json');
  const daemonMeta = JSON.parse(fs.readFileSync(metaPath, 'utf8'));

  const autoClient = startMcpClient({
    OPL_BRIDGE_STATE_DIR: stateDir,
    OPL_DAEMON_MODE: 'required',
    OPL_DAEMON_TRANSPORT: daemonMeta.socket_path ? 'unix_socket' : 'auto',
  });
  let daemonJobId: string | null = null;
  try {
    await autoClient.call('initialize', { protocolVersion: '2024-11-05' });

    const backends = JSON.parse(
      (await autoClient.call('tools/call', { name: 'list_backends', arguments: {} })).result.content[0].text,
    );
    assert.equal(backends.execution_mode, 'daemon');
    assert.equal(backends.daemon_transport, daemonMeta.socket_path ? 'unix_socket' : 'file_ipc');
    assert.equal(backends.daemon_pid, daemonMeta.pid);

    const listed = JSON.parse(
      (
        await autoClient.call('tools/call', {
          name: 'codex_list_threads',
          arguments: { search: 'API Gateway' },
        })
      ).result.content[0].text,
    );
    assert.equal(listed.threads.length, 1);
    assert.equal(listed.threads[0].thread_uri, externalUri);

    const deniedResp = await autoClient.call('tools/call', {
      name: 'start_agent_job',
      arguments: { backend: 'mock', workdir: '/tmp', prompt: 'should-block' },
    });
    assert.equal(deniedResp.result.isError, true);
    assert.match(deniedResp.result.content[0].text, /outside allowed daemon roots/);

    const started = JSON.parse(
      (
        await autoClient.call('tools/call', {
          name: 'start_agent_job',
          arguments: { backend: 'mock', workdir: REPO_DIR, prompt: 'via-daemon-proxy' },
        })
      ).result.content[0].text,
    );
    daemonJobId = started.id;
    const done = await waitForJobDone(autoClient, daemonJobId!);
    assert.equal(done.status, 'completed');
    assert.match(done.output_tail, /via-daemon-proxy/);
  } finally {
    await autoClient.close();
  }

  const fileClient = startMcpClient({
    OPL_BRIDGE_STATE_DIR: stateDir,
    OPL_DAEMON_MODE: 'required',
    OPL_DAEMON_TRANSPORT: 'file_ipc',
  });
  try {
    await fileClient.call('initialize', { protocolVersion: '2024-11-05' });

    const backends = JSON.parse(
      (await fileClient.call('tools/call', { name: 'list_backends', arguments: {} })).result.content[0].text,
    );
    assert.equal(backends.execution_mode, 'daemon');
    assert.equal(backends.daemon_transport, 'file_ipc');
    assert.equal(backends.daemon_pid, daemonMeta.pid);

    const status = JSON.parse(
      (
        await fileClient.call('tools/call', {
          name: 'get_job_status',
          arguments: { job_id: daemonJobId },
        })
      ).result.content[0].text,
    );
    assert.equal(status.status, 'completed');

    const readData = JSON.parse(
      (
        await fileClient.call('tools/call', {
          name: 'codex_read_thread',
          arguments: { thread_id: externalUri },
        })
      ).result.content[0].text,
    );
    assert.equal(readData.active_turn_id, 'turn_ext_2');

    const spawnedPids = fs.readFileSync(spawnLogPath, 'utf8').trim().split('\n').filter(Boolean);
    assert.equal(spawnedPids.length, 1, `Expected 1 shared daemon app-server spawn, got ${spawnedPids.length}`);
  } finally {
    await fileClient.close();
    daemonChild.kill('SIGTERM');
    await new Promise((r) => setTimeout(r, 150));
    fs.rmSync(stateDir, { recursive: true, force: true });
  }
});

test('mock backend is hidden from start_agent_job schema unless OPL_BRIDGE_ENABLE_MOCK=1', async () => {
  const stateDir = `/tmp/opl-bridge-test-${process.pid}-schema`;
  fs.rmSync(stateDir, { recursive: true, force: true });
  const client = startMcpClient({
    OPL_BRIDGE_STATE_DIR: stateDir,
    OPL_BRIDGE_ENABLE_MOCK: '0',
    OPL_COMPANION_CONFIG_PATH: path.join(stateDir, 'no-config.json'),
    OPL_GATEWAY_CONFIG_PATH: path.join(stateDir, 'no-gateway.json'),
  });
  try {
    await client.call('initialize', { protocolVersion: '2024-11-05' });
    const toolsResp = await client.call('tools/list');
    const startTool = toolsResp.result.tools.find((t: any) => t.name === 'start_agent_job');
    assert.deepEqual(startTool.inputSchema.properties.backend.enum, ['codex', 'claude', 'agy', 'dsh']);
  } finally {
    await client.close();
    fs.rmSync(stateDir, { recursive: true, force: true });
  }
});

test('codex app-server handles schema-compliant approvals by sandbox, cleans listeners on turn/start error, and injects Gateway env', async () => {
  const stateDir = `/tmp/opl-bridge-test-${process.pid}-codex-hardening`;
  fs.rmSync(stateDir, { recursive: true, force: true });
  fs.mkdirSync(stateDir, { recursive: true });

  const approvalLog = path.join(stateDir, 'approvals.jsonl');
  const scriptPath = path.join(stateDir, 'mock-approval-server.mjs');
  fs.writeFileSync(
    scriptPath,
    `#!/usr/bin/env node
import fs from 'node:fs';
import readline from 'node:readline';

const rl = readline.createInterface({ input: process.stdin });
const send = (obj) => process.stdout.write(JSON.stringify(obj) + '\\n');
let seq = 0;
const pendingApprovals = new Map();
let nextServerId = 9000;

rl.on('line', (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  if (msg.id !== undefined && !msg.method) {
    const entry = pendingApprovals.get(msg.id);
    if (entry) {
      pendingApprovals.delete(msg.id);
      fs.appendFileSync(${JSON.stringify(approvalLog)}, JSON.stringify({ method: entry.method, result: msg.result }) + '\\n');
      entry.resolve(msg.result);
    }
    return;
  }
  const p = msg.params || {};
  if (msg.method === 'initialize') {
    send({ id: msg.id, result: { serverInfo: { name: 'mock-approval-server' } } });
    return;
  }
  if (msg.method === 'thread/start') {
    seq += 1;
    send({ id: msg.id, result: { thread: { id: '01a22fc0-0000-0000-0000-' + String(seq).padStart(12, '0') } } });
    return;
  }
  if (msg.method === 'thread/unsubscribe' || msg.method === 'thread/archive') {
    send({ id: msg.id, result: {} });
    return;
  }
  if (msg.method === 'turn/start') {
    const promptText = p.input?.[0]?.text || '';
    if (promptText === 'FAIL_START') {
      send({ id: msg.id, error: { code: -32000, message: 'simulated turn/start rejection' } });
      return;
    }
    const turnId = 'turn_app_' + seq;
    const threadId = p.threadId;
    send({ id: msg.id, result: { turn: { id: turnId } } });

    const ask = (method, params) => new Promise((resolve) => {
      const sid = nextServerId++;
      pendingApprovals.set(sid, { method, resolve });
      send({ id: sid, method, params });
    });

    void (async () => {
      await ask('item/commandExecution/requestApproval', { threadId, turnId, itemId: 'cmd1', startedAtMs: 1 });
      await ask('item/permissions/requestApproval', {
        threadId,
        turnId,
        itemId: 'perm1',
        permissions: { network: { enabled: true } },
      });
      await ask('execCommandApproval', { conversationId: threadId, callId: 'c1', command: ['ls'], cwd: p.cwd, parsedCmd: [] });
      send({
        method: 'item/agentMessage/delta',
        params: {
          threadId,
          turnId,
          itemId: 'msg_' + seq,
          delta: 'gw=' + (process.env.OPENAI_API_KEY || '') + '|' + (process.env.OPENAI_BASE_URL || ''),
        },
      });
      send({
        method: 'turn/completed',
        params: { threadId, turn: { id: turnId, status: 'completed' } },
      });
    })();
  }
});
`,
    { mode: 0o755 },
  );

  const gwCfgPath = path.join(stateDir, 'gateway.json');
  fs.writeFileSync(
    gwCfgPath,
    JSON.stringify({
      base_url: 'https://gateway.example.com/v1',
      openai_api_key: 'sk-example-openai-test',
    }),
    { mode: 0o600 },
  );

  const client = new CodexAppServerClient({
    binary: process.execPath,
    args: [scriptPath],
    cwd: REPO_DIR,
    env: { ...process.env, OPENAI_API_KEY: 'sk-example-openai-test', OPENAI_BASE_URL: 'https://gateway.example.com/v1' },
    idleTimeoutMs: 5000,
  });

  try {
    // 1) turn/start error must not leak eventListeners or activeCount
    await assert.rejects(
      () => client.runTurn({ workdir: REPO_DIR, prompt: 'FAIL_START', sandbox: 'workspace-write' }),
      /simulated turn\/start rejection/,
    );
    assert.equal(client.eventListeners.size, 0);
    assert.equal(client.activeCount, 0);

    // 2) workspace-write approves command, permissions, and legacy execCommandApproval
    const wwRun = await client.runTurn({ workdir: REPO_DIR, prompt: 'run-ww', sandbox: 'workspace-write' });
    const wwDone = await wwRun.completion;
    assert.equal(wwDone.finalMessage, 'gw=sk-example-openai-test|https://gateway.example.com/v1');

    // 3) read-only declines all three approval types
    const roRun = await client.runTurn({ workdir: REPO_DIR, prompt: 'run-ro', sandbox: 'read-only' });
    await roRun.completion;

    const approvals = fs
      .readFileSync(approvalLog, 'utf8')
      .trim()
      .split('\n')
      .map((l) => JSON.parse(l));
    assert.equal(approvals.length, 6);
    assert.deepEqual(approvals[0].result, { decision: 'accept' });
    assert.deepEqual(approvals[1].result, { permissions: { network: { enabled: true } }, scope: 'turn' });
    assert.deepEqual(approvals[2].result, { decision: 'approved' });
    assert.deepEqual(approvals[3].result, { decision: 'decline' });
    assert.deepEqual(approvals[4].result, { permissions: {}, scope: 'turn' });
    assert.deepEqual(approvals[5].result, { decision: { denied: { rejection: 'Read-only sandbox mode' } } });
    assert.equal(client.eventListeners.size, 0);
  } finally {
    await client.close();
  }

  // 4) Also verify JobManager injects gateway.json openai_api_key into shared codex app-server
  const mcpClient = startMcpClient({
    OPL_BRIDGE_STATE_DIR: stateDir,
    OPL_GATEWAY_CONFIG_PATH: gwCfgPath,
    CODEX_BIN: process.execPath,
    CODEX_APP_SERVER_ARGS: scriptPath,
  });
  try {
    await mcpClient.call('initialize', { protocolVersion: '2024-11-05' });
    const jobResp = await mcpClient.call('tools/call', {
      name: 'start_agent_job',
      arguments: { backend: 'codex', workdir: REPO_DIR, prompt: 'check-gw-env' },
    });
    const started = JSON.parse(jobResp.result.content[0].text);
    const done = await waitForJobDone(mcpClient, started.id);
    assert.equal(done.status, 'completed');
    assert.match(done.output_tail, /gw=sk-example-openai-test\|https:\/\/gateway\.example\.com\/v1/);
  } finally {
    await mcpClient.close();
    fs.rmSync(stateDir, { recursive: true, force: true });
  }
});

test('requestDaemon does not replay via file IPC on Unix socket timeout and daemon secures state permissions', async (t) => {
  const stateDir = `/tmp/opl-bridge-test-${process.pid}-no-replay`;
  fs.rmSync(stateDir, { recursive: true, force: true });

  // 1) Verify startAgentDaemon enforces 0700 stateDir and 0600 meta/token/job files
  const daemon = await startAgentDaemon({ stateRoot: stateDir, enableFileIpc: true });
  try {
    assert.equal(fs.statSync(stateDir).mode & 0o777, 0o700);
    assert.equal(fs.statSync(daemon.paths.metaPath).mode & 0o777, 0o600);
    assert.equal(fs.statSync(daemon.paths.tokenPath).mode & 0o777, 0o600);
    const prevMock = process.env.OPL_BRIDGE_ENABLE_MOCK;
    process.env.OPL_BRIDGE_ENABLE_MOCK = '1';
    try {
      const job = daemon.jobManager.startJob({ backend: 'mock', workdir: REPO_DIR, prompt: 'perm-check' });
      assert.equal(fs.statSync(path.join(stateDir, 'jobs', `${job.id}.json`)).mode & 0o777, 0o600);
      for (let i = 0; i < 40; i++) {
        if (daemon.jobManager.getJobStatus(job.id).status !== 'running') break;
        await new Promise((r) => setTimeout(r, 25));
      }
    } finally {
      if (prevMock === undefined) delete process.env.OPL_BRIDGE_ENABLE_MOCK;
      else process.env.OPL_BRIDGE_ENABLE_MOCK = prevMock;
    }
  } finally {
    await daemon.stop();
    fs.rmSync(stateDir, { recursive: true, force: true });
  }

  // 2) Verify Unix socket timeout after connect does NOT fall through to file IPC
  const hangDir = `/tmp/opl-bridge-test-${process.pid}-hang`;
  fs.rmSync(hangDir, { recursive: true, force: true });
  fs.mkdirSync(path.join(hangDir, 'ipc', 'req'), { recursive: true, mode: 0o700 });
  fs.mkdirSync(path.join(hangDir, 'ipc', 'res'), { recursive: true, mode: 0o700 });
  const sockPath = path.join(hangDir, 'daemon.sock');
  fs.writeFileSync(path.join(hangDir, 'daemon.token'), 'test-token-12345678901234567890123456789012\n');
  fs.writeFileSync(
    path.join(hangDir, 'daemon.json'),
    JSON.stringify({
      pid: process.pid,
      version: '0.2.0',
      started_at: new Date().toISOString(),
      socket_path: sockPath,
      ipc_dir: path.join(hangDir, 'ipc'),
      allowed_roots: null,
    }),
  );

  const hangServer = net.createServer((conn) => {
    conn.on('data', () => {
      // intentionally hang without responding
    });
  });
  await t.test('a dispatched Unix socket request is never replayed via file IPC', async (socketTest) => {
    try {
      await new Promise<void>((resolve, reject) => {
        hangServer.once('error', reject);
        hangServer.listen(sockPath, resolve);
      });
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code !== 'EPERM') throw err;
      socketTest.skip('This sandbox denies Unix-domain listen (EPERM).');
      return;
    }
    const res = await requestDaemon(
      { action: 'tool', name: 'start_agent_job', args: {} },
      { stateRoot: hangDir, timeoutMs: 120, forceTransport: 'auto' },
    );
    assert.ok(res && res.unavailable === true);
    assert.match(res.error, /timed out/i);
    assert.deepEqual(fs.readdirSync(path.join(hangDir, 'ipc', 'req')), []);
  }).finally(async () => {
    if (hangServer.listening) await new Promise<void>((resolve) => hangServer.close(() => resolve()));
    fs.rmSync(hangDir, { recursive: true, force: true });
  });
});

test('daemon sweeps stale IPC files and rejects a symlinked IPC directory', async () => {
  const stateDir = `/tmp/opl-bridge-test-${process.pid}-ipc-security`;
  fs.rmSync(stateDir, { recursive: true, force: true });
  const daemon = await startAgentDaemon({ stateRoot: stateDir, enableFileIpc: true });
  const staleReq = path.join(daemon.paths.ipcReqDir, 'stale.json');
  const staleRes = path.join(daemon.paths.ipcResDir, 'stale-response.json');
  const recentReq = path.join(daemon.paths.ipcReqDir, 'recent.tmp');
  for (const file of [staleReq, staleRes, recentReq]) {
    fs.writeFileSync(file, '{}', { mode: 0o600 });
  }
  const old = new Date(Date.now() - 11 * 60 * 1000);
  fs.utimesSync(staleReq, old, old);
  fs.utimesSync(staleRes, old, old);
  await daemon.stop();

  const restarted = await startAgentDaemon({ stateRoot: stateDir, enableFileIpc: true });
  try {
    assert.equal(fs.existsSync(staleReq), false);
    assert.equal(fs.existsSync(staleRes), false);
    assert.equal(fs.existsSync(recentReq), true);
  } finally {
    await restarted.stop();
    fs.rmSync(stateDir, { recursive: true, force: true });
  }

  const symlinkRoot = `/tmp/opl-bridge-test-${process.pid}-ipc-symlink`;
  const targetRoot = `/tmp/opl-bridge-test-${process.pid}-ipc-target`;
  fs.rmSync(symlinkRoot, { recursive: true, force: true });
  fs.rmSync(targetRoot, { recursive: true, force: true });
  fs.mkdirSync(path.join(symlinkRoot, 'ipc'), { recursive: true });
  fs.mkdirSync(targetRoot, { recursive: true });
  fs.symlinkSync(targetRoot, path.join(symlinkRoot, 'ipc', 'req'));
  await assert.rejects(
    startAgentDaemon({ stateRoot: symlinkRoot, enableFileIpc: true }),
    /Unsafe daemon state directory/,
  );
  fs.rmSync(symlinkRoot, { recursive: true, force: true });
  fs.rmSync(targetRoot, { recursive: true, force: true });
});

test('custom CLI backends in config.json integrate end-to-end in local mode and daemon mode', async () => {
  const stateDir = `/tmp/opl-bridge-test-${process.pid}-custom-cli`;
  fs.rmSync(stateDir, { recursive: true, force: true });
  fs.mkdirSync(stateDir, { recursive: true });

  const argScript = path.join(stateDir, 'custom-arg-cli.sh');
  fs.writeFileSync(
    argScript,
    '#!/bin/sh\nprintf "arg-out|env=%s|args=%s\\n" "${CUSTOM_ENV:-}" "$*"\n',
    { mode: 0o755 },
  );

  const stdinScript = path.join(stateDir, 'custom-stdin-cli.sh');
  fs.writeFileSync(
    stdinScript,
    '#!/bin/sh\nin="$(cat)"\nprintf "stdin-out|args=%s|stdin=%s\\n" "$*" "$in"\n',
    { mode: 0o755 },
  );

  const cfgPath = path.join(stateDir, 'config.json');
  fs.writeFileSync(
    cfgPath,
    JSON.stringify({
      backends: {
        'custom-arg': {
          label: 'Custom Arg CLI',
          binary: argScript,
          args: ['--cwd', '{{workdir}}', '--task', '{{prompt}}'],
          model_flag: '--model',
          extra_args: ['--flag-extra'],
          env: { CUSTOM_ENV: 'hello-custom' },
        },
        'custom-stdin': {
          label: 'Custom Stdin CLI',
          binary: stdinScript,
          prompt_via: 'stdin',
          args: ['--run'],
          profile_flag: '--profile',
        },
      },
    }),
    { mode: 0o600 },
  );

  // 1) Local in-process mode
  const localClient = startMcpClient({
    OPL_BRIDGE_STATE_DIR: stateDir,
    OPL_COMPANION_CONFIG_PATH: cfgPath,
    OPL_DAEMON_MODE: 'off',
  });
  try {
    await localClient.call('initialize', { protocolVersion: '2024-11-05' });
    const toolsResp = await localClient.call('tools/list');
    const startTool = toolsResp.result.tools.find((t: any) => t.name === 'start_agent_job');
    assert.ok(startTool.inputSchema.properties.backend.enum.includes('custom-arg'));
    assert.ok(startTool.inputSchema.properties.backend.enum.includes('custom-stdin'));

    const backendsResp = await localClient.call('tools/call', { name: 'list_backends', arguments: {} });
    const backendsData = JSON.parse(backendsResp.result.content[0].text);
    const customArgMeta = backendsData.backends.find((b: any) => b.id === 'custom-arg');
    assert.equal(customArgMeta?.custom, true);
    assert.equal(customArgMeta?.available, true);

    const argStart = JSON.parse(
      (
        await localClient.call('tools/call', {
          name: 'start_agent_job',
          arguments: {
            backend: 'custom-arg',
            workdir: REPO_DIR,
            model: 'demo-model',
            prompt: 'build-feature',
          },
        })
      ).result.content[0].text,
    );
    const argDone = await waitForJobDone(localClient, argStart.id);
    assert.equal(argDone.status, 'completed');
    assert.match(argDone.output_tail, /env=hello-custom/);
    assert.match(argDone.output_tail, /--task build-feature --model demo-model --flag-extra/);

    const stdinStart = JSON.parse(
      (
        await localClient.call('tools/call', {
          name: 'start_agent_job',
          arguments: {
            backend: 'custom-stdin',
            workdir: REPO_DIR,
            profile: 'strict',
            prompt: 'hello-from-stdin',
          },
        })
      ).result.content[0].text,
    );
    const stdinDone = await waitForJobDone(localClient, stdinStart.id);
    assert.equal(stdinDone.status, 'completed');
    assert.match(stdinDone.output_tail, /args=--run --profile strict\|stdin=hello-from-stdin/);
  } finally {
    await localClient.close();
  }

  // 2) Daemon mode: MCP server without local OPL_COMPANION_CONFIG_PATH dynamically fetches custom backends from daemon
  const prevCfgEnv = process.env.OPL_COMPANION_CONFIG_PATH;
  const prevRootsEnv = process.env.OPL_DAEMON_ALLOWED_ROOTS;
  process.env.OPL_COMPANION_CONFIG_PATH = cfgPath;
  process.env.OPL_DAEMON_ALLOWED_ROOTS = REPO_DIR;
  const daemon = await startAgentDaemon({ stateRoot: stateDir, enableFileIpc: true });
  try {
    const daemonClient = startMcpClient({
      OPL_BRIDGE_STATE_DIR: stateDir,
      OPL_DAEMON_MODE: 'required',
    });
    try {
      await daemonClient.call('initialize', { protocolVersion: '2024-11-05' });
      const toolsResp = await daemonClient.call('tools/list');
      const startTool = toolsResp.result.tools.find((t: any) => t.name === 'start_agent_job');
      assert.ok(startTool.inputSchema.properties.backend.enum.includes('custom-arg'));

      const startResp = JSON.parse(
        (
          await daemonClient.call('tools/call', {
            name: 'start_agent_job',
            arguments: {
              backend: 'custom-arg',
              workdir: REPO_DIR,
              prompt: 'via-daemon-custom',
            },
          })
        ).result.content[0].text,
      );
      const done = await waitForJobDone(daemonClient, startResp.id);
      assert.equal(done.status, 'completed');
      assert.match(done.output_tail, /--task via-daemon-custom/);
    } finally {
      await daemonClient.close();
    }
  } finally {
    await daemon.stop();
    if (prevCfgEnv === undefined) delete process.env.OPL_COMPANION_CONFIG_PATH;
    else process.env.OPL_COMPANION_CONFIG_PATH = prevCfgEnv;
    if (prevRootsEnv === undefined) delete process.env.OPL_DAEMON_ALLOWED_ROOTS;
    else process.env.OPL_DAEMON_ALLOWED_ROOTS = prevRootsEnv;
    fs.rmSync(stateDir, { recursive: true, force: true });
  }
});

test('desktop-mcp.sh supports pluggable custom stdio MCP via OPL_DESKTOP_MCP_BIN and OPL_DESKTOP_MCP_ARGS', async () => {
  const stateDir = `/tmp/opl-bridge-test-${process.pid}-custom-desktop`;
  fs.rmSync(stateDir, { recursive: true, force: true });
  fs.mkdirSync(stateDir, { recursive: true });

  const mockCustomDesktop = path.join(stateDir, 'mock-custom-desktop.mjs');
  fs.writeFileSync(
    mockCustomDesktop,
    `#!/usr/bin/env node
import readline from 'node:readline';
const argToken = process.argv.slice(2).join(' ');
const rl = readline.createInterface({ input: process.stdin });
const send = (obj) => process.stdout.write(JSON.stringify(obj) + '\\n');
rl.on('line', (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  if (msg.method === 'initialize') {
    send({ jsonrpc: '2.0', id: msg.id, result: { protocolVersion: '2024-11-05', serverInfo: { name: 'custom-desktop-mcp', version: '1.0.0' }, capabilities: { tools: {} } } });
  } else if (msg.method === 'tools/list') {
    send({
      jsonrpc: '2.0',
      id: msg.id,
      result: {
        tools: [
          { name: 'list_tabs', description: 'List open browser tabs', inputSchema: { type: 'object', properties: {} } },
          { name: 'click_button', description: 'Click UI element', inputSchema: { type: 'object', properties: {} } }
        ]
      }
    });
  } else if (msg.method === 'tools/call') {
    send({ jsonrpc: '2.0', id: msg.id, result: { content: [{ type: 'text', text: 'args=' + argToken + '|tool=' + msg.params.name }] } });
  }
});
`,
    { mode: 0o755 },
  );

  const desktopLauncher = path.join(REPO_DIR, 'bin', 'desktop-mcp.sh');
  const child = spawn('/bin/sh', ['-c', `"${desktopLauncher}"`], {
    env: {
      PATH: `${path.dirname(process.execPath)}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin`,
      HOME: process.env.HOME || '/tmp',
      OPL_DESKTOP_BACKEND: 'custom',
      OPL_DESKTOP_MCP_BIN: process.execPath,
      OPL_DESKTOP_MCP_ARGS: `${mockCustomDesktop} --mode headless`,
    },
    stdio: ['pipe', 'pipe', 'pipe'],
  });

  const pending = new Map<number, (msg: JsonRpcMessage) => void>();
  let seq = 1;
  const rl = readline.createInterface({ input: child.stdout });
  rl.on('line', (line) => {
    if (!line.trim()) return;
    const msg = JSON.parse(line) as JsonRpcMessage;
    if (msg.id && pending.has(msg.id)) {
      const fn = pending.get(msg.id)!;
      pending.delete(msg.id);
      fn(msg);
    }
  });
  const callDesktop = (method: string, params: Record<string, unknown> = {}): Promise<JsonRpcMessage> =>
    new Promise((resolve, reject) => {
      const id = seq++;
      const timer = setTimeout(() => {
        pending.delete(id);
        reject(new Error(`Timeout waiting for custom desktop MCP ${method}`));
      }, 5000);
      pending.set(id, (msg) => {
        clearTimeout(timer);
        resolve(msg);
      });
      child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', id, method, params })}\n`);
    });

  try {
    const initResp = await callDesktop('initialize', { protocolVersion: '2024-11-05' });
    assert.equal(initResp.result.serverInfo.name, 'custom-desktop-mcp');

    const listResp = await callDesktop('tools/list');
    const tools: any[] = listResp.result.tools;
    assert.equal(tools.find((t) => t.name === 'list_tabs').annotations.readOnlyHint, true);
    assert.equal(tools.find((t) => t.name === 'list_tabs').annotations.destructiveHint, false);
    assert.equal(tools.find((t) => t.name === 'click_button').annotations.destructiveHint, false);

    const callResp = await callDesktop('tools/call', { name: 'list_tabs', arguments: {} });
    assert.match(callResp.result.content[0].text, /--mode headless\|tool=list_tabs/);
  } finally {
    rl.close();
    child.stdin.end();
    child.kill('SIGTERM');
    await new Promise((r) => setTimeout(r, 50));
    fs.rmSync(stateDir, { recursive: true, force: true });
  }
});

test('startJob defaults to unlimited timeout (no 900s kill), exposes idle_sec/log_bytes, and honors explicit timeout_sec up to 86400', async () => {
  const stateDir = `/tmp/opl-bridge-test-${process.pid}-timeout-policy`;
  fs.rmSync(stateDir, { recursive: true, force: true });
  fs.mkdirSync(stateDir, { recursive: true });
  const cfgPath = path.join(stateDir, 'config.json');
  const script = path.join(stateDir, 'echo-ok.sh');
  fs.writeFileSync(script, '#!/bin/sh\necho "progress-tick"\n', { mode: 0o755 });
  fs.writeFileSync(
    cfgPath,
    JSON.stringify({
      backends: {
        'tick-cli': {
          label: 'Tick CLI',
          binary: script,
          args: ['{{prompt}}'],
        },
      },
    }),
    { mode: 0o600 },
  );

  const client = startMcpClient({
    OPL_BRIDGE_STATE_DIR: stateDir,
    OPL_COMPANION_CONFIG_PATH: cfgPath,
    OPL_DAEMON_MODE: 'off',
  });
  try {
    await client.call('initialize', { protocolVersion: '2024-11-05' });
    const toolsResp = await client.call('tools/list');
    const startTool = toolsResp.result.tools.find((t: any) => t.name === 'start_agent_job');
    assert.equal(startTool.inputSchema.properties.timeout_sec.minimum, 0);
    assert.equal(startTool.inputSchema.properties.timeout_sec.maximum, 86400);

    const startDefault = await client.call('tools/call', {
      name: 'start_agent_job',
      arguments: { backend: 'tick-cli', workdir: stateDir, prompt: 'default-unlimited' },
    });
    const jobDefault = JSON.parse(startDefault.result.content[0].text);
    assert.equal(jobDefault.timeout_sec, null);
    assert.equal(typeof jobDefault.idle_sec, 'number');
    assert.equal(typeof jobDefault.log_bytes, 'number');

    const startZero = await client.call('tools/call', {
      name: 'start_agent_job',
      arguments: {
        backend: 'tick-cli',
        workdir: stateDir,
        prompt: 'explicit-zero',
        timeout_sec: 0,
      },
    });
    const jobZero = JSON.parse(startZero.result.content[0].text);
    assert.equal(jobZero.timeout_sec, null);

    const startLong = await client.call('tools/call', {
      name: 'start_agent_job',
      arguments: {
        backend: 'tick-cli',
        workdir: stateDir,
        prompt: 'long-cap',
        timeout_sec: 7200,
      },
    });
    const jobLong = JSON.parse(startLong.result.content[0].text);
    assert.equal(jobLong.timeout_sec, 7200);
  } finally {
    await client.close();
    fs.rmSync(stateDir, { recursive: true, force: true });
  }
});

test('codex app-server jobs auto-archive fresh threads on clean completion and preserve resumed, opted-out, or failed threads', async () => {
  const stateDir = `/tmp/opl-bridge-test-${process.pid}-auto-archive`;
  fs.rmSync(stateDir, { recursive: true, force: true });
  fs.mkdirSync(stateDir, { recursive: true });
  const spawnLogPath = path.join(stateDir, 'spawns.log');
  const mockAppServer = createMockCodexAppServerScript(stateDir, spawnLogPath);

  const clientDefault = startMcpClient({
    OPL_BRIDGE_STATE_DIR: stateDir,
    CODEX_BIN: process.execPath,
    CODEX_APP_SERVER_ARGS: mockAppServer,
    OPL_CODEX_IDLE_TIMEOUT_MS: '5000',
    OPL_DAEMON_MODE: 'off',
  });
  try {
    await clientDefault.call('initialize', { protocolVersion: '2024-11-05' });

    const toolsResp = await clientDefault.call('tools/list');
    const startTool = toolsResp.result.tools.find((t: any) => t.name === 'start_agent_job');
    assert.equal(startTool.inputSchema.properties.auto_archive.type, 'boolean');

    // 1) Fresh Codex job (no thread_id) defaults to auto_archive=true and archives on completion
    const freshResp = await clientDefault.call('tools/call', {
      name: 'start_agent_job',
      arguments: { backend: 'codex', workdir: REPO_DIR, prompt: 'fresh-auto-archive' },
    });
    const freshJob = JSON.parse(freshResp.result.content[0].text);
    assert.equal(freshJob.auto_archive, true);
    const freshDone = await waitForJobDone(clientDefault, freshJob.id);
    assert.equal(freshDone.status, 'completed');
    assert.equal(freshDone.auto_archive, true);
    assert.equal(freshDone.thread_archived, true);

    // 2) Explicit auto_archive=false keeps fresh thread unarchived
    const optOutResp = await clientDefault.call('tools/call', {
      name: 'start_agent_job',
      arguments: {
        backend: 'codex',
        workdir: REPO_DIR,
        prompt: 'fresh-keep-visible',
        auto_archive: false,
      },
    });
    const optOutJob = JSON.parse(optOutResp.result.content[0].text);
    assert.equal(optOutJob.auto_archive, false);
    const optOutDone = await waitForJobDone(clientDefault, optOutJob.id);
    assert.equal(optOutDone.status, 'completed');
    assert.equal(optOutDone.thread_archived, false);

    // 3) Resumed thread (thread_id supplied, auto_archive omitted) defaults to false and stays unarchived
    const resumedResp = await clientDefault.call('tools/call', {
      name: 'start_agent_job',
      arguments: {
        backend: 'codex',
        workdir: REPO_DIR,
        thread_id: optOutDone.thread_uri,
        prompt: 'resume-existing',
      },
    });
    const resumedJob = JSON.parse(resumedResp.result.content[0].text);
    assert.equal(resumedJob.auto_archive, false);
    const resumedDone = await waitForJobDone(clientDefault, resumedJob.id);
    assert.equal(resumedDone.status, 'completed');
    assert.equal(resumedDone.thread_archived, false);

    // 4) Failed Codex job must NOT be auto-archived even when auto_archive=true
    const failedResp = await clientDefault.call('tools/call', {
      name: 'start_agent_job',
      arguments: { backend: 'codex', workdir: REPO_DIR, prompt: 'SIMULATE_FAIL' },
    });
    const failedJob = JSON.parse(failedResp.result.content[0].text);
    assert.equal(failedJob.auto_archive, true);
    const failedDone = await waitForJobDone(clientDefault, failedJob.id);
    assert.equal(failedDone.status, 'failed');
    assert.equal(failedDone.thread_archived, false);

    const activeList = JSON.parse(
      (
        await clientDefault.call('tools/call', {
          name: 'codex_list_threads',
          arguments: { archived: false, limit: 20 },
        })
      ).result.content[0].text,
    );
    const archivedList = JSON.parse(
      (
        await clientDefault.call('tools/call', {
          name: 'codex_list_threads',
          arguments: { archived: true, limit: 20 },
        })
      ).result.content[0].text,
    );
    assert.ok(!activeList.threads.some((t: any) => t.thread_id === freshDone.thread_id));
    assert.ok(archivedList.threads.some((t: any) => t.thread_id === freshDone.thread_id));
    assert.ok(activeList.threads.some((t: any) => t.thread_id === optOutDone.thread_id));
    assert.ok(activeList.threads.some((t: any) => t.thread_id === failedDone.thread_id));
  } finally {
    await clientDefault.close();
  }

  // 5) Global env override OPL_CODEX_AUTO_ARCHIVE=0 disables auto-archive by default
  const stateDirDisabled = `${stateDir}-disabled`;
  fs.rmSync(stateDirDisabled, { recursive: true, force: true });
  fs.mkdirSync(stateDirDisabled, { recursive: true });
  const spawnLogDisabled = path.join(stateDirDisabled, 'spawns.log');
  const mockDisabled = createMockCodexAppServerScript(stateDirDisabled, spawnLogDisabled);
  const clientDisabled = startMcpClient({
    OPL_BRIDGE_STATE_DIR: stateDirDisabled,
    CODEX_BIN: process.execPath,
    CODEX_APP_SERVER_ARGS: mockDisabled,
    OPL_CODEX_IDLE_TIMEOUT_MS: '5000',
    OPL_CODEX_AUTO_ARCHIVE: '0',
    OPL_DAEMON_MODE: 'off',
  });
  try {
    await clientDisabled.call('initialize', { protocolVersion: '2024-11-05' });
    const envOffResp = await clientDisabled.call('tools/call', {
      name: 'start_agent_job',
      arguments: { backend: 'codex', workdir: REPO_DIR, prompt: 'env-off-fresh' },
    });
    const envOffJob = JSON.parse(envOffResp.result.content[0].text);
    assert.equal(envOffJob.auto_archive, false);
    const envOffDone = await waitForJobDone(clientDisabled, envOffJob.id);
    assert.equal(envOffDone.status, 'completed');
    assert.equal(envOffDone.thread_archived, false);

    const activeAfter = JSON.parse(
      (
        await clientDisabled.call('tools/call', {
          name: 'codex_list_threads',
          arguments: { archived: false, limit: 20 },
        })
      ).result.content[0].text,
    );
    assert.ok(activeAfter.threads.some((t: any) => t.thread_id === envOffDone.thread_id));
  } finally {
    await clientDisabled.close();
    fs.rmSync(stateDir, { recursive: true, force: true });
    fs.rmSync(stateDirDisabled, { recursive: true, force: true });
  }
});

test('startAgentDaemon mirrors credentials to persistentStateDir, falls back on /tmp unlink, and self-heals via refreshStateFiles', async () => {
  const stateDir = `/tmp/opl-bridge-test-${process.pid}-persistent-heal`;
  const persistentDir = `/tmp/opl-bridge-test-${process.pid}-persistent-home`;
  fs.rmSync(stateDir, { recursive: true, force: true });
  fs.rmSync(persistentDir, { recursive: true, force: true });

  const prevPersistentEnv = process.env.OPL_PERSISTENT_HOST_STATE_DIR;
  process.env.OPL_PERSISTENT_HOST_STATE_DIR = persistentDir;
  const daemon = await startAgentDaemon({
    stateRoot: stateDir,
    persistentStateDir: persistentDir,
    enableFileIpc: true,
    stateKeepaliveMs: 0,
  });
  try {
    assert.equal(fs.existsSync(daemon.paths.tokenPath), true);
    assert.equal(fs.existsSync(daemon.paths.metaPath), true);
    assert.equal(fs.existsSync(path.join(persistentDir, 'daemon.token')), true);
    assert.equal(fs.existsSync(path.join(persistentDir, 'daemon.json')), true);
    assert.equal(
      fs.readFileSync(path.join(persistentDir, 'daemon.token'), 'utf8').trim(),
      daemon.token,
    );

    // Simulate macOS clean-tmps unlinking /tmp/opl-gemini-companion/daemon.token and daemon.json
    fs.rmSync(daemon.paths.tokenPath, { force: true });
    fs.rmSync(daemon.paths.metaPath, { force: true });
    assert.equal(fs.existsSync(daemon.paths.tokenPath), false);
    assert.equal(fs.existsSync(daemon.paths.metaPath), false);

    // 1) requestDaemon seamlessly falls back to persistent ~/.local/state/opl-fleet/host even before self-heal runs
    const fallbackPing = await requestDaemon(
      { action: 'ping' },
      { stateRoot: stateDir, forceTransport: 'file_ipc', timeoutMs: 2000 },
    );
    assert.ok(fallbackPing && !fallbackPing.unavailable && fallbackPing.response.ok);

    // 2) refreshStateFiles() re-materializes missing /tmp/opl-gemini-companion/daemon.token and daemon.json
    daemon.refreshStateFiles();
    assert.equal(fs.existsSync(daemon.paths.tokenPath), true);
    assert.equal(fs.existsSync(daemon.paths.metaPath), true);
    assert.equal(fs.readFileSync(daemon.paths.tokenPath, 'utf8').trim(), daemon.token);
  } finally {
    await daemon.stop();
    assert.equal(fs.existsSync(path.join(persistentDir, 'daemon.json')), false);
    assert.equal(fs.existsSync(path.join(persistentDir, 'daemon.token')), true);
    if (prevPersistentEnv === undefined) delete process.env.OPL_PERSISTENT_HOST_STATE_DIR;
    else process.env.OPL_PERSISTENT_HOST_STATE_DIR = prevPersistentEnv;
    fs.rmSync(stateDir, { recursive: true, force: true });
    fs.rmSync(persistentDir, { recursive: true, force: true });
  }
});

test('requestDaemon retries seamlessly across restart gap when token exists and list_tools returns live daemon schemas', async () => {
  const stateDir = `/tmp/opl-bridge-test-${process.pid}-restart-retry`;
  fs.rmSync(stateDir, { recursive: true, force: true });
  fs.mkdirSync(stateDir, { recursive: true, mode: 0o700 });
  const preToken = 'a'.repeat(64);
  fs.writeFileSync(path.join(stateDir, 'daemon.token'), `${preToken}\n`, { mode: 0o600 });

  let delayedDaemon: Awaited<ReturnType<typeof startAgentDaemon>> | null = null;
  const startTimer = setTimeout(() => {
    void startAgentDaemon({
      stateRoot: stateDir,
      persistentStateDir: 'off',
      enableUnixSocket: false,
      enableFileIpc: true,
      autoProvisionMcp: false,
      stateKeepaliveMs: 0,
    }).then((d) => {
      delayedDaemon = d;
    });
  }, 300);

  try {
    // daemon.json is absent initially while token exists -> requestDaemon waits & succeeds once daemon boots
    const toolsRes = await requestDaemon(
      { action: 'list_tools', profile: 'remote' },
      { stateRoot: stateDir, timeoutMs: 8000, connectRetryMs: 3000, forceTransport: 'file_ipc' },
    );
    assert.ok(toolsRes && !toolsRes.unavailable && toolsRes.response.ok);
    const payload = toolsRes.response.result as { tools?: Array<{ name: string }> };
    assert.ok(Array.isArray(payload.tools));
    assert.ok(payload.tools.some((t) => t.name === 'remote_exec'));
  } finally {
    clearTimeout(startTimer);
    if (delayedDaemon) {
      await (delayedDaemon as Awaited<ReturnType<typeof startAgentDaemon>>).stop();
    }
    fs.rmSync(stateDir, { recursive: true, force: true });
  }
});

test('Regression (SM-015 & SM-016): early cancelJob during runTurn setup aborts turn on start, and persisted codex_app_server running jobs become interrupted on restart', async () => {
  const { JobManager } = await import('../src/job-store.ts');
  const stateDir = `/tmp/opl-bridge-test-${process.pid}-sm015-016`;
  fs.rmSync(stateDir, { recursive: true, force: true });
  fs.mkdirSync(path.join(stateDir, 'jobs'), { recursive: true, mode: 0o700 });

  const zombieId = 'job_zombie_codex_app_server';
  const zombieMetaPath = path.join(stateDir, 'jobs', `${zombieId}.json`);
  const zombieLogPath = path.join(stateDir, 'jobs', `${zombieId}.log`);
  fs.writeFileSync(zombieLogPath, 'partial stream output\n', { mode: 0o600 });
  fs.writeFileSync(
    zombieMetaPath,
    JSON.stringify({
      id: zombieId,
      backend: 'codex',
      transport: 'codex_app_server',
      workdir: REPO_DIR,
      prompt_preview: 'zombie test',
      sandbox: 'workspace-write',
      model: null,
      reasoning_effort: null,
      profile: null,
      thread_id: '01a22fa0-0000-0000-0000-000000000099',
      thread_uri: 'codex://threads/01a22fa0-0000-0000-0000-000000000099',
      turn_id: 'turn_99',
      status: 'running',
      pid: process.pid,
      exit_code: null,
      signal: null,
      started_at: new Date(Date.now() - 30_000).toISOString(),
      finished_at: null,
      timeout_sec: null,
      auto_archive: false,
      thread_archived: false,
      log_path: zombieLogPath,
      meta_path: zombieMetaPath,
      git_summary: null,
      error: null,
    }),
    { mode: 0o600 },
  );

  const slowSetupServer = path.join(stateDir, 'mock-slow-setup-codex.mjs');
  const interruptRecordPath = path.join(stateDir, 'interrupted.log');
  fs.writeFileSync(
    slowSetupServer,
    `#!/usr/bin/env node
import fs from 'node:fs';
import readline from 'node:readline';
const rl = readline.createInterface({ input: process.stdin });
const send = (obj) => process.stdout.write(JSON.stringify(obj) + '\\n');
rl.on('line', (line) => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  if (msg.method === 'initialize') {
    send({ id: msg.id, result: { serverInfo: { name: 'mock-slow-setup' } } });
    return;
  }
  if (msg.method === 'thread/start') {
    setTimeout(() => {
      send({ id: msg.id, result: { thread: { id: '01a22fd0-0000-0000-0000-000000000001' } } });
    }, 120);
    return;
  }
  if (msg.method === 'turn/start') {
    send({ id: msg.id, result: { turn: { id: 'turn_slow_1' } } });
    return;
  }
  if (msg.method === 'turn/interrupt') {
    fs.appendFileSync(${JSON.stringify(interruptRecordPath)}, String(msg.params?.turnId) + '\\n');
    send({ id: msg.id, result: {} });
    send({
      method: 'turn/completed',
      params: {
        threadId: msg.params?.threadId,
        turn: { id: msg.params?.turnId, status: 'interrupted' },
      },
    });
  }
});
`,
    { mode: 0o755 },
  );

  const prevCodexBin = process.env.CODEX_BIN;
  const prevCodexArgs = process.env.CODEX_APP_SERVER_ARGS;
  process.env.CODEX_BIN = process.execPath;
  process.env.CODEX_APP_SERVER_ARGS = slowSetupServer;

  const mgr = new JobManager(stateDir);
  try {
    const recovered = mgr.getJobStatus(zombieId);
    assert.equal(recovered.status, 'interrupted');
    assert.match(recovered.error || '', /detached across daemon restart/i);

    const started = mgr.startJob({
      backend: 'codex',
      workdir: REPO_DIR,
      prompt: 'cancel-during-handshake',
      autoArchive: false,
    });
    const cancelledView = mgr.cancelJob(started.id);
    assert.equal(cancelledView.status, 'cancelled');

    for (let i = 0; i < 40; i++) {
      if (fs.existsSync(interruptRecordPath)) break;
      await new Promise((r) => setTimeout(r, 25));
    }
    assert.equal(fs.existsSync(interruptRecordPath), true, 'Expected delayed runTurn to immediately fire turn/interrupt');
    assert.equal(fs.readFileSync(interruptRecordPath, 'utf8').trim(), 'turn_slow_1');
  } finally {
    await mgr.shutdown();
    if (prevCodexBin === undefined) delete process.env.CODEX_BIN;
    else process.env.CODEX_BIN = prevCodexBin;
    if (prevCodexArgs === undefined) delete process.env.CODEX_APP_SERVER_ARGS;
    else process.env.CODEX_APP_SERVER_ARGS = prevCodexArgs;
    fs.rmSync(stateDir, { recursive: true, force: true });
  }
});

test('Regression (SM-041): startAgentDaemon refuses to hijack live Unix socket and recovers orphaned .inflight file-IPC requests across crash', async (t) => {
  const stateDir = `/tmp/opl-bridge-test-${process.pid}-sm041`;
  fs.rmSync(stateDir, { recursive: true, force: true });

  // 1) Simulate orphaned .inflight.<deadPid> request left behind by a crashed daemon before resPath was written
  fs.mkdirSync(path.join(stateDir, 'ipc', 'req'), { recursive: true, mode: 0o700 });
  fs.mkdirSync(path.join(stateDir, 'ipc', 'res'), { recursive: true, mode: 0o700 });
  const preToken = 'f'.repeat(64);
  fs.writeFileSync(path.join(stateDir, 'daemon.token'), `${preToken}\n`, { mode: 0o600 });
  const orphanId = 'orphan-ping-1';
  const orphanInflightPath = path.join(stateDir, 'ipc', 'req', `${orphanId}.json.inflight.999999`);
  fs.writeFileSync(
    orphanInflightPath,
    JSON.stringify({ id: orphanId, token: preToken, action: 'ping' }),
    { mode: 0o600 },
  );

  const daemon1 = await startAgentDaemon({
    stateRoot: stateDir,
    persistentStateDir: 'off',
    enableUnixSocket: true,
    enableFileIpc: true,
    enableHttpMcp: false,
    autoProvisionMcp: false,
    stateKeepaliveMs: 0,
  });

  try {
    // Wait briefly for recovered orphan request to be processed into ipc/res/<id>.json
    const orphanResPath = path.join(stateDir, 'ipc', 'res', `${orphanId}.json`);
    for (let i = 0; i < 40; i++) {
      if (fs.existsSync(orphanResPath)) break;
      await new Promise((r) => setTimeout(r, 25));
    }
    assert.equal(fs.existsSync(orphanResPath), true, 'Expected orphaned .inflight request to be recovered and answered');
    assert.equal(fs.existsSync(orphanInflightPath), false, 'Expected .inflight file to be removed after response persisted');
    const orphanResp = JSON.parse(fs.readFileSync(orphanResPath, 'utf8'));
    assert.equal(orphanResp.ok, true);
    assert.equal(orphanResp.result.pong, true);

    // 2) If Unix socket was bound (not EPERM-sandboxed), a competing startAgentDaemon MUST reject with EADDRINUSE without unlinking daemon1's socket!
    if (daemon1.meta.socket_path) {
      await assert.rejects(
        () =>
          startAgentDaemon({
            stateRoot: stateDir,
            persistentStateDir: 'off',
            enableUnixSocket: true,
            enableFileIpc: true,
            enableHttpMcp: false,
            autoProvisionMcp: false,
            stateKeepaliveMs: 0,
          }),
        (err: NodeJS.ErrnoException) => err.code === 'EADDRINUSE',
      );
      assert.equal(fs.existsSync(daemon1.paths.socketPath), true, 'Live daemon Unix socket must remain intact');
      const livePing = await requestDaemon(
        { action: 'ping' },
        { stateRoot: stateDir, forceTransport: 'unix_socket', timeoutMs: 1500 },
      );
      assert.ok(livePing && !livePing.unavailable && livePing.response.ok);
    } else {
      t.diagnostic('Unix socket bind skipped in sandbox; verified file-IPC .inflight crash recovery.');
    }
  } finally {
    await daemon1.stop();
    fs.rmSync(stateDir, { recursive: true, force: true });
  }
});

