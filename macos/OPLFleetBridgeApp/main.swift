import AppKit
import Darwin
import BridgePanels
import OPLMacMenuBarKit
import SwiftUI

@MainActor
final class BridgeApp: NSObject, NSApplicationDelegate, ObservableObject {
    let bus = FleetBridgeBus()
    let updater = OPLAppUpdater()
    @Published var selectedTab: FleetBridgeTab = .fuel
    @Published private(set) var state = FleetBridgeElection.evaluate(selfSlot: .bridge, slots: [:])
    @Published private(set) var pluginStatus: [FleetBridgePluginID: String] = [:]
    @Published private(set) var actionError: String?
    @Published var notificationsEnabled = FleetBridgeNotificationRouter.shared.notificationsEnabled

    private let popover = NSPopover()
    private var statusItem: NSStatusItem?
    private var pendingURLTab: FleetBridgeTab?
    private var pendingOpenMatrix = false
    private var timer: Timer?
    private var signalSource: DispatchSourceSignal?
    private var directoryWatcher: FleetBridgeDirectoryWatcher?
    private var helpers: [FleetBridgePluginID: Process] = [:]
    private var retryAfter: [FleetBridgePluginID: Date] = [:]
    private var helperErrors: [FleetBridgePluginID: String] = [:]
    private var pendingLegacyExit: Set<pid_t> = []
    private var checkedLegacyLinkService = false
    private var gatewayWindow: Process?
    private var identityWrite: Process?
    private var isQuitting = false
    private let stateDir = ProcessInfo.processInfo.environment["OPL_BRIDGE_STATE_DIR"] ?? "/tmp/opl-gemini-companion"
    private let contents = Bundle.main.bundleURL.appendingPathComponent("Contents")
    private var resources: URL { contents.appendingPathComponent("Resources") }
    private var companion: URL { resources.appendingPathComponent("companion") }
    private var bundledNode: URL? {
        let fm = FileManager.default
        let bundled = contents.appendingPathComponent("Helpers/node")
        if fm.isExecutableFile(atPath: bundled.path) { return bundled }

        let home = fm.homeDirectoryForCurrentUser
        let managedPaths = [
            "Library/Application Support/OPL/runtime/current/node/bin/node",
            "Library/Application Support/opl-studio/runtime/current/node/bin/node",
        ].map { home.appendingPathComponent($0).path }
        let preferredPaths = [ProcessInfo.processInfo.environment["OPL_FLEET_BRIDGE_NODE_BIN"]]
            .compactMap { $0 } + managedPaths
        if let preferred = preferredPaths.first(where: { fm.isExecutableFile(atPath: $0) }) {
            return URL(fileURLWithPath: preferred)
        }

        let toolchain = home.appendingPathComponent(".opl/toolchain", isDirectory: true)
        let versions = (try? fm.contentsOfDirectory(atPath: toolchain.path)) ?? []
        let installedPaths = versions.filter { $0.hasPrefix("node-v") }
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            .map { toolchain.appendingPathComponent($0).appendingPathComponent("bin/node").path }
        let candidates = installedPaths + ["/opt/homebrew/bin/node", "/usr/local/bin/node"]
        return candidates.first(where: { fm.isExecutableFile(atPath: $0) }).map { URL(fileURLWithPath: $0) }
    }
    private var gatewayExecutable: URL {
        contents.appendingPathComponent("Helpers/OPL Gateway Companion.app/Contents/MacOS/CodexModelManager")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        ProcessInfo.processInfo.disableAutomaticTermination("OPL Fleet Bridge")
        signalSource = EmbeddedLifecycle.terminateApplicationOnSignal()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.setAccessibilityLabel("OPL Fleet Bridge")
        statusItem = item
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = OPLPopoverSizingHostingController(rootView: BridgeView(app: self), popover: popover)
        updater.onStateChange = { [weak self] in self?.updateStatusItem() }

        publishHeartbeat()
        cleanupResidualHelpers()
        directoryWatcher = FleetBridgeDirectoryWatcher(bus: bus) { [weak self] in
            guard let self else { return }
            self.reconcile(self.bus.readPreferences())
        }
        retireLegacyPanels()
        repairLegacyCodexSyncService()
        tick()
        if let pendingURLTab {
            openTab(pendingURLTab)
            self.pendingURLTab = nil
        }
        if pendingOpenMatrix {
            pendingOpenMatrix = false
            openMatrixViewport()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.scheme?.lowercased() == "opl-fleet-bridge", url.host?.lowercased() == "matrix" {
                if statusItem == nil {
                    pendingOpenMatrix = true
                } else {
                    openMatrixViewport()
                }
                continue
            }
            let tab: FleetBridgeTab?
            switch (url.scheme?.lowercased(), url.host?.lowercased()) {
            case ("opl-fleet-bridge", let host): tab = host.flatMap(FleetBridgeTab.init(rawValue:))
            case ("opllink-menubar", "show"): tab = .link
            default: tab = nil
            }
            guard let tab else { continue }
            if statusItem == nil {
                pendingURLTab = tab
            } else {
                openTab(tab)
            }
        }
    }

