import { getRegisteredBackendIds } from './backends.ts';
import { requestDaemon } from './daemon-client.ts';
import { JobManager } from './job-store.ts';
import {
  isExecutedDirectly,
  negotiateProtocolVersion,
  readPackageVersion,
  sendJsonRpc,
  startMcpStdioLoop,
} from './mcp-stdio-bridge.ts';
import { executeRunnerTool, type RunnerToolArgs } from './runner-core.ts';

interface JsonRpcRequest {
  jsonrpc?: string;
  id?: string | number | null;
  method?: string;
  params?: Record<string, unknown>;
}

export interface McpToolResult {
  content: Array<{ type: 'text'; text: string }>;
  isError?: boolean;
}

export const SERVER_INFO = {
  name: 'opl-agent-runner',
  version: readPackageVersion(import.meta.url),
};

let localJobManager: JobManager | null = null;

function getLocalJobManager(): JobManager {
  return (localJobManager ??= new JobManager());
}

function strProp(title: string, description: string, extra?: Record<string, unknown>) {
  return { type: 'string', title, description, ...extra };
}
function intProp(title: string, description: string, minimum: number, maximum: number) {
  return { type: 'integer', minimum, maximum, title, description };
}
function boolProp(title: string, description: string) {
  return { type: 'boolean', title, description };
}
function roAnn() {
  return { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false };
}
function rwAnn(idempotentHint = false, openWorldHint = false) {
  return { readOnlyHint: false, destructiveHint: false, idempotentHint, openWorldHint };
}
function runnerTool(
  name: string,
  title: string,
  description: string,
  annotations: Record<string, boolean>,
  properties: Record<string, unknown>,
  required?: string[],
) {
  return {
    name,
    title,
    description,
    annotations,
    inputSchema: {
      type: 'object',
      properties,
      ...(required?.length ? { required } : {}),
      additionalProperties: false,
    },
  };
}
function threadIdProp() {
  return strProp('Codex 会话编号', '目标 Codex 会话 UUID 或 codex://threads/<id>。');
}

