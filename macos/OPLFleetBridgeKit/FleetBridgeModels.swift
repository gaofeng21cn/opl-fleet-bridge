#if os(macOS)
import Foundation

public enum FleetBridgeSchema {
    public static let slotEnvelope = "opl.fleet.bridge.slot.v1"
    public static let actionCommand = "opl.fleet.bridge.action.v1"
    public static let preferences = "opl.fleet.bridge.preferences.v1"
}

public enum FleetBridgeStripMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case throughput = "throughput"
    case throughputAndFleet = "throughput_and_fleet"
    case fuelAndThroughput = "fuel_and_throughput"
    case fleetSummary = "fleet_summary"
    case iconOnly = "icon_only"

    public var id: String { rawValue }

    public var menuTitle: String {
        switch self {
        case .throughput: return "实时吞吐 t/s（默认）"
        case .throughputAndFleet: return "吞吐 t/s + 在线机器"
        case .fuelAndThroughput: return "配额余量 + 吞吐 t/s"
        case .fleetSummary: return "仅在线机器数"
        case .iconOnly: return "仅显示图标（极简）"
        }
    }
}

public enum FleetBridgeFuelSortMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case custom = "custom"
    case activeFirst = "active_first"

    public var id: String { rawValue }

    public var menuTitle: String {
        switch self {
        case .custom: return "固定顺序（默认）"
        case .activeFirst: return "输出中置顶"
        }
    }
}

public enum FleetBridgeFuelCardMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case expanded = "expanded"
    case collapsed = "collapsed"
    case hidden = "hidden"

    public var id: String { rawValue }

    public var menuTitle: String {
        switch self {
        case .auto: return "自动（按活跃）"
        case .expanded: return "常驻展开"
        case .collapsed: return "始终折叠"
        case .hidden: return "隐藏"
        }
    }
}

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

public struct FleetBridgePreferences: Codable, Equatable, Sendable {
    public var schema: String
    public var cooperationEnabled: Bool
    public var stripMode: FleetBridgeStripMode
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
        self.fuelSortMode = fuelSortMode
        self.fuelAutoCollapseInactive = fuelAutoCollapseInactive
        self.fuelProviderOrder = fuelProviderOrder
        self.fuelProviderDisplayModes = fuelProviderDisplayModes
        self.enabledPlugins = enabledPlugins
        self.onboardingDismissed = onboardingDismissed
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case schema, cooperationEnabled, stripMode
        case fuelSortMode, fuelAutoCollapseInactive, fuelProviderOrder, fuelProviderDisplayModes
        case enabledPlugins, onboardingDismissed, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schema = try c.decodeIfPresent(String.self, forKey: .schema) ?? FleetBridgeSchema.preferences
        self.cooperationEnabled = try c.decodeIfPresent(Bool.self, forKey: .cooperationEnabled) ?? true
        self.stripMode = try c.decodeIfPresent(FleetBridgeStripMode.self, forKey: .stripMode) ?? .throughput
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

public struct BridgeSelectOption: Codable, Equatable, Identifiable, Sendable {
    public var id: String { value }
    public var value: String
    public var label: String

    public init(value: String, label: String) {
        self.value = value
        self.label = label
    }
}

// MARK: - Host & Fleet Dispatch Models

public enum FleetNodeLiveState: String, Codable, Equatable, Sendable {
    case readyLan = "ready_lan"
    case readyTailscale = "ready_tailscale"
    case leased = "leased"
    case sleepingWakeable = "sleeping_wakeable"
    case drift = "drift"
    case offline = "offline"

    public var label: String {
        switch self {
        case .readyLan: return "在线 · 局域网"
        case .readyTailscale: return "在线 · 异地组网"
        case .leased: return "执行占用中"
        case .sleepingWakeable: return "休眠待命 · 可远程唤醒"
        case .drift: return "基线待同步"
        case .offline: return "离线"
        }
    }

    public var isOnline: Bool {
        switch self {
        case .readyLan, .readyTailscale, .leased:
            return true
        case .sleepingWakeable, .drift, .offline:
            return false
        }
    }
}

public enum FleetNodeOSFamily: String, Codable, Equatable, Sendable {
    case macOS = "macos"
    case windowsWSL = "windows_wsl"
    case windows = "windows"
    case linux = "linux"

