# Matrix Bridge Service Plugins & `opl-matrix://` Deep-Link Contract (SSOT)

> Scope: `OPL Fleet Bridge` macOS desktop companion, its declarative Service Plugin runtime (`ServicePluginManager.swift`), and custom URL scheme routing (`macos/Resources/Info.plist`, `macos/OPLFleetBridgeApp/main.swift`).
> Public-repo hygiene: zero private hostnames, domains, personal accounts, tokens, or local mount paths.

## 1. Ownership Boundary

`OPL Fleet Bridge` serves as the local desktop bridge between cloud observability dashboards (such as `OPL Status`), the local State Hub (`127.0.0.1:18950` by default), and native macOS system services:

1. **Telemetry Publishing Plugins**: All host and content-matrix telemetry pushers feeding `OPL Status` should be owned and supervised as declarative Service Plugins (`opl.fleet.bridge.service_plugin.v1`) inside `OPL Fleet Bridge`, rather than scattered standalone background agents.
2. **Custom URL Scheme Dispatch (`opl-matrix://`)**: Translating validated deep-links from local consoles or cloud dashboards (using user-local configuration) into safe native Finder reveals or browser/viewport review launches.

`OPL Fleet Bridge` does **not** store media artifacts, mutate matrix SQLite files directly, or bypass State Hub access controls.

## 2. Declarative Telemetry Service Plugin Contract

Plugin manifests live in the user configuration plugins directory (`~/.config/opl-fleet-bridge/plugins/*.json` or `OPL_FLEET_BRIDGE_PLUGINS_DIR`) and follow `opl.fleet.bridge.service_plugin.v1`:

- Managed lifecycle via `ServicePluginManager.swift`: enable/disable toggle, health probe, process/launchd supervision, log inspection, and manual restart.
- Recommended plugin fields for telemetry pushers:
  - `id`: stable unique slug (e.g. `matrix-telemetry-sync`, `host-status-telemetry`).
  - `category`: `"telemetry"` or `"infrastructure"`.
  - `driver`: `"process"` (preferred when Bridge owns supervision directly) or `"launchd"` (transitional wrap around an existing permanent agent).
  - `health`: explicit probe contract verifying recent process liveness or HTTP/heartbeat freshness.
  - `log_path`: user-scoped log file for quick in-app inspection.
  - `web_url` *(optional)*: `http://` or `https://` Web UI URL (non-HTTP schemes and empty values are ignored) surfaced as one-click jump buttons in the Service Plugins tab, Plugin Center, and status-bar context menu (e.g. `"http://127.0.0.1:18950/console"`).
  - `web_label` *(optional)*: concise display label for the Web UI jump chip/menu entry; falls back to `title` and appends explicit non-default `:<port>` when not already present.

### Single-Writer Migration Rules

When migrating an existing standalone telemetry LaunchAgent to a Bridge-managed `process` plugin:

1. **Never run both concurrently**: stop and disable the legacy standalone LaunchAgent **before** enabling the Bridge plugin to avoid duplicate/conflicting snapshots.
2. **Sanitized payload only**: telemetry plugins consume `/v1/dashboard-snapshot` (or host metrics), strip private hostnames/paths/tokens, validate against the target JSON schema, and push over HTTPS with bearer credentials read from local key files or env vars (never hardcoded in manifests).
3. **Graceful backoff**: transient network or hub restarts must retry with bounded jitter without crashing the Bridge app.

## 3. `opl-matrix://` Custom URL Scheme Contract

To complement `opl-fleet-bridge://` and `opllink-menubar://`, register `opl-matrix` under `CFBundleURLSchemes` in `macos/Resources/Info.plist` and handle incoming URLs inside `macos/OPLFleetBridgeApp/main.swift` (`application(_:open:)`).

### 3.1 Supported Routes

| URL Pattern | Action |
| --- | --- |
| `opl-matrix://reveal/<episode_key>` | Resolve the episode's canonical local artifact path via the loopback State Hub (`GET /v1/episodes/<episode_key>/local-path`), validate root containment, and highlight the file/folder in Finder via `NSWorkspace.shared.activateFileViewerSelecting([url])`. |
| `opl-matrix://review/<episode_key>` | Open `<local_hub_origin>/console#/episode/<episode_key>` in the user's default browser (or the integrated Bridge viewport when requested). |

### 3.2 Fail-Closed Security & Containment Rules

Every `opl-matrix://` invocation MUST enforce:

1. **Strict `episode_key` syntax validation**: allow only expected safe identifier characters (reject whitespace, control characters, `%2f`/`..` traversal segments, and empty keys).
2. **Loopback resolution only**: query only the configured loopback State Hub origin (default `http://127.0.0.1:18950`) with the locally provisioned bearer token; never accept a raw filesystem path directly from the URL query string.
3. **Canonical root containment**: before calling `NSWorkspace.shared.activateFileViewerSelecting`, resolve symlinks (`URL.resolvingSymlinksInPath()`) and assert the target path stays strictly inside an explicit allowlist of configured artifact/workspace roots. Reject escaping symlinks and missing targets with a non-blocking user notice.
4. **No secret leakage**: never pass tokens, cookies, or private credentials in `opl-matrix://` URLs or logs.

## 4. Phased Delivery

1. **Phase A (Schema & Manifest)**: Register `opl-matrix` in `Info.plist`, add unit tests for URL parsing, key validation, and root-containment rejection, and wire `application(_:open:)` in `main.swift`.
2. **Phase B (Telemetry Plugin Onboarding)**: Author `opl.fleet.bridge.service_plugin.v1` manifests for host and matrix telemetry sync, cut over single-writer ownership from standalone LaunchAgents, and verify live health probes in the Service Plugins tab.
