use serde_json::{json, Map, Value};
use std::env;
use std::ffi::CString;
use std::fs::{self, File, OpenOptions};
use std::io::{self, BufRead, BufReader, Read, Seek, SeekFrom, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
use std::os::unix::io::{AsRawFd, FromRawFd};
use std::os::unix::process::CommandExt;
use std::path::{Component, Path, PathBuf};
use std::process::{self, Child, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

#[derive(Debug)]
struct ToolError(String);

fn expand_tilde(raw: &str) -> PathBuf {
    let home = env::var("HOME").unwrap_or_else(|_| "/tmp".to_string());
    if raw == "~" {
        PathBuf::from(home)
    } else if let Some(rest) = raw.strip_prefix("~/") {
        Path::new(&home).join(rest)
    } else {
        PathBuf::from(raw)
    }
}

fn normalize_lexical(p: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for comp in p.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            other => out.push(other),
        }
    }
    out
}

fn resolve_realpath_relaxed(p: &Path) -> PathBuf {
    if let Ok(canon) = fs::canonicalize(p) {
        return canon;
    }
    if let (Some(parent), Some(name)) = (p.parent(), p.file_name()) {
        if let Ok(canon_parent) = fs::canonicalize(parent) {
            return canon_parent.join(name);
        }
    }
    normalize_lexical(p)
}

fn within(target: &Path, root: &Path) -> bool {
    target == root || target.starts_with(root)
}

fn is_sensitive_write_target(candidate: &Path, home_ssh: &Path) -> bool {
    if within(candidate, home_ssh) {
        return true;
    }
    let s = candidate.to_string_lossy();
    for seg in candidate.components() {
        let piece = seg.as_os_str().to_string_lossy();
        if piece == ".ssh" || piece == "sshd_config" || piece == "sshd_config.d" {
            return true;
        }
    }
    if let Some(base) = candidate.file_name().and_then(|n| n.to_str()) {
        if base == "authorized_keys" || base == "authorized_keys2" {
            return true;
        }
    }
    if matches!(
        s.as_ref(),
        "/etc/passwd" | "/etc/shadow" | "/etc/master.passwd" | "/etc/sudoers"
    ) {
        return true;
    }
    for sys_root in ["/etc/sudoers.d", "/dev", "/proc", "/sys"] {
        if within(candidate, Path::new(sys_root)) {
            return true;
        }
    }
    false
}

fn checked_path(value: &str, roots: Option<&Vec<String>>, write: bool) -> Result<PathBuf, ToolError> {
    let cwd = env::current_dir().unwrap_or_else(|_| PathBuf::from("/"));
    let exp_raw = expand_tilde(value);
    let expanded = if exp_raw.is_absolute() {
        normalize_lexical(&exp_raw)
    } else {
        normalize_lexical(&cwd.join(exp_raw))
    };
    let target = resolve_realpath_relaxed(&expanded);

    if write {
        let home_ssh = resolve_realpath_relaxed(&expand_tilde("~/.ssh"));
        if is_sensitive_write_target(&expanded, &home_ssh)
            || is_sensitive_write_target(&target, &home_ssh)
        {
            return Err(ToolError("拒绝写入敏感路径。".to_string()));
        }
        if let Ok(meta) = fs::symlink_metadata(&expanded) {
            if meta.file_type().is_symlink() {
                return Err(ToolError("写入目标不能是符号链接。".to_string()));
            }
        }
    }

    if let Some(allowed) = roots {
        let ok = allowed
            .iter()
            .any(|r| within(&target, &resolve_realpath_relaxed(&expand_tilde(r))));
        if !ok {
            return Err(ToolError("路径超出了 allowed_remote_roots。".to_string()));
        }
    }
    Ok(target)
}

fn parse_roots(options: &Value) -> Option<Vec<String>> {
    options.get("roots").and_then(Value::as_array).map(|arr| {
        arr.iter()
            .filter_map(|v| v.as_str().map(|s| s.to_string()))
            .collect()
    })
}

fn working_directory(options: &Value) -> Result<PathBuf, ToolError> {
    if let Some(rc) = options.get("_resolved_cwd").and_then(Value::as_str) {
        return Ok(PathBuf::from(rc));
    }
    let roots = parse_roots(options);
    let raw = options
        .get("cwd")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(|s| s.to_string())
        .or_else(|| roots.as_ref().and_then(|r| r.first().cloned()))
        .unwrap_or_else(|| ".".to_string());
    checked_path(&raw, roots.as_ref(), false)
}

fn worker_env() -> Vec<(String, String)> {
    let mut map: std::collections::BTreeMap<String, String> = env::vars().collect();
    let home_dir = expand_tilde("~");
    let existing: Vec<String> = map
        .get("PATH")
        .cloned()
        .unwrap_or_default()
        .split(':')
        .filter(|s| !s.is_empty())
        .map(|s| s.to_string())
        .collect();
    let preferred = [
        home_dir.join(".local/bin").to_string_lossy().to_string(),
        home_dir.join(".orbstack/bin").to_string_lossy().to_string(),
        "/opt/homebrew/bin".to_string(),
        "/usr/local/bin".to_string(),
    ];
    let existing_set: std::collections::HashSet<String> = existing.iter().cloned().collect();
    let mut merged = Vec::new();
    let mut seen = std::collections::HashSet::new();
    for entry in preferred.into_iter().chain(existing.into_iter()) {
        if !entry.is_empty() && seen.insert(entry.clone()) {
            if existing_set.contains(&entry) || Path::new(&entry).is_dir() {
                merged.push(entry);
            }
        }
    }
    map.insert("PATH".to_string(), merged.join(":"));
    map.into_iter().collect()
}

fn random_hex_16() -> String {
    let mut buf = [0u8; 16];
    if let Ok(mut f) = File::open("/dev/urandom") {
        let _ = f.read_exact(&mut buf);
    }
    buf.iter().map(|b| format!("{b:02x}")).collect()
}

fn open_parent_dir_fd(target: &Path) -> Result<i32, ToolError> {
    let parent = target.parent().unwrap_or_else(|| Path::new("/"));
    let parent_c = CString::new(parent.as_os_str().as_bytes())
        .map_err(|_| ToolError("无效路径。".to_string()))?;
    let fd = unsafe {
        libc::open(
            parent_c.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW,
        )
    };
    if fd < 0 {
        return Err(ToolError(format!(
            "远端操作失败（errno={}）。",
            io::Error::last_os_error().raw_os_error().unwrap_or(1)
        )));
    }
    Ok(fd)
}

fn open_existing_reg_at(parent_fd: i32, name_c: &CString) -> Result<Option<File>, ToolError> {
    let fd = unsafe {
        libc::openat(
            parent_fd,
            name_c.as_ptr(),
            libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK,
        )
    };
    if fd < 0 {
        let err = io::Error::last_os_error();
        if err.kind() == io::ErrorKind::NotFound {
            return Ok(None);
        }
        return Err(ToolError(format!(
            "远端操作失败（errno={}）。",
            err.raw_os_error().unwrap_or(1)
        )));
    }
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::fstat(fd, &mut st) } != 0 {
        unsafe { libc::close(fd) };
        return Err(ToolError("无法读取文件状态。".to_string()));
    }
    if (st.st_mode as u32 & libc::S_IFMT as u32) != (libc::S_IFREG as u32) {
        unsafe { libc::close(fd) };
        return Err(ToolError("只支持普通文件。".to_string()));
    }
    Ok(Some(unsafe { File::from_raw_fd(fd) }))
}

const B64_TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

