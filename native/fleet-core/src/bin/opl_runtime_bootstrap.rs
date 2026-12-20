use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::env;
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant, UNIX_EPOCH};

const DEFAULT_NODE_VERSION: &str = "26.13.1";

#[derive(Deserialize)]
struct NodeRuntimeManifest {
    version: String,
    platforms: BTreeMap<String, NodePlatformArtifact>,
}

#[derive(Deserialize, Clone)]
struct NodePlatformArtifact {
    archive: String,
    sha256: String,
    urls: Vec<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
struct SemVer {
    major: u32,
    minor: u32,
    patch: u32,
}

fn parse_node_semver(raw: &str) -> Option<SemVer> {
    let trimmed = raw.trim().trim_start_matches('v');
    let core = trimmed.split(['-', '+']).next()?;
    let mut parts = core.split('.');
    let major = parts.next()?.parse().ok()?;
    let minor = parts.next()?.parse().ok()?;
    let patch = parts.next().unwrap_or("0").parse().unwrap_or(0);
    Some(SemVer {
        major,
        minor,
        patch,
    })
}

fn meets_min_version(ver: SemVer, min_major: u32, min_minor: u32) -> bool {
    ver.major > min_major || (ver.major == min_major && ver.minor >= min_minor)
}

fn user_home() -> PathBuf {
    if let Ok(raw) = env::var("OPL_USER_HOME") {
        if !raw.trim().is_empty() {
            return PathBuf::from(raw);
        }
    }
    if let Ok(raw) = env::var("HOME") {
        if let Some(idx) = raw.find("/.gemini") {
            let prefix = &raw[..idx];
            if prefix.starts_with("/Users/") || prefix.starts_with("/home/") {
                return PathBuf::from(prefix);
            }
        }
        if !raw.trim().is_empty() {
            return PathBuf::from(raw);
        }
    }
    PathBuf::from("/tmp")
}

fn is_executable_file(path: &Path) -> bool {
    match fs::metadata(path) {
        Ok(meta) => meta.is_file() && (meta.permissions().mode() & 0o111 != 0),
        Err(_) => false,
    }
}

fn file_stamp(path: &Path) -> Option<String> {
    let canonical = fs::canonicalize(path).ok()?;
    let meta = fs::metadata(&canonical).ok()?;
    let mtime = meta
        .modified()
        .ok()?
        .duration_since(UNIX_EPOCH)
        .ok()?
        .as_secs();
    Some(format!("{}:{}:{}", canonical.display(), meta.len(), mtime))
}

fn cache_path(home: &Path) -> PathBuf {
    home.join(".opl/toolchain/.opl-node-v1.cache")
}

fn read_cached_node(home: &Path, min_major: u32, min_minor: u32) -> Option<PathBuf> {
    if env::var_os("OPL_FLEET_BRIDGE_NODE_BIN").is_some()
        || env::var_os("OPL_LINK_NODE_BIN").is_some()
    {
        return None;
    }
    let text = fs::read_to_string(cache_path(home)).ok()?;
    let mut lines = text.lines();
    let path_str = lines.next()?.trim();
    let stamp = lines.next()?.trim();
    let ver = parse_node_semver(lines.next()?.trim())?;
    if !meets_min_version(ver, min_major, min_minor) {
        return None;
    }
    let cand = PathBuf::from(path_str);
    if !is_executable_file(&cand) {
        return None;
    }
    if file_stamp(&cand).as_deref() == Some(stamp) {
        Some(cand)
    } else {
        None
    }
}

fn write_cached_node(home: &Path, cand: &Path, ver: SemVer) {
    if env::var_os("OPL_FLEET_BRIDGE_NODE_BIN").is_some()
        || env::var_os("OPL_LINK_NODE_BIN").is_some()
    {
        return;
    }
    let Some(stamp) = file_stamp(cand) else {
        return;
    };
    let cp = cache_path(home);
    if let Some(parent) = cp.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let tmp = cp.with_extension(format!("tmp.{}", std::process::id()));
    if let Ok(mut f) = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .open(&tmp)
    {
        if writeln!(
            f,
            "{}\n{}\n{}.{}.{}",
            cand.display(),
            stamp,
            ver.major,
            ver.minor,
            ver.patch
        )
        .is_ok()
            && f.sync_all().is_ok()
        {
            let _ = fs::rename(&tmp, &cp);
            return;
        }
    }
    let _ = fs::remove_file(&tmp);
}

fn probe_node_version(cand: &Path) -> Option<SemVer> {
    if !is_executable_file(cand) {
        return None;
    }
    let mut child = Command::new(cand)
        .args(["-p", "process.versions.node"])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let mut stdout_pipe = child.stdout.take()?;
    let reader = thread::spawn(move || {
        let mut s = String::new();
        let _ = stdout_pipe.read_to_string(&mut s);
        s
    });
    let start = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                if !status.success() {
                    return None;
                }
                let out = reader.join().ok()?;
                return parse_node_semver(&out);
            }
            Ok(None) => {
                if start.elapsed() >= Duration::from_secs(4) {
                    let _ = child.kill();
                    let _ = child.wait();
                    return None;
                }
                thread::sleep(Duration::from_millis(12));
            }
            Err(_) => return None,
        }
    }
}

