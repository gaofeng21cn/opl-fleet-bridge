//! Zero-dependency native Rust fuel & session telemetry core (`opl-fuel-core`).
//!
//! Consolidates three formerly duplicated implementations (Swift FuelQuotaPlugin,
//! TS remote-compute quota collectors, and Python sync-gemini-app-quota.py) and
//! provides a fast incremental JSONL session scanner for Linux/macOS/Windows so
//! Linux no longer needs a Swift 6 toolchain or Python 3 runtime.

use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::env;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::process;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

static STOP_DAEMON: AtomicBool = AtomicBool::new(false);

extern "C" fn handle_stop_signal(_: libc::c_int) {
    STOP_DAEMON.store(true, Ordering::SeqCst);
}

const MAX_COOKIES_BYTES: u64 = 16 * 1024 * 1024;
const ONE_HOUR_SECS: i64 = 3600;
const ACTIVE_HORIZON_SECS: u64 = 65 * 60;
const ACTIVE_SESSION_SECS: u64 = 120;
const CHUNK_SIZE: usize = 1024 * 1024;

// ---- Safari Cookies.binarycookies parser ----

fn read_u32_be(data: &[u8], off: usize) -> Option<usize> {
    let slice = data.get(off..off + 4)?;
    Some(u32::from_be_bytes([slice[0], slice[1], slice[2], slice[3]]) as usize)
}

fn read_u32_le(data: &[u8], off: usize) -> Option<usize> {
    let slice = data.get(off..off + 4)?;
    Some(u32::from_le_bytes([slice[0], slice[1], slice[2], slice[3]]) as usize)
}

fn read_f64_le(data: &[u8], off: usize) -> Option<f64> {
    let slice = data.get(off..off + 8)?;
    Some(f64::from_le_bytes([
        slice[0], slice[1], slice[2], slice[3], slice[4], slice[5], slice[6], slice[7],
    ]))
}

fn read_c_string(data: &[u8], start: usize, limit: usize) -> Option<String> {
    if start >= limit || limit > data.len() {
        return None;
    }
    let slice = &data[start..limit];
    let end = slice.iter().position(|&b| b == 0).unwrap_or(slice.len());
    String::from_utf8(slice[..end].to_vec()).ok()
}

fn domain_match_score(raw_domain: &str, allowed_domains: &[String]) -> Option<usize> {
    let normalized = raw_domain.trim().trim_start_matches('.').to_ascii_lowercase();
    let mut best: Option<usize> = None;
    for target in allowed_domains {
        let t = target.trim().trim_start_matches('.').to_ascii_lowercase();
        if t.is_empty() {
            continue;
        }
        if normalized == t {
            let score = t.len() * 10 + 2;
            best = Some(best.map_or(score, |b| b.max(score)));
        } else if normalized.ends_with(&format!(".{t}")) {
            let score = t.len() * 10 + 1;
            best = Some(best.map_or(score, |b| b.max(score)));
        }
    }
    best
}

