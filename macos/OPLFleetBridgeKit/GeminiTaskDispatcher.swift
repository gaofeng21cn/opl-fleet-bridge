#if os(macOS)
import AppKit
import ApplicationServices
import CryptoKit
import Darwin
import Foundation

public struct GeminiAXNode: Sendable, Equatable {
    public let role: String
    public let subrole: String?
    public let title: String?
    public let label: String?
    public let value: String?
    public let identifier: String?
    public let enabled: Bool
    public let isSettable: Bool
    public let actions: [String]
    public let children: [GeminiAXNode]
    public let refIndex: Int?
    public let truncated: Bool

    public init(
        role: String,
        subrole: String? = nil,
        title: String? = nil,
        label: String? = nil,
        value: String? = nil,
        identifier: String? = nil,
        enabled: Bool = true,
        isSettable: Bool = false,
        actions: [String] = [],
        children: [GeminiAXNode] = [],
        refIndex: Int? = nil,
        truncated: Bool = false
    ) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.label = label
        self.value = value
        self.identifier = identifier
        self.enabled = enabled
        self.isSettable = isSettable
        self.actions = actions
        self.children = children
        self.refIndex = refIndex
        self.truncated = truncated
    }
}

public struct GeminiComposerMatch: Sendable, Equatable {
    public let refIndex: Int
    public let role: String
    public let identifier: String?
    public let valueLength: Int
    public let isEmpty: Bool
    public let isSettable: Bool
    public let score: Int

    public init(refIndex: Int, role: String, identifier: String?, valueLength: Int, isEmpty: Bool, isSettable: Bool, score: Int) {
        self.refIndex = refIndex
        self.role = role
        self.identifier = identifier
        self.valueLength = valueLength
        self.isEmpty = isEmpty
        self.isSettable = isSettable
        self.score = score
    }
}

public struct GeminiButtonMatch: Sendable, Equatable {
    public let refIndex: Int
    public let identifier: String?
    public let title: String
    public let enabled: Bool
    public let actions: [String]
    public let score: Int

    public init(refIndex: Int, identifier: String?, title: String, enabled: Bool, actions: [String], score: Int) {
        self.refIndex = refIndex
        self.identifier = identifier
        self.title = title
        self.enabled = enabled
        self.actions = actions
        self.score = score
    }
}

public struct GeminiWindowEvaluation: Sendable, Equatable {
    public let composer: GeminiComposerMatch?
    public let sendButton: GeminiButtonMatch?
    public let stopButton: GeminiButtonMatch?
    public let newChatButton: GeminiButtonMatch?
    public let modelButton: GeminiButtonMatch?
    public let taskModeToggle: GeminiButtonMatch?
    public let isAntigravityTab: Bool
    public let modelLabel: String?
    public let isGenerating: Bool
    public let recentTextTail: String
    public let truncated: Bool

    public init(
        composer: GeminiComposerMatch?,
        sendButton: GeminiButtonMatch?,
        stopButton: GeminiButtonMatch?,
        newChatButton: GeminiButtonMatch?,
        modelButton: GeminiButtonMatch? = nil,
        taskModeToggle: GeminiButtonMatch? = nil,
        isAntigravityTab: Bool = false,
        modelLabel: String?,
        isGenerating: Bool,
        recentTextTail: String,
        truncated: Bool
    ) {
        self.composer = composer
        self.sendButton = sendButton
        self.stopButton = stopButton
        self.newChatButton = newChatButton
        self.modelButton = modelButton
        self.taskModeToggle = taskModeToggle
        self.isAntigravityTab = isAntigravityTab
        self.modelLabel = modelLabel
        self.isGenerating = isGenerating
        self.recentTextTail = recentTextTail
        self.truncated = truncated
    }
}

public struct GeminiWindowSnapshot: Codable, Sendable, Equatable {
    public let window_index: Int
    public let window_title: String
    public let composer_found: Bool
    public let composer_role: String?
    public let composer_identifier: String?
    public let composer_empty: Bool
    public let composer_value_length: Int
    public let composer_settable: Bool
    public let send_button_found: Bool
    public let send_button_identifier: String?
    public let send_button_title: String?
    public let send_button_enabled: Bool
    public let stop_button_found: Bool
    public let stop_button_title: String?
    public let new_chat_button_found: Bool
    public let new_chat_button_title: String?
    public let model_button_found: Bool
    public let task_mode_detected: Bool
    public let is_antigravity_tab: Bool
    public let model_label: String?
    public let is_generating: Bool
    public let recent_text_tail: String
    public let truncated: Bool
}

public enum GeminiComposerEvaluator {
    public static let maxRecentTextTailChars = 2000

    private static let sidebarFilterTokens = ["search", "filter", "sidebar-", "find", "搜索", "筛选", "搜尋"]
    private static let sendIdTokens = ["composer-send", "send-button", "send_button", "submit-button", "submit_button", "send", "submit"]
    private static let sendLabels = ["send", "send message", "send prompt", "submit", "发送", "发送消息", "发送提示", "提交", "傳送", "送出"]
    private static let stopIdTokens = ["composer-stop", "stop-button", "stop_button", "stop-generating", "cancel-generation", "stop"]
    private static let stopLabels = ["stop", "stop generating", "stop response", "cancel generation", "停止", "停止生成", "停止回答", "中止"]
    private static let newChatIdTokens = ["new-chat", "new_chat", "new-conversation", "new_conversation", "compose-new", "newchat"]
    private static let newChatLabels = ["new chat", "new conversation", "start new chat", "发起新对话", "新建对话", "新对话", "新聊天", "開啟新對話", "新對話"]
    private static let taskModeLabels = ["task", "tasks", "任务", "任务模式", "任務"]
    private static let modelKeywords = ["carbon", "neon", "hydrogen", "helium", "flash", "pro", "ultra", "thinking", "fast", "gemini", "reasoning"]

    private static func norm(_ raw: String?) -> String { AXBridgeEngine.normalizeLabel(raw) }
    private static func primaryText(_ node: GeminiAXNode) -> String { AXBridgeEngine.primaryText(node.title, node.label, node.value) }

    private static func isExcludedComposerField(_ node: GeminiAXNode, ancestorIds: [String]) -> Bool {
        let ident = (node.identifier ?? "").lowercased()
        let desc = "\(norm(node.label)) \(norm(node.title))"
        if ident.hasPrefix("composer-") { return false }
        if node.subrole == "AXSearchField" || ancestorIds.contains(where: { $0.hasPrefix("sidebar-") || $0.contains("search") }) {
            return true
        }
        return sidebarFilterTokens.contains { tok in
            ident.contains(tok) || (desc.contains(tok) && !["ask", "prompt", "message", "提问", "输入"].contains(where: desc.contains))
        }
    }

