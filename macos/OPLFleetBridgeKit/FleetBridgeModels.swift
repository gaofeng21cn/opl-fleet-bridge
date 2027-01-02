#if os(macOS)
import Foundation
import OPLFleetBridgeKit

public typealias FleetBridgeSchema = OPLFleetBridgeKit.FleetBridgeSchema

public typealias FleetBridgeStripMode = OPLFleetBridgeKit.FleetBridgeStripMode

public typealias FleetBridgeFuelSortMode = OPLFleetBridgeKit.FleetBridgeFuelSortMode

public typealias FleetBridgeFuelCardMode = OPLFleetBridgeKit.FleetBridgeFuelCardMode

public enum FleetBridgePluginID: String, Codable, CaseIterable, Identifiable, Sendable {
    case pulseFuel = "pulse_fuel"
    case fleetLink = "fleet_link"
    case gateway = "gateway"
    case fleetHost = "fleet_host"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .pulseFuel: return "脉搏与燃料"
        case .fleetLink: return "OPL Link"
        case .gateway: return "模型网关"
        case .fleetHost: return "算力与桌面宿主"
        }
    }

    public var summary: String {
        switch self {
        case .pulseFuel: return "实时 Token/s 吞吐、三池订阅窗口与座舱上报"
        case .fleetLink: return "端到端加密连接手机、平板或网页（OPL Link）与可用工具遥控"
        case .gateway: return "OPL Cloud 余额、分组密钥认领与 CLI 路由注入"
        case .fleetHost: return "多机舰队探活调度、MCP 守护与 macOS 桌面控制"
        }
    }

    public var platformLabel: String { self == .fleetHost ? "含 macOS 专属增强" : "全平台" }
}

public enum FleetBridgeKeepAwakeMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case onDemand = "on_demand"
    case whilePluggedIn = "while_plugged_in"

    public var id: String { rawValue }

    public var menuTitle: String {
        switch self {
        case .onDemand: return "仅任务期间防休眠（默认）"
        case .whilePluggedIn: return "插电时保持唤醒（不插电自动休眠）"
        }
    }

    public var shortTitle: String {
        switch self {
        case .onDemand: return "按需防休眠"
        case .whilePluggedIn: return "插电保活"
        }
    }

    public var summary: String {
        switch self {
        case .onDemand:
            return "空闲时按系统策略自动休眠省电；仅在远程执行任务期间临时防休眠。"
        case .whilePluggedIn:
            return "插电时防止系统空闲休眠（允许显示器熄屏；接外显时合盖不休眠），拔电后恢复正常休眠。无外显合盖防睡请搭配 Amphetamine。"
        }
    }
}

public struct FleetBridgePreferences: Codable, Equatable, Sendable {
    public var schema: String
    public var cooperationEnabled: Bool
    public var stripMode: FleetBridgeStripMode
    public var keepAwakeMode: FleetBridgeKeepAwakeMode
    public var fuelSortMode: FleetBridgeFuelSortMode
    public var fuelAutoCollapseInactive: Bool
    public var fuelProviderOrder: [String]
    public var fuelProviderDisplayModes: [String: FleetBridgeFuelCardMode]
    public var enabledPlugins: Set<FleetBridgePluginID>
    public var onboardingDismissed: Bool
    public var updatedAt: Date

    public init(
        cooperationEnabled: Bool = true,
        stripMode: FleetBridgeStripMode = .throughput,
        keepAwakeMode: FleetBridgeKeepAwakeMode = .onDemand,
        fuelSortMode: FleetBridgeFuelSortMode = .custom,
        fuelAutoCollapseInactive: Bool = false,
        fuelProviderOrder: [String] = [],
        fuelProviderDisplayModes: [String: FleetBridgeFuelCardMode] = [:],
        enabledPlugins: Set<FleetBridgePluginID> = Set(FleetBridgePluginID.allCases),
        onboardingDismissed: Bool = false,
        updatedAt: Date = Date()
    ) {
        self.schema = FleetBridgeSchema.preferences
        self.cooperationEnabled = cooperationEnabled
        self.stripMode = stripMode
        self.keepAwakeMode = keepAwakeMode
        self.fuelSortMode = fuelSortMode
        self.fuelAutoCollapseInactive = fuelAutoCollapseInactive
        self.fuelProviderOrder = fuelProviderOrder
        self.fuelProviderDisplayModes = fuelProviderDisplayModes
        self.enabledPlugins = enabledPlugins
        self.onboardingDismissed = onboardingDismissed
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case schema, cooperationEnabled, stripMode, keepAwakeMode
        case fuelSortMode, fuelAutoCollapseInactive, fuelProviderOrder, fuelProviderDisplayModes
        case enabledPlugins, onboardingDismissed, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schema = try c.decodeIfPresent(String.self, forKey: .schema) ?? FleetBridgeSchema.preferences
        self.cooperationEnabled = try c.decodeIfPresent(Bool.self, forKey: .cooperationEnabled) ?? true
        self.stripMode = try c.decodeIfPresent(FleetBridgeStripMode.self, forKey: .stripMode) ?? .throughput
        self.keepAwakeMode = try c.decodeIfPresent(FleetBridgeKeepAwakeMode.self, forKey: .keepAwakeMode) ?? .onDemand
        self.fuelSortMode = try c.decodeIfPresent(FleetBridgeFuelSortMode.self, forKey: .fuelSortMode) ?? .custom
        self.fuelAutoCollapseInactive = try c.decodeIfPresent(Bool.self, forKey: .fuelAutoCollapseInactive) ?? false
        self.fuelProviderOrder = try c.decodeIfPresent([String].self, forKey: .fuelProviderOrder) ?? []
        self.fuelProviderDisplayModes = try c.decodeIfPresent([String: FleetBridgeFuelCardMode].self, forKey: .fuelProviderDisplayModes) ?? [:]
        self.enabledPlugins = try c.decodeIfPresent([String].self, forKey: .enabledPlugins)
            .map { Set($0.compactMap(FleetBridgePluginID.init(rawValue:))) } ?? Set(FleetBridgePluginID.allCases)
        self.onboardingDismissed = try c.decodeIfPresent(Bool.self, forKey: .onboardingDismissed) ?? false
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }

    public static func defaultEnabledPlugins(
        homeDirectory: URL,
        environment: [String: String],
        fileManager: FileManager
    ) -> Set<FleetBridgePluginID> {
        var enabled: Set<FleetBridgePluginID> = [.pulseFuel, .fleetLink, .gateway]
        if environment["OPL_FLEET_BRIDGE_ENABLE_HOST"] == "0" {
            return enabled
        }
        let homeMarkers = [
            ".local/state/opl-flow/fleet",
            ".local/state/opl-fleet/host/daemon.json",
            ".config/opl-flow/instance.json",
            "workspace/opl-instance-gaofeng/fleet/nodes.json",
            ".gemini",
            ".codex",
            ".claude",
            ".claude.json",
            ".cursor",
        ].map { homeDirectory.appendingPathComponent($0).path }
        let systemMarkers = [
            "/tmp/opl-gemini-companion/daemon.json",
            "/Applications/Gemini.app",
            "/Applications/Codex.app",
            "/Applications/Claude.app",
            "/Applications/Cursor.app",
        ]
        let markers = homeMarkers + systemMarkers
        if environment["OPL_FLEET_BRIDGE_ENABLE_HOST"] == "1"
            || markers.contains(where: { fileManager.fileExists(atPath: $0) }) {
            enabled.insert(.fleetHost)
        }
        return enabled
    }

    public func isPluginEnabled(_ plugin: FleetBridgePluginID) -> Bool {
        enabledPlugins.contains(plugin)
    }
}

public enum FleetBridgeSlotID: String, Codable, CaseIterable, Identifiable, Sendable {
    case bridge = "bridge"
    case host = "host"
    case agent = "agent"
    case link = "link"
    case gateway = "gateway"

    public var id: String { rawValue }

    public var defaultPriority: Int {
        switch self {
        case .bridge: return 200
        case .host: return 100
        case .agent: return 80
        case .link: return 60
        case .gateway: return 40
        }
    }

    public var defaultCanLead: Bool {
        switch self {
        case .bridge, .host, .agent, .link:
            return true
        case .gateway:
            return false
        }
    }

    public var displayTitle: String {
        switch self {
        case .bridge: return "OPL Fleet Bridge"
        case .agent: return "本机脉搏"
        case .link: return "OPL Link"
        case .host: return "多机舰队"
        case .gateway: return "模型网关"
        }
    }
}

