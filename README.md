[English](README.md) · [简体中文](README.zh-CN.md)

# OPL Fleet Bridge

OPL Fleet Bridge v1.0.0 is the single cross-platform home for the One Person Lab fleet companion. It brings local activity and fuel, OPL Link remote control, model gateway configuration, and fleet compute into one product. The repository provides a native macOS menu bar app, a Windows system tray host, and a headless Linux host.

## Install and update

Download the signed macOS DMG from the [v1.0.0 release](https://github.com/gaofeng21cn/opl-fleet-bridge/releases/tag/v1.0.0). The official One Person Lab Stable macOS arm64 shell installer also provisions Bridge alongside the workbench for OPL Link. It downloads the pinned Bridge DMG, verifies the digest and Developer ID signatures, and delegates to the bundled installer. The installer places Bridge in `/Applications`, launches it, and keeps an equal or newer installed build. [One Person Lab installer](https://github.com/gaofeng21cn/one-person-lab-app/blob/main/install.sh) · [Bridge installer](scripts/install-from-opl-app.sh)

The product version comes from [product-version.json](product-version.json). On macOS the Bridge owns the menu bar item, displays one version, and uses one Sparkle 2 feed. **Check for Updates** replaces the signed app as a unit, including its bundled plugins. The v1.0.0 release publishes a macOS DMG and appcast. The Windows and Linux entry points below are for source builds.

## Built-in plugins

The Stats-style Plugin Center on macOS lets you enable plugins, check their health, and see permission guidance. The popover shows the tabs for enabled capabilities and omits the tab selector when only one tab applies. A disabled plugin's helper is stopped by the Bridge supervisor. Windows and Linux use the shared module supervisor and a JSON configuration with the same plugin IDs. [Windows configuration example](windows/modules.json) · [Module supervisor](scripts/supervise-modules.mjs)

| Plugin | Responsibility |
| --- | --- |
| [`pulse-fuel`](modules/pulse-fuel/) | Local Codex and Antigravity throughput and Gemini App activity. Tracks three independent subscription pools for Codex, Antigravity, and Gemini App alongside the separate OPL Gateway API-key fuel track. A quota failure in one pool leaves the other readings available. |
| [`fleet-link`](modules/fleet-link/) | Computer-side OPL Link host for phone remote control over an end-to-end encrypted Noise IK session, using WebRTC or relay transport. Supports account discovery, QR pairing, and per-harness controls. |
| [`gateway`](modules/gateway/) | OPL Gateway account, balance, grouped API keys, and model discovery. Distributes routing configuration to Codex, Claude Code, and Antigravity. macOS includes the native configuration window. |
| [`fleet-host`](modules/fleet-host/) | Cross-machine compute scheduling, Agent Runner jobs, and the host daemon. Windows uses WSL for the daemon. Desktop Cua and Full Disk Access are macOS capabilities. |

Fleet panels, node identity editing, and plugin management live here. The Bridge uses the shared macOS UI and update primitives from [OPLMacMenuBarKit](https://github.com/gaofeng21cn/opl-menubar-kit).

## Upgrade from the standalone companions

Bridge succeeds Fleet Agent, Fleet Link, Gateway Companion, and Fleet Host. The legacy Sparkle migrators use each predecessor's bundle ID and update signing key to deliver the handoff through its existing feed. The migrator installs the verified Bridge app, then retires the legacy app. The Bridge installer can repoint existing Fleet Host MCP symlinks and LaunchAgent paths to the bundled companion. Bridge defers its embedded Fleet Host helper while a legacy host or daemon still owns the service. [Legacy migrators](scripts/legacy-sparkle-migrator/) · [Bridge installer](scripts/install-from-opl-app.sh)

On macOS the handoff retains the existing state in place, so an existing phone pairing and Gateway login carry over. These paths also preserve existing client entry points.

| State | Existing location |
| --- | --- |
| Link pairing and host identity | `~/.opl-link-host/` and the `com.onepersonlab.link-host` socket protocol |
| Gateway account | `~/Library/Application Support/CodexModelManager/gateway-state.json` |
| Fleet Host and MCP | `~/.local/state/opl-fleet/`, compatibility with `/tmp/opl-gemini-companion`, and `~/.local/bin/opl-{desktop,agent-runner,remote-compute,fleet}-mcp` |
| Fuel cache | `~/.local/state/opl-fleet/fuel-plugins/.codexbar-cli-cache.json` |

## Build and test

Run the commands from the repository root. [Package.swift](Package.swift) defines the macOS targets, [macos/](macos/) contains the menu bar app and panels, and [scripts/](scripts/) contains packaging and shared runtime entry points.

### macOS

Use macOS 14+, a Swift 6 toolchain, and Node.js 24+. The last command builds the app and DMG with a Developer ID identity. Set `OPL_CODESIGN_IDENTITY` for the signing identity and `OPL_NOTARY_PROFILE` to submit and staple notarization.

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
