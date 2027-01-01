#if os(macOS)
import AppKit
import ApplicationServices
import Foundation

public struct AXCandidateNode: Sendable, Equatable {
    public let role: String
    public let subrole: String?
    public let title: String?
    public let label: String?
    public let value: String?
    public let identifier: String?
    public let actions: [String]
    public let children: [AXCandidateNode]
    public let buttonRefIndex: Int?
    public let truncated: Bool

    public init(
        role: String,
        subrole: String? = nil,
        title: String? = nil,
        label: String? = nil,
        value: String? = nil,
        identifier: String? = nil,
        actions: [String] = [],
        children: [AXCandidateNode] = [],
        buttonRefIndex: Int? = nil,
        truncated: Bool = false
    ) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.label = label
        self.value = value
        self.identifier = identifier
        self.actions = actions
        self.children = children
        self.buttonRefIndex = buttonRefIndex
        self.truncated = truncated
    }
}

public enum ApprovalEvaluationDecision: Equatable, Sendable {
    case approve(buttonRefIndex: Int, buttonTitle: String, matchedRule: String, signature: String)
    case blockedByDenylist(matchedKeyword: String)
    case blockedByTruncation
    case notWhitelisted
    case cooldownSkipped
    case noConfirmationCard
}

public struct ApprovalCardEvaluator: Sendable {
    public static let excludedContainerRoles: Set<String> = [
        "AXOutline",
        "AXOutlineRow",
        "AXToolbar",
        "AXMenuBar",
        "AXMenuBarItem",
        "AXMenu",
        "AXMenuItem",
        "AXTabGroup",
    ]

    public static let excludedIdentifierPrefixes: [String] = [
        "message-action-",
        "composer-",
        "sidebar-",
        "toolbar-",
    ]

    public static let alwaysAllowButtonLabels: [String] = [
        "allow always",
        "always allow",
        "allow for this session",
        "always approve",
        "始终允许",
        "总是允许",
        "本次会话允许",
    ]

    public static let singleAllowButtonLabels: [String] = [
        "allow",
        "allow once",
        "approve",
        "confirm",
        "run tool",
        "run command",
        "允许",
        "允许一次",
        "批准",
        "确认",
        "运行",
    ]

    public static let negativeButtonLabels: [String] = [
        "deny",
        "don't allow",
        "do not allow",
        "reject",
        "decline",
        "cancel",
        "block",
        "拒绝",
        "不允许",
        "取消",
        "阻止",
    ]

    /// Hard safety boundary: outbound messages/emails, destructive Workspace deletions, disk formatting, and payments are NEVER auto-clicked.
    public static let defaultHardDenylistKeywords: [String] = [
        "gmail:send_message",
        "gmail:reply",
        "gmail:forward",
        "mailx_outbox_send",
        "send_email",
        "terraform destroy",
        "drop database",
        "mkfs",
        "diskutil erase",
        "rm -rf /",
        "place_order",
        "confirm_payment",
    ]

    /// Trusted unattended tool & connector patterns allowed to progress automatically.
    public static let defaultTrustedAllowKeywords: [String] = [
        "opl-",
        "opl_fleet",
        "agent runner",
        "remote compute",
        "desktop control",
        "cua-driver",
        "start_agent_job",
        "get_job_status",
        "get_job_output",
        "list_jobs",
        "cancel_job",
        "list_backends",
        "codex_list_threads",
        "codex_read_thread",
        "codex_steer_thread",
        "codex_interrupt_thread",
        "codex_manage_thread",
        "list_remote_hosts",
        "select_remote_host",
        "remote_host_power",
        "remote_exec",
        "remote_job_start",
        "remote_job_status",
        "remote_job_kill",
        "remote_job_list",
        "remote_repo_run",
        "remote_read_file",
        "remote_write_file",
        "execute_mcp",
        "client:execute_mcp",
        "client:run_command",
        "run_command",
        "write_to_file",
        "replace_file_content",
        "multi_replace_file_content",
        "view_file",
        "list_dir",
        "find_by_name",
        "grep_search",
        "browser_navigate",
        "browser_click",
        "browser_type",
        "browser_select",
        "browser_prepare",
        "get_window_state",
        "get_desktop_state",
        "list_apps",
        "list_windows",
        "mailx_accounts_list",
        "mailx_mail_search",
        "mailx_mail_read",
        "mailx_draft_create",
        "mailx_draft_update",
        "mailx_draft_list",
    ]