fn base64_encode(input: &[u8]) -> String {
    if input.is_empty() {
        return String::new();
    }
    let mut out = String::with_capacity(((input.len() + 2) / 3) * 4);
    let mut i = 0;
    while i < input.len() {
        let b0 = input[i];
        let b1 = if i + 1 < input.len() { input[i + 1] } else { 0 };
        let b2 = if i + 2 < input.len() { input[i + 2] } else { 0 };
        out.push(B64_TABLE[(b0 >> 2) as usize] as char);
        out.push(B64_TABLE[(((b0 & 0x03) << 4) | (b1 >> 4)) as usize] as char);
        if i + 1 < input.len() {
            out.push(B64_TABLE[(((b1 & 0x0f) << 2) | (b2 >> 6)) as usize] as char);
        } else {
            out.push('=');
        }
        if i + 2 < input.len() {
            out.push(B64_TABLE[(b2 & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
        i += 3;
    }
    out
}

fn b64_val(b: u8) -> Option<u8> {
    match b {
        b'A'..=b'Z' => Some(b - b'A'),
        b'a'..=b'z' => Some(b - b'a' + 26),
        b'0'..=b'9' => Some(b - b'0' + 52),
        b'+' => Some(62),
        b'/' => Some(63),
        _ => None,
    }
}

fn base64_decode(input: &str) -> Result<Vec<u8>, ToolError> {
    let clean: Vec<u8> = input
        .bytes()
        .filter(|b| !b.is_ascii_whitespace())
        .collect();
    if clean.is_empty() {
        return Ok(Vec::new());
    }
    if clean.len() % 4 != 0 {
        return Err(ToolError("无效 base64 长度。".to_string()));
    }
    let mut out = Vec::with_capacity((clean.len() / 4) * 3);
    let mut i = 0;
    while i < clean.len() {
        let a = b64_val(clean[i]).ok_or_else(|| ToolError("无效 base64 字符。".to_string()))?;
        let b = b64_val(clean[i + 1]).ok_or_else(|| ToolError("无效 base64 字符。".to_string()))?;
        out.push((a << 2) | (b >> 4));
        if clean[i + 2] != b'=' {
            let c =
                b64_val(clean[i + 2]).ok_or_else(|| ToolError("无效 base64 字符。".to_string()))?;
            out.push(((b & 0x0f) << 4) | (c >> 2));
            if clean[i + 3] != b'=' {
                let d = b64_val(clean[i + 3])
                    .ok_or_else(|| ToolError("无效 base64 字符。".to_string()))?;
                out.push(((c & 0x03) << 6) | d);
            }
        }
        i += 4;
    }
    Ok(out)
}

#[derive(Clone)]
struct CaptureBuf {
    inner: Arc<Mutex<(Vec<u8>, bool)>>,
    limit: usize,
    stream_tx: Option<(String, Arc<Mutex<io::Stdout>>, &'static str)>,
}

impl CaptureBuf {
    fn new(
        limit: usize,
        stream_tx: Option<(String, Arc<Mutex<io::Stdout>>, &'static str)>,
    ) -> Self {
        Self {
            inner: Arc::new(Mutex::new((Vec::new(), false))),
            limit,
            stream_tx,
        }
    }

    fn push(&self, chunk: &[u8]) {
        if chunk.is_empty() {
            return;
        }
        if let Some((ref id, ref writer, event)) = self.stream_tx {
            let frame = json!({
                "id": id,
                "event": event,
                "data_b64": base64_encode(chunk),
            });
            write_ndjson_frame(writer, &frame);
        }
        let mut guard = self.inner.lock().unwrap();
        let remaining = self.limit.saturating_sub(guard.0.len());
        if chunk.len() > remaining {
            guard.1 = true;
        }
        if remaining > 0 {
            let take = remaining.min(chunk.len());
            guard.0.extend_from_slice(&chunk[..take]);
        }
    }

    fn take(&self) -> (Vec<u8>, bool) {
        let mut guard = self.inner.lock().unwrap();
        (std::mem::take(&mut guard.0), guard.1)
    }
}

#[derive(Clone)]
enum OutputSink {
    Stdio,
    Captured {
        stdout: CaptureBuf,
        stderr: CaptureBuf,
    },
}

impl OutputSink {
    fn write_stdout(&self, bytes: &[u8]) {
        match self {
            OutputSink::Stdio => {
                let mut out = io::stdout().lock();
                let _ = out.write_all(bytes);
                let _ = out.flush();
            }
            OutputSink::Captured { stdout, .. } => stdout.push(bytes),
        }
    }

    fn write_stderr(&self, bytes: &[u8]) {
        match self {
            OutputSink::Stdio => {
                let mut err = io::stderr().lock();
                let _ = err.write_all(bytes);
                let _ = err.flush();
            }
            OutputSink::Captured { stderr, .. } => stderr.push(bytes),
        }
    }

    fn write_stderr_line(&self, line: &str) {
        let mut buf = Vec::with_capacity(line.len() + 1);
        buf.extend_from_slice(line.as_bytes());
        buf.push(b'\n');
        self.write_stderr(&buf);
    }

    fn finish(self) -> (Vec<u8>, Vec<u8>, bool, bool) {
        match self {
            OutputSink::Stdio => (Vec::new(), Vec::new(), false, false),
            OutputSink::Captured { stdout, stderr } => {
                let (o, ot) = stdout.take();
                let (e, et) = stderr.take();
                (o, e, ot, et)
            }
        }
    }
}

fn write_ndjson_frame(writer: &Arc<Mutex<io::Stdout>>, frame: &Value) {
    if let Ok(mut line) = serde_json::to_vec(frame) {
        line.push(b'\n');
        let mut out = writer.lock().unwrap();
        let _ = out.write_all(&line);
        let _ = out.flush();
    }
}

fn file_tool(action: &str, options: &Value) -> Result<(), ToolError> {
    file_tool_io(action, options, None, &OutputSink::Stdio)
}

fn file_tool_io(
    action: &str,
    options: &Value,
    input_bytes: Option<&[u8]>,
    sink: &OutputSink,
) -> Result<(), ToolError> {
    let raw_path = options
        .get("path")
        .and_then(Value::as_str)
        .ok_or_else(|| ToolError("缺少 path 参数。".to_string()))?;
    let roots = parse_roots(options);
    let target = checked_path(raw_path, roots.as_ref(), action == "write")?;
    let name = target
        .file_name()
        .ok_or_else(|| ToolError("只支持普通文件。".to_string()))?;
    let name_c =
        CString::new(name.as_bytes()).map_err(|_| ToolError("无效文件名。".to_string()))?;
    let parent_fd = open_parent_dir_fd(&target)?;

    struct FdClose(i32);
    impl Drop for FdClose {
        fn drop(&mut self) {
            unsafe {
                libc::close(self.0);
            }
        }
    }
    let _parent_guard = FdClose(parent_fd);

    if action == "read" {
        let max_bytes = options.get("max").and_then(Value::as_u64).unwrap_or(65536) as usize;
        let mut f = open_existing_reg_at(parent_fd, &name_c)?
            .ok_or_else(|| ToolError("远端操作失败（errno=2）。".to_string()))?;
        let mut buf = Vec::with_capacity(max_bytes.min(65536) + 1);
        std::io::Read::by_ref(&mut f)
            .take((max_bytes + 1) as u64)
            .read_to_end(&mut buf)
            .map_err(|e| ToolError(format!("读取文件失败: {e}")))?;
        if buf.contains(&0u8) {
            return Err(ToolError(
                "文件含二进制 NUL 字节，请使用其他方式读取。".to_string(),
            ));
        }
        sink.write_stdout(&buf);
        return Ok(());
    }

    if unsafe { libc::flock(parent_fd, libc::LOCK_EX) } != 0 {
        return Err(ToolError("目录加锁失败。".to_string()));
    }
    let mut old_file = open_existing_reg_at(parent_fd, &name_c)?;
    let temp_name = format!(".opl-write-{}", random_hex_16());
    let temp_c = CString::new(temp_name.as_bytes()).unwrap();

    let tmp_fd = unsafe {
        libc::openat(
            parent_fd,
            temp_c.as_ptr(),
            libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL,
            0o600 as libc::c_uint,
        )
    };
    if tmp_fd < 0 {
        return Err(ToolError("创建临时写入文件失败。".to_string()));
    }
    let mut dest = unsafe { File::from_raw_fd(tmp_fd) };
    let write_res = (|| -> Result<(), ToolError> {
        let mut resolved_mode = options.get("mode").and_then(Value::as_u64).map(|m| m as u32);
        if resolved_mode.is_none() {
            if let Some(ref old) = old_file {
                if let Ok(m) = old.metadata() {
                    resolved_mode = Some(m.mode() & 0o777);
                }
            }
        }
        let append = options.get("append").and_then(Value::as_bool) == Some(true);
        if append {
            if let Some(ref mut old) = old_file {
                io::copy(old, &mut dest).map_err(|e| ToolError(e.to_string()))?;
            }
        }
        if let Some(bytes) = input_bytes {
            dest.write_all(bytes)
                .map_err(|e| ToolError(e.to_string()))?;
        } else {
            let mut stdin = io::stdin().lock();
            io::copy(&mut stdin, &mut dest).map_err(|e| ToolError(e.to_string()))?;
        }
        let final_mode = resolved_mode.unwrap_or(0o600) as libc::mode_t;
        unsafe {
            libc::fchmod(dest.as_raw_fd(), final_mode);
        }
        dest.flush().map_err(|e| ToolError(e.to_string()))?;
        dest.sync_all().map_err(|e| ToolError(e.to_string()))?;
        let rc = unsafe {
            libc::renameat(
                parent_fd,
                temp_c.as_ptr(),
                parent_fd,
                name_c.as_ptr(),
            )
        };
        if rc != 0 {
            return Err(ToolError("原子替换文件失败。".to_string()));
        }
        Ok(())
    })();

    drop(dest);
    if write_res.is_err() {
        unsafe {
            libc::unlinkat(parent_fd, temp_c.as_ptr(), 0);
        }
        return write_res;
    }
    sink.write_stdout(b"{}\n");
    Ok(())
}

fn child_rusage() -> (f64, f64, i64) {
    let mut ru: libc::rusage = unsafe { std::mem::zeroed() };
    if unsafe { libc::getrusage(libc::RUSAGE_CHILDREN, &mut ru) } == 0 {
        let u = ru.ru_utime.tv_sec as f64 + (ru.ru_utime.tv_usec as f64) / 1_000_000.0;
        let s = ru.ru_stime.tv_sec as f64 + (ru.ru_stime.tv_usec as f64) / 1_000_000.0;
        (u, s, ru.ru_maxrss as i64)
    } else {
        (0.0, 0.0, 0)
    }
}

fn compute_metrics(
    exec_t0: Instant,
    ru_before: (f64, f64, i64),
    setup_ms: u64,
    worker_timed_out: bool,
    timeout_reason: Option<&str>,
) -> Value {
    let exec_ms = exec_t0.elapsed().as_millis() as u64;
    let (u1, s1, maxrss) = child_rusage();
    let cpu_user_ms = ((u1 - ru_before.0).max(0.0) * 1000.0).round() as u64;
    let cpu_sys_ms = ((s1 - ru_before.1).max(0.0) * 1000.0).round() as u64;

    #[cfg(target_os = "macos")]
    let peak_rss_mb = ((maxrss.max(0) as f64) / (1024.0 * 1024.0) * 100.0).round() / 100.0;
    #[cfg(not(target_os = "macos"))]
    let peak_rss_mb = ((maxrss.max(0) as f64) / 1024.0 * 100.0).round() / 100.0;

    let mut loads = [0.0f64; 3];
    let load_1m = if unsafe { libc::getloadavg(loads.as_mut_ptr(), 1) } >= 1 {
        (loads[0] * 100.0).round() / 100.0
    } else {
        0.0
    };

    let mut m = Map::new();
    m.insert("exec_ms".to_string(), json!(exec_ms));
    m.insert("peak_rss_mb".to_string(), json!(peak_rss_mb));
    m.insert("cpu_user_ms".to_string(), json!(cpu_user_ms));
    m.insert("cpu_sys_ms".to_string(), json!(cpu_sys_ms));
    m.insert("load_1m".to_string(), json!(load_1m));
    m.insert("worker_timed_out".to_string(), json!(worker_timed_out));
    if let Some(tr) = timeout_reason {
        m.insert("timeout_reason".to_string(), json!(tr));
    }
    if setup_ms > 0 {
        m.insert("setup_ms".to_string(), json!(setup_ms));
    }
    Value::Object(m)
}

fn grace_for_timeout(sec: f64) -> Duration {
    Duration::from_secs_f64((sec * 0.5).clamp(0.5, 2.0))
}

fn terminate_process_group(child: &mut Child, grace: Duration) {
    let pid = child.id() as i32;
    unsafe {
        libc::killpg(pid, libc::SIGTERM);
    }
    let deadline = Instant::now() + grace;
    let mut backoff = Duration::from_millis(5);
    loop {
        if let Ok(Some(_)) = child.try_wait() {
            return;
        }
        let now = Instant::now();
        if now >= deadline {
            break;
        }
        thread::sleep(backoff.min(deadline - now));
        backoff = (backoff * 2).min(Duration::from_millis(100));
    }
    if let Ok(None) = child.try_wait() {
        unsafe {
            libc::killpg(pid, libc::SIGKILL);
        }
    }
    let _ = child.wait();
}

fn spawn_exit_notifier(pid: libc::pid_t) -> (mpsc::Receiver<()>, thread::JoinHandle<()>) {
    let (done_tx, done_rx) = mpsc::sync_channel::<()>(1);
    let handle = thread::spawn(move || {
        loop {
            let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
            let rc = unsafe {
                libc::waitid(
                    libc::P_PID,
                    pid as libc::id_t,
                    &mut info,
                    libc::WEXITED | libc::WNOWAIT,
                )
            };
            if rc == -1 && io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            break;
        }
        let _ = done_tx.send(());
    });
    (done_rx, handle)
}

fn terminate_process_group_with_notifier(
    child: &mut Child,
    grace: Duration,
    done_rx: &mpsc::Receiver<()>,
    wait_handle: thread::JoinHandle<()>,
    wait_done: bool,
) {
    let pid = child.id() as i32;
    unsafe {
        libc::killpg(pid, libc::SIGTERM);
    }
    if !wait_done {
        let _ = done_rx.recv_timeout(grace);
    }
    if let Ok(None) = child.try_wait() {
        unsafe {
            libc::killpg(pid, libc::SIGKILL);
        }
    }
    let _ = wait_handle.join();
    let _ = child.wait();
}

fn prepare_exec_target(
    options: &Value,
) -> Result<(Vec<String>, PathBuf, Vec<(String, String)>, Option<String>), ToolError> {
    let runtime = options
        .get("runtime")
        .and_then(Value::as_str)
        .unwrap_or("wsl");
    let roots = parse_roots(options);
    let cwd = if runtime == "windows"
        && options.get("cwd").is_none()
        && roots.is_none()
        && Path::new("/mnt/c").is_dir()
    {
        PathBuf::from("/mnt/c")
    } else {
        working_directory(options)?
    };
    let env_vars = worker_env();
    if runtime == "windows" {
        let path_val = env_vars
            .iter()
            .find(|(k, _)| k == "PATH")
            .map(|(_, v)| v.as_str())
            .unwrap_or("");
        let explicit_ps = env_vars
            .iter()
            .find(|(k, _)| k == "OPL_WSL_POWERSHELL_BIN")
            .map(|(_, v)| v.clone());
        let ps_bin = explicit_ps
            .or_else(|| {
                path_val
                    .split(':')
                    .map(|d| Path::new(d).join("powershell.exe"))
                    .find(|p| p.is_file())
                    .map(|p| p.to_string_lossy().to_string())
            })
            .or_else(|| {
                let sys_ps = "/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe";
                if Path::new(sys_ps).is_file() {
                    Some(sys_ps.to_string())
                } else {
                    None
                }
            });
        let Some(ps) = ps_bin else {
            return Ok((
                Vec::new(),
                cwd,
                env_vars,
                Some("WSLInterop 未就绪或找不到 Windows PowerShell (powershell.exe)。".to_string()),
            ));
        };
        let enc = options
            .get("encoded_command")
            .and_then(Value::as_str)
            .unwrap_or("");
        Ok((
            vec![
                ps,
                "-NoLogo".to_string(),
                "-NoProfile".to_string(),
                "-NonInteractive".to_string(),
                "-InputFormat".to_string(),
                "Text".to_string(),
                "-OutputFormat".to_string(),
                "Text".to_string(),
                "-EncodedCommand".to_string(),
                enc.to_string(),
            ],
            cwd,
            env_vars,
            None,
        ))
    } else {
        let argv: Vec<String> = options
            .get("argv")
            .and_then(Value::as_array)
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(|s| s.to_string()))
                    .collect()
            })
            .unwrap_or_default();
        Ok((argv, cwd, env_vars, None))
    }
}

fn exit_code_from_status(status: process::ExitStatus) -> i32 {
    use std::os::unix::process::ExitStatusExt;
    if let Some(code) = status.code() {
        code
    } else if let Some(sig) = status.signal() {
        128 + sig
    } else {
        1
    }
}

fn exec_command(options: &Value) -> Result<i32, ToolError> {
    exec_command_io(options, &OutputSink::Stdio)
}

fn exec_command_io(options: &Value, sink: &OutputSink) -> Result<i32, ToolError> {
    let (exec_argv, cwd, env_vars, prep_err) = prepare_exec_target(options)?;
    if let Some(err_msg) = prep_err {
        sink.write_stderr_line(&err_msg);
        return Ok(127);
    }
    if exec_argv.is_empty() {
        sink.write_stderr_line("找不到远端命令或工作目录。");
        return Ok(127);
    }

    let emit_metrics = options.get("emit_metrics").and_then(Value::as_bool) == Some(true);
    let wall_timeout = options
        .get("timeout")
        .and_then(Value::as_f64)
        .unwrap_or(30.0);
    let idle_timeout = options
        .get("idle_timeout")
        .and_then(Value::as_f64)
        .filter(|&v| v > 0.0);
    let grace = grace_for_timeout(idle_timeout.unwrap_or(wall_timeout));

    let exec_t0 = Instant::now();
    let ru_before = child_rusage();

    let mut cmd = Command::new(&exec_argv[0]);
    cmd.args(&exec_argv[1..])
        .current_dir(&cwd)
        .env_clear()
        .envs(env_vars)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    unsafe {
        cmd.pre_exec(|| {
            libc::setsid();
            Ok(())
        });
    }

    let mut child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            sink.write_stderr_line("找不到远端命令或工作目录。");
            return Ok(127);
        }
        Err(e) if e.kind() == io::ErrorKind::PermissionDenied => {
            sink.write_stderr_line("远端命令或工作目录权限不足。");
            return Ok(126);
        }
        Err(e) => return Err(ToolError(format!("远端操作失败: {e}"))),
    };

    let last_activity_ms = Arc::new(AtomicU64::new(0));
    let mut out_pipe = child.stdout.take().unwrap();
    let mut err_pipe = child.stderr.take().unwrap();

    let act_out = Arc::clone(&last_activity_ms);
    let t0_out = exec_t0;
    let sink_out = sink.clone();
    let out_thread = thread::spawn(move || {
        let mut buf = [0u8; 16384];
        while let Ok(n) = out_pipe.read(&mut buf) {
            if n == 0 {
                break;
            }
            act_out.store(t0_out.elapsed().as_millis() as u64, Ordering::Relaxed);
            sink_out.write_stdout(&buf[..n]);
        }
    });

    let act_err = Arc::clone(&last_activity_ms);
    let t0_err = exec_t0;
    let sink_err = sink.clone();
    let err_thread = thread::spawn(move || {
        let mut buf = [0u8; 16384];
        while let Ok(n) = err_pipe.read(&mut buf) {
            if n == 0 {
                break;
            }
            act_err.store(t0_err.elapsed().as_millis() as u64, Ordering::Relaxed);
            sink_err.write_stderr(&buf[..n]);
        }
    });

    let wall_dur = Duration::from_secs_f64(wall_timeout);
    let (done_rx, wait_handle) = spawn_exit_notifier(child.id() as libc::pid_t);
    let mut wait_handle_opt = Some(wait_handle);
    let mut wait_done = false;
    let mut fallback_backoff = Duration::from_millis(12);
    let mut timed_out = false;
    let mut timeout_reason: Option<&'static str> = None;
    let mut final_status = None;

    loop {
        match child.try_wait() {
            Ok(Some(st)) => {
                final_status = Some(st);
                break;
            }
            Ok(None) => {}
            Err(_) => break,
        }
        let elapsed = exec_t0.elapsed();
        if elapsed >= wall_dur {
            timed_out = true;
            timeout_reason = Some("exec_timeout");
            if let Some(wh) = wait_handle_opt.take() {
                terminate_process_group_with_notifier(&mut child, grace, &done_rx, wh, wait_done);
            } else {
                terminate_process_group(&mut child, grace);
            }
            break;
        }
        let mut sleep_dur = wall_dur.saturating_sub(elapsed);
        if let Some(idle_sec) = idle_timeout {
            let last_ms = last_activity_ms.load(Ordering::Relaxed);
            let idle_dur = Duration::from_secs_f64(idle_sec);
            let idle_elapsed = elapsed.saturating_sub(Duration::from_millis(last_ms));
            if idle_elapsed >= idle_dur {
                timed_out = true;
                timeout_reason = Some("idle_timeout");
                if let Some(wh) = wait_handle_opt.take() {
                    terminate_process_group_with_notifier(&mut child, grace, &done_rx, wh, wait_done);
                } else {
                    terminate_process_group(&mut child, grace);
                }
                break;
            }
            sleep_dur = sleep_dur.min(idle_dur.saturating_sub(idle_elapsed));
        }
        if wait_done {
            // Unexpected early waitid error: fall back to backed-off polling rather than spinning.
            thread::sleep(sleep_dur.min(fallback_backoff));
            fallback_backoff = (fallback_backoff * 2).min(Duration::from_millis(100));
            continue;
        }
        match done_rx.recv_timeout(sleep_dur.max(Duration::from_millis(1))) {
            Ok(()) | Err(mpsc::RecvTimeoutError::Disconnected) => {
                wait_done = true;
            }
            Err(mpsc::RecvTimeoutError::Timeout) => {}
        }
    }

    if let Some(wh) = wait_handle_opt.take() {
        let _ = wh.join();
    }

    let _ = out_thread.join();
    let _ = err_thread.join();

    let code = if timed_out {
        let msg = if timeout_reason == Some("idle_timeout") {
            "远端命令因长时间无输出已静默超时。"
        } else {
            "远端命令已超时。"
        };
        sink.write_stderr_line(msg);
        124
    } else if let Some(st) = final_status.or_else(|| child.wait().ok()) {
        exit_code_from_status(st)
    } else {
        1
    };

    if emit_metrics {
        let m = compute_metrics(exec_t0, ru_before, 0, timed_out, timeout_reason);
        sink.write_stderr_line(&format!("\n__OPL_METRICS__:{}", serde_json::to_string(&m).unwrap()));
    }
    Ok(code)
}

fn job_root(create: bool) -> Result<PathBuf, ToolError> {
    let root = expand_tilde("~/.opl-remote-jobs");
    if create {
        let _ = fs::DirBuilder::new().recursive(true).mode(0o700).create(&root);
    }
    if let Ok(meta) = fs::symlink_metadata(&root) {
        if meta.file_type().is_symlink() || !meta.is_dir() {
            return Err(ToolError("远端任务目录不可用。".to_string()));
        }
    }
    Ok(root)
}

fn is_valid_job_id(s: &str) -> bool {
    let bytes = s.as_bytes();
    if bytes.len() != 30 || bytes[13] != b'-' {
        return false;
    }
    bytes[..13].iter().all(|b| b.is_ascii_digit())
        && bytes[14..]
            .iter()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(b))
}

