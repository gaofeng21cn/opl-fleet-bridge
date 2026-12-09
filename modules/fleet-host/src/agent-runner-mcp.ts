import fs from 'node:fs';
import readline from 'node:readline';
import { fileURLToPath } from 'node:url';
import { getRegisteredBackendIds } from './backends.ts';
import { requestDaemon } from './daemon-client.ts';
import { JobManager } from './job-store.ts';
import { executeRunnerTool } from './runner-core.ts';
import type { RunnerToolArgs } from './runner-core.ts';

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

const PACKAGE_VERSION = (() => {
  try {
    const pkg = JSON.parse(fs.readFileSync(new URL('../package.json', import.meta.url), 'utf8')) as { version?: unknown };
    return typeof pkg.version === 'string' && pkg.version.trim() ? pkg.version.trim() : '1.0.18';
  } catch {
    return '1.0.18';
  }
})();

export const SERVER_INFO = {
  name: 'opl-agent-runner',
  version: PACKAGE_VERSION,
};

const SUPPORTED_PROTOCOL_VERSION = '2024-11-05';
let localJobManager: JobManager | null = null;

function getLocalJobManager(): JobManager {
  if (!localJobManager) {
    localJobManager = new JobManager();
  }
  return localJobManager;
}

export function buildRunnerTools(backendIds: string[]) {
  return [
    {
      name: 'list_backends',
      title: '查看本机可用的任务助手',
      description: '查看本机可用的本地编码助手后端（如 Codex、Claude Code、Antigravity 及已配置的自定义 CLI）。',
      annotations: {
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false,
      },
      inputSchema: {
        type: 'object',
        properties: {},
        additionalProperties: false,
      },
    },
    {
      name: 'start_agent_job',
      title: '派发一项中文任务',
      description:
        '把写清楚的中文任务交给本机助手异步执行，并立即返回任务进度入口。任务会在指定项目目录中运行，可能按该助手自身的权限设置读取或修改文件。Codex 可直接续接已有桌面会话。',
      annotations: {
        readOnlyHint: false,
        destructiveHint: false,
        idempotentHint: false,
        openWorldHint: true,
      },
      inputSchema: {
        type: 'object',
        properties: {
          backend: {
            type: 'string',
            enum: backendIds,
            title: '执行助手',
            description: '选择本机已安装或已配置的执行助手。',
          },
          workdir: {
            type: 'string',
            title: '项目目录',
            description: '任务实际运行的项目绝对路径。',
          },
          prompt: {
            type: 'string',
            title: '中文任务说明',
            description: '用简单、明确的中文写出目标、范围和完成标准。直接写任务内容，不要写函数名或机器格式。',
          },
          sandbox: {
            type: 'string',
            enum: ['read-only', 'workspace-write', 'danger-full-access'],
            title: 'Codex 文件权限',
            description: '仅对 Codex 生效，默认只允许在项目目录内读写。',
          },
          model: {
            type: 'string',
            title: '模型',
            description: '可选模型名称，仅在对应助手支持时生效。',
          },
          reasoning_effort: {
            type: 'string',
            enum: ['low', 'medium', 'high', 'xhigh', 'max'],
            title: 'Codex 推理强度',
            description: '可选设置，仅对 Codex 生效。',
          },
          thread_id: {
            type: 'string',
            title: '已有 Codex 会话',
            description: '可选的 Codex 桌面会话编号，用于在原会话中继续任务。',
          },
          profile: {
            type: 'string',
            title: '后端配置名（profile）',
            description: '可选的后端配置名，仅对支持 profile 参数的后端生效。',
          },
          timeout_sec: {
            type: 'integer',
            minimum: 0,
            maximum: 86400,
            title: '可选最长运行时间',
            description:
              '可选硬超时秒数；默认 0（不设硬超时，由你通过 get_job_status 的 idle_sec/log_bytes 与输出尾部主动判断是否卡住，必要时用 cancel_job 或 codex_steer_thread 介入）；传入正整数（如 3600）则启用上限，最高 86400 秒。',
          },
          auto_archive: {
            type: 'boolean',
            title: '完成后自动归档 Codex 会话',
            description:
              '仅对 Codex app-server 任务生效。未传入 thread_id 新建会话时默认 true（运行期间可在 Codex Desktop / OPL Link 实时查看，成功完成后自动归档避免堆积侧栏，可通过环境变量 OPL_CODEX_AUTO_ARCHIVE=0 关闭）；传入 thread_id 续接已有会话时默认 false；任务失败、取消或超时不会自动归档。',
          },
        },
        required: ['backend', 'workdir', 'prompt'],
        additionalProperties: false,
      },
    },
    {
      name: 'get_job_status',
      title: '查看任务进度',
      description: '查看任务状态、已运行时长（elapsed_sec）、距上次输出空闲秒数（idle_sec）、日志字节数、Codex 会话入口与最近输出，用于主动判断是否卡住。',
      annotations: {
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false,
      },
      inputSchema: {
        type: 'object',
        properties: {
          job_id: {
            type: 'string',
            title: '任务编号',
            description: '派发任务后返回的编号。',
          },
          tail_lines: {
            type: 'integer',
            minimum: 1,
            maximum: 500,
            title: '输出行数',
            description: '要查看的最近输出行数，默认 30 行。',
          },
        },
        required: ['job_id'],
        additionalProperties: false,
      },
    },
    {
      name: 'get_job_output',
      title: '查看任务详细输出',
      description: '读取任务的详细运行输出，并可查看项目改动摘要。',
      annotations: {
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false,
      },
      inputSchema: {
        type: 'object',
        properties: {
          job_id: {
            type: 'string',
            title: '任务编号',
            description: '派发任务后返回的编号。',
          },
          tail_lines: {
            type: 'integer',
            minimum: 1,
            maximum: 1000,
            title: '输出行数',
            description: '要查看的最近输出行数，默认 200 行。',
          },
          include_git_diff: {
            type: 'boolean',
            title: '包含改动摘要',
            description: '同时查看项目当前状态与改动统计。',
          },
        },
        required: ['job_id'],
        additionalProperties: false,
      },
    },
    {
      name: 'list_jobs',
      title: '列出最近任务',
      description: '列出本地保存的最近任务，包括 MCP 重启前已完成的任务。',
      annotations: {
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false,
      },
      inputSchema: {
        type: 'object',
        properties: {
          limit: {
            type: 'integer',
            minimum: 1,
            maximum: 100,
            title: '返回数量',
            description: '最多返回的任务数量，默认 20 个。',
          },
        },
        additionalProperties: false,
      },
    },
    {
      name: 'cancel_job',
      title: '停止正在运行的任务',
      description: '停止指定的运行中任务。Codex 会话会收到中断请求。',
      annotations: {
        readOnlyHint: false,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false,
      },
      inputSchema: {
        type: 'object',
        properties: {
          job_id: {
            type: 'string',
            title: '任务编号',
            description: '要停止的任务编号。',
          },
        },
        required: ['job_id'],
        additionalProperties: false,
      },
    },
    {
      name: 'codex_list_threads',
      title: '列出本机全部 Codex 会话',
      description:
        '列出本机 Codex 桌面端、CLI 与 app-server 中的全部会话（支持按目录、标题关键词、归档状态筛选，并标注内存已加载状态）。只读操作，不会与 Codex 桌面端冲突。',
      annotations: {
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false,
      },
      inputSchema: {
        type: 'object',
        properties: {
          cwd: {
            type: 'string',
            title: '项目目录筛选',
            description: '可选的精确工作目录绝对路径。',
          },
          search: {
            type: 'string',
            title: '标题关键词',
            description: '可选的会话标题子串筛选。',
          },
          archived: {
            type: 'boolean',
            title: '是否仅看已归档',
            description: '设为 true 时仅列出已归档会话；省略或 false 时列出活跃未归档会话。',
          },
          limit: {
            type: 'integer',
            minimum: 1,
            maximum: 100,
            title: '返回数量',
            description: '最多返回的会话数，默认 20 个。',
          },
          cursor: {
            type: 'string',
            title: '分页游标',
            description: '上次调用返回的 next_cursor。',
          },
          sort_key: {
            type: 'string',
            enum: ['created_at', 'updated_at', 'recency_at', 'section_position'],
            title: '排序字段',
            description: '可选排序依据。',
          },
          sort_direction: {
            type: 'string',
            enum: ['asc', 'desc'],
            title: '排序方向',
            description: '可选升序或降序，默认降序。',
          },
          include_loaded: {
            type: 'boolean',
            title: '包含内存加载状态',
            description: '是否同时查询 thread/loaded/list 标记当前加载中的会话（默认 true）。',
          },
        },
        additionalProperties: false,
      },
    },
    {
      name: 'codex_read_thread',
      title: '查看指定 Codex 会话详情',
      description:
        '只读查看任意 Codex 会话（支持纯 UUID 或 codex://threads/<id>）的元数据、运行状态、当前进行中的 turn_id 及最近多轮消息摘要，不抢占写入锁。',
      annotations: {
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false,
      },
      inputSchema: {
        type: 'object',
        properties: {
          thread_id: {
            type: 'string',
            title: 'Codex 会话编号',
            description: 'Codex 会话 UUID 或 codex://threads/<id>。',
          },
          include_turns: {
            type: 'boolean',
            title: '包含回合记录',
            description: '是否返回最近回合与消息摘要（默认 true）。',
          },
          max_turns: {
            type: 'integer',
            minimum: 1,
            maximum: 50,
            title: '最多回合数',
            description: '返回的最近回合数量上限（默认 10）。',
          },
          max_chars_per_item: {
            type: 'integer',
            minimum: 200,
            maximum: 20000,
            title: '单条截断长度',
            description: '每条消息或命令输出的最大字符数（默认 2000）。',
          },
        },
        required: ['thread_id'],
        additionalProperties: false,
      },
    },
    {
      name: 'codex_steer_thread',
      title: '向运行中的 Codex 会话发中途干预',
      description:
        '通过 turn/steer 向正在执行中的 Codex 回合注入补充指示或纠偏意见（省略 expected_turn_id 时会自动检测当前运行中的回合）。',
      annotations: {
        readOnlyHint: false,
        destructiveHint: false,
        idempotentHint: false,
        openWorldHint: false,
      },
      inputSchema: {
        type: 'object',
        properties: {
          thread_id: {
            type: 'string',
            title: 'Codex 会话编号',
            description: '目标 Codex 会话 UUID 或 codex://threads/<id>。',
          },
          prompt: {
            type: 'string',
            title: '干预指示',
            description: '要注入当前运行回合的中文或英文补充说明。',
          },
          expected_turn_id: {
            type: 'string',
            title: '目标回合编号',
            description: '可选的当前活跃 turn_id；省略时自动查找。',
          },
        },
        required: ['thread_id', 'prompt'],
        additionalProperties: false,
      },
    },
    {
      name: 'codex_interrupt_thread',
      title: '中断 Codex 会话当前回合',
      description:
        '通过 turn/interrupt 中断任意 Codex 会话正在执行的回合（省略 turn_id 时会自动检测当前运行中的回合）。',
      annotations: {
        readOnlyHint: false,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false,
      },
      inputSchema: {
        type: 'object',
        properties: {
          thread_id: {
            type: 'string',
            title: 'Codex 会话编号',
            description: '目标 Codex 会话 UUID 或 codex://threads/<id>。',
          },
          turn_id: {
            type: 'string',
            title: '目标回合编号',
            description: '可选的当前活跃 turn_id；省略时自动查找。',
          },
        },
        required: ['thread_id'],
        additionalProperties: false,
      },
    },
    {
      name: 'codex_manage_thread',
      title: '管理 Codex 会话生命周期',
      description:
        '对任意 Codex 会话执行重命名（rename）、归档（archive）、取消归档（unarchive）、分叉新建分支会话（fork）或取消订阅释放内存（unsubscribe）。',
      annotations: {
        readOnlyHint: false,
        destructiveHint: false,
        idempotentHint: false,
        openWorldHint: false,
      },
      inputSchema: {
        type: 'object',
        properties: {
          action: {
            type: 'string',
            enum: ['rename', 'archive', 'unarchive', 'fork', 'unsubscribe'],
            title: '管理动作',
            description: '要执行的会话生命周期操作。',
          },
          thread_id: {
            type: 'string',
            title: 'Codex 会话编号',
            description: '目标 Codex 会话 UUID 或 codex://threads/<id>。',
          },
          name: {
            type: 'string',
            title: '新会话标题',
            description: 'action="rename" 时必填的新标题。',
          },
          cwd: {
            type: 'string',
            title: '分叉工作目录',
            description: 'action="fork" 时可选覆盖新会话的工作目录。',
          },
          model: {
            type: 'string',
            title: '分叉模型',
            description: 'action="fork" 时可选覆盖新会话模型。',
          },
          sandbox: {
            type: 'string',
            enum: ['read-only', 'workspace-write', 'danger-full-access'],
            title: '分叉文件权限',
            description: 'action="fork" 时可选覆盖沙盒权限。',
          },
          last_turn_id: {
            type: 'string',
            title: '分叉截止回合',
            description: 'action="fork" 时可选保留到的最后回合编号（含）。',
          },
          before_turn_id: {
            type: 'string',
            title: '分叉排除起始回合',
            description: 'action="fork" 时可选排除该回合及之后所有回合。',
          },
        },
        required: ['action', 'thread_id'],
        additionalProperties: false,
      },
    },
  ];
}

