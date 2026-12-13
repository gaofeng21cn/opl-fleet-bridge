#if os(macOS)
import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Foundation
import BridgePanels

@MainActor
public final class MenuBarStore: ObservableObject {
    @Published public var status: HostStatusSnapshot?
    @Published public var visualMode: MenuBarVisualMode = .linkConnecting
    @Published public var runningCount: Int = 0
    @Published public var isStartingHost = false
    @Published public var isMutating = false
    @Published public var errorMessage: String?
    @Published public var pairing: HostPairingPayload?
    @Published public var pairingSecondsRemaining = 0
    @Published public var copiedPairingURL = false
    @Published public var showRecentThreads = false
    @Published public var showSignInForm = false
    @Published public var emailInput = ""
    @Published public var passwordInput = ""
    @Published public var totpCodeInput = ""
    @Published public var pending2FAToken: String?
    @Published public var isIconHidden: Bool
    @Published public var isOplAppInstalled = false
    @Published public private(set) var bridgeYieldedToLeader = false
    @Published public private(set) var bridgeState: FleetBridgeState
    @Published public var bridgeSelectedTab: FleetBridgeTab = .link
    @Published public var fleetNotificationsEnabled: Bool
    @Published public private(set) var optimisticRemoteEnabled: Bool?
    @Published public private(set) var optimisticEnabledHarnesses: [String]?

    private static let hiddenKey = "oplLinkMenuBarIconHidden"
    private let client: ControlSocketClient
    private let autoStart: Bool
    private let fleetBridgeBus: FleetBridgeBus
    private var forceVisibleForPairing = false
    private var pollTask: Task<Void, Never>?
    private var bridgeWatcher: FleetBridgeDirectoryWatcher?
    private var countdownTask: Task<Void, Never>?

    public init(
        client: ControlSocketClient = ControlSocketClient(),
        autoStart: Bool = true,
        fleetBridgeBus: FleetBridgeBus = FleetBridgeBus()
    ) {
        self.client = client
        self.autoStart = autoStart
        self.fleetBridgeBus = fleetBridgeBus
        self.isIconHidden = UserDefaults.standard.bool(forKey: Self.hiddenKey)
        self.bridgeState = FleetBridgeElection.evaluate(selfSlot: .link, cooperationEnabled: true, slots: [:])
        self.fleetNotificationsEnabled = FleetBridgeNotificationRouter.shared.notificationsEnabled
    }

    public var shouldInsertMenuBarItem: Bool {
        if isIconHidden { return false }
        if forceVisibleForPairing { return true }
        return !bridgeYieldedToLeader
    }

    public func start() {
        guard pollTask == nil else { return }
        isStoppingStore = false
        isOplAppInstalled = HostProcessSupervisor.findInstalledOplApp() != nil
        if autoStart && EmbeddedLifecycle.enabled {
            HostProcessSupervisor.onEmbeddedHostUnexpectedExit = { [weak self] exitStatus in
                guard let self, !self.isStoppingStore else { return }
                self.embeddedHostExitedUnexpectedly = true
                self.healthySince = nil
                if !self.isMutating {
                    self.errorMessage = "远控后台意外退出（\(exitStatus)），正在自动恢复…"
                }
                Task { await self.attemptAutoRestartIfNeeded() }
            }
        }
        if autoStart {
            if status != nil { syncFleetBridgeSlotAndElection() }
            bridgeWatcher = FleetBridgeDirectoryWatcher(bus: fleetBridgeBus) { [weak self] in
                guard let self else { return }
                self.drainFleetBridgeActions()
                self.updateFleetBridgeElection()
            }
        }
        pollTask = Task { [weak self] in
            guard let self else { return }
            if self.autoStart {
                await self.bootDaemon(checkForUpdate: !EmbeddedLifecycle.enabled)
            }
            while !Task.isCancelled {
                await self.refreshOnce(sendHeartbeat: true)
                let installState = self.status?.desktop?.crossdesk?.installState
                let intervalNs: UInt64 = (installState == "downloading" || installState == "verifying")
                    ? 1_000_000_000
                    : 2_500_000_000
                try? await Task.sleep(nanoseconds: intervalNs)
            }
        }
    }

    public func stop() {
        isStoppingStore = true
        HostProcessSupervisor.onEmbeddedHostUnexpectedExit = nil
        pollTask?.cancel()
        pollTask = nil
        bridgeWatcher?.stop()
        bridgeWatcher = nil
        countdownTask?.cancel()
        countdownTask = nil
        if autoStart {
            fleetBridgeBus.removeSlot(.link)
        }
    }