fn collect_candidates(home: &Path) -> Vec<PathBuf> {
    let mut cands = Vec::new();
    for env_key in ["OPL_FLEET_BRIDGE_NODE_BIN", "OPL_LINK_NODE_BIN", "NODE_BIN"] {
        if let Ok(val) = env::var(env_key) {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                cands.push(PathBuf::from(trimmed));
            }
        }
    }
    if let Ok(exe) = env::current_exe() {
        let real = fs::canonicalize(&exe).unwrap_or(exe);
        if let Some(helpers_dir) = real.parent() {
            cands.push(helpers_dir.join("node"));
        }
    }
    cands.push(home.join("Library/Application Support/OPL/runtime/current/node/bin/node"));
    cands.push(home.join("Library/Application Support/opl-studio/runtime/current/node/bin/node"));

    let toolchain = home.join(".opl/toolchain");
    if let Ok(entries) = fs::read_dir(&toolchain) {
        let mut versioned: Vec<(SemVer, PathBuf)> = entries
            .flatten()
            .filter_map(|e| {
                let name = e.file_name().into_string().ok()?;
                let ver_str = name.strip_prefix("node-v")?;
                let ver = parse_node_semver(ver_str)?;
                Some((ver, toolchain.join(name).join("bin/node")))
            })
            .collect();
        versioned.sort_by(|a, b| b.0.cmp(&a.0));
        for (_, p) in versioned {
            cands.push(p);
        }
    }

    cands.extend([
        PathBuf::from("/opt/homebrew/opt/node@24/bin/node"),
        PathBuf::from("/opt/homebrew/bin/node"),
        PathBuf::from("/usr/local/opt/node@24/bin/node"),
        PathBuf::from("/usr/local/bin/node"),
        PathBuf::from("/usr/bin/node"),
        home.join(".volta/bin/node"),
    ]);

    if let Ok(path_env) = env::var("PATH") {
        for dir in path_env.split(':').filter(|s| !s.is_empty()) {
            cands.push(PathBuf::from(dir).join("node"));
        }
    }

    let nvm_root = home.join(".nvm/versions/node");
    if let Ok(entries) = fs::read_dir(&nvm_root) {
        let mut versioned: Vec<(SemVer, PathBuf)> = entries
            .flatten()
            .filter_map(|e| {
                let name = e.file_name().into_string().ok()?;
                let ver = parse_node_semver(&name)?;
                Some((ver, nvm_root.join(name).join("bin/node")))
            })
            .collect();
        versioned.sort_by(|a, b| b.0.cmp(&a.0));
        for (_, p) in versioned {
            cands.push(p);
        }
    }
    cands
}

