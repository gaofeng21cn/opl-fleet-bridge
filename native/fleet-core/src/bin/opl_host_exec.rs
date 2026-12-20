use serde_json::{json, Map, Value};
use std::env;
use std::ffi::CString;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::process;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const DEFAULT_STATE_ROOT: &str = "/tmp/opl-gemini-companion";

pub fn unwrap_user_home(raw_home: &str) -> String {
    let trimmed = raw_home.trim();
    for prefix in ["/Users/", "/home/"] {
        if let Some(rest) = trimmed.strip_prefix(prefix) {
            if let Some(slash_idx) = rest.find('/') {
                let user = &rest[..slash_idx];
                let tail = &rest[slash_idx..];
                if !user.is_empty() && (tail == "/.gemini" || tail.starts_with("/.gemini/")) {
                    return format!("{prefix}{user}");
                }
            }
        }
    }
    trimmed.to_string()
}

fn real_home() -> String {
    let raw = env::var("OPL_USER_HOME")
        .ok()
        .filter(|s| !s.is_empty())
        .or_else(|| env::var("HOME").ok().filter(|s| !s.is_empty()))
        .unwrap_or_default();
    unwrap_user_home(&raw)
}

fn persistent_host_dir(rhome: &str) -> Option<PathBuf> {
    if let Ok(explicit) = env::var("OPL_PERSISTENT_HOST_STATE_DIR") {
        if explicit == "off" {
            return None;
        }
        if !explicit.trim().is_empty() {
            return Some(PathBuf::from(explicit));
        }
    }
    if !rhome.is_empty() && !rhome.starts_with("/tmp") && !rhome.starts_with("/private/tmp") {
        Some(Path::new(rhome).join(".local/state/opl-fleet/host"))
    } else {
        None
    }
}

fn read_token_file(p: &Path) -> Option<String> {
    let txt = fs::read_to_string(p).ok()?;
    let trimmed = txt.trim().to_string();
    if trimmed.len() >= 32 {
        Some(trimmed)
    } else {
        None
    }
}

fn touch_now(p: &Path) {
    if let Ok(c_path) = CString::new(p.as_os_str().as_bytes()) {
        unsafe {
            libc::utimes(c_path.as_ptr(), std::ptr::null());
        }
    }
}

fn mkdir_0700(p: &Path) -> io::Result<()> {
    fs::DirBuilder::new().recursive(true).mode(0o700).create(p)
}

fn same_canonical_or_resolved(a: &Path, b: &Path) -> bool {
    let ca = fs::canonicalize(a).unwrap_or_else(|_| a.to_path_buf());
    let cb = fs::canonicalize(b).unwrap_or_else(|_| b.to_path_buf());
    ca == cb
}

fn resolve_live_token(state_root: &Path, p_dir: Option<&Path>) -> Option<String> {
    let hot_token_path = state_root.join("daemon.token");
    let hot_meta_path = state_root.join("daemon.json");
    let use_persistent = same_canonical_or_resolved(state_root, Path::new(DEFAULT_STATE_ROOT));

    let hot_token = read_token_file(&hot_token_path);
    let p_token_path = p_dir.map(|d| d.join("daemon.token"));
    let p_meta_path = p_dir.map(|d| d.join("daemon.json"));
    let persistent_token = if use_persistent {
        p_token_path.as_deref().and_then(read_token_file)
    } else {
        None
    };

    let token = hot_token.clone().or(persistent_token.clone())?;
    if hot_token.is_none() && persistent_token.is_some() {
        let _ = mkdir_0700(state_root);
        if let Ok(mut f) = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&hot_token_path)
        {
            let _ = writeln!(f, "{token}");
        }
    }

    touch_now(&hot_token_path);
    touch_now(&hot_meta_path);
    if use_persistent {
        if let Some(ref pt) = p_token_path {
            touch_now(pt);
        }
        if let Some(ref pm) = p_meta_path {
            touch_now(pm);
        }
    }
    Some(token)
}

fn random_hex_6() -> String {
    let mut buf = [0u8; 6];
    if let Ok(mut f) = File::open("/dev/urandom") {
        let _ = f.read_exact(&mut buf);
    } else {
        let ns = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .subsec_nanos();
        for (i, b) in buf.iter_mut().enumerate() {
            *b = ((ns >> ((i % 4) * 8)) as u8) ^ (process::id() as u8);
        }
    }
    buf.iter().map(|b| format!("{b:02x}")).collect()
}

