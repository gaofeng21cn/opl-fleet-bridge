#if os(macOS)
import Foundation

/// Visual state reflected in the macOS menu bar icon so the user can tell at a glance:
/// - pure OPL App (handled by OPL App's own Electron tray when Link menu bar is not active)
/// - OPL Link only (ready / connecting / paused / attention)
/// - OPL App + OPL Link active together
/// - OPL App active with OPL Link remote paused
public enum MenuBarVisualMode: String, Equatable, Sendable {
    case linkOnlyReady
    case linkConnecting
    case linkPaused
    case linkAttention
    case appAndLinkActive
    case appActiveLinkPaused

    public var isAppCooperating: Bool {
        self == .appAndLinkActive || self == .appActiveLinkPaused
    }
}

public struct HostRelayStatus: Codable, Equatable, Sendable {
    public let origin: String
    public let status: String
    public let enabled: Bool?
    public let reasonCode: String?
    public let credentialFilePresent: Bool?
}

public struct HostConfigState: Codable, Equatable, Sendable {
    public let remoteEnabled: Bool
    public let enabledHarnesses: [String]
    public let relayOrigin: String
    public let deskOrigin: String?
    public let desktopAutoConfigure: Bool?
    public let singleIconCooperation: Bool
    public let accountEmail: String?
    public let approvalMode: String?

    public var effectiveApprovalMode: String {
        approvalMode == "manual" ? "manual" : "auto"
    }

    public init(
        remoteEnabled: Bool,
        enabledHarnesses: [String],
        relayOrigin: String,
        singleIconCooperation: Bool,
        accountEmail: String?,
        approvalMode: String? = nil,
        deskOrigin: String? = nil,
        desktopAutoConfigure: Bool? = nil
    ) {
        self.remoteEnabled = remoteEnabled
        self.enabledHarnesses = enabledHarnesses
        self.relayOrigin = relayOrigin
        self.deskOrigin = deskOrigin
        self.desktopAutoConfigure = desktopAutoConfigure
        self.singleIconCooperation = singleIconCooperation
        self.accountEmail = accountEmail
        self.approvalMode = approvalMode
    }
}

public struct HostAccountStatus: Codable, Equatable, Sendable {
    public let signedIn: Bool
    public let email: String?
    public let credentialFilePresent: Bool
    public let oplCliAvailable: Bool
}

public struct HostHarnessItem: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let kind: String
    public let name: String
    public let mode: String
    public let online: Bool
    public let enabled: Bool?
    public let statusDetail: String?
    public let capabilities: [String]?

    public var isEnabled: Bool { enabled ?? true }
    public var isReadOnly: Bool { mode == "readonly" }
}

public struct HostServiceState: Codable, Equatable, Sendable {
    public let installed: Bool
    public let active: Bool
}

public struct HostMenuBarSummary: Codable, Equatable, Sendable {
    public let active: Bool
    public let singleIconCooperation: Bool
    public let hidden: Bool?
    public let pid: Int?
}

public struct HostRecentThread: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String?
    public let name: String?
    public let preview: String?
    public let workspace: String?
    public let status: String?

    public init(
        id: String,
        title: String? = nil,
        name: String? = nil,
        preview: String? = nil,
        workspace: String? = nil,
        status: String? = nil
    ) {
        self.id = id
        self.title = title
        self.name = name
        self.preview = preview
        self.workspace = workspace
        self.status = status
    }

    public var isRunning: Bool {
        guard let raw = status?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        return raw.range(of: #"^(?:running|active|in_progress|inprogress)$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    public var displayTitle: String {
        for candidate in [title, name, preview] {
            if let cleaned = Self.cleanDisplayCandidate(candidate, threadID: id) {
                return cleaned
            }
        }
        if let folder = Self.cleanWorkspaceName(workspace) {
            return "新对话 · \(folder)"
        }
        return "新对话"
    }

    private static func cleanDisplayCandidate(_ raw: String?, threadID: String) -> String? {
        guard let raw else { return nil }
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine
                .replacingOccurrences(of: #"^(?:user|assistant|用户)\s*[:：]\s*"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"^#+\s*"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if isRawSessionIdentifier(line, threadID: threadID) { continue }
            return line
        }
        return nil
    }

    public static func isRawSessionIdentifier(_ value: String, threadID: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if !threadID.isEmpty, trimmed.caseInsensitiveCompare(threadID.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame {
            return true
        }
        if UUID(uuidString: trimmed) != nil {
            return true
        }
        if trimmed.range(
            of: #"^(?:[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}|(?:thread|session|conv|task)[-_:\s]+[0-9a-fA-F]{6,}(?:-[0-9a-fA-F-]{4,})?)$"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        return false
    }

    private static func cleanWorkspaceName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return nil }
        let fullPath = "/" + trimmed
        if fullPath.range(
            of: #"(?:^/(?:private/)?tmp(?:/|$)|^/(?:private/)?var/folders/|/\.opl-scratch(?:/|$)|/scratch(?:/|$)|/Documents/Codex(?:/|$)|/codex-temp-[^/]+$)"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            return nil
        }
        let last = URL(fileURLWithPath: fullPath).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !last.isEmpty, last != "/", !isRawSessionIdentifier(last, threadID: "") else { return nil }
        return last
    }
}