export async function resolveDynamicBackendIds(): Promise<string[]> {
  const fallback = getRegisteredBackendIds();
  const daemonMode = (process.env.OPL_DAEMON_MODE || 'auto').toLowerCase();
  if (daemonMode === 'off') {
    return fallback;
  }

  try {
    const remote = await requestDaemon(
      { action: 'tool', name: 'list_backends', args: {} },
      { timeoutMs: 1200 },
    );
    if (remote && !remote.unavailable && remote.response?.ok) {
      const payload = remote.response.result as { backends?: Array<{ id?: unknown }> } | undefined;
      if (Array.isArray(payload?.backends)) {
        const ids = payload.backends
          .map((item) => (typeof item?.id === 'string' ? item.id.trim() : ''))
          .filter(Boolean);
        if (ids.length > 0) {
          return [...new Set(ids)];
        }
      }
    }
  } catch {
    // Fall back to local backend registry if daemon is offline or unreachable
  }

  return fallback;
}

function sendMessage(payload: Record<string, unknown>): void {
  process.stdout.write(`${JSON.stringify(payload)}\n`);
}

function sendResult(id: string | number, result: unknown): void {
  sendMessage({ jsonrpc: '2.0', id, result });
}

function sendError(id: string | number, code: number, message: string): void {
  sendMessage({ jsonrpc: '2.0', id, error: { code, message } });
}

