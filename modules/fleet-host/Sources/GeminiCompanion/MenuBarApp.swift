import AppKit
import Foundation
import BridgePanels
import OPLMacMenuBarKit
import ServiceManagement
import SwiftUI

struct DaemonMeta: Decodable, Sendable {
    let pid: Int?
    let version: String?
    let started_at: String?
    let socket_path: String?
    let ipc_dir: String?
    let allowed_roots: String?
    let http_mcp_url: String?
    let approval_policy: String?
}

struct JobMeta: Decodable, Sendable {
    let id: String
    let backend: String?
    let status: String?
    let workdir: String?
    let prompt_preview: String?
    let pid: Int?
    let exit_code: Int?
    let started_at: String?
    let finished_at: String?
    let error: String?
}

@MainActor
private final class HostStateDirectoryWatcher {
    private nonisolated(unsafe) var sources: [DispatchSourceFileSystemObject] = []
    private nonisolated(unsafe) var pending: DispatchWorkItem?
    private let onChange: @MainActor () -> Void

    init(stateDir: String, onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        let fm = FileManager.default
        for dir in [stateDir, "\(stateDir)/jobs"] {
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fd = open(dir, O_EVTONLY | O_CLOEXEC)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .delete],
                queue: .main
            )
            source.setCancelHandler { close(fd) }
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.schedule() }
            }
            sources.append(source)
            source.resume()
        }
    }

    private func schedule() {
        guard !sources.isEmpty else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.pending = nil
                self?.onChange()
            }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(90), execute: work)
    }

    func stop() {
        pending?.cancel()
        pending = nil
        sources.forEach { $0.cancel() }
        sources.removeAll()
    }

    deinit {
        pending?.cancel()
        sources.forEach { $0.cancel() }
    }
}

struct DaemonBridgeNodeDTO: Decodable, Sendable {
    let node_id: String
    let display_name: String
    let site: String?
    let network_tier: String?
    let live_state: String
    let hardware_summary: String?
    let labels: [String]?
    let cpu_cores: Int?
    let memory_gb: Int?
    let gpu_summary: String?
    let cpu_model: String?
    let active_lease_owner: String?
    let max_slots: Int?
    let used_slots: Int?
    let available_slots: Int?
    let exclusive_node_held: Bool?
    let held_exclusive_tags: [String]?
    let exclusive_tags: [String]?
    let active_lease_count: Int?
    let wake_capable: Bool
    let sleep_capable: Bool
    let is_local: Bool
    let priority: Int?
}

struct DaemonBridgeQueuedJobDTO: Decodable, Sendable {
    let queue_id: String
    let kind: String?
    let target_host: String?
    let priority: Int?
    let slots: Int?
    let exclusive_node: Bool?
    let exclusive_tags: [String]?
    let state: String?
    let wait_reason: String?
    let summary: String?
    let origin_carrier: String?
    let origin_context: String?
    let position: Int?
    let created_at: String?
    let expires_at: String?
}

struct DaemonBridgeDispatchDTO: Decodable, Sendable {
    let run_id: String
    let origin_node: String?
    let origin_carrier: String?
    let origin_context: String?
    let executed_on: String
    let route_channel: String?
    let command_summary: String
    let status: String
    let started_at: String
    let finished_at: String?
    let duration_ms: Int?
    let exit_code: Int?
    let woken: Bool?
    let fallback: Bool?
    let timeout_reason: String?
    let failure_excerpt: String?
    let promoted_job_id: String?
}

struct DaemonBridgeNotificationDTO: Decodable, Sendable {
    let id: String
    let category: String
    let title: String
    let subtitle: String?
    let body: String
    let created_at: String
}

struct DaemonFlowAttentionDTO: Decodable, Sendable {
    let needs_action_count: Int?
    let blocked_count: Int?
}

struct DaemonFleetBridgeDTO: Decodable, Sendable {
    let flow_attention: DaemonFlowAttentionDTO?
    let remote_running_jobs: Int?
    let remote_queued_jobs: Int?
    let queued_jobs: [DaemonBridgeQueuedJobDTO]?
    let nodes: [DaemonBridgeNodeDTO]?
    let recent_dispatches: [DaemonBridgeDispatchDTO]?
    let notifications: [DaemonBridgeNotificationDTO]?
}

enum DesktopDriverState: Sendable {
    case custom(path: String)
    case cuaDriver(path: String)
    case dshFallback(path: String)
    case missing
}

enum RuntimeSourceKind: String, Sendable {
    case envOverride = "环境变量"
    case bundled = "App 内置"
    case infoPlist = "配置目录"
    case repoParent = "开发仓库"
    case fallback = "默认路径"
}

struct RuntimeLocation: Sendable {
    let path: String
    let source: RuntimeSourceKind
}

struct StatusSnapshot: Sendable {
    let meta: DaemonMeta?
    let alive: Bool
    let tokenPresent: Bool
    let isAppHosted: Bool
    let fdaGranted: Bool
    let desktopDriver: DesktopDriverState
    let runningCount: Int
    let recentJobs: [JobMeta]
    let fleetBridge: DaemonFleetBridgeDTO?
    let lastError: String?

    static let empty = StatusSnapshot(
        meta: nil,
        alive: false,
        tokenPresent: false,
        isAppHosted: false,
        fdaGranted: false,
        desktopDriver: .missing,
        runningCount: 0,
        recentJobs: [],
        fleetBridge: nil,
        lastError: nil
    )
}

private enum DaemonPrepResult: Sendable {
    case missingSource(String)
    case missingNode
    case ready(nodePath: String, tsFlags: [String], daemonScript: String, outPath: String, errPath: String)
}

@MainActor
final class BridgePopoverViewModel: ObservableObject {
    @Published var bridgeState: FleetBridgeState
    @Published var selectedTab: FleetBridgeTab = .fuel
    @Published var snapshot: StatusSnapshot = .empty
    @Published var notificationsEnabled: Bool
    @Published var autoApproveEnabled = false
    @Published var accessibilityTrusted = false
    @Published var approvedCount = 0
    @Published var mcpPolicy = "unattended"
    @Published var isProvisioningMcp = false
    @Published var mcpProvisionResult: String?

    init() {
        let initial = FleetBridgeElection.evaluate(selfSlot: .host, cooperationEnabled: true, slots: [:])
        self.bridgeState = initial
        self.notificationsEnabled = FleetBridgeNotificationRouter.shared.notificationsEnabled
    }
}

private struct HostExtraDiagnosticsView: View {
    @ObservedObject var viewModel: BridgePopoverViewModel
    let snapshot: StatusSnapshot
    let isRestarting: Bool
    let onOpenMatrix: () -> Void
    let onRestart: () -> Void
    let onStop: () -> Void
    let onOpenFda: () -> Void
    let onToggleLogin: () -> Void
    let onOpenLogs: () -> Void
    let onCopyPaths: (String) -> Void
    let onSetAutoApprove: (Bool) -> Void
    let onOpenAccessibility: () -> Void
    let onProvisionMcp: (String) -> Void

    var body: some View {
        Button("打开算力矩阵视窗（Matrix）", action: onOpenMatrix)
            .disabled(!snapshot.alive)
        Divider()
        Button(snapshot.alive ? "重启宿主守护服务" : "启动宿主守护服务", action: onRestart)
            .disabled(isRestarting)
        if snapshot.alive {
            Button("停止宿主守护服务", action: onStop)
                .disabled(isRestarting)
        }
        Divider()
        Button(
            snapshot.fdaGranted ? "✓ 完全磁盘访问：已授权" : "⚠ 授予完全磁盘访问权限…",
            action: onOpenFda
        )
        Button("切换开机自动启动", action: onToggleLogin)
        Divider()
        Toggle(
            "无人值守全自动放行（AX）",
            isOn: Binding(get: { viewModel.autoApproveEnabled }, set: { onSetAutoApprove($0) })
        )
        Button(
            viewModel.accessibilityTrusted ? "辅助功能已授权 · 已放行 \(viewModel.approvedCount) 次" : "授予辅助功能权限… · 已放行 \(viewModel.approvedCount) 次",
            action: onOpenAccessibility
        )
        Menu("MCP 注解策略 · \(viewModel.mcpPolicy == "strict" ? "严格确认" : "免审")") {
            Button("unattended · 免审") { onProvisionMcp("unattended") }
            Button("strict · 严格确认") { onProvisionMcp("strict") }
        }
        .disabled(viewModel.isProvisioningMcp)
        Button(FleetBridgeRuntime.isGeminiAppInstalled() ? "一键自动配置 Gemini 与本机 MCP" : "一键自动配置本机 MCP") { onProvisionMcp(viewModel.mcpPolicy) }
            .disabled(viewModel.isProvisioningMcp)
        if let result = viewModel.mcpProvisionResult {
            Text(result).font(.caption).foregroundStyle(.secondary)
        }
        Button("复制 Fleet 聚合 MCP 路径（3合1）") { onCopyPaths("fleet") }
        Button("复制常驻 HTTP MCP 地址") { onCopyPaths("http") }
            .disabled(!snapshot.alive || snapshot.meta?.http_mcp_url == nil)
        Button("复制 Desktop Control MCP 路径") { onCopyPaths("desktop") }
        Button("复制 Agent Runner MCP 路径") { onCopyPaths("runner") }
        Button("复制 Remote Compute MCP 路径") { onCopyPaths("remote") }
        Divider()
        Button("查看守护进程日志", action: onOpenLogs)
    }
}