    private static func scoreComposer(_ node: GeminiAXNode, ancestorIds: [String]) -> Int? {
        guard (node.role == "AXTextArea" || node.role == "AXTextField"), !isExcludedComposerField(node, ancestorIds: ancestorIds) else {
            return nil
        }
        let ident = (node.identifier ?? "").lowercased()
        let desc = "\(norm(node.label)) \(norm(node.title))"
        var score = (node.role == "AXTextArea" ? 40 : 10) + (node.isSettable ? 20 : 0)
        if ident.hasPrefix("composer-") { score += 100 }
        if ancestorIds.contains(where: { $0.hasPrefix("composer-") }) { score += 50 }
        if ["ask", "prompt", "message", "gemini", "提问", "输入", "问"].contains(where: desc.contains) { score += 15 }
        if ["input", "prompt", "editor", "text"].contains(where: ident.contains) { score += 10 }
        return score
    }

    private static func scoreActionButton(
        _ node: GeminiAXNode,
        ancestorIds: [String],
        strongId: String,
        idTokens: [String],
        labels: [String],
        strongIdScore: Int,
        idScore: Int,
        exactLabelScore: Int,
        partialLabelScore: Int,
        composerBonus: Int,
        guardBlock: (String, String, String) -> Bool
    ) -> Int? {
        guard node.role == "AXButton" else { return nil }
        let ident = (node.identifier ?? "").lowercased()
        let title = norm(node.title)
        let label = norm(node.label)
        if guardBlock(ident, title, label) { return nil }
        var score = 0
        if ident.contains(strongId) { score += strongIdScore }
        else if idTokens.contains(where: ident.contains) { score += idScore }
        if labels.contains(where: { title == $0 || label == $0 }) { score += exactLabelScore }
        else if labels.contains(where: { title.contains($0) || label.contains($0) }) { score += partialLabelScore }
        guard score > 0 else { return nil }
        if composerBonus > 0 && ancestorIds.contains(where: { $0.hasPrefix("composer-") }) { score += composerBonus }
        return score
    }

    private static func scoreSendButton(_ node: GeminiAXNode, ancestorIds: [String]) -> Int? {
        scoreActionButton(
            node, ancestorIds: ancestorIds,
            strongId: "composer-send", idTokens: sendIdTokens, labels: sendLabels,
            strongIdScore: 120, idScore: 80, exactLabelScore: 70, partialLabelScore: 35, composerBonus: 25
        ) { ident, title, label in
            ["stop", "cancel", "voice", "mic"].contains(where: ident.contains)
                || ["feedback", "反馈"].contains(where: { title.contains($0) || label.contains($0) })
        }
    }

    private static func scoreStopButton(_ node: GeminiAXNode, ancestorIds: [String]) -> Int? {
        scoreActionButton(
            node, ancestorIds: ancestorIds,
            strongId: "composer-stop", idTokens: stopIdTokens, labels: stopLabels,
            strongIdScore: 120, idScore: 75, exactLabelScore: 70, partialLabelScore: 35, composerBonus: 25
        ) { ident, title, label in
            let blockedId = ["message-action-", "sidebar-", "model_selector", "model-selector", "tab_stop"].contains(where: ident.contains)
            let blockedLabel = ["选择模型", "select model"].contains(where: { title.contains($0) || label.contains($0) })
            let modalCancel = ident.contains("cancel") && !ancestorIds.contains(where: { $0.hasPrefix("composer-") })
            return blockedId || blockedLabel || modalCancel
        }
    }

    private static func scoreNewChatButton(_ node: GeminiAXNode) -> Int? {
        scoreActionButton(
            node, ancestorIds: [],
            strongId: "new-chat", idTokens: newChatIdTokens, labels: newChatLabels,
            strongIdScore: 90, idScore: 90, exactLabelScore: 80, partialLabelScore: 40, composerBonus: 0
        ) { _, _, _ in false }
    }

    private static func detectModelLabel(_ node: GeminiAXNode, ancestorIds: [String]) -> String? {
        guard ["AXButton", "AXPopUpButton", "AXMenuButton"].contains(node.role) else { return nil }
        let ident = (node.identifier ?? "").lowercased()
        let raw = primaryText(node)
        let normalized = norm(raw)
        guard !normalized.isEmpty, normalized.count <= 48 else { return nil }
        if ident.contains("model") || ident == "tab_stop_model_selector" { return raw }
        let inBar = ancestorIds.contains { $0.hasPrefix("composer-") || $0.hasPrefix("toolbar-") }
        if inBar && modelKeywords.contains(where: normalized.contains)
            && !["ask ", "new ", "settings"].contains(where: normalized.contains) {
            return raw
        }
        return ["carbon", "neon", "hydrogen", "helium"].contains(where: normalized.contains) ? raw : nil
    }

    private static func scoreTaskModeButton(_ node: GeminiAXNode, ancestorIds: [String]) -> Int? {
        guard ["AXButton", "AXRadioButton", "AXCheckBox", "AXPopUpButton"].contains(node.role) else { return nil }
        let ident = (node.identifier ?? "").lowercased()
        let title = norm(node.title)
        let label = norm(node.label)
        if ident.contains("sidebar-") || ident.contains("scheduled") || title.contains("定时") || label.contains("定时") { return nil }
        var score = 0
        if ["task-mode", "task_mode", "mode-task"].contains(where: ident.contains) { score += 100 }
        if taskModeLabels.contains(where: { title == $0 || label == $0 }) { score += 80 }
        else if taskModeLabels.contains(where: { title.contains($0) || label.contains($0) })
            && ancestorIds.contains(where: { $0.hasPrefix("composer-") || $0.hasPrefix("toolbar-") }) {
            score += 45
        }
        return score > 0 ? score : nil
    }

    private static func isAntigravityModeMarker(_ node: GeminiAXNode) -> Bool {
        let ident = (node.identifier ?? "").lowercased()
        if ident.contains("antigravity-workspace") || ident.contains("antigravity_active") { return true }
        guard ["AXRadioButton", "AXTabGroup", "AXCheckBox"].contains(node.role) else { return false }
        let selected = ["1", "true", "selected"].contains(norm(node.value))
        return selected && [ident, norm(node.title), norm(node.label)].contains { $0.contains("antigravity") }
    }