public struct HostOplAppSummary: Codable, Equatable, Sendable {
    public let connected: Bool
    public let runningCount: Int
    public let windowVisible: Bool
    public let recentThreads: [HostRecentThread]
    public let pid: Int?
}

public struct HostPairedDevice: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let createdAt: String
    public let lastSeenAt: String
    public let expiresAt: String
    public let connected: Bool?

    public var isConnected: Bool { connected ?? false }
}

public struct MenuBarHarnessRow: Equatable, Identifiable, Sendable {
    public let id: String
    public let harnessIDs: [String]
    public let name: String
    public let isEnabled: Bool
    public let online: Bool
    public let isReadOnly: Bool
    public let statusLabel: String
}

public struct HostCrossDeskPermissions: Codable, Equatable, Sendable {
    public let screenRecording: Bool?
    public let accessibility: Bool?

    public init(screenRecording: Bool? = nil, accessibility: Bool? = nil) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
    }
}

public struct HostCrossDeskSummary: Codable, Equatable, Sendable {
    public let installed: Bool
    public let selfHosted: Bool
    public let enabled: Bool?
    public let managed: Bool?
    public let running: Bool?
    public let connected: Bool?
    public let legacyPreserved: Bool?
    public let installState: String?
    public let installProgress: Int?
    public let installError: String?
    public let hasManagedPassword: Bool?
    public let permissions: HostCrossDeskPermissions?
    public let serverHost: String?
    public let serverPort: Int?
    public let deviceId: String?

    public init(
        installed: Bool = false,
        selfHosted: Bool = false,
        enabled: Bool? = nil,
        managed: Bool? = nil,
        running: Bool? = nil,
        connected: Bool? = nil,
        legacyPreserved: Bool? = nil,
        installState: String? = nil,
        installProgress: Int? = nil,
        installError: String? = nil,
        hasManagedPassword: Bool? = nil,
        permissions: HostCrossDeskPermissions? = nil,
        serverHost: String? = nil,
        serverPort: Int? = nil,
        deviceId: String? = nil
    ) {
        self.installed = installed
        self.selfHosted = selfHosted
        self.enabled = enabled
        self.managed = managed
        self.running = running
        self.connected = connected
        self.legacyPreserved = legacyPreserved
        self.installState = installState
        self.installProgress = installProgress
        self.installError = installError
        self.hasManagedPassword = hasManagedPassword
        self.permissions = permissions
        self.serverHost = serverHost
        self.serverPort = serverPort
        self.deviceId = deviceId
    }
}

public struct HostDesktopSummary: Codable, Equatable, Sendable {
    public let available: Bool
    public let deviceId: String?
    public let serverHost: String?
    public let configApplied: Bool?
    public let tomlApplied: Bool?
    public let passwordApplied: Bool?
    public let autoConfigured: Bool?
    public let deskUrl: String?
    public let reason: String?
    public let crossdesk: HostCrossDeskSummary?

    public init(
        available: Bool,
        deviceId: String? = nil,
        serverHost: String? = nil,
        configApplied: Bool? = nil,
        tomlApplied: Bool? = nil,
        passwordApplied: Bool? = nil,
        autoConfigured: Bool? = nil,
        deskUrl: String? = nil,
        reason: String? = nil,
        crossdesk: HostCrossDeskSummary? = nil
    ) {
        self.available = available
        self.deviceId = deviceId
        self.serverHost = serverHost
        self.configApplied = configApplied
        self.tomlApplied = tomlApplied
        self.passwordApplied = passwordApplied
        self.autoConfigured = autoConfigured
        self.deskUrl = deskUrl
        self.reason = reason
        self.crossdesk = crossdesk
    }
}

public struct HostStatusSnapshot: Codable, Equatable, Sendable {
    public let running: Bool
    public let ready: Bool?
    public let pid: Int?
    public let dataDir: String
    public let appVersion: String?
    public let appBuild: String?
    public let hostName: String?
    public let direct: String?
    public let remoteEnabled: Bool
    public let relay: HostRelayStatus
    public let config: HostConfigState
    public let account: HostAccountStatus
    public let pairedDevices: Int
    public let devices: [HostPairedDevice]
    public let harnesses: [HostHarnessItem]
    public let service: HostServiceState
    public let menuBar: HostMenuBarSummary?
    public let oplApp: HostOplAppSummary?
    public let desktop: HostDesktopSummary?