@MainActor
final class OPLGeminiCompanionMenuDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private let contextMenu = NSMenu()
    private let viewModel = BridgePopoverViewModel()
    private let bridgeBus = FleetBridgeBus()
    private let autoApprover = GeminiAutoApprover()

    private var timer: Timer?
    private var bridgeWatcher: FleetBridgeDirectoryWatcher?
    private var stateDirWatcher: HostStateDirectoryWatcher?
    private var isDrainingGateway = false
    private var signalSource: DispatchSourceSignal?
    private var hostedDaemon: Process?
    private var hostedDaemonPid: Int32?
    private var daemonStartedAt: Date?
    private var consecutiveCrashCount = 0
    private var intentionalStop = false
    private var promptedFdaThisSession = false
    private var isRestarting = false
    private var lastStartError: String?
    private var latestSnapshot: StatusSnapshot = .empty
    private var initialNotificationSeedDone = false
    private var seenNotificationIds = BoundedDeduplicationSet<String>(capacity: 256)

    private let updater: AppUpdater
    private let stateDir: String
    private let runtimeLocation: RuntimeLocation
    private let allowedRoots: String
    private let launchAgentLabel = "com.opl.agent-daemon"

    private var cooperationEnabled: Bool {
        get { bridgeBus.readPreferences().cooperationEnabled }
        set {
            var prefs = bridgeBus.readPreferences()
            prefs.cooperationEnabled = newValue
            try? bridgeBus.writePreferences(prefs)
        }
    }

    private var stripMode: FleetBridgeStripMode {
        get { bridgeBus.readPreferences().stripMode }
        set {
            var prefs = bridgeBus.readPreferences()
            prefs.stripMode = newValue
            try? bridgeBus.writePreferences(prefs)
        }
    }

    override init() {
        let env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        self.stateDir = env["OPL_BRIDGE_STATE_DIR"] ?? "/tmp/opl-gemini-companion"
        self.allowedRoots = env["OPL_DAEMON_ALLOWED_ROOTS"] ?? home
        self.runtimeLocation = Self.resolveRuntimeLocation(env: env, home: home)
        self.updater = AppUpdater()
        super.init()
        self.updater.onStateChange = { [weak self] in
            guard let self else { return }
            self.updateStatusButton()
        }
    }

    private static func resolveRuntimeLocation(env: [String: String], home: String) -> RuntimeLocation {
        let fm = FileManager.default
        if let explicitRepo = env["OPL_BRIDGE_REPO_DIR"], !explicitRepo.isEmpty {
            return RuntimeLocation(path: explicitRepo, source: .envOverride)
        }
        if let resourcePath = Bundle.main.resourcePath {
            let bundledCompanion = "\(resourcePath)/companion"
            if fm.fileExists(atPath: "\(bundledCompanion)/src/agent-daemon.ts") {
                return RuntimeLocation(path: bundledCompanion, source: .bundled)
            }
        }
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        if let helpersDir = FleetBridgeRuntime.enclosingBridgeHelpersDirectory(for: executable) {
            let companion = helpersDir.deletingLastPathComponent()
                .appendingPathComponent("Resources/companion").path
            if fm.fileExists(atPath: "\(companion)/src/agent-daemon.ts") {
                return RuntimeLocation(path: companion, source: .bundled)
            }
        }
        if let plistRepo = Bundle.main.object(forInfoDictionaryKey: "OPLCompanionRepoDir") as? String,
           !plistRepo.isEmpty,
           fm.fileExists(atPath: "\(plistRepo)/src/agent-daemon.ts") {
            return RuntimeLocation(path: plistRepo, source: .infoPlist)
        }
        let bundleParent = URL(fileURLWithPath: Bundle.main.bundlePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .path
        if fm.fileExists(atPath: "\(bundleParent)/src/agent-daemon.ts") {
            return RuntimeLocation(path: bundleParent, source: .repoParent)
        }
        return RuntimeLocation(path: "\(home)/workspace/app/opl-fleet-host", source: .fallback)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if EmbeddedLifecycle.enabled {
            signalSource = EmbeddedLifecycle.terminateApplicationOnSignal()
            ensureSpaceFreeMcpSymlinks()
            ensureHostedDaemonRunning()
            stateDirWatcher = HostStateDirectoryWatcher(stateDir: stateDir) { [weak self] in
                self?.refreshStatusAsync(checkFdaPrompt: false)
            }
            refreshStatusAsync(checkFdaPrompt: false)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 400_000_000)
                self?.refreshStatusAsync(checkFdaPrompt: false)
            }
            timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.ensureHostedDaemonRunning()
                    self?.refreshStatusAsync(checkFdaPrompt: false)
                }
            }
            return
        }
        FleetBridgeNotificationRouter.shared.requestAuthorizationIfNeeded()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        contextMenu.delegate = self
        statusItem = item

        configurePopover()
        updateStatusButton()

        // Maintain space-free ~/.local/bin symlinks for all MCP clients (100% backward compatible)
        ensureSpaceFreeMcpSymlinks()
        autoApprover.onStateChange = { [weak self] in self?.refreshAutoApproverState() }
        autoApprover.start()
        refreshAutoApproverState()

        // Start App-hosted daemon so child agents inherit this .app's TCC permissions
        ensureHostedDaemonRunning()
        bridgeWatcher = FleetBridgeDirectoryWatcher(bus: bridgeBus) { [weak self] in
            self?.refreshStatusAsync(checkFdaPrompt: false, bridgeEvent: true)
        }
        stateDirWatcher = HostStateDirectoryWatcher(stateDir: stateDir) { [weak self] in
            self?.refreshStatusAsync(checkFdaPrompt: false)
        }
        ensurePeerBridgeCompanionsHydrated()
        refreshStatusAsync(checkFdaPrompt: true)

        timer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.autoApprover.reloadPolicyFromDisk()
                self?.autoApprover.refreshTrustStatus()
                self?.refreshStatusAsync(checkFdaPrompt: false)
            }
        }
    }

    private func configurePopover() {
        popover.behavior = .transient
        popover.animates = true
        let rootView = PopoverContainerView(
            viewModel: viewModel,
            updater: updater,
            onSendAction: { [weak self] cmd in self?.handleBridgeCommand(cmd) },
            onToggleCooperation: { [weak self] enabled in
                self?.cooperationEnabled = enabled
                self?.refreshStatusAsync(checkFdaPrompt: false)
            },
            onSelectStripMode: { [weak self] mode in
                self?.stripMode = mode
                self?.refreshStatusAsync(checkFdaPrompt: false)
            },
            onToggleNotifications: { [weak self] enabled in
                FleetBridgeNotificationRouter.shared.notificationsEnabled = enabled
                self?.viewModel.notificationsEnabled = enabled
            },
            onRefresh: { [weak self] in self?.refreshStatusAsync(checkFdaPrompt: false) },
            onOpenMatrix: { [weak self] in self?.openMatrixViewport() },
            onRestart: { [weak self] in self?.restartDaemon() },
            onStop: { [weak self] in self?.stopDaemon() },
            onOpenFda: { [weak self] in self?.openFullDiskAccessGuide() },
            onToggleLogin: { [weak self] in self?.toggleLaunchAtLogin() },
            onOpenLogs: { [weak self] in self?.openLogs() },
            onCopyPath: { [weak self] kind in
                switch kind {
                case "desktop": self?.copyDesktopMcpPath()
                case "runner": self?.copyRunnerMcpPath()
                case "fleet": self?.copyFleetMcpPath()
                case "http": self?.copyHttpMcpUrl()
                default: self?.copyRemoteComputeMcpPath()
                }
            },
            onSetAutoApprove: { [weak self] enabled in self?.autoApprover.setEnabled(enabled) },
            onOpenAccessibility: { [weak self] in self?.openAccessibilityGuide() },
            onProvisionMcp: { [weak self] policy in self?.provisionMcpAsync(policy: policy) },
            onQuit: { [weak self] in self?.quitApp() }
        )
        popover.contentViewController = OPLPopoverSizingHostingController(rootView: rootView, popover: popover)
    }

    @objc private func statusItemClicked(_ sender: AnyObject?) {
        guard let event = NSApp.currentEvent else {
            togglePopover()
            return
        }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            popover.performClose(nil)
            rebuildContextMenu(contextMenu, snapshot: latestSnapshot)
            statusItem?.menu = contextMenu
            statusItem?.button?.performClick(nil)
            statusItem?.menu = nil
        } else {
            togglePopover()
        }
    }

    private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else if let button = statusItem?.button {
            refreshStatusAsync(checkFdaPrompt: false)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        intentionalStop = true
        MatrixViewportWindowController.shared.closeIfOpen()
        autoApprover.stop()
        timer?.invalidate()
        timer = nil
        bridgeWatcher?.stop()
        bridgeWatcher = nil
        stateDirWatcher?.stop()
        stateDirWatcher = nil
        if !EmbeddedLifecycle.enabled || bridgeBus.readActiveSlots()[.host]?.pid == getpid() {
            bridgeBus.removeSlot(.host)
        }
        if !EmbeddedLifecycle.enabled, let proc = hostedDaemon, proc.isRunning {
            proc.terminate()
            let deadline = Date().addingTimeInterval(0.8)
            while proc.isRunning && Date() < deadline {
                usleep(25_000)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }
        hostedDaemon = nil
        hostedDaemonPid = nil
    }

    private func ensurePeerBridgeCompanionsHydrated() {
        guard cooperationEnabled else { return }
        let slots = bridgeBus.readActiveSlots()
        let agentRunning = !NSRunningApplication.runningApplications(
            withBundleIdentifier: "io.github.gaofeng21cn.opl-fleet-agent"
        ).isEmpty
        if slots[.agent] == nil && !agentRunning {
            launchInstalledApp(named: ["OPL Fleet Agent.app"], activates: false)
        }
        let linkRunning = !NSRunningApplication.runningApplications(
            withBundleIdentifier: "io.github.gaofeng21cn.opl-fleet-link"
        ).isEmpty
        if slots[.link] == nil && !linkRunning {
            launchInstalledApp(named: ["OPL Fleet Link.app"], activates: false)
        }
        triggerHeadlessGatewayDrain(force: true)
    }

    private func triggerHeadlessGatewayDrain(force: Bool = false) {
        guard !isDrainingGateway, force || bridgeBus.hasPendingActions(for: .gateway) else { return }
        let running = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.onepersonlab.codex-model-manager"
        )
        guard running.isEmpty else { return }
        let appDir = "/" + "Applications"
        let candidates = [
            "\(appDir)/OPL Gateway Companion.app/Contents/MacOS/CodexModelManager",
            "\(NSHomeDirectory())/Applications/OPL Gateway Companion.app/Contents/MacOS/CodexModelManager",
        ]
        guard let binPath = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return
        }
        isDrainingGateway = true
        Task { [weak self] in
            let drainedOk = await Task.detached(priority: .userInitiated) {
                guard let result = EmbeddedLifecycle.captureProcessOutput(
                    URL(fileURLWithPath: binPath),
                    arguments: ["--drain-bridge-once"],
                    timeoutSeconds: 15.0
                ) else {
                    return false
                }
                return result.terminationStatus == 0
            }.value
            guard let self else { return }
            self.isDrainingGateway = false
            self.refreshStatusAsync(checkFdaPrompt: false, bridgeEvent: true, drainGateway: drainedOk)
        }
    }

    private func scheduleFollowUpBridgeRefreshes() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 450_000_000)
            self?.refreshStatusAsync(checkFdaPrompt: false)
            try? await Task.sleep(nanoseconds: 750_000_000)
            self?.refreshStatusAsync(checkFdaPrompt: false)
        }
    }

    private func handleBridgeCommand(_ command: FleetBridgeActionCommand) {
        if command.targetSlot != .host {
            if command.action == "launch_agent_app" {
                launchInstalledApp(named: ["OPL Fleet Agent.app"], activates: false)
                scheduleFollowUpBridgeRefreshes()
                return
            }
            if command.action == "launch_link_app" {
                launchInstalledApp(named: ["OPL Fleet Link.app", "OPL Link.app"], activates: false)
                scheduleFollowUpBridgeRefreshes()
                return
            }

            try? bridgeBus.enqueueAction(command)

            if command.targetSlot == .gateway {
                if command.action == "open_gateway_window" {
                    launchInstalledApp(named: ["OPL Gateway Companion.app", "CodexModelManager.app"], activates: true)
                } else {
                    triggerHeadlessGatewayDrain()
                }
            } else if command.action == "open_opl_app" {
                launchInstalledApp(named: ["One Person Lab.app"], activates: true)
            } else if command.action == "open_link_pairing" {
                let slots = bridgeBus.readActiveSlots()
                if slots[.link] == nil {
                    launchInstalledApp(named: ["OPL Fleet Link.app", "OPL Link.app"], activates: false)
                }
            }
            scheduleFollowUpBridgeRefreshes()
            return
        }

        switch command.action {
        case "restart_daemon":
            restartDaemon()
        case "wake_node":
            if let nodeID = command.arguments["node_id"], FleetBridgeNodeItem.isValidNodeId(nodeID) {
                runPowerCommand(nodeID: nodeID, wake: true)
            }
        case "sleep_node":
            if let nodeID = command.arguments["node_id"], FleetBridgeNodeItem.isValidNodeId(nodeID) {
                runPowerCommand(nodeID: nodeID, wake: false)
            }
        case "update_node_identity":
            updateNodeIdentityAsync(arguments: command.arguments)
        case "drain_pending_queue":
            runPendingQueueActionAsync(action: "drain", queueId: nil)
        case "cancel_queued_job":
            if let qid = command.arguments["queue_id"], FleetQueuedJobItem.isValidQueueId(qid) {
                runPendingQueueActionAsync(action: "cancel", queueId: qid)
            }
        case "provision_mcp":
            provisionMcpAsync(policy: command.arguments["policy"] ?? command.arguments["approval_policy"] ?? viewModel.mcpPolicy)
        case "set_auto_approve":
            switch (command.arguments["enabled"] ?? command.arguments["auto_approve_ui"])?.lowercased() {
            case "true", "1", "on": autoApprover.setEnabled(true)
            case "false", "0", "off": autoApprover.setEnabled(false)
            default: break
            }
        case "open_matrix_wall":
            openMatrixViewport()
        case "open_fda_settings":
            openFullDiskAccessSystemSettings()
        case "open_accessibility_settings", "prompt_accessibility":
            openAccessibilityGuide()
        case "open_flow_dashboard":
            launchInstalledApp(named: ["One Person Lab.app"])
        case "open_bridge_popover":
            if let rawTab = command.arguments["tab"], let tab = FleetBridgeTab(rawValue: rawTab) {
                viewModel.selectedTab = tab
            }
            if !popover.isShown, let button = statusItem?.button {
                popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
                NSApp.activate(ignoringOtherApps: true)
            }
        default:
            break
        }
    }

    private func runPendingQueueActionAsync(action: String, queueId: String?) {
        let runtimeDir = runtimeLocation.path
        let stateDir = self.stateDir
        let configHome = NSHomeDirectory()
        hostWork = Task { [weak self] in
            await Task.detached(priority: .userInitiated) {
                guard let node = Self.resolveNodeBinary() else { return }
                var environment = ProcessInfo.processInfo.environment
                environment["HOME"] = configHome
                environment["OPL_USER_HOME"] = configHome
                environment["OPL_BRIDGE_STATE_DIR"] = stateDir
                environment["OPL_COMPANION_RUNTIME_DIR"] = runtimeDir
                var cliArgs = node.tsFlags + ["\(runtimeDir)/bin/bridge-pending-queue.ts", action]
                if let queueId {
                    cliArgs.append(queueId)
                }
                cliArgs.append(stateDir)
                _ = EmbeddedLifecycle.captureProcessOutput(
                    URL(fileURLWithPath: node.path),
                    arguments: cliArgs,
                    environment: environment,
                    currentDirectoryURL: URL(fileURLWithPath: runtimeDir),
                    timeoutSeconds: 20.0
                )
            }.value
            self?.refreshStatusAsync(checkFdaPrompt: false)
        }
    }

    private func refreshAutoApproverState() {
        viewModel.autoApproveEnabled = autoApprover.isEnabled
        viewModel.accessibilityTrusted = autoApprover.accessibilityTrusted
        viewModel.approvedCount = autoApprover.approvedCount
        viewModel.mcpPolicy = autoApprover.approvalPolicy
    }

    private func provisionMcpAsync(policy: String) {
        guard (policy == "unattended" || policy == "strict"), !viewModel.isProvisioningMcp else { return }
        viewModel.isProvisioningMcp = true
        viewModel.mcpProvisionResult = nil
        let runtimeDir = runtimeLocation.path
        let stateDir = self.stateDir
        let configHome = NSHomeDirectory()

        hostWork = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                guard let node = Self.resolveNodeBinary() else { return "未找到兼容的 Node.js" }
                var environment = ProcessInfo.processInfo.environment
                environment["HOME"] = configHome
                environment["OPL_USER_HOME"] = configHome
                environment["OPL_BRIDGE_STATE_DIR"] = stateDir
                environment["OPL_COMPANION_RUNTIME_DIR"] = runtimeDir
                guard let outcome = EmbeddedLifecycle.captureProcessOutput(
                    URL(fileURLWithPath: node.path),
                    arguments: node.tsFlags + ["\(runtimeDir)/bin/mcp-setup.ts", "--policy", policy, "--json"],
                    environment: environment,
                    currentDirectoryURL: URL(fileURLWithPath: runtimeDir),
                    timeoutSeconds: 30.0
                ) else {
                    return "MCP 自动配置失败：无法启动配置子进程"
                }
                if outcome.terminationStatus == 124 {
                    return "MCP 自动配置超时（超过 30 秒）"
                }
                do {
                    let data = Data(outcome.stdout.utf8)
                    guard outcome.terminationStatus == 0,
                          let summary = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let clients = summary["clients"] as? [[String: Any]] else {
                        return "MCP 自动配置失败（退出码 \(outcome.terminationStatus)）"
                    }
                    let failed = clients.filter { ($0["status"] as? String) == "error" }
                        .compactMap { $0["client"] as? String }
                    if !failed.isEmpty { return "配置失败：\(failed.joined(separator: "、"))" }
                    let available = clients.filter { ($0["available"] as? Bool) == true }.count
                    return "已同步 \(available) 个 MCP 客户端"
                } catch {
                    return "MCP 自动配置失败：\(error.localizedDescription)"
                }
            }.value
            guard let self else { return }
            self.autoApprover.reloadPolicyFromDisk()
            self.viewModel.mcpProvisionResult = result
            self.viewModel.isProvisioningMcp = false
            self.refreshStatusAsync(checkFdaPrompt: false)
        }
    }

    private func updateNodeIdentityAsync(arguments: [String: String]) {
        guard let nodeId = arguments["node_id"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !nodeId.isEmpty else {
            return
        }
        let newNodeId = arguments["new_node_id"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? nodeId
        let displayName = arguments["display_name"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let runtimeDir = self.runtimeLocation.path
        let stateDir = self.stateDir
        let home = NSHomeDirectory()

        hostWork = Task { [weak self] in
            let outcome: (missingNode: Bool, ok: Bool, errText: String) = await Task.detached(priority: .userInitiated) {
                guard let nodeResolved = Self.resolveNodeBinary() else {
                    return (true, false, "")
                }

                let inlineScript = """
                import { updateFleetNodeIdentity } from './src/remote-compute.ts';
                const args = {
                  node_id: process.env.OPL_TARGET_NODE_ID,
                  new_node_id: process.env.OPL_TARGET_NEW_NODE_ID,
                  ...(process.env.OPL_TARGET_DISPLAY_NAME ? { display_name: process.env.OPL_TARGET_DISPLAY_NAME } : {}),
                };
                try {
                  await updateFleetNodeIdentity(args, process.env.OPL_BRIDGE_STATE_DIR);
                } catch (err) {
                  process.stderr.write((err instanceof Error ? err.message : String(err)) + '\\n');
                  process.exit(1);
                }
                """
                let args = nodeResolved.tsFlags + ["--input-type=module", "-e", inlineScript]

                var env = ProcessInfo.processInfo.environment
                env["HOME"] = home
                env["OPL_USER_HOME"] = home
                env["OPL_BRIDGE_STATE_DIR"] = stateDir
                env["OPL_TARGET_NODE_ID"] = nodeId
                env["OPL_TARGET_NEW_NODE_ID"] = newNodeId
                if let displayName, !displayName.isEmpty {
                    env["OPL_TARGET_DISPLAY_NAME"] = displayName
                }
                env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\(env["PATH"] ?? "")"

                guard let result = EmbeddedLifecycle.captureProcessOutput(
                    URL(fileURLWithPath: nodeResolved.path),
                    arguments: args,
                    environment: env,
                    currentDirectoryURL: URL(fileURLWithPath: runtimeDir)
                ) else {
                    return (false, false, "")
                }
                let errText = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return (false, result.terminationStatus == 0, errText)
            }.value

            guard let self else { return }
            self.bridgeRequestFailed = !outcome.ok
            if outcome.missingNode {
                self.lastStartError = "未找到兼容的 Node.js，无法保存节点修改"
                self.refreshStatusAsync(checkFdaPrompt: false)
                return
            }
            if !outcome.ok {
                let msg = outcome.errText.isEmpty ? "保存节点名称或 ID 失败" : outcome.errText
                FleetBridgeNotificationRouter.shared.post(
                    dedupKey: "node-identity-err-\(Date().timeIntervalSince1970)",
                    category: .flowAttention,
                    title: "节点修改未生效",
                    subtitle: nodeId,
                    body: msg
                )
            }
            self.refreshStatusAsync(checkFdaPrompt: false)
        }
    }

    private func launchInstalledApp(named candidates: [String], activates: Bool = true) {
        let appDir = "/" + "Applications"
        let searchRoots = [appDir, "\(NSHomeDirectory())/Applications"]
        let fm = FileManager.default
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = activates
        for name in candidates {
            for root in searchRoots {
                let path = "\(root)/\(name)"
                if fm.fileExists(atPath: path) {
                    NSWorkspace.shared.openApplication(
                        at: URL(fileURLWithPath: path),
                        configuration: cfg
                    )
                    return
                }
            }
        }
    }

    // MARK: - Daemon Supervision & Snapshot Collection

    nonisolated private static func probeNodeVersion(_ path: String) -> (major: Int, minor: Int)? {
        guard let result = EmbeddedLifecycle.captureProcessOutput(
            URL(fileURLWithPath: path),
            arguments: ["-p", "process.versions.node"]
        ), result.terminationStatus == 0 else { return nil }
        let raw = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = raw.split(separator: ".")
        guard parts.count >= 2, let major = Int(parts[0]), let minor = Int(parts[1]) else {
            return nil
        }
        return (major, minor)
    }

    nonisolated private static func resolveNodeBinary() -> (path: String, tsFlags: [String])? {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        var candidates = [env["OPL_FLEET_BRIDGE_NODE_BIN"]].compactMap { $0 }
        if let executable = Bundle.main.executableURL,
           let helpersDir = FleetBridgeRuntime.enclosingBridgeHelpersDirectory(for: executable) {
            candidates.insert(helpersDir.appendingPathComponent("node").path, at: 0)
        }
        candidates += FleetBridgeRuntime.managedNodePaths(home: home)
        if let explicit = env["NODE_BIN"], !explicit.isEmpty {
            candidates.append(explicit)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/node",
            "/usr/local/bin/node",
            "/usr/bin/node",
            "\(home)/.volta/bin/node",
        ])
        let nvmBase = "\(home)/.nvm/versions/node"
        if let versions = try? fm.contentsOfDirectory(atPath: nvmBase) {
            for ver in versions.sorted().reversed() {
                candidates.append("\(nvmBase)/\(ver)/bin/node")
            }
        }

        var seen = Set<String>()
        var fallback22: String? = nil
        for path in candidates where !seen.contains(path) {
            seen.insert(path)
            guard fm.isExecutableFile(atPath: path), let ver = probeNodeVersion(path) else {
                continue
            }
            if ver.major > 22 || (ver.major == 22 && ver.minor >= 18) {
                return (path, [])
            }
            if ver.major == 22 && ver.minor >= 6 && fallback22 == nil {
                fallback22 = path
            }
        }
        if let fallback22 {
            return (fallback22, ["--experimental-strip-types"])
        }
        if let hydrated = FleetBridgeRuntime.ensureManagedNodeIfMissing(minMajor: 22, minMinor: 6, home: home),
           let ver = probeNodeVersion(hydrated) {
            if ver.major > 22 || (ver.major == 22 && ver.minor >= 18) {
                return (hydrated, [])
            }
            if ver.major == 22 && ver.minor >= 6 {
                return (hydrated, ["--experimental-strip-types"])
            }
        }
        return nil
    }

    nonisolated private static func isPidAlive(_ pid: Int) -> Bool {
        guard pid > 0 else { return false }
        if kill(Int32(pid), 0) == 0 { return true }
        return errno == EPERM
    }

    nonisolated private static func loadDaemonMeta(stateDir: String) -> (DaemonMeta?, Bool, Bool) {
        let fm = FileManager.default
        let tokenPresent = fm.fileExists(atPath: "\(stateDir)/daemon.token")
        let metaURL = URL(fileURLWithPath: "\(stateDir)/daemon.json")
        guard let data = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(DaemonMeta.self, from: data),
              let pid = meta.pid else {
            return (nil, false, tokenPresent)
        }
        return (meta, isPidAlive(pid), tokenPresent)
    }

    nonisolated private static func loadFleetBridgeDTO(stateDir: String) -> DaemonFleetBridgeDTO? {
        let url = URL(fileURLWithPath: "\(stateDir)/fleet-bridge-host.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(DaemonFleetBridgeDTO.self, from: data)
    }

    nonisolated private static func bootoutLegacyLaunchAgentSync(launchAgentLabel: String) {
        let uid = getuid()
        _ = EmbeddedLifecycle.captureProcessOutput(
            URL(fileURLWithPath: "/bin/launchctl"),
            arguments: ["bootout", "gui/\(uid)/\(launchAgentLabel)"],
            timeoutSeconds: 10.0
        )
    }

    private func ensureHostedDaemonRunning() {
        if let proc = hostedDaemon, proc.isRunning {
            return
        }
        let stateDir = self.stateDir
        if EmbeddedLifecycle.enabled {
            // An existing daemon keeps its launch owner and TCC context.
            if !Self.loadDaemonMeta(stateDir: stateDir).1 { startHostedDaemon() }
            return
        }
        let label = self.launchAgentLabel
        Task { @MainActor [weak self] in
            await Task.detached(priority: .utility) {
                let (existingMeta, existingAlive, _) = Self.loadDaemonMeta(stateDir: stateDir)
                if existingAlive, let existingPid = existingMeta?.pid {
                    Self.bootoutLegacyLaunchAgentSync(launchAgentLabel: label)
                    kill(Int32(existingPid), SIGTERM)
                    let deadline = Date().addingTimeInterval(1.0)
                    while Self.isPidAlive(existingPid) && Date() < deadline {
                        usleep(50_000)
                    }
                }
            }.value
            self?.startHostedDaemon()
        }
    }

    nonisolated private static func rotateLogIfNeeded(_ logPath: String, maxBytes: UInt64 = 5 * 1024 * 1024) {
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: logPath),
           let size = attrs[.size] as? UInt64,
           size > maxBytes {
            let rotated = "\(logPath).1"
            try? fm.removeItem(atPath: rotated)
            try? fm.moveItem(atPath: logPath, toPath: rotated)
        }
        if !fm.fileExists(atPath: logPath) {
            fm.createFile(atPath: logPath, contents: nil, attributes: [.posixPermissions: 0o600])
        } else {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logPath)
        }
    }

    private func startHostedDaemon() {
        if let proc = hostedDaemon, proc.isRunning {
            return
        }
        let runtimeDir = self.runtimeLocation.path
        let stateDir = self.stateDir

        Task { @MainActor [weak self] in
            let prep = await Task.detached(priority: .utility) { () -> DaemonPrepResult in
                let fm = FileManager.default
                let daemonScript = "\(runtimeDir)/src/agent-daemon.ts"
                guard fm.fileExists(atPath: daemonScript) else {
                    return .missingSource("未找到守护进程源码：\(daemonScript)")
                }
                guard let nodeResolved = Self.resolveNodeBinary() else {
                    return .missingNode
                }

                try? fm.createDirectory(
                    atPath: stateDir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stateDir)

                let outPath = "\(stateDir)/daemon.out.log"
                let errPath = "\(stateDir)/daemon.err.log"
                Self.rotateLogIfNeeded(outPath)
                Self.rotateLogIfNeeded(errPath)

                return .ready(
                    nodePath: nodeResolved.path,
                    tsFlags: nodeResolved.tsFlags,
                    daemonScript: daemonScript,
                    outPath: outPath,
                    errPath: errPath
                )
            }.value

            guard let self else { return }
            switch prep {
            case .missingSource(let message):
                self.lastStartError = message
                self.refreshStatusAsync(checkFdaPrompt: false)
            case .missingNode:
                self.lastStartError = "未找到兼容的 Node.js（需要 >= 22.18 或 >= 22.6）"
                self.refreshStatusAsync(checkFdaPrompt: false)
            case .ready(let nodePath, let tsFlags, let daemonScript, let outPath, let errPath):
                self.launchDaemonProcess(
                    nodePath: nodePath,
                    tsFlags: tsFlags,
                    daemonScript: daemonScript,
                    runtimeDir: runtimeDir,
                    outPath: outPath,
                    errPath: errPath
                )
            }
        }
    }

    private func launchDaemonProcess(
        nodePath: String,
        tsFlags: [String],
        daemonScript: String,
        runtimeDir: String,
        outPath: String,
        errPath: String
    ) {
        if let existing = hostedDaemon, existing.isRunning { return }
        if EmbeddedLifecycle.enabled && Self.loadDaemonMeta(stateDir: stateDir).1 { return }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: nodePath)
        proc.arguments = tsFlags + [daemonScript]
        proc.currentDirectoryURL = URL(fileURLWithPath: runtimeDir)

        let home = NSHomeDirectory()
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "OPL_FLEET_BRIDGE_EMBEDDED")
        env.removeValue(forKey: "OPL_FLEET_BRIDGE_PARENT_PID")
        env["HOME"] = home
        env["OPL_USER_HOME"] = home
        env["OPL_BRIDGE_STATE_DIR"] = stateDir
        env["OPL_DAEMON_ALLOWED_ROOTS"] = allowedRoots
        env["OPL_COMPANION_RUNTIME_DIR"] = runtimeDir
        env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\(env["PATH"] ?? "")"
        proc.environment = env

        let outHandle = FileHandle(forWritingAtPath: outPath)
        if let outHandle {
            outHandle.seekToEndOfFile()
            proc.standardOutput = outHandle
        }
        let errHandle = FileHandle(forWritingAtPath: errPath)
        if let errHandle {
            errHandle.seekToEndOfFile()
            proc.standardError = errHandle
        }

        intentionalStop = false
        let launchedAt = Date()
        proc.terminationHandler = { [weak self] terminated in
            let terminatedPid = terminated.processIdentifier
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.hostedDaemonPid == terminatedPid {
                    self.hostedDaemon = nil
                    self.hostedDaemonPid = nil
                }
                self.refreshStatusAsync(checkFdaPrompt: false)
                guard !self.intentionalStop else { return }

                let uptime = Date().timeIntervalSince(launchedAt)
                if uptime >= 30.0 {
                    self.consecutiveCrashCount = 1
                } else {
                    self.consecutiveCrashCount += 1
                }
                if self.consecutiveCrashCount > 5 {
                    self.lastStartError = "后台服务连续异常退出，已暂停自动重启（请查看日志或点重启服务）"
                    self.refreshStatusAsync(checkFdaPrompt: false)
                    return
                }
                let delay = min(30.0, pow(2.0, Double(self.consecutiveCrashCount)))
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard let self, !self.intentionalStop else { return }
                    self.startHostedDaemon()
                }
            }
        }

        do {
            try proc.run()
            try? outHandle?.close()
            try? errHandle?.close()
            hostedDaemon = proc
            hostedDaemonPid = proc.processIdentifier
            daemonStartedAt = launchedAt
            lastStartError = nil
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 500_000_000)
                self?.refreshStatusAsync(checkFdaPrompt: false)
            }
        } catch {
            try? outHandle?.close()
            try? errHandle?.close()
            hostedDaemon = nil
            hostedDaemonPid = nil
            lastStartError = "启动守护进程失败：\(error.localizedDescription)"
            refreshStatusAsync(checkFdaPrompt: false)
        }
    }

    private func stopHostedDaemon(completion: (@MainActor () -> Void)? = nil) {
        intentionalStop = true
        let pidToStop = hostedDaemon?.isRunning == true ? hostedDaemon?.processIdentifier : nil
        if let proc = hostedDaemon, proc.isRunning {
            proc.terminate()
        }
        hostedDaemon = nil
        hostedDaemonPid = nil
        daemonStartedAt = nil

        let label = self.launchAgentLabel
        Task { @MainActor in
            await Task.detached(priority: .utility) {
                if let pid = pidToStop, pid > 0 {
                    let deadline = Date().addingTimeInterval(1.5)
                    while Self.isPidAlive(Int(pid)) && Date() < deadline {
                        usleep(40_000)
                    }
                    if Self.isPidAlive(Int(pid)) {
                        kill(pid, SIGKILL)
                        usleep(150_000)
                    }
                }
                Self.bootoutLegacyLaunchAgentSync(launchAgentLabel: label)
            }.value
            completion?()
        }
    }

    nonisolated private static func detectDesktopDriver() -> DesktopDriverState {
        let home = NSHomeDirectory()
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        if let customBin = env["OPL_DESKTOP_MCP_BIN"], !customBin.isEmpty, fm.isExecutableFile(atPath: customBin) {
            return .custom(path: customBin)
        }
        let cuaCandidates = [
            "\(home)/.local/bin/cua-driver",
            "/Applications/CuaDriver.app/Contents/MacOS/cua-driver",
            "/opt/homebrew/bin/cua-driver",
            "/usr/local/bin/cua-driver",
        ]
        for path in cuaCandidates where fm.isExecutableFile(atPath: path) {
            return .cuaDriver(path: path)
        }
        let dshCandidates = [
            "\(home)/.local/bin/dsh",
            "/opt/homebrew/bin/dsh",
            "/usr/local/bin/dsh",
        ]
        for path in dshCandidates where fm.isExecutableFile(atPath: path) {
            return .dshFallback(path: path)
        }
        return .missing
    }

    nonisolated private static func isJobActivelyRunning(_ job: JobMeta) -> Bool {
        FleetBridgeRuntime.isJobActivelyRunning(status: job.status, pid: job.pid.flatMap(Int32.init(exactly:)),
                                              startedAt: job.started_at)
    }

    nonisolated private static func loadRecentJobs(stateDir: String, limit: Int = 12) -> (running: Int, recent: [JobMeta]) {
        let jobsDir = "\(stateDir)/jobs"
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: jobsDir) else {
            return (0, [])
        }
        var jobs: [JobMeta] = []
        for name in files where name.hasSuffix(".json") {
            let url = URL(fileURLWithPath: "\(jobsDir)/\(name)")
            if let data = try? Data(contentsOf: url),
               let job = try? JSONDecoder().decode(JobMeta.self, from: data) {
                jobs.append(job)
            }
        }
        jobs.sort { ($0.started_at ?? "") > ($1.started_at ?? "") }
        let runningJobs = jobs.filter { isJobActivelyRunning($0) }
        let finishedJobs = jobs.filter { !isJobActivelyRunning($0) }
        return (runningJobs.count, runningJobs + Array(finishedJobs.prefix(limit)))
    }

    nonisolated private static func collectSnapshot(
        stateDir: String,
        hostedRunning: Bool,
        errSnapshot: String?
    ) -> StatusSnapshot {
        let (meta, pidAlive, tokenPresent) = loadDaemonMeta(stateDir: stateDir)
        let alive = pidAlive && tokenPresent
        let fdaGranted = FleetBridgeRuntime.hasFullDiskAccess()
        let desktopDriver = detectDesktopDriver()
        let (runningCount, recentJobs) = loadRecentJobs(stateDir: stateDir)
        let fleetBridge = loadFleetBridgeDTO(stateDir: stateDir)
        let tokenErr = (pidAlive && !tokenPresent) ? "守护进程令牌已被系统临时目录清理，正在自动重建" : nil
        return StatusSnapshot(
            meta: meta,
            alive: alive,
            tokenPresent: tokenPresent,
            isAppHosted: hostedRunning,
            fdaGranted: fdaGranted,
            desktopDriver: desktopDriver,
            runningCount: runningCount,
            recentJobs: recentJobs,
            fleetBridge: fleetBridge,
            lastError: alive ? nil : (tokenErr ?? errSnapshot)
        )
    }

    func buildHostSlotPayload(from snapshot: StatusSnapshot) -> FleetHostSlotPayload {
        let dto = snapshot.fleetBridge
        var slotStatuses: [String: FleetNodeSlotStatus] = [:]
        let nodes: [FleetBridgeNodeItem] = (dto?.nodes ?? []).map { item in
            if item.max_slots != nil || item.used_slots != nil || !(item.held_exclusive_tags ?? []).isEmpty || !(item.exclusive_tags ?? []).isEmpty {
                let maxS = max(1, item.max_slots ?? 1)
                let usedS = max(0, item.used_slots ?? (item.active_lease_owner != nil ? 1 : 0))
                slotStatuses[item.node_id] = FleetNodeSlotStatus(
                    maxSlots: maxS,
                    usedSlots: usedS,
                    availableSlots: item.available_slots,
                    exclusiveNodeHeld: item.exclusive_node_held ?? false,
                    heldExclusiveTags: item.held_exclusive_tags ?? [],
                    configuredExclusiveTags: item.exclusive_tags ?? [],
                    activeLeaseCount: item.active_lease_count ?? (usedS > 0 ? 1 : 0)
                )
            }
            return FleetBridgeNodeItem(
                nodeId: item.node_id,
                displayName: item.display_name,
                site: item.site,
                networkTier: item.network_tier,
                liveState: FleetNodeLiveState(rawValue: item.live_state) ?? .offline,
                hardwareSummary: item.hardware_summary,
                labels: item.labels ?? [],
                cpuCores: item.cpu_cores,
                memoryGb: item.memory_gb,
                gpuSummary: item.gpu_summary,
                cpuModel: item.cpu_model,
                activeLeaseOwner: item.active_lease_owner,
                wakeCapable: item.wake_capable,
                sleepCapable: item.sleep_capable,
                isLocal: item.is_local,
                priority: item.priority ?? 500
            )
        }
        let queuedItems: [FleetQueuedJobItem] = (dto?.queued_jobs ?? []).map { q in
            FleetQueuedJobItem(
                queueId: q.queue_id,
                kind: q.kind ?? "remote_job_start",
                targetHost: q.target_host ?? "auto",
                priority: q.priority ?? 300,
                slots: q.slots ?? 1,
                exclusiveNode: q.exclusive_node ?? false,
                exclusiveTags: q.exclusive_tags ?? [],
                state: q.state ?? "queued",
                waitReason: q.wait_reason,
                summary: q.summary ?? q.queue_id,
                originCarrier: q.origin_carrier,
                originContext: q.origin_context,
                position: q.position,
                createdAt: q.created_at ?? "",
                expiresAt: q.expires_at ?? ""
            )
        }
        let localNodeId = nodes.first(where: \.isLocal)?.nodeId ?? "self-node"
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        let parseISO: (String?) -> Date? = { raw in
            guard let raw, !raw.isEmpty else { return nil }
            return isoFrac.date(from: raw) ?? isoPlain.date(from: raw)
        }

        let remoteDispatches: [FleetBridgeDispatchItem] = (dto?.recent_dispatches ?? []).map { d in
            FleetBridgeDispatchItem(
                runId: d.run_id,
                originNode: d.origin_node,
                originCarrier: d.origin_carrier,
                originContext: d.origin_context,
                executedOn: d.executed_on,
                routeChannel: d.route_channel,
                commandSummary: d.command_summary,
                status: FleetDispatchStatus(rawValue: d.status) ?? .unknown,
                startedAt: d.started_at,
                finishedAt: d.finished_at,
                durationMs: d.duration_ms,
                exitCode: d.exit_code,
                woken: d.woken ?? false,
                fallback: d.fallback ?? false,
                timeoutReason: d.timeout_reason.flatMap(FleetTimeoutReason.init(rawValue:)),
                failureExcerpt: d.failure_excerpt,
                promotedJobId: d.promoted_job_id
            )
        }

        var seenIds = Set(remoteDispatches.map(\.runId))
        let localAgentDispatches: [FleetBridgeDispatchItem] = snapshot.recentJobs.compactMap { job in
            guard !seenIds.contains(job.id), let startedAt = job.started_at else { return nil }
            seenIds.insert(job.id)
            let isLive = Self.isJobActivelyRunning(job)
            let mappedStatus: FleetDispatchStatus = {
                if isLive { return .started }
                switch job.status {
                case "completed": return .completed
                case "timed_out": return .timedOut
                case "failed": return .failed
                case "cancelled", "interrupted": return .completed
                default: return .unknown
                }
            }()
            let workdirLeaf = job.workdir.map { URL(fileURLWithPath: $0).lastPathComponent }
            let durationMs: Int? = {
                guard !isLive, let s = parseISO(startedAt), let e = parseISO(job.finished_at) else { return nil }
                return max(0, Int(e.timeIntervalSince(s) * 1000.0))
            }()
            let summaryText = (job.prompt_preview?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
                $0.isEmpty ? nil : $0
            } ?? "\(job.backend ?? "agent") 本地代理任务"
            return FleetBridgeDispatchItem(
                runId: job.id,
                originNode: localNodeId,
                originCarrier: job.backend ?? "codex",
                originContext: workdirLeaf,
                executedOn: localNodeId,
                routeChannel: "agent_runner",
                commandSummary: summaryText,
                status: mappedStatus,
                startedAt: startedAt,
                finishedAt: job.finished_at,
                durationMs: durationMs,
                exitCode: job.exit_code,
                woken: false,
                fallback: false,
                timeoutReason: mappedStatus == .timedOut ? .execTimeout : nil,
                failureExcerpt: (mappedStatus == .failed || mappedStatus == .timedOut) ? job.error : nil
            )
        }
        let dispatches = remoteDispatches + localAgentDispatches
        let warnFda = !snapshot.fdaGranted ? FleetBridgeRuntime.fdaWarningMessage() : nil
        return FleetHostSlotPayload(
            daemonAlive: snapshot.alive,
            daemonVersion: snapshot.meta?.version,
            fdaGranted: snapshot.fdaGranted,
            localRunningJobs: snapshot.runningCount,
            remoteRunningJobs: dto?.remote_running_jobs ?? 0,
            remoteQueuedJobs: max(dto?.remote_queued_jobs ?? 0, queuedItems.count),
            nodes: nodes,
            nodeSlotStatuses: slotStatuses,
            queuedJobs: queuedItems,
            recentDispatches: dispatches,
            flowNeedsActionCount: dto?.flow_attention?.needs_action_count ?? 0,
            flowBlockedCount: dto?.flow_attention?.blocked_count ?? 0,
            lastError: snapshot.lastError ?? warnFda
        )
    }

    private func deliverPendingDaemonNotifications(_ dto: DaemonFleetBridgeDTO?) {
        if EmbeddedLifecycle.enabled { return }
        let items = dto?.notifications ?? []
        if !initialNotificationSeedDone {
            initialNotificationSeedDone = true
            for n in items {
                _ = seenNotificationIds.insert(n.id)
            }
            return
        }
        for n in items.reversed() where seenNotificationIds.insert(n.id) {
            let cat = FleetNotificationCategory(rawValue: n.category) ?? .dispatchFinished
            FleetBridgeNotificationRouter.shared.post(
                dedupKey: n.id,
                category: cat,
                title: n.title,
                subtitle: n.subtitle,
                body: n.body
            )
        }
    }

    private func refreshStatusAsync(checkFdaPrompt: Bool, bridgeEvent: Bool = false, drainGateway: Bool = true) {
        if bridgeEvent {
            drainBridgeActions()
            if drainGateway && !EmbeddedLifecycle.enabled { triggerHeadlessGatewayDrain() }
            updateBridgeElection()
            return
        }
        let hostedRunning = hostedDaemon?.isRunning == true
        let errSnapshot = lastStartError
        let stateDir = self.stateDir

        Task { @MainActor [weak self] in
            let snapshot = await Task.detached(priority: .utility) {
                Self.collectSnapshot(
                    stateDir: stateDir,
                    hostedRunning: hostedRunning,
                    errSnapshot: errSnapshot
                )
            }.value
            guard let self else { return }
            self.latestSnapshot = snapshot
            self.viewModel.snapshot = snapshot

            // Auto-heal if /tmp GC unlinked daemon.json or daemon.token while child process stayed alive
            if hostedRunning,
               !self.intentionalStop,
               !self.isRestarting,
               (!snapshot.alive || !snapshot.tokenPresent),
               let startedAt = self.daemonStartedAt,
               Date().timeIntervalSince(startedAt) >= 5.0 {
                self.restartDaemon()
                return
            }

            // 1. Drain any cross-slot actions sent to .host
            if !EmbeddedLifecycle.enabled { self.drainBridgeActions() }

            // 2. Publish .host slot to the shared Fleet Bridge bus
            let hostPayload = self.buildHostSlotPayload(from: snapshot)
            try? self.bridgeBus.publishSlot(
                FleetBridgeSlotEnvelope(
                    slotId: .host,
                    appName: "OPL Fleet Host",
                    host: hostPayload
                )
            )

            // 3. Evaluate single-icon election & unified strip across all active Fleet slots
            self.updateBridgeElection()
            self.deliverPendingDaemonNotifications(snapshot.fleetBridge)

            if checkFdaPrompt && !snapshot.fdaGranted && !self.promptedFdaThisSession {
                self.promptedFdaThisSession = true
                self.promptForFullDiskAccess(interactive: false)
            }
        }
    }

    private var bridgeDelivery: Task<Void, Never>?
    private var hostWork: Task<Void, Never>?
    private var bridgeRequestFailed = false

    private func drainBridgeActions() {
        guard bridgeDelivery == nil, bridgeBus.hasPendingActions(for: .host) else { return }
        bridgeDelivery = Task { [weak self] in
            guard let self else { return }
            defer { self.bridgeDelivery = nil }
            _ = try? await self.bridgeBus.processActions(for: .host) { action in
                if action.action == "provision_mcp" && self.viewModel.isProvisioningMcp { throw CancellationError() }
                if action.action == "restart_daemon" && self.isRestarting { throw CancellationError() }
                if action.action == "restart_daemon" {
                    await self.restartForBridge()
                    try Task.checkCancellation()
                    return
                }
                self.bridgeRequestFailed = false
                self.handleBridgeCommand(action)
                await self.hostWork?.value
                try Task.checkCancellation()
                if self.bridgeRequestFailed { throw FleetBridgeBus.DeliveryError.rejected }
            }
        }
    }

    private func updateBridgeElection() {
        let prefs = bridgeBus.readPreferences()
        let evaluated = FleetBridgeElection.evaluate(
            selfSlot: .host,
            cooperationEnabled: prefs.cooperationEnabled,
            stripMode: self.stripMode,
            slots: bridgeBus.readActiveSlots()
        )
        if viewModel.bridgeState != evaluated { viewModel.bridgeState = evaluated }
        updateStatusButton()
    }

    private func updateStatusButton() {
        guard let item = statusItem, let button = item.button else { return }
        let state = viewModel.bridgeState
        if !state.shouldShowStatusItem && popover.isShown {
            popover.performClose(nil)
        }
        item.isVisible = state.shouldShowStatusItem
        guard state.shouldShowStatusItem else {
            if button.toolTip != nil { button.toolTip = nil }
            return
        }

        let symbolName = state.hasAttentionWarning ? "exclamationmark.triangle" : state.statusSymbolName
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "OPL Fleet Bridge") {
            img.isTemplate = true
            button.image = OPLMenuBarUpdateBadge.badgedImage(
                base: img,
                hasUpdate: updater.hasAvailableUpdate
            )
        }
        button.title = state.stripText.isEmpty ? "" : " \(state.stripText)"

        let titlePrefix = state.isUnifiedBridgeMode ? "OPL Fleet Bridge" : "OPL Fleet Host"
        let baseTooltip = latestSnapshot.alive
            ? "\(titlePrefix) · 运行中\(state.stripText.isEmpty ? "" : "（\(state.stripText)）")"
            : "\(titlePrefix) · 守护服务已停止"
        let nextTooltip = updater.tooltip(base: baseTooltip)
        if button.toolTip != nextTooltip {
            button.toolTip = nextTooltip
        }
    }

    private func rebuildContextMenu(_ menu: NSMenu, snapshot: StatusSnapshot) {
        menu.removeAllItems()
        let openItem = NSMenuItem(title: "打开舰桥总控面板", action: #selector(openPopoverFromMenu), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)
        let matrixItem = NSMenuItem(title: "打开算力矩阵视窗（Matrix）", action: #selector(openMatrixViewport), keyEquivalent: "m")
        matrixItem.target = self
        menu.addItem(matrixItem)
        menu.addItem(NSMenuItem.separator())

        let startItem = NSMenuItem(
            title: snapshot.alive ? "重启宿主守护服务" : "启动宿主守护服务",
            action: #selector(restartDaemon),
            keyEquivalent: "r"
        )
        startItem.target = self
        menu.addItem(startItem)

        let logItem = NSMenuItem(title: "查看运行日志", action: #selector(openLogs), keyEquivalent: "l")
        logItem.target = self
        menu.addItem(logItem)

        let updateItem = NSMenuItem(title: "检查更新…", action: #selector(checkForUpdatesFromMenu), keyEquivalent: "u")
        updateItem.target = self
        updateItem.isEnabled = updater.canCheckForUpdates
        menu.addItem(updateItem)

        menu.addItem(NSMenuItem.separator())
        let autoApprove = NSMenuItem(title: "无人值守全自动放行（AX）", action: #selector(toggleAutoApprove), keyEquivalent: "")
        autoApprove.target = self
        autoApprove.state = autoApprover.isEnabled ? .on : .off
        menu.addItem(autoApprove)
        let accessibilityTitle = autoApprover.accessibilityTrusted ? "辅助功能已授权" : "授予辅助功能权限…"
        let accessibility = NSMenuItem(title: "\(accessibilityTitle) · 已放行 \(autoApprover.approvedCount) 次", action: #selector(openAccessibilityGuide), keyEquivalent: "")
        accessibility.target = self
        menu.addItem(accessibility)
        let policyItem = NSMenuItem(title: "MCP 注解策略", action: nil, keyEquivalent: "")
        let policyMenu = NSMenu()
        for (policy, title) in [("unattended", "unattended · 免审"), ("strict", "strict · 严格确认")] {
            let item = NSMenuItem(title: title, action: #selector(selectMcpPolicy(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = policy
            item.state = viewModel.mcpPolicy == policy ? .on : .off
            policyMenu.addItem(item)
        }
        policyItem.submenu = policyMenu
        menu.addItem(policyItem)

        for (title, action) in [
            (FleetBridgeRuntime.isGeminiAppInstalled() ? "一键自动配置 Gemini 与本机 MCP" : "一键自动配置本机 MCP", #selector(provisionCurrentMcpPolicy)),
            ("复制 Fleet 聚合 MCP 路径（3合1）", #selector(copyFleetMcpPath)),
            ("复制常驻 HTTP MCP 地址", #selector(copyHttpMcpUrl)),
        ] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(NSMenuItem.separator())
        let quitItem = NSMenuItem(title: "退出 OPL Fleet Host", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func toggleAutoApprove() {
        autoApprover.setEnabled(!autoApprover.isEnabled)
    }

    @objc private func openAccessibilityGuide() {
        autoApprover.promptForAccessibilityPermission()
    }

    @objc private func selectMcpPolicy(_ sender: NSMenuItem) {
        if let policy = sender.representedObject as? String { provisionMcpAsync(policy: policy) }
    }

    @objc private func provisionCurrentMcpPolicy() {
        provisionMcpAsync(policy: viewModel.mcpPolicy)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(openMatrixViewport): return latestSnapshot.alive
        case #selector(checkForUpdatesFromMenu): return updater.canCheckForUpdates
        case #selector(copyHttpMcpUrl): return latestSnapshot.alive && latestSnapshot.meta?.http_mcp_url != nil
        case #selector(selectMcpPolicy(_:)), #selector(provisionCurrentMcpPolicy): return !viewModel.isProvisioningMcp
        default: return true
        }
    }

    @objc private func checkForUpdatesFromMenu() {
        updater.checkForUpdates()
    }

    @objc private func openPopoverFromMenu() {
        togglePopover()
    }

    @objc private func openMatrixViewport() {
        if popover.isShown {
            popover.performClose(nil)
        }
        var resolvedPort = 38475
        if let rawUrl = latestSnapshot.meta?.http_mcp_url,
           let comps = URLComponents(string: rawUrl),
           let p = comps.port {
            resolvedPort = p
        }
        let candidates = [
            "\(stateDir)/matrix-view.token",
            "\(NSHomeDirectory())/.local/state/opl-fleet/host/matrix-view.token",
        ]
        var viewToken: String? = nil
        for path in candidates {
            if let raw = try? String(contentsOfFile: path, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
               raw.count >= 24 {
                viewToken = raw
                break
            }
        }
        let scheme = "ht" + "tp"
        let loopback = ["127", "0", "0", "1"].joined(separator: ".")
        var urlStr = "\(scheme)://\(loopback):\(resolvedPort)/matrix"
        if let viewToken,
           let encoded = viewToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            urlStr += "?token=\(encoded)"
        }
        if let url = URL(string: urlStr) {
            MatrixViewportWindowController.shared.show(url: url)
        }
    }

    private func runPowerCommand(nodeID: String, wake: Bool) {
        let cli = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/bin/opl-fleet")
        let arguments = ["power", wake ? "wake" : "sleep", nodeID] + (wake ? ["--wait", "0"] : []) + ["--json"]
        hostWork = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                EmbeddedLifecycle.captureProcessOutput(cli, arguments: arguments)
            }.value
            guard let self else { return }
            if result?.terminationStatus != 0 {
                self.lastStartError = "舰队电源操作失败"
                self.bridgeRequestFailed = true
            }
            self.refreshStatusAsync(checkFdaPrompt: false)
        }
        scheduleImmediateBridgeProbe(delays: wake ? [3, 8, 16] : [2.5, 6.5])
    }

    private func scheduleImmediateBridgeProbe(delays: [Double]) {
        let runtimeDir = self.runtimeLocation.path
        let stateDir = self.stateDir
        let home = NSHomeDirectory()
        Task { @MainActor [weak self] in
            var prev = 0.0
            for target in delays {
                let delta = max(0.1, target - prev)
                prev = target
                try? await Task.sleep(nanoseconds: UInt64(delta * 1_000_000_000))
                await Task.detached(priority: .utility) {
                    guard let nodeResolved = Self.resolveNodeBinary() else { return }
                    var env = ProcessInfo.processInfo.environment
                    env["HOME"] = home
                    env["OPL_USER_HOME"] = home
                    env["OPL_BRIDGE_STATE_DIR"] = stateDir
                    env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\(env["PATH"] ?? "")"
                    _ = EmbeddedLifecycle.captureProcessOutput(
                        URL(fileURLWithPath: nodeResolved.path),
                        arguments: nodeResolved.tsFlags + [
                            "--input-type=module",
                            "-e",
                            "import { probeFleetNodesForBridge } from './src/remote-compute.ts'; await probeFleetNodesForBridge(process.env.OPL_BRIDGE_STATE_DIR);",
                        ],
                        environment: env,
                        currentDirectoryURL: URL(fileURLWithPath: runtimeDir),
                        timeoutSeconds: 15.0
                    )
                }.value
                self?.refreshStatusAsync(checkFdaPrompt: false)
            }
        }
    }

    private func stagePhysicalHostExecBundle(to targetDir: String) -> String? {
        let fm = FileManager.default
        let hostExecFiles = ["opl-host-exec.sh", "opl-host-exec.mjs", "opl-host-exec.py", "lib-node.sh"]
        guard fm.fileExists(atPath: "\(runtimeLocation.path)/bin/opl-host-exec.sh"),
              fm.fileExists(atPath: "\(runtimeLocation.path)/bin/opl-host-exec.mjs") else {
            return nil
        }
        try? fm.createDirectory(atPath: targetDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        var stagedAll = true
        for fileName in hostExecFiles {
            let src = "\(runtimeLocation.path)/bin/\(fileName)"
            guard fm.fileExists(atPath: src) else { continue }
            let dst = "\(targetDir)/\(fileName)"
            if (try? fm.destinationOfSymbolicLink(atPath: dst)) != nil {
                try? fm.removeItem(atPath: dst)
            }
            let tmp = "\(dst).tmp.\(UUID().uuidString)"
            do {
                try fm.copyItem(atPath: src, toPath: tmp)
                let perms: Int = fileName == "lib-node.sh" ? 0o644 : 0o755
                try? fm.setAttributes([.posixPermissions: perms], ofItemAtPath: tmp)
                if rename(tmp, dst) != 0 {
                    try? fm.removeItem(atPath: tmp)
                    stagedAll = false
                }
            } catch {
                try? fm.removeItem(atPath: tmp)
                stagedAll = false
            }
        }
        let directEntry = "\(targetDir)/opl-host-exec"
        if (try? fm.destinationOfSymbolicLink(atPath: directEntry)) != nil {
            try? fm.removeItem(atPath: directEntry)
        }
        let tmpEntry = "\(directEntry).tmp.\(UUID().uuidString)"
        do {
            try fm.copyItem(atPath: "\(runtimeLocation.path)/bin/opl-host-exec.sh", toPath: tmpEntry)
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmpEntry)
            if rename(tmpEntry, directEntry) != 0 {
                try? fm.removeItem(atPath: tmpEntry)
                stagedAll = false
            }
        } catch {
            try? fm.removeItem(atPath: tmpEntry)
            stagedAll = false
        }
        return stagedAll ? "\(targetDir)/opl-host-exec.sh" : nil
    }

    private func ensureSpaceFreeMcpSymlinks() {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let binDir = "\(home)/.local/bin"
        try? fm.createDirectory(atPath: binDir, withIntermediateDirectories: true)

        let stagedHostExecDir = "\(home)/.local/state/opl-fleet/host-exec"
        let stagedHostExecTarget = stagePhysicalHostExecBundle(to: stagedHostExecDir)
        _ = stagePhysicalHostExecBundle(to: "\(stateDir)/bin")

        if FleetBridgeRuntime.isGeminiAppInstalled(homeDirectory: home) {
            let geminiUsersRoot = "\(home)/.gemini/users"
            var geminiUserDirs = (try? fm.contentsOfDirectory(atPath: geminiUsersRoot)) ?? []
            if geminiUserDirs.isEmpty {
                geminiUserDirs = ["user1"]
            }
            for userName in geminiUserDirs {
                _ = stagePhysicalHostExecBundle(to: "\(geminiUsersRoot)/\(userName)/.local/bin")
            }
        }

        let mappings = [
            ("opl-desktop-mcp", "desktop-mcp.sh"),
            ("opl-agent-runner-mcp", "agent-runner-mcp.sh"),
            ("opl-remote-compute-mcp", "remote-compute-mcp.sh"),
            ("opl-fleet-mcp", "fleet-mcp.sh"),
            ("opl-host-exec", "opl-host-exec.sh"),
        ]
        for (linkName, scriptName) in mappings {
            let target = (linkName == "opl-host-exec" ? stagedHostExecTarget : nil)
                ?? "\(runtimeLocation.path)/bin/\(scriptName)"
            guard fm.isExecutableFile(atPath: target) else { continue }
            let linkPath = "\(binDir)/\(linkName)"
            if let existing = try? fm.destinationOfSymbolicLink(atPath: linkPath), existing == target {
                continue
            }
            let staged = "\(binDir)/.\(linkName).\(UUID().uuidString)"
            do {
                try fm.createSymbolicLink(atPath: staged, withDestinationPath: target)
                if rename(staged, linkPath) != 0 {
                    try? fm.removeItem(atPath: staged)
                    NSLog("Fleet Host could not repair MCP link: %@", linkPath)
                }
            } catch {
                NSLog("Fleet Host MCP link: %@", error.localizedDescription)
            }
        }
    }

    private func preferredMcpPath(symlinkName: String, scriptName: String) -> String {
        let linkPath = "\(NSHomeDirectory())/.local/bin/\(symlinkName)"
        if FileManager.default.isExecutableFile(atPath: linkPath) {
            return linkPath
        }
        return "\(runtimeLocation.path)/bin/\(scriptName)"
    }

    @objc private func copyDesktopMcpPath() {
        let path = preferredMcpPath(symlinkName: "opl-desktop-mcp", scriptName: "desktop-mcp.sh")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    @objc private func copyRunnerMcpPath() {
        let path = preferredMcpPath(symlinkName: "opl-agent-runner-mcp", scriptName: "agent-runner-mcp.sh")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    @objc private func copyRemoteComputeMcpPath() {
        let path = preferredMcpPath(symlinkName: "opl-remote-compute-mcp", scriptName: "remote-compute-mcp.sh")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    @objc private func copyFleetMcpPath() {
        let path = preferredMcpPath(symlinkName: "opl-fleet-mcp", scriptName: "fleet-mcp.sh")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    @objc private func copyHttpMcpUrl() {
        guard latestSnapshot.alive, let url = latestSnapshot.meta?.http_mcp_url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
    }

    private func restartForBridge() async {
        await withCheckedContinuation { completion in
            restartDaemonThen { completion.resume() }
        }
    }

    @objc private func restartDaemon() {
        restartDaemonThen {}
    }

    private func restartDaemonThen(_ completion: @escaping () -> Void) {
        guard !isRestarting else { completion(); return }
        isRestarting = true
        consecutiveCrashCount = 0
        lastStartError = nil
        stopHostedDaemon { [weak self] in
            defer { completion() }
            guard let self else { return }
            self.isRestarting = false
            self.startHostedDaemon()
        }
    }

    @objc private func stopDaemon() {
        guard !isRestarting else { return }
        isRestarting = true
        stopHostedDaemon { [weak self] in
            guard let self else { return }
            self.isRestarting = false
            self.refreshStatusAsync(checkFdaPrompt: false)
        }
    }

    @objc private func toggleLaunchAtLogin() {
        if #available(macOS 13.0, *) {
            do {
                switch SMAppService.mainApp.status {
                case .enabled:
                    try SMAppService.mainApp.unregister()
                case .requiresApproval:
                    SMAppService.openSystemSettingsLoginItems()
                default:
                    try SMAppService.mainApp.register()
                }
            } catch {
                SMAppService.openSystemSettingsLoginItems()
            }
            refreshStatusAsync(checkFdaPrompt: false)
        }
    }

    @objc private func openFullDiskAccessGuide() {
        promptForFullDiskAccess(interactive: true)
    }

    private func openFullDiskAccessSystemSettings() {
        popover.performClose(nil)
        let fdaUrl = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles")
            ?? URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
        NSWorkspace.shared.open(fdaUrl)
    }

    private func promptForFullDiskAccess(interactive: Bool) {
        let hostTitle = EmbeddedLifecycle.enabled ? "OPL Fleet Bridge" : "OPL Fleet Host"
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = latestSnapshot.fdaGranted
            ? "已获得完全磁盘访问权限"
            : "建议为 \(hostTitle) 授予「完全磁盘访问权限」"
        alert.informativeText = """
        \(hostTitle) 托管宿主机执行守护进程（opl-agent-daemon），其派生的 Codex / Claude Code / Antigravity / Remote Compute 等工具会自动继承磁盘权限，并受目录白名单（\(allowedRoots)）保护。

        请在「系统设置 → 隐私与安全性 → 完全磁盘访问权限」中添加本应用并开启开关，随后点击面板菜单中的「重启宿主守护服务」即可生效。
        """
        alert.addButton(withTitle: "打开完全磁盘访问设置")
        alert.addButton(withTitle: "在访达中显示 App")
        alert.addButton(withTitle: interactive ? "关闭" : "稍后再说")

        let fdaUrl = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles")
            ?? URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
        let resp = alert.runModal()
        if resp == .alertFirstButtonReturn {
            NSWorkspace.shared.open(fdaUrl)
        } else if resp == .alertSecondButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: Bundle.main.bundlePath)])
            NSWorkspace.shared.open(fdaUrl)
        }
    }

    @objc private func openLogs() {
        let logFile = "\(stateDir)/daemon.err.log"
        if FileManager.default.fileExists(atPath: logFile) {
            NSWorkspace.shared.open(URL(fileURLWithPath: logFile))
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: stateDir))
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

private struct PopoverContainerView: View {
    @ObservedObject var viewModel: BridgePopoverViewModel
    @ObservedObject var updater: AppUpdater
    let onSendAction: (FleetBridgeActionCommand) -> Void
    let onToggleCooperation: (Bool) -> Void
    let onSelectStripMode: (FleetBridgeStripMode) -> Void
    let onToggleNotifications: (Bool) -> Void
    let onRefresh: () -> Void
    let onOpenMatrix: () -> Void
    let onRestart: () -> Void
    let onStop: () -> Void
    let onOpenFda: () -> Void
    let onToggleLogin: () -> Void
    let onOpenLogs: () -> Void
    let onCopyPath: (String) -> Void
    let onSetAutoApprove: (Bool) -> Void
    let onOpenAccessibility: () -> Void
    let onProvisionMcp: (String) -> Void
    let onQuit: () -> Void

    var body: some View {
        FleetBridgeUnifiedPopover(
            state: viewModel.bridgeState,
            selectedTab: $viewModel.selectedTab,
            updater: updater,
            appName: "OPL Fleet Host",
            notificationsEnabled: viewModel.notificationsEnabled,
            onSendAction: onSendAction,
            onToggleCooperation: onToggleCooperation,
            onSelectStripMode: onSelectStripMode,
            onToggleNotifications: onToggleNotifications,
            onRefresh: onRefresh,
            onQuit: onQuit
        ) {
            HostExtraDiagnosticsView(
                viewModel: viewModel,
                snapshot: viewModel.snapshot,
                isRestarting: false,
                onOpenMatrix: onOpenMatrix,
                onRestart: onRestart,
                onStop: onStop,
                onOpenFda: onOpenFda,
                onToggleLogin: onToggleLogin,
                onOpenLogs: onOpenLogs,
                onCopyPaths: onCopyPath,
                onSetAutoApprove: onSetAutoApprove,
                onOpenAccessibility: onOpenAccessibility,
                onProvisionMcp: onProvisionMcp
            )
        }
    }
}
