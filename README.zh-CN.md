[English](README.md) · [简体中文](README.zh-CN.md)

# OPL Fleet Bridge

OPL Fleet Bridge v1.0.0 是 One Person Lab 舰队伴侣唯一的跨平台主仓。它将本机活动与燃料、OPL Link 远控、模型网关配置和舰队算力集成到同一个产品。本仓提供 macOS 原生菜单栏应用、Windows 系统托盘宿主和 Linux 无头宿主。

## 安装与更新

从 [v1.0.0 Release](https://github.com/gaofeng21cn/opl-fleet-bridge/releases/tag/v1.0.0) 下载已签名的 macOS DMG。One Person Lab 官方 Stable macOS arm64 命令行安装器也会随工作台安装舰桥，供 OPL Link 使用。它下载固定版本的舰桥 DMG，校验摘要和 Developer ID 签名，再调用包内安装脚本。该脚本将舰桥安装到 `/Applications` 并启动，已有同等或更高构建号时沿用已安装版本。[One Person Lab 安装脚本](https://github.com/gaofeng21cn/one-person-lab-app/blob/main/install.sh) · [舰桥安装脚本](scripts/install-from-opl-app.sh)

产品版本由 [product-version.json](product-version.json) 定义。macOS 由舰桥持有唯一菜单栏图标，显示一个版本号并使用单一 Sparkle 2 更新源。点击**检查更新**会整体替换已签名的应用及其内置插件。v1.0.0 Release 提供 macOS DMG 和 appcast。Windows 和 Linux 可通过下文入口从源码构建。

## 内置插件

macOS 的 Stats 风格插件管理中心可按需开关插件、查看运行健康状态和权限指引。弹窗按启用能力显示标签页，只有一页时收起标签栏。关闭插件后，由舰桥停止它管理的对应辅助进程。Windows 和 Linux 使用共用的模块监督程序，并在 JSON 配置中使用相同的插件 ID。[Windows 配置示例](windows/modules.json) · [模块监督程序](scripts/supervise-modules.mjs)

| 插件 | 职责 |
| --- | --- |
| [`pulse-fuel`](modules/pulse-fuel/) | 本机 Codex 与 Antigravity 吞吐和 Gemini App 活跃度。独立记录 Codex、Antigravity、Gemini App 三个订阅池，并另行展示 OPL Gateway API Key 燃料轨。单池查额失败时仍可查看其他读数。 |
| [`fleet-link`](modules/fleet-link/) | OPL Link 的电脑端宿主。手机远控使用 Noise IK 端到端加密会话，可走 WebRTC 或中继，支持账号发现、二维码配对与按 Harness 开关。 |
| [`gateway`](modules/gateway/) | 管理 OPL Gateway 账号、余额、分组 API Key 和模型探测，并向 Codex、Claude Code、Antigravity 分发路由配置。macOS 提供原生配置窗口。 |
| [`fleet-host`](modules/fleet-host/) | 跨机算力调度、Agent Runner 任务和宿主机守护。Windows 通过 WSL 运行守护进程。Desktop Cua 和完全磁盘访问是 macOS 能力。 |

舰队面板、节点身份编辑和插件管理归本仓。通用 macOS 界面与更新组件来自 [OPLMacMenuBarKit](https://github.com/gaofeng21cn/opl-menubar-kit)。

## 从独立伴侣升级

舰桥继承 Fleet Agent、Fleet Link、Gateway Companion 和 Fleet Host。旧应用的 Sparkle 过渡包沿用各自的 Bundle ID 和更新签名密钥，通过原更新源交接。过渡包先安装通过校验的舰桥应用，再退役旧应用。舰桥安装脚本可将既有 Fleet Host MCP 软链和 LaunchAgent 路径指向内置伴侣。旧宿主或守护进程仍在提供服务时，舰桥会暂缓启动内置 Fleet Host 辅助进程。[旧版迁移器](scripts/legacy-sparkle-migrator/) · [舰桥安装脚本](scripts/install-from-opl-app.sh)

macOS 原位继承已有状态，手机免重新扫码，网关免重新登录。以下路径同时保留已有客户端的调用入口。

| 状态 | 既有位置 |
| --- | --- |
| Link 配对与宿主身份 | `~/.opl-link-host/` 与 `com.onepersonlab.link-host` 套接字协议 |
| 网关账号 | `~/Library/Application Support/CodexModelManager/gateway-state.json` |
| Fleet Host 与 MCP | `~/.local/state/opl-fleet/`、兼容 `/tmp/opl-gemini-companion` 和 `~/.local/bin/opl-{desktop,agent-runner,remote-compute,fleet}-mcp` |
| 燃料缓存 | `~/.local/state/opl-fleet/fuel-plugins/.codexbar-cli-cache.json` |

## 构建与测试

在仓库根目录执行下列命令。[Package.swift](Package.swift) 定义 macOS 构建目标，[macos/](macos/) 存放菜单栏应用和面板，[scripts/](scripts/) 存放打包与共用运行入口。

### macOS

使用 macOS 14+、Swift 6 工具链和 Node.js 24+。最后一条命令使用 Developer ID 构建应用和 DMG。通过 `OPL_CODESIGN_IDENTITY` 指定签名身份，通过 `OPL_NOTARY_PROFILE` 提交公证并附加公证票据。

```bash
swift build --build-system native
swift test --build-system native
bash scripts/build-macos-app.sh
```

### Windows

使用 Windows、PowerShell 7、.NET 8 SDK 和 Node.js 24+。构建脚本准备托盘程序与受管辅助程序。Gateway 需要 Python，Fleet Host 需要安装 Node.js 的 WSL 环境。[Windows 构建脚本](windows/build.ps1) · [Gateway 配置与测试](windows/gateway/README.md)

```powershell
pwsh -File windows/build.ps1
dotnet test windows/pulse-fuel/OPLFleetAgent.Windows.sln
```

### Linux

脉搏采集器需要 Swift 6 工具链，监督程序及 Node 模块需要 Node.js 24+，网关工作进程需要 Python 3。状态和版本命令读取配置，不启动辅助进程。systemd 用户服务要求构建后的检出目录位于 `~/.local/opt/opl-fleet-bridge`。[Linux 源码](linux/) · [systemd 用户服务](linux/systemd/opl-fleet-bridge.service)

```bash
npm ci --prefix modules/fleet-link/host
npm run build --prefix modules/fleet-link/host
bash linux/build-pulse-fuel.sh
linux/opl-fleet-bridge --version
linux/opl-fleet-bridge --status
npm test --prefix modules/fleet-link/host
npm test --prefix modules/fleet-host
```
