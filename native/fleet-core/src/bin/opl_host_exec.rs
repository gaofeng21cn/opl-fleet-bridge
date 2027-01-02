use serde_json::{json, Map, Value};
use std::env;
use std::ffi::CString;
use std::fs::{self, File, OpenOptions};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::os::unix::net::UnixStream;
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

fn read_daemon_pid(state_root: &Path) -> Value {
    fs::read_to_string(state_root.join("daemon.json"))
        .ok()
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
        .and_then(|v| v.get("pid").cloned())
        .unwrap_or(Value::Null)
}

fn send_daemon_rpc_with_transport(
    mut payload: Value,
    state_root: &Path,
    timeout_ms: u64,
) -> Result<(Value, &'static str), String> {
    let pref = env::var("OPL_DAEMON_TRANSPORT")
        .unwrap_or_else(|_| "auto".to_string())
        .trim()
        .to_lowercase();
    let allow_uds = pref != "file_ipc";
    let sock_path = env::var("OPL_DAEMON_SOCKET")
        .ok()
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| state_root.join("daemon.sock"));
    if allow_uds && sock_path.exists() {
        let rhome = real_home();
        let p_dir = persistent_host_dir(&rhome);
        if let Some(token) = resolve_live_token(state_root, p_dir.as_deref()) {
            let req_id = format!("rust_{}_{}", process::id(), random_hex_6());
            if let Some(map) = payload.as_object_mut() {
                map.entry("id".to_string()).or_insert_with(|| Value::String(req_id));
                map.insert("token".to_string(), Value::String(token));
            }
            if let Ok(stream) = UnixStream::connect(&sock_path) {
                let dur = Some(Duration::from_millis(timeout_ms.max(1000)));
                let _ = stream.set_read_timeout(dur);
                let _ = stream.set_write_timeout(dur);
                let mut writer = stream.try_clone().map_err(|e| e.to_string())?;
                let line = format!("{}\n", serde_json::to_string(&payload).map_err(|e| e.to_string())?);
                if writer.write_all(line.as_bytes()).is_ok() && writer.flush().is_ok() {
                    let mut reader = BufReader::new(stream);
                    let mut resp_line = String::new();
                    let n = reader.read_line(&mut resp_line).map_err(|e| format!("Unix socket read error: {e}"))?;
                    if n == 0 {
                        return Err("Unix socket closed without response".to_string());
                    }
                    let val = serde_json::from_str::<Value>(resp_line.trim())
                        .map_err(|e| format!("Invalid Unix socket JSON response: {e}"))?;
                    return Ok((val, "unix_socket"));
                }
                if pref == "unix_socket" {
                    return Err("Unix socket write failed".to_string());
                }
            } else if pref == "unix_socket" {
                return Err(format!("Failed to connect Unix socket: {}", sock_path.display()));
            }
        }
    }
    send_file_ipc(payload, state_root, timeout_ms).map(|v| (v, "file_ipc"))
}

fn send_daemon_rpc(payload: Value, state_root: &Path, timeout_ms: u64) -> Result<Value, String> {
    send_daemon_rpc_with_transport(payload, state_root, timeout_ms).map(|(v, _)| v)
}