export function toolTextResult(data: unknown, isError = false): McpToolResult {
  return {
    content: [
      {
        type: 'text',
        text: typeof data === 'string' ? data : JSON.stringify(data, null, 2),
      },
    ],
    ...(isError ? { isError: true } : {}),
  };
}

export async function handleRunnerToolCall(name: string, args: RunnerToolArgs = {}): Promise<McpToolResult> {
  const daemonMode = (process.env.OPL_DAEMON_MODE || 'auto').toLowerCase();

  if (daemonMode !== 'off') {
    const remote = await requestDaemon({ action: 'tool', name, args });
    if (remote && !remote.unavailable) {
      if (!remote.response?.ok) {
        throw new Error(remote.response?.error || 'Daemon tool execution failed');
      }
      const data = remote.response.result;
      if (name === 'list_backends' && data && typeof data === 'object') {
        return toolTextResult({
          ...(data as Record<string, unknown>),
          execution_mode: 'daemon',
          daemon_transport: remote.transport,
          daemon_pid: remote.daemonPid,
        });
      }
      return toolTextResult(data);
    }
    if (daemonMode === 'required') {
      throw new Error(
        `opl-agent-daemon is not reachable (${remote?.unavailable ? remote.error : 'no active daemon'}). Start it outside the sandbox with "npm run daemon:install" or "npm run start:daemon".`,
      );
    }
  }

  const data = await executeRunnerTool(getLocalJobManager(), name, args);
  if (name === 'list_backends' && data && typeof data === 'object') {
    return toolTextResult({
      ...(data as Record<string, unknown>),
      execution_mode: 'local_in_process',
      daemon_transport: null,
      daemon_pid: null,
    });
  }
  return toolTextResult(data);
}