fn resolve_node(home: &Path, min_major: u32, min_minor: u32) -> Option<(PathBuf, SemVer)> {
    if let Some(cached) = read_cached_node(home, min_major, min_minor) {
        if let Some(ver) = probe_node_version(&cached) {
            if meets_min_version(ver, min_major, min_minor) {
                return Some((cached, ver));
            }
        }
    }

    let mut seen = std::collections::HashSet::new();
    let mut best_preferred: Option<(PathBuf, SemVer)> = None;
    let mut fallback: Option<(PathBuf, SemVer)> = None;
    for cand in collect_candidates(home) {
        if !seen.insert(cand.clone()) {
            continue;
        }
        let Some(ver) = probe_node_version(&cand) else {
            continue;
        };
        if !meets_min_version(ver, min_major, min_minor) {
            continue;
        }
        if ver.major > 22 || (ver.major == 22 && ver.minor >= 18) {
            best_preferred = Some((cand, ver));
            break;
        }
        if fallback.is_none() {
            fallback = Some((cand, ver));
        }
    }
    let chosen = best_preferred.or(fallback)?;
    write_cached_node(home, &chosen.0, chosen.1);
    Some(chosen)
}

fn host_platform_key() -> Result<&'static str, String> {
    match (env::consts::OS, env::consts::ARCH) {
        ("macos", "aarch64") => Ok("darwin-arm64"),
        ("macos", "x86_64") => Ok("darwin-x64"),
        ("linux", "aarch64") => Ok("linux-arm64"),
        ("linux", "x86_64") => Ok("linux-x64"),
        (os, arch) => Err(format!("unsupported platform for Node bootstrap: {os}-{arch}")),
    }
}

fn sha256_file(path: &Path) -> Result<String, String> {
    let mut file = File::open(path).map_err(|e| format!("open {}: {e}", path.display()))?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 65536];
    loop {
        let n = file.read(&mut buf).map_err(|e| e.to_string())?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(format!("{:x}", hasher.finalize()))
}

struct FlockGuard {
    _file: File,
}

impl FlockGuard {
    fn acquire(lock_path: &Path) -> Result<Self, String> {
        if let Some(parent) = lock_path.parent() {
            fs::create_dir_all(parent).map_err(|e| e.to_string())?;
        }
        let file = OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .truncate(false)
            .open(lock_path)
            .map_err(|e| format!("open lock {}: {e}", lock_path.display()))?;
        #[cfg(unix)]
        {
            use std::os::unix::io::AsRawFd;
            let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) };
            if rc != 0 {
                return Err("failed to acquire Node bootstrap flock".to_string());
            }
        }
        Ok(Self { _file: file })
    }
}

fn load_bundled_manifest() -> Option<NodeRuntimeManifest> {
    if let Ok(explicit) = env::var("OPL_NODE_RUNTIME_MANIFEST") {
        if let Ok(txt) = fs::read_to_string(explicit) {
            if let Ok(parsed) = serde_json::from_str(&txt) {
                return Some(parsed);
            }
        }
    }
    let exe = env::current_exe().ok()?;
    let real = fs::canonicalize(&exe).unwrap_or(exe);
    let contents = real.parent()?.parent()?;
    let manifest_path = contents.join("Resources/node-runtime-manifest.json");
    let txt = fs::read_to_string(manifest_path).ok()?;
    serde_json::from_str(&txt).ok()
}