    public var primarySymbolName: String {
        switch self {
        case .macOS: return "apple.logo"
        case .windowsWSL, .windows: return "square.grid.2x2.fill"
        case .linux: return "terminal.fill"
        }
    }

    public var secondarySymbolName: String? {
        switch self {
        case .windowsWSL: return "terminal.fill"
        case .macOS, .windows, .linux: return nil
        }
    }

    public var isDualTrack: Bool { self == .windowsWSL }

    public var tooltip: String {
        switch self {
        case .macOS: return "系统：macOS"
        case .windowsWSL: return "双轨运行环境：Windows 宿主机 + WSL2 Linux（默认投递 WSL2，支持 WSLInterop 桥接原生 Windows）"
        case .windows: return "系统：Windows"
        case .linux: return "系统：Linux"
        }
    }
}

public enum FleetNodeArchFamily: String, Codable, Equatable, Sendable {
    case arm64 = "arm64"
    case intelX86 = "intel_x86"
    case amdX86 = "amd_x86"
    case x86_64 = "x86_64"

    public var dieMonogram: String {
        switch self {
        case .arm64: return "A"
        case .intelX86: return "i"
        case .amdX86: return "R"
        case .x86_64: return "x"
        }
    }

    public var shortLabel: String {
        switch self {
        case .arm64: return "ARM"
        case .intelX86: return "Intel"
        case .amdX86: return "AMD"
        case .x86_64: return "x86"
        }
    }

    public var tooltip: String {
        switch self {
        case .arm64: return "处理器架构：ARM64（Apple Silicon）"
        case .intelX86: return "处理器架构：Intel x86_64"
        case .amdX86: return "处理器架构：AMD x86_64"
        case .x86_64: return "处理器架构：x86_64"
        }
    }
}

public enum FleetNodeCapabilityBadge: String, Codable, Equatable, Identifiable, Sendable {
    case gpu = "gpu"
    case container = "container"
    case virtualization = "virtualization"

    public var id: String { rawValue }

    public var symbolName: String {
        switch self {
        case .gpu: return "bolt.fill"
        case .container: return "shippingbox.fill"
        case .virtualization: return "cube.transparent.fill"
        }
    }

    public var tooltip: String {
        switch self {
        case .gpu: return "独立 GPU 算力就绪（CUDA / 重型推理与渲染优先）"
        case .container: return "容器运行时就绪（OrbStack / Docker）"
        case .virtualization: return "隔离虚拟机宿主（Tart / Hyper-V / VMware）"
        }
    }
}

public enum FleetNodePlatformStack: Equatable, Sendable {
    case appleSilicon
    case appleIntel
    case windowsWSL
    case windows
    case linux

    public var symbolName: String {
        switch self {
        case .appleSilicon, .appleIntel: "apple.logo"
        case .windowsWSL, .windows: "square.grid.2x2.fill"
        case .linux: "terminal.fill"
        }
    }

    public var label: String {
        switch self {
        case .appleSilicon: "ARM"
        case .appleIntel: "Intel"
        case .windowsWSL: "WSL"
        case .windows: "Win"
        case .linux: "Linux"
        }
    }
}

public enum FleetNodeAIComputeEcosystem: Equatable, Sendable {
    case cuda
    case mlx
}

public struct FleetNodeAIComputeBadge: Equatable, Sendable {
    public var ecosystem: FleetNodeAIComputeEcosystem
    public var bars: Int

    public init(ecosystem: FleetNodeAIComputeEcosystem, bars: Int) {
        self.ecosystem = ecosystem
        self.bars = min(3, max(1, bars))
    }
}

public struct FleetBridgeNodeItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String { nodeId }
    public var nodeId: String
    public var displayName: String
    public var site: String?
    public var networkTier: String?
    public var liveState: FleetNodeLiveState
    public var hardwareSummary: String?
    public var labels: [String]
    public var cpuCores: Int?
    public var memoryGb: Int?
    public var gpuSummary: String?
    public var cpuModel: String?
    public var activeLeaseOwner: String?
    public var wakeCapable: Bool
    public var sleepCapable: Bool
    public var isLocal: Bool
    public var priority: Int