async function handleRequest(msg: JsonRpcRequest): Promise<void> {
  if (!msg || typeof msg !== 'object') return;
  const { id, method, params } = msg;

  // Notifications have no id and require no response
  if (id === undefined || id === null) {
    return;
  }

  try {
    switch (method) {
      case 'initialize': {
        const clientVersion =
          (typeof params?.protocolVersion === 'string' ? params.protocolVersion : null) ||
          SUPPORTED_PROTOCOL_VERSION;
        sendResult(id, {
          protocolVersion: clientVersion,
          capabilities: {
            tools: {},
          },
          serverInfo: SERVER_INFO,
        });
        break;
      }
      case 'ping':
        sendResult(id, {});
        break;
      case 'tools/list': {
        const daemonMode = (process.env.OPL_DAEMON_MODE || 'auto').toLowerCase();
        if (daemonMode !== 'off') {
          const daemonTools = await requestDaemon(
            { action: 'list_tools', profile: 'runner' },
            { timeoutMs: 3000, connectRetryMs: 1500 },
          ).catch(() => null);
          if (daemonTools && !daemonTools.unavailable && daemonTools.response.ok) {
            const payload = daemonTools.response.result as { tools?: unknown[] } | undefined;
            if (Array.isArray(payload?.tools)) {
              sendResult(id, { tools: payload.tools });
              break;
            }
          }
        }
        const backendIds = await resolveDynamicBackendIds();
        sendResult(id, { tools: buildRunnerTools(backendIds) });
        break;
      }
      case 'tools/call': {
        const toolName = String(params?.name || '');
        const toolArgs = (params?.arguments || {}) as RunnerToolArgs;
        try {
          const result = await handleRunnerToolCall(toolName, toolArgs);
          sendResult(id, result);
        } catch (err) {
          const message = err instanceof Error ? err.message : String(err);
          sendResult(id, toolTextResult({ error: message }, true));
        }
        break;
      }
      default:
        sendError(id, -32601, `Method not found: ${String(method)}`);
    }
  } catch (err) {
    const message = err instanceof Error ? err.message : String(err);
    sendError(id, -32603, message || 'Internal error');
  }
}

function isExecutedDirectly(): boolean {
  if (!process.argv[1]) return false;
  try {
    return fs.realpathSync(process.argv[1]) === fs.realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
}

if (isExecutedDirectly()) {
  const rl = readline.createInterface({
    input: process.stdin,
    crlfDelay: Infinity,
  });

  rl.on('line', (line) => {
    const trimmed = line.trim();
    if (!trimmed) return;
    try {
      const msg = JSON.parse(trimmed) as JsonRpcRequest;
      void handleRequest(msg);
    } catch (err) {
      const message = err instanceof Error ? err.message : String(err);
      process.stderr.write(`[opl-agent-runner] Invalid JSON line: ${message}\n`);
    }
  });
}