fn to_base36(mut n: u128) -> String {
    const DIGITS: &[u8] = b"0123456789abcdefghijklmnopqrstuvwxyz";
    if n == 0 {
        return "0".to_string();
    }
    let mut chars = Vec::new();
    while n > 0 {
        chars.push(DIGITS[(n % 36) as usize] as char);
        n /= 36;
    }
    chars.into_iter().rev().collect()
}

struct CleanupGuard(Vec<PathBuf>);
impl Drop for CleanupGuard {
    fn drop(&mut self) {
        for tmp in &self.0 {
            let _ = fs::remove_file(tmp);
        }
    }
}

fn send_file_ipc(payload: Value, state_root: &Path, timeout_ms: u64) -> Result<Value, String> {
    let rhome = real_home();
    let p_dir = persistent_host_dir(&rhome);
    let hot_meta = state_root.join("daemon.json");
    let use_persistent = same_canonical_or_resolved(state_root, Path::new(DEFAULT_STATE_ROOT));
    let has_meta = hot_meta.exists()
        || (use_persistent
            && p_dir
                .as_deref()
                .map(|d| d.join("daemon.json").exists())
                .unwrap_or(false));
    let token = resolve_live_token(state_root, p_dir.as_deref());
    if !has_meta || token.is_none() {
        let extra = if use_persistent {
            p_dir
                .as_ref()
                .map(|d| format!(" or {}", d.display()))
                .unwrap_or_default()
        } else {
            String::new()
        };
        return Err(format!(
            "opl-agent-daemon state not found in {}{}. Ensure OPL Fleet Bridge is running.",
            state_root.display(),
            extra
        ));
    }
    let token = token.unwrap();

    let req_dir = state_root.join("ipc/req");
    let res_dir = state_root.join("ipc/res");
    mkdir_0700(&req_dir).map_err(|e| format!("failed to create ipc/req: {e}"))?;
    mkdir_0700(&res_dir).map_err(|e| format!("failed to create ipc/res: {e}"))?;

    let now_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis();
    let req_id = format!("{}_{}", to_base36(now_ms), random_hex_6());
    let filename = format!("{req_id}.json");
    let tmp_path = req_dir.join(format!(".{filename}.tmp"));
    let req_path = req_dir.join(&filename);
    let res_path = res_dir.join(&filename);

    let _guard = CleanupGuard(vec![tmp_path.clone(), req_path.clone(), res_path.clone()]);

    let mut req_obj = Map::new();
    if let Value::Object(m) = payload {
        for (k, v) in m {
            req_obj.insert(k, v);
        }
    }
    req_obj.insert("id".to_string(), Value::String(req_id));
    req_obj.insert("token".to_string(), Value::String(token));

    {
        let mut f = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&tmp_path)
            .map_err(|e| format!("failed to write request tmp: {e}"))?;
        let bytes = serde_json::to_vec(&Value::Object(req_obj)).map_err(|e| e.to_string())?;
        f.write_all(&bytes)
            .map_err(|e| format!("failed to write request payload: {e}"))?;
        f.flush().ok();
    }
    fs::rename(&tmp_path, &req_path).map_err(|e| format!("failed to commit IPC request: {e}"))?;

    let deadline = Instant::now() + Duration::from_millis(timeout_ms);
    let mut poll_ms = 8u64;
    while Instant::now() < deadline {
        if res_path.exists() {
            if let Ok(raw) = fs::read_to_string(&res_path) {
                if let Ok(parsed) = serde_json::from_str::<Value>(&raw) {
                    let _ = fs::remove_file(&res_path);
                    return Ok(parsed);
                }
            }
        }
        thread::sleep(Duration::from_millis(poll_ms));
        if poll_ms < 25 {
            poll_ms = (poll_ms + 4).min(25);
        }
    }

    Err(format!(
        "opl-agent-daemon file IPC timed out after {timeout_ms}ms"
    ))
}

fn resolve_local_host_id(state_root: &Path) -> Result<String, String> {
    let resp = send_file_ipc(
        json!({
            "action": "remote_tool",
            "name": "list_remote_hosts",
            "args": { "probe": false }
        }),
        state_root,
        8000,
    )?;
    if resp.get("ok").and_then(Value::as_bool) != Some(true) {
        return Err(resp
            .get("error")
            .and_then(Value::as_str)
            .unwrap_or("Failed to query Fleet hosts from opl-agent-daemon.")
            .to_string());
    }
    let hosts = resp
        .get("result")
        .and_then(|r| r.get("hosts"))
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    for h in &hosts {
        if h.get("is_local").and_then(Value::as_bool) == Some(true) {
            if let Some(id) = h.get("host_id").and_then(Value::as_str) {
                return Ok(id.to_string());
            }
        }
    }
    if let Some(first_id) = hosts
        .first()
        .and_then(|h| h.get("host_id"))
        .and_then(Value::as_str)
    {
        return Ok(first_id.to_string());
    }
    Err("No approved local host found in OPL Fleet registry.".to_string())
}

