# OPL Fleet Bridge Documentation Index (`docs/README.md`)

Architecture, plugin governance, and cross-platform module guides for `OPL Fleet Bridge` (macOS menu bar supervisor, Windows/Linux module supervisor, Fleet Host `opl-agent-daemon`, Fleet Link, Pulse & Fuel, and Gateway).

## 1. Unified Bridge & Plugin Architecture

| Document | Scope |
| :--- | :--- |
| [bridge-panels.md](bridge-panels.md) | Menu bar popover layout, Stats-style Plugin Center, first-install TCC readiness card, and module tab visibility rules |
| [MATRIX_BRIDGE_PLUGIN_AND_DEEPLINK_SSOT.md](MATRIX_BRIDGE_PLUGIN_AND_DEEPLINK_SSOT.md) | Plugin ID registry, `opl-fleet-bridge://` deep-link routing, single-bundle TCC consolidation, and module lifecycle contract |

## 2. Embedded Capability Modules & Windows Subsystems

| Document | Scope |
| :--- | :--- |
| [../modules/pulse-fuel/docs/architecture.md](../modules/pulse-fuel/docs/architecture.md) | Multi-client session scanner, token event parser, outbound privacy boundary, and AmbientOps direct/push telemetry |
| [../modules/pulse-fuel/docs/operations.md](../modules/pulse-fuel/docs/operations.md) | Operator configuration, Gateway pairing, credential handling, and installed-runtime acceptance |
| [../modules/pulse-fuel/docs/development.md](../modules/pulse-fuel/docs/development.md) | Swift/C# build toolchains, WinSparkle appcast packaging, and CI/Release verification boundaries |
| [../windows/pulse-fuel/README.md](../windows/pulse-fuel/README.md) | Windows Pulse & Fuel agent solution (`OPLFleetAgent.Windows.sln`), tray packaging, and WSL collection |
| [../windows/gateway/README.md](../windows/gateway/README.md) | Windows Gateway & model protocol adapter runtime, configuration, and portable build |