    public static func evaluate(root: GeminiAXNode) -> GeminiWindowEvaluation {
        var bestComposer: GeminiComposerMatch?
        var bestSend: GeminiButtonMatch?
        var bestStop: GeminiButtonMatch?
        var bestNewChat: GeminiButtonMatch?
        var bestModelButton: GeminiButtonMatch?
        var bestTaskMode: GeminiButtonMatch?
        var isAntigravityTab = false
        var modelLabel: String?
        var sawTruncation = false
        var transcriptFragments: [String] = []

        func updateBest(_ slot: inout GeminiButtonMatch?, _ node: GeminiAXNode, idx: Int, score: Int?, title: String? = nil) {
            guard let score, slot == nil || score > slot!.score else { return }
            slot = GeminiButtonMatch(refIndex: idx, identifier: node.identifier, title: title ?? primaryText(node), enabled: node.enabled, actions: node.actions, score: score)
        }

        func walk(_ node: GeminiAXNode, ancestorIds: [String]) {
            if node.truncated { sawTruncation = true }
            if isAntigravityModeMarker(node) { isAntigravityTab = true }
            let nextAncestors = (node.identifier?.lowercased()).flatMap { $0.isEmpty ? nil : ancestorIds + [$0] } ?? ancestorIds

            if let idx = node.refIndex {
                if let score = scoreComposer(node, ancestorIds: ancestorIds), bestComposer == nil || score > bestComposer!.score {
                    let val = node.value ?? ""
                    bestComposer = GeminiComposerMatch(
                        refIndex: idx, role: node.role, identifier: node.identifier, valueLength: val.count,
                        isEmpty: val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, isSettable: node.isSettable, score: score
                    )
                }
                updateBest(&bestSend, node, idx: idx, score: scoreSendButton(node, ancestorIds: ancestorIds))
                updateBest(&bestStop, node, idx: idx, score: scoreStopButton(node, ancestorIds: ancestorIds))
                updateBest(&bestNewChat, node, idx: idx, score: scoreNewChatButton(node))
                updateBest(&bestTaskMode, node, idx: idx, score: scoreTaskModeButton(node, ancestorIds: ancestorIds))
            }

            if modelLabel == nil, let detected = detectModelLabel(node, ancestorIds: ancestorIds) {
                modelLabel = detected
                if let idx = node.refIndex {
                    bestModelButton = GeminiButtonMatch(refIndex: idx, identifier: node.identifier, title: detected, enabled: node.enabled, actions: node.actions, score: 100)
                }
            }

            if node.role == "AXStaticText", !ancestorIds.contains(where: { $0.hasPrefix("sidebar-") || $0.hasPrefix("composer-") || $0.hasPrefix("toolbar-") }) {
                let text = (node.value ?? node.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { transcriptFragments.append(text) }
            }
            for child in node.children { walk(child, ancestorIds: nextAncestors) }
        }

        walk(root, ancestorIds: [])
        let joined = transcriptFragments.joined(separator: "\n")
        return GeminiWindowEvaluation(
            composer: bestComposer, sendButton: bestSend, stopButton: bestStop, newChatButton: bestNewChat,
            modelButton: bestModelButton, taskModeToggle: bestTaskMode, isAntigravityTab: isAntigravityTab,
            modelLabel: modelLabel, isGenerating: bestStop != nil,
            recentTextTail: joined.count > maxRecentTextTailChars ? String(joined.suffix(maxRecentTextTailChars)) : joined,
            truncated: sawTruncation
        )
    }
}

public enum GeminiTaskDispatcherIPC {
    public static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8), bb = Array(b.utf8)
        guard ab.count == bb.count, !ab.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    public static func writeDataAtomically(_ data: Data, to targetURL: URL, mode: mode_t = 0o600) throws {
        try AXBridgeEngine.writeAtomicFile(data, to: targetURL, mode: mode)
    }

    public static func recoverOrphanedInflight(
        reqDir: URL,
        resDir: URL,
        isPidAlive: (Int32) -> Bool = { $0 > 0 && (Darwin.kill($0, 0) == 0 || errno == EPERM) }
    ) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: reqDir, includingPropertiesForKeys: nil) else { return }
        for url in entries {
            let name = url.lastPathComponent
            guard let range = name.range(of: ".json.inflight.") else { continue }
            let origName = String(name[..<range.lowerBound]) + ".json"
            let ownerPid = Int32(String(name[range.upperBound...]).split(separator: ".").first.map(String.init) ?? "") ?? -1
            if ownerPid > 0 && isPidAlive(ownerPid) { continue }
            if fm.fileExists(atPath: resDir.appendingPathComponent(origName).path) {
                try? fm.removeItem(at: url)
            } else {
                _ = Darwin.rename(url.path, reqDir.appendingPathComponent(origName).path)
            }
        }
    }

    public static func claimNextRequest(at url: URL, myPid: Int32 = getpid()) -> (inflightURL: URL, originalName: String, data: Data)? {
        let name = url.lastPathComponent
        guard name.hasSuffix(".json"), !name.hasPrefix(".") else { return nil }
        let inflightURL = url.deletingLastPathComponent().appendingPathComponent("\(name).inflight.\(myPid)")
        guard Darwin.rename(url.path, inflightURL.path) == 0 else { return nil }
        guard let data = try? Data(contentsOf: inflightURL) else {
            try? FileManager.default.removeItem(at: inflightURL)
            return nil
        }
        return (inflightURL, name, data)
    }

    public static func readValidToken(stateRoot: String, homeDir: String) -> String? {
        for candidate in [
            URL(fileURLWithPath: stateRoot).appendingPathComponent("daemon.token"),
            URL(fileURLWithPath: homeDir).appendingPathComponent(".local/state/opl-fleet/host/daemon.token"),
        ] {
            if let text = try? String(contentsOf: candidate, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.count >= 32 { return trimmed }
            }
        }
        return nil
    }
}

private struct DispatcherRequest: Decodable {
    let id: String?
    let token: String?
    let action: String
    let prompt: String?
    let window_title_contains: String?
    let window_index: Int?
    let new_chat: Bool?
    let require_idle: Bool?
    let include_controls: Bool?
    let model: String?
    let require_task_mode: Bool?
}

private struct DispatcherResponse: Encodable, Error {
    let id: String?
    let ok: Bool
    let error: String?
    let result: [String: AnyCodableValue]?
}

public enum AnyCodableValue: Encodable, Sendable, Equatable {
    case string(String), int(Int), double(Double), bool(Bool), null
    case array([AnyCodableValue]), object([String: AnyCodableValue])

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
}

private struct GeminiDispatcherStateFile: Codable {
    let schema: String
    let is_running: Bool
    let accessibility_trusted: Bool
    let ipc_dir: String
    let updated_at: String
}

