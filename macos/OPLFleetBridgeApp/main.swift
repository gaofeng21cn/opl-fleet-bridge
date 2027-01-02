import AppKit
import ApplicationServices
import CoreGraphics
import Security
import ServiceManagement
import Darwin
import BridgePanels
import CodexModelManager
import GeminiCompanion
import OPLFleetAgent
import OPLFleetLinkMenuBar
import OPLMacMenuBarKit
import SwiftUI

@MainActor
final class BridgeApp: NSObject, NSApplicationDelegate, NSPopoverDelegate, ObservableObject {
    let bus = FleetBridgeBus()
    let updater = OPLAppUpdater()
    @Published var selectedTab: FleetBridgeTab = .fuel
    @Published private(set) var state = FleetBridgeElection.evaluate(selfSlot: .bridge, slots: [:])
    @Published private(set) var pluginStatus: [FleetBridgePluginID: String] = [:]
    let servicePlugins = ServicePluginManager()
    @Published private(set) var actionError: String?
    @Published private(set) var actionMessage: String?
    @Published private(set) var popoverHeightLimit: CGFloat = FleetBridgeUnifiedPopover<EmptyView>.computePopoverHeightLimit()
    @Published private(set) var autoApproveEnabled = true
    @Published private(set) var mcpPolicy = "unattended"
    @Published private(set) var geminiMcpPreset = "default"
    @Published private(set) var axTrusted = false
    @Published private(set) var screenRecordingGranted = CGPreflightScreenCaptureAccess()
    @Published private(set) var fdaGranted = FleetBridgeRuntime.hasFullDiskAccess()
    @Published private(set) var approvedCount = 0
    @Published private(set) var launchAtLogin = false
    @Published private(set) var provisioningMcp = false
    @Published private(set) var isManualRefreshing = false
    @Published var notificationsEnabled = FleetBridgeNotificationRouter.shared.notificationsEnabled

    private let autoApprover = GeminiAutoApprover()
    private let geminiDispatcher = GeminiTaskDispatcher()
    private let powerManager = FleetBridgePowerManager()
    private let pulseFuelController = PulseFuelEmbeddedController()
    private let fleetLinkController = FleetLinkEmbeddedController()
    private let fleetHostController = FleetHostEmbeddedController()
    private let gatewayController = GatewayEmbeddedController()
    private var autoApproverRunning = false
    private let popover = NSPopover()
    private var statusItem: NSStatusItem?
    private var pendingURLTab: FleetBridgeTab?
    private var pendingOpenMatrix = false
    private var pendingOpenConsoleTab: FleetGPUConsoleTab??
    private var pendingMatrixURLs: [URL] = []
    private var timer: Timer?
    private var signalSource: DispatchSourceSignal?
    private var directoryWatcher: FleetBridgeDirectoryWatcher?
    private var pendingLegacyExit: Set<pid_t> = []
    private var checkedLegacyLinkService = false
    private var retiringLegacyLinkService = false
    private var legacyLinkRetryAfter: Date?
    private var legacyLinkError: String?
    private var identityWriteInProgress = false
    private var bridgeDelivery: Task<Void, Never>?
    private var hostWork: Task<Void, Never>?
    private var provisioningWork: Task<Void, Never>?
    private var restartWork: Task<Void, Never>?
    private var manualRefreshTask: Task<Void, Never>?
    private var actionMessageDismissTask: Task<Void, Never>?
    private var isQuitting = false
    private var pendingDaemonRestart = false
    private var restartingDaemonPID: pid_t?
    private var observedFdaGranted: Bool?
    private var initialNotificationSeedDone = false
    private var seenNotificationIds = BoundedDeduplicationSet<String>(capacity: 256)
    private var lastHeartbeatPublishedAt: Date = .distantPast
    private var lastHostSettingsProbedAt: Date = .distantPast
    private var lastDiskBuildProbedAt: Date = .distantPast
    private var lastNotificationFileMtime: Date?
    private var retiredDormantLegacyBundles = false
    private lazy var selfGuardian = FleetBridgeSelfGuardian(bus: bus)
    private var lifecycleEpoch: UInt64 = 0
    private var selfRelaunchInFlight = false
    private var hotUpgradeRelaunchLockFd: Int32 = -1
    private var diskBuildProbeInFlight = false
    private let stateDir = ProcessInfo.processInfo.environment["OPL_BRIDGE_STATE_DIR"] ?? "/tmp/opl-gemini-companion"
    private let contents = Bundle.main.bundleURL.appendingPathComponent("Contents")
    private var resources: URL { contents.appendingPathComponent("Resources") }
    private var companion: URL { resources.appendingPathComponent("companion") }

    private var bundledNode: URL? {
        let fm = FileManager.default
        let bundled = contents.appendingPathComponent("Helpers/node")
        if fm.isExecutableFile(atPath: bundled.path) { return bundled }
        let home = NSHomeDirectory()
        let nvmBase = "\(home)/.nvm/versions/node"
        let nvmCandidates = ((try? fm.contentsOfDirectory(atPath: nvmBase)) ?? [])
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            .map { "\(nvmBase)/\($0)/bin/node" }
        let candidates = [ProcessInfo.processInfo.environment["OPL_FLEET_BRIDGE_NODE_BIN"]].compactMap { $0 }
            + FleetBridgeRuntime.managedNodePaths(home: home)
            + ["/opt/homebrew/opt/node@24/bin/node", "/opt/homebrew/bin/node", "/usr/local/bin/node", "\(home)/.volta/bin/node"]
            + nvmCandidates
        return candidates.first(where: { fm.isExecutableFile(atPath: $0) }).map(URL.init(fileURLWithPath:))
    }

    private var bundledCrossDeskHost: URL? {
        let bundled = contents.appendingPathComponent("Helpers/opl-crossdesk-host")
        return FileManager.default.isExecutableFile(atPath: bundled.path) ? bundled : nil
    }