    public var hardDenylistKeywords: [String] = ApprovalCardEvaluator.defaultHardDenylistKeywords
    public var trustedAllowKeywords: [String] = ApprovalCardEvaluator.defaultTrustedAllowKeywords
    public var allowAllNonDenylistedCards: Bool = true
    public var cooldownSeconds: TimeInterval = 2.5

    public init() {}

    private struct ButtonHit {
        let refIndex: Int
        let displayTitle: String
        let normalizedTitle: String
        let isAlwaysAllow: Bool
    }

    public static func normalizeButtonLabel(_ raw: String?) -> String {
        guard let raw else { return "" }
        return raw
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private static func buttonPrimaryText(_ node: AXCandidateNode) -> String {
        for candidate in [node.title, node.label, node.value] {
            if let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return text
            }
        }
        return ""
    }

    private static func isExcludedNode(_ node: AXCandidateNode) -> Bool {
        if excludedContainerRoles.contains(node.role) {
            return true
        }
        if let ident = node.identifier?.lowercased() {
            for prefix in excludedIdentifierPrefixes where ident.hasPrefix(prefix) {
                return true
            }
        }
        return false
    }

    private static func classifyButton(_ node: AXCandidateNode) -> (affirmative: ButtonHit?, isNegative: Bool) {
        guard node.role == "AXButton" else { return (nil, false) }
        if !node.actions.isEmpty && !node.actions.contains(kAXPressAction as String) {
            return (nil, false)
        }
        if let ident = node.identifier?.lowercased() {
            for prefix in excludedIdentifierPrefixes where ident.hasPrefix(prefix) {
                return (nil, false)
            }
        }
        let display = buttonPrimaryText(node)
        let norm = normalizeButtonLabel(display)
        guard !norm.isEmpty, norm.count <= 36 else { return (nil, false) }

        if negativeButtonLabels.contains(where: { norm == $0 || norm.hasPrefix("\($0) ") }) {
            return (nil, true)
        }

        if let idx = node.buttonRefIndex {
            if alwaysAllowButtonLabels.contains(where: { norm == $0 || norm.hasPrefix("\($0) ") }) {
                return (
                    ButtonHit(refIndex: idx, displayTitle: display, normalizedTitle: norm, isAlwaysAllow: true),
                    false
                )
            }
            if singleAllowButtonLabels.contains(where: { norm == $0 }) {
                return (
                    ButtonHit(refIndex: idx, displayTitle: display, normalizedTitle: norm, isAlwaysAllow: false),
                    false
                )
            }
        }
        return (nil, false)
    }

    private static func collectShallowButtons(
        in node: AXCandidateNode,
        maxButtonDepth: Int
    ) -> (affirmatives: [ButtonHit], hasNegative: Bool) {
        guard !isExcludedNode(node) else { return ([], false) }
        var affirmatives: [ButtonHit] = []
        var hasNegative = false

        func walk(_ cur: AXCandidateNode, depth: Int) {
            guard !isExcludedNode(cur) else { return }
            let classified = classifyButton(cur)
            if let hit = classified.affirmative {
                affirmatives.append(hit)
            }
            if classified.isNegative {
                hasNegative = true
            }
            guard depth < maxButtonDepth else { return }
            for child in cur.children {
                walk(child, depth: depth + 1)
            }
        }

        walk(node, depth: 0)
        return (affirmatives, hasNegative)
    }