export function buildRunnerTools(backendIds: string[]) {
  return [
    runnerTool('list_backends', '查看本机可用的任务助手', '查看本机可用的本地编码助手后端（如 Codex、Claude Code、Antigravity 及已配置的自定义 CLI）。', roAnn(), {}),
    runnerTool(
      'start_agent_job',
      '派发一项中文任务',
      '把写清楚的中文任务交给本机助手异步执行，并立即返回任务进度入口。任务会在指定项目目录中运行，可能按该助手自身的权限设置读取或修改文件。Codex 可直接续接已有桌面会话。',
      rwAnn(false, true),
      {
        backend: strProp('执行助手', '选择本机已安装或已配置的执行助手。', { enum: backendIds }),
        workdir: strProp('项目目录', '任务实际运行的项目绝对路径。'),
        prompt: strProp('中文任务说明', '用简单、明确的中文写出目标、范围和完成标准。直接写任务内容，不要写函数名或机器格式。'),
        sandbox: strProp('Codex 文件权限', '仅对 Codex 生效，默认只允许在项目目录内读写。', { enum: ['read-only', 'workspace-write', 'danger-full-access'] }),
        model: strProp('模型', '可选模型名称，仅在对应助手支持时生效。'),
        reasoning_effort: strProp('Codex 推理强度', '可选设置，仅对 Codex 生效。', { enum: ['low', 'medium', 'high', 'xhigh', 'max'] }),
        thread_id: strProp('已有 Codex 会话', '可选的 Codex 桌面会话编号，用于在原会话中继续任务。'),
        profile: strProp('后端配置名（profile）', '可选的后端配置名，仅对支持 profile 参数的后端生效。'),
        timeout_sec: intProp('可选最长运行时间', '可选硬超时秒数；默认 0（不设硬超时，由你通过 get_job_status 的 idle_sec/log_bytes 与输出尾部主动判断是否卡住，必要时用 cancel_job 或 codex_steer_thread 介入）；传入正整数（如 3600）则启用上限，最高 86400 秒。', 0, 86400),
        auto_archive: boolProp('完成后自动归档 Codex 会话', '仅对 Codex app-server 任务生效。未传入 thread_id 新建会话时默认 true（运行期间可在 Codex Desktop / OPL Link 实时查看，成功完成后自动归档避免堆积侧栏，可通过环境变量 OPL_CODEX_AUTO_ARCHIVE=0 关闭）；传入 thread_id 续接已有会话时默认 false；任务失败、取消或超时不会自动归档。'),
      },
      ['backend', 'workdir', 'prompt'],
    ),
    runnerTool(
      'get_job_status',
      '查看任务进度',
      '查看任务状态、已运行时长（elapsed_sec）、距上次输出空闲秒数（idle_sec）、日志字节数、Codex 会话入口与最近输出，用于主动判断是否卡住。',
      roAnn(),
      {
        job_id: strProp('任务编号', '派发任务后返回的编号。'),
        tail_lines: intProp('输出行数', '要查看的最近输出行数，默认 30 行。', 1, 500),
      },
      ['job_id'],
    ),
    runnerTool(
      'get_job_output',
      '查看任务详细输出',
      '读取任务的详细运行输出，并可查看项目改动摘要。',
      roAnn(),
      {
        job_id: strProp('任务编号', '派发任务后返回的编号。'),
        tail_lines: intProp('输出行数', '要查看的最近输出行数，默认 200 行。', 1, 1000),
        include_git_diff: boolProp('包含改动摘要', '同时查看项目当前状态与改动统计。'),
      },
      ['job_id'],
    ),
    runnerTool(
      'list_jobs',
      '列出最近任务',
      '列出本地保存的最近任务，包括 MCP 重启前已完成的任务。',
      roAnn(),
      { limit: intProp('返回数量', '最多返回的任务数量，默认 20 个。', 1, 100) },
    ),
    runnerTool(
      'cancel_job',
      '停止正在运行的任务',
      '停止指定的运行中任务。Codex 会话会收到中断请求。',
      rwAnn(true, false),
      { job_id: strProp('任务编号', '要停止的任务编号。') },
      ['job_id'],
    ),
    runnerTool(
      'codex_list_threads',
      '列出本机全部 Codex 会话',
      '列出本机 Codex 桌面端、CLI 与 app-server 中的全部会话（支持按目录、标题关键词、归档状态筛选，并标注内存已加载状态）。只读操作，不会与 Codex 桌面端冲突。',
      roAnn(),
      {
        cwd: strProp('项目目录筛选', '可选的精确工作目录绝对路径。'),
        search: strProp('标题关键词', '可选的会话标题子串筛选。'),
        archived: boolProp('是否仅看已归档', '设为 true 时仅列出已归档会话；省略或 false 时列出活跃未归档会话。'),
        limit: intProp('返回数量', '最多返回的会话数，默认 20 个。', 1, 100),
        cursor: strProp('分页游标', '上次调用返回的 next_cursor。'),
        sort_key: strProp('排序字段', '可选排序依据。', { enum: ['created_at', 'updated_at', 'recency_at', 'section_position'] }),
        sort_direction: strProp('排序方向', '可选升序或降序，默认降序。', { enum: ['asc', 'desc'] }),
        include_loaded: boolProp('包含内存加载状态', '是否同时查询 thread/loaded/list 标记当前加载中的会话（默认 true）。'),
      },
    ),
    runnerTool(
      'codex_read_thread',
      '查看指定 Codex 会话详情',
      '只读查看任意 Codex 会话（支持纯 UUID 或 codex://threads/<id>）的元数据、运行状态、当前进行中的 turn_id 及最近多轮消息摘要，不抢占写入锁。',
      roAnn(),
      {
        thread_id: strProp('Codex 会话编号', 'Codex 会话 UUID 或 codex://threads/<id>。'),
        include_turns: boolProp('包含回合记录', '是否返回最近回合与消息摘要（默认 true）。'),
        max_turns: intProp('最多回合数', '返回的最近回合数量上限（默认 10）。', 1, 50),
        max_chars_per_item: intProp('单条截断长度', '每条消息或命令输出的最大字符数（默认 2000）。', 200, 20000),
      },
      ['thread_id'],
    ),
    runnerTool(
      'codex_steer_thread',
      '向运行中的 Codex 会话发中途干预',
      '通过 turn/steer 向正在执行中的 Codex 回合注入补充指示或纠偏意见（省略 expected_turn_id 时会自动检测当前运行中的回合）。',
      rwAnn(),
      {
        thread_id: threadIdProp(),
        prompt: strProp('干预指示', '要注入当前运行回合的中文或英文补充说明。'),
        expected_turn_id: strProp('目标回合编号', '可选的当前活跃 turn_id；省略时自动查找。'),
      },
      ['thread_id', 'prompt'],
    ),
    runnerTool(
      'codex_interrupt_thread',
      '中断 Codex 会话当前回合',
      '通过 turn/interrupt 中断任意 Codex 会话正在执行的回合（省略 turn_id 时会自动检测当前运行中的回合）。',
      rwAnn(true, false),
      {
        thread_id: threadIdProp(),
        turn_id: strProp('目标回合编号', '可选的当前活跃 turn_id；省略时自动查找。'),
      },
      ['thread_id'],
    ),
    runnerTool(
      'codex_manage_thread',
      '管理 Codex 会话生命周期',
      '对任意 Codex 会话执行重命名（rename）、归档（archive）、取消归档（unarchive）、分叉新建分支会话（fork）或取消订阅释放内存（unsubscribe）。',
      rwAnn(),
      {
        action: strProp('管理动作', '要执行的会话生命周期操作。', { enum: ['rename', 'archive', 'unarchive', 'fork', 'unsubscribe'] }),
        thread_id: threadIdProp(),
        name: strProp('新会话标题', 'action="rename" 时必填的新标题。'),
        cwd: strProp('分叉工作目录', 'action="fork" 时可选覆盖新会话的工作目录。'),
        model: strProp('分叉模型', 'action="fork" 时可选覆盖新会话模型。'),
        sandbox: strProp('分叉文件权限', 'action="fork" 时可选覆盖沙盒权限。', { enum: ['read-only', 'workspace-write', 'danger-full-access'] }),
        last_turn_id: strProp('分叉截止回合', 'action="fork" 时可选保留到的最后回合编号（含）。'),
        before_turn_id: strProp('分叉排除起始回合', 'action="fork" 时可选排除该回合及之后所有回合。'),
      },
      ['action', 'thread_id'],
    ),
  ];
}