fn atomic_text(path: &Path, val: &str) -> io::Result<()> {
    let fname = path.file_name().and_then(|s| s.to_str()).unwrap_or("tmp");
    let tmp = path.with_file_name(format!(".{fname}-{}", random_hex_16()));
    {
        let mut f = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&tmp)?;
        f.write_all(val.as_bytes())?;
        f.flush()?;
    }
    fs::rename(&tmp, path)
}

fn number_file(path: &Path) -> Option<i64> {
    fs::read_to_string(path).ok()?.trim().parse::<i64>().ok()
}

fn text_file(path: &Path) -> Option<String> {
    let s = fs::read_to_string(path).ok()?.trim().to_string();
    if s.is_empty() {
        None
    } else {
        Some(s)
    }
}

fn now_utc_iso() -> String {
    let dur = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default();
    let secs = dur.as_secs() as i64;
    let micros = dur.subsec_micros();
    let days = secs.div_euclid(86_400);
    let sod = secs.rem_euclid(86_400);
    let (h, m, s) = (sod / 3600, (sod % 3600) / 60, sod % 60);
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let mo = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if mo <= 2 { y + 1 } else { y };
    format!("{year:04}-{mo:02}-{d:02}T{h:02}:{m:02}:{s:02}.{micros:06}+00:00")
}

