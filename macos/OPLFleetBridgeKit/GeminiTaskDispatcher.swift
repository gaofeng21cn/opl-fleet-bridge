#if os(macOS)
import AppKit
import ApplicationServices
import CryptoKit
import Darwin
import Foundation

/// Snapshot node used by `GeminiComposerEvaluator` (does not exclude `composer-*` / `toolbar-*` / `AXToolbar`).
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

    public init(
        refIndex: Int,
        role: String,
        identifier: String?,
        valueLength: Int,
        isEmpty: Bool,
        isSettable: Bool,
        score: Int
    ) {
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

    public init(
        refIndex: Int,
        identifier: String?,
        title: String,
        enabled: Bool,
        actions: [String],
        score: Int
    ) {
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

    private static let sidebarFilterTokens = [
        "search", "filter", "sidebar-", "find", "搜索", "筛选", "搜尋",
    ]
    private static let sendIdTokens = ["composer-send", "send-button", "send_button", "submit-button", "submit_button", "send", "submit"]
    private static let sendLabels = ["send", "send message", "send prompt", "submit", "发送", "发送消息", "发送提示", "提交", "傳送", "送出"]
    private static let stopIdTokens = ["composer-stop", "stop-button", "stop_button", "stop-generating", "cancel-generation", "stop"]
    private static let stopLabels = ["stop", "stop generating", "stop response", "cancel generation", "停止", "停止生成", "停止回答", "中止"]
    private static let newChatIdTokens = ["new-chat", "new_chat", "new-conversation", "new_conversation", "compose-new", "newchat"]
    private static let newChatLabels = ["new chat", "new conversation", "start new chat", "发起新对话", "新建对话", "新对话", "新聊天", "開啟新對話", "新對話"]
    private static let taskModeLabels = ["task", "tasks", "任务", "任务模式", "任務"]
    private static let modelKeywords = ["carbon", "neon", "hydrogen", "helium", "flash", "pro", "ultra", "thinking", "fast", "gemini", "reasoning"]

    private static func norm(_ raw: String?) -> String {
        guard let raw else { return "" }
        return raw
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func primaryText(_ node: GeminiAXNode) -> String {
        for raw in [node.title, node.label, node.value] {
            if let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return s
            }
        }
        return ""
    }

    private static func isExcludedComposerField(_ node: GeminiAXNode, ancestorIds: [String]) -> Bool {
        let ident = (node.identifier ?? "").lowercased()
        let desc = "\(norm(node.label)) \(norm(node.title))"
        if ident.hasPrefix("composer-") { return false }
        if node.subrole == "AXSearchField" { return true }
        if ancestorIds.contains(where: { $0.hasPrefix("sidebar-") || $0.contains("search") }) {
            return true
        }
        for tok in sidebarFilterTokens {
            if ident.contains(tok) { return true }
            if desc.contains(tok) && !desc.contains("ask") && !desc.contains("prompt") && !desc.contains("message") && !desc.contains("提问") && !desc.contains("输入") {
                return true
            }
        }
        return false
    }

    private static func scoreComposer(_ node: GeminiAXNode, ancestorIds: [String]) -> Int? {
        guard node.role == "AXTextArea" || node.role == "AXTextField" else { return nil }
        guard !isExcludedComposerField(node, ancestorIds: ancestorIds) else { return nil }
        var score = 0
        let ident = (node.identifier ?? "").lowercased()
        let desc = "\(norm(node.label)) \(norm(node.title))"
        if ident.hasPrefix("composer-") { score += 100 }
        if ancestorIds.contains(where: { $0.hasPrefix("composer-") }) { score += 50 }
        if node.role == "AXTextArea" { score += 40 } else { score += 10 }
        if node.isSettable { score += 20 }
        if desc.contains("ask") || desc.contains("prompt") || desc.contains("message") || desc.contains("gemini")
            || desc.contains("提问") || desc.contains("输入") || desc.contains("问") {
            score += 15
        }
        if ident.contains("input") || ident.contains("prompt") || ident.contains("editor") || ident.contains("text") {
            score += 10
        }
        return score
    }

    private static func scoreSendButton(_ node: GeminiAXNode, ancestorIds: [String]) -> Int? {
        guard node.role == "AXButton" else { return nil }
        let ident = (node.identifier ?? "").lowercased()
        let label = norm(node.label)
        let title = norm(node.title)
        if ident.contains("stop") || ident.contains("cancel") || ident.contains("voice") || ident.contains("mic") {
            return nil
        }
        var score = 0
        if ident.contains("composer-send") { score += 120 }
        else if sendIdTokens.contains(where: { ident.contains($0) }) { score += 80 }
        if sendLabels.contains(where: { title == $0 || label == $0 }) { score += 70 }
        else if sendLabels.contains(where: { title.hasPrefix("\($0) ") || label.hasPrefix("\($0) ") || label.contains($0) || title.contains($0) }) {
            // Avoid generic false positives like "send feedback"
            if title.contains("feedback") || label.contains("feedback") || title.contains("反馈") || label.contains("反馈") {
                return nil
            }
            score += 35
        }
        guard score > 0 else { return nil }
        if ancestorIds.contains(where: { $0.hasPrefix("composer-") }) { score += 25 }
        return score
    }

    private static func scoreStopButton(_ node: GeminiAXNode, ancestorIds: [String]) -> Int? {
        guard node.role == "AXButton" else { return nil }
        let ident = (node.identifier ?? "").lowercased()
        let label = norm(node.label)
        let title = norm(node.title)
        if ident.contains("message-action-") || ident.contains("sidebar-")
            || ident.contains("model_selector") || ident.contains("model-selector")
            || ident.contains("tab_stop") || label.contains("选择模型") || title.contains("选择模型")
            || label.contains("select model") || title.contains("select model") {
            return nil
        }
        var score = 0
        if ident.contains("composer-stop") { score += 120 }
        else if stopIdTokens.contains(where: { ident.contains($0) }) {
            // Ignore generic modal cancel buttons outside composer
            if ident.contains("cancel") && !ancestorIds.contains(where: { $0.hasPrefix("composer-") }) {
                return nil
            }
            score += 75
        }
        if stopLabels.contains(where: { title == $0 || label == $0 }) { score += 70 }
        else if stopLabels.contains(where: { title.contains($0) || label.contains($0) }) {
            score += 35
        }
        guard score > 0 else { return nil }
        if ancestorIds.contains(where: { $0.hasPrefix("composer-") }) { score += 25 }
        return score
    }

    private static func scoreNewChatButton(_ node: GeminiAXNode) -> Int? {
        guard node.role == "AXButton" else { return nil }
        let ident = (node.identifier ?? "").lowercased()
        let label = norm(node.label)
        let title = norm(node.title)
        var score = 0
        if newChatIdTokens.contains(where: { ident.contains($0) }) { score += 90 }
        if newChatLabels.contains(where: { title == $0 || label == $0 }) { score += 80 }
        else if newChatLabels.contains(where: { title.contains($0) || label.contains($0) }) { score += 40 }
        return score > 0 ? score : nil
    }

    private static func detectModelLabel(_ node: GeminiAXNode, ancestorIds: [String]) -> String? {
        guard node.role == "AXButton" || node.role == "AXPopUpButton" || node.role == "AXMenuButton" else {
            return nil
        }
        let ident = (node.identifier ?? "").lowercased()
        let raw = primaryText(node)
        let normalized = norm(raw)
        guard !normalized.isEmpty, normalized.count <= 48 else { return nil }
        let inComposerOrToolbar = ident.contains("model") || ident.contains("tab_stop_model_selector") || ancestorIds.contains(where: { $0.hasPrefix("composer-") || $0.hasPrefix("toolbar-") })
        if ident.contains("model") || ident == "tab_stop_model_selector" { return raw }
        if inComposerOrToolbar && modelKeywords.contains(where: { normalized.contains($0) }) {
            if !normalized.contains("ask ") && !normalized.contains("new ") && !normalized.contains("settings") {
                return raw
            }
        }
        if normalized.contains("carbon") || normalized.contains("neon") || normalized.contains("hydrogen") || normalized.contains("helium") {
            return raw
        }
        return nil
    }

    private static func scoreTaskModeButton(_ node: GeminiAXNode, ancestorIds: [String]) -> Int? {
        guard node.role == "AXButton" || node.role == "AXRadioButton" || node.role == "AXCheckBox" || node.role == "AXPopUpButton" else {
            return nil
        }
        let ident = (node.identifier ?? "").lowercased()
        let title = norm(node.title)
        let label = norm(node.label)
        if ident.contains("sidebar-") || ident.contains("scheduled") || title.contains("定时") || label.contains("定时") {
            return nil
        }
        var score = 0
        if ident.contains("task-mode") || ident.contains("task_mode") || ident.contains("mode-task") { score += 100 }
        if taskModeLabels.contains(where: { title == $0 || label == $0 }) { score += 80 }
        else if taskModeLabels.contains(where: { title.contains($0) || label.contains($0) }) && ancestorIds.contains(where: { $0.hasPrefix("composer-") || $0.hasPrefix("toolbar-") }) {
            score += 45
        }
        return score > 0 ? score : nil
    }

    private static func isAntigravityModeMarker(_ node: GeminiAXNode) -> Bool {
        let ident = (node.identifier ?? "").lowercased()
        let val = norm(node.value)
        let title = norm(node.title)
        let label = norm(node.label)
        if node.role == "AXRadioButton" || node.role == "AXTabGroup" || node.role == "AXCheckBox" {
            let selected = val == "1" || val == "true" || val == "selected"
            if selected && (ident.contains("antigravity") || title.contains("antigravity") || label.contains("antigravity")) {
                return true
            }
        }
        if ident.contains("antigravity-workspace") || ident.contains("antigravity_active") {
            return true
        }
        return false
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

        func walk(_ node: GeminiAXNode, ancestorIds: [String]) {
            if node.truncated { sawTruncation = true }
            if isAntigravityModeMarker(node) { isAntigravityTab = true }
            let nextAncestors: [String]
            if let ident = node.identifier?.lowercased(), !ident.isEmpty {
                nextAncestors = ancestorIds + [ident]
            } else {
                nextAncestors = ancestorIds
            }

            if let idx = node.refIndex {
                if let score = scoreComposer(node, ancestorIds: ancestorIds) {
                    let val = node.value ?? ""
                    let isEmpty = val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    let candidate = GeminiComposerMatch(
                        refIndex: idx,
                        role: node.role,
                        identifier: node.identifier,
                        valueLength: val.count,
                        isEmpty: isEmpty,
                        isSettable: node.isSettable,
                        score: score
                    )
                    if bestComposer == nil || candidate.score > bestComposer!.score {
                        bestComposer = candidate
                    }
                }
                if let score = scoreSendButton(node, ancestorIds: ancestorIds) {
                    let candidate = GeminiButtonMatch(
                        refIndex: idx,
                        identifier: node.identifier,
                        title: primaryText(node),
                        enabled: node.enabled,
                        actions: node.actions,
                        score: score
                    )
                    if bestSend == nil || candidate.score > bestSend!.score {
                        bestSend = candidate
                    }
                }
                if let score = scoreStopButton(node, ancestorIds: ancestorIds) {
                    let candidate = GeminiButtonMatch(
                        refIndex: idx,
                        identifier: node.identifier,
                        title: primaryText(node),
                        enabled: node.enabled,
                        actions: node.actions,
                        score: score
                    )
                    if bestStop == nil || candidate.score > bestStop!.score {
                        bestStop = candidate
                    }
                }
                if let score = scoreNewChatButton(node) {
                    let candidate = GeminiButtonMatch(
                        refIndex: idx,
                        identifier: node.identifier,
                        title: primaryText(node),
                        enabled: node.enabled,
                        actions: node.actions,
                        score: score
                    )
                    if bestNewChat == nil || candidate.score > bestNewChat!.score {
                        bestNewChat = candidate
                    }
                }
                if let score = scoreTaskModeButton(node, ancestorIds: ancestorIds) {
                    let candidate = GeminiButtonMatch(
                        refIndex: idx,
                        identifier: node.identifier,
                        title: primaryText(node),
                        enabled: node.enabled,
                        actions: node.actions,
                        score: score
                    )
                    if bestTaskMode == nil || candidate.score > bestTaskMode!.score {
                        bestTaskMode = candidate
                    }
                }
            }

            if modelLabel == nil, let detected = detectModelLabel(node, ancestorIds: ancestorIds) {
                modelLabel = detected
                if let idx = node.refIndex {
                    bestModelButton = GeminiButtonMatch(
                        refIndex: idx,
                        identifier: node.identifier,
                        title: detected,
                        enabled: node.enabled,
                        actions: node.actions,
                        score: 100
                    )
                }
            }

            if node.role == "AXStaticText",
               !ancestorIds.contains(where: { $0.hasPrefix("sidebar-") || $0.hasPrefix("composer-") || $0.hasPrefix("toolbar-") }) {
                let text = (node.value ?? node.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    transcriptFragments.append(text)
                }
            }

            for child in node.children {
                walk(child, ancestorIds: nextAncestors)
            }
        }

        walk(root, ancestorIds: [])
        let joined = transcriptFragments.joined(separator: "\n")
        let tail: String
        if joined.count > maxRecentTextTailChars {
            tail = String(joined.suffix(maxRecentTextTailChars))
        } else {
            tail = joined
        }

        return GeminiWindowEvaluation(
            composer: bestComposer,
            sendButton: bestSend,
            stopButton: bestStop,
            newChatButton: bestNewChat,
            modelButton: bestModelButton,
            taskModeToggle: bestTaskMode,
            isAntigravityTab: isAntigravityTab,
            modelLabel: modelLabel,
            isGenerating: bestStop != nil,
            recentTextTail: tail,
            truncated: sawTruncation
        )
    }
}

public enum GeminiTaskDispatcherIPC {
    public static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count, !ab.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= ab[i] ^ bb[i]
        }
        return diff == 0
    }

    public static func writeDataAtomically(_ data: Data, to targetURL: URL, mode: mode_t = 0o600) throws {
        let parent = targetURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let tmpURL = parent.appendingPathComponent(".\(targetURL.lastPathComponent).tmp.\(getpid()).\(UUID().uuidString)")
        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var closed = false
        defer {
            if !closed { _ = Darwin.close(fd) }
            try? FileManager.default.removeItem(at: tmpURL)
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += n
            }
        }
        _ = Darwin.fchmod(fd, mode)
        if Darwin.fcntl(fd, F_FULLFSYNC) == -1 {
            _ = Darwin.fsync(fd)
        }
        closed = true
        if Darwin.close(fd) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if Darwin.rename(tmpURL.path, targetURL.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    public static func recoverOrphanedInflight(
        reqDir: URL,
        resDir: URL,
        isPidAlive: (Int32) -> Bool = { pid in
            guard pid > 0 else { return false }
            return Darwin.kill(pid, 0) == 0 || errno == EPERM
        }
    ) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: reqDir, includingPropertiesForKeys: nil) else {
            return
        }
        for url in entries {
            let name = url.lastPathComponent
            guard let range = name.range(of: ".json.inflight.") else { continue }
            let origName = String(name[..<range.lowerBound]) + ".json"
            let pidStr = String(name[range.upperBound...]).split(separator: ".").first.map(String.init) ?? ""
            let ownerPid = Int32(pidStr) ?? -1
            if ownerPid > 0 && isPidAlive(ownerPid) { continue }
            let resURL = resDir.appendingPathComponent(origName)
            if fm.fileExists(atPath: resURL.path) {
                try? fm.removeItem(at: url)
            } else {
                let restoredURL = reqDir.appendingPathComponent(origName)
                _ = Darwin.rename(url.path, restoredURL.path)
            }
        }
    }

    public static func claimNextRequest(
        at url: URL,
        myPid: Int32 = getpid()
    ) -> (inflightURL: URL, originalName: String, data: Data)? {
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
        let candidates = [
            URL(fileURLWithPath: stateRoot).appendingPathComponent("daemon.token"),
            URL(fileURLWithPath: homeDir).appendingPathComponent(".local/state/opl-fleet/host/daemon.token"),
        ]
        for candidate in candidates {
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

private struct DispatcherResponse: Encodable {
    let id: String?
    let ok: Bool
    let error: String?
    let result: [String: AnyCodableValue]?
}

public enum AnyCodableValue: Encodable, Sendable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null
    case array([AnyCodableValue])
    case object([String: AnyCodableValue])

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let v): try container.encode(v)
        case .int(let v): try container.encode(v)
        case .double(let v): try container.encode(v)
        case .bool(let v): try container.encode(v)
        case .null: try container.encodeNil()
        case .array(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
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

private final class DispatcherInFlightGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false
    func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !busy else { return false }
        busy = true
        return true
    }
    func release() {
        lock.lock()
        busy = false
        lock.unlock()
    }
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
    private let scanGuard = DispatcherInFlightGuard()
    private let workQueue = DispatchQueue(
        label: "io.github.gaofeng21cn.opl-fleet-bridge.gemini-dispatcher",
        qos: .userInitiated
    )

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

        let stateRootCopy = stateRoot
        let homeDirCopy = homeDir
        let server = AXUnixSocketServer(socketPath: socketPath) { reqData in
            let response = Self.processRequestData(reqData, stateRoot: stateRootCopy, homeDir: homeDirCopy)
            return (try? JSONEncoder().encode(response)) ?? Data("{\"ok\":false,\"error\":\"encode_failed\"}".utf8)
        }
        let udsReady = server.start()
        if udsReady {
            udsServer = server
        }
        installWatcher()
        // Only run a slow fallback sweep when neither the Unix socket nor DispatchSource watcher is active.
        if !udsReady && watchSource == nil && pollTimer == nil {
            pollTimer = Timer.scheduledTimer(withTimeInterval: Self.fallbackPollIntervalSeconds, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.drainPendingRequests()
                }
            }
        }
        drainPendingRequests()
    }

    public func stop() {
        guard running else { return }
        running = false
        pollTimer?.invalidate()
        pollTimer = nil
        udsServer?.stop()
        udsServer = nil
        if let source = watchSource {
            source.cancel()
            watchSource = nil
        }
        if dirFd >= 0 {
            Darwin.close(dirFd)
            dirFd = -1
        }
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
            try? GeminiTaskDispatcherIPC.writeDataAtomically(data, to: dispatcherStateURL, mode: 0o600)
        }
    }

    private func installWatcher() {
        let fd = Darwin.open(reqDir.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        dirFd = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .extend],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            self?.drainPendingRequests()
        }
        source.setCancelHandler {
            // fd closed in stop()
        }
        watchSource = source
        source.resume()
    }

    private func drainPendingRequests() {
        guard running else { return }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: reqDir, includingPropertiesForKeys: nil) else {
            ensureDirectories()
            return
        }
        let pending = entries
            .filter { $0.lastPathComponent.hasSuffix(".json") && !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !pending.isEmpty else { return }
        guard scanGuard.tryAcquire() else { return }

        let targetURL = pending[0]
        guard let claim = GeminiTaskDispatcherIPC.claimNextRequest(at: targetURL) else {
            scanGuard.release()
            return
        }

        let stateRootCopy = stateRoot
        let homeDirCopy = homeDir
        let resURL = resDir.appendingPathComponent(claim.originalName)
        let inflightURL = claim.inflightURL
        let guardRef = scanGuard

        workQueue.async { [weak self] in
            defer { guardRef.release() }
            let response = Self.processRequestData(
                claim.data,
                stateRoot: stateRootCopy,
                homeDir: homeDirCopy
            )
            if let encoded = try? JSONEncoder().encode(response) {
                try? GeminiTaskDispatcherIPC.writeDataAtomically(encoded, to: resURL, mode: 0o600)
            }
            try? FileManager.default.removeItem(at: inflightURL)
            Task { @MainActor [weak self] in
                self?.drainPendingRequests()
            }
        }
    }

    nonisolated private static func processRequestData(
        _ data: Data,
        stateRoot: String,
        homeDir: String
    ) -> DispatcherResponse {
        guard let req = try? JSONDecoder().decode(DispatcherRequest.self, from: data) else {
            return DispatcherResponse(id: nil, ok: false, error: "invalid_json", result: nil)
        }
        guard let expectedToken = GeminiTaskDispatcherIPC.readValidToken(stateRoot: stateRoot, homeDir: homeDir),
              let provided = req.token,
              GeminiTaskDispatcherIPC.constantTimeEqual(provided, expectedToken) else {
            return DispatcherResponse(id: req.id, ok: false, error: "unauthorized", result: nil)
        }

        switch req.action {
        case "inspect":
            return handleInspect(id: req.id, includeControls: req.include_controls == true)
        case "check_idle":
            return handleCheckIdle(id: req.id, req: req)
        case "interrupt":
            return handleInterrupt(id: req.id, req: req)
        case "dispatch_prompt":
            return handleDispatchPrompt(id: req.id, req: req)
        default:
            return DispatcherResponse(id: req.id, ok: false, error: "unknown_action:\(req.action)", result: nil)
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

    nonisolated private static func snapshotRunningGeminiWindows() -> (
        trusted: Bool,
        running: Bool,
        pid: pid_t?,
        windows: [CapturedWindow]
    ) {
        let trusted = AXIsProcessTrusted()
        guard trusted else {
            return (false, false, nil, [])
        }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: geminiBundleId).first,
              app.processIdentifier > 0 else {
            return (true, false, nil, [])
        }
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(appElement, axMessagingTimeoutSeconds)
        guard let axWindows = copyAXElements(appElement, attribute: kAXWindowsAttribute as CFString) else {
            return (true, true, pid, [])
        }

        var captured: [CapturedWindow] = []
        for (idx, win) in axWindows.enumerated() {
            _ = AXUIElementSetMessagingTimeout(win, axMessagingTimeoutSeconds)
            let title = copyAXString(win, attribute: kAXTitleAttribute as CFString) ?? ""
            var refs: [AXUIElement] = []
            var budget = maxBudget
            guard let tree = snapshotTree(win, depth: 0, maxDepth: maxDepth, budget: &budget, refs: &refs) else {
                continue
            }
            let eval = GeminiComposerEvaluator.evaluate(root: tree)
            captured.append(CapturedWindow(index: idx, title: title, element: win, appElement: appElement, tree: tree, refs: refs, eval: eval))
        }
        return (true, true, pid, captured)
    }

    nonisolated private static func collectControlsSummary(_ root: GeminiAXNode, maxCount: Int = 60) -> [AnyCodableValue] {
        let wantedRoles: Set<String> = [
            "AXButton", "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioButton", "AXTextArea", "AXTextField",
        ]
        var out: [AnyCodableValue] = []
        func walk(_ node: GeminiAXNode) {
            if out.count >= maxCount { return }
            if wantedRoles.contains(node.role) {
                let ident = node.identifier ?? ""
                let title = node.title ?? ""
                let label = node.label ?? ""
                // Skip pure sidebar history buttons with empty identifiers when long list floods budget
                if !ident.isEmpty || !title.isEmpty || !label.isEmpty || node.role == "AXTextArea" || node.role == "AXTextField" {
                    out.append(.object([
                        "role": .string(node.role),
                        "identifier": node.identifier.map { .string($0) } ?? .null,
                        "title": node.title.map { .string(String($0.prefix(64))) } ?? .null,
                        "label": node.label.map { .string(String($0.prefix(64))) } ?? .null,
                        "value_len": .int(node.value?.count ?? 0),
                        "enabled": .bool(node.enabled),
                        "settable": .bool(node.isSettable),
                        "actions": .array(node.actions.map { .string($0) }),
                    ]))
                }
            }
            for child in node.children {
                if out.count >= maxCount { return }
                walk(child)
            }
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
            "composer_identifier": w.eval.composer?.identifier.map { .string($0) } ?? .null,
            "composer_empty": .bool(w.eval.composer?.isEmpty ?? false),
            "composer_value_length": .int(w.eval.composer?.valueLength ?? 0),
            "composer_settable": .bool(w.eval.composer?.isSettable ?? false),
            "send_button_found": .bool(w.eval.sendButton != nil),
            "send_button_identifier": w.eval.sendButton?.identifier.map { .string($0) } ?? .null,
            "send_button_title": w.eval.sendButton.map { .string($0.title) } ?? .null,
            "send_button_enabled": .bool(w.eval.sendButton?.enabled ?? false),
            "stop_button_found": .bool(w.eval.stopButton != nil),
            "stop_button_title": w.eval.stopButton.map { .string($0.title) } ?? .null,
            "new_chat_button_found": .bool(w.eval.newChatButton != nil),
            "new_chat_button_title": w.eval.newChatButton.map { .string($0.title) } ?? .null,
            "model_button_found": .bool(w.eval.modelButton != nil),
            "task_mode_detected": .bool(w.eval.taskModeToggle != nil),
            "is_antigravity_tab": .bool(w.eval.isAntigravityTab),
            "model_label": w.eval.modelLabel.map { .string($0) } ?? .null,
            "is_generating": .bool(w.eval.isGenerating),
            "recent_text_tail": .string(w.eval.recentTextTail),
            "truncated": .bool(w.eval.truncated),
        ]
        if includeControls {
            obj["controls"] = .array(collectControlsSummary(w.tree))
        }
        return obj
    }

    nonisolated private static func handleInspect(id: String?, includeControls: Bool) -> DispatcherResponse {
        let state = snapshotRunningGeminiWindows()
        let windowValues: [AnyCodableValue] = state.windows.map { .object(toSnapshot($0, includeControls: includeControls)) }
        return DispatcherResponse(
            id: id,
            ok: true,
            error: nil,
            result: [
                "accessibility_trusted": .bool(state.trusted),
                "gemini_running": .bool(state.running),
                "gemini_pid": state.pid.map { .int(Int($0)) } ?? .null,
                "windows": .array(windowValues),
            ]
        )
    }

    nonisolated private static func selectWindow(
        windows: [CapturedWindow],
        titleContains: String?,
        windowIndex: Int?,
        preferIdle: Bool
    ) -> CapturedWindow? {
        if let substr = titleContains?.trimmingCharacters(in: .whitespacesAndNewlines), !substr.isEmpty {
            let needle = substr.lowercased()
            return windows.first(where: { $0.title.lowercased().contains(needle) })
        }
        if let idx = windowIndex {
            return windows.first(where: { $0.index == idx })
        }
        if preferIdle {
            if let idleWithComposer = windows.first(where: { $0.eval.composer != nil && !$0.eval.isGenerating }) {
                return idleWithComposer
            }
        }
        return windows.first(where: { $0.eval.composer != nil }) ?? windows.first
    }

    nonisolated private static func handleCheckIdle(id: String?, req: DispatcherRequest) -> DispatcherResponse {
        let state = snapshotRunningGeminiWindows()
        guard state.trusted else {
            return DispatcherResponse(id: id, ok: false, error: "accessibility_not_trusted", result: nil)
        }
        guard state.running else {
            return DispatcherResponse(id: id, ok: false, error: "gemini_not_running", result: nil)
        }
        guard let target = selectWindow(
            windows: state.windows,
            titleContains: req.window_title_contains,
            windowIndex: req.window_index,
            preferIdle: false
        ) else {
            return DispatcherResponse(id: id, ok: false, error: "target_window_not_found", result: nil)
        }
        return DispatcherResponse(
            id: id,
            ok: true,
            error: nil,
            result: [
                "window_index": .int(target.index),
                "window_title": .string(target.title),
                "stop_button_found": .bool(target.eval.stopButton != nil),
                "composer_empty": .bool(target.eval.composer?.isEmpty ?? false),
                "is_generating": .bool(target.eval.isGenerating),
                "recent_text_tail": .string(target.eval.recentTextTail),
            ]
        )
    }

    nonisolated private static func handleInterrupt(id: String?, req: DispatcherRequest) -> DispatcherResponse {
        let frontBefore = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        let state = snapshotRunningGeminiWindows()
        guard state.trusted else {
            return DispatcherResponse(id: id, ok: false, error: "accessibility_not_trusted", result: nil)
        }
        guard state.running else {
            return DispatcherResponse(id: id, ok: false, error: "gemini_not_running", result: nil)
        }
        guard let target = selectWindow(
            windows: state.windows,
            titleContains: req.window_title_contains,
            windowIndex: req.window_index,
            preferIdle: false
        ) else {
            return DispatcherResponse(id: id, ok: false, error: "target_window_not_found", result: nil)
        }
        guard let stop = target.eval.stopButton, stop.refIndex < target.refs.count else {
            return DispatcherResponse(id: id, ok: false, error: "stop_button_not_found", result: [
                "window_title": .string(target.title),
                "frontmost_before": .string(frontBefore),
            ])
        }
        let btn = target.refs[stop.refIndex]
        _ = AXUIElementSetMessagingTimeout(btn, axMessagingTimeoutSeconds)
        let err = AXUIElementPerformAction(btn, kAXPressAction as CFString)
        let frontAfter = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        return DispatcherResponse(
            id: id,
            ok: err == .success,
            error: err == .success ? nil : "stop_press_failed:\(err.rawValue)",
            result: [
                "window_title": .string(target.title),
                "frontmost_before": .string(frontBefore),
                "frontmost_after": .string(frontAfter),
            ]
        )
    }

    nonisolated private static func singleWindowSnapshot(_ win: AXUIElement, appElement: AXUIElement, index: Int) -> CapturedWindow? {
        _ = AXUIElementSetMessagingTimeout(win, axMessagingTimeoutSeconds)
        let title = copyAXString(win, attribute: kAXTitleAttribute as CFString) ?? ""
        var refs: [AXUIElement] = []
        var budget = maxBudget
        guard let tree = snapshotTree(win, depth: 0, maxDepth: maxDepth, budget: &budget, refs: &refs) else {
            return nil
        }
        return CapturedWindow(index: index, title: title, element: win, appElement: appElement, tree: tree, refs: refs, eval: GeminiComposerEvaluator.evaluate(root: tree))
    }

    nonisolated private static func findAndPressModelOption(in roots: [AXUIElement], targetModelNeedle: String) -> Bool {
        // Prefer in-target parameterized search predicate (`AXUIElementsForSearchPredicate`) before full recursive walk.
        if let candidates = AXBridgeEngine.searchElements(
            root: roots[0],
            searchKey: "AXButtonSearchKey",
            visibleOnly: true,
            limit: 60,
            timeoutSeconds: axMessagingTimeoutSeconds
        ) {
            for el in candidates {
                if let attrs = AXBridgeEngine.copyAttributes(el, includeValue: false, timeoutSeconds: axMessagingTimeoutSeconds) {
                    let title = (attrs.title ?? "").lowercased()
                    let label = (attrs.label ?? "").lowercased()
                    if title.contains(targetModelNeedle) || label.contains(targetModelNeedle) {
                        _ = AXUIElementSetMessagingTimeout(el, axMessagingTimeoutSeconds)
                        if AXUIElementPerformAction(el, kAXPressAction as CFString) == .success {
                            return true
                        }
                    }
                }
            }
        }
        var budget = 900
        func walk(_ el: AXUIElement, depth: Int) -> Bool {
            guard budget > 0, depth <= 10 else { return false }
            budget -= 1
            let role = copyAXString(el, attribute: kAXRoleAttribute as CFString) ?? ""
            if role == "AXMenuItem" || role == "AXButton" || role == "AXRadioButton" {
                let title = (copyAXString(el, attribute: kAXTitleAttribute as CFString) ?? "").lowercased()
                let label = (copyAXString(el, attribute: kAXDescriptionAttribute as CFString) ?? "").lowercased()
                if title.contains(targetModelNeedle) || label.contains(targetModelNeedle) {
                    _ = AXUIElementSetMessagingTimeout(el, axMessagingTimeoutSeconds)
                    if AXUIElementPerformAction(el, kAXPressAction as CFString) == .success {
                        return true
                    }
                }
            }
            if let children = copyAXElements(el, attribute: kAXChildrenAttribute as CFString) {
                for child in children {
                    if walk(child, depth: depth + 1) { return true }
                }
            }
            return false
        }
        for root in roots {
            if walk(root, depth: 0) { return true }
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
        let requireTaskMode = req.require_task_mode ?? true
        let requestedModel = (req.model ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let shouldCheckModel = !requestedModel.isEmpty && requestedModel.lowercased() != "any"
        let state = snapshotRunningGeminiWindows()
        guard state.trusted else {
            return DispatcherResponse(id: id, ok: false, error: "accessibility_not_trusted", result: nil)
        }
        guard state.running else {
            return DispatcherResponse(id: id, ok: false, error: "gemini_not_running", result: nil)
        }
        guard var target = selectWindow(
            windows: state.windows,
            titleContains: req.window_title_contains,
            windowIndex: req.window_index,
            preferIdle: requireIdle
        ) else {
            return DispatcherResponse(id: id, ok: false, error: "target_window_not_found", result: nil)
        }

        if requireTaskMode && target.eval.isAntigravityTab {
            return DispatcherResponse(id: id, ok: false, error: "not_in_gemini_task_mode", result: [
                "window_index": .int(target.index),
                "window_title": .string(target.title),
                "frontmost_before": .string(frontBefore),
            ])
        }

        if requireIdle && target.eval.isGenerating {
            return DispatcherResponse(id: id, ok: false, error: "window_busy", result: [
                "window_index": .int(target.index),
                "window_title": .string(target.title),
                "frontmost_before": .string(frontBefore),
            ])
        }

        if req.new_chat == true {
            guard let newBtnMatch = target.eval.newChatButton, newBtnMatch.refIndex < target.refs.count else {
                return DispatcherResponse(id: id, ok: false, error: "new_chat_button_not_found", result: [
                    "window_index": .int(target.index),
                    "window_title": .string(target.title),
                    "frontmost_before": .string(frontBefore),
                ])
            }
            let newBtn = target.refs[newBtnMatch.refIndex]
            _ = AXUIElementSetMessagingTimeout(newBtn, axMessagingTimeoutSeconds)
            let pressErr = AXUIElementPerformAction(newBtn, kAXPressAction as CFString)
            guard pressErr == .success else {
                return DispatcherResponse(id: id, ok: false, error: "new_chat_press_failed:\(pressErr.rawValue)", result: nil)
            }
            var ready = false
            for attempt in 0..<15 {
                AXBridgeEngine.adaptiveBackoffSleep(attempt: attempt, initialUs: 15_000, maxUs: 100_000)
                if let refreshed = singleWindowSnapshot(target.element, appElement: target.appElement, index: target.index) {
                    target = refreshed
                    if let c = refreshed.eval.composer, c.isEmpty && !refreshed.eval.isGenerating {
                        ready = true
                        break
                    }
                }
            }
            if !ready {
                return DispatcherResponse(id: id, ok: false, error: "new_chat_composer_not_ready", result: [
                    "window_index": .int(target.index),
                    "window_title": .string(target.title),
                    "frontmost_before": .string(frontBefore),
                    "frontmost_after": .string(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""),
                ])
            }
        }

        if shouldCheckModel {
            let needle = requestedModel.lowercased()
            let curModel = (target.eval.modelLabel ?? "").lowercased()
            if !curModel.contains(needle) {
                var switched = false
                if let modelBtnMatch = target.eval.modelButton, modelBtnMatch.refIndex < target.refs.count {
                    let modelBtn = target.refs[modelBtnMatch.refIndex]
                    _ = AXUIElementSetMessagingTimeout(modelBtn, axMessagingTimeoutSeconds)
                    if AXUIElementPerformAction(modelBtn, kAXPressAction as CFString) == .success {
                        usleep(200_000)
                        var menuRoots: [AXUIElement] = [target.element]
                        if let extraWins = copyAXElements(target.appElement, attribute: kAXWindowsAttribute as CFString) {
                            menuRoots.append(contentsOf: extraWins)
                        }
                        if findAndPressModelOption(in: menuRoots, targetModelNeedle: needle) {
                            usleep(250_000)
                            if let refreshed = singleWindowSnapshot(target.element, appElement: target.appElement, index: target.index) {
                                target = refreshed
                                switched = (refreshed.eval.modelLabel ?? "").lowercased().contains(needle)
                            }
                        }
                    }
                }
                if !switched {
                    return DispatcherResponse(
                        id: id,
                        ok: false,
                        error: "model_mismatch",
                        result: [
                            "requested_model": .string(requestedModel),
                            "current_model": target.eval.modelLabel.map { .string($0) } ?? .null,
                            "model_button_found": .bool(target.eval.modelButton != nil),
                            "window_index": .int(target.index),
                            "window_title": .string(target.title),
                            "frontmost_before": .string(frontBefore),
                            "frontmost_after": .string(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""),
                        ]
                    )
                }
            }
        }

        guard let composerMatch = target.eval.composer, composerMatch.refIndex < target.refs.count else {
            return DispatcherResponse(id: id, ok: false, error: "composer_not_found", result: [
                "window_index": .int(target.index),
                "window_title": .string(target.title),
                "frontmost_before": .string(frontBefore),
            ])
        }

        if !composerMatch.isEmpty {
            return DispatcherResponse(id: id, ok: false, error: "composer_not_empty", result: [
                "window_index": .int(target.index),
                "window_title": .string(target.title),
                "composer_value_length": .int(composerMatch.valueLength),
                "frontmost_before": .string(frontBefore),
            ])
        }

        let composerEl = target.refs[composerMatch.refIndex]
        _ = AXUIElementSetMessagingTimeout(composerEl, axMessagingTimeoutSeconds)
        let setErr = AXUIElementSetAttributeValue(composerEl, kAXValueAttribute as CFString, prompt as CFTypeRef)
        usleep(80_000)
        let readbackVal = copyAXString(composerEl, attribute: kAXValueAttribute as CFString) ?? ""
        let trimmedReadback = readbackVal.trimmingCharacters(in: .whitespacesAndNewlines)

        let writeStuck = setErr == .success && !trimmedReadback.isEmpty && (
            trimmedReadback == prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            || readbackVal.contains(String(prompt.prefix(min(32, prompt.count))))
        )
        if !writeStuck {
            let frontAfter = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
            return DispatcherResponse(
                id: id,
                ok: false,
                error: "ax_write_unverified",
                result: [
                    "diagnostic": .object([
                        "stage": .string("set_value"),
                        "ax_error": .int(Int(setErr.rawValue)),
                        "composer_role": .string(composerMatch.role),
                        "composer_identifier": composerMatch.identifier.map { .string($0) } ?? .null,
                        "composer_settable": .bool(composerMatch.isSettable),
                        "readback_length": .int(readbackVal.count),
                    ]),
                    "window_index": .int(target.index),
                    "window_title": .string(target.title),
                    "frontmost_before": .string(frontBefore),
                    "frontmost_after": .string(frontAfter),
                ]
            )
        }

        // Adaptive poll up to ~600ms for send button to become enabled.
        var sendEnabled = false
        var latestSend: GeminiButtonMatch?
        var latestTarget = target
        for attempt in 0..<12 {
            if let refreshed = singleWindowSnapshot(target.element, appElement: target.appElement, index: target.index) {
                latestTarget = refreshed
                latestSend = refreshed.eval.sendButton
                if let s = latestSend, s.enabled, s.refIndex < refreshed.refs.count {
                    sendEnabled = true
                    break
                }
            }
            AXBridgeEngine.adaptiveBackoffSleep(attempt: attempt, initialUs: 10_000, maxUs: 60_000)
        }

        guard sendEnabled, let sendMatch = latestSend, sendMatch.refIndex < latestTarget.refs.count else {
            let frontAfter = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
            let btns = collectControlsSummary(latestTarget.tree, maxCount: 25)
            return DispatcherResponse(
                id: id,
                ok: false,
                error: "ax_write_unverified",
                result: [
                    "diagnostic": .object([
                        "stage": .string("wait_send_enabled"),
                        "composer_role": .string(composerMatch.role),
                        "composer_identifier": composerMatch.identifier.map { .string($0) } ?? .null,
                        "send_button_found": .bool(latestSend != nil),
                        "send_button_enabled": .bool(latestSend?.enabled ?? false),
                        "send_button_actions": .array((latestSend?.actions ?? []).map { .string($0) }),
                        "controls": .array(btns),
                    ]),
                    "window_index": .int(latestTarget.index),
                    "window_title": .string(latestTarget.title),
                    "frontmost_before": .string(frontBefore),
                    "frontmost_after": .string(frontAfter),
                ]
            )
        }

        let sendBtn = latestTarget.refs[sendMatch.refIndex]
        _ = AXUIElementSetMessagingTimeout(sendBtn, axMessagingTimeoutSeconds)
        let pressErr = AXUIElementPerformAction(sendBtn, kAXPressAction as CFString)
        usleep(250_000)
        let after = singleWindowSnapshot(latestTarget.element, appElement: latestTarget.appElement, index: latestTarget.index)
        let composerCleared = after?.eval.composer?.isEmpty ?? false
        let startedGenerating = after?.eval.isGenerating ?? false
        let frontAfter = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""

        if pressErr != .success || (!composerCleared && !startedGenerating) {
            return DispatcherResponse(
                id: id,
                ok: false,
                error: "ax_write_unverified",
                result: [
                    "diagnostic": .object([
                        "stage": .string("press_send"),
                        "press_error": .int(Int(pressErr.rawValue)),
                        "composer_cleared": .bool(composerCleared),
                        "started_generating": .bool(startedGenerating),
                        "send_button_identifier": sendMatch.identifier.map { .string($0) } ?? .null,
                        "send_button_actions": .array(sendMatch.actions.map { .string($0) }),
                    ]),
                    "window_index": .int(latestTarget.index),
                    "window_title": .string(after?.title ?? latestTarget.title),
                    "frontmost_before": .string(frontBefore),
                    "frontmost_after": .string(frontAfter),
                ]
            )
        }

        return DispatcherResponse(
            id: id,
            ok: true,
            error: nil,
            result: [
                "window_index": .int(latestTarget.index),
                "window_title": .string(after?.title ?? latestTarget.title),
                "model_label": after?.eval.modelLabel.map { .string($0) } ?? .null,
                "composer_cleared": .bool(composerCleared),
                "started_generating": .bool(startedGenerating),
                "frontmost_before": .string(frontBefore),
                "frontmost_after": .string(frontAfter),
                "focus_preserved": .bool(frontBefore == frontAfter),
            ]
        )
    }

    nonisolated private static func copyAXString(_ element: AXUIElement, attribute: CFString) -> String? {
        AXBridgeEngine.copyString(element, attribute: attribute)
    }

    nonisolated private static func copyAXElements(_ element: AXUIElement, attribute: CFString) -> [AXUIElement]? {
        AXBridgeEngine.copyElements(element, attribute: attribute)
    }

    nonisolated private static func copyAXActions(_ element: AXUIElement) -> [String] {
        AXBridgeEngine.copyActions(element)
    }

    nonisolated private static func isAXAttributeSettable(_ element: AXUIElement, attribute: CFString) -> Bool {
        AXBridgeEngine.isAttributeSettable(element, attribute: attribute)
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

        guard let attrs = AXBridgeEngine.copyAttributes(
            element,
            includeValue: true,
            timeoutSeconds: axMessagingTimeoutSeconds
        ) else {
            return nil
        }
        let role = attrs.role
        if role == "AXMenuBar" || role == "AXMenu" {
            return nil
        }
        let value = (role == "AXTextArea" || role == "AXTextField" || role == "AXStaticText")
            ? attrs.value
            : nil

        var actions: [String] = []
        var refIndex: Int?
        var settable = false
        if role == "AXButton" || role == "AXPopUpButton" || role == "AXMenuButton" || role == "AXRadioButton" || role == "AXCheckBox" || role == "AXTextArea" || role == "AXTextField" {
            refIndex = refs.count
            refs.append(element)
            if role == "AXTextArea" || role == "AXTextField" {
                settable = isAXAttributeSettable(element, attribute: kAXValueAttribute as CFString)
            } else {
                actions = copyAXActions(element)
            }
        }

        var children: [GeminiAXNode] = []
        var truncated = false
        let axChildren = attrs.children
        if !axChildren.isEmpty {
            if depth >= maxDepth {
                truncated = true
            } else {
                for child in axChildren {
                    if budget <= 0 {
                        truncated = true
                        break
                    }
                    if let snap = snapshotTree(child, depth: depth + 1, maxDepth: maxDepth, budget: &budget, refs: &refs) {
                        children.append(snap)
                    } else if budget <= 0 {
                        truncated = true
                        break
                    }
                }
            }
        }

        return GeminiAXNode(
            role: role,
            subrole: attrs.subrole,
            title: attrs.title,
            label: attrs.label,
            value: value,
            identifier: attrs.identifier,
            enabled: attrs.enabled,
            isSettable: settable,
            actions: actions,
            children: children,
            refIndex: refIndex,
            truncated: truncated
        )
    }
}
#endif