    public init(
        nodeId: String,
        displayName: String,
        site: String? = nil,
        networkTier: String? = nil,
        liveState: FleetNodeLiveState,
        hardwareSummary: String? = nil,
        labels: [String] = [],
        cpuCores: Int? = nil,
        memoryGb: Int? = nil,
        gpuSummary: String? = nil,
        cpuModel: String? = nil,
        activeLeaseOwner: String? = nil,
        wakeCapable: Bool = false,
        sleepCapable: Bool = false,
        isLocal: Bool = false,
        priority: Int = 500
    ) {
        self.nodeId = nodeId
        self.displayName = displayName
        self.site = site
        self.networkTier = networkTier
        self.liveState = liveState
        self.hardwareSummary = hardwareSummary
        self.labels = labels
        self.cpuCores = cpuCores
        self.memoryGb = memoryGb
        self.gpuSummary = gpuSummary
        self.cpuModel = cpuModel
        self.activeLeaseOwner = activeLeaseOwner
        self.wakeCapable = wakeCapable
        self.sleepCapable = sleepCapable
        self.isLocal = isLocal
        self.priority = priority
    }

    private enum CodingKeys: String, CodingKey {
        case nodeId, displayName, site, networkTier, liveState
        case hardwareSummary, labels, cpuCores, memoryGb, gpuSummary, cpuModel
        case activeLeaseOwner, wakeCapable, sleepCapable, isLocal, priority
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.nodeId = try c.decode(String.self, forKey: .nodeId)
        self.displayName = try c.decode(String.self, forKey: .displayName)
        self.site = try c.decodeIfPresent(String.self, forKey: .site)
        self.networkTier = try c.decodeIfPresent(String.self, forKey: .networkTier)
        self.liveState = try c.decodeIfPresent(FleetNodeLiveState.self, forKey: .liveState) ?? .offline
        self.hardwareSummary = try c.decodeIfPresent(String.self, forKey: .hardwareSummary)
        self.labels = try c.decodeIfPresent([String].self, forKey: .labels) ?? []
        self.cpuCores = try c.decodeIfPresent(Int.self, forKey: .cpuCores)
        self.memoryGb = try c.decodeIfPresent(Int.self, forKey: .memoryGb)
        self.gpuSummary = try c.decodeIfPresent(String.self, forKey: .gpuSummary)
        self.cpuModel = try c.decodeIfPresent(String.self, forKey: .cpuModel)
        self.activeLeaseOwner = try c.decodeIfPresent(String.self, forKey: .activeLeaseOwner)
        self.wakeCapable = try c.decodeIfPresent(Bool.self, forKey: .wakeCapable) ?? false
        self.sleepCapable = try c.decodeIfPresent(Bool.self, forKey: .sleepCapable) ?? false
        self.isLocal = try c.decodeIfPresent(Bool.self, forKey: .isLocal) ?? false
        self.priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? 500
    }

