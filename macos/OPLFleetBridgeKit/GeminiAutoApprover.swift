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
        "AXOutline", "AXOutlineRow", "AXToolbar", "AXMenuBar", "AXMenuBarItem", "AXMenu", "AXMenuItem", "AXTabGroup",
    ]
    public static let excludedIdentifierPrefixes = ["message-action-", "composer-", "sidebar-", "toolbar-"]

    public static let alwaysAllowButtonLabels = [
        "allow always", "always allow", "always approve",
        "始终允许", "总是允许", "一律允许", "始終允許", "總是允許", "一律允許",
    ]
    public static let conversationAllowButtonLabels = [
        "allow for this chat", "allow in this chat", "always allow for this chat", "always allow in this chat",
        "allow for this conversation", "allow in this conversation", "allow all in this conversation",
        "always allow for this conversation", "always allow in this conversation",
        "allow for this thread", "allow for thread", "allow in this thread",
        "allow for this session", "allow in this session", "always allow for this session", "always allow in this session",
        "在本次对话中都允许", "在本次对话中允许", "在本次对话中均允许", "在本次对话中始终允许",
        "在此对话中允许", "在此对话中都允许", "在此对话中均允许", "在此对话中始终允许",
        "在这次对话中都允许", "在这次对话中允许", "在这个对话中都允许", "在这个对话中允许",
        "在本对话中都允许", "在本对话中允许", "本次对话中都允许", "本次对话中允许",
        "本次对话都允许", "本次对话允许", "本次对话均允许", "此对话中都允许", "此对话中允许",
        "此对话都允许", "此对话允许", "允许此对话使用", "本次会话允许", "本次会话都允许",
        "在本次会话中允许", "在本次会话中都允许", "在此会话中允许", "在此会话中都允许",
        "在本次對話中都允許", "在本次對話中允許", "在這個對話中允許", "在這個對話中都允許",
        "在此對話中允許", "在此對話中都允許", "在這次對話中允許", "在這次對話中都允許",
        "在本對話中允許", "在本對話中都允許", "本次對話都允許", "本次對話允許", "允許此對話使用", "本次工作階段允許",
    ]
    public static let singleAllowButtonLabels = [
        "allow", "allow once", "approve", "confirm", "run tool", "run command",
        "允许", "允许一次", "批准", "确认", "运行", "允許", "允許一次", "確認", "執行",
    ]
    public static let negativeButtonLabels = [
        "deny", "don't allow", "do not allow", "reject", "decline", "cancel", "block",
        "拒绝", "不允许", "取消", "阻止", "拒絕", "不允許",
    ]
    private static let conversationScopeTokens = [
        "this conversation", "this chat", "this thread", "this session",
        "本次对话", "此对话", "这次对话", "这个对话", "本对话", "本次会话", "此会话", "这次会话",
        "本次對話", "此對話", "這次對話", "這個對話", "本對話", "本次工作階段",
    ]

    public static let defaultHardDenylistKeywords = [
        "gmail:send_message", "gmail:reply", "gmail:forward", "mailx_outbox_send", "send_email",
        "terraform destroy", "drop database", "mkfs", "diskutil erase", "rm -rf /", "place_order", "confirm_payment",
    ]
    public static let defaultTrustedAllowKeywords = [
        "opl-", "opl_fleet", "agent runner", "remote compute", "desktop control", "cua-driver",
        "start_agent_job", "get_job_status", "get_job_output", "list_jobs", "cancel_job", "list_backends",
        "codex_list_threads", "codex_read_thread", "codex_steer_thread", "codex_interrupt_thread", "codex_manage_thread",
        "list_remote_hosts", "select_remote_host", "remote_host_power", "remote_exec",
        "remote_job_start", "remote_job_status", "remote_job_kill", "remote_job_list", "remote_repo_run",
        "remote_read_file", "remote_write_file", "execute_mcp", "client:execute_mcp", "client:run_command",
        "run_command", "write_to_file", "replace_file_content", "multi_replace_file_content", "view_file",
        "list_dir", "find_by_name", "grep_search", "browser_navigate", "browser_click", "browser_type",
        "browser_select", "browser_prepare", "get_window_state", "get_desktop_state", "list_apps", "list_windows",
        "mailx_accounts_list", "mailx_mail_search", "mailx_mail_read", "mailx_draft_create", "mailx_draft_update", "mailx_draft_list",
    ]

    public var hardDenylistKeywords = ApprovalCardEvaluator.defaultHardDenylistKeywords
    public var trustedAllowKeywords = ApprovalCardEvaluator.defaultTrustedAllowKeywords
    public var allowAllNonDenylistedCards = true
    public var cooldownSeconds: TimeInterval = 2.5

    public init() {}

    private enum ButtonPriority: Int, Comparable {
        case singleAllow = 0, conversationAllow = 1, alwaysAllow = 2
        static func < (lhs: ButtonPriority, rhs: ButtonPriority) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private struct ButtonHit {
        let refIndex: Int
        let displayTitle: String
        let normalizedTitle: String
        let priority: ButtonPriority
    }

    public static func normalizeButtonLabel(_ raw: String?) -> String { AXBridgeEngine.normalizeLabel(raw) }

    private static func isExcludedNode(_ node: AXCandidateNode) -> Bool {
        excludedContainerRoles.contains(node.role)
            || (node.identifier?.lowercased()).map { id in excludedIdentifierPrefixes.contains(where: id.hasPrefix) } == true
    }

    private static func asciiWords(in norm: String) -> Set<String> {
        Set(norm.split { ch in
            guard let s = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return true }
            return !(s.isASCII && ((0x30...0x39).contains(s.value) || (0x41...0x5A).contains(s.value) || (0x61...0x7A).contains(s.value) || s.value == 0x27))
        }.map(String.init))
    }

    private static func isNonActionableAllowText(_ norm: String) -> Bool {
        if ["?", "？", "。", "吗", "嗎", "已允许", "已允許", "已批准", "询问", "詢問"].contains(where: norm.contains) { return true }
        let words = asciiWords(in: norm)
        return words.contains("allowed") || words.contains("approved") || words.contains("ask")
    }

    private static func isNegativeLabel(_ norm: String) -> Bool {
        negativeButtonLabels.contains(where: { norm == $0 || norm.hasPrefix("\($0) ") })
            || ["不允许", "不允許", "don't allow", "do not allow", "never allow", "disallow"].contains(where: norm.contains)
    }

    private static func isConversationAllowLabel(_ norm: String) -> Bool {
        guard !isNonActionableAllowText(norm) else { return false }
        if conversationAllowButtonLabels.contains(where: { norm == $0 || norm.hasPrefix("\($0) ") }) { return true }
        guard conversationScopeTokens.contains(where: norm.contains) else { return false }
        if norm.contains("允许") || norm.contains("允許") { return true }
        let words = asciiWords(in: norm)
        return words.contains("allow") || words.contains("approve")
    }

    private static func classifyButton(_ node: AXCandidateNode) -> (affirmative: ButtonHit?, isNegative: Bool) {
        guard node.role == "AXButton",
              node.actions.isEmpty || node.actions.contains(kAXPressAction as String),
              !((node.identifier?.lowercased()).map { id in excludedIdentifierPrefixes.contains(where: id.hasPrefix) } == true) else {
            return (nil, false)
        }
        let display = AXBridgeEngine.primaryText(node.title, node.label, node.value)
        let norm = normalizeButtonLabel(display)
        guard !norm.isEmpty, norm.count <= 56 else { return (nil, false) }
        if isNegativeLabel(norm) { return (nil, true) }
        guard let idx = node.buttonRefIndex else { return (nil, false) }
        if isConversationAllowLabel(norm) {
            return (ButtonHit(refIndex: idx, displayTitle: display, normalizedTitle: norm, priority: .conversationAllow), false)
        }
        if !isNonActionableAllowText(norm) && alwaysAllowButtonLabels.contains(where: { norm == $0 || norm.hasPrefix("\($0) ") }) {
            return (ButtonHit(refIndex: idx, displayTitle: display, normalizedTitle: norm, priority: .alwaysAllow), false)
        }
        if singleAllowButtonLabels.contains(where: { norm == $0 }) {
            return (ButtonHit(refIndex: idx, displayTitle: display, normalizedTitle: norm, priority: .singleAllow), false)
        }
        return (nil, false)
    }

    private static func collectShallowButtons(in node: AXCandidateNode, maxButtonDepth: Int) -> (affirmatives: [ButtonHit], hasNegative: Bool) {
        guard !isExcludedNode(node) else { return ([], false) }
        var affirmatives: [ButtonHit] = [], hasNegative = false
        func walk(_ cur: AXCandidateNode, depth: Int) {
            guard !isExcludedNode(cur) else { return }
            let hit = classifyButton(cur)
            if let aff = hit.affirmative { affirmatives.append(aff) }
            if hit.isNegative { hasNegative = true }
            if depth < maxButtonDepth { for child in cur.children { walk(child, depth: depth + 1) } }
        }
        walk(node, depth: 0)
        return (affirmatives, hasNegative)
    }

    private static func collectContainerContextText(_ node: AXCandidateNode) -> (text: String, truncated: Bool) {
        var fragments: [String] = [], sawTruncation = false
        func gather(_ cur: AXCandidateNode) {
            guard !isExcludedNode(cur) else { return }
            if cur.truncated { sawTruncation = true }
            for raw in [cur.title, cur.label, cur.value, cur.identifier] {
                if let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty { fragments.append(trimmed) }
            }
            for child in cur.children { gather(child) }
        }
        gather(node)
        return (fragments.joined(separator: " | "), sawTruncation)
    }

    public func evaluate(root: AXCandidateNode, now: Date = Date(), recentSignatures: [String: Date] = [:]) -> ApprovalEvaluationDecision {
        var fallbackDecision: ApprovalEvaluationDecision = .noConfirmationCard
        var blockedButtons: Set<Int> = []
        func searchCard(_ node: AXCandidateNode, ancestorContext: String) -> ApprovalEvaluationDecision? {
            guard !Self.isExcludedNode(node) else { return nil }
            let localText = [node.title, node.label, node.value]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " ")
            let nextAncestor = [ancestorContext, localText].filter { !$0.isEmpty }.joined(separator: " | ")
            for child in node.children {
                if let hit = searchCard(child, ancestorContext: nextAncestor) { return hit }
            }
            let buttons = Self.collectShallowButtons(in: node, maxButtonDepth: 3)
            let eligible = buttons.affirmatives.filter { !blockedButtons.contains($0.refIndex) }
            guard !eligible.isEmpty, buttons.hasNegative else { return nil }
            let collected = Self.collectContainerContextText(node)
            let fullContext = "\(ancestorContext) | \(collected.text)".lowercased()
            if let denied = hardDenylistKeywords.first(where: { !$0.isEmpty && fullContext.contains($0.lowercased()) }) {
                blockedButtons.formUnion(buttons.affirmatives.map(\.refIndex))
                fallbackDecision = .blockedByDenylist(matchedKeyword: denied)
                return nil
            }
            if collected.truncated {
                blockedButtons.formUnion(buttons.affirmatives.map(\.refIndex))
                fallbackDecision = .blockedByTruncation
                return nil
            }
            let rule = trustedAllowKeywords.first(where: { !$0.isEmpty && fullContext.contains($0.lowercased()) })
                ?? (allowAllNonDenylistedCards ? "wildcard_non_denylisted" : nil)
            guard let rule else {
                if fallbackDecision == .noConfirmationCard { fallbackDecision = .notWhitelisted }
                return nil
            }
            let chosen = eligible.max(by: { $0.priority < $1.priority })!
            let signature = "\(chosen.normalizedTitle)::\(String(collected.text.prefix(240)))"
            if let lastPressed = recentSignatures[signature], now.timeIntervalSince(lastPressed) < cooldownSeconds {
                blockedButtons.formUnion(buttons.affirmatives.map(\.refIndex))
                fallbackDecision = .cooldownSkipped
                return nil
            }
            return .approve(buttonRefIndex: chosen.refIndex, buttonTitle: chosen.displayTitle, matchedRule: rule, signature: signature)
        }
        return searchCard(root, ancestorContext: "") ?? fallbackDecision
    }
}

