#if os(macOS)
import AppKit
import ApplicationServices
import BridgePanels
import Combine
import CoreGraphics
import Foundation

@MainActor
public final class MenuBarStore: ObservableObject {
    @Published public var status: HostStatusSnapshot?
    @Published public var visualMode: MenuBarVisualMode = .linkConnecting
    @Published public var runningCount = 0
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
    private var pendingMutation: Task<Void, Error>?
    private var bridgeDelivery: Task<Void, Never>?
    private var consecutiveRefreshFailures = 0
    private var isStoppingStore = false
    private var embeddedHostExitedUnexpectedly = false
    private var autoRestartAttempt = 0
    private var nextAutoRestartAt: Date?
    private var healthySince: Date?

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
        !isIconHidden && (forceVisibleForPairing || !bridgeYieldedToLeader)
    }

    public var singleIconCooperation: Bool { status?.config.singleIconCooperation ?? true }

    public var computerName: String {
        let name = status?.hostName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (name?.isEmpty == false) ? name! : (Host.current().localizedName ?? "此电脑")
    }

    public var toolTipText: String {
        MenuBarStatusLogic.menuBarToolTip(mode: visualMode, runningCount: runningCount)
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
                if !self.isMutating { self.errorMessage = "远控后台意外退出（\(exitStatus)），正在自动恢复…" }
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
            if self.autoStart { await self.bootDaemon(checkForUpdate: !EmbeddedLifecycle.enabled) }
            while !Task.isCancelled {
                await self.refreshOnce(sendHeartbeat: true)
                let st = self.status?.desktop?.crossdesk?.installState
                let ns: UInt64 = (st == "downloading" || st == "verifying") ? 1_000_000_000 : 2_500_000_000
                try? await Task.sleep(nanoseconds: ns)
            }
        }
    }

    public func stop() {
        isStoppingStore = true
        HostProcessSupervisor.onEmbeddedHostUnexpectedExit = nil
        pollTask?.cancel(); pollTask = nil
        bridgeWatcher?.stop(); bridgeWatcher = nil
        countdownTask?.cancel(); countdownTask = nil
        if autoStart { fleetBridgeBus.removeSlot(.link) }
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
        if bridgeYieldedToLeader { forceVisibleForPairing = true }
        Task { try? await client.sendMenuBarHeartbeat(singleIconCooperation: singleIconCooperation, hidden: false) }
    }

    public func hideMenuBarIcon() {
        isIconHidden = true
        forceVisibleForPairing = false
        UserDefaults.standard.set(true, forKey: Self.hiddenKey)
        Task { try? await client.sendMenuBarHeartbeat(singleIconCooperation: singleIconCooperation, hidden: true) }
    }

    public func bootDaemon(checkForUpdate: Bool = false) async {
        guard !isStartingHost else { return }
        isStartingHost = true
        updateVisualMode()
        defer { isStartingHost = false; updateVisualMode() }
        do {
            let snapshot = try await HostProcessSupervisor.ensureDaemonRunning(client: client)
            if checkForUpdate { try await HostProcessSupervisor.restartAfterUpdateIfNeeded(snapshot: snapshot, client: client) }
            errorMessage = nil
            await refreshOnce(sendHeartbeat: true)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    static func shouldClearStatusAfterRefreshFailure(consecutiveFailures: Int, isStartingHost: Bool) -> Bool {
        !isStartingHost && consecutiveFailures >= 4
    }

    public func refreshOnce(sendHeartbeat: Bool = false) async {
        isOplAppInstalled = HostProcessSupervisor.findInstalledOplApp() != nil
        if autoStart { drainFleetBridgeActions() }
        do {
            if sendHeartbeat { try? await client.sendMenuBarHeartbeat(singleIconCooperation: singleIconCooperation, hidden: isIconHidden) }
            let snapshot = try await client.status(timeout: 6.0)
            consecutiveRefreshFailures = 0
            embeddedHostExitedUnexpectedly = false
            let now = Date()
            if let hs = healthySince {
                if now.timeIntervalSince(hs) >= HostAutoRestartPolicy.stableResetInterval { autoRestartAttempt = 0; nextAutoRestartAt = nil }
            } else { healthySince = now }
            status = snapshot
            optimisticRemoteEnabled = nil
            optimisticEnabledHarnesses = nil
            errorMessage = nil
            runningCount = snapshot.oplApp?.connected == true ? (snapshot.oplApp?.runningCount ?? 0) : 0
            if !snapshot.remoteEnabled { clearPairing() }
        } catch {
            consecutiveRefreshFailures += 1
            healthySince = nil
            if Self.shouldClearStatusAfterRefreshFailure(consecutiveFailures: consecutiveRefreshFailures, isStartingHost: isStartingHost) {
                status = nil
                runningCount = 0
            }
            await attemptAutoRestartIfNeeded()
        }
        updateVisualMode()
        if autoStart { syncFleetBridgeSlotAndElection() }
    }

    private func attemptAutoRestartIfNeeded() async {
        let now = Date()
        guard HostAutoRestartPolicy.shouldAttemptAutoRestart(
            autoStart: autoStart, isStartingHost: isStartingHost, isMutating: isMutating, isStopping: isStoppingStore,
            consecutiveRefreshFailures: consecutiveRefreshFailures, embeddedProcessExited: embeddedHostExitedUnexpectedly,
            now: now, nextAllowedAttemptAt: nextAutoRestartAt
        ) else { return }
        autoRestartAttempt += 1
        nextAutoRestartAt = now.addingTimeInterval(HostAutoRestartPolicy.delay(forAttempt: autoRestartAttempt))
        embeddedHostExitedUnexpectedly = false
        await bootDaemon(checkForUpdate: false)
    }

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
        case "refresh": Task { await refreshOnce() }
        case "open_opl_app": openOplApp()
        case "toggle_opl_app_window": triggerOplAppAction(status?.oplApp?.windowVisible == true ? "hideWindow" : "showWindow")
        case "new_opl_task": if status?.oplApp?.connected == true { triggerOplAppAction("newTask") } else { openOplApp() }
        case "open_opl_runtime": triggerOplAppAction("openRuntime")
        case "open_opl_thread":
            if let tid = cmd.arguments["thread_id"], !tid.isEmpty { triggerOplAppAction("openThread", threadId: tid) }
        case "set_remote_enabled": toggleRemote(cmd.arguments["enabled"] == "true")
        case "reconnect_remote": reconnectRemote()
        case "create_pairing", "open_link_pairing": createPairing()
        case "clear_pairing": clearPairing()
        case "revoke_device":
            if let did = cmd.arguments["device_id"], !did.isEmpty { revokeDevice(did) }
        case "set_harnesses_enabled":
            let ids = (cmd.arguments["ids"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !ids.isEmpty { toggleHarnesses(ids, enabled: cmd.arguments["enabled"] == "true") }
        case "reuse_opl_account": reuseOplAccount(accessToken: cmd.arguments["access_token"], propagateToGateway: cmd.arguments["from_peer"] != "true")
        case "sync_from_gateway_vault":
            if status?.account.signedIn != true { reuseOplAccount(accessToken: cmd.arguments["access_token"], propagateToGateway: false) }
        case "sign_in_account":
            emailInput = cmd.arguments["email"] ?? ""
            passwordInput = cmd.arguments["password"] ?? ""
            pending2FAToken = nil
            submitSignIn()
        case "verify_2fa": totpCodeInput = cmd.arguments["code"] ?? ""; submitSignIn()
        case "cancel_sign_in": resetSignInForm()
        case "sign_out_account": signOutAccount()
        case "open_gateway_portal": openGatewayPortal()
        case "set_approval_mode":
            if let mode = cmd.arguments["mode"], mode == "auto" || mode == "manual" { setApprovalMode(mode) }
        case "configure_rustdesk":
            configureDesktop(installIfMissing: cmd.arguments["installIfMissing"] != "false", elevatePassword: cmd.arguments["elevatePassword"] != "false")
        case "enable_crossdesk": enableCrossDesk()
        case "disable_crossdesk": disableCrossDesk()
        case "prompt_screen_recording": promptScreenRecordingPermission()
        case "prompt_accessibility": promptAccessibilityPermission()
        default: break
        }
    }

    private func syncFleetBridgeSlotAndElection() {
        guard status != nil || consecutiveRefreshFailures >= 4 else { return }
        let rawDevices = status?.devices ?? []
        let rows = MenuBarStatusLogic.displayHarnesses(from: status?.harnesses ?? [])
        let mappedPairing = pairing.flatMap { p -> LinkPairingSnapshot? in
            let snap = LinkPairingSnapshot(pairingURL: p.pairingURL, hostFingerprint: p.hostFingerprint, expiresAtISO: p.expiresAt)
            return snap.secondsRemaining() > 0 ? snap : nil
        }
        let mappedDevices = rawDevices.sorted { a, b in
            let cmp = a.name.localizedStandardCompare(b.name)
            return cmp != .orderedSame ? cmp == .orderedAscending : a.id < b.id
        }.map { LinkPairedDeviceItem(deviceId: $0.id, deviceName: $0.name, platform: nil, isConnected: $0.isConnected, lastSeenLabel: Self.shortSeenLabel($0.lastSeenAt)) }

        let optSet = optimisticEnabledHarnesses.map(Set.init)
        let mappedHarnesses = rows.map { row in
            LinkHarnessItem(
                id: row.id, harnessIds: row.harnessIDs, name: row.name, online: row.online,
                isEnabled: optSet.map { s in row.harnessIDs.allSatisfy(s.contains) } ?? row.isEnabled,
                isReadOnly: row.isReadOnly, statusLabel: row.statusLabel
            )
        }
        let mappedDesktop = status?.desktop.map { desk -> LinkDesktopControlSummary in
            let cd = desk.crossdesk
            return LinkDesktopControlSummary(
                crossdeskInstalled: cd?.installed ?? false, crossdeskManaged: cd?.managed ?? false,
                crossdeskRunning: cd?.running ?? false, crossdeskConnected: cd?.connected ?? false,
                crossdeskLegacyPreserved: cd?.legacyPreserved ?? false, crossdeskInstallState: cd?.installState,
                crossdeskInstallProgress: cd?.installProgress, crossdeskInstallError: cd?.installError,
                crossdeskDeviceId: cd?.deviceId, crossdeskServerHost: cd?.serverHost,
                screenRecordingGranted: cd?.permissions?.screenRecording ?? CGPreflightScreenCaptureAccess(),
                accessibilityGranted: cd?.permissions?.accessibility ?? AXIsProcessTrusted(),
                rustdeskAvailable: desk.available, rustdeskConfigured: desk.available && desk.configApplied == true,
                rustdeskDeviceId: desk.deviceId
            )
        }
        let peerGW = fleetBridgeBus.readActiveSlots()[.gateway]?.gateway.map { $0.signedIn || $0.localOplReusable } ?? false
        let payload = FleetLinkSlotPayload(
            remoteEnabled: optimisticRemoteEnabled ?? status?.remoteEnabled ?? false,
            relayStatus: status?.relay.status ?? (isStartingHost ? "connecting" : "stopped"),
            relayReasonCode: status?.relay.reasonCode, computerName: computerName,
            accountSignedIn: status?.account.signedIn ?? false, accountEmail: status?.account.email,
            oplCliAvailable: (status?.account.oplCliAvailable ?? false) || peerGW,
            pending2FA: pending2FAToken != nil, isMutating: isMutating || isStartingHost, lastError: errorMessage,
            connectedDevices: rawDevices.filter(\.isConnected).count, pairedDevices: status?.pairedDevices ?? rawDevices.count,
            activePairing: mappedPairing, devices: mappedDevices, harnesses: mappedHarnesses,
            oplAppConnected: status?.oplApp?.connected ?? false, oplAppWindowVisible: status?.oplApp?.windowVisible ?? false,
            oplAppRunningCount: runningCount,
            recentThreads: (status?.oplApp?.recentThreads ?? []).prefix(6).map { LinkWorkbenchThreadItem(id: $0.id, title: $0.displayTitle, isRunning: $0.isRunning) },
            onlineHarnesses: rows.filter { $0.isEnabled && $0.online }.count,
            approvalMode: status?.config.effectiveApprovalMode ?? "auto", desktop: mappedDesktop
        )
        try? fleetBridgeBus.publishSlot(FleetBridgeSlotEnvelope(
            slotId: .link, priority: EmbeddedLifecycle.enabled ? FleetBridgeSlotID.bridge.defaultPriority : nil,
            appName: "OPL Fleet Link", link: payload
        ))
        updateFleetBridgeElection()
    }

    private func updateFleetBridgeElection() {
        let prefs = fleetBridgeBus.readPreferences()
        let evaluated = FleetBridgeElection.evaluate(
            selfSlot: .link, cooperationEnabled: prefs.cooperationEnabled, stripMode: prefs.stripMode, slots: fleetBridgeBus.readActiveSlots()
        )
        if bridgeState != evaluated { bridgeState = evaluated }
        let yielded = !evaluated.shouldShowStatusItem
        if bridgeYieldedToLeader != yielded { bridgeYieldedToLeader = yielded }
    }

    private static func shortSeenLabel(_ iso: String) -> String? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let d = f.date(from: iso) ?? ISO8601DateFormatter().date(from: iso) else { return nil }
        let delta = Date().timeIntervalSince(d)
        if delta < 60 { return "刚刚活跃" }
        if delta < 3600 { return "\(max(1, Int(delta / 60))) 分钟前" }
        return delta < 86400 ? "\(Int(delta / 3600)) 小时前" : "\(Int(delta / 86400)) 天前"
    }

    private func updateVisualMode() {
        visualMode = MenuBarStatusLogic.deriveVisualMode(status: status, isStarting: isStartingHost, lastError: errorMessage)
    }

    public func toggleRemote(_ enabled: Bool) {
        optimisticRemoteEnabled = enabled
        syncFleetBridgeSlotAndElection()
        mutate {
            if enabled {
                if self.status == nil { try await HostProcessSupervisor.ensureDaemonRunning(client: self.client) }
                try await self.client.enableRemote()
            } else {
                self.clearPairing()
                try await self.client.disableRemote()
            }
        }
    }

    public func reconnectRemote() {
        mutate {
            if self.status == nil { try await HostProcessSupervisor.ensureDaemonRunning(client: self.client) }
            try await self.client.reconnectRemote()
        }
    }

    public func toggleHarness(_ id: String, enabled: Bool) { toggleHarnesses([id], enabled: enabled) }

    public func toggleHarnesses(_ ids: [String], enabled: Bool) {
        var next = optimisticEnabledHarnesses ?? status?.config.enabledHarnesses ?? ["codex", "antigravity-cli", "antigravity-desktop", "dsh"]
        if enabled { ids.filter { !next.contains($0) }.forEach { next.append($0) } }
        else { let rm = Set(ids); next.removeAll(where: rm.contains) }
        optimisticEnabledHarnesses = next
        syncFleetBridgeSlotAndElection()
        mutate { try await self.client.setHarnesses(next) }
    }

    public func setApprovalMode(_ mode: String) { mutate { try await self.client.setPreferences(approvalMode: mode == "manual" ? "manual" : "auto") } }
    public func configureDesktop(installIfMissing: Bool = true, elevatePassword: Bool = true) {
        mutate { try await self.client.configureDesktop(installIfMissing: installIfMissing, elevatePassword: elevatePassword) }
    }
    public func enableCrossDesk() {
        mutate {
            if self.status == nil { try await HostProcessSupervisor.ensureDaemonRunning(client: self.client) }
            try await self.client.startCrossDesk(asyncInstall: true)
        }
    }
    public func disableCrossDesk() { mutate { try await self.client.stopCrossDesk() } }

    public func promptScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
        openPrivacyPane("Privacy_ScreenCapture")
    }

    public func promptAccessibilityPermission() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        openPrivacyPane("Privacy_Accessibility")
    }

    private func openPrivacyPane(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(pane)")
            ?? URL(string: "x-apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    public func toggleSingleIconCooperation(_ enabled: Bool) {
        var prefs = fleetBridgeBus.readPreferences()
        prefs.cooperationEnabled = enabled
        try? fleetBridgeBus.writePreferences(prefs)
        if enabled { forceVisibleForPairing = false }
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
        guard bridgeState.leaderSlot != .link else { return }
        try? fleetBridgeBus.enqueueAction(
            FleetBridgeActionCommand(targetSlot: bridgeState.leaderSlot, action: "open_bridge_popover", arguments: ["tab": FleetBridgeTab.link.rawValue])
        )
    }

    public func toggleLaunchAtLogin(_ enabled: Bool) { mutate { try await self.client.serviceAction(enabled ? "install" : "uninstall") } }

    public func createPairing() {
        mutate {
            let payload = try await self.client.pair()
            self.pairing = payload
            self.copiedPairingURL = false
            self.startPairingCountdown(expiresAt: payload.expiresAt)
        }
    }

    public func clearPairing() {
        pairing = nil; pairingSecondsRemaining = 0; copiedPairingURL = false; forceVisibleForPairing = false
        countdownTask?.cancel(); countdownTask = nil
    }

    public func copyPairingURL() {
        guard let url = pairing?.pairingURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
        copiedPairingURL = true
    }

    public func revokeDevice(_ id: String) { mutate { try await self.client.revokeDevice(id: id) } }

    private func propagateSSOToGatewayIfNeeded(accessToken: String? = nil, refreshToken: String? = nil) {
        guard fleetBridgeBus.readActiveSlots()[.gateway]?.gateway?.signedIn != true else { return }
        let args = (refreshToken?.isEmpty == false)
            ? ["access_token": accessToken ?? "", "refresh_token": refreshToken!, "from_peer": "true"]
            : ["from_peer": "true"]
        let action = (refreshToken?.isEmpty == false) ? "import_session" : "reuse_opl_account"
        try? fleetBridgeBus.enqueueAction(FleetBridgeActionCommand(targetSlot: .gateway, action: action, arguments: args))
    }

    public func reuseOplAccount(accessToken: String? = nil, propagateToGateway: Bool = true) {
        let trimmed = accessToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        if (trimmed?.isEmpty ?? true), status?.account.oplCliAvailable != true,
           let gw = fleetBridgeBus.readActiveSlots()[.gateway]?.gateway, gw.signedIn || gw.localOplReusable {
            errorMessage = nil; resetSignInForm()
            try? fleetBridgeBus.enqueueAction(FleetBridgeActionCommand(targetSlot: .gateway, action: "provide_sso_token", arguments: ["from_peer": "true"]))
            return
        }
        mutate {
            try await self.client.reuseOplAccount(accessToken: trimmed)
            self.resetSignInForm()
            if propagateToGateway { self.propagateSSOToGatewayIfNeeded() }
        }
    }

    public func submitSignIn() {
        let email = emailInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = passwordInput
        let code = totpCodeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if let pendingToken = pending2FAToken {
            guard !code.isEmpty else { errorMessage = "请输入双重验证码。"; return }
            mutate {
                let res = try await self.client.verifyGateway2FA(tempToken: pendingToken, code: code)
                self.resetSignInForm()
                self.propagateSSOToGatewayIfNeeded(accessToken: res.gatewayAccessToken, refreshToken: res.gatewayRefreshToken)
            }
            return
        }
        guard !email.isEmpty, !password.isEmpty else { errorMessage = "请输入 OPL Cloud 账号邮箱与密码。"; return }
        mutate {
            let res = try await self.client.loginGateway(email: email, password: password)
            if res.status == "verification_required", let temp = res.tempToken {
                self.pending2FAToken = temp; self.passwordInput = ""; self.totpCodeInput = ""; self.errorMessage = nil
            } else {
                self.resetSignInForm()
                self.propagateSSOToGatewayIfNeeded(accessToken: res.gatewayAccessToken, refreshToken: res.gatewayRefreshToken)
            }
        }
    }

    public func signOutAccount() { mutate { self.clearPairing(); try await self.client.signOutAccount() } }
    public func resetSignInForm() { showSignInForm = false; emailInput = ""; passwordInput = ""; totpCodeInput = ""; pending2FAToken = nil }
    public func triggerOplAppAction(_ action: String, threadId: String? = nil) { mutate { try await self.client.sendOplAppAction(action, threadId: threadId) } }
    public func openOplApp() { HostProcessSupervisor.openOplApp() }
    public func openGatewayPortal() { HostProcessSupervisor.openGatewayWebPortal() }
    public func openHostLogs() { HostProcessSupervisor.openHostLog(dataDirectory: client.dataDirectoryURL) }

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
            if status?.service.installed == true { try? await client.serviceAction("stop") }
            try? await client.shutdownHost()
            stop()
            NSApplication.shared.terminate(nil)
        }
    }

    private func mutate(_ work: @escaping () async throws -> Void) {
        guard !isMutating else { return }
        isMutating = true; errorMessage = nil
        pendingMutation = Task {
            defer { self.isMutating = false; self.pendingMutation = nil; self.drainFleetBridgeActions() }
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
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let targetDate = f.date(from: expiresAt) ?? ISO8601DateFormatter().date(from: expiresAt) ?? Date().addingTimeInterval(120)
        let update = { [weak self] in
            guard let self else { return }
            let remaining = max(0, Int(ceil(targetDate.timeIntervalSinceNow)))
            self.pairingSecondsRemaining = remaining
            if remaining == 0 { self.clearPairing() }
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