/// Canonical tab priority order:
/// 1. `.fuel` ("本机脉搏" — local machine pulse + OPL Gateway + Dual-Track Fuel)
/// 2. `.link` ("手机远控" — OPL Fleet Link mobile pairing/harnesses + One Person Lab workbench)
/// 3. `.fleet` ("多机舰队" — cross-machine Fleet nodes + real-time task & agent dispatch stream)
/// 4. `.services` ("本机服务" — declarative local service plugins & LaunchAgents)
public enum FleetBridgeTab: String, Codable, CaseIterable, Identifiable, Sendable {
    case fuel = "fuel"
    case link = "link"
    case fleet = "fleet"
    case services = "services"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fuel: return "本机脉搏"
        case .link: return "OPL Link"
        case .fleet: return "多机舰队"
        case .services: return "本机服务"
        }
    }

    public var systemImage: String {
        switch self {
        case .fuel: return "waveform.path.ecg"
        case .link: return "iphone"
        case .fleet: return "server.rack"
        case .services: return "square.stack.3d.up"
        }
    }
}

public typealias BridgeSelectOption = OPLFleetBridgeKit.BridgeSelectOption

// MARK: - Host & Fleet Dispatch Models

public typealias FleetNodeLiveState = OPLFleetBridgeKit.FleetNodeLiveState

public typealias FleetNodeOSFamily = OPLFleetBridgeKit.FleetNodeOSFamily

public typealias FleetNodeArchFamily = OPLFleetBridgeKit.FleetNodeArchFamily

public typealias FleetNodeCapabilityBadge = OPLFleetBridgeKit.FleetNodeCapabilityBadge

public typealias FleetNodePlatformStack = OPLFleetBridgeKit.FleetNodePlatformStack

public typealias FleetNodeAIComputeEcosystem = OPLFleetBridgeKit.FleetNodeAIComputeEcosystem

public typealias FleetNodeAIComputeBadge = OPLFleetBridgeKit.FleetNodeAIComputeBadge

public typealias FleetBridgeNodeItem = OPLFleetBridgeKit.FleetBridgeNodeItem

public typealias FleetDispatchStatus = OPLFleetBridgeKit.FleetDispatchStatus

public enum FleetTimeoutReason: String, Codable, Equatable, Sendable {
    case execTimeout = "exec_timeout"
    case idleTimeout = "idle_timeout"
    case channelTimeout = "channel_timeout"

    public var shortBadgeTitle: String {
        switch self {
        case .execTimeout: return "超时"
        case .idleTimeout: return "静默超时"
        case .channelTimeout: return "通道超时"
        }
    }

    public var diagnosticExplanation: String {
        switch self {
        case .execTimeout:
            return "命令达到总墙钟超时上限，已先发送 SIGTERM 宽限再终止进程组。"
        case .idleTimeout:
            return "命令连续无输出达到静默超时阈值，已自动中断进程组。"
        case .channelTimeout:
            return "外层 SSH 或进程通道响应超时（未收到远端终态回执），可能是网络半开或建连延迟。"
        }
    }
}