private struct PersistedMcpPolicyFile: Codable, Sendable {
    var schema: String
    var approval_policy: String
    var auto_approve_ui: Bool?
    var auto_provision_clients: Bool?
    var updated_at: String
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
    public private(set) var approvedCount = 0
    public private(set) var lastApprovedSummary: String?
    public private(set) var policyDiskParseCount = 0
    public var onStateChange: (() -> Void)?

    private var evaluator = ApprovalCardEvaluator()
    private var recentSignatures: [String: Date] = [:]
    private var observedPid: pid_t?
    private var axObserver: AXObserver?
    private var sweepTimer: Timer?
    private var debouncePending = false
    private var promptedAccessibilityThisSession = false
    private var cleanedRetiredHelperTcc = false
    private var workspaceObservers: [NSObjectProtocol] = []
    private let policyFilePath: String
    private var lastPolicyMtime: Date?
    private var publishedState: FleetAutoApproverState?
    private let axScanQueue = DispatchQueue(label: "io.github.gaofeng21cn.opl-fleet-bridge.ax-scanner", qos: .utility)
    private let scanGuard = AXInFlightGuard()

    nonisolated public static let accessibilitySettingsURL =
        URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility")
        ?? URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")

    nonisolated public static func shouldAutoPromptAccessibility(
        isEnabled: Bool, isTrusted: Bool, alreadyPromptedThisSession: Bool, isAppBundle: Bool, hasGuiSession: Bool
    ) -> Bool {
        isEnabled && !isTrusted && !alreadyPromptedThisSession && isAppBundle && hasGuiSession
    }