    @available(macOS, deprecated: 10.10)
    private static func disableKeychainUserInteraction() {
        _ = SecKeychainSetUserInteractionAllowed(false)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        Self.disableKeychainUserInteraction()
        NSApp.setActivationPolicy(.accessory)
        ProcessInfo.processInfo.disableAutomaticTermination("OPL Fleet Bridge")
        signalSource = EmbeddedLifecycle.terminateApplicationOnSignal()
        powerManager.start()
        autoApprover.onStateChange = { [weak self] in self?.syncAutoApproverPublishedState() }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.setAccessibilityLabel("OPL Fleet Bridge")
        statusItem = item
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = OPLPopoverSizingHostingController(rootView: BridgeView(app: self), popover: popover)
        updater.onStateChange = { [weak self] in self?.updateStatusItem() }

        let bundlePath = Bundle.main.bundleURL.path
        if Bundle.main.bundleURL.pathExtension == "app" {
            let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            let bld = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
            lifecycleEpoch = (try? selfGuardian.beginActiveSession(pid: getpid(), bundlePath: bundlePath, appVersion: ver, appBuild: bld))?.epoch ?? 0
            if bundlePath == FleetBridgeRuntime.installedBundlePath {
                let guardian = selfGuardian
                Task.detached(priority: .utility) { guardian.ensureGuardianLaunchAgentInstalled(bundlePath: bundlePath) }
            }
            _ = try? OPLPaths.adoptKnownLegacyDirectories(slug: "opl-fleet-bridge")
            _ = OPLPaths.pruneLogs(slug: "opl-fleet-bridge")
            _ = OPLLegacyHygiene.sweepStaleApplicationStaging()
        }
        publishHeartbeat()
        cleanupResidualHelpers()
        directoryWatcher = FleetBridgeDirectoryWatcher(bus: bus) { [weak self] in
            guard let self else { return }
            self.reconcile(self.bus.readPreferences())
        }
        retireLegacyPanels()
        repairLegacyCodexSyncService()
        if bundledNode == nil {
            Task.detached(priority: .utility) { _ = FleetBridgeRuntime.ensureManagedNodeIfMissing(minMajor: 24, minMinor: 0) }
        }
        tick()
        if let tab = pendingURLTab { pendingURLTab = nil; openTab(tab) }
        if pendingOpenMatrix { pendingOpenMatrix = false; openMatrixViewport() }
        if let tab = pendingOpenConsoleTab { pendingOpenConsoleTab = nil; openFleetConsole(tab: tab) }
        let queuedMatrix = pendingMatrixURLs
        pendingMatrixURLs.removeAll()
        queuedMatrix.forEach(handleMatrixDeepLink)
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            let scheme = url.scheme?.lowercased(), host = url.host?.lowercased()
            if scheme == MatrixDeepLinkRouter.scheme {
                if statusItem == nil { pendingMatrixURLs.append(url) } else { handleMatrixDeepLink(url) }
            } else if scheme == "opl-fleet-bridge", host == "matrix" {
                if statusItem == nil { pendingOpenMatrix = true } else { openMatrixViewport() }
            } else if scheme == "opl-fleet-bridge", host == "console" {
                let queryTab = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .first(where: { $0.name == "tab" })?.value.flatMap(FleetGPUConsoleTab.init(rawValue:))
                if statusItem == nil { pendingOpenConsoleTab = .some(queryTab) } else { openFleetConsole(tab: queryTab) }
            } else {
                let tab: FleetBridgeTab? = (scheme == "opl-fleet-bridge") ? host.flatMap(FleetBridgeTab.init(rawValue:))
                    : ((scheme == "opllink-menubar" && host == "show") ? .link : nil)
                guard let tab else { continue }
                if statusItem == nil { pendingURLTab = tab } else { openTab(tab) }
            }
        }
    }

    private func handleMatrixDeepLink(_ url: URL) {
        switch MatrixDeepLinkRouter.parseRoute(from: url) {
        case .failure(let error):
            reportMatrixDeepLinkFailure(error.userFacingMessage)
        case .success(.review(let key)):
            switch MatrixDeepLinkRouter.buildReviewConsoleURL(episodeKey: key) {
            case .success(let reviewURL): NSWorkspace.shared.open(reviewURL)
            case .failure(let error): reportMatrixDeepLinkFailure(error.userFacingMessage)
            }
        case .success(.reveal(let key)):
            Task { @MainActor [weak self] in
                switch await MatrixDeepLinkRouter.resolveRevealTargetURL(episodeKey: key) {
                case .success(let targetURL): NSWorkspace.shared.activateFileViewerSelecting([targetURL])
                case .failure(let error): self?.reportMatrixDeepLinkFailure(error.userFacingMessage)
                }
            }
        }
    }

    private func reportMatrixDeepLinkFailure(_ message: String) {
        showActionError(message)
        FleetBridgeNotificationRouter.shared.post(
            dedupKey: "opl-matrix-deeplink-\(UUID().uuidString)",
            category: .flowAttention,
            title: "OPL Matrix 审片定位未完成",
            body: message
        )
    }

    private func syncAutoApproverPublishedState() {
        guard autoApproverRunning else { return }
        if autoApproveEnabled != autoApprover.isEnabled { autoApproveEnabled = autoApprover.isEnabled }
        if axTrusted != autoApprover.accessibilityTrusted { axTrusted = autoApprover.accessibilityTrusted }
        if approvedCount != autoApprover.approvedCount { approvedCount = autoApprover.approvedCount }
        if mcpPolicy != autoApprover.approvalPolicy { mcpPolicy = autoApprover.approvalPolicy }
    }

    private func reconcileAutoApproverOwnership(preferences: FleetBridgePreferences, legacyHost: Bool) {
        let shouldOwn = !isQuitting && !legacyHost && preferences.isPluginEnabled(.fleetHost)
        if shouldOwn && !autoApproverRunning {
            autoApproverRunning = true
            autoApprover.start(autoPromptOnFirstLaunch: false)
            geminiDispatcher.start()
            syncAutoApproverPublishedState()
        } else if !shouldOwn && autoApproverRunning {
            geminiDispatcher.stop()
            autoApprover.stop()
            autoApproverRunning = false
        }
    }

    private func retireLegacyPanels() {
        guard Bundle.main.bundleURL.path == FleetBridgeRuntime.installedBundlePath else { return }
        for id in ["io.github.gaofeng21cn.opl-fleet-agent", "io.github.gaofeng21cn.opl-fleet-link", "com.onepersonlab.codex-model-manager"] {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: id) {
                guard let url = app.bundleURL, !url.path.hasPrefix(contents.path + "/"),
                      app.executableURL?.lastPathComponent != "OPLFleetBridgeMigrator" else { continue }
                if app.terminate() { pendingLegacyExit.insert(app.processIdentifier) }
            }
        }
        guard !retiredDormantLegacyBundles, !hasLegacyHost else { return }
        if let pid = daemonMetadata?.pid, let script = daemonScript(pid: pid),
           script.hasPrefix(FleetBridgeRuntime.legacyHostPath) { return }
        retiredDormantLegacyBundles = true
        let fm = FileManager.default
        for path in ["/Applications/OPL Fleet Host.app", "/Applications/OPL Fleet Agent.app",
                     "/Applications/OPL Fleet Link.app", "/Applications/OPL Gateway Companion.app"] where fm.fileExists(atPath: path) {
            let url = URL(fileURLWithPath: path)
            if let id = Bundle(url: url)?.bundleIdentifier,
               NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { !$0.isTerminated && $0.bundleURL?.path == path }) {
                continue
            }
            try? fm.trashItem(at: url, resultingItemURL: nil)
        }
    }

    private func retireLegacyLinkServiceAsyncIfNeeded() {
        guard Bundle.main.bundleURL.path == FleetBridgeRuntime.installedBundlePath else {
            checkedLegacyLinkService = true
            return
        }
        guard !checkedLegacyLinkService, !retiringLegacyLinkService else { return }
        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.onepersonlab.link-host.plist")
        guard let data = try? Data(contentsOf: plist),
              let config = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let args = config["ProgramArguments"] as? [String],
              args.prefix(2).contains(where: { $0.hasPrefix("/Applications/OPL Fleet Link.app/Contents/") }) else {
            checkedLegacyLinkService = true
            return
        }
        retiringLegacyLinkService = true
        let uid = getuid()
        let env = makeProcess(URL(fileURLWithPath: "/bin/launchctl"), [], embedded: false).environment
        Task.detached(priority: .utility) { [weak self] in
            let result = EmbeddedLifecycle.captureProcessOutput(
                URL(fileURLWithPath: "/bin/launchctl"), arguments: ["bootout", "gui/\(uid)", plist.path],
                environment: env, timeoutSeconds: 10.0
            )
            var moveError: Error?
            if result != nil {
                let backup = plist.deletingPathExtension().appendingPathExtension("plist.opl-fleet-bridge-disabled")
                if !FileManager.default.fileExists(atPath: backup.path) {
                    do { try FileManager.default.moveItem(at: plist, to: backup) } catch { moveError = error }
                }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.retiringLegacyLinkService = false
                if let moveError {
                    self.legacyLinkError = "旧版远控服务切换失败 · \(moveError.localizedDescription)"
                    self.legacyLinkRetryAfter = Date().addingTimeInterval(10)
                } else if result == nil {
                    self.legacyLinkError = "旧版远控服务切换超时或失败"
                    self.legacyLinkRetryAfter = Date().addingTimeInterval(10)
                } else {
                    self.legacyLinkError = nil
                    self.legacyLinkRetryAfter = nil
                    self.checkedLegacyLinkService = true
                    self.reconcile(self.bus.readPreferences())
                }
            }
        }
    }

    private func repairLegacyCodexSyncService() {
        guard Bundle.main.bundleURL.path == FleetBridgeRuntime.installedBundlePath else { return }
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
                  var args = plist["ProgramArguments"] as? [String],
                  let recorded = args.first, !recorded.isEmpty, recorded != helperURL.path,
                  !fm.isExecutableFile(atPath: recorded) else { return }
            args[0] = helperURL.path
            plist["ProgramArguments"] = args
            guard let updated = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) else { return }
            let target = "gui/\(uid)"
            _ = EmbeddedLifecycle.captureProcessOutput(URL(fileURLWithPath: "/bin/launchctl"), arguments: ["bootout", target, plistURL.path], timeoutSeconds: 8)
            guard (try? updated.write(to: plistURL, options: .atomic)) != nil else { return }
            if let res = EmbeddedLifecycle.captureProcessOutput(URL(fileURLWithPath: "/bin/launchctl"), arguments: ["bootstrap", target, plistURL.path], timeoutSeconds: 8),
               res.terminationStatus != 0 {
                NSLog("Fleet Bridge codex sync plist repair bootstrap failed (%d): %@", res.terminationStatus, res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
    }

    private func publishHeartbeat(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastHeartbeatPublishedAt) >= 5.0 else { return }
        do {
            try bus.publishSlot(FleetBridgeSlotEnvelope(slotId: .bridge, appName: "OPL Fleet Bridge"))
            lastHeartbeatPublishedAt = now
        } catch {
            NSLog("Fleet Bridge slot: %@", error.localizedDescription)
        }
        if lifecycleEpoch > 0, !isQuitting {
            _ = try? selfGuardian.heartbeatActive(pid: getpid(), expectedEpoch: lifecycleEpoch, now: now)
        }
    }

    private func probeDiskBundleUpgradeIfDue(now: Date) {
        let bundlePath = Bundle.main.bundleURL.path
        guard bundlePath == FleetBridgeRuntime.installedBundlePath,
              !isQuitting, !selfRelaunchInFlight, !diskBuildProbeInFlight,
              now.timeIntervalSince(lastDiskBuildProbedAt) >= 15.0,
              !popover.isShown, !MatrixViewportWindowController.shared.isWindowOpen,
              !FleetConsoleWindowController.shared.isWindowOpen, activeJobCount() == 0 else { return }
        lastDiskBuildProbedAt = now
        diskBuildProbeInFlight = true
        let runningBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        Task.detached(priority: .utility) { [weak self] in
            let onDiskBuild = FleetBridgeSelfGuardian.readOnDiskBundleBuild(bundlePath: bundlePath)
            let execExists = FileManager.default.isExecutableFile(atPath: bundlePath + "/Contents/MacOS/OPLFleetBridge")
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.diskBuildProbeInFlight = false
                guard FleetBridgeSelfGuardian.shouldSelfRelaunchForUpdatedDiskBundle(
                    bundlePath: bundlePath, runningBuild: runningBuild, onDiskBuild: onDiskBuild,
                    onDiskExecutableExists: execExists, isQuitting: self.isQuitting,
                    isPopoverShown: self.popover.isShown,
                    isMatrixWindowOpen: MatrixViewportWindowController.shared.isWindowOpen,
                    isConsoleWindowOpen: FleetConsoleWindowController.shared.isWindowOpen,
                    activeJobCount: self.activeJobCount()
                ) else { return }
                self.performHotUpgradeSelfRelaunch(bundlePath: bundlePath)
            }
        }
    }

    private func performHotUpgradeSelfRelaunch(bundlePath: String) {
        guard !selfRelaunchInFlight, !isQuitting,
              let lockFd = selfGuardian.tryAcquireHotUpgradeRelaunchLock(bundlePath: bundlePath, leaseDuration: 30.0) else { return }
        hotUpgradeRelaunchLockFd = lockFd
        selfRelaunchInFlight = true
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        launcher.arguments = ["-c", "i=0; while kill -0 \"$2\" 2>/dev/null && [ $i -lt 25 ]; do sleep 0.2; i=$((i+1)); done; /usr/bin/open -g \"$1\" >/dev/null 2>&1", "--", bundlePath, "\(getpid())"]
        launcher.standardInput = FileHandle.nullDevice
        launcher.standardOutput = FileHandle.nullDevice
        launcher.standardError = FileHandle.nullDevice
        do { try launcher.run() } catch {
            selfRelaunchInFlight = false
            _ = flock(hotUpgradeRelaunchLockFd, LOCK_UN)
            _ = Darwin.close(hotUpgradeRelaunchLockFd)
            hotUpgradeRelaunchLockFd = -1
            return
        }
        NSApp.terminate(nil)
    }

    private func tick() {
        publishHeartbeat()
        let prefs = bus.readPreferences()
        reconcileAutoApproverOwnership(preferences: prefs, legacyHost: hasLegacyHost)
        if autoApproverRunning {
            autoApprover.reloadPolicyFromDisk()
            autoApprover.refreshTrustStatus()
            syncAutoApproverPublishedState()
        }
        let now = Date()
        if now.timeIntervalSince(lastHostSettingsProbedAt) >= 5.0 { refreshHostSettings() }
        probeDiskBundleUpgradeIfDue(now: now)
        reconcile(prefs)
        servicePlugins.probeIfDue { [weak self] in
            guard let self else { return }
            self.reconcile(self.bus.readPreferences())
        }
        deliverPendingHostNotifications()
        guard bridgeDelivery == nil else { return }
        let slots: [FleetBridgeSlotID] = !hasLegacyHost && state.enabledPlugins.contains(.fleetHost) ? [.bridge, .host] : [.bridge]
        guard slots.contains(where: { bus.hasPendingActions(for: $0) }) else { return }
        bridgeDelivery = Task { [weak self] in
            guard let self else { return }
            defer { self.bridgeDelivery = nil }
            for slot in slots {
                _ = try? await self.bus.processActions(for: slot) { command in
                    if command.action == "update_node_identity" && self.identityWriteInProgress { throw CancellationError() }
                    if command.action == "provision_mcp" && self.provisioningMcp { throw CancellationError() }
                    if slot == .host && (self.hasLegacyHost || !self.state.enabledPlugins.contains(.fleetHost)) { throw CancellationError() }
                    self.send(command)
                    for task in [self.hostWork, self.provisioningWork, self.restartWork] { await task?.value }
                    try Task.checkCancellation()
                    if self.actionError != nil { throw FleetBridgeBus.DeliveryError.rejected }
                }
            }
        }
    }

    private var hasLegacyHost: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "io.github.gaofeng21cn.opl-fleet-host")
            .filter { !$0.isTerminated && $0.bundleURL?.path.hasPrefix(contents.path + "/") != true && $0.executableURL?.lastPathComponent != "OPLFleetBridgeMigrator" }
            .isEmpty
    }

    private struct DaemonMetadata: Decodable { let pid: Int32; let version: String?; let http_mcp_url: String? }
    private struct ProvisionSummaryFile: Decodable {
        struct GeminiReadiness: Decodable {
            let installed: Bool; let mcp_configured: Bool; let connectors_enabled: Bool
            let skill_installed: Bool; let sandbox_host_exec_ready: Bool
            let gemini_supervisor_plugin_installed: Bool?; let gemini_ax_dispatcher_ready: Bool?
        }
        let gemini_readiness: GeminiReadiness?
    }

    private func readGeminiReadiness() -> ProvisionSummaryFile.GeminiReadiness? {
        for url in [URL(fileURLWithPath: stateDir).appendingPathComponent("mcp-provision.json"), hostSettings.appendingPathComponent("mcp-provision.json")] {
            if let data = try? Data(contentsOf: url),
               let readiness = try? JSONDecoder().decode(ProvisionSummaryFile.self, from: data).gemini_readiness {
                return readiness
            }
        }
        return nil
    }

    private var daemonMetadata: DaemonMetadata? {
        let url = URL(fileURLWithPath: stateDir).appendingPathComponent("daemon.json")
        return (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(DaemonMetadata.self, from: $0) }
    }

    private func daemonIsAlive() -> Bool { daemonMetadata.map { FleetBridgeBus.isProcessAlive($0.pid) } ?? false }
    fileprivate func hasFullDiskAccess() -> Bool { fdaGranted }

    private func daemonScript(pid: pid_t) -> String? {
        guard let exe = FleetBridgeRuntime.executablePath(pid: pid), URL(fileURLWithPath: exe).lastPathComponent == "node" else { return nil }
        return FleetBridgeRuntime.arguments(pid: pid).dropFirst().first(where: { !$0.hasPrefix("-") })
            .flatMap { ($0.hasPrefix("/") && $0.hasSuffix("/agent-daemon.ts")) ? $0 : nil }
    }

    private func helperPath(_ plugin: FleetBridgePluginID, pid: pid_t) -> String? {
        guard let path = FleetBridgeRuntime.executablePath(pid: pid) else { return nil }
        switch plugin {
        case .pulseFuel: return FleetBridgeRuntime.isRecognizedHelperExecutablePath(path, executableName: "OPLPulseFuelPlugin", helperBundleName: "OPL Pulse Fuel.app") ? path : nil
        case .fleetLink: return FleetBridgeRuntime.isRecognizedHelperExecutablePath(path, executableName: "OPLFleetLinkPlugin", helperBundleName: "OPL Fleet Link.app") ? path : nil
        case .fleetHost: return FleetBridgeRuntime.isRecognizedHelperExecutablePath(path, executableName: "OPLFleetHostPlugin", helperBundleName: "OPL Fleet Host.app") ? path : nil
        case .gateway:
            guard path.hasSuffix("/Contents/Helpers/OPL Gateway Companion.app/Contents/MacOS/CodexModelManager"),
                  FleetBridgeRuntime.arguments(pid: pid).contains("--bridge-worker") else { return nil }
            return path
        }
    }

    private func isOutdated(_ path: String) -> Bool {
        FleetBridgeRuntime.isOutdatedUpgradePath(path, bundlePath: Bundle.main.bundleURL.path)
    }

    private func isOutdatedDaemon(_ meta: DaemonMetadata) -> Bool {
        guard let script = daemonScript(pid: meta.pid), !script.hasPrefix(FleetBridgeRuntime.legacyHostPath) else { return false }
        if isOutdated(script) { return true }
        let bundlePath = Bundle.main.bundleURL.path
        if bundlePath == FleetBridgeRuntime.installedBundlePath, script.hasPrefix(bundlePath + "/Contents/"),
           let expected = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expected.isEmpty,
           let running = meta.version?.trimmingCharacters(in: .whitespacesAndNewlines),
           !running.isEmpty, running != expected { return true }
        return FleetBridgeRuntime.executablePath(pid: meta.pid).map { $0.hasSuffix("/Contents/Helpers/node") && isOutdated($0) } ?? false
    }

    private func activeJobCount() -> Int {
        struct Job: Decodable { let status: String; let pid: Int32?; let started_at: String? }
        let files = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: stateDir).appendingPathComponent("jobs"), includingPropertiesForKeys: nil)) ?? []
        return files.filter { file in
            guard file.pathExtension == "json", let data = try? Data(contentsOf: file),
                  let job = try? JSONDecoder().decode(Job.self, from: data) else { return false }
            return FleetBridgeRuntime.isJobActivelyRunning(status: job.status, pid: job.pid, startedAt: job.started_at)
        }.count
    }

    private func reconcileDaemonRestart() -> String? {
        if let stopping = restartingDaemonPID {
            guard daemonScript(pid: stopping) == nil else { return "正在重启宿主守护服务" }
            restartingDaemonPID = nil
            pendingDaemonRestart = false
            start(.fleetHost)
            clearActionMessage()
            return "正在启动"
        }
        guard pendingDaemonRestart else { return nil }
        guard activeJobCount() == 0 else { return "等待运行中任务完成后自动重启" }
        let daemonPid = daemonMetadata?.pid
        if let daemonPid, daemonScript(pid: daemonPid) != nil, kill(daemonPid, SIGTERM) != 0 && errno != ESRCH {
            return "无法停止宿主守护服务"
        }
        if actionMessage != nil { showActionMessage("正在重启宿主守护服务", autoDismissAfter: nil) }
        stop(.fleetHost)
        restartingDaemonPID = daemonPid
        return "正在重启宿主守护服务"
    }

    func reconcile(_ preferences: FleetBridgePreferences) {
        let legacyHost = hasLegacyHost
        reconcileAutoApproverOwnership(preferences: preferences, legacyHost: legacyHost)
        servicePlugins.reconcile(isQuitting: isQuitting)
        var slots = bus.readActiveSlots()
        pendingLegacyExit = pendingLegacyExit.filter { FleetBridgeBus.isProcessAlive($0) }
        var summaries: [FleetBridgePluginID: String] = [:]
        for plugin in FleetBridgePluginID.allCases {
            if !preferences.isPluginEnabled(plugin) {
                stop(plugin)
                if plugin == .fleetHost { pendingDaemonRestart = false; restartingDaemonPID = nil }
                continue
            }
            let slotID = slot(for: plugin)
            let activePid = slots[slotID]?.pid
            let oldHelper = activePid.flatMap { helperPath(plugin, pid: $0) }.map(isOutdated) ?? false
            if plugin == .fleetHost, !legacyHost {
                if oldHelper || daemonMetadata.map(isOutdatedDaemon) == true { pendingDaemonRestart = true }
                if let summary = reconcileDaemonRestart() { summaries[plugin] = summary; continue }
            }
            if plugin == .fleetHost, FleetBridgeElection.shouldYieldHostPlugin(legacyHostRunning: legacyHost, activeHostSlot: slots[.host], managedHostPid: getpid()) {
                stop(.fleetHost)
                summaries[plugin] = slots[.host]?.host?.daemonAlive == true
                    ? (fdaGranted ? "正在复用运行中的守护进程" : "沿用现有守护进程的完全磁盘访问权限")
                    : "正在等待现有宿主上报"
                continue
            }
            if !isPluginRunningInProcess(plugin), let activeSlot = slots[slotID], activeSlot.pid > 0, activeSlot.pid != getpid(), FleetBridgeBus.isProcessAlive(activeSlot.pid) {
                summaries[plugin] = (plugin == .fleetLink && activeSlot.link?.lastError != nil) ? "远控连接待恢复" : "运行中"
                continue
            }
            if !pendingLegacyExit.isEmpty, plugin != .fleetHost { summaries[plugin] = "正在等待旧版退出"; continue }
            if !isPluginRunningInProcess(plugin), (plugin != .fleetLink || (legacyLinkRetryAfter ?? .distantPast) <= Date()) {
                if plugin == .fleetLink && !checkedLegacyLinkService { retireLegacyLinkServiceAsyncIfNeeded() }
                if plugin != .fleetLink || checkedLegacyLinkService { start(plugin) }
            }
            if isPluginRunningInProcess(plugin) {
                summaries[plugin] = (plugin == .fleetLink && slots[slotID]?.link?.lastError != nil) ? "远控连接待恢复" : "运行中"
            } else if plugin == .fleetLink, let err = legacyLinkError {
                summaries[plugin] = err
            } else if plugin == .fleetHost && daemonIsAlive() {
                summaries[plugin] = "守护进程在线"
            } else {
                summaries[plugin] = "正在启动"
            }
        }
        if !legacyHost, var hostSlot = slots[.host], var hp = hostSlot.host {
            hp.fdaGranted = fdaGranted
            hp.accessibilityGranted = axTrusted
            hp.screenRecordingGranted = screenRecordingGranted
            hp.autoApproveEnabled = autoApproveEnabled
            hp.autoApprovedCount = approvedCount
            if FleetBridgeRuntime.isGeminiAppInstalled() {
                let fm = FileManager.default, home = NSHomeDirectory(), r = readGeminiReadiness()
                hp.geminiInstalled = true
                hp.geminiMcpConfigured = r?.mcp_configured ?? fm.fileExists(atPath: "\(home)/.gemini/config/mcp_config.json")
                hp.geminiConnectorsEnabled = r?.connectors_enabled ?? hp.geminiMcpConfigured
                hp.geminiSkillInstalled = r?.skill_installed ?? fm.fileExists(atPath: "\(home)/.gemini/config/skills/zero-popup-exec/SKILL.md")
                hp.geminiSandboxExecReady = r?.sandbox_host_exec_ready ?? fm.fileExists(atPath: "\(stateDir)/bin/opl-host-exec")
                hp.geminiSupervisorPluginInstalled = r?.gemini_supervisor_plugin_installed ?? fm.fileExists(atPath: "\(home)/.gemini/config/plugins/gemini-supervisor/plugin.json")
                hp.geminiAxDispatcherReady = (r?.gemini_ax_dispatcher_ready ?? false) || (geminiDispatcher.isRunning && axTrusted)
            } else {
                hp.geminiInstalled = false; hp.geminiMcpConfigured = false; hp.geminiConnectorsEnabled = false
                hp.geminiSkillInstalled = false; hp.geminiSandboxExecReady = false
                hp.geminiSupervisorPluginInstalled = false; hp.geminiAxDispatcherReady = false
            }
            if hp.lastError?.contains("完全磁盘访问") == true { hp.lastError = nil }
            hostSlot.host = hp
            slots[.host] = hostSlot
        }
        if summaries != pluginStatus { pluginStatus = summaries }
        let projected = FleetBridgeElection.evaluate(selfSlot: .bridge, preferences: preferences, slots: slots, servicePlugins: servicePlugins.statuses)
        if state != projected { state = projected }
        let activeHostJobs = max(0, projected.hostPayload?.localRunningJobs ?? 0) + max(0, projected.hostPayload?.remoteRunningJobs ?? 0)
        powerManager.reconcile(mode: preferences.keepAwakeMode, activeHostJobCount: activeHostJobs)
        FleetGPUConsoleStore.shared.syncHostPayload(projected.hostPayload)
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
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\(env["PATH"] ?? "")"
        if embedded {
            env["OPL_FLEET_BRIDGE_EMBEDDED"] = "1"
            env["OPL_FLEET_BRIDGE_PARENT_PID"] = "\(getpid())"
            env["OPL_LINK_HOST_CLI"] = resources.appendingPathComponent("link-host/dist/cli.js").path
            env["OPL_BRIDGE_REPO_DIR"] = companion.path
            env["OPL_LINK_NODE_BIN"] = bundledNode?.path
            env["OPL_FLEET_BRIDGE_NODE_BIN"] = bundledNode?.path
            if let cd = bundledCrossDeskHost { env["OPL_CROSSDESK_HOST_BIN"] = cd.path }
        }
        proc.environment = env
        return proc
    }

    private func isPluginRunningInProcess(_ plugin: FleetBridgePluginID) -> Bool {
        switch plugin {
        case .pulseFuel: pulseFuelController.isRunning
        case .fleetLink: fleetLinkController.isRunning
        case .gateway: gatewayController.isRunning
        case .fleetHost: fleetHostController.isRunning
        }
    }

    private func start(_ plugin: FleetBridgePluginID) {
        setenv("OPL_FLEET_BRIDGE_EMBEDDED", "1", 1)
        setenv("OPL_FLEET_BRIDGE_PARENT_PID", "\(getpid())", 1)
        setenv("OPL_LINK_HOST_CLI", resources.appendingPathComponent("link-host/dist/cli.js").path, 1)
        setenv("OPL_BRIDGE_REPO_DIR", companion.path, 1)
        if let nodePath = bundledNode?.path {
            setenv("OPL_LINK_NODE_BIN", nodePath, 1)
            setenv("OPL_FLEET_BRIDGE_NODE_BIN", nodePath, 1)
        }
        if let cd = bundledCrossDeskHost { setenv("OPL_CROSSDESK_HOST_BIN", cd.path, 1) }
        switch plugin {
        case .pulseFuel: pulseFuelController.start()
        case .fleetLink: fleetLinkController.start()
        case .gateway: gatewayController.start()
        case .fleetHost: fleetHostController.start()
        }
    }

    private func stop(_ plugin: FleetBridgePluginID) {
        switch plugin {
        case .pulseFuel: pulseFuelController.stop()
        case .fleetLink: fleetLinkController.stop()
        case .gateway: gatewayController.stop()
        case .fleetHost: fleetHostController.stop()
        }
        if let pid = bus.readActiveSlots()[slot(for: plugin)]?.pid,
           pid != getpid(), helperPath(plugin, pid: pid) != nil,
           kill(pid, SIGTERM) == 0 || errno == ESRCH {
            bus.removeSlot(slot(for: plugin))
        }
    }

    func showActionMessage(_ message: String, autoDismissAfter seconds: TimeInterval? = 5.0) {
        actionMessageDismissTask?.cancel(); actionMessageDismissTask = nil
        actionError = nil; actionMessage = message
        guard let seconds, seconds > 0 else { return }
        actionMessageDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled, self?.actionMessage == message { self?.actionMessage = nil }
        }
    }

    func showActionError(_ error: String) {
        actionMessageDismissTask?.cancel(); actionMessageDismissTask = nil
        actionMessage = nil; actionError = error
    }

    func clearActionMessage() { actionMessageDismissTask?.cancel(); actionMessageDismissTask = nil; actionMessage = nil }
    func clearActionError() { actionError = nil }
    func clearActionBanners() { clearActionMessage(); clearActionError() }
    func popoverDidClose(_ notification: Notification) { clearActionBanners() }

    private func mutatePreferences(_ mutate: (inout FleetBridgePreferences) -> Void, message: String? = nil) {
        var prefs = bus.readPreferences()
        mutate(&prefs)
        do {
            try bus.writePreferences(prefs)
            reconcile(prefs)
            if let message { showActionMessage(message) }
        } catch { showActionError(error.localizedDescription) }
    }

    func selectStripMode(_ mode: FleetBridgeStripMode) { mutatePreferences { $0.stripMode = mode } }
    func selectKeepAwakeMode(_ mode: FleetBridgeKeepAwakeMode) { mutatePreferences({ $0.keepAwakeMode = mode }, message: "已切换为「\(mode.shortTitle)」") }
    func setOnboardingDismissed(_ dismissed: Bool) { mutatePreferences { $0.onboardingDismissed = dismissed } }

    func setNotifications(_ enabled: Bool) {
        FleetBridgeNotificationRouter.shared.notificationsEnabled = enabled
        notificationsEnabled = enabled
        if enabled { FleetBridgeNotificationRouter.shared.requestAuthorizationIfNeeded() }
    }

    func send(_ command: FleetBridgeActionCommand) {
        clearActionBanners()
        switch command.action {
        case "launch_agent_app": mutatePreferences { $0.enabledPlugins.insert(.pulseFuel) }; openTab(.fuel); return
        case "launch_link_app": mutatePreferences { $0.enabledPlugins.insert(.fleetLink) }; openTab(.link); return
        case "dismiss_onboarding": setOnboardingDismissed(true); return
        case "reset_onboarding": setOnboardingDismissed(false); return
        case "open_bridge_popover":
            if let tab = command.arguments["tab"].flatMap(FleetBridgeTab.init(rawValue:)) { openTab(tab) } else { openPopover() }
            return
        case "toggle_launch_at_login", "open_flow_dashboard", "open_fleet_console",
             "prompt_screen_recording", "open_screen_recording_settings",
             "prompt_accessibility", "open_accessibility_settings",
             "restart_gemini_app", "copy_gemini_zero_popup_prompt":
            handleHostAction(command); return
        default: break
        }
        if command.targetSlot == .host { guard state.enabledPlugins.contains(.fleetHost) else { return }; handleHostAction(command); return }
        if command.targetSlot == .gateway {
            guard state.enabledPlugins.contains(.gateway) else { return }
            if command.action == "open_gateway_window" { gatewayController.openWindow(updater: updater); return }
        }
        if command.targetSlot == .link && !state.enabledPlugins.contains(.fleetLink) { return }
        if command.targetSlot == .agent && !state.enabledPlugins.contains(.pulseFuel) { return }
        guard command.targetSlot != .bridge else { return }
        do { try bus.enqueueAction(command) } catch { showActionError(error.localizedDescription) }
    }

    private func restartGeminiAppIfInstalled() {
        guard let appPath = FleetBridgeRuntime.installedGeminiAppPath() else {
            reconcile(bus.readPreferences()); showActionMessage("本机未安装 Gemini.app（可选增强已跳过）"); return
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.GeminiMacOS")
        running.filter { !$0.isTerminated }.forEach { _ = $0.terminate() }
        showActionMessage(running.isEmpty ? "正在启动 Gemini…" : "正在重启 Gemini 以激活免弹窗增强…", autoDismissAfter: nil)
        restartWork = Task { @MainActor [weak self] in
            if !running.isEmpty {
                let deadline = Date().addingTimeInterval(2.5)
                while Date() < deadline && running.contains(where: { !$0.isTerminated }) { try? await Task.sleep(nanoseconds: 120_000_000) }
            }
            let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: appPath), configuration: cfg)
            try? await Task.sleep(nanoseconds: 800_000_000)
            self?.showActionMessage("Gemini 免弹窗增强已就绪")
        }
    }

    private func handleHostAction(_ command: FleetBridgeActionCommand) {
        switch command.action {
        case "open_fleet_console": openFleetConsole(tab: command.arguments["tab"].flatMap(FleetGPUConsoleTab.init(rawValue:)))
        case "open_matrix_wall": openMatrixViewport()
        case "restart_daemon":
            guard !hasLegacyHost else { showActionError("当前由独立 OPL Fleet Host 管理守护服务"); return }
            pendingDaemonRestart = true
            reconcile(bus.readPreferences())
            if let status = pluginStatus[.fleetHost] { showActionMessage(status, autoDismissAfter: nil) }
        case "open_daemon_logs":
            let log = URL(fileURLWithPath: stateDir).appendingPathComponent("daemon.err.log")
            NSWorkspace.shared.open(FileManager.default.fileExists(atPath: log.path) ? log : URL(fileURLWithPath: stateDir, isDirectory: true))
        case "set_auto_approve":
            guard let raw = (command.arguments["enabled"] ?? command.arguments["auto_approve_ui"])?.lowercased(),
                  let enabled = ["true": true, "1": true, "on": true, "false": false, "0": false, "off": false][raw] else { return }
            if autoApproverRunning { autoApprover.setEnabled(enabled); syncAutoApproverPublishedState() }
            else { updateMcpPolicy(["auto_approve_ui": enabled]) }
        case "prompt_accessibility", "open_accessibility_settings":
            if popover.isShown { popover.performClose(nil) }
            if autoApproverRunning { autoApprover.promptForAccessibilityPermission(); syncAutoApproverPublishedState() }
            else {
                _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
                openSettings("x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility")
            }
            refreshHostSettings()
        case "prompt_screen_recording", "open_screen_recording_settings":
            if popover.isShown { popover.performClose(nil) }
            _ = CGRequestScreenCaptureAccess()
            if !openSettings("x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture") {
                openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
            }
            refreshHostSettings()
        case "provision_mcp":
            provisionMcp(policy: command.arguments["policy"] ?? command.arguments["approval_policy"] ?? mcpPolicy)
        case "restart_gemini_app":
            guard FleetBridgeRuntime.isGeminiAppInstalled() else {
                reconcile(bus.readPreferences()); showActionMessage("本机未安装 Gemini.app（可选增强已跳过）"); return
            }
            provisionMcp(policy: mcpPolicy, silent: true)
            restartGeminiAppIfInstalled()
        case "copy_gemini_zero_popup_prompt":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(FleetHostSlotPayload.geminiZeroPopupRecommendedPrompt, forType: .string)
            showActionMessage("已复制 Gemini 免弹窗建议提示词，可直接粘贴到 Gemini App")
        case "set_mcp_policy":
            if let policy = command.arguments["policy"], ["unattended", "strict"].contains(policy) {
                updateMcpPolicy(["approval_policy": policy])
                if autoApproverRunning { autoApprover.reloadPolicyFromDisk(); syncAutoApproverPublishedState() }
            }
        case "set_gemini_mcp_preset":
            if let preset = command.arguments["preset"], ["default", "remote_only"].contains(preset) {
                var cs = (readMcpPolicy()["client_services"] as? [String: Any]) ?? [:]
                if preset == "remote_only" { cs["gemini"] = ["remote"] } else { cs.removeValue(forKey: "gemini") }
                updateMcpPolicy(cs.isEmpty ? [:] : ["client_services": cs], removeKeys: cs.isEmpty ? ["client_services"] : [])
                provisionMcp(policy: mcpPolicy)
            }
        case "copy_mcp_path": copyMcpPath(command.arguments["kind"] ?? command.arguments["path"] ?? command.arguments["role"] ?? "fleet")
        case "copy_http_mcp_url": copyMcpPath("http")
        case "copy_fleet_mcp_path", "copy_desktop_mcp_path", "copy_runner_mcp_path", "copy_remote_mcp_path":
            copyMcpPath(String(command.action.split(separator: "_")[1]))
        case "toggle_launch_at_login": toggleLaunchAtLogin()
        case "open_fda_settings":
            if popover.isShown { popover.performClose(nil) }
            if !openSettings("x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles") {
                openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
            }
        case "open_flow_dashboard":
            if let path = ["/Applications/One Person Lab.app", "/Applications/One Person Lab Nightly.app"].first(where: FileManager.default.fileExists(atPath:)) {
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
            } else { showActionError("未找到 One Person Lab.app") }
        case "wake_node", "sleep_node":
            guard let nodeID = command.arguments["node_id"], FleetBridgeNodeItem.isValidNodeId(nodeID) else { return }
            let cli = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/bin/opl-fleet")
            let wake = command.action == "wake_node"
            runHostCommand(cli, ["power", wake ? "wake" : "sleep", nodeID] + (wake ? ["--wait", "0"] : []) + ["--json"])
            scheduleImmediateBridgeProbe(delays: wake ? [3.0, 8.0, 16.0] : [2.5, 6.5])
        case "update_node_identity":
            guard !identityWriteInProgress else { showActionError("正在保存另一项节点修改"); return }
            guard let old = command.arguments["node_id"], let new = command.arguments["new_node_id"],
                  FleetBridgeNodeItem.isValidNodeId(new),
                  let name = command.arguments["display_name"], !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            guard let node = bundledNode else { showActionError("找不到 Node.js，请安装 OPL 受管 Node"); return }
            identityWriteInProgress = true
            runHostCommand(node, [companion.appendingPathComponent("bin/bridge-node-identity.ts").path, old, new, name, stateDir], isIdentityWrite: true, refreshAfter: true)
        case "drain_pending_queue":
            guard let node = bundledNode else { showActionError("找不到 Node.js，请安装 OPL 受管 Node"); return }
            runHostCommand(node, [companion.appendingPathComponent("bin/bridge-pending-queue.ts").path, "drain", stateDir], refreshAfter: true)
        case "cancel_queued_job":
            guard let qid = command.arguments["queue_id"], FleetQueuedJobItem.isValidQueueId(qid) else { return }
            guard let node = bundledNode else { showActionError("找不到 Node.js，请安装 OPL 受管 Node"); return }
            runHostCommand(node, [companion.appendingPathComponent("bin/bridge-pending-queue.ts").path, "cancel", qid, stateDir], refreshAfter: true)
        default: break
        }
    }

    private var hostSettings: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/state/opl-fleet/host")
    }

    private func readMcpPolicy() -> [String: Any] {
        guard let data = try? Data(contentsOf: hostSettings.appendingPathComponent("mcp-policy.json")) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private func updateMcpPolicy(_ changes: [String: Any], removeKeys: [String] = []) {
        var policy = readMcpPolicy()
        policy["schema"] = "opl.fleet.host.mcp-policy.v1"
        policy["approval_policy"] = mcpPolicy
        policy["updated_at"] = ISO8601DateFormatter().string(from: Date())
        policy.merge(changes) { _, latest in latest }
        removeKeys.forEach { policy.removeValue(forKey: $0) }
        do {
            try FileManager.default.createDirectory(at: hostSettings, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONSerialization.data(withJSONObject: policy).write(to: hostSettings.appendingPathComponent("mcp-policy.json"), options: .atomic)
            refreshHostSettings()
        } catch { showActionError(error.localizedDescription) }
    }

    fileprivate func refreshHostSettings() {
        lastHostSettingsProbedAt = Date()
        let policy = readMcpPolicy()
        let summary = (try? Data(contentsOf: hostSettings.appendingPathComponent("auto-approver-state.json")))
            .flatMap { try? JSONDecoder().decode(FleetAutoApproverState.self, from: $0) }
        let enabled = autoApproverRunning ? autoApprover.isEnabled : (policy["auto_approve_ui"] as? Bool ?? summary?.isEnabled ?? true)
        let approvalPolicy = autoApproverRunning ? autoApprover.approvalPolicy : (policy["approval_policy"] as? String ?? summary?.approvalPolicy ?? "unattended")
        let trusted = autoApproverRunning ? autoApprover.accessibilityTrusted : (AXIsProcessTrusted() || summary?.accessibilityTrusted == true)
        let count = autoApproverRunning ? autoApprover.approvedCount : (summary?.approvedCount ?? 0)
        let screenRec = CGPreflightScreenCaptureAccess()
        let fda = FleetBridgeRuntime.hasFullDiskAccess()
        let login = SMAppService.mainApp.status == .enabled
        let domains = (policy["client_services"] as? [String: Any])?["gemini"] as? [String] ?? []
        let preset = Set(domains.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }) == ["remote"] ? "remote_only" : "default"
        if autoApproveEnabled != enabled { autoApproveEnabled = enabled }
        if mcpPolicy != approvalPolicy { mcpPolicy = approvalPolicy }
        if geminiMcpPreset != preset { geminiMcpPreset = preset }
        if axTrusted != trusted { axTrusted = trusted }
        if screenRecordingGranted != screenRec { screenRecordingGranted = screenRec }
        if fdaGranted != fda { fdaGranted = fda }
        if observedFdaGranted == false, fda, !hasLegacyHost, state.enabledPlugins.contains(.fleetHost) {
            provisionMcp(policy: approvalPolicy, silent: true)
            if daemonIsAlive(), activeJobCount() == 0 { pendingDaemonRestart = true }
        }
        observedFdaGranted = fda
        if approvedCount != count { approvedCount = count }
        if launchAtLogin != login { launchAtLogin = login }
    }

    private func deliverPendingHostNotifications() {
        guard state.enabledPlugins.contains(.fleetHost), !hasLegacyHost else { return }
        struct Entry: Decodable { let id: String; let category: String; let title: String; let subtitle: String?; let body: String }
        struct File: Decodable { let notifications: [Entry]? }
        let url = URL(fileURLWithPath: stateDir).appendingPathComponent("fleet-bridge-host.json")
        let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        if initialNotificationSeedDone, mtime == lastNotificationFileMtime { return }
        lastNotificationFileMtime = mtime
        guard let data = try? Data(contentsOf: url), let items = (try? JSONDecoder().decode(File.self, from: data))?.notifications else { return }
        if !initialNotificationSeedDone { initialNotificationSeedDone = true; items.forEach { _ = seenNotificationIds.insert($0.id) }; return }
        for item in items.reversed() where seenNotificationIds.insert(item.id) {
            FleetBridgeNotificationRouter.shared.post(dedupKey: item.id, category: FleetNotificationCategory(rawValue: item.category) ?? .dispatchFinished, title: item.title, subtitle: item.subtitle, body: item.body)
        }
    }

    private func provisionMcp(policy: String, silent: Bool = false) {
        guard !provisioningMcp, ["unattended", "strict"].contains(policy) else { return }
        guard let node = bundledNode else { if !silent { showActionError("找不到 Node.js，请安装 OPL 受管 Node") }; return }
        struct Summary: Decodable { struct Client: Decodable { let client: String; let status: String }; let clients: [Client] }
        let dir = companion, script = dir.appendingPathComponent("bin/mcp-setup.ts").path
        var env = makeProcess(node, []).environment ?? [:]
        env["OPL_BRIDGE_STATE_DIR"] = stateDir
        env["OPL_COMPANION_RUNTIME_DIR"] = dir.path
        provisioningMcp = true
        provisioningWork = Task {
            let result = await Task.detached(priority: .utility) {
                EmbeddedLifecycle.captureProcessOutput(node, arguments: [script, "--policy", policy, "--json"], environment: env, currentDirectoryURL: dir)
            }.value
            provisioningMcp = false
            if autoApproverRunning { autoApprover.reloadPolicyFromDisk(); syncAutoApproverPublishedState() }
            refreshHostSettings(); reconcile(bus.readPreferences())
            guard let result, result.terminationStatus == 0,
                  let summary = try? JSONDecoder().decode(Summary.self, from: Data(result.stdout.utf8)) else {
                if !silent { showActionError(result?.stderr.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? "MCP 配置失败") }
                return
            }
            if !silent {
                let labels = ["configured": "已配置", "unchanged": "已就绪", "error": "失败"]
                let visible = summary.clients.filter { $0.status != "skipped" }
                showActionMessage(visible.isEmpty ? "未检测到可自动配置的本机客户端" : "MCP 配置 · " + visible.map { "\($0.client) \(labels[$0.status] ?? $0.status)" }.joined(separator: " · "))
            }
        }
    }

    fileprivate static let mcpPaths = [("fleet", "Fleet 3合1"), ("http", "常驻 HTTP MCP 地址"), ("desktop", "Desktop Control"), ("runner", "Agent Runner"), ("remote", "Remote Compute")]

    private func copyMcpPath(_ kind: String) {
        let roles = ["fleet": "fleet", "desktop": "desktop", "runner": "agent-runner", "remote": "remote-compute"]
        let value = kind == "http" ? daemonMetadata?.http_mcp_url : roles[kind].map { "\(NSHomeDirectory())/.local/bin/opl-\($0)-mcp" }
        guard let value, !value.isEmpty else { showActionError("MCP 路径或地址当前不可用"); return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    @discardableResult
    private func openSettings(_ address: String) -> Bool { URL(string: address).map { NSWorkspace.shared.open($0) } ?? false }

    private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default: try service.register()
            }
            if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch { showActionError(error.localizedDescription) }
        refreshHostSettings()
    }

    fileprivate var accessibilityTitle: String { "\(axTrusted ? "✓ 辅助功能：已授权" : "⚠ 授予辅助功能权限…") · 已放行 \(approvedCount) 次" }
    fileprivate var mcpPolicyTitle: String { "MCP 注解策略 · \(mcpPolicy == "strict" ? "严格确认" : "免审")" }
    fileprivate var geminiMcpPresetTitle: String { "Gemini MCP 服务 · \(geminiMcpPreset == "remote_only" ? "仅 Remote Compute" : "默认全部")" }
    fileprivate func hostAction(_ action: String, _ arguments: [String: String] = [:]) {
        send(FleetBridgeActionCommand(targetSlot: .host, action: action, arguments: arguments))
    }

    private func openFleetConsole(tab: FleetGPUConsoleTab? = nil) {
        if popover.isShown { popover.performClose(nil) }
        FleetGPUConsoleStore.shared.syncHostPayload(state.hostPayload)
        FleetConsoleWindowController.shared.show(tab: tab)
    }

    private func openMatrixViewport() {
        if popover.isShown { popover.performClose(nil) }
        let port = daemonMetadata?.http_mcp_url.flatMap { URLComponents(string: $0)?.port } ?? 38_475
        let token = [URL(fileURLWithPath: stateDir).appendingPathComponent("matrix-view.token"), hostSettings.appendingPathComponent("matrix-view.token")]
            .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { $0.count >= 24 }
        guard let token, var comp = URLComponents(string: "http://127.0.0.1:\(port)/matrix") else {
            showActionError("未找到有效的算力矩阵访问令牌"); return
        }
        comp.queryItems = [URLQueryItem(name: "token", value: token)]
        if let url = comp.url { MatrixViewportWindowController.shared.show(url: url) }
    }

    private func cleanupResidualHelpers() {
        guard let res = EmbeddedLifecycle.captureProcessOutput(URL(fileURLWithPath: "/bin/ps"), arguments: ["-axo", "pid=,ppid="]) else { return }
        let activePIDs = Set(bus.readActiveSlots().values.map(\.pid))
        for line in res.stdout.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, let pid = Int32(fields[0]), let parent = Int32(fields[1]),
                  pid != getpid(), parent != getpid(), !activePIDs.contains(pid) else { continue }
            if [FleetBridgePluginID.pulseFuel, .fleetLink, .gateway].contains(where: { helperPath($0, pid: pid) != nil }) { _ = kill(pid, SIGTERM) }
        }
    }

    private func runHostCommand(_ executable: URL, _ arguments: [String], isIdentityWrite: Bool = false, refreshAfter: Bool = false) {
        let env = makeProcess(executable, arguments).environment ?? [:]
        hostWork = Task { [weak self] in
            let res = await Task.detached(priority: .utility) { EmbeddedLifecycle.captureProcessOutput(executable, arguments: arguments, environment: env) }.value
            guard let self else { return }
            if isIdentityWrite { self.identityWriteInProgress = false }
            guard let res else { self.showActionError("无法启动舰队操作"); return }
            if res.terminationStatus != 0 { self.showActionError(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? "舰队操作失败（\(res.terminationStatus)）") }
            else if refreshAfter { self.reconcile(self.bus.readPreferences()) }
        }
    }

    func triggerManualRefresh() {
        guard !isManualRefreshing else { return }
        isManualRefreshing = true
        let startedAt = Date()
        refreshHostSettings()
        servicePlugins.refreshNow { [weak self] in if let self { self.reconcile(self.bus.readPreferences()) } }
        if state.enabledPlugins.contains(.pulseFuel) { try? bus.enqueueAction(.init(targetSlot: .agent, action: "refresh_fuel")) }
        if state.enabledPlugins.contains(.gateway), state.gatewayPayload?.signedIn == true, state.gatewayPayload?.isBusy != true {
            try? bus.enqueueAction(.init(targetSlot: .gateway, action: "refresh_gateway"))
        }
        reconcile(bus.readPreferences())
        let nodeExe = bundledNode, companionDir = companion, bridgeStateDir = stateDir
        let baseEnv: [String: String] = nodeExe.map { var e = makeProcess($0, []).environment ?? [:]; e["OPL_BRIDGE_STATE_DIR"] = bridgeStateDir; return e } ?? [:]
        manualRefreshTask?.cancel()
        manualRefreshTask = Task { @MainActor [weak self] in
            if let nodeExe, FileManager.default.isExecutableFile(atPath: nodeExe.path),
               FileManager.default.fileExists(atPath: companionDir.appendingPathComponent("src/remote-compute.ts").path) {
                let script = "import { refreshFuelQuotaCacheOnce, probeFleetNodesForBridge } from './src/remote-compute.ts'; await Promise.allSettled([refreshFuelQuotaCacheOnce(undefined, { force: true }), probeFleetNodesForBridge(process.env.OPL_BRIDGE_STATE_DIR)]);"
                _ = await Task.detached(priority: .userInitiated) {
                    EmbeddedLifecycle.captureProcessOutput(nodeExe, arguments: ["--input-type=module", "-e", script], environment: baseEnv, currentDirectoryURL: companionDir, timeoutSeconds: 15.0)
                }.value
            }
            guard let self else { return }
            if self.state.enabledPlugins.contains(.pulseFuel) { try? self.bus.enqueueAction(.init(targetSlot: .agent, action: "refresh_fuel")) }
            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed < 0.55 { try? await Task.sleep(nanoseconds: UInt64((0.55 - elapsed) * 1_000_000_000)) }
            self.refreshHostSettings(); self.reconcile(self.bus.readPreferences()); self.isManualRefreshing = false
        }
    }

    private func scheduleImmediateBridgeProbe(delays: [Double]) {
        guard let nodeExe = bundledNode else { return }
        let companionDir = companion, bridgeStateDir = stateDir
        Task { @MainActor [weak self] in
            var prev = 0.0
            for target in delays {
                try? await Task.sleep(nanoseconds: UInt64(max(0.1, target - prev) * 1_000_000_000))
                prev = target
                guard let self, FileManager.default.isExecutableFile(atPath: nodeExe.path) else { continue }
                let proc = self.makeProcess(nodeExe, ["--input-type=module", "-e", "import { probeFleetNodesForBridge } from './src/remote-compute.ts'; await probeFleetNodesForBridge(process.env.OPL_BRIDGE_STATE_DIR);"])
                proc.currentDirectoryURL = companionDir
                var env = proc.environment ?? [:]; env["OPL_BRIDGE_STATE_DIR"] = bridgeStateDir
                proc.environment = env; proc.standardOutput = FileHandle.nullDevice; proc.standardError = FileHandle.nullDevice
                try? proc.run()
            }
        }
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        let symbol = state.hasAttentionWarning ? "exclamationmark.triangle.fill" : state.statusSymbolName
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "OPL Fleet Bridge") {
            image.isTemplate = true
            button.image = OPLMenuBarUpdateBadge.badgedImage(base: image, hasUpdate: updater.hasAvailableUpdate)
        }
        button.title = state.stripText.isEmpty ? "" : " \(state.stripText)"
        button.imagePosition = state.stripText.isEmpty ? .imageOnly : .imageLeading
        let tip = updater.tooltip(base: "OPL Fleet Bridge")
        if button.toolTip != tip { button.toolTip = tip }
    }

    @objc private func togglePopover() {
        if let event = NSApp.currentEvent, event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showStatusContextMenu(); return
        }
        if popover.isShown { popover.performClose(nil) } else { openPopover() }
    }

    private func showStatusContextMenu() {
        refreshHostSettings()
        let menu = NSMenu(); menu.autoenablesItems = false
        let hostEnabled = state.enabledPlugins.contains(.fleetHost)
        addMenuItem("打开舰桥总控面板", action: #selector(openPopoverFromMenu), to: menu)
        if !servicePlugins.statuses.isEmpty { addMenuItem("本机服务插件面板", action: #selector(openServicesTabFromMenu), to: menu) }
        let webUI = servicePlugins.statuses.filter { $0.resolvedWebURL != nil }
        if !webUI.isEmpty {
            let sub = NSMenu(); sub.autoenablesItems = false
            for p in webUI {
                let marker = !p.enabled ? "○" : (p.state == .healthy ? "●" : (p.state == .stopped ? "○" : "⚠"))
                let item = addMenuItem("\(marker) \(p.resolvedWebChipTitle)", action: #selector(openServicePluginWebUIFromMenu(_:)), to: sub)
                item.representedObject = p.id; item.toolTip = p.webURL
            }
            addSubmenu("打开本机 Web UI", sub, to: menu)
        }
        addHostMenuItem("打开舰队控制台 (⌘O)", "open_fleet_console", key: "o", to: menu)
        addHostMenuItem("打开算力矩阵视窗（Matrix）", "open_matrix_wall", key: "m", enabled: hostEnabled && daemonIsAlive(), to: menu)
        addHostMenuItem("打开 OPL Flow 看板", "open_flow_dashboard", to: menu)
        addMenuItem("插件管理中心…", action: #selector(openPluginCenterFromMenu), to: menu)
        if state.hostPayload?.geminiInstalled == true {
            let live = state.hostPayload?.geminiZeroPopupChannelLive == true
            addHostMenuItem(live ? "Gemini 免弹窗渠道：通畅 · 复制建议提示词" : "⚠ Gemini 免弹窗渠道：待就绪 · 复制建议提示词", "copy_gemini_zero_popup_prompt", checked: live, enabled: hostEnabled, to: menu)
        }
        menu.addItem(.separator())
        addHostMenuItem(fdaGranted ? "完全磁盘访问：已授权" : "⚠ 授予完全磁盘访问权限…", "open_fda_settings", checked: fdaGranted, enabled: hostEnabled, to: menu)
        addHostMenuItem(screenRecordingGranted ? "屏幕录制（远程桌面）：已授权" : "⚠ 授予屏幕录制权限（远程桌面）…", "prompt_screen_recording", checked: screenRecordingGranted, to: menu)
        addHostMenuItem("无人值守全自动放行（AX）", "set_auto_approve", arguments: ["enabled": String(!autoApproveEnabled)], checked: autoApproveEnabled, enabled: hostEnabled, to: menu)
        addHostMenuItem(accessibilityTitle, "prompt_accessibility", checked: axTrusted, enabled: hostEnabled, to: menu)

        let policies = NSMenu()
        for (policy, label) in [("unattended", "免审"), ("strict", "严格确认")] {
            addHostMenuItem("\(policy) · \(label)", "set_mcp_policy", arguments: ["policy": policy], checked: mcpPolicy == policy, enabled: hostEnabled, to: policies)
        }
        policies.addItem(.separator())
        addHostMenuItem(state.hostPayload?.geminiInstalled == true ? "一键自动配置 Gemini 与本机 MCP" : "一键自动配置本机 MCP", "provision_mcp", enabled: hostEnabled && !provisioningMcp, to: policies)
        addSubmenu(mcpPolicyTitle, policies, to: menu)

        let presets = NSMenu()
        for (preset, label) in [("default", "默认全部（Runner + Remote + Desktop）"), ("remote_only", "Remote Compute Only（仅本机/远端算力）")] {
            addHostMenuItem(label, "set_gemini_mcp_preset", arguments: ["preset": preset], checked: geminiMcpPreset == preset, enabled: hostEnabled && !provisioningMcp, to: presets)
        }
        addSubmenu(geminiMcpPresetTitle, presets, to: menu)

        let paths = NSMenu()
        for (kind, title) in Self.mcpPaths {
            addHostMenuItem(title, "copy_mcp_path", arguments: ["kind": kind], enabled: hostEnabled && (kind != "http" || daemonIsAlive()), to: paths)
        }
        addSubmenu("复制 MCP 路径与地址", paths, to: menu)

        let power = NSMenu(); power.autoenablesItems = false
        for mode in FleetBridgeKeepAwakeMode.allCases {
            let item = addMenuItem(mode.menuTitle, action: #selector(selectKeepAwakeModeFromMenu(_:)), to: power)
            item.representedObject = mode.rawValue; item.state = state.keepAwakeMode == mode ? .on : .off
        }
        power.addItem(.separator())
        let hint = NSMenuItem(title: "仅防系统空闲休眠（允许息屏）；无外显合盖防睡可搭配 Amphetamine", action: nil, keyEquivalent: ""); hint.isEnabled = false
        power.addItem(hint)
        addSubmenu("休眠与保活策略", power, to: menu)

        addHostMenuItem("开机自动启动", "toggle_launch_at_login", checked: launchAtLogin, to: menu)
        menu.addItem(.separator())
        addHostMenuItem("重启宿主守护服务", "restart_daemon", key: "r", enabled: hostEnabled, to: menu)
        addHostMenuItem("查看守护进程日志", "open_daemon_logs", key: "l", enabled: hostEnabled, to: menu)
        addMenuItem("检查更新…", action: #selector(checkForUpdatesFromMenu), key: "u", to: menu)
        menu.addItem(.separator())
        addMenuItem("退出 OPL Fleet Bridge", action: #selector(quitFromMenu), key: "q", to: menu)
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil
    }

    private func addSubmenu(_ title: String, _ submenu: NSMenu, to parent: NSMenu) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        parent.addItem(item)
    }

    @discardableResult
    private func addMenuItem(_ title: String, action: Selector, key: String = "", to menu: NSMenu) -> NSMenuItem {
        menu.autoenablesItems = false
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        menu.addItem(item)
        return item
    }

    private func addHostMenuItem(_ title: String, _ action: String, key: String = "", arguments: [String: String] = [:], checked: Bool = false, enabled: Bool = true, to menu: NSMenu) {
        let item = addMenuItem(title, action: #selector(runHostMenuAction(_:)), key: key, to: menu)
        item.representedObject = FleetBridgeActionCommand(targetSlot: .host, action: action, arguments: arguments)
        item.state = checked ? .on : .off
        item.isEnabled = enabled
    }

    @objc private func runHostMenuAction(_ item: NSMenuItem) {
        guard let cmd = item.representedObject as? FleetBridgeActionCommand else { return }
        send(cmd)
        if actionError != nil || cmd.action == "provision_mcp" || cmd.action == "restart_daemon" { openPopover() }
    }

    @objc private func openPopoverFromMenu() { openPopover() }
    @objc private func openServicesTabFromMenu() { openTab(.services) }
    @objc private func openServicePluginWebUIFromMenu(_ item: NSMenuItem) { if let id = item.representedObject as? String { servicePlugins.openWebUI(id: id) } }
    @objc private func selectKeepAwakeModeFromMenu(_ item: NSMenuItem) {
        if let raw = item.representedObject as? String, let mode = FleetBridgeKeepAwakeMode(rawValue: raw) { selectKeepAwakeMode(mode) }
    }
    @objc private func checkForUpdatesFromMenu() { updater.checkForUpdates() }
    func requestUserQuit() {
        _ = try? selfGuardian.recordStoppedByUser(expectedEpoch: lifecycleEpoch > 0 ? lifecycleEpoch : nil, expectedPid: getpid())
        NSApp.terminate(nil)
    }
    @objc private func quitFromMenu() { requestUserQuit() }
    @objc private func openPluginCenterFromMenu() {
        selectedTab = .fuel; openPopover()
        NotificationCenter.default.post(name: .fleetBridgeOpenPluginCenter, object: nil)
    }

    private func openTab(_ tab: FleetBridgeTab) {
        selectedTab = tab; openPopover()
        NotificationCenter.default.post(name: state.availableTabs.contains(tab) ? .fleetBridgeOpenTab : .fleetBridgeOpenPluginCenter, object: nil)
    }

    private func openPopover() {
        guard !popover.isShown, let button = statusItem?.button else { return }
        popoverHeightLimit = FleetBridgeUnifiedPopover<EmptyView>.computePopoverHeightLimit(screen: button.window?.screen)
        refreshHostSettings()
        servicePlugins.refreshNow { [weak self] in if let self { self.reconcile(self.bus.readPreferences()) } }
        reconcile(bus.readPreferences())
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { openPopover(); return true }

    func applicationWillTerminate(_ notification: Notification) {
        isQuitting = true
        powerManager.stop()
        if autoApproverRunning { geminiDispatcher.stop(); autoApprover.stop(); autoApproverRunning = false }
        servicePlugins.stopAllManagedProcesses()
        FleetConsoleWindowController.shared.closeIfOpen()
        MatrixViewportWindowController.shared.closeIfOpen()
        timer?.invalidate()
        for plugin in FleetBridgePluginID.allCases where plugin != .fleetHost { stop(plugin) }
        bus.removeSlot(.bridge)
    }
}

private extension String { var nonEmpty: String? { isEmpty ? nil : self } }

struct BridgeView: View {
    @ObservedObject var app: BridgeApp

    var body: some View {
        let geminiInstalled = app.state.hostPayload?.geminiInstalled == true
        FleetBridgeUnifiedPopover(
            state: app.state, selectedTab: $app.selectedTab, updater: app.updater, appName: "OPL Fleet Bridge",
            notificationsEnabled: app.notificationsEnabled, onSendAction: app.send, onToggleCooperation: { _ in },
            onSelectStripMode: app.selectStripMode, onSelectKeepAwakeMode: app.selectKeepAwakeMode,
            onToggleNotifications: app.setNotifications, onRefresh: { app.triggerManualRefresh() },
            onQuit: { app.requestUserQuit() }, isRefreshing: app.isManualRefreshing,
            preferencesBus: app.bus, pluginStatus: app.pluginStatus, onPluginsChanged: app.reconcile,
            onToggleServicePlugin: { id, en in app.servicePlugins.setEnabled(id: id, enabled: en) { app.reconcile(app.bus.readPreferences()) } },
            onRestartServicePlugin: { id in app.servicePlugins.restart(id: id) { app.reconcile(app.bus.readPreferences()) } },
            onRunServicePluginNow: { id in app.servicePlugins.runNow(id: id) { app.reconcile(app.bus.readPreferences()) } },
            onOpenServicePluginWebUI: { app.servicePlugins.openWebUI(id: $0) },
            onOpenServicePluginLog: { app.servicePlugins.openLog(id: $0) },
            onOpenServicePluginsFolder: { app.servicePlugins.openPluginsFolder() },
            actionMessage: app.actionMessage, actionError: app.actionError,
            onDismissActionMessage: { app.clearActionMessage() }, onDismissActionError: { app.clearActionError() },
            maxPopoverHeight: app.popoverHeightLimit
        ) {
            let hostEnabled = app.state.enabledPlugins.contains(.fleetHost)
            Button("打开舰队控制台 (⌘O)") { app.hostAction("open_fleet_console") }.keyboardShortcut("o", modifiers: .command)
            Button("打开算力矩阵视窗（Matrix）") { app.hostAction("open_matrix_wall") }.disabled(app.state.hostPayload?.daemonAlive != true)
            if geminiInstalled {
                let live = app.state.hostPayload?.geminiZeroPopupChannelLive == true
                Button(live ? "● Gemini 免弹窗渠道通畅 · 复制建议提示词" : "⚠ Gemini 免弹窗渠道待就绪 · 复制建议提示词") {
                    app.hostAction("copy_gemini_zero_popup_prompt")
                }.disabled(!hostEnabled)
            }
            if app.state.onboardingDismissed {
                Button(geminiInstalled ? "展开本机权限与免弹窗引导卡" : "展开本机权限引导卡") {
                    app.send(FleetBridgeActionCommand(targetSlot: .bridge, action: "reset_onboarding"))
                }
            }
            Divider()
            Button("重启宿主守护服务") { app.hostAction("restart_daemon") }.disabled(!hostEnabled)
            if hostEnabled {
                Button(app.fdaGranted ? "✓ 完全磁盘访问：已授权" : "⚠ 授予完全磁盘访问权限…") { app.hostAction("open_fda_settings") }
            }
            Button(app.screenRecordingGranted ? "✓ 屏幕录制（远程桌面）：已授权" : "⚠ 授予屏幕录制权限（远程桌面）…") { app.hostAction("prompt_screen_recording") }
            Toggle("开机自动启动", isOn: Binding(get: { app.launchAtLogin }, set: { _ in app.hostAction("toggle_launch_at_login") }))
            Divider()
            Toggle("无人值守全自动放行（AX）", isOn: Binding(get: { app.autoApproveEnabled }, set: { app.hostAction("set_auto_approve", ["enabled": String($0)]) })).disabled(!hostEnabled)
            Button(app.accessibilityTitle) { app.hostAction("prompt_accessibility") }.disabled(!hostEnabled)
            Menu(app.mcpPolicyTitle) {
                ForEach(["unattended", "strict"], id: \.self) { policy in
                    Toggle(policy == "strict" ? "strict · 严格确认" : "unattended · 免审", isOn: Binding(get: { app.mcpPolicy == policy }, set: { _ in app.hostAction("set_mcp_policy", ["policy": policy]) }))
                }
                Divider()
                Button(geminiInstalled ? "一键自动配置 Gemini 与本机 MCP" : "一键自动配置本机 MCP") { app.hostAction("provision_mcp") }.disabled(app.provisioningMcp)
            }.disabled(!hostEnabled)
            Menu(app.geminiMcpPresetTitle) {
                ForEach(["default", "remote_only"], id: \.self) { preset in
                    Toggle(preset == "remote_only" ? "Remote Compute Only（仅本机/远端算力）" : "默认全部（Runner + Remote + Desktop）",
                           isOn: Binding(get: { app.geminiMcpPreset == preset }, set: { _ in app.hostAction("set_gemini_mcp_preset", ["preset": preset]) }))
                        .disabled(app.provisioningMcp)
                }
            }.disabled(!hostEnabled)
            Menu("复制 MCP 路径与地址") {
                ForEach(BridgeApp.mcpPaths, id: \.0) { kind, title in
                    Button(title) { app.hostAction("copy_mcp_path", ["kind": kind]) }.disabled(kind == "http" && app.state.hostPayload?.daemonAlive != true)
                }
            }.disabled(!hostEnabled)
            Divider()
            Button("查看守护进程日志") { app.hostAction("open_daemon_logs") }.disabled(!hostEnabled)
        }
    }
}

let bridgeCLIArguments = CommandLine.arguments
if bridgeCLIArguments.contains(FleetBridgeSelfGuardian.guardianCheckFlag) {
    exit(FleetBridgeSelfGuardian(bus: FleetBridgeBus()).runCLICheck())
}
if let markIndex = bridgeCLIArguments.firstIndex(of: FleetBridgeSelfGuardian.markUpdatingFlag) {
    let rawLease = (markIndex + 1 < bridgeCLIArguments.count) ? TimeInterval(bridgeCLIArguments[markIndex + 1]) : nil
    _ = try? FleetBridgeSelfGuardian(bus: FleetBridgeBus()).markUpdating(leaseDuration: rawLease ?? FleetBridgeSelfGuardian.defaultUpdatingLeaseSeconds)
    exit(0)
}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    let delegate = BridgeApp()
    application.delegate = delegate
    withExtendedLifetime(delegate) { application.run() }
}
