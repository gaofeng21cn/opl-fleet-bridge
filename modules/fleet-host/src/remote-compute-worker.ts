// Sent with each SSH call. Only the job state is installed on the target host.
export const REMOTE_WORKER = String.raw`
import codecs
import datetime
import fcntl
import json
import os
import re
import selectors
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
    if options.get('_resolved_cwd'):
        return options['_resolved_cwd']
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

def _compute_metrics(exec_t0, ru_before, setup_ms=0, worker_timed_out=False, timeout_reason=None):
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
        'worker_timed_out': bool(worker_timed_out),
    }
    if timeout_reason:
        out['timeout_reason'] = str(timeout_reason)
    if setup_ms > 0:
        out['setup_ms'] = int(setup_ms)
    return out

def _grace_for_timeout(timeout_sec):
    try:
        t = float(timeout_sec)
    except Exception:
        t = 10.0
    return min(2.0, max(0.5, t * 0.5))

def _terminate_process_group(proc, grace_sec=2.0):
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    deadline = time.monotonic() + max(0.1, float(grace_sec))
    while proc.poll() is None and time.monotonic() < deadline:
        time.sleep(0.04)
    if proc.poll() is None:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    try:
        proc.wait(timeout=2.0)
    except Exception:
        pass

def _prepare_exec_target(options):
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
            return None, cwd, env, 'WSLInterop 未就绪或找不到 Windows PowerShell (powershell.exe)。'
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
    return exec_argv, cwd, env, None

def exec_command(options):
    exec_argv, cwd, env, prep_err = _prepare_exec_target(options)
    if prep_err:
        print(prep_err, file=sys.stderr)
        return 127
    emit_metrics = bool(options.get('emit_metrics'))
    wall_timeout = float(options['timeout'])
    raw_idle = options.get('idle_timeout')
    idle_timeout = float(raw_idle) if raw_idle is not None and float(raw_idle) > 0 else None
    grace_sec = _grace_for_timeout(idle_timeout if idle_timeout is not None else wall_timeout)

    exec_t0 = time.monotonic()
    ru_before = _child_rusage()
    try:
        proc = subprocess.Popen(
            exec_argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True,
        )
    except FileNotFoundError:
        print('找不到远端命令或工作目录。', file=sys.stderr)
        return 127
    except PermissionError:
        print('远端命令或工作目录权限不足。', file=sys.stderr)
        return 126

    worker_timed_out = False
    timeout_reason = None
    last_activity = exec_t0
    wall_deadline = exec_t0 + wall_timeout

    sel = selectors.DefaultSelector()
    if proc.stdout is not None:
        sel.register(proc.stdout, selectors.EVENT_READ, 'out')
    if proc.stderr is not None:
        sel.register(proc.stderr, selectors.EVENT_READ, 'err')

    def _drain_available(wait_sec=0.0):
        nonlocal last_activity
        while sel.get_map():
            ready = sel.select(timeout=wait_sec)
            if not ready:
                break
            for key, _ in ready:
                try:
                    chunk = os.read(key.fileobj.fileno(), 16384)
                except OSError:
                    chunk = b''
                if not chunk:
                    try:
                        sel.unregister(key.fileobj)
                    except Exception:
                        pass
                else:
                    last_activity = time.monotonic()
                    target_buf = sys.stdout.buffer if key.data == 'out' else sys.stderr.buffer
                    target_buf.write(chunk)
                    target_buf.flush()
            wait_sec = 0.0

    try:
        while sel.get_map():
            if proc.poll() is not None:
                _drain_available(0.03)
                break
            now = time.monotonic()
            if now >= wall_deadline:
                worker_timed_out = True
                timeout_reason = 'exec_timeout'
                _terminate_process_group(proc, grace_sec)
                _drain_available(0.02)
                break
            if idle_timeout is not None and now >= last_activity + idle_timeout:
                worker_timed_out = True
                timeout_reason = 'idle_timeout'
                _terminate_process_group(proc, grace_sec)
                _drain_available(0.02)
                break
            next_due = wall_deadline if idle_timeout is None else min(wall_deadline, last_activity + idle_timeout)
            events = sel.select(timeout=max(0.005, min(0.1, next_due - now)))
            for key, _ in events:
                try:
                    chunk = os.read(key.fileobj.fileno(), 16384)
                except OSError:
                    chunk = b''
                if not chunk:
                    try:
                        sel.unregister(key.fileobj)
                    except Exception:
                        pass
                else:
                    last_activity = time.monotonic()
                    target_buf = sys.stdout.buffer if key.data == 'out' else sys.stderr.buffer
                    target_buf.write(chunk)
                    target_buf.flush()
        if not worker_timed_out and proc.poll() is None:
            remaining = max(0.0, wall_deadline - time.monotonic())
            if idle_timeout is None:
                try:
                    proc.wait(timeout=remaining)
                except subprocess.TimeoutExpired:
                    worker_timed_out = True
                    timeout_reason = 'exec_timeout'
                    _terminate_process_group(proc, grace_sec)
            else:
                while proc.poll() is None:
                    now = time.monotonic()
                    if now >= wall_deadline:
                        worker_timed_out = True
                        timeout_reason = 'exec_timeout'
                        _terminate_process_group(proc, grace_sec)
                        break
                    if now >= last_activity + idle_timeout:
                        worker_timed_out = True
                        timeout_reason = 'idle_timeout'
                        _terminate_process_group(proc, grace_sec)
                        break
                    time.sleep(0.05)
    finally:
        try:
            sel.close()
        except Exception:
            pass
        for pipe in (proc.stdout, proc.stderr):
            if pipe is not None:
                try:
                    pipe.close()
                except Exception:
                    pass

    if worker_timed_out:
        msg = '远端命令因长时间无输出已静默超时。' if timeout_reason == 'idle_timeout' else '远端命令已超时。'
        print(msg, file=sys.stderr)
        code = 124
    else:
        rc = proc.returncode if proc.returncode is not None else proc.wait()
        code = exit_status(rc)

    if emit_metrics:
        try:
            metrics_payload = _compute_metrics(
                exec_t0, ru_before,
                worker_timed_out=worker_timed_out,
                timeout_reason=timeout_reason,
            )
            sys.stderr.write('\n__OPL_METRICS__:' + json.dumps(metrics_payload, ensure_ascii=True) + '\n')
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

def text_file(path):
    try:
        val = path.read_text(encoding='utf-8').strip()
        return val or None
    except OSError:
        return None

def _terminal_job_dict(directory, pid, code):
    reason = text_file(directory / 'timeout_reason')
    if reason:
        return dict(pid=pid, status='timed_out', timed_out=True, timeout_reason=reason, exit_code=code)
    return dict(pid=pid, status='completed' if code == 0 else 'failed', exit_code=code)

def job_state(directory):
    pid = number_file(directory / 'pid')
    code = number_file(directory / 'exit_code')
    if code is not None:
        return _terminal_job_dict(directory, pid, code)
    with (directory / 'running').open('rb') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return dict(pid=pid, status='running', exit_code=None)
        # The worker may have completed between the first read and acquiring the lock.
        code = number_file(directory / 'exit_code')
    if code is None:
        return dict(pid=pid, status='failed', exit_code=1)
    return _terminal_job_dict(directory, pid, code)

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

def write_terminal_exit(directory, code, timeout_reason=None):
    if timeout_reason:
        atomic_text(directory / 'timeout_reason', timeout_reason)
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

def read_terminal_event(directory, state):
    if state.get('status') == 'running':
        return None
    if (directory / 'terminal_acked').exists():
        return None
    try:
        meta = json.loads((directory / 'meta.json').read_text(encoding='utf-8'))
    except (OSError, ValueError):
        meta = {}
    if not isinstance(meta, dict):
        meta = {}
    wt_marker = directory / 'worktree_cleaned'
    try:
        fd = os.open(wt_marker, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        os.close(fd)
        first_cleanup = True
    except OSError:
        first_cleanup = False
    if first_cleanup:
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
        'timeout_reason': state.get('timeout_reason'),
        'metrics': metrics if isinstance(metrics, dict) else {},
    }

def job_worker(directory, options, lock_fd):
    # The detached Python supervisor owns the 'running' flock while the child command runs in its own process group.
    with os.fdopen(lock_fd, 'rb'):
        def ignore_term(_sig, _frame):
            pass
        signal.signal(signal.SIGTERM, ignore_term)
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        atomic_text(directory / 'pid', os.getpid())
        t0 = time.monotonic()
        ru_before = _child_rusage()
        raw_timeout = options.get('timeout')
        wall_timeout = float(raw_timeout) if raw_timeout is not None and float(raw_timeout) > 0 else None
        raw_idle = options.get('idle_timeout')
        idle_timeout = float(raw_idle) if raw_idle is not None and float(raw_idle) > 0 else None
        wall_deadline = (t0 + wall_timeout) if wall_timeout is not None else None
        last_activity = t0
        prev_bytes = 0

        try:
            with (directory / 'stdout.log').open('wb') as out, (directory / 'stderr.log').open('wb') as err:
                proc = subprocess.Popen(
                    options['argv'], cwd=options['cwd'], env=worker_env(),
                    stdin=subprocess.DEVNULL, stdout=out, stderr=err, start_new_session=True,
                )
                while proc.poll() is None:
                    now = time.monotonic()
                    try:
                        cur_bytes = os.fstat(out.fileno()).st_size + os.fstat(err.fileno()).st_size
                    except OSError:
                        cur_bytes = prev_bytes
                    if cur_bytes > prev_bytes:
                        prev_bytes = cur_bytes
                        last_activity = now

                    if (directory / 'cancel').exists():
                        _terminate_process_group(proc, 2.0)
                        rc = proc.returncode
                        atomic_text(directory / 'metrics.json', json.dumps(_compute_metrics(t0, ru_before)))
                        write_terminal_exit(directory, 137 if rc is None or rc == 0 else exit_status(rc))
                        return

                    timed_reason = None
                    if wall_deadline is not None and now >= wall_deadline:
                        timed_reason = 'exec_timeout'
                    elif idle_timeout is not None and now >= last_activity + idle_timeout:
                        timed_reason = 'idle_timeout'

                    if timed_reason is not None:
                        grace = _grace_for_timeout(idle_timeout if timed_reason == 'idle_timeout' else wall_timeout)
                        _terminate_process_group(proc, grace)
                        msg = b'\n\xe8\xbf\x9c\xe7\xab\xaf\xe5\x91\xbd\xe4\xbb\xa4\xe5\x9b\xa0\xe9\x95\xbf\xe6\x97\xb6\xe9\x97\xb4\xe6\x97\xa0\xe8\xbe\x93\xe5\x87\xba\xe5\xb7\xb2\xe9\x9d\x99\xe9\xbb\x98\xe8\xb6\x85\xe6\x97\xb6\xe3\x80\x82\n' if timed_reason == 'idle_timeout' else b'\n\xe8\xbf\x9c\xe7\xab\xaf\xe5\x91\xbd\xe4\xbb\xa4\xe5\xb7\xb2\xe8\xb6\x85\xe6\x97\xb6\xe3\x80\x82\n'
                        try:
                            err.write(msg)
                            err.flush()
                        except OSError:
                            pass
                        atomic_text(
                            directory / 'metrics.json',
                            json.dumps(_compute_metrics(t0, ru_before, worker_timed_out=True, timeout_reason=timed_reason)),
                        )
                        write_terminal_exit(directory, 124, timeout_reason=timed_reason)
                        return

                    time.sleep(0.08)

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
        if options.get('timeout') is not None:
            meta['timeout'] = options['timeout']
        if options.get('idle_timeout') is not None:
            meta['idle_timeout'] = options['idle_timeout']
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
    if action == 'ack_terminal':
        atomic_text(directory / 'terminal_acked', datetime.datetime.now(datetime.timezone.utc).isoformat())
        return dict(acked=True, job_id=directory.name)
    state = job_state(directory)
    if action == 'kill':
        if state['status'] == 'running':
            atomic_text(directory / 'cancel', '')
            deadline = time.monotonic() + 4
            while state['status'] == 'running' and time.monotonic() < deadline:
                time.sleep(0.08)
                state = job_state(directory)
        res = dict(job_id=directory.name, **state)
        event = read_terminal_event(directory, state)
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
    event = read_terminal_event(directory, state)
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

def read_file_capped(path, max_bytes):
    try:
        with path.open('rb') as handle:
            data = handle.read(max_bytes + 1)
    except OSError:
        return '', False
    truncated = len(data) > max_bytes
    return data[:max_bytes].decode('utf-8', errors='replace'), truncated

def _emit_live_stderr(chunk_text):
    if not chunk_text:
        return
    for ln in chunk_text.splitlines(True):
        sys.stderr.write('__OPL_LIVE__:' + ln if ln.endswith('\n') else ('__OPL_LIVE__:' + ln + '\n'))
    sys.stderr.flush()

def exec_or_promote(options, source):
    exec_argv, cwd, _env, prep_err = _prepare_exec_target(options)
    if prep_err:
        return {
            'promoted': False,
            'exit_code': 127,
            'timed_out': False,
            'timeout_reason': None,
            'stdout': '',
            'stderr': prep_err + '\n',
            'stdout_truncated': False,
            'stderr_truncated': False,
            'metrics': {'exec_ms': 0, 'worker_timed_out': False},
        }
    max_bytes = int(options.get('max_output_bytes') or 32768)
    promote_after = float(options.get('promote_after') or 30.0)
    stream_live = bool(options.get('stream_live'))
    job_opts = {
        'id': options['id'],
        'argv': exec_argv,
        '_resolved_cwd': cwd,
        'roots': options.get('roots'),
        'started_at': options.get('started_at'),
        'summary': options.get('summary'),
        'lease': options.get('lease'),
    }
    if options.get('job_timeout') is not None:
        job_opts['timeout'] = options['job_timeout']
    if options.get('idle_timeout') is not None:
        job_opts['idle_timeout'] = options['idle_timeout']

    started = job_tool('start', job_opts, source)
    directory = job_root() / started['job_id']
    out_offset = 0
    err_offset = 0
    deadline = time.monotonic() + promote_after

    while True:
        state = job_state(directory)
        running = state['status'] == 'running'
        if stream_live:
            out_chunk, out_offset = log_bytes(directory / 'stdout.log', 16384, out_offset, running)
            if out_chunk:
                _emit_live_stderr(out_chunk)
            err_chunk, err_offset = log_bytes(directory / 'stderr.log', 16384, err_offset, running)
            if err_chunk:
                _emit_live_stderr(err_chunk)
        if not running:
            stdout_text, stdout_trunc = read_file_capped(directory / 'stdout.log', max_bytes)
            stderr_text, stderr_trunc = read_file_capped(directory / 'stderr.log', max_bytes)
            metrics = {}
            try:
                metrics = json.loads((directory / 'metrics.json').read_text(encoding='utf-8'))
            except (OSError, ValueError):
                metrics = {}
            shutil.rmtree(directory, ignore_errors=True)
            return {
                'promoted': False,
                'exit_code': state['exit_code'],
                'timed_out': state['status'] == 'timed_out',
                'timeout_reason': state.get('timeout_reason'),
                'stdout': stdout_text,
                'stderr': stderr_text,
                'stdout_truncated': stdout_trunc,
                'stderr_truncated': stderr_trunc,
                'metrics': metrics if isinstance(metrics, dict) else {},
            }
        if time.monotonic() >= deadline:
            stdout_so_far, next_offset = log_bytes(directory / 'stdout.log', max_bytes, 0, True)
            stderr_so_far, _ = log_bytes(directory / 'stderr.log', max_bytes, None, True)
            return {
                'promoted': True,
                'job_id': directory.name,
                'pid': state['pid'],
                'status': 'running',
                'stdout': stdout_so_far,
                'stderr': stderr_so_far,
                'next_offset': next_offset,
            }
        time.sleep(0.05)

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
            if options.get('job_timeout') is not None:
                job_opts['timeout'] = options['job_timeout']
            if options.get('idle_timeout') is not None:
                job_opts['idle_timeout'] = options['idle_timeout']
            res = job_tool('start', job_opts, source)
            return dict(res, commit=commit, worktree_path=wt_path, worktree_cleaned=False, setup_ms=setup_ms)
        except Exception:
            run_git(base_repo, ['worktree', 'remove', '--force', wt_path], env, timeout=30)
            shutil.rmtree(wt_path, ignore_errors=True)
            run_git(base_repo, ['worktree', 'prune'], env, timeout=15)
            raise
    max_bytes = int(options.get('max_output_bytes') or 32768)
    timed_out = False
    timeout_reason = None
    code = 0
    stdout_text = ''
    stderr_text = ''
    stdout_trunc = False
    stderr_trunc = False
    wall_timeout = float(options['timeout'])
    raw_idle = options.get('idle_timeout')
    idle_timeout = float(raw_idle) if raw_idle is not None and float(raw_idle) > 0 else None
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
                prev_size = 0
                last_activity = exec_t0
                deadline = exec_t0 + wall_timeout
                while proc.poll() is None:
                    now = time.monotonic()
                    try:
                        cur_size = os.fstat(out_f.fileno()).st_size + os.fstat(err_f.fileno()).st_size
                    except OSError:
                        cur_size = prev_size
                    if cur_size > prev_size:
                        prev_size = cur_size
                        last_activity = now

                    if now >= deadline:
                        timed_out = True
                        timeout_reason = 'exec_timeout'
                    elif idle_timeout is not None and now >= last_activity + idle_timeout:
                        timed_out = True
                        timeout_reason = 'idle_timeout'

                    if timed_out:
                        grace = _grace_for_timeout(idle_timeout if timeout_reason == 'idle_timeout' else wall_timeout)
                        _terminate_process_group(proc, grace)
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
    metrics = _compute_metrics(
        exec_t0, ru_before, setup_ms=setup_ms,
        worker_timed_out=timed_out, timeout_reason=timeout_reason,
    )
    return {
        'commit': commit,
        'worktree_path': wt_path,
        'worktree_cleaned': not os.path.exists(wt_path),
        'exit_code': code,
        'timed_out': timed_out,
        **({'timeout_reason': timeout_reason} if timeout_reason else {}),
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
    if action == 'exec_or_promote':
        print(json.dumps(exec_or_promote(options, sys.argv[3] if len(sys.argv) > 3 else None), ensure_ascii=True))
        return 0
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