@MainActor
public final class GeminiTaskDispatcher {
    nonisolated public static let geminiBundleId = "com.google.GeminiMacOS"
    nonisolated public static let axMessagingTimeoutSeconds: Float = 0.25
    nonisolated public static let maxDepth = 18
    nonisolated public static let maxBudget = 1400
    nonisolated public static let fallbackPollIntervalSeconds: TimeInterval = 2.0

    private let stateRoot: String
    private let homeDir: String
    private let ipcDir: URL
    private let reqDir: URL
    private let resDir: URL
    private let socketPath: String
    private let dispatcherStateURL: URL
    private var udsServer: AXUnixSocketServer?
    private var dirFd: Int32 = -1
    private var watchSource: DispatchSourceFileSystemObject?
    private var pollTimer: Timer?
    private var running = false
    private let scanGuard = AXInFlightGuard()
    private let workQueue = DispatchQueue(label: "io.github.gaofeng21cn.opl-fleet-bridge.gemini-dispatcher", qos: .userInitiated)

    public var isRunning: Bool { running }

    public init(
        stateRoot: String = ProcessInfo.processInfo.environment["OPL_BRIDGE_STATE_DIR"] ?? "/tmp/opl-gemini-companion",
        homeDir: String = NSHomeDirectory()
    ) {
        self.stateRoot = stateRoot
        self.homeDir = homeDir
        self.ipcDir = URL(fileURLWithPath: stateRoot).appendingPathComponent("gemini-ax-ipc", isDirectory: true)
        self.reqDir = ipcDir.appendingPathComponent("req", isDirectory: true)
        self.resDir = ipcDir.appendingPathComponent("res", isDirectory: true)
        self.socketPath = URL(fileURLWithPath: stateRoot).appendingPathComponent("gemini-ax.sock").path
        self.dispatcherStateURL = URL(fileURLWithPath: homeDir)
            .appendingPathComponent(".local/state/opl-fleet/host/gemini-dispatcher-state.json")
    }

