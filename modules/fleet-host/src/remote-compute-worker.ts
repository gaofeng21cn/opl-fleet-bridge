// Sent with each SSH call. Only the job state is installed on the target host.
export const REMOTE_WORKER = String.raw`
import codecs
import datetime
import fcntl
import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

os.umask(0o077)

class ToolError(Exception):
    pass

def resolved(value):
    return os.path.realpath(os.path.expanduser(value))

def within(target, root):
    return os.path.commonpath((target, root)) == root

def checked_path(value, roots, write=False):
    expanded = os.path.join(os.getcwd(), os.path.expanduser(value))
    target = resolved(expanded)
    if write:
        home_ssh = resolved('~/.ssh')
        for candidate in (expanded, target):
            if (within(candidate, home_ssh)
                or re.search(r'/(?:\.ssh|sshd_config(?:\.d)?)(?:/|$)', candidate)
                or os.path.basename(candidate) in ('authorized_keys', 'authorized_keys2')
                or candidate in ('/etc/passwd', '/etc/shadow', '/etc/master.passwd', '/etc/sudoers')
                or within(candidate, '/etc/sudoers.d')
                or within(candidate, '/dev') or within(candidate, '/proc') or within(candidate, '/sys')):
                raise ToolError('拒绝写入敏感路径。')
        if os.path.islink(expanded):
            raise ToolError('写入目标不能是符号链接。')
    if roots is not None and not any(within(target, resolved(root)) for root in roots):
        raise ToolError('路径超出了 allowed_remote_roots。')
    return target

def open_parent(target):
    parent_dir = os.path.dirname(target) or '/'
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    return os.open(parent_dir, flags)

def existing_file(parent, name):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise ToolError('只支持普通文件。')
    return os.fdopen(fd, 'rb')

def file_tool(action, options):
    target = checked_path(options['path'], options.get('roots'), write=action == 'write')
    parent = open_parent(target)
    name = os.path.basename(target)
    try:
        if action == 'read':
            with existing_file(parent, name) as source:
                data = source.read(options['max'] + 1)
                if b'\0' in data:
                    raise ToolError('文件含二进制 NUL 字节，请使用其他方式读取。')
                sys.stdout.buffer.write(data)
            return
        # Serialize atomic append/replace operations from this MCP in the same directory.
        fcntl.flock(parent, fcntl.LOCK_EX)
        old = None
        try:
            old = existing_file(parent, name)
        except FileNotFoundError:
            pass
        temp = '.opl-write-' + uuid.uuid4().hex
        try:
            with os.fdopen(os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=parent), 'wb') as dest:
                mode = options.get('mode')
                if mode is None and old:
                    mode = stat.S_IMODE(os.fstat(old.fileno()).st_mode) & 0o777
                if old and options['append']:
                    shutil.copyfileobj(old, dest)
                shutil.copyfileobj(sys.stdin.buffer, dest)
                os.fchmod(dest.fileno(), 0o600 if mode is None else mode)
                dest.flush()
                os.fsync(dest.fileno())
            os.replace(temp, name, src_dir_fd=parent, dst_dir_fd=parent)
        finally:
            if old:
                old.close()
            try:
                os.unlink(temp, dir_fd=parent)
            except FileNotFoundError:
                pass
        print('{}')
    finally:
        os.close(parent)

def exit_status(code):
    return 128 - code if code < 0 else code

def working_directory(options):
    roots = options.get('roots')
    return checked_path(options.get('cwd') or (roots[0] if roots else '.'), roots)

def worker_env():
    env = os.environ.copy()
    existing = [p for p in env.get('PATH', '').split(os.pathsep) if p]
    home_dir = Path.home()
    preferred = [
        str(home_dir / '.local' / 'bin'),
        str(home_dir / '.orbstack' / 'bin'),
        '/opt/homebrew/bin',
        '/usr/local/bin',
    ]
    merged = []
    seen = set()
    for entry in preferred + existing:
        if entry and entry not in seen:
            if entry in existing or os.path.isdir(entry):
                merged.append(entry)
                seen.add(entry)
    env['PATH'] = os.pathsep.join(merged)
    return env

def _child_rusage():
    try:
        import resource
        ru = resource.getrusage(resource.RUSAGE_CHILDREN)
        return (float(ru.ru_utime), float(ru.ru_stime), int(ru.ru_maxrss))
    except Exception:
        return (0.0, 0.0, 0)

def _compute_metrics(exec_t0, ru_before, setup_ms=0):
    exec_ms = max(0, int(round((time.monotonic() - exec_t0) * 1000)))
    u0, s0, _ = ru_before
    u1, s1, maxrss = _child_rusage()
    cpu_user_ms = max(0, int(round((u1 - u0) * 1000)))
    cpu_sys_ms = max(0, int(round((s1 - s0) * 1000)))
    if sys.platform == 'darwin':
        peak_rss_mb = round(max(0, maxrss) / (1024.0 * 1024.0), 2)
    else:
        peak_rss_mb = round(max(0, maxrss) / 1024.0, 2)
    try:
        load_1m = round(float(os.getloadavg()[0]), 2)
    except Exception:
        load_1m = 0.0
    out = {
        'exec_ms': exec_ms,
        'peak_rss_mb': peak_rss_mb,
        'cpu_user_ms': cpu_user_ms,
        'cpu_sys_ms': cpu_sys_ms,
        'load_1m': load_1m,
    }
    if setup_ms > 0:
        out['setup_ms'] = int(setup_ms)
    return out

def exec_command(options):
    runtime = options.get('runtime') or 'wsl'
    roots = options.get('roots')
    if runtime == 'windows' and options.get('cwd') is None and roots is None and os.path.isdir('/mnt/c'):
        cwd = '/mnt/c'
    else:
        cwd = working_directory(options)
    env = worker_env()
    if runtime == 'windows':
        ps_bin = (
            env.get('OPL_WSL_POWERSHELL_BIN')
            or shutil.which('powershell.exe', path=env.get('PATH'))
            or (
                '/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe'
                if os.path.isfile('/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe')
                else None
            )
        )
        if not ps_bin:
            print('WSLInterop 未就绪或找不到 Windows PowerShell (powershell.exe)。', file=sys.stderr)
            return 127
        exec_argv = [
            ps_bin,
            '-NoLogo',
            '-NoProfile',
            '-NonInteractive',
            '-InputFormat', 'Text',
            '-OutputFormat', 'Text',
            '-EncodedCommand', options['encoded_command'],
        ]
    else:
        exec_argv = options['argv']
    emit_metrics = bool(options.get('emit_metrics'))
    exec_t0 = time.monotonic()
    ru_before = _child_rusage()
    try:
        proc = subprocess.Popen(exec_argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, start_new_session=True)
    except FileNotFoundError:
        print('找不到远端命令或工作目录。', file=sys.stderr)
        return 127
    except PermissionError:
        print('远端命令或工作目录权限不足。', file=sys.stderr)
        return 126
    try:
        code = exit_status(proc.wait(timeout=options['timeout']))
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait()
        print('远端命令已超时。', file=sys.stderr)
        code = 124
    if emit_metrics:
        try:
            sys.stderr.write('\n__OPL_METRICS__:' + json.dumps(_compute_metrics(exec_t0, ru_before), ensure_ascii=True) + '\n')
            sys.stderr.flush()
        except Exception:
            pass
    return code

JOB_ID = re.compile(r'[0-9]{13}-[0-9a-f]{16}\Z')

def job_root(create=False):
    root = Path.home() / '.opl-remote-jobs'
    if create:
        root.mkdir(mode=0o700, exist_ok=True)
    if root.is_symlink() or (root.exists() and not root.is_dir()):
        raise ToolError('远端任务目录不可用。')
    return root

def atomic_text(path, value):
    temp = path.with_name('.' + path.name + '-' + uuid.uuid4().hex)
    temp.write_text(str(value), encoding='utf-8')
    temp.replace(path)

def number_file(path):
    try:
        return int(path.read_text())
    except FileNotFoundError:
        return None

def job_state(directory):
    pid = number_file(directory / 'pid')
    code = number_file(directory / 'exit_code')
    if code is not None:
        return dict(pid=pid, status='completed' if code == 0 else 'failed', exit_code=code)
    with (directory / 'running').open('rb') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return dict(pid=pid, status='running', exit_code=None)
        # The worker may have completed between the first read and acquiring the lock.
        code = number_file(directory / 'exit_code')
    return dict(pid=pid, status='completed' if code == 0 else 'failed', exit_code=code)

def log_bytes(file, max_bytes, offset, running):
    try:
        with file.open('rb') as log:
            size = os.fstat(log.fileno()).st_size
            start = max(0, size - max_bytes) if offset is None else min(offset, size)
            log.seek(start)
            data = log.read(max_bytes)
    except FileNotFoundError:
        return '', 0
    skipped = 0
    if start:
        while skipped < len(data) and data[skipped] & 0xc0 == 0x80:
            skipped += 1
    decoder = codecs.getincrementaldecoder('utf-8')('replace')
    text = decoder.decode(data[skipped:], final=not running and start + len(data) >= size)
    remainder = len(decoder.getstate()[0])
    if remainder == len(data) and data and not running:
        text = data.decode('utf-8', errors='replace')
        remainder = 0
    return text, start + len(data) - remainder

def write_terminal_exit(directory, code):
    atomic_text(directory / 'finished_at', datetime.datetime.now(datetime.timezone.utc).isoformat())
    atomic_text(directory / 'exit_code', code)

def cleanup_job_worktree(meta):
    wt_info = meta.get('worktree_cleanup') if isinstance(meta, dict) else None
    if not isinstance(wt_info, dict):
        return
    base_repo = wt_info.get('base_repo')
    wt_path = wt_info.get('worktree_path')
    if not wt_path or not os.path.exists(wt_path):
        return
    env = worker_env()
    if base_repo and os.path.isdir(base_repo):
        run_git(base_repo, ['worktree', 'remove', '--force', wt_path], env, timeout=30)
        shutil.rmtree(wt_path, ignore_errors=True)
        run_git(base_repo, ['worktree', 'prune'], env, timeout=15)
    else:
        shutil.rmtree(wt_path, ignore_errors=True)

def claim_terminal_event(directory, state):
    if state.get('status') == 'running':
        return None
    marker = directory / 'terminal_recorded'
    try:
        fd = os.open(marker, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        os.close(fd)
    except OSError:
        return None
    try:
        meta = json.loads((directory / 'meta.json').read_text(encoding='utf-8'))
    except (OSError, ValueError):
        meta = {}
    if not isinstance(meta, dict):
        meta = {}
    cleanup_job_worktree(meta)
    finished_at = None
    try:
        finished_at = (directory / 'finished_at').read_text(encoding='utf-8').strip() or None
    except OSError:
        finished_at = None
    if not finished_at:
        try:
            mtime = (directory / 'exit_code').stat().st_mtime
            finished_at = datetime.datetime.fromtimestamp(mtime, datetime.timezone.utc).isoformat()
        except OSError:
            finished_at = datetime.datetime.now(datetime.timezone.utc).isoformat()
    metrics = {}
    try:
        metrics = json.loads((directory / 'metrics.json').read_text(encoding='utf-8'))
    except (OSError, ValueError):
        metrics = {}
    return {
        'started_at': meta.get('started_at'),
        'finished_at': finished_at,
        'summary': meta.get('summary'),
        'cwd': meta.get('cwd'),
        'lease': meta.get('lease'),
        'metrics': metrics if isinstance(metrics, dict) else {},
    }

def job_worker(directory, options, lock_fd):
    # The detached Python process owns the session and runs the login shell in its group.
    # Cancellation is consumed by that owner. A recycled PID cannot receive a signal.
    with os.fdopen(lock_fd, 'rb'):
        def ignore_term(_sig, _frame):
            pass
        signal.signal(signal.SIGTERM, ignore_term)
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        atomic_text(directory / 'pid', os.getpid())
        t0 = time.monotonic()
        ru_before = _child_rusage()
        try:
            with (directory / 'stdout.log').open('wb') as out, (directory / 'stderr.log').open('wb') as err:
                proc = subprocess.Popen(options['argv'], cwd=options['cwd'], env=worker_env(), stdin=subprocess.DEVNULL, stdout=out, stderr=err)
                while proc.poll() is None:
                    if (directory / 'cancel').exists():
                        os.killpg(os.getpgrp(), signal.SIGTERM)
                        time.sleep(1)
                        code = proc.poll()
                        atomic_text(directory / 'metrics.json', json.dumps(_compute_metrics(t0, ru_before)))
                        write_terminal_exit(directory, 137 if code is None else exit_status(code))
                        os.killpg(os.getpgrp(), signal.SIGKILL)
                    time.sleep(0.1)
                atomic_text(directory / 'metrics.json', json.dumps(_compute_metrics(t0, ru_before)))
                write_terminal_exit(directory, exit_status(proc.returncode))
        except OSError:
            write_terminal_exit(directory, 126)

def job_directories(root):
    return (entry for entry in root.iterdir() if JOB_ID.fullmatch(entry.name) and not entry.is_symlink() and entry.is_dir())

def clean_jobs(root):
    cutoff = time.time() - 7 * 86400
    for directory in job_directories(root):
        try:
            code_file = directory / 'exit_code'
            if code_file.is_file() and code_file.stat().st_mtime < cutoff:
                try:
                    meta = json.loads((directory / 'meta.json').read_text(encoding='utf-8'))
                    cleanup_job_worktree(meta)
                except (OSError, ValueError):
                    pass
                shutil.rmtree(directory)
        except OSError:
            pass

def job_tool(action, options, source):
    root = job_root(create=action == 'start')
    if action == 'list':
        if not root.is_dir():
            return dict(jobs=[])
        jobs = []
        for directory in sorted(job_directories(root), reverse=True):
            try:
                if (directory / 'pid').is_file():
                    jobs.append(dict(job_id=directory.name, **job_state(directory)))
            except (OSError, ValueError):
                continue
            if len(jobs) == options['limit']:
                break
        return dict(jobs=jobs)
    directory = root / options['id']
    if action == 'start':
        options['cwd'] = working_directory(options)
        if not os.path.isdir(options['cwd']):
            raise ToolError('远端工作目录不存在。')
        directory.mkdir(mode=0o700)
        meta = dict(
            job_id=directory.name,
            created_at=time.time(),
            started_at=options.get('started_at'),
            summary=options.get('summary'),
            cwd=options['cwd'],
        )
        if options.get('lease') is not None:
            meta['lease'] = options['lease']
        if options.get('worktree_cleanup') is not None:
            meta['worktree_cleanup'] = options['worktree_cleanup']
        atomic_text(directory / 'meta.json', json.dumps(meta, ensure_ascii=True))
        with (directory / 'running').open('x+b') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            proc = subprocess.Popen(
                [sys.executable, '-c', source, 'worker', json.dumps(options), str(lock.fileno())],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                start_new_session=True, pass_fds=(lock.fileno(),),
            )
        # Wait for the detached worker to publish its PID before returning a usable job ID.
        deadline = time.monotonic() + 3
        while not (directory / 'pid').exists():
            if proc.poll() is not None or time.monotonic() >= deadline:
                raise ToolError('后台任务未完成初始化。')
            time.sleep(0.025)
        try:
            subprocess.Popen([sys.executable, '-c', source, 'cleanup', '{}'],
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL, start_new_session=True)
        except OSError:
            pass
        return dict(job_id=directory.name, pid=proc.pid)
    if directory.is_symlink() or not (directory / 'pid').is_file():
        raise ToolError('找不到该远端任务。')
    if action == 'update_lease':
        next_lease = options.get('lease')
        previous_lease = options.get('previous_lease')
        if not isinstance(next_lease, dict) or not isinstance(previous_lease, dict):
            raise ToolError('租约 CAS 参数不完整。')
        try:
            meta_path = directory / 'meta.json'
            meta = json.loads(meta_path.read_text(encoding='utf-8'))
        except (OSError, ValueError):
            meta = {}
        if not isinstance(meta, dict):
            meta = {}
        current_lease = meta.get('lease')
        if not isinstance(current_lease, dict):
            raise ToolError('租约已被并发更新。')
        for field in ('lease_id', 'generation', 'nonce', 'owner_task'):
            if current_lease.get(field) != previous_lease.get(field):
                raise ToolError('租约已被并发更新。')
        meta['lease'] = next_lease
        atomic_text(meta_path, json.dumps(meta, ensure_ascii=True))
        return dict(updated=True)
    state = job_state(directory)
    if action == 'kill':
        if state['status'] == 'running':
            atomic_text(directory / 'cancel', '')
            deadline = time.monotonic() + 3
            while state['status'] == 'running' and time.monotonic() < deadline:
                time.sleep(0.1)
                state = job_state(directory)
        res = dict(job_id=directory.name, **state)
        event = claim_terminal_event(directory, state)
        if event is not None:
            res['_terminal_event'] = event
        return res
    output, next_offset = log_bytes(directory / 'stdout.log', options['tail'], options.get('offset'), state['status'] == 'running')
    stderr, _ = log_bytes(directory / 'stderr.log', options['tail'], None, state['status'] == 'running')
    res = dict(job_id=directory.name, **state, output=output, stderr=stderr, next_offset=next_offset)
    if state['status'] == 'running':
        try:
            meta = json.loads((directory / 'meta.json').read_text(encoding='utf-8'))
            if isinstance(meta, dict) and meta.get('lease') is not None:
                res['_active_lease'] = meta.get('lease')
        except (OSError, ValueError):
            pass
    event = claim_terminal_event(directory, state)
    if event is not None:
        res['_terminal_event'] = event
    return res

def run_git(repo_dir, args, env, timeout=60):
    cmd = ['git'] + (['-C', repo_dir] if repo_dir else []) + args
    return subprocess.run(cmd, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout)

def read_capped(handle, max_bytes):
    handle.seek(0)
    data = handle.read(max_bytes + 1)
    truncated = len(data) > max_bytes
    chunk = data[:max_bytes]
    return chunk.decode('utf-8', errors='replace'), truncated

def _emit_live_stderr(chunk_text):
    if not chunk_text:
        return
    for ln in chunk_text.splitlines(True):
        sys.stderr.write('__OPL_LIVE__:' + ln if ln.endswith('\n') else ('__OPL_LIVE__:' + ln + '\n'))
    sys.stderr.flush()

def repo_run(options, source):
    setup_t0 = time.monotonic()
    stream_live = bool(options.get('stream_live'))
    env = worker_env()
    repo_name = str(options.get('repo_name') or '').strip()
    if not repo_name or repo_name.startswith('/') or '..' in Path(repo_name).parts:
        raise ToolError('repo_name 无效。')
    roots = options.get('roots')
    ws_spec = options.get('workspace_root') or (roots[0] if roots else '~/workspace')
    workspace_root = checked_path(ws_spec, roots)
    os.makedirs(workspace_root, mode=0o700, exist_ok=True)
    base_repo = checked_path(os.path.join(workspace_root, repo_name), roots)
    if not os.path.exists(os.path.join(base_repo, '.git')):
        remote_url = options.get('remote_url')
        if not remote_url:
            raise ToolError('远端仓库不存在，请先同步或提供 remote_url。')
        os.makedirs(os.path.dirname(base_repo), mode=0o700, exist_ok=True)
        cloned = run_git(None, ['clone', '--', remote_url, base_repo], env, timeout=120)
        if cloned.returncode != 0:
            raise ToolError('克隆远端仓库失败: ' + (cloned.stderr or cloned.stdout).strip()[:240])
    has_origin = run_git(base_repo, ['remote', 'get-url', 'origin'], env, timeout=10).returncode == 0
    if has_origin:
        run_git(base_repo, ['fetch', '--prune', 'origin'], env, timeout=60)
    git_ref = options.get('git_ref')
    commit = None
    candidates = [git_ref] if git_ref else ['origin/HEAD', 'origin/main', 'origin/master', 'HEAD']
    for ref in candidates:
        res = run_git(base_repo, ['rev-parse', '--verify', f'{ref}^{{commit}}'], env, timeout=15)
        if res.returncode == 0 and res.stdout.strip():
            commit = res.stdout.strip()
            break
    if commit is None and git_ref and has_origin:
        run_git(base_repo, ['fetch', 'origin', git_ref], env, timeout=60)
        for ref in (git_ref, f'origin/{git_ref}', 'FETCH_HEAD'):
            res = run_git(base_repo, ['rev-parse', '--verify', f'{ref}^{{commit}}'], env, timeout=15)
            if res.returncode == 0 and res.stdout.strip():
                commit = res.stdout.strip()
                break
    if not commit:
        raise ToolError('无法解析目标 Git 引用。')
    wt_root = os.path.join(workspace_root, '.opl-worktrees')
    os.makedirs(wt_root, mode=0o700, exist_ok=True)
    slug = re.sub(r'[^A-Za-z0-9._-]+', '-', repo_name).strip('-') or 'repo'
    wt_path = checked_path(os.path.join(wt_root, f'{slug}-{uuid.uuid4().hex[:12]}'), roots)
    added = run_git(base_repo, ['worktree', 'add', '--detach', wt_path, commit], env, timeout=60)
    if added.returncode != 0:
        raise ToolError('创建隔离 worktree 失败: ' + (added.stderr or added.stdout).strip()[:240])
    setup_ms = max(0, int(round((time.monotonic() - setup_t0) * 1000)))
    if stream_live:
        _emit_live_stderr(f'[worktree] checked out {commit[:8]} in {setup_ms}ms\n')
    if options.get('mode') == 'job':
        try:
            job_opts = {
                'id': options['id'],
                'argv': options['argv'],
                'cwd': wt_path,
                'roots': roots,
                'started_at': options.get('started_at'),
                'summary': options.get('summary'),
                'lease': options.get('lease'),
                'worktree_cleanup': None if options.get('keep_worktree') else {
                    'base_repo': base_repo,
                    'worktree_path': wt_path,
                },
            }
            res = job_tool('start', job_opts, source)
            return dict(res, commit=commit, worktree_path=wt_path, worktree_cleaned=False, setup_ms=setup_ms)
        except Exception:
            run_git(base_repo, ['worktree', 'remove', '--force', wt_path], env, timeout=30)
            shutil.rmtree(wt_path, ignore_errors=True)
            run_git(base_repo, ['worktree', 'prune'], env, timeout=15)
            raise
    max_bytes = int(options.get('max_output_bytes') or 32768)
    timed_out = False
    code = 0
    stdout_text = ''
    stderr_text = ''
    stdout_trunc = False
    stderr_trunc = False
    exec_t0 = time.monotonic()
    ru_before = _child_rusage()
    try:
        with tempfile.TemporaryFile() as out_f, tempfile.TemporaryFile() as err_f:
            try:
                proc = subprocess.Popen(
                    options['argv'], cwd=wt_path, env=env, stdin=subprocess.DEVNULL,
                    stdout=out_f, stderr=err_f, start_new_session=True,
                )
            except FileNotFoundError:
                code, stderr_text = 127, '找不到远端命令。'
            except PermissionError:
                code, stderr_text = 126, '远端命令权限不足。'
            else:
                out_pos = 0
                err_pos = 0
                deadline = exec_t0 + float(options['timeout'])
                while proc.poll() is None:
                    if time.monotonic() >= deadline:
                        timed_out = True
                        try:
                            os.killpg(proc.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                        proc.wait()
                        code = 124
                        break
                    if stream_live:
                        with open(out_f.fileno(), 'rb', closefd=False) as ro:
                            ro.seek(out_pos)
                            chunk = ro.read(16384)
                            if chunk:
                                out_pos += len(chunk)
                                _emit_live_stderr(chunk.decode('utf-8', errors='replace'))
                        with open(err_f.fileno(), 'rb', closefd=False) as re_f:
                            re_f.seek(err_pos)
                            echunk = re_f.read(16384)
                            if echunk:
                                err_pos += len(echunk)
                                _emit_live_stderr(echunk.decode('utf-8', errors='replace'))
                    time.sleep(0.08)
                if not timed_out:
                    code = exit_status(proc.returncode)
                if stream_live:
                    with open(out_f.fileno(), 'rb', closefd=False) as ro:
                        ro.seek(out_pos)
                        rem = ro.read(16384)
                        if rem:
                            _emit_live_stderr(rem.decode('utf-8', errors='replace'))
                    with open(err_f.fileno(), 'rb', closefd=False) as re_f:
                        re_f.seek(err_pos)
                        erem = re_f.read(16384)
                        if erem:
                            _emit_live_stderr(erem.decode('utf-8', errors='replace'))
                stdout_text, stdout_trunc = read_capped(out_f, max_bytes)
                stderr_text, stderr_trunc = read_capped(err_f, max_bytes)
    finally:
        if not options.get('keep_worktree'):
            run_git(base_repo, ['worktree', 'remove', '--force', wt_path], env, timeout=30)
            shutil.rmtree(wt_path, ignore_errors=True)
            run_git(base_repo, ['worktree', 'prune'], env, timeout=15)
    metrics = _compute_metrics(exec_t0, ru_before, setup_ms=setup_ms)
    return {
        'commit': commit,
        'worktree_path': wt_path,
        'worktree_cleaned': not os.path.exists(wt_path),
        'exit_code': code,
        'timed_out': timed_out,
        'stdout': stdout_text,
        'stderr': stderr_text,
        'stdout_truncated': stdout_trunc,
        'stderr_truncated': stderr_trunc,
        **metrics,
    }

def main():
    action, options = sys.argv[1], json.loads(sys.argv[2])
    if action == 'exec':
        return exec_command(options)
    if action in ('read', 'write'):
        file_tool(action, options)
    elif action == 'worker':
        job_worker(job_root() / options['id'], options, int(sys.argv[3]))
    elif action == 'cleanup':
        clean_jobs(job_root())
    elif action == 'repo_run':
        print(json.dumps(repo_run(options, sys.argv[3] if len(sys.argv) > 3 else None), ensure_ascii=True))
    else:
        print(json.dumps(job_tool(action, options, sys.argv[3] if action == 'start' else None), ensure_ascii=True))
    return 0

try:
    sys.exit(main())
except ToolError as error:
    print(str(error), file=sys.stderr)
    sys.exit(125)
except OSError as error:
    print('远端操作失败（errno=%s）。' % error.errno, file=sys.stderr)
    sys.exit(125)
`;