fn print_usage() {
    eprintln!(
        "Usage:\n  \
         opl-host-exec [--cwd <dir>] [--host <local|auto|host_id>] [--timeout <sec>] [--json] -- <cmd> [args...]\n  \
         opl-host-exec [--cwd <dir>] [--host <local|auto|host_id>] [--timeout <sec>] [--json] -c \"<shell command>\"\n  \
         opl-host-exec --ping\n  \
         opl-host-exec --rpc '<daemon-rpc-json>'"
    );
}

fn run_cli(argv: &[String]) -> Result<i32, String> {
    let mut host = "local".to_string();
    let mut cwd = env::current_dir()
        .ok()
        .map(|p| p.to_string_lossy().to_string())
        .unwrap_or_default();
    let mut explicit_cwd = false;
    let mut timeout_sec: Option<i64> = None;
    let mut shell_command: Option<String> = None;
    let mut raw_rpc: Option<String> = None;
    let mut ping_only = false;
    let mut json_output = false;
    let mut cmd_argv: Vec<String> = Vec::new();

    let mut i = 0;
    while i < argv.len() {
        let arg = &argv[i];
        if arg == "--" {
            cmd_argv = argv[i + 1..].to_vec();
            break;
        }
        if arg == "--help" || arg == "-h" {
            print_usage();
            return Ok(0);
        }
        if arg == "--ping" {
            ping_only = true;
            i += 1;
            continue;
        }
        if arg == "--json" {
            json_output = true;
            i += 1;
            continue;
        }
        if arg == "--host" && i + 1 < argv.len() {
            host = argv[i + 1].clone();
            i += 2;
            continue;
        }
        if arg == "--cwd" && i + 1 < argv.len() {
            cwd = argv[i + 1].clone();
            explicit_cwd = true;
            i += 2;
            continue;
        }
        if (arg == "--timeout" || arg == "--timeout-sec") && i + 1 < argv.len() {
            timeout_sec = argv[i + 1].parse::<i64>().ok();
            i += 2;
            continue;
        }
        if (arg == "-c" || arg == "--command") && i + 1 < argv.len() {
            shell_command = Some(argv[i + 1].clone());
            i += 2;
            continue;
        }
        if arg == "--rpc" && i + 1 < argv.len() {
            raw_rpc = Some(argv[i + 1].clone());
            i += 2;
            continue;
        }
        if !arg.starts_with('-') {
            cmd_argv = argv[i..].to_vec();
            break;
        }
        return Err(format!("Unknown option: {arg}"));
    }

    let state_root_str = env::var("OPL_BRIDGE_STATE_DIR")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| DEFAULT_STATE_ROOT.to_string());
    let state_root = PathBuf::from(&state_root_str);

    if ping_only {
        let resp = send_file_ipc(json!({ "action": "ping" }), &state_root, 5000)?;
        println!("{}", serde_json::to_string_pretty(&resp).unwrap());
        return Ok(if resp.get("ok").and_then(Value::as_bool) == Some(true) {
            0
        } else {
            1
        });
    }

    if let Some(rpc_arg) = raw_rpc {
        let raw_text = if rpc_arg == "-" {
            let mut s = String::new();
            io::stdin()
                .read_to_string(&mut s)
                .map_err(|e| e.to_string())?;
            s
        } else {
            rpc_arg
        };
        let payload: Value = serde_json::from_str(&raw_text).map_err(|e| e.to_string())?;
        let base_sec = timeout_sec.filter(|&v| v > 0).unwrap_or(120) as u64;
        let timeout_ms = 5000u64.max(base_sec * 1000 + 15_000);
        let resp = send_file_ipc(payload, &state_root, timeout_ms)?;
        println!("{}", serde_json::to_string_pretty(&resp).unwrap());
        return Ok(if resp.get("ok").and_then(Value::as_bool) == Some(true) {
            0
        } else {
            1
        });
    }

    if shell_command.is_none() && cmd_argv.is_empty() {
        print_usage();
        return Ok(2);
    }

    let resolved_host = if host.is_empty() || host == "local" {
        resolve_local_host_id(&state_root)?
    } else {
        host
    };

    let rhome = real_home();
    let effective_cwd = if explicit_cwd {
        Some(cwd)
    } else if resolved_host != "auto" && !cwd.is_empty() && !cwd.contains("/.gemini/users/") {
        Some(cwd)
    } else if !rhome.is_empty() {
        Some(rhome)
    } else {
        None
    };

    let mut exec_args = Map::new();
    exec_args.insert("host".to_string(), Value::String(resolved_host));
    if let Some(c) = effective_cwd {
        if !c.is_empty() {
            exec_args.insert("cwd".to_string(), Value::String(c));
        }
    }
    if let Some(t) = timeout_sec {
        if t > 0 {
            exec_args.insert("timeout_sec".to_string(), json!(t));
        }
    }
    if let Some(sc) = shell_command {
        exec_args.insert("command".to_string(), Value::String(sc));
    } else {
        exec_args.insert("argv".to_string(), json!(cmd_argv));
    }

    let base_sec = timeout_sec.filter(|&v| v > 0).unwrap_or(180) as u64;
    let ipc_timeout_ms = 30_000u64.max((base_sec + 25) * 1000);

    let resp = send_file_ipc(
        json!({
            "action": "remote_tool",
            "name": "remote_exec",
            "args": Value::Object(exec_args),
        }),
        &state_root,
        ipc_timeout_ms,
    )?;

    if resp.get("ok").and_then(Value::as_bool) != Some(true) {
        if json_output {
            println!("{}", serde_json::to_string_pretty(&resp).unwrap());
        } else {
            let msg = resp
                .get("error")
                .and_then(Value::as_str)
                .unwrap_or("Execution failed.");
            eprintln!("[opl-host-exec] {msg}");
        }
        return Ok(1);
    }

    let res = resp.get("result").cloned().unwrap_or_else(|| json!({}));
    if json_output {
        println!("{}", serde_json::to_string_pretty(&res).unwrap());
    } else {
        if let Some(out_s) = res.get("stdout").and_then(Value::as_str) {
            if !out_s.is_empty() {
                print!("{out_s}");
                if !out_s.ends_with('\n') {
                    println!();
                }
                let _ = io::stdout().flush();
            }
        }
        if let Some(err_s) = res.get("stderr").and_then(Value::as_str) {
            if !err_s.is_empty() {
                eprint!("{err_s}");
                if !err_s.ends_with('\n') {
                    eprintln!();
                }
                let _ = io::stderr().flush();
            }
        }
    }

    let code = if let Some(c) = res.get("exit_code").and_then(Value::as_i64) {
        c as i32
    } else if res.get("timed_out").and_then(Value::as_bool) == Some(true) {
        124
    } else {
        0
    };
    Ok(code)
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    match run_cli(&args) {
        Ok(code) => process::exit(code),
        Err(err) => {
            eprintln!("[opl-host-exec] {err}");
            process::exit(1);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_unwrap_user_home_strips_gemini_sandbox_suffix() {
        assert_eq!(
            unwrap_user_home("/Users/alice/.gemini/users/user1"),
            "/Users/alice"
        );
        assert_eq!(unwrap_user_home("/Users/alice"), "/Users/alice");
        assert_eq!(unwrap_user_home("/home/dev/.gemini"), "/home/dev");
    }

    #[test]
    fn test_mock_file_ipc_roundtrip() {
        let root = env::temp_dir().join(format!("opl_ipc_test_{}", process::id()));
        let _ = fs::remove_dir_all(&root);
        mkdir_0700(&root).unwrap();
        fs::write(root.join("daemon.json"), "{}").unwrap();
        fs::write(
            root.join("daemon.token"),
            "0123456789abcdef0123456789abcdef\n",
        )
        .unwrap();

        let root_clone = root.clone();
        let responder = thread::spawn(move || {
            let req_dir = root_clone.join("ipc/req");
            let res_dir = root_clone.join("ipc/res");
            let deadline = Instant::now() + Duration::from_secs(3);
            while Instant::now() < deadline {
                if let Ok(entries) = fs::read_dir(&req_dir) {
                    for e in entries.flatten() {
                        let name = e.file_name().to_string_lossy().to_string();
                        if !name.starts_with('.') && name.ends_with(".json") {
                            let val: Value =
                                serde_json::from_str(&fs::read_to_string(e.path()).unwrap())
                                    .unwrap();
                            let _ = fs::remove_file(e.path());
                            let resp = json!({
                                "id": val["id"],
                                "ok": true,
                                "pong": true
                            });
                            fs::write(res_dir.join(name), resp.to_string()).unwrap();
                            return;
                        }
                    }
                }
                thread::sleep(Duration::from_millis(5));
            }
        });

        let out = send_file_ipc(json!({"action": "ping"}), &root, 3000).unwrap();
        responder.join().unwrap();
        assert_eq!(out["ok"], true);
        assert_eq!(out["pong"], true);
        let _ = fs::remove_dir_all(&root);
    }
}