/// Parses Apple Safari `Cookies.binarycookies` binary format for matching domains.
/// Converts Apple CFAbsoluteTime (seconds since 2001-01-01T00:00:00Z) to Unix epoch.
fn parse_safari_binary_cookies(data: &[u8], allowed_domains: &[String], now_unix: f64) -> String {
    if data.len() < 8 || &data[0..4] != b"cook" {
        return String::new();
    }
    let Some(num_pages) = read_u32_be(data, 4) else {
        return String::new();
    };
    if num_pages > 4096 || 8 + num_pages * 4 > data.len() {
        return String::new();
    }
    let mut page_sizes = Vec::with_capacity(num_pages);
    for i in 0..num_pages {
        let Some(sz) = read_u32_be(data, 8 + i * 4) else {
            return String::new();
        };
        page_sizes.push(sz);
    }

    let apple_epoch_offset = 978_307_200.0;
    let mut best_by_name: HashMap<String, (usize, String)> = HashMap::new();
    let mut offset = 8 + num_pages * 4;

    for page_size in page_sizes {
        let Some(page_end) = offset.checked_add(page_size) else {
            break;
        };
        if page_end > data.len() || page_size < 8 {
            break;
        }
        let Some(num_cookies) = read_u32_le(data, offset + 4) else {
            break;
        };
        if num_cookies > 8192 || 8 + num_cookies * 4 > page_size {
            offset = page_end;
            continue;
        }
        for c in 0..num_cookies {
            let Some(rel) = read_u32_le(data, offset + 8 + c * 4) else {
                continue;
            };
            let cs = match offset.checked_add(rel) {
                Some(v) if v + 56 <= page_end => v,
                _ => continue,
            };
            let Some(size) = read_u32_le(data, cs) else {
                continue;
            };
            let ce = if size >= 56 && cs + size <= page_end {
                cs + size
            } else {
                page_end
            };
            let Some(url_off) = read_u32_le(data, cs + 16) else {
                continue;
            };
            let Some(name_off) = read_u32_le(data, cs + 20) else {
                continue;
            };
            let raw_path_off = read_u32_le(data, cs + 24).unwrap_or(0);
            let Some(value_off) = read_u32_le(data, cs + 28) else {
                continue;
            };
            let expiry_cf = read_f64_le(data, cs + 40).unwrap_or(0.0);
            if expiry_cf.is_finite() && expiry_cf > 0.0 && (expiry_cf + apple_epoch_offset) <= now_unix {
                continue;
            }
            let created_cf = read_f64_le(data, cs + 48).unwrap_or(0.0);
            let created_mac = if created_cf.is_finite() && created_cf > 0.0 { created_cf } else { 0.0 };
            let Some(domain) = read_c_string(data, cs + url_off, ce) else {
                continue;
            };
            let Some(score) = domain_match_score(&domain, allowed_domains) else {
                continue;
            };
            if raw_path_off >= 56 && cs + raw_path_off < ce {
                let cpath = read_c_string(data, cs + raw_path_off, ce).unwrap_or_default();
                let cp = cpath.trim();
                if !cp.is_empty() && cp != "/" && !cp.starts_with("/_") && !cp.starts_with("/usage") {
                    continue;
                }
            }
            let Some(name) = read_c_string(data, cs + name_off, ce) else {
                continue;
            };
            let name = name.trim().to_string();
            let Some(value) = read_c_string(data, cs + value_off, ce) else {
                continue;
            };
            if name.is_empty() || name.contains(';') || name.contains('=') || value.contains(';') || name.contains('\n') || value.contains('\n') {
                continue;
            }
            match best_by_name.get(&name) {
                Some((prev_score, _)) if *prev_score > score => {}
                Some((prev_score, prev_val)) if *prev_score == score && created_mac < 0.0 && !prev_val.is_empty() => {}
                _ => {
                    best_by_name.insert(name, (score, value));
                }
            }
        }
        offset = page_end;
    }

    let mut pairs: Vec<String> = best_by_name
        .into_iter()
        .map(|(k, (_, v))| format!("{k}={v}"))
        .collect();
    pairs.sort();
    pairs.join("; ")
}

// ---- Balanced JSON & Gemini Web GraphQL parser ----

fn extract_balanced_json_values(raw: &str) -> Vec<Value> {
    let mut results = Vec::new();
    let bytes = raw.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        let opener = bytes[i];
        if opener != b'{' && opener != b'[' {
            i += 1;
            continue;
        }
        let mut depth = 0usize;
        let mut in_string = false;
        let mut escape = false;
        let mut j = i;
        while j < bytes.len() {
            let b = bytes[j];
            if in_string {
                if escape {
                    escape = false;
                } else if b == b'\\' {
                    escape = true;
                } else if b == b'"' {
                    in_string = false;
                }
            } else if b == b'"' {
                in_string = true;
            } else if b == b'{' || b == b'[' {
                depth += 1;
            } else if b == b'}' || b == b']' {
                depth = depth.saturating_sub(1);
                if depth == 0 {
                    if let Ok(val) = serde_json::from_str::<Value>(&raw[i..=j]) {
                        results.push(val);
                    }
                    i = j;
                    break;
                }
            }
            j += 1;
        }
        i += 1;
    }
    results
}

fn collect_gemini_chunks(val: &Value, out: &mut Vec<Value>) {
    match val {
        Value::Object(map) => {
            if map.contains_key("data") || map.contains_key("errors") {
                out.push(val.clone());
            } else {
                for v in map.values() {
                    collect_gemini_chunks(v, out);
                }
            }
        }
        Value::Array(arr) => {
            for v in arr {
                collect_gemini_chunks(v, out);
            }
        }
        _ => {}
    }
}