fn fetch_url_to_file(url: &str, dest: &Path) -> bool {
    Command::new("/usr/bin/curl")
        .args([
            "-fLSs",
            "--proto",
            "=https",
            "--connect-timeout",
            "12",
            "--max-time",
            "240",
            "--retry",
            "2",
            url,
            "-o",
        ])
        .arg(dest)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

fn parse_shasum_for_archive(shasums_txt: &str, archive: &str) -> Option<String> {
    for line in shasums_txt.lines() {
        let mut parts = line.split_whitespace();
        let digest = parts.next()?;
        let name = parts.next()?.trim_start_matches('*');
        if name == archive && digest.len() == 64 && digest.chars().all(|c| c.is_ascii_hexdigit()) {
            return Some(digest.to_ascii_lowercase());
        }
    }
    None
}

fn resolve_artifact_spec(
    platform_key: &str,
    staging: &Path,
) -> Result<(String, NodePlatformArtifact), String> {
    if let Some(manifest) = load_bundled_manifest() {
        if let Some(art) = manifest.platforms.get(platform_key) {
            return Ok((manifest.version.clone(), art.clone()));
        }
    }
    let version = env::var("OPL_BRIDGE_NODE_VERSION")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| DEFAULT_NODE_VERSION.to_string());
    let archive = format!("node-v{version}-{platform_key}.tar.gz");
    let mirror = env::var("OPL_MIRROR_BASE_URL")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| "https://dl.medopl.com".to_string());
    let official_base = format!("https://nodejs.org/dist/v{version}");
    let shasums_path = staging.join("SHASUMS256.txt");
    let shasum_urls = [
        format!("{mirror}/toolchain/node/v{version}/SHASUMS256.txt"),
        format!("{official_base}/SHASUMS256.txt"),
    ];
    let mut fetched = false;
    for u in &shasum_urls {
        if fetch_url_to_file(u, &shasums_path) {
            fetched = true;
            break;
        }
    }
    if !fetched {
        return Err("failed to fetch Node SHASUMS256.txt".to_string());
    }
    let shasums_txt = fs::read_to_string(&shasums_path).map_err(|e| e.to_string())?;
    let expected_sha = parse_shasum_for_archive(&shasums_txt, &archive)
        .ok_or_else(|| format!("archive {archive} missing from SHASUMS256.txt"))?;
    Ok((
        version.clone(),
        NodePlatformArtifact {
            archive: archive.clone(),
            sha256: expected_sha,
            urls: vec![
                format!("{mirror}/toolchain/node/v{version}/{archive}"),
                format!("{official_base}/{archive}"),
            ],
        },
    ))
}

fn ensure_node(home: &Path, min_major: u32, min_minor: u32) -> Result<PathBuf, String> {
    if let Some((found, _)) = resolve_node(home, min_major, min_minor) {
        return Ok(found);
    }
    if env::var("OPL_BRIDGE_NO_NODE_BOOTSTRAP")
        .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
        .unwrap_or(false)
    {
        return Err("compatible Node runtime not found and bootstrap is disabled".to_string());
    }

    let toolchain = home.join(".opl/toolchain");
    let lock_path = toolchain.join(".opl-node-bootstrap.lock");
    let _lock = FlockGuard::acquire(&lock_path)?;

    if let Some((found, _)) = resolve_node(home, min_major, min_minor) {
        return Ok(found);
    }

    let platform_key = host_platform_key()?;
    let staging = toolchain.join(format!(".staging-node-{}", std::process::id()));
    let _ = fs::remove_dir_all(&staging);
    fs::create_dir_all(&staging).map_err(|e| e.to_string())?;

    let (version, spec) = match resolve_artifact_spec(platform_key, &staging) {
        Ok(res) => res,
        Err(err) => {
            let _ = fs::remove_dir_all(&staging);
            return Err(err);
        }
    };

    let archive_path = staging.join(&spec.archive);
    let mut downloaded = false;
    for url in &spec.urls {
        if fetch_url_to_file(url, &archive_path) {
            if let Ok(actual) = sha256_file(&archive_path) {
                if actual.eq_ignore_ascii_case(&spec.sha256) {
                    downloaded = true;
                    break;
                }
            }
            let _ = fs::remove_file(&archive_path);
        }
    }
    if !downloaded {
        let _ = fs::remove_dir_all(&staging);
        return Err(format!(
            "failed to download or verify SHA-256 for {}",
            spec.archive
        ));
    }

    let folder_stem = spec.archive.trim_end_matches(".tar.gz");
    let extract_member = format!("{folder_stem}/bin/node");
    let tar_ok = Command::new("/usr/bin/tar")
        .args(["-xzf"])
        .arg(&archive_path)
        .arg("-C")
        .arg(&staging)
        .arg(&extract_member)
        .status()
        .map(|s| s.success())
        .unwrap_or(false);
    let _ = fs::remove_file(&archive_path);
    let extracted_node = staging.join(&folder_stem).join("bin/node");
    if !tar_ok || !extracted_node.is_file() {
        let _ = fs::remove_dir_all(&staging);
        return Err("failed to extract bin/node from verified archive".to_string());
    }

    let mut perms = fs::metadata(&extracted_node)
        .map_err(|e| e.to_string())?
        .permissions();
    perms.set_mode(0o755);
    fs::set_permissions(&extracted_node, perms).map_err(|e| e.to_string())?;
    if let Ok(f) = File::open(&extracted_node) {
        let _ = f.sync_all();
    }

    let Some(ver) = probe_node_version(&extracted_node) else {
        let _ = fs::remove_dir_all(&staging);
        return Err("extracted Node binary failed version self-check".to_string());
    };
    if !meets_min_version(ver, min_major, min_minor) {
        let _ = fs::remove_dir_all(&staging);
        return Err(format!(
            "extracted Node {}.{}.{} below minimum {}.{}",
            ver.major, ver.minor, ver.patch, min_major, min_minor
        ));
    }

    let install_dir = toolchain.join(format!("node-v{version}"));
    let staged_install = staging.join(&folder_stem);
    if install_dir.exists() {
        let _ = fs::remove_dir_all(&install_dir);
    }
    fs::rename(&staged_install, &install_dir).map_err(|e| e.to_string())?;
    let _ = fs::remove_dir_all(&staging);

    let final_node = install_dir.join("bin/node");
    let Some(readback_ver) = probe_node_version(&final_node) else {
        return Err("activated Node binary failed post-rename readback".to_string());
    };
    write_cached_node(home, &final_node, readback_ver);
    Ok(final_node)
}