export async function resolveDynamicBackendIds(): Promise<string[]> {
  const fallback = getRegisteredBackendIds();
  if ((process.env.OPL_DAEMON_MODE || 'auto').toLowerCase() === 'off') return fallback;
  try {
    const remote = await requestDaemon(
      { action: 'tool', name: 'list_backends', args: {} },
      { timeoutMs: 1200 },
    );
    if (remote && !remote.unavailable && remote.response?.ok) {
      const backends = (remote.response.result as { backends?: Array<{ id?: unknown }> } | undefined)?.backends;
      if (Array.isArray(backends)) {
        const ids = backends.map((item) => (typeof item?.id === 'string' ? item.id.trim() : '')).filter(Boolean);
        if (ids.length > 0) return [...new Set(ids)];
      }
    }
  } catch {
    // Fall back to local backend registry if daemon is offline or unreachable
  }
  return fallback;
}

export function toolTextResult(data: unknown, isError = false): McpToolResult {
  return {
    content: [{ type: 'text', text: typeof data === 'string' ? data : JSON.stringify(data, null, 2) }],
    ...(isError ? { isError: true } : {}),
  };
}

export async function handleRunnerToolCall(name: string, args: RunnerToolArgs = {}): Promise<McpToolResult> {
  const daemonMode = (process.env.OPL_DAEMON_MODE || 'auto').toLowerCase();
  if (daemonMode !== 'off') {
    const remote = await requestDaemon({ action: 'tool', name, args });
    if (remote && !remote.unavailable) {
      if (!remote.response?.ok) throw new Error(remote.response?.error || 'Daemon tool execution failed');
      const data = remote.response.result;
      return toolTextResult(
        name === 'list_backends' && data && typeof data === 'object'
          ? { ...(data as Record<string, unknown>), execution_mode: 'daemon', daemon_transport: remote.transport, daemon_pid: remote.daemonPid }
          : data,
      );
    }
    if (daemonMode === 'required') {
      throw new Error(
        `opl-agent-daemon is not reachable (${remote?.unavailable ? remote.error : 'no active daemon'}). Start it outside the sandbox with "npm run daemon:install" or "npm run start:daemon".`,
      );
    }
  }

  const data = await executeRunnerTool(getLocalJobManager(), name, args);
  return toolTextResult(
    name === 'list_backends' && data && typeof data === 'object'
      ? { ...(data as Record<string, unknown>), execution_mode: 'local_in_process', daemon_transport: null, daemon_pid: null }
      : data,
  );
}

async function handleRequest(msg: JsonRpcRequest): Promise<void> {
  if (!msg || typeof msg !== 'object' || msg.id === undefined || msg.id === null) return;
  const { id, method, params } = msg;
  try {
    switch (method) {
      case 'initialize':
        return sendJsonRpc(id, {
          protocolVersion: negotiateProtocolVersion(params?.protocolVersion),
          capabilities: { tools: {} },
          serverInfo: SERVER_INFO,
        });
      case 'ping':
        return sendJsonRpc(id, {});
      case 'tools/list': {
        if ((process.env.OPL_DAEMON_MODE || 'auto').toLowerCase() !== 'off') {
          const daemonTools = await requestDaemon(
            { action: 'list_tools', profile: 'runner' },
            { timeoutMs: 3000, connectRetryMs: 1500 },
          ).catch(() => null);
          const tools = (daemonTools && !daemonTools.unavailable && daemonTools.response.ok
            ? (daemonTools.response.result as { tools?: unknown[] } | undefined)?.tools
            : undefined);
          if (Array.isArray(tools)) return sendJsonRpc(id, { tools });
        }
        return sendJsonRpc(id, { tools: buildRunnerTools(await resolveDynamicBackendIds()) });
      }
      case 'tools/call': {
        try {
          const result = await handleRunnerToolCall(String(params?.name || ''), (params?.arguments || {}) as RunnerToolArgs);
          return sendJsonRpc(id, result);
        } catch (err) {
          return sendJsonRpc(id, toolTextResult({ error: err instanceof Error ? err.message : String(err) }, true));
        }
      }
      default:
        return sendJsonRpc(id, null, { code: -32601, message: `Method not found: ${String(method)}` });
    }
  } catch (err) {
    sendJsonRpc(id, null, { code: -32603, message: (err instanceof Error ? err.message : String(err)) || 'Internal error' });
  }
}

if (isExecutedDirectly(import.meta.url)) {
  startMcpStdioLoop((line) => {
    try {
      void handleRequest(JSON.parse(line) as JsonRpcRequest);
    } catch (err) {
      process.stderr.write(`[opl-agent-runner] Invalid JSON line: ${err instanceof Error ? err.message : String(err)}\n`);
    }
  });
}