fn parse_gemini_graphql_body(body: &str) -> Value {
    let trimmed = body.trim();
    if trimmed.is_empty() {
        return json!({"status": "transient_error", "reason": "empty_body"});
    }
    if trimmed.starts_with("<!DOCTYPE") || trimmed.starts_with("<html") {
        return json!({"status": "signed_out", "reason": "html_redirect"});
    }
    let clean = trimmed.strip_prefix(")]}'").unwrap_or(trimmed).trim();
    let parsed_values = match serde_json::from_str::<Value>(clean) {
        Ok(v) => vec![v],
        Err(_) => extract_balanced_json_values(clean),
    };
    let mut chunks = Vec::new();
    for v in &parsed_values {
        collect_gemini_chunks(v, &mut chunks);
    }
    let mut saw_perm_denied = false;
    let mut saw_null_limits = false;
    let mut quota_windows = Vec::new();

    for chunk in &chunks {
        if let Some(errs) = chunk.get("errors").and_then(Value::as_array) {
            for e in errs {
                let code = e
                    .pointer("/extensions/code")
                    .or_else(|| e.get("code"))
                    .and_then(Value::as_str)
                    .unwrap_or("");
                let status_code_num = e
                    .pointer("/extensions/status/code")
                    .and_then(Value::as_i64);
                let msg = e.get("message").and_then(Value::as_str).unwrap_or("");
                if code == "UNAUTHENTICATED"
                    || status_code_num == Some(16)
                    || msg.to_ascii_lowercase().contains("sign in")
                {
                    return json!({"status": "signed_out", "reason": "unauthenticated"});
                }
                if code == "PERMISSION_DENIED"
                    || status_code_num == Some(7)
                    || msg.to_ascii_lowercase().contains("permission denied")
                {
                    saw_perm_denied = true;
                }
            }
        }
        if let Some(data) = chunk.get("data").and_then(Value::as_object) {
            if let Some(viewer) = data.get("viewer") {
                if let Some(v2) = viewer.get("if_can_see_usage_limits") {
                    if v2.is_null() {
                        saw_null_limits = true;
                    } else {
                        for pools_ptr in [
                            "/rpcs/getUsageInfo/pools",
                            "/if_extra_usage_enabled/rpcs/getUsageInfo/pools",
                        ] {
                            if let Some(pools) = v2.pointer(pools_ptr).and_then(Value::as_array) {
                                for p in pools {
                                    quota_windows.push(p.clone());
                                }
                            }
                        }
                    }
                }
                if let Some(pools) = viewer
                    .pointer("/rpcs/getUsageInfo/pools")
                    .and_then(Value::as_array)
                {
                    for p in pools {
                        quota_windows.push(p.clone());
                    }
                }
            }
            for key in ["usageLimits", "geminiUsageLimits", "quotaSummary"] {
                if let Some(val) = data.get(key) {
                    if val.is_null() {
                        saw_null_limits = true;
                    } else if let Some(pools) = val.get("pools").and_then(Value::as_array) {
                        for p in pools {
                            quota_windows.push(p.clone());
                        }
                    } else if val.is_object() {
                        quota_windows.push(val.clone());
                    }
                }
            }
        }
        if let Some(incremental) = chunk.get("incremental").and_then(Value::as_array) {
            for inc in incremental {
                if let Some(data) = inc.get("data").and_then(Value::as_object) {
                    if let Some(val) = data.get("usageLimits") {
                        if val.is_null() {
                            saw_null_limits = true;
                        } else if let Some(pools) = val.get("pools").and_then(Value::as_array) {
                            for p in pools {
                                quota_windows.push(p.clone());
                            }
                        } else if val.is_object() {
                            quota_windows.push(val.clone());
                        }
                    }
                }
            }
        }
    }

    if !quota_windows.is_empty() {
        json!({"status": "ok", "windows": quota_windows})
    } else if saw_perm_denied || saw_null_limits {
        json!({"status": "retry_next_account", "reason": if saw_perm_denied { "permission_denied" } else { "null_usage_limits" }})
    } else {
        json!({"status": "transient_error", "reason": "no_quota_payload"})
    }
}

// ---- Incremental JSONL session scanner (cross-platform Linux/macOS/Windows) ----