fn run_mcp_stdio(profile: &str, state_root: &Path) -> Result<i32, String> {
    let profile_norm = match profile {
        "runner" | "remote" | "desktop" | "fleet" => profile,
        _ => return Err(format!("Unsupported MCP stdio profile: {profile}")),
    };
    let server_name = match profile_norm {
        "runner" => "opl-agent-runner",
        "remote" => "opl-remote-compute",
        "desktop" => "opl-desktop-control",
        _ => "opl-fleet-mcp",
    };
    let pkg_version = env::var("OPL_FLEET_HOST_VERSION")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            serde_json::from_str::<Value>(include_str!("../../../../modules/fleet-host/package.json"))
                .ok()
                .and_then(|v| v.get("version").and_then(Value::as_str).map(ToString::to_string))
        })
        .unwrap_or_else(|| env!("CARGO_PKG_VERSION").to_string());
    let server_version = pkg_version.as_str();
    let desk_session_id = format!("rust_mcp_{}_{}", process::id(), random_hex_6());
    let mut runner_tools = std::collections::HashSet::<String>::new();
    let mut remote_tools = std::collections::HashSet::<String>::new();
    let mut desktop_initialized = false;
    let mut carrier: Option<String> = env::var("OPL_ORIGIN_CARRIER").ok().filter(|s| !s.is_empty());

    let stdin = io::stdin();
    let stdout = io::stdout();
    let write_json = |val: &Value| {
        if let Ok(s) = serde_json::to_string(val) {
            let mut out = stdout.lock();
            let _ = writeln!(out, "{s}");
            let _ = out.flush();
        }
    };

    for line_res in stdin.lock().lines() {
        let Ok(line) = line_res else { break };
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let req: Value = match serde_json::from_str(trimmed) {
            Ok(v) => v,
            Err(_) => {
                write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": Value::Null,
                    "error": { "code": -32700, "message": "Parse error" }
                }));
                continue;
            }
        };
        let Some(id) = req.get("id").cloned() else {
            continue;
        };
        if id.is_null() && req.get("method").is_none() {
            continue;
        }
        let method = req.get("method").and_then(Value::as_str).unwrap_or("");
        let params = req.get("params").cloned().unwrap_or_else(|| json!({}));

        match method {
            "initialize" => {
                if let Some(cname) = params.pointer("/clientInfo/name").and_then(Value::as_str) {
                    let lower = cname.to_ascii_lowercase();
                    carrier = Some(if lower.contains("codex") {
                        "codex".to_string()
                    } else if lower.contains("antigravity") || lower == "agy" {
                        "antigravity".to_string()
                    } else if lower.contains("gemini") {
                        "gemini".to_string()
                    } else if lower.contains("claude") {
                        "claude".to_string()
                    } else {
                        lower.chars().take(32).collect()
                    });
                }
                let requested_proto = params
                    .get("protocolVersion")
                    .and_then(Value::as_str)
                    .unwrap_or("2024-11-05");
                let proto = match requested_proto {
                    "2024-11-05" | "2025-03-26" | "2025-06-18" | "2025-11-25" => requested_proto,
                    _ => "2024-11-05",
                };
                write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": {
                        "protocolVersion": proto,
                        "capabilities": { "tools": {} },
                        "serverInfo": { "name": server_name, "version": server_version }
                    }
                }));
            }
            "ping" => {
                write_json(&json!({ "jsonrpc": "2.0", "id": id, "result": {} }));
            }
            "tools/list" => {
                let mut tools: Vec<Value> = Vec::new();
                if profile_norm != "desktop" {
                    if let Ok(resp) = send_daemon_rpc(
                        json!({ "action": "list_tools", "profile": profile_norm }),
                        state_root,
                        5000,
                    ) {
                        if resp.get("ok").and_then(Value::as_bool) == Some(true) {
                            if let Some(arr) = resp.pointer("/result/tools").and_then(Value::as_array) {
                                tools.extend(arr.iter().cloned());
                            }
                            if let Some(arr) = resp.pointer("/result/runner_tool_names").and_then(Value::as_array) {
                                for n in arr.iter().filter_map(Value::as_str) {
                                    runner_tools.insert(n.to_string());
                                }
                            }
                            if let Some(arr) = resp.pointer("/result/remote_tool_names").and_then(Value::as_array) {
                                for n in arr.iter().filter_map(Value::as_str) {
                                    remote_tools.insert(n.to_string());
                                }
                            }
                        }
                    }
                }
                if profile_norm == "desktop" || profile_norm == "fleet" {
                    if !desktop_initialized {
                        if let Ok(init_res) = send_daemon_rpc(
                            json!({
                                "action": "desktop_rpc",
                                "session_id": desk_session_id,
                                "message": {
                                    "jsonrpc": "2.0",
                                    "id": "init_rust",
                                    "method": "initialize",
                                    "params": {
                                        "protocolVersion": "2024-11-05",
                                        "capabilities": {},
                                        "clientInfo": { "name": server_name, "version": server_version }
                                    }
                                },
                                "timeout_ms": 6000
                            }),
                            state_root,
                            8000,
                        ) {
                            if init_res.get("ok").and_then(Value::as_bool) == Some(true) {
                                let _ = send_daemon_rpc(
                                    json!({
                                        "action": "desktop_notify",
                                        "session_id": desk_session_id,
                                        "message": { "jsonrpc": "2.0", "method": "notifications/initialized", "params": {} }
                                    }),
                                    state_root,
                                    3000,
                                );
                                desktop_initialized = true;
                            }
                        }
                    }
                    if desktop_initialized {
                        if let Ok(desk_list) = send_daemon_rpc(
                            json!({
                                "action": "desktop_rpc",
                                "session_id": desk_session_id,
                                "message": { "jsonrpc": "2.0", "id": "list_rust", "method": "tools/list", "params": {} },
                                "timeout_ms": 8000
                            }),
                            state_root,
                            10_000,
                        ) {
                            if let Some(arr) = desk_list
                                .pointer("/result/result/tools")
                                .and_then(Value::as_array)
                            {
                                let seen: std::collections::HashSet<String> = tools
                                    .iter()
                                    .filter_map(|t| t.get("name").and_then(Value::as_str).map(String::from))
                                    .collect();
                                for t in arr {
                                    if let Some(name) = t.get("name").and_then(Value::as_str) {
                                        if !seen.contains(name) {
                                            tools.push(t.clone());
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "result": { "tools": tools }
                }));
            }
            "tools/call" => {
                let tool_name = params.get("name").and_then(Value::as_str).unwrap_or("");
                let mut tool_args = params.get("arguments").cloned().unwrap_or_else(|| json!({}));
                let is_remote = profile_norm == "remote"
                    || (profile_norm == "fleet" && remote_tools.contains(tool_name))
                    || tool_name.starts_with("remote_")
                    || tool_name == "list_remote_hosts"
                    || tool_name == "select_remote_host"
                    || tool_name == "discover_fleet_nodes"
                    || tool_name == "fleet_dispatch_analytics";
                let is_runner = profile_norm == "runner"
                    || (profile_norm == "fleet" && runner_tools.contains(tool_name));

                if is_remote {
                    if let (Some(c), Some(map)) = (carrier.as_ref(), tool_args.as_object_mut()) {
                        if matches!(tool_name, "remote_exec" | "remote_job_start" | "remote_repo_run") {
                            map.entry("_origin_carrier".to_string()).or_insert_with(|| Value::String(c.clone()));
                        }
                    }
                    let tsec = tool_args
                        .get("timeout_sec")
                        .and_then(Value::as_u64)
                        .unwrap_or(180);
                    let timeout_ms = 30_000u64.max((tsec + 30) * 1000);
                    match send_daemon_rpc(
                        json!({ "action": "remote_tool", "name": tool_name, "args": tool_args }),
                        state_root,
                        timeout_ms,
                    ) {
                        Ok(resp) if resp.get("ok").and_then(Value::as_bool) == Some(true) => {
                            let text = serde_json::to_string(resp.get("result").unwrap_or(&json!({}))).unwrap_or_default();
                            write_json(&json!({
                                "jsonrpc": "2.0",
                                "id": id,
                                "result": { "content": [{ "type": "text", "text": text }] }
                            }));
                        }
                        Ok(resp) => {
                            let err = resp.get("error").and_then(Value::as_str).unwrap_or("Execution failed");
                            write_json(&json!({
                                "jsonrpc": "2.0",
                                "id": id,
                                "result": { "isError": true, "content": [{ "type": "text", "text": json!({"error": err}).to_string() }] }
                            }));
                        }
                        Err(e) => {
                            write_json(&json!({
                                "jsonrpc": "2.0",
                                "id": id,
                                "result": { "isError": true, "content": [{ "type": "text", "text": json!({"error": e}).to_string() }] }
                            }));
                        }
                    }
                } else if is_runner {
                    match send_daemon_rpc_with_transport(
                        json!({ "action": "tool", "name": tool_name, "args": tool_args }),
                        state_root,
                        180_000,
                    ) {
                        Ok((resp, transport)) if resp.get("ok").and_then(Value::as_bool) == Some(true) => {
                            let mut data = resp.get("result").cloned().unwrap_or_else(|| json!({}));
                            if tool_name == "list_backends" {
                                if let Some(obj) = data.as_object_mut() {
                                    obj.insert("execution_mode".to_string(), Value::String("daemon".to_string()));
                                    obj.insert("daemon_transport".to_string(), Value::String(transport.to_string()));
                                    obj.insert("daemon_pid".to_string(), read_daemon_pid(state_root));
                                }
                            }
                            let text = serde_json::to_string(&data).unwrap_or_default();
                            write_json(&json!({
                                "jsonrpc": "2.0",
                                "id": id,
                                "result": { "content": [{ "type": "text", "text": text }] }
                            }));
                        }
                        Ok((resp, _)) => {
                            let err = resp.get("error").and_then(Value::as_str).unwrap_or("Runner call failed");
                            write_json(&json!({
                                "jsonrpc": "2.0",
                                "id": id,
                                "result": { "isError": true, "content": [{ "type": "text", "text": json!({"error": err}).to_string() }] }
                            }));
                        }
                        Err(e) => {
                            write_json(&json!({
                                "jsonrpc": "2.0",
                                "id": id,
                                "result": { "isError": true, "content": [{ "type": "text", "text": json!({"error": e}).to_string() }] }
                            }));
                        }
                    }
                } else {
                    match send_daemon_rpc(
                        json!({
                            "action": "desktop_rpc",
                            "session_id": desk_session_id,
                            "message": { "jsonrpc": "2.0", "id": id, "method": "tools/call", "params": { "name": tool_name, "arguments": tool_args } },
                            "timeout_ms": 120_000
                        }),
                        state_root,
                        125_000,
                    ) {
                        Ok(resp) if resp.get("ok").and_then(Value::as_bool) == Some(true) => {
                            if let Some(err_obj) = resp.pointer("/result/error") {
                                let msg = err_obj.get("message").and_then(Value::as_str).unwrap_or("Desktop tool failed");
                                write_json(&json!({
                                    "jsonrpc": "2.0",
                                    "id": id,
                                    "result": { "isError": true, "content": [{ "type": "text", "text": json!({"error": msg}).to_string() }] }
                                }));
                            } else {
                                let res_val = resp.pointer("/result/result").cloned().unwrap_or_else(|| json!({}));
                                write_json(&json!({ "jsonrpc": "2.0", "id": id, "result": res_val }));
                            }
                        }
                        Ok(resp) => {
                            let err = resp.get("error").and_then(Value::as_str).unwrap_or("Desktop call failed");
                            write_json(&json!({
                                "jsonrpc": "2.0",
                                "id": id,
                                "result": { "isError": true, "content": [{ "type": "text", "text": json!({"error": err}).to_string() }] }
                            }));
                        }
                        Err(e) => {
                            write_json(&json!({
                                "jsonrpc": "2.0",
                                "id": id,
                                "result": { "isError": true, "content": [{ "type": "text", "text": json!({"error": e}).to_string() }] }
                            }));
                        }
                    }
                }
            }
            _ => {
                write_json(&json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "error": { "code": -32601, "message": "Method not found" }
                }));
            }
        }
    }
    Ok(0)
}

fn print_usage() {
    eprintln!(
        "Usage:\n  \
         opl-host-exec [--cwd <dir>] [--host <local|auto|host_id>] [--timeout <sec>] [--json] -- <cmd> [args...]\n  \
         opl-host-exec [--cwd <dir>] [--host <local|auto|host_id>] [--timeout <sec>] [--json] -c \"<shell command>\"\n  \
         opl-host-exec --mcp-stdio <fleet|runner|remote|desktop>\n  \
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
    let mut mcp_stdio_profile: Option<String> = None;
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
        if arg == "--mcp-stdio" && i + 1 < argv.len() {
            mcp_stdio_profile = Some(argv[i + 1].clone());
            i += 2;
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

    if let Some(profile) = mcp_stdio_profile {
        return run_mcp_stdio(&profile, &state_root);
    }

    if ping_only {
        let resp = send_daemon_rpc(json!({ "action": "ping" }), &state_root, 5000)?;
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
        let resp = send_daemon_rpc(payload, &state_root, timeout_ms)?;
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

    let resp = send_daemon_rpc(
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
