#!/usr/bin/env python3
"""
Zero-dependency Python 3 File-Queue IPC fallback for OPL Fleet Host (opl-agent-daemon).
Used automatically inside sandboxed environments (such as Gemini App on a fresh Mac without
Homebrew Node) where bundled /Applications binaries are outside Seatbelt while python3 and /tmp
are always accessible.
"""
import json
import os
import re
import secrets
import sys
import time


def unwrap_user_home(raw_home: str) -> str:
    trimmed = (raw_home or "").strip()
    m = re.match(r"^(/Users/[^/]+|/home/[^/]+)/\.gemini(?:/|$)", trimmed)
    return m.group(1) if m else trimmed


STATE_ROOT = os.environ.get("OPL_BRIDGE_STATE_DIR") or "/tmp/opl-gemini-companion"
REAL_HOME = unwrap_user_home(
    os.environ.get("OPL_USER_HOME") or os.environ.get("HOME") or os.path.expanduser("~")
)
_PERSIST_ENV = os.environ.get("OPL_PERSISTENT_HOST_STATE_DIR", "").strip()
if _PERSIST_ENV and _PERSIST_ENV != "off":
    PERSISTENT_HOST_DIR = _PERSIST_ENV
elif (
    REAL_HOME
    and not REAL_HOME.startswith("/tmp")
    and not REAL_HOME.startswith("/private/tmp")
):
    PERSISTENT_HOST_DIR = os.path.join(REAL_HOME, ".local", "state", "opl-fleet", "host")
else:
    PERSISTENT_HOST_DIR = ""


def _read_token_file(file_path: str):
    if not file_path or not os.path.exists(file_path):
        return None
    try:
        with open(file_path, "r", encoding="utf-8") as fh:
            val = fh.read().strip()
        return val if len(val) >= 32 else None
    except OSError:
        return None