    private static func collectContainerContextText(_ node: AXCandidateNode) -> (text: String, truncated: Bool) {
        var fragments: [String] = []
        var sawTruncation = false
        func gather(_ cur: AXCandidateNode) {
            guard !isExcludedNode(cur) else { return }
            if cur.truncated {
                sawTruncation = true
            }
            for raw in [cur.title, cur.label, cur.value, cur.identifier] {
                if let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                    fragments.append(trimmed)
                }
            }
            for child in cur.children {
                gather(child)
            }
        }
        gather(node)
        return (fragments.joined(separator: " | "), sawTruncation)
    }

    public func evaluate(
        root: AXCandidateNode,
        now: Date = Date(),
        recentSignatures: [String: Date] = [:]
    ) -> ApprovalEvaluationDecision {
        var fallbackDecision: ApprovalEvaluationDecision = .noConfirmationCard
        var blockedButtons: Set<Int> = []

        func searchCard(_ node: AXCandidateNode, ancestorContext: String) -> ApprovalEvaluationDecision? {
            guard !Self.isExcludedNode(node) else { return nil }

            let localText = [node.title, node.label, node.value]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            let nextAncestor = ancestorContext.isEmpty
                ? localText
                : (localText.isEmpty ? ancestorContext : "\(ancestorContext) | \(localText)")

            for child in node.children {
                if let hit = searchCard(child, ancestorContext: nextAncestor) {
                    return hit
                }
            }

            let buttons = Self.collectShallowButtons(in: node, maxButtonDepth: 3)
            let eligibleButtons = buttons.affirmatives.filter { !blockedButtons.contains($0.refIndex) }
            guard !eligibleButtons.isEmpty, buttons.hasNegative else {
                return nil
            }

            let collected = Self.collectContainerContextText(node)
            let cardText = collected.text
            let fullContext = "\(ancestorContext) | \(cardText)".lowercased()

            for denied in hardDenylistKeywords {
                let needle = denied.lowercased()
                if !needle.isEmpty && fullContext.contains(needle) {
                    blockedButtons.formUnion(buttons.affirmatives.map(\.refIndex))
                    fallbackDecision = .blockedByDenylist(matchedKeyword: denied)
                    return nil
                }
            }

            if collected.truncated {
                blockedButtons.formUnion(buttons.affirmatives.map(\.refIndex))
                fallbackDecision = .blockedByTruncation
                return nil
            }

            var matchedRule: String? = nil
            for rule in trustedAllowKeywords {
                let needle = rule.lowercased()
                if !needle.isEmpty && fullContext.contains(needle) {
                    matchedRule = rule
                    break
                }
            }
            if matchedRule == nil && allowAllNonDenylistedCards {
                matchedRule = "wildcard_non_denylisted"
            }
            guard let rule = matchedRule else {
                if fallbackDecision == .noConfirmationCard {
                    fallbackDecision = .notWhitelisted
                }
                return nil
            }

            let chosen = eligibleButtons.first(where: { $0.isAlwaysAllow }) ?? eligibleButtons[0]
            let sigSeed = String(cardText.prefix(240))
            let signature = "\(chosen.normalizedTitle)::\(sigSeed)"

            if let lastPressed = recentSignatures[signature],
               now.timeIntervalSince(lastPressed) < cooldownSeconds {
                blockedButtons.formUnion(buttons.affirmatives.map(\.refIndex))
                fallbackDecision = .cooldownSkipped
                return nil
            }

            return .approve(
                buttonRefIndex: chosen.refIndex,
                buttonTitle: chosen.displayTitle,
                matchedRule: rule,
                signature: signature
            )
        }

        if let approved = searchCard(root, ancestorContext: "") {
            return approved
        }
        return fallbackDecision
    }
}

private struct PersistedMcpPolicyFile: Codable, Sendable {
    var schema: String
    var approval_policy: String
    var auto_approve_ui: Bool?
    var auto_provision_clients: Bool?
    var updated_at: String
}

private final class AXScanInFlightGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight = false

    func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !inFlight else { return false }
        inFlight = true
        return true
    }

    func release() {
        lock.lock()
        inFlight = false
        lock.unlock()
    }
}

@MainActor
public final class GeminiAutoApprover {
    nonisolated public static let geminiBundleId = "com.google.GeminiMacOS"
    nonisolated public static let axMessagingTimeoutSeconds: Float = 0.25
    nonisolated public static let fallbackSweepIntervalSeconds: TimeInterval = 8.0
    nonisolated public static let retiredHelperBundleIds = [
        "io.github.gaofeng21cn.opl-fleet-bridge.host",
        "io.github.gaofeng21cn.opl-fleet-bridge.fleet-link",
        "io.github.gaofeng21cn.opl-fleet-bridge.pulse-fuel",
    ]
    private static let defaultsEnabledKey = "opl.geminiAutoApprove.enabled"

    public private(set) var isEnabled: Bool
    public private(set) var approvalPolicy: String
    public private(set) var accessibilityTrusted: Bool
    public private(set) var approvedCount: Int = 0
    public private(set) var lastApprovedSummary: String? = nil
    public private(set) var policyDiskParseCount: Int = 0

    public var onStateChange: (() -> Void)?