    private func retireLegacyPanels() {
        guard Bundle.main.bundleURL.path == "/Applications/OPL Fleet Bridge.app" else { return }
        for id in ["io.github.gaofeng21cn.opl-fleet-agent", "io.github.gaofeng21cn.opl-fleet-link",
                   "com.onepersonlab.codex-model-manager"] {
            for application in NSRunningApplication.runningApplications(withBundleIdentifier: id) {
                guard let url = application.bundleURL, !url.path.hasPrefix(contents.path + "/"),
                      application.executableURL?.lastPathComponent != "OPLFleetBridgeMigrator" else { continue }
                if application.terminate() { pendingLegacyExit.insert(application.processIdentifier) }
            }
        }
    }

    private func retireLegacyLinkService() -> Bool {
        guard Bundle.main.bundleURL.path == "/Applications/OPL Fleet Bridge.app" else { return true }
        let label = "com.onepersonlab.link-host"
        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
        guard let data = try? Data(contentsOf: plist),
              let config = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let args = config["ProgramArguments"] as? [String],
              args.prefix(2).contains(where: { $0.hasPrefix("/Applications/OPL Fleet Link.app/Contents/") })
        else { return true }
        let process = makeProcess(URL(fileURLWithPath: "/bin/launchctl"), ["bootout", "gui/\(getuid())", plist.path], embedded: false)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            let backup = plist.deletingPathExtension().appendingPathExtension("plist.opl-fleet-bridge-disabled")
            if !FileManager.default.fileExists(atPath: backup.path) {
                try FileManager.default.moveItem(at: plist, to: backup)
            }
            return true
        } catch {
            helperErrors[.fleetLink] = "旧版远控服务切换失败 · \(error.localizedDescription)"
            retryAfter[.fleetLink] = Date().addingTimeInterval(10)
            return false
        }
    }

    private func repairLegacyCodexSyncService() {
        guard Bundle.main.bundleURL.path == "/Applications/OPL Fleet Bridge.app" else { return }
        let helperURL = contents.appendingPathComponent("Helpers/OPL Gateway Companion.app/Contents/MacOS/CodexModelSync")
        guard FileManager.default.isExecutableFile(atPath: helperURL.path) else { return }
        let uid = getuid()
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let plistURL = fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/LaunchAgents/com.onepersonlab.codex-model-manager.sync.plist")
            guard fm.fileExists(atPath: plistURL.path),
                  let data = try? Data(contentsOf: plistURL),
                  var plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  var programArgs = plist["ProgramArguments"] as? [String],
                  let recordedPath = programArgs.first,
                  !recordedPath.isEmpty,
                  recordedPath != helperURL.path,
                  !fm.isExecutableFile(atPath: recordedPath)
            else { return }

            programArgs[0] = helperURL.path
            plist["ProgramArguments"] = programArgs
            do {
                let updated = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                let target = "gui/\(uid)"
                let bootout = Process()
                bootout.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                bootout.arguments = ["bootout", target, plistURL.path]
                bootout.standardOutput = FileHandle.nullDevice
                bootout.standardError = FileHandle.nullDevice
                try? bootout.run()
                bootout.waitUntilExit()

                try updated.write(to: plistURL, options: .atomic)

                let bootstrap = Process()
                bootstrap.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                bootstrap.arguments = ["bootstrap", target, plistURL.path]
                bootstrap.standardOutput = FileHandle.nullDevice
                let errPipe = Pipe()
                bootstrap.standardError = errPipe
                try bootstrap.run()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                bootstrap.waitUntilExit()
                if bootstrap.terminationStatus != 0 {
                    let detail = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    NSLog("Fleet Bridge codex sync plist repair bootstrap failed (%d): %@", bootstrap.terminationStatus, detail)
                }
            } catch {
                NSLog("Fleet Bridge codex sync plist repair failed: %@", error.localizedDescription)
            }
        }
    }

    private func publishHeartbeat() {
        do {
            try bus.publishSlot(FleetBridgeSlotEnvelope(slotId: .bridge, appName: "OPL Fleet Bridge"))
        } catch {
            NSLog("Fleet Bridge slot: %@", error.localizedDescription)
        }
    }

    private func tick() {
        publishHeartbeat()
        reconcile(bus.readPreferences())
        for command in bus.drainActions(for: .bridge) { send(command) }
        if !hasLegacyHost, state.enabledPlugins.contains(.fleetHost) {
            for command in bus.drainActions(for: .host) { send(command) }
        }
    }

    private var hasLegacyHost: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "io.github.gaofeng21cn.opl-fleet-host")
            .filter { !$0.isTerminated && $0.executableURL?.lastPathComponent != "OPLFleetBridgeMigrator" }.isEmpty
    }

    private func daemonIsAlive() -> Bool {
        struct Metadata: Decodable { let pid: Int32 }
        let url = URL(fileURLWithPath: stateDir).appendingPathComponent("daemon.json")
        guard let data = try? Data(contentsOf: url),
              let meta = try? JSONDecoder().decode(Metadata.self, from: data) else { return false }
        return FleetBridgeBus.isProcessAlive(meta.pid)
    }

    fileprivate func hasFullDiskAccess() -> Bool {
        let fd = open("\(NSHomeDirectory())/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    func reconcile(_ preferences: FleetBridgePreferences) {
        let slots = bus.readActiveSlots()
        pendingLegacyExit = pendingLegacyExit.filter { FleetBridgeBus.isProcessAlive($0) }
        var summaries: [FleetBridgePluginID: String] = [:]
        let legacyHost = hasLegacyHost
        for plugin in FleetBridgePluginID.allCases {
            if !preferences.isPluginEnabled(plugin) {
                stop(plugin)
                continue
            }
            let managedHostPid = helpers[.fleetHost]?.processIdentifier
            if plugin == .fleetHost,
               FleetBridgeElection.shouldYieldHostPlugin(
                   legacyHostRunning: legacyHost,
                   activeHostSlot: slots[.host],
                   managedHostPid: managedHostPid
               )
            {
                stop(.fleetHost)
                helperErrors[.fleetHost] = nil
                if slots[.host]?.host?.daemonAlive == true {
                    summaries[plugin] = hasFullDiskAccess() ? "正在复用运行中的守护进程" : "沿用现有守护进程的完全磁盘访问权限"
                } else {
                    summaries[plugin] = "正在等待现有宿主上报"
                }
                continue
            }
            if helpers[plugin] == nil,
               let activeSlot = slots[slot(for: plugin)],
               activeSlot.pid > 0,
               FleetBridgeBus.isProcessAlive(activeSlot.pid)
            {
                helperErrors[plugin] = nil
                summaries[plugin] = plugin == .fleetLink && activeSlot.link?.lastError != nil
                    ? "远控连接待恢复"
                    : "运行中"
                continue
            }
            if !pendingLegacyExit.isEmpty, plugin != .fleetHost {
                summaries[plugin] = "正在等待旧版退出"
                continue
            }
            if helpers[plugin] == nil, (retryAfter[plugin] ?? .distantPast) <= Date() {
                if plugin == .fleetLink && !checkedLegacyLinkService {
                    checkedLegacyLinkService = retireLegacyLinkService()
                }
                if plugin != .fleetLink || checkedLegacyLinkService { start(plugin) }
            }
            if let slot = slots[slot(for: plugin)], slot.pid == helpers[plugin]?.processIdentifier {
                helperErrors[plugin] = nil
                summaries[plugin] = plugin == .fleetLink && slot.link?.lastError != nil ? "远控连接待恢复" : "运行中"
            } else if let issue = helperErrors[plugin] {
                summaries[plugin] = issue
            } else if plugin == .fleetHost && daemonIsAlive() {
                summaries[plugin] = "守护进程在线"
            } else {
                summaries[plugin] = "正在启动"
            }
        }
        if summaries != pluginStatus { pluginStatus = summaries }
        let projected = FleetBridgeElection.evaluate(selfSlot: .bridge, preferences: preferences, slots: slots)
        if state != projected { state = projected }
        updateStatusItem()
    }

    private func slot(for plugin: FleetBridgePluginID) -> FleetBridgeSlotID {
        switch plugin {
        case .pulseFuel: .agent
        case .fleetLink: .link
        case .gateway: .gateway
        case .fleetHost: .host
        }
    }

    private func makeProcess(_ executable: URL, _ arguments: [String], embedded: Bool = true) -> Process {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        let userHome = NSHomeDirectory()
        env["PATH"] = "\(userHome)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\(env["PATH"] ?? "")"
        if embedded {
            env["OPL_FLEET_BRIDGE_EMBEDDED"] = "1"
            env["OPL_FLEET_BRIDGE_PARENT_PID"] = "\(getpid())"
            env["OPL_LINK_HOST_CLI"] = resources.appendingPathComponent("link-host/dist/cli.js").path
            env["OPL_BRIDGE_REPO_DIR"] = companion.path
            let nodePath = bundledNode?.path
            env["OPL_LINK_NODE_BIN"] = nodePath
            env["OPL_FLEET_BRIDGE_NODE_BIN"] = nodePath
        }
        process.environment = env
        return process
    }

    private func start(_ plugin: FleetBridgePluginID) {
        let executable: URL
        let args: [String]
        switch plugin {
        case .pulseFuel:
            executable = contents.appendingPathComponent("Helpers/OPLPulseFuelPlugin")
            args = []
        case .fleetLink:
            executable = contents.appendingPathComponent("Helpers/OPLFleetLinkPlugin")
            args = []
        case .gateway:
            executable = gatewayExecutable
            args = ["--bridge-worker"]
        case .fleetHost:
            executable = contents.appendingPathComponent("Helpers/OPLFleetHostPlugin")
            args = []
        }
        let process = makeProcess(executable, args)
        process.terminationHandler = { [weak self] child in
            let status = child.terminationStatus
            Task { @MainActor [weak self] in
                self?.helperExited(plugin, process: child, status: status)
            }
        }
        do {
            try process.run()
            helpers[plugin] = process
            helperErrors[plugin] = nil
        } catch {
            helperErrors[plugin] = "启动失败 · \(error.localizedDescription)"
            retryAfter[plugin] = Date().addingTimeInterval(10)
        }
    }

    private func helperExited(_ plugin: FleetBridgePluginID, process: Process, status: Int32) {
        guard helpers[plugin] === process else { return }
        helpers[plugin] = nil
        removeOwnedSlot(plugin, pid: process.processIdentifier)
        if !isQuitting && bus.readPreferences().isPluginEnabled(plugin) {
            retryAfter[plugin] = Date().addingTimeInterval(2)
            helperErrors[plugin] = "进程已退出（\(status)），正在重试"
        }
    }

    private func removeOwnedSlot(_ plugin: FleetBridgePluginID, pid: Int32) {
        let slotID = slot(for: plugin)
        let slots = bus.readActiveSlots(pidChecker: { _ in true })
        if slots[slotID]?.pid == pid { bus.removeSlot(slotID) }
    }

    private func stop(_ plugin: FleetBridgePluginID) {
        if let process = helpers[plugin], process.isRunning { process.terminate() }
        if plugin == .gateway, let gatewayWindow, gatewayWindow.isRunning { gatewayWindow.terminate() }
        retryAfter[plugin] = nil
    }

    func selectStripMode(_ mode: FleetBridgeStripMode) {
        var preferences = bus.readPreferences()
        preferences.stripMode = mode
        do {
            try bus.writePreferences(preferences)
            reconcile(preferences)
        } catch {
            actionError = error.localizedDescription
        }
    }

    func setNotifications(_ enabled: Bool) {
        FleetBridgeNotificationRouter.shared.notificationsEnabled = enabled
        notificationsEnabled = enabled
        if enabled { FleetBridgeNotificationRouter.shared.requestAuthorizationIfNeeded() }
    }

    func send(_ command: FleetBridgeActionCommand) {
        actionError = nil
        if command.action == "open_bridge_popover" {
            if let raw = command.arguments["tab"], let tab = FleetBridgeTab(rawValue: raw) {
                openTab(tab)
            } else {
                openPopover()
            }
            return
        }
        if command.targetSlot == .host {
            guard state.enabledPlugins.contains(.fleetHost) else { return }
            handleHostAction(command)
            return
        }
        if command.targetSlot == .gateway {
            guard state.enabledPlugins.contains(.gateway) else { return }
            if command.action == "open_gateway_window" {
                if let gatewayWindow, gatewayWindow.isRunning {
                    NSRunningApplication(processIdentifier: gatewayWindow.processIdentifier)?.activate()
                } else {
                    gatewayWindow = launch(gatewayExecutable, [])
                }
                return
            }
        }
        if command.targetSlot == .link && !state.enabledPlugins.contains(.fleetLink) { return }
        if command.targetSlot == .agent && !state.enabledPlugins.contains(.pulseFuel) { return }
        do { try bus.enqueueAction(command) }
        catch { actionError = error.localizedDescription }
    }

    private func handleHostAction(_ command: FleetBridgeActionCommand) {
        switch command.action {
        case "open_matrix_wall":
            openMatrixViewport()
        case "restart_daemon":
            stop(.fleetHost)
            retryAfter[.fleetHost] = Date()
            reconcile(bus.readPreferences())
        case "open_daemon_logs":
            let log = URL(fileURLWithPath: stateDir).appendingPathComponent("daemon.err.log")
            NSWorkspace.shared.open(FileManager.default.fileExists(atPath: log.path)
                ? log : URL(fileURLWithPath: stateDir, isDirectory: true))
        case "copy_http_mcp_url":
            copyHttpMcpURL()
        case "open_fda_settings":
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                NSWorkspace.shared.open(url)
            }
        case "open_flow_dashboard":
            for path in ["/Applications/One Person Lab.app", "/Applications/One Person Lab Nightly.app"] {
                if FileManager.default.fileExists(atPath: path) {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                    return
                }
            }
            actionError = "未找到 One Person Lab.app"
        case "wake_node", "sleep_node":
            guard let nodeID = command.arguments["node_id"], FleetBridgeNodeItem.isValidNodeId(nodeID) else { return }
            let cli = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/bin/opl-fleet")
            let wake = command.action == "wake_node"
            let args = ["power", wake ? "wake" : "sleep", nodeID] + (wake ? ["--wait", "0"] : []) + ["--json"]
            runHostCommand(cli, args)
            scheduleImmediateBridgeProbe(delays: wake ? [3.0, 8.0, 16.0] : [2.5, 6.5])
        case "update_node_identity":
            guard identityWrite?.isRunning != true else {
                actionError = "正在保存另一项节点修改"
                return
            }
            guard let old = command.arguments["node_id"], let new = command.arguments["new_node_id"],
                  FleetBridgeNodeItem.isValidNodeId(new),
                  let name = command.arguments["display_name"], !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return }
            guard let node = bundledNode else {
                actionError = "找不到 Node.js，请安装 OPL 受管 Node"
                return
            }
            identityWrite = runHostCommand(node, [
                companion.appendingPathComponent("bin/bridge-node-identity.ts").path, old, new, name, stateDir,
            ])
        default:
            break
        }
    }

    private func openMatrixViewport() {
        if popover.isShown {
            popover.performClose(nil)
        }
        struct DaemonMetadata: Decodable { let http_mcp_url: String? }
        let metadataURL = URL(fileURLWithPath: stateDir).appendingPathComponent("daemon.json")
        let metadata = (try? Data(contentsOf: metadataURL)).flatMap {
            try? JSONDecoder().decode(DaemonMetadata.self, from: $0)
        }
        let port = metadata?.http_mcp_url.flatMap { URLComponents(string: $0)?.port } ?? 38_475
        let tokenPaths = [
            URL(fileURLWithPath: stateDir).appendingPathComponent("matrix-view.token"),
            URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/state/opl-fleet/host/matrix-view.token"),
        ]
        let token = tokenPaths.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { $0.count >= 24 }
        guard let token, var components = URLComponents(string: "http://127.0.0.1:\(port)/matrix") else {
            actionError = "未找到有效的算力矩阵访问令牌"
            return
        }
        components.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = components.url else { return }
        MatrixViewportWindowController.shared.show(url: url)
    }

    private func copyHttpMcpURL() {
        struct DaemonMetadata: Decodable { let http_mcp_url: String? }
        let url = URL(fileURLWithPath: stateDir).appendingPathComponent("daemon.json")
        guard let data = try? Data(contentsOf: url),
              let metadata = try? JSONDecoder().decode(DaemonMetadata.self, from: data),
              let endpoint = metadata.http_mcp_url, !endpoint.isEmpty else {
            actionError = "常驻 HTTP MCP 地址当前不可用"
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(endpoint, forType: .string)
    }

    private func cleanupResidualHelpers() {
        guard let result = EmbeddedLifecycle.captureProcessOutput(
            URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-axo", "pid=,ppid=,command="]
        ) else { return }
        let text = result.stdout
        let helperNames: Set<String> = ["OPLPulseFuelPlugin", "OPLFleetLinkPlugin", "OPLFleetHostPlugin"]
        let activeSlotPIDs = Set(bus.readActiveSlots().values.map(\.pid))
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard fields.count == 3, let pid = Int32(fields[0]), let parent = Int32(fields[1]),
                  pid != getpid(), parent != getpid() else { continue }
            let command = String(fields[2])
            let isKnownHelper = helperNames.contains { command.contains($0) }
            let isGatewayWorker = command.contains("CodexModelManager") && command.contains("--bridge-worker")
            if activeSlotPIDs.contains(pid) { continue }
            guard isKnownHelper || isGatewayWorker else { continue }
            _ = kill(pid, SIGTERM)
        }
    }

    @discardableResult
    private func runHostCommand(_ executable: URL, _ arguments: [String]) -> Process? {
        let process = makeProcess(executable, arguments)
        let errorPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe
        process.terminationHandler = { [weak self] child in
            let status = child.terminationStatus
            let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
            Task { @MainActor [weak self] in
                guard status != 0 else { return }
                self?.actionError = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? "舰队操作失败（\(status)）"
            }
        }
        do {
            try process.run()
            return process
        } catch {
            actionError = error.localizedDescription
            return nil
        }
    }

    private func scheduleImmediateBridgeProbe(delays: [Double]) {
        guard let nodeExe = bundledNode else { return }
        let companionDir = companion
        let bridgeStateDir = stateDir
        Task { @MainActor [weak self] in
            var prev = 0.0
            for target in delays {
                let delta = max(0.1, target - prev)
                prev = target
                try? await Task.sleep(nanoseconds: UInt64(delta * 1_000_000_000))
                guard let self, FileManager.default.isExecutableFile(atPath: nodeExe.path) else { continue }
                let script = "import { probeFleetNodesForBridge } from './src/remote-compute.ts'; await probeFleetNodesForBridge(process.env.OPL_BRIDGE_STATE_DIR);"
                let proc = self.makeProcess(nodeExe, ["--input-type=module", "-e", script])
                proc.currentDirectoryURL = companionDir
                var env = proc.environment ?? [:]
                env["OPL_BRIDGE_STATE_DIR"] = bridgeStateDir
                proc.environment = env
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                try? proc.run()
            }
        }
    }

    private func launch(_ executable: URL, _ arguments: [String]) -> Process? {
        let process = makeProcess(executable, arguments)
        do {
            try process.run()
            return process
        } catch {
            actionError = error.localizedDescription
            return nil
        }
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        if let image = NSImage(systemSymbolName: state.statusSymbolName, accessibilityDescription: "OPL Fleet Bridge") {
            image.isTemplate = true
            button.image = OPLMenuBarUpdateBadge.badgedImage(base: image, hasUpdate: updater.hasAvailableUpdate)
        }
        button.title = state.stripText.isEmpty ? "" : " \(state.stripText)"
        button.imagePosition = state.stripText.isEmpty ? .imageOnly : .imageLeading
        button.toolTip = updater.tooltip(base: "OPL Fleet Bridge")
    }

    @objc private func togglePopover() {
        if let event = NSApp.currentEvent,
           event.type == .rightMouseUp || event.modifierFlags.contains(.control)
        {
            showStatusContextMenu()
            return
        }
        if popover.isShown { popover.performClose(nil) } else { openPopover() }
    }

    private func showStatusContextMenu() {
        let menu = NSMenu()
        addMenuItem("打开舰桥总控面板", action: #selector(openPopoverFromMenu), to: menu)
        addMenuItem("打开算力矩阵视窗（Matrix）", action: #selector(openMatrixFromMenu), key: "m", to: menu)
        menu.items.last?.isEnabled = daemonIsAlive()
        addMenuItem("插件管理中心…", action: #selector(openPluginCenterFromMenu), to: menu)
        menu.addItem(.separator())
        addMenuItem("重启宿主守护服务", action: #selector(restartHostFromMenu), key: "r", to: menu)
        addMenuItem("查看守护进程日志", action: #selector(openLogsFromMenu), key: "l", to: menu)
        addMenuItem("检查更新…", action: #selector(checkForUpdatesFromMenu), key: "u", to: menu)
        menu.addItem(.separator())
        addMenuItem("退出 OPL Fleet Bridge", action: #selector(quitFromMenu), key: "q", to: menu)
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil
    }

    private func addMenuItem(_ title: String, action: Selector, key: String = "", to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        menu.addItem(item)
    }

    @objc private func openPopoverFromMenu() { openPopover() }
    @objc private func openMatrixFromMenu() { handleHostAction(FleetBridgeActionCommand(targetSlot: .host, action: "open_matrix_wall")) }
    @objc private func restartHostFromMenu() { handleHostAction(FleetBridgeActionCommand(targetSlot: .host, action: "restart_daemon")) }
    @objc private func openLogsFromMenu() { handleHostAction(FleetBridgeActionCommand(targetSlot: .host, action: "open_daemon_logs")) }
    @objc private func checkForUpdatesFromMenu() { updater.checkForUpdates() }
    @objc private func quitFromMenu() { NSApp.terminate(nil) }
    @objc private func openPluginCenterFromMenu() {
        selectedTab = .fuel
        openPopover()
        NotificationCenter.default.post(name: .fleetBridgeOpenPluginCenter, object: nil)
    }

    private func openTab(_ tab: FleetBridgeTab) {
        selectedTab = tab
        openPopover()
        let event: Notification.Name = state.availableTabs.contains(tab)
            ? .fleetBridgeOpenTab : .fleetBridgeOpenPluginCenter
        NotificationCenter.default.post(name: event, object: nil)
    }

    private func openPopover() {
        guard !popover.isShown, let button = statusItem?.button else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openPopover()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        isQuitting = true
        MatrixViewportWindowController.shared.closeIfOpen()
        timer?.invalidate()
        for plugin in FleetBridgePluginID.allCases where plugin != .fleetHost { stop(plugin) }
        let until = Date().addingTimeInterval(5)
        while helpers.filter({ $0.key != .fleetHost }).values.contains(where: \.isRunning) && Date() < until {
            usleep(20_000)
        }
        for (plugin, process) in helpers where plugin != .fleetHost {
            removeOwnedSlot(plugin, pid: process.processIdentifier)
        }
        bus.removeSlot(.bridge)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

struct BridgeView: View {
    @ObservedObject var app: BridgeApp

    var body: some View {
        VStack(spacing: 0) {
            FleetBridgeUnifiedPopover(
                state: app.state,
                selectedTab: $app.selectedTab,
                updater: app.updater,
                appName: "OPL Fleet Bridge",
                notificationsEnabled: app.notificationsEnabled,
                onSendAction: app.send,
                onToggleCooperation: { _ in },
                onSelectStripMode: app.selectStripMode,
                onToggleNotifications: app.setNotifications,
                onRefresh: { app.reconcile(app.bus.readPreferences()) },
                onQuit: { NSApp.terminate(nil) },
                preferencesBus: app.bus,
                pluginStatus: app.pluginStatus,
                onPluginsChanged: app.reconcile
            ) {
                VStack(alignment: .leading, spacing: 5) {
                    Button("打开算力矩阵视窗（Matrix）") {
                        app.send(FleetBridgeActionCommand(targetSlot: .host, action: "open_matrix_wall"))
                    }
                    .disabled(app.state.hostPayload?.daemonAlive != true)
                    Button("重启宿主守护服务") {
                        app.send(FleetBridgeActionCommand(targetSlot: .host, action: "restart_daemon"))
                    }
                    if app.state.enabledPlugins.contains(.fleetHost) {
                        let hasAccess = app.hasFullDiskAccess()
                        HStack(spacing: 6) {
                            Text("完全磁盘访问权限")
                            Text(hasAccess ? "已授权" : "未授权")
                                .foregroundStyle(hasAccess ? Color.teal : Color.orange)
                            if !hasAccess {
                                Button("前往设置") {
                                    app.send(FleetBridgeActionCommand(targetSlot: .host, action: "open_fda_settings"))
                                }
                            }
                        }
                    }
                    Button("复制常驻 HTTP MCP 地址") {
                        app.send(FleetBridgeActionCommand(targetSlot: .host, action: "copy_http_mcp_url"))
                    }
                    .disabled(app.state.hostPayload?.daemonAlive != true)
                    Button("查看守护进程日志") {
                        app.send(FleetBridgeActionCommand(targetSlot: .host, action: "open_daemon_logs"))
                    }
                }
                .font(.caption)
            }
            if let error = app.actionError {
                OPLMenuBarErrorBanner(message: error, tint: .red)
            }
        }
    }
}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    let delegate = BridgeApp()
    application.delegate = delegate
    withExtendedLifetime(delegate) { application.run() }
}