    public func setFleetNotificationsEnabled(_ enabled: Bool) {
        FleetBridgeNotificationRouter.shared.notificationsEnabled = enabled
        fleetNotificationsEnabled = enabled
    }

    public func sendBridgeAction(_ command: FleetBridgeActionCommand) {
        if command.targetSlot == .link {
            applySingleBridgeAction(command)
            syncFleetBridgeSlotAndElection()
            return
        }
        try? fleetBridgeBus.enqueueAction(command)
    }

    public func showMenuBarIcon() {
        isIconHidden = false
        UserDefaults.standard.set(false, forKey: Self.hiddenKey)
        if bridgeYieldedToLeader {
            forceVisibleForPairing = true
        }
        Task { await sendHeartbeatOnly() }
    }

    public func hideMenuBarIcon() {
        isIconHidden = true
        forceVisibleForPairing = false
        UserDefaults.standard.set(true, forKey: Self.hiddenKey)
        Task { await sendHeartbeatOnly() }
    }

    public func bootDaemon(checkForUpdate: Bool = false) async {
        guard !isStartingHost else { return }
        isStartingHost = true
        updateVisualMode()
        defer {
            isStartingHost = false
            updateVisualMode()
        }
        do {
            let snapshot = try await HostProcessSupervisor.ensureDaemonRunning(client: client)
            if checkForUpdate {
                try await HostProcessSupervisor.restartAfterUpdateIfNeeded(snapshot: snapshot, client: client)
            }
            errorMessage = nil
            await refreshOnce(sendHeartbeat: true)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func refreshOnce(sendHeartbeat: Bool = false) async {
        isOplAppInstalled = HostProcessSupervisor.findInstalledOplApp() != nil
        if autoStart {
            drainFleetBridgeActions()
        }
        do {
            if sendHeartbeat {
                let cooperation = status?.config.singleIconCooperation ?? true
                try? await client.sendMenuBarHeartbeat(singleIconCooperation: cooperation, hidden: isIconHidden)
            }
            let snapshot = try await client.status(timeout: 6.0)
            consecutiveRefreshFailures = 0
            embeddedHostExitedUnexpectedly = false
            let now = Date()
            if let healthySince {
                if now.timeIntervalSince(healthySince) >= HostAutoRestartPolicy.stableResetInterval {
                    autoRestartAttempt = 0
                    nextAutoRestartAt = nil
                }
            } else {
                healthySince = now
            }
            status = snapshot
            optimisticRemoteEnabled = nil
            optimisticEnabledHarnesses = nil
            errorMessage = nil
            runningCount = snapshot.oplApp?.connected == true ? snapshot.oplApp?.runningCount ?? 0 : 0
            if !snapshot.remoteEnabled {
                clearPairing()
            }
        } catch {
            consecutiveRefreshFailures += 1
            healthySince = nil
            if Self.shouldClearStatusAfterRefreshFailure(
                consecutiveFailures: consecutiveRefreshFailures,
                isStartingHost: isStartingHost
            ) {
                status = nil
                runningCount = 0
            }
            await attemptAutoRestartIfNeeded()
        }
        updateVisualMode()
        if autoStart {
            syncFleetBridgeSlotAndElection()
        }
    }

    private var consecutiveRefreshFailures = 0
    private var isStoppingStore = false
    private var embeddedHostExitedUnexpectedly = false
    private var autoRestartAttempt = 0
    private var nextAutoRestartAt: Date?
    private var healthySince: Date?

    static func shouldClearStatusAfterRefreshFailure(consecutiveFailures: Int, isStartingHost: Bool) -> Bool {
        !isStartingHost && consecutiveFailures >= 4
    }

    private func attemptAutoRestartIfNeeded() async {
        let now = Date()
        guard HostAutoRestartPolicy.shouldAttemptAutoRestart(
            autoStart: autoStart,
            isStartingHost: isStartingHost,
            isMutating: isMutating,
            isStopping: isStoppingStore,
            consecutiveRefreshFailures: consecutiveRefreshFailures,
            embeddedProcessExited: embeddedHostExitedUnexpectedly,
            now: now,
            nextAllowedAttemptAt: nextAutoRestartAt
        ) else {
            return
        }
        autoRestartAttempt += 1
        nextAutoRestartAt = now.addingTimeInterval(HostAutoRestartPolicy.delay(forAttempt: autoRestartAttempt))
        embeddedHostExitedUnexpectedly = false
        await bootDaemon(checkForUpdate: false)
    }

    private var pendingMutation: Task<Void, Error>?
    private var bridgeDelivery: Task<Void, Never>?

    private func drainFleetBridgeActions() {
        guard !isMutating, bridgeDelivery == nil, fleetBridgeBus.hasPendingActions(for: .link) else { return }
        bridgeDelivery = Task { [weak self] in
            guard let self else { return }
            defer { self.bridgeDelivery = nil }
            let count = try? await self.fleetBridgeBus.processActions(for: .link) { cmd in
                guard !self.isMutating else { throw CancellationError() }
                if cmd.action == "refresh" {
                    await self.refreshOnce()
                    if self.consecutiveRefreshFailures > 0 { throw FleetBridgeBus.DeliveryError.rejected }
                } else {
                    self.errorMessage = nil
                    self.applySingleBridgeAction(cmd)
                    try await self.pendingMutation?.value
                    if self.errorMessage != nil { throw FleetBridgeBus.DeliveryError.rejected }
                }
            }
            if let count, count > 0 { self.syncFleetBridgeSlotAndElection() }
        }
    }

    private func applySingleBridgeAction(_ cmd: FleetBridgeActionCommand) {
        switch cmd.action {
        case "refresh":
            Task { await refreshOnce() }
        case "open_opl_app":
            openOplApp()
        case "toggle_opl_app_window":
            let visible = status?.oplApp?.windowVisible == true
            triggerOplAppAction(visible ? "hideWindow" : "showWindow")
        case "new_opl_task":
            if status?.oplApp?.connected == true {
                triggerOplAppAction("newTask")
            } else {
                openOplApp()
            }
        case "open_opl_runtime":
            triggerOplAppAction("openRuntime")
        case "open_opl_thread":
            if let tid = cmd.arguments["thread_id"], !tid.isEmpty {
                triggerOplAppAction("openThread", threadId: tid)
            }
        case "set_remote_enabled":
            let enabled = cmd.arguments["enabled"] == "true"
            toggleRemote(enabled)
        case "reconnect_remote":
            reconnectRemote()
        case "create_pairing":
            createPairing()
        case "clear_pairing":
            clearPairing()
        case "open_link_pairing":
            createPairing()
        case "revoke_device":
            if let did = cmd.arguments["device_id"], !did.isEmpty {
                revokeDevice(did)
            }
        case "set_harnesses_enabled":
            let enabled = cmd.arguments["enabled"] == "true"
            let ids = (cmd.arguments["ids"] ?? "")
                .split(separator: ",")
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !ids.isEmpty {
                toggleHarnesses(ids, enabled: enabled)
            }
        case "reuse_opl_account":
            reuseOplAccount(
                accessToken: cmd.arguments["access_token"],
                propagateToGateway: cmd.arguments["from_peer"] != "true"
            )
        case "sync_from_gateway_vault":
            if status?.account.signedIn != true {
                reuseOplAccount(
                    accessToken: cmd.arguments["access_token"],
                    propagateToGateway: false
                )
            }
        case "sign_in_account":
            emailInput = cmd.arguments["email"] ?? ""
            passwordInput = cmd.arguments["password"] ?? ""
            pending2FAToken = nil
            submitSignIn()
        case "verify_2fa":
            totpCodeInput = cmd.arguments["code"] ?? ""
            submitSignIn()
        case "cancel_sign_in":
            resetSignInForm()
        case "sign_out_account":
            signOutAccount()
        case "open_gateway_portal":
            openGatewayPortal()
        case "set_approval_mode":
            if let mode = cmd.arguments["mode"], mode == "auto" || mode == "manual" {
                setApprovalMode(mode)
            }
        case "configure_rustdesk":
            let install = cmd.arguments["installIfMissing"] != "false"
            let elevate = cmd.arguments["elevatePassword"] != "false"
            configureDesktop(installIfMissing: install, elevatePassword: elevate)
        case "enable_crossdesk":
            enableCrossDesk()
        case "disable_crossdesk":
            disableCrossDesk()
        case "prompt_screen_recording":
            promptScreenRecordingPermission()
        case "prompt_accessibility":
            promptAccessibilityPermission()
        default:
            break
        }
    }

    private func syncFleetBridgeSlotAndElection() {
        guard status != nil || consecutiveRefreshFailures >= 4 else { return }
        let rawDevices = status?.devices ?? []
        let connectedCount = rawDevices.filter(\.isConnected).count
        let rows = MenuBarStatusLogic.displayHarnesses(from: status?.harnesses ?? [])
        let onlineHarnesses = rows.filter { $0.isEnabled && $0.online }.count

        let mappedPairing: LinkPairingSnapshot? = pairing.flatMap { p in
            let snap = LinkPairingSnapshot(
                pairingURL: p.pairingURL,
                hostFingerprint: p.hostFingerprint,
                expiresAtISO: p.expiresAt
            )
            return snap.secondsRemaining() > 0 ? snap : nil
        }

        let sortedDevices = rawDevices.sorted { a, b in
            let comparison = a.name.localizedStandardCompare(b.name)
            if comparison != .orderedSame { return comparison == .orderedAscending }
            return a.id < b.id
        }
        let mappedDevices: [LinkPairedDeviceItem] = sortedDevices.map { dev in
            LinkPairedDeviceItem(
                deviceId: dev.id,
                deviceName: dev.name,
                platform: nil,
                isConnected: dev.isConnected,
                lastSeenLabel: Self.shortSeenLabel(dev.lastSeenAt)
            )
        }

        let optimisticEnabledSet = optimisticEnabledHarnesses.map(Set.init)
        let mappedHarnesses: [LinkHarnessItem] = rows.map { row in
            let isEnabled = optimisticEnabledSet.map { enabled in
                row.harnessIDs.allSatisfy(enabled.contains)
            } ?? row.isEnabled
            return LinkHarnessItem(
                id: row.id,
                harnessIds: row.harnessIDs,
                name: row.name,
                online: row.online,
                isEnabled: isEnabled,
                isReadOnly: row.isReadOnly,
                statusLabel: row.statusLabel
            )
        }

        let mappedThreads: [LinkWorkbenchThreadItem] = (status?.oplApp?.recentThreads ?? []).prefix(6).map { t in
            LinkWorkbenchThreadItem(
                id: t.id,
                title: t.displayTitle,
                isRunning: t.isRunning
            )
        }

        let mappedDesktop: LinkDesktopControlSummary? = status?.desktop.map { desk in
            let cd = desk.crossdesk
            let screenRecording = cd?.permissions?.screenRecording ?? CGPreflightScreenCaptureAccess()
            let accessibility = cd?.permissions?.accessibility ?? AXIsProcessTrusted()
            return LinkDesktopControlSummary(
                crossdeskInstalled: cd?.installed ?? false,
                crossdeskManaged: cd?.managed ?? false,
                crossdeskRunning: cd?.running ?? false,
                crossdeskConnected: cd?.connected ?? false,
                crossdeskLegacyPreserved: cd?.legacyPreserved ?? false,
                crossdeskInstallState: cd?.installState,
                crossdeskInstallProgress: cd?.installProgress,
                crossdeskInstallError: cd?.installError,
                crossdeskDeviceId: cd?.deviceId,
                crossdeskServerHost: cd?.serverHost,
                screenRecordingGranted: screenRecording,
                accessibilityGranted: accessibility,
                rustdeskAvailable: desk.available,
                rustdeskConfigured: desk.available && desk.configApplied == true,
                rustdeskDeviceId: desk.deviceId
            )
        }

        let peerGatewayReusable = fleetBridgeBus.readActiveSlots()[.gateway]?.gateway.map {
            $0.signedIn || $0.localOplReusable
        } ?? false

        let linkPayload = FleetLinkSlotPayload(
            remoteEnabled: optimisticRemoteEnabled ?? status?.remoteEnabled ?? false,
            relayStatus: status?.relay.status ?? (isStartingHost ? "connecting" : "stopped"),
            relayReasonCode: status?.relay.reasonCode,
            computerName: computerName,
            accountSignedIn: status?.account.signedIn ?? false,
            accountEmail: status?.account.email,
            oplCliAvailable: (status?.account.oplCliAvailable ?? false) || peerGatewayReusable,
            pending2FA: pending2FAToken != nil,
            isMutating: isMutating || isStartingHost,
            lastError: errorMessage,
            connectedDevices: connectedCount,
            pairedDevices: status?.pairedDevices ?? rawDevices.count,
            activePairing: mappedPairing,
            devices: mappedDevices,
            harnesses: mappedHarnesses,
            oplAppConnected: status?.oplApp?.connected ?? false,
            oplAppWindowVisible: status?.oplApp?.windowVisible ?? false,
            oplAppRunningCount: runningCount,
            recentThreads: mappedThreads,
            onlineHarnesses: onlineHarnesses,
            approvalMode: status?.config.effectiveApprovalMode ?? "auto",
            desktop: mappedDesktop
        )

        try? fleetBridgeBus.publishSlot(
            FleetBridgeSlotEnvelope(
                slotId: .link,
                priority: EmbeddedLifecycle.enabled ? FleetBridgeSlotID.bridge.defaultPriority : nil,
                appName: "OPL Fleet Link",
                link: linkPayload
            )
        )

        updateFleetBridgeElection()
    }

    private func updateFleetBridgeElection() {
        let prefs = fleetBridgeBus.readPreferences()
        let cooperation = prefs.cooperationEnabled
        let activeSlots = fleetBridgeBus.readActiveSlots()
        let evaluated = FleetBridgeElection.evaluate(
            selfSlot: .link,
            cooperationEnabled: cooperation,
            stripMode: prefs.stripMode,
            slots: activeSlots
        )
        if bridgeState != evaluated { bridgeState = evaluated }
        let yielded = !evaluated.shouldShowStatusItem
        if bridgeYieldedToLeader != yielded { bridgeYieldedToLeader = yielded }
    }

    private static func shortSeenLabel(_ iso: String) -> String? {
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let d = f1.date(from: iso) ?? ISO8601DateFormatter().date(from: iso) else { return nil }
        let delta = Date().timeIntervalSince(d)
        if delta < 60 { return "刚刚活跃" }
        if delta < 3600 { return "\(max(1, Int(delta / 60))) 分钟前" }
        if delta < 86400 { return "\(Int(delta / 3600)) 小时前" }
        return "\(Int(delta / 86400)) 天前"
    }

    private func sendHeartbeatOnly() async {
        let cooperation = status?.config.singleIconCooperation ?? true
        try? await client.sendMenuBarHeartbeat(singleIconCooperation: cooperation, hidden: isIconHidden)
    }

    private func updateVisualMode() {
        visualMode = MenuBarStatusLogic.deriveVisualMode(
            status: status,
            isStarting: isStartingHost,
            lastError: errorMessage
        )
    }

    public var singleIconCooperation: Bool {
        status?.config.singleIconCooperation ?? true
    }

    public var computerName: String {
        let hostName = status?.hostName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hostName, !hostName.isEmpty {
            return hostName
        }
        return Host.current().localizedName ?? "此电脑"
    }

    public var toolTipText: String {
        MenuBarStatusLogic.menuBarToolTip(mode: visualMode, runningCount: runningCount)
    }

    public func toggleRemote(_ enabled: Bool) {
        optimisticRemoteEnabled = enabled
        syncFleetBridgeSlotAndElection()
        mutate {
            if enabled {
                if self.status == nil {
                    try await HostProcessSupervisor.ensureDaemonRunning(client: self.client)
                }
                try await self.client.enableRemote()
            } else {
                self.clearPairing()
                try await self.client.disableRemote()
            }
        }
    }

    public func reconnectRemote() {
        mutate {
            if self.status == nil {
                try await HostProcessSupervisor.ensureDaemonRunning(client: self.client)
            }
            try await self.client.reconnectRemote()
        }
    }

    public func toggleHarness(_ id: String, enabled: Bool) {
        toggleHarnesses([id], enabled: enabled)
    }

    public func toggleHarnesses(_ ids: [String], enabled: Bool) {
        let current = optimisticEnabledHarnesses ?? status?.config.enabledHarnesses ?? ["codex", "antigravity-cli", "antigravity-desktop", "dsh"]
        var next = current
        if enabled {
            for id in ids where !next.contains(id) { next.append(id) }
        } else {
            let removeSet = Set(ids)
            next.removeAll { removeSet.contains($0) }
        }
        optimisticEnabledHarnesses = next
        syncFleetBridgeSlotAndElection()
        mutate {
            try await self.client.setHarnesses(next)
        }
    }

    public func setApprovalMode(_ mode: String) {
        let normalized = mode == "manual" ? "manual" : "auto"
        mutate {
            try await self.client.setPreferences(approvalMode: normalized)
        }
    }

    public func configureDesktop(installIfMissing: Bool = true, elevatePassword: Bool = true) {
        mutate {
            try await self.client.configureDesktop(installIfMissing: installIfMissing, elevatePassword: elevatePassword)
        }
    }

    public func enableCrossDesk() {
        mutate {
            if self.status == nil {
                try await HostProcessSupervisor.ensureDaemonRunning(client: self.client)
            }
            try await self.client.startCrossDesk(asyncInstall: true)
        }
    }

    public func disableCrossDesk() {
        mutate {
            try await self.client.stopCrossDesk()
        }
    }

    public func promptScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture")
            ?? URL(string: "x-apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    public func promptAccessibilityPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility")
            ?? URL(string: "x-apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    public func toggleSingleIconCooperation(_ enabled: Bool) {
        var prefs = fleetBridgeBus.readPreferences()
        prefs.cooperationEnabled = enabled
        try? fleetBridgeBus.writePreferences(prefs)
        if enabled {
            forceVisibleForPairing = false
        }
        syncFleetBridgeSlotAndElection()
        mutate {
            try await self.client.setPreferences(singleIconCooperation: enabled)
            try? await self.client.sendMenuBarHeartbeat(singleIconCooperation: enabled, hidden: self.isIconHidden)
        }
    }

    public func setBridgeStripMode(_ mode: FleetBridgeStripMode) {
        var prefs = fleetBridgeBus.readPreferences()
        prefs.stripMode = mode
        try? fleetBridgeBus.writePreferences(prefs)
        syncFleetBridgeSlotAndElection()
    }

    public func requestLeaderOpenPopover() {
        let target = bridgeState.leaderSlot
        guard target != .link else { return }
        try? fleetBridgeBus.enqueueAction(
            FleetBridgeActionCommand(
                targetSlot: target,
                action: "open_bridge_popover",
                arguments: ["tab": FleetBridgeTab.link.rawValue]
            )
        )
    }

    public func toggleLaunchAtLogin(_ enabled: Bool) {
        mutate {
            try await self.client.serviceAction(enabled ? "install" : "uninstall")
        }
    }

    public func createPairing() {
        mutate {
            let payload = try await self.client.pair()
            self.pairing = payload
            self.copiedPairingURL = false
            self.startPairingCountdown(expiresAt: payload.expiresAt)
        }
    }

    public func clearPairing() {
        pairing = nil
        pairingSecondsRemaining = 0
        copiedPairingURL = false
        forceVisibleForPairing = false
        countdownTask?.cancel()
        countdownTask = nil
    }

    public func copyPairingURL() {
        guard let url = pairing?.pairingURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
        copiedPairingURL = true
    }

    public func revokeDevice(_ id: String) {
        mutate {
            try await self.client.revokeDevice(id: id)
        }
    }

    private func propagateSSOToGatewayIfNeeded(accessToken: String? = nil, refreshToken: String? = nil) {
        let gatewaySignedIn = fleetBridgeBus.readActiveSlots()[.gateway]?.gateway?.signedIn ?? false
        guard !gatewaySignedIn else { return }
        if let refresh = refreshToken, !refresh.isEmpty {
            try? fleetBridgeBus.enqueueAction(
                FleetBridgeActionCommand(
                    targetSlot: .gateway,
                    action: "import_session",
                    arguments: [
                        "access_token": accessToken ?? "",
                        "refresh_token": refresh,
                        "from_peer": "true",
                    ]
                )
            )
        } else {
            try? fleetBridgeBus.enqueueAction(
                FleetBridgeActionCommand(
                    targetSlot: .gateway,
                    action: "reuse_opl_account",
                    arguments: ["from_peer": "true"]
                )
            )
        }
    }

    public func reuseOplAccount(accessToken: String? = nil, propagateToGateway: Bool = true) {
        let trimmedToken = accessToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        if (trimmedToken == nil || trimmedToken?.isEmpty == true),
           status?.account.oplCliAvailable != true,
           let gw = fleetBridgeBus.readActiveSlots()[.gateway]?.gateway,
           (gw.signedIn || gw.localOplReusable)
        {
            errorMessage = nil
            resetSignInForm()
            try? fleetBridgeBus.enqueueAction(
                FleetBridgeActionCommand(
                    targetSlot: .gateway,
                    action: "provide_sso_token",
                    arguments: ["from_peer": "true"]
                )
            )
            return
        }

        mutate {
            try await self.client.reuseOplAccount(accessToken: trimmedToken)
            self.resetSignInForm()
            if propagateToGateway {
                self.propagateSSOToGatewayIfNeeded()
            }
        }
    }

    public func submitSignIn() {
        let email = emailInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = passwordInput
        let code = totpCodeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if let pendingToken = pending2FAToken {
            guard !code.isEmpty else {
                errorMessage = "请输入双重验证码。"
                return
            }
            mutate {
                let result = try await self.client.verifyGateway2FA(tempToken: pendingToken, code: code)
                self.resetSignInForm()
                self.propagateSSOToGatewayIfNeeded(
                    accessToken: result.gatewayAccessToken,
                    refreshToken: result.gatewayRefreshToken
                )
            }
            return
        }
        guard !email.isEmpty, !password.isEmpty else {
            errorMessage = "请输入 OPL Cloud 账号邮箱与密码。"
            return
        }
        mutate {
            let result = try await self.client.loginGateway(email: email, password: password)
            if result.status == "verification_required", let tempToken = result.tempToken {
                self.pending2FAToken = tempToken
                self.passwordInput = ""
                self.totpCodeInput = ""
                self.errorMessage = nil
            } else {
                self.resetSignInForm()
                self.propagateSSOToGatewayIfNeeded(
                    accessToken: result.gatewayAccessToken,
                    refreshToken: result.gatewayRefreshToken
                )
            }
        }
    }

    public func signOutAccount() {
        mutate {
            self.clearPairing()
            try await self.client.signOutAccount()
        }
    }

    public func resetSignInForm() {
        showSignInForm = false
        emailInput = ""
        passwordInput = ""
        totpCodeInput = ""
        pending2FAToken = nil
    }

    public func triggerOplAppAction(_ action: String, threadId: String? = nil) {
        mutate {
            try await self.client.sendOplAppAction(action, threadId: threadId)
        }
    }

    public func openOplApp() {
        HostProcessSupervisor.openOplApp()
    }

    public func openGatewayPortal() {
        HostProcessSupervisor.openGatewayWebPortal()
    }

    public func openHostLogs() {
        HostProcessSupervisor.openHostLog(dataDirectory: client.dataDirectoryURL)
    }

    public func restartDaemon() {
        mutate {
            HostProcessSupervisor.markIntentionalEmbeddedStop()
            self.embeddedHostExitedUnexpectedly = false
            self.autoRestartAttempt = 0
            self.nextAutoRestartAt = nil
            if self.status?.service.installed == true {
                try await self.client.serviceAction("restart")
            } else {
                try? await self.client.shutdownHost()
                try? await Task.sleep(nanoseconds: 500_000_000)
                try await HostProcessSupervisor.ensureDaemonRunning(client: self.client)
            }
        }
    }

    public func quitEverything() {
        isStoppingStore = true
        HostProcessSupervisor.onEmbeddedHostUnexpectedExit = nil
        HostProcessSupervisor.markIntentionalEmbeddedStop()
        Task {
            isMutating = true
            if status?.service.installed == true {
                try? await client.serviceAction("stop")
            }
            try? await client.shutdownHost()
            stop()
            NSApplication.shared.terminate(nil)
        }
    }

    private func mutate(_ work: @escaping () async throws -> Void) {
        guard !isMutating else { return }
        isMutating = true
        errorMessage = nil
        pendingMutation = Task {
            defer {
                self.isMutating = false
                self.pendingMutation = nil
                self.drainFleetBridgeActions()
            }
            do {
                try await work()
                await self.refreshOnce(sendHeartbeat: true)
            } catch {
                await self.refreshOnce(sendHeartbeat: false)
                self.errorMessage = error.localizedDescription
                if error is CancellationError { throw error }
                throw FleetBridgeBus.DeliveryError.rejected
            }
        }
    }

    private func startPairingCountdown(expiresAt: String) {
        countdownTask?.cancel()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let targetDate = formatter.date(from: expiresAt)
            ?? ISO8601DateFormatter().date(from: expiresAt)
            ?? Date().addingTimeInterval(120)

        let update = { [weak self] in
            guard let self else { return }
            let remaining = max(0, Int(ceil(targetDate.timeIntervalSinceNow)))
            self.pairingSecondsRemaining = remaining
            if remaining == 0 {
                self.clearPairing()
            }
        }
        update()
        countdownTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                await MainActor.run { update() }
                if self?.pairing == nil { break }
            }
        }
    }
}
#endif