    public init(
        running: Bool,
        ready: Bool?,
        pid: Int?,
        dataDir: String,
        appVersion: String?,
        appBuild: String?,
        hostName: String?,
        direct: String?,
        remoteEnabled: Bool,
        relay: HostRelayStatus,
        config: HostConfigState,
        account: HostAccountStatus,
        pairedDevices: Int,
        devices: [HostPairedDevice],
        harnesses: [HostHarnessItem],
        service: HostServiceState,
        menuBar: HostMenuBarSummary?,
        oplApp: HostOplAppSummary?,
        desktop: HostDesktopSummary? = nil
    ) {
        self.running = running
        self.ready = ready
        self.pid = pid
        self.dataDir = dataDir
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.hostName = hostName
        self.direct = direct
        self.remoteEnabled = remoteEnabled
        self.relay = relay
        self.config = config
        self.account = account
        self.pairedDevices = pairedDevices
        self.devices = devices
        self.harnesses = harnesses
        self.service = service
        self.menuBar = menuBar
        self.oplApp = oplApp
        self.desktop = desktop
    }
}

public struct HostPairingPayload: Codable, Equatable, Sendable {
    public let pairingURL: String
    public let hostFingerprint: String?
    public let expiresAt: String
    public let code: String
}

public struct HostAccountAuthResult: Codable, Equatable, Sendable {
    public let status: String
    public let email: String?
    public let tempToken: String?
    public let gatewayAccessToken: String?
    public let gatewayRefreshToken: String?

    public init(
        status: String,
        email: String? = nil,
        tempToken: String? = nil,
        gatewayAccessToken: String? = nil,
        gatewayRefreshToken: String? = nil
    ) {
        self.status = status
        self.email = email
        self.tempToken = tempToken
        self.gatewayAccessToken = gatewayAccessToken
        self.gatewayRefreshToken = gatewayRefreshToken
    }
}

public enum MenuBarStatusLogic {
    public static func deriveVisualMode(
        status: HostStatusSnapshot?,
        isStarting: Bool,
        lastError: String?
    ) -> MenuBarVisualMode {
        guard let status else {
            if isStarting { return .linkConnecting }
            return lastError == nil ? .linkPaused : .linkAttention
        }
        let appConnected = (status.oplApp?.connected == true) && status.config.singleIconCooperation
        let relayStatus = status.relay.status

        if !status.remoteEnabled || relayStatus == "disabled" {
            return appConnected ? .appActiveLinkPaused : .linkPaused
        }
        if appConnected {
            return .appAndLinkActive
        }
        if relayStatus == "account_required" || relayStatus == "error" {
            return .linkAttention
        }
        if relayStatus == "connecting" || relayStatus == "reconnecting" || isStarting {
            return .linkConnecting
        }
        return .linkOnlyReady
    }

    public static func menuBarToolTip(mode: MenuBarVisualMode, runningCount: Int) -> String {
        switch mode {
        case .linkOnlyReady:
            return "OPL Fleet Link · 手机远程已就绪"
        case .linkConnecting:
            return "OPL Fleet Link · 正在建立远程连接"
        case .linkPaused:
            return "OPL Fleet Link · 手机远程已暂停"
        case .linkAttention:
            return "OPL Fleet Link · 需要登录或检查连接"
        case .appAndLinkActive:
            if runningCount > 0 {
                return "One Person Lab + OPL Fleet Link · 手机远程就绪（\(runningCount) 个运行中任务）"
            }
            return "One Person Lab + OPL Fleet Link · 双端协同就绪"
        case .appActiveLinkPaused:
            if runningCount > 0 {
                return "One Person Lab 运行中（\(runningCount) 项）· 手机远程已暂停"
            }
            return "One Person Lab 运行中 · 手机远程已暂停"
        }
    }