fn terminal_job_map(dir: &Path, pid: Option<i64>, code: i64) -> Map<String, Value> {
    let mut m = Map::new();
    m.insert("pid".to_string(), pid.map(|v| json!(v)).unwrap_or(Value::Null));
    if let Some(reason) = text_file(&dir.join("timeout_reason")) {
        m.insert("status".to_string(), json!("timed_out"));
        m.insert("timed_out".to_string(), json!(true));
        m.insert("timeout_reason".to_string(), json!(reason));
        m.insert("exit_code".to_string(), json!(code));
    } else {
        m.insert(
            "status".to_string(),
            json!(if code == 0 { "completed" } else { "failed" }),
        );
        m.insert("exit_code".to_string(), json!(code));
    }
    m
}

fn job_state(dir: &Path) -> Map<String, Value> {
    let pid = number_file(&dir.join("pid"));
    if let Some(code) = number_file(&dir.join("exit_code")) {
        return terminal_job_map(dir, pid, code);
    }
    if let Ok(lock_file) = File::open(dir.join("running")) {
        let rc = unsafe { libc::flock(lock_file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
        if rc != 0 {
            let mut m = Map::new();
            m.insert("pid".to_string(), pid.map(|v| json!(v)).unwrap_or(Value::Null));
            m.insert("status".to_string(), json!("running"));
            m.insert("exit_code".to_string(), Value::Null);
            return m;
        }
        unsafe {
            libc::flock(lock_file.as_raw_fd(), libc::LOCK_UN);
        }
        if let Some(code) = number_file(&dir.join("exit_code")) {
            return terminal_job_map(dir, pid, code);
        }
    }
    let mut m = Map::new();
    m.insert("pid".to_string(), pid.map(|v| json!(v)).unwrap_or(Value::Null));
    m.insert("status".to_string(), json!("failed"));
    m.insert("exit_code".to_string(), json!(1));
    m
}

fn log_bytes(path: &Path, max_bytes: usize, offset: Option<u64>, running: bool) -> (String, u64) {
    let Ok(mut f) = File::open(path) else {
        return (String::new(), 0);
    };
    let size = f.metadata().map(|m| m.len()).unwrap_or(0);
    let start = match offset {
        Some(off) => off.min(size),
        None => size.saturating_sub(max_bytes as u64),
    };
    if f.seek(SeekFrom::Start(start)).is_err() {
        return (String::new(), 0);
    }
    let mut data = Vec::with_capacity(max_bytes.min(65536));
    let _ = f.take(max_bytes as u64).read_to_end(&mut data);

    let mut skipped = 0usize;
    if start > 0 {
        while skipped < data.len() && (data[skipped] & 0xc0) == 0x80 {
            skipped += 1;
        }
    }
    let slice = &data[skipped..];
    let at_eof = start + (data.len() as u64) >= size;
    if running || !at_eof {
        // Trim incomplete trailing UTF-8 sequence if still streaming
        let mut valid_len = slice.len();
        for back in 1..=3.min(slice.len()) {
            if std::str::from_utf8(&slice[..slice.len() - back + 1]).is_ok() {
                break;
            }
            let b = slice[slice.len() - back];
            if (b & 0xc0) == 0xc0 {
                // Start of multi-byte sequence that wasn't complete
                if std::str::from_utf8(&slice[slice.len() - back..]).is_err() {
                    valid_len = slice.len() - back;
                }
                break;
            }
        }
        let text = String::from_utf8_lossy(&slice[..valid_len]).to_string();
        (text, start + (skipped + valid_len) as u64)
    } else {
        (
            String::from_utf8_lossy(slice).to_string(),
            start + data.len() as u64,
        )
    }
}

fn cleanup_job_worktree(meta: &Value) {
    let Some(wt_info) = meta.get("worktree_cleanup").and_then(Value::as_object) else {
        return;
    };
    let Some(wt_path) = wt_info.get("worktree_path").and_then(Value::as_str) else {
        return;
    };
    if wt_path.is_empty() || !Path::new(wt_path).exists() {
        return;
    }
    let env_vars = worker_env();
    if let Some(base_repo) = wt_info.get("base_repo").and_then(Value::as_str) {
        if Path::new(base_repo).is_dir() {
            let _ = Command::new("git")
                .args(["-C", base_repo, "worktree", "remove", "--force", wt_path])
                .envs(env_vars.clone())
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status();
            let _ = fs::remove_dir_all(wt_path);
            let _ = Command::new("git")
                .args(["-C", base_repo, "worktree", "prune"])
                .envs(env_vars)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status();
            return;
        }
    }
    let _ = fs::remove_dir_all(wt_path);
}

fn read_terminal_event(dir: &Path, state: &Map<String, Value>) -> Option<Value> {
    if state.get("status").and_then(Value::as_str) == Some("running") {
        return None;
    }
    if dir.join("terminal_acked").exists() {
        return None;
    }
    let meta: Value = fs::read_to_string(dir.join("meta.json"))
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_else(|| json!({}));

    if OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(dir.join("worktree_cleaned"))
        .is_ok()
    {
        cleanup_job_worktree(&meta);
    }

    let finished_at = text_file(&dir.join("finished_at")).unwrap_or_else(now_utc_iso);
    let metrics: Value = fs::read_to_string(dir.join("metrics.json"))
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_else(|| json!({}));

    Some(json!({
        "started_at": meta.get("started_at").cloned().unwrap_or(Value::Null),
        "finished_at": finished_at,
        "summary": meta.get("summary").cloned().unwrap_or(Value::Null),
        "cwd": meta.get("cwd").cloned().unwrap_or(Value::Null),
        "lease": meta.get("lease").cloned().unwrap_or(Value::Null),
        "timeout_reason": state.get("timeout_reason").cloned().unwrap_or(Value::Null),
        "metrics": if metrics.is_object() { metrics } else { json!({}) },
    }))
}

fn write_terminal_exit(dir: &Path, code: i32, timeout_reason: Option<&str>) {
    if let Some(tr) = timeout_reason {
        let _ = atomic_text(&dir.join("timeout_reason"), tr);
    }
    let _ = atomic_text(&dir.join("finished_at"), &now_utc_iso());
    let _ = atomic_text(&dir.join("exit_code"), &code.to_string());
}

fn job_worker(dir: &Path, options: &Value, lock_fd: i32) {
    let _held_lock = unsafe { File::from_raw_fd(lock_fd) };
    unsafe {
        libc::signal(libc::SIGTERM, libc::SIG_IGN);
        libc::signal(libc::SIGHUP, libc::SIG_IGN);
    }
    let _ = atomic_text(&dir.join("pid"), &process::id().to_string());
    let t0 = Instant::now();
    let ru_before = child_rusage();
    let wall_timeout = options
        .get("timeout")
        .and_then(Value::as_f64)
        .filter(|&v| v > 0.0);
    let idle_timeout = options
        .get("idle_timeout")
        .and_then(Value::as_f64)
        .filter(|&v| v > 0.0);

    let argv: Vec<String> = options
        .get("argv")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|v| v.as_str().map(|s| s.to_string()))
                .collect()
        })
        .unwrap_or_default();
    let cwd = options.get("cwd").and_then(Value::as_str).unwrap_or(".");

    let out_file = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(dir.join("stdout.log"));
    let err_file = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(dir.join("stderr.log"));

    let (Ok(out_f), Ok(mut err_f)) = (out_file, err_file) else {
        write_terminal_exit(dir, 126, None);
        return;
    };
    let Ok(err_f_child) = err_f.try_clone() else {
        write_terminal_exit(dir, 126, None);
        return;
    };
    let Ok(out_f_child) = out_f.try_clone() else {
        write_terminal_exit(dir, 126, None);
        return;
    };

    if argv.is_empty() {
        write_terminal_exit(dir, 127, None);
        return;
    }

    let mut cmd = Command::new(&argv[0]);
    cmd.args(&argv[1..])
        .current_dir(cwd)
        .env_clear()
        .envs(worker_env())
        .stdin(Stdio::null())
        .stdout(Stdio::from(out_f_child))
        .stderr(Stdio::from(err_f_child));
    unsafe {
        cmd.pre_exec(|| {
            libc::setsid();
            Ok(())
        });
    }

    let Ok(mut child) = cmd.spawn() else {
        write_terminal_exit(dir, 126, None);
        return;
    };
    let _ = atomic_text(&dir.join("child_pgid"), &child.id().to_string());

    let mut last_activity = Instant::now();
    let mut prev_bytes = 0u64;
    let (done_rx, wait_handle) = spawn_exit_notifier(child.id() as libc::pid_t);
    let mut wait_handle_opt = Some(wait_handle);
    let mut wait_done = false;
    let mut poll_backoff = Duration::from_millis(50);

    loop {
        if let Ok(Some(st)) = child.try_wait() {
            if let Some(wh) = wait_handle_opt.take() {
                let _ = wh.join();
            }
            let m = compute_metrics(t0, ru_before, 0, false, None);
            let _ = atomic_text(&dir.join("metrics.json"), &m.to_string());
            write_terminal_exit(dir, exit_code_from_status(st), None);
            return;
        }
        let cur_bytes = out_f.metadata().map(|m| m.len()).unwrap_or(0)
            + err_f.metadata().map(|m| m.len()).unwrap_or(0);
        if cur_bytes > prev_bytes {
            prev_bytes = cur_bytes;
            last_activity = Instant::now();
        }
        if dir.join("cancel").exists() {
            if let Some(wh) = wait_handle_opt.take() {
                terminate_process_group_with_notifier(&mut child, Duration::from_secs(2), &done_rx, wh, wait_done);
            } else {
                terminate_process_group(&mut child, Duration::from_secs(2));
            }
            let rc = child
                .try_wait()
                .ok()
                .flatten()
                .map(exit_code_from_status)
                .unwrap_or(137);
            let m = compute_metrics(t0, ru_before, 0, false, None);
            let _ = atomic_text(&dir.join("metrics.json"), &m.to_string());
            write_terminal_exit(dir, if rc == 0 { 137 } else { rc }, None);
            return;
        }

        let mut timed_reason: Option<&'static str> = None;
        if let Some(wt) = wall_timeout {
            if t0.elapsed() >= Duration::from_secs_f64(wt) {
                timed_reason = Some("exec_timeout");
            }
        }
        if timed_reason.is_none() {
            if let Some(it) = idle_timeout {
                if last_activity.elapsed() >= Duration::from_secs_f64(it) {
                    timed_reason = Some("idle_timeout");
                }
            }
        }
        if let Some(tr) = timed_reason {
            let base = if tr == "idle_timeout" {
                idle_timeout.unwrap_or(10.0)
            } else {
                wall_timeout.unwrap_or(10.0)
            };
            if let Some(wh) = wait_handle_opt.take() {
                terminate_process_group_with_notifier(&mut child, grace_for_timeout(base), &done_rx, wh, wait_done);
            } else {
                terminate_process_group(&mut child, grace_for_timeout(base));
            }
            let msg = if tr == "idle_timeout" {
                "\n远端命令因长时间无输出已静默超时。\n"
            } else {
                "\n远端命令已超时。\n"
            };
            let _ = err_f.write_all(msg.as_bytes());
            let _ = err_f.flush();
            let m = compute_metrics(t0, ru_before, 0, true, Some(tr));
            let _ = atomic_text(&dir.join("metrics.json"), &m.to_string());
            write_terminal_exit(dir, 124, Some(tr));
            return;
        }
        if wait_done {
            thread::sleep(poll_backoff);
        } else {
            match done_rx.recv_timeout(poll_backoff) {
                Ok(()) | Err(mpsc::RecvTimeoutError::Disconnected) => {
                    wait_done = true;
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {}
            }
        }
        poll_backoff = (poll_backoff + Duration::from_millis(25)).min(Duration::from_millis(250));
    }
}