fn parse_cli_flags(args: &[String]) -> (u32, u32) {
    let mut min_major = 22u32;
    let mut min_minor = 6u32;
    let mut idx = 0;
    while idx < args.len() {
        match args[idx].as_str() {
            "--min-major" if idx + 1 < args.len() => {
                if let Ok(v) = args[idx + 1].parse() {
                    min_major = v;
                    if min_major > 22 && min_minor == 6 {
                        min_minor = 0;
                    }
                }
                idx += 2;
            }
            "--min-minor" if idx + 1 < args.len() => {
                if let Ok(v) = args[idx + 1].parse() {
                    min_minor = v;
                }
                idx += 2;
            }
            _ => idx += 1,
        }
    }
    (min_major, min_minor)
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let subcmd = args.first().map(|s| s.as_str()).unwrap_or("resolve-node");
    let rest = if args.is_empty() { &[][..] } else { &args[1..] };
    let (min_major, min_minor) = parse_cli_flags(rest);
    let home = user_home();

    match subcmd {
        "resolve-node" => match resolve_node(&home, min_major, min_minor) {
            Some((path, _)) => {
                println!("{}", path.display());
            }
            None => {
                std::process::exit(1);
            }
        },
        "ensure-node" => match ensure_node(&home, min_major, min_minor) {
            Ok(path) => {
                println!("{}", path.display());
            }
            Err(err) => {
                eprintln!("opl-runtime-bootstrap: {err}");
                std::process::exit(1);
            }
        },
        "--version" | "-V" => {
            println!("opl-runtime-bootstrap {}", env!("CARGO_PKG_VERSION"));
        }
        "--help" | "-h" => {
            println!(
                "usage: opl-runtime-bootstrap <resolve-node|ensure-node> [--min-major N] [--min-minor M]"
            );
        }
        other => {
            eprintln!("unknown subcommand: {other}");
            std::process::exit(2);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_node_semver_and_enforces_minimums() {
        let v22_5 = parse_node_semver("22.5.1\n").unwrap();
        let v22_18 = parse_node_semver("v22.18.0").unwrap();
        let v24 = parse_node_semver("24.14.1").unwrap();
        assert!(!meets_min_version(v22_5, 22, 6));
        assert!(meets_min_version(v22_18, 22, 6));
        assert!(!meets_min_version(v22_18, 24, 0));
        assert!(meets_min_version(v24, 24, 0));
    }

    #[test]
    fn extracts_pinned_digest_from_shasums() {
        let sample = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  node-v26.13.1-darwin-x64.tar.gz\n\
                      bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb *node-v26.13.1-darwin-arm64.tar.gz\n";
        assert_eq!(
            parse_shasum_for_archive(sample, "node-v26.13.1-darwin-arm64.tar.gz").as_deref(),
            Some("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
        );
        assert_eq!(
            parse_shasum_for_archive(sample, "node-v26.13.1-linux-x64.tar.gz"),
            None
        );
    }
}