    public static func isValidNodeId(_ candidate: String) -> Bool {
        candidate.range(of: #"\A[a-z0-9][a-z0-9._-]{0,62}\z"#, options: .regularExpression) != nil
            && candidate.range(of: #"\A(?:[0-9]{1,3}\.){3}[0-9]{1,3}\z"#, options: .regularExpression) == nil
    }

    private var orderedNormalizedTags: [String] {
        var result: [String] = []
        var seen: Set<String> = []
        let summaryParts = (hardwareSummary ?? "")
            .components(separatedBy: "·")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        for raw in labels + summaryParts {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    public var resolvedTagSet: Set<String> {
        Set(orderedNormalizedTags.map { $0.lowercased() })
    }

    public var humanSiteLabel: String? {
        guard let raw = site?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return nil
        }
        switch raw {
        case "home": return "家庭"
        case "lab": return "实验室"
        case "portable": return "随行"
        case "cloud": return "云端"
        default: return site
        }
    }

    public var siteSymbolName: String? {
        guard let raw = site?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return nil
        }
        switch raw {
        case "home": return "house.fill"
        case "lab": return "building.2.fill"
        case "portable": return "briefcase.fill"
        case "cloud": return "cloud.fill"
        default: return "mappin.circle.fill"
        }
    }

    public var liveStateSymbolName: String {
        switch liveState {
        case .readyLan: return "cable.connector.horizontal"
        case .readyTailscale: return "point.3.connected.trianglepath.dotted"
        case .leased: return "play.fill"
        case .sleepingWakeable: return "moon.zzz.fill"
        case .drift: return "exclamationmark.arrow.triangle.2.circlepath"
        case .offline: return "slash.circle"
        }
    }

    public var deviceSymbolName: String {
        let description = ([displayName, nodeId, hardwareSummary ?? ""] + labels).joined(separator: " ").lowercased()
        if site?.lowercased() == "cloud" || description.contains("cloud") || description.contains("云主机") { return "cloud" }
        if description.contains("mac mini") || description.contains("macmini") || description.contains("mac-mini") { return "macmini" }
        if description.contains("macbook") { return "laptopcomputer" }
        if description.contains("imac") { return "desktopcomputer" }
        if ["windows", "wsl", "rtx", "gpu", "nuc", "workstation", "工作站"].contains(where: description.contains) { return "pc" }
        return "server.rack"
    }

    public var osFamily: FleetNodeOSFamily? {
        let tags = resolvedTagSet
        let text = [displayName, nodeId].joined(separator: " ").lowercased()
        if tags.contains("macos") || tags.contains("apple-silicon") || tags.contains("mac-gui")
            || text.contains("mac mini") || text.contains("macmini") || text.contains("mac-mini")
            || text.contains("macbook") || text.contains("imac") || text.contains("mac studio")
        {
            return .macOS
        }
        let hasWin = tags.contains("windows") || text.contains("windows")
        let hasWSL = tags.contains("wsl") || tags.contains("wsl2") || text.contains("wsl")
        if hasWSL || (hasWin && tags.contains("linux")) {
            return .windowsWSL
        }
        if hasWin {
            return .windows
        }
        if tags.contains("linux") || text.contains("linux") || text.contains("ubuntu") || site?.lowercased() == "cloud" {
            return .linux
        }
        if text.contains("workstation") || text.contains("工作站") || text.contains("nuc") {
            return .windows
        }
        return nil
    }

    public var archFamily: FleetNodeArchFamily? {
        let tags = resolvedTagSet
        let text = [displayName, nodeId, cpuModel ?? ""].joined(separator: " ").lowercased()
        if tags.contains("apple-silicon") || tags.contains("arm64") || tags.contains("aarch64") || tags.contains("arm")
            || text.range(of: #"(?:^|[^a-z0-9])m[1-9](?:[^a-z0-9]|max|pro|ultra|$)"#, options: .regularExpression) != nil
        {
            return .arm64
        }
        if tags.contains("intel") || text.contains("intel") || text.contains("nuc")
            || text.range(of: #"(?:^|[^a-z0-9])i[3579](?:[-_0-9]|[^a-z0-9]|$)"#, options: .regularExpression) != nil
        {
            return .intelX86
        }
        if tags.contains("amd") || text.contains("ryzen") || text.contains("epyc") || text.contains("threadripper") {
            return .amdX86
        }
        if tags.contains("x86-64") || tags.contains("x86_64") || tags.contains("amd64")
            || osFamily == .windowsWSL || osFamily == .windows
        {
            return .x86_64
        }
        return nil
    }

    public var compactComputeSpecText: String? {
        let cores = (cpuCores ?? 0) > 0 ? cpuCores : nil
        let mem = (memoryGb ?? 0) > 0 ? memoryGb : nil
        switch (cores, mem) {
        case let (c?, m?): return "\(c)C · \(m)G"
        case let (c?, nil): return "\(c)C"
        case let (nil, m?): return "\(m)G"
        case (nil, nil): return nil
        }
    }

    public var computeSpecTooltip: String {
        var parts: [String] = []
        if let model = cpuModel?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            parts.append(model)
        }
        if let cores = cpuCores, cores > 0 {
            parts.append("\(cores) 逻辑核心")
        }
        if let mem = memoryGb, mem > 0 {
            if archFamily == .arm64 && osFamily == .macOS && compactGpuBadgeText == nil {
                parts.append("\(mem) GB 统一内存（集成 Apple GPU）")
            } else {
                parts.append("\(mem) GB 内存")
            }
        }
        return parts.isEmpty ? "硬件规格" : parts.joined(separator: " · ")
    }

    public var compactGpuBadgeText: String? {
        if let raw = gpuSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            var s = raw
            for prefix in ["NVIDIA GeForce ", "GeForce ", "NVIDIA ", "AMD ", "Radeon Pro ", "Radeon RX "] {
                if s.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil {
                    s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                }
            }
            if s.range(of: #"^RTX\s+[0-9]{4}"#, options: [.regularExpression, .caseInsensitive]) != nil {
                s = s.replacingOccurrences(of: #"^RTX\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
            }
            return s
        }
        let tags = resolvedTagSet
        let combined = [displayName, nodeId].joined(separator: " ")
        if let range = combined.range(of: #"RTX\s*([0-9]{4}(?:\s*Ti)?)"#, options: [.regularExpression, .caseInsensitive]) {
            let matched = String(combined[range])
                .replacingOccurrences(of: #"^RTX\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
            return matched.isEmpty ? "GPU" : matched
        }
        if tags.contains("gpu") || tags.contains("cuda") {
            return "GPU"
        }
        return nil
    }

    public var platformStack: FleetNodePlatformStack? {
        switch osFamily {
        case .macOS:
            archFamily == .arm64 ? .appleSilicon : .appleIntel
        case .windowsWSL: .windowsWSL
        case .windows: .windows
        case .linux: .linux
        case nil: nil
        }
    }

    public var aiComputeBadge: FleetNodeAIComputeBadge? {
        if osFamily == .macOS, archFamily == .arm64 {
            let memory = memoryGb ?? 0
            return FleetNodeAIComputeBadge(ecosystem: .mlx, bars: memory >= 96 ? 3 : (memory >= 48 ? 2 : 1))
        }

        let text = ([displayName, nodeId, gpuSummary ?? "", cpuModel ?? ""] + labels)
            .joined(separator: " ").lowercased()
        if text.contains("radeon") || text.contains("5500m") || text.contains("580x") { return nil }
        let nvidiaFeatures = ["rtx", "nvidia", "geforce", "cuda", "a100", "h100", "l40"]
            .contains(where: text.contains)
        guard nvidiaFeatures else { return nil }
        let largeMemory = text.range(
            of: #"(?:^|[^0-9])([3-9][0-9]|[1-9][0-9]{2,})\s*(?:gb|g)(?:\b|$)"#,
            options: .regularExpression
        ) != nil
        let bars: Int
        if ["4090", "5090", "a100", "h100"].contains(where: text.contains) || largeMemory {
            bars = 3
        } else if ["3090", "4080", "4070"].contains(where: text.contains)
                    || text.contains("nvidia") || text.contains("geforce") {
            bars = 2
        } else {
            bars = 1
        }
        return FleetNodeAIComputeBadge(ecosystem: .cuda, bars: bars)
    }

    public var hoverDetailSummary: String {
        var details = [liveState.label]
        if let cpuModel {
            let cleanCPU = cpuModel
                .replacingOccurrences(of: #"\s*\(R\)|\s*\(TM\)"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\s+CPU\s*@.*$"#, with: "", options: [.regularExpression, .caseInsensitive])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanCPU.isEmpty { details.append(cleanCPU) }
        }
        if let gpuSummary, !gpuSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let gpu = gpuSummary.trimmingCharacters(in: .whitespacesAndNewlines)
            details.append(gpu.localizedCaseInsensitiveContains("radeon")
                ? "传统独显 \(gpu)（无 CUDA）"
                : "独显 \(gpu)")
        } else if osFamily == .macOS, archFamily == .arm64 {
            details.append("Apple 统一内存 GPU/ANE")
        }
        if osFamily == .windowsWSL { details.append("WSL2 + Win 双轨") }
        return details.joined(separator: " · ")
    }

    public var gpuBadgeTooltip: String? {
        if let raw = gpuSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return "独立 GPU：\(raw)"
        }
        if compactGpuBadgeText != nil {
            return "独立 GPU 算力就绪（CUDA / 重型推理与渲染优先）"
        }
        return nil
    }

    public var capabilityBadges: [FleetNodeCapabilityBadge] {
        let tags = resolvedTagSet
        let text = [displayName, nodeId].joined(separator: " ").lowercased()
        var out: [FleetNodeCapabilityBadge] = []
        if tags.contains("gpu") || tags.contains("cuda") || text.contains("rtx") || gpuSummary != nil {
            out.append(.gpu)
        }
        if tags.contains("docker") || tags.contains("orbstack") {
            out.append(.container)
        }
        if tags.contains("tart") || tags.contains("hyperv") || tags.contains("vmware") {
            out.append(.virtualization)
        }
        return out
    }

    public var isController: Bool {
        resolvedTagSet.contains("controller")
    }

    public var humanHardwareSummary: String? {
        let rawTokens = orderedNormalizedTags
        guard !rawTokens.isEmpty else { return nil }
        let hiddenTags: Set<String> = [
            "development", "controller", "mac-gui", "mac-signing", "tart",
            "clean-guest-producer", "windows-clean-guest-reserve", "android-emulator",
            "hyperv", "offload", "x86-64", "vmware", "docker", "gpu", "general", "apple-gui",
        ]
        var seen: Set<String> = []
        let tokens = rawTokens
            .filter { !hiddenTags.contains($0.lowercased()) }
            .map { token -> String in
                switch token.lowercased() {
                case "macos": return "macOS"
                case "windows": return "Windows"
                case "wsl": return "WSL2"
                case "apple-silicon": return "Apple Silicon"
                case "intel": return "Intel"
                case "linux": return "Linux"
                default: return token
                }
            }
            .filter { seen.insert($0).inserted }
        return tokens.isEmpty ? nil : tokens.joined(separator: " · ")
    }
}

public enum FleetDispatchStatus: String, Codable, Equatable, Sendable {
    case started = "started"
    case completed = "completed"
    case failed = "failed"
    case timedOut = "timed_out"
    case unknown = "unknown"

    public var isRunning: Bool { self == .started }

    public var humanLabel: String {
        switch self {
        case .started: return "运行中"
        case .completed: return "已完成"
        case .failed: return "失败"
        case .timedOut: return "已超时"
        case .unknown: return "未知"
        }
    }
}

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
    public var localRunningJobs: Int
    public var remoteRunningJobs: Int
    public var nodes: [FleetBridgeNodeItem]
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
        localRunningJobs: Int = 0,
        remoteRunningJobs: Int = 0,
        nodes: [FleetBridgeNodeItem] = [],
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
        self.localRunningJobs = localRunningJobs
        self.remoteRunningJobs = remoteRunningJobs
        self.nodes = nodes
        self.recentDispatches = recentDispatches
        self.flowNeedsActionCount = flowNeedsActionCount
        self.flowBlockedCount = flowBlockedCount
        self.lastError = lastError
    }

    private enum CodingKeys: String, CodingKey {
        case daemonAlive, daemonVersion, fdaGranted
        case accessibilityGranted, screenRecordingGranted, autoApproveEnabled, autoApprovedCount
        case geminiInstalled, geminiMcpConfigured, geminiConnectorsEnabled, geminiSkillInstalled, geminiSandboxExecReady
        case localRunningJobs, remoteRunningJobs, nodes, recentDispatches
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
        self.localRunningJobs = try c.decodeIfPresent(Int.self, forKey: .localRunningJobs) ?? 0
        self.remoteRunningJobs = try c.decodeIfPresent(Int.self, forKey: .remoteRunningJobs) ?? 0
        self.nodes = try c.decodeIfPresent([FleetBridgeNodeItem].self, forKey: .nodes) ?? []
        self.recentDispatches = try c.decodeIfPresent([FleetBridgeDispatchItem].self, forKey: .recentDispatches) ?? []
        self.flowNeedsActionCount = try c.decodeIfPresent(Int.self, forKey: .flowNeedsActionCount) ?? 0
        self.flowBlockedCount = try c.decodeIfPresent(Int.self, forKey: .flowBlockedCount) ?? 0
        self.lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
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

public enum FuelBillingMode: String, Codable, Equatable, Sendable {
    case oplGatewayAPIKey = "opl_gateway_apikey"
    case officialSubscription = "official_subscription"
    case customAPIKey = "custom_apikey"
    case unconfigured = "unconfigured"

    public var badgeTitle: String {
        switch self {
        case .oplGatewayAPIKey: return "OPL Gateway 密钥"
        case .officialSubscription: return "官方订阅窗口"
        case .customAPIKey: return "自定义 API Key"
        case .unconfigured: return "未配置"
        }
    }
}

public struct FuelWindowGauge: Codable, Equatable, Sendable {
    public var label: String
    public var usedPercent: Double
    public var resetsAtISO: String?
    public var resetHint: String?

    public init(
        label: String,
        usedPercent: Double,
        resetsAtISO: String? = nil,
        resetHint: String? = nil
    ) {
        self.label = label
        self.usedPercent = min(100, max(0, usedPercent))
        self.resetsAtISO = resetsAtISO
        self.resetHint = resetHint
    }

    public var remainingPercent: Double {
        max(0, 100 - usedPercent)
    }
}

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

public struct GatewayGroupQuotaItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String { groupSlug }
    public var groupSlug: String
    public var displayName: String
    public var status: String
    public var maskedKey: String
    public var remainingQuotaUSD: Double?
    public var usedQuotaUSD: Double?
    public var unlimited: Bool

    public init(
        groupSlug: String,
        displayName: String,
        status: String = "active",
        maskedKey: String,
        remainingQuotaUSD: Double? = nil,
        usedQuotaUSD: Double? = nil,
        unlimited: Bool = true
    ) {
        self.groupSlug = groupSlug
        self.displayName = displayName
        self.status = status
        self.maskedKey = maskedKey
        self.remainingQuotaUSD = remainingQuotaUSD
        self.usedQuotaUSD = usedQuotaUSD
        self.unlimited = unlimited
    }
}

public struct GatewayAgentRoutingItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String { targetId }
    public var targetId: String
    public var displayName: String
    public var installed: Bool
    public var gatewayActive: Bool
    public var routingTitle: String

    public var routingBadgeTitle: String {
        guard installed else { return "未安装" }
        guard gatewayActive else { return "直连本地" }
        switch targetId.lowercased() {
        case "codex": return "Codex"
        case "agy", "antigravity": return "Gemini"
        case "claude", "claude-code": return "Claude"
        case "dsh", "deepseek", "deepseek-harness": return "DeepSeek"
        case "crommacode", "cromma-code", "cromma": return "Gemini · DeepSeek"
        default: return "已托管"
        }
    }

    public static func displayOrder(_ targets: [Self]) -> [Self] {
        let ranks = [
            "codex": 0,
            "agy": 1,
            "antigravity": 1,
            "claude": 2,
            "claude-code": 2,
            "dsh": 3,
            "deepseek": 3,
            "deepseek-harness": 3,
            "crommacode": 4,
            "cromma-code": 4,
            "cromma": 4,
        ]
        return targets.sorted { (ranks[$0.targetId.lowercased()] ?? 5) < (ranks[$1.targetId.lowercased()] ?? 5) }
    }

    public init(
        targetId: String,
        displayName: String,
        installed: Bool,
        gatewayActive: Bool,
        routingTitle: String
    ) {
        self.targetId = targetId
        self.displayName = displayName
        self.installed = installed
        self.gatewayActive = gatewayActive
        self.routingTitle = routingTitle
    }
}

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

public struct AgentUsageSourceItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String { sourceId }
    public var sourceId: String
    public var displayName: String
    public var enabled: Bool
    public var ready: Bool
    public var statusLabel: String
    public var tokensPerSecond: Double
    public var activeSessions: Int

