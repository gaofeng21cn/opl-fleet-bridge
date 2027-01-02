<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/branding/opl-fleet-bridge-logo-dark.webp" />
    <source media="(prefers-color-scheme: light)" srcset="assets/branding/opl-fleet-bridge-logo.webp" />
    <img src="assets/branding/opl-fleet-bridge-logo.webp" alt="OPL Fleet Bridge 标志" width="132" decoding="async" />
  </picture>
</p>

<p align="center"><a href="./README.md">English</a> | <strong>简体中文</strong></p>

<h1 align="center">OPL Fleet Bridge</h1>

<p align="center"><strong>融合本机脉搏燃料、OPL Link 手机远控、模型网关与多机舰队算力的跨平台统一伴侣。</strong></p>

OPL Fleet Bridge 是 One Person Lab 舰队伴侣唯一的跨平台主仓。它将本机活动与燃料、OPL Link 远控、模型网关配置和舰队算力集成到同一个产品。本仓提供 macOS 原生菜单栏应用、Windows 系统托盘宿主和 Linux 无头宿主。

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/branding/opl-fleet-bridge-overview-dark.webp" />
    <source media="(prefers-color-scheme: light)" srcset="assets/branding/opl-fleet-bridge-overview.webp" />
    <img src="assets/branding/opl-fleet-bridge-overview.webp" alt="OPL Fleet Bridge 架构总览" width="100%" decoding="async" loading="lazy" />
  </picture>
</p>

## 安装与更新