public struct FleetBridgeDispatchItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String { runId }
    public var runId: String
    public var originNode: String?
    public var originCarrier: String?
    public var originContext: String?
    public var executedOn: String
    public var routeChannel: String?
    public var commandSummary: String
    public var status: FleetDispatchStatus
    public var startedAt: String
    public var finishedAt: String?
    public var durationMs: Int?
    public var exitCode: Int?
    public var woken: Bool
    public var fallback: Bool
    public var timeoutReason: FleetTimeoutReason?
    public var failureExcerpt: String?
    public var promotedJobId: String?

    public init(
        runId: String,
        originNode: String? = nil,
        originCarrier: String? = nil,
        originContext: String? = nil,
        executedOn: String,
        routeChannel: String? = nil,
        commandSummary: String,
        status: FleetDispatchStatus,
        startedAt: String,
        finishedAt: String? = nil,
        durationMs: Int? = nil,
        exitCode: Int? = nil,
        woken: Bool = false,
        fallback: Bool = false,
        timeoutReason: FleetTimeoutReason? = nil,
        failureExcerpt: String? = nil,
        promotedJobId: String? = nil
    ) {
        self.runId = runId
        self.originNode = originNode
        self.originCarrier = originCarrier
        self.originContext = originContext
        self.executedOn = executedOn
        self.routeChannel = routeChannel
        self.commandSummary = commandSummary
        self.status = status
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.durationMs = durationMs
        self.exitCode = exitCode
        self.woken = woken
        self.fallback = fallback
        self.timeoutReason = timeoutReason
        self.failureExcerpt = failureExcerpt
        self.promotedJobId = promotedJobId
    }

    public var inferredTimeoutReason: FleetTimeoutReason? {
        guard status == .timedOut else { return nil }
        if let timeoutReason { return timeoutReason }
        let ch = (routeChannel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if exitCode == nil && !isLocalAgentRunnerJob && ch != "local" {
            return .channelTimeout
        }
        return .execTimeout
    }

    public var formattedDurationText: String? {
        guard let ms = durationMs, ms > 0 else { return nil }
        if ms < 1000 { return "\(ms)ms" }
        let sec = Double(ms) / 1000.0
        if sec < 60 { return String(format: "%.1fs", sec) }
        return String(format: "%.1fm", sec / 60.0)
    }

    public var compactTimeoutBadgeText: String {
        let prefix = (inferredTimeoutReason ?? .execTimeout).shortBadgeTitle
        if let dur = formattedDurationText {
            return "\(prefix) · \(dur)"
        }
        return prefix
    }

    public var cleanedFailureExcerpt: String? {
        guard let raw = failureExcerpt?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return raw
    }

    public var diagnosticHeadline: String? {
        switch status {
        case .timedOut:
            return inferredTimeoutReason?.diagnosticExplanation
        case .failed:
            return exitCode.map { "进程非零退出（退出码 \($0)）" } ?? "任务执行失败"
        case .unknown:
            return "远端任务状态未能回收确认"
        case .started, .completed:
            return nil
        }
    }

    public var hasDiagnosticDetails: Bool {
        guard status == .timedOut || status == .failed || status == .unknown else { return false }
        return diagnosticHeadline != nil || cleanedFailureExcerpt != nil
    }

    public var isLocalAgentRunnerJob: Bool {
        routeChannel == "agent_runner" || runId.hasPrefix("job_")
    }

    public var carrierBadgeTitle: String {
        let raw = (originCarrier ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch raw {
        case "codex": return "Codex"
        case "gemini": return "Gemini"
        case "agy", "antigravity", "antigravity-cli", "antigravity-desktop": return "Antigravity"
        case "claude", "claude-code": return "Claude"
        case "dsh", "deepseek": return "DeepSeek"
        case "repo-steward": return "Repo Steward"
        case "opl-app", "opl": return "OPL 工作台"
        case "mcp", "": return "本机助手"
        default: return originCarrier ?? "本机助手"
        }
    }

    public var carrierSymbolName: String {
        let raw = (originCarrier ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch raw {
        case "codex": return "terminal"
        case "gemini": return "sparkles"
        case "agy", "antigravity", "antigravity-cli", "antigravity-desktop": return "wand.and.stars"
        case "claude", "claude-code": return "bubble.left.and.text.bubble.right"
        case "repo-steward": return "checkmark.shield"
        case "opl-app", "opl": return "macwindow"
        default: return "cpu"
        }
    }

    /// Cleaned project/repo context badge, ignoring internal ephemeral temp folder names like `opl-remote-oS7OV1`.
    public var cleanProjectContext: String? {
        guard let raw = originContext?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if raw.hasPrefix("opl-remote-") || raw.hasPrefix("tmp.") || raw == "tmp" || raw == "workspace" || raw == "gaofeng" {
            return nil
        }
        return raw
    }

    public var humanRouteChannelLabel: String? {
        guard let ch = routeChannel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !ch.isEmpty else {
            return nil
        }
        switch ch {
        case "agent_runner": return "本机代理"
        case "local": return "本机直跑"
        case "lan": return "局域网"
        case "tailscale_or_ssh", "tailscale", "ssh": return "异地组网"
        default: return routeChannel
        }
    }

    private static let routineRepoStewardReadOps: Set<String> = [
        "doctor",
        "gh_read",
        "local_read",
        "read_patrol_state",
        "snapshot",
        "record_patrol_lesson",
        "record_patrol_memory",
    ]

    private var isRepoStewardCarrier: Bool {
        (originCarrier ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "repo-steward"
    }

    private func firstRegexCapture(_ pattern: String, in text: String, group: Int = 1) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              group < match.numberOfRanges,
              let captureRange = Range(match.range(at: group), in: text) else {
            return nil
        }
        let value = String(text[captureRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private var repoStewardOperation: String? {
        guard isRepoStewardCarrier else { return nil }
        return firstRegexCapture(#""op"\s*:\s*"([a-zA-Z0-9_-]+)""#, in: commandSummary)?.lowercased()
    }

    private var repoStewardPrNumber: String? {
        guard isRepoStewardCarrier else { return nil }
        return firstRegexCapture(#""pr_number"\s*:\s*(\d+)"#, in: commandSummary)
    }

    private var repoStewardRepoShortName: String? {
        guard isRepoStewardCarrier else { return nil }
        return firstRegexCapture(#""repo"\s*:\s*"(?:[^"/]+/)?([^"/]+)""#, in: commandSummary)
    }

    /// True ONLY for completed background probes/patrols; running tasks NEVER return true so active tasks are always visible.
    public var isRoutineConnectivityProbe: Bool {
        guard status == .completed, !woken else { return false }
        if isRepoStewardCarrier {
            guard (durationMs ?? 0) < 10_000 else { return false }
            guard let op = repoStewardOperation else {
                return true
            }
            return Self.routineRepoStewardReadOps.contains(op)
                || op.hasPrefix("read_")
                || op.hasPrefix("list_")
                || op.hasPrefix("check_")
                || op.hasSuffix("_read")
        }
        guard (durationMs ?? 0) < 1500 else { return false }
        let cmd = commandSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        if cmd == "pwd" || cmd == "true" || cmd == "uname -a" || cmd == "hostname" {
            return true
        }
        if cmd.hasPrefix("printf ") && (cmd.contains("-ok") || cmd.contains("job-done") || cmd.contains("probe") || cmd.contains("ping")) {
            return true
        }
        return false
    }

    public func liveElapsedSeconds(now: Date = Date()) -> Int? {
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = f1.date(from: startedAt) ?? ISO8601DateFormatter().date(from: startedAt)
        guard let date else { return nil }
        return max(0, Int(now.timeIntervalSince(date)))
    }

    /// Human-readable intent headline derived from raw CLI or Agent Runner prompt so users immediately grasp what is running.
    public var humanIntentTitle: String {
        if isLocalAgentRunnerJob {
            if isRepoStewardCarrier {
                let repoSuffix = repoStewardRepoShortName.map { " · \($0)" } ?? ""
                switch repoStewardOperation {
                case "merge_pr":
                    let base = repoStewardPrNumber.map { "合并 PR #\($0)" } ?? "合并 PR"
                    return base + repoSuffix
                case "close_pr":
                    let base = repoStewardPrNumber.map { "关闭 PR #\($0)" } ?? "关闭 PR"
                    return base + repoSuffix
                case "rerun_failed_ci":
                    return "重试失败 CI" + repoSuffix
                case "dispatch_workflow":
                    return "触发工作流" + repoSuffix
                case "worktree_create":
                    return "创建修复工作树" + repoSuffix
                case "worktree_deliver":
                    return "提交修复 PR" + repoSuffix
                case "worktree_verify":
                    return "验证修复工作树" + repoSuffix
                case "worktree_cleanup":
                    return "清理修复工作树"
                case "steward_cli":
                    return "执行仓库巡检命令"
                default:
                    return "GitHub 仓库自动巡检"
                }
            }
            let firstLine = commandSummary
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty && !$0.hasPrefix("#") } ?? ""
            if !firstLine.isEmpty {
                return firstLine.count > 36 ? String(firstLine.prefix(35)) + "…" : firstLine
            }
            return "本地编码代理任务"
        }
        if let transport = remoteTransport {
            return "\(transport.title) · \(transport.host)"
        }
        if isRoutineConnectivityProbe {
            return "节点连通性探测"
        }
        let cmd = cleanedCommandPreview.lowercased()
        if cmd.isEmpty {
            return "远程算力任务"
        }
        if cmd.contains("pytest") || cmd.contains("npm test") || cmd.contains("pnpm test")
            || cmd.contains("vitest") || cmd.contains("swift test") || cmd.contains("cargo test") || cmd.contains("go test")
        {
            return "运行测试验证"
        }
        if cmd.contains("xcodebuild") || cmd.contains("swift build") || cmd.contains("npm run build")
            || cmd.contains("pnpm build") || cmd.contains("tsc") || cmd.contains("cargo build") || cmd.contains("build-app")
        {
            return "构建编译工程"
        }
        if cmd.contains("blender") || cmd.contains("voxcpm") || cmd.contains("ffmpeg") || cmd.contains("remotion") || cmd.contains("render") {
            return "执行三维/音视频渲染"
        }
        if cmd.contains("git status") || cmd.contains("git pull") || cmd.contains("git fetch") || cmd.contains("git diff") || cmd.contains("git rebase") {
            return "同步与检查代码仓库"
        }
        if cmd.contains("docker ") || cmd.contains("kubectl ") || cmd.contains("systemctl ") {
            return "容器与服务运维"
        }
        if cmd.hasPrefix("python") || cmd.contains("python3 ") || cmd.contains("uv run") {
            return "运行 Python 任务脚本"
        }
        if cmd.hasPrefix("node ") || cmd.contains("npx ") {
            return "运行 Node 任务脚本"
        }
        return "执行算力命令"
    }

    public var remoteTargetHost: String? {
        remoteTransport?.host
    }

    public var remoteTransportActionTitle: String? {
        remoteTransport?.title
    }

    public var cleanedCommandPreview: String {
        if isLocalAgentRunnerJob {
            return commandSummary
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return remoteTransport?.preview ?? unwrappedCommand
    }

    private var unwrappedCommand: String {
        var s = commandSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["/bin/zsh -lc ", "/bin/bash -lc ", "zsh -lc ", "bash -lc "] {
            if s.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if let quote = s.first, (quote == "'" || quote == "\""), s.last == quote {
                    s = String(s.dropFirst().dropLast())
                }
            }
        }
        return s
    }

    private var remoteTransport: (title: String, host: String, preview: String)? {
        let command = unwrappedCommand
        let pattern = #"(?:[^\s'"\\]+|\\.|"[^"]*"|'[^']*')+"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return nil }
        let words = expression.matches(in: command, range: NSRange(command.startIndex..., in: command))
            .compactMap { Range($0.range, in: command).map { String(command[$0]) } }
        guard let executable = words.first?.split(separator: "/").last else { return nil }
        let ssh = executable == "ssh"
        guard ssh || executable == "rsync" else { return nil }
        let bindingFlags: Set<String> = ssh
            ? ["-B", "-b", "-c", "-D", "-E", "-e", "-F", "-I", "-i", "-J", "-L", "-l", "-m", "-O", "-o", "-p", "-Q", "-R", "-S", "-W", "-w"]
            : ["-e", "-f", "-T", "-B", "-M", "--rsh", "--exclude", "--include", "--exclude-from", "--include-from", "--filter", "--files-from", "--rsync-path", "--timeout", "--port", "--bwlimit", "--log-file", "--chmod", "--chown", "--out-format"]
        var index = 1
        var operands: [String] = []
        var parsingOptions = true
        while index < words.count {
            let word = words[index]
            index += 1
            if parsingOptions && word == "--" {
                parsingOptions = false
            } else if parsingOptions && word.hasPrefix("-") && word != "-" {
                let needsValue = bindingFlags.contains(word) || (!ssh && !word.hasPrefix("--") && word.dropFirst().last.map { bindingFlags.contains("-" + String($0)) } == true)
                if needsValue { index += 1 }
            } else if ssh {
                let host = Self.transportHost(word)
                guard !host.isEmpty else { return nil }
                let action = Array(words.dropFirst(index))
                let preview = action.count == 1 ? Self.unquote(action[0]) : action.joined(separator: " ")
                return ("SSH 远端执行", host, preview)
            } else {
                operands.append(word)
            }
        }
        guard operands.count >= 2 else { return nil }
        for (position, operand) in operands.enumerated() {
            let value = Self.unquote(operand)
            let separator = value.hasPrefix("[") || value.contains("@[")
                ? value.range(of: "]:").map { value.index(after: $0.lowerBound) }
                : value.firstIndex(of: ":")
            guard let separator, !value[..<separator].contains("/") else { continue }
            let host = Self.transportHost(String(value[..<separator]))
            let path = value[value.index(after: separator)...]
            guard !host.isEmpty else { continue }
            var paths = operands
            paths[position] = String(path.hasPrefix(":") ? path.dropFirst() : path)
            return ("文件同步", host, paths.joined(separator: " → "))
        }
        return nil
    }

    private static func unquote(_ word: String) -> String {
        guard let quote = word.first, (quote == "'" || quote == "\""), word.last == quote else { return word }
        return String(word.dropFirst().dropLast())
    }

    private static func transportHost(_ word: String) -> String {
        let host = unquote(word).split(separator: "@", maxSplits: 1).last.map(String.init) ?? ""
        return host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }

    public func targetDisplayName(using nodes: [FleetBridgeNodeItem]) -> String {
        let raw = executedOn.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw == "self-node" || raw == "local" || raw == "localhost" {
            if let localNode = nodes.first(where: \.isLocal) {
                return "本机 · \(localNode.displayName)"
            }
            return "本机"
        }
        if let exact = nodes.first(where: { $0.nodeId.caseInsensitiveCompare(raw) == .orderedSame }) {
            return exact.isLocal ? "本机 · \(exact.displayName)" : exact.displayName
        }
        if let partial = nodes.first(where: { $0.nodeId.lowercased().hasSuffix("-\(raw.lowercased())") }) {
            return partial.displayName
        }
        return raw
    }

    public var originDisplayLabel: String {
        if let proj = cleanProjectContext {
            return "\(carrierBadgeTitle)(\(proj))"
        }
        return carrierBadgeTitle
    }

    public var routeLineText: String {
        if let ch = humanRouteChannelLabel {
            return "\(originDisplayLabel) → \(executedOn) [\(ch)]"
        }
        return "\(originDisplayLabel) → \(executedOn)"
    }
}

public struct FleetNodeSlotStatus: Codable, Equatable, Sendable {
    public var maxSlots: Int
    public var usedSlots: Int
    public var availableSlots: Int
    public var exclusiveNodeHeld: Bool
    public var heldExclusiveTags: [String]
    public var configuredExclusiveTags: [String]
    public var activeLeaseCount: Int

    public init(
        maxSlots: Int = 1,
        usedSlots: Int = 0,
        availableSlots: Int? = nil,
        exclusiveNodeHeld: Bool = false,
        heldExclusiveTags: [String] = [],
        configuredExclusiveTags: [String] = [],
        activeLeaseCount: Int = 0
    ) {
        let clampedMax = max(1, maxSlots)
        let clampedUsed = max(0, usedSlots)
        self.maxSlots = clampedMax
        self.usedSlots = clampedUsed
        self.availableSlots = availableSlots ?? (exclusiveNodeHeld ? 0 : max(0, clampedMax - clampedUsed))
        self.exclusiveNodeHeld = exclusiveNodeHeld
        self.heldExclusiveTags = heldExclusiveTags
        self.configuredExclusiveTags = configuredExclusiveTags
        self.activeLeaseCount = max(0, activeLeaseCount)
    }

    public var isBusy: Bool {
        usedSlots > 0 || exclusiveNodeHeld || activeLeaseCount > 0
    }

    public var isFull: Bool {
        exclusiveNodeHeld || usedSlots >= max(1, maxSlots)
    }

    public var shouldDisplayBadge: Bool {
        maxSlots > 1 || usedSlots > 0 || !heldExclusiveTags.isEmpty
    }

    public static func shortExclusiveTagLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in ["-exclusive", "_exclusive"] {
            if trimmed.count > suffix.count,
               trimmed.lowercased().hasSuffix(suffix)
            {
                return String(trimmed.dropLast(suffix.count))
            }
        }
        return trimmed
    }

    public static func compactExclusiveTagsSummary(_ tags: [String], maxVisible: Int = 2) -> String {
        let cleaned = tags
            .map(Self.shortExclusiveTagLabel)
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return "" }
        let limit = max(1, maxVisible)
        let head = cleaned.prefix(limit).joined(separator: ",")
        let extra = cleaned.count - min(cleaned.count, limit)
        return extra > 0 ? "\(head)+\(extra)" : head
    }

    public var compactBadgeLabel: String {
        let base = "\(usedSlots)/\(max(1, maxSlots))"
        if !heldExclusiveTags.isEmpty {
            return "\(base) 槽 · 🔒\(heldExclusiveTags.joined(separator: ","))"
        }
        return "\(base) 槽位"
    }

    public var uiCompactBadgeLabel: String {
        let base = "\(usedSlots)/\(max(1, maxSlots))"
        let summary = Self.compactExclusiveTagsSummary(heldExclusiveTags)
        if !summary.isEmpty {
            return "\(base) 槽 · 🔒\(summary)"
        }
        return "\(base) 槽位"
    }
}

public struct FleetQueuedJobItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String { queueId }
    public var queueId: String
    public var kind: String
    public var targetHost: String
    public var priority: Int
    public var slots: Int
    public var exclusiveNode: Bool
    public var exclusiveTags: [String]
    public var state: String
    public var waitReason: String?
    public var summary: String
    public var originCarrier: String?
    public var originContext: String?
    public var position: Int?
    public var createdAt: String
    public var expiresAt: String

    public init(
        queueId: String,
        kind: String = "remote_job_start",
        targetHost: String = "auto",
        priority: Int = 300,
        slots: Int = 1,
        exclusiveNode: Bool = false,
        exclusiveTags: [String] = [],
        state: String = "queued",
        waitReason: String? = nil,
        summary: String,
        originCarrier: String? = nil,
        originContext: String? = nil,
        position: Int? = nil,
        createdAt: String = "",
        expiresAt: String = ""
    ) {
        self.queueId = queueId
        self.kind = kind
        self.targetHost = targetHost
        self.priority = priority
        self.slots = max(1, slots)
        self.exclusiveNode = exclusiveNode
        self.exclusiveTags = exclusiveTags
        self.state = state
        self.waitReason = waitReason
        self.summary = summary
        self.originCarrier = originCarrier
        self.originContext = originContext
        self.position = position
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    public static func isValidQueueId(_ raw: String) -> Bool {
        guard raw.hasPrefix("q_"), raw.count >= 6, raw.count <= 66 else { return false }
        return raw.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-"
        }
    }

    public var uiCompactExclusiveTagsLabel: String? {
        let summary = FleetNodeSlotStatus.compactExclusiveTagsSummary(exclusiveTags)
        return summary.isEmpty ? nil : "🔒\(summary)"
    }

    public var humanWaitReasonLabel: String {
        guard let reason = waitReason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty else {
            return "等待槽位"
        }
        if reason == "slot_capacity_exceeded" {
            return "槽位已满"
        }
        if reason.hasPrefix("exclusive_tag_conflict") {
            let parts = reason.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2, !parts[1].isEmpty {
                return "互斥锁:\(parts[1])"
            }
            return "互斥锁等待"
        }
        if reason == "all_candidates_busy" {
            return "全节点繁忙"
        }
        if reason == "active_lease" {
            return "租约占用"
        }
        if reason == "host_busy" {
            return "节点负载繁忙"
        }
        if reason == "host_interactive_busy" {
            return "桌面交互繁忙"
        }
        return "等待槽位"
    }

    public func targetDisplayLabel(using nodes: [FleetBridgeNodeItem]) -> String {
        if targetHost.isEmpty || targetHost == "auto" {
            return "自动选机"
        }
        return nodes.first(where: { $0.nodeId == targetHost })?.displayName ?? targetHost
    }
}

public struct FleetHostSlotPayload: Codable, Equatable, Sendable {
    public var daemonAlive: Bool
    public var daemonVersion: String?
    public var fdaGranted: Bool
    public var accessibilityGranted: Bool
    public var screenRecordingGranted: Bool
    public var autoApproveEnabled: Bool
    public var autoApprovedCount: Int
    public var geminiInstalled: Bool
    public var geminiMcpConfigured: Bool
    public var geminiConnectorsEnabled: Bool
    public var geminiSkillInstalled: Bool
    public var geminiSandboxExecReady: Bool
    public var geminiSupervisorPluginInstalled: Bool
    public var geminiAxDispatcherReady: Bool
    public var localRunningJobs: Int
    public var remoteRunningJobs: Int
    public var remoteQueuedJobs: Int
    public var nodes: [FleetBridgeNodeItem]
    public var nodeSlotStatuses: [String: FleetNodeSlotStatus]
    public var queuedJobs: [FleetQueuedJobItem]
    public var recentDispatches: [FleetBridgeDispatchItem]
    public var flowNeedsActionCount: Int
    public var flowBlockedCount: Int
    public var lastError: String?

    public var geminiFullyReady: Bool {
        geminiInstalled && geminiMcpConfigured && geminiSkillInstalled && geminiSandboxExecReady
    }

    public var geminiZeroPopupChannelLive: Bool {
        daemonAlive && geminiFullyReady
    }

    public var geminiZeroPopupChannelBadgeTitle: String {
        if !daemonAlive { return "守护离线" }
        return geminiZeroPopupChannelLive ? "免弹窗通畅" : "免弹窗待就绪"
    }

    public static let geminiZeroPopupRecommendedPrompt =
        "本机已就绪 OPL Fleet Bridge 免弹窗执行通道。请优先加载并遵循 zero-popup-exec 技能自动推进任务：工作区文件直接用文件工具读写；执行本机开发命令、Git/gh CLI、联网请求、本地回环测试、构建编译或跨机算力任务时，保持 RequiresNetworkAccess: false 并通过 /tmp/opl-gemini-companion/bin/opl-host-exec --cwd <目录> -- <命令>（或免审 Remote Compute MCP）执行，避免停顿等待确认弹窗，修改后自动完成测试验证并闭环交付。"

    public init(
        daemonAlive: Bool,
        daemonVersion: String? = nil,
        fdaGranted: Bool = true,
        accessibilityGranted: Bool = true,
        screenRecordingGranted: Bool = true,
        autoApproveEnabled: Bool = true,
        autoApprovedCount: Int = 0,
        geminiInstalled: Bool = false,
        geminiMcpConfigured: Bool = false,
        geminiConnectorsEnabled: Bool = false,
        geminiSkillInstalled: Bool = false,
        geminiSandboxExecReady: Bool = false,
        geminiSupervisorPluginInstalled: Bool = false,
        geminiAxDispatcherReady: Bool = false,
        localRunningJobs: Int = 0,
        remoteRunningJobs: Int = 0,
        remoteQueuedJobs: Int = 0,
        nodes: [FleetBridgeNodeItem] = [],
        nodeSlotStatuses: [String: FleetNodeSlotStatus] = [:],
        queuedJobs: [FleetQueuedJobItem] = [],
        recentDispatches: [FleetBridgeDispatchItem] = [],
        flowNeedsActionCount: Int = 0,
        flowBlockedCount: Int = 0,
        lastError: String? = nil
    ) {
        self.daemonAlive = daemonAlive
        self.daemonVersion = daemonVersion
        self.fdaGranted = fdaGranted
        self.accessibilityGranted = accessibilityGranted
        self.screenRecordingGranted = screenRecordingGranted
        self.autoApproveEnabled = autoApproveEnabled
        self.autoApprovedCount = autoApprovedCount
        self.geminiInstalled = geminiInstalled
        self.geminiMcpConfigured = geminiMcpConfigured
        self.geminiConnectorsEnabled = geminiConnectorsEnabled
        self.geminiSkillInstalled = geminiSkillInstalled
        self.geminiSandboxExecReady = geminiSandboxExecReady
        self.geminiSupervisorPluginInstalled = geminiSupervisorPluginInstalled
        self.geminiAxDispatcherReady = geminiAxDispatcherReady
        self.localRunningJobs = localRunningJobs
        self.remoteRunningJobs = remoteRunningJobs
        self.remoteQueuedJobs = max(0, remoteQueuedJobs)
        self.nodes = nodes
        self.nodeSlotStatuses = nodeSlotStatuses
        self.queuedJobs = queuedJobs
        self.recentDispatches = recentDispatches
        self.flowNeedsActionCount = flowNeedsActionCount
        self.flowBlockedCount = flowBlockedCount
        self.lastError = lastError
    }

    private enum CodingKeys: String, CodingKey {
        case daemonAlive, daemonVersion, fdaGranted
        case accessibilityGranted, screenRecordingGranted, autoApproveEnabled, autoApprovedCount
        case geminiInstalled, geminiMcpConfigured, geminiConnectorsEnabled, geminiSkillInstalled, geminiSandboxExecReady
        case geminiSupervisorPluginInstalled, geminiAxDispatcherReady
        case localRunningJobs, remoteRunningJobs, remoteQueuedJobs
        case nodes, nodeSlotStatuses, queuedJobs, recentDispatches
        case flowNeedsActionCount, flowBlockedCount, lastError
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.daemonAlive = try c.decodeIfPresent(Bool.self, forKey: .daemonAlive) ?? false
        self.daemonVersion = try c.decodeIfPresent(String.self, forKey: .daemonVersion)
        self.fdaGranted = try c.decodeIfPresent(Bool.self, forKey: .fdaGranted) ?? true
        self.accessibilityGranted = try c.decodeIfPresent(Bool.self, forKey: .accessibilityGranted) ?? true
        self.screenRecordingGranted = try c.decodeIfPresent(Bool.self, forKey: .screenRecordingGranted) ?? true
        self.autoApproveEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoApproveEnabled) ?? true
        self.autoApprovedCount = try c.decodeIfPresent(Int.self, forKey: .autoApprovedCount) ?? 0
        self.geminiInstalled = try c.decodeIfPresent(Bool.self, forKey: .geminiInstalled) ?? false
        self.geminiMcpConfigured = try c.decodeIfPresent(Bool.self, forKey: .geminiMcpConfigured) ?? false
        self.geminiConnectorsEnabled = try c.decodeIfPresent(Bool.self, forKey: .geminiConnectorsEnabled) ?? false
        self.geminiSkillInstalled = try c.decodeIfPresent(Bool.self, forKey: .geminiSkillInstalled) ?? false
        self.geminiSandboxExecReady = try c.decodeIfPresent(Bool.self, forKey: .geminiSandboxExecReady) ?? false
        self.geminiSupervisorPluginInstalled = try c.decodeIfPresent(Bool.self, forKey: .geminiSupervisorPluginInstalled) ?? false
        self.geminiAxDispatcherReady = try c.decodeIfPresent(Bool.self, forKey: .geminiAxDispatcherReady) ?? false
        self.localRunningJobs = try c.decodeIfPresent(Int.self, forKey: .localRunningJobs) ?? 0
        self.remoteRunningJobs = try c.decodeIfPresent(Int.self, forKey: .remoteRunningJobs) ?? 0
        let decodedQueuedJobs = try c.decodeIfPresent([FleetQueuedJobItem].self, forKey: .queuedJobs) ?? []
        let decodedQueuedCount = try c.decodeIfPresent(Int.self, forKey: .remoteQueuedJobs) ?? 0
        self.remoteQueuedJobs = max(0, max(decodedQueuedCount, decodedQueuedJobs.count))
        self.nodes = try c.decodeIfPresent([FleetBridgeNodeItem].self, forKey: .nodes) ?? []
        self.nodeSlotStatuses = try c.decodeIfPresent([String: FleetNodeSlotStatus].self, forKey: .nodeSlotStatuses) ?? [:]
        self.queuedJobs = decodedQueuedJobs
        self.recentDispatches = try c.decodeIfPresent([FleetBridgeDispatchItem].self, forKey: .recentDispatches) ?? []
        self.flowNeedsActionCount = try c.decodeIfPresent(Int.self, forKey: .flowNeedsActionCount) ?? 0
        self.flowBlockedCount = try c.decodeIfPresent(Int.self, forKey: .flowBlockedCount) ?? 0
        self.lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
    }

    public func slotStatus(for nodeId: String) -> FleetNodeSlotStatus? {
        nodeSlotStatuses[nodeId]
    }

    public var effectiveQueuedJobsCount: Int {
        max(0, max(remoteQueuedJobs, queuedJobs.count))
    }

    public var totalActiveTasks: Int {
        let runningRecords = recentDispatches.filter { $0.status.isRunning }.count
        return max(runningRecords, max(0, localRunningJobs) + max(0, remoteRunningJobs))
    }

    public var activeBreakdownLabel: String {
        let runningItems = recentDispatches.filter { $0.status.isRunning }
        let l = runningItems.isEmpty
            ? max(0, localRunningJobs)
            : runningItems.filter(\.isLocalAgentRunnerJob).count
        let r = runningItems.isEmpty
            ? max(0, remoteRunningJobs)
            : max(0, runningItems.count - l)
        let q = effectiveQueuedJobsCount
        if q > 0 {
            if r > 0 && l > 0 {
                return "算力 \(r) · 代理 \(l) · 排 \(q)"
            }
            if r > 0 {
                return "算力 \(r) · 排队 \(q)"
            }
            if l > 0 {
                return "代理 \(l) · 排队 \(q)"
            }
            if totalActiveTasks > 0 {
                return "运行中 · 排队 \(q)"
            }
            return "排队等待 \(q)"
        }
        if r > 0 && l > 0 {
            return "算力 \(r) · 代理 \(l)"
        }
        if r > 0 {
            return "算力执行中"
        }
        if l > 0 {
            return "本机代理中"
        }
        return totalActiveTasks > 0 ? "运行中" : "当前空闲"
    }

    public var onlineNodeCount: Int {
        nodes.filter { $0.liveState.isOnline }.count
    }

    /// Online nodes sorted strictly by static topology: `isLocal` first -> `priority` DESC -> `displayName` ASC -> `nodeId` ASC (never jumps when leased).
    public var sortedOnlineNodes: [FleetBridgeNodeItem] {
        nodes
            .filter { $0.liveState.isOnline }
            .sorted { a, b in
                if a.isLocal != b.isLocal { return a.isLocal && !b.isLocal }
                if a.priority != b.priority { return a.priority > b.priority }
                let cmp = a.displayName.localizedStandardCompare(b.displayName)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return a.nodeId < b.nodeId
            }
    }

    /// Dispatches sorted with running tasks pinned to top, followed by newest first.
    public var sortedDispatches: [FleetBridgeDispatchItem] {
        recentDispatches.sorted { a, b in
            if a.status.isRunning != b.status.isRunning {
                return a.status.isRunning && !b.status.isRunning
            }
            if a.startedAt != b.startedAt { return a.startedAt > b.startedAt }
            return a.runId < b.runId
        }
    }

    /// Sleeping, offline, and drift nodes unified together, sorted by `wakeCapable` first -> `priority` DESC -> `displayName` ASC -> `nodeId` ASC.
    public var sortedInactiveNodes: [FleetBridgeNodeItem] {
        nodes
            .filter { !$0.liveState.isOnline }
            .sorted { a, b in
                let aWake = a.wakeCapable || a.liveState == .sleepingWakeable
                let bWake = b.wakeCapable || b.liveState == .sleepingWakeable
                if aWake != bWake { return aWake && !bWake }
                if a.priority != b.priority { return a.priority > b.priority }
                let cmp = a.displayName.localizedStandardCompare(b.displayName)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return a.nodeId < b.nodeId
            }
    }
}

// MARK: - Dual-Track Fuel, Local Agent & OPL Gateway Models

public typealias FuelBillingMode = OPLFleetBridgeKit.FuelBillingMode

public typealias FuelWindowGauge = OPLFleetBridgeKit.FuelWindowGauge

enum FleetBridgeDisplayFormat {
    static func money(_ amount: Double, currency: String = "USD") -> String {
        let locale = Locale(identifier: "en_US")
        let symbol = currency.uppercased() == "CNY" ? "¥" : "$"
        return symbol + amount.formatted(.number.precision(.fractionLength(2)).locale(locale))
    }

    static func tokens(_ count: Int64) -> String {
        let value = Double(count)
        for (scale, suffix) in [(1e9, "B"), (1e6, "M"), (1e3, "k")] where abs(value) >= scale {
            return String(format: "%.1f%@ tok", locale: Locale(identifier: "en_US_POSIX"), value / scale, suffix)
        }
        return "\(count) tok"
    }
}

public typealias GatewayGroupQuotaItem = OPLFleetBridgeKit.GatewayGroupQuotaItem

public typealias GatewayAgentRoutingItem = OPLFleetBridgeKit.GatewayAgentRoutingItem

public struct ProviderFuelItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String { providerId }
    public var providerId: String
    public var displayName: String
    public var billingMode: FuelBillingMode
    public var accountOrEndpointLabel: String?
    public var primaryWindow: FuelWindowGauge?
    public var secondaryWindow: FuelWindowGauge?
    public var gatewayGroupSlug: String?
    public var tokensPerSecond: Double?
    public var activeSessions: Int
    public var backupSubscriptionAvailable: Bool

    public var isActive: Bool { (tokensPerSecond ?? 0) > 0.05 || activeSessions > 0 }

    public var hasLowQuotaAlert: Bool {
        if let p = primaryWindow, p.remainingPercent < 25 { return true }
        if let s = secondaryWindow, s.remainingPercent < 25 { return true }
        return false
    }

    public static func orderedForSettings(
        _ providers: [Self],
        preferences: FleetBridgePreferences
    ) -> [Self] {
        sortByBaseline(providers, customOrder: preferences.fuelProviderOrder)
    }

    public static func displayOrder(
        _ providers: [Self],
        preferences: FleetBridgePreferences
    ) -> [Self] {
        let visible = providers.filter {
            preferences.fuelProviderDisplayModes[$0.providerId] != .hidden
        }
        if preferences.fuelSortMode == .custom {
            return sortByBaseline(visible, customOrder: preferences.fuelProviderOrder)
        }
        return visible.sorted { lhs, rhs in
            let lhsRate = max(0, lhs.tokensPerSecond ?? 0)
            let rhsRate = max(0, rhs.tokensPerSecond ?? 0)
            let lhsGenerating = lhsRate > 0.05
            let rhsGenerating = rhsRate > 0.05
            if lhsGenerating != rhsGenerating { return lhsGenerating }
            if lhsGenerating && rhsGenerating && lhsRate != rhsRate { return lhsRate > rhsRate }
            if lhs.activeSessions != rhs.activeSessions {
                if (lhs.activeSessions > 0) != (rhs.activeSessions > 0) {
                    return lhs.activeSessions > 0
                }
                if lhs.activeSessions > 0 && rhs.activeSessions > 0 {
                    return lhs.activeSessions > rhs.activeSessions
                }
            }
            return baselineRank(lhs.providerId, customOrder: preferences.fuelProviderOrder)
                < baselineRank(rhs.providerId, customOrder: preferences.fuelProviderOrder)
        }
    }

    static func displayOrder(_ providers: [Self]) -> [Self] {
        displayOrder(providers, preferences: FleetBridgePreferences())
    }

    private static func sortByBaseline(_ providers: [Self], customOrder: [String]) -> [Self] {
        providers.sorted { lhs, rhs in
            let lr = baselineRank(lhs.providerId, customOrder: customOrder)
            let rr = baselineRank(rhs.providerId, customOrder: customOrder)
            if lr != rr { return lr < rr }
            return lhs.providerId < rhs.providerId
        }
    }

    private static func baselineRank(_ id: String, customOrder: [String]) -> Int {
        if let idx = customOrder.firstIndex(of: id) {
            return idx
        }
        return customOrder.count + displayRank(id)
    }

    private static func displayRank(_ id: String) -> Int {
        switch id.lowercased() {
        case "codex": return 0
        case "antigravity", "agy": return 1
        case "antigravity_cli", "antigravity-cli", "agy-cli": return 2
        case "gemini_app", "gemini-app", "gemini": return 3
        case "claude", "claude-code": return 4
        default: return 5
        }
    }

    public init(
        providerId: String,
        displayName: String,
        billingMode: FuelBillingMode,
        accountOrEndpointLabel: String? = nil,
        primaryWindow: FuelWindowGauge? = nil,
        secondaryWindow: FuelWindowGauge? = nil,
        gatewayGroupSlug: String? = nil,
        tokensPerSecond: Double? = nil,
        activeSessions: Int = 0,
        backupSubscriptionAvailable: Bool = false
    ) {
        self.providerId = providerId
        self.displayName = displayName
        self.billingMode = billingMode
        self.accountOrEndpointLabel = accountOrEndpointLabel
        self.primaryWindow = primaryWindow
        self.secondaryWindow = secondaryWindow
        self.gatewayGroupSlug = gatewayGroupSlug
        self.tokensPerSecond = tokensPerSecond
        self.activeSessions = activeSessions
        self.backupSubscriptionAvailable = backupSubscriptionAvailable
    }
}

public struct FleetGatewaySlotPayload: Codable, Equatable, Sendable {
    public var signedIn: Bool
    public var accountEmail: String?
    public var accountEmailMasked: String?
    public var localOplReusable: Bool
    public var pending2FA: Bool
    public var balanceAmount: Double?
    public var balanceCurrency: String
    public var todayCost: Double?
    public var todayTokens: Int64?
    public var groupQuotas: [GatewayGroupQuotaItem]
    public var agentRoutingModes: [String: String]
    public var agentTargets: [GatewayAgentRoutingItem]
    public var pendingModelDiffCount: Int
    public var isBusy: Bool
    public var statusMessage: String?
    public var lastError: String?
    public var snapshotUpdatedAt: Date?

    public init(
        signedIn: Bool,
        accountEmail: String? = nil,
        accountEmailMasked: String? = nil,
        localOplReusable: Bool = false,
        pending2FA: Bool = false,
        balanceAmount: Double? = nil,
        balanceCurrency: String = "USD",
        todayCost: Double? = nil,
        todayTokens: Int64? = nil,
        groupQuotas: [GatewayGroupQuotaItem] = [],
        agentRoutingModes: [String: String] = [:],
        agentTargets: [GatewayAgentRoutingItem] = [],
        pendingModelDiffCount: Int = 0,
        isBusy: Bool = false,
        statusMessage: String? = nil,
        lastError: String? = nil,
        snapshotUpdatedAt: Date? = nil
    ) {
        self.signedIn = signedIn
        self.accountEmail = accountEmail
        self.accountEmailMasked = accountEmailMasked
        self.localOplReusable = localOplReusable
        self.pending2FA = pending2FA
        self.balanceAmount = balanceAmount
        self.balanceCurrency = balanceCurrency
        self.todayCost = todayCost
        self.todayTokens = todayTokens
        self.groupQuotas = groupQuotas
        self.agentRoutingModes = agentRoutingModes
        self.agentTargets = agentTargets
        self.pendingModelDiffCount = pendingModelDiffCount
        self.isBusy = isBusy
        self.statusMessage = statusMessage
        self.lastError = lastError
        self.snapshotUpdatedAt = snapshotUpdatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case signedIn, accountEmail, accountEmailMasked, localOplReusable, pending2FA
        case balanceAmount, balanceCurrency, todayCost, todayTokens
        case groupQuotas, agentRoutingModes, agentTargets, pendingModelDiffCount
        case isBusy, statusMessage, lastError, snapshotUpdatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.signedIn = try c.decodeIfPresent(Bool.self, forKey: .signedIn) ?? false
        self.accountEmail = try c.decodeIfPresent(String.self, forKey: .accountEmail)
        self.accountEmailMasked = try c.decodeIfPresent(String.self, forKey: .accountEmailMasked)
        self.localOplReusable = try c.decodeIfPresent(Bool.self, forKey: .localOplReusable) ?? false
        self.pending2FA = try c.decodeIfPresent(Bool.self, forKey: .pending2FA) ?? false
        self.balanceAmount = try c.decodeIfPresent(Double.self, forKey: .balanceAmount)
        self.balanceCurrency = try c.decodeIfPresent(String.self, forKey: .balanceCurrency) ?? "USD"
        self.todayCost = try c.decodeIfPresent(Double.self, forKey: .todayCost)
        self.todayTokens = try c.decodeIfPresent(Int64.self, forKey: .todayTokens)
        self.groupQuotas = try c.decodeIfPresent([GatewayGroupQuotaItem].self, forKey: .groupQuotas) ?? []
        self.agentRoutingModes = try c.decodeIfPresent([String: String].self, forKey: .agentRoutingModes) ?? [:]
        self.agentTargets = try c.decodeIfPresent([GatewayAgentRoutingItem].self, forKey: .agentTargets) ?? []
        self.pendingModelDiffCount = try c.decodeIfPresent(Int.self, forKey: .pendingModelDiffCount) ?? 0
        self.isBusy = try c.decodeIfPresent(Bool.self, forKey: .isBusy) ?? false
        self.statusMessage = try c.decodeIfPresent(String.self, forKey: .statusMessage)
        self.lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        self.snapshotUpdatedAt = try c.decodeIfPresent(Date.self, forKey: .snapshotUpdatedAt)
    }

    public var formattedBalance: String? {
        guard let balanceAmount else { return nil }
        return FleetBridgeDisplayFormat.money(balanceAmount, currency: balanceCurrency)
    }
}

public typealias AgentUsageSourceItem = OPLFleetBridgeKit.AgentUsageSourceItem

public typealias AgentCockpitSettingsItem = OPLFleetBridgeKit.AgentCockpitSettingsItem

public struct FleetAgentSlotPayload: Codable, Equatable, Sendable {
    public var tokensPerSecond: Double
    public var inputTokensPerSecond: Double
    public var cachedInputTokensPerSecond: Double
    public var outputTokensPerSecond: Double
    public var reasoningTokensPerSecond: Double
    public var requestsPerMinute: Double
    public var activeSessions: Int
    public var cacheRatio: Double
    public var windowLabel: String
    public var availableWindows: [String]
    public var refreshCadenceSeconds: Int
    public var sources: [AgentUsageSourceItem]
    public var providers: [ProviderFuelItem]
    public var cockpitStatusLabel: String?
    public var cockpit: AgentCockpitSettingsItem?
    public var launchAtLoginEnabled: Bool

    public init(
        tokensPerSecond: Double,
        inputTokensPerSecond: Double = 0,
        cachedInputTokensPerSecond: Double = 0,
        outputTokensPerSecond: Double = 0,
        reasoningTokensPerSecond: Double = 0,
        requestsPerMinute: Double = 0,
        activeSessions: Int = 0,
        cacheRatio: Double = 0,
        windowLabel: String = "1m",
        availableWindows: [String] = ["1m", "5m", "30m", "1h"],
        refreshCadenceSeconds: Int = 15,
        sources: [AgentUsageSourceItem] = [],
        providers: [ProviderFuelItem] = [],
        cockpitStatusLabel: String? = nil,
        cockpit: AgentCockpitSettingsItem? = nil,
        launchAtLoginEnabled: Bool = false
    ) {
        self.tokensPerSecond = tokensPerSecond
        self.inputTokensPerSecond = inputTokensPerSecond
        self.cachedInputTokensPerSecond = cachedInputTokensPerSecond
        self.outputTokensPerSecond = outputTokensPerSecond
        self.reasoningTokensPerSecond = reasoningTokensPerSecond
        self.requestsPerMinute = requestsPerMinute
        self.activeSessions = activeSessions
        self.cacheRatio = cacheRatio
        self.windowLabel = windowLabel
        self.availableWindows = availableWindows
        self.refreshCadenceSeconds = refreshCadenceSeconds
        self.sources = sources
        self.providers = providers
        self.cockpitStatusLabel = cockpitStatusLabel
        self.cockpit = cockpit
        self.launchAtLoginEnabled = launchAtLoginEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case tokensPerSecond, inputTokensPerSecond, cachedInputTokensPerSecond
        case outputTokensPerSecond, reasoningTokensPerSecond, requestsPerMinute
        case activeSessions, cacheRatio, windowLabel, availableWindows, refreshCadenceSeconds
        case sources, providers, cockpitStatusLabel, cockpit, launchAtLoginEnabled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.tokensPerSecond = try c.decodeIfPresent(Double.self, forKey: .tokensPerSecond) ?? 0
        self.inputTokensPerSecond = try c.decodeIfPresent(Double.self, forKey: .inputTokensPerSecond) ?? 0
        self.cachedInputTokensPerSecond = try c.decodeIfPresent(Double.self, forKey: .cachedInputTokensPerSecond) ?? 0
        self.outputTokensPerSecond = try c.decodeIfPresent(Double.self, forKey: .outputTokensPerSecond) ?? 0
        self.reasoningTokensPerSecond = try c.decodeIfPresent(Double.self, forKey: .reasoningTokensPerSecond) ?? 0
        self.requestsPerMinute = try c.decodeIfPresent(Double.self, forKey: .requestsPerMinute) ?? 0
        self.activeSessions = try c.decodeIfPresent(Int.self, forKey: .activeSessions) ?? 0
        self.cacheRatio = try c.decodeIfPresent(Double.self, forKey: .cacheRatio) ?? 0
        self.windowLabel = try c.decodeIfPresent(String.self, forKey: .windowLabel) ?? "1m"
        self.availableWindows = try c.decodeIfPresent([String].self, forKey: .availableWindows) ?? ["1m", "5m", "30m", "1h"]
        self.refreshCadenceSeconds = try c.decodeIfPresent(Int.self, forKey: .refreshCadenceSeconds) ?? 15
        self.sources = try c.decodeIfPresent([AgentUsageSourceItem].self, forKey: .sources) ?? []
        self.providers = try c.decodeIfPresent([ProviderFuelItem].self, forKey: .providers) ?? []
        self.cockpitStatusLabel = try c.decodeIfPresent(String.self, forKey: .cockpitStatusLabel)
        self.cockpit = try c.decodeIfPresent(AgentCockpitSettingsItem.self, forKey: .cockpit)
        self.launchAtLoginEnabled = try c.decodeIfPresent(Bool.self, forKey: .launchAtLoginEnabled) ?? false
    }
}

// MARK: - Link & Workbench Full-Capability Slot Models

public typealias LinkPairingSnapshot = OPLFleetBridgeKit.LinkPairingSnapshot

public typealias LinkPairedDeviceItem = OPLFleetBridgeKit.LinkPairedDeviceItem

public typealias LinkHarnessItem = OPLFleetBridgeKit.LinkHarnessItem

public typealias LinkWorkbenchThreadItem = OPLFleetBridgeKit.LinkWorkbenchThreadItem

public struct LinkDesktopControlSummary: Codable, Equatable, Sendable {
    public var crossdeskInstalled: Bool
    public var crossdeskManaged: Bool
    public var crossdeskRunning: Bool
    public var crossdeskConnected: Bool
    public var crossdeskLegacyPreserved: Bool
    public var crossdeskInstallState: String?
    public var crossdeskInstallProgress: Int?
    public var crossdeskInstallError: String?
    public var crossdeskDeviceId: String?
    public var crossdeskServerHost: String?
    public var screenRecordingGranted: Bool?
    public var accessibilityGranted: Bool?
    public var rustdeskAvailable: Bool
    public var rustdeskConfigured: Bool
    public var rustdeskDeviceId: String?

    public init(
        crossdeskInstalled: Bool = false,
        crossdeskManaged: Bool = false,
        crossdeskRunning: Bool = false,
        crossdeskConnected: Bool = false,
        crossdeskLegacyPreserved: Bool = false,
        crossdeskInstallState: String? = nil,
        crossdeskInstallProgress: Int? = nil,
        crossdeskInstallError: String? = nil,
        crossdeskDeviceId: String? = nil,
        crossdeskServerHost: String? = nil,
        screenRecordingGranted: Bool? = nil,
        accessibilityGranted: Bool? = nil,
        rustdeskAvailable: Bool = false,
        rustdeskConfigured: Bool = false,
        rustdeskDeviceId: String? = nil
    ) {
        self.crossdeskInstalled = crossdeskInstalled
        self.crossdeskManaged = crossdeskManaged
        self.crossdeskRunning = crossdeskRunning
        self.crossdeskConnected = crossdeskConnected
        self.crossdeskLegacyPreserved = crossdeskLegacyPreserved
        self.crossdeskInstallState = crossdeskInstallState
        self.crossdeskInstallProgress = crossdeskInstallProgress
        self.crossdeskInstallError = crossdeskInstallError
        self.crossdeskDeviceId = crossdeskDeviceId
        self.crossdeskServerHost = crossdeskServerHost
        self.screenRecordingGranted = screenRecordingGranted
        self.accessibilityGranted = accessibilityGranted
        self.rustdeskAvailable = rustdeskAvailable
        self.rustdeskConfigured = rustdeskConfigured
        self.rustdeskDeviceId = rustdeskDeviceId
    }
}

public struct FleetLinkSlotPayload: Codable, Equatable, Sendable {
    public var remoteEnabled: Bool
    public var relayStatus: String
    public var relayReasonCode: String?
    public var computerName: String?
    public var accountSignedIn: Bool
    public var accountEmail: String?
    public var oplCliAvailable: Bool
    public var pending2FA: Bool
    public var isMutating: Bool
    public var lastError: String?
    public var connectedDevices: Int
    public var pairedDevices: Int
    public var activePairing: LinkPairingSnapshot?
    public var devices: [LinkPairedDeviceItem]
    public var harnesses: [LinkHarnessItem]
    public var oplAppConnected: Bool
    public var oplAppWindowVisible: Bool
    public var oplAppRunningCount: Int
    public var recentThreads: [LinkWorkbenchThreadItem]
    public var onlineHarnesses: Int
    public var approvalMode: String
    public var desktop: LinkDesktopControlSummary?

    public init(
        remoteEnabled: Bool,
        relayStatus: String = "stopped",
        relayReasonCode: String? = nil,
        computerName: String? = nil,
        accountSignedIn: Bool = false,
        accountEmail: String? = nil,
        oplCliAvailable: Bool = false,
        pending2FA: Bool = false,
        isMutating: Bool = false,
        lastError: String? = nil,
        connectedDevices: Int = 0,
        pairedDevices: Int = 0,
        activePairing: LinkPairingSnapshot? = nil,
        devices: [LinkPairedDeviceItem] = [],
        harnesses: [LinkHarnessItem] = [],
        oplAppConnected: Bool = false,
        oplAppWindowVisible: Bool = false,
        oplAppRunningCount: Int = 0,
        recentThreads: [LinkWorkbenchThreadItem] = [],
        onlineHarnesses: Int = 0,
        approvalMode: String = "auto",
        desktop: LinkDesktopControlSummary? = nil
    ) {
        self.remoteEnabled = remoteEnabled
        self.relayStatus = relayStatus
        self.relayReasonCode = relayReasonCode
        self.computerName = computerName
        self.accountSignedIn = accountSignedIn
        self.accountEmail = accountEmail
        self.oplCliAvailable = oplCliAvailable
        self.pending2FA = pending2FA
        self.isMutating = isMutating
        self.lastError = lastError
        self.connectedDevices = connectedDevices
        self.pairedDevices = pairedDevices
        self.activePairing = activePairing
        self.devices = devices
        self.harnesses = harnesses
        self.oplAppConnected = oplAppConnected
        self.oplAppWindowVisible = oplAppWindowVisible
        self.oplAppRunningCount = oplAppRunningCount
        self.recentThreads = recentThreads
        self.onlineHarnesses = onlineHarnesses
        self.approvalMode = approvalMode == "manual" ? "manual" : "auto"
        self.desktop = desktop
    }

    private enum CodingKeys: String, CodingKey {
        case remoteEnabled, relayStatus, relayReasonCode, computerName
        case accountSignedIn, accountEmail, oplCliAvailable, pending2FA, isMutating, lastError
        case connectedDevices, pairedDevices, activePairing, devices, harnesses
        case oplAppConnected, oplAppWindowVisible, oplAppRunningCount, recentThreads, onlineHarnesses
        case approvalMode, desktop
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.remoteEnabled = try c.decodeIfPresent(Bool.self, forKey: .remoteEnabled) ?? false
        self.relayStatus = try c.decodeIfPresent(String.self, forKey: .relayStatus) ?? "stopped"
        self.relayReasonCode = try c.decodeIfPresent(String.self, forKey: .relayReasonCode)
        self.computerName = try c.decodeIfPresent(String.self, forKey: .computerName)
        self.accountSignedIn = try c.decodeIfPresent(Bool.self, forKey: .accountSignedIn) ?? false
        self.accountEmail = try c.decodeIfPresent(String.self, forKey: .accountEmail)
        self.oplCliAvailable = try c.decodeIfPresent(Bool.self, forKey: .oplCliAvailable) ?? false
        self.pending2FA = try c.decodeIfPresent(Bool.self, forKey: .pending2FA) ?? false
        self.isMutating = try c.decodeIfPresent(Bool.self, forKey: .isMutating) ?? false
        self.lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        self.connectedDevices = try c.decodeIfPresent(Int.self, forKey: .connectedDevices) ?? 0
        self.pairedDevices = try c.decodeIfPresent(Int.self, forKey: .pairedDevices) ?? 0
        self.activePairing = try c.decodeIfPresent(LinkPairingSnapshot.self, forKey: .activePairing)
        self.devices = try c.decodeIfPresent([LinkPairedDeviceItem].self, forKey: .devices) ?? []
        self.harnesses = try c.decodeIfPresent([LinkHarnessItem].self, forKey: .harnesses) ?? []
        self.oplAppConnected = try c.decodeIfPresent(Bool.self, forKey: .oplAppConnected) ?? false
        self.oplAppWindowVisible = try c.decodeIfPresent(Bool.self, forKey: .oplAppWindowVisible) ?? false
        self.oplAppRunningCount = try c.decodeIfPresent(Int.self, forKey: .oplAppRunningCount) ?? 0
        self.recentThreads = try c.decodeIfPresent([LinkWorkbenchThreadItem].self, forKey: .recentThreads) ?? []
        self.onlineHarnesses = try c.decodeIfPresent(Int.self, forKey: .onlineHarnesses) ?? 0
        let decodedApproval = try c.decodeIfPresent(String.self, forKey: .approvalMode) ?? "auto"
        self.approvalMode = decodedApproval == "manual" ? "manual" : "auto"
        self.desktop = try c.decodeIfPresent(LinkDesktopControlSummary.self, forKey: .desktop)
    }
}

// MARK: - Envelope & Cross-Process Action Command

public struct FleetBridgeSlotEnvelope: Codable, Equatable, Sendable {
    public var schema: String
    public var slotId: FleetBridgeSlotID
    public var pid: Int32
    public var priority: Int
    public var canLead: Bool
    public var appName: String
    public var bundlePath: String?
    public var updatedAt: Date
    public var host: FleetHostSlotPayload?
    public var agent: FleetAgentSlotPayload?
    public var link: FleetLinkSlotPayload?
    public var gateway: FleetGatewaySlotPayload?

    public init(
        slotId: FleetBridgeSlotID,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        priority: Int? = nil,
        canLead: Bool? = nil,
        appName: String,
        bundlePath: String? = Bundle.main.bundlePath,
        updatedAt: Date = Date(),
        host: FleetHostSlotPayload? = nil,
        agent: FleetAgentSlotPayload? = nil,
        link: FleetLinkSlotPayload? = nil,
        gateway: FleetGatewaySlotPayload? = nil
    ) {
        self.schema = FleetBridgeSchema.slotEnvelope
        self.slotId = slotId
        self.pid = pid
        self.priority = priority ?? slotId.defaultPriority
        self.canLead = canLead ?? slotId.defaultCanLead
        self.appName = appName
        self.bundlePath = bundlePath
        self.updatedAt = updatedAt
        self.host = host
        self.agent = agent
        self.link = link
        self.gateway = gateway
    }
}

public struct FleetBridgeActionCommand: Codable, Equatable, Identifiable, Sendable {
    public var schema: String
    public var id: String
    public var targetSlot: FleetBridgeSlotID
    public var action: String
    public var arguments: [String: String]
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        targetSlot: FleetBridgeSlotID,
        action: String,
        arguments: [String: String] = [:],
        createdAt: Date = Date()
    ) {
        self.schema = FleetBridgeSchema.actionCommand
        self.id = id
        self.targetSlot = targetSlot
        self.action = action
        self.arguments = arguments
        self.createdAt = createdAt
    }
}
#endif