    public static func statusSummary(status: HostStatusSnapshot?, isStarting: Bool) -> String {
        guard let status else {
            return isStarting ? "正在唤醒后台服务…" : "后台服务未启动"
        }
        if !status.remoteEnabled || status.relay.status == "disabled" {
            return status.oplApp?.connected == true
                ? "OPL App 运行中 · 手机远程已暂停"
                : "手机远程已暂停"
        }
        if status.relay.status == "account_required" {
            return "请先登录 OPL 账号，或直接使用扫码连接"
        }
        if status.relay.reasonCode == "CONNECTION_REPLACED" {
            return "同身份连接已被另一进程接管，可点击重连"
        }
        if status.relay.status == "error" {
            return "远程连接遇到异常，正在等待恢复"
        }
        if status.relay.status == "connecting" || status.relay.status == "reconnecting" {
            return "正在连接 OPL Link 中继…"
        }
        let onlineHarnesses = displayHarnesses(from: status.harnesses).filter { $0.isEnabled && $0.online }.count
        if status.oplApp?.connected == true {
            return "OPL App 协同中 · \(onlineHarnesses) 个工具可远程控制"
        }
        return "手机远程已就绪 · \(onlineHarnesses) 个工具在线"
    }

    private static let canonicalHarnessOrder = [
        "codex", "claude", "antigravity", "dsh",
        "gemini", "cursor", "opencode", "copilot", "kimi", "qwen"
    ]

    public static func canonicalGroupKey(for item: HostHarnessItem) -> String {
        if item.id == "antigravity-cli" || item.id == "antigravity-desktop" || item.kind == "antigravity" {
            return "antigravity"
        }
        return item.id
    }

    public static func canonicalGroupName(key: String, fallback: String) -> String {
        switch key {
        case "codex": return "Codex"
        case "claude": return "Claude Code"
        case "antigravity": return "Antigravity"
        case "dsh": return "DeepSeek Harness"
        case "opencode": return "OpenCode"
        case "cursor": return "Cursor"
        case "copilot": return "Copilot CLI"
        case "kimi": return "Kimi"
        case "qwen": return "Qwen Code"
        case "gemini": return "Gemini CLI"
        default:
            let trimmed = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed.uppercased() != "AGY", trimmed.uppercased() != "DSH" {
                return trimmed
            }
            return key
        }
    }

    private static func offlineStatusLabel(key: String, detail: String?) -> String {
        switch key {
        case "codex": return "未检测到 Codex CLI 或服务"
        case "claude": return "未检测到 Claude Code CLI"
        case "antigravity": return "未检测到 Antigravity 环境"
        case "dsh": return "未检测到 DeepSeek Harness 环境"
        default:
            if let detail = detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
                return detail
            }
            return "未检测到 \(canonicalGroupName(key: key, fallback: key)) 环境"
        }
    }

    public static func displayHarnesses(from harnesses: [HostHarnessItem]) -> [MenuBarHarnessRow] {
        var order: [String] = []
        var grouped: [String: [HostHarnessItem]] = [:]
        for item in harnesses {
            let key = canonicalGroupKey(for: item)
            if grouped[key] == nil { order.append(key) }
            grouped[key, default: []].append(item)
        }
        let sortedOrder = order.enumerated().sorted { lhs, rhs in
            let lr = canonicalHarnessOrder.firstIndex(of: lhs.element) ?? (100 + lhs.offset)
            let rr = canonicalHarnessOrder.firstIndex(of: rhs.element) ?? (100 + rhs.offset)
            return lr == rr ? lhs.offset < rhs.offset : lr < rr
        }.map(\.element)

        return sortedOrder.compactMap { key -> MenuBarHarnessRow? in
            guard let items = grouped[key], let first = items.first else { return nil }
            let isEnabled = items.contains(where: \.isEnabled)
            let onlineItems = items.filter { $0.isEnabled && $0.online }
            let online = !onlineItems.isEmpty
            let isReadOnly = online && onlineItems.allSatisfy(\.isReadOnly)
            let name = canonicalGroupName(key: key, fallback: first.name)
            let statusLabel: String
            if !isEnabled {
                statusLabel = "已关闭"
            } else if online {
                statusLabel = isReadOnly ? "只读实时监听" : "可远程控制"
            } else {
                statusLabel = offlineStatusLabel(key: key, detail: first.statusDetail)
            }
            return MenuBarHarnessRow(
                id: key,
                harnessIDs: items.map(\.id),
                name: name,
                isEnabled: isEnabled,
                online: online,
                isReadOnly: isReadOnly,
                statusLabel: statusLabel
            )
        }
    }

    public static func harnessDisplayName(_ item: HostHarnessItem) -> String {
        switch item.id {
        case "antigravity-cli": return "Antigravity CLI"
        case "antigravity-desktop": return "Antigravity 桌面版"
        default:
            return canonicalGroupName(key: canonicalGroupKey(for: item), fallback: item.name)
        }
    }

    public static func harnessStatusLabel(_ item: HostHarnessItem) -> String {
        if !item.isEnabled { return "已关闭" }
        if item.online {
            return item.isReadOnly ? "只读实时监听" : "可远程控制"
        }
        return offlineStatusLabel(key: canonicalGroupKey(for: item), detail: item.statusDetail)
    }
}
#endif