fn reap_crashed_orphan_job(dir: &Path, kill_orphan_pgid: bool) -> bool {
    if dir.join("exit_code").exists() {
        return false;
    }
    let running_path = dir.join("running");
    let Ok(lock_file) = OpenOptions::new().read(true).write(true).open(&running_path) else {
        return false;
    };
    let lock_fd = lock_file.as_raw_fd();
    if unsafe { libc::flock(lock_fd, libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return false;
    }
    struct FlockRelease(i32);
    impl Drop for FlockRelease {
        fn drop(&mut self) {
            unsafe {
                libc::flock(self.0, libc::LOCK_UN);
            }
        }
    }
    let _guard = FlockRelease(lock_fd);

    if dir.join("exit_code").exists() {
        return false;
    }

    if kill_orphan_pgid {
        if let Some(cpgid) = number_file(&dir.join("child_pgid")) {
            let my_pgid = unsafe { libc::getpgrp() } as i64;
            if cpgid > 1 && cpgid != my_pgid {
                unsafe {
                    if libc::killpg(cpgid as i32, 0) == 0 {
                        libc::killpg(cpgid as i32, libc::SIGTERM);
                        thread::sleep(Duration::from_millis(40));
                        let _ = libc::killpg(cpgid as i32, libc::SIGKILL);
                    }
                }
            }
        }
    }

    if OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(dir.join("worktree_cleaned"))
        .is_ok()
    {
        if let Ok(raw) = fs::read_to_string(dir.join("meta.json")) {
            if let Ok(v) = serde_json::from_str::<Value>(&raw) {
                cleanup_job_worktree(&v);
            }
        }
    }

    write_terminal_exit(dir, 137, Some("supervisor_crash_reaped"));
    true
}

fn reap_orphans_in_root(root: &Path, kill_orphan_pgid: bool) -> Vec<String> {
    let mut reaped = Vec::new();
    let Ok(entries) = fs::read_dir(root) else {
        return reaped;
    };
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if !is_valid_job_id(&name) {
            continue;
        }
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if ft.is_symlink() || !ft.is_dir() {
            continue;
        }
        if reap_crashed_orphan_job(&entry.path(), kill_orphan_pgid) {
            reaped.push(name);
            if reaped.len() >= 256 {
                break;
            }
        }
    }
    reaped.sort();
    reaped
}

fn count_active_jobs_in_root(root: &Path) -> usize {
    let Ok(entries) = fs::read_dir(root) else {
        return 0;
    };
    let mut active = 0usize;
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if !is_valid_job_id(&name) {
            continue;
        }
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if ft.is_symlink() || !ft.is_dir() {
            continue;
        }
        let dir = entry.path();
        if dir.join("exit_code").exists() {
            continue;
        }
        if let Ok(lock_file) = File::open(dir.join("running")) {
            let rc = unsafe { libc::flock(lock_file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
            if rc != 0 {
                active += 1;
            } else {
                unsafe {
                    libc::flock(lock_file.as_raw_fd(), libc::LOCK_UN);
                }
            }
        }
    }
    active
}

fn probe_local_daemon_busy(port: u16, field: &str, timeout_ms: u64) -> u64 {
    use std::net::{SocketAddr, TcpStream};
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    let dur = Duration::from_millis(timeout_ms.max(40));
    let Ok(mut stream) = TcpStream::connect_timeout(&addr, dur) else {
        return 0;
    };
    let enable: libc::c_int = 1;
    unsafe {
        let _ = libc::setsockopt(
            stream.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_KEEPALIVE,
            &enable as *const _ as *const libc::c_void,
            std::mem::size_of_val(&enable) as libc::socklen_t,
        );
    }
    let _ = stream.set_read_timeout(Some(dur));
    let _ = stream.set_write_timeout(Some(dur));
    let req = format!(
        "GET /healthz HTTP/1.0\r\nHost: 127.0.0.1:{port}\r\nAccept: application/json\r\nConnection: close\r\n\r\n"
    );
    if stream.write_all(req.as_bytes()).is_err() {
        return 0;
    }
    let mut raw = String::new();
    if stream.read_to_string(&mut raw).is_err() {
        return 0;
    }
    let Some((_, body)) = raw.split_once("\r\n\r\n").or_else(|| raw.split_once("\n\n")) else {
        return 0;
    };
    serde_json::from_str::<Value>(body.trim())
        .ok()
        .and_then(|v| v.get(field).and_then(Value::as_u64))
        .unwrap_or(0)
}

fn read_local_active_leases_from_snapshot(snap_override: Option<&Path>) -> u64 {
    let snap_path = match snap_override {
        Some(p) => p.to_path_buf(),
        None => {
            if let Ok(explicit) = env::var("OPL_FLEET_LEASE_SNAPSHOT") {
                if !explicit.trim().is_empty() {
                    expand_tilde(explicit.trim())
                } else {
                    expand_tilde("~/.local/state/opl-flow/fleet/controller/lease_snapshot.json")
                }
            } else if let Ok(sr) = env::var("OPL_FLEET_STATE_ROOT") {
                if !sr.trim().is_empty() {
                    expand_tilde(sr.trim()).join("controller/lease_snapshot.json")
                } else {
                    expand_tilde("~/.local/state/opl-flow/fleet/controller/lease_snapshot.json")
                }
            } else {
                expand_tilde("~/.local/state/opl-flow/fleet/controller/lease_snapshot.json")
            }
        }
    };
    let Ok(raw) = fs::read_to_string(&snap_path) else {
        return 0;
    };
    let Ok(doc) = serde_json::from_str::<Value>(&raw) else {
        return 0;
    };
    doc.get("leases")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter(|item| item.get("state").and_then(Value::as_str) == Some("leased"))
                .count() as u64
        })
        .unwrap_or(0)
}

fn compute_keepawake_status_for_root(
    root: &Path,
    snap_override: Option<&Path>,
    probe_daemons: bool,
    idle_release_seconds: u64,
) -> Value {
    let active_worker_jobs = count_active_jobs_in_root(root) as u64;
    let active_leases = read_local_active_leases_from_snapshot(snap_override);
    let (renderd_busy, voxcpm_busy) = if probe_daemons {
        (
            probe_local_daemon_busy(18930, "busyJobs", 250),
            probe_local_daemon_busy(18940, "workers_busy", 250),
        )
    } else {
        (0, 0)
    };
    let keepawake_required =
        active_worker_jobs > 0 || active_leases > 0 || renderd_busy > 0 || voxcpm_busy > 0;
    json!({
        "schema": "opl_remote_worker_keepawake.v1",
        "ok": true,
        "active_worker_jobs": active_worker_jobs,
        "active_leases": active_leases,
        "renderd_busy_jobs": renderd_busy,
        "voxcpm_busy_workers": voxcpm_busy,
        "keepawake_required": keepawake_required,
        "idle_release_seconds": idle_release_seconds
    })
}