#[derive(Default)]
struct FileCursor {
    inode: u64,
    offset: u64,
    remainder: Vec<u8>,
}

#[derive(Clone)]
struct TokenSample {
    ts_secs: i64,
    total_tokens: u64,
    input_tokens: u64,
    output_tokens: u64,
    cached_tokens: u64,
    session_id: String,
    source: &'static str,
}

#[derive(Default)]
struct SessionScanner {
    cursors: HashMap<PathBuf, FileCursor>,
    samples: Vec<TokenSample>,
    seen_keys: HashSet<String>,
    malformed_lines: u64,
}

fn parse_rfc3339_unix(ts: &str) -> Option<i64> {
    // Parse YYYY-MM-DDTHH:MM:SS(.frac)?(Z|[+-]HH:MM) without external chrono crate.
    let s = ts.trim();
    if s.len() < 19 {
        return None;
    }
    let y: i64 = s.get(0..4)?.parse().ok()?;
    let m: i64 = s.get(5..7)?.parse().ok()?;
    let d: i64 = s.get(8..10)?.parse().ok()?;
    let h: i64 = s.get(11..13)?.parse().ok()?;
    let min: i64 = s.get(14..16)?.parse().ok()?;
    let sec: i64 = s.get(17..19)?.parse().ok()?;
    if !(1..=12).contains(&m) || !(1..=31).contains(&d) || h > 23 || min > 59 || sec > 60 {
        return None;
    }
    // Howard Hinnant civil-from-days inverse.
    let y_adj = y - if m <= 2 { 1 } else { 0 };
    let era = if y_adj >= 0 { y_adj } else { y_adj - 399 } / 400;
    let yoe = y_adj - era * 400;
    let mp = if m > 2 { m - 3 } else { m + 9 };
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    let mut epoch = days * 86_400 + h * 3600 + min * 60 + sec;

    let tail = &s[19..];
    let tz_pos = tail.find(|c| c == 'Z' || c == 'z' || c == '+' || c == '-');
    if let Some(pos) = tz_pos {
        let tz = &tail[pos..];
        if tz.len() >= 5 && (tz.starts_with('+') || tz.starts_with('-')) {
            let sign: i64 = if tz.starts_with('+') { 1 } else { -1 };
            let clean = tz[1..].replace(':', "");
            if clean.len() >= 4 {
                if let (Ok(tzh), Ok(tzm)) = (clean[0..2].parse::<i64>(), clean[2..4].parse::<i64>()) {
                    epoch -= sign * (tzh * 3600 + tzm * 60);
                }
            }
        }
    }
    Some(epoch)
}

fn collect_codex_jsonl_files(root: &Path, cutoff: SystemTime, out: &mut Vec<(PathBuf, u64, u64, SystemTime)>) {
    let Ok(entries) = fs::read_dir(root) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() {
            continue;
        }
        if meta.is_dir() {
            let name = entry.file_name();
            if name.to_string_lossy().starts_with('.') {
                continue;
            }
            collect_codex_jsonl_files(&path, cutoff, out);
        } else if meta.is_file() && path.extension().and_then(|e| e.to_str()) == Some("jsonl") {
            let mtime = meta.modified().unwrap_or(UNIX_EPOCH);
            if mtime >= cutoff {
                out.push((path, meta.ino(), meta.len(), mtime));
            }
        }
    }
}

fn collect_antigravity_transcripts(
    brain_root: &Path,
    cutoff: SystemTime,
    out: &mut Vec<(PathBuf, u64, u64, SystemTime)>,
) {
    let Ok(entries) = fs::read_dir(brain_root) else {
        return;
    };
    for entry in entries.flatten() {
        let conv = entry.path();
        let transcript = conv
            .join(".system_generated")
            .join("logs")
            .join("transcript.jsonl");
        let Ok(meta) = fs::metadata(&transcript) else {
            continue;
        };
        if !meta.is_file() {
            continue;
        }
        let mtime = meta.modified().unwrap_or(UNIX_EPOCH);
        if mtime >= cutoff {
            out.push((transcript, meta.ino(), meta.len(), mtime));
        }
    }
}