    public init(
        sourceId: String,
        displayName: String,
        enabled: Bool,
        ready: Bool = true,
        statusLabel: String,
        tokensPerSecond: Double = 0,
        activeSessions: Int = 0
    ) {
        self.sourceId = sourceId
        self.displayName = displayName
        self.enabled = enabled
        self.ready = ready
        self.statusLabel = statusLabel
        self.tokensPerSecond = tokensPerSecond
        self.activeSessions = activeSessions
    }
}

public struct AgentCockpitSettingsItem: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var autoDiscover: Bool
    public var manualURL: String
    public var endpointDisplay: String?
    public var statusLabel: String
    public var isLive: Bool
    public var hasError: Bool
    public var needsPairingApproval: Bool
    public var petValue: String
    public var petOptions: [BridgeSelectOption]
    public var machineId: String
    public var canResetMachineId: Bool

    public init(
        enabled: Bool,
        autoDiscover: Bool,
        manualURL: String = "",
        endpointDisplay: String? = nil,
        statusLabel: String,
        isLive: Bool = false,
        hasError: Bool = false,
        needsPairingApproval: Bool = false,
        petValue: String = "none",
        petOptions: [BridgeSelectOption] = [],
        machineId: String = "",
        canResetMachineId: Bool = false
    ) {
        self.enabled = enabled
        self.autoDiscover = autoDiscover
        self.manualURL = manualURL
        self.endpointDisplay = endpointDisplay
        self.statusLabel = statusLabel
        self.isLive = isLive
        self.hasError = hasError
        self.needsPairingApproval = needsPairingApproval
        self.petValue = petValue
        self.petOptions = petOptions
        self.machineId = machineId
        self.canResetMachineId = canResetMachineId
    }
}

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