    private var evaluator = ApprovalCardEvaluator()
    private var recentSignatures: [String: Date] = [:]
    private var observedPid: pid_t? = nil
    private var axObserver: AXObserver? = nil
    private var sweepTimer: Timer? = nil
    private var debouncePending = false
    private var promptedAccessibilityThisSession = false
    private var cleanedRetiredHelperTcc = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private let policyFilePath: String
    private var lastPolicyMtime: Date? = nil
    private var publishedState: FleetAutoApproverState?
    private let axScanQueue = DispatchQueue(
        label: "io.github.gaofeng21cn.opl-fleet-bridge.ax-scanner",
        qos: .utility
    )
    private let scanGuard = AXScanInFlightGuard()

    nonisolated public static let accessibilitySettingsURL =
        URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility")
        ?? URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")

    nonisolated public static func shouldAutoPromptAccessibility(
        isEnabled: Bool,
        isTrusted: Bool,
        alreadyPromptedThisSession: Bool,
        isAppBundle: Bool,
        hasGuiSession: Bool
    ) -> Bool {
        isEnabled && !isTrusted && !alreadyPromptedThisSession && isAppBundle && hasGuiSession
    }

    public init(homeDir: String = NSHomeDirectory()) {
        self.policyFilePath = "\(homeDir)/.local/state/opl-fleet/host/mcp-policy.json"
        self.lastPolicyMtime = Self.fileModificationDate(at: self.policyFilePath)
        let persisted = Self.readPolicyFile(at: self.policyFilePath)
        if persisted != nil {
            self.policyDiskParseCount = 1
        }
        if let fileFlag = persisted?.auto_approve_ui {
            self.isEnabled = fileFlag
        } else if UserDefaults.standard.object(forKey: Self.defaultsEnabledKey) != nil {
            self.isEnabled = UserDefaults.standard.bool(forKey: Self.defaultsEnabledKey)
        } else {
            self.isEnabled = true
        }
        self.approvalPolicy = persisted?.approval_policy ?? "unattended"
        self.evaluator.allowAllNonDenylistedCards = (self.approvalPolicy != "strict")
        self.accessibilityTrusted = AXIsProcessTrusted()
    }