impl SessionScanner {
    fn ingest_file(&mut self, path: &Path, inode: u64, size: u64, source: &'static str, retention_unix: i64) {
        let cursor = self.cursors.entry(path.to_path_buf()).or_default();
        if cursor.inode != inode || size < cursor.offset {
            *cursor = FileCursor {
                inode,
                offset: 0,
                remainder: Vec::new(),
            };
        }
        if size == cursor.offset {
            return;
        }
        let Ok(mut file) = File::open(path) else {
            return;
        };
        if file.seek(SeekFrom::Start(cursor.offset)).is_err() {
            return;
        }
        let session_id = path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("session")
            .to_string();
        let mut buf = vec![0u8; CHUNK_SIZE];
        let mut consumed = cursor.offset;
        loop {
            let Ok(n) = file.read(&mut buf) else {
                break;
            };
            if n == 0 {
                break;
            }
            consumed += n as u64;
            cursor.remainder.extend_from_slice(&buf[..n]);
            let mut start = 0;
            while let Some(pos) = cursor.remainder[start..].iter().position(|&b| b == b'\n') {
                let line = &cursor.remainder[start..start + pos];
                start += pos + 1;
                if line.is_empty() {
                    continue;
                }
                let has_token = line.windows(11).any(|w| w == b"token_count")
                    || line.windows(11).any(|w| w == b"token_usage")
                    || line.windows(12).any(|w| w == b"total_tokens");
                if !has_token {
                    continue;
                }
                let Ok(val) = serde_json::from_slice::<Value>(line) else {
                    self.malformed_lines += 1;
                    continue;
                };
                if let Some(sample) = extract_token_sample(&val, &session_id, source) {
                    if sample.ts_secs >= retention_unix {
                        let key = format!(
                            "{}:{}:{}:{}",
                            source, sample.session_id, sample.ts_secs, sample.total_tokens
                        );
                        if self.seen_keys.insert(key) {
                            self.samples.push(sample);
                        }
                    }
                }
            }
            if start > 0 {
                cursor.remainder.drain(0..start);
            }
            if cursor.remainder.len() > 2 * 1024 * 1024 {
                cursor.remainder.clear();
            }
        }
        cursor.offset = consumed;
    }