fn clean_jobs(root: &Path) {
    let _ = reap_orphans_in_root(root, true);
    let Ok(entries) = fs::read_dir(root) else {
        return;
    };
    let cutoff = SystemTime::now()
        .checked_sub(Duration::from_secs(7 * 86_400))
        .unwrap_or(UNIX_EPOCH);
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if !is_valid_job_id(&name) {
            continue;
        }
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if ft.is_symlink() || !ft.is_dir() {
            continue;
        }
        let dir = entry.path();
        let code_file = dir.join("exit_code");
        if let Ok(meta) = fs::metadata(&code_file) {
            if meta.is_file() && meta.modified().map(|m| m < cutoff).unwrap_or(false) {
                if let Ok(raw) = fs::read_to_string(dir.join("meta.json")) {
                    if let Ok(v) = serde_json::from_str::<Value>(&raw) {
                        cleanup_job_worktree(&v);
                    }
                }
                let _ = fs::remove_dir_all(&dir);
            }
        }
    }
}

fn job_tool(action: &str, options: &mut Value) -> Result<Value, ToolError> {
    let root = job_root(action == "start")?;
    if action == "reap_orphans" {
        let reaped = if root.is_dir() {
            reap_orphans_in_root(&root, true)
        } else {
            Vec::new()
        };
        return Ok(json!({
            "ok": true,
            "reaped_count": reaped.len(),
            "reaped_jobs": reaped
        }));
    }
    if action == "keepawake_status" {
        let idle_sec = options
            .get("idle_release_seconds")
            .and_then(Value::as_u64)
            .unwrap_or(900);
        let probe_daemons = options
            .get("probe_daemons")
            .and_then(Value::as_bool)
            .unwrap_or(true);
        return Ok(compute_keepawake_status_for_root(
            &root,
            None,
            probe_daemons,
            idle_sec,
        ));
    }
    if action == "list" {
        if !root.is_dir() {
            return Ok(json!({ "jobs": [] }));
        }
        let limit = options.get("limit").and_then(Value::as_u64).unwrap_or(20) as usize;
        let mut dirs: Vec<PathBuf> = fs::read_dir(&root)
            .ok()
            .into_iter()
            .flatten()
            .flatten()
            .filter_map(|e| {
                let name = e.file_name().to_string_lossy().to_string();
                let ft = e.file_type().ok()?;
                if is_valid_job_id(&name) && !ft.is_symlink() && ft.is_dir() {
                    Some(e.path())
                } else {
                    None
                }
            })
            .collect();
        dirs.sort();
        dirs.reverse();
        let mut jobs = Vec::new();
        for d in dirs {
            if d.join("pid").is_file() {
                let mut st = job_state(&d);
                st.insert(
                    "job_id".to_string(),
                    json!(d.file_name().unwrap().to_string_lossy()),
                );
                jobs.push(Value::Object(st));
                if jobs.len() == limit {
                    break;
                }
            }
        }
        return Ok(json!({ "jobs": jobs }));
    }

    let id = options
        .get("id")
        .and_then(Value::as_str)
        .ok_or_else(|| ToolError("缺少 id 参数。".to_string()))?
        .to_string();
    let dir = root.join(&id);

    if action == "start" {
        let cwd = working_directory(options)?;
        if !cwd.is_dir() {
            return Err(ToolError("远端工作目录不存在。".to_string()));
        }
        if let Some(obj) = options.as_object_mut() {
            obj.insert("cwd".to_string(), json!(cwd.to_string_lossy()));
        }
        fs::DirBuilder::new()
            .mode(0o700)
            .create(&dir)
            .map_err(|e| ToolError(format!("创建任务目录失败: {e}")))?;

        let now_sec = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs_f64();
        let mut meta = Map::new();
        meta.insert("job_id".to_string(), json!(id));
        meta.insert("created_at".to_string(), json!(now_sec));
        meta.insert(
            "started_at".to_string(),
            options.get("started_at").cloned().unwrap_or(Value::Null),
        );
        meta.insert(
            "summary".to_string(),
            options.get("summary").cloned().unwrap_or(Value::Null),
        );
        meta.insert("cwd".to_string(), json!(cwd.to_string_lossy()));
        for field in ["lease", "worktree_cleanup", "timeout", "idle_timeout"] {
            if let Some(v) = options.get(field) {
                if !v.is_null() {
                    meta.insert(field.to_string(), v.clone());
                }
            }
        }
        atomic_text(
            &dir.join("meta.json"),
            &Value::Object(meta).to_string(),
        )
        .map_err(|e| ToolError(e.to_string()))?;

        let lock_file = OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(dir.join("running"))
            .map_err(|e| ToolError(e.to_string()))?;
        let lock_fd = lock_file.as_raw_fd();
        if unsafe { libc::flock(lock_fd, libc::LOCK_EX) } != 0 {
            return Err(ToolError("后台任务锁初始化失败。".to_string()));
        }

        // Clear FD_CLOEXEC so the detached supervisor child inherits lock_fd
        unsafe {
            let flags = libc::fcntl(lock_fd, libc::F_GETFD);
            if flags >= 0 {
                libc::fcntl(lock_fd, libc::F_SETFD, flags & !libc::FD_CLOEXEC);
            }
        }

        let self_exe = env::current_exe().map_err(|e| ToolError(e.to_string()))?;
        let mut worker_cmd = Command::new(&self_exe);
        worker_cmd
            .args(["worker", &options.to_string(), &lock_fd.to_string()])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        unsafe {
            worker_cmd.pre_exec(|| {
                libc::setsid();
                Ok(())
            });
        }
        let mut proc = worker_cmd
            .spawn()
            .map_err(|e| ToolError(format!("后台任务启动失败: {e}")))?;
        drop(lock_file);

        let deadline = Instant::now() + Duration::from_secs(3);
        let mut init_backoff = Duration::from_millis(5);
        while !dir.join("pid").exists() {
            let now = Instant::now();
            if proc.try_wait().ok().flatten().is_some() || now >= deadline {
                return Err(ToolError("后台任务未完成初始化。".to_string()));
            }
            thread::sleep(init_backoff.min(deadline - now));
            init_backoff = (init_backoff * 2).min(Duration::from_millis(50));
        }

        let mut clean_cmd = Command::new(&self_exe);
        clean_cmd
            .args(["cleanup", "{}"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        unsafe {
            clean_cmd.pre_exec(|| {
                libc::setsid();
                Ok(())
            });
        }
        let _ = clean_cmd.spawn();

        return Ok(json!({
            "job_id": id,
            "pid": proc.id()
        }));
    }

    let is_link = fs::symlink_metadata(&dir)
        .map(|m| m.file_type().is_symlink())
        .unwrap_or(true);
    if is_link || !dir.join("pid").is_file() {
        return Err(ToolError("找不到该远端任务。".to_string()));
    }

    if action == "update_lease" {
        let next_lease = options
            .get("lease")
            .and_then(Value::as_object)
            .ok_or_else(|| ToolError("租约 CAS 参数不完整。".to_string()))?
            .clone();
        let prev_lease = options
            .get("previous_lease")
            .and_then(Value::as_object)
            .ok_or_else(|| ToolError("租约 CAS 参数不完整。".to_string()))?;
        let meta_lock = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .mode(0o600)
            .open(dir.join("meta.lock"))
            .map_err(|e| ToolError(e.to_string()))?;
        if unsafe { libc::flock(meta_lock.as_raw_fd(), libc::LOCK_EX) } != 0 {
            return Err(ToolError("租约元数据加锁失败。".to_string()));
        }
        let meta_path = dir.join("meta.json");
        let mut meta: Map<String, Value> = fs::read_to_string(&meta_path)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default();
        let cur_lease = meta
            .get("lease")
            .and_then(Value::as_object)
            .ok_or_else(|| ToolError("租约已被并发更新。".to_string()))?;
        for field in ["lease_id", "generation", "nonce", "owner_task"] {
            if cur_lease.get(field) != prev_lease.get(field) {
                return Err(ToolError("租约已被并发更新。".to_string()));
            }
        }
        meta.insert("lease".to_string(), Value::Object(next_lease));
        atomic_text(&meta_path, &Value::Object(meta).to_string())
            .map_err(|e| ToolError(e.to_string()))?;
        return Ok(json!({ "updated": true }));
    }

    if action == "ack_terminal" {
        atomic_text(&dir.join("terminal_acked"), &now_utc_iso())
            .map_err(|e| ToolError(e.to_string()))?;
        return Ok(json!({ "acked": true, "job_id": id }));
    }

    let mut state = job_state(&dir);
    if action == "kill" {
        if state.get("status").and_then(Value::as_str) == Some("running") {
            let _ = atomic_text(&dir.join("cancel"), "");
            let deadline = Instant::now() + Duration::from_secs(4);
            let mut kill_backoff = Duration::from_millis(20);
            while state.get("status").and_then(Value::as_str) == Some("running") {
                let now = Instant::now();
                if now >= deadline {
                    break;
                }
                thread::sleep(kill_backoff.min(deadline - now));
                kill_backoff = (kill_backoff * 2).min(Duration::from_millis(150));
                state = job_state(&dir);
            }
        }
        let mut res = state.clone();
        res.insert("job_id".to_string(), json!(id));
        if let Some(ev) = read_terminal_event(&dir, &state) {
            res.insert("_terminal_event".to_string(), ev);
        }
        return Ok(Value::Object(res));
    }

    let tail = options.get("tail").and_then(Value::as_u64).unwrap_or(16384) as usize;
    let offset = options.get("offset").and_then(Value::as_u64);
    let running = state.get("status").and_then(Value::as_str) == Some("running");
    let (output, next_offset) = log_bytes(&dir.join("stdout.log"), tail, offset, running);
    let (stderr, _) = log_bytes(&dir.join("stderr.log"), tail, None, running);

    let mut res = state.clone();
    res.insert("job_id".to_string(), json!(id));
    res.insert("output".to_string(), json!(output));
    res.insert("stderr".to_string(), json!(stderr));
    res.insert("next_offset".to_string(), json!(next_offset));
    if running {
        if let Ok(raw) = fs::read_to_string(dir.join("meta.json")) {
            if let Ok(meta) = serde_json::from_str::<Value>(&raw) {
                if let Some(lease) = meta.get("lease") {
                    if !lease.is_null() {
                        res.insert("_active_lease".to_string(), lease.clone());
                    }
                }
            }
        }
    }
    if let Some(ev) = read_terminal_event(&dir, &state) {
        res.insert("_terminal_event".to_string(), ev);
    }
    Ok(Value::Object(res))
}

fn read_file_capped(path: &Path, max_bytes: usize) -> (String, bool) {
    let Ok(f) = File::open(path) else {
        return (String::new(), false);
    };
    let mut data = Vec::new();
    let _ = f.take((max_bytes + 1) as u64).read_to_end(&mut data);
    let truncated = data.len() > max_bytes;
    let slice = &data[..data.len().min(max_bytes)];
    (String::from_utf8_lossy(slice).to_string(), truncated)
}

fn emit_live_stderr(chunk: &str) {
    if chunk.is_empty() {
        return;
    }
    let mut err = io::stderr().lock();
    for ln in chunk.split_inclusive('\n') {
        if ln.ends_with('\n') {
            let _ = write!(err, "__OPL_LIVE__:{ln}");
        } else {
            let _ = writeln!(err, "__OPL_LIVE__:{ln}");
        }
    }
    let _ = err.flush();
}

fn exec_or_promote(options: &Value) -> Result<Value, ToolError> {
    let (exec_argv, cwd, _env, prep_err) = prepare_exec_target(options)?;
    if let Some(err_msg) = prep_err {
        return Ok(json!({
            "promoted": false,
            "exit_code": 127,
            "timed_out": false,
            "timeout_reason": Value::Null,
            "stdout": "",
            "stderr": format!("{err_msg}\n"),
            "stdout_truncated": false,
            "stderr_truncated": false,
            "metrics": { "exec_ms": 0, "worker_timed_out": false }
        }));
    }
    let max_bytes = options
        .get("max_output_bytes")
        .and_then(Value::as_u64)
        .unwrap_or(32768) as usize;
    let promote_after = options
        .get("promote_after")
        .and_then(Value::as_f64)
        .unwrap_or(30.0);
    let stream_live = options.get("stream_live").and_then(Value::as_bool) == Some(true);

    let mut job_opts = json!({
        "id": options.get("id").cloned().unwrap_or(Value::Null),
        "argv": exec_argv,
        "_resolved_cwd": cwd.to_string_lossy(),
        "roots": options.get("roots").cloned().unwrap_or(Value::Null),
        "started_at": options.get("started_at").cloned().unwrap_or(Value::Null),
        "summary": options.get("summary").cloned().unwrap_or(Value::Null),
        "lease": options.get("lease").cloned().unwrap_or(Value::Null),
    });
    if let Some(jt) = options.get("job_timeout") {
        if !jt.is_null() {
            job_opts["timeout"] = jt.clone();
        }
    }
    if let Some(it) = options.get("idle_timeout") {
        if !it.is_null() {
            job_opts["idle_timeout"] = it.clone();
        }
    }

    let started = job_tool("start", &mut job_opts)?;
    let job_id = started
        .get("job_id")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let dir = job_root(false)?.join(&job_id);
    let mut out_offset = 0u64;
    let mut err_offset = 0u64;
    let deadline = Instant::now() + Duration::from_secs_f64(promote_after);
    let mut promote_backoff = Duration::from_millis(20);
    let promote_cap = Duration::from_millis(if stream_live { 150 } else { 200 });

    loop {
        let state = job_state(&dir);
        let running = state.get("status").and_then(Value::as_str) == Some("running");
        if stream_live {
            let (out_chunk, next_out) =
                log_bytes(&dir.join("stdout.log"), 16384, Some(out_offset), running);
            out_offset = next_out;
            if !out_chunk.is_empty() {
                emit_live_stderr(&out_chunk);
            }
            let (err_chunk, next_err) =
                log_bytes(&dir.join("stderr.log"), 16384, Some(err_offset), running);
            err_offset = next_err;
            if !err_chunk.is_empty() {
                emit_live_stderr(&err_chunk);
            }
        }
        if !running {
            let (stdout_text, stdout_trunc) = read_file_capped(&dir.join("stdout.log"), max_bytes);
            let (stderr_text, stderr_trunc) = read_file_capped(&dir.join("stderr.log"), max_bytes);
            let metrics: Value = fs::read_to_string(dir.join("metrics.json"))
                .ok()
                .and_then(|s| serde_json::from_str(&s).ok())
                .unwrap_or_else(|| json!({}));
            let _ = fs::remove_dir_all(&dir);
            return Ok(json!({
                "promoted": false,
                "exit_code": state.get("exit_code").cloned().unwrap_or_else(|| json!(1)),
                "timed_out": state.get("status").and_then(Value::as_str) == Some("timed_out"),
                "timeout_reason": state.get("timeout_reason").cloned().unwrap_or(Value::Null),
                "stdout": stdout_text,
                "stderr": stderr_text,
                "stdout_truncated": stdout_trunc,
                "stderr_truncated": stderr_trunc,
                "metrics": if metrics.is_object() { metrics } else { json!({}) }
            }));
        }
        if Instant::now() >= deadline {
            let (stdout_so_far, next_offset) =
                log_bytes(&dir.join("stdout.log"), max_bytes, Some(0), true);
            let (stderr_so_far, _) = log_bytes(&dir.join("stderr.log"), max_bytes, None, true);
            return Ok(json!({
                "promoted": true,
                "job_id": job_id,
                "pid": state.get("pid").cloned().unwrap_or(Value::Null),
                "status": "running",
                "stdout": stdout_so_far,
                "stderr": stderr_so_far,
                "next_offset": next_offset
            }));
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        thread::sleep(promote_backoff.min(remaining.max(Duration::from_millis(1))));
        promote_backoff = (promote_backoff * 2).min(promote_cap);
    }
}

fn dispatch_rpc_request(req: &Value, writer: &Arc<Mutex<io::Stdout>>) -> Value {
    let id = req.get("id").cloned().unwrap_or(Value::Null);
    let id_str = id.as_str().unwrap_or("").to_string();
    let action = req.get("action").and_then(Value::as_str).unwrap_or("");
    let mut options = req.get("options").cloned().unwrap_or_else(|| json!({}));
    let limit = req
        .get("limit")
        .and_then(Value::as_u64)
        .map(|v| v as usize)
        .unwrap_or(1024 * 1024)
        .clamp(1024, 16 * 1024 * 1024);
    let stderr_limit = req
        .get("stderr_limit")
        .and_then(Value::as_u64)
        .map(|v| v as usize)
        .unwrap_or(limit)
        .clamp(1024, 16 * 1024 * 1024);
    let stream = req.get("stream").and_then(Value::as_bool) == Some(true);

    if action == "ping" {
        return json!({
            "id": id,
            "event": "done",
            "ok": true,
            "exit_code": 0,
            "stdout_b64": base64_encode(br#"{"pong":true}"#),
            "stderr_b64": "",
            "stdout_truncated": false,
            "stderr_truncated": false,
            "error": Value::Null
        });
    }

    let input_bytes = match req.get("input_b64").and_then(Value::as_str) {
        Some(s) if !s.is_empty() => match base64_decode(s) {
            Ok(b) => Some(b),
            Err(ToolError(msg)) => {
                return json!({
                    "id": id,
                    "event": "done",
                    "ok": false,
                    "exit_code": 125,
                    "stdout_b64": "",
                    "stderr_b64": base64_encode(msg.as_bytes()),
                    "stdout_truncated": false,
                    "stderr_truncated": false,
                    "error": msg
                });
            }
        },
        _ => None,
    };

    let out_tx = if stream {
        Some((id_str.clone(), Arc::clone(writer), "stdout"))
    } else {
        None
    };
    let err_tx = if stream {
        Some((id_str, Arc::clone(writer), "stderr"))
    } else {
        None
    };
    let sink = OutputSink::Captured {
        stdout: CaptureBuf::new(limit, out_tx),
        stderr: CaptureBuf::new(stderr_limit, err_tx),
    };

    let res: Result<i32, ToolError> = match action {
        "exec" => exec_command_io(&options, &sink),
        "read" | "write" => {
            file_tool_io(action, &options, input_bytes.as_deref(), &sink).map(|()| 0)
        }
        "exec_or_promote" => exec_or_promote(&options).map(|val| {
            let mut s = val.to_string();
            s.push('\n');
            sink.write_stdout(s.as_bytes());
            0
        }),
        "cleanup" => {
            if let Ok(r) = job_root(false) {
                clean_jobs(&r);
            }
            Ok(0)
        }
        other => job_tool(other, &mut options).map(|val| {
            let mut s = val.to_string();
            s.push('\n');
            sink.write_stdout(s.as_bytes());
            0
        }),
    };

    let (stdout_bytes, stderr_bytes, stdout_truncated, stderr_truncated) = sink.finish();
    match res {
        Ok(code) => json!({
            "id": id,
            "event": "done",
            "ok": true,
            "exit_code": code,
            "stdout_b64": base64_encode(&stdout_bytes),
            "stderr_b64": base64_encode(&stderr_bytes),
            "stdout_truncated": stdout_truncated,
            "stderr_truncated": stderr_truncated,
            "error": Value::Null
        }),
        Err(ToolError(msg)) => {
            let err_bytes = if stderr_bytes.is_empty() {
                msg.as_bytes().to_vec()
            } else {
                stderr_bytes
            };
            json!({
                "id": id,
                "event": "done",
                "ok": false,
                "exit_code": 125,
                "stdout_b64": base64_encode(&stdout_bytes),
                "stderr_b64": base64_encode(&err_bytes),
                "stdout_truncated": stdout_truncated,
                "stderr_truncated": stderr_truncated,
                "error": msg
            })
        }
    }
}

fn serve_stdio(max_concurrency: usize) -> Result<i32, ToolError> {
    let writer = Arc::new(Mutex::new(io::stdout()));
    let inflight = Arc::new((Mutex::new(0usize), Condvar::new()));
    let stdin = io::stdin();
    let reader = BufReader::new(stdin.lock());

    for line_res in reader.lines() {
        let line = match line_res {
            Ok(l) => l,
            Err(_) => break,
        };
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let req: Value = match serde_json::from_str(trimmed) {
            Ok(v) => v,
            Err(e) => {
                write_ndjson_frame(
                    &writer,
                    &json!({
                        "id": Value::Null,
                        "event": "done",
                        "ok": false,
                        "exit_code": 125,
                        "stdout_b64": "",
                        "stderr_b64": base64_encode(format!("无效 JSON 请求: {e}").as_bytes()),
                        "stdout_truncated": false,
                        "stderr_truncated": false,
                        "error": format!("无效 JSON 请求: {e}")
                    }),
                );
                continue;
            }
        };
        if req.get("action").and_then(Value::as_str) == Some("shutdown") {
            let id = req.get("id").cloned().unwrap_or(Value::Null);
            write_ndjson_frame(
                &writer,
                &json!({
                    "id": id,
                    "event": "done",
                    "ok": true,
                    "exit_code": 0,
                    "stdout_b64": base64_encode(br#"{"shutdown":true}"#),
                    "stderr_b64": "",
                    "stdout_truncated": false,
                    "stderr_truncated": false,
                    "error": Value::Null
                }),
            );
            break;
        }

        // Wait if max_concurrency worker threads are already running.
        {
            let (lock, cv) = &*inflight;
            let mut count = lock.lock().unwrap();
            while *count >= max_concurrency {
                count = cv.wait(count).unwrap();
            }
            *count += 1;
        }
        let writer_c = Arc::clone(&writer);
        let inflight_c = Arc::clone(&inflight);
        thread::spawn(move || {
            struct InflightGuard(Arc<(Mutex<usize>, Condvar)>);
            impl Drop for InflightGuard {
                fn drop(&mut self) {
                    let (lock, cv) = &*self.0;
                    let mut count = lock.lock().unwrap();
                    *count = count.saturating_sub(1);
                    cv.notify_one();
                }
            }
            let _guard = InflightGuard(inflight_c);
            let resp = dispatch_rpc_request(&req, &writer_c);
            write_ndjson_frame(&writer_c, &resp);
        });
    }

    // Drain active requests cleanly before exiting.
    let (lock, cv) = &*inflight;
    let mut count = lock.lock().unwrap();
    while *count > 0 {
        count = cv.wait(count).unwrap();
    }
    Ok(0)
}

fn run_main() -> Result<i32, ToolError> {
    unsafe {
        libc::umask(0o077);
    }
    let args: Vec<String> = env::args().collect();
    if args.len() >= 2 && args[1] == "--serve-stdio" {
        return serve_stdio(32);
    }
    if args.len() < 3 {
        return Err(ToolError(
            "Usage: opl-remote-worker [--serve-stdio | <action> <options_json>]".to_string(),
        ));
    }
    let action = args[1].as_str();
    let mut options: Value = serde_json::from_str(&args[2])
        .map_err(|e| ToolError(format!("无效 JSON 参数: {e}")))?;

    match action {
        "exec" => exec_command(&options),
        "exec_or_promote" => {
            let out = exec_or_promote(&options)?;
            println!("{}", out);
            Ok(0)
        }
        "read" | "write" => {
            file_tool(action, &options)?;
            Ok(0)
        }
        "worker" => {
            let id = options
                .get("id")
                .and_then(Value::as_str)
                .ok_or_else(|| ToolError("缺少 id".to_string()))?;
            let lock_fd: i32 = args
                .get(3)
                .and_then(|s| s.parse().ok())
                .ok_or_else(|| ToolError("缺少 lock_fd".to_string()))?;
            let dir = job_root(false)?.join(id);
            job_worker(&dir, &options, lock_fd);
            Ok(0)
        }
        "cleanup" => {
            if let Ok(r) = job_root(false) {
                clean_jobs(&r);
            }
            Ok(0)
        }
        other => {
            let out = job_tool(other, &mut options)?;
            println!("{}", out);
            Ok(0)
        }
    }
}

fn main() {
    match run_main() {
        Ok(code) => process::exit(code),
        Err(ToolError(msg)) => {
            eprintln!("{msg}");
            process::exit(125);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_sensitive_path_protection() {
        let err = checked_path("~/.ssh/authorized_keys", None, true)
            .err()
            .unwrap();
        assert!(err.0.contains("拒绝写入敏感路径"));
        let err2 = checked_path("/etc/passwd", None, true).err().unwrap();
        assert!(err2.0.contains("拒绝写入敏感路径"));
    }

    #[test]
    fn test_exec_command_and_metrics_trailer() {
        let opts = json!({
            "argv": ["/bin/echo", "hello-rust-worker"],
            "cwd": "/tmp",
            "timeout": 5,
            "emit_metrics": false
        });
        let code = exec_command(&opts).unwrap();
        assert_eq!(code, 0);
    }

    fn temp_job_root(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let dir = env::temp_dir().join(format!("opl-rw-test-{tag}-{}-{nanos}", process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&dir)
            .unwrap();
        dir
    }

    #[test]
    fn test_sm_r4a_concurrent_reap_crashed_orphan_single_winner() {
        use std::sync::Barrier;
        let root = Arc::new(temp_job_root("r4a"));
        let job_id = "1797900000001-0123456789abcdef";
        let job_dir = root.join(job_id);
        fs::DirBuilder::new().mode(0o700).create(&job_dir).unwrap();
        atomic_text(&job_dir.join("pid"), "999999").unwrap();
        atomic_text(&job_dir.join("meta.json"), "{}").unwrap();
        let _ = OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(job_dir.join("running"))
            .unwrap();

        let barrier = Arc::new(Barrier::new(4));
        let mut handles = Vec::new();
        for _ in 0..4 {
            let jd = job_dir.clone();
            let b = Arc::clone(&barrier);
            handles.push(thread::spawn(move || {
                b.wait();
                reap_crashed_orphan_job(&jd, false)
            }));
        }
        let winners = handles
            .into_iter()
            .map(|h| h.join().unwrap())
            .filter(|&w| w)
            .count();
        assert_eq!(winners, 1);
        assert_eq!(number_file(&job_dir.join("exit_code")), Some(137));
        assert_eq!(
            text_file(&job_dir.join("timeout_reason")).as_deref(),
            Some("supervisor_crash_reaped")
        );
        let _ = fs::remove_dir_all(&*root);
    }

    #[test]
    fn test_sm_r4b_active_flock_immune_and_keepawake_transitions() {
        let root = temp_job_root("r4b");
        let job_id = "1797900000002-fedcba9876543210";
        let job_dir = root.join(job_id);
        fs::DirBuilder::new().mode(0o700).create(&job_dir).unwrap();
        atomic_text(&job_dir.join("pid"), &process::id().to_string()).unwrap();
        let lock_file = OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(job_dir.join("running"))
            .unwrap();
        assert_eq!(
            unsafe { libc::flock(lock_file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) },
            0
        );

        assert!(!reap_crashed_orphan_job(&job_dir, false));
        assert!(!job_dir.join("exit_code").exists());

        let snap_file = root.join("lease_snapshot.json");
        atomic_text(&snap_file, r#"{"leases":[{"state":"expired"}]}"#).unwrap();
        let ka_live = compute_keepawake_status_for_root(&root, Some(&snap_file), false, 900);
        assert_eq!(ka_live["active_worker_jobs"], json!(1));
        assert_eq!(ka_live["keepawake_required"], json!(true));

        unsafe {
            libc::flock(lock_file.as_raw_fd(), libc::LOCK_UN);
        }
        drop(lock_file);
        let reaped = reap_orphans_in_root(&root, false);
        assert_eq!(reaped, vec![job_id.to_string()]);
        let ka_after = compute_keepawake_status_for_root(&root, Some(&snap_file), false, 900);
        assert_eq!(ka_after["active_worker_jobs"], json!(0));
        assert_eq!(ka_after["keepawake_required"], json!(false));

        atomic_text(&snap_file, r#"{"leases":[{"state":"leased"}]}"#).unwrap();
        let ka_leased = compute_keepawake_status_for_root(&root, Some(&snap_file), false, 900);
        assert_eq!(ka_leased["active_leases"], json!(1));
        assert_eq!(ka_leased["keepawake_required"], json!(true));
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn test_base64_roundtrip_and_serve_stdio_dispatch() {
        for sample in [b"".as_slice(), b"a", b"ab", b"abc", b"hello-rust-worker\x00\xff!"] {
            let enc = base64_encode(sample);
            assert_eq!(base64_decode(&enc).unwrap(), sample);
        }
        let writer = Arc::new(Mutex::new(io::stdout()));
        let ping_req = json!({"id": "p1", "action": "ping", "options": {}});
        let ping_resp = dispatch_rpc_request(&ping_req, &writer);
        assert_eq!(ping_resp["ok"], true);
        assert_eq!(ping_resp["exit_code"], 0);
        assert_eq!(
            String::from_utf8(base64_decode(ping_resp["stdout_b64"].as_str().unwrap()).unwrap())
                .unwrap(),
            r#"{"pong":true}"#
        );

        let deny_req = json!({
            "id": "w1",
            "action": "write",
            "options": {"path": "~/.ssh/authorized_keys"},
            "input_b64": base64_encode(b"evil")
        });
        let deny_resp = dispatch_rpc_request(&deny_req, &writer);
        assert_eq!(deny_resp["ok"], false);
        assert!(deny_resp["error"].as_str().unwrap().contains("拒绝写入敏感路径"));
    }

    #[test]
    fn test_sm_r4c_post_terminal_completed_job_immune_to_reap() {
        let root = temp_job_root("r4c");
        let job_id = "1797900000003-abcdef0123456789";
        let job_dir = root.join(job_id);
        fs::DirBuilder::new().mode(0o700).create(&job_dir).unwrap();
        atomic_text(&job_dir.join("pid"), "888888").unwrap();
        let _ = OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(job_dir.join("running"))
            .unwrap();
        write_terminal_exit(&job_dir, 0, None);

        assert!(!reap_crashed_orphan_job(&job_dir, false));
        assert_eq!(number_file(&job_dir.join("exit_code")), Some(0));
        assert!(text_file(&job_dir.join("timeout_reason")).is_none());
        let _ = fs::remove_dir_all(&root);
    }
}
