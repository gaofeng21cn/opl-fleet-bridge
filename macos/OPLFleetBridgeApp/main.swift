import AppKit
import ApplicationServices
import CoreGraphics
import ServiceManagement
import Darwin
import BridgePanels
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
    private var helpers: [FleetBridgePluginID: Process] = [:]
    private var retryAfter: [FleetBridgePluginID: Date] = [:]
    private var helperErrors: [FleetBridgePluginID: String] = [:]
    private var pendingLegacyExit: Set<pid_t> = []
    private var checkedLegacyLinkService = false
    private var retiringLegacyLinkService = false
    private var gatewayWindow: Process?
    private var identityWriteInProgress = false
    private var bridgeDelivery: Task<Void, Never>?
    private var hostWork: Task<Void, Never>?
    private var provisioningWork: Task<Void, Never>?
    private var restartWork: Task<Void, Never>?
    private var manualRefreshTask: Task<Void, Never>?
    private var actionMessageDismissTask: Task<Void, Never>?
    private var isQuitting = false
    private var pendingDaemonRestart = false
    private var restartingDaemonPIDs: (daemon: pid_t?, host: pid_t?)?
    private var stoppingHelpers: [FleetBridgePluginID: pid_t] = [:]
    private var observedFdaGranted: Bool?
    private var initialNotificationSeedDone = false
    private var seenNotificationIds = BoundedDeduplicationSet<String>(capacity: 256)
    private var lastHeartbeatPublishedAt: Date = .distantPast
    private var lastHostSettingsProbedAt: Date = .distantPast
    private var lastDiskBuildProbedAt: Date = .distantPast
    private var lastNotificationFileMtime: Date? = nil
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
        let managed = FleetBridgeRuntime.managedNodePaths(home: home)
        let nvmBase = "\(home)/.nvm/versions/node"
        let nvmCandidates = ((try? fm.contentsOfDirectory(atPath: nvmBase)) ?? [])
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            .map { "\(nvmBase)/\($0)/bin/node" }
        let candidates = [ProcessInfo.processInfo.environment["OPL_FLEET_BRIDGE_NODE_BIN"]]
            .compactMap { $0 } + managed + [
                "/opt/homebrew/opt/node@24/bin/node",
                "/opt/homebrew/bin/node",
                "/usr/local/bin/node",
                "\(home)/.volta/bin/node",
            ] + nvmCandidates
        return candidates.first(where: { fm.isExecutableFile(atPath: $0) }).map { URL(fileURLWithPath: $0) }
    }
    private var bundledCrossDeskHost: URL? {
        let fm = FileManager.default
        let bundled = contents.appendingPathComponent("Helpers/opl-crossdesk-host")
        if fm.isExecutableFile(atPath: bundled.path) { return bundled }
        return nil
    }
    private var gatewayExecutable: URL {
        contents.appendingPathComponent("Helpers/OPL Gateway Companion.app/Contents/MacOS/CodexModelManager")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        ProcessInfo.processInfo.disableAutomaticTermination("OPL Fleet Bridge")
        signalSource = EmbeddedLifecycle.terminateApplicationOnSignal()
        powerManager.start()
        autoApprover.onStateChange = { [weak self] in
            self?.syncAutoApproverPublishedState()
        }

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
        let runningVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let runningBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        if Bundle.main.bundleURL.pathExtension == "app" {
            lifecycleEpoch = (try? selfGuardian.beginActiveSession(
                pid: getpid(),
                bundlePath: bundlePath,
                appVersion: runningVersion,
                appBuild: runningBuild
            ))?.epoch ?? 0
            if bundlePath == FleetBridgeRuntime.installedBundlePath {
                let guardian = selfGuardian
                Task.detached(priority: .utility) {
                    guardian.ensureGuardianLaunchAgentInstalled(bundlePath: bundlePath)
                }
            }
        }
        publishHeartbeat()
        cleanupResidualHelpers()
        directoryWatcher = FleetBridgeDirectoryWatcher(bus: bus) { [weak self] in
            guard let self else { return }
            self.reconcile(self.bus.readPreferences())
        }
        if Bundle.main.bundleURL.pathExtension == "app" {
            _ = try? OPLPaths.adoptKnownLegacyDirectories(slug: "opl-fleet-bridge")
            _ = OPLPaths.pruneLogs(slug: "opl-fleet-bridge")
            _ = OPLLegacyHygiene.sweepStaleApplicationStaging()
        }
        retireLegacyPanels()
        repairLegacyCodexSyncService()
        if bundledNode == nil {
            Task.detached(priority: .utility) {
                _ = FleetBridgeRuntime.ensureManagedNodeIfMissing(minMajor: 24, minMinor: 0)
            }
        }
        tick()
        if let pendingURLTab {
            openTab(pendingURLTab)
            self.pendingURLTab = nil
        }
        if pendingOpenMatrix {
            pendingOpenMatrix = false
            openMatrixViewport()
        }
        if let queuedConsoleTab = pendingOpenConsoleTab {
            pendingOpenConsoleTab = nil
            openFleetConsole(tab: queuedConsoleTab)
        }
        if !pendingMatrixURLs.isEmpty {
            let queued = pendingMatrixURLs
            pendingMatrixURLs.removeAll()
            for url in queued {
                handleMatrixDeepLink(url)
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.scheme?.lowercased() == MatrixDeepLinkRouter.scheme {
                if statusItem == nil {
                    pendingMatrixURLs.append(url)
                } else {
                    handleMatrixDeepLink(url)
                }
                continue
            }
            if url.scheme?.lowercased() == "opl-fleet-bridge", url.host?.lowercased() == "matrix" {
                if statusItem == nil {
                    pendingOpenMatrix = true
                } else {
                    openMatrixViewport()
                }
                continue
            }
            if url.scheme?.lowercased() == "opl-fleet-bridge", url.host?.lowercased() == "console" {
                let queryTab = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?
                    .first(where: { $0.name == "tab" })?
                    .value
                    .flatMap(FleetGPUConsoleTab.init(rawValue:))
                if statusItem == nil {
                    pendingOpenConsoleTab = .some(queryTab)
                } else {
                    openFleetConsole(tab: queryTab)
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

    private func handleMatrixDeepLink(_ url: URL) {
        switch MatrixDeepLinkRouter.parseRoute(from: url) {
        case .failure(let error):
            reportMatrixDeepLinkFailure(error.userFacingMessage)
        case .success(.review(let episodeKey)):
            switch MatrixDeepLinkRouter.buildReviewConsoleURL(episodeKey: episodeKey) {
            case .success(let reviewURL):
                NSWorkspace.shared.open(reviewURL)
            case .failure(let error):
                reportMatrixDeepLinkFailure(error.userFacingMessage)
            }
        case .success(.reveal(let episodeKey)):
            Task { @MainActor [weak self] in
                let resolved = await MatrixDeepLinkRouter.resolveRevealTargetURL(episodeKey: episodeKey)
                switch resolved {
                case .success(let targetURL):
                    NSWorkspace.shared.activateFileViewerSelecting([targetURL])
                case .failure(let error):
                    self?.reportMatrixDeepLinkFailure(error.userFacingMessage)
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
        let shouldOwnApprover = !isQuitting && !legacyHost && preferences.isPluginEnabled(.fleetHost)
        if shouldOwnApprover && !autoApproverRunning {
            autoApproverRunning = true
            autoApprover.start(autoPromptOnFirstLaunch: false)
            geminiDispatcher.start()
            syncAutoApproverPublishedState()
        } else if !shouldOwnApprover && autoApproverRunning {
            geminiDispatcher.stop()
            autoApprover.stop()
            autoApproverRunning = false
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
        retireDormantLegacyBundlesIfSafe()
    }

    private func retireDormantLegacyBundlesIfSafe() {
        guard !retiredDormantLegacyBundles,
              Bundle.main.bundleURL.path == "/Applications/OPL Fleet Bridge.app",
              !hasLegacyHost else { return }
        if let pid = daemonMetadata?.pid, let script = daemonScript(pid: pid),
           script.hasPrefix(FleetBridgeRuntime.legacyHostPath) {
            return
        }
        retiredDormantLegacyBundles = true
        let fm = FileManager.default
        let candidates = [
            "/Applications/OPL Fleet Host.app",
            "/Applications/OPL Fleet Agent.app",
            "/Applications/OPL Fleet Link.app",
            "/Applications/OPL Gateway Companion.app",
        ]
        for path in candidates where fm.fileExists(atPath: path) {
            let bundleURL = URL(fileURLWithPath: path)
            if let bundle = Bundle(url: bundleURL), let id = bundle.bundleIdentifier {
                let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                    .contains { !$0.isTerminated && $0.bundleURL?.path == path }
                if running { continue }
            }
            try? fm.trashItem(at: bundleURL, resultingItemURL: nil)
        }
    }

    private func retireLegacyLinkServiceAsyncIfNeeded() {
        guard Bundle.main.bundleURL.path == "/Applications/OPL Fleet Bridge.app" else {
            checkedLegacyLinkService = true
            return
        }
        guard !checkedLegacyLinkService, !retiringLegacyLinkService else { return }
        let label = "com.onepersonlab.link-host"
        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
        guard let data = try? Data(contentsOf: plist),
              let config = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let args = config["ProgramArguments"] as? [String],
              args.prefix(2).contains(where: { $0.hasPrefix("/Applications/OPL Fleet Link.app/Contents/") })
        else {
            checkedLegacyLinkService = true
            return
        }
        retiringLegacyLinkService = true
        let uid = getuid()
        let env = makeProcess(URL(fileURLWithPath: "/bin/launchctl"), [], embedded: false).environment
        Task.detached(priority: .utility) { [weak self] in
            let result = EmbeddedLifecycle.captureProcessOutput(
                URL(fileURLWithPath: "/bin/launchctl"),
                arguments: ["bootout", "gui/\(uid)", plist.path],
                environment: env,
                timeoutSeconds: 10.0
            )
            var moveError: Error?
            if result != nil {
                let backup = plist.deletingPathExtension().appendingPathExtension("plist.opl-fleet-bridge-disabled")
                if !FileManager.default.fileExists(atPath: backup.path) {
                    do {
                        try FileManager.default.moveItem(at: plist, to: backup)
                    } catch {
                        moveError = error
                    }
                }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.retiringLegacyLinkService = false
                if let moveError {
                    self.helperErrors[.fleetLink] = "旧版远控服务切换失败 · \(moveError.localizedDescription)"
                    self.retryAfter[.fleetLink] = Date().addingTimeInterval(10)
                } else if result == nil {
                    self.helperErrors[.fleetLink] = "旧版远控服务切换超时或失败"
                    self.retryAfter[.fleetLink] = Date().addingTimeInterval(10)
                } else {
                    self.checkedLegacyLinkService = true
                    self.reconcile(self.bus.readPreferences())
                }
            }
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
              !isQuitting,
              !selfRelaunchInFlight,
              !diskBuildProbeInFlight,
              now.timeIntervalSince(lastDiskBuildProbedAt) >= 15.0,
              !popover.isShown,
              !MatrixViewportWindowController.shared.isWindowOpen,
              !FleetConsoleWindowController.shared.isWindowOpen,
              activeJobCount() == 0
        else {
            return
        }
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
                    bundlePath: bundlePath,
                    runningBuild: runningBuild,
                    onDiskBuild: onDiskBuild,
                    onDiskExecutableExists: execExists,
                    isQuitting: self.isQuitting,
                    isPopoverShown: self.popover.isShown,
                    isMatrixWindowOpen: MatrixViewportWindowController.shared.isWindowOpen,
                    isConsoleWindowOpen: FleetConsoleWindowController.shared.isWindowOpen,
                    activeJobCount: self.activeJobCount()
                ) else {
                    return
                }
                self.performHotUpgradeSelfRelaunch(bundlePath: bundlePath)
            }
        }
    }

    private func performHotUpgradeSelfRelaunch(bundlePath: String) {
        guard !selfRelaunchInFlight, !isQuitting else { return }
        guard let lockFd = selfGuardian.tryAcquireHotUpgradeRelaunchLock(
            bundlePath: bundlePath,
            leaseDuration: 30.0
        ) else {
            return
        }
        hotUpgradeRelaunchLockFd = lockFd
        selfRelaunchInFlight = true
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        launcher.arguments = [
            "-c",
            "i=0; while kill -0 \"$2\" 2>/dev/null && [ $i -lt 25 ]; do sleep 0.2; i=$((i+1)); done; /usr/bin/open -g \"$1\" >/dev/null 2>&1",
            "--",
            bundlePath,
            "\(getpid())",
        ]
        launcher.standardInput = FileHandle.nullDevice
        launcher.standardOutput = FileHandle.nullDevice
        launcher.standardError = FileHandle.nullDevice
        do {
            try launcher.run()
        } catch {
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
        if now.timeIntervalSince(lastHostSettingsProbedAt) >= 5.0 {
            refreshHostSettings()
        }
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
                    if slot == .host && (self.hasLegacyHost || !self.state.enabledPlugins.contains(.fleetHost)) {
                        throw CancellationError()
                    }
                    self.send(command)
                    let work = [self.hostWork, self.provisioningWork, self.restartWork]
                    for task in work { await task?.value }
                    try Task.checkCancellation()
                    if self.actionError != nil { throw FleetBridgeBus.DeliveryError.rejected }
                }
            }
        }
    }

    private var hasLegacyHost: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "io.github.gaofeng21cn.opl-fleet-host")
            .filter {
                !$0.isTerminated
                    && $0.bundleURL?.path.hasPrefix(contents.path + "/") != true
                    && $0.executableURL?.lastPathComponent != "OPLFleetBridgeMigrator"
            }.isEmpty
    }

    private struct DaemonMetadata: Decodable {
        let pid: Int32
        let version: String?
        let http_mcp_url: String?
    }

    private struct ProvisionSummaryFile: Decodable {
        struct GeminiReadiness: Decodable {
            let installed: Bool
            let mcp_configured: Bool
            let connectors_enabled: Bool
            let skill_installed: Bool
            let sandbox_host_exec_ready: Bool
            let gemini_supervisor_plugin_installed: Bool?
            let gemini_ax_dispatcher_ready: Bool?
        }
        let gemini_readiness: GeminiReadiness?
    }

    private func readGeminiReadiness() -> ProvisionSummaryFile.GeminiReadiness? {
        let candidates = [
            URL(fileURLWithPath: stateDir).appendingPathComponent("mcp-provision.json"),
            hostSettings.appendingPathComponent("mcp-provision.json"),
        ]
        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode(ProvisionSummaryFile.self, from: data),
               let readiness = decoded.gemini_readiness {
                return readiness
            }
        }
        return nil
    }

    private var daemonMetadata: DaemonMetadata? {
        let url = URL(fileURLWithPath: stateDir).appendingPathComponent("daemon.json")
        return (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(DaemonMetadata.self, from: $0) }
    }

    private func daemonIsAlive() -> Bool {
        daemonMetadata.map { FleetBridgeBus.isProcessAlive($0.pid) } ?? false
    }

    fileprivate func hasFullDiskAccess() -> Bool { fdaGranted }

    private func daemonScript(pid: pid_t) -> String? {
        guard let executable = FleetBridgeRuntime.executablePath(pid: pid),
              URL(fileURLWithPath: executable).lastPathComponent == "node" else { return nil }
        return FleetBridgeRuntime.arguments(pid: pid).dropFirst()
            .first(where: { !$0.hasPrefix("-") })
            .flatMap { $0.hasPrefix("/") && $0.hasSuffix("/agent-daemon.ts") ? $0 : nil }
    }

    private func helperPath(_ plugin: FleetBridgePluginID, pid: pid_t) -> String? {
        guard let path = FleetBridgeRuntime.executablePath(pid: pid) else { return nil }
        if let current = helpers[plugin], current.isRunning, current.processIdentifier == pid { return path }
        switch plugin {
        case .pulseFuel:
            return FleetBridgeRuntime.isRecognizedHelperExecutablePath(
                path, executableName: "OPLPulseFuelPlugin", helperBundleName: "OPL Pulse Fuel.app"
            ) ? path : nil
        case .fleetLink:
            return FleetBridgeRuntime.isRecognizedHelperExecutablePath(
                path, executableName: "OPLFleetLinkPlugin", helperBundleName: "OPL Fleet Link.app"
            ) ? path : nil
        case .fleetHost:
            return FleetBridgeRuntime.isRecognizedHelperExecutablePath(
                path, executableName: "OPLFleetHostPlugin", helperBundleName: "OPL Fleet Host.app"
            ) ? path : nil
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
        let pid = meta.pid
        guard let script = daemonScript(pid: pid),
              !script.hasPrefix(FleetBridgeRuntime.legacyHostPath) else { return false }
        if isOutdated(script) { return true }
        let bundlePath = Bundle.main.bundleURL.path
        if bundlePath == FleetBridgeRuntime.installedBundlePath,
           script.hasPrefix(bundlePath + "/Contents/"),
           let expectedVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
               .trimmingCharacters(in: .whitespacesAndNewlines),
           !expectedVersion.isEmpty,
           let runningVersion = meta.version?.trimmingCharacters(in: .whitespacesAndNewlines),
           !runningVersion.isEmpty,
           runningVersion != expectedVersion {
            return true
        }
        // After an atomic swap argv may retain the canonical path while the loaded Node binary moved.
        return FleetBridgeRuntime.executablePath(pid: pid).map {
            $0.hasSuffix("/Contents/Helpers/node") && isOutdated($0)
        } ?? false
    }

    private func activeJobCount() -> Int {
        struct Job: Decodable { let status: String; let pid: Int32?; let started_at: String? }
        let jobs = URL(fileURLWithPath: stateDir).appendingPathComponent("jobs")
        let files = (try? FileManager.default.contentsOfDirectory(at: jobs, includingPropertiesForKeys: nil)) ?? []
        return files.filter { file in
            guard file.pathExtension == "json", let data = try? Data(contentsOf: file),
                  let job = try? JSONDecoder().decode(Job.self, from: data) else { return false }
            return FleetBridgeRuntime.isJobActivelyRunning(status: job.status, pid: job.pid, startedAt: job.started_at)
        }.count
    }

    private func reconcileDaemonRestart(hostPid: pid_t?) -> String? {
        if let stopping = restartingDaemonPIDs {
            let daemonStopping = stopping.daemon.flatMap { daemonScript(pid: $0) } != nil
            let hostStopping = stopping.host.flatMap { helperPath(.fleetHost, pid: $0) } != nil
            guard !daemonStopping, !hostStopping else { return "正在重启宿主守护服务" }
            restartingDaemonPIDs = nil
            pendingDaemonRestart = false
            retryAfter[.fleetHost] = nil
            if helpers[.fleetHost]?.isRunning == false { helpers[.fleetHost] = nil }
            start(.fleetHost)
            clearActionMessage()
            return "正在启动"
        }
        guard pendingDaemonRestart else { return nil }
        guard activeJobCount() == 0 else { return "等待运行中任务完成后自动重启" }
        let daemonPid = daemonMetadata?.pid
        if let daemonPid, daemonScript(pid: daemonPid) != nil {
            guard kill(daemonPid, SIGTERM) == 0 || errno == ESRCH else {
                return "无法停止宿主守护服务"
            }
        }
        if actionMessage != nil { showActionMessage("正在重启宿主守护服务", autoDismissAfter: nil) }
        let oldHostPid = helpers[.fleetHost]?.processIdentifier ?? hostPid
        stop(.fleetHost)
        restartingDaemonPIDs = (daemonPid, oldHostPid)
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
                if plugin == .fleetHost {
                    pendingDaemonRestart = false
                    restartingDaemonPIDs = nil
                }
                continue
            }
            if let pid = stoppingHelpers[plugin] {
                if helperPath(plugin, pid: pid) != nil {
                    summaries[plugin] = "正在等待旧版退出"
                    continue
                }
                stoppingHelpers[plugin] = nil
            }
            let slotID = slot(for: plugin)
            let activePid = slots[slotID]?.pid
            let oldHelper = activePid.flatMap { helperPath(plugin, pid: $0) }.map(isOutdated) ?? false
            if plugin == .fleetHost, !legacyHost {
                if oldHelper || daemonMetadata.map({ isOutdatedDaemon($0) }) == true {
                    pendingDaemonRestart = true
                }
                if let summary = reconcileDaemonRestart(hostPid: activePid) {
                    summaries[plugin] = summary
                    continue
                }
            } else if helpers[plugin] == nil, oldHelper, let pid = activePid {
                stop(plugin)
                summaries[plugin] = "正在等待旧版退出"
                slots.removeValue(forKey: slotID)
                if helperPath(plugin, pid: pid) != nil { continue }
            }
            let managedHostPid = helpers[.fleetHost]?.processIdentifier
            if plugin == .fleetHost,
               FleetBridgeElection.shouldYieldHostPlugin(
                   legacyHostRunning: legacyHost,
                   activeHostSlot: slots[.host],
                   managedHostPid: managedHostPid
               )
            {
                if helpers[.fleetHost] != nil { stop(.fleetHost) }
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
                    retireLegacyLinkServiceAsyncIfNeeded()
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
        if !legacyHost, var hostSlot = slots[.host], var hostPayload = hostSlot.host {
            hostPayload.fdaGranted = fdaGranted
            hostPayload.accessibilityGranted = axTrusted
            hostPayload.screenRecordingGranted = screenRecordingGranted
            hostPayload.autoApproveEnabled = autoApproveEnabled
            hostPayload.autoApprovedCount = approvedCount
            if FleetBridgeRuntime.isGeminiAppInstalled() {
                if let readiness = readGeminiReadiness() {
                    hostPayload.geminiInstalled = true
                    hostPayload.geminiMcpConfigured = readiness.mcp_configured
                    hostPayload.geminiConnectorsEnabled = readiness.connectors_enabled
                    hostPayload.geminiSkillInstalled = readiness.skill_installed
                    hostPayload.geminiSandboxExecReady = readiness.sandbox_host_exec_ready
                    hostPayload.geminiSupervisorPluginInstalled = readiness.gemini_supervisor_plugin_installed ?? false
                    hostPayload.geminiAxDispatcherReady = (readiness.gemini_ax_dispatcher_ready ?? false) || (geminiDispatcher.isRunning && axTrusted)
                } else {
                    let fm = FileManager.default
                    let home = NSHomeDirectory()
                    hostPayload.geminiInstalled = true
                    hostPayload.geminiMcpConfigured = fm.fileExists(atPath: "\(home)/.gemini/config/mcp_config.json")
                    hostPayload.geminiConnectorsEnabled = hostPayload.geminiMcpConfigured
                    hostPayload.geminiSkillInstalled = fm.fileExists(atPath: "\(home)/.gemini/config/skills/zero-popup-exec/SKILL.md")
                    hostPayload.geminiSandboxExecReady = fm.fileExists(atPath: "\(stateDir)/bin/opl-host-exec")
                    hostPayload.geminiSupervisorPluginInstalled = fm.fileExists(atPath: "\(home)/.gemini/config/plugins/gemini-supervisor/plugin.json")
                    hostPayload.geminiAxDispatcherReady = geminiDispatcher.isRunning && axTrusted
                }
            } else {
                hostPayload.geminiInstalled = false
                hostPayload.geminiMcpConfigured = false
                hostPayload.geminiConnectorsEnabled = false
                hostPayload.geminiSkillInstalled = false
                hostPayload.geminiSandboxExecReady = false
                hostPayload.geminiSupervisorPluginInstalled = false
                hostPayload.geminiAxDispatcherReady = false
            }
            if hostPayload.lastError?.contains("完全磁盘访问") == true {
                hostPayload.lastError = nil
            }
            hostSlot.host = hostPayload
            slots[.host] = hostSlot
        }
        if summaries != pluginStatus { pluginStatus = summaries }
        let projected = FleetBridgeElection.evaluate(
            selfSlot: .bridge,
            preferences: preferences,
            slots: slots,
            servicePlugins: servicePlugins.statuses
        )
        if state != projected { state = projected }
        let activeHostJobs = max(0, projected.hostPayload?.localRunningJobs ?? 0)
            + max(0, projected.hostPayload?.remoteRunningJobs ?? 0)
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
            if let crossdeskHost = bundledCrossDeskHost {
                env["OPL_CROSSDESK_HOST_BIN"] = crossdeskHost.path
            }
        }
        process.environment = env
        return process
    }

    private func helperExecutable(bundleName: String, binaryName: String) -> URL {
        let flat = contents.appendingPathComponent("Helpers/\(binaryName)")
        if FileManager.default.isExecutableFile(atPath: flat.path) { return flat }
        return contents.appendingPathComponent("Helpers/\(bundleName)/Contents/MacOS/\(binaryName)")
    }

    private func start(_ plugin: FleetBridgePluginID) {
        let executable: URL
        let args: [String]
        switch plugin {
        case .pulseFuel:
            executable = helperExecutable(bundleName: "OPL Pulse Fuel.app", binaryName: "OPLPulseFuelPlugin")
            args = []
        case .fleetLink:
            executable = helperExecutable(bundleName: "OPL Fleet Link.app", binaryName: "OPLFleetLinkPlugin")
            args = []
        case .gateway:
            executable = gatewayExecutable
            args = ["--bridge-worker"]
        case .fleetHost:
            executable = helperExecutable(bundleName: "OPL Fleet Host.app", binaryName: "OPLFleetHostPlugin")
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
        if let process = helpers[plugin] {
            if process.isRunning { process.terminate() }
            removeOwnedSlot(plugin, pid: process.processIdentifier)
        } else if let pid = bus.readActiveSlots()[slot(for: plugin)]?.pid,
                  helperPath(plugin, pid: pid) != nil,
                  kill(pid, SIGTERM) == 0 || errno == ESRCH {
            stoppingHelpers[plugin] = pid
            removeOwnedSlot(plugin, pid: pid)
        }
        if plugin == .gateway, let gatewayWindow, gatewayWindow.isRunning { gatewayWindow.terminate() }
        retryAfter[plugin] = nil
    }

    func showActionMessage(_ message: String, autoDismissAfter seconds: TimeInterval? = 5.0) {
        actionMessageDismissTask?.cancel()
        actionMessageDismissTask = nil
        actionError = nil
        actionMessage = message
        guard let seconds, seconds > 0 else { return }
        actionMessageDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self, self.actionMessage == message else { return }
            self.actionMessage = nil
        }
    }

    func showActionError(_ error: String) {
        actionMessageDismissTask?.cancel()
        actionMessageDismissTask = nil
        actionMessage = nil
        actionError = error
    }

    func clearActionMessage() {
        actionMessageDismissTask?.cancel()
        actionMessageDismissTask = nil
        actionMessage = nil
    }

    func clearActionError() {
        actionError = nil
    }

    func clearActionBanners() {
        clearActionMessage()
        clearActionError()
    }

    func popoverDidClose(_ notification: Notification) {
        clearActionBanners()
    }

    func selectStripMode(_ mode: FleetBridgeStripMode) {
        var preferences = bus.readPreferences()
        preferences.stripMode = mode
        do {
            try bus.writePreferences(preferences)
            reconcile(preferences)
        } catch {
            showActionError(error.localizedDescription)
        }
    }

    func selectKeepAwakeMode(_ mode: FleetBridgeKeepAwakeMode) {
        var preferences = bus.readPreferences()
        preferences.keepAwakeMode = mode
        do {
            try bus.writePreferences(preferences)
            reconcile(preferences)
            showActionMessage("已切换为「\(mode.shortTitle)」")
        } catch {
            showActionError(error.localizedDescription)
        }
    }

    func setOnboardingDismissed(_ dismissed: Bool) {
        var preferences = bus.readPreferences()
        preferences.onboardingDismissed = dismissed
        do {
            try bus.writePreferences(preferences)
            reconcile(preferences)
        } catch {
            showActionError(error.localizedDescription)
        }
    }

    func setNotifications(_ enabled: Bool) {
        FleetBridgeNotificationRouter.shared.notificationsEnabled = enabled
        notificationsEnabled = enabled
        if enabled { FleetBridgeNotificationRouter.shared.requestAuthorizationIfNeeded() }
    }

    func send(_ command: FleetBridgeActionCommand) {
        clearActionBanners()
        switch command.action {
        case "launch_agent_app": enablePlugin(.pulseFuel, tab: .fuel); return
        case "launch_link_app": enablePlugin(.fleetLink, tab: .link); return
        case "dismiss_onboarding": setOnboardingDismissed(true); return
        case "reset_onboarding": setOnboardingDismissed(false); return
        case "toggle_launch_at_login", "open_flow_dashboard", "open_fleet_console",
             "prompt_screen_recording", "open_screen_recording_settings",
             "prompt_accessibility", "open_accessibility_settings",
             "restart_gemini_app", "copy_gemini_zero_popup_prompt":
            handleHostAction(command)
            return
        default: break
        }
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
        guard command.targetSlot != .bridge else { return }
        do { try bus.enqueueAction(command) }
        catch { showActionError(error.localizedDescription) }
    }

    private func enablePlugin(_ plugin: FleetBridgePluginID, tab: FleetBridgeTab) {
        var preferences = bus.readPreferences()
        preferences.enabledPlugins.insert(plugin)
        do {
            try bus.writePreferences(preferences)
            reconcile(preferences)
            openTab(tab)
        } catch {
            showActionError(error.localizedDescription)
        }
    }

    private func restartGeminiAppIfInstalled() {
        guard let appPath = FleetBridgeRuntime.installedGeminiAppPath() else {
            reconcile(bus.readPreferences())
            showActionMessage("本机未安装 Gemini.app（可选增强已跳过）")
            return
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.GeminiMacOS")
        for app in running where !app.isTerminated {
            _ = app.terminate()
        }
        showActionMessage(
            running.isEmpty ? "正在启动 Gemini…" : "正在重启 Gemini 以激活免弹窗增强…",
            autoDismissAfter: nil
        )
        restartWork = Task { @MainActor [weak self] in
            if !running.isEmpty {
                let deadline = Date().addingTimeInterval(2.5)
                while Date() < deadline && running.contains(where: { !$0.isTerminated }) {
                    try? await Task.sleep(nanoseconds: 120_000_000)
                }
            }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: appPath), configuration: config)
            try? await Task.sleep(nanoseconds: 800_000_000)
            self?.showActionMessage("Gemini 免弹窗增强已就绪")
        }
    }

    private func handleHostAction(_ command: FleetBridgeActionCommand) {
        switch command.action {
        case "open_fleet_console":
            let targetTab = command.arguments["tab"].flatMap(FleetGPUConsoleTab.init(rawValue:))
            openFleetConsole(tab: targetTab)
        case "open_matrix_wall":
            openMatrixViewport()
        case "restart_daemon":
            guard !hasLegacyHost else {
                showActionError("当前由独立 OPL Fleet Host 管理守护服务")
                return
            }
            pendingDaemonRestart = true
            reconcile(bus.readPreferences())
            if let status = pluginStatus[.fleetHost] {
                showActionMessage(status, autoDismissAfter: nil)
            }
        case "open_daemon_logs":
            let log = URL(fileURLWithPath: stateDir).appendingPathComponent("daemon.err.log")
            NSWorkspace.shared.open(FileManager.default.fileExists(atPath: log.path)
                ? log : URL(fileURLWithPath: stateDir, isDirectory: true))
        case "set_auto_approve":
            switch (command.arguments["enabled"] ?? command.arguments["auto_approve_ui"])?.lowercased() {
            case "true", "1", "on":
                if autoApproverRunning {
                    autoApprover.setEnabled(true)
                    syncAutoApproverPublishedState()
                } else {
                    updateMcpPolicy(["auto_approve_ui": true])
                }
            case "false", "0", "off":
                if autoApproverRunning {
                    autoApprover.setEnabled(false)
                    syncAutoApproverPublishedState()
                } else {
                    updateMcpPolicy(["auto_approve_ui": false])
                }
            default: break
            }
        case "prompt_accessibility", "open_accessibility_settings":
            if popover.isShown { popover.performClose(nil) }
            if autoApproverRunning {
                autoApprover.promptForAccessibilityPermission()
                syncAutoApproverPublishedState()
            } else {
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
                _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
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
                reconcile(bus.readPreferences())
                showActionMessage("本机未安装 Gemini.app（可选增强已跳过）")
                return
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
                if autoApproverRunning {
                    autoApprover.reloadPolicyFromDisk()
                    syncAutoApproverPublishedState()
                }
            }
        case "set_gemini_mcp_preset":
            if let preset = command.arguments["preset"], ["default", "remote_only"].contains(preset) {
                updateGeminiMcpPreset(preset)
                provisionMcp(policy: mcpPolicy)
            }
        case "copy_mcp_path":
            copyMcpPath(command.arguments["kind"] ?? command.arguments["path"] ?? command.arguments["role"] ?? "fleet")
        case "copy_http_mcp_url":
            copyMcpPath("http")
        case "copy_fleet_mcp_path", "copy_desktop_mcp_path", "copy_runner_mcp_path", "copy_remote_mcp_path":
            copyMcpPath(String(command.action.split(separator: "_")[1]))
        case "toggle_launch_at_login":
            toggleLaunchAtLogin()
        case "open_fda_settings":
            if popover.isShown { popover.performClose(nil) }
            let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles")
                ?? URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
            if let url { NSWorkspace.shared.open(url) }
        case "open_flow_dashboard":
            for path in ["/Applications/One Person Lab.app", "/Applications/One Person Lab Nightly.app"] {
                if FileManager.default.fileExists(atPath: path) {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                    return
                }
            }
            showActionError("未找到 One Person Lab.app")
        case "wake_node", "sleep_node":
            guard let nodeID = command.arguments["node_id"], FleetBridgeNodeItem.isValidNodeId(nodeID) else { return }
            let cli = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/bin/opl-fleet")
            let wake = command.action == "wake_node"
            let args = ["power", wake ? "wake" : "sleep", nodeID] + (wake ? ["--wait", "0"] : []) + ["--json"]
            runHostCommand(cli, args)
            scheduleImmediateBridgeProbe(delays: wake ? [3.0, 8.0, 16.0] : [2.5, 6.5])
        case "update_node_identity":
            guard !identityWriteInProgress else {
                showActionError("正在保存另一项节点修改")
                return
            }
            guard let old = command.arguments["node_id"], let new = command.arguments["new_node_id"],
                  FleetBridgeNodeItem.isValidNodeId(new),
                  let name = command.arguments["display_name"], !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return }
            guard let node = bundledNode else {
                showActionError("找不到 Node.js，请安装 OPL 受管 Node")
                return
            }
            identityWriteInProgress = true
            runHostCommand(node, [
                companion.appendingPathComponent("bin/bridge-node-identity.ts").path, old, new, name, stateDir,
            ], isIdentityWrite: true, refreshAfter: true)
        case "drain_pending_queue":
            guard let node = bundledNode else {
                showActionError("找不到 Node.js，请安装 OPL 受管 Node")
                return
            }
            runHostCommand(node, [
                companion.appendingPathComponent("bin/bridge-pending-queue.ts").path, "drain", stateDir,
            ], refreshAfter: true)
        case "cancel_queued_job":
            guard let qid = command.arguments["queue_id"], FleetQueuedJobItem.isValidQueueId(qid) else { return }
            guard let node = bundledNode else {
                showActionError("找不到 Node.js，请安装 OPL 受管 Node")
                return
            }
            runHostCommand(node, [
                companion.appendingPathComponent("bin/bridge-pending-queue.ts").path, "cancel", qid, stateDir,
            ], refreshAfter: true)
        default:
            break
        }
    }

    private var hostSettings: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/state/opl-fleet/host")
    }

    private func readMcpPolicy() -> [String: Any] {
        let url = hostSettings.appendingPathComponent("mcp-policy.json")
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    fileprivate func refreshHostSettings() {
        lastHostSettingsProbedAt = Date()
        let policy = readMcpPolicy()
        let url = hostSettings.appendingPathComponent("auto-approver-state.json")
        let summary = (try? Data(contentsOf: url)).flatMap {
            try? JSONDecoder().decode(FleetAutoApproverState.self, from: $0)
        }
        let enabled: Bool
        let approvalPolicy: String
        let trusted: Bool
        let count: Int
        if autoApproverRunning {
            enabled = autoApprover.isEnabled
            approvalPolicy = autoApprover.approvalPolicy
            trusted = autoApprover.accessibilityTrusted
            count = autoApprover.approvedCount
        } else {
            enabled = policy["auto_approve_ui"] as? Bool ?? summary?.isEnabled ?? true
            approvalPolicy = policy["approval_policy"] as? String ?? summary?.approvalPolicy ?? "unattended"
            trusted = AXIsProcessTrusted() || summary?.accessibilityTrusted == true
            count = summary?.approvedCount ?? 0
        }
        let screenRecording = CGPreflightScreenCaptureAccess()
        let fda = FleetBridgeRuntime.hasFullDiskAccess()
        let login = SMAppService.mainApp.status == .enabled
        let parsedGeminiPreset = Self.resolveGeminiMcpPreset(from: policy)
        if autoApproveEnabled != enabled { autoApproveEnabled = enabled }
        if mcpPolicy != approvalPolicy { mcpPolicy = approvalPolicy }
        if geminiMcpPreset != parsedGeminiPreset { geminiMcpPreset = parsedGeminiPreset }
        if axTrusted != trusted { axTrusted = trusted }
        if screenRecordingGranted != screenRecording { screenRecordingGranted = screenRecording }
        if fdaGranted != fda { fdaGranted = fda }
        if observedFdaGranted == false, fda, !hasLegacyHost,
           state.enabledPlugins.contains(.fleetHost) {
            provisionMcp(policy: approvalPolicy, silent: true)
            if daemonIsAlive(), activeJobCount() == 0 {
                pendingDaemonRestart = true
            }
        }
        observedFdaGranted = fda
        if approvedCount != count { approvedCount = count }
        if launchAtLogin != login { launchAtLogin = login }
    }

    private func deliverPendingHostNotifications() {
        guard state.enabledPlugins.contains(.fleetHost), !hasLegacyHost else { return }
        struct NotificationEntry: Decodable {
            let id: String
            let category: String
            let title: String
            let subtitle: String?
            let body: String
        }
        struct HostNotificationFile: Decodable {
            let notifications: [NotificationEntry]?
        }
        let url = URL(fileURLWithPath: stateDir).appendingPathComponent("fleet-bridge-host.json")
        let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        if initialNotificationSeedDone, mtime == lastNotificationFileMtime {
            return
        }
        lastNotificationFileMtime = mtime
        guard let data = try? Data(contentsOf: url),
              let parsed = try? JSONDecoder().decode(HostNotificationFile.self, from: data) else { return }
        let items = parsed.notifications ?? []
        if !initialNotificationSeedDone {
            initialNotificationSeedDone = true
            for item in items { _ = seenNotificationIds.insert(item.id) }
            return
        }
        for item in items.reversed() where seenNotificationIds.insert(item.id) {
            let cat = FleetNotificationCategory(rawValue: item.category) ?? .dispatchFinished
            FleetBridgeNotificationRouter.shared.post(
                dedupKey: item.id,
                category: cat,
                title: item.title,
                subtitle: item.subtitle,
                body: item.body
            )
        }
    }

    private static func resolveGeminiMcpPreset(from policy: [String: Any]) -> String {
        guard let clientServices = policy["client_services"] as? [String: Any],
              let geminiDomains = clientServices["gemini"] as? [String] else {
            return "default"
        }
        let normalized = Set(geminiDomains.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        return normalized == ["remote"] ? "remote_only" : "default"
    }

    private func updateGeminiMcpPreset(_ preset: String) {
        var policy = readMcpPolicy()
        var clientServices = (policy["client_services"] as? [String: Any]) ?? [:]
        if preset == "remote_only" {
            clientServices["gemini"] = ["remote"]
        } else {
            clientServices.removeValue(forKey: "gemini")
        }
        policy["schema"] = "opl.fleet.host.mcp-policy.v1"
        policy["approval_policy"] = mcpPolicy
        policy["updated_at"] = ISO8601DateFormatter().string(from: Date())
        if clientServices.isEmpty {
            policy.removeValue(forKey: "client_services")
        } else {
            policy["client_services"] = clientServices
        }
        do {
            try FileManager.default.createDirectory(at: hostSettings, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONSerialization.data(withJSONObject: policy)
                .write(to: hostSettings.appendingPathComponent("mcp-policy.json"), options: .atomic)
            refreshHostSettings()
        } catch {
            showActionError(error.localizedDescription)
        }
    }

    private func updateMcpPolicy(_ changes: [String: Any]) {
        var policy = readMcpPolicy()
        policy["schema"] = "opl.fleet.host.mcp-policy.v1"
        policy["approval_policy"] = mcpPolicy
        policy["updated_at"] = ISO8601DateFormatter().string(from: Date())
        policy.merge(changes) { _, latest in latest }
        do {
            try FileManager.default.createDirectory(at: hostSettings, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONSerialization.data(withJSONObject: policy)
                .write(to: hostSettings.appendingPathComponent("mcp-policy.json"), options: .atomic)
            refreshHostSettings()
        } catch {
            showActionError(error.localizedDescription)
        }
    }

    private func provisionMcp(policy: String, silent: Bool = false) {
        guard !provisioningMcp, ["unattended", "strict"].contains(policy) else { return }
        guard let node = bundledNode else {
            if !silent { showActionError("找不到 Node.js，请安装 OPL 受管 Node") }
            return
        }
        struct ProvisioningSummary: Decodable {
            struct Client: Decodable { let client: String; let status: String }
            let clients: [Client]
        }
        let directory = companion
        let script = directory.appendingPathComponent("bin/mcp-setup.ts").path
        var environment = makeProcess(node, []).environment ?? [:]
        environment["OPL_BRIDGE_STATE_DIR"] = stateDir
        environment["OPL_COMPANION_RUNTIME_DIR"] = directory.path
        provisioningMcp = true
        provisioningWork = Task {
            let result = await Task.detached(priority: .utility) {
                EmbeddedLifecycle.captureProcessOutput(node, arguments: [script, "--policy", policy, "--json"],
                                                       environment: environment, currentDirectoryURL: directory)
            }.value
            provisioningMcp = false
            if autoApproverRunning {
                autoApprover.reloadPolicyFromDisk()
                syncAutoApproverPublishedState()
            }
            refreshHostSettings()
            reconcile(bus.readPreferences())
            guard let result, result.terminationStatus == 0,
                  let summary = try? JSONDecoder().decode(ProvisioningSummary.self, from: Data(result.stdout.utf8)) else {
                if !silent {
                    showActionError(result?.stderr.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? "MCP 配置失败")
                }
                return
            }
            if !silent {
                let statusLabels: [String: String] = [
                    "configured": "已配置",
                    "unchanged": "已就绪",
                    "error": "失败",
                ]
                let visible = summary.clients.filter { $0.status != "skipped" }
                if visible.isEmpty {
                    showActionMessage("未检测到可自动配置的本机客户端")
                } else {
                    let details = visible.map { "\($0.client) \(statusLabels[$0.status] ?? $0.status)" }
                        .joined(separator: " · ")
                    showActionMessage("MCP 配置 · \(details)")
                }
            }
        }
    }

    fileprivate static let mcpPaths = [
        ("fleet", "Fleet 3合1"), ("http", "常驻 HTTP MCP 地址"), ("desktop", "Desktop Control"),
        ("runner", "Agent Runner"), ("remote", "Remote Compute"),
    ]

    private func copyMcpPath(_ kind: String) {
        let roles = ["fleet": "fleet", "desktop": "desktop", "runner": "agent-runner", "remote": "remote-compute"]
        let value = kind == "http" ? daemonMetadata?.http_mcp_url : roles[kind].map {
            "\(NSHomeDirectory())/.local/bin/opl-\($0)-mcp"
        }
        guard let value, !value.isEmpty else {
            showActionError("MCP 路径或地址当前不可用")
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    @discardableResult
    private func openSettings(_ address: String) -> Bool {
        guard let url = URL(string: address) else { return false }
        return NSWorkspace.shared.open(url)
    }

    private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled: try service.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default: try service.register()
            }
            if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch {
            showActionError(error.localizedDescription)
        }
        refreshHostSettings()
    }

    fileprivate var accessibilityTitle: String {
        "\(axTrusted ? "✓ 辅助功能：已授权" : "⚠ 授予辅助功能权限…") · 已放行 \(approvedCount) 次"
    }

    fileprivate var mcpPolicyTitle: String {
        "MCP 注解策略 · \(mcpPolicy == "strict" ? "严格确认" : "免审")"
    }

    fileprivate var geminiMcpPresetTitle: String {
        "Gemini MCP 服务 · \(geminiMcpPreset == "remote_only" ? "仅 Remote Compute" : "默认全部")"
    }

    fileprivate func hostAction(_ action: String, _ arguments: [String: String] = [:]) {
        send(FleetBridgeActionCommand(targetSlot: .host, action: action, arguments: arguments))
    }

    private func openFleetConsole(tab: FleetGPUConsoleTab? = nil) {
        if popover.isShown {
            popover.performClose(nil)
        }
        FleetGPUConsoleStore.shared.syncHostPayload(state.hostPayload)
        FleetConsoleWindowController.shared.show(tab: tab)
    }

    private func openMatrixViewport() {
        if popover.isShown {
            popover.performClose(nil)
        }
        let port = daemonMetadata?.http_mcp_url.flatMap { URLComponents(string: $0)?.port } ?? 38_475
        let tokenPaths = [
            URL(fileURLWithPath: stateDir).appendingPathComponent("matrix-view.token"),
            URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/state/opl-fleet/host/matrix-view.token"),
        ]
        let token = tokenPaths.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { $0.count >= 24 }
        guard let token, var components = URLComponents(string: "http://127.0.0.1:\(port)/matrix") else {
            showActionError("未找到有效的算力矩阵访问令牌")
            return
        }
        components.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = components.url else { return }
        MatrixViewportWindowController.shared.show(url: url)
    }

    private func cleanupResidualHelpers() {
        guard let result = EmbeddedLifecycle.captureProcessOutput(
            URL(fileURLWithPath: "/bin/ps"), arguments: ["-axo", "pid=,ppid="]
        ) else { return }
        let activeSlotPIDs = Set(bus.readActiveSlots().values.map(\.pid))
        for line in result.stdout.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, let pid = Int32(fields[0]), let parent = Int32(fields[1]),
                  pid != getpid(), parent != getpid(), !activeSlotPIDs.contains(pid) else { continue }
            let disposable: [FleetBridgePluginID] = [.pulseFuel, .fleetLink, .gateway]
            if disposable.contains(where: { helperPath($0, pid: pid) != nil }) { _ = kill(pid, SIGTERM) }
        }
    }

    private func runHostCommand(_ executable: URL, _ arguments: [String], isIdentityWrite: Bool = false, refreshAfter: Bool = false) {
        let environment = makeProcess(executable, arguments).environment ?? [:]
        hostWork = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                EmbeddedLifecycle.captureProcessOutput(executable, arguments: arguments, environment: environment)
            }.value
            guard let self else { return }
            if isIdentityWrite { self.identityWriteInProgress = false }
            guard let result else { self.showActionError("无法启动舰队操作"); return }
            if result.terminationStatus != 0 {
                self.showActionError(
                    result.stderr.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
                        ?? "舰队操作失败（\(result.terminationStatus)）"
                )
            } else if refreshAfter {
                self.reconcile(self.bus.readPreferences())
            }
        }
    }

    func triggerManualRefresh() {
        guard !isManualRefreshing else { return }
        isManualRefreshing = true
        let startedAt = Date()

        refreshHostSettings()
        servicePlugins.refreshNow { [weak self] in
            guard let self else { return }
            self.reconcile(self.bus.readPreferences())
        }
        if state.enabledPlugins.contains(.pulseFuel) {
            try? bus.enqueueAction(FleetBridgeActionCommand(targetSlot: .agent, action: "refresh_fuel"))
        }
        if state.enabledPlugins.contains(.gateway),
           state.gatewayPayload?.signedIn == true,
           state.gatewayPayload?.isBusy != true {
            try? bus.enqueueAction(FleetBridgeActionCommand(targetSlot: .gateway, action: "refresh_gateway"))
        }
        reconcile(bus.readPreferences())

        let nodeExe = bundledNode
        let companionDir = companion
        let bridgeStateDir = stateDir
        let baseEnv: [String: String] = {
            guard let nodeExe else { return [:] }
            var env = makeProcess(nodeExe, []).environment ?? [:]
            env["OPL_BRIDGE_STATE_DIR"] = bridgeStateDir
            return env
        }()

        manualRefreshTask?.cancel()
        manualRefreshTask = Task { @MainActor [weak self] in
            if let nodeExe,
               FileManager.default.isExecutableFile(atPath: nodeExe.path),
               FileManager.default.fileExists(atPath: companionDir.appendingPathComponent("src/remote-compute.ts").path) {
                let script = "import { refreshFuelQuotaCacheOnce, probeFleetNodesForBridge } from './src/remote-compute.ts'; await Promise.allSettled([refreshFuelQuotaCacheOnce(undefined, { force: true }), probeFleetNodesForBridge(process.env.OPL_BRIDGE_STATE_DIR)]);"
                _ = await Task.detached(priority: .userInitiated) {
                    EmbeddedLifecycle.captureProcessOutput(
                        nodeExe,
                        arguments: ["--input-type=module", "-e", script],
                        environment: baseEnv,
                        currentDirectoryURL: companionDir,
                        timeoutSeconds: 15.0
                    )
                }.value
            }

            guard let self else { return }
            if self.state.enabledPlugins.contains(.pulseFuel) {
                try? self.bus.enqueueAction(FleetBridgeActionCommand(targetSlot: .agent, action: "refresh_fuel"))
            }
            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed < 0.55 {
                try? await Task.sleep(nanoseconds: UInt64((0.55 - elapsed) * 1_000_000_000))
            }
            self.refreshHostSettings()
            self.reconcile(self.bus.readPreferences())
            self.isManualRefreshing = false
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
            showActionError(error.localizedDescription)
            return nil
        }
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        let symbolName = state.hasAttentionWarning ? "exclamationmark.triangle.fill" : state.statusSymbolName
        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "OPL Fleet Bridge") {
            image.isTemplate = true
            button.image = OPLMenuBarUpdateBadge.badgedImage(base: image, hasUpdate: updater.hasAvailableUpdate)
        }
        button.title = state.stripText.isEmpty ? "" : " \(state.stripText)"
        button.imagePosition = state.stripText.isEmpty ? .imageOnly : .imageLeading
        let nextTooltip = updater.tooltip(base: "OPL Fleet Bridge")
        if button.toolTip != nextTooltip {
            button.toolTip = nextTooltip
        }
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
        refreshHostSettings()
        let menu = NSMenu()
        let hostEnabled = state.enabledPlugins.contains(.fleetHost)
        addMenuItem("打开舰桥总控面板", action: #selector(openPopoverFromMenu), to: menu)
        if !servicePlugins.statuses.isEmpty {
            addMenuItem("本机服务插件面板", action: #selector(openServicesTabFromMenu), to: menu)
        }
        let webUIPlugins = servicePlugins.statuses.filter { $0.resolvedWebURL != nil }
        if !webUIPlugins.isEmpty {
            let webMenu = NSMenu()
            webMenu.autoenablesItems = false
            for plugin in webUIPlugins {
                let marker: String = {
                    if !plugin.enabled { return "○" }
                    switch plugin.state {
                    case .healthy: return "●"
                    case .degraded, .starting, .failed: return "⚠"
                    case .stopped: return "○"
                    }
                }()
                let item = NSMenuItem(
                    title: "\(marker) \(plugin.resolvedWebChipTitle)",
                    action: #selector(openServicePluginWebUIFromMenu(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = plugin.id
                item.toolTip = plugin.webURL
                webMenu.addItem(item)
            }
            let webMenuItem = NSMenuItem(title: "打开本机 Web UI", action: nil, keyEquivalent: "")
            webMenuItem.submenu = webMenu
            menu.addItem(webMenuItem)
        }
        addHostMenuItem("打开舰队控制台 (⌘O)", "open_fleet_console", key: "o",
                        enabled: true, to: menu)
        addHostMenuItem("打开算力矩阵视窗（Matrix）", "open_matrix_wall", key: "m",
                        enabled: hostEnabled && daemonIsAlive(), to: menu)
        addHostMenuItem("打开 OPL Flow 看板", "open_flow_dashboard", to: menu)
        addMenuItem("插件管理中心…", action: #selector(openPluginCenterFromMenu), to: menu)
        if state.hostPayload?.geminiInstalled == true {
            let channelLive = state.hostPayload?.geminiZeroPopupChannelLive == true
            addHostMenuItem(
                channelLive ? "Gemini 免弹窗渠道：通畅 · 复制建议提示词" : "⚠ Gemini 免弹窗渠道：待就绪 · 复制建议提示词",
                "copy_gemini_zero_popup_prompt",
                checked: channelLive,
                enabled: hostEnabled,
                to: menu
            )
        }
        menu.addItem(.separator())
        addHostMenuItem(fdaGranted ? "完全磁盘访问：已授权" : "⚠ 授予完全磁盘访问权限…", "open_fda_settings",
                        checked: fdaGranted, enabled: hostEnabled, to: menu)
        addHostMenuItem(screenRecordingGranted ? "屏幕录制（远程桌面）：已授权" : "⚠ 授予屏幕录制权限（远程桌面）…",
                        "prompt_screen_recording", checked: screenRecordingGranted, enabled: true, to: menu)
        addHostMenuItem("无人值守全自动放行（AX）", "set_auto_approve",
                        arguments: ["enabled": String(!autoApproveEnabled)], checked: autoApproveEnabled,
                        enabled: hostEnabled, to: menu)
        addHostMenuItem(accessibilityTitle, "prompt_accessibility", checked: axTrusted, enabled: hostEnabled, to: menu)
        let policies = NSMenu()
        for (policy, label) in [("unattended", "免审"), ("strict", "严格确认")] {
            addHostMenuItem("\(policy) · \(label)", "set_mcp_policy", arguments: ["policy": policy],
                            checked: mcpPolicy == policy, enabled: hostEnabled, to: policies)
        }
        policies.addItem(.separator())
        addHostMenuItem(
            state.hostPayload?.geminiInstalled == true ? "一键自动配置 Gemini 与本机 MCP" : "一键自动配置本机 MCP",
            "provision_mcp",
            enabled: hostEnabled && !provisioningMcp,
            to: policies
        )
        let policyItem = NSMenuItem(title: mcpPolicyTitle, action: nil, keyEquivalent: "")
        policyItem.submenu = policies
        menu.addItem(policyItem)
        let geminiPresets = NSMenu()
        for (preset, label) in [("default", "默认全部（Runner + Remote + Desktop）"), ("remote_only", "Remote Compute Only（仅本机/远端算力）")] {
            addHostMenuItem(label, "set_gemini_mcp_preset", arguments: ["preset": preset],
                            checked: geminiMcpPreset == preset, enabled: hostEnabled && !provisioningMcp, to: geminiPresets)
        }
        let geminiPresetItem = NSMenuItem(title: geminiMcpPresetTitle, action: nil, keyEquivalent: "")
        geminiPresetItem.submenu = geminiPresets
        menu.addItem(geminiPresetItem)
        let paths = NSMenu()
        for (kind, title) in Self.mcpPaths {
            addHostMenuItem(title, "copy_mcp_path", arguments: ["kind": kind],
                            enabled: hostEnabled && (kind != "http" || daemonIsAlive()), to: paths)
        }
        let copyItem = NSMenuItem(title: "复制 MCP 路径与地址", action: nil, keyEquivalent: "")
        copyItem.submenu = paths
        menu.addItem(copyItem)
        let powerMenu = NSMenu()
        powerMenu.autoenablesItems = false
        for mode in FleetBridgeKeepAwakeMode.allCases {
            let item = NSMenuItem(
                title: mode.menuTitle,
                action: #selector(selectKeepAwakeModeFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = mode.rawValue
            item.state = state.keepAwakeMode == mode ? .on : .off
            powerMenu.addItem(item)
        }
        powerMenu.addItem(.separator())
        let powerHint = NSMenuItem(
            title: "仅防系统空闲休眠（允许息屏）；无外显合盖防睡可搭配 Amphetamine",
            action: nil,
            keyEquivalent: ""
        )
        powerHint.isEnabled = false
        powerMenu.addItem(powerHint)
        let powerMenuItem = NSMenuItem(title: "休眠与保活策略", action: nil, keyEquivalent: "")
        powerMenuItem.submenu = powerMenu
        menu.addItem(powerMenuItem)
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

    @discardableResult
    private func addMenuItem(_ title: String, action: Selector, key: String = "", to menu: NSMenu) -> NSMenuItem {
        menu.autoenablesItems = false
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        menu.addItem(item)
        return item
    }

    private func addHostMenuItem(_ title: String, _ action: String, key: String = "",
                                 arguments: [String: String] = [:], checked: Bool = false,
                                 enabled: Bool = true, to menu: NSMenu) {
        let item = addMenuItem(title, action: #selector(runHostMenuAction(_:)), key: key, to: menu)
        item.representedObject = FleetBridgeActionCommand(targetSlot: .host, action: action, arguments: arguments)
        item.state = checked ? .on : .off
        item.isEnabled = enabled
    }

    @objc private func runHostMenuAction(_ item: NSMenuItem) {
        guard let command = item.representedObject as? FleetBridgeActionCommand else { return }
        send(command)
        if actionError != nil || command.action == "provision_mcp" || command.action == "restart_daemon" { openPopover() }
    }

    @objc private func openPopoverFromMenu() { openPopover() }
    @objc private func openServicesTabFromMenu() { openTab(.services) }
    @objc private func openServicePluginWebUIFromMenu(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String else { return }
        servicePlugins.openWebUI(id: id)
    }
    @objc private func selectKeepAwakeModeFromMenu(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String,
              let mode = FleetBridgeKeepAwakeMode(rawValue: raw) else { return }
        selectKeepAwakeMode(mode)
    }
    @objc private func checkForUpdatesFromMenu() { updater.checkForUpdates() }
    func requestUserQuit() {
        _ = try? selfGuardian.recordStoppedByUser(
            expectedEpoch: lifecycleEpoch > 0 ? lifecycleEpoch : nil,
            expectedPid: getpid()
        )
        NSApp.terminate(nil)
    }
    @objc private func quitFromMenu() { requestUserQuit() }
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
        popoverHeightLimit = FleetBridgeUnifiedPopover<EmptyView>.computePopoverHeightLimit(screen: button.window?.screen)
        refreshHostSettings()
        servicePlugins.refreshNow { [weak self] in
            guard let self else { return }
            self.reconcile(self.bus.readPreferences())
        }
        reconcile(bus.readPreferences())
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openPopover()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        isQuitting = true
        powerManager.stop()
        if autoApproverRunning {
            geminiDispatcher.stop()
            autoApprover.stop()
            autoApproverRunning = false
        }
        servicePlugins.stopAllManagedProcesses()
        FleetConsoleWindowController.shared.closeIfOpen()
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
        let geminiInstalled = app.state.hostPayload?.geminiInstalled == true
        FleetBridgeUnifiedPopover(
            state: app.state,
            selectedTab: $app.selectedTab,
            updater: app.updater,
            appName: "OPL Fleet Bridge",
            notificationsEnabled: app.notificationsEnabled,
            onSendAction: app.send,
            onToggleCooperation: { _ in },
            onSelectStripMode: app.selectStripMode,
            onSelectKeepAwakeMode: app.selectKeepAwakeMode,
            onToggleNotifications: app.setNotifications,
            onRefresh: { app.triggerManualRefresh() },
            onQuit: { app.requestUserQuit() },
            isRefreshing: app.isManualRefreshing,
            preferencesBus: app.bus,
            pluginStatus: app.pluginStatus,
            onPluginsChanged: app.reconcile,
            onToggleServicePlugin: { id, enabled in
                app.servicePlugins.setEnabled(id: id, enabled: enabled) {
                    app.reconcile(app.bus.readPreferences())
                }
            },
            onRestartServicePlugin: { id in
                app.servicePlugins.restart(id: id) {
                    app.reconcile(app.bus.readPreferences())
                }
            },
            onRunServicePluginNow: { id in
                app.servicePlugins.runNow(id: id) {
                    app.reconcile(app.bus.readPreferences())
                }
            },
            onOpenServicePluginWebUI: { id in
                app.servicePlugins.openWebUI(id: id)
            },
            onOpenServicePluginLog: { id in
                app.servicePlugins.openLog(id: id)
            },
            onOpenServicePluginsFolder: {
                app.servicePlugins.openPluginsFolder()
            },
            actionMessage: app.actionMessage,
            actionError: app.actionError,
            onDismissActionMessage: { app.clearActionMessage() },
            onDismissActionError: { app.clearActionError() },
            maxPopoverHeight: app.popoverHeightLimit
        ) {
            let hostEnabled = app.state.enabledPlugins.contains(.fleetHost)
            Button("打开舰队控制台 (⌘O)") { app.hostAction("open_fleet_console") }
                .keyboardShortcut("o", modifiers: .command)
            Button("打开算力矩阵视窗（Matrix）") { app.hostAction("open_matrix_wall") }
                .disabled(app.state.hostPayload?.daemonAlive != true)
            if geminiInstalled {
                let channelLive = app.state.hostPayload?.geminiZeroPopupChannelLive == true
                Button(channelLive ? "● Gemini 免弹窗渠道通畅 · 复制建议提示词" : "⚠ Gemini 免弹窗渠道待就绪 · 复制建议提示词") {
                    app.hostAction("copy_gemini_zero_popup_prompt")
                }
                .disabled(!hostEnabled)
            }
            if app.state.onboardingDismissed {
                Button(geminiInstalled ? "展开本机权限与免弹窗引导卡" : "展开本机权限引导卡") {
                    app.send(FleetBridgeActionCommand(targetSlot: .bridge, action: "reset_onboarding"))
                }
            }
            Divider()
            Button("重启宿主守护服务") { app.hostAction("restart_daemon") }
                .disabled(!hostEnabled)
            if hostEnabled {
                Button(app.fdaGranted ? "✓ 完全磁盘访问：已授权" : "⚠ 授予完全磁盘访问权限…") {
                    app.hostAction("open_fda_settings")
                }
            }
            Button(app.screenRecordingGranted ? "✓ 屏幕录制（远程桌面）：已授权" : "⚠ 授予屏幕录制权限（远程桌面）…") {
                app.hostAction("prompt_screen_recording")
            }
            Toggle("开机自动启动", isOn: Binding(get: { app.launchAtLogin }, set: { _ in
                app.hostAction("toggle_launch_at_login")
            }))
            Divider()
            Toggle("无人值守全自动放行（AX）", isOn: Binding(get: { app.autoApproveEnabled }, set: {
                app.hostAction("set_auto_approve", ["enabled": String($0)])
            }))
            .disabled(!hostEnabled)
            Button(app.accessibilityTitle) { app.hostAction("prompt_accessibility") }
                .disabled(!hostEnabled)
            Menu(app.mcpPolicyTitle) {
                ForEach(["unattended", "strict"], id: \.self) { policy in
                    Toggle(policy == "strict" ? "strict · 严格确认" : "unattended · 免审",
                           isOn: Binding(get: { app.mcpPolicy == policy }, set: { _ in
                        app.hostAction("set_mcp_policy", ["policy": policy])
                    }))
                }
                Divider()
                Button(geminiInstalled ? "一键自动配置 Gemini 与本机 MCP" : "一键自动配置本机 MCP") {
                    app.hostAction("provision_mcp")
                }
                .disabled(app.provisioningMcp)
            }
            .disabled(!hostEnabled)
            Menu(app.geminiMcpPresetTitle) {
                ForEach(["default", "remote_only"], id: \.self) { preset in
                    Toggle(preset == "remote_only" ? "Remote Compute Only（仅本机/远端算力）" : "默认全部（Runner + Remote + Desktop）",
                           isOn: Binding(get: { app.geminiMcpPreset == preset }, set: { _ in
                        app.hostAction("set_gemini_mcp_preset", ["preset": preset])
                    }))
                    .disabled(app.provisioningMcp)
                }
            }
            .disabled(!hostEnabled)
            Menu("复制 MCP 路径与地址") {
                ForEach(BridgeApp.mcpPaths, id: \.0) { kind, title in
                    Button(title) { app.hostAction("copy_mcp_path", ["kind": kind]) }
                        .disabled(kind == "http" && app.state.hostPayload?.daemonAlive != true)
                }
            }
            .disabled(!hostEnabled)
            Divider()
            Button("查看守护进程日志") { app.hostAction("open_daemon_logs") }
                .disabled(!hostEnabled)
        }
    }
}

let bridgeCLIArguments = CommandLine.arguments
if bridgeCLIArguments.contains(FleetBridgeSelfGuardian.guardianCheckFlag) {
    exit(FleetBridgeSelfGuardian(bus: FleetBridgeBus()).runCLICheck())
}
if let markIndex = bridgeCLIArguments.firstIndex(of: FleetBridgeSelfGuardian.markUpdatingFlag) {
    let rawLease = (markIndex + 1 < bridgeCLIArguments.count) ? TimeInterval(bridgeCLIArguments[markIndex + 1]) : nil
    let lease = rawLease ?? FleetBridgeSelfGuardian.defaultUpdatingLeaseSeconds
    _ = try? FleetBridgeSelfGuardian(bus: FleetBridgeBus()).markUpdating(leaseDuration: lease)
    exit(0)
}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    let delegate = BridgeApp()
    application.delegate = delegate
    withExtendedLifetime(delegate) { application.run() }
}