public struct LinkPairingSnapshot: Codable, Equatable, Sendable {
    public var pairingURL: String
    public var hostFingerprint: String?
    public var expiresAtISO: String

    public init(pairingURL: String, hostFingerprint: String? = nil, expiresAtISO: String) {
        self.pairingURL = pairingURL
        self.hostFingerprint = hostFingerprint
        self.expiresAtISO = expiresAtISO
    }

    public func secondsRemaining(now: Date = Date()) -> Int {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = formatter.date(from: expiresAtISO) ?? ISO8601DateFormatter().date(from: expiresAtISO)
        guard let date else { return 0 }
        return max(0, Int(ceil(date.timeIntervalSince(now))))
    }
}

public struct LinkPairedDeviceItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String { deviceId }
    public var deviceId: String
    public var deviceName: String
    public var platform: String?
    public var isConnected: Bool
    public var lastSeenLabel: String?

    public static func displayOrder(_ devices: [Self]) -> [Self] {
        devices.sorted { lhs, rhs in
            let cmp = lhs.deviceName.localizedStandardCompare(rhs.deviceName)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.deviceId < rhs.deviceId
        }
    }

    public init(
        deviceId: String,
        deviceName: String,
        platform: String? = nil,
        isConnected: Bool,
        lastSeenLabel: String? = nil
    ) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.platform = platform
        self.isConnected = isConnected
        self.lastSeenLabel = lastSeenLabel
    }
}