独立安装使用已签名、自带 Node 的 macOS DMG。受管首装时，OPL App 安装器可验证固定版本归档的摘要，解开 `OPL-Fleet-Bridge-Embedded.tar.zst`，再将解出的应用交给包内 `Contents/Resources/install-from-opl-app.sh`。脚本校验 Developer ID 签名、Bundle ID 与 Team ID `SVVC4TA784`，将应用安装到 `/Applications` 并在后台启动。已有同等或更高构建号时沿用已安装应用。轻量随附版复用 OPL 受管运行时或本机安装的 Node.js 24+。[macOS 下载](https://github.com/gaofeng21cn/opl-fleet-bridge/releases) · [受管首装入口](scripts/install-from-opl-app.sh)

macOS 由舰桥持有唯一菜单栏图标，显示 `product-version.json` 中的版本号，并使用单一 Sparkle 2 更新源。点击**检查更新**会整体替换已签名的应用及其内置插件。Windows 和 Linux 可通过下文入口从源码构建。[产品版本](product-version.json)

## 内置插件

macOS 的 Stats 风格插件管理中心可按需开关插件、查看运行健康状态和权限指引。内置辅助组件采用扁平可执行程序与单一主应用签名身份（`OPL Fleet Bridge.app`），系统隐私设置中的「完全磁盘访问」「辅助功能」与可选远程桌面「屏幕录制」均收敛在同一个应用条目下，弹窗顶部提供可折叠的首装权限与免弹窗就绪引导卡。弹窗按启用能力显示标签页，只有一页时收起标签栏。关闭插件后，由舰桥停止它管理的对应辅助进程。Windows 和 Linux 使用共用的模块监督程序，并在 JSON 配置中使用相同的插件 ID。[Windows 配置示例](windows/modules.json) · [模块监督程序](scripts/supervise-modules.mjs)

首次启动且尚无保存设置时，舰桥默认开启「脉搏与燃料」「手机远控」和「模型网关」。检测到本机已安装本地 AI 客户端（`Gemini`、`Codex`、`Claude` 或 `Cursor`）、既有 Fleet 状态目录、Host 守护进程记录、本机舰队节点清单或 `OPL_FLEET_BRIDGE_ENABLE_HOST=1` 时，也会自动开启「算力与桌面宿主」（首次启动前可通过 `OPL_FLEET_BRIDGE_ENABLE_HOST=0` 显式关闭）。单机未配置多节点清单时，Fleet Host 会自动合成零配置 `local` 本机宿主，自动注入免弹窗 MCP 配置、`zero-popup-exec` 技能，并向 `~/.local/bin/opl-host-exec`、`/tmp/opl-gemini-companion/bin/opl-host-exec` 及 Gemini 沙盒用户目录投递实体执行器（内置 Python 3 零依赖兜底）；授予完全磁盘访问权限后自动完成 Gemini 连接器激活闭环。OPL Cloud 模型网关与 OPL Link 共享统一账号会话，支持两步验证（2FA）、一键复用本机已登录的 OPL Cloud 账号并在模块间自动单点互通。舰桥后续按 macOS 已保存的插件选项及 Windows/Linux 显式设置的模块开关运行。Windows 示例配置显式关闭 `fleet-host`，希望使用自适应默认值时可省略配置文件。[Windows 配置示例](windows/modules.json)

在 macOS 中，`opl-fleet-bridge://link`、`opl-fleet-bridge://fleet` 和 `opl-fleet-bridge://fuel` 可打开菜单栏弹窗中的对应标签页，旧链接 `opllink-menubar://show` 也可打开「手机远控」。目标标签页对应插件已关闭时，链接会打开插件管理中心。

| 插件 | 职责 |
| --- | --- |
| [`pulse-fuel`](modules/pulse-fuel/) | 本机 Codex 与 Antigravity 吞吐和 Gemini App 活跃度。独立记录 Codex、Antigravity、Gemini App 三个订阅池，并另行展示 OPL Gateway API Key 燃料轨。单池查额失败时仍可查看其他读数。 |
| [`fleet-link`](modules/fleet-link/) | OPL Link 的电脑端宿主。手机远控使用 Noise IK 端到端加密会话，可走 WebRTC 或中继，支持账号发现、二维码配对与按 Harness 开关。 |
| [`gateway`](modules/gateway/) | 管理 OPL Gateway 账号、余额、分组 API Key 和模型探测，并向 Codex、Claude Code、Antigravity 分发路由配置。macOS 提供原生配置窗口。 |
| [`fleet-host`](modules/fleet-host/) | 跨机算力调度、Agent Runner 任务和宿主机守护。Windows 通过 WSL 运行守护进程。Desktop Cua 和完全磁盘访问是 macOS 能力。 |

舰队面板、节点身份编辑和插件管理归本仓。通用 macOS 界面与更新组件来自 [OPLMacMenuBarKit](https://github.com/gaofeng21cn/opl-menubar-kit)。

## 从独立伴侣升级

舰桥继承 Fleet Agent、Fleet Link、Gateway Companion 和 Fleet Host。舰桥安装脚本可将既有 Fleet Host MCP 软链和 LaunchAgent 路径指向内置伴侣；旧宿主或守护进程仍在提供服务时，舰桥会暂缓启动内置 Fleet Host 辅助进程。[舰桥安装脚本](scripts/install-from-opl-app.sh)

macOS 原位继承已有状态，手机免重新扫码，网关免重新登录。以下路径同时保留已有客户端的调用入口。

| 状态 | 既有位置 |
| --- | --- |
| Link 配对与宿主身份 | `~/.opl-link-host/` 与 `com.onepersonlab.link-host` 套接字协议 |
| 网关账号 | `~/Library/Application Support/CodexModelManager/gateway-state.json` |
| Fleet Host 与 MCP | `~/.local/state/opl-fleet/`、兼容 `/tmp/opl-gemini-companion`、`~/.local/bin/opl-host-exec` 和 `~/.local/bin/opl-{desktop,agent-runner,remote-compute,fleet}-mcp` |
| 燃料缓存 | `~/.local/state/opl-fleet/fuel-plugins/.codexbar-cli-cache.json` |

## 构建与测试

在仓库根目录执行下列命令。[Package.swift](Package.swift) 定义 macOS 构建目标，[macos/](macos/) 存放菜单栏应用和面板，[scripts/](scripts/) 存放打包与共用运行入口。

### macOS

使用 macOS 14+、Swift 6 工具链、Node.js 24+ 和 `zstd`。构建使用 Developer ID 签名独立 DMG 和轻量随附应用，并将归档及 SHA-256 清单写入 `dist/`。通过 `OPL_CODESIGN_IDENTITY` / `OPL_CODESIGN_KEYCHAIN` 指定签名身份与临时钥匙串，通过 `OPL_NOTARY_PROFILE`（可选配合 `OPL_NOTARY_KEYCHAIN`）提交公证并附加公证票据。正式发布时设置 `OPL_BRIDGE_RELEASE=1`，通过 `SPARKLE_ED25519_PRIVATE_KEY`、`OPL_SPARKLE_KEY_FILE` 或钥匙串中的 `opl-fleet-bridge` 账户生成校验文件并签署 Sparkle appcast。云端统一发版可直接推送 `vX.Y.Z` 标签或手动触发 [release.yml](.github/workflows/release.yml)，复用仓库 `release` environment 中的统一签名公证密钥。

```bash
swift build --build-system native
swift test --build-system native
bash scripts/build-macos-app.sh
```

### Windows

使用 Windows、PowerShell 7、.NET 8 SDK 和 Node.js 24+。构建脚本准备托盘程序与受管辅助程序。Gateway 目录同步已在 Node.js 进程内完成，Fleet Host 需要安装 Node.js 的 WSL 环境。[Windows 构建脚本](windows/build.ps1)

```powershell
pwsh -File windows/build.ps1
dotnet test windows/pulse-fuel/OPLFleetAgent.Windows.sln
```

### Linux

脉搏采集器基于原生 Rust `opl-fuel-core`（需要 Rust 工具链，不再依赖 Swift 6），监督程序及 Node 模块需要 Node.js 24+，网关工作进程需要 Python 3。状态和版本命令读取配置，不启动辅助进程。systemd 用户服务要求构建后的检出目录位于 `~/.local/opt/opl-fleet-bridge`。[Linux 源码](linux/) · [systemd 用户服务](linux/systemd/opl-fleet-bridge.service)

```bash
npm ci --prefix modules/fleet-link/host
npm run build --prefix modules/fleet-link/host
bash linux/build-pulse-fuel.sh
linux/opl-fleet-bridge --version
linux/opl-fleet-bridge --status
npm test --prefix modules/fleet-link/host
npm test --prefix modules/fleet-host
```
