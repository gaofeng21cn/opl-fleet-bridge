<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/branding/opl-fleet-bridge-logo-dark.webp" />
    <source media="(prefers-color-scheme: light)" srcset="assets/branding/opl-fleet-bridge-logo.webp" />
    <img src="assets/branding/opl-fleet-bridge-logo.webp" alt="OPL Fleet Bridge logo" width="132" decoding="async" />
  </picture>
</p>

<p align="center"><strong>English</strong> | <a href="./README.zh-CN.md">简体中文</a></p>

<h1 align="center">OPL Fleet Bridge</h1>

<p align="center"><strong>Unified cross-platform fleet companion for local fuel, OPL Link, Gateway, and Host compute.</strong></p>

OPL Fleet Bridge is the single cross-platform home for the One Person Lab fleet companion. It brings local activity and fuel, OPL Link remote control, model gateway configuration, and fleet compute into one product. The repository provides a native macOS menu bar app, a Windows system tray host, and a headless Linux host.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/branding/opl-fleet-bridge-overview-dark.webp" />
    <source media="(prefers-color-scheme: light)" srcset="assets/branding/opl-fleet-bridge-overview.webp" />
    <img src="assets/branding/opl-fleet-bridge-overview.webp" alt="OPL Fleet Bridge architecture overview" width="100%" decoding="async" loading="lazy" />
  </picture>
</p>

## Install and update