def resolve_live_token(state_root: str = STATE_ROOT):
    hot_token_path = os.path.join(state_root, "daemon.token")
    hot_meta_path = os.path.join(state_root, "daemon.json")
    use_persistent = os.path.realpath(state_root) == os.path.realpath(
        "/tmp/opl-gemini-companion"
    )
    persist_token_path = (
        os.path.join(PERSISTENT_HOST_DIR, "daemon.token")
        if (use_persistent and PERSISTENT_HOST_DIR)
        else ""
    )
    persist_meta_path = (
        os.path.join(PERSISTENT_HOST_DIR, "daemon.json")
        if (use_persistent and PERSISTENT_HOST_DIR)
        else ""
    )

    hot_token = _read_token_file(hot_token_path)
    persist_token = _read_token_file(persist_token_path) if use_persistent else None
    token = hot_token or persist_token
    if not token:
        return None

    if not hot_token and persist_token:
        try:
            os.makedirs(state_root, mode=0o700, exist_ok=True)
            fd = os.open(hot_token_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(f"{token}\n")
        except OSError:
            pass

    now = time.time()
    for p in (hot_token_path, hot_meta_path, persist_token_path, persist_meta_path):
        if not p:
            continue
        try:
            os.utime(p, (now, now))
        except OSError:
            pass
    return token


def send_file_ipc(payload: dict, state_root: str = STATE_ROOT, timeout_ms: int = 120_000) -> dict:
    hot_meta = os.path.join(state_root, "daemon.json")
    use_persistent = os.path.realpath(state_root) == os.path.realpath(
        "/tmp/opl-gemini-companion"
    )
    persist_meta = (
        os.path.join(PERSISTENT_HOST_DIR, "daemon.json")
        if (use_persistent and PERSISTENT_HOST_DIR)
        else ""
    )
    has_meta = os.path.exists(hot_meta) or (
        bool(persist_meta) and os.path.exists(persist_meta)
    )
    token = resolve_live_token(state_root)
    if not has_meta or not token:
        extra = f" or {PERSISTENT_HOST_DIR}" if (use_persistent and PERSISTENT_HOST_DIR) else ""
        raise RuntimeError(
            f"opl-agent-daemon state not found in {state_root}{extra}. Ensure OPL Fleet Bridge is running."
        )

    req_dir = os.path.join(state_root, "ipc", "req")
    res_dir = os.path.join(state_root, "ipc", "res")
    os.makedirs(req_dir, mode=0o700, exist_ok=True)
    os.makedirs(res_dir, mode=0o700, exist_ok=True)

    req_id = f"{int(time.time() * 1000):x}_{secrets.token_hex(6)}"
    filename = f"{req_id}.json"
    tmp_path = os.path.join(req_dir, f".{filename}.tmp")
    req_path = os.path.join(req_dir, filename)
    res_path = os.path.join(res_dir, filename)

    body = json.dumps({"id": req_id, "token": token, **payload})
    fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(body)
    os.replace(tmp_path, req_path)

    deadline = time.monotonic() + (timeout_ms / 1000.0)
    try:
        while time.monotonic() < deadline:
            if os.path.exists(res_path):
                try:
                    with open(res_path, "r", encoding="utf-8") as fh:
                        parsed = json.load(fh)
                    try:
                        os.unlink(res_path)
                    except OSError:
                        pass
                    return parsed
                except (OSError, ValueError):
                    pass
            time.sleep(0.025)
        raise RuntimeError(f"opl-agent-daemon file IPC timed out after {timeout_ms}ms")
    finally:
        for p in (tmp_path, req_path, res_path):
            try:
                if os.path.exists(p):
                    os.unlink(p)
            except OSError:
                pass


def resolve_local_host_id(state_root: str) -> str:
    resp = send_file_ipc(
        {"action": "remote_tool", "name": "list_remote_hosts", "args": {"probe": False}},
        state_root=state_root,
        timeout_ms=8000,
    )
    if not resp.get("ok"):
        raise RuntimeError(resp.get("error") or "Failed to query Fleet hosts from opl-agent-daemon.")
    hosts = (resp.get("result") or {}).get("hosts") or []
    for item in hosts:
        if isinstance(item, dict) and item.get("is_local") is True and item.get("host_id"):
            return str(item["host_id"])
    if hosts and isinstance(hosts[0], dict) and hosts[0].get("host_id"):
        return str(hosts[0]["host_id"])
    raise RuntimeError("No approved local host found in OPL Fleet registry.")


def print_usage() -> None:
    sys.stderr.write(
        "Usage:\n"
        "  opl-host-exec [--cwd <dir>] [--host <local|auto|host_id>] [--timeout <sec>] [--json] -- <cmd> [args...]\n"
        '  opl-host-exec [--cwd <dir>] [--host <local|auto|host_id>] [--timeout <sec>] [--json] -c "<shell command>"\n'
        "  opl-host-exec --ping\n"
        "  opl-host-exec --rpc '<daemon-rpc-json>'\n"
        "  opl-host-exec --gemini-event <taskId> --kind <progress|question|completed|failed> [--turn <N>] [--message <text>] [--summary-file <path>] [--wait-reply] [--timeout <sec>]\n"
    )


def main(argv: list[str]) -> int:
    host = "local"
    cwd = os.getcwd()
    explicit_cwd = False
    timeout_sec = None
    shell_command = None
    raw_rpc = None
    ping_only = False
    json_output = False
    gemini_event_task_id = None
    gemini_event_kind = None
    gemini_event_turn = None
    gemini_event_message = None
    gemini_event_summary_file = None
    gemini_event_wait_reply = False
    cmd_argv: list[str] = []

    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--":
            cmd_argv = argv[i + 1 :]
            break
        if arg in ("--help", "-h"):
            print_usage()
            return 0
        if arg == "--ping":
            ping_only = True
            i += 1
            continue
        if arg == "--json":
            json_output = True
            i += 1
            continue
        if arg == "--host" and i + 1 < len(argv):
            host = argv[i + 1]
            i += 2
            continue
        if arg == "--cwd" and i + 1 < len(argv):
            cwd = argv[i + 1]
            explicit_cwd = True
            i += 2
            continue
        if arg in ("--timeout", "--timeout-sec") and i + 1 < len(argv):
            timeout_sec = int(argv[i + 1])
            i += 2
            continue
        if arg in ("-c", "--command") and i + 1 < len(argv):
            shell_command = argv[i + 1]
            i += 2
            continue
        if arg == "--rpc" and i + 1 < len(argv):
            raw_rpc = argv[i + 1]
            i += 2
            continue
        if arg == "--gemini-event" and i + 1 < len(argv):
            gemini_event_task_id = argv[i + 1]
            i += 2
            continue
        if arg == "--kind" and i + 1 < len(argv):
            gemini_event_kind = argv[i + 1]
            i += 2
            continue
        if arg == "--turn" and i + 1 < len(argv):
            gemini_event_turn = int(argv[i + 1])
            i += 2
            continue
        if arg == "--message" and i + 1 < len(argv):
            gemini_event_message = argv[i + 1]
            i += 2
            continue
        if arg == "--summary-file" and i + 1 < len(argv):
            gemini_event_summary_file = argv[i + 1]
            i += 2
            continue
        if arg == "--wait-reply":
            gemini_event_wait_reply = True
            i += 1
            continue
        if not arg.startswith("-"):
            cmd_argv = argv[i:]
            break
        raise RuntimeError(f"Unknown option: {arg}")

    state_root = os.environ.get("OPL_BRIDGE_STATE_DIR") or STATE_ROOT

    if ping_only:
        resp = send_file_ipc({"action": "ping"}, state_root=state_root, timeout_ms=5000)
        sys.stdout.write(json.dumps(resp, indent=2) + "\n")
        return 0 if resp.get("ok") else 1

    if raw_rpc is not None:
        payload = json.loads(sys.stdin.read() if raw_rpc == "-" else raw_rpc)
        t_ms = max(5000, ((timeout_sec or 120) * 1000) + 15_000)
        resp = send_file_ipc(payload, state_root=state_root, timeout_ms=t_ms)
        sys.stdout.write(json.dumps(resp, indent=2) + "\n")
        return 0 if resp.get("ok") else 1

    if gemini_event_task_id:
        kind = gemini_event_kind or "progress"
        eff_timeout = timeout_sec if (isinstance(timeout_sec, int) and timeout_sec > 0) else (3600 if gemini_event_wait_reply else 60)
        cb_args: dict = {
            "task_id": gemini_event_task_id,
            "kind": kind,
            "wait_reply": gemini_event_wait_reply,
            "timeout_sec": eff_timeout,
        }
        if isinstance(gemini_event_turn, int) and gemini_event_turn > 0:
            cb_args["turn_seq"] = gemini_event_turn
        if gemini_event_message is not None:
            cb_args["message"] = gemini_event_message
        if gemini_event_summary_file:
            cb_args["summary_file"] = gemini_event_summary_file
        resp = send_file_ipc(
            {"action": "gemini_supervisor_callback", "args": cb_args},
            state_root=state_root,
            timeout_ms=max(15_000, eff_timeout * 1000 + 15_000),
        )
        if not resp.get("ok"):
            if json_output:
                sys.stdout.write(json.dumps(resp, indent=2) + "\n")
            else:
                sys.stderr.write(f"[opl-host-exec] {resp.get('error') or 'Gemini supervisor callback failed.'}\n")
            return 1
        res_obj = resp.get("result") or {}
        if json_output:
            sys.stdout.write(json.dumps(res_obj, indent=2) + "\n")
        elif gemini_event_wait_reply and isinstance(res_obj.get("answer"), str):
            sys.stdout.write(res_obj["answer"] + "\n")
        else:
            sys.stdout.write(json.dumps(res_obj) + "\n")
        return 0

    if shell_command is None and not cmd_argv:
        print_usage()
        return 2

    resolved_host = resolve_local_host_id(state_root) if (not host or host == "local") else host
    if explicit_cwd:
        effective_cwd = cwd
    elif resolved_host != "auto" and cwd and "/.gemini/users/" not in cwd:
        effective_cwd = cwd
    else:
        effective_cwd = REAL_HOME or None

    exec_args: dict = {"host": resolved_host}
    if effective_cwd:
        exec_args["cwd"] = effective_cwd
    if isinstance(timeout_sec, int) and timeout_sec > 0:
        exec_args["timeout_sec"] = timeout_sec
    if shell_command is not None:
        exec_args["command"] = shell_command
    else:
        exec_args["argv"] = cmd_argv

    ipc_timeout_ms = max(30_000, ((timeout_sec if (isinstance(timeout_sec, int) and timeout_sec > 0) else 180) + 25) * 1000)
    resp = send_file_ipc(
        {"action": "remote_tool", "name": "remote_exec", "args": exec_args},
        state_root=state_root,
        timeout_ms=ipc_timeout_ms,
    )

    if not resp.get("ok"):
        if json_output:
            sys.stdout.write(json.dumps(resp, indent=2) + "\n")
        else:
            sys.stderr.write(f"[opl-host-exec] {resp.get('error') or 'Execution failed.'}\n")
        return 1

    res = resp.get("result") or {}
    if json_output:
        sys.stdout.write(json.dumps(res, indent=2) + "\n")
    else:
        out_str = res.get("stdout")
        if isinstance(out_str, str) and out_str:
            sys.stdout.write(out_str if out_str.endswith("\n") else out_str + "\n")
        err_str = res.get("stderr")
        if isinstance(err_str, str) and err_str:
            sys.stderr.write(err_str if err_str.endswith("\n") else err_str + "\n")

    if isinstance(res.get("exit_code"), int):
        return int(res["exit_code"])
    return 124 if res.get("timed_out") else 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Exception as exc:  # noqa: BLE001
        sys.stderr.write(f"[opl-host-exec] {exc}\n")
        sys.exit(1)