public struct LinkHarnessItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var harnessIds: [String]
    public var name: String
    public var online: Bool
    public var isEnabled: Bool
    public var isReadOnly: Bool
    public var statusLabel: String

    public static func displayOrder(_ harnesses: [Self]) -> [Self] {
        harnesses.sorted { lhs, rhs in
            let lr = canonicalRank(lhs)
            let rr = canonicalRank(rhs)
            if lr != rr { return lr < rr }
            let cmp = lhs.name.localizedStandardCompare(rhs.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.id < rhs.id
        }
    }

    private static func canonicalRank(_ item: Self) -> Int {
        let key = "\(item.id) \(item.name)".lowercased()
        if key.contains("codex") { return 0 }
        if key.contains("antigravity") || key.contains("agy") { return 1 }
        if key.contains("claude") { return 2 }
        if key.contains("deepseek") || key.contains("dsh") { return 3 }
        return 4
    }

    public init(
        id: String,
        harnessIds: [String],
        name: String,
        online: Bool,
        isEnabled: Bool,
        isReadOnly: Bool = false,
        statusLabel: String
    ) {
        self.id = id
        self.harnessIds = harnessIds
        self.name = name
        self.online = online
        self.isEnabled = isEnabled
        self.isReadOnly = isReadOnly
        self.statusLabel = statusLabel
    }
}

public struct LinkWorkbenchThreadItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var isRunning: Bool

    public init(id: String, title: String, isRunning: Bool = false) {
        self.id = id
        self.title = title
        self.isRunning = isRunning
    }
}

public struct LinkDesktopControlSummary: Codable, Equatable, Sendable {
    public var crossdeskInstalled: Bool
    public var crossdeskManaged: Bool
    public var crossdeskRunning: Bool
    public var crossdeskConnected: Bool
    public var crossdeskLegacyPreserved: Bool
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
