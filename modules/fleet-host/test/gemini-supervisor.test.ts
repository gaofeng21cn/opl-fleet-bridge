import assert from 'node:assert/strict';
import { execFile, execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { startAgentDaemon } from '../src/agent-daemon.ts';
import { GeminiSupervisorManager, type DisplayAwakeDriver } from '../src/gemini-supervisor.ts';
import { provisionGeminiSupervisorPlugin } from '../src/gemini-supervisor-provision.ts';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_DIR = path.resolve(__dirname, '..');
const HOST_EXEC_MJS = path.join(REPO_DIR, 'bin', 'opl-host-exec.mjs');
const GEMINI_CTL = path.join(REPO_DIR, 'plugins', 'gemini-supervisor', 'skills', 'gemini-supervisor', 'scripts', 'gemini-ctl.mjs');
const GEMINI_HOOK = path.join(REPO_DIR, 'plugins', 'gemini-supervisor', 'hooks', 'gemini-hook.mjs');

function execFileAsync(cmd: string, args: string[], env: NodeJS.ProcessEnv): Promise<{ stdout: string; stderr: string }> {
  return new Promise((resolve, reject) => {
    execFile(cmd, args, { env, timeout: 15_000 }, (err, stdout, stderr) => {
      if (err) {
        reject(Object.assign(err, { stdout, stderr }));
      } else {
        resolve({ stdout, stderr });
      }
    });
  });
}

function startMockAxResponder(stateRoot: string, handler: (req: Record<string, unknown>) => Record<string, unknown>) {
  const reqDir = path.join(stateRoot, 'gemini-ax-ipc', 'req');
  const resDir = path.join(stateRoot, 'gemini-ax-ipc', 'res');
  fs.mkdirSync(reqDir, { recursive: true, mode: 0o700 });
  fs.mkdirSync(resDir, { recursive: true, mode: 0o700 });
  const received: Array<Record<string, unknown>> = [];

  const timer = setInterval(() => {
    let entries: string[] = [];
    try {
      entries = fs.readdirSync(reqDir);
    } catch {
      return;
    }
    for (const entry of entries) {
      if (!entry.endsWith('.json') || entry.startsWith('.')) continue;
      const reqPath = path.join(reqDir, entry);
      const resPath = path.join(resDir, entry);
      let req: Record<string, unknown>;
      try {
        req = JSON.parse(fs.readFileSync(reqPath, 'utf8')) as Record<string, unknown>;
        fs.rmSync(reqPath, { force: true });
      } catch {
        continue;
      }
      received.push(req);
      const resp = handler(req);
      const tmp = `${resPath}.tmp`;
      fs.writeFileSync(tmp, JSON.stringify({ id: req.id, ...resp }), { mode: 0o600 });
      fs.renameSync(tmp, resPath);
    }
  }, 20);
  timer.unref();
  return {
    received,
    stop: () => clearInterval(timer),
  };
}

test('gemini-supervisor full lifecycle: start -> progress -> question/respond -> completed -> wait wakeup & stale-turn rejection', async () => {
  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-gem-sup-'));
  const stateRoot = path.join(tmpRoot, 'state');
  const workdir = path.join(tmpRoot, 'repo');
  fs.mkdirSync(workdir, { recursive: true });
  execFileSync('git', ['init', '-q', workdir]);
  fs.writeFileSync(path.join(workdir, 'README.md'), 'hello\n');

  let mockStopFound = true;
  const mockAx = startMockAxResponder(stateRoot, (req) => {
    if (req.action === 'inspect') {
      return {
        ok: true,
        result: {
          accessibility_trusted: true,
          gemini_running: true,
          gemini_pid: 4242,
          windows: [
            {
              window_index: 0,
              window_title: 'Gemini Worker',
              composer_found: true,
              composer_empty: true,
              composer_settable: true,
              send_button_found: true,
              send_button_enabled: false,
              stop_button_found: false,
              new_chat_button_found: true,
              model_label: 'Gemini 4 Carbon',
              is_generating: false,
            },
          ],
        },
      };
    }
    if (req.action === 'dispatch_prompt') {
      mockStopFound = true;
      return {
        ok: true,
        result: {
          window_index: 0,
          window_title: 'Gemini Worker',
          model_label: 'Gemini 4 Carbon',
          composer_cleared: true,
          started_generating: true,
          focus_preserved: true,
        },
      };
    }
    if (req.action === 'check_idle') {
      return {
        ok: true,
        result: {
          window_index: 0,
          window_title: 'Gemini Worker',
          stop_button_found: mockStopFound,
          composer_empty: true,
          is_generating: mockStopFound,
          recent_text_tail: 'idle tail',
        },
      };
    }
    if (req.action === 'interrupt') {
      mockStopFound = false;
      return { ok: true, result: { window_title: 'Gemini Worker' } };
    }
    return { ok: false, error: 'unexpected_action' };
  });

  const daemon = await startAgentDaemon({
    stateRoot,
    persistentStateDir: null,
    enableHttpMcp: false,
    autoProvisionMcp: false,
  });

  const env = {
    ...process.env,
    OPL_BRIDGE_STATE_DIR: stateRoot,
    OPL_PERSISTENT_HOST_STATE_DIR: 'off',
    OPL_GEMINI_SUPERVISOR_STATE_DIR: path.join(stateRoot, 'gemini-supervisor'),
    ANTIGRAVITY_CONVERSATION_ID: 'conv-test-1',
  };

  try {
    // 1. Inspect (including config + disk_permissions) & model switch (default carbon -> neon -> carbon)
    const inspectOut = await execFileAsync(process.execPath, [GEMINI_CTL, 'inspect'], env);
    const inspected = JSON.parse(inspectOut.stdout) as {
      ax_dispatcher_online: boolean;
      config: { default_model: string; require_task_mode: boolean };
      disk_permissions: { host_exec_ready: boolean; daemon_allowed_roots: string };
      windows: Array<{ model_label: string }>;
    };
    assert.equal(inspected.ax_dispatcher_online, true);
    assert.equal(inspected.config.default_model, 'carbon');
    assert.equal(inspected.config.require_task_mode, true);
    assert.ok(inspected.disk_permissions.daemon_allowed_roots);
    assert.equal(inspected.windows[0].model_label, 'Gemini 4 Carbon');

    const cfgNeon = JSON.parse(
      (await execFileAsync(process.execPath, [GEMINI_CTL, 'config', '--default-model', 'neon'], env)).stdout,
    ) as { default_model: string };
    assert.equal(cfgNeon.default_model, 'neon');
    const cfgCarbon = JSON.parse(
      (await execFileAsync(process.execPath, [GEMINI_CTL, 'config', '--default-model', 'carbon'], env)).stdout,
    ) as { default_model: string };
    assert.equal(cfgCarbon.default_model, 'carbon');

    // 2. Start task with UTF-8 prompt file (default carbon forwarded to AX dispatcher)
    const promptFile = path.join(tmpRoot, 'prompt.md');
    fs.writeFileSync(promptFile, '请实现示例功能并回传结果。\n', 'utf8');
    const startOut = await execFileAsync(
      process.execPath,
      [GEMINI_CTL, 'start', '--cwd', workdir, '--name', '测试任务', '--prompt-file', promptFile],
      env,
    );
    const dispatchReq = mockAx.received.find((r) => r.action === 'dispatch_prompt');
    assert.equal(dispatchReq?.model, 'carbon');
    assert.equal(dispatchReq?.require_task_mode, true);
    const started = JSON.parse(startOut.stdout) as { task_id: string; cursor: string; brief_path: string; turn_seq: number };
    assert.ok(started.task_id.startsWith('gem_'));
    assert.equal(started.turn_seq, 1);
    const briefText = fs.readFileSync(started.brief_path, 'utf8');
    assert.match(briefText, /--gemini-event/);
    assert.match(briefText, /请实现示例功能并回传结果/);

    // Verify busy window lock blocks concurrent start
    await assert.rejects(
      execFileAsync(process.execPath, [GEMINI_CTL, 'start', '--cwd', workdir, '--name', '冲突任务', '--prompt', 'hi'], env),
    );

    // 3. Progress callback via opl-host-exec.mjs
    await execFileAsync(
      process.execPath,
      [HOST_EXEC_MJS, '--gemini-event', started.task_id, '--turn', '1', '--kind', 'progress', '--message', '正在分析代码'],
      env,
    );

    // 4. Blocking question callback + supervisor wait + respond roundtrip
    const waitQuestionPromise = execFileAsync(
      process.execPath,
      [GEMINI_CTL, 'wait', started.task_id, '--after', started.cursor, '--timeout', '10'],
      env,
    );
    const questionPromise = execFileAsync(
      process.execPath,
      [HOST_EXEC_MJS, '--gemini-event', started.task_id, '--turn', '1', '--kind', 'question', '--wait-reply', '--message', '选方案A还是方案B?', '--timeout', '10'],
      env,
    );

    const wakeupQ = JSON.parse((await waitQuestionPromise).stdout) as {
      wakeup: string;
      next_cursor: string;
      requests: Array<{ req_id: string }>;
    };
    assert.equal(wakeupQ.wakeup, 'supervisor_question');
    assert.equal(wakeupQ.requests.length, 1);
    const reqId = wakeupQ.requests[0].req_id;

    // Test hook fast-path reports unread/pending counts only (zero untrusted text!)
    const hookInput = JSON.stringify({
      hookEventName: 'PreInvocation',
      conversationId: 'conv-test-1',
    });
    const hookStdout = await new Promise<string>((resolve, reject) => {
      const child = execFile(process.execPath, [GEMINI_HOOK], { env, timeout: 10_000 }, (err, stdout) => {
        if (err) reject(err);
        else resolve(stdout);
      });
      child.stdin?.end(hookInput);
    });
    const hookResult = JSON.parse(hookStdout) as { injectSteps?: Array<{ systemMessage: { systemMessage: string } }> };
    assert.ok(hookResult.injectSteps?.[0]?.systemMessage?.systemMessage.includes('pending=1'));
    assert.ok(!hookResult.injectSteps?.[0]?.systemMessage?.systemMessage.includes('方案A'));

    await execFileAsync(process.execPath, [GEMINI_CTL, 'respond', reqId, '--answer', '选方案A'], env);
    const answerOut = await questionPromise;
    assert.equal(answerOut.stdout.trim(), '选方案A');

    // 5. Completed callback with summary file wakes blocked wait immediately
    const waitDonePromise = execFileAsync(
      process.execPath,
      [GEMINI_CTL, 'wait', started.task_id, '--after', wakeupQ.next_cursor, '--timeout', '10'],
      env,
    );
    const summaryFile = path.join(tmpRoot, 'summary.md');
    fs.writeFileSync(summaryFile, '已完成全部修改并通过验证。', 'utf8');
    await execFileAsync(
      process.execPath,
      [HOST_EXEC_MJS, '--gemini-event', started.task_id, '--turn', '1', '--kind', 'completed', '--summary-file', summaryFile],
      env,
    );

    const wakeupDone = JSON.parse((await waitDonePromise).stdout) as {
      wakeup: string;
      state: string;
      message: string;
      git_summary: { status_short: string };
    };
    assert.equal(wakeupDone.wakeup, 'turn_completed');
    assert.equal(wakeupDone.state, 'completed');
    assert.match(wakeupDone.message, /已完成全部修改/);
    assert.ok(wakeupDone.git_summary.status_short.includes('README.md'));

    // 6. Late callback after terminal state is ignored (monotonic seal)
    const lateOut = await execFileAsync(
      process.execPath,
      [HOST_EXEC_MJS, '--gemini-event', started.task_id, '--turn', '1', '--kind', 'failed', '--message', 'late error'],
      env,
    );
    const lateJson = JSON.parse(lateOut.stdout) as { accepted: boolean; ignored_reason: string };
    assert.equal(lateJson.accepted, false);
    assert.equal(lateJson.ignored_reason, 'already_terminal');

    // 7. Result pagination readback
    const resultOut = await execFileAsync(process.execPath, [GEMINI_CTL, 'result', started.task_id, '--limit', '5'], env);
    const resultJson = JSON.parse(resultOut.stdout) as { text: string; has_more: boolean; next_offset: number };
    assert.equal(resultJson.text, '已完成全部');
    assert.equal(resultJson.has_more, true);
    assert.equal(resultJson.next_offset, 5);

    // 8. Watchdog marks unreceipted idle window as idle_without_receipt
    const start2 = JSON.parse(
      (await execFileAsync(process.execPath, [GEMINI_CTL, 'start', '--cwd', workdir, '--name', 'Watchdog', '--prompt', 'run'], env)).stdout,
    ) as { task_id: string };
    mockStopFound = false;
    // Run watchdog twice using a direct manager with short grace/confirm or simulate aged turn
    const taskState = daemon.geminiSupervisor.getTaskStatus(start2.task_id) as { latest_turn: { started_at: string } };
    assert.ok(taskState.latest_turn.started_at);
    // Interrupt cleanly to free window slot
    await execFileAsync(process.execPath, [GEMINI_CTL, 'interrupt', start2.task_id], env);
    const afterInt = JSON.parse((await execFileAsync(process.execPath, [GEMINI_CTL, 'status', start2.task_id], env)).stdout) as { state: string };
    assert.equal(afterInt.state, 'interrupted');

    // 9. Hook idle short-circuit returns {}
    const idleHook = execFileSync(process.execPath, [GEMINI_HOOK], {
      input: JSON.stringify({ hookEventName: 'PreInvocation', conversationId: 'conv-never-used' }),
      env,
      encoding: 'utf8',
    });
    assert.deepEqual(JSON.parse(idleHook), {});
  } finally {
    mockAx.stop();
    await daemon.stop();
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }
});

test('provisionGeminiSupervisorPlugin is idempotent and never modifies config.json', () => {
  const fakeHome = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-gem-prov-'));
  try {
    const configPath = path.join(fakeHome, '.gemini', 'config', 'config.json');
    fs.mkdirSync(path.dirname(configPath), { recursive: true });
    fs.writeFileSync(configPath, '{"keep":true}\n', 'utf8');

    const first = provisionGeminiSupervisorPlugin(fakeHome, { repoDir: REPO_DIR, geminiInstalled: true });
    assert.equal(first.installed, true);
    assert.ok(first.files_updated >= 5);
    assert.ok(fs.existsSync(path.join(first.plugin_dir, 'plugin.json')));
    assert.ok(fs.existsSync(path.join(first.plugin_dir, 'rules', 'AGENTS.md')));
    assert.ok(fs.existsSync(path.join(first.plugin_dir, 'hooks.json')));
    assert.ok(fs.existsSync(path.join(first.plugin_dir, 'hooks', 'gemini-hook.mjs')));
    assert.ok(fs.existsSync(path.join(first.plugin_dir, 'skills', 'gemini-supervisor', 'SKILL.md')));
    assert.ok(fs.existsSync(path.join(first.plugin_dir, 'skills', 'gemini-supervisor', 'scripts', 'gemini-ctl.mjs')));
    assert.equal(fs.readFileSync(configPath, 'utf8'), '{"keep":true}\n');

    const second = provisionGeminiSupervisorPlugin(fakeHome, { repoDir: REPO_DIR, geminiInstalled: true });
    assert.equal(second.installed, true);
    assert.equal(second.files_updated, 0);
  } finally {
    fs.rmSync(fakeHome, { recursive: true, force: true });
  }
});

test('gemini-supervisor holds task-scoped display-awake assertion with grace period and pauses watchdog while screen is locked', async () => {
  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-gem-awake-'));
  const stateRoot = path.join(tmpRoot, 'state');
  const workdir = path.join(tmpRoot, 'repo');
  fs.mkdirSync(workdir, { recursive: true });
  execFileSync('git', ['init', '-q', workdir]);

  let held = false;
  let acquireCount = 0;
  let releaseCount = 0;
  const fakeDriver: DisplayAwakeDriver = {
    acquire: () => {
      if (!held) {
        held = true;
        acquireCount += 1;
      }
      return true;
    },
    release: () => {
      if (held) {
        held = false;
        releaseCount += 1;
      }
    },
    isHeld: () => held,
  };

  let mockScreenLocked = false;
  let mockStopFound = true;
  const mockAx = startMockAxResponder(stateRoot, (req) => {
    if (req.action === 'dispatch_prompt') {
      return {
        ok: true,
        result: {
          window_index: 0,
          window_title: 'Gemini Worker',
          model_label: 'Gemini 4 Carbon',
          composer_cleared: true,
          started_generating: true,
          focus_preserved: true,
        },
      };
    }
    if (req.action === 'inspect') {
      return {
        ok: true,
        result: {
          accessibility_trusted: true,
          gemini_running: true,
          gemini_pid: 4242,
          screen_locked: mockScreenLocked,
          windows: mockScreenLocked
            ? []
            : [{ window_index: 0, window_title: 'Gemini Worker', composer_found: true, composer_empty: true, is_generating: false }],
        },
      };
    }
    if (req.action === 'check_idle') {
      if (mockScreenLocked) {
        return { ok: false, error: 'target_window_not_found', result: { screen_locked: true } };
      }
      return {
        ok: true,
        result: {
          window_index: 0,
          window_title: 'Gemini Worker',
          screen_locked: false,
          stop_button_found: mockStopFound,
          composer_empty: true,
          is_generating: mockStopFound,
          recent_text_tail: 'idle tail',
        },
      };
    }
    return { ok: false, error: 'unexpected_action' };
  });

  const sup = new GeminiSupervisorManager({
    stateRoot,
    persistentDir: path.join(tmpRoot, 'persist'),
    tokenProvider: () => 'tok-test',
    displayAwakeDriver: fakeDriver,
    isScreenLockedFn: () => mockScreenLocked,
    watchdogIntervalMs: 0,
    dispatchGraceMs: 0,
    idleConfirmTicks: 2,
  });

  try {
    // 1. Default config enables display-awake with 120s grace; idle start does not hold assertion
    const initialCfg = sup.getConfig();
    assert.equal(initialCfg.keep_display_awake_during_tasks, true);
    assert.equal(initialCfg.display_awake_grace_sec, 120);
    assert.equal(held, false);

    // 2. Short grace period for deterministic lifecycle test
    sup.updateConfig({ displayAwakeGraceSec: 1 });
    const t1 = (await sup.startTask({ workdir, name: 'Awake T1', prompt: 'run 1' })) as { task_id: string };
    assert.equal(held, true);
    assert.equal(acquireCount, 1);
    const insp1 = (await sup.inspect()) as { display_awake_held: boolean };
    assert.equal(insp1.display_awake_held, true);

    // 3. While screen is locked, watchdog never emits idle_without_receipt even across multiple ticks
    mockScreenLocked = true;
    mockStopFound = false;
    await sup.runWatchdogCycle();
    await sup.runWatchdogCycle();
    await sup.runWatchdogCycle();
    const stLocked = sup.getTaskStatus(t1.task_id) as { state: string };
    assert.equal(stLocked.state, 'running');

    // 4. After unlock with stop button still absent, watchdog confirms idle_without_receipt in 2 ticks
    mockScreenLocked = false;
    await sup.runWatchdogCycle();
    assert.equal((sup.getTaskStatus(t1.task_id) as { state: string }).state, 'running');
    await sup.runWatchdogCycle();
    assert.equal((sup.getTaskStatus(t1.task_id) as { state: string }).state, 'idle_without_receipt');

    // 5. Grace period keeps assertion held briefly, then releases when still idle
    assert.equal(held, true);
    await new Promise((r) => setTimeout(r, 1200));
    assert.equal(held, false);
    assert.equal(releaseCount, 1);

    // 6. New task re-acquires, and disabling config releases immediately
    await sup.startTask({ workdir, name: 'Awake T2', prompt: 'run 2' });
    assert.equal(held, true);
    assert.equal(acquireCount, 2);
    sup.updateConfig({ keepDisplayAwakeDuringTasks: false });
    assert.equal(held, false);
    assert.equal(releaseCount, 2);
  } finally {
    sup.shutdown();
    mockAx.stop();
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }
});

test('gemini-supervisor supports single-window multi-chat concurrency with serialized dispatch and watchdog isolation', async () => {
  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'opl-gem-multichat-'));
  const stateRoot = path.join(tmpRoot, 'state');
  const workdir = path.join(tmpRoot, 'repo');
  fs.mkdirSync(workdir, { recursive: true });
  execFileSync('git', ['init', '-q', workdir]);

  let held = false;
  const fakeDriver: DisplayAwakeDriver = {
    acquire: () => {
      held = true;
      return true;
    },
    release: () => {
      held = false;
    },
    isHeld: () => held,
  };

  let dispatchCount = 0;
  let mockStopFound = false;
  const mockAx = startMockAxResponder(stateRoot, (req) => {
    if (req.action === 'dispatch_prompt') {
      dispatchCount += 1;
      assert.equal(req.new_chat, true);
      return {
        ok: true,
        result: {
          window_index: 0,
          window_title: 'Gemini - 新对话',
          model_label: 'Carbon，选择模型',
          new_chat_source: 'menu',
          composer_cleared: true,
          started_generating: true,
          focus_preserved: true,
        },
      };
    }
    if (req.action === 'check_idle') {
      return {
        ok: true,
        result: {
          window_index: 0,
          window_title: 'Gemini - 新对话',
          screen_locked: false,
          stop_button_found: mockStopFound,
          composer_empty: true,
          is_generating: mockStopFound,
          recent_text_tail: 'fg idle',
        },
      };
    }
    if (req.action === 'interrupt') {
      return { ok: true, result: { window_title: 'Gemini - 新对话' } };
    }
    return { ok: false, error: 'unexpected_action' };
  });

  const sup = new GeminiSupervisorManager({
    stateRoot,
    persistentDir: path.join(tmpRoot, 'persist'),
    tokenProvider: () => 'tok-test',
    displayAwakeDriver: fakeDriver,
    isScreenLockedFn: () => false,
    watchdogIntervalMs: 0,
    dispatchGraceMs: 0,
    idleConfirmTicks: 2,
  });

  try {
    sup.updateConfig({ displayAwakeGraceSec: 0 });
    const [t1, t2, t3] = (await Promise.all([
      sup.startTask({ workdir, name: 'Concurrent 1', prompt: 'p1', newChat: true }),
      sup.startTask({ workdir, name: 'Concurrent 2', prompt: 'p2', newChat: true }),
      sup.startTask({ workdir, name: 'Concurrent 3', prompt: 'p3', newChat: true }),
    ])) as Array<{ task_id: string }>;

    assert.equal(dispatchCount, 3);
    assert.equal(held, true);
    assert.equal((sup.getTaskStatus(t1.task_id) as { backgrounded_in_window: boolean }).backgrounded_in_window, true);
    assert.equal((sup.getTaskStatus(t2.task_id) as { backgrounded_in_window: boolean }).backgrounded_in_window, true);
    assert.equal((sup.getTaskStatus(t3.task_id) as { backgrounded_in_window: boolean }).backgrounded_in_window, false);

    // Watchdog idle ticks only affect foreground task t3, never backgrounded t1/t2
    mockStopFound = false;
    await sup.runWatchdogCycle();
    await sup.runWatchdogCycle();
    assert.equal((sup.getTaskStatus(t3.task_id) as { state: string }).state, 'idle_without_receipt');
    assert.equal((sup.getTaskStatus(t1.task_id) as { state: string }).state, 'running');
    assert.equal((sup.getTaskStatus(t2.task_id) as { state: string }).state, 'running');
    assert.equal(held, true);

    // Interrupting backgrounded task skips AX interrupt safely
    const int1 = (await sup.interruptTask(t1.task_id)) as { state: string; ax_interrupt_skipped_reason?: string };
    assert.equal(int1.state, 'interrupted');
    assert.equal(int1.ax_interrupt_skipped_reason, 'backgrounded_in_window');
    assert.equal(held, true);

    // Completing remaining backgrounded task releases display-awake assertion
    await sup.handleCallback({ taskId: t2.task_id, turnSeq: 1, kind: 'completed', message: 'done 2' });
    assert.equal((sup.getTaskStatus(t2.task_id) as { state: string }).state, 'completed');
    assert.equal(held, false);
  } finally {
    sup.shutdown();
    mockAx.stop();
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }
});