    fn scan_once(&mut self, home: &Path, now_unix: i64) -> Value {
        let now_sys = UNIX_EPOCH + Duration::from_secs(now_unix.max(0) as u64);
        let cutoff = now_sys
            .checked_sub(Duration::from_secs(ACTIVE_HORIZON_SECS))
            .unwrap_or(UNIX_EPOCH);
        let active_cutoff = now_sys
            .checked_sub(Duration::from_secs(ACTIVE_SESSION_SECS))
            .unwrap_or(UNIX_EPOCH);
        let retention_unix = now_unix - ONE_HOUR_SECS - 300;

        let mut active_files = HashSet::new();
        let codex_sessions = env::var("CODEX_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|_| home.join(".codex"))
            .join("sessions");
        let mut codex_files = Vec::new();
        if codex_sessions.is_dir() {
            collect_codex_jsonl_files(&codex_sessions, cutoff, &mut codex_files);
        }
        for (p, ino, sz, mtime) in &codex_files {
            if *mtime >= active_cutoff {
                active_files.insert(p.clone());
            }
            self.ingest_file(p, *ino, *sz, "codex", retention_unix);
        }

        let mut agy_files = Vec::new();
        for brain in [
            home.join(".gemini/antigravity/brain"),
            home.join(".gemini/antigravity-cli/brain"),
        ] {
            if brain.is_dir() {
                collect_antigravity_transcripts(&brain, cutoff, &mut agy_files);
            }
        }
        for (p, ino, sz, mtime) in &agy_files {
            if *mtime >= active_cutoff {
                active_files.insert(p.clone());
            }
            self.ingest_file(p, *ino, *sz, "antigravity", retention_unix);
        }

        self.samples.retain(|s| s.ts_secs >= retention_unix);
        if self.seen_keys.len() > 50_000 {
            self.seen_keys.clear();
            for s in &self.samples {
                self.seen_keys.insert(format!(
                    "{}:{}:{}:{}",
                    s.source, s.session_id, s.ts_secs, s.total_tokens
                ));
            }
        }

        let status = if !codex_sessions.is_dir() && agy_files.is_empty() {
            "sessionsDirectoryMissing"
        } else {
            "ready"
        };

        let mut windows = Map::new();
        for (name, secs) in [
            ("oneMinute", 60i64),
            ("fiveMinutes", 300i64),
            ("thirtyMinutes", 1800i64),
            ("oneHour", 3600i64),
        ] {
            let start = now_unix - secs;
            let mut total = 0u64;
            let mut inp = 0u64;
            let mut out = 0u64;
            let mut cached = 0u64;
            for s in &self.samples {
                if s.ts_secs >= start && s.ts_secs <= now_unix {
                    total += s.total_tokens;
                    inp += s.input_tokens;
                    out += s.output_tokens;
                    cached += s.cached_tokens;
                }
            }
            windows.insert(
                name.to_string(),
                json!({
                    "windowSeconds": secs,
                    "totalTokens": total,
                    "inputTokens": inp,
                    "outputTokens": out,
                    "cachedInputTokens": cached,
                    "tokensPerSecond": (total as f64) / (secs as f64)
                }),
            );
        }

        json!({
            "schema": "fleet.agent.telemetry.v1",
            "source": "opl-fuel-core",
            "status": status,
            "generatedAt": now_unix,
            "activeSessions": active_files.len(),
            "malformedRelevantLines": self.malformed_lines,
            "windows": Value::Object(windows)
        })
    }
}

fn extract_token_sample(val: &Value, fallback_session: &str, source: &'static str) -> Option<TokenSample> {
    let ts_str = val
        .get("timestamp")
        .or_else(|| val.get("created_at"))
        .and_then(Value::as_str)?;
    let ts_secs = parse_rfc3339_unix(ts_str)?;
    let usage = val
        .pointer("/payload/info/last_token_usage")
        .or_else(|| val.pointer("/payload/info/total_token_usage"))
        .or_else(|| val.pointer("/token_usage"))
        .or_else(|| val.pointer("/usage"))?;
    let input = usage
        .get("input_tokens")
        .or_else(|| usage.get("inputTokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let output = usage
        .get("output_tokens")
        .or_else(|| usage.get("outputTokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let cached = usage
        .get("cached_input_tokens")
        .or_else(|| usage.get("cachedInputTokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let total = usage
        .get("total_tokens")
        .or_else(|| usage.get("totalTokens"))
        .and_then(Value::as_u64)
        .unwrap_or(input + output);
    if total == 0 {
        return None;
    }
    let session_id = val
        .get("session_id")
        .or_else(|| val.pointer("/payload/session_id"))
        .and_then(Value::as_str)
        .unwrap_or(fallback_session)
        .to_string();
    Some(TokenSample {
        ts_secs,
        total_tokens: total,
        input_tokens: input,
        output_tokens: output,
        cached_tokens: cached,
        session_id,
        source,
    })
}

fn atomic_write_json(target: &Path, val: &Value) -> io::Result<()> {
    if let Some(parent) = target.parent() {
        fs::DirBuilder::new().recursive(true).mode(0o700).create(parent)?;
    }
    let tmp = target.with_file_name(format!(
        ".{}.{}.tmp",
        target.file_name().and_then(|s| s.to_str()).unwrap_or("slot"),
        process::id()
    ));
    let mut f = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&tmp)?;
    f.write_all(val.to_string().as_bytes())?;
    f.write_all(b"\n")?;
    f.sync_all()?;
    drop(f);
    fs::rename(&tmp, target)
}

fn now_unix_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64
}

fn format_iso8601_utc(unix_secs: i64) -> String {
    let secs = unix_secs.max(0);
    let days = secs.div_euclid(86_400);
    let tod = secs.rem_euclid(86_400);
    let hour = tod / 3_600;
    let minute = (tod % 3_600) / 60;
    let second = tod % 60;
    // Howard Hinnant's civil_from_days (proleptic Gregorian calendar).
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + if m <= 2 { 1 } else { 0 };
    format!("{year:04}-{m:02}-{d:02}T{hour:02}:{minute:02}:{second:02}Z")
}

fn run_slot_daemon(home: &Path, state_dir: &Path, once: bool) {
    let slot_path = state_dir.join("slots/agent.json");
    let pid = process::id();
    let mut scanner = SessionScanner::default();
    if !once {
        STOP_DAEMON.store(false, Ordering::SeqCst);
        unsafe {
            libc::signal(libc::SIGTERM, handle_stop_signal as *const () as usize);
            libc::signal(libc::SIGINT, handle_stop_signal as *const () as usize);
        }
    }
    loop {
        let ts = now_unix_secs();
        let agent = scanner.scan_once(home, ts);
        let envelope = json!({
            "schema": "opl.fleet.bridge.slot.v1",
            "slotId": "agent",
            "pid": pid,
            "priority": 80,
            "canLead": false,
            "appName": "OPL Fleet Bridge",
            "updatedAt": format_iso8601_utc(ts),
            "agent": agent
        });
        let _ = atomic_write_json(&slot_path, &envelope);
        if once {
            return;
        }
        for _ in 0..30 {
            if STOP_DAEMON.load(Ordering::SeqCst) {
                break;
            }
            thread::sleep(Duration::from_millis(100));
        }
        if STOP_DAEMON.load(Ordering::SeqCst) {
            if let Ok(raw) = fs::read_to_string(&slot_path) {
                if let Ok(v) = serde_json::from_str::<Value>(&raw) {
                    if v.get("pid").and_then(Value::as_u64) == Some(u64::from(pid)) {
                        let _ = fs::remove_file(&slot_path);
                    }
                }
            }
            return;
        }
    }
}

fn main() {
    unsafe {
        libc::umask(0o077);
    }
    let args: Vec<String> = env::args().skip(1).collect();
    let cmd = args.first().map(|s| s.as_str()).unwrap_or("--help");
    let home = env::var("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|_| PathBuf::from("/tmp"));

    match cmd {
        "--version" => {
            println!("opl-fuel-core {}", env!("CARGO_PKG_VERSION"));
        }
        "parse-cookies" => {
            let Some(cookie_path) = args.get(1) else {
                eprintln!("Usage: opl-fuel-core parse-cookies <binarycookies_path> [domain...]");
                process::exit(2);
            };
            let domains: Vec<String> = if args.len() > 2 {
                args[2..].to_vec()
            } else {
                vec!["google.com".to_string(), "gemini.google.com".to_string()]
            };
            let meta = fs::metadata(cookie_path).unwrap_or_else(|_| process::exit(1));
            if meta.len() == 0 || meta.len() > MAX_COOKIES_BYTES {
                process::exit(1);
            }
            let bytes = fs::read(cookie_path).unwrap_or_else(|_| process::exit(1));
            let header = parse_safari_binary_cookies(&bytes, &domains, now_unix_secs() as f64);
            println!("{header}");
        }
        "parse-gemini-graphql" => {
            let mut body = String::new();
            let _ = io::stdin().read_to_string(&mut body);
            println!("{}", parse_gemini_graphql_body(&body));
        }
        "scan-sessions" => {
            let mut scanner = SessionScanner::default();
            let snap = scanner.scan_once(&home, now_unix_secs());
            println!("{snap}");
        }
        "--slot-daemon" => {
            let state_dir = env::var("OPL_FLEET_BRIDGE_STATE_DIR")
                .map(PathBuf::from)
                .unwrap_or_else(|_| home.join(".local/state/opl-fleet/bridge"));
            let once = args.iter().any(|a| a == "--once");
            run_slot_daemon(&home, &state_dir, once);
        }
        _ => {
            eprintln!("Usage: opl-fuel-core <parse-cookies|parse-gemini-graphql|scan-sessions|--slot-daemon|--version>");
            process::exit(if cmd == "--help" { 0 } else { 2 });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn build_synthetic_binarycookies(domain: &str, name: &str, value: &str, expiry_cf: f64) -> Vec<u8> {
        let mut cookie = vec![0u8; 56];
        let url_off = 56u32;
        let mut body = Vec::new();
        body.extend_from_slice(domain.as_bytes());
        body.push(0);
        let name_off = url_off + body.len() as u32;
        body.extend_from_slice(name.as_bytes());
        body.push(0);
        let val_off = url_off + body.len() as u32;
        body.extend_from_slice(value.as_bytes());
        body.push(0);
        let total = 56 + body.len();
        cookie[0..4].copy_from_slice(&(total as u32).to_le_bytes());
        cookie[16..20].copy_from_slice(&url_off.to_le_bytes());
        cookie[20..24].copy_from_slice(&name_off.to_le_bytes());
        cookie[28..32].copy_from_slice(&val_off.to_le_bytes());
        cookie[40..48].copy_from_slice(&expiry_cf.to_le_bytes());
        cookie[48..56].copy_from_slice(&100.0f64.to_le_bytes());
        cookie.extend_from_slice(&body);

        let mut page = Vec::new();
        page.extend_from_slice(&0x00000100u32.to_le_bytes());
        page.extend_from_slice(&1u32.to_le_bytes());
        page.extend_from_slice(&12u32.to_le_bytes());
        page.extend_from_slice(&cookie);

        let mut doc = Vec::new();
        doc.extend_from_slice(b"cook");
        doc.extend_from_slice(&1u32.to_be_bytes());
        doc.extend_from_slice(&(page.len() as u32).to_be_bytes());
        doc.extend_from_slice(&page);
        doc
    }

    #[test]
    fn test_binarycookies_parser_and_expiry() {
        let now_unix = 1_800_000_000.0;
        let future_cf = (now_unix - 978_307_200.0) + 3600.0;
        let data = build_synthetic_binarycookies(".google.com", "SAPISID", "tok123", future_cf);
        let header = parse_safari_binary_cookies(
            &data,
            &["google.com".to_string()],
            now_unix,
        );
        assert_eq!(header, "SAPISID=tok123");

        let expired_cf = (now_unix - 978_307_200.0) - 60.0;
        let expired = build_synthetic_binarycookies(".google.com", "SAPISID", "old", expired_cf);
        assert_eq!(
            parse_safari_binary_cookies(&expired, &["google.com".to_string()], now_unix),
            ""
        );
    }

    #[test]
    fn test_gemini_graphql_v2_and_defer_parsing() {
        let body = r#")]}"
{"data":{"usageLimits":{"pools":[{"poolType":"FLASH","remaining":0.8}]}}}"#;
        let out = parse_gemini_graphql_body(body);
        assert_eq!(out["status"], "ok");

        let defer = r#"{"incremental":[{"data":{"usageLimits":null}}]}"#;
        assert_eq!(parse_gemini_graphql_body(defer)["status"], "retry_next_account");
    }

    #[test]
    fn test_session_scanner_incremental_and_rfc3339() {
        let ts = parse_rfc3339_unix("2027-01-02T04:00:00Z").unwrap();
        assert!(ts > 1_798_000_000);
        let tmp = env::temp_dir().join(format!("opl-fuel-scan-{}", process::id()));
        let sess_dir = tmp.join(".codex/sessions/2027/01");
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&sess_dir).unwrap();
        let line = json!({
            "timestamp": "2027-01-02T04:00:00Z",
            "payload": {
                "info": {
                    "last_token_usage": {
                        "input_tokens": 100,
                        "output_tokens": 50,
                        "total_tokens": 150
                    }
                }
            }
        });
        fs::write(sess_dir.join("s1.jsonl"), format!("{line}\n")).unwrap();
        let mut scanner = SessionScanner::default();
        let snap1 = scanner.scan_once(&tmp, ts + 10);
        assert_eq!(snap1["windows"]["oneMinute"]["totalTokens"], 150);
        let snap2 = scanner.scan_once(&tmp, ts + 11);
        assert_eq!(snap2["windows"]["oneMinute"]["totalTokens"], 150);
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn test_slot_daemon_once_writes_0600_iso8601_envelope() {
        assert_eq!(format_iso8601_utc(0), "1970-01-01T00:00:00Z");
        assert_eq!(format_iso8601_utc(1_798_862_400), "2027-01-02T04:00:00Z");
        let tmp = env::temp_dir().join(format!("opl-fuel-slot-{}", process::id()));
        let home = tmp.join("home");
        let state = tmp.join("state");
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&home).unwrap();
        run_slot_daemon(&home, &state, true);
        let slot_path = state.join("slots/agent.json");
        let mode = fs::metadata(&slot_path).unwrap().mode() & 0o777;
        assert_eq!(mode, 0o600);
        let doc: Value = serde_json::from_str(&fs::read_to_string(&slot_path).unwrap()).unwrap();
        assert_eq!(doc["schema"], "opl.fleet.bridge.slot.v1");
        assert_eq!(doc["slotId"], "agent");
        assert_eq!(doc["pid"], process::id());
        let updated = doc["updatedAt"].as_str().unwrap();
        assert!(updated.contains('T') && updated.ends_with('Z'));
        assert!(doc["agent"].is_object());
        let _ = fs::remove_dir_all(&tmp);
    }
}