    public func start() {
        guard !running else { return }
        running = true
        ensureDirectories()
        GeminiTaskDispatcherIPC.recoverOrphanedInflight(reqDir: reqDir, resDir: resDir)
        publishState(isRunning: true)

        let stateRootCopy = stateRoot, homeDirCopy = homeDir
        let server = AXUnixSocketServer(socketPath: socketPath) { reqData in
            let response = Self.processRequestData(reqData, stateRoot: stateRootCopy, homeDir: homeDirCopy)
            return (try? JSONEncoder().encode(response)) ?? Data("{\"ok\":false,\"error\":\"encode_failed\"}".utf8)
        }
        let udsReady = server.start()
        if udsReady { udsServer = server }
        installWatcher()
        if !udsReady && watchSource == nil && pollTimer == nil {
            pollTimer = Timer.scheduledTimer(withTimeInterval: Self.fallbackPollIntervalSeconds, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in self?.drainPendingRequests() }
            }
        }
        drainPendingRequests()
    }

    public func stop() {
        guard running else { return }
        running = false
        pollTimer?.invalidate(); pollTimer = nil
        udsServer?.stop(); udsServer = nil
        watchSource?.cancel(); watchSource = nil
        if dirFd >= 0 { Darwin.close(dirFd); dirFd = -1 }
        publishState(isRunning: false)
    }

    private func ensureDirectories() {
        let fm = FileManager.default
        for dir in [URL(fileURLWithPath: stateRoot, isDirectory: true), ipcDir, reqDir, resDir] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            _ = Darwin.chmod(dir.path, 0o700)
        }
    }

    private func publishState(isRunning: Bool) {
        let payload = GeminiDispatcherStateFile(
            schema: "opl.fleet.host.gemini-dispatcher.v1",
            is_running: isRunning,
            accessibility_trusted: AXIsProcessTrusted(),
            ipc_dir: ipcDir.path,
            updated_at: ISO8601DateFormatter().string(from: Date())
        )
        if let data = try? JSONEncoder().encode(payload) {
            try? AXBridgeEngine.writeAtomicFile(data, to: dispatcherStateURL, mode: 0o600)
        }
    }

    private func installWatcher() {
        let fd = Darwin.open(reqDir.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        dirFd = fd
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .extend], queue: .main)
        source.setEventHandler { [weak self] in self?.drainPendingRequests() }
        watchSource = source
        source.resume()
    }

    private func drainPendingRequests() {
        guard running else { return }
        guard let entries = try? FileManager.default.contentsOfDirectory(at: reqDir, includingPropertiesForKeys: nil) else {
            ensureDirectories(); return
        }
        guard let targetURL = entries
            .filter({ $0.lastPathComponent.hasSuffix(".json") && !$0.lastPathComponent.hasPrefix(".") })
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).first,
              scanGuard.tryAcquire() else { return }
        guard let claim = GeminiTaskDispatcherIPC.claimNextRequest(at: targetURL) else {
            scanGuard.release(); return
        }
        let stateRootCopy = stateRoot, homeDirCopy = homeDir
        let resURL = resDir.appendingPathComponent(claim.originalName)
        let inflightURL = claim.inflightURL, guardRef = scanGuard
        workQueue.async { [weak self] in
            defer { guardRef.release() }
            let response = Self.processRequestData(claim.data, stateRoot: stateRootCopy, homeDir: homeDirCopy)
            if let encoded = try? JSONEncoder().encode(response) {
                try? AXBridgeEngine.writeAtomicFile(encoded, to: resURL, mode: 0o600)
            }
            try? FileManager.default.removeItem(at: inflightURL)
            Task { @MainActor [weak self] in self?.drainPendingRequests() }
        }
    }

    nonisolated private static func processRequestData(_ data: Data, stateRoot: String, homeDir: String) -> DispatcherResponse {
        guard let req = try? JSONDecoder().decode(DispatcherRequest.self, from: data) else {
            return DispatcherResponse(id: nil, ok: false, error: "invalid_json", result: nil)
        }
        guard let expectedToken = GeminiTaskDispatcherIPC.readValidToken(stateRoot: stateRoot, homeDir: homeDir),
              let provided = req.token, GeminiTaskDispatcherIPC.constantTimeEqual(provided, expectedToken) else {
            return DispatcherResponse(id: req.id, ok: false, error: "unauthorized", result: nil)
        }
        switch req.action {
        case "inspect": return handleInspect(id: req.id, includeControls: req.include_controls == true)
        case "check_idle": return handleCheckIdle(id: req.id, req: req)
        case "interrupt": return handleInterrupt(id: req.id, req: req)
        case "dispatch_prompt": return handleDispatchPrompt(id: req.id, req: req)
        default: return DispatcherResponse(id: req.id, ok: false, error: "unknown_action:\(req.action)", result: nil)
        }
    }

    private struct CapturedWindow {
        let index: Int
        let title: String
        let element: AXUIElement
        let appElement: AXUIElement
        let tree: GeminiAXNode
        let refs: [AXUIElement]
        let eval: GeminiWindowEvaluation
    }

    nonisolated private static func singleWindowSnapshot(_ win: AXUIElement, appElement: AXUIElement, index: Int) -> CapturedWindow? {
        _ = AXUIElementSetMessagingTimeout(win, axMessagingTimeoutSeconds)
        let title = AXBridgeEngine.copyString(win, attribute: kAXTitleAttribute as CFString) ?? ""
        var refs: [AXUIElement] = [], budget = maxBudget
        guard let tree = snapshotTree(win, depth: 0, maxDepth: maxDepth, budget: &budget, refs: &refs) else { return nil }
        return CapturedWindow(index: index, title: title, element: win, appElement: appElement, tree: tree, refs: refs, eval: GeminiComposerEvaluator.evaluate(root: tree))
    }

    nonisolated private static func snapshotRunningGeminiWindows() -> (trusted: Bool, running: Bool, pid: pid_t?, windows: [CapturedWindow]) {
        guard AXIsProcessTrusted() else { return (false, false, nil, []) }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: geminiBundleId).first, app.processIdentifier > 0 else {
            return (true, false, nil, [])
        }
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(appElement, axMessagingTimeoutSeconds)
        guard let axWindows = AXBridgeEngine.copyElements(appElement, attribute: kAXWindowsAttribute as CFString) else {
            return (true, true, pid, [])
        }
        let captured = axWindows.enumerated().compactMap { singleWindowSnapshot($0.element, appElement: appElement, index: $0.offset) }
        return (true, true, pid, captured)
    }

    nonisolated private static func collectControlsSummary(_ root: GeminiAXNode, maxCount: Int = 60) -> [AnyCodableValue] {
        let wantedRoles: Set<String> = ["AXButton", "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioButton", "AXTextArea", "AXTextField"]
        var out: [AnyCodableValue] = []
        func walk(_ node: GeminiAXNode) {
            if out.count >= maxCount { return }
            if wantedRoles.contains(node.role),
               !(node.identifier ?? "").isEmpty || !(node.title ?? "").isEmpty || !(node.label ?? "").isEmpty
               || node.role == "AXTextArea" || node.role == "AXTextField" {
                out.append(.object([
                    "role": .string(node.role),
                    "identifier": node.identifier.map(AnyCodableValue.string) ?? .null,
                    "title": node.title.map { .string(String($0.prefix(64))) } ?? .null,
                    "label": node.label.map { .string(String($0.prefix(64))) } ?? .null,
                    "value_len": .int(node.value?.count ?? 0),
                    "enabled": .bool(node.enabled),
                    "settable": .bool(node.isSettable),
                    "actions": .array(node.actions.map(AnyCodableValue.string)),
                ]))
            }
            for child in node.children where out.count < maxCount { walk(child) }
        }
        walk(root)
        return out
    }

    nonisolated private static func toSnapshot(_ w: CapturedWindow, includeControls: Bool = false) -> [String: AnyCodableValue] {
        var obj: [String: AnyCodableValue] = [
            "window_index": .int(w.index),
            "window_title": .string(w.title),
            "composer_found": .bool(w.eval.composer != nil),
            "composer_role": w.eval.composer.map { .string($0.role) } ?? .null,
            "composer_identifier": w.eval.composer?.identifier.map(AnyCodableValue.string) ?? .null,
            "composer_empty": .bool(w.eval.composer?.isEmpty ?? false),
            "composer_value_length": .int(w.eval.composer?.valueLength ?? 0),
            "composer_settable": .bool(w.eval.composer?.isSettable ?? false),
            "send_button_found": .bool(w.eval.sendButton != nil),
            "send_button_identifier": w.eval.sendButton?.identifier.map(AnyCodableValue.string) ?? .null,
            "send_button_title": w.eval.sendButton.map { .string($0.title) } ?? .null,
            "send_button_enabled": .bool(w.eval.sendButton?.enabled ?? false),
            "stop_button_found": .bool(w.eval.stopButton != nil),
            "stop_button_title": w.eval.stopButton.map { .string($0.title) } ?? .null,
            "new_chat_button_found": .bool(w.eval.newChatButton != nil),
            "new_chat_button_title": w.eval.newChatButton.map { .string($0.title) } ?? .null,
            "model_button_found": .bool(w.eval.modelButton != nil),
            "task_mode_detected": .bool(w.eval.taskModeToggle != nil),
            "is_antigravity_tab": .bool(w.eval.isAntigravityTab),
            "model_label": w.eval.modelLabel.map(AnyCodableValue.string) ?? .null,
            "is_generating": .bool(w.eval.isGenerating),
            "recent_text_tail": .string(w.eval.recentTextTail),
            "truncated": .bool(w.eval.truncated),
        ]
        if includeControls { obj["controls"] = .array(collectControlsSummary(w.tree)) }
        return obj
    }

    nonisolated private static func isConsoleScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let locked = dict["CGSSessionScreenIsLocked"] as? Bool { return locked }
        if let lockedNum = dict["CGSSessionScreenIsLocked"] as? NSNumber { return lockedNum.boolValue }
        return false
    }

    nonisolated private static func resolveTargetWindow(
        id: String?,
        titleContains: String?,
        windowIndex: Int?,
        preferIdle: Bool
    ) -> Result<CapturedWindow, DispatcherResponse> {
        let state = snapshotRunningGeminiWindows()
        guard state.trusted else { return .failure(DispatcherResponse(id: id, ok: false, error: "accessibility_not_trusted", result: ["screen_locked": .bool(isConsoleScreenLocked())])) }
        guard state.running else { return .failure(DispatcherResponse(id: id, ok: false, error: "gemini_not_running", result: ["screen_locked": .bool(isConsoleScreenLocked())])) }
        let matched: CapturedWindow?
        if let substr = titleContains?.trimmingCharacters(in: .whitespacesAndNewlines), !substr.isEmpty {
            let needle = substr.lowercased()
            matched = state.windows.first { $0.title.lowercased().contains(needle) }
        } else if let idx = windowIndex {
            matched = state.windows.first { $0.index == idx }
        } else if preferIdle, let idle = state.windows.first(where: { $0.eval.composer != nil && !$0.eval.isGenerating }) {
            matched = idle
        } else {
            matched = state.windows.first(where: { $0.eval.composer != nil }) ?? state.windows.first
        }
        guard let matched else { return .failure(DispatcherResponse(id: id, ok: false, error: "target_window_not_found", result: ["screen_locked": .bool(isConsoleScreenLocked())])) }
        return .success(matched)
    }

    nonisolated private static func handleInspect(id: String?, includeControls: Bool) -> DispatcherResponse {
        let state = snapshotRunningGeminiWindows()
        return DispatcherResponse(id: id, ok: true, error: nil, result: [
            "accessibility_trusted": .bool(state.trusted),
            "gemini_running": .bool(state.running),
            "gemini_pid": state.pid.map { .int(Int($0)) } ?? .null,
            "screen_locked": .bool(isConsoleScreenLocked()),
            "windows": .array(state.windows.map { .object(toSnapshot($0, includeControls: includeControls)) }),
        ])
    }

    nonisolated private static func handleCheckIdle(id: String?, req: DispatcherRequest) -> DispatcherResponse {
        guard case .success(let target) = resolveTargetWindow(id: id, titleContains: req.window_title_contains, windowIndex: req.window_index, preferIdle: false) else {
            if case .failure(let err) = resolveTargetWindow(id: id, titleContains: req.window_title_contains, windowIndex: req.window_index, preferIdle: false) { return err }
            return DispatcherResponse(id: id, ok: false, error: "target_window_not_found", result: ["screen_locked": .bool(isConsoleScreenLocked())])
        }
        return DispatcherResponse(id: id, ok: true, error: nil, result: [
            "window_index": .int(target.index),
            "window_title": .string(target.title),
            "screen_locked": .bool(isConsoleScreenLocked()),
            "stop_button_found": .bool(target.eval.stopButton != nil),
            "composer_empty": .bool(target.eval.composer?.isEmpty ?? false),
            "is_generating": .bool(target.eval.isGenerating),
            "recent_text_tail": .string(target.eval.recentTextTail),
        ])
    }

    nonisolated private static func handleInterrupt(id: String?, req: DispatcherRequest) -> DispatcherResponse {
        let frontBefore = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        let target: CapturedWindow
        switch resolveTargetWindow(id: id, titleContains: req.window_title_contains, windowIndex: req.window_index, preferIdle: false) {
        case .success(let w): target = w
        case .failure(let err): return err
        }
        guard let stop = target.eval.stopButton, stop.refIndex < target.refs.count else {
            return DispatcherResponse(id: id, ok: false, error: "stop_button_not_found", result: ["window_title": .string(target.title), "frontmost_before": .string(frontBefore)])
        }
        let btn = target.refs[stop.refIndex]
        _ = AXUIElementSetMessagingTimeout(btn, axMessagingTimeoutSeconds)
        let err = AXUIElementPerformAction(btn, kAXPressAction as CFString)
        return DispatcherResponse(id: id, ok: err == .success, error: err == .success ? nil : "stop_press_failed:\(err.rawValue)", result: [
            "window_title": .string(target.title),
            "frontmost_before": .string(frontBefore),
            "frontmost_after": .string(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""),
        ])
    }

    nonisolated private static func findAndPressModelOption(in roots: [AXUIElement], targetModelNeedle: String) -> Bool {
        if let candidates = AXBridgeEngine.searchElements(root: roots[0], searchKey: "AXButtonSearchKey", visibleOnly: true, limit: 60, timeoutSeconds: axMessagingTimeoutSeconds) {
            for el in candidates {
                if let attrs = AXBridgeEngine.copyAttributes(el, includeValue: false, timeoutSeconds: axMessagingTimeoutSeconds),
                   (attrs.title ?? "").lowercased().contains(targetModelNeedle) || (attrs.label ?? "").lowercased().contains(targetModelNeedle) {
                    _ = AXUIElementSetMessagingTimeout(el, axMessagingTimeoutSeconds)
                    if AXUIElementPerformAction(el, kAXPressAction as CFString) == .success { return true }
                }
            }
        }
        var budget = 900
        func walk(_ el: AXUIElement, depth: Int) -> Bool {
            guard budget > 0, depth <= 10 else { return false }
            budget -= 1
            let role = AXBridgeEngine.copyString(el, attribute: kAXRoleAttribute as CFString) ?? ""
            if ["AXMenuItem", "AXButton", "AXRadioButton"].contains(role) {
                let title = (AXBridgeEngine.copyString(el, attribute: kAXTitleAttribute as CFString) ?? "").lowercased()
                let label = (AXBridgeEngine.copyString(el, attribute: kAXDescriptionAttribute as CFString) ?? "").lowercased()
                if title.contains(targetModelNeedle) || label.contains(targetModelNeedle) {
                    _ = AXUIElementSetMessagingTimeout(el, axMessagingTimeoutSeconds)
                    if AXUIElementPerformAction(el, kAXPressAction as CFString) == .success { return true }
                }
            }
            return (AXBridgeEngine.copyElements(el, attribute: kAXChildrenAttribute as CFString) ?? []).contains { walk($0, depth: depth + 1) }
        }
        return roots.contains { walk($0, depth: 0) }
    }

    nonisolated public static func isNewChatMenuItemTitle(_ raw: String) -> Bool {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !norm.isEmpty else { return false }
        if norm.contains("迷你") || norm.contains("mini") || norm.contains("关闭") || norm.contains("close") {
            return false
        }
        return norm == "发起新对话"
            || norm == "新建对话"
            || norm == "新对话"
            || norm == "new chat"
            || norm == "new conversation"
            || norm.contains("发起新对话")
            || norm.contains("新建对话")
            || norm.contains("new chat")
            || norm.contains("new conversation")
    }

    nonisolated private static func pressNewChatMenuItem(appElement: AXUIElement) -> Bool {
        var menuBarRef: CFTypeRef?
        _ = AXUIElementSetMessagingTimeout(appElement, axMessagingTimeoutSeconds)
        guard AXUIElementCopyAttributeValue(appElement, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let barVal = menuBarRef, CFGetTypeID(barVal) == AXUIElementGetTypeID() else {
            return false
        }
        let menuBar = barVal as! AXUIElement
        let topItems = AXBridgeEngine.copyElements(menuBar, attribute: kAXChildrenAttribute as CFString) ?? []
        let preferred = topItems.filter {
            let t = (AXBridgeEngine.copyString($0, attribute: kAXTitleAttribute as CFString) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return t == "文件" || t == "file"
        }
        let fallback = topItems.filter {
            let t = (AXBridgeEngine.copyString($0, attribute: kAXTitleAttribute as CFString) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return t != "文件" && t != "file" && t != "apple" && !t.isEmpty
        }
        for topItem in preferred + fallback {
            let subMenus = AXBridgeEngine.copyElements(topItem, attribute: kAXChildrenAttribute as CFString) ?? []
            for menu in subMenus {
                guard AXBridgeEngine.copyString(menu, attribute: kAXRoleAttribute as CFString) == "AXMenu" else { continue }
                let items = AXBridgeEngine.copyElements(menu, attribute: kAXChildrenAttribute as CFString) ?? []
                for item in items {
                    guard AXBridgeEngine.copyString(item, attribute: kAXRoleAttribute as CFString) == "AXMenuItem" else { continue }
                    let title = AXBridgeEngine.copyString(item, attribute: kAXTitleAttribute as CFString) ?? ""
                    guard isNewChatMenuItemTitle(title) else { continue }
                    _ = AXUIElementSetMessagingTimeout(item, axMessagingTimeoutSeconds)
                    if AXUIElementPerformAction(item, kAXPressAction as CFString) == .success {
                        return true
                    }
                }
            }
        }
        return false
    }

    nonisolated private static func handleDispatchPrompt(id: String?, req: DispatcherRequest) -> DispatcherResponse {
        let prompt = req.prompt ?? ""
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return DispatcherResponse(id: id, ok: false, error: "empty_prompt", result: nil)
        }
        let frontBefore = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        let requireIdle = req.require_idle ?? true
        let requestedModel = (req.model ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var target: CapturedWindow
        switch resolveTargetWindow(id: id, titleContains: req.window_title_contains, windowIndex: req.window_index, preferIdle: requireIdle) {
        case .success(let w): target = w
        case .failure(let err): return err
        }

        if (req.require_task_mode ?? true) && target.eval.isAntigravityTab {
            return DispatcherResponse(id: id, ok: false, error: "not_in_gemini_task_mode", result: ["window_index": .int(target.index), "window_title": .string(target.title), "frontmost_before": .string(frontBefore)])
        }

        var newChatSource: String?
        if req.new_chat == true {
            if let c = target.eval.composer, !c.isEmpty {
                return DispatcherResponse(id: id, ok: false, error: "composer_not_empty", result: ["window_index": .int(target.index), "window_title": .string(target.title), "composer_value_length": .int(c.valueLength), "frontmost_before": .string(frontBefore)])
            }
            var triggered = false
            var ready = false
            if let match = target.eval.newChatButton, match.refIndex < target.refs.count {
                let btn = target.refs[match.refIndex]
                _ = AXUIElementSetMessagingTimeout(btn, axMessagingTimeoutSeconds)
                if AXUIElementPerformAction(btn, kAXPressAction as CFString) == .success {
                    triggered = true
                    newChatSource = "button"
                    for attempt in 0..<12 {
                        AXBridgeEngine.adaptiveBackoffSleep(attempt: attempt, initialUs: 15_000, maxUs: 100_000)
                        if let refreshed = singleWindowSnapshot(target.element, appElement: target.appElement, index: target.index) {
                            target = refreshed
                            if let c = refreshed.eval.composer, c.isEmpty && !refreshed.eval.isGenerating { ready = true; break }
                        }
                    }
                }
            }
            if !ready {
                if pressNewChatMenuItem(appElement: target.appElement) {
                    triggered = true
                    newChatSource = "menu"
                    for attempt in 0..<18 {
                        AXBridgeEngine.adaptiveBackoffSleep(attempt: attempt, initialUs: 20_000, maxUs: 120_000)
                        if let refreshed = singleWindowSnapshot(target.element, appElement: target.appElement, index: target.index) {
                            target = refreshed
                            if let c = refreshed.eval.composer, c.isEmpty && !refreshed.eval.isGenerating { ready = true; break }
                        }
                    }
                }
            }
            if !triggered {
                return DispatcherResponse(id: id, ok: false, error: "new_chat_button_not_found", result: ["window_index": .int(target.index), "window_title": .string(target.title), "frontmost_before": .string(frontBefore)])
            }
            guard ready else {
                return DispatcherResponse(id: id, ok: false, error: "new_chat_composer_not_ready", result: [
                    "window_index": .int(target.index), "window_title": .string(target.title),
                    "new_chat_source": newChatSource.map(AnyCodableValue.string) ?? .null,
                    "frontmost_before": .string(frontBefore), "frontmost_after": .string(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""),
                ])
            }
        }
        if requireIdle && target.eval.isGenerating {
            return DispatcherResponse(id: id, ok: false, error: "window_busy", result: ["window_index": .int(target.index), "window_title": .string(target.title), "frontmost_before": .string(frontBefore)])
        }

        if !requestedModel.isEmpty && requestedModel.lowercased() != "any" {
            let needle = requestedModel.lowercased()
            if !(target.eval.modelLabel ?? "").lowercased().contains(needle) {
                var switched = false
                if let match = target.eval.modelButton, match.refIndex < target.refs.count {
                    let btn = target.refs[match.refIndex]
                    _ = AXUIElementSetMessagingTimeout(btn, axMessagingTimeoutSeconds)
                    if AXUIElementPerformAction(btn, kAXPressAction as CFString) == .success {
                        usleep(200_000)
                        let menuRoots = [target.element] + (AXBridgeEngine.copyElements(target.appElement, attribute: kAXWindowsAttribute as CFString) ?? [])
                        if findAndPressModelOption(in: menuRoots, targetModelNeedle: needle) {
                            usleep(250_000)
                            if let refreshed = singleWindowSnapshot(target.element, appElement: target.appElement, index: target.index) {
                                target = refreshed
                                switched = (refreshed.eval.modelLabel ?? "").lowercased().contains(needle)
                            }
                        }
                    }
                }
                guard switched else {
                    return DispatcherResponse(id: id, ok: false, error: "model_mismatch", result: [
                        "requested_model": .string(requestedModel),
                        "current_model": target.eval.modelLabel.map(AnyCodableValue.string) ?? .null,
                        "model_button_found": .bool(target.eval.modelButton != nil),
                        "window_index": .int(target.index), "window_title": .string(target.title),
                        "frontmost_before": .string(frontBefore), "frontmost_after": .string(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""),
                    ])
                }
            }
        }

        guard let composer = target.eval.composer, composer.refIndex < target.refs.count else {
            return DispatcherResponse(id: id, ok: false, error: "composer_not_found", result: ["window_index": .int(target.index), "window_title": .string(target.title), "frontmost_before": .string(frontBefore)])
        }
        guard composer.isEmpty else {
            return DispatcherResponse(id: id, ok: false, error: "composer_not_empty", result: ["window_index": .int(target.index), "window_title": .string(target.title), "composer_value_length": .int(composer.valueLength), "frontmost_before": .string(frontBefore)])
        }

        let composerEl = target.refs[composer.refIndex]
        _ = AXUIElementSetMessagingTimeout(composerEl, axMessagingTimeoutSeconds)
        let setErr = AXUIElementSetAttributeValue(composerEl, kAXValueAttribute as CFString, prompt as CFTypeRef)
        usleep(80_000)
        let readback = AXBridgeEngine.copyString(composerEl, attribute: kAXValueAttribute as CFString) ?? ""
        let trimmedReadback = readback.trimmingCharacters(in: .whitespacesAndNewlines)
        guard setErr == .success && !trimmedReadback.isEmpty && (trimmedReadback == prompt.trimmingCharacters(in: .whitespacesAndNewlines) || readback.contains(String(prompt.prefix(min(32, prompt.count))))) else {
            return DispatcherResponse(id: id, ok: false, error: "ax_write_unverified", result: [
                "diagnostic": .object([
                    "stage": .string("set_value"), "ax_error": .int(Int(setErr.rawValue)),
                    "composer_role": .string(composer.role), "composer_identifier": composer.identifier.map(AnyCodableValue.string) ?? .null,
                    "composer_settable": .bool(composer.isSettable), "readback_length": .int(readback.count),
                ]),
                "window_index": .int(target.index), "window_title": .string(target.title),
                "frontmost_before": .string(frontBefore), "frontmost_after": .string(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""),
            ])
        }

        var latestSend: GeminiButtonMatch?, latestTarget = target, sendEnabled = false
        for attempt in 0..<12 {
            if let refreshed = singleWindowSnapshot(target.element, appElement: target.appElement, index: target.index) {
                latestTarget = refreshed
                latestSend = refreshed.eval.sendButton
                if let s = latestSend, s.enabled, s.refIndex < refreshed.refs.count { sendEnabled = true; break }
            }
            AXBridgeEngine.adaptiveBackoffSleep(attempt: attempt, initialUs: 10_000, maxUs: 60_000)
        }
        guard sendEnabled, let sendMatch = latestSend, sendMatch.refIndex < latestTarget.refs.count else {
            return DispatcherResponse(id: id, ok: false, error: "ax_write_unverified", result: [
                "diagnostic": .object([
                    "stage": .string("wait_send_enabled"),
                    "composer_role": .string(composer.role), "composer_identifier": composer.identifier.map(AnyCodableValue.string) ?? .null,
                    "send_button_found": .bool(latestSend != nil), "send_button_enabled": .bool(latestSend?.enabled ?? false),
                    "send_button_actions": .array((latestSend?.actions ?? []).map(AnyCodableValue.string)),
                    "controls": .array(collectControlsSummary(latestTarget.tree, maxCount: 25)),
                ]),
                "window_index": .int(latestTarget.index), "window_title": .string(latestTarget.title),
                "frontmost_before": .string(frontBefore), "frontmost_after": .string(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""),
            ])
        }

        let sendBtn = latestTarget.refs[sendMatch.refIndex]
        _ = AXUIElementSetMessagingTimeout(sendBtn, axMessagingTimeoutSeconds)
        let pressErr = AXUIElementPerformAction(sendBtn, kAXPressAction as CFString)
        usleep(250_000)
        let after = singleWindowSnapshot(latestTarget.element, appElement: latestTarget.appElement, index: latestTarget.index)
        let composerCleared = after?.eval.composer?.isEmpty ?? false
        let startedGenerating = after?.eval.isGenerating ?? false
        let frontAfter = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        guard pressErr == .success && (composerCleared || startedGenerating) else {
            return DispatcherResponse(id: id, ok: false, error: "ax_write_unverified", result: [
                "diagnostic": .object([
                    "stage": .string("press_send"), "press_error": .int(Int(pressErr.rawValue)),
                    "composer_cleared": .bool(composerCleared), "started_generating": .bool(startedGenerating),
                    "send_button_identifier": sendMatch.identifier.map(AnyCodableValue.string) ?? .null,
                    "send_button_actions": .array(sendMatch.actions.map(AnyCodableValue.string)),
                ]),
                "window_index": .int(latestTarget.index), "window_title": .string(after?.title ?? latestTarget.title),
                "frontmost_before": .string(frontBefore), "frontmost_after": .string(frontAfter),
            ])
        }
        return DispatcherResponse(id: id, ok: true, error: nil, result: [
            "window_index": .int(latestTarget.index),
            "window_title": .string(after?.title ?? latestTarget.title),
            "model_label": after?.eval.modelLabel.map(AnyCodableValue.string) ?? .null,
            "composer_cleared": .bool(composerCleared),
            "started_generating": .bool(startedGenerating),
            "frontmost_before": .string(frontBefore),
            "frontmost_after": .string(frontAfter),
            "focus_preserved": .bool(frontBefore == frontAfter),
            "new_chat_source": newChatSource.map(AnyCodableValue.string) ?? .null,
        ])
    }

    nonisolated private static func snapshotTree(
        _ element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        budget: inout Int,
        refs: inout [AXUIElement]
    ) -> GeminiAXNode? {
        guard budget > 0, depth <= maxDepth else { return nil }
        budget -= 1
        guard let attrs = AXBridgeEngine.copyAttributes(element, includeValue: true, timeoutSeconds: axMessagingTimeoutSeconds),
              attrs.role != "AXMenuBar" && attrs.role != "AXMenu" else { return nil }
        let value = ["AXTextArea", "AXTextField", "AXStaticText"].contains(attrs.role) ? attrs.value : nil
        var actions: [String] = [], refIndex: Int?, settable = false
        if ["AXButton", "AXPopUpButton", "AXMenuButton", "AXRadioButton", "AXCheckBox", "AXTextArea", "AXTextField"].contains(attrs.role) {
            refIndex = refs.count
            refs.append(element)
            if attrs.role == "AXTextArea" || attrs.role == "AXTextField" {
                settable = AXBridgeEngine.isAttributeSettable(element, attribute: kAXValueAttribute as CFString)
            } else {
                actions = AXBridgeEngine.copyActions(element)
            }
        }
        var children: [GeminiAXNode] = [], truncated = false
        if !attrs.children.isEmpty {
            if depth >= maxDepth {
                truncated = true
            } else {
                for child in attrs.children {
                    if budget <= 0 { truncated = true; break }
                    if let snap = snapshotTree(child, depth: depth + 1, maxDepth: maxDepth, budget: &budget, refs: &refs) {
                        children.append(snap)
                    } else if budget <= 0 {
                        truncated = true; break
                    }
                }
            }
        }
        return GeminiAXNode(
            role: attrs.role, subrole: attrs.subrole, title: attrs.title, label: attrs.label, value: value,
            identifier: attrs.identifier, enabled: attrs.enabled, isSettable: settable, actions: actions,
            children: children, refIndex: refIndex, truncated: truncated
        )
    }
}
#endif