Use the signed, self-contained macOS DMG for a standalone install. For a managed first install, the OPL App installer can verify the pinned archive digest, extract `OPL-Fleet-Bridge-Embedded.tar.zst`, and pass the extracted app to `Contents/Resources/install-from-opl-app.sh`. The script verifies the Developer ID signature, bundle identifier, and Team ID `SVVC4TA784`, installs into `/Applications`, and launches Bridge in the background. It keeps an equal or newer installed build. The embedded app uses shared Node.js 24+ from the OPL runtime or a local installation. [macOS releases](https://github.com/gaofeng21cn/opl-fleet-bridge/releases) · [Managed installer entry point](scripts/install-from-opl-app.sh)

The macOS menu bar app displays the version from `product-version.json` and uses one Sparkle 2 feed. **Check for Updates** replaces the signed app and its bundled plugins together. The Windows and Linux entry points below are for source builds. [Product version](product-version.json)

## Built-in plugins

The Stats-style Plugin Center on macOS lets you enable plugins, check their health, and see permission guidance. Embedded helpers run under a single app bundle TCC identity (`OPL Fleet Bridge.app`) so Full Disk Access, Accessibility, and optional remote-desktop Screen Recording consolidate under one macOS Privacy entry, paired with a collapsible first-install readiness card at the top of the popover. The popover shows the tabs for enabled capabilities and omits the tab selector when only one tab applies. A disabled plugin's helper is stopped by the Bridge supervisor. Windows and Linux use the shared module supervisor and a JSON configuration with the same plugin IDs. [Windows configuration example](windows/modules.json) · [Module supervisor](scripts/supervise-modules.mjs)

On first launch without saved settings, Bridge enables Pulse & Fuel, Fleet Link, and Gateway. It also enables Fleet Host automatically when it detects an installed local AI client (`Gemini`, `Codex`, `Claude`, or `Cursor`), an existing Fleet state directory, a Host daemon record, a local Fleet node inventory, or `OPL_FLEET_BRIDGE_ENABLE_HOST=1` (set `OPL_FLEET_BRIDGE_ENABLE_HOST=0` to opt out on first launch).

When Fleet Host starts on a single machine without a multi-node inventory, it synthesizes a zero-config `local` compute host, provisions unattended MCP servers and the `zero-popup-exec` skill, stages physical sandbox-safe `opl-host-exec` bundles (with a zero-dependency Python 3 fallback) into `/tmp/opl-gemini-companion/bin` and Gemini sandbox user bins alongside `~/.local/bin/opl-host-exec`, and automatically completes Gemini connector activation once Full Disk Access is granted. OPL Cloud Gateway and OPL Link share unified single sign-on with 2FA verification and one-click reuse of an existing local OPL Cloud session. Bridge uses saved macOS plugin choices and explicit Windows/Linux module switches on subsequent reads. The Windows JSON example explicitly sets `fleet-host` to `false`. Leave the file absent to use adaptive defaults. [Windows configuration example](windows/modules.json)

On macOS, `opl-fleet-bridge://link`, `opl-fleet-bridge://fleet`, and `opl-fleet-bridge://fuel` open the corresponding menu bar tab. The legacy `opllink-menubar://show` URL opens Fleet Link. A URL for a disabled tab opens Plugin Center.

| Plugin | Responsibility |
| --- | --- |
| [`pulse-fuel`](modules/pulse-fuel/) | Local Codex and Antigravity throughput and Gemini App activity. Tracks three independent subscription pools for Codex, Antigravity, and Gemini App alongside the separate OPL Gateway API-key fuel track. A quota failure in one pool leaves the other readings available. |
| [`fleet-link`](modules/fleet-link/) | Computer-side OPL Link host for phone remote control over an end-to-end encrypted Noise IK session, using WebRTC or relay transport. Supports account discovery, QR pairing, and per-harness controls. |
| [`gateway`](modules/gateway/) | OPL Gateway account, balance, grouped API keys, and model discovery. Distributes routing configuration to Codex, Claude Code, and Antigravity. macOS includes the native configuration window. |
| [`fleet-host`](modules/fleet-host/) | Cross-machine compute scheduling, Agent Runner jobs, and the host daemon. Windows uses WSL for the daemon. Desktop Cua and Full Disk Access are macOS capabilities. |

Fleet panels, node identity editing, and plugin management live here. The Bridge uses the shared macOS UI and update primitives from [OPLMacMenuBarKit](https://github.com/gaofeng21cn/opl-menubar-kit).

## Upgrade from the standalone companions

Bridge succeeds Fleet Agent, Fleet Link, Gateway Companion, and Fleet Host. The Bridge installer can repoint existing Fleet Host MCP symlinks and LaunchAgent paths to the bundled companion. Bridge defers its embedded Fleet Host helper while a legacy host or daemon still owns the service. [Bridge installer](scripts/install-from-opl-app.sh)

On macOS the handoff retains the existing state in place, so an existing phone pairing and Gateway login carry over. These paths also preserve existing client entry points.

| State | Existing location |
| --- | --- |
| Link pairing and host identity | `~/.opl-link-host/` and the `com.onepersonlab.link-host` socket protocol |
| Gateway account | `~/Library/Application Support/CodexModelManager/gateway-state.json` |
| Fleet Host and MCP | `~/.local/state/opl-fleet/`, compatibility with `/tmp/opl-gemini-companion`, `~/.local/bin/opl-host-exec`, and `~/.local/bin/opl-{desktop,agent-runner,remote-compute,fleet}-mcp` |
| Fuel cache | `~/.local/state/opl-fleet/fuel-plugins/.codexbar-cli-cache.json` |

## Build and test

Run the commands from the repository root. [Package.swift](Package.swift) defines the macOS targets, [macos/](macos/) contains the menu bar app and panels, and [scripts/](scripts/) contains packaging and shared runtime entry points.

### macOS

Use macOS 14+, a Swift 6 toolchain, Node.js 24+, and `zstd`. The build signs the self-contained DMG and the embedded app with Developer ID and writes the archive and its SHA-256 manifest to `dist/`. Set `OPL_CODESIGN_IDENTITY` / `OPL_CODESIGN_KEYCHAIN` to select the signing identity and keychain, and `OPL_NOTARY_PROFILE` (plus optional `OPL_NOTARY_KEYCHAIN`) to submit and staple notarization. For a formal release, set `OPL_BRIDGE_RELEASE=1` to generate asset checksums and a signed Sparkle appcast using `SPARKLE_ED25519_PRIVATE_KEY`, `OPL_SPARKLE_KEY_FILE`, or the `opl-fleet-bridge` Keychain account. For unified cloud releases, push a `vX.Y.Z` tag or dispatch [release.yml](.github/workflows/release.yml) using the shared `release` GitHub environment secrets.

```bash
swift build --build-system native
swift test --build-system native
bash scripts/build-macos-app.sh
```

### Windows

Use Windows with PowerShell 7, the .NET 8 SDK, and Node.js 24+. The build stages the tray app and managed helpers. Gateway needs Python, and Fleet Host needs WSL with Node.js. [Windows build script](windows/build.ps1) · [Gateway setup and tests](windows/gateway/README.md)

```powershell
pwsh -File windows/build.ps1
dotnet test windows/pulse-fuel/OPLFleetAgent.Windows.sln
```

### Linux

Use a Swift 6 toolchain for the pulse collector, Node.js 24+ for the supervisor and Node modules, and Python 3 for the Gateway worker. The status and version commands read configuration without launching helpers. The systemd user unit expects the built checkout at `~/.local/opt/opl-fleet-bridge`. [Linux source](linux/) · [systemd user unit](linux/systemd/opl-fleet-bridge.service)

```bash
npm ci --prefix modules/fleet-link/host
npm run build --prefix modules/fleet-link/host
bash linux/build-pulse-fuel.sh
linux/opl-fleet-bridge --version
linux/opl-fleet-bridge --status
npm test --prefix modules/fleet-link/host
npm test --prefix modules/fleet-host
```