    public init(homeDir: String = NSHomeDirectory()) {
        self.policyFilePath = "\(homeDir)/.local/state/opl-fleet/host/mcp-policy.json"
        self.lastPolicyMtime = Self.fileModificationDate(at: self.policyFilePath)
        let persisted = Self.readPolicyFile(at: self.policyFilePath)
        if persisted != nil { self.policyDiskParseCount = 1 }
        if let fileFlag = persisted?.auto_approve_ui { self.isEnabled = fileFlag }
        else if UserDefaults.standard.object(forKey: Self.defaultsEnabledKey) != nil { self.isEnabled = UserDefaults.standard.bool(forKey: Self.defaultsEnabledKey) }
        else { self.isEnabled = true }
        self.approvalPolicy = persisted?.approval_policy ?? "unattended"
        self.evaluator.allowAllNonDenylistedCards = (self.approvalPolicy != "strict")
        self.accessibilityTrusted = AXIsProcessTrusted()
    }

    public func start(autoPromptOnFirstLaunch: Bool = false) {
        refreshTrustStatus()
        publishState()
        if !cleanedRetiredHelperTcc, Bundle.main.bundleIdentifier == "io.github.gaofeng21cn.opl-fleet-bridge" {
            cleanedRetiredHelperTcc = true
            Task.detached(priority: .utility) {
                Self.retiredHelperBundleIds.forEach { Self.resetAccessibilityEntry(bundleId: $0) }
            }
        }
        installWorkspaceObservers()
        syncObserverForRunningGemini()
        if autoPromptOnFirstLaunch { requestAccessibilityPermissionIfNeeded(interactive: false) }
        if sweepTimer == nil {
            sweepTimer = Timer.scheduledTimer(withTimeInterval: Self.fallbackSweepIntervalSeconds, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.reloadPolicyFromDisk()
                    self?.refreshTrustStatus()
                    self?.scanAndApproveIfNeeded()
                }
            }
        }
    }

    public func stop() {
        sweepTimer?.invalidate(); sweepTimer = nil
        detachAXObserver()
        workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceObservers.removeAll()
    }

    public func refreshTrustStatus() {
        defer { publishState() }
        let trusted = AXIsProcessTrusted()
        guard trusted != accessibilityTrusted else { return }
        accessibilityTrusted = trusted
        if trusted { syncObserverForRunningGemini() }
        onStateChange?()
    }

    nonisolated private static func resetAccessibilityEntry(bundleId: String) {
        guard !bundleId.isEmpty else { return }
        _ = EmbeddedLifecycle.captureProcessOutput(URL(fileURLWithPath: "/usr/bin/tccutil"), arguments: ["reset", "Accessibility", bundleId], timeoutSeconds: 10.0)
    }

    public func requestAccessibilityPermissionIfNeeded(interactive: Bool) {
        let trusted = AXIsProcessTrusted()
        if trusted {
            accessibilityTrusted = true
            syncObserverForRunningGemini()
            onStateChange?()
            if interactive, let url = Self.accessibilitySettingsURL { NSWorkspace.shared.open(url) }
            return
        }
        if !interactive {
            let isAppBundle = !EmbeddedLifecycle.enabled && Bundle.main.bundlePath.hasSuffix(".app")
            guard Self.shouldAutoPromptAccessibility(isEnabled: isEnabled, isTrusted: trusted, alreadyPromptedThisSession: promptedAccessibilityThisSession, isAppBundle: isAppBundle, hasGuiSession: CGSessionCopyCurrentDictionary() != nil) else { return }
        }
        promptedAccessibilityThisSession = true
        let bundleId = Bundle.main.bundleIdentifier
        Task { @MainActor [weak self] in
            if let bundleId, !bundleId.isEmpty, !AXIsProcessTrusted() {
                await Task.detached(priority: .utility) { if !AXIsProcessTrusted() { Self.resetAccessibilityEntry(bundleId: bundleId) } }.value
            }
            guard !AXIsProcessTrusted() else { self?.refreshTrustStatus(); return }
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt" as CFString: true] as CFDictionary)
            if interactive, let url = Self.accessibilitySettingsURL { NSWorkspace.shared.open(url) }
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

    public func promptForAccessibilityPermission() { requestAccessibilityPermissionIfNeeded(interactive: true) }

    public func setEnabled(_ enabled: Bool) {
        defer { publishState() }
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.defaultsEnabledKey)
        persistPolicyState()
        if enabled { refreshTrustStatus(); syncObserverForRunningGemini(); scanAndApproveIfNeeded() } else { detachAXObserver() }
        onStateChange?()
    }

    public func setApprovalPolicy(_ policy: String) {
        defer { publishState() }
        approvalPolicy = (policy == "strict") ? "strict" : "unattended"
        evaluator.allowAllNonDenylistedCards = (approvalPolicy != "strict")
        persistPolicyState()
        onStateChange?()
    }

    public func reloadPolicyFromDisk(force: Bool = false) {
        defer { publishState() }
        let mtime = Self.fileModificationDate(at: policyFilePath)
        if !force && mtime == lastPolicyMtime { return }
        lastPolicyMtime = mtime
        guard mtime != nil, let loaded = Self.readPolicyFile(at: policyFilePath) else { return }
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
        if changed { onStateChange?() }
    }

    private func publishState() {
        let state = FleetAutoApproverState(
            isEnabled: isEnabled, approvalPolicy: approvalPolicy, accessibilityTrusted: accessibilityTrusted,
            approvedCount: approvedCount, lastApprovedSummary: lastApprovedSummary
        )
        guard state != publishedState else { return }
        let url = URL(fileURLWithPath: policyFilePath).deletingLastPathComponent().appendingPathComponent("auto-approver-state.json")
        do { try state.write(to: url); publishedState = state } catch { NSLog("Fleet Bridge AX summary: %@", error.localizedDescription) }
    }

    private func persistPolicyState() {
        let url = URL(fileURLWithPath: policyFilePath)
        var payload = (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        payload["schema"] = "opl.fleet.host.mcp-policy.v1"
        payload["approval_policy"] = approvalPolicy
        payload["auto_approve_ui"] = isEnabled
        payload["updated_at"] = ISO8601DateFormatter().string(from: Date())
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        if (try? AXBridgeEngine.writeAtomicFile(data, to: url, mode: 0o600)) != nil {
            lastPolicyMtime = Self.fileModificationDate(at: policyFilePath)
        }
    }

    nonisolated private static func fileModificationDate(at path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    nonisolated private static func readPolicyFile(at path: String) -> PersistedMcpPolicyFile? {
        (try? Data(contentsOf: URL(fileURLWithPath: path))).flatMap { try? JSONDecoder().decode(PersistedMcpPolicyFile.self, from: $0) }
    }

    private func installWorkspaceObservers() {
        guard workspaceObservers.isEmpty else { return }
        let nc = NSWorkspace.shared.notificationCenter
        let launch = nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == Self.geminiBundleId else { return }
            Task { @MainActor [weak self] in self?.syncObserverForRunningGemini() }
        }
        let term = nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == Self.geminiBundleId else { return }
            Task { @MainActor [weak self] in self?.detachAXObserver() }
        }
        workspaceObservers = [launch, term]
    }

    private func syncObserverForRunningGemini() {
        guard isEnabled else { detachAXObserver(); return }
        guard AXIsProcessTrusted() else { accessibilityTrusted = false; detachAXObserver(); return }
        accessibilityTrusted = true
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.geminiBundleId).first,
              app.processIdentifier > 0 else { detachAXObserver(); return }
        let pid = app.processIdentifier
        if observedPid == pid, axObserver != nil { return }
        detachAXObserver()
        var createdObserver: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let approver = Unmanaged<GeminiAutoApprover>.fromOpaque(refcon).takeUnretainedValue()
            Task { @MainActor in approver.scheduleDebouncedScan() }
        }
        guard AXObserverCreate(pid, callback, &createdObserver) == .success, let observer = createdObserver else { return }
        let appElement = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(appElement, Self.axMessagingTimeoutSeconds)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        for notif in [kAXCreatedNotification, kAXLayoutChangedNotification, kAXFocusedUIElementChangedNotification, kAXTitleChangedNotification] {
            AXObserverAddNotification(observer, appElement, notif as CFString, selfPtr)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        axObserver = observer
        observedPid = pid
    }

    private func detachAXObserver() {
        if let observer = axObserver { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode) }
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
        if trusted != accessibilityTrusted { accessibilityTrusted = trusted; onStateChange?() }
        guard trusted else { return }
        syncObserverForRunningGemini()
        guard let pid = observedPid else { return }
        let now = Date()
        recentSignatures = recentSignatures.filter { now.timeIntervalSince($0.value) < 15.0 }
        guard scanGuard.tryAcquire() else { return }
        let evalCopy = evaluator, sigSnapshot = recentSignatures, guardRef = scanGuard
        axScanQueue.async { [weak self] in
            defer { guardRef.release() }
            guard let hit = Self.performBackgroundAXScan(pid: pid, evaluator: evalCopy, now: now, recentSignatures: sigSnapshot) else { return }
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
        pid: pid_t, evaluator: ApprovalCardEvaluator, now: Date, recentSignatures: [String: Date]
    ) -> (buttonTitle: String, matchedRule: String, signature: String)? {
        let appElement = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(appElement, axMessagingTimeoutSeconds)
        guard let windows = AXBridgeEngine.copyElements(appElement, attribute: kAXWindowsAttribute as CFString) else { return nil }
        for window in windows {
            _ = AXUIElementSetMessagingTimeout(window, axMessagingTimeoutSeconds)
            var refs: [AXUIElement] = [], budget = 650
            guard let snapshot = snapshotAXTree(element: window, depth: 0, maxDepth: 14, budget: &budget, buttonRefs: &refs) else { continue }
            if case let .approve(idx, title, rule, sig) = evaluator.evaluate(root: snapshot, now: now, recentSignatures: recentSignatures),
               idx >= 0, idx < refs.count {
                _ = AXUIElementSetMessagingTimeout(refs[idx], axMessagingTimeoutSeconds)
                if AXUIElementPerformAction(refs[idx], kAXPressAction as CFString) == .success { return (title, rule, sig) }
            }
        }
        return nil
    }

    nonisolated private static func snapshotAXTree(
        element: AXUIElement, depth: Int, maxDepth: Int, budget: inout Int, buttonRefs: inout [AXUIElement]
    ) -> AXCandidateNode? {
        guard budget > 0, depth <= maxDepth else { return nil }
        budget -= 1
        guard let attrs = AXBridgeEngine.copyAttributes(element, includeValue: true, timeoutSeconds: axMessagingTimeoutSeconds),
              !ApprovalCardEvaluator.excludedContainerRoles.contains(attrs.role) else { return nil }
        if let ident = attrs.identifier?.lowercased(), ApprovalCardEvaluator.excludedIdentifierPrefixes.contains(where: ident.hasPrefix) {
            return nil
        }
        var actions: [String] = [], refIndex: Int?
        if attrs.role == "AXButton" {
            actions = AXBridgeEngine.copyActions(element)
            refIndex = buttonRefs.count
            buttonRefs.append(element)
        }
        var children: [AXCandidateNode] = [], truncated = false
        if !attrs.children.isEmpty {
            if depth >= maxDepth { truncated = true }
            else {
                for child in attrs.children {
                    if budget <= 0 { truncated = true; break }
                    if let snap = snapshotAXTree(element: child, depth: depth + 1, maxDepth: maxDepth, budget: &budget, buttonRefs: &buttonRefs) {
                        children.append(snap)
                    } else if budget <= 0 { truncated = true; break }
                }
            }
        }
        return AXCandidateNode(
            role: attrs.role, subrole: attrs.subrole, title: attrs.title, label: attrs.label, value: attrs.value,
            identifier: attrs.identifier, actions: actions, children: children, buttonRefIndex: refIndex, truncated: truncated
        )
    }
}
#endif