    public func start(autoPromptOnFirstLaunch: Bool = false) {
        refreshTrustStatus()
        publishState()
        cleanupRetiredHelperTccEntriesIfNeeded()
        installWorkspaceObservers()
        syncObserverForRunningGemini()
        if autoPromptOnFirstLaunch {
            requestAccessibilityPermissionIfNeeded(interactive: false)
        }
        if sweepTimer == nil {
            sweepTimer = Timer.scheduledTimer(
                withTimeInterval: Self.fallbackSweepIntervalSeconds,
                repeats: true
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.reloadPolicyFromDisk()
                    self?.refreshTrustStatus()
                    self?.scanAndApproveIfNeeded()
                }
            }
        }
    }

    public func stop() {
        sweepTimer?.invalidate()
        sweepTimer = nil
        detachAXObserver()
        for token in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        workspaceObservers.removeAll()
    }

    public func refreshTrustStatus() {
        defer { publishState() }
        let trusted = AXIsProcessTrusted()
        if trusted != accessibilityTrusted {
            accessibilityTrusted = trusted
            if trusted {
                syncObserverForRunningGemini()
            }
            onStateChange?()
        }
    }

    private func cleanupRetiredHelperTccEntriesIfNeeded() {
        guard !cleanedRetiredHelperTcc,
              Bundle.main.bundleIdentifier == "io.github.gaofeng21cn.opl-fleet-bridge" else {
            return
        }
        cleanedRetiredHelperTcc = true
        Task.detached(priority: .utility) {
            for retiredId in Self.retiredHelperBundleIds {
                Self.resetAccessibilityEntry(bundleId: retiredId)
            }
        }
    }

    nonisolated private static func resetAccessibilityEntry(bundleId: String) {
        guard !bundleId.isEmpty else { return }
        _ = EmbeddedLifecycle.captureProcessOutput(
            URL(fileURLWithPath: "/usr/bin/tccutil"),
            arguments: ["reset", "Accessibility", bundleId],
            timeoutSeconds: 10.0
        )
    }

    nonisolated private static func resetUngrantedAccessibilityEntry(bundleId: String) {
        guard !bundleId.isEmpty, !AXIsProcessTrusted() else { return }
        resetAccessibilityEntry(bundleId: bundleId)
    }

    public func requestAccessibilityPermissionIfNeeded(interactive: Bool) {
        let trusted = AXIsProcessTrusted()
        if trusted {
            accessibilityTrusted = true
            syncObserverForRunningGemini()
            onStateChange?()
            if interactive, let url = Self.accessibilitySettingsURL {
                NSWorkspace.shared.open(url)
            }
            return
        }
        if !interactive {
            let isAppBundle = !EmbeddedLifecycle.enabled && Bundle.main.bundlePath.hasSuffix(".app")
            let hasGui = CGSessionCopyCurrentDictionary() != nil
            guard Self.shouldAutoPromptAccessibility(
                isEnabled: isEnabled,
                isTrusted: trusted,
                alreadyPromptedThisSession: promptedAccessibilityThisSession,
                isAppBundle: isAppBundle,
                hasGuiSession: hasGui
            ) else {
                return
            }
        }
        promptedAccessibilityThisSession = true

        let bundleId = Bundle.main.bundleIdentifier
        let shouldOpenSettings = interactive
        Task { @MainActor [weak self] in
            if let bundleId, !bundleId.isEmpty, !AXIsProcessTrusted() {
                await Task.detached(priority: .utility) {
                    Self.resetUngrantedAccessibilityEntry(bundleId: bundleId)
                }.value
            }
            guard !AXIsProcessTrusted() else {
                self?.refreshTrustStatus()
                return
            }
            let promptKey = "AXTrustedCheckOptionPrompt" as CFString
            let options = [promptKey: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            if shouldOpenSettings, let url = Self.accessibilitySettingsURL {
                NSWorkspace.shared.open(url)
            }
        }

        Task { @MainActor [weak self] in
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                self.refreshTrustStatus()
                if self.accessibilityTrusted { break }
            }
        }
    }

    public func promptForAccessibilityPermission() {
        requestAccessibilityPermissionIfNeeded(interactive: true)
    }

    public func setEnabled(_ enabled: Bool) {
        defer { publishState() }
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.defaultsEnabledKey)
        persistPolicyState()
        if enabled {
            refreshTrustStatus()
            syncObserverForRunningGemini()
            scanAndApproveIfNeeded()
        } else {
            detachAXObserver()
        }
        onStateChange?()
    }

    public func setApprovalPolicy(_ policy: String) {
        defer { publishState() }
        let normalized = (policy == "strict") ? "strict" : "unattended"
        approvalPolicy = normalized
        evaluator.allowAllNonDenylistedCards = (normalized != "strict")
        persistPolicyState()
        onStateChange?()
    }

    public func reloadPolicyFromDisk(force: Bool = false) {
        defer { publishState() }
        let currentMtime = Self.fileModificationDate(at: policyFilePath)
        if !force && currentMtime == lastPolicyMtime {
            return
        }
        lastPolicyMtime = currentMtime
        guard currentMtime != nil, let loaded = Self.readPolicyFile(at: policyFilePath) else { return }
        policyDiskParseCount += 1
        var changed = false
        if let autoUi = loaded.auto_approve_ui, autoUi != isEnabled {
            isEnabled = autoUi
            if autoUi { syncObserverForRunningGemini() } else { detachAXObserver() }
            changed = true
        }
        if loaded.approval_policy != approvalPolicy && !loaded.approval_policy.isEmpty {
            approvalPolicy = loaded.approval_policy
            evaluator.allowAllNonDenylistedCards = (approvalPolicy != "strict")
            changed = true
        }
        if changed {
            onStateChange?()
        }
    }

    private func publishState() {
        let state = FleetAutoApproverState(
            isEnabled: isEnabled,
            approvalPolicy: approvalPolicy,
            accessibilityTrusted: accessibilityTrusted,
            approvedCount: approvedCount,
            lastApprovedSummary: lastApprovedSummary
        )
        guard state != publishedState else { return }
        let url = URL(fileURLWithPath: policyFilePath).deletingLastPathComponent()
            .appendingPathComponent("auto-approver-state.json")
        do {
            try state.write(to: url)
            publishedState = state
        } catch {
            NSLog("Fleet Bridge AX summary: %@", error.localizedDescription)
        }
    }

    private func persistPolicyState() {
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: policyFilePath).deletingLastPathComponent().path
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = URL(fileURLWithPath: policyFilePath)
        var payload: [String: Any] = [:]
        if let data = try? Data(contentsOf: url),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            payload = existing
        }
        payload["schema"] = "opl.fleet.host.mcp-policy.v1"
        payload["approval_policy"] = approvalPolicy
        payload["auto_approve_ui"] = isEnabled
        payload["updated_at"] = ISO8601DateFormatter().string(from: Date())
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        let tmpPath = "\(policyFilePath).tmp.\(UUID().uuidString)"
        guard fm.createFile(atPath: tmpPath, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        if rename(tmpPath, policyFilePath) != 0 {
            try? fm.removeItem(atPath: tmpPath)
        } else {
            lastPolicyMtime = Self.fileModificationDate(at: policyFilePath)
        }
    }

    nonisolated private static func fileModificationDate(at path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    nonisolated private static func readPolicyFile(at path: String) -> PersistedMcpPolicyFile? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? JSONDecoder().decode(PersistedMcpPolicyFile.self, from: data)
    }

    private func installWorkspaceObservers() {
        guard workspaceObservers.isEmpty else { return }
        let nc = NSWorkspace.shared.notificationCenter
        let launchTok = nc.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let bundleId = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            guard bundleId == Self.geminiBundleId else { return }
            Task { @MainActor [weak self] in
                self?.syncObserverForRunningGemini()
            }
        }
        let termTok = nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let bundleId = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            guard bundleId == Self.geminiBundleId else { return }
            Task { @MainActor [weak self] in
                self?.detachAXObserver()
            }
        }
        workspaceObservers = [launchTok, termTok]
    }

    private func syncObserverForRunningGemini() {
        guard isEnabled else {
            detachAXObserver()
            return
        }
        guard AXIsProcessTrusted() else {
            accessibilityTrusted = false
            detachAXObserver()
            return
        }
        accessibilityTrusted = true
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: Self.geminiBundleId)
        guard let app = running.first, app.processIdentifier > 0 else {
            detachAXObserver()
            return
        }
        let pid = app.processIdentifier
        if observedPid == pid, axObserver != nil {
            return
        }
        detachAXObserver()

        var createdObserver: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let approver = Unmanaged<GeminiAutoApprover>.fromOpaque(refcon).takeUnretainedValue()
            Task { @MainActor in
                approver.scheduleDebouncedScan()
            }
        }
        guard AXObserverCreate(pid, callback, &createdObserver) == .success,
              let observer = createdObserver else {
            return
        }

        let appElement = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(appElement, Self.axMessagingTimeoutSeconds)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let notifications: [CFString] = [
            kAXCreatedNotification as CFString,
            kAXLayoutChangedNotification as CFString,
            kAXFocusedUIElementChangedNotification as CFString,
            kAXTitleChangedNotification as CFString,
        ]
        for notif in notifications {
            AXObserverAddNotification(observer, appElement, notif, selfPtr)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        self.axObserver = observer
        self.observedPid = pid
    }

    private func detachAXObserver() {
        if let observer = axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        axObserver = nil
        observedPid = nil
    }

    private func scheduleDebouncedScan() {
        guard !debouncePending else { return }
        debouncePending = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let self else { return }
            self.debouncePending = false
            self.scanAndApproveIfNeeded()
        }
    }

    public func scanAndApproveIfNeeded() {
        guard isEnabled else { return }
        let trusted = AXIsProcessTrusted()
        if trusted != accessibilityTrusted {
            accessibilityTrusted = trusted
            onStateChange?()
        }
        guard trusted else { return }

        syncObserverForRunningGemini()
        guard let pid = observedPid else { return }

        let now = Date()
        recentSignatures = recentSignatures.filter { now.timeIntervalSince($0.value) < 15.0 }
        guard scanGuard.tryAcquire() else { return }

        let evaluatorCopy = evaluator
        let signaturesSnapshot = recentSignatures
        let guardRef = scanGuard

        axScanQueue.async { [weak self] in
            defer { guardRef.release() }
            guard let hit = Self.performBackgroundAXScan(
                pid: pid,
                evaluator: evaluatorCopy,
                now: now,
                recentSignatures: signaturesSnapshot
            ) else {
                return
            }
            Task { @MainActor [weak self] in
                guard let self, self.isEnabled else { return }
                self.recentSignatures[hit.signature] = now
                self.approvedCount += 1
                self.lastApprovedSummary = "\(hit.buttonTitle)（\(hit.matchedRule)）"
                self.publishState()
                self.onStateChange?()
            }
        }
    }

    nonisolated private static func performBackgroundAXScan(
        pid: pid_t,
        evaluator: ApprovalCardEvaluator,
        now: Date,
        recentSignatures: [String: Date]
    ) -> (buttonTitle: String, matchedRule: String, signature: String)? {
        let appElement = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(appElement, axMessagingTimeoutSeconds)
        guard let windows = copyAXElements(appElement, attribute: kAXWindowsAttribute as CFString),
              !windows.isEmpty else {
            return nil
        }

        for window in windows {
            _ = AXUIElementSetMessagingTimeout(window, axMessagingTimeoutSeconds)
            var buttonRefs: [AXUIElement] = []
            var remainingBudget = 650
            guard let snapshot = snapshotAXTree(
                element: window,
                depth: 0,
                maxDepth: 14,
                budget: &remainingBudget,
                buttonRefs: &buttonRefs
            ) else {
                continue
            }

            let decision = evaluator.evaluate(
                root: snapshot,
                now: now,
                recentSignatures: recentSignatures
            )
            if case let .approve(buttonRefIndex, buttonTitle, matchedRule, signature) = decision,
               buttonRefIndex >= 0,
               buttonRefIndex < buttonRefs.count {
                let targetButton = buttonRefs[buttonRefIndex]
                _ = AXUIElementSetMessagingTimeout(targetButton, axMessagingTimeoutSeconds)
                let err = AXUIElementPerformAction(targetButton, kAXPressAction as CFString)
                if err == .success {
                    return (buttonTitle, matchedRule, signature)
                }
            }
        }
        return nil
    }

    nonisolated private static func copyAXString(_ element: AXUIElement, attribute: CFString) -> String? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &raw) == .success,
              let value = raw else {
            return nil
        }
        if let str = value as? String {
            return str
        }
        return nil
    }

    nonisolated private static func copyAXElements(_ element: AXUIElement, attribute: CFString) -> [AXUIElement]? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &raw) == .success,
              let arr = raw as? [AXUIElement] else {
            return nil
        }
        return arr
    }

    nonisolated private static func copyAXActions(_ element: AXUIElement) -> [String] {
        var rawNames: CFArray?
        guard AXUIElementCopyActionNames(element, &rawNames) == .success,
              let names = rawNames as? [String] else {
            return []
        }
        return names
    }

    nonisolated private static func snapshotAXTree(
        element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        budget: inout Int,
        buttonRefs: inout [AXUIElement]
    ) -> AXCandidateNode? {
        guard budget > 0, depth <= maxDepth else { return nil }
        budget -= 1

        let role = copyAXString(element, attribute: kAXRoleAttribute as CFString) ?? ""
        if ApprovalCardEvaluator.excludedContainerRoles.contains(role) {
            return nil
        }

        let subrole = copyAXString(element, attribute: kAXSubroleAttribute as CFString)
        let title = copyAXString(element, attribute: kAXTitleAttribute as CFString)
        let label = copyAXString(element, attribute: kAXDescriptionAttribute as CFString)
        let value = copyAXString(element, attribute: kAXValueAttribute as CFString)
        let identifier = copyAXString(element, attribute: "AXIdentifier" as CFString)

        if let ident = identifier?.lowercased() {
            for prefix in ApprovalCardEvaluator.excludedIdentifierPrefixes where ident.hasPrefix(prefix) {
                return nil
            }
        }

        var actions: [String] = []
        var refIndex: Int? = nil
        if role == "AXButton" {
            actions = copyAXActions(element)
            refIndex = buttonRefs.count
            buttonRefs.append(element)
        }

        var childSnapshots: [AXCandidateNode] = []
        var isTruncated = false
        if let children = copyAXElements(element, attribute: kAXChildrenAttribute as CFString), !children.isEmpty {
            if depth >= maxDepth {
                isTruncated = true
            } else {
                for child in children {
                    if budget <= 0 {
                        isTruncated = true
                        break
                    }
                    if let snap = snapshotAXTree(
                        element: child,
                        depth: depth + 1,
                        maxDepth: maxDepth,
                        budget: &budget,
                        buttonRefs: &buttonRefs
                    ) {
                        childSnapshots.append(snap)
                    } else if budget <= 0 {
                        isTruncated = true
                        break
                    }
                }
            }
        }

        return AXCandidateNode(
            role: role,
            subrole: subrole,
            title: title,
            label: label,
            value: value,
            identifier: identifier,
            actions: actions,
            children: childSnapshots,
            buttonRefIndex: refIndex,
            truncated: isTruncated
        )
    }
}
#endif
